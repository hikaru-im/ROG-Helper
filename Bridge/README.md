# ROGACPIBridge

当前源码版本为 0.2.6。ATK 事件使用 `GANQ` 轮询，首次轮询前执行固定固件初始化；App 同时保留 HID 输入路径。实机加载记录对应 0.2.5，0.2.6 的加载和唤醒行为仍待验证。

从仓库根目录运行 `make -C Bridge check` 可验证协议与构建产物。若已取得审阅过的本机固件样本，运行 `make -C Bridge check DSDT=/absolute/path/to/reviewed-dsdt.aml` 可增跑指纹和篡改拒绝测试。样本由使用者提供并保留在本机，无样本时该项显示 `SKIP`。

它只匹配 `_UID == "ATK"` 的 `PNP0C14`/`ATKD`，0.2.2 开放四个固定 selector（能力查询、三档写入、风扇转速查询、厂家曲线查询），不接受调用方传入的设备 ID、method ID 或任意 buffer。2026-10-25 已备份并部署 ESP/项目文件，经用户重启确认加载及 GUI 转速/六组厂家曲线读取成功，ABI 保持 2；曲线写入及冷却安全未验证。

## 0.2.5 ATK panic remediation

0.2.4 panicked three times in `ipc_port_release_send` after the user client
copied and later released an async ATK notification reference it did not own.
0.2.5 removes the callback registration path completely. Selectors 12 and 13
are reserved and return `kIOReturnUnsupported`; the safe selector 11 remains
available for serialized user-space polling. The bridge publishes
`SupportsATKEventPolling = true`; clients must not infer polling support from
the legacy `SupportsATKEvents` flag alone because 0.2.4 also advertised that
flag. `make check` rejects source that reintroduces
`releaseAsyncReference64`, either registration selector, or removes the
polling-capability property.

Version 0.2.5 was loaded by the kernel after reboot on the test machine.

## 0.2.0 三档写入

selector 1 `SET_THERMAL_MODE` 接受一个标量（0=均衡、1=增强、2=静音），在内核里构造
20 字节 DEVS 参数并执行：

```text
ATKD.WMNB(0, DEVS=0x53564544, [0x00120075, mode, 0, 0, 0])
```

- 越界模式在 user client 层就以 `kIOReturnBadArgument` 拒绝；先按完整 64 位比较，避免截断后看似合法。
- 所有 selector 共用同一把 `requestLock` 串行化：`TryLock` 失败返回 `kIOReturnBusy`，不排队也不重试。
- 发布属性 `BridgeABI = 2`、`SupportsThermalModeWrite = true`（取代 0.1.1 的 `ReadOnly`），
  `FirmwareProfile` 与已审阅的运行时 DSDT 指纹一致。
- 固件 setter 末尾无条件 `Return(One)` 且不传播 EC 错误，所以调用方只能把成功记为"已发送"。

`make check` 覆盖：20 字节 DSTS 与 32 字节 reply ABI、DEVS payload 的取值与越界拒绝、
运行时 DSDT 指纹及畸形/校验和正确的篡改拒绝，以及构建产物的符号与调用点检查。

## 第一阶段（0.1.1，只读原型）

它只开放一个 `queryCapability` selector，并固定执行：

```text
ATKD.WMNB(0, DSTS, [0x00120075, 0, 0, 0, 0])
```

参数缓冲区为 20 字节，因为本机 `WMNB` 创建五个 DWORD 字段。用户态不能传入设备 ID、method ID 或任意 buffer。原型不实现 `DEVS`，不调用 `INIT`，不修改 EFI，也不包含自动加载配置。

```sh
make
```

该 Makefile 只构建 x86_64 kext 原型，不代表当前系统允许加载；安装、签名、加载和实际 ACPI 调用必须单独审核和验证。`Info.plist` 只匹配注册表节点 `ATKD`，`start` 还会检查父节点、`_UID` 和完整 DSDT 指纹，因此不要在未审阅的机器上安装。

## 0.1.1 匹配诊断

