# appsplit-win

Windows 双网卡按应用与域名本地分流套件（`network-split`）与配套轻量级 C# WPF 双网卡实时流量悬浮窗（`traffic-widget`）。

专为同时连接 **有线宽带（以太网）** 与 **手机热点（WLAN）** 的 Windows 10/11 桌面环境设计：两个出口均直接使用本机现有物理网卡直连，**无需远端代理节点**，并配套白话中文启停进度、双出口公网 IP/属地/纯净度检测、100 MB 热点防偷跑哨兵与有线优先下载器。

---

## 核心特性

1. **按应用与域名双网卡智能分流（`network-split`）**
   - 基于本机 `sing-box` 虚拟网卡与进程/域名规则，将指定海外 AI / 开发工具（支持 `rules.local.json` 自定义扩展）与对应网站自动分流至手机热点（WLAN），其余常规与国内流量默认走有线以太网。
   - **断网防泄露（Fail-Closed）**：热点断开时匹配热点出口的流量不会静默回退到有线网络；同时自动为受保护应用生成有线方向防火墙防误走规则。
   - **双 PowerShell 兼容**：全部 PowerShell 脚本同时兼容 `pwsh`（PowerShell 7+）与系统自带 Windows PowerShell 5.1，中文脚本统一使用 UTF-8 BOM，`.cmd` 包装器统一纯 ASCII + CRLF。
2. **白话中文分步启停进度与防断线保护**
   - `Enable.cmd`（7 步）、`Stop.cmd`（4 步）、`PrepareConnection.cmd`（3 步）实时播报无术语中文进度、心跳与友好错误提示；分流已运行时直接提示并保留现有实例，避免多余 UAC 弹窗。
   - 支持 **接线准备（`PrepareConnection.cmd`）**：仅连热点准备插网线时，临时将热点设为优先，防止刚插网线瞬间中断现有会话。
   - 支持当前用户登录自动等待双网就绪并静默拉起（`Configure-AutoStart.ps1`）。
3. **双网口公网 IP、中文属地与 IP 纯净度并行检测（`Check-DualIp.ps1`）**
   - 手动启动完成时与双击 `Status.cmd` 时，通过本地 `wired-only`（`127.0.0.1:37182`）与 `wifi-only`（`127.0.0.1:37183`，自动降级支持 `--interface` + DoH）并行检测双出口的公网 IP、中文属地（`ping0.cc`）与 IP 纯净度/风险/黑名单/AI 可用性（`ipqs.1ms.dog`）。
   - **仅实时展示在终端窗口，绝不落盘真实公网 IP**；外部接口波动不影响分流正常启动。
4. **大流量优先有线与 ≥ 100 MB 热点防偷跑防线**
   - `Download-ViaCable.ps1` / `CableDownload.cmd`：优先经 `http://127.0.0.1:37182` 走有线下载；有线不可达且文件 ≥ 100 MB（或体积未知）时自动拦停并提示手动下载（除非显式传入 `-AllowHotspot`）。
   - `WifiTrafficGuard.ps1` / `Configure-WifiGuard.ps1`：免管理员后台轮询本机只读连接接口，单条热点连接每 100 MB 阶梯提醒、单进程 10 分钟滚动窗口达 100 MB 桌面弹窗告警；`Show-WifiTraffic.ps1` 支持随时查看热点前 10 大连接并按连接 ID 断连。
5. **独立 C# WPF 双网卡实时流量悬浮窗（`traffic-widget`）**
   - 零外部 NuGet 依赖（.NET 10 Windows Desktop），独立读取两张物理网卡 64 位计数并过滤虚拟网卡，实时按 **应用 + 出口** 拆分上传/下载速率，支持贴边自动隐藏、悬停/固定展开双栏应用排行、原生矢量勾选托盘菜单与只读哨兵状态条。详见 [`traffic-widget/README.md`](traffic-widget/README.md)。

---

## 目录结构

