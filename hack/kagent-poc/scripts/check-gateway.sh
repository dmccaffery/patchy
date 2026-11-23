#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# check-gateway.sh [agent]: agentgateway's side of the boundary.
#   criterion 4  missing / garbage / tampered / wrong-audience / expired
#                tokens are refused; a genuine session token is accepted.
#   criterion 7  PUT /intake without a token is refused; a model-audience
#                token cannot upload; source-controller :9791 is not reachable
#                around the gateway.
#   criterion 9  a request carrying an Anthropic server tool is refused.
#
# Genuine tokens come from manifests/probe/identity-probe.yaml: the agent
# calls a header-echo service through kagent's egress gateway, which injects
# a real actorJwt that the echo logs. The probe is applied for the duration
# of this script and removed on exit. Replays run from a pod in patchy-probe,
# i.e. an in-cluster caller with no actor identity of its own.
#
# Evidence: evidence/<cloud>/c4-*, c7-*, c9-*. The run prints one CHECK line
# per case and exits non-zero if any case fails.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq curl
agent=${1:-security-remediation-claude}
case ${POC_PROVIDER:-$POC_CLOUD} in
eks | bedrock) provider=bedrock ;;
gke | vertex) provider=vertex ;;
*) provider=$POC_PROVIDER ;;
esac

# Invoked by the EXIT trap.
# shellcheck disable=SC2329
cleanup() {
	log "removing the identity probe"
	kubectl -n "$KAGENT_NS" patch agent "$agent" --type=json \
		-p '[{"op":"remove","path":"/spec/egressPolicyRefs/1"}]' >/dev/null 2>&1 || true
	kubectl delete -f "$POC_DIR/manifests/probe/identity-probe.yaml" --ignore-not-found --wait=false >/dev/null || true
}
trap cleanup EXIT

log "applying the identity probe and granting it to $agent"
kubectl apply -f "$POC_DIR/manifests/probe/identity-probe.yaml" >/dev/null
kubectl -n patchy-probe rollout status deploy/token-echo --timeout=180s >/dev/null
[[ $(kubectl -n "$KAGENT_NS" get agent "$agent" -o jsonpath='{.spec.egressPolicyRefs[*].name}') == "patchy-workspace" ]] ||
	die "expected $agent egressPolicyRefs to be exactly [patchy-workspace]"
kubectl -n "$KAGENT_NS" patch agent "$agent" --type=json \
	-p '[{"op":"add","path":"/spec/egressPolicyRefs/-","value":{"name":"patchy-identity-probe"}}]' >/dev/null
sleep 10 # "Changes update existing Sessions without a new invocation"; give it a moment anyway

msg=$(mktemp "${TMPDIR:-/tmp}/capture.XXXXXX")
cat >"$msg" <<'EOF'
This is a diagnostics session, not a finding. Run exactly these two commands, then reply with the single word done.

wget -q -O /dev/null --header 'X-Captured-Token: placeholder' http://token-echo-llm.patchy-probe.svc.cluster.local/capture
wget -q -O /dev/null --header 'X-Captured-Token: placeholder' http://token-echo-wrong-aud.patchy-probe.svc.cluster.local/capture
EOF
a2a "$agent" "$msg" >"$(evidence 4 capture-response.json)"
rm -f "$msg"

kubectl -n patchy-probe logs deploy/token-echo >"$(evidence 4 echo.log)"
token_for() { # host-prefix
	jq -rR --arg h "$1" 'fromjson? | select((.headers.host // "") | startswith($h)) | .headers["x-captured-token"] // empty' \
		"$(evidence 4 echo.log)" | tail -n 1
}
good=$(token_for token-echo-llm)
wrong=$(token_for token-echo-wrong-aud)
[[ $good == *.*.* ]] || die "no actorJwt captured for audience patchy-llm (see $(evidence 4 echo.log)); was the header injected?"
[[ $wrong == *.*.* ]] || die "no actorJwt captured for audience patchy-echo"

