// DFlash 2 speculative decoding kernels for Cohere Transcribe 2.0 / Nano.
// Uses Metal 4 mpp::tensor_ops::matmul2d for 8/16-row draft and target verification passes.
// Format & algorithm follow pycxxx/cohere-transcribe-2.0-dflash and pycxxx/tsplash (Apache-2.0).

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
using namespace metal;
using namespace mpp::tensor_ops;

constant int DF_EPI [[function_constant(0)]];
constant int DF_EPI_ = is_function_constant_defined(DF_EPI) ? DF_EPI : 0;
constant int EPI_STORE = 0, EPI_SWIGLU = 1, EPI_RESIDUAL = 4, EPI_FLOAT = 5, EPI_ARGMAX = 6;

inline float df_silu(float x) { return x / (1.0f + exp(-x)); }

struct DecState {
    int pos;        // anchor position (or last prompt position during prefill)
    int done;
    int promptLen;
    int maxLen;     // KV cache stride (maxLen + 16)
    int eos;
    int pad[3];     // pad[0] = maxPosCap, pad[1] = rounds, pad[2] = accepted
};

struct ArgmaxPair {
    float val;
    int idx;
};

struct Candidate {
    float val;
    uint tok;
};

struct DispatchIndirectArgs {
    uint x, y, z;
};

struct DFlashConvParams {
    int rows;
    int width;
    int stage;
    float eps;
};

struct DFlashParams {
    int proposals;
    int topK;
    int rank;
    int vocab;
    int maxCacheLen;
    float eps;
};

struct DFlashMMParams {
    int N, K, M;
    float scale;
};

constant float ATTN_SCALE_LOG2 = 0.08838834764831844f * M_LOG2E_F;

