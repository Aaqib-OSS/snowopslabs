#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Install labctl and the lab. Two ways to run it:
#
#   curl -fsSL https://labs.snowops.net/install.sh | sh
#
# Outside a clone it installs the latest labctl release, then downloads the
# lab (the stable branch, the latest release) to ~/snowopslabs with
# `labctl get`, which records it. Run again, it upgrades labctl and moves a
# lab already in ~/snowopslabs to that release with `labctl get --upgrade`.
#
#   git clone --branch stable https://github.com/snowops-oss/snowopslabs.git
#   cd snowopslabs && ./install.sh
#
# Inside a clone it installs the labctl that matches the clone's LAB_VERSION
# and records the clone. After upgrading the clone (git merge origin/stable),
# run it again to bring labctl in step.
#
# Both register labctl for snowops:// links (bootstrap/link-handler.sh).
# Runs on macOS, Linux and Windows under WSL2, and needs no sudo.
#
# Environment:
#   SNOWOPS_VERSION      labctl version to install instead of LAB_VERSION, or
#                        instead of the latest release outside a clone
#   SNOWOPS_BIN_DIR      where labctl goes (default ~/.local/bin)
#   SNOWOPS_HOME         labctl's state directory (default ~/.snowops)
#   SNOWOPS_RELEASE_URL  releases base URL (default: the GitHub releases page)
#   SNOWOPS_NO_LINK=1    do not register labctl for snowops:// links

set -eu

REPO="snowops-oss/snowopslabs"
BIN_DIR="${SNOWOPS_BIN_DIR:-$HOME/.local/bin}"
STATE_HOME="${SNOWOPS_HOME:-$HOME/.snowops}"
RELEASE_URL="${SNOWOPS_RELEASE_URL:-https://github.com/$REPO/releases}"
REPO_URL="https://github.com/$REPO.git"

say() { printf '%s\n' "$*"; }
fail() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

detect_os() {
  case "$(uname -s)" in
    Darwin) echo darwin ;;
    Linux) echo linux ;;
    MINGW* | MSYS* | CYGWIN*) fail "run this inside WSL2 (Ubuntu), not in Windows directly" ;;
    *) fail "unsupported operating system: $(uname -s)" ;;
  esac
}

detect_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo amd64 ;;
    arm64 | aarch64) echo arm64 ;;
    *) fail "unsupported CPU architecture: $(uname -m)" ;;
  esac
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  else
    shasum -a 256 "$1" | cut -d ' ' -f 1
  fi
}

# lab_version is the release this clone belongs to, or the SNOWOPS_VERSION
# override. Development content (main) has no labctl release to download.
lab_version() {
  if [ -n "${SNOWOPS_VERSION:-}" ]; then
    echo "${SNOWOPS_VERSION#v}"
    return
  fi
  [ -f "$LAB_DIR/LAB_VERSION" ] || fail "$LAB_DIR has no LAB_VERSION; clone a release with: git clone --branch stable https://github.com/$REPO.git"
  version="$(tr -d '[:space:]' <"$LAB_DIR/LAB_VERSION")"
  case "$version" in
    *-*) fail "this checkout is development content (LAB_VERSION=$version). Switch to a release with 'git switch stable', or build labctl from source (see CONTRIBUTING.md)." ;;
  esac
  echo "$version"
}

# Tell the user how to put $BIN_DIR on their PATH with one command they can
# paste. The login shell decides which startup file the PATH line belongs in:
# zsh reads ~/.zshrc, bash on macOS reads ~/.bash_profile, bash on Linux reads
# ~/.bashrc. The printed command creates that file when it is missing, so a
# fresh Mac with no ~/.zshrc does not need one hand-written first.
path_hint() {
  rc_file=""
  case "${SHELL:-}" in
    */zsh) rc_file="$HOME/.zshrc" ;;
    */bash)
      if [ "$os" = darwin ]; then
        rc_file="$HOME/.bash_profile"
      else
        rc_file="$HOME/.bashrc"
      fi
      ;;
  esac

  # Keep $HOME in the printed line when labctl goes to the default place, so
  # the line stays right if the home directory ever moves. A custom
  # SNOWOPS_BIN_DIR is printed as the absolute path it is.
  if [ "$BIN_DIR" = "$HOME/.local/bin" ]; then
    # shellcheck disable=SC2016 # the printed line keeps $HOME unexpanded
    path_literal='$HOME/.local/bin'
  else
    path_literal="$BIN_DIR"
  fi

  say ""
  if [ -z "$rc_file" ]; then
    say "$BIN_DIR is not on your PATH. Add this line to your shell's startup file, then open a new terminal:"
    say "  export PATH=\"$BIN_DIR:\$PATH\""
    return
  fi

  say "$BIN_DIR is not on your PATH. Run this to add it (it creates $rc_file if it is missing):"
  say "  echo 'export PATH=\"$path_literal:\$PATH\"' >> \"$rc_file\" && source \"$rc_file\""
}

