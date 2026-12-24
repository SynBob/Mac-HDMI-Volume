// HDMI Volume: software volume for HDMI/DisplayPort outputs on macOS 14.2+.
// A muting Core Audio tap captures what is sent to the display; we scale it and
// play it back to the same display through a private aggregate device.
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <ServiceManagement/ServiceManagement.h>
#include <os/log.h>
#include <stdatomic.h>
#include "hv_dsp.h"

#pragma mark - Audio thread

static _Atomic float gTarget = 0, gBalance = 0, gPeak = 0;
static _Atomic uint64_t gCallbacks = 0;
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
    float peak = hv_process(in, nIn, out, nOut, gGain, target, gSmoothing);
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
static BOOL gKeysOurs = NO;    // main thread: YES while macOS isn't showing its own bar

static const uint64_t kKeyFrom[3] = { 0xC000000E9, 0xC000000EA, 0xC000000E2 };   // up, down, mute
static const uint64_t kKeyTo[3]   = { 0x70000006D, 0x70000006E, 0x70000006F };   // F18, F19, F20

@interface VolumeKeys : NSObject
@property (nonatomic, copy) void (^onKey)(int key, BOOL repeat, BOOL fine);      // key: 0 up, 1 down, 7 mute
- (void)setActive:(BOOL)active;
- (void)releaseAndWait;
@end

@implementation VolumeKeys {
    dispatch_queue_t _queue;
    EventHotKeyRef _hotKeys[9];
    EventHandlerRef _handler;
    NSTimer *_repeat;
    uint64_t _generation;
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

static NSData *hidutil(NSArray *arguments) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/hidutil"];
    task.arguments = [@[ @"property" ] arrayByAddingObjectsFromArray:arguments];
    NSPipe *output = [NSPipe pipe];
    task.standardOutput = output;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:NULL]) return nil;
    NSData *data = [output.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return task.terminationStatus == 0 ? data : nil;
}

// hidutil lists every input device on its own row: "<id>  UserKeyMapping  <list or (null)>".
// Older versions print a single list. Returns one array of {from, to} pairs per device that can
// be remapped, or nil if the output isn't understood.
static NSArray<NSArray *> *currentMappings(void) {
    NSData *data = hidutil(@[ @"--get", @"UserKeyMapping" ]);
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!text) return nil;
    NSRegularExpression *row = [NSRegularExpression regularExpressionWithPattern:@"^[0-9a-fA-F]+[ \\t]+UserKeyMapping[ \\t]+"
                                options:NSRegularExpressionAnchorsMatchLines error:NULL];
    NSArray<NSTextCheckingResult *> *rows = [row matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    NSMutableArray<NSString *> *values = [NSMutableArray new];
    for (NSUInteger i = 0; i < rows.count; i++) {
        NSUInteger start = NSMaxRange(rows[i].range), end = i + 1 < rows.count ? rows[i + 1].range.location : text.length;
        [values addObject:[text substringWithRange:NSMakeRange(start, end - start)]];
    }
    if (!rows.count) [values addObject:text];
    NSMutableArray *devices = [NSMutableArray new];
    for (NSString *value in values) {
        if (rows.count && [value hasPrefix:@"(null)"]) continue;        // can't be remapped
        id list = [NSPropertyListSerialization propertyListWithData:[value dataUsingEncoding:NSUTF8StringEncoding]
                                                            options:0 format:NULL error:NULL];
        if (![list isKindOfClass:NSArray.class]) return nil;            // never overwrite what we can't read
        NSMutableArray *pairs = [NSMutableArray new];
        for (id m in list) if ([m isKindOfClass:NSDictionary.class])
            [pairs addObject:@[ @([m[@"HIDKeyboardModifierMappingSrc"] longLongValue]), @([m[@"HIDKeyboardModifierMappingDst"] longLongValue]) ]];
        [devices addObject:pairs];
    }
    return devices.count ? devices : nil;
}

static BOOL isOurs(NSArray *pair) {
    for (int i = 0; i < 3; i++)
        if ([pair isEqual:@[ @((long long)kKeyFrom[i]), @((long long)kKeyTo[i]) ]]) return YES;
    return NO;
}

