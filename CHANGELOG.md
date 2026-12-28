# Changelog

This project follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and intends to use semantic version tags for source releases.

## [Unreleased]

### Fixed

- **Stop also reaches a reply that is still waiting for its model.** Leaving or
  clearing a chat, regenerating, or interrupting voice mode while the model was
  loading or finishing another reply used to let the waiting reply start
  anyway. The same goes for Compare, Benchmark, macros, MCP sampling, and local
  API and Mac bridge requests that time out or disconnect. The chat now shows
  Stop while a reply waits for its model.
- **Stopping a reply no longer cancels LFM3 · DFlash2's own loading**, which
  left it on the slower engine.
- **Deleting a model that is in use.** The open chat, voice mode and Core AI
  packs no longer stay on a model whose files are gone, and a delete that fails
  keeps your selection.
- A failed MLX reply no longer marks a model that was unloaded meanwhile as
  failed.
- The local API and Mac bridge accept `Authorization: bearer` in any case, as
  HTTP requires. The key itself is still compared exactly.
- Pasting a Hugging Face model link into model search finds that model.
- `scripts/native/build_whisper_ios.sh` loads whisper.cpp's packaging helpers in
  full, so a clean checkout builds the whisper framework again.
- The setup guide and CI fetch `mlx-c` from its upstream, because the repository
  the pinned MLX fork names is no longer public.

## [3.11.5] - Build 258 (LFM3 · DFlash2 cards, black screen fix)

### Changed

- **LFM3 · DFlash2 draws tables, charts, checklists, timelines and diagrams as
  native cards.** It has five card functions in its prompt, so a request for a
  table is answered with a card instead of a tool call that drew nothing, or a
  plain text table. Only while Answer Cards is on in Settings; ordinary
  questions get no cards.

### Fixed

- **The app turned black and had to be force-quit** after it was left and
  reopened, or after Notification Center or Control Center, once the keyboard
  had been used. Each time it became active, the app painted all of its windows
  black, including iOS's transparent keyboard window on top of it. Builds 250 to
  257 (TestFlight only).

## [3.11.5] - Build 257 (LFM3 · DFlash2 reads less before replying)

### Changed

- **LFM3 · DFlash2 reads the system prompt before the first message**, right
  after the model loads and again when the MCP tools change. A message sent
  meanwhile interrupts it and keeps what was read.
- **LFM3 · DFlash2 no longer rereads the whole prompt when only a later part
  changed.** The engine keeps up to 20 restore points (6 MB) and continues from
  the last one that still fits, for example when a request for a table adds the
  card instructions to the system prompt.

### Fixed

- A first message that also loads the model got the card instructions twice in
  its prompt (every on-device model).
- Such a message, and one sent while a reply was finishing, drew LFM3 · DFlash2
  text once per token instead of about 30 times a second.

## [3.11.5] - Build 256 (LFM3 · DFlash2 chat redraws)

### Changed

- **LFM3 · DFlash2 chat text is drawn about 30 times a second** instead of once
  per token. Each update lays out the whole reply again, on the GPU the engine
  is using. Text that can end a tool call is still shown at once, and the local
  API, benchmarks and voice still get every piece.
- The Metal 4 diagnostics line also reports `decodeMs` and `gpuMs`, so a slow
  reply shows whether the GPU or the app held it up.

## [3.11.5] - Build 255 (revert LFM3 · DFlash2 temperature default; share extension version)

### Fixed

- **Reverted build 253's LFM3 · DFlash2 default temperature of 0.3.** It did not
  help: in the 253 diagnostics the drafter accepted fewer tokens per verify
  step (≈3.0–3.4 vs ≈3.3–4.1 at 0.6), so replies got slower (177–212 tok/s vs
  211–271). The app-wide temperature (0.6) applies to the model again, and the
  Metal 4 diagnostics line keeps its `temp=… · topK=… · penalty=…` fields.
- **Share extension version (`ITMS-90473`).** Build 254 was uploaded with
  `IOSLocalLLMShareExtension/Info.plist` still at 3.11.4 while the app said
  3.11.5, which App Store Connect flags as a CFBundleShortVersionString
  mismatch. The extension plist is 3.11.5 now, and `release.sh` checks every
  `PlugIns/*.appex` version and build against the app before uploading.

## [3.11.4] - Build 253 (LFM3 · DFlash2 default temperature)

### Changed

- **LFM3 1.7B · DFlash2 answers default to temperature 0.3** — the same
  on-device default Vezir uses. Every other model still follows the app-wide
  setting, and the per-message Sampling sheet and per-model profile can still
  override it. A lower temperature also makes the DFlash2 drafter's proposals
  match the target more often, which is what the reported tok/s mostly
  measures.
- **The Metal 4 generation diagnostics line now records the sampler** it ran
  with (`temp=… · topK=… · penalty=…`) beside rate, tokens, cycles and
  footprint.

## [3.11.4] - Build 252 (Metal 4 engine fallback hardening, top-p note)

### Fixed

- **Metal 4 engine crash and error fallback.** An attempt marker is written
  before the engine is entered and cleared when it returns; a launch that
  starts with it still set (the previous one died inside the engine) loads
  llama.cpp for that launch, then tries the engine again. A lost engine
  session during a chat turn now also turns the engine off for the rest of the
  launch; transient refusals (thermal/memory gate, another turn in flight,
  over-long prompt, cancel) leave it on.
- **Storage accounting for the hidden `.metal4-packed` copy.** Space freed by
  deleting models or wiping all data now counts hidden files, and the packed
  copy is kept while the LFM3 1.7B · DFlash2 entry still needs it and removed
  with it otherwise.

### Changed

- **Top-p on the LFM3 Metal 4 engine.** The engine's sampler has no top-p
  stage, so the next-message Sampling sheet shows Top-p disabled with a note
  while the engine is running the chat. The llama.cpp path is unchanged.
- **Tool-call parsing on the engine path** now runs like the llama.cpp path
  (`parseLFM3ToolCalls` on).

## [3.11.4] - Build 251 (LFM3 Metal 4 engine, Scan Files folder, full-app audit fixes)

### Added

- **Metal 4 engine for LFM3 1.7B · DFlash2** on A19/A20 iPhones with iOS 27,
  based on Liquid AI's lfm3-metal (`ThirdParty/lfm3-metal`, LFM Open License
  v1.0, not MIT). The first load converts the downloaded files, which takes
  about 1.8 GB more storage. The engine checks itself at load; if it can't run,
  the model uses llama.cpp as before.

- **Scan Files folder.** A new button on Models → Installed, in the import (+)
  menu, and in the assistant picker's Files section finds models you copied
  into the app's Files folder — loose `.gguf` files, complete split GGUF shard
  sets, MLX/GGUF model folders (up to two levels deep) and `Documents/Inbox`
  items — and registers them as installed in place without duplicating
  multi-GB files. Incomplete or truncated files are left untouched and
  reported.
- **Delete iCloud Copies** control under Settings → iCloud Sync.

### Fixed

- **Full-app audit hardening** across every subsystem outside the model
  runtimes:
  - Camera and photos: camera-denied Open Settings button, serialized
    capture startup, lock-guarded high-resolution captures, rotation
    coordinator, photo-picker EXIF orientation / 48 MP downsampling, and
    Lens cancel/detent/popover fixes.
  - Voice and orbs: main-thread thermal notifications, a `CADisplayLink`
    retain cycle, Reduce Motion support, TTS replay races, tab-leave suspend,
    and audio teardown on failure.
  - Local API, Mac Bridge and Share Extension: premature SSE stream close
    fixed, per-write timeouts and stream budgets, rotatable LAN identifier,
    stricter HTTP request parsing, fail-closed SSRF and HTTPS→HTTP downgrade
    blocking, Share Extension backup exclusion and size caps.
  - MCP client, OAuth 2.1 and tools: SSRF-safe OAuth metadata and issuer
    checks, Streamable HTTP 401/404/`Last-Event-ID` handling, advertised
    capability enforcement, Linux VM memory/history clamps, JPEG validation,
    queued approval sheet lock, Local Safe Mode gating, document indexing
    behind approval, and a bounded arithmetic evaluator.
  - Data, sync and privacy: Age Assurance fails closed in regulated regions,
    parental PIN recovery on a locked device, Knowledge Base load-blocked
    retry and quarantine, CloudKit conversation payloads via `CKAsset`,
    main-actor `ConversationStore`, Wipe All Data now purges temp files and
    serializes Spotlight cleanup, and crash reports redact personal data.
  - Chat, Settings, Models and Downloads: surfaced chat errors, background
    cancellation made synchronous, deep links gated behind Legal and
    Onboarding, destructive-action confirmations, CDN-expiry retry cap,
    live Wi-Fi-only toggle, resume sidecar races, sequential batch delete,
    right-to-left swipe-to-delete, Russian `{{0}}ms` placeholder fix,
    Increase Contrast support, live picker progress rows, and 43 new strings
    localized across all 15 languages (including the Share Extension).

## [3.11.4] - Build 249 (Coverage-aware DFlash2 draft cap)

### Changed

- **Coverage-aware SSD-streamed DFlash2 draft cap.** Uses `maxDraft = 5`
  (`n_rs_seq = 6`, verified at `26.05 tok/s` peak / `23.40 tok/s` sustained on
  `NVFP4 Fast · DFlash2`) when the Metal MoE cache covers `>= 25%` of routed
  experts, and automatically tightens to `maxDraft = 4` (`n_rs_seq = 5`,
  verified at `16.29 tok/s` on `44 GB NVFP4 Q8T · DFlash2`) when cache
  coverage is `< 25%`.

## [3.11.4] - Build 248 (DFlash2 hot-streak draft depth and cache share)

### Changed

- **Reclaimed extra MoE cache headroom for DFlash2 on 12 GB iOS.** Raised the
  DFlash2 auto MoE cache share from `3/4` to `4/5` of spare headroom (still
  capped at `3,328 MiB`) and tightened `dflashMetalRuntimeReserveBytes` to
  `224 MiB` (since drafter weights are already counted via `extraFiles`).
- **4-step SSD-streamed DFlash2 draft ladder (`2 → 3 → 4 → 5`).** Raised
  `dflashMoEStreamingMaxDraftTokens` from `4` to `5` (`n_rs_seq = 6`) on hot
  acceptance streaks while keeping `pMin = 0.40` and `cumP = 0.25` pruning.

## [3.11.4] - Build 247 (Qwen4 DFlash2 MoE cache tuning)

### Fixed

- **Eliminated MoE cache thrashing under Qwen4 + DFlash2.** Fixed multi-token
  CRF weighting in `llama-moe-cache.cpp` so experts shared across a verify
  batch accumulate `+k` uses matching `clock += n_tokens`, and raised
  multi-token lookahead prefetch cap from `3` to `4`.
- **Reclaimed ~1.25 GiB of Metal MoE cache headroom for DFlash2 on 12 GB iOS.**
  Raised the DFlash2 cache cap (`2,048 → 3,328 MiB`), lowered the DFlash2
  reserve floor (`640 → 512 MiB`), stopped double-charging drafter weights
  against `metalBudget` via `dflashMetalRuntimeReserveBytes`, and added a
  `2 GiB` step-down tier.
- **Pruned low-confidence SSD-streamed DFlash2 tails.** Capped SSD-streamed
  MoE DFlash2 verify depth at `4` (`2 → 3 → 4` adaptive, `n_rs_seq = 5`) with
  `pMin = 0.40` and cumulative `cumP = 0.25` (logged in diagnostics) so
  rejected speculative tokens stop pulling cold experts from flash.

## [3.11.4] - Build 246 (DFlash2 selection, dedup, and default sync)

### Fixed

- **Suppress duplicate plain shadow card in `Models → Installed`.** When a
  DFlash2 bundle covers all GGUF files of its plain sibling in the same folder,
  the redundant plain card is hidden unless active or loaded, and DFlash2
  siblings sort ahead of plain siblings in both Installed and the Assistant
  Model Picker.
- **Sync assistant default changes immediately.** `ModelsManagerView.setActive`
  and `CodingAssistantView.ensureModelReady()` now sync `activeModel` when
  unloaded, and `CodingAssistantService.loadedModelID` tracks which exact model
  owns the resident runtime so switching defaults never keeps a stale model
  marked ready.
- **Upgrade plain base presets to DFlash2 seamlessly.** Completing a DFlash2
  companion download upgrades an identical plain base default, reopening an
  older chat saved with the plain sibling keeps the DFlash2 default active, and
  `AssistantModelCatalog.installedPresets` recognizes legacy alternate drafter
  filenames (such as `Q8_0`).
- **Clearer load diagnostics.** `GGUF assistant load` logs `id=` and warns if
  an expected DFlash2 companion drafter is missing; `ModelsManagerView.setActive`
  logs a `picker` breadcrumb.

