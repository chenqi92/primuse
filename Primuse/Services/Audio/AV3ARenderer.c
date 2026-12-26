#include "AV3ARenderer.h"
#include <math.h>
#include <string.h>

typedef struct {
    float azimuth, elevation, level, spread;
    bool lfe, jump;
} Direction;

static Direction sourceDirection(const VEAV3ADecodedFrame *frame, int input) {
    Direction d = {.level = 1};
    if (input < frame->bed_channels) {
        // Table A.8: surrounds precede rear surrounds. The two height
        // channels in x.1.2 are top middle, not a rear pair.
        if (frame->bed_channels == 1) return d;
        if (input == 3) { d.lfe = true; return d; }
        int side = (input & 1) ? -1 : 1;
        int layout = frame->channel_number_index;
        int base = (layout == 3 || layout == 9 || layout == 10) ? 8 : 6;
        if (input < 2) d.azimuth = side * 30;
        else if (input >= base) {
            d.elevation = 45;
            d.azimuth = side * ((layout == 7 || layout == 9) ? 90 : input < base + 2 ? 45 : 135);
        } else if (input >= 4) d.azimuth = side * (input < 6 ? 105 : 145);
        return d;
    }
    int index = input - frame->bed_channels;
    VEAV3AObjectMeta obj = frame->objects[index];
    d.level = obj.muted ? 0 : obj.gain;
    d.jump = obj.muted || obj.jump_position || !d.level;
    d.spread = obj.spread;
    if (!obj.has_position) {
        d.azimuth = frame->object_count > 1 ? 60 - 120.f * index / (frame->object_count - 1) : 0;
    } else if (obj.cartesian) {
        d.azimuth = atan2f(-obj.x, obj.y) * (180.f / M_PI);
        float radius = hypotf(obj.x, obj.y);
        d.elevation = atan2f(obj.z, radius) * (180.f / M_PI);
        d.spread = 1 - (1 - d.spread) * fminf(1, hypotf(obj.z, radius));
    } else {
        d.azimuth = obj.azimuth_deg;
        d.elevation = obj.elevation_deg;
        d.spread = 1 - (1 - d.spread) * fminf(1, fmaxf(0, obj.distance));
    }
    return d;
}

// ACN/SN3D through third order, shared convention with VioziEngine.
static void harmonics(float ux, float uy, float uz, int order, float y[16]) {
    y[0] = 1.0f;
    if (order < 1) return;
    y[1] = uy;
    y[2] = uz;
    y[3] = ux;
    if (order < 2) return;
    const float kSqrt3 = 1.73205081f;
    y[4] = kSqrt3 * ux * uy;
    y[5] = kSqrt3 * uy * uz;
    y[6] = 0.5f * (3.0f * uz * uz - 1.0f);
    y[7] = kSqrt3 * ux * uz;
    y[8] = 0.5f * kSqrt3 * (ux * ux - uy * uy);
    if (order < 3) return;
    const float kSqrt5Over8 = 0.79056942f;
    const float kSqrt15 = 3.87298335f;
    const float kSqrt3Over8 = 0.61237244f;
    y[9]  = kSqrt5Over8 * uy * (3.0f * ux * ux - uy * uy);
    y[10] = kSqrt15 * ux * uy * uz;
    y[11] = kSqrt3Over8 * uy * (5.0f * uz * uz - 1.0f);
    y[12] = 0.5f * uz * (5.0f * uz * uz - 3.0f);
    y[13] = kSqrt3Over8 * ux * (5.0f * uz * uz - 1.0f);
    y[14] = 0.5f * kSqrt15 * uz * (ux * ux - uy * uy);
    y[15] = kSqrt5Over8 * ux * (ux * ux - 3.0f * uy * uy);
}

static void projectHOA(const VEAV3ADecodedFrame *frame, int outputs, float mix[32][8]) {
    static const float angles[] = {30, -30, 0, 0, 145, -145, 100, -100};
    for (int c = 0; c < outputs; ++c) {
        if (c == 3) continue;
        float radians = (outputs == 6 && c >= 4 ? angles[c+2] : angles[c]) * (M_PI / 180);
        float basis[16];
        harmonics(cosf(radians), sinf(radians), 0, frame->hoa_order, basis);
        for (int i = 0; i < frame->channel_count; ++i) {
            int order = i < 1 ? 0 : i < 4 ? 1 : i < 9 ? 2 : 3;
            float norm = frame->hoa_normalization ? sqrtf(2 * order + 1) : 1;
            mix[i][c] = basis[i] / (norm * (frame->hoa_order + 1));
        }
    }
}

