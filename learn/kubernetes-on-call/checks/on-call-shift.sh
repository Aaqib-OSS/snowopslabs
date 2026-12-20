#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Passes when the last run of the on-call-shift challenge passed.
set -eu
. "$(dirname "$0")/_lib.sh"
challenge_passed on-call-shift
