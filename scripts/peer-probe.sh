#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=.build/peer-probe
mkdir -p "$dir"
export MACOSX_DEPLOYMENT_TARGET=13.0
clang -fobjc-arc -ISources/VirtualKit/include -c Sources/VirtualKit/VirtualKit.m -o "$dir/virtual.o"
echo "module VirtualKit { header \"$PWD/Sources/VirtualKit/include/VirtualKit.h\" export * }" > "$dir/module.modulemap"
sources=()
for f in Sources/LumaLink/*.swift; do
    [[ $f == */App.swift ]] || sources+=("$f")
done
swiftc -O -D DEBUG -I "$dir" "${sources[@]}" scripts/PeerProbe.swift "$dir/virtual.o" -o "$dir/peer-probe"
"$dir/peer-probe" "$@"