// ---------------------------------------------------------------------------------------------------------------------
// Gated RMSNorm (or fp32 -> fp16 copy when useNorm == 0) for M rows of width D = 1024.
// Grid (M) x 64 threads (2 simdgroups).
// ---------------------------------------------------------------------------------------------------------------------
kernel void dflash_rmsnorm(device const float *x [[buffer(0)]],
                           device const float *w [[buffer(1)]],
                           device half *y [[buffer(2)]],
                           device const DecState *st [[buffer(3)]],
                           constant float2 &epsFlag [[buffer(4)]], // (eps, useNorm > 0.5)
                           uint row [[threadgroup_position_in_grid]],
                           uint tid [[thread_position_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    device const float4 *xr4 = (device const float4 *)(x + int(row) * 1024);
    device half4 *yr4 = (device half4 *)(y + int(row) * 1024);
    if (epsFlag.y < 0.5f) {
        _Pragma("unroll")
        for (int i = 0; i < 4; ++i) {
            const int idx = int(tid) + 64 * i;
            yr4[idx] = half4(xr4[idx]);
        }
        return;
    }
    device const float4 *w4 = (device const float4 *)w;
    threadgroup float part[2];
    float4 xv[4];
    float ss = 0.0f;
    _Pragma("unroll")
    for (int i = 0; i < 4; ++i) {
        xv[i] = xr4[int(tid) + 64 * i];
        ss += dot(xv[i], xv[i]);
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float r = rsqrt((part[0] + part[1]) / 1024.0f + epsFlag.x);
    _Pragma("unroll")
    for (int i = 0; i < 4; ++i) {
        const int idx = int(tid) + 64 * i;
        yr4[idx] = half4(xv[i] * (r * w4[idx]));
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Metal 4 matrix multiply (mpp::tensor_ops::matmul2d) for M <= BM (8 or 16) rows:
//   - Q4 (g32): dequantizes a TN x 64 tile (2 groups = 32 contiguous bytes/row) into threadgroup half memory,
//     then runs hardware matmul2d against device half X.
//   - Q8 (per-row): runs native hardware half x int8_t -> float matmul2d directly on device memory.
// ---------------------------------------------------------------------------------------------------------------------
template <int BM, int TN, int NSG, typename AccType>
inline void df_mpp_store(thread AccType &acc,
                         thread AccType &acc2,
                         device const float *rowScale, // non-null for Q8
                         threadgroup ArgmaxPair *tgArg,
                         device void *out,
                         constant DFlashMMParams &p,
                         int n0, int numTG, uint tg, uint lane, uint sg)
{
    if (DF_EPI_ == EPI_ARGMAX) {
        float bestRow[BM];
        int bestIdxRow[BM];
        _Pragma("unroll")
        for (int v = 0; v < BM; ++v) { bestRow[v] = -INFINITY; bestIdxRow[v] = 0x7FFFFFFF; }

        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            auto idx = acc.get_multidimensional_index(i);
            const int n = n0 + idx[0], m = idx[1];
            if (m < p.M && n < p.N) {
                float val = acc[i];
                if (rowScale != nullptr) val *= rowScale[n];
                if (val > bestRow[m] || (val == bestRow[m] && n < bestIdxRow[m])) {
                    bestRow[m] = val;
                    bestIdxRow[m] = n;
                }
            }
        }
        for (int v = 0; v < p.M; ++v) {
            float b = bestRow[v];
            int bi = bestIdxRow[v];
            _Pragma("unroll")
            for (int off = 16; off > 0; off >>= 1) {
                const float ov = simd_shuffle_down(b, off);
                const int oi = simd_shuffle_down(bi, off);
                if (ov > b || (ov == b && oi < bi)) { b = ov; bi = oi; }
            }
            if (lane == 0) tgArg[sg * BM + v] = { b, bi };
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (sg == 0 && int(lane) < p.M) {
            const int v = int(lane);
            float val = tgArg[v].val;
            int id = tgArg[v].idx;
            _Pragma("unroll")
            for (int g = 1; g < NSG; ++g) {
                const ArgmaxPair ap = tgArg[g * BM + v];
                if (ap.val > val || (ap.val == val && ap.idx < id)) { val = ap.val; id = ap.idx; }
            }
            ((device ArgmaxPair *)out)[v * numTG + int(tg)] = { val, id };
        }
        return;
    }

    if (DF_EPI_ == EPI_SWIGLU) {
        device half *Y = (device half *)out;
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            auto idx = acc.get_multidimensional_index(i);
            const int n = n0 + idx[0], m = idx[1];
            if (m < p.M && n < p.N) {
                float a = acc[i], b = acc2[i];
                if (rowScale != nullptr) { a *= rowScale[n]; b *= rowScale[n + p.N]; }
                Y[m * p.N + n] = half(df_silu(a) * b);
            }
        }
        return;
    }

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        auto idx = acc.get_multidimensional_index(i);
        const int n = n0 + idx[0], m = idx[1];
        if (m < p.M && n < p.N) {
            float y = acc[i];
            if (rowScale != nullptr) y *= rowScale[n];
            const int o = m * p.N + n;
            if (DF_EPI_ == EPI_RESIDUAL) ((device float *)out)[o] += p.scale * y;
            else if (DF_EPI_ == EPI_FLOAT) ((device float *)out)[o] = y;
            else ((device half *)out)[o] = half(y);
        }
    }
}

template <int BM, int TN, int NSG>
kernel void dflash_mm_q4(device const uint *W [[buffer(0)]],      // packed Q4: [N][G][4 uints]
                         device const half *X [[buffer(1)]],      // [M][K]
                         device const half2 *SM [[buffer(2)]],    // [N][G]
                         device void *out [[buffer(3)]],
                         constant DFlashMMParams &p [[buffer(4)]],
                         device const DecState *st [[buffer(5)]],
                         uint tg [[threadgroup_position_in_grid]],
                         uint tid [[thread_position_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int BK = 64; // 2 Q4 groups per matmul2d step = 32 contiguous bytes/row
    const int n0 = int(tg) * TN;
    const bool paired = (DF_EPI_ == EPI_SWIGLU);
    const int G = p.K >> 5;
    const int numTG = (p.N + TN - 1) / TN;

    threadgroup half wTile[TN * BK];
    threadgroup ArgmaxPair tgArg[NSG * BM];

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<threadgroup half, dextents<int32_t, 2>, tensor_inline>(wTile, dextents<int32_t, 2>(BK, TN));

    constexpr auto descFirst = matmul2d_descriptor(BM, TN, BK, false, true, false, matmul2d_descriptor::mode::multiply);
    constexpr auto descAcc   = matmul2d_descriptor(BM, TN, BK, false, true, false, matmul2d_descriptor::mode::multiply_accumulate);
    matmul2d<descFirst, execution_simdgroups<NSG>> opFirst;
    matmul2d<descAcc,   execution_simdgroups<NSG>> opAcc;

    auto mX0 = tX.slice(0, 0);
    auto acc  = opFirst.template get_destination_cooperative_tensor<decltype(mX0), decltype(tW), float>();
    auto acc2 = opFirst.template get_destination_cooperative_tensor<decltype(mX0), decltype(tW), float>();

    constexpr int TPG = NSG * 32;
    constexpr int ROWS_PER_ITER = TPG / 8;
    const int rOff = int(tid) >> 3;
    const int dg = (int(tid) >> 2) & 1;
    const int wq = int(tid) & 3;

    for (int g0 = 0; g0 < G; g0 += 2) {
        if (g0 > 0) threadgroup_barrier(mem_flags::mem_threadgroup);
        _Pragma("unroll")
        for (int rBase = 0; rBase < TN; rBase += ROWS_PER_ITER) {
            const int wr = rBase + rOff;
            if (wr < TN) {
                const int row = n0 + wr;
                if (row < p.N) {
                    const size_t cell = size_t(row) * G + (g0 + dg);
                    const uint packed = W[cell * 4 + wq];
                    const half2 sm = SM[cell];
                    const uchar4 b = as_type<uchar4>(packed);
                    *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + wq * 4)      = fma(half4(b & 15), half4(sm.x), half4(sm.y));
                    *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + 16 + wq * 4) = fma(half4(b >> 4), half4(sm.x), half4(sm.y));
                } else {
                    *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + wq * 4)      = half4(0.0h);
                    *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + 16 + wq * 4) = half4(0.0h);
                }
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        auto mX = tX.slice(g0 * 32, 0);
        if (g0 == 0) opFirst.run(mX, tW, acc);
        else         opAcc.run(mX, tW, acc);

        if (paired) {
            threadgroup_barrier(mem_flags::mem_threadgroup);
            _Pragma("unroll")
            for (int rBase = 0; rBase < TN; rBase += ROWS_PER_ITER) {
                const int wr = rBase + rOff;
                if (wr < TN) {
                    const int row = n0 + wr;
                    if (row < p.N) {
                        const size_t cell = size_t(row + p.N) * G + (g0 + dg);
                        const uint packed = W[cell * 4 + wq];
                        const half2 sm = SM[cell];
                        const uchar4 b = as_type<uchar4>(packed);
                        *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + wq * 4)      = fma(half4(b & 15), half4(sm.x), half4(sm.y));
                        *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + 16 + wq * 4) = fma(half4(b >> 4), half4(sm.x), half4(sm.y));
                    } else {
                        *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + wq * 4)      = half4(0.0h);
                        *(threadgroup half4 *)(wTile + wr * BK + dg * 32 + 16 + wq * 4) = half4(0.0h);
                    }
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (g0 == 0) opFirst.run(mX, tW, acc2);
            else         opAcc.run(mX, tW, acc2);
        }
    }

    df_mpp_store<BM, TN, NSG>(acc, acc2, nullptr, tgArg, out, p, n0, numTG, tg, lane, sg);
}

template <int BM, int TN, int NSG>
kernel void dflash_mm_q8(device const int8_t *W [[buffer(0)]],    // [N][K]
                         device const half *X [[buffer(1)]],      // [M][K]
                         device const float *S [[buffer(2)]],     // [N]
                         device void *out [[buffer(3)]],
                         constant DFlashMMParams &p [[buffer(4)]],
                         device const DecState *st [[buffer(5)]],
                         uint tg [[threadgroup_position_in_grid]],
                         uint tid [[thread_position_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    const int n0 = int(tg) * TN;
    const bool paired = (DF_EPI_ == EPI_SWIGLU);
    const int numTG = (p.N + TN - 1) / TN;
    threadgroup ArgmaxPair tgArg[NSG * BM];

    auto tX = tensor<device half, dextents<int32_t, 2>, tensor_inline>((device half *)X, dextents<int32_t, 2>(p.K, p.M));
    auto tW = tensor<device int8_t, dextents<int32_t, 2>, tensor_inline>((device int8_t *)W,
                                                                         dextents<int32_t, 2>(p.K, paired ? 2 * p.N : p.N));
    constexpr auto desc = matmul2d_descriptor(BM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<desc, execution_simdgroups<NSG>> op;

    auto mX = tX.slice(0, 0);
    auto mW = tW.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    op.run(mX, mW, acc);

    auto acc2 = op.template get_destination_cooperative_tensor<decltype(mX), decltype(mW), float>();
    if (paired) {
        auto mW2 = tW.slice(0, n0 + p.N);
        op.run(mX, mW2, acc2);
    }

    df_mpp_store<BM, TN, NSG>(acc, acc2, S, tgArg, out, p, n0, numTG, tg, lane, sg);
}

template [[host_name("dflash_mm_q4_8")]]      kernel void dflash_mm_q4<8, 32, 4>(device const uint *, device const half *, device const half2 *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q4_16")]]     kernel void dflash_mm_q4<16, 32, 4>(device const uint *, device const half *, device const half2 *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q4_8_n64")]]  kernel void dflash_mm_q4<8, 64, 4>(device const uint *, device const half *, device const half2 *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q4_16_n64")]] kernel void dflash_mm_q4<16, 64, 4>(device const uint *, device const half *, device const half2 *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q8_8")]]      kernel void dflash_mm_q8<8, 32, 4>(device const int8_t *, device const half *, device const float *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q8_16")]]     kernel void dflash_mm_q8<16, 32, 4>(device const int8_t *, device const half *, device const float *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q8_8_n64")]]  kernel void dflash_mm_q8<8, 64, 4>(device const int8_t *, device const half *, device const float *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);
template [[host_name("dflash_mm_q8_16_n64")]] kernel void dflash_mm_q8<16, 64, 4>(device const int8_t *, device const half *, device const float *, device void *, constant DFlashMMParams &, device const DecState *, uint, uint, uint, uint);

