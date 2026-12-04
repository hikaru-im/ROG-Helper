#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/acpi/IOACPIPlatformDevice.h>
#include <libkern/c++/OSData.h>
#include <libkern/c++/OSNumber.h>
#include <libkern/c++/OSString.h>
#include <kern/task.h>
#include "ROGBridgeProtocol.h"
#include "FirmwareIdentity.h"

static_assert(sizeof(ROGACPIReply) == 32, "user/kernel ABI size");
static_assert(offsetof(ROGACPIReply, requestID) == 16, "user/kernel ABI alignment");
static_assert(offsetof(ROGACPIReply, rawValue) == 24, "user/kernel ABI value offset");
static_assert(sizeof(ROGACPIFanCurveReply) == 56, "curve reply ABI size");
static_assert(offsetof(ROGACPIFanCurveReply, curve) == 40, "curve buffer ABI offset");

class ROGACPIBridge;
class ROGACPIBridgeUserClient : public IOUserClient {
    OSDeclareDefaultStructors(ROGACPIBridgeUserClient)
    ROGACPIBridge *owner = nullptr; // Explicitly retained until free().
public:
    bool start(IOService *) override;
    void free() override;
    IOReturn clientClose() override;
    IOReturn externalMethod(uint32_t, IOExternalMethodArguments *,
        IOExternalMethodDispatch * = nullptr, OSObject * = nullptr, void * = nullptr) override;
    static IOReturn dispatch(OSObject *, void *, IOExternalMethodArguments *);
};

class ROGACPIBridge : public IOService {
    OSDeclareDefaultStructors(ROGACPIBridge)
    IOACPIPlatformDevice *atkd = nullptr; // Explicitly retained; only accessed under requestLock.
    IOLock *requestLock = nullptr;
    bool acceptingRequests = false;
    bool atkEventsInitialized = false;
    uint64_t sequence = 0;
    static bool matchesProvider(IOService *);
public:
    IOService *probe(IOService *, SInt32 *) override;
    bool start(IOService *) override;
    void stop(IOService *) override;
    void free() override;
    IOReturn newUserClient(task_t, void *, UInt32, IOUserClient **) override;
    IOReturn queryCapability(ROGACPIReply *);
    IOReturn requestThermalMode(uint32_t mode, ROGACPIReply *reply);
    IOReturn queryFanSpeed(uint64_t channel, ROGACPIReply *reply);
    IOReturn queryFactoryFanCurve(uint64_t channel, uint64_t mode, ROGACPIFanCurveReply *reply);
    IOReturn requestFanCurve(uint64_t channel, const uint8_t *curve, size_t length, ROGACPIReply *reply);
    IOReturn queryBatteryLimit(ROGACPIReply *reply);
    IOReturn requestBatteryLimit(uint64_t limit, ROGACPIReply *reply);
    IOReturn queryOverdriveSupport(ROGACPIReply *reply);
    IOReturn queryScreenOverdrive(ROGACPIReply *reply);
    IOReturn requestScreenOverdrive(uint64_t enabled, ROGACPIReply *reply);
    IOReturn requestKeyboardBrightness(uint64_t level, ROGACPIReply *reply);
    IOReturn initializeATKEvents(ROGACPIReply *reply);
    IOReturn queryATKEvent(ROGACPIReply *reply);
    uint64_t nextSequence() { return ++sequence; }
    IOReturn callDSTS(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE], ROGACPIReply *reply);
    IOReturn callDEVS(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE], ROGACPIReply *reply);
private:
    IOReturn evaluateATKEventQueue(uint64_t *code);
    IOReturn evaluateWMNBLocked(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE],
                                uint32_t methodID, ROGACPIReply *reply,
                                ROGACPIFanCurveReply *curveReply = nullptr);
    IOReturn evaluateWMNB(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE], uint32_t methodID,
                          ROGACPIReply *reply, ROGACPIFanCurveReply *curveReply = nullptr);
};

OSDefineMetaClassAndStructors(ROGACPIBridge, IOService)
OSDefineMetaClassAndStructors(ROGACPIBridgeUserClient, IOUserClient)

