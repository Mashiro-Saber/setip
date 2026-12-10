$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$dir=Join-Path ([IO.Path]::GetTempPath()) ('setip 安装测试 '+[guid]::NewGuid())
# 始终使用一次性目录和 -NoPath，避免改变真实安装及注册表。
& "$root\install.cmd" $dir -NoPath
if ($LASTEXITCODE -or !(Test-Path -LiteralPath "$dir\.setip-install.json")) { throw '自定义目录安装失败' }
foreach ($cmd in 'setip','dhcpsrv') {
    $help=& "$dir\$cmd.cmd" 帮助
    if ($LASTEXITCODE -or !($help -match $cmd)) { throw "启动失败 $cmd" }
}
[IO.File]::WriteAllText("$dir\personal.txt",'keep')
[IO.File]::WriteAllText("$dir\README.md",'changed')
& "$dir\uninstall.cmd" -NoPath
if ($LASTEXITCODE -or (Test-Path -LiteralPath "$dir\setip.ps1")) { throw '安装目录自卸载失败' }
if ([IO.File]::ReadAllText("$dir\personal.txt") -ne 'keep' -or [IO.File]::ReadAllText("$dir\README.md") -ne 'changed') { throw '用户文件被删除' }
[IO.File]::Delete("$dir\personal.txt")
[IO.File]::Delete("$dir\README.md")
[IO.Directory]::Delete($dir)
Write-Host '5 项安装、入口和卸载检查通过。'
