// vision.h: LFM3-VL's pictures in the lfm engine. A picture's pixels (uint8 RGB, as decoded) go through the
// processor's resize to its grid (antialiased bicubic in fixed point, torch's uint8 path: bit-exact), the patches,
// the vision tower and the projector, on the GPU; the features (fp16 [rows][H]) take the place of the prompt's
// <|image|> rows (lfm.mm's embed_rows). The vision model file comes from lfm.py (fused qkv and w13, the 3 x 3
// convs as [C][9]).
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

namespace vis {

[[noreturn]] inline void fail(const std::string& msg) { throw std::runtime_error(msg); }
inline size_t up(size_t x, size_t a) { return (x + a - 1) / a * a; }

struct Prm {  // vision.metal
  uint32_t M, N, K, ldx, ldy, H, T, Hq, Hkv, s, rot;
  float theta, eps;
  uint32_t flag, ks, zstride;
};
struct Gcfg { int sm, sn, gm, gn, kc; };
inline std::string gname(const Gcfg& g) {
  return "gemm_" + std::to_string(g.sm) + "_" + std::to_string(g.sn) + "_" + std::to_string(g.gm) + "_" + std::to_string(g.gn) + "_" +
         std::to_string(g.kc);
}
static const Gcfg GC = {32, 64, 2, 2, 64}, GC_SWIGLU = {32, 32, 2, 2, 64}, GC_SMALL = {16, 64, 2, 2, 32}, GC32 = {32, 64, 1, 4, 64},
                  GC_SWIGLU32 = {32, 32, 1, 4, 64};
static const char* EPIS[] = {"", "_f32", "_swiglu", "_gelu", "_bias", "_acc", "_gate", "_bsilu"};
enum Epi { E_HALF, E_F32, E_SWIGLU, E_GELU, E_BIAS, E_ACC, E_GATE, E_BSILU };

// numpy's pairwise sum of a contiguous float64 array (np.add.reduce): what the processor's taps are divided by
inline double np_sum(const double* a, size_t n) {
  if (n < 8) {
    double r = 0.;
    for (size_t i = 0; i < n; ++i) r += a[i];
    return r;
  }
  if (n <= 128) {
    double r[8];
    for (int j = 0; j < 8; ++j) r[j] = a[j];
    size_t i = 8;
    for (; i < n - n % 8; i += 8)
      for (int j = 0; j < 8; ++j) r[j] += a[i + j];
    double res = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
    for (; i < n; ++i) res += a[i];
    return res;
  }
  size_t n2 = n / 2;
  n2 -= n2 % 8;
  return np_sum(a, n2) + np_sum(a + n2, n - n2);
}

// One resize pass's taps : antialiased bicubic (a = -0.5, support 2 x the downscale),
// each row normalized, in fixed point at the precision the largest tap allows under 2^15, rounded half away from zero;
// per output its first input with a nonzero tap (lo) and nt taps from there. n_in == n_out: the identity (x 2^14, shift 14).
struct Pass { std::vector<int32_t> lo, q; int nt = 1, shift = 14; };
#pragma clang fp contract(off)  // (numpy's float64 steps, one rounding each)
inline Pass taps(int n_in, int n_out) {
  Pass P;
  if (n_in == n_out) {
    P.lo.resize(n_out), P.q.assign(n_out, 1 << 14);
    for (int i = 0; i < n_out; ++i) P.lo[i] = i;
    return P;
  }
  const double scale = double(n_in) / double(n_out), support = 2.0 * std::max(scale, 1.0), inv = 1.0 / std::max(scale, 1.0);
  std::vector<long> lo(n_out), hi(n_out);
  long width = 0;
  for (int i = 0; i < n_out; ++i) {
    const double c = (double(i) + 0.5) * scale;
    lo[i] = std::max(long(c - support + 0.5), 0L), hi[i] = std::min(long(c + support + 0.5), long(n_in));
    width = std::max(width, hi[i] - lo[i]);
  }
  // Output i's weights only for inputs lo[i] .. hi[i] (row stride width): the rest of its row is zero, so a dense
  // [n_out][n_in] table (4 GB for a 48 MP photo's width) holds nothing more. The arithmetic is the dense table's.
  std::vector<double> wm(size_t(n_out) * width, 0.0), w(width);
  const double a = -0.5;
  double biggest = -1e300;
  for (int i = 0; i < n_out; ++i) {
    const double c = (double(i) + 0.5) * scale;
    const long n = hi[i] - lo[i];
    for (long t = 0; t < n; ++t) {
      const double x = std::fabs((double(lo[i] + t) - c + 0.5) * inv);
      w[t] = x < 1 ? ((a + 2) * x - (a + 3)) * x * x + 1 : x < 2 ? (((x - 5) * x + 8) * x - 4) * a : 0.0;
    }
    const double s = np_sum(w.data(), size_t(n));
    for (long t = 0; t < n; ++t) wm[size_t(i) * width + t] = w[t] / s;
    if (n < n_in) biggest = std::max(biggest, 0.0);  // (the dense row's zeros)
  }
  for (int i = 0; i < n_out; ++i)
    for (long t = 0; t < hi[i] - lo[i]; ++t) biggest = std::max(biggest, wm[size_t(i) * width + t]);
  int p = 0;
  while (p < 15 && long(0.5 + biggest * double(1 << (p + 1))) < (1 << 15)) ++p;
  std::vector<long> q(wm.size());
  for (size_t i = 0; i < wm.size(); ++i) q[i] = wm[i] < 0 ? long(wm[i] * double(1 << p) - 0.5) : long(wm[i] * double(1 << p) + 0.5);
  P.lo.resize(n_out);
  int nt = 0;
  std::vector<int> first(n_out), last(n_out);
  for (int i = 0; i < n_out; ++i) {
    first[i] = -1;
    for (long t = 0; t < hi[i] - lo[i]; ++t)
      if (q[size_t(i) * width + t]) {
        if (first[i] < 0) first[i] = int(lo[i] + t);
        last[i] = int(lo[i] + t);
      }
    if (first[i] < 0) fail("resize: an output with no taps");
    nt = std::max(nt, last[i] - first[i] + 1);
  }
  P.nt = nt, P.shift = p, P.q.assign(size_t(n_out) * nt, 0);
  for (int i = 0; i < n_out; ++i) {
    P.lo[i] = first[i];
    for (int t = 0; t < nt && first[i] + t < hi[i]; ++t) P.q[size_t(i) * nt + t] = int32_t(q[size_t(i) * width + first[i] + t - lo[i]]);
  }
  return P;
}
#pragma clang fp contract(on)

// A picture: its decoded pixels and the processor's grid (hb x wb pixels, multiples of 32: (hb / 32) (wb / 32) features)
struct Pic {
  int W = 0, H = 0, hb = 0, wb = 0;
  std::vector<uint8_t> px;  // uint8 [H][W][3]
  int rows() const { return (hb / 32) * (wb / 32); }
};
// A picture from a file of raw pixels (uint8 [H][W][3], W x H as given); hb x wb: the processor's grid
inline Pic read_pic(const std::string& path, int W, int H, int hb, int wb) {
  if (W < 1 || H < 1 || W > 65536 || H > 65536) fail("picture: bad size");
  if (hb < 32 || wb < 32 || hb % 32 || wb % 32 || size_t(hb) * wb > (size_t(1) << 26)) fail("picture: the grid must be multiples of 32 pixels");
  Pic p;
  p.W = W, p.H = H, p.hb = hb, p.wb = wb, p.px.resize(size_t(W) * H * 3);
  FILE* f = fopen(path.c_str(), "rb");
  if (!f) fail("picture: cannot open " + path);
  const size_t got = fread(p.px.data(), 1, p.px.size(), f);
  fclose(f);
  if (got != p.px.size()) fail("picture: " + path + " is not " + std::to_string(W) + " x " + std::to_string(H) + " x 3 bytes");
  return p;
}

struct Vision {
  id<MTLDevice> dev;
  id<MTLCommandQueue> q;
  std::map<std::string, id<MTLComputePipelineState>> k;
  // the model file: "D1M5" | u32 version | u64 json length | json {config, tensors: {name: [offset, shape...]}} | data at 16 KB
  id<MTLBuffer> buf;
  std::map<std::string, size_t> off;
  std::map<std::string, std::string> cfg;
  int H = 0, VH = 0, VL = 0, VI = 0, VHq = 0, VHkv = 0, VD = 0, image_token = -1;
  float vtheta = 0, veps = 0;
  std::string vtypes;
  const uint32_t qfold = 4;  // vqk_rope folds the score scale into Q (the attention kernel expects it)
  size_t at(const std::string& n) const {
    auto it = off.find(n);
    if (it == off.end()) fail("vision model: missing tensor " + n);
    return it->second;
  }

