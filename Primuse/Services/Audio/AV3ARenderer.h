#pragma once
#include "../../../Vendor/AV3A/av3a_ffi.h"

// Output is planar float, in Core Audio MPEG 5.1 A or WAVE 7.1 order.
typedef struct {
    float gains[32][8];
    float delay[32][2];
    float shadow[32][2];
    float history[32][128];
    unsigned cursor;
    bool primed;
} AV3ARenderer;

bool AV3ARender(AV3ARenderer *state, const VEAV3ADecodedFrame *frame, int channels,
                bool headphones, float *const *output);
