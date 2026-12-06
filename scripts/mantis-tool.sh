#!/bin/sh
set -eu

ADB=adb
CURL=curl
AAPT=aapt
APKSIGNER=apksigner
SHA256_TOOL=
SERIAL=
NETWORK_SERIAL=
YES=no
COMMAND=
COMMAND_ARG=
OUTPUT=
BASELINE=
CR=$(printf '\r')
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
MANIFEST_DIR=$SCRIPT_DIR/../manifests
. "$SCRIPT_DIR/apk-badging.sh"
. "$SCRIPT_DIR/adb-transport.sh"

usage() {
  printf '%s\n' 'usage: mantis-tool.sh [--adb PATH] [--curl PATH] [--aapt PATH] [--apksigner PATH] [--sha256 PATH] --serial SERIAL [--network-serial SERIAL:5555] [--baseline AUDIT_DIRECTORY] [--output DIR] [--yes] audit|plan|apply|install-projectivy|restore BACKUP_DIRECTORY|verify|verify-settings' >&2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adb)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      ADB=$2
      shift 2
      ;;
    --curl)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      CURL=$2
      shift 2
      ;;
    --aapt)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      AAPT=$2
      shift 2
      ;;
    --apksigner)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      APKSIGNER=$2
      shift 2
      ;;
    --sha256)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      SHA256_TOOL=$2
      shift 2
      ;;
    --serial)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      SERIAL=$2
      shift 2
      ;;
    --network-serial)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      NETWORK_SERIAL=$2
      shift 2
      ;;
    --yes)
      YES=yes
      shift
      ;;
    --output)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      OUTPUT=$2
      shift 2
      ;;
    --baseline)
      [ "$#" -ge 2 ] || { usage; exit 64; }
      BASELINE=$2
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    -*)
      usage
      exit 64
      ;;
    *)
      COMMAND=$1
      shift
      break
      ;;
  esac
done

[ -n "$COMMAND" ] || { usage; exit 64; }
if [ "$COMMAND" = restore ]; then
  [ "$#" -eq 1 ] || { usage; exit 64; }
  COMMAND_ARG=$1
else
  [ "$#" -eq 0 ] || { usage; exit 64; }
fi
[ -n "$SERIAL" ] || { printf '%s\n' '--serial is required for device commands' >&2; exit 64; }

adb_cmd() {
  python3 "$SCRIPT_DIR/run-bounded.py" 180 "$ADB" -s "$SERIAL" "$@" < /dev/null
}

adb_shell() {
  adb_cmd shell "$@"
}
network_adb_cmd() { python3 "$SCRIPT_DIR/run-bounded.py" 180 "$ADB" -s "${NETWORK_SERIAL:-$SERIAL}" "$@" < /dev/null; }
network_read_prop() { network_adb_cmd shell getprop "$1"; }
require_network_target() {
  for pair in 'ro.product.manufacturer:Amazon' 'ro.product.model:AFTMM' 'ro.product.device:mantis' 'ro.build.id:NS6711' 'ro.build.version.incremental:0011644900484'; do
    key=${pair%%:*}; expected=${pair#*:}; actual=$(network_read_prop "$key") || return 1
    [ "$actual" = "$expected" ] || { printf 'network target %s expected=%s actual=%s\n' "$key" "$expected" "$actual" >&2; return 1; }
  done
  primary_serial=$(adb_shell getprop ro.serialno) || return 1
  network_serial_value=$(network_adb_cmd shell getprop ro.serialno) || return 1
  [ -n "$primary_serial" ] && [ "$primary_serial" = "$network_serial_value" ] || { printf '%s\n' 'primary and network device identity mismatch' >&2; return 1; }
}

validate_manifests() {
  python3 -B "$SCRIPT_DIR/../tests/verify-manifests.py" "$MANIFEST_DIR"
}

strip_one_trailing_cr() {
  NORMALIZED=$1
  case "$NORMALIZED" in
    *"$CR") NORMALIZED=${NORMALIZED%"$CR"} ;;
  esac
}

read_shell() {
  if ! ACTUAL=$(adb_shell "$@"); then
    printf 'adb shell failed: %s\n' "$*" >&2
    return 1
  fi
  strip_one_trailing_cr "$ACTUAL"
  ACTUAL=$NORMALIZED
}

read_tun0_state() {
  # Fire OS may deny `ip link show` to the ADB shell even while this
  # procfs interface table remains readable. A failed read is not absence.
  read_shell cat /proc/net/dev || return 1
  TUN0_LINE=$(printf '%s\n' "$ACTUAL" | awk '$1 == "tun0:" { print; exit }') || return 1
  TUN0_STATE=absent
  [ -z "$TUN0_LINE" ] || TUN0_STATE=present
}

prop_label() {
  case "$1" in
    ro.product.manufacturer) printf '%s' manufacturer ;;
    ro.product.model) printf '%s' model ;;
    ro.product.device) printf '%s' device ;;
    ro.build.id) printf '%s' build_id ;;
    ro.build.version.incremental) printf '%s' incremental ;;
    ro.build.version.release) printf '%s' release ;;
    ro.build.version.sdk) printf '%s' sdk ;;
    ro.product.cpu.abi) printf '%s' abi ;;
  esac
}

expect_prop() {
  property=$1
  expected=$2
  if ! read_shell getprop "$property"; then
    return 1
  fi
  if [ "$ACTUAL" != "$expected" ]; then
    printf '%s expected=%s actual=%s\n' "$(prop_label "$property")" "$expected" "$ACTUAL" >&2
    return 1
  fi
}

expect_shell() {
  case "$1" in
    uname)
      shell_name="$1 $2"
      expected=$3
      if ! read_shell "$1" "$2"; then
        return 1
      fi
      ;;
    getenforce)
      shell_name=$1
      expected=$2
      if ! read_shell "$1"; then
        return 1
      fi
      ;;
  esac
  if [ "$ACTUAL" != "$expected" ]; then
    printf '%s expected=%s actual=%s\n' "$shell_name" "$expected" "$ACTUAL" >&2
    return 1
  fi
}

require_shell_uid() {
  expected=$1
  if ! read_shell id -u; then
    return 1
  fi
  if [ "$ACTUAL" != "$expected" ]; then
    printf 'uid expected=%s actual=%s\n' "$expected" "$ACTUAL" >&2
    return 1
  fi
}

target_matches() {
  target_ok=yes
  expect_prop ro.product.manufacturer Amazon || target_ok=no
  expect_prop ro.product.model AFTMM || target_ok=no
  expect_prop ro.product.device mantis || target_ok=no
  expect_prop ro.build.id NS6711 || target_ok=no
  expect_prop ro.build.version.incremental 0011644900484 || target_ok=no
  expect_prop ro.build.version.release 7.1.2 || target_ok=no
  expect_prop ro.build.version.sdk 25 || target_ok=no
  expect_prop ro.product.cpu.abi armeabi-v7a || target_ok=no
  expect_shell uname -m armv7l || target_ok=no
  expect_shell getenforce Enforcing || target_ok=no
  require_shell_uid 2000 || target_ok=no
  [ "$target_ok" = yes ]
}

require_target() {
  target_matches || { printf '%s\n' 'target gate rejected this device' >&2; exit 1; }
}

package_state_capability() {
  PACKAGE_STATE_CAPABILITY=none
  capture_package_help || return 0
  help_proves_pm_state_command "$PACKAGE_HELP_OUTPUT" disable-user || return 0
  help_proves_pm_state_command "$PACKAGE_HELP_OUTPUT" enable || return 0
  PACKAGE_STATE_CAPABILITY=pm-disable-enable
}

capture_package_help() {
  PACKAGE_HELP_STATUS=0
  PACKAGE_HELP_OUTPUT=$(adb_shell pm help 2>&1) || PACKAGE_HELP_STATUS=$?
  strip_one_trailing_cr "$PACKAGE_HELP_OUTPUT"
  PACKAGE_HELP_OUTPUT=$NORMALIZED
  [ -n "$PACKAGE_HELP_OUTPUT" ] || return 1
  [ "$PACKAGE_HELP_STATUS" -eq 0 ] && return 0
  [ "$PACKAGE_HELP_STATUS" -eq 1 ] || return 1
  if ! PACKAGE_HELP_TRANSPORT=$(adb_cmd get-state 2>/dev/null); then
    return 1
  fi
  strip_one_trailing_cr "$PACKAGE_HELP_TRANSPORT"
  [ "$NORMALIZED" = device ]
}

help_proves_pm_state_command() {
  printf '%s\n' "$1" | awk -v command="$2" '
    {
      command_field = 0
      if ($1 == command) command_field = 1
      else if ($1 == "pm" && $2 == command) command_field = 2
      if (!command_field) next
      usage = 1
      user = 0
      package = 0
      for (field = command_field + 1; field <= NF; field++) {
        token = $field
        gsub(/^\[/, "", token)
        gsub(/\]$/, "", token)
        if (token == "--user" && !user && field < NF) {
          field++
          user = $field
          gsub(/^\[/, "", user)
          gsub(/\]$/, "", user)
          if (user == "USER_ID") user = 1
          else usage = 0
        } else if ((token == "PACKAGE" || token == "PACKAGE_OR_COMPONENT") && field == NF) {
          package = 1
        } else {
          usage = 0
        }
      }
      if (usage && user && package) found = 1
    }
    END { exit found ? 0 : 1 }
  '
}

write_shell_capture() {
  audit_file=$1
  shift
  read_shell "$@" || return 1
  printf '%s\n' "$ACTUAL" > "$audit_file"
}

write_labeled_shell_capture() {
  audit_file=$1
  label=$2
  shift 2
  read_shell "$@" || return 1
  printf '%s=%s\n' "$label" "$ACTUAL" > "$audit_file"
}

write_device_snapshot() {
  audit_file=$1
  : > "$audit_file"
  for property in \
    ro.product.manufacturer ro.product.model ro.product.device ro.build.id \
    ro.build.version.incremental ro.build.version.release ro.build.version.sdk \
    ro.product.cpu.abi persist.sys.locale system_locales
  do
    read_shell getprop "$property" || return 1
    printf '%s=%s\n' "$property" "$ACTUAL" >> "$audit_file"
  done
  read_shell uname -m || return 1
  printf 'uname -m=%s\n' "$ACTUAL" >> "$audit_file"
  read_shell getenforce || return 1
  printf 'getenforce=%s\n' "$ACTUAL" >> "$audit_file"
  read_shell id -u || return 1
  printf 'uid=%s\n' "$ACTUAL" >> "$audit_file"
}

