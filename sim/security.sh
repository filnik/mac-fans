#!/bin/bash
# Signing and installation checks. All writes stay in a private directory, including the simulated trust file.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$root"
checks=0
failures=0
check() {
  checks=$((checks + 1))
  if ! "$@"; then echo "FAIL $1"; failures=$((failures + 1)); fi
}
function_from() { sed -n "/^$1() {/,/^}/p" "$2"; }

policy() {
  cc -w -O1 -I. "-DSETTINGS_DIR=\"$work\"" "${@:2}" -framework IOKit -o "$work/policy" sim/peer.c &&
    [[ $("$work/policy" --policy) == "$1" ]]
}
source_policy() { policy source; }
bundle_policy() { policy release -DFANCURVE_BUNDLED; }
constraint() {
  python3 - <<'PY'
import plistlib
with open('app/LaunchDaemons/dev.neednerd.fancurve.plist', 'rb') as f:
    assert plistlib.load(f).get('SpawnConstraint') == {
        'team-identifier':'V82MZ523W9', 'signing-identifier':'dev.neednerd.fancurve', 'validation-category':6}
with open('dev.neednerd.fancurve.plist', 'rb') as f:
    assert 'SpawnConstraint' not in plistlib.load(f)
PY
}
fixed_team() {
  local TEAM_ID=untrusted
  eval "$(sed -n '/^TEAM_ID=/p' app/scripts/release.sh)"
  [[ $TEAM_ID == V82MZ523W9 ]]
}
release_flags() {
  local call
  call=$(sed -n '/^cc -O2/,/fancurve\.c"/p' app/scripts/release.sh | head -3)
  [[ $call == *'-DFANCURVE_VERSION="\"$VERSION\""'* && $call == *'-DFANCURVE_BUILD="$BUILD"'* && $call == *'-DFANCURVE_BUNDLED'* ]]
}
previous_image_survives_bundle_preparation() (
  OUT="$work/release"
  APP="$OUT/Fan Monitor.app"
  mkdir -p "$APP"
  printf '%s' 'previous verified image' > "$OUT/previous.dmg"
  eval "$(sed -n '/^# --- The bundle/,/^make_bundle /p' app/scripts/release.sh | sed '$d')"
  [[ -f "$OUT/previous.dmg" ]] && [[ $(cat "$OUT/previous.dmg") == 'previous verified image' ]]
)
local_runtime() { grep -E '^codesign .*--options runtime .*"\$APP"' app/scripts/run.sh >/dev/null; }
install_options() (
  eval "$(function_from parse_options install.sh)"
  parse_options --trust-app "/Applications/Example Build.app" --ignore-app &&
    [[ $trust_app == "/Applications/Example Build.app" && $ignore_app == 1 ]] &&
    ! parse_options --trust-app && ! parse_options --unknown
)
trust_file() (
  eval "$(function_from write_trust install.sh)"
  # Test the real file operations with user ownership in this unprivileged directory.
  install() { [[ $1 == -S && $2 == -o && $3 == root && $4 == -g && $5 == wheel ]] && /usr/bin/install -S "${@:6}"; }
  mkdir -p "$work/settings"
  printf '%s\n' 'cdhash H"0123456789abcdef0123456789abcdef01234567"' > "$work/prepared"
  write_trust "$work/settings" "$work/prepared" &&
    cmp -s "$work/settings/client-requirement" "$work/prepared" &&
    [[ $(stat -f %Lp "$work/settings/client-requirement") == 644 ]] &&
    write_trust "$work/settings" "" && [[ ! -e "$work/settings/client-requirement" ]]
)
prepare_pin() (
  eval "$(function_from designated_requirement install.sh)"
  eval "$(function_from prepare_requirement install.sh)"
  printf 'int main(void) { return 0; }\n' | cc -x c - -o "$work/pin-test" &&
    codesign -fs - --options runtime "$work/pin-test" 2>/dev/null &&
    prepare_requirement "$work/pin-test" "$work/pin" &&
    grep -Eq '^cdhash H"[a-f0-9]{40}"$' "$work/pin" &&
    ! prepare_requirement "$work/missing" "$work/bad"
)
expired_check() { "$work/policy" --expired-check; }
# install.sh refuses a program folder that somebody other than root could change. The folders made here belong to
# this user: refused as they are, and with a stat that answers "root" for the rules that come after the owner.
install_path_rules() (
  eval "$(function_from root_only_dir install.sh)"
  local at="$work/path"
  mkdir -p "$at/plain" "$at/group" "$at/world" "$at/acl" "$at/deny" && : > "$at/file" && ln -s plain "$at/link" || return 1
  chmod 755 "$at/plain" "$at/acl" "$at/deny" && chmod 775 "$at/group" && chmod 757 "$at/world" || return 1
  chmod +a "everyone allow add_file" "$at/acl" && chmod +a "everyone deny delete" "$at/deny" || return 1
  rules() {
    [[ $(root_only_dir "$at/plain") == *"is not owned by root" ]] || return 1
    stat() { /usr/bin/stat "$@" | sed "s/^$(id -u) /0 /"; }
    root_only_dir "$at/plain" >/dev/null && root_only_dir "$at/deny" >/dev/null || return 1
    [[ $(root_only_dir "$at/group") == *"is writable by its group or by everyone" ]] &&
      [[ $(root_only_dir "$at/world") == *"is writable by its group or by everyone" ]] &&
      [[ $(root_only_dir "$at/acl") == *"has an access control list that lets somebody else change it" ]] &&
      [[ $(root_only_dir "$at/link") == *"is a symbolic link" ]] &&
      [[ $(root_only_dir "$at/file") == *"is not a folder" ]] &&
      ! root_only_dir "$at/group" >/dev/null && ! root_only_dir "$at/acl" >/dev/null && ! root_only_dir "$at/link" >/dev/null
  }
  local rc=0; rules || rc=1
  chmod -N "$at/acl" "$at/deny"  # or the folder made here could not be deleted
  return $rc
)
# Every folder from / down is looked at, in order; the first bad one stops it; what is not there yet is root's to create.
install_path_walk() (
  eval "$(function_from root_only_path install.sh)"
  local seen bad base
  root_only_dir() { seen="$seen $1"; [[ $1 != "$bad" ]]; }
  mkdir -p "$work/walk/a/b" && base=$(cd "$work/walk" && pwd -P) || return 1
  seen= bad=; root_only_path "$base/a/b" && [[ $seen == " / /"* && $seen == *" $base $base/a $base/a/b" ]] || return 1
  seen= bad=; root_only_path "$base/a/new/deeper" && [[ $seen == *" $base/a" ]] || return 1
  seen= bad="$base/a"; ! root_only_path "$base/a/b" && [[ $seen == *" $base/a" ]] || return 1
  ! root_only_path "walk/a" >/dev/null && ! root_only_path "$base/a/../a" >/dev/null
)
install_path_refuses_user_folder() (
  eval "$(function_from root_only_dir install.sh)"; eval "$(function_from root_only_path install.sh)"
  local why
  mkdir -p "$work/mine/libexec" || return 1
  why=$(root_only_path "$(cd "$work/mine/libexec" && pwd -P)") && return 1
  [[ $why == *"is not owned by root" || $why == *"is writable by its group or by everyone" ]]
)
install_path_accepts_real_target() (
  eval "$(function_from root_only_dir install.sh)"; eval "$(function_from root_only_path install.sh)"
  root_only_path /usr/local/libexec
)
install_path_checked_before_stop() {
  local check stop
  check=$(grep -n '^if ! why=\$(root_only_path /usr/local/libexec)' install.sh | cut -d: -f1)
  stop=$(grep -n '^launchctl bootout' install.sh | cut -d: -f1)
  [[ -n $check && -n $stop && $check -lt $stop ]]
}
signed_artifacts() (
  eval "$(function_from verify_runtime app/scripts/release.sh)"
  printf 'int main(void) { return 0; }\n' | cc -x c - -o "$work/program" || return 1
  codesign -fs - --options runtime "$work/program" 2>/dev/null && verify_runtime "$work/program" || return 1
  codesign -fs - "$work/program" 2>/dev/null && ! verify_runtime "$work/program" || return 1
  for key in com.apple.security.get-task-allow com.apple.security.cs.disable-library-validation com.apple.security.cs.allow-dyld-environment-variables; do
    printf '<plist version="1.0"><dict><key>%s</key><true/></dict></plist>' "$key" > "$work/test.plist"
    codesign -fs - --options runtime --entitlements "$work/test.plist" "$work/program" 2>/dev/null &&
      ! verify_runtime "$work/program" || return 1
  done
)
for test in source_policy bundle_policy constraint fixed_team release_flags previous_image_survives_bundle_preparation local_runtime install_options trust_file prepare_pin signed_artifacts expired_check \
            install_path_rules install_path_walk install_path_refuses_user_folder install_path_accepts_real_target install_path_checked_before_stop; do check "$test"; done
echo "signing and installation: $checks checks, $failures failed"
[[ $failures == 0 ]]
