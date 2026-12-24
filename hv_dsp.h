// Pure signal code: no allocation, locks or Objective-C, so it is safe on the audio thread.
#ifndef HV_DSP_H
#define HV_DSP_H
#include <math.h>
#include <stdint.h>
#include <string.h>

#define HV_MAX_CH 32
typedef struct { float *data; uint32_t stride, frames; } HVChannel;

// Same cubic curve PulseAudio/PipeWire use on Linux: 50% is about -18 dB.
static inline float hv_gain(float v) {
    if (!(v > 0)) return 0;
    if (v >= 1) return 1;
    return v * v * v;
}

// Smoothing factor for a 5 ms time constant, so level changes don't click.
static inline float hv_smoothing(double rate) {
    return (float)(1.0 - exp(-1.0 / (0.005 * (rate > 0 ? rate : 48000.0))));
}

enum { HV_LEFT, HV_RIGHT, HV_CENTRE, HV_SIDES };

// Which side an output channel is on, for the usual order L R C LFE Ls Rs Lb Rb.
static inline int hv_side(uint32_t c, uint32_t channels) {
    if (channels < 2) return HV_CENTRE;
    if (c < 2) return (int)c;
    return channels >= 6 && c >= 4 && c < 8 ? (int)(c & 1) : HV_CENTRE;
}

// Balance runs from -1 (left only) to 1 (right only). It turns the far side down and
// never boosts the near side, so it can't clip.
static inline void hv_targets(float gain, float balance, float out[HV_SIDES]) {
    out[HV_LEFT] = balance > 0 ? gain * hv_gain(1 - balance) : gain;
    out[HV_RIGHT] = balance < 0 ? gain * hv_gain(1 + balance) : gain;
    out[HV_CENTRE] = gain;
}

// Copies in -> out scaled by a smoothed gain per side. Outputs must already be zeroed.
// Mono input feeds the first two outputs; otherwise channels map one to one.
// Returns the input peak.
static inline float hv_process(const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t nOut,
                               float gain[HV_SIDES], const float target[HV_SIDES], float k) {
    float peak = 0, end[HV_SIDES] = { target[0], target[1], target[2] };
    if (!nIn) return 0;
    for (uint32_t c = 0; c < nOut; c++) {
        uint32_t s = (nIn == 1 && c < 2) ? 0 : c;
        if (s >= nIn) break;
        uint32_t n = in[s].frames < out[c].frames ? in[s].frames : out[c].frames;
        const float *src = in[s].data; float *dst = out[c].data;
        int side = hv_side(c, nOut);
        float g = gain[side], t = target[side];
        for (uint32_t i = 0; i < n; i++) {
            g += (t - g) * k;
            if (fabsf(t - g) < 1e-5f) g = t;
            float x = src[(size_t)i * in[s].stride], a = fabsf(x);
            if (a > peak) peak = a;
            dst[(size_t)i * out[c].stride] = x * g;
        }
        end[side] = g;
    }
    for (int s = 0; s < HV_SIDES; s++) gain[s] = end[s];
    return peak;
}
#endif
