#requires -Version 5.1
# setip / dhcpsrv · Windows PowerShell + .NET Framework
$ErrorActionPreference = 'Stop'
$script:preview = $false

function Get-SettingsDir {
    if (![string]::IsNullOrWhiteSpace($env:SETIP_CONFIG_DIR)) {
        return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($env:SETIP_CONFIG_DIR)
    }
    return (Join-Path $env:LOCALAPPDATA 'setip')
}

function Find-SetIpAdapter($Cards,[string]$Key) {
    if ([string]::IsNullOrWhiteSpace($Key)) { throw '缺少网卡名称或 ifIndex。' }
    if ($Key.StartsWith('=')) {
        $name=$Key.Substring(1)
        $found=@($Cards | Where-Object { $_.Name -eq $name })
    } elseif ($Key -match '^[0-9]+$') {
        $found=@($Cards | Where-Object { $_.ifIndex -eq [int]$Key })
    } else {
        $found=@($Cards | Where-Object { $_.Name -eq $Key })
        if (!$found.Count) {
            $found=@($Cards | Where-Object { $_.Name.IndexOf($Key,[StringComparison]::OrdinalIgnoreCase) -ge 0 })
        }
    }
    if (!$found.Count) { throw "找不到网卡 $Key。可运行 Get-NetAdapter -IncludeHidden 检查名称和 ifIndex。" }
    if ($found.Count -gt 1) { throw "网卡名不唯一，请使用完整名称或 ifIndex：$($found.Name -join '、')" }
    return $found[0]
}

function Get-TargetCard($Cards,$Path,$Key,[switch]$ReadOnly) {
    if ($Key) { return Find-SetIpAdapter $Cards $Key }
    if (!$ReadOnly) { return Select-SetIpAdapter $Cards $Path }
    if (Test-Path -LiteralPath $Path) {
        $saved=([string](Get-Content -LiteralPath $Path -Raw)).Trim()
        $match=@($Cards | Where-Object { $_.InterfaceGuid -eq $saved })
        if ($match.Count -ne 1) { throw '默认网卡不可用，请用 -i 指定目标或 setip select 重选。' }
        return $match[0]
    }
    $recommended=@(Get-RecommendedAdapters $Cards)
    if (!$recommended.Count) { throw '未找到推荐网卡，请用 -i 指定。' }
    Write-Host '未设置默认网卡，使用推荐网卡（不保存）。'
    return $recommended[0]
}

function ConvertTo-IpLiteral([string]$Value, [string]$Role) {
    $ip = $null
    if ($Value -notmatch '^[0-9a-fA-F:.]+$' -or ![Net.IPAddress]::TryParse($Value, [ref]$ip)) {
        throw "$Role 格式错误：$Value"
    }
    if ($ip.AddressFamily -eq 'InterNetwork') {
        if ($ip.ToString() -ne $Value) { throw "$Role 需要完整的十进制 IPv4 地址。" }
        $octet = $ip.GetAddressBytes()[0]
        $invalid = $octet -eq 0 -or $octet -ge 224
    } else {
        $invalid = $ip.IsIPv6Multicast -or $ip.IsIPv4MappedToIPv6 -or $ip.Equals([Net.IPAddress]::IPv6None)
    }
    if ($invalid -or $Value -eq '255.255.255.255' -or ($Role -ne 'DNS' -and [Net.IPAddress]::IsLoopback($ip))) {
        throw "$Role 不可用：$Value"
    }
    return $ip.ToString()
}

function Read-SetIpRequest([string[]]$Words) {
    if (!$Words.Count) { throw '请提供 IP 或 dhcp / dhcpv6。' }
    if ($Words[0] -in '自动','自动获取','auto') { $Words[0]='dhcp' }
    if ($Words[0] -in '自动6','自动获取6','auto6','dhcp6') { $Words[0]='dhcpv6' }
    $r = [pscustomobject]@{ Family='ipv4'; Auto=$false; Cidr=''; Gateway=''; Dns=@(); AutoDns=$false }
    if ($Words[0] -in 'dhcp','dhcpv6') {
        if ($Words.Count -ne 1) { throw '自动获取模式不接受其他地址参数。' }
        $r.Auto = $true
        $r.AutoDns = $true
        if ($Words[0] -eq 'dhcpv6') { $r.Family = 'ipv6' }
        return $r
    }
    if (!$Words[0].Contains('/')) {
        $Words[0] += $(if ($Words[0].Contains(':')) { '/64' } else { '/24' })
    }
    if ($Words.Count -gt 4 -or $Words[0] -notmatch '^([^/]+)/([0-9]{1,3})$') {
        throw '用法：setip IP/前缀长度 [网关] [首选DNS] [备选DNS]'
    }
    $prefix = [int]$Matches[2]
    $address = ConvertTo-IpLiteral $Matches[1] 'IP'
    $v6 = $address.Contains(':')
    if ($v6) { $r.Family = 'ipv6' }
    if ($prefix -gt 128 -or (!$v6 -and $prefix -gt 32)) { throw 'IPv4 前缀范围 0–32，IPv6 前缀范围 0–128。' }
    $r.Cidr = "$address/$prefix"
    for ($i=1; $i -lt $Words.Count; $i++) {
        if ($Words[$i] -in 'none','无') { continue }
        if ($i -ge 2 -and $Words[$i] -in 'dhcp','auto','自动','自动获取') {
            if ($r.Dns.Count) { throw '同一协议的 DNS 不能同时指定自动获取和手动地址。' }
            $r.AutoDns = $true
            continue
        }
        $role = if ($i -eq 1) { '网关' } else { 'DNS' }
        $item = ConvertTo-IpLiteral $Words[$i] $role
        if ($item.Contains(':') -ne $v6) { throw "$role 必须与 IP 的协议版本相同。" }
        if ($i -eq 1) {
            if ($item -eq $address) { throw '网关不能是本机地址。' }
            $r.Gateway = $item
        } else {
            if ($r.AutoDns) { throw '同一协议的 DNS 不能同时指定自动获取和手动地址。' }
            if ($item -in $r.Dns) { throw '首选 DNS 与备选 DNS 不能相同。' }
            $r.Dns += $item
        }
    }
    return $r
}

function Get-SetIpAdapters {
    # 默认网卡和提权后的 GUID 复查共用完整列表，手动选择不受推荐条件限制。
    Get-NetAdapter -IncludeHidden -ErrorAction Stop | Sort-Object Hidden, ifIndex
}

function Get-RecommendedAdapters($Cards) {
    # Name 是可随意修改的连接别名，仅根据硬件属性和驱动描述判断。
    $Cards | Where-Object {
        $_.HardwareInterface -and !$_.Virtual -and $_.NdisPhysicalMedium -ne 10 -and
        $_.PhysicalMediaType -ne 'Bluetooth' -and
        $_.InterfaceDescription -notmatch 'Bluetooth|蓝牙|Virtual|虚拟|VPN|WireGuard|Wintun|TAP-Windows|Tunnel|WAN Miniport'
    } | Sort-Object @{Expression={$_.Status -eq 'Up'};Descending=$true}, ifIndex
}

function Select-SetIpAdapter($Cards, $Path, [switch]$Reset) {
    if (!$Cards.Count) { throw '找不到任何网卡，请检查驱动或连接。' }
    $remember = $Reset -or !(Test-Path -LiteralPath $Path)
    if (!$remember) {
        $saved = ([string](Get-Content -LiteralPath $Path -Raw)).Trim()
        $found = @($Cards | Where-Object { $_.InterfaceGuid -eq $saved })
        if ($saved -and $found.Count -eq 1) { return $found[0] }
        Write-Host '找不到已保存的网卡，本次选择不会覆盖默认值。'
    } else { Write-Host '请选择要记住的默认网卡。' }

    $list = @(Get-RecommendedAdapters $Cards)
    $manual = !$list.Count
    if ($manual) { Write-Host '没有可推荐的实体网卡，请手动指定。' }
    while ($true) {
        if ($manual) {
            $list = $Cards
            Write-Host '全部网卡（含虚拟、VPN、蓝牙及隐藏网卡）'
            $prompt = '输入序号或网卡名或唯一片段，Q 取消'
        } else {
            Write-Host '实体网卡'
            $prompt = '回车接受推荐，输入序号或网卡名或唯一片段，M 列出全部网卡，Q 取消'
        }
        for ($i=0; $i -lt $list.Count; $i++) {
            $card = $list[$i]
            $hint = if (!$manual -and !$i) { '（推荐）' } elseif ($card.Hidden) { '（隐藏）' } else { '' }
            Write-Host ("[{0}] {1}  {2}  {3} {4}" -f ($i+1),$card.Name,$card.Status,$card.InterfaceDescription,$hint)
        }
        $answer = Read-Host $prompt
        if ($null -eq $answer -or $answer -eq 'q') { throw '操作已取消。' }
        if (!$manual -and $answer -eq 'm') { $manual = $true; continue }
        if (!$manual -and $answer -eq '') { $choice = $list[0]; break }
        if ($answer -match '^[0-9]+$') {
            if ($answer -match '^[1-9][0-9]{0,5}$' -and [int]$answer -le $list.Count) {
                $choice = $list[[int]$answer-1]
                break
            }
        } elseif ($answer) {
            # 用 = 强制按名称匹配，支持名称为 Q、M、纯数字等特殊情况。
            try { $choice = Find-SetIpAdapter $Cards $answer; break }
            catch { Write-Host $_.Exception.Message; continue }
        }
        Write-Host '无法确定网卡，请输入有效序号或完整名称。特殊名称可在前面加 =。'
    }
    if ($remember) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
        [IO.File]::WriteAllText($Path,[string]$choice.InterfaceGuid)
    }
    return $choice
}

