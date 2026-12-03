terraform {
  # Same minor locally and in CI (.github/workflows/terraform.yml, checks.yml).
  required_version = "~> 1.14"

  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "~> 5.28"
    }
    # Tunnel secrets: 32 random bytes, generated once and kept in state.
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }

  # State is a LOCAL file (terraform.tfstate, gitignored): HCP Terraform isn't set up for this
  # repo yet (ADR-0024: "the move to HCP is not done yet"). The state holds the two tunnel secrets in
  # plain text, so: never `git add -f` it, and move it to HCP together with infra/proxmox's state
  # (add a `cloud { workspaces { name = "platform-lab-cloudflare" } }` block here, Execution mode
  # Local, then `terraform init -migrate-state`).
}
