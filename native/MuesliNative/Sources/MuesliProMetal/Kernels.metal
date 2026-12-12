// Muesli Pro / Lite ASR (LFM3-Audio-2B) Metal 4 GPU kernels (macOS 26+, Apple Silicon).
// Adapted from CohereMetal (MIT) for LFM3 hybrid ShortConv + Sliding/Full GQA + Sandwich Norm + Tied 128k LM Head.

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

constant int EPI_SWIGLU   = 1;
constant int EPI_FLOAT    = 2;
constant int EPI_ARGMAX   = 3;

constant int  EPI       [[function_constant(0)]];
constant bool NORM      [[function_constant(4)]];
constant bool NORM_     = is_function_constant_defined(NORM) ? NORM : false;
constant bool TG_CACHE  [[function_constant(5)]];
constant bool TG_CACHE_ = is_function_constant_defined(TG_CACHE) ? TG_CACHE : false;
constant bool SKIP_INV  [[function_constant(6)]];
constant bool SKIP_INV_ = is_function_constant_defined(SKIP_INV) ? SKIP_INV : false;
constant int  G_CONST   [[function_constant(7)]];
constant int  G_CONST_  = is_function_constant_defined(G_CONST) ? G_CONST : 0;

inline float silu(float x) { return x / (1.0f + exp(-x)); }
inline float sigmoid(float x) { return 1.0f / (1.0f + exp(-x)); }

struct GemmParams {
    int M, N, K;
};

struct GemvParams {
    int N, K;
    int M;
    float eps;
};

struct DecState {
    int pos;
    int done;
    int maxLen;
    int cacheStride;
    int eos1; // 124900 <|im_end|>
    int eos2; // 125014 <|text_end|>
};

struct ArgmaxPair {
    float val;
    int idx;
};

struct DispatchIndirectArgs {
    uint x, y, z;
};

inline bool skip_step(device const DecState *st) {
    return st != nullptr && st->done != 0;
}

// ---------------------------------------------------------------------------------------------------------------------
// Metal 4 sequence GEMMs (prefill):
//   - gemm_q8 : Y[M, N] = (X_half[M, K] . W_i8[N, K]^T) * rowScale[n]
//   - gemm_f16: Y[M, N] = (X_half[M, K] . W_half[N, K]^T) (used after dequant_q4 / dequant_q4_g64)
// ---------------------------------------------------------------------------------------------------------------------

template <int TM, int TN, int NSG>
kernel void gemm_q8(device const half *X [[buffer(0)]],
                    device const int8_t *W [[buffer(1)]],
                    device const float *rowScale [[buffer(2)]],
                    device void *out [[buffer(3)]],
                    constant GemmParams &p [[buffer(4)]],
                    uint2 tg [[threadgroup_position_in_grid]])
{
    const bool paired = (EPI == EPI_SWIGLU);
    const int m0 = tg.y * TM, n0 = tg.x * TN;

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>(
        (device int8_t *)W, dextents<int32_t, 2>(p.K, paired ? 2 * p.N : p.N));
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);

    const bool inside = (m0 + TM <= p.M) && (n0 + TN <= p.N);

    if (paired) {
        auto mW2 = tW.slice(0, n0 + p.N);
        auto acc2 = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW2), float>();
        op.run(mX, mW2, acc2);
        device half *Y = (device half *)out;
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            auto idx = acc.get_multidimensional_index(i);
            int n = n0 + idx[0], m = m0 + idx[1];
            if (!inside && (n >= p.N || m >= p.M)) continue;
            float a = acc[i] * rowScale[n];
            float b = acc2[i] * rowScale[n + p.N];
            Y[m * p.N + n] = half(silu(a) * b);
        }
        return;
    }

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (!inside && (n >= p.N || m >= p.M)) continue;
        float y = acc[i] * rowScale[n];
        if (EPI == EPI_FLOAT) {
            ((device float *)out)[m * p.N + n] = y;
        } else {
            ((device half *)out)[m * p.N + n] = half(y);
        }
    }
}

template [[host_name("gemm_q8_32x64_4")]] kernel void gemm_q8<32, 64, 4>(
    device const half *, device const int8_t *, device const float *, device void *, constant GemmParams &, uint2);
template [[host_name("gemm_q8_64x64_4")]] kernel void gemm_q8<64, 64, 4>(
    device const half *, device const int8_t *, device const float *, device void *, constant GemmParams &, uint2);

kernel void dequant_q4(device const uint4 *W [[buffer(0)]],
                       device const half2 *sm [[buffer(1)]],
                       device half4 *out [[buffer(2)]],
                       constant int &K [[buffer(3)]],
                       uint2 gid [[thread_position_in_grid]]) // (g32, row)
{
    const int G = K >> 5;
    const int g = int(gid.x), row = int(gid.y);
    if (g >= G) return;
    const size_t idx = size_t(row) * G + g;
    const uint4 w = W[idx];
    const half2 m = sm[idx];
    const float sc = float(m.x), off = float(m.y);
    const uchar4 b0 = as_type<uchar4>(w.x), b1 = as_type<uchar4>(w.y),
                 b2 = as_type<uchar4>(w.z), b3 = as_type<uchar4>(w.w);
    device half4 *dst = out + idx * 8;
    dst[0] = half4(float4(b0 & 15) * sc + off);
    dst[1] = half4(float4(b1 & 15) * sc + off);
    dst[2] = half4(float4(b2 & 15) * sc + off);
    dst[3] = half4(float4(b3 & 15) * sc + off);
    dst[4] = half4(float4(b0 >> 4) * sc + off);
    dst[5] = half4(float4(b1 >> 4) * sc + off);
    dst[6] = half4(float4(b2 >> 4) * sc + off);
    dst[7] = half4(float4(b3 >> 4) * sc + off);
}

kernel void dequant_q4_g64(device const uint4 *W [[buffer(0)]],
                           device const half2 *sm [[buffer(1)]],
                           device half4 *out [[buffer(2)]],
                           constant int &K [[buffer(3)]],
                           uint2 gid [[thread_position_in_grid]]) // (g64, row)
{
    const int G = K >> 6;
    const int g = int(gid.x), row = int(gid.y);
    if (g >= G) return;
    const size_t idx = size_t(row) * G + g;
    const half2 m = sm[idx];
    const float sc = float(m.x), off = float(m.y);
    const uint4 w0 = W[idx * 2];
    const uint4 w1 = W[idx * 2 + 1];
    device half4 *dst = out + idx * 16;
    const uchar4 a0 = as_type<uchar4>(w0.x), a1 = as_type<uchar4>(w0.y),
                 a2 = as_type<uchar4>(w0.z), a3 = as_type<uchar4>(w0.w);
    dst[0]  = half4(float4(a0 & 15) * sc + off);
    dst[1]  = half4(float4(a1 & 15) * sc + off);
    dst[2]  = half4(float4(a2 & 15) * sc + off);
    dst[3]  = half4(float4(a3 & 15) * sc + off);
    dst[4]  = half4(float4(a0 >> 4) * sc + off);
    dst[5]  = half4(float4(a1 >> 4) * sc + off);
    dst[6]  = half4(float4(a2 >> 4) * sc + off);
    dst[7]  = half4(float4(a3 >> 4) * sc + off);
    const uchar4 b0 = as_type<uchar4>(w1.x), b1 = as_type<uchar4>(w1.y),
                 b2 = as_type<uchar4>(w1.z), b3 = as_type<uchar4>(w1.w);
    dst[8]  = half4(float4(b0 & 15) * sc + off);
    dst[9]  = half4(float4(b1 & 15) * sc + off);
    dst[10] = half4(float4(b2 & 15) * sc + off);
    dst[11] = half4(float4(b3 & 15) * sc + off);
    dst[12] = half4(float4(b0 >> 4) * sc + off);
    dst[13] = half4(float4(b1 >> 4) * sc + off);
    dst[14] = half4(float4(b2 >> 4) * sc + off);
    dst[15] = half4(float4(b3 >> 4) * sc + off);
}