parse_resolver_output() {
  resolver_label=$1
  resolver_output=$2
  if ! RESOLVER_COMPONENT=$(printf '%s\n' "$resolver_output" | awk '
    function valid_package(value) {
      return value ~ /^[A-Za-z0-9_$]+([.][A-Za-z0-9_$]+)+$/
    }
    function valid_class(value) {
      return value ~ /^[.][A-Za-z0-9_$]+([.][A-Za-z0-9_$]+)*$/ || valid_package(value)
    }
    /^[[:space:]]*$/ { invalid = 1; next }
    /^priority=-?[0-9]+ preferredOrder=-?[0-9]+ match=0x[0-9A-Fa-f]+ specificIndex=-?[0-9]+ isDefault=(true|false)$/ { next }
    {
      fields = split($0, component_fields, "/")
      if (fields == 2 && valid_package(component_fields[1]) && valid_class(component_fields[2])) {
        components++
        component = $0
        next
      }
      invalid = 1
    }
    END {
      if (invalid || components != 1) exit 1
      print component
    }
  '); then
    printf 'guard %s resolver output is invalid: %s\n' "$resolver_label" "$resolver_output" >&2
    return 1
  fi
}

parse_home_resolver_output() {
  home_resolver_output=$1
  parse_resolver_output HOME "$home_resolver_output" || return 1
  HOME_RESOLVER_COMPONENT=$RESOLVER_COMPONENT
  home_resolver_package=${HOME_RESOLVER_COMPONENT%%/*}
  [ "$home_resolver_package" = com.amazon.tv.launcher ] || {
    printf 'guard HOME resolver package expected=com.amazon.tv.launcher actual=%s\n' "$home_resolver_package" >&2
    return 1
  }
}

write_prefixed_resolver_raw() {
  resolver_action=$1
  resolver_output=$2
  resolver_raw_file=$3
  printf '%s\n' "$resolver_output" | while IFS= read -r resolver_line; do
    printf '%s|%s\n' "$resolver_action" "$resolver_line"
  done >> "$resolver_raw_file"
}

write_settings_route_resolvers() {
  parsed_file=$1
  raw_file=$2
  : > "$parsed_file"
  : > "$raw_file"
  settings_route_lines | while IFS='|' read -r action expected_component expected_focus route_kind; do
    read_shell cmd package resolve-activity --brief -a "$action" || exit 1
    resolver_raw=$ACTUAL
    write_prefixed_resolver_raw "$action" "$resolver_raw" "$raw_file" || exit 1
    parse_resolver_output Settings "$resolver_raw" || exit 1
    [ "$RESOLVER_COMPONENT" = "$expected_component" ] || {
      printf 'Settings resolver expected=%s actual=%s action=%s\n' \
        "$expected_component" "$RESOLVER_COMPONENT" "$action" >&2
      exit 1
    }
    printf '%s=%s\n' "$action" "$RESOLVER_COMPONENT" >> "$parsed_file" || exit 1
  done
}

capture_home_resolver() {
  read_shell cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME || return 1
  HOME_RESOLVER_RAW=$ACTUAL
  parse_home_resolver_output "$HOME_RESOLVER_RAW"
}

write_home_resolver_capture() {
  audit_file=$1
  read_shell cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME || return 1
  HOME_RESOLVER_RAW=$ACTUAL
  printf '%s\n' "$HOME_RESOLVER_RAW" > "$audit_file" || return 1
  parse_home_resolver_output "$HOME_RESOLVER_RAW"
}

write_verification_baseline() {
  audit_file=$1
  : > "$audit_file"
  for key in \
    persist.sys.locale system_locales persist.sys.usb.config sys.usb.config \
    service.adb.tcp.port persist.adb.tcp.port init.svc.adbd
  do
    read_shell getprop "$key" || return 1
    printf '%s=%s\n' "$key" "$ACTUAL" >> "$audit_file"
  done
  for key in bluetooth_on adb_enabled development_settings_enabled; do
    read_shell settings get global "$key" || return 1
    printf '%s=%s\n' "$key" "$ACTUAL" >> "$audit_file"
  done
  for key in always_on_vpn_app always_on_vpn_lockdown; do
    read_shell settings get secure "$key" || return 1
    printf '%s=%s\n' "$key" "$ACTUAL" >> "$audit_file"
  done
  read_tun0_state || return 1
  printf 'tun0=%s\n' "$TUN0_STATE" >> "$audit_file"
  [ -n "${HOME_RESOLVER_COMPONENT:-}" ] || return 1
  if [ -n "${GUARD_HOME_RESOLVER_COMPONENT+x}" ] &&
    [ "$HOME_RESOLVER_COMPONENT" != "$GUARD_HOME_RESOLVER_COMPONENT" ]
  then
    printf 'guard HOME resolver changed during audit expected=%s actual=%s\n' \
      "$GUARD_HOME_RESOLVER_COMPONENT" "$HOME_RESOLVER_COMPONENT" >&2
    return 1
  fi
  printf 'home_resolver_component=%s\n' "$HOME_RESOLVER_COMPONENT" >> "$audit_file"
}

write_tun0_capture() {
  audit_file=$1
  read_tun0_state || return 1
  if [ "$TUN0_STATE" = present ]; then
    printf '%s\n' "$TUN0_LINE" > "$audit_file"
  else
    printf '%s\n' absent > "$audit_file"
  fi
}

# action|resolved component|expected visible component|access path
settings_route_lines() {
  cat <<'EOF'
android.settings.SETTINGS|com.amazon.tv.launcher/.ui.SettingsActivity|com.amazon.tv.launcher/.ui.MainSettingsActivity|stock-menu
android.settings.WIFI_SETTINGS|com.amazon.tv.settings.v2/.tv.network.NetworkActivity|com.amazon.tv.settings.v2/.tv.network.NetworkActivity|shell
android.settings.MANAGE_APPLICATIONS_SETTINGS|com.amazon.tv.settings.v2/.tv.applications.ApplicationsActivity|com.amazon.tv.settings.v2/.tv.applications.ApplicationsActivity|shell
android.settings.CONTROLLERS_SETTINGS|com.amazon.tv.settings.v2/.tv.controllers_bluetooth_devices.ControllersAndBluetoothActivity|com.amazon.tv.settings.v2/.tv.controllers_bluetooth_devices.ControllersAndBluetoothActivity|shell
android.settings.DEVICE_INFO_SETTINGS|com.amazon.tv.settings.v2/.tv.device.DeviceActivity|com.amazon.tv.settings.v2/.tv.device.DeviceActivity|shell
android.settings.ACCESSIBILITY_SETTINGS|com.amazon.tv.settings.v2/.tv.accessibility.AccessibilityActivity|com.amazon.tv.settings.v2/.tv.accessibility.AccessibilityActivity|stock-menu
android.settings.DISPLAY_SETTINGS|com.amazon.tv.settings.v2/.tv.display_sounds.DisplayAndSoundsActivity|com.amazon.tv.settings.v2/.tv.display_sounds.DisplayAndSoundsActivity|stock-menu
com.amazon.device.settings.action.DATE_TIME|com.amazon.tv.settings.v2/.tv.preferences.PreferencesActivity|com.amazon.tv.settings.v2/.tv.preferences.PreferencesActivity|stock-menu
com.amazon.device.settings.action.LANGUAGE|com.amazon.tv.settings.v2/.tv.preferences.LanguageSelectActivity|com.amazon.tv.settings.v2/.tv.preferences.LanguageSelectActivity|stock-menu
android.settings.APPLICATION_DEVELOPMENT_SETTINGS|com.amazon.tv.settings.v2/.tv.device.DeviceActivity|com.amazon.tv.settings.v2/.tv.device.DeviceActivity|shell
EOF
}

write_restore_script() {
  audit_file=$1
  cat > "$audit_file" <<EOF
#!/bin/sh
set -eu

ADB=\${ADB:-adb}
: "\${SERIAL:?set SERIAL to the target adb serial}"
backup_dir=\$(CDPATH= cd -- "\$(dirname "\$0")" && pwd)
MANTIS_TOOL=\${MANTIS_TOOL:-$SCRIPT_DIR/mantis-tool.sh}
[ -x "\$MANTIS_TOOL" ] || {
  printf '%s\n' 'set MANTIS_TOOL to the reviewed executable mantis-tool.sh' >&2
  exit 1
}

if [ -n "\${NETWORK_SERIAL:-}" ]; then
  exec "\$MANTIS_TOOL" --adb "\$ADB" --serial "\$SERIAL" \
    --network-serial "\$NETWORK_SERIAL" restore "\$backup_dir"
fi
exec "\$MANTIS_TOOL" --adb "\$ADB" --serial "\$SERIAL" restore "\$backup_dir"
EOF
  chmod 700 "$audit_file"
}

checksum_files() {
  audit_dir=$1
  (
    cd "$audit_dir"
    checksum_tmp=SHA256SUMS.tmp.$$
    find . -type f ! -name 'SHA256SUMS*' -print | sed 's#^./##' | LC_ALL=C sort |
    while IFS= read -r audit_file; do
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$audit_file"
      else
        shasum -a 256 "$audit_file"
      fi
    done > "$checksum_tmp"
    mv -f "$checksum_tmp" SHA256SUMS
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c SHA256SUMS >/dev/null
    else
      shasum -a 256 -c SHA256SUMS >/dev/null
    fi
  )
}

audit_directory() {
  if [ -n "$OUTPUT" ]; then
    printf '%s' "$OUTPUT"
  else
    printf 'mantis-audit-%s' "$(date -u +%Y%m%dT%H%M%SZ)"
  fi
}

retain_staging() {
  printf 'audit staging retained for inspection: %s\n' "$1" >&2
}

publish_audit() {
  final_dir=$(audit_directory)
  [ ! -e "$final_dir" ] && [ ! -L "$final_dir" ] || { printf 'audit output already exists: %s\n' "$final_dir" >&2; return 1; }
  final_parent=$(dirname "$final_dir")
  [ -d "$final_parent" ] || { printf 'audit output parent does not exist: %s\n' "$final_parent" >&2; return 1; }
  work_dir=$(mktemp -d "$final_dir.tmp.XXXXXX") || return 1
  if ! stage_identity=$(python3 "$script_dir/atomic-rename.py" inspect "$work_dir"); then
    retain_staging "$work_dir"
    return 1
  fi
  stage_device=${stage_identity%% *}
  stage_inode=${stage_identity#* }
  case "$stage_device:$stage_inode" in
    *[!0-9:]*|*:*:*)
      retain_staging "$work_dir"
      return 1
      ;;
  esac
  if ! write_device_snapshot "$work_dir/device.txt" ||
    ! write_shell_capture "$work_dir/packages-enabled.txt" pm list packages -e ||
    ! write_shell_capture "$work_dir/packages-all.txt" pm list packages -u ||
    ! write_shell_capture "$work_dir/packages-disabled.txt" pm list packages -d ||
    ! cat "$MANIFEST_DIR/preserve-core.txt" "$MANIFEST_DIR/preserve-user-apps.txt" | LC_ALL=C sort -u > "$work_dir/protected-apps.txt" ||
    ! write_shell_capture "$work_dir/home-directory.txt" printenv HOME ||
    ! write_labeled_shell_capture "$work_dir/bluetooth.txt" bluetooth_on settings get global bluetooth_on ||
    ! write_tun0_capture "$work_dir/tun0.txt" ||
    ! write_home_resolver_capture "$work_dir/home-resolver.txt" ||
    ! write_verification_baseline "$work_dir/verification-baseline.txt" ||
    ! write_settings_route_resolvers "$work_dir/settings-route-resolvers.txt" \
      "$work_dir/settings-route-resolvers.raw.txt" ||
    ! printf 'PACKAGE_OPERATION=%s\nPACKAGE_RESTORE=%s\n' \
      "${PACKAGE_OPERATION:-unsupported}" "${PACKAGE_RESTORE:-unsupported}" > "$work_dir/package-mode.txt" ||
    ! write_restore_script "$work_dir/restore-user0.sh" "$PACKAGE_STATE_CAPABILITY" ||
    ! : > "$work_dir/disabled-successfully.txt" ||
    ! : > "$work_dir/operation-journal.txt" ||
    ! : > "$work_dir/restore-journal.txt" ||
    ! checksum_files "$work_dir"
  then
    retain_staging "$work_dir"
    return 1
  fi
  if ! GUARD_SETTINGS_ROUTE_BASELINE=$(cat "$work_dir/settings-route-resolvers.txt") ||
    ! validate_settings_route_baseline_text "$GUARD_SETTINGS_ROUTE_BASELINE"
  then
    retain_staging "$work_dir"
    return 1
  fi
  if ! python3 "$script_dir/atomic-rename.py" publish "$work_dir" "$final_dir" "$stage_device" "$stage_inode"; then
    retain_staging "$work_dir"
    printf 'audit output publication conflict: %s\n' "$final_dir" >&2
    return 1
  fi
  PUBLISHED_AUDIT_DIR=$final_dir
  printf 'AUDIT_OUTPUT=%s\n' "$final_dir"
}

audit() {
  if target_matches; then
    printf '%s\n' 'SUPPORTED_MUTATION_TARGET=YES'
  else
    printf '%s\n' 'SUPPORTED_MUTATION_TARGET=NO'
  fi
  printf '%s\n' 'ROOT=NOT_ACHIEVED'
  package_state_capability
  if [ "$PACKAGE_STATE_CAPABILITY" = pm-disable-enable ]; then
    PACKAGE_OPERATION='pm disable-user --user 0'
    PACKAGE_RESTORE='pm enable --user 0'
  else
    PACKAGE_OPERATION=unsupported
    PACKAGE_RESTORE=unsupported
  fi
  printf 'PACKAGE_OPERATION=%s\n' "$PACKAGE_OPERATION"
  printf 'PACKAGE_RESTORE=%s\n' "$PACKAGE_RESTORE"
  script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
  publish_audit
  printf '%s\n' 'AUDIT=PASS'
}

require_package_state_capability() {
  package_state_capability
  [ "$PACKAGE_STATE_CAPABILITY" = pm-disable-enable ] || {
    printf '%s\n' 'no help-proven pm disable-user/enable commands are available' >&2
    exit 1
  }
  PACKAGE_OPERATION='pm disable-user --user 0'
  PACKAGE_RESTORE='pm enable --user 0'
}

restore_command() {
  [ "$PACKAGE_STATE_CAPABILITY" = pm-disable-enable ] || return 1
  printf '%s\n' 'pm enable'
}

restore_package() {
  [ "$PACKAGE_STATE_CAPABILITY" = pm-disable-enable ] || return 1
  RESTORE_ENABLE_STATUS=0
  adb_shell pm enable --user 0 "$1" || RESTORE_ENABLE_STATUS=$?
  capture_package_state "$1" || return 1
  package_list_contains "$PACKAGE_ENABLED" "$1" || {
    printf 'restore verification failed for %s: not enabled\n' "$1" >&2
    return 1
  }
  if package_list_contains "$PACKAGE_DISABLED" "$1"; then
    printf 'restore verification failed for %s: still disabled\n' "$1" >&2
    return 1
  fi
}

package_list_contains() {
  package_list=$1
  package=$2
  printf '%s\n' "$package_list" | awk -v package="$package" '$0 == "package:" package { found = 1 } END { exit found ? 0 : 1 }'
}

active_package_list() {
  read_shell pm list packages -e || return 1
  ACTIVE_PACKAGES=$ACTUAL
}

capture_package_state() {
  state_package=$1
  read_shell pm list packages -e || return 1
  PACKAGE_ENABLED=$ACTUAL
  read_shell pm list packages -d || return 1
  PACKAGE_DISABLED=$ACTUAL
}

require_preserved_active_packages() {
  active_packages=$1
  [ "${GUARD_BASELINE_ACTIVE_PACKAGES+x}" ] || {
    printf '%s\n' 'guard enabled-package baseline is missing' >&2
    return 1
  }
  while IFS= read -r required_package; do
    if [ "$required_package" = com.amazon.ftv.screensaver ] &&
      [ "${LEGACY_SCREENSAVER_RESTORE:-no}" = yes ] &&
      { ! package_list_contains "$GUARD_BASELINE_ACTIVE_PACKAGES" "$required_package" ||
        recorded_package_exists "$LEGACY_RESTORE_LEDGER" "$required_package"; }
    then
      continue
    fi
    package_list_contains "$active_packages" "$required_package" || {
      printf 'guard missing enabled package: %s\n' "$required_package" >&2
      return 1
    }
  done < "$MANIFEST_DIR/preserve-core.txt"
  while IFS= read -r required_package; do
    if package_list_contains "$GUARD_BASELINE_ACTIVE_PACKAGES" "$required_package"; then
      package_list_contains "$active_packages" "$required_package" || {
        printf 'guard missing enabled package: %s\n' "$required_package" >&2
        return 1
      }
    fi
  done < "$MANIFEST_DIR/preserve-user-apps.txt"
}

load_baseline_active_packages() {
  baseline_packages_file=$1/packages-enabled.txt
  [ -f "$baseline_packages_file" ] && [ ! -L "$baseline_packages_file" ] || {
    printf '%s\n' 'guard enabled-package baseline is missing' >&2
    return 1
  }
  GUARD_BASELINE_ACTIVE_PACKAGES=$(cat "$baseline_packages_file") || return 1
}

require_usb_adb() {
  usb_value=$1
  case ",$usb_value," in
    *,adb,*|*",adb,"*) ;;
    *) printf 'guard requires USB configuration containing adb: %s\n' "$usb_value" >&2; return 1 ;;
  esac
}

read_guard_value() {
  guard_label=$1
  shift
  read_shell "$@" || {
    printf 'guard could not read %s\n' "$guard_label" >&2
    return 1
  }
  GUARD_VALUE=$ACTUAL
}

read_adb_transport() {
  if ! GUARD_VALUE=$(network_adb_cmd get-state); then
    printf '%s\n' 'guard could not reach TCP adb transport' >&2
    return 1
  fi
  strip_one_trailing_cr "$GUARD_VALUE"
  GUARD_VALUE=$NORMALIZED
}

require_projectivy_version() {
  read_shell dumpsys package "$PROJECTIVY_PACKAGE" || {
    printf '%s\n' 'guard could not inspect Projectivy Launcher' >&2
    return 1
  }
  projectivy_print_installed_identity "$ACTUAL"
  [ "$PROJECTIVY_INSTALLED_VERSION_CODE" = "$PROJECTIVY_VERSION_CODE" ] || {
    printf 'guard Projectivy version code expected=%s actual=%s\n' "$PROJECTIVY_VERSION_CODE" "$PROJECTIVY_INSTALLED_VERSION_CODE" >&2
    return 1
  }
  [ "$PROJECTIVY_INSTALLED_VERSION_NAME" = "$PROJECTIVY_VERSION_NAME" ] || {
    printf 'guard Projectivy version name expected=%s actual=%s\n' "$PROJECTIVY_VERSION_NAME" "$PROJECTIVY_INSTALLED_VERSION_NAME" >&2
    return 1
  }
}

require_projectivy_ready() {
  require_projectivy_version || return 1
  projectivy_launch=$(adb_shell am start -n "$PROJECTIVY_COMPONENT") || {
    printf '%s\n' 'Projectivy Launcher direct launch failed' >&2
    return 1
  }
  case "$projectivy_launch" in
    *'Starting: Intent'*) ;;
    *) printf '%s\n' 'Projectivy Launcher direct launch did not report a launch intent' >&2; return 1 ;;
  esac
  projectivy_try=0
  while :; do
    read_shell dumpsys window windows || return 1
    projectivy_focus=$(printf '%s\n' "$ACTUAL" | sed -n 's/.*mCurrentFocus=Window{[^ ]* [^ ]* \([^} ]*\).*/\1/p' | head -n 1)
    case "$projectivy_focus" in "$PROJECTIVY_COMPONENT"|"$PROJECTIVY_PACKAGE/.ui.home.MainActivity") break ;; esac
    projectivy_try=$((projectivy_try + 1)); [ "$projectivy_try" -lt 3 ] || { printf 'Projectivy Launcher focus expected=%s actual=%s\n' "$PROJECTIVY_COMPONENT" "$projectivy_focus" >&2; return 1; }
    sleep 1
  done
}

read_settings_route_baseline_value() {
  route_baseline_text=$1
  route_baseline_action=$2
  if ! SETTINGS_ROUTE_BASELINE_VALUE=$(printf '%s\n' "$route_baseline_text" | awk -F= -v action="$route_baseline_action" '
    $1 == action { count++; sub(/^[^=]*=/, ""); value = $0 }
    END { if (count != 1) exit 1; printf "%s", value }
  '); then
    printf 'Settings resolver baseline action is missing or duplicated: %s\n' "$route_baseline_action" >&2
    return 1
  fi
}

validate_settings_route_baseline_text() {
  route_baseline_text=$1
  route_baseline_count=$(printf '%s\n' "$route_baseline_text" | awk 'NF { count++ } END { print count + 0 }')
  [ "$route_baseline_count" = 10 ] || {
    printf 'Settings resolver baseline expected=10 routes actual=%s\n' "$route_baseline_count" >&2
    return 1
  }
  settings_route_lines | while IFS='|' read -r settings_action expected_component expected_focus route_kind; do
    read_settings_route_baseline_value "$route_baseline_text" "$settings_action" || exit 1
    parse_resolver_output Settings "$SETTINGS_ROUTE_BASELINE_VALUE" || exit 1
    [ "$RESOLVER_COMPONENT" = "$expected_component" ] || {
      printf 'Settings resolver baseline expected=%s actual=%s action=%s\n' \
        "$expected_component" "$RESOLVER_COMPONENT" "$settings_action" >&2
      exit 1
    }
  done
}

load_settings_route_baseline() {
  route_baseline_dir=$1
  route_baseline_file=$route_baseline_dir/settings-route-resolvers.txt
  [ -f "$route_baseline_file" ] && [ ! -L "$route_baseline_file" ] || {
    printf '%s\n' 'Settings resolver baseline is missing' >&2
    return 1
  }
  GUARD_SETTINGS_ROUTE_BASELINE=$(cat "$route_baseline_file") || return 1
  validate_settings_route_baseline_text "$GUARD_SETTINGS_ROUTE_BASELINE"
}

require_settings_routes() {
  settings_route_lines | while IFS='|' read -r settings_action expected_component expected_focus route_kind; do
    read_shell cmd package resolve-activity --brief -a "$settings_action" || { settings_cleanup; exit 1; }
    resolver_raw=$ACTUAL
    parse_resolver_output Settings "$resolver_raw" || exit 1
    if [ -n "${GUARD_SETTINGS_ROUTE_BASELINE+x}" ]; then
      read_settings_route_baseline_value "$GUARD_SETTINGS_ROUTE_BASELINE" "$settings_action" || exit 1
      [ "$RESOLVER_COMPONENT" = "$SETTINGS_ROUTE_BASELINE_VALUE" ] || {
        printf 'Settings resolver changed from baseline expected=%s actual=%s action=%s\n' \
          "$SETTINGS_ROUTE_BASELINE_VALUE" "$RESOLVER_COMPONENT" "$settings_action" >&2
        exit 1
      }
    fi
    [ "$RESOLVER_COMPONENT" = "$expected_component" ] || {
      printf 'Settings resolver expected=%s actual=%s action=%s\n' "$expected_component" "$RESOLVER_COMPONENT" "$settings_action" >&2
      exit 1
    }
  done
}

verify_active_packages() {
  active_package_list || return 1
  require_preserved_active_packages "$ACTIVE_PACKAGES" || return 1
}

verify_value() {
  verify_label=$1
  verify_expected=$2
  shift 2
  read_guard_value "$verify_label" "$@" || return 1
  [ "$GUARD_VALUE" = "$verify_expected" ] || {
    printf 'verify %s expected=%s actual=%s\n' "$verify_label" "$verify_expected" "$GUARD_VALUE" >&2
    return 1
  }
}

verify_usb_adb() {
  verify_label=$1
  shift
  read_guard_value "$verify_label" "$@" || return 1
  require_usb_adb "$GUARD_VALUE" || {
    printf 'verify requires USB configuration containing adb: %s\n' "$GUARD_VALUE" >&2
    return 1
  }
}

verify_tcp_8009() {
  require_tcp_8009 || return 1
  printf '%s\n' 'TCP8009=PASS'
  # A listener is only transport evidence. It cannot establish that a person
  # or a non-ADB remote successfully moved the live Fire TV UI.
  printf '%s\n' 'NETWORK_REMOTE_OBSERVED=UNVERIFIED'
}

verify_adb_persistence() {
  case "$SERIAL" in
    *:5555) ;;
    *) [ -n "$NETWORK_SERIAL" ] || { printf '%s\n' 'USB primary requires --network-serial ending in :5555' >&2; return 1; } ;;
  esac
  case "${NETWORK_SERIAL:-$SERIAL}" in
    *:5555) ;;
    *) printf '%s\n' 'network serial must end in :5555' >&2; return 1 ;;
  esac
  require_network_target || return 1
  verify_value adb_enabled 1 settings get global adb_enabled || return 1
  # Fire OS on this target legitimately reports no value for this setting.
  verify_value development_settings_enabled null settings get global development_settings_enabled || return 1
  verify_value init.svc.adbd running getprop init.svc.adbd || {
    printf '%s\n' 'verify adbd is not running' >&2
    return 1
  }
  verify_usb_adb persist.sys.usb.config getprop persist.sys.usb.config || return 1
  verify_usb_adb sys.usb.config getprop sys.usb.config || return 1
  verify_value service.adb.tcp.port 5555 getprop service.adb.tcp.port || return 1
  baseline_file=$BASELINE/verification-baseline.txt
  baseline_persist_port=$(sed -n 's/^persist.adb.tcp.port=//p' "$baseline_file" | head -n 1)
  verify_value persist.adb.tcp.port "$baseline_persist_port" getprop persist.adb.tcp.port || return 1
  read_adb_transport || return 1
  [ "$GUARD_VALUE" = device ] || {
    printf 'verify TCP 5555 is not reachable: %s\n' "$GUARD_VALUE" >&2
    return 1
  }
  printf '%s\n' 'ADB_PERSISTENCE=PASS'
  printf 'NETWORK_ADB_SERIAL=%s\n' "${NETWORK_SERIAL:-$SERIAL}"
  # USB properties prove configuration only. Enumeration needs an independent
  # physical-host observation and is intentionally not inferred here.
  printf '%s\n' 'USB_PHYSICAL_ENUMERATION=UNVERIFIED'
}

