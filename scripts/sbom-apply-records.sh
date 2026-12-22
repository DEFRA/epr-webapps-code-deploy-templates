#!/usr/bin/env bash
# Records which image version each tag (latest, dev4, tst, preprod, prod) points at, for SBOM search,
# making the image's SBOM first if it has none. Records are applied in order, so the last one for a
# repository and tag wins. See docs/sbom.md.
#
# For each record:
#   1. Find the image in the dev ACR by its tag, and the build tag (<branch>-<BuildNumber>) on the same
#      digest that its SBOM is stored under: sboms/<repository>/<build tag>/sbom.json.gz.
#   2. If no SBOM is stored, scan the image in the registry with Trivy and upload one.
#   3. Write the SbomTags row and, if the record names a team, the SbomServices row.
#
# Usage:
#   scripts/sbom-apply-records.sh [options] --records FILE     # from scripts/sbom-collect-records.sh
#   scripts/sbom-apply-records.sh [options] --tag prod --list FILE
#       # 'repository=image tag' lines, from scripts/sbom-list-deployed.sh, to backfill what runs now
#
# Options:
#   --auth-mode login|key  login (default): the signed-in identity needs Storage Blob and Table Data Contributor.
#                          key: fetches the account key with your az login, which needs rights to list keys.
#   --storage-account NAME (default devrwdinfsa1401)    --registry NAME (default devrwdinfac1401)
#   --trivy-image IMAGE    --dry-run: read only; print what would be scanned and written
#
# Needs az (signed in, with pull access to the registry), jq, and docker for scans. Exits non-zero only if
# there were records and none of them could be recorded.
set -euo pipefail

account='devrwdinfsa1401'
registry='devrwdinfac1401'
trivy_image='aquasec/trivy:0.77.0@sha256:6c905f47039ccead7e05e9c452b9a880e02d5a410d7eb6b70fa71fd9f7f54a36'
auth_mode='login'
records_file=''
list_tag=''
list_file=''
dry_run=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --records) records_file="$2"; shift 2 ;;
    --tag) list_tag="$2"; shift 2 ;;
    --list) list_file="$2"; shift 2 ;;
    --auth-mode) auth_mode="$2"; shift 2 ;;
    --storage-account) account="$2"; shift 2 ;;
    --registry) registry="$2"; shift 2 ;;
    --trivy-image) trivy_image="$2"; shift 2 ;;
    --dry-run) dry_run=true; shift ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

for tool in az jq; do command -v "$tool" >/dev/null || { echo "error: $tool is required" >&2; exit 2; }; done
[[ "$auth_mode" == login || "$auth_mode" == key ]] || { echo "error: --auth-mode is login or key" >&2; exit 2; }

# Records as tab-separated lines: <unix time> <tag> <repository> <image tag> <team or ->
if [[ -n "$records_file" ]]; then
  records=$(grep -v '^[[:space:]]*$' "$records_file" || true)
elif [[ -n "$list_tag" && -n "$list_file" ]]; then
  now=$(date -u +%s)
  records=$(grep -E '^[^=#[:space:]]+=[^[:space:]]+$' "$list_file" \
    | awk -F= -v t="$list_tag" -v at="$now" '{ printf "%s\t%s\t%s\t%s\t-\n", at, t, $1, $2 }' || true)
else
  echo "error: give --records FILE, or --tag TAG with --list FILE" >&2
  exit 2
fi

in_pipeline() { [[ -n "${TF_BUILD:-}" ]]; }
warn() { if in_pipeline; then echo "##vso[task.logissue type=warning;]$*"; else echo "warning: $*" >&2; fi; }

if [[ "$auth_mode" == key ]]; then
  AZURE_STORAGE_KEY=$(az storage account keys list --account-name "$account" --query '[0].value' -o tsv --only-show-errors)
  export AZURE_STORAGE_KEY
fi
storage=(--auth-mode "$auth_mode" --account-name "$account" --only-show-errors)

blob_name() { echo "$1/$2/sbom.json.gz"; }
sbom_stored() {
  [[ $(az storage blob exists "${storage[@]}" --container-name sboms --name "$(blob_name "$1" "$2")" \
    --query exists -o tsv) == 'true' ]]
}

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
chmod 777 "$work_dir"
acr_token=''