```text
appsplit-win/
├── LICENSE                         # Apache License 2.0
├── NOTICE                          # 版权与第三方组件声明（sing-box / meta-rules-dat / 第三方服务）
├── .gitignore                      # 屏蔽本地配置、凭据、日志、第三方二进制与构建产物
├── README.md
├── network-split/
│   ├── prepare.py                  # 生成本地 split.json / preflight.json / settings.json
│   ├── verify.py                   # 线上分流只读健康核验脚本
│   ├── settings.example.json       # 网卡与基础设置示例（复制为 settings.json 后按需修改）
│   ├── rules.example.json          # 可选自定义热点域名/进程规则示例（复制为 rules.local.json）
│   ├── Control.ps1                 # 核心控制器（支持 -Interactive / -CheckIp / -Action Validate|Status|Start|Restart|Stop|Prepare）
│   ├── NetworkConfig.ps1           # 网卡 GUID/IP/DNS 识别、配置刷新、日志轮转与防直连规则管理
│   ├── ConnectionPreparation.ps1   # 插网线前热点优先保护与恢复
│   ├── StartupProgress.ps1         # 白话中文有序事件进度与友好错误映射
│   ├── Check-DualIp.ps1            # 双出口公网 IP / 属地 / 纯净度并行检测模块
│   ├── Download-ViaCable.ps1       # 强制有线优先下载器与 100 MB 热点拦截
│   ├── WifiTrafficGuard.ps1        # 免管理员 100 MB 热点大流量实时哨兵
│   ├── Show-WifiTraffic.ps1        # 实时热点流量排行与物理网卡对账面板
│   ├── Configure-AutoStart.ps1     # 登录自启计划任务安装/卸载
│   ├── Configure-WifiGuard.ps1     # 热点哨兵自启与启停管理
│   ├── Enable.cmd / Stop.cmd / Status.cmd / PrepareConnection.cmd / ...
│   └── tests/                      # PowerShell（双壳）与 Python 自动化回归测试
└── traffic-widget/
    ├── TrafficWidget.sln
    ├── Build-TrafficWidget.ps1     # 离线构建、设置 Medium IL 并运行全部 C# 单测
    ├── Configure-TrafficWidget.ps1 # 免管理员开机自启与启停管理
    ├── Start-TrafficWidget.cmd / Start-TrafficWidget.ps1
    ├── src/TrafficWidget.Core/     # 纯逻辑核（网卡过滤、速率差分、连接反查、历史汇总）
    ├── src/TrafficWidget.App/      # WPF 悬浮条、展开面板与矢量托盘菜单
    └── tests/TrafficWidget.Tests/  # 18 项核心单元测试
```

---

## 快速开始

### 前置依赖

- Windows 10 / 11（64 位）
- Python 3.10+（用于运行 `prepare.py` 与只读核验）
- PowerShell 7+（`pwsh`）或系统自带 Windows PowerShell 5.1
- .NET 10 SDK（仅编译 `traffic-widget` 时需要）

### 1. 下载第三方 `sing-box` 内核（本仓库不附带二进制）

请从官方发布页下载 Windows amd64 版本的 `sing-box`（本配置针对 `1.14.4` 测试）：
- 官方地址：<https://github.com/SagerNet/sing-box/releases/tag/v1.14.4>
- 解压至：`network-split/vendor/sing-box-1.14.4-windows-amd64/sing-box.exe`

### 2. 初始化本地配置

```powershell
# 1. 复制示例配置，按需修改其中的有线/Wi-Fi 网卡名称（默认为 以太网 / WLAN）与初始 IP
Copy-Item .\network-split\settings.example.json .\network-split\settings.json

# 2. （可选）如需追加个人走热点的域名或软件路径规则，复制并编辑 rules.local.json
Copy-Item .\network-split\rules.example.json .\network-split\rules.local.json

# 3. 生成本机 split.json / preflight.json（会自动生成随机本地控制口 secret，切勿提交）
#    首次运行会从固定上游 commit 下载并校验域名路由快照；离线时按报错提示手动放置即可
python .\network-split\prepare.py

# 4. 校验配置语法（应为 0 警告）
.\network-split\vendor\sing-box-1.14.4-windows-amd64\sing-box.exe check -c .\network-split\split.json
pwsh -NoProfile -File .\network-split\Control.ps1 -Action Validate
```

### 3. 启动分流、热点哨兵与流量悬浮窗

- **手动启停分流**：双击 `network-split\Enable.cmd` 启动、`Status.cmd` 查看状态与双网口 IP 纯净度、`Stop.cmd` 停止。
- **开启 100 MB 热点防偷跑哨兵（免管理员）**：
  ```powershell
  pwsh -NoProfile -File .\network-split\Configure-WifiGuard.ps1 -Action Install -IncludeDesktopShortcut
  pwsh -NoProfile -File .\network-split\Configure-WifiGuard.ps1 -Action Start
  ```
