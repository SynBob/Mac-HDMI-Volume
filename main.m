// HDMI Volume: software volume for HDMI/DisplayPort outputs on macOS 14.2+.
// A muting Core Audio tap captures what is sent to the display; we scale it and
// play it back to the same display through a private aggregate device.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <IOKit/hidsystem/IOHIDServiceClient.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <ServiceManagement/ServiceManagement.h>
#include <os/log.h>
#include <stdatomic.h>
#include <time.h>
#include "hv_dsp.h"

#pragma mark - Audio thread

static _Atomic float gTarget = 0, gBalance = 0, gPeak = 0, gNightOn = 0, gCutoff = 120, gEvenOn = 0, gEvenAmount = 0.5f;
static _Atomic uint64_t gCallbacks = 0;
static HVNight gNight;
static HVLevel gLevel;
static float gGain[HV_SIDES], gSmoothing = 0.004f;   // written by the engine only while IO is stopped

static uint32_t channelsOf(const AudioBufferList *list, HVChannel *ch, BOOL clear) {
    uint32_t n = 0;
    if (!list) return 0;
    for (UInt32 b = 0; b < list->mNumberBuffers; b++) {
        const AudioBuffer *buf = &list->mBuffers[b];
        if (!buf->mData || !buf->mNumberChannels) continue;
        if (clear) memset(buf->mData, 0, buf->mDataByteSize);
        for (UInt32 c = 0; c < buf->mNumberChannels && n < HV_MAX_CH; c++, n++) {
            ch[n].data = (float *)buf->mData + c;
            ch[n].stride = buf->mNumberChannels;
            ch[n].frames = buf->mDataByteSize / (UInt32)(sizeof(float) * buf->mNumberChannels);
        }
    }
    return n;
}

static OSStatus render(AudioObjectID dev, const AudioTimeStamp *now, const AudioBufferList *input,
                       const AudioTimeStamp *inTime, AudioBufferList *output,
                       const AudioTimeStamp *outTime, void *ctx) {
    HVChannel in[HV_MAX_CH], out[HV_MAX_CH];
    uint32_t nIn = channelsOf(input, in, NO), nOut = channelsOf(output, out, YES);
    float target[HV_SIDES];
    hv_targets(atomic_load_explicit(&gTarget, memory_order_relaxed),
               atomic_load_explicit(&gBalance, memory_order_relaxed), target);
    float peak = hv_render(in, nIn, out, nOut, gGain, target, gSmoothing, &gNight,
                           atomic_load_explicit(&gNightOn, memory_order_relaxed),
                           atomic_load_explicit(&gCutoff, memory_order_relaxed), &gLevel,
                           atomic_load_explicit(&gEvenOn, memory_order_relaxed),
                           atomic_load_explicit(&gEvenAmount, memory_order_relaxed));
    if (peak > atomic_load_explicit(&gPeak, memory_order_relaxed))
        atomic_store_explicit(&gPeak, peak, memory_order_relaxed);
    atomic_fetch_add_explicit(&gCallbacks, 1, memory_order_relaxed);
    return noErr;
}

#pragma mark - Saved settings, per display

static float savedLevel(NSString *uid) {
    NSNumber *n = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"levels"][uid];
    return n ? fminf(1, fmaxf(0, n.floatValue)) : 0.5f;   // new displays start at 50%
}

static float savedBalance(NSString *uid) {
    NSNumber *n = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"balances"][uid];
    return n ? fminf(1, fmaxf(-1, n.floatValue)) : 0;
}

static float nightMode(void) { return [NSUserDefaults.standardUserDefaults boolForKey:@"nightMode"] ? 1 : 0; }

static const double kCutoffLow = 40, kCutoffHigh = 300;      // Hz

static double nightCutoff(void) {
    double hz = [NSUserDefaults.standardUserDefaults doubleForKey:@"nightCutoff"];
    return hz > 0 ? fmin(kCutoffHigh, fmax(kCutoffLow, hz)) : 120;
}

static float evenOut(void) { return [NSUserDefaults.standardUserDefaults boolForKey:@"evenOut"] ? 1 : 0; }

static float evenAmount(void) {                              // 0 changes nothing, 1 is strong
    NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:@"evenAmount"];
    return [n isKindOfClass:NSNumber.class] ? fminf(1, fmaxf(0, n.floatValue)) : 0.5f;
}

// Night Mode schedule. Times are minutes after midnight.
static int scheduleTime(NSString *key, int fallback) {
    NSNumber *n = [NSUserDefaults.standardUserDefaults objectForKey:key];
    return [n isKindOfClass:NSNumber.class] ? ((n.intValue % 1440) + 1440) % 1440 : fallback;
}
static int nightStart(void) { return scheduleTime(@"nightStart", 22 * 60); }
static int nightEnd(void) { return scheduleTime(@"nightEnd", 7 * 60); }

// SCHEDULE-BEGIN
// The last time the clock showed this many minutes after midnight.
static time_t lastTime(int minutes, time_t now) {
    struct tm t;
    localtime_r(&now, &t);
    int day = t.tm_mday;
    for (int back = 0; ; back++) {
        t.tm_mday = day - back;
        t.tm_hour = minutes / 60; t.tm_min = minutes % 60; t.tm_sec = 0; t.tm_isdst = -1;
        struct tm copy = t;
        time_t then = mktime(&copy);
        if (then <= now || back == 2) return then;
    }
}

// Whether the schedule has something to do: 1 turn on, 0 turn off, -1 leave it alone. It acts once for
// each scheduled time, so a change made by hand lasts until the next one. A time that passed while
// the Mac was asleep or off is caught up with afterwards.
static int scheduleAction(int start, int end, time_t now, time_t handled) {
    if (start == end) return -1;
    time_t on = lastTime(start, now), off = lastTime(end, now);
    if (handled <= now && (on > off ? on : off) <= handled) return -1;
    return on > off;
}
// SCHEDULE-END

static void saveSetting(NSString *key, NSString *uid, float value) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *all = [([d dictionaryForKey:key] ?: @{}) mutableCopy];
    all[uid] = @(value);
    [d setObject:all forKey:key];
}

#pragma mark - Core Audio helpers

static AudioObjectPropertyAddress addr(AudioObjectPropertySelector s, AudioObjectPropertyScope scope) {
    return (AudioObjectPropertyAddress){ s, scope, kAudioObjectPropertyElementMain };
}

static OSStatus readProp(AudioObjectID obj, AudioObjectPropertySelector s,
                         AudioObjectPropertyScope scope, void *value, UInt32 size) {
    AudioObjectPropertyAddress a = addr(s, scope);
    return AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, value);
}

static NSString *readString(AudioObjectID obj, AudioObjectPropertySelector s) {
    CFStringRef str = NULL;
    if (readProp(obj, s, kAudioObjectPropertyScopeGlobal, &str, sizeof str) != noErr || !str) return nil;
    return CFBridgingRelease(str);
}

static AudioObjectID defaultOutput(void) {
    AudioObjectID dev = kAudioObjectUnknown;
    readProp(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice,
             kAudioObjectPropertyScopeGlobal, &dev, sizeof dev);
    return dev;
}

static BOOL hasHardwareVolume(AudioObjectID dev) {
    for (UInt32 el = 0; el <= 2; el++) {
        AudioObjectPropertyAddress a = { kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el };
        Boolean settable = false;
        if (AudioObjectHasProperty(dev, &a) &&
            AudioObjectIsPropertySettable(dev, &a, &settable) == noErr && settable) return YES;
    }
    return NO;
}

// Is another app sending sound to this device right now?
static BOOL othersPlaying(AudioObjectID dev, AudioObjectID me) {
    UInt32 running = 0;
    readProp(dev, kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioObjectPropertyScopeGlobal, &running, sizeof running);
    if (!running) return NO;                              // cheap check first
    AudioObjectID procs[256], devs[16];
    UInt32 size = sizeof procs;
    AudioObjectPropertyAddress list = addr(kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &list, 0, NULL, &size, procs)) return NO;
    for (UInt32 i = 0; i < size / sizeof procs[0]; i++) {
        UInt32 output = 0, n = sizeof devs;
        if (procs[i] == me) continue;
        readProp(procs[i], kAudioProcessPropertyIsRunningOutput, kAudioObjectPropertyScopeGlobal, &output, sizeof output);
        if (!output) continue;
        AudioObjectPropertyAddress d = addr(kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput);
        if (AudioObjectGetPropertyData(procs[i], &d, 0, NULL, &n, devs)) continue;
        for (UInt32 j = 0; j < n / sizeof devs[0]; j++) if (devs[j] == dev) return YES;
    }
    return NO;
}

static void note(NSString *text) {   // see README, Troubleshooting
    os_log(OS_LOG_DEFAULT, "HDMI Volume: %{public}@", text);
}

static BOOL isDisplay(AudioObjectID dev) {
    UInt32 t = 0;
    readProp(dev, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &t, sizeof t);
    return t == kAudioDeviceTransportTypeHDMI || t == kAudioDeviceTransportTypeDisplayPort;
}

// Each audio callback wakes the CPU, and frequent short wake-ups stop it reaching its
// low-power states. Ask for fewer, larger buffers: 2048 frames is about 43 ms at 48 kHz.
// The size is scaled by sample rate so that a buffer lasts equally long at 192 kHz.
static void useLargeBuffers(AudioObjectID dev, double rate) {
    NSInteger wanted = [NSUserDefaults.standardUserDefaults integerForKey:@"bufferFrames"];
    double at48k = wanted > 0 ? MIN(wanted, 8192) : 2048;
    UInt32 frames = (UInt32)(at48k * fmax(1, round(rate / 48000)));
    AudioValueRange range = {0};
    if (readProp(dev, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal, &range, sizeof range) == noErr
        && range.mMaximum > 0)
        frames = (UInt32)fmin(range.mMaximum, fmax(range.mMinimum, frames));
    AudioObjectPropertyAddress a = addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
    AudioObjectSetPropertyData(dev, &a, 0, NULL, sizeof frames, &frames);   // optional: ignore failure
}

static BOOL isFloatPCM(const AudioStreamBasicDescription *f) {
    return f->mFormatID == kAudioFormatLinearPCM && (f->mFormatFlags & kAudioFormatFlagIsFloat) &&
           f->mBitsPerChannel == 32;
}

