#!/bin/bash
# Shared toolchain helpers, sourced by build_app.sh and run_dev.sh.
#
# macOS 27+ SDKs declare SwiftUI's @State / @Entry as macros implemented by SwiftUIMacros, a compiler
# plugin that ships only with Xcode. Package.swift points the compiler at Xcode's plugin when it is
# installed. Without Xcode, fall back to the Command Line Tools' macOS 26 SDK (property-wrapper @State).

XCODE_SWIFTUI_MACROS="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"
CLT_SDKS="/Library/Developer/CommandLineTools/SDKs"

configure_sdk() {
    # Respect an explicit choice.
    if [ -n "${SDKROOT:-}" ]; then
        return 0
    fi
    if [ -f "$XCODE_SWIFTUI_MACROS" ] && [ -z "${VOICEBOX_NO_SDK_WORKAROUND:-}" ]; then
        return 0
    fi
    local sdk
    for sdk in "$CLT_SDKS/MacOSX26.sdk" "$CLT_SDKS/MacOSX15.sdk" "$CLT_SDKS/MacOSX14.sdk"; do
        if [ -d "$sdk" ]; then
            export SDKROOT="$sdk"
            printf '    (Xcode SwiftUI macros not found; building against %s)\n' "$(basename "$sdk")"
            return 0
        fi
    done
}
