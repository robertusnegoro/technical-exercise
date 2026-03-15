# Kubernetes Troubleshooting Lab
### A hands-on walkthrough — you type every command

This lab walks you through three core Kubernetes operational skills:

1. **crictl** — debug containers at the runtime level, bypassing kubectl
2. **etcd backup & restore** — snapshot and recover cluster state
3. **Velero backup & restore** — application-level backup using a real backup tool

You will build the environment from scratch, break things intentionally, and fix them — understanding *why* each command works along the way.

---

## What You'll Need

| Tool | Version | Install |
|---|---|---|
| Docker | ≥ 24 | https://docs.docker.com/get-docker/ |
| kind | v0.22+ | https://kind.sigs.k8s.io/docs/user/quick-start/#installation |
| kubectl | v1.29+ | https://kubernetes.io/docs/tasks/tools/ |
| velero CLI | v1.13+ | https://velero.io/docs/latest/basic-install/ |

> `etcdctl` and `crictl` are already inside the kind node — no host install needed.

---

## Lab Architecture

```
Your Machine (host)
│
└── Docker
    └── kind cluster: k8s-lab
        ├── k8s-lab-control-plane   ← etcd, kube-apiserver, containerd
        │     └── /etcd-backup  ←──── bind-mount → /tmp/k8s-lab-etcd-backup on host
        ├── k8s-lab-worker          ← labelled zone=zone-a, tier=app
        └── k8s-lab-worker2         ← labelled zone=zone-b, tier=data

Namespaces you'll create:
  healthy/   → nginx + redis (working apps)
  broken/    → 6 intentionally broken deployments
  velero/    → Velero controller + MinIO (local S3)

Port forwards (kind → host):
  :30080  nginx NodePort
  :30443  MinIO console
  :6443   kube-apiserver
```

---

---

# MODULE 1 — Cluster Setup

## 1.1 Create the kind config

Create a file called `kind-config.yaml`:

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
name: k8s-lab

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
  - role: worker
    image: kindest/node:v1.29.2
  - role: worker
    image: kindest/node:v1.29.2
```

> **Why extraMounts?** The `/etcd-backup` directory inside the control-plane container will be visible on your host at `/tmp/k8s-lab-etcd-backup`. This lets you copy etcd snapshots out without docker cp.
>
> **Why extraPortMappings?** kind containers sit on a Docker internal network. These mappings punch holes so you can reach NodePort services from localhost.

Create the backup directory and start the cluster:

```bash
mkdir -p /tmp/k8s-lab-etcd-backup
kind create cluster --config kind-config.yaml --name k8s-lab
```

This takes about 2 minutes. kind pulls the node image, bootstraps kubeadm, and wires up the kubeconfig automatically.

Verify:

```bash
kubectl get nodes
# Expected: 3 nodes, all Ready
# k8s-lab-control-plane   Ready   control-plane   ...
# k8s-lab-worker          Ready   <none>          ...
# k8s-lab-worker2         Ready   <none>          ...
```

## 1.2 Label the worker nodes

Labels let you practice scheduling constraints later (the `scenario-pending` broken case).

```bash
kubectl label node k8s-lab-worker  zone=zone-a tier=app
kubectl label node k8s-lab-worker2 zone=zone-b tier=data

# Confirm
kubectl get nodes --show-labels
```

## 1.3 Install metrics-server

You need this to use `kubectl top`. Stock kind clusters don't have it.

```bash
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
```

kind nodes use self-signed TLS certificates. metrics-server refuses to talk to them by default, so patch it to skip TLS verification:

```bash
kubectl patch deployment metrics-server -n kube-system \
  --type=json \
  -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'

# Wait for it to be ready
kubectl rollout status deployment/metrics-server -n kube-system

# Test
kubectl top nodes
```

---

---

# MODULE 2 — Deploy Workloads

## 2.1 Create namespaces

```bash
kubectl create namespace healthy
kubectl create namespace broken
kubectl create namespace velero
```

## 2.2 Deploy healthy workloads

These are your reference apps — they work correctly and serve as a comparison baseline.

**nginx deployment:**

```bash
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-app
  namespace: healthy
