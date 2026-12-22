#!/usr/bin/env bash
# Lists which image each web app and function app in a subscription is running, as 'acrRepository=tag' lines,
# for scripts/sbom-apply-records.sh --tag <env> --list. Read-only. Run it logged in to the environment's tenant: for
# preprod and prod that is the DEFRA tenant, which can't reach the dev storage account, hence two scripts.
#
# Usage: scripts/sbom-list-deployed.sh [--subscription NAME] > prod.txt
# Notes (apps not running a container image, or two apps running different tags of one repository) go to stderr.
set -euo pipefail

subscription=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) subscription=(--subscription "$2"); shift 2 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

for tool in az jq; do command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 2; }; done

apps=$(jq -s 'add' \
  <(az webapp list "${subscription[@]}" --query '[].{name:name, image:siteConfig.linuxFxVersion}' -o json --only-show-errors) \
  <(az functionapp list "${subscription[@]}" --query '[].{name:name, image:siteConfig.linuxFxVersion}' -o json --only-show-errors))

# linuxFxVersion is 'DOCKER|<registry>.azurecr.io/<repository>:<tag>'
jq -r '.[] | select((.image // "") | test("^DOCKER\\|[^/]+\\.azurecr\\.io/[^:]+:.+$") | not)
  | "note: \(.name) is not running an ACR image (\(.image // "none"))"' <<<"$apps" >&2

deployed=$(jq -r '[.[] | (.image // "") | capture("^DOCKER\\|[^/]+\\.azurecr\\.io/(?<repo>[^:]+):(?<tag>.+)$")?
  | "\(.repo)=\(.tag)"] | unique | .[]' <<<"$apps")

# SbomTags holds one version per repository per environment, so flag repositories running more than one tag.
cut -d= -f1 <<<"$deployed" | sort | uniq -d | while read -r repo; do
  [[ -n "$repo" ]] && echo "note: ${repo} runs more than one tag ($(grep "^${repo}=" <<<"$deployed" | cut -d= -f2 | paste -sd, -)); the last listed is recorded" >&2
done

[[ -z "$deployed" ]] || echo "$deployed"
