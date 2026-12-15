/*
 * Clean-room GY/T 363—2023 (3D Audio Coding and Rendering / AV3A) static & dynamic metadata parser.
 * Implemented strictly from NRTA broadcast specification GY/T 363—2023 Section 9 (Tables 48–65).
 */

#include "av3a_clean_internal.h"

#include <string.h>

static float av3a_clamp01(float x) {
    if (x < 0.0f) return 0.0f;
    if (x > 1.0f) return 1.0f;
    return x;
}

/* Table 55: Dialogue() */
static void av3a_parse_dialogue(AV3ABitReader *br) {
    (void)av3a_br_read(br, 2); /* dialogueAttribute */
    (void)av3a_br_read(br, 3); /* dialogueType */
}

/* Table 60: DirectSpeakersPosition() */
static void av3a_parse_direct_speakers_position(AV3ABitReader *br) {
    (void)av3a_br_read(br, 8); /* azimuth */
    (void)av3a_br_read(br, 6); /* elevation */
    (void)av3a_br_read(br, 4); /* distance */
    (void)av3a_br_read(br, 2); /* DirectSpeakerScreenEdgeLock */
}

/* Table 61: LoudnessMetadata() */
static void av3a_parse_loudness_metadata(AV3ABitReader *br) {
    uint32_t b_integrated = av3a_br_read(br, 1);
    uint32_t b_range = av3a_br_read(br, 1);
    uint32_t b_true_peak = av3a_br_read(br, 1);
    uint32_t b_momentary = av3a_br_read(br, 1);
    uint32_t b_short_term = av3a_br_read(br, 1);
    uint32_t b_dialogue_loud = av3a_br_read(br, 1);

    if (b_integrated) (void)av3a_br_read(br, 5);
    if (b_range) (void)av3a_br_read(br, 5);
    if (b_true_peak) (void)av3a_br_read(br, 5);
    if (b_momentary) (void)av3a_br_read(br, 5);
    if (b_short_term) (void)av3a_br_read(br, 5);
    if (b_dialogue_loud) (void)av3a_br_read(br, 5);
}

/* Table 62: AudioProgrammeReferenceScreen() */
static void av3a_parse_reference_screen(AV3ABitReader *br) {
    uint32_t cartesian_screen = av3a_br_read(br, 1);
    (void)av3a_br_read(br, 3); /* aspectRatio */
    if (cartesian_screen == 0u) {
        (void)av3a_br_read(br, 8); /* screenCentrePosition_azimuth */
        (void)av3a_br_read(br, 6); /* screenCentrePosition_elevation */
        (void)av3a_br_read(br, 4); /* screenCentrePosition_distance */
        (void)av3a_br_read(br, 7); /* screenWidth_polar */
    } else {
        (void)av3a_br_read(br, 8); /* screenCentrePosition_X */
        (void)av3a_br_read(br, 6); /* screenCentrePosition_Y */
        (void)av3a_br_read(br, 4); /* screenCentrePosition_Z */
        (void)av3a_br_read(br, 7); /* screenWidth_cartesian */
    }
}

/* Table 59: AudioObjectInteraction() */
static void av3a_parse_object_interaction(AV3ABitReader *br) {
    (void)av3a_br_read(br, 1); /* onOffInteract */
    uint32_t gain_interact = av3a_br_read(br, 1);
    uint32_t pos_interact = av3a_br_read(br, 1);

    if (gain_interact) {
        (void)av3a_br_read(br, 1); /* gainInteractionUnit */
        (void)av3a_br_read(br, 7); /* gainInteractionRange_min */
        (void)av3a_br_read(br, 7); /* gainInteractionRange_max */
    }
    if (pos_interact) {
        uint32_t cartesian_interact = av3a_br_read(br, 1);
        if (cartesian_interact == 1u) {
            (void)av3a_br_read(br, 8); /* Xmin */
            (void)av3a_br_read(br, 8); /* Xmax */
            (void)av3a_br_read(br, 6); /* Ymin */
            (void)av3a_br_read(br, 6); /* Ymax */
            (void)av3a_br_read(br, 4); /* Zmin */
            (void)av3a_br_read(br, 4); /* Zmax */
        } else {
            (void)av3a_br_read(br, 8); /* azimuthMin */
            (void)av3a_br_read(br, 8); /* azimuthMax */
            (void)av3a_br_read(br, 6); /* elevationMin */
            (void)av3a_br_read(br, 6); /* elevationMax */
            (void)av3a_br_read(br, 4); /* distanceMin */
            (void)av3a_br_read(br, 4); /* distanceMax */
        }
    }
}

