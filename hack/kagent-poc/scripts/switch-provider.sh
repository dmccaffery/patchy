#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# switch-provider.sh <anthropic|bedrock|vertex|azure-claude>
#
# Points the claude ModelConfig at another agentgateway provider route
# (criteria 2 and 3). kagent compiles a new revision; Sessions started after
# the Agent is Ready again use it, existing Sessions keep their revision.
# Codex has two routes, chosen the same way on ModelConfig patchy-codex:
#   CODEX=1 switch-provider.sh <openai|azure-openai>
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl
route=${1:?usage: switch-provider.sh <route>}
if [[ -n ${CODEX:-} ]]; then
	mc=patchy-codex field=/spec/openAI/baseUrl url=$LLM_URL/$route/v1 agent=security-remediation-codex
else
	mc=patchy-claude field=/spec/anthropic/baseUrl url=$LLM_URL/$route agent=security-remediation-claude
fi
kubectl -n "$KAGENT_NS" patch modelconfig "$mc" --type=json -p "[{\"op\":\"replace\",\"path\":\"$field\",\"value\":\"$url\"}]"
log "waiting for $agent to compile the new revision"
sleep 5
kubectl -n "$KAGENT_NS" wait agent/"$agent" --for=condition=Ready --timeout=600s
kubectl -n "$KAGENT_NS" get agent "$agent" -o jsonpath='{.status.latestSuccessfulRevision}{"\n"}'
