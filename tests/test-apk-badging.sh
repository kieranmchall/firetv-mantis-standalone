#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
. "$root/scripts/apk-badging.sh"

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

# Real Ubuntu aapt package lines include later attributes ending in "name".
# The package field must not be replaced by compileSdkVersionCodename.
projectivy="package: name='com.spocky.projengmenu' versionCode='101' versionName='4.74' platformBuildVersionName='15' platformBuildVersionCode='35' compileSdkVersion='35' compileSdkVersionCodename='15'"
aurora="package: name='com.aurora.store' versionCode='76' versionName='4.8.4' platformBuildVersionName='17' platformBuildVersionCode='37' compileSdkVersion='37' compileSdkVersionCodename='17'"
without_package="package: versionCode='76' compileSdkVersionCodename='17'"

[ "$(apk_badging_value "$projectivy" name)" = com.spocky.projengmenu ] || fail 'Projectivy package name was read from a later attribute'
[ "$(apk_badging_value "$aurora" name)" = com.aurora.store ] || fail 'Aurora package name was read from a later attribute'
[ -z "$(apk_badging_value "$without_package" name)" ] || fail 'missing package name was accepted'
[ "$(apk_badging_value "$projectivy" versionCode)" = 101 ] || fail 'Projectivy version code changed'
[ "$(apk_badging_value "$projectivy" versionName)" = 4.74 ] || fail 'Projectivy version name changed'
[ "$(apk_badging_value "launchable-activity: name='com.spocky.projengmenu.ui.home.MainActivity' label='Projectivy Launcher'" name)" = com.spocky.projengmenu.ui.home.MainActivity ] || fail 'launcher activity changed'

printf '%s\n' 'APK_BADGING=PASS'
