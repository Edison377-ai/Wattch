# Wattch

> **watt + watch** —— 一个常驻菜单栏的 macOS 电池功率表。

不只是「还剩百分之几」：Wattch 显示电池此刻到底在出多少瓦、适配器进来多少瓦、系统吃掉多少瓦，并且把**充电上限**和**低电量模式**放到一次点击之内。

<p align="center">
  <img src="docs/preview.png" width="330" alt="面板">
  <img src="docs/settings.png" width="330" alt="设置">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/macOS-13%2B-blue" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-5.9-orange" alt="Swift 5.9">
  <img src="https://img.shields.io/github/v/release/Edison377-ai/Wattch?label=release" alt="Release">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="MIT">
</p>

## 功能

- **实时功率**：电池充放电瓦数（负数=放电）、适配器输入功率、系统负载，以及当前真实的供电来源——适配器供电、电池供电，还是「适配器功率不足、电池在补电」。三条功率都来自 SMC 快采样，每秒刷新一次。
- **菜单栏常驻**：三种图标样式（数字在电池内 / 电池图标 + 百分比 / 仅数字）。「数字在电池内」按系统原生电池画：没有描边，底层半透明轨道 + 上层实色电量，数字与闪电从两层中镂空；接上电源即变绿（不等系统确认「正在充电」），低电量模式时变琥珀，其余情况跟随菜单栏前景色自动明暗。
- **低电量模式一键切换**：在面板顶部直接点，不用进系统设置（首次使用需授权一次，见下文）。
- **充电上限 80–100%**：到达上限自动停止充电，电量降回上限后自动恢复，避免长期满电存放。
- **电池温度**：读电池包内的温度传感器（`AppleSmartBatteryPack`），超过 40 ℃ 时变琥珀色提醒。
- **登录时启动**：设置里一个开关，走系统 `SMAppService`，可在「系统设置 › 通用 › 登录项」里看到并管理。
- **自动检查更新**：每天查一次 GitHub Release；发现新版本可在菜单或设置里一键下载安装，装完自动重启。也可随时手动检查。受限网络可在设置里填写代理（`host:port`）。
- **纯本地**：不联网、不上报、无遥测，不收集任何信息。

## 系统要求

- macOS 13 Ventura 或更新版本
- 当前 Release 构建为 **arm64（Apple Silicon）**；Intel 机型请自行编译（见下文）

## 安装

### 下载现成包（推荐）

从 [Releases](https://github.com/Edison377-ai/Wattch/releases/latest) 下载 `Wattch-1.5.dmg`，双击挂载后，把 **wattch** 图标拖到右侧的「Applications」文件夹上，然后推出磁盘映像即可。

本地 ad-hoc 签名、未做苹果公证，首次打开若提示「无法验证开发者」：右键 → 打开，或执行 `xattr -cr /Applications/Wattch.app`。

### 从源码构建

```bash
git clone https://github.com/Edison377-ai/Wattch.git
cd Wattch
./build.sh
open Wattch.app
```

生成的 `Wattch.app` 是自包含的（约 600 KB，只链接系统框架），可以直接拖进 `/Applications`。

Intel 机型额外加架构参数：

```bash
swift build --disable-sandbox -c release --arch x86_64
```

## 权限说明

两个功能需要额外权限，都是**可选**的：不授权也能正常显示功率。

### 低电量模式（首次切换时授权一次）

切换低电量模式本质是执行 `pmset -a lowpowermode 0|1`，需要 root。App 会弹一次系统管理员授权框，脚本按顺序尝试两种方案：

1. **sudoers 白名单** —— 写入 `/etc/sudoers.d/batterypower`，只放开两条命令：
   ```
   <你的用户名> ALL=(root) NOPASSWD: /usr/bin/pmset -a lowpowermode 0, /usr/bin/pmset -a lowpowermode 1
   ```
   写入后用 `visudo -cf` 与 `sudo -n -l` 双重校验，校验失败会自动删除并降级到方案 2。
2. **launchd 守护** —— 写入 `/Library/LaunchDaemons/local.workbuddy.BatteryPower.lpm.plist` 与用户可写的控制文件 `/usr/local/etc/batterypower-lpm`（`600`，属主为当前用户）。App 只改控制文件，由 root 守护进程执行 `pmset`，避免把 sudo 权限交给任意进程。

想撤销授权，删掉上面提到的文件即可：

```bash
sudo rm -f /etc/sudoers.d/batterypower \
           /Library/LaunchDaemons/local.workbuddy.BatteryPower.lpm.plist \
           /usr/local/etc/batterypower-lpm
```

### 充电上限（无需授权）

通过 `PowerUI.framework` 的私有接口（`setMCLLimit:` 等）设置系统的充电上限，与「系统设置 → 电池 → 充电上限」是同一套机制，因此**没有任何常驻 root 进程**。

## 已知限制

这些是 macOS 本身的行为，不是 bug：

- **到上限只是停止充电，不会放电。** 电量高于上限时 macOS 不会主动把电放下来，只能等自然消耗。想让电量回到上限，需要拔掉电源用一会儿。
- **回充有 5% 死区。** 系统要等电量掉到上限以下约 5% 才开始回充，不是一到上限下方就立刻充。
- **macOS 会偶尔充满一次做校准。** 即使设了 80%，系统也可能在某次充电时冲到 100%，用于电量计校准，无法关闭。
- **档位只有 80/85/90/95/100。** 这是 `PowerUISmartChargeClient` 接受的取值，其它数值会被夹到最近的合法档。
- **私有 API 风险。** `PowerUI` 不是公开接口，macOS 大版本升级后可能改名或移除。代码里所有符号都在运行时判空，取不到就自动降级为「不支持充电上限」，不会崩溃，但也可能失效。
- **部分机型无法软解充电抑制。** 某些机型（实测 macOS 27 + Apple Silicon）的 SMC 充电键已被移除，仅剩 `CHIE` 一个只读镜像键；写入会返回成功但读回仍是抑制态，只能物理断电复位。Wattch 不会去碰这条路。

## 项目结构

```
Sources/
  BatteryCore/     IOKit 采样、充电上限控制（无 UI 依赖）
  BatteryUI/       面板与设置界面、状态机、权限脚本
  Wattch/          应用入口与状态栏外壳（NSStatusItem + NSPopover）
  BatteryProbe/    命令行诊断工具（--verify 自检、--mcl 查询上限）
  BatteryPreview/  离屏渲染界面截图，用于生成 docs/ 图片
Resources/         Info.plist、AppIcon.icns
build.sh           release 构建 → strip → ad-hoc 签名 → 打包 .app
make-dmg.sh        在 build.sh 基础上生成安装用 DMG（依赖 dmgbuild）
dmg-settings.py    DMG 窗口布局：图标尺寸、摆放位置、「应用程序」别名
```

生成安装镜像（拖动式安装窗口）：

```bash
python3 -m pip install --user dmgbuild
./make-dmg.sh          # 产出 Wattch-<版本>.dmg
```

诊断自检（不修改系统设置）：

```bash
.build/release/BatteryProbe --verify   # 采样与解析的回归用例
.build/release/BatteryProbe --mcl      # 查询当前系统充电上限
```

## License

[MIT](LICENSE) © 2026 Edison377-ai
