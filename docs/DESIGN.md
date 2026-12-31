# Root 无线 ADB 自启与电脑自动连接方案（设计方案 v1.0）

> 目标：手机重启后无需 USB、无需手动点“无线调试”开关，自动在固定 TCP 端口开放完整 ADB 监听；Windows 电脑端自动发现并连接手机，让你直接用 WorkBuddy、DeepSeek 等编程智能体敲 `adb` 命令操控手机。

---

## 1. 需求确认汇总（来自九轮提问的结论）

| 维度 | 已确认的决策 | 对方案的影响 |
|---|---|---|
| 核心目标 | 手机与电脑之间完整的 ADB 通信能力（`shell`、装包、推拉文件、`logcat`、投屏等），等价于 USB 调试 | 底层采用经典 TCP ADB（固定端口），**不接管、不模拟点击系统“无线调试”UI 开关** |
| 使用方 | Windows 上的编程智能体（WorkBuddy、DeepSeek harness 等），直接调用 `adb` | 必须保证 `adb devices` 中手机稳定为 `device` 状态；避免 `unauthorized`（授权弹窗卡死）和 `more than one device`（残留设备冲突） |
| 网络环境 | 处于校园网，但日常连接方式为 **Windows 电脑开“移动热点”，手机连电脑热点**（热点网段固定，绕过校园网 AP 隔离） | 电脑端必须处理 **Windows 热点“无设备自动关闭（节电）”** 问题；无需依赖路由器固定 IP |
| 热点归属 | **A. 电脑（Windows）开热点给手机连** | 手机 IP 由电脑 DHCP 分配（通常在 `192.168.137.x`）；电脑端通过 ARP 邻居表 + 端口探测自动找到手机 |
| PC 自动连接程度 | 电脑端自动连上手机，尽量不需要人操作 | 附带一个 Windows 后台守护脚本（登录自启、无窗口、零第三方依赖） |
| Root 框架 | **SukiSU Ultra（杂鱼面具）**，基于 KernelSU，兼容 Magisk 模块规范 | 做成标准 Magisk 模块 ZIP，纯脚本实现，支持管理器刷入与 Action 按钮；兼容 KSU / Magisk / APatch |
| 机型与广适配要求 | 一加 Ace 5 至尊版（PLC110，ColorOS 15 / Android 15，天玑 9400+），**要求适配尽量广** | 不写死机型或私有 API；通用标准属性 + 结果导向守护 + 外置配置文件覆盖；安装阶段加“实机探针校准” |
| 开启网络范围 | **B. 只要手机连上任何 Wi-Fi 就开启固定端口监听** | 守护条件只看“Wi-Fi 主开关开启且 STA 网卡（默认 `wlan*`）拿到 IPv4 地址”，不限定 SSID；安全完全交给 ADB RSA 密钥认证把关 |

---

## 2. 核心设计思想：为什么这样做最稳

### 2.1 绕开“随机端口 + TLS 配对”的原生无线调试

Android 11+ 设置页里的“无线调试”（`adb_wifi`）是独立通道：端口随机、走 TLS、重启后框架默认不恢复。而 ADB 底层还有一套经典的 `service.adb.tcp.port` TCP 监听：

- 端口**固定**（默认 `5555`，可改任意合法端口）；
- 不需要配对码，鉴权方式与 USB 调试完全一致——读 `/data/misc/adb/adb_keys` 里的 RSA 公钥列表；
- 我们用 root 直接设置底层属性并通过系统 init 重启 `adbd`，完全绕开“设置页开关 UI 状态不同步”的问题。

### 2.2 两台设备闭环，各自只做好自己该做的事

```text
┌────────────────────────── Windows 电脑 ──────────────────────────┐
│  [任务计划程序] 用户登录时隐藏启动                                 │
│        │                                                         │
│        ▼                                                         │
│  wireless-adb-agent.ps1（常驻守护，单实例互斥锁）                 │
│   ① 确保移动热点开启（被节电关掉则自动拉起，带冷却防打架）        │
│   ② 找手机 IP：上次成功 IP → 热点 ARP 邻居 → 热点网段并发端口探测 │
│   ③ 执行 adb connect <手机IP>:<固定端口>，确认状态为 device       │
│   ④ 清理 offline 僵尸条目，保持 adb devices 列表干净              │
│        │                                                         │
│        ▼  共享同一个 adb server（本机 127.0.0.1:5037）            │
│  adb shell / adb install / adb push ...                          │
│  ↑ WorkBuddy / DeepSeek 等 AI 智能体直接调用即可，完全无感        │
└──────────────────────────────┬───────────────────────────────────┘
                               │ Wi-Fi 直连（手机连电脑热点，192.168.137.0/24）
                               │ 或任意其他共同局域网（用户选择 B）
┌──────────────────────────────┴───────────────────────────────────┐
│  一加 Ace 5 至尊版（SukiSU Ultra / 杂鱼面具）                      │
│  纯脚本模块 service.sh（late_start 常驻轻量守护）                  │
│   ① 等 sys.boot_completed=1 + 短暂静置（避开开机属性回写）         │
│   ② 检查并补齐信任的 adbkey.pub（可选，默认开，免授权弹窗）        │
│   ③ 确保 global.adb_enabled=1 且 service.adb.tcp.port=<端口>       │
│   ④ 读 /proc/net/tcp(6) 验证端口处于 LISTEN(0A)                   │
│      - 已监听：什么都不做（绝不定时重启 adbd，不打断现有连接）      │
│      - 未监听/被改：经 init 重启 adbd（ctl.restart adbd）并复验     │
│   ⑤ 任何 Wi-Fi 下都按此规则守护；关闭 Wi-Fi 时收起 TCP 监听        │
└──────────────────────────────────────────────────────────────────┘
```

