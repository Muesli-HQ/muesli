#import <Foundation/Foundation.h>
#import <ScriptingBridge/ScriptingBridge.h>

NS_ASSUME_NONNULL_BEGIN

/// Result of querying a running browser's active tab URL through ScriptingBridge
/// inside an Objective-C `@try/@catch` exception boundary. Swift cannot catch
/// `NSException`s (such as `NSUndefinedKeyException` from KVC on `SBObject`).
@interface MuesliScriptingBridgeTabURLResult : NSObject
@property(nonatomic, readonly, copy, nullable) NSString *url;
@property(nonatomic, readonly, copy, nullable) NSString *exceptionName;
@property(nonatomic, readonly, copy, nullable) NSString *exceptionReason;
@end

/// Reads `windows.firstObject.<tabKey>.URL` from an existing ScriptingBridge
/// object (or KVC-compatible test double) inside an Objective-C exception
/// boundary.
FOUNDATION_EXPORT MuesliScriptingBridgeTabURLResult *MuesliScriptingBridgeReadActiveTabURLFromObject(
    NSObject *browser,
    NSString *tabKey
);

/// Targets an already-running browser by PID via `SBApplication` and reads its
/// active tab URL inside an Objective-C exception boundary so ScriptingBridge
/// exceptions can never abort the app.
FOUNDATION_EXPORT MuesliScriptingBridgeTabURLResult *MuesliScriptingBridgeReadActiveTabURLForPID(
    pid_t processIdentifier,
    NSString *tabKey,
    NSInteger timeoutTicks,
    id<SBApplicationDelegate> _Nullable delegate
);

/// Invokes a zero-argument, object-returning Objective-C getter selector inside
/// an Objective-C `@try/@catch` boundary after verifying its runtime method
/// signature. Returns `nil` when the selector is absent, has an unexpected
/// signature, or raises an `NSException` (in which case `outError` is populated).
FOUNDATION_EXPORT id _Nullable MuesliObjCPerformObjectSelector(
    NSObject *object,
    SEL selector,
    NSError * _Nullable * _Nullable outError
);

NS_ASSUME_NONNULL_END