spec:
  replicas: 2
  selector:
    matchLabels:
      app: nginx-app
  template:
    metadata:
      labels:
        app: nginx-app
    spec:
      containers:
        - name: nginx
          image: nginx:1.25-alpine
          ports:
            - containerPort: 80
          resources:
            requests: { cpu: "50m", memory: "64Mi" }
            limits:   { cpu: "200m", memory: "128Mi" }
          readinessProbe:
            httpGet: { path: /, port: 80 }
            initialDelaySeconds: 5
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: nginx-svc
  namespace: healthy
spec:
  selector:
    app: nginx-app
  type: NodePort
  ports:
    - port: 80
      targetPort: 80
      nodePort: 30080
EOF
```

**redis deployment:**

```bash
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: redis-app
  namespace: healthy
spec:
  replicas: 1
  selector:
    matchLabels:
      app: redis-app
  template:
    metadata:
      labels:
        app: redis-app
    spec:
      containers:
        - name: redis
          image: redis:7-alpine
          ports:
            - containerPort: 6379
          resources:
            requests: { cpu: "50m", memory: "64Mi" }
            limits:   { cpu: "100m", memory: "128Mi" }
          readinessProbe:
            exec:
              command: ["redis-cli", "ping"]
            initialDelaySeconds: 5
            periodSeconds: 5
---
apiVersion: v1
kind: Service
metadata:
  name: redis-svc
  namespace: healthy
spec:
  selector:
    app: redis-app
  ports:
    - port: 6379
      targetPort: 6379
EOF
```

Wait for them to come up, then verify:

```bash
kubectl rollout status deployment/nginx-app -n healthy
kubectl rollout status deployment/redis-app  -n healthy
kubectl get pods -n healthy -o wide

# Hit nginx from your browser or curl:
curl http://localhost:30080
```

## 2.3 Deploy broken scenarios

These are intentionally broken. Don't fix them yet — you'll diagnose each one in Module 3.

```bash
kubectl apply -f - <<'EOF'
# --- SCENARIO 1: CrashLoopBackOff ---
# Bad entrypoint command causes immediate exit
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-crashloop
  namespace: broken
  annotations:
    lab/hint: "Container exits immediately — check the command"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-crashloop }
  template:
    metadata:
      labels: { app: scenario-crashloop }
    spec:
      containers:
        - name: nginx
          image: nginx:1.25-alpine
          command: ["bad-command"]
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "64Mi" }
---
# --- SCENARIO 2: ImagePullBackOff ---
# Image tag does not exist
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-imagepull
  namespace: broken
  annotations:
    lab/hint: "Check the image tag"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-imagepull }
  template:
    metadata:
      labels: { app: scenario-imagepull }
    spec:
      containers:
        - name: nginx
          image: nginx:this-tag-does-not-exist
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "64Mi" }
---
# --- SCENARIO 3: OOMKilled ---
# Memory limit too low for the workload
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-oom
  namespace: broken
  annotations:
    lab/hint: "Container uses more memory than its limit"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-oom }
  template:
    metadata:
      labels: { app: scenario-oom }
    spec:
      containers:
        - name: memhog
          image: polinux/stress
          command: ["stress"]
          args: ["--vm", "1", "--vm-bytes", "200M", "--vm-hang", "0"]
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "50Mi" }
---
# --- SCENARIO 4: Pending / Unschedulable ---
# Requests a node with label gpu=true — none exist
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-pending
  namespace: broken
  annotations:
    lab/hint: "Scheduler can't find a matching node"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-pending }
  template:
    metadata:
      labels: { app: scenario-pending }
    spec:
      nodeSelector:
        gpu: "true"
      containers:
        - name: nginx
          image: nginx:1.25-alpine
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "64Mi" }
---
# --- SCENARIO 5: Running but NotReady ---
# Readiness probe path doesn't exist on stock nginx
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-notready
  namespace: broken
  annotations:
    lab/hint: "Pod is running but probe keeps failing"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-notready }
  template:
    metadata:
      labels: { app: scenario-notready }
    spec:
      containers:
        - name: nginx
          image: nginx:1.25-alpine
          ports:
            - containerPort: 80
          readinessProbe:
            httpGet: { path: /healthz, port: 80 }
            initialDelaySeconds: 3
            periodSeconds: 5
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "64Mi" }
---
# --- SCENARIO 6: CreateContainerConfigError ---
# References a ConfigMap that does not exist
apiVersion: apps/v1
kind: Deployment
metadata:
  name: scenario-missingconfig
  namespace: broken
  annotations:
    lab/hint: "A required ConfigMap is missing"
