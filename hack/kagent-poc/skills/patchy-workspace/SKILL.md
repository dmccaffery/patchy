---
name: patchy-workspace
description: >-
  Fetch the repository under investigation into the durable workspace, and package a committed fix as a changeset and
  upload it to patchy. Use when a patchy message asks you to fetch an artifact, or to build and upload a changeset.
---

# patchy workspace

patchy gives you a repository as a digest-pinned tarball and takes your fix back as a changeset. You never hold a forge
credential, and you never push. patchy validates the changeset and opens the pull request itself.

The repository lives at `/data/workspace/repo`. `/data` survives a suspend, so a later message in the same session finds
the checkout and any commits you made where you left them.

## Fetch the repository

When a message gives you an artifact URL, a sha256 and a base SHA, run:

```sh
bash <this skill's directory>/scripts/fetch.sh <artifact-url> <sha256> <base-sha>
```

The script downloads the tarball, refuses it unless its sha256 matches, unpacks it into `/data/workspace/repo`, and
makes a local base commit named after the base SHA. Run it once per session. If `/data/workspace/repo` already exists,
the script leaves it alone and says so.

## Build and upload a changeset

Only when a message asks you to remediate:

1. Create a branch from the base commit and commit your fix on it with an ordinary `git commit` and a clear message.
   Several commits are fine; patchy squashes them into one.
2. Run:

   ```sh
   bash <this skill's directory>/scripts/changeset.sh <branch> <base-sha> <intake-url>
   ```

3. The script prints `changeset sha256=<digest> bytes=<n>` on success. Put that digest in your final report exactly as
   printed.

The script exits non-zero, with a reason on stderr, when the branch has no changes, a change is a submodule, the content
exceeds the cap (5 MiB by default), or the upload is refused. Report the reason; do not try to work around it.