bool ROGACPIBridge::matchesProvider(IOService *provider) {
    // Diagnostic properties survive a rejected probe; no AML runs during matching.
    auto *device = OSDynamicCast(IOACPIPlatformDevice, provider);
    const IORegistryPlane *plane = IORegistryEntry::getPlane("IOACPIPlane");
    provider->setProperty("ROGBridgeMatchStage", "provider");
    if (!device || !plane) {
        IOLog("ROGACPIBridge: reject no ACPI device/plane\n");
        return false;
    }
    provider->setProperty("ROGBridgeMatchStage", "node");
    const char *name = device->getName(plane);
    if (!name || strcmp(name, "ATKD") != 0) {
        IOLog("ROGACPIBridge: reject node=%s\n", name ? name : "<null>");
        return false;
    }
    provider->setProperty("ROGBridgeMatchStage", "parent");
    auto *parent = device->getParentEntry(plane);
    const char *parentName = parent ? parent->getName(plane) : nullptr;
    if (!parent || !parentName || strcmp(parentName, "_SB") != 0) {
        IOLog("ROGACPIBridge: reject ATKD parent=%s\n", parentName ? parentName : "<null>");
        return false;
    }

    provider->setProperty("ROGBridgeMatchStage", "uid");
    OSObject *property = device->copyProperty("_UID");
    auto *uid = OSDynamicCast(OSString, property);
    bool uidMatches = uid && uid->isEqualTo("ATK");
    IOLog("ROGACPIBridge: ATKD parent=_SB uid=%s\n", uid ? uid->getCStringNoCopy() : "<null>");
    if (property) property->release();
    if (!uidMatches) {
        IOLog("ROGACPIBridge: reject UID\n");
        return false;
    }

    provider->setProperty("ROGBridgeMatchStage", "dsdt-unavailable");
    const OSData *table = device->getACPITableData("DSDT");
    if (!table) {
        IOLog("ROGACPIBridge: reject DSDT unavailable\n");
        return false;
    }
    const auto *bytes = static_cast<const uint8_t *>(table->getBytesNoCopy());
    uint64_t hash = 14695981039346656037ULL;
    uint8_t checksum = 0;
    for (unsigned i = 0; i < table->getLength(); ++i) {
        hash = (hash ^ bytes[i]) * 1099511628211ULL;
        checksum = static_cast<uint8_t>(checksum + bytes[i]);
    }
    provider->setProperty("ROGBridgeDSDTLength", table->getLength(), 32);
    provider->setProperty("ROGBridgeDSDTHash", hash, 64);
    provider->setProperty("ROGBridgeDSDTChecksum", checksum, 8);
    bool matches = ROGMatchesReviewedDSDT(
        static_cast<const uint8_t *>(table->getBytesNoCopy()), table->getLength());
    IOLog("ROGACPIBridge: DSDT length=%u reviewed=%s\n",
          table->getLength(), matches ? "yes" : "no");
    provider->setProperty("ROGBridgeMatchStage", matches ? "firmware-accepted" : "dsdt-mismatch");
    return matches;
}

IOService *ROGACPIBridge::probe(IOService *provider, SInt32 *score) {
    provider->setProperty("ROGBridgeDiagnosticVersion", ROG_ACPI_BRIDGE_VERSION);
    provider->setProperty("ROGBridgeMatchStage", "super-probe");
    IOLog("ROGACPIBridge: %s probe ENTER\n", ROG_ACPI_BRIDGE_VERSION);
    if (!IOService::probe(provider, score) || !matchesProvider(provider)) return nullptr;
    return this;
}

