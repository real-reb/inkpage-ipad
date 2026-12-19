#!/bin/sh
# Best-effort simulator preview screenshot, embedded into the built .app as
# demo-screenshot.png so it travels with the unsigned IPA artifact.
# Never fails the build.
set +e

if [ "$INKPAGE_SCREENSHOT" = "1" ] || [ "$INKPAGE_DEFER_SIMULATOR" = "1" ]; then
  exit 0
fi
if [ "$PLATFORM_NAME" != "iphoneos" ]; then
  exit 0
fi

echo "InkPage: capturing simulator preview screenshot..."
SIM_DD="$SRCROOT/build/sim-dd"
mkdir -p "$SIM_DD"
PKG_ARGS=""
if [ -d "$SRCROOT/build/DerivedData/SourcePackages" ]; then
  PKG_ARGS="-clonedSourcePackagesDirPath $SRCROOT/build/DerivedData/SourcePackages"
fi
env -i PATH="$PATH" HOME="$HOME" DEVELOPER_DIR="$DEVELOPER_DIR" INKPAGE_SCREENSHOT=1 xcodebuild build \
  -project "$PROJECT_FILE_PATH" \
  -scheme InkPage \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$SIM_DD" \
  $PKG_ARGS \
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  INKPAGE_SCREENSHOT=1 >/tmp/inkpage-sim-build.log 2>&1 </dev/null

SIM_APP=$(find "$SIM_DD/Build/Products" -name "InkPage.app" -maxdepth 3 | head -1)
if [ -z "$SIM_APP" ]; then
  echo "InkPage: simulator build produced no app; skipping screenshot."
  tail -20 /tmp/inkpage-sim-build.log
  exit 0
fi

