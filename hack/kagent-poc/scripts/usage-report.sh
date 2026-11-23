#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# usage-report.sh [--session <session-dir>]
#
# Criterion 5 (and the actor binding in 7). Pulls agentgateway's OTLP access
# log out of the usage collector, flattens each record to one JSON object,
# and totals tokens and llm.cost per actor and model. This is what Phase 2's
# internal/usagesink will compute.
#
# With --session, only records inside that session's turn windows count, and
# each turn is totalled separately. Exactly one actor name should appear per
# session; more than one means the turn-window attribution is ambiguous.
#
# Compare the totals with the provider's own numbers for the same window:
#   Anthropic  console usage page, filtered to the API key agentgateway uses
#   Bedrock    CUR line items for the model gateway's account and region
#              (lineItem/UsageType *-input-tokens, *-output-tokens, cache)
#   Vertex     Cloud Billing export, SKU per model
# Pass: tokens and cost within 2%.
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "$(dirname "$0")/lib.sh"
need kubectl jq
session=
[[ ${1:-} == --session ]] && session=${2:?--session needs a directory}

raw=$(evidence 5 access-log.jsonl)
flat=$(evidence 5 access-log.flat.jsonl)
log "copying the access log out of the usage collector"
# The glob and $(...) expand in the reader container, not here.
# shellcheck disable=SC2016
kubectl -n "$GATEWAY_NS" exec deploy/usage-collector -c reader -- \
	sh -c 'cat $(ls -1tr /var/lib/usage/access*.jsonl)' >"$raw"

# OTLP JSON -> {time, <attribute>: <value>, ...}, one line per log record.
jq -c '
	def val: if has("stringValue") then .stringValue
		elif has("intValue") then (.intValue | tonumber)
		elif has("doubleValue") then .doubleValue
		elif has("boolValue") then .boolValue
		else tostring end;
	.resourceLogs[]?.scopeLogs[]?.logRecords[]? |
	{time: ((.timeUnixNano // .observedTimeUnixNano // "0") | tonumber / 1e9 | floor | todate)}
	+ ([.attributes[]? | {(.key): (.value | val)}] | add // {})
' "$raw" >"$flat"
log "$(wc -l <"$flat" | tr -d ' ') records in $flat"

summarise() { # jq filter over records -> table
	jq -s -r "$1"'
		| group_by([."patchy.actor.name" // "-", ."gen_ai.provider" // "-", ."gen_ai.response.model" // ."gen_ai.request.model" // "-"])
		| map({
			actor: (.[0]."patchy.actor.name" // "-"), uid: (.[0]."patchy.actor.uid" // "-"),
			provider: (.[0]."gen_ai.provider" // "-"),
			model: (.[0]."gen_ai.response.model" // .[0]."gen_ai.request.model" // "-"),
			requests: length,
			input: (map(."gen_ai.usage.input_tokens" // 0) | add),
			output: (map(."gen_ai.usage.output_tokens" // 0) | add),
			cache_read: (map(."gen_ai.usage.cache_read_tokens" // 0) | add),
			cache_write: (map(."gen_ai.usage.cache_creation_tokens" // 0) | add),
			cost_usd: (map(."patchy.cost.usd" // 0) | add),
			unpriced: (map(select(."gen_ai.provider" != null and ."patchy.cost.usd" == null)) | length),
			first: (map(.time) | min), last: (map(.time) | max)})
		| (["actor", "uid", "provider", "model", "req", "input", "output", "cache_r", "cache_w", "cost_usd", "unpriced", "first", "last"] | @tsv),
		  (.[] | [.actor, .uid, .provider, .model, .requests, .input, .output, .cache_read, .cache_write, (.cost_usd * 1e6 | round / 1e6), .unpriced, .first, .last] | @tsv)
	' "$flat"
}

if [[ -z $session ]]; then
	summarise 'map(select(."gen_ai.provider" != null))' | tee "$(evidence 5 by-actor.tsv)" | column -t -s $'\t'
else
	for turn in "$session"/*-turn.json; do
		name=$(basename "$turn" -turn.json)
		start=$(jq -r .start "$turn") end=$(jq -r .end "$turn")
		echo "== $name  $start .. $end"
		summarise "map(select(.\"gen_ai.provider\" != null and .time >= \"$start\" and .time <= \"$end\"))" |
			tee "$session/usage-$name.tsv" | column -t -s $'\t'
		actors=$(jq -s -r --arg s "$start" --arg e "$end" \
			'map(select(."gen_ai.provider" != null and .time >= $s and .time <= $e) | ."patchy.actor.name") | unique | length' "$flat")
		echo "CHECK c5 $name single-actor-in-window actors=$actors $([[ $actors == 1 ]] && echo PASS || echo FAIL)" |
			tee -a "$(evidence 5 checks.txt)"
	done
fi

# Criterion 7: which actor uploaded which changeset. The digest is the path
# component; the actor fields were stamped by the gateway from the verified JWT.
jq -r 'to_entries | map(select((.value | type) == "string" and (.value | test("^/intake/[0-9a-f]{64}$")))) as $p
	| select($p | length > 0)
	| [.time, ($p[0].value | ltrimstr("/intake/")), (."patchy.actor.name" // "-"), (."patchy.actor.uid" // "-"),
	   ((."http.status" // ."http.response.status_code" // "-") | tostring)] | @tsv' "$flat" |
	tee "$(evidence 7 intake-uploads.tsv)" | { echo "== intake uploads (time, digest, actor, uid, status)"; cat; }
