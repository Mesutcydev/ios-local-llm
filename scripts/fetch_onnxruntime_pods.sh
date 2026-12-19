#!/usr/bin/env bash
#
# Stage the pinned ONNX Runtime 1.23.0 CocoaPods under vendor/onnxruntime-1.23.0.
#
# `Podfile` consumes `onnxruntime-c` and `onnxruntime-objc` from that gitignored
# directory. The CocoaPods trunk specs download their archives from
# https://download.onnxruntime.ai, which currently serves a *.azureedge.net
# certificate and returns 404 for every archive, so a clean checkout cannot
# resolve the pods from the registry.
#
# This script downloads the two 1.23.0 pod archives from the pinned
# BasedHardware/omi pre-release mirror (`mobile-build-deps-onnx-1.23.0`),
# verifies their SHA-256 digests, extracts them, and copies the tracked local
# podspecs from scripts/onnxruntime-podspecs/. Replace the mirror base and
# digests if Microsoft restores the official host.

set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
vendor_root="$repository_root/vendor/onnxruntime-1.23.0"
spec_root="$repository_root/scripts/onnxruntime-podspecs"
release_base="https://github.com/BasedHardware/omi/releases/download/mobile-build-deps-onnx-1.23.0"

if [[ -f "$vendor_root/onnxruntime-c/onnxruntime-c.podspec.json" \
   && -d "$vendor_root/onnxruntime-c/onnxruntime.xcframework" \
   && -f "$vendor_root/onnxruntime-objc/onnxruntime-objc.podspec.json" \
   && -d "$vendor_root/onnxruntime-objc/objectivec" ]]; then
  echo "Vendored ONNX Runtime 1.23.0 pods already present at $vendor_root"
  exit 0
fi

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

download_and_verify() {
  local name="$1" expected="$2" url="$3" destination="$4"
  echo "Downloading $name..."
  curl -fsSL --retry 3 --retry-delay 2 -o "$destination" "$url"
  local actual
  actual="$(sha256_of "$destination")"
  if [[ "$actual" != "$expected" ]]; then
    echo "error: SHA-256 mismatch for $name" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    rm -f "$destination"
    exit 1
  fi
}

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

download_and_verify \
  "pod-archive-onnxruntime-c-1.23.0.zip" \
  "9da435985bbdc61af74ad39e932b036b748e25a9245d28aed251b2bcc0bd813d" \
  "$release_base/pod-archive-onnxruntime-c-1.23.0.zip" \
  "$tmp/onnxruntime-c.zip"

download_and_verify \
  "pod-archive-onnxruntime-objc-1.23.0.zip" \
  "6b70a6fbb362ccc2100da1a3a99be8f048ed76ad269e472d1db58741f86dd330" \
  "$release_base/pod-archive-onnxruntime-objc-1.23.0.zip" \
  "$tmp/onnxruntime-objc.zip"

rm -rf "$vendor_root"
mkdir -p "$vendor_root/onnxruntime-c" "$vendor_root/onnxruntime-objc"
unzip -q "$tmp/onnxruntime-c.zip" -d "$vendor_root/onnxruntime-c"
unzip -q "$tmp/onnxruntime-objc.zip" -d "$vendor_root/onnxruntime-objc"
cp "$spec_root/onnxruntime-c.podspec.json" "$vendor_root/onnxruntime-c/"
cp "$spec_root/onnxruntime-objc.podspec.json" "$vendor_root/onnxruntime-objc/"

echo "Staged ONNX Runtime 1.23.0 pods at $vendor_root"