#pragma mark - Engine (everything here runs on `queue`)

@interface Engine : NSObject
@property (nonatomic, readonly) dispatch_queue_t queue;
// Called on the main thread. uid is nil when no display is being controlled.
@property (nonatomic, copy) void (^onChange)(NSString *uid, NSString *name, NSString *problem);
@property (nonatomic, copy) void (^onSilence)(BOOL suspicious);
@property (nonatomic, copy) float (^gainForDevice)(NSString *uid);
- (void)begin;
- (void)restart;
- (void)willSleep;
- (void)didWake;
- (void)displayDidWake;
- (void)shutdown;
@end

@implementation Engine {
    AudioObjectID _device, _tap, _aggregate, _me;
    AudioDeviceIOProcID _proc;
    AudioStreamBasicDescription _format;
    AudioObjectPropertyListenerBlock _formatListener;
    dispatch_source_t _timer;
    uint64_t _generation, _lastCallbacks;
    int _failures, _silentTicks;
    BOOL _heardAudio, _suspicious, _asleep;
    int _asleepTicks, _stalledTicks, _repairs, _wakeTicks;
}

- (instancetype)init {
    if ((self = [super init])) _queue = dispatch_queue_create("hdmivolume.engine", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)begin {
    dispatch_async(_queue, ^{
        AudioObjectPropertySelector watched[] = { kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices };
        for (int i = 0; i < 2; i++) {
            AudioObjectPropertyAddress a = addr(watched[i], kAudioObjectPropertyScopeGlobal);
            AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a, self->_queue,
                ^(UInt32 n, const AudioObjectPropertyAddress *p) {
                    self->_failures = 0;
                    [self evaluateAfter:0.3];
                });
        }
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                                  2 * NSEC_PER_SEC, NSEC_PER_SEC / 2);
        dispatch_source_set_event_handler(self->_timer, ^{ [self checkForSilence]; });
        dispatch_resume(self->_timer);
        [self evaluate];
    });
}

- (void)restart {
    dispatch_async(_queue, ^{ self->_failures = 0; [self stop]; [self evaluate]; });
}

// Let go before sleep: a tap kept across it can come back dead yet still mute every app.
- (void)willSleep {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(_queue, ^{
        note(@"going to sleep");
        self->_asleep = YES;
        self->_asleepTicks = 0;
        [self stop];
        dispatch_semaphore_signal(done);
    });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
}

- (void)didWake {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), _queue, ^{ [self resume]; });
}

// Often only the display sleeps. Audio may still be playing, so don't interrupt it: just
// watch closely, and rebuild if sound has stopped getting through.
- (void)displayDidWake {
    dispatch_async(_queue, ^{
        note(@"display woke");
        self->_repairs = 0;
        self->_wakeTicks = 30;
    });
}

- (void)resume {
    note(@"awake, reconnecting");
    _asleep = NO;
    _failures = _repairs = 0;
    [self stop];
    [self evaluate];
}

- (void)shutdown {   // waits briefly; process exit releases the tap anyway
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(_queue, ^{ [self stop]; dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
}

- (void)evaluateAfter:(double)seconds {   // coalesces bursts of device notifications
    uint64_t g = ++_generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), _queue, ^{
        if (g == self->_generation) [self evaluate];
    });
}

- (void)evaluate {
    if (_asleep) return;
    AudioObjectID dev = defaultOutput();
    if (dev == kAudioObjectUnknown || !isDisplay(dev) || hasHardwareVolume(dev)) {
        if (_proc) note(@"output moved away from the display");
        _repairs = 0;
        [self stop];
        [self report:nil name:dev ? readString(dev, kAudioObjectPropertyName) : nil problem:nil];
        return;
    }
    if (_proc && dev == _device) {
        AudioStreamBasicDescription f = {0};
        readProp(dev, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, &f, sizeof f);
        if (f.mSampleRate == _format.mSampleRate && f.mChannelsPerFrame == _format.mChannelsPerFrame) return;
    }
    [self stop];
    NSString *name = readString(dev, kAudioObjectPropertyName) ?: @"Display";
    NSString *problem = [self start:dev];
    note(problem ? [NSString stringWithFormat:@"%@: %@", name, problem] : [@"controlling " stringByAppendingString:name]);
    if (problem) {
        [self stop];
        [self report:nil name:name problem:problem];
        if (++_failures <= 5) [self evaluateAfter:2];
        return;
    }
    _failures = 0;
    _wakeTicks = 30;            // watch closely for a minute: a TV can be slow to settle
    [self report:readString(dev, kAudioDevicePropertyDeviceUID) name:name problem:nil];
}

- (void)report:(NSString *)uid name:(NSString *)name problem:(NSString *)problem {
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onChange) self.onChange(uid, name, problem); });
}

// Returns nil on success, otherwise a message for the menu.
- (NSString *)start:(AudioObjectID)dev {
    NSString *uid = readString(dev, kAudioDevicePropertyDeviceUID);
    if (!uid) return @"The display's audio device has no identifier";

    // Our own playback must be excluded, or the tap would feed back into itself.
    pid_t pid = getpid();
    AudioObjectID me = kAudioObjectUnknown;
    UInt32 size = sizeof me;
    AudioObjectPropertyAddress a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject, kAudioObjectPropertyScopeGlobal);
    OSStatus err = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &me);
    if (err || me == kAudioObjectUnknown) return @"Core Audio isn't ready yet";
    _me = me;

    // Tapping this device only leaves audio going to any other device untouched.
    CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:@[ @(me) ]
                                                                andDeviceUID:uid withStream:0];
    desc.name = @"HDMI Volume";
    desc.privateTap = YES;
    desc.muteBehavior = CATapMutedWhenTapped;   // originals return if we stop or crash
    if ((err = AudioHardwareCreateProcessTap(desc, &_tap))) return [self fail:@"create tap" code:err];

    AudioStreamBasicDescription tapFormat = {0};
    _format = (AudioStreamBasicDescription){0};
    if ((err = readProp(_tap, kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, &tapFormat, sizeof tapFormat)))
        return [self fail:@"read tap format" code:err];
    if ((err = readProp(dev, kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, &_format, sizeof _format)))
        return [self fail:@"read display format" code:err];
    if (!isFloatPCM(&tapFormat) || !isFloatPCM(&_format))
        return @"Encoded (non-PCM) audio can't be scaled";

    // The tap and the output share the display's clock, so resampling isn't normally needed.
    BOOL drift = [NSUserDefaults.standardUserDefaults boolForKey:@"driftCorrection"];
    NSDictionary *config = @{
        @kAudioAggregateDeviceNameKey: @"HDMI Volume",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceMainSubDeviceKey: uid,
        @kAudioAggregateDeviceSubDeviceListKey: @[ @{ @kAudioSubDeviceUIDKey: uid } ],
        @kAudioAggregateDeviceTapListKey: @[ @{ @kAudioSubTapUIDKey: desc.UUID.UUIDString,
                                                @kAudioSubTapDriftCompensationKey: @(drift) } ],
        @kAudioAggregateDeviceTapAutoStartKey: @YES,
    };
    if ((err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config, &_aggregate)))
        return [self fail:@"create output" code:err];

    useLargeBuffers(_aggregate, _format.mSampleRate);

    float gain = self.gainForDevice(uid);
    float balance = savedBalance(uid);
    atomic_store(&gTarget, gain);
    atomic_store(&gBalance, balance);
    hv_targets(gain, balance, gGain);
    gSmoothing = hv_smoothing(_format.mSampleRate);
    atomic_store(&gNightOn, nightMode());
    atomic_store(&gCutoff, (float)nightCutoff());
    hv_night_setup(&gNight, _format.mSampleRate, nightCutoff(), nightMode());
    atomic_store(&gEvenOn, evenOut());
    atomic_store(&gEvenAmount, evenAmount());
    hv_level_setup(&gLevel, _format.mSampleRate, evenAmount() > 0 ? evenOut() : 0);
    atomic_store(&gPeak, 0);
    _lastCallbacks = atomic_load(&gCallbacks);
    _silentTicks = _stalledTicks = 0;

    if ((err = AudioDeviceCreateIOProcID(_aggregate, render, NULL, &_proc))) return [self fail:@"create callback" code:err];
    if ((err = AudioDeviceStart(_aggregate, _proc))) return [self fail:@"start audio" code:err];

    _device = dev;
    __weak Engine *weak = self;
    _formatListener = ^(UInt32 n, const AudioObjectPropertyAddress *p) { [weak evaluateAfter:0.3]; };
    AudioObjectPropertyAddress f = addr(kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput);
    AudioObjectAddPropertyListenerBlock(dev, &f, _queue, _formatListener);
    return nil;
}

- (NSString *)fail:(NSString *)step code:(OSStatus)err {
    return [NSString stringWithFormat:@"Couldn't %@ (error %d)", step, (int)err];
}

- (void)stop {
    if (_formatListener) {
        AudioObjectPropertyAddress f = addr(kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput);
        AudioObjectRemovePropertyListenerBlock(_device, &f, _queue, _formatListener);
        _formatListener = nil;
    }
    if (_proc) {
        AudioDeviceStop(_aggregate, _proc);
        AudioDeviceDestroyIOProcID(_aggregate, _proc);
        _proc = NULL;
    }
    if (_aggregate) { AudioHardwareDestroyAggregateDevice(_aggregate); _aggregate = 0; }
    if (_tap) { AudioHardwareDestroyProcessTap(_tap); _tap = 0; }
    _device = kAudioObjectUnknown;
}

