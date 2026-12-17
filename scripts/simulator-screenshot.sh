#!/bin/sh
# Best-effort simulator preview screenshot, embedded into the built .app as
# demo-screenshot.png so it travels with the unsigned IPA artifact.
# Never fails the build.
set +e

if [ "$INKPAGE_SCREENSHOT" = "1" ]; then
  exit 0
fi
if [ "$PLATFORM_NAME" != "iphoneos" ]; then
  exit 0
fi

echo "InkPage: capturing simulator preview screenshot..."
SIM_DD="$SRCROOT/build/sim-dd"
mkdir -p "$SIM_DD"
env -i PATH="$PATH" HOME="$HOME" DEVELOPER_DIR="$DEVELOPER_DIR" INKPAGE_SCREENSHOT=1 xcodebuild build \
  -project "$PROJECT_FILE_PATH" \
  -scheme InkPage \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$SIM_DD" \
  CODE_SIGNING_ALLOWED=NO ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  INKPAGE_SCREENSHOT=1 >/tmp/inkpage-sim-build.log 2>&1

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
  xcodebuild -downloadPlatform iOS >/tmp/inkpage-sim-platform.log 2>&1
  DEVICE_ID=$(xcrun simctl list devices available | grep -E "iPad|iPhone" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
fi
if [ -z "$DEVICE_ID" ]; then
  echo "InkPage: still no simulator device; skipping screenshot."
  xcrun simctl list devices available | head -20
  exit 0
fi

xcrun simctl boot "$DEVICE_ID" 2>/dev/null
xcrun simctl bootstatus "$DEVICE_ID" -b >/dev/null 2>&1
xcrun simctl install "$DEVICE_ID" "$SIM_APP"
xcrun simctl launch "$DEVICE_ID" com.lou.inkpage -InkPageDemo
sleep 6
SHOT="$TARGET_BUILD_DIR/$WRAPPER_NAME/demo-screenshot.png"
xcrun simctl io "$DEVICE_ID" screenshot "$SHOT"
xcrun simctl terminate "$DEVICE_ID" com.lou.inkpage 2>/dev/null
if [ -f "$SHOT" ]; then
  echo "InkPage: screenshot embedded at $SHOT"
else
  echo "InkPage: screenshot capture failed."
fi
exit 0