template <int TM, int TN, int NSG>
kernel void gemm_f16(device const half *X [[buffer(0)]],
                     device const half *W [[buffer(1)]],
                     device void *out [[buffer(2)]],
                     constant GemmParams &p [[buffer(3)]],
                     uint2 tg [[threadgroup_position_in_grid]])
{
    const bool paired = (EPI == EPI_SWIGLU);
    const int m0 = tg.y * TM, n0 = tg.x * TN;

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device half, dextents<int32_t, 2>, tensor_inline>(
        (device half *)W, dextents<int32_t, 2>(p.K, paired ? 2 * p.N : p.N));
    constexpr auto desc = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mX = tX.slice(0, m0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);

    const bool inside = (m0 + TM <= p.M) && (n0 + TN <= p.N);

    if (paired) {
        auto mW2 = tW.slice(0, n0 + p.N);
        auto acc2 = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW2), float>();
        op.run(mX, mW2, acc2);
        device half *Y = (device half *)out;
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            auto idx = acc.get_multidimensional_index(i);
            int n = n0 + idx[0], m = m0 + idx[1];
            if (!inside && (n >= p.N || m >= p.M)) continue;
            Y[m * p.N + n] = half(silu(acc[i]) * acc2[i]);
        }
        return;
    }

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        int n = n0 + idx[0], m = m0 + idx[1];
        if (!inside && (n >= p.N || m >= p.M)) continue;
        if (EPI == EPI_FLOAT) {
            ((device float *)out)[m * p.N + n] = acc[i];
        } else {
            ((device half *)out)[m * p.N + n] = half(acc[i]);
        }
    }
}

template [[host_name("gemm_f16_64x128_4")]] kernel void gemm_f16<64, 128, 4>(
    device const half *, device const half *, device void *, constant GemmParams &, uint2);

// ---------------------------------------------------------------------------------------------------------------------
// RMSNorm kernels (fp32 -> fp16 for prefill, and fused sandwich norm + residual add: x += RMSNorm(r, w)).
// ---------------------------------------------------------------------------------------------------------------------

