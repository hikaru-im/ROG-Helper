#import <Foundation/Foundation.h>

#include "include/ROGBridgePeerPolicy.h"

bool ROGXPCConnectionApplyCodeSigningRequirement(void *connection,
                                                  const char *requirement,
                                                  const char **errorReason) {
    if (connection == NULL || requirement == NULL || errorReason == NULL) {
        if (errorReason != NULL) { *errorReason = "invalid arguments"; }
        return false;
    }
    *errorReason = NULL;
    @try {
        id object = (__bridge id)connection;
        if (![object isKindOfClass:[NSXPCConnection class]]) {
            *errorReason = "connection is not NSXPCConnection";
            return false;
        }
        [(NSXPCConnection *)object setCodeSigningRequirement:[NSString stringWithUTF8String:requirement]];
        return true;
    } @catch (NSException *exception) {
        *errorReason = exception.reason.UTF8String;
        return false;
    }
}

const char *ROGXPCCodeSigningRequirementSyntaxError(const char *requirement) {
    if (requirement == NULL) { return "requirement is null"; }
    NSString *text = [NSString stringWithUTF8String:requirement];
    if (text == nil) { return "requirement is not UTF-8"; }
    @try {
        NSXPCListener *listener = [NSXPCListener anonymousListener];
        [listener setConnectionCodeSigningRequirement:text];
        [listener invalidate];
        return NULL;
    } @catch (NSException *exception) {
        return exception.reason.UTF8String;
    }
}
