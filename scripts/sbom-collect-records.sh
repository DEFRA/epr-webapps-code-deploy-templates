#!/usr/bin/env bash
# Collects the SBOM records that templates/sbom-record.yaml noted on pipeline runs, and prints the ones
# made in the last N days, oldest first, one per line, tab-separated:
#
#   <unix time>  <tag>  <ACR repository>  <image tag>  <team, or ->
#
# for scripts/sbom-apply-records.sh. Run by pipelines/sbom-recorder.yaml, which gives it the job's
# access token; reads pipeline runs in the recorder's own Azure DevOps project.
#
# Usage: SYSTEM_ACCESSTOKEN=... scripts/sbom-collect-records.sh [--since-days N]
#        scripts/sbom-collect-records.sh [--since-days N] --builds-json FILE   # a saved builds API response
set -euo pipefail

since_days=3
builds_json=''
while [[ $# -gt 0 ]]; do
  case "$1" in
    --since-days) since_days="$2"; shift 2 ;;
    --builds-json) builds_json="$2"; shift 2 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[[ "$since_days" =~ ^[0-9]+$ ]] || { echo "error: --since-days must be a whole number" >&2; exit 2; }

since=$(( $(date -u +%s) - since_days * 86400 ))

# Prints each run's tags from a builds API response.
tags() { jq -r '.value[].tags[]?' "$@"; }

# Runs that record a deploy can be queued long before it happens (waiting for approval), so this looks at
# runs queued up to 30 days earlier, and keeps the records by when they were made.
fetch_tags() {
  : "${SYSTEM_ACCESSTOKEN:?SYSTEM_ACCESSTOKEN is not set}"
  : "${SYSTEM_COLLECTIONURI:?SYSTEM_COLLECTIONURI is not set}"
  : "${SYSTEM_TEAMPROJECTID:?SYSTEM_TEAMPROJECTID is not set}"
  local queued_after continuation='' headers body url
  queued_after=$(date -u -d "@$(( since - 30 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -r "$(( since - 30 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)
  headers=$(mktemp)
  trap 'rm -f "$headers"' RETURN
  while :; do
    url="${SYSTEM_COLLECTIONURI%/}/${SYSTEM_TEAMPROJECTID}/_apis/build/builds?tagFilters=sbom-record"
    url+="&minTime=${queued_after}&queryOrder=queueTimeDescending&\$top=1000&api-version=7.1"
    [[ -z "$continuation" ]] || url+="&continuationToken=${continuation}"
    body=$(curl -sS --fail-with-body -D "$headers" -H "Authorization: Bearer ${SYSTEM_ACCESSTOKEN}" "$url")
    tags <<<"$body"
    continuation=$(grep -i '^x-ms-continuationtoken:' "$headers" | cut -d' ' -f2 | tr -d '\r' || true)
    [[ -n "$continuation" ]] || break
  done
}

if [[ -n "$builds_json" ]]; then tags "$builds_json"; else fetch_tags; fi \
  | jq -rR --argjson since "$since" '
      select(startswith("sbom;"))
      | (split(";")[1:] | map(capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): .v}) | add) as $r
      | select($r.tag and $r.repo and $r.image and ($r.at // "" | test("^[0-9]+$")))
      | select(($r.at | tonumber) >= $since)
      | [$r.at, $r.tag, $r.repo, $r.image, ($r.team // "-")] | @tsv' \
  | sort -t$'\t' -k1,1n -k2 | uniq