## [3.11.4] - Build 245 (Library DFlash2 badges)

### Improved

- **DFlash2 badges beside Library download controls.** Added monochrome
  `⚡ DFLASH2` pills directly beside `Get`, `Download`, collapsed version
  disclosure rows (`1 more version` / `N more versions`), New models shelf
  cards, detail headers, and active/completed download rows in the Models tab.
- **Keep sibling DFlash2 versions visible in the overview.** When a family's
  lead card appears on the *New models* shelf, only that lead card is excluded
  from the category list below so sibling DFlash2 presets remain discoverable.

## [3.11.4] - Build 244 (Qwen4 speed upgrades)

### Added

- **Qwen4-35B-A3B NVFP4 · DFlash2 and Pack of Pups · DFlash2 presets.** Both
  reuse existing downloaded shard folders and add only the compact ~240 MB
  `Q4_K_M` DFlash2 speculative drafter (while continuing to detect `Q8_0`
  drafters already on disk).
- **Opt-in Cache-biased routing (`Settings → Advanced`).** Adds selection-only
  residency bias levels (`Off` default, `Gentle` `0.015`, `Balanced` `0.030`,
  `Fast` `0.060`) for SSD-streamed MoE experts in `llama.cpp`, leaving router
  mixing weights exact, fused in Metal `kernel_topk_moe_f32`, and logged as
  `rbias=` in diagnostics when enabled.

### Changed

- **Plain 12 GB iOS MoE cache cap raised to `3,584 MiB` (`3.5 GiB`).** Recovers
  Turn-1 prewarm expert hits on plain (`draft=none`) Qwen 4 runs while keeping
  DFlash2 capped at `2,048 MiB`.

## [3.11.4] - Build 243 (audit polish)

### Fixed

- **Manual Expert Cache override respects DFlash2 headroom.** Selecting a manual
  cache size in Settings now preserves `dflashReserve` in both RAM and Metal
  caps (and in `kvBudget`), and picker options cap at `2–4 GiB` on `<16 GB` iOS
  devices while keeping any previously saved value selectable.
- **MCP QR scanner enforces Local Safe Mode.** Opening the QR pairing scanner
  while Local Safe Mode is active now shows the paused notice instead of
  activating the camera scanner.

## [3.11.4] - Build 242 (audit fixes)

### Fixed

- **Local Safe Mode stays on when a re-check fails.** *Check age range* without
  an answer from Apple, for example offline, used to lift the restrictions. An
  eligibility check that fails at launch is now tried again the next time the
  app becomes active.
- **Qwen 4 DFlash2 installs from build 240** count as installed again. They have
  the older Q8_0 drafter, which chat already accepted but Models did not. The
  old drafter is deleted once the new one is on disk, and with its model.
- **Closing a Qwen 4 model** frees its 64 MB row cache and closes the model file,
  so deleting the model gives its storage back right away.
- **Stopping a DFlash2 reply before its first word**, or getting an empty reply,
  no longer turns drafting off for the next turns.
- **DFlash2 verify timing, TTFT, and single-tile draft depth.** Restored GPU
  synchronization (`llama_synchronize`) after `llama_decode` in all three verify
  paths so diagnostics separate GPU `verifyMs` from CPU `sampleMs`, synchronized
  prefill timing before `GGUF prefill complete` and deferred hybrid partial
  checkpoint capture until after token 0 emits, and kept full 7-token single-tile
  drafting on FP16 GPU cold streaks.
- **12 GB iPhone Qwen 4 + DFlash2 jetsam guards.** Capped MoE-streaming +
  DFlash2 context growth at `8,192` tokens on `<16 GB` devices, raised the
  DFlash2 reserve floor to `640 MiB` (and deducted it from both KV and MoE cache
  budgets), returned `moeCacheBudget` to a `3/4` spare envelope (`2,048 MiB`
  DFlash2 / `3,072 MiB` plain on 12 GB iOS; `4,096 MiB` on 16 GB+), required
  `640 MiB` post-target live headroom before attaching DFlash2 to MoE-streaming
  GPU models, and disabled `kv_unified` when `streamMoE` is active.
- **A Metal wait that times out** makes the reply fail with an error, instead of
  continuing with incomplete data.
- The experts' router ids are read only after the GPU has finished writing them,
  also on devices without shared memory.
- MCP requests stopped by Local Safe Mode no longer say the app moved to the
  background.

### Changed

- The engine's memory breakdown includes the prefetch pool, the read buffers and
  the row cache.
- Corrected the download sizes of the Qwen 4 DFlash2 presets, and added their
  drafters to the third-party notices.

## [3.11.4] - Build 241 (Precision-gated lookahead, compact Q4_K_M DFlash2, Mac Catalyst slice)

### Changed

- **Precision-gated Qwen 4 lookahead & targeted I/O wakeup.** Tightened router lookahead to top-4 (`k_la = 4`), added a rolling precision gate with cooldown and rank-major scheduling, switched `moe_cache_reader` wakeups from `notify_all()` to piece-counted `notify_one()`, and summed `stats_small + stats_large` so prefill cache telemetry covers all 40 layers.
- **Compact `240 MB` Qwen 4 DFlash2 drafter default.** Switched `Qwen4DFlash2Catalog` to `maternion/Qwen4-35B-A3B-DFlash2-GGUF` (`Q4_K_M`, `240 MB`, Apache-2.0) with backward-compatible detection of existing `Q8_0` drafter installs and dynamic DFlash2 cache headroom reservation (`384 MiB` floor for `Q4_K_M`, scaled up for `Q8_0`).
- **Mac Catalyst XCFramework slice.** Rebuilt `llama.xcframework` with `ios-arm64`, `ios-arm64_x86_64-simulator`, and `ios-arm64-maccatalyst`.

## [3.11.4] - Build 240 (Qwen 4 speed & TTFT, Declared Age Range Local Safe Mode, image reporting)

### Added

- **Qwen 4 (35B) first-answer & decode speed stack.** Direct zero-blit UMA `moe_cache_reader` (16 NVMe I/O threads, 16 KiB-aligned direct `F_NOCACHE` `pread`, overlapped `copy_experts` UMA `memcpy`), `seed_from_prefill` cache warming from prefill RAM, `512`-token MoE prewarm chunks (`2×` fewer sweeps), `64 MiB` parallel `dispatch_apply_f` PLE LRU cache, direct-indexed `O(token_count)` penalties fast path, `dflashMoEStreamingMaxDraftTokens = 7` with deferred final-chunk DFlash2 injection, dynamic expert cache picker (`2–5 GiB`), 4 Qwen4-35B-A3B DFlash2 catalog presets, XNU `vm_statistics64` fix (`#34961`), and non-fatal Metal event timeout logging.

- **Age Assurance & Local Safe Mode (`AgeAssuranceService`).** Integrates
  Apple's `DeclaredAgeRange` API (`ageGates: 13, 16, 18`) in supported regions on
  iOS 26.2+. Age brackets remain strictly in memory on device and are never
  logged or transmitted. Under-16 or declined-sharing states enable Local Safe
  Mode, keeping offline chat, camera OCR, and voice available while pausing
  external web access, external MCP servers, and image generation.
- **Guideline 1.2 image reporting.** Added a `Report` action directly on
  generated images alongside AI chat responses.

### Changed

- Reinforced `ConsumerContentPolicy` safety instructions to explicitly refuse
  romantic/sexual virtual-companion roleplay.
- Updated in-app privacy policy and legal disclosures, synced localized privacy
  policy links to `https://ondevice.fun/local-ai-studio/privacy/`, and updated
  all 15 app localizations.

### Fixed

- **LFM3 DFlash2:** Continue no longer fails with a decode error after a reply
  that hits its token limit in the middle of a draft round.
- **Qwen 4 MTP drafting** is switched off (`GGUFLoadPolicy.mtpDraftingEnabled`)
  until it has been measured on an iPhone, so loads no longer build a draft
  context that failed its warm-up. The cause, a state of the wrong width, is
  fixed for when it is switched on.
- **Prompt cache after tool calls.** Stopping a reply, which also happens after
  every tool call, keeps what was already read instead of reading it all again.
- **LFM3 tool list** keeps one order for every question, so the prompt cache
  still matches on the next turn.
- **Repetition penalty** counts each generated token once instead of twice.

## [3.11.3] - Build 236 (reset a forgotten parental PIN)

### Added

- **A forgotten parental PIN can be reset.** *Forgot PIN?* asks for Face ID,
  Touch ID or the device passcode, then for a new PIN. Models, chats and
  settings stay. Before, the PIN outlived even a reinstall, so there was no way
  back in. A parent can turn the reset off when setting the PIN, for example
  when a child knows the device passcode.
- The parental PIN can be changed after unlocking.

## [3.11.2] - Build 234 (VM and MCP tools work after a server update, paused tools in one place)

### Fixed

- **A tool call that can't run no longer shows up as raw text in chat.** When a
  server such as vzrmcp changes a tool after you trusted it, the app pauses the
  tool. The assistant could still try to call it, and the chat printed the
  call. Chat now shows what changed and asks whether to trust the tool, then
  carries on with the request.
- A call with the wrong arguments, or for a tool that doesn't exist, goes back
  to the model with the right parameters so it can correct itself.
- The MCP bar in chat opens the server list, as intended, the first time too.
- Main buttons such as "Load model" and "Allow once" are readable in dark mode.
  Their text was white on a light button.

### Added

- Paused tools are listed with their descriptions, marked New or Changed, in
  the chat's MCP sheet and on the server's page. Trust them one at a time or
  all together. A tool that changes again while you review it stays paused.
- The MCP pages show vzrmcp, a free Mac app that provides these tools, with its
  logo as a direct link to GitHub.

## [3.11.1] - Build 232 (smoother long replies, checked background downloads, MCP sampling progress)

### Changed

- **Long replies stream more smoothly.** The search for tool calls and
  reasoning tags that runs on every token is much faster, and typing no longer
  redraws the whole conversation.
- Searching past chats is about four times faster on long messages and ignores
  accents.
- 12 GB iPhones now start with Qwen3-4B 2507 instead of Qwen2.5 7B: half the
  download, four times the context and better published scores. A default that
  is already downloaded stays. First-run setup offers Qwen3-4B 2507, LFM3 1.7B
  and Qwen2.5-Coder 1.5B.
- An approved MCP sampling request keeps its card open while the model works,
  with a Stop button. A stopped answer is no longer sent to the server.
- Chat bubbles are solid and easy to see in light and dark mode, and every
  button gives the same press feedback.

### Fixed

- A model file that finishes downloading while the app isn't running is checked
  against its checksum before the model counts as installed. This also works
  offline, and a damaged file is downloaded again.
- When an MCP session expires, other requests waiting on it are retried. A tool
  call that may already have run is never repeated.
- Deleting a download before its first part is saved removes its resume data,
  erasing all data waits for a write in progress, and the progress no longer
  jumps back when a download retries.
- VoiceOver names every slider.
- Page titles wrap at the largest text sizes instead of being cut off.

### Removed

- The AltStore source is retired and empty, as on `main`. Public sideload builds
  ended in October 2026.

## [3.11.1] - Build 231 (live Linux VM preview, newest-first model catalog, MCP and interface fixes)

### Added

- **Live preview of the Linux VM.** While a model works in the VM of a
  connected vzrmcp server, a card above the composer shows the VM's browser or
  terminal and names the current step. It switches between the two with the
  running tool, collapses to one row, opens full screen, and lets you take
  control of the browser for two minutes after a confirmation. Text the model
  types is never shown. Turn it off per server under **MCP Servers → server →
  Live VM preview**. Polling pauses after five idle minutes so the VM can still
  go to sleep.

### Changed

- **Models → Catalog shows the newest models first.** Models released in the
  last three months get their own row at the top. Each type lists its newest
  models, versions of one model share a row, and models older than a year are
  folded under *Earlier models*. You can filter by type and sort by release
  date, fit for this device, size or name. Every model page shows its release
  date, and the model pickers use the same order.
- "New" labels now follow the release date and disappear after 90 days.
- Settings-style cards are opaque; glass is kept for controls. Approval cards
  use native buttons and animate in and out.
- Models without a bundled logo show a neutral tile instead of a coloured
  letter. The Mac Bridge screen uses the system font and a plain header.

### Fixed

- Long-running MCP tools no longer fail after 60 seconds. A tool may stay
  silent for 5 minutes, each progress message restarts that limit (30 minutes at
  most), and the server is told when a call times out.
- A failed MCP tool call is reported to the model as an error.
- An MCP server that closes the connection no longer stays "Connected", servers
  you had connected come back when you return to the app, and turning off or
  editing a server while it connects takes effect.
- Leaving the app while a tool runs leaves a message in the chat instead of an
  unanswered question.
