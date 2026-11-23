#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# build-skill.sh <repository>   e.g. ghcr.io/<you>/patchy-poc-skills
#
# Builds the patchy-workspace skill as an image FROM scratch holding only the
# package (kagent mounts OCI skills read-only and rejects arbitrary ORAS
# layouts), pushes it, and pins both AgentTemplates to the pushed digest.
# Phase 2 builds this with `patchy build` instead.
#
# Needs docker buildx and push access to <repository>. Publishing is your
# call: nothing here runs unless you invoke it.
set -euo pipefail
repo=${1:?usage: build-skill.sh <repository>}
here=$(cd "$(dirname "$0")/.." && pwd)
tag=$repo:poc-$(git -C "$here" rev-parse --short HEAD)

docker buildx build --platform linux/amd64,linux/arm64 --provenance=false \
	-f "$here/skills/Dockerfile" -t "$tag" --push "$here/skills"
digest=$(docker buildx imagetools inspect "$tag" --format '{{json .Manifest}}' | jq -r .digest)
[[ $digest == sha256:* ]] || { echo "build-skill.sh: could not read the pushed digest" >&2; exit 1; }

ref="$repo@$digest"
sed -i.bak -E "s#oci: [^ ]+@sha256:[0-9a-f]{64}#oci: $ref#" "$here/manifests/base/kagent/agent.yaml"
rm -f "$here/manifests/base/kagent/agent.yaml.bak"
echo "pinned both AgentTemplates to $ref"
