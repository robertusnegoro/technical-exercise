terraform {
  required_version = ">= 1.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.0"
    }
  }
}

# Get configuration from the Google provider
data "google_client_config" "default" {}

# Get information about the GKE cluster
data "google_container_cluster" "argocd_cluster" {
  name     = var.cluster_name
  location = var.region
  project  = var.project_id
}

# Configure the Kubernetes provider to target the existing GKE cluster
provider "kubernetes" {
  host                   = "https://${data.google_container_cluster.argocd_cluster.endpoint}"
  token                  = data.google_client_config.default.access_token
  cluster_ca_certificate = base64decode(data.google_container_cluster.argocd_cluster.master_auth[0].cluster_ca_certificate)
}

# Configure the Helm provider to use the same Kubernetes context
provider "helm" {
  kubernetes {
    host                   = "https://${data.google_container_cluster.argocd_cluster.endpoint}"
    token                  = data.google_client_config.default.access_token
    cluster_ca_certificate = base64decode(data.google_container_cluster.argocd_cluster.master_auth[0].cluster_ca_certificate)
  }
}

# Resource to install Argo CD via Helm
resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  namespace        = var.argocd_vns
  create_namespace = true
  version          = var.argocd_chart_version

  # SSO and Advanced Configuration
  values = [
    yamlencode({
      configs = {
        cm = {
          url = var.argocd_url
          "dex.config" = yamlencode({
            connectors = [{
              type = "google"
              id   = "google"
              name = "Google"
              config = {
                clientID     = var.oidc_client_id
                clientSecret = var.oidc_client_secret
                hostedDomains = [var.admin_domain]
              }
            }]
          })
        }
        rbac = {
          "policy.csv" = "g, ${var.admin_email}, role:admin"
        }
      }
    })
  ]

  timeout = 600
}

# Secret for GitHub Private Repository
resource "kubernetes_secret" "github_repo" {
  count = var.github_repo_url != "" ? 1 : 0

  metadata {
    name      = "github-repo-creds"
    namespace = var.argocd_vns
    labels = {
      "argocd.argoproj.io/secret-type" = "repository"
    }
  }

  data = {
    url      = var.github_repo_url
    username = var.github_username
    password = var.github_token
  }

  type = "Opaque"
}