  // activations: NR patch rows (padded to 512)
  int NR = 0;
  id<MTLBuffer> vpat, vh, vx, vu, vy, vo, vff, vlo, vhi, vpos, vfi, p1, feats;
  id<MTLComputeCommandEncoder> enc;
  id<MTLCommandBuffer> cb;                // the one being encoded
  std::vector<id<MTLCommandBuffer>> done;  // committed, in queue order

  id<MTLBuffer> buffer(size_t bytes) {
    id<MTLBuffer> b = [dev newBufferWithLength:std::max<size_t>(bytes, 16) options:MTLResourceStorageModeShared];
    if (!b) fail("out of memory");
    memset(b.contents, 0, b.length);
    return b;
  }

  Vision(id<MTLDevice> dev_, id<MTLCommandQueue> q_, const std::string& path, const std::string& dir) : dev(dev_), q(q_) {
    NSError* err = nil;
    NSString* src = [NSString stringWithContentsOfFile:@((dir + "/vision.metal").c_str()) encoding:NSUTF8StringEncoding error:&err];
    if (!src) fail("vision.metal not found next to the executable");
    MTLCompileOptions* opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion4_0;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opts error:&err];
    if (!lib) fail(std::string("vision.metal: ") + err.localizedDescription.UTF8String);
    auto pipeline = [&](const std::string& name) {
      id<MTLFunction> fn = [lib newFunctionWithName:@(name.c_str())];
      if (!fn) fail("no kernel " + name);
      NSError* e2 = nil;
      k[name] = [dev newComputePipelineStateWithFunction:fn error:&e2];
      if (!k[name]) fail("pipeline " + name);
    };
    for (const Gcfg& g : {GC, GC_SWIGLU, GC_SMALL, GC32, GC_SWIGLU32})
      for (Epi e : {E_HALF, E_SWIGLU, E_GELU, E_BIAS, E_GATE}) pipeline(gname(g) + EPIS[e]);
    for (const char* kn : {"vresidual_norm", "vembed_norm", "vconv_g", "vqk_rope", "attn_vision", "rsz_pass", "rsz_patches"}) pipeline(kn);
    load(path);
  }

