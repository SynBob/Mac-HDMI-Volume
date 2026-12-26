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

// Even Out Volume: a compressor that brings quiet and loud parts closer together, then a limiter
// that looks 1.5 ms ahead so nothing it lifts can clip. All channels share one gain, which keeps
// the stereo image still. It runs before the volume, so it behaves the same at any setting.
#define HV_AHEAD 1024                    // enough for 1.5 ms at 384 kHz with room to spare
#define HV_STEP 16                       // samples between new compressor gains
#define HV_ONE (1 << 24)                 // limiter gains add up as integers, so they never drift
typedef struct {
    double rate;
    float mix;                           // as for Night Mode: 0 leaves samples untouched
    uint32_t ahead, pos, heard, count;
    float hp, hpX[HV_MAX_CH], hpY[HV_MAX_CH];   // the ear, and this meter, hardly notice deep bass
    double sum, power, riseK, fallK, attackDb, recoverDb, liftDb;
    double db;                           // compressor gain now
    float gain, gainStep;
    float hold, holdK;                   // limiter gain before it is smoothed
    float delay[HV_MAX_CH][HV_AHEAD];
    float need[HV_AHEAD]; uint32_t needAt[HV_AHEAD], head, tail, clock;    // smallest gain needed soon
    int32_t box[HV_AHEAD]; int64_t boxSum;
} HVLevel;

static inline void hv_level_reset(HVLevel *l) {
    double rate = l->rate; float mix = l->mix;
    memset(l, 0, sizeof *l);
    l->rate = rate; l->mix = mix;
    l->ahead = (uint32_t)fmin(HV_AHEAD - 1, fmax(8, ceil(rate * 0.0015)));
    l->hp = (float)exp(-2 * 3.14159265358979323846 * 100 / rate);
    l->riseK = 1 - exp(-HV_STEP / (0.008 * rate));        // how fast it notices sound getting louder
    l->fallK = 1 - exp(-HV_STEP / (0.040 * rate));        // and quieter
    l->attackDb = 1 - exp(-HV_STEP / (0.008 * rate));     // how fast it turns down
    l->recoverDb = 1 - exp(-HV_STEP / (0.300 * rate));    // back to normal after something loud
    l->liftDb = 1 - exp(-HV_STEP / (0.800 * rate));       // lifting quiet parts, slowly enough not to pump
    l->holdK = (float)(1 - exp(-1 / (0.080 * rate)));
    l->gain = l->hold = 1;
    for (uint32_t i = 0; i < l->ahead; i++) l->box[i] = HV_ONE;
    l->boxSum = (int64_t)l->ahead * HV_ONE;
}

static inline void hv_level_setup(HVLevel *l, double rate, float mix) {
    l->rate = rate > 0 ? rate : 48000;
    l->mix = mix;
    hv_level_reset(l);
}

// How much to change sound at this loudness, in dB: nothing at strength 0. Near silence it does nothing, so it
// doesn't lift hiss or make the first word after a pause jump out.
static inline double hv_level_curve(double loudness, double amount) {
    double g = (-20 - loudness) * amount * (1.4 - 0.6 * amount), most = amount * (25 - 10 * amount);
    if (g > most) g = most;
    if (g < -24) g = -24;
    if (g > 0 && loudness < -50) g *= loudness < -65 ? 0 : (loudness + 65) / 15;
    return g;
}

static inline void hv_level_meter(HVLevel *l, double amount) {
    double p = l->sum / HV_STEP;
    l->sum = 0;
    if (!(p < 1e6)) p = 0;
    l->power += (p - l->power) * (p > l->power ? l->riseK : l->fallK);
    double want = hv_level_curve(-0.691 + 10 * log10(l->power + 1e-12), amount);
    l->db += (want - l->db) * (want < l->db ? l->attackDb : l->db < 0 ? l->recoverDb : l->liftDb);
    l->gainStep = ((float)pow(10, l->db / 20) - l->gain) / HV_STEP;
}