function ConvertFrom-NetshBytes([byte[]]$Bytes) {
    if (!$Bytes.Length) { return '' }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 255 -and $Bytes[1] -eq 254) {
        return [Text.Encoding]::Unicode.GetString($Bytes,2,$Bytes.Length-2).Trim()
    }
    # 部分版本/终端组合将 UTF-8 直接写入管道，不能让 PowerShell 按 GBK 先转成字符串。
    try { return [Text.UTF8Encoding]::new($false,$true).GetString($Bytes).TrimStart([char]0xfeff).Trim() }
    catch [Text.DecoderFallbackException] {
        $cp=[Console]::OutputEncoding.CodePage
        if ($cp -in 65001,1200,1201) { $cp=[Globalization.CultureInfo]::InstalledUICulture.TextInfo.OEMCodePage }
        return [Text.Encoding]::GetEncoding($cp).GetString($Bytes).Trim()
    }
}

function Invoke-NetshProcess([string[]]$Tokens) {
    $info=[Diagnostics.ProcessStartInfo]::new()
    $info.FileName="$env:SystemRoot\System32\netsh.exe"
    # 内部生成的命令只包含固定动词、数字索引和已校验的 IP 字面量。
    $info.Arguments='interface '+($Tokens -join ' ')
    $info.UseShellExecute=$false
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $p=[Diagnostics.Process]::Start($info)
    $stdout=[IO.MemoryStream]::new()
    $stderr=[IO.MemoryStream]::new()
    try {
        $outTask=$p.StandardOutput.BaseStream.CopyToAsync($stdout)
        $errTask=$p.StandardError.BaseStream.CopyToAsync($stderr)
        $p.WaitForExit()
        $outTask.GetAwaiter().GetResult() | Out-Null
        $errTask.GetAwaiter().GetResult() | Out-Null
        $message=@((ConvertFrom-NetshBytes $stdout.ToArray()),(ConvertFrom-NetshBytes $stderr.ToArray())) -ne ''
        return [pscustomobject]@{Code=$p.ExitCode;Message=($message -join ' ')}
    } finally { $stdout.Dispose(); $stderr.Dispose(); $p.Dispose() }
}

function Get-SavedIpSettings($Card,$Family) {
    $service=if ($Family -eq 'ipv4') { 'Tcpip' } else { 'Tcpip6' }
    $guid=([guid]$Card.InterfaceGuid).ToString('B')
    $path="HKLM:\SYSTEM\CurrentControlSet\Services\$service\Parameters\Interfaces\$guid"
    if (Test-Path -LiteralPath $path) { return Get-ItemProperty -LiteralPath $path -ErrorAction Stop }
}

function Invoke-NetshStep([string]$Label, [string[]]$Tokens, $DhcpCard) {
    if ($script:preview) { Write-Output ("netsh interface " + ($Tokens -join ' ')); return }
    $result=Invoke-NetshProcess $Tokens
    if ($result.Code -ne 0) {
        if ($DhcpCard) {
            $saved=Get-SavedIpSettings $DhcpCard $Tokens[0]
            if ($Tokens[2] -eq 'dnsservers') {
                if ($DhcpCard.Status -eq 'Disconnected' -and $null -ne $saved -and ([string]$saved.NameServer).Trim()) {
                    # 以地址族限定输入实例，避免同时重置另一协议的 DNS。
                    try {
                        $dnsTarget=Get-DnsClientServerAddress -InterfaceIndex $DhcpCard.ifIndex -AddressFamily $Tokens[0] -ErrorAction Stop
                        if (@($dnsTarget).Count -ne 1 -or !$dnsTarget) { throw '找不到该协议的 DNS 配置。' }
                        Set-DnsClientServerAddress -InputObject $dnsTarget -ResetServerAddresses -ErrorAction Stop
                        $saved=Get-SavedIpSettings $DhcpCard $Tokens[0]
                    } catch { throw "$Label 失败（$($result.Code)）：$($result.Message)；DNS 配置：$($_.Exception.Message)" }
                }
                if ($null -ne $saved -and !([string]$saved.NameServer).Trim()) {
                    Write-Output '该协议的 DNS 已配置为自动获取'
                    return
                }
                throw "$Label 失败（$($result.Code)）：$($result.Message)"
            }
            if ($saved.EnableDHCP -eq 1) {
                Write-Output 'IPv4 已配置为 DHCP，继续设置 DNS'
                return
            }
            if ($DhcpCard.Status -eq 'Disconnected') {
                # 断线时活动栈可能不存在。用支持的接口写持久配置，再按 GUID 核实。
                try {
                    Set-NetIPInterface -InterfaceIndex $DhcpCard.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore -Dhcp Enabled -ErrorAction Stop
                    if ((Get-SavedIpSettings $DhcpCard 'ipv4').EnableDHCP -ne 1) { throw '未读到已保存的 DHCP 标志。' }
                    Write-Output 'IPv4 DHCP 配置已保存，接线后获取租约'
                    return
                } catch { throw "$Label 失败（$($result.Code)）：$($result.Message)；持久配置：$($_.Exception.Message)" }
            }
        }
        throw "$Label 失败（$($result.Code)）：$($result.Message)"
    }
    Write-Output $Label
}

function Get-ManualIPv6([int]$Index) {
    # 无匹配项时带 CIM 筛选参数会报错，因此在本地筛选两个存储区。
    $addresses = @()
    $routes = @()
    foreach ($store in 'ActiveStore','PersistentStore') {
        $addresses += @(Get-NetIPAddress -PolicyStore $store -ErrorAction Stop | Where-Object {
            $_.InterfaceIndex -eq $Index -and $_.AddressFamily -eq 'IPv6' -and $_.PrefixOrigin -eq 'Manual'
        } | Select-Object -ExpandProperty IPAddress)
        $routes += @(Get-NetRoute -PolicyStore $store -ErrorAction Stop | Where-Object {
            $_.InterfaceIndex -eq $Index -and $_.DestinationPrefix -eq '::/0' -and
            ($_.Protocol -eq 'NetMgmt' -or ($store -eq 'PersistentStore' -and $null -eq $_.Protocol))
        } | Select-Object -ExpandProperty NextHop)
    }
    return @{ Addresses=@($addresses | Sort-Object -Unique); Routes=@($routes | Sort-Object -Unique) }
}

function Get-ManualIPv4([int]$Index,[string]$Store) {
    # 拔线时持久地址可标为 Invalid，活动地址可标为 Tentative。两者都要按来源判断。
    return @{
        Addresses=@(Get-NetIPAddress -PolicyStore $Store -ErrorAction Stop | Where-Object {
            $_.InterfaceIndex -eq $Index -and $_.AddressFamily -eq 'IPv4' -and $_.PrefixOrigin -eq 'Manual'
        })
        Routes=@(Get-NetRoute -PolicyStore $Store -ErrorAction Stop | Where-Object {
            $_.InterfaceIndex -eq $Index -and $_.DestinationPrefix -eq '0.0.0.0/0' -and
            ($_.Protocol -eq 'NetMgmt' -or ($Store -eq 'PersistentStore' -and $null -eq $_.Protocol))
        })
    }
}

function Clear-ManualIPv4([int]$Index) {
    # 持久存储的修改可能同步到活动存储，处理每个存储之前重新枚举。
    foreach ($store in 'PersistentStore','ActiveStore') {
        $manual=Get-ManualIPv4 $Index $store
        foreach ($route in $manual.Routes) {
            $hop=$route.NextHop
            $filter=@{}
            if ($null -ne $route.Protocol) { $filter.Protocol='NetMgmt' }
            if ($script:preview) { "Remove-NetRoute -InterfaceIndex $Index -DestinationPrefix 0.0.0.0/0 -NextHop $hop -PolicyStore $store"; continue }
            Remove-NetRoute -InterfaceIndex $Index -DestinationPrefix '0.0.0.0/0' -NextHop $hop -PolicyStore $store @filter -Confirm:$false -ErrorAction Stop
            "已清除手动 IPv4 默认网关 $hop ($store)"
        }
        foreach ($address in $manual.Addresses) {
            $ip=$address.IPAddress
            if ($script:preview) { "Remove-NetIPAddress -InterfaceIndex $Index -IPAddress $ip -PrefixOrigin Manual -PolicyStore $store"; continue }
            Remove-NetIPAddress -InterfaceIndex $Index -IPAddress $ip -PrefixOrigin Manual -PolicyStore $store -Confirm:$false -ErrorAction Stop
            "已清除手动 IPv4 地址 $ip ($store)"
        }
    }
}

