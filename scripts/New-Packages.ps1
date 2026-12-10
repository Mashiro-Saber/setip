# Windows PowerShell 5.1. Package only reviewed project files, never local state.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = Split-Path -Parent $PSScriptRoot
$outDir = Join-Path $root 'dist'
[void][IO.Directory]::CreateDirectory($outDir)

$runtime = @(
    'README.md','install.cmd','uninstall.cmd','install.ps1','setip.cmd','dhcpsrv.cmd','setip.ps1'
)
$source = $runtime + @(
    '.gitignore','.gitattributes','scripts/New-Packages.ps1',
    'tests/Test-SetIp.ps1','tests/Test-DhcpSrv.ps1','tests/Test-Firewall.ps1','tests/Test-Install.ps1'
)
foreach ($file in $source) {
    if (!(Test-Path -LiteralPath (Join-Path $root $file) -PathType Leaf)) { throw "缺少文件 $file" }
}
function New-SetIpArchive([string]$Name,[string[]]$Files) {
    $dest = Join-Path $outDir $Name
    $temp = "$dest.$([guid]::NewGuid()).tmp"
    try {
        $zip = [IO.Compression.ZipFile]::Open($temp,'Create',[Text.Encoding]::UTF8)
        try {
            foreach ($file in $Files | Sort-Object) {
                $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,(Join-Path $root $file),"setip/$file",'Optimal')
            }
        } finally { $zip.Dispose() }
        Move-Item -LiteralPath $temp -Destination $dest -Force
        $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Host "$Name  $($Files.Count) 个文件"
        return "$hash  $Name"
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
$hashes = @(
    New-SetIpArchive 'setip-github.zip' $source
    New-SetIpArchive 'setip-release.zip' $runtime
)
$hashes | Set-Content -LiteralPath (Join-Path $outDir 'SHA256SUMS.txt') -Encoding ASCII
