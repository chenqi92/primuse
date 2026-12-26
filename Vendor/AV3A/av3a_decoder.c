/*
 * Clean-room GY/T 363—2023 (3D Audio Coding and Rendering / AV3A) top-level frame demuxer,
 * stereo/multichannel/HOA upmixer, and streaming FFI entry points.
 *
 * Based on NRTA broadcast standard GY/T 363—2023 (Sections 7.1–7.7 & Annex A)
 * and GY/T 420—2025 (Section 7.4 & Annex A.4).
 */

#include "av3a_clean_internal.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

#define AV3A_INV_SQRT2 0.70710678118654752440f
#define AV3A_PCM_NORM_16 (1.0f / 32768.0f)

typedef struct {
    bool valid;
    bool is_aasf_raw;
    uint16_t payload_crc;
    int audio_codec_id;
    int nn_type;
    int coding_profile;
    int sample_rate_idx;
    int32_t sample_rate;
    int32_t bit_depth;
    int sound_bed_type;
    int channel_number_index;
    int32_t bed_channels;
    int32_t object_count;
    int32_t hoa_order;
    int32_t total_coded_channels;
    int32_t output_channels;
    int32_t content_type;
    int codec_format;
    int64_t bed_bitrate_bps;
    int64_t obj_bitrate_per_ch_bps;
    int64_t total_bitrate_bps;
    size_t header_bytes;
    size_t total_frame_bits;
    size_t total_frame_bytes;
} AV3AFrameHeader;

struct VEAV3AHandle {
    uint8_t *buf;
    size_t buf_len;
    size_t buf_cap;
    size_t buf_off;

    bool has_stream_cfg;
    AV3AFrameHeader stream_cfg;
    bool aasf_mode;

    int32_t active_sample_rate;
    int32_t active_channels;
    int active_profile;
    int32_t active_hoa_order;

    uint32_t nf_rng;
    uint32_t bwe_rng;
    AV3AMetadataState metadata;
    float overlap_mem[AV3A_MAX_CHANNELS][AV3A_FRAME_LEN];
    float out_interleaved[AV3A_MAX_CHANNELS * AV3A_FRAME_LEN];

    /* Per-frame working scratch (kept in handle to avoid large stack frames on iOS/tvOS audio threads) */
    AV3ACoreChannelSide core_side[AV3A_MAX_CHANNELS];
    AV3AChannelQCSide qc_side[AV3A_MAX_CHANNELS];
    float mdct_spec[AV3A_MAX_CHANNELS][AV3A_FRAME_LEN];
    float pcm_planar[AV3A_MAX_CHANNELS][AV3A_FRAME_LEN];
    float hoa_planar[AV3A_MAX_CHANNELS][AV3A_FRAME_LEN];
};

/* =========================================================================
 * Helper Utilities
 * ========================================================================= */

static int av3a_floor_log2_u32(uint32_t v) {
    int r = 0;
    while (v > 1u) {
        v >>= 1u;
        r++;
    }
    return r;
}

static int av3a_pair_index_bits(int group_chans) {
    int total_pairs = (group_chans * (group_chans - 1)) / 2;
    if (total_pairs <= 1) return 1;
    return av3a_floor_log2_u32((uint32_t)(total_pairs - 1)) + 1;
}

/// Unpacks an upper-triangular pair index (`GY/T 363—2023` Eq. 14–15) into `0 <= *out_c1 < *out_c2 < num_ch`.
static bool av3a_unpack_pair_index(int pair_idx, int num_ch, int *out_c1, int *out_c2) {
    if (pair_idx < 0 || num_ch < 2) return false;
    int acc = 0;
    for (int c1 = 0; c1 < num_ch - 1; c1++) {
        int row_len = (num_ch - 1) - c1;
        if (pair_idx < acc + row_len) {
            *out_c1 = c1;
            *out_c2 = c1 + 1 + (pair_idx - acc);
            return true;
        }
        acc += row_len;
    }
    return false;
}

static inline float av3a_clamp_unit(float x) {
    if (!(x >= -1.0f)) return isfinite(x) ? -1.0f : 0.0f;
    if (x > 1.0f) return 1.0f;
    return x;
}

/* =========================================================================
 * Header Parsing: AATF (Tables A.4 & A.6), AASF (Table A.2), Config Record
 * ========================================================================= */

static bool av3a_finalize_frame_header(AV3AFrameHeader *hdr, size_t header_bits) {
    if (hdr->audio_codec_id != 2) return false;
    if (hdr->nn_type > 1) return false;
    if (hdr->sample_rate <= 0 || hdr->total_bitrate_bps <= 0) return false;

    if (hdr->coding_profile == 0) {
        /* Channel bed / FOA / HOA via channel_number_index (Table A.8) */
        if (hdr->channel_number_index == 0x6) {
            hdr->hoa_order = 1;
            hdr->output_channels = 4;
            hdr->total_coded_channels = 4;
            hdr->content_type = VE_AV3A_CONTENT_HOA;
            hdr->codec_format = AV3A_FORMAT_HOA;
        } else if (hdr->channel_number_index == 0xC) {
            hdr->hoa_order = 2;
            hdr->output_channels = 9;
            hdr->total_coded_channels = 9;
            hdr->content_type = VE_AV3A_CONTENT_HOA;
            hdr->codec_format = AV3A_FORMAT_HOA;
        } else if (hdr->channel_number_index == 0xB) {
            hdr->hoa_order = 3;
            hdr->output_channels = 16;
            hdr->total_coded_channels = 16;
            hdr->content_type = VE_AV3A_CONTENT_HOA;
            hdr->codec_format = AV3A_FORMAT_HOA;
        } else {
            int32_t ch = av3a_table_channel_count(hdr->channel_number_index);
            if (ch <= 0 || ch > AV3A_MAX_CHANNELS) return false;
            hdr->bed_channels = ch;
            hdr->total_coded_channels = ch;
            hdr->output_channels = ch;
            hdr->content_type = VE_AV3A_CONTENT_CHANNEL_BED;
            hdr->codec_format = (ch == 1) ? AV3A_FORMAT_MONO : ((ch == 2) ? AV3A_FORMAT_STEREO : AV3A_FORMAT_MC);
        }
    } else if (hdr->coding_profile == 1) {
        if (hdr->sound_bed_type == 0) {
            if (hdr->object_count <= 0 || hdr->object_count > AV3A_MAX_OBJECTS) return false;
            hdr->channel_number_index = -1;
            hdr->bed_channels = 0;
            hdr->total_coded_channels = hdr->object_count;
            hdr->output_channels = hdr->object_count;
            hdr->content_type = VE_AV3A_CONTENT_OBJECTS;
            hdr->codec_format = (hdr->object_count == 1)
                                    ? AV3A_FORMAT_MONO
                                    : ((hdr->object_count == 2) ? AV3A_FORMAT_STEREO : AV3A_FORMAT_MC);
        } else if (hdr->sound_bed_type == 1) {
            int32_t bed_ch = av3a_table_channel_count(hdr->channel_number_index);
            if (bed_ch <= 0 || hdr->object_count <= 0) return false;
            if (bed_ch + hdr->object_count > AV3A_MAX_CHANNELS || bed_ch + hdr->object_count < 3) return false;
            hdr->bed_channels = bed_ch;
            hdr->total_coded_channels = bed_ch + hdr->object_count;
            hdr->output_channels = hdr->total_coded_channels;
            hdr->content_type = VE_AV3A_CONTENT_BED_AND_OBJECTS;
            hdr->codec_format = AV3A_FORMAT_MC;
        } else {
            return false;
        }
    } else if (hdr->coding_profile == 2) {
        if (hdr->hoa_order < 1 || hdr->hoa_order > 3) return false;
        int32_t acn_ch = (hdr->hoa_order + 1) * (hdr->hoa_order + 1);
        hdr->channel_number_index = -1;
        hdr->output_channels = acn_ch;
        hdr->total_coded_channels = acn_ch;
        hdr->content_type = VE_AV3A_CONTENT_HOA;
        hdr->codec_format = AV3A_FORMAT_HOA;
    } else {
        return false;
    }

    hdr->header_bytes = (header_bits + 7u) / 8u;
    size_t frame_bits = (size_t)((hdr->total_bitrate_bps * (int64_t)AV3A_FRAME_LEN) / (int64_t)hdr->sample_rate);
    if (frame_bits <= hdr->header_bytes * 8u + 16u) return false;
    hdr->total_frame_bits = frame_bits;
    hdr->total_frame_bytes = (frame_bits + 7u) / 8u;
    hdr->valid = true;
    return true;
}

