output "argocd_server_host" {
  value       = data.google_container_cluster.argocd_cluster.endpoint
  description = "The GKE cluster endpoint"
}

output "argocd_namespace" {
  value       = helm_release.argocd.namespace
  description = "The namespace where Argo CD is installed"
}

output "get_admin_password_cmd" {
  value       = "kubectl -n ${helm_release.argocd.namespace} get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
  description = "Command to retrieve the initial admin password"
}

output "check_repo_status_cmd" {
  value       = "argocd repo list"
  description = "Command to list connected repositories (requires argocd CLI)"
}

output "sso_callback_url" {
  value       = "${var.argocd_url}/api/dex/callback"
  description = "The Authorization callback URL for Google OAuth credentials"
}
