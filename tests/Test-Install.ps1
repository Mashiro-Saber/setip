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
    foreach ($cmd in 'setip','dhcpsrv') {
        $help=& "$dir\$cmd.cmd" 帮助
        if ($LASTEXITCODE -or !($help -match $cmd)) { throw "启动失败 $cmd" }
    }
    [IO.File]::WriteAllText("$dir\personal.txt",'keep')
    [IO.File]::WriteAllText("$dir\README.md",'changed')
    $service=Join-Path $dataDir 'dhcpsrv'
    [void][IO.Directory]::CreateDirectory($service)
    $known=@("$dataDir\adapter.txt","$service\config.json","$service\leases-$([guid]::NewGuid()).txt")
    $unrelated=@("$dataDir\personal.txt","$service\leases-not-a-guid.txt")
    foreach ($path in $known+$unrelated) { [IO.File]::WriteAllText($path,'test') }
    $report='' | & "$dir\uninstall.cmd" -NoPath
    if ($LASTEXITCODE -or (Test-Path -LiteralPath "$dir\setip.ps1")) { throw '安装目录自卸载失败' }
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
