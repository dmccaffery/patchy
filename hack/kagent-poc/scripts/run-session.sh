#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# run-session.sh: drive one Finding's Session the way Phase 2's
# internal/session will, by hand. Needs a port-forward to kagent's API:
#   kubectl -n kagent port-forward svc/kagent-controller 8083:8083
#
#   run-session.sh investigate <agent> <finding.md> <artifact-url> <sha256> <base-sha>
#       New Session (no contextId). Saves the report and the session ids under
#       evidence/<cloud>/session-<n>/ and prints the session directory.
#   run-session.sh remediate <session-dir>
#       Next message into the same contextId, however much later (criterion 6
#       wants 24h with the actor suspended). Checks the codeword answer and
#       fetches the uploaded changeset back from source-controller.
#   run-session.sh cancel <session-dir>
#       CancelTask on the session's last task (the deadline/budget path).
#
# Every turn records its UTC start and end, the window scripts/usage-report.sh
# attributes gateway usage to.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq curl

turn() { # dir name agent message-file [context]
	local dir=$1 name=$2 agent=$3 file=$4 ctx=${5:-} start resp
	start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	log "turn $name on $agent${ctx:+ (session $ctx)}: sending"
	resp=$(a2a "$agent" "$file" "$ctx") || die "SendMessage failed; is the port-forward to kagent up?"
	printf '%s\n' "$resp" >"$dir/$name-response.json"
	jq -n --arg start "$start" --arg end "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		--arg ctx "$(printf '%s' "$resp" | task_context)" --arg task "$(printf '%s' "$resp" | task_id)" \
		--arg state "$(printf '%s' "$resp" | jq -r '(.result.task // .result).status.state // empty')" \
		'{start: $start, end: $end, contextId: $ctx, taskId: $task, state: $state}' >"$dir/$name-turn.json"
	printf '%s\n' "$resp" | task_text >"$dir/$name-report.md"
	log "turn $name: $(jq -c . "$dir/$name-turn.json")"
	[[ -s $dir/$name-report.md ]] || log "WARNING: turn $name returned no artifact text"
}

snapshot_actors() { # dir label
	kubectl get actors.ate.dev -A -o wide >"$1/actors-$2.txt" 2>&1 || true
}

# render <template> <out> KEY=value...: replace each {{KEY}} literally. Done
# in jq because bash's ${x//pat/rep} treats & specially from 5.2 and keeps
# quotes literally in 3.2, and findings contain both.
render() {
	local tmpl=$1 out=$2 kv args=()
	shift 2
	for kv in "$@"; do args+=(--arg "${kv%%=*}" "${kv#*=}"); done
	jq -Rrs "${args[@]}" '$ARGS.named as $a | reduce ($a | keys[]) as $k (.; split("{{" + $k + "}}") | join($a[$k]))' \
		"$tmpl" >"$out"
}

case ${1:-} in
investigate)
	[[ $# -eq 6 ]] || die "usage: run-session.sh investigate <agent> <finding.md> <artifact-url> <sha256> <base-sha>"
	agent=$2 finding=$3 url=$4 sha=$5 base=$6
	dir=$(mktemp -d "$EVIDENCE/session-$(date -u +%Y%m%dT%H%M%SZ).XXXX")
	codeword=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n' | tr '0-9' 'q-z') # 12 letters; od, not tr|head, which dies of SIGPIPE under pipefail
	jq -n --arg agent "$agent" --arg base "$base" --arg sha "$sha" --arg url "$url" --arg codeword "$codeword" \
		'{agent: $agent, baseSHA: $base, artifactSHA256: $sha, artifactURL: $url, codeword: $codeword}' >"$dir/session.json"
	render "$POC_DIR/prompts/investigate.md" "$dir/investigate-message.md" \
		"ARTIFACT_URL=$url" "ARTIFACT_SHA256=$sha" "BASE_SHA=$base" "CODEWORD=$codeword" "FINDING=$(<"$finding")"
	turn "$dir" investigate "$agent" "$dir/investigate-message.md"
	ctx=$(jq -r .contextId "$dir/investigate-turn.json")
	[[ -n $ctx ]] || die "no contextId in the response; see $dir/investigate-response.json"
	jq --arg ctx "$ctx" '.contextId = $ctx' "$dir/session.json" >"$dir/session.json.tmp" && mv "$dir/session.json.tmp" "$dir/session.json"
	snapshot_actors "$dir" after-investigate
	log "session $ctx; report in $dir/investigate-report.md"
	log "validate it: PATCHY_POC_INVESTIGATION=$dir/investigate-report.md go test ./hack/kagent-poc/skilltest -run TestPoCEvidence -v"
	echo "$dir"
	;;
remediate)
	[[ $# -eq 2 && -f $2/session.json ]] || die "usage: run-session.sh remediate <session-dir>"
	dir=$2
	agent=$(jq -r .agent "$dir/session.json") ctx=$(jq -r .contextId "$dir/session.json")
	base=$(jq -r .baseSHA "$dir/session.json") codeword=$(jq -r .codeword "$dir/session.json")
	snapshot_actors "$dir" before-remediate
	render "$POC_DIR/prompts/remediate.md" "$dir/remediate-message.md" \
		"BRANCH=patchy/poc-fix" "BASE_SHA=$base" "INTAKE_URL=$INTAKE_URL"
	turn "$dir" remediate "$agent" "$dir/remediate-message.md" "$ctx"

	answered=$(sed -n '/^codeword: */{s///p;q;}' "$dir/remediate-report.md")
	verdict=FAIL
	[[ $answered == "$codeword" ]] && verdict=PASS
	echo "CHECK c6 resumed-context want=$codeword got=${answered:-<none>} $verdict" | tee -a "$(evidence 6 checks.txt)"

	digest=$(sed -n '/^changeset: */{s///p;q;}' "$dir/remediate-report.md")
	if [[ $digest =~ ^[0-9a-f]{64}$ ]]; then
		log "fetching changeset $digest back from source-controller (port-forward bypasses the NetworkPolicy)"
		kubectl -n patchy port-forward svc/patchy-source-controller 19790:9790 >/dev/null 2>&1 &
		pf=$!
		sleep 3
		verdict=FAIL
		curl -fsS -o "$dir/changeset.json" "http://127.0.0.1:19790/artifacts/$digest" && verdict=PASS
		echo "CHECK c7 changeset-landed digest=$digest $verdict" | tee -a "$(evidence 7 checks.txt)"
		kill "$pf" 2>/dev/null || true
		log "validate it: PATCHY_POC_REMEDIATION=$dir/remediate-report.md PATCHY_POC_CHANGESET=$dir/changeset.json go test ./hack/kagent-poc/skilltest -run TestPoCEvidence -v"
		log "bind it to the actor: scripts/usage-report.sh shows PUT /intake/$digest with its actor UID"
	else
		echo "CHECK c7 changeset-landed digest=${digest:-<none>} FAIL" | tee -a "$(evidence 7 checks.txt)"
	fi
	;;
cancel)
	[[ $# -eq 2 && -f $2/session.json ]] || die "usage: run-session.sh cancel <session-dir>"
	dir=$2 agent=$(jq -r .agent "$2/session.json")
	task=$(jq -rs 'map(.taskId // empty) | last // empty' "$dir"/*-turn.json)
	[[ -n $task ]] || die "no task id recorded in $dir"
	a2a_call "$agent" CancelTask "$(jq -n --arg id "$task" '{id: $id}')" | tee "$dir/cancel-response.json"
	;;
*) die "usage: run-session.sh investigate|remediate|cancel ..." ;;
esac
