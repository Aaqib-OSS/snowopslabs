#!/bin/sh
# Takes the cluster back to no network plugin, the way the drill found it.
set -eu
. "$(dirname "$0")/_plugin.sh"

remove_plugin