spec:
  replicas: 1
  selector:
    matchLabels: { app: scenario-missingconfig }
  template:
    metadata:
      labels: { app: scenario-missingconfig }
    spec:
      containers:
        - name: nginx
          image: nginx:1.25-alpine
          envFrom:
            - configMapRef:
                name: missing-config
          resources:
            requests: { cpu: "10m", memory: "32Mi" }
            limits:   { cpu: "50m",  memory: "64Mi" }
EOF
```

Confirm they're all failing in interesting ways:

```bash
kubectl get pods -n broken
# You should see a mix of: Pending, CrashLoopBackOff, OOMKilled, 0/1 Ready, Error
```

---

---

# MODULE 3 — crictl Troubleshooting

## Why crictl exists

`kubectl` talks to the **kube-apiserver**, which talks to **kubelet**, which talks to the **container runtime** (containerd). That's three hops. If any of those break, kubectl stops working.

`crictl` speaks directly to the **containerd socket** (`/run/containerd/containerd.sock`), bypassing the entire Kubernetes control plane. You use it when:

- The API server is down
- A node is being bootstrapped or replaced
- You need low-level container state (exit codes, OOM details) that kubectl doesn't surface well
- You're doing CKA/CKS exam tasks

In this lab, you access crictl by exec-ing into the kind node container:

```bash
# One-off command
docker exec k8s-lab-control-plane crictl <subcommand>

# Interactive shell session (recommended for the exercises below)
docker exec -it k8s-lab-control-plane bash
# Now you're inside the node — run crictl directly
```

> **Note:** For worker node containers, replace `k8s-lab-control-plane` with `k8s-lab-worker` or `k8s-lab-worker2`.

---

## 3.1 Get oriented — list pods and containers

Open a shell on the control-plane node:

```bash
docker exec -it k8s-lab-control-plane bash
```

All following commands in this section run **inside that shell**.

```bash
# List pod sandboxes (the networking namespace that containers share)
crictl pods

# List running containers only
crictl ps

# List ALL containers — including stopped, crashed, exited
# This is your most important crictl command
crictl ps -a
```

> **Key insight:** `kubectl get pods` shows you pod-level state derived from kubelet's view. `crictl ps -a` shows you raw container state from the runtime. A pod can appear "Running" to kubectl while a past crashed container is still visible in crictl's history.

Notice that crictl shows you columns: `CONTAINER`, `IMAGE`, `CREATED`, `STATE`, `NAME`, `ATTEMPT`, `POD ID`.

The `ATTEMPT` number tells you how many times a container has restarted. A high number means CrashLoopBackOff.

---

## 3.2 Diagnose: CrashLoopBackOff

**Goal:** Find out *why* `scenario-crashloop` keeps restarting — using only crictl.

From inside the node shell:

```bash
# Step 1: Find the crashed container (it will be in Exited state, ATTEMPT > 0)
crictl ps -a | grep crashloop
# Note the CONTAINER ID in the first column
```

```bash
# Step 2: Read the logs from that container
crictl logs <CONTAINER-ID>
# You should see: exec: "bad-command": executable file not found
```

```bash
# Step 3: Inspect the container for exit details
crictl inspect <CONTAINER-ID> | grep -A3 '"exitCode"'
# exitCode: 127 = command not found
```

> **What you learned:** The entrypoint `bad-command` doesn't exist in the image. Exit code 127 is the shell's "command not found" code. The fix is removing the bad `command:` override in the deployment spec.

**Fix it:**

```bash
exit  # leave the node shell