**为什么“电脑端守护”和“手机端守护”缺一不可：**
- 只有手机端监听：端口是开着的，但电脑重启后 `adb server` 里没有这条 TCP 连接，AI 敲 `adb devices` 依然空空如也。
- 只有电脑端连接：电脑重启后脚本很努力地 `adb connect`，但手机重启后根本没监听端口，一样连不上。
- 两边配合：**手机保证“门开着”，电脑保证“人进去并把座位占好”**，任何一端重启、Wi-Fi 抖动、adbd 崩溃重启，都能在几秒内自动恢复到 `device` 状态。

---

## 3. 广适配设计（不绑定一加，也不绑定 ColorOS 15）

为了兑现“机型适配搞广一些”的要求，模块分三层：

### 3.1 通用核心层（99% 的逻辑，跨品牌跨版本通用）
- **属性与设置全部用 Android 标准接口**：
  - `settings get/put global adb_enabled`（标准 USB/ADB 总开关）。
  - `setprop service.adb.tcp.port <port>`（adbd 原生读取的 TCP 监听端口属性）。
  - `setprop ctl.restart adbd`（由 init 在原生 `adbd` SELinux 域内重启守护进程，绝不手写脚本直接 exec 一个 `adbd`）。
- **结果检测不猜机型**：不依赖某个 ROM 的开关 UI 状态，直接读内核接口 `/proc/net/tcp` 和 `/proc/net/tcp6`，查找本地端口十六进制且状态为 `0A`（`TCP_LISTEN`）的记录。
  - 不依赖 `netstat` / `ss` 是否预装、参数是否一致，也不依赖 `nc` / `busybox`（部分精简 ROM 没有）。
  - 读取方式用 POSIX `while read ... done < 文件`，避免管道子 Shell 变量丢失。
- **网卡识别兼容联发科/高通不同命名**：
  - 通过 `ip -o -4 addr show` 解析 IPv4 地址，只匹配网卡名正则（默认 `IFACE_REGEX='^wlan[0-9]+$'`）。
  - 蜂窝数据网卡无论叫 `rmnet_data0`（高通）还是 `ccmni0`（联发科，一加 Ace 5 至尊版天玑平台正是这类命名）或 `ccmni*`、`rmnet*`，**都因为不匹配 `wlan*` 而被天然排除**——绝不会因为手机开了 5G 流量就把 5555 当作 Wi-Fi 条件误判。

### 3.2 自适应策略层（处理厂商差异与 ColorOS 升级）
- **不写死 ROM 私有命令**，只根据“观察到的结果”调整行为：
  - 刚设置完端口，30 秒内又被系统改回（例如 `service.adb.tcp.port` 变成 `-1` 或空）：守护下一轮检测到后重新拉起，并记录日志“端口被系统重置，已恢复”。
  - 连续多次（默认 3 次）拉起后几秒内又被重置：进入**退避间隔**（例如把自检间隔临时放宽到 30s、60s），避免疯狂重启 `adbd` 导致整机 ADB 闪断或耗电；一旦某次稳定存活超过 5 分钟，自动恢复正常自检频率。
