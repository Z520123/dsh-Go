// SPDX-FileCopyrightText: Copyright (c) 2026 Joseph Zhou (周瑟夫) and contributors
// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Poki native/ios-app/Poki/Native/RecoveredNative.m (commit 5d37f720f30e091bc5b706adba455b40791a378f).
// See THIRD_PARTY_NOTICES.md.
#import "RecoveredNative.h"
#import <dlfcn.h>
#import <unistd.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Selectors found by inspecting XCTest private classes at run time (NativeHIDProbe), not the public SDK.
@interface NSObject (SRObservedPrivateAPI)
+ (id)sharedSessionPromiseAndImplicitlyInitiateSession:(BOOL)start;
- (BOOL)promiseFulfilled;
- (id)value;
- (NSError *)error;
- (BOOL)supportsAutomationMode;
- (BOOL)enableAutomationModeWithError:(NSError **)error;
- (id)registerInvalidationHandler:(void (^)(void))handler;
- (void)unregisterInvalidationHandlerWithToken:(id)token;
- (id)daemonProxy;
- (id)initForTextInput;
- (void)typeText:(NSString *)text atOffset:(double)offset
    typingSpeed:(NSUInteger)speed shouldRedact:(BOOL)redact;
- (id)initWithName:(NSString *)name;
- (void)addPointerEventPath:(id)path;
- (void)_XCT_synthesizeEvent:(id)event implicitConfirmationInterval:(double)interval
    completion:(void (^)(NSError *))completion;
+ (id)connectionForInitiatingSharedSession;
+ (void)sessionWithConnection:(id)connection completion:(void (^)(id, NSError *))completion;
- (id)connection;
- (void)invalidate;
+ (id)localDevice;
+ (void)setLocalDevice:(id)device;
- (id)initLocalDeviceWithPlatform:(long long)platform;
- (long long)platform;
@end

/// The session of Poki's own opened after a close. XCTest's accessibility client
/// (XCUIDevice.accessibilityInterface) and XCUIScreen reach testmanagerd through
/// +[XCTRunnerDaemonSession sharedSession], which keeps answering the session that was closed: on the
/// phone (0.2.8 build 144) every tree read after a stand-by and reopen hung there while the new
/// session answered. While Poki holds a session of its own, sharedSession answers that one.
static id SROwnedSharedSession;
static NSLock *SROwnedLock(void) {
    static NSLock *lock; static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}
static void SRUseAsSharedSession(Class cls, id session) {
    [SROwnedLock() lock]; SROwnedSharedSession = session; [SROwnedLock() unlock];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method method = class_getClassMethod(cls, NSSelectorFromString(@"sharedSession"));
        if (!method) { NSLog(@"SRNativeSession: no +sharedSession to point at the owned session"); return; }
        IMP original = method_getImplementation(method);
        IMP replacement = imp_implementationWithBlock(^id(id self) {
            [SROwnedLock() lock]; id owned = SROwnedSharedSession; [SROwnedLock() unlock];
            return owned ?: ((id (*)(id, SEL))original)(self, NSSelectorFromString(@"sharedSession"));
        });
        method_setImplementation(method, replacement);
        NSLog(@"SRNativeSession: +sharedSession now answers the owned session");
    });
}

static BOOL SRABI(id target, SEL selector, const char *result, NSArray<NSString *> *arguments);

