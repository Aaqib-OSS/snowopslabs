#!/usr/bin/env bats
# SPDX-License-Identifier: Apache-2.0
#
# How bootstrap/link-handler.sh registers labctl for snowops:// links: an
# applet in ~/Applications on macOS, a desktop entry and xdg-mime on Linux.
# Every OS tool is a recording stub, so nothing is registered on this machine.

load 'helpers/stub'

setup() {
  stub_setup
  unset WSL_DISTRO_NAME XDG_DATA_HOME
  ROOT="$(project_root)"
  export HOME="$STUB_DIR/home"
  mkdir -p "$HOME"
  LABCTL="$STUB_DIR/my bin/labctl"
  APP="$HOME/Applications/SnowOps Lab Link.app"
  DESKTOP="$HOME/.local/share/applications/snowops-lab-link.desktop"

  stub_command plutil codesign lsregister xdg-mime update-desktop-database
  # osacompile -o <app> <source>: keeps the source and makes the bundle.
  stub_script osacompile <<EOF
echo ".: replacing existing signature" >&2
cp "\$3" "$STUB_DIR/applet.applescript"
mkdir -p "\$2/Contents"
: >"\$2/Contents/Info.plist"
EOF
}

teardown() {
  stub_teardown
}

# only_stubs <tool> removes the stub for <tool> and prints a PATH of the stubs
# and the basic tools only, so a tool this machine has can still be missing.
only_stubs() {
  local sys="$STUB_DIR/sys" tool
  mkdir -p "$sys"
  for tool in sh cat sed mkdir rm mktemp; do
    ln -sf "$(command -v "$tool")" "$sys/$tool"
  done
  rm -f "$STUB_BIN/$1"
  printf '%s' "$STUB_BIN:$sys"
}

@test "macOS: builds the applet, gives it the snowops scheme and registers it" {
  run sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL"
  assert_success
  [ -f "$APP/Contents/Info.plist" ]
  grep -qF 'on open location theURL' "$STUB_DIR/applet.applescript"
  grep -qF "do shell script quoted form of \"$LABCTL\" & \" open-link --new-window \" & quoted form of theURL" "$STUB_DIR/applet.applescript"
  assert_called plutil '"CFBundleURLSchemes":\["snowops"\]'
  assert_called plutil "-replace LSUIElement -bool true $APP/Contents/Info.plist"
  assert_called codesign "--force --sign - $APP"
  assert_called lsregister "-f $APP"
  [[ "$output" == *"Registered snowops:// links with $APP."* ]] || false
  [[ "$output" != *"replacing existing signature"* ]] || false
}

@test "macOS: a quote or backslash in labctl's path stays inside the AppleScript string" {
  LABCTL="$STUB_DIR/a \"b\" \\c/labctl"
  run sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL"
  assert_success
  grep -qF 'quoted form of "'"$STUB_DIR"'/a \"b\" \\c/labctl" & ' "$STUB_DIR/applet.applescript"
}

@test "macOS: running it again replaces the applet" {
  sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL" >/dev/null
  touch "$APP/Contents/stale"
  run sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL"
  assert_success
  [ ! -e "$APP/Contents/stale" ]
  assert_call_count lsregister 2
}

@test "macOS: a failing osacompile fails the script and registers nothing" {
  stub_script osacompile <<'EOF'
echo "syntax error" >&2
exit 1
EOF
  run sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL"
  [ "$status" -ne 0 ]
  [[ "$output" == *"syntax error"* ]] || false
  refute_called lsregister
}

@test "macOS: without osacompile it skips and says so" {
  run env PATH="$(only_stubs osacompile)" sh "$ROOT/bootstrap/link-handler.sh" darwin "$LABCTL"
  assert_success
  [[ "$output" == *"Skipped snowops:// links: osacompile is missing."* ]] || false
  [ ! -e "$APP" ]
}

@test "Linux: writes a desktop entry that runs labctl open-link in a terminal" {
  run sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL"
  assert_success
  grep -qxF "Exec=\"$LABCTL\" open-link %u" "$DESKTOP"
  grep -qxF 'Terminal=true' "$DESKTOP"
  grep -qxF 'MimeType=x-scheme-handler/snowops;' "$DESKTOP"
  assert_called xdg-mime "default snowops-lab-link.desktop x-scheme-handler/snowops"
  assert_called update-desktop-database "$HOME/.local/share/applications"
}

@test "Linux: honours XDG_DATA_HOME, and a second run gives the same entry" {
  export XDG_DATA_HOME="$STUB_DIR/data"
  sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL" >/dev/null
  first="$(cat "$XDG_DATA_HOME/applications/snowops-lab-link.desktop")"
  run sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL"
  assert_success
  [ "$(cat "$XDG_DATA_HOME/applications/snowops-lab-link.desktop")" = "$first" ]
  [ ! -e "$DESKTOP" ]
}

@test "Linux: a failing xdg-mime fails the script" {
  stub_exit xdg-mime 1
  run sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL"
  [ "$status" -ne 0 ]
}

@test "Linux: under WSL it skips, since the browser runs in Windows" {
  export WSL_DISTRO_NAME=Ubuntu
  run sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL"
  assert_success
  [[ "$output" == *"under WSL"* ]] || false
  refute_called xdg-mime
  [ ! -e "$DESKTOP" ]
}

@test "Linux: without xdg-mime (no desktop) it skips and says so" {
  run env PATH="$(only_stubs xdg-mime)" sh "$ROOT/bootstrap/link-handler.sh" linux "$LABCTL"
  assert_success
  [[ "$output" == *"xdg-mime is missing"* ]] || false
  [ ! -e "$DESKTOP" ]
}

@test "Linux: a path a desktop entry cannot hold is skipped, not half-written" {
  for bad in '$HOME' 'a"b' 'a`b' 'a\b' '50%'; do
    run sh "$ROOT/bootstrap/link-handler.sh" linux "$STUB_DIR/$bad/labctl"
    assert_success
    [[ "$output" == *"has a character a desktop entry cannot hold"* ]] || false
  done
  refute_called xdg-mime
  [ ! -e "$DESKTOP" ]
}

@test "wrong arguments are refused with the usage" {
  for args in "" "darwin" "windows $LABCTL" "linux relative/labctl"; do
    # shellcheck disable=SC2086 # the cases are split into words on purpose
    run sh "$ROOT/bootstrap/link-handler.sh" $args
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage:"* ]] || false
  done
  refute_called xdg-mime
  refute_called osacompile
}
