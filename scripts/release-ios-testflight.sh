#!/bin/zsh
# Archive StetMobile (app + keyboard extension) in Release and upload it to TestFlight.
#
# Usage:
#   scripts/release-ios-testflight.sh                 # bump build number by 1, commit, push main, upload
#   scripts/release-ios-testflight.sh --reuse-build   # retry an upload with the current build number
#
# Authentication: by default xcodebuild uses the Apple ID signed in to Xcode. To use an
# App Store Connect API key instead, set ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH.
set -euo pipefail

REUSE_BUILD=0
case "${1:-}" in
  "") ;;
  --reuse-build) REUSE_BUILD=1 ;;
  *)
    echo "Usage: $0 [--reuse-build]"
    exit 1
    ;;
esac

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PBXPROJ="$ROOT_DIR/StetMobile/StetMobile.xcodeproj/project.pbxproj"
DEVELOPER_DIR="${IOS_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR
TEAM_ID="$(grep -m1 'DEVELOPMENT_TEAM = ' "$PBXPROJ" | sed 's/.*= //;s/;//')"

cd "$ROOT_DIR"

if [[ "$(git branch --show-current)" != "main" ]]; then
  echo "Error: run this script from the main branch."
  exit 1
fi
if [[ -n "$(git status --porcelain)" ]]; then
  echo "Error: working tree must be clean before releasing."
  exit 1
fi
git fetch origin main
if [[ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]]; then
  echo "Error: local main is not synchronized with origin/main."
  echo "Run: git merge --ff-only origin/main"
  exit 1
fi

current_builds=("${(@f)$(grep 'CURRENT_PROJECT_VERSION = ' "$PBXPROJ" | sed 's/.*= //;s/;//' | sort -u)}")
if (( ${#current_builds} != 1 )); then
  echo "Error: StetMobile targets disagree on CURRENT_PROJECT_VERSION: ${current_builds[*]}"
  exit 1
fi
CURRENT_BUILD="${current_builds[1]}"
MARKETING_VERSION="$(grep -m1 'MARKETING_VERSION = ' "$PBXPROJ" | sed 's/.*= //;s/;//')"

if (( REUSE_BUILD )); then
  BUILD_NUMBER="$CURRENT_BUILD"
  echo "Reusing build $BUILD_NUMBER (version $MARKETING_VERSION)"
else
  BUILD_NUMBER=$(( CURRENT_BUILD + 1 ))
  echo "Bumping StetMobile build $CURRENT_BUILD → $BUILD_NUMBER (version $MARKETING_VERSION)"
  sed -i '' "s/CURRENT_PROJECT_VERSION = ${CURRENT_BUILD};/CURRENT_PROJECT_VERSION = ${BUILD_NUMBER};/g" "$PBXPROJ"
  git add "$PBXPROJ"
  git commit -m "chore(ios): bump StetMobile build number to ${BUILD_NUMBER} for TestFlight"
  git push origin HEAD:refs/heads/main
fi
SOURCE_COMMIT="$(git rev-parse HEAD)"

make ios-bootstrap

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stet-testflight.XXXXXX")"
ARCHIVE_PATH="$WORK_DIR/StetMobile.xcarchive"
EXPORT_PATH="$WORK_DIR/export"
EXPORT_OPTIONS="$WORK_DIR/ExportOptions.plist"
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

auth_args=(-allowProvisioningUpdates)
if [[ -n "${ASC_KEY_ID:-}" || -n "${ASC_ISSUER_ID:-}" || -n "${ASC_KEY_PATH:-}" ]]; then
  if [[ -z "${ASC_KEY_ID:-}" || -z "${ASC_ISSUER_ID:-}" || -z "${ASC_KEY_PATH:-}" ]]; then
    echo "Error: set all of ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH, or none."
    exit 1
  fi
  auth_args+=(
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
    -authenticationKeyPath "$ASC_KEY_PATH"
  )
fi

cat > "$EXPORT_OPTIONS" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>${TEAM_ID}</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>uploadSymbols</key><true/>
</dict>
</plist>
EOF

xcodebuild archive \
  -project StetMobile/StetMobile.xcodeproj \
  -scheme StetMobile \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  "${auth_args[@]}"

xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  "${auth_args[@]}"

echo "Uploaded StetMobile $MARKETING_VERSION ($BUILD_NUMBER) from $SOURCE_COMMIT to App Store Connect."
echo "Local archive and export removed; TestFlight processing continues in App Store Connect."