# register_link makes a snowops:// link on a web page open labctl. A failure
# leaves the lab working without links.
register_link() {
  if [ "${SNOWOPS_NO_LINK:-}" = 1 ]; then
    return 0
  fi
  say ""
  sh "$LAB_DIR/bootstrap/link-handler.sh" "$1" "$(cd "$BIN_DIR" && pwd)/labctl" ||
    say "Could not register snowops:// links; the lab works without them. Run ./install.sh again to retry."
}

# install_labctl downloads labctl <version>, checks it against the release's
# checksums and puts it in $BIN_DIR.
install_labctl() {
  version="$1"
  archive="labctl_${version}_${os}_${arch}.tar.gz"
  base="$RELEASE_URL/download/v$version"

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT INT TERM

  say "Downloading labctl $version for $os/$arch..."
  curl -fsSL "$base/$archive" -o "$tmp/$archive" || fail "could not download $base/$archive"
  curl -fsSL "$base/checksums.txt" -o "$tmp/checksums.txt" || fail "could not download the checksums"

  expected="$(awk -v f="$archive" '$2 == f { print $1 }' "$tmp/checksums.txt")"
  [ -n "$expected" ] || fail "$archive is not listed in checksums.txt"
  [ "$(sha256 "$tmp/$archive")" = "$expected" ] || fail "checksum mismatch for $archive; the download is corrupt"

  mkdir -p "$tmp/x"
  tar -xzf "$tmp/$archive" -C "$tmp/x"
  [ -f "$tmp/x/labctl" ] || fail "$archive has no labctl binary"

  mkdir -p "$BIN_DIR"
  # mv replaces the file rather than rewriting it in place, which macOS would
  # treat as a tampered signed binary and kill on its next run.
  mv "$tmp/x/labctl" "$BIN_DIR/labctl"
  chmod 755 "$BIN_DIR/labctl"
}

# copy_env gives a lab its .env from config/.env.example, keeping one the
# user already has.
copy_env() {
  if [ ! -f "$1/.env" ] && [ -f "$1/config/.env.example" ]; then
    cp "$1/config/.env.example" "$1/.env"
  fi
}

# show_path_hint prints the PATH hint when $BIN_DIR is not on PATH.
show_path_hint() {
  case ":$PATH:" in
    *":$BIN_DIR:"*) ;;
    *)
      path_hint
      ;;
  esac
}

# from_clone installs the labctl that matches the clone at $LAB_DIR and
# records the clone.
from_clone() {
  version="$(lab_version)"
  install_labctl "$version"

  mkdir -p "$STATE_HOME"
  printf '%s\n' "$LAB_DIR" >"$STATE_HOME/lab-dir"
  copy_env "$LAB_DIR"

  say ""
  say "Installed labctl $version to $BIN_DIR/labctl."
  say "Your lab is $LAB_DIR; labctl uses it from any directory."
  show_path_hint
  register_link "$os"
  next_step
}

# next_step prints the one command to run next.
next_step() {
  say ""
  say "Next:"
  say "  labctl start    # builds the lab and gives you a broken app to fix (about 5-10 minutes)"
}

# git_fix is the command that installs git on this machine.
git_fix() {
  if [ "$os" = darwin ]; then
    echo "xcode-select --install (or, with Homebrew: brew install git)"
  else
    echo "sudo apt install git (Ubuntu and WSL; on other distros use their package manager)"
  fi
}

