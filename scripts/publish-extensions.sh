#!/usr/bin/env bash
# Load the .vsix URL list from the in-cluster vsix-files server into the
# openvsx-server-extensions ConfigMap. The Dev Spaces Operator runs a
# publishing Job whenever that ConfigMap changes.
#
#   scripts/publish-extensions.sh            # uses urls.txt served by deploy/vsix-files
#   URLS_FILE=work/vsix-bundle/urls.txt scripts/publish-extensions.sh
#
# Environment:
#   DS_NAMESPACE   Dev Spaces namespace (default openshift-devspaces)
#   VSIX_NAMESPACE vsix-files namespace (default devspaces-vsix)
#   CM_KEY         ConfigMap data key; default: the single existing key
set -euo pipefail

DS_NAMESPACE="${DS_NAMESPACE:-openshift-devspaces}"
VSIX_NAMESPACE="${VSIX_NAMESPACE:-devspaces-vsix}"
CM=openvsx-server-extensions

if [[ -n "${URLS_FILE:-}" ]]; then
  urls=$(cat "$URLS_FILE")
else
  urls=$(oc -n "$VSIX_NAMESPACE" exec deploy/vsix-files -- cat /var/www/html/vsix/urls.txt)
fi
count=$(printf '%s\n' "$urls" | grep -c .)
echo "$count extension URLs (publish order: dependencies first)"

oc -n "$DS_NAMESPACE" get configmap "$CM" >/dev/null 2>&1 || {
  echo "ConfigMap $CM not found in $DS_NAMESPACE. Enable the managed Open VSX registry first:" >&2
  echo "  oc patch checluster devspaces -n $DS_NAMESPACE --type merge --patch-file deploy/devspaces/checluster-openvsx-patch.yaml" >&2
  exit 1
}

if [[ -z "${CM_KEY:-}" ]]; then
  mapfile -t keys < <(oc -n "$DS_NAMESPACE" get configmap "$CM" -o json | jq -r '.data // {} | keys[]')
  if [[ ${#keys[@]} -ne 1 ]]; then
    echo "ConfigMap $CM has ${#keys[@]} data keys (${keys[*]:-none}); set CM_KEY" >&2
    exit 1
  fi
  CM_KEY="${keys[0]}"
fi

# Each URL is fetched by the publishing Job, so check they resolve in-cluster first
first=$(printf '%s\n' "$urls" | head -1)
if ! oc -n "$DS_NAMESPACE" run vsix-url-check --rm -i --restart=Never --quiet \
      --image="$(oc -n "$DS_NAMESPACE" get deploy openvsx-server -o jsonpath='{.spec.template.spec.containers[0].image}')" \
      --command -- wget -q --spider -T 15 "$first" 2>/dev/null; then
  echo "WARN: could not fetch $first from $DS_NAMESPACE (check the NetworkPolicy and Service); continuing" >&2
fi

patch=$(jq -n --arg k "$CM_KEY" --arg v "$urls"$'\n' '{data: {($k): $v}}')
oc -n "$DS_NAMESPACE" patch configmap "$CM" --type merge -p "$patch"
echo "Updated ${CM}[${CM_KEY}]. Watch the publishing Job:"
echo "  oc -n $DS_NAMESPACE get jobs -w"
