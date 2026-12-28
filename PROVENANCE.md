# Source provenance

This record separates original work from imported or adapted material. It is
not a substitute for the license texts.

## Maintainer attestation

As of 2026-07-29, the maintainer represents that the original project code and
documentation were created for this project or contributed under the MIT
license, except where a file, notice, history entry, or the table below states
otherwise. No App Store signing keys, provisioning profiles, user data, model
weights, generated native frameworks, or private service credentials are part
of the source distribution.

## Known imported or adapted material

| Material | Repository location | Origin | Terms |
| --- | --- | --- | --- |
| FastVLM sample implementation | `IOSLocalLLM/Services/FastVLM.swift` | Apple ml-fastvlm | Apple Sample Code License |
| MLX Stable Diffusion implementation | `IOSLocalLLM/Vendor/StableDiffusion/` | ml-explore/mlx-swift-examples (`Libraries/StableDiffusion`), a Swift port of ml-explore/mlx-examples | MIT; local license retained |
| CMU Pronouncing Dictionary | `IOSLocalLLM/Resources/Voice/cmudict.txt` | CMUdict | CMUdict license retained |
| Voice orb inspiration/adaptations | `Packages/VoiceAgentOrb/`, `IOSLocalLLM/Views/Voice/VoiceActivityOrb.swift`, `IOSLocalLLM/Views/Voice/ThinkingOrbShaders.metal` | thinking-orbs | MIT; notice retained |
| Supertonic voice engine | `IOSLocalLLM/Services/Voice/OnnxTTSEngines.swift` | supertone-oss-archive/supertonic reference code | MIT |
| Core AI text runtime | `Packages/CoreAITextRuntime/` | apple/coreai-models `938d0b8943b9`, with the changes in its `COREAI_PIN_PATCH.md` | BSD-3-Clause; bundled DLPack header Apache-2.0 |
| LFM3 Metal 4 engine | `ThirdParty/lfm3-metal/` | Liquid4All/lfm3-metal `2ac2333bb1f6`, partly modified, plus code derived from it; its README lists each file | **LFM Open License v1.0, not MIT**; commercial use limited to entities under $10 million annual revenue |
| llama.cpp | `ThirdParty/llama.cpp` submodule | ggml-org | MIT |
| whisper.cpp | `ThirdParty/whisper.cpp` submodule | ggerganov | MIT |
| llama.cpp patches | `Patches/` | See below | MIT |

The llama.cpp patches are not entirely original work:

- `llama.cpp-ptq1_0.patch`: Metal kernels from PrismML's llama.cpp fork
  (`PrismML-Eng/llama.cpp`, branch `prism`).
- `llama.cpp-qwen4-apple-perf.patch`: includes four llama.cpp pull requests that
  were still open on 2026-12-28:
  [#34110](https://github.com/ggml-org/llama.cpp/pull/34110) (linson007),
  [#34015](https://github.com/ggml-org/llama.cpp/pull/34015) (CaptainJack2491),
  [#34216](https://github.com/ggml-org/llama.cpp/pull/34216) (dbareagimeno) and
  [#34165](https://github.com/ggml-org/llama.cpp/pull/34165) (muxixibbb-spec).
  No other outside source is recorded for the rest of the patch.
- `llama.cpp-dflash2-perf.patch`: no outside source is recorded.

Model weights and generated artifacts are intentionally excluded. Their terms
must be reviewed at their source before download or redistribution.

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), [REUSE.toml](REUSE.toml),
and the retained license files for machine- and human-readable detail.
