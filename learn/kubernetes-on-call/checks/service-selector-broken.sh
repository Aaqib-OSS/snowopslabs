#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Passes when the last run of service-selector-broken was fixed by hand.
set -eu
. "$(dirname "$0")/_lib.sh"
incident_fixed_by_hand service-selector-broken