  void load(const std::string& path) {
    int fd = open(path.c_str(), O_RDONLY);
    if (fd < 0) fail("cannot open " + path);
    struct Closer { int fd; ~Closer() { close(fd); } } closer{fd};  // an engine opens and closes towers (lfm.h)
    struct stat st;
    if (fstat(fd, &st) != 0) fail("cannot read " + path);
    char head[16];
    if (pread(fd, head, 16, 0) != 16 || memcmp(head, "D1M5", 4)) fail(path + ": not a vision model file (lfm.py)");
    uint64_t jn;
    memcpy(&jn, head + 8, 8);
    // Checked before use: a bad header fails here with an error, not with an Objective-C exception or a GPU fault.
    if (jn > uint64_t(st.st_size) - 16) fail(path + ": the header is longer than the file");
    std::string js(jn, 0);
    if (pread(fd, js.data(), jn, 16) != ssize_t(jn)) fail(path + ": cannot read the header");
    id j = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:js.data() length:jn] options:0 error:nil];
    auto dict = [](id x) { return [x isKindOfClass:[NSDictionary class]] ? (NSDictionary*)x : nil; };
    NSDictionary *jc = dict(dict(j)[@"config"]), *jt = dict(dict(j)[@"tensors"]);
    if (!jc || !jt) fail(path + ": bad vision model header");
    const size_t data = up(16 + jn, 16384);
    if (size_t(st.st_size) <= data) fail(path + ": no weights (a partial copy?)");
    for (NSString* key in jc) cfg[key.UTF8String] = [[jc[key] description] UTF8String];
    for (NSString* key in jt) {  // [offset, shape...] of fp16, as lfm.py writes them: a truncated file fails here
      NSArray* t = [jt[key] isKindOfClass:[NSArray class]] ? jt[key] : nil;
      bool ok = t.count >= 1;
      for (id v in t) ok = ok && [v isKindOfClass:[NSNumber class]];
      size_t end = 2;
      for (NSUInteger d = 1; ok && d < t.count; ++d) ok = !__builtin_mul_overflow(end, size_t([t[d] unsignedLongLongValue]), &end);
      ok = ok && !__builtin_add_overflow(end, size_t([t[0] unsignedLongLongValue]), &end) && end <= size_t(st.st_size) - data;
      if (!ok) fail(path + ": tensor " + key.UTF8String + " is malformed or past the end (a partial copy?)");
      off[key.UTF8String] = [t[0] unsignedLongLongValue];
    }
    const size_t len = up(st.st_size - data, 16384);
    void* p = mmap(nullptr, len, PROT_READ, MAP_PRIVATE, fd, data);
    if (p == MAP_FAILED) fail("mmap failed");
    buf = [dev newBufferWithBytesNoCopy:p length:len options:MTLResourceStorageModeShared
                            deallocator:^(void* ptr, NSUInteger n) { munmap(ptr, n); }];
    if (!buf) {
      munmap(p, len);
      fail("cannot wrap the vision weights in a Metal buffer");
    }
    auto I = [&](const char* key) { return std::stoi(cfg.at(key)); };
    auto F = [&](const char* key) { return std::stof(cfg.at(key)); };
    H = I("hidden"), VH = I("v_hidden"), VL = I("v_layers"), VI = I("v_intermediate"), VHq = I("v_heads"), VHkv = I("v_kv_heads");
    if (VHq < 1 || VL < 1 || int(cfg.at("v_types").size()) != VL) fail("unsupported vision tower shape");
    VD = VH / VHq, vtheta = F("v_theta"), veps = F("v_eps"), vtypes = cfg.at("v_types"), image_token = I("image_token");
    if (VH != 1024 || VD != 64 || VHq != 2 * VHkv) fail("unsupported vision tower shape");
  }

  void alloc(int N, int nfeat) {
    const int NR_ = int(up(std::max(N, 1), 512));
    if (NR_ > NR) {  // the old set goes first (no two sets at once), and NR grows only once every buffer exists
      vpat = vh = vx = vu = vy = vo = vff = vlo = vhi = vpos = vfi = p1 = nil;
      NR = 0;
      vpat = buffer(size_t(NR_) * 1536 * 2), vh = buffer(size_t(NR_) * VH * 4), vx = buffer(size_t(NR_) * VH * 2);
      vu = buffer(size_t(NR_) * 3 * VH * 2), vy = buffer(size_t(NR_) * VH * 2), vo = buffer(size_t(NR_) * VH * 2);
      vff = buffer(size_t(NR_) * VI * 2), vlo = buffer(NR_ * 4), vhi = buffer(NR_ * 4), vpos = buffer(NR_ * 8), vfi = buffer(NR_ * 16);
      p1 = buffer(up(NR_ / 4, 128) * 4096 * 2);
      NR = NR_;
    }
    if (!feats || feats.length < up(std::max(nfeat, 1), 128) * H * 2) feats = buffer(up(std::max(nfeat, 1), 128) * H * 2);
  }

  // ---- dispatch
  void set(const char* kernel, std::initializer_list<std::pair<id<MTLBuffer>, size_t>> bufs, const Prm& p, int pi) {
    [enc setComputePipelineState:k.at(kernel)];
    int i = 0;
    for (auto& [b, o] : bufs) {
      if (i == pi) ++i;
      if (b) [enc setBuffer:b offset:o atIndex:i];
      ++i;
    }
    [enc setBytes:&p length:sizeof(p) atIndex:pi];
  }
  void go(MTLSize grid, MTLSize tgs) { [enc dispatchThreadgroups:grid threadsPerThreadgroup:tgs]; }
  Prm prm() const { Prm p{}; p.eps = veps; return p; }

  // Y = X W^T: 64-row tiles, or 32-row ones when those pad M less
  void gemm(id<MTLBuffer> X, size_t xo, int ldx, size_t w, id<MTLBuffer> Y, size_t yo, int ldy, int M, int N, int K, Epi epi,
            size_t bias = 0, uint32_t row2 = 0) {
    const bool two = epi == E_SWIGLU || epi == E_GATE;
    const Gcfg& big = two ? GC_SWIGLU : GC;
    const Gcfg& narrow = two ? GC_SWIGLU32 : GC32;
    const int p64 = (M + big.sm * big.gm - 1) / (big.sm * big.gm) * big.sm * big.gm, p32 = (M + 31) / 32 * 32;
    const Gcfg& g = M <= 32 ? GC_SMALL : p64 > p32 * 1.03 ? narrow : big;
    Prm p = prm();
    p.M = M, p.N = N, p.K = K, p.ldx = ldx, p.ldy = ldy, p.ks = 1, p.zstride = 0, p.s = row2;
    if (g.kc && K % g.kc) fail("vision GEMM: K not a multiple of the chunk");
    set((gname(g) + EPIS[epi]).c_str(), {{X, xo}, {buf, w}, {Y, yo}, {buf, bias}}, p, 3);
    const int tm = g.sm * g.gm, tn = g.sn * g.gn;
    go(MTLSizeMake((N + tn - 1) / tn, (M + tm - 1) / tm, 1), MTLSizeMake(32 * g.gm * g.gn, 1, 1));
  }
  // o = X W^T into the residual, then h += o and x = norm(h) w_next (flag: vresidual_norm's)
  void proj_res(id<MTLBuffer> X, int ldx, size_t w, int M, int N, int K, size_t w_next, size_t b_next = 0, uint32_t flag = 0) {
    Prm p = prm();
    p.flag = flag;
    gemm(X, 0, ldx, w, vo, 0, N, M, N, K, E_HALF);
    set("vresidual_norm", {{vo, 0}, {vh, 0}, {buf, 0}, {buf, w_next}, {vx, 0}, {buf, b_next}}, p, 5);
    go(MTLSizeMake(M, 1, 1), MTLSizeMake(256, 1, 1));
  }

  // The pictures' features into feats, in order ((hb / 32) (wb / 32) rows each); committed and waited for. Returns GPU ms.
  double run(const std::vector<const Pic*>& pics) {
    int N = 0, nfeat = 0;
    for (auto* p : pics) N += (p->hb / 16) * (p->wb / 16), nfeat += p->rows();
    alloc(N, nfeat);
    // per patch: its frame's rows (attention within the frame), its (row, column) for the axial RoPE, the frame for the convs
    int* vl = (int*)vlo.contents, *vhh = (int*)vhi.contents, *vp = (int*)vpos.contents, *fi = (int*)vfi.contents;
    int f0 = 0;
    for (auto* pp : pics) {
      const int gh = pp->hb / 16, gw = pp->wb / 16;
      for (int j = 0; j < gh * gw; ++j) {
        const int t = f0 + j, blk = j / 4, hh = (blk / (gw / 2)) * 2 + (j / 2) % 2, ww = (blk % (gw / 2)) * 2 + j % 2;
        vl[t] = f0, vhh[t] = f0 + gh * gw, vp[2 * t] = hh, vp[2 * t + 1] = ww;
        fi[4 * t] = f0, fi[4 * t + 1] = gh, fi[4 * t + 2] = gw, fi[4 * t + 3] = 0;
      }
      f0 += gh * gw;
    }
    auto copy = [&](const void* p, size_t n) {
      id<MTLBuffer> b = [dev newBufferWithBytes:p length:n options:MTLResourceStorageModeShared];
      if (!b) fail("out of memory");
      return b;
    };
    done.clear();
    cb = [q commandBuffer];
    enc = cb ? [cb computeCommandEncoder] : nil;
    if (!enc) fail("vision: no command buffer");
    std::vector<id<MTLBuffer>> keep;  // (alive until the command buffers complete)
    try {  // an encoder released before endEncoding aborts the process: end it on the way out
    struct Rsz { uint32_t W_in, H_in, W_out, H_out, nt, shift, axis; };
    size_t off = 0;
    for (auto* pp : pics) {  // the processor's resize (width, then height) and the patches, into vpat
      const Pic& pc = *pp;
      const Pass pw = taps(pc.W, pc.wb), ph = taps(pc.H, pc.hb);
      id<MTLBuffer> px = copy(pc.px.data(), pc.px.size());
      id<MTLBuffer> mid = buffer(size_t(pc.H) * pc.wb * 3), out = buffer(size_t(pc.hb) * pc.wb * 3);
      id<MTLBuffer> lw = copy(pw.lo.data(), pw.lo.size() * 4), qw = copy(pw.q.data(), pw.q.size() * 4);
      id<MTLBuffer> lh = copy(ph.lo.data(), ph.lo.size() * 4), qh = copy(ph.q.data(), ph.q.size() * 4);
      keep.insert(keep.end(), {px, mid, out, lw, qw, lh, qh});
      Rsz a{uint32_t(pc.W), uint32_t(pc.H), uint32_t(pc.wb), uint32_t(pc.H), uint32_t(pw.nt), uint32_t(pw.shift), 1};
      [enc setComputePipelineState:k.at("rsz_pass")];
      [enc setBuffer:px offset:0 atIndex:0], [enc setBuffer:mid offset:0 atIndex:1];
      [enc setBuffer:lw offset:0 atIndex:2], [enc setBuffer:qw offset:0 atIndex:3];
      [enc setBytes:&a length:sizeof(a) atIndex:4];
      [enc dispatchThreads:MTLSizeMake(pc.wb, pc.H, 3) threadsPerThreadgroup:MTLSizeMake(64, 4, 1)];
      Rsz c{uint32_t(pc.wb), uint32_t(pc.H), uint32_t(pc.wb), uint32_t(pc.hb), uint32_t(ph.nt), uint32_t(ph.shift), 0};
      [enc setBuffer:mid offset:0 atIndex:0], [enc setBuffer:out offset:0 atIndex:1];
      [enc setBuffer:lh offset:0 atIndex:2], [enc setBuffer:qh offset:0 atIndex:3];
      [enc setBytes:&c length:sizeof(c) atIndex:4];
      [enc dispatchThreads:MTLSizeMake(pc.wb, pc.hb, 3) threadsPerThreadgroup:MTLSizeMake(64, 4, 1)];
      Rsz o{0, 0, uint32_t(pc.wb), uint32_t(pc.hb), 0, 0, 0};
      [enc setComputePipelineState:k.at("rsz_patches")];
      [enc setBuffer:out offset:0 atIndex:0], [enc setBuffer:vpat offset:off * 1536 * 2 atIndex:1];
      [enc setBytes:&o length:sizeof(o) atIndex:2];
      go(MTLSizeMake(1536 / 256, size_t(pc.hb) * pc.wb / 256, 1), MTLSizeMake(256, 1, 1));
      off += size_t(pc.hb) * pc.wb / 256;
    }
    tower(N);
    } catch (...) {
      [enc endEncoding];
      enc = nil;
      throw;
    }
    [enc endEncoding];
    enc = nil;
    [cb commit];
    done.push_back(cb);
    [cb waitUntilCompleted];  // (the queue runs them in order: the last done, all are)
    double ms = 0;
    for (id<MTLCommandBuffer> c : done) {
      if (c.error) fail(std::string("vision: GPU error: ") + c.error.localizedDescription.UTF8String);
      ms += (c.GPUEndTime - c.GPUStartTime) * 1e3;
    }
    return ms;
  }

  // The tower's work so far as its own command buffer, and a new one for the rest: iOS discards a command buffer that
  // runs for seconds, which one for a big picture's whole tower does (MMSpec's 3184 x 2070 picture on an iPhone).
  void split() {
    [enc endEncoding];
    enc = nil;
    [cb commit];
    done.push_back(cb);
    cb = [q commandBuffer];
    enc = cb ? [cb computeCommandEncoder] : nil;
    if (!enc) fail("vision: no command buffer");
  }

  // the vision tower and the projector over N patches
  void tower(int N) {
    Prm p = prm();
    gemm(vpat, 0, 1536, at("v.patch"), vo, 0, VH, N, VH, 1536, E_HALF);
    p.flag = 1;  // h = rmsnorm(patchifier) w_emb, x = rmsnorm(h) w_op0
    set("vembed_norm", {{vo, 0}, {vh, 0}, {buf, at("v.emb_norm")}, {buf, at("v0.op_norm")}, {vx, 0}, {nil, 0}}, p, 5);
    go(MTLSizeMake(N, 1, 1), MTLSizeMake(256, 1, 1));
    for (int l = 0; l < VL; ++l) {
      const std::string P = "v" + std::to_string(l) + ".";
      if (vtypes[l] == 'c') {
        Prm pc = prm();
        pc.H = VH, pc.T = N;
        const size_t coff = size_t(NR) * VH * 2, w = at(P + "in_proj");
        gemm(vx, 0, VH, w, vu, 0, VH, N, VH, VH, E_GATE, 0, uint32_t(2 * VH));  // B x (two accumulators), then C
        gemm(vx, 0, VH, w + size_t(VH) * VH * 2, vu, coff, VH, N, VH, VH, E_HALF);
        set("vconv_g", {{vu, 0}, {buf, at(P + "conv_w")}, {vy, 0}, {vfi, 0}, {vu, coff}}, pc, 3);
        go(MTLSizeMake(VH / 256, N, 1), MTLSizeMake(256, 1, 1));
        proj_res(vy, VH, at(P + "out_proj"), N, VH, VH, at(P + "ffn_norm"));
      } else {
        const int QKV = (VHq + 2 * VHkv) * VD;
        gemm(vx, 0, VH, at(P + "qkv"), vu, 0, QKV, N, QKV, VH, E_HALF);
        Prm pr = prm();
        pr.ldx = QKV, pr.Hq = VHq, pr.Hkv = VHkv, pr.theta = vtheta, pr.flag = 1 | qfold;
        set("vqk_rope", {{vu, 0}, {buf, at(P + "q_norm")}, {buf, at(P + "k_norm")}, {vpos, 0}}, pr, 3);
        go(MTLSizeMake(VHq + VHkv, N, 1), MTLSizeMake(VD, 1, 1));
        Prm pa = prm();
        pa.ldx = QKV, pa.T = N, pa.Hq = VHq, pa.Hkv = VHkv, pa.s = 0, pa.flag = qfold;
        set("attn_vision", {{vu, 0}, {vy, 0}, {vlo, 0}, {vhi, 0}, {vu, 0}}, pa, 4);
        go(MTLSizeMake((N + 63) / 64, VHkv, 1), MTLSizeMake(256, 1, 1));
        proj_res(vy, VH, at(P + "o_proj"), N, VH, VH, at(P + "ffn_norm"));
      }
      gemm(vx, 0, VH, at(P + "w13"), vff, 0, VI, N, VI, VH, E_SWIGLU);
      const bool last = l + 1 == VL;  // the last: the projector's layernorm (flag 2)
      proj_res(vff, VI, at(P + "w2"), N, VH, VI, at(last ? "p.ln_w" : "v" + std::to_string(l + 1) + ".op_norm"), last ? at("p.ln_b") : 0,
               last ? 2 : 0);
      split();
    }
    // projector: 2 x 2 merge blocks of the layernormed patches (4 consecutive rows = one 4096 row)
    gemm(vx, 0, 4096, at("p.l1_w"), p1, 0, 4096, N / 4, 4096, 4096, E_GELU, at("p.l1_b"));
    gemm(p1, 0, 4096, at("p.l2_w"), feats, 0, H, N / 4, H, 4096, E_BIAS, at("p.l2_b"));
  }
};

}  // namespace vis