kernel void rmsnorm_rows(device const float *x [[buffer(0)]],
                         device const float *w [[buffer(1)]],
                         device half *y [[buffer(2)]],
                         constant int &D [[buffer(3)]],
                         constant float &eps [[buffer(4)]],
                         uint row [[threadgroup_position_in_grid]],
                         uint tid [[thread_index_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8];
    device const float4 *x4 = (device const float4 *)(x + size_t(row) * D);
    device const float4 *w4 = (device const float4 *)w;
    device half4 *y4 = (device half4 *)(y + size_t(row) * D);
    const int D4 = D / 4;
    float ss = 0;
    for (int i = int(tid); i < D4; i += 256) {
        const float4 v = x4[i];
        ss += dot(v, v);
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = lane < 8 ? part[lane] : 0.0f;
    total = simd_sum(total);
    if (sg == 0 && lane == 0) part[0] = rsqrt(total / float(D) + eps);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float inv = part[0];
    for (int i = int(tid); i < D4; i += 256) {
        y4[i] = half4(x4[i] * inv * w4[i]);
    }
}

kernel void rmsnorm_residual_add(device float *x [[buffer(0)]],
                                 device const float *r [[buffer(1)]],
                                 device const float *w [[buffer(2)]],
                                 device const DecState *st [[buffer(3)]],
                                 constant int &D [[buffer(4)]],
                                 constant float &eps [[buffer(5)]],
                                 uint row [[threadgroup_position_in_grid]],
                                 uint tid [[thread_index_in_threadgroup]],
                                 uint lane [[thread_index_in_simdgroup]],
                                 uint sg [[simdgroup_index_in_threadgroup]])
{
    if (skip_step(st)) return;
    threadgroup float part[8];
    device float4 *x4 = (device float4 *)(x + size_t(row) * D);
    device const float4 *r4 = (device const float4 *)(r + size_t(row) * D);
    device const float4 *w4 = (device const float4 *)w;
    const int D4 = D / 4;
    float ss = 0;
    for (int i = int(tid); i < D4; i += 256) {
        const float4 v = r4[i];
        ss += dot(v, v);
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float total = lane < 8 ? part[lane] : 0.0f;
    total = simd_sum(total);
    if (sg == 0 && lane == 0) part[0] = rsqrt(total / float(D) + eps);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float inv = part[0];
    for (int i = int(tid); i < D4; i += 256) {
        x4[i] += r4[i] * inv * w4[i];
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Single-token GEMVs (q8, q4_g32, q4_g64) with fused RMSNorm, EPI_SWIGLU, and EPI_ARGMAX (suppressing audio tokens).
// ---------------------------------------------------------------------------------------------------------------------

template <int LANES>
inline float lane_sum(float v) {
    if (LANES == 32) return simd_sum(v);
    if (LANES >= 16) v += simd_shuffle_xor(v, 8);
    if (LANES >= 8)  v += simd_shuffle_xor(v, 4);
    v += simd_shuffle_xor(v, 2);
    v += simd_shuffle_xor(v, 1);
    return v;
}

template <int GV_ROWS, int LANES = 32>
inline void gemv_store_1(thread float (&acc)[GV_ROWS], thread float (&acc2)[GV_ROWS], float ss,
                         device void *out, constant GemvParams &p, int row0, uint lane, uint slane,
                         uint sg, uint nsg, uint tg, threadgroup ArgmaxPair *tgArg, float invPre = -1.0f)
{
    if (EPI == EPI_ARGMAX) {
        const float inv = SKIP_INV_ ? 1.0f : ((invPre >= 0.0f) ? invPre : (NORM_ ? rsqrt(lane_sum<LANES>(ss) / p.K + p.eps) : 1.0f));
        float best = -INFINITY;
        int bestIdx = 0x7FFFFFFF;
        for (int r = 0; r < GV_ROWS; ++r) {
            const float a = lane_sum<LANES>(acc[r]) * inv;
            const int n = row0 + r;
            // Suppress audio special tokens [125012, 125015, 125031, 125032]; p.N = 125015 excludes >= 125015.
            if (slane == 0 && n < p.N && n != 125012) {
                if (a > best || (a == best && n < bestIdx)) { best = a; bestIdx = n; }
            }
        }
        for (int off = 16; off >= LANES; off >>= 1) {
            const float ov = simd_shuffle_down(best, off);
            const int oi = simd_shuffle_down(bestIdx, off);
            if (ov > best || (ov == best && oi < bestIdx)) { best = ov; bestIdx = oi; }
        }
        if (nsg == 1) {
            if (lane == 0) ((device ArgmaxPair *)out)[tg] = { best, bestIdx };
            return;
        }
        if (lane == 0) tgArg[sg] = { best, bestIdx };
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (sg == 0) {
            float v = lane < nsg ? tgArg[lane].val : -INFINITY;
            int idx = lane < nsg ? tgArg[lane].idx : 0x7FFFFFFF;
            for (int off = 4; off > 0; off >>= 1) {
                const float ov = simd_shuffle_down(v, off);
                const int oi = simd_shuffle_down(idx, off);
                if (ov > v || (ov == v && oi < idx)) { v = ov; idx = oi; }
            }
            if (lane == 0) ((device ArgmaxPair *)out)[tg] = { v, idx };
        }
        return;
    }
    const bool paired = (EPI == EPI_SWIGLU);
    const float inv = (invPre >= 0.0f) ? invPre : (NORM_ ? rsqrt(lane_sum<LANES>(ss) / p.K + p.eps) : 1.0f);
    for (int r = 0; r < GV_ROWS; ++r) {
        const float a = lane_sum<LANES>(acc[r]) * inv;
        const float b = paired ? lane_sum<LANES>(acc2[r]) * inv : 0.0f;
        if (slane != 0) continue;
        const int n = row0 + r;
        if (n >= p.N) continue;
        if (EPI == EPI_SWIGLU) ((device half *)out)[n] = half(silu(a) * b);
        else if (EPI == EPI_FLOAT) ((device float *)out)[n] = a;
        else ((device half *)out)[n] = half(a);
    }
}

template <int GV_ROWS>
kernel void gemv_q8(device const char *W [[buffer(0)]],
                    device const void *xin [[buffer(1)]],
                    device const float *rowScale [[buffer(2)]],
                    device void *out [[buffer(3)]],
                    constant GemvParams &p [[buffer(4)]],
                    device const DecState *st [[buffer(5)]],
                    device const float *normW [[buffer(6)]],
                    uint tg [[threadgroup_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]],
                    uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    threadgroup ArgmaxPair tgArg[8];
    const bool paired = (EPI == EPI_SWIGLU);
    const int row0 = (int(tg * nsg + sg)) * GV_ROWS;
    if (row0 >= p.N && EPI != EPI_ARGMAX) return;
    float acc[GV_ROWS], acc2[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }
    float ss = 0;
    if (row0 < p.N) {
        for (int k = int(lane) * 16; k < p.K; k += 512) {
            float4 x0, x1, x2, x3;
            if (NORM_) {
                device const float4 *xf = (device const float4 *)((device const float *)xin + k);
                x0 = xf[0]; x1 = xf[1]; x2 = xf[2]; x3 = xf[3];
                if (!(EPI == EPI_ARGMAX && SKIP_INV_)) ss += dot(x0, x0) + dot(x1, x1) + dot(x2, x2) + dot(x3, x3);
                device const float4 *nw = (device const float4 *)(normW + k);
                x0 *= nw[0]; x1 *= nw[1]; x2 *= nw[2]; x3 *= nw[3];
            } else {
                device const half4 *xh = (device const half4 *)((device const half *)xin + k);
                x0 = float4(xh[0]); x1 = float4(xh[1]); x2 = float4(xh[2]); x3 = float4(xh[3]);
            }
            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                if (row0 + r >= p.N) continue;
                for (int half_ = 0; half_ < (paired ? 2 : 1); ++half_) {
                    const size_t row = size_t(row0 + r + half_ * p.N);
                    const uint4 w = *(device const uint4 *)(W + row * size_t(p.K) + k);
                    const float d = dot(float4(as_type<char4>(w.x)), x0) + dot(float4(as_type<char4>(w.y)), x1)
                                  + dot(float4(as_type<char4>(w.z)), x2) + dot(float4(as_type<char4>(w.w)), x3);
                    if (half_ == 0) acc[r] += d; else acc2[r] += d;
                }
            }
        }
        _Pragma("unroll")
        for (int r = 0; r < GV_ROWS; ++r) {
            if (row0 + r >= p.N) continue;
            acc[r] *= rowScale[row0 + r];
            if (paired) acc2[r] *= rowScale[row0 + r + p.N];
        }
    }
    gemv_store_1<GV_ROWS, 32>(acc, acc2, ss, out, p, row0, lane, lane, sg, nsg, tg, tgArg);
}

template [[host_name("gemv_q8_r2")]] kernel void gemv_q8<2>(
    device const char *, device const void *, device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, uint, uint, uint, uint);

// Fast half4 q8 GEMV for wide-K non-normed projections (w2: 2048x7680).
template <int GV_ROWS, int LANES = 32>
kernel void gemv_q8_fast(device const char *W [[buffer(0)]],
                         device const void *xin [[buffer(1)]],
                         device const float *rowScale [[buffer(2)]],
                         device void *out [[buffer(3)]],
                         constant GemvParams &p [[buffer(4)]],
                         device const DecState *st [[buffer(5)]],
                         device const float *normW [[buffer(6)]],
                         threadgroup half4 *tgX [[threadgroup(0)]],
                         uint tg [[threadgroup_position_in_grid]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]],
                         uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    threadgroup ArgmaxPair tgArg[8];
    constexpr int SUBS = 32 / LANES;
    const uint sub = lane / LANES, slane = lane % LANES;
    const int row0 = (int((tg * nsg + sg) * SUBS + sub)) * GV_ROWS;
    if (row0 >= p.N && EPI != EPI_ARGMAX) return;
    const int K = (G_CONST_ > 0) ? (G_CONST_ * 32) : p.K;
    (void)normW; (void)tgX;

    float acc[GV_ROWS], acc2[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }

    if (row0 < p.N) {
        constexpr int STEP = LANES * 16;
        for (int k = int(slane) * 16; k < K; k += STEP) {
            device const half4 *xh = (device const half4 *)((device const half *)xin + k);
            const half4 x0 = xh[0], x1 = xh[1], x2 = xh[2], x3 = xh[3];
            uint4 wg[GV_ROWS];
            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                if (row0 + r < p.N) {
                    wg[r] = *(device const uint4 *)(W + size_t(row0 + r) * size_t(K) + k);
                }
            }
            _Pragma("unroll")
            for (int r = 0; r < GV_ROWS; ++r) {
                if (row0 + r < p.N) {
                    const uint4 w = wg[r];
                    half4 s = half4(as_type<char4>(w.x)) * x0;
                    s = fma(half4(as_type<char4>(w.y)), x1, s);
                    s = fma(half4(as_type<char4>(w.z)), x2, s);
                    s = fma(half4(as_type<char4>(w.w)), x3, s);
                    float4 sf = float4(s);
                    acc[r] += (sf.x + sf.y) + (sf.z + sf.w);
                }
            }
        }
        _Pragma("unroll")
        for (int r = 0; r < GV_ROWS; ++r) {
            if (row0 + r < p.N) acc[r] *= rowScale[row0 + r];
        }
    }
    gemv_store_1<GV_ROWS, LANES>(acc, acc2, 0.0f, out, p, row0, lane, slane, sg, nsg, tg, tgArg, 1.0f);
}

template [[host_name("gemv_q8f_r2_l32")]] kernel void gemv_q8_fast<2, 32>(
    device const char *, device const void *, device const float *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup half4 *, uint, uint, uint, uint);

inline float q4_dot_half4(uint4 w, thread const half4 *xh) {
    const uchar4 l0 = as_type<uchar4>(w.x & 0x0F0F0F0Fu), l1 = as_type<uchar4>(w.y & 0x0F0F0F0Fu),
                 l2 = as_type<uchar4>(w.z & 0x0F0F0F0Fu), l3 = as_type<uchar4>(w.w & 0x0F0F0F0Fu);
    const uchar4 h0 = as_type<uchar4>(w.x & 0xF0F0F0F0u), h1 = as_type<uchar4>(w.y & 0xF0F0F0F0u),
                 h2 = as_type<uchar4>(w.z & 0xF0F0F0F0u), h3 = as_type<uchar4>(w.w & 0xF0F0F0F0u);
    half4 s0 = half4(l0) * xh[0];
    half4 s1 = half4(h0) * xh[4];
    s0 = fma(half4(l1), xh[1], s0);
    s1 = fma(half4(h1), xh[5], s1);
    s0 = fma(half4(l2), xh[2], s0);
    s1 = fma(half4(h2), xh[6], s1);
    s0 = fma(half4(l3), xh[3], s0);
    s1 = fma(half4(h3), xh[7], s1);
    float4 f = float4(s0) + float4(s1);
    return (f.x + f.y) + (f.z + f.w);
}

// Group-32 affine 4-bit GEMV.
template <int GV_ROWS>
inline void q4_accum_group(device const uint4 *W, device const half2 *sm,
                           device const void *xin, device const float *normW,
                           threadgroup const half4 *xs4, threadgroup const float *xsum_tg,
                           int G, int N, int row0, int g, bool paired, bool needNormSS,
                           thread float (&acc)[GV_ROWS], thread float (&acc2)[GV_ROWS], thread float &ss0)
{
    half4 xh[8];
    float xsum;
    if (TG_CACHE_) {
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) xh[i] = xs4[i * (G + 1) + g];
        xsum = xsum_tg[g];
    } else if (NORM_) {
        device const float4 *xf = (device const float4 *)((device const float *)xin + g * 32);
        device const float4 *nw = (device const float4 *)(normW + g * 32);
        float4 xs = 0;
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            float4 v = xf[i];
            if (needNormSS) ss0 += dot(v, v);
            v *= nw[i]; xs += v;
            xh[i] = half4(i >= 4 ? v * 0.0625f : v);
        }
        xsum = xs.x + xs.y + xs.z + xs.w;
    } else {
        device const half4 *xp = (device const half4 *)((device const half *)xin + g * 32);
        float4 xs = 0;
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            xh[i] = xp[i]; xs += float4(xh[i]);
            if (i >= 4) xh[i] *= half(0.0625f);
        }
        xsum = xs.x + xs.y + xs.z + xs.w;
    }
    uint4 wg[GV_ROWS], wu[GV_ROWS];
    half2 mg[GV_ROWS], mu[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) {
        if (row0 + r < N) {
            const size_t row = size_t(row0 + r);
            wg[r] = W[row * G + g];
            mg[r] = sm[row * G + g];
            if (paired) {
                wu[r] = W[(row + size_t(N)) * G + g];
                mu[r] = sm[(row + size_t(N)) * G + g];
            }
        }
    }
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) {
        if (row0 + r < N) {
            const float2 m = float2(mg[r]);
            acc[r] += m.x * q4_dot_half4(wg[r], xh) + m.y * xsum;
            if (paired) {
                const float2 m2 = float2(mu[r]);
                acc2[r] += m2.x * q4_dot_half4(wu[r], xh) + m2.y * xsum;
            }
        }
    }
}