// Adds or removes our three entries. Runs on _queue. Returns YES if the volume keys are ours
// afterwards. The change applies to every device at once, so mappings made by anyone else are
// carried over only when all devices share them; otherwise everything is left alone.
static BOOL mapKeys(BOOL on) {
    NSArray<NSArray *> *devices = currentMappings();
    if (!devices) { note(@"couldn't read the key mapping, leaving the volume keys alone"); return NO; }
    NSArray *others = nil;
    BOOL same = YES, change = NO, any = NO;
    for (NSArray *pairs in devices) {
        NSMutableArray *rest = [NSMutableArray new];
        int ours = 0;
        for (NSArray *pair in pairs) { if (isOurs(pair)) ours++; else [rest addObject:pair]; }
        if (others && ![others isEqual:rest]) same = NO;
        others = rest;
        any |= ours > 0;
        change |= on ? ours != 3 : ours != 0;
    }
    if (!change) return on;
    if (on) for (NSArray *pair in others) for (int i = 0; i < 3; i++)
        if ([pair[0] longLongValue] == (long long)kKeyFrom[i]) same = NO;
    if (!same && !(any && !on)) { note(@"another app has remapped some keys, leaving the volume keys alone"); return NO; }

    NSMutableArray *wanted = [NSMutableArray new];
    if (same) for (NSArray *pair in others)
        [wanted addObject:@{ @"HIDKeyboardModifierMappingSrc": pair[0], @"HIDKeyboardModifierMappingDst": pair[1] }];
    if (on) for (int i = 0; i < 3; i++)
        [wanted addObject:@{ @"HIDKeyboardModifierMappingSrc": @(kKeyFrom[i]), @"HIDKeyboardModifierMappingDst": @(kKeyTo[i]) }];
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{ @"UserKeyMapping": wanted } options:0 error:NULL];
    BOOL ok = hidutil(@[ @"--set", [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] ]) != nil;
    if (ok && on) {                                          // believe it only once it reads back
        ok = NO;
        for (NSArray *pairs in currentMappings()) {
            int ours = 0;
            for (NSArray *pair in pairs) ours += isOurs(pair);
            if (ours == 3) { ok = YES; break; }
        }
    }
    note(!ok ? @"macOS didn't accept the volume key change" : on ? @"volume keys taken over" : @"volume keys given back");
    return on && ok;
}

- (void)setActive:(BOOL)active {
    uint64_t g = ++_generation;
    BOOL on = active && [self registerHotKeys];              // ready to catch the keys before moving them
    if (!on) { [self unregisterHotKeys]; gKeysOurs = NO; }
    dispatch_async(_queue, ^{
        BOOL ours = mapKeys(on);
        dispatch_async(dispatch_get_main_queue(), ^{ if (g == self->_generation) gKeysOurs = ours; });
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

#pragma mark - App (main thread)

@interface App : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation App {
    Engine *_engine;
    HUD *_hud;
    VolumeKeys *_volumeKeys;
    dispatch_source_t _terminate;
    BOOL _sessionInactive;
    NSStatusItem *_item;
    NSMenuItem *_status, *_mute, *_permission, *_hideMac, *_login;
    NSMenu *_positions;
    NSSlider *_slider, *_balanceSlider;
    NSTextField *_balanceText;
    NSString *_uid, *_name, *_problem;
    _Atomic BOOL _muted;
    float _level, _balance;
    BOOL _suspicious;
    id _globalKeys, _localKeys;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    _level = 0.5f;
    _hud = [HUD new];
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
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) [a->_engine willSleep]; }];
    [power addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) [a->_engine didWake]; }];
    [power addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:nil
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) [a->_engine displayDidWake]; }];

    [self watchVolumeKeys];
    _volumeKeys = [VolumeKeys new];
    _volumeKeys.onKey = ^(int key, BOOL repeat, BOOL fine) { [weak handleKey:key repeat:repeat fine:fine]; };
    [self updateKeys];                                        // also clears up after a crash
    // Remapped keys affect every account, so give them back while another user is on screen.
    [power addObserverForName:NSWorkspaceSessionDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { a->_sessionInactive = YES; [a updateKeys]; } }];
    [power addObserverForName:NSWorkspaceSessionDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                   usingBlock:^(NSNotification *n) { App *a = weak; if (a) { a->_sessionInactive = NO; [a updateKeys]; } }];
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
- (void)choosePosition:(NSMenuItem *)item {
    [NSUserDefaults.standardUserDefaults setInteger:item.tag forKey:kBarPosition];
    [self refresh];
    [_hud showLevel:_level muted:_muted];                 // show it there straight away
}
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
        [weak handleKey:(int)((e.data1 >> 16) & 0xffff)   // 0 up, 1 down, 7 mute
                 repeat:e.data1 & 1 fine:(e.modifierFlags & fine) == fine];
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
    return s;
}

