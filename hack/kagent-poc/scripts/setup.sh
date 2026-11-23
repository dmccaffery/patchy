#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# setup.sh: the patchy-owned half of the install, once kagent, Substrate,
# agentgateway and patchy itself are running (README.md, "Install").
#
#   1. Copies Substrate's servicedns CA (a ClusterTrustBundle) into the
#      ConfigMap agentgateway's JWKS fetch trusts. Re-run after a CA rotation.
#   2. Copies source-controller's internal upload token into patchy-gateway,
#      where the intake route's backend auth reads it.
#   3. Applies the overlay for $POC_CLOUD.
#   4. Waits for both Gateways and both Agents, and prints their conditions.
#
# Provider key Secrets (patchy-anthropic, patchy-openai, patchy-azure) are
# NOT created here: create them yourself in patchy-gateway (README.md).
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq

log "1. Substrate servicedns CA -> ate-system/ate-servicedns-ca"
bundle=$(kubectl get clustertrustbundles -l podcert.ate.dev/canarying=live -o json |
	jq -r '[.items[] | select(.spec.signerName == "servicedns.podcert.ate.dev/identity") | .spec.trustBundle] | join("\n")')
[[ $bundle == *"BEGIN CERTIFICATE"* ]] || die "no live ClusterTrustBundle for servicedns.podcert.ate.dev/identity; is Substrate installed?"
kubectl -n ate-system create configmap ate-servicedns-ca --from-literal=ca.crt="$bundle" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "2. source-controller upload token -> patchy-gateway/patchy-intake-upload-token"
# Neither the chart nor the kustomize base sets --internal-upload-token-file
# today (:9791 relies on its NetworkPolicy alone). The intake route needs a
# token to inject, so the PoC creates one and, with PATCH_SOURCE_CONTROLLER=1,
# makes source-controller require it. If the evaluation controller is
# enabled, give it the same file (PATCHY_INTERNAL_UPLOAD_TOKEN_FILE) or its
# uploads will be refused.
src_secret=patchy-internal-upload-token
if ! kubectl -n patchy get secret "$src_secret" >/dev/null 2>&1; then
	kubectl -n patchy create secret generic "$src_secret" \
		--from-literal=token="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" >/dev/null
	log "   created patchy/$src_secret"
fi
token=$(kubectl -n patchy get secret "$src_secret" -o jsonpath='{.data.token}' | base64 -d)
[[ -n $token ]] || die "patchy/$src_secret has an empty token key"
kubectl create namespace "$GATEWAY_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "$GATEWAY_NS" create secret generic patchy-intake-upload-token --from-literal=token="$token" \
	--dry-run=client -o yaml | kubectl apply -f - >/dev/null
unset token
if [[ ${PATCH_SOURCE_CONTROLLER:-} == 1 ]]; then
	kubectl -n patchy patch deployment patchy-source-controller --type=json -p '[
		{"op": "add", "path": "/spec/template/spec/volumes/-",
		 "value": {"name": "upload-token", "secret": {"secretName": "'"$src_secret"'", "defaultMode": 288}}},
		{"op": "add", "path": "/spec/template/spec/containers/0/volumeMounts/-",
		 "value": {"name": "upload-token", "mountPath": "/var/run/patchy/upload-token", "readOnly": true}},
		{"op": "add", "path": "/spec/template/spec/containers/0/env/-",
		 "value": {"name": "PATCHY_INTERNAL_UPLOAD_TOKEN_FILE", "value": "/var/run/patchy/upload-token/token"}}]'
	kubectl -n patchy rollout status deployment/patchy-source-controller --timeout=180s
else
	log "   source-controller does not require the token yet; re-run with PATCH_SOURCE_CONTROLLER=1 to make it"
fi

for s in patchy-anthropic patchy-openai patchy-azure; do
	kubectl -n "$GATEWAY_NS" get secret "$s" >/dev/null 2>&1 || log "   note: $GATEWAY_NS/$s does not exist; that provider will fail until you create it"
done

log "3. applying manifests/$POC_CLOUD"
grep -q '0000000000000000000000000000000000000000000000000000000000000000' "$POC_DIR/manifests/base/kagent/agent.yaml" &&
	die "the skill digest is still the placeholder; run scripts/build-skill.sh first"
grep -rq 'REPLACE-' "$POC_DIR/manifests/base" "$POC_DIR/manifests/$POC_CLOUD" &&
	log "   note: REPLACE-* placeholders remain; their providers will not work: $(grep -rl 'REPLACE-' "$POC_DIR/manifests/base" "$POC_DIR/manifests/$POC_CLOUD" | xargs -n1 basename | sort -u | tr '\n' ' ')"
kubectl apply -k "$POC_DIR/manifests/$POC_CLOUD"

log "4. waiting for the Gateways and Agents"
for gw in patchy-llm patchy-intake; do
	kubectl -n "$GATEWAY_NS" wait gateway/"$gw" --for=condition=Programmed --timeout=300s
done
kubectl -n "$GATEWAY_NS" get svc
for agent in security-remediation-claude security-remediation-codex; do
	kubectl -n "$KAGENT_NS" wait agent/"$agent" --for=condition=Ready --timeout=600s || true
	kubectl -n "$KAGENT_NS" get agent "$agent" -o json |
		jq -r '"\(.metadata.name): " + ([.status.conditions[]? | "\(.type)=\(.status)(\(.reason))"] | join(" ")) + "  warnings=\(.status.warnings // [])"'
done
kubectl get agentgatewaypolicies -A -o json |
	jq -r '.items[] | "\(.metadata.namespace)/\(.metadata.name): " + ([.status.ancestors[]?.conditions[]? | "\(.type)=\(.status)"] | unique | join(" "))'
