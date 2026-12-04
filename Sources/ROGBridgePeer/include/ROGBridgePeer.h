#ifndef ROG_BRIDGE_PEER_H
#define ROG_BRIDGE_PEER_H

#include <stdbool.h>
#include <stdint.h>

/*
 * NSXPCConnection's public API exposes peer pid and euid, but not its audit
 * token. Foundation has a runtime-only -auditToken returning an {?=[8I]}
 * structure. Keep that adapter isolated here so the caller can fail closed if
 * the SDK/runtime contract changes.
 */
bool ROGXPCConnectionCopyAuditToken(void *connection,
                                   uint32_t token[8],
                                   const char **failureReason);

/* Same check, intended for read-only runtime diagnostics. */
bool ROGXPCConnectionAuditTokenSelectorIsUsable(void);

/* SDK IOMessage macros are not imported by Swift; obtain them from C rather
 * than duplicating numeric values in the power observer. No I/O occurs. */
uint32_t ROGPowerMessageCanSleep(void);
uint32_t ROGPowerMessageWillSleep(void);
uint32_t ROGPowerMessageWillPowerOn(void);
uint32_t ROGPowerMessageHasPoweredOn(void);

#endif
