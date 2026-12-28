# LFM3 Metal 4 engine

**Not MIT.** Everything in this folder is under Liquid AI's
[LFM Open License v1.0](LICENSE), not the license of the rest of the
repository. Commercial use by an entity with $10 million or more in annual
revenue needs a separate license from Liquid AI.

- Source: <https://github.com/Liquid4All/lfm3-metal>, commit
  `2ac2333bb1f6509d193813f2d3620618c7a16dfc`
- Runs LFM3-1.7B with its DFlash2 drafter on A19/A20-class GPUs with iOS 27.
  Every other model, and LFM3 everywhere else, uses llama.cpp.

| File | Origin |
| --- | --- |
| `Engine/lfm.metal`, `Engine/vision.h` | Liquid AI, unmodified |
| `Engine/lfm.mm`, `Engine/lfm.h` | Liquid AI, **modified** (below) |
| `App/lfm_convert.*` | Ours, derived from Liquid AI's `lfm.py`: writes the engine's files from the GGUFs |
| `App/lfm3-draft-vocab.i32` | The drafter's token ids, computed with `lfm.py` |
| `App/LFM3MetalBackend.swift` | Ours: connects the engine to the app |
| `Tests/reuse_check.mm` | Ours: checks the prompt reuse on a Mac, not built into the app |

## Changes to Liquid AI's files

Marked "OnDevice LLM" in the source, 2026-12-27:

- On iOS the kernels load from `lfm3.metallib` in the app bundle.
- Prompts are read in chunks of up to 1,024 tokens, so a stop is noticed
  between chunks.
- The rows a prompt shares with the previous one are kept. The conv states are
  saved after every chunk and 32 tokens before the prompt's end (at most 20, 6 MB),
  and reading restarts at the last one that still fits.
- `lfm_generate` takes a `should_stop` callback, and reports the reused tokens.
- A failed run forgets the kept rows; a stopped one keeps the chunks it read.
- `lfm_close` frees the memory at once, whatever thread it runs on.
