// SPDX-FileCopyrightText: Copyright (c) 2026 Joseph Zhou (周瑟夫) and contributors
// SPDX-License-Identifier: AGPL-3.0-only
// Ported from Poki native/ios-app/Poki/Native/RecoveredNative.h (commit 5d37f720f30e091bc5b706adba455b40791a378f).
// See THIRD_PARTY_NOTICES.md.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Readable reconstruction; address-level provenance is in ../PROVENANCE.json.
// One context belongs to one logical action. Retain it across retries.
@interface SRActionContext : NSObject
- (instancetype)initWithOperationID:(NSString *)operationID
                      currentOwner:(BOOL (^)(void))currentOwner;
- (BOOL)commit:(NSError **)error;
- (void)beginReply;
- (void)markDispatched;
- (void)receiveReply:(nullable NSError *)error;
- (void)whenRepliesDrain:(dispatch_block_t)continuation;
- (NSDictionary *)evidence;
@end

@interface SRNativeSession : NSObject
/// Loads developer frameworks without opening a daemon session or enabling Automation Mode.
- (BOOL)loadDeveloperFrameworks:(NSError **)error;
// Call from a worker queue: the upstream promise wait can take 3 seconds.
- (nullable id)prepare:(NSError **)error;
/// The same session, opened when none is, without turning Automation Mode on: no passcode screen and
/// no banner from this call. A session whose Automation Mode is already on is returned as it is.
- (nullable id)openWithoutAutomation:(NSError **)error;
/// Whether Automation Mode was turned on for the current session and not paused since.
- (BOOL)automationOn;
- (nullable id)enabledSessionWithGeneration:(uint64_t *)generation;
- (BOOL)isCurrent:(id)session generation:(uint64_t)generation;
// Ends the current session (and Automation Mode with it). YES when one was open. The next prepare
// opens a new one, with a new generation.
- (BOOL)close;
/// What the last close found: the connection class, whether it could be invalidated, and whether
/// the session's invalidation handler fired (testmanagerd saw it go).
- (nullable NSString *)closeDetail;
/// How the last session of this process's own got XCTest's local device: "rebuilt" (a new XCUIDevice
/// on the new session, so reads, pictures and buttons go to it), "unavailable" or "abi_mismatch"
/// (this XCTest offers no way), or the exception. nil while the first session lasts.
- (nullable NSString *)rebindDetail;
- (BOOL)deviceRebuilt;
- (uint64_t)generation;
- (BOOL)enableWasReused;
/// How long the enable of Automation Mode under way has been waiting, in seconds; 0 while none is.
/// iOS shows its passcode screen from inside that call, so a long wait here is the owner being asked.
- (double)enablingSeconds;
/// Turns Automation Mode (and iOS's banner) off while the session stays open, when this iOS offers a
/// way; the next prepare turns it on again. Keys: paused, how, selectors (what the session offers).
- (NSDictionary<NSString *, id> *)pauseAutomation;
@end

// Inserts into the CURRENTLY FOCUSED field. Does not focus, clear, paste or verify.
// The context must also validate the current session generation before dispatch.
FOUNDATION_EXPORT NSDictionary * _Nullable SRInsertText(
    id session, NSString *text, SRActionContext *context, NSError **error);
// The same at `speed` characters a second (XCTest's typingSpeed; 120 is SRInsertText's), so typed
// text can come in bursts at a person's uneven pace (PokiCore's Humanize) rather than one fixed rate.
FOUNDATION_EXPORT NSDictionary * _Nullable SRInsertTextAtSpeed(
    id session, NSString *text, NSUInteger speed, SRActionContext *context, NSError **error);
NS_ASSUME_NONNULL_END