- A paused download stays paused after a relaunch, so *Clean up* no longer
  deletes it as a leftover.
- Text-to-speech models are unloaded when the app goes to the background, and an
  older background cleanup can't end the time given to a newer one.
- Compare says when a model can't be loaded or fails to answer.
- At the largest text sizes, icons stay inside their buttons, button titles
  wrap, and the Models storage line is no longer cut off.
- Compare, approval cards, Mac Bridge messages and other text that stayed in
  English is now translated in all 15 languages.
- VoiceOver labels for the photo, copy, port and close controls that had none,
  larger tap areas, and no looping status animation with Reduce Motion on.

### Removed

- Views and helpers that nothing used any more.

## [3.11.1] - Builds 228–230 (DFlash2 FP16 KV / Metal 4 Tensor FA, low-temp sampled tree verification, sampler-aligned drafting, and Metal 4 LFM3 integration layer)

- **DFlash2 low-temp sampled 2-branch tree & cold-streak tuning (Build 230).**
  Enables sampler-aligned lossless `2×4` tree verification for low-temperature
  sampled decoding (`temp <= 0.4`) with `repetitionPenalty` and pre-temp `topP`
  alignment across branch steps and a stricter EV margin (`0.15`), and shrinks
  FP16 GPU draft blocks temporarily from `7` to `4` during cold streaks
  (`lastAcceptedDrafts <= 1 && ewmaAcceptedDrafts < 0.75`) to reduce wasted
  draft/verify latency on high-entropy prose without capping hot streaks.
- **DFlash2 speculative decoding performance & acceptance upgrades (Build 229).**
  Uses FP16 KV caching for GPU DFlash2 targets when headroom permits (unlocking
  Metal 4 Tensor Flash Attention on A19/M5 and preserving full-precision draft
  cross-attention KV while keeping 16K context), aligns DFlash2 proposal
  distributions with the target sampler's repetition penalty (including in-block
  drafted tokens) and top-p nucleus while preserving exact lossless Leviathan
  rejection sampling, keeps full 7-token draft blocks on FP16 GPU paths,
  allocates `n_rs_seq = 8` rollback slots, reuses persistent `llama_batch_ext`
  handles across rounds, and scales 6-core iOS batch prefill to 6 threads.
- **Smoother model switching & startup registry dedupe (Build 229).** Keeps an
  explicitly picked chat model loaded across New Chat instead of bouncing back
  to the default (while archived conversation switches still restore default on
  New Chat), deduplicates `ModelDownloadCenter.registerIfReady` by standardized
  destination path, and makes `InstalledModelRegistry.register` idempotent.
- **Clean-room Metal 4 LFM3 integration layer (Build 228).** Adds MIT-licensed
  `Metal4AcceleratorCapability` (`MTLGPUFamily.apple10` + iOS/macOS 27.0+
  gating with automatic `llama.cpp` fallback), streaming GGUF v2/v3
  `GGUFStructureInspector` + `GGUFQ40BlockCodec` + `Metal4PackedWeightCache`
  (supporting both pre-packed `.bin` discovery and atomic on-device conversion),
  and `Metal4LFM3Coordinator` (public-API-only `DeviceSafetyMonitor`,
  `MemoryAdvisor`, `ModelResidency`, and `LifecycleController` wiring;
  `ChatTemplate` + `LFM3ToolCodec` support; multi-turn KV/ShortConv prefix
  reuse; cooperative cancellation; and background teardown).

## [3.11.0] - Builds 222–226 (LFM3 DFlash2 speculative decoding, MCP credential persistence, and QR stability)

- **LFM3 DFlash2 speculative decoding & Model Library.** Adds official
  Liquid AI DFlash2 Q4_0 speculative drafter presets (**LFM3 1.7B · DFlash2**
  and **LFM3 VL 2B · DFlash2**) to Models → Catalog and the native `llama.cpp`
  runtime, sharing base LFM3 weights without duplicating storage, using
  zero-copy GPU feature transfer with headroom-aware fallback, exact greedy and
  rejection sampling, and complete `4K` context, `4-bit` quant, `LFM3` /
  `LFM3 VL` family, and Tools metadata.
- **MCP QR credential persistence and auth recovery.** Hardens
  `MCPCredentialStore` Keychain writes with delete-and-add fallback and error
  propagation, aligns `MCPServerStore` file protection with
  `completeFileProtectionUntilFirstUserAuthentication`, expands QR token key
  and fragment parsing while stripping redundant `Bearer ` prefixes, preserves
  existing stored bearer tokens on tokenless QR rescans, removes the
  re-pairing disconnect/connect race, fixes `MCPServerEditorView` overwriting
  OAuth refresh metadata on save, and preserves `Authorization` across
  same-origin redirects.
- **Lightweight AVFoundation QR scanner.** Replaces VisionKit's
  `DataScannerViewController` with an `AVFoundation` QR scanner in MCP and Mac
  Bridge pairing, fixes scanner sheet dismissal re-creation and nested-sheet
  presentation timing, and drains background GGUF prewarm before opening the
  camera (with proactive unload only below 600 MB raw kernel headroom).
- **Safer MoE-streaming batch sizing and prewarm.** Computes `batch` size from
  post-allocation spare memory (after subtracting MoE cache and KV budget), caps
  iOS background prewarm chunks at 256 tokens for MoE-streaming models (512
  otherwise), and skips/pauses prewarm below 1.2 GB raw kernel headroom.
- **MCP slash commands and model tool awareness.** Publishes
  `MCPManager.registryRevision` after `ToolRegistry` sync, lists connected MCP
  servers and tools in a dedicated top row on `/` and matches all tools on
  `/mcp`, injects full connected MCP tool inventory and anti-`knowledge_base`
  guidance for both standard and LFM3 prompts, and parses LFM3 `<tool_call>`
  invocations against all active MCP tools.

## [3.10.0] - Build 216 (opt-in MCP client)

- **Opt-in MCP client (`Packages/MCPCore`).** Connect explicitly configured
  external Model Context Protocol servers over Streamable HTTP (with legacy
  HTTP+SSE fallback), zero third-party dependencies, and full support for
  tools, resources, resource templates, prompts, subscriptions, roots, logging
  levels, sampling, and form/URL elicitation.
- **Security and authentication hardening.** Supports Bearer tokens, validated
  custom headers (blocking reserved/hop-by-hop and `Authorization` overrides),
  OAuth 2.1 + PKCE (`S256`, RFC 9728/8414 validation, RFC 9207 `iss`), optional
  leaf-certificate SHA-256 TLS pinning, SSRF/redirect guards with DNS
  resolution and IPv6 zone handling, per-call approval policies with private/
  tainted-context gates, rug-pull schema hashing, delimiter/sentinel
  sanitization across tool metadata and schemas, and background disconnect.
- **UI, privacy, and localization.** Adds MCP Settings, server editor/detail,
  resource/prompt picker, activity log, and unified root sampling/elicitation
  sheets, all localized across 15 languages (2,738 validated keys). External
  credentials are stored in a dedicated Keychain namespace and cleared by
  Wipe All Data; metadata-only activity logs never record tokens, headers,
  arguments, or payloads.

## [3.9.5] - Build 215 (prompt prewarm follows the thinking toggle)

- **First reply reuses the prepared prompt after a thinking toggle.** Qwen 4
  style prompts open with "Reasoning effort is set to off/high", so turning
  thinking on or off after a model loaded changed the very first line of the
  prepared system prompt. On build 214 the first Pack of Pups reply then
  processed all 758 prompt tokens again (4.3 s) instead of only the ~10 new
  ones. The thinking toggle now prepares the prompt again for the new setting
  while you type.
- **Diagnostics say why a prompt was not reused.** When a reply cannot reuse
  the cached prompt, the log records `GGUF prefix miss` with the reason and
  token counts only (never the text).
- **Tests.** `GGUFPrewarmReuseTests` runs the real llama.cpp bridge on a small
  hybrid GGUF (set `GGUF_PREWARM_TEST_MODEL`; skipped otherwise) and checks
  both the miss and the reuse after a re-warm.

## [3.9.5] - Build 214 (GGUF shaders warmed at launch, prompt prewarm fixed)

- **Shorter "Preparing" for GGUF models.** llama.cpp's iPhone framework
  carries its Metal shaders as source and compiled all 39 libraries inside
  the first model load after each launch: about 10 of Pack of Pups' 13.3 s
  on build 213. When the selected assistant is an installed GGUF model and
  the device is not hot, the app now starts llama.cpp's backends in the
  background at launch, and the log records how long it took
  (`GGUF backend init · ms · reason`).
- **System prompt prepared before you send.** The background prewarm of the
  system prompt was queued at low priority and on build 213 did not run in
  the seconds before the first message, so the first reply processed all
  ~750 prompt tokens itself (5.1 s). It now runs at user-initiated priority.
  A prewarm that starts late can no longer clear the cancel a new reply has
  just sent. New log lines show when it is scheduled and when it starts.

## [3.9.5] - Build 213 (one-tap agreements, animated onboarding, open source banner)

- **Agreements in one tap.** The first-launch gate no longer makes you open
  all four documents, scroll each to the end and confirm it before Agree
  unlocks. One screen now states each document's point in plain words (stays
  on your device; AI can be wrong; the device may get warm; MIT, as is), opens
  the full text with a tap, and keeps Agree and Continue pinned at the bottom.
  Agreeing still records the legal version, the AI disclaimer and the
  device-safety notice. The four documents fan out as cards and gather under a
  check seal on Agree. At accessibility text sizes Agree ends the page rather
  than covering half of it. Document sheets with a Safari link now have a
  Close button on iOS too.
- **Animated onboarding.** Both tour pages open with an animated phone drawn
  in one stroke. On the first, a chat plays out (question, typing dots,
  answer) with Chat, Lens and Voice floating around it. On the second, the
  phone locks behind a shield while a download arrives from the cloud and
  nothing leaves. The feature rows rise in after it, and Reduce Motion shows
  final frames. The tour's body text and feature rows were never in the
  string catalog, so they showed in English in every language; they are now
  translated into all 15.
- **Open source banner in Settings.** Below the categories, a card says the
  full source is on GitHub under the MIT license, shows the clone command, and
  opens the repository with a tap. It asks for nothing: no stars, ratings or
  reviews.
- 25 new interface strings in 15 languages; "AI can be wrong — always verify"
  re-translated in 10 languages now that it is a headline.

## [3.9.5] - Build 212 (llama.cpp update and faster SSD-streamed MoE)

- Upgraded bundled `llama.cpp` from `88405c1af` to upstream `075e6c75d`
  (346 commits). Relevant to the app: mmap read-ahead is skipped when a model
  is larger than RAM (upstream #34074), six MoE-cache speedups (prefill scratch
  reused as decode cache, faster cached `MUL_MAT_ID`, in-graph CPU share), new
  `qwen4exp` PLE metadata checks, and new architectures (Mistral NemoChonk
  Nano/Flash with built-in MTP, Glimmer 1.5 vision and video, Aion Instruct,
  Nemotron 3.5 Decision, clef-2, EXAONE 4 sliding window from GGUF).
- Why the read-ahead mattered: llama.cpp hinted the OS to read every
  non-lazy byte of a model at load. On Darwin that hint blocks and reads
  (5.6 s and 6.2 GB for a 7.5 GB file on a Mac), so on a 12 GB iPhone
  Pack of Pups pulled about 14 GB, including the 10.6 GB of experts meant to
  stream on demand, and evicted the pages it needed. TestFlight 211 took
  22.6 s to prepare it.
- Rebased the patches: upstream now has the PTQ1_0 type and CPU path with
  the same type id (143) and block layout, so `Patches/llama.cpp-ptq1_0.patch`
  keeps only the Metal kernels and lifts upstream's Metal PTQ1_0 refusals;
  `Patches/llama.cpp-qwen4-apple-perf.patch` drops the macOS direct-I/O part
  (merged as #34226) and ports the MTP-only cache filter to the new cache.
- Checked on an M4 Mac against the old runtime: PTQ1_0 Metal `MUL_MAT`,
  `MUL_MAT_ID`, `GET_ROWS` and `CPY` 32/32 against the CPU, all 1,699 Metal
  `MUL_MAT_ID` cases pass; greedy output identical on LFM3 1.7B (BF16, Q6_K,
  Q8_0), LFM3 Omni 2B and SmolVLM2 500M; a 4-layer Pack of Pups slice with
  its PTQ1_0 n-gram table gives mean KLD 0.000000 (max 0.000002) against the
  old runtime. On the app's streamed-expert path (CPU experts + MoE cache,
  lazy table, 4-bit KV) quality is unchanged and prompt processing runs
  0.41 s per 512 tokens instead of 1.66 s; generation 77 → 84 tok/s.
