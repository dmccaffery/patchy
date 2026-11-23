# shellcheck shell=bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# Shared helpers for the PoC scripts. Sourced, not executed.
#
# Every script writes its evidence under $EVIDENCE (default
# hack/kagent-poc/evidence/<cloud>/), named by criterion, so the decision
# record can link to exactly what was observed. evidence/ is git-ignored by
# the global ignore; copy what the record cites into the docs PR.

set -euo pipefail

POC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# versions.env is plain KEY=value pins (not a .sh, so not in the lint set).
# shellcheck source=/dev/null
. "$POC_DIR/versions.env"

: "${POC_CLOUD:?set POC_CLOUD=eks or POC_CLOUD=gke}"
EVIDENCE=${EVIDENCE:-$POC_DIR/evidence/$POC_CLOUD}
mkdir -p "$EVIDENCE"

# Used by the scripts that source this file.
# shellcheck disable=SC2034
KAGENT_NS=${KAGENT_NS:-kagent}
GATEWAY_NS=patchy-gateway
# shellcheck disable=SC2034
LLM_URL=http://patchy-llm.$GATEWAY_NS.svc.cluster.local
# shellcheck disable=SC2034
INTAKE_URL=http://patchy-intake.$GATEWAY_NS.svc.cluster.local/intake

log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*" >&2; }
die() { log "error: $*"; exit 1; }
need() { for t in "$@"; do command -v "$t" >/dev/null || die "$t is required"; done; }

# evidence <criterion> <name>: path of an evidence file, e.g. c4-missing-token.txt.
evidence() { printf '%s/c%s-%s' "$EVIDENCE" "$1" "$2"; }

# incluster <name> <cmd...>: run a one-shot curl pod in patchy-probe and print
# its output. Used to call agentgateway the way an attacker inside the
# cluster would, without the kagent egress gateway in front.
CURL_IMAGE=curlimages/curl:8.23.0@sha256:3fb7e13e5d179a845c97d78204f3f1064d1907037f26a3ebf91710571151fd93
incluster() {
	local name="$1-$RANDOM" phase i
	shift
	jq -n --arg name "$name" --arg image "$CURL_IMAGE" --arg cmd "$*" '{
		apiVersion: "v1", kind: "Pod",
		metadata: {name: $name, namespace: "patchy-probe"},
		spec: {
			restartPolicy: "Never", automountServiceAccountToken: false,
			securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: "RuntimeDefault"}},
			containers: [{
				name: "probe", image: $image, command: ["sh", "-c", $cmd],
				securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
			}]
		}}' | kubectl create -f - >/dev/null
	for ((i = 0; i < 120; i++)); do
		phase=$(kubectl -n patchy-probe get pod "$name" -o jsonpath='{.status.phase}')
		[[ $phase == Succeeded || $phase == Failed ]] && break
		sleep 1
	done
	kubectl -n patchy-probe logs "pod/$name"
	kubectl -n patchy-probe delete "pod/$name" --wait=false >/dev/null
}

auth=()
[[ -n ${KAGENT_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $KAGENT_TOKEN")

# a2a <agent> <message-file> [context-id]: send one A2A SendMessage to a kagent
# Agent through a port-forward to the controller's API (port 8083), print the
# JSON-RPC response. kagent's default install is auth mode "insecure" and
# takes the caller from X-User-Id; set KAGENT_TOKEN for a secured one.
a2a() {
	local agent=$1 file=$2 context=${3:-}
	jq -n --rawfile text "$file" --arg ctx "$context" --arg mid "patchy-poc-$(date +%s)-$RANDOM" '{
		jsonrpc: "2.0", id: $mid, method: "SendMessage",
		params: {message: ({messageId: $mid, role: "ROLE_USER", parts: [{text: $text}]}
		                   + (if $ctx == "" then {} else {contextId: $ctx} end))}
	}' | curl -fsS -N --max-time "${A2A_TIMEOUT:-7200}" \
		-H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
		-H "X-User-Id: ${KAGENT_USER:-patchy-poc}" ${auth[@]+"${auth[@]}"} \
		--data-binary @- "${KAGENT_URL:-http://127.0.0.1:8083}/agents/$KAGENT_NS/$agent"
}

# a2a_call <agent> <method> <params-json>: any other JSON-RPC method
# (CancelTask, GetTask, ListTasks).
a2a_call() {
	local agent=$1 method=$2 params=$3
	jq -n --arg m "$method" --argjson p "$params" '{jsonrpc: "2.0", id: "poc", method: $m, params: $p}' |
		curl -fsS -H 'Content-Type: application/json' -H 'A2A-Version: 1.0' \
			-H "X-User-Id: ${KAGENT_USER:-patchy-poc}" ${auth[@]+"${auth[@]}"} \
			--data-binary @- "${KAGENT_URL:-http://127.0.0.1:8083}/agents/$KAGENT_NS/$agent"
}

# Fields of a SendMessage result: the task, its contextId (the Session id),
# and the final artifact text (the report).
task_context() { jq -r '.result.task.contextId // .result.contextId // empty'; }
task_id() { jq -r '.result.task.id // .result.id // empty'; }
task_text() { jq -r '[(.result.task // .result).artifacts[]?.parts[]?.text // empty] | join("")'; }
