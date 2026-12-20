#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Passes when the last run of crashloop-bad-config was fixed by hand.
set -eu
. "$(dirname "$0")/_lib.sh"
incident_fixed_by_hand crashloop-bad-config