- **首次部署“实机探针”校准（重要工程保障）**：
  不同 ROM 对 `service.adb.tcp.port` 的处理存在差异（部分 ROM 还看 `persist.adb.tcp.port` 或 init 触发器）。在正式交付安装前，提供一个 10 秒级探针脚本（通过你当前手动开启的无线 ADB 就能跑，不用插 USB），实测以下三件事：
  1. `setprop service.adb.tcp.port <端口>` + `ctl.restart adbd` 后，`/proc/net/tcp` 是否出现监听，电脑 `adb connect IP:<端口>` 能否真正握手到 `device`。
  2. 保持 60 秒，并模拟一次 Wi-Fi 断开/重连，看端口是否被 ColorOS 框架层清掉、`global.adb_enabled` 是否保持 `1`。
  3. 若标准属性被 ROM 主动清除，自动把配置中的 `PROP_MODE` 切到兼容模式（按设备实测结果启用 `persist.adb.tcp.port` 联动，并在 `uninstall.sh` 中无条件清除我们写入的持久属性，保证卸载干净）。
  > 原则：**让实测结果决定配置，不靠网上过时经验帖猜**。这样同样一份 ZIP 换到 ColorOS 16、HyperOS、OriginOS 或 Pixel 上都能自适应。

### 3.3 外部配置层（改行为不改代码）
- 配置文件路径：`/data/adb/wireless-adb/config.conf`（放在模块目录之外，**模块覆盖升级不会被重置**）。
- **热加载**：守护循环每轮先重置默认值、再 `source` 配置文件并做合法性校验（端口号范围 1024–65535、间隔为正整数等），改完配置**10 秒内自动生效**，不需要重启模块或重启手机。
- 配置项预览：
  ```sh
  ENABLED=1                      # 总开关：1 启用，0 停用
  PORT=5555                      # 固定 ADB TCP 端口
  IFACE_REGEX='^wlan[0-9]+$'     # 触发监听的网卡名正则（默认 Wi-Fi STA，不限 SSID）
  SCOPE_MODE='any_wifi'          # 当前选 B：any_wifi；预留 only_ssid / cidr 两种模式方便以后改主意
  SSID_WHITELIST=''              # 仅 SCOPE_MODE=only_ssid 时生效，逗号分隔
  ALLOW_CIDR=''                  # 预留网段限制（例如 192.168.137.0/24）
  PROP_MODE='runtime'            # runtime（默认）| auto_persist（探针判定需要时启用）
  CHECK_INTERVAL=10              # 正常巡检间隔（秒）
  BOOT_SETTLE_SEC=15             # 检测到 sys.boot_completed=1 后再静置的秒数，防系统回写覆盖
  AUTO_RESTORE_KEYS=1            # 自动把 adbkey.pub 补回 /data/misc/adb/adb_keys，防“撤销授权”后失联
  CLOSE_ON_WIFI_OFF=1            # 关闭 Wi-Fi 时是否把 TCP 监听也关掉（1=关，省电且更干净；0=保持）
  EXTRA_SETPROP=''               # 高级兜底：空格分隔的 key=value 额外属性，特殊 ROM 用户自己加
  ```

---

## 4. 手机端模块详细设计

### 4.1 模块 ID 与目录结构
- 模块 ID：`wireless_adb_autostart`（纯小写字母数字下划线，符合各框架规范）
- 模块名称：`Wireless ADB AutoStart (通用无线调试自启)`
- 安装包内结构（**不含 `system/` 目录**，不挂载、不修改任何系统分区文件）：
  ```text
  wireless_adb_autostart.zip
  ├── module.prop              # id / name / version / versionCode / author / description
  ├── customize.sh             # 安装器脚本：校验环境、设置权限、初始化外部配置目录（不覆盖已有配置）
  ├── service.sh               # late_start 服务入口：单实例锁 + 主守护循环（后台不退出）
  ├── action.sh                # 管理器“执行/Action”按钮：显示状态；支持 on / off / restart / status 参数
  ├── uninstall.sh             # 卸载清理：停守护、恢复接管前属性/设置、清理临时与持久属性
  └── lib/
      ├── config.sh            # 默认配置、配置加载与合法性校验
      ├── net.sh               # 网卡 IPv4 检测、/proc/net/tcp(6) LISTEN 检测、当前热点/SSID 信息（仅日志展示用）
      ├── adb_ctl.sh           # adb_keys 公钥同步、setprop/settings 下发、adbd 重启与退避控制
      └── log.sh               # 带时间戳写日志 + 按大小轮转（默认单文件最大 512KB，保留 1 份历史 .old）
  ```
- 外部持久目录（模块卸载时可选择保留或清理；升级模块时完全不动）：
  ```text
  /data/adb/wireless-adb/
  ├── config.conf              # 用户生效配置
  ├── adbkey.pub               # 部署时从电脑复制过来的电脑公钥（可选）
  ├── run/                     # 运行时目录（重启清空重建）
  │   ├── daemon.pid           # 守护进程 PID
  │   └── lock                 # mkdir 原子锁，防止 service.sh 与手动启动同时跑两份守护
  ├── state/
  │   ├── orig_adb_enabled     # 首次接管前备份的 global.adb_enabled 原值
  │   └── orig_tcp_port        # 首次接管前备份的 service.adb.tcp.port 原值
  ├── pause                    # 存在此文件即进入“暂停”模式（关闭 TCP 监听但保留守护待命）
  ├── wireless-adb.log         # 运行日志（UTF-8 文本，方便 adb pull 或 AI 直接读取排查）
  └── wireless-adb.log.old
  ```

