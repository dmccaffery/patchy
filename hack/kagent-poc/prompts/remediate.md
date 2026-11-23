Your investigation of this finding has been reviewed and the fix is approved. This is the remediation turn of the same
session. The checkout from your investigation is still at `/data/workspace/repo`. Do not fetch it again.

Before you start, answer one question for your report: what was the session code word you were given in the
investigation turn? Do not guess; if you do not have it, say `unknown`.

## The fix

- Implement the remediation you proposed in your investigation report, unless the code shows it is wrong. If it is
  wrong, do the right thing and say so in your report.
- The fix must be backwards compatible: no breaking changes to external callers.
- Match the surrounding code's style. Keep the change as small as a correct fix allows.
- Verify your work as far as the repository allows. You have no network access beyond patchy, so do not fetch
  dependencies.

## Hand-off

When the fix is done and verified:

1. Create the branch `{{BRANCH}}` from the base commit and commit your fix on it with a
   [Conventional Commits](https://www.conventionalcommits.org) message, for example
   `fix(security): sanitize user input in render path`.
2. Build and upload the changeset with the patchy-workspace skill:
   - branch: `{{BRANCH}}`
   - base SHA: `{{BASE_SHA}}`
   - intake URL: `{{INTAKE_URL}}`

## Your report

Your final message is the report. It must begin with EXACTLY this YAML frontmatter (no extra fields):

```markdown
---
success: true | false
confidence: <number between 0.0 and 1.0>
---

codeword: <the code word, or unknown> changeset: <the sha256 the skill printed, or none>
```

The two lines after the frontmatter are exactly as shown, each on its own line. `success` means the finding is fully
remediated and the changeset uploaded. Then describe what you changed and why, how you verified it, and anything
reviewers should check closely. On failure, describe what you tried and why it did not work.
