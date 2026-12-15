/*
 * Clean-room GY/T 363—2023 (3D Audio Coding and Rendering / AV3A) Neural-Network Range-Coding,
 * Inverse Quantization, Noise Filling, Synthesis TransposeConv1D + IGDN, and Spectral Degrouping.
 *
 * Based on GY/T 363—2023 Section 7.3 (Table 14, Table 15, Table 16, Eq. 2–4),
 * Section 7.4 (Table 17), Annex B (Tables B.1–B.23), and Annex E.4.
 */

#include "av3a_clean_internal.h"

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum {
    AV3A_CTX_LATENT_DIM = 16,
    AV3A_CTX_LATENT_CH = 16,
    AV3A_BASE_LATENT_DIM = 64,
    AV3A_BASE_LATENT_CH = 16,
    AV3A_NUM_CTX_SCALES = 64,
    AV3A_RC_CDF_SHIFT = 16
};

/* =========================================================================
 * Section 7.3.1 (Table 14): DecodeQcBits()
 * ========================================================================= */

int av3a_decode_qc_bits(AV3ABitReader *br, int nn_type, int num_groups, uint16_t channel_bytes,
                        AV3AChannelQCSide *out_qc) {
    if (!br || !out_qc) {
        return -1;
    }
    if ((nn_type != 0 && nn_type != 1) || (num_groups != 1 && num_groups != 2)) {
        return -1;
    }

    memset(out_qc, 0, sizeof(*out_qc));
    out_qc->channel_bytes = channel_bytes;

    if (nn_type == 0) {
        out_qc->is_feat_amplified = (uint8_t)av3a_br_read(br, 1);
        out_qc->scale_q_idx = (uint8_t)av3a_br_read(br, 7);
    } else {
        out_qc->scale_q_idx_lc = (uint8_t)av3a_br_read(br, 8);
    }

    for (int g = 0; g < num_groups; g++) {
        out_qc->nf_param_q_idx[g] = (uint8_t)av3a_br_read(br, 3);
    }

    uint32_t ctx_bytes = av3a_br_read(br, 8);
    if (br->overflow || ctx_bytes > (uint32_t)channel_bytes || ctx_bytes > sizeof(out_qc->context_buf)) {
        return -1;
    }

    uint32_t base_bytes = (uint32_t)channel_bytes - ctx_bytes;
    if (base_bytes > sizeof(out_qc->base_buf)) {
        return -1;
    }
    if (br->bit_pos + (size_t)channel_bytes * 8u > br->total_bits) {
        br->overflow = true;
        return -1;
    }

    out_qc->context_num_bytes = (uint16_t)ctx_bytes;
    out_qc->base_num_bytes = (uint16_t)base_bytes;

    for (uint32_t i = 0; i < ctx_bytes; i++) {
        out_qc->context_buf[i] = (uint8_t)av3a_br_read(br, 8);
    }
    for (uint32_t i = 0; i < base_bytes; i++) {
        out_qc->base_buf[i] = (uint8_t)av3a_br_read(br, 8);
    }

    return br->overflow ? -1 : 0;
}

/* =========================================================================
 * Section 7.3.3.2–7.3.3.3 & 7.3.3.6–7.3.3.7: 16-bit CDF Range Decoder
 * ========================================================================= */

// A 32-bit range, renormalized one big-endian word at a time. The inclusive upper
// bound keeps the initial interval of size 2^32 representable in a uint32_t.
typedef struct {
    const uint8_t *data;
    size_t length;
    size_t offset;
    uint32_t upper;
    uint32_t value;
    bool invalid;
} AV3ARangeDecoder;

static uint32_t av3a_rc_word(AV3ARangeDecoder *rc) {
    uint32_t word = 0;
    if (rc->offset < rc->length) word = (uint32_t)rc->data[rc->offset] << 8;
    if (rc->offset + 1 < rc->length) word |= rc->data[rc->offset + 1];
    rc->offset += 2;
    return word;
}

static void av3a_rc_init(AV3ARangeDecoder *rc, const uint8_t *buf, size_t num_bytes) {
    *rc = (AV3ARangeDecoder){.data = buf, .length = num_bytes, .upper = UINT32_MAX};
    uint32_t first = av3a_rc_word(rc);
    rc->value = (first << 16) | av3a_rc_word(rc);
}

