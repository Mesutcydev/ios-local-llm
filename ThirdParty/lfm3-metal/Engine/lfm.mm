// lfm: batch-size-1 inference for LiquidAI LFM3 and LFM3-VL on Apple silicon (Metal 4), with DFlash2 speculative
// decoding. Pictures go through the vision tower (vision.h), the conversation through the language model.
//
//   lfm MODEL.bin --tokens 1,2,3 [-n 128] [--eos ID] [--ctx 4096] [--warmup]   (greedy decoding)
//   lfm MODEL.bin ... --draft DRAFT.bin --tree [--nodes N]                     (speculative: a draft tree of N nodes, 15)
//   lfm MODEL.bin ... --temp T [--top-k K --seed S --repeat-penalty R]         (sampling)
//   lfm MODEL.bin --vision VISION.bin --image FILE,W,H,HB,WB --tokens ...      (a picture: raw uint8 RGB, W x H; the
//     processor's grid HB x WB; it takes the prompt's next (HB / 32) (WB / 32) <|image|> rows)
//
// MODEL.bin, DRAFT.bin and VISION.bin come from lfm.py (the GGUF files' weights: a symmetric int4 target with
// groups of 32 and an fp16 embedding, plus an int4 copy of the output head with error bounds). Token ids go to
// stdout one per line, timings to stderr.
//
// Speculative decoding: a cycle commits the last verify's accepted inputs (conv states), runs the
// drafter (context: the last verify's taps; block: [anchor, mask x (B - 1)]), verifies the anchor and
// the tree's nodes in one forward and accepts on the GPU (spec_accept). Every
// kernel of a cycle takes its positions from the cycle state st, so cycles run queued two ahead and the
// CPU only streams finished tokens.
//
// MODIFIED for OnDevice LLM (2026-12-27); changes are marked "OnDevice LLM" and listed in ../README.md: the iOS kernels
// come from lfm3.metallib, prompts are read in chunks, the last prompt's rows are reused, and a run can be stopped.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <memory>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "lfm.h"
#include "vision.h"

[[noreturn]] static void die(const std::string& msg) { throw std::runtime_error(msg); }  // main prints it; lfm.h returns it

static double now() {
  static mach_timebase_info_data_t tb = [] { mach_timebase_info_data_t t; mach_timebase_info(&t); return t; }();
  return double(mach_absolute_time()) * tb.numer / tb.denom * 1e-9;
}

struct Dims {  // lfm.metal
  uint32_t H, N, K, M, pos0, Lmax, Hq, Hkv, D, window, rot;
  float theta, eps;
  uint32_t nsplit, verify, dyn, tree, tapN, tapK, draft;
  uint32_t pfN, pfT;
  uint32_t xn;
};
constexpr int VMAX = 32;  // lfm.metal: largest verify, tree-row stride
enum { ST_ANCHOR = 0, ST_PREV = 1, ST_KEPT = 2, ST_MOVED = 4, ST_DONE = 6, ST_STOP = 7, ST_CYCLES = 8, ST_ACCEPTED = 9,
       ST_OFFCHAIN = 10, ST_LIMIT = 11, ST_EOS = 12, ST_PATH = 16, ST_HIST = 40,
       ST_TEMP = 56, ST_TOPK = 57, ST_SEED = 58, ST_PEN = 61, ST_PEN_N = 62 };  // sampling (lfm.metal)
enum { TR_DEPTH = VMAX, TR_ANC = 2 * VMAX };

// ------------------------------------------------------------------ model file
// A text header (key value lines, "tensor NAME OFFSET BYTES" lines, "end"), then
// tensors at 256-byte aligned offsets; the file is padded to 16 KiB, so it is
// mapped and wrapped in a Metal buffer without a copy.
struct Model {
  std::map<std::string, std::string> cfg;
  std::map<std::string, size_t> off, bytes;
  id<MTLBuffer> buf;
  id<MTLBuffer> wq;                 // the int4 codes, repacked (repack_q4)
  std::map<std::string, size_t> qoff;
  id<MTLBuffer> wt;                 // tile-major codes + interleaved scales for tensor-unit GEMMs (repack_tile)
  std::map<std::string, size_t> toff;
  int H, L, Hq, Hkv, D, I, V, window, group;
  float eps;
  std::string types;  // per layer: c = conv, f = full attention, s = sliding attention

  int i(const char* k) const { return std::stoi(cfg.at(k)); }
  bool q4(const std::string& name) const { return off.count(name + ".scales"); }
  size_t at(const std::string& name) const {
    auto it = off.find(name);
    if (it == off.end()) die("tensor missing: " + name);
    return it->second;
  }
};

static Model load(id<MTLDevice> dev, const char* path) {
  const int fd = open(path, O_RDONLY);
  if (fd < 0) die(std::string("cannot open ") + path);
  const size_t size = lseek(fd, 0, SEEK_END);
  void* p = mmap(nullptr, size, PROT_READ, MAP_SHARED, fd, 0);
  close(fd);
  if (p == MAP_FAILED) die("mmap failed");
  Model m;
  m.buf = [dev newBufferWithBytesNoCopy:p length:size options:MTLResourceStorageModeShared
                            deallocator:^(void* ptr, NSUInteger len) { munmap(ptr, len); }];  // from here a throw unmaps
  if (!m.buf) {
    munmap(p, size);
    die("cannot wrap the model file in a Metal buffer");
  }
  std::istringstream hdr(std::string((const char*)p, strnlen((const char*)p, 1 << 20)));
  std::string line;
  std::getline(hdr, line);
  if (line != "LFM1") die("not an lfm model file");
  while (std::getline(hdr, line) && line != "end") {
    std::istringstream ls(line);
    std::string k;
    ls >> k;
    if (k == "tensor") {
      std::string name;
      size_t o, n;
      ls >> name >> o >> n;
      m.off[name] = o, m.bytes[name] = n;
    } else {
      std::string v;
      ls >> v;
      m.cfg[k] = v;
    }
  }
  m.H = m.i("hidden"), m.L = m.i("layers"), m.Hq = m.i("heads"), m.Hkv = m.i("kv_heads"), m.D = m.i("head_dim");
  m.I = m.i("intermediate"), m.V = m.i("vocab"), m.window = m.i("window"), m.eps = std::stof(m.cfg["eps"]);
  m.types = m.cfg["layer_types"];
  m.group = m.cfg.count("group") ? m.i("group") : 0;
  return m;
}

static id<MTLLibrary> kernels(id<MTLDevice> dev) {
#if TARGET_OS_IPHONE
  // OnDevice LLM: the app targets iOS 18 and these kernels need iOS 27, so they are a library of their own.
  NSURL* url = [NSBundle.mainBundle URLForResource:@"lfm3" withExtension:@"metallib"];
  NSError* err = nil;
  id<MTLLibrary> lib = url ? [dev newLibraryWithURL:url error:&err] : nil;
  if (!lib) die(std::string("cannot load lfm3.metallib: ") + (err ? err.localizedDescription.UTF8String : "not in the app"));
  return lib;
#else
  char exe[4096];
  uint32_t n = sizeof(exe);
  _NSGetExecutablePath(exe, &n);
  std::string dir(exe);
  dir = dir.substr(0, dir.find_last_of('/'));
  NSError* err = nil;
  NSString* src = [NSString stringWithContentsOfFile:@((dir + "/lfm.metal").c_str()) encoding:NSUTF8StringEncoding error:&err];
  if (!src) die("lfm.metal not found next to the executable");
  MTLCompileOptions* opts = [MTLCompileOptions new];
  opts.languageVersion = MTLLanguageVersion4_0;
  id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
  if (!lib) die(std::string("kernel compilation failed: ") + err.localizedDescription.UTF8String);
  return lib;
#endif
}

