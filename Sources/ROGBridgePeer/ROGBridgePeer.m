#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include "ROGBridgePeer.h"

typedef struct {
    uint32_t val[8];
} ROGAuditToken;

typedef ROGAuditToken (*ROGAuditTokenMessage)(id, SEL);

static const char *const kExpectedEncoding = "{?=[8I]}16@0:8";

static Method usableAuditTokenMethod(id object, const char **failureReason) {
    SEL selector = NSSelectorFromString(@"auditToken");
    if (object == nil || ![object respondsToSelector:selector]) {
        *failureReason = "NSXPCConnection.auditToken is unavailable";
        return NULL;
    }
    Method method = class_getInstanceMethod([object class], selector);
    const char *encoding = method ? method_getTypeEncoding(method) : NULL;
    if (encoding == NULL || strcmp(encoding, kExpectedEncoding) != 0) {
        *failureReason = "NSXPCConnection.auditToken has an unexpected ABI";
        return NULL;
    }
    return method;
}

bool ROGXPCConnectionCopyAuditToken(void *connection,
                                   uint32_t token[8],
                                   const char **failureReason) {
    if (token == NULL || failureReason == NULL) { return false; }
    *failureReason = "invalid arguments";
    if (connection == NULL) {
        *failureReason = "connection is unavailable";
        return false;
    }

    id object = (__bridge id)connection;
    Method method = usableAuditTokenMethod(object, failureReason);
    if (method == NULL) { return false; }

    IMP implementation = method_getImplementation(method);
    if (implementation == NULL) {
        *failureReason = "NSXPCConnection.auditToken has no implementation";
        return false;
    }

    ROGAuditTokenMessage message = (ROGAuditTokenMessage)implementation;
    ROGAuditToken result = message(object, method_getName(method));
    memcpy(token, result.val, sizeof(result.val));
    *failureReason = NULL;
    return true;
}

bool ROGXPCConnectionAuditTokenSelectorIsUsable(void) {
    Class connectionClass = NSClassFromString(@"NSXPCConnection");
    if (connectionClass == Nil) { return false; }
    Method method = class_getInstanceMethod(connectionClass, NSSelectorFromString(@"auditToken"));
    if (method == NULL) { return false; }
    const char *encoding = method_getTypeEncoding(method);
    if (encoding == NULL || strcmp(encoding, kExpectedEncoding) != 0) {
        return false;
    }
    return true;
}
