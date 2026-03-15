#!/usr/bin/env bash
# =============================================================================
# 99-teardown.sh – destroy the lab cluster and clean up
# =============================================================================
set -euo pipefail

CLUSTER_NAME="k8s-lab"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }

warn "This will DELETE the kind cluster '${CLUSTER_NAME}' and all its data."
read -rp "Are you sure? [y/N]: " CONFIRM
[[ "${CONFIRM,,}" == "y" ]] || { info "Aborted."; exit 0; }

info "Deleting cluster..."
kind delete cluster --name "${CLUSTER_NAME}" 2>/dev/null && success "Cluster deleted." || true

info "Cleaning up local backup files..."
rm -rf /tmp/k8s-lab-etcd-backup /tmp/velero-credentials /tmp/.velero_latest_backup
success "Cleaned up."

info "Removing velero CLI..."
rm -f /usr/local/bin/velero
success "Done."
