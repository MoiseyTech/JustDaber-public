#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ALLOW_ADHOC="${JUSTDABER_ALLOW_ADHOC:-0}"
STAGE_ONLY=""
for arg in "$@"; do
  case "$arg" in
    --allow-adhoc) ALLOW_ADHOC="1" ;;
    # Build and sign into this new folder, without closing or replacing the installed app.
    --stage-only=*) STAGE_ONLY="${arg#--stage-only=}" ;;
  esac
done

INSTALLED_APP="/Applications/JustDaber.app"
BUNDLE_ID="local.justdaber.JustDaber"

# An app with the same name and another identifier is someone else's build, with its own settings. Leave it alone.
if [ -z "$STAGE_ONLY" ] && [ -e "$INSTALLED_APP" ]; then
  installed_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALLED_APP/Contents/Info.plist" 2>/dev/null || true)"
  if [ "$installed_id" != "$BUNDLE_ID" ]; then
    echo "$INSTALLED_APP is a different build (${installed_id:-unknown}). Nothing was closed or replaced." >&2
    echo "Use --stage-only=<new folder> to build without installing, or move that app first." >&2
    exit 1
  fi
fi

echo "[1/3] Compiling JustDaber (Release, arm64 + Metal)..."
swift build -c release --product JustDaber

BIN_PATH="$(swift build -c release --show-bin-path)/JustDaber"

if [ -e "$ROOT_DIR/JustDaber.app" ]; then
  echo "Duplicate app in project. Move the older bundle before installing."
  exit 1
fi

STAGING_DIR="$(mktemp -d /tmp/JustDaberBuild.XXXXXX)"
trap 'rm -rf "$STAGING_DIR"' EXIT
STAGED_APP="$STAGING_DIR/JustDaber.app"

echo "[2/3] Packaging macOS Application Bundle..."
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources" "$STAGED_APP/Contents/Helpers"

cp -f "$BIN_PATH" "$STAGED_APP/Contents/MacOS/JustDaber"
chmod +x "$STAGED_APP/Contents/MacOS/JustDaber"
cp -f "$ROOT_DIR/Resources/Info.plist" "$STAGED_APP/Contents/Info.plist"
if [ -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
  cp -f "$ROOT_DIR/Resources/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
fi
cp -f "$ROOT_DIR/Resources/MenuBarIcon.png" "$ROOT_DIR/Resources/MenuBarIcon@2x.png" "$STAGED_APP/Contents/Resources/"
if [ -f "$ROOT_DIR/Vendor/llama/bin/JustDaberRewriteHelper" ]; then
  cp -f "$ROOT_DIR/Vendor/llama/bin/JustDaberRewriteHelper" "$STAGED_APP/Contents/Helpers/JustDaberRewriteHelper"
  chmod +x "$STAGED_APP/Contents/Helpers/JustDaberRewriteHelper"
fi
printf "APPL????" > "$STAGED_APP/Contents/PkgInfo"

# Look for a persistent code-signing identity so macOS TCC (Accessibility / PostEvent) recognizes future rebuilds
# via a certificate-bound Designated Requirement instead of a per-build CDHash.
SIGN_ID="${JUSTDABER_CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  # Self-signed identities are local only and need not be globally trusted.
  # Select exactly one matching identity. Never make changes to keychain trust.
  SIGN_ID="$(security find-identity -p codesigning 2>/dev/null | awk -F'"' '$2=="JustDaber Local Signing" {split($1,a," ");print a[2]}' | sort -u)"
  if [[ "$SIGN_ID" == *$'\n'* ]]; then
    echo "Ambiguous signing identity. Set JUSTDABER_CODESIGN_IDENTITY to the intended certificate hash."
    exit 1
  fi
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}' || true)"
  fi
fi

if [ -n "$SIGN_ID" ]; then
  echo "Signing bundle with persistent identity: $SIGN_ID"
  if [ -f "$STAGED_APP/Contents/Helpers/JustDaberRewriteHelper" ]; then
    codesign --force --sign "$SIGN_ID" --identifier "local.justdaber.JustDaber.RewriteHelper" "$STAGED_APP/Contents/Helpers/JustDaberRewriteHelper"
  fi
  codesign --force --sign "$SIGN_ID" --identifier "local.justdaber.JustDaber" "$STAGED_APP"
else
  if [ "$ALLOW_ADHOC" != "1" ]; then
    echo "ERROR: No persistent code-signing identity ('JustDaber Local Signing' or 'Apple Development') found in Keychain." >&2
    echo "Refusing to silently fall back to Ad-Hoc signing because Ad-Hoc binds macOS Accessibility/PostEvent permissions to each build's CDHash." >&2
    echo "Options:" >&2
    echo "  1. Create a local Code Signing certificate named 'JustDaber Local Signing' in Keychain Access (Certificate Assistant -> Create a Certificate)." >&2
    echo "  2. Or pass --allow-adhoc (or JUSTDABER_ALLOW_ADHOC=1) ONLY if you intentionally want a temporary Ad-Hoc build." >&2
    exit 1
  fi
  echo "WARNING: Signing with temporary Ad-Hoc signature (--allow-adhoc). CDHash WILL change and macOS Accessibility permission will NOT persist across rebuilds!" >&2
  codesign --force --deep --sign - --identifier "local.justdaber.JustDaber" "$STAGED_APP"
fi

echo "=== Verifying Designated Requirement ==="
DR_OUT="$(codesign -d -r - "$STAGED_APP" 2>&1 || true)"
echo "$DR_OUT"
if echo "$DR_OUT" | grep -qi 'cdhash H"'; then
  echo "WARNING: Designated Requirement is CDHash-bound (not TCC-persistent across rebuilds)." >&2
else
  echo "[OK] Certificate-bound identity. Check permission retention after update."
fi

codesign --verify --deep --strict "$STAGED_APP"
if [ -z "$STAGE_ONLY" ] && [ -n "$SIGN_ID" ] && [ -d "$INSTALLED_APP" ]; then
  previous="$(codesign -d -r- "$INSTALLED_APP" 2>&1 | sed -n 's/^designated => //p')"
  if [ -n "$previous" ] && ! codesign --verify -R="$previous" "$STAGED_APP"; then
    echo "Signing identity changed. Check the certificate before replacing the installed app."
    exit 1
  fi
fi

if [ -n "$STAGE_ONLY" ]; then
  mkdir "$STAGE_ONLY"
  mv "$STAGED_APP" "$STAGE_ONLY/JustDaber.app"
  echo "[OK] Built and signed, not installed: $STAGE_ONLY/JustDaber.app"
  exit 0
fi

echo "[3/3] Installing exclusively to /Applications/JustDaber.app..."
pkill -x JustDaber 2>/dev/null || true
sleep 0.2
/usr/bin/python3 - "$STAGED_APP" "$INSTALLED_APP" <<'INSTALL'
import ctypes, os, subprocess, sys
from pathlib import Path
new, active = map(Path, sys.argv[1:])
if active.is_symlink():
    raise SystemExit("Refusing to replace a link")
if not active.exists():
    new.rename(active)
else:
    libc = ctypes.CDLL(None, use_errno=True)
    def swap():
        if libc.renamex_np(os.fsencode(new), os.fsencode(active), 2):
            raise OSError(ctypes.get_errno(), "Could not swap app bundles")
    swap()
    try:
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(active)], check=True)
    except BaseException:
        swap()
        raise
INSTALL

echo "[OK] Installed and verified (single bundle): $INSTALLED_APP"