template <int GV_ROWS, int LANES = 32>
kernel void gemv_q4(device const uint4 *W [[buffer(0)]],
                    device const void *xin [[buffer(1)]],
                    device const half2 *sm [[buffer(2)]],
                    device void *out [[buffer(3)]],
                    constant GemvParams &p [[buffer(4)]],
                    device const DecState *st [[buffer(5)]],
                    device const float *normW [[buffer(6)]],
                    threadgroup float *tgBuf [[threadgroup(0)]],
                    uint tg [[threadgroup_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]],
                    uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    threadgroup ArgmaxPair tgArg[8];
    constexpr int SUBS = 32 / LANES;
    const bool paired = (EPI == EPI_SWIGLU);
    const uint sub = lane / LANES, slane = lane % LANES;
    const int row0 = (int((tg * nsg + sg) * SUBS + sub)) * GV_ROWS;
    if (!TG_CACHE_ && row0 >= p.N && EPI != EPI_ARGMAX) return;
    const bool activeRow = row0 < p.N;
    const int G = (G_CONST_ > 0) ? G_CONST_ : (p.K / 32), K = G * 32;
    const bool needNormSS = NORM_ && !(EPI == EPI_ARGMAX && SKIP_INV_);

    float invPre = -1.0f;
    threadgroup half4 *xs4 = (threadgroup half4 *)tgBuf;
    threadgroup float *xsum_tg = tgBuf + 16 * (G + 1);
    threadgroup float *tg_part = xsum_tg + G;
    if (TG_CACHE_) {
        const uint tid = sg * 32 + lane, tpg = nsg * 32;
        float ss_loc = 0;
        for (int i = int(tid) * 4; i < K; i += int(tpg) * 4) {
            float4 v;
            if (NORM_) {
                v = *(device const float4 *)((device const float *)xin + i);
                if (needNormSS) ss_loc += dot(v, v);
                v *= *(device const float4 *)(normW + i);
            } else {
                v = float4(*(device const half4 *)((device const half *)xin + i));
            }
            float xsum4 = v.x + v.y + v.z + v.w;
            xsum4 += simd_shuffle_xor(xsum4, 4);
            xsum4 += simd_shuffle_xor(xsum4, 2);
            xsum4 += simd_shuffle_xor(xsum4, 1);
            if ((lane & 7) == 0) xsum_tg[i >> 5] = xsum4;
            if (lane & 4) v *= 0.0625f;
            xs4[(lane & 7) * (G + 1) + (i >> 5)] = half4(v);
        }
        if (needNormSS) {
            ss_loc = simd_sum(ss_loc);
            if (lane == 0) tg_part[sg] = ss_loc;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (needNormSS) {
            float s = (lane < nsg) ? tg_part[lane] : 0.0f;
            invPre = rsqrt(simd_sum(s) / float(K) + p.eps);
        } else {
            invPre = 1.0f;
        }
    }
    float acc[GV_ROWS], acc2[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }
    float ss0 = 0;
    if (activeRow) {
        const int nIter = (G_CONST_ > 0 && (G_CONST_ % LANES) == 0) ? (G_CONST_ / LANES) : 0;
        if (nIter > 0) {
            _Pragma("unroll")
            for (int it = 0; it < nIter; ++it) {
                q4_accum_group<GV_ROWS>(W, sm, xin, normW, xs4, xsum_tg, G, p.N, row0, it * LANES + int(slane),
                                        paired, needNormSS, acc, acc2, ss0);
            }
        } else {
            for (int g = int(slane); g < G; g += LANES) {
                q4_accum_group<GV_ROWS>(W, sm, xin, normW, xs4, xsum_tg, G, p.N, row0, g,
                                        paired, needNormSS, acc, acc2, ss0);
            }
        }
    }
    gemv_store_1<GV_ROWS, LANES>(acc, acc2, ss0, out, p, row0, lane, slane, sg, nsg, tg, tgArg, invPre);
}

template [[host_name("gemv_q4_r1_l32")]] kernel void gemv_q4<1, 32>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r2_l32")]] kernel void gemv_q4<2, 32>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_r1_l16")]] kernel void gemv_q4<1, 16>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);