/// XCUIDevice's one local device takes +[XCTRunnerDaemonSession sharedSession] once, when it is made,
/// and hands that same object to everything that reads the screen: the accessibility client (its
/// remoteAccessibilityInterface), the screenshot source, the application monitor and the device
/// events (Xcode_iOS_DDI 27B52, -[XCUIDevice initLocalDeviceWithPlatform:]). After a close those keep
/// messaging the invalidated connection, where a request is dropped and its reply never comes, so
/// every read of a reopened session ran into its deadline while taps and typing, sent on the new
/// session's own proxy, went through (issue 347). Pointing +sharedSession at the new session is not
/// enough by itself: the device was made before. So a new local device is made on the new session
/// and installed, as XCTest's own +setLocalDevice: allows. The old one is kept: nothing asks it
/// anything again, and its teardown is XCTest's to run only at exit.
static NSString *SRRebindLocalDevice(void) {
    static NSMutableArray *retired;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ retired = [NSMutableArray array]; });
    Class cls = NSClassFromString(@"XCUIDevice");
    SEL make = @selector(initLocalDeviceWithPlatform:), install = @selector(setLocalDevice:);
    if (!cls || ![cls instancesRespondToSelector:make] || ![cls respondsToSelector:install] ||
        ![cls respondsToSelector:@selector(localDevice)]) return @"unavailable";
    NSMethodSignature *signature = [cls instanceMethodSignatureForSelector:make];
    const char *platformType = signature.numberOfArguments == 3 ? [signature getArgumentTypeAtIndex:2] : "";
    if (strcmp(signature.methodReturnType, "@") || !strchr("qQiI", platformType[0]) || strlen(platformType) != 1) return @"abi_mismatch";
    @try {
        // 2 is what +localDevice passes on iOS; a device that says otherwise is believed.
        long long platform = 2;
        id old = [cls localDevice];
        if (old && SRABI(old, @selector(platform), platformType, @[])) {
            platform = platformType[0] == 'q' || platformType[0] == 'Q' ? [old platform]
                : ((int (*)(id, SEL))objc_msgSend)(old, @selector(platform));
        }
        id fresh = [[cls alloc] initLocalDeviceWithPlatform:platform];
        if (!fresh) return @"no_device";
        [cls setLocalDevice:fresh];
        if (old && old != fresh) @synchronized (retired) { [retired addObject:old]; }
        return @"rebuilt";
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"exception %@: %@", exception.name, exception.reason ?: @""];
    }
}

static BOOL SRFail(NSError **error, NSString *code) {
    if (error) *error = [NSError errorWithDomain:@"RecoveredNative" code:1
        userInfo:@{NSLocalizedDescriptionKey:code}];
    return NO;
}

static BOOL SRABI(id target, SEL selector, const char *result, NSArray<NSString *> *arguments) {
    NSMethodSignature *signature = [target methodSignatureForSelector:selector];
    if (![target respondsToSelector:selector] || !signature ||
        signature.numberOfArguments != arguments.count + 2 ||
        strcmp(signature.methodReturnType, result)) return NO;
    for (NSUInteger i = 0; i < arguments.count; i++)
        if (strcmp([signature getArgumentTypeAtIndex:i + 2], arguments[i].UTF8String)) return NO;
    return YES;
}

@implementation SRActionContext {
    NSRecursiveLock *_lock;
    NSString *_operationID;
    BOOL (^_currentOwner)(void);
    BOOL _committed, _dispatched, _received;
    NSUInteger _pending;
    NSError *_replyError;
    NSMutableArray<dispatch_block_t> *_drain;
}
- (instancetype)initWithOperationID:(NSString *)operationID currentOwner:(BOOL (^)(void))owner {
    if ((self = [super init])) {
        _lock = [NSRecursiveLock new]; _operationID = [operationID copy];
        _currentOwner = [owner copy]; _drain = [NSMutableArray new];
    }
    return self;
}
- (BOOL)commit:(NSError **)error {
    [_lock lock];
    BOOL current = _currentOwner && _currentOwner();
    BOOL accepted = current && !_committed;
    if (accepted) _committed = YES;
    [_lock unlock];
    return accepted || SRFail(error, current ? @"duplicate_native_dispatch" : @"native_action_superseded");
}
- (void)beginReply { [_lock lock]; _pending++; [_lock unlock]; }
- (void)markDispatched { [_lock lock]; _dispatched = YES; [_lock unlock]; }
- (void)receiveReply:(NSError *)error {
    [_lock lock];
    if (!_received) { _received = YES; _replyError = error; if (_pending) _pending--; }
    NSArray *blocks = _pending ? @[] : [_drain copy];
    if (!_pending) [_drain removeAllObjects];
    [_lock unlock];
    for (dispatch_block_t block in blocks) block();
}
- (void)whenRepliesDrain:(dispatch_block_t)continuation {
    [_lock lock];
    BOOL drained = _pending == 0;
    if (!drained) [_drain addObject:[continuation copy]];
    [_lock unlock];
    if (drained) continuation();
}
- (NSDictionary *)evidence {
    [_lock lock];
    NSDictionary *result = @{@"operationID":_operationID,
        @"inputAttempted":@(_committed), @"inputDispatched":@(_dispatched),
        @"acknowledgementPending":@(_pending > 0), @"acknowledgementPolicy":@"no_wait",
        @"inputAccepted":_received ? @(_replyError == nil) : NSNull.null,
        @"deliveryProven":@NO, @"pendingReplies":@(_pending)};
    [_lock unlock];
    return result;
}
@end

