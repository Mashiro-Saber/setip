#requires -Version 5.1
param(
    [Parameter(Position=0)][string]$TargetDir,
    [switch]$Uninstall,
    [switch]$CheckOnly,
    [switch]$NoPath
)
$ErrorActionPreference='Stop'
$files=@('setip.cmd','dhcpsrv.cmd','setip.ps1','install.cmd','uninstall.cmd','install.ps1','README.md')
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
    if ($Uninstall) {
        if (!$old) { throw '未找到安装清单，未删除任何文件。请指定安装时的目录。' }
        if ($CheckOnly) { Write-Host "可卸载：$dir"; exit 0 }
        if (!$NoPath -and $old.AddedPath) { $null=Update-UserPath $dir -Remove }
        foreach ($file in $files) {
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
        Write-Host '卸载完成，用户配置和租约已保留。请重新打开终端。'
        exit 0
    }
    foreach ($file in $files) {
        if (!(Test-Path -LiteralPath (Join-Path $PSScriptRoot $file) -PathType Leaf)) { throw "缺少 $file" }
    }
    if ($CheckOnly) { Write-Host '安装文件检查通过。'; exit 0 }
    if ($dir -eq $PSScriptRoot) { throw '请从独立的解压目录运行安装脚本，或直接使用当前目录中的命令。' }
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
    $record=[ordered]@{Product='setip-cli';Directory=$dir;AddedPath=[bool]$old.AddedPath;Hashes=$hashes}
    $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    if (!$NoPath -and (Update-UserPath $dir)) {
        $record.AddedPath=$true
        $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $manifest -Encoding UTF8
    }
    Write-Host "已安装至 $dir。重新打开终端后运行 setip help。若 PATH 尚未刷新，请注销后重新登录。"
} catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
