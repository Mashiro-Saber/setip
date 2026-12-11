param([switch]$Loopback)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\setip-core.ps1"
$count=0
function Assert-Dhcp($condition,$message) {
    if (!$condition) { throw "未通过：$message" }
    $script:count++
}
function Get-NetAdapter([switch]$IncludeHidden) {
    [pscustomobject]@{Name=$script:aliasName; InterfaceGuid='00000000-0000-0000-0000-000000000007'; ifIndex=7}
}
function Get-NetIPAddress($AddressFamily) {
    foreach ($address in $script:addresses) {
        [pscustomobject]@{InterfaceIndex=7; AddressState='Preferred'; IPAddress=$address; PrefixLength=24}
    }
}
function Read-Host { '2' }
function New-Packet([byte]$Type,[byte]$Mac,[string]$Target,[string]$ServerId,[string]$Current) {
    [byte[]]$b=New-Object byte[] 240
    $b[0]=1; $b[1]=1; $b[2]=6; $b[4]=123; $b[33]=$Mac
    if ($Current) { (Get-WireBytes (Get-IpNumber $Current)).CopyTo($b,12) }
    $b[236]=99; $b[237]=130; $b[238]=83; $b[239]=99
    $b+=53,1,$Type
    if ($Target) { $b+=50,4; $b+=(Get-WireBytes (Get-IpNumber $Target)) }
    if ($ServerId) { $b+=54,4; $b+=(Get-WireBytes (Get-IpNumber $ServerId)) }
    $b+=255
    return ,$b
}
function Send-TestPacket([byte[]]$Data,[long]$Time=100) { (Invoke-DhcpPacket $script:engine $Data $Time) }
function Read-Option([byte[]]$Packet,[int]$Code) {
    for ($i=240;$i -lt $Packet.Length -and $Packet[$i] -ne 255;) {
        $n=$Packet[$i+1]
        if ($Packet[$i] -eq $Code) { return ,([byte[]]$Packet[($i+2)..($i+1+$n)]) }
        $i+=2+$n
    }
}
$folder=Join-Path ([IO.Path]::GetTempPath()) ("setip-dhcp-test-"+[guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($folder)
$cfg=Join-Path $folder 'config.json'
$db=Join-Path $folder 'leases.txt'
try {
    $aliasName='USB LAN'
    $addresses=@('192.168.10.1')
    $noConfig=$false
    try { Get-DhcpSettings @() $cfg } catch { $noConfig=$true }
    Assert-Dhcp $noConfig '首次运行需要网卡'
    $x=Get-DhcpSettings @('USB LAN') $cfg
    Assert-Dhcp ($x.Config.First -eq '192.168.10.100' -and $x.Config.Last -eq '192.168.10.200' -and !$x.Scope.Gateway -and $x.Scope.Seconds -eq 3600) '默认参数'
    $options=@('hostname=bench','ntp=192.0.2.1','wins=192.0.2.2','tftp=boot.test','bootfile=boot.img','wpad=http://lab.test/pac','broadcast=192.168.10.255','224=hex:01-02','225=u16:1500','226=u8:255','227=u32:65536','228=ip:192.0.2.2','229=str:OK')
    $optConfig=Get-DhcpSettings (@('7')+$options) $cfg
    $answer=Invoke-DhcpPacket (New-LeaseBook $optConfig.Scope '' 100) (New-Packet 1 1) 100
    foreach ($pair in @(@(12,'bench'),@(66,'boot.test'),@(67,'boot.img'),@(252,'http://lab.test/pac'),@(229,'OK'))) {
        Assert-Dhcp ([Text.Encoding]::ASCII.GetString((Read-Option $answer.Packet $pair[0])) -ceq $pair[1]) "文本选项 $($pair[0])"
    }
    foreach ($pair in @(@(42,'192.0.2.1'),@(44,'192.0.2.2'),@(28,'192.168.10.255'),@(224,'1.2'),@(225,'5.220'),@(226,'255'),@(227,'0.1.0.0'),@(228,'192.0.2.2'))) {
        Assert-Dhcp (((Read-Option $answer.Packet $pair[0]) -join '.') -eq $pair[1]) "选项字节 $($pair[0])"
    }
    Save-DhcpSettings $x.Config $cfg
    $aliasName='renamed'
    $x=Get-DhcpSettings @() $cfg
    Assert-Dhcp ($x.Config.Name -eq 'renamed' -and $x.Scope.Extra.Length -eq 6) '保存后按 GUID 复用'
    $named=Get-DhcpSettings @('7','1=255.255.255.0','router=192.168.10.254','51=2h') $cfg
    Assert-Dhcp ($named.Config.Gateway -eq '192.168.10.254' -and $named.Scope.Seconds -eq 7200) '用编号或名称指定掩码、网关和租时'
    $noGateway=New-LeaseBook $x.Scope '' 100
    $discover=New-Packet 1 99
    $defaultOffer=Invoke-DhcpPacket $noGateway $discover 100
    Assert-Dhcp (!(Read-Option $defaultOffer.Packet 3)) '不指定网关时不下发选项 3'
    $addresses=@('192.168.10.1','192.168.10.2')
    $x=Get-DhcpSettings @('7','/29') $cfg
    Assert-Dhcp ($x.Config.Server -eq '192.168.10.2' -and $x.Config.First -eq '192.168.10.1' -and $x.Config.Last -eq '192.168.10.6') '多地址选择和小子网'
    $addresses=@('192.168.10.1')
    foreach ($bad in @('255.255.0.255','/31','/24 none 201 200','/24 none 10.10.10.10','/24 none 100 105 0','dns=wrong','dns=1.1.1.1 6=8.8.8.8','53=7','256=foo','none none 1 1')) {
        $failed=$false
        try { $null=Get-DhcpSettings (@('7')+$bad.Split(' ')) $cfg } catch { $failed=$true }
        Assert-Dhcp $failed "拒绝错误参数 $bad"
    }
    $x=Get-DhcpSettings @('7','255.255.255.0','192.168.10.100','100','102','2m','dns=1.1.1.1,8.8.8.8','15=lab.test','43=hex:010203','mtu=1500') $cfg
    Save-DhcpSettings $x.Config $cfg
    $x=Get-DhcpSettings @() $cfg
    Assert-Dhcp ($x.Config.Options.Count -eq 4 -and $x.Scope.Seconds -eq 120) '覆盖配置和选项还原'
    $engine=New-LeaseBook $x.Scope $db 100
    $d=New-Packet 1 1
    $offer=Send-TestPacket $d
    Assert-Dhcp ($offer.Packet[0] -eq 2 -and $offer.Packet[4] -eq 123 -and $offer.Packet[242] -eq 2 -and $offer.Packet[19] -eq 101) 'DISCOVER、OFFER、保留网关'
    Assert-Dhcp (((Read-Option $offer.Packet 6) -join '.') -eq '1.1.1.1.8.8.8.8') 'DNS 列表'
    Assert-Dhcp (((Read-Option $offer.Packet 26) -join '.') -eq '5.220' -and ((Read-Option $offer.Packet 43) -join '.') -eq '1.2.3') '网络字节序和自定义选项'
    $next=Send-TestPacket (New-Packet 1 2)
    Assert-Dhcp ($next.Packet[19] -eq 102 -and !(Send-TestPacket (New-Packet 1 3)).Packet) 'OFFER 预留和地址池耗尽'
    $ack=Send-TestPacket (New-Packet 3 1 '192.168.10.101' '192.168.10.1')
    Assert-Dhcp ($ack.Packet[242] -eq 5 -and (Test-Path $db)) 'REQUEST、ACK 和租约写入'
    $engine=New-LeaseBook $x.Scope $db 110
    Assert-Dhcp ((Send-TestPacket (New-Packet 1 3) 110).Packet[19] -eq 102) '重启不重分已租地址'
    Assert-Dhcp ((Send-TestPacket (New-Packet 3 3 '192.168.10.101' '192.168.10.1') 111).Packet[242] -eq 6) '拒绝冲突请求'
    $renew=Send-TestPacket (New-Packet 3 1 '' '' '192.168.10.101') 120
    Assert-Dhcp ($renew.Destination -eq (Get-IpNumber '192.168.10.101')) '单播续租'
    $info=Send-TestPacket (New-Packet 8 1 '' '' '192.168.10.101') 121
    Assert-Dhcp ($info.Packet[242] -eq 5 -and !(Read-Option $info.Packet 51)) 'INFORM 不含租约'
    $null=Send-TestPacket (New-Packet 7 1 '' '192.168.10.1' '192.168.10.101') 122
    Assert-Dhcp ((Send-TestPacket (New-Packet 1 4) 123).Packet[19] -eq 101) '释放后重分'
    $null=Send-TestPacket (New-Packet 4 4 '192.168.10.101' '192.168.10.1') 124
    Assert-Dhcp (!(Send-TestPacket (New-Packet 1 5) 125).Packet) 'DECLINE 隔离'
    Assert-Dhcp ((Send-TestPacket (New-Packet 1 5 '192.168.10.101') 725).Packet[19] -eq 101) '隔离到期'
    Assert-Dhcp (!(Send-TestPacket (New-Packet 3 5 '192.168.10.101' '192.168.10.9') 726).Packet) '忽略选择其他服务器的请求'
    $d[24]=1
    Assert-Dhcp (!(Send-TestPacket $d)) '忽略中继'
    $d[24]=0; $d[241]=200
    Assert-Dhcp (!(Send-TestPacket $d)) '拒绝截断的选项'
    $rich=Get-DhcpSettings @('renamed','lease=1h30m','domain-search=lab.test,dev.local') $cfg
    Assert-Dhcp ($rich.Scope.Seconds -eq 5400) '复合租约'
    $engine=New-LeaseBook $rich.Scope $db 900
    $p=New-Packet 1 10
    $p=[byte[]]($p[0..($p.Length-2)]+@(12,3,80,76,67,255))
    $r=Send-TestPacket $p 900
    Assert-Dhcp ($r.Log -match 'PLC' -and (Read-Option $r.Packet 119)[0] -eq 3) '主机名及域搜索'
    Assert-Dhcp (((Read-Option $r.Packet 28) -join '.') -eq '192.168.10.255') '广播'
    Assert-Dhcp ((Read-WireNumber (Read-Option $r.Packet 58)) -eq 2700 -and (Read-WireNumber (Read-Option $r.Packet 59)) -eq 4725) 'T1 和 T2'
    $null=Send-TestPacket (New-Packet 3 10 '192.168.10.100' '192.168.10.1') 901
    $engine=New-LeaseBook $rich.Scope $db 902
    Assert-Dhcp ((Get-LeaseRows $engine 902).Hostname -eq 'PLC') '重启恢复主机名'
    $null=Invoke-ConsoleCommand $engine '释放 00:00:00:00:00:0a' 903
    $engine=New-LeaseBook $rich.Scope $db 904
    Assert-Dhcp ((Get-LeaseRows $engine 904).State -eq 'held' -and (Get-LeaseRows $engine 904).Seconds -eq 5397) '撤销保留到期时间'
    Assert-Dhcp ((Send-TestPacket (New-Packet 1 9 '192.168.10.100') 905).Packet[19] -ne 100) '撤销后不立即重分'
    $null=Invoke-ConsoleCommand $engine 'release 192.168.10.100 force' 906
    $engine=New-LeaseBook $rich.Scope $db 907
    Assert-Dhcp ((Send-TestPacket (New-Packet 1 11) 907).Packet[19] -eq 100) '立即回收并持久化'
    Assert-Dhcp (Invoke-ConsoleCommand $engine '停止' 907) '中文停止'
    if ($Loopback) {
        $ip=Get-IpNumber '127.0.0.1'
        $a=New-DhcpSocket 1 0
        $b=New-DhcpSocket 1 0
        $buffer=[byte[]]::new(4096)
        try {
            Send-DhcpPacket $a $offer.Packet $ip $b.LocalEndPoint.Port
            $received=Receive-DhcpPacket $b 1 $a.LocalEndPoint.Port $buffer 1000000
            Assert-Dhcp ($received.Length -eq $offer.Packet.Length -and $received[242] -eq 2) '高端口收发'
            Send-DhcpPacket $a $offer.Packet $ip $b.LocalEndPoint.Port
            Assert-Dhcp (!(Receive-DhcpPacket $b 1 68 $buffer 1000000)) '源端口过滤'
            Send-DhcpPacket $a $offer.Packet $ip $b.LocalEndPoint.Port
            Assert-Dhcp (!(Receive-DhcpPacket $b 777 $a.LocalEndPoint.Port $buffer 1000000)) '网卡过滤'
        } finally { $a.Dispose(); $b.Dispose() }
    }
} finally {
    [IO.File]::Delete($cfg); [IO.File]::Delete($db); [IO.Directory]::Delete($folder)
}
Write-Host "$count 项 DHCP 检查通过，未监听 UDP 67，未修改防火墙。"
