// lfm_convert: the published GGUFs of LFM3-1.7B (QAD Q4_0) and its DFlash2 drafter as the engine's files, on the device.
// Derived from lfm.py of Liquid4All/lfm3-metal 2ac2333bb1 (LFM Open License v1.0, see ../LICENSE): the same tensors, names
// and layouts. Shared with Token AI, whose scripts/tests/lfm3_metal_convert_check.py compares the two byte for byte.
// OnDevice LLM writes the target and the drafter in separate calls and reports progress.
#import <Foundation/Foundation.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <functional>
#include <stdexcept>
#include <string>
#include <vector>

#include "ggml.h"
#include "gguf.h"
#include "lfm_convert.h"

namespace {
using Stop = std::function<bool(double)>;  // asked before every piece with the fraction written; true cancels
constexpr size_t HEADER = 1 << 16, ALIGN = 256, PAGE = 16384;
constexpr int G = 32;  // an int4 group (a Q4_0 block)

[[noreturn]] void bad(const std::string& msg) { throw std::runtime_error(msg); }

// Rows made on demand: the output is written in pieces, so no whole matrix is ever in memory.
struct Floats {
  int64_t N = 0, K = 0;
  std::function<void(int64_t, float*)> row;
};

struct Gguf {
  gguf_context* g = nullptr;
  ggml_context* meta = nullptr;
  const uint8_t* base = nullptr;
  size_t size = 0;

