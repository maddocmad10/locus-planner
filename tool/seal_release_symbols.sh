#!/usr/bin/env bash
# Only ciphertext can be uploaded from a public repository.
set -euo pipefail
case "$1" in
  windows|android) platform="$1" ;;
  *) exit 2 ;;
esac
if [[ -z "${LOCUS_SYMBOLS_PUBLIC_KEY:-}" ]]; then
  echo "::warning::No LOCUS_SYMBOLS_PUBLIC_KEY configured. Debug symbols will expire with this runner."
  exit 0
fi
umask 077
recipient="$(mktemp)"
trap 'rm -f -- "$recipient"' EXIT
printf '%s\n' "$LOCUS_SYMBOLS_PUBLIC_KEY" > "$recipient"
tar -czf - -C "build/symbols/$platform" . |
  gpg --batch --no-options --encrypt --recipient-file "$recipient" \
    --output "build/$platform-symbols.tar.gz.gpg"
