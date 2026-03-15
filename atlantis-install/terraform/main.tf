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
data "google_container_cluster" "primary" {
  name     = var.cluster_name
  location = var.region
  project  = var.project_id
}

# Configure the Kubernetes provider to target the existing GKE cluster
provider "kubernetes" {
  host                   = "https://${data.google_container_cluster.primary.endpoint}"
  token                  = data.google_client_config.default.access_token
  cluster_ca_certificate = base64decode(data.google_container_cluster.primary.master_auth[0].cluster_ca_certificate)
}

# Configure the Helm provider to use the same Kubernetes context
provider "helm" {
  kubernetes {
    host                   = "https://${data.google_container_cluster.primary.endpoint}"
    token                  = data.google_client_config.default.access_token
    cluster_ca_certificate = base64decode(data.google_container_cluster.primary.master_auth[0].cluster_ca_certificate)
  }
}

# Resource to install Atlantis via Helm
resource "helm_release" "atlantis" {
  name             = "atlantis"
  repository       = "https://runatlantis.github.io/helm-charts"
  chart            = "atlantis"
  namespace        = var.atlantis_ns
  create_namespace = true
  version          = var.atlantis_chart_version

  values = [
    yamlencode({
      orgAllowlist = var.repo_allowlist
      atlantisUrl  = var.atlantis_url
      github = {
        user   = var.github_user
        token  = var.github_token
        secret = var.github_webhook_secret
      }
      # Best practice: use a LoadBalancer for external access (or Ingress)
      service = {
        type = "LoadBalancer"
      }
      # Best practice: enable persistence
      ingress = {
        enabled = false # Set to true if using an Ingress Controller
      }
    })
  ]

  timeout = 600
}
