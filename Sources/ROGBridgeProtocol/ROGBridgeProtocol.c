#include "ROGBridgeProtocol.h"
void ROGEncodeThermalQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    for (unsigned i = 0; i < ROG_ACPI_PAYLOAD_SIZE; ++i) output[i] = 0;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(ROG_ACPI_DEVICE_ID >> (i * 8));
}
int ROGEncodeThermalMode(uint32_t mode, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (mode < ROG_ACPI_THERMAL_MODE_MIN || mode > ROG_ACPI_THERMAL_MODE_MAX) return 0;
    for (unsigned i = 0; i < ROG_ACPI_PAYLOAD_SIZE; ++i) output[i] = 0;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(ROG_ACPI_DEVICE_ID >> (i * 8));
    for (unsigned i = 0; i < 4; ++i) output[4 + i] = (uint8_t)(mode >> (i * 8));
    return 1;
}
int ROGEncodeFanQuery(uint64_t channel, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (channel != ROG_ACPI_FAN_CPU && channel != ROG_ACPI_FAN_GPU) return 0;
    const uint32_t device = channel == ROG_ACPI_FAN_CPU
        ? ROG_ACPI_CPU_FAN_DEVICE_ID : ROG_ACPI_GPU_FAN_DEVICE_ID;
    for (unsigned i = 0; i < ROG_ACPI_PAYLOAD_SIZE; ++i) output[i] = 0;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(device >> (i * 8));
    return 1;
}
int ROGEncodeFactoryFanCurveQuery(uint64_t channel, uint64_t mode,
                                uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (channel != ROG_ACPI_FAN_CPU && channel != ROG_ACPI_FAN_GPU) return 0;
    if (mode > ROG_ACPI_THERMAL_MODE_MAX) return 0;
    const uint32_t device = channel == ROG_ACPI_FAN_CPU
        ? ROG_ACPI_CPU_FAN_CURVE_DEVICE_ID : ROG_ACPI_GPU_FAN_CURVE_DEVICE_ID;
    const uint32_t factoryMode = mode == 1 ? 2 : (mode == 2 ? 1 : 0);
    for (unsigned i = 0; i < ROG_ACPI_PAYLOAD_SIZE; ++i) output[i] = 0;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(device >> (i * 8));
    output[4] = (uint8_t)factoryMode;
    return 1;
}
int ROGEncodeFanCurveWrite(uint64_t channel, const uint8_t *curve, size_t length,
                          uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!curve || !output || length != ROG_ACPI_FAN_CURVE_SIZE) return 0;
    if (channel != ROG_ACPI_FAN_CPU && channel != ROG_ACPI_FAN_GPU) return 0;
    for (unsigned i = 0; i < 8; ++i) {
        if (curve[i] > 100 || curve[i + 8] > 100) return 0;
        if (i && (curve[i] <= curve[i - 1] || curve[i + 8] < curve[i + 7])) return 0;
    }
    if (curve[15] == 0) return 0;
    const uint32_t device = channel == ROG_ACPI_FAN_CPU
        ? ROG_ACPI_CPU_FAN_CURVE_DEVICE_ID : ROG_ACPI_GPU_FAN_CURVE_DEVICE_ID;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(device >> (i * 8));
    for (unsigned i = 0; i < ROG_ACPI_FAN_CURVE_SIZE; ++i) output[4 + i] = curve[i];
    return 1;
}

static void rog_encode_device(uint32_t device, uint32_t value,
                              uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    for (unsigned i = 0; i < ROG_ACPI_PAYLOAD_SIZE; ++i) output[i] = 0;
    for (unsigned i = 0; i < 4; ++i) output[i] = (uint8_t)(device >> (i * 8));
    for (unsigned i = 0; i < 4; ++i) output[4 + i] = (uint8_t)(value >> (i * 8));
}

int ROGEncodeBatteryLimitQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output) return 0;
    rog_encode_device(ROG_ACPI_BATTERY_LIMIT_DEVICE_ID, 0, output);
    return 1;
}

int ROGEncodeBatteryLimitWrite(uint64_t limit, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output || limit < ROG_ACPI_BATTERY_LIMIT_MIN ||
        limit > ROG_ACPI_BATTERY_LIMIT_MAX) return 0;
    rog_encode_device(ROG_ACPI_BATTERY_LIMIT_DEVICE_ID, (uint32_t)limit, output);
    return 1;
}

int ROGEncodeScreenOverdriveQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output) return 0;
    rog_encode_device(ROG_ACPI_SCREEN_OVERDRIVE_DEVICE_ID, 0, output);
    return 1;
}

int ROGEncodeScreenOverdriveWrite(uint64_t enabled, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output || enabled > 1) return 0;
    rog_encode_device(ROG_ACPI_SCREEN_OVERDRIVE_DEVICE_ID, (uint32_t)enabled, output);
    return 1;
}

int ROGEncodeKeyboardBrightnessWrite(uint64_t level, uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output || level > ROG_ACPI_KEYBOARD_BRIGHTNESS_MAX) return 0;
    /* SLKB uses bit 7 to apply the level; G-Helper sends the same value. */
    rog_encode_device(ROG_ACPI_KEYBOARD_BRIGHTNESS_DEVICE_ID,
                      0x80u | (uint32_t)level, output);
    return 1;
}

int ROGEncodeOverdriveSupportQuery(uint8_t output[ROG_ACPI_PAYLOAD_SIZE]) {
    if (!output) return 0;
    rog_encode_device(ROG_ACPI_OVERDRIVE_SUPPORT_DEVICE_ID, 0, output);
    return 1;
}

int ROGIsATKEventQueueEmpty(uint64_t rawValue) {
    return rawValue == ROG_ACPI_ATK_EVENT_QUEUE_EMPTY_LOW ||
           rawValue == ROG_ACPI_ATK_EVENT_QUEUE_EMPTY_WIDE;
}

int ROGIsATKEventUnsupported(uint64_t rawValue) {
    return rawValue == ROG_ACPI_ATK_EVENT_UNSUPPORTED_LOW ||
           rawValue == ROG_ACPI_ATK_EVENT_UNSUPPORTED_WIDE;
}

int ROGDecodeBatteryLimitStatus(uint64_t rawValue) {
    /* DSTS 0x00120057 is a status read, not a configured-limit readback.
       The reviewed DSDT starts at 0x00090000 and may OR 0x00100000 and/or
       0x0200 as EC diagnostic bits. Accept only that exact reviewed shape
       plus the legacy 0x00010000 success marker without diagnostic bits. */
    const uint64_t diagnostics = rawValue & 0x00100200u;
    const uint64_t status = rawValue & ~0x00100200u;
    if (status == 0x00090000u) return 1;
    return diagnostics == 0 && status == 0x00010000u ? 1 : -1;
}

int ROGDecodeScreenOverdrive(uint64_t rawValue) {
    /* Both 0x00050019 and 0x00050020 return 0x00010000 plus 0 or 1. */
    if ((rawValue >> 16) != 0x0001u) return -1;
    if ((rawValue & 0xFFFF) == 0) return 0;
    if ((rawValue & 0xFFFF) == 1) return 1;
    return -1;
}

int ROGDecodeControlStatus(uint64_t rawValue) {
    if (ROGIsATKEventUnsupported(rawValue)) return -1;
    if ((rawValue >> 16) != 0x0001u) return -1;
    return (int)(rawValue & 0xFFFFu);
}
