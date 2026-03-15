#!/usr/bin/env bash
# =============================================================================
# 05-velero-backup.sh
# Install Velero with MinIO (local S3) and practice backup/restore
# =============================================================================
set -euo pipefail

CLUSTER_NAME="k8s-lab"
VELERO_VERSION="v1.13.1"
MINIO_NS="velero"
BACKUP_BUCKET="k8s-lab-backups"
BACKUP_NAME="lab-backup-$(date +%Y%m%d-%H%M%S)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
header()  { echo -e "\n${BOLD}${YELLOW}━━━ $* ━━━${NC}\n"; }

# ------------------------------------------------------------------
check_prerequisites() {
  header "Pre-flight Checks"
  docker ps --format '{{.Names}}' | grep -q "${CLUSTER_NAME}-control-plane" \
    || error "kind cluster not running. Run 01-setup-cluster.sh first."

  # Install velero CLI if missing
  if ! command -v velero &>/dev/null; then
    warn "velero CLI not found – installing ${VELERO_VERSION}..."
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m); [[ "$ARCH" == "x86_64" ]] && ARCH="amd64" || ARCH="arm64"
    TARBALL="velero-${VELERO_VERSION}-${OS}-${ARCH}.tar.gz"
    curl -sLO "https://github.com/vmware-tanzu/velero/releases/download/${VELERO_VERSION}/${TARBALL}"
    tar -xzf "${TARBALL}"
    mv "velero-${VELERO_VERSION}-${OS}-${ARCH}/velero" /usr/local/bin/velero
    rm -rf "${TARBALL}" "velero-${VELERO_VERSION}-${OS}-${ARCH}"
    success "velero CLI installed."
  fi
  success "Prerequisites OK."
}

# ------------------------------------------------------------------
deploy_minio() {
  header "Step 1 – Deploy MinIO (local S3-compatible storage)"

  if kubectl get deployment minio -n "${MINIO_NS}" &>/dev/null; then
    success "MinIO already deployed."
    return
  fi

  kubectl apply -f - <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: minio
  namespace: ${MINIO_NS}
  labels:
    app: minio
spec:
  replicas: 1
  selector:
    matchLabels:
      app: minio
  template:
    metadata:
      labels:
        app: minio
    spec:
      containers:
        - name: minio
          image: minio/minio:latest
          args: ["server", "/data", "--console-address", ":9001"]
          env:
            - name: MINIO_ROOT_USER
              value: "minio"
            - name: MINIO_ROOT_PASSWORD
              value: "minio123"
          ports:
            - containerPort: 9000
            - containerPort: 9001
          volumeMounts:
            - name: data
              mountPath: /data
          readinessProbe:
            httpGet:
              path: /minio/health/ready
              port: 9000
            initialDelaySeconds: 10
            periodSeconds: 5
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: minio
  namespace: ${MINIO_NS}
spec:
  selector:
    app: minio
  ports:
    - name: api
      port: 9000
      targetPort: 9000
    - name: console
      port: 9001
      targetPort: 9001
      nodePort: 30443
  type: NodePort
EOF

  info "Waiting for MinIO to be ready..."
  kubectl rollout status deployment/minio -n "${MINIO_NS}" --timeout=120s
  success "MinIO running."

  # Create the bucket using minio client inside the pod
  info "Creating backup bucket '${BACKUP_BUCKET}'..."
  MINIO_POD=$(kubectl get pod -n "${MINIO_NS}" -l app=minio -o jsonpath='{.items[0].metadata.name}')
  kubectl exec -n "${MINIO_NS}" "${MINIO_POD}" -- \
    sh -c "mc alias set local http://localhost:9000 minio minio123 && \
           mc mb local/${BACKUP_BUCKET} --ignore-existing" 2>/dev/null || true
  success "Bucket ready."
}

# ------------------------------------------------------------------
write_credentials() {
  header "Step 2 – Write Velero Credentials File"
  cat > /tmp/velero-credentials <<'EOF'
[default]
aws_access_key_id=minio
aws_secret_access_key=minio123
EOF
  success "Credentials written to /tmp/velero-credentials"
}

# ------------------------------------------------------------------
install_velero() {
  header "Step 3 – Install Velero in the Cluster"

  if kubectl get deployment velero -n "${MINIO_NS}" &>/dev/null; then
    success "Velero already installed."
    return
  fi

  # Get MinIO ClusterIP
  MINIO_IP=$(kubectl get svc minio -n "${MINIO_NS}" \
    -o jsonpath='{.spec.clusterIP}')

  info "Installing Velero pointing to MinIO at http://${MINIO_IP}:9000 ..."

  velero install \
    --provider aws \
    --plugins velero/velero-plugin-for-aws:v1.9.0 \
    --bucket "${BACKUP_BUCKET}" \
    --secret-file /tmp/velero-credentials \
    --use-volume-snapshots=false \
    --backup-location-config \
      region=minio,s3ForcePathStyle=true,s3Url=http://${MINIO_IP}:9000 \
    --namespace "${MINIO_NS}" \
    --wait

  success "Velero installed."
}

