# Antigravity for macOS 12 (Native `Antigravity.app`)

专为 **macOS 12 Monterey（Intel x86_64）** 及以上系统打造的极致轻量原生桌面端（Swift + SwiftUI + `WKWebView` + `NSStatusBar`，原生外壳仅 **1.1 MB**）。

通过将官方 **Antigravity CLI (`agy`)** 与其内置的 **Web Hub (`agy --hub`)** 封装成标准 `Antigravity.app` 和 `.dmg` 安装包，让无法安装官方新版 Electron 桌面端的 macOS 12 老机型也能流畅使用原汁原味的官方界面，并支持在客户端内一键自动更新官方 CLI & Hub。

> 本项目为非官方 macOS 12 社区兼容封装外壳，核心 CLI 与 Web Hub 能力均来自 Google 官方 `agy`。

## 安装与系统前提

1. **系统要求**：macOS 12.0+（macOS 12 Monterey 请先通过「系统偏好设置 → 软件更新」安装 **Safari 17** 更新，本应用会自动加载系统中的 Safari 17 新版 WebKit 引擎）。
2. **下载安装**：前往 **[Releases](../../releases/latest)** 下载 `Antigravity-1.4.0-macOS12-x86_64.dmg`，双击打开并将 **Antigravity** 拖入 **Applications** 文件夹即可。
3. **首次打开**：如 macOS 提示未验证开发者，右键应用选择「打开」或在「系统偏好设置 → 安全性与隐私」中允许。

## 核心特性

- **壳与内核分离，安全自动更新**
  - `.dmg` 安装包内置 `agy` 作为只读种子（`Contents/Resources/seed/agy`），首次启动时自动初始化到用户可写目录 `~/Library/Application Support/Antigravity/bin/agy`，后续更新绝不破坏 `.app` 代码签名。
  - 启动及后台每 6 小时自动检测官方 CLI & Hub 更新，支持顶部横幅一键热更新（优雅停止服务 → `agy update` 同步 → 重启工作台），也可选择启动时自动静默更新或一键软链到终端 `~/.local/bin/agy`。
  - **客户端外壳自身一键自动更新**：支持实时检测本地源码构建产物（`~/AntigravityApp/dist/Antigravity.app`）与 GitHub Releases 轻量更新包（~1.5 MB `.zip`），校验签名后原子替换 `/Applications/Antigravity.app` 并自动重启，无需手动重装 DMG。
- **原生 macOS 桌面体验**
  - 单层融合标题栏 + 沉浸模式（`⌥⌘T`），深浅色主题与冷启动画面精确同步，完整支持 Hub「跟随系统 / 浅色 / 深色」。
  - 全局快捷键一键呼出 / 隐藏窗口（`⌥⌘A`，无需辅助功能权限）、顶部菜单栏常驻后台运行、开机自动启动开关、窗口位置与尺寸记忆。
  - 工作目录快捷切换（记忆最近 8 个目录、目录选择器支持直接新建文件夹，支持将文件夹直接拖到 Dock 图标或窗口顶栏秒切项目）。
  - 设置内置「清除网页缓存」与「重置全部网页数据」一键自救入口。
  - 原生 `⌘F` 页内搜索条、原生文件上传与下载到 `~/Downloads`、`⌘+/-/0` 缩放、Google OAuth 自动跳转系统浏览器并接管 `antigravity://` / `agy://` 回调。
- **长期运行稳定性**
  - 自动加载登录 Shell 及 `~/.zshrc` 环境变量（Homebrew、NVM、Python、代理等）。
  - WebKit 渲染进程被系统回收时自动重载自愈；Mac 合盖休眠唤醒后自动健康检查与恢复；启动前自动清理异常强退残留的孤儿进程；单实例防多开。

## 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌥⌘A` | 全局一键呼出 / 隐藏 Antigravity 窗口 |
| `⌘F` / `⌘G` / `⇧⌘G` | 页内查找 / 下一个 / 上一个 |
| `⌘R` / `⇧⌘R` | 刷新页面 / 重启本地 `agy --hub` 服务 |
| `⌥⌘T` | 隐藏 / 显示顶部融合标题栏 |
| `⌘O` | 切换工作目录 |
| `⌘U` / `⇧⌘U` | 检查官方 CLI & Hub 更新 / 检查客户端外壳更新 |
| `⌘L` | 查看运行日志 |
| `⌘,` | 打开设置 |

## 从源码编译与打包

无需安装完整 Xcode，只需 macOS 12+ 与 Command Line Tools（Swift 5.7+）：

```zsh
# 一体化打包（默认内嵌当前本机 agy 作为只读种子）
./build_app.sh
./build_dmg.sh

# 生成用于应用内在线自更新的轻量外壳压缩包（~1.5 MB）
./build_update_zip.sh

# 轻量瘦包模式（不含 agy 二进制，约 2 MB，首次启动自动复用或下载官方 CLI）
EMBED_AGY=0 ./build_app.sh
EMBED_AGY=0 ./build_dmg.sh
```
