#!/usr/bin/env bash
# =============================================================================
# 04-etcd-backup.sh
# Practice etcd snapshot backup and restore with etcdctl inside kind
# =============================================================================
set -euo pipefail

CLUSTER_NAME="k8s-lab"
CTRL_NODE="${CLUSTER_NAME}-control-plane"
BACKUP_DIR="/tmp/k8s-lab-etcd-backup"
CONTAINER_BACKUP_DIR="/etcd-backup"   # mounted into kind node (see kind-config.yaml)
SNAPSHOT_FILE="etcd-snapshot-$(date +%Y%m%d-%H%M%S).db"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
header()  { echo -e "\n${BOLD}${YELLOW}━━━ $* ━━━${NC}\n"; }

# Helper – run a command inside the control-plane Docker container
ctrl() { docker exec "${CTRL_NODE}" "$@"; }

# etcdctl wrapper using the certs that kubeadm generated
etcdctl_cmd() {
  ctrl etcdctl \
    --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
    --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key \
    "$@"
}

# ------------------------------------------------------------------
check_prerequisites() {
  header "Pre-flight Checks"

  docker ps --format '{{.Names}}' | grep -q "${CTRL_NODE}" \
    || error "kind cluster '${CLUSTER_NAME}' not running. Run 01-setup-cluster.sh first."

  ctrl which etcdctl &>/dev/null \
    || error "etcdctl not found in control-plane node."

  mkdir -p "${BACKUP_DIR}"
  ctrl mkdir -p "${CONTAINER_BACKUP_DIR}" 2>/dev/null || true
  success "Prerequisites OK."
}

# ------------------------------------------------------------------
show_etcd_health() {
  header "Step 1 – Check etcd Cluster Health"
  info "Checking etcd endpoint status..."
  etcdctl_cmd endpoint status --write-out=table 2>/dev/null || true
  echo ""
  info "Checking etcd endpoint health..."
  etcdctl_cmd endpoint health 2>/dev/null || true
  echo ""
  info "Listing etcd members..."
  etcdctl_cmd member list --write-out=table 2>/dev/null || true
}

# ------------------------------------------------------------------
show_etcd_keys() {
  header "Step 2 – Explore etcd Key-Value Store"
  info "Top-level keys (first 20):"
  etcdctl_cmd get / --prefix --keys-only 2>/dev/null | head -20

  echo ""
  info "Keys for our lab namespace 'healthy':"
  etcdctl_cmd get /registry/namespaces/healthy 2>/dev/null || true

  echo ""
  info "Deployments in healthy namespace:"
  etcdctl_cmd get /registry/deployments/healthy --prefix --keys-only 2>/dev/null || true

  echo ""
  info "Number of total keys in etcd:"
  COUNT=$(etcdctl_cmd get / --prefix --keys-only 2>/dev/null | wc -l)
  echo "  Total keys: ${COUNT}"
}

# ------------------------------------------------------------------
take_snapshot() {
  header "Step 3 – Take etcd Snapshot (Backup)"
  info "Saving snapshot to node path: ${CONTAINER_BACKUP_DIR}/${SNAPSHOT_FILE}"

  etcdctl_cmd snapshot save "${CONTAINER_BACKUP_DIR}/${SNAPSHOT_FILE}" 2>/dev/null
  success "Snapshot saved inside node."

  info "Verifying snapshot integrity..."
  etcdctl_cmd snapshot status "${CONTAINER_BACKUP_DIR}/${SNAPSHOT_FILE}" \
    --write-out=table 2>/dev/null

  # The host can see it via the bind-mount
  if [[ -f "${BACKUP_DIR}/${SNAPSHOT_FILE}" ]]; then
    SIZE=$(du -sh "${BACKUP_DIR}/${SNAPSHOT_FILE}" | cut -f1)
    success "Snapshot also visible on HOST at: ${BACKUP_DIR}/${SNAPSHOT_FILE} (${SIZE})"
  else
    info "Snapshot is inside the kind node at: ${CONTAINER_BACKUP_DIR}/${SNAPSHOT_FILE}"
    info "To copy to host: docker cp ${CTRL_NODE}:${CONTAINER_BACKUP_DIR}/${SNAPSHOT_FILE} ${BACKUP_DIR}/"
  fi

  # Save path for restore exercise
  echo "${SNAPSHOT_FILE}" > "${BACKUP_DIR}/.latest_snapshot"
}

# ------------------------------------------------------------------
simulate_disaster() {
  header "Step 4 – Simulate Data Loss (DANGER – lab only!)"
  warn "This will DELETE a key from etcd to simulate accidental deletion."
  warn "We will delete the 'healthy' namespace from etcd and restore it."
  echo ""
  read -rp "Proceed with simulated disaster? [y/N]: " CONFIRM
  [[ "${CONFIRM,,}" == "y" ]] || { info "Skipping disaster simulation."; return; }

  info "Deleting /registry/namespaces/healthy from etcd..."
  etcdctl_cmd del /registry/namespaces/healthy 2>/dev/null || true
  success "Key deleted."

  info "Verifying deletion..."
  RESULT=$(etcdctl_cmd get /registry/namespaces/healthy 2>/dev/null || echo "")
  if [[ -z "$RESULT" ]]; then
    success "Confirmed: namespace key is gone from etcd."
    warn "kubectl may still show it cached – wait a few seconds and check:"
    echo "  kubectl get ns healthy"
  fi
}

