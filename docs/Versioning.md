# Versioning and releases

nuwa is installed from git at a tag and never published to a registry, so a tag is the only way an
app can name a version of nuwa. This page says when the version moves and how a tag is cut.

## What moves the version

nuwa is below 1.0, so a change to the contract an app builds on moves the minor number, and
anything else moves the patch number. 1.0.0 is cut when the owner says the contract is stable.

| Change                                                                                                                                                                                                | Moves |
| ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----- |
| Anything that makes an app's `cdk diff` show a change, or that needs an edit in the app: a renamed or removed config field, a new required field, a changed construct ID, an input the workflow drops | minor |
| A new optional config field, construct option, host script or workflow input that changes nothing for an app that ignores it                                                                          | minor |
| A fix that changes no resource and asks nothing of the app: a script bug, a doc correction, a dependency bump inside the peer range                                                                   | patch |
| Documentation, tests and CI only                                                                                                                                                                      | none  |

A construct ID is a resource identity, so changing one is always a minor change at least, and the
release notes say which apps it replaces resources in. At 1.0 and later, a change that needs an edit
in the app is a major change.

## One rule: `package.json` equals the newest tag

`package.json` and `package-lock.json` always say the version of the newest tag, and the version
and the tag move together. Between releases `main` carries the last release's version, not the next
one.

`scripts/check-version.sh [<tag>]` enforces it. With no argument it fails unless `package.json`,
`package-lock.json` and every pin in the README and the starter `deploy.yml` files name the same
version. With a tag it also fails unless the tag is `v` plus that version. CI runs it on every
change and on every pushed `v*` tag.

## Cutting a release

1. **Merge the changes the release carries.** Each is its own PR. None of them touches the version.
2. **Open the version bump as its own PR**, branched off `main` after those merges. It changes only
   `package.json`, `package-lock.json` and every pin the check names, to the new version, and runs
   `scripts/check-version.sh` and the gate. Its title is `chore: release vX.Y.Z`.
3. **The owner merges the bump.** The owner approves every tag; nobody else cuts one.
4. **Wait for `main`'s CI to pass on the merge commit.**
5. **Tag the merge commit**, annotated, from any checkout, replacing `X.Y.Z`:

   ```bash
   version=X.Y.Z
   git fetch origin main
   release_commit=$(git rev-parse origin/main)
   git show --stat "$release_commit"
   gh run list --workflow CI --commit "$release_commit" --json status,conclusion
   release_worktree=$(mktemp -d)/nuwa-release
   git worktree add --detach "$release_worktree" "$release_commit"
   cd "$release_worktree"
   scripts/check-version.sh "v$version"
   git tag -a "v$version" -m "nuwa v$version" "$release_commit"
   git push origin "v$version"
   gh release create "v$version" --verify-tag --generate-notes --title "nuwa v$version"
   ```

   Read the output of `git show --stat` and `gh run list` before the `git worktree add` line: the
   commit must be the bump's merge commit, and the CI run `completed` with `success`. If either is
   wrong, stop. A pushed tag is never moved or deleted: a mistake is fixed
   by a new patch version.

6. **Confirm the install.** In an empty directory,
   `npm install github:gregunderwood/nuwa#vX.Y.Z` installs a package whose `version` is `X.Y.Z`.

## What a release says it changed

The GitHub release's notes are generated from the merged PRs between the two tags, so every PR
title is written to be read there: conventional-commit subject, then what it changes for an app. A
release that needs an edit in the app names the edit at the top of its notes, written by hand before
the release is published.

## How an app pins nuwa

An app names one version in two places, and they are always the same `vX.Y.Z`:

- `package.json`: `"nuwa": "github:gregunderwood/nuwa#vX.Y.Z"`, because the host scripts come from
  the installed package.
- `.github/workflows/deploy.yml`: `uses: gregunderwood/nuwa/.github/workflows/deploy.yml@vX.Y.Z`.

To move to a new version, the app changes both in one PR and runs `npm install` to refresh its lock
file. It then reads the release notes, runs `npx cdk diff` and expects only what the notes announce,
and deploys through the shared workflow. An app never pins `main` or a branch.