// Group-64 affine 4-bit GEMV (4.5 bits/weight, lossless with MLX 4-bit g=64).
template <int GV_ROWS>
inline void q4_g64_accum_group(device const uint4 *W, device const half2 *sm,
                               device const void *xin, device const float *normW,
                               threadgroup const half4 *xs4, threadgroup const float *xsum_tg,
                               int G, int N, int row0, int g, bool paired, bool needNormSS,
                               thread float (&acc)[GV_ROWS], thread float (&acc2)[GV_ROWS], thread float &ss0)
{
    half4 xh0[8], xh1[8];
    float xsum;
    if (TG_CACHE_) {
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) xh0[i] = xs4[i * (G + 1) + g];
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) xh1[i] = xs4[(i + 8) * (G + 1) + g];
        xsum = xsum_tg[g];
    } else if (NORM_) {
        device const float4 *xf = (device const float4 *)((device const float *)xin + g * 64);
        device const float4 *nw = (device const float4 *)(normW + g * 64);
        float4 xs = 0;
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            float4 v = xf[i];
            if (needNormSS) ss0 += dot(v, v);
            v *= nw[i]; xs += v;
            xh0[i] = half4(i >= 4 ? v * 0.0625f : v);
        }
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            float4 v = xf[i + 8];
            if (needNormSS) ss0 += dot(v, v);
            v *= nw[i + 8]; xs += v;
            xh1[i] = half4(i >= 4 ? v * 0.0625f : v);
        }
        xsum = xs.x + xs.y + xs.z + xs.w;
    } else {
        device const half4 *xp = (device const half4 *)((device const half *)xin + g * 64);
        float4 xs = 0;
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            xh0[i] = xp[i]; xs += float4(xh0[i]);
            if (i >= 4) xh0[i] *= half(0.0625f);
        }
        _Pragma("unroll")
        for (int i = 0; i < 8; ++i) {
            xh1[i] = xp[i + 8]; xs += float4(xh1[i]);
            if (i >= 4) xh1[i] *= half(0.0625f);
        }
        xsum = xs.x + xs.y + xs.z + xs.w;
    }
    uint4 wg0[GV_ROWS], wg1[GV_ROWS], wu0[GV_ROWS], wu1[GV_ROWS];
    half2 mg[GV_ROWS], mu[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) {
        if (row0 + r < N) {
            const size_t idx = size_t(row0 + r) * G + g;
            wg0[r] = W[idx * 2];
            wg1[r] = W[idx * 2 + 1];
            mg[r] = sm[idx];
            if (paired) {
                const size_t idx2 = size_t(row0 + r + N) * G + g;
                wu0[r] = W[idx2 * 2];
                wu1[r] = W[idx2 * 2 + 1];
                mu[r] = sm[idx2];
            }
        }
    }
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) {
        if (row0 + r < N) {
            const float2 m = float2(mg[r]);
            acc[r] += m.x * (q4_dot_half4(wg0[r], xh0) + q4_dot_half4(wg1[r], xh1)) + m.y * xsum;
            if (paired) {
                const float2 m2 = float2(mu[r]);
                acc2[r] += m2.x * (q4_dot_half4(wu0[r], xh0) + q4_dot_half4(wu1[r], xh1)) + m2.y * xsum;
            }
        }
    }
}

template <int GV_ROWS, int LANES = 32>
kernel void gemv_q4_g64(device const uint4 *W [[buffer(0)]],
                        device const void *xin [[buffer(1)]],
                        device const half2 *sm [[buffer(2)]],
                        device void *out [[buffer(3)]],
                        constant GemvParams &p [[buffer(4)]],
                        device const DecState *st [[buffer(5)]],
                        device const float *normW [[buffer(6)]],
                        threadgroup float *tgBuf [[threadgroup(0)]],
                        uint tg [[threadgroup_position_in_grid]],
                        uint lane [[thread_index_in_simdgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]],
                        uint nsg [[simdgroups_per_threadgroup]])
{
    if (skip_step(st)) return;
    threadgroup ArgmaxPair tgArg[8];
    constexpr int SUBS = 32 / LANES;
    const bool paired = (EPI == EPI_SWIGLU);
    const uint sub = lane / LANES, slane = lane % LANES;
    const int row0 = (int((tg * nsg + sg) * SUBS + sub)) * GV_ROWS;
    if (!TG_CACHE_ && row0 >= p.N && EPI != EPI_ARGMAX) return;
    const bool activeRow = row0 < p.N;
    const int G = (G_CONST_ > 0) ? G_CONST_ : (p.K >> 6), K = G << 6;
    const bool needNormSS = NORM_ && !(EPI == EPI_ARGMAX && SKIP_INV_);

    float invPre = -1.0f;
    threadgroup half4 *xs4 = (threadgroup half4 *)tgBuf;
    threadgroup float *xsum_tg = tgBuf + 32 * (G + 1);
    threadgroup float *tg_part = xsum_tg + G;
    if (TG_CACHE_) {
        const uint tid = sg * 32 + lane, tpg = nsg * 32;
        float ss_loc = 0;
        for (int i = int(tid) * 4; i < K; i += int(tpg) * 4) {
            float4 v;
            if (NORM_) {
                v = *(device const float4 *)((device const float *)xin + i);
                if (needNormSS) ss_loc += dot(v, v);
                v *= *(device const float4 *)(normW + i);
            } else {
                v = float4(*(device const half4 *)((device const half *)xin + i));
            }
            float xsum16 = v.x + v.y + v.z + v.w;
            xsum16 += simd_shuffle_xor(xsum16, 8);
            xsum16 += simd_shuffle_xor(xsum16, 4);
            xsum16 += simd_shuffle_xor(xsum16, 2);
            xsum16 += simd_shuffle_xor(xsum16, 1);
            if ((lane & 15) == 0) xsum_tg[i >> 6] = xsum16;
            if (lane & 4) v *= 0.0625f;
            xs4[(lane & 15) * (G + 1) + (i >> 6)] = half4(v);
        }
        if (needNormSS) {
            ss_loc = simd_sum(ss_loc);
            if (lane == 0) tg_part[sg] = ss_loc;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (needNormSS) {
            float s = (lane < nsg) ? tg_part[lane] : 0.0f;
            invPre = rsqrt(simd_sum(s) / float(K) + p.eps);
        } else {
            invPre = 1.0f;
        }
    }
    float acc[GV_ROWS], acc2[GV_ROWS];
    _Pragma("unroll")
    for (int r = 0; r < GV_ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }
    float ss0 = 0;
    if (activeRow) {
        const int nIter = (G_CONST_ > 0 && (G_CONST_ % LANES) == 0) ? (G_CONST_ / LANES) : 0;
        if (nIter > 0) {
            _Pragma("unroll")
            for (int it = 0; it < nIter; ++it) {
                q4_g64_accum_group<GV_ROWS>(W, sm, xin, normW, xs4, xsum_tg, G, p.N, row0, it * LANES + int(slane),
                                            paired, needNormSS, acc, acc2, ss0);
            }
        } else {
            for (int g = int(slane); g < G; g += LANES) {
                q4_g64_accum_group<GV_ROWS>(W, sm, xin, normW, xs4, xsum_tg, G, p.N, row0, g,
                                            paired, needNormSS, acc, acc2, ss0);
            }
        }
    }
    gemv_store_1<GV_ROWS, LANES>(acc, acc2, ss0, out, p, row0, lane, slane, sg, nsg, tg, tgArg, invPre);
}

template [[host_name("gemv_q4_g64_r1_l32")]] kernel void gemv_q4_g64<1, 32>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_g64_r2_l32")]] kernel void gemv_q4_g64<2, 32>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);
template [[host_name("gemv_q4_g64_r1_l16")]] kernel void gemv_q4_g64<1, 16>(
    device const uint4 *, device const void *, device const half2 *, device void *, constant GemvParams &, device const DecState *, device const float *, threadgroup float *, uint, uint, uint, uint);

// ---------------------------------------------------------------------------------------------------------------------
// LFM3 ShortConv (13 layers): BCx[M, 6144] -> B*x -> causal depthwise conv1d (k=7) -> *C -> half out[M, 2048].
// ---------------------------------------------------------------------------------------------------------------------

kernel void short_conv_prefill(device const half *bcx [[buffer(0)]],
                               device const float *kernelW [[buffer(1)]],
                               device float *state [[buffer(2)]],
                               device half *out [[buffer(3)]],
                               constant int &M [[buffer(4)]],
                               constant int &D [[buffer(5)]],
                               uint d [[thread_position_in_grid]])
{
    if (int(d) >= D) return;
    float s0 = state[0 * D + d], s1 = state[1 * D + d], s2 = state[2 * D + d],
          s3 = state[3 * D + d], s4 = state[4 * D + d], s5 = state[5 * D + d];
    device const float *kw = kernelW + d * 7;
    const float w0 = kw[0], w1 = kw[1], w2 = kw[2], w3 = kw[3], w4 = kw[4], w5 = kw[5], w6 = kw[6];
    for (int m = 0; m < M; ++m) {
        device const half *row = bcx + size_t(m) * (3 * D);
        const float B = float(row[d]);
        const float C = float(row[D + d]);
        const float x = float(row[2 * D + d]);
        const float bx = B * x;
        const float y = w0 * s0 + w1 * s1 + w2 * s2 + w3 * s3 + w4 * s4 + w5 * s5 + w6 * bx;
        out[size_t(m) * D + d] = half(C * y);
        s0 = s1; s1 = s2; s2 = s3; s3 = s4; s4 = s5; s5 = bx;
    }
    state[0 * D + d] = s0; state[1 * D + d] = s1; state[2 * D + d] = s2;
    state[3 * D + d] = s3; state[4 * D + d] = s4; state[5 * D + d] = s5;
}

kernel void short_conv_step(device const half *bcx [[buffer(0)]],
                            device const float *kernelW [[buffer(1)]],
                            device float *state [[buffer(2)]],
                            device half *out [[buffer(3)]],
                            device const DecState *st [[buffer(4)]],
                            constant int &D [[buffer(5)]],
                            uint d [[thread_position_in_grid]])
{
    if (skip_step(st) || int(d) >= D) return;
    const float s0 = state[0 * D + d], s1 = state[1 * D + d], s2 = state[2 * D + d],
                s3 = state[3 * D + d], s4 = state[4 * D + d], s5 = state[5 * D + d];
    device const float *kw = kernelW + d * 7;
    const float B = float(bcx[d]);
    const float C = float(bcx[D + d]);
    const float x = float(bcx[2 * D + d]);
    const float bx = B * x;
    const float y = kw[0] * s0 + kw[1] * s1 + kw[2] * s2 + kw[3] * s3 + kw[4] * s4 + kw[5] * s5 + kw[6] * bx;
    out[d] = half(C * y);
    state[0 * D + d] = s1; state[1 * D + d] = s2; state[2 * D + d] = s3;
    state[3 * D + d] = s4; state[4 * D + d] = s5; state[5 * D + d] = bx;
}

// ---------------------------------------------------------------------------------------------------------------------
// LFM3 Attention (16 Q heads, 4 KV heads, HD=128, Q/K RMSNorm, Proportional/Full RoPE, Sliding/Full GQA, Sigmoid Gate).
// ---------------------------------------------------------------------------------------------------------------------

constant float ATTN_SCALE_LOG2 = 0.08838834764831844f * M_LOG2E_F; // rsqrt(128) * log2(e)

inline void norm_rope128(device const half *v, device const float *w, device const float2 *cosSin,
                         int pos, float eps, uint lane, thread float *x)
{
    constexpr int HD = 128, PER = 4, HALF = 64;
    float ss = 0;
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + eps);
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) x[i] *= r * w[lane + 32 * i];
    const device float2 *cs = cosSin + size_t(pos) * HALF;
    const float2 cs0 = cs[lane];
    const float2 cs1 = cs[lane + 32];
    const float x0 = x[0], x1 = x[1], x2 = x[2], x3 = x[3];
    x[0] = x0 * cs0.x - x2 * cs0.y;
    x[1] = x1 * cs1.x - x3 * cs1.y;
    x[2] = x2 * cs0.x + x0 * cs0.y;
    x[3] = x3 * cs1.x + x1 * cs1.y;
}

