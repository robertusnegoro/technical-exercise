#!/usr/bin/env bash
# =============================================================================
# 03-crictl-exercises.sh
# Interactive crictl troubleshooting exercises inside kind nodes
# Each exercise drops you into a guided session on the control-plane node.
# =============================================================================
set -euo pipefail

CLUSTER_NAME="k8s-lab"
CTRL_NODE="${CLUSTER_NAME}-control-plane"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
header()  { echo -e "\n${BOLD}${YELLOW}━━━ $* ━━━${NC}\n"; }
hint()    { echo -e "${YELLOW}  💡 HINT:${NC} $*"; }
cmd()     { echo -e "${GREEN}  \$${NC} $*"; }

# Run a command inside the control-plane node
kexec() { docker exec "${CTRL_NODE}" "$@"; }

# Run crictl inside the control-plane node
kcrictl() { kexec crictl "$@"; }

# ------------------------------------------------------------------
print_cheatsheet() {
  header "crictl Quick Reference"
  cat <<'EOF'
  ┌─────────────────────────────────────────────────────────────────┐
  │                  crictl Cheat Sheet                             │
  ├──────────────────────────┬──────────────────────────────────────┤
  │ PODS & CONTAINERS        │ IMAGES                               │
  │  crictl pods             │  crictl images                       │
  │  crictl ps               │  crictl pull <image>                 │
  │  crictl ps -a            │  crictl rmi <image>                  │
  │                          │                                      │
  │ LOGS & INSPECT           │ EXEC & STATS                         │
  │  crictl logs <id>        │  crictl exec -it <id> sh             │
  │  crictl logs -f <id>     │  crictl stats                        │
  │  crictl inspect <id>     │  crictl inspectp <pod-id>            │
  │  crictl inspecti <img>   │                                      │
  │                          │                                      │
  │ NODE RUNTIME             │ USEFUL FLAGS                         │
  │  crictl info             │  --runtime-endpoint                  │
  │  crictl version          │    unix:///run/containerd/           │
  │                          │         containerd.sock              │
  └──────────────────────────┴──────────────────────────────────────┘
  Runtime socket in kind: /run/containerd/containerd.sock
EOF
}

# ------------------------------------------------------------------
exercise_1_list_pods() {
  header "Exercise 1 – List All Pods and Containers"
  cat <<EOF
Goal: Use crictl to list pods and containers on the control-plane node.

Commands to run inside the node:
EOF
  cmd "docker exec ${CTRL_NODE} crictl pods"
  cmd "docker exec ${CTRL_NODE} crictl ps"
  cmd "docker exec ${CTRL_NODE} crictl ps -a   # includes stopped containers"

  echo ""
  info "Running now (output from control-plane node):"
  echo "--- crictl pods (first 10) ---"
  kcrictl pods 2>/dev/null | head -11 || true
  echo "--- crictl ps -a (first 10) ---"
  kcrictl ps -a 2>/dev/null | head -11 || true
  success "Exercise 1 complete."
}

