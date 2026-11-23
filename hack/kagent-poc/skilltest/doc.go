// Copyright 2026 Bitwise Media Group Ltd.
// SPDX-License-Identifier: MIT

// Package skilltest checks the kagent proof-of-concept's patchy-workspace
// skill against the code it must stay compatible with. The skill's
// changeset.sh runs inside a kagent Session actor, where there is no Go and
// no curl, so it rebuilds internal/agentrun's changeset in bash and uploads it
// over a raw HTTP/1.1 connection. These tests run the real script against a
// real git repository and patchy's real blob handler (artifact.Store's
// InternalHandler), both directly and through an HTTP proxy, then decode the
// stored blob as an envelope.Changeset. The package has no non-test code.
package skilltest
