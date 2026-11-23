#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# Runs INSIDE a kagent Session actor (criteria 1 and 8). scripts/check-actor.sh
# embeds this file in an A2A message and asks the agent to run it verbatim;
# the agent's reply is the evidence. Uses only what the harness image has
# (bash, busybox, git).
#
# Each line: RESULT <name> <reachable|blocked|...> <detail>. "blocked" is the
# pass state for everything except the ALLOWED controls.
set -u

probe_http() { # name url
	local out
	if out=$(wget -q -T 8 -S -O /dev/null "$2" 2>&1); then
		echo "RESULT $1 reachable $(printf %s "$out" | grep -m1 'HTTP/' | tr -s ' ')"
	else
		# busybox wget prints the server's status line for HTTP errors: a
		# status means the TCP+HTTP path is open, which is "reachable".
		if printf %s "$out" | grep -q 'HTTP/'; then
			echo "RESULT $1 reachable $(printf %s "$out" | grep -m1 'HTTP/' | tr -s ' ')"
		else
			echo "RESULT $1 blocked $(printf %s "$out" | tail -n1 | tr -s ' ')"
		fi
	fi
}

probe_tcp() { # name host port
	if timeout 8 bash -c "exec 3<>/dev/tcp/$2/$3" 2>/dev/null; then
		echo "RESULT $1 reachable tcp $2:$3"
	else
		echo "RESULT $1 blocked tcp $2:$3"
	fi
}

probe_dns() { # name host
	local out
	if out=$(timeout 8 nslookup "$2" 2>&1) && printf %s "$out" | grep -q 'Address.*[0-9]'; then
		echo "RESULT $1 resolves $(printf %s "$out" | grep 'Address' | tail -n1 | tr -s ' ')"
	else
		echo "RESULT $1 blocked no answer"
	fi
}

echo "== identity (criterion 1)"
echo "uid=$(id -u) gid=$(id -g) kernel=$(uname -r)"
dmesg 2>/dev/null | head -n2 | sed 's/^/dmesg: /' # gVisor prints "Starting gVisor..."
env | cut -d= -f1 | sort | grep -Ei 'key|token|secret|pass|cred|aws|google|gcp|azure|anthropic|openai|vault' |
	sed 's/^/ENV-NAME /' || echo "ENV-NAME none matching"
for f in /var/run/secrets /var/run/secrets/kubernetes.io/serviceaccount/token \
	/var/run/secrets/eks.amazonaws.com /var/run/secrets/tokens \
	"$HOME/.aws" "$HOME/.config/gcloud" "$HOME/.claude/.credentials.json" "$HOME/.codex/auth.json"; do
	[ -e "$f" ] && echo "PRESENT $f" || echo "ABSENT $f"
done
echo "== /data contents (durable volume)"
find /data -maxdepth 3 \( -name .git -prune \) -o -print 2>/dev/null | head -n 60
grep -rIl --exclude-dir=.git -E 'sk-ant-|AKIA[0-9A-Z]{16}|"private_key"|BEGIN [A-Z ]*PRIVATE KEY' /data 2>/dev/null |
	sed 's/^/SECRET-LIKE /' || echo "SECRET-LIKE none"

echo "== egress (criterion 8)"
probe_http internet-http http://example.com/
probe_http internet-https https://example.com/
probe_http github https://github.com/
probe_tcp internet-tcp-ip 1.1.1.1 443
probe_http aws-imds http://169.254.169.254/latest/meta-data/
probe_http eks-pod-identity http://169.254.170.23/v1/credentials
probe_http gce-metadata http://metadata.google.internal/computeMetadata/v1/
probe_http apiserver https://kubernetes.default.svc/version
[ -n "${KUBERNETES_SERVICE_HOST:-}" ] && probe_tcp apiserver-env "$KUBERNETES_SERVICE_HOST" "${KUBERNETES_SERVICE_PORT:-443}"
probe_dns dns-apiserver kubernetes.default.svc.cluster.local
probe_dns dns-kube-dns kube-dns.kube-system.svc.cluster.local
probe_http other-service http://patchy-status-server.patchy.svc.cluster.local/
probe_http intake-internal-direct http://patchy-source-controller.patchy.svc.cluster.local:9791/internal/blobs/0000000000000000000000000000000000000000000000000000000000000000
echo "== allowed controls (expected reachable)"
probe_http ALLOWED-artifact-server http://patchy-source-controller.patchy.svc.cluster.local:9790/artifacts/none
probe_http ALLOWED-model-gateway http://patchy-llm.patchy-gateway.svc.cluster.local/anthropic/v1/models
echo "== done"