// ------------------------------------------------------------------ engine
struct Engine {
  id<MTLDevice> dev;
  id<MTLCommandQueue> q;
  std::map<std::string, id<MTLComputePipelineState>> k;
  Model m;
  int Lmax, QKVG, nconv = 0;
  // OnDevice LLM: prompts go through in chunks of up to `rows` rows. `cached` are the leading tokens of the last prompt
  // whose K / V rows are still in the caches (a run only writes past them). The conv states cannot be rewound, so csave
  // keeps them as they were after each of the first saved[i] rows (ascending; the last one is all of `cached`).
  static constexpr int PREFILL_ROWS = 1024, PREFILL_TAIL = 32, SAVES = 20;
  int rows = 0;
  std::vector<int> cached, saved;
  id<MTLBuffer> csave;
  void save(const std::vector<int>& prompt, int end) {  // (nothing queued) after the rows of prompt[0, end)
    if (int(saved.size()) == SAVES) saved.pop_back();  // the early ones outlive a changed message
    memcpy((char*)csave.contents + saved.size() * cstate.length, cstate.contents, cstate.length);
    saved.push_back(end), cached.assign(prompt.begin(), prompt.begin() + end);
  }
  void forget() { cached.clear(), saved.clear(); }
  static constexpr int HC = 256;       // rows per head chunk (lfm.metal)
  static constexpr int MAX_SPLIT = 32;  // attention key splits
  static constexpr int DEC_SPLIT = 16;  // of them, the most a decode step uses (attn_dec, attn_merge)
  // Kernel shapes (measured)
  int qv_r = 2, qv_s = 4;      // decode matvec: rows per simdgroup, simdgroups per threadgroup
  int qk_r = 2, qk_s = 8;      // decode matvec, N <= 2048: split K (rows per threadgroup, simdgroups)
  int split_keys = 64;         // decode attention: keys per split
  int res_n = 256;             // threads of a decode residual_norm (prefill rows: 256)
  int vres_n = 1024;           // threads of a verify residual_norm row
  int vk_s[2] = {8, 4}, vk_n[2] = {2, 2}, vk_t[2] = {32, 32};  // verify GEMM (M <= 16), [narrow, wide (N >= 6144)]: simdgroups
                                                             // splitting K, groups per call, column tiles per threadgroup
  int head32_s = 4;            // a verify's head of 17 .. 32 rows (32-row tiles, 2 groups per call): simdgroups along K
  int pm_s[4] = {8, 4, 4, 4};  // short-prompt GEMM: simdgroups splitting K for [32-row, wide 32-row, 64-row, wide 64-row] tiles
  int pm_t32 = 32;             // up to this many rows: 32-row tiles
  int pm_max = 128;            // rows up to which short prompts take it
  // Prefetch (verify): the upcoming matmuls' weight ranges in read order; latency-bound kernels (norms,
  // attention, its merge) take a byte budget from the front with extra threadgroups that read it into the
  // system cache; a matmul drops its own range.
  struct Range { std::string w; id<MTLBuffer> b; size_t off, len; };
  struct PlanRange { std::string w; size_t off, len; };
  std::deque<Range> pfq;
  std::vector<PlanRange> decode_pf_plan, verify_pf_plan;
  bool pf_on = false;
#if TARGET_OS_IPHONE
  size_t pf_budget[5] = {};  // iPhone 17 Pro and 18 Pro: DFlash2 is about 4% faster with no prefetch
#else
  size_t pf_budget[5] = {1u << 20, 6u << 20, 2u << 20, 0, 0};  // bytes: norm, attention, merge, rope, conv (measured)
#endif
  static PlanRange make_pf_range(const Model& mm, const std::string& w) {
    return {w, mm.toff.at(w), size_t((kdim_n(mm, w) + 31) / 32) * (kdim(mm, w) / 64) * 1152};
  }
  static PlanRange make_pf_range_q(const Model& mm, const std::string& w) {
    return {w, mm.qoff.at(w), mm.bytes.at(w)};
  }
  void pf_plan(const Model& mm, const std::string& w) {
    const auto r = make_pf_range(mm, w);
    pfq.push_back({r.w, mm.wt, r.off, r.len});
  }
  void pf_drop(const std::string& w) {
    while (!pfq.empty() && pfq.front().w == w) pfq.pop_front();
  }
  // Up to the budget's bytes from the front into d (pfN, pfT: threadgroups for chunks of `chunk` bytes;
  // `per`: round pfT up to a multiple of it); returns the extra threadgroups. pf_bind binds the range at
  // buffer 29 and dedicated sink at buffer 28 after set().
  id<MTLBuffer> pf_b = nil, pf_sink = nil;
  size_t pf_o = 0;
  int pf_take(Dims& d, int which, size_t chunk, int per = 1) {
    d.pfN = d.pfT = 0, pf_b = nil;
    if (!pf_on || pfq.empty() || !pf_budget[which]) return 0;
    Range& r = pfq.front();
    const size_t n = std::min(pf_budget[which], r.len);
    pf_b = r.b, pf_o = r.off;
    d.pfN = uint32_t(n / 16), d.pfT = uint32_t(((n + chunk - 1) / chunk + per - 1) / per * per);
    r.off += n, r.len -= n;
    if (!r.len) pfq.pop_front();
    return int(d.pfT);
  }
  void pf_bind(id<MTLComputeCommandEncoder> e) {
    // Nothing to prefetch (pfN = 0: never read): the sink at both indices, so that no kernel argument is unbound.
    [e setBuffer:pf_b ? pf_b : pf_sink offset:pf_b ? pf_o : 0 atIndex:29];
    [e setBuffer:pf_sink offset:0 atIndex:28];
  }
  int conv_tg = 128;  // verify short conv: threads per threadgroup
  int vsplit = 32;    // verify / draft attention: keys per split
  id<MTLBuffer> xnb;  // ||x|| per row of the last norm (the head's bounds)
  id<MTLBuffer> h, x, bcx, y, o, qkvg, Q, att, ff, logits, dlogits, part, tokens, Op, ML, cstate, lo, hb;
  id<MTLBuffer> emb_rows, emb_feat;  // prompt rows whose embedding is given (a picture's features)
  int n_emb = 0;
  // DFlash2 drafter: a dynamic conv around its sublayers (conv coefficients dkc, the conv'd input dxc), and the
  // selector's top-16 candidates per block row and their lattice (dhp, dcand, dcu, dcm, dlp) for the tree
  id<MTLBuffer> dkc, dxc, dx_ctx, dhp, dcand, dcu, dcm, dlp;
  size_t conv_base = 0;  // a "_conv" matmul: its base kernel's offset in dm.buf
  id<MTLBuffer> kvK, kvV;            // the target's K / V caches, [attention layer][Hkv][Lmax][D] each
  std::vector<size_t> kc;             // per layer: byte offset of its K (and V) cache (attention layers)
  int nattn = 0;
  std::vector<int> ci;                // conv layer index of each layer (-1: attention)
  // speculative decoding
  Model dm;  // the DFlash2 drafter
  bool spec = false;
  int block = 0, mask = 0, DV = 0;
  std::vector<int> taps;
  id<MTLBuffer> tap, dtok, vout, cgated, st, dK, dV, dqn, dkn;
  // Draft tree: the verify rows are the `nodes` likeliest nodes of a best-first tree (df2_select),
  // their parent / depth / ancestors in tr (without a drafter: a chain).
  bool tree = false;
  int nodes = 15;  // (--nodes; 15 measured best on the M5 Max)
  id<MTLBuffer> tr;
  int vrows() const { return nodes + 1; }  // verify rows of a cycle
  bool cyc = false;  // encoding a queued cycle: positions from st
  // Sampling: a temperature or a repetition penalty takes each row's exact top
  // from the int4 screen, then sample_rows (lfm.metal); spec_accept keeps the target's distribution over the tree.
  bool sampling = false;
  // A sampled verify's head: from the int4 screen (few rows to rescore) or the full fp16 logits (many), chosen on
  // the GPU from the cycle before (head_mode, lfm.metal); hmode: the two heads' indirect dispatch grids, and counters.
  enum { HM_NFULL = 15, HM_N = 16, HM_ROWS = 17 };  // (lfm.metal)
  id<MTLBuffer> hmode, cest;
  int hmode_rows = 0;
  void head_mode_reset(int rows) {  // (nothing queued) the screen first, the counters zero
    const uint32_t tiles = (m.V + 31) / 32, f = 0, s = 1;
    const uint32_t g[15] = {s, s * tiles, s, s * rows, s, s, s * uint32_t((m.V + HC - 1) / HC), s * rows, s, f, f * tiles, f, f * rows, f, f};
    memset(hmode.contents, 0, hmode.length);
    memcpy(hmode.contents, g, sizeof g);
    hmode_rows = rows;
  }
  static constexpr int SK = 64;  // the largest top-k (SMP_K in lfm.metal)
  id<MTLBuffer> sdp, sdt, cand, ccnt, lo32;  // each row's distribution (probabilities, tokens); candidates & screen seeds
  int head_pos0 = 0;  // the forward's pos0 (a verify's sampling head: the penalty's history)
  float s_temp = 0, s_pen = 1;
  int s_top_k = 50;
  unsigned s_seed = 0;
  int vr = VMAX;  // rows of verify-only scratch (logits, lo, part, cand)
  void set_sampling(float T, int top_k, unsigned seed, float pen) {
    s_temp = T > 0 ? T : 0, s_top_k = std::clamp(top_k, 1, int(SK)), s_seed = seed, s_pen = pen > 0 ? pen : 1;
    sampling = s_temp > 0 || s_pen != 1;
    if (sampling && !cand) cand = alloc(size_t(vr) * 131072 * 8);
    write_sampling();
  }
  void write_sampling() {  // into the cycle state (again after anything clears it)
    int* sw = (int*)st.contents;
    const float pen = s_pen != 1 ? s_pen : 0;
    memcpy(&sw[ST_TEMP], &s_temp, 4), sw[ST_TOPK] = s_top_k, sw[ST_SEED] = int(s_seed);
    memcpy(&sw[ST_PEN], &pen, 4), sw[ST_PEN_N] = 64;  // the penalty looks at the last 64 tokens
  }
  int c_max = 0;     // the largest anchor position a queued cycle can have (grids that depend on it)

  id<MTLBuffer> alloc(size_t bytes) {
    id<MTLBuffer> b = [dev newBufferWithLength:std::max<size_t>(bytes, 16) options:MTLResourceStorageModeShared];
    if (!b) die("out of memory");
    memset(b.contents, 0, b.length);  // attention reads padding keys: keep them finite
    return b;
  }
  void pipeline(id<MTLLibrary> lib, const std::string& key, const std::string& name) {
    NSError* err = nil;
    id<MTLFunction> fn = [lib newFunctionWithName:@(name.c_str())];
    MTLComputePipelineDescriptor* pd = [MTLComputePipelineDescriptor new];
    pd.computeFunction = fn, pd.label = @(key.c_str());
    k[key] = fn ? [dev newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionNone reflection:nil error:&err] : nil;
    if (!k[key]) die("pipeline " + name);
  }

