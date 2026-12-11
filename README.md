# setip — Windows 网卡配置与临时 DHCP 服务

在 CMD 或 PowerShell 中，一条命令设置 IPv4、IPv6、网关和 DNS。调试直连设备时，可以用 `dhcpsrv` 在选定的网卡上临时分配 IPv4 地址。

## 注：在编写中使用了 dsh & codex

```cmd
setip 192.168.10.2 192.168.10.1 192.168.10.1 -n
```

上面的 `-n` 只预览将要执行的命令。确认网卡与参数后，去掉 `-n` 即可执行。

## 文件说明

| 文件 | 用途 |
| --- | --- |
| `setip.cmd` | 修改或查询本机网络配置 |
| `dhcpsrv.cmd` | 启动临时 DHCPv4 服务或清理残留规则 |
| `setip-core.ps1` | 两个命令的全部运行逻辑，包括 IP 配置、报文编解码、租约与防火墙管理 |
| `install.cmd`、`uninstall.cmd`、`install.ps1` | 当前用户的安装与卸载 |

使用 Windows PowerShell 5.1、.NET Framework、netsh 和 Windows 自带的网络管理模块。无需安装第三方组件，不编译 C#，不注册系统服务，不启动防火墙守护进程。

## 安装与卸载

解压后在工具目录运行以下命令。默认安装到 `%LOCALAPPDATA%\Programs\setip`，也可指定独立目录。两种方式任选其一。

```cmd
.\install.cmd
.\install.cmd "D:\Tools\setip"
```

安装脚本将目标目录加入当前用户 PATH。完全退出并重新打开终端，输入 `setip help` 和 `dhcpsrv help`。若终端仍使用旧环境，注销再登录。旧版曾将工作目录加入 PATH 的用户，可运行 `where.exe setip` 检查是否有多个入口。

如果安装后原来的 CMD 仍提示找不到命令，可在该窗口执行 `set "PATH=%LOCALAPPDATA%\Programs\setip;%PATH%"` 立即使用。自定义安装时换成实际安装目录。PowerShell 若提示禁止执行旧版 `setip.ps1`，可先用 `setip.cmd help`，再从新版解压目录运行 `.\install.cmd` 升级。新版在两个终端中都通过 `setip.cmd` 启动。

**免安装使用**时保留解压目录，在其中运行 `.\setip.cmd` 和 `.\dhcpsrv.cmd`。仅需在不同机器间复制运行程序时，两个入口与 `setip-core.ps1` 放在同一目录即可。

卸载前先停止 DHCP 服务。可在安装目录运行 `.\uninstall.cmd`，或在解压目录指定目标。

```cmd
.\uninstall.cmd "D:\Tools\setip"
```

卸载会移除本次安装添加的 PATH 项及安装清单中内容未变的文件。如果检测到保存的数据，会询问是否一并删除。**回车保留，输入 `y` 删除**记住的默认网卡、DHCP 服务配置和本工具的租约记录。清理范围为当前配置目录（默认 `%LOCALAPPDATA%\setip`，可用 `SETIP_CONFIG_DIR` 指定）。已修改的程序文件和目录中的其他文件会保留。请勿删除安装目录下的 `.setip-install.json`。旧版原地安装没有清单，请手动移除原 PATH 项。

## setip 用法

```text
setip <IP>[/前缀] [网关] [首选DNS] [备选DNS] [-i 网卡] [-n]
setip dhcp [-i 网卡] [-n]
setip dhcpv6 [-i 网卡] [-n]
setip status [-i 网卡]
setip select [网卡名或 ifIndex]
setip help
```

| 命令或参数 | 中文别名 | 作用 |
| --- | --- | --- |
| `status`、`show` | 状态、查看 | 查看网卡、连接状态、双栈地址、网关与 DNS |
| `select`、`adapter`、`nic` | 网卡、选择 | 更改记住的默认网卡 |
| `dhcp`、`auto` | 自动、自动获取 | IPv4 地址、网关和 DNS 自动获取 |
| `dhcpv6`、`auto6`、`dhcp6` | 自动6、自动获取6 | 恢复 IPv6 路由器发现、自动配置和自动 DNS |
| `-i`、`-Interface`、`--interface` | -网卡 | 只对本次操作指定网卡 |
| `-n`、`--dry-run` | 预览 | 打印目标网卡的配置命令，包括将清理的手动地址和网关 |
| `help` | 帮助 | 查看简明用法 |