// Without permission macOS reports success but delivers only zeros, so flag a stream
// that is running yet has never carried sound. It may be real silence: hint, don't act.
- (void)checkForSilence {
    if (_asleep && ++_asleepTicks >= 15) { [self resume]; return; }   // sleep was cancelled
    if (!_proc) return;
    uint64_t calls = atomic_load(&gCallbacks);
    BOOL flowing = calls != _lastCallbacks;
    _lastCallbacks = calls;
    BOOL suspicious = NO;
    if (_wakeTicks > 0) _wakeTicks--;
    if (atomic_exchange(&gPeak, 0) > 0) { _heardAudio = YES; _silentTicks = _stalledTicks = _repairs = 0; }
    else {
        if (flowing) _silentTicks++;
        // Another app is playing but nothing reaches us. Just after connecting or waking, a
        // stream of pure silence counts too; at other times that is normal, so it's left alone.
        BOOL stuck = (!flowing || (_wakeTicks > 0 && _heardAudio)) && othersPlaying(_device, _me);
        _stalledTicks = stuck ? _stalledTicks + 1 : 0;
        if (_stalledTicks >= 3 && _repairs < 4) {
            _repairs++;
            note(flowing ? @"only silence is getting through, rebuilding" : @"audio has stalled, rebuilding");
            [self stop];
            [self evaluate];
            return;
        }
    }
    suspicious = !_heardAudio && _silentTicks >= 3;
    if (suspicious == _suspicious) return;
    _suspicious = suspicious;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.onSilence) self.onSilence(suspicious); });
}
@end

#pragma mark - Volume keys

// macOS draws its own volume bar whenever it sees a volume key. While we control a display, the
// keys are remapped to F18-F20 and picked up as ordinary shortcuts, so macOS never sees them.
// Neither step needs a permission. If any of it fails, the passive monitor in App still works.
// Both are for the main thread only.
static BOOL gKeysOurs = NO;    // YES while macOS isn't showing its own bar
static BOOL gKeysBusy = NO;    // YES while another app has remapped the volume keys

static const uint64_t kKeyFrom[3] = { 0xC000000E9, 0xC000000EA, 0xC000000E2 };   // up, down, mute
static const uint64_t kKeyTo[3]   = { 0x70000006D, 0x70000006E, 0x70000006F };   // F18, F19, F20

@interface VolumeKeys : NSObject
@property (nonatomic, copy) void (^onKey)(int key, BOOL repeat, BOOL fine);      // key: 0 up, 1 down, 7 mute
@property (nonatomic, copy) void (^onStatus)(void);                              // gKeysOurs or gKeysBusy changed
- (void)setActive:(BOOL)active;                                                  // safe to repeat: also retries
- (void)releaseAndWait;
@end

@implementation VolumeKeys {
    dispatch_queue_t _queue;
    EventHotKeyRef _hotKeys[9];
    EventHandlerRef _handler;
    NSTimer *_repeat;
    uint64_t _generation;
    NSString *_outcome;      // _queue only: the last thing logged
}

static OSStatus onHotKey(EventHandlerCallRef next, EventRef event, void *ctx) {
    EventHotKeyID hk = {0};
    GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL, sizeof hk, NULL, &hk);
    if (hk.signature != 'HDMV') return eventNotHandledErr;
    [(__bridge VolumeKeys *)ctx hotKey:hk.id pressed:GetEventKind(event) == kEventHotKeyPressed];
    return noErr;
}

- (instancetype)init {
    if ((self = [super init])) _queue = dispatch_queue_create("hdmivolume.keys", DISPATCH_QUEUE_SERIAL);
    return self;
}

- (void)hotKey:(UInt32)number pressed:(BOOL)pressed {
    [_repeat invalidate];
    _repeat = nil;
    if (!pressed) return;
    int key = (int[]){ 0, 1, 7 }[number % 3];
    BOOL fine = number >= 6;
    self.onKey(key, NO, fine);
    if (key == 7) return;
    // Shortcuts don't repeat by themselves, so follow the user's keyboard repeat settings.
    __weak VolumeKeys *weak = self;
    __block int left = 200;                  // stop even if the key release is never seen
    _repeat = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:NSEvent.keyRepeatDelay]
        interval:fmax(0.03, NSEvent.keyRepeatInterval) repeats:YES block:^(NSTimer *t) {
            VolumeKeys *v = weak;
            if (!v || left-- <= 0) { [t invalidate]; return; }
            v.onKey(key, YES, fine);
        }];
    [NSRunLoop.mainRunLoop addTimer:_repeat forMode:NSRunLoopCommonModes];
}

- (BOOL)registerHotKeys {
    if (_hotKeys[0]) return YES;
    if (!_handler) {
        EventTypeSpec types[2] = { { kEventClassKeyboard, kEventHotKeyPressed }, { kEventClassKeyboard, kEventHotKeyReleased } };
        InstallEventHandler(GetEventDispatcherTarget(), onHotKey, 2, types, (__bridge void *)self, &_handler);
    }
    UInt32 codes[3] = { kVK_F18, kVK_F19, kVK_F20 }, mods[3] = { 0, shiftKey, shiftKey | optionKey };
    for (UInt32 i = 0; i < 9; i++) {
        EventHotKeyID hk = { 'HDMV', i };
        if (RegisterEventHotKey(codes[i % 3], mods[i / 3], hk, GetEventDispatcherTarget(), 0, &_hotKeys[i]) != noErr) {
            _hotKeys[i] = NULL;
            [self unregisterHotKeys];
            return NO;
        }
    }
    return YES;
}

- (void)unregisterHotKeys {
    [_repeat invalidate];
    _repeat = nil;
    for (int i = 0; i < 9; i++) if (_hotKeys[i]) { UnregisterEventHotKey(_hotKeys[i]); _hotKeys[i] = NULL; }
}

static NSString *const kSrc = @"HIDKeyboardModifierMappingSrc", *const kDst = @"HIDKeyboardModifierMappingDst";

typedef struct { int ours, busy; } KeyResult;    // number of keyboards

// Adds or removes our three entries on each keyboard separately, using the interface described in
// Apple's Technical Note TN2450. Other entries, such as another app's brightness keys, stay as
// they are, and a keyboard whose volume keys someone else has remapped isn't touched.
static KeyResult mapKeys(BOOL on) {
    KeyResult result = { 0, 0 };
    IOHIDEventSystemClientRef client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault);
    if (!client) return result;
    CFStringRef property = (__bridge CFStringRef)@"UserKeyMapping";
    NSArray *services = CFBridgingRelease(IOHIDEventSystemClientCopyServices(client));
    for (id item in services) {
        IOHIDServiceClientRef service = (__bridge IOHIDServiceClientRef)item;
        if (!IOHIDServiceClientConformsTo(service, 0x01, 0x06) &&          // keyboard
            !IOHIDServiceClientConformsTo(service, 0x0C, 0x01)) continue;  // media keys
        id current = CFBridgingRelease(IOHIDServiceClientCopyProperty(service, property));
        if (current && ![current isKindOfClass:NSArray.class]) continue;   // never overwrite what we can't read
        NSMutableArray *wanted = [NSMutableArray new];
        int ours = 0;
        BOOL taken = NO;
        for (NSDictionary *entry in (NSArray *)current) {
            uint64_t from = [entry[kSrc] unsignedLongLongValue], to = [entry[kDst] unsignedLongLongValue];
            BOOL mine = NO;
            for (int i = 0; i < 3; i++) if (from == kKeyFrom[i]) { if (to == kKeyTo[i]) mine = YES; else taken = YES; }
            if (mine) ours++; else [wanted addObject:entry];
        }
        if (taken) result.busy++;
        BOOL want = on && !taken;
        if (want) for (int i = 0; i < 3; i++) [wanted addObject:@{ kSrc: @(kKeyFrom[i]), kDst: @(kKeyTo[i]) }];
        if (ours != (want ? 3 : 0) &&
            !IOHIDServiceClientSetProperty(service, property, (__bridge CFArrayRef)wanted)) continue;
        if (want) result.ours++;
    }
    CFRelease(client);
    return result;
}

- (void)setActive:(BOOL)active {
    uint64_t g = ++_generation;
    BOOL on = active && [self registerHotKeys];              // ready to catch the keys before moving them
    if (!on) [self unregisterHotKeys];
    dispatch_async(_queue, ^{
        KeyResult k = mapKeys(on);
        NSString *outcome = !on ? @"volume keys are with macOS" : k.busy ? @"another app has remapped the volume keys"
                          : k.ours ? @"volume keys taken over" : @"macOS didn't accept the volume key change";
        if (![outcome isEqualToString:self->_outcome]) note(outcome);
        self->_outcome = outcome;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g != self->_generation) return;
            BOOL ours = on && k.ours && !k.busy, busy = on && k.busy;
            if (ours == gKeysOurs && busy == gKeysBusy) return;
            gKeysOurs = ours;
            gKeysBusy = busy;
            if (self.onStatus) self.onStatus();
        });
    });
}

- (void)releaseAndWait {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(_queue, ^{ mapKeys(NO); dispatch_semaphore_signal(done); });
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
}
@end

#pragma mark - On-screen level

// A plain rounded bar: accent-coloured fill on a faint track, with no border.
@interface LevelBar : NSView
@property (nonatomic) double value;   // 0...1
@end

@implementation LevelBar
- (void)setValue:(double)value { _value = fmin(1, fmax(0, value)); self.needsDisplay = YES; }
- (void)drawRect:(NSRect)dirty {
    NSRect r = self.bounds;
    CGFloat radius = r.size.height / 2;
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [[NSColor.whiteColor colorWithAlphaComponent:0.45] setFill];
    [track fill];
    if (_value <= 0) return;
    [track addClip];                  // keeps low levels inside the rounded end
    r.size.width *= _value;
    [NSColor.controlAccentColor setFill];
    NSRectFill(r);
}
@end

// macOS greys a slider's fill inside a menu, so draw the bar here. The knob stays standard.
@interface AccentSliderCell : NSSliderCell
@property (nonatomic) BOOL fromCentre;   // for balance: fill outwards from the middle
@end

@implementation AccentSliderCell
- (void)drawBarInside:(NSRect)r flipped:(BOOL)flipped {
    CGFloat radius = r.size.height / 2;
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [[NSColor.labelColor colorWithAlphaComponent:0.15] setFill];
    [track fill];
    if (!self.enabled) return;
    [NSGraphicsContext saveGraphicsState];
    [track addClip];
    CGFloat knob = NSMidX([self knobRectFlipped:flipped]), from = _fromCentre ? NSMidX(r) : r.origin.x;
    r.origin.x = fmin(from, knob);
    r.size.width = fabs(knob - from);
    [NSColor.controlAccentColor setFill];
    NSRectFill(r);
    [NSGraphicsContext restoreGraphicsState];
}
@end

typedef NS_ENUM(NSInteger, BarPosition) {   // saved by number: add new ones at the end
    BarLowerMiddle, BarLowerLeft, BarLowerRight, BarTopMiddle, BarTopLeft, BarTopRight, BarPositions
};
static NSString *const kBarPosition = @"barPosition";

