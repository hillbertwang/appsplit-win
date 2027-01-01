# 双网卡实时流量悬浮窗（TrafficWidget）

面向双网卡按应用分流环境（`appsplit-win` / `AppSplit`）的独立轻量 C# WPF 桌面悬浮窗。用于替代在虚拟网卡分流模式下只能显示 `sing-box` 聚合流量的传统流量悬浮窗，**不安装驱动、不提权、不修改系统服务，与现有 100 MB 热点哨兵完全共存**。

## 1. 快速入口

- **构建并运行全部单测（0 外部 NuGet 依赖，.NET 10 Windows Desktop）**：
  ```powershell
  pwsh -NoProfile -File .\Build-TrafficWidget.ps1
  ```
- **双击启动（构建完成后）**：`.\Start-TrafficWidget.cmd`
- **PowerShell 启动（兼容 `pwsh 7+` 与 Windows PowerShell 5.1）**：
  ```powershell
  pwsh -NoProfile -File .\Start-TrafficWidget.ps1
  # 使用无隐私模拟数据预览界面：
  pwsh -NoProfile -File .\Start-TrafficWidget.ps1 -Preview
  ```

## 2. 功能与操作说明

- **精简表格置顶悬浮条（Windows 原生网络图标 + 橙/绿上下行配色）**：
  - 顶行两列分别使用 Windows 原生 **以太网图标（有线）** 与 **Wi-Fi 图标（热点）** 及在线状态点。
  - 中行为 **上传行**（橙色 `↑` 箭头 `#F59E00`），底行为 **下载行**（绿色 `↓` 箭头 `#6AB818`），自动切换 `B/s`–`GB/s`。
- **贴边自动隐藏**：
  - 拖动悬浮条贴近屏幕 **左 / 右 / 上边缘** 松手后自动吸附；鼠标离开约 0.5 秒后平滑缩进屏幕边缘，仅保留 6px 亮色露边提示条；鼠标滑向边缘即可瞬间平滑滑出（默认开启，右键悬浮条或托盘菜单可随时开关；多屏共享内边不会误隐藏）。
- **悬停展开双出口应用排行**：
  - 鼠标悬停在悬浮条上约 0.2 秒自动展开详情面板，移开后约 0.3 秒平滑收起；双击悬浮条或点击「固定展开」可锁定面板。
  - 左右双栏同时展示 **有线以太网** 与 **手机热点 WLAN** 两侧的应用下载/上传实时排行、图标、名称和活跃连接数；同一应用（如 `chrome.exe`）可同时出现在两侧。
  - **按需查看连接域名（不落盘）**：点击任意应用条目即可在原地展开其当前连接的域名/目标端口、出口标签与连接速度；仅在内存中按需显示，绝不写入磁盘。
- **高 DPI 托盘菜单与防丢窗**：
  - 系统托盘右键菜单采用抗锯齿矢量勾选开关（`固定展开面板`、`窗口置顶`、`贴边自动隐藏`、`全屏自动隐藏`），在 Per-Monitor V2 高 DPI 屏幕下清晰居中对齐。
  - 启动、显示器增减或 DPI 变化时自动将窗口坐标钳制到有效工作区内，防止多屏/拔屏丢窗。
- **100 MB 热点哨兵只读状态条**：
  - 面板顶部实时核对 `network-split\state\wifi-guard-status.json`、进程存活与 `wifi-guard.lock` 锁状态，真实展示哨兵运行状态，不重复弹窗告警，也不修改或重启既有哨兵。

## 3. 明确退出方式

任选以下任意一种方式即可立即保存今日/历史累计并完全退出（无后台残留进程）：
1. 右键悬浮条 -> **退出悬浮窗**
2. 右键系统托盘图标 -> **退出悬浮窗**
3. 展开详情面板右上角 -> 点击红色 **退出** 按钮

## 4. 统计口径与隐私边界

1. **双物理网卡计数（今日与日/月历史汇总）**：
   - 独立读取有线以太网与 WLAN 两张物理网卡的 64 位收发计数按真实时间间隔差分，自动排除 `AppSplit (sing-tun)`、`Wintun`、`VMware/VMnet`、`WSL/vEthernet`、`TAP`、`Bluetooth` 等虚拟网卡。
   - 首次启用仅建立基线；离线/休眠缺口（> 15 秒）或网卡计数器归零时自动重建基线，不产生负数或跳变尖峰。
   - `data\history.json` 仅保存按日聚合的双网卡字节总量及异常计数，不包含任何域名、URL 或应用访问记录。
2. **应用分出口速率与兜底反查**：
   - 通过本机回环只读请求 `network-split\split.json` 中配置的 `/connections` 接口，按连接 ID 与真实时间差分并按「规范完整路径 + 出口」聚合；偶发漏标路径时通过本机 TCP/UDP 连接表免提权兜底反查补全。
   - 控制接口凭据仅保存在进程内存中，强制校验回环地址（`127.0.0.1` / `localhost` / `::1`），禁用重定向与代理外发，绝不落盘或打印。

## 5. 开机自启与卸载

支持免管理员用户级登录自启（仅写入当前用户启动文件夹，不改注册表或系统服务）：

```powershell
# 安装登录自启与桌面快捷方式，并立即启动
pwsh -NoProfile -File .\Configure-TrafficWidget.ps1 -Action Install -IncludeDesktopShortcut
pwsh -NoProfile -File .\Configure-TrafficWidget.ps1 -Action Start

# 查看状态
pwsh -NoProfile -File .\Configure-TrafficWidget.ps1 -Action Status

# 取消开机自启并停止
pwsh -NoProfile -File .\Configure-TrafficWidget.ps1 -Action Remove
```
