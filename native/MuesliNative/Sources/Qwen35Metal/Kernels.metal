#include <metal_stdlib>
using namespace metal;

constant float GDN_Q_SCALE = 0.08838834764831845f; // 1.0 / sqrt(128.0)
constant float FULL_ATTN_SCALE = 0.0625f;          // 1.0 / sqrt(256.0)
constant float ROPE_THETA = 10000000.0f;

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

inline float4 load_u8x4(device const uchar *p, int col4) {
    int o = col4 << 2;
    return float4(p[o + 0], p[o + 1], p[o + 2], p[o + 3]);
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

inline ushort4 f32x4_to_bf16(float4 v) {
    return ushort4(
        f32_to_bf16(v.x),
        f32_to_bf16(v.y),
        f32_to_bf16(v.z),
        f32_to_bf16(v.w)
    );
}

inline float silu_f32(float x) {
    return x / (1.0f + exp(-x));
}

inline float sigmoid_f32(float x) {
    return 1.0f / (1.0f + exp(-x));
}

// ============================================================================
// 1. Quantized Q8 Embedding Lookup (D = 1024 or 2048, group_size = 64)
//    Grid: (1, M, 1), Threads: (D / 4, 1, 1)
// ============================================================================
kernel void embed_q8(
    device const uchar *W        [[buffer(0)]], // [vocab, D] uint8
    device const uchar *scales   [[buffer(1)]], // [vocab, D/64] bf16
    device const uchar *biases   [[buffer(2)]], // [vocab, D/64] bf16
    device float4       *out_x   [[buffer(3)]], // [M, D/4]
    device const int    *prompt  [[buffer(4)]], // [M] (used if use_prompt != 0)
    device const DecState *state [[buffer(5)]],
    constant int &D              [[buffer(6)]],
    constant int &use_prompt     [[buffer(7)]],
    uint tid [[thread_index_in_threadgroup]],
    uint2 tgid [[threadgroup_position_in_grid]]
) {
    if (use_prompt == 0 && state->done != 0) return;

    const int m = int(tgid.y);
    const int tok = use_prompt != 0 ? prompt[m] : state->token_id;
    const int d4 = D >> 2;
    const int ng = D >> 6;
    const int g = int(tid) >> 4; // 16 float4s = 64 elems per group

    float4 q4 = load_u8x4(W, tok * d4 + int(tid));
    float s = load_bf16(scales, tok * ng + g);
    float b = load_bf16(biases, tok * ng + g);
    out_x[m * d4 + int(tid)] = q4 * s + b;
}

// ============================================================================
// 2. RMSNorm (D = 1024 or 2048, M rows)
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
    for (int i = int(tid); i < d4; i += 256) {
        Y[i] = X[i] * r * load_bf16x4(ln_w, i);
    }
}