- **构建并启动双网卡实时流量悬浮窗（免管理员）**：
  ```powershell
  pwsh -NoProfile -File .\traffic-widget\Build-TrafficWidget.ps1
  pwsh -NoProfile -File .\traffic-widget\Configure-TrafficWidget.ps1 -Action Install -IncludeDesktopShortcut
  pwsh -NoProfile -File .\traffic-widget\Configure-TrafficWidget.ps1 -Action Start
  ```

---

## 自动化测试（只读，不改动系统网络）

```powershell
# 1. PowerShell 全套回归测试（兼容 pwsh 7+ 与 Windows PowerShell 5.1）
Get-ChildItem .\network-split\tests\Test-*.ps1 | ForEach-Object {
    pwsh -NoProfile -ExecutionPolicy Bypass -File $_.FullName
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File $_.FullName
}

# 2. Python 配置与核验单测
python -m unittest discover -s .\network-split\tests -p "test_*.py"

# 3. TrafficWidget C# 离线构建与 18 项单测
pwsh -NoProfile -File .\traffic-widget\Build-TrafficWidget.ps1
```

---

## 隐私与安全边界

- `split.json` 中生成的 `experimental.clash_api.secret` 仅绑定回环地址 `127.0.0.1:37191` 并已被 `.gitignore` 严格忽略，切勿上传或公开分享。
- `Check-DualIp.ps1` 的公网 IP/属地/纯净度结果与悬浮窗展开的连接域名均仅在内存与当前窗口实时展示，绝不写入历史文件。
- `traffic-widget/data/history.json` 仅记录按日聚合的双物理网卡总字节数。
- 本机 `network-split/state/`（已被 `.gitignore` 忽略、不外传）中的两类诊断日志会保留有限连接元数据：`state/wifi-traffic-alerts.jsonl`（触发 100 MB 提醒时的进程路径、域名、连接 ID 与字节数）与 `state/verification.json`（运行 `verify.py` 时记录异常出口连接的进程路径、host 与链路）；可随时清理该目录。
- 默认防火墙有线阻断规则仅覆盖动态发现的 Store 应用包以及你在 `settings.json` 中显式填写的 `appPaths` / `protectedDirs`；非 Store 桌面应用若需在分流引擎退出时同样防直连有线，请将其路径/目录加入 `settings.json`。
- `Show-WifiTraffic.ps1` 默认只读查询连接；仅在用户显式传入断连操作时才发送 `DELETE /connections/{id}`。

---

## 许可与第三方声明

- 本仓库原创代码与脚本采用 **[Apache License 2.0](LICENSE)** 许可协议，版权与第三方声明见 [NOTICE](NOTICE)。
- **第三方组件（均不随本仓库分发，不受 Apache-2.0 覆盖，需自行遵守其许可）**：
  - [sing-box](https://github.com/SagerNet/sing-box)（**GPL-3.0-or-later**，另附“不得以 sing-box 名义暗示关联”条款）：本仓库不分发其二进制，仅生成配置并调用用户自行下载的官方版本。
  - [MetaCubeX/meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat)（**GPL-3.0**）：域名路由快照**不打包在本仓库内**。`prepare.py` 首次运行时从**固定上游 commit** 下载 `meta.json` / `google.json` / `github.json` 并校验 sha256，缓存至 `network-split/vendor/meta-rules-dat/`（已被 `.gitignore` 忽略）。若下载失败，脚本会报错并打印**手动下载地址、目标路径与 sha256**，不会静默跳过或改动路由规则；按提示放置文件后重新运行即可。
- **第三方服务免责声明**：`Check-DualIp.ps1` 会按需调用 `ipqs.1ms.dog`、`ping0.cc`、`Cloudflare DoH (1.1.1.1)` 以及降级接口 `ip-api.com`（**明文 HTTP**）、`ipwho.is`、`api.ipquery.io`。这些服务与本项目无任何关联，会看到请求出口 IP（DoH 还会看到待解析域名），可能受限流、接口变动或不可用影响，返回结果仅供参考、不构成任何保证；它们失效**不影响分流核心功能**。