  Engine(const char* path, int ctx, int mmax, const char* draft = nullptr, int nodes_ = 15) {
    nodes = nodes_;
    vr = draft ? nodes + 1 : 1;
    dev = MTLCreateSystemDefaultDevice();
    q = [dev newCommandQueue];
    if (![dev supportsFamily:MTLGPUFamilyApple10])  // (the M5 family's GPU: the tensor units the matrix kernels use)
      fprintf(stderr, "lfm: written for the M5 family's GPU; %s is older and untested\n", dev.name.UTF8String);
    m = load(dev, path);
    if (m.group != 32 || m.cfg["format"] != "int4" || m.q4("embed") || !m.q4("L0.w13") || m.off.count("L0.w13.biases") || !m.q4("head") ||
        !m.off.count("head.err"))
      die("this engine runs the QAD Q4_0 target (symmetric int4, groups of 32, fp16 embedding, the int4 head screen)");
    if (m.D != 128 || m.Hq != 4 * m.Hkv || m.H != 2048 || m.V < 1 || m.V > 131072) die("unsupported model shape");
    id<MTLLibrary> lib = kernels(dev);
    const std::string qv = "_" + std::to_string(qv_r) + "_" + std::to_string(qv_s), qk = "_" + std::to_string(qk_r) + "_" + std::to_string(qk_s);
    for (const char* epi : {"", "_swiglu", "_f32"})
      pipeline(lib, std::string("qgemv") + epi, std::string("qgemv") + epi + qv);
    for (const char* epi : {"", "_swiglu"}) pipeline(lib, std::string("qgemv_k") + epi, std::string("qgemv_k") + epi + qk);
    // prefill GEMM: 32 x 32 tiles, 2 groups per call; 64 x 32 for N >= 8192
    for (const char* epi : {"", "_swiglu"}) {
      pipeline(lib, std::string("qgemm") + epi, std::string("qgemm_r_32_32_4_2") + epi);
      pipeline(lib, std::string("qgemm_wide") + epi, std::string("qgemm_r_64_32_4_1") + epi);
    }
    const std::string h32 = "qgemm_vk_" + std::to_string(head32_s) + "_2_m32";  // a verify's head, 17 .. 32 rows
    pipeline(lib, "qgemm_vk_m32_wide_f32", h32 + "_f32"), pipeline(lib, "qgemm_vk_m32_wide_head", h32 + "_head");
    for (const char* epi : {"", "_swiglu"}) {  // short prompts (17 .. 128 rows): split-K tiles of 32 / 64 rows
      pipeline(lib, std::string("qgemm_vk_m32") + epi, "qgemm_vk_" + std::to_string(pm_s[0]) + "_2_m32" + epi);
      pipeline(lib, std::string("qgemm_vk_m32_wide") + epi, "qgemm_vk_" + std::to_string(pm_s[1]) + "_2_m32" + epi);
      pipeline(lib, std::string("qgemm_vk_m64") + epi, "qgemm_vk_" + std::to_string(pm_s[2]) + "_2_m64" + epi);
      pipeline(lib, std::string("qgemm_vk_m64_wide") + epi, "qgemm_vk_" + std::to_string(pm_s[3]) + "_2_m64" + epi);
    }
    pipeline(lib, "hgemm_vk_f32", "hgemm_vk_16_32_32_f32");  // a sampled verify's lm_head (the fp16 embedding), float logits
    // Verify GEMM (M <= 16): split K, 8 simdgroups x 2 groups (narrow), 4 x 2 (N >= 6144); the head's with head_lo's work
    pipeline(lib, "qgemm_vk_conv", "qgemm_vk_8_2_32_conv");  // DFlash2's conv projection (+ the input-side conv)
    pipeline(lib, "qgemm_vk_lmsel", "qgemm_vk_4_2_32_lmsel");  // DFlash2 fused lm_head + sel_h
    pipeline(lib, "qgemm_vk_wide_head", "qgemm_vk_" + std::to_string(vk_s[1]) + "_" + std::to_string(vk_n[1]) + "_" + std::to_string(vk_t[1]) + "_head");
    for (const char* epi : {"", "_swiglu", "_f32"})
      for (int wd : {0, 1})
        pipeline(lib, std::string("qgemm_vk") + (wd ? "_wide" : "") + epi,
                 "qgemm_vk_" + std::to_string(vk_s[wd]) + "_" + std::to_string(vk_n[wd]) + "_" + std::to_string(vk_t[wd]) + epi);
    pipeline(lib, "residual_norm", "residual_norm_" + std::to_string(res_n));
    pipeline(lib, "residual_norm_pf", "residual_norm_256");
    pipeline(lib, "residual_norm_v", "residual_norm_" + std::to_string(vres_n));
    for (const char* name : {"repack_q4", "repack_tile", "embed", "embed_rows", "rmsnorm", "rmsnorm_h", "short_conv",
                             "short_conv_verify", "conv_commit", "short_conv_prefill", "conv_state", "qk_rope", "attn_dec", "attn_merge",
                             "attn_prefill", "attn_verify_sg", "attn_verify_sg8", "attn_merge_v", "kv_move", "tap_move",
                             "argmax_final", "head_lo", "head_bound", "head_rescore", "draft_ctx_kv", "draft_rope",
                             "add_conv_norm", "df2_top", "df2_lattice", "df2_tree", "spec_accept", "head_seed_k", "head_rescore_k", "head_full_k", "topk_list"})
      pipeline(lib, name, name);
    Lmax = ctx + 64;  // keys are read in blocks of up to 32 past the last position
    QKVG = m.Hq * m.D + 2 * m.Hkv * m.D + m.Hq;
    const size_t R = (std::max(mmax, VMAX) + 63) / 64 * 64;  // rows of activation buffers (multiple of 64 for TM=64 tiles)
    rows = int(R);
    h = alloc(R * m.H * 4), x = alloc((R + 16) * m.H * 2), bcx = alloc(R * 3 * m.H * 2), y = alloc(R * m.H * 2), o = alloc(R * m.H * 2);
    qkvg = alloc(R * QKVG * 2), Q = alloc(R * m.Hq * m.D * 2), att = alloc(R * m.Hq * m.D * 2), ff = alloc(R * m.I * 2);
    logits = alloc(size_t(vr) * m.V * 4), part = alloc(size_t(vr) * (m.V / HC + 1) * 8), tokens = alloc(size_t(ctx + 16) * 4);
    xnb = alloc(R * 4), lo = alloc(size_t(vr) * (m.V / 32 + 1) * 16), hb = alloc(VMAX * 8);
    for (int l = 0; l < m.L; ++l) {
      const bool attn = m.types[l] != 'c';
      kc.push_back(attn ? size_t(nattn) * m.Hkv * Lmax * m.D * 2 : 0);
      nattn += attn;
      ci.push_back(attn ? -1 : nconv++);
    }
    kvK = alloc(size_t(nattn) * m.Hkv * Lmax * m.D * 2), kvV = alloc(size_t(nattn) * m.Hkv * Lmax * m.D * 2);
    cstate = alloc(size_t(nconv) * 6 * m.H * 2), csave = alloc(cstate.length * SAVES), cgated = draft ? alloc(size_t(nconv) * VMAX * m.H * 2) : nil;
    vout = alloc(VMAX * 4), st = alloc(64 * 4), tr = alloc(3 * VMAX * 4);
    hmode = alloc(32 * 4), cest = alloc(VMAX * 4);
    ccnt = alloc(VMAX * 4), lo32 = alloc(size_t(m.V / 32 + 1) * 16);  // cand allocated lazily in set_sampling
    pf_sink = alloc(4);
    sdp = alloc(VMAX * SK * 4), sdt = alloc(VMAX * SK * 4);
    int* ct = (int*)tr.contents;
    for (int r = 0; r < VMAX && !draft; ++r) ct[r] = r - 1, ct[TR_DEPTH + r] = r, ct[TR_ANC + r] = int((2u << r) - 1);
    repack(m, /*need_wq=*/!draft, /*need_wt=*/bool(draft));
    for (int l = 0; l < m.L; ++l) {
      const std::string P = "L" + std::to_string(l) + ".";
      for (const char* w : m.types[l] == 'c' ? std::initializer_list<const char*>{"in_proj", "out_proj", "w13", "w2"}
                                             : std::initializer_list<const char*>{"qkvg", "o_proj", "w13", "w2"}) {
        if (m.wq) decode_pf_plan.push_back(make_pf_range_q(m, P + w));
        if (m.wt) verify_pf_plan.push_back(make_pf_range(m, P + w));
      }
    }
    if (m.wq) decode_pf_plan.push_back(make_pf_range_q(m, "head"));
    if (draft) {
      dm = load(dev, draft);
      if (dm.cfg["kind"] != "draft" || dm.cfg["arch"] != "dflash2" || dm.H != m.H || dm.V != m.V || dm.D != 128 || dm.group != 32 ||
          dm.off.count("fc.biases") || !dm.off.count("lm_head") || !dm.off.count("dvocab") || dm.i("conv_taps") != 2 || dm.i("conv_group") != 16 ||
          dm.cfg["conv_layout"] != "tile8" || dm.i("sel_top_k") != 16 || dm.i("sel_rank") % 4)
        die("not a symmetric int4 (group 32) DFlash2 drafter (2 conv taps, groups of 16, top-16 selector, a draft vocabulary) for this model");
      spec = true, block = dm.i("block"), mask = dm.i("mask");
      DV = dm.cfg.count("draft_vocab") ? dm.i("draft_vocab") : m.V;
      std::stringstream ss(dm.cfg["taps"]);
      for (std::string t; std::getline(ss, t, ',');) taps.push_back(std::stoi(t));
      if (block < 2 || block > 16 || taps.size() != 5 || dm.Hq != 4 * dm.Hkv) die("unsupported drafter shape");
      if (DV < 16 || DV > 131072) die("a draft vocabulary of 16 .. 131072 rows (df2_top)");
      tap = alloc(R * taps.size() * m.H * 2), dtok = alloc(VMAX * 4);
      dK = alloc(size_t(dm.L) * dm.Hkv * Lmax * dm.D * 2), dV = alloc(size_t(dm.L) * dm.Hkv * Lmax * dm.D * 2);
      dqn = alloc(size_t(dm.L) * dm.D * 2), dkn = alloc(size_t(dm.L) * dm.D * 2);
      for (int l = 0; l < dm.L; ++l) {  // the layers' q / k norms side by side
        memcpy((char*)dqn.contents + l * dm.D * 2, (char*)dm.buf.contents + dm.at("L" + std::to_string(l) + ".q_norm"), dm.D * 2);
        memcpy((char*)dkn.contents + l * dm.D * 2, (char*)dm.buf.contents + dm.at("L" + std::to_string(l) + ".k_norm"), dm.D * 2);
      }
      dlogits = alloc(size_t(block) * DV * 4);  // the drafter block's logits
      dkc = alloc(VMAX * 4 * (m.H / 16) * 2), dxc = alloc(VMAX * m.H * 2), dx_ctx = alloc(VMAX * m.H * 2);
      dhp = alloc(VMAX * dm.i("sel_rank") * 2), dcand = alloc(VMAX * 16 * 4), dcu = alloc(VMAX * 16 * 4), dcm = alloc(VMAX * 4);
      dlp = alloc(VMAX * 16 * 16 * 4);
      repack(dm, /*need_wq=*/false, /*need_wt=*/true);
    }
    Op = alloc(std::max(size_t(MAX_SPLIT) * m.Hq * m.D * 4,
                        draft ? size_t(MAX_SPLIT) * std::max(m.Hkv, dm.Hkv) * 4 * VMAX * m.D * 2 : 0));
    ML = alloc(std::max(size_t(MAX_SPLIT) * m.Hq * 8,
                        draft ? size_t(MAX_SPLIT) * std::max(m.Hkv, dm.Hkv) * 4 * VMAX * 8 : 0));
  }

  // The N (rows) of an int4 matrix
  static int kdim_n(const Model& mm, const std::string& name) { return int(mm.bytes.at(name + ".scales") / 2 / (kdim(mm, name) / 32)); }
  // The K (columns) of an int4 matrix, by name (the model file stores no shapes).
  static int kdim(const Model& mm, const std::string& name) {
    const std::string w = name[0] == 'L' ? name.substr(name.find('.') + 1) : name;
    if (w == "w2") return mm.I;
    if (w == "o_proj") return mm.Hq * mm.D;
    if (w == "fc") return 5 * mm.H;
    if (w == "in_proj" || w == "out_proj" || w == "qkvg" || w == "qkv" || w == "w13" || w == "head" || w == "lm_head" || w == "ctx_kv" ||
        w == "embed" || w == "aconv" || w == "mconv" || w == "sel_h")
      return mm.H;
    die("unknown int4 matrix " + name);
  }