function Set-AdapterConfig($Request, [int]$Index, $Card) {
    $family = $Request.Family
    $name = "name=$Index"
    $iface = "interface=$Index"
    if ($family -eq 'ipv4') {
        if ($Request.Auto) {
            Clear-ManualIPv4 $Index
            Invoke-NetshStep 'IPv4 地址和网关自动获取' @('ipv4','set','address',$name,'source=dhcp') $Card
        } else {
            $gw = if ($Request.Gateway) { $Request.Gateway } else { 'none' }
            Invoke-NetshStep "IPv4 $($Request.Cidr)，网关 $gw" @('ipv4','set','address',$name,'source=static',"address=$($Request.Cidr)","gateway=$gw")
        }
    } else {
        $old = Get-ManualIPv6 $Index
        if (!$Request.Auto) {
            Invoke-NetshStep '关闭 IPv6 自动配置' @('ipv6','set','interface',$iface,'routerdiscovery=disabled','managedaddress=disabled','otherstateful=disabled','store=persistent')
        }
        foreach ($hop in $old.Routes) {
            Invoke-NetshStep "删除手动 IPv6 默认路由 $hop" @('ipv6','delete','route','prefix=::/0',$iface,"nexthop=$hop")
        }
        foreach ($ip in $old.Addresses) {
            Invoke-NetshStep "删除手动 IPv6 地址 $ip" @('ipv6','delete','address',$iface,"address=$ip")
        }
        if ($Request.Auto) {
            Invoke-NetshStep '启用 IPv6 路由器发现和自动配置' @('ipv6','set','interface',$iface,'routerdiscovery=enabled','managedaddress=enabled','otherstateful=enabled','store=persistent')
        } else {
            Invoke-NetshStep "IPv6 $($Request.Cidr)" @('ipv6','add','address',$iface,"address=$($Request.Cidr)",'store=persistent')
            if ($Request.Gateway) {
                Invoke-NetshStep "IPv6 网关 $($Request.Gateway)" @('ipv6','add','route','prefix=::/0',$iface,"nexthop=$($Request.Gateway)",'store=persistent')
            } else { Write-Output 'IPv6 无手动默认网关' }
        }
    }
    if ($Request.AutoDns) {
        Invoke-NetshStep 'DNS 自动获取' @($family,'set','dnsservers',$name,'source=dhcp') $Card
    } else {
        $first = if ($Request.Dns.Count) { $Request.Dns[0] } else { 'none' }
        $label = if ($Request.Dns.Count) { "首选 DNS $first" } else { '清空 DNS' }
        Invoke-NetshStep $label @($family,'set','dnsservers',$name,'source=static',"address=$first",'validate=no')
        if ($Request.Dns.Count -gt 1) {
            Invoke-NetshStep "备选 DNS $($Request.Dns[1])" @($family,'add','dnsservers',$name,"address=$($Request.Dns[1])",'index=2','validate=no')
        }
    }
}


function Test-Administrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-ElevatedSetIp([guid]$Guid, [string[]]$Words) {
    # 只将已校验的地址、GUID 和随机管道名传入提权进程，结果回传原窗口。
    $pipeName = 'setip-' + [guid]::NewGuid().ToString('N')
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($pipeName,'In',1,'Byte','Asynchronous')
    try {
        $pending = $pipe.BeginWaitForConnection($null,$null)
        $params = '-NoLogo -NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" worker ' + $pipeName + ' ' + $Guid + ' ' + ($Words -join ' ')
        $child = Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $params -Verb RunAs -WindowStyle Hidden -PassThru
        while (!$pending.AsyncWaitHandle.WaitOne(100)) {
            if ($child.HasExited -and !$pending.IsCompleted) { throw '提权进程未能返回结果。' }
        }
        $pipe.EndWaitForConnection($pending)
        $reader = [IO.StreamReader]::new($pipe,[Text.Encoding]::UTF8)
        try { while ($null -ne ($line = $reader.ReadLine())) { Write-Host $line } }
        finally { $reader.Dispose() }
        $child.WaitForExit()
        return $child.ExitCode
    } finally { $pipe.Dispose() }
}


