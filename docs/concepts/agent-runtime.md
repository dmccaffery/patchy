# Agent runtime decision record

**Status: proposed. The proof of concept is pending.** Nothing described here ships yet. Patchy still runs agents as
Kubernetes Jobs through the [egress broker](../configuration/egress-broker.md), as the [isolation model](isolation.md)
describes.

## Context

Patchy maintains its own agent sandbox and its own egress credential broker:

- the agent Jobs in `internal/jobs`;
- `cmd/agent-runner`, `internal/agentrun`, `internal/runner` and the argv half of `internal/harness`;
- `cmd/egress-broker`, `internal/broker` and most of `internal/provider`.

That is about 6,600 lines outside tests, and most of them are security-sensitive. Investigation and remediation are
separate Jobs, so state has to be handed between them by hand. The future intents work wants a long-lived agent session
per Finding.

Any replacement has to meet the same hard requirements:

- no credential of any kind in the agent's sandbox;
- cost attributed per run, so FindingRollups stay accurate;
- Amazon Bedrock with IRSA or EKS Pod Identity, never static keys;
- both EKS and GKE.

## Decision under evaluation

Run agents on **kagent 1.x** (on Agent Substrate) as one Session per Finding. Replace the broker with a **patchy-owned
agentgateway** that holds every provider credential:

- A declarative Agent, "security-remediation", runs on the claude or codex harness. Investigation is the Session's first
  turn. After approval, remediation is a later message into the same Session. The actor suspends between turns.
- kagent's egress gateway is default-deny. It mints a per-session `actorJwt` (ES256, issued by Substrate) and injects it
  on the actor's model traffic and changeset upload. The actor never holds the token.
- agentgateway verifies that token against Substrate's JWKS and adds or signs the real credential: an API key, SigV4
  through IRSA or Pod Identity for Bedrock, or Workload Identity for Vertex. It writes one OTLP access-log record per
  request with the actor's identity, tokens, and `llm.cost` from a cost catalog. That measured usage replaces the usage
  each CLI reports about itself.
- The repository arrives by a digest-verified fetch from source-controller's artifact server. The fix leaves as an
  `envelope.Changeset` uploaded through agentgateway to source-controller's blob store, and the controller validates and
  pushes it as it does today.

### What gets worse, and why that is acceptable

- **Read-only investigation becomes a prompt instruction.** kagent gives no control over Claude Code's built-in tools,
  and a Session's posture cannot change partway through. This loses one layer of defence in depth, but it was never the
  boundary. The boundary is the missing credential plus restricted egress, and the actor keeps both, now inside gVisor.
  Anything written during investigation can leave only through the changeset intake, which the controller validates and
  the approval gate controls.
- **Budgets are no longer enforced in the pod.** agentgateway has rate limits, not lifetime caps. Patchy keeps a
  cumulative cap per session from the gateway's measured usage and cancels the A2A task when it is reached. A global
  rate limit per actor at agentgateway is the backstop.
- **Maturity.** kagent's Agent API is `v1alpha3`, Substrate is very young, there is no official EKS guide, and
  agentgateway ships breaking changes every release. Hence a proof of concept on both clouds before any code is deleted,
  and a runtime switch (`agent.runtime: jobs | kagent`) during the migration.

## Proof of concept

The kit is in `hack/kagent-poc/`: manifests, the workspace skill, the criterion scripts and their evidence format. Its
README is the runbook. Every criterion must pass on both clouds. **If 1, 2, 4, 5, 6 or 7 fails on either cloud, the
decision is rejected.** Patchy then keeps Jobs and adds `claude --resume` session continuity to them instead.

| #   | Requirement                  | Pass criterion                                                                                                                                 | GKE     | EKS     |
| --- | ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- | ------- | ------- |
| 1   | No credentials               | No Secret, key or cloud identity in actor or pod specs, env or `/data`; worker ServiceAccounts carry no IRSA or Workload Identity annotation   | pending | pending |
| 2   | Bedrock (EKS) / Vertex (GKE) | A streaming, tool-using turn of 10+ minutes completes; throttling and 5xx behave correctly (agentgateway#3818)                                 | pending | pending |
| 3   | Other providers              | Anthropic and Foundry complete a turn; codex completes one over OpenAI and Azure OpenAI Responses with a bearer actorJwt                       | pending | pending |
| 4   | Identity                     | Missing, garbage, tampered, wrong-audience and expired tokens are refused; the access log shows the actor on every request                     | pending | pending |
| 5   | Cost                         | Session tokens and `llm.cost` within 2% of the provider console or CUR, including Bedrock pricing                                              | pending | pending |
| 6   | One session                  | After a 24-hour suspend, the remediation turn resumes with context from turn one                                                               | pending | pending |
| 7   | Files                        | Artifact fetch through EgressPolicy; a 5 MiB changeset lands in the blob store bound to the actor; uploads without the right token are refused | pending | pending |
| 8   | Egress                       | Internet, cluster DNS for other services, metadata endpoints and the API server are unreachable from the actor                                 | pending | pending |
| 9   | Server-side tools            | Anthropic `web_search`/`web_fetch`/`code_execution` are refused at agentgateway, or recorded as an accepted gap                                | pending | pending |
| 10  | Cluster ops                  | Substrate works with the cluster's webhook set (kagent#3196); EKS snapshots on S3 through IRSA                                                 | pending | pending |

Pinned versions: kagent v1.0.1, Substrate v1.0.1, agentgateway v1.7.0, Gateway API v1.7.0, Kubernetes 1.37.

### Already established without a cluster

- Every PoC manifest passes server-side validation against those releases' CRDs, including their CEL rules
  (`hack/kagent-poc/scripts/validate.sh`).
- The workspace skill's changeset round-trips through patchy's real blob handler and decodes strictly as
  `envelope.Changeset`, both directly and through an HTTP proxy. That needs only bash, git and busybox, which is all
  kagent's harness images contain.

### Findings that shape Phase 2

1. The blob store names and serves every blob as a gzip tarball. Changesets need their own kind.
2. Source-controller's internal upload endpoint has no token in any shipped configuration. The intake route needs one,
   so it becomes standard.
3. The remediation report's strict frontmatter needs a `changeset` digest field.
4. agentgateway trusts CAs from ConfigMaps, while Substrate publishes its CA as a ClusterTrustBundle. Production needs a
   sync that survives rotation.
5. The artifact server serves blobs by digest to anything that can reach it, as it does today. Phase 2 decides whether
   intake blobs are readable there at all.

## Phase 2, if the gate passes

1. **Chart.** agentgateway becomes a pinned dependency, and the kagent CRs move into `charts/patchy-config`, behind
   `agent.runtime: jobs | kagent`.
2. **Code.**
   - `internal/session`, the A2A driver;
   - `internal/usagesink`, the OTLP receiver that writes `StageResult.usage` with `source: measured`;
   - `Finding.status.session`;
   - the skills OCI artifact, built by `patchy build`.
3. **Cut over.** One release keeps the default at `jobs`, then the default flips to `kagent`.
4. **Delete,** the release after the flip:
   - the agent runner and the broker;
   - the agent half of `internal/jobs` (evaluation Jobs stay, with their model traffic moved to agentgateway);
   - `internal/envelope`;
   - the broker's chart and kustomize resources.
5. **Docs.** Rewrite the isolation model and the egress-broker page, and record the proof-of-concept evidence here.
