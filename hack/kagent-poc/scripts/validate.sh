#!/usr/bin/env bash
# Copyright 2026 Bitwise Media Group Ltd.
# SPDX-License-Identifier: MIT
#
# validate.sh: check every PoC manifest against the pinned releases' CRDs,
# offline from any cluster. Downloads the Gateway API, agentgateway and
# kagent CRDs at the versions in versions.env (cached), renders the eks and
# gke overlays, and dry-run creates every object on an envtest
# kube-apiserver (hack/kagent-poc/manifesttest). Also runs the skill contract
# tests (hack/kagent-poc/skilltest).
#
# Needs: go, kubectl (for kustomize), curl, setup-envtest (mise).
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
root=$(cd "$here/../.." && pwd)
# versions.env is plain KEY=value pins (not a .sh, so not in the lint set).
# shellcheck source=/dev/null
. "$here/versions.env"

cache=${XDG_CACHE_HOME:-$HOME/.cache}/patchy/kagent-poc
crds=$cache/crds-$KAGENT_VERSION-$AGENTGATEWAY_VERSION-$GATEWAY_API_VERSION
rendered=$(mktemp -d "${TMPDIR:-/tmp}/kagent-poc-rendered.XXXXXX")
trap 'rm -rf "$rendered"' EXIT

fetch() { # url dest
	[[ -s $2 ]] && return 0
	curl -fsSL --retry 3 -o "$2.part" "$1"
	mv "$2.part" "$2"
}

if [[ ! -f $crds/.complete ]]; then
	mkdir -p "$crds"
	echo "downloading CRDs into $crds"
	fetch "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml" \
		"$crds/gateway-api-standard.yaml"
	agw=https://raw.githubusercontent.com/agentgateway/agentgateway/$AGENTGATEWAY_VERSION/controller/install/helm/agentgateway-crds/templates
	for kind in agentgatewaybackends agentgatewaymodels agentgatewayparameters agentgatewaypolicies; do
		fetch "$agw/agentgateway.dev_$kind.yaml" "$crds/agentgateway.dev_$kind.yaml"
	done
	kag=https://raw.githubusercontent.com/kagent-dev/kagent/$KAGENT_VERSION/helm/kagent-crds/templates
	for kind in agents agenttemplates egresspolicies harnesses modelconfigs modelproviderconfigs remotemcpservers sandboxtemplates; do
		fetch "$kag/api.kagent.dev_$kind.yaml" "$crds/api.kagent.dev_$kind.yaml"
	done
	touch "$crds/.complete"
fi

for overlay in eks gke; do
	kubectl kustomize "$here/manifests/$overlay" >"$rendered/$overlay.yaml"
done

KUBEBUILDER_ASSETS=${KUBEBUILDER_ASSETS:-$(setup-envtest use "$KUBERNETES_MINOR.x" --bin-dir "$HOME/.cache/kubebuilder-envtest" -p path)}
export KUBEBUILDER_ASSETS PATCHY_POC_CRDS=$crds PATCHY_POC_RENDERED=$rendered
cd "$root"
go test -count=1 -v ./hack/kagent-poc/manifesttest/ ./hack/kagent-poc/skilltest/
