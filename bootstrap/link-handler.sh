#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Register labctl as the handler for snowops:// links on web pages, for the
# current user only. install.sh runs it, and running it again replaces what it
# registered.
#
#   bootstrap/link-handler.sh <darwin|linux> <absolute path to labctl>
#
# macOS: builds "SnowOps Lab Link.app" in ~/Applications. Its only job is to
# pass the link to 'labctl open-link --new-window', which opens Terminal.
# Linux: writes a desktop entry that runs 'labctl open-link' in a terminal.
# labctl checks every link and waits for Enter before it runs anything.
set -eu

APP_NAME="SnowOps Lab Link"
DESKTOP_FILE="snowops-lab-link.desktop"

say() { printf '%s\n' "$*"; }

usage() {
  say "usage: $0 <darwin|linux> <absolute path to labctl>" >&2
  exit 2
}

# lsregister is not on PATH on macOS; it lives inside CoreServices.
lsregister_path() {
  command -v lsregister 2>/dev/null ||
    echo /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
}

register_darwin() {
  labctl="$1"
  if ! command -v osacompile >/dev/null 2>&1; then
    say "Skipped snowops:// links: osacompile is missing."
    return 0
  fi
  app="$HOME/Applications/$APP_NAME.app"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT INT TERM

  # The path goes into an AppleScript string, so escape \ and " for it;
  # 'quoted form of' then makes it one shell word.
  escaped="$(printf '%s' "$labctl" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  cat >"$tmp/link.applescript" <<EOF
on open location theURL
	do shell script quoted form of "$escaped" & " open-link --new-window " & quoted form of theURL
end open location
EOF

  mkdir -p "$HOME/Applications"
  rm -rf "$app"
  # osacompile prints its own signing notes; show its output only on failure.
  if ! osacompile -o "$app" "$tmp/link.applescript" >"$tmp/osacompile.log" 2>&1; then
    cat "$tmp/osacompile.log" >&2
    exit 1
  fi
  plist="$app/Contents/Info.plist"
  plutil -replace CFBundleIdentifier -string io.github.snowops-oss.lab-link "$plist"
  plutil -replace CFBundleURLTypes -json '[{"CFBundleURLName":"SnowOps Lab Link","CFBundleURLSchemes":["snowops"]}]' "$plist"
  plutil -replace LSUIElement -bool true "$plist"
  # Editing Info.plist breaks the applet's ad-hoc signature; sign it again.
  codesign --force --sign - "$app" >/dev/null 2>&1
  "$(lsregister_path)" -f "$app"
  say "Registered snowops:// links with $app."
}

register_linux() {
  labctl="$1"
  if [ -n "${WSL_DISTRO_NAME:-}" ]; then
    say "Skipped snowops:// links: under WSL the browser runs in Windows and cannot reach labctl. Use the command shown on the lab page instead."
    return 0
  fi
  if ! command -v xdg-mime >/dev/null 2>&1; then
    say "Skipped snowops:// links: xdg-mime is missing (it comes with a Linux desktop)."
    return 0
  fi
  # A desktop entry's Exec line cannot hold these without escaping rules that
  # differ between desktops.
  case "$labctl" in
    *[\"\`\$\\%]*)
      say "Skipped snowops:// links: $labctl has a character a desktop entry cannot hold. Install labctl to a plainer path with SNOWOPS_BIN_DIR."
      return 0
      ;;
  esac

  apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
  mkdir -p "$apps"
  cat >"$apps/$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Name=$APP_NAME
Comment=Opens snowops:// links in labctl
Exec="$labctl" open-link %u
Terminal=true
NoDisplay=true
MimeType=x-scheme-handler/snowops;
EOF
  xdg-mime default "$DESKTOP_FILE" x-scheme-handler/snowops
  if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$apps" >/dev/null 2>&1 || true
  fi
  say "Registered snowops:// links with $apps/$DESKTOP_FILE."
}

[ "$#" -eq 2 ] || usage
case "$2" in
  /*) ;;
  *) usage ;;
esac
case "$1" in
  darwin) register_darwin "$2" ;;
  linux) register_linux "$2" ;;
  *) usage ;;
esac