2026-09-16 实机只读 `IOServiceMatchPropertyTable` 检查确认 `ATKD` 和
`PNP0C14` 都返回匹配，`PNP0c14` 不匹配。ATKD 的 IOService 子节点数为 0；
目前没有驱动类别冲突的证据。因此保留 `IONameMatch=ATKD` 和全部固件检查。
只读工具源码位于 `Tools/inspect-matching.m`，不加载驱动、不打开 user client。

0.1.1 在 provider 上发布 `ROGBridgeDiagnosticVersion`、`ROGBridgeMatchStage`，
以及读取到的 DSDT 长度、FNV-1a 和校验和。`probe` 被拒绝后仍能从 ATKD
读取诊断，避免依赖启动日志保留。阶段依次为 super-probe/provider/node/parent/uid/
dsdt-unavailable/firmware-accepted（或 dsdt-mismatch）/super-start/allocate-lock/registered。
匹配阶段不执行 AML；所有校验通过才注册 bridge。缺少诊断属性本身不能证明根因，
需同时确认加载版本和 personality。

```sh
ioreg -r -n ATKD -l -w0
ioreg -r -c ROGACPIBridge -l -w0
```

原始 DSDT SHA-256：`88a6942c496bf41d2d91d0ae2b5bc09b5d65ed5ddf696540e56c65666cb7ac65`。
# Fan speed extension (candidate 0.2.1)

The additive ABI 2 selector `ROG_ACPI_QUERY_FAN_SPEED` accepts only CPU=0 or
GPU=1. It constructs fixed DSTS requests, uses the same serialization/privilege
checks, and never submits a fan DEVS request. `SupportsFanSpeedRead` gates its
use; older ABI 2 bridges do not have this selector. Curve writes remain closed.

## Factory-curve extension (candidate 0.2.2)

Selector 3 `ROG_ACPI_QUERY_FACTORY_FAN_CURVE` accepts two full-width scalars:
CPU=0/GPU=1 and thermal mode 0=balanced/1=turbo/2=silent. The fixed C encoder
swaps the factory selector values 1/2 and constructs DSTS only. Invalid values,
including 64-bit truncation aliases, are refused before AML evaluation.

Its separate `ROGACPIFanCurveReply` is 56 bytes: the original 32-byte envelope,
length/reserved UInt32 fields and 16 curve bytes at offset 40. Only exact-length
OSData is copied; the actual returned length/type remains diagnostic evidence.
Older selectors retain their 32-byte replies. `SupportsFactoryFanCurveRead`
gates use and `SupportsFanCurveWrite` is false. The same request lock, root
checks and reviewed firmware fingerprint apply; no custom-curve setter exists.

GDFC's mailbox slot-selection return is ignored inside firmware. Verify the actual
slot selection on the device. That deployed read-only
batch reported seven PASS checks; the current 0.2.3 source candidate reports
eight, including its write protocol checks. These do not execute AML or prove
cooling behavior.

## Restricted curve write (candidate 0.2.3, source only)

Selector 4 `ROG_ACPI_SET_FAN_CURVE` adds one full-width channel scalar and
exactly 16 structure-input bytes, with the original 32-byte reply. It targets
only CPU `0x00110024` / GPU `0x00110025` through DEVS. The shared encoder checks
the complete input before constructing the payload: eight strictly increasing
temperatures in 0...100, eight nondecreasing percentages in 0...100, not all zero.
Invalid size, channels (including truncation aliases), ranges and ordering are
refused before AML. No caller-selected method/device ID or generic EC operation.

The candidate publishes `SupportsFanCurveWrite = true`; deployed 0.2.2 remains
false. ABI 2 and existing selectors are unchanged. Root checks, serialization
and exact reviewed DSDT pin remain required. Kernel validation is structural;
the helper separately enforces its own recent factory reference and duty floor.
Root direct access does not have the helper's reference cache/expiry policy.
Neither layer establishes a physical safety limit or successful mailbox slot
selection. An integer 1 means submission only, not cooling or policy readback.

`make check` reports eight PASS checks for the candidate, including malformed
curve encodings. These do not load the driver or execute AML. No candidate
deployment occurred. The App candidate has a confirmation-gated Apply/Restore
entry backed by fakes in tests; full-speed Calibration remains disabled. None
of these GUI checks performs a live firmware write.
