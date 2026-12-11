#!/usr/bin/env bash
# Runs the test suite.
#
# With only the Command Line Tools installed, SwiftPM does not always pass the
# Swift Testing macro plugin to the compiler, and the build then fails with
# "plugin for module 'TestingMacros' not found". Loading the plugin explicitly
# avoids that. With full Xcode selected the plain `swift test` works too.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

plugin="$(xcode-select -p 2>/dev/null)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [[ -f "$plugin" ]]; then
    exec swift test -Xswiftc -load-plugin-library -Xswiftc "$plugin" "$@"
fi
exec swift test "$@"