# ------------------------------------------------------------------
exercise_2_inspect_crashloop() {
  header "Exercise 2 – Diagnose CrashLoopBackOff with crictl"
  cat <<EOF
Scenario: The pod 'scenario-crashloop' keeps restarting.
Goal   : Find the failing container ID and read its logs.
EOF
  hint "Use 'kubectl get pod -n broken -l app=scenario-crashloop' to find pod name first."

  echo ""
  info "Fetching crashed container IDs from node..."
  # Get the pod sandbox ID for the crashloop pod
  CRASH_POD=$(kubectl get pod -n broken -l app=scenario-crashloop \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")

  if [[ -z "$CRASH_POD" ]]; then
    echo "  (scenario-crashloop pod not found – deploy workloads first)"
    return
  fi

  # Find containers in the node
  echo ""
  echo "--- Pods matching 'crashloop' on control-plane node ---"
  kcrictl pods 2>/dev/null | grep -i "crashloop" | head -5 || echo "  (not scheduled on this node)"

  echo ""
  cmd "# Get all stopped containers (-a = all, including Exited)"
  kcrictl ps -a 2>/dev/null | head -15

  echo ""
  cat <<EOF

Manual steps to complete:
  1. Find the container ID of the crashloop container above
  2. Run: docker exec ${CTRL_NODE} crictl logs <container-id>
  3. Run: docker exec ${CTRL_NODE} crictl inspect <container-id>
  4. Look at .status.reason and .status.message for exit cause

Expected finding: "executable file not found" – bad command in spec.
EOF
  success "Exercise 2 walkthrough complete."
}

# ------------------------------------------------------------------
exercise_3_image_inspect() {
  header "Exercise 3 – Image Management and ImagePullBackOff"
  cat <<EOF
Scenario: 'scenario-imagepull' fails because image tag does not exist.
Goal   : Use crictl to inspect local image cache and attempt a pull.
EOF

  echo ""
  info "Listing images currently cached on control-plane node:"
  echo "--- crictl images ---"
  kcrictl images 2>/dev/null | head -20

  echo ""
  cmd "# Try to pull the non-existent image (expect failure)"
  cmd "docker exec ${CTRL_NODE} crictl pull nginx:this-tag-does-not-exist-xyz"
  echo ""
  info "Attempting pull (expected to fail)..."
  kcrictl pull nginx:this-tag-does-not-exist-xyz 2>&1 | tail -5 || true

  echo ""
  cmd "# Pull the correct image"
  cmd "docker exec ${CTRL_NODE} crictl pull nginx:1.25-alpine"
  echo ""
  info "Pulling correct image..."
  kcrictl pull nginx:1.25-alpine 2>&1 | tail -5 || true

  echo ""
  cmd "# Inspect image metadata"
  IMAGE_ID=$(kcrictl images 2>/dev/null | grep "nginx.*1.25-alpine" | awk '{print $3}' | head -1)
  if [[ -n "$IMAGE_ID" ]]; then
    cmd "docker exec ${CTRL_NODE} crictl inspecti ${IMAGE_ID}"
    kcrictl inspecti "${IMAGE_ID}" 2>/dev/null | head -30
  fi
  success "Exercise 3 complete."
}

# ------------------------------------------------------------------
exercise_4_stats() {
  header "Exercise 4 – Resource Stats (OOMKilled Investigation)"
  cat <<EOF
Scenario: 'scenario-oom' pod gets OOMKilled because memory limit is 50Mi.
Goal   : Use crictl stats to observe memory usage before OOM, and
         kubectl describe to see the LastState.
EOF
  echo ""
  cmd "docker exec ${CTRL_NODE} crictl stats"
  info "Container stats:"
  kcrictl stats --output table 2>/dev/null | head -20 || true

  echo ""
  info "Checking last state of OOM pod via kubectl..."
  OOM_POD=$(kubectl get pod -n broken -l app=scenario-oom \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [[ -n "$OOM_POD" ]]; then
    kubectl describe pod -n broken "${OOM_POD}" | grep -A8 "Last State:" || true
  else
    echo "  (scenario-oom not found)"
  fi
  success "Exercise 4 complete."
}

# ------------------------------------------------------------------
exercise_5_exec() {
  header "Exercise 5 – Exec into a Running Container via crictl"
  cat <<EOF
Scenario: You need to debug inside a running container WITHOUT kubectl.
Goal   : Use crictl exec to run commands inside a healthy nginx container.
EOF
  echo ""
  info "Finding a running nginx container..."
  RUNNING_ID=$(kcrictl ps 2>/dev/null | grep nginx | grep -v "scenario" | awk '{print $1}' | head -1)

  if [[ -z "$RUNNING_ID" ]]; then
    echo "  No running nginx container found on this node."
  else
    echo "  Found container: ${RUNNING_ID}"
    echo ""
    cmd "docker exec ${CTRL_NODE} crictl exec -it ${RUNNING_ID} nginx -v"
    kcrictl exec "${RUNNING_ID}" nginx -v 2>/dev/null || true

    cmd "docker exec ${CTRL_NODE} crictl exec -it ${RUNNING_ID} cat /etc/nginx/nginx.conf"
    kcrictl exec "${RUNNING_ID}" cat /etc/nginx/nginx.conf 2>/dev/null | head -20 || true
  fi
  success "Exercise 5 complete."
}

# ------------------------------------------------------------------
exercise_6_containerd_info() {
  header "Exercise 6 – Inspect containerd Runtime Info"
  cat <<EOF
Goal: Understand the container runtime configuration on the node.
EOF
  echo ""
  cmd "docker exec ${CTRL_NODE} crictl info"
  kcrictl info 2>/dev/null

  echo ""
  cmd "docker exec ${CTRL_NODE} crictl version"
  kcrictl version 2>/dev/null
  success "Exercise 6 complete."
}

# ------------------------------------------------------------------
main() {
  echo ""
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║          crictl Troubleshooting Exercises (Step 3)       ║"
  echo "╚══════════════════════════════════════════════════════════╝"

  print_cheatsheet

  echo ""
  info "Select an exercise (or 'all' to run all):"
  echo "  1) List pods and containers"
  echo "  2) Diagnose CrashLoopBackOff"
  echo "  3) Image management (ImagePullBackOff)"
  echo "  4) Resource stats (OOMKilled)"
  echo "  5) Exec into running container"
  echo "  6) containerd runtime info"
  echo "  all) Run all exercises"
  echo ""
  read -rp "Choice [all]: " CHOICE
  CHOICE="${CHOICE:-all}"

  case "$CHOICE" in
    1)   exercise_1_list_pods ;;
    2)   exercise_2_inspect_crashloop ;;
    3)   exercise_3_image_inspect ;;
    4)   exercise_4_stats ;;
    5)   exercise_5_exec ;;
    6)   exercise_6_containerd_info ;;
    all|*)
      exercise_1_list_pods
      exercise_2_inspect_crashloop
      exercise_3_image_inspect
      exercise_4_stats
      exercise_5_exec
      exercise_6_containerd_info
      ;;
  esac

  echo ""
  success "All selected crictl exercises done."
  info "Next → run: ./scripts/04-etcd-backup.sh"
}

main "$@"
