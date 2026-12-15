/*
 * Clean-room GY/T 363—2023 (3D Audio Coding and Rendering / AV3A) post-synthesis DSP & HOA spatial decoder.
 * Implemented strictly from NRTA broadcast specification GY/T 363—2023 Sections 7.2 & 7.8–7.13.
 */

#include "av3a_clean_internal.h"

#include <math.h>
#include <string.h>

#define AV3A_PI 3.14159265358979323846
#define AV3A_PI_F 3.14159265358979323846f

/* =========================================================================
 * Section 7.9.3.5 & 7.9.3.6: BWE Configuration Tables (Tables 28–43)
 * ========================================================================= */

static void av3a_fill_bwe_cfg(AV3ABweConfig *cfg, int num_sfb, const int *sfb, int num_tiles, const int *target,
                              const int *src, const int *tile_sfb) {
    cfg->present = 1;
    cfg->num_sfb = num_sfb;
    cfg->num_tiles = num_tiles;
    for (int i = 0; i <= num_sfb; i++) cfg->sfb_table[i] = sfb[i];
    for (int i = 0; i <= num_tiles; i++) cfg->target_tiles[i] = target[i];
    for (int i = 0; i < num_tiles; i++) cfg->src_tiles[i] = src[i];
    for (int i = 0; i <= num_tiles; i++) cfg->tile_sfb[i] = tile_sfb[i];
}

void av3a_get_bwe_config(int codec_format, int hoa_order, int is_hoa_residual_group, int num_channels, int has_lfe,
                         int64_t total_bitrate_bps, AV3ABweConfig *out_cfg) {
    if (!out_cfg) return;
    memset(out_cfg, 0, sizeof(*out_cfg));
    if (total_bitrate_bps <= 0) return;

    /* Shared table rows across Tables 28–43 */
    static const int k_sfb_352_768_6[7] = {352, 416, 480, 544, 608, 672, 768};
    static const int k_tgt_352_768_3[4] = {352, 480, 608, 768};
    static const int k_src_64_96_144[3] = {64, 96, 144};
    static const int k_tsfb_0246[4] = {0, 2, 4, 6};

    static const int k_sfb_448_832_6[7] = {448, 496, 544, 608, 672, 736, 832};
    static const int k_tgt_448_832_3[4] = {448, 544, 672, 832};
    static const int k_src_96_144_192[3] = {96, 144, 192};

    static const int k_sfb_544_832_4[5] = {544, 608, 672, 736, 832};
    static const int k_tgt_544_832_2[3] = {544, 672, 832};
    static const int k_src_144_192[2] = {144, 192};
    static const int k_tsfb_024[3] = {0, 2, 4};

    static const int k_sfb_672_832_2[3] = {672, 736, 832};
    static const int k_tgt_672_832_1[2] = {672, 832};
    static const int k_src_192[1] = {192};
    static const int k_tsfb_02[2] = {0, 2};

    if (codec_format == AV3A_FORMAT_MONO) {
        /* Tables 28, 32, 36, 40 */
        if (total_bitrate_bps <= 32000) {
            av3a_fill_bwe_cfg(out_cfg, 6, k_sfb_352_768_6, 3, k_tgt_352_768_3, k_src_64_96_144, k_tsfb_0246);
        } else if (total_bitrate_bps <= 56000) {
            av3a_fill_bwe_cfg(out_cfg, 6, k_sfb_448_832_6, 3, k_tgt_448_832_3, k_src_96_144_192, k_tsfb_0246);
        } else if (total_bitrate_bps <= 72000) {
            av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
        } else if (total_bitrate_bps <= 96000) {
            av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
        }
    } else if (codec_format == AV3A_FORMAT_STEREO) {
        /* Tables 29, 33, 37, 41 */
        if (total_bitrate_bps <= 64000) {
            av3a_fill_bwe_cfg(out_cfg, 6, k_sfb_352_768_6, 3, k_tgt_352_768_3, k_src_64_96_144, k_tsfb_0246);
        } else if (total_bitrate_bps <= 96000) {
            av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
        } else if (total_bitrate_bps <= 128000) {
            av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
        }
    } else if (codec_format == AV3A_FORMAT_MC) {
        /* Tables 30, 34, 38, 42: equivalent stereo bitrate = (total_bitrate / non_lfe_ch) * 2 */
        int non_lfe = num_channels - (has_lfe ? 1 : 0);
        if (non_lfe <= 0) return;
        int64_t two_br = total_bitrate_bps * 2;

        static const int k_mc_sfb_le56[7] = {352, 400, 448, 512, 576, 672, 768};
        static const int k_mc_tgt_le56[4] = {352, 448, 576, 768};
        static const int k_mc_sfb_le75[6] = {400, 448, 512, 576, 672, 768};
        static const int k_mc_tgt_le75[4] = {400, 512, 672, 768};
        static const int k_tsfb_0245[4] = {0, 2, 4, 5};

        if (two_br <= 56000LL * non_lfe) {
            av3a_fill_bwe_cfg(out_cfg, 6, k_mc_sfb_le56, 3, k_mc_tgt_le56, k_src_64_96_144, k_tsfb_0246);
        } else if (two_br <= 75000LL * non_lfe) {
            av3a_fill_bwe_cfg(out_cfg, 5, k_mc_sfb_le75, 3, k_mc_tgt_le75, k_src_64_96_144, k_tsfb_0245);
        } else if (two_br <= 108000LL * non_lfe) {
            av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
        } else if (two_br <= 128000LL * non_lfe) {
            av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
        }
    } else if (codec_format == AV3A_FORMAT_HOA) {
        /* Tables 31, 35, 39, 43 */
        static const int k_hoa_sfb_r1[5] = {352, 416, 480, 544, 736};
        static const int k_hoa_tgt_r1[3] = {352, 480, 736};
        static const int k_src_64_96[2] = {64, 96};

        static const int k_hoa_sfb_r2[7] = {384, 448, 512, 576, 672, 736, 832};
        static const int k_hoa_tgt_r2[4] = {384, 512, 672, 832};

        if (hoa_order == 1) {
            if (total_bitrate_bps <= 128000) {
                av3a_fill_bwe_cfg(out_cfg, 6, k_hoa_sfb_r2, 3, k_hoa_tgt_r2, k_src_96_144_192, k_tsfb_0246);
            } else if (total_bitrate_bps <= 192000) {
                av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
            } else if (total_bitrate_bps <= 256000) {
                av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
            }
        } else if (hoa_order == 2) {
            if (total_bitrate_bps <= 192000) {
                av3a_fill_bwe_cfg(out_cfg, 4, k_hoa_sfb_r1, 2, k_hoa_tgt_r1, k_src_64_96, k_tsfb_024);
            } else if (total_bitrate_bps <= 256000) {
                av3a_fill_bwe_cfg(out_cfg, 6, k_hoa_sfb_r2, 3, k_hoa_tgt_r2, k_src_96_144_192, k_tsfb_0246);
            } else if (total_bitrate_bps <= 320000) {
                av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
            } else if (total_bitrate_bps <= 480000) {
                av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
            }
        } else if (hoa_order == 3) {
            /* Section 7.9.3.5: HOA3 <= 640 kbps disables BWE on virtual-speaker group, enables on residual group */
            if (total_bitrate_bps <= 640000 && !is_hoa_residual_group) {
                return;
            }
            if (total_bitrate_bps <= 384000) {
                av3a_fill_bwe_cfg(out_cfg, 6, k_hoa_sfb_r2, 3, k_hoa_tgt_r2, k_src_96_144_192, k_tsfb_0246);
            } else if (total_bitrate_bps <= 512000) {
                av3a_fill_bwe_cfg(out_cfg, 4, k_sfb_544_832_4, 2, k_tgt_544_832_2, k_src_144_192, k_tsfb_024);
            } else if (total_bitrate_bps <= 896000) {
                av3a_fill_bwe_cfg(out_cfg, 2, k_sfb_672_832_2, 1, k_tgt_672_832_1, k_src_192, k_tsfb_02);
            }
        }
    }
}

