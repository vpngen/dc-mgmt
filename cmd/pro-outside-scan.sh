#!/bin/sh
# pro-outside-scan.sh -- which PRO brigades live OUTSIDE the PRO servers, and how much room the PRO pairs have.
# Read-only; one local query on vgrealm (brigades.pro_brigades, written by turnon-pro on every proon/prooff the
# ministry relays). Run on the head node as vgadmin:  sh pro-outside-scan.sh
# The list it prints is the input of pro-batch-move.sh (-list), which also builds it itself with -auto.
# Env: PRO_INTERNAL_NETWORKS (default 10.30.8.0/24,10.30.9.0/24). Network: nothing leaves the host.
exec sh "$(dirname "$0")/pro-batch-move.sh" -scan
