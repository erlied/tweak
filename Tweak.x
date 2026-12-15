// PiPTok – TikTok spielt nur noch "nebenbei" und ist stumm, solange eine
// andere App (Spotify, PiP-Video im Browser, YouTube ...) Ton abspielt.
//
// Gedacht fuer Sideloading (KSign, Feather, Esign ...): die dylib wird NUR in
// TikTok injiziert. Spotify und Browser bleiben unveraendert.
//
// Teil 1 – Audio-Session:
//   TikTok wird gezwungen, seine AVAudioSession immer mit MixWithOthers zu
//   betreiben. Damit unterbricht TikTok andere Apps nicht mehr: Spotify spielt
//   weiter und ein PiP-Video im Browser bleibt nicht stehen.
//
// Teil 2 – TikTok stumm schalten:
//   Solange iOS meldet, dass eine andere App Ton abspielt, wird TikToks eigene
//   Tonausgabe auf allen gaengigen Wegen stumm geschaltet (AVPlayer,
//   AVSampleBufferAudioRenderer, AVAudioPlayer, AVAudioEngine, AudioQueue,
//   AudioUnit/RemoteIO). Hoert die andere App auf, kommt TikToks Ton zurueck.
//
// Es wird nur ObjC-Runtime (Logos "internal") und fishhook benutzt, also kein
// CydiaSubstrate/ElleKit noetig.

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <dlfcn.h>
#import <os/lock.h>
#import <stdatomic.h>
#include "fishhook/fishhook.h"

#ifndef PT_DEBUG_TOAST
#define PT_DEBUG_TOAST 1   // kleine Einblendung oben, wenn stumm/laut wechselt
#endif

#define PTLog(fmt, ...) NSLog(@"[PiPTok] " fmt, ##__VA_ARGS__)

// TikTok soll gerade stumm sein (wird auch vom Audio-Thread gelesen).
static atomic_bool gMute = false;
static inline BOOL PTMuted(void) { return atomic_load_explicit(&gMute, memory_order_relaxed); }

// Wenn wir selbst einen Setter aufrufen, darf der Hook den Wert nicht als
// "Wunsch der App" speichern.
static __thread BOOL tApplying = NO;

#pragma mark - Originale (fuer eigene Abfragen)

static BOOL (*orig_isOtherAudioPlaying)(id, SEL);
static BOOL (*orig_secondaryHint)(id, SEL);

#pragma mark - Toast (nur zum Testen)

static void PTToast(NSString *text) {
#if PT_DEBUG_TOAST
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { win = w; break; }
            }
            if (win) break;
        }
        if (!win) return;
        UILabel *l = [UILabel new];
        l.text = text;
        l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        l.textColor = UIColor.whiteColor;
        l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.75];
        l.textAlignment = NSTextAlignmentCenter;
        l.layer.cornerRadius = 12;
        l.clipsToBounds = YES;
        l.userInteractionEnabled = NO;
        l.layer.zPosition = 10000;
        CGSize s = [l sizeThatFits:CGSizeMake(win.bounds.size.width - 40, 40)];
        CGFloat w = s.width + 28, h = 28;
        l.frame = CGRectMake((win.bounds.size.width - w) / 2, win.safeAreaInsets.top + 6, w, h);
        [win addSubview:l];
        [UIView animateWithDuration:0.3 delay:1.8 options:0 animations:^{ l.alpha = 0; }
                         completion:^(BOOL f) { [l removeFromSuperview]; }];
    });
#endif
}

#pragma mark - Teil 1: Audio-Session immer mischbar

static BOOL PTCategoryCanMix(NSString *c) {
    return [c isEqualToString:AVAudioSessionCategoryPlayback]
        || [c isEqualToString:AVAudioSessionCategoryPlayAndRecord]
        || [c isEqualToString:AVAudioSessionCategoryMultiRoute];
}

