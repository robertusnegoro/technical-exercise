# Atlantis Bootstrap Guide

This guide provides the best practices and steps to bootstrap Atlantis on GKE.

## Prerequisites

1.  **GKE Cluster**: Ensure you have an existing GKE cluster (as used in `argocd-install`).
2.  **GitHub PAT**: A Personal Access Token with `repo` scope.
3.  **GitHub Webhook Secret**: A random string for secure webhook communication.

## Step 1: Terraform Deployment

Navigate to the `atlantis-install/terraform` directory and initialize Terraform.

```bash
terraform init
```

Create a `terraform.tfvars` file (or provide variables during apply):

```hcl
project_id            = "your-project-id"
region                = "your-region"
cluster_name          = "your-cluster-name"
github_user           = "atlantis-bot"
github_token          = "ghp_xxxxxxxxxxxx"
github_webhook_secret = "your-random-secret"
atlantis_url          = "https://atlantis.yourdomain.com"
repo_allowlist        = "github.com/your-org/*"
```

Apply the configuration:

```bash
terraform apply
```

## Step 2: Configure GitHub Webhooks

1.  Go to your GitHub Organization or Repository settings.
2.  Navigate to **Webhooks** -> **Add webhook**.
3.  **Payload URL**: `<atlantis_url>/events` (e.g., `https://atlantis.yourdomain.com/events`).
4.  **Content type**: `application/json`.
5.  **Secret**: The `github_webhook_secret` you provided to Terraform.
6.  **Events**: Select "Let me select individual events" and choose:
    *   Pull request reviews
    *   Push
    *   Issue comments
    *   Pull requests

## Step 3: Add `atlantis.yaml` to Repositories

Add an `atlantis.yaml` file to the root of each repository you want Atlantis to manage.

```yaml
version: 3
autodiscover:
  mode: auto
projects:
- name: my-project
  dir: terraform
  autoplan:
    when_modified: ["*.tf", "*.tfvars"]
    enabled: true
  workflow: custom
workflows:
  custom:
    plan:
      steps:
      - init
      - plan:
          extra_args: ["-lock=false"]
    apply:
      steps:
      - apply
```

## Best Practices

*   **Security**: Use a dedicated GitHub account (a "bot" account) for Atlantis.
*   **Persistence**: The Terraform configuration uses the official Helm chart's default persistence (if enabled in `values.yaml`). For production, ensure `persistence.enabled=true`.
*   **Inversion of Control**: Encourage developers to use `atlantis.yaml` to define their project structures.
*   **RBAC**: Use GKE Workload Identity if possible to avoid static GCP credentials (not implemented in this basic bootstrap but highly recommended).

## Troubleshooting

*   Check pod logs: `kubectl logs -n atlantis deploy/atlantis`
*   Verify connectivity: Ensure the `atlantis_url` is reachable from GitHub.