verify_vpn_and_locale() {
  [ -n "$BASELINE" ] || { printf '%s\n' '--baseline is required for verify' >&2; return 1; }
  verify_backup_integrity "$BASELINE" || { printf '%s\n' 'baseline integrity verification failed' >&2; return 1; }
  baseline_file=$BASELINE/verification-baseline.txt
  [ -f "$baseline_file" ] || { printf '%s\n' 'baseline verification state is missing' >&2; return 1; }
  baseline_value() { sed -n "s/^$1=//p" "$baseline_file" | head -n 1; }
  verify_value locale "$(baseline_value persist.sys.locale)" getprop persist.sys.locale || return 1
  verify_value system_locales "$(baseline_value system_locales)" getprop system_locales || return 1
  verify_value always_on_vpn_app "$(baseline_value always_on_vpn_app)" settings get secure always_on_vpn_app || return 1
  verify_value always_on_vpn_lockdown "$(baseline_value always_on_vpn_lockdown)" settings get secure always_on_vpn_lockdown || return 1
  capture_tun0_state || return 1
  expected_tun=$(baseline_value tun0)
  actual_tun=absent; [ "$GUARD_TUN0_STATE" != absent ] && actual_tun=present
  [ "$actual_tun" = "$expected_tun" ] || {
    printf 'verify tun0 expected=%s actual=%s\n' "$expected_tun" "$actual_tun" >&2
    return 1
  }
  read_baseline_value "$baseline_file" home_resolver_component || return 1
  parse_home_resolver_output "$BASELINE_VALUE" || return 1
  GUARD_HOME_RESOLVER_COMPONENT=$HOME_RESOLVER_COMPONENT
  load_settings_route_baseline "$BASELINE" || return 1
}

