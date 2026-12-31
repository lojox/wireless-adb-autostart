# Wireless ADB AutoStart (无线 ADB 自启与电脑自动连接)

一个面向 Root 玩家的 **纯脚本无线 ADB 自启模块 + Windows 自动连接守护** 方案：手机重启后**不用插 USB、不用手动开系统“无线调试”开关**，自动在固定 TCP 端口开放完整 ADB；电脑后台自动发现并连上手机，让 `adb` 随时可用，特别适合让 **WorkBuddy、Claude Code、DeepSeek 等 AI 编程智能体**直接敲 `adb` 操控手机。

> 已在真机验证：一加 Ace 5 至尊版（PLC110 / Android 16 SDK 36）+ SukiSU Ultra（杂鱼面具），在关闭系统原生“无线调试”开关的情况下，`5555` 固定端口持续在线、重启自恢复、掉授权自动补回公钥。
> 设计上不绑定机型与 ROM，兼容 Android 10+（建议 11+）的 Root 设备。

---

## 为什么不用系统自带的“无线调试”自启？

Android 11+ 设置页里的“无线调试”走的是独立的 TLS 通道：

- 开启后分配的**端口经常是随机的**；
- 重启后系统默认不恢复开关；
- 即使强行拉起，设置页 UI 状态与底层 `adbd` 状态可能不同步。

本项目绕开这套 UI 开关，使用 root 直接维护底层 `service.adb.tcp.port` 固定端口 TCP ADB：

- **端口固定**（默认 `5555`），不需要配对码；
- 权限能力与 USB 调试完全一致（`adb shell`、装包、推拉文件、`logcat`、截图、scrcpy 投屏等）；
- 使用与 USB 调试相同的 RSA 公钥鉴权（`/data/misc/adb/adb_keys`），**通过模块自动把电脑公钥写入信任列表，免弹窗、防“撤销授权”失联**。

---

## 核心特性

### 手机端模块（兼容 SukiSU / KernelSU / Magisk / APatch）
- **纯脚本实现，零 `/system` 分区挂载修改**：不改任何系统文件，不影响 Root 隐藏环境（susfs / Shamiko 等），OTA 升级友好。
- **结果导向守护，绝不打扰正常连接**：直接读 `/proc/net/tcp` 与 `/proc/net/tcp6` 判断目标端口是否处于 `LISTEN`（`0A`）：
  - 已在监听 → 完全不做动作，**绝不定时重启 `adbd`**，不打断 `scrcpy`、`logcat` 或正在进行的传输。
  - 未监听 / 属性被系统重置 → 通过 init 机制（`ctl.restart adbd`）在原生 `adbd` SELinux 域内重启并复验。
  - 连续被 ROM 回写失败 → 自动进入退避间隔，避免疯狂重启守护进程。
- **广网卡适配**：默认匹配 `^wlan[0-9]+$` 网卡，高通 `rmnet*` 和联发科 `ccmni*` 蜂窝数据网卡天然被排除；兼容单行/多行/`@if` 等各种 `ip` 输出格式。
- **实机探针校准**：一键部署时会先实测当前 ROM 的属性拉起与短时抗回写表现，自动选择 `runtime` 或 `auto_persist` 模式。
- **配置热加载**：修改 `/data/adb/wireless-adb/config.conf` 后一个巡检周期（默认 10 秒）内自动生效，无需重启模块。
- **Action 状态面板**：支持面具 App 的“执行 / Action”按钮，一键查看端口、IP、守护状态、公钥状态和最近日志，也支持命令行参数维护。
- **干净卸载回滚**：`uninstall.sh` 自动停守护、清除本模块写入的持久属性、恢复接管前的 `adb_enabled` 和 `service.adb.tcp.port` 原值，保留原有 USB 调试授权记录。

### Windows 电脑端守护（PowerShell 5.1 原生，零第三方依赖）
- **自动找手机、自动连**：按“上次记住的 IP → 热点 ARP 邻居 → 热点私有网段并发端口探测”顺序定位手机（使用 .NET 原生异步套接字，400ms 完成一轮，不生成数百个子进程），找到后自动 `adb connect` 并实测 `adb shell echo` 确认可用。
- **Windows 移动热点保活**：解决手机重启时热点下没设备，Windows 节电策略偷偷把移动热点关掉的问题。调用 WinRT `NetworkOperatorTetheringManager` 自动拉起（带冷却时间，不疯狂开关）。
- **给 AI 编程智能体保持设备列表干净**：自动清理 `offline` 状态的 TCP 僵尸条目，避免 AI 执行裸 `adb shell` 时报 `error: more than one device/emulator`。
- **登录自启、无窗口、无时限**：通过任务计划程序注册当前用户登录自启（`ExecutionTimeLimit = 0`，不会被任务计划默认的 3 天超时杀掉）；若权限受限自动回退到启动文件夹快捷方式。
- **统一 `adb.exe` 版本**：固定使用解析到的一个 `adb.exe` 连接本机 5037 ADB 服务，避免不同版本 adb 互杀 `adb server` 导致掉线。

