// lfm-m5 kernels: batch-size-1 LFM3 inference on the Apple M5 (Metal 4).
// Layouts: activations token-major [M][features]; weights nn.Linear [N][K]
// row-major; symmetric int4 (llama.cpp Q4_0, w = d (q - 8)) as codes [N][K/8]
// (uint32, 8 codes, low nibble first) plus fp16 scales [N][K/32]; KV cache
// [Hkv][Lmax][D] fp16 per attention layer; residual h in fp32.
#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
using namespace metal;
using namespace mpp::tensor_ops;

struct Dims {        // lfm.mm sets it per dispatch
  uint H, N, K, M;   // hidden; matmul rows, cols; tokens
  uint pos0, Lmax;   // position of token 0, KV capacity
  uint Hq, Hkv, D;   // heads
  uint window, rot;  // sliding window (0 = full), rotated frequency pairs
  float theta, eps;
  uint nsplit;       // attention key splits; head_lo: 32 = sampling-only (lo32); head_bound/head_seed_k: lo chunk size (0 = HC)
  uint verify;       // the rows of a speculative verify (or the drafter's block)
  uint dyn;          // queued cycle: position from the cycle state (1: anchor, 2: previous anchor)
  uint tree;         // verify rows form a draft tree (tr: parent, depth, ancestors)
  uint tapN, tapK;   // residual_norm: also write new residual into tap [M][tapN] at col tapK; qgemm_vk_lmsel: tapN = DV split
  uint draft;        // drafter attention: the block attends to all of itself, no output gate
  uint pfN, pfT;     // prefetch: pfT extra threadgroups read pfN uint4s of the next weights (buffer 29) into the system cache
  uint xn;           // residual_norm: write ||x|| (buffer 7); head_lo: read it (buffer 5); topk_list: update head_mode (buffer 9)
};

// Extra threadgroups of a latency-bound kernel (index idx of pfT) read their share of the next matmul's
// weights, so that matmul finds them in the system cache. Nothing is kept (never-true store to dedicated pf_sink).
#define PF_PARAM device const uint4* pf [[buffer(29)]], device uint* pf_sink [[buffer(28)]]
#define PF_PARAM_T device const uint4*, device uint*
inline void prefetch(device const uint4* pf, device uint* pf_sink, constant Dims& p, uint idx, uint t, uint nt) {
  const uint per = (p.pfN + p.pfT - 1) / p.pfT, b = idx * per, e = min(b + per, p.pfN);
  uint4 acc = 0;
  for (uint i = b + t; i < e; i += nt) acc ^= pf[i];
  if (acc.x == 0x9E3779B9u && acc.y == 0x7F4A7C15u) pf_sink[0] = acc.z;
}

// The cycle state of queued speculative cycles (lfm.mm has the same names); see spec_accept.
enum : int {
  ST_ANCHOR = 0, ST_PREV = 1, ST_KEPT = 2, ST_MOVED = 4, ST_DONE = 6, ST_STOP = 7, ST_CYCLES = 8, ST_ACCEPTED = 9,
  ST_OFFCHAIN = 10, ST_LIMIT = 11, ST_EOS = 12, ST_PATH = 16, ST_HIST = 40,
  ST_TEMP = 56, ST_TOPK = 57, ST_SEED = 58,  // sampling: temperature (float bits; 0: greedy), top-k (<= SMP_K), seed
  ST_PEN = 61, ST_PEN_N = 62,                // repetition penalty (float bits; 0: none) over the last ST_PEN_N tokens (<= 256)
};
constant constexpr uint VMAX = 32;  // largest verify; tree rows tr: parent [0, VMAX), depth [VMAX, 2 VMAX), ancestor mask [2 VMAX, 3 VMAX)
enum : uint { TR_DEPTH = VMAX, TR_ANC = 2 * VMAX };
#define ST_PARAM device const int* st [[buffer(30)]]
#define ST_PARAM_T device const int*
inline uint pos0_of(constant Dims& p, device const int* st) {
  return p.dyn == 1 ? uint(st[ST_ANCHOR]) + p.pos0 : p.dyn == 2 ? uint(st[ST_PREV]) + p.pos0 : p.pos0;  // (dyn: pos0 is an offset)
}

constant constexpr uint KW = 7;    // short-conv width
constant constexpr uint QGS = 4 * VMAX;  // verify Q rows per kv head (4 heads x up to VMAX tokens), see attn_verify_sg
constant constexpr uint G = 32;    // int4 group (Q4_0)
constant constexpr uint AD = 128;  // head dim
constant constexpr float LOG2E = 1.4426950408889634f;

inline float sigmoid(float x) { return 1.0f / (1.0f + exp(-x)); }

// Sum over the threadgroup (nsg simdgroups); every thread gets the result.
inline float tg_sum(float v, threadgroup float* red, uint sg, uint lane, uint nsg) {
  v = simd_sum(v);
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (lane == 0) red[sg] = v;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  float s = 0;
  for (uint i = 0; i < nsg; ++i) s += red[i];
  return s;
}

// Fast threadgroup sum (1 barrier, simd_sum across simdgroups); pass distinct red[] slices for consecutive calls.
inline float tg_sum_fast(float v, threadgroup float* red, uint sg, uint lane, uint nsg) {
  v = simd_sum(v);
  if (lane == 0) red[sg] = v;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  return simd_sum(lane < nsg ? red[lane] : 0.0f);
}

// ---------------------------------------------------------------- embedding, norms

// h[H] = E[tokens[pos0]] (fp16 embedding row, to the fp32 residual)
kernel void embed(device const int* tokens [[buffer(0)]], device const half* E [[buffer(1)]], device float* h [[buffer(2)]],
                  constant Dims& p [[buffer(3)]], ST_PARAM, uint2 g [[thread_position_in_grid]]) {
  if (g.x < p.H) h[g.y * p.H + g.x] = E[size_t(tokens[pos0_of(p, st) + g.y]) * p.H + g.x];
}

// h[rows[i]] = feat[i]: given embeddings (a VL model's image / video features) over the token embeddings of a prefill
// rows: prompt positions (absolute); a forward over [pos0, pos0 + M) takes those in it
kernel void embed_rows(device const int* rows [[buffer(0)]], device const half* feat [[buffer(1)]], device float* h [[buffer(2)]],
                       constant Dims& p [[buffer(3)]], uint2 g [[thread_position_in_grid]]) {
  const int r = rows[g.y] - int(p.pos0);
  if (g.x < p.H && r >= 0 && r < int(p.M)) h[size_t(r) * p.H + g.x] = float(feat[size_t(g.y) * p.H + g.x]);
}

// x = rmsnorm(h) * w. One threadgroup, 256 threads x 2 float4/half4 vectors.
template <typename T>
kernel void rmsnorm(device const T* h [[buffer(0)]], device const half* w [[buffer(1)]], device half* x [[buffer(2)]],
                    constant Dims& p [[buffer(3)]],
                    uint m [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float red[8];
  using V4 = vec<T, 4>;
  device const V4* h4 = (device const V4*)(h + m * p.H);
  device const half4* w4 = (device const half4*)w;
  device half4* x4 = (device half4*)(x + m * p.H);
  float4 v[2];
  float ss = 0;
  for (uint j = 0; j < 2; ++j) v[j] = float4(h4[t + 256 * j]), ss += dot(v[j], v[j]);
  const float inv = rsqrt(tg_sum_fast(ss, red, sg, lane, 8) / p.H + p.eps);
  for (uint j = 0; j < 2; ++j) {
    const uint i = t + 256 * j;
    x4[i] = half4(v[j] * inv * float4(w4[i]));
  }
}
template [[host_name("rmsnorm")]] kernel void rmsnorm<float>(device const float*, device const half*, device half*, constant Dims&, uint, uint, uint, uint);
template [[host_name("rmsnorm_h")]] kernel void rmsnorm<half>(device const half*, device const half*, device half*, constant Dims&, uint, uint, uint, uint);

// Sandwich residual: h += rmsnorm(o) * w_post; x = rmsnorm(h) * w_next.
// One threadgroup per row, RN threads x vectorized loads (half4/float4 for RN<=512, half2/float2 for RN=1024).
// Dims.tapN: the new residual also goes to tap [M][tapN] at column tapK.
template <uint RN>
kernel void residual_norm(device const half* o [[buffer(0)]], device float* h [[buffer(1)]], device const half* w_post [[buffer(2)]],
                          device const half* w_next [[buffer(3)]], device half* x [[buffer(4)]], constant Dims& p [[buffer(5)]],
                          device half* tap [[buffer(6)]], device float* xnorm [[buffer(7)]], PF_PARAM,
                          uint m [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  constexpr uint VW = (2048 / RN) >= 4 ? 4 : 2;
  constexpr uint NV = 2048 / (RN * VW), NSG = RN / 32;
  using HV = vec<half, VW>;
  using FV = vec<float, VW>;
  if (m >= p.M) { prefetch(pf, pf_sink, p, m - p.M, t, RN); return; }
  threadgroup float red[3 * NSG];
  device const HV* ovp = (device const HV*)(o + m * p.H);
  device FV* hvp = (device FV*)(h + m * p.H);
  device const HV* wpp = (device const HV*)w_post;
  device const HV* wnp = (device const HV*)w_next;
  device HV* xvp = (device HV*)(x + m * p.H);
  device HV* tapp = p.tapN ? (device HV*)(tap + size_t(m) * p.tapN + p.tapK) : nullptr;
  FV ov[NV], hv[NV];
  float ss = 0;
  for (uint j = 0; j < NV; ++j) ov[j] = FV(ovp[t + RN * j]), ss += dot(ov[j], ov[j]);
  const float inv_o = rsqrt(tg_sum_fast(ss, red, sg, lane, NSG) / p.H + p.eps);
  float sh = 0;
  for (uint j = 0; j < NV; ++j) {
    const uint i = t + RN * j;
    hv[j] = hvp[i] + ov[j] * inv_o * FV(wpp[i]);
    hvp[i] = hv[j];
    sh += dot(hv[j], hv[j]);
    if (p.tapN) tapp[i] = HV(hv[j]);
  }
  const float inv_h = rsqrt(tg_sum_fast(sh, red + NSG, sg, lane, NSG) / p.H + p.eps);
  HV xv[NV];
  for (uint j = 0; j < NV; ++j) {
    xv[j] = HV(hv[j] * inv_h * FV(wnp[t + RN * j]));
    xvp[t + RN * j] = xv[j];
  }
  if (p.xn) {  // ||x||, for the head's bounds
    float sx = 0;
    for (uint j = 0; j < NV; ++j) {
      const FV xf = FV(xv[j]);
      sx += dot(xf, xf);
    }
    sx = tg_sum_fast(sx, red + 2 * NSG, sg, lane, NSG);
    if (t == 0) xnorm[m] = sqrt(sx);
  }
}
#define RESNORM(rn) template [[host_name("residual_norm_" #rn)]] kernel void residual_norm<rn>(device const half*, device float*, \
    device const half*, device const half*, device half*, constant Dims&, device half*, device float*, PF_PARAM_T, uint, uint, \
    uint, uint);
RESNORM(256) RESNORM(1024)

// ---------------------------------------------------------------- int4 weights, repacked
// At load, every int4 matrix is repacked (repack_q4) into the engine's own buffer: per row and
// group of 32, four words; word w holds the codes of k = 4w .. 4w + 3 (low nibbles first), then
// 4w + 16 .. 4w + 19 - the 8 weights a lane holds of a matmul2d right-input cooperative tensor
// (see qgemm_r). The scales stay as they are in the model file.
kernel void repack_q4(device const uint4* src [[buffer(0)]], device uint4* dst [[buffer(1)]], constant uint& n [[buffer(2)]],
                      uint i [[thread_position_in_grid]]) {
  if (i >= n) return;
  const uint4 v = src[i];  // codes k = 8w .. 8w + 7 in word w, low nibble first
  uint4 r;
  for (uint w = 0; w < 4; ++w) {
    const uint lo = (v[w / 2] >> (16 * (w % 2))) & 0xFFFFu, hi = (v[2 + w / 2] >> (16 * (w % 2))) & 0xFFFFu;
    r[w] = lo | hi << 16;
  }
  dst[i] = r;
}

// Tile-major copy for the tensor-unit GEMMs (qgemm_vk, NG = 2): per tile of 32 rows and pair of
// 32-K groups (gp = 0 .. ng/2 - 1), one contiguous 1152-byte (9 x 128B, 72 uint4) block:
//   uint4[0..31]  (512 B): lane l's operand words for group 2*gp
//   uint4[32..63] (512 B): lane l's operand words for group 2*gp + 1
//   half2[0..31]  (128 B): row (tile*32 + l)'s paired scales (s0, s1) at uint4 offset +64
// Single buffer, paired half2 scale load, and prefetch automatically warms scales with codes.
kernel void repack_tile(device const uint* src [[buffer(0)]], device const half* S [[buffer(1)]], device uint4* dst [[buffer(2)]],
                        constant uint2& nk [[buffer(3)]], uint2 tg [[threadgroup_position_in_grid]],
                        uint l [[thread_index_in_simdgroup]]) {
  constexpr auto desc = matmul2d_descriptor(16, 32, 32, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<desc, execution_simdgroup> op;
  auto bT = op.template get_right_input_cooperative_tensor<half, half, float>();
  const auto i0 = bT.get_multidimensional_index(uint16_t(0));
  const uint kw = uint(i0[0]) / 4, noff = uint(i0[1]), N = nk.x, ng = nk.y, ng2 = ng / 2, tile = tg.x, gp = tg.y;
  const uint g0 = gp * 2, g1 = g0 + 1;
  const uint kw_hi = kw >> 1, sh = 16u * (kw & 1u);
  auto raw_word = [&](uint row, uint g) -> uint {
    if (row >= N) return 0u;
    const size_t b = (size_t(row) * ng + g) * 4;
    const uint lo = (src[b + kw_hi] >> sh) & 0xFFFFu;
    const uint hi = (src[b + 2 + kw_hi] >> sh) & 0xFFFFu;
    return lo | (hi << 16);
  };
  uint4 w0, w1;
  for (uint j = 0; j < 4; ++j) {
    const uint row = tile * 32 + noff + 8 * j;
    w0[j] = raw_word(row, g0);
    w1[j] = raw_word(row, g1);
  }
  const size_t base = (size_t(tile) * ng2 + gp) * 72;
  dst[base + l] = w0;
  dst[base + 32 + l] = w1;
  const uint row = tile * 32 + l;
  const half s0 = row < N ? S[size_t(row) * ng + g0] : half(0);
  const half s1 = row < N ? S[size_t(row) * ng + g1] : half(0);
  ((device half2*)(dst + base + 64))[l] = half2(s0, s1);
}

// ---------------------------------------------------------------- matrix-vector (decode)
// y[n] = W[n] . x. A simdgroup owns R rows; lane l takes the groups l, l + 32, ...
// of every row: one 16-byte load is a whole group (32 codes), plus its scale.
// Decoding: OR-ing a nibble pair into fp16 1024.0 and subtracting 1032.0h gives exact half2(q - 8),
// accumulated per 32-element group in float2 via mixed-precision fma(float2(w), float2(x), s) (keeping
// half2 xh in registers and eliminating xcorr/qgemv_c while preserving full fp32 group-dot precision).
// EPI 0: half out; 1: SwiGLU (rows 2i = w1, 2i + 1 = w3; out[i] = silu(y[2i]) y[2i + 1]); 2: float out.
template <int EPI, uint QV_R, uint QV_S>  // rows per simdgroup, simdgroups per threadgroup
kernel void qgemv(device const uint4* W [[buffer(0)]], device const half* S [[buffer(1)]], device const half* x [[buffer(2)]],
                  device void* y [[buffer(3)]], constant Dims& p [[buffer(4)]],
                  uint tg [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]],
                  uint lane [[thread_index_in_simdgroup]]) {
  const uint r0 = (tg * QV_S + sg) * QV_R;
  if (r0 >= p.N) return;
  const uint ng = p.K / G;  // groups per row
  float acc[QV_R] = {};
  constexpr half z = 1032.0h;  // 1024 + the code's zero
  for (uint g = lane; g < ng; g += 32) {
    // x of this group, in the decode order of a word: (k, k + 16) for k = 4w, 4w + 1, 4w + 2, 4w + 3
    device const half4* xp = (device const half4*)(x + g * G);
    half2 xh[4][4];
    for (uint w = 0; w < 4; ++w) {  // word w (repack_q4): codes 4w .. 4w + 3, then 4w + 16 .. 4w + 19
      const half4 a = xp[w], b = xp[w + 4];
      xh[w][0] = half2(a.x, b.x);
      xh[w][1] = half2(a.y, b.y);
      xh[w][2] = half2(a.z, b.z);
      xh[w][3] = half2(a.w, b.w);
    }
    for (uint r = 0; r < QV_R; ++r) {
      const size_t row = r0 + r;
      const uint4 v = W[row * ng + g];
      const float d = float(S[row * ng + g]);
      float2 s0 = 0, s1 = 0;
      for (uint w = 0; w < 4; ++w) {
        const uint u = v[w];
        const half2 a = as_type<half2>((u & 0x000F000Fu) | 0x64006400u) - z;
        const half2 b = as_type<half2>(((u >> 4) & 0x000F000Fu) | 0x64006400u) - z;
        const half2 c = as_type<half2>(((u >> 8) & 0x000F000Fu) | 0x64006400u) - z;
        const half2 e = as_type<half2>(((u >> 12) & 0x000F000Fu) | 0x64006400u) - z;
        s0 = fma(float2(a), float2(xh[w][0]), s0);
        s1 = fma(float2(b), float2(xh[w][1]), s1);
        s0 = fma(float2(c), float2(xh[w][2]), s0);
        s1 = fma(float2(e), float2(xh[w][3]), s1);
      }
      acc[r] = fma(d, (s0.x + s0.y) + (s1.x + s1.y), acc[r]);
    }
  }
  for (uint r = 0; r < QV_R; ++r) acc[r] = simd_sum(acc[r]);
  if (lane != 0) return;
  if (EPI == 0)
    for (uint r = 0; r < QV_R; ++r) ((device half*)y)[r0 + r] = half(acc[r]);
  else if (EPI == 1)
    for (uint r = 0; r < QV_R; r += 2) ((device half*)y)[(r0 + r) / 2] = half(acc[r] * sigmoid(acc[r]) * acc[r + 1]);
  else
    for (uint r = 0; r < QV_R; ++r) ((device float*)y)[r0 + r] = acc[r];
}
#define QGEMV1(name, epi, r, s) template [[host_name(name)]] kernel void qgemv<epi, r, s>(device const uint4*, device const half*, \
    device const half*, device void*, constant Dims&, uint, uint, uint);
#define QGEMV(r, s) QGEMV1("qgemv_" #r "_" #s, 0, r, s) QGEMV1("qgemv_swiglu_" #r "_" #s, 1, r, s) QGEMV1("qgemv_f32_" #r "_" #s, 2, r, s)
QGEMV(2, 4)

