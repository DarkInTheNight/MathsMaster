# Releasing and installing

## How a release happens

Every merge to `main` runs `.github/workflows/release.yml`, which:

1. builds the **unsigned** Release IPA (same build as the `app` job in CI);
2. publishes a GitHub Release tagged `v0.<run number>` (always increasing) with the asset `MathsMaster2-<version>.ipa` and a changelog of the merged PRs since the previous release;
3. rewrites the SideStore source (`apps.json`) on the `sidestore-source` branch to point at it.

No certificates or secrets are involved. SideStore re-signs the IPA on the iPad with your free Apple ID. You can also run the workflow by hand (Actions → Release → Run workflow).

## Installing and updating with SideStore

**SideStore source URL** (add this once):

```
https://raw.githubusercontent.com/DarkInTheNight/MathsMaster/sidestore-source/apps.json
```

One-time setup from Windows (follow the official guide at docs.sidestore.io, which changes over time):

- *Fairly sure:* install iTunes and iCloud from apple.com (not the Microsoft Store versions), install SideStore's desktop helper (iloader, or AltServer-style tool the guide recommends), plug the iPad in, trust the computer, and use the tool to generate the **pairing file** and install SideStore with your free Apple ID.
- *Fairly sure:* turn on Developer Mode on the iPad (Settings → Privacy & Security), and trust your Apple ID profile (Settings → General → VPN & Device Management).
- *Best effort:* SideStore refreshes apps on-device using a loopback VPN (LocalDevVPN/StosVPN) and the pairing file you import into SideStore; the exact tools and screens change between versions.
- Free Apple IDs expire apps after 7 days and allow 3 apps at once; SideStore auto-refreshes while the VPN is on.

Then in SideStore: **Sources → + →** paste the URL above. MathsMaster2 appears; tap **Get/Install**. After each merge, pull to refresh the source and tap **Update**. First install can also be done by downloading the `.ipa` from the Releases page and opening it in SideStore.

Note: the SideStore install has its own sandbox (separate from any Playgrounds copy); both use the iCloud library folder you pick in the app.

## Fallback: Working Copy + Playgrounds

Clone `MathsMaster-ipad` (the iPad-side mirror) in Working Copy and open the project in Swift Playgrounds as before. Playgrounds caches by **project name and bundle ID**, so anything delivered through Playgrounds needs a new project name and app ID for each fresh start (that is why the current identity is `MathsMaster2` / `com.darkinthenight.mathsmaster2`).

## Screenshots on every PR

CI's launch smoke test runs the app in an iPad Air simulator and uploads PNGs of Welcome, Today, a course page, a notebook, review and cards as the `screenshots` artifact; a PR comment links it. The `MM_SMOKE_LIBRARY` / `MM_SMOKE_SCREEN` environment variables that drive this are never set on a real device.