### 架构图

```text
┌──────────────────── Windows 电脑 ────────────────────┐
│  登录自启 -> wireless-adb-agent.ps1（后台隐藏运行）   │
│   1. 检查/拉起移动热点（带冷却）                      │
│   2. 发现手机 IP（lastKnown -> ARP -> 子网并发探测）  │
│   3. adb connect <IP>:5555 + 清理 offline 僵尸条目   │
│             │                                       │
│             ▼  共享 adb server (127.0.0.1:5037)      │
│  AI 智能体 / 终端直接执行: adb shell / install ...    │
└───────────────────────┬─────────────────────────────┘
                        │ Wi-Fi（电脑热点或任意共同局域网）
┌───────────────────────┴─────────────────────────────┐
│  Android 手机（Root）                               │
│  Magisk/KSU service.sh 常驻轻量守护                  │
│   1. 等开机完成 + 静置（避开系统开机设置回写）        │
│   2. 确保电脑公钥在 /data/misc/adb/adb_keys 中        │
│   3. Wi-Fi 条件满足且未监听 -> 设属性并 ctl.restart   │
│      adbd；已监听 -> 完全不动                        │
└─────────────────────────────────────────────────────┘
```

---

## 快速开始（推荐：一键免 USB 部署）

### 1. 准备
1. 手机已 Root（SukiSU Ultra / KernelSU / Magisk / APatch 均可）。
2. 打开 Root 管理器（以杂鱼面具 / SukiSU 为例）：
   **超级用户 → 找到 `Shell`（`com.android.shell`，UID 2000）→ 设为【永久允许】**（不要选“每次询问”）。
3. Windows 电脑上双击运行过一次 `adb.exe`（脚本也会自动帮你生成密钥或下载 Google 官方 platform-tools）。
4. 确保电脑与手机在同一局域网（推荐：**电脑开移动热点，手机连电脑热点**，可避开校园网 AP 隔离）。