static bool av3a_parse_aatf_header(const uint8_t *data, size_t size, AV3AFrameHeader *out_hdr) {
    if (!data || size < 7 || !out_hdr) return false;
    memset(out_hdr, 0, sizeof(*out_hdr));
    out_hdr->channel_number_index = -1;

    AV3ABitReader br;
    av3a_br_init(&br, data, size);
    uint32_t sync = av3a_br_read(&br, 12);
    if (sync != 0xFFFu) return false;

    out_hdr->audio_codec_id = (int)av3a_br_read(&br, 4);
    (void)av3a_br_read(&br, 1); /* anc_data_index */
    if (out_hdr->audio_codec_id != 2) return false;

    out_hdr->nn_type = (int)av3a_br_read(&br, 3);
    out_hdr->coding_profile = (int)av3a_br_read(&br, 3);
    out_hdr->sample_rate_idx = (int)av3a_br_read(&br, 4);
    if (out_hdr->sample_rate_idx < 0 || out_hdr->sample_rate_idx >= 16) return false;
    out_hdr->sample_rate = g_av3a_sample_rates[out_hdr->sample_rate_idx];

    out_hdr->payload_crc = (uint16_t)(av3a_br_read(&br, 8) << 8);

    int br_idx = 0;
    if (out_hdr->coding_profile == 0) {
        out_hdr->channel_number_index = (int)av3a_br_read(&br, 7);
    } else if (out_hdr->coding_profile == 1) {
        out_hdr->sound_bed_type = (int)av3a_br_read(&br, 2);
        if (out_hdr->sound_bed_type == 0) {
            out_hdr->object_count = (int32_t)av3a_br_read(&br, 7) + 1;
            int obj_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->obj_bitrate_per_ch_bps = av3a_table_obj_bitrate_bps(obj_br_idx);
            out_hdr->total_bitrate_bps = out_hdr->obj_bitrate_per_ch_bps * (int64_t)out_hdr->object_count;
        } else if (out_hdr->sound_bed_type == 1) {
            out_hdr->channel_number_index = (int)av3a_br_read(&br, 7);
            int bed_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->object_count = (int32_t)av3a_br_read(&br, 7) + 1;
            int obj_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->bed_bitrate_bps = av3a_table_bed_bitrate_bps(out_hdr->channel_number_index, bed_br_idx);
            out_hdr->obj_bitrate_per_ch_bps = av3a_table_obj_bitrate_bps(obj_br_idx);
            if (out_hdr->bed_bitrate_bps <= 0 || out_hdr->obj_bitrate_per_ch_bps <= 0) return false;
            out_hdr->total_bitrate_bps =
                out_hdr->bed_bitrate_bps + out_hdr->obj_bitrate_per_ch_bps * (int64_t)out_hdr->object_count;
        } else {
            return false;
        }
    } else if (out_hdr->coding_profile == 2) {
        out_hdr->hoa_order = (int32_t)av3a_br_read(&br, 4) + 1;
    } else {
        return false;
    }

    int res = (int)av3a_br_read(&br, 2);
    out_hdr->bit_depth = (res == 1) ? 16 : ((res == 2) ? 24 : 16);

    if (out_hdr->coding_profile != 1) {
        br_idx = (int)av3a_br_read(&br, 4);
        if (out_hdr->coding_profile == 0) {
            out_hdr->bed_bitrate_bps = av3a_table_bed_bitrate_bps(out_hdr->channel_number_index, br_idx);
            out_hdr->total_bitrate_bps = out_hdr->bed_bitrate_bps;
        } else if (out_hdr->coding_profile == 2) {
            out_hdr->total_bitrate_bps = av3a_table_hoa_bitrate_bps(out_hdr->hoa_order, br_idx);
        }
    }

    out_hdr->payload_crc |= (uint16_t)av3a_br_read(&br, 8);
    av3a_br_align_byte(&br);
    if (br.overflow) return false;

    return av3a_finalize_frame_header(out_hdr, br.bit_pos);
}

bool ve_av3a_probe_aatf(const uint8_t *data, size_t size, VEAV3AFrameInfo *info) {
    AV3AFrameHeader h;
    if (!info || !av3a_parse_aatf_header(data, size, &h)) return false;
    *info = (VEAV3AFrameInfo){
        .sample_rate = h.sample_rate, .bit_depth = h.bit_depth, .channel_count = h.output_channels,
        .channel_number_index = h.channel_number_index, .bed_channels = h.bed_channels,
        .object_count = h.object_count, .hoa_order = h.hoa_order,
        .bitrate_kbps = (int32_t)(h.total_bitrate_bps / 1000),
        .header_bytes = h.header_bytes, .frame_bytes = h.total_frame_bytes
    };
    return true;
}

// The split check word covers the byte-aligned payload, including final padding.
// AATF shifts each new byte into the low end after advancing the polynomial.
static uint16_t av3a_payload_crc(const uint8_t *bytes, size_t count) {
    uint16_t crc = 0xffff;
    for (size_t i = 0; i < count; ++i) {
        for (int bit = 0; bit < 8; ++bit) {
            crc = (uint16_t)((crc << 1) ^ ((crc & 0x8000) ? 0x1021 : 0));
        }
        crc ^= bytes[i];
    }
    return crc;
}

bool ve_av3a_static_anchor(const uint8_t *data, size_t size) {
    AV3AFrameHeader h;
    return av3a_parse_aatf_header(data, size, &h) && h.total_frame_bytes == size &&
        (data[h.header_bytes] & 0x80) != 0 &&
        av3a_payload_crc(data + h.header_bytes, size - h.header_bytes) == h.payload_crc;
}

