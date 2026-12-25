# ChannelHelper

macOS 原生菜单栏 SSH 本地端口转发（`-L`）与文件夹同步（`rsync` over SSH）小工具。

## 功能

- 读取 `~/.ssh/config`（支持 `Include`、别名、跳板机等系统 `ssh` 原生配置）与手动输入服务器信息
- 支持密钥 / `ssh-agent` 认证与密码登录（通过 OpenSSH `SSH_ASKPASS`，密码安全存储在 macOS Keychain）
- **本地端口转发**：单条隧道支持多组端口转发（复用同一 SSH 连接）、自动填端口与冲突检测、状态监控、错误日志查看、一键复制 `ssh` 命令、一键浏览器打开（支持 `http`/`https`，未连接时自动建连）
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

配置保存位置：`~/Library/Application Support/ChannelHelper/`（`tunnels.json` 与 `sync-tasks.json`，密码不落盘到 JSON，仅存于 macOS Keychain）。
