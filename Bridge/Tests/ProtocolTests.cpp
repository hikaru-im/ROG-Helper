#include <assert.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <vector>
#include "ROGBridgeProtocol.h"
#include "FirmwareIdentity.h"

int main(int argc, char **argv) {
    if (argc > 2) {
        fprintf(stderr, "Usage: %s [reviewed-dsdt.aml]\n", argv[0]);
        return 2;
    }
    assert(strcmp(ROG_ACPI_BRIDGE_VERSION, "0.2.6") == 0);
    assert(ROG_ACPI_INITIALIZE_ATK_EVENTS == 14u);
    assert(ROG_ACPI_INIT == 0x54494E49u);
    static_assert(sizeof(ROGACPIReply) == 32, "reply ABI length");
    static_assert(offsetof(ROGACPIReply, requestID) == 16, "request ID ABI offset");
    static_assert(offsetof(ROGACPIReply, rawValue) == 24, "value ABI offset");
    static_assert(sizeof(ROGACPIFanCurveReply) == 56, "factory curve reply ABI length");
    static_assert(offsetof(ROGACPIFanCurveReply, curve) == 40, "factory buffer offset");
    uint8_t payload[ROG_ACPI_PAYLOAD_SIZE];
    for (auto &byte : payload) byte = 0xff;
    ROGEncodeThermalQuery(payload);
    const uint8_t expected[20] = {0x75, 0x00, 0x12, 0x00};
    for (size_t i = 0; i < 20; ++i) assert(payload[i] == expected[i]);
    puts("PASS: 20-byte query and 32-byte reply ABI");

    // DEVS mode payload: fixed device ID in the first DWORD, mode in the second.
    uint8_t modePayload[ROG_ACPI_PAYLOAD_SIZE];
    for (uint32_t mode = ROG_ACPI_THERMAL_MODE_MIN; mode <= ROG_ACPI_THERMAL_MODE_MAX; ++mode) {
        for (auto &byte : modePayload) byte = 0xff;
        assert(ROGEncodeThermalMode(mode, modePayload) == 1);
        const uint8_t expectedMode[20] = {0x75, 0x00, 0x12, 0x00,
                                          static_cast<uint8_t>(mode), 0, 0, 0};
        for (size_t i = 0; i < 20; ++i) assert(modePayload[i] == expectedMode[i]);
    }
    for (auto &byte : modePayload) byte = 0xff;
    assert(ROGEncodeThermalMode(ROG_ACPI_THERMAL_MODE_MAX + 1, modePayload) == 0);
    assert(ROGEncodeThermalMode(0xffffffffu, modePayload) == 0);
    // A rejected mode must not leave a half-built payload behind.
    for (size_t i = 0; i < 20; ++i) assert(modePayload[i] == 0xff);
    puts("PASS: DEVS mode payload is range-checked and pinned to device 0x00120075");

    for (uint64_t channel = 0; channel <= 1; ++channel) {
        assert(ROGEncodeFanQuery(channel, payload) == 1);
        const uint8_t fanExpected[20] = {static_cast<uint8_t>(0x13 + channel), 0x00, 0x11, 0x00};
        for (size_t i = 0; i < 20; ++i) assert(payload[i] == fanExpected[i]);
    }
    for (auto &byte : payload) byte = 0xff;
    for (uint64_t channel : {2ULL, 0x100000000ULL, 0x100000001ULL, ~0ULL}) {
        assert(ROGEncodeFanQuery(channel, payload) == 0);
        for (auto byte : payload) assert(byte == 0xff);
    }
    puts("PASS: CPU/GPU DSTS payloads only; full-width invalid channels rejected");

    const uint8_t factoryModes[3] = {0, 2, 1};
    for (uint64_t channel = 0; channel <= 1; ++channel) {
        for (uint64_t mode = 0; mode <= 2; ++mode) {
            assert(ROGEncodeFactoryFanCurveQuery(channel, mode, payload) == 1);
            const uint8_t expectedCurve[20] = {static_cast<uint8_t>(0x24 + channel), 0x00, 0x11, 0x00,
                                               factoryModes[mode]};
            for (size_t i = 0; i < 20; ++i) assert(payload[i] == expectedCurve[i]);
        }
    }
    for (auto &byte : payload) byte = 0xff;
    for (uint64_t invalid : {3ULL, 0x100000000ULL, 0x100000001ULL, ~0ULL}) {
        assert(ROGEncodeFactoryFanCurveQuery(0, invalid, payload) == 0);
        assert(ROGEncodeFactoryFanCurveQuery(invalid, 0, payload) == 0);
        for (auto byte : payload) assert(byte == 0xff);
    }
    assert(ROGEncodeFactoryFanCurveQuery(2, 0, payload) == 0);
    puts("PASS: all six fixed factory curve queries, mode remapping and 56-byte ABI");

    const uint8_t validCurve[16] = {55,62,66,70,74,76,77,78,1,9,18,27,36,60,60,60};
    for (uint64_t channel = 0; channel <= 1; ++channel) {
        assert(ROGEncodeFanCurveWrite(channel, validCurve, 16, payload) == 1);
        assert(payload[0] == 0x24 + channel && payload[1] == 0 && payload[2] == 0x11 && payload[3] == 0);
        for (size_t i = 0; i < 16; ++i) assert(payload[4+i] == validCurve[i]);
    }
    for (auto &byte : payload) byte = 0xff;
    for (uint64_t channel : {2ULL, 0x100000000ULL, 0x100000001ULL, ~0ULL}) {
        assert(ROGEncodeFanCurveWrite(channel, validCurve, 16, payload) == 0);
        for (auto byte : payload) assert(byte == 0xff);
    }
    for (size_t length : {size_t(0), size_t(15), size_t(17)})
        assert(ROGEncodeFanCurveWrite(0, validCurve, length, payload) == 0);
    assert(ROGEncodeFanCurveWrite(0, nullptr, 16, payload) == 0);
    assert(ROGEncodeFanCurveWrite(0, validCurve, 16, nullptr) == 0);
    for (unsigned failure = 0; failure < 5; ++failure) {
        uint8_t invalid[16];
        for (size_t i = 0; i < 16; ++i) invalid[i] = validCurve[i];
        switch (failure) {
        case 0: invalid[7] = 101; break;
        case 1: invalid[15] = 101; break;
        case 2: invalid[2] = invalid[1]; break;
        case 3: invalid[10] = 0; break;
        case 4: for (size_t i = 8; i < 16; ++i) invalid[i] = 0; break;
        }
        assert(ROGEncodeFanCurveWrite(0, invalid, 16, payload) == 0);
    }
    for (auto byte : payload) assert(byte == 0xff);
    puts("PASS: fixed CPU/GPU curve DEVS targets; exact shape/range/order checked before payload mutation");

    for (auto &byte : payload) byte = 0xff;
    assert(ROGEncodeBatteryLimitQuery(payload) == 1);
    const uint8_t batteryQuery[20] = {0x57, 0x00, 0x12, 0x00};
    for (size_t i = 0; i < 20; ++i) assert(payload[i] == batteryQuery[i]);
    for (uint64_t limit : {40ULL, 60ULL, 80ULL, 100ULL}) {
        assert(ROGEncodeBatteryLimitWrite(limit, payload) == 1);
        for (size_t i = 0; i < 20; ++i)
            assert(payload[i] == (i == 4 ? (uint8_t)limit : batteryQuery[i]));
    }
    for (uint64_t invalid : {0ULL, 39ULL, 101ULL, ~0ULL}) {
        for (auto &byte : payload) byte = 0xff;
        assert(ROGEncodeBatteryLimitWrite(invalid, payload) == 0);
        for (auto byte : payload) assert(byte == 0xff);
    }
    assert(ROGDecodeBatteryLimitStatus(0x00090000) == 1);
    assert(ROGDecodeBatteryLimitStatus(0x00010000) == 1);
    assert(ROGDecodeBatteryLimitStatus(0x00190000) == 1);
    assert(ROGDecodeBatteryLimitStatus(0x00090200) == 1);
    assert(ROGDecodeBatteryLimitStatus(0x00190200) == 1);
    assert(ROGDecodeBatteryLimitStatus(0x000100FF) == -1);
    assert(ROGDecodeBatteryLimitStatus(0x000900FF) == -1);
    assert(ROGDecodeBatteryLimitStatus(0x00110000) == -1);
    assert(ROGDecodeBatteryLimitStatus(0x00090400) == -1);
    assert(ROGDecodeBatteryLimitStatus(0) == -1);

    assert(ROGEncodeScreenOverdriveQuery(payload) == 1);
    assert(payload[0] == 0x19 && payload[1] == 0 && payload[2] == 0x05 && payload[3] == 0);
    assert(ROGEncodeScreenOverdriveWrite(1, payload) == 1 && payload[4] == 1);
    assert(ROGEncodeScreenOverdriveWrite(0, payload) == 1 && payload[4] == 0);
    for (auto &byte : payload) byte = 0xff;
    assert(ROGEncodeScreenOverdriveWrite(2, payload) == 0);
    for (auto byte : payload) assert(byte == 0xff);
    assert(ROGDecodeScreenOverdrive(0x00010001) == 1);
    assert(ROGDecodeScreenOverdrive(0x00010000) == 0);
    assert(ROGDecodeScreenOverdrive(0x00090001) == -1);
    assert(ROGDecodeScreenOverdrive(1) == -1);
    assert(ROGDecodeScreenOverdrive(0xFFFFFFFE) == -1);

    assert(ROGEncodeOverdriveSupportQuery(payload) == 1);
    assert(payload[0] == 0x20 && payload[1] == 0 && payload[2] == 0x05 && payload[3] == 0
           && payload[4] == 0);
    for (uint64_t level = 0; level <= 3; ++level) {
        assert(ROGEncodeKeyboardBrightnessWrite(level, payload) == 1);
        /* DSDT SLKB applies the masked level only when bit 7 is set. */
        assert(payload[4] == (0x80u | level));
    }
    for (auto &byte : payload) byte = 0xff;
    assert(ROGEncodeKeyboardBrightnessWrite(4, payload) == 0);
    for (auto byte : payload) assert(byte == 0xff);
    assert(ROGDecodeControlStatus(0x00010001) == 1);
    assert(ROGDecodeControlStatus(0xFFFFFFFE) == -1);
    assert(ROGIsATKEventQueueEmpty(0xFFFFFFFFu));
    assert(ROGIsATKEventQueueEmpty(UINT64_MAX));
    assert(ROGIsATKEventUnsupported(0xFFFFFFFEu));
    assert(ROGIsATKEventUnsupported(0xFFFFFFFFFFFFFFFEull));
    puts("PASS: battery limit, screen overdrive, keyboard brightness and ATK sentinels are fixed and range-checked");

    if (argc == 1) {
        puts("SKIP: firmware identity checks require the reviewed runtime GA503QR DSDT");
        return 0;
    }

    FILE *file = fopen(argv[1], "rb");
    assert(file && fseek(file, 0, SEEK_END) == 0);
    long size = ftell(file);
    assert(size > 0 && fseek(file, 0, SEEK_SET) == 0);
    std::vector<uint8_t> bytes(static_cast<size_t>(size));
    assert(fread(bytes.data(), 1, bytes.size(), file) == bytes.size());
    assert(fclose(file) == 0);
    assert(ROGMatchesReviewedDSDT(bytes.data(), bytes.size()));
    puts("PASS: reviewed runtime GA503QR DSDT matches");

    assert(!ROGMatchesReviewedDSDT(nullptr, bytes.size()));
    assert(!ROGMatchesReviewedDSDT(bytes.data(), bytes.size() - 1));
    assert(!ROGMatchesReviewedDSDT(bytes.data(), bytes.size() + 1));
    bytes.back() ^= 0x40;
    assert(!ROGMatchesReviewedDSDT(bytes.data(), bytes.size()));
    // A different firmware can still have a correct ACPI checksum. Reject it too.
    unsigned sum = 0;
    for (uint8_t byte : bytes) sum += byte;
    bytes[9] = static_cast<uint8_t>(bytes[9] - (sum & 0xff));
    assert(!ROGMatchesReviewedDSDT(bytes.data(), bytes.size()));
    puts("PASS: malformed and changed DSDTs, including checksum-correct changes, are rejected");
    return 0;
}