/* =========================================================================
 * Section 7.2, 7.4, 7.9.1, 7.10.1, 7.11.1: Core Side Bits & Group Bits
 * ========================================================================= */

int av3a_decode_core_side_bits(AV3ABitReader *br, int lsf_lbr_flag, const AV3ABweConfig *bwe_cfg,
                               AV3ACoreChannelSide *out_side) {
    if (!br || !out_side) return -1;
    memset(out_side, 0, sizeof(*out_side));
    out_side->num_groups = 1;

    /* Table 12: transformType (2 bits) */
    out_side->transform_type = (int)av3a_br_read(br, 2);

    /* Table 45: DecodeFdShapingSideBits() */
    static const int k_lsf_bits[7] = {8, 8, 7, 7, 6, 5, 5};
    int n_lsf_vq = (lsf_lbr_flag == 0) ? 7 : 5;
    for (int i = 0; i < n_lsf_vq; i++) {
        out_side->lsf_vq_idx[i] = (uint16_t)av3a_br_read(br, k_lsf_bits[i]);
    }
    if (br->overflow) return -1;

    /* Table 44: DecodeTnsSideBits() */
    for (int f = 0; f < 2; f++) {
        out_side->tns_enable[f] = (uint8_t)av3a_br_read(br, 1);
        if (out_side->tns_enable[f] == 1u) {
            uint8_t order = (uint8_t)(av3a_br_read(br, 3) + 1u);
            if (br->overflow || order > 8u) return -1;
            out_side->tns_order[f] = order;

            for (uint8_t j = 0; j < order; j++) {
                uint32_t code = 0;
                int matched = -1;
                int tbl_len = (int)g_av3a_tns_huff_sizes[j];
                for (int nbits = 1; nbits <= 16; nbits++) {
                    code = (code << 1) | av3a_br_read(br, 1);
                    if (br->overflow) return -1;
                    for (int k = 0; k < tbl_len; k++) {
                        if (g_av3a_tns_huff[j][k].nbits == (uint8_t)nbits &&
                            g_av3a_tns_huff[j][k].code == (uint16_t)code) {
                            matched = (int)g_av3a_tns_huff[j][k].value;
                            break;
                        }
                    }
                    if (matched >= 0) break;
                }
                if (matched < 0 || matched >= 16) return -1;
                out_side->tns_q_idx[f][j] = (uint8_t)matched;
            }
        }
    }

    /* Table 27: DecodeBweSideBits() */
    if (bwe_cfg && bwe_cfg->present) {
        for (int i = 0; i < bwe_cfg->num_sfb; i++) {
            out_side->bwe_env_q_idx[i] = (uint8_t)av3a_br_read(br, 7);
        }
        for (int i = 0; i < bwe_cfg->num_tiles; i++) {
            uint32_t on = av3a_br_read(br, 1);
            if (on == 0u) {
                out_side->bwe_whitening[i] = AV3A_BWE_WHITEN_OFF;
            } else {
                uint32_t mh = av3a_br_read(br, 1);
                out_side->bwe_whitening[i] = (mh == 0u) ? AV3A_BWE_WHITEN_MID : AV3A_BWE_WHITEN_HIGH;
            }
        }
    }

    return br->overflow ? -1 : 0;
}

int av3a_decode_group_bits(AV3ABitReader *br, AV3ACoreChannelSide *inout_side) {
    if (!br || !inout_side) return -1;
    memset(inout_side->group_indicator, 0, sizeof(inout_side->group_indicator));

    /* Table 17: DecodeGroupBits() */
    if (inout_side->transform_type == AV3A_WIN_SHORT) {
        inout_side->num_groups = (int)av3a_br_read(br, 1) + 1;
        if (inout_side->num_groups == 2) {
            for (int i = 0; i < AV3A_NUM_SHORT_BLOCKS; i++) {
                inout_side->group_indicator[i] = (uint8_t)av3a_br_read(br, 1);
            }
        }
    } else {
        inout_side->num_groups = 1;
    }

    return br->overflow ? -1 : 0;
}