### 选择网卡

首次修改会列出实体网卡，优先推荐已连接的设备。回车接受推荐，按 `M` 查看全部网卡，按 `Q` 取消。网卡别名不参与硬件类型筛选。手动指定允许虚拟网卡、VPN、蓝牙等设备，能否配置取决于驱动。

交互菜单中的数字是列表序号。**直接跟在命令后的数字是系统 ifIndex**，可用 `Get-NetAdapter -IncludeHidden` 查看。名称优先精确匹配，再按字面查找唯一片段，多个结果时不会擅自选择。纯数字或与菜单键冲突的名称可加 `=` 前缀，如 `=123`。带空格的名称请用双引号。

```cmd
setip select
setip select 7
setip 网卡 "USB LAN"
setip status
setip 状态 -i WLAN
setip 192.168.10.2/24 -i "USB LAN" --dry-run
```

默认网卡按 GUID 记忆，改名后仍可匹配。原网卡缺失时，实际修改会要求临时选择，不覆盖原记录。状态查询和预览不会写入选择。未设置默认值时它们会使用推荐项，原默认网卡缺失时请显式加 `-i`。

### 修改地址

```cmd
setip 192.168.10.2
setip 10.0.0.50/16 10.0.0.1 223.5.5.5 119.29.29.29
setip 192.168.10.2 none 192.168.10.3
setip 192.168.10.2/24 none dhcp
setip 2001:db8::2/64 fe80::1 2606:4700:4700::1111
setip 2001:db8::2/64 fe80::1 dhcp
setip dhcp
setip 自动6 -i 7
```

- 不写前缀时 IPv4 使用 /24，IPv6 使用 /64。网关和 DNS 须与本次 IP 同版本。
- 静态模式会清空省略的网关和手动 DNS。跳过中间位置用 `none` 或 `无`。只提供首选 DNS 时移除旧备选。清空手动 DNS 后，Windows 可能仍显示此前通过网络获取的 DNS。
- 静态 IP 也可以搭配自动 DNS。在首选或备选 DNS 位置填写 `dhcp`，即可将该协议的 DNS 整体设为自动获取。两个 DNS 位置不能混用 `dhcp` 和手动服务器地址。实际可用的 DNS 取决于网络。
- 设置静态 IPv6 或运行 `dhcpv6` 会清理当前及持久存储中的手动 IPv6 地址和手动默认路由，包括其他工具配置的项目。
- 普通终端修改 IP 时弹出 UAC，提权后按 GUID 复查网卡，结果通过命名管道回显。命令立即执行，远程连接可能中断，失败时不会自动回滚。

### 修改结果

命令完成后打印网卡、模式、地址和前缀、默认网关、DNS、回读结果和耗时。静态模式核对地址、前缀、网关和 DNS 顺序，自动模式核对获取方式、手动地址、手动默认路由及静态 DNS 设置。回读不一致时最多尝试三次。耗时包含写入和回读，不包含等待 UAC 的时间。

```text
──────── 修改结果 ────────
  网卡    以太网  #7  Up
  IPV4  手动
  地址    192.168.10.2/24
  网关    —
  DNS     —
  结果    回读一致
  耗时    0.84 秒
```

网线拔出时也可以运行 `setip dhcp`。命令会清理目标网卡在持久配置和活动配置中的手动 IPv4 地址和手动默认网关，再启用自动获取。断线时可用 `setip status -i 7`（将 7 换为网卡索引）查看已保存的 IPv4 设置。如果 DHCP 已启用但仍有手动地址，会列出残留地址。清理成功后显示等待连接，接线后才向网络获取租约。

