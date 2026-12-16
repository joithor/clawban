# Clawban: notes for agents

## Merging to `main` ships to every installed copy

A push or merge to `main` is a release. CI runs on Sid's Mac (self-hosted runner `clawban-build-mac`, never
GitHub-hosted runners): after the tests pass, job `release` in `.github/workflows/ci.yml` runs `scripts/publish-update.sh`, and installed copies offer the
update within 30 min. It only ships when something the app is built from changed since the last release
(`scripts/ci-release-plan.sh -v` shows the plan); docs, tests and CI changes ship nothing.

- Only push to `main` what you're happy to have on every install within the hour.
- `[skip release]` in a commit message (or a `Release: none` line) keeps that commit from triggering a release, but `scripts/ci-release-plan.sh` sweeps earlier commits since the last tag — for multi-PR epics (such as `feat/rex-runtime`), land staged PRs onto the integration branch first and open **one** consolidated PR to `main` once closing sweeps pass.
- Don't also run `scripts/publish-update.sh` by hand after pushing; check `gh run list --workflow ci.yml -L 3`.
- Contributors without the release Apple Development signing identity can run tests and local builds with ad-hoc signing:
  `xcodebuild -project Clawban.xcodeproj -scheme Clawban test -derivedDataPath build/DerivedData CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=""`
- Never touch `project.yml`'s Apple Development certificate lines or `Sources/Clawban/Services/Clove.swift` (T3-only).

Details, the runner setup and the Sparkle key: `docs/releasing.md`. For Rex Runtime architecture and setup, see `docs/rex-runtime.md`.