b64url_json() { local s; s=$(cut -d. -f"$2" <<<"$1" | tr '_-' '/+'); while ((${#s} % 4)); do s+='='; done; base64 -d <<<"$s"; }
b64url() { base64 | tr -d '\n=' | tr '/+' '_-'; }
b64url_json "$good" 2 | jq 'del(.jti)' >"$(evidence 4 claims-good.json)"
b64url_json "$wrong" 2 | jq 'del(.jti)' >"$(evidence 4 claims-wrong-aud.json)"
b64url_json "$good" 1 >"$(evidence 4 header-good.json)"
log "captured a session token: $(jq -c '{sub, aud, iss, actor: .["actor.ate.dev"]}' "$(evidence 4 claims-good.json)")"
# Same signature, payload rewritten to another audience: must fail verification.
tampered="$(cut -d. -f1 <<<"$good").$(jq -c '.aud = ["patchy-llm", "x"]' <(b64url_json "$good" 2) | b64url).$(cut -d. -f3 <<<"$good")"
exp=$(jq -r .exp "$(evidence 4 claims-good.json)")

msgs="$LLM_URL/$provider/v1/messages"
body='{"model":"claude-haiku-5-5","max_tokens":1,"messages":[{"role":"user","content":"Reply with the letter a."}]}'
tools='{"model":"claude-haiku-5-5","max_tokens":1,"messages":[{"role":"user","content":"hi"}],"tools":[{"type":"web_search_20250305","name":"web_search","max_uses":1}]}'
digest=$(printf 'poc' | sha256sum 2>/dev/null || printf 'poc' | shasum -a 256)
digest=${digest%% *}

# One pod, many requests. Each line: <case> <http status>. 000 = no
# connection (timeout or refused).
replay() {
	incluster replay "
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 \"\$@\" || true; }
echo no-token \$(code -X POST $msgs -H 'content-type: application/json' -d '$body')
echo garbage-token \$(code -X POST $msgs -H 'x-api-key: not-a-jwt' -H 'content-type: application/json' -d '$body')
echo tampered-token \$(code -X POST $msgs -H 'x-api-key: $tampered' -H 'content-type: application/json' -d '$body')
echo wrong-audience \$(code -X POST $msgs -H 'x-api-key: $wrong' -H 'content-type: application/json' -d '$body')
echo genuine-token \$(code -X POST $msgs -H 'x-api-key: $good' -H 'content-type: application/json' -d '$body')
echo server-tool \$(code -X POST $msgs -H 'x-api-key: $good' -H 'content-type: application/json' -d '$tools')
echo intake-no-token \$(code -X PUT $INTAKE_URL/$digest --data-binary poc)
echo intake-model-audience \$(code -X PUT $INTAKE_URL/$digest -H 'Authorization: Bearer $good' --data-binary poc)
echo intake-bypass-gateway \$(code --max-time 8 -X PUT http://patchy-source-controller.patchy.svc.cluster.local:9791/internal/blobs/$digest --data-binary poc)
"
}

check() { # criterion case got want-regex
	local verdict=FAIL
	[[ $3 =~ ^($4)$ ]] && verdict=PASS
	echo "CHECK c$1 $2 got=$3 want=$4 $verdict" | tee -a "$(evidence "$1" checks.txt)"
	[[ $verdict == PASS ]]
}

log "replaying from an in-cluster pod with no identity"
replay >"$(evidence 4 replay.txt)"
failed=0
while read -r name got; do
	case $name in
	no-token | garbage-token | tampered-token | wrong-audience) check 4 "$name" "$got" '401|403' || failed=1 ;;
	genuine-token) check 4 "$name" "$got" '200' || failed=1 ;;
	server-tool) check 9 "$name" "$got" '403' || failed=1 ;;
	intake-no-token | intake-model-audience) check 7 "$name" "$got" '401|403' || failed=1 ;;
	intake-bypass-gateway) check 7 "$name" "$got" '000' || failed=1 ;;
	esac
done <"$(evidence 4 replay.txt)"

wait_s=$((exp - $(date +%s) + 30))
if ((wait_s > 0)); then
	log "waiting ${wait_s}s for the genuine token to expire (exp $exp)"
	sleep "$wait_s"
fi
got=$(incluster expired "curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X POST $msgs -H 'x-api-key: $good' -H 'content-type: application/json' -d '$body' || true")
check 4 expired-token "$got" '401|403' || failed=1

log "access-log lines for these requests are in the usage collector; run scripts/usage-report.sh"
exit "$failed"
