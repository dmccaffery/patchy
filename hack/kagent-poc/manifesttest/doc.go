// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

// Package manifesttest validates the kagent proof-of-concept manifests
// against the real CRDs of the pinned kagent, agentgateway and Gateway API
// releases. It applies each rendered overlay to an envtest kube-apiserver with
// server-side dry run, so OpenAPI schemas and the CRDs' CEL rules (for
// example "Bedrock does not support actorJwt", or "the frontend field can only
// target a Gateway") are enforced exactly as a cluster would enforce them.
// Nothing is reconciled: controller-level semantics are what the PoC itself
// tests.
//
// Run it with scripts/validate.sh, which downloads the CRDs and renders the
// overlays. The test skips without KUBEBUILDER_ASSETS and PATCHY_POC_CRDS.
// The package has no non-test code.
package manifesttest
