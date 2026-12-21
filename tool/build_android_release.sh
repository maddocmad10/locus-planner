#!/usr/bin/env bash
# Canonical Android release build. CI and the Play upload instructions both
# call this script so signing, encryption, obfuscation and symbols cannot drift.
set -euo pipefail

# Local builds require Gradle signing. On GitHub, the unsigned intermediate
# goes directly to the signing step, keeping credentials out of Flutter.
if [[ "${1:-}" == "--unsigned-for-ci" && "${GITHUB_ACTIONS:-}" == true ]]; then
  export LOCUS_CI_UNSIGNED_BUNDLE=true
else
  unset LOCUS_CI_UNSIGNED_BUNDLE
  export LOCUS_REQUIRE_RELEASE_SIGNING=true
  if [[ ! -f android/key.properties ]] &&
     [[ -z "${LOCUS_KEYSTORE_FILE:-}" || -z "${LOCUS_KEYSTORE_PASSWORD:-}" || -z "${LOCUS_KEY_ALIAS:-}" || -z "${LOCUS_KEY_PASSWORD:-}" ]]; then
    echo "Configure android/key.properties or all four file-based signing variables for a public release." >&2
    exit 1
  fi
fi

SUPPORT_EMAIL="${LOCUS_SUPPORT_EMAIL:-}"
PRIVACY_URL="${LOCUS_PRIVACY_URL:-}"
if [[ -z "$SUPPORT_EMAIL" || "$SUPPORT_EMAIL" == *"example.invalid"* ]]; then
  echo "LOCUS_SUPPORT_EMAIL must be a real, monitored support address." >&2
  exit 1
fi
if [[ "$PRIVACY_URL" != https://* || "$PRIVACY_URL" == *"example.invalid"* ]]; then
  echo "LOCUS_PRIVACY_URL must be a published HTTPS policy URL." >&2
  exit 1
fi

flutter pub get --enforce-lockfile
dart run build_runner build --delete-conflicting-outputs
dart tool/check_catches.dart --analyze
flutter test

# Refresh the plugin registrant for release after pub get and tests have
# generated the development registrant.
flutter build appbundle --release \
  --dart-define=LOCUS_DB_ENCRYPTION=true \
  --dart-define=LOCUS_SUPPORT_EMAIL="$SUPPORT_EMAIL" \
  --dart-define=LOCUS_PRIVACY_URL="$PRIVACY_URL" \
  --obfuscate --split-debug-info=build/symbols/android

dart tool/verify_release_bundle.dart \
  --platform=android \
  --path=build/app/outputs/bundle/release/app-release.aab \
  --support-email="$SUPPORT_EMAIL" \
  --privacy-url="$PRIVACY_URL"

if [[ "${LOCUS_CI_UNSIGNED_BUNDLE:-}" == true ]]; then
  echo "Unsigned CI bundle ready for signing."
else
  echo "Android AAB: build/app/outputs/bundle/release/app-release.aab"
fi
