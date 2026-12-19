#!/bin/bash
set -eu
cd "$(dirname "$0")/../app"
swift build --build-tests
bin=$(swift build --show-bin-path)

frameworks=$bin
if [ -d "$bin/FanMonitor.swiftmodule" ]; then
    # Swift Build exports the testable executable with its entry point renamed, so the harness can supply main.
    frameworks="$bin/ExecutableModules"
    objects=("$frameworks"/FanMonitor-*-testable.o)
    if [ "${#objects[@]}" -ne 1 ] || [ ! -f "${objects[0]}" ]; then
        echo "Expected one testable FanMonitor object in $frameworks" >&2
        exit 1
    fi
    objects+=("$bin/CSMC.o" "$bin/CAudioListener.o")
    # Import the C headers without depending on Swift Build's intermediates directory.
    for module in CSMC CAudioListener; do
        printf 'module %s { umbrella "%s/Sources/%s/include" export * }\n' "$module" "$PWD" "$module"
    done > "$1.modulemap"
    imports=(-I "$bin" -Xcc "-fmodule-map-file=$1.modulemap")
else
    # Older SwiftPM versions export the module and link file list in the native build layout.
    imports=(-I "$bin/Modules" -I "$bin/CSMC.build" -I "$bin/CAudioListener.build")
    objects=(@"$bin/FanMonitor.product/Objects.LinkFileList")
fi

swiftc -parse-as-library -swift-version 6 -g "${imports[@]}" -F "$frameworks" \
  -Xlinker -rpath -Xlinker "$frameworks" -import-objc-header ../sim/resources.h \
  Tests/FanMonitorTests/{RingBuilder,Samples,AwakeFake}.swift ../sim/app-soak.swift "${objects[@]}" -o "$1"
