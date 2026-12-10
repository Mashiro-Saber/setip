$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\setip.ps1"
$count = 0
function Assert-True($Condition, $Message) {
    if (!$Condition) { throw "未通过：$Message" }
    $script:count++
}
foreach ($file in Get-ChildItem -LiteralPath "$PSScriptRoot\..",$PSScriptRoot,"$PSScriptRoot\..\scripts" -Filter *.ps1 -File) {
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseFile($file.FullName,[ref]$null,[ref]$errors)
    Assert-True (!$errors) "$file $errors"
}
# 所有写操作均由此替身记录，不启动 netsh。
function Invoke-NetshStep($Label, $Tokens) {
    $script:log += ($Tokens -join ' ')
    if ($script:failAt -eq $script:log.Count) { throw '模拟失败' }
    $Label
}
function Get-NetIPAddress($PolicyStore) {
    foreach ($ip in '2001:db8::1','2001:db8::2') {
        [pscustomobject]@{ InterfaceIndex=7; AddressFamily='IPv6'; PrefixOrigin='Manual'; IPAddress=$ip }
    }
    [pscustomobject]@{ InterfaceIndex=8; AddressFamily='IPv6'; PrefixOrigin='Manual'; IPAddress='2001:db8::3' }
    [pscustomobject]@{ InterfaceIndex=7; AddressFamily='IPv6'; PrefixOrigin='WellKnown'; IPAddress='fe80::4' }
    [pscustomobject]@{ InterfaceIndex=7; AddressFamily='IPv4'; PrefixOrigin='Manual'; IPAddress='10.0.0.1' }
}
function Get-NetRoute($PolicyStore) {
    [pscustomobject]@{ InterfaceIndex=7; DestinationPrefix='::/0'; Protocol='NetMgmt'; NextHop='fe80::1' }
    [pscustomobject]@{ InterfaceIndex=7; DestinationPrefix='::/0'; Protocol='Icmp'; NextHop='fe80::2' }
    [pscustomobject]@{ InterfaceIndex=7; DestinationPrefix='2001:db8::/64'; Protocol='NetMgmt'; NextHop='fe80::3' }
}
function Test-Plan([string]$Command) {
    $script:log = @()
    $r = Read-SetIpRequest ($Command.Split(' '))
    $null = Set-AdapterConfig $r 7
}
Test-Plan '10.0.0.5/24 10.0.0.1 1.1.1.1 8.8.8.8'
Assert-True ($log[0] -eq 'ipv4 set address name=7 source=static address=10.0.0.5/24 gateway=10.0.0.1') 'IPv4'
Assert-True ($log[1] -like '*source=static address=1.1.1.1*' -and $log[2] -like '*address=8.8.8.8 index=2*') '双 DNS'
Test-Plan '10.0.0.5/32'
Assert-True ($log[0] -like '*gateway=none' -and $log[1] -like '*address=none*') '清空网关与 DNS'
Test-Plan '10.0.0.5/24 none 127.0.0.1'
Assert-True ($log[0] -like '*gateway=none' -and $log[1] -like '*address=127.0.0.1*') '跳过网关'
Test-Plan 'DHCP'
Assert-True (($log -join '|') -eq 'ipv4 set address name=7 source=dhcp|ipv4 set dnsservers name=7 source=dhcp') 'DHCP'
Test-Plan '2001:db8::9/64 fe80::5 2606:4700:4700::1111 2001:4860:4860::8888'
Assert-True ($log.Count -eq 8 -and $log[0] -like '*routerdiscovery=disabled*') 'IPv6 静态模式'
Assert-True ($log[1] -eq 'ipv6 delete route prefix=::/0 interface=7 nexthop=fe80::1') '仅手动默认路由'
Assert-True ($log[2] -like '*address=2001:db8::1' -and $log[3] -like '*address=2001:db8::2') '仅目标网卡手动地址且去重'
Assert-True ($log[4] -like '*address=2001:db8::9/64*' -and $log[5] -like '*nexthop=fe80::5*') 'IPv6 地址和网关'
Assert-True ($log[7] -like 'ipv6 add dnsservers*index=2*') 'IPv6 备选 DNS'
Test-Plan '2001:db8::9/128'
Assert-True ($log.Count -eq 6 -and $log[-1] -like '*address=none*') 'IPv6 留空'
Test-Plan 'dhcpv6'
Assert-True ($log.Count -eq 5 -and $log[3] -like '*routerdiscovery=enabled*' -and $log[4] -eq 'ipv6 set dnsservers name=7 source=dhcp') 'DHCPv6'
foreach ($bad in '10.1/8','10.0.0.256/24','10.0.0.3/','10.0.0.3/33','::/64','ff02::1/64','::1/128','2001:db8::9/129','dhcp x','dhcpv6 x','10.0.0.3/24 ::1','10.0.0.3/24 none 1.1.1.1 1.1.1.1','10.0.0.3/24 none 1.1.1.1 8.8.8.8 extra','2001:db8::9/64 none 8.8.8.8') {
    $caught = $false
    try { Test-Plan $bad } catch { $caught = $true }
    Assert-True ($caught -and !$log.Count) "拦截 $bad"
}
$failAt = 2
try { Test-Plan '10.0.0.5/24 none 1.1.1.1 8.8.8.8' } catch { $caught = $_.Exception.Message }
Assert-True ($caught -eq '模拟失败' -and $log.Count -eq 2) '失败即停'
function Read-Host {
    if ($script:answers.Count) { return $script:answers.Dequeue() }
    throw '意外要求输入'
}
$answers = [Collections.Queue]::new()
$cards = @([pscustomobject]@{Name='A'; InterfaceGuid='guid-a'; HardwareInterface=$true},[pscustomobject]@{Name='B'; InterfaceGuid='guid-b'})
$path = Join-Path ([IO.Path]::GetTempPath()) ("setip-test-" + [guid]::NewGuid() + '.txt')
try {
    $answers.Enqueue("M"); $answers.Enqueue("2")
    $choice = Select-SetIpAdapter $cards $path
    Assert-True ($choice.Name -eq 'B') '首次选择'
    # 无需再次输入
    $cards[1].Name = 'renamed'
    $choice = Select-SetIpAdapter $cards $path
    Assert-True ($choice.Name -eq 'renamed') '网卡改名后按 GUID 匹配'
    $answers.Enqueue("")
    $choice = Select-SetIpAdapter @($cards[0]) $path
    Assert-True ($choice.Name -eq 'A' -and [IO.File]::ReadAllText($path) -eq 'guid-b') '仅本次有效'
    $answers.Enqueue("")
    $choice = Select-SetIpAdapter $cards $path -Reset
    Assert-True ([IO.File]::ReadAllText($path) -eq 'guid-a') '重选默认网卡'
    $wifi = [pscustomobject]@{Name='VPN 蓝牙'; InterfaceGuid='wifi'; HardwareInterface=$true; MediaType='Native 802.11'; Status='Up'; ifIndex=17}
    $lan = [pscustomobject]@{Name='自定义 1'; InterfaceGuid='lan'; HardwareInterface=$true; MediaType='802.3'; Status='Disconnected'; ifIndex=7}
    $vpn = [pscustomobject]@{Name='隧道 [A]'; InterfaceGuid='vpn'; HardwareInterface=$true; InterfaceDescription='Example VPN'; Status='Up'}
    $bt = [pscustomobject]@{Name='Q'; InterfaceGuid='bt'; HardwareInterface=$true; NdisPhysicalMedium=10}
    $virtual = [pscustomobject]@{Name='123'; InterfaceGuid='virtual'; HardwareInterface=$true; Virtual=$true; Hidden=$true}
    $all = @($lan,$wifi,$vpn,$bt,$virtual,$cards[1])
    $recommended = @(Get-RecommendedAdapters $all)
    Assert-True (($recommended.InterfaceGuid -join ',') -eq 'wifi,lan') '按设备属性推荐，忽略网卡别名，已连接优先'
    $answers.Enqueue('')
    $choice = Select-SetIpAdapter $all $path -Reset
    Assert-True ($choice.InterfaceGuid -eq 'wifi') '回车推荐无线网卡'
    $answers.Enqueue('隧道 [A]')
    $choice = Select-SetIpAdapter $all $path -Reset
    Assert-True ($choice.InterfaceGuid -eq 'vpn') '直接输入 VPN 全名，方括号按字面匹配'
    $vpn.Name = '新名称'
    $choice = Select-SetIpAdapter $all $path
    Assert-True ($choice.Name -eq '新名称') '手动指定的 VPN 改名后仍可复用'
    $answers.Enqueue('m'); $answers.Enqueue(''); $answers.Enqueue('5')
    $choice = Select-SetIpAdapter $all $path -Reset
    Assert-True ($choice.InterfaceGuid -eq 'virtual' -and !$answers.Count) '全部列表不默认选中，手动指定隐藏虚拟网卡'
    $answers.Enqueue(''); $answers.Enqueue('=Q')
    $choice = Select-SetIpAdapter @($vpn,$bt) $path -Reset
    Assert-True ($choice.InterfaceGuid -eq 'bt' -and !$answers.Count) '无推荐时显式选择蓝牙，允许保留字名称'
    $answers.Enqueue('=123')
    $choice = Select-SetIpAdapter $all $path -Reset
    Assert-True ($choice.InterfaceGuid -eq 'virtual') '按纯数字网卡名选择'
    $answers.Enqueue('M'); $answers.Enqueue('3')
    $choice = Select-SetIpAdapter @($lan,$wifi,$vpn) $path
    Assert-True ($choice.InterfaceGuid -eq 'vpn' -and [IO.File]::ReadAllText($path) -eq 'virtual') '临时手动选择不覆盖默认值'
    $answers.Enqueue('Q')
    try { $null = Select-SetIpAdapter $all $path -Reset } catch { $caught = $_.Exception.Message }
    Assert-True ($caught -eq '操作已取消。' -and [IO.File]::ReadAllText($path) -eq 'virtual') '取消保留原默认值'
} finally { [IO.File]::Delete($path) }
$pool=@([pscustomobject]@{Name='USB A';ifIndex=7},[pscustomobject]@{Name='USB B';ifIndex=9})
Assert-True ((Find-SetIpAdapter $pool 'b b').ifIndex -eq 9) '唯一模糊匹配'
Assert-True ((Find-SetIpAdapter $pool '7').Name -eq 'USB A') '系统索引'
$err=$false
try { $null=Find-SetIpAdapter $pool 'USB' } catch { $err=$_.Exception.Message -match '不唯一' }
Assert-True $err '禁止不唯一的匹配'
Assert-True ((Read-SetIpRequest @('10.0.0.1')).Cidr -eq '10.0.0.1/24') 'IPv4 默认前缀'
Assert-True ((Read-SetIpRequest @('2001:db8::1')).Cidr -eq '2001:db8::1/64') 'IPv6 默认前缀'
Assert-True ((Read-SetIpRequest @('自动6')).Auto) '自动获取别名'
$opt=Read-SetIpCommand @('10.0.0.1','-Interface','USB A','--dry-run')
Assert-True ($opt.Key -eq 'USB A' -and $opt.DryRun -and $opt.Words.Count -eq 1) '临时网卡与预览'
Assert-True ((Read-SetIpCommand @('状态','-i','7')).Command -eq 'status') '中文状态命令'
Assert-True ((Read-SetIpCommand @('网卡','7')).Command -eq 'select') '选择网卡'
Assert-True ((Get-SetIpExitCode ([ComponentModel.Win32Exception]::new(1223))) -eq 130) 'UAC 取消'
$req=Read-SetIpRequest @('10.0.0.1','10.0.0.254','8.8.8.8')
$snap=@{Manual=@('10.0.0.1/24');Gateways=@('10.0.0.254');Auto=$false;Dns=@('8.8.8.8')}
Assert-True (@(Test-IpSnapshot $snap $req).Count -eq 0) '回读一致'
$snap.Dns=@(); $snap.Gateways=@(); $snap.Manual=@('10.0.0.1/16')
Assert-True (@(Test-IpSnapshot $snap $req).Count -eq 3) '检测前缀、网关、DNS 不符'
Write-Host "$count 项检查通过。未调用 netsh。"
