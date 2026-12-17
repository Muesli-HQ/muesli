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
    @try {
        id windowsObj = [browser valueForKey:@"windows"];
        if (![windowsObj isKindOfClass:[NSArray class]]) {
            return result;
        }

        id frontWindow = [(NSArray *)windowsObj firstObject];
        if (frontWindow == nil || frontWindow == (id)[NSNull null] || ![frontWindow isKindOfClass:[NSObject class]]) {
            return result;
        }

        id activeTab = [(NSObject *)frontWindow valueForKey:tabKey];
        if (activeTab == nil || activeTab == (id)[NSNull null] || ![activeTab isKindOfClass:[NSObject class]]) {
            return result;
        }

        id urlObj = [(NSObject *)activeTab valueForKey:@"URL"];
        if ([urlObj isKindOfClass:[NSString class]]) {
            result.url = (NSString *)urlObj;
        }
    } @catch (NSException *exception) {
        result.exceptionName = exception.name ?: @"NSException";
        result.exceptionReason = exception.reason ?: exception.name ?: @"Unknown Objective-C exception";
    }
    return result;
}

MuesliScriptingBridgeTabURLResult *MuesliScriptingBridgeReadActiveTabURLForPID(
    pid_t processIdentifier,
    NSString *tabKey,
    NSInteger timeoutTicks,
    id<SBApplicationDelegate> _Nullable delegate
) {
    MuesliScriptingBridgeTabURLResult *result = [[MuesliScriptingBridgeTabURLResult alloc] init];
    @try {
        SBApplication *browser = [SBApplication applicationWithProcessIdentifier:processIdentifier];
        if (browser == nil || !browser.isRunning) {
            return result;
        }

        browser.delegate = delegate;
        browser.timeout = timeoutTicks;
        return MuesliScriptingBridgeReadActiveTabURLFromObject(browser, tabKey);
    } @catch (NSException *exception) {
        result.exceptionName = exception.name ?: @"NSException";
        result.exceptionReason = exception.reason ?: exception.name ?: @"Unknown Objective-C exception";
    }
    return result;
}

id _Nullable MuesliObjCPerformObjectSelector(
    NSObject *object,
    SEL selector,
    NSError * _Nullable * _Nullable outError
) {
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
        NSString *selectorName = NSStringFromSelector(selector);
        if (selectorName == nil || MuesliSelectorHasOwningPrefix(selectorName)) {
            return nil;
        }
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
    }
}