### 2. 下载完整包并运行
从仓库的 [**Releases**](https://github.com/lojox/wireless-adb-autostart/releases) 页面下载 **`wireless-adb-full-package-v1.0.0.zip`**，解压到任意文件夹（路径可含中文）：

- 在手机上**最后一次**手动打开「设置 → 开发者选项 → 无线调试」。
- 在 Windows 上双击根目录的 **`一键部署.bat`**。
- 脚本会自动完成：
  1. 查找/配置 `adb.exe` 与电脑 `adbkey.pub`；
  2. 引导连接当前无线调试（未配对过会引导 `adb pair`）；
  3. 校验 `Shell` 的免交互 `su` 权限；
  4. 运行 15~40 秒实机探针（期间手机 `adbd` 会重启，部署连接短暂掉线并自动恢复）；
  5. 推送电脑公钥与配置、调用 `ksud module install`（或 `magisk --install-module`）刷入模块；
  6. 热启动守护并验证 `手机IP:5555` 为 `device`；
  7. 配置电脑端守护开机自启并立即启动。

### 3. 收尾验收（强烈建议）
- 回到手机「开发者选项」，**把系统原生的“无线调试”开关关闭**。本模块不依赖它，关闭它可以避免随机端口连接与 `5555` 同时出现在 `adb devices` 中造成冲突。
- 重启一次手机，进桌面连上 Wi-Fi 后等约 30~60 秒，在电脑双击 `pc-agent\status-agent.bat` 检查：应看到 `192.168.137.x:5555  device` 且只有这一条。
- 之后可以直接对你的 AI 编程助手说：“用 `adb` 看看我手机屏幕”或“用 `adb` 帮我装个包”。

---

## 手动安装方式（不使用一键脚本）

如果你只想在面具 App 里手动刷模块：

1. 从 Releases 下载 `wireless_adb_autostart.zip`，在 SukiSU / KernelSU / Magisk 的模块页面从本地安装。
2. **（可选但强烈推荐）导入电脑公钥实现免弹窗**：在已经能执行 `adb` 的电脑上运行：
   ```bash
   # 将电脑公钥写入模块外部目录（模块守护每轮巡检会自动补回 /data/misc/adb/adb_keys）
   adb push "%USERPROFILE%\.android\adbkey.pub" /data/local/tmp/adbkey.pub   # Windows CMD
   adb shell "su -c 'mkdir -p /data/adb/wireless-adb && cp /data/local/tmp/adbkey.pub /data/adb/wireless-adb/adbkey.pub && chmod 0600 /data/adb/wireless-adb/adbkey.pub'"
   ```
3. 重启手机；或在面具模块页点 **Action（执行）** 按钮立即拉起守护并查看状态。
4. 在电脑上手动执行一次 `adb connect 手机IP:5555`（若希望电脑端也全自动发现并连接，请下载完整包并使用 `pc-agent\install-autostart.bat`）。

---

## 配置说明

### 手机端配置：`/data/adb/wireless-adb/config.conf`

权限 `0600`，每次巡检重新读取（改完约 10 秒生效）：

| 参数 | 默认值 | 说明 |
|---|---|---|
| `ENABLED` | `1` | 模块总开关（`1` 启用 / `0` 停用并关闭 TCP 端口） |
| `PORT` | `5555` | 固定 TCP ADB 端口（`1024`–`65535`） |
| `IFACE_REGEX` | `'^wlan[0-9]+$'` | 判定 Wi-Fi 在线的网卡名正则（仅 IPv4） |
| `SCOPE_MODE` | `'any_wifi'` | 开放范围：`any_wifi`（任何 Wi-Fi 开）/ `only_ssid`（仅白名单 SSID）/ `cidr`（仅指定网段） |
| `SSID_WHITELIST` | `''` | `only_ssid` 模式下的 SSID 白名单（英文逗号分隔） |
| `ALLOW_CIDR` | `''` | `cidr` 模式下的网段（如 `'192.168.137.0/24'`） |
| `PROP_MODE` | `'runtime'` | 属性模式：`runtime`（仅 `service.adb.tcp.port`）/ `auto_persist`（联动 `persist.adb.tcp.port`） |
| `CHECK_INTERVAL` | `10` | 常规巡检间隔（秒，最小 3） |
| `BOOT_SETTLE_SEC` | `15` | `sys.boot_completed=1` 后额外静置秒数（防开机系统回写覆盖） |
| `AUTO_RESTORE_KEYS` | `1` | `1` 自动把 `adbkey.pub` 补回 `adb_keys`（防撤销授权）；`0` 只保留系统原有授权机制 |
| `CLOSE_ON_WIFI_OFF` | `1` | Wi-Fi 未连接/不满足网络范围时是否自动关闭 TCP 监听 |
| `EXTRA_SETPROP` | `''` | 高级兼容兜底：空格分隔的 `key=value` 额外属性，仅在启用时按需设置 |
| `LOG_MAX_BYTES` | `524288` | 单个日志文件最大字节数（超出自动轮转为 `.old`） |

### 电脑端配置：`pc-agent\config.json`

| 参数 | 默认值 | 说明 |
|---|---|---|
| `adbPath` | `""` | 指定 `adb.exe` 绝对路径；留空自动按 PATH、`ANDROID_HOME`、默认 SDK 路径查找 |
| `port` | `5555` | 要连接的 ADB TCP 端口（与手机 `PORT` 保持一致） |
| `pollIntervalSec` | `3` | 未连接时的查找重试间隔（秒） |
| `devicePollWhenOkSec` | `8` | 已连接时的健康检查间隔（秒） |
| `probeTimeoutMs` | `400` | 端口并发探测超时（毫秒） |
| `hotspotSubnetPrefix` | `"192.168.137."` | Windows 移动热点网段前缀（扫描严格限制在该网段内） |
| `ensureHotspotOn` | `true` | 是否启用移动热点自动保活 |
| `hotspotRestartCooldownSec` | `60` | 两次拉起热点的最小间隔（秒） |
| `cleanOfflineDevices` | `true` | 是否自动断开 `offline` 状态的 TCP 僵尸条目 |
| `disconnectOtherHealthyTcp` | `false` | 是否断开除目标外的其他健康 TCP 设备（彻底防止多设备冲突；默认 false 不误伤模拟器/USB） |

---

## 安全说明

- **鉴权保护**：经典 TCP ADB 使用与 USB 调试相同的 RSA 密钥挑战认证（`/data/misc/adb/adb_keys`）。其他电脑即使知道 IP 和端口，没有对应私钥也拿不到 shell。
- **`AUTO_RESTORE_KEYS=1` 的取舍**：开启后模块会在发现电脑公钥不在 `adb_keys` 时自动补回，因此手机上开发者选项里的“撤销 USB 调试授权”对本模块配置的电脑暂时不会生效。出售或出借设备前请关闭此选项或卸载模块。
- **默认 `any_wifi` 的端口暴露**：默认任何 Wi-Fi 下都开启 `5555` 端口。陌生设备尝试连接时不会通过密钥认证，但在部分 ROM 上可能触发系统的调试授权确认弹窗（不点“允许”即可，或改用 `only_ssid` 模式限制只在热点下开放）。
- **传输加密**：经典 TCP ADB 握手鉴权后，数据流本身不经过 TLS 加密隧道。在“电脑开热点给手机连”的点对点直连场景下链路只有你的两台设备；不建议在不可信公共 Wi-Fi 下用它传输明文敏感凭据。
- **密钥不入库**：仓库 `.gitignore` 已排除 `adbkey*`、`state.json`、`*.log`、`platform-tools/` 和构建目录，防止误把个人密钥或本机路径提交到版本库。

---

## 常见问题排查

### 1. AI 执行 `adb shell` 提示 `more than one device/emulator`
- 确认已在手机上关闭系统原生“无线调试”（避免随机端口 TLS 通道与 `5555` 同时在线）。
- 运行 `pc-agent\status-agent.bat` 查看是否有残留连接。
- 如果确实需要允许多台设备同时连接电脑，给 AI 的指令里写明使用 `adb -s 手机IP:5555 ...`。

### 2. 提示 `device unauthorized`
- 运行根目录 `手机应急开关.bat`，选 `5` 把当前电脑的公钥重新同步到手机。
- 检查手机端 `AUTO_RESTORE_KEYS` 是否为 `1`，以及 `$WADB_DIR/adbkey.pub` 是否存在且内容有效。

### 3. 重启手机后很久没连上
- 看电脑端 `pc-agent\status-agent.bat` 输出：
  - 若电脑移动热点被关了且未拉起 → 检查 `ensureHotspotOn`，或在 Windows 设置中关闭移动热点的“节电”。
  - 若电脑校园网直连热点但 `hotspotSubnetPrefix` 不是 `192.168.137.` → 查看本机热点网卡 IPv4，把前缀改成对应值。
- 看手机端状态：运行 `手机应急开关.bat` 选 `1`，或查看手机日志 `/data/adb/wireless-adb/wireless-adb.log`。

### 4. AI 执行 `adb shell su -c ...` 卡住不动
- 去 Root 管理器（SukiSU / KernelSU / Magisk）的超级用户列表中，把 **`Shell`（UID 2000）** 的授权方式设为 **永久允许**，关闭“每次询问”。

### 5. 想卸载 / 紧急关闭
- **临时关闭端口**：运行 `手机应急开关.bat` 选 `2`（恢复选 `3`）。
- **标记下次重启卸载**：运行 `手机应急开关.bat` 选 `6`（会立即关端口并写入框架 `disable` / `remove` 标记）。
- **正常卸载**：在 Root 管理器模块页面直接卸载，`uninstall.sh` 会清理守护、属性和配置目录，并把 `adb_enabled` 恢复为接管前的值。

---

## 项目结构

```text
.
├── module/                     # 手机端模块源码（打包根目录即 ZIP 内容）
│   ├── module.prop
│   ├── customize.sh            # 安装器入口：权限、外部配置初始化、可选公钥导入
│   ├── service.sh              # late_start 常驻守护主循环
│   ├── action.sh               # 面具 Action 按钮与命令行维护入口
│   ├── uninstall.sh            # 卸载还原
│   └── lib/
│       ├── log.sh              # 日志轮转
│       ├── config.sh           # 默认配置、校验与热加载
│       ├── net.sh              # 网卡解析、CIDR 匹配、/proc/net/tcp LISTEN 检测
│       └── adb_ctl.sh          # 公钥补写、adbd 启停控制与退避
├── deploy/
│   └── probe-phone.sh          # 手机端实机探针（在手机上独立后台运行）
├── pc-agent/                   # Windows 电脑端守护（PowerShell 5.1 零依赖）
│   ├── wireless-adb-agent.ps1  # 主守护（支持 -Once 单次模式）
│   ├── config.json             # 电脑端参数
│   ├── install-autostart.ps1   # 任务计划 / 启动文件夹自启注册
│   ├── uninstall-autostart.ps1 # 取消自启并停止守护
│   ├── start-agent.* / stop-agent.* / status-agent.*
├── build-module.ps1            # 本地打包脚本（统一 LF + UTF-8 无 BOM，ZIP 内正斜杠路径）
├── deploy.ps1                  # 一键部署主脚本
├── maintenance.ps1             # 手机端应急维护菜单脚本
├── 一键部署.bat                 # 双击入口（GBK + CRLF，带 ExecutionPolicy Bypass）
├── 手机应急开关.bat
├── 重新打包模块.bat
└── docs/DESIGN.md              # 完整设计与架构说明文档
```

---

## License

[MIT](LICENSE)
