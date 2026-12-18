#requires -Version 5.1
<#
    阿斯盾 G03 V2 Pro 驱动「性能设置」页补丁
    ------------------------------------------------------------
    给官方驱动（V1.6.7）把「性能设置」页补出来。
    做法：把 resources\app.asar 解包成 resources\app 目录，
          在 index.html 末尾注入一行脚本，加载 ausdom-perf-patch.js。
    不修改官方任何二进制文件，官方 app.asar 会原样备份成 app.asar.bak。

    用法：
      1. 先装好官方驱动并运行一次，确认能识别到鼠标
      2. 右键本文件 →「使用 PowerShell 运行」（会自动请求管理员权限）
      3. 重新打开驱动，左侧会多出「性能设置」

    还原：
      运行 restore.ps1（或 一键还原.bat），会把 app.asar.bak 换回来
#>

[CmdletBinding()]
param(
    [string]$InstallDir = '',
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$script:ProductTag = 'AUSDOM Hub'
$script:PatchFile = 'ausdom-perf-patch.js'

# ---------------------------------------------------------------- 基础

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Request-Admin {
    $exe = (Get-Process -Id $PID).Path
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    if ($InstallDir) { $argLine += " -InstallDir `"$InstallDir`"" }
    Write-Host '需要管理员权限，正在重新启动...' -ForegroundColor Yellow
    Start-Process -FilePath $exe -ArgumentList $argLine -Verb RunAs
    exit
}

function Stop-WithMessage {
    param([string]$Message, [int]$Code = 1)
    if ($Message) { Write-Host $Message -ForegroundColor Red }
    if (-not $NonInteractive) { Read-Host '按回车退出' }
    exit $Code
}

# ---------------------------------------------------------------- 找安装目录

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

    $bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)
    foreach ($b in $bases) {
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
        foreach ($r in @('resources')) {
            $res = Join-Path $c $r
            if ((Test-Path -LiteralPath (Join-Path $res 'app.asar')) -or
                (Test-Path -LiteralPath (Join-Path $res 'app.asar.bak'))) {
                return $c
            }
        }
    }
    return $null
}

# ---------------------------------------------------------------- asar 解包

function Get-AsarIndex {
    param([string]$Path)

    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $b8 = New-Object byte[] 8
        $n = $fs.Read($b8, 0, 8)
        if ($n -lt 8) { throw "文件太小，不是有效的 asar" }
        $headerSize = [BitConverter]::ToUInt32($b8, 4)
        if ($headerSize -le 0 -or $headerSize -gt 64MB) { throw "asar 头长度异常: $headerSize" }

        $hb = New-Object byte[] $headerSize
        $off = 0
        while ($off -lt $headerSize) {
            $n = $fs.Read($hb, $off, $headerSize - $off)
            if ($n -le 0) { break }
            $off += $n
        }
        $jsonLen = [BitConverter]::ToUInt32($hb, 4)
        $json = [System.Text.Encoding]::UTF8.GetString($hb, 8, $jsonLen)

        return [pscustomobject]@{
            Header    = ($json | ConvertFrom-Json)
            HeaderSize = $headerSize
            DataStart = (8 + $headerSize)
        }
    }
    finally { $fs.Dispose() }
}

function Get-AsarFileList {
    param($Node, [string]$Prefix)

    $result = New-Object System.Collections.ArrayList
    $names = @()
    foreach ($p in $Node.PSObject.Properties) { $names += $p.Name }

    if ($names -contains 'files') {
        foreach ($p in $Node.files.PSObject.Properties) {
            $sub = Get-AsarFileList -Node $p.Value -Prefix ($Prefix + $p.Name + '/')
            foreach ($x in $sub) { [void]$result.Add($x) }
        }
    }
    else {
        $size = 0; $offset = -1; $isUnpacked = $false
        foreach ($p in $Node.PSObject.Properties) {
            switch ($p.Name) {
                'size' { $size = [int64]$p.Value }
                'offset' { $offset = [int64]$p.Value }
                'unpacked' { if ($p.Value -eq $true) { $isUnpacked = $true } }
            }
        }
        [void]$result.Add([pscustomobject]@{
                Rel      = $Prefix.TrimEnd('/')
                Size     = $size
                Offset   = $offset
                Unpacked = $isUnpacked
            })
    }
    return $result
}

function Expand-Asar {
    param(
        [string]$AsarPath,
        [string]$OutDir
    )

    Write-Host '读取 asar 目录表...' -ForegroundColor Cyan
    $idx = Get-AsarIndex -Path $AsarPath
    $all = Get-AsarFileList -Node $idx.Header -Prefix ''
    Write-Host ("共 {0} 个文件条目" -f $all.Count) -ForegroundColor Cyan

    $unpackedRoot = Join-Path (Split-Path -Parent $AsarPath) 'app.asar.unpacked'

    if (-not (Test-Path -LiteralPath $OutDir)) {
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    }

    $packed = @($all | Where-Object { (-not $_.Unpacked) -and $_.Offset -ge 0 } | Sort-Object Offset)
    $fromUnpacked = @($all | Where-Object { $_.Unpacked })

    $fs = [System.IO.File]::OpenRead($AsarPath)
    try {
        $total = $packed.Count
        $i = 0
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        foreach ($e in $packed) {
            $dest = Join-Path $OutDir ($e.Rel -replace '/', '\')
            $dir = Split-Path -Parent $dest
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
            }
            $buf = New-Object byte[] $e.Size
            $fs.Position = $idx.DataStart + $e.Offset
            $read = 0
            while ($read -lt $e.Size) {
                $n = $fs.Read($buf, $read, ($e.Size - $read))
                if ($n -le 0) { break }
                $read += $n
            }
            [System.IO.File]::WriteAllBytes($dest, $buf)
            $i++
            if ($i % 1000 -eq 0) {
                Write-Host ("  已解出 {0}/{1}  ({2:N0}s)" -f $i, $total, $sw.Elapsed.TotalSeconds)
            }
        }
        Write-Host ("  已解出 {0}/{1}  ({2:N0}s)" -f $total, $total, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    }
    finally { $fs.Dispose() }

    if ($fromUnpacked.Count -gt 0) {
        Write-Host ("从 app.asar.unpacked 取回 {0} 个原生模块..." -f $fromUnpacked.Count) -ForegroundColor Cyan
        $miss = 0
        foreach ($e in $fromUnpacked) {
            $src = Join-Path $unpackedRoot ($e.Rel -replace '/', '\')
            if (-not (Test-Path -LiteralPath $src)) { $miss++; continue }
            $dest = Join-Path $OutDir ($e.Rel -replace '/', '\')
            $dir = Split-Path -Parent $dest
            if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
            }
            Copy-Item -LiteralPath $src -Destination $dest -Force
        }
        if ($miss -gt 0) { Write-Host ("  警告：有 {0} 个 unpacked 文件没找到" -f $miss) -ForegroundColor Yellow }
    }
}

# ---------------------------------------------------------------- 放开单键映射

function Enable-SingleKeyShortcut {
    param([string]$AppDir)

    $assetsDir = Join-Path $AppDir 'dist\assets'
    if (-not (Test-Path -LiteralPath $assetsDir)) {
        Write-Host '没找到 dist\assets，跳过单键限制处理' -ForegroundColor Yellow
        return
    }

    # 官方把「组合键至少选一个修饰键」写死在这里，导致没法直接设成单键
    $needle = 'if(!e.length){X.warning(s("keySettings.special.item2.tip1"));return}'
    $patched = 'if(!e.length&&!k.value){X.warning(s("keySettings.special.item2.tip1"));return}'

    $hit = 0
    $skip = 0
    foreach ($f in (Get-ChildItem -LiteralPath $assetsDir -Filter '*.js' -File)) {
        $text = [System.IO.File]::ReadAllText($f.FullName)
        if ($text.Contains($patched)) { $skip++; continue }
        if ($text.Contains($needle)) {
            $newText = $text.Replace($needle, $patched)
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
            Write-Host ("  已放开单键限制：{0}" -f $f.Name) -ForegroundColor Green
            $hit++
        }
    }

    if ($hit -gt 0) {
        Write-Host '组合键里不选 Ctrl/Shift/Alt/Win 也能保存成单键' -ForegroundColor Green
    }
    elseif ($skip -gt 0) {
        Write-Host '单键限制已经是放开状态，跳过' -ForegroundColor Yellow
    }
    else {
        Write-Host '没找到「组合键必选修饰键」那段代码，驱动版本可能不同，已跳过' -ForegroundColor Yellow
        Write-Host '（不影响其它功能，单键限制仍由官方逻辑控制）' -ForegroundColor Gray
    }
}

# ---------------------------------------------------------------- 修复宏绑定槽位

function Fix-MacroSlot {
    param([string]$AppDir)

    $assetsDir = Join-Path $AppDir 'dist\assets'
    if (-not (Test-Path -LiteralPath $assetsDir)) {
        Write-Host '没找到 dist\assets，跳过宏绑定修复' -ForegroundColor Yellow
        return
    }

    # 官方把写宏的按键槽位写死成 5 号槽，不管界面里选的是哪个键，宏都往 5 号槽里写
    # 改成写到当前选中的按键槽位（同文件的 d.value 就是当前选中的键）
    $needle = 'c([0,5,i.loop_number],{type:6})'
    $patched = 'c([0,d.value,i.loop_number],{type:6})'

    $hit = 0
    $skip = 0
    foreach ($f in (Get-ChildItem -LiteralPath $assetsDir -Filter '*.js' -File)) {
        $text = [System.IO.File]::ReadAllText($f.FullName)
        if ($text.Contains($patched)) { $skip++; continue }
        if ($text.Contains($needle)) {
            $newText = $text.Replace($needle, $patched)
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
            Write-Host ("  已修复宏绑定槽位：{0}" -f $f.Name) -ForegroundColor Green
            $hit++
        }
    }

    if ($hit -gt 0) {
        Write-Host '宏会写到当前选中的按键，不再固定写到 5 号槽' -ForegroundColor Green
    }
    elseif ($skip -gt 0) {
        Write-Host '宏绑定槽位已经是修复状态，跳过' -ForegroundColor Yellow
    }
    else {
        Write-Host '没找到宏绑定槽位的代码，驱动版本可能不同，已跳过' -ForegroundColor Yellow
        Write-Host '（不影响其它功能，宏仍由官方逻辑控制）' -ForegroundColor Gray
    }
}

# ---------------------------------------------------------------- 放开左键设置

function Unlock-LeftKey {
    param([string]$AppDir)

    $assetsDir = Join-Path $AppDir 'dist\assets'
    if (-not (Test-Path -LiteralPath $assetsDir)) {
        Write-Host '没找到 dist\assets，跳过左键解锁' -ForegroundColor Yellow
        return
    }

    # 官方把 Lock_Left_key_Setting 设成 true：点鼠标图上的「左键」只会提示
    # 「请至少保留一个"左键"功能」，根本选不中，所以左键没法设宏/快捷键
    # 把 return!!(x&&x.Lock_Left_key_Setting) 的判断改成 return!1（false）即可
    $rx = [regex]'return!!\((\w+)&&\1\.Lock_Left_key_Setting\)'

    $hit = 0
    foreach ($f in (Get-ChildItem -LiteralPath $assetsDir -Filter '*.js' -File)) {
        $text = [System.IO.File]::ReadAllText($f.FullName)
        if ($rx.IsMatch($text)) {
            $newText = $rx.Replace($text, 'return!1')
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
            Write-Host ("  已放开左键限制：{0}" -f $f.Name) -ForegroundColor Green
            $hit++
        }
    }

    if ($hit -gt 0) {
        Write-Host '现在可以选中「左键」并给它设宏、快捷键或普通按键功能' -ForegroundColor Green
    }
    else {
        Write-Host '没找到左键锁定判断的代码（可能已改过或版本不同），跳过' -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------- 主流程

Write-Host ''
Write-Host '========================================' -ForegroundColor White
Write-Host ' 阿斯盾 G03 V2 Pro 性能设置页补丁' -ForegroundColor White
Write-Host '========================================' -ForegroundColor White
Write-Host ''

if (-not (Test-IsAdmin) -and -not $NonInteractive) { Request-Admin }

if (-not $InstallDir) {
    Write-Host '正在查找驱动安装目录...' -ForegroundColor Cyan
    $InstallDir = Find-InstallDir
}

if (-not $InstallDir) {
    Write-Host '没找到阿斯盾驱动的安装目录。' -ForegroundColor Red
    Write-Host '请先安装官方驱动（V1.6.7）并至少运行一次，或者手动指定：' -ForegroundColor Yellow
    Write-Host '  .\apply.ps1 -InstallDir "C:\Program Files\AUSDOM Hub"' -ForegroundColor Gray
    Write-Host ''
    Stop-WithMessage ''
}

$resources = Join-Path $InstallDir 'resources'
$asarLive = Join-Path $resources 'app.asar'
$asarBak = Join-Path $resources 'app.asar.bak'
$appDir = Join-Path $resources 'app'

if (-not (Test-Path -LiteralPath $asarLive) -and -not (Test-Path -LiteralPath $asarBak)) {
    Stop-WithMessage ("目录里没有 app.asar：{0}" -f $resources)
}

Write-Host ("安装目录：{0}" -f $InstallDir) -ForegroundColor Green
Write-Host ''

# 1. 关掉正在运行的驱动
Write-Host '关闭正在运行的驱动...' -ForegroundColor Cyan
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

# 2. 准备官方 asar 源，并确保有备份
if (Test-Path -LiteralPath $asarLive) {
    if (Test-Path -LiteralPath $asarBak) {
        Remove-Item -LiteralPath $asarBak -Force
    }
    Write-Host '备份原始 app.asar → app.asar.bak' -ForegroundColor Cyan
    Rename-Item -LiteralPath $asarLive -NewName 'app.asar.bak'
}
$asarSrc = $asarBak
if (-not (Test-Path -LiteralPath $asarSrc)) {
    Stop-WithMessage '找不到可用的 app.asar，安装可能不完整。'
}

# 3. 把旧的 app 目录挪开（官方安装在这个目录里放了自己的 sdk / drivers / sound）
$oldApp = Join-Path $resources 'app.old'
if (Test-Path -LiteralPath $oldApp) { Remove-Item -LiteralPath $oldApp -Recurse -Force }
if (Test-Path -LiteralPath $appDir) {
    Write-Host '挪开旧的 app 目录...' -ForegroundColor Cyan
    Rename-Item -LiteralPath $appDir -NewName 'app.old'
}

# 4. 解包
Write-Host '解包 app.asar（约 350MB，8~20 秒）...' -ForegroundColor Cyan
Expand-Asar -AsarPath $asarSrc -OutDir $appDir

# 5. 把官方自带的实体文件补回去（asar 里没有 sdk / drivers / sound）
if (Test-Path -LiteralPath $oldApp) {
    $restored = 0
    foreach ($f in (Get-ChildItem -LiteralPath $oldApp -Recurse -File -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring($oldApp.Length).TrimStart('\')
        if ($rel -eq $script:PatchFile) { continue }
        $dest = Join-Path $appDir $rel
        if (-not (Test-Path -LiteralPath $dest)) {
            $d = Split-Path -Parent $dest
            if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
            $restored++
        }
    }
    Write-Host ("补回官方自带文件 {0} 个（音效 SDK / 驱动 / 音效样本）" -f $restored) -ForegroundColor Green
    Remove-Item -LiteralPath $oldApp -Recurse -Force
}

# 6. 放开「组合键必须带修饰键」的限制，让按键可以直接设成单键
Write-Host '处理单键映射限制...' -ForegroundColor Cyan
Enable-SingleKeyShortcut -AppDir $appDir

# 7. 修复宏只能写到 5 号槽的问题，改成写到当前选中的按键
Write-Host '处理宏绑定槽位...' -ForegroundColor Cyan
Fix-MacroSlot -AppDir $appDir

# 8. 放开左键，让左键也能被选中设置宏/快捷键
Write-Host '处理左键锁定...' -ForegroundColor Cyan
Unlock-LeftKey -AppDir $appDir

# 9. 注入脚本
$indexHtml = Join-Path $appDir 'dist\index.html'
if (-not (Test-Path -LiteralPath $indexHtml)) {
    Stop-WithMessage '解包结果里没有 dist\index.html，版本可能不匹配。'
}

$html = Get-Content -LiteralPath $indexHtml -Raw -Encoding UTF8
if ($html -notmatch [regex]::Escape($script:PatchFile)) {
    $tag = '<script>document.write(''<script src="./ausdom-perf-patch.js?t=''+Date.now()+''"><\/script>'');</script>'
    if ($html -match '</body>') {
        $html = $html.Replace('</body>', ($tag + "`r`n  </body>"))
    }
    else {
        $html = $html + "`r`n" + $tag
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($indexHtml, $html, $utf8)
    Write-Host '已向 index.html 注入补丁脚本' -ForegroundColor Green
}
else {
    Write-Host 'index.html 里已有补丁脚本，跳过注入' -ForegroundColor Yellow
}

# 10. 放补丁本体
$srcPatch = Join-Path $PSScriptRoot ('patch\' + $script:PatchFile)
if (-not (Test-Path -LiteralPath $srcPatch)) {
    Stop-WithMessage ("找不到补丁文件：{0}" -f $srcPatch)
}
Copy-Item -LiteralPath $srcPatch -Destination (Join-Path $appDir ('dist\' + $script:PatchFile)) -Force
Write-Host '已复制 ausdom-perf-patch.js' -ForegroundColor Green

# 11. 自检
$count = (Get-ChildItem -LiteralPath $appDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
Write-Host ''
Write-Host ("完成：resources\app 共 {0} 个文件" -f $count) -ForegroundColor Green
Write-Host '重新打开驱动，左侧菜单应出现「性能设置」。' -ForegroundColor White
Write-Host '如果没出现，先确认鼠标已连接（无线接收器要插好）。' -ForegroundColor Gray
Write-Host ''
if (-not $NonInteractive) { Read-Host '按回车退出' }