// ============================================================================
// 3. GEMV Affine Q8 (M = 1, N % 16 == 0, K % 128 == 0, BF16 scales/biases, FP32 X/Y)
//    Grid: (N / 16, 1, 1), Threads: (128, 1, 1) = 4 SG x 4 rows
// ============================================================================
kernel void gemv_affine_q8_f32(
    device const uchar  *W      [[buffer(0)]], // [N, K] uint8
    device const uchar  *scales [[buffer(1)]], // [N, K/64] bf16
    device const uchar  *biases [[buffer(2)]], // [N, K/64] bf16
    device const float4 *X      [[buffer(3)]], // [K/4]
    device float        *Y      [[buffer(4)]], // [N]
    device const DecState *state [[buffer(5)]],
    constant GemvParams &p      [[buffer(6)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r0 = int(tgid) * 16 + int(sg) * 4;
    const int k4 = p.K >> 2;
    const int ng = p.K >> 6;
    const int half_warp = int(lane >> 4);

    device const uchar *w0 = W + (r0 + 0) * p.K;
    device const uchar *w1 = W + (r0 + 1) * p.K;
    device const uchar *w2 = W + (r0 + 2) * p.K;
    device const uchar *w3 = W + (r0 + 3) * p.K;

    device const uchar *s0 = scales + ((r0 + 0) * ng) * 2;
    device const uchar *s1 = scales + ((r0 + 1) * ng) * 2;
    device const uchar *s2 = scales + ((r0 + 2) * ng) * 2;
    device const uchar *s3 = scales + ((r0 + 3) * ng) * 2;

    device const uchar *b0 = biases + ((r0 + 0) * ng) * 2;
    device const uchar *b1 = biases + ((r0 + 1) * ng) * 2;
    device const uchar *b2 = biases + ((r0 + 2) * ng) * 2;
    device const uchar *b3 = biases + ((r0 + 3) * ng) * 2;

    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float4 x4 = X[col4];
        float x_sum = x4.x + x4.y + x4.z + x4.w;

        acc0 += dot(load_u8x4(w0, col4), x4) * load_bf16(s0, g) + x_sum * load_bf16(b0, g);
        acc1 += dot(load_u8x4(w1, col4), x4) * load_bf16(s1, g) + x_sum * load_bf16(b1, g);
        acc2 += dot(load_u8x4(w2, col4), x4) * load_bf16(s2, g) + x_sum * load_bf16(b2, g);
        acc3 += dot(load_u8x4(w3, col4), x4) * load_bf16(s3, g) + x_sum * load_bf16(b3, g);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        device float *dst = Y + p.out_col_offset + r0;
        if (p.epilogue == 1) {
            dst[0] += acc0;
            dst[1] += acc1;
            dst[2] += acc2;
            dst[3] += acc3;
        } else {
            dst[0] = acc0;
            dst[1] = acc1;
            dst[2] = acc2;
            dst[3] = acc3;
        }
    }
}

// ============================================================================
// 4. GEMM Affine Q8 (Batched prefill: 4 tokens x 16 rows per TG, 4x weight reuse)
//    Grid: (N / 16, (M + 3) / 4, 1), Threads: (128, 1, 1)
// ============================================================================
kernel void gemm_affine_q8_f32(
    device const uchar  *W      [[buffer(0)]], // [N, K] uint8
    device const uchar  *scales [[buffer(1)]], // [N, K/64] bf16
    device const uchar  *biases [[buffer(2)]], // [N, K/64] bf16
    device const float4 *X      [[buffer(3)]], // [M, K/4]
    device float        *Y      [[buffer(4)]], // [M, N]
    constant GemvParams &p      [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int r0 = int(tgid.x) * 16 + int(sg) * 4;
    const int m0 = int(tgid.y) * 4;
    if (m0 >= p.M) return;
    const int frames = min(4, p.M - m0);

    const int k4 = p.K >> 2;
    const int ng = p.K >> 6;
    const int half_warp = int(lane >> 4);

    device const float4 *X0 = X + (m0 + 0) * k4;
    device const float4 *X1 = X + (m0 + (frames > 1 ? 1 : 0)) * k4;
    device const float4 *X2 = X + (m0 + (frames > 2 ? 2 : 0)) * k4;
    device const float4 *X3 = X + (m0 + (frames > 3 ? 3 : 0)) * k4;

    device const uchar *w0 = W + (r0 + 0) * p.K;
    device const uchar *w1 = W + (r0 + 1) * p.K;
    device const uchar *w2 = W + (r0 + 2) * p.K;
    device const uchar *w3 = W + (r0 + 3) * p.K;

    device const uchar *s0 = scales + ((r0 + 0) * ng) * 2;
    device const uchar *s1 = scales + ((r0 + 1) * ng) * 2;
    device const uchar *s2 = scales + ((r0 + 2) * ng) * 2;
    device const uchar *s3 = scales + ((r0 + 3) * ng) * 2;

    device const uchar *b0 = biases + ((r0 + 0) * ng) * 2;
    device const uchar *b1 = biases + ((r0 + 1) * ng) * 2;
    device const uchar *b2 = biases + ((r0 + 2) * ng) * 2;
    device const uchar *b3 = biases + ((r0 + 3) * ng) * 2;

    float4 acc0 = float4(0.0f), acc1 = float4(0.0f), acc2 = float4(0.0f), acc3 = float4(0.0f);

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float4 x0 = X0[col4];
        float4 x1 = X1[col4];
        float4 x2 = X2[col4];
        float4 x3 = X3[col4];
        float4 xsum = float4(
            x0.x + x0.y + x0.z + x0.w,
            x1.x + x1.y + x1.z + x1.w,
            x2.x + x2.y + x2.z + x2.w,
            x3.x + x3.y + x3.z + x3.w
        );

        float4 q0 = load_u8x4(w0, col4);
        acc0 += float4(dot(q0, x0), dot(q0, x1), dot(q0, x2), dot(q0, x3)) * load_bf16(s0, g) + xsum * load_bf16(b0, g);

        float4 q1 = load_u8x4(w1, col4);
        acc1 += float4(dot(q1, x0), dot(q1, x1), dot(q1, x2), dot(q1, x3)) * load_bf16(s1, g) + xsum * load_bf16(b1, g);

        float4 q2 = load_u8x4(w2, col4);
        acc2 += float4(dot(q2, x0), dot(q2, x1), dot(q2, x2), dot(q2, x3)) * load_bf16(s2, g) + xsum * load_bf16(b2, g);

        float4 q3 = load_u8x4(w3, col4);
        acc3 += float4(dot(q3, x0), dot(q3, x1), dot(q3, x2), dot(q3, x3)) * load_bf16(s3, g) + xsum * load_bf16(b3, g);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        for (int f = 0; f < frames; ++f) {
            device float *dst = Y + (m0 + f) * p.out_stride + p.out_col_offset + r0;
            if (p.epilogue == 1) {
                dst[0] += acc0[f];
                dst[1] += acc1[f];
                dst[2] += acc2[f];
                dst[3] += acc3[f];
            } else {
                dst[0] = acc0[f];
                dst[1] = acc1[f];
                dst[2] = acc2[f];
                dst[3] = acc3[f];
            }
        }
    }
}

// ============================================================================
// 5. SwiGLU from fused [gate; up] buffer ([M, 2*I] -> [M, I])
//    Grid: (I / 256, M, 1), Threads: (256, 1, 1)
// ============================================================================
kernel void swiglu_f32(
    device const float *gate_up [[buffer(0)]], // [M, 2*I]
    device float       *out_ffn [[buffer(1)]], // [M, I]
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
// 6. Gated DeltaNet: Causal Depthwise Conv1d (k=4) + SiLU
//    Input: proj[M, 8224] (first 6144 = QKV). Updates convState[3, 6144] in-place.
//    Grid: (6144 / 256 = 24, 1, 1), Threads: (256, 1, 1)
// ============================================================================
kernel void gdn_conv_silu(
    device const float *proj       [[buffer(0)]], // [M, 8224]
    device const uchar *conv_w     [[buffer(1)]], // [6144, 4] bf16
    device float       *conv_state [[buffer(2)]], // [3, 6144]
    device float       *conv_out   [[buffer(3)]], // [M, 6144]
    device const DecState *state   [[buffer(4)]],
    constant int &M                [[buffer(5)]],
    constant int &check_done       [[buffer(6)]],
    uint gid [[thread_position_in_grid]]
) {
    if (check_done != 0 && state->done != 0) return;
    const int c = int(gid);
    if (c >= 6144) return;

    float w0 = load_bf16(conv_w, c * 4 + 0);
    float w1 = load_bf16(conv_w, c * 4 + 1);
    float w2 = load_bf16(conv_w, c * 4 + 2);
    float w3 = load_bf16(conv_w, c * 4 + 3);

    float s0 = conv_state[0 * 6144 + c];
    float s1 = conv_state[1 * 6144 + c];
    float s2 = conv_state[2 * 6144 + c];

    for (int m = 0; m < M; ++m) {
        float x = proj[m * 8224 + c];
        float acc = s0 * w0 + s1 * w1 + s2 * w2 + x * w3;
        s0 = s1;
        s1 = s2;
        s2 = x;
        conv_out[m * 6144 + c] = silu_f32(acc);
    }

    conv_state[0 * 6144 + c] = s0;
    conv_state[1 * 6144 + c] = s1;
    conv_state[2 * 6144 + c] = s2;
}

// ============================================================================
// 7. Gated DeltaNet: Per-head L2-Norm on Q (scaled by 1/sqrt(128)) and K (unscaled)
//    Grid: (32, M, 1) — 0..15 = Q heads, 16..31 = K heads; Threads: (32, 1, 1)
// ============================================================================
kernel void gdn_l2norm_qk(
    device float4 *conv_out      [[buffer(0)]], // [M, 1536] float4 (= [M, 6144] float)
    device const DecState *state [[buffer(1)]],
    constant int &check_done     [[buffer(2)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int head = int(tgid.x); // 0..15 = Q, 16..31 = K
    const int m = int(tgid.y);
    device float4 *ptr = conv_out + m * 1536 + head * 32;

    float4 v = ptr[lane];
    float sq = simd_sum(dot(v, v));
    float scale = (head < 16 ? GDN_Q_SCALE : 1.0f) * rsqrt(sq + 1e-6f);
    ptr[lane] = v * scale;
}

// ============================================================================
// 8. Gated DeltaNet: Recurrent State Update over M tokens (Kahan summation)
//    State layout: [16, 128, 128] float (Hv, Dv, Dk)
//    Grid: (1, 32, 16) -> 4 dv rows per TG (128 threads = 4 SG), 16 hv heads
// ============================================================================
kernel void gdn_recurrent(
    device const float *conv_out   [[buffer(0)]], // [M, 6144] (Q: 0..2047, K: 2048..4095, V: 4096..6143)
    device const float *proj       [[buffer(1)]], // [M, 8224] (b: 8192..8207, a: 8208..8223)
    device const uchar *a_log      [[buffer(2)]], // [16] bf16
    device const uchar *dt_bias    [[buffer(3)]], // [16] bf16
    device float4      *rec_state  [[buffer(4)]], // [16, 128, 32] float4
    device float       *out_y      [[buffer(5)]], // [M, 2048]
    device const DecState *state   [[buffer(6)]],
    constant int &M                [[buffer(7)]],
    constant int &check_done       [[buffer(8)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int hv = int(tgid.z);
    const int dv = int(tgid.y) * 4 + int(sg);

    device float4 *st_ptr = rec_state + (hv * 128 + dv) * 32;
    float4 st = st_ptr[lane];

    const float neg_exp_a_log = -exp(load_bf16(a_log, hv));
    const float dt_b = load_bf16(dt_bias, hv);

    device const float4 *conv_f4 = (device const float4 *)conv_out;

    for (int m = 0; m < M; ++m) {
        float b_val = proj[m * 8224 + 8192 + hv];
        float a_val = proj[m * 8224 + 8208 + hv];
        float beta = sigmoid_f32(b_val);
        float sp_in = a_val + dt_b;
        float sp = sp_in > 20.0f ? sp_in : log(1.0f + exp(sp_in));
        float g = exp(neg_exp_a_log * sp);

        float4 q4 = conv_f4[m * 1536 + hv * 32 + int(lane)];
        float4 k4 = conv_f4[m * 1536 + 512 + hv * 32 + int(lane)];
        float v_val = conv_out[m * 6144 + 4096 + hv * 128 + dv];

        st *= g;
        float kv_mem = 0.0f;
        {
            #pragma clang fp reassociate(off)
            #pragma clang fp contract(off)
            float comp = 0.0f;
            float p0 = st.x * k4.x;
            float c0 = p0 - comp; float n0 = kv_mem + c0; comp = (n0 - kv_mem) - c0; kv_mem = n0;
            float p1 = st.y * k4.y;
            float c1 = p1 - comp; float n1 = kv_mem + c1; comp = (n1 - kv_mem) - c1; kv_mem = n1;
            float p2 = st.z * k4.z;
            float c2 = p2 - comp; float n2 = kv_mem + c2; comp = (n2 - kv_mem) - c2; kv_mem = n2;
            float p3 = st.w * k4.w;
            float c3 = p3 - comp; float n3 = kv_mem + c3; comp = (n3 - kv_mem) - c3; kv_mem = n3;
        }
        kv_mem = simd_sum(kv_mem);

        float delta = (v_val - kv_mem) * beta;
        st += k4 * delta;
        float y_val = simd_sum(dot(st, q4));

        if (lane == 0) {
            out_y[m * 2048 + hv * 128 + dv] = y_val;
        }
    }

    st_ptr[lane] = st;
}

// ============================================================================
// 9. Gated DeltaNet: Per-head RMSNorm + SiLU(z) Gate
//    Grid: (16, M, 1), Threads: (32, 1, 1)
// ============================================================================
kernel void gdn_rms_norm_gated(
    device float4       *y_io    [[buffer(0)]], // [M, 512] float4 (= [M, 2048] float)
    device const float4 *proj    [[buffer(1)]], // [M, 2056] float4 (z starts at offset 1536)
    device const uchar  *norm_w  [[buffer(2)]], // [128] bf16
    device const DecState *state [[buffer(3)]],
    constant float &eps          [[buffer(4)]],
    constant int &check_done     [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int hv = int(tgid.x);
    const int m = int(tgid.y);
    device float4 *ptr = y_io + m * 512 + hv * 32;

    float4 y = ptr[lane];
    float sq = simd_sum(dot(y, y));
    float inv_rms = rsqrt(sq * (1.0f / 128.0f) + eps);
    float4 y_norm = y * inv_rms * load_bf16x4(norm_w, int(lane));

    float4 z = proj[m * 2056 + 1536 + hv * 32 + lane];
    float4 g = float4(silu_f32(z.x), silu_f32(z.y), silu_f32(z.z), silu_f32(z.w));
    ptr[lane] = y_norm * g;
}

// ============================================================================
// 10. Full Attention Prep: QK-RMSNorm (head_dim=256) + Partial RoPE (64 dims, split-half)
//     + BF16 KV cache write.
//     Input: proj[M, 5120] (Q+gate: 0..4095 [8x512], K: 4096..4607 [2x256], V: 4608..5119 [2x256])
//     Grid: (10, M, 1) — 0..7 = Q heads, 8..9 = KV heads; Threads: (64, 1, 1) = 2 SG
// ============================================================================
kernel void full_attn_prep(
    device const float  *proj    [[buffer(0)]], // [M, 5120]
    device const uchar  *q_norm  [[buffer(1)]], // [256] bf16
    device const uchar  *k_norm  [[buffer(2)]], // [256] bf16
    device float        *q_out   [[buffer(3)]], // [M, 2048]
    device ushort       *k_cache [[buffer(4)]], // [2, max_seq, 256] bf16
    device ushort       *v_cache [[buffer(5)]], // [2, max_seq, 256] bf16
    device const DecState *state [[buffer(6)]],
    constant int &max_seq        [[buffer(7)]],
    constant int &pos0           [[buffer(8)]], // >= 0 during prefill; < 0 during decode
    constant float &eps          [[buffer(9)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint tid   [[thread_index_in_threadgroup]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (pos0 < 0 && state->done != 0) return;

    const int block = int(tgid.x);
    const int m = int(tgid.y);
    const int pos = pos0 >= 0 ? (pos0 + m) : state->pos;
    const bool is_q = (block < 8);
    const int head = is_q ? block : (block - 8);

    device const float *src = is_q
        ? (proj + m * 5120 + head * 512)
        : (proj + m * 5120 + 4096 + head * 256);
    device const uchar *nw = is_q ? q_norm : k_norm;

    // 64 threads, each handles 4 elements strided by 64: tid, tid+64, tid+128, tid+192
    float v0 = src[int(tid) + 0];
    float v1 = src[int(tid) + 64];
    float v2 = src[int(tid) + 128];
    float v3 = src[int(tid) + 192];

    float sq = v0 * v0 + v1 * v1 + v2 * v2 + v3 * v3;
    sq = simd_sum(sq);

    threadgroup float sg_sq[2];
    if (lane == 0) sg_sq[sg] = sq;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float inv_rms = rsqrt((sg_sq[0] + sg_sq[1]) * (1.0f / 256.0f) + eps);

    v0 *= inv_rms * load_bf16(nw, int(tid) + 0);
    v1 *= inv_rms * load_bf16(nw, int(tid) + 64);
    v2 *= inv_rms * load_bf16(nw, int(tid) + 128);
    v3 *= inv_rms * load_bf16(nw, int(tid) + 192);

    // Partial RoPE on first 64 dims (v0), split-half pairs (i, i + 32)
    threadgroup float rope_buf[64];
    rope_buf[tid] = v0;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid < 32) {
        float freq = pow(ROPE_THETA, -float(2 * int(tid)) * (1.0f / 64.0f));
        float angle = float(pos) * freq;
        float c = cos(angle);
        float s = sin(angle);
        float a = rope_buf[tid];
        float b = rope_buf[tid + 32];
        rope_buf[tid]      = a * c - b * s;
        rope_buf[tid + 32] = b * c + a * s;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    v0 = rope_buf[tid];

    if (is_q) {
        device float *dst = q_out + m * 2048 + head * 256;
        dst[int(tid) + 0]   = v0;
        dst[int(tid) + 64]  = v1;
        dst[int(tid) + 128] = v2;
        dst[int(tid) + 192] = v3;
    } else {
        const int kv_off = (head * max_seq + pos) * 256;
        k_cache[kv_off + int(tid) + 0]   = f32_to_bf16(v0);
        k_cache[kv_off + int(tid) + 64]  = f32_to_bf16(v1);
        k_cache[kv_off + int(tid) + 128] = f32_to_bf16(v2);
        k_cache[kv_off + int(tid) + 192] = f32_to_bf16(v3);

        device const float *v_src = proj + m * 5120 + 4608 + head * 256;
        v_cache[kv_off + int(tid) + 0]   = f32_to_bf16(v_src[int(tid) + 0]);
        v_cache[kv_off + int(tid) + 64]  = f32_to_bf16(v_src[int(tid) + 64]);
        v_cache[kv_off + int(tid) + 128] = f32_to_bf16(v_src[int(tid) + 128]);
        v_cache[kv_off + int(tid) + 192] = f32_to_bf16(v_src[int(tid) + 192]);
    }
}

// ============================================================================
// 11. Full GQA Attention (8 Q heads, 2 KV heads, head_dim=256) + Output Gate * sigmoid(gate)
//     Grid: (8, M, 1), Threads: (128, 1, 1) = 4 SG/head, each lane handles 2 float4s (8 dims)
// ============================================================================
kernel void full_attn_step(
    device const float4  *q_in     [[buffer(0)]], // [M, 512] float4 (= [M, 2048])
    device const float4  *proj     [[buffer(1)]], // [M, 1280] float4 (gate for head h is at h*128 + 64)
    device const ushort4 *k_cache  [[buffer(2)]], // [2, max_seq, 64] ushort4 bf16
    device const ushort4 *v_cache  [[buffer(3)]], // [2, max_seq, 64] ushort4 bf16
    device float4        *attn_out [[buffer(4)]], // [M, 512] float4
    device const DecState *state   [[buffer(5)]],
    constant int &max_seq          [[buffer(6)]],
    constant int &pos0             [[buffer(7)]], // >= 0 during prefill; < 0 during decode
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    if (pos0 < 0 && state->done != 0) return;

    const int head = int(tgid.x);
    const int m = int(tgid.y);
    const int pos = pos0 >= 0 ? (pos0 + m) : state->pos;
    const int seq_len = pos + 1;
    const int kv_head = head >> 2; // 8 Q heads / 2 KV heads = 4:1 GQA

    device const float4 *Q = q_in + m * 512 + head * 64;
    float4 q_lo = Q[lane] * FULL_ATTN_SCALE;
    float4 q_hi = Q[32 + lane] * FULL_ATTN_SCALE;

    device const ushort4 *K_head = k_cache + kv_head * max_seq * 64;
    device const ushort4 *V_head = v_cache + kv_head * max_seq * 64;

    float m_val = -INFINITY;
    float l_val = 0.0f;
    float4 acc_lo = float4(0.0f);
    float4 acc_hi = float4(0.0f);

    for (int t = int(sg); t < seq_len; t += 4) {
        float4 k_lo = bf16x4_to_f32(K_head[t * 64 + lane]);
        float4 k_hi = bf16x4_to_f32(K_head[t * 64 + 32 + lane]);
        float score = simd_sum(dot(q_lo, k_lo) + dot(q_hi, k_hi));
        float m_new = max(m_val, score);
        float alpha = (m_val == -INFINITY) ? 0.0f : exp(m_val - m_new);
        float beta = exp(score - m_new);
        float4 v_lo = bf16x4_to_f32(V_head[t * 64 + lane]);
        float4 v_hi = bf16x4_to_f32(V_head[t * 64 + 32 + lane]);
        acc_lo = acc_lo * alpha + v_lo * beta;
        acc_hi = acc_hi * alpha + v_hi * beta;
        l_val = l_val * alpha + beta;
        m_val = m_new;
    }

    threadgroup float sg_m[4];
    threadgroup float sg_l[4];
    threadgroup float4 sg_lo[4][32];
    threadgroup float4 sg_hi[4][32];

    if (lane == 0) {
        sg_m[sg] = m_val;
        sg_l[sg] = l_val;
    }
    sg_lo[sg][lane] = acc_lo;
    sg_hi[sg][lane] = acc_hi;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0) {
        float m_all = max(max(sg_m[0], sg_m[1]), max(sg_m[2], sg_m[3]));
        float l_all = 0.0f;
        float4 out_lo = float4(0.0f);
        float4 out_hi = float4(0.0f);
        for (int i = 0; i < 4; ++i) {
            if (sg_l[i] > 0.0f) {
                float sc = exp(sg_m[i] - m_all);
                l_all += sg_l[i] * sc;
                out_lo += sg_lo[i][lane] * sc;
                out_hi += sg_hi[i][lane] * sc;
            }
        }
        float inv_l = 1.0f / l_all;
        out_lo *= inv_l;
        out_hi *= inv_l;

        // Apply sigmoid output gate from proj[m, head*512 + 256 ..< +512]
        device const float4 *G = proj + m * 1280 + head * 128 + 64;
        float4 g_lo = G[lane];
        float4 g_hi = G[32 + lane];
        out_lo *= float4(sigmoid_f32(g_lo.x), sigmoid_f32(g_lo.y), sigmoid_f32(g_lo.z), sigmoid_f32(g_lo.w));
        out_hi *= float4(sigmoid_f32(g_hi.x), sigmoid_f32(g_hi.y), sigmoid_f32(g_hi.z), sigmoid_f32(g_hi.w));

        device float4 *dst = attn_out + m * 512 + head * 64;
        dst[lane]      = out_lo;
        dst[32 + lane] = out_hi;
    }
}

// ============================================================================
// 12. Fused LM Head (Tied Q8 Embed) + Per-TG Argmax (vocab = 248320, 15520 TGs)
//     Grid: (vocab / 16, 1, 1), Threads: (128, 1, 1)
// ============================================================================
kernel void lm_head_argmax_q8(
    device const uchar  *W      [[buffer(0)]], // [vocab, D] uint8
    device const uchar  *scales [[buffer(1)]], // [vocab, D/64] bf16
    device const uchar  *biases [[buffer(2)]], // [vocab, D/64] bf16
    device const float4 *X      [[buffer(3)]], // [D/4] (last token hidden state)
    device ArgmaxPair   *pairs  [[buffer(4)]], // [vocab / 16]
    device const DecState *state [[buffer(5)]],
    constant int &K             [[buffer(6)]],
    constant int &check_done    [[buffer(7)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    const int r0 = int(tgid) * 16 + int(sg) * 4;
    const int k4 = K >> 2;
    const int ng = K >> 6;
    const int half_warp = int(lane >> 4);

    device const uchar *w0 = W + (r0 + 0) * K;
    device const uchar *w1 = W + (r0 + 1) * K;
    device const uchar *w2 = W + (r0 + 2) * K;
    device const uchar *w3 = W + (r0 + 3) * K;

    device const uchar *s0 = scales + ((r0 + 0) * ng) * 2;
    device const uchar *s1 = scales + ((r0 + 1) * ng) * 2;
    device const uchar *s2 = scales + ((r0 + 2) * ng) * 2;
    device const uchar *s3 = scales + ((r0 + 3) * ng) * 2;

    device const uchar *b0 = biases + ((r0 + 0) * ng) * 2;
    device const uchar *b1 = biases + ((r0 + 1) * ng) * 2;
    device const uchar *b2 = biases + ((r0 + 2) * ng) * 2;
    device const uchar *b3 = biases + ((r0 + 3) * ng) * 2;

    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float4 x4 = X[col4];
        float x_sum = x4.x + x4.y + x4.z + x4.w;

        acc0 += dot(load_u8x4(w0, col4), x4) * load_bf16(s0, g) + x_sum * load_bf16(b0, g);
        acc1 += dot(load_u8x4(w1, col4), x4) * load_bf16(s1, g) + x_sum * load_bf16(b1, g);
        acc2 += dot(load_u8x4(w2, col4), x4) * load_bf16(s2, g) + x_sum * load_bf16(b2, g);
        acc3 += dot(load_u8x4(w3, col4), x4) * load_bf16(s3, g) + x_sum * load_bf16(b3, g);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    threadgroup float sg_val[4];
    threadgroup int sg_idx[4];
    if (lane == 0) {
        float bv = acc0; int bi = r0 + 0;
        if (acc1 > bv) { bv = acc1; bi = r0 + 1; }
        if (acc2 > bv) { bv = acc2; bi = r0 + 2; }
        if (acc3 > bv) { bv = acc3; bi = r0 + 3; }
        sg_val[sg] = bv;
        sg_idx[sg] = bi;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0 && lane == 0) {
        float bv = sg_val[0]; int bi = sg_idx[0];
        for (int i = 1; i < 4; ++i) {
            if (sg_val[i] > bv || (sg_val[i] == bv && sg_idx[i] < bi)) {
                bv = sg_val[i];
                bi = sg_idx[i];
            }
        }
        pairs[tgid] = ArgmaxPair{ bv, bi };
    }
}

// ============================================================================
// 13. Final Argmax Reduction + DecState Update (1 TG x 256 threads)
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

    float best_val = -INFINITY;
    int best_idx = 0;
    for (int i = int(tid); i < num_pairs; i += 256) {
        ArgmaxPair p = pairs[i];
        if (p.val > best_val || (p.val == best_val && p.idx < best_idx)) {
            best_val = p.val;
            best_idx = p.idx;
        }
    }

    for (ushort offset = 16; offset > 0; offset >>= 1) {
        float ov = simd_shuffle_down(best_val, offset);
        int oi = simd_shuffle_down(best_idx, offset);
        if (ov > best_val || (ov == best_val && oi < best_idx)) {
            best_val = ov;
            best_idx = oi;
        }
    }

    threadgroup float sg_val[8];
    threadgroup int sg_idx[8];
    if (lane == 0) {
        sg_val[sg] = best_val;
        sg_idx[sg] = best_idx;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0) {
        float fv = sg_val[0];
        int fi = sg_idx[0];
        for (int i = 1; i < 8; ++i) {
            if (sg_val[i] > fv || (sg_val[i] == fv && sg_idx[i] < fi)) {
                fv = sg_val[i];
                fi = sg_idx[i];
            }
        }
        state->token_id = fi;
        state->pos += 1;
        if (fi == state->stop0 || fi == state->stop1) {
            state->stopped_by_eos = 1;
            state->done = 1;
        } else if (state->out_count < state->max_tokens) {
            out_tokens[state->out_count] = fi;
            state->out_count += 1;
            if (state->out_count >= state->max_tokens) {
                state->done = 1;
            }
        } else {
            state->done = 1;
        }
    }
}

// ============================================================================
// 14. Prompt Lookup Decoding (PLD) Kernels for Qwen3.5
//     - Single-pass M <= 16 GEMM (16x weight reuse, exact FP32 parity with GEMV)
//     - GDN Conv1d Verify + Rewind
//     - GDN Recurrent Verify (snapshots pre-batch state + K/V/g/beta) + Exact Kahan Rewind
//     - Batched Tied LM Head Argmax + Reduce
// ============================================================================
struct LMHeadBatchParams {
    int K;
    int M;
    int num_pairs;
};

// Batched GEMM for 5 <= M <= 16: 1 row/SG x 4 SGs = 4 rows/TG, reads W ONCE for all M tokens.
// Uses named float4 register accumulators (zero stack spilling on Apple GPU).
// Grid: (N / 4, 1, 1), Threads: (128, 1, 1)
kernel void gemm_affine_q8_m16_f32(
    device const uchar  *W      [[buffer(0)]], // [N, K] uint8
    device const uchar  *scales [[buffer(1)]], // [N, K/64] bf16
    device const uchar  *biases [[buffer(2)]], // [N, K/64] bf16
    device const float4 *X      [[buffer(3)]], // [M, K/4]
    device float        *Y      [[buffer(4)]], // [M, out_stride]
    constant GemvParams &p      [[buffer(5)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    const int r = int(tgid) * 4 + int(sg);
    if (r >= p.N) return;

    const int M = p.M;
    const int k4 = p.K >> 2;
    const int ng = p.K >> 6;
    const int half_warp = int(lane >> 4);

    device const uchar *w = W + r * p.K;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    float4 a0 = float4(0.0f);
    float4 a1 = float4(0.0f);
    float4 a2 = float4(0.0f);
    float4 a3 = float4(0.0f);

    // Input scratch buffers are allocated for prefillChunkSize (32) rows, so rows 0..15 are always in-bounds.
    // Reproduce gemv_affine_q8_f32's exact `dot(q, x) * sc + x_sum * bi` FP32 evaluation order.
    #define Q35_ACC_ROW(ACC_COMP, ROW_IDX) do { \
        float4 xm = Xc[(ROW_IDX) * k4]; \
        float x_sum = xm.x + xm.y + xm.z + xm.w; \
        (ACC_COMP) += dot(qf, xm) * sc + x_sum * bi; \
    } while (0)

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float sc = load_bf16(s, g);
        float bi = load_bf16(b, g);
        float4 qf = load_u8x4(w, col4);

        device const float4 *Xc = X + col4;
        Q35_ACC_ROW(a0.x, 0);
        Q35_ACC_ROW(a0.y, 1);
        Q35_ACC_ROW(a0.z, 2);
        Q35_ACC_ROW(a0.w, 3);

        if (M > 4) {
            Q35_ACC_ROW(a1.x, 4);
            Q35_ACC_ROW(a1.y, 5);
            Q35_ACC_ROW(a1.z, 6);
            Q35_ACC_ROW(a1.w, 7);
        }
        if (M > 8) {
            Q35_ACC_ROW(a2.x, 8);
            Q35_ACC_ROW(a2.y, 9);
            Q35_ACC_ROW(a2.z, 10);
            Q35_ACC_ROW(a2.w, 11);
        }
        if (M > 12) {
            Q35_ACC_ROW(a3.x, 12);
            Q35_ACC_ROW(a3.y, 13);
            Q35_ACC_ROW(a3.z, 14);
            Q35_ACC_ROW(a3.w, 15);
        }
    }
    #undef Q35_ACC_ROW

    a0 = simd_sum(a0);
    if (M > 4)  a1 = simd_sum(a1);
    if (M > 8)  a2 = simd_sum(a2);
    if (M > 12) a3 = simd_sum(a3);

    if (lane == 0) {
        const int col = p.out_col_offset + r;
        const int st = p.out_stride;
        if (p.epilogue == 1) {
            Y[0 * st + col] += a0.x;
            if (M > 1)  Y[1 * st + col] += a0.y;
            if (M > 2)  Y[2 * st + col] += a0.z;
            if (M > 3)  Y[3 * st + col] += a0.w;
            if (M > 4)  Y[4 * st + col] += a1.x;
            if (M > 5)  Y[5 * st + col] += a1.y;
            if (M > 6)  Y[6 * st + col] += a1.z;
            if (M > 7)  Y[7 * st + col] += a1.w;
            if (M > 8)  Y[8 * st + col] += a2.x;
            if (M > 9)  Y[9 * st + col] += a2.y;
            if (M > 10) Y[10 * st + col] += a2.z;
            if (M > 11) Y[11 * st + col] += a2.w;
            if (M > 12) Y[12 * st + col] += a3.x;
            if (M > 13) Y[13 * st + col] += a3.y;
            if (M > 14) Y[14 * st + col] += a3.z;
            if (M > 15) Y[15 * st + col] += a3.w;
        } else {
            Y[0 * st + col] = a0.x;
            if (M > 1)  Y[1 * st + col] = a0.y;
            if (M > 2)  Y[2 * st + col] = a0.z;
            if (M > 3)  Y[3 * st + col] = a0.w;
            if (M > 4)  Y[4 * st + col] = a1.x;
            if (M > 5)  Y[5 * st + col] = a1.y;
            if (M > 6)  Y[6 * st + col] = a1.z;
            if (M > 7)  Y[7 * st + col] = a1.w;
            if (M > 8)  Y[8 * st + col] = a2.x;
            if (M > 9)  Y[9 * st + col] = a2.y;
            if (M > 10) Y[10 * st + col] = a2.z;
            if (M > 11) Y[11 * st + col] = a2.w;
            if (M > 12) Y[12 * st + col] = a3.x;
            if (M > 13) Y[13 * st + col] = a3.y;
            if (M > 14) Y[14 * st + col] = a3.z;
            if (M > 15) Y[15 * st + col] = a3.w;
        }
    }
}

// Causal depthwise Conv1d (k=4) + SiLU for M <= 16 verification tokens, saving pre-batch
// conv_state[0..2] + raw inputs x[0..<M] into conv_hist[19, 6144] for exact rewind.
// Grid: (6144 / 256 = 24, 1, 1), Threads: (256, 1, 1)
kernel void gdn_conv_silu_verify(
    device const float *proj       [[buffer(0)]], // [M, 8224]
    device const uchar *conv_w     [[buffer(1)]], // [6144, 4] bf16
    device float       *conv_state [[buffer(2)]], // [3, 6144]
    device float       *conv_hist  [[buffer(3)]], // [19, 6144]
    device float       *conv_out   [[buffer(4)]], // [M, 6144]
    constant int &M                [[buffer(5)]],
    uint gid [[thread_position_in_grid]]
) {
    const int c = int(gid);
    if (c >= 6144) return;

    float w0 = load_bf16(conv_w, c * 4 + 0);
    float w1 = load_bf16(conv_w, c * 4 + 1);
    float w2 = load_bf16(conv_w, c * 4 + 2);
    float w3 = load_bf16(conv_w, c * 4 + 3);

    float s0 = conv_state[0 * 6144 + c];
    float s1 = conv_state[1 * 6144 + c];
    float s2 = conv_state[2 * 6144 + c];

    conv_hist[0 * 6144 + c] = s0;
    conv_hist[1 * 6144 + c] = s1;
    conv_hist[2 * 6144 + c] = s2;

    for (int m = 0; m < M; ++m) {
        float x = proj[m * 8224 + c];
        conv_hist[(3 + m) * 6144 + c] = x;
        float acc = s0 * w0 + s1 * w1 + s2 * w2 + x * w3;
        s0 = s1;
        s1 = s2;
        s2 = x;
        conv_out[m * 6144 + c] = silu_f32(acc);
    }

    conv_state[0 * 6144 + c] = s0;
    conv_state[1 * 6144 + c] = s1;
    conv_state[2 * 6144 + c] = s2;
}

// Rewinds all linear layers' conv_state to the exact state after `committed` tokens.
// Grid: (6144 / 256 = 24, num_linear_layers, 1), Threads: (256, 1, 1)
kernel void gdn_conv_rewind(
    device const float *conv_hist  [[buffer(0)]], // [num_linear, hist_stride, 6144]
    device float       *conv_state [[buffer(1)]], // [num_linear, 3, 6144]
    constant int &hist_stride      [[buffer(2)]],
    constant int &committed        [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int c = int(gid.x);
    if (c >= 6144) return;
    const int layer = int(gid.y);
    device const float *hist = conv_hist + (layer * hist_stride) * 6144;
    device float *st = conv_state + (layer * 3) * 6144;

    st[0 * 6144 + c] = hist[(committed + 0) * 6144 + c];
    st[1 * 6144 + c] = hist[(committed + 1) * 6144 + c];
    st[2 * 6144 + c] = hist[(committed + 2) * 6144 + c];
}

// Gated DeltaNet recurrent update for M <= 16 verification tokens that also snapshots the
// pre-batch recurrent state and per-token (K, V, g, beta) for exact bit-for-bit replay.
// Grid: (1, 32, 16), Threads: (128, 1, 1)
kernel void gdn_recurrent_verify(
    device const float *conv_out       [[buffer(0)]], // [M, 6144]
    device const float *proj           [[buffer(1)]], // [M, 8224]
    device const uchar *a_log          [[buffer(2)]], // [16] bf16
    device const uchar *dt_bias        [[buffer(3)]], // [16] bf16
    device float4      *rec_state      [[buffer(4)]], // [16, 128, 32] float4
    device float4      *prev_rec_state [[buffer(5)]], // [16, 128, 32] float4
    device float4      *saved_k        [[buffer(6)]], // [max_batch, 16, 32] float4
    device float       *saved_v        [[buffer(7)]], // [max_batch, 16, 128] float
    device float2      *saved_gb       [[buffer(8)]], // [max_batch, 16] float2
    device float       *out_y          [[buffer(9)]], // [M, 2048]
    constant int &M                    [[buffer(10)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int hv = int(tgid.z);
    const int dv = int(tgid.y) * 4 + int(sg);

    const int st_idx = (hv * 128 + dv) * 32 + int(lane);
    float4 st = rec_state[st_idx];
    prev_rec_state[st_idx] = st;

    const float neg_exp_a_log = -exp(load_bf16(a_log, hv));
    const float dt_b = load_bf16(dt_bias, hv);

    device const float4 *conv_f4 = (device const float4 *)conv_out;

    for (int m = 0; m < M; ++m) {
        float b_val = proj[m * 8224 + 8192 + hv];
        float a_val = proj[m * 8224 + 8208 + hv];
        float beta = sigmoid_f32(b_val);
        float sp_in = a_val + dt_b;
        float sp = sp_in > 20.0f ? sp_in : log(1.0f + exp(sp_in));
        float g = exp(neg_exp_a_log * sp);

        float4 q4 = conv_f4[m * 1536 + hv * 32 + int(lane)];
        float4 k4 = conv_f4[m * 1536 + 512 + hv * 32 + int(lane)];
        float v_val = conv_out[m * 6144 + 4096 + hv * 128 + dv];

        if (dv == 0) {
            saved_k[(m * 16 + hv) * 32 + int(lane)] = k4;
            if (lane == 0) {
                saved_gb[m * 16 + hv] = float2(g, beta);
            }
        }
        if (lane == 0) {
            saved_v[(m * 16 + hv) * 128 + dv] = v_val;
        }

        st *= g;
        float kv_mem = 0.0f;
        {
            #pragma clang fp reassociate(off)
            #pragma clang fp contract(off)
            float comp = 0.0f;
            float p0 = st.x * k4.x;
            float c0 = p0 - comp; float n0 = kv_mem + c0; comp = (n0 - kv_mem) - c0; kv_mem = n0;
            float p1 = st.y * k4.y;
            float c1 = p1 - comp; float n1 = kv_mem + c1; comp = (n1 - kv_mem) - c1; kv_mem = n1;
            float p2 = st.z * k4.z;
            float c2 = p2 - comp; float n2 = kv_mem + c2; comp = (n2 - kv_mem) - c2; kv_mem = n2;
            float p3 = st.w * k4.w;
            float c3 = p3 - comp; float n3 = kv_mem + c3; comp = (n3 - kv_mem) - c3; kv_mem = n3;
        }
        kv_mem = simd_sum(kv_mem);

        float delta = (v_val - kv_mem) * beta;
        st += k4 * delta;
        float y_val = simd_sum(dot(st, q4));

        if (lane == 0) {
            out_y[m * 2048 + hv * 128 + dv] = y_val;
        }
    }

    rec_state[st_idx] = st;
}

// Replays exact Kahan-sum GDN recurrence for `committed` steps from `prev_rec_states`
// across all linear layers in one dispatch, restoring exact bit-for-bit recurrent state.
// Grid: (num_linear_layers, 32, 16), Threads: (128, 1, 1)
kernel void gdn_recurrent_rewind(
    device const float4 *prev_rec_states [[buffer(0)]], // [num_linear, 16, 128, 32] float4
    device const float4 *saved_k         [[buffer(1)]], // [num_linear, max_batch, 16, 32] float4
    device const float  *saved_v         [[buffer(2)]], // [num_linear, max_batch, 16, 128] float
    device const float2 *saved_gb        [[buffer(3)]], // [num_linear, max_batch, 16] float2
    device float4       *rec_states      [[buffer(4)]], // [num_linear, 16, 128, 32] float4
    constant int &max_batch              [[buffer(5)]],
    constant int &committed              [[buffer(6)]],
    uint3 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int layer = int(tgid.x);
    const int hv = int(tgid.z);
    const int dv = int(tgid.y) * 4 + int(sg);

    const int st_idx = layer * (16 * 128 * 32) + (hv * 128 + dv) * 32 + int(lane);
    float4 st = prev_rec_states[st_idx];

    device const float4 *lk = saved_k + layer * (max_batch * 16 * 32);
    device const float  *lv = saved_v + layer * (max_batch * 16 * 128);
    device const float2 *lgb = saved_gb + layer * (max_batch * 16);

    for (int m = 0; m < committed; ++m) {
        float2 gb = lgb[m * 16 + hv];
        float g = gb.x;
        float beta = gb.y;
        float4 k4 = lk[(m * 16 + hv) * 32 + int(lane)];
        float v_val = lv[(m * 16 + hv) * 128 + dv];

        st *= g;
        float kv_mem = 0.0f;
        {
            #pragma clang fp reassociate(off)
            #pragma clang fp contract(off)
            float comp = 0.0f;
            float p0 = st.x * k4.x;
            float c0 = p0 - comp; float n0 = kv_mem + c0; comp = (n0 - kv_mem) - c0; kv_mem = n0;
            float p1 = st.y * k4.y;
            float c1 = p1 - comp; float n1 = kv_mem + c1; comp = (n1 - kv_mem) - c1; kv_mem = n1;
            float p2 = st.z * k4.z;
            float c2 = p2 - comp; float n2 = kv_mem + c2; comp = (n2 - kv_mem) - c2; kv_mem = n2;
            float p3 = st.w * k4.w;
            float c3 = p3 - comp; float n3 = kv_mem + c3; comp = (n3 - kv_mem) - c3; kv_mem = n3;
        }
        kv_mem = simd_sum(kv_mem);

        float delta = (v_val - kv_mem) * beta;
        st += k4 * delta;
    }

    rec_states[st_idx] = st;
}

// Batched Fused LM Head (Tied Q8 Embed) + Per-TG Argmax for M <= 16 rows.
// 1 row/SG x 4 SGs = 4 rows/TG, reads each weight row ONCE for all M vectors
// using named float4 register accumulators (zero stack spilling on Apple GPU).
// Grid: (vocab / 4, 1, 1), Threads: (128, 1, 1)
kernel void lm_head_argmax_batch_q8(
    device const uchar  *W      [[buffer(0)]], // [vocab, K] uint8
    device const uchar  *scales [[buffer(1)]], // [vocab, K/64] bf16
    device const uchar  *biases [[buffer(2)]], // [vocab, K/64] bf16
    device const float4 *X      [[buffer(3)]], // [M, K/4]
    device ArgmaxPair   *pairs  [[buffer(4)]], // [M, num_pairs]
    constant LMHeadBatchParams &p [[buffer(5)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    const int r = int(tgid) * 4 + int(sg);
    const int M = p.M;
    const int k4 = p.K >> 2;
    const int ng = p.K >> 6;
    const int half_warp = int(lane >> 4);

    device const uchar *w = W + r * p.K;
    device const uchar *s = scales + (r * ng) * 2;
    device const uchar *b = biases + (r * ng) * 2;

    float4 a0 = float4(0.0f);
    float4 a1 = float4(0.0f);
    float4 a2 = float4(0.0f);
    float4 a3 = float4(0.0f);

    // normBuf is allocated for prefillChunkSize (32) rows, so rows 0..15 are always in-bounds.
    // Reproduce lm_head_argmax_q8's exact `dot(q, x) * sc + x_sum * bi` FP32 evaluation order.
    #define Q35_LM_ACC_ROW(ACC_COMP, ROW_IDX) do { \
        float4 xm = Xc[(ROW_IDX) * k4]; \
        float x_sum = xm.x + xm.y + xm.z + xm.w; \
        (ACC_COMP) += dot(qf, xm) * sc + x_sum * bi; \
    } while (0)

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float sc = load_bf16(s, g);
        float bi = load_bf16(b, g);
        float4 qf = load_u8x4(w, col4);

        device const float4 *Xc = X + col4;
        Q35_LM_ACC_ROW(a0.x, 0);
        Q35_LM_ACC_ROW(a0.y, 1);
        if (M > 2) {
            Q35_LM_ACC_ROW(a0.z, 2);
            Q35_LM_ACC_ROW(a0.w, 3);
        }
        if (M > 4) {
            Q35_LM_ACC_ROW(a1.x, 4);
            Q35_LM_ACC_ROW(a1.y, 5);
            Q35_LM_ACC_ROW(a1.z, 6);
            Q35_LM_ACC_ROW(a1.w, 7);
        }
        if (M > 8) {
            Q35_LM_ACC_ROW(a2.x, 8);
            Q35_LM_ACC_ROW(a2.y, 9);
            Q35_LM_ACC_ROW(a2.z, 10);
            Q35_LM_ACC_ROW(a2.w, 11);
        }
        if (M > 12) {
            Q35_LM_ACC_ROW(a3.x, 12);
            Q35_LM_ACC_ROW(a3.y, 13);
            Q35_LM_ACC_ROW(a3.z, 14);
            Q35_LM_ACC_ROW(a3.w, 15);
        }
    }
    #undef Q35_LM_ACC_ROW

    a0 = simd_sum(a0);
    if (M > 4)  a1 = simd_sum(a1);
    if (M > 8)  a2 = simd_sum(a2);
    if (M > 12) a3 = simd_sum(a3);

    threadgroup float4 sg_v[4][4];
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

    float best_val = -INFINITY;
    int best_idx = 0;
    for (int i = int(tid); i < num_pairs; i += 256) {
        ArgmaxPair p = row_pairs[i];
        if (p.val > best_val || (p.val == best_val && p.idx < best_idx)) {
            best_val = p.val;
            best_idx = p.idx;
        }
    }

    for (ushort offset = 16; offset > 0; offset >>= 1) {
        float ov = simd_shuffle_down(best_val, offset);
        int oi = simd_shuffle_down(best_idx, offset);
        if (ov > best_val || (ov == best_val && oi < best_idx)) {
            best_val = ov;
            best_idx = oi;
        }
    }

    threadgroup float sg_val[8];
    threadgroup int sg_idx[8];
    if (lane == 0) {
        sg_val[sg] = best_val;
        sg_idx[sg] = best_idx;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid == 0) {
        float fv = sg_val[0];
        int fi = sg_idx[0];
        for (int i = 1; i < 8; ++i) {
            if (sg_val[i] > fv || (sg_val[i] == fv && sg_idx[i] < fi)) {
                fv = sg_val[i];
                fi = sg_idx[i];
            }
        }
        out_tokens[m] = fi;
    }
}
