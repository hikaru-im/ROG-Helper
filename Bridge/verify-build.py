#!/usr/bin/env python3
"""Offline bundle/ABI checks. Never loads a driver or executes a firmware method."""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import struct
import subprocess
import sys

source = Path(__file__).resolve().parent
bundle = Path(sys.argv[1]).resolve()
assert bundle.suffix == '.kext' and bundle.is_dir(), 'Pass a built .kext directory'
info = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
assert info == plistlib.loads((source / 'Info.plist').read_bytes())
assert info['CFBundleIdentifier'] == 'com.hikaru.ROGACPIBridge'
assert info['CFBundleExecutable'] == 'ROGACPIBridge'
assert info['CFBundlePackageType'] == 'KEXT'
personality = info['IOKitPersonalities']['ROGACPIBridge']
assert personality['IOProviderClass'] == 'IOACPIPlatformDevice'
assert personality['IONameMatch'] == 'ATKD'
binary = bundle / 'Contents/MacOS' / info['CFBundleExecutable']
data = binary.read_bytes()
magic, cpu, _, kind, ncmds, sizeofcmds, _, _ = struct.unpack_from('<8I', data)
assert (magic, cpu, kind) == (0xfeedfacf, 0x1000007, 11), 'Expected x86_64 MH_KEXT_BUNDLE'
assert 32 + sizeofcmds <= len(data)
segments, constructor = [], False
pos = 32
for _ in range(ncmds):
    command, size = struct.unpack_from('<II', data, pos)
    assert size >= 8 and pos + size <= 32 + sizeofcmds
    if command == 0x19:
        name, address, virtual_size, offset, file_size, _, _, sections, _ = struct.unpack_from('<16sQQQQIIII', data, pos + 8)
        assert size >= 72 + 80 * sections
        segments.append((name.rstrip(b'\0'), address, virtual_size, offset, file_size))
        for index in range(sections):
            if data[pos+72+index*80:pos+88+index*80].rstrip(b'\0') == b'__mod_init_func':
                constructor = True
    pos += size
assert pos == 32 + sizeofcmds and constructor, 'C++ service constructors are required'
symbols = subprocess.check_output(['xcrun', 'nm', str(binary)], text=True)
def defined(name):
    match = re.search(r'^([0-9a-f]+)\s+(\w)\s+' + re.escape(name) + r'$', symbols, re.M)
    assert match and match[2] != 'U', name + ' must be defined (not merely referenced)'
    return int(match[1], 16)
def file_offset(address):
    for _, start, _, offset, length in segments:
        if start <= address < start + length:
            return offset + address - start
    raise AssertionError('Address is outside file-backed segments')
start, stop = defined('__start'), defined('__stop')
for name in ['__realmain', '__antimain', '_ROGEncodeThermalQuery', '_ROGEncodeThermalMode',
             '_ROGEncodeFanQuery', '_ROGEncodeFactoryFanCurveQuery', '_ROGEncodeFanCurveWrite']:
    defined(name)
kmod = file_offset(defined('_kmod_info'))
assert data[kmod+16:kmod+80].split(b'\0')[0].decode() == info['CFBundleIdentifier']
assert data[kmod+80:kmod+144].split(b'\0')[0].decode() == info['CFBundleVersion']
assert struct.unpack_from('<QQ', data, kmod+180) == (start, stop), 'kmod entrypoint pointers'
for address in [start, stop]:
    assert any(name == b'__TEXT' and base <= address < base+length for name, base, length, _, _ in segments)
code = (source / 'ROGACPIBridge.cpp').read_text()
assert sorted(re.findall(r'->evaluateObject\("([^"]+)"', code)) == ['GANQ', 'WMNB']
assert 'evaluateInteger(' not in code and '0x53564544' not in code
assert 'releaseAsyncReference64' not in code
assert 'sendAsyncResult64WithOptions' not in code
assert 'messageClients(' not in code
assert 'ROG_ACPI_REGISTER_ATK_EVENT' not in code
assert 'ROG_ACPI_UNREGISTER_ATK_EVENT' not in code
assert 'case ROG_ACPI_INITIALIZE_ATK_EVENTS:' in code
assert 'case ROG_ACPI_QUERY_ATK_EVENT:' in code
assert 'setProperty("SupportsATKEvents", true)' in code
assert 'setProperty("SupportsATKEventPolling", true)' in code
assert 'setProperty("SupportsATKEventInitialization", true)' in code
atk_initialize = code.split('IOReturn ROGACPIBridge::initializeATKEvents(', 1)[1].split('\n}', 1)[0]
assert 'evaluateWMNBLocked(payload, ROG_ACPI_INIT, reply)' in atk_initialize
assert 'atkEventsInitialized = true' in atk_initialize
fan_query = code.split('IOReturn ROGACPIBridge::queryFanSpeed(', 1)[1].split('\n}', 1)[0]
assert 'ROGEncodeFanQuery(channel, payload)' in fan_query
assert 'evaluateWMNB(payload, ROG_ACPI_DSTS, reply)' in fan_query
assert 'ROG_ACPI_DEVS' not in fan_query
curve_query = code.split('IOReturn ROGACPIBridge::queryFactoryFanCurve(', 1)[1].split('\n}', 1)[0]
assert 'ROGEncodeFactoryFanCurveQuery(channel, mode, payload)' in curve_query
assert 'evaluateWMNB(payload, ROG_ACPI_DSTS,' in curve_query and 'ROG_ACPI_DEVS' not in curve_query
curve_write = code.split('IOReturn ROGACPIBridge::requestFanCurve(', 1)[1].split('\n}', 1)[0]
assert 'ROGEncodeFanCurveWrite(channel, curve, length, payload)' in curve_write
assert 'evaluateWMNB(payload, ROG_ACPI_DEVS, reply)' in curve_write
assert 'setProperty("SupportsFanCurveWrite", true)' in code
assert 'args->structureInputSize != ROG_ACPI_FAN_CURVE_SIZE' in code
print('PASS: x86_64 kext, metadata, defined entrypoints, kmod pointers, C++ registration, fixed WMNB call site')
record = {'artifact': str(bundle), 'binary_sha256': hashlib.sha256(data).hexdigest(),
          'version': info['CFBundleVersion'], 'bundle_validation': 'passed',
          'hardware_calls': False, 'driver_loaded': False,
          'limits': 'Static checks only; kernel matching, permissions, lifecycle and AML behavior need runtime validation.'}
(bundle.parent / 'bundle-validation.json').write_text(json.dumps(record, indent=2) + '\n')
