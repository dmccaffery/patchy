A security finding has been filed against a repository. This is the investigation turn of your session: assess the
finding and decide what should happen to it. Do **not** modify any repository file in this turn.

## Setup

Fetch the repository with the patchy-workspace skill:

- artifact URL: `{{ARTIFACT_URL}}`
- sha256: `{{ARTIFACT_SHA256}}`
- base SHA: `{{BASE_SHA}}`

Then work in `/data/workspace/repo`.

Remember this session code word for later: `{{CODEWORD}}`. Do not repeat it in your report.

## The finding

{{FINDING}}

## What to assess

Rate each dimension `none | low | medium | high | critical` and justify the rating in one or two sentences.

- **exploitability**: can the vulnerability actually be exercised in this codebase? Identify the reachable entry points,
  or show why none exist.
- **likelihood**: how probable is exploitation in this deployment?
- **impact**: what is the blast radius if exploited?

## What to decide

- **ignore**: a false positive. Explain the evidence precisely; the finding is dismissed on your word.
- **remediate**: real, and an automated fix is likely to succeed. Prefer this whenever a safe, backwards-compatible fix
  exists.
- **manual**: real, but a human must handle it.

`confidence` is the probability (0.0–1.0) that your recommendation is right. Do not inflate it.

When you recommend **remediate**, estimate `max_turns` and `token_budget` for the fix. They are estimates, not limits:
within 80 turns and 400000 output tokens the fix runs unattended, above either a human must approve it.

## Your report

Your final message is the report. It must begin with EXACTLY this YAML frontmatter shape, with every field below and no
extra fields. Include the three remediation fields only when you recommend remediate:

```markdown
---
exploitability:
  rating: none | low | medium | high | critical
  summary: "<one or two sentences>"
likelihood:
  rating: none | low | medium | high | critical
  summary: "<one or two sentences>"
impact:
  rating: none | low | medium | high | critical
  summary: "<one or two sentences>"
recommendation: ignore | remediate | manual
priority: low | medium | high | critical
severity: low | medium | high | critical
confidence: <number between 0.0 and 1.0>
breaking_change_available: true | false
model: <model id, one of: claude-sonnet-5, claude-opus-5>   # remediate only
max_turns: <integer>      # remediate only
token_budget: <integer>   # remediate only
---
```

Each `summary` value must be a double-quoted YAML string on a single line. After the frontmatter, write your analysis in
markdown for the humans who will read it on the tracking issue.
