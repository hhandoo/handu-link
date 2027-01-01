#!/usr/bin/env bash
# Copies a finished `tool/build_android.sh play` to
# dist-play/handu-link-<version>-google-play.aab, for upload to Google Play.
# Refuses a bundle that still has the in-app updater's rights: Google Play
# rejects those. Needs unzip and keytool (any JDK).
#
#   REQUIRE_RELEASE_KEY=1  fail unless the bundle is signed with the release key
set -euo pipefail
cd "$(dirname "$0")/.."

version=$(sed -n 's/^version: *\([^+ ]*\).*/\1/p' pubspec.yaml)
bundle=build/app/outputs/bundle/release/app-release.aab
[ -f "$bundle" ] || { echo "Run 'tool/build_android.sh play' first." >&2; exit 1; }

manifest=$(unzip -p "$bundle" base/manifest/AndroidManifest.xml | tr -d '\0')
# Read from Android's compiled form, in which the names are plain text.
grep -aqF android.permission.INTERNET <<< "$manifest" ||
  { echo "The bundle has no readable manifest." >&2; exit 1; }
for left in REQUEST_INSTALL_PACKAGES handu_connection_manager.updates; do
  if grep -aqF "$left" <<< "$manifest"; then
    echo "The bundle still has $left: it was not built for Google Play." >&2
    exit 1
  fi
done

certificate=$(keytool -J-Duser.language=en -printcert -jarfile "$bundle")
echo "$certificate"
release_cert=${RELEASE_CERT_SHA256:-f39d4aed7ae6f8eb1bad7b1ad28c853db3fadb1fc153f0904080c498d853ffac}
fingerprint=$(sed -n 's/^[[:space:]]*SHA256:[[:space:]]*//p' <<< "$certificate" | head -n 1 | tr -d ':' | tr 'A-F' 'a-f')
if [ "$fingerprint" != "$release_cert" ]; then
  echo "This bundle is not signed with the release key ($release_cert): Google Play would refuse it." >&2
  [ -z "${REQUIRE_RELEASE_KEY:-}" ] || exit 1
fi

mkdir -p dist-play
cp "$bundle" "dist-play/handu-link-$version-google-play.aab"
echo "dist-play/handu-link-$version-google-play.aab"
