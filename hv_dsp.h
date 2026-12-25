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

// Night mode: a 4th-order Butterworth high-pass (24 dB per octave), as two biquads. Doubles,
// because single precision gets noisy when the cutoff is tiny next to a 192 kHz sample rate.
typedef struct {
    double b0[2], b1[2], b2[2], a1[2], a2[2];
    double z[HV_MAX_CH][2][2];
    double rate, cutoff;
    float mix;                       // 0 is off and leaves samples untouched, 1 is fully on
} HVNight;

// Works out the filter for a cutoff, keeping what it has heard so far.
static inline void hv_night_tune(HVNight *n, double cutoff) {
    static const double q[2] = { 0.54119610014619698, 1.3065629648763766 };
    n->cutoff = cutoff;
    double w = 2 * 3.14159265358979323846 * fmin(cutoff, n->rate * 0.45) / n->rate, c = cos(w);
    for (int i = 0; i < 2; i++) {
        double alpha = sin(w) / (2 * q[i]), a0 = 1 + alpha;
        n->b0[i] = n->b2[i] = (1 + c) / 2 / a0;
        n->b1[i] = -(1 + c) / a0;
        n->a1[i] = -2 * c / a0;
        n->a2[i] = (1 - alpha) / a0;
    }
}

static inline void hv_night_setup(HVNight *n, double rate, double cutoff, float mix) {
    memset(n, 0, sizeof *n);
    n->mix = mix;
    n->rate = rate > 0 ? rate : 48000;
    hv_night_tune(n, cutoff);
}

// Copies in -> out scaled by a smoothed gain per side. Outputs must already be zeroed.
// Mono input feeds the first two outputs; otherwise channels map one to one.
// Returns the input peak.
static inline float hv_process(const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t nOut,
                               float gain[HV_SIDES], const float target[HV_SIDES], float k,
                               HVNight *night, float nightTarget) {
    float mixEnd = nightTarget;
    int filter = night->mix != 0 || nightTarget != 0;
    if (!filter) memset(night->z, 0, sizeof night->z);     // start clean next time
    float peak = 0, end[HV_SIDES] = { target[0], target[1], target[2] };
    if (!nIn) return 0;
    for (uint32_t c = 0; c < nOut; c++) {
        uint32_t s = (nIn == 1 && c < 2) ? 0 : c;
        if (s >= nIn) break;
        uint32_t n = in[s].frames < out[c].frames ? in[s].frames : out[c].frames;
        const float *src = in[s].data; float *dst = out[c].data;
        int side = hv_side(c, nOut);
        float g = gain[side], t = target[side], mix = night->mix;
        for (uint32_t i = 0; i < n; i++) {
            g += (t - g) * k;
            if (fabsf(t - g) < 1e-5f) g = t;
            float x = src[(size_t)i * in[s].stride], a = fabsf(x);
            if (a > peak) peak = a;
            if (filter) {
                double y = x;
                for (int s = 0; s < 2; s++) {
                    double *z = night->z[c][s], v = night->b0[s] * y + z[0];
                    z[0] = night->b1[s] * y - night->a1[s] * v + z[1];
                    z[1] = night->b2[s] * y - night->a2[s] * v;
                    y = v;
                }
                mix += (nightTarget - mix) * k;             // fade between the two
                if (fabsf(nightTarget - mix) < 1e-5f) mix = nightTarget;
                x += mix * ((float)y - x);
            }
            dst[(size_t)i * out[c].stride] = x * g;
        }
        end[side] = g;
        mixEnd = mix;
    }
    for (int s = 0; s < HV_SIDES; s++) gain[s] = end[s];
    night->mix = mixEnd;
    return peak;
}

// hv_process, but gliding to a new cutoff in steps of a few milliseconds while a slider moves,
// because jumping there would click.
static inline float hv_process_night(const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t nOut,
                                     float gain[HV_SIDES], const float target[HV_SIDES], float k,
                                     HVNight *night, float nightTarget, double cutoff) {
    if (night->cutoff != cutoff && night->mix == 0 && nightTarget == 0) hv_night_tune(night, cutoff);
    if (night->cutoff == cutoff || !nIn || !nOut)
        return hv_process(in, nIn, out, nOut, gain, target, k, night, nightTarget);
    uint32_t frames = in[0].frames < out[0].frames ? in[0].frames : out[0].frames;
    uint32_t block = (uint32_t)(night->rate / 750);             // 1.3 ms
    float peak = 0;
    for (uint32_t done = 0; done < frames; done += block) {
        uint32_t n = frames - done < block ? frames - done : block;
        HVChannel a[HV_MAX_CH], b[HV_MAX_CH];
        for (uint32_t c = 0; c < nIn; c++) a[c] = (HVChannel){ in[c].data + (size_t)done * in[c].stride, in[c].stride, n };
        for (uint32_t c = 0; c < nOut; c++) b[c] = (HVChannel){ out[c].data + (size_t)done * out[c].stride, out[c].stride, n };
        double next = night->cutoff * pow(cutoff / night->cutoff, 0.08);
        hv_night_tune(night, fabs(next / cutoff - 1) < 0.002 ? cutoff : next);
        float p = hv_process(a, nIn, b, nOut, gain, target, k, night, nightTarget);
        if (p > peak) peak = p;
    }
    return peak;
}
#endif
