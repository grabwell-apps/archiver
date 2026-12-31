#!/bin/zsh
# Builds the app and wraps it in a .app in ./build/app.noindex. Its name, identifiers and version come from
# app.env (or the file APP_SETTINGS_FILE names; public snapshots use app.env).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${1:-release}
if [ -n "${APP_SETTINGS_FILE:-}" ]; then source "$APP_SETTINGS_FILE"
elif [ -f ./app.env ]; then source ./app.env
else source ./app.env; fi

# At most BUILD_JOBS compilers at once (default 2), at low priority, so the build doesn't take over the Mac.
JOBS="${BUILD_JOBS:-2}"
nice -n 15 swift build -c "$CONFIG" -j "$JOBS"
BIN_DIR="$(swift build -c "$CONFIG" -j "$JOBS" --show-bin-path)"
# The unRAR library, built on its own under its own licence (D2). WITHOUT_UNRAR=1 leaves it out: RAR archives then
# open with libarchive.
if [ -z "${WITHOUT_UNRAR:-}" ]; then nice -n 15 swift build -c "$CONFIG" -j "$JOBS" --product unrar; fi
# The command-line tool (M10) lives next to the app's executable; its name defaults to the URL scheme.
CLI_NAME="${CLI_NAME:-$URL_SCHEME}"

