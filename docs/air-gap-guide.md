# Air-gap guide: extension registry and stacks for OpenShift Dev Spaces

Written for OpenShift Dev Spaces **3.31.5** (head of `stable` in `redhat-operator-index:v4.22`,
December 2026) on OpenShift 4.22, on a cluster with no internet access. The scripts read version
details from the operator bundle, so the same steps work for later releases.

Each statement is marked:
- **[doc]**: in the Dev Spaces 3.31 product documentation.
- **[verified]**: checked in the 3.31.5 bundle or images, or field-tested.
- **[test]**: inferred; check it in your lab (see [Open items](#7-open-items)).

---

## 0. Decisions

| Question | Answer |
|---|---|
| Which extension registry? | The **Operator-managed Open VSX registry**: `CheCluster spec.components.openVSXRegistry.enable: true`. The Operator deploys an Open VSX server and PostgreSQL in `openshift-devspaces`, publishes the `.vsix` URLs listed in the `openvsx-server-extensions` ConfigMap, and serves the registry at `https://<che_host>/openvsx`. [doc: "Enable the managed Open VSX registry"] |
| Support status | It is in the 3.31 docs and not on the 3.31 Technology Preview list. It becomes the default for new installs in 3.32. [doc: "Deprecated features"] |
| Embedded plugin registry? | Deprecated since 3.27, disabled by default from 3.32, **removed in 3.34**. Don't build on it (no `openvsx-sync.json` rebuilds). [doc] |
| Fallback | A **standalone Open VSX** in its own namespace, with `spec.components.pluginRegistry.openVSXURL` pointing at it (section 4.5). [doc: "Deploy from a prebuilt image"] |
| Is a custom registry image needed? | **No.** `devspaces/openvsx-rhel9` and `rhel9/postgresql-15` are relatedImages of the bundle (`RELATED_IMAGE_openvsx`, `RELATED_IMAGE_openvsx_postgres`), so oc-mirror brings them with the operator. [verified] You build only the **set of .vsix files**, served by a small in-cluster HTTP image (`vsix-bundle/`). |
| Red Hat stacks | Since 3.16 there is no devfile registry operand. The getting-started samples ship **inside the dashboard image** as an air-gap set (devfiles plus project zips under `/public/dashboard/devfile-registry/air-gap/`). Only their **container images** need mirroring. [verified; KCS 7131671] |

### Built-in air-gap samples in 3.31.5 [verified]

Ansible, C/C++, .NET, JBoss EAP 8.0, Go, Java Lombok, Node.js Express, PHP, Python, Quarkus REST API.

- Most of them use `registry.redhat.io/devspaces/udi-rhel9:3.31`, referenced **by tag**.
- Ansible uses `ghcr.io/ansible/ansible-devspaces@sha256:…` and .NET uses
  `quay.io/devspaces/dotnet-90@sha256:…`. **Neither is a bundle relatedImage.**

`make inspect` finds these for any version, and `make imageset` adds them to
`additionalImages`.

---

## 1. Connected side: inspect and build

```bash
make inspect DEVSPACES_VERSION=3.31.5
```

`make inspect` writes the following to `work/bundle/<version>/`:
- relatedImages
- the managed Open VSX images
- the che-code VS Code version (1.128.1 in 3.31.5)
- the extracted air-gap samples, and the sample images split into "not in bundle" and "by tag"

### 1.1 Curate extensions

Edit `vsix-bundle/extensions.txt`: one `namespace.name` per line, with `@version` to pin. Record
who approved each entry and when (your change-control system, or an `approvals.csv` beside the
list).

The resolver (`vsix-bundle/scripts/resolve-vsix.py`) enforces:

- **Stable versions only.** open-vsx.org's `latest` is often a nightly (in December 2026:
  `redhat.java` 1.60.x, `redhat.vscode-yaml` 2.1.x). VS Code refuses pre-releases without
  opt-in. [verified]
- **Engine compatibility.** `engines.vscode` must match the che-code version.
- **Platform.** It prefers `linux-x64` builds (for `redhat.java`, that build bundles the JRE)
  and falls back to `universal`. Use `TARGETS="linux-x64 linux-arm64"` for mixed clusters.
- **sha256.** Checked against the `.sha256` published by Open VSX, and again inside the image
  build.
- **Publish order.** Hard dependencies come before the dependent. Open VSX rejects a publish
  with a missing dependency (HTTP 400). [verified] Extension-pack members come after the pack,
  because members can depend on it (`ms-python.debugpy` → `ms-python.python`).
- **Skips.** Built-in `vscode.*` extensions, and pack members missing from Open VSX, are recorded
  in `skipped.csv` (for example, Pylance is not on Open VSX). The MS Marketplace is not
  supported by Dev Spaces. [doc]

### 1.2 Build the .vsix image

```bash
make vsix-push VSIX_IMAGE_REPO=quay.io/<org>/devspaces-vsix-bundle
```

The image is `ubi9/ubi-minimal` + `httpd-core` (UBI repos only, so it is redistributable).
- It listens on 8080, runs as any UID in group 0, and logs to stdout.
- It serves `.vsix` files as `application/vsix` without gzip; gzip-re-encoded downloads fail to
  install. [doc warning in "Pre-install extensions in every workspace"]
- `/vsix/` contains the `.vsix` files, `manifest.csv`, `skipped.csv`, `SHA256SUMS`, and
  `urls.txt` (the in-cluster URLs, in publish order).
- `build.sh` smoke-tests the image: it runs with an arbitrary UID and a read-only root, and
  checks every file's sha256.

Example result (December 2026, sample `extensions.txt`): 12 extensions, 241 MB of `.vsix`, a
384 MB image.

Without a connected registry, `skopeo copy containers-storage:<image> oci-archive:vsix.tar` and
carry the tar separately.

## 2. Mirror with oc-mirror v2

```bash
make imageset OCP_VERSION=4.22         # writes mirror/imageset-config.yaml
make mirror-to-disk MIRROR_DIR=/data/ds-mirror
```

`imageset-config.yaml` contains:

- `operators`: `devspaces` (`stable`, `minVersion` = your version) and `devworkspace-operator`
  (`fast`), both from `redhat-operator-index:v<OCP>`.
- `additionalImages`: the sample images that are not in the bundle, the sample images
  referenced by tag, and the `.vsix` image by digest.
  - Tag references need the tag mirrored. An ImageDigestMirrorSet only redirects digest pulls;
    the tag needs an ImageTagMirrorSet. [test: whether the dashboard rewrites the UDI tag to a
    digest. The CSV has `RELATED_IMAGE_sample_encoded_*` for that tag, which suggests it does.]

The product docs use `prepare-restricted-environment.sh` (opm/skopeo). It still works, but
oc-mirror v2 is the cluster-wide standard and lets one ImageSetConfiguration cover the operator,
samples and extensions. Use one method per cluster, not both.

## 3. Transfer

1. `make mirror-to-disk` writes `SHA256SUMS` next to the `mirror_*.tar` archives and copies
   `imageset-config.yaml` into the mirror directory.
2. Move the whole `MIRROR_DIR` (archives plus `working-dir/`) on approved media.
3. On the disconnected bastion:

   ```bash
   make disk-to-mirror MIRROR_DIR=/data/ds-mirror MIRROR_REGISTRY=<host:port>
   make apply-cluster-resources MIRROR_DIR=/data/ds-mirror   # IDMS, ITMS, CatalogSource
   oc get catalogsource -n openshift-marketplace; oc get mcp  # wait for READY / updated
   ```

4. Updates: bump `DEVSPACES_VERSION` or the `.vsix` tag and re-run. oc-mirror v2 transfers only
   the differences.

## 4. Disconnected side

### 4.1 Install the operator and instance

`deploy/devspaces/subscription.yaml` creates the Namespace and Subscription. Set `source` to the
CatalogSource name from `working-dir/cluster-resources/`. Then create the CheCluster from
`deploy/devspaces/checluster.yaml`.

For an existing instance, run `make enable-openvsx` instead, which applies
`deploy/devspaces/checluster-openvsx-patch.yaml`:

```yaml
spec:
  components:
    openVSXRegistry:
      enable: true            # false DELETES the registry, including the database PVC
      server: {pvc: {claimSize: 10Gi}}    # default 3Gi
      database: {pvc: {claimSize: 2Gi}}   # default 1Gi
      extensionAutoUpdate:
        enable: false         # its CronJob calls open-vsx.org
```

Allow traffic from `openshift-devspaces` to user namespaces (required in the docs'
air-gapped install; see "Restrict network traffic between workspaces").

GitOps: the docs' "Deploy with GitOps in an air-gapped environment" page has an Argo CD
Application layout. Point it at a copy of `deploy/devspaces/`.

### 4.2 Serve the .vsix files in-cluster

```bash
cd deploy/vsix-files && kustomize edit set image devspaces-vsix-bundle=quay.io/<org>/devspaces-vsix-bundle@sha256:<digest> && cd -
make deploy-vsix-files
```

This creates the `devspaces-vsix` namespace and a Deployment (restricted-v2 compatible, read-only
root). It also creates a Service, and a NetworkPolicy that admits only `openshift-devspaces`.
There is **no Route**. The publishing Job uses plain HTTP on the Service DNS name, which avoids
CA-trust problems. The docs don't say that air-gapped ConfigMap URLs must be internal, but they
must be.

### 4.3 Publish

```bash
make publish
```

`scripts/publish-extensions.sh` reads `urls.txt` from the vsix-files pod, checks that the first
URL is reachable from `openshift-devspaces`, and writes the list into the
`openvsx-server-extensions` ConfigMap. The Operator runs a publishing Job on every change. [doc]

- [test] The script uses the ConfigMap's single data key. Set `CM_KEY` if there is more than one.
- [test] Check that the Job publishes in list order. If a dependency fails, re-run
  `make publish` (republishing is idempotent) or publish in two batches.
- Publishing is asynchronous: an extension appears a few seconds after its upload. [verified]

Optional: use your own credentials (all seven keys, labeled
`app.kubernetes.io/part-of=che.eclipse.org`) with `credentialsSecretName`. The Secret must exist
first. [doc] Tokens are stored in the database in plain text, so restrict `oc exec` access to
`openvsx-database`. [verified]

### 4.4 Point developers at it

With the managed registry, leave `pluginRegistry.openVSXURL` unset.
`.status.openVSXURL` reports `https://<che_host>/openvsx`. [test: confirm that workspaces use it
without setting `openVSXURL`. If not, set `pluginRegistry.openVSXURL` to that value.]

### 4.5 Fallback: standalone Open VSX

Use the mirrored `openvsx-rhel9` image with the docs' `openvsx-deployment-no-es.yml`
template in an `openvsx` namespace. Then:

```yaml
spec:
  components:
    pluginRegistry:
      openVSXURL: "http://openvsx-server.openvsx.svc:8080/openvsx"
```

Field notes from running `openvsx-rhel9` standalone: [verified]

- The Red Hat image serves under the **`/openvsx` context path**. The docs' internal URL example
  omits it; keep whichever form returns JSON from `/api/-/search`.
- When you create the publisher token with SQL, set `personal_access_token.notified = true`.
  With `false`, as in the docs' INSERT, the API returned HTTP 500.
- Mount the extension PVC at the `storage.local.directory` from `application.yml`. A mismatched
  mount loses all extensions on restart (KCS 7136235).
- Clients that call a route signed by the ingress CA need that CA. For Node.js-based tools,
  `NODE_EXTRA_CA_CERTS` works and `SSL_CERT_FILE` alone does not.

### 4.6 Stacks

- **Built-in samples:** they work once their images are mirrored.
  - EAP 8.0 also references a GitHub repository and icon. [test: whether it starts offline
    from the bundled zip]
  - Ansible: the docs also allow `.ansible.com` and Galaxy through a proxy. That isn't
    possible fully offline, so Galaxy installs will fail unless you mirror the collections.
    [doc: "Enable the Ansible sample in a restricted environment"]
- **Your own stacks:**
  1. Mirror the repositories into an internal Git server.
  2. Change each devfile's images to mirrored digests.
  3. Publish them with `deploy/samples/getting-started-samples.yaml`. [doc: "Customize the
     dashboard samples for your team"]

  The "sample cards disappear" regression in 3.30.0 is fixed in 3.30.1 (KCS 7147994).
- Optional: run Image Puller with the UDI and sample images for faster first starts.

## 5. Verification

```bash
make verify            # EXPECTED=<n> to override the expected extension count
```

`make verify` checks that:
- both CSVs are `Succeeded` and the CheCluster is `Active`
- `.status.openVSXURL` is set
- the Open VSX server, database and vsix-files pods are ready
- the search API count is at least the number of extensions in the manifest
- open-vsx.org is unreachable from `openshift-devspaces`
- no auto-update CronJob exists

Also check by hand:
- Start each built-in sample from the dashboard and confirm there's no `ImagePullBackOff`.
- In a workspace, install `redhat.java` and an extension with dependencies from the Extensions
  view.
- Delete the openvsx-server pod, then re-run `make verify` to confirm PVC persistence.

## 6. Day 2

- **Add or update extensions:** edit `extensions.txt` → `make vsix-push imageset
  mirror-to-disk` → transfer → `make disk-to-mirror`. Then update the vsix-files image digest →
  `make deploy-vsix-files publish`. Remove versions with the Open VSX admin API ("Delete
  extensions from the managed Open VSX registry").
- **Dev Spaces upgrades:** bump `DEVSPACES_VERSION` and re-run everything from `make inspect`.
  The bundle brings the matching `openvsx-rhel9`. Earlier upgrades broke Open VSX storage
  (KCS 7136235, 7145741), so read the release notes first.
- **Backup:** back up the database and server PVCs. `openVSXRegistry.enable: false` deletes them,
  including the database PVC. [doc/CRD]
- **Before 3.34:** make sure nothing still depends on `openVSXURL: ""` (the embedded registry).
  The 3.31 docs' GitOps air-gap example still sets it.

## 7. Open items

Test these in a lab before production:

1. Whether the managed publishing Job accepts plain `http://` internal URLs, and its ordering and
   retry behavior. Also whether its downloader handles `@` in platform-specific filenames
   (`redhat.java-1.59.0@linux-x64.vsix`).
2. Whether workspaces pick up `.status.openVSXURL` without `pluginRegistry.openVSXURL`.
3. Whether the UDI tag in the sample devfiles is rewritten to a digest (if so, the tag mirror is
   unnecessary).
4. Whether the EAP sample starts with GitHub unreachable.

## References (Dev Spaces 3.31 documentation titles)

- Enable / Disable the managed Open VSX registry
- Configure custom credentials for the managed Open VSX registry
- Customize the Open VSX server configuration
- Delete extensions from the managed Open VSX registry
- Deploy a private extension registry; Deploy from a prebuilt image; Build a custom extension
  registry from source; Restrict the extension registry to internal traffic
- Use an alternative extension registry
- Deploy in an air-gapped environment; Deploy with GitOps in an air-gapped environment; Upgrade
  in an air-gapped environment
- Enable the Ansible sample in a restricted environment
- Customize the dashboard samples for your team
- Deprecated features (3.31)
- OpenShift Container Platform 4.22: Disconnected environments (oc-mirror plugin v2)
- KCS 7131671, 7136235, 7145741, 7147994