  // Every int4 matrix's codes into mm.wq (repack_q4, when need_wq) and/or tile-major interleaved copy into mm.wt
  // (repack_tile directly from mm.buf, when need_wt).
  void repack(Model& mm, bool need_wq = true, bool need_wt = true) {
    if (!need_wq && !need_wt) return;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (need_wq) {
      size_t total = 0;
      for (auto& [name, off] : mm.off)
        if (mm.q4(name)) mm.qoff[name] = total, total += (mm.bytes.at(name) + 255) / 256 * 256;
      mm.wq = [dev newBufferWithLength:total options:MTLResourceStorageModePrivate];
      if (!mm.wq) die("out of memory");
      [e setComputePipelineState:k["repack_q4"]];
      for (auto& [name, o] : mm.qoff) {
        const uint32_t n = uint32_t(mm.bytes.at(name) / 16);
        [e setBuffer:mm.buf offset:mm.at(name) atIndex:0];
        [e setBuffer:mm.wq offset:o atIndex:1];
        [e setBytes:&n length:4 atIndex:2];
        [e dispatchThreads:MTLSizeMake(n, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
      }
    }
    if (need_wt) {
      // the tile-major interleaved copy: per 32-row tile and pair of groups, 1152 bytes (2 x 512B codes + 128B paired half2 scales)
      size_t tw = 0;
      std::map<std::string, std::pair<uint32_t, uint32_t>> nk;  // rows, groups per row
      for (auto& [name, off] : mm.off) {
        if (!mm.q4(name)) continue;
        const size_t groups = mm.bytes.at(name + ".scales") / 2;  // rows x groups per row
        const uint32_t ng = uint32_t(kdim(mm, name) / 32);
        if (ng % 2) die("repack_tile requires even group count: " + name);
        const uint32_t N = uint32_t(groups / ng), tiles = (N + 31) / 32;
        nk[name] = {N, ng};
        mm.toff[name] = tw;
        tw += size_t(tiles) * (ng / 2) * 1152;
      }
      mm.wt = [dev newBufferWithLength:tw options:MTLResourceStorageModePrivate];
      if (!mm.wt) die("out of memory");
      [e setComputePipelineState:k["repack_tile"]];
      for (auto& [name, sz] : nk) {
        const uint32_t v[2] = {sz.first, sz.second};
        [e setBuffer:mm.buf offset:mm.at(name) atIndex:0];
        [e setBuffer:mm.buf offset:mm.at(name + ".scales") atIndex:1];
        [e setBuffer:mm.wt offset:mm.toff[name] atIndex:2];
        [e setBytes:v length:8 atIndex:3];
        [e dispatchThreadgroups:MTLSizeMake((v[0] + 31) / 32, v[1] / 2, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
      }
    }
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
  }

  Dims dims(int N = 0, int K = 0, int pos0 = 0, int M = 1) const {
    Dims d{};
    d.H = m.H, d.N = N, d.K = K, d.M = M, d.pos0 = pos0, d.Lmax = Lmax, d.Hq = m.Hq, d.Hkv = m.Hkv, d.D = m.D, d.eps = m.eps, d.nsplit = 1;
    return d;
  }

  void set(id<MTLComputeCommandEncoder> e, const char* kernel, std::initializer_list<std::pair<id<MTLBuffer>, size_t>> bufs,
           const Dims& d) {
    [e setComputePipelineState:k[kernel]];
    int i = 0;
    for (auto& [b, off] : bufs) [e setBuffer:b offset:off atIndex:i++];
    [e setBytes:&d length:sizeof(d) atIndex:i];
    [e setBuffer:st offset:0 atIndex:30];  // the cycle state (kernels with ST_PARAM)
  }
  void go(id<MTLComputeCommandEncoder> e, MTLSize grid, MTLSize tg) { [e dispatchThreadgroups:grid threadsPerThreadgroup:tg]; }
  void go_ind(id<MTLComputeCommandEncoder> e, int i, MTLSize tg) {  // the grid from hmode's i-th entry (head_mode)
    [e dispatchThreadgroupsWithIndirectBuffer:hmode indirectBufferOffset:size_t(i) * 12 threadsPerThreadgroup:tg];
  }

  // Y[M][N] = X[M][K] W^T, weights w of model mm (int4); epi "", "_swiglu" (silu(y[2i])
  // y[2i + 1], N / 2 outputs), "_f32" (int4 only). M = 1: matrix-vector kernels; M <= 16: split-K tensor-unit GEMM
  // (a verify, each weight read once); M <= 128: split-K tiles of 32 or 64 rows; else the prefill GEMM (tensor units).
  void matmul(id<MTLComputeCommandEncoder> e, const Model& mm, const std::string& w, id<MTLBuffer> in, size_t in_off,
              id<MTLBuffer> out, int M, int N, int K, const char* epi = "", size_t out_off = 0) {
    const bool f32w = !strcmp(epi, "_f32") && N > 8192;  // a 32-row tile with a float output (the head)
    if (M > 16 && M <= VMAX && !strcmp(epi, "_f32") && !f32w) {  // (no 32-row tiles with a float output) two verify GEMMs
      matmul(e, mm, w, in, in_off, out, 16, N, K, epi, out_off);
      matmul(e, mm, w, in, in_off + size_t(16) * K * 2, out, M - 16, N, K, epi, out_off + size_t(16) * N * 4);
      return;
    }
    pf_drop(w);
    const std::pair<id<MTLBuffer>, size_t> sb{mm.buf, mm.at(w + ".scales")};
    Dims d = dims(N, K, 0, M);
    if (M == 1 && mm.wq) {
      const std::pair<id<MTLBuffer>, size_t> wb{mm.wq, mm.qoff.at(w)};
      if (N <= 2048 && K > 2048 && strcmp(epi, "_f32")) {
        set(e, (std::string("qgemv_k") + epi).c_str(), {wb, sb, {in, in_off}, {out, 0}}, d);
        go(e, MTLSizeMake(N / qk_r, 1, 1), MTLSizeMake(32 * qk_s, 1, 1));
      } else {
        set(e, (std::string("qgemv") + epi).c_str(), {wb, sb, {in, in_off}, {out, 0}}, d);
        go(e, MTLSizeMake(N / (qv_r * qv_s), 1, 1), MTLSizeMake(32 * qv_s, 1, 1));
      }
    } else if (M <= 16 && mm.wt) {
      const bool wd = N >= 6144 && strcmp(epi, "_conv");
      set(e, (std::string("qgemm_vk") + (wd ? "_wide" : "") + epi).c_str(), {{in, in_off}, {mm.wt, mm.toff.at(w)}, {out, out_off}}, d);
      if (!strcmp(epi, "_conv")) {  // DFlash2: the base kernel and the conv'd input (buffers 4, 6)
        [e setBuffer:dm.buf offset:conv_base atIndex:4];
        [e setBuffer:dxc offset:0 atIndex:6];
      }
      go(e, MTLSizeMake(1, (N + vk_t[wd] - 1) / vk_t[wd], 1), MTLSizeMake(32 * vk_s[wd], 1, 1));
    } else if (mm.wt && (!mm.wq || M <= pm_max) && (strcmp(epi, "_f32") || (f32w && M <= 32))) {  // tile-major split-K GEMM (32 or 64 rows)
      const bool wd = N > 8192;
      const int tm = M <= pm_t32 || f32w ? 32 : 64;
      set(e, ("qgemm_vk_m" + std::to_string(tm) + (wd ? "_wide" : "") + epi).c_str(), {{in, in_off}, {mm.wt, mm.toff.at(w)}, {out, out_off}}, d);
      go(e, MTLSizeMake((M + tm - 1) / tm, (N + 31) / 32, 1), MTLSizeMake(32 * (f32w ? head32_s : pm_s[(tm == 64) * 2 + wd]), 1, 1));
    } else {
      if (in_off || !strcmp(epi, "_f32")) die("prefill GEMM: no input offset or float output");
      const std::pair<id<MTLBuffer>, size_t> wb{mm.wq, mm.qoff.at(w)};
      const bool wide = N >= 8192;
      const int tm = wide ? 64 : 32;
      set(e, (std::string(wide ? "qgemm_wide" : "qgemm") + epi).c_str(), {{in, 0}, wb, sb, {out, 0}}, d);
      go(e, MTLSizeMake((M + 4 * tm - 1) / (4 * tm), (N + 31) / 32, 1), MTLSizeMake(128, 1, 1));
    }
  }

  // h += rmsnorm(o) w_post, x = rmsnorm(h) w_next for M rows; tap_i >= 0: the new residual is the drafter's tap tap_i
  void residual(id<MTLComputeCommandEncoder> e, const std::string& post, const std::string& next, int M, int tap_i = -1, int tap_row = 0) {
    Dims d = dims(0, 0, 0, M);  // (threadgroups past M are prefetch threadgroups)
    d.xn = next == "final_norm";  // the last norm also gives ||x|| for the head's bounds
    if (tap_i >= 0) d.tapN = uint32_t(taps.size()) * m.H, d.tapK = tap_i * m.H;
    const char* kn = M == 1 ? "residual_norm" : M <= VMAX ? "residual_norm_v" : "residual_norm_pf";
    const int extra = M <= VMAX ? pf_take(d, 0, 32 << 10) : 0;
    set(e, kn, {{o, 0}, {h, 0}, {m.buf, m.at(post)}, {m.buf, m.at(next)}, {x, 0}}, d);
    [e setBuffer:tap_i >= 0 ? tap : x offset:tap_i >= 0 ? size_t(tap_row) * taps.size() * m.H * 2 : 0 atIndex:6];
    [e setBuffer:xnb offset:0 atIndex:7];
    pf_bind(e);
    go(e, MTLSizeMake(M + extra, 1, 1), MTLSizeMake(M == 1 ? res_n : M <= VMAX ? vres_n : 256, 1, 1));
  }

  // tokens[pos0 .. pos0 + M) through the model. Not verify: the greedy token after the last row goes
  // to tokens[pos0 + M] (its logits stay in `logits`); M = 1 runs the decode kernels, M > 1 the
  // prefill ones. verify (M <= VMAX): the greedy token after every row goes to vout, the conv states are
  // left for commit(); in a queued cycle (cyc) pos0 is the anchor in st. With a drafter, the residuals
  // of the tap layers go to tap.
  void forward(id<MTLComputeCommandEncoder> e, int M, int pos0, bool verify = false) {
    forward_prep(M, verify);
    forward_body(e, M, pos0, verify);
  }
  void forward_prep(int M, bool verify) {
    pf_on = verify || (M == 1 && m.wq);
    if (!verify || !cyc) pfq.clear();
    if (verify && pfq.empty()) plan_verify();
    else if (!verify && M == 1 && m.wq) plan_decode();
  }
  void plan_decode() {
    for (const auto& r : decode_pf_plan) pfq.push_back({r.w, m.wq, r.off, r.len});
  }
  void plan_verify() {
    for (const auto& r : verify_pf_plan) pfq.push_back({r.w, m.wt, r.off, r.len});
  }
  // The prompt's given rows in [pos0, pos0 + M) (a picture's features: emb_rows, emb_feat) in place of the token embedding
  void embed_given(id<MTLComputeCommandEncoder> e, int M, int pos0) {
    set(e, "embed_rows", {{emb_rows, 0}, {emb_feat, 0}, {h, 0}}, dims(0, 0, pos0, M));
    go(e, MTLSizeMake(m.H / 256, n_emb, 1), MTLSizeMake(256, 1, 1));
  }
  void forward_body(id<MTLComputeCommandEncoder> e, int M, int pos0, bool verify) {
    const int H = m.H, D = m.D;
    Dims de = dims(0, 0, pos0, M);
    de.dyn = cyc && verify;
    set(e, "embed", {{tokens, 0}, {m.buf, m.at("embed")}, {h, 0}}, de);
    go(e, MTLSizeMake(H / 256, M, 1), MTLSizeMake(256, 1, 1));
    if (n_emb && !verify && M > 1) embed_given(e, M, pos0);
    set(e, "rmsnorm", {{h, 0}, {m.buf, m.at("L0.op_norm")}, {x, 0}}, dims(0, 0, 0, M));
    go(e, MTLSizeMake(M, 1, 1), MTLSizeMake(256, 1, 1));
    for (int l = 0; l < m.L; ++l) {
      const std::string P = "L" + std::to_string(l) + ".";
      if (m.types[l] == 'c') {
        matmul(e, m, P + "in_proj", x, 0, bcx, M, 3 * H, H);
        Dims dc = dims(0, 0, 0, M);
        const size_t so = size_t(ci[l]) * 6 * H * 2;
        if (verify) {
          dc.tree = tree;
          const int rows = pf_take(dc, 4, 16 << 10, H / conv_tg) / (H / conv_tg);
          set(e, "short_conv_verify", {{bcx, 0}, {m.buf, m.at(P + "conv_w")}, {cstate, so}, {y, 0}}, dc);
          [e setBuffer:cgated offset:size_t(ci[l]) * VMAX * H * 2 atIndex:5];
          [e setBuffer:tr offset:0 atIndex:6];
          pf_bind(e);
          go(e, MTLSizeMake(H / conv_tg, M + rows, 1), MTLSizeMake(conv_tg, 1, 1));
        } else {
          set(e, M == 1 ? "short_conv" : "short_conv_prefill", {{bcx, 0}, {m.buf, m.at(P + "conv_w")}, {cstate, so}, {y, 0}}, dc);
          go(e, MTLSizeMake(H / 256, (M + 15) / 16, 1), MTLSizeMake(256, 1, 1));
          if (M > 1) {
            set(e, "conv_state", {{bcx, 0}, {cstate, so}}, dc);
            go(e, MTLSizeMake(H / 256, 1, 1), MTLSizeMake(256, 1, 1));
          }
        }
        matmul(e, m, P + "out_proj", y, 0, o, M, H, H);
      } else {
        const bool full = m.types[l] == 'f';
        matmul(e, m, P + "qkvg", x, 0, qkvg, M, QKVG, H);  // q | k | v | gate rows
        Dims d = dims(0, 0, pos0, M);
        d.window = full ? 0 : m.window;
        d.theta = std::stof(m.cfg[full ? "theta_full" : "theta_sliding"]);
        d.rot = std::stoi(m.cfg[full ? "rot_full" : "rot_sliding"]);
        d.verify = verify, d.dyn = cyc && verify, d.tree = verify && tree;
        {
          Dims dr = d;
          const int rows = (verify ? pf_take(dr, 3, 16 << 10, m.Hq + 2 * m.Hkv) : 0) / (m.Hq + 2 * m.Hkv);
          set(e, "qk_rope", {{qkvg, 0}, {m.buf, m.at(P + "q_norm")}, {m.buf, m.at(P + "k_norm")}, {Q, 0}, {kvK, kc[l]}, {kvV, kc[l]}}, dr);
          [e setBuffer:tr offset:0 atIndex:7];
          pf_bind(e);
          go(e, MTLSizeMake(m.Hq + 2 * m.Hkv, M + rows, 1), MTLSizeMake(D, 1, 1));
        }
        if (verify) {  // tensor-unit attention per (key split, kv head), then the merge
          if (attn_verify(e, d, kvK, kc[l], kvV, kc[l], (cyc ? c_max : pos0) + M, true)) {
          const int extra = pf_take(d, 2, 16 << 10);
          set(e, "attn_merge_v", {{Op, 0}, {ML, 0}, {qkvg, 0}, {att, 0}}, d);
          pf_bind(e);
          go(e, MTLSizeMake((M * m.Hq + 3) / 4 + extra, 1, 1), MTLSizeMake(128, 1, 1));
          }
        } else if (M > 1) {  // prefill: flash attention on the tensor units
          set(e, "attn_prefill", {{Q, 0}, {kvK, kc[l]}, {kvV, kc[l]}, {qkvg, 0}, {att, 0}}, d);
          go(e, MTLSizeMake((M + 31) / 32, m.Hq, 1), MTLSizeMake(64, 1, 1));
        } else {  // decode: split keys, then the merge
          const int lk = full ? pos0 + 1 : std::min(pos0 + 1, m.window);
          d.nsplit = std::clamp((lk + split_keys - 1) / split_keys, 1, DEC_SPLIT);
          set(e, "attn_dec", {{Q, 0}, {kvK, kc[l]}, {kvV, kc[l]}, {Op, 0}, {ML, 0}, {qkvg, 0}, {att, 0}}, d);
          go(e, MTLSizeMake(d.nsplit, m.Hkv, 1), MTLSizeMake(256, 1, 1));
          if (d.nsplit > 1) {
            set(e, "attn_merge", {{Op, 0}, {ML, 0}, {qkvg, 0}, {att, 0}}, d);
            go(e, MTLSizeMake(m.Hq, 1, 1), MTLSizeMake(32, 1, 1));
          }
        }
        matmul(e, m, P + "o_proj", att, 0, o, M, H, m.Hq * D);
      }
      residual(e, P + "post_op_norm", P + "ffn_norm", M);
      matmul(e, m, P + "w13", x, 0, ff, M, 2 * m.I, H, "_swiglu");
      matmul(e, m, P + "w2", ff, 0, o, M, H, m.I);
      const int tap_i = spec ? int(std::find(taps.begin(), taps.end(), l) - taps.begin()) : -1;
      residual(e, P + "post_ffn_norm", l + 1 < m.L ? "L" + std::to_string(l + 1) + ".op_norm" : "final_norm", M,
               tap_i < int(taps.size()) ? tap_i : -1);
    }
    head_pos0 = pos0;
    if (verify) head(e, 0, M, 0, true);
    else head(e, size_t(M - 1) * H * 2, 1, pos0 + M - 1, false);
  }

  // Attention of a verify (or the drafter's block): grid (splits, kv heads) over the keys up to kend
  // (a bound when queued); K / V at byte offsets of their buffers. Returns whether the merge is needed (more than
  // one split).
  bool attn_verify(id<MTLComputeCommandEncoder> e, Dims& d, id<MTLBuffer> K, size_t ko, id<MTLBuffer> V, size_t vo, int kend, bool pf = false) {
    const int kbeg = d.window && kend > int(d.window) ? kend - int(d.window) - 32 : 0;
    d.nsplit = std::clamp((kend - kbeg + vsplit - 1) / vsplit, 1, MAX_SPLIT);
    const bool sg8 = d.M > 16;  // 4 heads x up to 32 rows: 8 simdgroups
    Dims dp = d;
    const int extra = pf ? pf_take(dp, 1, 16 << 10, d.Hkv) / d.Hkv : 0;
    set(e, sg8 ? "attn_verify_sg8" : "attn_verify_sg", {{Q, 0}, {K, ko}, {V, vo}, {Op, 0}, {ML, 0}}, dp);
    [e setBuffer:tr offset:0 atIndex:6];
    [e setBuffer:qkvg offset:0 atIndex:7];
    [e setBuffer:att offset:0 atIndex:8];
    pf_bind(e);
    go(e, MTLSizeMake(d.nsplit + extra, d.Hkv, 1), MTLSizeMake(sg8 ? 256 : 128, 1, 1));
    return d.nsplit != 1;
  }

  // Tied lm_head on `rows` x rows from byte offset xo: the greedy token of each to vout (verify) or
  // tokens[pos + 1]. Screen: int4 logits, a bound, fp16 rescoring of the rows that can still win; sampling: each
  // row's distribution from the screen, not a verify: a draw for tokens[pos + 1].
  void head(id<MTLComputeCommandEncoder> e, size_t xo, int rows, int pos, bool verify) {
    const int H = m.H, nch = (m.V + HC - 1) / HC;
    Dims d = dims(m.V, H, pos, rows);
    d.verify = verify;
    auto sample = [&](bool update_hm) {  // fused topk_list + sample_rows (+ head_mode when update_hm)
      Dims ds = dims(m.V, H, verify ? head_pos0 : pos + 1, rows);
      ds.verify = verify, ds.tree = verify && tree, ds.dyn = cyc && verify, ds.nsplit = 32, ds.xn = update_hm;
      set(e, "topk_list", {{cand, 0}, {ccnt, 0}, {sdp, 0}, {m.buf, m.at("embed")}, {x, xo}, {tokens, 0}, {tr, 0}, {sdt, 0}, {cest, 0}, {hmode, 0}}, ds);
      go(e, MTLSizeMake(rows, 1, 1), MTLSizeMake(64, 1, 1));
    };
    const std::pair<id<MTLBuffer>, size_t> err{m.buf, m.at("head.err")};
    if (sampling && verify && rows <= 16) {  // a sampled verify: both heads encoded, one of them with an empty grid
      // (hmode). The screen: its GEMM with head_lo's work, the seeds, the rows that can reach their bound rescored -
      // a bound 7 to 10 logits wide, 1k to 50k rows a row. The full head: the rows' fp16 logits in one GEMM (the
      // embedding read once), the candidates from those. topk_list then picks the next verify's mode.
      if (hmode_rows != rows) {
        if (cyc) die("a sampled verify of other rows than the cycle's");
        head_mode_reset(rows);
      }
      const Dims dv = dims(m.V, H, 0, rows);
      Dims ds = dims(m.V, H, head_pos0, rows);
      ds.verify = true, ds.tree = tree, ds.dyn = cyc, ds.nsplit = 32;
      pf_drop("head");
      set(e, "qgemm_vk_wide_head", {{x, xo}, {m.wt, m.toff.at("head")}, {logits, 0}}, dv);
      [e setBuffer:err.first offset:err.second atIndex:4];
      [e setBuffer:xnb offset:xo / (m.H * 2) * 4 atIndex:5];
      [e setBuffer:lo offset:0 atIndex:6];
      go_ind(e, 0, MTLSizeMake(32 * vk_s[1], 1, 1));
      set(e, "head_seed_k", {{lo, 0}, {m.buf, m.at("embed")}, {x, xo}, {tokens, 0}, {tr, 0}, {hb, 0}, {ccnt, 0}, {cest, 0}}, ds);
      go_ind(e, 1, MTLSizeMake(256, 1, 1));
      set(e, "head_rescore_k", {{logits, 0}, err, {hb, 0}, {m.buf, m.at("embed")}, {x, xo}}, d);
      [e setBuffer:cand offset:0 atIndex:6];
      [e setBuffer:cest offset:0 atIndex:7];
      [e setBuffer:ccnt offset:0 atIndex:8];
      go_ind(e, 2, MTLSizeMake(HC, 1, 1));
      set(e, "hgemm_vk_f32", {{x, xo}, {m.buf, m.at("embed")}, {logits, 0}}, dv);
      go_ind(e, 3, MTLSizeMake(32 * 16, 1, 1));
      set(e, "head_full_k", {{logits, 0}, {cand, 0}, {ccnt, 0}, err, {xnb, xo / (m.H * 2) * 4}, {cest, 0}}, ds);
      go_ind(e, 4, MTLSizeMake(1024, 1, 1));
      sample(true);
      return;
    }
    const bool hf = verify && rows <= VMAX;  // a verify: the GEMM's epilogue does head_lo's work (per 32 rows)
    if (hf) {
      pf_drop("head");
      const bool t16 = rows <= 16;
      set(e, t16 ? "qgemm_vk_wide_head" : "qgemm_vk_m32_wide_head", {{x, xo}, {m.wt, m.toff.at("head")}, {logits, 0}},
          dims(m.V, H, 0, rows));
      [e setBuffer:err.first offset:err.second atIndex:4];
      [e setBuffer:xnb offset:xo / (m.H * 2) * 4 atIndex:5];
      [e setBuffer:lo offset:0 atIndex:6];
      go(e, MTLSizeMake(t16 ? 1 : (rows + 31) / 32, (m.V + 31) / 32, 1), MTLSizeMake(32 * (t16 ? vk_s[1] : head32_s), 1, 1));
    } else {
      matmul(e, m, "head", x, xo, logits, rows, m.V, H, "_f32");
      Dims dl = d;
      dl.xn = 1;
      dl.nsplit = sampling ? 32 : 0;  // sampling only needs lo32 (0: greedy needs lo)
      set(e, "head_lo", {{logits, 0}, err, {x, xo}, {lo, 0}}, dl);
      [e setBuffer:xnb offset:xo / (m.H * 2) * 4 atIndex:5];
      [e setBuffer:lo32 offset:0 atIndex:6];
      go(e, MTLSizeMake(nch, rows, 1), MTLSizeMake(HC, 1, 1));
    }
    Dims db = d;
    db.nsplit = hf ? 32 : 0;  // lo's chunk size
    if (sampling) {  // the exact top-k from the screen: a bound from the best int4 rows rescored, every row that can
      // reach it rescored into a list, its top SMP_K with the penalty (lfm.metal: head_seed_k, head_rescore_k, topk_list)
      Dims ds = dims(m.V, H, verify ? head_pos0 : pos + 1, rows);
      ds.verify = verify, ds.tree = verify && tree, ds.dyn = cyc && verify, ds.nsplit = 32;  // seeds per 32 rows
      set(e, "head_seed_k", {{hf ? lo : lo32, 0}, {m.buf, m.at("embed")}, {x, xo}, {tokens, 0}, {tr, 0}, {hb, 0}, {ccnt, 0}, {cest, 0}}, ds);
      go(e, MTLSizeMake(rows, 1, 1), MTLSizeMake(256, 1, 1));
      set(e, "head_rescore_k", {{logits, 0}, err, {hb, 0}, {m.buf, m.at("embed")}, {x, xo}}, d);
      [e setBuffer:cand offset:0 atIndex:6];
      [e setBuffer:cest offset:0 atIndex:7];
      [e setBuffer:ccnt offset:0 atIndex:8];
      go(e, MTLSizeMake(nch, rows, 1), MTLSizeMake(HC, 1, 1));
      sample(false);
      return;
    }
    set(e, "head_bound", {{lo, 0}, {x, xo}, {m.buf, m.at("embed")}, {hb, 0}}, db);
    go(e, MTLSizeMake(rows, 1, 1), MTLSizeMake(256, 1, 1));
    set(e, "head_rescore", {{logits, 0}, err, {hb, 0}, {m.buf, m.at("embed")}, {x, xo}, {part, 0}}, d);
    go(e, MTLSizeMake(nch, rows, 1), MTLSizeMake(256, 1, 1));
    d.K = nch;
    set(e, "argmax_final", {{part, 0}, {verify ? vout : tokens, 0}}, d);
    go(e, MTLSizeMake(rows, 1, 1), MTLSizeMake(256, 1, 1));
  }

  // Keeps the first n inputs of the last verify in the conv states (queued: n from st).
  void commit(id<MTLComputeCommandEncoder> e, int n) {
    Dims d = dims(0, 0, 0, n);
    d.dyn = cyc, d.tree = cyc && tree;  // a tree's accepted path: rows from st
    set(e, "conv_commit", {{cstate, 0}, {cgated, 0}}, d);
    go(e, MTLSizeMake(m.H / 256, nconv, 1), MTLSizeMake(256, 1, 1));
  }

  // The draft. Context: the n rows of tap (positions ctx0 ..; queued: B + 1 rows at the previous
  // anchor - rows past the accepted ones land on positions the block overwrites) go through fc and
  // hidden_norm, and ctx_kv gives every drafter layer's K / V for them. Block: dtok = [anchor, mask
  // x (B - 1)] at positions c .. (queued: the anchor in st) through the drafter's layers, attending to
  // the context and all of itself (a dynamic conv around each sublayer); the int4 lm_head over the draft
  // vocabulary; then the selector's tree.
  enum { CONTEXT = 1, BLOCK = 2 };
  void draft(id<MTLComputeCommandEncoder> e, int n, int ctx0, int c, unsigned parts = CONTEXT | BLOCK) {
    const int H = m.H, D = dm.D, KVW = 2 * dm.Hkv * D;
    auto dd = [&](int M, int pos0, unsigned dyn) {
      Dims d = dims(0, 0, pos0, M);
      d.Hq = dm.Hq, d.Hkv = dm.Hkv, d.eps = dm.eps, d.theta = std::stof(dm.cfg["theta"]), d.dyn = cyc ? dyn : 0;
      return d;
    };
    pfq.clear();
    pf_on = cyc;  // prefetch the drafter's matrices in its latency-bound kernels
    if (pf_on) {
      for (int l = 0; l < dm.L; ++l)
        for (const char* w : {"qkv", "o_proj", "w13", "w2"}) pf_plan(dm, "L" + std::to_string(l) + "." + w);
      pf_plan(dm, "lm_head");
    }
    if (parts & CONTEXT) {
      if (cyc) n = vrows();
      matmul(e, dm, "fc", tap, 0, y, n, H, int(taps.size()) * H);
      set(e, "rmsnorm_h", {{y, 0}, {dm.buf, dm.at("hidden_norm")}, {x, 0}}, dd(n, 0, 0));
      go(e, MTLSizeMake(n, 1, 1), MTLSizeMake(256, 1, 1));
      matmul(e, dm, "ctx_kv", x, 0, ff, n, dm.L * KVW, H);  // [n][layer][k | v]
      Dims d = dd(n, ctx0, 2);
      d.N = dm.L;
      set(e, "draft_ctx_kv", {{ff, 0}, {dkn, 0}, {dK, 0}, {dV, 0}}, d);
      go(e, MTLSizeMake(n, dm.L * 2 * dm.Hkv, 1), MTLSizeMake(D, 1, 1));
    }
    if (parts & BLOCK) draft_block(e, c);
  }

  // The drafter's block [dtok[0], mask ...] at position c (queued: an offset from the anchor), its lm_head and
  // the selector (the tree's nodes to tokens[c + 1 ..] and tr).
  void draft_block(id<MTLComputeCommandEncoder> e, int c, bool after_l0_rope = false) {
    const int H = m.H, D = dm.D, B = block, KVW = 2 * dm.Hkv * D;
    auto dd = [&](int M, int pos0, unsigned dyn) {
      Dims d = dims(0, 0, pos0, M);
      d.Hq = dm.Hq, d.Hkv = dm.Hkv, d.eps = dm.eps, d.theta = std::stof(dm.cfg["theta"]), d.dyn = cyc ? dyn : 0;
      return d;
    };
    if (!after_l0_rope) {
      set(e, "embed", {{dtok, 0}, {m.buf, m.at("embed")}, {h, 0}}, dims(0, 0, 0, B));
      go(e, MTLSizeMake(H / 256, B, 1), MTLSizeMake(256, 1, 1));
      set(e, "rmsnorm", {{h, 0}, {dm.buf, dm.at("L0.in_norm")}, {x, 0}}, dd(B, 0, 0));
      go(e, MTLSizeMake(B, 1, 1), MTLSizeMake(256, 1, 1));
    }
    const size_t lstride = size_t(dm.Hkv) * Lmax * D * 2;
    const int NG4 = 4 * (H / 16);  // DFlash2 conv coefficients per row: [side][tap][group]
    auto conv_in = [&](const std::string& w) {  // dkc = x . w (both sides' coefficients), dxc = conv(x) (input side)
      conv_base = dm.at(w + "_base");
      matmul(e, dm, w, x, 0, dkc, B, NG4, H, "_conv");
    };
    auto conv_out_norm = [&](const std::string& w, const std::string& next) {  // h += conv(o) (output side), x = norm(h)
      Dims d = dd(B, 0, 0);
      const int ex = pf_take(d, 0, 32 << 10);
      set(e, "add_conv_norm", {{o, 0}, {h, 0}, {dkc, 0}, {dm.buf, dm.at(next)}, {x, 0}}, d);
      [e setBuffer:dm.buf offset:dm.at(w + "_base") + size_t(2) * H * 2 atIndex:6];
      pf_bind(e);
      go(e, MTLSizeMake(B + ex, 1, 1), MTLSizeMake(256, 1, 1));
    };
    for (int l = 0; l < dm.L; ++l) {
      const std::string P = "L" + std::to_string(l) + ".";
      if (!(after_l0_rope && l == 0)) {
        conv_in(P + "aconv");
        matmul(e, dm, P + "qkv", dxc, 0, qkvg, B, dm.Hq * D + KVW, H);
        Dims d = dd(B, c, 1);
        d.K = l;
        {
          const int rows = pf_take(d, 3, 16 << 10, dm.Hq + 2 * dm.Hkv) / (dm.Hq + 2 * dm.Hkv);
          set(e, "draft_rope", {{qkvg, 0}, {dqn, 0}, {dkn, 0}, {Q, 0}, {dK, 0}, {dV, 0}}, d);
          pf_bind(e);
          go(e, MTLSizeMake(dm.Hq + 2 * dm.Hkv, B + rows, 1), MTLSizeMake(D, 1, 1));
        }
      }
      Dims da = dd(B, c, 1);
      da.draft = 1, da.verify = 1;
      if (attn_verify(e, da, dK, l * lstride, dV, l * lstride, (cyc ? c_max : c) + B, true)) {
        const int ex = pf_take(da, 2, 16 << 10);
        set(e, "attn_merge_v", {{Op, 0}, {ML, 0}, {qkvg, 0}, {att, 0}}, da);
        pf_bind(e);
        go(e, MTLSizeMake((B * dm.Hq + 3) / 4 + ex, 1, 1), MTLSizeMake(128, 1, 1));
      }
      matmul(e, dm, P + "o_proj", att, 0, o, B, H, dm.Hq * D);
      conv_out_norm(P + "aconv", P + "post_norm"), conv_in(P + "mconv");
      matmul(e, dm, P + "w13", dxc, 0, ff, B, 2 * dm.I, H, "_swiglu");
      matmul(e, dm, P + "w2", ff, 0, o, B, H, dm.I);
      const std::string next = l + 1 < dm.L ? "L" + std::to_string(l + 1) + ".in_norm" : "final_norm";
      conv_out_norm(P + "mconv", next);
    }
    // the drafter's lm_head + selector hidden projection (adjacent in dm.wt -> fuse into one dispatch)
    const int R = dm.i("sel_rank");
    const size_t lm_tiles = size_t(DV) / 32, ng_h = size_t(H) / 32;
    const bool fuse_lm_sel = B <= 16 && (DV % 32 == 0) &&
        dm.toff.at("sel_h") == dm.toff.at("lm_head") + lm_tiles * (ng_h / 2) * 1152;
    if (fuse_lm_sel) {
      pf_drop("lm_head");
      Dims dl = dims(DV + R, H, 0, B);
      dl.tapN = DV;
      set(e, "qgemm_vk_lmsel", {{x, 0}, {dm.wt, dm.toff.at("lm_head")}, {dlogits, 0}}, dl);
      [e setBuffer:dhp offset:0 atIndex:6];
      go(e, MTLSizeMake(1, (DV + R + 31) / 32, 1), MTLSizeMake(32 * 4, 1, 1));
    } else {
      matmul(e, dm, "lm_head", x, 0, dlogits, B, DV, H, "_f32");
      matmul(e, dm, "sel_h", x, 0, dhp, B, R, H);
    }
    pfq.clear();
    if (pf_on) plan_verify();
    Dims d = dd(B, c, 1);
    d.N = DV;
    set(e, "df2_top", {{dlogits, 0}, {dcand, 0}, {dcu, 0}, {dcm, 0}}, d);
    go(e, MTLSizeMake(B - 1, 1, 1), MTLSizeMake(1024, 1, 1));
    d.N = R, d.K = nodes;
    set(e, "df2_lattice", {{dm.buf, dm.at("sel_pred")}, {dm.buf, dm.at("sel_succ")}, {dhp, 0}, {dcand, 0}, {dcu, 0}, {dcm, 0}, {dtok, 0},
                           {dm.buf, dm.at("dvocab")}, {dlp, 0}}, d);
    go(e, MTLSizeMake(B - 1, 1, 1), MTLSizeMake(256, 1, 1));
    set(e, "df2_tree", {{dlp, 0}, {dcand, 0}, {dm.buf, dm.at("dvocab")}, {tokens, 0}, {tr, 0}}, d);
    go(e, MTLSizeMake(1, 1, 1), MTLSizeMake(32, 1, 1));
  }

  void reset_block(int anchor) {  // the drafter's block input [anchor, mask ...]
    int* d = (int*)dtok.contents;
    d[0] = anchor;
    for (int i = 1; i < block; ++i) d[i] = mask;
  }

  // One speculative cycle for the GPU queue, positions from st: commit, draft, verify, accept.
  // c_bound: the largest anchor position it can have.
  // Targeted concurrent overlap for the two independent pre-attention windows (Window A: kv_move + tap_move +
  // conv_commit; Window B: draft CONTEXT || draft BLOCK preamble up to L0.draft_rope), then serial encoder for the rest.
  id<MTLCommandBuffer> cycle(int c_bound) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    cyc = true, c_max = c_bound;
    const int H = m.H, D = dm.D, B = block, n = vrows(), KVW = 2 * dm.Hkv * D, NG4 = 4 * (H / 16);
    auto dd = [&](int M, int pos0, unsigned dyn) {
      Dims d = dims(0, 0, pos0, M);
      d.Hq = dm.Hq, d.Hkv = dm.Hkv, d.eps = dm.eps, d.theta = std::stof(dm.cfg["theta"]), d.dyn = dyn;
      return d;
    };
    pfq.clear();
    pf_on = true;
    for (int l = 0; l < dm.L; ++l)
      for (const char* w : {"qkv", "o_proj", "w13", "w2"}) pf_plan(dm, "L" + std::to_string(l) + "." + w);
    pf_plan(dm, "lm_head");
    {
      id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
      // Wave 0: Window A (kv_move, tap_move, conv_commit) + BLOCK embed (all disjoint buffers)
      set(ce, "kv_move", {{kvK, 0}, {kvV, 0}}, dims());
      go(ce, MTLSizeMake(1, m.Hkv * nattn, 1), MTLSizeMake(m.D, 1, 1));
      set(ce, "tap_move", {{tap, 0}}, dims(0, int(taps.size()) * H));
      go(ce, MTLSizeMake(taps.size() * H / 256, 1, 1), MTLSizeMake(256, 1, 1));
      commit(ce, 0);
      set(ce, "embed", {{dtok, 0}, {m.buf, m.at("embed")}, {h, 0}}, dims(0, 0, 0, B));
      go(ce, MTLSizeMake(H / 256, B, 1), MTLSizeMake(256, 1, 1));
      [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
      // Wave 1: CONTEXT fc (tap -> y) || BLOCK L0.in_norm (h -> x)
      matmul(ce, dm, "fc", tap, 0, y, n, H, int(taps.size()) * H);
      set(ce, "rmsnorm", {{h, 0}, {dm.buf, dm.at("L0.in_norm")}, {x, 0}}, dd(B, 0, 0));
      go(ce, MTLSizeMake(B, 1, 1), MTLSizeMake(256, 1, 1));
      [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
      // Wave 2: CONTEXT rmsnorm_h (y -> dx_ctx) || BLOCK L0.aconv (x -> dkc, dxc)
      set(ce, "rmsnorm_h", {{y, 0}, {dm.buf, dm.at("hidden_norm")}, {dx_ctx, 0}}, dd(n, 0, 0));
      go(ce, MTLSizeMake(n, 1, 1), MTLSizeMake(256, 1, 1));
      conv_base = dm.at("L0.aconv_base");
      matmul(ce, dm, "L0.aconv", x, 0, dkc, B, NG4, H, "_conv");
      [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
      // Wave 3: CONTEXT ctx_kv (dx_ctx -> ff) || BLOCK L0.qkv (dxc -> qkvg)
      matmul(ce, dm, "ctx_kv", dx_ctx, 0, ff, n, dm.L * KVW, H);
      matmul(ce, dm, "L0.qkv", dxc, 0, qkvg, B, dm.Hq * D + KVW, H);
      [ce memoryBarrierWithScope:MTLBarrierScopeBuffers];
      // Wave 4: CONTEXT draft_ctx_kv (ff -> dK/dV[ST_PREV..]) || BLOCK L0.draft_rope (qkvg -> Q, dK/dV[ST_ANCHOR..])
      Dims dctx = dd(n, 0, 2);
      dctx.N = dm.L;
      set(ce, "draft_ctx_kv", {{ff, 0}, {dkn, 0}, {dK, 0}, {dV, 0}}, dctx);
      go(ce, MTLSizeMake(n, dm.L * 2 * dm.Hkv, 1), MTLSizeMake(D, 1, 1));
      Dims dr = dd(B, 0, 1);
      dr.K = 0;
      const int rows = pf_take(dr, 3, 16 << 10, dm.Hq + 2 * dm.Hkv) / (dm.Hq + 2 * dm.Hkv);
      set(ce, "draft_rope", {{qkvg, 0}, {dqn, 0}, {dkn, 0}, {Q, 0}, {dK, 0}, {dV, 0}}, dr);
      pf_bind(ce);
      go(ce, MTLSizeMake(dm.Hq + 2 * dm.Hkv, B + rows, 1), MTLSizeMake(D, 1, 1));
      [ce endEncoding];
    }
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    draft_block(e, 0, /*after_l0_rope=*/true);
    forward(e, vrows(), 0, true);
    Dims d = dims(0, 0, 0, vrows() - 1);
    d.tree = tree;
    set(e, "spec_accept", {{st, 0}, {tokens, 0}, {vout, 0}, {tr, 0}, {dtok, 0}}, d);
    [e setBuffer:sdp offset:0 atIndex:6];
    [e setBuffer:sdt offset:0 atIndex:7];
    go(e, MTLSizeMake(1, 1, 1), MTLSizeMake(32, 1, 1));
    cyc = false;
    [e endEncoding];
    [cb commit];
    return cb;
  }

  id<MTLCommandBuffer> submit(int M, int pos0, bool verify = false) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    forward(e, M, pos0, verify);
    [e endEncoding];
    [cb commit];
    return cb;
  }
};

static void check(id<MTLCommandBuffer> cb) {
  [cb waitUntilCompleted];
  if (cb.status == MTLCommandBufferStatusError) die(std::string("GPU error: ") + cb.error.localizedDescription.UTF8String);
}
template <typename F>
static void run_once(Engine& eng, F&& encode) {
  id<MTLCommandBuffer> cb = [eng.q commandBuffer];
  id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
  encode(e);
  [e endEncoding];
  [cb commit];
  check(cb);
}

static void set_decoding(Engine& eng, int nodes, float temp, int top_k, unsigned seed, float rep_pen) {
  if (nodes < 1 || nodes > VMAX - 1) die("--nodes N: 1 .. " + std::to_string(VMAX - 1));
  if (eng.spec && nodes + 1 > eng.vr) die("--nodes N: at most the " + std::to_string(eng.vr - 1) + " the engine was built for");
  if ((temp > 0 || rep_pen != 1) && nodes > 15) die("sampling: a tree of at most 15 nodes (--nodes)");
  if (temp < 0 || top_k < 1 || top_k > Engine::SK || rep_pen <= 0) die("--temp T >= 0, --top-k 1 .. 64, --repeat-penalty P > 0");
  eng.nodes = nodes;
  eng.set_sampling(temp, top_k, seed, rep_pen);
}

// The prefill, then decoding to eos or n tokens; emit gets each token, the prefill's first. An engine runs one
// prompt after another. OnDevice LLM: the prompt goes through in chunks, starting at the last kept state within the rows
// it shares with the last one, and stop() is asked between submissions (the chunks read by then stay).
template <typename Emit, typename Stop>
static lfm_stats generate(Engine& eng, const std::vector<int>& prompt, int n, int eos, bool warmup, Emit&& emit, Stop&& stop_now) {
  lfm_stats r = {};
  const int P = r.prompt_tokens = int(prompt.size());
  memcpy(eng.tokens.contents, prompt.data(), P * 4);
  int* tok = (int*)eng.tokens.contents;

  if (warmup) {  // pipelines, page-in of the weights
    eng.forget();
    const int M = std::min(P, eng.rows);
    check(eng.submit(M, 0));
    if (M < P) tok[M] = prompt[M];
  }
  // (pictures: equal tokens do not mean equal rows)
  int shared = 0;
  if (!eng.n_emb) while (shared < int(eng.cached.size()) && shared < P - 2 && eng.cached[shared] == prompt[shared]) ++shared;
  while (!eng.saved.empty() && eng.saved.back() > shared) eng.saved.pop_back();
  const int from = r.reused = eng.saved.empty() ? 0 : eng.saved.back();
  eng.cached.resize(from);
  if (from) memcpy(eng.cstate.contents, (char*)eng.csave.contents + (eng.saved.size() - 1) * eng.cstate.length, eng.cstate.length);
  else memset(eng.cstate.contents, 0, eng.cstate.length);
  // The conv states are kept after every chunk, and just before the prompt's end: the next prompt repeats this one up to
  // its last few tokens (the reply's cue changes once the reply is history).
  // A chunk has at least two rows: one row alone would take the decode kernels.
  const int keep = P - Engine::PREFILL_TAIL >= from + 2 ? P - Engine::PREFILL_TAIL : from;

  const double t0 = now();
  double t1 = t0;
  for (int at = from; at < P;) {
    if (stop_now()) return r;
    const int stop_at = at < keep ? keep : P;
    const int end = stop_at - at == eng.rows + 1 ? stop_at - 2 : std::min(at + eng.rows, stop_at);
    check(eng.submit(end - at, at));  // its token is tokens[end]
    if (end < P) {
      tok[end] = prompt[end];
    } else {
      t1 = now();
      r.prefill_ms = (t1 - t0) * 1e3;
      emit(tok[P]);
      if (eng.spec) eng.reset_block(tok[P]);
    }
    if (eng.spec)  // the drafter's context, from the taps of this chunk
      run_once(eng, [&](auto e) { eng.draft(e, end - at, at, P, warmup && end == P ? Engine::CONTEXT | Engine::BLOCK : Engine::CONTEXT); });
    if (end < P && !eng.n_emb) eng.save(prompt, end);
    at = end;
  }

  if (eng.spec) {  // speculative decoding, two cycles queued on the GPU (spec_accept decides acceptance)
    int* sw = (int*)eng.st.contents;
    memset(sw, 0, eng.st.length);
    eng.write_sampling();
    eng.head_mode_reset(eng.vrows());
    sw[ST_ANCHOR] = sw[ST_PREV] = P, sw[ST_DONE] = 1, sw[ST_STOP] = tok[P] == eos || n <= 1, sw[ST_LIMIT] = n, sw[ST_EOS] = eos;
    std::deque<id<MTLCommandBuffer>> queued;
    int printed = 1, c_known = P;
    double gpu = 0;
    bool stop = sw[ST_STOP];
    const double t2 = now();
    while (!stop && !stop_now()) {
      while (queued.size() < 2u) queued.push_back(eng.cycle(c_known + eng.vrows() * int(queued.size())));  // an anchor moves at most vrows()
      id<MTLCommandBuffer> cb = queued.front();
      queued.pop_front();
#if TARGET_OS_IPHONE
      [cb waitUntilCompleted];  // a spinning core takes power from the phone's GPU: up to 3% slower and 4 C hotter
#else
      while (cb.status < MTLCommandBufferStatusCompleted) {}  // spin: a blocking wait wakes up late
#endif
      check(cb);
      gpu += cb.GPUEndTime - cb.GPUStartTime;
      for (; printed < sw[ST_DONE]; ++printed) emit(tok[P + printed]);
      stop = sw[ST_STOP], c_known = sw[ST_ANCHOR];
    }
    const double t3 = now();
    for (id<MTLCommandBuffer> cb : queued) check(cb);  // cycles queued after the stop leave the state alone
    r.tokens = printed, r.decode_ms = (t3 - t2) * 1e3;
    r.cycles = sw[ST_CYCLES], r.accepted = sw[ST_ACCEPTED], r.gpu_ms = gpu * 1e3;
    return r;
  }

  // Decode: two steps queued ahead; step s turns token P + s into P + s + 1.
  int done = 1;
  std::vector<id<MTLCommandBuffer>> inflight;
  const double t2 = now();
  if (tok[P] != eos)
    for (int s = 0; s < n - 1 || !inflight.empty();) {
      while (s < n - 1 && inflight.size() < 2u) inflight.push_back(eng.submit(1, P + s++));
      check(inflight.front());
      inflight.erase(inflight.begin());
      const int t = tok[P + done];
      ++done;
      emit(t);
      if (t == eos || stop_now()) break;
    }
  const double t3 = now();
  for (auto& cb : inflight) check(cb);
  r.tokens = done, r.decode_ms = (t3 - t2) * 1e3;
  return r;
}

static void report(const lfm_stats& r, bool spec) {  // the timing lines chat.py reads
  const int P = r.prompt_tokens, done = r.tokens;
  fprintf(stderr, "prefill: %d tokens in %.1f ms (%.0f tok/s)\n", P, r.prefill_ms, P / r.prefill_ms * 1e3);
  if (done > 1) fprintf(stderr, "decode:  %d tokens in %.1f ms (%.1f tok/s)\n", done - 1, r.decode_ms, (done - 1) / r.decode_ms * 1e3);
  if (!spec) return;
  const int cycles = std::max(r.cycles, 1);
  fprintf(stderr, "speculative: %d cycles, %.2f tokens per verify; per cycle %.3f ms wall, %.3f ms GPU\n", r.cycles,
          r.accepted / double(cycles), r.decode_ms / cycles, r.gpu_ms / cycles);
}

// ------------------------------------------------------------------ pictures (vision.h)
static std::unique_ptr<vis::Vision> open_vision(Engine& eng, const std::string& path, const std::string& metal_dir) {
  auto v = std::make_unique<vis::Vision>(eng.dev, eng.q, path, metal_dir);
  if (v->H != eng.m.H) die("--vision: the tower's features (" + std::to_string(v->H) + ") are not the model's width");
  return v;
}

// The pictures' features in place of the prompt's <|image|> rows: the pictures in prompt order, each taking the next
// (hb / 32) (wb / 32) rows. Returns the tower's GPU ms.
static double set_pictures(Engine& eng, vis::Vision& vision, const std::vector<int>& prompt, const std::vector<vis::Pic>& pics) {
  if (prompt.size() < 2) die("a picture needs a prompt of 2 or more tokens");  // a 1-row prefill takes no given rows
  std::vector<int32_t> rows;
  for (int i = 0; i < int(prompt.size()); ++i)
    if (prompt[i] == vision.image_token) rows.push_back(i);
  size_t need = 0;
  std::vector<const vis::Pic*> todo;
  for (auto& pc : pics) need += pc.rows(), todo.push_back(&pc);
  if (rows.empty() || rows.size() != need)
    die(std::to_string(rows.size()) + " <|image|> rows in the prompt for " + std::to_string(pics.size()) + " pictures of " +
        std::to_string(need) + " features");
  const double ms = vision.run(todo);
  eng.n_emb = 0;  // set only once its buffers exist
  eng.emb_rows = [eng.dev newBufferWithBytes:rows.data() length:rows.size() * 4 options:MTLResourceStorageModeShared];
  if (!eng.emb_rows) die("out of memory");
  eng.emb_feat = vision.feats, eng.n_emb = int(rows.size());
  return ms;
}

// ------------------------------------------------------------------ lfm.h
struct lfm_engine {
  Engine eng;
  int ctx, max_prompt;
  std::unique_ptr<vis::Vision> vision;
};

static void fail(const std::exception& x, char* err, size_t err_len) {
  if (err && err_len) snprintf(err, err_len, "%s", x.what());
}

// The pools sit outside the try: a pool left by an exception is not drained.
lfm_engine* lfm_open(const char* model, const char* draft, int ctx, int max_prompt, int nodes, char* err, size_t err_len) {
  @autoreleasepool {
    try {
      if (nodes < 1 || nodes > VMAX - 1) die("nodes: 1 .. " + std::to_string(VMAX - 1));
      return new lfm_engine{{model, ctx, std::clamp(max_prompt, 64, Engine::PREFILL_ROWS), draft, nodes}, ctx, max_prompt};
    } catch (const std::exception& x) {
      fail(x, err, err_len);
      return nullptr;
    }
  }
}

int lfm_open_vision(lfm_engine* e, const char* vision, const char* metal_dir, char* err, size_t err_len) {
  @autoreleasepool {
    try {
      if (!e || !vision || !metal_dir) die("lfm_open_vision: an engine, a vision file and a folder with vision.metal");
      e->eng.n_emb = 0, e->eng.emb_rows = nil, e->eng.emb_feat = nil;  // (the old tower's features go with it)
      e->vision = open_vision(e->eng, vision, metal_dir);
      return 0;
    } catch (const std::exception& x) {
      fail(x, err, err_len);
      return -1;
    }
  }
}

int lfm_generate(lfm_engine* e, const int* prompt, int n_prompt, const lfm_picture* pictures, int n_pictures, int n,
                 int eos, int nodes, float temp, int top_k, unsigned seed, float repeat_penalty, int warmup,
                 void (*on_token)(int token, void* user), int (*should_stop)(void* user), void* user, lfm_stats* stats,
                 char* err, size_t err_len) {
  @autoreleasepool {
    try {
      if (!e || !prompt) die("lfm_generate: an engine and a prompt");
      id<MTLCommandBuffer> barrier = [e->eng.q commandBuffer];  // a run that threw can leave GPU work queued on st & co
      [barrier commit];
      [barrier waitUntilCompleted];
      if (n_prompt < 1 || n_prompt > e->max_prompt || n < 1 || n > e->ctx - 64 - n_prompt)
        die("a prompt of 1 .. max_prompt tokens, and prompt + n + 64 <= ctx");
      if (std::any_of(prompt, prompt + n_prompt, [&](int t) { return t < 0 || t >= e->eng.m.V; }))
        die("a prompt token outside the vocabulary of " + std::to_string(e->eng.m.V));
      e->eng.tree = e->eng.spec;
      set_decoding(e->eng, nodes, temp, top_k, seed, repeat_penalty);  // (before the tower: bad settings fail first)
      const std::vector<int> p(prompt, prompt + n_prompt);
      double vision_ms = 0;
      e->eng.n_emb = 0, e->eng.emb_rows = nil, e->eng.emb_feat = nil;
      if (n_pictures < 0 || (n_pictures > 0 && !pictures)) die("pictures: n_pictures of them");
      const bool image_rows = e->vision && std::count(p.begin(), p.end(), e->vision->image_token) > 0;
      if (n_pictures > 0 || image_rows) {  // set_pictures checks that the pictures fill the <|image|> rows
        if (!e->vision) die("pictures need lfm_open_vision");
        std::vector<vis::Pic> pics(n_pictures);
        for (int i = 0; i < n_pictures; ++i) {
          const lfm_picture& s = pictures[i];
          if (!s.rgb || s.w < 1 || s.h < 1 || s.w > 65536 || s.h > 65536) die("a picture: pixels and a size up to 65536");
          if (s.hb < 32 || s.wb < 32 || s.hb % 32 || s.wb % 32 || size_t(s.hb) * s.wb > (size_t(1) << 26))
            die("a picture: the grid must be multiples of 32 pixels");  // vis::read_pic's limits
          pics[i].W = s.w, pics[i].H = s.h, pics[i].hb = s.hb, pics[i].wb = s.wb;
          pics[i].px.assign(s.rgb, s.rgb + size_t(s.w) * s.h * 3);
        }
        vision_ms = set_pictures(e->eng, *e->vision, p, pics);
      }
      lfm_stats r = generate(e->eng, p, n, eos, warmup, [&](int t) { if (on_token) on_token(t, user); },
                             [&] { return should_stop && should_stop(user); });
      r.vision_ms = vision_ms;
      if (stats) *stats = r;
      return 0;
    } catch (const std::exception& x) {
      if (e) e->eng.forget();  // OnDevice LLM: a failed run's rows are not reused
      fail(x, err, err_len);
      return -1;
    }
  }
}

void lfm_close(lfm_engine* e) {
  @autoreleasepool { delete e; }  // OnDevice LLM: the caller's thread may have no pool, which would keep the memory
}

// ------------------------------------------------------------------ the CLI
#ifndef LFM_LIB
int main(int argc, char** argv) try {
  @autoreleasepool {
    if (argc < 3) die("usage: lfm MODEL.bin --tokens 1,2,3 [-n N] [--eos ID] [--ctx N] [--warmup] [--draft D --tree [--nodes N]] "
                      "[--vision V --image FILE,W,H,HB,WB] [--temp T --top-k K --seed S --repeat-penalty R]");
    std::vector<int> prompt;
    int n = 128, ctx = 4096, eos = -1, nodes = 15;
    bool use_tree = false, warmup = false;
    float temp = 0, rep_pen = 1;  // sampling (--temp T), the repetition penalty
    int top_k = 50;
    unsigned seed = 0;
    const char *draft = nullptr, *vision_path = nullptr;
    std::vector<std::string> image_args;
    for (int a = 2; a < argc; ++a) {
      std::string s = argv[a];
      if (s == "--tokens" && a + 1 < argc) {
        std::stringstream ss(argv[++a]);
        for (std::string t; std::getline(ss, t, ',');) prompt.push_back(std::stoi(t));
      } else if (s == "-n" && a + 1 < argc) n = std::stoi(argv[++a]);
      else if (s == "--ctx" && a + 1 < argc) ctx = std::stoi(argv[++a]);
      else if (s == "--eos" && a + 1 < argc) eos = std::stoi(argv[++a]);
      else if (s == "--draft" && a + 1 < argc) draft = argv[++a];
      else if (s == "--vision" && a + 1 < argc) vision_path = argv[++a];
      else if (s == "--image" && a + 1 < argc) image_args.push_back(argv[++a]);
      else if (s == "--warmup") warmup = true;
      else if (s == "--temp" && a + 1 < argc) temp = std::stof(argv[++a]);
      else if (s == "--top-k" && a + 1 < argc) top_k = std::stoi(argv[++a]);
      else if (s == "--seed" && a + 1 < argc) seed = unsigned(std::stoul(argv[++a]));
      else if (s == "--repeat-penalty" && a + 1 < argc) rep_pen = std::stof(argv[++a]);
      else if (s == "--tree") use_tree = true;
      else if (s == "--nodes" && a + 1 < argc) nodes = std::stoi(argv[++a]);
      else die("unknown argument " + s);
    }
    if (prompt.empty()) die("no prompt");
    const int P = int(prompt.size());
    ctx = std::max(ctx, P + n + 64);
    if (nodes < 1 || nodes > VMAX - 1) die("--nodes N: 1 .. " + std::to_string(VMAX - 1));
    Engine eng(argv[1], ctx, std::clamp(P, 64, Engine::PREFILL_ROWS), draft, nodes);
    if (use_tree != eng.spec) die("a drafter runs with --tree, and --tree needs --draft");
    eng.tree = use_tree;
    set_decoding(eng, nodes, temp, top_k, seed, rep_pen);
    // Pictures (vision.h): the vision tower on the engine's queue; the pictures in prompt order, each taking the
    // next (hb / 32) (wb / 32) <|image|> rows of the prompt, whose embeddings are its features
    std::unique_ptr<vis::Vision> vision;
    if (!image_args.empty()) {
      if (!vision_path) die("--image needs --vision");
      char exe[4096];
      uint32_t en = sizeof(exe);
      _NSGetExecutablePath(exe, &en);
      std::string dir(exe);
      dir = dir.substr(0, dir.find_last_of('/'));
      try {
        vision = open_vision(eng, vision_path, dir);
        std::vector<vis::Pic> pics;
        for (std::string s : image_args) {  // FILE,W,H,HB,WB
          std::replace(s.begin(), s.end(), ',', ' ');
          std::istringstream ss(s);
          std::string file;
          int W = 0, H = 0, hb = 0, wb = 0;
          if (!(ss >> file >> W >> H >> hb >> wb)) vis::fail("a picture is FILE,W,H,HB,WB");
          pics.push_back(vis::read_pic(file, W, H, hb, wb));
        }
        const double vision_ms = set_pictures(eng, *vision, prompt, pics);
        fprintf(stderr, "vision: %zu pictures, %d features in %.1f ms\n", pics.size(), eng.n_emb, vision_ms);
      } catch (const std::exception& e) { die(e.what()); }
    }
    report(generate(eng, prompt, n, eos, warmup, [](int t) { printf("%d\n", t), fflush(stdout); }, [] { return false; }), eng.spec);
    return 0;
  }
} catch (const std::exception& x) {
  fprintf(stderr, "lfm: %s\n", x.what());
  return 1;
}
#endif