断线时设置静态 IPv4，部分驱动会在重新接线后才切换活动接口的 DHCP 模式。此时命令会核对持久存储中的地址、前缀、默认网关和手动 DNS，提示“活动模式待接线确认”。重新接线后用 `setip status` 查看实际结果。

## dhcpsrv 临时 DHCPv4 服务

**请用管理员终端，且只在获准管理、没有其他 DHCP 服务器的隔离网络启动。** 服务不会修改本机 IP、启用 NAT、共享上网或提供 DNS 解析。启动前请排除静态设备占用的地址，本工具不主动扫描地址池。

```text
dhcpsrv <网卡> [掩码] [网关] [起始IP] [结束IP] [租约] [选项=值 ...]
dhcpsrv
dhcpsrv cleanup
dhcpsrv help
```

网卡必须已有可用 IPv4。存在多个地址时按序号选择。没有地址时请先检查连接并用 `setip` 配置。支持完整名称、唯一名称片段或 ifIndex，与 `setip` 的默认网卡独立。

### 示例

假设实验网卡已配置 `192.168.10.2/24`。下面每行是一次独立启动，测试另一条命令前先输入 `stop`。

```cmd
dhcpsrv "以太网"
dhcpsrv 7 /24 none 50 99 1h30m
dhcpsrv "USB LAN" 255.255.255.0 192.168.10.1 192.168.10.100 192.168.10.150 8h dns=192.168.10.1 domain=lab.test
dhcpsrv 7 "6=192.168.10.3,192.168.10.4" "domain-search=lab.test,dev.test" 66=192.168.10.5 67=boot.img
dhcpsrv 7 3=192.168.10.1 lease=2d12h 43=hex:010203
dhcpsrv
```

| 参数 | 默认值和约束 |
| --- | --- |
| 掩码 | 沿用当前前缀，也接受 /24、24 或点分掩码 |
| 网关、DNS | 未指定就不下发。位置参数可用 `none` 跳过 |
| 地址池 | 默认取服务器地址同前三段的 .100–.200 与子网可用范围的交集。无交集时采用小子网可用主机范围。自动排除本机地址、网关、网络地址和广播地址 |
| 起止 IP | 支持完整地址，或只写与服务器同前三段的末段 |
| 租约 | 默认 1 小时。可写秒数或组合 s、m、h、d，如 90s、30m、1h30m、2d12h |
| 保存配置 | 带网卡启动时按本次参数和默认值生成，成功监听并添加规则后保存。无参数时复用已保存的网卡 GUID 和服务器地址 |

### DHCP 选项

选项用空格隔开，可直接跟在最后一个位置参数后。多值用半角逗号分隔，建议给整个多值选项加双引号。同一选项不能重复指定。

| 编号 | 名称或行为 |
| --- | --- |
| 1、3、51 | `mask`、`router` 或 `gateway`、`lease`，与对应位置参数共用配置 |
| 6、12、15、26 | `dns`、`hostname`、`domain`、`mtu` |
| 28 | 自动计算子网广播地址，可用 `broadcast` 指定 |
| 42、44、66、67 | `ntp`、`wins`、`tftp`、`bootfile` |
| 58、59 | 续租 T1 和重绑定 T2 自动取租期的 1/2 和 7/8，向下取整。租期少于 3 秒时省略 |
| 119 | `domain-search`，按域名标签编码，支持多个搜索域 |
| 252 | `wpad` |

其他编号可显式指定 `hex:`、`str:`、`ip:`、`u8:`、`u16:`、`u32:`。例如 `224=hex:0102ff`、`225=u16:1500`。未识别类型默认使用 UTF-8 文本。单项 1–255 字节，附加选项含广播及选项头合计不超过 268 字节。

### 日志、查询和释放租约

服务在原窗口打印时间、MAC、主机名、事务 ID、请求类型和分配结果。下列命令在**正在运行的 DHCP 窗口内**输入。

