# Releasing

**Merging or pushing to `main` releases Clawban.** Installed copies (Sparkle) offer the update within 30 min.

## What happens on a push to main

`.github/workflows/ci.yml`:

Both jobs run on the self-hosted runner `clawban-build-mac` on Sid's Mac. Nothing uses GitHub-hosted runners.

1. **build-and-test**: builds and runs the tests (about a minute when the build is warm), signed ad hoc. The same
   job runs on PRs from branches of this repo. PRs from forks get no CI: the repo is public, and their code would
   run on Sid's Mac.
2. **release**, only after the tests pass:
   - **Plan**: `scripts/ci-release-plan.sh` compares `main` with the commit the latest GitHub release was built from
     (its body says ``Built from `sha` ``). If only docs, tests, `design/`, `.github/`, `*.md` or the tooling scripts
     changed, it prints `none` and nothing ships.
   - **Publish**: `scripts/publish-update.sh` builds Release signed with the Apple Development identity, signs the zip
     for Sparkle, writes `appcast.xml` and creates the GitHub release `v0.1.<commit count>`.

The run summary shows the plan and the release link.

- Pushes that land during a run wait, and a burst of them becomes one release of the newest `main`. A release that
  fails is retried by the next push, since the plan compares against the last *published* release.
- Opt a commit out with `[skip release]` in its message (or a `Release: none` line). Its changes go out with the next
  release that something else triggers.
- Check the plan before pushing: `./scripts/ci-release-plan.sh -v`.
- Force a release (e.g. re-run after fixing the runner): Actions → CI → Run workflow with *force*, or
  `gh workflow run ci.yml -f force=true`. Only after a new commit: the version is the commit count, and
  `publish-update.sh` refuses a tag that already exists.
- **Don't also run `scripts/publish-update.sh` by hand after pushing.** Check `gh run list --workflow ci.yml -L 3`
  first. Manual releases are for when the runner is down.

## The runner on the build Mac

- `~/actions-runner-clawban`, name and label `clawban-build-mac`, a LaunchAgent (`./svc.sh status|stop|start` there).
  It checks out into `_work/clawban/clawban` and keeps `build/ReleaseDD` between runs.
- The LaunchAgent plist (`~/Library/LaunchAgents/actions.runner.sidpremkumar-clawban.clawban-build-mac.plist`) must
  **not** have `SessionCreate`. Some `svc.sh install` versions add it, and it cuts the runner off from the login
  keychain, so `codesign` can't find the Apple Development identity. After any reinstall:
  `/usr/libexec/PlistBuddy -c "Delete :SessionCreate" <plist>`, then `./svc.sh stop && ./svc.sh start`.
- `PATH` is in `~/actions-runner-clawban/.path` (needs `/opt/homebrew/bin` for xcodegen and gh).
- `gh` uses the job's `GITHUB_TOKEN`, so the runner doesn't need a gh login.
- **Sparkle key**: `~/.clawban-release/sparkle-ed25519.key` (mode 600). It must be the private half of
  `SUPublicEDKey` in `project.yml`, or installed copies reject the update. Export it on the Mac that has the key in
  its keychain and copy it over:

  ```sh
  # on the Mac that has it (Sparkle's tools are in any Clawban build's SourcePackages/artifacts/sparkle/Sparkle/bin)
  generate_keys --account clawban -x sparkle-ed25519.key
  generate_keys --account clawban -p     # must print a0l3wPUw1dDt0WuUw1fvNFBK6tykiGOI5OFsjNHqgSA=
  # on the build Mac
  mkdir -p ~/.clawban-release && mv sparkle-ed25519.key ~/.clawban-release/ && chmod 600 ~/.clawban-release/sparkle-ed25519.key
  ```

  Without the file, `publish-update.sh` falls back to the keychain key `clawban`.
- Code signing uses `Apple Development: Sidhartha Premkumar (FE376MLGWE)` from the login keychain. Keep that
  identity (same name) so the Keychain keeps trusting the app's saved secrets across updates. If a keychain dialog
  shows up on the build Mac, the run waits until someone clicks **Always Allow**.

## Re-registering the runner

```sh
cd ~/actions-runner-clawban
./svc.sh stop && ./svc.sh uninstall
./config.sh remove --token "$(gh api -X POST repos/sidpremkumar/clawban/actions/runners/remove-token --jq .token)"
./config.sh --unattended --url https://github.com/sidpremkumar/clawban --name clawban-build-mac \
  --labels clawban-build-mac --work _work \
  --token "$(gh api -X POST repos/sidpremkumar/clawban/actions/runners/registration-token --jq .token)"
./svc.sh install   # then remove SessionCreate (above) and ./svc.sh start
```
