# Loads Terraform's Cloudflare credentials from the macOS Keychain into TF_VAR_* for this shell
# only — nothing is written to disk or shell history.
#
# Store each value once (you're prompted for it, it isn't echoed):
#   security add-generic-password -a "$USER" -s platform-lab/cloudflare-api-token -w
#   security add-generic-password -a "$USER" -s platform-lab/cloudflare-account-id -w
#   security add-generic-password -a "$USER" -s platform-lab/cloudflare-zone-id -w
#
# The token's permissions are listed in providers.tf.
#
# Then, before `make cloudflare-plan` / `make cloudflare`:
#   source infra/cloudflare/keychain-env.sh
#
# Rotate: `security delete-generic-password -s <name>`, then add again.

_platform_lab_secret() {
  security find-generic-password -a "$USER" -s "$1" -w 2>/dev/null \
    || { echo "not in the Keychain: $1 (add it with add-generic-password)" >&2; return 1; }
}

TF_VAR_cloudflare_api_token="$(_platform_lab_secret platform-lab/cloudflare-api-token)" &&
  TF_VAR_cloudflare_account_id="$(_platform_lab_secret platform-lab/cloudflare-account-id)" &&
  TF_VAR_cloudflare_zone_id="$(_platform_lab_secret platform-lab/cloudflare-zone-id)" &&
  export TF_VAR_cloudflare_api_token TF_VAR_cloudflare_account_id TF_VAR_cloudflare_zone_id &&
  echo "Cloudflare credentials loaded into this shell."
_platform_lab_status=$?

unset -f _platform_lab_secret
return "$_platform_lab_status" 2>/dev/null || true
