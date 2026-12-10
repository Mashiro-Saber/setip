$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\setip.ps1"
$rules=@{}
$failure=$false
function Get-NetFirewallRule { $rules.Values }
function New-NetFirewallRule {
    param($Name,$Group,$InterfaceAlias,$Direction,$LocalPort,$RemotePort,$Protocol,$Program)
    if (!$InterfaceAlias -or !$Program -or $Protocol -ne 'UDP' -or $LocalPort -ne 67 -or $RemotePort -ne 68) { throw '过滤范围错误' }
    if ($failure -and $Direction -eq 'Outbound') { throw '模拟部分失败' }
    $rules[$Name]=@{Name=$Name;Group=$Group}
}
function Remove-NetFirewallRule($Name) { $rules.Remove($Name) }
function Get-Process($Id) { if ($Id -eq $PID) { @{ProcessName='powershell'} } }
$cfg=@{Name='USB [test]'}
$created=[Collections.Generic.List[string]]::new()
Add-SessionRules $cfg $created
if ($rules.Count -ne 2) { throw '未创建两条规则' }
$stale='SetIp-DhcpSrv-99999999-00000000000000000000000000000001-Inbound'
$rules[$stale]=@{Name=$stale;Group='SetIp temporary DHCPv4'}
$rules.other=@{Name='other';Group='SetIp temporary DHCPv4'}
Clear-StaleRules
if ($rules.ContainsKey($stale) -or $rules.Count -ne 3) { throw '残留清理影响活动规则' }
Remove-SessionRules $created
if ($rules.Count -ne 1 -or !$rules.other) { throw '正常退出清理错误' }
$created.Clear()
$failure=$true
try { Add-SessionRules $cfg $created } catch { if ($_.Exception.Message -ne '模拟部分失败') { throw } }
finally { Remove-SessionRules $created }
if ($rules.Count -ne 1 -or $created.Count -ne 1) { throw '启动失败未清理' }
Write-Host '4 项防火墙模拟检查通过，未操作系统规则。'