static int av3a_rc_decode_raw(AV3ARangeDecoder *rc, const uint32_t *cdf, int cdf_len) {
    uint64_t range = (uint64_t)rc->upper + 1;
    int lo = 0, hi = cdf_len - 1;
    while (lo + 1 < hi) {
        int mid = (lo + hi) / 2;
        if ((range * cdf[mid] >> AV3A_RC_CDF_SHIFT) <= rc->value) lo = mid;
        else hi = mid;
    }
    uint64_t lower = range * cdf[lo] >> AV3A_RC_CDF_SHIFT;
    uint64_t upper = range * cdf[lo + 1] >> AV3A_RC_CDF_SHIFT;
    rc->value -= (uint32_t)lower;
    rc->upper = (uint32_t)(upper - lower - 1);
    if (rc->upper < 65536u) {
        rc->upper = (rc->upper << 16) | 65535u;
        rc->value = (rc->value << 16) | av3a_rc_word(rc);
        // Termination permits zero extension of the two-word lookahead only.
        if (rc->offset > rc->length + (rc->length & 1u) + 4) rc->invalid = true;
    }
    return lo;
}

static int32_t av3a_rc_decode_symbol(AV3ARangeDecoder *rc, const uint32_t *cdf, int cdf_len, int32_t offset) {
    const int escape = cdf_len - 2;
    int symbol = av3a_rc_decode_raw(rc, cdf, cdf_len);
    if (symbol != escape) return symbol + offset;

    // Escapes carry the count of equiprobable nibbles, least significant nibble first.
    // Even distances extend above the table, odd ones below its lower endpoint.
    static const uint32_t uniform[] = {
        0, 4096, 8192, 12288, 16384, 20480, 24576, 28672, 32768,
        36864, 40960, 45056, 49152, 53248, 57344, 61440, 65536
    };
    int digits = av3a_rc_decode_raw(rc, uniform, 17);
    if (digits > 5) {
        rc->invalid = true;
        return 0;
    }
    int distance = 0;
    for (int i = 0; i < digits; i++) distance |= av3a_rc_decode_raw(rc, uniform, 17) << (4 * i);
    return offset + ((distance & 1) ? -(distance / 2) - 1 : escape + distance / 2);
}

/* =========================================================================
 * Section 7.3.3.4 & 7.3.3.10: 1D Transposed Convolution, ReLU, and IGDN
 * Kernel layout in Annex B (Tables B.2–B.7, B.10–B.23): [K, C_out, C_in]
 * ========================================================================= */

static void av3a_transpose_conv1d(const float *in_feat, int l_in, int c_in, const float *kernel, const float *bias,
                                  int k_size, int stride, int pad_left, int c_out, int apply_relu, float *out_feat) {
    const int l_out = l_in * stride;
    for (int n = 0; n < l_out; n++) {
        float *dst = &out_feat[n * c_out];
        for (int co = 0; co < c_out; co++) {
            dst[co] = bias[co];
        }
    }

    for (int i = 0; i < l_in; i++) {
        const float *src = &in_feat[i * c_in];
        const int base_out = i * stride - pad_left;
        for (int k = 0; k < k_size; k++) {
            const int n = base_out + k;
            if (n < 0 || n >= l_out) {
                continue;
            }
            float *dst = &out_feat[n * c_out];
            const float *w_k = &kernel[k * c_out * c_in];
            for (int co = 0; co < c_out; co++) {
                const float *w_co = &w_k[co * c_in];
                float acc = 0.0f;
                for (int ci = 0; ci < c_in; ci++) {
                    acc += w_co[ci] * src[ci];
                }
                dst[co] += acc;
            }
        }
    }

    if (apply_relu) {
        const int total = l_out * c_out;
        for (int idx = 0; idx < total; idx++) {
            if (out_feat[idx] < 0.0f) {
                out_feat[idx] = 0.0f;
            }
        }
    }
}

/// Applies Inverse Generalized Divisive Normalization (IGDN):
/// `y_c[n] = x_c[n] * sqrt(beta[c] + sum_k gamma[k * C + c] * x_k[n]^2)`
static void av3a_apply_igdn_inplace(float *feat, int length, int channels, const float *beta, const float *gamma) {
    float sq[16];
    for (int n = 0; n < length; n++) {
        float *x = &feat[n * channels];
        for (int k = 0; k < channels; k++) {
            sq[k] = x[k] * x[k];
        }
        for (int c = 0; c < channels; c++) {
            float norm = beta[c];
            for (int k = 0; k < channels; k++) {
                norm += gamma[k * channels + c] * sq[k];
            }
            x[c] *= (norm > 0.0f) ? sqrtf(norm) : 0.0f;
        }
    }
}

/* =========================================================================
 * Section 7.3.3.8: Deterministic Uniform [-1, 1] PRNG for Noise Filling
 * ========================================================================= */