// ---------------------------------------------------------------------------------------------------------------------
// Draft block embedding: row 0 = target embedding of anchor token `tokens[st->pos]`, rows 1..S = mask_embed.
// Grid: (R * 4) x 256 threads.
// ---------------------------------------------------------------------------------------------------------------------
kernel void dflash_draft_embed(device const half *E [[buffer(0)]],
                               device const float *maskEmbed [[buffer(1)]],
                               device const int *tokens [[buffer(2)]],
                               device float *x [[buffer(3)]],
                               device const DecState *st [[buffer(4)]],
                               uint i [[thread_position_in_grid]])
{
    if (st->done) return;
    const int row = int(i) / 1024, d = int(i) % 1024;
    if (row == 0) {
        const int tok = tokens[st->pos];
        x[d] = float(E[tok * 1024 + d]);
    } else {
        x[i] = maskEmbed[d];
    }
}

// Verify block embedding: row r = target embedding of draftToks[r] (where draftToks[0] = anchor, 1..S = proposals).
// Grid: (R * 4) x 256 threads.
kernel void dflash_verify_embed(device const half *E [[buffer(0)]],
                                device const int *draftToks [[buffer(1)]],
                                device float *x [[buffer(2)]],
                                device const DecState *st [[buffer(3)]],
                                uint i [[thread_position_in_grid]])
{
    if (st->done) return;
    const int row = int(i) / 1024, d = int(i) % 1024;
    x[i] = float(E[draftToks[row] * 1024 + d]);
}