static BarPosition barPosition(void) {
    NSInteger p = [NSUserDefaults.standardUserDefaults integerForKey:kBarPosition];
    return p > 0 && p < BarPositions ? p : BarLowerMiddle;
}

// The top positions leave room for macOS's own volume bar unless we've hidden it.
static NSPoint barOrigin(NSRect screen, NSRect visible, NSSize bar, BarPosition p) {
    BOOL top = p >= BarTopMiddle;
    CGFloat x = NSMidX(screen) - bar.width / 2;
    if (p == BarLowerLeft || p == BarTopLeft) x = NSMinX(visible) + 24;
    if (p == BarLowerRight || p == BarTopRight) x = NSMaxX(visible) - bar.width - 24;
    return NSMakePoint(x, top ? NSMaxY(visible) - bar.height - (gKeysOurs ? 8 : 90) : NSMinY(screen) + 140);
}

@interface HUD : NSObject
- (void)showLevel:(float)level muted:(BOOL)muted;
@end

// Sized and shaped like the macOS volume display. The margin gives the glass edge room,
// so the window doesn't clip the rounded ends.
static const CGFloat kBarWidth = 307, kBarHeight = 65, kBarMargin = 16;

// Where the Liquid Glass slider in System Settings sits: 0 is clearest, 1 most opaque.
// The key is undocumented, so if it's missing assume opaque, which is readable everywhere.
static double glassTint(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:@"NSGlassTintAmount"];
    return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : 1;
}

@implementation HUD { NSPanel *_panel; NSView *_glass; NSImageView *_icon; LevelBar *_bar; uint64_t _token; }

// Liquid Glass on macOS 26 and later. It's looked up by name so that the app still builds
// with older developer tools, and earlier systems get the classic blurred material.
- (NSView *)backgroundWithContent:(NSView *)content {
    NSRect r = content.frame;
    CGFloat radius = r.size.height / 2;
    Class glassClass = NSClassFromString(@"NSGlassEffectView");
    if ([glassClass instancesRespondToSelector:@selector(setContentView:)] &&
        [glassClass instancesRespondToSelector:NSSelectorFromString(@"setCornerRadius:")]) {
        NSView *glass = [[glassClass alloc] initWithFrame:r];
        [glass setValue:@(radius) forKey:@"cornerRadius"];
        [glass setValue:content forKey:@"contentView"];
        if ([glassClass instancesRespondToSelector:NSSelectorFromString(@"setStyle:")]) _glass = glass;
        _panel.hasShadow = NO;        // glass draws its own edge
        return glass;
    }
    NSVisualEffectView *blur = [[NSVisualEffectView alloc] initWithFrame:r];
    blur.material = NSVisualEffectMaterialHUDWindow;
    blur.state = NSVisualEffectStateActive;
    // Mask the material itself: clipping only its layer can leave light corners.
    blur.maskImage = [NSImage imageWithSize:r.size flipped:NO drawingHandler:^BOOL(NSRect m) {
        [NSColor.blackColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:m xRadius:radius yRadius:radius] fill];
        return YES;
    }];
    [blur addSubview:content];
    return blur;
}

- (void)build {
    NSRect r = NSMakeRect(0, 0, kBarWidth, kBarHeight);
    NSRect window = NSMakeRect(0, 0, kBarWidth + 2 * kBarMargin, kBarHeight + 2 * kBarMargin);
    _panel = [[NSPanel alloc] initWithContentRect:window
                                       styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                         backing:NSBackingStoreBuffered defer:NO];
    _panel.releasedWhenClosed = NO;
    _panel.level = NSScreenSaverWindowLevel;
    _panel.opaque = NO;
    _panel.backgroundColor = NSColor.clearColor;
    _panel.ignoresMouseEvents = YES;
    _panel.hidesOnDeactivate = NO;
    _panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    // Dark glass, whatever the system theme: light glass adds a white haze that macOS's bar lacks.
    _panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    NSView *content = [[NSView alloc] initWithFrame:r];
    _icon = [[NSImageView alloc] initWithFrame:NSMakeRect(17, 12, 44, 41)];
    _icon.imageAlignment = NSImageAlignLeft;          // the speaker stays put as waves come and go
    _icon.contentTintColor = NSColor.whiteColor;
    _bar = [[LevelBar alloc] initWithFrame:NSMakeRect(62.5, 30.5, 214, 4)];
    [content addSubview:_icon];
    [content addSubview:_bar];
    NSView *background = [self backgroundWithContent:content];
    background.frame = NSMakeRect(kBarMargin, kBarMargin, kBarWidth, kBarHeight);
    NSView *root = [[NSView alloc] initWithFrame:window];
    [root addSubview:background];
    _panel.contentView = root;
}

- (void)showLevel:(float)level muted:(BOOL)muted {
    if (!_panel) [self build];
    // Measured against macOS's own bar. The clear style (1) has the closest colours but looks the
    // same at every slider setting; near the see-through end the regular style (0) is as close
    // and, like macOS, blurs less.
    [_glass setValue:glassTint() < 0.25 ? @0 : @1 forKey:@"style"];
    NSString *symbol = muted || level <= 0 ? @"speaker.slash.fill" : level <= 0.34f ? @"speaker.wave.1.fill"
                     : level <= 0.67f ? @"speaker.wave.2.fill" : @"speaker.wave.3.fill";
    NSImageSymbolConfiguration *size = [NSImageSymbolConfiguration configurationWithPointSize:26 weight:NSFontWeightRegular];
    _icon.image = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:@"Volume"]
                   imageWithSymbolConfiguration:size];
    _bar.value = muted ? 0 : level;
    NSScreen *screen = NSScreen.mainScreen;
    NSPoint o = barOrigin(screen.frame, screen.visibleFrame, NSMakeSize(kBarWidth, kBarHeight), barPosition());
    [_panel setFrameOrigin:NSMakePoint(o.x - kBarMargin, o.y - kBarMargin)];
    [_panel orderFrontRegardless];
    [_panel invalidateShadow];
    uint64_t t = ++_token;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (t != self->_token) return;
        // Start afresh next time: a reused window can stay tied to one desktop (Space), and
        // then never appear on the others.
        [self->_panel orderOut:nil];
        self->_panel = nil;
        self->_glass = nil;
    });
}
@end

#pragma mark - Black screen (main thread)

// Covers chosen displays in black while sound keeps playing, for a TV that's only there for its audio.
// It has to stay awake to pass the sound on, so this also stops displays sleeping.
// While another display is still in use, typing and clicking there work as usual, and a click on the
// black display brings it back. If every display is black, any key or click brings them all back.
@interface BlackView : NSView
@end

@implementation BlackView
- (void)drawRect:(NSRect)dirty { [NSColor.blackColor setFill]; NSRectFill(dirty); }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)resetCursorRects {                     // an empty picture for a pointer
    NSImage *nothing = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
    [self addCursorRect:self.bounds cursor:[[NSCursor alloc] initWithImage:nothing hotSpot:NSMakePoint(0, 0)]];
}
@end

@interface BlackWindow : NSPanel
@property (nonatomic, copy) void (^onInput)(void);
@property (nonatomic) BOOL takesKeys;
@end

@implementation BlackWindow
- (BOOL)canBecomeKeyWindow { return _takesKeys; }
- (void)sendEvent:(NSEvent *)e {
    if (e.type == NSEventTypeKeyDown || e.type == NSEventTypeLeftMouseDown || e.type == NSEventTypeRightMouseDown) {
        // Let go of the window after it has finished with this event.
        dispatch_async(dispatch_get_main_queue(), ^{ if (self.onInput) self.onInput(); });
        return;
    }
    [super sendEvent:e];
}
@end

static CGDirectDisplayID displayOf(NSScreen *s) { return [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue]; }

@interface BlackScreen : NSObject
@property (nonatomic, copy) void (^onChange)(void);
- (BOOL)covers:(CGDirectDisplayID)display;
- (BOOL)active;
- (void)toggle:(CGDirectDisplayID)display;
- (void)willSleep;
- (void)didWake;
- (void)end;
@end

@implementation BlackScreen {
    NSMutableDictionary<NSNumber *, BlackWindow *> *_windows;
    BOOL _everything;                                      // no display left to see
    BOOL _asleep;
    IOPMAssertionID _awake;
    NSRunningApplication *_previous;
}

- (instancetype)init {
    if ((self = [super init])) {
        _windows = [NSMutableDictionary new];
        __weak BlackScreen *weak = self;
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification
            object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { [weak displaysChanged]; }];
    }
    return self;
}

- (BOOL)covers:(CGDirectDisplayID)display { return _windows[@(display)] != nil; }
- (BOOL)active { return _windows.count > 0; }

- (BOOL)coversEverything {
    for (NSScreen *s in NSScreen.screens) if (![self covers:displayOf(s)]) return NO;
    return YES;
}

- (void)toggle:(CGDirectDisplayID)display {
    if ([self covers:display]) {
        if (_everything) { [self end]; return; }
        [_windows[@(display)] orderOut:nil];
        [_windows removeObjectForKey:@(display)];
        [self update];
        return;
    }
    for (NSScreen *s in NSScreen.screens) {
        if (displayOf(s) != display) continue;
        // Non-activating, so that a click on it doesn't take you out of the app you're using.
        BlackWindow *w = [[BlackWindow alloc] initWithContentRect:s.frame
            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];
        w.releasedWhenClosed = NO;
        w.hidesOnDeactivate = NO;
        w.hasShadow = NO;
        w.opaque = YES;
        w.backgroundColor = NSColor.blackColor;
        w.level = CGShieldingWindowLevel();                // above the menu bar, notifications and full-screen video
        w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
        w.contentView = [[BlackView alloc] initWithFrame:NSMakeRect(0, 0, s.frame.size.width, s.frame.size.height)];
        __weak BlackScreen *weak = self;
        w.onInput = ^{ if ([weak covers:display]) [weak toggle:display]; };
        [w setFrame:s.frame display:YES];
        [w orderFrontRegardless];
        _windows[@(display)] = w;
        [self update];
        return;
    }
}