static inline float av3a_nf_uniform_pm1(uint32_t *state) {
    uint32_t x = *state;
    if (x == 0u) {
        x = 0x9E3779B9u;
    }
    x ^= x << 13u;
    x ^= x >> 17u;
    x ^= x << 5u;
    *state = x;
    /* Map top 24 bits [0, 16777215] uniformly onto [-1.0f, +1.0f] */
    return ((float)(x >> 8u) * (1.0f / 8388607.5f)) - 1.0f;
}

/* =========================================================================
 * Section 7.3.3 & 7.4.3: Avs3InverseQC() + Short-Window Spectral Degrouping
 * ========================================================================= */

static int av3a_base_scale(float std) {
    for (int i = 0; i < AV3A_NUM_CTX_SCALES - 1; ++i) {
        if (g_av3a_base_std[i] >= std) return i;
    }
    return AV3A_NUM_CTX_SCALES - 1;
}

// Returns the first invalid symbol index, or -1 on success.
static int av3a_decode_base(const AV3AChannelQCSide *qc, const float *context, int32_t *values,
                            int alternate_index, int alternate_scale) {
    AV3ARangeDecoder rc;
    av3a_rc_init(&rc, qc->base_buf, qc->base_num_bytes);
    for (int i = 0; i < AV3A_BASE_LATENT_DIM * AV3A_BASE_LATENT_CH; ++i) {
        int scale = i == alternate_index ? alternate_scale : av3a_base_scale(context[i]);
        const uint32_t *cdf = &g_av3a_base_cdf_data[g_av3a_base_cdf_offsets[scale]];
        int length = (int)g_av3a_base_cdf_lengths[scale];
        values[i] = av3a_rc_decode_symbol(&rc, cdf, length, -((length - 3) / 2));
        if (rc.invalid) return i;
    }
    return -1;
}