// Works in place on sound that hasn't had its volume applied yet, and applies it.
static inline void hv_level(HVLevel *l, const HVChannel *ch, uint32_t n, float gain[HV_SIDES],
                            const float target[HV_SIDES], float k, float mixTarget, double amount) {
    const float ceiling = 0.891f;                               // -1 dB
    if (!n) return;
    uint32_t frames = ch[0].frames, N = l->ahead;
    for (uint32_t c = 1; c < n; c++) if (ch[c].frames < frames) frames = ch[c].frames;
    for (uint32_t i = 0; i < frames; i++) {
        float peak = 0;
        for (uint32_t c = 0; c < n; c++) {
            float x = ch[c].data[(size_t)i * ch[c].stride];
            if (!(fabsf(x) < 1e6f)) x = 0;                      // a bad sample mustn't stick in the meter
            float y = l->hp * (l->hpY[c] + x - l->hpX[c]);
            l->hpX[c] = x; l->hpY[c] = y;
            if (!(n >= 6 && c == 3)) l->sum += (double)y * y;   // the subwoofer channel doesn't count
            l->delay[c][l->pos] = x *= l->gain;
            if (fabsf(x) > peak) peak = fabsf(x);
        }
        l->gain += l->gainStep;
        if (++l->count == HV_STEP) { l->count = 0; hv_level_meter(l, amount); }

        // The smallest gain needed over the last N samples (a queue that only ever rises)...
        float need = peak > ceiling ? ceiling / peak : 1;
        uint32_t now = l->clock++;
        while (l->tail != l->head && l->need[(l->tail - 1) % HV_AHEAD] >= need) l->tail--;
        l->need[l->tail % HV_AHEAD] = need; l->needAt[l->tail % HV_AHEAD] = now; l->tail++;
        while (now - l->needAt[l->head % HV_AHEAD] >= N) l->head++;
        float least = l->need[l->head % HV_AHEAD];
        l->hold += (1 - l->hold) * l->holdK;
        if (l->hold > least) l->hold = least;
        // ...averaged over N, so it has fully arrived by the time the loud sample leaves the delay.
        int32_t q = (int32_t)(l->hold * HV_ONE);
        l->boxSum += q - l->box[l->pos];
        l->box[l->pos] = q;
        float limit = (float)((double)l->boxSum / ((double)N * HV_ONE));

        uint32_t old = l->pos + 1 == N ? 0 : l->pos + 1;        // N - 1 samples ago
        if (l->heard < N) l->heard++;
        else {
            l->mix += (mixTarget - l->mix) * k;
            if (fabsf(mixTarget - l->mix) < 1e-5f) l->mix = mixTarget;
        }
        for (int s = 0; s < HV_SIDES; s++) {
            gain[s] += (target[s] - gain[s]) * k;
            if (fabsf(target[s] - gain[s]) < 1e-5f) gain[s] = target[s];
        }
        for (uint32_t c = 0; c < n; c++) {
            float *d = &ch[c].data[(size_t)i * ch[c].stride], wet = l->delay[c][old] * limit;
            *d = (l->mix == 1 ? wet : *d + l->mix * (wet - *d)) * gain[hv_side(c, n)];
        }
        l->pos = old;
    }
}

// Everything the audio callback does. With Even Out Volume off or at no strength, this is just
// hv_process_night.
static inline float hv_render(const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t nOut,
                              float gain[HV_SIDES], const float target[HV_SIDES], float k,
                              HVNight *night, float nightTarget, double cutoff,
                              HVLevel *level, float levelTarget, double amount) {
    if (amount <= 0) levelTarget = 0;
    if (level->mix == 0 && levelTarget == 0) {
        if (level->heard) hv_level_reset(level);                // start clean next time
        return hv_process_night(in, nIn, out, nOut, gain, target, k, night, nightTarget, cutoff);
    }
    float full[HV_SIDES] = { 1, 1, 1 };
    const float one[HV_SIDES] = { 1, 1, 1 };
    float peak = hv_process_night(in, nIn, out, nOut, full, one, k, night, nightTarget, cutoff);
    hv_level(level, out, nOut, gain, target, k, levelTarget, amount);
    return peak;
}

