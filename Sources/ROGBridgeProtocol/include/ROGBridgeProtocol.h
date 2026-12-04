#ifndef ROG_BRIDGE_PROTOCOL_H
#define ROG_BRIDGE_PROTOCOL_H
#include <stdint.h>
#include <stddef.h>

#define ROG_ACPI_BRIDGE_SERVICE "ROGACPIBridge"
#define ROG_ACPI_BRIDGE_VERSION "0.2.6"
/* Additive selectors and metadata flags remain compatible with ABI 2. */
#define ROG_ACPI_BRIDGE_ABI 2u
#define ROG_ACPI_BRIDGE_MAGIC 0x524f4741u
#define ROG_ACPI_QUERY_CAPABILITY 0u
#define ROG_ACPI_SET_THERMAL_MODE 1u
/* Additive ABI 2 extension; gated by SupportsFanSpeedRead, not ABI alone. */
#define ROG_ACPI_QUERY_FAN_SPEED 2u
#define ROG_ACPI_QUERY_FACTORY_FAN_CURVE 3u
/* Additive ABI 2 selector: one full-width fan scalar + exactly 16 curve bytes. */
#define ROG_ACPI_SET_FAN_CURVE 4u
/* Additive ABI 2 selectors: fixed DSTS/DEVS targets for power, display and
   Fn-key controls. Every one is gated by a Supports... metadata property. */
#define ROG_ACPI_QUERY_BATTERY_LIMIT 5u
#define ROG_ACPI_SET_BATTERY_LIMIT 6u
#define ROG_ACPI_QUERY_SCREEN_OVERDRIVE 7u
#define ROG_ACPI_SET_SCREEN_OVERDRIVE 8u
#define ROG_ACPI_QUERY_OVERDRIVE_SUPPORT 9u
#define ROG_ACPI_SET_KEYBOARD_BRIGHTNESS 10u
#define ROG_ACPI_QUERY_ATK_EVENT 11u
/* Reserved and rejected by the bridge. 0.2.4 panicked while releasing the
   copied async send right; clients poll selector 11 instead. Do not reuse. */
#define ROG_ACPI_REGISTER_ATK_EVENT 12u
#define ROG_ACPI_UNREGISTER_ATK_EVENT 13u
/* Fixed ATKD.WMNB(INIT, zero payload) call. The reviewed DSDT sets ATKP=1,
   which is required before most Fn paths enqueue events in GANQ. */
#define ROG_ACPI_INITIALIZE_ATK_EVENTS 14u
/* Stable DSTS/DEVS control IDs; the read and write selectors share an ID when
   they address the same firmware method. Do not renumber within ABI 2. */
#define ROG_ACPI_CONTROL_BATTERY_LIMIT 0u
#define ROG_ACPI_CONTROL_SCREEN_OVERDRIVE 1u
#define ROG_ACPI_CONTROL_OVERDRIVE_SUPPORT 2u
#define ROG_ACPI_CONTROL_KEYBOARD_BRIGHTNESS 3u
#define ROG_ACPI_CONTROL_BATTERY_LIMIT_WRITE 4u
/* Additive aliases retained for the previous source-only selector numbering. */
#define ROG_ACPI_CONTROL_READ_OVERDRIVE 5u
#define ROG_ACPI_CONTROL_READ_OVERDRIVE_SUPPORT 6u
#define ROG_ACPI_CONTROL_READ_BATTERY_STATUS 7u
#define ROG_ACPI_ATK_EVENT_NOTIFY 0xFFu
#define ROG_ACPI_ATK_EVENT_QUEUE_EMPTY_LOW 0xFFFFFFFFu
#define ROG_ACPI_ATK_EVENT_QUEUE_EMPTY_WIDE UINT64_MAX
#define ROG_ACPI_ATK_EVENT_UNSUPPORTED_LOW 0xFFFFFFFEu
#define ROG_ACPI_ATK_EVENT_UNSUPPORTED_WIDE 0xFFFFFFFFFFFFFFFEull
#define ROG_ACPI_ATK_EVENT_QUEUE_DEPTH 16u
#define ROG_ACPI_FAN_CURVE_SIZE 16u
#define ROG_ACPI_CPU_FAN_CURVE_DEVICE_ID 0x00110024u
#define ROG_ACPI_GPU_FAN_CURVE_DEVICE_ID 0x00110025u
#define ROG_ACPI_FAN_CPU 0u
#define ROG_ACPI_FAN_GPU 1u
#define ROG_ACPI_CPU_FAN_DEVICE_ID 0x00110013u
#define ROG_ACPI_GPU_FAN_DEVICE_ID 0x00110014u
#define ROG_ACPI_DEVICE_ID 0x00120075u
#define ROG_ACPI_BATTERY_LIMIT_DEVICE_ID 0x00120057u
#define ROG_ACPI_SCREEN_OVERDRIVE_DEVICE_ID 0x00050019u
#define ROG_ACPI_OVERDRIVE_SUPPORT_DEVICE_ID 0x00050020u
#define ROG_ACPI_KEYBOARD_BRIGHTNESS_DEVICE_ID 0x00050021u
#define ROG_ACPI_BATTERY_LIMIT_MIN 40u
#define ROG_ACPI_BATTERY_LIMIT_MAX 100u
#define ROG_ACPI_KEYBOARD_BRIGHTNESS_MAX 3u
#define ROG_ACPI_DSTS 0x53545344u
#define ROG_ACPI_DEVS 0x53564544u
#define ROG_ACPI_INIT 0x54494E49u
#define ROG_ACPI_EXPECTED_CAPABILITY 0x00010003u
#define ROG_ACPI_PAYLOAD_SIZE 20u
/* The reviewed GA503QR firmware exposes exactly three thermal policies. */
#define ROG_ACPI_THERMAL_MODE_MIN 0u
#define ROG_ACPI_THERMAL_MODE_MAX 2u
/* Must match the property published by Bridge/ROGACPIBridge.cpp. */
#define ROG_ACPI_FIRMWARE_PROFILE "ga503qr-runtime-dsdt-ca55294488927e4b"