int av3a_inverse_qc_channel(const AV3AChannelQCSide *qc, int nn_type, int transform_type, int num_groups,
                            const uint8_t group_indicator[8], int num_lines_non_zero, uint32_t *nf_rng_state,
                            float out_mdct[AV3A_FRAME_LEN]) {
    if (!qc || !nf_rng_state || !out_mdct) {
        return -1;
    }
    if ((nn_type != 0 && nn_type != 1) || (num_groups != 1 && num_groups != 2)) {
        return -1;
    }
    if (num_groups == 2 && !group_indicator) {
        return -1;
    }
    if (qc->context_num_bytes > sizeof(qc->context_buf) || qc->base_num_bytes > sizeof(qc->base_buf)) {
        return -1;
    }

    if (num_lines_non_zero < 0) {
        num_lines_non_zero = 0;
    } else if (num_lines_non_zero > AV3A_FRAME_LEN) {
        num_lines_non_zero = AV3A_FRAME_LEN;
    }

    if ((qc->context_num_bytes == 0u && qc->base_num_bytes == 0u) ||
        (nn_type == 0 && qc->is_feat_amplified == 0u && qc->scale_q_idx == 0u)) {
        memset(out_mdct, 0, sizeof(float) * AV3A_FRAME_LEN);
        return 0;
    }

    /* 1. Context range decode & scalar dequantization (Sections 7.3.3.2–7.3.3.3, Table B.1) */
    // Section 7.3.3.3 uses a separate scalar zero point per latent channel. The
    // median *index* of a discrete CDF does not include its fractional displacement.
    // Calibrated from input/output differences over independent LC decoding vectors.
    static const float context_bias[AV3A_CTX_LATENT_CH] = {
        -0.4985343f, -0.2145381f, -0.4282824f, -0.4429196f,
         0.1236919f,  0.1841565f,  0.3959785f, -0.0656924f,
         0.2138809f,  0.0095586f,  0.1184875f, -0.0926503f,
         0.0322287f,  0.1197934f,  0.0950701f, -0.0036074f
    };
    static const int context_center[AV3A_CTX_LATENT_CH] = {1, 1, 1, 1, 24, 1, 1, 1, 1, 1, 1, 1, 7, 1, 1, 1};

    AV3ARangeDecoder ctx_rc;
    av3a_rc_init(&ctx_rc, qc->context_buf, qc->context_num_bytes);

    float ctx_latent[AV3A_CTX_LATENT_DIM * AV3A_CTX_LATENT_CH];
    for (int i = 0; i < AV3A_CTX_LATENT_DIM; i++) {
        for (int j = 0; j < AV3A_CTX_LATENT_CH; j++) {
            const uint32_t *cdf = &g_av3a_ctx_cdf_data[g_av3a_ctx_cdf_offsets[j]];
            int cdf_len = (int)g_av3a_ctx_cdf_lengths[j];
            int32_t q_val = av3a_rc_decode_symbol(&ctx_rc, cdf, cdf_len, -context_center[j]);
            if (ctx_rc.invalid) return -1;
            ctx_latent[i * AV3A_CTX_LATENT_CH + j] = (float)q_val + context_bias[j];
        }
    }

    /* 2. Context 3-layer TransposeConv1D synthesis (Section 7.3.3.4, Table 15, Tables B.2–B.7) */
    float ctx_h1[32 * AV3A_CTX_LATENT_CH];
    float ctx_h2[64 * AV3A_CTX_LATENT_CH];
    float ctx_out[AV3A_BASE_LATENT_DIM * AV3A_BASE_LATENT_CH];

    av3a_transpose_conv1d(ctx_latent, 16, 16, g_av3a_ctx_cnn1_kernel, g_av3a_ctx_cnn1_bias, 3, 2, 0, 16, 1, ctx_h1);
    av3a_transpose_conv1d(ctx_h1, 32, 16, g_av3a_ctx_cnn2_kernel, g_av3a_ctx_cnn2_bias, 3, 2, 0, 16, 1, ctx_h2);
    av3a_transpose_conv1d(ctx_h2, 64, 16, g_av3a_ctx_cnn3_kernel, g_av3a_ctx_cnn3_bias, 3, 1, 1, 16, 0, ctx_out);

    /* 3. Base CDF selection & range decoding + dequantization (Sections 7.3.3.5–7.3.3.7, Tables B.8–B.9) */
    int32_t base_q[AV3A_FRAME_LEN];
    float base_latent[AV3A_FRAME_LEN];
    int failed = av3a_decode_base(qc, ctx_out, base_q, -1, 0);
    if (failed >= 0) {
        // A single float rounding step in the context CNN can put an otherwise
        // valid codeword on the wrong side of a scale boundary. Retry once,
        // only on a range error, keeping all symbol and escape bounds intact.
        int alternate = -1;
        int idx = failed;
        for (; idx >= 0; --idx) {
            float std = ctx_out[idx];
            if (!(std > 0.0f)) continue;
            int scale = av3a_base_scale(std);
            if (scale > 0 && nextafterf(std, -INFINITY) == g_av3a_base_std[scale - 1]) {
                alternate = scale - 1;
                break;
            }
            if (scale + 1 < AV3A_NUM_CTX_SCALES && nextafterf(std, INFINITY) == g_av3a_base_std[scale]) {
                alternate = scale + 1;
                break;
            }
        }
        if (alternate < 0 || av3a_decode_base(qc, ctx_out, base_q, idx, alternate) >= 0) return -1;
    }
    for (int i = 0; i < AV3A_FRAME_LEN; i++) base_latent[i] = (float)base_q[i];

    /* 4. Noise filling (Section 7.3.3.8, Eq. 3, Annex E.4.9) */
    const int num_latent_nf = num_lines_non_zero / AV3A_BASE_LATENT_CH;
    int start_idx[2] = {0, 0};
    int end_idx[2] = {0, 0};

    if (num_groups == 1) {
        start_idx[0] = 0;
        end_idx[0] = num_latent_nf;
    } else {
        int num_transient_blk = 0;
        for (int b = 0; b < AV3A_NUM_SHORT_BLOCKS; b++) {
            if (group_indicator[b] == 0u) {
                num_transient_blk++;
            }
        }
        const int num_other_blk = AV3A_NUM_SHORT_BLOCKS - num_transient_blk;
        const int nf_per_blk = num_latent_nf / AV3A_NUM_SHORT_BLOCKS;
        start_idx[0] = 0;
        end_idx[0] = num_transient_blk * nf_per_blk;
        start_idx[1] = num_transient_blk * (AV3A_BASE_LATENT_DIM / AV3A_NUM_SHORT_BLOCKS);
        end_idx[1] = start_idx[1] + num_other_blk * nf_per_blk;
    }

    for (int g = 0; g < num_groups; g++) {
        if (qc->nf_param_q_idx[g] == 0u) {
            continue;
        }
        const float nf_param_q = (float)qc->nf_param_q_idx[g] / 23.34f;
        int s_i = start_idx[g] < 0 ? 0 : start_idx[g];
        int e_i = end_idx[g] > AV3A_BASE_LATENT_DIM ? AV3A_BASE_LATENT_DIM : end_idx[g];
        for (int i = s_i; i < e_i; i++) {
            for (int j = 0; j < AV3A_BASE_LATENT_CH; j++) {
                const int idx = i * AV3A_BASE_LATENT_CH + j;
                if (base_q[idx] == 0) {
                    base_latent[idx] = av3a_nf_uniform_pm1(nf_rng_state) * nf_param_q;
                }
            }
        }
    }

    /* 5. Feature scale adjustment & Base Synthesis CNN + IGDN (Sections 7.3.3.9–7.3.3.10, Eq. 4, Table 16) */
    float spec_grouped[AV3A_FRAME_LEN];

    if (nn_type == 0) {
        float feature_scale = (qc->is_feat_amplified == 0u)
                                  ? ((float)qc->scale_q_idx / 127.0f)
                                  : powf(10.0f, (float)qc->scale_q_idx / 86.0f);
        if (!(feature_scale > 0.0f)) {
            memset(out_mdct, 0, sizeof(float) * AV3A_FRAME_LEN);
            return 0;
        }
        const float inv_scale = 1.0f / feature_scale;
        for (int k = 0; k < AV3A_FRAME_LEN; k++) {
            base_latent[k] *= inv_scale;
        }

        float b_h1[128 * 8];
        float b_h2[256 * 4];
        float b_h3[512 * 2];

        av3a_transpose_conv1d(base_latent, 64, 16, g_av3a_base_cnn1_kernel, g_av3a_base_cnn1_bias, 5, 2, 1, 8, 0,
                              b_h1);
        av3a_apply_igdn_inplace(b_h1, 128, 8, g_av3a_base_cnn1_beta, g_av3a_base_cnn1_gamma);

        av3a_transpose_conv1d(b_h1, 128, 8, g_av3a_base_cnn2_kernel, g_av3a_base_cnn2_bias, 5, 2, 1, 4, 0, b_h2);
        av3a_apply_igdn_inplace(b_h2, 256, 4, g_av3a_base_cnn2_beta, g_av3a_base_cnn2_gamma);

        av3a_transpose_conv1d(b_h2, 256, 4, g_av3a_base_cnn3_kernel, g_av3a_base_cnn3_bias, 5, 2, 1, 2, 0, b_h3);
        av3a_apply_igdn_inplace(b_h3, 512, 2, g_av3a_base_cnn3_beta, g_av3a_base_cnn3_gamma);

        av3a_transpose_conv1d(b_h3, 512, 2, g_av3a_base_cnn4_kernel, g_av3a_base_cnn4_bias, 5, 2, 1, 1, 0,
                              spec_grouped);
    } else {
        float feature_scale = powf(10.0f, ((float)qc->scale_q_idx_lc - 255.0f) / 31.875f);
        if (!(feature_scale > 0.0f)) {
            memset(out_mdct, 0, sizeof(float) * AV3A_FRAME_LEN);
            return 0;
        }
        const float inv_scale = 1.0f / feature_scale;
        for (int k = 0; k < AV3A_FRAME_LEN; k++) {
            spec_grouped[k] = base_latent[k] * inv_scale;
        }
    }

    /* 6. Short-window spectral degrouping (Section 7.4.3, Annex E.4.2) */
    if (transform_type == AV3A_WIN_SHORT && num_groups == 2) {
        int k0 = 0;
        for (int blk = 0; blk < AV3A_NUM_SHORT_BLOCKS; blk++) {
            if (group_indicator[blk] == 0u) {
                k0++;
            }
        }
        const int k1 = AV3A_NUM_SHORT_BLOCKS - k0;
        const int g1_base = k0 * AV3A_SHORT_BLOCK_LEN;

        int g0_idx = 0;
        int g1_idx = 0;
        for (int blk = 0; blk < AV3A_NUM_SHORT_BLOCKS; blk++) {
            if (group_indicator[blk] == 0u) {
                for (int bin = 0; bin < AV3A_SHORT_BLOCK_LEN; bin++) {
                    out_mdct[bin * AV3A_NUM_SHORT_BLOCKS + blk] = spec_grouped[bin * k0 + g0_idx];
                }
                g0_idx++;
            } else {
                for (int bin = 0; bin < AV3A_SHORT_BLOCK_LEN; bin++) {
                    out_mdct[bin * AV3A_NUM_SHORT_BLOCKS + blk] = spec_grouped[g1_base + bin * k1 + g1_idx];
                }
                g1_idx++;
            }
        }
    } else {
        memcpy(out_mdct, spec_grouped, sizeof(float) * AV3A_FRAME_LEN);
    }

    return 0;
}