- Diagnostics: the GGUF load now logs its phases (mapping, context, residency
  proof, in ms), and the system-prompt prewarm logs why it skipped or failed
  instead of returning silently (211 showed no prewarm and re-read the
  759-token prompt, 7.1 s).

## [3.9.5] - Build 211 (Pack of Pups preset)

- New catalog preset **Pack of Pups** (`pack-of-pups-q2k-gguf`), LoyalAI's
  ternary fine-tune of Qwen4-35B-A3B. Loyal's custom pack only runs on vLLM,
  so the preset downloads a self-hosted re-conversion: the ternary experts
  are un-rotated (Loyal's signs + block-512 Hadamard) and stored as Q2_K,
  while the Q8_0 trunk and the 4.5 GB ternary (PTQ1_0) n-gram table are kept
  byte for byte. 18,641,671,064 bytes in 4 shards plus `LICENSE`, pinned to
  `Hugme06/Pack-of-Pups-GGUF@364d0f8a`. The source repack was
  checked against Loyal's files (sampled experts, embeddings, merged
  attention tensors and n-gram rows: exact). Validated through llama.cpp on a
  4-layer slice: mean KLD 0.0094 vs Q8_0 experts, against 0.118 for a
  rotation-left-in control. Full-model smoke test on a 16 GB M4 (experts on
  the CPU side, lazy n-gram table, the app's Qwen 4 prompt format): 17×23 =
  391, Paris and the Louvre, and the sheep riddle with thinking on; decode
  4.6–8.1 tok/s. Not yet run on an iPhone.
- Chat template detection maps `pack-of-pups` repos to Qwen 4's template.

## [3.9.5] - Build 210 (Allow plain HTTP & Discover polish)

- Local API Server: new **Allow plain HTTP** Server setting (off by default)
  for clients that cannot verify the TLS certificate pin. It serves the same
  bearer-authenticated routes over unencrypted `http://` on the trusted LAN;
  while it is on, the connection card hides the TLS pin, the listener status
  and quick-start recipes switch to plain HTTP without pinning flags, and the
  copyable server settings explain that traffic is unencrypted.
- Design polish: the Hugging Face compatibility banner ("may not load",
  "tight fit", "won't run on this iPhone") is now the app's workspace-card
  strip — a neutral surface with a hairline rule, a small semantically
  tinted icon tile, and ink copy — instead of a full-width tinted slab. The
  state reads from the icon tile, so the model name, format chips and
  download action keep the hierarchy and the card stays monochrome.
- Model downloads: a resumed large-shard download whose upstream file keeps
  changing (repeated ETag mismatches) now stops cleanly after 3 full
  restarts instead of restarting forever.
- Assistant response formatting & tool schemas: run-together boundary
  regexes are compiled once instead of per reply, and tool-definition
  schema encoding degrades to an empty schema instead of trapping.
- Build: ONNX Runtime 1.23.0 pods are now required from
  `scripts/fetch_onnxruntime_pods.sh` (Podfile raises when missing) and CI
  fetches them before CocoaPods, keeping clean clones on the locked graph.

## [3.9.5] - Build 209 (native vision routing for multimodal models)

- Assistant chat and image tools now route images directly through the selected
  multimodal model (MLX VLMs via `VLMModelFactory` and GGUF vision models with
  their `mmproj` projector) instead of falling back to SmolVLM2 when a
  vision-capable model is active or selected.
- Added a unified `VisionRoutingPolicy` across Assistant chat, `describe_image`
  tool calls, and Visual/Lens memory fallbacks so installed high-capability
  multimodal models (such as Gemma 4, Qwen 3.5 / 3 / 2.5 VL, and custom VLMs)
  are preferred in deterministic order before using SmolVLM2 as a last-resort
  fallback.
- Preserved `.vision` capability metadata on downloaded and custom multimodal
  models, exposed ready non-bundled multimodal models in the Assistant model
  picker, fixed `LlamaCppBridge` vision-projector chat continuations, and added
  memory-bounded VLM pre-encode guards plus unit tests for vision routing.

## [3.9.5] - Build 208 (smooth streaming auto-follow & code block rendering)

- Fixed Assistant chat, Visual analysis/Q&A, and Code Mode failing to smoothly
  auto-follow and slide down while models stream responses: corrected SwiftUI
  `ScrollGeometry` inset math (`contentOffsetY + topInset + containerHeight`),
  replaced the character-bucket scroll trigger with a deterministic
  post-layout `ConversationAutoFollowState` driven via `ScrollPosition`, and
  switched the chat transcript container to eager `VStack` (preserving
  `.equatable()` on completed bubbles) so tall streaming replies no longer
  trigger `LazyVStack` height-estimation oscillation.
- User scrolling during live generation now yields immediately on touch/upward
  drag without fighting your finger, keeps the reading position steady while
  streaming continues below, and cleanly re-engages when scrolling back to the
  bottom, tapping Jump to Latest, or starting a new turn.
- Fixed Markdown/code fence parsing when HTML/JS snippets contain `$$` or
  `<think>` substrings and ensured large streaming-to-CodeBlock collapses snap
  cleanly without leaving the viewport stranded over empty space.

## [3.9.4] - Build 207 (resumable large-shard downloads for Qwen 4)

- Switched large model shards (`>= 1 GiB`, including 11.5–42.6 GB Qwen 4 GGUF
  shards) to crash-safe, resumable HTTP `Range` chunks (`1 GiB` default,
  auto-halving on slow links) with incremental in-flight SHA-256 verification
  so Hugging Face's 60-minute Xet-bridge signed CDN URLs no longer reset
  transfers back to byte 0 or fail with false `403` auth prompts.
- Held `handleEventsForBackgroundURLSession` completion until finished chunks
  append and the next chunk/shard is enqueued, fixed the task-adoption
  completion race, purged orphaned `CFNetworkDownload_*.tmp` files on resume
  discard, added a foreground stall rescue path, persisted cellular-download
  confirmation across relaunches, and made catalog/detail download progress
  update live.

## [3.9.4] - Build 206 (shared-repo sibling preset fix)

- Fixed sibling presets that share one Hugging Face repository and download
  folder (such as `Qwen4-35B-A3B NVFP4` 44 GB and `Qwen4-35B-A3B NVFP4 Fast`
  36 GB, Unsloth IQ1/IQ2/IQ3, and ggml Q4_K_M/Q8_0) resolving to the wrong
  preset in the downloaded model picker, default selection, and catalog
  reconciliation.
- Preserved exact preset IDs across `LocalModelRegistry`,
  `AssistantModelPickerView`, `ModelDownloadCenter`, `ModelsManagerView`,
  `HomeView`, `ModelStorageCleanupView`, and `LocalAIController`.

## [3.9.4] - Build 205 (model brand logos & Liquid Glass model pill)

- Added bundled MIT-licensed vector brand icons (`@lobehub/icons-static-svg`)
  for Qwen, DeepSeek, Gemma, Meta/Llama, Mistral, Microsoft/Phi, Liquid AI,
  IBM Granite, NVIDIA, Hugging Face, OpenAI, Anthropic, xAI, Stability AI,
  Tencent, Cohere, Zhipu, Kimi, and MiniMax.
- Upgraded the Assistant navigation bar model selector to an interactive
  Liquid Glass capsule pill (`[Brand logo]  [Model name]  ⌄`) with a compact
  circular fallback for narrow/vertical toolbars and accessibility fallbacks.
- Fixed `ModelVendor.infer` to recognize model families behind converter orgs
  (`mlx-community/`, `ggml-org/`, `unsloth/`, etc.) and wired brand logos into
  the composer model button, model pickers, Models tab cards, and detail sheets.

## [3.9.3] - Build 203 (faster model preparation)

- Faster GGUF "Preparing…" startup: collapsed triple shard-header parsing into
  one pass (capturing `kvBytesPerToken` inside `GGUFWeightLayout`) and moved
  shard discovery, header inspection, and policy checks off `@MainActor`.
- Deferred MTP draft context allocation & warmup: optional `LLAMA_CONTEXT_TYPE_MTP`
  setup and Layer-40 warmup now run at the start of post-ready background
  prewarm rather than blocking initial model readiness.
- Faster Metal residency proof: `decodesOneToken` now verifies `ctx->has_error`
  against hot cached experts on `(bos, pos = 0)` with metadata-only KV clear,
  avoiding a second cold-flash MoE expert sweep during startup.
- Eliminated cold MLX Metal bootstrap on GGUF-only loads: idle
  `FastVLMService.unload()` returns early without touching `MLXGenerationGate`,
  and GGUF loads only flush MLX cache when an MLX runtime was resident.
- Live GGUF load progress & cooperative cancellation: wired llama.cpp's
  `progress_callback` to surface live `Preparing 0%…100%` progress and abort
  mid-shard when cancelled or switching models.

## [3.9.3] - Build 202 (audit follow-up & regression fixes)

- Catalog & storage: `AssistantModelCatalog.storageDirectoryName` now
  disambiguates only when distinct repos share a tail (not sibling presets of
  the same repo), keeping existing 44 GB `Qwen4-35B-A3B NVFP4` downloads
  intact alongside `NVFP4 Fast`. Added `Hugme06/Qwen4-35B-A3B-NVFP4-GGUF` to
  the `< 11 GB` RAM download guard.
- GGUF / MTP runtime safety: made `LlamaCppVLM.invalidateTokenCache()`
  thread-safe by deferring MTP draft resets to the decode owner thread;
  trimmed `mtpCtx` after each draft step and checkpoint restore so draft KV
  cells are never duplicated; bounded speculative rounds by `n_ctx` and
  `generationLimit` to prevent KV/transcript desync on Continue; checked
  rejected-draft rollback status; made `ggufFileIsComplete` overflow-safe;
  guarded GGUF background prewarm on foreground active state and idle Lens.
- Safety & lifecycle: an iOS background GPU lease now also cancels Lens
  inference and suspends active voice sessions, and lease expiry stops the
  leased work before releasing the GPU permit. A newer GGUF load can no longer
  lose its handle to an older one finishing. When Metal refuses every GPU
  placement and the model falls back to the CPU, a notice now says replies
  will be slower. Inline Voice sessions suspend on backgrounding and reset the
  session timer cleanly on idle.
- Downloads: a model download of 1 GB or more (including resumed single-file
  downloads) asks first on cellular or hotspot connections (Wi-Fi only off),
  queues concurrent prompts, and preserves paused state on cancel. With Wi-Fi
  only on, adopted transfers that may use cellular (including resumed tasks
  without `originalRequest`) are parked with resume data. Imports refuse a
  GGUF whose tensor data runs past the end of the file.
- Security: `WebPageFetchService` synchronizes `didFinishCollecting` metrics
  so the DNS-rebinding IP check never races fail-open and cleans up early-exit
  entries. The Local API's auth lockout evicts its longest-idle sources
  instead of resetting all of them. The web activity log is excluded from
  device backups.
- Output & Answer cards: tightened `AssistantOutputSanitizer.clean` bare-role
  truncation to avoid cutting prose headings or role lists; fixed a closed-range
  OOB/delimiter bug in `AnswerComponents.mergingRepeatedArrayKeys`; enabled
  `.tree` left-right diagrams with Dynamic Type scaling; fixed `ComponentForm`
  Dark/OLED contrast, placeholder seeding, wrapping, and 44 pt touch targets;
  aligned Copy/Share Markdown export with rendered cards.
- Models, Voice, Home & Appearance: fixed `SwipeToDeleteContainer` overlay
  hit-testing (revealed Delete button is tappable) and ScrollView-cancel
  gesture lock; added an escapable category-filter bar and single-tap
  Load/Cancel state in Models; fixed `storageSummary` when free disk is
  unavailable; deduplicated installed presets and sorted installed-first in
  Voice pickers; fixed `VoicePickerSheet` double border and `ListeningPickerSheet`
  padding/selection trait; replaced `actionRow`'s `GeometryReader` with a
  Dynamic Type-safe 1:2 layout; fixed `WS.bg` dark-trait contrast and live
  Dark↔OLED switching; kept `VoiceConversationView` OLED backdrop true black;
  applied `.preferredColorScheme` to sheets; fixed `HomeView` server toggle
  race/persistence/VoiceOver and model/byte totals; fixed `MarqueeText`
  Reduce Motion, VoiceOver rest position, and static edge fade; fixed
  Settings Appearance picker width and double dividers; localized User Guide
  search.
- Localization, Accessibility & Tests: translated 177 User Guide/tip/quick-help
  strings across all 15 languages; repaired and validated
  `InterfaceStringManifest.json`'s 226 `{{n}}` templates; bumped interactive
  controls to 44 pt minimum tap targets; tightened `audit_ui_metrics.py` for
  `.padding` ternaries; excluded the local `ScreenshotTourUITests.swift`
  harness from the default UI test target; added regression unit tests for
  `storageDirectoryName`, `moeCacheOverride`, NVFP4 presets, output
  sanitization, truncated GGUFs, and `AnswerComponents`.

## [3.9.2] - Build 201 (Qwen4-35B-A3B NVFP4 Fast preset, audit fixes)

- New catalog preset **Qwen4-35B-A3B NVFP4 Fast**
  (`qwen4-35b-a3b-nvfp4-fast-gguf`). The NVFP4 experts are requantized to
  Q2_K and the Q8_0 trunk is kept: 36,324,098,240 bytes in 6 shards, pinned
  to `Hugme06/Qwen4-35B-A3B-NVFP4-GGUF@eb38b555`. It installs side by side
  with the NVFP4 preset, which is unchanged. Validated through llama.cpp on
  a 4-block slice: mean KLD 0.0092 vs the NVFP4 slice, against 0.436 for a
  doubled-scale control.
- Critical memory pressure no longer waits behind an in-flight reply before
  re-checking headroom and unloading (`DeviceSafetyMonitor.handleCritical`).
- Reset all data now also removes Lens debug PNGs from Documents. Its
  confirmation copy now correctly says iCloud conversation copies are
  deleted (15 languages).
- `DeviceTierAdvisorTests` now pin the build-197 expert-cache envelope:
  3/4 of spare Metal, a 4 GiB cap, and a 1e9-byte floor.

## [3.9.2] - Build 200 (Game Mode declaration removed)

- Removed `LSSupportsGameMode` from the app Info.plist: Game Mode cannot
  activate for this app's category (Apple requires the Games category and
  rejects non-game apps that enable it), so the key was inert — and it would
  block future App Store submission. Shipped IPA verified: key absent.