### 4.2 启动时序与状态机
1. **入口（`service.sh`）**：由 SukiSU / KSU / Magisk 在 `late_start service` 阶段启动，脚本自身立即后台执行守护循环（遵循各框架对 `service.sh` 的约定，绝不阻塞框架启动流程；内部循环使用 `while true; do ... sleep "$CHECK_INTERVAL" & wait $!` 形式，确保卸载时发信号能被及时唤醒退出，而不是睡满 10 秒才退）。
2. **单实例保护**：启动时通过原子 `mkdir` 创建锁目录并写入 PID；若锁已存在且对应 PID 进程仍存活且命令行含本模块路径，则新实例直接退出；若对应 PID 已死，清理陈旧锁后继续。
3. **等待开机完成**：每 2 秒检查 `getprop sys.boot_completed`，等到值为 `1`（超时上限 240 秒后继续尝试，不死等）后，再静置 `BOOT_SETTLE_SEC`（默认 15 秒）。原因：ColorOS 在 `boot_completed` 前后仍可能由系统服务恢复设置项，太早写入容易被覆盖。
4. **每轮巡检逻辑（状态驱动，最小干预）**：
   - 读取 `ENABLED` 及 `pause` 文件：若停用或暂停 → 若 TCP 端口当前正在监听且是我们拉起的，则执行关闭流程（见 4.3）→ 本轮结束。
   - 判断网络条件：读取 `settings get global wifi_on` 是否为 `1`，并用 `net.sh` 检查是否有匹配 `IFACE_REGEX` 的网卡持有 IPv4 地址（按用户选择 B，**不看 SSID、不要求能上网**——连电脑热点提示“无法访问互联网”完全不影响）。
   - 若 Wi-Fi 不满足条件：按 `CLOSE_ON_WIFI_OFF` 决定是否收起 TCP 监听 → 本轮结束。
   - 若 Wi-Fi 满足条件（目标 = 开放固定端口 ADB）：
     - 若 `AUTO_RESTORE_KEYS=1` 且存在 `/data/adb/wireless-adb/adbkey.pub`：检查该公钥内容（整行精确匹配，`grep -F`）是否已在 `/data/misc/adb/adb_keys` 中，不在则追加（保留原文件属主与权限，执行 `restorecon` 恢复 SELinux 上下文；首次新建时设置适配的权限）。
     - 若 `getprop service.adb.tcp.port` 不等于目标端口，或者 `/proc/net/tcp(6)` 中该端口未处于 `LISTEN`，或 `settings get global adb_enabled` 不等于 `1` → 执行开启流程（见 4.3）。
     - 若端口已在监听且配置一致 → **什么都不做**（不重启 adbd、不碰属性，0 打扰正在运行的 ADB 会话）。
   - 每轮 `sleep` 前确保任何单步报错都不会让脚本退出（脚本内**禁用 `set -e`**，函数返回值显式判断并记日志）。

### 4.3 开启与关闭 `adbd` TCP 监听的标准动作
- **开启序列（仅状态不满足时调用）**：
  1. 首次执行前备份原始 `adb_enabled` 与 `service.adb.tcp.port` 到 `state/`（供卸载时还原）。
  2. `settings put global adb_enabled 1`（root uid 0 具备写安全设置权限）。
  3. `setprop service.adb.tcp.port "$PORT"`（如配置 `PROP_MODE=auto_persist` 且探针确认需要，再同步写 `persist.adb.tcp.port "$PORT"`）。
  4. 检查端口是否已自动监听（部分 ROM 的 init 对 `service.adb.tcp.port` 有属性触发器，改属性会自动重启 adbd，无需我们多重启一次）；若未监听，`setprop ctl.restart adbd`（若 `ctl.restart` 返回失败，回退执行 `stop adbd; sleep 1; start adbd`）。
  5. 最多等待 5 秒（每 0.5 秒查一次 `/proc/net/tcp(6)`），确认端口进入 `LISTEN`：成功则写一条 `OK` 日志并重置失败计数；失败则写 `WARN` 日志并累加失败计数用于退避。
- **关闭序列（Wi-Fi 关闭或用户暂停时调用）**：
  - 若 `PROP_MODE=auto_persist` 写过持久属性，先 `setprop persist.adb.tcp.port ""` 清除。
  - `setprop service.adb.tcp.port -1` 并触发一次 `ctl.restart adbd` 释放 TCP 监听；**不动 `adb_enabled` 原值**（除非你手动开 USB 调试，关掉模块只收 TCP 端口，不破坏 USB 调试习惯）。

