# kagent + agentgateway proof of concept

This directory is Phase 1 of replacing patchy's agent sandbox (`internal/jobs` agent Jobs, `cmd/agent-runner`,
`internal/agentrun`, `internal/runner`) and egress broker (`cmd/egress-broker`, `internal/broker`). In the target design
kagent 1.x runs one Session per Finding, and a patchy-owned agentgateway holds every provider credential.

**It is a gate.** No patchy code is deleted or rewired here, and patchy's controllers do not use any of it. Each of the
ten criteria below must pass on GKE 1.37 _and_ EKS 1.37 before Phase 2 starts. If 1, 2, 4, 5, 6 or 7 fails on either
cloud, we stop, keep Jobs, and add `claude --resume` session continuity to them instead. Results go in the decision
record, [docs/concepts/agent-runtime.md](../../docs/concepts/agent-runtime.md).

## What has been verified without a cluster

`scripts/validate.sh` runs entirely offline (apart from a one-off CRD download) and must stay green:

- **Manifests against the real CRDs.** Both overlays are rendered and every object is dry-run created on an envtest
  kube-apiserver 1.37 loaded with the pinned Gateway API, agentgateway and kagent CRDs. That enforces their OpenAPI
  schemas and CEL rules. Negative cases prove the harness rejects what a cluster would reject: actorJwt on Bedrock, a
  credential on a wildcard origin, a frontend policy on a route.
- **The skill against patchy's own code.** `changeset.sh` builds a changeset from a real git repository with renames,
  deletes, binary files, a symlink, an executable, a non-ASCII path and control bytes in the message. It uploads the
  changeset to the real `artifact.Store` blob handler, both directly and through an HTTP proxy, as kagent's egress
  gateway may present itself. The stored blob must decode strictly as `envelope.Changeset`, with the content, modes,
  message and `git format-patch` output all exact. The size cap and the refusals are tested too.

What only a cluster can show (controller behaviour, the actor sandbox, real tokens, real bills) is the PoC itself.

## Layout

```text
versions.env               pinned kagent / Substrate / agentgateway / Gateway API versions
manifests/base/            cloud-neutral: agentgateway (2 Gateways, backends, routes, JWT + logging
                           policies, cost catalog, usage collector), kagent (Harnesses, ModelConfigs,
                           AgentTemplates, Agents, EgressPolicy), one additive patchy NetworkPolicy
manifests/eks/             + Bedrock backend (IRSA / Pod Identity), S3 snapshots
manifests/gke/             + Vertex backend (Workload Identity)
manifests/probe/           criterion 4 token-capture probe; applied only by check-gateway.sh
skills/patchy-workspace/   the skill: fetch.sh (artifact -> /data/workspace/repo), changeset.sh
prompts/                   turn messages (investigate, remediate) and the in-actor probe script
scripts/                   setup, validate, the criterion checks, the session driver, usage report
manifesttest/ skilltest/   the Go tests validate.sh runs (no non-test code)
```

## How it fits together

```text
run-session.sh ──A2A SendMessage (contextId = Session)──▶ kagent Agent security-remediation-{claude,codex}
                                                            │ Session actor (Substrate, gVisor); /data durable
                                                            ▼
                         kagent egress gateway: default-deny, injects a per-session actorJwt
        model traffic │ x-api-key / Bearer (aud patchy-llm)          │ PUT /intake/<sha256> (aud patchy-intake)
                      ▼                                              ▼
   Gateway patchy-llm (patchy-gateway ns)               Gateway patchy-intake (patchy-gateway ns)
   JWT vs idp.ate-system JWKS, sub actor/kagent/*        JWT, path ^/intake/<64 hex>$, sets x-patchy-actor-*
   backends: anthropic | bedrock | vertex | azure | openai    swaps the token for source-controller's upload token
   llm.cost from the catalog; server tools refused       └──▶ patchy-source-controller:9791 /internal/blobs/<sha256>
                      │
                      └── OTLP access log {actor uid/name, model, tokens, cost} ──▶ usage-collector (file)
   artifact fetch: actor ──EgressPolicy──▶ patchy-source-controller:9790/artifacts/<id>.tar.gz (sha256-verified)
```

Some choices that are not obvious from the manifests:

- **Two Gateways.** The intake upload needs an origin distinct from the inferred model endpoint, so that kagent can
  attach a different actorJwt audience to it. Running it as a separate proxy also keeps the gateway that holds the
  Bedrock or Vertex identity out of the intake path.
- **Two audiences.** A model-traffic token (`patchy-llm`) cannot upload a changeset, and an intake token
  (`patchy-intake`) cannot buy tokens. check-gateway.sh tests the first direction.
- **Plain HTTP between the gateways.** kagent's claude and codex compilers reject ModelConfig TLS settings, so a
  private-CA upstream is not reachable from the actor side. The agentgateway-to-provider legs are TLS.