@implementation SRNativeSession {
    NSLock *_prepareLock;
    NSRecursiveLock *_lifecycleLock;
    id _observed, _token, _enabled;
    uint64_t _generation, _enabledGeneration;
    BOOL _invalidated, _reused, _handlerFired;
    /// When the enable of Automation Mode under way began (uptime), 0 while none is.
    NSTimeInterval _enablingSince;
    NSString *_closeDetail, *_rebindDetail;
    /// Signalled by the current session's invalidation handler: close waits on it, not on a clock.
    dispatch_semaphore_t _gone;
    NSMutableSet<NSString *> *_loaded;
    NSLock *_frameworkLock;
    /// An open of this process's own session still under way: a prepare that gave up waiting for
    /// it leaves it running, and the next prepare waits for the same one instead of starting another.
    dispatch_semaphore_t _opening;
    id _openedSession;
    NSError *_openFailure;
}
- (instancetype)init {
    if ((self = [super init])) {
        _prepareLock = [NSLock new]; _lifecycleLock = [NSRecursiveLock new];
        _loaded = [NSMutableSet new];
        _frameworkLock = [NSLock new];
    }
    return self;
}
- (uint64_t)generation {
    [_lifecycleLock lock]; uint64_t value = _generation; [_lifecycleLock unlock]; return value;
}
- (double)enablingSeconds {
    [_lifecycleLock lock];
    double value = _enablingSince > 0 ? NSProcessInfo.processInfo.systemUptime - _enablingSince : 0;
    [_lifecycleLock unlock];
    return value;
}
- (BOOL)enableWasReused {
    [_lifecycleLock lock]; BOOL value = _reused; [_lifecycleLock unlock]; return value;
}
- (BOOL)isCurrent:(id)session generation:(uint64_t)generation {
    [_lifecycleLock lock];
    BOOL value = session == _observed && generation == _generation && !_invalidated && _token != nil;
    [_lifecycleLock unlock]; return value;
}
- (id)enabledSessionWithGeneration:(uint64_t *)generation {
    [_lifecycleLock lock];
    *generation = _generation;
    id session = !_invalidated && _token && _enabledGeneration == _generation ? _enabled : nil;
    [_lifecycleLock unlock];
    return session;
}
/// Ends the current session: its connection to testmanagerd is invalidated, which ends Automation
/// Mode (and iOS's banner) for this process. The next prepare opens a new session with a new
/// generation; an action meant for the old one is refused as native_session_invalidated.
- (BOOL)close {
    [_lifecycleLock lock];
    id session = _observed;
    BOOL open = session && !_invalidated && _token != nil;
    _invalidated = YES; _enabled = nil; _enabledGeneration = 0; _handlerFired = NO;
    [_lifecycleLock unlock];
    if (!open) return NO;
    id link = [session respondsToSelector:@selector(connection)] ? [session connection] : nil;
    BOOL invalidated = [link respondsToSelector:@selector(invalidate)];
    [_lifecycleLock lock]; dispatch_semaphore_t gone = _gone; [_lifecycleLock unlock];
    if (invalidated) [link invalidate];
    // testmanagerd ends Automation Mode (and the banner) for this client in its own invalidation
    // handler, as soon as the connection goes (-[XCTestSession invalidate] calls
    // disableAutomationModeForClient:). This side's handler says the connection is gone: close
    // returns the moment it fires. The second is a ceiling for a handler that never comes.
    BOOL fired = invalidated && gone && dispatch_semaphore_wait(gone, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0;
    if (!fired) { [_lifecycleLock lock]; fired = _handlerFired; [_lifecycleLock unlock]; }
    [_lifecycleLock lock];
    _closeDetail = [NSString stringWithFormat:@"link=%@ invalidate=%@ handler_fired=%@",
                    link ? NSStringFromClass([link class]) : @"none", invalidated ? @"yes" : @"no", fired ? @"yes" : @"no"];
    [_lifecycleLock unlock];
    NSLog(@"SRNativeSession close: %@", _closeDetail);
    return YES;
}
/// Selectors on `cls` (and its superclasses up to NSObject) whose name has `part`.
static NSArray<NSString *> *SRSelectorsWith(Class cls, NSString *part) {
    NSMutableArray *found = [NSMutableArray array];
    for (Class c = cls; c && c != NSObject.class; c = class_getSuperclass(c)) {
        unsigned int count = 0;
        Method *methods = class_copyMethodList(c, &count);
        for (unsigned int i = 0; i < count; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            if ([name rangeOfString:part options:NSCaseInsensitiveSearch].location != NSNotFound) [found addObject:name];
        }
        free(methods);
    }
    return found;
}

- (NSDictionary<NSString *, id> *)pauseAutomation {
    [_lifecycleLock lock];
    id session = _observed;
    BOOL open = session && !_invalidated && _token != nil;
    [_lifecycleLock unlock];
    if (!open) return @{@"paused": @NO, @"how": @"no session"};
    NSArray *offered = SRSelectorsWith([session class], @"utomation");
    BOOL paused = NO;
    NSString *how = @"none offered";
    // XCTRunnerDaemonSession's own counterpart of enableAutomationModeWithError:, where it has one.
    SEL direct = NSSelectorFromString(@"disableAutomationModeWithError:");
    if ([session respondsToSelector:direct] && SRABI(session, direct, "B", @[@"^@"])) {
        NSError *error = nil;
        paused = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)(session, direct, &error);
        how = paused ? @"disableAutomationModeWithError:" : [NSString stringWithFormat:@"disableAutomationModeWithError: failed: %@", error.localizedDescription ?: @"?"];
    } else {
        // testmanagerd's message for it, on the session's daemon proxy; the reply's arguments are
        // not touched, so its exact shape does not matter.
        id proxy = [session respondsToSelector:@selector(daemonProxy)] ? [session daemonProxy] : nil;
        SEL message = NSSelectorFromString(@"_XCT_disableAutomationModeWithReply:");
        NSMethodSignature *signature = [proxy methodSignatureForSelector:message];
        if (proxy && signature && signature.numberOfArguments == 3 && !strcmp([signature getArgumentTypeAtIndex:2], "@?")) {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block BOOL answered = NO;
            void (^reply)(void) = ^{ answered = YES; dispatch_semaphore_signal(done); };
            ((void (*)(id, SEL, id))objc_msgSend)(proxy, message, reply);
            dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
            paused = answered;
            how = answered ? @"_XCT_disableAutomationModeWithReply:" : @"_XCT_disableAutomationModeWithReply: no answer";
        }
    }
    if (paused) {
        [_lifecycleLock lock]; _enabled = nil; _enabledGeneration = 0; [_lifecycleLock unlock];
    }
    NSLog(@"SRNativeSession pauseAutomation: %@ (%@)", how, [offered componentsJoinedByString:@", "]);
    return @{@"paused": @(paused), @"how": how, @"selectors": [offered componentsJoinedByString:@", "]};
}

