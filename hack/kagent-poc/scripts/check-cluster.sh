#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# check-cluster.sh: criterion 10, plus the version facts the decision record
# needs. Runs on both clouds; the S3 part only on EKS.
#
#   - Kubernetes server version (1.37+ for PodCertificateRequest and
#     ClusterTrustBundle GA).
#   - Every mutating webhook and the image behind it. kagent#3196: webhooks
#     built against older k8s.io/api strip the podCertificate projection
#     Substrate's pod identity uses; known culprits are
#     aws-load-balancer-controller v3.1.0 and vault-secrets-webhook v1.22.0.
#   - A worker pod still has its podCertificate projection after admission
#     (the stripping is silent: the pod starts, identity fails later).
#   - EKS: the snapshot bucket received objects after a suspend.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq

out=$(evidence 10 cluster.txt)
{
	echo "# server version"
	kubectl version -o json | jq -r '.serverVersion.gitVersion'
	echo
	echo "# installed releases (images)"
	kubectl get deploy,ds -A -o json | jq -r '.items[] | select(.metadata.namespace | test("^(kagent|ate-system|agentgateway-system|patchy-gateway)$")) |
		"\(.metadata.namespace)/\(.metadata.name)\t\([.spec.template.spec.containers[].image] | join(","))"'
	echo
	echo "# mutating webhooks -> service -> images"
	kubectl get mutatingwebhookconfigurations -o json | jq -r '.items[] | .metadata.name as $n | .webhooks[]? |
		"\($n)\t\(.name)\t\(.clientConfig.service.namespace // "-")/\(.clientConfig.service.name // .clientConfig.url // "-")"'
} >"$out"

failed=0
while IFS=$'\t' read -r cfg hook svc; do
	ns=${svc%%/*} name=${svc#*/}
	[[ $ns == - ]] && continue
	images=$(kubectl -n "$ns" get deploy -o json 2>/dev/null | jq -r --arg n "$name" '
		.items[] | select(.metadata.name == $n or (.metadata.name | startswith($n))) | .spec.template.spec.containers[].image' | sort -u | tr '\n' ' ')
	echo "$cfg $hook images=${images:-unknown}" >>"$out"
	if [[ $images =~ aws-load-balancer-controller:v3\.1\.0 || $images =~ vault-secrets-webhook:v?1\.22\.0 ]]; then
		echo "CHECK c10 webhook-$cfg known-bad(kagent#3196) images=$images FAIL" | tee -a "$(evidence 10 checks.txt)"
		failed=1
	fi
done < <(kubectl get mutatingwebhookconfigurations -o json | jq -r '.items[] | .metadata.name as $n | .webhooks[]? |
	"\($n)\t\(.name)\t\(.clientConfig.service.namespace // "-")/\(.clientConfig.service.name // "-")"')

# A pod with a podCertificate projection: kagent's controller has them.
pods=$(kubectl -n "$KAGENT_NS" get pods -o json)
with=$(jq '[.items[] | select([.spec.volumes[]?.projected.sources[]? | select(has("podCertificate"))] | length > 0)] | length' <<<"$pods")
verdict=PASS
((with > 0)) || { verdict=FAIL; failed=1; }
echo "CHECK c10 podCertificate-projection-survives pods-with-projection=$with $verdict" | tee -a "$(evidence 10 checks.txt)"

if [[ $POC_CLOUD == eks ]]; then
	loc=$(kubectl -n "$KAGENT_NS" get harness patchy-claude -o jsonpath='{.spec.substrate.snapshotPolicy.location}')
	echo "snapshot location: $loc" | tee -a "$out"
	if command -v aws >/dev/null; then
		aws s3 ls --recursive "$loc" | tail -n 20 | tee "$(evidence 10 s3-snapshots.txt)" || true
		log "PASS needs objects written after a Session suspended (compare times with run-session.sh turns)"
	else
		log "aws CLI not found: list $loc yourself after a suspend and save it as $(evidence 10 s3-snapshots.txt)"
	fi
fi
log "details in $out"
exit "$failed"