bool ROGACPIBridge::start(IOService *provider) {
    provider->setProperty("ROGBridgeMatchStage", "super-start");
    if (!IOService::start(provider)) return false;
    if (!matchesProvider(provider)) return false;
    provider->setProperty("ROGBridgeMatchStage", "allocate-lock");
    requestLock = IOLockAlloc();
    if (!requestLock) return false;
    atkd = OSDynamicCast(IOACPIPlatformDevice, provider);
    atkd->retain();
    acceptingRequests = true;
    setProperty("BridgeABI", ROG_ACPI_BRIDGE_ABI, 32);
    setProperty("SupportsThermalModeWrite", true);
    setProperty("SupportsFanSpeedRead", true);
    setProperty("SupportsFactoryFanCurveRead", true);
    setProperty("SupportsFanCurveWrite", true);
    setProperty("SupportsBatteryLimit", true);
    setProperty("SupportsScreenOverdrive", true);
    setProperty("SupportsOverdriveSupport", true);
    setProperty("SupportsKeyboardBrightnessWrite", true);
    setProperty("SupportsATKEvents", true);
    // 0.2.4 advertised ATKEvents but its async delivery path was not safe.
    // Polling is a distinct capability so a new helper cannot enable its
    // GANQ poller while that older bridge is still loaded.
    setProperty("SupportsATKEventPolling", true);
    setProperty("SupportsATKEventInitialization", true);
    setProperty("AutomaticAMLExecution", false);
    setProperty("BridgeVersion", ROG_ACPI_BRIDGE_VERSION);
    setProperty("ACPIDeviceID", ROG_ACPI_DEVICE_ID, 32);
    setProperty("FirmwareProfile", ROG_ACPI_FIRMWARE_PROFILE);
    provider->setProperty("ROGBridgeMatchStage", "registered");
    IOLog("ROGACPIBridge: %s registered\n", ROG_ACPI_BRIDGE_VERSION);
    registerService();
    return true;
}

void ROGACPIBridge::stop(IOService *provider) {
    // Wait for any in-flight constant query. There is no AML cancellation API.
    if (requestLock) {
        IOLockLock(requestLock);
        acceptingRequests = false;
        IOLockUnlock(requestLock);
    }
    IOService::stop(provider);
}

void ROGACPIBridge::free() {
    // User clients retain this service, so its lock/provider outlive dispatch.
    if (atkd) { atkd->release(); atkd = nullptr; }
    if (requestLock) { IOLockFree(requestLock); requestLock = nullptr; }
    IOService::free();
}

IOReturn ROGACPIBridge::newUserClient(task_t task, void *securityID, UInt32 type,
                                     IOUserClient **handler) {
    if (!handler) return kIOReturnBadArgument;
    *handler = nullptr;
    if (type != 0) return kIOReturnUnsupported;
    IOReturn permission = IOUserClient::clientHasPrivilege(task, kIOClientPrivilegeAdministrator);
    if (permission != kIOReturnSuccess) return permission;
    if (isInactive()) return kIOReturnNotAttached;
    auto *client = OSTypeAlloc(ROGACPIBridgeUserClient);
    if (!client) return kIOReturnNoMemory;
    if (!client->initWithTask(task, securityID, type)) {
        client->release(); return kIOReturnError;
    }
    if (!client->attach(this)) { client->release(); return kIOReturnError; }
    if (!client->start(this)) {
        client->detach(this); client->release(); return kIOReturnError;
    }
    *handler = client;
    return kIOReturnSuccess;
}

IOReturn ROGACPIBridge::queryCapability(ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    ROGEncodeThermalQuery(payload);
    return evaluateWMNB(payload, ROG_ACPI_DSTS, reply);
}

IOReturn ROGACPIBridge::queryFanSpeed(uint64_t channel, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeFanQuery(channel, payload)) return kIOReturnBadArgument;
    return evaluateWMNB(payload, ROG_ACPI_DSTS, reply);
}

IOReturn ROGACPIBridge::queryFactoryFanCurve(uint64_t channel, uint64_t mode,
                                             ROGACPIFanCurveReply *reply) {
    if (!reply) return kIOReturnBadArgument;
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeFactoryFanCurveQuery(channel, mode, payload)) return kIOReturnBadArgument;
    *reply = {};
    return evaluateWMNB(payload, ROG_ACPI_DSTS, &reply->evaluation, reply);
}