// Sound delay: holds the last moments of sound and plays them later. The memory is set aside by the caller.
typedef struct {
    float *ring, *room;             // the held sound, and the delayed copy handed on, both one channel after another
    uint32_t size, roomFrames, channels;
    uint32_t pos, heard;            // where the next sample goes, and how many there have been, up to a point
    uint32_t from, to, fade, fadeLength;
} HVDelay;

static inline void hv_delay_setup(HVDelay *d, float *ring, uint32_t size, float *room, uint32_t roomFrames, uint32_t channels, double rate) {
    HVDelay fresh = { .ring = ring, .room = room, .size = size, .roomFrames = roomFrames, .channels = channels,
                      .fadeLength = (uint32_t)(rate * 0.03) + 1 };
    fresh.fade = fresh.fadeLength;
    *d = fresh;
}

// The sound of some frames ago: silence before the beginning, then a quick fade in. Sound from right now needs neither.
static inline float hv_held(const HVDelay *d, uint32_t channel, uint32_t ago) {
    if (ago >= d->heard) return 0;
    float x = d->ring[(size_t)channel * d->size + (ago <= d->pos ? d->pos - ago : d->pos + d->size - ago)];
    uint32_t age = d->heard - ago;
    return ago && age < d->fadeLength ? x * (float)age / (float)d->fadeLength : x;
}

// Fills `out` with the sound of `delay` frames ago and returns 1. Returns 0 if there's nothing to do, so the
// original can be used untouched. A new delay fades in over 30 ms, so that changing it doesn't click.
static inline int hv_delay(HVDelay *d, const HVChannel *in, uint32_t n, HVChannel *out, uint32_t delay) {
    if (!d->ring || !d->room || !n || n > d->channels) return 0;
    uint32_t frames = in[0].frames;
    for (uint32_t c = 1; c < n; c++) if (in[c].frames != frames) return 0;
    if (frames > d->roomFrames) return 0;
    if (delay >= d->size) delay = d->size - 1;
    if (!delay && !d->to && d->fade >= d->fadeLength) { d->heard = 0; return 0; }
    for (uint32_t c = 0; c < n; c++) out[c] = (HVChannel){ d->room + (size_t)c * d->roomFrames, 1, frames };
    for (uint32_t i = 0; i < frames; i++) {
        for (uint32_t c = 0; c < n; c++) d->ring[(size_t)c * d->size + d->pos] = in[c].data[(size_t)i * in[c].stride];
        if (d->heard < d->size + d->fadeLength) d->heard++;
        if (d->fade >= d->fadeLength && delay != d->to) { d->from = d->to; d->to = delay; d->fade = 0; }
        if (d->fade < d->fadeLength) {
            float t = (float)d->fade++ / (float)d->fadeLength;
            for (uint32_t c = 0; c < n; c++) out[c].data[i] = hv_held(d, c, d->to) * t + hv_held(d, c, d->from) * (1 - t);
        } else {
            for (uint32_t c = 0; c < n; c++) out[c].data[i] = hv_held(d, c, d->to);
        }
        if (++d->pos == d->size) d->pos = 0;
    }
    return 1;
}

// Two outputs at once. Night Mode and Even Out Volume are worked out once, then each output gets its own delay and level.
enum { HV_SAME, HV_LEFT_RIGHT, HV_RIGHT_LEFT, HV_MODES };  // what goes to the first output and to the second

typedef struct {
    float *room, *fold;             // the finished sound, and a stereo version of surround sound
    uint32_t roomFrames, channels;
    HVDelay delay[2];
    float gain[2][HV_SIDES];
    int mode;
    HVNight plain;                  // stays off: the filter has been applied by then
} HVPair;

