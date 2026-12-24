#!/bin/sh
# web calls api and api calls db. No step is skipped or walked backwards.
set -eu
. "$(dirname "$0")/../scripts/_rules.sh"

both="A call needs a rule at each end: Egress for the caller, Ingress for the one it calls."
allowed "$SHOP" web api:8080 "$both"
allowed "$SHOP" api db:5432 "$both"
refused "$SHOP" web db:5432 "Only api may call db: select app: api in the ingress rule of db."
refused "$SHOP" db api:8080 "db answers calls and makes none, so it needs no Egress rule."
refused "$SHOP" api web:8080 "api calls db and the bank, not web. Select the pods in its egress rule."
echo "OK: web calls api, api calls db, and nothing goes another way"