verify() {
  require_target
  validate_manifests
  [ -n "$BASELINE" ] || { printf '%s\n' '--baseline is required for verify' >&2; exit 1; }
  verify_backup_integrity "$BASELINE" || { printf '%s\n' 'baseline integrity verification failed' >&2; exit 1; }
  load_baseline_active_packages "$BASELINE" || exit 1
  verify_active_packages || exit 1
  require_projectivy_ready || exit 1
  read_guard_value bluetooth_on settings get global bluetooth_on || exit 1
  [ "$GUARD_VALUE" = 1 ] || {
    printf 'verify bluetooth_on expected=1 actual=%s\n' "$GUARD_VALUE" >&2
    exit 1
  }
  verify_vpn_and_locale || exit 1
  require_home_resolver || exit 1
  require_settings_routes || exit 1
  verify_adb_persistence || exit 1
  verify_tcp_8009 || exit 1
  printf '%s\n' 'SETTINGS_ROUTES=PASS'
  printf '%s\n' 'VERIFY_GATE=PASS'
}

start_settings_action() {
  settings_action=$1
  if SETTINGS_START_OUTPUT=$(adb_shell am start -a "$settings_action" 2>&1); then
    SETTINGS_START_STATUS=0
  else
    SETTINGS_START_STATUS=$?
  fi
}
settings_cleanup() {
  adb_shell rm -f /sdcard/mantis-ui-smoke.xml >/dev/null 2>&1 || true
  adb_shell input keyevent 4 >/dev/null 2>&1 || true
  adb_shell input keyevent 3 >/dev/null 2>&1 || true
}

normalize_component() {
  case "$1" in
    */.*) component_package=${1%%/*}; printf '%s/%s.%s\n' "$component_package" "$component_package" "${1#*/.}" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

settings_current_focus() {
  read_shell dumpsys window windows || return 1
  SETTINGS_CURRENT_FOCUS=$(printf '%s\n' "$ACTUAL" | sed -n 's/.*mCurrentFocus=Window{[^ ]* [^ ]* \([^} ]*\).*/\1/p' | head -n 1)
  [ -n "$SETTINGS_CURRENT_FOCUS" ] || {
    printf '%s\n' 'Settings current focus is missing' >&2
    return 1
  }
}

settings_focus() {
  settings_focus_expected=$1
  settings_current_focus || return 1
  [ "$(normalize_component "$SETTINGS_CURRENT_FOCUS")" = "$(normalize_component "$settings_focus_expected")" ] || {
    printf 'Settings intermediate focus expected=%s actual=%s\n' "$settings_focus_expected" "$SETTINGS_CURRENT_FOCUS" >&2
    return 1
  }
}

settings_key() {
  adb_shell input keyevent "$@" >/dev/null || return 1
  sleep 1
}

hud_post_select_component_allowed() {
  hud_target=$(normalize_component "$1")
  settings_route_lines | awk -F '|' -v target="$hud_target" '
    function normalize(value, slash, package_name) {
      slash = index(value, "/")
      if (slash && substr(value, slash + 1, 1) == ".") {
        package_name = substr(value, 1, slash - 1)
        return package_name "/" package_name substr(value, slash + 1)
      }
      return value
    }
    BEGIN {
      if (target == "com.amazon.tv.launcher/com.amazon.tv.launcher.ui.MainSettingsActivity") allowed = 1
    }
    target == normalize($2) || target == normalize($3) { allowed = 1 }
    END { exit allowed ? 0 : 1 }
  '
}

settings_focus_matches_silent() {
  silent_focus_expected=$1
  silent_focus_tries=0
  while [ "$silent_focus_tries" -lt 3 ]; do
    if read_shell dumpsys window windows 2>/dev/null; then
      silent_focus=$(printf '%s\n' "$ACTUAL" | sed -n 's/.*mCurrentFocus=Window{[^ ]* [^ ]* \([^} ]*\).*/\1/p' | head -n 1)
      if [ -n "$silent_focus" ] &&
        [ "$(normalize_component "$silent_focus")" = "$(normalize_component "$silent_focus_expected")" ]; then
        SETTINGS_CURRENT_FOCUS=$silent_focus
        return 0
      fi
    fi
    silent_focus_tries=$((silent_focus_tries + 1))
    [ "$silent_focus_tries" -ge 3 ] || sleep 1
  done
  return 1
}

prove_stock_settings_hud_once() {
  settings_key 176 >/dev/null 2>&1 || true
  if ! settings_focus_matches_silent com.amazon.tv.settings.v2/.hud.HudActivity; then
    settings_key --longpress 3 >/dev/null 2>&1 || true
    settings_focus_matches_silent com.amazon.tv.settings.v2/.hud.HudActivity || {
      printf '%s\n' 'HUD entry failed after keyevent 176 and long-press Home' >&2
      settings_cleanup
      return 75
    }
  fi
  read_shell uiautomator dump /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  read_shell cat /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  printf '%s\n' "$ACTUAL" | awk '
    BEGIN { RS = "<node " }
    index($0, "resource-id=\"com.amazon.tv.settings.v2:id/hud_settings_button\"") &&
    index($0, "enabled=\"true\"") && index($0, "focusable=\"true\"") &&
    index($0, "clickable=\"true\"") { found++ }
    END { exit found == 1 ? 0 : 1 }
  ' || {
    printf '%s\n' 'HUD Settings tile is missing or unusable' >&2
    settings_cleanup
    return 1
  }
  for hud_step in 1 2 3 4; do
    settings_key 22 || { settings_cleanup; return 1; }
    settings_focus_matches_silent com.amazon.tv.settings.v2/.hud.HudActivity || {
      printf '%s\n' 'HUD focus changed during Settings navigation' >&2
      settings_cleanup
      return 75
    }
  done
  read_shell uiautomator dump /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  read_shell cat /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  printf '%s\n' "$ACTUAL" | awk '
    BEGIN { RS = "<node " }
    index($0, "resource-id=\"com.amazon.tv.settings.v2:id/hud_settings_button\"") &&
    index($0, "focused=\"true\"") { found++ }
    END { exit found == 1 ? 0 : 1 }
  ' || {
    printf '%s\n' 'HUD Settings tile did not gain focus' >&2
    settings_cleanup
    return 75
  }
  settings_key 23 || { settings_cleanup; return 1; }
  settings_current_focus || { settings_cleanup; return 1; }
  hud_post_select_component_allowed "$SETTINGS_CURRENT_FOCUS" || {
    printf 'HUD Settings selection did not enter a known stock Settings destination: %s\n' "$SETTINGS_CURRENT_FOCUS" >&2
    settings_cleanup
    return 75
  }
  settings_cleanup
}

prove_stock_settings_hud() {
  hud_attempt=1
  while [ "$hud_attempt" -le 3 ]; do
    if prove_stock_settings_hud_once; then return 0; else hud_result=$?; fi
    [ "$hud_result" = 75 ] || return "$hud_result"
    [ "$hud_attempt" -lt 3 ] || return 1
    printf 'HUD navigation retry after transient focus loss: attempt %s\n' "$hud_attempt" >&2
    sleep 3
    hud_attempt=$((hud_attempt + 1))
  done
  return 1
}

open_stock_settings_root() {
  SETTINGS_GRID_NAV_MODE=focus
  root_launch=$(adb_shell am start -a android.intent.action.MAIN -f 0x04000000 -n com.amazon.tv.launcher/.ui.MainSettingsActivity 2>&1) || {
    printf '%s\n' 'stock Settings root launch failed' >&2
    return 1
  }
  case "$root_launch" in
    *'Starting: Intent'*) ;;
    *) printf '%s\n' 'stock Settings root launch failed' >&2; return 1 ;;
  esac
  settings_focus com.amazon.tv.launcher/.ui.MainSettingsActivity || return 1
  # CLEAR_TOP can retain another tile or return before the grid has focus.
  # Move focus to the top-left with directional keys only, and never select
  # anything until the Network tile is visibly focused.
  grid_attempt=1
  grid_title=
  grid_detail=
  while [ "$grid_attempt" -le 3 ]; do
    grid_title=
    if grid_output=$(stock_grid_focus 2>&1); then
      grid_title=$grid_output
      grid_detail="focused=$grid_title"
      [ "$grid_title" != Network ] || return 0
    else
      grid_detail=$(printf '%s\n' "$grid_output" | sed -n '1p')
    fi
    [ "$grid_attempt" -lt 3 ] || break
    settings_focus com.amazon.tv.launcher/.ui.MainSettingsActivity || return 1
    printf 'Settings grid focus recovery attempt=%s\n' "$grid_attempt" >&2
    for grid_key in 19 19 19 21 21 21 21; do
      settings_key "$grid_key" || return 1
    done
    grid_attempt=$((grid_attempt + 1))
  done
  if [ "$grid_detail" = 'Settings grid has 0 focused tiles' ]; then
    settings_focus com.amazon.tv.launcher/.ui.MainSettingsActivity || return 1
    if stock_grid_tap_point Network >/dev/null; then
      SETTINGS_GRID_NAV_MODE=tap
      printf '%s\n' 'Settings grid navigation=verified-tap' >&2
      return 0
    fi
  fi
  printf 'Settings root grid did not focus Network: actual=%s detail=%s\n' \
    "${grid_title:-unreadable}" "${grid_detail:-none}" >&2
  return 1
}

stock_grid_focus() {
  read_shell uiautomator dump /sdcard/mantis-ui-smoke.xml || return 1
  read_shell cat /sdcard/mantis-ui-smoke.xml || return 1
  printf '%s\n' "$ACTUAL" | python3 "$SCRIPT_DIR/settings-grid-focus.py"
}

stock_grid_tap_point() {
  tap_title=$1
  read_shell uiautomator dump /sdcard/mantis-ui-smoke.xml || return 1
  read_shell cat /sdcard/mantis-ui-smoke.xml || return 1
  if tap_point=$(printf '%s\n' "$ACTUAL" | python3 "$SCRIPT_DIR/settings-grid-tap.py" "$tap_title"); then
    printf '%s\n' "$tap_point"
  else
    [ "$tap_title" != Network ] || capture_settings_grid_failure || true
    return 1
  fi
}

capture_settings_grid_failure() (
  [ -n "$OUTPUT" ] || exit 0
  umask 077
  capture_dir=$(mktemp -d "$OUTPUT/settings-grid-failure.XXXXXX") || {
    printf '%s\n' 'SETTINGS_GRID_CAPTURE=FAIL could not create private directory' >&2
    exit 1
  }
  if ! printf '%s\n' "$ACTUAL" > "$capture_dir/grid.xml"; then
    printf '%s\n' 'SETTINGS_GRID_CAPTURE=FAIL could not write XML' >&2
    exit 1
  fi
  printf 'SETTINGS_GRID_CAPTURE=%s\n' "$capture_dir/grid.xml" >&2
)

