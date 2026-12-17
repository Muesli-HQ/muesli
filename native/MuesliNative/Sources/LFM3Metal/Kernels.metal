#include <metal_stdlib>
#include <metal_simdgroup_matrix>
using namespace metal;

constant float ATTN_SCALE = 0.08838834764831845f; // 1.0 / sqrt(128.0)

// Compile-time specialization for safetensors 16-byte alignment (e.g. 3 for LFM3, 0 for aligned).
// When < 0, falls back to runtime per-tensor byte_shift in params.
constant int W_BYTE_SHIFT_CONST [[function_constant(0)]];
constant int W_BYTE_SHIFT_SPEC = is_function_constant_defined(W_BYTE_SHIFT_CONST) ? W_BYTE_SHIFT_CONST : -1;

struct DecState {
    int token_id;
    int pos;
    int done;
    int stop0;
    int stop1;
    int out_count;
    int max_tokens;
    int stopped_by_eos;
};

struct ArgmaxPair {
    float val;
    int idx;
};

struct GemvParams {
    int N;
    int K;
    int M;
    int epilogue;       // 0 = store, 1 = residual add
    int check_done;
    int out_stride;
    int out_col_offset;
    int w_byte_shift;   // (weight_offset & 15) for 16-byte aligned uint4 loads
};

struct QKVGParams {
    int K;
    int check_done;
    int q_shift;
    int k_shift;
    int v_shift;
    int g_shift;
};

struct SwiGLUParams {
    int K;
    int check_done;
    int w1_byte_shift;
    int w3_byte_shift;
};

struct LMHeadParams {
    int K;
    int check_done;
    int w_byte_shift;
};

struct AttnPrepParams {
    int max_seq;
    int pos0;           // >= 0 during prefill; < 0 during decode
    int rot_pairs;      // 32 for full_attention (partial 0.5), 64 for sliding_attention
    int cache_mask;     // 0 for full_attention (flat), (ring_len - 1) for sliding_attention
    float rope_theta;
    float eps;
};

struct AttnStepParams {
    int max_seq;
    int pos0;           // >= 0 during prefill; < 0 during decode
    int window_size;    // 0 for full_attention, 256 for sliding_attention
    int cache_mask;     // 0 for full_attention (flat), (ring_len - 1) for sliding_attention
};

inline float bf16_to_f32(ushort bits) {
    return as_type<float>(uint(bits) << 16);
}

inline float load_bf16(device const uchar *p, int idx) {
    int o = idx << 1;
    ushort bits = ushort(p[o]) | (ushort(p[o + 1]) << 8);
    return bf16_to_f32(bits);
}

inline float4 load_bf16x4(device const uchar *p, int idx4) {
    int o = idx4 << 3;
    return float4(
        bf16_to_f32(ushort(p[o + 0]) | (ushort(p[o + 1]) << 8)),
        bf16_to_f32(ushort(p[o + 2]) | (ushort(p[o + 3]) << 8)),
        bf16_to_f32(ushort(p[o + 4]) | (ushort(p[o + 5]) << 8)),
        bf16_to_f32(ushort(p[o + 6]) | (ushort(p[o + 7]) << 8))
    );
}

inline float4 bf16x4_to_f32(ushort4 bits) {
    return float4(
        bf16_to_f32(bits.x),
        bf16_to_f32(bits.y),
        bf16_to_f32(bits.z),
        bf16_to_f32(bits.w)
    );
}

inline ushort f32_to_bf16(float x) {
    uint u = as_type<uint>(x);
    uint rounding = 0x7FFFu + ((u >> 16) & 1u);
    return ushort((u + rounding) >> 16);
}

inline float silu_f32(float x) {
    return x / (1.0f + exp(-x));
}

inline float sigmoid_f32(float x) {
    return 1.0f / (1.0f + exp(-x));
}

/// Loads 16 consecutive uint8 weights (4 uint words) from a 16-byte-aligned `uint4` pointer
/// with arbitrary byte offset `byte_shift` (0..15). When `W_BYTE_SHIFT_SPEC >= 0`, the Metal
/// compiler constant-folds the shift into 1 shuffle + 4 bit-shifts (~97% of hardware mmap ceiling).
inline void load_u8x16_aligned16(
    device const uint4 *w_aligned,
    int col16,
    int runtime_byte_shift,
    bool is_edge_lane,
    thread uint &q0,
    thread uint &q1,
    thread uint &q2,
    thread uint &q3
) {
    const int byte_shift = (W_BYTE_SHIFT_SPEC >= 0) ? W_BYTE_SHIFT_SPEC : runtime_byte_shift;
    uint4 u = w_aligned[col16];
    if (byte_shift == 0) {
        q0 = u.x; q1 = u.y; q2 = u.z; q3 = u.w;
        return;
    }
    if (byte_shift < 4) {
        uint nxt_x = simd_shuffle_down(u.x, 1);
        uint u4 = is_edge_lane ? ((device const uint *)w_aligned)[(col16 << 2) + 4] : nxt_x;
        uint sh = uint(byte_shift) << 3;
        uint rsh = 32u - sh;
        q0 = (u.x >> sh) | (u.y << rsh);
        q1 = (u.y >> sh) | (u.z << rsh);
        q2 = (u.z >> sh) | (u.w << rsh);
        q3 = (u.w >> sh) | (u4  << rsh);
        return;
    }
    uint4 nxt;
    nxt.x = simd_shuffle_down(u.x, 1);
    nxt.y = simd_shuffle_down(u.y, 1);
    nxt.z = simd_shuffle_down(u.z, 1);
    nxt.w = simd_shuffle_down(u.w, 1);
    if (is_edge_lane) {
        nxt = w_aligned[col16 + 1];
    }
    uint ws = uint(byte_shift) >> 2;
    uint a0 = (ws == 1u) ? u.y : ((ws == 2u) ? u.z : u.w);
    uint a1 = (ws == 1u) ? u.z : ((ws == 2u) ? u.w : nxt.x);
    uint a2 = (ws == 1u) ? u.w : ((ws == 2u) ? nxt.x : nxt.y);
    uint a3 = (ws == 1u) ? nxt.x : ((ws == 2u) ? nxt.y : nxt.z);
    uint bs = uint(byte_shift) & 3u;
    if (bs == 0u) {
        q0 = a0; q1 = a1; q2 = a2; q3 = a3;
    } else {
        uint a4 = (ws == 1u) ? nxt.y : ((ws == 2u) ? nxt.z : nxt.w);
        uint sh = bs << 3;
        uint rsh = 32u - sh;
        q0 = (a0 >> sh) | (a1 << rsh);
        q1 = (a1 >> sh) | (a2 << rsh);
        q2 = (a2 >> sh) | (a3 << rsh);
        q3 = (a3 >> sh) | (a4 << rsh);
    }
}