static bool av3a_parse_aasf_header(const uint8_t *data, size_t size, AV3AFrameHeader *out_hdr,
                                   size_t *out_consumed_bytes) {
    if (!data || size < 14 || !out_hdr) return false;
    if (memcmp(data, "AASF", 4) != 0) return false;

    memset(out_hdr, 0, sizeof(*out_hdr));
    out_hdr->channel_number_index = -1;
    out_hdr->is_aasf_raw = true;

    AV3ABitReader br;
    av3a_br_init(&br, data, size);
    (void)av3a_br_read(&br, 32); /* "AASF" */
    uint32_t hdr_size_field = av3a_br_read(&br, 24);
    (void)av3a_br_read(&br, 32); /* raw_stream_length */

    out_hdr->audio_codec_id = (int)av3a_br_read(&br, 4);
    int res = (int)av3a_br_read(&br, 2);
    out_hdr->bit_depth = (res == 1) ? 16 : ((res == 2) ? 24 : 16);
    if (out_hdr->audio_codec_id != 2) return false;

    out_hdr->nn_type = (int)av3a_br_read(&br, 3);
    out_hdr->coding_profile = (int)av3a_br_read(&br, 3);
    (void)av3a_br_read(&br, 1); /* anc_data_index */

    if (out_hdr->coding_profile == 0) {
        out_hdr->channel_number_index = (int)av3a_br_read(&br, 7);
    } else if (out_hdr->coding_profile == 1) {
        out_hdr->sound_bed_type = (int)av3a_br_read(&br, 2);
        if (out_hdr->sound_bed_type == 0) {
            out_hdr->object_count = (int32_t)av3a_br_read(&br, 7) + 1;
            int obj_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->obj_bitrate_per_ch_bps = av3a_table_obj_bitrate_bps(obj_br_idx);
            if (out_hdr->obj_bitrate_per_ch_bps <= 0) return false;
            out_hdr->total_bitrate_bps = out_hdr->obj_bitrate_per_ch_bps * (int64_t)out_hdr->object_count;
        } else if (out_hdr->sound_bed_type == 1) {
            out_hdr->channel_number_index = (int)av3a_br_read(&br, 7);
            int bed_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->object_count = (int32_t)av3a_br_read(&br, 7) + 1;
            int obj_br_idx = (int)av3a_br_read(&br, 4);
            out_hdr->bed_bitrate_bps = av3a_table_bed_bitrate_bps(out_hdr->channel_number_index, bed_br_idx);
            out_hdr->obj_bitrate_per_ch_bps = av3a_table_obj_bitrate_bps(obj_br_idx);
            if (out_hdr->bed_bitrate_bps <= 0 || out_hdr->obj_bitrate_per_ch_bps <= 0) return false;
            out_hdr->total_bitrate_bps =
                out_hdr->bed_bitrate_bps + out_hdr->obj_bitrate_per_ch_bps * (int64_t)out_hdr->object_count;
        } else {
            return false;
        }
    } else if (out_hdr->coding_profile == 2) {
        out_hdr->hoa_order = (int32_t)av3a_br_read(&br, 4) + 1;
    } else {
        return false;
    }

    out_hdr->sample_rate_idx = (int)av3a_br_read(&br, 4);
    if (out_hdr->sample_rate_idx < 0 || out_hdr->sample_rate_idx >= 16) return false;
    out_hdr->sample_rate = g_av3a_sample_rates[out_hdr->sample_rate_idx];
    if (out_hdr->sample_rate <= 0) return false;

    if (out_hdr->coding_profile != 1) {
        int br_idx = (int)av3a_br_read(&br, 4);
        if (out_hdr->coding_profile == 0) {
            out_hdr->bed_bitrate_bps = av3a_table_bed_bitrate_bps(out_hdr->channel_number_index, br_idx);
            if (out_hdr->bed_bitrate_bps <= 0) return false;
            out_hdr->total_bitrate_bps = out_hdr->bed_bitrate_bps;
        } else if (out_hdr->coding_profile == 2) {
            out_hdr->total_bitrate_bps = av3a_table_hoa_bitrate_bps(out_hdr->hoa_order, br_idx);
            if (out_hdr->total_bitrate_bps <= 0) return false;
        }
    }
    av3a_br_align_byte(&br);
    if (br.overflow) return false;

    size_t parsed_bytes = br.bit_pos / 8u;
    size_t consumed = (hdr_size_field >= parsed_bytes && hdr_size_field <= size) ? (size_t)hdr_size_field : parsed_bytes;
    if (!av3a_finalize_frame_header(out_hdr, 0)) return false;
    if (out_consumed_bytes) *out_consumed_bytes = consumed;
    return true;
}

bool ve_av3a_probe_aasf(const uint8_t *data, size_t size, VEAV3AFrameInfo *info) {
    AV3AFrameHeader h;
    size_t consumed = 0;
    if (!info || !av3a_parse_aasf_header(data, size, &h, &consumed)) return false;
    *info = (VEAV3AFrameInfo){
        .sample_rate = h.sample_rate, .bit_depth = h.bit_depth, .channel_count = h.output_channels,
        .channel_number_index = h.channel_number_index, .bed_channels = h.bed_channels,
        .object_count = h.object_count, .hoa_order = h.hoa_order,
        .bitrate_kbps = (int32_t)(h.total_bitrate_bps / 1000),
        .header_bytes = consumed, .frame_bytes = h.total_frame_bytes
    };
    return true;
}

/* =========================================================================
 * Section 7.7: HOA Channel Grouping Table Lookup (Tables 23–25)
 * ========================================================================= */

static bool av3a_lookup_hoa_groups(int hoa_order, int64_t bitrate_bps, int *out_num_groups, int out_group_chans[2]) {
    int kbps = (int)(bitrate_bps / 1000);
    if (hoa_order == 1) {
        *out_num_groups = 1;
        out_group_chans[0] = 4;
        out_group_chans[1] = 0;
        return true;
    }
    if (hoa_order == 2) {
        *out_num_groups = 1;
        out_group_chans[0] = 9;
        out_group_chans[1] = 0;
        return true;
    }
    if (hoa_order == 3) {
        if (kbps >= 896) {
            *out_num_groups = 1;
            out_group_chans[0] = 16;
            out_group_chans[1] = 0;
            return true;
        }
        *out_num_groups = 2;
        out_group_chans[0] = 2;
        if (kbps <= 256) {
            out_group_chans[1] = 6;
        } else if (kbps <= 320) {
            out_group_chans[1] = 7;
        } else if (kbps <= 384) {
            out_group_chans[1] = 9;
        } else if (kbps <= 512) {
            out_group_chans[1] = 10;
        } else {
            out_group_chans[1] = 12;
        }
        return true;
    }
    return false;
}

/* HOA 22-subband partition for subband M/S upmix (GY/T 363—2023 Section 7.7.2 N_SFB_HOA_LBR = 22) */
static const uint16_t kAV3AHoaSubbandBounds[AV3A_HOA_SUBBANDS + 1] = {
    0, 8, 16, 24, 32, 44, 56, 68, 80, 96, 112, 132, 156, 184, 216, 256, 304, 360, 432, 520, 640, 800, 1024
};

/* =========================================================================
 * Section 7.2, 7.5, 7.6, 7.7: Mode Decoders
 * ========================================================================= */

