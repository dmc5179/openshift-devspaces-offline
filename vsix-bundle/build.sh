#!/usr/bin/env bash
# Build the devspaces-vsix-bundle image from extensions.txt.
#
#   ./build.sh                       resolve, download, build, smoke-test
#   PUSH=1 IMAGE=quay.io/myorg/devspaces-vsix-bundle ./build.sh   ... and push
#
# Steps:
#   1. Read the VS Code engine version from the Dev Spaces che-code image
#      (or take VSCODE_ENGINE from the environment).
#   2. Resolve and download the approved extensions (scripts/resolve-vsix.py).
#   3. Generate urls.txt for the openvsx-server-extensions ConfigMap.
#   4. podman build, with the resolver output dir as the build context.
#   5. Smoke test: run the image, fetch every file, compare sha256.
#   6. Optionally push and print the digest for imageset-config.yaml.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIST="${LIST:-$HERE/extensions.txt}"
WORK="${WORK:-$HERE/../work/vsix-bundle}"          # untrusted downloads live here, not next to scripts
DATE="${BUNDLE_DATE:-$(date +%Y%m%d)}"
IMAGE="${IMAGE:-localhost/devspaces-vsix-bundle}"
TAG="${TAG:-$DATE}"
TARGETS="${TARGETS:-linux-x64}"                    # space-separated, e.g. "linux-x64 linux-arm64"
DEVSPACES_VERSION="${DEVSPACES_VERSION:-3.31}"
# Dev Spaces 3.31.5 che-code image (from the operator bundle relatedImages)
CODE_IMAGE="${CODE_IMAGE:-registry.redhat.io/devspaces/code-rhel9@sha256:87fe6099896977d069b3027b93652f65047ced02ec8bf98c7e6c7b4a403a6225}"
# In-cluster URL the publishing Job will use (deploy/vsix-files Service)
VSIX_BASE_URL="${VSIX_BASE_URL:-http://vsix-files.devspaces-vsix.svc:8080/vsix}"

log() { printf '\n==> %s\n' "$*"; }

# 1. VS Code engine version of che-code
if [[ -z "${VSCODE_ENGINE:-}" ]]; then
  log "Reading VS Code version from $CODE_IMAGE"
  podman pull -q "$CODE_IMAGE" >/dev/null
  cid=$(podman create "$CODE_IMAGE")
  trap 'podman rm -f "$cid" >/dev/null 2>&1 || true' EXIT
  VSCODE_ENGINE=$(podman cp "$cid:/checode-linux-libc/ubi9/product.json" - | tar -xO | jq -r .version)
  podman rm -f "$cid" >/dev/null; trap - EXIT
fi
echo "VS Code engine: $VSCODE_ENGINE"

# 2. Resolve and download
log "Resolving $LIST for targets: $TARGETS"
mkdir -p "$WORK"
target_args=(); for t in $TARGETS; do target_args+=(--target "$t"); done
python3 -I "$HERE/scripts/resolve-vsix.py" --list "$LIST" --out "$WORK" \
  --engine "$VSCODE_ENGINE" "${target_args[@]}"

# 3. ConfigMap URL list, in manifest (dependency) order
mlr --icsv --onidx --ofs ' ' put -q 'print "'"$VSIX_BASE_URL"'/" . $file' "$WORK/manifest.csv" > "$WORK/urls.txt"
echo "$(wc -l < "$WORK/urls.txt") URLs -> $WORK/urls.txt"

# 4. Build (set permissions here: a chmod inside the image would duplicate the layer)
chmod -R u=rwX,go=rX "$WORK"
log "Building $IMAGE:$TAG"
podman build --pull=newer -f "$HERE/Containerfile" -t "$IMAGE:$TAG" \
  --build-arg BUNDLE_DATE="$DATE" \
  --build-arg DEVSPACES_VERSION="$DEVSPACES_VERSION" \
  --build-arg VSCODE_ENGINE="$VSCODE_ENGINE" \
  "$WORK"

# 5. Smoke test
log "Smoke test"
port=$(( 18080 + RANDOM % 1000 ))
# Arbitrary non-root UID in group 0, as the OpenShift restricted-v2 SCC assigns
ctr=$(podman run -d --rm --user 54321:0 --read-only --tmpfs /tmp --tmpfs /run/httpd \
  -p "127.0.0.1:$port:8080" "$IMAGE:$TAG")
trap 'podman stop -t 2 "$ctr" >/dev/null 2>&1 || true' EXIT
for _ in $(seq 1 30); do curl -sf "http://127.0.0.1:$port/vsix/manifest.csv" >/dev/null && break; sleep 1; done
fail=0
while read -r sum path; do
  got=$(curl -sf "http://127.0.0.1:$port/$path" | sha256sum | cut -d' ' -f1)
  if [[ "$got" != "$sum" ]]; then echo "FAIL $path"; fail=1; fi
done < "$WORK/SHA256SUMS"
enc=$(curl -sI -H 'Accept-Encoding: gzip' "http://127.0.0.1:$port/$(head -1 "$WORK/SHA256SUMS" | awk '{print $2}')" | tr -d '\r' | awk -F': ' 'tolower($1)=="content-encoding"{print $2}')
[[ -z "$enc" ]] || { echo "FAIL: .vsix served with Content-Encoding: $enc"; fail=1; }
podman stop -t 2 "$ctr" >/dev/null; trap - EXIT
[[ $fail -eq 0 ]] || { echo "Smoke test failed"; exit 1; }
echo "All $(wc -l < "$WORK/SHA256SUMS") files served intact, no gzip re-encoding"

# 6. Push (optional)
if [[ "${PUSH:-0}" == "1" ]]; then
  log "Pushing $IMAGE:$TAG"
  podman push --digestfile "$WORK/digest" "$IMAGE:$TAG"
  echo "Add to imageset-config.yaml additionalImages:"
  echo "  - name: $IMAGE@$(cat "$WORK/digest")"
fi

log "Done"
mlr --icsv --opprint cut -f id,version,target,reason,bytes "$WORK/manifest.csv"
du -sh "$WORK/vsix" | awk '{print "Bundle size: " $1}'
podman image inspect "$IMAGE:$TAG" --format 'Image size: {{.Size}} bytes'
