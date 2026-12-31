#include <metal_stdlib>
using namespace metal;

constant float INV_SCALE_Q_K = 0.29730177875068026f; // 1.0 / pow(128.0, 0.25)
constant float LN_EPS = 1e-5f;

struct DecState {
    int token_id;
    int pos;
    int done;
    int eos_id;
    int out_count;
    int max_tokens;
};

struct GemvParams {
    int N;
    int K;
    int epilogue; // 0 = store, 1 = relu + store, 2 = residual add
    int check_done;
};

struct CrossProjParams {
    int enc_len;
    int layer_idx;
    int is_key; // 1 = scale by INV_SCALE_Q_K, 0 = value (unscaled)
};

// ============================================================================
// 1. Token + Positional Embedding + LayerNorm (D = 1024, 256 threads = 8 SG)
// ============================================================================
kernel void embed_and_layernorm(
    device const half4 *tok_emb [[buffer(0)]],   // [7152, 256] half4
    device const half4 *pos_emb [[buffer(1)]],   // [1024, 256] half4
    device const half4 *ln_w    [[buffer(2)]],   // [256] half4
    device const half4 *ln_b    [[buffer(3)]],   // [256] half4
    device half4       *out_x   [[buffer(4)]],   // [256] half4
    device const DecState *state [[buffer(5)]],
    constant int &override_token [[buffer(6)]],  // >= 0 during prompt prefill
    constant int &override_pos   [[buffer(7)]],
    uint tid [[thread_index_in_threadgroup]],
    uint sg  [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (override_token < 0 && state->done != 0) return;

    int tok = override_token >= 0 ? override_token : state->token_id;
    int pos = override_token >= 0 ? override_pos : state->pos;

    float4 v = float4(tok_emb[tok * 256 + tid]) + float4(pos_emb[pos * 256 + tid]);
    float sum = v.x + v.y + v.z + v.w;
    float sum_sq = dot(v, v);

    sum = simd_sum(sum);
    sum_sq = simd_sum(sum_sq);

    threadgroup float sg_sum[8];
    threadgroup float sg_sq[8];
    if (lane == 0) {
        sg_sum[sg] = sum;
        sg_sq[sg] = sum_sq;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float total_sum = 0.0f;
    float total_sq = 0.0f;
    if (sg == 0 && lane < 8) {
        total_sum = sg_sum[lane];
        total_sq = sg_sq[lane];
    }
    total_sum = simd_sum(total_sum);
    total_sq = simd_sum(total_sq);

    threadgroup float shared_mean;
    threadgroup float shared_inv_std;
    if (tid == 0) {
        float mean = total_sum * (1.0f / 1024.0f);
        float var = max(total_sq * (1.0f / 1024.0f) - mean * mean, 0.0f);
        shared_mean = mean;
        shared_inv_std = rsqrt(var + LN_EPS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float4 w = float4(ln_w[tid]);
    float4 b = float4(ln_b[tid]);
    float4 y = (v - shared_mean) * shared_inv_std * w + b;
    out_x[tid] = half4(y);
}

// ============================================================================
// 2. LayerNorm (D = 1024, 256 threads = 8 SG)
// ============================================================================
kernel void layernorm_1024(
    device const half4 *in_x  [[buffer(0)]],
    device const half4 *ln_w  [[buffer(1)]],
    device const half4 *ln_b  [[buffer(2)]],
    device half4       *out_y [[buffer(3)]],
    device const DecState *state [[buffer(4)]],
    constant int &check_done  [[buffer(5)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    float4 v = float4(in_x[tid]);
    float sum = v.x + v.y + v.z + v.w;
    float sum_sq = dot(v, v);

    sum = simd_sum(sum);
    sum_sq = simd_sum(sum_sq);

    threadgroup float sg_sum[8];
    threadgroup float sg_sq[8];
    if (lane == 0) {
        sg_sum[sg] = sum;
        sg_sq[sg] = sum_sq;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float total_sum = 0.0f;
    float total_sq = 0.0f;
    if (sg == 0 && lane < 8) {
        total_sum = sg_sum[lane];
        total_sq = sg_sq[lane];
    }
    total_sum = simd_sum(total_sum);
    total_sq = simd_sum(total_sq);

    threadgroup float shared_mean;
    threadgroup float shared_inv_std;
    if (tid == 0) {
        float mean = total_sum * (1.0f / 1024.0f);
        float var = max(total_sq * (1.0f / 1024.0f) - mean * mean, 0.0f);
        shared_mean = mean;
        shared_inv_std = rsqrt(var + LN_EPS);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float4 w = float4(ln_w[tid]);
    float4 b = float4(ln_b[tid]);
    float4 y = (v - shared_mean) * shared_inv_std * w + b;
    out_y[tid] = half4(y);
}

// ============================================================================
// 3. GEMV Affine Q8 (MLX group_size=64, uint8 packed in uint32)
//    4 SIMD groups per threadgroup (128 threads), 4 rows per SIMD group = 16 rows/TG.
//    N must be multiple of 16, K must be multiple of 128.
// ============================================================================
kernel void gemv_affine_q8(
    device const uchar4 *W      [[buffer(0)]], // [N, K/4] uchar4
    device const half   *scales [[buffer(1)]], // [N, K/64] half
    device const half   *biases [[buffer(2)]], // [N, K/64] half
    device const half   *bias   [[buffer(3)]], // [N] half
    device const half4  *X      [[buffer(4)]], // [K/4] half4
    device half         *Y      [[buffer(5)]], // [N] half
    device const DecState *state [[buffer(6)]],
    constant GemvParams &p      [[buffer(7)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r0 = int(tgid) * 16 + int(sg) * 4;
    const int k4 = p.K >> 2;
    const int ng = p.K >> 6;
    const int half_warp = int(lane >> 4); // 0 for lanes 0..15, 1 for lanes 16..31

    device const uchar4 *w0 = W + (r0 + 0) * k4;
    device const uchar4 *w1 = W + (r0 + 1) * k4;
    device const uchar4 *w2 = W + (r0 + 2) * k4;
    device const uchar4 *w3 = W + (r0 + 3) * k4;

    device const half *s0 = scales + (r0 + 0) * ng;
    device const half *s1 = scales + (r0 + 1) * ng;
    device const half *s2 = scales + (r0 + 2) * ng;
    device const half *s3 = scales + (r0 + 3) * ng;

    device const half *b0 = biases + (r0 + 0) * ng;
    device const half *b1 = biases + (r0 + 1) * ng;
    device const half *b2 = biases + (r0 + 2) * ng;
    device const half *b3 = biases + (r0 + 3) * ng;

    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (int col4 = int(lane), g = half_warp; col4 < k4; col4 += 32, g += 2) {
        float4 x4 = float4(X[col4]);
        float x_sum = x4.x + x4.y + x4.z + x4.w;

        acc0 += dot(float4(w0[col4]), x4) * float(s0[g]) + x_sum * float(b0[g]);
        acc1 += dot(float4(w1[col4]), x4) * float(s1[g]) + x_sum * float(b1[g]);
        acc2 += dot(float4(w2[col4]), x4) * float(s2[g]) + x_sum * float(b2[g]);
        acc3 += dot(float4(w3[col4]), x4) * float(s3[g]) + x_sum * float(b3[g]);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        float vals[4] = {
            acc0 + float(bias[r0 + 0]),
            acc1 + float(bias[r0 + 1]),
            acc2 + float(bias[r0 + 2]),
            acc3 + float(bias[r0 + 3])
        };
        if (p.epilogue == 1) {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(max(vals[i], 0.0f));
        } else if (p.epilogue == 2) {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(float(Y[r0 + i]) + vals[i]);
        } else {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(vals[i]);
        }
    }
}

// ============================================================================
// 4. GEMV FP16 (Bodhan Pro)
//    4 SIMD groups per threadgroup (128 threads), 4 rows per SIMD group = 16 rows/TG.
// ============================================================================
kernel void gemv_f16(
    device const half4 *W    [[buffer(0)]], // [N, K/4] half4
    device const half  *bias [[buffer(1)]], // [N] half
    device const half4 *X    [[buffer(2)]], // [K/4] half4
    device half        *Y    [[buffer(3)]], // [N] half
    device const DecState *state [[buffer(4)]],
    constant GemvParams &p   [[buffer(5)]],
    uint tgid [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (p.check_done != 0 && state->done != 0) return;

    const int r0 = int(tgid) * 16 + int(sg) * 4;
    const int k4 = p.K >> 2;

    device const half4 *w0 = W + (r0 + 0) * k4;
    device const half4 *w1 = W + (r0 + 1) * k4;
    device const half4 *w2 = W + (r0 + 2) * k4;
    device const half4 *w3 = W + (r0 + 3) * k4;

    float acc0 = 0.0f, acc1 = 0.0f, acc2 = 0.0f, acc3 = 0.0f;

    for (int col4 = int(lane); col4 < k4; col4 += 32) {
        float4 x4 = float4(X[col4]);
        acc0 += dot(float4(w0[col4]), x4);
        acc1 += dot(float4(w1[col4]), x4);
        acc2 += dot(float4(w2[col4]), x4);
        acc3 += dot(float4(w3[col4]), x4);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        float vals[4] = {
            acc0 + float(bias[r0 + 0]),
            acc1 + float(bias[r0 + 1]),
            acc2 + float(bias[r0 + 2]),
            acc3 + float(bias[r0 + 3])
        };
        if (p.epilogue == 1) {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(max(vals[i], 0.0f));
        } else if (p.epilogue == 2) {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(float(Y[r0 + i]) + vals[i]);
        } else {
            for (int i = 0; i < 4; ++i) Y[r0 + i] = half(vals[i]);
        }
    }
}

// ============================================================================
// 5. Cross-Attention K/V Precomputation (Affine Q8 & FP16)
//    Computes Y[layer, head, t, d] = (encoded[t] @ W^T + bias) * (is_key ? INV_SCALE_Q_K : 1)
//    Grid: (64 threadgroups over N=1024, ceil(enc_len / 4)) — 16 output dims x 4 frames per TG.
//    Each SIMD group processes 4 rows x 4 frames, amortizing weight loads 4x.
// ============================================================================
kernel void cross_kv_proj_affine_q8(
    device const uchar4 *W      [[buffer(0)]], // [1024, 256] uchar4
    device const half   *scales [[buffer(1)]], // [1024, 16] half
    device const half   *biases [[buffer(2)]], // [1024, 16] half
    device const half   *bias   [[buffer(3)]], // [1024] half
    device const half4  *enc    [[buffer(4)]], // [enc_len, 256] half4
    device half         *out_kv [[buffer(5)]], // [8, max_enc, 128] half for this layer
    constant CrossProjParams &p [[buffer(6)]],
    constant int &max_enc       [[buffer(7)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int r0 = int(tgid.x) * 16 + int(sg) * 4;
    const int t0 = int(tgid.y) * 4;
    if (t0 >= p.enc_len) return;
    const int frames = min(4, p.enc_len - t0);

    const int half_warp = int(lane >> 4);
    device const half4 *X0 = enc + (t0 + 0) * 256;
    device const half4 *X1 = enc + (t0 + (frames > 1 ? 1 : 0)) * 256;
    device const half4 *X2 = enc + (t0 + (frames > 2 ? 2 : 0)) * 256;
    device const half4 *X3 = enc + (t0 + (frames > 3 ? 3 : 0)) * 256;

    device const uchar4 *w0 = W + (r0 + 0) * 256;
    device const uchar4 *w1 = W + (r0 + 1) * 256;
    device const uchar4 *w2 = W + (r0 + 2) * 256;
    device const uchar4 *w3 = W + (r0 + 3) * 256;

    device const half *s0 = scales + (r0 + 0) * 16;
    device const half *s1 = scales + (r0 + 1) * 16;
    device const half *s2 = scales + (r0 + 2) * 16;
    device const half *s3 = scales + (r0 + 3) * 16;

    device const half *b0 = biases + (r0 + 0) * 16;
    device const half *b1 = biases + (r0 + 1) * 16;
    device const half *b2 = biases + (r0 + 2) * 16;
    device const half *b3 = biases + (r0 + 3) * 16;

    float4 acc0 = float4(0.0f), acc1 = float4(0.0f), acc2 = float4(0.0f), acc3 = float4(0.0f);

    for (int col4 = int(lane), g = half_warp; col4 < 256; col4 += 32, g += 2) {
        float4 x0 = float4(X0[col4]);
        float4 x1 = float4(X1[col4]);
        float4 x2 = float4(X2[col4]);
        float4 x3 = float4(X3[col4]);
        float4 xsum = float4(
            x0.x + x0.y + x0.z + x0.w,
            x1.x + x1.y + x1.z + x1.w,
            x2.x + x2.y + x2.z + x2.w,
            x3.x + x3.y + x3.z + x3.w
        );

        float4 q0 = float4(w0[col4]);
        acc0 += float4(dot(q0, x0), dot(q0, x1), dot(q0, x2), dot(q0, x3)) * float(s0[g]) + xsum * float(b0[g]);

        float4 q1 = float4(w1[col4]);
        acc1 += float4(dot(q1, x0), dot(q1, x1), dot(q1, x2), dot(q1, x3)) * float(s1[g]) + xsum * float(b1[g]);

        float4 q2 = float4(w2[col4]);
        acc2 += float4(dot(q2, x0), dot(q2, x1), dot(q2, x2), dot(q2, x3)) * float(s2[g]) + xsum * float(b2[g]);

        float4 q3 = float4(w3[col4]);
        acc3 += float4(dot(q3, x0), dot(q3, x1), dot(q3, x2), dot(q3, x3)) * float(s3[g]) + xsum * float(b3[g]);
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        float scale = p.is_key != 0 ? INV_SCALE_Q_K : 1.0f;
        int head = r0 >> 7;
        int d0 = r0 & 127;
        float bb0 = float(bias[r0 + 0]);
        float bb1 = float(bias[r0 + 1]);
        float bb2 = float(bias[r0 + 2]);
        float bb3 = float(bias[r0 + 3]);
        for (int f = 0; f < frames; ++f) {
            device half *dst = out_kv + (head * max_enc + (t0 + f)) * 128 + d0;
            dst[0] = half((acc0[f] + bb0) * scale);
            dst[1] = half((acc1[f] + bb1) * scale);
            dst[2] = half((acc2[f] + bb2) * scale);
            dst[3] = half((acc3[f] + bb3) * scale);
        }
    }
}

kernel void cross_kv_proj_f16(
    device const half4 *W       [[buffer(0)]], // [1024, 256] half4
    device const half  *bias    [[buffer(1)]], // [1024] half
    device const half4 *enc     [[buffer(2)]], // [enc_len, 256] half4
    device half        *out_kv  [[buffer(3)]], // [8, max_enc, 128] half for this layer
    constant CrossProjParams &p [[buffer(4)]],
    constant int &max_enc       [[buffer(5)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint sg    [[simdgroup_index_in_threadgroup]],
    uint lane  [[thread_index_in_simdgroup]]
) {
    const int r0 = int(tgid.x) * 16 + int(sg) * 4;
    const int t0 = int(tgid.y) * 4;
    if (t0 >= p.enc_len) return;
    const int frames = min(4, p.enc_len - t0);

    device const half4 *X0 = enc + (t0 + 0) * 256;
    device const half4 *X1 = enc + (t0 + (frames > 1 ? 1 : 0)) * 256;
    device const half4 *X2 = enc + (t0 + (frames > 2 ? 2 : 0)) * 256;
    device const half4 *X3 = enc + (t0 + (frames > 3 ? 3 : 0)) * 256;

    device const half4 *w0 = W + (r0 + 0) * 256;
    device const half4 *w1 = W + (r0 + 1) * 256;
    device const half4 *w2 = W + (r0 + 2) * 256;
    device const half4 *w3 = W + (r0 + 3) * 256;

    float4 acc0 = float4(0.0f), acc1 = float4(0.0f), acc2 = float4(0.0f), acc3 = float4(0.0f);

    for (int col4 = int(lane); col4 < 256; col4 += 32) {
        float4 x0 = float4(X0[col4]);
        float4 x1 = float4(X1[col4]);
        float4 x2 = float4(X2[col4]);
        float4 x3 = float4(X3[col4]);

        float4 q0 = float4(w0[col4]);
        acc0 += float4(dot(q0, x0), dot(q0, x1), dot(q0, x2), dot(q0, x3));

        float4 q1 = float4(w1[col4]);
        acc1 += float4(dot(q1, x0), dot(q1, x1), dot(q1, x2), dot(q1, x3));

        float4 q2 = float4(w2[col4]);
        acc2 += float4(dot(q2, x0), dot(q2, x1), dot(q2, x2), dot(q2, x3));

        float4 q3 = float4(w3[col4]);
        acc3 += float4(dot(q3, x0), dot(q3, x1), dot(q3, x2), dot(q3, x3));
    }

    acc0 = simd_sum(acc0);
    acc1 = simd_sum(acc1);
    acc2 = simd_sum(acc2);
    acc3 = simd_sum(acc3);

    if (lane == 0) {
        float scale = p.is_key != 0 ? INV_SCALE_Q_K : 1.0f;
        int head = r0 >> 7;
        int d0 = r0 & 127;
        float bb0 = float(bias[r0 + 0]);
        float bb1 = float(bias[r0 + 1]);
        float bb2 = float(bias[r0 + 2]);
        float bb3 = float(bias[r0 + 3]);
        for (int f = 0; f < frames; ++f) {
            device half *dst = out_kv + (head * max_enc + (t0 + f)) * 128 + d0;
            dst[0] = half((acc0[f] + bb0) * scale);
            dst[1] = half((acc1[f] + bb1) * scale);
            dst[2] = half((acc2[f] + bb2) * scale);
            dst[3] = half((acc3[f] + bb3) * scale);
        }
    }
}

// ============================================================================
// 6. Causal Self-Attention Step (8 heads x 128 dim, 8 TGs x 128 threads = 4 SG/head)
//    Reads fused QKV[3072], updates selfK/selfV at pos, writes attn_out[1024].
// ============================================================================
kernel void self_attn_step(
    device const half4 *qkv      [[buffer(0)]], // [768] half4 (Q: 0..255, K: 256..511, V: 512..767)
    device half4       *self_k   [[buffer(1)]], // [8, max_pos, 32] half4 for this layer
    device half4       *self_v   [[buffer(2)]], // [8, max_pos, 32] half4 for this layer
    device half4       *attn_out [[buffer(3)]], // [256] half4
    device const DecState *state [[buffer(4)]],
    constant int &max_pos        [[buffer(5)]],
    constant int &override_pos   [[buffer(6)]], // >= 0 during prompt prefill
    uint head [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (override_pos < 0 && state->done != 0) return;

    const int pos = override_pos >= 0 ? override_pos : state->pos;
    const int seq_len = pos + 1;

    device half4 *K_head = self_k + int(head) * max_pos * 32;
    device half4 *V_head = self_v + int(head) * max_pos * 32;

    float4 q4 = float4(qkv[int(head) * 32 + int(lane)]) * INV_SCALE_Q_K;

    if (sg == 0) {
        float4 k_new = float4(qkv[256 + int(head) * 32 + int(lane)]) * INV_SCALE_Q_K;
        K_head[pos * 32 + int(lane)] = half4(k_new);
        V_head[pos * 32 + int(lane)] = qkv[512 + int(head) * 32 + int(lane)];
    }
    threadgroup_barrier(mem_flags::mem_device);

    float m = -INFINITY;
    float l = 0.0f;
    float4 acc = float4(0.0f);

    for (int t = int(sg); t < seq_len; t += 4) {
        float4 k4 = float4(K_head[t * 32 + int(lane)]);
        float score = simd_sum(dot(q4, k4));
        float m_new = max(m, score);
        float alpha = (m == -INFINITY) ? 0.0f : exp(m - m_new);
        float beta = exp(score - m_new);
        float4 v4 = float4(V_head[t * 32 + int(lane)]);
        acc = acc * alpha + v4 * beta;
        l = l * alpha + beta;
        m = m_new;
    }

    threadgroup float sg_m[4];
    threadgroup float sg_l[4];
    threadgroup float4 sg_acc[4][32];

    if (lane == 0) {
        sg_m[sg] = m;
        sg_l[sg] = l;
    }
    sg_acc[sg][lane] = acc;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0) {
        float m_all = max(max(sg_m[0], sg_m[1]), max(sg_m[2], sg_m[3]));
        float l_all = 0.0f;
        float4 out = float4(0.0f);
        for (int i = 0; i < 4; ++i) {
            if (sg_l[i] > 0.0f) {
                float scale = exp(sg_m[i] - m_all);
                l_all += sg_l[i] * scale;
                out += sg_acc[i][lane] * scale;
            }
        }
        attn_out[int(head) * 32 + int(lane)] = half4(out / l_all);
    }
}

// ============================================================================
// 7. Cross-Attention Step (8 heads x 128 dim, 8 TGs x 128 threads = 4 SG/head)
//    Reads Q[1024], attends over precomputed crossK/crossV[8, max_enc, 32], writes attn_out[1024].
// ============================================================================
kernel void cross_attn_step(
    device const half4 *q_in     [[buffer(0)]], // [256] half4
    device const half4 *cross_k  [[buffer(1)]], // [8, max_enc, 32] half4 for this layer
    device const half4 *cross_v  [[buffer(2)]], // [8, max_enc, 32] half4 for this layer
    device half4       *attn_out [[buffer(3)]], // [256] half4
    device const DecState *state [[buffer(4)]],
    constant int &max_enc        [[buffer(5)]],
    constant int &enc_len        [[buffer(6)]],
    constant int &check_done     [[buffer(7)]],
    uint head [[threadgroup_position_in_grid]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    device const half4 *K_head = cross_k + int(head) * max_enc * 32;
    device const half4 *V_head = cross_v + int(head) * max_enc * 32;

    float4 q4 = float4(q_in[int(head) * 32 + int(lane)]) * INV_SCALE_Q_K;

    float m = -INFINITY;
    float l = 0.0f;
    float4 acc = float4(0.0f);

    for (int t = int(sg); t < enc_len; t += 4) {
        float4 k4 = float4(K_head[t * 32 + int(lane)]);
        float score = simd_sum(dot(q4, k4));
        float m_new = max(m, score);
        float alpha = (m == -INFINITY) ? 0.0f : exp(m - m_new);
        float beta = exp(score - m_new);
        float4 v4 = float4(V_head[t * 32 + int(lane)]);
        acc = acc * alpha + v4 * beta;
        l = l * alpha + beta;
        m = m_new;
    }

    threadgroup float sg_m[4];
    threadgroup float sg_l[4];
    threadgroup float4 sg_acc[4][32];

    if (lane == 0) {
        sg_m[sg] = m;
        sg_l[sg] = l;
    }
    sg_acc[sg][lane] = acc;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (sg == 0) {
        float m_all = max(max(sg_m[0], sg_m[1]), max(sg_m[2], sg_m[3]));
        float l_all = 0.0f;
        float4 out = float4(0.0f);
        for (int i = 0; i < 4; ++i) {
            if (sg_l[i] > 0.0f) {
                float scale = exp(sg_m[i] - m_all);
                l_all += sg_l[i] * scale;
                out += sg_acc[i][lane] * scale;
            }
        }
        attn_out[int(head) * 32 + int(lane)] = half4(out / l_all);
    }
}

// ============================================================================
// 8. Argmax + DecState update (single threadgroup of 256 threads = 8 SG)
// ============================================================================
kernel void argmax_step(
    device const half *logits [[buffer(0)]], // [7152] half
    device DecState   *state  [[buffer(1)]],
    device int        *out_tokens [[buffer(2)]],
    constant int &vocab_size  [[buffer(3)]],
    constant int &check_done  [[buffer(4)]],
    uint tid  [[thread_index_in_threadgroup]],
    uint sg   [[simdgroup_index_in_threadgroup]],
    uint lane [[thread_index_in_simdgroup]]
) {
    if (check_done != 0 && state->done != 0) return;

    float best_val = -INFINITY;
    int best_idx = 0;
    for (int i = int(tid); i < vocab_size; i += 256) {
        float v = float(logits[i]);
        if (v > best_val) {
            best_val = v;
            best_idx = i;
        }
    }

    // Reduce within each SIMD group
    for (ushort offset = 16; offset > 0; offset >>= 1) {
        float other_val = simd_shuffle_down(best_val, offset);
        int other_idx = simd_shuffle_down(best_idx, offset);
        if (other_val > best_val || (other_val == best_val && other_idx < best_idx)) {
            best_val = other_val;
            best_idx = other_idx;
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
        float final_val = sg_val[0];
        int final_idx = sg_idx[0];
        for (int i = 1; i < 8; ++i) {
            if (sg_val[i] > final_val || (sg_val[i] == final_val && sg_idx[i] < final_idx)) {
                final_val = sg_val[i];
                final_idx = sg_idx[i];
            }
        }
        state->token_id = final_idx;
        state->pos += 1;
        if (final_idx == state->eos_id) {
            state->done = 1;
        } else if (state->out_count < state->max_tokens) {
            out_tokens[state->out_count] = final_idx;
            state->out_count += 1;
            if (state->out_count >= state->max_tokens) {
                state->done = 1;
            }
        } else {
            state->done = 1;
        }
    }
}