- (NSString *)closeDetail {
    [_lifecycleLock lock]; NSString *value = _closeDetail; [_lifecycleLock unlock]; return value;
}
- (NSString *)rebindDetail {
    [_lifecycleLock lock]; NSString *value = _rebindDetail; [_lifecycleLock unlock]; return value;
}
- (BOOL)deviceRebuilt {
    return [[self rebindDetail] isEqualToString:@"rebuilt"];
}
- (id)prepare:(NSError **)error {
    [_prepareLock lock];
    @try { return [self prepareLocked:error enable:YES]; }
    @finally { [_prepareLock unlock]; }
}
- (id)openWithoutAutomation:(NSError **)error {
    [_prepareLock lock];
    @try { return [self prepareLocked:error enable:NO]; }
    @finally { [_prepareLock unlock]; }
}
- (BOOL)automationOn {
    [_lifecycleLock lock];
    BOOL value = _observed != nil && _enabled == _observed && !_invalidated && _enabledGeneration == _generation;
    [_lifecycleLock unlock];
    return value;
}
- (BOOL)loadDeveloperFrameworks:(NSError **)error {
    [_frameworkLock lock];
    @try { return [self loadDeveloperFrameworksLocked:error]; }
    @finally { [_frameworkLock unlock]; }
}
- (BOOL)loadDeveloperFrameworksLocked:(NSError **)error {
    // Ordered NSArray recovered from 0x100ce91a8 -> 0x100ce7ef0.
    NSArray *paths = @[
        @"/System/Developer/Library/PrivateFrameworks/XCTestSupport.framework/XCTestSupport",
        @"/System/Developer/usr/lib/lib_TestingInterop.dylib",
        @"/System/Developer/Library/PrivateFrameworks/XCTestCore.framework/XCTestCore",
        @"/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation"];
#if TARGET_OS_SIMULATOR
    // A simulator has no Developer disk image: the same files are in Xcode's simulator platform.
    NSString *root = NSProcessInfo.processInfo.environment[@"POKI_SIMULATOR_DEVELOPER_DIR"];
    if (root.length) {
        // Xcode 26.3's simulator platform ships no lib_TestingInterop.dylib (XCTestCore loads without
        // it there); a file that is not in the platform is left out rather than failing the session.
        NSMutableArray *moved = [NSMutableArray array];
        for (NSString *path in paths) {
            NSString *inPlatform = [root stringByAppendingString:[path substringFromIndex:@"/System/Developer".length]];
            if ([NSFileManager.defaultManager fileExistsAtPath:inPlatform]) [moved addObject:inPlatform];
        }
        paths = moved;
    }
#endif
    for (NSString *path in paths) {
        if ([_loaded containsObject:path]) continue;
        if (!dlopen(path.UTF8String, RTLD_NOW | RTLD_GLOBAL)) {
            const char *detail = dlerror();
            NSString *why = detail ? [NSString stringWithUTF8String:detail] : @"dlopen failed";
            NSString *message = [NSString stringWithFormat:@"developer_framework_unavailable: %@: %@", path, why];
            return SRFail(error, message);
        }
        [_loaded addObject:path]; // Keep loaded for the lifetime of the process.
    }
    return YES;
}
- (id)prepareLocked:(NSError **)error enable:(BOOL)enable {
    if (![self loadDeveloperFrameworks:error]) return nil;
    Class cls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (![cls respondsToSelector:@selector(sharedSessionPromiseAndImplicitlyInitiateSession:)]) {
        SRFail(error, @"session_api_unavailable"); return nil;
    }
    // The shared promise is read only while this process has had no session yet: a session in use
    // is reused as it is, and after a close a session of this process's own is opened (the promise
    // keeps holding the closed one). Waiting on the promise on every call cost 3 s per prepare once
    // it stopped fulfilling (the app check on CI: "prepare reused at 3.0 s"), and that wait plus the
    // owned open's wait ran past PokiCore's 8 s for opening a session.
    BOOL owned = getenv("POKI_INPROCESS_OWNED_SESSION") != NULL;
    [_lifecycleLock lock];
    BOOL hadSession = _observed != nil;
    [_lifecycleLock unlock];
    id session = nil;
    BOOL late = NO;
    if (!hadSession && !owned) {
        id promise = [cls sharedSessionPromiseAndImplicitlyInitiateSession:YES];
        for (NSString *selector in @[@"promiseFulfilled", @"value", @"error"])
            if (![promise respondsToSelector:NSSelectorFromString(selector)]) {
                SRFail(error, @"promise_api_unavailable"); return nil;
            }
        for (NSUInteger i = 0; i < 300 && ![promise promiseFulfilled]; i++) usleep(10000);
        // A shared session that is not there after 3 s (a busy testmanagerd) is not waited for further:
        // a session of this process's own is opened instead, as after a close.
        late = ![promise promiseFulfilled];
        if (!late && [promise error]) { if (error) *error = [promise error]; return nil; }
        session = late ? nil : [promise value];
    }
    [_lifecycleLock lock];
    // The session in use stays in use while it is current, whether it is XCTest's shared one or one
    // of this process's own; the shared promise is read only for the first session. After a close
    // (ours, or testmanagerd's) a session of this process's own is opened: the shared promise keeps
    // holding the closed one, and enabling automation on it again hangs for a minute. With
    // POKI_INPROCESS_OWNED_SESSION set, the shared session is never used at all.
    BOOL closed;
    if (_observed && !_invalidated && _token) { session = _observed; closed = NO; }
    else closed = (_observed != nil && _invalidated) || owned || late || !session;
    [_lifecycleLock unlock];
    if (closed) {
        // The shared promise still holds the session that was closed: open one of this process's
        // own, on a new connection (XCTest's sessionWithConnection:, as a UI test runner does).
        if (![cls respondsToSelector:@selector(connectionForInitiatingSharedSession)] ||
            ![cls respondsToSelector:@selector(sessionWithConnection:completion:)]) {
            SRFail(error, @"session_reopen_api_unavailable"); return nil;
        }
        // One open at a time: a prepare that gives up waiting (session_timeout) leaves the open
        // running, and the next prepare waits for that same open rather than starting a second
        // one beside it (the app check on CI: the open answered after the 5 s wait, and the prepare
        // after it would have started over).
        if (!_opening) {
            _opening = dispatch_semaphore_create(0);
            _openedSession = nil; _openFailure = nil;
            dispatch_semaphore_t ready = _opening;
            id connection = [cls connectionForInitiatingSharedSession];
            __weak SRNativeSession *weakSelf = self;
            [cls sessionWithConnection:connection completion:^(id s, NSError *e) {
                SRNativeSession *owner = weakSelf;
                if (owner) { owner->_openedSession = s; owner->_openFailure = e; }
                dispatch_semaphore_signal(ready);
            }];
        }
        if (dispatch_semaphore_wait(_opening, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC))) { SRFail(error, @"session_timeout"); return nil; }
        id opened = _openedSession; NSError *failure = _openFailure;
        _opening = nil; _openedSession = nil; _openFailure = nil;
        if (!opened) { if (error) *error = failure ?: [NSError errorWithDomain:@"RecoveredNative" code:1 userInfo:@{NSLocalizedDescriptionKey: @"session_reopen_failed"}]; return nil; }
        session = opened;
        SRUseAsSharedSession(cls, opened);
        // Before anyone is handed the session: a read or a picture asked right after must already
        // go to the new device.
        NSString *rebind = SRRebindLocalDevice();
        [_lifecycleLock lock]; _rebindDetail = rebind; [_lifecycleLock unlock];
        NSLog(@"SRNativeSession: local device for the new session: %@", rebind);
    }
    if (![session respondsToSelector:@selector(supportsAutomationMode)] ||
        ![session supportsAutomationMode] ||
        ![session respondsToSelector:@selector(enableAutomationModeWithError:)] ||
        ![session respondsToSelector:@selector(registerInvalidationHandler:)]) {
        SRFail(error, @"automation_api_unavailable"); return nil;
    }
    [_lifecycleLock lock];
    if (_observed != session) {
        id oldSession = _observed, oldToken = _token;
        _observed = session; _token = nil; _enabled = nil;
        _enabledGeneration = 0; _invalidated = NO; _generation++;
        uint64_t generation = _generation;
        dispatch_semaphore_t gone = dispatch_semaphore_create(0);
        _gone = gone;
        [_lifecycleLock unlock];
        if (oldToken && [oldSession respondsToSelector:@selector(unregisterInvalidationHandlerWithToken:)])
            [oldSession unregisterInvalidationHandlerWithToken:oldToken];
        __weak SRNativeSession *weakSelf = self;
        id token = [session registerInvalidationHandler:^{
            SRNativeSession *owner = weakSelf;
            if (owner) {
                [owner->_lifecycleLock lock];
                if (owner->_generation == generation) {
                    owner->_invalidated = YES; owner->_enabled = nil; owner->_enabledGeneration = 0;
                    owner->_handlerFired = YES;
                }
                [owner->_lifecycleLock unlock];
            }
            dispatch_semaphore_signal(gone);
        }];
        [_lifecycleLock lock]; _token = token;
    }
    uint64_t generation = _generation;
    BOOL current = !_invalidated && _token != nil;
    _reused = current && _enabled == session && _enabledGeneration == generation;
    BOOL reused = _reused;
    [_lifecycleLock unlock];
    if (!current) { SRFail(error, @"native_session_invalidated"); return nil; }
    if (reused) return session;
    // The session as it is, for a check of what it answers with Automation Mode off (issue 484).
    if (!enable) return session;
    // The one call that waits on the owner: iOS shows its passcode screen from inside it. How long it
    // has been waiting is the evidence for asking the owner; a slow session open is not.
    [_lifecycleLock lock]; _enablingSince = NSProcessInfo.processInfo.systemUptime; [_lifecycleLock unlock];
    BOOL enabledNow = [session enableAutomationModeWithError:error];
    [_lifecycleLock lock]; _enablingSince = 0; [_lifecycleLock unlock];
    if (!enabledNow) return nil;
    [_lifecycleLock lock];
    current = _observed == session && _generation == generation && !_invalidated && _token != nil;
    if (current) { _enabled = session; _enabledGeneration = generation; }
    [_lifecycleLock unlock];
    if (!current) { SRFail(error, @"native_session_invalidated"); return nil; }
    return session;
}
@end