// Split-K version for few rows with long K (w2: 2048 x 7680): the S simdgroups of a threadgroup
// share its R rows and take every S-th group of 32 lanes; partial sums meet in threadgroup memory.
template <int EPI, uint R, uint S>
kernel void qgemv_k(device const uint4* W [[buffer(0)]], device const half* S_ [[buffer(1)]], device const half* x [[buffer(2)]],
                    device void* y [[buffer(3)]], constant Dims& p [[buffer(4)]], uint tg [[threadgroup_position_in_grid]],
                    uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float part[S][R];
  const uint r0 = tg * R, ng = p.K / G;
  float acc[R] = {};
  constexpr half z = 1032.0h;  // 1024 + the code's zero
  for (uint g = sg * 32 + lane; g < ng; g += 32 * S) {
    device const half4* xp = (device const half4*)(x + g * G);
    half2 xh[4][4];
    for (uint w = 0; w < 4; ++w) {  // word w (repack_q4): codes 4w .. 4w + 3, then 4w + 16 .. 4w + 19
      const half4 a = xp[w], b = xp[w + 4];
      xh[w][0] = half2(a.x, b.x);
      xh[w][1] = half2(a.y, b.y);
      xh[w][2] = half2(a.z, b.z);
      xh[w][3] = half2(a.w, b.w);
    }
    for (uint r = 0; r < R; ++r) {
      const size_t row = r0 + r;
      const uint4 v = W[row * ng + g];
      const float d = float(S_[row * ng + g]);
      float2 s0 = 0, s1 = 0;
      for (uint w = 0; w < 4; ++w) {
        const uint u = v[w];
        const half2 a = as_type<half2>((u & 0x000F000Fu) | 0x64006400u) - z;
        const half2 b = as_type<half2>(((u >> 4) & 0x000F000Fu) | 0x64006400u) - z;
        const half2 c = as_type<half2>(((u >> 8) & 0x000F000Fu) | 0x64006400u) - z;
        const half2 e = as_type<half2>(((u >> 12) & 0x000F000Fu) | 0x64006400u) - z;
        s0 = fma(float2(a), float2(xh[w][0]), s0);
        s1 = fma(float2(b), float2(xh[w][1]), s1);
        s0 = fma(float2(c), float2(xh[w][2]), s0);
        s1 = fma(float2(e), float2(xh[w][3]), s1);
      }
      acc[r] = fma(d, (s0.x + s0.y) + (s1.x + s1.y), acc[r]);
    }
  }
  for (uint r = 0; r < R; ++r) {
    acc[r] = simd_sum(acc[r]);
    if (lane == 0) part[sg][r] = acc[r];
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (sg != 0 || lane >= R) return;
  float v = 0;
  for (uint j = 0; j < S; ++j) v += part[j][lane];
  if (EPI == 0) ((device half*)y)[r0 + lane] = half(v);
  else if (EPI == 2) ((device float*)y)[r0 + lane] = v;
  else {  // SwiGLU: lane pairs (2i, 2i + 1)
    const float u = simd_shuffle_down(v, 1);
    if (lane % 2 == 0) ((device half*)y)[(r0 + lane) / 2] = half(v * sigmoid(v) * u);
  }
}
#define QGEMVK1(name, epi, r, s) template [[host_name(name)]] kernel void qgemv_k<epi, r, s>(device const uint4*, device const half*, \
    device const half*, device void*, constant Dims&, uint, uint, uint);
#define QGEMVK(r, s) QGEMVK1("qgemv_k_" #r "_" #s, 0, r, s) QGEMVK1("qgemv_k_swiglu_" #r "_" #s, 1, r, s)
QGEMVK(2, 8)

// ---------------------------------------------------------------- short convolution (decode)
// bcx = in_proj output [3H] = [B | C | x]; the state holds the last 6 gated inputs [6][H].
// y[c] = C[c] * sum_j w[c][j] * win[j], win = (state, B x); the state shifts by one.
kernel void short_conv(device const half* bcx [[buffer(0)]], device const half* w [[buffer(1)]], device half* state [[buffer(2)]],
                       device half* y [[buffer(3)]], constant Dims& p [[buffer(4)]], uint c [[thread_position_in_grid]]) {
  const uint H = p.H;
  if (c >= H) return;
  float win[KW];
  for (uint j = 0; j < KW - 1; ++j) win[j] = state[j * H + c];
  win[KW - 1] = float(bcx[c]) * float(bcx[2 * H + c]);
  float acc = 0;
  for (uint j = 0; j < KW; ++j) acc = fma(float(w[c * KW + j]), win[j], acc);
  y[c] = half(float(bcx[H + c]) * acc);
  for (uint j = 0; j < KW - 1; ++j) state[j * H + c] = half(win[j + 1]);
}

// Verify (M <= VMAX rows): the gated inputs go to gated [VMAX][H] and the state is left for
// conv_commit, which keeps only the accepted rows. Tree: row t's window runs along its ancestors.
kernel void short_conv_verify(device const half* bcx [[buffer(0)]], device const half* w [[buffer(1)]], device const half* state [[buffer(2)]],
                              device half* y [[buffer(3)]], constant Dims& p [[buffer(4)]], device half* gated [[buffer(5)]],
                              device const int* tr [[buffer(6)]], PF_PARAM, uint2 g [[thread_position_in_grid]],
                              uint2 tg [[threadgroup_position_in_grid]], uint2 ntg [[threadgroups_per_grid]], uint lt [[thread_index_in_threadgroup]],
                              uint2 tpg [[threads_per_threadgroup]]) {
  if (tg.y >= p.M) { prefetch(pf, pf_sink, p, (tg.y - p.M) * ntg.x + tg.x, lt, tpg.x); return; }
  // one thread per (channel c, row t): the window is row t, its parent, ... up to row 0 (depth 0),
  // then the state's newest inputs; the gated inputs are recomputed from bcx (B x).
  const uint H = p.H, c = g.x, t = g.y;
  if (c >= H || t >= p.M) return;
  auto gin = [&](uint r) { return float(bcx[size_t(r) * 3 * H + c]) * float(bcx[size_t(r) * 3 * H + 2 * H + c]); };
  gated[t * H + c] = half(gin(t));
  const uint dt = p.tree ? uint(tr[TR_DEPTH + t]) : t;
  float win[KW];  // oldest first, summed in that order as short_conv does (the same rounding as a decode step)
  int node = int(t);
  for (uint i = 0; i < KW; ++i) {  // i steps back from row t
    if (node >= 0) {
      win[KW - 1 - i] = gin(uint(node));
      node = p.tree ? tr[node] : node - 1;
    } else
      win[KW - 1 - i] = state[(KW - 2 - (i - dt - 1)) * H + c];
  }
  float acc = 0;
  for (uint j = 0; j < KW; ++j) acc = fma(float(w[c * KW + j]), win[j], acc);
  y[size_t(t) * H + c] = half(float(bcx[size_t(t) * 3 * H + H + c]) * acc);
}

// After a verify: state = the last 6 of (state, gated inputs kept), for every conv layer (grid y).
// n = Dims.M, or st[ST_KEPT] when queued; a tree path's rows come from st[ST_PATH + i].
kernel void conv_commit(device half* state [[buffer(0)]], device const half* gated [[buffer(1)]], constant Dims& p [[buffer(2)]],
                        ST_PARAM, uint2 g [[thread_position_in_grid]]) {
  const uint H = p.H, c = g.x, n = p.dyn ? uint(st[ST_KEPT]) : p.M;
  if (c >= H || n == 0) return;
  device half* sv = state + size_t(g.y) * (KW - 1) * H;
  device const half* gt = gated + size_t(g.y) * VMAX * H;
  half v[KW - 1];
  for (uint j = 0; j < KW - 1; ++j) {
    const uint i = j + n;  // index into (state[0 .. 6), gated[0 .. n))
    v[j] = i < KW - 1 ? sv[i * H + c] : gt[(p.tree ? uint(st[ST_PATH + i - (KW - 1)]) : i - (KW - 1)) * H + c];
  }
  for (uint j = 0; j < KW - 1; ++j) sv[j * H + c] = v[j];
}

// Prefill: one thread per (channel, block of 16 tokens); the window before the block is rebuilt
// from bcx (or the state, before token 0). The state is left for conv_state.
constant constexpr uint CB = 16;
kernel void short_conv_prefill(device const half* bcx [[buffer(0)]], device const half* w [[buffer(1)]], device const half* state [[buffer(2)]],
                               device half* y [[buffer(3)]], constant Dims& p [[buffer(4)]], uint2 g [[thread_position_in_grid]]) {
  const uint H = p.H, c = g.x, t0 = g.y * CB;
  if (c >= H || t0 >= p.M) return;
  float win[KW], wc[KW];
  for (uint j = 0; j < KW; ++j) wc[j] = w[c * KW + j];
  for (uint j = 0; j < KW - 1; ++j) {
    const int t = int(t0) - int(KW - 1) + int(j);
    win[j] = t >= 0 ? float(bcx[size_t(t) * 3 * H + c]) * float(bcx[size_t(t) * 3 * H + 2 * H + c]) : float(state[(KW - 1 + t) * H + c]);
  }
  for (uint t = t0; t < min(t0 + CB, p.M); ++t) {
    device const half* row = bcx + size_t(t) * 3 * H;
    win[KW - 1] = float(row[c]) * float(row[2 * H + c]);
    float acc = 0;
    for (uint j = 0; j < KW; ++j) acc = fma(wc[j], win[j], acc);
    y[size_t(t) * H + c] = half(float(row[H + c]) * acc);
    for (uint j = 0; j < KW - 1; ++j) win[j] = win[j + 1];
  }
}

// After a prefill of M tokens: state[j] = gated input of token M - 6 + j (from the old state if M < 6).
kernel void conv_state(device const half* bcx [[buffer(0)]], device half* state [[buffer(1)]], constant Dims& p [[buffer(2)]],
                       uint c [[thread_position_in_grid]]) {
  if (c >= p.H) return;
  float sv[KW - 1];
  for (uint j = 0; j < KW - 1; ++j) {
    const int t = int(p.M) - int(KW - 1) + int(j);
    sv[j] = t >= 0 ? float(bcx[size_t(t) * 3 * p.H + c]) * float(bcx[size_t(t) * 3 * p.H + 2 * p.H + c]) : float(state[(j + p.M) * p.H + c]);
  }
  for (uint j = 0; j < KW - 1; ++j) state[j * p.H + c] = half(sv[j]);
}

// ---------------------------------------------------------------- attention (decode)
// qkvg [Hq D | Hkv D | Hkv D | Hq] (q | k | v | gate). One threadgroup of D threads per
// head (Hq + 2 Hkv): q and k get RMSNorm over D and RoPE (rotate-half; the first rot
// frequency pairs rotate); q goes to Q, k and v into the cache at pos0.
kernel void qk_rope(device const half* qkvg [[buffer(0)]], device const half* qn [[buffer(1)]], device const half* kn [[buffer(2)]],
                    device half* Q [[buffer(3)]], device half* Kc [[buffer(4)]], device half* Vc [[buffer(5)]],
                    constant Dims& p [[buffer(6)]], device const int* tr [[buffer(7)]], ST_PARAM, PF_PARAM,
                    uint2 g [[threadgroup_position_in_grid]], uint2 ng [[threadgroups_per_grid]], uint d [[thread_index_in_threadgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  if (g.y >= p.M) { prefetch(pf, pf_sink, p, (g.y - p.M) * ng.x + g.x, d, AD); return; }
  threadgroup float red[32], buf[AD];
  // a tree verify's row m sits at position pos0 + depth (RoPE) but its K / V go to slot pos0 + m
  const uint D = AD, head = g.x, m = g.y, pos0 = pos0_of(p, st), slot = pos0 + m, pos = p.tree ? pos0 + uint(tr[TR_DEPTH + m]) : slot;
  qkvg += m * (p.Hq * D + 2 * p.Hkv * D + p.Hq);
  if (head >= p.Hq + p.Hkv) {  // v
    const uint hv = head - p.Hq - p.Hkv;
    Vc[(size_t(hv) * p.Lmax + slot) * D + d] = qkvg[(p.Hq + p.Hkv + hv) * D + d];
    return;
  }
  const bool is_q = head < p.Hq;
  const float v = qkvg[head * D + d];  // k heads follow the q heads
  const float inv = rsqrt(tg_sum(v * v, red, sg, lane, D / 32) / D + p.eps);
  const float xv = v * inv * float(is_q ? qn[d] : kn[d]);
  buf[d] = xv;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint i = d % (D / 2);
  float out = xv;
  if (i < p.rot) {
    const float ang = float(pos) * pow(p.theta, -2.0f * float(i) / float(D));
    const float c = cos(ang), s = sin(ang);
    out = d < D / 2 ? xv * c - buf[d + D / 2] * s : xv * c + buf[d - D / 2] * s;
  }
  // Q: [M][Hq][D], or for a verify grouped by kv head: [Hkv][QGS rows: 4 t + j][D] (attn_verify_sg's rows)
  const uint G4 = p.Hq / p.Hkv;
  if (is_q) Q[(p.verify ? size_t(head / G4) * QGS + m * G4 + head % G4 : size_t(m) * p.Hq + head) * D + d] = half(out);
  else Kc[(size_t(head - p.Hq) * p.Lmax + slot) * D + d] = half(out);
}

// One query token. Threadgroup = (split, kv head): 8 simdgroups walk the split's keys;
// lanes hold 4 dims of each of the 4 query heads of the kv head (one coalesced
// 256-byte row read per key), online softmax per head in log2 units. The simdgroups
// merge in threadgroup memory; then the split's (m, l, O) go to the partials, or with
// one split the gated output goes straight to O.
constant constexpr uint AT_S = 8, AT_G = 4, AT_KB = 8;

kernel void attn_dec(device const half* Q [[buffer(0)]], device const half* Kc [[buffer(1)]], device const half* Vc [[buffer(2)]],
                     device float* Op [[buffer(3)]], device float2* ML [[buffer(4)]], device const half* qkvg [[buffer(5)]],
                     device half* O [[buffer(6)]], constant Dims& p [[buffer(7)]], uint3 tg [[threadgroup_position_in_grid]],
                     uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]],
                     uint tid [[thread_index_in_threadgroup]]) {
  const uint split = tg.x, hk = tg.y, row = tg.z, Lk = p.pos0 + row + 1;  // rows > 0 (prefill): one split
  Q += row * p.Hq * AD, O += row * p.Hq * AD, qkvg += row * (p.Hq * AD + 2 * p.Hkv * AD + p.Hq);
  const float qscale = LOG2E * rsqrt(float(AD));
  float4 q[AT_G], o[AT_G];
  float m[AT_G], l[AT_G];
  for (uint j = 0; j < AT_G; ++j) {
    q[j] = float4(*(device const half4*)(Q + (hk * AT_G + j) * AD + lane * 4)) * qscale;
    o[j] = 0, m[j] = -INFINITY, l[j] = 0;
  }
  const uint k_min = p.window && Lk > p.window ? Lk - p.window : 0;
  const uint per = (Lk - k_min + p.nsplit - 1) / p.nsplit;
  const uint kb0 = min(k_min + split * per, Lk), kb1 = min(kb0 + per, Lk);
  const uint per_sg = (kb1 - kb0 + AT_S - 1) / AT_S;
  const uint s0 = min(kb0 + sg * per_sg, kb1), s1 = min(s0 + per_sg, kb1);
  device const half* kp = Kc + size_t(hk) * p.Lmax * AD + lane * 4;
  device const half* vp = Vc + size_t(hk) * p.Lmax * AD + lane * 4;
  for (uint kb = s0; kb < s1; kb += AT_KB) {
    float s[AT_KB][AT_G];
    for (uint i = 0; i < AT_KB; ++i) {
      const float4 kv = float4(*(device const half4*)(kp + size_t(kb + i) * AD));  // past s1: cache padding, masked
      for (uint j = 0; j < AT_G; ++j) s[i][j] = dot(q[j], kv);
    }
    for (uint i = 0; i < AT_KB; ++i)
      for (uint j = 0; j < AT_G; ++j) s[i][j] = kb + i < s1 ? simd_sum(s[i][j]) : -INFINITY;
    for (uint j = 0; j < AT_G; ++j) {
      float mx = m[j];
      for (uint i = 0; i < AT_KB; ++i) mx = max(mx, s[i][j]);
      const float alpha = exp2(m[j] - mx);
      m[j] = mx, l[j] *= alpha, o[j] *= alpha;
      for (uint i = 0; i < AT_KB; ++i) s[i][j] = exp2(s[i][j] - mx), l[j] += s[i][j];
    }
    for (uint i = 0; i < AT_KB; ++i) {
      const float4 vv = float4(*(device const half4*)(vp + size_t(kb + i) * AD));
      for (uint j = 0; j < AT_G; ++j) o[j] += s[i][j] * vv;
    }
  }
  threadgroup float tm[AT_S][AT_G], tl[AT_S][AT_G];
  threadgroup float4 to[AT_S][AT_G][AD / 4];
  if (lane == 0)
    for (uint j = 0; j < AT_G; ++j) tm[sg][j] = m[j], tl[sg][j] = l[j];
  for (uint j = 0; j < AT_G; ++j) to[sg][j][lane] = o[j];
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint idx = tid; idx < AT_G * AD; idx += AT_S * 32) {
    const uint j = idx / AD, d = idx % AD;
    float mm = -INFINITY;
    for (uint g = 0; g < AT_S; ++g) mm = max(mm, tm[g][j]);
    const float base = mm == -INFINITY ? 0.0f : mm;
    float den = 0, num = 0;
    for (uint g = 0; g < AT_S; ++g) {
      const float wg = exp2(tm[g][j] - base);
      den += wg * tl[g][j];
      num += wg * to[g][j][d / 4][d % 4];
    }
    const uint head = hk * AT_G + j;
    if (p.nsplit == 1) {
      O[head * AD + d] = half(num / den * sigmoid(float(qkvg[(p.Hq + 2 * p.Hkv) * AD + head])));
    } else {
      Op[(size_t(split) * p.Hq + head) * AD + d] = num;
      if (d == 0) ML[split * p.Hq + head] = float2(mm, den);
    }
  }
}

// O[head][d] = gate * sum_s 2^(m_s - m) Op_s / sum_s 2^(m_s - m) l_s. One simdgroup per head:
// lane l computes split l's weight (1 exp2/split) and merges dims 4l .. 4l + 3 via coalesced float4 loads.
kernel void attn_merge(device const float* Op [[buffer(0)]], device const float2* ML [[buffer(1)]], device const half* qkvg [[buffer(2)]],
                       device half* O [[buffer(3)]], constant Dims& p [[buffer(4)]], uint head [[threadgroup_position_in_grid]],
                       uint lane [[thread_index_in_simdgroup]]) {
  const float2 ml = lane < p.nsplit ? ML[lane * p.Hq + head] : float2(-INFINITY, 0.0f);
  const float mx = simd_max(ml.x);
  const bool ok = ml.x != -INFINITY;
  const float w = ok ? exp2(ml.x - mx) : 0.0f;
  const float den = simd_sum(w * ml.y);
  uint mask = uint(simd_vote::vote_t(simd_ballot(ok)));
  float4 num = 0;
  while (mask) {
    const uint s = ctz(mask);
    mask &= mask - 1;
    const float ws = simd_shuffle(w, s);
    num += ws * ((device const float4*)(Op + (size_t(s) * p.Hq + head) * AD))[lane];
  }
  const float gate = sigmoid(float(qkvg[(p.Hq + 2 * p.Hkv) * AD + head]));
  ((device half4*)(O + head * AD))[lane] = half4(num / den * gate);
}

