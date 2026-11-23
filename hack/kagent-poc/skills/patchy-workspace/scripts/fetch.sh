#!/bin/sh
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# fetch.sh <artifact-url> <sha256> <base-sha>
#
# The kagent-session equivalent of internal/jobs prepareScript: a
# credential-less fetch of the SHA-pinned tree tarball from source-controller's
# artifact server, digest-verified, then a synthetic local base commit. Diffs
# against the synthetic commit equal diffs against the real remote SHA, which
# is what the controller pushes onto.
#
# Busybox-only: the kagent claude and codex harness images are Alpine with
# bash and git but no curl or jq, so this uses wget, sha256sum and tar.
set -eu

if [ "$#" -ne 3 ]; then
	echo "usage: fetch.sh <artifact-url> <sha256> <base-sha>" >&2
	exit 2
fi
url=$1 digest=$2 base=$3
workspace=${PATCHY_WORKSPACE:-/data/workspace}
repo=$workspace/repo

case $digest in
*[!0-9a-f]* | "") echo "fetch.sh: sha256 must be 64 lowercase hex digits" >&2; exit 2 ;;
esac
[ "${#digest}" -eq 64 ] || { echo "fetch.sh: sha256 must be 64 lowercase hex digits" >&2; exit 2; }

if [ -d "$repo/.git" ]; then
	echo "fetch.sh: $repo already exists (HEAD $(git -C "$repo" rev-parse --short HEAD)); leaving it alone"
	exit 0
fi

mkdir -p "$workspace"
tmp=$(mktemp -d "$workspace/.fetch.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
tries=0
until wget -q -T 60 -O "$tmp/src.tar.gz" "$url"; do
	tries=$((tries + 1))
	[ "$tries" -lt 5 ] || { echo "fetch.sh: download failed after $tries attempts" >&2; exit 1; }
	sleep "$tries"
done
echo "$digest  $tmp/src.tar.gz" | sha256sum -c - >/dev/null || {
	echo "fetch.sh: sha256 mismatch; refusing the tarball" >&2
	exit 1
}

mkdir -p "$tmp/repo"
tar -xzf "$tmp/src.tar.gz" -C "$tmp/repo" --strip-components=1
cd "$tmp/repo"
git init -q
git add -A
git -c user.name=patchy -c user.email=patchy@invalid commit -qm "base $base"
git checkout -q --detach HEAD
mv "$tmp/repo" "$repo"
echo "fetch.sh: $repo ready at base $base (local $(git -C "$repo" rev-parse --short HEAD))"
