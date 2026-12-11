$ErrorActionPreference='Stop'
$root=Split-Path -Parent $PSScriptRoot
$dir=Join-Path ([IO.Path]::GetTempPath()) ('setip 安装测试 '+[guid]::NewGuid())
$dataDir=Join-Path ([IO.Path]::GetTempPath()) ('setip 配置测试 '+[guid]::NewGuid())
$oldDataDir=$env:SETIP_CONFIG_DIR
$env:SETIP_CONFIG_DIR=$dataDir
try {
    # 始终使用一次性目录和 -NoPath，避免改变真实安装及注册表。
    & "$root\install.cmd" $dir -NoPath
    if ($LASTEXITCODE -or !(Test-Path -LiteralPath "$dir\.setip-install.json")) { throw '自定义目录安装失败' }
    # 模拟旧安装清单。已修改的旧脚本需保留，原版则可安全升级。
    $manifest="$dir\.setip-install.json"
    $record=Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    $record.Hashes | Add-Member -NotePropertyName 'setip.ps1' -NotePropertyValue $record.Hashes.'setip-core.ps1'
    $record.Hashes.PSObject.Properties.Remove('setip-core.ps1')
    $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    Rename-Item -LiteralPath "$dir\setip-core.ps1" -NewName 'setip.ps1'
    [IO.File]::WriteAllText("$dir\setip.ps1",'local edits')
    & "$root\install.cmd" $dir -NoPath
    if ($LASTEXITCODE -ne 1 -or [IO.File]::ReadAllText("$dir\setip.ps1") -ne 'local edits') { throw '升级未保护改动过的旧脚本' }
    Copy-Item -LiteralPath "$root\setip-core.ps1" -Destination "$dir\setip.ps1" -Force
    & "$root\install.cmd" $dir -NoPath
    if ($LASTEXITCODE -or (Test-Path -LiteralPath "$dir\setip.ps1")) { throw '旧版同名脚本迁移失败' }
    $oldPath=$env:Path
    Push-Location ([IO.Path]::GetTempPath())
    try {
        $env:Path="$dir;$oldPath"
        foreach ($cmd in 'setip','dhcpsrv') {
            if ((Get-Command $cmd).Source -ne "$dir\$cmd.cmd") { throw "$cmd 没有解析到测试入口" }
            $help=& "$env:SystemRoot\System32\cmd.exe" /d /c "$cmd help"
            if ($LASTEXITCODE -or !($help -match $cmd)) { throw "CMD 启动失败 $cmd" }
            $help=& powershell.exe -NoProfile -ExecutionPolicy Restricted -Command "$cmd help; exit `$LASTEXITCODE"
            if ($LASTEXITCODE -or !($help -match $cmd)) { throw "PowerShell 启动失败 $cmd" }
        }
    } finally { $env:Path=$oldPath; Pop-Location }
    [IO.File]::WriteAllText("$dir\personal.txt",'keep')
    [IO.File]::WriteAllText("$dir\README.md",'changed')
    $service=Join-Path $dataDir 'dhcpsrv'
    [void][IO.Directory]::CreateDirectory($service)
    $known=@("$dataDir\adapter.txt","$service\config.json","$service\leases-$([guid]::NewGuid()).txt")
    $unrelated=@("$dataDir\personal.txt","$service\leases-not-a-guid.txt")
    foreach ($path in $known+$unrelated) { [IO.File]::WriteAllText($path,'test') }
    $report='' | & "$dir\uninstall.cmd" -NoPath
    if ($LASTEXITCODE -or (Test-Path -LiteralPath "$dir\setip-core.ps1")) { throw '安装目录自卸载失败' }
    if (!($report -match 'y/N') -or @($known | Where-Object { !(Test-Path -LiteralPath $_) }).Count) { throw '回车应保留配置和租约' }
    if ([IO.File]::ReadAllText("$dir\personal.txt") -ne 'keep' -or [IO.File]::ReadAllText("$dir\README.md") -ne 'changed') { throw '用户文件被删除' }
    [IO.File]::Delete("$dir\personal.txt")
    [IO.File]::Delete("$dir\README.md")
    & "$root\install.cmd" $dir -NoPath
    if ($LASTEXITCODE) { throw '再次安装失败' }
    $report='y' | & "$dir\uninstall.cmd" -NoPath
    if ($LASTEXITCODE -or !($report -match 'y/N') -or @($known | Where-Object { Test-Path -LiteralPath $_ }).Count) { throw '确认卸载后应清理配置和租约' }
    foreach ($path in $unrelated) {
        if ([IO.File]::ReadAllText($path) -ne 'test') { throw '配置目录中的其他文件被删除或修改' }
        [IO.File]::Delete($path)
    }
    [IO.Directory]::Delete($service)
    [IO.Directory]::Delete($dataDir)
    Write-Host '安装、两个命令入口、卸载保留与删除配置和租约的检查通过。'
} finally { $env:SETIP_CONFIG_DIR=$oldDataDir }
