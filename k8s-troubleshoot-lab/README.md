# K8s Troubleshooting Lab

A self-contained local lab for practising Kubernetes troubleshooting skills using:

- **kind** (Kubernetes in Docker) – multi-node cluster
- **crictl** – low-level container runtime debugging (bypasses kubectl)
- **etcdctl** – etcd snapshot backup & restore
- **Velero + MinIO** – application-level backup & restore

---

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│  HOST MACHINE                                               │
│                                                             │
│  ┌──────────────── kind Cluster (Docker network) ────────┐  │
│  │                                                        │  │
│  │  ┌──────────────────────────────────────────────────┐  │  │
│  │  │  k8s-lab-control-plane (Docker container)        │  │  │
│  │  │   ├─ kube-apiserver                              │  │  │
│  │  │   ├─ etcd  (port 2379, metrics 2381)            │  │  │
│  │  │   ├─ containerd  (/run/containerd/…sock)        │  │  │
│  │  │   └─ /etcd-backup ←── bind-mount ──────────────────────┼──→ /tmp/k8s-lab-etcd-backup
│  │  └──────────────────────────────────────────────────┘  │  │
│  │                                                        │  │
│  │  ┌──────────────────────────────────────────────────┐  │  │
│  │  │  k8s-lab-worker  (zone-a, tier=app)             │  │  │
│  │  └──────────────────────────────────────────────────┘  │  │
│  │                                                        │  │
│  │  ┌──────────────────────────────────────────────────┐  │  │
│  │  │  k8s-lab-worker2  (zone-b, tier=data)           │  │  │
│  │  └──────────────────────────────────────────────────┘  │  │
│  │                                                        │  │
│  │  Namespaces:                                          │  │
│  │    healthy/   nginx-app (×2), redis-app, PVC         │  │
│  │    broken/    6 intentional failure scenarios        │  │
│  │    velero/    Velero controller + MinIO S3           │  │
│  └────────────────────────────────────────────────────┘  │
│                                                             │
│  Port mappings: :30080 → nginx NodePort                     │
│                 :30443 → MinIO console                      │
│                 :6443  → kube-apiserver                     │
└─────────────────────────────────────────────────────────────┘
```

---

## Prerequisites

| Tool | Version | Install |
|------|---------|---------|
| Docker | ≥ 24 | https://docs.docker.com/get-docker/ |
| kind | v0.22+ | auto-installed by script |
| kubectl | v1.29+ | auto-installed by script |
| velero CLI | v1.13+ | auto-installed by script |

> etcdctl is used **inside** the kind node – no host install needed.

---

## Quick Start

```bash
# 1. Clone / copy this directory, then:
chmod +x scripts/*.sh

# 2. Stand up the cluster
./scripts/01-setup-cluster.sh

# 3. Deploy workloads (healthy + broken scenarios)
./scripts/02-deploy-workloads.sh

# 4. crictl exercises
./scripts/03-crictl-exercises.sh

# 5. etcd backup & restore
./scripts/04-etcd-backup.sh

# 6. Velero application backup & restore
./scripts/05-velero-backup.sh

# 9. Teardown
./scripts/99-teardown.sh
```

---

## Broken Scenarios Reference

| Deployment | Namespace | Symptom | Root Cause | Fix |
|---|---|---|---|---|
| `scenario-crashloop` | broken | `CrashLoopBackOff` | Bad command `bad-command` | Change command to `nginx -g 'daemon off;'` |
| `scenario-imagepull` | broken | `ImagePullBackOff` | Non-existent image tag | Change image to `nginx:1.25-alpine` |
| `scenario-oom` | broken | `OOMKilled` | Memory limit 50Mi too low | Raise limit to 256Mi |
| `scenario-pending` | broken | `Pending` | nodeSelector `gpu=true` – no such node | Remove nodeSelector |
| `scenario-notready` | broken | `Running` but 0/1 Ready | Readiness probe path `/healthz` → 404 | Change path to `/` |
| `scenario-missingconfig` | broken | `CreateContainerConfigError` | References missing ConfigMap | Create ConfigMap `missing-config` |

---

## crictl Exercise Guide

### Why crictl?

`crictl` talks directly to the **container runtime** (containerd) — bypassing the Kubernetes control plane. Essential when:
- `kube-apiserver` is down
- `kubelet` is broken
- You're on a node without `kubectl` context

### Running crictl

All crictl commands run **inside** the kind Docker container:

```bash
# Quick way
docker exec k8s-lab-control-plane crictl <command>

# Interactive shell on the node
docker exec -it k8s-lab-control-plane bash
crictl ps
```

### Key Commands

```bash
# List all pods (including system)
crictl pods

# List running containers
crictl ps

# List ALL containers (including stopped/crashed)
crictl ps -a

# Logs from a container
crictl logs <container-id>
crictl logs -f <container-id>   # follow

# Inspect container (JSON, includes exit code & reason)
crictl inspect <container-id>

# Inspect a pod sandbox
crictl inspectp <pod-id>

# List images
crictl images

# Pull an image
crictl pull nginx:1.25-alpine

# Inspect an image
crictl inspecti <image-id>

# Exec into running container
crictl exec -it <container-id> sh

# Resource usage stats
crictl stats

# Runtime info
crictl info
crictl version
```

### Diagnosing CrashLoopBackOff with crictl

```bash
# Step 1: Find the pod
crictl pods | grep <pod-name>

# Step 2: Find the (stopped) container
crictl ps -a | grep <pod-name>

# Step 3: Read logs of the last run
crictl logs <container-id>

# Step 4: Inspect for exit code
crictl inspect <container-id> | grep -A5 '"exitCode"'
```

---

## etcd Backup Guide

### Architecture

```
kube-apiserver → etcd (key-value store)
                 /registry/namespaces/<ns>
                 /registry/deployments/<ns>/<name>
                 /registry/pods/<ns>/<name>
                 ...
```

### Key etcdctl Commands

```bash
# All commands run inside the node:
ETCD_ARGS="--endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"

# Health check
etcdctl $ETCD_ARGS endpoint health

# Member list
etcdctl $ETCD_ARGS member list --write-out=table

# Browse keys
etcdctl $ETCD_ARGS get / --prefix --keys-only | head -20

# Take snapshot
etcdctl $ETCD_ARGS snapshot save /etcd-backup/my-snapshot.db

# Verify snapshot
etcdctl $ETCD_ARGS snapshot status /etcd-backup/my-snapshot.db --write-out=table

# Restore snapshot (run OUTSIDE cluster while etcd is stopped)
etcdctl snapshot restore /etcd-backup/my-snapshot.db \
  --data-dir=/var/lib/etcd-new
```

### Full Restore Procedure (Production Pattern)

```
1. SSH to control-plane node
2. Move static pod manifests out:
   mv /etc/kubernetes/manifests/etcd.yaml /tmp/
   mv /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/
3. Wait for pods to stop
4. Restore snapshot to new data dir
5. Update etcd.yaml hostPath to new data dir
6. Restore manifests (kubelet auto-restarts pods)
7. Wait for apiserver: kubectl get nodes
```

---

## Velero Backup Guide

### How It Works

```
kubectl resources → Velero controller → MinIO (S3) bucket
PVC snapshots    →                   → (CSI snapshots / restic)
```

### Key Commands

```bash
# Check backup locations
velero backup-location get -n velero

# Create backup
velero backup create my-backup --include-namespaces healthy -n velero --wait

# List backups
velero backup get -n velero

# Describe a backup
velero backup describe my-backup -n velero

# Restore from backup
velero restore create --from-backup my-backup -n velero --wait

# List restores
velero restore get -n velero

# Schedule (cron)
velero schedule create nightly --schedule="0 2 * * *" \
  --include-namespaces healthy -n velero

# Delete backup
velero backup delete my-backup -n velero
```

### MinIO Console

Access at **http://localhost:30443** (user: `minio`, pass: `minio123`)

Browse your backup files in the `k8s-lab-backups` bucket.

---

## Useful Troubleshooting Commands

```bash
# Events across all namespaces (sorted)
kubectl get events -A --sort-by='.lastTimestamp' | tail -30

# Wide pod view with node info
kubectl get pods -A -o wide

# Describe any failing pod
kubectl describe pod -n broken <pod-name>

# Check resource usage
kubectl top nodes
kubectl top pods -A

# Node conditions
kubectl describe node k8s-lab-control-plane | grep -A10 Conditions

# Logs with timestamps
kubectl logs -n broken <pod-name> --timestamps=true --previous
```

---

## File Structure

```
k8s-troubleshoot-lab/
├── kind-config.yaml            ← generated by 01-setup-cluster.sh
├── manifests/
│   ├── namespaces.yaml
│   ├── healthy-app.yaml        ← nginx + redis + PVC
│   └── broken-scenarios.yaml  ← 6 failure scenarios
├── scripts/
│   ├── 01-setup-cluster.sh    ← kind + metallb + metrics-server
│   ├── 02-deploy-workloads.sh ← apply manifests
│   ├── 03-crictl-exercises.sh ← interactive crictl walkthrough
│   ├── 04-etcd-backup.sh      ← etcdctl snapshot + restore demo
│   ├── 05-velero-backup.sh    ← Velero + MinIO install + backup/restore
│   └── 99-teardown.sh         ← destroy everything
└── README.md                  ← this file
```