static void pan(Direction d, int channels, bool headphones, float *gain, float *delay, float rate) {
    if (d.lfe) {
        if (channels == 2) gain[0] = gain[1] = 0.31623f;
        else gain[3] = 1;
        return;
    }
    float az = d.azimuth * (M_PI / 180);
    float el = d.elevation * (M_PI / 180);
    float direct = (1 - d.spread) * cosf(el);
    if (channels == 2) {
        float lateral = sinf(az) * direct;
        float pan = fminf(1, fmaxf(-1, lateral * (headphones ? 0.72f : 2)));
        float level = d.level * (0.85f + 0.15f * cosf(az));
        gain[0] = level * sqrtf(0.5f * (1 + pan));
        gain[1] = level * sqrtf(0.5f * (1 - pan));
        if (headphones) {
            // Interaural time difference and a low-pass head shadow on the far ear.
            delay[lateral > 0] = fminf(126, rate * 0.00065f * fabsf(lateral));
        }
        return;
    }
    // Pan between the two neighbouring speakers around the listener.
    int side = d.azimuth < 0;
    float angle = fabsf(d.azimuth);
    int surround = (channels == 8 ? 6 : 4) + side;
    int rear = 4 + side;
    int left = 2, right = side;
    float t = angle / 30;
    if (angle > 30 && angle <= 105) {
        left = side; right = surround; t = (angle - 30) / 75;
    } else if (angle > 105 && angle <= 145 && channels == 8) {
        left = surround; right = rear; t = (angle - 105) / 40;
    } else if (angle > 105) {
        left = rear; right = rear ^ 1;
        t = channels == 8 ? (angle - 145) / 70 : (angle - 105) / 150;
    }
    gain[left] = cosf(t * M_PI_2);
    gain[right] = sinf(t * M_PI_2);
    for (int c = 0; c < channels; ++c) {
        if (c != 3) gain[c] = d.level * sqrtf(direct * gain[c] * gain[c] + (1-direct) / (channels-1));
    }
}

bool AV3ARender(AV3ARenderer *s, const VEAV3ADecodedFrame *f, int channels,
                bool headphones, float *const *out) {
    if (!s || !f || !f->pcm_interleaved || !out || f->frame_count < 1 ||
        f->sample_rate < 1 || f->channel_count < 1 || f->channel_count > 32 ||
        (channels != 2 && channels != 6 && channels != 8)) return false;
    bool hoa = f->hoa_order > 0;
    if (hoa ? (f->hoa_order > 3 || f->channel_count != (f->hoa_order+1)*(f->hoa_order+1))
            : (f->bed_channels < 0 || f->object_count < 0 || f->bed_channels+f->object_count != f->channel_count)) return false;

    float target[32][8] = {0}, delay[32][2] = {0};
    bool binaural = headphones && channels == 2 && !hoa;
    if (hoa) projectHOA(f, channels, target);
    for (int c = 0; c < channels; ++c) memset(out[c], 0, sizeof(float) * f->frame_count);
    for (int i = 0; i < f->channel_count; ++i) {
        bool jump = !s->primed;
        if (!hoa) {
            Direction d = sourceDirection(f, i);
            jump |= d.jump;
            pan(d, channels, binaural, target[i], delay[i], f->sample_rate);
        }
        if (jump) {
            memcpy(s->gains[i], target[i], sizeof(target[i]));
            memcpy(s->delay[i], delay[i], sizeof(delay[i]));
            memset(s->history[i], 0, sizeof(s->history[i]));
            memset(s->shadow[i], 0, sizeof(s->shadow[i]));
            if (!hoa && i >= f->bed_channels && f->objects[i - f->bed_channels].muted) continue;
        }
        for (int n = 0; n < f->frame_count; ++n) {
            float x = f->pcm_interleaved[n * f->channel_count + i];
            if (!isfinite(x)) return false;
            float t = (float)(n + 1) / f->frame_count;
            unsigned cursor = (s->cursor + n) & 127;
            if (binaural) s->history[i][cursor] = x;
            for (int c = 0; c < channels; ++c) {
                float sample = x;
                if (binaural) {
                    float lag = s->delay[i][c] + t * (delay[i][c] - s->delay[i][c]);
                    if (!(lag >= 0.0f)) lag = 0.0f;
                    else if (lag > 126.0f) lag = 126.0f;
                    unsigned whole = (unsigned)lag;
                    float a = s->history[i][(cursor - whole) & 127];
                    float b = s->history[i][(cursor - whole - 1) & 127];
                    sample = a + (lag-whole) * (b-a);
                    float shadow = fminf(0.8f, lag / (0.0008f * (float)f->sample_rate));
                    sample += shadow * (s->shadow[i][c] - sample);
                    s->shadow[i][c] = sample;
                }
                float gain = s->gains[i][c] + t * (target[i][c] - s->gains[i][c]);
                out[c][n] += sample * gain;
            }
        }
    }
    memcpy(s->gains, target, sizeof(target));
    memcpy(s->delay, delay, sizeof(delay));
    s->primed = true;
    s->cursor += f->frame_count;
    for (int c = 0; c < channels; ++c) {
        for (int n = 0; n < f->frame_count; ++n) {
            float v = out[c][n];
            if (!isfinite(v)) return false;
            if (fabsf(v) > 0.9f) out[c][n] = copysignf(1 - 0.1f / (1 + 10 * (fabsf(v) - 0.9f)), v);
        }
    }
    return true;
}