- (void)update {
    if (self.active && !_awake &&
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                                    CFSTR("HDMI Volume: black screen, sound still playing"), &_awake) != kIOReturnSuccess) _awake = 0;
    if (!self.active && _awake) { IOPMAssertionRelease(_awake); _awake = 0; }

    BOOL everything = self.active && [self coversEverything];
    for (BlackWindow *w in _windows.allValues) w.takesKeys = everything;
    if (everything && !_everything) {
        _previous = NSWorkspace.sharedWorkspace.frontmostApplication;
        [NSApp activateIgnoringOtherApps:YES];             // to receive key presses and hide the pointer
        [_windows.allValues.firstObject makeKeyAndOrderFront:nil];
    }
    _everything = everything;
    note([NSString stringWithFormat:@"black screen on %lu display(s), all %d, kept awake %d",
          (unsigned long)_windows.count, everything, _awake != 0]);
    if (_onChange) _onChange();
}

// Stay black while the Mac goes to sleep, so the picture doesn't flash up in a dark room,
// and bring it back on waking.
- (void)willSleep { _asleep = self.active; }
- (void)didWake { if (_asleep) [self end]; }

- (void)end {
    _asleep = NO;
    if (!self.active) return;
    for (BlackWindow *w in _windows.allValues) [w orderOut:nil];
    [_windows removeAllObjects];
    if (NSApp.active && _previous) {                       // back to what was in front before
        [NSApp yieldActivationToApplication:_previous];
        [_previous activateWithOptions:0];
    }
    _previous = nil;
    [self update];
}

// A display was connected, disconnected or changed size.
- (void)displaysChanged {
    if (!self.active || _asleep) return;                   // displays come and go around sleep
    NSMutableSet<NSNumber *> *present = [NSMutableSet new];
    for (NSScreen *s in NSScreen.screens) {
        [present addObject:@(displayOf(s))];
        [_windows[@(displayOf(s))] setFrame:s.frame display:YES];
    }
    for (NSNumber *display in _windows.allKeys) {
        if ([present containsObject:display]) continue;
        [_windows[display] orderOut:nil];
        [_windows removeObjectForKey:display];
    }
    // Never leave only black displays because the one in use was unplugged.
    if (self.active && !_everything && [self coversEverything]) [self end];
    else [self update];
}
@end

#pragma mark - Menu rows

// An ordinary menu item closes the menu when chosen. This looks like one but leaves the menu open,
// so several settings can be changed in one go. The tick is on the right: macOS doesn't make
// room on the left for ticks it didn't draw.
@interface MenuRow : NSView
@property (nonatomic) BOOL on, enabled;
@property (nonatomic) NSInteger number;
@property (nonatomic, copy) NSString *title;
- (instancetype)initWithTitle:(NSString *)title target:(id)target action:(SEL)action;
@end

@implementation MenuRow { __weak id _target; SEL _action; BOOL _hovered; NSImageView *_tick; }

- (instancetype)initWithTitle:(NSString *)title target:(id)target action:(SEL)action {
    CGFloat width = ceil([title sizeWithAttributes:@{ NSFontAttributeName: [NSFont menuFontOfSize:0] }].width) + 60;
    if ((self = [super initWithFrame:NSMakeRect(0, 0, fmax(150, width), 24)])) {
        _title = [title copy];
        _target = target;
        _action = action;
        _enabled = YES;
        self.autoresizingMask = NSViewWidthSizable;
        _tick = [[NSImageView alloc] initWithFrame:NSMakeRect(self.bounds.size.width - 32, 4, 16, 16)];
        _tick.image = [NSImage imageWithSystemSymbolName:@"checkmark" accessibilityDescription:nil];
        _tick.autoresizingMask = NSViewMinXMargin;
        _tick.hidden = YES;
        [self addSubview:_tick];
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
    return self;
}

- (void)setTitle:(NSString *)title { _title = [title copy]; self.needsDisplay = YES; }
- (void)setOn:(BOOL)on { _on = on; _tick.hidden = !on; }
- (void)setEnabled:(BOOL)enabled { _enabled = enabled; self.needsDisplay = YES; }
- (void)setHovered:(BOOL)hovered { _hovered = hovered; self.needsDisplay = YES; }
- (void)mouseEntered:(NSEvent *)e { [self setHovered:YES]; }
- (void)mouseExited:(NSEvent *)e { [self setHovered:NO]; }
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self setHovered:NO]; }   // the menu opened or closed
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }

- (void)choose { if (_enabled) [NSApp sendAction:_action to:_target from:self]; }
- (void)mouseUp:(NSEvent *)e {
    if (NSPointInRect([self convertPoint:e.locationInWindow fromView:nil], self.bounds)) [self choose];
}

- (void)drawRect:(NSRect)dirty {
    BOOL lit = _hovered && _enabled;
    if (lit) {
        [NSColor.controlAccentColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 5, 0) xRadius:7 yRadius:7] fill];
    }
    NSColor *color = lit ? NSColor.selectedMenuItemTextColor : _enabled ? NSColor.labelColor : NSColor.disabledControlTextColor;
    _tick.contentTintColor = color;
    NSDictionary *style = @{ NSFontAttributeName: [NSFont menuFontOfSize:0], NSForegroundColorAttributeName: color };
    [_title drawAtPoint:NSMakePoint(16, (self.bounds.size.height - [_title sizeWithAttributes:style].height) / 2) withAttributes:style];
}

// VoiceOver: a tick box it can read and press.
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityCheckBoxRole; }
- (NSString *)accessibilityLabel { return _title; }
- (id)accessibilityValue { return @(_on); }
- (BOOL)isAccessibilityEnabled { return _enabled; }
- (BOOL)accessibilityPerformPress { [self choose]; return _enabled; }
@end

// Lies over a slider and does the dragging. In a menu, the slider's own dragging can't pick the knob
// up again once it reaches either end. The slider still draws itself and answers VoiceOver.
@interface SliderGrip : NSView
- (instancetype)initWithSlider:(NSSlider *)slider;
@end

@implementation SliderGrip { __weak NSSlider *_slider; }

- (instancetype)initWithSlider:(NSSlider *)slider {
    if ((self = [super initWithFrame:slider.frame])) {
        _slider = slider;
        self.autoresizingMask = slider.autoresizingMask;
    }
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (BOOL)isAccessibilityElement { return NO; }

- (void)mouseDown:(NSEvent *)e {
    NSSlider *s = _slider;
    if (!s.enabled) return;
    NSRect knob = [(NSSliderCell *)s.cell knobRectFlipped:s.isFlipped];
    CGFloat travel = self.bounds.size.width - knob.size.width;
    if (travel <= 0) return;
    // Hold the knob where it was picked up. A click elsewhere on the bar brings its middle to the pointer.
    CGFloat at = [self convertPoint:e.locationInWindow fromView:nil].x;
    CGFloat hold = at >= knob.origin.x && at <= NSMaxX(knob) ? at - knob.origin.x : knob.size.width / 2;
    while (e && e.type != NSEventTypeLeftMouseUp) {
        CGFloat x = [self convertPoint:e.locationInWindow fromView:nil].x - hold;
        s.doubleValue = s.minValue + (s.maxValue - s.minValue) * fmin(1, fmax(0, x / travel));
        [s sendAction:s.action to:s.target];
        e = [self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp];
    }
}
@end

#pragma mark - App (main thread)

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation App {
    Engine *_engine;
    HUD *_hud;
    BlackScreen *_black;
    VolumeKeys *_volumeKeys;
    dispatch_source_t _terminate;
    BOOL _sessionInactive;
    NSStatusItem *_item;
    NSMenu *_menu, *_quickMenu;                            // left click, right click
    NSMenuItem *_status, *_permission, *_keysBusy;
    MenuRow *_mute, *_night, *_even, *_hideMac, *_login;
    NSMutableArray<MenuRow *> *_positions;
    NSSlider *_slider, *_balanceSlider, *_cutoffSlider, *_evenSlider;
    NSTextField *_balanceText, *_cutoffText, *_evenText;
    NSMenuItem *_cutoffRow, *_evenRow;
    // The same controls again for the quick menu, because a view can only be in one menu.
    NSMenuItem *_quickStatus, *_quickCutoffRow, *_quickEvenRow;
    NSSlider *_quickSlider, *_quickCutoffSlider, *_quickEvenSlider;
    NSTextField *_quickCutoffText, *_quickEvenText;
    MenuRow *_quickNight, *_quickEven;
    NSMenuItem *_blackItem, *_scheduleItem;
    NSMutableArray<MenuRow *> *_blackRows;
    MenuRow *_schedule, *_scheduleEven;
    NSSlider *_startSlider, *_endSlider;
    NSTextField *_startText, *_endText;
    NSTimer *_scheduleTimer;
    BOOL _scheduleEdited;
    NSString *_uid, *_name, *_problem;
    _Atomic BOOL _muted;
    float _level, _balance;
    BOOL _suspicious;
    id _globalKeys, _localKeys;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    _level = 0.5f;
    _hud = [HUD new];
    _black = [BlackScreen new];
    __weak App *me = self;
    _black.onChange = ^{ [me refresh]; };
    [self buildMenu];

    _engine = [Engine new];
    __weak App *weak = self;
    _engine.gainForDevice = ^float(NSString *uid) {
        App *s = weak;
        return (s && s->_muted) ? 0 : hv_gain(savedLevel(uid));
    };
    _engine.onChange = ^(NSString *uid, NSString *name, NSString *problem) { [weak device:uid name:name problem:problem]; };
    _engine.onSilence = ^(BOOL s) { [weak silence:s]; };
    [_engine begin];

    NSNotificationCenter *power = NSWorkspace.sharedWorkspace.notificationCenter;
    [power addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { [a->_black willSleep]; [a->_engine willSleep]; } }];
    [power addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { [a->_black didWake]; [a->_engine didWake]; [a runSchedule]; } }];
    [power addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { [a->_black didWake]; [a->_engine displayDidWake]; } }];

    [self watchVolumeKeys];
    _volumeKeys = [VolumeKeys new];
    _volumeKeys.onKey = ^(int key, BOOL repeat, BOOL fine) { [weak handleKey:key repeat:repeat fine:fine]; };
    _volumeKeys.onStatus = ^{ [weak refresh]; };
    [self updateKeys];                                        // also clears up after a crash
    // If the app that had the volume keys quits, take them back.
    [power addObserverForName:NSWorkspaceDidTerminateApplicationNotification object:nil queue:NSOperationQueue.mainQueue
                   usingBlock:^(NSNotification *n) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [weak updateKeys]; });
    }];
    // Remapped keys affect every account, so give them back while another user is on screen.
    [power addObserverForName:NSWorkspaceSessionDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { a->_sessionInactive = YES; [a->_black end]; [a updateKeys]; } }];
    [power addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { a->_sessionInactive = NO; [a updateKeys]; } }];
    [self startSchedule];
    // The installer stops the app with SIGTERM. Quit properly, so the keys are given back.
    signal(SIGTERM, SIG_IGN);
    _terminate = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_terminate, ^{ [NSApp terminate:nil]; });
    dispatch_resume(_terminate);
}

