// lfm.h: the engine as a library, for the iOS app (lfm.mm built with LFM_LIB). One call at a time per engine.
//
// MODIFIED for OnDevice LLM (2026-12-27); changes are marked "OnDevice LLM" and listed in ../README.md:
// lfm_generate takes a stop callback, reads the prompt in chunks and reuses the last prompt's rows.
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct lfm_engine lfm_engine;

typedef struct {
  int prompt_tokens;
  int reused;  // OnDevice LLM: of them, the leading ones kept from the last prompt
  int tokens;  // generated, the prefill's included
  double prefill_ms, decode_ms;
  int cycles, accepted;  // speculative decoding: verify cycles and the tokens they accepted
  double gpu_ms;         // speculative decoding: the cycles' GPU time
  double vision_ms;      // pictures: the vision tower's GPU time
} lfm_stats;

// A picture as lfm.py's picture() writes it: uint8 RGB [h][w][3], and the processor's grid hb x wb (multiples of 32).
// It takes the prompt's next (hb / 32) (wb / 32) <|image|> rows.
typedef struct {
  const unsigned char* rgb;
  int w, h, hb, wb;
} lfm_picture;

// MODEL and DRAFT (NULL: plain decoding) are lfm.py's files. A prompt of up to max_prompt tokens plus its
// generated tokens must fit ctx - 64. With a drafter the engine is sized for trees of up to nodes (1 .. 31) nodes.
// NULL on failure, with the reason in err.
lfm_engine* lfm_open(const char* model, const char* draft, int ctx, int max_prompt, int nodes, char* err, size_t err_len);

// The vision tower for an LFM3-VL model: VISION is lfm.py's file, METAL_DIR the folder with vision.metal. 0, or -1
// with the reason in err.
int lfm_open_vision(lfm_engine* e, const char* vision, const char* metal_dir, char* err, size_t err_len);

// Up to n tokens or eos; on_token gets each one as it is decoded. temp 0 and repeat_penalty 1 decode greedily.
// nodes: at most lfm_open's, and at most 15 when sampling. top_k: 1 .. 64. pictures (n_pictures, in prompt order)
// need lfm_open_vision. 0, or -1 with the reason in err.
// OnDevice LLM: should_stop (may be NULL) is asked before every prefill chunk and decode step; nonzero ends the run
// early, which still returns 0 with the tokens so far in stats.
int lfm_generate(lfm_engine* e, const int* prompt, int n_prompt, const lfm_picture* pictures, int n_pictures, int n,
                 int eos, int nodes, float temp, int top_k, unsigned seed, float repeat_penalty, int warmup,
                 void (*on_token)(int token, void* user), int (*should_stop)(void* user), void* user, lfm_stats* stats,
                 char* err, size_t err_len);

void lfm_close(lfm_engine* e);

#ifdef __cplusplus
}
#endif
