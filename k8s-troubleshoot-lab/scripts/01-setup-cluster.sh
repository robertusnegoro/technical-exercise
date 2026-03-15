#!/usr/bin/env bash
# =============================================================================
# 01-setup-cluster.sh
# Sets up a kind cluster with multi-node topology for troubleshooting practice
# =============================================================================
set -euo pipefail

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER_NAME="k8s-lab"
KIND_VERSION="v0.22.0"
KUBECTL_VERSION="v1.29.2"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ------------------------------------------------------------------
check_prerequisites() {
  info "Checking prerequisites..."

  for cmd in docker curl; do
    command -v "$cmd" &>/dev/null || error "$cmd is required but not installed."
  done

  docker info &>/dev/null || error "Docker daemon is not running."

  # Install kind if missing
  if ! command -v kind &>/dev/null; then
    warn "kind not found – installing ${KIND_VERSION}..."
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m); [[ "$ARCH" == "x86_64" ]] && ARCH="amd64" || ARCH="arm64"
    curl -Lo /usr/local/bin/kind \
      "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-${OS}-${ARCH}"
    chmod +x /usr/local/bin/kind
    success "kind installed."
  fi

  # Install kubectl if missing
  if ! command -v kubectl &>/dev/null; then
    warn "kubectl not found – installing ${KUBECTL_VERSION}..."
    OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    ARCH=$(uname -m); [[ "$ARCH" == "x86_64" ]] && ARCH="amd64" || ARCH="arm64"
    curl -Lo /usr/local/bin/kubectl \
      "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/${OS}/${ARCH}/kubectl"
    chmod +x /usr/local/bin/kubectl
    success "kubectl installed."
  fi

  success "All prerequisites met."
}

# ------------------------------------------------------------------
create_kind_config() {
  info "Writing kind cluster config..."
  cat > "${LAB_DIR}/kind-config.yaml" <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: k8s-lab

# Extra mount so we can access containerd socket & etcd data from the host
nodes:
  - role: control-plane
    image: kindest/node:v1.29.2
    extraMounts:
      - hostPath: /tmp/k8s-lab-etcd-backup
        containerPath: /etcd-backup
    extraPortMappings:
      - containerPort: 30080
        hostPort: 30080
        protocol: TCP
      - containerPort: 30443
        hostPort: 30443
        protocol: TCP
    kubeadmConfigPatches:
      - |
        kind: ClusterConfiguration
        etcd:
          local:
            extraArgs:
              # Expose metrics for troubleshooting practice
              listen-metrics-urls: "http://0.0.0.0:2381"
  - role: worker
    image: kindest/node:v1.29.2
    extraMounts:
      - hostPath: /tmp/k8s-lab-etcd-backup
        containerPath: /etcd-backup
  - role: worker
    image: kindest/node:v1.29.2
    extraMounts:
      - hostPath: /tmp/k8s-lab-etcd-backup
        containerPath: /etcd-backup

networking:
  apiServerAddress: "127.0.0.1"
  apiServerPort: 6443
  podSubnet: "10.244.0.0/16"
  serviceSubnet: "10.96.0.0/12"
EOF
  success "kind-config.yaml written."
}

# ------------------------------------------------------------------
create_cluster() {
  if kind get clusters 2>/dev/null | grep -q "^${CLUSTER_NAME}$"; then
    warn "Cluster '${CLUSTER_NAME}' already exists – skipping creation."
    return
  fi

  mkdir -p /tmp/k8s-lab-etcd-backup
  info "Creating kind cluster '${CLUSTER_NAME}' (this takes ~2 min)..."
  kind create cluster --config "${LAB_DIR}/kind-config.yaml" --name "${CLUSTER_NAME}"
  success "Cluster created."
}

# ------------------------------------------------------------------
install_metallb() {
  info "Installing MetalLB for LoadBalancer support..."
  kubectl apply -f https://raw.githubusercontent.com/metallb/metallb/v0.13.12/config/manifests/metallb-native.yaml
  kubectl wait --namespace metallb-system \
    --for=condition=ready pod \
    --selector=app=metallb \
    --timeout=120s

  # Determine the Docker network range used by kind
  DOCKER_NET=$(docker network inspect kind --format '{{(index .IPAM.Config 0).Subnet}}' 2>/dev/null || echo "172.18.0.0/16")
  IP_PREFIX=$(echo "$DOCKER_NET" | cut -d'.' -f1-2)

  kubectl apply -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lab-pool
  namespace: metallb-system
spec:
  addresses:
    - ${IP_PREFIX}.255.200-${IP_PREFIX}.255.250
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: lab-l2
  namespace: metallb-system
EOF
  success "MetalLB installed."
}

# ------------------------------------------------------------------
install_metrics_server() {
  info "Installing metrics-server..."
  kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
  # kind clusters use self-signed certs – patch to skip TLS verify
  kubectl patch deployment metrics-server -n kube-system \
    --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
  success "metrics-server installed."
}

# ------------------------------------------------------------------
label_nodes() {
  info "Labelling nodes..."
  kubectl label node "${CLUSTER_NAME}-worker"  zone=zone-a tier=app  --overwrite
  kubectl label node "${CLUSTER_NAME}-worker2" zone=zone-b tier=data --overwrite
  success "Nodes labelled."
}

# ------------------------------------------------------------------
main() {
  echo ""
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║     K8s Troubleshooting Lab – Cluster Setup (Step 1)    ║"
  echo "╚══════════════════════════════════════════════════════════╝"
  echo ""
  check_prerequisites
  create_kind_config
  create_cluster
  install_metallb
  install_metrics_server
  label_nodes

  echo ""
  success "Cluster ready. Nodes:"
  kubectl get nodes -o wide
  echo ""
  info "Next → run: ./scripts/02-deploy-workloads.sh"
}

main "$@"
