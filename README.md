# 专注钟 (Focus Clock)

一个为专注而生的极简番茄钟：**单文件网页**跨平台可用；另有 **macOS 菜单栏小工具**，常驻顶部随时查看倒计时。

## 功能亮点

- **番茄钟**：默认 25 分钟专注 / 5 分钟短休息 / 每 4 轮后 15 分钟长休息，所有时长可自定义
- **事项与合集**：给每个专注事项选颜色（36 种浅色中国传统色），按合集归类管理
- **数据统计**：今日 / 本周 / 本月的专注次数与时长，环形图展示各事项时间占比
- **番茄花园**：每累计 60 分钟专注收获一颗小番茄，含进度条
- **声音提醒**：计时结束自动播放提示音（Web Audio 生成，无需音频文件）
- **本地优先**：所有数据保存在本机，完全离线可用

## 快速开始

### 网页版（Windows / macOS / Linux 通用）

下载 `专注钟.html`，双击用浏览器打开即可。纯单文件、零外部依赖，无需安装、无需联网。

### macOS 菜单栏版

1. 用源码编译（见下方），或使用已打包的 `专注钟菜单栏.app`。
2. 双击运行；首次打开若被 macOS 拦截，右键 → 打开。
3. 顶部菜单栏出现番茄图标 + 倒计时，点击弹出完整功能面板；右键可退出。
4. 建议拖进 Dock，方便开机后一键启动。

## 数据说明

- 网页版数据存在浏览器 `localStorage`。
- 菜单栏 App 内置本地同步服务（`127.0.0.1:17823`，仅监听本机），两端同时运行时**自动实时互通**，按记录 ID 去重合并，不丢数据。
- 没有 App 时网页版独立运行；需要搬数据可用「专注统计 → 导出数据 / 导入数据」的 JSON 文件。

## 文件结构

| 文件 | 说明 |
| --- | --- |
| `专注钟.html` | 单文件网页（核心成品） |
| `README.md` | 本说明 |
| `macos/main.m` | macOS 菜单栏 App 源码（Objective-C / AppKit + WKWebView） |
| `macos/Info.plist` | App 配置 |

## 自行编译菜单栏 App（需要 macOS）

```bash
clang -fobjc-arc -mmacosx-version-min=11.0 \
  -framework AppKit -framework WebKit \
  macos/main.m -o FocusClockMenu
codesign --force --deep --sign - FocusClock.app
```

按标准 `.app` 包结构组织：`Contents/MacOS/` 放可执行文件，`Contents/Resources/` 放 `专注钟.html`，`Contents/Info.plist` 为配置。

## 平台支持

- 网页版：任意现代浏览器，跨平台
- 菜单栏 App：仅 macOS 11+

## 许可

个人自用项目，欢迎自由使用与修改。