// SoloAmbient kann nicht mischen -> Ambient (verhaelt sich sonst gleich).
static NSString *PTFixCategory(NSString *c) {
    if ([c isEqualToString:AVAudioSessionCategorySoloAmbient]) return AVAudioSessionCategoryAmbient;
    return c;
}

static AVAudioSessionCategoryOptions PTFixOptions(NSString *c, AVAudioSessionCategoryOptions o) {
    if (!PTCategoryCanMix(c)) return o;
    // DuckOthers wuerde Spotify leiser machen, InterruptSpokenAudio pausiert Podcasts.
    o &= ~(AVAudioSessionCategoryOptionDuckOthers | AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers);
    return o | AVAudioSessionCategoryOptionMixWithOthers;
}

// LongForm-Policies vertragen sich nicht mit MixWithOthers.
static AVAudioSessionRouteSharingPolicy PTFixPolicy(NSString *c, AVAudioSessionRouteSharingPolicy p) {
    return PTCategoryCanMix(c) ? AVAudioSessionRouteSharingPolicyDefault : p;
}

static BOOL PTSessionNeedsFix(AVAudioSession *s) {
    NSString *c = s.category;
    if ([c isEqualToString:AVAudioSessionCategorySoloAmbient]) return YES;
    if (!PTCategoryCanMix(c)) return NO;
    AVAudioSessionCategoryOptions o = s.categoryOptions;
    if (!(o & AVAudioSessionCategoryOptionMixWithOthers)) return YES;
    if (o & (AVAudioSessionCategoryOptionDuckOthers | AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers)) return YES;
    return s.routeSharingPolicy != AVAudioSessionRouteSharingPolicyDefault;
}

// Vor dem Aktivieren sicherstellen, dass die Session mischt (falls TikTok die
// Kategorie auf einem Weg gesetzt hat, den wir nicht abfangen).
static void PTEnsureMix(AVAudioSession *s) {
    if (!PTSessionNeedsFix(s)) return;
    NSString *c = PTFixCategory(s.category);
    AVAudioSessionCategoryOptions o = PTFixOptions(c, s.categoryOptions);
    if (![s setCategory:c mode:s.mode routeSharingPolicy:PTFixPolicy(c, s.routeSharingPolicy) options:o error:nil])
        [s setCategory:c withOptions:o error:nil];
}

static void PTRefresh(void);

%hook AVAudioSession

- (BOOL)setCategory:(NSString *)category error:(NSError **)outError {
    NSString *c = PTFixCategory(category);
    BOOL ok = %orig(c, outError);
    // Optionen nachreichen; geht durch unseren Hook unten.
    if (ok && PTCategoryCanMix(c)) [self setCategory:c withOptions:0 error:nil];
    return ok;
}

- (BOOL)setCategory:(NSString *)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    NSString *c = PTFixCategory(category);
    return %orig(c, PTFixOptions(c, options), outError);
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    NSString *c = PTFixCategory(category);
    return %orig(c, mode, PTFixOptions(c, options), outError);
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)outError {
    NSString *c = PTFixCategory(category);
    return %orig(c, mode, PTFixPolicy(c, policy), PTFixOptions(c, options), outError);
}

- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    if (active) PTEnsureMix(self);
    BOOL r = %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ PTRefresh(); });
    return r;
}

- (BOOL)setActive:(BOOL)active withOptions:(AVAudioSessionSetActiveOptions)options error:(NSError **)outError {
    if (active) PTEnsureMix(self);
    BOOL r = %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ PTRefresh(); });
    return r;
}

// TikTok soll nicht wissen, dass etwas anderes laeuft (sonst pausiert/aendert
// es evtl. selbst etwas). Wir fragen intern ueber die Original-Methoden ab.
- (BOOL)isOtherAudioPlaying { return NO; }
- (BOOL)secondaryAudioShouldBeSilencedHint { return NO; }

%end