# Scans repository@digest from the registry and uploads its SBOM as <repository>/<version>.
scan_and_upload() {
  local repository="$1" version="$2" digest="$3" label source_repo git_sha
  if [[ -z "$acr_token" ]]; then
    acr_token=$(az acr login --name "$registry" --expose-token --query accessToken -o tsv --only-show-errors)
  fi
  rm -f "$work_dir/sbom.json" "$work_dir/sbom.json.gz"
  TRIVY_USERNAME='00000000-0000-0000-0000-000000000000' TRIVY_PASSWORD="$acr_token" \
    docker run --rm -e TRIVY_USERNAME -e TRIVY_PASSWORD -v "$work_dir":/sbom "$trivy_image" \
      image --quiet --image-src remote --format cyclonedx --output /sbom/sbom.json \
      "${registry}.azurecr.io/${repository}@${digest}" || return 1
  # Docker@2 labels the image with the repo and commit it was built from, and Trivy records the labels.
  label() {
    jq -r --arg n "aquasecurity:trivy:Labels:$1" \
      '[.metadata.component.properties[]? | select(.name == $n) | .value] | first // "unknown"' "$work_dir/sbom.json"
  }
  source_repo=$(label com.azure.dev.image.build.repository.name)
  git_sha=$(label com.azure.dev.image.build.sourceversion)
  gzip -9 -f "$work_dir/sbom.json"
  az storage blob upload "${storage[@]}" --container-name sboms --name "$(blob_name "$repository" "$version")" \
    --file "$work_dir/sbom.json.gz" --content-type application/gzip --overwrite true -o none \
    --metadata "repo=${source_repo}" "gitSha=${git_sha}" "buildNumber=${version##*-}" "digest=${digest}" "source=recorder"
}

recorded=0 failed=0
while IFS=$'\t' read -r -u 3 at tag repository image_tag team; do
  [[ -n "$repository" ]] || continue
  tag=$(tr '[:upper:]' '[:lower:]' <<<"$tag")

  # 1. The image, and the build tag its SBOM is stored under.
  digest=$(az acr manifest show-metadata --registry "$registry" --name "${repository}:${image_tag}" \
    --query digest -o tsv --only-show-errors 2>/dev/null || true)
  if [[ -z "$digest" ]]; then
    warn "${repository}:${image_tag} (${tag}) is not in ${registry}: not recorded."
    failed=$((failed + 1)); continue
  fi
  build_tags=$(az acr manifest show-metadata --registry "$registry" --name "${repository}@${digest}" \
    --query 'tags[]' -o tsv --only-show-errors | grep -E -- '-[0-9]{8}\.[0-9]+$' || true)
  candidates=$( { grep -E -- '-[0-9]{8}\.[0-9]+$' <<<"$image_tag" || true; echo "$build_tags"; } | awk 'NF && !seen[$0]++')
  version=''
  for candidate in $candidates; do
    if sbom_stored "$repository" "$candidate"; then version="$candidate"; break; fi
  done

  # 2. No SBOM yet: make one.
  if [[ -z "$version" ]]; then
    version=$(head -1 <<<"$candidates")
    version="${version:-$image_tag}"
    if [[ "$dry_run" == true ]]; then
      echo "would scan ${repository}@${digest} and store it as ${version}"
    else
      echo "scanning ${repository}@${digest} for ${version}"
      if ! scan_and_upload "$repository" "$version" "$digest"; then
        warn "Trivy couldn't scan ${repository}@${digest} (${tag}): not recorded."
        failed=$((failed + 1)); continue
      fi
    fi
  fi

  # 3. What runs where, and who owns it.
  echo "${tag}: ${repository} = ${version}$([[ "$image_tag" != "$version" ]] && echo " (deployed as ${image_tag})")"
  if [[ "$dry_run" != true ]]; then
    az storage entity insert "${storage[@]}" --table-name SbomTags --if-exists replace -o none \
      --entity "PartitionKey=${tag}" "RowKey=${repository}" "version=${version}" "deployedTag=${image_tag}" \
               "digest=${digest}" "recordedAt=$(date -u -d "@${at}" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$at" +%Y-%m-%dT%H:%M:%SZ)"
  fi
  if [[ -n "$team" && "$team" != '-' ]]; then
    source_repo=$(az storage blob metadata show "${storage[@]}" --container-name sboms \
      --name "$(blob_name "$repository" "$version")" --query repo -o tsv 2>/dev/null || true)
    echo "  owner: ${team} (${source_repo:-source repo unknown})"
    if [[ "$dry_run" != true ]]; then
      az storage entity insert "${storage[@]}" --table-name SbomServices --if-exists replace -o none \
        --entity "PartitionKey=service" "RowKey=${repository}" "repo=${source_repo:-unknown}" "team=${team}"
    fi
  fi
  recorded=$((recorded + 1))
done 3<<<"$records"

echo "recorded: ${recorded}, not recorded: ${failed}$([[ "$dry_run" == true ]] && echo ' (dry run: nothing written)')"
if (( failed > 0 && recorded == 0 )); then exit 1; fi