function Get-IpSnapshot($Card,$Family,[switch]$VerifyDhcp,[switch]$VerifyStatic) {
    $idx=$Card.ifIndex
    $v4=$Family -eq 'ipv4'
    $saved=Get-SavedIpSettings $Card $Family
    $staticDns=if ($null -ne $saved) { [string]$saved.NameServer } else { $null }
    $offlineStatic=$VerifyStatic -and $v4 -and $Card.Status -eq 'Disconnected'
    if (($VerifyDhcp -or $offlineStatic) -and $v4) {
        $persistent=Get-ManualIPv4 $idx 'PersistentStore'
        $savedAddresses=@($persistent.Addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" })
        $savedHops=@($persistent.Routes | ForEach-Object { $_.NextHop })
    }
    if (($VerifyDhcp -or $offlineStatic) -and $v4 -and $Card.Status -eq 'Disconnected') {
        if ($null -eq $saved.EnableDHCP) { throw '未读到此网卡的 IPv4 DHCP 配置，无法确认获取方式。' }
        $iface=Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction Stop
        $active=Get-ManualIPv4 $idx 'ActiveStore'
        $activeAddresses=@($active.Addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" })
        $manual=@(($savedAddresses+$activeAddresses) | Sort-Object -Unique)
        $known=@($manual | ForEach-Object { $_.Split('/')[0] })
        foreach ($ip in $saved.IPAddress) {
            if ($ip -and $ip -ne '0.0.0.0' -and $ip -notin $known) { $manual+=$ip }
        }
        $activeHops=@($active.Routes | ForEach-Object { $_.NextHop })
        $hops=@(($savedHops+$activeHops+@($saved.DefaultGateway)) | Where-Object { $_ -and $_ -ne '0.0.0.0' } | Sort-Object -Unique)
        return [pscustomobject]@{
            Family=$Family; Auto=($saved.EnableDHCP -eq 1); SavedOnly=$true
            ModeMismatch=(($saved.EnableDHCP -eq 1) -ne ([string]$iface.Dhcp -eq 'Enabled'))
            Manual=$manual; ManualGateway=$hops; StaticDns=$staticDns
            PendingStatic=($offlineStatic -and ($saved.EnableDHCP -eq 1 -or [string]$iface.Dhcp -eq 'Enabled'))
            StoredAddresses=$savedAddresses; StoredGateways=$savedHops; Gateways=$hops
            Dns=@($staticDns -split '[,;\s]+' | Where-Object { $_ } | ForEach-Object { ([ipaddress]$_).ToString() })
        }
    }
    $prefix=if ($v4) { '0.0.0.0/0' } else { '::/0' }
    $iface=Get-NetIPInterface -InterfaceIndex $idx -AddressFamily $Family -ErrorAction Stop
    $addresses=@(Get-NetIPAddress -ErrorAction Stop | Where-Object {
        $_.InterfaceIndex -eq $idx -and $_.AddressFamily -eq $Family -and $_.AddressState -notin 'Duplicate','Invalid'
    })
    $gateways=@(Get-NetRoute -ErrorAction Stop | Where-Object {
        $_.InterfaceIndex -eq $idx -and $_.DestinationPrefix -eq $prefix
    })
    $dns=Get-DnsClientServerAddress -InterfaceIndex $idx -AddressFamily $Family -ErrorAction Stop
    $mode=if ($v4) { $iface.Dhcp } else { $iface.RouterDiscovery }
    $manual=@($addresses | Where-Object { $_.PrefixOrigin -eq 'Manual' } | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" })
    $manualGw=@($gateways | Where-Object { $_.Protocol -eq 'NetMgmt' } | ForEach-Object { $_.NextHop })
    if ($VerifyDhcp -and $v4) {
        $manual=@(($manual+$savedAddresses) | Sort-Object -Unique)
        $manualGw=@(($manualGw+$savedHops) | Sort-Object -Unique)
    } elseif ($VerifyDhcp) {
        $v6config=Get-ManualIPv6 $idx
        $manualGw=@(($manualGw+$v6config.Routes) | Sort-Object -Unique)
        if ($v6config.Addresses.Count) { $manual=$v6config.Addresses }
    }
    [pscustomobject]@{
        Family=$Family; Auto=($mode -eq 'Enabled'); Manual=$manual; ManualGateway=$manualGw
        Addresses=@($addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" })
        Gateways=@($gateways | ForEach-Object { $_.NextHop })
        Dns=@($dns.ServerAddresses | Where-Object { $_ } | ForEach-Object { ([ipaddress]$_).ToString() })
        StaticDns=$staticDns
    }
}

function Format-IpSnapshot($State,$Request) {
    $mode=if ($State.PendingStatic) { '已写入静态配置，活动模式待接线确认' } elseif ($State.Auto -and $State.SavedOnly -and $State.Manual.Count) { 'DHCP 已启用，仍有手动地址' } elseif ($State.Auto) { '自动' } else { '手动' }
    "  $($State.Family.ToUpperInvariant())  $mode"
    if ($State.SavedOnly) {
        '  网线未连接，显示已保存的配置。'
        if ($State.ModeMismatch) { '  活动接口与保存的 DHCP 模式不一致' }
        if ($State.Manual.Count) { "  手动地址    $($State.Manual -join '，')" }
        elseif ($State.Auto) { '  地址    等待网络连接后获取租约' }
        if ($State.ManualGateway.Count) { "  手动网关    $($State.ManualGateway -join '，')" }
        if ($State.StaticDns) { "  DNS     $($State.StaticDns)" }
        elseif ($Request -and !$Request.AutoDns) { '  DNS     手动 DNS 已清空' }
        else { '  DNS     自动获取' }
        return
    }
    foreach ($pair in @(@('地址','Addresses'),@('网关','Gateways'),@('DNS ','Dns'))) {
        $value=$State.($pair[1]) -join '，'
        if (!$value) { $value='—' }
        "  $($pair[0])    $value"
    }
    if ($Request -and !$Request.AutoDns -and !$Request.Dns.Count -and $State.Dns.Count -and !$State.StaticDns) {
        '  手动 DNS 已清空，上方列出 Windows 当前使用的 DNS。'
    }
}

function Test-IpSnapshot($State,$Request) {
    if (($State.ModeMismatch -or $State.Auto -ne $Request.Auto) -and !($State.PendingStatic -and !$Request.Auto)) { '获取方式' }
    if ($Request.Auto) {
        if ($State.Manual.Count) { '手动地址仍存在' }
        if ($State.ManualGateway.Count) { '手动路由仍存在' }
    } else {
        if ($State.Manual.Count -ne 1 -or $Request.Cidr -notin $State.Manual) { '地址或前缀' }
        if (($State.Gateways -join ',') -ne $Request.Gateway) { '网关' }
        if ($State.SavedOnly) {
            if (($State.StoredAddresses -join ',') -ne $Request.Cidr) { '持久地址或前缀' }
            if (($State.StoredGateways -join ',') -ne $Request.Gateway) { '持久网关' }
        }
        if (!$Request.AutoDns) {
            if ($Request.Dns.Count) {
                if (($State.Dns -join ',') -ne ($Request.Dns -join ',')) { 'DNS' }
            } elseif ($null -eq $State.StaticDns -or ([string]$State.StaticDns).Trim()) { 'DNS' }
        }
    }
    if ($Request.AutoDns -and ($null -eq $State.StaticDns -or ([string]$State.StaticDns).Trim())) { '自动 DNS' }
}

function Invoke-Changes([guid]$Guid,$Request) {
    $current=@(Get-SetIpAdapters | Where-Object { $_.InterfaceGuid -and [guid]$_.InterfaceGuid -eq $Guid })
    if ($current.Count -ne 1) { throw '网卡已变化，未开始修改。' }
    $card=$current[0]
    $timer=[Diagnostics.Stopwatch]::StartNew()
    try {
        Set-AdapterConfig $Request $card.ifIndex $card | ForEach-Object { "  [完成] $_" }
        $iface=Get-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily $Request.Family -PolicyStore ActiveStore -ErrorAction Stop
        $targetMode=if ($Request.Auto) { 'Enabled' } else { 'Disabled' }
        if ($Request.Family -eq 'ipv4' -and [string]$iface.Dhcp -ne $targetMode) {
            Set-NetIPInterface -InterfaceIndex $card.ifIndex -AddressFamily IPv4 -PolicyStore ActiveStore -Dhcp $targetMode -ErrorAction Stop
        } elseif ($Request.Family -eq 'ipv6' -and [string]$iface.RouterDiscovery -ne $targetMode) {
            Invoke-NetshStep '同步活动 IPv6 路由器发现' @('ipv6','set','interface',"interface=$($card.ifIndex)","routerdiscovery=$targetMode",'store=active')
        }
        for ($i=0;$i -lt 3;$i++) {
            if ($i) { Start-Sleep -Milliseconds 500 }
            $state=Get-IpSnapshot $card $Request.Family -VerifyDhcp:$Request.Auto -VerifyStatic:(!$Request.Auto)
            $diff=@(Test-IpSnapshot $state $Request)
            if (!$diff.Count) { break }
        }
        '──────── 修改结果 ────────'
        "  网卡    $($card.Name)  #$($card.ifIndex)  $($card.Status)"
        Format-IpSnapshot $state $Request
        if ($diff.Count) { throw "命令已执行，回读未确认：$($diff -join '、')。请运行 setip status 复查。" }
        if ($state.PendingStatic) { '  结果    持久配置回读一致；接线后运行 setip status 确认活动模式' }
        else { '  结果    回读一致' }
    } finally { '  耗时    {0:N2} 秒' -f $timer.Elapsed.TotalSeconds }
}

function Get-SetIpExitCode($Exception) {
    while ($Exception) {
        if ($Exception -is [ComponentModel.Win32Exception] -and $Exception.NativeErrorCode -eq 1223) { return 130 }
        $Exception=$Exception.InnerException
    }
    return 1
}


# DHCPv4：网络字节序、作用域和选项
function Get-IpNumber([string]$Text) {
    $addr=$null
    if (![ipaddress]::TryParse($Text,[ref]$addr) -or $addr.AddressFamily -ne 'InterNetwork' -or $addr.ToString() -ne $Text) {
        throw "无效的 IPv4：$Text"
    }
    $b=$addr.GetAddressBytes()
    [array]::Reverse($b)
    return [long][BitConverter]::ToUInt32($b,0)
}

function Get-WireBytes([uint32]$Number,[int]$Size=4) {
    $bytes=[BitConverter]::GetBytes($Number)
    [array]::Reverse($bytes)
    return ,([byte[]]$bytes[(4-$Size)..3])
}

function Get-IpText([long]$Number) { return [ipaddress]::new((Get-WireBytes $Number)).ToString() }

function Get-LeaseSeconds([string]$Value) {
    if (!$Value) { return 3600 }
    if ($Value -match '^\d+$') { $Value+='s' }
    if ($Value -notmatch '^([0-9]+[dhms])+$') { throw '租约格式示例：3600、30m、1h30m、2d12h。' }
    $units=@{s=1;m=60;h=3600;d=86400}
    $total=0L
    foreach ($part in [regex]::Matches($Value.ToLowerInvariant(),'([0-9]+)([dhms])')) {
        $total+=[long]$part.Groups[1].Value * $units[$part.Groups[2].Value]
    }
    if ($total -lt 1 -or $total -ge 4294967295L) { throw '租约必须为 1 至 4294967294 秒。' }
    return $total
}

function Add-DhcpOption($Buffer,[int]$Code,[byte[]]$Bytes) {
    if (!$Bytes.Length -or $Bytes.Length -gt 255) { throw "选项 $Code 长度须为 1–255 字节。" }
    $Buffer.Add([byte]$Code)
    $Buffer.Add([byte]$Bytes.Length)
    $Buffer.AddRange($Bytes)
}

function Convert-OptionBytes([int]$Code,[string]$Value) {
    $data=[Collections.Generic.List[byte]]::new()
    if ($Value -match '^(hex|str|ip|u8|u16|u32):(.+)$') { $type=$Matches[1]; $Value=$Matches[2] }
    elseif ($Value -match '^0x([0-9a-f]+)$') { $type='hex'; $Value=$Matches[1] }
    elseif ($Code -in 4,5,6,7,8,9,10,11,16,28,32,41,42,44,45,48,49,65,69,70,71,72,73,74,75,76,112,150) { $type='ip' }
    elseif ($Code -in 19,20,23,27,29,30,31,34,36,37,39,46) { $type='u8' }
    elseif ($Code -in 13,22,26) { $type='u16' }
    elseif ($Code -in 24,35,38) { $type='u32' }
    elseif ($Code -eq 119) { $type='domains' }
    else { $type='str' }
    switch ($type) {
        'domains' {
            $idn=[Globalization.IdnMapping]::new()
            foreach ($domain in $Value.Split(',')) {
                $ascii=$idn.GetAscii($domain.Trim().TrimEnd('.'))
                if ($ascii.Length -gt 253) { throw '搜索域名过长。' }
                foreach ($label in $ascii.Split('.')) {
                    if ($label.Length -gt 63 -or $label -notmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$') { throw "无效域名标签 $label" }
                    $data.Add([byte]$label.Length)
                    $data.AddRange([Text.Encoding]::ASCII.GetBytes($label))
                }
                $data.Add(0)
            }
        }
        'str' { $data.AddRange([Text.Encoding]::UTF8.GetBytes($Value)) }
        'hex' {
            $hex=$Value -replace '[:-]',''
            if ($hex -notmatch '^([a-f0-9]{2})+$') { throw '十六进制选项格式错误。' }
            for ($i=0;$i -lt $hex.Length;$i+=2) { $data.Add([Convert]::ToByte($hex.Substring($i,2),16)) }
        }
        'ip' { foreach ($ip in $Value.Split(',')) { $data.AddRange((Get-WireBytes (Get-IpNumber $ip.Trim()))) } }
        default {
            $width=@{u8=1;u16=2;u32=4}[$type]
            foreach ($number in $Value.Split(',')) {
                if ($number -notmatch '^[0-9]+$' -or [long]$number -ge [math]::Pow(256,$width)) { throw "选项 $Code 数值超出范围。" }
                $data.AddRange((Get-WireBytes $number $width))
            }
        }
    }
    return ,$data.ToArray()
}

function New-OptionList($Options,[long]$Broadcast,[long]$Seconds) {
    $names=@{
        dns=6; 'dns-server'=6; 'domain-name-servers'=6; hostname=12; 'host-name'=12
        domain=15; 'domain-name'=15; mtu=26; broadcast=28; ntp=42; wins=44; netbios=44
        tftp=66; 'tftp-server'=66; bootfile=67; 'boot-file'=67; 'domain-search'=119
        wpad=252; 'time-server'=4; 'log-server'=7; timezone=100; pxelinux=209
    }
    $seen=@{}
    $bytes=[Collections.Generic.List[byte]]::new()
    foreach ($word in $Options) {
        $key,$value=$word -split '=',2
        $code=if ($key -match '^\d+$') { [int]$key } else { [int]$names[$key] }
        if (!$value -or $code -lt 1 -or $code -gt 254 -or $code -in 1,3,50,51,52,53,54,55,56,57,58,59,61,82) { throw "未知、空或受保护的 DHCP 选项 $key" }
        if ($seen[$code]) { throw "重复选项 $code" }
        $seen[$code]=$true
        Add-DhcpOption $bytes $code (Convert-OptionBytes $code $value)
    }
    if (!$seen[28]) { Add-DhcpOption $bytes 28 (Get-WireBytes $Broadcast) }
    if ($bytes.Count -gt 268) { throw '选项（含广播地址）合计超过 268 字节。' }
    return ,$bytes.ToArray()
}

function New-DhcpScope($Address,$Bits,$Items,$Options,$Local) {
    $server=Get-IpNumber $Address
    if ($Items[0] -like '*.*') { $mask=Get-IpNumber $Items[0] }
    else {
        if ($Items[0]) {
            if ($Items[0] -notmatch '^/?([0-9]{1,2})$') { throw '无效前缀。' }
            $Bits=[int]$Matches[1]
        }
        if ($Bits -lt 1 -or $Bits -gt 30) { throw '地址池需要 /1 到 /30 的掩码。' }
        $mask=4294967296L - (1L -shl (32-$Bits))
    }
    $inverse=4294967295L-$mask
    if (!$mask -or $inverse -lt 3 -or ($inverse -band ($inverse+1))) { throw '掩码不连续或子网太小。' }
    $net=$server -band $mask
    $broadcast=$net+$inverse
    if ($server -le $net -or $server -ge $broadcast -or $server -ge 3758096384L) { throw '服务器地址不在可用主机范围内。' }
    $gw=0L
    if ($Items[1]) {
        $gw=Get-IpNumber $Items[1]
        if ($gw -le $net -or $gw -ge $broadcast) { throw '网关必须在当前子网可用范围内。' }
    }
    $block=$server -band 4294967040L
    $range=@([math]::Max(($net+1L),($block+100L)),[math]::Min(($broadcast-1L),($block+200L)))
    if ($range[0] -gt $range[1]) { $range=@(($net+1),($broadcast-1)) }
    foreach ($i in 0,1) {
        $value=$Items[$i+2]
        if ($value -match '^[0-9]+$') { $range[$i]=$block+[byte]$value }
        elseif ($value) { $range[$i]=Get-IpNumber $value }
    }
    if ($range[0] -le $net -or $range[1] -ge $broadcast -or $range[0] -gt $range[1]) { throw '请检查地址池的范围和起止顺序。' }
    $reserved=@{}
    foreach ($ip in $Local) { $reserved[(Get-IpNumber $ip)]=$true }
    $reserved[$server]=$true
    $reserved[$gw]=$true
    $cursor=$range[0]
    while ($cursor -le $range[1] -and $reserved[$cursor]) { $cursor++ }
    if ($cursor -gt $range[1]) { throw '池中没有可分配的地址。' }
    $seconds=Get-LeaseSeconds $Items[4]
    [pscustomobject]@{
        Server=$server; Mask=$mask; Gateway=$gw; First=$range[0]; Last=$range[1]; Broadcast=$broadcast
        Reserved=$reserved; Seconds=$seconds; Extra=(New-OptionList $Options $broadcast $seconds)
    }
}
function Get-DhcpSettings([string[]]$Words, [string]$ConfigPath) {
    $saved = $null
    if (!$Words.Count) {
        if (!(Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { throw '没有已保存的设置。请先运行 dhcpsrv "网卡名"，或运行 dhcpsrv help。' }
        $saved = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($saved.Version -ne 1) { throw '保存的配置格式不正确，请重新指定参数。' }
        $items = [string[]]@($saved.Mask,$saved.Gateway,$saved.First,$saved.Last,$saved.Seconds)
        $options = [string[]]@($saved.Options)
    } else {
        $items = [string[]]@('','','','','')
        $options = [string[]]@()
        $n = 0
        $inOptions = $false
        foreach ($word in $Words | Select-Object -Skip 1) {
            if ($word.Contains('=')) {
                $inOptions = $true
                $key,$value = $word -split '=',2
                $slot = switch -Regex ($key) {
                    '^(1|mask|subnet|subnet-mask)$' { 0 }
                    '^(3|router|gateway|gw)$' { 1 }
                    '^(51|lease|lease-time)$' { 4 }
                    default { -1 }
                }
                if ($slot -ge 0) {
                    if ($items[$slot] -or !$value) { throw "重复或空的参数 $key" }
                    $items[$slot] = $value
                } else { $options += $word }
                continue
            }
            if ($inOptions -or $n -ge 5) { throw "多余的参数 $word，请把 DHCP 选项放在末尾，格式为 名称=值。" }
            if ($word -notin 'none','auto','.') { $items[$n] = $word }
            $n++
        }
    }
    $cards = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
    if ($saved) {
        $found = @($cards | Where-Object { $_.InterfaceGuid -and [guid]$_.InterfaceGuid -eq [guid]$saved.AdapterId })
    } else {
        $found = @(Find-SetIpAdapter $cards $Words[0])
    }
    if ($found.Count -ne 1) { throw '无法唯一匹配网卡。请用 Get-NetAdapter 核对网卡名称或接口索引。' }
    $nic = $found[0]
    $local = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop)
    $ips = @($local | Where-Object {
        $_.InterfaceIndex -eq $nic.ifIndex -and $_.AddressState -eq 'Preferred' -and
        $_.IPAddress -notmatch '^(0\.|127\.|169\.254\.|22[4-9]\.|23\d\.)'
    } | Sort-Object IPAddress)
    if (!$ips.Count) { throw "网卡 $($nic.Name) 没有可用的 IPv4。请检查连接，必要时先用 setip select 选择网卡，再用 setip 配置地址。" }
    if ($saved) {
        $ips = @($ips | Where-Object { $_.IPAddress -eq $saved.Server })
        if ($ips.Count -ne 1) { throw "保存的服务器 IP $($saved.Server) 已不在该网卡上。请重新指定参数。" }
    }
    $ip = $ips[0]
    if ($ips.Count -gt 1) {
        for ($i=0;$i -lt $ips.Count;$i++) { Write-Host "[$($i+1)] $($ips[$i].IPAddress)/$($ips[$i].PrefixLength)" }
        while ($true) {
            $choice = Read-Host '选择 DHCP 服务器 IPv4 地址序号，Q 取消'
            if ($null -eq $choice -or $choice -eq 'q') { throw '已取消。' }
            if ($choice -match '^[1-9][0-9]{0,4}$' -and [int]$choice -le $ips.Count) { $ip=$ips[[int]$choice-1]; break }
        }
    }
    $scope = New-DhcpScope $ip.IPAddress $ip.PrefixLength $items $options ([string[]]$local.IPAddress)
    $config = [ordered]@{
        Version=1; AdapterId=([guid]$nic.InterfaceGuid).ToString(); Name=$nic.Name; Server=$ip.IPAddress
        Mask=(Get-IpText $scope.Mask); Gateway=if ($scope.Gateway) { (Get-IpText $scope.Gateway) } else { '' }
        First=(Get-IpText $scope.First); Last=(Get-IpText $scope.Last)
        Seconds=$scope.Seconds; Options=$options
    }
    return [pscustomobject]@{Config=$config; Scope=$scope; Index=[int]$nic.ifIndex}
}

function Save-DhcpSettings($Config,[string]$Path) { Write-AtomicFile $Path ($Config | ConvertTo-Json -Depth 5) }

function Write-AtomicFile([string]$Path,[string]$Content) {
    $temp = "$Path.$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllText($temp,$Content)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp,$Path,"$temp.bak"); [IO.File]::Delete("$temp.bak") }
        else { [IO.File]::Move($temp,$Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}



# 租约文件沿用旧版 IP、客户端标识、到期时间三列，追加 MAC、名称及状态。
function New-LeaseBook($Scope,$Path,[long]$Now) {
    $book=@{Scope=$Scope;Path=$Path;Entries=@{};Next=$Scope.First}
    if ($Path -and [IO.File]::Exists($Path)) {
        foreach ($line in [IO.File]::ReadAllLines($Path)) {
            if (!$line.Trim()) { continue }
            $ip,$client,$until,$mac,$label,$state=$line -split ' '
            if ($client -notmatch '^(-|[0-9a-f]+)$' -or $until -notmatch '^\d+$') { throw '租约文件损坏。' }
            if ([long]$until -le $Now) { continue }
            if (!$state) { $state=if ($client -eq '-') { 'declined' } else { 'active' } }
            if (!$mac -and $client -match '^00([0-9a-f]{12})$') { $mac=$Matches[1] -replace '(..)(?=.)','$1-' }
            if (!$mac) { $mac='-' }
            if (!$label) { $label='-' }
            $book.Entries[(Get-IpNumber $ip)]=@{Client=$client; Until=[long]$until; State=$state; Mac=$mac; Label=$label}
        }
    }
    return $book
}

function Save-LeaseBook($Book) {
    if (!$Book.Path) { return }
    $lines=foreach ($key in $Book.Entries.Keys) {
        $e=$Book.Entries[$key]
        if ($e.State -ne 'offer') { (Get-IpText $key),$e.Client,$e.Until,$e.Mac,$e.Label,$e.State -join ' ' }
    }
    Write-AtomicFile $Book.Path ($lines -join [Environment]::NewLine)
}

function Clear-ExpiredLeases($Book,[long]$Now) {
    foreach ($key in @($Book.Entries.Keys)) {
        if ($Book.Entries[$key].Until -le $Now) { $Book.Entries.Remove($key) }
    }
}

function Get-LeaseRows($Book,[long]$Now) {
    Clear-ExpiredLeases $Book $Now
    foreach ($key in ($Book.Entries.Keys | Sort-Object)) {
        $entry=$Book.Entries[$key]
        [pscustomobject]@{IP=(Get-IpText $key); MAC=$entry.Mac; Hostname=$entry.Label; State=$entry.State; Seconds=($entry.Until-$Now)}
    }
}

function Revoke-Lease($Book,[string]$Token,[long]$Now,[switch]$Force) {
    Clear-ExpiredLeases $Book $Now
    $keys=@($Book.Entries.Keys | Where-Object {
        $e=$Book.Entries[$_]
        $e.State -in 'active','held' -and ((Get-IpText $_) -eq $Token -or
            ($Token -match '^([0-9a-f]{2}[:-]?){5}[0-9a-f]{2}$' -and ($e.Mac -replace '[:-]','') -eq ($Token -replace '[:-]','')))
    })
    if ($keys.Count -ne 1) { throw '未找到唯一租约，请用 status 核对并按 IP 指定。' }
    $ip=$keys[0]
    $old=$Book.Entries[$ip].Clone()
    if ($Force) { $Book.Entries.Remove($ip); $Book.Next=$ip }
    else { $Book.Entries[$ip].State='held'; $Book.Entries[$ip].Client='-' }
    try { Save-LeaseBook $Book } catch { $Book.Entries[$ip]=$old; throw }
    if ($Force) { return "已立即回收 $(Get-IpText $ip)。客户端仍在使用时可能冲突。" }
    return "已撤销 $(Get-IpText $ip)，保留至原租期结束（剩余 $($old.Until-$Now) 秒）。"
}

function Test-PoolAddress($Scope,[long]$Address) {
    return ($Address -ge $Scope.First -and $Address -le $Scope.Last -and !$Scope.Reserved[$Address])
}

function Find-FreeAddress($Book,[long]$Hint) {
    $s=$Book.Scope
    if ((Test-PoolAddress $s $Hint) -and !$Book.Entries[$Hint]) { return $Hint }
    $start=$Book.Next
    do {
        $ip=$Book.Next
        $Book.Next=if ($ip -eq $s.Last) { $s.First } else { $ip+1L }
        if (!$s.Reserved[$ip] -and !$Book.Entries[$ip]) { return $ip }
    } while ($Book.Next -ne $start)
    return 0L
}

function Read-WireNumber([byte[]]$Data,[int]$Offset=0) {
    return [long]$Data[$Offset]*16777216 + [long]$Data[$Offset+1]*65536 + [long]$Data[$Offset+2]*256 + $Data[$Offset+3]
}

function New-DhcpReply($Scope,[byte[]]$Request,$Type,$Address,$Ci,$ClientId,[bool]$Inform) {
    $header=[byte[]]::new(240)
    [array]::Copy($Request,$header,8)
    $header[0]=2; $header[3]=0
    $header[10]=if ($Type -eq 6) {128} else {$Request[10] -band 128}
    if ($Type -eq 5) { (Get-WireBytes $Ci).CopyTo($header,12) }
    (Get-WireBytes $Address).CopyTo($header,16)
    [array]::Copy($Request,28,$header,28,16)
    [array]::Copy($Request,236,$header,236,4)
    $buf=[Collections.Generic.List[byte]]::new()
    $buf.AddRange($header)
    Add-DhcpOption $buf 53 ([byte[]]@($Type))
    Add-DhcpOption $buf 54 (Get-WireBytes $Scope.Server)
    if ($Type -ne 6) {
        Add-DhcpOption $buf 1 (Get-WireBytes $Scope.Mask)
        if ($Scope.Gateway) { Add-DhcpOption $buf 3 (Get-WireBytes $Scope.Gateway) }
        if (!$Inform) {
            Add-DhcpOption $buf 51 (Get-WireBytes $Scope.Seconds)
            if ($Scope.Seconds -ge 3) {
                Add-DhcpOption $buf 58 (Get-WireBytes ([math]::Floor($Scope.Seconds/2)))
                Add-DhcpOption $buf 59 (Get-WireBytes ([math]::Floor($Scope.Seconds*0.875)))
            }
        }
        $buf.AddRange($Scope.Extra)
    }
    if ($ClientId -and $buf.Count+$ClientId.Length+3 -le 548) { Add-DhcpOption $buf 61 $ClientId }
    $buf.Add(255)
    while ($buf.Count -lt 300) { $buf.Add(0) }
    return ,$buf.ToArray()
}

function Invoke-DhcpPacket($Book,[byte[]]$Packet,[long]$Now) {
    if ($Packet.Length -lt 244 -or $Packet[0] -ne 1 -or $Packet[1] -ne 1 -or $Packet[2] -ne 6 -or
        (Read-WireNumber $Packet 24) -or (Read-WireNumber $Packet 236) -ne 0x63825363) { return }
    $opt=@{}
    $end=$false
    for ($i=240;$i -lt $Packet.Length;) {
        $code=[int]$Packet[$i]; $i++
        if ($code -eq 255) { $end=$true; break }
        if (!$code) { continue }
        if ($i -ge $Packet.Length -or $code -eq 82) { return }
        $length=$Packet[$i]; $i++
        if ($i+$length -gt $Packet.Length) { return }
        if ($code -in 12,50,53,54,61) {
            if (!$length -or $opt.ContainsKey($code)) { return }
            $opt[$code]=[byte[]]$Packet[$i..($i+$length-1)]
        }
        $i+=$length
    }
    if (!$end -or $opt[53].Length -ne 1 -or ($opt[61] -and $opt[61].Length -lt 2)) { return }
    foreach ($code in 50,54) { if ($opt[$code] -and $opt[$code].Length -ne 4) { return } }
    $type=$opt[53][0]
    $mac=[BitConverter]::ToString($Packet,28,6)
    $client=if ($opt[61]) { '01'+[BitConverter]::ToString($opt[61]).Replace('-','') } else { '00'+$mac.Replace('-','') }
    $label=if ($opt[12]) { [Text.Encoding]::ASCII.GetString($opt[12]) -replace '[^a-z0-9._-]','_' } else { '-' }
    $s=$Book.Scope
    $leases=$Book.Entries
    $ci=Read-WireNumber $Packet 12
    $want=if ($opt[50]) { Read-WireNumber $opt[50] } else { 0L }
    $sid=if ($opt[54]) { Read-WireNumber $opt[54] } else { 0L }
    Clear-ExpiredLeases $Book $Now
    $known=0L
    foreach ($ip in $leases.Keys) {
        if ($leases[$ip].Client -eq $client -and (Test-PoolAddress $s $ip)) { $known=$ip; break }
    }
    if ($known -and $label -eq '-') { $label=$leases[$known].Label }
    $trace="$mac ($label) xid=$([BitConverter]::ToString($Packet,4,4).Replace('-',''))"
    if ($sid -and $sid -ne $s.Server) {
        if ($type -eq 3 -and $known -and $leases[$known].State -eq 'offer') { $leases.Remove($known) }
        return @{Log="$trace 忽略其他服务器的请求"}
    }
    $address=0L
    $target=$s.Broadcast
    switch ($type) {
        1 {
            $address=if ($known) { $known } else { Find-FreeAddress $Book $want }
            if (!$address) { return @{Log="$trace DISCOVER 地址池已满"} }
            if (!$known -or $leases[$known].State -eq 'offer') {
                $leases[$address]=@{Client=$client;Mac=$mac;Label=$label;Until=$Now+60;State='offer'}
            }
            $result=2; $action='DISCOVER -> OFFER'
        }
        3 {
            if ((!$want -and !$ci) -or ($want -and $ci)) { return }
            if (!$want) { $want=$ci }
            if (!(Test-PoolAddress $s $want) -or ($leases[$want] -and $leases[$want].Client -ne $client)) {
                if (!$sid -and !$known -and !$leases[$want]) { return @{Log="$trace REQUEST 忽略未知地址"} }
                $result=6; $action="REQUEST -> NAK $(Get-IpText $want)"
            } else {
                if ($known -and $known -ne $want) { $leases.Remove($known) }
                $leases[$want]=@{Client=$client;Mac=$mac;Label=$label;Until=$Now+$s.Seconds;State='active'}
                Save-LeaseBook $Book
                $address=$want; $result=5; $action='REQUEST -> ACK'
                if ($ci) { $target=$ci }
            }
        }
        { $_ -in 4,7 } {
            $key=if ($type -eq 4) { $want } else { $ci }
            if (!$key -or $key -ne $known -or $sid -ne $s.Server) { return }
            if ($type -eq 4) {
                $leases[$key]=@{Client='-';Mac=$mac;Label=$label;Until=$Now+600;State='declined'}
                $action='DECLINE 隔离 10 分钟'
            } else { $leases.Remove($key); $action='RELEASE' }
            Save-LeaseBook $Book
            return @{Log="$trace $action $(Get-IpText $key)"}
        }
        8 {
            if (!$ci -or ($ci -band $s.Mask) -ne ($s.Server -band $s.Mask)) { return }
            $target=$ci; $action='INFORM -> ACK'; $result=5
        }
        default { return }
    }
    if ($address) { $action+=" $(Get-IpText $address) $($s.Seconds)s" }
    return @{Log="$trace $action";Destination=$target;Packet=(New-DhcpReply $s $Packet $result $address $ci $opt[61] ($type -eq 8))}
}


# 同一进程独占端口并负责防火墙规则。cleanup 跳过活跃会话。
function Clear-StaleRules {
    $removed=0
    foreach ($rule in @(Get-NetFirewallRule -ErrorAction Stop | Where-Object { $_.Group -eq 'SetIp temporary DHCPv4' })) {
        if ($rule.Name -notmatch '^SetIp-DhcpSrv-(\d+)-[0-9a-f]{32}-(Inbound|Outbound)$') { continue }
        $owner=Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue
        if ($owner -and $owner.ProcessName -in 'powershell','pwsh') { continue }
        Remove-NetFirewallRule -Name $rule.Name -ErrorAction Stop
        $removed++
    }
    Write-Host "已清理 $removed 条残留规则。"
}

function Add-SessionRules($Config,$Created) {
    $filter=@{
        Group='SetIp temporary DHCPv4';Profile='Any';Action='Allow';Protocol='UDP';LocalPort=67;RemotePort=68
        Program=[Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        InterfaceAlias=[Management.Automation.WildcardPattern]::Escape($Config.Name)
    }
    $prefix="SetIp-DhcpSrv-$PID-$([guid]::NewGuid().ToString('N'))"
    foreach ($direction in 'Inbound','Outbound') {
        $name="$prefix-$direction"
        $null=New-NetFirewallRule @filter -Name $name -DisplayName "setip dhcpsrv $direction ($PID)" -Direction $direction -ErrorAction Stop
        $Created.Add($name)
    }
}

function Remove-SessionRules($Created) {
    $failed=@()
    foreach ($name in $Created) {
        for ($attempt=1;$attempt -le 3;$attempt++) {
            try { Remove-NetFirewallRule -Name $name -ErrorAction Stop; break }
            catch {
                if ($attempt -eq 3) { $failed+=$name } else { Start-Sleep -Milliseconds 200 }
            }
        }
    }
    if ($failed.Count) { throw "规则清理失败，请运行 dhcpsrv cleanup：$($failed -join ', ')" }
}

function New-DhcpSocket([int]$Index,[int]$Port) {
    $socket=[Net.Sockets.Socket]::new('InterNetwork','Dgram','Udp')
    try {
        $socket.ExclusiveAddressUse=$true
        $socket.EnableBroadcast=$true
        $socket.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP,[Net.Sockets.SocketOptionName]::PacketInformation,$true)
        # Windows IP_UNICAST_IF 以网络字节序接收接口索引。
        $socket.SetSocketOption([Net.Sockets.SocketOptionLevel]::IP,[Net.Sockets.SocketOptionName]31,[Net.IPAddress]::HostToNetworkOrder($Index))
        [void]$socket.IOControl([int]0x9800000C,[byte[]]::new(4),$null)
        $socket.Bind([Net.IPEndPoint]::new([ipaddress]::Any,$Port))
        return $socket
    } catch { $socket.Dispose(); throw }
}

function Receive-DhcpPacket($Socket,$Index,$Port,$Buffer,[int]$Timeout=150000) {
    if (!$Socket.Poll($Timeout,[Net.Sockets.SelectMode]::SelectRead)) { return }
    [Net.EndPoint]$peer=[Net.IPEndPoint]::new([ipaddress]::Any,0)
    $flags=[Net.Sockets.SocketFlags]::None
    $info=[Net.Sockets.IPPacketInformation]::new()
    try { $size=$Socket.ReceiveMessageFrom($Buffer,0,$Buffer.Length,[ref]$flags,[ref]$peer,[ref]$info) }
    catch { if ($_.Exception.GetBaseException().SocketErrorCode -eq 'MessageSize') { return }; throw }
    if ($size -lt 1 -or $info.Interface -ne $Index -or $peer.Port -ne $Port -or ($flags -band [Net.Sockets.SocketFlags]::Truncated)) { return }
    return ,([byte[]]$Buffer[0..($size-1)])
}

function Send-DhcpPacket($Socket,$Packet,[long]$Target,[int]$Port) {
    $dest=[Net.IPEndPoint]::new([ipaddress]::new((Get-WireBytes $Target)),$Port)
    [void]$Socket.SendTo([byte[]]$Packet,$dest)
}

function Write-DhcpTrace([string]$Message) { Write-Host "[$(Get-Date -Format 'HH:mm:ss.fff')] $Message" }

function Show-ServerCommands {
    Write-Host 'status / 租约    查看 IP、MAC、主机名、状态和剩余秒数'
    Write-Host 'release / 释放 <IP或MAC> [force]    撤销后保留至原到期时间，force 立即回收'
    Write-Host 'help / 帮助    查看命令     stop / 停止    停止服务'
}

function Invoke-ConsoleCommand($Book,[string]$Line,[long]$Now) {
    $words=$Line.Trim() -split '\s+'
    switch ($words[0]) {
        { $_ -in 'stop','exit','quit','q','close','关闭','停止','退出' } { return $true }
        { $_ -in 'status','leases','状态','租约','查询' } {
            $rows=@(Get-LeaseRows $Book $Now)
            if (!$rows.Count) { Write-Host '暂无租约。' } else { $rows | Format-Table -AutoSize | Out-Host }
            break
        }
        { $_ -in 'release','释放' } {
            if ($words.Count -notin 2,3 -or ($words.Count -eq 3 -and $words[2] -notin 'force','强制')) {
                Write-Host '用法：release <IP或MAC> [force]'; break
            }
            try { Write-DhcpTrace (Revoke-Lease $Book $words[1] $Now -Force:($words.Count -eq 3)) }
            catch { Write-Host $_.Exception.Message -ForegroundColor Yellow }
            break
        }
        default { Show-ServerCommands }
    }
    return $false
}

function Show-DhcpHelp {
    Write-Host @"
dhcpsrv <网卡名或 ifIndex> [掩码] [网关] [起始IP] [结束IP] [租约] [选项=值 ...]
dhcpsrv                       使用最近一次启动配置
dhcpsrv cleanup / 清理        删除已结束会话的残留防火墙规则
dhcpsrv "USB LAN" /24 none 100 150 1h30m dns=192.168.1.1 domain-search=lab.test
默认使用当前掩码、末段 100–200、1 小时，不下发网关或 DNS。用 none 跳过参数。
仅在获准的隔离网络使用管理员终端启动。运行时输入 help 查看命令。
"@
}

function Start-DhcpServer([string[]]$Words) {
    if ($Words.Count -and $Words[0] -in 'help','帮助','-h','--help','/?') { Show-DhcpHelp; return }
    if (!(Test-Administrator)) { throw '请在管理员 CMD 或 PowerShell 中运行 dhcpsrv。' }
    if ($Words.Count -eq 1 -and $Words[0] -in 'cleanup','清理') { Clear-StaleRules; return }
    $root=Join-Path (Get-SettingsDir) 'dhcpsrv'
    $path=Join-Path $root 'config.json'
    $settings=Get-DhcpSettings $Words $path
    $config=$settings.Config
    [void][IO.Directory]::CreateDirectory($root)
    $created=[Collections.Generic.List[string]]::new()
    $socket=$null
    try {
        try { $socket=New-DhcpSocket $settings.Index 67 }
        catch { throw "无法监听 UDP 67，请检查 ICS 或其他 DHCP 服务。$($_.Exception.GetBaseException().Message)" }
        $leases=Join-Path $root ("leases-"+$config.AdapterId+'.txt')
        $book=New-LeaseBook $settings.Scope $leases ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        Clear-StaleRules
        Add-SessionRules $config $created
        if ($Words.Count) { Save-DhcpSettings $config $path }
        $gw=if ($config.Gateway) { $config.Gateway } else { '不下发' }
        Write-DhcpTrace "DHCPv4  $($config.Name) (#$($settings.Index))  $($config.Server)  UDP 67"
        Write-DhcpTrace "掩码 $($config.Mask)  网关 $gw  地址池 $($config.First)–$($config.Last)  租约 $($config.Seconds)s"
        if ($config.Options.Count) { Write-DhcpTrace "选项 $($config.Options -join ' ')" }
        Show-ServerCommands
        $timer=[Diagnostics.Stopwatch]::StartNew()
        $buffer=[byte[]]::new(4096)
        $line=''
        $interactive=![Console]::IsInputRedirected
        $inputReader=$null
        $pendingLine=$null
        if (!$interactive) {
            $inputReader=[IO.StreamReader]::new([Console]::OpenStandardInput(),[Console]::InputEncoding)
            $pendingLine=$inputReader.ReadLineAsync()
        }
        while ($true) {
            if ($interactive) {
                while ([Console]::KeyAvailable) {
                    $key=[Console]::ReadKey($true)
                    if ($key.Key -eq 'Enter') {
                        [Console]::WriteLine()
                        if (Invoke-ConsoleCommand $book $line ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) { return }
                        $line=''
                    } elseif ($key.Key -eq 'Backspace' -and $line.Length) {
                        $line=$line.Substring(0,$line.Length-1)
                        [Console]::Write([string][char]8+' '+[char]8)
                    } elseif (![char]::IsControl($key.KeyChar) -and $line.Length -lt 256) {
                        $line+=$key.KeyChar; [Console]::Write($key.KeyChar)
                    }
                }
            } elseif ($pendingLine -and $pendingLine.IsCompleted) {
                $command=$pendingLine.GetAwaiter().GetResult()
                if ($null -eq $command) { $pendingLine=$null }
                else {
                    if (Invoke-ConsoleCommand $book $command ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) { return }
                    $pendingLine=$inputReader.ReadLineAsync()
                }
            }
            if ($timer.ElapsedMilliseconds -gt 2000) {
                $same = [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | Where-Object {
                    $_.Id -eq "{$($config.AdapterId)}" -and $_.OperationalStatus -eq 'Up'
                } | Select-Object -First 1
                if (!$same -or $same.GetIPProperties().GetIPv4Properties().Index -ne $settings.Index -or
                    $config.Server -notin $same.GetIPProperties().UnicastAddresses.Address.IPAddressToString) {
                    throw '网卡断开或服务器 IPv4 已变化，停止服务。'
                }
                $timer.Restart()
            }
            $packet=Receive-DhcpPacket $socket $settings.Index 68 $buffer
            if ($null -eq $packet) { continue }
            $response=Invoke-DhcpPacket $book $packet ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
            if (!$response) { continue }
            if ($response.Packet) {
                try { Send-DhcpPacket $socket $response.Packet $response.Destination 68 }
                catch { Write-DhcpTrace "$($response.Log) 发送失败：$($_.Exception.GetBaseException().Message)"; continue }
            }
            Write-DhcpTrace $response.Log
        }
    } finally {
        if ($socket) { $socket.Dispose() }
        if ($inputReader) { $inputReader.Dispose() }
        if ($created.Count) { Remove-SessionRules $created; Write-Host '已停止服务，临时规则已删除。' }
    }
}


function Show-SetIpHelp {
    Write-Host @"
setip IP[/前缀] [网关或 none] [首选DNS] [备选DNS] [-i 网卡] [-n]
setip dhcp / 自动        IPv4 地址及 DNS 自动获取
setip dhcpv6 / 自动6     IPv6 自动配置
setip status / 状态      查看当前配置，可加 -i 网卡
setip select / 网卡      选择默认网卡，可直接跟 ifIndex、名称或唯一片段
setip help / 帮助        查看帮助
-i 或 -Interface 仅临时指定网卡；-n 或 --dry-run 可预览配置命令及将清理的地址。
省略前缀时使用 /24 或 /64。省略网关、DNS 会清空。IPv6 操作清理手动地址和默认路由。
DNS 位置填 dhcp 可自动获取 DNS，例如 setip 192.168.10.2 none dhcp。两种协议均支持。
示例  setip 192.168.10.2 none 192.168.10.1 -i 7 -n
临时 DHCPv4 服务请运行 dhcpsrv help。
"@
}

function Read-SetIpCommand([string[]]$Words) {
    $key=''; $pos=@(); $dry=$false
    for ($i=0;$i -lt $Words.Count;$i++) {
        $word=$Words[$i]
        if ($word -in '-n','--dry-run','--whatif','预览') { $dry=$true }
        elseif ($word -in '-i','-Interface','--interface','-网卡') {
            $i++
            if ($key -or $i -ge $Words.Count -or !$Words[$i].Trim()) { throw '请指定唯一的网卡参数。' }
            $key=$Words[$i]
        } else { $pos+=$word }
    }
    if (!$pos.Count) { throw '缺少操作，请运行 setip help。' }
    $cmd='apply'
    if ($pos[0] -in 'status','show','状态','查看') {
        if ($pos.Count -ne 1) { throw '用法：setip status [-i 网卡]' }
        $cmd='status'
    } elseif ($pos[0] -in 'select','adapter','nic','网卡','选择') {
        if ($pos.Count -gt 2 -or ($key -and $pos.Count -gt 1) -or $dry) { throw '用法：setip select [网卡名或 ifIndex]' }
        if ($pos.Count -eq 2) { $key=$pos[1] }
        $cmd='select'
    }
    return @{Command=$cmd;Key=$key;Words=[string[]]$pos;DryRun=$dry}
}

# 点加载供离线测试使用，不进入命令分发。
if ($MyInvocation.InvocationName -eq '.') { return }
$writer=$null
$rc=0
$started=$false
try {
    if (!$args.Count -or $args[0] -in 'help','帮助','-h','--help','/?','?') { Show-SetIpHelp; exit 0 }
    if ($args[0] -eq '__dhcpsrv') {
        Start-DhcpServer ([string[]]@($args | Select-Object -Skip 1))
        exit 0
    }
    if ($args[0] -eq 'worker') {
        if ($args.Count -lt 4 -or $args[1] -cnotmatch '^setip-[a-f0-9]{32}$' -or !(Test-Administrator)) { throw '无效的提权请求。' }
        $client=[IO.Pipes.NamedPipeClientStream]::new('.',$args[1],'Out','None','Identification')
        $client.Connect(5000)
        $writer=[IO.StreamWriter]::new($client,[Text.Encoding]::UTF8)
        $writer.AutoFlush=$true
        $id=[guid]$args[2]
        $request=Read-SetIpRequest $args[3..($args.Count-1)]
    } else {
        $opt=Read-SetIpCommand $args
        if ($opt.Command -eq 'apply') { $request=Read-SetIpRequest $opt.Words }
        $path=Join-Path (Get-SettingsDir) 'adapter.txt'
        $cards=@(Get-SetIpAdapters)
        if ($opt.Command -eq 'select') {
            if ($opt.Key) {
                $card=Find-SetIpAdapter $cards $opt.Key
                [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
                [IO.File]::WriteAllText($path,[string]$card.InterfaceGuid)
            } else { $card=Select-SetIpAdapter $cards $path -Reset }
            Write-Host "已记住默认网卡：$($card.Name) (#$($card.ifIndex))"
            exit 0
        }
        $card=Get-TargetCard $cards $path $opt.Key -ReadOnly:($opt.DryRun -or $opt.Command -eq 'status')
        $id=[guid]$card.InterfaceGuid
        Write-Host "目标网卡：$($card.Name) (#$($card.ifIndex))  $($card.Status)  $($card.InterfaceDescription)"
        if ($opt.Command -eq 'status') {
            foreach ($family in 'ipv4','ipv6') {
                try { Format-IpSnapshot (Get-IpSnapshot $card $family -VerifyDhcp:($family -eq 'ipv4' -and $card.Status -eq 'Disconnected')) | ForEach-Object { Write-Host $_ } }
                catch { Write-Host "$family 不可用：$($_.Exception.Message)"; $rc=1 }
            }
            exit $rc
        }
        if ($opt.DryRun) {
            $script:preview=$true
            Write-Host '──────── 预览，不写入 ────────'
            Set-AdapterConfig $request $card.ifIndex | ForEach-Object { Write-Host $_ }
            exit 0
        }
        if (!(Test-Administrator)) {
            $rc=Invoke-ElevatedSetIp $id $opt.Words
            exit $rc
        }
    }
    $started=$true
    Invoke-Changes $id $request | ForEach-Object {
        if ($writer) { $writer.WriteLine([string]$_) } else { Write-Host $_ }
    }
} catch {
    $rc=Get-SetIpExitCode $_.Exception
    $msg=if ($rc -eq 130) { '已取消 UAC 提权。' } else { "操作失败：$($_.Exception.Message)" }
    if ($started) { $msg+=' 已完成的操作不会自动回滚。' }
    if ($writer) { $writer.WriteLine($msg) } else { Write-Host $msg -ForegroundColor Red }
} finally { if ($writer) { $writer.Dispose() } }
exit $rc