#pragma mark - Teil 2: Objekte merken und stumm schalten

static char kTracked, kWant, kForced;

static NSHashTable *gAVPlayers, *gRenderers, *gAudioPlayers, *gMixers;

static void PTTrack(NSHashTable *table, id obj) {
    if (!obj || objc_getAssociatedObject(obj, &kTracked)) return;
    objc_setAssociatedObject(obj, &kTracked, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    @synchronized (table) { [table addObject:obj]; }
}

static NSNumber *PTWant(id o)           { return objc_getAssociatedObject(o, &kWant); }
static void PTSetWant(id o, NSNumber *v) { objc_setAssociatedObject(o, &kWant, v, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
static BOOL PTForced(id o)              { return [objc_getAssociatedObject(o, &kForced) boolValue]; }
static void PTSetForced(id o, BOOL f)   { objc_setAssociatedObject(o, &kForced, f ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }

// Generisch fuer "muted"-Objekte (AVPlayer, AVSampleBufferAudioRenderer).
static void PTApplyMutedObject(id o) {
    BOOL mute = PTMuted();
    if (!mute && !PTForced(o)) return;
    if (!PTWant(o)) PTSetWant(o, @([o isMuted]));
    BOOL want = PTWant(o).boolValue;
    tApplying = YES;
    [o setMuted:(want || mute)];
    tApplying = NO;
    PTSetForced(o, mute);
}

// Generisch fuer Lautstaerke-Objekte (AVAudioPlayer: volume, AVAudioMixerNode: outputVolume).
static void PTApplyVolumeObject(id o, SEL getter, SEL setter) {
    BOOL mute = PTMuted();
    if (!mute && !PTForced(o)) return;
    if (!PTWant(o)) PTSetWant(o, @(((float (*)(id, SEL))objc_msgSend)(o, getter)));
    float want = PTWant(o).floatValue;
    tApplying = YES;
    ((void (*)(id, SEL, float))objc_msgSend)(o, setter, mute ? 0.0f : want);
    tApplying = NO;
    PTSetForced(o, mute);
}

static void PTApplyAudioPlayer(id o) { PTApplyVolumeObject(o, @selector(volume), @selector(setVolume:)); }
static void PTApplyMixer(id o)       { PTApplyVolumeObject(o, @selector(outputVolume), @selector(setOutputVolume:)); }

static NSArray *PTSnapshot(NSHashTable *t) { @synchronized (t) { return t.allObjects; } }

%hook AVPlayer
- (void)setMuted:(BOOL)muted {
    if (tApplying) { %orig; return; }
    PTSetWant(self, @(muted));
    if (PTMuted()) { PTSetForced(self, YES); %orig(YES); }
    else %orig;
}
- (BOOL)isMuted {
    if (PTForced(self) && PTWant(self)) return PTWant(self).boolValue;
    return %orig;
}
- (void)play { PTTrack(gAVPlayers, self); %orig; PTApplyMutedObject(self); }
- (void)setRate:(float)rate { if (rate != 0) PTTrack(gAVPlayers, self); %orig; if (rate != 0) PTApplyMutedObject(self); }
- (void)playImmediatelyAtRate:(float)rate { PTTrack(gAVPlayers, self); %orig; PTApplyMutedObject(self); }
%end

%hook AVSampleBufferAudioRenderer
- (void)setMuted:(BOOL)muted {
    if (tApplying) { %orig; return; }
    PTSetWant(self, @(muted));
    if (PTMuted()) { PTSetForced(self, YES); %orig(YES); }
    else %orig;
}
- (BOOL)isMuted {
    if (PTForced(self) && PTWant(self)) return PTWant(self).boolValue;
    return %orig;
}
- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)queue usingBlock:(void (^)(void))block {
    PTTrack(gRenderers, self); %orig; PTApplyMutedObject(self);
}
%end

%hook AVSampleBufferRenderSynchronizer
- (void)addRenderer:(id)renderer {
    %orig;
    if ([renderer isKindOfClass:%c(AVSampleBufferAudioRenderer)]) { PTTrack(gRenderers, renderer); PTApplyMutedObject(renderer); }
}
%end

%hook AVAudioPlayer
- (void)setVolume:(float)volume {
    if (tApplying) { %orig; return; }
    PTSetWant(self, @(volume));
    if (PTMuted()) { PTSetForced(self, YES); %orig(0); }
    else %orig;
}
- (void)setVolume:(float)volume fadeDuration:(NSTimeInterval)duration {
    if (tApplying) { %orig; return; }
    PTSetWant(self, @(volume));
    if (PTMuted()) { PTSetForced(self, YES); %orig(0, duration); }
    else %orig;
}
- (float)volume {
    if (PTForced(self) && PTWant(self)) return PTWant(self).floatValue;
    return %orig;
}
- (BOOL)play { PTTrack(gAudioPlayers, self); BOOL r = %orig; PTApplyAudioPlayer(self); return r; }
- (BOOL)playAtTime:(NSTimeInterval)time { PTTrack(gAudioPlayers, self); BOOL r = %orig; PTApplyAudioPlayer(self); return r; }
%end

%hook AVAudioMixerNode
- (void)setOutputVolume:(float)v {
    if (tApplying) { %orig; return; }
    PTSetWant(self, @(v));
    if (PTMuted()) { PTSetForced(self, YES); %orig(0); }
    else %orig;
}
- (float)outputVolume {
    if (PTForced(self) && PTWant(self)) return PTWant(self).floatValue;
    return %orig;
}
%end

%hook AVAudioEngine
- (AVAudioMixerNode *)mainMixerNode {
    AVAudioMixerNode *m = %orig;
    if (m && !objc_getAssociatedObject(m, &kTracked)) { PTTrack(gMixers, m); PTApplyMixer(m); }
    return m;
}
%end

#pragma mark - Teil 2b: C-APIs (AudioQueue, AudioUnit) per fishhook

static os_unfair_lock gCLock = OS_UNFAIR_LOCK_INIT;
// Rohe Zeiger -> nur CoreFoundation mit NULL-Callbacks (kein ARC/retain).
static CFMutableDictionaryRef gQueues;   // AudioQueueRef -> gewuenschte Lautstaerke (float-Bits)
static CFMutableSetRef gUnits;           // AudioUnits mit unserem Render-Notify

static inline const void *PTPackFloat(float f) { union { float f; uint32_t u; } x = { .f = f }; return (const void *)(uintptr_t)x.u; }
static inline float PTUnpackFloat(const void *p) { union { float f; uint32_t u; } x = { .u = (uint32_t)(uintptr_t)p }; return x.f; }

// Liefert YES und die gewuenschte Lautstaerke, wenn die Queue bekannt ist.
static BOOL PTQueueWant(AudioQueueRef q, float *want) {
    const void *v = NULL;
    os_unfair_lock_lock(&gCLock);
    Boolean found = CFDictionaryGetValueIfPresent(gQueues, q, &v);
    os_unfair_lock_unlock(&gCLock);
    if (found && want) *want = PTUnpackFloat(v);
    return found;
}

static OSStatus (*real_AudioQueueNewOutput)(const AudioStreamBasicDescription *, AudioQueueOutputCallback, void *, CFRunLoopRef, CFStringRef, UInt32, AudioQueueRef *);
static OSStatus (*real_AudioQueueNewOutputWithDispatchQueue)(AudioQueueRef *, const AudioStreamBasicDescription *, UInt32, dispatch_queue_t, AudioQueueOutputCallbackBlock);
static OSStatus (*real_AudioQueueSetParameter)(AudioQueueRef, AudioQueueParameterID, AudioQueueParameterValue);
static OSStatus (*real_AudioQueueGetParameter)(AudioQueueRef, AudioQueueParameterID, AudioQueueParameterValue *);
static OSStatus (*real_AudioQueueStart)(AudioQueueRef, const AudioTimeStamp *);
static OSStatus (*real_AudioQueueDispose)(AudioQueueRef, Boolean);
static OSStatus (*real_AudioOutputUnitStart)(AudioUnit);
static OSStatus (*real_AUGraphStart)(AUGraph);
static OSStatus (*real_AudioComponentInstanceDispose)(AudioComponentInstance);

static void PTQueueRegister(AudioQueueRef q) {
    if (!q) return;
    os_unfair_lock_lock(&gCLock);
    if (!CFDictionaryContainsKey(gQueues, q)) CFDictionarySetValue(gQueues, q, PTPackFloat(1.0f));
    os_unfair_lock_unlock(&gCLock);
}

static void PTQueueApply(AudioQueueRef q, float want) {
    real_AudioQueueSetParameter(q, kAudioQueueParam_Volume, PTMuted() ? 0.0f : want);
}

static OSStatus my_AudioQueueNewOutput(const AudioStreamBasicDescription *f, AudioQueueOutputCallback cb, void *ud, CFRunLoopRef rl, CFStringRef mode, UInt32 flags, AudioQueueRef *out) {
    OSStatus r = real_AudioQueueNewOutput(f, cb, ud, rl, mode, flags, out);
    if (r == noErr && out) PTQueueRegister(*out);
    return r;
}

static OSStatus my_AudioQueueNewOutputWithDispatchQueue(AudioQueueRef *out, const AudioStreamBasicDescription *f, UInt32 flags, dispatch_queue_t dq, AudioQueueOutputCallbackBlock block) {
    OSStatus r = real_AudioQueueNewOutputWithDispatchQueue(out, f, flags, dq, block);
    if (r == noErr && out) PTQueueRegister(*out);
    return r;
}

static OSStatus my_AudioQueueSetParameter(AudioQueueRef q, AudioQueueParameterID p, AudioQueueParameterValue v) {
    if (p == kAudioQueueParam_Volume) {
        os_unfair_lock_lock(&gCLock);
        BOOL known = CFDictionaryContainsKey(gQueues, q);
        if (known) CFDictionarySetValue(gQueues, q, PTPackFloat(v));
        os_unfair_lock_unlock(&gCLock);
        if (known && PTMuted()) return real_AudioQueueSetParameter(q, p, 0.0f);
    }
    return real_AudioQueueSetParameter(q, p, v);
}

static OSStatus my_AudioQueueGetParameter(AudioQueueRef q, AudioQueueParameterID p, AudioQueueParameterValue *out) {
    if (p == kAudioQueueParam_Volume && out && PTMuted()) {
        float want;
        if (PTQueueWant(q, &want)) { *out = want; return noErr; }
    }
    return real_AudioQueueGetParameter(q, p, out);
}

static OSStatus my_AudioQueueStart(AudioQueueRef q, const AudioTimeStamp *t) {
    float want;
    if (PTMuted() && PTQueueWant(q, &want)) PTQueueApply(q, want);
    return real_AudioQueueStart(q, t);
}

static OSStatus my_AudioQueueDispose(AudioQueueRef q, Boolean immediate) {
    os_unfair_lock_lock(&gCLock);
    CFDictionaryRemoveValue(gQueues, q);
    os_unfair_lock_unlock(&gCLock);
    return real_AudioQueueDispose(q, immediate);
}

// Laeuft auf dem Echtzeit-Audio-Thread: kein ObjC, keine Locks, kein malloc.
static OSStatus PTRenderNotify(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                               UInt32 bus, UInt32 frames, AudioBufferList *io) {
    if ((*flags & kAudioUnitRenderAction_PostRender) && bus == 0 && io && PTMuted()) {
        for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
            if (io->mBuffers[i].mData) memset(io->mBuffers[i].mData, 0, io->mBuffers[i].mDataByteSize);
        }
        *flags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    return noErr;
}

static void PTWatchUnit(AudioUnit u) {
    if (!u) return;
    os_unfair_lock_lock(&gCLock);
    BOOL isNew = !CFSetContainsValue(gUnits, u);
    if (isNew) CFSetAddValue(gUnits, u);
    os_unfair_lock_unlock(&gCLock);
    if (isNew) {
        OSStatus r = AudioUnitAddRenderNotify(u, PTRenderNotify, NULL);
        PTLog(@"AudioUnit %p beobachtet (status %d)", u, (int)r);
    }
}

static OSStatus my_AudioOutputUnitStart(AudioUnit u) {
    PTWatchUnit(u);
    return real_AudioOutputUnitStart(u);
}

static OSStatus my_AUGraphStart(AUGraph g) {
    OSStatus r = real_AUGraphStart(g);
    UInt32 n = 0;
    if (AUGraphGetNodeCount(g, &n) == noErr) {
        for (UInt32 i = 0; i < n; i++) {
            AUNode node; AudioComponentDescription d; AudioUnit u = NULL;
            if (AUGraphGetIndNode(g, i, &node) != noErr) continue;
            if (AUGraphNodeInfo(g, node, &d, &u) == noErr && d.componentType == kAudioUnitType_Output) PTWatchUnit(u);
        }
    }
    return r;
}

static OSStatus my_AudioComponentInstanceDispose(AudioComponentInstance u) {
    os_unfair_lock_lock(&gCLock);
    BOOL had = CFSetContainsValue(gUnits, u);
    if (had) CFSetRemoveValue(gUnits, u);
    os_unfair_lock_unlock(&gCLock);
    if (had) AudioUnitRemoveRenderNotify(u, PTRenderNotify, NULL);
    return real_AudioComponentInstanceDispose(u);
}

static struct rebinding gRebindings[9];
static size_t gRebindingCount = 0;
static const struct mach_header *gSelfHeader;

#ifndef MH_DYLIB_IN_CACHE
#define MH_DYLIB_IN_CACHE 0x80000000
#endif

// Nur Images ausserhalb des dyld-Shared-Cache umbiegen (TikTok selbst und
// seine Frameworks). Systembibliotheken bleiben unangetastet.
static void PTRebindImage(const struct mach_header *mh, intptr_t slide) {
    if (!mh || mh == gSelfHeader || (mh->flags & MH_DYLIB_IN_CACHE)) return;
    rebind_symbols_image((void *)mh, slide, gRebindings, gRebindingCount);
}

#define PT_ADD_REBIND(name) do { \
    real_##name = dlsym(RTLD_DEFAULT, #name); \
    if (real_##name) gRebindings[gRebindingCount++] = (struct rebinding){ #name, (void *)my_##name, NULL }; \
    else PTLog(@"Symbol fehlt: %s", #name); \
} while (0)

static void PTInstallCHooks(void) {
    gQueues = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    gUnits = CFSetCreateMutable(NULL, 0, NULL);

    PT_ADD_REBIND(AudioQueueNewOutput);
    PT_ADD_REBIND(AudioQueueNewOutputWithDispatchQueue);
    PT_ADD_REBIND(AudioQueueSetParameter);
    PT_ADD_REBIND(AudioQueueGetParameter);
    PT_ADD_REBIND(AudioQueueStart);
    PT_ADD_REBIND(AudioQueueDispose);
    PT_ADD_REBIND(AudioOutputUnitStart);
    PT_ADD_REBIND(AUGraphStart);
    PT_ADD_REBIND(AudioComponentInstanceDispose);

    Dl_info info;
    if (dladdr((const void *)&PTInstallCHooks, &info)) gSelfHeader = (const struct mach_header *)info.dli_fbase;

    // Wird fuer alle schon geladenen Images sofort aufgerufen und spaeter fuer neue.
    _dyld_register_func_for_add_image(PTRebindImage);
}

#pragma mark - Zustand: laeuft etwas anderes?

static void PTApplyAll(void) {
    for (id o in PTSnapshot(gAVPlayers))    PTApplyMutedObject(o);
    for (id o in PTSnapshot(gRenderers))    PTApplyMutedObject(o);
    for (id o in PTSnapshot(gAudioPlayers)) PTApplyAudioPlayer(o);
    for (id o in PTSnapshot(gMixers))       PTApplyMixer(o);

    os_unfair_lock_lock(&gCLock);
    CFIndex n = CFDictionaryGetCount(gQueues);
    const void **keys = n ? malloc(sizeof(void *) * n) : NULL;
    const void **vals = n ? malloc(sizeof(void *) * n) : NULL;
    if (n) CFDictionaryGetKeysAndValues(gQueues, keys, vals);
    os_unfair_lock_unlock(&gCLock);
    for (CFIndex i = 0; i < n; i++) PTQueueApply((AudioQueueRef)keys[i], PTUnpackFloat(vals[i]));
    free(keys); free(vals);
}

static void PTRefresh(void) {
    if (!orig_isOtherAudioPlaying) return;
    AVAudioSession *s = AVAudioSession.sharedInstance;
    BOOL other = orig_isOtherAudioPlaying(s, @selector(isOtherAudioPlaying))
              || (orig_secondaryHint && orig_secondaryHint(s, @selector(secondaryAudioShouldBeSilencedHint)));
    if (other == PTMuted()) return;
    atomic_store(&gMute, other);
    PTLog(@"andere Wiedergabe %@ -> TikTok %@", other ? @"läuft" : @"aus", other ? @"stumm" : @"laut");
    PTApplyAll();
    PTToast(other ? @"PiPTok: TikTok stumm" : @"PiPTok: TikTok Ton an");
}

static NSTimer *gTimer;

static void PTStartTimer(void) {
    if (gTimer) return;
    gTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) { PTRefresh(); }];
    gTimer.tolerance = 0.3;
    [NSRunLoop.mainRunLoop addTimer:gTimer forMode:NSRunLoopCommonModes];
}

static void PTStopTimer(void) { [gTimer invalidate]; gTimer = nil; }

%ctor {
    @autoreleasepool {
        gAVPlayers    = [NSHashTable weakObjectsHashTable];
        gRenderers    = [NSHashTable weakObjectsHashTable];
        gAudioPlayers = [NSHashTable weakObjectsHashTable];
        gMixers       = [NSHashTable weakObjectsHashTable];

        Class sc = AVAudioSession.class;
        orig_isOtherAudioPlaying = (void *)method_getImplementation(class_getInstanceMethod(sc, @selector(isOtherAudioPlaying)));
        orig_secondaryHint = (void *)method_getImplementation(class_getInstanceMethod(sc, @selector(secondaryAudioShouldBeSilencedHint)));

        %init;
        PTInstallCHooks();

        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        NSOperationQueue *main = NSOperationQueue.mainQueue;
        __block BOOL greeted = NO;
        [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:main usingBlock:^(NSNotification *n) {
            if (!greeted) { greeted = YES; PTToast(@"PiPTok aktiv"); }
            PTRefresh();
            PTStartTimer();
        }];
        [nc addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:main usingBlock:^(NSNotification *n) {
            PTStopTimer();
        }];
        for (NSString *name in @[ AVAudioSessionSilenceSecondaryAudioHintNotification,
                                  AVAudioSessionInterruptionNotification,
                                  AVAudioSessionRouteChangeNotification ]) {
            [nc addObserverForName:name object:nil queue:main usingBlock:^(NSNotification *n) { PTRefresh(); }];
        }

        PTLog(@"geladen in %@", NSBundle.mainBundle.bundleIdentifier);
    }
}