kubectl patch deployment scenario-crashloop -n broken \
  --type=json -p='[{"op":"remove","path":"/spec/template/spec/containers/0/command"}]'
kubectl rollout status deployment/scenario-crashloop -n broken
```

---

## 3.3 Diagnose: ImagePullBackOff

**Goal:** Use crictl to inspect the image cache and understand why the image can't be pulled.

```bash
docker exec -it k8s-lab-control-plane bash

# List all locally cached images
crictl images
# nginx:this-tag-does-not-exist is NOT in the list — it was never pulled

# Try pulling it manually to see the actual error
crictl pull nginx:this-tag-does-not-exist
# Expected: manifest unknown / not found

# Pull the correct image to see what a successful pull looks like
crictl pull nginx:1.25-alpine
crictl images | grep nginx

# Inspect image metadata once pulled
IMAGE_ID=$(crictl images | grep "nginx.*1.25-alpine" | awk '{print $3}')
crictl inspecti $IMAGE_ID | head -40
```

> **What you learned:** `ImagePullBackOff` is a failed registry fetch. crictl lets you test the pull interactively and see the raw error — more informative than `kubectl describe` which just says "ErrImagePull".

---

## 3.4 Diagnose: OOMKilled

**Goal:** Observe memory usage and find the OOM kill record in crictl.

```bash
docker exec -it k8s-lab-control-plane bash

# Watch container stats live — notice memhog's memory climbing until it disappears
crictl stats
# Hit Ctrl+C when the container disappears (killed by the OOM killer)

# Find the OOMKilled container in history
crictl ps -a | grep oom

# Inspect the exit details
crictl inspect <CONTAINER-ID> | grep -A3 '"exitCode"'
# exitCode: 137 = killed by signal (128 + SIGKILL=9)
```

Now compare what kubectl sees vs what crictl sees:

```bash
exit  # leave node shell

kubectl describe pod -n broken $(kubectl get pod -n broken -l app=scenario-oom -o name) \
  | grep -A8 "Last State"
# Shows: Reason: OOMKilled

kubectl top pods -n broken
# You can see memory spiking before the kill
```

> **What you learned:** OOMKilled = exit code 137. The Linux kernel's OOM killer terminates the process when it exceeds its cgroup memory limit. Fix: raise `limits.memory` to at least 256Mi.

---

## 3.5 Diagnose: Pending (Unschedulable)

**Goal:** Understand why a pod never gets scheduled.

This one doesn't need crictl — the container never starts, so there's nothing in the runtime. This is a **scheduler-level** problem.

```bash
# Events show the scheduler's rejection message
kubectl get events -n broken --sort-by='.lastTimestamp' | grep -i "unschedul"

# Describe the pod for full detail
kubectl describe pod -n broken $(kubectl get pod -n broken -l app=scenario-pending -o name)
# Look for: "0/3 nodes are available: ... node(s) didn't match Pod's node affinity/selector"
```

Understand the mismatch:

```bash
# What does the pod want?
kubectl get deployment scenario-pending -n broken -o jsonpath='{.spec.template.spec.nodeSelector}'
# Output: {"gpu":"true"}

# What labels do our nodes actually have?
kubectl get nodes --show-labels | grep -v "kubernetes.io"
# No node has gpu=true
```

**Fix it — label a node to satisfy the selector:**

```bash
kubectl label node k8s-lab-worker gpu=true
kubectl get pod -n broken -l app=scenario-pending -w
# Watch it go: Pending → ContainerCreating → Running
```

---

## 3.6 Diagnose: Running but NotReady

**Goal:** Find why a pod is running but excluded from service traffic.

```bash
kubectl get pods -n broken -l app=scenario-notready
# STATUS: Running   READY: 0/1  ← the symptom
```

```bash
kubectl describe pod -n broken $(kubectl get pod -n broken -l app=scenario-notready -o name)
# Events section: "Readiness probe failed: HTTP probe failed with statuscode: 404"
```

Look at it from the runtime side:

```bash
docker exec -it k8s-lab-control-plane bash

