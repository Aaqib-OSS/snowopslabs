#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Passes when the last run of missing-secret-key was fixed by hand.
set -eu
. "$(dirname "$0")/_lib.sh"
incident_fixed_by_hand missing-secret-key