- (void)updateKeys {
    [_volumeKeys setActive:_uid && !_sessionInactive &&
        ![NSUserDefaults.standardUserDefaults boolForKey:@"showMacBar"]];
}

- (void)toggleMacBar:(id)sender {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:![d boolForKey:@"showMacBar"] forKey:@"showMacBar"];
    [self updateKeys];
    [self refresh];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    [_volumeKeys releaseAndWait];
    [_engine shutdown];
}

#pragma mark Volume

- (void)device:(NSString *)uid name:(NSString *)name problem:(NSString *)problem {
    _uid = uid; _name = name; _problem = problem;
    if (uid) { _level = savedLevel(uid); _balance = savedBalance(uid); }
    [self apply];
    [self updateKeys];
}

- (void)silence:(BOOL)suspicious {
    if (suspicious != _suspicious) { _suspicious = suspicious; [self refresh]; }
}

- (void)apply {
    if (_uid) {
        atomic_store(&gTarget, _muted ? 0 : hv_gain(_level));
        atomic_store(&gBalance, _balance);
    }
    [self refresh];
}

- (void)setLevel:(float)level {
    if (!_uid) return;
    _level = fminf(1, fmaxf(0, level));
    _muted = NO;
    saveSetting(@"levels", _uid, _level);
    [self apply];
}

- (void)handleKey:(int)key repeat:(BOOL)repeat fine:(BOOL)fine {
    if (!_uid || (key != 0 && key != 1 && key != 7)) return;
    if (key == 7) { if (!repeat) [self toggleMute:nil]; }
    else {
        float step = fine ? 1.0f / 64 : 1.0f / 16;                // same steps as macOS
        [self setLevel:roundf(_level / step + (key == 0 ? 1 : -1)) * step];
    }
    [_hud showLevel:_level muted:_muted];
}

- (void)toggleMute:(id)sender { _muted = !_muted; [self apply]; }
- (void)slide:(NSSlider *)s { [self setLevel:s.floatValue]; }
- (void)slideBalance:(NSSlider *)s {
    if (!_uid) return;
    float b = fminf(1, fmaxf(-1, s.floatValue));
    _balance = fabsf(b) < 0.05f ? 0 : b;                  // snap to the middle
    saveSetting(@"balances", _uid, _balance);
    [self apply];
}
- (void)choosePosition:(MenuRow *)row {
    [NSUserDefaults.standardUserDefaults setInteger:row.number forKey:kBarPosition];
    [self refresh];
    [_hud showLevel:_level muted:_muted];                 // show it there straight away
}
- (void)toggleNight:(id)sender {
    [NSUserDefaults.standardUserDefaults setBool:nightMode() == 0 forKey:@"nightMode"];
    atomic_store(&gNightOn, nightMode());
    [self refresh];
}
- (void)slideCutoff:(NSSlider *)s {                          // even steps in pitch, to the nearest 5 Hz
    double hz = round(kCutoffLow * pow(kCutoffHigh / kCutoffLow, s.doubleValue) / 5) * 5;
    [NSUserDefaults.standardUserDefaults setDouble:hz forKey:@"nightCutoff"];
    atomic_store(&gCutoff, (float)hz);
    _cutoffText.stringValue = _quickCutoffText.stringValue = [self cutoffLabel];   // leave the knob under the pointer
}
- (void)setEven:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:@"evenOut"];
    atomic_store(&gEvenOn, evenOut());
    note(on ? @"Even Out Volume on" : @"Even Out Volume off");
    [self refresh];
}
- (void)toggleEven:(id)sender {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"evenBySchedule"];    // chosen by hand, so the schedule leaves it alone
    [self setEven:evenOut() == 0];
}
- (void)slideEven:(NSSlider *)s {                            // to the nearest 5%
    [NSUserDefaults.standardUserDefaults setDouble:round(s.doubleValue * 20) / 20 forKey:@"evenAmount"];
    atomic_store(&gEvenAmount, evenAmount());
    _evenText.stringValue = _quickEvenText.stringValue = [self evenLabel];         // leave the knob under the pointer
}

#pragma mark Black screen and schedule

// One row for each display, starting with the one playing the sound.
- (void)listDisplays {
    NSMenu *menu = _blackItem.submenu;
    [menu removeAllItems];
    _blackRows = [NSMutableArray new];
    for (int pass = 0; pass < 2; pass++) {
        for (NSScreen *s in NSScreen.screens) {
            BOOL audio = _name && [s.localizedName isEqualToString:_name];
            if (audio != (pass == 0)) continue;
            NSString *title = audio ? [s.localizedName stringByAppendingString:@" (Playing Audio)"] : s.localizedName;
            MenuRow *row = [self addRow:title action:@selector(toggleBlack:) to:menu];
            row.number = displayOf(s);
            row.on = [_black covers:displayOf(s)];
            [_blackRows addObject:row];
        }
    }
    [self add:@"Click a black display to bring it back" action:NULL to:menu].enabled = NO;
    [self fitRows:menu];
}

- (void)toggleBlack:(MenuRow *)row {
    CGDirectDisplayID display = (CGDirectDisplayID)row.number;
    if ([_black covers:display]) { [_black toggle:display]; return; }
    [_menu cancelTracking];                    // the menu may be on the display about to go black
    dispatch_async(dispatch_get_main_queue(), ^{ [self->_black toggle:display]; });
}

- (void)startSchedule {
    [_scheduleTimer invalidate];
    _scheduleTimer = nil;
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"nightSchedule"]) return;
    __weak App *weak = self;
    _scheduleTimer = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:20] interval:20 repeats:YES
                                                 block:^(NSTimer *t) { [weak runSchedule]; }];
    _scheduleTimer.tolerance = 10;
    [NSRunLoop.mainRunLoop addTimer:_scheduleTimer forMode:NSRunLoopCommonModes];
    [self runSchedule];
}

- (void)runSchedule {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    if (![d boolForKey:@"nightSchedule"] || _scheduleEdited) return;      // wait until the times are chosen
    time_t now = time(NULL);
    int action = scheduleAction(nightStart(), nightEnd(), now, (time_t)[d doubleForKey:@"nightHandled"]);
    if (action < 0) return;
    [d setDouble:(double)now forKey:@"nightHandled"];
    [self scheduleEven:action];
    if ((nightMode() != 0) == action) return;
    note(action ? @"schedule: Night Mode on" : @"schedule: Night Mode off");
    [self toggleNight:nil];
}

// Even Out Volume can come on with Night Mode. In the morning it goes off again, but only if the schedule turned it on.
- (void)scheduleEven:(BOOL)night {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL ours = [d boolForKey:@"evenBySchedule"], wanted = night && [d boolForKey:@"nightEven"];
    if (wanted && !evenOut()) {
        [d setBool:YES forKey:@"evenBySchedule"];
        [self setEven:YES];
    } else if (!wanted && ours) {
        [d removeObjectForKey:@"evenBySchedule"];
        [self setEven:NO];
    }
}

// Switching the schedule on, or changing its times, applies it to the present moment.
- (void)applyScheduleNow {
    _scheduleEdited = NO;
    [NSUserDefaults.standardUserDefaults setDouble:0 forKey:@"nightHandled"];
    [self startSchedule];
}

- (void)toggleSchedule:(id)sender {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:![d boolForKey:@"nightSchedule"] forKey:@"nightSchedule"];
    if (![d boolForKey:@"nightSchedule"]) [d removeObjectForKey:@"evenBySchedule"];     // leave things as they are now
    [self applyScheduleNow];
    [self refresh];
}

- (void)toggleScheduleEven:(id)sender {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:![d boolForKey:@"nightEven"] forKey:@"nightEven"];
    // Applies straight away during the night, and leaves Night Mode itself alone.
    time_t now = time(NULL);
    [self scheduleEven:nightMode() && lastTime(nightStart(), now) > lastTime(nightEnd(), now)];
    [self refresh];
}

// Half-hour steps from noon to noon, so that a night runs from left to right.
- (void)slideTime:(NSSlider *)s {
    int minutes = (12 * 60 + (int)lround(s.doubleValue * 47) * 30) % 1440;
    BOOL start = s == _startSlider;
    if (minutes == (start ? nightEnd() : nightStart())) return;           // it can't start and end together
    [NSUserDefaults.standardUserDefaults setInteger:minutes forKey:start ? @"nightStart" : @"nightEnd"];
    _scheduleEdited = YES;                                                // applied when the menu closes
    [self showTimes];
}

- (NSString *)clock:(int)minutes {
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:(double)lastTime(minutes, time(NULL))];
    return [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle];
}

- (void)showTimes {
    _startText.stringValue = [@"On at " stringByAppendingString:[self clock:nightStart()]];
    _endText.stringValue = [@"Off at " stringByAppendingString:[self clock:nightEnd()]];
}

- (NSString *)evenLabel { return [NSString stringWithFormat:@"Strength: %d%%", (int)lroundf(evenAmount() * 100)]; }
- (NSString *)cutoffLabel { return [NSString stringWithFormat:@"Cut below %d Hz", (int)lround(nightCutoff())]; }
- (void)restart:(id)sender { [_engine restart]; }

#pragma mark Volume keys

