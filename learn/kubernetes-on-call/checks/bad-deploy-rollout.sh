#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Passes when the last run of bad-deploy-rollout was fixed by hand.
set -eu
. "$(dirname "$0")/_lib.sh"
incident_fixed_by_hand bad-deploy-rollout