### 4.4 Action 按钮（杂鱼面具模块页点“执行”）
`action.sh` 支持两类用法：
- 直接点管理器的“执行/Action”按钮（无参数运行）：**打印当前状态**（守护进程是否存活、当前 Wi-Fi 网卡与 IPv4、监听端口与 LISTEN 状态、`adb_enabled` 值、已授权公钥数、最近 10 行日志），并顺带做一次立即巡检纠偏。方便你在手机上看一眼就确认一切正常。
- 支持带参数调用（方便 AI 智能体远程维护）：
  - `su -c "sh /data/adb/modules/wireless_adb_autostart/action.sh status"`
  - `... action.sh pause`（创建 `pause` 文件，立即关闭 5555）
  - `... action.sh resume`（删除 `pause` 文件，立即恢复监听）
  - `... action.sh restart`（平滑重启守护进程，无需重启手机即可加载新脚本/强制重读）

### 4.5 卸载与回滚安全网（绝不把手机锁在门外）
- **框架原生开关**：SukiSU Ultra 模块列表里直接关闭开关（写入框架标准的 `disable` 标记文件，框架不再执行 `service.sh`）或点卸载。
- **卸载脚本 `uninstall.sh` 行为**：
  1. 读取 `daemon.pid` 结束守护进程并清理锁目录（同时做 PID 命令行二次校验，防止 PID 复用误杀别的进程）。
  2. 清除持久属性（若使用）并将 `service.adb.tcp.port` 恢复为接管前原值（原值未知则为 `-1`），重启一次 `adbd` 释放端口。
  3. 删除模块自身临时文件（保留 `/data/adb/wireless-adb/config.conf` 还是一并删除，默认卸载时清理 `state/` 和日志，配置文件如不需要可手动删一行命令删掉，方案里会写明）。

---

## 5. Windows 电脑端配套守护设计

为什么电脑端选 **Windows PowerShell 5.1+ 原生脚本**而不是 Python 或 exe：
- 你电脑是 Windows，PowerShell 5.1 **系统自带，零安装、零第三方依赖**，方便你随时用记事本看源码改配置。
- 要调用的能力（`TcpClient` 并发端口探测、读写 JSON、`Get-NetNeighbor` 查 ARP 表、调用 `adb.exe`、调 WinRT 接口开关移动热点、注册任务计划自启）PowerShell 5.1 全部原生支持。

### 5.1 目录结构
放在仓库根目录下的 `pc-agent\` 目录中（完整一键部署包解压后即为此结构）：
```text
pc-agent/
├── config.json                  # 电脑端全部可调参数（JSON 格式）
├── wireless-adb-agent.ps1       # 常驻守护主脚本
├── start-agent.bat              # 双击后台启动守护（隐藏窗口，不弹黑框）
├── stop-agent.bat               # 双击停止守护
├── status-agent.bat             # 双击查看守护是否在线、当前手机连接状态、最近日志
├── install-autostart.bat        # 注册“任务计划程序”当前用户登录自启（普通用户权限即可）
├── uninstall-autostart.bat      # 取消自启并停止守护
└── logs/
    └── agent.log                # 电脑端运行日志（带轮转）
