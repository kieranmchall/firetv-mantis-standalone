# Artifact provenance

This fork fetches third-party APKs from their publishers and checks pinned
identities before installation. Hashes and signing certificates establish that
an artifact matches the reviewed copy; they do not establish that the upstream
publisher or application is free of compromise or vulnerabilities.

## Projectivy Launcher

- Publisher release: [spocky/miproja1 4.74](https://github.com/spocky/miproja1/releases/tag/4.74)
- APK: `ProjectivyLauncher-4.74-c101-xda-release.apk`
- Direct release URL and SHA-256 are pinned in `scripts/mantis-tool.sh`.
- APK metadata checked: package `com.spocky.projengmenu`, version `4.74`
  (code `101`), minimum Android API `23` (AFTMM is Android 7.1, API 25), and
  launcher activity `com.spocky.projengmenu.ui.home.MainActivity`.
- APK v1 and v2 signatures are checked, with the signing certificate SHA-256
  fingerprint pinned in the same controller.
- The GitHub release API supplied asset digest
  `754b13d8ed9cf12d1b42c99c0e79c41a61e4516ec36d0710ce3d8f6283e509fc`, matching
  the downloaded APK reviewed for this change.

## Aurora Store

The installer downloads Aurora Store 4.8.4 from the project’s download host and
pins its size, SHA-256, package/version metadata, signature schemes, and signer
fingerprint. The APK is not checked into this repository. Aurora’s distribution
and mirror model is documented by the upstream project; a URL alone is not a
publisher signature.

## GhostLock

GhostLock is fetched from its upstream source repository at the commit pinned by
the Linux setup script and built locally. The root binary is checked for target
identity and its expected file hash before device staging. It is not downloaded
as a prebuilt binary from an unrelated mirror.

## Limits

No APK is redistributed here. Replacing the old Wolf Launcher with Projectivy
removes the archived, discontinued launcher download path. Release tags and
asset digests are still controlled by upstream GitHub maintainers; the signing
certificate pin provides continuity for this reviewed Projectivy release, not
proof of the maintainer’s real-world identity.
