#!/bin/sh
# Fetch MLKitDigitalInkRecognition resource bundle (SwiftPM cannot ship it)
# and unpack pre-seeded offline Chinese handwriting model (MLKitModelSeed)
# into the built app. Best effort: never fails the build.
set +e

DEST="$TARGET_BUILD_DIR/$WRAPPER_NAME/MLKitDigitalInkRecognition_resource.bundle"
if [ ! -d "$DEST" ]; then
  CACHE_DIR="/tmp/mlkit-bundles"
  mkdir -p "$CACHE_DIR"
  BUNDLE="$CACHE_DIR/MLKitDigitalInkRecognition_resource.bundle"

  if [ ! -d "$BUNDLE" ]; then
    for VERSION in 9.0.3 9.0.4 9.0.2; do
      for TAG in "$VERSION" "v$VERSION"; do
        URL="https://github.com/d-date/google-mlkit-swiftpm/releases/download/$TAG/MLKitDigitalInkRecognition_resource.bundle.zip"
        echo "Markable: trying $URL"
        if curl -fsSL "$URL" -o "$CACHE_DIR/bundle.zip"; then
          unzip -o -q "$CACHE_DIR/bundle.zip" -d "$CACHE_DIR"
          break 2
        fi
      done
    done
  fi

  if [ -d "$BUNDLE" ]; then
    cp -R "$BUNDLE" "$DEST"
    echo "Markable: ML Kit resource bundle copied into app."
  else
    echo "Markable: WARNING ML Kit resource bundle not found; handwriting model may fail at runtime."
  fi
fi

# Unpack pre-seeded offline Chinese handwriting model (MLKitModelSeed) committed in Vendor/
SEED_ZIP="$SRCROOT/Vendor/MLKitModelSeed.zip"
SEED_DEST="$TARGET_BUILD_DIR/$WRAPPER_NAME/MLKitModelSeed"
if [ -f "$SEED_ZIP" ] && [ ! -d "$SEED_DEST" ]; then
  unzip -o -q "$SEED_ZIP" -d "$TARGET_BUILD_DIR/$WRAPPER_NAME/"
  echo "Markable: MLKitModelSeed unpacked into app ($(du -sh "$SEED_DEST" | cut -f1))."
fi
exit 0