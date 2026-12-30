[English](README.md) | [简体中文](README.zh-CN.md)

# mac-lan-clipboard

> **说明：** 个人开源项目，欢迎提 issue / PR，但不保证响应时效与长期维护。

零第三方依赖的原生 Swift 工具，用于在**两台 macOS 电脑**之间经可信局域网 / Tailscale 直连同步剪贴板。

无 JVM、无 Electron、无 GUI、无菜单栏图标、无云端中转。两端以 `Aqua` `LaunchAgent` 运行，剪贴板读写 100% 在本进程内完成，通过唯一一条加固的 `/usr/bin/ssh` 隧道同步**纯文本**、**图片**（保留透明通道，绝不写 BMP）和**常规文件**（最多 200 个多选）。

## 架构图

```text
[发起端 Initiator · Aqua 会话]                         [响应端 Responder · Aqua 会话]
┌────────────────────────────────────┐               ┌────────────────────────────────────┐
│ LaunchAgent: dev.mac-lan-clipboard │               │ LaunchAgent: dev.mac-lan-clipboard │
│  --initiator-daemon                │               │  --responder-daemon                │
│  • flock daemon.lock（精确 PID）    │               │  • flock daemon.lock（精确 PID）    │
│  • initiator-ctrl.sock + 暂停锁     │               │  • DispatchSource 事件驱动          │
│  • 电平驱动 LAN CIDR 闸门           │               │  • responder.sock (0600, umask 077)│
│  • 进程内读写 NSPasteboard          │               │  • 断连时 0 轮询唤醒                │
│  • 默认接收配额 500MB               │               │  • 默认接收配额 1GB                 │
└─────────────────┬──────────────────┘               └─────────────────▲──────────────────┘
                  │ stdin/stdout（非阻塞，stderr≤4KB）                  │ Unix Domain Socket
                  ▼                                                    │ （UID 校验 + 抢占）
  /usr/bin/ssh（posix_spawn 独立进程组）                     ┌──────────┴──────────┐
    -F /dev/null -T -o BatchMode=yes                        │ --bridge            │
    -o Hostname=<peer_tailscale_ip>                         │ （256KB 全双工转发，  │
    -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes      │  stdout 仅出二进制帧）│
    -o ProxyCommand=none -o ProxyJump=none                  └─────────────────────┘
    -o ClearAllForwardings=yes -o ForwardAgent=no
    -o ControlMaster=no -o ConnectTimeout=5
    -- <peer_tailscale_ip> <remote_bin> --bridge
```

- **发起端（initiator）**：周期探测对端 Tailscale `CurAddr`，命中 `trusted_lan_cidrs`（或处于 `allow-remote` 临时授权租期内）时主动拨号 SSH。
- **响应端（responder）**：通过 `--bridge` 被动监听 `responder.sock`，无连接时彻底取消轮询定时器，省电零唤醒。
- 并发复制时采用确定性裁决（`responder > initiator`），确保双端最终收敛到同一内容。

## 实测性能与资源占用

基于 Apple Silicon（`arm64`）macOS 实测：

| 指标 | 实测结果 |
|---|---|
| Release 单二进制体积（`swiftc -O`） | **约 1.1 MB**，零第三方依赖 |
| 空闲 / 100MB 文件流式传输常驻 RSS | **约 25 MB**（预算 ≤ 30 MB） |
| 1KB 纯文本 / ~1MB PNG 端到端同步 | **< 1 秒**（`ContinuousClock` 闭环，双向各 10 次） |
| 68.3 MB 纯 PNG 256KB 分块流式读取 | 峰值 `phys_footprint` **2.1 MB** / RSS **8.8 MB**（0.038s） |
| 12M 像素（4096×3072）JPEG → PNG（**文件 URL 流式**） | 峰值 `fp=53.0 MB` / RSS `77.4 MB`，5 秒后回落至 `fp=4.9 MB` / RSS `13.9 MB` |
| 12M 像素 TIFF → PNG（**文件 URL 流式**） | 峰值 `fp=52.9 MB` / RSS `109.1 MB`，5 秒后回落至 `fp=4.9 MB` / RSS `13.2 MB` |
| 12M 像素 PNG → TIFF（**文件 URL 流式**） | 峰值 `fp=52.5 MB` / RSS `102.7 MB`，5 秒后回落至 `fp=4.5 MB` / RSS `13.0 MB` |
| *对比：* 12M 像素 JPEG → PNG（**内存 `Data`**） | 峰值 `fp=105.9 MB` / RSS `114.6 MB`，5 秒后仍驻留 `fp=58.0 MB` / RSS `66.8 MB` |

