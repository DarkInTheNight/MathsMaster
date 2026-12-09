# Releasing and installing

## How a release happens

Every merge to `main` runs `.github/workflows/release.yml`, which:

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

SideStore is dropped for now. The GitHub release workflow still builds an unsigned IPA per merge; it is not used for delivery.

## Fast path: a release in minutes

No integration branch or integration task needed; keep PRs small and based on `main`.

1. Branch from `main`, make a small change, open a PR to `main`.
2. CI green (build, tests, compile matrix, simulator smoke test). If a macOS job fails with "job not acquired" (runner capacity), re-run it at once; never change code for that.
3. Merge to `main`.
4. `git checkout main && git pull && tools/deliver-ipad.sh HEAD` (the owner's gh login, see above). It checks the tree, makes `MathsMaster-vX.Y.swiftpm`, puts it in iCloud Drive > Playgrounds and MathsMaster-ipad, and moves older versions to the backup folder (never deletes).
5. Nothing to commit: `ipad-releases.json` (the version counter) is a local, git-ignored file, so no bookkeeping PR or push to `main` is needed.
6. Tell the owner the project name to open in Playgrounds.

Stacked PRs (a PR based on another PR's branch) are what made the v0.2 to v0.4 integrations slow: merge the base first, then retarget the next PR to `main`.

## Screenshots on every PR

CI's launch smoke test runs the app in an iPad Air simulator and uploads PNGs of Welcome, Today, a course page, a notebook, review and cards as the `screenshots` artifact; a PR comment links it. The `MM_SMOKE_LIBRARY` / `MM_SMOKE_SCREEN` environment variables that drive this are never set on a real device.
