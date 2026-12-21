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
# PTQ1_0 Metal kernels (Ternary Bonsai 2.5, Pack of Pups n-gram table). Upstream
# ships the PTQ1_0 type and CPU path (#29672) but still refuses it on Metal; drop
# this patch once upstream llama.cpp ships PTQ1_0 Metal kernels.
ptq1_patch="${repository_root}/Patches/llama.cpp-ptq1_0.patch"
if ! git -C "$llama_root" apply --reverse --check "$ptq1_patch" 2>/dev/null; then
  git -C "$llama_root" apply "$ptq1_patch"
fi
# Qwen4 + Apple Metal/MoE performance cherry-picks not yet upstream (PRs #34110,
# #34015, #34216, #34165; #34226 is merged). Drop each part once it is upstream.
qwen4_perf_patch="${repository_root}/Patches/llama.cpp-qwen4-apple-perf.patch"
if [[ -f "$qwen4_perf_patch" ]] && ! git -C "$llama_root" apply --reverse --check "$qwen4_perf_patch" 2>/dev/null; then
  git -C "$llama_root" apply "$qwen4_perf_patch"
fi
# Clean-room MIT DFlash2 optimizations: preserve recurrent rollback idx across
# seq_cp/seq_keep for 2-branch tree verification, and skip dead anchor row 0 in
# the single-sequence DFlash2 LM head + top_k selector pass.
dflash2_perf_patch="${repository_root}/Patches/llama.cpp-dflash2-perf.patch"
if [[ -f "$dflash2_perf_patch" ]] && ! git -C "$llama_root" apply --reverse --check "$dflash2_perf_patch" 2>/dev/null; then
  git -C "$llama_root" apply "$dflash2_perf_patch"
fi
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