// Media keys arrive as "system defined" events, which a passive monitor can see without
// Accessibility permission. This is the fallback for when VolumeKeys hasn't taken the keys over;
// when it has, these events never arrive.
- (void)watchVolumeKeys {
    __weak App *weak = self;
    void (^seen)(NSEvent *) = ^(NSEvent *e) {
        if (e.subtype != 8) return;                       // 8 = media/volume keys
        if (((e.data1 >> 8) & 0xff) != 0x0a) return;      // key-down only
        NSEventModifierFlags fine = NSEventModifierFlagShift | NSEventModifierFlagOption;
        int key = (int)((e.data1 >> 16) & 0xffff);        // 0 up, 1 down, 7 mute
        [weak handleKey:key repeat:e.data1 & 1 fine:(e.modifierFlags & fine) == fine];
        // macOS saw a volume key, so this keyboard isn't ours, perhaps because it reconnected.
        if ((key == 0 || key == 1 || key == 7) && !(e.data1 & 1)) [weak updateKeys];
    };
    _globalKeys = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskSystemDefined handler:seen];
    _localKeys = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskSystemDefined
                                                       handler:^NSEvent *(NSEvent *e) { seen(e); return e; }];
}

#pragma mark Menu

- (NSMenuItem *)add:(NSString *)title action:(SEL)action to:(NSMenu *)menu {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    i.target = self;
    [menu addItem:i];
    return i;
}

- (NSSlider *)sliderFrom:(double)min action:(SEL)action centred:(BOOL)centred {
    NSSlider *s = [[NSSlider alloc] initWithFrame:NSMakeRect(16, 4, 208, 22)];
    AccentSliderCell *cell = [AccentSliderCell new];
    cell.fromCentre = centred;
    s.cell = cell;                             // set first: a new cell resets the rest
    s.minValue = min;
    s.maxValue = 1;
    s.target = self;
    s.action = action;
    s.continuous = YES;
    s.autoresizingMask = NSViewWidthSizable;    // follows its box; see fitRows:
    return s;
}

- (NSMenuItem *)addSlider:(NSSlider *)slider label:(NSTextField *)label to:(NSMenu *)menu {
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 50)];
    label.frame = NSMakeRect(14, 28, 212, 18);             // labels pad their text by 2 points
    label.font = [NSFont menuFontOfSize:0];
    [box addSubview:label];
    [box addSubview:slider];
    [box addSubview:[[SliderGrip alloc] initWithSlider:slider]];
    NSMenuItem *i = [NSMenuItem new];
    i.view = box;
    [menu addItem:i];
    return i;
}

- (MenuRow *)addRow:(NSString *)title action:(SEL)action to:(NSMenu *)menu {
    MenuRow *row = [[MenuRow alloc] initWithTitle:title target:self action:action];
    NSMenuItem *i = [NSMenuItem new];
    i.view = row;
    [menu addItem:i];
    return row;
}

// Makes our own rows as wide as the menu.
- (void)fitRows:(NSMenu *)menu {
    CGFloat width = menu.size.width;
    for (NSMenuItem *i in menu.itemArray) {
        if (!i.view) continue;
        NSRect frame = i.view.frame;
        frame.size.width = fmax(frame.size.width, width);
        i.view.frame = frame;
    }
}

- (NSSlider *)addVolumeTo:(NSMenu *)menu {
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 30)];
    NSSlider *slider = [self sliderFrom:0 action:@selector(slide:) centred:NO];
    [box addSubview:slider];
    [box addSubview:[[SliderGrip alloc] initWithSlider:slider]];
    NSMenuItem *i = [NSMenuItem new];
    i.view = box;
    [menu addItem:i];
    return slider;
}

// Right click: just the volume, Night Mode and Even Out Volume.
- (void)buildQuickMenu {
    NSMenu *m = _quickMenu = [NSMenu new];
    m.autoenablesItems = NO;
    m.delegate = self;
    _quickStatus = [self add:@"Starting…" action:NULL to:m];
    _quickStatus.enabled = NO;
    _quickSlider = [self addVolumeTo:m];
    _quickNight = [self addRow:@"Night Mode (Inactive)" action:@selector(toggleNight:) to:m];
    _quickCutoffSlider = [self sliderFrom:0 action:@selector(slideCutoff:) centred:NO];
    _quickCutoffText = [NSTextField labelWithString:@"Cut below 120 Hz"];
    _quickCutoffRow = [self addSlider:_quickCutoffSlider label:_quickCutoffText to:m];
    _quickEven = [self addRow:@"Even Out Volume (Inactive)" action:@selector(toggleEven:) to:m];
    _quickEvenSlider = [self sliderFrom:0 action:@selector(slideEven:) centred:NO];
    _quickEvenText = [NSTextField labelWithString:@"Strength: 50%"];
    _quickEvenRow = [self addSlider:_quickEvenSlider label:_quickEvenText to:m];
}

// Left click: full menu. Right click or Control-click: quick menu. Option-click: Night Mode on or off.
- (void)iconClicked:(id)sender {
    if (_item.menu) return;                                // already opening one
    NSEvent *e = NSApp.currentEvent;
    // The click can arrive without its modifier keys, so check what's held down right now as well.
    NSEventModifierFlags held = e.modifierFlags | NSEvent.modifierFlags;
    BOOL right = e.type == NSEventTypeRightMouseUp, option = (held & NSEventModifierFlagOption) != 0;
    note([NSString stringWithFormat:@"icon clicked: event %lu, right %d, option %d (in the click %d)", (unsigned long)e.type,
          right, option, (e.modifierFlags & NSEventModifierFlagOption) != 0]);
    if (!right && option && _uid) { [self toggleNight:nil]; return; }
    if (held & NSEventModifierFlagControl) right = YES;
    // The item opens whichever menu it has when clicked. It's taken away again in menuDidClose:,
    // or the next click would open it without coming through here.
    _item.menu = right ? _quickMenu : _menu;
    [_item.button performClick:nil];
}

- (void)menuDidClose:(NSMenu *)menu {
    _item.menu = nil;
    if (_scheduleEdited) [self applyScheduleNow];
}

- (void)buildMenu {
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *m = _menu = [NSMenu new];
    m.autoenablesItems = NO;
    m.delegate = self;
    _status = [self add:@"Starting…" action:NULL to:m];
    _status.enabled = NO;

    _slider = [self addVolumeTo:m];

    _mute = [self addRow:@"Mute" action:@selector(toggleMute:) to:m];

    _balanceSlider = [self sliderFrom:-1 action:@selector(slideBalance:) centred:YES];
    _balanceText = [NSTextField labelWithString:@"Balance"];
    [self addSlider:_balanceSlider label:_balanceText to:m];
    _night = [self addRow:@"Night Mode (Inactive)" action:@selector(toggleNight:) to:m];
    _cutoffSlider = [self sliderFrom:0 action:@selector(slideCutoff:) centred:NO];
    _cutoffText = [NSTextField labelWithString:@"Cut below 120 Hz"];
    _cutoffRow = [self addSlider:_cutoffSlider label:_cutoffText to:m];
    _scheduleItem = [self add:@"Night Mode Schedule (Inactive)" action:NULL to:m];
    NSMenu *scheduleMenu = [NSMenu new];
    scheduleMenu.autoenablesItems = NO;
    _schedule = [self addRow:@"Turn On and Off by Itself" action:@selector(toggleSchedule:) to:scheduleMenu];
    _startSlider = [self sliderFrom:0 action:@selector(slideTime:) centred:NO];
    _startText = [NSTextField labelWithString:@"On at"];
    [self addSlider:_startSlider label:_startText to:scheduleMenu];
    _endSlider = [self sliderFrom:0 action:@selector(slideTime:) centred:NO];
    _endText = [NSTextField labelWithString:@"Off at"];
    [self addSlider:_endSlider label:_endText to:scheduleMenu];
    _scheduleEven = [self addRow:@"Even Out Volume Too" action:@selector(toggleScheduleEven:) to:scheduleMenu];
    _scheduleItem.submenu = scheduleMenu;
    _even = [self addRow:@"Even Out Volume (Inactive)" action:@selector(toggleEven:) to:m];
    _evenSlider = [self sliderFrom:0 action:@selector(slideEven:) centred:NO];
    _evenText = [NSTextField labelWithString:@"Strength: 50%"];
    _evenRow = [self addSlider:_evenSlider label:_evenText to:m];
    _blackItem = [self add:@"Black Screen (Inactive)" action:NULL to:m];
    _blackItem.submenu = [NSMenu new];
    _blackItem.submenu.autoenablesItems = NO;
    [m addItem:NSMenuItem.separatorItem];
    _permission = [self add:@"No sound? Allow System Audio Recording…" action:@selector(openAudioPrivacy:) to:m];
    _keysBusy = [self add:@"Another app is using the volume keys" action:NULL to:m];
    _keysBusy.enabled = NO;
    [self add:@"Restart Audio" action:@selector(restart:) to:m];
    NSMenuItem *position = [self add:@"Volume Bar Position" action:NULL to:m];
    NSMenu *positionMenu = [NSMenu new];
    _positions = [NSMutableArray new];
    NSString *names[BarPositions] = { @"Lower Middle", @"Lower Left", @"Lower Right", @"Top Middle", @"Top Left", @"Top Right" };
    for (NSInteger i = 0; i < BarPositions; i++) {
        MenuRow *row = [self addRow:names[i] action:@selector(choosePosition:) to:positionMenu];
        row.number = i;
        [_positions addObject:row];
    }
    position.submenu = positionMenu;
    _hideMac = [self addRow:@"Hide macOS Volume Bar" action:@selector(toggleMacBar:) to:m];
    _login = [self addRow:@"Open at Login" action:@selector(toggleLogin:) to:m];
    [m addItem:NSMenuItem.separatorItem];
    [self add:@"Quit (display returns to full volume)" action:@selector(quit:) to:m];
    [self buildQuickMenu];
    _item.button.target = self;
    _item.button.action = @selector(iconClicked:);
    [_item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    [self refresh];                            // first, so hidden items don't widen the menu
    [self fitRows:m];
    [self fitRows:_quickMenu];
    [self fitRows:scheduleMenu];
    [self fitRows:positionMenu];
}

- (void)menuWillOpen:(NSMenu *)menu { if (menu == _menu) [self listDisplays]; [self refresh]; [self updateKeys]; }

// The menu bar icon: a TV with a speaker cut out of its screen. Waves mean sound and a cross means muted. With
// Night Mode on, a moon takes their place and muted becomes a line through the speaker.
static void drawIcon(CGContextRef c, BOOL muted, BOOL night) {            // on a grid of 21 by 16.6, from the top left
    const CGFloat y = 7.25;
    void (^line)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2, CGFloat width) {
        CGContextSetLineWidth(c, width);
        CGContextMoveToPoint(c, x1, y1);
        CGContextAddLineToPoint(c, x2, y2);
        CGContextStrokePath(c);
    };
    CGContextSetGrayFillColor(c, 0, 1);
    CGContextSetGrayStrokeColor(c, 0, 1);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextSetLineJoin(c, kCGLineJoinRound);
    CGPathRef screen = CGPathCreateWithRoundedRect(CGRectMake(0, 0.5, 21, 13.5), 3, 3, NULL);
    CGContextAddPath(c, screen);
    CGContextFillPath(c);
    CGPathRelease(screen);
    line(6.5, 15.8, 14.5, 15.8, 1.6);                      // the stand

    CGContextSetBlendMode(c, kCGBlendModeClear);           // from here on, cut out of the screen
    const CGFloat x = night ? 8.6 : 10.6;                  // the front of the speaker
    const CGPoint speaker[] = { { x - 4.5, y - 1.3 }, { x - 2.8, y - 1.3 }, { x - 0.3, y - 3.4 },
                                { x - 0.3, y + 3.4 }, { x - 2.8, y + 1.3 }, { x - 4.5, y + 1.3 } };
    CGContextSetLineWidth(c, 0.7);
    CGContextAddLines(c, speaker, 6);
    CGContextClosePath(c);
    CGContextDrawPath(c, kCGPathFillStroke);
    if (night) {
        // A crescent: most of one circle, then back along the edge of another that bites into it.
        const CGFloat mx = 13.6, r = 3.1, bx = r * 0.52, by = r * -0.40, br = r * 0.80, d = hypot(bx, by);
        const CGFloat to = atan2(by, bx), along = (r * r - br * br + d * d) / (2 * d), up = sqrt(r * r - along * along);
        const CGFloat outer = acos(along / r), inner = atan2(up, along - d);
        CGContextAddArc(c, mx, y, r, to + outer, to - outer + 2 * M_PI, 0);
        CGContextAddArc(c, mx + bx, y + by, br, to - inner, to + inner - 2 * M_PI, 1);
        CGContextClosePath(c);
        CGContextFillPath(c);
        if (muted) {
            CGContextSetBlendMode(c, kCGBlendModeNormal);  // clear some space around the line
            line(3.6, y - 3.6, 9.6, y + 3.6, 3.2);
            CGContextSetBlendMode(c, kCGBlendModeClear);
            line(3.9, y - 3.8, 9.6, y + 3.8, 1.2);
        }
    } else if (muted) {
        line(12.5, y - 1.8, 16.1, y + 1.8, 1.3);
        line(12.5, y + 1.8, 16.1, y - 1.8, 1.3);
    } else {
        CGContextSetLineWidth(c, 1.25);
        for (int i = 0; i < 2; i++) {
            CGContextAddArc(c, x - 0.3, y, 2.06 + 1.96 * i, -0.75, 0.75, 0);
            CGContextStrokePath(c);
        }
    }
}