- (void)buildMenu {
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *m = [NSMenu new];
    m.autoenablesItems = NO;
    m.delegate = self;
    _status = [self add:@"Starting…" action:NULL to:m];
    _status.enabled = NO;

    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 30)];
    _slider = [self sliderFrom:0 action:@selector(slide:) centred:NO];
    [box addSubview:_slider];
    NSMenuItem *row = [NSMenuItem new];
    row.view = box;
    [m addItem:row];

    _mute = [self add:@"Mute" action:@selector(toggleMute:) to:m];

    NSView *balanceBox = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 240, 50)];
    _balanceText = [NSTextField labelWithString:@"Balance"];
    _balanceText.font = [NSFont menuFontOfSize:0];
    _balanceSlider = [self sliderFrom:-1 action:@selector(slideBalance:) centred:YES];
    [balanceBox addSubview:_balanceText];
    [balanceBox addSubview:_balanceSlider];
    NSMenuItem *balanceRow = [NSMenuItem new];
    balanceRow.view = balanceBox;
    [m addItem:balanceRow];
    [m addItem:NSMenuItem.separatorItem];
    _permission = [self add:@"No sound? Allow System Audio Recording…" action:@selector(openAudioPrivacy:) to:m];
    [self add:@"Restart Audio" action:@selector(restart:) to:m];
    NSMenuItem *position = [self add:@"Volume Bar Position" action:NULL to:m];
    _positions = [NSMenu new];
    NSString *names[BarPositions] = { @"Lower Middle", @"Lower Left", @"Lower Right", @"Top Middle", @"Top Left", @"Top Right" };
    for (NSInteger i = 0; i < BarPositions; i++)
        [self add:names[i] action:@selector(choosePosition:) to:_positions].tag = i;
    position.submenu = _positions;
    _hideMac = [self add:@"Hide macOS Volume Bar" action:@selector(toggleMacBar:) to:m];
    _login = [self add:@"Open at Login" action:@selector(toggleLogin:) to:m];
    [m addItem:NSMenuItem.separatorItem];
    [self add:@"Quit (display returns to full volume)" action:@selector(quit:) to:m];
    _item.menu = m;
    [self refresh];
}

- (void)menuWillOpen:(NSMenu *)menu { [self refresh]; }

- (void)refresh {
    BOOL on = _uid != nil, off = _muted || _level <= 0;
    if (_problem) _status.title = [NSString stringWithFormat:@"%@: %@", _name ?: @"Display", _problem];
    else if (on) _status.title = [NSString stringWithFormat:@"%@: %@", _name,
                     _muted ? @"Muted" : [NSString stringWithFormat:@"%d%%", (int)lroundf(_level * 100)]];
    else _status.title = [NSString stringWithFormat:@"Not needed for %@", _name ?: @"this output"];
    _slider.enabled = on;
    _slider.floatValue = _level;
    _balanceSlider.enabled = on;
    _balanceSlider.floatValue = _balance;
    _balanceText.stringValue = _balance == 0 ? @"Balance: Centre" :
        [NSString stringWithFormat:@"Balance: %d%% %@", (int)lroundf(fabsf(_balance) * 100), _balance < 0 ? @"left" : @"right"];
    _balanceText.textColor = on ? NSColor.labelColor : NSColor.disabledControlTextColor;
    _mute.enabled = on;
    _mute.state = _muted ? NSControlStateValueOn : NSControlStateValueOff;
    _permission.hidden = !(on && _suspicious);
    for (NSMenuItem *i in _positions.itemArray)
        i.state = i.tag == barPosition() ? NSControlStateValueOn : NSControlStateValueOff;
    _hideMac.state = [NSUserDefaults.standardUserDefaults boolForKey:@"showMacBar"] ? NSControlStateValueOff : NSControlStateValueOn;
    _login.state = self.opensAtLogin ? NSControlStateValueOn : NSControlStateValueOff;
    // macOS indents every title when any item is ticked, so move the custom rows to match.
    BOOL ticked = _mute.state == NSControlStateValueOn || _hideMac.state == NSControlStateValueOn || _login.state == NSControlStateValueOn;
    CGFloat x = ticked ? 30 : 16;
    _slider.frame = NSMakeRect(x, 4, 224 - x, 22);
    _balanceSlider.frame = _slider.frame;
    _balanceText.frame = NSMakeRect(x - 2, 28, 226 - x, 18);   // labels pad their text by 2 points
    _item.button.image = [NSImage imageWithSystemSymbolName:on && off ? @"speaker.slash.fill" : @"speaker.wave.2.fill"
                                  accessibilityDescription:@"HDMI Volume"];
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
    if (!ok && err) [[NSAlert alertWithError:err] runModal];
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
