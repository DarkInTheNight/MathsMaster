# Releasing and installing

## SideStore (current route): `.github/workflows/release-ipa.yml`

Run **Actions > Release IPA (SideStore) > Run workflow** with a version (e.g. `0.21`) and optional notes, or push a tag `ios-v0.21`. It builds the unsigned `MathsMaster-v<VERSION>.ipa` from `ios-app/project.yml` (xcodegen; Swift sources compiled directly from `MathsMaster2.swiftpm`, bundle ID `com.darkinthenight.mathsmaster`, no paid-only entitlements), publishes GitHub Release `ios-v<VERSION>` and prepends the version to the SideStore source `sidestore/apps.json` on `main` (previous versions kept).

**One-time install on the iPad:** in SideStore > Sources > + add `https://raw.githubusercontent.com/DarkInTheNight/MathsMaster/main/sidestore/apps.json`, then tap Get on MathsMaster. Later releases appear as Update in SideStore. The first launch asks for the `iCloud Drive/MathsMaster` folder as before (Files picker, no iCloud entitlement needed).

## Backup builder: Codemagic (`codemagic.yaml`)

When GitHub's macOS runners are out of capacity, Codemagic's free Apple Silicon M2 Mac (500 min/month) builds the same unsigned `.ipa` (same xcodegen + `xcodebuild` steps as `release-ipa.yml`).

One-time setup (about 1 minute):

1. Go to `codemagic.io` > **Sign in with GitHub**.
2. **Add application** > `DarkInTheNight/MathsMaster` (it finds `codemagic.yaml` itself).
3. Optional, to auto-publish: **Teams > Global variables and secrets** (or the app's Environment variables) > new group `github_release` with a secret variable `GH_RELEASE_TOKEN` = a GitHub fine-grained token for this repo with **Contents: read & write**. Without it the build still succeeds and the `.ipa` is a downloadable build artifact.

Use it: **Start new build** > workflow `release-ipa`, add variable `VERSION` (e.g. `0.30`, optional `RELEASE_NOTES`); or push tag `ios-v0.30`. With the token it creates/updates Release `ios-v<VERSION>` and prepends the version to `sidestore/apps.json` on `main`, exactly like the GitHub workflow (so don't run both for one version). Workflow `ci-check` runs `swift test` plus the unsigned build, manually only.

## Legacy: per-merge release (removed)

Previously every merge to `main` ran `.github/workflows/release.yml`, which:

1. builds the **unsigned** Release IPA (same build as the `app` job in CI);
2. publishes a GitHub Release tagged `v0.<run number>` (always increasing) with the asset `MathsMaster2-<version>.ipa` and a changelog of the merged PRs since the previous release;
3. rewrites the SideStore source (`apps.json`) on the `sidestore-source` branch to point at it.

No certificates or secrets are involved. SideStore re-signs the IPA on the iPad with your free Apple ID. You can also run the workflow by hand (Actions → Release → Run workflow).

## Delivering to the iPad (Playgrounds): one new project name per version

Playgrounds caches by project name and bundle ID, and updating a project in place in iCloud produced "(1)" duplicates and stale copies. So **every version is a new project**; an old one is never updated.

**Captain, for every release** (from a clean checkout of the ref to ship, on the WSL machine, with `gh` logged in as the owner):

```
tools/deliver-ipad.sh [<git ref>]      # default HEAD; --dry-run builds and verifies only
# the counter lives in ipad-releases.json (local, git-ignored: no commit needed)
```

The tool takes the next number (`0.N`), copies `MathsMaster2.swiftpm` from the ref to `MathsMaster-v0.N.swiftpm`, and rewrites only five lines of its `Package.swift` (package name, display name `MathsMaster v0.N`, bundle ID `com.darkinthenight.mathsmaster.v0-N`, version, build). It checks the result against git with `diff -r`, then:

1. moves the folder whole into `iCloud Drive/Playgrounds/` (staged outside it first, never modified afterwards) and moves versions older than the newest 2 to `~/maths-master-icloud-backup-2026-11-24/Playgrounds/old-versions/` (moved, never deleted);
2. pushes it as a new top-level folder to `DarkInTheNight/MathsMaster-ipad` `main`, keeping the latest 3 (older ones are removed by a normal commit, with a copy in `old-versions/from-ipad-repo/`);
3. prints four lines to paste to the owner: new name, version, where, what changed.

**Owner:** open **Files › iCloud Drive › Playgrounds › MathsMaster-v0.N** (or **Pull** in Working Copy on `MathsMaster-ipad`) and open it in Swift Playgrounds. Ignore older versions. The new app has a fresh sandbox: on first launch pick the existing `iCloud Drive/MathsMaster` folder. An existing library is opened as is, never overwritten.

SideStore is now the delivery route for MathsMaster (bundle ID `com.darkinthenight.mathsmaster`): see "SideStore" above. The old per-merge `release.yml` was removed.

## Fast path: a release in minutes

No integration branch or integration task needed; keep PRs small and based on `main`.

1. Branch from `main`, make a small change, open a PR to `main`.
2. Run **one command** (owner's gh login, from a clean checkout, WSL machine):

   ```
   tools/release.sh <PR-number>     # or a git ref to deliver as is; --dry-run prints the plan and builds only
   ```

   It waits for CI (`gh pr checks --watch`), re-runs macOS jobs that failed with "job not acquired" / runner capacity (max 3 times; a real compile or test failure is never re-run and nothing is merged), squash-merges, fetches `main`, and runs `tools/deliver-ipad.sh origin/main` (new `MathsMaster-vX.Y.swiftpm` in iCloud Drive > Playgrounds and MathsMaster-ipad; older versions moved to the backup folder, never deleted). It is safe to re-run: an already merged PR skips CI and merge, and delivery never reuses a version number.
3. It prints a timing report (CI wait, merge, build, deliver, total) and appends one line per release to the untracked `~/.mathsmaster-release-times.log`: no bookkeeping commit. `ipad-releases.json` is likewise local.
4. Tell the owner the project name to open in Playgrounds.

Stacked PRs (a PR based on another PR's branch) are what made the v0.2 to v0.4 integrations slow: merge the base first, then retarget the next PR to `main`.

## Screenshots on every PR

CI's launch smoke test runs the app in an iPad Air simulator and uploads PNGs of Welcome, Today, a course page, a notebook, review and cards as the `screenshots` artifact; a PR comment links it. The `MM_SMOKE_LIBRARY` / `MM_SMOKE_SCREEN` environment variables that drive this are never set on a real device.
