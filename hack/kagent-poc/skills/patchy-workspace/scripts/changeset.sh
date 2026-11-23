#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# changeset.sh <branch> <base-sha> <intake-url>
#
# Expresses <local base>..<branch> as patchy's changeset JSON (the
# envelope.Changeset wire shape: base_sha, commit_message, upserts[{path,
# mode, content_b64}], deletes, patch) and PUTs it to <intake-url>/<sha256>.
# It mirrors internal/agentrun/changeset.go: renames arrive as delete+add,
# gitlinks are refused, the size cap counts raw content, and the patch is kept
# only if it fits in what the cap has left.
#
# The local base is the synthetic commit fetch.sh made (the root commit of
# the checkout); <base-sha> is the real remote SHA, recorded as base_sha.
#
# Dependency-free on purpose: the kagent harness images have bash, git and
# busybox, but no curl or jq. JSON strings are escaped with awk, and the
# upload is a raw HTTP/1.1 PUT over bash's /dev/tcp, honouring http_proxy.
#
# Environment:
#   PATCHY_WORKSPACE          workspace root (default /data/workspace)
#   PATCHY_CHANGESET_MAX_BYTES cumulative raw-content cap (default 5 MiB)
#   PATCHY_CHANGESET_OUT      write the JSON here and skip the upload (tests)
set -euo pipefail

die() { echo "changeset.sh: $*" >&2; exit "${2:-1}"; }

[[ $# -eq 3 ]] || die "usage: changeset.sh <branch> <base-sha> <intake-url>" 2
branch=$1 base_sha=$2 intake=$3
repo=${PATCHY_WORKSPACE:-/data/workspace}/repo
max=${PATCHY_CHANGESET_MAX_BYTES:-$((5 << 20))}
[[ -d $repo/.git ]] || die "$repo is not a git checkout; run fetch.sh first"
cd "$repo"

git rev-parse -q --verify "refs/heads/$branch^{commit}" >/dev/null || die "no branch $branch"
local_base=$(git rev-list --max-parents=0 "$branch" | tail -n 1)
[[ -n $local_base ]] || die "cannot find the base commit of $branch"
range=$local_base..$branch

# json_str: stdin -> one JSON string literal on stdout. A sentinel byte keeps
# the input's trailing newline (or its absence) exact.
json_str() {
	{ cat; printf 'x'; } | LC_ALL=C awk '
		BEGIN { for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i)
		        ctl["\t"] = "\\t"; ctl["\r"] = "\\r"; ctl["\b"] = "\\b"; ctl["\f"] = "\\f"
		        printf "\"" }
		{ s = $0
		  gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s)
		  if (s ~ /[[:cntrl:]]/) {
		    o = ""
		    for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); o = o ((c in ctl) ? ctl[c] : c) }
		    s = o
		  }
		  lines[NR] = s }
		END { last = lines[NR]; lines[NR] = substr(last, 1, length(last) - 1)
		      for (i = 1; i <= NR; i++) printf "%s%s", (i > 1 ? "\\n" : ""), lines[i]
		      printf "\"" }'
}

b64() { base64 | tr -d '\n'; }

out=${PATCHY_CHANGESET_OUT:-}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/changeset.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
json=${out:-$tmp/changeset.json}

total=0 upserts=() deletes=()
while IFS= read -r -d '' status && IFS= read -r -d '' path; do
	case $status in
	D) deletes+=("$path") ;;
	A | M | T)
		entry=$(git ls-tree "$branch" -- "$path")
		read -r mode type _ <<<"${entry%%$'\t'*}"
		case $mode in
		100644 | 100755 | 120000) ;;
		160000) die "$path is a submodule; the GitHub API push cannot express gitlinks" ;;
		*) die "$path has unsupported mode $mode" ;;
		esac
		[[ $type == blob ]] || die "$path is a $type, not a blob"
		size=$(git cat-file -s "$branch:$path")
		total=$((total + size))
		((total <= max)) || die "changeset too large: content exceeds $max bytes at $path" 3
		upserts+=("$path" "$mode")
		;;
	*) die "unsupported diff status $status for $path" ;;
	esac