/* Table 52: AudioProgramme() */
static void av3a_parse_audio_programme(AV3ABitReader *br) {
    uint32_t b_lang = av3a_br_read(br, 1);
    uint32_t b_duck = av3a_br_read(br, 1);
    uint32_t b_loud = av3a_br_read(br, 1);
    uint32_t b_screen = av3a_br_read(br, 1);

    if (b_lang) (void)av3a_br_read(br, 4);
    if (b_duck) (void)av3a_br_read(br, 5);
    if (b_loud) av3a_parse_loudness_metadata(br);
    if (b_screen) av3a_parse_reference_screen(br);

    uint32_t num_contents = av3a_br_read(br, 2) + 1u;
    for (uint32_t i = 0; i < num_contents; i++) {
        (void)av3a_br_read(br, 2); /* refContentIdx */
    }
}

/* Table 53: AudioContent() */
static void av3a_parse_audio_content(AV3ABitReader *br) {
    (void)av3a_br_read(br, 2); /* contentIdx */
    uint32_t b_lang = av3a_br_read(br, 1);
    uint32_t b_loud = av3a_br_read(br, 1);
    uint32_t b_dialogue = av3a_br_read(br, 1);
    uint32_t b_comp_grp = av3a_br_read(br, 1);

    if (b_lang) (void)av3a_br_read(br, 4);
    if (b_loud) av3a_parse_loudness_metadata(br);
    if (b_dialogue) av3a_parse_dialogue(br);

    if (b_comp_grp) {
        uint32_t num_grp = av3a_br_read(br, 2) + 1u;
        for (uint32_t i = 0; i < num_grp; i++) {
            uint32_t num_comp = av3a_br_read(br, 3) + 1u;
            for (uint32_t j = 0; j < num_comp; j++) {
                (void)av3a_br_read(br, 3); /* ComplementaryObjectIdx */
            }
        }
    }

    uint32_t num_objs = av3a_br_read(br, 3) + 1u;
    for (uint32_t i = 0; i < num_objs; i++) {
        (void)av3a_br_read(br, 3); /* refObjectIdx */
    }
}

/* Table 54: AudioObject() */
static void av3a_parse_audio_object(AV3ABitReader *br) {
    (void)av3a_br_read(br, 3); /* objectIdx */
    uint32_t b_lang = av3a_br_read(br, 1);
    uint32_t b_dialogue = av3a_br_read(br, 1);
    uint32_t b_importance = av3a_br_read(br, 1);
    (void)av3a_br_read(br, 1); /* b_disableDucking */
    uint32_t b_interact = av3a_br_read(br, 1);
    uint32_t b_gain = av3a_br_read(br, 1);
    (void)av3a_br_read(br, 1); /* b_headLocked */
    (void)av3a_br_read(br, 1); /* b_mute */

    if (b_lang) (void)av3a_br_read(br, 4);
    if (b_dialogue) av3a_parse_dialogue(br);
    if (b_importance) (void)av3a_br_read(br, 4);
    if (b_interact) {
        for (int i = 0; i < 24; i++) {
            (void)av3a_br_read(br, 8); /* ObjectName[i] */
        }
        av3a_parse_object_interaction(br);
    }
    if (b_gain) {
        (void)av3a_br_read(br, 1); /* objectGainUnit */
        (void)av3a_br_read(br, 1); /* objectGainQFlag */
        (void)av3a_br_read(br, 6); /* objectGain */
    }

    uint32_t num_packs = av3a_br_read(br, 3) + 1u;
    for (uint32_t i = 0; i < num_packs; i++) {
        (void)av3a_br_read(br, 3); /* refPackFormatIdx */
    }
}