# The container IS running (not crashed)
crictl ps | grep notready

# Exec in and manually test what the probe is checking
crictl exec <CONTAINER-ID> wget -qO- http://localhost/healthz
# 404 Not Found — nginx doesn't have /healthz

crictl exec <CONTAINER-ID> wget -qO- http://localhost/
# 200 OK — root path works fine
```

> **What you learned:** "Running but NotReady" means the process is alive but the readiness probe keeps failing, so the pod is removed from Service endpoints — no traffic reaches it. Fix: change the probe path from `/healthz` to `/`.

---

## 3.7 Diagnose: CreateContainerConfigError

```bash
kubectl get pods -n broken -l app=scenario-missingconfig
# STATUS: CreateContainerConfigError

kubectl describe pod -n broken $(kubectl get pod -n broken -l app=scenario-missingconfig -o name)
# Events: "configmap "missing-config" not found"

# Confirm the ConfigMap doesn't exist
kubectl get configmap -n broken
```

**Fix it:**

```bash
kubectl create configmap missing-config \
  --from-literal=APP_ENV=production \
  --from-literal=LOG_LEVEL=info \
  -n broken

kubectl get pods -n broken -l app=scenario-missingconfig -w
# Watch it start up cleanly
```

---

## 3.8 crictl Quick Reference

```
crictl pods                     list pod sandboxes
crictl ps                       list running containers
crictl ps -a                    list all containers (incl. stopped/crashed)
crictl logs <id>                stdout/stderr of a container
crictl logs -f <id>             follow logs live
crictl inspect <id>             full container state as JSON
crictl inspectp <pod-id>        pod sandbox state as JSON
crictl images                   list cached images on this node
crictl pull <image>             pull an image
crictl rmi <image-id>           remove a cached image
crictl inspecti <image-id>      image metadata
crictl exec -it <id> sh         shell into a running container
crictl stats                    live CPU/memory per container
crictl info                     containerd runtime configuration
crictl version                  crictl and runtime versions
```

---

---

# MODULE 4 — etcd Backup & Restore

## What etcd is and why it matters

etcd is a distributed key-value store. In Kubernetes, it is the **source of truth** — every object (pod, deployment, service, secret, configmap) lives in etcd. The kube-apiserver is essentially a CRUD interface on top of it.

If etcd data is corrupted or lost, **your entire cluster state is gone**. No etcd → no cluster.

Backing up etcd is non-negotiable in production.

---

## 4.1 Enter the control-plane node and set up etcdctl

```bash
docker exec -it k8s-lab-control-plane bash
```

Set up a reusable alias for the TLS flags — you'll use this constantly:

```bash
export ETCD="etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key"
```

> **Why TLS certs?** etcd only accepts authenticated clients. kubeadm generates these certs at `/etc/kubernetes/pki/etcd/` when the cluster is bootstrapped. Without them, etcdctl returns a TLS handshake error.

---

## 4.2 Verify etcd health

```bash
# Endpoint status — shows leader, term, revision, database size
$ETCD endpoint status --write-out=table

# Health check
$ETCD endpoint health

