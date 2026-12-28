# Working on nuwa

[Developing nuwa](README.md#developing-nuwa) has the setup, the commands and the rule about
construct IDs. [Versioning and releases](docs/Versioning.md) says how a release is cut.

## From issue to merge

Changes follow the ptah cycle. ptah is a private maintainer tool: you do not need it to use,
build or test nuwa, so it never goes into `package.json` or a CI workflow.

1. Open an issue for anything bigger than a typo.
2. Plan its evidence on the issue before building (`ptah:plan-showcase`).
3. Build on a branch named `<issue#>-<short-slug>` off `main`, one PR per issue.
4. Run every command in `gate.commands` in [ptah.config.json](ptah.config.json), then open the PR
   with its evidence (`ptah:open-pr`). `ptah doctor` is the maintainer's check: skip it if you do
   not have ptah.
5. Someone other than the author reviews it in rounds (`ptah:review-round`), then presents it
   (`ptah:present`).
6. The owner merges.

`.claude/settings.json` pins the plugin to one ptah release, and `ptah doctor`, the last command of
the gate, fails when that pin and the installed tools differ.

This repository is public: keep private hosts, addresses, people and account IDs out of files,
issues, PRs and recordings.
