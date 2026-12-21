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

# ---------------------------------------------------------------- 软件宏（重构宏功能）

function Enable-SoftwareMacro {
    param([string]$AppDir)

    $assetsDir = Join-Path $AppDir 'dist\assets'
    if (-not (Test-Path -LiteralPath $assetsDir)) {
        Write-Host '没找到 dist\assets，跳过软件宏补丁' -ForegroundColor Yellow
        return
    }

    # G03 V2 Pro 固件只播放宏里的键盘按键，鼠标按键类宏内容无效（左键连点之类全无反应）。
    # 所以把宏搬到电脑端回放：绑宏时固件层只写成组合键 Ctrl+Alt+F5..F10，由 ausdom-sw-macro.js
    # 轮询该组合键再用 mouse_event/keybd_event 回放宏内容。
    # 1) 改绑宏函数 re()：优先把当前键写成「组合键」并记下 键位→宏名
    $needle = 're=async(e,t=!1)=>{const i=B.getMacros[e];c([0,d.value,i.loop_number],{type:6});const y='
    $patched = 're=async(e,t=!1)=>{const i=B.getMacros[e];const hk=window.__ASM_HOTKEY__&&window.__ASM_HOTKEY__(d.value,i);if(hk){await c([0,0,0],{type:5});await n.Set_MS_ShortcutKey(d.value,hk)}else c([0,d.value,i.loop_number],{type:6});const y='
    # 2) 键位标签：绑了软件宏的键显示宏名，而不是「组合键」
    #    把当前键的组合键数据、固件里该键的宏对象一起传进去：
    #    只有确实是 Ctrl+Alt+F5..F10 哨兵组合键时才显示宏名，用户改成别的组合键后不再误显示宏名；
    #    本地绑定记录丢了还能用固件里的宏名补回来
    $needle2 = 'if(r===5)return n.deviceInfo.mouseCfg.shortCutKey[a].isMedia?'
    $patched2 = 'if(r===5){const hk=window.__ASM_MACRO_LABEL__&&window.__ASM_MACRO_LABEL__(a,n.deviceInfo.mouseCfg.shortCutKey[a],n.deviceInfo.mouseCfg.macros[a]);if(hk)return hk}if(r===5)return n.deviceInfo.mouseCfg.shortCutKey[a].isMedia?'
    # 旧版补丁升级到新版（v1 只传了键位，v2 传了键位+组合键）
    $oldLabel = 'const hk=window.__ASM_MACRO_LABEL__&&window.__ASM_MACRO_LABEL__(a);if(hk)return hk'
    $oldLabel2 = 'const hk=window.__ASM_MACRO_LABEL__&&window.__ASM_MACRO_LABEL__(a,n.deviceInfo.mouseCfg.shortCutKey[a]);if(hk)return hk'
    $newLabel = 'const hk=window.__ASM_MACRO_LABEL__&&window.__ASM_MACRO_LABEL__(a,n.deviceInfo.mouseCfg.shortCutKey[a],n.deviceInfo.mouseCfg.macros[a]);if(hk)return hk'

    # 3) 连接设备时的整表读取：官方只在键类型是「宏」时才读该键位存的宏名，
    #    软件宏键的类型是「组合键」，重启驱动后宏名就读不到了。让「组合键」也读一下：
    #    这样重启后侧键标签还能显示宏名，本地绑定记录丢了也能用固件里的宏名补回来
    $needle3 = 'if(o[0]==ho.Macro){await x4(e);const s=Pf(e);i.name=s.name,i.contexts=s.contexts}'
    $patched3 = 'if(o[0]==ho.Macro||o[0]==ho.ShortcutKey){await x4(e);const s=Pf(e);if(s){i.name=s.name,i.contexts=s.contexts}}'

    # 4) 在「特殊 → 组合键」面板点「保存并选择」时打标记：
    #    这个键最近一次是手动绑的组合键 → 清掉宏绑定，标签显示「组合键」，按这个键也不再触发软件宏
    #    （哪怕选的组合键刚好和软件宏的哨兵 Ctrl+Alt+F5..F10 一样）
    $needle4 = 'await n.Set_MS_ShortcutKey(d.value,y),se()}'
    $patched4 = 'await n.Set_MS_ShortcutKey(d.value,y),window.__ASM_SHORTCUT_SAVED__&&window.__ASM_SHORTCUT_SAVED__(d.value),se()}'
    # 5) 录制宏列表的 ✓：最近一次手动绑的组合键不打勾
    $needle5 = 'q=b(()=>{const e=n.deviceInfo.mouseCfg.macros[d.value];if(e.name){const t=B.getMacros.findIndex'
    $patched5 = 'q=b(()=>{if(window.__ASM_MACRO_HIDDEN__&&window.__ASM_MACRO_HIDDEN__(d.value))return null;const e=n.deviceInfo.mouseCfg.macros[d.value];if(e.name){const t=B.getMacros.findIndex'

    $hit = 0
    $skip = 0
    $nameReadHit = 0
    $manualHit = 0
    foreach ($f in (Get-ChildItem -LiteralPath $assetsDir -Filter '*.js' -File)) {
        $text = [System.IO.File]::ReadAllText($f.FullName)
        $newText = $text

        # 3) 组合键键位也读固件里的宏名（独立于下面两处，在另一个 js 文件里）
        if ($newText.Contains($needle3)) {
            $newText = $newText.Replace($needle3, $patched3)
            $nameReadHit++
        }
        # 4) 手动保存组合键时清掉宏绑定标记
        if ($newText.Contains($needle4)) {
            $newText = $newText.Replace($needle4, $patched4)
            $manualHit++
        }
        # 5) 手动绑的组合键，录制宏列表不打 ✓
        if ($newText.Contains($needle5)) {
            $newText = $newText.Replace($needle5, $patched5)
            $manualHit++
        }

        if ($text.Contains('__ASM_HOTKEY__')) {
            if ($newText.Contains($oldLabel)) { $newText = $newText.Replace($oldLabel, $newLabel) }
            elseif ($newText.Contains($oldLabel2)) { $newText = $newText.Replace($oldLabel2, $newLabel) }
            elseif ($newText.Contains($newLabel)) { $skip++ }
            if ($newText -ne $text) {
                $utf8 = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
                Write-Host ("  已更新键位标签回显：{0}" -f $f.Name) -ForegroundColor Green
                $hit++
            }
            continue
        }
        if ($newText.Contains($needle)) {
            $newText = $newText.Replace($needle, $patched)
            if ($newText.Contains($needle2)) { $newText = $newText.Replace($needle2, $patched2) }
            $hit++
        }
        if ($newText -ne $text) {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
            Write-Host ("  已打软件宏补丁：{0}" -f $f.Name) -ForegroundColor Green
        }
    }
    if ($nameReadHit -gt 0) { Write-Host '重启驱动后侧键标签也能显示宏名（组合键键位也读取固件里的宏名）' -ForegroundColor Green }
    if ($manualHit -gt 0) { Write-Host '绑宏显示宏名、手动绑组合键显示「组合键」，以最近一次绑定为准' -ForegroundColor Green }

    if ($hit -gt 0) {
        Write-Host '宏改为电脑端回放：鼠标按键、键盘按键、延迟、循环方式都能用' -ForegroundColor Green
    }
    elseif ($skip -gt 0) {
        Write-Host '软件宏补丁已经打过，跳过' -ForegroundColor Yellow
    }
    else {
        Write-Host '没找到宏绑定函数的代码，驱动版本可能不同，已跳过软件宏补丁' -ForegroundColor Yellow
        Write-Host '（不影响其它功能，宏仍由官方固件逻辑控制）' -ForegroundColor Gray
    }

    # 关闭渲染进程后台节流：驱动窗口最小化/被遮挡时 setTimeout 会被降频到 1 秒甚至 1 分钟
    # 一次，宏轮询和回放必须不受影响，所以在主进程里关掉 backgroundThrottling
    $electronDir = Join-Path $AppDir 'dist-electron'
    if (Test-Path -LiteralPath $electronDir) {
        $mainHit = 0
        foreach ($f in (Get-ChildItem -LiteralPath $electronDir -Filter 'main-*.js' -File)) {
            $text = [System.IO.File]::ReadAllText($f.FullName)
            if ($text.Contains('backgroundThrottling: !1')) { continue }
            $newText = $text
            if ($newText.Contains('nodeIntegration: !0,')) {
                $newText = $newText.Replace('nodeIntegration: !0,', 'nodeIntegration: !0, backgroundThrottling: !1,')
            }
            $sw = 'xe.commandLine.appendSwitch("disable-hid-blocklist");'
            if ($newText.Contains($sw)) {
                $newText = $newText.Replace($sw, $sw + 'xe.commandLine.appendSwitch("disable-background-timer-throttling");xe.commandLine.appendSwitch("disable-renderer-backgrounding");xe.commandLine.appendSwitch("disable-backgrounding-occluded-windows");')
            }
            if ($newText -ne $text) {
                $utf8 = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($f.FullName, $newText, $utf8)
                $mainHit++
                Write-Host ("  已关闭后台节流：{0}" -f $f.Name) -ForegroundColor Green
            }
        }
        if ($mainHit -gt 0) {
            Write-Host '驱动窗口最小化时软件宏也能正常连点' -ForegroundColor Green
        }
        else {
            Write-Host '后台节流已是关闭状态，跳过' -ForegroundColor Yellow
        }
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

# 9. 软件宏：把宏改成电脑端回放（固件只认键盘按键的宏）
Write-Host '处理软件宏补丁...' -ForegroundColor Cyan
Enable-SoftwareMacro -AppDir $appDir

# 10. 注入脚本
$indexHtml = Join-Path $appDir 'dist\index.html'
if (-not (Test-Path -LiteralPath $indexHtml)) {
    Stop-WithMessage '解包结果里没有 dist\index.html，版本可能不匹配。'
}

$html = Get-Content -LiteralPath $indexHtml -Raw -Encoding UTF8
$htmlChanged = $false
if ($html -notmatch [regex]::Escape($script:PatchFile)) {
    $tag = '<script>document.write(''<script src="./ausdom-perf-patch.js?t=''+Date.now()+''"><\/script>'');</script>'
    if ($html -match '</body>') {
        $html = $html.Replace('</body>', ($tag + "`r`n  </body>"))
    }
    else {
        $html = $html + "`r`n" + $tag
    }
    $htmlChanged = $true
    Write-Host '已向 index.html 注入补丁脚本' -ForegroundColor Green
}
else {
    Write-Host 'index.html 里已有补丁脚本，跳过注入' -ForegroundColor Yellow
}
if ($html -notmatch 'ausdom-sw-macro\.js') {
    $tag2 = '<script>document.write(''<script src="./ausdom-sw-macro.js?t=''+Date.now()+''"><\/script>'');</script>'
    if ($html -match '</body>') {
        $html = $html.Replace('</body>', ($tag2 + "`r`n  </body>"))
    }
    else {
        $html = $html + "`r`n" + $tag2
    }
    $htmlChanged = $true
    Write-Host '已向 index.html 注入软件宏脚本' -ForegroundColor Green
}
if ($htmlChanged) {
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($indexHtml, $html, $utf8)
}

# 11. 放补丁本体
$srcPatch = Join-Path $PSScriptRoot ('patch\' + $script:PatchFile)
if (-not (Test-Path -LiteralPath $srcPatch)) {
    Stop-WithMessage ("找不到补丁文件：{0}" -f $srcPatch)
}
Copy-Item -LiteralPath $srcPatch -Destination (Join-Path $appDir ('dist\' + $script:PatchFile)) -Force
Write-Host '已复制 ausdom-perf-patch.js' -ForegroundColor Green
$srcSwMacro = Join-Path $PSScriptRoot ('patch\ausdom-sw-macro.js')
if (Test-Path -LiteralPath $srcSwMacro) {
    Copy-Item -LiteralPath $srcSwMacro -Destination (Join-Path $appDir 'dist\ausdom-sw-macro.js') -Force
    Write-Host '已复制 ausdom-sw-macro.js' -ForegroundColor Green
}

# 12. 自检
$count = (Get-ChildItem -LiteralPath $appDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
Write-Host ''
Write-Host ("完成：resources\app 共 {0} 个文件" -f $count) -ForegroundColor Green
Write-Host '重新打开驱动，左侧菜单应出现「性能设置」。' -ForegroundColor White
Write-Host '如果没出现，先确认鼠标已连接（无线接收器要插好）。' -ForegroundColor Gray
Write-Host ''
if (-not $NonInteractive) { Read-Host '按回车退出' }
