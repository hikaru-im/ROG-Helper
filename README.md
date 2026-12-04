# ROG-Helper

ROG-Helper 是面向 ASUS ROG Zephyrus G15 GA503QR（Ryzen 9 5900HS）的 macOS 菜单栏应用、控制面板和命令行工具。实机验证环境为 macOS Tahoe。

## 功能与依赖

| 功能 | 设备或依赖 |
| --- | --- |
| 键盘背光、白光常亮和呼吸灯效 | GA503QR 内置键盘的 HID 接口。App 与菜单栏共享状态，写入后尝试回读亮度、灯效和速度。 |
| CPU 温度、功耗、频率和负载 | 需要兼容的 `AMDRyzenCPUPowerManagement` 用户客户端，已核对版本为 0.7.2。 |
| 性能档位、风扇转速、厂家曲线和自定义曲线 | 依赖兼容的 ROGACPIBridge，部分操作还需安装并授权特权 helper。App 根据实际探测到的能力显示可用操作。 |
| Fn 快捷键 | 支持的动作取决于该键能否通过 HID 或 ACPI 提供事件，以及 macOS 是否提供对应控制接口。 |

## 从源码运行

以下命令使用 macOS Tahoe 和 Xcode 26.5 验证。从仓库根目录构建并打开 App：

```sh
./build-app.sh
open ./ROG-Helper.app
```

构建脚本会在仓库根目录生成临时签名的 `ROG-Helper.app`。打开后可从菜单栏进入主窗口。可先使用键盘灯和读取功能，按需安装特权 helper。

安装或更新 helper 前，先确认当前 App 的签名与配对信息：

```sh
ROG_REQUIRE_OS_CHECK=on ./scripts/install-helper.sh --preflight
```

预检通过后，可从 App 的「安装／更新」入口输入管理员密码。重新构建 App 后需要重新配对，因为 helper 的允许清单绑定 App 的代码签名哈希。

## 命令行

```sh
./ROG-Helper.app/Contents/MacOS/rog-helper list
./ROG-Helper.app/Contents/MacOS/rog-helper keyboard-status
./ROG-Helper.app/Contents/MacOS/rog-helper cpu-status
```

需要修改硬件状态的 CLI 命令要求显式传入 `--write`。在源码目录运行 `swift run rog-helper help` 可查看完整参数。

## 测试与版本状态

```sh
swift test
make -C Bridge check
```

首个源码版本为 **App 0.2.23 build 26**、**Bridge 0.2.6**。该源码通过 296 项 Swift 测试、Bridge 协议与构建产物检查，以及 App 签名和 helper 安装预检。Bridge 测试可通过 `make -C Bridge check DSDT=/absolute/path/to/dsdt.aml` 增跑已审阅的固件样本检查。

Bridge **0.2.5** 有该测试机重启后的加载记录。**0.2.6** 的实际加载、Fn 键与唤醒行为仍需复测。Bridge 会核对 DSDT 指纹，其他机型和 BIOS 版本需单独验证。参见 [Bridge 使用说明](Bridge/README.md)。

EFI 配置由独立仓库维护。旧版校准流程留有历史处置记录。[OpenCore 仓库](https://github.com/hikaru-im/ROG-G15-GA503QR-Opencore) · [0.2.17 校准历史文档](CALIBRATION-RECOVERY.md)

## 参考项目

- GA503 风扇和 Aura 控制参考 [G-Helper](https://github.com/seerge/g-helper)。
- ASUS 键盘灯协议参考 [macRogAuraCore](https://github.com/black-dragon74/macRogAuraCore) 和 [rogauracore](https://github.com/wroberts/rogauracore)。
- AMD CPU 遥测接口参考 [SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor)。