// Fixed DEVS request. The mode is checked here and again by the user client
// before the incoming scalar is narrowed, so no caller can widen this entry.
IOReturn ROGACPIBridge::requestThermalMode(uint32_t mode, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeThermalMode(mode, payload)) return kIOReturnBadArgument;
    return evaluateWMNB(payload, ROG_ACPI_DEVS, reply);
}

IOReturn ROGACPIBridge::requestFanCurve(uint64_t channel, const uint8_t *curve,
                                       size_t length, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeFanCurveWrite(channel, curve, length, payload)) return kIOReturnBadArgument;
    return evaluateWMNB(payload, ROG_ACPI_DEVS, reply);
}

IOReturn ROGACPIBridge::callDSTS(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE],
                                 ROGACPIReply *reply) {
    return evaluateWMNB(payload, ROG_ACPI_DSTS, reply);
}

IOReturn ROGACPIBridge::callDEVS(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE],
                                 ROGACPIReply *reply) {
    return evaluateWMNB(payload, ROG_ACPI_DEVS, reply);
}

IOReturn ROGACPIBridge::queryBatteryLimit(ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeBatteryLimitQuery(payload)) return kIOReturnBadArgument;
    return callDSTS(payload, reply);
}

IOReturn ROGACPIBridge::requestBatteryLimit(uint64_t limit, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeBatteryLimitWrite(limit, payload)) return kIOReturnBadArgument;
    return callDEVS(payload, reply);
}

IOReturn ROGACPIBridge::queryOverdriveSupport(ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeOverdriveSupportQuery(payload)) return kIOReturnBadArgument;
    return callDSTS(payload, reply);
}

IOReturn ROGACPIBridge::queryScreenOverdrive(ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeScreenOverdriveQuery(payload)) return kIOReturnBadArgument;
    return callDSTS(payload, reply);
}

IOReturn ROGACPIBridge::requestScreenOverdrive(uint64_t enabled, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeScreenOverdriveWrite(enabled, payload)) return kIOReturnBadArgument;
    return callDEVS(payload, reply);
}

IOReturn ROGACPIBridge::requestKeyboardBrightness(uint64_t level, ROGACPIReply *reply) {
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
    if (!ROGEncodeKeyboardBrightnessWrite(level, payload)) return kIOReturnBadArgument;
    return callDEVS(payload, reply);
}

IOReturn ROGACPIBridge::evaluateATKEventQueue(uint64_t *code) {
    if (!code || !requestLock || !IOLockTryLock(requestLock)) return kIOReturnBusy;
    IOReturn transport = kIOReturnNotReady;
    if (acceptingRequests && atkEventsInitialized &&
        atkd && !isInactive() && !atkd->isInactive()) {
        OSObject *object = nullptr;
        IOReturn status = atkd->evaluateObject("GANQ", &object);
        if (status == kIOReturnSuccess) {
            if (auto *number = OSDynamicCast(OSNumber, object)) {
                *code = number->unsigned64BitValue();
                transport = kIOReturnSuccess;
            } else {
                transport = kIOReturnError;
            }
        } else {
            transport = status;
        }
        if (object) object->release();
    }
    IOLockUnlock(requestLock);
    return transport;
}

IOReturn ROGACPIBridge::initializeATKEvents(ROGACPIReply *reply) {
    if (!reply || !requestLock) return kIOReturnBadArgument;
    if (!IOLockTryLock(requestLock)) return kIOReturnBusy;

    IOReturn transport = kIOReturnNotReady;
    if (acceptingRequests && atkd && !isInactive() && !atkd->isInactive()) {
        if (atkEventsInitialized) {
            *reply = {};
            reply->magic = ROG_ACPI_BRIDGE_MAGIC;
            reply->abi = ROG_ACPI_BRIDGE_ABI;
            reply->objectType = ROG_ACPI_OBJECT_INTEGER;
            reply->rawValue = 1;
            transport = kIOReturnSuccess;
        } else {
            uint8_t payload[ROG_ACPI_PAYLOAD_SIZE] = {};
            transport = evaluateWMNBLocked(payload, ROG_ACPI_INIT, reply);
            if (transport == kIOReturnSuccess &&
                reply->evaluationStatus == kIOReturnSuccess &&
                reply->objectType == ROG_ACPI_OBJECT_INTEGER &&
                reply->rawValue == 1) {
                atkEventsInitialized = true;
                IOLog("ROGACPIBridge: ATK event queue initialized\n");
            }
        }
    }
    IOLockUnlock(requestLock);
    return transport;
}

