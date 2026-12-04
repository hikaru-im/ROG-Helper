#include "ROGBridgePeer.h"
#include <IOKit/IOMessage.h>

uint32_t ROGPowerMessageCanSleep(void) { return kIOMessageCanSystemSleep; }
uint32_t ROGPowerMessageWillSleep(void) { return kIOMessageSystemWillSleep; }
uint32_t ROGPowerMessageWillPowerOn(void) { return kIOMessageSystemWillPowerOn; }
uint32_t ROGPowerMessageHasPoweredOn(void) { return kIOMessageSystemHasPoweredOn; }