done < <(git diff --name-status -z --no-renames "$range")
((${#upserts[@]} + ${#deletes[@]} > 0)) || die "$range is empty"

{
	printf '{"base_sha":%s,"commit_message":' "$(printf %s "$base_sha" | json_str)"
	git log --reverse --format=%B "$range" | json_str
	if ((${#upserts[@]})); then
		printf ',"upserts":['
		for ((i = 0; i < ${#upserts[@]}; i += 2)); do
			((i == 0)) || printf ','
			printf '{"path":%s,"mode":"%s","content_b64":"%s"}' \
				"$(printf %s "${upserts[i]}" | json_str)" "${upserts[i + 1]}" \
				"$(git cat-file blob "$branch:${upserts[i]}" | b64)"
		done
		printf ']'
	fi
	if ((${#deletes[@]})); then
		printf ',"deletes":['
		for ((i = 0; i < ${#deletes[@]}; i++)); do
			((i == 0)) || printf ','
			printf '%s' "$(printf %s "${deletes[i]}" | json_str)"
		done
		printf ']'
	fi
	# Archival evidence only, spent from whatever the cap left over.
	git format-patch --binary --stdout --no-renames "$range" >"$tmp/patch"
	if ((total + $(wc -c <"$tmp/patch") <= max)); then
		printf ',"patch":'
		json_str <"$tmp/patch"
	fi
	printf '}\n'
} >"$json"

digest=$(sha256sum "$json" 2>/dev/null || shasum -a 256 "$json")
digest=${digest%% *}
bytes=$(wc -c <"$json" | tr -d ' ')
if [[ -n $out ]]; then
	echo "changeset sha256=$digest bytes=$bytes (written to $out, not uploaded)"
	exit 0
fi

# http_put <url> <file>: echoes the HTTP status code. The Authorization value
# is a placeholder: kagent's egress gateway replaces it with the actor's
# token (EgressPolicy authentication), so the actor never holds one.
http_put() {
	local url=$1 file=$2 rest hostport path host port chost cport target proxy status
	[[ $url == http://* ]] || die "intake URL must be http:// (got $url)"
	rest=${url#http://} hostport=${rest%%/*} path=/${rest#*/}
	[[ $rest == */* ]] || path=/
	host=${hostport%%:*} port=80
	[[ $hostport == *:* ]] && port=${hostport##*:}
	chost=$host cport=$port target=$path
	proxy=${http_proxy:-${HTTP_PROXY:-}}
	if [[ -n $proxy ]] && ! bypass_proxy "$host"; then
		proxy=${proxy#http://} proxy=${proxy%%/*}
		chost=${proxy%%:*} cport=80
		[[ $proxy == *:* ]] && cport=${proxy##*:}
		target=$url
	fi
	exec 3<>"/dev/tcp/$chost/$cport" || die "cannot connect to $chost:$cport"
	printf 'PUT %s HTTP/1.1\r\nHost: %s\r\nAuthorization: placeholder\r\nContent-Type: application/json\r\nContent-Length: %s\r\nConnection: close\r\n\r\n' \
		"$target" "$hostport" "$(wc -c <"$file" | tr -d ' ')" >&3
	cat "$file" >&3
	IFS=' ' read -r _ status _ <&3 || status=000
	exec 3<&- 3>&-
	echo "$status"
}

bypass_proxy() {
	local host=$1 entry
	local IFS=,
	for entry in ${no_proxy:-${NO_PROXY:-}}; do
		entry=${entry// /}
		[[ -z $entry ]] && continue
		[[ $entry == "*" || $host == "$entry" || $host == *".${entry#.}" ]] && return 0
	done
	return 1
}

status=$(http_put "${intake%/}/$digest" "$json")
case $status in
200 | 201) echo "changeset sha256=$digest bytes=$bytes" ;;
413) die "upload refused: larger than the intake limit (HTTP 413)" ;;
*) die "upload refused (HTTP $status)" ;;
esac