// ---------------------------------------------------------------------------------------------------------------------
// Two-tap dynamic depthwise convolution around a draft sublayer (group = 16 channels = 4 float4s).
// `base`: half4 [2 stages][2 taps][256 quads]
// `dyn`:  float [rows][2 stages][2 taps][64 groups]
// ---------------------------------------------------------------------------------------------------------------------
inline float4 dflash_convolve(float4 here, float4 before, int row, int quad,
                              device const half4 *base, device const float *dyn,
                              constant DFlashConvParams &p)
{
    const int quads = p.width >> 2;
    const int groups = p.width >> 4;
    const int grp = quad >> 2;
    device const half4 *fixed = base + p.stage * 2 * quads + quad;
    device const float *moving = dyn + (row * 4 + p.stage * 2) * groups + grp;
    return here * (float4(fixed[0]) + moving[0]) + before * (float4(fixed[quads]) + moving[groups]);
}

// Stage-0 two-tap dynamic conv on already-RMSNormed `normHalf` [rows][256 half4s] -> `convHalf`.
// Grid (1, rows) x 256 threads.
kernel void dflash_conv_in(device const half4 *normIn [[buffer(0)]],
                           device const half4 *base [[buffer(1)]],
                           device const float *dyn [[buffer(2)]],
                           device half4 *output [[buffer(3)]],
                           device const DecState *st [[buffer(4)]],
                           constant DFlashConvParams &p [[buffer(5)]],
                           uint2 gid [[thread_position_in_grid]])
{
    if (st->done) return;
    const int quads = p.width >> 2;
    const int q = int(gid.x), row = int(gid.y);
    if (q >= quads || row >= p.rows) return;
    const int idx = row * quads + q;
    const float4 here = float4(normIn[idx]);
    const float4 before = (row == 0) ? float4(0.0f) : float4(normIn[idx - quads]);
    output[idx] = half4(dflash_convolve(here, before, row, q, base, dyn, p));
}