template <int NSG>
inline float attend_dec(threadgroup const float *q, device const half *K, device const half *V, int stride, int nkeys,
                        uint tid, uint lane, uint sg, threadgroup float *red)
{
    const float4 qv = *(threadgroup const float4 *)(q + lane * 4);
    float m = -1e30f, l = 0;
    float4 o = 0;
    for (int j0 = int(sg) * 4; j0 < nkeys; j0 += NSG * 4) {
        float s[4];
        half4 v[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const int j = min(j0 + u, nkeys - 1);
            s[u] = dot(float4(*(device const half4 *)(K + size_t(j) * stride + lane * 4)), qv);
            v[u] = *(device const half4 *)(V + size_t(j) * stride + lane * 4);
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < nkeys ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp2(m - mn);
        l *= corr;
        o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const float pk = exp2(s[u] - mn);
            l += pk;
            o += pk * float4(v[u]);
        }
        m = mn;
    }
    threadgroup float *rm = red + NSG * 128, *rl = rm + NSG;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        const float my_m = lane < NSG ? rm[lane] : -1e30f;
        const float my_l = lane < NSG ? rl[lane] : 0.0f;
        const float M = simd_max(my_m);
        const float w = lane < NSG ? exp2(my_m - M) : 0.0f;
        const float L = simd_sum(w * my_l);
        if (lane < NSG) rm[lane] = w / L;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return 0;
    float acc = 0;
    _Pragma("unroll")
    for (int g = 0; g < NSG; ++g) acc += rm[g] * red[g * 128 + tid];
    return acc;
}

kernel void lfm3_attn_prep(device half *qkvg [[buffer(0)]],
                           device const float *qw [[buffer(1)]],
                           device const float *kw [[buffer(2)]],
                           device const float2 *cosSin [[buffer(3)]],
                           device half *cacheK [[buffer(4)]],
                           device half *cacheV [[buffer(5)]],
                           constant int &startPos [[buffer(6)]],
                           constant int &maxLen [[buffer(7)]],
                           constant float &eps [[buffer(8)]],
                           uint2 tg [[threadgroup_position_in_grid]],
                           uint lane [[thread_index_in_simdgroup]])
{
    constexpr int HD = 128, PER = 4, STRIDE = 3088;
    const int h = int(tg.x), row = int(tg.y), pos = startPos + row;
    const bool isQ = h < 16;
    device half *base = qkvg + size_t(row) * STRIDE;
    device half *v = base + (isQ ? h * HD : 2048 + (h - 16) * HD);
    float x[PER];
    norm_rope128(v, isQ ? qw : kw, cosSin, pos, eps, lane, x);
    if (isQ) {
        for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 16;
        device half *ck = cacheK + size_t(kvh * maxLen + pos) * HD;
        device half *cv = cacheV + size_t(kvh * maxLen + pos) * HD;
        device const half *vv = base + 2560 + kvh * HD;
        for (int i = 0; i < PER; ++i) { ck[lane + 32 * i] = half(x[i]); cv[lane + 32 * i] = vv[lane + 32 * i]; }
    }
}

kernel void lfm3_attn_prefill(device const half *qkvg [[buffer(0)]],
                              device const half *cacheK [[buffer(1)]],
                              device const half *cacheV [[buffer(2)]],
                              device half *out [[buffer(3)]],
                              constant int &startPos [[buffer(4)]],
                              constant int &maxLen [[buffer(5)]],
                              constant int &window [[buffer(6)]],
                              uint2 tg [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]],
                              uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int HD = 128, NSG = 4, STRIDE = 3088;
    threadgroup float q[HD];
    threadgroup float red[NSG * (HD + 2)];
    const int h = int(tg.x), row = int(tg.y), pos = startPos + row;
    device const half *base = qkvg + size_t(row) * STRIDE;
    if (tid < HD) q[tid] = float(base[h * HD + tid]) * ATTN_SCALE_LOG2;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int kvh = h / 4;
    const int totalKeys = pos + 1;
    const int startKey = (window > 0 && totalKeys > window) ? (totalKeys - window) : 0;
    const int nkeys = totalKeys - startKey;
    device const half *K = cacheK + size_t(kvh * maxLen + startKey) * HD;
    device const half *V = cacheV + size_t(kvh * maxLen + startKey) * HD;
    const float o = attend_dec<NSG>(q, K, V, HD, nkeys, tid, lane, sg, red);
    if (tid < HD) {
        const float g = sigmoid(float(base[3072 + h]));
        out[size_t(row) * 2048 + h * HD + tid] = half(o * g);
    }
}