# check_docker says what happens when Docker is missing. The lab needs it, but
# labctl start can install it.
check_docker() {
  command -v docker >/dev/null 2>&1 && return 0
  if [ "$os" = darwin ]; then
    say "Docker is not installed. That is fine: labctl start installs colima, a small Docker VM, with Homebrew."
  elif grep -qi microsoft /proc/version 2>/dev/null; then
    say "Docker is not installed in this WSL distro. Turn on Docker Desktop's WSL integration for it, or let labctl start install Docker Engine (it asks for your sudo password once)."
  else
    say "Docker is not installed. labctl start can install Docker Engine for you (it asks for your sudo password once)."
  fi
  say ""
}

# latest_version is SNOWOPS_VERSION, or the latest release: the tag at the
# end of the address the releases/latest page redirects to.
latest_version() {
  if [ -n "${SNOWOPS_VERSION:-}" ]; then
    echo "${SNOWOPS_VERSION#v}"
    return
  fi
  url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$RELEASE_URL/latest")" ||
    fail "could not reach $RELEASE_URL/latest to find the latest release. Check your connection, or set SNOWOPS_VERSION=X.Y.Z"
  tag="${url%/}"
  tag="${tag##*/}"
  case "$tag" in
    v[0-9]*) echo "${tag#v}" ;;
    *) fail "could not read the latest release from $url. Set SNOWOPS_VERSION=X.Y.Z and run this again" ;;
  esac
}

# clone_lab clones the stable branch to ~/snowopslabs and records it, for a
# labctl too old to have `labctl get`.
clone_lab() {
  dir="$HOME/snowopslabs"
  if [ -d "$dir/scenarios" ] && [ -d "$dir/runtimes" ]; then
    say "$dir already holds a lab, so nothing is downloaded."
  else
    say "Downloading the lab (the latest release) to $dir..."
    git clone --branch stable "$REPO_URL" "$dir" </dev/null ||
      fail "could not download the lab from $REPO_URL to $dir. Check your connection, then run this again"
  fi
  mkdir -p "$STATE_HOME"
  printf '%s\n' "$dir" >"$STATE_HOME/lab-dir"
  copy_env "$dir"
  say "Your lab is $dir; labctl uses it from any directory."
}

# upgrade_lab moves a lab that was already in ~/snowopslabs to the labctl
# release just installed, so running the one-liner again upgrades both. A lab
# git cannot move keeps working, and labctl warns until it is upgraded.
upgrade_lab() {
  [ -n "$lab_existed" ] || return 0
  "$BIN_DIR/labctl" get --help 2>/dev/null </dev/null | grep -q -- '--upgrade' || return 0
  say ""
  "$BIN_DIR/labctl" get --upgrade --dir "$lab" </dev/null ||
    say "Your lab stays on its release, for the reason above. When that is sorted, run: labctl get --upgrade"
}

# standalone installs the latest labctl and downloads the lab with it.
standalone() {
  command -v git >/dev/null 2>&1 ||
    fail "git is needed to download the lab. Install it with: $(git_fix), then run this again"
  check_docker

  lab="$HOME/snowopslabs"
  lab_existed=""
  if [ -d "$lab/scenarios" ] && [ -d "$lab/runtimes" ]; then
    lab_existed=1
  fi

  version="$(latest_version)"
  install_labctl "$version"
  say ""
  say "Installed labctl $version to $BIN_DIR/labctl."

  # stdin is the piped script itself, so nothing below may read it.
  if "$BIN_DIR/labctl" get --help >/dev/null 2>&1 </dev/null; then
    "$BIN_DIR/labctl" get </dev/null || fail "could not download the lab. Run labctl get to try again"
  else
    clone_lab
  fi
  LAB_DIR="$(cat "$STATE_HOME/lab-dir")"
  upgrade_lab

  show_path_hint
  register_link "$os"
  next_step
}

main() {
  command -v curl >/dev/null 2>&1 || fail "curl is required"
  command -v tar >/dev/null 2>&1 || fail "tar is required"

  os="$(detect_os)"
  arch="$(detect_arch)"

  # Piped into sh, $0 is the shell, so the clone looked for is the working
  # directory.
  LAB_DIR="$(cd "$(dirname "$0")" && pwd)"
  if [ -d "$LAB_DIR/scenarios" ] && [ -d "$LAB_DIR/runtimes" ]; then
    from_clone
  else
    standalone
  fi
}

main "$@"
