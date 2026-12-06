#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
controller=$root/scripts/mantis-tool.sh
apk="$root/assets/ProjectivyLauncher-4.74-c101-xda-release.apk"

[ ! -e "$apk" ] || { printf '%s\n' 'Projectivy APK must be downloaded from the pinned upstream release' >&2; exit 1; }
grep -Fqx 'PROJECTIVY_URL=https://github.com/spocky/miproja1/releases/download/4.74/ProjectivyLauncher-4.74-c101-xda-release.apk' "$controller"
grep -Fqx 'PROJECTIVY_APK_SHA256=754b13d8ed9cf12d1b42c99c0e79c41a61e4516ec36d0710ce3d8f6283e509fc' "$controller"
grep -Fqx 'PROJECTIVY_PACKAGE=com.spocky.projengmenu' "$controller"
grep -Fqx 'PROJECTIVY_VERSION_CODE=101' "$controller"
grep -Fqx 'PROJECTIVY_VERSION_NAME=4.74' "$controller"
grep -Fqx 'PROJECTIVY_MIN_SDK=23' "$controller"
grep -Fqx 'PROJECTIVY_ACTIVITY=com.spocky.projengmenu.ui.home.MainActivity' "$controller"

fixture=$(mktemp -d "${TMPDIR:-/tmp}/projectivy-source-test.XXXXXX")
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir "$fixture/assets"
printf '%s\n' forged > "$fixture/assets/ProjectivyLauncher.apk"
if sh "$root/tests/scan-excluded-content.sh" "$fixture"; then
  printf '%s\n' 'excluded-content scan accepted an APK' >&2
  exit 1
fi
printf '%s\n' 'PASS: Projectivy is fetched from its pinned upstream GitHub release'