  explicit Gguf(const char* path) {
    g = gguf_init_from_file(path, {/*no_alloc=*/true, /*ctx=*/&meta});
    const int fd = g ? open(path, O_RDONLY) : -1;
    struct stat st;
    if (fd >= 0 && fstat(fd, &st) == 0) {
      void* p = mmap(nullptr, size = size_t(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0);
      if (p != MAP_FAILED) base = (const uint8_t*)p;
    }
    if (fd >= 0) close(fd);
    if (!base) {
      release();
      bad("cannot read a GGUF file");
    }
  }
  Gguf(const Gguf&) = delete;
  ~Gguf() { release(); }
  void release() {
    if (base) munmap((void*)base, size);
    if (meta) ggml_free(meta);
    if (g) gguf_free(g);
    base = nullptr, meta = nullptr, g = nullptr;
  }

  int64_t key(const std::string& k, gguf_type t) const {
    const int64_t i = gguf_find_key(g, k.c_str());
    if (i < 0 || gguf_get_kv_type(g, i) != t) bad("GGUF key missing: " + k);
    return i;
  }
  int u32(const std::string& k) const { return int(gguf_get_val_u32(g, key(k, GGUF_TYPE_UINT32))); }
  float f32(const std::string& k) const { return gguf_get_val_f32(g, key(k, GGUF_TYPE_FLOAT32)); }
  std::string str(const std::string& k) const { return gguf_get_val_str(g, key(k, GGUF_TYPE_STRING)); }

  // A tensor and its data, checked to lie in the file
  std::pair<const ggml_tensor*, const uint8_t*> tensor(const std::string& name) const {
    const int64_t i = gguf_find_tensor(g, name.c_str());
    const ggml_tensor* t = i < 0 ? nullptr : ggml_get_tensor(meta, name.c_str());
    if (!t) bad("GGUF tensor missing: " + name);
    const size_t off = gguf_get_data_offset(g) + gguf_get_tensor_offset(g, i);
    if (off > size || ggml_nbytes(t) > size - off) bad("GGUF file cut short at " + name);
    return {t, base + off};
  }
  Floats floats(const std::string& name) const {
    const auto [t, p] = tensor(name);
    const int64_t K = t->ne[0];
    const size_t stride = ggml_row_size(t->type, K);
    const auto to_float = ggml_get_type_traits(t->type)->to_float;
    if (t->type != GGML_TYPE_F32 && !to_float) bad("GGUF tensor of an unknown type: " + name);
    const uint8_t* data = p;
    return {ggml_nrows(t), K, [=](int64_t i, float* out) {
      if (to_float) to_float(data + i * stride, out, K);
      else memcpy(out, data + i * stride, K * 4);
    }};
  }
};

// ---------------------------------------------------------------- the output: named blobs of equal rows
struct Blob {
  std::string name;
  int64_t rows;
  size_t bytes;  // per row
  std::function<void(int64_t, uint8_t*)> row;
};
using Blobs = std::vector<Blob>;

void half_row(const float* w, int64_t K, uint8_t* out) {
  for (int64_t k = 0; k < K; ++k) {
    const __fp16 h = w[k];
    if (!std::isfinite(float(h))) throw std::runtime_error("a weight does not fit fp16");
    memcpy(out + 2 * k, &h, 2);
  }
}

void add_half(Blobs& out, const std::string& name, const Floats& f) {
  out.push_back({name, f.N, size_t(f.K) * 2, [f](int64_t i, uint8_t* o) {
    std::vector<float> w(f.K);
    f.row(i, w.data());
    half_row(w.data(), f.K, o);
  }});
}

// lfm.py quantize_sym: w ~ d (q - 8), d = (the group's value of largest magnitude) / -8. codes: eight per uint32, low
// nibble first, which on this little-endian machine is two per byte.
void quantize_row(const float* w, int64_t K, uint8_t* codes, __fp16* d) {
  for (int64_t g = 0; g < K / G; ++g) {
    const float* v = w + g * G;
    int big = 0;
    for (int j = 1; j < G; ++j)
      if (std::fabs(v[j]) > std::fabs(v[big])) big = j;
    const __fp16 h = v[big] / -8;
    const float df = h;
    for (int j = 0; j < G; j += 2) {
      auto q = [&](int k) { return uint8_t(std::clamp((df != 0 ? std::nearbyintf(v[k] / df) : 0.0f) + 8, 0.0f, 15.0f)); };
      if (codes) codes[g * G / 2 + j / 2] = uint8_t(q(j) | q(j + 1) << 4);
    }
    d[g] = h;
  }
}

void add_quantized(Blobs& out, const std::string& name, const Floats& f) {
  if (f.K % G) bad("not in groups of 32: " + name);
  out.push_back({name, f.N, size_t(f.K) / 2, [f](int64_t i, uint8_t* o) {
    std::vector<float> w(f.K);
    std::vector<__fp16> d(f.K / G);
    f.row(i, w.data());
    quantize_row(w.data(), f.K, o, d.data());
  }});
  out.push_back({name + ".scales", f.N, size_t(f.K / G) * 2, [f](int64_t i, uint8_t* o) {
    std::vector<float> w(f.K);
    std::vector<__fp16> d(f.K / G);
    f.row(i, w.data());
    quantize_row(w.data(), f.K, nullptr, d.data());
    memcpy(o, d.data(), d.size() * 2);
  }});
}

// Rows of Q4_0 matrices as they are: `parts` one after the other, or taking turns
void add_q4(Blobs& out, const std::string& name, const Gguf& f, const std::vector<std::string>& parts, bool turns = false) {
  struct Part { const uint8_t* p; int64_t N; };
  std::vector<Part> ps;
  int64_t N = 0, K = 0;
  for (auto& n : parts) {
    const auto [t, p] = f.tensor(n);
    if (t->type != GGML_TYPE_Q4_0 || (K && t->ne[0] != K)) bad("not the QAD Q4_0 file: " + n);
    K = t->ne[0], N += ggml_nrows(t);
    ps.push_back({p, ggml_nrows(t)});
  }
  if (turns && std::any_of(ps.begin(), ps.end(), [&](const Part& p) { return p.N != ps[0].N; })) bad("unequal parts: " + name);
  auto blocks = [=](int64_t i) {
    const size_t stride = size_t(K) / G * 18;  // a block: fp16 d, then 16 bytes: q[j] low nibble, q[j + 16] high
    if (turns) return ps[i % ps.size()].p + i / int64_t(ps.size()) * stride;
    size_t k = 0;
    while (i >= ps[k].N) i -= ps[k++].N;
    return ps[k].p + i * stride;
  };
  out.push_back({name, N, size_t(K) / 2, [=](int64_t i, uint8_t* o) {
    const uint8_t* b = blocks(i);
    for (int64_t g = 0; g < K / G; ++g, b += 18, o += 16)
      for (int j = 0; j < 8; ++j) {
        const uint8_t a = b[2 + 2 * j], c = b[3 + 2 * j];
        o[j] = uint8_t((a & 15) | (c & 15) << 4), o[j + 8] = uint8_t(a >> 4 | (c >> 4) << 4);
      }
  }});
  out.push_back({name + ".scales", N, size_t(K / G) * 2, [=](int64_t i, uint8_t* o) {
    const uint8_t* b = blocks(i);
    for (int64_t g = 0; g < K / G; ++g) memcpy(o + 2 * g, b + 18 * g, 2);
  }});
}

Floats cat(std::vector<Floats> parts) {
  int64_t N = 0;
  for (auto& p : parts) {
    if (p.K != parts[0].K) bad("unequal rows");
    N += p.N;
  }
  const int64_t K = parts[0].K;
  return {N, K, [parts](int64_t i, float* o) {
    size_t k = 0;
    while (i >= parts[k].N) i -= parts[k++].N;
    parts[k].row(i, o);
  }};
}
Floats pick(const Floats& f, std::vector<int64_t> rows) {
  for (int64_t r : rows)
    if (r < 0 || r >= f.N) bad("a row outside its matrix");
  const int64_t N = int64_t(rows.size());
  return {N, f.K, [f, rows](int64_t i, float* o) { f.row(rows[i], o); }};
}

// A text header, then the blobs at 256-byte aligned offsets, padded to a page so that the engine can map the file.
void write_file(const std::string& path, std::vector<std::string> lines, const Blobs& blobs, const Stop& stop) {
  size_t off = HEADER;
  std::vector<size_t> at;
  for (auto& b : blobs) {
    const size_t n = size_t(b.rows) * b.bytes;
    lines.push_back("tensor " + b.name + " " + std::to_string(off) + " " + std::to_string(n));
    at.push_back(off);
    off += (n + ALIGN - 1) / ALIGN * ALIGN;
  }
  std::string head;
  for (auto& l : lines) head += l + "\n";
  head += "end\n";
  if (head.size() >= HEADER) bad("the header is too long");
  const int fd = open(path.c_str(), O_CREAT | O_TRUNC | O_WRONLY, 0644);
  if (fd < 0) bad("cannot create the engine's file");
  struct Closer { int fd; ~Closer() { close(fd); } } closer{fd};
  auto put = [&](const uint8_t* p, size_t n, size_t o) {
    while (n) {
      const ssize_t w = pwrite(fd, p, n, off_t(o));
      if (w <= 0) bad(std::string("cannot write the engine's file: ") + strerror(errno));
      p += w, n -= size_t(w), o += size_t(w);
    }
  };
  if (ftruncate(fd, off_t((off + PAGE - 1) / PAGE * PAGE))) bad("cannot size the engine's file");  // the gaps read as zeros
  put((const uint8_t*)head.data(), head.size(), 0);
  std::vector<uint8_t> buf;
  for (size_t b = 0; b < blobs.size(); ++b) {
    const Blob& blob = blobs[b];
    const int64_t piece = std::max<int64_t>(1, int64_t((8u << 20) / blob.bytes));
    for (int64_t r0 = 0; r0 < blob.rows; r0 += piece) {
      if (stop(double(at[b] + size_t(r0) * blob.bytes) / double(off))) bad("cancelled");
      const int64_t n = std::min(piece, blob.rows - r0), tasks = std::min<int64_t>(n, 64);
      buf.resize(size_t(n) * blob.bytes);
      std::atomic<bool> failed{false};  // an exception must not leave a dispatch block
      std::atomic<bool>* const fp = &failed;
      uint8_t* const o = buf.data();
      const Blob* const bp = &blob;
      dispatch_apply(size_t(tasks), DISPATCH_APPLY_AUTO, ^(size_t t) {
        try {
          for (int64_t i = n * int64_t(t) / tasks; i < n * int64_t(t + 1) / tasks; ++i) bp->row(r0 + i, o + size_t(i) * bp->bytes);
        } catch (...) { *fp = true; }
      });
      if (failed) bad("cannot convert " + blob.name);
      put(o, buf.size(), at[b] + size_t(r0) * blob.bytes);
    }
  }
  if (fsync(fd)) bad(std::string("cannot write the engine's file: ") + strerror(errno));
}

std::string line(const char* key, long long v) { return std::string(key) + " " + std::to_string(v); }
std::string line(const char* key, double v) {
  char s[64];
  snprintf(s, sizeof s, "%s %.6g", key, v);
  return s;
}

// ---------------------------------------------------------------- the target: lfm.py load_gguf_tensors, target_lines, screen_head
void convert_model(const Gguf& f, const std::string& dst, const Stop& stop) {
  if (f.str("general.architecture") != "lfm3") bad("not an LFM3 GGUF");
  const Floats embed = f.floats("token_embd.weight");
  const int L = f.u32("lfm3.block_count"), I = f.u32("lfm3.feed_forward_length");
  std::string types;  // LFM3-1.7B: attention every other layer from the third on, full and sliding in turns
  for (int l = 0; l < L; ++l) {
    const bool conv = gguf_find_tensor(f.g, ("blk." + std::to_string(l) + ".shortconv.conv.weight").c_str()) >= 0;
    types += conv ? 'c' : l % 4 == 2 ? 'f' : 's';
  }
  // The GGUF spells part of the configuration differently from config.json, so the one supported model's is fixed here.
#ifdef LFM_CONVERT_TEST  // the check's files have few tokens and a narrow feed-forward
  const int64_t V = embed.N;
#else
  const int64_t V = 128000;
  if (I != 7680) bad("not LFM3-1.7B");
#endif
  if (types != "ccfcscfcscfcscfcscfcscfc" || embed.K != 2048 || embed.N != V) bad("not LFM3-1.7B");
  Blobs out;
  add_half(out, "embed", embed);
  add_half(out, "final_norm", f.floats("output_norm.weight"));
  for (int l = 0; l < L; ++l) {
    const std::string b = "blk." + std::to_string(l) + ".", q = "L" + std::to_string(l) + ".";
    for (auto [ours, theirs] : {std::pair{"op_norm", "attn_norm"}, {"post_op_norm", "post_attention_norm"}, {"ffn_norm", "ffn_norm"},
                                {"post_ffn_norm", "post_ffw_norm"}})
      add_half(out, q + ours, f.floats(b + theirs + ".weight"));
    if (types[l] == 'c') {
      for (const char* n : {"in_proj", "out_proj"}) add_q4(out, q + n, f, {b + "shortconv." + n + ".weight"});
      add_half(out, q + "conv_w", f.floats(b + "shortconv.conv.weight"));
    } else {
      add_q4(out, q + "qkvg", f, {b + "attn_q.weight", b + "attn_k.weight", b + "attn_v.weight", b + "attn_gate.weight"});
      add_half(out, q + "q_norm", f.floats(b + "attn_q_norm.weight"));
      add_half(out, q + "k_norm", f.floats(b + "attn_k_norm.weight"));
      add_q4(out, q + "o_proj", f, {b + "attn_output.weight"});
    }
    add_q4(out, q + "w13", f, {b + "ffn_gate.weight", b + "ffn_up.weight"}, /*turns=*/true);
    add_q4(out, q + "w2", f, {b + "ffn_down.weight"});
  }
  // The int4 copy of the output head, from the fp16 weights the engine rescores with, and each row's error bound
  const Floats head{embed.N, embed.K, [embed](int64_t i, float* o) {
    embed.row(i, o);
    for (int64_t k = 0; k < embed.K; ++k) o[k] = float(__fp16(o[k]));
  }};
  add_quantized(out, "head", head);
  out.push_back({"head.err", head.N, 2, [head](int64_t i, uint8_t* o) {
    const int64_t K = head.K;
    std::vector<float> w(K);
    std::vector<uint8_t> c(K / 2);
    std::vector<__fp16> d(K / G);
    head.row(i, w.data());
    quantize_row(w.data(), K, c.data(), d.data());
    double e2 = 0, n2 = 0;
    for (int64_t k = 0; k < K; ++k) {
      const float s = d[k / G], w4 = float(c[k / 2] >> (k % 2 * 4) & 15) * s + -8 * s, e = w[k] - w4;
      e2 += double(e) * e, n2 += double(w4) * w4;
    }
    const float err = float((std::sqrt(e2) + 1e-3 * std::sqrt(n2)) * (1 + 1.0 / 512));  // covers the fp16 rounding of err
    half_row(&err, 1, o);
  }});
  write_file(dst, {"LFM1", "hidden 2048", line("layers", (long long)L), "heads 16", "kv_heads 4", "head_dim 128", line("intermediate", (long long)I),
                   line("vocab", (long long)V), "conv_width 7", "window 256", "eps 1e-05", "theta_full 1000000.0", "theta_sliding 10000",
                   "rot_full 32", "rot_sliding 64", "layer_types " + types, "format int4", "group 32", "source LFM3-1.7B-QAD-Q4_0.gguf"},
             out, stop);
}

// ---------------------------------------------------------------- the drafter: lfm.py read_dflash2_gguf, load_dflash2_tensors
void convert_draft(const Gguf& f, const Gguf& target, const char* vocab_path, const std::string& dst, const Stop& stop) {
  if (f.str("general.architecture") != "dflash" || gguf_find_key(f.g, "dflash.selector_rank") < 0) bad("not a DFlash2 drafter GGUF");
  if (f.u32("tokenizer.ggml.mask_token_id") != 124893) bad("not LFM3's drafter: another mask token");
  const int D = f.u32("dflash.attention.key_length"), H = f.u32("dflash.embedding_length"), L = f.u32("dflash.block_count");
  const int CG = f.u32("dflash.conv_group_size"), heads = f.u32("dflash.attention.head_count"), kv = f.u32("dflash.attention.head_count_kv");
  if (D != 128 || H != 2048 || CG != 16 || f.u32("dflash.conv_kernel_size") != 2 || L < 1 || L > 32) bad("not LFM3-1.7B's drafter");

  NSData* ids = [NSData dataWithContentsOfFile:@(vocab_path)];
  const int32_t* id = (const int32_t*)ids.bytes;
  const std::vector<int64_t> vocab(id, id + ids.length / 4);
  if (vocab.empty() || vocab.size() % 32) bad("no draft vocabulary");

  const int64_t key = gguf_find_key(f.g, "dflash.target_layers");  // (the file counts the layer after the tap)
  if (key < 0 || gguf_get_kv_type(f.g, key) != GGUF_TYPE_ARRAY) bad("GGUF key missing: dflash.target_layers");
  const gguf_type at = gguf_get_arr_type(f.g, key);
  if (at != GGUF_TYPE_UINT32 && at != GGUF_TYPE_INT32) bad("dflash.target_layers: not integers");
  std::string taps;
  for (size_t i = 0; i < gguf_get_arr_n(f.g, key); ++i)
    taps += (i ? "," : "") + std::to_string(((const int32_t*)gguf_get_arr_data(f.g, key))[i] - 1);

  // The file has NeoX RoPE rows (per head: the even dims, then the odd); the engine wants them in pairs
  auto pair = [D](int64_t i) { return i / D * D + (i % 2) * (D / 2) + i % D / 2; };
  auto paired = [&](const Floats& m) {
    if (m.N % D) bad("not in heads of 128 rows");
    return Floats{m.N, m.K, [m, pair](int64_t i, float* o) { m.row(pair(i), o); }};
  };
  auto paired_norm = [&](const Floats& v) {
    if (v.N != 1 || v.K != D) bad("not a norm of 128");
    return Floats{1, v.K, [v, pair](int64_t, float* o) {
      std::vector<float> t(v.K);
      v.row(0, t.data());
      for (int64_t k = 0; k < v.K; ++k) o[k] = t[pair(k)];
    }};
  };

  Blobs out;
  add_quantized(out, "fc", f.floats("fc.weight"));
  add_half(out, "hidden_norm", f.floats("enc.output_norm.weight"));
  add_half(out, "final_norm", f.floats("output_norm.weight"));
  add_quantized(out, "sel_h", f.floats("selector_hidden.weight"));
  add_half(out, "sel_pred", f.floats("selector_predecessor.weight"));
  const Floats succ = f.floats("selector_successor.weight");
  add_half(out, "sel_succ", pick(succ, vocab));
  // conv projection rows by 32-row tile of groups 8 t .. 8 t + 7: [side 0 tap 0, side 0 tap 1, side 1 tap 0, side 1 tap 1] x 8
  const int NG = H / CG;
  std::vector<int64_t> tiles;
  for (int t = 0; t < NG / 8; ++t)
    for (int side = 0; side < 2; ++side)
      for (int tap = 0; tap < 2; ++tap)
        for (int g = 0; g < 8; ++g) tiles.push_back(side * 2 * NG + tap * NG + 8 * t + g);
  std::vector<Floats> ctx;
  for (int l = 0; l < L; ++l) {
    const std::string b = "blk." + std::to_string(l) + ".", q = "L" + std::to_string(l) + ".";
    auto w = [&](const char* n) { return f.floats(b + n + ".weight"); };
    add_half(out, q + "in_norm", w("attn_norm"));
    add_half(out, q + "post_norm", w("ffn_norm"));
    const Floats k = paired(w("attn_k")), v = w("attn_v");
    add_quantized(out, q + "qkv", cat({paired(w("attn_q")), k, v}));
    add_half(out, q + "q_norm", paired_norm(w("attn_q_norm")));
    add_half(out, q + "k_norm", paired_norm(w("attn_k_norm")));
    add_quantized(out, q + "o_proj", w("attn_output"));
    const Floats gate = w("ffn_gate"), up = w("ffn_up");
    if (gate.N != up.N || gate.K != up.K) bad("unequal gate and up");
    add_quantized(out, q + "w13", {2 * gate.N, gate.K, [gate, up](int64_t i, float* o) { (i % 2 ? up : gate).row(i / 2, o); }});
    add_quantized(out, q + "w2", w("ffn_down"));
    for (auto [c, n] : {std::pair{"aconv", "attn_conv"}, {"mconv", "ffn_conv"}}) {
      add_quantized(out, q + c, pick(f.floats(b + n + "_proj.weight"), tiles));
      add_half(out, q + c + "_base", f.floats(b + n + "_base"));
    }
    ctx.push_back(k), ctx.push_back(v);
  }
  add_quantized(out, "ctx_kv", cat(ctx));
  add_quantized(out, "lm_head", pick(target.floats("token_embd.weight"), vocab));  // drafts only from these tokens
  const std::vector<int32_t> dv(vocab.begin(), vocab.end());
  out.push_back({"dvocab", int64_t(dv.size()), 4, [dv](int64_t i, uint8_t* o) { memcpy(o, &dv[i], 4); }});

  write_file(dst, {"LFM1", "kind draft", line("hidden", (long long)H), line("layers", (long long)L), line("heads", (long long)heads),
                   line("kv_heads", (long long)kv), "head_dim 128", line("intermediate", (long long)f.u32("dflash.feed_forward_length")),
                   line("vocab", (long long)succ.N), "window 0", line("eps", double(f.f32("dflash.attention.layer_norm_rms_epsilon"))),
                   line("theta", double(f.f32("dflash.rope.freq_base"))), "layer_types " + std::string(size_t(L), 'f'),
                   line("block", (long long)f.u32("dflash.block_size")), "mask 124893", "taps " + taps, "arch dflash2", "conv_taps 2",
                   "conv_group 16", "conv_layout tile8", line("sel_rank", (long long)f.u32("dflash.selector_rank")),
                   line("sel_top_k", (long long)f.u32("dflash.selector_top_k")), line("draft_vocab", (long long)vocab.size()), "format int4",
                   "group 32"},
             out, stop);
}

template <typename Convert>
int run(int (*step)(void*, double), void* user, char* err, size_t err_len, Convert&& convert) {
  @autoreleasepool {
    try {
      convert([=](double done) { return step && step(user, done); });
      return 0;
    } catch (const std::exception& x) {
      if (err && err_len) snprintf(err, err_len, "%s", x.what());
      return -1;
    }
  }
}
}  // namespace

int lfm_convert_target(const char* model_gguf, const char* out, int (*step)(void*, double), void* user, char* err, size_t err_len) {
  return run(step, user, err, err_len, [&](const Stop& stop) { convert_model(Gguf(model_gguf), out, stop); });
}

int lfm_convert_draft(const char* draft_gguf, const char* model_gguf, const char* draft_vocab, const char* out,
                      int (*step)(void*, double), void* user, char* err, size_t err_len) {
  return run(step, user, err, err_len, [&](const Stop& stop) {
    convert_draft(Gguf(draft_gguf), Gguf(model_gguf), draft_vocab, out, stop);
  });
}
