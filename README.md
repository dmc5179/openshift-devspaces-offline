# openshift-devspaces-offline

A repeatable way to run **Red Hat OpenShift Dev Spaces** on a fully air-gapped OpenShift cluster.
It sets up two things:

- **A private VS Code extension registry.** It uses the Operator-managed Open VSX registry
  (`CheCluster spec.components.openVSXRegistry`), which replaces the deprecated embedded plugin
  registry. That registry is removed in Dev Spaces 3.34.
- **The Red Hat getting-started stacks (samples).** These are built into the Dev Spaces
  dashboard and work offline once their images are mirrored.

Everything moves across the air gap with **oc-mirror v2**: the operator, the sample images, and
the curated extensions, which are packaged as a small UBI image.

Written and tested against Dev Spaces 3.31.5 on OpenShift 4.22. Versions and image lists come
from the operator bundle at run time, so later releases need only a variable change.

```
 connected side                                     │  disconnected side
                                                    │
 make inspect   ─ bundle relatedImages, VS Code     │
                  version, air-gap sample images    │
 make vsix-push ─ extensions.txt → resolve → .vsix  │
                  → UBI httpd image → push          │
 make imageset  ─ mirror/imageset-config.yaml       │
 make mirror-to-disk ─ oc-mirror → archives ════════╪═▶ make disk-to-mirror  ─ archives → mirror registry
                                                    │   make apply-cluster-resources ─ IDMS/ITMS/CatalogSource
                                                    │   (install Dev Spaces from the mirrored catalog)
                                                    │   make enable-openvsx  ─ managed Open VSX + PostgreSQL
                                                    │   make deploy-vsix-files ─ in-cluster .vsix server
                                                    │   make publish         ─ URLs → openvsx-server-extensions
                                                    │   make verify          ─ acceptance checks
```

## Quick start

Connected bastion (needs `oc`, `oc-mirror` v2, `podman`, `skopeo`, `jq`, `yq` v4, `mlr`, `python3`,
and a `registry.redhat.io` login):

```bash
make inspect   DEVSPACES_VERSION=3.31.5
$EDITOR vsix-bundle/extensions.txt                    # your approved extensions; pin with @version for reproducible builds
make vsix-push VSIX_IMAGE_REPO=quay.io/<org>/devspaces-vsix-bundle
make imageset  OCP_VERSION=4.22 VSIX_IMAGE_REPO=quay.io/<org>/devspaces-vsix-bundle
make mirror-to-disk MIRROR_DIR=/data/ds-mirror
```

Carry `/data/ds-mirror` across the gap. Then, on the disconnected bastion, with an `oc` session
on the target cluster:

```bash
make disk-to-mirror MIRROR_DIR=/data/ds-mirror MIRROR_REGISTRY=<host:port>
make apply-cluster-resources MIRROR_DIR=/data/ds-mirror
oc apply -f deploy/devspaces/subscription.yaml        # set spec.source to the mirrored CatalogSource
oc apply -f deploy/devspaces/checluster.yaml          # or `make enable-openvsx` for an existing instance
(cd deploy/vsix-files && kustomize edit set image devspaces-vsix-bundle=quay.io/<org>/devspaces-vsix-bundle@sha256:<digest>)
make deploy-vsix-files publish verify
```

`make help` lists all targets and variables.

## Layout

| Path | What |
|---|---|
| `docs/air-gap-guide.md` | The full guide: decisions, each phase, verification, day-2 work, open items |
| `scripts/inspect-bundle.sh` | Reads relatedImages, the managed Open VSX images, the che-code VS Code version, and the air-gap samples and their images from the Dev Spaces bundle |
| `scripts/gen-imageset.sh` | Writes `mirror/imageset-config.yaml` from the inspection output |
| `vsix-bundle/` | Approved extension list, resolver, Containerfile and build script for the `.vsix` image |
| `deploy/vsix-files/` | Kustomize: namespace, Deployment, Service and NetworkPolicy for the in-cluster `.vsix` server |
| `deploy/devspaces/` | Subscription, CheCluster, and a CheCluster patch that enables the managed Open VSX registry |
| `deploy/samples/` | Example `getting-started-samples` ConfigMap for your own stacks |
| `scripts/publish-extensions.sh` | Loads the URL list into the `openvsx-server-extensions` ConfigMap |
| `scripts/verify.sh` | Acceptance checks on the disconnected cluster |
| `scripts/scrub-check.sh` | gitleaks plus pattern scan; run `make scrub` before committing |

## Key findings

- **The managed Open VSX images come with the operator.** `openvsx-rhel9` and `postgresql-15`
  are relatedImages of the Dev Spaces bundle, so you don't need a custom registry image.
- **Air-gapped ConfigMap URLs must be internal.** The managed registry publishes from URLs in a
  ConfigMap, so in an air-gapped cluster those URLs have to point at something inside it. That
  is what `vsix-bundle/` and `deploy/vsix-files/` provide; the docs don't say so.
- **Two sample images aren't in the bundle.** The Ansible and .NET samples use images from
  `ghcr.io` and `quay.io` that aren't relatedImages. The other samples reference the UDI
  **by tag**. `make inspect` finds both cases.
- **open-vsx.org's "latest" is often a pre-release.** The resolver picks the newest stable,
  engine-compatible version. It orders dependencies before dependents and pack members after
  their pack.
- **Keep `extensionAutoUpdate` off.** Its CronJob needs open-vsx.org.

See `docs/air-gap-guide.md` section 7 for what still needs lab testing.

## Disclaimer

This is not an official Red Hat project, and it doesn't change what Red Hat supports. Follow the
OpenShift Dev Spaces product documentation for supported procedures. Extensions from open-vsx.org
are third-party software; review them under your organization's policy before approval.

## License

Apache License 2.0. See [LICENSE](LICENSE).