validate_settings_output_dir() {
  [ -n "$OUTPUT" ] || return 0
  case "$OUTPUT" in
    /*) ;;
    *) printf '%s\n' 'verify-settings --output requires an existing absolute directory' >&2; return 64 ;;
  esac
  if [ "$OUTPUT" = / ] || [ ! -d "$OUTPUT" ] || [ -L "$OUTPUT" ] || [ ! -w "$OUTPUT" ]; then
    printf '%s\n' 'verify-settings --output requires an existing absolute writable non-symlink directory' >&2
    return 64
  fi
}

tap_stock_grid_tile() {
  tap_title=$1
  settings_focus com.amazon.tv.launcher/.ui.MainSettingsActivity || return 1
  tap_point=$(stock_grid_tap_point "$tap_title") || return 1
  tap_x=${tap_point%% *}
  tap_y=${tap_point#* }
  adb_shell input tap "$tap_x" "$tap_y" >/dev/null || return 1
  sleep 1
}

expect_stock_grid_tile() {
  expected_grid_tile=$1
  actual_grid_tile=$(stock_grid_focus) || return 1
  [ "$actual_grid_tile" = "$expected_grid_tile" ] || {
    printf 'Settings grid tile expected=%s actual=%s\n' "$expected_grid_tile" "$actual_grid_tile" >&2
    return 1
  }
}

assert_settings_ui() {
  settings_action=$1
  expected_focus=$2
  tries=0
  while :; do
    read_shell dumpsys window windows || { settings_cleanup; return 1; }
    focus=$(printf '%s\n' "$ACTUAL" | sed -n 's/.*mCurrentFocus=Window{[^ ]* [^ ]* \([^} ]*\).*/\1/p' | head -n 1)
    [ "$(normalize_component "$focus")" = "$(normalize_component "$expected_focus")" ] && break
    tries=$((tries + 1)); [ "$tries" -lt 3 ] || { printf 'Settings focus expected=%s actual=%s action=%s\n' "$expected_focus" "$focus" "$settings_action" >&2; settings_cleanup; return 1; }
    sleep 1
  done
  read_shell uiautomator dump /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  read_shell cat /sdcard/mantis-ui-smoke.xml || { settings_cleanup; return 1; }
  case "$ACTUAL" in
    *'<hierarchy'*'<node '*'</hierarchy>'*) ;;
    *) printf 'Settings UI hierarchy was empty: %s\n' "$settings_action" >&2; settings_cleanup; return 1 ;;
  esac
  settings_cleanup
}

stock_menu_settings_navigation() {
  # The component resolver remains the identity check. These key events keep
  # protected routes within stock UI; no shell settings launch or setting write
  # is attempted. A changed layout fails the subsequent focused-UI assertion.
  settings_action=$1
  open_stock_settings_root || return 1
  case "$settings_action" in
    android.settings.SETTINGS) ;;
    android.settings.DISPLAY_SETTINGS)
      if [ "$SETTINGS_GRID_NAV_MODE" = tap ]; then tap_stock_grid_tile "Display & Sounds" || return 1
      else settings_key 20 || return 1; expect_stock_grid_tile "Display & Sounds" || return 1; settings_key 23 || return 1; fi
      ;;
    android.settings.ACCESSIBILITY_SETTINGS)
      if [ "$SETTINGS_GRID_NAV_MODE" = tap ]; then tap_stock_grid_tile Accessibility || return 1
      else for n in 1 2; do settings_key 20 || return 1; done; for n in 1 2; do settings_key 22 || return 1; done; expect_stock_grid_tile Accessibility || return 1; settings_key 23 || return 1; fi
      ;;
    com.amazon.device.settings.action.DATE_TIME|com.amazon.device.settings.action.LANGUAGE)
      if [ "$SETTINGS_GRID_NAV_MODE" = tap ]; then tap_stock_grid_tile Preferences || return 1
      else settings_key 20 || return 1; for n in 1 2; do settings_key 22 || return 1; done; expect_stock_grid_tile Preferences || return 1; settings_key 23 || return 1; fi
      settings_focus com.amazon.tv.settings.v2/.tv.preferences.PreferencesActivity || return 1
      if [ "$settings_action" = com.amazon.device.settings.action.LANGUAGE ]; then for n in 1 2 3 4 5 6 7; do settings_key 20 || return 1; done; settings_key 23 || return 1; fi
      ;;
  esac
}

verify_settings() {
  validate_settings_output_dir || return $?
  require_target
  prove_stock_settings_hud || exit 1
  settings_route_lines | while IFS='|' read -r settings_action expected_component expected_focus route_kind; do
    read_shell cmd package resolve-activity --brief -a "$settings_action" || { settings_cleanup; exit 1; }
    resolver_raw=$ACTUAL
    parse_resolver_output Settings "$resolver_raw" || { settings_cleanup; exit 1; }
    [ "$RESOLVER_COMPONENT" = "$expected_component" ] || {
      printf 'Settings resolver expected=%s actual=%s action=%s\n' "$expected_component" "$RESOLVER_COMPONENT" "$settings_action" >&2
      settings_cleanup; return 1
    }
    if [ "$route_kind" = stock-menu ]; then
      # On Fire OS, a shell action start can enter a looping compliance handler.
      # The checked resolver plus visible stock-menu path are the actual proof.
      stock_menu_settings_navigation "$settings_action" || { settings_cleanup; exit 1; }
    else
      start_settings_action "$settings_action"
      [ "$route_kind:$SETTINGS_START_STATUS" = shell:0 ] || {
        printf 'Settings action could not be opened: %s\n' "$settings_action" >&2
        settings_cleanup; exit 1
      }
    fi
    assert_settings_ui "$settings_action" "$expected_focus" || { settings_cleanup; exit 1; }
  done
  printf '%s\n' 'SETTINGS_ROUTES=PASS'
  printf '%s\n' 'DEVELOPER_OPTIONS=PASS'
  printf '%s\n' 'UI_SMOKE=PASS'
  printf '%s\n' 'VERIFY_SETTINGS=PASS'
}

require_home_resolver() {
  [ -n "${GUARD_HOME_RESOLVER_COMPONENT:-}" ] || {
    printf '%s\n' 'guard HOME resolver baseline is missing' >&2
    return 1
  }
  capture_home_resolver || return 1
  [ "$HOME_RESOLVER_COMPONENT" = "$GUARD_HOME_RESOLVER_COMPONENT" ] || {
    printf 'guard HOME resolver expected=%s actual=%s\n' \
      "$GUARD_HOME_RESOLVER_COMPONENT" "$HOME_RESOLVER_COMPONENT" >&2
    return 1
  }
}

require_tcp_8009() {
  read_shell netstat -ltn || return 1
  printf '%s\n' "$ACTUAL" | awk '/[:.]8009[[:space:]].*LISTEN/ { found = 1 } END { exit found ? 0 : 1 }' || {
    printf '%s\n' 'guard TCP 8009 is not listening' >&2
    return 1
  }
}

capture_tun0_state() {
  read_tun0_state || return 1
  GUARD_TUN0_STATE=$TUN0_STATE
}

capture_guard_baseline() {
  case "$SERIAL" in *:5555) ;; *) [ -n "$NETWORK_SERIAL" ] || { printf '%s\n' 'USB primary requires --network-serial ending in :5555' >&2; return 1; } ;; esac
  require_network_target || return 1
  active_package_list || return 1
  GUARD_BASELINE_ACTIVE_PACKAGES=$ACTIVE_PACKAGES
  require_preserved_active_packages "$ACTIVE_PACKAGES" || return 1
  require_projectivy_ready || return 1
  read_guard_value bluetooth_on settings get global bluetooth_on || return 1
  GUARD_BLUETOOTH_ON=$GUARD_VALUE
  [ "$GUARD_BLUETOOTH_ON" = 1 ] || { printf 'guard bluetooth_on expected=1 actual=%s\n' "$GUARD_BLUETOOTH_ON" >&2; return 1; }
  read_guard_value locale getprop persist.sys.locale || return 1
  GUARD_LOCALE=$GUARD_VALUE
  read_guard_value system_locales getprop system_locales || return 1
  GUARD_SYSTEM_LOCALES=$GUARD_VALUE
  read_guard_value adb_enabled settings get global adb_enabled || return 1
  GUARD_ADB_ENABLED=$GUARD_VALUE
  [ "$GUARD_ADB_ENABLED" = 1 ] || { printf 'guard adb_enabled expected=1 actual=%s\n' "$GUARD_ADB_ENABLED" >&2; return 1; }
  read_guard_value development_settings_enabled settings get global development_settings_enabled || return 1
  GUARD_DEVELOPMENT_SETTINGS_ENABLED=$GUARD_VALUE
  # Fire OS on the supported build returns null while the stock Developer
  # Options screen remains accessible. Capture the observed value and require
  # it to stay unchanged after every package operation.
  read_guard_value persist_sys_usb_config getprop persist.sys.usb.config || return 1
  GUARD_PERSIST_USB_CONFIG=$GUARD_VALUE
  require_usb_adb "$GUARD_PERSIST_USB_CONFIG" || return 1
  read_guard_value sys_usb_config getprop sys.usb.config || return 1
  GUARD_SYS_USB_CONFIG=$GUARD_VALUE
  require_usb_adb "$GUARD_SYS_USB_CONFIG" || return 1
  read_guard_value service_adb_tcp_port getprop service.adb.tcp.port || return 1
  GUARD_SERVICE_ADB_TCP_PORT=$GUARD_VALUE
  [ "$GUARD_SERVICE_ADB_TCP_PORT" = 5555 ] || { printf 'guard service.adb.tcp.port expected=5555 actual=%s\n' "$GUARD_SERVICE_ADB_TCP_PORT" >&2; return 1; }
  read_guard_value persist_adb_tcp_port getprop persist.adb.tcp.port || return 1
  GUARD_PERSIST_ADB_TCP_PORT=$GUARD_VALUE
  read_guard_value init_svc_adbd getprop init.svc.adbd || return 1
  GUARD_INIT_SVC_ADBD=$GUARD_VALUE
  [ "$GUARD_INIT_SVC_ADBD" = running ] || { printf 'guard init.svc.adbd expected=running actual=%s\n' "$GUARD_INIT_SVC_ADBD" >&2; return 1; }
  read_guard_value adbd pidof adbd || return 1
  GUARD_ADBD_PID=$GUARD_VALUE
  [ -n "$GUARD_ADBD_PID" ] || { printf '%s\n' 'guard adbd is not running' >&2; return 1; }
  read_guard_value always_on_vpn_app settings get secure always_on_vpn_app || return 1
  GUARD_ALWAYS_ON_VPN_APP=$GUARD_VALUE
  read_guard_value always_on_vpn_lockdown settings get secure always_on_vpn_lockdown || return 1
  GUARD_ALWAYS_ON_VPN_LOCKDOWN=$GUARD_VALUE
  capture_tun0_state || return 1
  capture_home_resolver || return 1
  GUARD_HOME_RESOLVER_COMPONENT=$HOME_RESOLVER_COMPONENT
  require_tcp_8009 || return 1
  require_settings_routes || return 1
  case "${NETWORK_SERIAL:-$SERIAL}" in
    *:5555) ;;
    *) printf 'guard requires a TCP adb serial ending in :5555\n' >&2; return 1 ;;
  esac
  read_adb_transport || return 1
  [ "$GUARD_VALUE" = device ] || { printf 'guard TCP 5555 is not reachable: %s\n' "$GUARD_VALUE" >&2; return 1; }
}

