**简体中文** | [English](README.md) | [Русский](README_RU.md)

# WireGuard-KSU

在 Android 设备上使用内核级 WireGuard VPN，通过 KernelSU/APatch 内建 WebUI 管理。

## v1.2.0 升级注意：命令挂载默认关闭

**从没有保存过挂载选项的旧版升级后，命令挂载会默认关闭，并在重启后生效。**
届时终端中的 `wg`、`wgksu` 短命令可能不再可用；隧道、WebUI、开机自启和已有配置不受此项改变影响。

| 安装或升级前的状态 | 安装后的挂载设置 |
| --- | --- |
| 首次安装 | 关闭 |
| 旧版没有保存过挂载选项 | 关闭，即使旧版曾自动挂载命令 |
| 已保存过挂载选项 | 保留原来的开启或关闭选择 |

关闭挂载后，在 Root shell 中使用 `/data/adb/wireguard/wgksu` 和
`/data/adb/wireguard/wg` 的完整路径。自行编写的脚本也需要更新命令路径。
需要恢复短命令时，可在 WebUI 中开启 **Shell Command Mount**，然后重启设备；
KernelSU 下需要可用的挂载元模块。详见[可选的 Shell 命令挂载](#可选的-shell-命令挂载)。

## 特点

- **内核态 WireGuard**：利用 Linux 5.6+ 内核内置的 WireGuard 模块，性能最优、最省电
- **内核处理隧道流量**：无需用户态 VPN 转发守护进程；后台脚本定期维护 Endpoint 路由和 DNS
- **多接口支持**：可同时运行 wg0、wg1 等多个隧道
- **WebUI 管理**：在 KernelSU/APatch Manager 中直接管理
- **兼容三大框架**：Magisk、KernelSU、APatch

## 功能

- 命令行管理（start/stop/restart/status/enable/disable/genkey/mount）
- KernelSU/APatch WebUI 管理界面
  - 多接口标签切换，支持新建和删除接口
  - 新建接口时自动生成密钥对
  - 接口状态（IP、端口、公钥）
  - Peer 列表（endpoint、最后握手、收发流量、Allowed IPs）
  - 配置文件在线编辑，保存并重启
  - 密钥对生成工具
  - 开机自启动开关
  - 可选的 Shell 命令挂载开关（默认关闭）
  - 运行日志查看（正常启动、路由维护、警告及错误）
- 首次安装自动生成密钥对和配置模板
- 支持标准 wg-quick 配置格式中的常用字段
- 开机自动启动所有配置的接口
- KSU 模块列表显示运行状态和 IP
- 安装提示、KSU 模块描述和 `wgksu` 命令行状态信息根据系统语言显示（支持简体中文、英语和俄语，其他语言回退到英语）
- Endpoint 自动钉扎到底层物理网络，避免外层 WireGuard UDP 流量被其他 VPN/TUN 路由接管
- 网络重建后自动修复 Endpoint 路由，改善 Wi-Fi/移动网络切换后的恢复速度
- 可选 Auto-Tunnel，按 Wi-Fi 名称或当前上网的 SIM 自动启停隧道
- 可按隧道开启严格 DNS，以及与热点/USB 设备共享（均默认关闭）
- 可选 Stay Awake 模式，在息屏时保持 WireGuard 可达（会增加耗电）

## 前提条件

内核需要支持 WireGuard（`CONFIG_WIREGUARD=y`）。安装时会自动检测。

大多数运行 KernelSU 的内核（Linux 5.6+）都已内置支持。

默认不需要安装 MMRS、meta-overlayfs 等元模块，WireGuard 和 WebUI 可以直接运行。
KernelSU 下只有需要将命令挂载到 `/system/bin` 时才需要提供挂载功能的元模块。

Endpoint 路由锁需要支持文件描述符模式的 `flock`。模块优先使用
Magisk/KernelSU/APatch 的 BusyBox applet，也会自动尝试系统提供的兼容实现；
如果两者都不可用，接口启动会明确失败，而不会在未钉扎 Endpoint 路由的情况下继续。

## 安装

1. 从 [Releases](../../releases) 下载 zip
2. 在 Magisk/KSU/APatch Manager 中刷入
3. 首次安装会自动生成密钥对和 `wg0.conf` 模板，安装日志中会显示公钥
4. 编辑 `/data/adb/wireguard/wg0.conf`，填入服务器信息（或在 WebUI 中编辑）
5. 重启设备，使安装或升级生效；已开启开机自启的接口会自动启动

也可以在 WebUI 中点击 "＋" 新建接口，会自动生成密钥对并进入编辑模式。

## 管理

以下命令在 Root shell 中执行（先运行 `su`）。完整路径在开启或关闭命令挂载时均可用：

```sh
/data/adb/wireguard/wgksu start              # 启动所有接口
/data/adb/wireguard/wgksu stop               # 停止所有接口
/data/adb/wireguard/wgksu restart            # 重启所有接口
/data/adb/wireguard/wgksu start wg0          # 启动指定接口
/data/adb/wireguard/wgksu stop wg0           # 停止指定接口
/data/adb/wireguard/wgksu status             # 查看所有接口状态
/data/adb/wireguard/wgksu enable             # 开启开机自启
/data/adb/wireguard/wgksu disable            # 关闭开机自启
/data/adb/wireguard/wgksu stay-awake enable wg0   # 让 wg0 运行时持有 wakelock 并启用 Wi-Fi hi-perf
/data/adb/wireguard/wgksu stay-awake disable wg0  # 关闭 wg0 的 Stay Awake
/data/adb/wireguard/wgksu strict-dns enable wg0   # 让整台设备使用 wg0 的 DNS =（见“严格 DNS”）
/data/adb/wireguard/wgksu share-tether enable wg0 # 允许热点/USB 设备使用 wg0（见“共享”）
/data/adb/wireguard/wgksu auto-tunnel-resume wg0  # 手动停止后恢复 Auto-Tunnel
/data/adb/wireguard/wgksu dns-status         # 查看由哪个隧道管理 DNS
/data/adb/wireguard/wgksu genkey             # 生成新的密钥对
```

KernelSU/APatch 用户可在 Manager 中打开模块 WebUI 进行管理。

### 可选的 Shell 命令挂载

WebUI 的 **Shell Command Mount** 开关控制是否将 `wg` 和 `wgksu` 挂载到
`/system/bin`，方便在终端中直接输入命令。默认关闭；关闭后，隧道、WebUI、
开机自启、路由修复、DNS 重解析和 Stay Awake 仍然可用。

切换后需要重启设备才会改变挂载状态。该设置对整个模块生效，并会在升级时保留。
如果另外在 MMRS 中禁用了该模块的挂载，仍需要在那里允许挂载才能使用系统路径中的命令。

KernelSU 下只有检测到已启用、未标记移除且提供 `metamount.sh` 的元模块时才能开启挂载，
否则 WebUI 开关会禁用并说明原因，CLI 也会拒绝开启。Magisk/APatch 使用其内置挂载功能。
已有选择保存在 `/data/adb/wireguard/mount_enabled` 中（`1` 开启、`0` 关闭）。
`mount status` 显示的是保存的下次启动设置，不代表当前已完成挂载；`mount supported`
只表示检测到了挂载支持，也不代表该模块一定已被 MMRS 允许挂载。

关闭挂载后，终端中使用完整路径：

```sh
/data/adb/wireguard/wgksu start
/data/adb/wireguard/wg show
/data/adb/wireguard/wgksu mount disable  # 保存为不挂载，重启生效
/data/adb/wireguard/wgksu mount enable   # 保存为挂载，重启生效
/data/adb/wireguard/wgksu mount status   # 下次启动的设置：1 开启，0 关闭
/data/adb/wireguard/wgksu mount supported # 当前是否支持挂载：1 支持，0 不支持
```

模块内部始终调用 `/data/adb/wireguard/` 中的工具，不依赖系统命令路径。

### 状态栏通知与网络切换

通知会独立检查网络和接口状态。“当前网络”显示 Android 检测到的底层网络，
“已连接”表示隧道接口已启动；实际转发是否恢复，需要结合隧道内资源的访问结果判断。

状态通知默认关闭。`/data/adb/wireguard/wgksu notification enable` 会安装一个小型配套应用
（`io.github.pengdingkang.wgstatus`）并开启通知；如果应用安装失败，通知保持关闭。
`notification disable` 会关闭通知并卸载该应用，`notification status` 可查看设置。
同时需要允许 Android 的通知权限。重启后，首次解锁主用户时会恢复通知。

锁屏上只显示隧道是否已连接，不显示地址、DNS 服务器和网络名称。Android 12 及以上版本中，
使用通知按钮需要先解锁设备。点按“停止”只会暂停当时正在运行的隧道的 Auto-Tunnel。

通知按钮依赖 BusyBox 或 Android 的 `inotifyd`。缺少它时无法开启通知；升级前已开启通知的设备只显示状态。

切换 Wi-Fi/移动数据后，可在 Root shell 中检查：

```sh
/data/adb/wireguard/wgksu net-info          # 当前网络类型、SSID 和 SIM 信息
/data/adb/wireguard/wg show wg0 transfer   # 每个 Peer 的累计接收、发送字节数
```

将 `wg0` 替换为实际接口名。在访问应走隧道的资源前后分别查看 `transfer`，
结合资源是否可达、接收计数是否增长判断流量是否已恢复。要核对 Endpoint 的出口，
例如 Peer 的当前 IPv4 Endpoint 为 `198.51.100.10:51820`，可用
`ip -4 route show table main 198.51.100.10/32` 查看对应路由的 `dev`。
`/data/adb/wireguard/wgksu notification sync` 仅重新读取状态并刷新通知。

### WebUI 隐私遮罩

默认遮罩配置预览和日志里的密钥、Wi-Fi 名称、域名及公网 IP 的部分字段。临时显示 30 秒只影响当前区域，
设置中的遮罩开关会保存在本机。编辑器和磁盘文件仍使用明文。内网地址、端口及部分自由文本仍然可见，
分享截图或日志前请先检查。

### 日志

WebUI 的 **Runtime Log** 显示所有接口共享的运行日志，包含开机启动、路由维护、
警告和错误。`wg0 up` 表示接口已启动成功，不是错误；日志为空时显示 **No log entries**。
界面显示最近 100 行，清空操作会清除该文件中所有接口的运行日志。

为保留已有记录及兼容运行中的脚本，文件路径仍为 `/data/adb/wireguard/error.log`。
开机启动会将命令的标准输出和标准错误追加到这里；手动执行命令时，输出仍显示在调用
终端或 WebUI 中，只有命令显式记录的内容会写入运行日志。

DNS Endpoint 地址变化单独记录在 `/data/adb/wireguard/reresolve.log`，
在 **DNS Re-resolve → Re-resolve Log** 中查看；相关的路由维护和失败信息仍写入运行日志。

## 配置

配置文件位于 `/data/adb/wireguard/`，标准 WireGuard 配置格式：

```ini
[Interface]
PrivateKey = YOUR_PRIVATE_KEY
Address = 10.0.0.2/24
DNS = 10.0.0.1
MTU = 1420

[Peer]
PublicKey = SERVER_PUBLIC_KEY
Endpoint = server.example.com:51820
AllowedIPs = 10.0.0.0/24
PersistentKeepalive = 25
```

只有为该隧道开启了[严格 DNS](#严格-dns)，`DNS =` 才会生效，否则会被忽略。开启后，DNS 服务器必须
包含在 Peer 的 `AllowedIPs` 内：上例只路由 `10.0.0.0/24`，若要使用 `1.1.1.1`，需要另外添加
`1.1.1.1/32`。

支持多个配置文件（`wg0.conf`、`wg1.conf` 等），每个文件对应一个接口。
接口名 `conf`、`log`，以及以 `.conf` 或 `.ssids` 结尾的名称为保留名称，不能使用。

支持 `Address`、`DNS`、`MTU` 及 `wg setconf` 使用的常见 WireGuard 字段。
不执行 wg-quick 的 `PreUp`、`PostUp`、`PreDown`、`PostDown` 钩子，也不实现
`Table`、`SaveConfig` 选项；不要依赖这些选项完成额外的网络设置。

如果 `AllowedIPs` 中的网段与手机当前连接的局域网相同（例如都是 `192.168.1.0/24`），
模块会将隧道路由的 metric 设为 2000，优先使用本地路由。断开局域网后，隧道路由自动接管。
编辑 `Address` 后需重启隧道才能生效。

### 严格 DNS

严格 DNS 按隧道设置，**默认关闭**，此时 `DNS =` 会被忽略。可在 WebUI 中开启，或运行
`wgksu strict-dns enable wg0`，在隧道下次启动时生效。

开启了严格 DNS 的隧道运行期间，会影响**整台设备**，分流隧道也一样：

- 所有物理网络都改用该隧道的 DNS 服务器，不再使用运营商或路由器的 DNS。
- 发往其他服务器的 TCP/UDP 53 会被重定向到隧道的 DNS；内核在该地址族没有 NAT 时则直接拒绝。
  TCP/UDP 853（DoT/DoQ）会被拒绝。只配置了 IPv4 服务器时，通过 IPv6 发出的 DNS 查询会被拒绝，
  反之亦然。AAAA 解析结果不受影响。
- 只有 Android 私人 DNS 设为指定主机名时才会将其关闭，“自动”模式保持不变。
- 防火墙规则豁免本机回环、组播和名称以 `tun` 开头的接口。并非所有 VPN 都使用这类接口名。
  即使接口名是 `tun0`，当系统解析器变更或隧道 DNS 不可达时，其他 VPN 应用的 DNS 仍可能失效。

要求：最多 4 个服务器；隧道有相同地址族的 `Address`；服务器包含在 `AllowedIPs` 内；Peer 的
Endpoint 不使用 UDP 53 或 853 端口。`DNS =` 中的域名属于搜索域，会被忽略并记录警告。设置失败时
隧道不会启动，原因见日志。同时运行多个此类隧道时，由文件名排序最靠前的一个管理 DNS。

最后一个此类隧道停止后，会恢复原来的 DNS 服务器、搜索域和私人 DNS。应用自带的 HTTPS DNS
（443 端口）不受控制，需要在应用中关闭。域名 Endpoint 的首次解析发生在隧道建立之前，会使用物理网络。

### 与热点和 USB 设备共享

默认情况下，通过 Wi-Fi 热点、USB 或蓝牙共享连接的设备不能使用隧道。可在 WebUI 中按隧道开启，或运行
`wgksu share-tether enable wg0`，立即生效。**开启后，这些设备能以手机的身份访问该隧道可达的所有网络。**
如果隧道通往内部网络，而热点会分享给他人，请不要开启。

| 隧道 | 客户端 IPv4 | 客户端 IPv6 |
| --- | --- | --- |
| 有 IPv4 默认路由（`0.0.0.0/0`） | 只走隧道 | 阻止 |
| 只有 IPv6 默认路由（`::/0`） | 隧道内的网络走隧道，其余直连 | 阻止 |
| 分流隧道 | 隧道内的网络走隧道，其余直连 | 不变 |

客户端始终不能通过隧道使用 IPv6，因此在 IPv6 会绕过全局隧道时将其阻止。手机自身的 IPv6 不受影响，
客户端仍可能拿到 IPv6 地址或 AAAA 记录。新开启的热点通常在约 10 秒内生效，最迟约一分钟，
在此之前客户端使用普通网络。

共享的隧道运行期间会关闭网络共享硬件加速（它会绕过防火墙），之后恢复。部分设备的 eBPF 共享加速仍可能
绕过规则，这一点尚未在真机上测试。

检查方法：

1. 在客户端运行 `curl -4 --max-time 10 https://api64.ipify.org`，比较隧道运行和停止时的出口 IP。
   全局隧道运行时，将 `-4` 改为 `-6` 应无法连接。不要用手机自己的请求代替客户端测试。
2. 停止隧道时保持热点或 USB 连接。旧的 TCP 连接可能断开，请用新连接验证。
3. 如果仍不通，分别测试 IP 地址和域名，以区分路由问题和 DNS 问题；再在手机的 Root shell 中运行
   `sh /data/adb/wireguard/tether-check.sh`。报告不包含地址、密钥和网络名称，也不发送探测包。
4. 如果客户端的 IPv6 仍可用，请先排除客户端自带的移动网络、其他网卡或 VPN。

### Auto-Tunnel

Auto-Tunnel 会在网络变化时自动启停隧道，可在 WebUI 的“自动”页面按隧道设置，通常约 10 秒内生效。

| 网络 | 规则 |
| --- | --- |
| Wi-Fi | 不控制、始终启动、始终停止、排除（在列表中的网络停止，其他网络启动）、包含（在列表中的网络启动，其他网络停止） |
| SIM 1 / SIM 2 | 使用该卡的移动数据时启动、停止或不控制 |

Android 隐藏 Wi-Fi 名称时，“排除”和“包含”不执行任何操作。手动停止隧道会暂停它的规则，直到手动启动或
选择“恢复自动启停”（`wgksu auto-tunnel-resume wg0`）。规则要求停止的网络中，手动启动会被拒绝。

规则保存在 `/data/adb/wireguard/autotunnel.wg0`，Wi-Fi 名称保存在 `autotunnel.wg0.ssids`，每行一个：

```sh
AUTOTUNNEL_ENABLED=1
WIFI_MODE=exclude   # ignore、always_on、always_off、exclude 或 include
MOBILE_SIM1=on      # on、off 或 ignore
MOBILE_SIM2=ignore
```

### 禁用或卸载模块

隧道运行期间，严格 DNS 和共享可能修改两项 Android 设置：私人 DNS 和网络共享硬件加速。
**禁用模块前请先停止所有隧道。** 模块被禁用后不会运行，重新启用之前无法恢复这些设置。卸载后，
会在下次开机后不久恢复这些设置并移除配套应用。`/data/adb/wireguard/` 中的配置会保留。

### Endpoint 路由钉扎

模块启动接口时会等待可用的物理网络和 DNS，然后为 Peer `Endpoint` 添加更具体的 host route，让 WireGuard 外层 UDP 流量走物理网络（优先 `wlan`，其次 `eth`，再其次移动网络），避免设备上同时存在其他 Android VPN/TUN 时把 WireGuard endpoint 套进另一个隧道。

如果网络在息屏、Wi-Fi 开关、移动网络切换等场景中被系统重建，模块会对运行中的接口定期检查当前 peer endpoint 的底层路由，并在路由丢失或指向错误设备时重新钉扎。该轻量检查在隧道运行时每 10 至 30 秒一次，不做 DNS 查询。

对于域名 Endpoint，模块仍会通过 DNS re-resolve 循环处理域名解析结果变化。该循环默认间隔为 120 秒，可在 WebUI 的 DNS re-resolve 设置中调低；更短间隔会增加息屏唤醒和 DNS 查询频率。

### 息屏保持可达

内核态 WireGuard 没有 Android `VpnService` 前台服务。部分设备会在息屏后让 Wi-Fi/CPU 进入低功耗，导致外部无法主动连接隧道地址，即使 `PersistentKeepalive` 已配置也可能立即不可达。

需要息屏仍可从外部连入时，可为接口开启 Stay Awake：

```sh
/data/adb/wireguard/wgksu stay-awake enable wg0
```

开启后，如果对应接口正在运行会立即生效；如果接口尚未运行，则下次启动该接口时生效。模块会写入 `/sys/power/wake_lock` 并执行 `cmd wifi force-hi-perf-mode enabled`。停止接口或关闭 Stay Awake 后会释放 wakelock，并关闭模块启用过的 Wi-Fi hi-perf。

`cmd wifi force-hi-perf-mode` 需要 Android 10+。Android 9 上该命令可能不可用，此时会记录失败日志，但 wakelock 仍会尝试生效。

该模式会阻止设备正常深睡，明显增加耗电。建议只在开发、远程维护或固定供电设备上开启。

### 生成密钥对

在手机的 Root shell 中可直接运行：

```sh
/data/adb/wireguard/wgksu genkey
```

在任意有 `wg` 工具的设备上：

```bash
wg genkey | tee privatekey | wg pubkey > publickey
```

## 兼容性

- Magisk ≥ v20.4
- KernelSU ≥ 0.6.7
- APatch
- Android ≥ 9 (API 28)
- 内核需要 `CONFIG_WIREGUARD=y`（Linux 5.6+）
- arm64 设备

## 发布与更新元数据

准备新版本时更新模块版本和更新日志。如果升级 wireguard-tools，同步更新 `CORE_VERSION`。
发布工作流负责维护 `update.json`，该文件指向最近一次通过验证的稳定版。

工作流先构建并检查 ZIP，再创建 GitHub Release 并上传 ZIP。它通过公开链接验证下载的 ZIP 大小和
SHA-256，从包内 `module.prop` 生成元数据，最后更新默认分支的 `update.json`。更新日志链接指向发布标签。

只有通过验证的稳定版可以更新元数据。工作流单独检出最新的默认分支，并在遇到并发提交时重试，保留已公布的较新版本。
发布工作流按仓库串行执行。首次稳定版通过验证后会按需创建 `update.json`。

## License

本项目（模块脚本、WebUI）采用 [MIT License](LICENSE)。

`wg` 工具由 CI 从 [wireguard-tools](https://git.zx2c4.com/wireguard-tools) 编译，受 [GPL-2.0](https://git.zx2c4.com/wireguard-tools/about/) 约束。
该工具静态链接 glibc，版本和 LGPL-2.1 许可证全文见安装包内的 `third-party-notices.txt`。