// The usual stereo version of surround sound, for the order L R C LFE Ls Rs Lb Rb. Turned down so it can't clip.
static inline void hv_fold(const HVChannel *in, uint32_t n, float *left, float *right) {
    const float half = 0.70710678f;
    float scale = 1 / (1 + half * (float)(1 + (n >= 6) + (n >= 8)));
    for (uint32_t i = 0; i < in[0].frames; i++) {
        float v[8] = { 0 };
        for (uint32_t c = 0; c < n && c < 8; c++) v[c] = in[c].data[(size_t)i * in[c].stride];
        float middle = v[2] * half;
        left[i] = (v[0] + middle + (n >= 6 ? (v[4] + v[6]) * half : 0)) * scale;
        right[i] = (v[1] + middle + (n >= 6 ? (v[5] + v[7]) * half : 0)) * scale;
    }
}

// The first output has the channels up to `first`, and the second has the rest. Outputs must already be zeroed.
static inline float hv_render_pair(HVPair *p, const HVChannel *in, uint32_t nIn, const HVChannel *out, uint32_t first, uint32_t nOut,
                                   const float target[HV_SIDES], float level, int mode, const uint32_t delay[2], float k,
                                   HVNight *night, float nightTarget, double cutoff, HVLevel *even, float evenTarget, double amount) {
    if (!nIn || !p->room || !p->fold || nIn > p->channels || in[0].frames > p->roomFrames)
        return hv_render(in, nIn, out, first, p->gain[0], target, k, night, nightTarget, cutoff, even, evenTarget, amount);
    HVChannel done[HV_MAX_CH], later[HV_MAX_CH], stereo[2], both[2];
    for (uint32_t c = 0; c < nIn; c++) done[c] = (HVChannel){ p->room + (size_t)c * p->roomFrames, 1, in[c].frames };
    float full[HV_SIDES] = { 1, 1, 1 };
    const float one[HV_SIDES] = { 1, 1, 1 };
    float peak = hv_render(in, nIn, done, nIn, full, one, k, night, nightTarget, cutoff, even, evenTarget, amount);

    int quiet = 1;                                              // change over in silence, so that it doesn't click
    for (int o = 0; o < 2; o++) for (int s = 0; s < HV_SIDES; s++) quiet &= p->gain[o][s] == 0;
    int changing = mode != p->mode;
    if (changing && quiet) { p->mode = mode; changing = 0; }

    for (int o = 0; o < 2; o++) {
        const HVChannel *to = o ? out + first : out, *from = hv_delay(&p->delay[o], done, nIn, later, delay[o]) ? later : done;
        uint32_t nTo = o ? nOut - first : first, n = nIn;
        float t[HV_SIDES];
        for (int s = 0; s < HV_SIDES; s++) t[s] = changing ? 0 : target[s] * (o ? level : 1);
        if (nIn > 2 && (p->mode != HV_SAME || nTo < nIn)) {
            float *l = p->fold + (size_t)o * 2 * p->roomFrames, *r = l + p->roomFrames;
            hv_fold(from, nIn, l, r);
            stereo[0] = (HVChannel){ l, 1, from[0].frames };
            stereo[1] = (HVChannel){ r, 1, from[0].frames };
            from = stereo;
            n = 2;
        }
        if (p->mode != HV_SAME) {                               // one side of the sound, from every speaker there
            int side = o ^ (p->mode == HV_RIGHT_LEFT);
            both[0] = both[1] = from[n > 1 ? side : 0];
            from = both;
            n = 2;
            t[HV_LEFT] = t[HV_RIGHT] = t[HV_CENTRE] = t[side];
        }
        hv_process(from, n, to, nTo, p->gain[o], t, k, &p->plain, 0);
    }
    return peak;
}
#endif
