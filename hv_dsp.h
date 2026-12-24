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

// Copies in -> out scaled by a smoothed gain. Outputs must already be zeroed.
// Mono input feeds the first two outputs; otherwise channels map one to one.
// Returns the input peak.
static inline float hv_process(const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t nOut,
                               float *gain, float target, float k) {
    float peak = 0, start = *gain, end = start;
    int advanced = 0;
    if (!nIn) return 0;
    for (uint32_t c = 0; c < nOut; c++) {
        uint32_t s = (nIn == 1 && c < 2) ? 0 : c;
        if (s >= nIn) break;
        uint32_t n = in[s].frames < out[c].frames ? in[s].frames : out[c].frames;
        const float *src = in[s].data; float *dst = out[c].data;
        float g = start;
        for (uint32_t i = 0; i < n; i++) {
            g += (target - g) * k;
            if (fabsf(target - g) < 1e-5f) g = target;
            float x = src[(size_t)i * in[s].stride], a = fabsf(x);
            if (a > peak) peak = a;
            dst[(size_t)i * out[c].stride] = x * g;
        }
        if (!advanced) { end = g; advanced = 1; }
    }
    *gain = end;
    return peak;
}
#endif