read_baseline_value() {
  baseline_file=$1
  baseline_key=$2
  if ! BASELINE_VALUE=$(awk -F= -v key="$baseline_key" '
    $1 == key { count++; sub(/^[^=]*=/, ""); value = $0 }
    END { if (count != 1) exit 1; printf "%s", value }
  ' "$baseline_file"); then
    printf 'baseline key is missing or duplicated: %s\n' "$baseline_key" >&2
    return 1
  fi
}

load_guard_baseline() {
  baseline_dir=$1
  baseline_file=$baseline_dir/verification-baseline.txt
  [ -f "$baseline_file" ] && [ ! -L "$baseline_file" ] || {
    printf '%s\n' 'baseline verification state is missing' >&2
    return 1
  }
  load_baseline_active_packages "$baseline_dir" || return 1
  read_baseline_value "$baseline_file" bluetooth_on || return 1; GUARD_BLUETOOTH_ON=$BASELINE_VALUE
  read_baseline_value "$baseline_file" persist.sys.locale || return 1; GUARD_LOCALE=$BASELINE_VALUE
  read_baseline_value "$baseline_file" system_locales || return 1; GUARD_SYSTEM_LOCALES=$BASELINE_VALUE
  read_baseline_value "$baseline_file" adb_enabled || return 1; GUARD_ADB_ENABLED=$BASELINE_VALUE
  read_baseline_value "$baseline_file" development_settings_enabled || return 1; GUARD_DEVELOPMENT_SETTINGS_ENABLED=$BASELINE_VALUE
  read_baseline_value "$baseline_file" persist.sys.usb.config || return 1; GUARD_PERSIST_USB_CONFIG=$BASELINE_VALUE
  read_baseline_value "$baseline_file" sys.usb.config || return 1; GUARD_SYS_USB_CONFIG=$BASELINE_VALUE
  read_baseline_value "$baseline_file" service.adb.tcp.port || return 1; GUARD_SERVICE_ADB_TCP_PORT=$BASELINE_VALUE
  read_baseline_value "$baseline_file" persist.adb.tcp.port || return 1; GUARD_PERSIST_ADB_TCP_PORT=$BASELINE_VALUE
  read_baseline_value "$baseline_file" init.svc.adbd || return 1; GUARD_INIT_SVC_ADBD=$BASELINE_VALUE
  read_baseline_value "$baseline_file" always_on_vpn_app || return 1; GUARD_ALWAYS_ON_VPN_APP=$BASELINE_VALUE
  read_baseline_value "$baseline_file" always_on_vpn_lockdown || return 1; GUARD_ALWAYS_ON_VPN_LOCKDOWN=$BASELINE_VALUE
  read_baseline_value "$baseline_file" tun0 || return 1; GUARD_BASELINE_TUN0_STATE=$BASELINE_VALUE
  read_baseline_value "$baseline_file" home_resolver_component || return 1
  parse_home_resolver_output "$BASELINE_VALUE" || return 1
  GUARD_HOME_RESOLVER_COMPONENT=$HOME_RESOLVER_COMPONENT
  load_settings_route_baseline "$baseline_dir" || return 1
  [ "$GUARD_BLUETOOTH_ON" = 1 ] || return 1
  [ "$GUARD_ADB_ENABLED" = 1 ] || return 1
  require_usb_adb "$GUARD_PERSIST_USB_CONFIG" || return 1
  require_usb_adb "$GUARD_SYS_USB_CONFIG" || return 1
  [ "$GUARD_SERVICE_ADB_TCP_PORT" = 5555 ] || return 1
  [ "$GUARD_INIT_SVC_ADBD" = running ] || return 1
  case "$GUARD_BASELINE_TUN0_STATE" in present|absent) ;; *) return 1 ;; esac
  read_guard_value adbd pidof adbd || return 1
  GUARD_ADBD_PID=$GUARD_VALUE
  [ -n "$GUARD_ADBD_PID" ] || return 1
  case "$SERIAL" in
    *:5555) ;;
    *) [ -n "$NETWORK_SERIAL" ] || { printf '%s\n' 'USB primary requires --network-serial ending in :5555' >&2; return 1; } ;;
  esac
  case "${NETWORK_SERIAL:-$SERIAL}" in
    *:5555) ;;
    *) printf '%s\n' 'network serial must end in :5555' >&2; return 1 ;;
  esac
  require_network_target || return 1
}

guard_unchanged_value() {
  guard_label=$1
  expected_value=$2
  shift 2
  read_guard_value "$guard_label" "$@" || return 1
  [ "$GUARD_VALUE" = "$expected_value" ] || {
    printf 'guard changed %s expected=%s actual=%s\n' "$guard_label" "$expected_value" "$GUARD_VALUE" >&2
    return 1
  }
}

compact_guard() {
  active_package_list || return 1
  require_preserved_active_packages "$ACTIVE_PACKAGES" || return 1
  require_projectivy_version || return 1
  guard_unchanged_value bluetooth_on "$GUARD_BLUETOOTH_ON" settings get global bluetooth_on || return 1
  guard_unchanged_value locale "$GUARD_LOCALE" getprop persist.sys.locale || return 1
  guard_unchanged_value system_locales "$GUARD_SYSTEM_LOCALES" getprop system_locales || return 1
  guard_unchanged_value adb_enabled "$GUARD_ADB_ENABLED" settings get global adb_enabled || return 1
  guard_unchanged_value development_settings_enabled "$GUARD_DEVELOPMENT_SETTINGS_ENABLED" settings get global development_settings_enabled || return 1
  guard_unchanged_value persist_sys_usb_config "$GUARD_PERSIST_USB_CONFIG" getprop persist.sys.usb.config || return 1
  require_usb_adb "$GUARD_VALUE" || return 1
  guard_unchanged_value sys_usb_config "$GUARD_SYS_USB_CONFIG" getprop sys.usb.config || return 1
  require_usb_adb "$GUARD_VALUE" || return 1
  guard_unchanged_value service_adb_tcp_port "$GUARD_SERVICE_ADB_TCP_PORT" getprop service.adb.tcp.port || return 1
  [ "$GUARD_VALUE" = 5555 ] || return 1
  guard_unchanged_value persist_adb_tcp_port "$GUARD_PERSIST_ADB_TCP_PORT" getprop persist.adb.tcp.port || return 1
  guard_unchanged_value init_svc_adbd "$GUARD_INIT_SVC_ADBD" getprop init.svc.adbd || return 1
  guard_unchanged_value adbd "$GUARD_ADBD_PID" pidof adbd || return 1
  [ -n "$GUARD_VALUE" ] || { printf '%s\n' 'guard adbd is not running' >&2; return 1; }
  guard_unchanged_value always_on_vpn_app "$GUARD_ALWAYS_ON_VPN_APP" settings get secure always_on_vpn_app || return 1
  guard_unchanged_value always_on_vpn_lockdown "$GUARD_ALWAYS_ON_VPN_LOCKDOWN" settings get secure always_on_vpn_lockdown || return 1
  capture_tun0_state || return 1
  [ "$GUARD_TUN0_STATE" = "$GUARD_BASELINE_TUN0_STATE" ] || {
    printf 'guard changed tun0 presence expected=%s actual=%s\n' "$GUARD_BASELINE_TUN0_STATE" "$GUARD_TUN0_STATE" >&2
    return 1
  }
  require_home_resolver || return 1
  require_tcp_8009 || return 1
  require_settings_routes || return 1
  require_network_target || return 1
  read_adb_transport || return 1
  [ "$GUARD_VALUE" = device ] || { printf 'guard TCP 5555 is not reachable: %s\n' "$GUARD_VALUE" >&2; return 1; }
}

rollback_recorded_packages() {
  removed_file=$1
  rollback_mode=${2:-strict}
  backup_dir=$(dirname "$removed_file")
  restore_journal=$backup_dir/restore-journal.txt
  rollback_file=$(mktemp "${TMPDIR:-/tmp}/mantis-rollback.XXXXXX") || return 1
  awk '{ lines[NR] = $0 } END { for (line = NR; line > 0; line--) print lines[line] }' "$removed_file" > "$rollback_file"
  rollback_ok=yes
  rollback_defer_guard=no
  while IFS= read -r rollback_package; do
    [ -n "$rollback_package" ] || continue
    recorded_package_exists "$removed_file" "$rollback_package" || continue
    rollback_result=0
    if [ "$rollback_mode" = apply ] && [ "$rollback_defer_guard" = yes ]; then
      restore_recorded_package "$backup_dir" "$rollback_package" deferred || rollback_result=$?
    else
      restore_recorded_package "$backup_dir" "$rollback_package" || rollback_result=$?
    fi
    if [ "$rollback_result" -eq 2 ]; then
      # The inverse enable and both package inventories were verified, but
      # its global safety guard did not pass. A batch rollback may finish all
      # inverses and check the final state; an explicit restore stops here.
      if [ "$rollback_mode" = apply ]; then
        printf 'rollback enabled %s; safety guard pending\n' "$rollback_package" >&2
        rollback_defer_guard=yes
        continue
      fi
      printf 'rollback enabled %s; safety guard failed, recovery ledger retained\n' "$rollback_package" >&2
      rollback_ok=no
      break
    fi
    if [ "$rollback_result" -ne 0 ]; then
      printf 'rollback enable failed for %s\n' "$rollback_package" >&2
      rollback_ok=no
      break
    fi
  done < "$rollback_file"
  if [ "$rollback_ok" = yes ] && [ "$rollback_defer_guard" = yes ]; then
    finalize_deferred_rollback "$removed_file" "$rollback_file" || rollback_ok=no
  fi
  rm -f "$rollback_file"
  [ "$rollback_ok" = yes ]
}

finalize_deferred_rollback() {
  deferred_ledger=$1
  deferred_file=$2
  deferred_backup=$(dirname "$deferred_ledger")
  if ! compact_guard; then
    printf 'rollback safety guard still fails; recovery ledger preserved at %s\n' "$deferred_backup" >&2
    return 1
  fi
  # Validate every inverse and its durable journal before pruning any entry.
  while IFS= read -r deferred_package; do
    [ -n "$deferred_package" ] || continue
    recorded_package_exists "$deferred_ledger" "$deferred_package" || continue
    grep -Fqx "attempt $deferred_package" "$deferred_backup/restore-journal.txt" || return 1
    if ! grep -Fqx "success $deferred_package" "$deferred_backup/restore-journal.txt" &&
      ! grep -Fqx "success-after-error $deferred_package" "$deferred_backup/restore-journal.txt"
    then
      printf 'rollback journal lacks verified enable for %s\n' "$deferred_package" >&2
      return 1
    fi
    capture_package_state "$deferred_package" || return 1
    if ! package_list_contains "$PACKAGE_ENABLED" "$deferred_package" ||
      package_list_contains "$PACKAGE_DISABLED" "$deferred_package"
    then
      printf 'rollback package state remains unverified for %s\n' "$deferred_package" >&2
      return 1
    fi
  done < "$deferred_file"
  while IFS= read -r deferred_package; do
    [ -n "$deferred_package" ] || continue
    recorded_package_exists "$deferred_ledger" "$deferred_package" || continue
    append_restore_record "$deferred_backup" reconciled-enabled "$deferred_package" || return 1
    remove_recorded_package "$deferred_ledger" "$deferred_package" || return 1
  done < "$deferred_file"
}

rollback_batch() {
  failed_package=$1
  removed_file=$2
  journal_file=$3
  rollback_ok=yes
  if [ -n "$failed_package" ]; then
    printf 'rollback %s\n' "$failed_package" >> "$journal_file"
    if recorded_package_exists "$removed_file" "$failed_package"; then
      restore_recorded_package "$(dirname "$removed_file")" "$failed_package" || rollback_ok=no
    fi
  fi
  rollback_recorded_packages "$removed_file" apply || rollback_ok=no
  [ "$rollback_ok" = yes ]
}

refresh_backup_checksums() {
  checksum_files "$1" || {
    printf 'could not refresh backup checksums: %s\n' "$1" >&2
    return 1
  }
}

validate_recorded_package() {
  recorded_candidate=$1
  case "$recorded_candidate" in
    ''|*[!A-Za-z0-9._]*) return 1 ;;
  esac
  if [ "$recorded_candidate" = com.amazon.ftv.screensaver ] &&
    [ "${LEGACY_SCREENSAVER_RESTORE:-no}" = yes ]; then
    return 0
  fi
  script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
  awk -v package="$recorded_candidate" '$0 == package { found = 1 } END { exit found ? 0 : 1 }' \
    "$MANIFEST_DIR/remove-user0.txt" "$MANIFEST_DIR/remove-if-present-user0.txt"
}

recorded_package_exists() {
  removed_file=$1
  searched_package=$2
  awk -v package="$searched_package" '$0 == package { found = 1 } END { exit found ? 0 : 1 }' "$removed_file"
}

replace_recorded_ledger() {
  removed_file=$1
  replacement_file=$2
  [ -f "$replacement_file" ] || return 1
  mv -f "$replacement_file" "$removed_file" || return 1
  refresh_backup_checksums "$(dirname "$removed_file")"
}

append_recorded_package() {
  removed_file=$1
  ledger_package=$2
  recorded_package_exists "$removed_file" "$ledger_package" && return 0
  ledger_tmp="$removed_file.tmp.$$"
  { cat "$removed_file"; printf '%s\n' "$ledger_package"; } > "$ledger_tmp" || return 1
  replace_recorded_ledger "$removed_file" "$ledger_tmp"
}

remove_recorded_package() {
  removed_file=$1
  ledger_package=$2
  ledger_tmp="$removed_file.tmp.$$"
  awk -v package="$ledger_package" '$0 != package { print }' "$removed_file" > "$ledger_tmp" || return 1
  replace_recorded_ledger "$removed_file" "$ledger_tmp"
}

