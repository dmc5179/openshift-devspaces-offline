#!/usr/bin/env bash
# Acceptance checks for an air-gapped Dev Spaces with the managed Open VSX
# registry. Exits non-zero if any check fails.
#
#   scripts/verify.sh
#   EXPECTED=12 scripts/verify.sh     # expected number of published extensions
set -uo pipefail

NS="${DS_NAMESPACE:-openshift-devspaces}"
VSIX_NS="${VSIX_NAMESPACE:-devspaces-vsix}"
fail=0
ok()  { printf '  PASS  %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }

echo "Operators"
for p in devspaces devworkspace-operator; do
  phase=$(oc get csv -A -o json | jq -r --arg p "$p" '[.items[] | select(.metadata.name | startswith($p + "operator") or startswith($p + "."))][0].status.phase // "missing"')
  [[ "$phase" == "Succeeded" ]] && ok "$p CSV Succeeded" || bad "$p CSV $phase"
done

echo "CheCluster"
phase=$(oc get checluster devspaces -n "$NS" -o jsonpath='{.status.chePhase}' 2>/dev/null)
[[ "$phase" == "Active" ]] && ok "chePhase Active" || bad "chePhase '${phase:-missing}'"
url=$(oc get checluster devspaces -n "$NS" -o jsonpath='{.status.openVSXURL}' 2>/dev/null)
[[ -n "$url" ]] && ok "status.openVSXURL $url" || bad "status.openVSXURL empty"
auto=$(oc get checluster devspaces -n "$NS" -o jsonpath='{.spec.components.openVSXRegistry.extensionAutoUpdate.enable}' 2>/dev/null)
[[ "$auto" != "true" ]] && ok "extensionAutoUpdate off" || bad "extensionAutoUpdate is on (needs open-vsx.org)"

echo "Open VSX pods"
for c in openvsx-server openvsx-database; do
  r=$(oc get pods -n "$NS" -l "app.kubernetes.io/component=$c" -o jsonpath='{.items[*].status.containerStatuses[*].ready}')
  [[ "$r" == *true* && "$r" != *false* ]] && ok "$c ready" || bad "$c not ready ('$r')"
done
r=$(oc get pods -n "$VSIX_NS" -l app=vsix-files -o jsonpath='{.items[*].status.containerStatuses[*].ready}' 2>/dev/null)
[[ "$r" == *true* ]] && ok "vsix-files ready" || bad "vsix-files not ready"

echo "Registry content"
if [[ -n "$url" ]]; then
  json=$(curl -sk --max-time 30 "${url%/}/api/-/search?size=200" || true)
  total=$(jq -r '.totalSize // empty' <<<"$json" 2>/dev/null)
  if [[ -z "$total" ]]; then
    bad "search API at ${url%/}/api/-/search did not answer"
  else
    want="${EXPECTED:-$(oc -n "$VSIX_NS" exec deploy/vsix-files -- cat /var/www/html/vsix/manifest.csv 2>/dev/null | tail -n +2 | cut -d, -f1 | sort -u | wc -l)}"
    [[ "$total" -ge "$want" ]] && ok "$total extensions published (expected $want)" || bad "$total extensions published, expected $want"
  fi
fi

echo "Air gap"
if oc -n "$NS" exec deploy/openvsx-server -- wget -q --spider -T 10 https://open-vsx.org 2>/dev/null; then
  bad "open-vsx.org reachable from $NS (not air-gapped)"
else
  ok "open-vsx.org unreachable from $NS"
fi
n=$(oc get cronjob -n "$NS" -l app.kubernetes.io/component=openvsx-server-extensions-update -o name | wc -l)
[[ "$n" -eq 0 ]] && ok "no auto-update CronJob" || bad "auto-update CronJob exists"

echo
[[ $fail -eq 0 ]] && echo "All checks passed" || echo "Some checks failed"
exit $fail
