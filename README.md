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

- **实时功率**：电池充放电瓦数、适配器输入功率、系统负载，以及当前真实的供电来源——适配器供电、电池供电，还是「适配器功率不足、电池在补电」。三条功率都来自 SMC 快采样，每秒刷新一次。
- **电量曲线**：面板里一条曲线看清最近 1 / 6 / 24 小时的电量走势，可切换时间窗，并标出区间内的升降幅度。电量变化点随时记录，重启后仍在；历史还不满一个窗口时按已有数据展开。
- **菜单栏常驻**：三种图标样式（数字在电池内 / 电池图标 + 百分比 / 仅数字）。「数字在电池内」按系统原生电池画：没有描边，底层半透明轨道 + 上层实色电量，数字与闪电从两层中镂空。**接上电源适配器就显示闪电**，拔掉才消失；接电变绿（不等系统确认「正在充电」），低电量模式时变琥珀，其余情况跟随菜单栏前景色自动明暗。
- **低电量模式一键切换**：在面板顶部直接点，不用进系统设置（首次使用需授权一次）。
- **仅电池时省电**：设置里打开后，插上适配器自动退出低电量模式、拔掉自动进入，和系统自带的「仅使用电池时开启」表现一致。写值只落在当前电源对应的档位，不会把系统里那份分档设定覆盖掉。
- **充电上限 80–100%**：到达上限自动停止充电，电量降回上限后自动恢复，避免长期满电存放。
- **电池温度**：读电池包内的温度传感器，超过 40 ℃ 时变琥珀色提醒。
- **登录时启动**：设置里一个开关，走系统 `SMAppService`，可在「系统设置 › 通用 › 登录项」里看到并管理。
- **自动检查更新**：每天查一次 GitHub Release；发现新版本可在菜单或设置里一键下载安装，装完自动重启。也可随时手动检查。
- **本地运行**：功率与容量全部读自本机 IOKit / SMC，除「检查更新」外不发起任何网络请求，不收集信息。

## 系统要求

- macOS 13 Ventura 或更新版本
- 当前 Release 构建为 **arm64（Apple Silicon）**；Intel 机型可自行编译

## 安装

从 [Releases](https://github.com/Edison377-ai/Wattch/releases/latest) 下载 `Wattch-2.1.dmg`，双击挂载后把 **wattch** 拖到「Applications」，然后推出磁盘映像。

本地 ad-hoc 签名、未做苹果公证，首次打开若提示「无法验证开发者」：右键 → 打开，或执行 `xattr -cr /Applications/Wattch.app`。

从源码构建：

```bash
git clone https://github.com/Edison377-ai/Wattch.git
cd Wattch
./build.sh
open Wattch.app
```

生成的 `Wattch.app` 是自包含的（约 600 KB，只链接系统框架），可以直接拖进 `/Applications`。Intel 机型加架构参数：`swift build --disable-sandbox -c release --arch x86_64`。

想生成安装镜像（拖动式窗口），先 `pip install --user dmgbuild`，再执行 `./make-dmg.sh`，产出 `Wattch-<版本>.dmg`。

## License

[MIT](LICENSE) © 2026 Edison377-ai