append_restore_record() {
  backup_dir=$1
  restore_state=$2
  restore_target=$3
  printf '%s %s\n' "$restore_state" "$restore_target" >> "$backup_dir/restore-journal.txt" || return 1
  refresh_backup_checksums "$backup_dir"
}

restore_recorded_package() {
  backup_dir=$1
  restore_target=$2
  restore_guard_mode=${3:-full}
  removed_file=$backup_dir/disabled-successfully.txt
  capture_package_state "$restore_target" || return 1
  if package_list_contains "$PACKAGE_ENABLED" "$restore_target" ||
    ! package_list_contains "$PACKAGE_DISABLED" "$restore_target"
  then
    printf 'restore precondition failed for %s\n' "$restore_target" >&2
    return 1
  fi
  append_restore_record "$backup_dir" attempt "$restore_target" || return 1
  if restore_package "$restore_target"; then
    if [ "$RESTORE_ENABLE_STATUS" -eq 0 ]; then restore_result=success
    else restore_result=success-after-error
    fi
    append_restore_record "$backup_dir" "$restore_result" "$restore_target" || return 1
  else
    append_restore_record "$backup_dir" failure "$restore_target" || return 1
    return 1
  fi
  if [ "$restore_guard_mode" = deferred ]; then
    append_restore_record "$backup_dir" guard-deferred "$restore_target" || return 1
    return 2
  fi
  if ! compact_guard; then
    append_restore_record "$backup_dir" guard-failure "$restore_target" || return 1
    return 2
  fi
  remove_recorded_package "$removed_file" "$restore_target"
}

reconcile_attempted_enables() {
  backup_dir=$1
  removed_file=$backup_dir/disabled-successfully.txt
  restore_journal=$backup_dir/restore-journal.txt
  restore_snapshot=$(mktemp "${TMPDIR:-/tmp}/mantis-restore-journal.XXXXXX") || return 1
  cp "$restore_journal" "$restore_snapshot" || { rm -f "$restore_snapshot"; return 1; }
  reconcile_ok=yes
  while IFS=' ' read -r restore_state restore_target restore_extra; do
    [ "$restore_state" = attempt ] || continue
    [ -z "${restore_extra:-}" ] || { reconcile_ok=no; break; }
    recorded_package_exists "$removed_file" "$restore_target" || continue
    capture_package_state "$restore_target" || { reconcile_ok=no; break; }
    if package_list_contains "$PACKAGE_ENABLED" "$restore_target" &&
      ! package_list_contains "$PACKAGE_DISABLED" "$restore_target"
    then
      if ! compact_guard; then
        append_restore_record "$backup_dir" guard-failure "$restore_target" || true
        reconcile_ok=no
        break
      fi
      append_restore_record "$backup_dir" reconciled-enabled "$restore_target" || { reconcile_ok=no; break; }
      remove_recorded_package "$removed_file" "$restore_target" || { reconcile_ok=no; break; }
    elif package_list_contains "$PACKAGE_DISABLED" "$restore_target" &&
      ! package_list_contains "$PACKAGE_ENABLED" "$restore_target"
    then
      :
    else
      printf 'restore reconciliation found invalid state for %s\n' "$restore_target" >&2
      reconcile_ok=no
      break
    fi
  done < "$restore_snapshot"
  rm -f "$restore_snapshot"
  [ "$reconcile_ok" = yes ]
}

verify_backup_integrity() {
  backup_dir=$1
  [ -d "$backup_dir" ] && [ ! -L "$backup_dir" ] || return 1
  for backup_file in device.txt disabled-successfully.txt operation-journal.txt restore-journal.txt package-mode.txt SHA256SUMS; do
    [ -f "$backup_dir/$backup_file" ] && [ ! -L "$backup_dir/$backup_file" ] || return 1
  done
  (
    cd "$backup_dir"
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum -c SHA256SUMS >/dev/null
    else
      shasum -a 256 -c SHA256SUMS >/dev/null
    fi
  )
}

validate_backup_mode() {
  backup_dir=$1
  expected_mode='PACKAGE_OPERATION=pm disable-user --user 0
PACKAGE_RESTORE=pm enable --user 0'
  actual_mode=$(cat "$backup_dir/package-mode.txt") || return 1
  [ "$actual_mode" = "$expected_mode" ] || {
    printf '%s\n' 'backup package mode mismatch' >&2
    return 1
  }
}

validate_restore_journal() {
  backup_dir=$1
  removed_file=$backup_dir/disabled-successfully.txt
  operation_file=$backup_dir/operation-journal.txt
  restore_file=$backup_dir/restore-journal.txt
  while IFS= read -r package; do
    validate_recorded_package "$package" || {
      printf 'invalid recorded package: %s\n' "$package" >&2
      return 1
    }
  done < "$removed_file"
  while IFS=' ' read -r journal_state journal_package journal_extra; do
    [ -n "$journal_state" ] || continue
    [ -z "${journal_extra:-}" ] || { printf '%s\n' 'invalid operation journal record' >&2; return 1; }
    case "$journal_state" in
      attempt|success|failure|skip|skip-absent|rollback|guard-failure) ;;
      *) printf 'invalid operation journal state: %s\n' "$journal_state" >&2; return 1 ;;
    esac
    validate_recorded_package "$journal_package" || {
      printf 'invalid operation journal package: %s\n' "$journal_package" >&2
      return 1
    }
  done < "$operation_file"
  while IFS=' ' read -r journal_state journal_package journal_extra; do
    [ -n "$journal_state" ] || continue
    [ -z "${journal_extra:-}" ] || { printf '%s\n' 'invalid restore journal record' >&2; return 1; }
    case "$journal_state" in
      attempt|success|success-after-error|failure|guard-failure|guard-deferred|reconciled-enabled) ;;
      *) printf 'invalid restore journal state: %s\n' "$journal_state" >&2; return 1 ;;
    esac
    validate_recorded_package "$journal_package" || {
      printf 'invalid restore journal package: %s\n' "$journal_package" >&2
      return 1
    }
  done < "$restore_file"
}

reconcile_attempted_disables() {
  backup_dir=$1
  removed_file=$backup_dir/disabled-successfully.txt
  operation_file=$backup_dir/operation-journal.txt
  reconciliation_file=$backup_dir/reconciliation-journal.txt
  active_package_list || return 1
  read_shell pm list packages -d || return 1
  disabled_packages=$ACTUAL
  : > "$reconciliation_file"
  while IFS=' ' read -r journal_state journal_package journal_extra; do
    [ "$journal_state" = attempt ] || continue
    [ -z "${journal_extra:-}" ] || return 1
    recorded_package_exists "$removed_file" "$journal_package" && continue
    if ! package_list_contains "$ACTIVE_PACKAGES" "$journal_package" && package_list_contains "$disabled_packages" "$journal_package"; then
      append_recorded_package "$removed_file" "$journal_package" || return 1
      printf 'reconciled %s\n' "$journal_package" >> "$reconciliation_file"
      refresh_backup_checksums "$backup_dir" || return 1
    fi
  done < "$operation_file"
  refresh_backup_checksums "$backup_dir"
}

plan() {
  require_target
  validate_manifests
  require_package_state_capability
  plan_restore=$(restore_command)
  script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
  printf 'PACKAGE_OPERATION=%s\n' "$PACKAGE_OPERATION"
  printf 'PACKAGE_RESTORE=%s\n' "$PACKAGE_RESTORE"
  while IFS= read -r package; do
    printf 'DISABLE=%s RESTORE=%s --user 0 %s\n' "$package" "$plan_restore" "$package"
  done < "$MANIFEST_DIR/remove-user0.txt"
  while IFS= read -r package; do
    printf 'DISABLE_IF_PRESENT=%s RESTORE=%s --user 0 %s\n' "$package" "$plan_restore" "$package"
  done < "$MANIFEST_DIR/remove-if-present-user0.txt"
  printf '%s\n' 'PLAN=PASS'
}

apply() {
  require_usb_primary "$ADB" "$SERIAL" "$NETWORK_SERIAL" || exit 1
  require_target
  validate_manifests
  require_package_state_capability
  require_projectivy_ready || exit 1
  capture_guard_baseline || exit 1
  GUARD_BASELINE_TUN0_STATE=$GUARD_TUN0_STATE
  script_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
  publish_audit || exit 1
  backup_dir=$PUBLISHED_AUDIT_DIR
  removed_file=$backup_dir/disabled-successfully.txt
  journal_file=$backup_dir/operation-journal.txt
  : > "$journal_file"
  refresh_backup_checksums "$backup_dir" || exit 1
  apply_total=$(cat "$MANIFEST_DIR/remove-user0.txt" "$MANIFEST_DIR/remove-if-present-user0.txt" | awk 'END { print NR }')
  apply_count=0
  apply_progress() {
    printf '%s\n' "$1"
    if [ "${MANTIS_PROGRESS_FD:-}" = 3 ]; then printf '%s\n' "$1" >&3; fi
  }
  apply_progress "APPLY_PROGRESS=0/$apply_total"
  for apply_manifest in "$MANIFEST_DIR/remove-user0.txt" "$MANIFEST_DIR/remove-if-present-user0.txt"; do
  while IFS= read -r package; do
    capture_package_state "$package" || { rollback_batch '' "$removed_file" "$journal_file"; exit 1; }
    if ! package_list_contains "$PACKAGE_ENABLED" "$package"; then
      if package_list_contains "$PACKAGE_DISABLED" "$package"; then
        printf 'skip %s\n' "$package" >> "$journal_file"
        refresh_backup_checksums "$backup_dir" || exit 1
        apply_count=$((apply_count + 1))
        apply_progress "APPLY_PROGRESS=$apply_count/$apply_total package=$package skipped=already-disabled"
        continue
      fi
      if [ "$apply_manifest" = "$MANIFEST_DIR/remove-if-present-user0.txt" ]; then
        printf 'skip-absent %s\n' "$package" >> "$journal_file"
        refresh_backup_checksums "$backup_dir" || exit 1
        apply_count=$((apply_count + 1))
        apply_progress "APPLY_PROGRESS=$apply_count/$apply_total package=$package skipped=absent"
        continue
      fi
      rollback_batch '' "$removed_file" "$journal_file" || true
      printf 'candidate package is neither enabled nor disabled: %s\n' "$package" >&2
      exit 1
    fi
    if package_list_contains "$PACKAGE_DISABLED" "$package"; then
      rollback_batch '' "$removed_file" "$journal_file" || true
      printf 'candidate package has conflicting enabled/disabled state: %s\n' "$package" >&2
      exit 1
    fi
    printf 'attempt %s\n' "$package" >> "$journal_file"
    refresh_backup_checksums "$backup_dir" || exit 1
    disable_status=0
    read_shell pm disable-user --user 0 "$package" || disable_status=$?
    if ! capture_package_state "$package"; then
      apply_failed_package=$package
      printf 'failure %s\n' "$package" >> "$journal_file"
      rollback_batch '' "$removed_file" "$journal_file" || true
      refresh_backup_checksums "$backup_dir" || true
      printf 'could not verify disable state for %s\n' "$apply_failed_package" >&2
      exit 1
    fi
    disabled_now=no
    if ! package_list_contains "$PACKAGE_ENABLED" "$package" && package_list_contains "$PACKAGE_DISABLED" "$package"; then
      disabled_now=yes
      append_recorded_package "$removed_file" "$package" || { rollback_batch '' "$removed_file" "$journal_file" || true; exit 1; }
    fi
    if [ "$disabled_now" != yes ]; then
      apply_failed_package=$package
      printf 'failure %s\n' "$package" >> "$journal_file"
      rollback_batch '' "$removed_file" "$journal_file" || true
      refresh_backup_checksums "$backup_dir" || true
      if [ "$disable_status" -ne 0 ]; then
        printf 'disable failed for %s\n' "$apply_failed_package" >&2
      else
        printf 'disable verification failed for %s\n' "$apply_failed_package" >&2
      fi
      exit 1
    fi
    if [ "$disable_status" -ne 0 ]; then
      printf 'command-error-state-verified %s status=%s\n' "$package" "$disable_status" >> "$journal_file"
      printf 'DISABLE_COMMAND_ERROR_STATE_VERIFIED package=%s status=%s\n' "$package" "$disable_status"
    fi
    printf 'success %s\n' "$package" >> "$journal_file"
    refresh_backup_checksums "$backup_dir" || { rollback_batch '' "$removed_file" "$journal_file" || true; exit 1; }
    apply_guard_package=$package
    if ! compact_guard; then
      printf 'guard-failure %s\n' "$apply_guard_package" >> "$journal_file"
      if rollback_batch '' "$removed_file" "$journal_file" &&
        [ ! -s "$removed_file" ] &&
        refresh_backup_checksums "$backup_dir"
      then
        printf '%s\n' 'guard failure restored the current batch while ADB remained reachable' >&2
      else
        refresh_backup_checksums "$backup_dir" || true
        printf 'guard failure rollback incomplete; recovery backup preserved at %s\n' "$backup_dir" >&2
      fi
      exit 1
    fi
    apply_count=$((apply_count + 1))
    apply_progress "APPLY_PROGRESS=$apply_count/$apply_total package=$apply_guard_package"
  done < "$apply_manifest"
  done
  printf 'APPLY_OUTPUT=%s\n' "$backup_dir"
  printf '%s\n' 'APPLY=PASS'
}