static int av3a_decode_mono(VEAV3AHandle *h, AV3ABitReader *br, const AV3AFrameHeader *hdr) {
    int lsf_lbr = (hdr->total_bitrate_bps <= 32000) ? 1 : 0;
    AV3ABweConfig bwe_cfg;
    av3a_get_bwe_config(AV3A_FORMAT_MONO, 0, 0, 1, 0, hdr->total_bitrate_bps, &bwe_cfg);

    if (av3a_decode_core_side_bits(br, lsf_lbr, &bwe_cfg, &h->core_side[0]) < 0) return -1;
    if (av3a_decode_group_bits(br, &h->core_side[0]) < 0) return -1;

    size_t qc_hdr_bits = 16u + 3u * (size_t)h->core_side[0].num_groups;
    if (br->bit_pos + qc_hdr_bits > hdr->total_frame_bits) return -1;
    size_t avail_bytes = (hdr->total_frame_bits - br->bit_pos - qc_hdr_bits) / 8u;
    if (avail_bytes > 4096u) return -1;

    if (av3a_decode_qc_bits(br, hdr->nn_type, h->core_side[0].num_groups, (uint16_t)avail_bytes, &h->qc_side[0]) < 0) {
        return -1;
    }

    int lines_nz = bwe_cfg.present ? bwe_cfg.sfb_table[0] : AV3A_FRAME_LEN;
    if (av3a_inverse_qc_channel(&h->qc_side[0], hdr->nn_type, h->core_side[0].transform_type,
                                h->core_side[0].num_groups, h->core_side[0].group_indicator, lines_nz, &h->nf_rng,
                                h->mdct_spec[0]) < 0) {
        return -1;
    }

    av3a_post_synthesis_channel(h->mdct_spec[0], &h->core_side[0], hdr->sample_rate, lsf_lbr, &bwe_cfg, &h->bwe_rng,
                                h->overlap_mem[0], h->pcm_planar[0]);
    return 0;
}

static int av3a_decode_stereo(VEAV3AHandle *h, AV3ABitReader *br, const AV3AFrameHeader *hdr) {
    int lsf_lbr = (hdr->total_bitrate_bps / 2 <= 32000) ? 1 : 0;
    int use_mcr = (hdr->total_bitrate_bps <= 32000) ? 1 : 0;
    AV3ABweConfig bwe_cfg;
    av3a_get_bwe_config(AV3A_FORMAT_STEREO, 0, 0, 2, 0, hdr->total_bitrate_bps, &bwe_cfg);

    for (int ch = 0; ch < 2; ch++) {
        if (av3a_decode_core_side_bits(br, lsf_lbr, &bwe_cfg, &h->core_side[ch]) < 0) return -1;
    }
    for (int ch = 0; ch < 2; ch++) {
        if (av3a_decode_group_bits(br, &h->core_side[ch]) < 0) return -1;
    }

    uint32_t is_ms = 0;
    uint32_t ild_q_idx = 8;
    uint32_t bits_ratio = 4;
    if (use_mcr == 0) {
        is_ms = av3a_br_read(br, 1);
        if (is_ms == 1) {
            ild_q_idx = av3a_br_read(br, 4);
        }
        bits_ratio = av3a_br_read(br, 3);
    } else {
        /* Section 7.5.1 Table 18: MCR angle VQ indices (6 subvectors * 2 parities) */
        int is_short = (h->core_side[0].transform_type == AV3A_WIN_SHORT) ? 1 : 0;
        int vq_bits = is_short ? 8 : 9;
        for (int i = 0; i < 6; i++) {
            (void)av3a_br_read(br, vq_bits);
            (void)av3a_br_read(br, vq_bits);
        }
    }
    if (br->overflow) return -1;

    int coded_ch = (use_mcr == 1) ? 1 : 2;
    size_t qc_hdr_bits = 0;
    for (int ch = 0; ch < coded_ch; ch++) {
        qc_hdr_bits += 16u + 3u * (size_t)h->core_side[ch].num_groups;
    }
    if (br->bit_pos + qc_hdr_bits > hdr->total_frame_bits) return -1;
    size_t avail_bytes = (hdr->total_frame_bits - br->bit_pos - qc_hdr_bits) / 8u;

    uint16_t ch_bytes[2] = {0, 0};
    if (use_mcr == 1) {
        if (avail_bytes > 4096u) return -1;
        ch_bytes[0] = (uint16_t)avail_bytes;
    } else {
        /* Section 7.5.3.4 Eq. (6)–(7) */
        size_t b0 = (size_t)bits_ratio * (avail_bytes / 8u);
        if (b0 > avail_bytes) b0 = avail_bytes;
        size_t b1 = avail_bytes - b0;
        if (b0 > 4096u || b1 > 4096u) return -1;
        ch_bytes[0] = (uint16_t)b0;
        ch_bytes[1] = (uint16_t)b1;
    }

    int lines_nz = bwe_cfg.present ? bwe_cfg.sfb_table[0] : AV3A_FRAME_LEN;
    for (int ch = 0; ch < coded_ch; ch++) {
        if (av3a_decode_qc_bits(br, hdr->nn_type, h->core_side[ch].num_groups, ch_bytes[ch], &h->qc_side[ch]) < 0) {
            return -1;
        }
        if (av3a_inverse_qc_channel(&h->qc_side[ch], hdr->nn_type, h->core_side[ch].transform_type,
                                    h->core_side[ch].num_groups, h->core_side[ch].group_indicator, lines_nz,
                                    &h->nf_rng, h->mdct_spec[ch]) < 0) {
            return -1;
        }
    }

    if (use_mcr == 1) {
        memcpy(h->mdct_spec[1], h->mdct_spec[0], sizeof(h->mdct_spec[0]));
    } else if (is_ms == 1) {
        /* Section 7.5.3.5 Eq. (8)–(10) */
        for (int k = 0; k < AV3A_FRAME_LEN; k++) {
            float m = h->mdct_spec[0][k];
            float s = h->mdct_spec[1][k];
            h->mdct_spec[0][k] = AV3A_INV_SQRT2 * (m + s);
            h->mdct_spec[1][k] = AV3A_INV_SQRT2 * (m - s);
        }
        if (ild_q_idx > 0 && ild_q_idx < 16) {
            float level_ratio = 16.0f / (float)ild_q_idx - 1.0f;
            if (level_ratio > 1.0f) {
                for (int k = 0; k < AV3A_FRAME_LEN; k++) h->mdct_spec[1][k] *= level_ratio;
            } else if (level_ratio > 0.0f) {
                float inv = 1.0f / level_ratio;
                for (int k = 0; k < AV3A_FRAME_LEN; k++) h->mdct_spec[0][k] *= inv;
            }
        }
    }

    for (int ch = 0; ch < 2; ch++) {
        av3a_post_synthesis_channel(h->mdct_spec[ch], &h->core_side[ch], hdr->sample_rate, lsf_lbr, &bwe_cfg,
                                    &h->bwe_rng, h->overlap_mem[ch], h->pcm_planar[ch]);
    }
    return 0;
}

