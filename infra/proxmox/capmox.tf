# ----------------------------------------------------------------------------
# CAPMOX's Proxmox identity — with least privilege
#
# VMs are now created by Cluster API (CAPMOX), not Terraform: adding and
# removing nodes and cluster-autoscaler's scaling are its job (infra/capi/).
# Terraform's job here is to create an identity that gives CAPMOX only the
# permissions it needs.
#
# Granting `Administrator` would be easy. We don't, because this token lives
# INSIDE the cluster as a Secret: if a compromised pod could read it, with
# Administrator it could delete EVERY VM on the hypervisor. With the
# permissions below it can only touch VMs in the `capi` pool.
#
# Table from CAPMOX's own least-privilege docs (docs/advanced-setups.md):
#   /                   Sys.Audit               no propagate
#   /nodes              Sys.Audit               propagate
#   /pool/capi          PVEVMAdmin              no propagate   cluster VMs
#   /pool/templates     PVETemplateUser         no propagate   cloning only
#   /sdn/zones/<z>/<v>  PVESDNUser              no propagate   attach to VNet
#   /storage/<disk>     Datastore.AllocateSpace no propagate   create disks
#   /storage/local      PVEDatastoreAdmin       no propagate   cloud-init ISO
# ----------------------------------------------------------------------------

resource "proxmox_virtual_environment_role" "capmox_audit" {
  role_id    = "CAPMOX-Audit"
  privileges = ["Sys.Audit"]
}

resource "proxmox_virtual_environment_role" "capmox_allocate" {
  role_id    = "CAPMOX-AllocateSpace"
  privileges = ["Datastore.AllocateSpace"]
}

# Pool for cluster VMs. `pool: capi` in the CAPMOX machine template puts VMs
# here (infra/capi/cluster.yaml). It has no permission on any VM outside the
# pool — the Proxmox host itself, or other VMs you create later.
resource "proxmox_virtual_environment_pool" "capi" {
  pool_id = "capi"
  comment = "Cluster VMs managed by Cluster API"
}

# Pool for templates to clone. The k3s template is added by `make template`
# (or by hand):
#   pvesh set /pools/templates -vms <template_vm_id>
resource "proxmox_virtual_environment_pool" "templates" {
  pool_id = "templates"
  comment = "Templates CAPMOX may clone"
}

resource "proxmox_virtual_environment_user" "capmox" {
  user_id = "capmox@pve"
  comment = "Cluster API Proxmox provider - managed by Terraform"
  enabled = true
}

# privileges_separation = false: the token inherits the user's ACLs.
# With true, the same ACLs would have to be written a second time for the token.
resource "proxmox_user_token" "capmox" {
  user_id               = proxmox_virtual_environment_user.capmox.user_id
  token_name            = "capi"
  comment               = "clusterctl + CAPMOX"
  privileges_separation = false
}

locals {
  capmox_acls = {
    root      = { path = "/", role = proxmox_virtual_environment_role.capmox_audit.role_id, propagate = false }
    nodes     = { path = "/nodes", role = proxmox_virtual_environment_role.capmox_audit.role_id, propagate = true }
    pool_capi = { path = "/pool/${proxmox_virtual_environment_pool.capi.pool_id}", role = "PVEVMAdmin", propagate = false }
    pool_tpl  = { path = "/pool/${proxmox_virtual_environment_pool.templates.pool_id}", role = "PVETemplateUser", propagate = false }
    sdn       = { path = "/sdn/zones/${var.sdn_zone}/${var.sdn_vnet}", role = "PVESDNUser", propagate = false }
    disk      = { path = "/storage/${var.node_datastore}", role = proxmox_virtual_environment_role.capmox_allocate.role_id, propagate = false }
    iso       = { path = "/storage/local", role = "PVEDatastoreAdmin", propagate = false }
  }
}

resource "proxmox_acl" "capmox" {
  for_each = local.capmox_acls

  user_id   = proxmox_virtual_environment_user.capmox.user_id
  path      = each.value.path
  role_id   = each.value.role
  propagate = each.value.propagate
}
