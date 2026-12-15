/*
 * Clean-room GY/T 363—2023 (3D Audio Coding and Rendering / AV3A) decoder internal definitions.
 * Implemented strictly from the published NRTA broadcast specification GY/T 363—2023.
 */

#ifndef VE_AV3A_CLEAN_INTERNAL_H
#define VE_AV3A_CLEAN_INTERNAL_H

#include "av3a_ffi.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    AV3A_FRAME_LEN = 1024,
    AV3A_LONG_WIN_LEN = 2048,
    AV3A_SHORT_BLOCK_LEN = 128,
    AV3A_SHORT_WIN_LEN = 256,
    AV3A_NUM_SHORT_BLOCKS = 8,
    AV3A_MAX_CHANNELS = 32,
    AV3A_MAX_OBJECTS = 32,
    AV3A_LPC_ORDER = 16,
    AV3A_FDNS_SUBBANDS = 49,
    AV3A_HOA_SUBBANDS = 22,
};

/* Window types (GY/T 363—2023 Table 13) */
enum {
    AV3A_WIN_LONG = 0,
    AV3A_WIN_SHORT = 1,
    AV3A_WIN_START = 2, /* Long-to-short transition */
    AV3A_WIN_STOP = 3,  /* Short-to-long transition */
};

/* Codec formats (GY/T 363—2023 Section 7.2.2) */
enum {
    AV3A_FORMAT_MONO = 0,
    AV3A_FORMAT_STEREO = 1,
    AV3A_FORMAT_MC = 2,
    AV3A_FORMAT_HOA = 3,
};

/* BWE whitening levels (GY/T 363—2023 Section 7.9.3.3) */
enum {
    AV3A_BWE_WHITEN_OFF = 0,
    AV3A_BWE_WHITEN_MID = 1,
    AV3A_BWE_WHITEN_HIGH = 2,
};

/* =========================================================================
 * Bitstream Reader (MSB-first uimsbf / bslbf per GY/T 363—2023 Table 6)
 * ========================================================================= */

typedef struct {
    const uint8_t *data;
    size_t total_bits;
    size_t bit_pos;
    bool overflow;
} AV3ABitReader;

static inline void av3a_br_init(AV3ABitReader *br, const uint8_t *data, size_t size_bytes) {
    br->data = data;
    br->total_bits = size_bytes * 8u;
    br->bit_pos = 0;
    br->overflow = false;
}

static inline void av3a_br_init_bits(AV3ABitReader *br, const uint8_t *data, size_t start_bit, size_t total_bits) {
    br->data = data;
    br->total_bits = total_bits;
    br->bit_pos = start_bit;
    br->overflow = (start_bit > total_bits);
}

static inline size_t av3a_br_bits_left(const AV3ABitReader *br) {
    return (br->bit_pos <= br->total_bits && !br->overflow) ? (br->total_bits - br->bit_pos) : 0;
}

static inline uint32_t av3a_br_read(AV3ABitReader *br, int nbits) {
    if (nbits <= 0) return 0;
    if (nbits > 32 || br->bit_pos + (size_t)nbits > br->total_bits) {
        br->overflow = true;
        br->bit_pos = br->total_bits;
        return 0;
    }
    uint32_t val = 0;
    size_t pos = br->bit_pos;
    int rem = nbits;
    while (rem > 0) {
        size_t byte_idx = pos >> 3;
        int bit_in_byte = (int)(pos & 7u);
        int avail = 8 - bit_in_byte;
        int take = rem < avail ? rem : avail;
        uint32_t mask = (1u << take) - 1u;
        uint32_t chunk = ((uint32_t)br->data[byte_idx] >> (avail - take)) & mask;
        val = (val << take) | chunk;
        pos += (size_t)take;
        rem -= take;
    }
    br->bit_pos = pos;
    return val;
}

static inline uint32_t av3a_br_peek(const AV3ABitReader *br, int nbits) {
    AV3ABitReader tmp = *br;
    return av3a_br_read(&tmp, nbits);
}

