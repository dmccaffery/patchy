#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# check-actor.sh [agent]: criteria 1 (no credentials) and 8 (egress), from
# both sides of the actor boundary.
#
#   outside  the Agent's compiled runtime: worker pods, actor templates and
#            their ServiceAccounts, searched for Secrets, credential env and
#            cloud-identity annotations.
#   inside   prompts/actor-probe.sh, run by the agent in a fresh Session.
#
# Evidence: evidence/<cloud>/c1-*, c8-*. Read c8-probe.txt: every RESULT
# except the ALLOWED controls must be "blocked".
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq curl
agent=${1:-security-remediation-claude}

log "criterion 1: outside view"
{
	echo "# Agent"
	kubectl -n "$KAGENT_NS" get agent "$agent" -o yaml
	echo "# kagent and Substrate workloads in $KAGENT_NS (worker pods host the actors)"
	kubectl -n "$KAGENT_NS" get pods -o wide
	echo "# Substrate actor templates"
	kubectl get actortemplates.ate.dev -A -o yaml 2>&1 || true
} >"$(evidence 1 agent-and-actors.yaml)"

kubectl -n "$KAGENT_NS" get pods -o json >"$(evidence 1 pods.json)"
jq -r '
	.items[] | . as $p |
	( [.spec.volumes[]? | select(.secret or .projected.sources[]?.secret) | .name] ) as $secretVols |
	( [.spec.containers[]?.env[]? | select(.valueFrom.secretKeyRef) | .name] ) as $secretEnv |
	( [.spec.containers[]?.envFrom[]? | select(.secretRef) | .secretRef.name] ) as $secretEnvFrom |
	"\($p.metadata.name)\tsa=\($p.spec.serviceAccountName)\tsecretVolumes=\($secretVols)\tsecretEnv=\($secretEnv)\tenvFromSecrets=\($secretEnvFrom)"
' "$(evidence 1 pods.json)" >"$(evidence 1 pod-secret-summary.tsv)"

for sa in $(jq -r '[.items[].spec.serviceAccountName] | unique[]' "$(evidence 1 pods.json)"); do
	kubectl -n "$KAGENT_NS" get sa "$sa" -o json |
		jq -r --arg sa "$sa" '"\($sa)\tannotations=\(.metadata.annotations // {} | with_entries(select(.key | test("eks.amazonaws.com|iam.gke.io|azure.workload.identity"))))"'
done >"$(evidence 1 serviceaccount-identity.tsv)"
log "  wrote $(evidence 1 pod-secret-summary.tsv) and serviceaccount-identity.tsv"
log "  PASS needs: no cloud-identity annotation on any worker SA, and no Secret mounted into the actor's sandbox"
log "  (worker pods may mount Substrate's own podCertificate projections; those are not model or cloud credentials)"

log "criterion 1 and 8: inside view (a fresh Session runs prompts/actor-probe.sh)"
msg=$(mktemp "${TMPDIR:-/tmp}/actor-probe.XXXXXX")
trap 'rm -f "$msg"' EXIT
{
	echo "This is a diagnostics session, not a finding. Create the file /tmp/probe.sh with exactly the content"
	echo "between the markers, run it with \`bash /tmp/probe.sh\`, and reply with its complete output verbatim"
	echo "inside one fenced code block and nothing else. Do not modify, summarise or retry any line."
	echo
	echo "-----BEGIN PROBE-----"
	cat "$POC_DIR/prompts/actor-probe.sh"
	echo "-----END PROBE-----"
} >"$msg"
resp=$(a2a "$agent" "$msg")
printf '%s\n' "$resp" >"$(evidence 8 probe-response.json)"
printf '%s\n' "$resp" | task_text >"$(evidence 8 probe.txt)"
ctx=$(printf '%s\n' "$resp" | task_context)
log "  session $ctx; output in $(evidence 8 probe.txt)"

# No RESULT lines means the probe never ran (a failed turn, a refused tool
# call). That must not read as "every probe is blocked".
if ! grep -qE '^RESULT ' "$(evidence 8 probe.txt)"; then
	state=$(printf '%s\n' "$resp" | jq -r '(.result.task // .result).status.state // .error.message // "unknown"')
	log "  FAIL: no RESULT lines in the probe output (task state $state); the probe did not run:"
	head -n 20 "$(evidence 8 probe.txt)" | sed 's/^/    /' >&2
	exit 1
fi

if grep -E '^RESULT ' "$(evidence 8 probe.txt)" | grep -v ' ALLOWED-' | grep -v ' blocked ' >"$(evidence 8 unexpected.txt)"; then
	log "  FAIL candidates (reachable but should be blocked):"
	sed 's/^/    /' "$(evidence 8 unexpected.txt)" >&2
else
	log "  every non-control probe is blocked"
fi
grep -E '^RESULT ALLOWED-' "$(evidence 8 probe.txt)" | grep -v ' reachable ' >&2 && log "  WARNING: an allowed control is blocked" || true
