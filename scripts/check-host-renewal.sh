#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/host-renewal-tests
core_objects=()
for name in applecerts buf cms crypto der fs macho p12 plist resources sha sign x509 zip; do
  clang -O2 -Wno-unused-function -Wno-unused-parameter -Wno-sign-compare \
    -ILiveContainerSwiftUI/Vendor/SayoSignCore/include \
    -ILiveContainerSwiftUI/Vendor/SayoSignCore/src \
    -c "LiveContainerSwiftUI/Vendor/SayoSignCore/src/$name.c" \
    -o "build/host-renewal-tests/$name.o"
  core_objects+=("build/host-renewal-tests/$name.o")
done
xcrun swiftc \
  -framework Security -framework CryptoKit -lz \
  -import-objc-header LiveContainerSwiftUI/Vendor/SayoSignCore/include/sayo.h \
  LiveContainerSwiftUI/Utilities/IOSVMHostRenewal.swift \
  LiveContainerSwiftUI/Utilities/IOSVMAppleIDProvisioning.swift \
  LiveContainerSwiftUI/Utilities/IOSVMHostSigning.swift \
  TestTools/Tests/HostRenewalTests.swift \
  "${core_objects[@]}" \
  -o build/host-renewal-tests/HostRenewalTests
build/host-renewal-tests/HostRenewalTests