static inline void av3a_br_skip(AV3ABitReader *br, size_t nbits) {
    if (br->bit_pos + nbits > br->total_bits) {
        br->overflow = true;
        br->bit_pos = br->total_bits;
    } else {
        br->bit_pos += nbits;
    }
}

static inline void av3a_br_align_byte(AV3ABitReader *br) {
    size_t rem = br->bit_pos & 7u;
    if (rem != 0) av3a_br_skip(br, 8u - rem);
}

/* =========================================================================
 * Normative Lookup Tables (GY/T 363—2023 Annex A & Annex B -> av3a_tables.c)
 * ========================================================================= */

typedef struct {
    uint8_t value;
    uint8_t nbits;
    uint16_t code;
} AV3ATnsHuffEntry;

/* Annex A: Table A.8, Table A.9, Tables A.10–A.20 */
extern const int32_t g_av3a_sample_rates[16];
int32_t av3a_table_channel_count(int channel_number_index);
int32_t av3a_table_lfe_channel_index(int channel_number_index);
int64_t av3a_table_bed_bitrate_bps(int channel_number_index, int bitrate_index);
int64_t av3a_table_obj_bitrate_bps(int bitrate_index_per_channel);
int64_t av3a_table_hoa_bitrate_bps(int hoa_order, int bitrate_index);

/* Annex B: Table B.1 (Context range-coder CDF tables, 16 channels) */
extern const uint16_t g_av3a_ctx_cdf_offsets[16];
extern const uint16_t g_av3a_ctx_cdf_lengths[16]; /* Number of CDF entries including trailing 65536 */
extern const uint32_t g_av3a_ctx_cdf_data[];

/* Annex B: Tables B.2–B.7 (Context TransposeConv1D 3 layers) */
extern const float g_av3a_ctx_cnn1_kernel[768]; /* 3 * 16 * 16 */
extern const float g_av3a_ctx_cnn1_bias[16];
extern const float g_av3a_ctx_cnn2_kernel[768]; /* 3 * 16 * 16 */
extern const float g_av3a_ctx_cnn2_bias[16];
extern const float g_av3a_ctx_cnn3_kernel[768]; /* 3 * 16 * 16 */
extern const float g_av3a_ctx_cnn3_bias[16];

/* Annex B: Tables B.8–B.9 (Base range-coder std thresholds & 64 CDF rows) */
extern const float g_av3a_base_std[64];
extern const uint32_t g_av3a_base_cdf_offsets[64];
extern const uint16_t g_av3a_base_cdf_lengths[64]; /* Number of CDF entries including trailing 65536 */
extern const uint32_t g_av3a_base_cdf_data[];

/* Annex B: Tables B.10–B.23 (Base Synthesis TransposeConv1D 4 layers + IGDN) */
extern const float g_av3a_base_cnn1_kernel[640]; /* 5 * 16 * 8 */
extern const float g_av3a_base_cnn1_bias[8];
extern const float g_av3a_base_cnn1_beta[8];
extern const float g_av3a_base_cnn1_gamma[64];   /* 8 * 8 */

extern const float g_av3a_base_cnn2_kernel[160]; /* 5 * 8 * 4 */
extern const float g_av3a_base_cnn2_bias[4];
extern const float g_av3a_base_cnn2_beta[4];
extern const float g_av3a_base_cnn2_gamma[16];   /* 4 * 4 */

extern const float g_av3a_base_cnn3_kernel[40];  /* 5 * 4 * 2 */
extern const float g_av3a_base_cnn3_bias[2];
extern const float g_av3a_base_cnn3_beta[2];
extern const float g_av3a_base_cnn3_gamma[4];    /* 2 * 2 */

extern const float g_av3a_base_cnn4_kernel[10];  /* 5 * 2 * 1 */
extern const float g_av3a_base_cnn4_bias[1];

/* Annex B: Table B.24 (Multi-channel ILD codebook) */
extern const float g_av3a_mc_ild_cb[32];