// ============================================================================
// 1. Quantized Q8 Embedding Lookup (D = 2048, group_size = 64)
//    Grid: (1, M, 1), Threads: (D / 4, 1, 1)
// ============================================================================
kernel void embed_q8(
    device const packed_uchar4 *W [[buffer(0)]], // [vocab, D/4]
    device const uchar *scales    [[buffer(1)]], // [vocab, D/64] bf16
    device const uchar *biases    [[buffer(2)]], // [vocab, D/64] bf16
    device float4       *out_x    [[buffer(3)]], // [M, D/4]
    device const int    *prompt   [[buffer(4)]], // [M] (used if use_prompt != 0)
    device const DecState *state  [[buffer(5)]],
    constant int &D               [[buffer(6)]],
    constant int &use_prompt      [[buffer(7)]],
    uint tid [[thread_index_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    if (use_prompt == 0 && state->done != 0) return;

    const int m = int(tgid.y);
    const int tok = use_prompt != 0 ? prompt[m] : state->token_id;
    const int d4 = D >> 2;
    const int ng = D >> 6;
    const int g = int(tid) >> 4;

    float4 q4 = float4(W[tok * d4 + int(tid)]);
    float s = load_bf16(scales, tok * ng + g);
    float b = load_bf16(biases, tok * ng + g);
    out_x[m * d4 + int(tid)] = q4 * s + b;
}

// ============================================================================
// 2. RMSNorm (with optional residual add into out_y when add_residual != 0)
//    Grid: (1, M, 1), Threads: (256, 1, 1) = 8 SIMD groups
// ============================================================================
kernel void rmsnorm_f32(
    device const float4 *in_x   [[buffer(0)]], // [M, D/4]
    device const uchar  *ln_w   [[buffer(1)]], // [D] bf16
    device float4       *out_y  [[buffer(2)]], // [M, D/4]
    device const DecState *state [[buffer(3)]],
    constant int &D             [[buffer(4)]],
    constant float &eps         [[buffer(5)]],
    constant int &check_done    [[buffer(6)]],
    constant int &add_residual  [[buffer(7)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int m = int(tgid.y);
    const int d4 = D >> 2;
    device const float4 *X = in_x + m * d4;
    device float4 *Y = out_y + m * d4;

    float sq = 0.0f;
    for (int i = int(tid); i < d4; i += 256) {
        float4 v = X[i];
        sq += dot(v, v);
    }
    sq = simd_sum(sq);

    threadgroup float sg_sq[8];
    if (lane == 0) sg_sq[sg] = sq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float total_sq = (sg == 0 && lane < 8) ? sg_sq[lane] : 0.0f;
    total_sq = simd_sum(total_sq);

    threadgroup float inv_rms;
    if (tid == 0) {
        inv_rms = rsqrt(total_sq / float(D) + eps);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float r = inv_rms;
    if (add_residual != 0) {
        for (int i = int(tid); i < d4; i += 256) {
            Y[i] += X[i] * r * load_bf16x4(ln_w, i);
        }
    } else {
        for (int i = int(tid); i < d4; i += 256) {
            Y[i] = X[i] * r * load_bf16x4(ln_w, i);
        }
    }
}

// ============================================================================
// 2b. Fused Sandwich-Norm + Residual Add + Next Pre-Norm (D = 2048):
//     x_io[m] = x_io[m] + rmsnorm(op_out[m], post_w)
//     norm_out[m] = rmsnorm(x_io[m], next_w)
//     Eliminates 48 kernel barriers + 48 xBuf round-trips per token!
//     Grid: (1, M, 1), Threads: (256, 1, 1) — each thread holds 2 float4s (8 floats) in registers!
// ============================================================================
kernel void rmsnorm_add_rmsnorm_f32(
    device const float4 *op_out   [[buffer(0)]], // [M, 512] float4
    device const uchar  *post_w   [[buffer(1)]], // [2048] bf16
    device float4       *x_io     [[buffer(2)]], // [M, 512] float4 (updated in-place)
    device const uchar  *next_w   [[buffer(3)]], // [2048] bf16
    device float4       *norm_out [[buffer(4)]], // [M, 512] float4
    device const DecState *state  [[buffer(5)]],
    constant float &eps           [[buffer(6)]],
    constant int &check_done      [[buffer(7)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int m = int(tgid.y);
    const int i0 = int(tid);
    const int i1 = int(tid) + 256;
    const int row = m * 512;

    float4 op0 = op_out[row + i0];
    float4 op1 = op_out[row + i1];
    float sq1 = simd_sum(dot(op0, op0) + dot(op1, op1));

    threadgroup float sg_sq[8];
    if (lane == 0) sg_sq[sg] = sq1;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot1 = simd_sum((sg == 0 && lane < 8) ? sg_sq[lane] : 0.0f);
    threadgroup float inv1;
    if (tid == 0) inv1 = rsqrt(tot1 * (1.0f / 2048.0f) + eps);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float r1 = inv1;
    float4 h0 = x_io[row + i0] + op0 * r1 * load_bf16x4(post_w, i0);
    float4 h1 = x_io[row + i1] + op1 * r1 * load_bf16x4(post_w, i1);
    x_io[row + i0] = h0;
    x_io[row + i1] = h1;

    float sq2 = simd_sum(dot(h0, h0) + dot(h1, h1));
    if (lane == 0) sg_sq[sg] = sq2;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float tot2 = simd_sum((sg == 0 && lane < 8) ? sg_sq[lane] : 0.0f);
    threadgroup float inv2;
    if (tid == 0) inv2 = rsqrt(tot2 * (1.0f / 2048.0f) + eps);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float r2 = inv2;
    norm_out[row + i0] = h0 * r2 * load_bf16x4(next_w, i0);
    norm_out[row + i1] = h1 * r2 * load_bf16x4(next_w, i1);
}

// ============================================================================
// 3. GEMV Affine Q8 (M = 1, K % 64 == 0) — 128-bit uint4 aligned loads
//    1 row/TG (32 threads = 1 SG), 4 lanes per 64-weight group (16 weights/lane).
//    Grid: (N, 1, 1), Threads: (32, 1, 1)
// ============================================================================
kernel void gemv_affine_q8_f32(
    device const uint4  *W      [[buffer(0)]], // 16-byte aligned base of [N, K/16]
    device const uchar  *scales [[buffer(1)]], // [N, K/64] bf16
    device const uchar  *biases [[buffer(2)]], // [N, K/64] bf16
    device const float4 *X      [[buffer(3)]], // [K/4]
    device float        *Y      [[buffer(4)]], // [N]
    device const DecState *state [[buffer(5)]],
    constant GemvParams &p      [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r = int(tgid);
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int bshift = p.w_byte_shift;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w = W + r * k16;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    float acc = 0.0f;

    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float4 x0 = X[c4 + 0];
        float4 x1 = X[c4 + 1];
        float4 x2 = X[c4 + 2];
        float4 x3 = X[c4 + 3];
        float4 xsum4 = x0 + x1 + x2 + x3;
        float x_sum = xsum4.x + xsum4.y + xsum4.z + xsum4.w;

        float sc = simd_shuffle(is_leader ? load_bf16(s, g) : 0.0f, grp_leader);
        float bi = simd_shuffle(is_leader ? load_bf16(b, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w, col16, bshift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);

        float d = dot(float4(as_type<uchar4>(q0)), x0)
                + dot(float4(as_type<uchar4>(q1)), x1)
                + dot(float4(as_type<uchar4>(q2)), x2)
                + dot(float4(as_type<uchar4>(q3)), x3);
        acc += d * sc + x_sum * bi;
    }

    acc = simd_sum(acc);

    if (lane == 0) {
        device float *dst = Y + p.out_col_offset + r;
        if (p.epilogue == 1) {
            *dst += acc;
        } else {
            *dst = acc;
        }
    }
}

// ============================================================================
// 3a. Fused Decode Attention Q+K+V+Gate GEMV (M = 1, 3088 rows in 1 dispatch!)
//     Eliminates 33 barriers/token + eliminates 16-TG gate_proj tail stall!
//     Grid: (3088, 1, 1), Threads: (32, 1, 1)
// ============================================================================
kernel void gemv_qkvg_q8_f32(
    device const uint4  *WQ [[buffer(0)]], device const uchar *SQ [[buffer(1)]], device const uchar *BQ [[buffer(2)]],
    device const uint4  *WK [[buffer(3)]], device const uchar *SK [[buffer(4)]], device const uchar *BK [[buffer(5)]],
    device const uint4  *WV [[buffer(6)]], device const uchar *SV [[buffer(7)]], device const uchar *BV [[buffer(8)]],
    device const uint4  *WG [[buffer(9)]], device const uchar *SG [[buffer(10)]], device const uchar *BG [[buffer(11)]],
    device const float4 *X  [[buffer(12)]],
    device float        *Y  [[buffer(13)]], // [3088]
    device const DecState *state [[buffer(14)]],
    constant QKVGParams &p  [[buffer(15)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int out_idx = int(tgid);
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w;
    device const uchar *s;
    device const uchar *b;
    int bshift;
    if (out_idx < 2048) {
        int r = out_idx;
        w = WQ + r * k16; s = SQ + (r * ng) * 2; b = BQ + (r * ng) * 2; bshift = p.q_shift;
    } else if (out_idx < 2560) {
        int r = out_idx - 2048;
        w = WK + r * k16; s = SK + (r * ng) * 2; b = BK + (r * ng) * 2; bshift = p.k_shift;
    } else if (out_idx < 3072) {
        int r = out_idx - 2560;
        w = WV + r * k16; s = SV + (r * ng) * 2; b = BV + (r * ng) * 2; bshift = p.v_shift;
    } else {
        int r = out_idx - 3072;
        w = WG + r * k16; s = SG + (r * ng) * 2; b = BG + (r * ng) * 2; bshift = p.g_shift;
    }

    float acc = 0.0f;
    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float4 x0 = X[c4 + 0];
        float4 x1 = X[c4 + 1];
        float4 x2 = X[c4 + 2];
        float4 x3 = X[c4 + 3];
        float4 xsum4 = x0 + x1 + x2 + x3;
        float x_sum = xsum4.x + xsum4.y + xsum4.z + xsum4.w;

        float sc = simd_shuffle(is_leader ? load_bf16(s, g) : 0.0f, grp_leader);
        float bi = simd_shuffle(is_leader ? load_bf16(b, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w, col16, bshift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);

        float d = dot(float4(as_type<uchar4>(q0)), x0)
                + dot(float4(as_type<uchar4>(q1)), x1)
                + dot(float4(as_type<uchar4>(q2)), x2)
                + dot(float4(as_type<uchar4>(q3)), x3);
        acc += d * sc + x_sum * bi;
    }

    acc = simd_sum(acc);
    if (lane == 0) {
        Y[out_idx] = acc;
    }
}

// ============================================================================
// 3b. Fused Decode MLP Gate+Up+SwiGLU GEMV: out[r] = silu(w1[r]·x) * (w3[r]·x)
//     128-bit uint4 aligned loads, 1 row/TG (32 threads = 1 SG).
//     Grid: (I, 1, 1), Threads: (32, 1, 1)
// ============================================================================
kernel void gemv_swiglu_q8_f32(
    device const uint4  *W1    [[buffer(0)]], // 16-byte aligned [I, D/16]
    device const uchar  *S1    [[buffer(1)]], // [I, D/64] bf16
    device const uchar  *B1    [[buffer(2)]], // [I, D/64] bf16
    device const uint4  *W3    [[buffer(3)]], // 16-byte aligned [I, D/16]
    device const uchar  *S3    [[buffer(4)]], // [I, D/64] bf16
    device const uchar  *B3    [[buffer(5)]], // [I, D/64] bf16
    device const float4 *X     [[buffer(6)]], // [D/4]
    device float        *Y     [[buffer(7)]], // [I]
    device const DecState *state [[buffer(8)]],
    constant SwiGLUParams &p   [[buffer(9)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r = int(tgid);
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w1 = W1 + r * k16;
    device const uint4 *w3 = W3 + r * k16;
    device const uchar *s1 = S1 + (r * ng) * 2;
    device const uchar *b1 = B1 + (r * ng) * 2;
    device const uchar *s3 = S3 + (r * ng) * 2;
    device const uchar *b3 = B3 + (r * ng) * 2;

    float acc1 = 0.0f;
    float acc3 = 0.0f;

    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float4 x0 = X[c4 + 0];
        float4 x1 = X[c4 + 1];
        float4 x2 = X[c4 + 2];
        float4 x3 = X[c4 + 3];
        float4 xsum4 = x0 + x1 + x2 + x3;
        float x_sum = xsum4.x + xsum4.y + xsum4.z + xsum4.w;

        float sc1 = simd_shuffle(is_leader ? load_bf16(s1, g) : 0.0f, grp_leader);
        float bi1 = simd_shuffle(is_leader ? load_bf16(b1, g) : 0.0f, grp_leader);
        float sc3 = simd_shuffle(is_leader ? load_bf16(s3, g) : 0.0f, grp_leader);
        float bi3 = simd_shuffle(is_leader ? load_bf16(b3, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w1, col16, p.w1_byte_shift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);
        float d1 = dot(float4(as_type<uchar4>(q0)), x0)
                 + dot(float4(as_type<uchar4>(q1)), x1)
                 + dot(float4(as_type<uchar4>(q2)), x2)
                 + dot(float4(as_type<uchar4>(q3)), x3);
        acc1 += d1 * sc1 + x_sum * bi1;

        load_u8x16_aligned16(w3, col16, p.w3_byte_shift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);
        float d3 = dot(float4(as_type<uchar4>(q0)), x0)
                 + dot(float4(as_type<uchar4>(q1)), x1)
                 + dot(float4(as_type<uchar4>(q2)), x2)
                 + dot(float4(as_type<uchar4>(q3)), x3);
        acc3 += d3 * sc3 + x_sum * bi3;
    }

    acc1 = simd_sum(acc1);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        Y[r] = silu_f32(acc1) * acc3;
    }
}

// ============================================================================
// 3c. Small-M (2 <= M <= 4) Prefill Tail GEMV: reads 128-bit weights ONCE for all M tokens!
//     4x faster than padded simdgroup_matrix GEMM on short prefill tail chunks.
//     Grid: (N, 1, 1), Threads: (32, 1, 1)
// ============================================================================
kernel void gemv_small_q8_f32(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]], // [M, K/4]
    device float        *Y      [[buffer(4)]], // [M, out_stride]
    constant GemvParams &p      [[buffer(5)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint lane [[thread_index_in_simdgroup]]
) {
    const int r = int(tgid);
    const int k4 = p.K >> 2;
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int M = p.M;
    const int bshift = p.w_byte_shift;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w = W + r * k16;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    device const float4 *X0 = X + 0 * k4;
    device const float4 *X1 = X + (M > 1 ? 1 : 0) * k4;
    device const float4 *X2 = X + (M > 2 ? 2 : 0) * k4;
    device const float4 *X3 = X + (M > 3 ? 3 : 0) * k4;

    float a0 = 0.0f, a1 = 0.0f, a2 = 0.0f, a3 = 0.0f;

    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float sc = simd_shuffle(is_leader ? load_bf16(s, g) : 0.0f, grp_leader);
        float bi = simd_shuffle(is_leader ? load_bf16(b, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w, col16, bshift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);
        float4 fq0 = float4(as_type<uchar4>(q0)) * sc + bi;
        float4 fq1 = float4(as_type<uchar4>(q1)) * sc + bi;
        float4 fq2 = float4(as_type<uchar4>(q2)) * sc + bi;
        float4 fq3 = float4(as_type<uchar4>(q3)) * sc + bi;

        a0 += dot(fq0, X0[c4]) + dot(fq1, X0[c4 + 1]) + dot(fq2, X0[c4 + 2]) + dot(fq3, X0[c4 + 3]);
        if (M > 1) a1 += dot(fq0, X1[c4]) + dot(fq1, X1[c4 + 1]) + dot(fq2, X1[c4 + 2]) + dot(fq3, X1[c4 + 3]);
        if (M > 2) a2 += dot(fq0, X2[c4]) + dot(fq1, X2[c4 + 1]) + dot(fq2, X2[c4 + 2]) + dot(fq3, X2[c4 + 3]);
        if (M > 3) a3 += dot(fq0, X3[c4]) + dot(fq1, X3[c4 + 1]) + dot(fq2, X3[c4 + 2]) + dot(fq3, X3[c4 + 3]);
    }

    a0 = simd_sum(a0);
    if (M > 1) a1 = simd_sum(a1);
    if (M > 2) a2 = simd_sum(a2);
    if (M > 3) a3 = simd_sum(a3);

    if (lane == 0) {
        float vals[4] = { a0, a1, a2, a3 };
        for (int m = 0; m < M; ++m) {
            device float *dst = Y + m * p.out_stride + p.out_col_offset + r;
            if (p.epilogue == 1) *dst += vals[m];
            else *dst = vals[m];
        }
    }
}

// ============================================================================
// 3d. Medium-M (5 <= M <= 16) PLD Verify GEMM via simdgroup_matrix (TM=16, TN=64, TK=64)
//     Zero wasted rows, 4 SGs arranged 1x4 of 16x16 tiles, 2x sX reuse vs TM=32/TN=32.
//     Grid: ((N + 63) / 64, 1, 1), Threads: (128, 1, 1)
// ============================================================================
kernel void gemm_affine_q8_m16_f32(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]],
    device float        *Y      [[buffer(4)]],
    constant GemvParams &p      [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int n0 = int(tgid.x) * 64;
    if (n0 >= p.N) return;

    const int k4 = p.K >> 2;
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int bshift = p.w_byte_shift;

    threadgroup union {
        struct {
            half sX[16][72];
            half sW[64][72];
        } tiles;
        float sOut[16][64];
    } smem;

    simdgroup_float8x8 c00(0.0f), c01(0.0f);
    simdgroup_float8x8 c10(0.0f), c11(0.0f);

    const int xr_base = int(tid >> 4);     // 0..7
    const int xc4 = int(tid & 15);         // 0..15

    const int wr0 = int(tid >> 2);         // 0..31
    const int wr1 = wr0 + 32;              // 32..63
    const int wc16 = int(tid & 3);         // 0..3
    const bool valid_w0 = (n0 + wr0) < p.N;
    const bool valid_w1 = (n0 + wr1) < p.N;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (wc16 == 0);
    const bool is_edge = (wc16 == 3);

    device const uint4 *w_row0 = W + (valid_w0 ? (n0 + wr0) * k16 : 0);
    device const uchar *s_row0 = scales + (valid_w0 ? ((n0 + wr0) * ng) * 2 : 0);
    device const uchar *b_row0 = biases + (valid_w0 ? ((n0 + wr0) * ng) * 2 : 0);

    device const uint4 *w_row1 = W + (valid_w1 ? (n0 + wr1) * k16 : 0);
    device const uchar *s_row1 = scales + (valid_w1 ? ((n0 + wr1) * ng) * 2 : 0);
    device const uchar *b_row1 = biases + (valid_w1 ? ((n0 + wr1) * ng) * 2 : 0);

    const int sg_n = int(sg) * 16;         // 0, 16, 32, 48

    for (int g = 0; g < ng; ++g) {
        const int g4 = g << 4;
        const int g16 = g << 2;

        #pragma unroll
        for (int dr = 0; dr < 16; dr += 8) {
            int r = dr + xr_base;
            half4 hv = (r < p.M)
                ? half4(clamp(X[r * k4 + g4 + xc4], -65000.0f, 65000.0f))
                : half4(0.0h);
            ((threadgroup half4 *)&smem.tiles.sX[r][xc4 << 2])[0] = hv;
        }

        // Load weight rows 0..31
        {
            float sc_raw = (valid_w0 && is_leader) ? load_bf16(s_row0, g) : 0.0f;
            float bi_raw = (valid_w0 && is_leader) ? load_bf16(b_row0, g) : 0.0f;
            half sc = half(simd_shuffle(sc_raw, grp_leader));
            half bi = half(simd_shuffle(bi_raw, grp_leader));

            uint q0, q1, q2, q3;
            load_u8x16_aligned16(w_row0, g16 + wc16, bshift, is_edge, q0, q1, q2, q3);

            threadgroup half4 *dw = (threadgroup half4 *)&smem.tiles.sW[wr0][wc16 << 4];
            if (valid_w0) {
                dw[0] = half4(as_type<uchar4>(q0)) * sc + bi;
                dw[1] = half4(as_type<uchar4>(q1)) * sc + bi;
                dw[2] = half4(as_type<uchar4>(q2)) * sc + bi;
                dw[3] = half4(as_type<uchar4>(q3)) * sc + bi;
            } else {
                dw[0] = half4(0.0h); dw[1] = half4(0.0h); dw[2] = half4(0.0h); dw[3] = half4(0.0h);
            }
        }

        // Load weight rows 32..63
        {
            float sc_raw = (valid_w1 && is_leader) ? load_bf16(s_row1, g) : 0.0f;
            float bi_raw = (valid_w1 && is_leader) ? load_bf16(b_row1, g) : 0.0f;
            half sc = half(simd_shuffle(sc_raw, grp_leader));
            half bi = half(simd_shuffle(bi_raw, grp_leader));

            uint q0, q1, q2, q3;
            load_u8x16_aligned16(w_row1, g16 + wc16, bshift, is_edge, q0, q1, q2, q3);

            threadgroup half4 *dw = (threadgroup half4 *)&smem.tiles.sW[wr1][wc16 << 4];
            if (valid_w1) {
                dw[0] = half4(as_type<uchar4>(q0)) * sc + bi;
                dw[1] = half4(as_type<uchar4>(q1)) * sc + bi;
                dw[2] = half4(as_type<uchar4>(q2)) * sc + bi;
                dw[3] = half4(as_type<uchar4>(q3)) * sc + bi;
            } else {
                dw[0] = half4(0.0h); dw[1] = half4(0.0h); dw[2] = half4(0.0h); dw[3] = half4(0.0h);
            }
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (int kk = 0; kk < 64; kk += 8) {
            simdgroup_half8x8 a0, a1, b0, b1;
            simdgroup_load(a0, &smem.tiles.sX[0][kk], 72, ulong2(0, 0), false);
            simdgroup_load(a1, &smem.tiles.sX[8][kk], 72, ulong2(0, 0), false);
            simdgroup_load(b0, &smem.tiles.sW[sg_n + 0][kk], 72, ulong2(0, 0), true);
            simdgroup_load(b1, &smem.tiles.sW[sg_n + 8][kk], 72, ulong2(0, 0), true);

            simdgroup_multiply_accumulate(c00, a0, b0, c00);
            simdgroup_multiply_accumulate(c01, a0, b1, c01);
            simdgroup_multiply_accumulate(c10, a1, b0, c10);
            simdgroup_multiply_accumulate(c11, a1, b1, c11);
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    simdgroup_store(c00, &smem.sOut[0][sg_n + 0], 64, ulong2(0, 0), false);
    simdgroup_store(c01, &smem.sOut[0][sg_n + 8], 64, ulong2(0, 0), false);
    simdgroup_store(c10, &smem.sOut[8][sg_n + 0], 64, ulong2(0, 0), false);
    simdgroup_store(c11, &smem.sOut[8][sg_n + 8], 64, ulong2(0, 0), false);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (int dr = 0; dr < 16; dr += 8) {
        int r = dr + xr_base;
        if (r < p.M) {
            int col = xc4 * 4;
            device float *dst = Y + r * p.out_stride + p.out_col_offset + n0 + col;
            #pragma unroll
            for (int j = 0; j < 4; ++j) {
                if (n0 + col + j < p.N) {
                    if (p.epilogue == 1) dst[j] += smem.sOut[r][col + j];
                    else dst[j] = smem.sOut[r][col + j];
                }
            }
        }
    }
}

// ============================================================================
// 4a. GEMM Affine Q8 via simdgroup_matrix (TM=32, TN=32, TK=64) for 5 <= M <= 32
//     Grid: ((N + 31) / 32, (M + 31) / 32, 1), Threads: (128, 1, 1) = 4 SGs (2x2 of 16x16)
// ============================================================================
kernel void gemm_affine_q8_m32_f32(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]],
    device float        *Y      [[buffer(4)]],
    constant GemvParams &p      [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int n0 = int(tgid.x) * 32;
    const int m0 = int(tgid.y) * 32;
    if (m0 >= p.M || n0 >= p.N) return;

    const int k4 = p.K >> 2;
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int bshift = p.w_byte_shift;

    threadgroup union {
        struct {
            half sX[32][72];
            half sW[32][72];
        } tiles;
        float sOut[32][32];
    } smem;

    simdgroup_float8x8 c00(0.0f), c01(0.0f);
    simdgroup_float8x8 c10(0.0f), c11(0.0f);

    const int xr_base = int(tid >> 4);     // 0..7
    const int xc4 = int(tid & 15);         // 0..15

    const int wr = int(tid >> 2);          // 0..31
    const int wc16 = int(tid & 3);         // 0..3
    const bool valid_w = (n0 + wr) < p.N;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (wc16 == 0);
    const bool is_edge = (wc16 == 3);
    device const uint4 *w_row = W + (valid_w ? (n0 + wr) * k16 : 0);
    device const uchar *s_row = scales + (valid_w ? ((n0 + wr) * ng) * 2 : 0);
    device const uchar *b_row = biases + (valid_w ? ((n0 + wr) * ng) * 2 : 0);

    const int sg_m = int(sg >> 1) * 16;    // 0 or 16
    const int sg_n = int(sg & 1) * 16;     // 0 or 16

    for (int g = 0; g < ng; ++g) {
        const int g4 = g << 4;
        const int g16 = g << 2;

        #pragma unroll
        for (int dr = 0; dr < 32; dr += 8) {
            int r = dr + xr_base;
            half4 hv = (m0 + r < p.M)
                ? half4(clamp(X[(m0 + r) * k4 + g4 + xc4], -65000.0f, 65000.0f))
                : half4(0.0h);
            ((threadgroup half4 *)&smem.tiles.sX[r][xc4 << 2])[0] = hv;
        }

        float sc_raw = (valid_w && is_leader) ? load_bf16(s_row, g) : 0.0f;
        float bi_raw = (valid_w && is_leader) ? load_bf16(b_row, g) : 0.0f;
        half sc = half(simd_shuffle(sc_raw, grp_leader));
        half bi = half(simd_shuffle(bi_raw, grp_leader));

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w_row, g16 + wc16, bshift, is_edge, q0, q1, q2, q3);

        threadgroup half4 *dw = (threadgroup half4 *)&smem.tiles.sW[wr][wc16 << 4];
        if (valid_w) {
            dw[0] = half4(as_type<uchar4>(q0)) * sc + bi;
            dw[1] = half4(as_type<uchar4>(q1)) * sc + bi;
            dw[2] = half4(as_type<uchar4>(q2)) * sc + bi;
            dw[3] = half4(as_type<uchar4>(q3)) * sc + bi;
        } else {
            dw[0] = half4(0.0h); dw[1] = half4(0.0h); dw[2] = half4(0.0h); dw[3] = half4(0.0h);
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (int kk = 0; kk < 64; kk += 8) {
            simdgroup_half8x8 a0, a1, b0, b1;
            simdgroup_load(a0, &smem.tiles.sX[sg_m + 0][kk], 72, ulong2(0, 0), false);
            simdgroup_load(a1, &smem.tiles.sX[sg_m + 8][kk], 72, ulong2(0, 0), false);
            simdgroup_load(b0, &smem.tiles.sW[sg_n + 0][kk], 72, ulong2(0, 0), true);
            simdgroup_load(b1, &smem.tiles.sW[sg_n + 8][kk], 72, ulong2(0, 0), true);

            simdgroup_multiply_accumulate(c00, a0, b0, c00);
            simdgroup_multiply_accumulate(c01, a0, b1, c01);
            simdgroup_multiply_accumulate(c10, a1, b0, c10);
            simdgroup_multiply_accumulate(c11, a1, b1, c11);
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    simdgroup_store(c00, &smem.sOut[sg_m + 0][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c01, &smem.sOut[sg_m + 0][sg_n + 8], 32, ulong2(0, 0), false);
    simdgroup_store(c10, &smem.sOut[sg_m + 8][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c11, &smem.sOut[sg_m + 8][sg_n + 8], 32, ulong2(0, 0), false);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (int dr = 0; dr < 32; dr += 8) {
        int r = dr + xr_base;
        if (m0 + r < p.M) {
            int col = xc4 * 2;
            device float *dst = Y + (m0 + r) * p.out_stride + p.out_col_offset + n0 + col;
            if (n0 + col < p.N) {
                if (p.epilogue == 1) dst[0] += smem.sOut[r][col];
                else dst[0] = smem.sOut[r][col];
            }
            if (n0 + col + 1 < p.N) {
                if (p.epilogue == 1) dst[1] += smem.sOut[r][col + 1];
                else dst[1] = smem.sOut[r][col + 1];
            }
        }
    }
}

// ============================================================================
// 4b. GEMM Affine Q8 via simdgroup_matrix (TM=64, TN=32, TK=64) for M > 32
//     Grid: ((N + 31) / 32, (M + 63) / 64, 1), Threads: (128, 1, 1) = 4 SGs (2x2 of 32x16)
// ============================================================================
kernel void gemm_affine_q8_f32(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]],
    device float        *Y      [[buffer(4)]],
    constant GemvParams &p      [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int n0 = int(tgid.x) * 32;
    const int m0 = int(tgid.y) * 64;
    if (m0 >= p.M || n0 >= p.N) return;

    const int k4 = p.K >> 2;
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int bshift = p.w_byte_shift;

    threadgroup union {
        struct {
            half sX[64][72];
            half sW[32][72];
        } tiles;
        float sOut[64][32];
    } smem;

    simdgroup_float8x8 c00(0.0f), c01(0.0f);
    simdgroup_float8x8 c10(0.0f), c11(0.0f);
    simdgroup_float8x8 c20(0.0f), c21(0.0f);
    simdgroup_float8x8 c30(0.0f), c31(0.0f);

    const int xr_base = int(tid >> 4);
    const int xc4 = int(tid & 15);

    const int wr = int(tid >> 2);
    const int wc16 = int(tid & 3);
    const bool valid_w = (n0 + wr) < p.N;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (wc16 == 0);
    const bool is_edge = (wc16 == 3);
    device const uint4 *w_row = W + (valid_w ? (n0 + wr) * k16 : 0);
    device const uchar *s_row = scales + (valid_w ? ((n0 + wr) * ng) * 2 : 0);
    device const uchar *b_row = biases + (valid_w ? ((n0 + wr) * ng) * 2 : 0);

    const int sg_m = int(sg >> 1) * 32;
    const int sg_n = int(sg & 1) * 16;

    for (int g = 0; g < ng; ++g) {
        const int g4 = g << 4;
        const int g16 = g << 2;

        #pragma unroll
        for (int dr = 0; dr < 64; dr += 8) {
            int r = dr + xr_base;
            half4 hv = (m0 + r < p.M)
                ? half4(clamp(X[(m0 + r) * k4 + g4 + xc4], -65000.0f, 65000.0f))
                : half4(0.0h);
            ((threadgroup half4 *)&smem.tiles.sX[r][xc4 << 2])[0] = hv;
        }

        float sc_raw = (valid_w && is_leader) ? load_bf16(s_row, g) : 0.0f;
        float bi_raw = (valid_w && is_leader) ? load_bf16(b_row, g) : 0.0f;
        half sc = half(simd_shuffle(sc_raw, grp_leader));
        half bi = half(simd_shuffle(bi_raw, grp_leader));

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w_row, g16 + wc16, bshift, is_edge, q0, q1, q2, q3);

        threadgroup half4 *dw = (threadgroup half4 *)&smem.tiles.sW[wr][wc16 << 4];
        if (valid_w) {
            dw[0] = half4(as_type<uchar4>(q0)) * sc + bi;
            dw[1] = half4(as_type<uchar4>(q1)) * sc + bi;
            dw[2] = half4(as_type<uchar4>(q2)) * sc + bi;
            dw[3] = half4(as_type<uchar4>(q3)) * sc + bi;
        } else {
            dw[0] = half4(0.0h); dw[1] = half4(0.0h); dw[2] = half4(0.0h); dw[3] = half4(0.0h);
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);

        #pragma unroll
        for (int kk = 0; kk < 64; kk += 8) {
            simdgroup_half8x8 a0, a1, a2, a3, b0, b1;
            simdgroup_load(a0, &smem.tiles.sX[sg_m +  0][kk], 72, ulong2(0, 0), false);
            simdgroup_load(a1, &smem.tiles.sX[sg_m +  8][kk], 72, ulong2(0, 0), false);
            simdgroup_load(a2, &smem.tiles.sX[sg_m + 16][kk], 72, ulong2(0, 0), false);
            simdgroup_load(a3, &smem.tiles.sX[sg_m + 24][kk], 72, ulong2(0, 0), false);
            simdgroup_load(b0, &smem.tiles.sW[sg_n +  0][kk], 72, ulong2(0, 0), true);
            simdgroup_load(b1, &smem.tiles.sW[sg_n +  8][kk], 72, ulong2(0, 0), true);

            simdgroup_multiply_accumulate(c00, a0, b0, c00);
            simdgroup_multiply_accumulate(c01, a0, b1, c01);
            simdgroup_multiply_accumulate(c10, a1, b0, c10);
            simdgroup_multiply_accumulate(c11, a1, b1, c11);
            simdgroup_multiply_accumulate(c20, a2, b0, c20);
            simdgroup_multiply_accumulate(c21, a2, b1, c21);
            simdgroup_multiply_accumulate(c30, a3, b0, c30);
            simdgroup_multiply_accumulate(c31, a3, b1, c31);
        }

        threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    simdgroup_store(c00, &smem.sOut[sg_m +  0][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c01, &smem.sOut[sg_m +  0][sg_n + 8], 32, ulong2(0, 0), false);
    simdgroup_store(c10, &smem.sOut[sg_m +  8][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c11, &smem.sOut[sg_m +  8][sg_n + 8], 32, ulong2(0, 0), false);
    simdgroup_store(c20, &smem.sOut[sg_m + 16][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c21, &smem.sOut[sg_m + 16][sg_n + 8], 32, ulong2(0, 0), false);
    simdgroup_store(c30, &smem.sOut[sg_m + 24][sg_n + 0], 32, ulong2(0, 0), false);
    simdgroup_store(c31, &smem.sOut[sg_m + 24][sg_n + 8], 32, ulong2(0, 0), false);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (int dr = 0; dr < 64; dr += 8) {
        int r = dr + xr_base;
        if (m0 + r < p.M) {
            int col = xc4 * 2;
            device float *dst = Y + (m0 + r) * p.out_stride + p.out_col_offset + n0 + col;
            if (n0 + col < p.N) {
                if (p.epilogue == 1) dst[0] += smem.sOut[r][col];
                else dst[0] = smem.sOut[r][col];
            }
            if (n0 + col + 1 < p.N) {
                if (p.epilogue == 1) dst[1] += smem.sOut[r][col + 1];
                else dst[1] = smem.sOut[r][col + 1];
            }
        }
    }
}

// ============================================================================
// 5. SwiGLU from fused [w1; w3] buffer ([M, 2*I] -> [M, I], used for prefill M > 1)
//    Grid: (I / 256, M, 1), Threads: (256, 1, 1)
// ============================================================================
kernel void swiglu_f32(
    device const float *gate_up [[buffer(0)]],
    device float       *out_ffn [[buffer(1)]],
    device const DecState *state [[buffer(2)]],
    constant int &I             [[buffer(3)]],
    constant int &check_done    [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (check_done != 0 && state->done != 0) return;
    const int i = int(gid.x);
    if (i >= I) return;
    const int m = int(gid.y);
    const int base = m * (2 * I);
    float g = gate_up[base + i];
    float u = gate_up[base + I + i];
    out_ffn[m * I + i] = silu_f32(g) * u;
}

// ============================================================================
// 6. LFM3 ShortConv (conv_L_cache = 7)
//    Grid: (D / 256, 1, 1), Threads: (256, 1, 1)
// ============================================================================
kernel void lfm3_short_conv(
    device const float *proj       [[buffer(0)]],
    device const uchar *conv_w     [[buffer(1)]],
    device float       *conv_state [[buffer(2)]],
    device float       *out_y      [[buffer(3)]],
    device const DecState *state   [[buffer(4)]],
    constant int &D                [[buffer(5)]],
    constant int &M                [[buffer(6)]],
    constant int &check_done       [[buffer(7)]],
    uint gid [[thread_position_in_grid]]
) {
    if (check_done != 0 && state->done != 0) return;
    const int c = int(gid);
    if (c >= D) return;

    float w0 = load_bf16(conv_w, c * 7 + 0);
    float w1 = load_bf16(conv_w, c * 7 + 1);
    float w2 = load_bf16(conv_w, c * 7 + 2);
    float w3 = load_bf16(conv_w, c * 7 + 3);
    float w4 = load_bf16(conv_w, c * 7 + 4);
    float w5 = load_bf16(conv_w, c * 7 + 5);
    float w6 = load_bf16(conv_w, c * 7 + 6);

    float s0 = conv_state[0 * D + c];
    float s1 = conv_state[1 * D + c];
    float s2 = conv_state[2 * D + c];
    float s3 = conv_state[3 * D + c];
    float s4 = conv_state[4 * D + c];
    float s5 = conv_state[5 * D + c];

    const int stride = 3 * D;
    for (int m = 0; m < M; ++m) {
        const int base = m * stride;
        float b_val = proj[base + c];
        float c_val = proj[base + D + c];
        float x_val = proj[base + 2 * D + c];
        float bx = b_val * x_val;

        float acc = s0 * w0 + s1 * w1 + s2 * w2 + s3 * w3 + s4 * w4 + s5 * w5 + bx * w6;
        s0 = s1; s1 = s2; s2 = s3; s3 = s4; s4 = s5; s5 = bx;
        out_y[m * D + c] = c_val * acc;
    }

    conv_state[0 * D + c] = s0;
    conv_state[1 * D + c] = s1;
    conv_state[2 * D + c] = s2;
    conv_state[3 * D + c] = s3;
    conv_state[4 * D + c] = s4;
    conv_state[5 * D + c] = s5;
}

// ============================================================================
// 7. LFM3 Attention Prep: QK-RMSNorm (head_dim=128) + Proportional/Full Split-Half RoPE
//    Grid: (20, M, 1), Threads: (64, 1, 1) = 2 SG
// ============================================================================
kernel void lfm3_attn_prep(
    device const float  *proj    [[buffer(0)]],
    device const uchar  *q_norm  [[buffer(1)]],
    device const uchar  *k_norm  [[buffer(2)]],
    device float        *q_out   [[buffer(3)]],
    device ushort       *k_cache [[buffer(4)]],
    device ushort       *v_cache [[buffer(5)]],
    device const DecState *state [[buffer(6)]],
    constant AttnPrepParams &p   [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (p.pos0 < 0 && state->done != 0) return;

    const int block = int(tgid.x);
    const int m = int(tgid.y);
    const int pos = p.pos0 >= 0 ? (p.pos0 + m) : state->pos;
    const bool is_q = (block < 16);
    const int head = is_q ? block : (block - 16);

    device const float *src = is_q
        ? (proj + m * 3088 + head * 128)
        : (proj + m * 3088 + 2048 + head * 128);
    device const uchar *nw = is_q ? q_norm : k_norm;

    float v0 = src[int(tid)];
    float v1 = src[int(tid) + 64];

    float sq = simd_sum(v0 * v0 + v1 * v1);
    threadgroup float sg_sq[2];
    if (lane == 0) sg_sq[sg] = sq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float inv_rms = rsqrt((sg_sq[0] + sg_sq[1]) * (1.0f / 128.0f) + p.eps);
    v0 *= inv_rms * load_bf16(nw, int(tid));
    v1 *= inv_rms * load_bf16(nw, int(tid) + 64);

    if (int(tid) < p.rot_pairs) {
        float freq = pow(p.rope_theta, -float(2 * int(tid)) * (1.0f / 128.0f));
        float angle = float(pos) * freq;
        float c = cos(angle);
        float s = sin(angle);
        float r0 = v0 * c - v1 * s;
        float r1 = v1 * c + v0 * s;
        v0 = r0;
        v1 = r1;
    }

    if (is_q) {
        device float *dst = q_out + m * 2048 + head * 128;
        dst[int(tid)]      = v0;
        dst[int(tid) + 64] = v1;
    } else {
        const int slot = (p.cache_mask > 0) ? (pos & p.cache_mask) : pos;
        const int kv_off = (head * p.max_seq + slot) * 128;
        k_cache[kv_off + int(tid)]      = f32_to_bf16(v0);
        k_cache[kv_off + int(tid) + 64] = f32_to_bf16(v1);

        device const float *v_src = proj + m * 3088 + 2560 + head * 128;
        v_cache[kv_off + int(tid)]      = f32_to_bf16(v_src[int(tid)]);
        v_cache[kv_off + int(tid) + 64] = f32_to_bf16(v_src[int(tid) + 64]);
    }
}

// ============================================================================
// 8. LFM3 GQA Attention (16 Q heads, 4 KV heads, head_dim=128) + Per-Head Sigmoid Gate
//    Grid: (16, M, 1), Threads: (128, 1, 1) = 4 SG/head
// ============================================================================
kernel void lfm3_attn_step(
    device const float4  *q_in     [[buffer(0)]],
    device const float   *proj     [[buffer(1)]],
    device const ushort4 *k_cache  [[buffer(2)]],
    device const ushort4 *v_cache  [[buffer(3)]],
    device float4        *attn_out [[buffer(4)]],
    device const DecState *state   [[buffer(5)]],
    constant AttnStepParams &p     [[buffer(6)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (p.pos0 < 0 && state->done != 0) return;

    const int head = int(tgid.x);
    const int m = int(tgid.y);
    const int pos = p.pos0 >= 0 ? (p.pos0 + m) : state->pos;
    const int t_start = (p.window_size > 0) ? max(0, pos - p.window_size + 1) : 0;
    const int t_end = pos + 1;
    const int kv_head = head >> 2;

    float4 q = q_in[m * 512 + head * 32 + lane] * ATTN_SCALE;

    device const ushort4 *K_head = k_cache + kv_head * p.max_seq * 32;
    device const ushort4 *V_head = v_cache + kv_head * p.max_seq * 32;

    float m_val = -INFINITY;
    float l_val = 0.0f;
    float4 acc = float4(0.0f);

    for (int t = t_start + int(sg); t < t_end; t += 4) {
        const int slot = (p.cache_mask > 0) ? (t & p.cache_mask) : t;
        float4 k = bf16x4_to_f32(K_head[slot * 32 + lane]);
        float score = simd_sum(dot(q, k));
        float m_new = max(m_val, score);
        float alpha = (m_val == -INFINITY) ? 0.0f : exp(m_val - m_new);
        float beta = exp(score - m_new);
        float4 v = bf16x4_to_f32(V_head[slot * 32 + lane]);
        acc = acc * alpha + v * beta;
        l_val = l_val * alpha + beta;
        m_val = m_new;
    }

    threadgroup float sg_m[4];
    threadgroup float sg_l[4];
    threadgroup float4 sg_acc[4][32];

    if (lane == 0) {
        sg_m[sg] = m_val;
        sg_l[sg] = l_val;
    }
    sg_acc[sg][lane] = acc;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0) {
        float m_all = max(max(sg_m[0], sg_m[1]), max(sg_m[2], sg_m[3]));
        float l_all = 0.0f;
        float4 out = float4(0.0f);
        for (int i = 0; i < 4; ++i) {
            if (sg_l[i] > 0.0f) {
                float sc = exp(sg_m[i] - m_all);
                l_all += sg_l[i] * sc;
                out += sg_acc[i][lane] * sc;
            }
        }
        float gate = sigmoid_f32(proj[m * 3088 + 3072 + head]);
        out *= (gate / l_all);
        attn_out[m * 512 + head * 32 + lane] = out;
    }
}

// ============================================================================
// 9. Fused LM Head (Tied Q8 Embed) + Per-TG Argmax (vocab = 128000, 32000 TGs)
//    128-bit uint4 aligned loads, 1 row/SG x 4 SGs = 4 rows/TG.
//    Grid: (vocab / 4, 1, 1), Threads: (128, 1, 1)
// ============================================================================
kernel void lm_head_argmax_q8(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]],
    device ArgmaxPair   *pairs  [[buffer(4)]],
    device const DecState *state [[buffer(5)]],
    constant LMHeadParams &p    [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r = int(tgid) * 4 + int(sg);
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int bshift = p.w_byte_shift;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w = W + r * k16;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    float acc = 0.0f;

    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float4 x0 = X[c4 + 0];
        float4 x1 = X[c4 + 1];
        float4 x2 = X[c4 + 2];
        float4 x3 = X[c4 + 3];
        float4 xsum4 = x0 + x1 + x2 + x3;
        float x_sum = xsum4.x + xsum4.y + xsum4.z + xsum4.w;

        float sc = simd_shuffle(is_leader ? load_bf16(s, g) : 0.0f, grp_leader);
        float bi = simd_shuffle(is_leader ? load_bf16(b, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w, col16, bshift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);

        float d = dot(float4(as_type<uchar4>(q0)), x0)
                + dot(float4(as_type<uchar4>(q1)), x1)
                + dot(float4(as_type<uchar4>(q2)), x2)
                + dot(float4(as_type<uchar4>(q3)), x3);
        acc += d * sc + x_sum * bi;
    }

    acc = simd_sum(acc);

    threadgroup float sg_val[4];
    if (lane == 0) {
        sg_val[sg] = acc;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0 && lane == 0) {
        int base_r = int(tgid) * 4;
        float bv = sg_val[0]; int bi = base_r + 0;
        for (int i = 1; i < 4; ++i) {
            if (sg_val[i] > bv) {
                bv = sg_val[i];
                bi = base_r + i;
            }
        }
        pairs[tgid] = ArgmaxPair{ bv, bi };
    }
}

// ============================================================================
// 10. Final Argmax Reduction + DecState Update (1 TG x 256 threads)
// ============================================================================
kernel void argmax_reduce(
    device const ArgmaxPair *pairs [[buffer(0)]],
    device DecState         *state [[buffer(1)]],
    device int              *out_tokens [[buffer(2)]],
    constant int &num_pairs        [[buffer(3)]],
    constant int &check_done       [[buffer(4)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    float bv = -INFINITY;
    int bi = 0;
    for (int i = int(tid); i < num_pairs; i += 256) {
        ArgmaxPair p = pairs[i];
        if (p.val > bv || (p.val == bv && p.idx < bi)) {
            bv = p.val;
            bi = p.idx;
        }
    }

    for (uint off = 16; off > 0; off >>= 1) {
        float ov = simd_shuffle_down(bv, off);
        int oi = simd_shuffle_down(bi, off);
        if (ov > bv || (ov == bv && oi < bi)) {
            bv = ov;
            bi = oi;
        }
    }

    threadgroup float sg_val[8];
    threadgroup int sg_idx[8];
    if (lane == 0) {
        sg_val[sg] = bv;
        sg_idx[sg] = bi;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0) {
        float best_v = sg_val[0];
        int best_i = sg_idx[0];
        for (int i = 1; i < 8; ++i) {
            if (sg_val[i] > best_v || (sg_val[i] == best_v && sg_idx[i] < best_i)) {
                best_v = sg_val[i];
                best_i = sg_idx[i];
            }
        }
        if (best_i == state->stop0 || best_i == state->stop1) {
            state->stopped_by_eos = 1;
            state->done = 1;
        } else {
            int cnt = state->out_count;
            out_tokens[cnt] = best_i;
            cnt += 1;
            state->out_count = cnt;
            state->token_id = best_i;
            state->pos += 1;
            if (cnt >= state->max_tokens) {
                state->done = 1;
            }
        }
    }
}

// ============================================================================
// 11. Prompt Lookup Decoding (PLD) Kernels: ShortConv Verify/Rewind + Batched LM Head
// ============================================================================
struct LMHeadBatchParams {
    int K;
    int M;
    int num_pairs;
    int w_byte_shift;
};

// ShortConv forward for M <= 16 verification tokens that also records the pre-batch
// 6-slot conv state plus each token's bx = B * X into `conv_hist` ([hist_stride, D])
// so `lfm3_short_conv_rewind` can restore the exact state after any prefix 1..<M.
// Grid: (D / 256, 1, 1), Threads: (256, 1, 1)
kernel void lfm3_short_conv_verify(
    device const float *proj       [[buffer(0)]],
    device const uchar *conv_w     [[buffer(1)]],
    device float       *conv_state [[buffer(2)]],
    device float       *conv_hist  [[buffer(3)]],
    device float       *out_y      [[buffer(4)]],
    constant int &D                [[buffer(5)]],
    constant int &M                [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    const int c = int(gid);
    if (c >= D) return;

    float w0 = load_bf16(conv_w, c * 7 + 0);
    float w1 = load_bf16(conv_w, c * 7 + 1);
    float w2 = load_bf16(conv_w, c * 7 + 2);
    float w3 = load_bf16(conv_w, c * 7 + 3);
    float w4 = load_bf16(conv_w, c * 7 + 4);
    float w5 = load_bf16(conv_w, c * 7 + 5);
    float w6 = load_bf16(conv_w, c * 7 + 6);

    float s0 = conv_state[0 * D + c];
    float s1 = conv_state[1 * D + c];
    float s2 = conv_state[2 * D + c];
    float s3 = conv_state[3 * D + c];
    float s4 = conv_state[4 * D + c];
    float s5 = conv_state[5 * D + c];

    conv_hist[0 * D + c] = s0;
    conv_hist[1 * D + c] = s1;
    conv_hist[2 * D + c] = s2;
    conv_hist[3 * D + c] = s3;
    conv_hist[4 * D + c] = s4;
    conv_hist[5 * D + c] = s5;

    const int stride = 3 * D;
    for (int m = 0; m < M; ++m) {
        const int base = m * stride;
        float b_val = proj[base + c];
        float c_val = proj[base + D + c];
        float x_val = proj[base + 2 * D + c];
        float bx = b_val * x_val;

        conv_hist[(6 + m) * D + c] = bx;

        float acc = s0 * w0 + s1 * w1 + s2 * w2 + s3 * w3 + s4 * w4 + s5 * w5 + bx * w6;
        s0 = s1; s1 = s2; s2 = s3; s3 = s4; s4 = s5; s5 = bx;
        out_y[m * D + c] = c_val * acc;
    }

    conv_state[0 * D + c] = s0;
    conv_state[1 * D + c] = s1;
    conv_state[2 * D + c] = s2;
    conv_state[3 * D + c] = s3;
    conv_state[4 * D + c] = s4;
    conv_state[5 * D + c] = s5;
}

// Rewinds all ShortConv layers' conv_state to the exact state after `committed` tokens
// of the previous `lfm3_short_conv_verify` pass in a single dispatch.
// Grid: (D / 256, num_conv_layers, 1), Threads: (256, 1, 1)
kernel void lfm3_short_conv_rewind(
    device const float *conv_hist  [[buffer(0)]], // [num_conv_layers, hist_stride, D]
    device float       *conv_state [[buffer(1)]], // [num_conv_layers, 6, D]
    constant int &D                [[buffer(2)]],
    constant int &hist_stride      [[buffer(3)]],
    constant int &committed        [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    if (c >= D) return;
    const int layer = int(gid.y);
    device const float *hist = conv_hist + (layer * hist_stride) * D;
    device float *st = conv_state + (layer * 6) * D;

    st[0 * D + c] = hist[(committed + 0) * D + c];
    st[1 * D + c] = hist[(committed + 1) * D + c];
    st[2 * D + c] = hist[(committed + 2) * D + c];
    st[3 * D + c] = hist[(committed + 3) * D + c];
    st[4 * D + c] = hist[(committed + 4) * D + c];
    st[5 * D + c] = hist[(committed + 5) * D + c];
}

// Batched Fused LM Head (Tied Q8 Embed) + Per-TG Argmax for M <= 16 rows.
// Reads each embed_tokens weight row ONCE from DRAM and scores all M vectors
// using named float4 register accumulators (zero stack spilling on Apple GPU).
// Grid: (vocab / 4, 1, 1), Threads: (128, 1, 1)
kernel void lm_head_argmax_batch_q8(
    device const uint4  *W      [[buffer(0)]],
    device const uchar  *scales [[buffer(1)]],
    device const uchar  *biases [[buffer(2)]],
    device const float4 *X      [[buffer(3)]], // [M, K/4]
    device ArgmaxPair   *pairs  [[buffer(4)]], // [M, num_pairs]
    constant LMHeadBatchParams &p [[buffer(5)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    const int r = int(tgid) * 4 + int(sg);
    const int k4 = p.K >> 2;
    const int k16 = p.K >> 4;
    const int ng = p.K >> 6;
    const int M = p.M;
    const int bshift = p.w_byte_shift;
    const ushort grp_leader = ushort(lane & ~3u);
    const bool is_leader = (lane & 3u) == 0u;
    const bool is_edge = (lane == 31u);

    device const uint4 *w = W + r * k16;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    float4 a0 = float4(0.0f);
    float4 a1 = float4(0.0f);
    float4 a2 = float4(0.0f);
    float4 a3 = float4(0.0f);

    // normBuf is allocated for prefillChunkSize (64) rows, so row indices 0..15 are always in-bounds.
    for (int g = int(lane >> 2), col16 = int(lane); g < ng; g += 8, col16 += 32) {
        int c4 = col16 << 2;
        float sc = simd_shuffle(is_leader ? load_bf16(s, g) : 0.0f, grp_leader);
        float bi = simd_shuffle(is_leader ? load_bf16(b, g) : 0.0f, grp_leader);

        uint q0, q1, q2, q3;
        load_u8x16_aligned16(w, col16, bshift, is_edge || (col16 + 1 == k16), q0, q1, q2, q3);

        uint qs[4] = { q0, q1, q2, q3 };
        #pragma unroll
        for (int sub = 0; sub < 4; ++sub) {
            float4 wf = float4(as_type<uchar4>(qs[sub])) * sc + bi;
            device const float4 *Xc = X + c4 + sub;
            a0.x += dot(wf, Xc[0 * k4]);
            a0.y += dot(wf, Xc[1 * k4]);
            if (M > 2) {
                a0.z += dot(wf, Xc[2 * k4]);
                a0.w += dot(wf, Xc[3 * k4]);
            }
            if (M > 4) {
                a1.x += dot(wf, Xc[4 * k4]);
                a1.y += dot(wf, Xc[5 * k4]);
                a1.z += dot(wf, Xc[6 * k4]);
                a1.w += dot(wf, Xc[7 * k4]);
            }
            if (M > 8) {
                a2.x += dot(wf, Xc[8 * k4]);
                a2.y += dot(wf, Xc[9 * k4]);
                a2.z += dot(wf, Xc[10 * k4]);
                a2.w += dot(wf, Xc[11 * k4]);
            }
            if (M > 12) {
                a3.x += dot(wf, Xc[12 * k4]);
                a3.y += dot(wf, Xc[13 * k4]);
                a3.z += dot(wf, Xc[14 * k4]);
                a3.w += dot(wf, Xc[15 * k4]);
            }
        }
    }

    a0 = simd_sum(a0);
    if (M > 4)  a1 = simd_sum(a1);
    if (M > 8)  a2 = simd_sum(a2);
    if (M > 12) a3 = simd_sum(a3);

    threadgroup float4 sg_v[4][4]; // [chunk 0..3][sg 0..3]
    if (lane == 0) {
        sg_v[0][sg] = a0;
        sg_v[1][sg] = a1;
        sg_v[2][sg] = a2;
        sg_v[3][sg] = a3;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0 && int(lane) < M) {
        const int m = int(lane);
        const int chunk = m >> 2;
        const int elem = m & 3;
        const int base_r = int(tgid) * 4;
        float v0 = sg_v[chunk][0][elem];
        float v1 = sg_v[chunk][1][elem];
        float v2 = sg_v[chunk][2][elem];
        float v3 = sg_v[chunk][3][elem];
        float bv = v0; int bi = base_r + 0;
        if (v1 > bv) { bv = v1; bi = base_r + 1; }
        if (v2 > bv) { bv = v2; bi = base_r + 2; }
        if (v3 > bv) { bv = v3; bi = base_r + 3; }
        pairs[m * p.num_pairs + int(tgid)] = ArgmaxPair{ bv, bi };
    }
}

// Batched final argmax reduction for M rows (no DecState mutation).
// Grid: (1, M, 1), Threads: (256, 1, 1)
kernel void argmax_reduce_batch(
    device const ArgmaxPair *pairs [[buffer(0)]], // [M, num_pairs]
    device int              *out_tokens [[buffer(1)]], // [M]
    constant int &num_pairs        [[buffer(2)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int m = int(tgid.y);
    device const ArgmaxPair *row_pairs = pairs + m * num_pairs;

    float bv = -INFINITY;
    int bi = 0;
    for (int i = int(tid); i < num_pairs; i += 256) {
        ArgmaxPair p = row_pairs[i];
        if (p.val > bv || (p.val == bv && p.idx < bi)) {
            bv = p.val;
            bi = p.idx;
        }
    }

    for (uint off = 16; off > 0; off >>= 1) {
        float ov = simd_shuffle_down(bv, off);
        int oi = simd_shuffle_down(bi, off);
        if (ov > bv || (ov == bv && oi < bi)) {
            bv = ov;
            bi = oi;
        }
    }

    threadgroup float sg_val[8];
    threadgroup int sg_idx[8];
    if (lane == 0) {
        sg_val[sg] = bv;
        sg_idx[sg] = bi;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0) {
        float best_v = sg_val[0];
        int best_i = sg_idx[0];
        for (int i = 1; i < 8; ++i) {
            if (sg_val[i] > best_v || (sg_val[i] == best_v && sg_idx[i] < best_i)) {
                best_v = sg_val[i];
                best_i = sg_idx[i];
            }
        }
        out_tokens[m] = best_i;
    }
}