NSDictionary *SRInsertText(id session, NSString *text, SRActionContext *context, NSError **error) {
    return SRInsertTextAtSpeed(session, text, 120, context, error);
}

NSDictionary *SRInsertTextAtSpeed(id session, NSString *text, NSUInteger speed, SRActionContext *context, NSError **error) {
    if (!text.length || [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 1024 * 1024) {
        SRFail(error, @"invalid_text"); return nil;
    }
    Class pathClass = NSClassFromString(@"XCPointerEventPath");
    Class recordClass = NSClassFromString(@"XCSynthesizedEventRecord");
    if (![pathClass instancesRespondToSelector:@selector(initForTextInput)] ||
        ![recordClass instancesRespondToSelector:@selector(initWithName:)]) {
        SRFail(error, @"event_api_unavailable"); return nil;
    }
    id path = [[pathClass alloc] initForTextInput];
    SEL typing = @selector(typeText:atOffset:typingSpeed:shouldRedact:);
    NSMethodSignature *signature = [path methodSignatureForSelector:typing];
    NSString *speedType = signature.numberOfArguments == 6 ?
        [NSString stringWithUTF8String:[signature getArgumentTypeAtIndex:4]] : @"";
    NSString *boolType = signature.numberOfArguments == 6 ?
        [NSString stringWithUTF8String:[signature getArgumentTypeAtIndex:5]] : @"";
    // ARM64 evidence gives integer 120 and byte 1; signedness is runtime-checked.
    if (![@[@"Q", @"q"] containsObject:speedType] || ![@[@"B", @"c"] containsObject:boolType] ||
        !SRABI(path, typing, "v", @[@"@", @"d", speedType, boolType])) {
        SRFail(error, @"text_event_abi_mismatch"); return nil;
    }
    // typingSpeed is characters a second (1-240 kept; XCTest's own default is 60).
    [path typeText:text atOffset:0 typingSpeed:MIN(240, MAX(1, speed)) shouldRedact:YES];
    id record = [[recordClass alloc] initWithName:@"Recovered text"];
    if (![record respondsToSelector:@selector(addPointerEventPath:)] ||
        ![session respondsToSelector:@selector(daemonProxy)]) {
        SRFail(error, @"event_dispatch_api_unavailable"); return nil;
    }
    [record addPointerEventPath:path];
    id proxy = [session daemonProxy];
    SEL dispatch = @selector(_XCT_synthesizeEvent:implicitConfirmationInterval:completion:);
    // Exact original ABI array: @, d, @? at 0x100ce8f98.
    if (!SRABI(proxy, dispatch, "v", @[@"@", @"d", @"@?"])) {
        SRFail(error, @"event_dispatch_abi_mismatch"); return nil;
    }
    if (![context commit:error]) return nil;
    [context beginReply];
    [proxy _XCT_synthesizeEvent:record implicitConfirmationInterval:0 completion:^(NSError *replyError) {
        (void)[record class]; // Retain the record until the actual acknowledgement arrives.
        [context receiveReply:replyError];
    }];
    [context markDispatched];
    return [context evidence];
}