# Member list (multi-node etcd shows all peers; here we have one)
$ETCD member list --write-out=table
```

The output shows `IS LEADER: true` — this node is the only member. In production you'd run 3 or 5 members for HA.

---

## 4.3 Explore the key-value store

Everything Kubernetes knows is stored as protobuf blobs under `/registry/*`:

```bash
# See all key prefixes
$ETCD get / --prefix --keys-only | head -30

# Keys follow the pattern: /registry/<resource-type>/<namespace>/<name>
$ETCD get /registry/namespaces --prefix --keys-only
$ETCD get /registry/deployments/healthy --prefix --keys-only
$ETCD get /registry/pods/healthy --prefix --keys-only

# Get the raw value of a key (protobuf encoded — mostly binary, but has readable fields)
$ETCD get /registry/namespaces/healthy

# Count total keys — indicates cluster complexity
$ETCD get / --prefix --keys-only | wc -l
```

> **What you learned:** Kubernetes is a layer on top of a key-value store. When you run `kubectl apply`, the API server writes the object to etcd at `/registry/<type>/<ns>/<name>`. Controllers watch etcd for changes via the API server's watch mechanism and react to them.

---

## 4.4 Take a snapshot backup

```bash
# Snapshot to the bind-mounted directory (visible on host at /tmp/k8s-lab-etcd-backup)
$ETCD snapshot save /etcd-backup/snapshot-$(date +%Y%m%d-%H%M%S).db

# Verify the snapshot is valid
ls /etcd-backup/
$ETCD snapshot status /etcd-backup/<your-file>.db --write-out=table
# Shows: HASH, REVISION, TOTAL KEYS, TOTAL SIZE
```

> **What you learned:** `snapshot save` creates a consistent point-in-time copy. The revision number is etcd's logical clock — it increments with every write. The key count tells you how much cluster state you're capturing.

From your **host terminal**, confirm the file is accessible via the bind mount:

```bash
ls -lh /tmp/k8s-lab-etcd-backup/
```

---

## 4.5 Simulate data loss and restore

> ⚠️ This is a **destructive exercise**. You will delete the `healthy` namespace from etcd and restore it. Stay in the lab environment.

**Step 1: Record the current state (from host)**

```bash
kubectl get all -n healthy
```

**Step 2: Delete a key directly from etcd** (inside the node shell)

```bash
$ETCD del /registry/namespaces/healthy

# Verify it's gone
$ETCD get /registry/namespaces/healthy
# (empty output)
```

Watch what happens (from host, second terminal):

```bash
kubectl get namespace healthy
# After a few seconds: Error from server (NotFound): namespaces "healthy" not found
```

**Step 3: Restore from snapshot** (inside the node shell)

```bash
# Find your snapshot filename
ls /etcd-backup/

# Restore to a new data directory
ETCDCTL_API=3 etcdctl snapshot restore /etcd-backup/<your-snapshot-file>.db \
  --data-dir=/var/lib/etcd-restored \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key

# Confirm the restored directory was created
ls -la /var/lib/etcd-restored/

# Update the etcd static pod manifest to use the restored data dir
# (kubelet watches this file and auto-restarts etcd when it changes)
sed -i 's|/var/lib/etcd|/var/lib/etcd-restored|g' /etc/kubernetes/manifests/etcd.yaml
```

Watch etcd restart (from host):

```bash
kubectl get pods -n kube-system -w
# etcd will cycle: Running → Terminating → ContainerCreating → Running
```

Once back up, verify the restore worked:

```bash
kubectl get namespace healthy
kubectl get all -n healthy
```

> **What you learned:** The restore procedure is: stop etcd → `snapshot restore` into a new data dir → point etcd manifest at new dir → kubelet restarts etcd from restored data.

---

## 4.6 Full restore procedure (production reference)

Memorise this for CKA:

```bash
# On the control-plane node:

# 1. Stop kube-apiserver and etcd by moving static pod manifests
mv /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/
mv /etc/kubernetes/manifests/etcd.yaml /tmp/

# 2. Wait for pods to stop (kubelet-managed, not API-server-managed)
crictl ps | grep -E "etcd|apiserver"   # should be empty after ~10s

# 3. Restore snapshot to a new data directory
ETCDCTL_API=3 etcdctl snapshot restore /etcd-backup/snapshot.db \
  --data-dir=/var/lib/etcd-new

# 4. Update etcd manifest to use the new data dir
sed -i 's|/var/lib/etcd|/var/lib/etcd-new|g' /tmp/etcd.yaml

# 5. Restore manifests — kubelet picks them up automatically
mv /tmp/etcd.yaml /etc/kubernetes/manifests/
mv /tmp/kube-apiserver.yaml /etc/kubernetes/manifests/

# 6. Wait for recovery
kubectl wait --for=condition=Ready node --all --timeout=120s
```

---

---

# MODULE 5 — Velero Backup & Restore

## What Velero is and how it differs from etcd backup

| | etcd backup | Velero |
|---|---|---|
| What it backs up | Entire cluster state (raw) | Selected namespaces / resources |
| Granularity | All or nothing | Namespace, label selector, resource type |
| Restores to | Same cluster only | Any compatible cluster |
| Storage | Local file | S3-compatible object storage |
| PVC data | No | Yes (via Restic/Kopia or CSI snapshots) |
| Use case | Cluster-level disaster recovery | App backup, namespace migration |

Use **etcd backup** when recovering from a control-plane failure. Use **Velero** when you want to migrate an application, roll back a namespace, or back up workloads independently.

---

## 5.1 Deploy MinIO as local S3 storage

Velero needs an S3-compatible bucket. MinIO provides that locally without a cloud account.

```bash
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: minio
  namespace: velero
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
          readinessProbe:
            httpGet: { path: /minio/health/ready, port: 9000 }
            initialDelaySeconds: 10
            periodSeconds: 5
          volumeMounts:
            - name: data
              mountPath: /data
      volumes:
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: minio
  namespace: velero
spec:
  selector:
    app: minio
  type: NodePort
  ports:
    - name: api
      port: 9000
      targetPort: 9000
    - name: console
      port: 9001
      targetPort: 9001
      nodePort: 30443
EOF

kubectl rollout status deployment/minio -n velero
```

Create the backup bucket:

```bash
MINIO_POD=$(kubectl get pod -n velero -l app=minio -o jsonpath='{.items[0].metadata.name}')

kubectl exec -n velero $MINIO_POD -- \
  sh -c "mc alias set local http://localhost:9000 minio minio123 \
         && mc mb local/k8s-lab-backups --ignore-existing"
```

Open the MinIO console: **http://localhost:30443** (user: `minio`, pass: `minio123`)

---

## 5.2 Install Velero

Create the credentials file:

```bash
cat > /tmp/velero-credentials <<EOF
[default]
aws_access_key_id=minio
aws_secret_access_key=minio123
EOF
```

Get MinIO's ClusterIP so Velero can reach it inside the cluster:

```bash
MINIO_IP=$(kubectl get svc minio -n velero -o jsonpath='{.spec.clusterIP}')
echo "MinIO ClusterIP: $MINIO_IP"
```

Install Velero using the AWS plugin (which works with any S3-compatible backend):

```bash
velero install \
  --provider aws \
  --plugins velero/velero-plugin-for-aws:v1.9.0 \
  --bucket k8s-lab-backups \
  --secret-file /tmp/velero-credentials \
  --use-volume-snapshots=false \
  --backup-location-config \
    region=minio,s3ForcePathStyle=true,s3Url=http://${MINIO_IP}:9000 \
  --namespace velero \
  --wait
```

> **Flags explained:**
> - `--provider aws` — use the S3-compatible AWS plugin
> - `--use-volume-snapshots=false` — skip PVC snapshots for this lab
> - `s3ForcePathStyle=true` — MinIO uses `host/bucket` path style, not `bucket.host`
> - `s3Url` — override the default AWS endpoint to point at our in-cluster MinIO

Verify the backup storage location is connected:

```bash
velero backup-location get -n velero
# PHASE should show: Available
```

---

## 5.3 Create a backup

```bash
velero backup create healthy-backup-v1 \
  --include-namespaces healthy \
  --namespace velero \
  --wait

# Summary: item count, size, errors
velero backup describe healthy-backup-v1 -n velero

# Detailed log of what was serialised
velero backup logs healthy-backup-v1 -n velero

# List all backups
velero backup get -n velero
```

Go to http://localhost:30443 → browse `k8s-lab-backups/backups/healthy-backup-v1/` — you'll see JSON files for each resource type (deployments, services, configmaps, etc).

---

## 5.4 Simulate disaster and restore

**Step 1: Confirm the current state**

```bash
kubectl get all -n healthy
```

**Step 2: Delete the namespace entirely**

```bash
kubectl delete namespace healthy
kubectl get namespace healthy
# Error from server (NotFound)
```

**Step 3: Restore from Velero backup**

```bash
velero restore create healthy-restore-v1 \
  --from-backup healthy-backup-v1 \
  --namespace velero \
  --wait
```

**Step 4: Verify**

```bash
velero restore describe healthy-restore-v1 -n velero
velero restore logs healthy-restore-v1 -n velero

kubectl get namespace healthy
kubectl get all -n healthy
curl http://localhost:30080   # nginx should respond again
```

> **What you learned:** Velero serialises every Kubernetes resource as JSON and stores it in object storage. Restore replays those resources through the API server. Because it's JSON stored externally, you can restore to a completely different cluster — this is the mechanism behind migrations and disaster recovery.

---

## 5.5 Set up a scheduled backup

```bash
velero schedule create healthy-every-6h \
  --schedule="0 */6 * * *" \
  --include-namespaces healthy \
  --namespace velero

