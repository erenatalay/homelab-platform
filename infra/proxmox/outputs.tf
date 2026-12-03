output "vpc_cidr" {
  description = "Cluster network advertised by Tailscale"
  value       = var.vpc_cidr
}

output "address_plan" {
  description = "Fixed addresses inside the VPC (full plan: make address-plan)"
  value       = local.address_plan
}

output "capmox_token_id" {
  description = "clusterctl.yaml -> PROXMOX_TOKEN"
  value       = proxmox_user_token.capmox.id
}

output "capmox_token_secret" {
  description = <<-EOT
    clusterctl.yaml -> PROXMOX_SECRET

    Proxmox returns this value only when the token is CREATED. It lives in
    the state (which is why the state must stay private); if it is lost the
    token has to be recreated:
      terraform apply -replace=proxmox_user_token.capmox
  EOT
  # The provider returns `user@realm!token=<uuid>`; CAPMOX wants only the UUID (the id is a
  # separate field), otherwise Proxmox answers 401.
  value     = regex("[^=]+$", proxmox_user_token.capmox.value)
  sensitive = true
}

output "csi_token_id" {
  description = "platform/storage/csi-secret.example.yaml -> token_id"
  value       = proxmox_user_token.csi.id
}

output "csi_token_secret" {
  description = "platform/storage/csi-secret.example.yaml -> token_secret (only readable at creation, like the CAPMOX token)"
  # Same as above: only the UUID, without the `user@realm!token=` prefix.
  value     = regex("[^=]+$", proxmox_user_token.csi.value)
  sensitive = true
}

output "sonraki_adim" {
  description = "Infrastructure ready; Cluster API creates the cluster"
  value = join(" ", [
    "Terraform creates NO VMs.",
    var.capi_template_vm_id == null
    ? "Next: build the k3s template with make template, set capi_template_vm_id and apply again,"
    : "Template ${var.capi_template_vm_id} is attached to the firewall. Next:",
    "then make cluster (infra/capi/bootstrap.sh).",
    var.firewall_enabled ? "Firewall ENFORCING." : "Firewall rules exist but are NOT ENFORCED (firewall_enabled=false).",
  ])
}