IOReturn ROGACPIBridge::queryATKEvent(ROGACPIReply *reply) {
    if (!reply) return kIOReturnBadArgument;
    uint64_t code = 0;
    IOReturn status = evaluateATKEventQueue(&code);
    *reply = {};
    reply->magic = ROG_ACPI_BRIDGE_MAGIC;
    reply->abi = ROG_ACPI_BRIDGE_ABI;
    reply->evaluationStatus = static_cast<uint32_t>(status);
    reply->requestID = ++sequence;
    if (status == kIOReturnSuccess && !ROGIsATKEventQueueEmpty(code) &&
        !ROGIsATKEventUnsupported(code)) {
        reply->objectType = ROG_ACPI_OBJECT_INTEGER;
        reply->rawValue = code;
        IOLog("ROGACPIBridge: ATK event %llu drained\n", code);
    }
    return kIOReturnSuccess;
}

// Only one request may occupy the firmware path at a time; the AML method uses
// wait-style locks, and there is no cancellation API to unwind a second caller.
IOReturn ROGACPIBridge::evaluateWMNB(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE],
                                     uint32_t methodID, ROGACPIReply *reply,
                                     ROGACPIFanCurveReply *curveReply) {
    if (!reply) return kIOReturnBadArgument;
    if (!requestLock || !IOLockTryLock(requestLock)) return kIOReturnBusy;
    IOReturn transport = evaluateWMNBLocked(payload, methodID, reply, curveReply);
    IOLockUnlock(requestLock);
    return transport;
}

IOReturn ROGACPIBridge::evaluateWMNBLocked(const uint8_t payload[ROG_ACPI_PAYLOAD_SIZE],
                                            uint32_t methodID, ROGACPIReply *reply,
                                            ROGACPIFanCurveReply *curveReply) {
    IOReturn transport = kIOReturnNotReady;
    if (acceptingRequests && atkd && !isInactive() && !atkd->isInactive()) {
        OSObject *params[3] = {
            OSNumber::withNumber(static_cast<uint32_t>(0), 32),
            OSNumber::withNumber(methodID, 32),
            OSData::withBytes(payload, ROG_ACPI_PAYLOAD_SIZE)
        };
        if (!params[0] || !params[1] || !params[2]) {
            transport = kIOReturnNoMemory;
        } else {
            *reply = {};
            reply->magic = ROG_ACPI_BRIDGE_MAGIC;
            reply->abi = ROG_ACPI_BRIDGE_ABI;
            reply->requestID = ++sequence;
            OSObject *object = nullptr;
            IOLog("ROGACPIBridge: request %llu ENTER methodID 0x%08x\n",
                  reply->requestID, methodID);
            IOReturn status = atkd->evaluateObject("WMNB", &object, params, 3, 0);
            reply->evaluationStatus = static_cast<uint32_t>(status);
            if (auto *number = OSDynamicCast(OSNumber, object)) {
                reply->objectType = ROG_ACPI_OBJECT_INTEGER;
                reply->rawValue = number->unsigned64BitValue();
            } else if (auto *data = OSDynamicCast(OSData, object)) {
                reply->objectType = ROG_ACPI_OBJECT_BUFFER;
                if (curveReply) {
                    curveReply->curveLength = data->getLength();
                    if (data->getLength() == ROG_ACPI_FAN_CURVE_SIZE) {
                        bcopy(data->getBytesNoCopy(), curveReply->curve, ROG_ACPI_FAN_CURVE_SIZE);
                    }
                }
            } else if (object) {
                reply->objectType = ROG_ACPI_OBJECT_OTHER;
            }
            if (object) object->release();
            IOLog("ROGACPIBridge: request %llu RETURN status=0x%08x type=%u value=0x%llx\n",
                  reply->requestID, reply->evaluationStatus, reply->objectType, reply->rawValue);
            // Preserve the exact evaluation error/type/value inside a valid reply.
            transport = kIOReturnSuccess;
        }
        for (OSObject *param : params) if (param) param->release();
    }
    return transport;
}

