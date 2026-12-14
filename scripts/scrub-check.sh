#!/usr/bin/env bash
# Pre-commit scrub: secrets (gitleaks) plus patterns that should never land in
# a public repo (home paths, private IPs, kubeconfigs, tokens, pull secrets).
# Exits non-zero on any finding. Scans tracked + untracked, non-ignored files.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
fail=0

echo "== gitleaks"
if command -v gitleaks >/dev/null; then
  gitleaks dir . --no-banner --redact || fail=1
elif command -v podman >/dev/null; then
  podman run --rm -v "$PWD:/repo:ro,Z" ghcr.io/gitleaks/gitleaks:latest dir /repo --no-banner --redact || fail=1
else
  echo "gitleaks unavailable (no binary, no podman)"; fail=1
fi

echo "== pattern scan"
files=$(git ls-files --cached --others --exclude-standard | grep -v -e '^LICENSE$' -e '^scripts/scrub-check.sh$')
patterns=(
  '/home/[a-z]'                         # local home paths
  '/Users/[A-Za-z]'
  '\b(10|192\.168|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]+\.[0-9]+\b'   # private IPs
  'BEGIN [A-Z ]*PRIVATE KEY'
  'client-key-data|client-certificate-data|certificate-authority-data'
  '"auths"\s*:'                         # pull secrets
  'gh[pousr]_[A-Za-z0-9]{20,}'          # GitHub tokens
  'sha256~[A-Za-z0-9_-]{20,}'           # OpenShift OAuth tokens
  'AKIA[0-9A-Z]{16}'                    # AWS keys
  'eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}'   # JWTs / SA tokens
  '@redhat\.com'                        # personal work emails
)
for p in "${patterns[@]}"; do
  hits=$(printf '%s\n' "$files" | xargs -r command grep -nE -- "$p" 2>/dev/null)
  if [[ -n "$hits" ]]; then echo "pattern: $p"; echo "$hits" | sed 's/^/  /'; fail=1; fi
done
[[ $fail -eq 0 ]] && echo "scrub: clean" || echo "scrub: FINDINGS (fix before committing)"
exit $fail
