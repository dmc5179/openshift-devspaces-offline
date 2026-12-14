#!/usr/bin/env bash
# Inspect an OpenShift Dev Spaces operator bundle and its images, and record
# everything later steps need to mirror Dev Spaces into an air-gapped cluster.
#
#   scripts/inspect-bundle.sh [DEVSPACES_VERSION]     # e.g. 3.31.5 (default: $DEVSPACES_VERSION)
#
# Writes to work/bundle/<version>/:
#   related-images.txt      every relatedImage in the CSV (mirrored automatically by oc-mirror)
#   openvsx-images.txt      the managed Open VSX server + PostgreSQL images
#   vscode-engine           VS Code version of the che-code editor (for extension compatibility)
#   airgap-samples/         built-in getting-started samples from the dashboard image
#   sample-images.txt       images referenced by those samples
#   extra-images.txt        sample images NOT covered by the bundle -> oc-mirror additionalImages
#   tag-images.txt          sample images referenced by tag -> also mirrored by tag (ImageTagMirrorSet)
#
# Requires: podman (logged in to registry.redhat.io), skopeo, yq (mikefarah v4), jq.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-${DEVSPACES_VERSION:?set DEVSPACES_VERSION or pass a version, e.g. 3.31.5}}"
BUNDLE_IMAGE="${BUNDLE_IMAGE:-registry.redhat.io/devspaces/devspaces-operator-bundle:${VERSION}}"
OUT="$ROOT/work/bundle/$VERSION"
mkdir -p "$OUT"
log() { printf '==> %s\n' "$*"; }

# 1. Extract the bundle manifests (the bundle is a scratch image of YAML files)
log "Extracting $BUNDLE_IMAGE"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
skopeo copy -q "docker://$BUNDLE_IMAGE" "dir:$tmp/img"
mkdir -p "$tmp/fs"
for layer in $(jq -r '.layers[].digest | sub("sha256:"; "")' "$tmp/img/manifest.json"); do
  tar -xf "$tmp/img/$layer" -C "$tmp/fs" 2>/dev/null || tar -xzf "$tmp/img/$layer" -C "$tmp/fs"
done
CSV=$(grep -l "^kind: ClusterServiceVersion" "$tmp"/fs/manifests/*.yaml | head -1 || true)
[[ -f "$CSV" ]] || { echo "no CSV found in bundle" >&2; exit 1; }
cp "$CSV" "$OUT/csv.yaml"

yq -r '.spec.relatedImages[].image' "$CSV" | sort -u > "$OUT/related-images.txt"
echo "$(wc -l < "$OUT/related-images.txt") relatedImages"

env_image() {
  yq -r ".spec.install.spec.deployments[0].spec.template.spec.containers[0].env[] | select(.name == \"$1\") | .value" "$CSV"
}
{ env_image RELATED_IMAGE_openvsx; env_image RELATED_IMAGE_openvsx_postgres; } | sed '/^$/d' > "$OUT/openvsx-images.txt"
if [[ -s "$OUT/openvsx-images.txt" ]]; then
  echo "Managed Open VSX images (in bundle):"; sed 's/^/  /' "$OUT/openvsx-images.txt"
else
  echo "WARN: this bundle has no RELATED_IMAGE_openvsx; the managed Open VSX registry may not exist in $VERSION" >&2
fi

pick() { grep -m1 -E "$1" "$OUT/related-images.txt" || true; }
CODE_IMAGE=$(pick '/devspaces/code-rhel[0-9]+@')
DASHBOARD_IMAGE=$(pick '/devspaces/dashboard-rhel[0-9]+@')

# 2. VS Code engine version of che-code
log "Reading VS Code version from $CODE_IMAGE"
podman pull -q "$CODE_IMAGE" >/dev/null
cid=$(podman create "$CODE_IMAGE")
pj=$(podman export "$cid" | tar -t | grep -m1 -E 'checode-linux-libc/ubi9/product\.json$' || true)
[[ -n "$pj" ]] || pj=$(podman export "$cid" | tar -t | grep -m1 -E 'checode.*/product\.json$')
podman cp "$cid:/$pj" - | tar -xO | jq -r .version > "$OUT/vscode-engine"
podman rm -f "$cid" >/dev/null
echo "VS Code engine: $(cat "$OUT/vscode-engine")"

# 3. Built-in air-gap samples from the dashboard image
log "Extracting air-gap samples from $DASHBOARD_IMAGE"
podman pull -q "$DASHBOARD_IMAGE" >/dev/null
cid=$(podman create "$DASHBOARD_IMAGE")
rm -rf "$OUT/airgap-samples"
podman cp "$cid:/public/dashboard/devfile-registry/air-gap" "$OUT/airgap-samples"
podman rm -f "$cid" >/dev/null
jq -r '.[].displayName' "$OUT/airgap-samples/index.json" | sed 's/^/  sample: /'

# Images referenced by the sample devfiles (any component with an image field)
for f in "$OUT"/airgap-samples/*-devfile.yaml; do
  yq -r '.. | select(tag == "!!map" and has("image")) | .image' "$f"
done | sed 's/^ *//' | sort -u > "$OUT/sample-images.txt"

# Images the bundle does not already mirror. Compare by repository+digest; tag
# references to bundle repositories are covered by digest but need a tag mirror.
: > "$OUT/extra-images.txt"; : > "$OUT/tag-images.txt"
while read -r img; do
  repo="${img%@*}"; repo="${repo%:*}"
  if [[ "$img" == *@sha256:* ]]; then
    grep -qxF "$img" "$OUT/related-images.txt" || echo "$img" >> "$OUT/extra-images.txt"
  elif grep -q "^${repo}@" "$OUT/related-images.txt"; then
    echo "$img" >> "$OUT/tag-images.txt"
  else
    echo "$img" >> "$OUT/extra-images.txt"
  fi
done < "$OUT/sample-images.txt"

echo "Sample images not in the bundle (additionalImages):"; sed 's/^/  /' "$OUT/extra-images.txt"
echo "Sample images referenced by tag (mirror the tag too):"; sed 's/^/  /' "$OUT/tag-images.txt"
log "Wrote $OUT"