// ---------------------------------------------------------------- greedy argmax
inline void best_of(thread float& best, thread int& idx, float ob, int oi) {
  if (ob > best || (ob == best && oi < idx)) best = ob, idx = oi;
}
inline void tg_argmax(thread float& best, thread int& idx, threadgroup float* bv, threadgroup int* bi, uint sg, uint lane, uint nsg) {
  for (uint o = 16; o > 0; o /= 2) best_of(best, idx, simd_shuffle_down(best, o), simd_shuffle_down(idx, o));
  if (lane == 0) bv[sg] = best, bi[sg] = idx;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  best = bv[0], idx = bi[0];
  for (uint i = 1; i < nsg; ++i) best_of(best, idx, bv[i], bi[i]);
}

// The best of p.K chunks of row r: -> tokens[pos0 + 1] (one row), or vout[r] (Dims.verify). 256 threads (8 simdgroups).
kernel void argmax_final(device const float2* part [[buffer(0)]], device int* out [[buffer(1)]], constant Dims& p [[buffer(2)]],
                         uint r [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float bv[8];
  threadgroup int bi[8];
  float best = -INFINITY;
  int idx = 0;
  part += r * p.K;
  for (uint i = t; i < p.K; i += 256u) best_of(best, idx, part[i].x, as_type<int>(part[i].y));
  for (uint o = 16u; o > 0u; o /= 2u) best_of(best, idx, simd_shuffle_down(best, o), simd_shuffle_down(idx, o));
  if (lane == 0u) bv[sg] = best, bi[sg] = idx;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t == 0u) {
    best = bv[0], idx = bi[0];
    for (uint i = 1u; i < 8u; ++i) best_of(best, idx, bv[i], bi[i]);
    out[p.verify ? r : p.pos0 + 1] = idx;
  }
}

// ---------------------------------------------------------------- exact greedy head from an int4 screen
// The fp16 tied head (128k x 2048) is 524 MB; its int4 copy "head" is 147 MB. Row r's exact
// logit is within E[r] ||x|| of its int4 logit lq[r] (E = head.err, from lfm.py). So:
//   head_lo     per 256 rows: the best lower bound lq - E ||x|| and the best int4 row (a verify: the head
//               GEMM's epilogue, per 32 rows)
//   head_bound  L = max(best lower bound, fp16 logit of the best int4 row): an attained
//               logit, so the exact argmax is at least L
//   head_rescore every row with lq + E ||x|| >= L, in fp16; each chunk's best to part
// then argmax_final. The result is the argmax of the fp16 logits.
constant constexpr uint HC = 256;  // rows per head chunk

inline float x_norm(device const half* x, uint K, threadgroup float* red, uint t, uint sg, uint lane, uint nt) {
  float s = 0;
  for (uint k = t; k < K; k += nt) s += float(x[k]) * float(x[k]);
  return sqrt(tg_sum(s, red, sg, lane, nt / 32));
}

