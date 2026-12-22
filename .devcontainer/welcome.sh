#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# The codespace's postAttachCommand: what each visit starts with. The first
# opens the welcome page and builds the lab with labctl start, which ends on
# the brief of the first incident. Later ones say whether a newer release is
# out, where the learner is and what is next; they never inject anything.
set -eu

LAB_DIR="$(cd "$(dirname "$0")/.." && pwd)"
marker="$HOME/.snowops/welcome-pending"
if [ -f "$marker" ]; then
  # Opened from here and not by openFiles, which runs before the settings that
  # render the page are in place.
  if command -v code >/dev/null 2>&1; then
    code "$LAB_DIR/.devcontainer/WELCOME.md" || true
  fi
  printf 'Building your lab. This takes a few minutes, the first time only.\n'
  # The marker goes last: a build cut short by a closed tab goes on next visit.
  if ! labctl start; then
    printf '\nThere is no incident until the build finishes. It keeps what is already built. To go on:\n'
    printf '  labctl start\n'
    exit 1
  fi
  rm -f "$marker"
  exit 0
fi

# GitHub reopens an old codespace as it was, so its lab stays on the release
# it was created with. A -dev checkout (main) follows no release.
have="$(tr -d '[:space:]' <"$LAB_DIR/LAB_VERSION")"
case "$have" in
  *-*) ;;
  *)
    latest="$have"
    if timeout 15 git -C "$LAB_DIR" fetch -q origin stable 2>/dev/null; then
      latest="$(git -C "$LAB_DIR" show FETCH_HEAD:LAB_VERSION | tr -d '[:space:]')"
    fi
    if [ "$latest" != "$have" ]; then
      printf '\nSnowOps Labs %s is out, and this codespace has %s. To upgrade:\n' "$latest" "$have"
      printf '  git pull --no-rebase origin stable && ./install.sh\n'
    fi
    ;;
esac

# After a restart the cluster needs a moment before it answers.
printf '\nWelcome back. Your cluster is starting, which can take a minute...\n'
if ! timeout 90 sh -c 'until kubectl get nodes >/dev/null 2>&1; do sleep 3; done'; then
  printf 'The cluster is not running. Start it with: labctl start\n'
  exit 0
fi
labctl incident status || true
cat <<'NEXT'

What to do next (the full list is in .devcontainer/WELCOME.md):
  labctl path start kubernetes-on-call           nine incidents, one path
  labctl challenge start restore-broken-deploy   8 minutes, with a score
  labctl incident inject --random                a surprise
NEXT