static int av3a_decode_multichannel(VEAV3AHandle *h, AV3ABitReader *br, const AV3AFrameHeader *hdr,
                                    int pair_channels) {
    int total_ch = hdr->total_coded_channels;
    if (total_ch < 3 || total_ch > AV3A_MAX_CHANNELS) return -1;

    int lfe_idx = (hdr->bed_channels > 0) ? av3a_table_lfe_channel_index(hdr->channel_number_index) : -1;
    int has_lfe = (lfe_idx >= 0 && lfe_idx < total_ch) ? 1 : 0;
    int couple_ch_num = total_ch - has_lfe;
    if (couple_ch_num < 2) return -1;

    int lsf_lbr = (hdr->total_bitrate_bps / total_ch <= 32000) ? 1 : 0;
    AV3ABweConfig bwe_cfg;
    av3a_get_bwe_config(AV3A_FORMAT_MC, 0, 0, total_ch, has_lfe, hdr->total_bitrate_bps, &bwe_cfg);

    for (int ch = 0; ch < total_ch; ch++) {
        if (av3a_decode_core_side_bits(br, lsf_lbr, &bwe_cfg, &h->core_side[ch]) < 0) return -1;
    }
    for (int ch = 0; ch < total_ch; ch++) {
        if (av3a_decode_group_bits(br, &h->core_side[ch]) < 0) return -1;
    }

    /* Section 7.6.1 Table 21: DecodeMcSideBits() */
    uint8_t sil_flag[AV3A_MAX_CHANNELS] = {0};
    uint32_t has_sil = av3a_br_read(br, 1);
    if (has_sil == 1u) {
        for (int i = 0; i < couple_ch_num; i++) {
            sil_flag[i] = (uint8_t)av3a_br_read(br, 1);
        }
    }

    int pair_cnt = (int)av3a_br_read(br, 4);
    if (pair_cnt > couple_ch_num / 2 || pair_cnt > 16) return -1;
    int pair_bits = av3a_pair_index_bits(pair_channels);

    int pair_c1[16] = {0};
    int pair_c2[16] = {0};
    uint8_t pair_ild1[16] = {0};
    uint8_t pair_ild2[16] = {0};
    for (int p = 0; p < pair_cnt; p++) {
        int pidx = (int)av3a_br_read(br, pair_bits);
        int c1 = 0, c2 = 0;
        if (!av3a_unpack_pair_index(pidx, pair_channels, &c1, &c2) || c2 >= couple_ch_num) return -1;
        pair_c1[p] = c1;
        pair_c2[p] = c2;
        pair_ild1[p] = (uint8_t)av3a_br_read(br, 5);
        pair_ild2[p] = (uint8_t)av3a_br_read(br, 5);
    }

    uint8_t ch_bit_ratios[AV3A_MAX_CHANNELS] = {0};
    for (int i = 0; i < couple_ch_num; i++) {
        if (sil_flag[i] == 0) {
            ch_bit_ratios[i] = (uint8_t)av3a_br_read(br, 6);
        }
    }
    if (br->overflow) return -1;

    /* Section 7.6.3.2: McBitsAllocation() */
    size_t qc_hdr_bits = 0;
    for (int ch = 0; ch < total_ch; ch++) {
        qc_hdr_bits += 16u + 3u * (size_t)h->core_side[ch].num_groups;
    }
    if (br->bit_pos + qc_hdr_bits > hdr->total_frame_bits) return -1;
    int32_t avail_bytes = (int32_t)((hdr->total_frame_bits - br->bit_pos - qc_hdr_bits) / 8u);

    uint16_t ch_bytes[AV3A_MAX_CHANNELS] = {0};
    if (has_lfe) {
        int64_t cpe_rate_bps = (hdr->total_bitrate_bps * 2) / couple_ch_num;
        int32_t lfe_bytes = (cpe_rate_bps < 64000) ? 10 : ((cpe_rate_bps < 96000) ? 15 : 20);
        if (avail_bytes < lfe_bytes) return -1;
        ch_bytes[lfe_idx] = (uint16_t)lfe_bytes;
        avail_bytes -= lfe_bytes;
    }

    // The 6-bit ratios are quantized independently. Their sum can exceed 64, so both
    // corrections in 7.6.3.2 must stay signed until the byte budget balances.
    int32_t allocation[AV3A_MAX_CHANNELS] = {0};
    int largest = -1;
    avail_bytes -= 8 * couple_ch_num;
    if (avail_bytes < 0) return -1;
    int32_t remaining = avail_bytes;
    for (int pass = 0; pass < 2; pass++) {
        int32_t budget = remaining;
        for (int i = 0; i < couple_ch_num; i++) {
            if (sil_flag[i]) continue;
            if (largest < 0 || ch_bit_ratios[i] > ch_bit_ratios[largest]) largest = i;
            int32_t share = (budget * ch_bit_ratios[i]) / 64;
            allocation[i] += share;
            remaining -= share;
        }
    }
    if (largest < 0) largest = 0;
    allocation[largest] += remaining;

    // The channel limit is 256 kbit/s. A second channel may cross it on redistribution.
    const int32_t limit = 256000 * AV3A_FRAME_LEN / (8 * hdr->sample_rate) - 8;
    int32_t rounding = 0;
    for (int pass = 0; pass < couple_ch_num; pass++) {
        int source = -1;
        for (int i = 0; i < couple_ch_num; i++) {
            if (allocation[i] > limit) {
                source = i;
                break;
            }
        }
        if (source < 0) break;
        int32_t excess = allocation[source] - limit;
        allocation[source] = limit;
        int weight = 0;
        for (int i = 0; i < couple_ch_num; i++) {
            if (allocation[i] != limit) weight += ch_bit_ratios[i];
        }
        int32_t rest = excess;
        for (int i = 0; weight && i < couple_ch_num; i++) {
            if (allocation[i] == limit) continue;
            int32_t share = excess * ch_bit_ratios[i] / weight;
            allocation[i] += share;
            rest -= share;
        }
        if (allocation[largest] == limit) rounding += rest;
        else allocation[largest] += rest;
    }
    allocation[largest] += rounding;
    for (int i = 0; i < couple_ch_num; i++) {
        int real_ch = (has_lfe && i >= lfe_idx) ? i + 1 : i;
        if (allocation[i] < 0 || allocation[i] > 4088) return -1;
        ch_bytes[real_ch] = (uint16_t)(8 + allocation[i]);
    }

    int lines_nz = bwe_cfg.present ? bwe_cfg.sfb_table[0] : AV3A_FRAME_LEN;
    for (int ch = 0; ch < total_ch; ch++) {
        if (ch_bytes[ch] > 4096u) return -1;
        if (av3a_decode_qc_bits(br, hdr->nn_type, h->core_side[ch].num_groups, ch_bytes[ch], &h->qc_side[ch]) < 0) {
            return -1;
        }
        if (av3a_inverse_qc_channel(&h->qc_side[ch], hdr->nn_type, h->core_side[ch].transform_type,
                                    h->core_side[ch].num_groups, h->core_side[ch].group_indicator, lines_nz,
                                    &h->nf_rng, h->mdct_spec[ch]) < 0) {
            return -1;
        }
    }

    /* Section 7.6.3.3: Avs3McacDec() M/S pair uncoupling & mcILD scaling */
    for (int p = 0; p < pair_cnt; p++) {
        int ch1 = (has_lfe && pair_c1[p] >= lfe_idx) ? (pair_c1[p] + 1) : pair_c1[p];
        int ch2 = (has_lfe && pair_c2[p] >= lfe_idx) ? (pair_c2[p] + 1) : pair_c2[p];
        float f1 = g_av3a_mc_ild_cb[pair_ild1[p] & 31u];
        float f2 = g_av3a_mc_ild_cb[pair_ild2[p] & 31u];
        for (int k = 0; k < AV3A_FRAME_LEN; k++) {
            float m = h->mdct_spec[ch1][k];
            float s = h->mdct_spec[ch2][k];
            h->mdct_spec[ch1][k] = AV3A_INV_SQRT2 * (m + s) * f1;
            h->mdct_spec[ch2][k] = AV3A_INV_SQRT2 * (m - s) * f2;
        }
    }

    for (int ch = 0; ch < total_ch; ch++) {
        av3a_post_synthesis_channel(h->mdct_spec[ch], &h->core_side[ch], hdr->sample_rate, lsf_lbr, &bwe_cfg,
                                    &h->bwe_rng, h->overlap_mem[ch], h->pcm_planar[ch]);
    }
    return 0;
}

