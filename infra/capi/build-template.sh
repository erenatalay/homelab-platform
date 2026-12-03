#!/usr/bin/env bash
# Builds the k3s VM template that Cluster API clones — in one command.
#
#   make template
#
# What it does, all of it ON THE PROXMOX HOST (over SSH), nothing on the Mac:
#   1. downloads the Ubuntu 24.04 cloud image (already has cloud-init, which CAPMOX uses)
#   2. downloads k3s $K3S_VERSION: binary, install script, air-gap image bundle; checks sha256
#   3. bakes them into the image with virt-customize, plus qemu-guest-agent
#   4. imports the disk as VM $TEMPLATE_ID and turns it into a template
#
# Why bake k3s into the template (air-gapped install, ADR-0014): a node the autoscaler opens
# under load must join FAST and get EXACTLY the version the cluster expects. Without this
# every new VM would `curl | sh` the installer and pull ~200 MB of images from the internet
# before it could take a pod — slower, and it fails whenever GitHub/Docker Hub do.
#
# Compared to the kubeadm era this replaces image-builder + Packer + Ansible + a 3.4 GB ISO
# (15-30 min, Mac on the home Wi-Fi). Now: ~2-3 minutes, from anywhere on the tailnet.
#
# Needs: Tailscale up (SSH to the Proxmox host uses Tailscale SSH) and `make proxmox` done.
# Safe to re-run: it stops if the template exists.
set -euo pipefail
cd "$(dirname "$0")"
# shellcheck source=versions.env
. ./versions.env
REPO_ROOT="$(cd ../.. && pwd)"

PVE_SSH="${PVE_SSH:-root@pve}"
# The SSD (local-lvm), the same storage the clones land on (cluster.yaml). etcd fsyncs on every
# write; a template cloned onto the HDD put the control plane into an I/O-wait storm (ADR-0015).
DISK_STORAGE="${DISK_STORAGE:-local-lvm}"
# Clones copy the NIC, and Proxmox then demands SDN.Use on its bridge: CAPMOX only has that on
# the cluster VNet (infra/proxmox/network.tf), so the template's NIC must already be on it —
# a template left on vmbr0 makes every clone fail with 403.
CLUSTER_BRIDGE="${CLUSTER_BRIDGE:-k8s}"
# Download cache on the Proxmox host; a rebuild for the same version downloads nothing.
CACHE="/root/.cache/platform-lab/k3s-template"

step() { printf '\n==> %s\n' "$*"; }
pve() { ssh -o LogLevel=ERROR "$PVE_SSH" "export LC_ALL=C.UTF-8; set -e; $*"; }

step "Connecting to Proxmox ($PVE_SSH)"
pve true

if pve "qm config $TEMPLATE_ID" 2>/dev/null | grep -q '^template: 1'; then
  echo "Template $TEMPLATE_ID already exists; to rebuild it, delete it first: ssh $PVE_SSH qm destroy $TEMPLATE_ID --purge"
  exit 0
fi
if pve "qm status $TEMPLATE_ID" >/dev/null 2>&1; then
  echo "VM $TEMPLATE_ID exists but is not a template. Not continuing without deleting it: ssh $PVE_SSH qm destroy $TEMPLATE_ID --purge"
  exit 1
fi

step "virt-customize (libguestfs-tools) Proxmox'ta"
# The only package this script installs on the host. Debian's own package, no third-party repo.
#
# `apt-get update` is allowed to FAIL: a Proxmox host without a subscription still has the
# enterprise repositories enabled, which answer 401 and make `update` exit 100 even though
# Debian's own lists were refreshed fine. The install below is the real test — if the package
# can't be found, THAT fails with a clear message. The host's repository config is not touched
# (it's the host's, not this script's to change).
pve "command -v virt-customize >/dev/null || {
  apt-get update -qq || echo 'WARNING: apt-get update failed for some repos (without a subscription the enterprise repos return 401); continuing with the Debian repos' >&2
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq libguestfs-tools \
    || { echo 'could not install libguestfs-tools: are the Debian repos reachable? (apt-cache policy libguestfs-tools)' >&2; exit 1; }
}"