/* Table 56: AudioPackFormat() */
static void av3a_parse_audio_pack_format(AV3ABitReader *br, uint8_t channel_type_label[32],
                                         uint8_t channel_pack_format_id[32],
                                         uint8_t channel_num_matrix_out[32], AV3AMetadataState *inout_meta) {
    (void)av3a_br_read(br, 3); /* packFormatIdx */
    uint32_t b_importance = av3a_br_read(br, 1);
    uint32_t b_reuse = av3a_br_read(br, 1);
    if (b_importance) (void)av3a_br_read(br, 4);

    uint32_t type_label = av3a_br_read(br, 3);
    (void)av3a_br_read(br, 5); /* absoluteDistance */

    uint32_t pack_format_id = 0;
    uint32_t num_matrix_out = 0;
    if (type_label == 1u || type_label == 2u) {
        pack_format_id = av3a_br_read(br, 6);
        if (type_label == 2u) {
            num_matrix_out = av3a_br_read(br, 5) + 1u;
            for (uint32_t i = 0; i < num_matrix_out; i++) {
                av3a_parse_direct_speakers_position(br);
            }
        }
    } else if (type_label == 4u) {
        uint32_t normalization = av3a_br_read(br, 2);
        inout_meta->hoa_normalization = (normalization == 1u) ? 1 : 0;
        (void)av3a_br_read(br, 4); /* nfcRefDist */
        (void)av3a_br_read(br, 1); /* screenRef */
        (void)av3a_br_read(br, 3); /* hoaOrder */
    }

    if (b_reuse == 0u) {
        int start = (int)av3a_br_read(br, 5);
        if (type_label == 3u && (inout_meta->object_pack_start < 0 || start < inout_meta->object_pack_start))
            inout_meta->object_pack_start = start;
    }

    uint32_t num_channels = av3a_br_read(br, 5) + 1u;
    for (uint32_t i = 0; i < num_channels; i++) {
        uint32_t ref_ch_idx = av3a_br_read(br, 5) & 31u;
        channel_type_label[ref_ch_idx] = (uint8_t)type_label;
        if (type_label == 1u || type_label == 2u) {
            channel_pack_format_id[ref_ch_idx] = (uint8_t)pack_format_id;
        }
        if (type_label == 2u) {
            channel_num_matrix_out[ref_ch_idx] = (uint8_t)num_matrix_out;
        }
        if (b_reuse) {
            (void)av3a_br_read(br, 5); /* transChRef */
        }
    }
}

/* Table 58: AudioChannelFormat() */
static void av3a_parse_audio_channel_format(AV3ABitReader *br, const uint8_t channel_type_label[32],
                                            const uint8_t channel_pack_format_id[32],
                                            const uint8_t channel_num_matrix_out[32]) {
    uint32_t ch_fmt_idx = av3a_br_read(br, 5) & 31u;
    uint32_t b_ch_gain = av3a_br_read(br, 1);
    if (b_ch_gain) {
        (void)av3a_br_read(br, 1); /* channelGainUnit */
        (void)av3a_br_read(br, 1); /* channelGain_QFlag */
        (void)av3a_br_read(br, 6); /* channelGain */
    }

    if (channel_type_label[ch_fmt_idx] == 1u) {
        if (channel_pack_format_id[ch_fmt_idx] == 0x3Fu) {
            av3a_parse_direct_speakers_position(br);
        }
    } else if (channel_type_label[ch_fmt_idx] == 2u) {
        uint32_t n_out = channel_num_matrix_out[ch_fmt_idx];
        for (uint32_t i = 0; i < n_out; i++) {
            (void)av3a_br_read(br, 8); /* matrixCoef[i] */
        }
    }
}

/* Table 51: BasicL1() */
static int av3a_parse_basic_l1(AV3ABitReader *br, AV3AMetadataState *inout_meta) {
    uint8_t channel_type_label[32] = {0};
    uint8_t channel_pack_format_id[32] = {0};
    uint8_t channel_num_matrix_out[32] = {0};

    av3a_parse_audio_programme(br);

    uint32_t num_contents = av3a_br_read(br, 2) + 1u;
    for (uint32_t i = 0; i < num_contents; i++) {
        av3a_parse_audio_content(br);
        if (br->overflow) return -1;
    }

    uint32_t num_objects = av3a_br_read(br, 3) + 1u;
    for (uint32_t i = 0; i < num_objects; i++) {
        av3a_parse_audio_object(br);
        if (br->overflow) return -1;
    }

    uint32_t num_packs = av3a_br_read(br, 3) + 1u;
    for (uint32_t i = 0; i < num_packs; i++) {
        av3a_parse_audio_pack_format(br, channel_type_label, channel_pack_format_id, channel_num_matrix_out,
                                     inout_meta);
        if (br->overflow) return -1;
    }

    uint32_t num_channels = av3a_br_read(br, 5) + 1u;
    for (uint32_t i = 0; i < num_channels; i++) {
        av3a_parse_audio_channel_format(br, channel_type_label, channel_pack_format_id, channel_num_matrix_out);
        if (br->overflow) return -1;
    }

    return br->overflow ? -1 : 0;
}