> 由于内存 `NSMutableData` 转码会保留堆内存页，本项目**所有需要解码/转码的图片路径一律走临时文件 URL**（`CGImageSourceCreateWithURL` / `CGImageDestinationCreateWithURL`），并由全进程互斥锁串行化（并发 = 1）。12M–32M 像素纯 PNG（单边 ≤ 8192、压缩 ≤ 50 MB）走零解码原字节直通。

## 运行时依赖

| 依赖 | 许可证 | 安装方式 | 官方链接 |
|---|---|---|---|
| macOS 14+ 系统框架（`AppKit`、`ImageIO`、`CryptoKit`、`CoreGraphics`、`UniformTypeIdentifiers`） | 专有（Apple） | 系统自带 | https://developer.apple.com/macos/ |
| `/usr/bin/ssh`（OpenSSH） | BSD-style | 系统自带 | https://www.openssh.com/ |
| Tailscale 客户端（调用 `Tailscale status --json`） | BSD-3-Clause（客户端）/ 专有（服务） | 用户自行安装，不打包 | https://tailscale.com/ |

## 快速开始

### 1. 构建与单测
直接使用零依赖 `swiftc` 脚本（无需完整 Xcode / `XCTest.framework`；`Package.swift` 与 `Tests/LanClipboardCoreTests/` 保留给完整 Xcode 环境）：

```bash
bash scripts/build_and_test.sh all
```

### 2. 配置两端
将对应模板复制到 `~/.config/lan-clipboard/config.json`（目录权限 `0700`）并替换所有占位符：
- 发起端：`configs/initiator.config.example.json`
- 响应端：`configs/responder.config.example.json`

> **提示：** `trusted_lan_cidrs` 只填写真正可信的局域网段；避免把家庭或公共路由普遍复用的默认 `/24` 网段放进白名单。

### 3. 安装并加载 LaunchAgent
```bash
# 仅安装二进制，不启动服务
bash deploy/install.sh initiator
bash deploy/install.sh responder

# 两端 config.json 就绪且关闭其他抢剪贴板的同步工具后加载
bash deploy/install.sh initiator --load
bash deploy/install.sh responder --load
```

## 常用 CLI

```bash
lan-clipboard status
lan-clipboard pause [seconds]
lan-clipboard resume [token]
lan-clipboard clear-dirty
lan-clipboard allow-remote on [minutes]   # 默认 120 分钟，上限 480 分钟，重启重置
lan-clipboard allow-remote off
lan-clipboard clip-snapshot
lan-clipboard clip-write --expected-change-count <n>
```

## 外部自动化任务暂停集成

参考 [`examples/task_pause_integration.py`](examples/task_pause_integration.py)，演示了如何用 Python 标准库安全地与守护进程互斥：
- 持有 `task-pause.lock` 的排他 `flock`
- 通过 `initiator-ctrl.sock` 发送 `TASK_PAUSE_BARRIER` 请求同步暂停屏障
- 修改剪贴板前落盘 `task-dirty.flag`（即使进程被 `SIGKILL`，守护进程也会保持暂停直到执行 `lan-clipboard clear-dirty`）
- 使用 `clip-snapshot` + `clip-write --expected-change-count <n>` 做带版本校验的备份与恢复

## 安全边界与已知限制

完整说明见 [`SECURITY.md`](SECURITY.md)。核心边界：
- **SSH 加固**：强制 `-F /dev/null` 隔离用户 `ssh_config`、钉死 `peer_tailscale_ip`、禁用代理/转发/ControlMaster，子进程置于独立进程组。
- **Fail-closed 局域网闸门**：探针失败或离网时首次采样立刻冻结外发，连续 4 次非 LAN 采样后拆毁 SSH 隧道。
- **零隐私日志**：`~/Library/Logs/lan-clipboard.log`（`0600`）仅输出固定枚举事件码与整数指标。
- **文件夹跳过**：设计上不同步文件夹（请使用 SMB / AirDrop）。
- **敏感内容 250ms 窗口**：明文写入后超过 250ms 才补敏感 UTI、或无标记普通 `pbcopy` 仍可能同步，处理前请先执行 `lan-clipboard pause`。
- **平台限制**：`NSPasteboard` 无跨进程原子事务；非原生远程桌面软件不会自动检测暂停。
- **未在 CI 验证的部分**：真实双机 Tailscale 探测、SSH 隧道连通与 `Aqua` 交互式 TCC 权限需在两台真实 macOS 主机上实测。

## 安全卸载 / 回滚

```bash
bash deploy/rollback.sh
```

严格禁止 `pkill -f`；回滚脚本会先检查 `task-pause.lock`，仅按 `daemon.lock` 记录的精确 PID 停服，并默认保留 `~/Downloads/lan-clipboard`。

## 许可证

[MIT](LICENSE)
