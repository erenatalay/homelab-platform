terraform {
  # Same minor locally and in CI (.github/workflows/terraform.yml, checks.yml).
  required_version = "~> 1.14"

  required_providers {
    # bpg/proxmox — the maintained one of Proxmox's two Terraform providers.
    # (Telmate/proxmox has lagged for a long time; it lacks SDN and firewall resources.)
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.114"
    }
    # The tailnet is in code too: subnet route APPROVAL, device key expiry and ACL.
    # Approving routes by hand is the number one "it works but I can't reach
    # it" trap in this setup — leaving it to Terraform removes it entirely.
    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.29"
    }
  }

  # State lives in HCP Terraform (ADR-0019): encrypted at rest, locked during every plan/apply,
  # every version kept and restorable. The state holds the CAPMOX and CSI Proxmox tokens; a
  # laptop file was one lost disk or one stray `git add -f` away from losing or leaking them.
  #
  # EXECUTION MODE MUST BE "Local" (workspace → Settings → General). Proxmox is reachable only
  # over the tailnet, so plans run on this machine and only the state goes to HCP. In Remote mode
  # every plan fails to reach the Proxmox API.
  #
  # The organization comes from TF_CLOUD_ORGANIZATION (keychain-env.sh), so the name of your
  # account isn't baked into the repo. CI runs `init -backend=false`, which skips this block.
  cloud {
    workspaces {
      name = "platform-lab-proxmox"
    }
  }
}