velero schedule get -n velero
```

---

## 5.6 Velero command reference

```bash
# Backup
velero backup create <name> --include-namespaces <ns> -n velero --wait
velero backup get -n velero
velero backup describe <name> -n velero
velero backup logs <name> -n velero
velero backup delete <name> -n velero

# Restore
velero restore create <name> --from-backup <backup-name> -n velero --wait
velero restore get -n velero
velero restore describe <name> -n velero
velero restore logs <name> -n velero

# Schedules
velero schedule create <name> --schedule="<cron>" --include-namespaces <ns> -n velero
velero schedule get -n velero
velero schedule delete <name> -n velero

# Storage
velero backup-location get -n velero
```

---

---

# MODULE 6 — General Troubleshooting Reference

## The diagnostic sequence

When a pod is not behaving, work through these layers in order:

```
1. kubectl get pods -A -o wide              What is the symptom?
2. kubectl describe pod <n> -n <ns>         What do Events say?
3. kubectl logs <n> -n <ns>                 What does the app say?
4. kubectl logs --previous <n> -n <ns>      What did it say before it crashed?
5. docker exec -it <node> crictl ps -a      What does the runtime say?
6. kubectl get events -n <ns>               What is the control plane saying?
```

## Useful commands

```bash
# All pods with node placement
kubectl get pods -A -o wide