/* Annex B: Tables B.25–B.33 (TNS Huffman tables & reflection codebook) */
extern const uint8_t g_av3a_tns_huff_sizes[8];
extern const AV3ATnsHuffEntry g_av3a_tns_huff[8][16];
extern const float g_av3a_tns_coeff_cb[16];

/* Annex B: Tables B.34–B.46 (LSF VQ codebooks & mean vector) */
extern const float g_av3a_lsf_hbr_s1_cb1[256][9];
extern const float g_av3a_lsf_hbr_s1_cb2[256][7];
extern const float g_av3a_lsf_hbr_s2_cb1[128][3];
extern const float g_av3a_lsf_hbr_s2_cb2[128][3];
extern const float g_av3a_lsf_hbr_s2_cb3[64][3];
extern const float g_av3a_lsf_hbr_s2_cb4[32][3];
extern const float g_av3a_lsf_hbr_s2_cb5[32][4];

extern const float g_av3a_lsf_lbr_s1_cb1[256][9];
extern const float g_av3a_lsf_lbr_s1_cb2[256][7];
extern const float g_av3a_lsf_lbr_s2_cb1[128][5];
extern const float g_av3a_lsf_lbr_s2_cb2[128][4];
extern const float g_av3a_lsf_lbr_s2_cb3[64][7];

extern const float g_av3a_lsf_mean[16];

/* Annex B: Table B.47 (FDNS 49-subband partition boundaries 0..1024) */
extern const uint16_t g_av3a_fdns_subbands[50];

/* Annex B: Tables B.48–B.49 (HOA virtual speaker angle indices & sin lookup table) */
enum { AV3A_HOA_VL_PRESET_COUNT = 1343 };
extern const uint16_t g_av3a_hoa_vl_presets[AV3A_HOA_VL_PRESET_COUNT][2];
extern const float g_av3a_hoa_sin_table[257];

/* =========================================================================
 * Section 9: Static & Dynamic 3D Audio Metadata (av3a_metadata.c)
 * ========================================================================= */

typedef struct {
    bool has_static;
    bool has_dynamic;
    int32_t hoa_normalization; /* 0 = SN3D, 1 = N3D */
    int32_t dynamic_object_count;
    int32_t object_pack_start;
    VEAV3AObjectMeta objects[AV3A_MAX_OBJECTS];
} AV3AMetadataState;

void av3a_metadata_reset(AV3AMetadataState *meta);

/// Parses `Avs3MetadataDec()` (`smFlag` + `dmFlag`, GY/T 363—2023 Section 9.1–9.17) at the beginning of
/// `ga_co_raw_data_block()`, leaving `br` positioned at the exact bit where audio channel data begins.
/// Returns 0 on success, < 0 on malformed bitstream.
int av3a_decode_metadata(AV3ABitReader *br, int expected_objects, AV3AMetadataState *inout_meta);

/* =========================================================================
 * Section 7.3 & 7.4: Range Coding, Dequantization & NN Synthesis (av3a_nnqc.c)
 * ========================================================================= */

typedef struct {
    uint8_t is_feat_amplified;
    uint8_t scale_q_idx;
    uint8_t scale_q_idx_lc;
    uint8_t nf_param_q_idx[2];
    uint16_t channel_bytes;
    uint16_t context_num_bytes;
    uint16_t base_num_bytes;
    uint8_t context_buf[256];
    uint8_t base_buf[4096];
} AV3AChannelQCSide;

/// Parses `DecodeQcBits()` (`GY/T 363—2023` Table 14) given `channel_bytes` allocated for this channel.
/// Returns 0 on success, < 0 on error.
int av3a_decode_qc_bits(AV3ABitReader *br, int nn_type, int num_groups, uint16_t channel_bytes,
                        AV3AChannelQCSide *out_qc);

/// Runs `Avs3InverseQC()` + short-window spectral degrouping (`GY/T 363—2023` Sections 7.3 & 7.4), writing
/// 1024 reconstructed MDCT coefficients into `out_mdct`. Returns 0 on success, < 0 on error.
int av3a_inverse_qc_channel(const AV3AChannelQCSide *qc, int nn_type, int transform_type, int num_groups,
                            const uint8_t group_indicator[8], int num_lines_non_zero, uint32_t *nf_rng_state,
                            float out_mdct[AV3A_FRAME_LEN]);