kernel void lfm3_attn_step(device const half *qkvg [[buffer(0)]],
                           device const float *qw [[buffer(1)]],
                           device const float *kw [[buffer(2)]],
                           device const float2 *cosSin [[buffer(3)]],
                           device half *cacheK [[buffer(4)]],
                           device half *cacheV [[buffer(5)]],
                           device const DecState *st [[buffer(6)]],
                           constant int &window [[buffer(7)]],
                           constant float &eps [[buffer(8)]],
                           device half *out [[buffer(9)]],
                           uint h [[threadgroup_position_in_grid]],
                           uint tid [[thread_index_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    if (skip_step(st)) return;
    constexpr int HD = 128, PER = 4, NSG = 4;
    threadgroup float q[HD];
    threadgroup float red[NSG * (HD + 2)];
    const int pos = st->pos;
    const int kvh = int(h) / 4;
    device half *ck = cacheK + size_t(kvh * st->cacheStride) * HD;
    device half *cv = cacheV + size_t(kvh * st->cacheStride) * HD;
    float x[PER];
    if (sg == 0) {
        norm_rope128(qkvg + h * HD, qw, cosSin, pos, eps, lane, x);
        for (int i = 0; i < PER; ++i) q[lane + 32 * i] = x[i] * ATTN_SCALE_LOG2;
    } else if (sg == 1) {
        norm_rope128(qkvg + 2048 + kvh * HD, kw, cosSin, pos, eps, lane, x);
        for (int i = 0; i < PER; ++i) ck[size_t(pos) * HD + lane + 32 * i] = half(x[i]);
    } else if (sg == 2) {
        for (int i = 0; i < PER; ++i) cv[size_t(pos) * HD + lane + 32 * i] = qkvg[2560 + kvh * HD + lane + 32 * i];
    }
    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    const int totalKeys = pos + 1;
    const int startKey = (window > 0 && totalKeys > window) ? (totalKeys - window) : 0;
    const int nkeys = totalKeys - startKey;
    const float o = attend_dec<NSG>(q, ck + size_t(startKey) * HD, cv + size_t(startKey) * HD, HD, nkeys, tid, lane, sg, red);
    if (tid < HD) {
        const float g = sigmoid(float(qkvg[3072 + h]));
        out[h * HD + tid] = half(o * g);
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Tied Embedding Lookup (q8 / q4 / q4_g64), Audio Embedding Copy, and GPU-resident dec_next.
// ---------------------------------------------------------------------------------------------------------------------

kernel void embed_tokens_q8(device const int8_t *E [[buffer(0)]],
                            device const float *rowScale [[buffer(1)]],
                            device const int *tokens [[buffer(2)]],
                            device float *x [[buffer(3)]],
                            constant int &D [[buffer(4)]],
                            uint2 gid [[thread_position_in_grid]])
{
    const int d = int(gid.x), row = int(gid.y);
    if (d >= D) return;
    const int tok = tokens[row];
    x[size_t(row) * D + d] = float(E[size_t(tok) * D + d]) * rowScale[tok];
}

kernel void embed_tokens_q4(device const uint4 *E [[buffer(0)]],
                            device const half2 *sm [[buffer(1)]],
                            device const int *tokens [[buffer(2)]],
                            device float4 *x [[buffer(3)]],
                            constant int &D [[buffer(4)]],
                            uint2 gid [[thread_position_in_grid]])
{
    const int G = D >> 5;
    const int g = int(gid.x), row = int(gid.y);
    if (g >= G) return;
    const int tok = tokens[row];
    const size_t idx = size_t(tok) * G + g;
    const uint4 w = E[idx];
    const half2 m = sm[idx];
    const float sc = float(m.x), off = float(m.y);
    const uchar4 b0 = as_type<uchar4>(w.x), b1 = as_type<uchar4>(w.y),
                 b2 = as_type<uchar4>(w.z), b3 = as_type<uchar4>(w.w);
    device float4 *dst = x + (size_t(row) * G + g) * 8;
    dst[0] = float4(b0 & 15) * sc + off;
    dst[1] = float4(b1 & 15) * sc + off;
    dst[2] = float4(b2 & 15) * sc + off;
    dst[3] = float4(b3 & 15) * sc + off;
    dst[4] = float4(b0 >> 4) * sc + off;
    dst[5] = float4(b1 >> 4) * sc + off;
    dst[6] = float4(b2 >> 4) * sc + off;
    dst[7] = float4(b3 >> 4) * sc + off;
}

kernel void embed_tokens_q4_g64(device const uint4 *E [[buffer(0)]],
                                device const half2 *sm [[buffer(1)]],
                                device const int *tokens [[buffer(2)]],
                                device float4 *x [[buffer(3)]],
                                constant int &D [[buffer(4)]],
                                uint2 gid [[thread_position_in_grid]])
{
    const int G = D >> 6;
    const int g = int(gid.x), row = int(gid.y);
    if (g >= G) return;
    const int tok = tokens[row];
    const size_t idx = size_t(tok) * G + g;
    const half2 m = sm[idx];
    const float sc = float(m.x), off = float(m.y);
    const uint4 w0 = E[idx * 2];
    const uint4 w1 = E[idx * 2 + 1];
    device float4 *dst = x + (size_t(row) * G + g) * 16;
    const uchar4 a0 = as_type<uchar4>(w0.x), a1 = as_type<uchar4>(w0.y),
                 a2 = as_type<uchar4>(w0.z), a3 = as_type<uchar4>(w0.w);
    dst[0]  = float4(a0 & 15) * sc + off;
    dst[1]  = float4(a1 & 15) * sc + off;
    dst[2]  = float4(a2 & 15) * sc + off;
    dst[3]  = float4(a3 & 15) * sc + off;
    dst[4]  = float4(a0 >> 4) * sc + off;
    dst[5]  = float4(a1 >> 4) * sc + off;
    dst[6]  = float4(a2 >> 4) * sc + off;
    dst[7]  = float4(a3 >> 4) * sc + off;
    const uchar4 b0 = as_type<uchar4>(w1.x), b1 = as_type<uchar4>(w1.y),
                 b2 = as_type<uchar4>(w1.z), b3 = as_type<uchar4>(w1.w);
    dst[8]  = float4(b0 & 15) * sc + off;
    dst[9]  = float4(b1 & 15) * sc + off;
    dst[10] = float4(b2 & 15) * sc + off;
    dst[11] = float4(b3 & 15) * sc + off;
    dst[12] = float4(b0 >> 4) * sc + off;
    dst[13] = float4(b1 >> 4) * sc + off;
    dst[14] = float4(b2 >> 4) * sc + off;
    dst[15] = float4(b3 >> 4) * sc + off;
}

kernel void copy_half_to_float(device const half *src [[buffer(0)]],
                               device float *dst [[buffer(1)]],
                               constant int &count [[buffer(2)]],
                               uint i [[thread_position_in_grid]])
{
    if (int(i) < count) dst[i] = float(src[i]);
}

inline void dec_argmax_reduce(device const ArgmaxPair *pairs, int numPairs,
                              uint tid, uint lane, uint sg,
                              threadgroup float *bv, threadgroup int *bi,
                              device int *tokens, device DecState *st,
                              threadgroup int &nextOut, threadgroup int &finishedOut)
{
    const int pos = st->pos;
    float best = -INFINITY;
    int idx = 0x7FFFFFFF;
    for (int i = int(tid); i < numPairs; i += 256) {
        const ArgmaxPair ap = pairs[i];
        if (ap.val > best || (ap.val == best && ap.idx < idx)) { best = ap.val; idx = ap.idx; }
    }
    for (int off = 16; off > 0; off >>= 1) {
        const float ov = simd_shuffle_down(best, off);
        const int oi = simd_shuffle_down(idx, off);
        if (ov > best || (ov == best && oi < idx)) { best = ov; idx = oi; }
    }
    if (lane == 0) { bv[sg] = best; bi[sg] = idx; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        best = lane < 8 ? bv[lane] : -INFINITY;
        idx = lane < 8 ? bi[lane] : 0x7FFFFFFF;
        for (int off = 4; off > 0; off >>= 1) {
            const float ov = simd_shuffle_down(best, off);
            const int oi = simd_shuffle_down(idx, off);
            if (ov > best || (ov == best && oi < idx)) { best = ov; idx = oi; }
        }
        if (lane == 0) {
            tokens[pos + 1] = idx;
            nextOut = idx;
            finishedOut = (idx == st->eos1 || idx == st->eos2 || pos + 2 >= st->maxLen) ? 1 : 0;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

kernel void dec_next_q8(device const ArgmaxPair *pairs [[buffer(0)]],
                        device int *tokens [[buffer(1)]],
                        device DecState *st [[buffer(2)]],
                        constant int &numPairs [[buffer(3)]],
                        device const int8_t *E [[buffer(4)]],
                        device const float *rowScale [[buffer(5)]],
                        device float *x [[buffer(6)]],
                        device DispatchIndirectArgs *indirectArgs [[buffer(7)]],
                        constant int &numIndirect [[buffer(8)]],
                        uint tid [[thread_position_in_threadgroup]],
                        uint lane [[thread_index_in_simdgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float bv[8];
    threadgroup int bi[8];
    threadgroup int next, finished;
    if (tid == 0) { next = 0; finished = 0; }
    const int pos = st->pos;
    dec_argmax_reduce(pairs, numPairs, tid, lane, sg, bv, bi, tokens, st, next, finished);
    if (finished) {
        if (tid == 0) st->done = 1;
        if (int(tid) < numIndirect) indirectArgs[tid] = { 0, 0, 0 };
        return;
    }
    const float sc = rowScale[next];
    device const int8_t *erow = E + size_t(next) * 2048;
    for (int d = int(tid); d < 2048; d += 256) {
        x[d] = float(erow[d]) * sc;
    }
    if (tid == 0) st->pos = pos + 1;
}

kernel void dec_next_q4(device const ArgmaxPair *pairs [[buffer(0)]],
                        device int *tokens [[buffer(1)]],
                        device DecState *st [[buffer(2)]],
                        constant int &numPairs [[buffer(3)]],
                        device const uint4 *E [[buffer(4)]],
                        device const half2 *sm [[buffer(5)]],
                        device float4 *x [[buffer(6)]],
                        device DispatchIndirectArgs *indirectArgs [[buffer(7)]],
                        constant int &numIndirect [[buffer(8)]],
                        uint tid [[thread_position_in_threadgroup]],
                        uint lane [[thread_index_in_simdgroup]],
                        uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float bv[8];
    threadgroup int bi[8];
    threadgroup int next, finished;
    if (tid == 0) { next = 0; finished = 0; }
    const int pos = st->pos;
    dec_argmax_reduce(pairs, numPairs, tid, lane, sg, bv, bi, tokens, st, next, finished);
    if (finished) {
        if (tid == 0) st->done = 1;
        if (int(tid) < numIndirect) indirectArgs[tid] = { 0, 0, 0 };
        return;
    }
    if (tid < 64) {
        const size_t gidx = size_t(next) * 64 + tid;
        const uint4 w = E[gidx];
        const half2 m = sm[gidx];
        const float sc = float(m.x), off = float(m.y);
        const uchar4 b0 = as_type<uchar4>(w.x), b1 = as_type<uchar4>(w.y),
                     b2 = as_type<uchar4>(w.z), b3 = as_type<uchar4>(w.w);
        device float4 *dst = x + tid * 8;
        dst[0] = float4(b0 & 15) * sc + off;
        dst[1] = float4(b1 & 15) * sc + off;
        dst[2] = float4(b2 & 15) * sc + off;
        dst[3] = float4(b3 & 15) * sc + off;
        dst[4] = float4(b0 >> 4) * sc + off;
        dst[5] = float4(b1 >> 4) * sc + off;
        dst[6] = float4(b2 >> 4) * sc + off;
        dst[7] = float4(b3 >> 4) * sc + off;
    }
    if (tid == 0) st->pos = pos + 1;
}

kernel void dec_next_q4_g64(device const ArgmaxPair *pairs [[buffer(0)]],
                            device int *tokens [[buffer(1)]],
                            device DecState *st [[buffer(2)]],
                            constant int &numPairs [[buffer(3)]],
                            device const uint4 *E [[buffer(4)]],
                            device const half2 *sm [[buffer(5)]],
                            device float4 *x [[buffer(6)]],
                            device DispatchIndirectArgs *indirectArgs [[buffer(7)]],
                            constant int &numIndirect [[buffer(8)]],
                            uint tid [[thread_position_in_threadgroup]],
                            uint lane [[thread_index_in_simdgroup]],
                            uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float bv[8];
    threadgroup int bi[8];
    threadgroup int next, finished;
    if (tid == 0) { next = 0; finished = 0; }
    const int pos = st->pos;
    dec_argmax_reduce(pairs, numPairs, tid, lane, sg, bv, bi, tokens, st, next, finished);
    if (finished) {
        if (tid == 0) st->done = 1;
        if (int(tid) < numIndirect) indirectArgs[tid] = { 0, 0, 0 };
        return;
    }
    if (tid < 32) {
        const size_t gidx = size_t(next) * 32 + tid;
        const half2 m = sm[gidx];
        const float sc = float(m.x), off = float(m.y);
        const uint4 w0 = E[gidx * 2];
        const uint4 w1 = E[gidx * 2 + 1];
        device float4 *dst = x + tid * 16;
        const uchar4 a0 = as_type<uchar4>(w0.x), a1 = as_type<uchar4>(w0.y),
                     a2 = as_type<uchar4>(w0.z), a3 = as_type<uchar4>(w0.w);
        dst[0]  = float4(a0 & 15) * sc + off;
        dst[1]  = float4(a1 & 15) * sc + off;
        dst[2]  = float4(a2 & 15) * sc + off;
        dst[3]  = float4(a3 & 15) * sc + off;
        dst[4]  = float4(a0 >> 4) * sc + off;
        dst[5]  = float4(a1 >> 4) * sc + off;
        dst[6]  = float4(a2 >> 4) * sc + off;
        dst[7]  = float4(a3 >> 4) * sc + off;
        const uchar4 b0 = as_type<uchar4>(w1.x), b1 = as_type<uchar4>(w1.y),
                     b2 = as_type<uchar4>(w1.z), b3 = as_type<uchar4>(w1.w);
        dst[8]  = float4(b0 & 15) * sc + off;
        dst[9]  = float4(b1 & 15) * sc + off;
        dst[10] = float4(b2 & 15) * sc + off;
        dst[11] = float4(b3 & 15) * sc + off;
        dst[12] = float4(b0 >> 4) * sc + off;
        dst[13] = float4(b1 >> 4) * sc + off;
        dst[14] = float4(b2 >> 4) * sc + off;
        dst[15] = float4(b3 >> 4) * sc + off;
    }
    if (tid == 0) st->pos = pos + 1;
}