- No other changes; Expert cache override and all performance behavior
  identical to builds 198/199.

## [3.9.2] - Build 199 (Qwen4-35B-A3B NVFP4 featured)

- TestFlight build 199 (3.9.2, VALID first try, build UUID
  `9ce71cff-1a64-462e-8b8d-9cf238fdc1a6`). What's New features the
  **Qwen4-35B-A3B NVFP4** preset: NVFP4 experts + Q8_0 trunk (44 GB, 6
  shards), 32k context, thinking + tool calls, ~4.6 GB peak RAM on 12 GB
  iPhones via SSD-streamed MoE with the hot-expert cache, fully resident
  on Metal on Mac; paired with the build 198 Expert cache override.
- Settings promo card now promotes **Vamp Control: Remote Desktop**
  (apps.apple.com/app/id6762654508) with a new `vamp_app_icon` imageset
  instead of Token AI. No other code changes vs build 198.

## [3.9.2] - Build 198 (Game Mode, expert-cache override)

- Added `LSSupportsGameMode` to the app Info.plist (iOS 18.6+): Game Mode can
  now turn on at launch — suppressed background activity and CPU priority
  while models generate (visible as the status-bar pill).
- New **Expert cache** setting (Settings → Advanced): Auto / 2 / 3 / 4 GiB
  manual override for streamed-MoE GGUFs. Auto keeps the 3/4-share formula;
  a manual size is clamped by the same hard Metal/dirty ceilings
  (`GGUFLoadPolicy.moeCacheOverride`), so an oversized choice falls back to
  what fits. Load log now reports `cacheOverride=<n>GiB`.
- Localization: "Expert cache" translated across the 15-locale catalog via
  `export_tables`; "{{0}} GiB" unit string identical everywhere.

## [3.9.2] - Build 197 (MoE cache envelope 4 GiB / 3-4 share)

- `moeCacheBudget` envelope raised: floor 1.0 GiB, **3/4** of remaining
  Metal/dirty headroom (was 2/3), **4 GiB** cap (was 3 GiB). On-device NVFP4
  round 2 measured 10.29 tok/s with the cache RAM-bound at 2.88 GiB — both
  bounds had room; the envelope grows for cache-starved tiers (Qwen4-35B-A3B
  NVFP4 coverage ~14% → up to ~19% of the 19 GB expert pool; IQ1/IQ2/IQ3 also
  benefit). Jetsam check: gen-end footprint 4.44 GB + extra cache stays >3 GB
  under the 12 GB-tier ceiling. Merged with the parallel session's
  `cpuInputEmbeddingBytes` accounting fix; 40/40 focused tests green.

## [3.9.2] - Build 196 (NVFP4 Q8_0 trunk, cache floor fix)

- Re-exported `Qwen4-35B-A3B NVFP4` with a **Q8_0 trunk** (`Hugme06` revision
  `5199bf8c4228cda730d5dc10a5708c53498ecb23`, 6 shards, 43,873,845,440 B): the
  BF16 backbone of the first export left `metalBudget − dense` at 1.4975 GB —
  2.5 MB under the 1.5 GB `moeCacheBudget` floor — so the Metal MoE expert
  cache silently turned OFF and on-device decode ran at flash-read speed
  (1.55 tok/s). The Q8_0 backbone (~3 GB, near-lossless) restores the full
  ~2.8 GiB cache envelope, roughly halves load time, and drops ~2.2 GB from
  the download. NVFP4 experts and the FP8 PLE table are unchanged (bit-exact).
- `moeCacheBudget` floor lowered 1.5 → 1.0 GiB so cache-starved MoE models
  get a partial cache instead of silently running cacheless.

## [3.9.2] - Build 195 (Qwen4 NVFP4 tier, Mac streaming fit)

- Added the `Qwen4-35B-A3B NVFP4` preset (`Hugme06/Qwen4-35B-A3B-NVFP4-GGUF`,
  7 shards, 46 GB): self-hosted GGUF of RadixArk's Model Optimizer checkpoint —
  routed experts NVFP4 W4A4 with FP8-E4M3 block scales and per-expert
  `.scale`/`.input_scale` tensors, the FP8 PLE n-gram table, BF16 trunk, 12 GB+
  iPhone SSD-streamed residency (~4.6 GB peak).
- Added the `Qwen4-35B-A3B IQ2` (UD-IQ2_XXS, 23.4 GB) and `Qwen4-35B-A3B IQ3`
  (UD-IQ3_XXS, 28.7 GB) Unsloth presets alongside the shipped IQ1_S preset
  (same repo tail storage layout, unchanged installed directories), and the
  official `Qwen4-35B-A3B Q8_0` (ggml-org, 49 GB) Mac-only preset.
- `MemoryAdvisor.fit(forFootprint:)` on Mac hosts now returns `.tight` instead
  of `.over` for footprints above the process ceiling: macOnly GGUFs stream
  through mmap-backed lazy loading, so resident-RAM overflow is a paging cost,
  not a hard failure (the oversized Qwen4 Mac tiers were previously invisible
  and blocked on every Mac). iOS keeps the hard Jetsam gate. Regression test:
  `MemoryAdvisorFitProbeTests` (platform-gated).
- Localization catalog regenerated through `audit_localizations.export_tables`
  for the new NVFP4 subtitle (technical spec string, identical across locales).

## [3.9.2] - Build 193 (voice polish)

- Voice model picker (quick menu and sheet) lists downloaded, usable models
  first — the not-installed presets follow instead of leading.
- The large-model hint on Voice is a bordered surface card with an icon
  tile and a real bordered Change button; the voice dock controls
  (end / mute / interrupt / listening) use the app's monochrome
  surface-circle + hairline-border language instead of tinted blobs.
- New **Reasoning** toggle in the Voice status row (`voiceReasoningEnabled`,
  off by default). The native-audio generate path never forced
  no-thinking — only the text path did — so thinking-capable audio models
  leaked reasoning into the transcript and the pre-speech wait; the
  toggle now gates both paths, and chain-of-thought is still never read
  aloud.
- The Home dashboard fills the viewport: spare space spreads between
  cards (capped flexible gaps) and splits above/below the block instead
  of pooling under the last card while the header hugged the status bar.
- Interface catalog completeness: 54 new strings translated across all 15
  languages; version metadata (CITATION.cff / codemeta.json / SBOM) synced
  to 3.9.2.

## [3.9.2] - Build 192 (swipe-to-delete fix)

- Models tab swipe now behaves under every gesture: the drag in
  `SwipeToDeleteContainer` locks direction once per touch (horizontal
  motion slides the row, vertical yields to the parent ScrollView), so a
  diagonal swipe can no longer leave the card motionless. The end-of-drag
  check no longer fires a full-swipe delete for a drag the card never
  visually performed, and the 180 pt auto-delete trigger is gone — a
  strong flick latches the row open instead. Deletion now happens only by
  tapping the revealed Delete button, which still presents the
  confirmation alert.

## [3.9.2] - Build 191 (appearance + fixes)

- Appearance system parity with Token AI: a **System** option (new-install
  default) that follows the OS light/dark setting via an optional
  `resolvedColorScheme`, a system-aware root theme modifier
  (`appearanceTheme()`), and Settings → Appearance gaining the System segment.
- OLED retune: true-black page with dark-mode surface elevations
  (0.12/0.16/0.20, 15%/25% hairlines) so cards read as cards on OLED panels —
  Token AI `ODPageBackground` model; WCAG verified (ink 14.1:1, ink2 8.0:1,
  semantics 5.1–8.0:1 on cards).
- The redesigned Voice/Models/Home screens follow the chosen appearance
  (`WS.bg`: #F5F5F7 light canvas / #131313 dark page / true-black OLED;
  `VoiceConversationView` stops pinning dark inline).
- Swipe-to-delete fixed: `SwipeToDeleteContainer` uses `simultaneousGesture`
  so the hand-rolled drag fires for touches that begin on the card's
  full-width header button; taps and vertical scrolling unaffected.
## [3.9.2] - Build 190

- Workspace redesign of the Voice, Models and Home surfaces
  (`WorkspaceKit.swift` + rewritten `VoiceLibraryView.swift`,
  `ModelsManagerView.swift`, `HomeView.swift`, restyled
  `GettingStartedCard`): formal monochrome language — white cards,
  near-black ink, hairline borders, semantic Dark Mode mapping — with
  shared components (ModelStatusBar, IconButton, Primary/Secondary/Mini
  buttons, InsetList, SectionLabel, Segmented, StorageBar, SpecCard,
  TalkControl, Dynamic-Type scaled type).
- Voice tab: talk-first screen driving `VoiceConversationService`
  inline (animated rings from the live mic/playback level, session
  timer), model status bar with Ready/Loading %, settings inset list
  (voice picker with search, engine picker, listening provider picker).
- Models tab: Installed/Catalog segmented control, real storage bar,
  per-model spec cards (PARAMS/QUANT/SIZE/CONTEXT) with Loaded/Load/Get
  controls, loaded-first ordering, swipe-to-delete, conditional
  downloads bar, overflow menu (downloads/storage/guided/help/Edge).
- Home tab: shortcut row (Lens/Voice tiles + full-width Local API
  Server row with inline ink-tinted start/stop toggle bound to
  `LocalAPIManager`, live "Running on <ip>:<port>" subtitle) and a slim
  "Private by design" capsule bar with real model/storage counts.
- `scripts/audit_ui_metrics.py` skips `WorkspaceKit.swift` (the new
  design-system scale file, like `AppDesignSystem.swift`).
## [3.9.1] - Build 189

- Enabled Qwen4's embedded MTP speculative draft head in `LlamaCppBridge.swift`
  (depth 1 — fastest on Apple Metal per llama.cpp `#33832`): a one-layer
  `LLAMA_CONTEXT_TYPE_MTP` context drafts the next token from the target's
  unmasked `h_nextn` state rows and verification decodes `[pending, draft]` in
  one target pass; a rejected draft rolls back with one recurrent-snapshot trim
  (`n_rs_seq = 1`). Prefill/pre-warm chunk catch-ups keep the drafter aligned,
  hybrid DeltaNet checkpoints now carry the draft state, and any draft failure
  (creation, warmup, mid-run misalignment) silently reverts to standard decoding.
- Raised the Metal MoE expert cache cap to `3 GiB` (`2/3` of headroom, with
  `2 GiB → 1 GiB → 0` step-down) plus a dedicated `192 MiB` MTP-layer cache
  (`GGUFLoadPolicy.mtpMoECacheBudget`); the trunk cache now excludes the MTP layer.
- Switched MoE-streaming text contexts to a `q4_0` K/V cache with Flash
  Attention (`GGUFLoadPolicy.prefersQ4KV`) — half the `q8_0` footprint with
  negligible quality loss — with automatic `q4 → q8 → f16` fallback.

## [3.9.1] - Build 187

- Updated the default app icon (`AppIcon-1024.png`), Settings icon preview (`AppIconPreview-256.png`), and in-app brand logo (`app_logo_small.png`) to the new full-bleed **Porcelain Minimal** variation, keeping the exact sculpted eye design and high-contrast striated iris without the heavy outer bezel.