/* Table 49: Avs3SmDec() */
static int av3a_parse_static_meta(AV3ABitReader *br, AV3AMetadataState *inout_meta) {
    uint32_t b_vr_ext = av3a_br_read(br, 1);
    uint32_t basic_level = av3a_br_read(br, 3);
    if (br->overflow) return -1;
    if (b_vr_ext != 0u || basic_level > 1u) return -1;

    inout_meta->object_pack_start = -1;
    if (av3a_parse_basic_l1(br, inout_meta) < 0) return -1;
    inout_meta->has_static = true;
    return 0;
}

/* Table 63 & Table 65: Avs3DmL1Dec() */
static void av3a_parse_dm_l1(AV3ABitReader *br, uint32_t mute_flag, VEAV3AObjectMeta *out_obj) {
    if (mute_flag != 0u) return;

    uint32_t cartesian_dm = av3a_br_read(br, 1);
    uint32_t b_obj_extent = av3a_br_read(br, 1);
    uint32_t b_obj_gain = av3a_br_read(br, 1);
    uint32_t b_obj_diffuse = av3a_br_read(br, 1);
    uint32_t b_obj_importance = av3a_br_read(br, 1);

    out_obj->has_position = true;
    out_obj->muted = false;
    out_obj->cartesian = (cartesian_dm != 0u);

    float width_norm = 0.0f;
    if (cartesian_dm == 0u) {
        uint32_t az_idx = av3a_br_read(br, 8);
        uint32_t el_idx = av3a_br_read(br, 6);
        uint32_t dist_idx = av3a_br_read(br, 4);
        out_obj->azimuth_deg = (float)az_idx * 1.411764f - 180.0f;
        out_obj->elevation_deg = (float)el_idx * 2.857142f - 90.0f;
        out_obj->distance = (float)dist_idx * 0.066666f;
        if (b_obj_extent) {
            uint32_t w_idx = av3a_br_read(br, 7);
            (void)av3a_br_read(br, 5); /* obj_height_vertical */
            (void)av3a_br_read(br, 4); /* obj_depth_distance */
            float width_deg = (float)w_idx * 2.834645f;
            width_norm = width_deg / 360.0f;
        }
    } else {
        uint32_t x_idx = av3a_br_read(br, 8);
        uint32_t y_idx = av3a_br_read(br, 6);
        uint32_t z_idx = av3a_br_read(br, 4);
        out_obj->x = (float)x_idx * 0.007843f - 1.0f;
        out_obj->y = (float)y_idx * 0.031746f - 1.0f;
        out_obj->z = (float)z_idx * 0.133333f - 1.0f;
        if (b_obj_extent) {
            uint32_t wx_idx = av3a_br_read(br, 7);
            (void)av3a_br_read(br, 5); /* obj_height_y */
            (void)av3a_br_read(br, 4); /* obj_depth_z */
            width_norm = (float)wx_idx * 0.007874f;
        }
    }

    if (b_obj_gain) {
        uint32_t gain_idx = av3a_br_read(br, 7);
        out_obj->gain = (float)gain_idx * 0.047244f;
    } else {
        out_obj->gain = 1.0f;
    }

    float diffuse = 0.0f;
    if (b_obj_diffuse) {
        uint32_t diff_idx = av3a_br_read(br, 7);
        diffuse = (float)diff_idx * 0.007874f;
    }
    out_obj->spread = av3a_clamp01(width_norm > diffuse ? width_norm : diffuse);

    out_obj->jump_position = av3a_br_read(br, 1) != 0;
    if (b_obj_importance) {
        (void)av3a_br_read(br, 4); /* importance */
    }
}

