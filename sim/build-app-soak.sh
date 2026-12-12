#!/bin/bash
set -eu
cd "$(dirname "$0")/../app"
swift build
bin=$(swift build --show-bin-path)
swiftc -parse-as-library -swift-version 6 -g -I "$bin/Modules" -I "$bin/CSMC.build" -I "$bin/CAudioListener.build" -F "$bin" \
  -Xlinker -rpath -Xlinker "$bin" -import-objc-header ../sim/resources.h \
  Tests/FanMonitorTests/{RingBuilder,Samples,AwakeFake}.swift ../sim/app-soak.swift @"$bin/FanMonitor.product/Objects.LinkFileList" -o "$1"