/* =========================================================================
 * Section 7.2, 7.8–7.13: Core Side Bits, BWE, TNS, FDNS, IMDCT, HOA (av3a_post_dsp.c)
 * ========================================================================= */

typedef struct {
    int present;
    int num_sfb;
    int num_tiles;
    int sfb_table[8];    /* num_sfb + 1 boundaries */
    int target_tiles[5]; /* num_tiles + 1 boundaries */
    int src_tiles[4];    /* num_tiles source start bins */
    int tile_sfb[5];     /* num_tiles + 1 SFB indices */
} AV3ABweConfig;

typedef struct {
    int transform_type;
    int num_groups;
    uint8_t group_indicator[8];
    uint16_t lsf_vq_idx[7];
    uint8_t tns_enable[2];
    uint8_t tns_order[2];
    uint8_t tns_q_idx[2][8];
    uint8_t bwe_env_q_idx[8];
    uint8_t bwe_whitening[4];
} AV3ACoreChannelSide;

typedef struct {
    uint8_t scene_type;
    uint8_t spatial_analysis;
    uint8_t num_vl;
    uint16_t basis_idx[16];
    int num_groups;
    int group_chans[2];
    uint8_t pair_cnt[2];
    uint16_t pair_ch_idx[2][16];
    uint8_t dmx_mode[2][16];
    uint8_t sfb_mask[2][16][AV3A_HOA_SUBBANDS];
    uint8_t group_ild[2][16];
    uint8_t group_bits_ratio[2];
    uint8_t ch_bits_ratio[2][16];
} AV3AHoaSideInfo;

/// Resolves BWE presence and tile/SFB tables (`GY/T 363—2023` Sections 7.9.3.5 & 7.9.3.6, Tables 28–43).
void av3a_get_bwe_config(int codec_format, int hoa_order, int is_hoa_residual_group, int num_channels, int has_lfe,
                         int64_t total_bitrate_bps, AV3ABweConfig *out_cfg);

/// Parses `DecodeCoreSideBits()` (`GY/T 363—2023` Tables 12, 27, 44, 45). Returns 0 on success, < 0 on error.
int av3a_decode_core_side_bits(AV3ABitReader *br, int lsf_lbr_flag, const AV3ABweConfig *bwe_cfg,
                               AV3ACoreChannelSide *out_side);

/// Parses `DecodeGroupBits()` (`GY/T 363—2023` Table 17). Returns 0 on success, < 0 on error.
int av3a_decode_group_bits(AV3ABitReader *br, AV3ACoreChannelSide *inout_side);

/// Executes `Avs3PostSynthesis()` (`GY/T 363—2023` Section 7.8: BWE -> Inverse TNS -> Inverse FDNS ->
/// Short-window deinterleave -> Inverse MDCT & overlap-add) for a single channel at `sample_rate`.
void av3a_post_synthesis_channel(float mdct[AV3A_FRAME_LEN], const AV3ACoreChannelSide *side, int sample_rate,
                                 int lsf_lbr_flag, const AV3ABweConfig *bwe_cfg, uint32_t *bwe_rng_state,
                                 float overlap_mem[AV3A_FRAME_LEN], float out_pcm[AV3A_FRAME_LEN]);

/// Executes `HoaPostSynthesisFilter()` (`GY/T 363—2023` Section 7.13: virtual speaker spherical-harmonic synthesis
/// + residual channel addition). `transport_pcm` holds `num_transport_ch` channels of 1024 samples; `out_hoa_pcm`
/// receives `(hoa_order + 1)^2` ACN channels of 1024 samples.
void av3a_hoa_spatial_decode(const float transport_pcm[][AV3A_FRAME_LEN], int num_transport_ch,
                             const AV3AHoaSideInfo *hoa_side, int hoa_order, float out_hoa_pcm[][AV3A_FRAME_LEN]);

#ifdef __cplusplus
}
#endif

#endif