## [3.9.1] - Build 187

- Raised the bounded Metal MoE LRU expert cache cap (`GGUFLoadPolicy.moeCacheBudget`)
  from `1.5 GiB` (`1/3` of headroom) to **`2.0 GiB`** (`1/2` of headroom) with
  gentle `2 GiB → 1 GiB → 0` load-time fallback in `LlamaCppBridge.swift`, keeping
  ~25% of routed experts resident on Metal on 12 GB+ iPhones running Qwen4-35B-A3B.

## [3.9.1] - Build 186

- Fixed `ConversationTitler` wiping the active GGUF KV/DeltaNet cache right after
  Turn 1 (which previously forced Turn 2 to re-prefill from token 0, costing ~7.5 s
  on Qwen4): GGUF chats now use an instant local heuristic title while keeping 100%
  of the conversation prefix cache warm.
- Compacted `ToolRunner.systemPromptAddendum` (~400–500 fewer boilerplate tokens
  with all 12 tools, parameter schemas, and safety rules intact), shrinking the
  Turn-1 static system prompt so background pre-warm finishes sooner.
- Raised GGUF prefill `n_batch`/`n_ubatch` to `1024` for high-headroom MoE-streaming
  iPhones (≥ 2.5 GB available, with automatic `1024 → 512` step-down on retry),
  halving flash-expert sweep count so system pre-warm finishes in a single chunk.

## [3.9.1] - Build 185

- Upgraded bundled `llama.cpp` to `88405c1af` (rebased `Patches/llama.cpp-ptq1_0.patch`)
  bringing iOS `F_NOCACHE` direct I/O for the MoE expert cache (`#34038`, ~2.7–2.8×
  faster cold flash-streamed prefill and up to 2.6× faster decode on Qwen4),
  direct depthwise Metal PLE convolution (`#34164`), in-graph MoE cache lookup/fill
  (`#33963`), and sparse Flash Attention scratch savings (`#33978`).
- Added `Patches/llama.cpp-qwen4-apple-perf.patch` bundling zero-blit unified-memory
  Metal copies (`#34165`), grouped Metal `mul_mat_id` at 128+ token-expert pairs
  (`#34110`), deferred Qwen4 lazy PLE gather (`#34015`), skipping unused MTP layers
  in the default MoE cache (`#34216`), and macOS/Catalyst `F_NOCACHE` direct I/O
  (`#34226`).
- Aligned GGUF text prefill chunks with the full load-time `n_ubatch` (`512` on iOS,
  `1024` on Mac Catalyst; compact recurrent Gemma keeps `64`) and split decode vs.
  performance-core batch thread counts (`n_threads` / `n_threads_batch`).
- Added cooperative background system-prompt pre-warming after GGUF `.ready`
  (preserving completed chunks on early user sends) and bounded
  `LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY` state checkpoints so hybrid recurrent models
  (Qwen4 DeltaNet) reuse prior prefix/turns on follow-ups instead of clearing from
  token 0.

## [3.9] - Build 183

- The card slash-command directive now embeds a complete worked example
  (a full diagram/chart/table/… JSON block) right on the user turn — small
  on-device models copy a pattern placed next to their generation point far
  more reliably than they follow rules summarized in the system prompt,
  which is why Nemotron 2B kept writing single-node diagrams from rules
  alone.
- Degenerate diagrams render instead of falling back to raw text: a single
  node with no edges draws as a lone-box card (zero nodes stays unparsable).

## [3.9] - Build 182

- Card parsing tolerates the small-model type spellings: flow/flowchart/
  mindmap/workflow → diagram, graph/barchart/plot/histogram → chart,
  tip/warning/alert/callout → note (warning tone inferred from the type),
  progress/percentage/gauge → meter, todo/tasks → checklist, howto/
  tutorial/recipe → steps, schedule/events → timeline, vs/comparison →
  compare, fact/keyvalue → facts, stat/metrics → stats, choice/question →
  choices, option/suggestions → options, input/survey → form,
  spreadsheet/grid → table.
- Diagrams missing declared nodes are repaired: each edge endpoint that was
  never defined is materialized as a plain box before filtering, so the
  observed one-node-plus-phantom-edge reply renders as a real two-node
  card instead of raw text.
- The reply sanitizer cuts at leaked chat-template role boundaries (a bare
  "user"/"assistant"/"system" line followed by the model answering its own
  turn), fence-aware so code blocks containing those words survive.
- The repeated-array-key repair pass is now depth-aware: only top-level
  keys merge, so compare's left/right "points" (and any nested array) can
  no longer be corrupted by the merge.
- The on-device card instructions ask for at least 3 named nodes.

## [3.9] - Build 181

- IDE-style slash popup in the Assistant composer: typing "/" pops up a
  Commands strip above the input with all card commands plus /mac as glass
  capsules (accent glyph + monospace command, one-line purpose caption). It
  filters as the command is typed, steps aside once a space starts the
  prompt, and tapping inserts the command with a trailing space while
  keeping the keyboard up. Works on the Catalyst Mac composer too.

## [3.9] - Build 180

- Card rendering is robust to the small-model quirks observed on Nemotron
  3.5 Bolt 2B: a ```json-tagged block whose content parses as a component
  now renders as a card (JSON Mode replies still keep their code block);
  repeated top-level array keys ("nodes":[…] … "nodes":[…]) are merged into
  one array by a fence- and string-aware repair pass, so the release-pipeline
  diagram the model wrote arrives complete; bar charts accept a single
  point; and stray chat-control tokens are stripped before rendering.

## [3.9] - Build 179

- Card slash commands in the Assistant: /diagram /flowchart /mindmap /graph
  /chart /table /timeline /checklist /compare /steps force a card reply with
  a hard directive on the model-visible turn ("answer with the block, never
  refuse, never describe in words"), while the displayed text stays
  untouched. Documented in the Quick Guide and User Guide.
- Bare component JSON now renders: small models that skip the ```cards fence
  (observed on Nemotron 3.5 Bolt 2B) get their JSON wrapped by a fence-aware
  pass that leaves existing fences, JSON Mode, and tool markup untouched.
- Stray chat-control tokens (<|im_end|> and family) no longer leak into
  rendered replies; thinking-block markers are preserved for the parser.
- Bar charts accept a single point; line charts still require two.

## [3.9] - Build 178

- Fixed the on-device card refusal reported on build 177: small models read
  "draw a graph" as image generation and answered "I cannot draw a graph
  directly". The keyword-gated card instructions now open by explicitly
  teaching the model that it CAN draw — drawing means writing a `cards` JSON
  block, not generating an image or calling a tool — and that a request for a
  card must be answered with the block instead of a refusal or a prose
  description.

## [3.9] - Build 177

- Answer cards in the Assistant: the model can now draw part of a reply as a
  native card instead of plain text. Ask with a card keyword — table, chart,
  graph, diagram, flowchart, checklist, timeline, compare, pros/cons
  (Turkish: tablo, grafik, diyagram, akis, karsilastirma) — and the reply
  renders natively: tables, Swift Charts bar/line charts, node-and-edge
  diagrams (flow/tree with decision and terminal shapes), tickable
  checklists (ticks persist per conversation), tappable choices/options,
  and fill-in forms whose answers return as the next user message. The
  grammar is keyword-gated per turn so an on-device context window is only
  spent when the request names a card; Private Cloud turns opt in via
  Settings; JSON Mode and Core AI are unaffected. Copy/Share on a card
  reply exports clean Markdown; a plain Markdown table the model writes is
  converted to a card automatically. The Assistant Quick Guide and the
  User Guide document the keywords.
- Fixed the fit badge: a model that actually fits the device no longer
  shows a bogus "tight fit" (Nanbeige was missing from the recognized
  LLM families, which routed every Nanbeige repo through the
  unknown-architecture warning regardless of RAM). Non-memory marginals
  now say "may not load" instead of borrowing the "tight fit" copy.
- Design polish: the light-theme warning color is now a clear burnt
  orange instead of muddy brown (contrast 4.9:1); download progress, the
  Active downloads header, and GGUF chips use the neutral accent; the
  "won't run on this iPhone" banner uses the app's chip construction
  (faint tinted fill + hairline border).

## [3.8] - Build 175

- Added a native per-turn reasoning switch (`lightbulb` / `lightbulb.fill`)
  to the Assistant composer for models whose chat template or catalog entry
  supports switching thinking on and off (Qwen 4, MiniCPM5-15B-A2.5B, LFM3,
  Qwen 3/3.5 thinking models), with scoped settings observation and full
  15-language accessibility labels.

- Updated `llama.cpp` to `b13032` (`845648f8a`) with native Qwen 4 (`qwen4exp`)
  support, `LLAMA_LAZY_MODE_ON` lazy PLE streaming, `llama_moe_cache`, and
  rebased `Patches/llama.cpp-ptq1_0.patch` (preserving LFM3-Omni and Ternary
  Bonsai 2.5 27B).
- Added `Qwen4-35B-A3B IQ1` (`unsloth/Qwen4-35B-A3B-GGUF`, UD-IQ1_S, 21.3 GB)
  with automatic SSD-streamed MoE experts and bounded `moe_cache_size` for
  12 GB+ iPhones and Apple silicon Macs, alongside `Qwen4-35B-A3B` Q4_K_M
  (`ggml-org/Qwen4-35B-A3B-GGUF`, Mac only) in collision-free storage folders.
- Added `MiniCPM5-15B-A2.5B` (`openbmb/MiniCPM5-15B-A2.5B-GGUF`, Q4_K_M,
  8.49 GB, Apache-2.0) running natively on `llama.cpp b13032` (`minicpm5_moe`)
  with automatic SSD-streamed MoE experts on 12 GB+ iPhones, full Metal
  residency on Apple silicon Macs, dedicated `minicpm5` ChatML/thinking/tool
  template handling, and MLX compatibility gating.
- Added separate **Import folder** and **Import file** actions in Models and
  the model picker using security-scoped (`asCopy: false`) pickers so iOS Files
  allows selecting model folders directly without duplicate copies, and
  reconciled empty weightless registry directories on launch.
- Hardened Hugging Face background downloads against corrupt/expired `URLSession`
  resume data and 1-hour Xet-bridge signed redirect expiration (`NSCocoaErrorDomain`
  259/3840 and HTTP 401/403/416 automatic fresh fallback), preserved pinned
  revisions/allowlists across registry reconciliation, and fixed iCloud backup
  exclusion on wrapped-folder imports.
- Hardened pre-release safety & compliance: fixed `MemoryAdvisor` 0-byte headroom
  handling, staged GGUF fallback on `contextInitFailed`, Qwen 4 `<think>` JSON
  tool-call guards, `AssistantModelSettingsView` reload persistence, bundled
  OpenMono SIL OFL 1.1 text in `ThirdPartyLicenses.txt`, gated unentitled
  CarPlay linkage, and purged stray FastVLM tokenizer/processor files from `.app`.
- Added Mac Catalyst sandbox entitlements for Calendar/Reminders assistant tools
  (`com.apple.security.personal-information.calendars`) and persistent
  app-scoped security-scoped bookmarks
  (`com.apple.security.files.bookmarks.app-scope`).
- Enabled at-rest file Data Protection
  (`NSFileProtectionCompleteUntilFirstUserAuthentication`) on iOS and a
  Debug-only `increased-debugging-memory-limit` entitlements configuration with
  Release preflight guards.
- Added iOS 26+ Background GPU continuation (`BGContinuedProcessingTask` with
  `.gpu` resource) for user-initiated assistant and image generation runs.

## [3.6.3] - Build 168