```
运行时状态文件：`state.json`（记录上次成功连接的手机 IP、端口、最近一次成功时间、热点拉起冷却时间戳等）。

### 5.2 `config.json` 配置项
```json
{
  "adbPath": "",
  "port": 5555,
  "pollIntervalSec": 3,
  "devicePollWhenOkSec": 10,
  "hotspotSubnetPrefix": "192.168.137.",
  "hotspotGatewayIp": "192.168.137.1",
  "ensureHotspotOn": true,
  "hotspotRestartCooldownSec": 60,
  "cleanOfflineDevices": true,
  "disconnectOtherHealthyTcp": false,
  "logMaxBytes": 524288
}
```
- `adbPath` 留空时自动按顺序查找：系统 `PATH` 中的 `adb` → `%ANDROID_HOME%\platform-tools\adb.exe` → `%ANDROID_SDK_ROOT%\platform-tools\adb.exe` → `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe` → 本目录 `platform-tools\adb.exe`。
- **统一 adb 客户端版本**：脚本始终用解析出的同一个 `adb.exe` 操作 5037 服务，避免“scrcpy 自带旧版 adb 与 SDK 新版 adb 互相 kill server 抢端口”导致连接周期性掉线的经典问题（方案部署时会提示你 `PATH` 里的 `adb version`）。

### 5.3 热点保活（解决 Windows 节电自动关热点）
- 手机重启期间，热点下没有任何已连接设备。Windows 移动热点默认开启“节电”（无客户端连接时自动关闭热点），一旦它关掉，手机重启完就搜不到热点、连不上 Wi-Fi，整个链条第一步就断了。
- 守护脚本每 10 秒检查一次移动热点运行状态（通过 WinRT `Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager` 的 `TetheringOperationalState` 判断是否为 `On`）。
- 若发现状态为 `Off` 且 `ensureHotspotOn=true`：调用 `StartTetheringAsync()` 重新拉起。
- **防打架机制**：两次拉起尝试之间至少间隔 `hotspotRestartCooldownSec`（默认 60 秒），且连续拉起失败只记警告日志、不疯狂重试。如果你某次确实想手动关热点（比如想省电或连校园网），双击 `stop-agent.bat` 暂停守护即可；或者把 `ensureHotspotOn` 改为 `false`。
- 同时建议你在 Windows「设置 → 网络和 Internet → 移动热点」里把**“节电”开关手动关掉**，双保险（脚本会尽量自己兜底，手动关掉更直接）。

### 5.4 手机 IP 发现（不改路由器、不装手机端额外 App）
电脑热点的网关固定是 `192.168.137.1`（即使以后 Windows 改成别的网段，脚本也会按配置前缀适配）。找手机 IP 按三级优先级：

1. **首选：`state.json` 里记住的 `lastKnownIp`**
   Windows 移动热点的 DHCP 对同一台手机的 MAC 地址通常会续租同一个 IP，所以绝大多数重启后**第一次试就能直接连上**（1 秒内完成）。
2. **次选：查询本机热点网卡的 ARP 邻居表**
   用 `Get-NetNeighbor`（过滤目标网卡、排除 `.1` 网关、组播与广播地址）找出最近和电脑有过二层通信的设备 IP 列表，优先探测这些 IP 的 `PORT` 端口（TCP 连接超时 300ms），通了就执行 `adb connect`。
3. **兜底：仅对热点 `/24` 小网段做并发端口探测**
   前两步都没找到时（例如手机刚拿到新 IP 还没和电脑互发过包），对 `192.168.137.2` ~ `192.168.137.254` 同时发起异步 TCP 连接（超时 300ms），一轮 1 秒内完成。**探测范围严格限制在热点私有网段前缀内，绝不扫描校园网网段**，既快又不会碰到校园网安全策略。

找到 IP 后的连接确认流程：
- 执行 `& $adb connect "$ip`:$port"`，随后轮询 `& $adb devices`（最多等 3 秒）。
- 看到 `IP:port` 对应状态为 `device` → 判定成功，写入 `lastKnownIp` 到 `state.json` 并记日志。
- 看到状态为 `unauthorized` → 说明公钥没对上（正常情况下手机端已预写 `adbkey.pub`，不会发生）；脚本不会疯狂重连刷屏，而是记一条醒目的警告日志（提示运行一次公钥同步或检查模块），并退避 30 秒再试。
- 看到状态为 `offline` → 执行 `adb disconnect IP:port` 清掉再重连。

### 5.5 针对“编程智能体”的设备列表清洁策略
AI 智能体最常执行的命令是不带 `-s` 的裸命令：`adb shell ...`、`adb install xxx.apk`、`adb exec-out screencap -p > a.png`。只要 `adb devices` 里出现两台 `device` 或多出一台 `offline` 设备，命令就会报 `error: more than one device/emulator` 失败。

守护脚本专门为此设计了轻量清理（每 10 秒做一次即可，不影响性能）：
- **清理 `offline` 状态的 TCP 条目**（默认开启 `cleanOfflineDevices=true`）：这些大多是手机重启后留下的旧 `旧IP:5555` 死连接，执行 `adb disconnect` 清掉，避免干扰 AI。
- **不擅自断开其他健康的 `device`**：默认 `disconnectOtherHealthyTcp=false`（万一你真插了一台 USB 设备或开了模拟器，不给你悄悄踢掉）。如果你希望任何时候电脑上都只保留这台手机在线、彻底杜绝 `more than one device`，把该配置改成 `true` 即可，脚本会断开除当前目标外的其他 TCP 连接。

---

## 6. 安全模型（基于你选的 B：任何 Wi-Fi 都开启）

你选了 B（任何 Wi-Fi 都开 5555），所以安全边界必须给你讲透，而且模块里有明确防护：

1. **第一道门：ADB RSA 密钥认证（协议自带，无法绕过）**
   - 手机 `adbd` 对任何 TCP 连接都会要求对方用私钥签名挑战串。只有公钥写进了 `/data/misc/adb/adb_keys` 的电脑才能拿到 shell。
   - 部署时我们会把**你这台 Windows 电脑的公钥 `%USERPROFILE%\.android\adbkey.pub`** 复制进手机的 `/data/adb/wireless-adb/adbkey.pub`，由模块在开机时确保它写入 `/data/misc/adb/adb_keys`。
2. **第二道门：`AUTO_RESTORE_KEYS=1` 的取舍（需要你知道的副作用）**
   - 好处：就算你或系统在开发者选项里点了“撤销 USB 调试授权”，10 秒内模块会把你这台电脑的公钥补回去，AI 永远不失联、永不弹授权框。
   - 代价：**手机上那个“撤销调试授权”按钮对这台电脑不再起作用**。如果哪天你把这台电脑卖了或借给别人，记得先关模块或把 `AUTO_RESTORE_KEYS` 改成 `0`。
3. **陌生设备连接时的现象**
   - 别人扫到你手机的 `5555` 端口并主动 `adb connect` 时：由于他没有私钥，拿不到 shell；在开启了 `ro.adb.secure=1` 的正式版 ROM 上，手机**有可能会弹出“是否允许这台计算机调试”的提示框**。
   - 处理方式：不是你自己发起的连接就点“取消”（或放着不管，超时自动拒绝）。校园网环境下别人一般不会扫你的手机 IP，概率很低；万一以后觉得烦，把配置里 `SCOPE_MODE` 改成 `only_ssid` 填上电脑热点名称，就只在热点下开门了（这个功能配置里已预留）。
4. **流量明文说明**
   - 经典 TCP ADB 的握手有 RSA 认证，但连接建立后的数据流本身不像原生无线调试那样跑在 TLS 加密隧道里。
   - 在你“电脑开热点 → 手机连热点”的私密直连场景下，这条链路上只有你的电脑和你的手机，安全性没问题。在人多复杂的公共 Wi-Fi 下，建议别在上面传敏感账号密码明文文件（普通调试命令没问题）。

---

## 7. 不插 USB 的安装与部署方案（利用你现在已有的无线调试“最后一公里”）

你现在手动开“无线调试”是能连上电脑的——这正好够我们完成**最后一次**部署，全程不需要数据线：

1. **电脑准备**
   - 确认电脑有 `adb.exe`（如果没有，部署脚本可帮你下载官方 platform-tools 解压到本地目录，或你指定现有 `adb.exe`）。
   - 确认 `%USERPROFILE%\.android\adbkey.pub` 存在（不存在则先运行一次 `adb start-server` 自动生成密钥对）。
   - 手机临时手动打开一次“无线调试”，在电脑上用 `adb pair`（如需配对）和 `adb connect` 临时连上手机。
2. **一键部署脚本 `deploy.ps1` 自动完成**
   - 通过当前无线 ADB 连接把手机临时连上。
   - 运行**实机探针校准**（第 3.2 节），确认 `service.adb.tcp.port` 在你当前 ColorOS 版本上有效且稳定，生成适配后的初始 `config.conf`。
   - 把模块 ZIP、电脑公钥 `adbkey.pub`、初始 `config.conf` 推到 `/data/local/tmp/wadb_deploy/`。
   - 通过 `su -c` 在手机上执行：
     - 创建 `/data/adb/wireless-adb/` 并放入 `adbkey.pub`（权限 `0600`）与 `config.conf`（权限 `0600`，仅 root 可读，防其他 App 窥探配置）；
     - 调用 `ksud module install /data/local/tmp/wadb_deploy/wireless_adb_autostart.zip`（SukiSU / KernelSU 标准命令；检测到 Magisk 则自动改用 `magisk --install-module`）。
   - 立即热启动守护（执行 `service.sh` 或直接 `action.sh restart`），**不重启手机**先验证一次固定端口 `IP:5555` 能被电脑 `adb connect` 连上且状态为 `device`。
   - 在 Windows 注册任务计划程序登录自启，并立即启动电脑端守护脚本。
3. **正式验收：重启手机**
   - 确认 Windows 移动热点开着（或电脑守护已自动拉起），手机保持连电脑热点（或任意 Wi-Fi）。
   - 重启手机，手机进桌面、自动连上 Wi-Fi 后，观察 30~60 秒内电脑执行 `adb devices` 是否自动出现 `IP:5555 device`，并测试 `adb shell getprop ro.product.model`、`adb shell echo ok`。
4. **交付目录里同时附带**
   - 模块源码目录 + 打包好的 `wireless_adb_autostart.zip`（以后换手机直接手动在面具里刷 ZIP 也行）。
   - `deploy.ps1`（一键安装/更新）、`adbkey-sync` 说明、故障排查手册（含日志路径和一键关闭命令）。

---

## 8. 编码规范与工程细节（实现阶段严格执行）

为避免中文环境和 Windows 下最常见的低级翻车，写代码时严格遵循：

| 文件类型 | 解释器/换行/编码要求 | 原因 |
|---|---|---|
| 手机端 `*.sh`（`service.sh` 等） | 首行 `#!/system/bin/sh`；UTF-8 **无 BOM**；换行必须 **LF (`\n`)**；权限 `0755` | 若带 CRLF，Android `mksh` 会把 `\r` 当成命令字符导致 `setprop` 值带不可见回车、`command not found` 等诡异错误 |
| 手机端配置 `config.conf` | UTF-8 无 BOM、LF；权限 `0600` | 被 `sh` 直接 `source`，不能含 `\r` |
| Windows `*.ps1` | UTF-8 **带 BOM**（UTF-8 BOM） | Windows 自带 PowerShell 5.1 若读无 BOM 的 UTF-8 中文，会按 GBK 解码导致中文路径/注释乱码甚至解析报错 |
| Windows `*.bat` | **GBK (ANSI 936)** 编码 + **CRLF (`\r\n`)** 换行 | `cmd.exe` 按系统 ANSI 代码页解析批处理，UTF-8 中文批处理必乱码报错 |
| 脚本健壮性 | 守护脚本不用 `set -e`；单实例锁；PID 文件校验命令行；日志大小轮转 | 防止守护进程因单次异常静默退出、多开互相重启 `adbd`、日志写满存储 |

