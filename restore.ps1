#requires -Version 5.1
<#
    还原阿斯盾驱动到官方原版
    ------------------------------------------------------------
    删掉解包出来的 resources\app 目录，把 app.asar.bak 改回 app.asar。
    如果本来就没打过补丁，运行这个不会造成影响。
#>

[CmdletBinding()]
param(
    [string]$InstallDir = '',
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$script:ProductTag = 'AUSDOM Hub'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Request-Admin {
    $exe = (Get-Process -Id $PID).Path
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($InstallDir) { $argLine += " -InstallDir `"$InstallDir`"" }
    Start-Process -FilePath $exe -ArgumentList $argLine -Verb RunAs
    exit
}

function Find-InstallDir {
    $cands = New-Object System.Collections.ArrayList
    $regRoots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($r in $regRoots) {
        if (-not (Test-Path $r)) { continue }
        foreach ($k in (Get-ChildItem $r -ErrorAction SilentlyContinue)) {
            try { $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction Stop } catch { continue }
            if ($p.DisplayName -and $p.InstallLocation) {
                if ($p.DisplayName -match 'AUSDOM|阿斯盾') { [void]$cands.Add($p.InstallLocation) }
            }
        }
    }
    foreach ($b in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        if ($b) { [void]$cands.Add((Join-Path $b $script:ProductTag)) }
    }
    try {
        Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
            try {
                if ($_.Path -and $_.Path -match 'AUSDOM') { [void]$cands.Add((Split-Path $_.Path -Parent)) }
            } catch { }
        }
    } catch { }
    foreach ($c in $cands) {
        if (-not $c) { continue }
        $res = Join-Path $c 'resources'
        if (Test-Path -LiteralPath (Join-Path $res 'app.asar.bak')) { return $c }
        if (Test-Path -LiteralPath (Join-Path $res 'app')) { return $c }
    }
    return $null
}

Write-Host ''
Write-Host '阿斯盾驱动 - 还原官方原版' -ForegroundColor White
Write-Host ''

if (-not (Test-IsAdmin) -and -not $NonInteractive) { Request-Admin }

if (-not $InstallDir) { $InstallDir = Find-InstallDir }
if (-not $InstallDir) {
    Write-Host '没找到安装目录。' -ForegroundColor Red
    if (-not $NonInteractive) { Read-Host '按回车退出' }
    exit 1
}

$resources = Join-Path $InstallDir 'resources'
$asarLive = Join-Path $resources 'app.asar'
$asarBak = Join-Path $resources 'app.asar.bak'
$appDir = Join-Path $resources 'app'

Write-Host ("安装目录：{0}" -f $InstallDir) -ForegroundColor Green

try {
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            if ($_.Path -and $_.Path.StartsWith($InstallDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    }
} catch { }
Start-Sleep -Milliseconds 900

if (Test-Path -LiteralPath $appDir) {
    Write-Host '清理补丁解出来的文件...' -ForegroundColor Cyan
    $keepNames = @('sdk', 'drivers', 'sound')
    $tmp = Join-Path $resources 'app.keep'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    foreach ($k in $keepNames) {
        $src = Join-Path $appDir $k
        if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination (Join-Path $tmp $k) -Force }
    }
    Remove-Item -LiteralPath $appDir -Recurse -Force
    Rename-Item -LiteralPath $tmp -NewName 'app'
}

if (Test-Path -LiteralPath $asarBak) {
    if (Test-Path -LiteralPath $asarLive) { Remove-Item -LiteralPath $asarLive -Force }
    Rename-Item -LiteralPath $asarBak -NewName 'app.asar'
    Write-Host '已恢复 app.asar' -ForegroundColor Green
}
else {
    Write-Host '没有找到 app.asar.bak，可能本来就没人打过补丁。' -ForegroundColor Yellow
}

Write-Host ''
Write-Host '还原完成。' -ForegroundColor Green
if (-not $NonInteractive) { Read-Host '按回车退出' }
