#requires -Version 5.1
param(
    [Parameter(Position=0)][string]$TargetDir,
    [switch]$Uninstall,
    [switch]$CheckOnly,
    [switch]$NoPath
)
$ErrorActionPreference='Stop'
$files=@('setip.cmd','dhcpsrv.cmd','setip-core.ps1','install.cmd','uninstall.cmd','install.ps1','README.md')
$marker='.setip-install.json'

function Get-PackageHash([string]$FilePath) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($FilePath))).Replace('-','') }
    finally { $sha.Dispose() }
}

function Update-UserPath([string]$Dir,[switch]$Remove) {
    $key=[Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $raw=[string]$key.GetValue('Path','',[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $kept=@($raw.Split(';') | Where-Object { [Environment]::ExpandEnvironmentVariables($_.Trim('"')).TrimEnd('\') -ne $Dir })
        $present=$kept.Count -ne $raw.Split(';').Count
        if ($Remove -and !$present -or !$Remove -and $present) { return $false }
        $new=if ($Remove) { $kept -join ';' } elseif ($raw) { $raw.TrimEnd(';')+';'+$Dir } else { $Dir }
        $kind=if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $key.SetValue('Path',$new,$kind)
        return $true
    } finally { $key.Dispose() }
}

function Get-SavedConfigFiles([string]$DataDir) {
    # 自定义数据目录可以与其他程序共用。只枚举本工具的文件，不递归，不跟随链接。
    if (!(Test-Path -LiteralPath $DataDir -PathType Container)) { return }
    $base=Get-Item -LiteralPath $DataDir -Force
    if ($base.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
    $adapter=Join-Path $base.FullName 'adapter.txt'
    if (Test-Path -LiteralPath $adapter -PathType Leaf) {
        $item=Get-Item -LiteralPath $adapter -Force
        if (!($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $item }
    }
    $service=Join-Path $base.FullName 'dhcpsrv'
    if (!(Test-Path -LiteralPath $service -PathType Container)) { return }
    if ((Get-Item -LiteralPath $service -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
    Get-ChildItem -LiteralPath $service -File -Force | Where-Object {
        !($_.Attributes -band [IO.FileAttributes]::ReparsePoint) -and
        ($_.Name -eq 'config.json' -or $_.Name -match '^leases-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.txt$')
    }
}

try {
    if (!$TargetDir) {
        $TargetDir=if (Test-Path -LiteralPath (Join-Path $PSScriptRoot $marker)) { $PSScriptRoot }
                   else { Join-Path $env:LOCALAPPDATA 'Programs\setip' }
    }
    $dir=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TargetDir).TrimEnd('\')
    if ($dir.Contains(';') -or $dir -match '^[A-Za-z]:$') { throw '请选择不含分号的独立子目录。' }
    $manifest=Join-Path $dir $marker
    $old=$null
    if (Test-Path -LiteralPath $manifest) {
        $old=Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($old.Product -ne 'setip-cli' -or $old.Directory -ne $dir) { throw '安装清单与目标目录不符。' }
    }
    $legacyName='setip.ps1'
    $legacyPath=Join-Path $dir $legacyName
    if ($Uninstall) {
        if (!$old) { throw '未找到安装清单，未删除任何文件。请指定安装时的目录。' }
        if ($CheckOnly) { Write-Host "可卸载：$dir"; exit 0 }
        $dataDir=if ([string]::IsNullOrWhiteSpace($env:SETIP_CONFIG_DIR)) { Join-Path $env:LOCALAPPDATA 'setip' }
                 else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($env:SETIP_CONFIG_DIR) }
        $savedFiles=@(Get-SavedConfigFiles $dataDir)
        $deleteSaved=$false
        if ($savedFiles.Count) {
            Write-Host "配置目录 $dataDir 中有 $($savedFiles.Count) 个默认网卡、DHCP 服务配置或租约文件。"
            Write-Host '删除租约后，仍在使用地址的客户端可能发生地址冲突。请先停止 DHCP 服务。'
            Write-Host -NoNewline '卸载时同时删除上述文件吗？[y/N] '
            $answer=[Console]::ReadLine()
            $deleteSaved=$null -ne $answer -and $answer.Trim() -in 'y','yes','是'
        }
        if ($deleteSaved) {
            foreach ($saved in $savedFiles) { Remove-Item -LiteralPath $saved.FullName -Force -ErrorAction Stop }
        }
        if (!$NoPath -and $old.AddedPath) { $null=Update-UserPath $dir -Remove }
        $installedFiles=$files
        if ($old.Hashes.$legacyName) { $installedFiles+=@($legacyName) }
        foreach ($file in $installedFiles) {
            $dest=Join-Path $dir $file
            if (!(Test-Path -LiteralPath $dest -PathType Leaf)) { continue }
            if ((Get-PackageHash $dest) -eq $old.Hashes.$file) {
                Remove-Item -LiteralPath $dest -Force
            } else { Write-Host "保留改动过的文件 $dest" }
        }
        Remove-Item -LiteralPath $manifest -Force
        if (!(Get-ChildItem -LiteralPath $dir -Force) -and $dir -ne (Get-Location).Path) {
            [IO.Directory]::Delete($dir)
        }
        if ($deleteSaved) { Write-Host '卸载完成，已删除所列配置和租约。' }
        elseif ($savedFiles.Count) { Write-Host '卸载完成，配置和租约已保留。' }
        else { Write-Host '卸载完成，当前配置目录中没有可清理的文件。' }
        exit 0
    }
    foreach ($file in $files) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) { throw "缺少 $file" }
    }
    if ($CheckOnly) { Write-Host '安装文件检查通过。'; exit 0 }
    if ($dir -eq $PSScriptRoot) { throw '请从独立的解压目录运行安装脚本，或直接使用当前目录中的命令。' }
    $removeLegacy=Test-Path -LiteralPath $legacyPath
    if ($removeLegacy -and (!$old.Hashes.$legacyName -or !(Test-Path -LiteralPath $legacyPath -PathType Leaf) -or (Get-PackageHash $legacyPath) -ne $old.Hashes.$legacyName)) {
        throw "目标中的 $legacyPath 与命令同名。请先将它备份到安装目录外，再重新安装。"
    }
    $hashes=[ordered]@{}
    foreach ($file in $files) {
        $dest=Join-Path $dir $file
        if ((Test-Path -LiteralPath $dest) -and (!$old -or (Get-PackageHash $dest) -ne $old.Hashes.$file)) {
            throw "目标有同名或修改过的文件，请先备份或更换安装目录：$dest"
        }
        $hashes[$file]=Get-PackageHash (Join-Path $PSScriptRoot $file)
    }
    [void][IO.Directory]::CreateDirectory($dir)
    foreach ($file in $files) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $dir -Force }
    if ($removeLegacy) { Remove-Item -LiteralPath $legacyPath -Force }
    $record=[ordered]@{Product='setip-cli';Directory=$dir;AddedPath=[bool]$old.AddedPath;Hashes=$hashes}
    $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    if (!$NoPath -and (Update-UserPath $dir)) {
        $record.AddedPath=$true
        $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    }
    Write-Host "已安装至 $dir。重新打开终端后运行 setip help。若 PATH 尚未刷新，请注销后重新登录。"
} catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