# Events sorted by time
kubectl get events -A --sort-by='.lastTimestamp' | tail -30

# Pod conditions, events, probe results
kubectl describe pod -n <ns> <pod>

# Logs: current, previous run, follow, timestamped
kubectl logs -n <ns> <pod>
kubectl logs -n <ns> <pod> --previous
kubectl logs -n <ns> <pod> -f
kubectl logs -n <ns> <pod> --timestamps=true

# Resource usage (metrics-server required)
kubectl top nodes
kubectl top pods -A

# Node conditions
kubectl describe node k8s-lab-control-plane | grep -A10 Conditions:

# All pods on a specific node
kubectl get pods -A --field-selector spec.nodeName=k8s-lab-worker

# Shell into a running pod
kubectl exec -it -n <ns> <pod> -- sh
```

## Exit code reference

| Code | Meaning |
|---|---|
| 0 | Clean exit |
| 1 | Generic application error |
| 127 | Command not found (bad entrypoint) |
| 137 | OOMKilled (128 + SIGKILL=9) |
| 143 | Graceful termination (128 + SIGTERM=15) |

---

---

# Teardown

```bash
kind delete cluster --name k8s-lab
rm -rf /tmp/k8s-lab-etcd-backup
rm -f /tmp/velero-credentials
```

---

## What You Covered

| Skill | What you practised |
|---|---|
| **crictl** | Direct runtime inspection, reading crash logs without kubectl, diagnosing OOM kills, exec into containers, image cache management |
| **etcd** | Exploring the key-value store, taking snapshots, simulating data loss, restoring with data directory swap |
| **Velero** | Namespace-level backup to S3, full delete-and-restore cycle, scheduled backups, MinIO as local S3 |
| **Scheduling** | nodeSelector mismatches, readiness probe failures, missing ConfigMap errors, OOMKilled resource limits |