static int av3a_decode_hoa(VEAV3AHandle *h, AV3ABitReader *br, const AV3AFrameHeader *hdr) {
    AV3AHoaSideInfo hoa_side;
    memset(&hoa_side, 0, sizeof(hoa_side));

    if (!av3a_lookup_hoa_groups(hdr->hoa_order, hdr->total_bitrate_bps, &hoa_side.num_groups, hoa_side.group_chans)) {
        return -1;
    }
    int num_transport = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) num_transport += hoa_side.group_chans[g];
    if (num_transport <= 0 || num_transport > AV3A_MAX_CHANNELS) return -1;

    int lsf_lbr = (hdr->total_bitrate_bps / num_transport <= 32000) ? 1 : 0;
    AV3ABweConfig bwe_cfg_group[2];
    for (int g = 0; g < hoa_side.num_groups; g++) {
        int is_res = (hoa_side.num_groups == 2 && g == 1) ? 1 : 0;
        av3a_get_bwe_config(AV3A_FORMAT_HOA, hdr->hoa_order, is_res, num_transport, 0, hdr->total_bitrate_bps,
                            &bwe_cfg_group[g]);
    }

    int ch_cursor = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        for (int c = 0; c < hoa_side.group_chans[g]; c++) {
            if (av3a_decode_core_side_bits(br, lsf_lbr, &bwe_cfg_group[g], &h->core_side[ch_cursor++]) < 0) return -1;
        }
    }
    for (int ch = 0; ch < num_transport; ch++) {
        if (av3a_decode_group_bits(br, &h->core_side[ch]) < 0) return -1;
    }

    /* Section 7.7.1 Table 22: DecodeHoaSideBits() */
    hoa_side.scene_type = (uint8_t)av3a_br_read(br, 4);
    hoa_side.spatial_analysis = (uint8_t)av3a_br_read(br, 1);
    if (hoa_side.spatial_analysis == 1u) {
        hoa_side.num_vl = (uint8_t)av3a_br_read(br, 4);
        if (hoa_side.num_vl > 16 || hoa_side.num_vl > num_transport) return -1;
        for (int i = 0; i < (int)hoa_side.num_vl; i++) {
            hoa_side.basis_idx[i] = (uint16_t)av3a_br_read(br, 12);
        }
    }

    for (int g = 0; g < hoa_side.num_groups; g++) {
        int g_chans = hoa_side.group_chans[g];
        hoa_side.pair_cnt[g] = (uint8_t)av3a_br_read(br, 4);
        if (hoa_side.pair_cnt[g] > g_chans / 2 || hoa_side.pair_cnt[g] > 16) return -1;
        if (hoa_side.pair_cnt[g] > 0) {
            int pbits = av3a_pair_index_bits(g_chans);
            for (int p = 0; p < (int)hoa_side.pair_cnt[g]; p++) {
                hoa_side.pair_ch_idx[g][p] = (uint16_t)av3a_br_read(br, pbits);
                hoa_side.dmx_mode[g][p] = (uint8_t)av3a_br_read(br, 1);
                if (hoa_side.dmx_mode[g][p] == 1u) {
                    for (int sfb = 0; sfb < AV3A_HOA_SUBBANDS - 1; sfb++) {
                        hoa_side.sfb_mask[g][p][sfb] = (uint8_t)av3a_br_read(br, 1);
                    }
                    hoa_side.sfb_mask[g][p][AV3A_HOA_SUBBANDS - 1] = 0;
                } else {
                    for (int sfb = 0; sfb < AV3A_HOA_SUBBANDS; sfb++) {
                        hoa_side.sfb_mask[g][p][sfb] = 1u;
                    }
                }
            }
            for (int c = 0; c < g_chans; c++) {
                hoa_side.group_ild[g][c] = (uint8_t)av3a_br_read(br, 5);
            }
        }
        hoa_side.group_bits_ratio[g] = (uint8_t)av3a_br_read(br, 4);
        for (int c = 0; c < g_chans; c++) {
            hoa_side.ch_bits_ratio[g][c] = (uint8_t)av3a_br_read(br, 4);
        }
    }
    if (br->overflow) return -1;

    /* Section 7.7.3.2 Eq. (12)–(13): HoaSplitBytesGroup() */
    size_t qc_hdr_bits = 0;
    for (int ch = 0; ch < num_transport; ch++) {
        qc_hdr_bits += 16u + 3u * (size_t)h->core_side[ch].num_groups;
    }
    if (br->bit_pos + qc_hdr_bits > hdr->total_frame_bits) return -1;
    int32_t avail_bytes = (int32_t)((hdr->total_frame_bits - br->bit_pos - qc_hdr_bits) / 8u);
    if (avail_bytes < num_transport * 8) return -1;

    uint16_t ch_bytes[AV3A_MAX_CHANNELS] = {0};
    int g_ratio_sum = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        g_ratio_sum += (int)hoa_side.group_bits_ratio[g];
    }
    if (g_ratio_sum <= 0) g_ratio_sum = 1;

    int32_t group_bytes[2] = {0, 0};
    int32_t g_rem = avail_bytes;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        group_bytes[g] = (g == hoa_side.num_groups - 1)
                             ? g_rem
                             : (avail_bytes * (int32_t)hoa_side.group_bits_ratio[g]) / g_ratio_sum;
        g_rem -= group_bytes[g];
    }

    ch_cursor = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        int g_chans = hoa_side.group_chans[g];
        int c_ratio_sum = 0;
        int max_c = 0;
        for (int c = 0; c < g_chans; c++) {
            c_ratio_sum += (int)hoa_side.ch_bits_ratio[g][c];
            if (hoa_side.ch_bits_ratio[g][c] > hoa_side.ch_bits_ratio[g][max_c]) max_c = c;
        }
        if (c_ratio_sum <= 0) c_ratio_sum = g_chans;
        int32_t c_rem = group_bytes[g];
        for (int c = 0; c < g_chans; c++) {
            int w = (int)hoa_side.ch_bits_ratio[g][c];
            int32_t cb = (hoa_side.ch_bits_ratio[g][max_c] == 0) ? (group_bytes[g] / g_chans)
                                                                 : ((group_bytes[g] * w) / c_ratio_sum);
            ch_bytes[ch_cursor + c] = (uint16_t)cb;
            c_rem -= cb;
        }
        if (c_rem > 0) ch_bytes[ch_cursor + max_c] = (uint16_t)(ch_bytes[ch_cursor + max_c] + c_rem);
        ch_cursor += g_chans;
    }

    ch_cursor = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        int lines_nz = bwe_cfg_group[g].present ? bwe_cfg_group[g].sfb_table[0] : AV3A_FRAME_LEN;
        for (int c = 0; c < hoa_side.group_chans[g]; c++) {
            int ch = ch_cursor + c;
            if (ch_bytes[ch] > 4096u) return -1;
            if (av3a_decode_qc_bits(br, hdr->nn_type, h->core_side[ch].num_groups, ch_bytes[ch], &h->qc_side[ch]) < 0) {
                return -1;
            }
            if (av3a_inverse_qc_channel(&h->qc_side[ch], hdr->nn_type, h->core_side[ch].transform_type,
                                        h->core_side[ch].num_groups, h->core_side[ch].group_indicator, lines_nz,
                                        &h->nf_rng, h->mdct_spec[ch]) < 0) {
                return -1;
            }
        }
        ch_cursor += hoa_side.group_chans[g];
    }

    /* Section 7.7.3.3 Eq. (14)–(17): Avs3HoaInverseDMX() */
    ch_cursor = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        int g_chans = hoa_side.group_chans[g];
        if (hoa_side.pair_cnt[g] > 0) {
            for (int p = 0; p < (int)hoa_side.pair_cnt[g]; p++) {
                int c1 = 0, c2 = 0;
                if (!av3a_unpack_pair_index((int)hoa_side.pair_ch_idx[g][p], g_chans, &c1, &c2)) return -1;
                int ch1 = ch_cursor + c1;
                int ch2 = ch_cursor + c2;
                for (int sfb = 0; sfb < AV3A_HOA_SUBBANDS; sfb++) {
                    if (hoa_side.sfb_mask[g][p][sfb] == 0) continue;
                    int start = (int)kAV3AHoaSubbandBounds[sfb];
                    int end = (int)kAV3AHoaSubbandBounds[sfb + 1];
                    for (int k = start; k < end; k++) {
                        float y1 = h->mdct_spec[ch1][k];
                        float y2 = h->mdct_spec[ch2][k];
                        h->mdct_spec[ch1][k] = AV3A_INV_SQRT2 * (y1 + y2);
                        h->mdct_spec[ch2][k] = AV3A_INV_SQRT2 * (y1 - y2);
                    }
                }
            }
            for (int c = 0; c < g_chans; c++) {
                float factor = g_av3a_mc_ild_cb[hoa_side.group_ild[g][c] & 31u];
                int ch = ch_cursor + c;
                for (int k = 0; k < AV3A_FRAME_LEN; k++) h->mdct_spec[ch][k] *= factor;
            }
        }
        ch_cursor += g_chans;
    }

    ch_cursor = 0;
    for (int g = 0; g < hoa_side.num_groups; g++) {
        for (int c = 0; c < hoa_side.group_chans[g]; c++) {
            int ch = ch_cursor + c;
            av3a_post_synthesis_channel(h->mdct_spec[ch], &h->core_side[ch], hdr->sample_rate, lsf_lbr,
                                        &bwe_cfg_group[g], &h->bwe_rng, h->overlap_mem[ch], h->pcm_planar[ch]);
        }
        ch_cursor += hoa_side.group_chans[g];
    }

    /* Section 7.13: HoaPostSynthesisFilter() (Table 47 basis carries N3D sqrt(2l+1) weighting) */
    if (hoa_side.spatial_analysis == 1u && !h->metadata.has_static) {
        h->metadata.hoa_normalization = 1;
    }
    av3a_hoa_spatial_decode((const float (*)[AV3A_FRAME_LEN])h->pcm_planar, num_transport, &hoa_side, hdr->hoa_order,
                            h->hoa_planar);
    int out_ch = hdr->output_channels;
    for (int ch = 0; ch < out_ch; ch++) {
        memcpy(h->pcm_planar[ch], h->hoa_planar[ch], sizeof(float) * AV3A_FRAME_LEN);
    }
    return 0;
}