// lo[chunk] = (best lower bound, best int4 logit, its row, ||x||)
// lo32 (sampling's seed, head_seed_k): the same for every 32 rows.
kernel void head_lo(device const float* lq [[buffer(0)]], device const half* E [[buffer(1)]], device const half* x [[buffer(2)]],
                    device float4* lo [[buffer(3)]], constant Dims& p [[buffer(4)]], device const float* xnorm [[buffer(5)]],
                    device float4* lo32 [[buffer(6)]],
                    uint2 gr [[threadgroup_position_in_grid]],
                    uint t [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float red[32], lb[32], bv[32];
  threadgroup int bi[32];
  const uint g = gr.x, nch = (p.N + HC - 1) / HC;  // row gr.y
  lq += gr.y * p.N, x += gr.y * p.K, lo += gr.y * nch;
  const float r = p.xn ? xnorm[gr.y] : x_norm(x, p.K, red, t, sg, lane, HC);
  const uint i = g * HC + t;
  const float l = i < p.N ? lq[i] : -INFINITY;
  const float b = simd_max(i < p.N ? l - float(E[i]) * r : -INFINITY);
  {
    float sb = l;
    int si = int(i);
    for (uint o = 16; o > 0; o /= 2) best_of(sb, si, simd_shuffle_down(sb, o), simd_shuffle_down(si, o));
    const uint n32 = (p.N + 31) / 32, c32 = g * (HC / 32) + sg;
    if (lane == 0 && c32 < n32) lo32[gr.y * n32 + c32] = float4(b, sb, as_type<float>(si), r);
  }
  if (p.nsplit == 32u) return;  // sampling only needs lo32: zero barriers, no lo write
  if (lane == 0) lb[sg] = b;
  float best = l;
  int idx = int(i);
  tg_argmax(best, idx, bv, bi, sg, lane, HC / 32);  // its barrier publishes lb
  if (t == 0) {
    float bl = lb[0];
    for (uint s = 1; s < HC / 32; ++s) bl = max(bl, lb[s]);
    lo[g] = float4(bl, best, as_type<float>(idx), r);
  }
}

// hb = (L, ||x||). One threadgroup of 256 (8 simdgroups).
kernel void head_bound(device const float4* lo [[buffer(0)]], device const half* x [[buffer(1)]], device const half* W [[buffer(2)]],
                       device float2* hb [[buffer(3)]], constant Dims& p [[buffer(4)]], uint r [[threadgroup_position_in_grid]],
                       uint t [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float red[8], bv[8], rd[8];
  threadgroup int bi[8];
  const uint C = p.nsplit ? p.nsplit : HC, nch = (p.N + C - 1) / C;
  lo += r * nch, x += r * p.K, hb += r;
  float L = -INFINITY, best = -INFINITY;
  int idx = 0;
  for (uint c = t; c < nch; c += 256u) {
    const float4 v = lo[c];
    L = max(L, v.x);
    best_of(best, idx, v.y, as_type<int>(v.z));
  }
  L = simd_max(L);
  for (uint o = 16u; o > 0u; o /= 2u) best_of(best, idx, simd_shuffle_down(best, o), simd_shuffle_down(idx, o));
  if (lane == 0u) red[sg] = L, bv[sg] = best, bi[sg] = idx;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  L = simd_max(lane < 8u ? red[lane] : -INFINITY);
  best = bv[0], idx = bi[0];
  for (uint s = 1u; s < 8u; ++s) best_of(best, idx, bv[s], bi[s]);
  float d = 0.0f;  // fp16 logit of the best int4 row (vectorized half4, 8 elements per thread)
  device const half* w = W + size_t(idx) * p.K;
  for (uint k = t * 8u; k < p.K; k += 2048u) {
    d += dot(float4(*(device const half4*)(w + k)), float4(*(device const half4*)(x + k))) +
         dot(float4(*(device const half4*)(w + k + 4u)), float4(*(device const half4*)(x + k + 4u)));
  }
  d = simd_sum(d);
  if (lane == 0u) rd[sg] = d;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t == 0u) {
    float tot = 0.0f;
    for (uint s = 0u; s < 8u; ++s) tot += rd[s];
    hb[0] = float2(max(L, tot), lo[0].w);
  }
}

// 1-simdgroup FP16 dot product W[row_id] . x (K multiple of 8, lane 0..31); shared across head_seed_k,
// head_rescore*, and topk_list so identical accumulation order holds everywhere (no 1-ULP codegen drift).
inline float fp16_dot(device const half* W, device const half* x, uint K, uint row_id, uint lane) {
  device const half* wp = W + size_t(row_id) * K;
  float acc = 0.0f;
  for (uint k = lane * 8u; k < K; k += 256u) {
    const float4 x0 = float4(*(device const half4*)(x + k)), x1 = float4(*(device const half4*)(x + k + 4u));
    acc += dot(float4(*(device const half4*)(wp + k)), x0) + dot(float4(*(device const half4*)(wp + k + 4u)), x1);
  }
  return simd_sum(acc);
}
inline float4 fp16_dot4(device const half* W, device const half* x, uint K, uint4 rows, uint lane) {
  device const half* w0 = W + size_t(rows.x) * K;
  device const half* w1 = W + size_t(rows.y) * K;
  device const half* w2 = W + size_t(rows.z) * K;
  device const half* w3 = W + size_t(rows.w) * K;
  float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;
  for (uint k = lane * 8u; k < K; k += 256u) {
    const float4 x0 = float4(*(device const half4*)(x + k)), x1 = float4(*(device const half4*)(x + k + 4u));
    a0 += dot(float4(*(device const half4*)(w0 + k)), x0) + dot(float4(*(device const half4*)(w0 + k + 4u)), x1);
    a1 += dot(float4(*(device const half4*)(w1 + k)), x0) + dot(float4(*(device const half4*)(w1 + k + 4u)), x1);
    a2 += dot(float4(*(device const half4*)(w2 + k)), x0) + dot(float4(*(device const half4*)(w2 + k + 4u)), x1);
    a3 += dot(float4(*(device const half4*)(w3 + k)), x0) + dot(float4(*(device const half4*)(w3 + k + 4u)), x1);
  }
  return float4(simd_sum(a0), simd_sum(a1), simd_sum(a2), simd_sum(a3));
}

// One threadgroup (8 simdgroups) per 256-row chunk per row: skips empty chunks, uses 1-row/SG fast path when n < 4
// (avoiding 4x redundant dot products on sparse chunks), and 4-row/SG batching when n >= 4. Grid (nch, rows).
kernel void head_rescore(device const float* lq [[buffer(0)]], device const half* E [[buffer(1)]], device const float2* hb [[buffer(2)]],
                         device const half* W [[buffer(3)]], device const half* x [[buffer(4)]], device float2* part [[buffer(5)]],
                         constant Dims& p [[buffer(6)]], uint2 gr [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float bv[8];
  threadgroup int bi[8];
  threadgroup uint list[HC + 4];
  threadgroup atomic_uint count;
  const uint g = gr.x, nch = (p.N + HC - 1) / HC;
  lq += size_t(gr.y) * p.N, x += size_t(gr.y) * p.K, part += size_t(gr.y) * nch;
  const float L = hb[gr.y].x, r = hb[gr.y].y;
  const uint i = g * HC + t;
  if (t == 0u) atomic_store_explicit(&count, 0u, memory_order_relaxed);
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (i < p.N && lq[i] + float(E[i]) * r >= L) list[atomic_fetch_add_explicit(&count, 1u, memory_order_relaxed)] = i;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint n = atomic_load_explicit(&count, memory_order_relaxed);
  if (n == 0u) {
    if (t == 0u) part[g] = float2(-INFINITY, as_type<float>(0));
    return;
  }
  float best = -INFINITY;
  int idx = 0;
  if (n < 4u) {
    if (sg < n) {
      const uint row_id = list[sg];
      best = fp16_dot(W, x, p.K, row_id, lane);
      idx = int(row_id);
    }
  } else {
    for (uint c = 4u * sg; c < n; c += 32u) {
      const uint4 rows = uint4(list[c], list[min(c + 1u, n - 1u)], list[min(c + 2u, n - 1u)], list[min(c + 3u, n - 1u)]);
      const float4 vs = fp16_dot4(W, x, p.K, rows, lane);
      best_of(best, idx, vs.x, int(rows.x));
      best_of(best, idx, vs.y, int(rows.y));
      best_of(best, idx, vs.z, int(rows.z));
      best_of(best, idx, vs.w, int(rows.w));
    }
  }
  if (lane == 0u) bv[sg] = best, bi[sg] = idx;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t == 0u) {
    best = bv[0], idx = bi[0];
    for (uint s = 1u; s < 8u; ++s) best_of(best, idx, bv[s], bi[s]);
    part[g] = float2(best, as_type<float>(idx));
  }
}

// ---------------------------------------------------------------- prefill GEMM on the tensor units
// Y[M][N] = X[M][K] W^T (int4 W, Q4_0 groups); M is padded to a multiple of TM by the host (rows past M are
// scratch), N may end in a partial tile. EPI 0: half out; 2: SwiGLU.
// Weights repacked (repack_q4): per row and group of 32, four words; word w holds the codes of
// k = 4w .. 4w + 3 (low nibbles first) and then 4w + 16 .. 4w + 19 - exactly the 8 weights a
// lane holds of a matmul2d right-input cooperative tensor (single simdgroup, K = 32): elements
// [4j, 4j + 4) are k = kb .. kb + 3 of column n_off + 8j, elements TN/2 + [4j, 4j + 4) the same
// at k + 16. So each simdgroup decodes its own weights straight into registers, one 4-byte load
// and one scale per column per group: no threadgroup memory, no barriers. Each simdgroup owns a
// TM x TN tile of Y; a threadgroup is SG simdgroups along M (they read the same weights).
template <uint TM, uint TN, uint SG, uint NG, int EPI>  // NG: groups of 32 per matmul2d call
kernel void qgemm_r(device const half* X [[buffer(0)]], device const uint* W [[buffer(1)]], device const half* S [[buffer(2)]],
                    device void* Y [[buffer(3)]], constant Dims& p [[buffer(4)]], uint2 tg [[threadgroup_position_in_grid]],
                    uint sg [[simdgroup_index_in_threadgroup]]) {
  constexpr uint KC = NG * G;
  const uint K = p.K, N = p.N, ng = K / G;
  const uint m0 = (tg.x * SG + sg) * TM, n0 = tg.y * TN;
  if (n0 >= N || m0 >= (p.M + TM - 1) / TM * TM) return;  // a tile of padding rows only (a short prompt): nothing to do
  constexpr auto desc = matmul2d_descriptor(TM, TN, KC, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<desc, execution_simdgroup> op;
  using XT = tensor<device half, extents<int32_t, KC, TM>, tensor_inline>;
  auto bT = op.template get_right_input_cooperative_tensor<half, half, float>();
  auto cT = op.template get_destination_cooperative_tensor<XT, decltype(bT), float>();
  for (uint16_t i = 0; i < cT.get_capacity(); ++i)
    if (cT.is_valid_element(i)) cT[i] = 0;
  const auto i0 = bT.get_multidimensional_index(uint16_t(0));
  const uint kw = uint(i0[0]) / 4, noff = uint(i0[1]);  // this lane's word in a group, its first column
  device const half* xb = X + size_t(m0) * K;
  for (uint g0 = 0; g0 < ng; g0 += NG) {
    XT tX((device half*)xb + g0 * G, extents<int32_t, KC, TM>(), array<int32_t, 2>{1, int32_t(K)});
    for (uint gl = 0; gl < NG; ++gl)
      for (uint j = 0; j < TN / 8; ++j) {
        const size_t n = min(n0 + noff + 8 * j, N - 1), gi = n * ng + g0 + gl;  // past N (last tile): a copy, not stored
        const uint v = W[gi * 4 + kw];
        const half d = S[gi];
        const half2 a = (as_type<half2>((v & 0x000F000Fu) | 0x64006400u) - 1032.0h) * d;          // k, k + 16
        const half2 b = (as_type<half2>(((v >> 4) & 0x000F000Fu) | 0x64006400u) - 1032.0h) * d;
        const half2 c = (as_type<half2>(((v >> 8) & 0x000F000Fu) | 0x64006400u) - 1032.0h) * d;
        const half2 e = (as_type<half2>(((v >> 12) & 0x000F000Fu) | 0x64006400u) - 1032.0h) * d;
        const uint e0 = TN * gl + 4 * j, e1 = e0 + TN / 2;  // elements: 16-wide k block, then column, then 4 k
        bT[e0] = a.x, bT[e0 + 1] = b.x, bT[e0 + 2] = c.x, bT[e0 + 3] = e.x;
        bT[e1] = a.y, bT[e1 + 1] = b.y, bT[e1 + 2] = c.y, bT[e1 + 3] = e.y;
      }
    op.run(tX, bT, cT);
  }
  if (EPI == 2) {  // SwiGLU: a lane holds 4 consecutive columns in consecutive elements, so (2i, 2i + 1) = (w1, w3) of output i
    for (uint16_t i = 0; i < cT.get_capacity(); i += 2) {
      if (!cT.is_valid_element(i)) continue;
      const auto ix = cT.get_multidimensional_index(i);
      const float a = cT[i];
      ((device half*)Y)[size_t(m0 + ix[1]) * (N / 2) + (n0 + ix[0]) / 2] = half(a * sigmoid(a) * cT[i + 1]);
    }
    return;
  }
  for (uint16_t i = 0; i < cT.get_capacity(); ++i) {
    if (!cT.is_valid_element(i)) continue;
    const auto ix = cT.get_multidimensional_index(i);
    if (n0 + ix[0] >= N) continue;
    ((device half*)Y)[size_t(m0 + ix[1]) * N + n0 + ix[0]] = half(cT[i]);
  }
}
#define QGEMMR(tm, tn, sg, ngc, epi, sfx) \
  template [[host_name("qgemm_r_" #tm "_" #tn "_" #sg "_" #ngc sfx)]] kernel void qgemm_r<tm, tn, sg, ngc, epi>(device const half*, \
      device const uint*, device const half*, device void*, constant Dims&, uint2, uint);
QGEMMR(64, 32, 4, 1, 0, "") QGEMMR(32, 32, 4, 2, 0, "") QGEMMR(64, 32, 4, 1, 2, "_swiglu") QGEMMR(32, 32, 4, 2, 2, "_swiglu")

// ---------------------------------------------------------------- prefill attention on the tensor units
// Flash attention for M query rows at positions pos0 .. (causal; sliding window if p.window).
// Threadgroup = (32 query rows, query head), 2 simdgroups. Per 32-key block: simdgroup s computes
// S = Q K^T for rows 16 s .. 16 s + 15 (matmul2d straight from Q and the K cache) into threadgroup
// memory; lane r of simdgroup 0 runs the online softmax of row r (log2 units, masks) and writes P
// and the row's rescale alpha; then simdgroup s rescales its half of O (64 of the 128 dims, in a
// cooperative tensor) and adds P V. The output gets 1 / l and the sigmoid gate.
constant constexpr uint FQ = 32, FK = 32;
kernel void attn_prefill(device const half* Q [[buffer(0)]], device const half* Kc [[buffer(1)]], device const half* Vc [[buffer(2)]],
                         device const half* qkvg [[buffer(3)]], device half* O [[buffer(4)]], constant Dims& p [[buffer(5)]],
                         uint2 tg [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float sS[FQ * FK];
  threadgroup half sP[FQ * FK];
  threadgroup float sA[FQ], sL[FQ];
  const uint q0 = tg.x * FQ, head = tg.y, hk = head / (p.Hq / p.Hkv), QS = p.Hq * AD;
  const float qscale = LOG2E * rsqrt(float(AD));
  using QT = tensor<device half, extents<int32_t, AD, FQ / 2>, tensor_inline>;
  using KT = tensor<device half, extents<int32_t, AD, FK>, tensor_inline>;
  using ST = tensor<threadgroup float, extents<int32_t, FK, FQ / 2>, tensor_inline>;
  using PT = tensor<threadgroup half, extents<int32_t, FK, FQ>, tensor_inline>;
  using VT = tensor<device half, extents<int32_t, AD / 2, FK>, tensor_inline>;
  constexpr auto dqk = matmul2d_descriptor(FQ / 2, FK, AD, false, true, false, matmul2d_descriptor::mode::multiply);
  constexpr auto dpv = matmul2d_descriptor(FQ, AD / 2, FK, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<dqk, execution_simdgroup> qk;
  matmul2d<dpv, execution_simdgroup> pv;
  QT tQ((device half*)Q + size_t(q0 + 16 * sg) * QS + head * AD, extents<int32_t, AD, FQ / 2>(), array<int32_t, 2>{1, int32_t(QS)});
  auto cO = pv.template get_destination_cooperative_tensor<PT, VT, float>();
  for (uint16_t i = 0; i < cO.get_capacity(); ++i)
    if (cO.is_valid_element(i)) cO[i] = 0;
  float m_r = -INFINITY, l_r = 0;  // lane r of simdgroup 0: row r's running max and sum
  const uint qlast = p.pos0 + q0 + FQ - 1;  // the block's last query position
  const uint kmin = p.window && p.pos0 + q0 + 1 > p.window ? (p.pos0 + q0 + 1 - p.window) / FK * FK : 0;
  device const half* kb = Kc + size_t(hk) * p.Lmax * AD;
  device const half* vb = Vc + size_t(hk) * p.Lmax * AD;
  for (uint k0 = kmin; k0 <= qlast; k0 += FK) {
    {
      KT tK((device half*)kb + size_t(k0) * AD, extents<int32_t, AD, FK>(), array<int32_t, 2>{1, int32_t(AD)});
      ST tS(sS + 16 * sg * FK, extents<int32_t, FK, FQ / 2>());
      qk.run(tQ, tK, tS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
      const uint qpos = p.pos0 + q0 + lane;
      float mx = m_r, sc[FK];
      for (uint j = 0; j < FK; ++j) {
        const uint kp = k0 + j;
        const bool ok = kp <= qpos && (!p.window || kp + p.window > qpos);
        sc[j] = ok ? sS[lane * FK + j] * qscale : -INFINITY;
        mx = max(mx, sc[j]);
      }
      const float base = mx == -INFINITY ? 0.0f : mx, alpha = exp2(m_r - base);
      float sum = 0;
      for (uint j = 0; j < FK; ++j) {
        const float e = exp2(sc[j] - base);
        sum += e;
        sP[lane * FK + j] = half(e);
      }
      l_r = l_r * alpha + sum, m_r = mx;
      sA[lane] = alpha;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint16_t i = 0; i < cO.get_capacity(); ++i)
      if (cO.is_valid_element(i)) cO[i] *= sA[cO.get_multidimensional_index(i)[1]];
    PT tP(sP, extents<int32_t, FK, FQ>());
    VT tV((device half*)vb + size_t(k0) * AD + sg * (AD / 2), extents<int32_t, AD / 2, FK>(), array<int32_t, 2>{1, int32_t(AD)});
    pv.run(tP, tV, cO);
    threadgroup_barrier(mem_flags::mem_threadgroup);  // sS / sP are rewritten by the next block
  }
  if (sg == 0) sL[lane] = l_r;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint gs = p.Hq * AD + 2 * p.Hkv * AD + p.Hq;
  for (uint16_t i = 0; i < cO.get_capacity(); ++i) {
    if (!cO.is_valid_element(i)) continue;
    const auto ix = cO.get_multidimensional_index(i);  // (dim within this half, row)
    const uint r = ix[1], q = q0 + r;
    if (q >= p.M) continue;
    const float gate = sigmoid(float(qkvg[size_t(q) * gs + (p.Hq + 2 * p.Hkv) * AD + head]));
    O[size_t(q) * QS + head * AD + sg * (AD / 2) + ix[0]] = half(cO[i] / sL[r] * gate);
  }
}

constant constexpr uint CG = 16;  // DFlash2 conv group size
// kc row layout (lfm.py's conv_layout tile8): per 32-column tile t, groups 8 t .. 8 t + 7 x [side 0 tap 0, side 0 tap 1,
// side 1 tap 0, side 1 tap 1]
inline uint kc_at(uint grp, uint side, uint tap) { return (grp / 8) * 32 + (side * 2 + tap) * 8 + grp % 8; }

// ---------------------------------------------------------------- verify GEMM, split K
// M <= 16 rows (a verify): a threadgroup owns one 16 x 32 tile of Y; its SGK simdgroups take every
// SGK-th chunk of NG groups along K (weights decoded into registers, as qgemm_r), and the partial
// tiles are summed in threadgroup memory. Grid: N / 32 threadgroups. EPI 0: half; 1: float; 2: SwiGLU; 3: the
// head screen (below); 4: a DFlash2 conv projection and the input-side conv (below). TM = 32 / 64 (grid x: row tiles): a short prompt's or a long verify's rows.
// TN columns per threadgroup (32 x TN / 32 tiles of the tile-major layout) in one matmul2d: a lane's
// columns noff + 8 j, j < TN / 8, fall in tile j / 4 (word j % 4 of that tile's lane chunk). Wider TN
// reads each X chunk from L2 once for more columns.
template <uint SGK, uint NG, int EPI, uint TN = 32, uint TM = 16>
kernel void qgemm_vk(device const half* X [[buffer(0)]], device const uint4* W [[buffer(1)]],
                     device void* Y [[buffer(2)]], constant Dims& p [[buffer(3)]], device const half* E [[buffer(4)]],
                     device const float* xnr [[buffer(5)]], device float4* lo [[buffer(6)]], uint2 tg [[threadgroup_position_in_grid]],
                     uint sg [[simdgroup_index_in_threadgroup]], uint t [[thread_index_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]]) {
  constexpr uint KC = NG * G, NT = TN / 32;
  threadgroup float part[SGK][TM * TN];
  const uint K = p.K, N = p.N, ng = K / G, ntile = (N + 31) / 32, n0 = tg.y * TN, m0 = tg.x * TM;  // rows m0 .. (grid x: row tiles)
  X += size_t(m0) * K;
  constexpr auto desc = matmul2d_descriptor(TM, TN, KC, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<desc, execution_simdgroup> op;
  using XT = tensor<device half, extents<int32_t, KC, TM>, tensor_inline>;
  auto bT = op.template get_right_input_cooperative_tensor<half, half, float>();
  auto cT = op.template get_destination_cooperative_tensor<XT, decltype(bT), float>();
  for (uint16_t i = 0; i < cT.get_capacity(); ++i)
    if (cT.is_valid_element(i)) cT[i] = 0;
  const auto i0 = bT.get_multidimensional_index(uint16_t(0));
  const uint noff = uint(i0[1]);
  static_assert(NG == 2, "interleaved wt+st layout requires NG == 2");
  const uint ng2 = ng / 2;
  for (uint g0 = sg * NG; g0 < ng; g0 += SGK * NG) {
    XT tX((device half*)X + g0 * G, extents<int32_t, KC, TM>(), array<int32_t, 2>{1, int32_t(K)});
    const uint gp = g0 / 2;
    uint4 wv[NT][2];
    half2 d2v[NT];
    for (uint u = 0; u < NT; ++u) {
      const size_t base = (size_t(min(tg.y * NT + u, ntile - 1)) * ng2 + gp) * 72;  // 72 uint4 = 1152 B
      wv[u][0] = W[base + lane];
      wv[u][1] = W[base + 32 + lane];
      d2v[u] = ((device const half2*)(W + base + 64))[lane];
    }
    for (uint j = 0; j < TN / 8; ++j) {
      const half2 ds = as_type<half2>(simd_shuffle(as_type<uint>(d2v[j / 4]), noff + 8 * (j % 4)));
      for (uint gl = 0; gl < 2; ++gl) {
        const uint v = wv[j / 4][gl][j % 4];
        const half d = gl ? ds.y : ds.x;
        constexpr half z = 1032.0h;  // 1024 + the code's zero
        const half2 a = (as_type<half2>((v & 0x000F000Fu) | 0x64006400u) - z) * d;
        const half2 b = (as_type<half2>(((v >> 4) & 0x000F000Fu) | 0x64006400u) - z) * d;
        const half2 c = (as_type<half2>(((v >> 8) & 0x000F000Fu) | 0x64006400u) - z) * d;
        const half2 e = (as_type<half2>(((v >> 12) & 0x000F000Fu) | 0x64006400u) - z) * d;
        const uint e0 = TN * gl + 4 * j, e1 = e0 + TN / 2;
        bT[e0] = a.x, bT[e0 + 1] = b.x, bT[e0 + 2] = c.x, bT[e0 + 3] = e.x;
        bT[e1] = a.y, bT[e1 + 1] = b.y, bT[e1 + 2] = c.y, bT[e1 + 3] = e.y;
      }
    }
    op.run(tX, bT, cT);
  }
  for (uint16_t i = 0; i < cT.get_capacity(); ++i)
    if (cT.is_valid_element(i)) {
      const auto ix = cT.get_multidimensional_index(i);
      part[sg][ix[1] * TN + ix[0]] = cT[i];
    }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint i = t; i < TM * TN; i += SGK * 32) {
    if (EPI == 3) {  // the head screen (TN = 32: a simdgroup's lanes are one row's 32 columns): the logits, and per tile
      static_assert(EPI != 3 || TN == 32, "head epilogue: 32-column tiles");  // (best lower bound, best logit, its
      const uint r = m0 + i / TN, col = n0 + i % TN;                          // column, ||x||) for head_bound, as head_lo
      float v = 0;
      for (uint s = 0; s < SGK; ++s) v += part[s][i];
      const bool ok = r < p.M && col < N;
      if (ok) ((device float*)Y)[size_t(r) * N + col] = v;
      const float xr = xnr[min(r, p.M - 1)];
      const float bl = simd_max(ok ? v - float(E[min(col, N - 1)]) * xr : -INFINITY), bv = simd_max(ok ? v : -INFINITY);
      const int bi = simd_min(ok && v == bv ? int(col) : INT_MAX);
      if (i % TN == 0 && r < p.M) lo[size_t(r) * ((N + 31) / 32) + col / 32] = float4(bl, bv, as_type<float>(bi), xr);
      continue;
    }
    if (EPI == 4) {  // DFlash2 conv projection (TN = 32: groups 8 tile .. + 7, see kc_at): kc to Y, the tile sums kept
      float v = 0;
      for (uint s = 0; s < SGK; ++s) v += part[s][i];
      part[0][i] = v;
      if (m0 + i / TN < p.M) ((device half*)Y)[size_t(m0 + i / TN) * N + n0 + i % TN] = half(v);
      continue;
    }
    if (m0 + i / TN >= p.M) continue;
    float v = 0;
    for (uint s = 0; s < SGK; ++s) v += part[s][i];
    const uint r = m0 + i / TN, c = i % TN;
    if (n0 + c >= N) continue;
    if (EPI == 2) {
      const float w = simd_shuffle_down(v, 1);  // (c, c + 1) are neighbouring lanes
      if (c % 2 == 0) ((device half*)Y)[size_t(r) * (N / 2) + (n0 + c) / 2] = half(v * sigmoid(v) * w);
    } else if (EPI == 5) {  // fused drafter lm_head (cols < tapN -> fp32 Y) + sel_h (cols >= tapN -> fp16 lo)
      if (n0 + c < p.tapN) ((device float*)Y)[size_t(r) * p.tapN + n0 + c] = v;
      else ((device half*)lo)[size_t(r) * (N - p.tapN) + (n0 + c - p.tapN)] = half(v);
    } else if (EPI == 1) ((device float*)Y)[size_t(r) * N + n0 + c] = v;
    else ((device half*)Y)[size_t(r) * N + n0 + c] = half(v);
  }
  if (EPI == 4) {  // ... then the input-side conv of this tile's 128 channels: xc (buffer 6) = conv(X), base (buffer 4)
    static_assert(EPI != 4 || (TN == 32 && TM == 16), "conv epilogue: 16 x 32 tiles");
    threadgroup_barrier(mem_flags::mem_threadgroup);
    device half* xc = (device half*)lo;
    for (uint i = t; i < p.M * 128; i += SGK * 32) {
      const uint r = i / 128, ch = tg.y * 128 + i % 128, gl = (i % 128) / CG;
      const float c0 = float(E[ch]) + part[0][r * 32 + gl], c1 = float(E[p.H + ch]) + part[0][r * 32 + 8 + gl];
      float v = c0 * float(X[size_t(r) * K + ch]);
      if (r > 0) v += c1 * float(X[size_t(r - 1) * K + ch]);
      xc[size_t(r) * K + ch] = half(v);
    }
  }
}
// fp16 weights (an fp16 target): as qgemm_vk with the weights [N][K] read by the tensor
// op itself. A threadgroup owns TM x TN of Y (grid x: row tiles); its SGK simdgroups take every SGK-th chunk of KC
// along K, the partial tiles summed in threadgroup memory. EPI 0: half; 1: float (the full lm_head of a sampled
// verify, head_full_k); 2: SwiGLU.
template <uint SGK, uint KC, uint TN, int EPI, uint TM = 16>
kernel void hgemm_vk(device const half* X [[buffer(0)]], device const half* W [[buffer(1)]], device void* Y [[buffer(2)]],
                     constant Dims& p [[buffer(3)]], uint2 tg [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]],
                     uint t [[thread_index_in_threadgroup]]) {
  constexpr uint PS = SGK * TM * TN * 4 <= 32768 ? SGK : SGK / 2;  // partial tiles kept (past 32 KB: two passes)
  threadgroup float part[PS][TM * TN];
  const uint K = p.K, N = p.N, n0 = min(tg.y * TN, N - TN), m0 = tg.x * TM;  // (a last partial tile overlaps the one
  X += size_t(m0) * K;                                                           // before: same values written twice)
  constexpr auto desc = matmul2d_descriptor(TM, TN, KC, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<desc, execution_simdgroup> op;
  using XT = tensor<device half, extents<int32_t, KC, TM>, tensor_inline>;
  using WT = tensor<device half, extents<int32_t, KC, TN>, tensor_inline>;
  auto cT = op.template get_destination_cooperative_tensor<XT, WT, float>();
  for (uint16_t i = 0; i < cT.get_capacity(); ++i)
    if (cT.is_valid_element(i)) cT[i] = 0;
  for (uint k0 = sg * KC; k0 < K; k0 += SGK * KC) {
    XT tX((device half*)X + k0, extents<int32_t, KC, TM>(), array<int32_t, 2>{1, int32_t(K)});
    WT tW((device half*)W + size_t(n0) * K + k0, extents<int32_t, KC, TN>(), array<int32_t, 2>{1, int32_t(K)});
    op.run(tX, tW, cT);
  }
  if (sg >= PS)
    for (uint16_t i = 0; i < cT.get_capacity(); ++i)
      if (cT.is_valid_element(i)) {
        const auto ix = cT.get_multidimensional_index(i);
        part[sg - PS][ix[1] * TN + ix[0]] = cT[i];
      }
  if (PS < SGK) threadgroup_barrier(mem_flags::mem_threadgroup);
  if (sg < PS)
    for (uint16_t i = 0; i < cT.get_capacity(); ++i)
      if (cT.is_valid_element(i)) {
        const auto ix = cT.get_multidimensional_index(i);
        part[sg][ix[1] * TN + ix[0]] = (PS < SGK ? part[sg][ix[1] * TN + ix[0]] : 0.0f) + cT[i];
      }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  for (uint i = t; i < TM * TN; i += SGK * 32) {
    if (m0 + i / TN >= p.M) continue;
    float v = 0;
    for (uint s = 0; s < PS; ++s) v += part[s][i];
    const uint r = m0 + i / TN, c = i % TN;
    if (EPI == 2) {
      const float w = simd_shuffle_down(v, 1);
      if (c % 2 == 0) ((device half*)Y)[size_t(r) * (N / 2) + (n0 + c) / 2] = half(v * sigmoid(v) * w);
    } else if (EPI == 1) ((device float*)Y)[size_t(r) * N + n0 + c] = v;
    else ((device half*)Y)[size_t(r) * N + n0 + c] = half(v);
  }
}
#define HGEMMVK1(sgk, kc, tn, epi, sfx) \
  template [[host_name("hgemm_vk_" #sgk "_" #kc "_" #tn sfx)]] kernel void hgemm_vk<sgk, kc, tn, epi>(device const half*, \
      device const half*, device void*, constant Dims&, uint2, uint, uint);
HGEMMVK1(16, 32, 32, 1, "_f32")  // a sampled verify's full head: the fp16 embedding, float logits
#define QGEMMVK1(sgk, ngc, tn, epi, sfx) \
  template [[host_name("qgemm_vk_" #sgk "_" #ngc "_" #tn sfx)]] kernel void qgemm_vk<sgk, ngc, epi, tn>(device const half*, \
      device const uint4*, device void*, constant Dims&, device const half*, device const float*, device float4*, \
      uint2, uint, uint, uint);
#define QGEMMVKM(sgk, ngc, tm, epi, sfx) \
  template [[host_name("qgemm_vk_" #sgk "_" #ngc "_m" #tm sfx)]] kernel void qgemm_vk<sgk, ngc, epi, 32, tm>(device const half*, \
      device const uint4*, device void*, constant Dims&, device const half*, device const float*, device float4*, \
      uint2, uint, uint, uint);
#define QGEMMVKM2(sgk, ngc, tm) QGEMMVKM(sgk, ngc, tm, 0, "") QGEMMVKM(sgk, ngc, tm, 2, "_swiglu")
#define QGEMMVK(sgk, ngc, tn) QGEMMVK1(sgk, ngc, tn, 0, "") QGEMMVK1(sgk, ngc, tn, 1, "_f32") QGEMMVK1(sgk, ngc, tn, 2, "_swiglu")
QGEMMVK(8, 2, 32) QGEMMVK(4, 2, 32) QGEMMVK1(4, 2, 32, 3, "_head")                   // a verify (the head: N > 8192)
QGEMMVK1(8, 2, 32, 4, "_conv")                                                        // DFlash2 conv projection + input-side conv
QGEMMVK1(4, 2, 32, 5, "_lmsel")                                                       // DFlash2 fused lm_head + sel_h
QGEMMVKM2(8, 2, 32) QGEMMVKM2(4, 2, 32) QGEMMVKM2(4, 2, 64)                           // a short prompt
QGEMMVKM(4, 2, 32, 1, "_f32") QGEMMVKM(4, 2, 32, 3, "_head")                         // a verify of 17 .. 32 rows: the head

// ---------------------------------------------------------------- verify attention (tensor units)
// The M rows of a verify (or the drafter's block) at positions pos0 ..: per kv head the 4 query heads x M tokens
// (grouped by qk_rope: row 4 t + j). Grid (splits, Hkv); split s takes keys [k0 + s KS, ...), KS a multiple of 32,
// k0 the window start. Masks: keys before pos0 by the sliding window at the row's position; the block's own keys:
// its ancestors - a chain's earlier rows, a tree's path - or all of them for the drafter. The split's (O, m, l) go
// to Op (fp16) / ML; attn_merge_v combines the splits (one split: the attention writes the output itself).
inline uint vkeys_end(constant Dims& p, uint pos0) { return pos0 + p.M; }
inline uint vkeys_begin(constant Dims& p, uint pos0) {  // the window start of row 0 (the earliest row)
  return p.window && pos0 + 1 > p.window ? (pos0 + 1 - p.window) / 32 * 32 : 0;
}

// Verify attention without threadgroup barriers: each simdgroup owns 16 of the (4 heads x M tokens) query
// rows of its kv head and walks the split's keys alone: S = Q K^T (16 x 32) into its own threadgroup
// slice, the online softmax of its 16 rows (2 lanes per row, 16 keys each), P V into its 16 x 128 output
// (cooperative tensor). NSG simdgroups (16 NSG rows: M <= 4 NSG).
template <uint NSG>
kernel void attn_verify_sg(device const half* Q [[buffer(0)]], device half* Kc [[buffer(1)]], device half* Vc [[buffer(2)]],
                           device half* Op [[buffer(3)]], device float2* ML [[buffer(4)]], constant Dims& p [[buffer(5)]],
                           device const int* tr [[buffer(6)]], device const half* qkvg [[buffer(7)]], device half* O [[buffer(8)]],
                           ST_PARAM, PF_PARAM, uint2 tg [[threadgroup_position_in_grid]],
                           uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]],
                           uint t [[thread_index_in_threadgroup]]) {
  constexpr uint SR = 16;
  if (tg.x >= p.nsplit) { prefetch(pf, pf_sink, p, (tg.x - p.nsplit) * p.Hkv + tg.y, t, 32 * NSG); return; }
  threadgroup float sS[NSG][SR * 32];
  threadgroup half sP[NSG][SR * 32];
  threadgroup float sA[NSG][SR];
  const uint split = tg.x, hk = tg.y, pos0 = pos0_of(p, st), G4 = p.Hq / p.Hkv, rows = G4 * p.M, r0 = sg * SR;
  if (r0 >= rows) return;
  const uint kb = vkeys_begin(p, pos0), ke = vkeys_end(p, pos0);
  const uint KS = ((ke - kb + p.nsplit - 1) / p.nsplit + 31) / 32 * 32;
  const uint s0 = kb + split * KS, s1 = min(s0 + KS, ke);
  // lane pair (2 rr, 2 rr + 1) handles row r0 + rr, keys j = half * 16 .. + 15
  const uint rr = lane / 2, hf = lane % 2, r = r0 + rr;
  if (s0 >= s1 && p.nsplit > 1) {
    const size_t base = (size_t(split) * p.Hkv + hk) * QGS;
    if (hf == 0) ML[base + r] = float2(-INFINITY, 0.0f);
    return;
  }
  const float qscale = LOG2E * rsqrt(float(AD));
  using QT = tensor<device half, extents<int32_t, AD, SR>, tensor_inline>;
  using KT = tensor<device half, extents<int32_t, AD, 32>, tensor_inline>;
  using ST = tensor<threadgroup float, extents<int32_t, 32, SR>, tensor_inline>;
  using PT = tensor<threadgroup half, extents<int32_t, 32, SR>, tensor_inline>;
  using VT = tensor<device half, extents<int32_t, AD / 2, 32>, tensor_inline>;  // P V in two halves of the head dims
                                                                                 // (registers: the V operand + O fit, no spill)
  constexpr auto dqk = matmul2d_descriptor(SR, 32, AD, false, true, false, matmul2d_descriptor::mode::multiply);
  constexpr auto dpv = matmul2d_descriptor(SR, AD / 2, 32, false, false, false, matmul2d_descriptor::mode::multiply_accumulate);
  matmul2d<dqk, execution_simdgroup> qk;
  matmul2d<dpv, execution_simdgroup> pv;
  QT tQd((device half*)Q + (size_t(hk) * QGS + r0) * AD, extents<int32_t, AD, SR>(), array<int32_t, 2>{1, int32_t(AD)});
  auto cO = pv.template get_destination_cooperative_tensor<PT, VT, float>();  // dims 0 .. AD / 2 - 1
  auto cO2 = pv.template get_destination_cooperative_tensor<PT, VT, float>();  // dims AD / 2 ..
  for (uint16_t i = 0; i < cO.get_capacity(); ++i)
    if (cO.is_valid_element(i)) cO[i] = 0, cO2[i] = 0;
  const uint tok = min(r / G4, p.M - 1), dep = p.tree ? uint(tr[TR_DEPTH + tok]) : tok;
  const uint anc = p.draft ? 0xFFFFFFFFu : p.tree ? uint(tr[TR_ANC + tok]) : (2u << tok) - 1, qpos = pos0 + dep;
  float m_r = -INFINITY, l_r = 0;
  device const half* kbase = Kc + size_t(hk) * p.Lmax * AD;
  device const half* vbase = Vc + size_t(hk) * p.Lmax * AD;
  for (uint k0 = s0; k0 < s1; k0 += 32) {
    {
      KT tK((device half*)kbase + size_t(k0) * AD, extents<int32_t, AD, 32>(), array<int32_t, 2>{1, int32_t(AD)});
      ST tS(sS[sg], extents<int32_t, 32, SR>());
      qk.run(tQd, tK, tS);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    const bool full_block = r < rows && k0 + 32 <= pos0 && k0 + 32 <= s1 && (!p.window || k0 + p.window > qpos);
    threadgroup const float4* sS4 = (threadgroup const float4*)(sS[sg] + rr * 32 + hf * 16);
    float4 sc[4];
    float mx = -INFINITY;
    if (full_block) {
      for (uint q = 0; q < 4; ++q) {
        sc[q] = sS4[q] * qscale;
        mx = max(mx, max(max(sc[q].x, sc[q].y), max(sc[q].z, sc[q].w)));
      }
    } else {
      for (uint q = 0; q < 4; ++q) {
        const float4 sv = sS4[q] * qscale;
        float4 v;
        for (uint b = 0; b < 4; ++b) {
          const uint kk = hf * 16 + q * 4 + b, kp = k0 + kk;
          const bool ok = r < rows && kp < s1 && (kp < pos0 ? (!p.window || kp + p.window > qpos) : bool(anc >> (kp - pos0) & 1));
          v[b] = ok ? sv[b] : -INFINITY;
        }
        sc[q] = v;
        mx = max(mx, max(max(v.x, v.y), max(v.z, v.w)));
      }
    }
    mx = max(mx, simd_shuffle_xor(mx, 1));
    const float m_new = max(m_r, mx), base = m_new == -INFINITY ? 0.0f : m_new, alpha = exp2(m_r - base);
    threadgroup half4* sP4 = (threadgroup half4*)(sP[sg] + rr * 32 + hf * 16);
    float4 sum4 = 0;
    for (uint q = 0; q < 4; ++q) {
      const float4 e = exp2(sc[q] - base);
      sum4 += e;
      sP4[q] = half4(e);
    }
    float sum = (sum4.x + sum4.y) + (sum4.z + sum4.w);
    sum += simd_shuffle_xor(sum, 1);
    l_r = l_r * alpha + sum, m_r = m_new;
    if (hf == 0) sA[sg][rr] = alpha;
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if (!simd_all(alpha == 1.0f)) {
      for (uint16_t i = 0; i < cO.get_capacity(); ++i)
        if (cO.is_valid_element(i)) {
          const float a = sA[sg][cO.get_multidimensional_index(i)[1]];
          cO[i] *= a, cO2[i] *= a;
        }
    }
    PT tP(sP[sg], extents<int32_t, 32, SR>());
    VT tV((device half*)vbase + size_t(k0) * AD, extents<int32_t, AD / 2, 32>(), array<int32_t, 2>{1, int32_t(AD)});
    pv.run(tP, tV, cO);
    VT tV2((device half*)vbase + size_t(k0) * AD + AD / 2, extents<int32_t, AD / 2, 32>(), array<int32_t, 2>{1, int32_t(AD)});
    pv.run(tP, tV2, cO2);
  }
  if (p.nsplit == 1) {  // one split: the output itself, as attn_merge_v writes it (1 / l, the gate)
    simdgroup_barrier(mem_flags::mem_threadgroup);
    if (hf == 0) sA[sg][rr] = l_r;
    simdgroup_barrier(mem_flags::mem_threadgroup);
    const uint gofs = (p.Hq + 2 * p.Hkv) * AD, gs = p.Hq * AD + 2 * p.Hkv * AD + p.Hq;
    // Rows past `rows` (the last simdgroup's padding: tokens M .. M + 3) are written too, into att's unused rows
    // (R >= 256 tokens; the next matmul's outputs for them are dropped): a row test here kept the loop from
    // unrolling, and cO (both halves) then lived on the stack for the whole kernel (288 B).
#pragma clang loop unroll(full)
    for (uint16_t i = 0; i < cO.get_capacity(); ++i) {
      const auto ix = cO.get_multidimensional_index(i);
      const uint row = r0 + ix[1], tk = row / G4, head = hk * G4 + row % G4;
      if (cO.is_valid_element(i)) {
        const float gate = p.draft ? 1.0f : sigmoid(float(qkvg[size_t(tk) * gs + gofs + head]));
        O[(size_t(tk) * p.Hq + head) * AD + ix[0]] = half(cO[i] / sA[sg][ix[1]] * gate);
        O[(size_t(tk) * p.Hq + head) * AD + AD / 2 + ix[0]] = half(cO2[i] / sA[sg][ix[1]] * gate);
      }
    }
    return;
  }
  const size_t base = (size_t(split) * p.Hkv + hk) * QGS;
  if (hf == 0) ML[base + r] = float2(m_r, l_r);
#pragma clang loop unroll(full)
  for (uint16_t i = 0; i < cO.get_capacity(); ++i) {
    const auto ix = cO.get_multidimensional_index(i);
    if (cO.is_valid_element(i)) {
      Op[(base + r0 + ix[1]) * AD + ix[0]] = half(cO[i]);
      Op[(base + r0 + ix[1]) * AD + AD / 2 + ix[0]] = half(cO2[i]);
    }
  }
}

#define ATTNVSG(name, nsg) template [[host_name(name)]] kernel void attn_verify_sg<nsg>(device const half*, device half*, \
    device half*, device half*, device float2*, constant Dims&, device const int*, device const half*, device half*, \
    ST_PARAM_T, PF_PARAM_T, uint2, uint, uint, uint);
ATTNVSG("attn_verify_sg", 4) ATTNVSG("attn_verify_sg8", 8)

// O[t][head][d] = gate * merge of the splits' (O, m, l) for row (t, head). 4 rows per 128-thread TG
// (1 simdgroup per row: 1 exp2/split via simd_shuffle, coalesced half4 Op loads, zero TG mem/barriers).
// Dims.draft: no gate.
kernel void attn_merge_v(device const half* Op [[buffer(0)]], device const float2* ML [[buffer(1)]], device const half* qkvg [[buffer(2)]],
                         device half* O [[buffer(3)]], constant Dims& p [[buffer(4)]], PF_PARAM, uint tg [[threadgroup_position_in_grid]],
                         uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]],
                         uint tid [[thread_index_in_threadgroup]]) {
  const uint n_rows = p.M * p.Hq, row_tgs = (n_rows + 3) / 4;
  if (tg >= row_tgs) { prefetch(pf, pf_sink, p, tg - row_tgs, tid, 128); return; }
  const uint i = tg * 4 + sg;
  if (i >= n_rows) return;
  const uint G4 = p.Hq / p.Hkv, t = i / p.Hq, head = i % p.Hq, hk = head / G4, r = t * G4 + head % G4;
  const float2 ml = lane < p.nsplit ? ML[(lane * p.Hkv + hk) * QGS + r] : float2(-INFINITY, 0.0f);
  const float mx = simd_max(ml.x);
  const bool ok = ml.x != -INFINITY;
  const float w = ok ? exp2(ml.x - mx) : 0.0f;
  const float den = simd_sum(w * ml.y);
  uint mask = uint(simd_vote::vote_t(simd_ballot(ok)));
  float4 num = 0;
  while (mask) {
    const uint s = ctz(mask);
    mask &= mask - 1;
    const float ws = simd_shuffle(w, s);
    num += ws * float4(((device const half4*)(Op + ((size_t(s) * p.Hkv + hk) * QGS + r) * AD))[lane]);
  }
  const float gate = p.draft ? 1.0f : sigmoid(float(qkvg[size_t(t) * (p.Hq * AD + 2 * p.Hkv * AD + p.Hq) + (p.Hq + 2 * p.Hkv) * AD + head]));
  ((device half4*)(O + (size_t(t) * p.Hq + head) * AD))[lane] = half4(num / den * gate);
}

// ---------------------------------------------------------------- the drafter's context and RoPE
// Interleaved RoPE (pairs 2i, 2i + 1) over the whole head, theta from Dims.
inline float rope_il(float xv, threadgroup float* buf, uint d, uint pos, float theta) {
  const float ang = float(pos) * pow(theta, -2.0f * float(d / 2) / float(AD)), c = cos(ang), s = sin(ang);
  return d % 2 == 0 ? xv * c - buf[d + 1] * s : xv * c + buf[d - 1] * s;
}

// Context rows: kv [M][L][k (Hkv D) | v (Hkv D)] (ctx_kv's output) -> every drafter layer's K / V cache
// at positions pos0 + m (k: RMSNorm with that layer's k_norm, then RoPE). Grid (M, L * 2 Hkv), D threads.
// Caches [L][Hkv][Lmax][D]; kn [L][D].
kernel void draft_ctx_kv(device const half* kv [[buffer(0)]], device const half* kn [[buffer(1)]], device half* Kc [[buffer(2)]],
                         device half* Vc [[buffer(3)]], constant Dims& p [[buffer(4)]], ST_PARAM, uint2 g [[threadgroup_position_in_grid]],
                         uint d [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  if (p.dyn == 2 && g.x >= uint(st[ST_KEPT])) return;
  threadgroup float red[32], buf[AD];
  const uint m = g.x, l = g.y / (2 * p.Hkv), hh = g.y % (2 * p.Hkv), pos = pos0_of(p, st) + m, L = p.N;
  device const half* row = kv + (size_t(m) * L + l) * 2 * p.Hkv * AD;
  const size_t at = ((size_t(l) * p.Hkv + hh % p.Hkv) * p.Lmax + pos) * AD + d;
  if (hh >= p.Hkv) { Vc[at] = row[hh * AD + d]; return; }
  const float v = row[hh * AD + d];
  const float xv = v * rsqrt(tg_sum(v * v, red, sg, lane, AD / 32) / AD + p.eps) * float(kn[l * AD + d]);
  buf[d] = xv;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  Kc[at] = half(rope_il(xv, buf, d, pos, p.theta));
}

// The block's q | k | v [M][Hq D + 2 Hkv D] of drafter layer Dims.K: q heads -> norm, RoPE, grouped Q
// (attn_verify_sg's rows); k -> norm, RoPE, the K cache at pos0 + m; v -> the V cache. Grid (Hq + 2 Hkv, M).
kernel void draft_rope(device const half* qkv [[buffer(0)]], device const half* qn [[buffer(1)]], device const half* kn [[buffer(2)]],
                       device half* Q [[buffer(3)]], device half* Kc [[buffer(4)]], device half* Vc [[buffer(5)]], constant Dims& p [[buffer(6)]],
                       ST_PARAM, PF_PARAM, uint2 g [[threadgroup_position_in_grid]], uint2 ng [[threadgroups_per_grid]],
                       uint d [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  if (g.y >= p.M) { prefetch(pf, pf_sink, p, (g.y - p.M) * ng.x + g.x, d, AD); return; }
  threadgroup float red[32], buf[AD];
  const uint head = g.x, m = g.y, l = p.K, pos = pos0_of(p, st) + m, G4 = p.Hq / p.Hkv;
  device const half* row = qkv + size_t(m) * (p.Hq + 2 * p.Hkv) * AD;
  if (head >= p.Hq + p.Hkv) {
    const uint hv = head - p.Hq - p.Hkv;
    Vc[((size_t(l) * p.Hkv + hv) * p.Lmax + pos) * AD + d] = row[head * AD + d];
    return;
  }
  const bool is_q = head < p.Hq;
  const float v = row[head * AD + d];
  const float xv = v * rsqrt(tg_sum(v * v, red, sg, lane, AD / 32) / AD + p.eps) * float((is_q ? qn : kn)[l * AD + d]);
  buf[d] = xv;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const half out = half(rope_il(xv, buf, d, pos, p.theta));
  if (is_q) Q[(size_t(head / G4) * QGS + m * G4 + head % G4) * AD + d] = out;
  else Kc[((size_t(l) * p.Hkv + head - p.Hq) * p.Lmax + pos) * AD + d] = out;
}

// An accepted tree path that left the chain (st[ST_MOVED]): its rows st[ST_PATH + i] (depth i =
// 1 .. st[ST_KEPT] - 1 of the cycle at st[ST_PREV]) move to slot depth i, shallower first: K / V of one
// attention layer (grid D x Hkv), the drafter taps (tap_move, grid: row width).
kernel void kv_move(device half* Kc [[buffer(0)]], device half* Vc [[buffer(1)]], constant Dims& p [[buffer(2)]], ST_PARAM,
                    uint2 g [[thread_position_in_grid]]) {
  if (!st[ST_MOVED]) return;
  const size_t base = size_t(g.y) * p.Lmax + st[ST_PREV];
  for (int i = 1; i < st[ST_KEPT]; ++i)
    if (st[ST_PATH + i] != i) {
      const size_t from = (base + st[ST_PATH + i]) * AD + g.x, to = (base + i) * AD + g.x;
      Kc[to] = Kc[from], Vc[to] = Vc[from];
    }
}
kernel void tap_move(device half* tap [[buffer(0)]], constant Dims& p [[buffer(1)]], ST_PARAM, uint i [[thread_position_in_grid]]) {
  if (!st[ST_MOVED] || i >= p.K) return;
  for (int d = 1; d < st[ST_KEPT]; ++d)
    if (st[ST_PATH + d] != d) tap[size_t(d) * p.K + i] = tap[size_t(st[ST_PATH + d]) * p.K + i];
}

// ---------------------------------------------------------------- DFlash2 drafter
// Block-local dynamic conv (2 taps) around each sublayer, on its input (side 0) or output (side 1): per block row m
// and channel i (group g = i / CG), y[m][i] = (base[0][i] + kc[m][side][0][g]) x[m][i] + (base[1][i] + kc[m][side][1][g])
// x[m - 1][i] (row 0, the anchor, has no predecessor). kc [M][2][2][H / CG] (the conv's projection of the normed input,
// by qgemm_vk's "_conv" epilogue, which also applies side 0). The tree: a top-16 candidate selector per block row and
// its 16 x 16 transition lattice (low-rank predecessor x successor), the likeliest paths best-first.

// Residual add of a conv'd sublayer output, then the next norm (the drafter's add_norm with dconv side 1 folded in):
// h[m] += conv(o)[m]; x[m] = rmsnorm(h[m]) w_next. One threadgroup of 256 per row; prefetch threadgroups past p.M.
kernel void add_conv_norm(device const half* o [[buffer(0)]], device float* h [[buffer(1)]], device const half* kc [[buffer(2)]],
                          device const half* w_next [[buffer(3)]], device half* x [[buffer(4)]], constant Dims& p [[buffer(5)]],
                          device const half* base [[buffer(6)]], PF_PARAM, uint m [[threadgroup_position_in_grid]],
                          uint t [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]]) {
  if (m >= p.M) { prefetch(pf, pf_sink, p, m - p.M, t, 256); return; }
  threadgroup float red[8];
  const uint NG = p.H / CG;
  device const half* k = kc + m * 4 * NG;
  device const half4* o0 = (device const half4*)(o + m * p.H);
  device const half4* o1 = m > 0 ? (device const half4*)(o + (m - 1) * p.H) : nullptr;
  device float4* h4 = (device float4*)(h + m * p.H);
  device const half4* b0 = (device const half4*)base;
  device const half4* b1 = (device const half4*)(base + p.H);
  device const half4* wn4 = (device const half4*)w_next;
  device half4* x4 = (device half4*)(x + m * p.H);
  float4 hv[2];
  float sh = 0;
  for (uint j = 0; j < 2; ++j) {
    const uint idx = t + 256 * j, grp = (idx * 4) / CG;
    float4 v = (float4(b0[idx]) + float(k[kc_at(grp, 1, 0)])) * float4(o0[idx]);
    if (m > 0) v += (float4(b1[idx]) + float(k[kc_at(grp, 1, 1)])) * float4(o1[idx]);
    hv[j] = h4[idx] + v;
    h4[idx] = hv[j];
    sh += dot(hv[j], hv[j]);
  }
  const float inv = rsqrt(tg_sum_fast(sh, red, sg, lane, 8) / p.H + p.eps);
  for (uint j = 0; j < 2; ++j) x4[t + 256 * j] = half4(hv[j] * inv * float4(wn4[t + 256 * j]));
}

// Selector, step 1: per block row k = 1 .. M - 1 (threadgroup k - 1) the SK = 16 likeliest draft-vocabulary rows of
// its logits (ties: lower row) -> cand [M][SK], their logits -> cu [M][SK], and log(their softmax mass) -> cm [M].
// 1024 threads, vectorized float4 loads when N % 4 == 0 (scalar fallback otherwise), exp2, 6 barriers on fast path,
// plus exact deterministic fallback if fewer than SK or more than TCAP candidates land in the histogram window.
constant constexpr uint SK = 16, TB = 64, TNB = 1024, TCAP = 1024;
kernel void df2_top(device const float* lg [[buffer(0)]], device int* cand [[buffer(1)]], device float* cu [[buffer(2)]],
                    device float* cm [[buffer(3)]], constant Dims& p [[buffer(4)]], uint tg [[threadgroup_position_in_grid]],
                    uint t [[thread_index_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]],
                    uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float red_max[32], red_sum[32], cv[TCAP];
  threadgroup uint sums[32];
  threadgroup int ci[TCAP];
  threadgroup atomic_uint hist[TNB];
  threadgroup atomic_uint cnt;
  threadgroup uint cut;
  const uint k = tg + 1u, N = p.N;
  const bool vec4 = (N & 3u) == 0u;
  const uint N4 = N >> 2;
  lg += size_t(k) * N;
  device const float4* lg4 = vec4 ? (device const float4*)lg : nullptr;
  float m = -INFINITY;
  if (vec4) {
    for (uint i = t; i < N4; i += 1024u) {
      const float4 v = lg4[i];
      m = max(m, max(max(v.x, v.y), max(v.z, v.w)));
    }
  } else {
    for (uint i = t; i < N; i += 1024u) m = max(m, lg[i]);
  }
  m = simd_max(m);
  if (lane == 0u) red_max[sg] = m;
  atomic_store_explicit(&hist[t], 0u, memory_order_relaxed);
  if (t == 0u) {
    atomic_store_explicit(&cnt, 0u, memory_order_relaxed);
    cut = TNB;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  m = simd_max(red_max[lane]);
  float s = 0.0f;
  const float fTB = float(TB), fTNB = float(TNB);
  if (vec4) {
    for (uint i = t; i < N4; i += 1024u) {
      const float4 v = lg4[i];
      const float4 e = exp2((v - m) * LOG2E);
      s += (e.x + e.y) + (e.z + e.w);
      const float4 d = (m - v) * fTB;
      if (d.x < fTNB) atomic_fetch_add_explicit(&hist[uint(d.x)], 1u, memory_order_relaxed);
      if (d.y < fTNB) atomic_fetch_add_explicit(&hist[uint(d.y)], 1u, memory_order_relaxed);
      if (d.z < fTNB) atomic_fetch_add_explicit(&hist[uint(d.z)], 1u, memory_order_relaxed);
      if (d.w < fTNB) atomic_fetch_add_explicit(&hist[uint(d.w)], 1u, memory_order_relaxed);
    }
  } else {
    for (uint i = t; i < N; i += 1024u) {
      const float v = lg[i];
      s += exp2((v - m) * LOG2E);
      const float d = (m - v) * fTB;
      if (d < fTNB) atomic_fetch_add_explicit(&hist[uint(d)], 1u, memory_order_relaxed);
    }
  }
  s = simd_sum(s);
  if (lane == 0u) red_sum[sg] = s;
  threadgroup_barrier(mem_flags::mem_threadgroup);  // publishes red_sum and hist
  const float lse_sum = simd_sum(red_sum[lane]);
  const uint h = atomic_load_explicit(&hist[t], memory_order_relaxed), ps = simd_prefix_inclusive_sum(h);
  if (lane == 31u) sums[sg] = ps;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint off = simd_prefix_exclusive_sum(sums[lane]);
  const uint incl = ps + simd_shuffle(off, sg);
  const uint excl = incl - h;
  if (excl < SK && incl >= SK) cut = min(t + 1u, TNB);
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const float ct = float(cut);
  if (vec4) {
    for (uint i = t; i < N4; i += 1024u) {
      const float4 v = lg4[i];
      const float4 d = (m - v) * fTB;
      const uint base = i * 4u;
      if (d.x < ct) { const uint x = atomic_fetch_add_explicit(&cnt, 1u, memory_order_relaxed); if (x < TCAP) cv[x] = v.x, ci[x] = int(base); }
      if (d.y < ct) { const uint x = atomic_fetch_add_explicit(&cnt, 1u, memory_order_relaxed); if (x < TCAP) cv[x] = v.y, ci[x] = int(base + 1u); }
      if (d.z < ct) { const uint x = atomic_fetch_add_explicit(&cnt, 1u, memory_order_relaxed); if (x < TCAP) cv[x] = v.z, ci[x] = int(base + 2u); }
      if (d.w < ct) { const uint x = atomic_fetch_add_explicit(&cnt, 1u, memory_order_relaxed); if (x < TCAP) cv[x] = v.w, ci[x] = int(base + 3u); }
    }
  } else {
    for (uint i = t; i < N; i += 1024u) {
      const float v = lg[i];
      if ((m - v) * fTB < ct) {
        const uint x = atomic_fetch_add_explicit(&cnt, 1u, memory_order_relaxed);
        if (x < TCAP) cv[x] = v, ci[x] = int(i);
      }
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint raw_cnt = atomic_load_explicit(&cnt, memory_order_relaxed);
  if (raw_cnt < SK || raw_cnt > TCAP) {  // exact deterministic top-SK fallback (rare: <16 in window or >TCAP ties)
    float prev_v = INFINITY, s16 = 0.0f;
    int prev_i = -1;
    for (uint r = 0u; r < SK; ++r) {
      float bv = -INFINITY;
      int bi = INT_MAX;
      for (uint i = t; i < N; i += 1024u) {
        const float raw = lg[i];
        const float v = isnan(raw) ? -INFINITY : raw;
        if (r == 0u || v < prev_v || (v == prev_v && int(i) > prev_i)) {
          if (v > bv || (v == bv && int(i) < bi)) bv = v, bi = int(i);
        }
      }
      for (uint o = 16u; o > 0u; o /= 2u) {
        const float ov = simd_shuffle_down(bv, o);
        const int oi = simd_shuffle_down(bi, o);
        if (ov > bv || (ov == bv && oi < bi)) bv = ov, bi = oi;
      }
      if (lane == 0u) red_max[sg] = bv, ci[sg] = bi;
      threadgroup_barrier(mem_flags::mem_threadgroup);
      bv = red_max[lane];
      bi = ci[lane];
      for (uint o = 16u; o > 0u; o /= 2u) {
        const float ov = simd_shuffle_down(bv, o);
        const int oi = simd_shuffle_down(bi, o);
        if (ov > bv || (ov == bv && oi < bi)) bv = ov, bi = oi;
      }
      prev_v = simd_shuffle(bv, 0u);
      prev_i = simd_shuffle(bi, 0u);
      if (t == 0u) {
        cand[k * SK + r] = prev_i < int(N) ? prev_i : 0;
        cu[k * SK + r] = prev_v;
        s16 += exp2((prev_v - m) * LOG2E);
      }
      threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (t == 0u) cm[k] = log(s16) - log(lse_sum);
    return;
  }
  const uint n = raw_cnt;
  float e16 = 0.0f;
  if (t < n) {  // exact rank among the collected rows
    const float a = cv[t];
    const int ai = ci[t];
    uint rank = 0u;
    for (uint j = 0u; j < n; ++j) rank += cv[j] > a || (cv[j] == a && ci[j] < ai);
    if (rank < SK) cand[k * SK + rank] = ai, cu[k * SK + rank] = a, e16 = exp2((a - m) * LOG2E);
  }
  e16 = simd_sum(e16);
  if (lane == 0u) red_sum[sg] = e16;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t == 0u) {
    float s16 = 0.0f;
    for (uint q = 0u; q < 32u; ++q) s16 += red_sum[q];
    cm[k] = log(s16) - log(lse_sum);
  }
}

// Selector, step 2 (parallel across block rows k = 1 .. M - 1): grid (M - 1, 1, 1), 256 threads per TG.
// Each TG caches P[pred] * hp[k] (float) and S[succ] (half) in TG memory in chunks of 64 along R so every
// scattered row of P and S is read from DRAM exactly once (and all 15 block rows run across 15 cores in parallel).
// Packed lattice output: lpo[((k - 1) * SK + pi) * SK + c].
kernel void df2_lattice(device const half* P [[buffer(0)]], device const half* S [[buffer(1)]], device const half* hp [[buffer(2)]],
                        device const int* cand [[buffer(3)]], device const float* cu [[buffer(4)]], device const float* cm [[buffer(5)]],
                        device const int* bt [[buffer(6)]], device const int* dvocab [[buffer(7)]], device float* lpo [[buffer(8)]],
                        constant Dims& p [[buffer(9)]], uint tg [[threadgroup_position_in_grid]],
                        uint t [[thread_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup float sA[SK][64];
  threadgroup half sB[SK][68];  // +4 halfs padding avoids TG bank conflicts across c = 0..15
  const uint k = tg + 1u, R = p.N;
  const uint pi = t >> 4, c = t & 15u;
  const int pred = k == 1u ? bt[0] : dvocab[cand[(k - 1u) * SK + pi]];
  const int succ = cand[k * SK + pi];  // thread (pi, c) loads row `pi` of both P and S cooperatively
  device const half* pr = P + size_t(pred) * R;
  device const half* sr = S + size_t(succ) * R;
  device const half* hr = hp + size_t(k) * R;
  float d = 0.0f;
  for (uint r0 = 0u; r0 < R; r0 += 64u) {
    const uint rc = min(64u, R - r0);
    const uint col = c * 4u;
    if (col < rc) {
      const float4 h4 = float4(*(device const half4*)(hr + r0 + col));
      if (k > 1u || pi == 0u) {
        const float4 a4 = float4(*(device const half4*)(pr + r0 + col)) * h4;
        *(threadgroup float4*)&sA[pi][col] = a4;
      }
      *(threadgroup half4*)&sB[pi][col] = *(device const half4*)(sr + r0 + col);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (k > 1u || pi == 0u) {
      for (uint j = 0u; j < rc; j += 4u) {
        const float4 a4 = *(threadgroup const float4*)&sA[pi][j];
        const float4 b4 = float4(*(threadgroup const half4*)&sB[c][j]);
        d += dot(a4, b4);
      }
    }
    if (r0 + 64u < R) threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  if (k == 1u && pi != 0u) return;
  const float s = cu[k * SK + c] + d;
  float m = s;
  for (uint o = 8u; o > 0u; o /= 2u) m = max(m, simd_shuffle_xor(m, o));
  float e = exp(s - m);
  for (uint o = 8u; o > 0u; o /= 2u) e += simd_shuffle_xor(e, o);
  lpo[((k - 1u) * SK + pi) * SK + c] = s - m - log(e) + cm[k];
}

// Selector, step 3 (best-first draft tree): 1 simdgroup (32 threads), zero barriers.
// Register-resident frontier for N <= 15 (default), and hoisted parallel cand->dvocab->tokens/tr burst after loop!
kernel void df2_tree(device const float* lpo [[buffer(0)]], device const int* cand [[buffer(1)]],
                     device const int* dvocab [[buffer(2)]], device int* tokens [[buffer(3)]], device int* tr [[buffer(4)]],
                     constant Dims& p [[buffer(5)]], ST_PARAM, uint lane [[thread_index_in_simdgroup]]) {
  const uint N = min(p.K, 31u), D = p.M - 1u, pos0 = pos0_of(p, st);
  int my_depth = 0, my_anc = 1, my_pa = -1, my_pc = 0;
  if (N <= 15u) {
    float sv0 = lane < SK ? lpo[lane] : -INFINITY;
    float sv1 = -INFINITY, sv2 = -INFINITY, sv3 = -INFINITY;
    float sv4 = -INFINITY, sv5 = -INFINITY, sv6 = -INFINITY, sv7 = -INFINITY;
    for (uint n = 1u; n <= N; ++n) {
      float bv = sv0;
      int bs = sv0 > -INFINITY ? int(lane) : 0x7fffffff;
      if (n >= 3u && sv1 > bv) bv = sv1, bs = int(lane + 32u);
      if (n >= 5u && sv2 > bv) bv = sv2, bs = int(lane + 64u);
      if (n >= 7u && sv3 > bv) bv = sv3, bs = int(lane + 96u);
      if (n >= 9u && sv4 > bv) bv = sv4, bs = int(lane + 128u);
      if (n >= 11u && sv5 > bv) bv = sv5, bs = int(lane + 160u);
      if (n >= 13u && sv6 > bv) bv = sv6, bs = int(lane + 192u);
      if (n >= 15u && sv7 > bv) bv = sv7, bs = int(lane + 224u);
      for (uint o = 16u; o > 0u; o /= 2u) {
        const float ov = simd_shuffle_xor(bv, o);
        const int os = simd_shuffle_xor(bs, o);
        if (ov > bv || (ov == bv && os < bs)) bv = ov, bs = os;
      }
      const bool valid = bs != 0x7fffffff;
      if (valid && (uint(bs) & 31u) == lane) {
        const uint q = uint(bs) >> 5;
        if (q == 0u) sv0 = -INFINITY;
        else if (q == 1u) sv1 = -INFINITY;
        else if (q == 2u) sv2 = -INFINITY;
        else if (q == 3u) sv3 = -INFINITY;
        else if (q == 4u) sv4 = -INFINITY;
        else if (q == 5u) sv5 = -INFINITY;
        else if (q == 6u) sv6 = -INFINITY;
        else sv7 = -INFINITY;
      }
      const uint pa = valid ? uint(bs) / SK : 0u, pc = valid ? uint(bs) % SK : 0u;
      const uint k = uint(simd_shuffle(my_depth, pa)) + 1u;
      const int new_anc = simd_shuffle(my_anc, pa) | (1 << n);
      if (lane == n) my_depth = int(k), my_anc = new_anc, my_pa = int(pa), my_pc = int(pc);
      if (n < N && (lane >> 4) == (n & 1u)) {
        const float nv = (valid && k < D) ? bv + lpo[(k * SK + pc) * SK + (lane & 15u)] : -INFINITY;
        const uint q = n >> 1;
        if (q == 0u) sv0 = nv;
        else if (q == 1u) sv1 = nv;
        else if (q == 2u) sv2 = nv;
        else if (q == 3u) sv3 = nv;
        else if (q == 4u) sv4 = nv;
        else if (q == 5u) sv5 = nv;
        else if (q == 6u) sv6 = nv;
        else sv7 = nv;
      }
    }
  } else {
    threadgroup float sv[16][32];
    for (uint q = 0u; q < 16u; ++q) sv[q][lane] = -INFINITY;
    if (lane < SK) sv[0][lane] = lpo[lane];
    for (uint n = 1u; n <= N; ++n) {
      float bv = -INFINITY;
      int bs = 0x7fffffff;
      const uint qmax = (n + 1u) >> 1;
      for (uint q = 0u; q < qmax; ++q) {
        const float v = sv[q][lane];
        if (v > bv) bv = v, bs = int(lane + 32u * q);
      }
      for (uint o = 16u; o > 0u; o /= 2u) {
        const float ov = simd_shuffle_xor(bv, o);
        const int os = simd_shuffle_xor(bs, o);
        if (ov > bv || (ov == bv && os < bs)) bv = ov, bs = os;
      }
      const bool valid = bs != 0x7fffffff;
      if (valid && (uint(bs) & 31u) == lane) sv[uint(bs) >> 5][lane] = -INFINITY;
      const uint pa = valid ? uint(bs) / SK : 0u, pc = valid ? uint(bs) % SK : 0u;
      const uint k = uint(simd_shuffle(my_depth, pa)) + 1u;
      const int new_anc = simd_shuffle(my_anc, pa) | (1 << n);
      if (lane == n) my_depth = int(k), my_anc = new_anc, my_pa = int(pa), my_pc = int(pc);
      if (n < N && (lane >> 4) == (n & 1u))
        sv[n >> 1][lane] = (valid && k < D) ? bv + lpo[(k * SK + pc) * SK + (lane & 15u)] : -INFINITY;
    }
  }
  if (lane == 0u) {
    tr[0] = -1, tr[TR_DEPTH] = 0, tr[TR_ANC] = 1;
  } else if (lane <= N) {
    tokens[pos0 + lane] = dvocab[cand[uint(my_depth) * SK + uint(my_pc)]];
    tr[lane] = my_pa;
    tr[TR_DEPTH + lane] = my_depth;
    tr[TR_ANC + lane] = my_anc;
  }
}

// ---------------------------------------------------------------- sampling
// With a temperature or a repetition penalty (st[ST_TEMP] / st[ST_PEN] nonzero) the head after the int4 screen
// (head_lo or the head GEMM's epilogue) takes the exact top of each row's distribution:
//   head_seed_k     a bound from the best int4 rows rescored in fp16 (and penalized)
//   head_rescore_k  every row that can reach the bound, rescored in fp16 into a list
//   (a verify: head_full_k instead of the two, on the full fp16 logits of its rows - the screen's bound, E ||x||,
//   is 7 to 10 logits, and at top-k 50 that reaches the bulk of the vocabulary: 10k to 50k rows a row to rescore)
//   topk_list       the list's top SMP_K with the repetition penalty (as llama.cpp's; a verify row's history: its
//                   tree or chain ancestors, then the tokens before the anchor), sorted
//   sample_rows     as llama.cpp: top-k on the probabilities at temperature 1, then softmax(z / T)
//                   over what is left -> dp / dt [row][SMP_K]. Not a verify: a draw from it to out[0]
// spec_accept then takes the drafts with the target's distribution (spec_sample).
constexpr constant uint SMP_K = 64;  // the largest top-k

// A uniform in [0, 1) from (seed, position, draw): splitmix64 of the three.
inline float rng_u(uint seed, uint pos, uint draw) {
  ulong z = ((ulong(seed) << 32) | ulong(pos)) * 0x9E3779B97F4A7C15ul + ulong(draw) * 0xD1B54A32D192ED03ul;
  z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ul;
  z = (z ^ (z >> 27)) * 0x94D049BB133111EBul;
  z ^= z >> 31;
  return float(uint(z >> 40)) * (1.0f / 16777216.0f);
}

inline uint fkey(float f) { const uint u = as_type<uint>(f); return (u & 0x80000000u) ? ~u : u | 0x80000000u; }
inline float funkey(uint k) { return as_type<float>((k & 0x80000000u) ? k & 0x7FFFFFFFu : ~k); }
// head_seed_k: scores seed rows in fp16 (penalized if in history) to establish a lower bound L on the top-k
// distribution cutoff (prunes tokens > DELTA*T below max, matching topk_list's sampler truncation where
// exp(-20) ~ 2e-9, total-variation error <= 63*exp(-20) ~ 1.3e-7). Also zeroes ccnt/cest for head_rescore_k.
// hb = (bound, ||x||). Grid rows, 256 threads; Dims: pos0 (verify: anchor), verify, tree, dyn; nsplit: lo chunk (0: HC).
constant constexpr uint CAPC = 131072;  // candidates kept a row (head_rescore_k): the whole vocabulary, never full
constant constexpr float DELTA = 20;    // head_seed_k & topk_list: cutoff margin below max, in units of T
// Collect a row's last ST_PEN_N tokens into hist[] across a threadgroup of nt threads (returns nh as a per-thread
// value, avoiding any overwrite race on na_sh; caller barrier publishes hist): !p.verify: 0 barriers; p.verify: 1 barrier.
inline uint tg_history_par(threadgroup int* hist, threadgroup uint& na_sh, device const int* tokens, device const int* tr,
                           constant Dims& p, device const int* st, uint row, uint t, uint nt) {
  const uint N = min(uint(st[ST_PEN_N]), 256u), pos0 = pos0_of(p, st);
  if (!p.verify) {
    const int top = int(pos0) - 1;
    for (uint j = t; j < N && int(j) <= top; j += nt) hist[j] = tokens[top - int(j)];
    return min(N, uint(max(top + 1, 0)));
  }
  if (t == 0u) {
    uint n = 0u;
    for (int r = int(row); r > 0 && n < N; r = p.tree ? tr[r] : r - 1) hist[n++] = tokens[pos0 + r];
    na_sh = n;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint na = na_sh;
  const int top = int(pos0);  // the newest token before the row's draft path
  for (uint j = t; na + j < N && int(j) <= top; j += nt) hist[na + j] = tokens[top - int(j)];
  return min(N, na + uint(max(top + 1, 0)));
}
inline float penalized(float v, float pen) { return v > 0 ? v / pen : v * pen; }
// Exact 1-pass-per-byte (4-pass, 8-barrier) radix-select helper: given hist[256] populated with counts for
// the current byte, sg == 0 finds the unique bucket b where descending suffix sum crosses `need`, updates
// s_bin / s_above (and optionally s_tot = total count), and clears hist[0..255] for the next pass.
// Caller supplies barriers before and after.
inline void radix_step_sg0(threadgroup atomic_uint* hist, threadgroup uint& s_bin, threadgroup uint& s_above,
                           uint need, uint sg, uint lane, threadgroup uint* s_tot = nullptr) {
  if (sg != 0u) return;
  const uint base = 255u - lane * 8u;
  uint hv[8], lsum = 0u;
  for (uint j = 0; j < 8u; ++j) {
    hv[j] = atomic_load_explicit(&hist[base - j], memory_order_relaxed);
    atomic_store_explicit(&hist[base - j], 0u, memory_order_relaxed);
    lsum += hv[j];
  }
  const uint incl = simd_prefix_inclusive_sum(lsum);
  const uint excl = incl - lsum;
  if (s_tot != nullptr && lane == 31u) *s_tot = incl;
  if (excl < need && incl >= need) {
    uint acc = excl;
    for (uint j = 0; j < 8u; ++j) {
      if (acc + hv[j] >= need) { s_bin = base - j; s_above = acc; break; }
      acc += hv[j];
    }
  }
}
// Grid rows, 256 threads (8 simdgroups).
// For low-T sampling (Tc <= 0.2, e.g. card T=0.1 or greedy-with-penalty T=0), top - DELTA*T dominates the cutoff:
// 8 disjoint stripe maxima (1 per simdgroup, guaranteed to include global int4 max) are scored in fp16 in 1 pass
// over x with 1-2 barriers total (zero radix select, 8x less W DRAM). For Tc > 0.2, 64-seed 4-pass byte radix.
kernel void head_seed_k(device const float4* lo [[buffer(0)]], device const half* W [[buffer(1)]], device const half* x [[buffer(2)]],
                        device const int* tokens [[buffer(3)]], device const int* tr [[buffer(4)]], device float2* hb [[buffer(5)]],
                        device uint* ccnt [[buffer(6)]], device uint* cest [[buffer(7)]], constant Dims& p [[buffer(8)]], ST_PARAM,
                        uint row [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup atomic_uint rhist[256], ns;
  threadgroup float ex[SMP_K];
  threadgroup int stok[SMP_K], hist[256];
  threadgroup uint na_sh, s_bin, s_above;
  threadgroup float s_L, s_top;
  const uint C = p.nsplit ? p.nsplit : HC, nch = (p.N + C - 1) / C;
  lo += size_t(row) * nch;
  const float Tc = as_type<float>(st[ST_TEMP]);
  const float pen = as_type<float>(st[ST_PEN]);
  device const half* xr = x + size_t(row) * p.K;
  if (t == 0u) {
    ccnt[row] = 0u;
    cest[row] = 0u;
  }
  if (Tc <= 0.2f && nch >= 8u) {  // 8-stripe fast path: 1 seed per simdgroup (32 KB W), 1-2 barriers total
    const uint c0 = (sg * nch) / 8u, c1 = ((sg + 1u) * nch) / 8u;
    float best = -INFINITY;
    int idx = 0;
    for (uint c = c0 + lane; c < c1; c += 32u) {
      const float4 v = lo[c];
      best_of(best, idx, v.y, as_type<int>(v.z));
    }
    for (uint o = 16u; o > 0u; o /= 2u) best_of(best, idx, simd_shuffle_down(best, o), simd_shuffle_down(idx, o));
    const int tk = simd_shuffle(idx, 0u);
    const float v0 = fp16_dot(W, xr, p.K, uint(tk), lane);
    if (lane == 0u) ex[sg] = v0, stok[sg] = tk;
    const uint nh = pen != 0.0f ? tg_history_par(hist, na_sh, tokens, tr, p, st, row, t, 256u) : 0u;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0u) {
      float ev = t < 8u ? ex[t] : -INFINITY;
      if (pen != 0.0f && t < 8u) {
        const int stk = stok[t];
        bool h = false;
        for (uint i = 0u; i < nh; ++i) h = h || hist[i] == stk;
        if (h) ev = penalized(ev, pen);
      }
      const float top = simd_max(ev);
      const float L = top - DELTA * Tc - (Tc == 0.0f ? 1e-4f : 0.0f);
      if (t == 0u) hb[row] = float2(L, lo[0].w);
    }
    return;
  }
  atomic_store_explicit(&rhist[t], 0u, memory_order_relaxed);
  if (t == 0u) {
    atomic_store_explicit(&ns, 0u, memory_order_relaxed);
    s_L = -INFINITY;
    s_top = -INFINITY;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint want = min(SMP_K, nch);
  uint T = 0u, need = want;
  for (uint pass = 0; pass < 4u; ++pass) {
    const uint shift = 24u - 8u * pass;
    const uint mask = pass == 0u ? 0u : ~((1u << (shift + 8u)) - 1u);
    for (uint idx = t; idx < nch; idx += 256u) {
      const uint k = fkey(lo[idx].y);
      if ((k & mask) == T) atomic_fetch_add_explicit(&rhist[(k >> shift) & 255u], 1u, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    radix_step_sg0(rhist, s_bin, s_above, need, sg, lane);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    T |= s_bin << shift;
    need -= s_above;
  }
  for (uint pass = 0; pass < 2u; ++pass) {  // above T, then at T, up to SMP_K rows
    for (uint idx = t; idx < nch; idx += 256u) {
      const float4 v = lo[idx];
      const uint k = fkey(v.y);
      if (pass ? k == T : k > T) {
        const uint i = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
        if (i < SMP_K) stok[i] = as_type<int>(v.z);
      }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }
  const uint n = min(atomic_load_explicit(&ns, memory_order_relaxed), SMP_K);
  for (uint c = 4u * sg; c < n; c += 32u) {  // 8 simdgroups x 4 seed rows each
    const uint4 rows = uint4(uint(stok[c]), uint(stok[min(c + 1u, n - 1u)]), uint(stok[min(c + 2u, n - 1u)]), uint(stok[min(c + 3u, n - 1u)]));
    const float4 vs = fp16_dot4(W, xr, p.K, rows, lane);
    if (lane == 0u) {
      ex[c] = vs.x;
      if (c + 1u < n) ex[c + 1u] = vs.y;
      if (c + 2u < n) ex[c + 2u] = vs.z;
      if (c + 3u < n) ex[c + 3u] = vs.w;
    }
  }
  const uint nh = pen != 0.0f ? tg_history_par(hist, na_sh, tokens, tr, p, st, row, t, 256u) : 0u;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (pen != 0.0f && t < n) {
    bool h = false;
    for (uint i = 0; i < nh; ++i) h = h || hist[i] == stok[t];
    if (h) ex[t] = penalized(ex[t], pen);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint k_req = clamp(uint(st[ST_TOPK]), 1u, SMP_K);
  if (t < n) {
    uint above = 0;
    for (uint i = 0; i < n; ++i) above += ex[i] > ex[t] || (ex[i] == ex[t] && i < t);
    if (n >= k_req && above == k_req - 1u) s_L = ex[t];
    if (above == 0u) s_top = ex[t];
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t != 0u) return;
  const float L = max(s_L, s_top - DELTA * Tc) - (Tc == 0.0f ? 1e-4f : 0.0f);
  hb[row] = float2(L, lo[0].w);
}

inline bool in_htab(int tk, threadgroup const atomic_int* htab) {
  uint slot = (uint(tk) * 2654435761u) & 511u;
  for (;;) {
    const int v = atomic_load_explicit(&htab[slot], memory_order_relaxed);
    if (v == tk) return true;
    if (v == -1) return false;
    slot = (slot + 1u) & 511u;
  }
}

// Fused topk_list + sample_rows (+ head_mode when p.xn == 1). Grid rows, 64 threads (2 simdgroups).
// Fast path when n <= SMP_K && !rescore_hist; unified streaming byte-radix path otherwise.
constant constexpr uint HM_FULL = 100000, HM_SCREEN = 60000;
enum : int { HM_NFULL = 15, HM_N = 16, HM_ROWS = 17 };
kernel void topk_list(device const float2* cand [[buffer(0)]], device const uint* ccnt [[buffer(1)]], device float* dp [[buffer(2)]],
                      device const half* W [[buffer(3)]], device const half* x [[buffer(4)]], device int* tokens [[buffer(5)]],
                      device const int* tr [[buffer(6)]], device int* dt [[buffer(7)]], device const uint* cest [[buffer(8)]],
                      device uint* hm [[buffer(9)]], constant Dims& p [[buffer(10)]], ST_PARAM,
                      uint row [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup int hist[256], uhist[256];
  threadgroup atomic_int htab[512];
  threadgroup float hv[256];
  threadgroup atomic_uint rhist[256], nuh_a, ns;
  threadgroup uint na_sh, s_bin, s_above, s_tot, sg_cnt[2], s_keep;
  threadgroup float sv[SMP_K], sv_s[SMP_K], sw[SMP_K], s_sum;
  threadgroup int si[SMP_K], si_s[SMP_K];
  const uint n = min(ccnt[row], CAPC);
  cand += size_t(row) * CAPC;
  const float pen = as_type<float>(st[ST_PEN]);
  const bool has_pen = pen != 0.0f;
  const bool rescore_hist = has_pen && pen < 1.0f;
  const uint k_top = clamp(uint(st[ST_TOPK]), 1u, SMP_K);
  uint m = 0u;

  if (n <= SMP_K && !rescore_hist) {  // ultra-fast 64-thread path: zero idle threads, no htab/rhist
    float my_v = -INFINITY;
    int my_tk = 0;
    if (t < n) {
      const float2 c = cand[t];
      my_v = c.x;
      my_tk = as_type<int>(c.y);
    }
    if (has_pen) {
      const uint nh_l = tg_history_par(hist, na_sh, tokens, tr, p, st, row, t, 64u);
      threadgroup_barrier(mem_flags::mem_threadgroup);
      if (t < n) {
        bool in_h = false;
        for (uint h = 0u; h < nh_l; ++h)
          if (hist[h] == my_tk) { in_h = true; break; }
        if (in_h) my_v = penalized(my_v, pen);
      }
    }
    if (t < n) sv[t] = my_v, si[t] = my_tk;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    m = n;
  } else {
    for (uint i = t; i < 256u; i += 64u) atomic_store_explicit(&rhist[i], 0u, memory_order_relaxed);
    if (t == 0u) {
      atomic_store_explicit(&nuh_a, 0u, memory_order_relaxed);
      atomic_store_explicit(&ns, 0u, memory_order_relaxed);
    }
    uint nh_l = 0u;
    if (has_pen) {
      for (uint i = t; i < 512u; i += 64u) atomic_store_explicit(&htab[i], -1, memory_order_relaxed);
      nh_l = tg_history_par(hist, na_sh, tokens, tr, p, st, row, t, 64u);
      threadgroup_barrier(mem_flags::mem_threadgroup);
      for (uint hi = t; hi < nh_l; hi += 64u) {
        const int tk = hist[hi];
        bool dup = false;
        for (uint i = 0u; i < hi && !dup; ++i) dup = hist[i] == tk;
        if (!dup) {
          if (rescore_hist) {
            const uint u = atomic_fetch_add_explicit(&nuh_a, 1u, memory_order_relaxed);
            uhist[u] = tk;
          }
          uint slot = (uint(tk) * 2654435761u) & 511u;
          for (;;) {
            int expected = -1;
            if (atomic_compare_exchange_weak_explicit(&htab[slot], &expected, tk, memory_order_relaxed, memory_order_relaxed)) break;
            if (expected != -1) slot = (slot + 1u) & 511u;  // retry same slot on spurious weak-CAS failure
          }
        }
      }
      if (rescore_hist) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        const uint nu = atomic_load_explicit(&nuh_a, memory_order_relaxed);
        device const half* xr = x + size_t(row) * p.K;
        for (uint c = 4u * sg; c < nu; c += 8u) {
          const uint4 rows = uint4(uint(uhist[c]), uint(uhist[min(c + 1u, nu - 1u)]), uint(uhist[min(c + 2u, nu - 1u)]), uint(uhist[min(c + 3u, nu - 1u)]));
          const float4 vs = fp16_dot4(W, xr, p.K, rows, lane);
          if (lane == 0u) {
            hv[c] = penalized(vs.x, pen);
            if (c + 1u < nu) hv[c + 1u] = penalized(vs.y, pen);
            if (c + 2u < nu) hv[c + 2u] = penalized(vs.z, pen);
            if (c + 3u < nu) hv[c + 3u] = penalized(vs.w, pen);
          }
        }
      }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const uint nu = atomic_load_explicit(&nuh_a, memory_order_relaxed);
    const bool use_htab = has_pen && nh_l > 0u;

    // Pass 0 also computes tot_valid via radix_step_sg0 (handles tot_valid == 0 and <= SMP_K when rescore_hist)
    for (uint i = t; i < n; i += 64u) {
      const float2 c = cand[i];
      const int tk = as_type<int>(c.y);
      const bool in_h = use_htab && in_htab(tk, htab);
      if (rescore_hist && in_h) continue;
      const float v = in_h ? penalized(c.x, pen) : c.x;
      atomic_fetch_add_explicit(&rhist[(fkey(v) >> 24u) & 255u], 1u, memory_order_relaxed);
    }
    for (uint hi = t; hi < nu; hi += 64u)
      atomic_fetch_add_explicit(&rhist[(fkey(hv[hi]) >> 24u) & 255u], 1u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    radix_step_sg0(rhist, s_bin, s_above, k_top, sg, lane, &s_tot);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const uint tot_valid = s_tot;

    if (tot_valid == 0u) {
      m = 0u;
    } else if (tot_valid <= SMP_K) {
      for (uint i = t; i < n; i += 64u) {
        const float2 c = cand[i];
        const int tk = as_type<int>(c.y);
        const bool in_h = use_htab && in_htab(tk, htab);
        if (rescore_hist && in_h) continue;
        const float v = in_h ? penalized(c.x, pen) : c.x;
        const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
        if (pos < SMP_K) sv[pos] = v, si[pos] = tk;
      }
      for (uint hi = t; hi < nu; hi += 64u) {
        const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
        if (pos < SMP_K) sv[pos] = hv[hi], si[pos] = uhist[hi];
      }
      threadgroup_barrier(mem_flags::mem_threadgroup);
      m = min(atomic_load_explicit(&ns, memory_order_relaxed), SMP_K);
    } else {
      uint T = s_bin << 24u, need = k_top - s_above;
      for (uint pass = 1u; pass < 4u; ++pass) {
        const uint shift = 24u - 8u * pass;
        const uint mask = ~((1u << (shift + 8u)) - 1u);
        for (uint i = t; i < n; i += 64u) {
          const float2 c = cand[i];
          const int tk = as_type<int>(c.y);
          const bool in_h = use_htab && in_htab(tk, htab);
          if (rescore_hist && in_h) continue;
          const float v = in_h ? penalized(c.x, pen) : c.x;
          const uint ck = fkey(v);
          if ((ck & mask) == T) atomic_fetch_add_explicit(&rhist[(ck >> shift) & 255u], 1u, memory_order_relaxed);
        }
        for (uint hi = t; hi < nu; hi += 64u) {
          const uint hk = fkey(hv[hi]);
          if ((hk & mask) == T) atomic_fetch_add_explicit(&rhist[(hk >> shift) & 255u], 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        radix_step_sg0(rhist, s_bin, s_above, need, sg, lane);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        T |= s_bin << shift;
        need -= s_above;
      }
      const uint n_gt = k_top - need;  // exact count of valid items > T (per-thread, avoids reading ns before barrier)
      uint eq_cnt = 0u;
      for (uint i = t; i < n; i += 64u) {
        const float2 c = cand[i];
        const int tk = as_type<int>(c.y);
        const bool in_h = use_htab && in_htab(tk, htab);
        if (rescore_hist && in_h) continue;
        const float v = in_h ? penalized(c.x, pen) : c.x;
        const uint ck = fkey(v);
        if (ck > T) {
          const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
          if (pos < SMP_K) sv[pos] = v, si[pos] = tk;
        } else if (ck == T) ++eq_cnt;
      }
      for (uint hi = t; hi < nu; hi += 64u) {
        const uint hk = fkey(hv[hi]);
        if (hk > T) {
          const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
          if (pos < SMP_K) sv[pos] = hv[hi], si[pos] = uhist[hi];
        } else if (hk == T) ++eq_cnt;
      }
      const uint eq_sg = simd_sum(eq_cnt);
      if (lane == 0u) sg_cnt[sg] = eq_sg;
      threadgroup_barrier(mem_flags::mem_threadgroup);
      const uint tot_eq = sg_cnt[0] + sg_cnt[1];
      uint tk_cut = 0xFFFFFFFFu;
      if (n_gt + tot_eq > SMP_K) {  // need >= 1 guarantees n_gt < k_top; uniform across all 64 threads
        uint T2 = 0u, need2 = need;
        for (uint pass = 0u; pass < 4u; ++pass) {
          const uint shift = 24u - 8u * pass;
          const uint mask = pass == 0u ? 0u : ~((1u << (shift + 8u)) - 1u);
          for (uint i = t; i < n; i += 64u) {
            const float2 c = cand[i];
            const int tk = as_type<int>(c.y);
            const bool in_h = use_htab && in_htab(tk, htab);
            if (rescore_hist && in_h) continue;
            const float v = in_h ? penalized(c.x, pen) : c.x;
            if (fkey(v) == T) {
              const uint ik = ~uint(tk);
              if ((ik & mask) == T2) atomic_fetch_add_explicit(&rhist[(ik >> shift) & 255u], 1u, memory_order_relaxed);
            }
          }
          for (uint hi = t; hi < nu; hi += 64u)
            if (fkey(hv[hi]) == T) {
              const uint ik = ~uint(uhist[hi]);
              if ((ik & mask) == T2) atomic_fetch_add_explicit(&rhist[(ik >> shift) & 255u], 1u, memory_order_relaxed);
            }
          threadgroup_barrier(mem_flags::mem_threadgroup);
          radix_step_sg0(rhist, s_bin, s_above, need2, sg, lane);
          threadgroup_barrier(mem_flags::mem_threadgroup);
          T2 |= s_bin << shift;
          need2 -= s_above;
        }
        tk_cut = ~T2;
      }
      for (uint i = t; i < n; i += 64u) {
        const float2 c = cand[i];
        const int tk = as_type<int>(c.y);
        const bool in_h = use_htab && in_htab(tk, htab);
        if (rescore_hist && in_h) continue;
        const float v = in_h ? penalized(c.x, pen) : c.x;
        if (fkey(v) == T && uint(tk) <= tk_cut) {
          const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
          if (pos < SMP_K) sv[pos] = v, si[pos] = tk;
        }
      }
      for (uint hi = t; hi < nu; hi += 64u)
        if (fkey(hv[hi]) == T && uint(uhist[hi]) <= tk_cut) {
          const uint pos = atomic_fetch_add_explicit(&ns, 1u, memory_order_relaxed);
          if (pos < SMP_K) sv[pos] = hv[hi], si[pos] = uhist[hi];
        }
      threadgroup_barrier(mem_flags::mem_threadgroup);
      m = min(atomic_load_explicit(&ns, memory_order_relaxed), SMP_K);
    }
  }

  // All 64 threads rank descending (ties: lower token)
  if (t < m) {
    const float v = sv[t];
    const int tk = si[t];
    uint rank = 0u;
    for (uint i = 0u; i < m; ++i) rank += sv[i] > v || (sv[i] == v && si[i] < tk);
    sv_s[rank] = v;
    si_s[rank] = tk;
  } else {
    sv_s[t] = -INFINITY;
    si_s[t] = 0;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const float T = as_type<float>(st[ST_TEMP]);
  const float z0 = sv_s[0];
  const float cut = z0 - DELTA * T;
  const uint k_lim = min(k_top, max(m, 1u));
  const bool act = t < k_lim && (t == 0u || sv_s[t] >= cut);
  sw[t] = act ? (t == 0u ? 1.0f : (T > 0.0f ? exp((sv_s[t] - z0) / T) : 0.0f)) : 0.0f;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t == 0u) {
    uint kk = k_lim;
    while (kk > 1u && !(sv_s[kk - 1u] >= cut)) --kk;
    float sum = 0.0f;
    for (uint i = 0u; i < kk; ++i) sum += sw[i];
    if (!p.verify) {
      const float u = rng_u(uint(st[ST_SEED]), p.pos0, 0u) * sum;
      float cum = 0.0f;
      uint pick = kk - 1u;
      for (uint i = 0u; i < kk; ++i)
        if ((cum += sw[i]) > u) { pick = i; break; }
      tokens[p.pos0] = si_s[pick];
    } else {
      s_keep = kk;
      s_sum = sum;
      if (p.xn && row == 0u) {  // fused head_mode update for sampled verify
        const bool was = hm[9] != 0u;
        uint tot = 0u;
        for (uint r = 0; r < p.M; ++r) tot += cest[r];
        const bool full = tot > (was ? HM_SCREEN : HM_FULL);
        const uint tiles = (p.N + 31u) / 32u, s = full ? 0u : 1u, f = full ? 1u : 0u;
        hm[0] = s, hm[1] = s * tiles, hm[2] = s;
        hm[3] = s * p.M, hm[4] = s, hm[5] = s;
        hm[6] = s * ((p.N + HC - 1u) / HC), hm[7] = s * p.M, hm[8] = s;
        hm[9] = f, hm[10] = f * tiles, hm[11] = f;
        hm[12] = f * p.M, hm[13] = f, hm[14] = f;
        hm[HM_NFULL] += was, hm[HM_N] += 1u;
        ((device float*)hm)[HM_ROWS] += float(tot);
      }
    }
  }
  if (!p.verify) return;  // decode: only tokens[p.pos0] is used, skip final barrier & dp/dt writes
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint keep = s_keep;
  dp[row * SMP_K + t] = t < keep ? sw[t] / s_sum : 0.0f;
  dt[row * SMP_K + t] = t < keep ? si_s[t] : -1;
}

// Every row whose upper bound lq + E ||x|| reaches the bound: its fp16 logit and row into the row's candidate list
// (only surviving v >= L are written to cand, keeping topk_list's input tiny; raw rescored counts go to cest[row]
// for head_mode). Uses 1-row/SG path for sparse chunks (n < 4) and 4-row/SG batching for dense chunks. Grid (nch, rows).
kernel void head_rescore_k(device const float* lq [[buffer(0)]], device const half* E [[buffer(1)]], device const float2* hb [[buffer(2)]],
                           device const half* W [[buffer(3)]], device const half* x [[buffer(4)]], constant Dims& p [[buffer(5)]],
                           device float2* cand [[buffer(6)]], device atomic_uint* cest [[buffer(7)]], device atomic_uint* ccnt [[buffer(8)]],
                           uint2 gr [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup uint list[HC + 4];
  threadgroup float2 keep_buf[HC + 4];
  threadgroup atomic_uint count, nkeep;
  threadgroup uint base;
  const uint g = gr.x, row = gr.y;
  lq += size_t(row) * p.N, x += size_t(row) * p.K;
  const float L = hb[row].x, r = hb[row].y;
  const uint i = g * HC + t;
  if (t == 0u) {
    atomic_store_explicit(&count, 0u, memory_order_relaxed);
    atomic_store_explicit(&nkeep, 0u, memory_order_relaxed);
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (i < p.N && lq[i] + float(E[i]) * r >= L) list[atomic_fetch_add_explicit(&count, 1u, memory_order_relaxed)] = i;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint n = atomic_load_explicit(&count, memory_order_relaxed);
  if (n == 0u) return;
  if (t == 0u) atomic_fetch_add_explicit(&cest[row], n, memory_order_relaxed);
  if (n < 4u) {
    if (sg < n) {
      const uint row_id = list[sg];
      const float v = fp16_dot(W, x, p.K, row_id, lane);
      if (lane == 0u && v >= L) {
        const uint pos = atomic_fetch_add_explicit(&nkeep, 1u, memory_order_relaxed);
        keep_buf[pos] = float2(v, as_type<float>(int(row_id)));
      }
    }
  } else {
    for (uint c = 4u * sg; c < n; c += 32u) {
      const uint4 rows = uint4(list[c], list[min(c + 1u, n - 1u)], list[min(c + 2u, n - 1u)], list[min(c + 3u, n - 1u)]);
      const float4 vs = fp16_dot4(W, x, p.K, rows, lane);
      if (lane == 0u) {
        if (vs.x >= L) keep_buf[atomic_fetch_add_explicit(&nkeep, 1u, memory_order_relaxed)] = float2(vs.x, as_type<float>(int(rows.x)));
        if (c + 1u < n && vs.y >= L) keep_buf[atomic_fetch_add_explicit(&nkeep, 1u, memory_order_relaxed)] = float2(vs.y, as_type<float>(int(rows.y)));
        if (c + 2u < n && vs.z >= L) keep_buf[atomic_fetch_add_explicit(&nkeep, 1u, memory_order_relaxed)] = float2(vs.z, as_type<float>(int(rows.z)));
        if (c + 3u < n && vs.w >= L) keep_buf[atomic_fetch_add_explicit(&nkeep, 1u, memory_order_relaxed)] = float2(vs.w, as_type<float>(int(rows.w)));
      }
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const uint nk = atomic_load_explicit(&nkeep, memory_order_relaxed);
  if (nk == 0u) return;
  if (t == 0u) base = atomic_fetch_add_explicit(&ccnt[row], nk, memory_order_relaxed);
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t < nk && base + t < CAPC) cand[size_t(row) * CAPC + base + t] = keep_buf[t];
}

// A verify's rows from their full fp16 logits lg [row][N] (hgemm_vk_f32, the tied embedding): every token that can be
// in the row's top-k into the row's candidate list, for topk_list. Grid rows, 1024 threads.
kernel void head_full_k(device const float* lg [[buffer(0)]], device float2* cand [[buffer(1)]], device uint* ccnt [[buffer(2)]],
                        device const half* E [[buffer(3)]], device const float* xnorm [[buffer(4)]], device uint* cest [[buffer(5)]],
                        constant Dims& p [[buffer(6)]], ST_PARAM,
                        uint row [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]) {
  threadgroup atomic_uint rhist[256], count;
  threadgroup uint cnt[32], s_bin, s_above;
  threadgroup float red[32];
  lg += size_t(row) * p.N, cand += size_t(row) * CAPC;
  float best = -INFINITY;
  for (uint i = t; i < p.N; i += 1024u) best = max(best, lg[i]);
  const uint key = fkey(best);
  const float pen = as_type<float>(st[ST_PEN]);
  const uint k = clamp(uint(st[ST_TOPK]), 1u, SMP_K), nh = pen != 0 ? min(uint(st[ST_PEN_N]), 256u) : 0u;
  const uint want = min(k + nh, min(p.N, 1024u));
  float top = simd_max(best);
  if (lane == 0u) red[sg] = top;
  if (t < 256u) atomic_store_explicit(&rhist[t], 0u, memory_order_relaxed);
  if (t == 0u) atomic_store_explicit(&count, 0u, memory_order_relaxed);
  threadgroup_barrier(mem_flags::mem_threadgroup);
  uint T = 0u, need = want;
  for (uint pass = 0; pass < 4u; ++pass) {
    const uint shift = 24u - 8u * pass;
    const uint mask = pass == 0u ? 0u : ~((1u << (shift + 8u)) - 1u);
    if ((key & mask) == T) atomic_fetch_add_explicit(&rhist[(key >> shift) & 255u], 1u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    radix_step_sg0(rhist, s_bin, s_above, need, sg, lane);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    T |= s_bin << shift;
    need -= s_above;
  }
  for (uint q = 0; q < 32u; ++q) top = max(top, red[q]);
  const float Tc = as_type<float>(st[ST_TEMP]);
  const float L = max(funkey(T), (pen != 0 ? min(top, penalized(top, pen)) : top) - DELTA * Tc);
  const float r = xnorm[row];
  uint est = 0u;
  for (uint i = t; i < p.N; i += 1024u) {
    const float v = lg[i];
    if (v >= L) {
      const uint pos = atomic_fetch_add_explicit(&count, 1u, memory_order_relaxed);
      if (pos < CAPC) cand[pos] = float2(v, as_type<float>(int(i)));
    }
    est += v + float(E[i]) * r >= L;
  }
  est = simd_sum(est);
  if (lane == 0u) cnt[sg] = est;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t != 0u) return;
  ccnt[row] = atomic_load_explicit(&count, memory_order_relaxed);
  uint tot = 0u;
  for (uint q = 0; q < 32u; ++q) tot += cnt[q];
  cest[row] = tot;
}

// Sampling: the drafts are certain (a point mass each), so a draft x after row r is kept with probability p_r(x);
// a rejected one leaves p_r without x (renormalized) for the next child, and a row whose children are all rejected
// draws its token from what is left (speculative sampling with deterministic drafts, over a tree as in SpecInfer).
// tk: the verify rows' tokens (tk[r] = tokens[c + r]), par: each row's parent.
inline int spec_sample(device const int* sw, threadgroup const int* tk, threadgroup const int* par, device const float* dp,
                       device const int* dt, int B, int c, thread int* path, thread int& acc) {
  const uint seed = uint(sw[ST_SEED]);
  int row = 0;
  for (;;) {
    device const float* pr = dp + row * SMP_K;
    device const int* tkr = dt + row * SMP_K;
    float gone = 0;  // the probability of the children rejected so far
    bool rej[SMP_K] = {};
    int next = -1;
    for (int r = 1, draw = 0; r <= B && next < 0; ++r) {
      if (par[r] != row) continue;
      const int x = tk[r];
      uint i = 0;
      while (i < SMP_K && tkr[i] >= 0 && tkr[i] != x) ++i;
      const float px = i < SMP_K && tkr[i] == x && !rej[i] ? pr[i] : 0;
      if (px > 0 && rng_u(seed, uint(c + acc + 1), uint(draw++)) * (1 - gone) < px) next = r;
      else if (px > 0) rej[i] = true, gone += px;
    }
    if (next >= 0) {
      row = path[++acc] = next;
      continue;
    }
    const float u = rng_u(seed, uint(c + acc + 1), 100) * (1 - gone);  // the residual: p_row without the rejected
    float cum = 0;
    int pick = -1;
    for (uint i = 0; i < SMP_K && tkr[i] >= 0; ++i)
      if (!rej[i]) {
        pick = tkr[i];
        if ((cum += pr[i]) > u) break;
      }
    return pick;
  }
}

// ---------------------------------------------------------------- speculative cycles queued on the GPU
// The end of a cycle: keep the drafts the verify agrees with (chain: the longest matching prefix;
// tree: follow the rows whose token is the target's greedy token after their parent), write the
// verify's next token after them, advance the state to the next anchor. Dims.M: draft rows. One thread.
kernel void spec_accept(device int* sw [[buffer(0)]], device int* tokens [[buffer(1)]], device const int* vout [[buffer(2)]],
                        device const int* tr [[buffer(3)]], device int* dtok [[buffer(4)]], constant Dims& p [[buffer(5)]],
                        device const float* dp [[buffer(6)]], device const int* dt [[buffer(7)]],
                        uint t [[thread_position_in_grid]]) {
  // 32 threads load what the decision reads (independent loads in parallel), thread 0 decides
  threadgroup int tk[VMAX + 1], vo[VMAX], par[VMAX], s_c, s_stop, s_done, s_lim, s_eos;
  if (t == 0) s_c = sw[ST_ANCHOR], s_stop = sw[ST_STOP], s_done = sw[ST_DONE], s_lim = sw[ST_LIMIT], s_eos = sw[ST_EOS];
  threadgroup_barrier(mem_flags::mem_threadgroup);
  const int B = int(p.M), c = s_c;
  if (s_stop) return;
  if (int(t) <= B) tk[t] = tokens[c + t];
  if (int(t) < VMAX) vo[t] = vout[t], par[t] = p.tree ? tr[t] : int(t) - 1;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (t != 0) return;
  int acc = 0, row = 0, path[VMAX];
  int sampled = -1;
  if (sw[ST_TEMP] || sw[ST_PEN]) {  // sampling (greedy with a penalty: one-hot distributions, the same path)
    sampled = spec_sample(sw, tk, par, dp, dt, B, c, path, acc);
    row = acc ? path[acc] : 0;
    if (p.tree)
      for (int i = 1; i <= acc; ++i) tokens[c + i] = tk[path[i]];
  } else if (p.tree) {
    for (bool more = true; more;) {
      more = false;
      for (int r = 1; r <= B; ++r)
        if (par[r] == row && tk[r] == vo[row]) { row = path[++acc] = r, more = true; break; }
    }
    for (int i = 1; i <= acc; ++i) tokens[c + i] = tk[path[i]];
  } else
    while (acc < B && tk[1 + acc] == vo[acc]) row = ++acc;
  const int next = sampled >= 0 ? sampled : vo[row];
  tokens[c + acc + 1] = next;
  int done = s_done, stop = 0;
  for (int i = 1; i <= acc + 1; ++i)
    if (++done >= s_lim || (i <= acc ? tk[p.tree ? path[i] : i] : next) == s_eos) { stop = 1; break; }
  const bool moved = p.tree && row != acc;
  if (p.tree)
    for (int i = 0; i <= acc; ++i) sw[ST_PATH + i] = i ? path[i] : 0;
  sw[ST_STOP] = stop, sw[ST_DONE] = done, sw[ST_PREV] = c, sw[ST_KEPT] = acc + 1, sw[ST_MOVED] = moved, sw[ST_ANCHOR] = c + acc + 1;
  sw[ST_CYCLES] += 1, sw[ST_ACCEPTED] += acc + 1, sw[ST_OFFCHAIN] += moved;
  sw[ST_HIST + acc] += 1;  // histogram of accepted drafts per cycle
  dtok[0] = next;
}