- Bundled the OpenMono monospace family (v1.001, Regular/Medium/SemiBold/Bold,
  [anomalyco/openmono](https://github.com/anomalyco/openmono)) and switched the
  shared `mono()` typography helper from the system monospaced design to the
  bundled faces, with automatic fallback if registration fails. All technical
  and data surfaces (model metadata, status labels, attributions) now render
  in OpenMono; display and body typography is unchanged.
- OpenMono is credited in Settings → Legal → Attributions under a new
  "Typography" section (SIL Open Font License 1.1, source and license links),
  and the full OFL text ships in the bundled license document and in
  `LICENSES/OpenMono-SIL-OFL-1.1.txt`. Also recorded in
  `THIRD_PARTY_NOTICES.md`, `REUSE.toml`, and the site stylesheet header.
- The marketing site now loads OpenMono as a webfont for its existing
  mono-for-data surfaces (labels, feature-matrix table, signals, build card);
  the previous `SF Mono` / `Roboto Mono` fallback stacks remain in place as
  fallbacks. Stylesheet moved to `styles-3.6.3-mono.css`.

## [3.6.2] - Build 167

- Hardened memory-pressure and Jetsam safety: zero available process memory on
  physical iOS no longer falls back to the entitlement ceiling estimate, and
  critical-pressure shedding awaits GPU cache reclamation before re-measuring.
- Fixed concurrency races and continuation leaks across Core AI foreground
  downloads, `AudioTranscriptionService`, `LensInferenceLoop`, `WhisperRuntime`,
  `LlamaCppVLM` token prefix caching, and `ConversationStore` persistence/wipe.
- Hardened `LlamaCppBridge` C interop (safe `INT32` GGUF array reads, dynamic
  `llama_token_to_piece` buffers, EXIF image orientation normalization, context
  bounds checks) and closed GGUF/FastVLM/ImageGen/Voice residency & lifecycle
  gaps.
- Hardened Mac Bridge, Local API, and Web safety: stop `BridgeManager` on app
  backgrounding, cap concurrent connections and pre-auth buffers on
  `BridgeServer`, enforce TLS 1.2+ and opt-in P2P, restrict QR pairing to LAN
  hosts with non-trapping port parsing, hash Keychain pairing account keys,
  fix `/m` command boundary matching, expand `WebContentSanitizer` and private
  context taint checks before outbound web search, and add `1C8F.1` App Group
  `UserDefaults` declarations to both privacy manifests.
- Migrated conversation history from `Documents/` to private
  `Application Support/Conversations/` (with automatic one-time migration) and
  persisted tool-call replay payloads and image thumbnails.
- Fixed SwiftUI, accessibility, and Mac Catalyst defects: `KCollapsibleSection`
  nested `Button` VoiceOver issue, Voice Orb tap-to-resume on `.paused`/`.failed`,
  nested `NavigationStack`/`ScrollView` in Settings, `VoiceSettingsView`
  per-model override refresh, Reduce Motion gating, Mac Catalyst composer focus
  and IME handling, and disabled `ENABLE_TESTABILITY` in Release builds.

## [3.6.1] - Build 166

- LFM3 GGUFs get a context window sized to free memory, up to the device cap
  (16K on 12 GB iPhones), instead of staying at 4K. Their header lists KV
  heads per layer with none in the first layer, which the sizing read as
  "unknown"; it now reads the per-layer list from the GGUF header.
- The repetition-penalty setting now reaches GGUF chats. It was passed with a
  look-back of -1, which llama.cpp treats as off, so a model that started
  repeating itself ran to the token limit. The look-back is 64 tokens.
- A long prompt that fits a GGUF's context window is no longer cut. Cutting
  started at half the window and removed the start of the system prompt; it
  now starts only when the reply would get less than an eighth of the window.
- A request to build a page or write code no longer triggers a web search
  because its description mentions weather, prices or "current" values; the
  search ran and the reply summarized the page it found. A `file_read` call
  for such a request is skipped too, instead of showing a file picker.
- The automatic chat title reads the first 600 characters of the first
  message instead of all of it (18 s on a 27B model for a long prompt).
- A GGUF that runs fully on Metal sizes its context window inside the GPU
  budget, and a warm-up decode proves the placement: if Metal refuses, the
  load drops to the 4K window and then to the CPU instead of reporting ready
  and failing every reply.
- GGUF text chats run on the CPU in the iOS Simulator, where the Metal driver
  trapped during 8-bit KV cache setup.

## [3.6] - Build 164

- A long first reply in a new chat no longer leaves the screen blank for a few
  seconds when it finishes. The chat re-scrolls as soon as the reply's final
  layout is in, instead of waiting for the background title generation.
- Includes everything in 3.5.6 below (TestFlight only).

## [3.5.6] - Build 163

- Ternary Bonsai 2.5 27B runs on 12 GB iPhones as well as Mac. The preset now
  downloads the 6.0 GB `PTQ1_0` GGUF instead of the 7.7 GB `Q2_0` file (same
  ternary weights). `Patches/llama.cpp-ptq1_0.patch` adds the PTQ1_0 type and
  PrismML's Metal kernels to llama.cpp; `scripts/build_native_frameworks.sh`
  applies it, so rebuild `llama.xcframework`. A Mac that already has the Q2_0
  file needs the new download.
- A GGUF that fits 0.85 × the GPU working set now runs every layer on Metal
  straight from the memory-mapped file, on iPhone too; the 12-layer cap applies
  only to larger files. Devices below that budget (under 12 GB RAM) refuse the
  Bonsai 2.5 download up front.
- An imported GGUF whose file name lacks "gguf" (for example
  `LFM3-1.7B-Uncensored-AD-Q6_K`) no longer fails at app launch with a
  `config.json` error: the saved selection was resolved before the import was
  listed and went to the MLX loader. The runtime now comes from the folder's
  contents.

- Assistant restores its runtime-status row while editing an empty conversation,
  keeping model setup reachable after the empty-state controls disappear.
- Voice layout clamps its minimum height during initial and transient small
  layouts, avoiding a negative frame size.

- Model downloads keep the selected revision for file listings, size checks,
  retries and transfers. An unavailable pinned revision now reports an error
  instead of silently downloading a different revision.
- Curated GGUF assistants load their specified model and audio projector files,
  even when older quantizations share the folder. Imported models retain their
  existing file selection behavior.
- Downloads check that every required file is published before transferring
  weights, preventing incomplete packages from being reported as ready.

## [3.5.5] - Build 161

- llama.cpp updated to b12662. On iPhone, Metal work is split into shorter
  command buffers, so long ternary Bonsai GGUF graphs no longer hit the GPU
  timeout. The build also runs Ternary Bonsai 2 / 2.5 `Q2_0` files (Hadamard
  activations, b11556+). Rebuild `llama.xcframework` after pulling.
- Ternary Bonsai 2.5 27B added for Mac (2-bit `Q2_0` GGUF, 7.7 GB, text
  only). It is too large for the iPhone app memory limit. On Mac, large GGUFs
  now run every layer on the GPU; iPhones keep the 12-layer cap above 3 GiB.
- The Mac (Catalyst) build links again. ONNX Runtime has no Mac Catalyst
  build, so KittenTTS, Paradee and Supertonic voices are unavailable on Mac
  (the Podfile leaves it out of the Mac link). Pods share the app's iOS 18
  floor, the camera's multitasking call is iPad/iPhone only, and the
  Catalyst llama slice links `libvendor-hash.a` (llama.cpp b12662+).
- Mac follows Mac conventions: Return sends a chat message (Shift or Option
  + Return adds a line). Home, Models, HF search, the voice picker, the image
  model note, the unsupported-device cards and the Core AI import error say
  "Mac" instead of "iPhone". The ONNX voices are marked iPhone/iPad-only and
  stop offering a download that could not run; the voice picker and Voice
  settings no longer list them as selectable engines.

## [3.5.4] - Build 160

- Settings shows a card for Token: Local AI & Code Studio under the category
  list; tapping it opens the App Store listing. The subtitle is in all 15
  languages. App Store Connect closed 3.5.3, so this build uses 3.5.4.

## [3.5.3] - Build 159

- Models tab rebuilt. My Models shows storage used and free, which model
  Assistant, Lens and Voice use, and one grouped list of installed models
  (Core AI packs included). Search and filters appear from six models up.
- Discover shows the top three per category with See all, and every row has a
  one-tap Get button with progress in place; image rows keep the parental PIN
  gate. Edge mode and Guided setup moved into the ••• menu.
- Model pages follow the App Store layout: name and size, one main action,
  an info list (size, memory fit, devices, runtime, repository) and an actions
  list. The app-wide "Smart handling" card is gone (it lives in Settings).
- Recommended setups are a grouped list that warns about low storage or
  memory; KittenTTS Mini resolves to the real model; Kokoro's size reads
  ~330 MB, its real download.
- Downloads uses a standard title bar; sizes use one number format.
- Settings is one grouped list with sentence-case labels and native switches;
  Lens notices stay dark over the camera; Home and Voice use one tile size.
- New interface text in all 15 languages, and "Get" uses App Store wording.

### Build 158

- Buttons use Apple's Liquid Glass styles (`glassButton`): prominent glass for
  a screen's main action, glass for secondary ones, system capsule shapes.
- One layout scale: spacing is 16 pt × φⁿ, text uses Apple's text styles and
  follows Text Size, radii and tile sizes come from four values each. Screens
  share a 16 pt edge and a 10 pt gap between cards.
  `scripts/audit_ui_metrics.py` keeps new code on the scale.
- The "Running tool" and "Image generated" toasts are gone (the chat already
  shows both), and toasts no longer overlap the conversation or Lens controls.
- A finished reply switches to its formatted version without a cross-fade.
- During image generation the assistant no longer offers Load, and the
  progress card drops its stale status line.
- The Analyze button sits on the generated image; Lens hides its scan frame
  behind the camera-unavailable and paused panels.
- Model lists: Get buttons keep their width, and "Suggested · best fit first"
  is a description line rather than a second header.
- Build 157 (a SenseNova model test) was reverted; 3.5.3 otherwise matches
  3.5.2.

## [3.5.2] - Build 155

- "Clean up partial downloads" no longer deletes a paused download or its
  resume data.
- A chat turn is saved when it is sent and again when the app goes to the
  background, so a reply cut short by the system keeps the prompt.
- A chat history file that cannot be read (for example while the device is
  locked) is left in place and loaded again later instead of being set aside
  as corrupt.
- Onboarding asks before a model download starts on cellular data, and a
  model marked "won't fit" can no longer be chosen there.
- Image generation stops before decoding when it is cancelled or the app goes
  to the background. A model disabled after repeated failed runs can be
  re-enabled with Try Again.
- Reset App Data also deletes the iCloud copies of conversations when sync is
  on, or marks them for deletion at the next sync when iCloud is unreachable.
- Local API: a streamed reply cut off by the response deadline reports a
  truncated finish reason instead of a normal stop.
- Lens shows why a caption was paused instead of "Analysis complete", and
  ignores the late result of a cancelled caption. Photos picked from the
  library are decoded downsized, off the main thread.
- Importing a model folder keeps its full name and removes a half-copied
  folder when the import fails.
- Resuming a partly downloaded file is no longer refused for disk space it
  does not need.
- Switching or clearing a chat stops the reply in progress, and stopped
  replies stay marked after the chat is reopened.
- Voice answers appear in the transcript as they are spoken: the text reveals
  one sentence at a time, the box keeps the current sentence in view, and the
  highlight fills word by word. Replies no longer repeat sentences in the
  transcript, and replaying a reply shows it once.
- A voice reply's highlight no longer freezes when refined timing arrives
  during playback, and it clears when the reply finishes.
- Downloads can be paused and resumed. Pause keeps every downloaded file;
  cancelling a download now asks first, because it deletes them.
- A download that was running when the app was terminated continues on the
  next launch, and attaches to a transfer the system is still running instead
  of starting the same file twice.
- Downloading a GGUF repository from search fetches one quantization (4-bit
  preferred) and its projector instead of every variant, and the size shown
  before downloading counts only those files. Loading a folder that holds
  several quantizations picks the same file every time.
- GGUF chat models are accepted in search results; search results in Models
  use the compatibility verdict and pre-download sheet.
- SmolVLM2 downloads only its Q8 model and projector (about 520 MB, as
  listed) rather than all four files in the repository.
- Curated MLX and vision catalog entries are pinned to reviewed revisions,
  falling back to the default branch if a pinned commit disappears upstream.
- Choosing an assistant model that is not installed starts a normal Models
  download instead of fetching it invisibly while it loads.
- Importing a model from Files moves the picked copy into place instead of
  copying it a second time.
- A build without bundled vision weights no longer creates an empty model
  folder; Lens shows the selected model's name and says when it is not
  installed.
- Remove the separate Download Center screen (Settings now opens Models),
  the download Live Activity that had no widget to display it, the FastVLM
  repository setting, and the "Clone your voice" placeholder.
- Voice shows a loading indicator instead of "No voices match" while voices
  load. Settings labels and Home shortcuts use consistent capitalization.
- Turning an iPhone to landscape while typing in Assistant keeps the message
  field above the keyboard; the model status row steps aside there so the
  whole composer fits.
- Voice conversations recover from stalled playback, audio-route changes,
  phone calls and backgrounding, and no longer start a model download.
- Model memory admission trusts the kernel's per-app limit, records measured
  load peaks, and sizes context from free memory; replies can run to 8K
  tokens with one automatic continuation.

## [3.5.1] - Build 148

- Keep Private Cloud Compute opt-in: standard builds use the local-only
  entitlements; `FM_PCC` and the PCC entitlement file are enabled explicitly
  after the managed capability is verified.
- Remove restricted research model artifacts from the app bundle and require
  the local image-safety classifier for Release builds.
- Rewrite camera, photo, microphone and local-network usage descriptions to
  match Lens, voice conversations, the Mac Bridge and the Local API Server;
  advertise the `_localllm._tcp` Bonjour service.
- Allow landscape orientations (`UIRequiresFullScreen` is now off) and keep the
  legacy `codelens` URL scheme so existing links still open the app.
- Bound the Local API: cap concurrent connections and the size of requests
  that have not presented a valid key.
- Catalogue the Live mode, voice-catalog and speech labels in all 15 languages
  and stop the localization audit from flagging SF Symbol names.
- Fix the first-run legal documents: wrapped lines now join into paragraphs,
  `**bold**`/`_italic_` render instead of showing markers, web links are
  tappable, and the "read to the end" gate no longer unlocks while the document
  is still at the top. Consent sheets get an explicit Close button instead of a
  checkmark; copy now says "OnDevice LLM", "license" and "By continuing".
- Fix assistant answers running together: headings, paragraphs, bulleted and
  numbered lists, quotes and tables are now laid out as separate blocks instead
  of being flattened into one line by `Text`.
- Web-search answers: the model is asked for a heading, a short direct answer
  and bulleted sections with [n] citations; when it cites nothing, the sources
  card lists every fetched source and a trailing "Sources:" line is dropped; the
  Web Search card subtitle reads "N sources · names" instead of the internal
  context marker.
- Onboarding: skip is shown on both information pages with a 44 pt target, the
  model picker has a "Not now" button, "Recommended" follows the pre-selected
  device-tier model, and decorative elements are hidden from VoiceOver.
- Accessibility: directional chevrons mirror in right-to-left languages,
  fixed-size text in Code mode, Diagnostics, activity cards and voice views now
  scales with Dynamic Type, "AI" keeps its capitals, small captions start at
  10 pt, and the light-theme green/amber and OLED accent reach 4.5:1 contrast.
- Update MLX dependencies: mlx-swift-lm 3.32.3 with the matching PrismML
  mlx-swift fork revision (upstream 0.32.3 plus the 1-bit kernels),
  swift-transformers 1.3.5 and swift-jinja 2.5.2. FastVLM adopts the new
  `LanguageModel.prepare(_:cache:state:prefill:)` requirement.

## [3.4] - App Store candidate

- Add LFM3 1.7B text, LFM3 VL 2B, LFM3 Audio 2B, and LFM3 Omni 2B GGUF
  presets with pinned revisions, file allowlists, and verified projectors.
- Run LFM3 Audio/Omni voice turns natively: bounded 16 kHz microphone input,
  text or interleaved 24 kHz speech output, and the existing residency,
  thermal, cancellation, and approval policies.
- Decode native LFM3 `<tool_call>` functions in chat, Voice, and the local API
  routes, rejecting incomplete, unknown, duplicate, mistyped, or reasoning-only
  calls before execution.
- Add the QAD LFM3 VL checkpoint, its matching Q8 projector, the publisher's
  low-temperature vision prompt, and a single-residency 4K Lens profile.
  Assistant image turns now fall back across installed VLMs when the selected
  visual model cannot load. Reloading after image grounding preserves the
  conversation model instead of restoring the saved default.
- Discover complete GGUF vision pairs directly under HFModels/GGUFModels, so imported LFM3 VL works even when its catalog category is wrong.
- Recognize imported GGUF VLM pairs in `HFModels/local_<name>`; imported LFM3 VL no longer appears missing or asks for a re-download.
- Prefer LFM3 VL/Omni over SmolVLM for Assistant image grounding, preserve the
  conversation model across vision handoffs, and offer an in-place LFM3 VL
  download when no vision model is installed.
- Accept the optional prompt on native `describe_image` calls, load the selected
  vision model on demand, and fall back to another installed VLM when Lens is
  still using Apple Vision OCR.
- Keep image-generation install guidance visible before the parental lock so a
  locked, uninstalled model still returns an actionable download message.

## [3.3.4] - Release candidate

- Add optional Core AI text inference on supported physical iOS 27 devices,
  with coordinated model residency, memory admission and thermal cancellation.
- Add 15 pinned text packs to the download library, with license links,
  validated installation, cancellation, installed-model selection and storage totals.
- Preserve iOS 18, MLX, GGUF and Simulator support.
- Harden document import limits, knowledge-base cleanup, web fetch limits and
  address validation; improve cancellation during model switching.
- Translate the primary Core AI library controls into the 15 app languages.

## [3.3.3] - TestFlight candidate

### Interface and model library

- Adapt the simplified OnDevice Core AI Studio design with quieter surfaces,
  clearer navigation, and a redesigned Models page.
- Separate downloaded models from discovery, keep import/download/storage
  actions accessible, and move model actions into focused detail sheets.
- Refine the assistant composer with a dedicated message/action row, quieter
  model and attachment controls, and layouts for larger text.

### Localization

- Bundle complete interface catalogs for all 15 supported app languages,
  including native SwiftUI controls, model metadata, and the share extension.
- Apply the selected locale and Arabic layout direction throughout the app
  without replacing the view tree or discarding drafts.
- Add an offline localization audit for missing keys and interpolation tokens.

## [3.3.2] - TestFlight candidate

### Local API

- Replace the Studio Mac shortcut with a Local API Server tile that opens the
  server workspace directly, with an explicit Done action to return Home.
- Add a dedicated API workspace using the app's Studio theme, with explicit
  start, stop, and restart actions and separate listener/model readiness.
- Load installed local models without implicit downloads; offer model cleanup
  and keep cloud targets out of the API model picker.
- Show pinned HTTPS setup recipes for OpenAI, Anthropic, and Ollama clients,
  safely quote shell values, and document the eight supported routes.
- Confirm API key rotation, hide revealed keys on navigation/backgrounding,
  and use the device-only clipboard for credentials and setup commands.
- Validate port changes and persist them before restarting an enabled server.

### iPhone Duo and accessibility

- Keep the native sidebar reveal control available on Home, Models, and Voices.
- Remove redundant zero-state model counters and reflow role controls for
  larger text and narrow windows.
- Reserve a separate composer row above the keyboard so chat content stays
  clear of the editor through folding and resizing.
- Expand custom model and dashboard actions to 44-point minimum touch targets.
- Strengthen secondary and metadata text colors in light and dark appearances.
- Show explicit model setup for missing weights and prepare only installed
  models automatically, with accurate idle and preparing explanations.

### Release preparation

- Bump the app and share extension together to 3.3.2 (123).
- Prepare localized release notes and promotional copy for all six existing
  App Store languages, plus TestFlight testing instructions.

## [3.3.1] - App Store candidate

### Performance

- Convert only the requested page in the history pagination API;
  keep the existing fast path for short transcripts.
- Serialize model-storage scans, coalesce pending requests, and publish only
  the latest totals when they change.
- Avoid publishing unchanged model readiness on tab/foreground refreshes;
  still detect models removed from disk.
- Create the paired Lens services once per navigation shell and observe their
  live updates in the Lens screen.

### Accessibility

- Give the Image Generation options control a 44-point tap target.
- Keep PIN-form regression-test scrolling above the numeric keyboard.

### Release preparation

- Bump app and share-extension versions together to 3.3.1 (120).
- Update citation and source-inventory version metadata together.
- Prepare six premium iPhone and six iPad screenshots for each existing
  App Store language: Arabic, English (U.S.), Greek, Portuguese (Portugal),
  Romanian, and Russian. iPad previews show the app's compatibility mode.
- Localize What's New and promotional text for all six listings.

## [3.3] - Unreleased App Store candidate

### Fixed

- Preserve the existing App Store identity, shared storage, CloudKit container,
  and credential namespaces when upgrading from the existing App Store 3.2.4 release.
- Save Share extension content in an App Group inbox and import it after setup.
- Keep legal actions reachable with large text and expose document read states
  to accessibility; add Turkish safety and download-screen translations.
- Resolve MLX dependencies through the pinned one-bit fork in both workspaces.
- Await Spotlight removal during data reset and report failures.
- Shorten startup animation and respect Reduced Motion and VoiceOver.
- Remove the custom rating pre-prompt and retain memory/thermal checks for
  smaller-margin model loads.
- Check image prompts and generated images locally before preview or sharing;
  preserve the separate parental PIN and add a keyboard dismissal control.
- Clarify optional web/iCloud handling and local content-check limitations.

### Release preparation

- Prepare replacement build 118 for the existing App Store Connect 3.3 draft;
  the submitted build remains unchanged until the replacement is verified.
- Validate app/extension identities, versions, entitlements, privacy manifests,
  dependency notices, and excluded research artifacts in source and bundles.

## Earlier unreleased sideload fixes

### Fixed

- The "First Light" splash variant is centred again. Its decorative aurora layers
  are wider than the screen on purpose (1.25 × width); because a `ZStack` sizes
  itself to the union of its children, those layers sized the stack inside the
  splash's `GeometryReader`, and a `GeometryReader` places its content at the
  top-leading corner — so the over-wide stack hung off the right edge and pushed
  the lens, the wordmark and the dwell beam ~55 pt right of centre. The layers
  are now pinned to the screen frame (bleed unchanged, layout centred).
- The system launch screen uses the `LaunchBackground` asset color instead of an
  empty `UIColorName`, so launching transitions into the active silver splash
  without a white flash.

- Sideload build 113 registers imported and manually-copied GGUF models in the
  installed-model registry. A standalone text `.gguf` or a complete GGUF VLM
  pair carries no `config.json` (its tokenizer and metadata are embedded), so
  the registry's hard `config.json` requirement silently rejected it: the model
  showed as ready in the Models tab but the conversation picker (which reads the
  registry as its source of truth) reported "download model first". Imported and
  HF-searched models are now registered immediately, and GGUF bundles are
  validated by magic bytes rather than filename suffix.

## [3.2.7] - 2026-09-05

### Changed

- Sideload build 112 updates llama.cpp to v0.4.0 with compatible sampler calls,
  preserving existing generation and memory policies.
- Silver eye icon and matching splash, consistent chat typography, smoother
  voice feedback, and reduced-motion Lens transitions.
- App and share-extension entitlement dictionaries remain unchanged.

### Fixed

- Sideload build 110 restores the OnDevice LLM display name and preserves the
  share extension's application-group entitlement during ad-hoc packaging.
- Imported GGUF assistants now receive their chat template, sampler
  settings, and system/tool prompts. Recurrent Gemma 3n / Gemma 4 E-series
  keep the compact 512/128 workaround; dense Gemma 4 12B/31B do not.
- MLX seed, frequency penalty, and presence penalty settings are applied.
- Local API chat/responses/messages replies report real token usage.
- Truncated replies are labeled in the chat chrome; the compact GGUF
  128-token cap is visible on the token-cap chip.
- Release-styled app builds no longer embed the unit-test bundle.
- Chat prompts no longer invite invented tool results, citations, or live
  data. Gemma templates fold the system prompt into the first user turn
  once instead of duplicating it.
- Standard GGUF assistants no longer inherit the smaller MLX-family output
  cap; Ornith continuation resumes at the correct KV-cache position.
- Speculative model prefetch now runs only after model load while charging and
  thermally nominal, reducing idle disk work and phone heat.

### Added

- In-chat streaming, approval, running-tool, citation, and image-generation
  cards. Web/file tool consent stays in the transcript.
- True Continue: tap Continue or the cut-off chip to resume the same
  assistant turn. Standard GGUFs reuse the live KV when it is still
  resident; otherwise the open assistant turn is re-prefills. No fake
  "please continue" user message.
- Standard imported GGUFs reuse matching prompt-prefix KV across turns
  instead of clearing the cache every send. Compact Gemma 3n / E-series
  still recreate context.

## [3.2.6] - 2026-07-29

### Added

- OpenSSF Scorecard analysis with public results and code-scanning upload.
- Reproducible source-release archives with SHA-256 checksums and
  GitHub/Sigstore provenance attestations.
- Release verification instructions for contributors and downstream users.

## [3.2.5] - 2026-07-29

### Added

- Open-source governance, provenance, validation, security-model, citation,
  SBOM, and coding-agent documentation.
- Reproducible root-level llama.cpp and whisper.cpp framework build tooling.
- Standalone licensing and notices for VoiceAgentOrb.

### Changed

- Repository identity standardized as `ios-local-llm`.
- Dependency lockfiles synchronized.
- Qwen3 license metadata corrected to Apache-2.0.
- Privacy and network disclosures aligned across repository and in-app text.

### Security

- Added high-confidence Clang warnings and static analyzer checks.
- Expanded responsible disclosure and repository validation guidance.

[Unreleased]: https://github.com/Mesutcydev/ios-local-llm/compare/v3.2.6...HEAD
[3.2.6]: https://github.com/Mesutcydev/ios-local-llm/releases/tag/v3.2.6
[3.2.5]: https://github.com/Mesutcydev/ios-local-llm/releases/tag/v3.2.5
