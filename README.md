# ROG-Helper

ROG-Helper 是面向 ASUS ROG Zephyrus G15 GA503QR（Ryzen 9 5900HS，macOS Tahoe）的菜单栏应用和命令行工具。它通过 HID 调节键盘背光、白光常亮和呼吸灯效，通过兼容的 ROGACPIBridge 和特权 helper 提供性能档位、风扇和部分 Fn 键功能。CPU 遥测使用与本机已验证版本匹配的 AMDRyzenCPUPowerManagement 接口。

本仓库的 App 源码版本为 **0.2.23 build 26**，Bridge 源码版本为 **0.2.6**。本机已有 Bridge 0.2.5 的重启加载记录，0.2.6 的加载和唤醒行为仍待实机验证。Bridge 会校验已审阅固件的 DSDT 指纹，其他机型和 BIOS 版本需要单独验证。

## 构建与测试

使用 macOS Tahoe 和 Xcode 26.5，首先确认 Xcode 已设为活动开发工具。

```sh
swift test
./build-app.sh
ROG_REQUIRE_OS_CHECK=on ./scripts/install-helper.sh --preflight
make -C Bridge check
```

`build-app.sh` 在仓库根目录生成临时签名的 `ROG-Helper.app`。预检核对 App 和内置 helper 的签名与安装参数。Bridge 测试会编译内核扩展，再验证协议和构建产物。拿到已审阅的本机固件样本后，可以用 `make -C Bridge check DSDT=/absolute/path/to/dsdt.aml` 增跑固件指纹检查。没有样本时，测试会明确报告该项跳过。

散热模式、风扇曲线和 Fn 键的实机行为需要分别验收。桥接与固件匹配要求见 [Bridge 使用说明](Bridge/README.md)。旧版校准流程的异常处置记录见 [0.2.17 历史文档](CALIBRATION-RECOVERY.md)。EFI 配置由 [ROG-G15-GA503QR-Opencore](https://github.com/hikaru-im/ROG-G15-GA503QR-Opencore) 维护。

## 参考项目

- GA503 风扇和 Aura 控制参考 [G-Helper](https://github.com/seerge/g-helper)。
- ASUS 键盘灯协议参考 [macRogAuraCore](https://github.com/black-dragon74/macRogAuraCore) 和 [rogauracore](https://github.com/wroberts/rogauracore)。
- AMD CPU 遥测接口参考 [SMCAMDProcessor](https://github.com/trulyspinach/SMCAMDProcessor)。
