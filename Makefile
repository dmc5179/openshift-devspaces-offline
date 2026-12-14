# Repeatable build of an air-gapped OpenShift Dev Spaces extension registry and
# stacks. Run `make help` for the targets. Override any variable on the command
# line, e.g. `make all DEVSPACES_VERSION=3.31.5 OCP_VERSION=4.22 VSIX_IMAGE_REPO=quay.io/myorg/devspaces-vsix-bundle`.

DEVSPACES_VERSION ?= 3.31.5
OCP_VERSION       ?= 4.22
VSIX_IMAGE_REPO   ?= localhost/devspaces-vsix-bundle
VSIX_TAG          ?= $(shell date +%Y%m%d)
TARGETS           ?= linux-x64
MIRROR_DIR        ?= $(CURDIR)/work/mirror
MIRROR_REGISTRY   ?= registry.example.internal:5000
DS_NAMESPACE      ?= openshift-devspaces

BUNDLE_DIR := work/bundle/$(DEVSPACES_VERSION)
VSIX_DIGEST_FILE := work/vsix-bundle/digest
VSIX_IMAGE = $(VSIX_IMAGE_REPO)$(if $(wildcard $(VSIX_DIGEST_FILE)),@$(shell cat $(VSIX_DIGEST_FILE)),:$(VSIX_TAG))

.PHONY: help all inspect vsix vsix-push imageset mirror-to-disk disk-to-mirror \
        apply-cluster-resources deploy-vsix-files enable-openvsx publish verify lint scrub clean

help: ## Show targets
	@awk 'BEGIN{FS=":.*## "} /^[a-z-]+:.*## /{printf "  %-24s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---- connected side -------------------------------------------------------

all: inspect vsix-push imageset ## Connected side: inspect bundle, build+push vsix image, write imageset-config

inspect: ## Read relatedImages, VS Code version and air-gap sample images from the Dev Spaces bundle
	scripts/inspect-bundle.sh $(DEVSPACES_VERSION)

vsix: $(BUNDLE_DIR)/vscode-engine ## Resolve extensions.txt, build and smoke-test the vsix image
	VSCODE_ENGINE=$$(cat $(BUNDLE_DIR)/vscode-engine) IMAGE=$(VSIX_IMAGE_REPO) TAG=$(VSIX_TAG) \
	  TARGETS="$(TARGETS)" DEVSPACES_VERSION=$(DEVSPACES_VERSION) vsix-bundle/build.sh

vsix-push: $(BUNDLE_DIR)/vscode-engine ## Same as vsix, then push and record the digest
	VSCODE_ENGINE=$$(cat $(BUNDLE_DIR)/vscode-engine) IMAGE=$(VSIX_IMAGE_REPO) TAG=$(VSIX_TAG) \
	  TARGETS="$(TARGETS)" DEVSPACES_VERSION=$(DEVSPACES_VERSION) PUSH=1 vsix-bundle/build.sh

$(BUNDLE_DIR)/vscode-engine:
	scripts/inspect-bundle.sh $(DEVSPACES_VERSION)

imageset: ## Generate mirror/imageset-config.yaml (oc-mirror v2)
	DEVSPACES_VERSION=$(DEVSPACES_VERSION) OCP_VERSION=$(OCP_VERSION) VSIX_IMAGE=$(VSIX_IMAGE) \
	  scripts/gen-imageset.sh

mirror-to-disk: ## oc-mirror: registries -> $(MIRROR_DIR) (carry this directory across the gap)
	oc mirror -c mirror/imageset-config.yaml file://$(MIRROR_DIR) --v2
	cp mirror/imageset-config.yaml $(MIRROR_DIR)/
	cd $(MIRROR_DIR) && find . -maxdepth 1 -name '*.tar' -exec sha256sum {} + > SHA256SUMS

# ---- disconnected side ----------------------------------------------------

disk-to-mirror: ## oc-mirror: $(MIRROR_DIR) -> $(MIRROR_REGISTRY)
	cd $(MIRROR_DIR) && sha256sum -c SHA256SUMS
	oc mirror -c $(MIRROR_DIR)/imageset-config.yaml --from file://$(MIRROR_DIR) docker://$(MIRROR_REGISTRY) --v2

apply-cluster-resources: ## Apply the IDMS/ITMS/CatalogSource that oc-mirror generated
	oc apply -f $(MIRROR_DIR)/working-dir/cluster-resources/

deploy-vsix-files: ## Deploy the in-cluster .vsix server (set the image in deploy/vsix-files/kustomization.yaml)
	oc apply -k deploy/vsix-files
	oc -n devspaces-vsix rollout status deploy/vsix-files --timeout=300s

enable-openvsx: ## Enable the Operator-managed Open VSX registry on the CheCluster
	oc patch checluster devspaces -n $(DS_NAMESPACE) --type merge --patch-file deploy/devspaces/checluster-openvsx-patch.yaml
	oc -n $(DS_NAMESPACE) wait --for=condition=Available deploy/openvsx-server --timeout=600s

publish: ## Load the vsix URL list into the openvsx-server-extensions ConfigMap
	DS_NAMESPACE=$(DS_NAMESPACE) scripts/publish-extensions.sh

verify: ## Acceptance checks on the disconnected cluster
	DS_NAMESPACE=$(DS_NAMESPACE) scripts/verify.sh

# ---- repo hygiene ---------------------------------------------------------

lint: ## yamllint + shellcheck (if installed) + python syntax
	yamllint -d "{extends: default, rules: {line-length: disable}}" deploy mirror
	@if command -v shellcheck >/dev/null; then shellcheck -S warning scripts/*.sh vsix-bundle/build.sh; else echo "shellcheck not installed, skipped"; fi
	python3 -I -m py_compile vsix-bundle/scripts/resolve-vsix.py

scrub: ## Secret/PII scan of the working tree before committing
	scripts/scrub-check.sh

clean: ## Remove work/ (downloads, bundle extracts, mirror archives)
	rm -rf work