static int av3a_decode_one_frame(VEAV3AHandle *h, const uint8_t *frame_data, const AV3AFrameHeader *hdr,
                                 VEAV3ADecodedFrame *out_frame) {
    if (h->active_sample_rate != hdr->sample_rate || h->active_channels != hdr->output_channels ||
        h->active_profile != hdr->coding_profile || h->active_hoa_order != hdr->hoa_order) {
        memset(h->overlap_mem, 0, sizeof(h->overlap_mem));
        av3a_metadata_reset(&h->metadata);
        h->active_sample_rate = hdr->sample_rate;
        h->active_channels = hdr->output_channels;
        h->active_profile = hdr->coding_profile;
        h->active_hoa_order = hdr->hoa_order;
    }

    AV3ABitReader br;
    av3a_br_init_bits(&br, frame_data, hdr->header_bytes * 8u, hdr->total_frame_bits);

    if (av3a_decode_metadata(&br, hdr->object_count, &h->metadata) < 0) {
        return -1;
    }

    int rc = -1;
    switch (hdr->codec_format) {
    case AV3A_FORMAT_MONO:
        rc = av3a_decode_mono(h, &br, hdr);
        break;
    case AV3A_FORMAT_STEREO:
        rc = av3a_decode_stereo(h, &br, hdr);
        break;
    case AV3A_FORMAT_MC: {
        // Broadcast encoders can reserve an index row for LFE. Table 21 also allows
        // a compact table without LFE (six bits instead of seven for 7.1.4).
        int channels = hdr->total_coded_channels;
        AV3ABitReader start = br;
        uint32_t rng = h->nf_rng;
        rc = av3a_decode_multichannel(h, &br, hdr, channels);
        if (rc < 0 && hdr->bed_channels > 0 && av3a_table_lfe_channel_index(hdr->channel_number_index) >= 0) {
            // Overlap and BWE state are only committed after all channels decoded.
            br = start;
            h->nf_rng = rng;
            rc = av3a_decode_multichannel(h, &br, hdr, channels - 1);
        }
        break;
    }
    case AV3A_FORMAT_HOA:
        rc = av3a_decode_hoa(h, &br, hdr);
        break;
    default:
        return -1;
    }
    if (rc < 0) return -1;

    int32_t out_ch = hdr->output_channels;
    float *dst = h->out_interleaved;
    for (int s = 0; s < AV3A_FRAME_LEN; s++) {
        for (int ch = 0; ch < out_ch; ch++) {
            dst[s * out_ch + ch] = av3a_clamp_unit(h->pcm_planar[ch][s] * AV3A_PCM_NORM_16);
        }
    }

    memset(out_frame, 0, sizeof(*out_frame));
    out_frame->pcm_interleaved = h->out_interleaved;
    out_frame->frame_count = AV3A_FRAME_LEN;
    out_frame->channel_count = out_ch;
    out_frame->sample_rate = hdr->sample_rate;
    out_frame->bit_depth = hdr->bit_depth;
    out_frame->content_type = hdr->content_type;
    out_frame->channel_number_index = hdr->channel_number_index;
    out_frame->bed_channels = hdr->bed_channels;
    out_frame->object_count = hdr->object_count;
    out_frame->hoa_order = hdr->hoa_order;
    out_frame->hoa_normalization = h->metadata.hoa_normalization;
    out_frame->has_static_metadata = h->metadata.has_static;
    out_frame->has_dynamic_metadata = h->metadata.has_dynamic;

    int meta_objs = hdr->object_count < AV3A_MAX_OBJECTS ? hdr->object_count : AV3A_MAX_OBJECTS;
    for (int o = 0; o < meta_objs; o++) {
        out_frame->objects[o] = h->metadata.objects[o];
    }
    return 0;
}

