// lfm_convert.h: the published GGUF files as the engine's files (see lfm_convert.mm). LFM Open License v1.0, see ../LICENSE.
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Both write OUT and return 0, or return -1 with the reason in err; what is left of OUT is the caller's to delete.
// step (may be NULL) gets the fraction written so far; nonzero cancels. DRAFT_VOCAB: the sorted int32 token ids the
// drafter may propose (lfm3-draft-vocab.i32, made by lfm.py's draft_vocab).
int lfm_convert_target(const char* model_gguf, const char* out, int (*step)(void* user, double done), void* user, char* err,
                       size_t err_len);
int lfm_convert_draft(const char* draft_gguf, const char* model_gguf, const char* draft_vocab, const char* out,
                      int (*step)(void* user, double done), void* user, char* err, size_t err_len);

#ifdef __cplusplus
}
#endif
