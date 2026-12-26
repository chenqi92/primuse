#ifndef VE_AV3A_FFI_H
#define VE_AV3A_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VEAV3AHandle VEAV3AHandle;

/// Content coding mode of a decoded AVS3-P3 / Audio Vivid (`AV3A`) frame (`GY/T 363—2023`).
enum {
    VE_AV3A_CONTENT_CHANNEL_BED = 0,
    VE_AV3A_CONTENT_OBJECTS = 1,
    VE_AV3A_CONTENT_BED_AND_OBJECTS = 2,
    VE_AV3A_CONTENT_HOA = 3,
    VE_AV3A_CONTENT_LOSSLESS = 4,
};

/// Dynamic 3D audio object metadata (`GY/T 363—2023` Section 9.15).
/// - Polar mode (`cartesian == false`): `azimuth_deg` in `[-180, 180]` (`+30` = FrontLeft, `0` = Center, `-30` = FrontRight),
///   `elevation_deg` in `[-90, 90]` (`+90` = Ceiling), `distance` in `[0, 1]`.
/// - Cartesian mode (`cartesian == true`): `x` in `[-1, 1]` (left..right), `y` in `[-1, 1]` (back..front),
///   `z` in `[-1, 1]` (bottom..ceiling).
typedef struct {
    bool has_position;
    bool cartesian;
    bool muted;
    bool jump_position;
    float azimuth_deg;
    float elevation_deg;
    float distance;
    float x;
    float y;
    float z;
    /// Object width / diffuse spread normalized to `[0, 1]`.
    float spread;
    /// Linear amplitude gain (`1.0f` nominal, `[0, 6]`).
    float gain;
} VEAV3AObjectMeta;

typedef struct {
    /// Interleaved 32-bit float PCM in `[-1.0, 1.0]`, owned by `VEAV3AHandle` until the next pop/reset/free call.
    /// Channels `0 ..< bed_channels` hold the channel bed (in `GY/T 363—2023` Table A.8 order), followed by
    /// `object_count` dynamic object channels; for `VE_AV3A_CONTENT_HOA`, `channel_count == (hoa_order + 1)^2` ACN channels.
    const float *pcm_interleaved;
    int32_t frame_count;
    int32_t channel_count;
    int32_t sample_rate;
    int32_t bit_depth;
    int32_t content_type;
    /// `GY/T 363—2023` Table A.8 `channel_number_index` (-1 when pure objects or HOA via `order`).
    int32_t channel_number_index;
    int32_t bed_channels;
    int32_t object_count;
    int32_t hoa_order;
    /// HOA normalization: 0 = SN3D (ACN/SN3D default), 1 = N3D.
    int32_t hoa_normalization;
    bool has_static_metadata;
    bool has_dynamic_metadata;
    VEAV3AObjectMeta objects[32];
} VEAV3ADecodedFrame;

typedef struct {
    int32_t sample_rate, bit_depth, channel_count, channel_number_index;
    int32_t bed_channels, object_count, hoa_order, bitrate_kbps;
    size_t header_bytes, frame_bytes;
} VEAV3AFrameInfo;

/// Reads one transport header without allocating a decoder. Does not validate payload integrity.
bool ve_av3a_probe_aatf(const uint8_t *data, size_t size, VEAV3AFrameInfo *info);

/// Reads one AASF raw stream header without allocating a decoder.
bool ve_av3a_probe_aasf(const uint8_t *data, size_t size, VEAV3AFrameInfo *info);

/// True only for a complete, CRC-valid frame carrying static metadata.
bool ve_av3a_static_anchor(const uint8_t *data, size_t size);

/// Backend implementation identifier (never NULL).
const char *ve_av3a_library_version(void);

/// Creates a streaming AV3A decoder instance. `extradata` (`dca3` / `av3c` / `0xD2` descriptor or AASF header) is
/// optional (`NULL` / `0` for self-describing AATF streams).
VEAV3AHandle *ve_av3a_decoder_new(const uint8_t *extradata, size_t extradata_size);
void ve_av3a_decoder_free(VEAV3AHandle *handle);
void ve_av3a_decoder_reset(VEAV3AHandle *handle);

/// Appends compressed AV3A packet bytes (one or more AATF frames, or AASF stream bytes). Returns 0 on success, < 0 on error.
int32_t ve_av3a_decoder_push(VEAV3AHandle *handle, const uint8_t *data, size_t size);

/// Pops and decodes the next complete audio frame into `out_frame`.
/// Returns 1 when a frame is ready (release via `ve_av3a_frame_release`), 0 when more data is needed, -1 on error.
int32_t ve_av3a_decoder_pop(VEAV3AHandle *handle, VEAV3ADecodedFrame *out_frame);

void ve_av3a_frame_release(VEAV3ADecodedFrame *frame);

#ifdef __cplusplus
}
#endif

#endif