/* =========================================================================
 * Shared Fast Radix-2 Complex Forward FFT (M = 64 or M = 512)
 * Computes F[k] = sum_{n=0}^{N-1} (re[n] + j*im[n]) * exp(-j*2*pi*k*n/N)
 * ========================================================================= */

static void av3a_fft_complex(float *re, float *im, int n) {
    /* Bit-reversal permutation */
    int j = 0;
    for (int i = 1; i < n; i++) {
        int bit = n >> 1;
        while (j & bit) {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if (i < j) {
            float tr = re[i];
            re[i] = re[j];
            re[j] = tr;
            float ti = im[i];
            im[i] = im[j];
            im[j] = ti;
        }
    }

    /* Cooley-Tukey radix-2 butterfly stages */
    for (int len = 2; len <= n; len <<= 1) {
        int half = len >> 1;
        double ang = -2.0 * AV3A_PI / (double)len;
        double w_step_r = cos(ang);
        double w_step_i = sin(ang);

        for (int base = 0; base < n; base += len) {
            double wr = 1.0;
            double wi = 0.0;
            for (int k = 0; k < half; k++) {
                int u = base + k;
                int v = u + half;
                float vr = (float)(wr * (double)re[v] - wi * (double)im[v]);
                float vi = (float)(wr * (double)im[v] + wi * (double)re[v]);
                float ur = re[u];
                float ui = im[u];
                re[u] = ur + vr;
                im[u] = ui + vi;
                re[v] = ur - vr;
                im[v] = ui - vi;

                double nwr = wr * w_step_r - wi * w_step_i;
                double nwi = wr * w_step_i + wi * w_step_r;
                wr = nwr;
                wi = nwi;
            }
        }
    }
}

/* =========================================================================
 * Section 7.9.3: BweApplyDec() (Equations 18–23)
 * ========================================================================= */

static float av3a_bwe_rand_unit(uint32_t *state) {
    uint32_t x = (state && *state != 0u) ? *state : 0x243F6A88u;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    if (state) *state = x;
    return ((float)(x >> 8) * (1.0f / 8388608.0f)) - 1.0f;
}

static void av3a_apply_bwe(float mdct[AV3A_FRAME_LEN], const AV3ACoreChannelSide *side, const AV3ABweConfig *cfg,
                           uint32_t *rng_state) {
    if (!cfg || !cfg->present || cfg->num_tiles <= 0 || cfg->num_sfb <= 0) return;

    float bwe_spec[AV3A_FRAME_LEN];
    float whitened[AV3A_FRAME_LEN];
    memcpy(bwe_spec, mdct, sizeof(bwe_spec));
    memset(whitened, 0, sizeof(whitened));

    /* 7.9.3.2: Spectrum copy from core-band source tiles to high-band target tiles */
    for (int t = 0; t < cfg->num_tiles; t++) {
        int src_idx = cfg->src_tiles[t];
        int dst_start = cfg->target_tiles[t];
        int dst_end = cfg->target_tiles[t + 1];
        if (src_idx < 0 || dst_start < 0 || dst_end > AV3A_FRAME_LEN || dst_start >= dst_end) continue;
        for (int i = dst_start; i < dst_end; i++) {
            bwe_spec[i] = (src_idx < AV3A_FRAME_LEN) ? mdct[src_idx] : 0.0f;
            src_idx++;
        }
    }

    /* 7.9.3.3: Spectral whitening (OFF, MID moving-average RMS AvgSize=3 Eq. 18, HIGH random noise) */
    const int avg_size = 3;
    for (int t = 0; t < cfg->num_tiles; t++) {
        int dst_start = cfg->target_tiles[t];
        int dst_end = cfg->target_tiles[t + 1];
        if (dst_start < 0 || dst_end > AV3A_FRAME_LEN || dst_start >= dst_end) continue;
        uint8_t level = side->bwe_whitening[t];

        if (level == AV3A_BWE_WHITEN_OFF) {
            for (int i = dst_start; i < dst_end; i++) {
                whitened[i] = bwe_spec[i];
            }
        } else if (level == AV3A_BWE_WHITEN_MID) {
            for (int i = dst_start; i < dst_end; i++) {
                float sum_sq = 0.0f;
                for (int d = -avg_size; d <= avg_size; d++) {
                    int idx = i + d;
                    if (idx >= 0 && idx < AV3A_FRAME_LEN) {
                        sum_sq += bwe_spec[idx] * bwe_spec[idx];
                    }
                }
                float rms = sqrtf(sum_sq * (1.0f / (float)(2 * avg_size + 1)));
                float sgn = (bwe_spec[i] < 0.0f)
                                ? -1.0f
                                : ((bwe_spec[i] > 0.0f) ? 1.0f : (av3a_bwe_rand_unit(rng_state) < 0.0f ? -1.0f : 1.0f));
                whitened[i] = sgn * rms;
            }
        } else {
            for (int i = dst_start; i < dst_end; i++) {
                whitened[i] = av3a_bwe_rand_unit(rng_state);
            }
        }
    }

    /* 7.9.3.4: SFB envelope adjustment (Equations 19–23) */
    for (int sfb = 0; sfb < cfg->num_sfb; sfb++) {
        int sfb_start = cfg->sfb_table[sfb];
        int sfb_end = cfg->sfb_table[sfb + 1];
        int sfb_width = sfb_end - sfb_start;
        if (sfb_width <= 0 || sfb_start < 0 || sfb_end > AV3A_FRAME_LEN) continue;

        float sum_sq = 0.0f;
        for (int i = sfb_start; i < sfb_end; i++) {
            sum_sq += whitened[i] * whitened[i];
        }
        float curr_ener = sum_sq / (float)sfb_width;
        float target_ener = powf(2.0f, (float)side->bwe_env_q_idx[sfb] / 4.24966f - 4.0f);
        float gain_sfb = (curr_ener > 0.0f) ? sqrtf(target_ener / curr_ener) : 1.0f;

        for (int i = sfb_start; i < sfb_end; i++) {
            mdct[i] = whitened[i] * gain_sfb;
        }
    }
}

/* =========================================================================
 * Section 7.10.3 & Annex E.2.4: TnsDec() Inverse Lattice Filtering
 * ========================================================================= */

static int av3a_freq_to_bin(int freq_hz, int block_len, int sample_rate) {
    int bin = (int)lrintf((float)freq_hz * 2.0f * (float)block_len / (float)sample_rate);
    if (bin < 0) bin = 0;
    if (bin > block_len) bin = block_len;
    return bin;
}

static void av3a_apply_tns_1d(float *spec, int block_len, int sample_rate, const AV3ACoreChannelSide *side) {
    int sr = (sample_rate > 0) ? sample_rate : 48000;
    int b0 = av3a_freq_to_bin(660, block_len, sr);
    int b1 = av3a_freq_to_bin(5400, block_len, sr);
    int b2 = av3a_freq_to_bin(20000, block_len, sr);
    int starts[2] = {b0, b1};
    int ends[2] = {b1, b2};

    for (int f = 0; f < 2; f++) {
        if (side->tns_enable[f] == 0u) continue;
        int order = (int)side->tns_order[f];
        if (order <= 0 || order > 8) continue;

        float par[8];
        for (int j = 0; j < order; j++) {
            par[j] = g_av3a_tns_coeff_cb[side->tns_q_idx[f][j] & 15u];
        }

        float state[8] = {0.0f};
        for (int k = starts[f]; k < ends[f]; k++) {
            float y = spec[k] - par[order - 1] * state[order - 1];
            for (int i = order - 2; i >= 0; i--) {
                y -= par[i] * state[i];
                state[i + 1] = par[i] * y + state[i];
            }
            state[0] = y;
            spec[k] = y;
        }
    }
}

static void av3a_apply_tns(float mdct[AV3A_FRAME_LEN], const AV3ACoreChannelSide *side, int sample_rate) {
    if (side->tns_enable[0] == 0u && side->tns_enable[1] == 0u) return;

    // Annex E.2.4 deinterleaves the short blocks before TNS. The two filter
    // bands span the whole frame, with no state reset at a block boundary.
    if (side->transform_type == AV3A_WIN_SHORT) {
        float spectrum[AV3A_FRAME_LEN];
        for (int blk = 0; blk < AV3A_NUM_SHORT_BLOCKS; blk++) {
            for (int bin = 0; bin < AV3A_SHORT_BLOCK_LEN; bin++) {
                spectrum[blk * AV3A_SHORT_BLOCK_LEN + bin] = mdct[bin * AV3A_NUM_SHORT_BLOCKS + blk];
            }
        }
        av3a_apply_tns_1d(spectrum, AV3A_FRAME_LEN, sample_rate, side);
        for (int blk = 0; blk < AV3A_NUM_SHORT_BLOCKS; blk++) {
            for (int bin = 0; bin < AV3A_SHORT_BLOCK_LEN; bin++) {
                mdct[bin * AV3A_NUM_SHORT_BLOCKS + blk] = spectrum[blk * AV3A_SHORT_BLOCK_LEN + bin];
            }
        }
    } else {
        av3a_apply_tns_1d(mdct, AV3A_FRAME_LEN, sample_rate, side);
    }
}

/* =========================================================================
 * Section 7.11.3: Avs3FdInvSpectrumShaping() (LSF -> LSP -> LPC -> 49-subband FDNS)
 * ========================================================================= */

static void av3a_dequantize_lsf(const uint16_t vq_idx[7], int lsf_lbr_flag, float out_lsf[AV3A_LPC_ORDER]) {
    for (int i = 0; i < AV3A_LPC_ORDER; i++) {
        out_lsf[i] = g_av3a_lsf_mean[i];
    }

    if (lsf_lbr_flag == 0) {
        /* High-bitrate 2-stage split VQ (Tables B.34–B.40): S1=(9,7), S2=(3,3,3,3,4) */
        const float *s1_1 = g_av3a_lsf_hbr_s1_cb1[vq_idx[0] & 255u];
        const float *s1_2 = g_av3a_lsf_hbr_s1_cb2[vq_idx[1] & 255u];
        const float *s2_1 = g_av3a_lsf_hbr_s2_cb1[vq_idx[2] & 127u];
        const float *s2_2 = g_av3a_lsf_hbr_s2_cb2[vq_idx[3] & 127u];
        const float *s2_3 = g_av3a_lsf_hbr_s2_cb3[vq_idx[4] & 63u];
        const float *s2_4 = g_av3a_lsf_hbr_s2_cb4[vq_idx[5] & 31u];
        const float *s2_5 = g_av3a_lsf_hbr_s2_cb5[vq_idx[6] & 31u];

        for (int i = 0; i < 9; i++) out_lsf[i] += s1_1[i];
        for (int i = 0; i < 7; i++) out_lsf[9 + i] += s1_2[i];

        for (int i = 0; i < 3; i++) out_lsf[0 + i] += s2_1[i];
        for (int i = 0; i < 3; i++) out_lsf[3 + i] += s2_2[i];
        for (int i = 0; i < 3; i++) out_lsf[6 + i] += s2_3[i];
        for (int i = 0; i < 3; i++) out_lsf[9 + i] += s2_4[i];
        for (int i = 0; i < 4; i++) out_lsf[12 + i] += s2_5[i];
    } else {
        /* Low-bitrate 2-stage split VQ (Tables B.41–B.45): S1=(9,7), S2=(5,4,7) */
        const float *s1_1 = g_av3a_lsf_lbr_s1_cb1[vq_idx[0] & 255u];
        const float *s1_2 = g_av3a_lsf_lbr_s1_cb2[vq_idx[1] & 255u];
        const float *s2_1 = g_av3a_lsf_lbr_s2_cb1[vq_idx[2] & 127u];
        const float *s2_2 = g_av3a_lsf_lbr_s2_cb2[vq_idx[3] & 127u];
        const float *s2_3 = g_av3a_lsf_lbr_s2_cb3[vq_idx[4] & 63u];

        for (int i = 0; i < 9; i++) out_lsf[i] += s1_1[i];
        for (int i = 0; i < 7; i++) out_lsf[9 + i] += s1_2[i];

        for (int i = 0; i < 5; i++) out_lsf[0 + i] += s2_1[i];
        for (int i = 0; i < 4; i++) out_lsf[5 + i] += s2_2[i];
        for (int i = 0; i < 7; i++) out_lsf[9 + i] += s2_3[i];
    }

    /* Stabilize LSF ordering on fixed 48 kHz grid [0, 24000 Hz] (Annex E.2.3 d.1 & 3GPP TS 26.445 §5.1.9) */
    const float min_gap = 50.0f;
    const float max_lsf = 24000.0f - min_gap;
    if (out_lsf[0] < min_gap) out_lsf[0] = min_gap;
    for (int i = 1; i < AV3A_LPC_ORDER; i++) {
        if (out_lsf[i] < out_lsf[i - 1] + min_gap) {
            out_lsf[i] = out_lsf[i - 1] + min_gap;
        }
    }
    if (out_lsf[AV3A_LPC_ORDER - 1] > max_lsf) {
        out_lsf[AV3A_LPC_ORDER - 1] = max_lsf;
    }
    for (int i = AV3A_LPC_ORDER - 2; i >= 0; i--) {
        if (out_lsf[i] > out_lsf[i + 1] - min_gap) {
            out_lsf[i] = out_lsf[i + 1] - min_gap;
        }
    }
}

/* 3GPP TS 26.445 §5.1.9: 16th-order LSF (0..24000 Hz) -> LSP -> LPC polynomial A(z) = 1 + sum_{k=1}^{16} a[k] z^{-k} */
static void av3a_lsf_to_lpc(const float lsf[AV3A_LPC_ORDER], float out_a[AV3A_LPC_ORDER + 1]) {
    double q[AV3A_LPC_ORDER];
    for (int i = 0; i < AV3A_LPC_ORDER; i++) {
        q[i] = cos((double)lsf[i] * AV3A_PI / 24000.0);
    }

    /* Symmetric F1(z) = prod_{m=0}^{7} (1 - 2*q[2m]*z^{-1} + z^{-2}) and F2(z) for odd roots */
    double f1[AV3A_LPC_ORDER + 2] = {0.0};
    double f2[AV3A_LPC_ORDER + 2] = {0.0};
    f1[0] = 1.0;
    f2[0] = 1.0;

    for (int m = 0; m < 8; m++) {
        double c1 = -2.0 * q[2 * m];
        double c2 = -2.0 * q[2 * m + 1];
        int deg = 2 * m + 2;
        for (int k = deg; k >= 1; k--) {
            double p1_1 = f1[k - 1];
            double p1_2 = (k >= 2) ? f1[k - 2] : 0.0;
            f1[k] = f1[k] + c1 * p1_1 + p1_2;

            double p2_1 = f2[k - 1];
            double p2_2 = (k >= 2) ? f2[k - 2] : 0.0;
            f2[k] = f2[k] + c2 * p2_1 + p2_2;
        }
    }

    /* P(z) = (1 + z^{-1}) F1(z), Q(z) = (1 - z^{-1}) F2(z), A(z) = 0.5 * (P(z) + Q(z)) */
    out_a[0] = 1.0f;
    for (int k = 1; k <= AV3A_LPC_ORDER; k++) {
        double pk = f1[k] + f1[k - 1];
        double qk = f2[k] - f2[k - 1];
        out_a[k] = (float)(0.5 * (pk + qk));
    }
}

static void av3a_apply_fdns(float mdct[AV3A_FRAME_LEN], const uint16_t vq_idx[7], int lsf_lbr_flag) {
    float lsf[AV3A_LPC_ORDER];
    float lpc[AV3A_LPC_ORDER + 1];
    av3a_dequantize_lsf(vq_idx, lsf_lbr_flag, lsf);
    av3a_lsf_to_lpc(lsf, lpc);

    /* 7.11.3.4 a.1 & a.2: Weight LPC by GAMMA_LPC = 0.939999998 and pre-rotate into 512-pt FFT */
    const float gamma_lpc = 0.939999998f;
    float fft_re[512] = {0.0f};
    float fft_im[512] = {0.0f};
    float w_fac = 1.0f;
    for (int i = 0; i <= AV3A_LPC_ORDER; i++) {
        float w_lpc = lpc[i] * w_fac;
        float ang = (float)i * (AV3A_PI_F / 512.0f);
        fft_re[i] = w_lpc * cosf(ang);
        fft_im[i] = -w_lpc * sinf(ang);
        w_fac *= gamma_lpc;
    }

    av3a_fft_complex(fft_re, fft_im, 512);

    float raw_gain[256];
    for (int k = 0; k < 256; k++) {
        float mag = sqrtf(fft_re[k] * fft_re[k] + fft_im[k] * fft_im[k]);
        raw_gain[k] = (mag > 1e-12f) ? (1.0f / mag) : 1.0f;
    }

    /* 7.11.3.4 a.3: 4x linear interpolation (256 -> 1024 bins) */
    float interp_gain[AV3A_FRAME_LEN];
    for (int k = 0; k < 255; k++) {
        float g0 = raw_gain[k];
        float step = 0.25f * (raw_gain[k + 1] - g0);
        interp_gain[4 * k + 0] = g0;
        interp_gain[4 * k + 1] = g0 + step;
        interp_gain[4 * k + 2] = g0 + 2.0f * step;
        interp_gain[4 * k + 3] = g0 + 3.0f * step;
    }
    for (int j = 0; j < 4; j++) {
        interp_gain[4 * 255 + j] = raw_gain[255];
    }

    /* 7.11.3.4 b: 49-subband average gain (Table B.47) & inverse spectral shaping */
    for (int sb = 0; sb < AV3A_FDNS_SUBBANDS; sb++) {
        int start = (int)g_av3a_fdns_subbands[sb];
        int end = (int)g_av3a_fdns_subbands[sb + 1];
        int width = end - start;
        if (width <= 0) continue;

        float sum = 0.0f;
        for (int k = start; k < end; k++) {
            sum += interp_gain[k];
        }
        float sb_gain = sum / (float)width;
        for (int k = start; k < end; k++) {
            mdct[k] *= sb_gain;
        }
    }
}

/* =========================================================================
 * Section 7.12: Fast O(N log N) IMDCT & Overlap-Add Windowing
 * y[n] = sum_{k=0}^{N-1} X[k] * cos((pi/N) * (n + 0.5 + N/2) * (k + 0.5))
 * ========================================================================= */

static void av3a_imdct_n(const float *spec, int n_bins, float *out_time) {
    const int m_fft = n_bins >> 1; /* 512 for long/transition, 64 for short */
    float z_re[512];
    float z_im[512];

    /* Pre-twiddle: Z[l] = (X[2l] + j*X[N-1-2l]) * exp(-j*pi*(4l + 1)/(4N)) */
    double base_ang = -AV3A_PI / (double)(4 * n_bins);
    double step_ang = -AV3A_PI / (double)n_bins;
    double wr = cos(base_ang);
    double wi = sin(base_ang);
    double dwr = cos(step_ang);
    double dwi = sin(step_ang);

    for (int l = 0; l < m_fft; l++) {
        double a = (double)spec[2 * l];
        double b = (double)spec[n_bins - 1 - 2 * l];
        z_re[l] = (float)(a * wr - b * wi);
        z_im[l] = (float)(a * wi + b * wr);

        double nwr = wr * dwr - wi * dwi;
        double nwi = wr * dwi + wi * dwr;
        wr = nwr;
        wi = nwi;
    }

    av3a_fft_complex(z_re, z_im, m_fft);

    /* Post-twiddle: F[m] * exp(-j*pi*m/N) -> DCT-IV u[0..N-1] */
    float u[1024];
    wr = 1.0;
    wi = 0.0;
    for (int m = 0; m < m_fft; m++) {
        double fr = (double)z_re[m];
        double fi = (double)z_im[m];
        double pr = fr * wr - fi * wi;
        double pi = fr * wi + fi * wr;
        u[2 * m] = (float)pr;
        u[n_bins - 1 - 2 * m] = (float)(-pi);

        double nwr = wr * dwr - wi * dwi;
        double nwi = wr * dwi + wi * dwr;
        wr = nwr;
        wi = nwi;
    }

    // Orthonormal MDCT scaling depends on the block length, including short windows.
    float normalization = sqrtf(2.0f / (float)n_bins);
    for (int k = 0; k < n_bins; k++) u[k] *= normalization;

    /* Unfold DCT-IV u[0..N-1] to 2N-sample IMDCT output */
    for (int n = 0; n < m_fft; n++) {
        out_time[n] = u[n + m_fft];
    }
    for (int n = m_fft; n < 3 * m_fft; n++) {
        out_time[n] = -u[3 * m_fft - 1 - n];
    }
    for (int n = 3 * m_fft; n < 2 * n_bins; n++) {
        out_time[n] = -u[n - 3 * m_fft];
    }
}

static void av3a_eval_sine_window(float *win, int len_2n) {
    /* w[n] = sin((n + 0.5) * pi / len_2n) for n = 0 .. len_2n - 1 */
    double base_ang = 0.5 * AV3A_PI / (double)len_2n;
    double step_ang = AV3A_PI / (double)len_2n;
    double sr = sin(base_ang);
    double cr = cos(base_ang);
    double dsr = sin(step_ang);
    double dcr = cos(step_ang);

    for (int n = 0; n < len_2n; n++) {
        win[n] = (float)sr;
        double nsr = sr * dcr + cr * dsr;
        double ncr = cr * dcr - sr * dsr;
        sr = nsr;
        cr = ncr;
    }
}

void av3a_post_synthesis_channel(float mdct[AV3A_FRAME_LEN], const AV3ACoreChannelSide *side, int sample_rate,
                                 int lsf_lbr_flag, const AV3ABweConfig *bwe_cfg, uint32_t *bwe_rng_state,
                                 float overlap_mem[AV3A_FRAME_LEN], float out_pcm[AV3A_FRAME_LEN]) {
    if (!mdct || !side || !overlap_mem || !out_pcm) return;

    /* Table 26 Step 1: BweApplyDec() */
    if (bwe_cfg && bwe_cfg->present) {
        av3a_apply_bwe(mdct, side, bwe_cfg, bwe_rng_state);
    }

    /* Table 26 Step 2: TnsDec() */
    av3a_apply_tns(mdct, side, sample_rate);

    /* Table 26 Step 3: Avs3FdInvSpectrumShaping() */
    av3a_apply_fdns(mdct, side->lsf_vq_idx, lsf_lbr_flag);

    /* Table 26 Step 4 & Step 5: MdctSpectrumDeinterleave() + Avs3InverseMdctDecoder() */
    if (side->transform_type == AV3A_WIN_SHORT) {
        float w_short[AV3A_SHORT_WIN_LEN];
        av3a_eval_sine_window(w_short, AV3A_SHORT_WIN_LEN);

        /* Deinterleave 8 short blocks and overlap-add into 1152-sample span (placed at offset 448 in 2048 frame) */
        float short_ola[AV3A_FRAME_LEN + AV3A_SHORT_BLOCK_LEN]; /* 1152 samples */
        memset(short_ola, 0, sizeof(short_ola));

        float sub_spec[AV3A_SHORT_BLOCK_LEN];
        float sub_time[AV3A_SHORT_WIN_LEN];
        for (int blk = 0; blk < AV3A_NUM_SHORT_BLOCKS; blk++) {
            for (int bin = 0; bin < AV3A_SHORT_BLOCK_LEN; bin++) {
                sub_spec[bin] = mdct[bin * AV3A_NUM_SHORT_BLOCKS + blk];
            }
            av3a_imdct_n(sub_spec, AV3A_SHORT_BLOCK_LEN, sub_time);
            int off = blk * AV3A_SHORT_BLOCK_LEN;
            for (int n = 0; n < AV3A_SHORT_WIN_LEN; n++) {
                short_ola[off + n] += sub_time[n] * w_short[n];
            }
        }

        /* First 1024 samples of 2048 frame: [0..447] = 0, [448..1023] = short_ola[0..575] */
        for (int n = 0; n < 448; n++) {
            out_pcm[n] = overlap_mem[n];
        }
        for (int n = 448; n < AV3A_FRAME_LEN; n++) {
            out_pcm[n] = overlap_mem[n] + short_ola[n - 448];
        }

        /* Second 1024 samples saved to overlap_mem: [0..575] = short_ola[576..1151], [576..1023] = 0 */
        for (int n = 0; n < 576; n++) {
            overlap_mem[n] = short_ola[576 + n];
        }
        for (int n = 576; n < AV3A_FRAME_LEN; n++) {
            overlap_mem[n] = 0.0f;
        }
    } else {
        float time_sig[AV3A_LONG_WIN_LEN];
        float w_long[AV3A_LONG_WIN_LEN];
        av3a_imdct_n(mdct, AV3A_FRAME_LEN, time_sig);
        av3a_eval_sine_window(w_long, AV3A_LONG_WIN_LEN);

        if (side->transform_type == AV3A_WIN_START) {
            /* Long-to-short transition: 1024 left long sine, 448 ones, 128 right short sine, 448 zeros */
            float w_short[AV3A_SHORT_WIN_LEN];
            av3a_eval_sine_window(w_short, AV3A_SHORT_WIN_LEN);

            for (int n = 0; n < AV3A_FRAME_LEN; n++) {
                out_pcm[n] = overlap_mem[n] + time_sig[n] * w_long[n];
            }
            for (int n = 0; n < 448; n++) {
                overlap_mem[n] = time_sig[AV3A_FRAME_LEN + n];
            }
            for (int n = 448; n < 576; n++) {
                overlap_mem[n] = time_sig[AV3A_FRAME_LEN + n] * w_short[AV3A_SHORT_BLOCK_LEN + (n - 448)];
            }
            for (int n = 576; n < AV3A_FRAME_LEN; n++) {
                overlap_mem[n] = 0.0f;
            }
        } else if (side->transform_type == AV3A_WIN_STOP) {
            /* Short-to-long transition: 448 zeros, 128 left short sine, 448 ones, 1024 right long sine */
            float w_short[AV3A_SHORT_WIN_LEN];
            av3a_eval_sine_window(w_short, AV3A_SHORT_WIN_LEN);

            for (int n = 0; n < 448; n++) {
                out_pcm[n] = overlap_mem[n];
            }
            for (int n = 448; n < 576; n++) {
                out_pcm[n] = overlap_mem[n] + time_sig[n] * w_short[n - 448];
            }
            for (int n = 576; n < AV3A_FRAME_LEN; n++) {
                out_pcm[n] = overlap_mem[n] + time_sig[n];
            }
            for (int n = 0; n < AV3A_FRAME_LEN; n++) {
                overlap_mem[n] = time_sig[AV3A_FRAME_LEN + n] * w_long[AV3A_FRAME_LEN + n];
            }
        } else {
            /* AV3A_WIN_LONG (default): 2048 long sine window */
            for (int n = 0; n < AV3A_FRAME_LEN; n++) {
                out_pcm[n] = overlap_mem[n] + time_sig[n] * w_long[n];
            }
            for (int n = 0; n < AV3A_FRAME_LEN; n++) {
                overlap_mem[n] = time_sig[AV3A_FRAME_LEN + n] * w_long[AV3A_FRAME_LEN + n];
            }
        }
    }
}

/* =========================================================================
 * Section 7.13: HoaPostSynthesisFilter() (Equations 28–32 & Table 47)
 * ========================================================================= */

static float av3a_hoa_sin_lookup(int idx) {
    idx &= 1023;
    if (idx < 256) return g_av3a_hoa_sin_table[idx];
    if (idx < 512) return g_av3a_hoa_sin_table[512 - idx];
    if (idx < 768) return -g_av3a_hoa_sin_table[idx - 512];
    return -g_av3a_hoa_sin_table[1024 - idx];
}

static float av3a_hoa_cos_lookup(int idx) {
    idx &= 1023;
    if (idx < 256) return g_av3a_hoa_sin_table[256 - idx];
    if (idx < 512) return -g_av3a_hoa_sin_table[idx - 256];
    if (idx < 768) return -g_av3a_hoa_sin_table[768 - idx];
    return g_av3a_hoa_sin_table[idx - 768];
}

/* Evaluates Table 47 real spherical harmonic basis vector (in ACN order 0..(order+1)^2-1) for preset angle indices */
static void av3a_hoa_eval_basis(int az_idx, int el_idx, int hoa_order, float out_y[16]) {
    /* Table B.48 stores [0]=azimuth index, [1]=elevation index; Table 47 uses polar colatitude theta = pi/2 - el */
    float ct = av3a_hoa_sin_lookup(el_idx); /* cos(theta) = sin(elevation) */
    float st = av3a_hoa_cos_lookup(el_idx); /* sin(theta) = cos(elevation) */
    float cp = av3a_hoa_cos_lookup(az_idx); /* cos(phi)   = cos(azimuth)   */
    float sp = av3a_hoa_sin_lookup(az_idx); /* sin(phi)   = sin(azimuth)   */

    /* m = 0 (ACN 0) */
    out_y[0] = 0.282094792f; /* 1 / (2 * sqrt(pi)) */
    if (hoa_order < 1) return;

    /* m = 1 (ACN 1..3): 0.5 * sqrt(3 / pi) = 0.488602512 */
    const float k1 = 0.488602512f;
    out_y[1] = k1 * st * sp; /* (1, -1) */
    out_y[2] = k1 * ct;      /* (1,  0) */
    out_y[3] = k1 * st * cp; /* (1, +1) */
    if (hoa_order < 2) return;

    /* m = 2 (ACN 4..8) */
    float ct2 = ct * ct;
    float st2 = st * st;
    float c2p = cp * cp - sp * sp;
    float s2p = 2.0f * sp * cp;

    out_y[4] = 0.546274215f * st2 * s2p;                  /* (2, -2): 0.25 * sqrt(15 / pi) */
    out_y[5] = 1.092548431f * st * ct * sp;               /* (2, -1): 0.50 * sqrt(15 / pi) */
    out_y[6] = 0.315391565f * (3.0f * ct2 - 1.0f);        /* (2,  0): 0.25 * sqrt(5 / pi)  */
    out_y[7] = 1.092548431f * st * ct * cp;               /* (2, +1): 0.50 * sqrt(15 / pi) */
    out_y[8] = 0.546274215f * st2 * c2p;                  /* (2, +2): 0.25 * sqrt(15 / pi) */
    if (hoa_order < 3) return;

    /* m = 3 (ACN 9..15) */
    float st3 = st2 * st;
    float c3p = c2p * cp - s2p * sp;
    float s3p = s2p * cp + c2p * sp;
    float p31 = (5.0f * ct2 - 1.0f) * st;

    out_y[9] = 0.590043590f * st3 * s3p;                  /* (3, -3): 0.25 * sqrt(35 / (2*pi)) */
    out_y[10] = 1.445305721f * ct * st2 * s2p;            /* (3, -2): 0.25 * sqrt(105 / pi)    */
    out_y[11] = 0.457045799f * p31 * sp;                  /* (3, -1): 0.25 * sqrt(21 / (2*pi)) */
    out_y[12] = 0.373176333f * ct * (5.0f * ct2 - 3.0f);  /* (3,  0): 0.25 * sqrt(7 / pi)      */
    out_y[13] = 0.457045799f * p31 * cp;                  /* (3, +1): 0.25 * sqrt(21 / (2*pi)) */
    out_y[14] = 1.445305721f * ct * st2 * c2p;            /* (3, +2): 0.25 * sqrt(105 / pi)    */
    out_y[15] = 0.590043590f * st3 * c3p;                 /* (3, +3): 0.25 * sqrt(35 / (2*pi)) */
}

void av3a_hoa_spatial_decode(const float transport_pcm[][AV3A_FRAME_LEN], int num_transport_ch,
                             const AV3AHoaSideInfo *hoa_side, int hoa_order, float out_hoa_pcm[][AV3A_FRAME_LEN]) {
    if (!transport_pcm || !hoa_side || !out_hoa_pcm || hoa_order < 1 || hoa_order > 3) return;
    int num_hoa_ch = (hoa_order + 1) * (hoa_order + 1);

    if (hoa_side->spatial_analysis == 0u) {
        int copy_ch = (num_transport_ch < num_hoa_ch) ? num_transport_ch : num_hoa_ch;
        if (copy_ch < 0) copy_ch = 0;
        for (int ch = 0; ch < copy_ch; ch++) {
            memcpy(out_hoa_pcm[ch], transport_pcm[ch], sizeof(float) * AV3A_FRAME_LEN);
        }
        for (int ch = copy_ch; ch < num_hoa_ch; ch++) {
            memset(out_hoa_pcm[ch], 0, sizeof(float) * AV3A_FRAME_LEN);
        }
        return;
    }

    /* spatialAnalysis == 1: HoaCoreDec() (Eq. 32: recoverySignal = A * w + residual) */
    for (int ch = 0; ch < num_hoa_ch; ch++) {
        memset(out_hoa_pcm[ch], 0, sizeof(float) * AV3A_FRAME_LEN);
    }

    int num_vl = (int)hoa_side->num_vl;
    if (num_vl > num_transport_ch) num_vl = num_transport_ch;
    if (num_vl > 16) num_vl = 16;
    if (num_vl < 0) num_vl = 0;

    for (int v = 0; v < num_vl; v++) {
        uint16_t b_idx = hoa_side->basis_idx[v];
        if (b_idx >= AV3A_HOA_VL_PRESET_COUNT) continue;
        int az_idx = (int)g_av3a_hoa_vl_presets[b_idx][0];
        int el_idx = (int)g_av3a_hoa_vl_presets[b_idx][1];

        float y_basis[16] = {0.0f};
        av3a_hoa_eval_basis(az_idx, el_idx, hoa_order, y_basis);

        const float *w_sig = transport_pcm[v];
        for (int acn = 0; acn < num_hoa_ch; acn++) {
            float coeff = y_basis[acn];
            if (coeff == 0.0f) continue;
            float *dst = out_hoa_pcm[acn];
            for (int s = 0; s < AV3A_FRAME_LEN; s++) {
                dst[s] += coeff * w_sig[s];
            }
        }
    }

    int num_res = num_transport_ch - num_vl;
    if (num_res > num_hoa_ch) num_res = num_hoa_ch;
    for (int r = 0; r < num_res; r++) {
        const float *res_sig = transport_pcm[num_vl + r];
        float *dst = out_hoa_pcm[r];
        for (int s = 0; s < AV3A_FRAME_LEN; s++) {
            dst[s] += res_sig[s];
        }
    }
}
