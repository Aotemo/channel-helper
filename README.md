# ChannelHelper

macOS 原生菜单栏 SSH 端口转发（`-L` / `-R`）、Pi Remote Bridge 三端服务管理与文件夹同步（`rsync` over SSH）小工具。

## 功能

- 读取 `~/.ssh/config`（支持 `Include`、别名、跳板机等系统 `ssh` 原生配置）与手动输入服务器信息
- 支持密钥 / `ssh-agent` 认证与密码登录（通过 OpenSSH `SSH_ASKPASS`，密码安全存储在 macOS Keychain）
- **端口转发**：单条隧道支持多组 `-L` 本地转发和 `-R` 远程转发（复用同一 SSH 连接）、自动填端口与冲突检测、状态监控、错误日志查看、一键复制 `ssh` 命令、本地转发一键浏览器打开（支持 `http`/`https`，未连接时自动建连）
- **Pi 桥接三端管理**：在「Pi 桥接」标签页一键完成 Linux 服务端、macOS 本机、Windows 客户端（通过 SSH）的自动安装、启动、配对与隧道建立
  - Linux 服务端：上传并安装 `pi_bridge.py`、`pi-fetch-image`、`pi-open-image`、`preview.py` 及 systemd 用户服务
  - macOS 本机：编译并安装 Pi Clipboard LaunchAgent，监听 `127.0.0.1:18944`
  - Windows 客户端：通过 SSH（需开启 OpenSSH Server）编译并启动 Pi Clipboard，写入 DPAPI 配对密钥和开机自启
  - ChannelHelper 托管 `ssh -N -R 127.0.0.1:0:127.0.0.1:18944` 隧道，解析动态远端端口并通过控制连接注册路由，Linux 端 `pi_bridge.py` 可在交互 SSH 会话没有 RemoteForward 时回退到托管路由
  - 可选同时转发 Linux 预览服务 `-L 127.0.0.1:18943:127.0.0.1:18943`
  - 支持导出 Windows 安装包目录，供未开启 SSH Server 的 Windows 机器手动安装
- **文件夹同步**：基于 `rsync` over SSH，支持上传、下载与双向合并（`rsync -u`），支持手动、定时、FSEvents 实时监听与远端轮询，内置远端目录浏览器、排除规则与 `.gitignore`、试运行预览（`--dry-run`）与失败系统通知
- 递归子进程树清理与 `SIGINT`/`SIGTERM` / 异常残留 PID 回收、休眠唤醒与网络切换快速恢复
- 开机自启（`SMAppService`）、隧道启动自动连接与同步任务启动自动开启
- 运行中项目置顶、关键词搜索、单项控制与一键全部关闭/停止

## 运行与打包

环境要求：macOS 14+，Xcode 16+（Swift 6.0+）。

在 Xcode 中打开工程：

```bash
open ChannelHelper.xcodeproj
```

命令行运行测试：

```bash
xcodebuild test -project ChannelHelper.xcodeproj -scheme ChannelHelper
```

打包为 `.app`（输出至 `dist/ChannelHelper.app`）：

```bash
./scripts/build-app.sh
open dist/ChannelHelper.app
```

一键打包并安装到 `/Applications`：

```bash
./scripts/install-app.sh
```

重新生成 `AppIcon.appiconset` 图标资源：

```bash
swift scripts/generate-icon.swift
```

配置保存位置：`~/Library/Application Support/ChannelHelper/`（`tunnels.json`、`sync-tasks.json` 与 `pi-bridge.json`，密码不落盘到 JSON，仅存于 macOS Keychain）。

### Pi 桥接使用说明

1. 在「Pi 桥接」标签页选择 Linux 服务端 SSH 主机（或手动填写），按需填写设备名，默认 `default`。
2. 如需同时自动配置 Windows 客户端，勾选「同时配置 Windows 客户端」并填写可 SSH 登录的 Windows 主机与设备名（默认 `win`）。
3. 点击「安装服务并启动」：应用会依次安装 Linux 服务、配对 macOS 并安装本机 LaunchAgent、配对 Windows 并安装服务，然后建立托管隧道。若 Windows 未开启 SSH Server，可用「导出 Windows 安装包」后在 Windows 上手动运行 `install.ps1`。
4. Windows 端通过 SSH 连接 Linux 时，需要在 Windows 的 `~/.ssh/config` 中配置：

   ```sshconfig
   RemoteForward 127.0.0.1:0 127.0.0.1:18944
   ControlPath none
   SetEnv LC_PI_BRIDGE win
   ```

   并确认 Linux `/etc/ssh/sshd_config` 的 `AcceptEnv` 包含 `LC_*`（多设备独立 token 时必需）。
