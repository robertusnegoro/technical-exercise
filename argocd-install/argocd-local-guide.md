# Argo CD Local Installation Guide (Helm)

This guide provides steps to install the latest version of Argo CD on a local Kubernetes cluster and configure GitHub integration + SSO.

## Prerequisites

- **Kubernetes Cluster**: A running local cluster.
- **kubectl**: Installed and configured.
- **Helm**: Installed (v3.0+).

## 1. Add Argo CD Helm Repository

```bash
helm repo add argo https://argoproj.github.io/argo-helm
helm repo update
```

## 2. Install Argo CD

```bash
helm upgrade --install argocd argo/argo-cd \
  --namespace argocd \
  --create-namespace
```

## 3. Connect a GitHub Repository (Private)

To connect a private repository, you can create a secret manually:

```bash
kubectl create secret generic github-repo-creds \
  -n argocd \
  --from-literal=url=https://github.com/your-org/your-repo.git \
  --from-literal=password=<YOUR_GITHUB_TOKEN> \
  --from-literal=username=<YOUR_GITHUB_USERNAME>
  
kubectl label secret github-repo-creds -n argocd "argocd.argoproj.io/secret-type=repository"
```

## 4. Configuring Google Workspace SSO (via Dex)

To enable Google Workspace SSO, you need to create OAuth credentials in Google Cloud Console and update the `argocd-cm` ConfigMap.

### A. Create Google OAuth Credentials
1. Go to **APIs & Services > Credentials** in Google Cloud Console.
2. Create **OAuth client ID** (Web application).
3. **Authorized redirect URIs**: `https://<YOUR_ARGOCD_URL>/api/dex/callback`

### B. Update Helm Values for Google SSO
Create a `values.yaml` file:

```yaml
configs:
  cm:
    url: https://argocd.example.com
    dex.config: |
      connectors:
        - type: google
          id: google
          name: Google
          config:
            clientID: <YOUR_CLIENT_ID>
            clientSecret: <YOUR_CLIENT_SECRET>
            hostedDomains:
              - your-domain.com
  rbac:
    policy.csv: |
      g, admin@your-domain.com, role:admin
```

Apply with Helm:
`helm upgrade --install argocd argo/argo-cd -n argocd -f values.yaml`

## 5. Access and Login

Retrieve password:
```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo
```

Port forward:
```bash
kubectl port-forward svc/argocd-server -n argocd 8080:443
```

## 6. Syncing a Sample Application (Folder-based)

I have created a sample application and an Argo CD manifest to demonstrate how to sync a specific folder in this repository.

### A. Sample Files
- **Deployment**: `argocd-install/sample-app/deployment.yaml`
- **Service**: `argocd-install/sample-app/service.yaml`
- **Argo Application**: `argocd-install/examples/sample-application.yaml`

### B. Deploy the Application Manifest
Apply the Argo CD `Application` resource to your cluster:

```bash
kubectl apply -f argocd-install/examples/sample-application.yaml
```

### C. Verify Synchronisation
1. Open the Argo CD UI.
2. You should see a new application named `local-sample-app`.
3. It will automatically sync the resources from the `argocd-install/sample-app` folder.
4. Verify the pods are running:
   ```bash
   kubectl get pods -n default -l app=sample-nginx
   ```
