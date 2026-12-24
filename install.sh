#!/bin/bash
# Builds HDMI Volume from source, installs it and opens it.
#   bash install.sh             asks who to install for
#   bash install.sh --user      just you        (~/Applications, no password)
#   bash install.sh --all       everyone        (/Applications, asks for an admin password)
#   bash install.sh --build     only builds     (./build, used by Homebrew)
#   bash install.sh uninstall   removes the app, its permission and settings
set -euo pipefail
cd "$(dirname "$0")"
ID=local.hdmivolume
USER_APP="$HOME/Applications/HDMI Volume.app"
ALL_APP="/Applications/HDMI Volume.app"

quit_app() {
  pkill -x HDMIVolume 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do pgrep -x HDMIVolume >/dev/null || return 0; sleep 0.5; done
}
reset_permissions() {
  tccutil reset Accessibility "$ID" >/dev/null 2>&1 || true   # asked for by early versions
  tccutil reset AudioCapture "$ID" >/dev/null 2>&1 || true
}
need_admin() {
  sudo -v -p "Admin password for %p: " || { echo "No admin access, so nothing was changed."; exit 1; }
}

[ "$(uname)" = Darwin ] || { echo "This runs on macOS only."; exit 1; }
if [ "$(id -u)" -eq 0 ]; then
  echo "Run this without sudo. It asks for a password only if it needs one."; exit 1
fi

CHOICE="${1:-}"
case "$CHOICE" in
  uninstall)
    if [ -e "$ALL_APP" ]; then need_admin; fi
    quit_app; reset_permissions
    rm -rf "$USER_APP"
    rm -f "$HOME/Library/LaunchAgents/local.hdmivolume.login.plist"
    if [ -e "$ALL_APP" ]; then sudo rm -rf "$ALL_APP"; fi
    defaults delete "$ID" >/dev/null 2>&1 || true
    echo "Removed HDMI Volume."; exit 0 ;;
  --user|--all|--build) ;;
  "")
    if [ -t 0 ]; then
      echo "Install HDMI Volume for:"
      echo "  1) Just me        (~/Applications, no password)"
      echo "  2) All users      (/Applications, needs an admin password)"
      while :; do
        read -r -p "Choose 1 or 2 [1]: " REPLY || exit 1
        case "$REPLY" in
          ""|1) CHOICE=--user; break ;;
          2) CHOICE=--all; break ;;
        esac
      done
    else
      CHOICE=--user
    fi ;;
  *) echo "Usage: bash install.sh [--user | --all | --build | uninstall]"; exit 1 ;;
esac

IFS=. read -r MAJOR MINOR _ <<< "$(sw_vers -productVersion).0"
if [ "$MAJOR" -lt 14 ] || { [ "$MAJOR" -eq 14 ] && [ "$MINOR" -lt 2 ]; }; then
  echo "Needs macOS 14.2 or later."; exit 1
fi
xcrun --find clang >/dev/null 2>&1 || {
  echo "Apple's Command Line Tools are needed. Run: xcode-select --install"; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
NEW="$TMP/HDMI Volume.app"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
cat AppIcon.icns > "$NEW/Contents/Resources/AppIcon.icns"
cat > "$NEW/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleName</key><string>HDMI Volume</string>
<key>CFBundleExecutable</key><string>HDMIVolume</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.2</string>
<key>NSAudioCaptureUsageDescription</key><string>HDMI Volume adjusts the level of sound sent to your display. Nothing is recorded or sent anywhere.</string>
</dict></plist>
PLIST

echo "Building…"
xcrun clang -O2 -fobjc-arc -Wall -mmacosx-version-min=14.2 main.m \
  -framework Cocoa -framework Carbon -framework IOKit -framework CoreAudio -framework ServiceManagement \
  -o "$NEW/Contents/MacOS/HDMIVolume"
chmod -R a+rX "$NEW"
codesign --force --sign - --identifier "$ID" "$NEW" 2>/dev/null
codesign --verify "$NEW"

if [ "$CHOICE" = --build ]; then
  mkdir -p build
  rm -rf "build/HDMI Volume.app"
  ditto "$NEW" "build/HDMI Volume.app"
  echo "Built build/HDMI Volume.app"; exit 0
fi

# Get the password, if one is needed, before touching the installed copy.
# A shared copy also has to go when switching to "just me", or there would be two.
if [ "$CHOICE" = --all ]; then
  need_admin
elif [ -e "$ALL_APP" ]; then
  echo "This replaces the all-users copy in /Applications, which needs an admin password."
  need_admin
fi

quit_app
# A rebuilt app has a new signature, so an old permission entry looks enabled but doesn't work.
reset_permissions
rm -rf "$USER_APP"
if [ -e "$ALL_APP" ]; then sudo rm -rf "$ALL_APP"; fi
if [ "$CHOICE" = --all ]; then
  APP="$ALL_APP"
  sudo ditto "$NEW" "$APP"
  sudo chown -R root:wheel "$APP"
else
  APP="$USER_APP"
  mkdir -p "$HOME/Applications"
  ditto "$NEW" "$APP"
fi
open "$APP"
echo "Installed to $(dirname "$APP") and opened. Look for the speaker icon in the menu bar."