/* =========================================================================
 * Public FFI API (<av3a/av3a_ffi.h>)
 * ========================================================================= */

const char *ve_av3a_library_version(void) {
    return "av3a-cleanroom-gyt363-1.1";
}

VEAV3AHandle *ve_av3a_decoder_new(const uint8_t *extradata, size_t extradata_size) {
    VEAV3AHandle *h = (VEAV3AHandle *)calloc(1, sizeof(VEAV3AHandle));
    if (!h) return NULL;
    h->nf_rng = 0x9E3779B9u;
    h->bwe_rng = 0x243F6A88u;
    av3a_metadata_reset(&h->metadata);

    if (extradata && extradata_size >= 14 && memcmp(extradata, "AASF", 4) == 0) {
        size_t consumed = 0;
        if (av3a_parse_aasf_header(extradata, extradata_size, &h->stream_cfg, &consumed)) {
            h->has_stream_cfg = true;
            h->aasf_mode = true;
        }
    }
    return h;
}

void ve_av3a_decoder_free(VEAV3AHandle *handle) {
    if (!handle) return;
    free(handle->buf);
    free(handle);
}

void ve_av3a_decoder_reset(VEAV3AHandle *handle) {
    if (!handle) return;
    handle->buf_len = 0;
    handle->buf_off = 0;
    handle->nf_rng = 0x9E3779B9u;
    handle->bwe_rng = 0x243F6A88u;
    memset(handle->overlap_mem, 0, sizeof(handle->overlap_mem));
    av3a_metadata_reset(&handle->metadata);
}

static void av3a_compact_buffer(VEAV3AHandle *h) {
    if (h->buf_off == 0) return;
    size_t rem = h->buf_len - h->buf_off;
    if (rem > 0) memmove(h->buf, h->buf + h->buf_off, rem);
    h->buf_len = rem;
    h->buf_off = 0;
}

int32_t ve_av3a_decoder_push(VEAV3AHandle *handle, const uint8_t *data, size_t size) {
    if (!handle) return -1;
    if (size == 0) return 0;
    if (!data || size > 16u * 1024u * 1024u) return -1;

    if (handle->buf_off >= 16384u) {
        av3a_compact_buffer(handle);
    }
    if (handle->buf_len + size > handle->buf_cap) {
        av3a_compact_buffer(handle);
        size_t needed = handle->buf_len + size;
        size_t new_cap = handle->buf_cap > 0 ? handle->buf_cap * 2u : 16384u;
        while (new_cap < needed) new_cap *= 2u;
        if (new_cap > (16u * 1024u * 1024u)) return -1;
        uint8_t *nb = (uint8_t *)realloc(handle->buf, new_cap);
        if (!nb) return -1;
        handle->buf = nb;
        handle->buf_cap = new_cap;
    }
    memcpy(handle->buf + handle->buf_len, data, size);
    handle->buf_len += size;
    return 0;
}

int32_t ve_av3a_decoder_pop(VEAV3AHandle *handle, VEAV3ADecodedFrame *out_frame) {
    if (!handle || !out_frame) return -1;

    while (handle->buf_off < handle->buf_len) {
        const uint8_t *cur = handle->buf + handle->buf_off;
        size_t avail = handle->buf_len - handle->buf_off;

        /* 1. Check for AASF stream header at start of stream */
        if (!handle->aasf_mode && memcmp(cur, "AASF", avail < 4 ? avail : 4) == 0) {
            if (avail < 15) return 0;
            size_t consumed = 0;
            AV3AFrameHeader aasf_hdr;
            if (av3a_parse_aasf_header(cur, avail, &aasf_hdr, &consumed)) {
                handle->stream_cfg = aasf_hdr;
                handle->has_stream_cfg = true;
                handle->aasf_mode = true;
                handle->buf_off += consumed;
                continue;
            }
        }

        /* 2. AASF raw headerless frame stream */
        if (handle->aasf_mode && handle->has_stream_cfg) {
            /* If an AATF syncword appears anyway, switch back to AATF transport framing */
            if (avail < 9) return 0;
            AV3AFrameHeader probe;
            if (!av3a_parse_aatf_header(cur, avail, &probe)) {
                size_t need = handle->stream_cfg.total_frame_bytes;
                if (avail < need) return 0;
                int rc = av3a_decode_one_frame(handle, cur, &handle->stream_cfg, out_frame);
                handle->buf_off += need;
                if (rc == 0) return 1;
                return -1;
            }
            handle->aasf_mode = false;
        }

        /* 3. AATF transport stream: scan for 0xFFF syncword + audio_codec_id == 2 (0xFFF2) */
        size_t sync_rel = 0;
        bool found = false;
        while (sync_rel + 1 < avail) {
            if (cur[sync_rel] == 0xFF && cur[sync_rel + 1] == 0xF2) {
                found = true;
                break;
            }
            sync_rel++;
        }
        if (!found) {
            /* Keep trailing 0xFF byte if it could be the first byte of a split syncword */
            if (avail > 0 && cur[avail - 1] == 0xFF) {
                handle->buf_off += avail - 1;
            } else {
                handle->buf_off = handle->buf_len;
            }
            return 0;
        }
        if (sync_rel > 0) {
            handle->buf_off += sync_rel;
            cur = handle->buf + handle->buf_off;
            avail = handle->buf_len - handle->buf_off;
        }
        if (avail < 9) return 0; /* Wait for complete AATF header */

        AV3AFrameHeader hdr;
        if (!av3a_parse_aatf_header(cur, avail, &hdr)) {
            /* False syncword; advance 1 byte and continue scanning */
            handle->buf_off += 1;
            continue;
        }
        if (avail < hdr.total_frame_bytes) {
            return 0; /* Wait for complete AATF frame */
        }

        handle->buf_off += hdr.total_frame_bytes;
        uint16_t crc = av3a_payload_crc(cur + hdr.header_bytes, hdr.total_frame_bytes - hdr.header_bytes);
        if (crc == hdr.payload_crc) {
            AV3AMetadataState previous = handle->metadata;
            if (av3a_decode_one_frame(handle, cur, &hdr, out_frame) == 0) return 1;
            handle->metadata = previous;
        }
        // Never overlap the next block with samples from before a gap.
        memset(handle->overlap_mem, 0, sizeof(handle->overlap_mem));
        /* Corrupted frame payload: continue scanning for the next valid frame, or report error if no more bytes */
        if (handle->buf_off >= handle->buf_len) return -1;
    }
    return 0;
}

void ve_av3a_frame_release(VEAV3ADecodedFrame *frame) {
    if (!frame) return;
    memset(frame, 0, sizeof(*frame));
}
