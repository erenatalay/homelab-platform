# ----------------------------------------------------------------------------
# Proxmox CSI's identity — its own user and token, like CAPMOX
#
# The CSI driver (platform/storage/) turns PVCs into Proxmox disks and attaches
# them to node VMs. Its token lives INSIDE the cluster as a Secret, so it gets
# only disk permissions: it can attach/detach and allocate volumes, but it can't
# create, start or delete VMs, and it can't touch users or the network.
#
# Privileges are the ones the plugin documents (proxmox-csi-plugin README).
# ----------------------------------------------------------------------------
resource "proxmox_virtual_environment_role" "csi" {
  role_id = "CSI"
  privileges = [
    "VM.Audit",
    "VM.Config.Disk",
    "Datastore.Allocate",
    "Datastore.AllocateSpace",
    "Datastore.Audit",
  ]
}

resource "proxmox_virtual_environment_user" "csi" {
  user_id = "kubernetes-csi@pve"
  comment = "Proxmox CSI plugin - managed by Terraform"
  enabled = true
}

resource "proxmox_user_token" "csi" {
  user_id               = proxmox_virtual_environment_user.csi.user_id
  token_name            = "csi"
  comment               = "platform/storage (proxmox-csi-plugin)"
  privileges_separation = false
}

resource "proxmox_acl" "csi" {
  user_id   = proxmox_virtual_environment_user.csi.user_id
  path      = "/"
  role_id   = proxmox_virtual_environment_role.csi.role_id
  propagate = true
}