// Stage-1 two-tap dynamic conv on sublayer float4 output, added to residual `x`. Grid (1, rows) x 256 threads.
kernel void dflash_conv_out(device const float4 *subOut [[buffer(0)]],
                            device const half4 *base [[buffer(1)]],
                            device const float *dyn [[buffer(2)]],
                            device float4 *residual [[buffer(3)]],
                            device const DecState *st [[buffer(4)]],
                            constant DFlashConvParams &p [[buffer(5)]],
                            uint2 gid [[thread_position_in_grid]])
{
    if (st->done) return;
    const int quads = p.width >> 2;
    const int q = int(gid.x), row = int(gid.y);
    if (q >= quads || row >= p.rows) return;
    const int idx = row * quads + q;
    const float4 here = subOut[idx];
    const float4 before = (row == 0) ? float4(0.0f) : subOut[idx - quads];
    residual[idx] += dflash_convolve(here, before, row, q, base, dyn, p);
}

// ---------------------------------------------------------------------------------------------------------------------
// RoPE + KV cache prep & attention (draft bidirectional and target verify causal).
// ---------------------------------------------------------------------------------------------------------------------
inline void norm_rope128_df(device const half *v, device const float *w, device const float2 *cosSin,
                            int pos, float eps, uint lane, thread float *x)
{
    constexpr int HD = 128, PER = 4, HALF = 64;
    float ss = 0;
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + eps);
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) x[i] *= r * w[lane + 32 * i];
    const device float2 *cs = cosSin + pos * HALF;
    const float2 cs0 = cs[lane];
    const float2 cs1 = cs[lane + 32];
    const float x0 = x[0], x1 = x[1], x2 = x[2], x3 = x[3];
    x[0] = x0 * cs0.x - x2 * cs0.y;
    x[1] = x1 * cs1.x - x3 * cs1.y;
    x[2] = x2 * cs0.x + x0 * cs0.y;
    x[3] = x3 * cs1.x + x1 * cs1.y;
}

