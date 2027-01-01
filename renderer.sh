#!/usr/bin/env bash

#
# This script helps following the Rendered Manifests Pattern.
# Instead of relying on 3rd-party Helm charts repositories, they will be needed only for fetching the newer versions of the charts.
# After each execution, a new manifest.readonly.yaml in a corresponding app folder under flux/base/ will be created.
#
#
# ! If one is needed, ensure that you have created "values-base.yaml" inside the application folder under flux/base/.
# ! The "values-base.yaml" should contain a minimal set of value that configures the result of rendering.
# ! Use Flux+Kustomize for everything else in env-specific overlays.
# ! Please note that "manifest.readonly.yaml" should never be manually edited as it will be overwritten during the next script execution.
# ! The script ignores CRDs if they present in charts (mostly infrastructural ones). You have to get them separately and install as a part of infrastructure.
#
# Run from the repository root. "install" mode requires jq.
#

set -euo pipefail

INVOKED_COMMAND="$0 $*"
CHARTS_FILE="./renderer.json"

usage() {
  cat <<EOF
Usage:
  $0 --chart NAME \\
     --repo-name NAME \\
     --repo URL \\
     --version VERSION \\
     --folder NAME \\
     --namespace NAMESPACE \\
     --is-infrastructure BOOL

Required flags:
  --chart              Helm chart name (e.g. traefik)
  --repo-name          Helm chart repository name
  --repo               Helm chart repository URL
  --version            Chart version (pinned)
  --folder             A name of a folder the manifest will be put into (.../base/<folder>)
  --namespace          Kubernetes namespace
  --is-infrastructure  Should be installed either in "apps/base" or "infrastructure/base"

------------

Or:
  $0 install (no flags)
     Re-renders every chart in ${CHARTS_FILE} whose version differs
     from the one in its manifest.readonly.yaml

Available flags:
  --force CHART_NAME   Force re-render a specific chart to reflect changes from values-base.yaml, even if there's no difference in version

EOF
  exit 1
}

manifest_path() { # folder, is_infrastructure
  local type="apps"
  if [[ "$2" == true ]]; then type="infrastructure"; fi
  printf './flux/%s/base/%s' "$type" "$1"
}

install_all() {
  command -v jq >/dev/null || { echo "jq is required" >&2; exit 1; }

  # Read everything first, so that invalid input fails before any rendering.
  local entries
  entries=$(jq -r '
    .charts[]
    | [.chart, .repo_name, .repo_url, .chart_version, .folder, .namespace,
       (.is_infrastructure // "false")]
    | map(if . == null or . == "" then error("chart entry has a missing field") else tostring end)
    | @tsv' "$CHARTS_FILE")

  local chart repo_name repo version folder namespace infra manifest current
  while IFS=$'\t' read -r chart repo_name repo version folder namespace infra; do
    [[ -n "$chart" ]] || continue

    if [[ "$1" == "--force" && "$2" != "$chart" ]]; then
      continue
    fi

    full_path=$(manifest_path "$folder" "$infra")

    # create a new folder with default files if not exists yet
    if [[ ! -e $full_path ]]; then
      mkdir $full_path
      touch $full_path/values-base.yaml
      cat > $full_path/kustomization.yaml << "EOF"
---
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - manifest.readonly.yaml
EOF
    elif [[ ! -d $full_path ]]; then
        echo "$full_path already exists or it's not a directory" 1>&2
    fi

    manifest=$full_path/manifest.readonly.yaml
    values_file=$full_path/values-base.yaml
    current=""
    if [[ -f "$manifest" ]]; then
      current=$(sed -n '2s/^# Chart version: //p' "$manifest")
    fi

    if [[ "$current" == "$version" ]]; then
      echo "Up to date: ${folder} (${version})"

      if [[ "$1" != "--force" ]]; then
        continue
      fi
    fi

    if [[ -f "${values_file}" ]]; then
      HELM_ARGS+=(--values "${values_file}")
    fi

    echo "Updating ${folder}: ${current:-none} to ${version}"
    "$BASH" "$0" --chart "$chart" --repo-name "$repo_name" --repo "$repo" \
      --version "$version" --folder "$folder" --namespace "$namespace" \
      --is-infrastructure "$infra" </dev/null

  done <<< "$entries"
}

if [[ "${1:-}" == "install" ]]; then
  [[ $# -eq 1 || $# -eq 3 ]] || usage
  install_all "${2:-}" "${3:-}"
  exit 0
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --chart)             CHART_NAME="$2";        shift 2 ;;
    --repo-name)         REPO_NAME="$2";         shift 2 ;;
    --repo)              CHART_REPO="$2";        shift 2 ;;
    --version)           CHART_VERSION="$2";     shift 2 ;;
    --folder)            FOLDER="$2";            shift 2 ;;
    --namespace)         NAMESPACE="$2";         shift 2 ;;
    --is-infrastructure) IS_INFRASTRUCTURE="$2"; shift 2 ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      ;;
  esac
done

: "${REPO_NAME:?Missing --repo-name}"
: "${CHART_NAME:?Missing --chart}"
: "${CHART_REPO:?Missing --repo}"
: "${CHART_VERSION:?Missing --version}"
: "${FOLDER:?Missing --folder}"
: "${NAMESPACE:?Missing --namespace}"
: "${IS_INFRASTRUCTURE:?Missing --is-infrastructure}"

OUTPUT_FILE=$(manifest_path "$FOLDER" "$IS_INFRASTRUCTURE")/manifest.readonly.yaml
VALUES_FILE="$(dirname "$OUTPUT_FILE")/values-base.yaml"
TEMP_FILE=$(mktemp)

cleanup() {
  rm -f "${TEMP_FILE}"
  helm repo remove "${REPO_NAME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

helm repo add "${REPO_NAME}" "${CHART_REPO}" --force-update >/dev/null
helm repo update "${REPO_NAME}" >/dev/null

echo "Rendering ${CHART_NAME}@${CHART_VERSION} → ${OUTPUT_FILE}"

HELM_ARGS=(
  template "${FOLDER}" "${REPO_NAME}/${CHART_NAME}"
  --version "${CHART_VERSION}"
  --namespace "${NAMESPACE}"
  --skip-crds
)
if [[ -f "${VALUES_FILE}" ]]; then
  HELM_ARGS+=(--values "${VALUES_FILE}")
fi

# Render into a temp file, so a failed render leaves the old manifest intact.
{
  printf '# Generated with Renderer.sh at %s\n' "$(date "+%Y-%m-%dT%H:%M:%S%z")"
  printf '# Chart version: %s\n' "$CHART_VERSION"
  printf '# Repo name: %s\n' "$REPO_NAME"
  printf '# Repo: %s\n' "$CHART_REPO"
  printf '# Chart name: %s\n' "$CHART_NAME"
  printf '# \n'
  printf '# Executed command: %s\n' "$INVOKED_COMMAND"
  helm "${HELM_ARGS[@]}"
} > "$TEMP_FILE"

chmod 644 "$TEMP_FILE"
mv "$TEMP_FILE" "$OUTPUT_FILE"

echo "[DONE] Saved."