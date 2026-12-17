#import "ObjCExceptionBridge.h"
#import <objc/runtime.h>

static NSString *const MuesliObjCExceptionErrorDomain = @"MuesliObjCException";

@interface MuesliScriptingBridgeTabURLResult ()
@property(nonatomic, readwrite, copy, nullable) NSString *url;
@property(nonatomic, readwrite, copy, nullable) NSString *exceptionName;
@property(nonatomic, readwrite, copy, nullable) NSString *exceptionReason;
@end

@implementation MuesliScriptingBridgeTabURLResult
@end

static BOOL MuesliSelectorHasOwningPrefix(NSString *selectorName) {
    NSArray<NSString *> *prefixes = @[@"alloc", @"new", @"copy", @"mutableCopy"];
    for (NSString *prefix in prefixes) {
        if (![selectorName hasPrefix:prefix]) {
            continue;
        }
        if (selectorName.length == prefix.length) {
            return YES;
        }
        unichar next = [selectorName characterAtIndex:prefix.length];
        if (![[NSCharacterSet lowercaseLetterCharacterSet] characterIsMember:next]) {
            return YES;
        }
    }
    return NO;
}

MuesliScriptingBridgeTabURLResult *MuesliScriptingBridgeReadActiveTabURLFromObject(
    NSObject *browser,
    NSString *tabKey
) {
    MuesliScriptingBridgeTabURLResult *result = [[MuesliScriptingBridgeTabURLResult alloc] init];
    // Objective-C ARC does not emit exception-unwind releases by default
    // (-fobjc-arc-exceptions is off). Hoist strong locals outside @try, clear
    // them in @finally, and drain temporaries in @autoreleasepool so repeated
    // throwing probes never leak proxies.
    @autoreleasepool {
        id windowsObj = nil;
        id frontWindow = nil;
        id activeTab = nil;
        id urlObj = nil;
        @try {
            windowsObj = [browser valueForKey:@"windows"];
            if ([windowsObj isKindOfClass:[NSArray class]]) {
                frontWindow = [(NSArray *)windowsObj firstObject];
                if (frontWindow != nil && frontWindow != (id)[NSNull null] && [frontWindow isKindOfClass:[NSObject class]]) {
                    activeTab = [(NSObject *)frontWindow valueForKey:tabKey];
                    if (activeTab != nil && activeTab != (id)[NSNull null] && [activeTab isKindOfClass:[NSObject class]]) {
                        urlObj = [(NSObject *)activeTab valueForKey:@"URL"];
                        if ([urlObj isKindOfClass:[NSString class]]) {
                            result.url = (NSString *)urlObj;
                        }
                    }
                }
            }
        } @catch (NSException *exception) {
            result.exceptionName = exception.name ?: @"NSException";
            result.exceptionReason = exception.reason ?: exception.name ?: @"Unknown Objective-C exception";
        } @finally {
            urlObj = nil;
            activeTab = nil;
            frontWindow = nil;
            windowsObj = nil;
        }
    }
    return result;
}

MuesliScriptingBridgeTabURLResult *MuesliScriptingBridgeReadActiveTabURLForPID(
    pid_t processIdentifier,
    NSString *tabKey,
    NSInteger timeoutTicks,
    id<SBApplicationDelegate> _Nullable delegate
) {
    MuesliScriptingBridgeTabURLResult *result = nil;
    @autoreleasepool {
        SBApplication *browser = nil;
        @try {
            browser = [SBApplication applicationWithProcessIdentifier:processIdentifier];
            if (browser != nil && browser.isRunning) {
                browser.delegate = delegate;
                browser.timeout = timeoutTicks;
                result = MuesliScriptingBridgeReadActiveTabURLFromObject(browser, tabKey);
            }
        } @catch (NSException *exception) {
            MuesliScriptingBridgeTabURLResult *failure = [[MuesliScriptingBridgeTabURLResult alloc] init];
            failure.exceptionName = exception.name ?: @"NSException";
            failure.exceptionReason = exception.reason ?: exception.name ?: @"Unknown Objective-C exception";
            result = failure;
        } @finally {
            browser = nil;
        }
    }
    return result ?: [[MuesliScriptingBridgeTabURLResult alloc] init];
}

id _Nullable MuesliObjCPerformObjectSelector(
    NSObject *object,
    SEL selector,
    NSError * _Nullable * _Nullable outError
) {
    NSString *selectorName = nil;
    @try {
        Class cls = object_getClass(object);
        if (cls == Nil) {
            return nil;
        }
        Method method = class_getInstanceMethod(cls, selector);
        if (method == NULL || method_getNumberOfArguments(method) != 2) {
            return nil;
        }
        const char *encoding = method_getTypeEncoding(method);
        if (encoding == NULL || encoding[0] != '@') {
            return nil;
        }
        selectorName = NSStringFromSelector(selector);
        if (selectorName == nil || MuesliSelectorHasOwningPrefix(selectorName)) {
            return nil;
        }
        selectorName = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        return [object performSelector:selector];
#pragma clang diagnostic pop
    } @catch (NSException *exception) {
        if (outError != NULL) {
            NSString *name = exception.name ?: @"NSException";
            NSString *reason = exception.reason ?: name;
            *outError = [NSError errorWithDomain:MuesliObjCExceptionErrorDomain
                                            code:1
                                        userInfo:@{
                                            NSLocalizedDescriptionKey: [NSString stringWithFormat:@"%@: %@", name, reason],
                                        }];
        }
        return nil;
    } @finally {
        selectorName = nil;
    }
}