# ------------------------------------------------------------------
verify_velero() {
  header "Step 4 – Verify Backup Location"
  info "Checking BackupStorageLocation status..."
  velero backup-location get -n "${MINIO_NS}" 2>/dev/null || true
  echo ""
  kubectl get pods -n "${MINIO_NS}"
}

# ------------------------------------------------------------------
create_backup() {
  header "Step 5 – Create a Namespace Backup"
  info "Backing up the 'healthy' namespace → backup name: ${BACKUP_NAME}"

  velero backup create "${BACKUP_NAME}" \
    --include-namespaces healthy \
    --namespace "${MINIO_NS}" \
    --wait

  echo ""
  velero backup describe "${BACKUP_NAME}" --namespace "${MINIO_NS}" 2>/dev/null || true
  echo ""
  velero backup logs "${BACKUP_NAME}" --namespace "${MINIO_NS}" 2>/dev/null | tail -20 || true
  echo ""
  success "Backup '${BACKUP_NAME}' complete."

  # Save name for restore
  echo "${BACKUP_NAME}" > /tmp/.velero_latest_backup
}

# ------------------------------------------------------------------
list_backups() {
  header "Step 6 – List All Backups"
  velero backup get --namespace "${MINIO_NS}" 2>/dev/null || true
}

# ------------------------------------------------------------------
simulate_disaster_and_restore() {
  header "Step 7 – Simulate Disaster and Restore"

  LATEST=$(cat /tmp/.velero_latest_backup 2>/dev/null || echo "")
  if [[ -z "$LATEST" ]]; then
    error "No backup recorded. Run create_backup first."
  fi

  warn "Deleting the entire 'healthy' namespace to simulate disaster..."
  read -rp "Proceed? [y/N]: " CONFIRM
  [[ "${CONFIRM,,}" == "y" ]] || { info "Skipping restore exercise."; return; }

  kubectl delete namespace healthy --wait=true
  info "Namespace deleted. Verifying..."
  kubectl get ns healthy 2>/dev/null || info "'healthy' namespace is gone ✓"

  echo ""
  info "Restoring from backup '${LATEST}'..."
  RESTORE_NAME="restore-$(date +%Y%m%d-%H%M%S)"
  velero restore create "${RESTORE_NAME}" \
    --from-backup "${LATEST}" \
    --namespace "${MINIO_NS}" \
    --wait

  echo ""
  velero restore describe "${RESTORE_NAME}" --namespace "${MINIO_NS}" 2>/dev/null || true

  info "Waiting for pods to come back..."
  sleep 10
  kubectl get pods -n healthy || true
  success "Restore complete. Check 'kubectl get all -n healthy'."
}

# ------------------------------------------------------------------
scheduled_backup_example() {
  header "Step 8 – Create a Scheduled Backup (every 6 hours)"
  info "Creating a schedule for the 'healthy' namespace..."

  velero schedule create healthy-every-6h \
    --schedule="0 */6 * * *" \
    --include-namespaces healthy \
    --namespace "${MINIO_NS}" 2>/dev/null || warn "Schedule may already exist."

  velero schedule get --namespace "${MINIO_NS}" 2>/dev/null || true
  success "Schedule created."
}

# ------------------------------------------------------------------
show_minio_console_info() {
  header "MinIO Console Access"
  NODE_IP=$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[0].address}' 2>/dev/null || echo "127.0.0.1")
  cat <<EOF
  MinIO Console: http://localhost:30443
  Username: minio
  Password: minio123
  Bucket  : ${BACKUP_BUCKET}

  (Port 30443 is mapped to NodePort 30443 via kind extraPortMappings)
EOF
}

# ------------------------------------------------------------------
main() {
  echo ""
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║       Velero Backup & Restore Practice (Step 5)          ║"
  echo "╚══════════════════════════════════════════════════════════╝"

  check_prerequisites
  deploy_minio
  write_credentials
  install_velero
  verify_velero
  create_backup
  list_backups
  scheduled_backup_example
  show_minio_console_info

  echo ""
  info "Run disaster+restore exercise? (separate step to avoid accidents)"
  read -rp "Run restore exercise now? [y/N]: " RUN_RESTORE
  [[ "${RUN_RESTORE,,}" == "y" ]] && simulate_disaster_and_restore

  echo ""
  success "Velero exercises complete."
  info "See: velero backup get -n ${MINIO_NS}"
  info "     velero restore get -n ${MINIO_NS}"
}

main "$@"