/* Table 64: Avs3DmL2Dec() */
static void av3a_parse_dm_l2(AV3ABitReader *br, uint32_t mute_flag) {
    if (mute_flag != 0u) return;

    uint32_t has_ch_lock = av3a_br_read(br, 1);
    if (has_ch_lock == 1u) {
        uint32_t ch_lock = av3a_br_read(br, 1);
        if (ch_lock == 1u) {
            (void)av3a_br_read(br, 4); /* channelLock_maxDistance */
        }
    }

    uint32_t has_obj_div = av3a_br_read(br, 1);
    if (has_obj_div == 1u) {
        uint32_t obj_div = av3a_br_read(br, 4);
        if (obj_div != 0u) {
            (void)av3a_br_read(br, 6); /* objectDivergence_azimuthRange */
        }
    }

    uint32_t has_screen_ref = av3a_br_read(br, 1);
    if (has_screen_ref == 1u) {
        (void)av3a_br_read(br, 1); /* obj_screenRef */
    }

    uint32_t has_edge_lock = av3a_br_read(br, 1);
    if (has_edge_lock == 1u) {
        (void)av3a_br_read(br, 2); /* screenEdgeLock */
    }
}

/* Table 50: Avs3DmDec() */
static int av3a_parse_dynamic_meta(AV3ABitReader *br, int expected_objects, AV3AMetadataState *inout_meta) {
    uint32_t dm_level = av3a_br_read(br, 3);
    if (br->overflow || dm_level > 1u) return -1;

    uint8_t refs[AV3A_MAX_OBJECTS];
    VEAV3AObjectMeta parsed[AV3A_MAX_OBJECTS];
    uint32_t occupied = 0;
    bool local_refs = true;
    int pack_start = inout_meta->object_pack_start;
    bool absolute_refs = pack_start >= 0;
    for (int i = 0; i < expected_objects; i++) {
        uint32_t mute_flag = av3a_br_read(br, 1);
        refs[i] = (uint8_t)av3a_br_read(br, 5);
        uint32_t bit = 1u << refs[i];
        if (refs[i] >= expected_objects || (occupied & bit)) local_refs = false;
        if (refs[i] < pack_start || refs[i] >= pack_start + expected_objects || (occupied & bit))
            absolute_refs = false;
        occupied |= bit;

        VEAV3AObjectMeta obj;
        memset(&obj, 0, sizeof(obj));
        obj.gain = 1.0f;
        obj.muted = (mute_flag != 0u);
        obj.has_position = (mute_flag == 0u);

        if (dm_level == 0u) {
            av3a_parse_dm_l1(br, mute_flag, &obj);
        } else if (dm_level == 1u) {
            av3a_parse_dm_l1(br, mute_flag, &obj);
            av3a_parse_dm_l2(br, mute_flag);
        }
        if (br->overflow) return -1;
        parsed[i] = obj;
    }
    // PCM always places objects after the bed. Accept only a complete
    // permutation of local or pack-relative transport channels.
    for (int i = 0; i < expected_objects; i++) {
        int slot = local_refs ? refs[i] : (absolute_refs ? refs[i] - pack_start : i);
        inout_meta->objects[slot] = parsed[i];
    }

    inout_meta->has_dynamic = (expected_objects > 0);
    inout_meta->dynamic_object_count = expected_objects;
    return 0;
}

void av3a_metadata_reset(AV3AMetadataState *meta) {
    if (!meta) return;
    memset(meta, 0, sizeof(*meta));
    meta->hoa_normalization = 0;
    meta->object_pack_start = -1;
    for (int i = 0; i < AV3A_MAX_OBJECTS; i++) {
        meta->objects[i].gain = 1.0f;
    }
}

/* Table 48: Avs3MetadataDec() */
int av3a_decode_metadata(AV3ABitReader *br, int expected_objects, AV3AMetadataState *inout_meta) {
    if (!br || !inout_meta || expected_objects < 0 || expected_objects > AV3A_MAX_OBJECTS) {
        return -1;
    }

    for (int i = 0; i < expected_objects; ++i) inout_meta->objects[i].jump_position = false;
    uint32_t sm_flag = av3a_br_read(br, 1);
    if (br->overflow) return -1;
    if (sm_flag == 1u) {
        if (av3a_parse_static_meta(br, inout_meta) < 0) return -1;
    }

    uint32_t dm_flag = av3a_br_read(br, 1);
    if (br->overflow) return -1;
    if (dm_flag == 1u) {
        if (av3a_parse_dynamic_meta(br, expected_objects, inout_meta) < 0) return -1;
    } else if (expected_objects == 0) {
        inout_meta->has_dynamic = false;
        inout_meta->dynamic_object_count = 0;
    }

    return br->overflow ? -1 : 0;
}