# ------------------------------------------------------------------
restore_snapshot() {
  header "Step 5 – Restore etcd from Snapshot"

  LATEST=$(cat "${BACKUP_DIR}/.latest_snapshot" 2>/dev/null || echo "")
  if [[ -z "$LATEST" ]]; then
    error "No snapshot file recorded. Run take_snapshot first."
  fi

  warn "==================================================================="
  warn "RESTORE PROCESS (educational walkthrough)"
  warn "A full etcd restore in a production cluster requires:"
  warn "  1. Stopping the kube-apiserver"
  warn "  2. Restoring snapshot to a new data dir on all etcd nodes"
  warn "  3. Updating etcd manifests to point to new data dir"
  warn "  4. Restarting etcd and kube-apiserver"
  warn "==================================================================="
  echo ""
  info "In kind, the etcd pod is a static pod. Simulating restore steps..."

  ETCD_DATA_DIR_NEW="/var/lib/etcd-restore-$(date +%s)"

  cat <<EOF

  # Commands that would restore the snapshot:
  # (Run inside the control-plane node with: docker exec -it ${CTRL_NODE} sh)

  # 1. Stop static pods by moving manifests temporarily
  #    mv /etc/kubernetes/manifests/etcd.yaml /tmp/
  #    mv /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/

  # 2. Restore snapshot to new data dir
  ETCDCTL_API=3 etcdctl snapshot restore ${CONTAINER_BACKUP_DIR}/${LATEST} \\
    --name=${CLUSTER_NAME}-control-plane \\
    --initial-cluster=${CLUSTER_NAME}-control-plane=https://127.0.0.1:2380 \\
    --initial-cluster-token=etcd-cluster-1 \\
    --initial-advertise-peer-urls=https://127.0.0.1:2380 \\
    --data-dir=${ETCD_DATA_DIR_NEW} \\
    --cacert=/etc/kubernetes/pki/etcd/ca.crt \\
    --cert=/etc/kubernetes/pki/etcd/server.crt \\
    --key=/etc/kubernetes/pki/etcd/server.key

  # 3. Update etcd manifest to use new data dir, then restore manifests
  #    sed -i 's|/var/lib/etcd|${ETCD_DATA_DIR_NEW}|' /etc/kubernetes/manifests/etcd.yaml
  #    mv /tmp/etcd.yaml /etc/kubernetes/manifests/
  #    mv /tmp/kube-apiserver.yaml /etc/kubernetes/manifests/

  # 4. Wait for apiserver to come back
  #    kubectl wait --for=condition=Ready node --all --timeout=120s

EOF

  read -rp "Actually run restore inside the kind node? [y/N]: " DO_RESTORE
  if [[ "${DO_RESTORE,,}" == "y" ]]; then
    info "Running snapshot restore (dry-run into new dir – no service interruption)..."
    ctrl bash -c "
      ETCDCTL_API=3 etcdctl snapshot restore ${CONTAINER_BACKUP_DIR}/${LATEST} \
        --data-dir=${ETCD_DATA_DIR_NEW} \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt \
        --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key \
        2>&1 | tail -5
    " || true
    success "Restore completed to ${ETCD_DATA_DIR_NEW} (original data untouched)."
  fi
}

# ------------------------------------------------------------------
continuous_backup_cron_example() {
  header "Step 6 – Automated Backup Script (CronJob Pattern)"
  info "Showing how to set up a Kubernetes CronJob for periodic etcd backups:"

  cat <<'YAML'
# Save this as etcd-backup-cronjob.yaml and apply with kubectl apply -f
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: etcd-backup
  namespace: kube-system
spec:
  schedule: "0 */6 * * *"   # every 6 hours
  jobTemplate:
    spec:
      template:
        spec:
          hostNetwork: true
          tolerations:
            - operator: Exists
              effect: NoSchedule
          nodeSelector:
            node-role.kubernetes.io/control-plane: ""
          containers:
            - name: etcd-backup
              image: bitnami/etcd:latest
              command:
                - /bin/sh
                - -c
                - |
                  ETCDCTL_API=3 etcdctl \
                    --endpoints=https://127.0.0.1:2379 \
                    --cacert=/etc/kubernetes/pki/etcd/ca.crt \
                    --cert=/etc/kubernetes/pki/etcd/server.crt \
                    --key=/etc/kubernetes/pki/etcd/server.key \
                    snapshot save /backup/etcd-$(date +%Y%m%d-%H%M%S).db
              volumeMounts:
                - name: etcd-certs
                  mountPath: /etc/kubernetes/pki/etcd
                  readOnly: true
                - name: backup-vol
                  mountPath: /backup
          volumes:
            - name: etcd-certs
              hostPath:
                path: /etc/kubernetes/pki/etcd
            - name: backup-vol
              hostPath:
                path: /etcd-backup
          restartPolicy: OnFailure
YAML
}

# ------------------------------------------------------------------
main() {
  echo ""
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║         etcd Backup & Restore Practice (Step 4)          ║"
  echo "╚══════════════════════════════════════════════════════════╝"

  check_prerequisites
  show_etcd_health
  show_etcd_keys
  take_snapshot
  simulate_disaster
  restore_snapshot
  continuous_backup_cron_example

  echo ""
  success "etcd backup exercises complete."
  info "Snapshot files: ls -lh ${BACKUP_DIR}/"
  ls -lh "${BACKUP_DIR}/" 2>/dev/null || true
  echo ""
  info "Next → run: ./scripts/05-velero-backup.sh"
}

main "$@"
