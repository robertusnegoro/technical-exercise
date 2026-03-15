variable "project_id" {
  description = "The GCP project ID where the GKE cluster exists"
  type        = string
}

variable "region" {
  description = "The region where the GKE cluster is located"
  type        = string
}

variable "cluster_name" {
  description = "The name of the existing GKE cluster"
  type        = string
}

variable "atlantis_ns" {
  description = "The namespace to install Atlantis into"
  type        = string
  default     = "atlantis"
}

variable "github_user" {
  description = "GitHub username for Atlantis"
  type        = string
}

variable "github_token" {
  description = "GitHub Personal Access Token for Atlantis"
  type        = string
  sensitive   = true
}

variable "github_webhook_secret" {
  description = "GitHub Webhook Secret for Atlantis"
  type        = string
  sensitive   = true
}

variable "atlantis_url" {
  description = "The URL where Atlantis will be accessible"
  type        = string
  default     = "https://atlantis.example.com"
}

variable "atlantis_chart_version" {
  description = "The version of the Atlantis Helm chart to install"
  type        = string
  default     = "5.2.0"
}

variable "repo_allowlist" {
  description = "List of repositories Atlantis is allowed to operate on"
  type        = string
  default     = "github.com/your-org/*"
}