bool ROGACPIBridgeUserClient::start(IOService *provider) {
    auto *service = OSDynamicCast(ROGACPIBridge, provider);
    if (!service || !IOUserClient::start(provider)) return false;
    owner = service;
    owner->retain();
    return true;
}

void ROGACPIBridgeUserClient::free() {
    if (owner) { owner->release(); owner = nullptr; }
    IOUserClient::free();
}

IOReturn ROGACPIBridgeUserClient::clientClose() {
    terminate();
    return kIOReturnSuccess;
}

IOReturn ROGACPIBridgeUserClient::externalMethod(uint32_t selector,
    IOExternalMethodArguments *arguments, IOExternalMethodDispatch *, OSObject *, void *) {
    static const IOExternalMethodDispatch query = { dispatch, 0, 0, 0, sizeof(ROGACPIReply) };
    static const IOExternalMethodDispatch setMode = { dispatch, 1, 0, 0, sizeof(ROGACPIReply) };
    static const IOExternalMethodDispatch curve = { dispatch, 2, 0, 0, sizeof(ROGACPIFanCurveReply) };
    static const IOExternalMethodDispatch writeCurve = { dispatch, 1, ROG_ACPI_FAN_CURVE_SIZE, 0, sizeof(ROGACPIReply) };
    static const IOExternalMethodDispatch write = { dispatch, 1, 0, 0, sizeof(ROGACPIReply) };
    const IOExternalMethodDispatch *table = nullptr;
    switch (selector) {
    case ROG_ACPI_QUERY_CAPABILITY: table = &query; break;
    case ROG_ACPI_SET_THERMAL_MODE: table = &setMode; break;
    case ROG_ACPI_QUERY_FAN_SPEED: table = &setMode; break;
    case ROG_ACPI_QUERY_FACTORY_FAN_CURVE: table = &curve; break;
    case ROG_ACPI_SET_FAN_CURVE: table = &writeCurve; break;
    case ROG_ACPI_QUERY_BATTERY_LIMIT: table = &query; break;
    case ROG_ACPI_SET_BATTERY_LIMIT: table = &write; break;
    case ROG_ACPI_QUERY_SCREEN_OVERDRIVE: table = &query; break;
    case ROG_ACPI_SET_SCREEN_OVERDRIVE: table = &write; break;
    case ROG_ACPI_QUERY_OVERDRIVE_SUPPORT: table = &query; break;
    case ROG_ACPI_SET_KEYBOARD_BRIGHTNESS: table = &write; break;
    case ROG_ACPI_INITIALIZE_ATK_EVENTS: table = &query; break;
    case ROG_ACPI_QUERY_ATK_EVENT: table = &query; break;
    default: return kIOReturnUnsupported;
    }
    if (!arguments || isInactive()) return kIOReturnNotAttached;
    // Recheck the caller as well as the opener, including a transferred send right.
    IOReturn permission = clientHasPrivilege(current_task(), kIOClientPrivilegeAdministrator);
    if (permission != kIOReturnSuccess) return permission;
    return IOUserClient::externalMethod(selector, arguments,
        const_cast<IOExternalMethodDispatch *>(table), this, nullptr);
}