| 命令 | 作用 |
| --- | --- |
| `status`、`leases`、`租约` | 列出 IP、MAC、主机名、状态、剩余秒数 |
| `release 192.168.10.100` | 撤销租约，地址保留到原租期结束 |
| `释放 00-11-22-33-44-55` | 按 MAC 撤销唯一匹配的租约，支持冒号格式 |
| `release 192.168.10.100 force` | 立即回收活动或已保留的地址，中文可用 `释放 192.168.10.100 强制` |
| `help`、`帮助`、`?` | 显示运行时帮助 |
| `stop`、`exit`、`quit`、`q`、`关闭`、`停止` | 退出并清理规则 |

**服务器撤销租约无法让客户端立即停用 IP。** 仅在确认设备已经断开或放弃地址后使用 `force`，否则可能造成 IP 冲突。

服务优先按 Option 61 识别客户端，没有时按 MAC。OFFER 预留 60 秒（`offer`），正式租约为 `active`，主动撤销后为 `held`，收到匹配的 DECLINE 后隔离 10 分钟（`declined`）。除短期 OFFER 外，未过期记录可跨重启恢复。客户端没有发送主机名时显示 `-`。

### 防火墙和退出

服务独占 UDP 67，按入站网卡和客户端源端口 68 过滤。通过 .NET Socket 指定出站接口选项，向子网广播地址或续租客户端发送回复，实际源 IP 由 Windows 选择。仅服务直连 DHCPv4 客户端，不支持 DHCP 中继或 DHCPv6 服务器。

程序在同一进程内创建和撤销入站、出站放行规则，限定网卡、程序、UDP 67/68 和本次会话。输入 `stop` 或按 Ctrl+C 时通过 `finally` 清理。直接关闭终端、强制终止或断电可能跳过清理。下次启动会检查残留，也可在管理员终端手动执行以下任一命令。

```cmd
dhcpsrv cleanup
dhcpsrv 清理
```

清理只处理本工具规则组中符合会话命名格式、且原 PowerShell 进程已退出的规则。服务会定期检查网卡和服务器地址，断开或地址变更时停止。

## 配置目录和退出码

默认目录为 `%LOCALAPPDATA%\setip`，其中 `adapter.txt` 保存网卡 GUID，`dhcpsrv\config.json` 保存服务参数，`dhcpsrv\leases-<GUID>.txt` 保存各网卡租约。可用环境变量改变目录，两个入口读取同一变量。

```cmd
set "SETIP_CONFIG_DIR=D:\Network Profiles\lab"
```

```powershell
$env:SETIP_CONFIG_DIR = 'D:\Network Profiles\lab'
```

退出码 `0` 表示成功，`1` 表示参数、权限、执行或回读失败，`130` 表示取消 UAC 提权。

## 常见问题

**命令执行后没有网络怎么办？** 用 `setip status -i 7` 对照实际地址、网关和 DNS。断线、地址冲突或配置尚未生效都可能导致回读未确认。按需用 `setip dhcp -i 7` 恢复自动获取。

**无法绑定 UDP 67 怎么办？** 检查移动热点、ICS 或其他 DHCP 进程。不要在同一广播域同时运行多个未经协调的 DHCP 服务。

**什么时候使用无参数启动？** 仅在服务器地址和网卡未变时使用。若配置已失效，重新指定网卡和参数即可。不要在客户端仍使用租约时删除记录文件。

## 源码测试和打包

源码包额外提供 `tests/` 与 `scripts/`。在项目根目录执行以下命令。测试使用模拟网卡和防火墙，安装测试使用临时目录和 `-NoPath`。可给 DHCP 测试追加 `-Loopback`，使用本机随机高端口检查 UDP。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-SetIp.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-DhcpSrv.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Firewall.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Install.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\New-Packages.ps1
```

`dist/` 中的 `setip-release.zip` 用于直接分发，`setip-github.zip` 包含完整源码和测试，`SHA256SUMS.txt` 提供两个文件的校验值。

## 许可证

本项目采用 GNU 通用公共许可证第 3 版（GPLv3）。完整条款见 [LICENSE](LICENSE)。
