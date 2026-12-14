# vsix-bundle

A small UBI image that serves an approved set of VS Code extensions (`.vsix`) over HTTP inside the
air-gapped cluster. The Dev Spaces managed Open VSX registry publishes from these URLs. Normally
you run it through `make vsix` / `make vsix-push` from the repo root.

| File | Purpose |
|---|---|
| `extensions.txt` | The approved list: `namespace.name`, or `namespace.name@version` to pin one |
| `scripts/resolve-vsix.py` | Resolves the list against open-vsx.org, downloads the files, checks sha256, writes the manifest (stdlib only) |
| `Containerfile` | `ubi9/ubi-minimal` + `httpd-core` (UBI repos only), port 8080, any UID in group 0 |
| `build.sh` | Resolve → build → smoke test → optional push |

## Standalone use

```bash
VSCODE_ENGINE=1.128.1 ./build.sh                                # local image
PUSH=1 IMAGE=quay.io/<org>/devspaces-vsix-bundle ./build.sh     # also push; writes ../work/vsix-bundle/digest
TARGETS="linux-x64 linux-arm64" ./build.sh                      # mixed-architecture clusters
```

If `VSCODE_ENGINE` is unset, `build.sh` reads it from the Dev Spaces `code-rhel9` image (needs a
`registry.redhat.io` login). Downloads go to `../work/vsix-bundle/` (gitignored), which is also
the build context.

Requirements: `podman`, `python3`, `jq`, `mlr` (Miller), `curl`.

## Output (`/var/www/html/vsix/` in the image)

| File | Contents |
|---|---|
| `*.vsix` | the approved extensions and their dependencies |
| `manifest.csv` | id, version, target, file, sha256, bytes, engine, publisher-verified, reason (`approved`, `dependency-of:<id>`, `pack-of:<id>`), source URL |
| `skipped.csv` | built-in `vscode.*` dependencies and pack members missing from Open VSX |
| `SHA256SUMS` | checksums of every `.vsix` |
| `urls.txt` | in-cluster URLs in publish order, for the `openvsx-server-extensions` ConfigMap. Base URL `http://vsix-files.devspaces-vsix.svc:8080/vsix`; change it with `VSIX_BASE_URL` |

Review `skipped.csv`, and the `reason` and `verified_publisher` columns, before you approve a
bundle.