restore_backup() {
  backup_dir=$COMMAND_ARG
  verify_backup_integrity "$backup_dir" || { printf '%s\n' 'backup integrity verification failed' >&2; exit 1; }
  validate_backup_mode "$backup_dir" || exit 1
  [ -f "$backup_dir/protected-apps.txt" ] && [ ! -L "$backup_dir/protected-apps.txt" ] ||
    { printf '%s\n' 'backup protected-apps inventory is missing' >&2; exit 1; }
  LEGACY_SCREENSAVER_RESTORE=no
  if ! grep -Fqx com.amazon.ftv.screensaver "$backup_dir/protected-apps.txt"; then
    LEGACY_SCREENSAVER_RESTORE=yes
    LEGACY_RESTORE_LEDGER=$backup_dir/disabled-successfully.txt
  fi
  require_target
  validate_manifests
  require_package_state_capability
  validate_restore_journal "$backup_dir" || exit 1
  reconcile_attempted_disables "$backup_dir" || { printf '%s\n' 'backup reconciliation failed' >&2; exit 1; }
  load_guard_baseline "$backup_dir" || { printf '%s\n' 'could not load audit guard baseline' >&2; exit 1; }
  reconcile_attempted_enables "$backup_dir" || { printf '%s\n' 'restore reconciliation failed' >&2; exit 1; }
  removed_file=$backup_dir/disabled-successfully.txt
  rollback_recorded_packages "$removed_file" || { printf '%s\n' 'restore failed before all packages were restored' >&2; exit 1; }
  compact_guard || { printf '%s\n' 'final restore guard failed' >&2; exit 1; }
  printf '%s\n' 'RESTORE=PASS'
}

PROJECTIVY_URL=https://github.com/spocky/miproja1/releases/download/4.74/ProjectivyLauncher-4.74-c101-xda-release.apk
PROJECTIVY_SIZE=11488308
PROJECTIVY_APK_SHA256=754b13d8ed9cf12d1b42c99c0e79c41a61e4516ec36d0710ce3d8f6283e509fc
PROJECTIVY_PACKAGE=com.spocky.projengmenu
PROJECTIVY_VERSION_CODE=101
PROJECTIVY_VERSION_NAME=4.74
PROJECTIVY_MIN_SDK=23
PROJECTIVY_TARGET_SDK=37
PROJECTIVY_INSTALL_LOCATION=auto
PROJECTIVY_ACTIVITY=com.spocky.projengmenu.ui.home.MainActivity
PROJECTIVY_COMPONENT=$PROJECTIVY_PACKAGE/$PROJECTIVY_ACTIVITY
PROJECTIVY_CERT_SHA256=f6697bf4082ee97511e4de07863193884a015b7ab5860430321bda1042b0aadd

projectivy_fail() {
  printf 'Projectivy verification failed: %s\n' "$1" >&2
  exit 1
}

projectivy_print_installed_identity() {
  projectivy_package_dump=$1
  PROJECTIVY_INSTALLED_VERSION_CODE=$(printf '%s\n' "$projectivy_package_dump" | sed -n 's/.*versionCode=\([0-9][0-9]*\).*/\1/p' | head -n 1)
  PROJECTIVY_INSTALLED_VERSION_NAME=$(printf '%s\n' "$projectivy_package_dump" | sed -n 's/^[[:space:]]*versionName=\(.*\)$/\1/p' | head -n 1)
}

install_projectivy() {
  require_target
  PROJECTIVY_TMP=$(mktemp -d "${TMPDIR:-/tmp}/projectivy-launcher.XXXXXX") || {
    printf '%s\n' 'unable to create a temporary Projectivy download directory' >&2
    exit 1
  }
  trap 'rm -rf "$PROJECTIVY_TMP"' EXIT HUP INT TERM
  projectivy_apk=$PROJECTIVY_TMP/ProjectivyLauncher-4.74-c101-xda-release.apk

  "$CURL" --fail --location --silent --show-error --connect-timeout 15 --max-time 180 --output "$projectivy_apk" "$PROJECTIVY_URL" || projectivy_fail 'download failed'
  projectivy_bytes=$(wc -c < "$projectivy_apk" | tr -d '[:space:]')
  [ "$projectivy_bytes" = "$PROJECTIVY_SIZE" ] || projectivy_fail "byte count expected=$PROJECTIVY_SIZE actual=$projectivy_bytes"
  if [ -n "$SHA256_TOOL" ]; then
    projectivy_hash=$("$SHA256_TOOL" "$projectivy_apk" | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    projectivy_hash=$(sha256sum "$projectivy_apk" | awk '{print $1}')
  else
    projectivy_hash=$(shasum -a 256 "$projectivy_apk" | awk '{print $1}')
  fi
  [ "$projectivy_hash" = "$PROJECTIVY_APK_SHA256" ] || projectivy_fail 'APK SHA-256 does not match the pin'

  projectivy_badging=$("$AAPT" dump badging "$projectivy_apk") || projectivy_fail 'aapt badging inspection failed'
  projectivy_package_line=$(printf '%s\n' "$projectivy_badging" | sed -n '/^package: /p' | head -n 1)
  projectivy_package=$(apk_badging_value "$projectivy_package_line" name)
  projectivy_version_code=$(apk_badging_value "$projectivy_package_line" versionCode)
  projectivy_version_name=$(apk_badging_value "$projectivy_package_line" versionName)
  projectivy_min_sdk=$(printf '%s\n' "$projectivy_badging" | sed -n "s/^sdkVersion:'\\([^']*\\)'.*/\\1/p" | head -n 1)
  projectivy_target_sdk=$(printf '%s\n' "$projectivy_badging" | sed -n "s/^targetSdkVersion:'\\([^']*\\)'.*/\\1/p" | head -n 1)
  projectivy_install_location=$(printf '%s\n' "$projectivy_badging" | sed -n "s/^install-location:'\\([^']*\\)'.*/\\1/p" | head -n 1)
  projectivy_activity_line=$(printf '%s\n' "$projectivy_badging" | sed -n '/^launchable-activity: /p' | head -n 1)
  projectivy_activity=$(apk_badging_value "$projectivy_activity_line" name)
  [ "$projectivy_package" = "$PROJECTIVY_PACKAGE" ] || projectivy_fail "package expected=$PROJECTIVY_PACKAGE actual=$projectivy_package"
  [ "$projectivy_version_code" = "$PROJECTIVY_VERSION_CODE" ] || projectivy_fail "version code expected=$PROJECTIVY_VERSION_CODE actual=$projectivy_version_code"
  [ "$projectivy_version_name" = "$PROJECTIVY_VERSION_NAME" ] || projectivy_fail "version name expected=$PROJECTIVY_VERSION_NAME actual=$projectivy_version_name"
  [ "$projectivy_min_sdk" = "$PROJECTIVY_MIN_SDK" ] || projectivy_fail "minSdk expected=$PROJECTIVY_MIN_SDK actual=$projectivy_min_sdk"
  [ "$projectivy_target_sdk" = "$PROJECTIVY_TARGET_SDK" ] || projectivy_fail "targetSdk expected=$PROJECTIVY_TARGET_SDK actual=$projectivy_target_sdk"
  [ "$projectivy_install_location" = "$PROJECTIVY_INSTALL_LOCATION" ] || projectivy_fail "install location expected=$PROJECTIVY_INSTALL_LOCATION actual=$projectivy_install_location"
  case "$projectivy_activity" in
    "$PROJECTIVY_ACTIVITY"|"$PROJECTIVY_PACKAGE$PROJECTIVY_ACTIVITY") ;;
    *) projectivy_fail "activity expected=$PROJECTIVY_ACTIVITY actual=$projectivy_activity" ;;
  esac

  projectivy_signatures=$("$APKSIGNER" verify --verbose --print-certs "$projectivy_apk") || projectivy_fail 'apksigner verification failed'
  case "$projectivy_signatures" in
    *'Verified using v1 scheme (JAR signing): true'*) ;;
    *) projectivy_fail 'v1 signature verification is missing' ;;
  esac
  case "$projectivy_signatures" in
    *'Verified using v2 scheme (APK Signature Scheme v2): true'*) ;;
    *) projectivy_fail 'v2 signature verification is missing' ;;
  esac
  projectivy_cert=$(printf '%s\n' "$projectivy_signatures" | sed -n 's/^Signer #[0-9][0-9]* certificate SHA-256 digest: //p' | tr -d ' :\r' | tr '[:upper:]' '[:lower:]')
  [ "$projectivy_cert" = "$PROJECTIVY_CERT_SHA256" ] || projectivy_fail 'signer certificate SHA-256 does not match the pin'
  printf '%s\n' 'PROJECTIVY_VERIFY=PASS'
  printf '%s\n' 'PROJECTIVY_CHECK_SCOPE=integrity and signer continuity only; publisher authenticity and malware safety are not established'

  if read_shell dumpsys package "$PROJECTIVY_PACKAGE"; then
    projectivy_print_installed_identity "$ACTUAL"
    if [ -n "$PROJECTIVY_INSTALLED_VERSION_CODE" ] && [ -n "$PROJECTIVY_INSTALLED_VERSION_NAME" ]; then
      printf 'PROJECTIVY_PREVIOUS_VERSION_CODE=%s\n' "$PROJECTIVY_INSTALLED_VERSION_CODE"
      printf 'PROJECTIVY_PREVIOUS_VERSION_NAME=%s\n' "$PROJECTIVY_INSTALLED_VERSION_NAME"
    fi
  fi
  projectivy_install=$(adb_cmd install -r "$projectivy_apk") || projectivy_fail 'adb install -r failed'
  case "$projectivy_install" in
    *Success*) ;;
    *) projectivy_fail 'adb install -r did not report Success' ;;
  esac
  read_shell dumpsys package "$PROJECTIVY_PACKAGE" || projectivy_fail 'installed package readback failed'
  projectivy_print_installed_identity "$ACTUAL"
  [ "$PROJECTIVY_INSTALLED_VERSION_CODE" = "$PROJECTIVY_VERSION_CODE" ] || projectivy_fail "installed version code expected=$PROJECTIVY_VERSION_CODE actual=$PROJECTIVY_INSTALLED_VERSION_CODE"
  [ "$PROJECTIVY_INSTALLED_VERSION_NAME" = "$PROJECTIVY_VERSION_NAME" ] || projectivy_fail "installed version name expected=$PROJECTIVY_VERSION_NAME actual=$PROJECTIVY_INSTALLED_VERSION_NAME"
  printf 'PROJECTIVY_INSTALLED_VERSION_CODE=%s\n' "$PROJECTIVY_INSTALLED_VERSION_CODE"
  printf 'PROJECTIVY_INSTALLED_VERSION_NAME=%s\n' "$PROJECTIVY_INSTALLED_VERSION_NAME"
  projectivy_launch=$(adb_shell am start -n "$PROJECTIVY_COMPONENT") || projectivy_fail 'direct launcher start failed'
  case "$projectivy_launch" in
    *'Starting: Intent'*) ;;
    *) projectivy_fail 'direct launcher start did not report a launch intent' ;;
  esac
  printf '%s\n' 'PROJECTIVY_DIRECT_LAUNCH=PASS'
  printf '%s\n' 'PROJECTIVY_INSTALL=PASS'
}

case "$COMMAND" in
  audit)
    audit
    ;;
  plan)
    plan
    ;;
  apply)
    [ "$YES" = yes ] || { printf '%s\n' '--yes is required for apply' >&2; exit 64; }
    apply
    ;;
  install-projectivy)
    [ "$YES" = yes ] || { printf '%s\n' '--yes is required for install-projectivy' >&2; exit 64; }
    install_projectivy
    ;;
  restore)
    restore_backup
    ;;
  verify)
    verify
    ;;
  verify-settings)
    verify_settings
    ;;
  *)
    usage
    exit 64
    ;;
esac