IOReturn ROGACPIBridgeUserClient::dispatch(OSObject *target, void *, IOExternalMethodArguments *args) {
    auto *client = OSDynamicCast(ROGACPIBridgeUserClient, target);
    if (!client || !client->owner || client->isInactive()) return kIOReturnNotAttached;
    if (!args || args->scalarOutputCount != 0 ||
        !args->structureOutput) return kIOReturnBadArgument;
    if (args->selector == ROG_ACPI_SET_FAN_CURVE) {
        if (args->structureOutputSize != sizeof(ROGACPIReply) ||
            args->scalarInputCount != 1 || !args->scalarInput ||
            args->structureInputSize != ROG_ACPI_FAN_CURVE_SIZE || !args->structureInput)
            return kIOReturnBadArgument;
        ROGACPIReply reply = {};
        IOReturn status = client->owner->requestFanCurve(args->scalarInput[0],
            static_cast<const uint8_t *>(args->structureInput), args->structureInputSize, &reply);
        if (status == kIOReturnSuccess) bcopy(&reply, args->structureOutput, sizeof(reply));
        return status;
    }
    if (args->structureInputSize != 0) return kIOReturnBadArgument;
    if (args->selector == ROG_ACPI_QUERY_FACTORY_FAN_CURVE) {
        if (args->structureOutputSize != sizeof(ROGACPIFanCurveReply) ||
            args->scalarInputCount != 2 || !args->scalarInput) return kIOReturnBadArgument;
        ROGACPIFanCurveReply curve = {};
        IOReturn status = client->owner->queryFactoryFanCurve(args->scalarInput[0], args->scalarInput[1], &curve);
        if (status == kIOReturnSuccess) bcopy(&curve, args->structureOutput, sizeof(curve));
        return status;
    }
    if (args->structureOutputSize != sizeof(ROGACPIReply)) return kIOReturnBadArgument;
    ROGACPIReply reply = {};
    IOReturn status = kIOReturnUnsupported;
    switch (args->selector) {
    case ROG_ACPI_QUERY_CAPABILITY:
        if (args->scalarInputCount != 0) return kIOReturnBadArgument;
        status = client->owner->queryCapability(&reply);
        break;
    case ROG_ACPI_SET_THERMAL_MODE:
        // Reject out-of-range values on the full 64-bit scalar: narrowing first
        // would let a truncated value look like a valid mode.
        if (args->scalarInputCount != 1 || !args->scalarInput) return kIOReturnBadArgument;
        if (args->scalarInput[0] > ROG_ACPI_THERMAL_MODE_MAX) return kIOReturnBadArgument;
        status = client->owner->requestThermalMode(
            static_cast<uint32_t>(args->scalarInput[0]), &reply);
        break;
    case ROG_ACPI_QUERY_FAN_SPEED:
        if (args->scalarInputCount != 1 || !args->scalarInput) return kIOReturnBadArgument;
        status = client->owner->queryFanSpeed(args->scalarInput[0], &reply);
        break;
    case ROG_ACPI_QUERY_BATTERY_LIMIT:
        status = client->owner->queryBatteryLimit(&reply);
        break;
    case ROG_ACPI_SET_BATTERY_LIMIT:
        if (args->scalarInputCount != 1 || !args->scalarInput) return kIOReturnBadArgument;
        status = client->owner->requestBatteryLimit(args->scalarInput[0], &reply);
        break;
    case ROG_ACPI_QUERY_SCREEN_OVERDRIVE:
        status = client->owner->queryScreenOverdrive(&reply);
        break;
    case ROG_ACPI_SET_SCREEN_OVERDRIVE:
        if (args->scalarInputCount != 1 || !args->scalarInput) return kIOReturnBadArgument;
        status = client->owner->requestScreenOverdrive(args->scalarInput[0], &reply);
        break;
    case ROG_ACPI_QUERY_OVERDRIVE_SUPPORT:
        status = client->owner->queryOverdriveSupport(&reply);
        break;
    case ROG_ACPI_SET_KEYBOARD_BRIGHTNESS:
        if (args->scalarInputCount != 1 || !args->scalarInput) return kIOReturnBadArgument;
        status = client->owner->requestKeyboardBrightness(args->scalarInput[0], &reply);
        break;
    case ROG_ACPI_INITIALIZE_ATK_EVENTS:
        if (args->scalarInputCount != 0) return kIOReturnBadArgument;
        status = client->owner->initializeATKEvents(&reply);
        break;
    case ROG_ACPI_QUERY_ATK_EVENT:
        status = client->owner->queryATKEvent(&reply);
        break;
    default:
        return kIOReturnUnsupported;
    }
    if (status == kIOReturnSuccess) bcopy(&reply, args->structureOutput, sizeof(reply));
    return status;
}
