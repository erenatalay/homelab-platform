#!/usr/bin/env bash
# Protects `main` with a repository ruleset kept in Git (.github/rulesets/main.json) — ADR-0024.
#
#   make github-ruleset          create or update the ruleset
#   make github-ruleset CHECK=1  show what would be sent, change nothing
#
# What the ruleset enforces on the default branch:
#   - changes arrive through a pull request (no direct push, no force-push, no deletion)
#   - `checks / security` and `checks / verify-manifests` (pr.yml → checks.yml) must be green.
#     Not the per-service test jobs: their names follow the service list, which changes.
#     Not terraform.yml: it runs only when infra changes, and a required check that never runs
#     blocks every other PR forever. Its result is still on the PR for review.
#   - 0 approvals: a single maintainer can't approve their own PR. Raise it when a second person joins.
#
# Bypass: the GitHub Actions app (id 15368). ci.yml pushes the version bump of dev/test straight to
# main with GITHUB_TOKEN; without the bypass every release would fail at `git push`. The price: any
# workflow given `contents: write` can push to main — keep that permission on ci.yml's release job only.
#
# Rulesets on a PRIVATE repository need GitHub Pro/Team; on the free plan the API answers 403.
set -euo pipefail
cd "$(dirname "$0")/.."
FILE=.github/rulesets/main.json

command -v gh >/dev/null || { echo "ERROR: gh not installed (brew install gh, then gh auth login)" >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "ERROR: gh is not logged in: gh auth login" >&2; exit 1; }

repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
name=$(jq -r .name "$FILE")
id=$(gh api "repos/$repo/rulesets" --jq ".[] | select(.name==\"$name\") | .id" 2>/dev/null || true)

echo "repo:     $repo"
echo "ruleset:  $name (${id:-new})"
if [ -n "${CHECK:-}" ]; then jq . "$FILE"; exit 0; fi

if [ -n "$id" ]; then
  gh api -X PUT "repos/$repo/rulesets/$id" --input "$FILE" >/dev/null
else
  gh api -X POST "repos/$repo/rulesets" --input "$FILE" >/dev/null || {
    echo "ERROR: could not create the ruleset. On 403: rulesets on a private repo need GitHub Pro/Team." >&2; exit 1; }
fi
echo "done: main now changes only through PRs. Try: git push origin main → it must be rejected."