step "Downloads (k3s $K3S_VERSION, Ubuntu cloud image)"
# GitHub release URLs need the `+` of the version encoded.
REL="https://github.com/k3s-io/k3s/releases/download/${K3S_VERSION/+/%2B}"
pve "mkdir -p $CACHE/$K3S_VERSION && cd $CACHE/$K3S_VERSION
  for f in k3s k3s-airgap-images-amd64.tar.zst sha256sum-amd64.txt; do
    if [ ! -s \$f ]; then curl -fsSL --retry 3 -o \$f.part '$REL/'\$f; mv \$f.part \$f; fi
  done
  grep -E ' (k3s|k3s-airgap-images-amd64.tar.zst)\$' sha256sum-amd64.txt | sha256sum -c -
  # The installer at the SAME tag as the binary, not get.k3s.io's moving latest.
  [ -s install.sh ] || curl -fsSL -o install.sh 'https://raw.githubusercontent.com/k3s-io/k3s/$K3S_VERSION/install.sh'
  cd $CACHE && curl -fsSL --retry 3 -z ubuntu.img -o ubuntu.img '$UBUNTU_IMAGE_URL'"

step "Preparing the image (qemu-guest-agent + k3s, air-gapped)"
# Paths are the ones cluster-api-k3s expects with `airGapped: true`
# (installer at /opt/install.sh, images under agent/images where k3s imports them at start).
pve "cp $CACHE/ubuntu.img $CACHE/work.img
  virt-customize -a $CACHE/work.img -q \
    --install qemu-guest-agent \
    --upload $CACHE/$K3S_VERSION/k3s:/usr/local/bin/k3s --chmod 0755:/usr/local/bin/k3s \
    --mkdir /var/lib/rancher/k3s/agent/images \
    --upload $CACHE/$K3S_VERSION/k3s-airgap-images-amd64.tar.zst:/var/lib/rancher/k3s/agent/images/k3s-airgap-images-amd64.tar.zst \
    --upload $CACHE/$K3S_VERSION/install.sh:/opt/install.sh --chmod 0755:/opt/install.sh \
    --write /etc/platform-lab-k3s-version:$K3S_VERSION \
    --run-command 'cloud-init clean --logs --seed' \
    --truncate /etc/machine-id"
# machine-id is emptied so every clone generates its own: identical IDs give identical DHCP
# client IDs and systemd-networkd MACs, and two nodes then fight over one address.

step "Creating VM $TEMPLATE_ID"
# cpu host: the default kvm64 hides SSE4.2/AVX; Go binaries (k3s, etcd) and several images
# run noticeably slower or refuse to start. Clones inherit it.
# serial console: cloud images log to ttyS0; without it `qm terminal` shows nothing.
pve "qm create $TEMPLATE_ID --name k3s-${K3S_VERSION//+/-} --ostype l26 \
    --memory 1024 --cores 1 --cpu host --agent enabled=1 \
    --scsihw virtio-scsi-single --net0 virtio,bridge=$CLUSTER_BRIDGE \
    --serial0 socket --vga serial0
  qm importdisk $TEMPLATE_ID $CACHE/work.img $DISK_STORAGE --format raw >/dev/null
  qm set $TEMPLATE_ID --scsi0 $DISK_STORAGE:vm-$TEMPLATE_ID-disk-0,discard=on,iothread=1 --boot order=scsi0 >/dev/null
  qm template $TEMPLATE_ID
  rm -f $CACHE/work.img"

# The `templates` pool (created by Terraform) is what CAPMOX may clone from.
pve "pvesh set /pools/templates -vms $TEMPLATE_ID" >/dev/null 2>&1 \
  || echo "WARNING: could not add the template to the 'templates' pool (did make proxmox finish?): ssh $PVE_SSH pvesh set /pools/templates -vms $TEMPLATE_ID"

# Attach the firewall group to the template on the next `make plan && make proxmox`.
if ! grep -q '^capi_template_vm_id' "$REPO_ROOT/infra/proxmox/terraform.tfvars"; then
  echo "capi_template_vm_id = $TEMPLATE_ID" >> "$REPO_ROOT/infra/proxmox/terraform.tfvars"
fi

echo
echo "✓ Template $TEMPLATE_ID ready (k3s $K3S_VERSION). Next: make cluster"