enum ROGACPIObjectType {
    ROG_ACPI_OBJECT_NONE = 0,
    ROG_ACPI_OBJECT_INTEGER = 1,
    ROG_ACPI_OBJECT_BUFFER = 2,
    ROG_ACPI_OBJECT_OTHER = 3
};

/* Native x86_64 user/kernel ABI: no pointers, padding, or variable length data. */
typedef struct ROGACPIReply {
    uint32_t magic;
    uint32_t abi;
    uint32_t evaluationStatus;
    uint32_t objectType;
    uint64_t requestID;
    uint64_t rawValue;
} ROGACPIReply;

/* Selector 3 only; existing selectors retain their 32-byte reply ABI. */
typedef struct ROGACPIFanCurveReply {
    ROGACPIReply evaluation;
    uint32_t curveLength;
    uint32_t reserved;
    uint8_t curve[ROG_ACPI_FAN_CURVE_SIZE];
} ROGACPIFanCurveReply;

#ifdef __cplusplus
extern "C" {
#endif
/* Fixed targets/methods only; no caller-selected device ID or ACPI method. */
void ROGEncodeThermalQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
/* Returns 1 and fills a 20-byte DEVS payload for mode. Returns 0 for a mode
   outside ROG_ACPI_THERMAL_MODE_MIN..MAX, and then leaves output untouched. */
int ROGEncodeThermalMode(uint32_t mode, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
/* Only CPU/GPU DSTS queries. Invalid channels leave output untouched. */
int ROGEncodeFanQuery(uint64_t channel, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
/* Accept thermal-mode values 0=balanced, 1=turbo, 2=silent; encode the
   different factory-curve mode ordering inside this fixed query. */
int ROGEncodeFactoryFanCurveQuery(uint64_t channel, uint64_t mode,
                                uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
/* Validates the entire curve before modifying output. CPU/GPU DEVS only. */
int ROGEncodeFanCurveWrite(uint64_t channel, const uint8_t *curve, size_t length,
                          uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeBatteryLimitQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeBatteryLimitWrite(uint64_t limit, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeScreenOverdriveQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeScreenOverdriveWrite(uint64_t enabled, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeKeyboardBrightnessWrite(uint64_t level, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGEncodeOverdriveSupportQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]);
int ROGIsATKEventQueueEmpty(uint64_t rawValue);
int ROGIsATKEventUnsupported(uint64_t rawValue);

/* DSTS 0x00120057 returns EC status bits, not the configured charge limit.
   The reviewed diagnostic bits 0x00100000 and 0x0200 are accepted. */
int ROGDecodeBatteryLimitStatus(uint64_t rawValue);
/* DSTS controls return 0x00010000 plus a 16-bit value. */
int ROGDecodeScreenOverdrive(uint64_t rawValue);
int ROGDecodeControlStatus(uint64_t rawValue);
#ifdef __cplusplus
}
#endif
#endif
