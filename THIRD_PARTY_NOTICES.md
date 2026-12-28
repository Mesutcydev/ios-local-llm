# Third-party notices

The top-level MIT license covers original iOS Local LLM code and documentation. It
does not replace the licenses of the components below.

## Source included in this repository

| Component | Location | License |
| --- | --- | --- |
| FastVLM sample implementation | `IOSLocalLLM/Services/FastVLM.swift` | [Apple Sample Code License](LICENSES/Apple-Sample-Code-License.txt) |
| MLX Stable Diffusion implementation | `IOSLocalLLM/Vendor/StableDiffusion/` | [MIT](IOSLocalLLM/Vendor/StableDiffusion/LICENSE) |
| CMU Pronouncing Dictionary | `IOSLocalLLM/Resources/Voice/cmudict.txt` | [CMUdict license](IOSLocalLLM/Resources/Voice/LICENSE) |
| thinking-orbs adaptations | `Packages/VoiceAgentOrb/` | [MIT](ThirdParty/thinking-orbs/LICENSE) |

The MIT license for iOS Local LLM applies only to the original changes and
integration around these components.

The Hugging Face metadata helpers, model-storage recovery, and installed-build
entitlement policies adapted from the sibling OnDevice Core project retain
the same MIT copyright notice in the root `LICENSE` (2026 Mesut and iOS Local
LLM contributors). Source revisions, selected files, and adaptation details
are recorded in [Docs/COREAI_COMPARISON.md](Docs/COREAI_COMPARISON.md).
The neutral theme, shared screen controls, and Models library presentation
are also adapted from the sibling OnDevice Core working tree at base revision
`6b145d5cfece26a244141582c4f38e62934a085e` (20 October 2026). They retain the
same root MIT notice; no sibling runtime, model weights, artwork, or additional
dependencies are included in this design adaptation.

## Git submodules

| Component | Upstream | License |
| --- | --- | --- |
| llama.cpp `075e6c75d` (`075e6c75d97b12089026c8cfa78256ae3ba183da`) | <https://github.com/ggml-org/llama.cpp> | MIT |
| whisper.cpp | <https://github.com/ggerganov/whisper.cpp> | MIT |

Each submodule retains its upstream notices and license.

## Direct package dependencies

iOS Local LLM resolves these dependencies through Swift Package Manager or
CocoaPods. Their source and license files are not copied into this repository.

| Dependency | Source | License |
| --- | --- | --- |
| MLX Swift (PrismML fork) | <https://github.com/PrismML-Eng/mlx-swift> | MIT |
| MLX Swift LM | <https://github.com/ml-explore/mlx-swift-lm> | MIT |
| swift-transformers-mlx 0.2.0 | <https://github.com/DePasqualeOrg/swift-transformers-mlx> | Apache-2.0 |
| ONNX Runtime 1.23.0 | <https://github.com/microsoft/onnxruntime> | MIT |

Transitive packages are recorded in `Package.resolved` and retain their own
licenses in their source distributions. The source-distribution inventory is
also recorded in [SBOM.spdx.json](SBOM.spdx.json).

## Bundled fonts

| Component | Location | License |
| --- | --- | --- |
| OpenMono monospace family (Regular, Medium, SemiBold, Bold) | `IOSLocalLLM/Resources/Fonts/` | [SIL Open Font License 1.1](LICENSES/OpenMono-SIL-OFL-1.1.txt) |