# Pick an available iPad simulator, else any iPhone.
DEVICE_ID=$(xcrun simctl list devices available | grep -E "iPad" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
if [ -z "$DEVICE_ID" ]; then
  DEVICE_ID=$(xcrun simctl list devices available | grep -E "iPhone" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
fi
if [ -z "$DEVICE_ID" ]; then
  echo "InkPage: no simulator device; downloading iOS platform runtime..."
  ( xcodebuild -downloadPlatform iOS >/tmp/inkpage-sim-platform.log 2>&1 </dev/null & DPID=$!; sleep 240; kill $DPID 2>/dev/null )
  DEVICE_ID=$(xcrun simctl list devices available | grep -E "iPad|iPhone" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
fi
if [ -z "$DEVICE_ID" ]; then
  echo "InkPage: still no simulator device; skipping screenshot."
  xcrun simctl list devices available | head -20
  exit 0
fi

xcrun simctl boot "$DEVICE_ID" >/dev/null 2>&1 </dev/null || true
xcrun simctl bootstatus "$DEVICE_ID" -b >/dev/null 2>&1 </dev/null || true
xcrun simctl install "$DEVICE_ID" "$SIM_APP" >/dev/null 2>&1 </dev/null
VERIFY_DIR=$(xcrun simctl get_app_container "$DEVICE_ID" com.lou.inkpage data)
if [ -n "$VERIFY_DIR" ]; then
  rm -f "$VERIFY_DIR/Documents/ink-check.txt" "$VERIFY_DIR/Documents/ink-progress.txt"
fi
xcrun simctl launch --terminate-running-process "$DEVICE_ID" com.lou.inkpage -InkPageVerify >/dev/null 2>&1 </dev/null
for attempt in $(seq 1 60); do
  [ -s "$VERIFY_DIR/Documents/ink-check.txt" ] && break
  sleep 1
done
if [ -s "$VERIFY_DIR/Documents/ink-check.txt" ]; then
  cp "$VERIFY_DIR/Documents/ink-check.txt" "$SRCROOT/build/ink-check.txt"
  cp "$VERIFY_DIR/Documents/ink-check.png" "$SRCROOT/build/ink-check.png"
  cp "$VERIFY_DIR/Documents/zoom-check.png" "$SRCROOT/build/zoom-check.png"
  cp "$VERIFY_DIR/Documents/search-check.png" "$SRCROOT/build/search-check.png"
  cat "$SRCROOT/build/ink-check.txt"
else
  echo "InkPage: Missing final simulator report. Last completed checks:"
  cat "$VERIFY_DIR/Documents/ink-progress.txt"
  echo
  tail -60 "$SRCROOT/build/verify-stderr.txt"
  for crash in "$HOME"/Library/Logs/DiagnosticReports/InkPage-*.ips; do
    [ -f "$crash" ] || continue
    python3 - "$crash" <<'PY'
import json,sys
with open(sys.argv[1]) as f:
    f.readline()
    report=json.load(f)
print(report.get("exception"),report.get("termination"))
for thread in report.get("threads",[]):
    if thread.get("triggered"):
        for frame in thread.get("frames",[])[:22]:
            print(frame.get("symbol","?"), frame.get("sourceLine",""))
PY
  done
  xcrun simctl spawn "$DEVICE_ID" log show --last 2m --style compact --predicate 'process == "InkPage" AND (messageType == error OR messageType == fault)' | tail -30
fi
xcrun simctl terminate "$DEVICE_ID" com.lou.inkpage >/dev/null 2>&1 </dev/null || true
SHOT="$TARGET_BUILD_DIR/$WRAPPER_NAME/demo-screenshot.png"
for mode in Lasso Search; do
  name=$(echo "$mode" | tr '[:upper:]' '[:lower:]')
  ready="$VERIFY_DIR/Documents/$name-ready"
  if [ -n "$VERIFY_DIR" ]; then rm -f "$ready"; fi
  xcrun simctl launch "$DEVICE_ID" com.lou.inkpage -InkPageDemo "-InkPage${mode}Preview" >/dev/null 2>&1 </dev/null
  for attempt in $(seq 1 45); do
    [ -s "$ready" ] && break
    sleep 1
  done
  # Let the keyboard and navigation animations settle after SwiftUI's onAppear.
  sleep 2
  xcrun simctl io "$DEVICE_ID" screenshot "$SRCROOT/build/$name-preview.png" >/dev/null 2>&1 </dev/null
  if [ -s "$ready" ]; then
    echo "InkPage: $mode UI appeared"
    cp "$ready" "$SRCROOT/build/$name-ready"
  else
    echo "InkPage: $mode UI timed out"
  fi
  if [ "$mode" = Lasso ]; then cp "$SRCROOT/build/$name-preview.png" "$SHOT"; fi
  xcrun simctl terminate "$DEVICE_ID" com.lou.inkpage >/dev/null 2>&1 </dev/null || true
done

# Download the Chinese handwriting model inside the simulator (CI has
# network), then harvest it into the app bundle as a seed so end users
# never need to download it (no VPN needed).
echo "InkPage: downloading handwriting model in simulator..."
xcrun simctl launch "$DEVICE_ID" com.lou.inkpage -InkPageDownloadModel >/dev/null 2>&1 </dev/null
CONTAINER=$(xcrun simctl get_app_container "$DEVICE_ID" com.lou.inkpage data 2>/dev/null)
MODEL_DIR="$CONTAINER/Library/Application Support/com.google.mlkit.vision.digitalinkrecognition"
for attempt in $(seq 1 20); do
  if [ -d "$MODEL_DIR" ] && [ -n "$(find "$MODEL_DIR" -type f -size +200k 2>/dev/null | head -1)" ]; then
    sleep 2
    break
  fi
  sleep 1
done
echo "InkPage: sim container $CONTAINER"
if [ -n "$CONTAINER" ]; then
  find "$CONTAINER" -type f -size +200k 2>/dev/null | head -40 | while read -r f; do
    echo "InkPage: model-candidate ${f#$CONTAINER/} $(stat -f%z "$f")"
  done
  SEED="$TARGET_BUILD_DIR/$WRAPPER_NAME/MLKitModelSeed"
  mkdir -p "$SEED"
  # Copy ML Kit model storage (paths containing mlkit/model/handwriting).
  if [ -d "$MODEL_DIR" ]; then
    mkdir -p "$SEED/Library/Application Support"
    cp -R "$MODEL_DIR" "$SEED/Library/Application Support/"
    echo "InkPage: seeded model dir $(du -sh "$SEED" | cut -f1)"
  fi
fi
xcrun simctl terminate "$DEVICE_ID" com.lou.inkpage >/dev/null 2>&1 </dev/null || true
xcrun simctl shutdown "$DEVICE_ID" >/dev/null 2>&1 </dev/null || true
if [ -f "$SHOT" ]; then
  echo "InkPage: screenshot embedded at $SHOT"
else
  echo "InkPage: screenshot capture failed."
fi
exit 0
