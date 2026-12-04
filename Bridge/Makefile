SDKROOT ?= $(shell xcrun --show-sdk-path)
MACOSX_DEPLOYMENT_TARGET ?= 26.5
KH = $(SDKROOT)/System/Library/Frameworks/Kernel.framework/Headers
BUILD_DIR = ../.build/acpi-bridge
DSDT ?=
KEXT = $(BUILD_DIR)/ROGACPIBridge.kext
SHARED = ../Sources/ROGBridgeProtocol
KCFLAGS = -arch x86_64 -mmacosx-version-min=$(MACOSX_DEPLOYMENT_TARGET) -isysroot "$(SDKROOT)" -I"$(KH)" -I$(SHARED)/include -O2 -g -Wall -Wextra -Werror -mkernel -DKERNEL -DKEXT -fno-builtin -fno-common -fno-stack-protector
KCPPFLAGS = $(KCFLAGS) -std=c++14 -nostdinc++ -fapple-kext -fno-exceptions -fno-rtti
OBJECTS = $(BUILD_DIR)/ROGACPIBridge.o $(BUILD_DIR)/Module.o $(BUILD_DIR)/Protocol.o
.PHONY: all clean check
all: $(KEXT)/Contents/MacOS/ROGACPIBridge
clean:
	rm -rf $(BUILD_DIR)
$(BUILD_DIR):
	mkdir -p $@
$(BUILD_DIR)/ROGACPIBridge.o: ROGACPIBridge.cpp FirmwareIdentity.h $(SHARED)/include/ROGBridgeProtocol.h | $(BUILD_DIR)
	xcrun clang++ $(KCPPFLAGS) -c $< -o $@
$(BUILD_DIR)/Module.o: Module.c | $(BUILD_DIR)
	xcrun clang $(KCFLAGS) -c $< -o $@
$(BUILD_DIR)/Protocol.o: $(SHARED)/ROGBridgeProtocol.c $(SHARED)/include/ROGBridgeProtocol.h | $(BUILD_DIR)
	xcrun clang $(KCFLAGS) -c $< -o $@
$(KEXT)/Contents/MacOS/ROGACPIBridge: $(OBJECTS) Info.plist
	mkdir -p $(KEXT)/Contents/MacOS
	cp Info.plist $(KEXT)/Contents/Info.plist
	xcrun clang++ -arch x86_64 -mmacosx-version-min=$(MACOSX_DEPLOYMENT_TARGET) -isysroot "$(SDKROOT)" -nostdlib -Wl,-kext -Wl,-export_dynamic $(OBJECTS) -lkmodc++ -lkmod -lcc_kext -o $@
	chmod 755 $@
$(BUILD_DIR)/ProtocolHost.o: $(SHARED)/ROGBridgeProtocol.c $(SHARED)/include/ROGBridgeProtocol.h | $(BUILD_DIR)
	xcrun clang -Wall -Wextra -Werror -I$(SHARED)/include -c $< -o $@
$(BUILD_DIR)/protocol-tests: Tests/ProtocolTests.cpp FirmwareIdentity.h $(BUILD_DIR)/ProtocolHost.o
	xcrun clang++ -std=c++14 -Wall -Wextra -Werror -I. -I$(SHARED)/include $< $(BUILD_DIR)/ProtocolHost.o -o $@
check: all $(BUILD_DIR)/protocol-tests
	$(BUILD_DIR)/protocol-tests $(if $(strip $(DSDT)),"$(DSDT)")
	python3 verify-build.py $(KEXT)
