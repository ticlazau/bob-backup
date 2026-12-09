#!/usr/bin/env bash
# bob-br — backup and restore for IBM Bob On-Prem (OpenShift or Kubernetes)
# SPDX-License-Identifier: MIT
#
#   bob-br.sh backup  [-n ibm-bob] [--passphrase-file F] [--bundle-dir DIR] [--upload gs://…] …
#   bob-br.sh list    [-o ./backups]
#   bob-br.sh verify  <archive> [--passphrase-file F] [--online]
#   bob-br.sh restore <archive> --mode rollback|new-cluster [--passphrase-file F] …
#
# Global options (before the command): --dry-run  --yes  --log FILE
# Every command has --help. Uses the current KUBECONFIG context.
set -Eeuo pipefail
SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")
LIB=$(dirname "$SELF")/lib
# shellcheck source=lib/common.sh
source "$LIB/common.sh"
# shellcheck source=lib/backup.sh
source "$LIB/backup.sh"
# shellcheck source=lib/verify.sh
source "$LIB/verify.sh"
# shellcheck source=lib/restore.sh
source "$LIB/restore.sh"

usage() { sed -n '2,11p' "$SELF" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
(( BASH_VERSINFO[0] >= 4 )) || { echo "bash >= 4 needed (macOS: brew install bash)" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift;; --yes|-y) ASSUME_YES=1; shift;;
    --log) LOG_FILE=$2; shift 2;; -h|--help) usage 0;; --version) echo "bob-br $BR_VERSION"; exit 0;;
    -*) echo "unknown global option $1" >&2; usage 2;; *) break;;
  esac
done
cmd=${1:-}; [ -n "$cmd" ] || usage 2; shift
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR
case "$cmd" in
  backup) cmd_backup "$@";;
  list) cmd_list "$@";;
  verify) cmd_verify "$@";;
  restore) cmd_restore "$@";;
  *) usage 2;;
esac