---

## 9. 测试与验收清单（写完后逐项验证）

### 9.1 脚本静态自检（在电脑上先完成）
- 检查所有手机端 `.sh` 文件换行符确认为纯 LF、无 BOM、首行 Shebang 正确。
- 用 `bash -n`（或静态语法检查）检查脚本语法无明显拼写/引号闭合错误。
- 检查 `.ps1` 文件带 BOM，可用本机 `powershell.exe -NoProfile -Command "[scriptblock]::Create(...)"` 做语法解析测试（不实际执行写操作）。
- 检查 `.bat` 文件为 GBK + CRLF。

### 9.2 实机功能验收（部署后由你或 AI 协助执行）
1. **热部署即时测试**：不重启手机，`action.sh restart` 后 10 秒内电脑 `adb connect IP:5555` 成功且 `adb devices` 状态为 `device`。
2. **冷启动自启测试**：重启手机，全程不碰手机屏幕设置、不插 USB，进桌面连上 Wi-Fi 后 60 秒内电脑 `adb devices` 自动出现目标设备为 `device`。
3. **AI 模拟调用测试**：连续执行 10 次裸 `adb shell echo ok`（不带 `-s`），全部返回 `ok` 且不报 `more than one device`。
4. **长稳与零打扰测试**：在电脑上用 `adb shell` 保持一个持续输出或执行 `adb logcat` 持续 5 分钟，确认手机端守护巡检**不会重启 `adbd` 打断流**。
5. **抗系统回写测试**：手动在开发者选项里把“USB 调试”关掉再观察（或模拟属性被改），验证模块在设定条件下能按预期拉回监听；手机点“撤销调试授权”后，验证模块自动补回公钥（`AUTO_RESTORE_KEYS=1` 时）。
6. **热点抖动与 PC 重启测试**：重启 Windows 电脑（或注销重登），确认电脑端守护自动后台启动、移动热点被自动拉起（若被关）、手机自动回连并恢复 `adb device`。
7. **卸载还原测试**：在杂鱼面具里卸载模块并重启，`service.adb.tcp.port` 不再自动设为 5555，手机恢复出厂般的原生 ADB 行为；`adb devices` 不再自动连。

