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

variable "argocd_vns" {
  description = "The namespace to install Argo CD into"
  type        = string
  default     = "argocd"
}

variable "github_repo_url" {
  description = "The URL of the private GitHub repository"
  type        = string
  default     = "" # Optional if not using repo integration
}

variable "github_token" {
  description = "GitHub Personal Access Token for repository access"
  type        = string
  sensitive   = true
  default     = ""
}

variable "github_username" {
  description = "GitHub username for repository access"
  type        = string
  default     = ""
}

variable "argocd_url" {
  description = "The URL where Argo CD will be accessible (for SSO redirect)"
  type        = string
  default     = "https://argocd.example.com"
}

variable "admin_domain" {
  description = "Google Workspace domain for SSO restrictions"
  type        = string
  default     = "example.com"
}

variable "admin_email" {
  description = "Admin email for initial Argo CD RBAC"
  type        = string
  default     = "admin@example.com"
}

variable "oidc_client_id" {
  description = "Google OAuth Client ID"
  type        = string
  default     = ""
}

variable "oidc_client_secret" {
  description = "Google OAuth Client Secret"
  type        = string
  sensitive   = true
  default     = ""
}

variable "argocd_chart_version" {
  description = "The version of the Argo CD Helm chart to install"
  type        = string
  default     = "7.7.12"
}
