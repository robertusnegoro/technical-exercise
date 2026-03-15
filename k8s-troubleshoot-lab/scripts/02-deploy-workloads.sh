#!/usr/bin/env bash
# =============================================================================
# 02-deploy-workloads.sh
# Deploys a realistic set of workloads and intentional failure scenarios
# =============================================================================
set -euo pipefail

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER_NAME="k8s-lab"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }

# ------------------------------------------------------------------
deploy_namespaces() {
  info "Creating namespaces..."
  kubectl apply -f "${LAB_DIR}/manifests/namespaces.yaml"
}

deploy_healthy_app() {
  info "Deploying healthy app (nginx + redis)..."
  kubectl apply -f "${LAB_DIR}/manifests/healthy-app.yaml"
}

deploy_broken_scenarios() {
  info "Deploying intentionally broken scenarios..."
  kubectl apply -f "${LAB_DIR}/manifests/broken-scenarios.yaml"
}

wait_for_healthy() {
  info "Waiting for healthy-app pods..."
  kubectl rollout status deployment/nginx-app -n healthy --timeout=120s
  kubectl rollout status deployment/redis-app -n healthy --timeout=120s
  success "Healthy workloads are running."
}

print_summary() {
  echo ""
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║              Deployed Workloads Summary                  ║"
  echo "╚══════════════════════════════════════════════════════════╝"
  echo ""
  kubectl get pods -A -o wide
  echo ""
  warn "Some pods in 'broken' namespace are INTENTIONALLY failing."
  info "Next → run: ./scripts/03-crictl-exercises.sh"
  info "       or:  ./scripts/04-etcd-backup.sh"
  info "       or:  ./scripts/05-velero-backup.sh"
}

main() {
  deploy_namespaces
  deploy_healthy_app
  deploy_broken_scenarios
  wait_for_healthy
  print_summary
}

main "$@"
