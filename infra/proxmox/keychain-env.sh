# Loads Terraform's credentials from the macOS Keychain into TF_VAR_* for this
# shell only — nothing is written to disk or shell history.
#
# Store each value once (you're prompted for it, it isn't echoed):
#   security add-generic-password -a "$USER" -s platform-lab/pve-api-token -w
#   security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-id -w
#   security add-generic-password -a "$USER" -s platform-lab/tailscale-oauth-client-secret -w
#   security add-generic-password -a "$USER" -s platform-lab/tfc-organization -w
#
# The last one is the HCP Terraform organization holding the state (versions.tf, `cloud`); not a
# secret, but kept here so the repo doesn't carry an account name. HCP's own API token is NOT
# here: `terraform login` stores it in ~/.terraform.d/credentials.tfrc.json.
#
# Then, before `make plan` / `make proxmox`:
#   source infra/proxmox/keychain-env.sh
#
# Rotate: `security delete-generic-password -s <name>`, then add again.

_platform_lab_secret() {
  security find-generic-password -a "$USER" -s "$1" -w 2>/dev/null \
    || { echo "not in the Keychain: $1 (add it with add-generic-password)" >&2; return 1; }
}

TF_VAR_pve_api_token="$(_platform_lab_secret platform-lab/pve-api-token)" &&
  TF_VAR_tailscale_oauth_client_id="$(_platform_lab_secret platform-lab/tailscale-oauth-client-id)" &&
  TF_VAR_tailscale_oauth_client_secret="$(_platform_lab_secret platform-lab/tailscale-oauth-client-secret)" &&
  TF_CLOUD_ORGANIZATION="$(_platform_lab_secret platform-lab/tfc-organization)" &&
  export TF_VAR_pve_api_token TF_VAR_tailscale_oauth_client_id TF_VAR_tailscale_oauth_client_secret \
    TF_CLOUD_ORGANIZATION &&
  echo "Terraform credentials loaded into this shell."
_platform_lab_status=$?

unset -f _platform_lab_secret
return "$_platform_lab_status" 2>/dev/null || true