- (NSImage *)iconMuted:(BOOL)muted night:(BOOL)night {
    const CGFloat scale = 0.9;
    NSImage *icon = [NSImage imageWithSize:NSMakeSize(19, 15) flipped:YES drawingHandler:^BOOL(NSRect r) {
        CGContextRef c = NSGraphicsContext.currentContext.CGContext;
        CGContextSaveGState(c);
        CGContextScaleCTM(c, scale, scale);
        CGContextBeginTransparencyLayer(c, NULL);          // so that cutting out affects only the icon
        drawIcon(c, muted, night);
        CGContextEndTransparencyLayer(c);
        CGContextRestoreGState(c);
        return YES;
    }];
    icon.template = YES;                                   // macOS colours it to suit the menu bar
    icon.accessibilityDescription = [NSString stringWithFormat:@"HDMI Volume%@%@", muted ? @", muted" : @"",
                                     night ? @", Night Mode active" : @""];
    return icon;
}

- (void)refresh {
    BOOL on = _uid != nil, off = _muted || _level <= 0;
    if (_problem) _status.title = [NSString stringWithFormat:@"%@: %@", _name ?: @"Display", _problem];
    else if (on) _status.title = [NSString stringWithFormat:@"%@: %@", _name,
                     _muted ? @"Muted" : [NSString stringWithFormat:@"%d%%", (int)lroundf(_level * 100)]];
    else _status.title = [NSString stringWithFormat:@"Not needed for %@", _name ?: @"this output"];
    _quickStatus.title = _status.title;
    _slider.enabled = _quickSlider.enabled = on;
    _slider.floatValue = _quickSlider.floatValue = _level;
    for (MenuRow *row in @[ _night, _quickNight ]) {
        row.enabled = on;
        row.on = nightMode() != 0;
        row.title = row.on ? @"Night Mode (Active)" : @"Night Mode (Inactive)";
    }
    _cutoffRow.hidden = _quickCutoffRow.hidden = !(on && nightMode());
    _cutoffText.stringValue = _quickCutoffText.stringValue = [self cutoffLabel];
    _cutoffSlider.doubleValue = _quickCutoffSlider.doubleValue =
        log(nightCutoff() / kCutoffLow) / log(kCutoffHigh / kCutoffLow);
    for (MenuRow *row in @[ _even, _quickEven ]) {
        row.enabled = on;
        row.on = evenOut() != 0;
        row.title = row.on ? @"Even Out Volume (Active)" : @"Even Out Volume (Inactive)";
    }
    _evenRow.hidden = _quickEvenRow.hidden = !(on && evenOut());
    _evenText.stringValue = _quickEvenText.stringValue = [self evenLabel];
    _evenSlider.floatValue = _quickEvenSlider.floatValue = evenAmount();
    BOOL scheduled = [NSUserDefaults.standardUserDefaults boolForKey:@"nightSchedule"];
    _schedule.on = scheduled;
    _scheduleEven.enabled = scheduled;
    _scheduleEven.on = [NSUserDefaults.standardUserDefaults boolForKey:@"nightEven"];
    _scheduleItem.title = scheduled ? @"Night Mode Schedule (Active)" : @"Night Mode Schedule (Inactive)";
    _startSlider.enabled = _endSlider.enabled = scheduled;
    _startText.textColor = _endText.textColor = scheduled ? NSColor.labelColor : NSColor.disabledControlTextColor;
    _startSlider.doubleValue = ((nightStart() + 720) % 1440) / 30 / 47.0;
    _endSlider.doubleValue = ((nightEnd() + 720) % 1440) / 30 / 47.0;
    [self showTimes];
    _blackItem.title = _black.active ? @"Black Screen (Active)" : @"Black Screen (Inactive)";
    for (MenuRow *row in _blackRows) row.on = [_black covers:(CGDirectDisplayID)row.number];
    _balanceSlider.enabled = on;
    _balanceSlider.floatValue = _balance;
    _balanceText.stringValue = _balance == 0 ? @"Balance: Centre" :
        [NSString stringWithFormat:@"Balance: %d%% %@", (int)lroundf(fabsf(_balance) * 100), _balance < 0 ? @"left" : @"right"];
    _balanceText.textColor = on ? NSColor.labelColor : NSColor.disabledControlTextColor;
    _mute.enabled = on;
    _mute.on = _muted;
    _permission.hidden = !(on && _suspicious);
    _keysBusy.hidden = !(on && gKeysBusy);
    for (MenuRow *row in _positions) row.on = row.number == barPosition();
    _hideMac.on = ![NSUserDefaults.standardUserDefaults boolForKey:@"showMacBar"];
    _login.on = self.opensAtLogin;
    _item.button.image = [self iconMuted:on && off night:on && nightMode()];
    _item.button.appearsDisabled = !on;
}

- (void)openAudioPrivacy:(id)sender {
    [NSWorkspace.sharedWorkspace openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}

// macOS can refuse to register a login item for an app that isn't notarized. In that case
// a per-user launch agent opens the app instead. It uses the bundle ID, so it survives a move.
- (NSURL *)agentURL {
    return [NSURL fileURLWithPath:[@"~/Library/LaunchAgents/local.hdmivolume.login.plist" stringByExpandingTildeInPath]];
}

- (BOOL)opensAtLogin {
    return SMAppService.mainAppService.status == SMAppServiceStatusEnabled ||
           [NSFileManager.defaultManager fileExistsAtPath:self.agentURL.path];
}

- (void)toggleLogin:(id)sender {
    SMAppService *s = SMAppService.mainAppService;
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *agent = self.agentURL;
    NSError *err = nil;
    BOOL ok = YES;
    if (self.opensAtLogin) {
        if (s.status == SMAppServiceStatusEnabled) ok = [s unregisterAndReturnError:&err];
        if (ok && [files fileExistsAtPath:agent.path]) ok = [files removeItemAtURL:agent error:&err];
    } else if (![s registerAndReturnError:&err]) {
        if (s.status == SMAppServiceStatusRequiresApproval) {
            // It was switched off in System Settings, and only the user can switch it back on.
            [_menu cancelTracking];
            [SMAppService openSystemSettingsLoginItems];
        } else {
            err = nil;
            NSDictionary *plist = @{
                @"Label": @"local.hdmivolume.login",
                @"ProgramArguments": @[ @"/usr/bin/open", @"-g", @"-b", @"local.hdmivolume" ],
                @"RunAtLoad": @YES,
                @"AssociatedBundleIdentifiers": @[ @"local.hdmivolume" ],
            };
            ok = [files createDirectoryAtURL:agent.URLByDeletingLastPathComponent
                 withIntermediateDirectories:YES attributes:nil error:&err] &&
                 [plist writeToURL:agent error:&err];
        }
    }
    if (!ok && err) {
        [_menu cancelTracking];               // close the menu before showing the message
        dispatch_async(dispatch_get_main_queue(), ^{ [[NSAlert alertWithError:err] runModal]; });
    }
    [self refresh];
}

- (void)quit:(id)sender { [NSApp terminate:nil]; }
@end

int main(void) {
    @autoreleasepool {
        static App *app;
        NSApplication *a = NSApplication.sharedApplication;
        [a setActivationPolicy:NSApplicationActivationPolicyAccessory];
        app = [App new];
        a.delegate = app;
        [a run];
    }
    return 0;
}
