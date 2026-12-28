#!/usr/bin/env bash

# Reproducibly build the native llama.cpp and whisper.cpp XCFrameworks from
# pinned submodules. Generated frameworks remain ignored by Git.

set -euo pipefail

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
include_catalyst=0

if [[ "${1:-}" == "--with-catalyst" ]]; then
  include_catalyst=1
elif [[ $# -gt 0 ]]; then
  echo "usage: $0 [--with-catalyst]" >&2
  exit 64
fi

git -C "$repository_root" submodule update --init --recursive

llama_root="${repository_root}/ThirdParty/llama.cpp"
# Apply required llama.cpp patches, failing loudly if any patch file is missing:
# - llama.cpp-ptq1_0.patch: PTQ1_0 Metal kernels (Ternary Bonsai 2.5, Pack of
#   Pups n-gram table); drop once upstream ships PTQ1_0 Metal kernels.
# - llama.cpp-qwen4-apple-perf.patch: Qwen4 + Apple Metal/MoE performance
#   cherry-picks not yet upstream (PRs #34110, #34015, #34216, #34165).
# - llama.cpp-dflash2-perf.patch: Clean-room MIT DFlash2 optimizations
#   (preserve recurrent rollback idx across seq_cp/seq_keep for 2-branch tree
#   verification, and skip dead anchor row 0 in single-sequence DFlash2 LM head).
expected_patches=(
  "${repository_root}/Patches/llama.cpp-ptq1_0.patch"
  "${repository_root}/Patches/llama.cpp-qwen4-apple-perf.patch"
  "${repository_root}/Patches/llama.cpp-dflash2-perf.patch"
)
for patch_file in "${expected_patches[@]}"; do
  if [[ ! -f "$patch_file" ]]; then
    echo "error: required llama.cpp patch is missing: $patch_file" >&2
    exit 1
  fi
  if ! git -C "$llama_root" apply --reverse --check "$patch_file" 2>/dev/null; then
    git -C "$llama_root" apply "$patch_file"
  fi
done
if [[ -e "${llama_root}/build-apple/llama.xcframework" ]]; then
  echo "error: generated llama.xcframework already exists; remove it before rebuilding" >&2
  exit 1
fi
if [[ -e "${repository_root}/ThirdParty/whisper.cpp/build-apple/whisper.xcframework" ]]; then
  echo "error: generated whisper.xcframework already exists; remove it before rebuilding" >&2
  exit 1
fi

echo "==> Building llama.cpp iOS XCFramework"
(cd "$llama_root" && ./build-xcframework.sh ios-sim ios-device)

echo "==> Building whisper.cpp iOS XCFramework"
"${repository_root}/scripts/native/build_whisper_ios.sh"

if [[ "$include_catalyst" == 1 ]]; then
  "${repository_root}/scripts/native/build_catalyst_slice.sh" llama
  "${repository_root}/scripts/native/build_catalyst_slice.sh" whisper
fi

echo "==> Native frameworks are ready"
