#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/macstat-cli-test-build.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT

swiftc -parse-as-library -emit-library -emit-module -enable-testing -module-name MacStat \
    MacStat/MacStat/*.swift \
    -emit-module-path "$test_dir/MacStat.swiftmodule" -o "$test_dir/libMacStat.dylib"
for test_name in SettingsCLITests StatsSamplingTests SystemReaderTests T3KeepAwakeTests; do
    swiftc -parse-as-library "Tests/$test_name.swift" \
        -I "$test_dir" -L "$test_dir" -lMacStat \
        -Xlinker -rpath -Xlinker "$test_dir" -o "$test_dir/$test_name"
    "$test_dir/$test_name"
done