OpenMono v1.001 ([anomalyco/openmono](https://github.com/anomalyco/openmono)) is
the monospace typeface used across the app's technical and data surfaces. It is
redistributed in the iOS bundle under the SIL Open Font License 1.1 with the
reserved font name intact; the full license text ships with the app and is
linked from the in-app Attributions screen (Settings → Legal → Attributions).

## App artwork

The silver eye app icon and matching in-app logo were supplied by the project
maintainer on 5 September 2026 for use as the app's branding. The checked-in
images are resized copies of that supplied artwork, not assets obtained from
a third-party catalog.

## Model family brand icons

| Component | Location | License |
| --- | --- | --- |
| LobeHub AI/LLM brand SVG icons (`@lobehub/icons-static-svg` v1.70.0 `qwen-color`, v1.107.0 other families) | `IOSLocalLLM/Assets.xcassets/ModelLogos/` | [MIT](LICENSES/Lobe-Icons-MIT.txt) |

The SVG icon files in `IOSLocalLLM/Assets.xcassets/ModelLogos/` are sourced
from [lobehub/lobe-icons](https://github.com/lobehub/lobe-icons) under the MIT
License (`LICENSES/Lobe-Icons-MIT.txt`) and normalized to explicit 24×24 SVG
dimensions for Xcode asset compilation. They are used solely for nominative
identification of the corresponding model families inside the app; the
respective organizations retain all trademark rights and do not endorse or
sponsor iOS Local LLM.

## Models and generated artifacts not included

Downloaded language, vision, speech, and image-generation models are separate
works. Their license is shown in the model catalog or at the download source.
Do not assume that a model is open source merely because its loader is.

The following are deliberately excluded from Git:

- Apple FastVLM weights and derived Core ML artifacts (Apple Machine Learning
  Research Model License; research use only)
- SmolVLM GGUF weights
- KittenTTS, Kokoro, and Silero compiled model artifacts
- Generated llama.cpp and whisper.cpp XCFrameworks
- CocoaPods, Ruby bundles, archives, installers, and signing material

Anyone redistributing a build is responsible for reviewing and satisfying the
licenses of every model and binary they add.

### Ternary Bonsai 2.5 27B (optional GGUF download)

- Publisher: [PrismML](https://huggingface.co/prism-ml/Ternary-Bonsai-2.5-27B-GGUF),
  revision `f71afa90d5f8f07f0518b6105eaf9b50e2c6d210`.
- The text preset selects `Ternary-Bonsai-2.5-27B-PTQ1_0.gguf`
  (5,993,834,848 bytes), `LICENSE` and `NOTICE.txt` at that revision.
- License: [Apache-2.0](LICENSES/Models/PrismML-Bonsai-2.5-27B-GGUF/LICENSE).
  The verbatim [publisher notice](LICENSES/Models/PrismML-Bonsai-2.5-27B-GGUF/NOTICE.txt)
  retains the Qwen3.8-27B and MTP-head provenance. Both are bundled in the
  in-app notices. Model weights remain outside Git.
- PTQ1_0 loads through `Patches/llama.cpp-ptq1_0.patch` (MIT), applied to the
  pinned llama.cpp before the native build: upstream llama.cpp PR #29672
  (PTQ1_0 format and CPU) plus the Metal kernels from PrismML's MIT-licensed
  llama.cpp fork (`PrismML-Eng/llama.cpp`, branch `prism`). This integration
  does not include the publisher's Python runtime.

### Qwen4-35B-A3B (optional GGUF downloads)

- Compact preset (`qwen4-35b-a3b-iq1-gguf`, high-memory iPhone/iPad & Mac):
  Publisher [Unsloth](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF)
  (quantized from [Qwen/Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B)),
  revision `85a51187d937d87d799be9a10fa30732ee31432c`. Selects the two-shard
  `UD-IQ1_S` package (`UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00001-of-00002.gguf`,
  `UD-IQ1_S/Qwen4-35B-A3B-UD-IQ1_S-00002-of-00002.gguf`, and `LICENSE`,
  21,272,346,168 bytes total) at that revision.
- High-precision Mac preset (`qwen4-35b-a3b-gguf`, Mac only):
  Publisher [ggml-org](https://huggingface.co/ggml-org/Qwen4-35B-A3B-GGUF)
  (quantized from [Qwen/Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B)),
  revision `d41263c4956a3c8eaec6b6f3b7139b0f82fb7f2e`. Selects the three-shard
  `Q4_K_M` package (`Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf` through
  `00003-of-00003.gguf`, 32,897,838,496 bytes total) at that revision.
- DFlash2 presets (`*-dflash2-gguf`) add one speculative drafter to the
  packages above: [maternion/Qwen4-35B-A3B-DFlash2-GGUF](https://huggingface.co/maternion/Qwen4-35B-A3B-DFlash2-GGUF),
  revision `7be07e1b0043b6de7365249638ff8444041f6c9c`
  (`Qwen4-35B-A3B-DFlash2-Q4_K_M.gguf` and `README.md`, 240,361,587 bytes
  total), quantized from
  [incoai/Qwen4-35B-A3B-DFlash2](https://huggingface.co/incoai/Qwen4-35B-A3B-DFlash2),
  a fine-tune of
  [RadixArk/Qwen4-35B-A3B-Dflash2](https://huggingface.co/RadixArk/Qwen4-35B-A3B-Dflash2).
  Its model card states Apache-2.0.
- Build 240 instead downloaded
  [agentionai/Qwen4-35B-A3B-DFlash2-GGUF](https://huggingface.co/agentionai/Qwen4-35B-A3B-DFlash2-GGUF),
  revision `d52abbfbc84a6db3ec9b31968b98d56da84a3691`
  (`Qwen4-35B-A3B-DFlash2-Q8_0.gguf` and `LICENSE`, Apache-2.0), a conversion of
  the same RadixArk drafter. Later builds still use that file where it is
  already installed, but no longer download it.
- License: [Apache-2.0](LICENSES/Apache-2.0.txt). Model weights remain outside
  Git.
- Runtime: native Qwen 4 (`qwen4exp`, `qwen4` pre-tokenizer, lazy PLE, and
  `qwen3vl_merger` vision projector) support ships directly in the pinned
  `ThirdParty/llama.cpp` submodule (`075e6c75d`).

### Pack of Pups (optional GGUF download)

- Preset (`pack-of-pups-q2k-gguf`, high-memory iPhone/iPad & Mac): self-hosted
  at [Hugme06/Pack-of-Pups-GGUF](https://huggingface.co/Hugme06/Pack-of-Pups-GGUF),
  revision `364d0f8aa8e71092dfddc8c2fe13369fb9beda31`. Selects four shards
  (`Pack-of-Pups-Q2_K-00001-of-00004.gguf` through `00004-of-00004.gguf`) and
  `LICENSE`, 18,641,671,064 bytes total, at that revision.
- Source: [LoyalAI/Pack-of-Pups](https://huggingface.co/LoyalAI/Pack-of-Pups)
  @ `0fd0bfd5`, a ternary fine-tune of
  [Qwen/Qwen4-35B-A3B](https://huggingface.co/Qwen/Qwen4-35B-A3B), via the
  container repack
  [DogukanUrker/Pack-of-Pups-PTQ1_S-GGUF](https://huggingface.co/DogukanUrker/Pack-of-Pups-PTQ1_S-GGUF)
  @ `e74a73f3`. The routed experts were un-rotated and re-quantized to Q2_K;
  all other tensors are unchanged.
- License: [Apache-2.0](LICENSES/Apache-2.0.txt) (Loyal's `LICENSE` ships in
  the download). Model weights remain outside Git.

### MiniCPM5-15B-A2.5B (optional GGUF download)

- Preset (`minicpm5-15b-a2.5b-gguf`, high-memory iPhone/iPad & Mac):
  Publisher [OpenBMB](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B-GGUF)
  (quantized from [openbmb/MiniCPM5-15B-A2.5B](https://huggingface.co/openbmb/MiniCPM5-15B-A2.5B)),
  revision `9f0e57b2c67d789c4d746ea10090653fa37886c9`. Selects
  `MiniCPM5-15B-A2.5B-Q4_K_M.gguf` (9,115,883,936 bytes) at that revision.
- License: [Apache-2.0](LICENSES/Apache-2.0.txt). Model weights remain outside
  Git.
- Runtime: native MiniCPM5 MoE (`minicpm5_moe`, `minicpm5` pre-tokenizer)
  support ships directly in the pinned `ThirdParty/llama.cpp` submodule
  (`075e6c75d`).

### Official KittenTTS 0.8 variants

The optional ONNX voice catalog pins these KittenML repositories:

| Repository | Revision | Model-card license |
| --- | --- | --- |
| [kitten-tts-micro-0.8](https://huggingface.co/KittenML/kitten-tts-micro-0.8) | `1ccf72b2c2048fd17efac7de2fab32d10e225084` | Apache-2.0 |
| [kitten-tts-nano-0.8-int8](https://huggingface.co/KittenML/kitten-tts-nano-0.8-int8) | `84781d74e29ee25217551556398b42f80593a813` | Apache-2.0 |
| [kitten-tts-mini-0.8](https://huggingface.co/KittenML/kitten-tts-mini-0.8) | `c02725660cea441db4c383af69f1f26f5cd00947` | Apache-2.0 |

The model cards at these exact revisions declare Apache-2.0. Their verbatim
cards are preserved in `LICENSES/KittenTTS-MODEL-CARDS.txt`, with the license in
`LICENSES/Apache-2.0.txt`; both are included in the in-app notices. The pinned
repository inventories contain no separate LICENSE, NOTICE, or COPYING files.
Downloaded weights and voice arrays remain outside Git. Review new revisions
and preserve any additional notices before redistributing them.

### Paradee-8M and Supertonic 3 voices

The optional ONNX voice downloads pin these repositories:

| Repository | Revision | Selected artifacts | License |
| --- | --- | --- | --- |
| [Paradee-8M-v1.2](https://huggingface.co/sahilmahendrakar/Paradee-8M-v1.2) | `ed2934d4df8a4fd891e29584c5e1104649409765` | `onnx/paradee_int8.onnx`, `config.json`, `LICENSE` | Apache-2.0 |
| [supertonic-3](https://huggingface.co/Supertone/supertonic-3) | `3cadd1ee6394adea1bd021217a0e650ede09a323` | `onnx/`, `voice_styles/`, `LICENSE` | BigScience Open RAIL-M |

Paradee's license is in `LICENSES/Apache-2.0.txt`. Supertonic 3's Open RAIL-M
text is retained verbatim in `LICENSES/Supertonic-3-OpenRAIL-M.txt` and in the
in-app notices. It permits use and redistribution, but its Attachment A
use-based restrictions apply to anyone using the model and must be passed on
with any redistribution. The Supertonic inference port follows the archived
MIT reference at github.com/supertone-oss-archive/supertonic. Weights remain
outside Git and downloads remain user-initiated.

### SDXL Turbo and SD-Turbo

**Powered by Stability AI.** These optional image models use the Stability AI
Community License dated 5 July 2024. Commercial use requires registration and
revenue eligibility under that agreement, or a separate enterprise agreement;
the app's availability in the store does not establish that eligibility.

The identical license text was retrieved from these exact upstream revisions:

- `stabilityai/sdxl-turbo`: `71153311d3dbb46851df1931d3ca6e939de83304`
- `stabilityai/sd-turbo`: `b261bac6fd2cf515557d5d0707481eafa0485ec2`

Sources are each repository's `LICENSE.md` on Hugging Face. The retained license
SHA-256 is `d6f6b1a4dce5c852bd6d7d9482d002baf0ccdb71e662250b73be9eec8764ee8d`.
The agreement is preserved in
[`LICENSES/Stability-AI-Community-License.txt`](LICENSES/Stability-AI-Community-License.txt)
and its required attribution in
[`LICENSES/Stability-AI-NOTICE.txt`](LICENSES/Stability-AI-NOTICE.txt).
Both are included in the app's bundled license document. Model weights remain
outside the source distribution. New Turbo downloads use these pinned revisions;
existing installed models are retained. These snapshots do not certify the
licenses of the other image models or the developer's commercial eligibility.

### Local generated-image safety classifier

Release builds include a Core ML conversion of the MobileNet v2 1.4/224 model
from [GantMan/nsfw_model release 1.1.0](https://github.com/GantMan/nsfw_model/releases/tag/1.1.0).
The classifier is MIT-licensed; its TensorFlow Hub MobileNet backbone comes
from the [Apache-2.0 TensorFlow Models project](https://github.com/tensorflow/models/blob/master/LICENSE).
Full notices are retained in `LICENSES/Image-Safety-Model-MIT.txt`
and `LICENSES/Apache-2.0.txt` and included in the bundled license document.
The release archive SHA-256 is
`57278dd5a158b7ad8cb4f8d32f26c5f836d0d038044a2119f76fecff7aa241e9`;
the frozen graph SHA-256 is
`5b59e8562d54c53d5948a9fc25d0c3d9b27e4797026ca7cb0248fb20f0e09987`.
Conversion preserves the upstream class order and is checked against a NumPy
evaluation of its original frozen graph. The weights and generated Core ML
resources remain outside Git. See `Docs/IMAGE_CONTENT_SAFETY.md` for preparation,
limitations, and the additional release evaluation requirement.

The consumer app does not offer FastVLM research weights. The Apple sample-code
license does not grant permission to ship those weights or derived encoders.

Full resolved package licenses, embedded dependency notices, native runtime
licenses, and the Silero VAD notice are preserved in
[`IOSLocalLLM/Resources/ThirdPartyLicenses.txt`](IOSLocalLLM/Resources/ThirdPartyLicenses.txt)
and included in the app's Attributions screen. Regenerate after resolving or
updating dependencies:

```bash
python3 scripts/generate_bundle_notices.py --package-checkouts /path/to/SourcePackages/checkouts
```

The generator rejects package checkouts that do not match `Package.resolved`.
It does not certify licenses of arbitrary user-downloaded models.

ONNX Runtime 1.23.0 is resolved from the official `onnxruntime-objc` and
`onnxruntime-c` CocoaPods (Microsoft, MIT), consumed as vendored pods under
`vendor/onnxruntime-1.23.0/` and staged by `scripts/fetch_onnxruntime_pods.sh`.
The archive downloads come from a community mirror
(`BasedHardware/omi` release `mobile-build-deps-onnx-1.23.0`) pinned by SHA-256
because the upstream `download.onnxruntime.ai` host currently serves a
mismatched TLS certificate and 404s for every pod archive. The runtime
environment disables optional POSIX telemetry before initialization with
`ORT_DISABLE_TELEMETRY=1`. The upstream license from the resolved pod is
preserved in
[`LICENSES/ONNX-Runtime-MIT.txt`](LICENSES/ONNX-Runtime-MIT.txt).

### Core AI text runtime (Apple coreai-models)

- Source: https://github.com/apple/coreai-models
- Revision: `938d0b8943b942ce66438b94ab017c5631d1aef4`, with the reference project's documented runtime patches (see `Packages/CoreAITextRuntime/COREAI_PIN_PATCH.md`).
- License: BSD-3-Clause; full text in `LICENSES/CoreAI-Models-BSD-3-Clause.txt` and the vendored package's `LICENSE`.
- Scope: text-generation source only, no model weights or generated artifacts. iOS Local LLM adds iOS 27 availability guards and physical-device-only compilation, offline tokenizer resolution, and content-safe diagnostics.
- XGrammar: https://github.com/mlc-ai/xgrammar at `4d145cc13d878c751ebeed36af1c013074be76bc` (Apache-2.0), used by the C grammar bridge. Full license text is in `LICENSES/Apache-2.0.txt`; resolved dependency notices are included in `IOSLocalLLM/Resources/ThirdPartyLicenses.txt`. The bundled DLPack 0.8 header (Copyright 2017 by Contributors) is Apache-2.0; its source header attribution is preserved.
- Model packs are explicit user downloads and retain their own model licenses; they are not redistributed with this source.

Core AI download catalog: the 15 exposed Qwen, MiniCPM5, Granite, and Nanbeige
conversions are pinned by commit in `CoreAIZooCatalog.swift`. Their pinned model
cards declare Apache-2.0; metadata and tokenizer configuration were checked on
2026-10-26. Full runtime/device validation is separate from artifact validation.
The catalog links each exact source subtree and downloads retain license files.

### Liquid AI LFM3

Optional GGUF downloads use Liquid AI's official repositories at these revisions:

| Repository | Revision | Selected artifacts |
| --- | --- | --- |
| [LFM3-1.7B-GGUF](https://huggingface.co/LiquidAI/LFM3-1.7B-GGUF) | `b3f2ae5d73cd3c91bf40e8ba752c648aa05dffdf` | `LFM3-1.7B-QAD-Q4_0.gguf`, `LICENSE` |
| [LFM3-VL-2B-GGUF](https://huggingface.co/LiquidAI/LFM3-VL-2B-GGUF) | `7c3b4a43c9023e80bf234fec5e826a3365c8dda8` | `LFM3-VL-2B-QAD-Q4_0.gguf`, `mmproj-LFM3-VL-2B-Q8_0.gguf`, `LICENSE` |

Both use the LFM Open License v1.0, retained in
[`LICENSES/LFM-Open-License-v1.0.txt`](LICENSES/LFM-Open-License-v1.0.txt)
and the bundled notices. The two upstream texts differ only in whitespace.
Redistribution is permitted subject to the agreement; commercial use at or
above its $10 million annual-revenue threshold requires a separate license.
Weights remain outside Git and downloads remain user-initiated. These model
licenses are separate from the app's MIT license.

The app uses a bounded 4K context for text and single-image vision. Audio/Omni accept up to 30 seconds of 16 kHz mono input and generate
24 kHz speech in Voice mode. Native XML tool calls use the existing tool
validation and approvals. Video input is not enabled by these catalog entries. The current default model is unchanged.

Additional LFM3 GGUF packages use the same reviewed LFM Open License v1.0:

| Repository | Revision | Selected artifacts |
| --- | --- | --- |
| [LFM3-Audio-2B-GGUF](https://huggingface.co/LiquidAI/LFM3-Audio-2B-GGUF) | `02355c1a141e464a064f2ab2c276638dbcb7f38a` | `LFM3-Audio-2B-Q4_K_M.gguf`, `mmproj-LFM3-Audio-2B-Q4_K_M.gguf`, `LICENSE` |
| [LFM3-Omni-2B-GGUF](https://huggingface.co/LiquidAI/LFM3-Omni-2B-GGUF) | `3d29af2ad166f8299c2d820937e47dc0add20ffc` | `LFM3-Omni-2B-Q4_K_M.gguf`, `mmproj-LFM3-Omni-2B-Q4_K_M.gguf`, `LICENSE` |

Both license texts match the retained LFM license apart from whitespace.
The runtime pin includes the merged upstream Audio/Omni integration (#31257).

Optional DFlash2 speculative-decoding drafter GGUF packages from the
`LiquidAI/lfm3-drafters` collection use the same reviewed LFM Open License v1.0
(whitespace-identical to `LICENSES/LFM-Open-License-v1.0.txt`):

| Repository | Revision | Selected artifacts |
| --- | --- | --- |
| [LFM3-1.7B-DFlash2-GGUF](https://huggingface.co/LiquidAI/LFM3-1.7B-DFlash2-GGUF) | `d061c25fbbc1c516a1e0ff077e0195bf860d2277` | `LFM3-1.7B-DFlash2-Q4_0.gguf`, `LICENSE` |
| [LFM3-VL-2B-DFlash2-GGUF](https://huggingface.co/LiquidAI/LFM3-VL-2B-DFlash2-GGUF) | `029d22bdaef815fd6ec44e9a6b01521b947a1729` | `LFM3-VL-2B-DFlash2-Q4_0.gguf`, `LICENSE` |

DFlash2 speculative decoding runs natively through the pinned MIT
`ThirdParty/llama.cpp` runtime (`075e6c75d`).

## Liquid AI lfm3-metal engine

[`ThirdParty/lfm3-metal`](ThirdParty/lfm3-metal/README.md) contains source code
from <https://github.com/Liquid4All/lfm3-metal> at commit
`2ac2333bb1f6509d193813f2d3620618c7a16dfc`, partly modified, and code derived
from it. The whole folder is under the LFM Open License v1.0
([`LICENSE`](ThirdParty/lfm3-metal/LICENSE)), **not** MIT, with the same
$10 million annual-revenue threshold for commercial use as the weights above.
Its README lists the changes. The app uses it for LFM3-1.7B with DFlash2 on
Apple10 GPUs with iOS 27, and llama.cpp everywhere else.
