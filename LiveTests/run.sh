#!/bin/sh
# Builds the live test app, signed for the iCloud container, and runs the PublicStorage check against CloudKit's development
# environment. Exits 0 when it passes, 1 on a failure, 2 when iCloud cannot be reached.
set -e
cd "$(dirname "$0")"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# The package follows branches, so resolve them fresh each run rather than from the revisions Xcode last pinned.
rm -f SwiftRecordsLive.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
xcodebuild -project SwiftRecordsLive.xcodeproj -scheme SwiftRecordsLive -configuration Debug \
    -derivedDataPath .build/DerivedData -allowProvisioningUpdates -skipMacroValidation -skipPackagePluginValidation \
    build -quiet
exec .build/DerivedData/Build/Products/Debug/SwiftRecordsLive.app/Contents/MacOS/SwiftRecordsLive