# Built in a folder whose name ends in .noindex: Spotlight skips it, so macOS doesn't register the build's app as an
# archive opener in the developer's own account. Whatever got registered anyway is unregistered at the end.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
unregister() {
  [ -d "$1" ] || return 0
  for x in "$1"/Contents/PlugIns/*.appex(N); do pluginkit -r "$x" 2>/dev/null || true; done
  "$LSREGISTER" -u "$1" 2>/dev/null || true
}
OUT_DIR="build/app.noindex"
APP="$OUT_DIR/$APP_NAME.app"
unregister "$APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/PlugIns"
cp "$BIN_DIR/MacApp" "$APP/Contents/MacOS/$EXECUTABLE_NAME"
# Drop debug symbols and local symbol names: they carry the build machine's folder paths, which must not ship.
strip -S -x "$APP/Contents/MacOS/$EXECUTABLE_NAME" 2>/dev/null
cp "$BIN_DIR/ArchiverCLI" "$APP/Contents/MacOS/$CLI_NAME"
strip -S -x "$APP/Contents/MacOS/$CLI_NAME" 2>/dev/null
if [ -z "${WITHOUT_UNRAR:-}" ]; then
  mkdir -p "$APP/Contents/Frameworks"
  cp "$BIN_DIR/libunrar.dylib" "$APP/Contents/Frameworks/libunrar.dylib"
  install_name_tool -id @rpath/libunrar.dylib "$APP/Contents/Frameworks/libunrar.dylib"
  strip -S -x "$APP/Contents/Frameworks/libunrar.dylib"
fi

mkdir -p Packaging
if [ ! -f Packaging/AppIcon.icns ]; then
  swift scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o Packaging/AppIcon.icns
  rm -rf build/AppIcon.iconset
fi
cp Packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp THIRD-PARTY-NOTICES.md "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"
# The AppleScript dictionary (M10), with the app's name filled in.
sed "s|@APP_NAME@|$(printf '%s' "$APP_NAME" | sed 's/[&|]/\\&/g')|g" Packaging/Scripting.sdef.in > "$APP/Contents/Resources/Scripting.sdef"

xml() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

# Archive types, the types macOS lacks and the Services come from the app's own table (ArchiveTypes in
# ArchiverCore), so Info.plist and the Settings list never disagree. Rank Alternate: the app becomes the default
# opener only when the user asks (Settings › Integration), never by being installed. Document icons are made by
# macOS from the app icon.
TYPES="$("$BIN_DIR/MacApp" --print-plist-types "$BUNDLE_ID" "$APP_NAME")"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$APP_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFBundleExecutable</key><string>$(xml "$EXECUTABLE_NAME")</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSAppleEventsUsageDescription</key><string>$(xml "$APP_NAME") asks macOS to restart or shut down the Mac only when you choose that for when your jobs finish.</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
  <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>$(xml "$BUNDLE_ID").commands</string><key>CFBundleURLSchemes</key><array><string>$(xml "$URL_SCHEME")</string></array></dict></array>
  $TYPES
  <key>ArchiverAppName</key><string>$(xml "$APP_NAME")</string>
  <key>ArchiverURLScheme</key><string>$(xml "$URL_SCHEME")</string>
  <key>ArchiverCLIName</key><string>$(xml "$CLI_NAME")</string>
  <key>NSAppleScriptEnabled</key><true/>
  <key>OSAScriptingDefinition</key><string>Scripting.sdef</string>
  <key>ArchiverHomeURL</key><string>$(xml "${HOME_URL:-}")</string>
  <key>ArchiverSourceURL</key><string>$(xml "${SOURCE_URL:-}")</string>
  <key>ArchiverUpdateFeedURL</key><string>$(xml "${UPDATE_FEED_URL:-}")</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Shortcuts actions (M10): SwiftPM doesn't extract App Intents metadata, so the self-contained actions file is
# compiled once more on its own (module name MacApp, so the type names match the app's) to get its constant values,
# and Xcode's metadata tool writes Contents/Resources/Metadata.appintents from them. Needs Xcode; without it the
# app still works, only the Shortcuts actions are missing. WITHOUT_SHORTCUTS=1 skips it.
if [ -z "${WITHOUT_SHORTCUTS:-}" ] && xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
  AI="build/app-intents"
  rm -rf "$AI"; mkdir -p "$AI"
  SDK="$(xcrun --show-sdk-path --sdk macosx)"
  SRC="$PWD/Sources/MacApp/ShortcutsActions.swift"
  xcrun swiftc -module-name MacApp -parse-as-library -target arm64-apple-macos14.0 -sdk "$SDK" -wmo -c -o "$AI/actions.o" "$SRC" \
    -Xfrontend -const-gather-protocols-file -Xfrontend "$PWD/Packaging/app-intents-protocols.json" \
    -emit-const-values -emit-const-values-path "$PWD/$AI/MacApp.swiftconstvalues"
  print -r -- "$SRC" > "$AI/sources.txt"
  print -r -- "$PWD/$AI/MacApp.swiftconstvalues" > "$AI/consts.txt"
  xcrun appintentsmetadataprocessor --output "$APP/Contents/Resources" \
    --toolchain-dir "$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")" --module-name MacApp --sdk-root "$SDK" \
    --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" --platform-family macOS --deployment-target 14.0 \
    --target-triple arm64-apple-macos14.0 --source-file-list "$AI/sources.txt" --swift-const-vals-list "$AI/consts.txt" \
    --binary-file "$APP/Contents/MacOS/$EXECUTABLE_NAME" --force --quiet-warnings >/dev/null 2>"$AI/log.txt" \
    || { echo "Shortcuts actions left out (see $AI/log.txt)"; }
  rm -rf "$AI"/actions.o
fi

# App extensions (M9): the Finder menu and toolbar button, Quick Look of archives, Spotlight names. SwiftPM builds
# each as a plain executable starting in _NSExtensionMain; here each is wrapped in an .appex with its Info.plist and
# sandbox entitlements. All of them read the app's choices from Application Support/<bundle id>/Finder; only the
# Finder extension may write there (its hand-off files). WITHOUT_EXTENSIONS=1 leaves them out.
TYPE_IDS="$("$BIN_DIR/MacApp" --print-type-ids "$BUNDLE_ID")"
SHARED="/Library/Application Support/$BUNDLE_ID/Finder/"
# $1 target, $2 bundle id suffix, $3 extension point, $4 principal class, $5 attributes (plist XML), $6 name shown
# in System Settings, $7 entitlements body.
appex() {
  local name="${EXECUTABLE_NAME}$1" dir="$APP/Contents/PlugIns/${EXECUTABLE_NAME}$1.appex"
  mkdir -p "$dir/Contents/MacOS"
  cp "$BIN_DIR/$1" "$dir/Contents/MacOS/$name"
  strip -S -x "$dir/Contents/MacOS/$name" 2>/dev/null
  cat > "$dir/Contents/Info.plist" <<XPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$name")</string>
  <key>CFBundleDisplayName</key><string>$(xml "$6")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID").$2</string>
  <key>CFBundleExecutable</key><string>$(xml "$name")</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
  <key>ArchiverAppBundleID</key><string>$(xml "$BUNDLE_ID")</string>
  <key>ArchiverAppName</key><string>$(xml "$APP_NAME")</string>
  <key>ArchiverURLScheme</key><string>$(xml "$URL_SCHEME")</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>$3</string>
    <key>NSExtensionPrincipalClass</key><string>$4</string>
    <key>NSExtensionAttributes</key><dict>$5</dict>
  </dict>
</dict>
</plist>
XPLIST
  plutil -lint "$dir/Contents/Info.plist" >/dev/null
  cat > "build/$name.entitlements" <<XPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.security.app-sandbox</key><true/>
$7
</dict>
</plist>
XPLIST
}
READ_ALL="  <key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key><array><string>/</string></array>
  <key>com.apple.security.temporary-exception.files.absolute-path.read-only</key><array><string>/Volumes/</string></array>"
if [ -z "${WITHOUT_EXTENSIONS:-}" ]; then
  appex FinderExtension finder com.apple.FinderSync FinderSyncExtension "" "Finder menu" \
    "  <key>com.apple.security.temporary-exception.files.home-relative-path.read-write</key><array><string>$(xml "$SHARED")</string></array>"
  # Quick Look and Spotlight read the archive they are given plus its other parts (.z01, .7z.002), hence read-only
  # access to the home folder and external disks.
  appex QuickLookExtension quicklook com.apple.quicklook.preview PreviewProvider \
    "<key>QLIsDataBasedPreview</key><true/><key>QLSupportedContentTypes</key><array>$TYPE_IDS</array>" "Archive previews" "$READ_ALL"
  # Share › Compress with … from any app (G-A1.7): shared files go to the Compress window.
  appex ShareExtension share com.apple.share-services ShareViewController \
    "<key>NSExtensionActivationRule</key><dict><key>NSExtensionActivationSupportsFileWithMaxCount</key><integer>500</integer></dict>" \
    "Compress with $APP_NAME" \
    "  <key>com.apple.security.temporary-exception.files.home-relative-path.read-write</key><array><string>$(xml "$SHARED")</string></array>"
fi

# Spotlight (G-A8.31): an importer plug-in in Contents/Library/Spotlight, which Spotlight loads into its own indexing
# process. (Spotlight import extensions don't run on macOS: the desk test found ours never called.)
if [ -z "${WITHOUT_EXTENSIONS:-}" ]; then
  nice -n 15 swift build -c "$CONFIG" -j "$JOBS" --product SpotlightImporter
  MDI="$APP/Contents/Library/Spotlight/$EXECUTABLE_NAME.mdimporter"
  mkdir -p "$MDI/Contents/MacOS"
  cp "$BIN_DIR/libSpotlightImporter.dylib" "$MDI/Contents/MacOS/$EXECUTABLE_NAME"
  install_name_tool -id "@loader_path/$EXECUTABLE_NAME" "$MDI/Contents/MacOS/$EXECUTABLE_NAME"
  strip -S -x "$MDI/Contents/MacOS/$EXECUTABLE_NAME" 2>/dev/null
  cat > "$MDI/Contents/Info.plist" <<XPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>$(xml "$EXECUTABLE_NAME")</string>
  <key>CFBundleIdentifier</key><string>$(xml "$BUNDLE_ID").mdimporter</string>
  <key>CFBundleExecutable</key><string>$(xml "$EXECUTABLE_NAME")</string>
  <key>CFBundlePackageType</key><string>BNDL</string>
  <key>CFBundleShortVersionString</key><string>$(xml "$VERSION")</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHumanReadableCopyright</key><string>$(xml "${COPYRIGHT:-}")</string>
  <key>ArchiverAppBundleID</key><string>$(xml "$BUNDLE_ID")</string>
  <key>CFPlugInDynamicRegistration</key><string>NO</string>
  <key>CFPlugInFactories</key><dict>
    <key>A2E90BE8-1909-4B05-8488-2B7C5BBF009A</key><string>GrabwellArchiverImporterFactory</string>
  </dict>
  <key>CFPlugInTypes</key><dict>
    <key>8B08C4BF-415B-11D8-B3F9-0003936726FC</key><array><string>A2E90BE8-1909-4B05-8488-2B7C5BBF009A</string></array>
  </dict>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeRole</key><string>MDImporter</string>
    <key>LSItemContentTypes</key><array>$TYPE_IDS</array>
  </dict></array>
</dict>
</plist>
XPLIST
  plutil -lint "$MDI/Contents/Info.plist" >/dev/null
fi

# Signing: our self-signed "Grabwell Utilities" certificate when this Mac has it, otherwise ad hoc. Nested code
# (the unRAR library, Finder and Quick Look extensions) is signed first, then the app.
SIGN_DIR="${GRABWELL_SIGNING_DIR:-$HOME/.grabwell-signing}"
SIGN_KC="$HOME/Library/Keychains/grabwell-signing.keychain-db"
if [ -f "$SIGN_DIR/keychain-password.txt" ] && [ -f "$SIGN_KC" ]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password.txt")" "$SIGN_KC"
  SIGN_ARGS=(--keychain "$SIGN_KC" --sign "Grabwell Utilities")
else
  SIGN_ARGS=(--sign -)
fi
for lib in "$APP"/Contents/Frameworks/*.dylib(N); do codesign --force "${SIGN_ARGS[@]}" "$lib" >/dev/null; done
# The command-line tool is a second program in Contents/MacOS: it is signed on its own, before the app.
codesign --force "${SIGN_ARGS[@]}" --identifier "$BUNDLE_ID.cli" "$APP/Contents/MacOS/$CLI_NAME" >/dev/null
for imp in "$APP"/Contents/Library/Spotlight/*.mdimporter(N); do codesign --force "${SIGN_ARGS[@]}" "$imp" >/dev/null; done
for ext in "$APP"/Contents/PlugIns/*.appex(N); do
  ent="build/$(basename "$ext" .appex).entitlements"
  if [ -f "$ent" ]; then codesign --force "${SIGN_ARGS[@]}" --entitlements "$ent" "$ext" >/dev/null
  else codesign --force "${SIGN_ARGS[@]}" "$ext" >/dev/null; fi
done
rmdir "$APP/Contents/PlugIns" 2>/dev/null || true
codesign --force "${SIGN_ARGS[@]}" "$APP" >/dev/null
unregister "$APP"
echo "Built $APP"
