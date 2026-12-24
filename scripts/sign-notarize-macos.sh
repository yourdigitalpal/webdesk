#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/sign-notarize-macos.sh <input.dmg | WebDesk.app> [options]

Signs WebDesk.app (and its embedded frameworks/service) with a local
"Developer ID Application" certificate, packages a DMG, signs the DMG,
notarizes it with Apple notarytool, and staples the ticket.

Options:
  --identity "<name>"      Signing identity (defaults to the only Developer ID Application cert in Keychain)
  --profile "<name>"       notarytool keychain profile name (default: webdesk-notary)
  --output "<path.dmg>"    Output signed DMG path
  --skip-notarize          Sign and package only; skip Apple notarization and stapling
  -h, --help               Show this help

One-time notarytool setup:
  xcrun notarytool store-credentials "webdesk-notary" \
    --apple-id "you@example.com" \
    --team-id "YOUR_TEAM_ID" \
    --password "app-specific-password"
EOF
}

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 1
fi

INPUT=""
IDENTITY="${CODESIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-webdesk-notary}"
OUTPUT_DMG=""
SKIP_NOTARIZE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --identity)
      IDENTITY="$2"
      shift 2
      ;;
    --profile)
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DMG="$2"
      shift 2
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -n "$INPUT" ]]; then
        echo "Unexpected extra argument: $1" >&2
        exit 1
      fi
      INPUT="$1"
      shift
      ;;
  esac
done

if [[ -z "$INPUT" || ! -e "$INPUT" ]]; then
  echo "Input path not found: ${INPUT:-<empty>}" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SIGN_HELPER="$REPO_ROOT/.github/scripts/sign-macos-app.sh"
ENTITLEMENTS="$REPO_ROOT/flutter/macos/Runner/Release.entitlements"

if [[ -z "$IDENTITY" ]]; then
  DEV_IDS=()
  while IFS= read -r id; do
    [[ -n "$id" ]] && DEV_IDS+=("$id")
  done < <(
    security find-identity -v -p codesigning \
      | awk -F'"' '/Developer ID Application:/ { print $2 }'
  )
  if [[ ${#DEV_IDS[@]} -eq 0 ]]; then
    echo "No 'Developer ID Application' certificate found in Keychain." >&2
    echo "Install one via Xcode -> Settings -> Accounts -> Manage Certificates -> '+' -> Developer ID Application." >&2
    exit 1
  elif [[ ${#DEV_IDS[@]} -gt 1 ]]; then
    echo "Multiple Developer ID Application certificates found; pass --identity explicitly:" >&2
    printf '  - %s\n' "${DEV_IDS[@]}" >&2
    exit 1
  fi
  IDENTITY="${DEV_IDS[0]}"
fi

if [[ -z "$OUTPUT_DMG" ]]; then
  if [[ "$INPUT" == *-unsigned.dmg ]]; then
    OUTPUT_DMG="${INPUT%-unsigned.dmg}.dmg"
  elif [[ "$INPUT" == *.dmg ]]; then
    OUTPUT_DMG="${INPUT%.dmg}-signed.dmg"
  else
    OUTPUT_DMG="$(pwd)/WebDesk.dmg"
  fi
fi

WORK_DIR="$(mktemp -d)"
MOUNT_POINT=""

cleanup() {
  if [[ -n "$MOUNT_POINT" && -d "$MOUNT_POINT" ]]; then
    hdiutil detach "$MOUNT_POINT" -quiet || hdiutil detach "$MOUNT_POINT" -force -quiet || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

APP_WORK="$WORK_DIR/WebDesk.app"

if [[ -d "$INPUT" && "$INPUT" == *.app ]]; then
  ditto "$INPUT" "$APP_WORK"
elif [[ -f "$INPUT" && "$INPUT" == *.dmg ]]; then
  MOUNT_POINT="$WORK_DIR/mnt"
  mkdir -p "$MOUNT_POINT"
  echo "Mounting $INPUT ..."
  hdiutil attach "$INPUT" -nobrowse -readonly -mountpoint "$MOUNT_POINT" -quiet
  SRC_APP="$(find "$MOUNT_POINT" -maxdepth 1 -name '*.app' -print -quit)"
  if [[ -z "$SRC_APP" ]]; then
    echo "No .app bundle found inside $INPUT" >&2
    exit 1
  fi
  echo "Copying $(basename "$SRC_APP") ..."
  ditto "$SRC_APP" "$APP_WORK"
  hdiutil detach "$MOUNT_POINT" -quiet
  MOUNT_POINT=""
else
  echo "Input must be a .dmg file or a .app directory: $INPUT" >&2
  exit 1
fi

xattr -cr "$APP_WORK"

echo "Signing WebDesk.app with: $IDENTITY"
bash "$SIGN_HELPER" "$APP_WORK" "$IDENTITY" "$ENTITLEMENTS"

rm -f "$OUTPUT_DMG"
if command -v create-dmg >/dev/null 2>&1; then
  echo "Creating DMG with create-dmg: $OUTPUT_DMG"
  create-dmg \
    --volname "WebDesk" \
    --icon "WebDesk.app" 200 190 \
    --hide-extension "WebDesk.app" \
    --window-size 800 400 \
    --app-drop-link 600 185 \
    "$OUTPUT_DMG" \
    "$APP_WORK"
else
  echo "Creating DMG with hdiutil: $OUTPUT_DMG"
  STAGE_DIR="$WORK_DIR/stage"
  mkdir -p "$STAGE_DIR"
  ditto "$APP_WORK" "$STAGE_DIR/WebDesk.app"
  ln -s /Applications "$STAGE_DIR/Applications"
  hdiutil create -volname "WebDesk" -srcfolder "$STAGE_DIR" -ov -format UDZO "$OUTPUT_DMG"
fi

echo "Signing DMG: $OUTPUT_DMG"
codesign --force --timestamp --sign "$IDENTITY" "$OUTPUT_DMG"
codesign --verify --verbose=2 "$OUTPUT_DMG"

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "Submitting to Apple notarization service (profile: $NOTARY_PROFILE) ..."
  xcrun notarytool submit "$OUTPUT_DMG" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait
  echo "Stapling notarization ticket ..."
  xcrun stapler staple "$OUTPUT_DMG"
  xcrun stapler validate "$OUTPUT_DMG"
  spctl -a -vv -t open --context context:primary-signature "$OUTPUT_DMG"
else
  echo "Skipped notarization (--skip-notarize)."
fi

echo "Done: $OUTPUT_DMG"
