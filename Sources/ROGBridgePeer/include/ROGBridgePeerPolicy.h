#ifndef ROG_BRIDGE_PEER_POLICY_H
#define ROG_BRIDGE_PEER_POLICY_H

#include <stdbool.h>

/*
 * Applies -[NSXPCConnection setCodeSigningRequirement:] while isolating the
 * Objective-C exception used for malformed requirements. Returns false and
 * writes an error if the API rejects the expression synchronously. Returning
 * true means only that the requirement was accepted for future messages; it
 * does not prove that a peer satisfies it.
 */
bool ROGXPCConnectionApplyCodeSigningRequirement(void *connection,
                                                  const char *requirement,
                                                  const char **errorReason);

/* Syntax-only diagnostic. It does not install the requirement on a live peer. */
const char *ROGXPCCodeSigningRequirementSyntaxError(const char *requirement);

#endif
