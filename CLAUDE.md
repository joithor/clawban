# Clawban: notes for agents

## Merging to `main` ships to every installed copy

A push or merge to `main` is a release. CI runs on Sid's Mac (self-hosted runner `clawban-build-mac`, never
GitHub-hosted runners): after the tests pass, job `release` in `.github/workflows/ci.yml` runs `scripts/publish-update.sh`, and installed copies offer the
update within 30 min. It only ships when something the app is built from changed since the last release
(`scripts/ci-release-plan.sh -v` shows the plan); docs, tests and CI changes ship nothing.

- Only push to `main` what you're happy to have on every install within the hour.
- `[skip release]` in a commit message (or a `Release: none` line) keeps that commit from triggering a release.
- Don't also run `scripts/publish-update.sh` by hand after pushing; check `gh run list --workflow ci.yml -L 3`.

Details, the runner setup and the Sparkle key: `docs/releasing.md`.