kernel void dflash_prep(device half *qkv [[buffer(0)]],
                        device const float *qw [[buffer(1)]],
                        device const float *kw [[buffer(2)]],
                        device const float2 *cosSin [[buffer(3)]],
                        device half *cacheK [[buffer(4)]],
                        device half *cacheV [[buffer(5)]],
                        device const DecState *st [[buffer(6)]],
                        constant float &eps [[buffer(7)]],
                        uint2 tg [[threadgroup_position_in_grid]],
                        uint lane [[thread_index_in_simdgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    const int h = int(tg.x), row = int(tg.y), pos = st->pos + row;
    const bool isQ = h < 8;
    device half *base = qkv + row * 2048;
    device half *v = base + (isQ ? h * HD : 1024 + (h - 8) * HD);
    float x[PER];
    norm_rope128_df(v, isQ ? qw : kw, cosSin, pos, eps, lane, x);
    if (isQ) {
        for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 8;
        device half *ck = cacheK + (kvh * st->maxLen + pos) * HD;
        device half *cv = cacheV + (kvh * st->maxLen + pos) * HD;
        device const half *vv = base + 1536 + kvh * HD;
        for (int i = 0; i < PER; ++i) { ck[lane + 32 * i] = half(x[i]); cv[lane + 32 * i] = vv[lane + 32 * i]; }
    }
}

kernel void dflash_ctx_prep(device const half *kv [[buffer(0)]],
                            device const float *kw [[buffer(1)]],
                            device const float2 *cosSin [[buffer(2)]],
                            device half *cacheK [[buffer(3)]],
                            device half *cacheV [[buffer(4)]],
                            device const DecState *st [[buffer(5)]],
                            constant float &eps [[buffer(6)]],
                            constant int &isPrompt [[buffer(7)]],
                            uint2 tg [[threadgroup_position_in_grid]],
                            uint lane [[thread_index_in_simdgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, PER = 4;
    const int kvh = int(tg.x), row = int(tg.y);
    const int pos = isPrompt ? row : (st->pos + row);
    device const half *base = kv + row * 1024;
    float x[PER];
    norm_rope128_df(base + kvh * HD, kw, cosSin, pos, eps, lane, x);
    device half *ck = cacheK + (kvh * st->maxLen + pos) * HD;
    device half *cv = cacheV + (kvh * st->maxLen + pos) * HD;
    device const half *vv = base + 512 + kvh * HD;
    for (int i = 0; i < PER; ++i) { ck[lane + 32 * i] = half(x[i]); cv[lane + 32 * i] = vv[lane + 32 * i]; }
}

template <int NSG>
inline float attend_df(threadgroup const float *q, device const half *K, device const half *V, int stride, int nkeys,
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
            s[u] = dot(float4(*(device const half4 *)(K + j * stride + lane * 4)), qv);
            v[u] = *(device const half4 *)(V + j * stride + lane * 4);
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

kernel void dflash_self_attn(device const half *qkv [[buffer(0)]],
                             device const half *cacheK [[buffer(1)]],
                             device const half *cacheV [[buffer(2)]],
                             device half *out [[buffer(3)]],
                             device const DecState *st [[buffer(4)]],
                             constant int2 &rc [[buffer(5)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint tid [[thread_index_in_threadgroup]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    constexpr int HD = 128, NSG = 4;
    threadgroup float q[HD];
    threadgroup float red[NSG * (HD + 2)];
    const int h = int(tg.x), row = int(tg.y);
    if (tid < HD) q[tid] = float(qkv[row * 2048 + h * HD + tid]) * ATTN_SCALE_LOG2;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const int kvh = h >> 1;
    const int nkeys = rc.y ? (st->pos + row + 1) : (st->pos + rc.x);
    const float o = attend_df<NSG>(q, cacheK + kvh * st->maxLen * HD, cacheV + kvh * st->maxLen * HD, HD, nkeys, tid, lane, sg, red);
    if (tid < HD) out[row * 1024 + h * HD + tid] = half(o);
}

// ---------------------------------------------------------------------------------------------------------------------
// Top-K candidate extraction (exact top-16 over V=16384 logits per proposal row) + 128-thread rank-256 selector.
// ---------------------------------------------------------------------------------------------------------------------
constant constexpr uint DF_TOP_GROUPS = 16;
constant constexpr uint DF_TOP_HELD = 16;

inline Candidate df_take_top(thread float (&values)[DF_TOP_HELD], uint lane) {
    float mine = values[0];
    uint at = 0;
    _Pragma("unroll")
    for (uint i = 1; i < DF_TOP_HELD; ++i) {
        if (values[i] > mine) { mine = values[i]; at = i; }
    }
    const float top = simd_max(mine);
    const uint winner = simd_min(mine == top ? at * 32 + lane : ~0u);
    _Pragma("unroll")
    for (uint i = 0; i < DF_TOP_HELD; ++i) {
        if (winner == i * 32 + lane) values[i] = -INFINITY;
    }
    return { top, winner };
}

kernel void dflash_top_candidates(device const float *logits [[buffer(0)]],
                                  device Candidate *output [[buffer(1)]],
                                  device const DecState *st [[buffer(2)]],
                                  constant DFlashParams &p [[buffer(3)]],
                                  uint row [[threadgroup_position_in_grid]],
                                  uint group [[simdgroup_index_in_threadgroup]],
                                  uint lane [[thread_index_in_simdgroup]])
{
    if (st->done) return;
    threadgroup float maxima[DF_TOP_HELD * 32];
    device const float *in = logits + ulong(row) * p.vocab;
    const uint blocks = uint(p.vocab) / 32;
    for (uint block = group; block < DF_TOP_HELD * 32; block += DF_TOP_GROUPS) {
        const float top = block < blocks ? simd_max(in[block * 32 + lane]) : -INFINITY;
        if (lane == 0) maxima[block] = top;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (group != 0) return;
    float values[DF_TOP_HELD];
    _Pragma("unroll")
    for (uint i = 0; i < DF_TOP_HELD; ++i) values[i] = maxima[i * 32 + lane];
    uint chosen[DF_TOP_HELD];
    for (uint k = 0; k < uint(p.topK); ++k) chosen[k] = df_take_top(values, lane).tok;
    _Pragma("unroll")
    for (uint i = 0; i < DF_TOP_HELD; ++i) {
        values[i] = i < uint(p.topK) ? in[chosen[i] * 32 + lane] : -INFINITY;
    }
    for (uint k = 0; k < uint(p.topK); ++k) {
        const Candidate top = df_take_top(values, lane);
        if (lane == 0) {
            output[row * uint(p.topK) + k] = { top.val, chosen[top.tok / 32] * 32 + top.tok % 32 };
        }
    }
}

// 128-thread parallel selector (4 simdgroups = 8 lanes per candidate x 16 candidates).
kernel void dflash_propose(device const Candidate *candidates [[buffer(0)]],
                           device const float4 *gates [[buffer(1)]],
                           device const char4 *prevEmb [[buffer(2)]],
                           device const float *prevScale [[buffer(3)]],
                           device const char4 *nextEmb [[buffer(4)]],
                           device const float *nextScale [[buffer(5)]],
                           device const int *tokens [[buffer(6)]],
                           device int *draftToks [[buffer(7)]],
                           device const DecState *st [[buffer(8)]],
                           constant DFlashParams &p [[buffer(9)]],
                           uint tid [[thread_position_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float candScores[16];
    threadgroup uint candToks[16];
    threadgroup uint curTok;
    const uint quads = uint(p.rank) >> 2;
    const uint candIdx = tid >> 3;
    const uint sub = tid & 7;

    if (tid == 0) {
        curTok = uint(tokens[st->pos]);
        draftToks[0] = int(curTok);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint s = 0; s < uint(p.proposals); ++s) {
        const uint token = curTok;
        if (candIdx < uint(p.topK)) {
            const Candidate cand = candidates[s * uint(p.topK) + candIdx];
            const uint mine = cand.tok;
            device const char4 *pe = prevEmb + ulong(token) * quads;
            device const char4 *ne = nextEmb + ulong(mine) * quads;
            device const float4 *ge = gates + ulong(s) * quads;
            float acc = 0.0f;
            for (uint i = sub; i < quads; i += 8) {
                acc += dot(float4(pe[i]) * ge[i], float4(ne[i]));
            }
            acc += simd_shuffle_xor(acc, 4);
            acc += simd_shuffle_xor(acc, 2);
            acc += simd_shuffle_xor(acc, 1);
            if (sub == 0) {
                candScores[candIdx] = cand.val + acc * (prevScale[token] * nextScale[mine]);
                candToks[candIdx] = mine;
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (sg == 0) {
            const float score = (lane < uint(p.topK)) ? candScores[lane] : -INFINITY;
            const uint mine = (lane < uint(p.topK)) ? candToks[lane] : 0u;
            const float best = simd_max(score);
            const uint winner = simd_min(score == best ? lane : 31u);
            const uint chosen = simd_max(lane == winner ? mine : 0u);
            if (lane == 0) {
                curTok = chosen;
                draftToks[1 + s] = int(chosen);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

kernel void dflash_verify_commit(device const ArgmaxPair *pairs [[buffer(0)]],
                                 device const int *draftToks [[buffer(1)]],
                                 device int *tokens [[buffer(2)]],
                                 device DecState *st [[buffer(3)]],
                                 device DispatchIndirectArgs *indirectArgs [[buffer(4)]],
                                 constant int4 &cfg [[buffer(5)]],
                                 uint tid [[thread_position_in_threadgroup]],
                                 uint lane [[thread_index_in_simdgroup]],
                                 uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    const int R = cfg.x, numPairs = cfg.y, numIndirect = cfg.z;
    threadgroup float bv[8];
    threadgroup int bi[8];
    threadgroup int targetToks[16];
    threadgroup int finished;

    for (int r = 0; r < R; ++r) {
        device const ArgmaxPair *rowPairs = pairs + r * numPairs;
        float best = -INFINITY;
        int idx = 0x7FFFFFFF;
        for (int i = int(tid); i < numPairs; i += 256) {
            const ArgmaxPair ap = rowPairs[i];
            if (ap.val > best || (ap.val == best && ap.idx < idx)) { best = ap.val; idx = ap.idx; }
        }
        _Pragma("unroll")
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
            _Pragma("unroll")
            for (int off = 4; off > 0; off >>= 1) {
                const float ov = simd_shuffle_down(best, off);
                const int oi = simd_shuffle_down(idx, off);
                if (ov > best || (ov == best && oi < idx)) { best = ov; idx = oi; }
            }
            if (lane == 0) targetToks[r] = idx;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (tid == 0) {
        const int p = st->pos;
        const int cap = st->pad[0];
        const int eos = st->eos;
        const int S = R - 1;
        if (p + 1 >= cap) {
            finished = 1;
            st->pos = p - 1;
            st->done = 1;
        } else {
            int n = 0;
            while (n < S && draftToks[1 + n] == targetToks[n]) ++n;
            int fin = 0;
            int lastWritten = p;
            int writtenCount = 0;
            for (int i = 0; i <= n; ++i) {
                const int tok = targetToks[i];
                const int outPos = p + 1 + i;
                tokens[outPos] = tok;
                lastWritten = outPos;
                writtenCount += 1;
                if (tok == eos || outPos + 1 >= cap) {
                    fin = 1;
                    break;
                }
            }
            st->pad[1] += 1;
            st->pad[2] += (writtenCount - 1);
            finished = fin;
            if (fin) {
                st->pos = lastWritten - 1;
                st->done = 1;
            } else {
                st->pos = lastWritten;
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (finished && int(tid) < numIndirect) {
        indirectArgs[tid] = { 0, 0, 0 };
    }
}