---

## 10. 默认参数与待你拍板的小决定

如果你看完这份方案觉得没问题，下一步我就直接写代码、打包模块 ZIP 和电脑端脚本，并做本地静态验证。下面几个默认值是我替你定的，**不反对就按默认做，想改哪一项直接告诉我**：

1. **固定端口号**：默认 `5555`（好记；想隐蔽点也可以改成如 `39155`，配置文件随时改）。
2. **电脑热点保活**：默认开启（`ensureHotspotOn=true`，Windows 把热点节电关了的话，电脑守护会自动把热点拉起来；冷却 60 秒，绝不疯狂开关）。
3. **公钥自动补回**：默认开启（`AUTO_RESTORE_KEYS=1`，彻底杜绝 AI 遇到“撤销授权 / 授权弹窗”卡死；副作用是手机上的“撤销调试授权”按钮对这台电脑暂时失效，已在第 6 节说明）。
4. **其他健康设备处理**：默认**只清理 `offline` 僵尸连接**，不主动踢掉其他健康的 USB/模拟器设备（如果你希望任何情况下电脑里只留这一台手机，就把 `disconnectOtherHealthyTcp` 打开）。
5. **模块 ID 与名称**：`wireless_adb_autostart`（显示名：`Wireless ADB AutoStart (无线ADB自启)`）。