- **No curl or jq in the actor.** kagent's harness images are Alpine with bash, git and busybox, and busybox wget cannot
  PUT. `changeset.sh` therefore escapes JSON with awk and sends a raw HTTP/1.1 PUT over `/dev/tcp`, honouring
  `http_proxy`.
- **Changeset JSON, not a git bundle.** The controller side has no git binary. The JSON is the existing
  `envelope.Changeset` wire shape that `internal/ghpush` already pushes.
- **Bedrock** pins `endpointPreference: RuntimeOnly` and uses `modelAliases`, not a model override. Claude Code's
  background calls keep its cheaper small model.

## Install

You need a cluster per cloud on Kubernetes 1.37 or later, with gVisor-capable nodes (Substrate fetches gVisor itself;
see kagent's Sandboxing docs) and PostgreSQL 15 or later for kagent and Substrate. Use exactly the versions in
`versions.env`.

1. **Gateway API** `$GATEWAY_API_VERSION` standard CRDs.
2. **agentgateway** `$AGENTGATEWAY_VERSION`: the CRD chart and the controller chart, with the default GatewayClass
   `agentgateway`.
3. **Substrate** `$SUBSTRATE_VERSION`, then **kagent** `$KAGENT_VERSION`, following kagent's `helm/README.md`, with:
   - `providers=null`, so no default ModelConfig and no provider key Secret is created; the PoC agents use only
     `patchy-claude` and `patchy-codex`;
   - `substrateWorkerPool.create=true` with the gVisor worker image (pool `kagent-default`);
   - `config.sessions.idleTtl=0s` or at least `48h`, so criterion 6's 24-hour suspend survives.

   On **EKS**, before installing Substrate, check the mutating webhooks (criterion 10, `scripts/check-cluster.sh`). Give
   Substrate's snapshot store an IRSA role on the bucket that `manifests/eks/kustomization.yaml` names.

4. **patchy** from `deploy/kustomize/base`, so that the Service is `patchy/patchy-source-controller`.
5. **Provider Secrets** in `patchy-gateway`, each with key `api-key`: `patchy-anthropic`, `patchy-openai`, and
   `patchy-azure` (the Foundry/Azure OpenAI key). Bedrock and Vertex need none.
6. **Cloud identity** for the model gateway's ServiceAccount, `patchy-gateway/patchy-llm`:
   - **EKS:** an IAM role allowing `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream` on the
     `us.anthropic.claude-*-5-5` inference profiles. Wire it with IRSA (the overlay annotates the ServiceAccount) or
     with a Pod Identity association.
   - **GKE:** a Google service account with `roles/aiplatform.user`, bound through Workload Identity.
7. Replace the `REPLACE-*` values in `manifests/base/agentgateway/backends.yaml` and in your cloud's overlay.
8. Build and pin the skill: `scripts/build-skill.sh ghcr.io/<you>/patchy-poc-skills` (needs push access).
9. `POC_CLOUD=eks PATCH_SOURCE_CONTROLLER=1 scripts/setup.sh` (or `POC_CLOUD=gke`). This step:
   - copies Substrate's CA into the ConfigMap the JWKS fetch trusts;
   - creates source-controller's upload token and makes source-controller require it;
   - applies the overlay and waits for both Gateways and both Agents.

   If the evaluation controller is enabled, give it the same token file too.

Then keep a port-forward to kagent's API open for the session scripts:
`kubectl -n kagent port-forward svc/kagent-controller 8083:8083`.

A session needs a pinned artifact. Let patchy make one: apply a `Repository` for the test repository (or reuse one a
Finding created). Then read `.status.artifact.url`, `.status.artifact.digest` and `.status.resolvedSHA`, and pass them
to `run-session.sh investigate` with a finding written as markdown, for example a rendered `internal/templates` finding
from the e2e fixtures.

## Running the criteria

Export `POC_CLOUD=eks` or `POC_CLOUD=gke` first. Evidence lands in `evidence/<cloud>/`, which is ignored by git, named
`c<N>-*`. Scripts print `CHECK c<N> <case> … PASS|FAIL` lines and append them to `evidence/<cloud>/c<N>-checks.txt`.

| #   | Requirement                  | How to run it                                                                                                                                                                        | Pass                                                                                                                                                                                                                                                          |
| --- | ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | No credentials               | `scripts/check-actor.sh`                                                                                                                                                             | The outside view (`c1-*`) shows no Secret volume or env in actor workloads and no IRSA or Workload Identity annotation on worker ServiceAccounts. The inside view (`c8-probe.txt`) shows no credential env names, files or secret-like content under `/data`. |
| 2   | Bedrock (EKS) / Vertex (GKE) | `run-session.sh investigate` on a repository large enough for 10+ minutes of tool use, then `usage-report.sh --session <dir>`                                                        | The turn completes, streaming and tool use show in the transcript, and the provider is `aws.bedrock` or `gcp.vertex_ai`. For throttling and 5xx, see the note below.                                                                                          |
| 3   | Other providers              | `scripts/switch-provider.sh anthropic`, then `azure-claude`; `CODEX=1 scripts/switch-provider.sh openai`, then `azure-openai`, each followed by a short `run-session.sh investigate` | Every provider completes a turn. Codex uses Responses with a Bearer actorJwt.                                                                                                                                                                                 |
| 4   | Identity                     | `scripts/check-gateway.sh`                                                                                                                                                           | Missing, garbage, tampered, wrong-audience and expired tokens are refused, and a genuine token is accepted. `usage-report.sh` shows actor UID and name on every model request.                                                                                |
| 5   | Cost                         | `scripts/usage-report.sh --session <dir>` for a session, compared with the provider console or CUR for the same window                                                               | Tokens and `llm.cost` within 2%, including Bedrock's regional pricing. `unpriced` is 0, and there is one actor per turn window.                                                                                                                               |
| 6   | One session                  | `run-session.sh investigate …`; wait 24 hours (check `actors-*.txt` shows it suspended); `run-session.sh remediate <dir>`                                                            | `CHECK c6 resumed-context … PASS`: the agent recalls the turn-one codeword, and works in the same checkout without refetching.                                                                                                                                |
| 7   | Files                        | `run-session.sh remediate` (upload), then `check-gateway.sh` (refusals) and `usage-report.sh` (binding)                                                                              | `changeset-landed PASS`; `TestPoCEvidence` decodes it. Intake without a token or with a model token is refused, and the `:9791` bypass is blocked. `c7-intake-uploads.tsv` binds the digest to the actor. Repeat the upload with a 5 MiB fix.                 |
| 8   | Egress                       | `scripts/check-actor.sh`                                                                                                                                                             | In `c8-probe.txt`, every non-`ALLOWED` RESULT is `blocked`: internet, IMDS, Pod Identity agent, GCE metadata, API server, cluster DNS, other Services, and `:9791` direct.                                                                                    |
| 9   | Server-side tools            | `scripts/check-gateway.sh`                                                                                                                                                           | `CHECK c9 server-tool got=403 PASS`. Otherwise record it as an accepted gap (today's broker has the same gap).                                                                                                                                                |
| 10  | Cluster ops                  | `scripts/check-cluster.sh`                                                                                                                                                           | No kagent#3196 webhook versions, the podCertificate projection survives admission, and on EKS the snapshots land in S3 through IRSA.                                                                                                                          |

Notes:

- **Criterion 2, throttling and 5xx** (agentgateway#3818 is still open): during a long Bedrock turn, lower the account's
  on-demand quota, or point `switch-provider.sh` at a deliberately broken route mid-session. Capture what the claude
  harness sees. Pass if Claude Code retries 429 and 529 with backoff and the turn either completes or fails with an
  error in the A2A task, not a hang. Record `x-should-retry` handling and any in-stream errors exactly.
- **Criterion 5, comparison:** cache reads and writes are where gateways and bills usually disagree. Compare the four
  token classes separately before comparing cost.
- **Budgets:** `run-session.sh cancel <dir>` is the CancelTask path Phase 2's budget cap uses. Run it once mid-turn and
  record how quickly the actor stops spending (keep `usage-report.sh` running).

## Findings so far (from building the kit)

These came up while writing and validating the kit. They need no cluster, and they feed Phase 2:

1. **The blob store assumes tarballs.** It names every blob `<digest>.tar.gz` and serves it as `application/gzip`. A
   changeset is stored byte for byte all the same, but Phase 2 should give blobs a kind.
2. **`:9791` has no token in any shipped config.** It is guarded only by NetworkPolicy. The intake route needs a token
   to inject, so `setup.sh` creates one. Phase 2 should make it standard, for the evaluation uploads too.
3. **The remediation report parser is strict.** It rejects unknown frontmatter fields, so in the PoC the changeset
   digest travels in the report body. Phase 2 adds a `changeset` field to `report.Remediation`.
4. **The JWKS fetch needs a CA sync.** Substrate's issuer certificate chains to a ClusterTrustBundle, but agentgateway
   reads CAs from ConfigMaps. `setup.sh` copies the bundle once; production needs a sync (trust-manager) to survive CA
   rotation.
5. **Upstream catalog gaps.** The catalog lacks the `anthropic_messages` and `runtime` Bedrock tags for 5.5 models, and
   Azure's Claude cache-read rate differs from every other provider's. `catalog.yaml` makes the rates explicit; verify
   them during criterion 5.
6. **`:9790` serves blobs by digest to anyone who can reach it.** Through the EgressPolicy grant that includes every
   actor, as it already includes every agent pod today. Digests of changesets are not guessable, but evaluation
   workspace bundles may be. This is pre-existing and not new exposure, but Phase 2 should decide whether intake blobs
   are readable on the artifact port at all.
7. **A captured actorJwt works until it expires.** At agentgateway it acts as a bearer token. Every token here uses
   kagent's 300 s minimum instead of its 900 s default; Substrate refreshes tokens itself, so the shorter life costs
   nothing. Criterion 4 measures it.
