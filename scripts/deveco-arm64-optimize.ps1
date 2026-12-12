#Requires -Version 7.0
<#
.SYNOPSIS
  通用 DevEco Studio (Windows on ARM) 优化工具：把 x64 模拟负载转成原生 ARM64 执行。

.DESCRIPTION
  在任意 Windows ARM64 机器、任意安装路径下：
    Recon       只读侦察：发现所有 DevEco 安装、架构、配置目录、安装间冲突。
    DeployNode  下载与 IDE 自带版本对齐的 ARM64 Node，并冒烟测试 hvigor / ohpm。
    Apply       写入 vmoptions（JVM 参数 + ide.node.location）、ace.nodejs.path、
                各工程 nodeInterpreter、可选插件裁剪、用户环境变量；全部先备份。
    Verify      读日志与进程，核对优化是否真的生效。
    Rollback    从最近（或指定）备份恢复。
  不写死任何机器路径；所有目标目录来自参数或自动发现。

.PARAMETER Action
  Recon | DeployNode | Apply | Verify | Rollback

.EXAMPLE
  ./deveco-arm64-optimize.ps1 Recon

.EXAMPLE
  ./deveco-arm64-optimize.ps1 DeployNode -IdeHome 'D:\Apps\DevEco Studio'

.EXAMPLE
  ./deveco-arm64-optimize.ps1 Apply -IdeHome 'D:\Apps\DevEco Studio' -DisablePlugins

.EXAMPLE
  ./deveco-arm64-optimize.ps1 Verify -IdeHome 'D:\Apps\DevEco Studio' -StartIde

.EXAMPLE
  ./deveco-arm64-optimize.ps1 Rollback -IdeHome 'D:\Apps\DevEco Studio'
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('Recon', 'DeployNode', 'Apply', 'Verify', 'Rollback')]
    [string]$Action = 'Recon',

    [string]$IdeHome,
    [string]$NodeHome,
    [string]$StateDir,
    [string]$NodeVersion,
    [string[]]$ProjectRoots,
    [string]$BackupDir,
    [int]$HeapMb = 0,
    [switch]$DisablePlugins,
    [switch]$StartIde,
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

if (-not $StateDir) { $StateDir = Join-Path $env:LOCALAPPDATA 'DevEcoTools' }
if (-not $NodeHome) { $NodeHome = Join-Path $StateDir 'node-arm64' }

function Write-Section([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "   [OK]   $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "   [info] $Text" }
function Write-Warn([string]$Text) { Write-Host "   [WARN] $Text" -ForegroundColor Yellow }

function Get-PEArch([string]$Path) {
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $br = [System.IO.BinaryReader]::new($fs)
            $fs.Position = 0x3C
            $pe = $br.ReadInt32()
            $fs.Position = $pe + 4
            $machine = $br.ReadUInt16()
        } finally { $fs.Dispose() }
        switch ($machine) {
            0x8664 { 'x64' }
            0xAA64 { 'ARM64' }
            0x014c { 'x86' }
            default { '0x{0:X}' -f $machine }
        }
    } catch { 'unknown' }
}

function Get-IdeInfo([string]$ExePath) {
    $bin = Split-Path $ExePath -Parent
    $ideRoot = Split-Path $bin -Parent
    $productInfo = Join-Path $ideRoot 'product-info.json'
    if (-not (Test-Path $productInfo)) { return $null }
    try { $pi = Get-Content $productInfo -Raw | ConvertFrom-Json } catch { return $null }

    $launch = @($pi.launch) | Where-Object { $_.os -eq 'Windows' } | Select-Object -First 1
    $jbrRelease = Join-Path $ideRoot 'jbr\release'
    $jbrArch = $null; $jbrVersion = $null
    if (Test-Path $jbrRelease) {
        $rel = Get-Content $jbrRelease -Raw
        if ($rel -match 'OS_ARCH="([^"]+)"') { $jbrArch = $Matches[1] }
        if ($rel -match 'JAVA_VERSION="([^"]+)"') { $jbrVersion = $Matches[1] }
    }

    $nodeExe = Join-Path $ideRoot 'tools\node\node.exe'
    $nodeArch = $null; $nodeVersion = $null
    if (Test-Path $nodeExe) {
        $nodeArch = Get-PEArch $nodeExe
        try { $nodeVersion = (& $nodeExe -v 2>$null) } catch { }
    }

    $dataDir = if ($pi.dataDirectoryName) { $pi.dataDirectoryName } else { $pi.productCode }
    $cfgDir = Join-Path (Join-Path $env:APPDATA 'Huawei') $dataDir
    $cacheDir = Join-Path (Join-Path $env:LOCALAPPDATA 'Huawei') $dataDir

    $vmOptions = $null
    if ($launch.vmOptionsFilePath) { $vmOptions = Join-Path $ideRoot $launch.vmOptionsFilePath }
    if (-not $vmOptions -or -not (Test-Path $vmOptions)) {
        $vmOptions = Get-ChildItem (Join-Path $ideRoot 'bin') -Filter '*64.exe.vmoptions' -File -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    $vmWritable = $false
    if ($vmOptions -and (Test-Path $vmOptions)) {
        try { $fs = [System.IO.File]::Open($vmOptions, 'Open', 'ReadWrite', 'None'); $fs.Dispose(); $vmWritable = $true } catch { }
    }

    $pluginsDir = Join-Path $ideRoot 'plugins'
    $pluginCount = if (Test-Path $pluginsDir) { @(Get-ChildItem $pluginsDir -Directory).Count } else { 0 }

    [pscustomobject]@{
        IdeHome           = $ideRoot
        Exe               = $ExePath
        LnkSources        = @()
        Version           = $pi.version
        Build             = $pi.buildNumber
        ProductCode       = $pi.productCode
        DataDirectoryName = $dataDir
        EnvVarBaseName    = $pi.envVarBaseName
        DeclaredArch      = $launch.arch
        JbrArch           = $jbrArch
        JbrVersion        = $jbrVersion
        NodeArch          = $nodeArch
        NodeVersion       = $nodeVersion
        VmOptions         = $vmOptions
        VmOptionsWritable = $vmWritable
        ConfigDir         = $cfgDir
        CacheDir          = $cacheDir
        PluginCount       = $pluginCount
    }
}

function Find-DevEcoInstalls {
    $exeNames = @('devecostudio64.exe', 'devecostudio.exe')
    $found = [ordered]@{}

    $addCandidate = {
        param([string]$Path, [string]$Source)
        if (-not $Path) { return }
        $Path = [Environment]::ExpandEnvironmentVariables($Path)
        if (-not (Test-Path $Path)) { return }
        $key = (Resolve-Path $Path).Path.ToLowerInvariant()
        if (-not $found.Contains($key)) { $found[$key] = [pscustomobject]@{ Exe = $Path; Sources = @() } }
        if ($Source) { $found[$key].Sources += $Source }
    }

    # 1) 快捷方式
    $shell = New-Object -ComObject WScript.Shell
    foreach ($dir in @(
            (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'),
            (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs'),
            (Join-Path $env:USERPROFILE 'Desktop'),
            (Join-Path $env:PUBLIC 'Desktop'))) {
        if (-not (Test-Path $dir)) { continue }
        foreach ($lnk in (Get-ChildItem $dir -Filter *.lnk -Recurse -File -ErrorAction SilentlyContinue)) {
            try { $target = $shell.CreateShortcut($lnk.FullName).TargetPath } catch { $target = $null }
            if ($target -and ($exeNames | Where-Object { $target.ToLowerInvariant().EndsWith($_) })) {
                & $addCandidate $target "shortcut:$($lnk.BaseName)"
            }
        }
    }

    # 2) 环境变量
    if ($env:DEVECO_HOME) {
        foreach ($n in $exeNames) { & $addCandidate (Join-Path $env:DEVECO_HOME "bin\$n") 'env:DEVECO_HOME' }
    }

    # 3) 卸载登记表
    foreach ($root in @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
        foreach ($entry in (Get-ItemProperty $root -ErrorAction SilentlyContinue)) {
            if (-not $entry.DisplayName -or $entry.DisplayName -notmatch 'DevEco') { continue }
            foreach ($loc in @($entry.InstallLocation, $entry.DisplayIcon)) {
                if (-not $loc) { continue }
                $dir = Split-Path $loc -Parent
                if ((Split-Path $dir -Leaf) -match '^bin$') { $dir = Split-Path $dir -Parent }
                foreach ($n in $exeNames) { & $addCandidate (Join-Path (Join-Path $dir 'bin') $n) 'registry' }
            }
        }
    }

    # 4) 常见安装根 + PATH
    foreach ($root in @(
            (Join-Path $env:ProgramFiles 'Huawei'),
            (Join-Path $env:ProgramFiles 'DevEco'),
            (Join-Path ${env:ProgramFiles(x86)} 'Huawei'),
            (Join-Path $env:LOCALAPPDATA 'Programs'),
            (Join-Path $env:LOCALAPPDATA 'Huawei'),
            (Join-Path $env:USERPROFILE 'AppData\Local\Programs'))) {
        if (-not $root -or -not (Test-Path $root)) { continue }
        foreach ($dir in (Get-ChildItem $root -Directory -ErrorAction SilentlyContinue)) {
            foreach ($n in $exeNames) { & $addCandidate (Join-Path (Join-Path $dir.FullName 'bin') $n) 'scan' }
        }
    }
    foreach ($p in ($env:PATH -split ';')) {
        if (-not $p) { continue }
        foreach ($n in $exeNames) { & $addCandidate (Join-Path $p $n) 'PATH' }
    }

    # 5) 兜底浅扫（仅在没找到时）
    if ($found.Count -eq 0) {
        Write-Warn '常用位置未发现安装，开始浅层扫描固定磁盘（可能较慢）'
        foreach ($vol in (Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')) {
            foreach ($hit in (Get-ChildItem "$($vol.DeviceID)\" -Recurse -Depth 4 -Filter 'devecostudio64.exe' -File -ErrorAction SilentlyContinue)) {
                & $addCandidate $hit.FullName 'deep-scan'
            }
        }
    }

    foreach ($item in $found.Values) {
        $info = Get-IdeInfo $item.Exe
        if ($info) { $info.LnkSources = $item.Sources; $info }
        else { Write-Warn "跳过（无 product-info.json）：$($item.Exe)" }
    }
}

function Resolve-Ide {
    param([string]$Requested)
    $installs = @(Find-DevEcoInstalls)
    if ($installs.Count -eq 0) { throw '未发现 DevEco Studio。请用 -IdeHome 指定 IDE 根目录（含 bin\ 与 product-info.json）。' }
    if ($Requested) {
        $norm = $Requested.TrimEnd('\')
        $hit = $installs | Where-Object { $_.IdeHome.TrimEnd('\') -ieq $norm }
        if ($hit) { return $hit }
        $exe = Join-Path $norm 'bin\devecostudio64.exe'
        if (Test-Path $exe) { $info = Get-IdeInfo $exe; if ($info) { return $info } }
        throw "-IdeHome 不是有效 DevEco 安装：$Requested"
    }
    if ($installs.Count -eq 1) { return $installs[0] }
    $preferred = $installs | Sort-Object Version -Descending | Select-Object -First 1
    Write-Warn "发现 $($installs.Count) 个安装，未指定 -IdeHome，暂用版本最高的：$($preferred.IdeHome)"
    $preferred
}

function Get-ProjectDirs {
    param([string[]]$Roots, [string]$ConfigDir)
    if ($Roots) { return @($Roots) }
    $list = @()
    $recent = Join-Path $ConfigDir 'options\recentProjects.xml'
    if (Test-Path $recent) {
        $content = Get-Content $recent -Raw
        $list = [regex]::Matches($content, 'value="(\$USER_HOME\$[^"]+|[A-Za-z]:[^"]+)"') |
            ForEach-Object { $_.Groups[1].Value } |
            ForEach-Object { $_ -replace '\$USER_HOME\$', $env:USERPROFILE } |
            Where-Object { (Test-Path (Join-Path $_ '.idea')) -or (Test-Path (Join-Path $_ 'hvigorfile.ts')) } |
            Select-Object -Unique
    }
    @($list)
}

function Invoke-Recon {
    Write-Section '环境'
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    $isArm = $env:PROCESSOR_ARCHITECTURE -eq 'ARM64'
    Write-Note ("OS   : {0} {1} (build {2})" -f $os.Caption, $os.Version, $os.BuildNumber)
    Write-Note ("CPU  : {0} ({1}C/{2}T)" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors)
    Write-Note ("RAM  : {0:N1} GB" -f ($cs.TotalPhysicalMemory / 1GB))
    Write-Note ("ARCH : {0}" -f $env:PROCESSOR_ARCHITECTURE)
    if ($isArm) { Write-Ok 'ARM64 主机：x64 进程走模拟层，优化有意义' } else { Write-Warn '非 ARM64 主机：本技能针对 x64-on-ARM，请先确认需求' }

    Write-Section 'DevEco 安装'
    $installs = @(Find-DevEcoInstalls)
    if ($installs.Count -eq 0) { Write-Warn '未发现安装'; return }
    $i = 0
    foreach ($inst in $installs) {
        $i++
        Write-Host ("  [{0}] {1}" -f $i, $inst.IdeHome) -ForegroundColor White
        Write-Note ("version={0}  build={1}  arch={2}  jbr={3}/{4}" -f $inst.Version, $inst.Build, $inst.DeclaredArch, $inst.JbrArch, $inst.JbrVersion)
        Write-Note ("bundled node={0} ({1})  plugins={2}" -f $inst.NodeVersion, $inst.NodeArch, $inst.PluginCount)
        Write-Note ("config={0}" -f $inst.ConfigDir)
        Write-Note ("vmoptions writable={0}  -> {1}" -f $inst.VmOptionsWritable, $inst.VmOptions)
        if ($inst.LnkSources) { Write-Note ("entry: {0}" -f (($inst.LnkSources | Select-Object -Unique) -join ', ')) }
    }

    Write-Section '配置目录冲突（重要）'
    $collisions = $installs | Group-Object DataDirectoryName | Where-Object { $_.Count -gt 1 }
    if ($collisions) {
        foreach ($c in $collisions) {
            Write-Warn ("多个安装共用配置目录 '{0}'：" -f $c.Name)
            foreach ($m in $c.Group) { Write-Warn ("   - {0} (build {1})" -f $m.IdeHome, $m.Build) }
            Write-Warn '   低版本 IDE 会把高版本插件判为不兼容并写入 disabled_plugins.txt，污染优化结果；只允许启动要优化的那一个。'
        }
    } else { Write-Ok '无配置目录冲突' }

    Write-Section '运行状态'
    $running = @(Get-Process devecostudio64 -ErrorAction SilentlyContinue)
    if ($running) {
        foreach ($p in $running) { Write-Note ("pid={0} ram={1}MB priority={2}" -f $p.Id, [math]::Round($p.WorkingSet64 / 1MB), $p.PriorityClass) }
        Write-Warn '写入配置前必须完全退出 IDE，否则 vmoptions / other.xml / disabled_plugins.txt 会被覆盖。'
    } else { Write-Ok 'IDE 未运行，可安全写入配置' }

    Write-Section '可回收资源'
    foreach ($w in @(Get-Process vmmemWSA, WsaClient -ErrorAction SilentlyContinue)) {
        Write-Note ("WSA: {0} {1}MB（与鸿蒙开发无关，可关闭）" -f $w.Name, [math]::Round($w.WorkingSet64 / 1MB))
    }
    Write-Note ("电源方案: " + ((powercfg /getactivescheme) -join ' '))

    New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
    $installs | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $StateDir 'recon.json') -Encoding utf8
    Write-Note "侦察结果：$StateDir\recon.json"
}

function Invoke-DeployNode {
    $ide = Resolve-Ide -Requested $IdeHome
    Write-Section "部署 ARM64 Node -> $NodeHome"
    if (-not $ide.NodeVersion) { throw '读不到 IDE 自带 node 版本，请用 -NodeVersion vX.Y.Z 指定。' }
    $target = if ($NodeVersion) { $NodeVersion } else { $ide.NodeVersion.Trim() }
    if ($target -notmatch '^v') { $target = "v$target" }
    Write-Note "对齐 IDE 自带版本：$target（不一致会触发 hvigor/ArkTS 版本判定差异）"

    $zipName = "node-$target-win-arm64.zip"
    $zipPath = Join-Path $env:TEMP $zipName
    if (-not (Test-Path $zipPath) -or (Get-Item $zipPath).Length -lt 15MB) {
        $ok = $false
        foreach ($url in @(
                "https://npmmirror.com/mirrors/node/$target/$zipName",
                "https://cdn.npmmirror.com/binaries/node/$target/$zipName",
                "https://nodejs.org/dist/$target/$zipName")) {
            Write-Note "GET $url"
            if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
                & curl.exe -L --fail --retry 3 --retry-delay 2 --connect-timeout 20 --max-time 900 -o $zipPath $url 2>$null
            } else {
                try { Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing -TimeoutSec 900 } catch { }
            }
            if ((Test-Path $zipPath) -and (Get-Item $zipPath).Length -gt 15MB) { $ok = $true; break }
        }
        if (-not $ok) { throw "镜像均失败。手动下载 $zipName 放到 $zipPath 后重跑。" }
    } else { Write-Note "复用缓存：$zipPath" }

    $tmp = Join-Path $env:TEMP ("deveco-node-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    Expand-Archive -Path $zipPath -DestinationPath $tmp -Force
    $src = Get-ChildItem $tmp -Directory | Select-Object -First 1
    if (-not $src) { throw "解压异常：$zipPath" }

    if (Test-Path $NodeHome) {
        if ($Force) { Remove-Item $NodeHome -Recurse -Force }
        else {
            $old = "$NodeHome.old-" + (Get-Date -Format 'yyyyMMddHHmmss')
            Rename-Item $NodeHome $old
            Write-Note "旧目录留档：$old"
        }
    }
    New-Item -ItemType Directory -Force -Path $NodeHome | Out-Null
    Copy-Item (Join-Path $src.FullName '*') $NodeHome -Recurse -Force
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

    $nodeExe = Join-Path $NodeHome 'node.exe'
    if (-not (Test-Path $nodeExe)) { throw "部署失败：缺少 $nodeExe" }
    $arch = Get-PEArch $nodeExe
    $ver = & $nodeExe -p "process.version + ' ' + process.arch"
    Write-Note "结果：$ver  PE=$arch"
    if ($arch -ne 'ARM64') { throw "下载物不是 ARM64（PE=$arch）" }
    Write-Ok "Node 就绪：$NodeHome"

    Write-Section '工具链冒烟'
    $hvigor = Join-Path $ide.IdeHome 'tools\hvigor\bin\hvigorw.js'
    if (Test-Path $hvigor) {
        $out = & $nodeExe $hvigor --version 2>&1
        if ($LASTEXITCODE -eq 0) { Write-Ok "hvigor: $(($out | Select-Object -Last 1))" } else { Write-Warn "hvigor 失败：$out" }
    } else { Write-Warn "未找到 $hvigor" }

    $ohpm = Join-Path $ide.IdeHome 'tools\ohpm\bin\ohpm.bat'
    if (Test-Path $ohpm) {
        $env:NODE_HOME = $NodeHome
        try { $out = & $ohpm --version 2>&1 } finally { Remove-Item Env:\NODE_HOME -ErrorAction SilentlyContinue }
        if ($LASTEXITCODE -eq 0) { Write-Ok "ohpm: $(($out | Select-Object -Last 1))" } else { Write-Warn "ohpm 失败：$out" }
    }
    Write-Section '下一步'
    Write-Note "Apply -IdeHome '$($ide.IdeHome)' -NodeHome '$NodeHome'"
}

function Build-VmOptions {
    param([string[]]$Lines, [int]$HeapMb, [int]$Cores, [string]$NodeForIde)

    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($l in $Lines) { $list.Add($l) }

    $setLine = {
        param([string]$Pattern, [string]$Value)
        $hit = $false
        for ($i = 0; $i -lt $list.Count; $i++) {
            if ($list[$i] -match $Pattern) { $list[$i] = $Value; $hit = $true }
        }
        if (-not $hit) { $list.Add($Value) }
    }

    & $setLine '^\s*-Xms' '-Xms1024m'
    & $setLine '^\s*-Xmx' "-Xmx$($HeapMb)m"
    & $setLine '^\s*-XX:ReservedCodeCacheSize' '-XX:ReservedCodeCacheSize=384m'

    $gcThreads = [math]::Max(2, [math]::Min(4, [int][math]::Floor($Cores / 2)))
    if (-not ($list | Where-Object { $_ -match '^-XX:ParallelGCThreads' })) { $list.Add("-XX:ParallelGCThreads=$gcThreads") }
    if (-not ($list | Where-Object { $_ -match '^-XX:ConcGCThreads' })) { $list.Add('-XX:ConcGCThreads=1') }
    if (-not ($list | Where-Object { $_ -match '^-Dide\.node\.location' })) { $list.Add("-Dide.node.location=$NodeForIde") }
    if (-not ($list | Where-Object { $_ -match '^-Didea\.auto\.reload\.plugins' })) { $list.Add('-Didea.auto.reload.plugins=false') }

    [pscustomobject]@{
        Lines   = $list.ToArray()
        HeapMb  = $HeapMb
        Gc      = $gcThreads
        Summary = "-Xms1024m -Xmx$($HeapMb)m -XX:ParallelGCThreads=$gcThreads -XX:ConcGCThreads=1 -Dide.node.location=$NodeForIde"
    }
}

function Set-AceNodePath {
    param([string]$ConfigDir, [string]$NodePath, [string]$BackupRoot)

    $otherXml = Join-Path $ConfigDir 'options\other.xml'
    if (-not (Test-Path $otherXml)) { Write-Warn "缺少 $otherXml（IDE 至少启动一次后会生成），跳过"; return }
    Copy-Item $otherXml (Join-Path $BackupRoot 'other.xml') -Force

    $bytes = [System.IO.File]::ReadAllBytes($otherXml)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = if ($hasBom) { [System.Text.Encoding]::UTF8.GetString($bytes[3..($bytes.Length - 1)]) } else { [System.Text.Encoding]::UTF8.GetString($bytes) }
    $escaped = $NodePath -replace '\\', '\\'

    $existing = [regex]::Match($text, '"ace\.nodejs\.path"\s*:\s*"((?:[^"\\]|\\.)*)"')
    if ($existing.Success) {
        $text = [regex]::Replace($text, '("ace\.nodejs\.path"\s*:\s*")[^"]*(")', "`${1}$escaped`${2}")
    } else {
        $anchor = '"keyToString": {'
        if ($text -notmatch [regex]::Escape($anchor)) { Write-Warn 'other.xml 结构不符预期，跳过 ace.nodejs.path'; return }
        $text = $text.Replace($anchor, "$anchor`n    `"ace.nodejs.path`": `"$escaped`",")
    }

    [System.IO.File]::WriteAllText($otherXml, $text, (New-Object System.Text.UTF8Encoding($hasBom)))
    try {
        $null = [xml](Get-Content $otherXml -Raw)
        $m = [regex]::Match((Get-Content $otherXml -Raw), '<!\[CDATA\[(.*?)\]\]>', 'Singleline')
        if ($m.Success) { $null = $m.Groups[1].Value | ConvertFrom-Json }
        Write-Ok "ace.nodejs.path -> $NodePath"
    } catch {
        Copy-Item (Join-Path $BackupRoot 'other.xml') $otherXml -Force
        throw "other.xml 校验失败，已回滚该文件：$($_.Exception.Message)"
    }
}

function Update-ProjectNodeInterpreters {
    param([string[]]$Roots, [string]$NodePath, [string]$ConfigDir)

    $dirs = Get-ProjectDirs -Roots $Roots -ConfigDir $ConfigDir
    if (-not $dirs -or $dirs.Count -eq 0) { Write-Note '没有需要处理的工程（可用 -ProjectRoots 指定）'; return }
    $value = $NodePath -replace '\\', '/'
    $touched = 0
    foreach ($proj in $dirs) {
        $ws = Join-Path $proj '.idea\workspace.xml'
        if (-not (Test-Path $ws)) { continue }
        $raw = [System.IO.File]::ReadAllText($ws)
        if ($raw -notmatch 'nodeInterpreter') { continue }
        $bak = "$ws.bak-arm64"
        if (-not (Test-Path $bak)) { Copy-Item $ws $bak -Force }
        $new = [regex]::Replace($raw, '(<option name="nodeInterpreter" value=")[^"]*(")', "`${1}$value`${2}")
        if ($new -ne $raw) {
            [System.IO.File]::WriteAllText($ws, $new, (New-Object System.Text.UTF8Encoding($false)))
            $n = ([regex]::Matches($new, [regex]::Escape($value))).Count
            Write-Ok "$proj -> $value ($n 处)"
            $touched++
        }
    }
    if ($touched -eq 0) { Write-Note '没有工程携带写死的 nodeInterpreter' }
}

function Get-PluginGraph {
    param([string]$IdeHomePath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null
    $plugins = @()
    $pluginsDir = Join-Path $IdeHomePath 'plugins'
    if (-not (Test-Path $pluginsDir)) { return @() }
    foreach ($dir in (Get-ChildItem $pluginsDir -Directory -ErrorAction SilentlyContinue)) {
        $id = $null; $name = $null; $depends = @(); $optionalDepends = @()
        foreach ($jar in (Get-ChildItem $dir.FullName -Recurse -Filter *.jar -ErrorAction SilentlyContinue)) {
            try {
                $zip = [System.IO.Compression.ZipFile]::OpenRead($jar.FullName)
                try {
                    $entry = $zip.Entries | Where-Object { $_.FullName -eq 'META-INF/plugin.xml' } | Select-Object -First 1
                    if ($entry) {
                        $reader = New-Object System.IO.StreamReader($entry.Open())
                        $xmlText = $reader.ReadToEnd()
                        $reader.Close()
                        $id = [regex]::Match($xmlText, '<id>([^<]+)</id>').Groups[1].Value.Trim()
                        $name = [regex]::Match($xmlText, '<name>([^<]*)</name>').Groups[1].Value.Trim()
                        $depends = @(); $optionalDepends = @()
                        foreach ($dm in [regex]::Matches($xmlText, '<depends([^>]*)>([^<]+)</depends>')) {
                            if ($dm.Groups[1].Value -match 'optional\s*=\s*"true"') { $optionalDepends += $dm.Groups[2].Value.Trim() }
                            else { $depends += $dm.Groups[2].Value.Trim() }
                        }
                    }
                } finally { $zip.Dispose() }
                if ($id) { break }
            } catch { }
        }
        if ($id) { $plugins += [pscustomobject]@{ Id = $id; Name = $name; Dir = $dir.Name; Depends = @($depends); OptionalDepends = @($optionalDepends) } }
    }
    $plugins
}

function Update-DisabledPlugins {
    param([string]$IdeHomePath, [string]$ConfigDir, [string]$BackupRoot)

    $graph = @(Get-PluginGraph $IdeHomePath)
    if ($graph.Count -eq 0) { Write-Warn '解析不到插件清单，跳过插件裁剪'; return }

    $file = Join-Path $ConfigDir 'disabled_plugins.txt'
    $backupTarget = Join-Path $BackupRoot 'disabled_plugins.txt'
    if ((Test-Path $file) -and ($file -ne $backupTarget)) { Copy-Item $file $backupTarget -Force }
    $current = if (Test-Path $file) { @(Get-Content $file | Where-Object { $_ -and $_.Trim() }) } else { @() }

    $hardKeep = @(
        'com.huawei.ohos', 'com.huawei.harmony', 'com.huawei.deveco.hvigor', 'com.huawei.chinese',
        'Git4Idea', 'com.intellij.modules.json', 'org.jetbrains.plugins.yaml', 'org.toml.lang',
        'org.jetbrains.plugins.terminal', 'org.editorconfig.editorconfigjetbrains', 'com.intellij.properties'
    )
    $patterns = @(
        'codegenie', 'intelligent-assistant', 'application-agent', 'appanalyzer', 'operationanalyzer',
        'analyzer', 'insight', 'profiler', 'diagnostic', 'obfuscation', 'screenmirror', 'screen-mirror',
        'codelinter', 'codescanner', 'mcpserver', 'grazi', 'keymap', 'performanceplugin', 'copyright',
        'configurationscript', 'subversion', 'transui'
    )

    # 第一遍：按特征挑候选
    $candidates = @()
    foreach ($p in $graph) {
        if ($current -contains $p.Id) { continue }
        if ($hardKeep -contains $p.Id) { continue }
        $hay = ($p.Id + ' ' + $p.Name + ' ' + $p.Dir).ToLowerInvariant()
        if ($patterns | Where-Object { $hay -match $_ }) { $candidates += $p }
    }
    $candidateIds = @($candidates | Select-Object -ExpandProperty Id)

    # 第二遍：被"未禁用插件"强制依赖的 id 不可动（optional 依赖只降级，不阻止）
    $protected = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($k in $hardKeep) { $null = $protected.Add($k) }
    foreach ($p in $graph) {
        if ($candidateIds -contains $p.Id) { continue }
        foreach ($d in $p.Depends) {
            if ($d -and $d -notmatch '^com\.intellij\.modules') { $null = $protected.Add($d) }
        }
    }

    $toDisable = @($candidates | Where-Object { -not $protected.Contains($_.Id) })
    $skipped = @($candidates | Where-Object { $protected.Contains($_.Id) })

    # 仅被 optional 依赖引用：可以禁，但对应功能会降级，要提示
    $optionalRefs = @()
    foreach ($p in $toDisable) {
        $refs = @($graph | Where-Object { $_.OptionalDepends -contains $p.Id } | ForEach-Object { $_.Name })
        if ($refs.Count) { $optionalRefs += "$($p.Id) <- $($refs -join ', ') (optional)" }
    }

    $final = @(@($current) + @($toDisable | Select-Object -ExpandProperty Id) | Select-Object -Unique | Sort-Object)
    Write-Note ("禁用清单 {0} 条（本次新增 {1} 条）" -f $final.Count, $toDisable.Count)
    foreach ($p in $toDisable) { Write-Host ("     - {0}  ({1})" -f $p.Id, $p.Name) }
    if ($skipped.Count) {
        Write-Note '因被其它保留插件强制依赖而跳过：'
        foreach ($p in $skipped) { Write-Host ("     . {0}  ({1})" -f $p.Id, $p.Name) }
    }
    if ($optionalRefs.Count) {
        Write-Note '被 optional 依赖引用，禁用后相应功能会降级：'
        foreach ($r in $optionalRefs) { Write-Host ("     ! $r") }
    }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($file, (($final -join "`n") + "`n"), $utf8)
    $mirror = Join-Path $ConfigDir 'disabled_plugins_config.txt'
    if (Test-Path $mirror) { [System.IO.File]::WriteAllText($mirror, (($final -join "`n") + "`n"), $utf8) }
    Write-Ok "已写入 $file"
}

function Invoke-Apply {
    $ide = Resolve-Ide -Requested $IdeHome
    if (-not $DryRun -and (Get-Process devecostudio64 -ErrorAction SilentlyContinue)) { throw 'DevEco 正在运行，请完全退出后重试。' }
    $nodeExe = Join-Path $NodeHome 'node.exe'
    if (-not (Test-Path $nodeExe)) { throw "缺少 ARM64 Node：$nodeExe，先跑 DeployNode。" }
    if ((Get-PEArch $nodeExe) -ne 'ARM64') { throw "$nodeExe 不是 ARM64 构建。" }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path $StateDir "backup-$stamp"
    New-Item -ItemType Directory -Force -Path $backupRoot | Out-Null
    Write-Note "备份目录：$backupRoot"

    $cores = (Get-CimInstance Win32_Processor | Measure-Object -Property NumberOfLogicalProcessors -Maximum).Maximum
    $heap = $HeapMb
    if ($heap -le 0) {
        $ram = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
        $heap = if ($ram -ge 24) { 4096 } elseif ($ram -ge 12) { 3584 } else { 2560 }
    }

    Write-Section '1. JVM 参数'
    if (-not $ide.VmOptions) { throw '定位不到 vmoptions 文件。' }
    $built = Build-VmOptions -Lines @(Get-Content $ide.VmOptions) -HeapMb $heap -Cores $cores -NodeForIde ($NodeHome -replace '\\', '/')
    if ($DryRun) {
        Write-Note "[dry-run] $($ide.VmOptions) <- $($built.Summary)"
    } elseif ($ide.VmOptionsWritable) {
        Copy-Item $ide.VmOptions (Join-Path $backupRoot 'devecostudio64.exe.vmoptions') -Force
        [System.IO.File]::WriteAllText($ide.VmOptions, (($built.Lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        Write-Ok "已更新 $($ide.VmOptions)（$($built.Summary)）"
    } else {
        Write-Warn 'IDE 目录不可写（需管理员），改用用户级 vmoptions + 环境变量'
        $userVm = Join-Path $StateDir 'devecostudio-user.vmoptions'
        [System.IO.File]::WriteAllText($userVm, (($built.Lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        $envName = if ($ide.EnvVarBaseName) { "$($ide.EnvVarBaseName)_VM_OPTIONS" } else { 'DEVECOSTUDIO_VM_OPTIONS' }
        [Environment]::SetEnvironmentVariable($envName, $userVm, 'User')
        Write-Ok "$envName = $userVm"
        Write-Warn '若该版本只认安装目录内的 vmoptions，请用管理员把该文件覆盖到 bin 目录。'
    }

    Write-Section '2. ArkTS 语言服务 node'
    if ($DryRun) { Write-Note "[dry-run] other.xml ace.nodejs.path = $NodeHome" }
    else { Set-AceNodePath -ConfigDir $ide.ConfigDir -NodePath $NodeHome -BackupRoot $backupRoot }

    Write-Section '3. 工程 run 配置'
    if ($DryRun) { Write-Note '[dry-run] 改写各工程 .idea\workspace.xml 的 nodeInterpreter' }
    else { Update-ProjectNodeInterpreters -Roots $ProjectRoots -NodePath $NodeHome -ConfigDir $ide.ConfigDir }

    Write-Section '4. 插件裁剪'
    if ($DisablePlugins) {
        if ($DryRun) { Write-Note '[dry-run] 计算并写入 disabled_plugins.txt' }
        else { Update-DisabledPlugins -IdeHomePath $ide.IdeHome -ConfigDir $ide.ConfigDir -BackupRoot $backupRoot }
    } else { Write-Note '未指定 -DisablePlugins，跳过' }

    Write-Section '5. 用户环境变量'
    if ($DryRun) { Write-Note "[dry-run] NODE_HOME=$NodeHome" }
    else { [Environment]::SetEnvironmentVariable('NODE_HOME', $NodeHome, 'User'); Write-Ok "NODE_HOME = $NodeHome" }

    if (-not $DryRun) {
        [pscustomobject]@{
            Timestamp = $stamp
            IdeHome   = $ide.IdeHome
            NodeHome  = $NodeHome
            Backup    = $backupRoot
            VmOptions = $built.Summary
            Plugins   = [bool]$DisablePlugins
        } | ConvertTo-Json | Set-Content (Join-Path $StateDir 'last-apply.json') -Encoding utf8
    }
    Write-Section '下一步'
    Write-Note "Verify -IdeHome '$($ide.IdeHome)' -NodeHome '$NodeHome' -StartIde"
}

function Invoke-Verify {
    $ide = Resolve-Ide -Requested $IdeHome
    $log = Join-Path $ide.CacheDir 'log\idea.log'
    if (-not (Test-Path $log)) { throw "未找到日志：$log（先让 IDE 启动一次）" }

    $running = @(Get-Process devecostudio64 -ErrorAction SilentlyContinue)
    if ($StartIde) {
        if ($running) { Write-Note 'IDE 已在运行，直接读取当前日志' }
        else {
            $before = (Get-Item $log).Length
            Write-Note "启动 $($ide.Exe)"
            Start-Process -FilePath $ide.Exe
            Start-Sleep -Seconds 6
            Get-Process devecostudio64 -ErrorAction SilentlyContinue | ForEach-Object { try { $_.PriorityClass = 'High' } catch { } }
            for ($i = 0; $i -lt 40; $i++) {
                Start-Sleep -Seconds 5
                if ((Get-Item $log).Length -gt $before + 4096) { break }
            }
        }
    }

    $content = Get-Content $log -Raw
    # 只取最近一次启动之后的日志，避免历史会话干扰判定
    $sessionStart = $content.LastIndexOf('IDE STARTED')
    if ($sessionStart -gt 0) { $content = $content.Substring($sessionStart) }
    $checks = @()

    $jvm = [regex]::Matches($content, 'JVM options: \[(.*?)\]', 'Singleline') | Select-Object -Last 1
    if ($jvm) {
        $argLine = $jvm.Groups[1].Value
        $nodeProp = [regex]::Match($argLine, '-Dide\.node\.location=([^\s,\]]+)').Groups[1].Value
        $xmx = [regex]::Match($argLine, '-Xmx(\d+m)').Groups[1].Value
        $checks += [pscustomobject]@{ Check = 'vmoptions'; Detail = $(if ($nodeProp) { "ide.node.location=$nodeProp  -Xmx$xmx" } else { '未见 -Dide.node.location' }); Pass = [bool]$nodeProp }
    } else {
        $checks += [pscustomobject]@{ Check = 'vmoptions'; Detail = '日志无 JVM options 行'; Pass = $false }
    }

    $expected = ($NodeHome -replace '\\', '/')
    $aceLine = [regex]::Matches($content, 'RawCommandServerDefinition : ([^\r\n]*ace-server[^\r\n]*)') | Select-Object -Last 1
    if ($aceLine) {
        $cmd = $aceLine.Groups[1].Value
        $checks += [pscustomobject]@{ Check = 'ArkTS 语言服务'; Detail = $cmd.Split(' --')[0]; Pass = $cmd.ToLowerInvariant().Contains($expected.ToLowerInvariant()) }
    } else {
        $checks += [pscustomobject]@{ Check = 'ArkTS 语言服务'; Detail = '无 ace-server 记录（打开工程后再看）'; Pass = $false }
    }

    $disabled = ([regex]::Matches($content, 'Disabled plugins: ([^\r\n]+)') | Select-Object -Last 1).Groups[1].Value
    if ($disabled) {
        $names = ($disabled -split ',').Count
        $checks += [pscustomobject]@{ Check = '插件禁用'; Detail = "$names 个"; Pass = $true }
        $checks += [pscustomobject]@{ Check = '鸿蒙插件保留'; Detail = $(if ($disabled -match 'harmony') { 'harmony 被禁用！' } else { 'harmony 未被禁用' }); Pass = ($disabled -notmatch 'harmony') }
    }

    $checks | Format-Table -AutoSize | Out-String | Write-Host

    Write-Section 'node 进程'
    $rows = foreach ($p in @(Get-Process node -ErrorAction SilentlyContinue)) {
        [pscustomobject]@{
            PID    = $p.Id
            Arch   = $(if ($p.Path) { Get-PEArch $p.Path } else { 'unknown' })
            RAM_MB = [math]::Round($p.WorkingSet64 / 1MB)
            Path   = $p.Path
        }
    }
    if ($rows) {
        $rows | Format-Table -AutoSize | Out-String | Write-Host
        $arm = @($rows | Where-Object { $_.Path -and $_.Path.ToLowerInvariant().StartsWith($NodeHome.ToLowerInvariant()) -and $_.Arch -eq 'ARM64' })
        if ($arm.Count) { Write-Ok "ARM64 node 在跑：$($arm.Count) 个" } else { Write-Warn '没有 ARM64 node 进程（未触发构建/语言服务时属正常）' }
    } else { Write-Note '当前没有 node 进程' }

    $open = [regex]::Matches($content, '"openProjectWholeStep":(\d+)')
    if ($open.Count) { Write-Note ("最近一次打开工程：{0:N1} s" -f ([int]$open[$open.Count - 1].Groups[1].Value / 1000)) }

    if (@($checks | Where-Object { -not $_.Pass }).Count -gt 0) { Write-Warn '存在未通过项，见上表' } else { Write-Ok '全部通过' }
}

function Invoke-Rollback {
    $ide = Resolve-Ide -Requested $IdeHome
    if (Get-Process devecostudio64 -ErrorAction SilentlyContinue) { throw '请先完全退出 DevEco 再回滚。' }

    $root = $BackupDir
    if (-not $root) {
        $root = Get-ChildItem $StateDir -Directory -Filter 'backup-*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1 -ExpandProperty FullName
    }
    if (-not $root -or -not (Test-Path $root)) { throw "找不到备份（$StateDir\backup-*）" }
    Write-Note "使用备份：$root"

    $vmBak = Join-Path $root 'devecostudio64.exe.vmoptions'
    if ((Test-Path $vmBak) -and $ide.VmOptions) { Copy-Item $vmBak $ide.VmOptions -Force; Write-Ok "恢复 $($ide.VmOptions)" }

    $otherBak = Join-Path $root 'other.xml'
    if (Test-Path $otherBak) { Copy-Item $otherBak (Join-Path $ide.ConfigDir 'options\other.xml') -Force; Write-Ok '恢复 other.xml' }

    $pluginBak = Join-Path $root 'disabled_plugins.txt'
    if (Test-Path $pluginBak) { Copy-Item $pluginBak (Join-Path $ide.ConfigDir 'disabled_plugins.txt') -Force; Write-Ok '恢复 disabled_plugins.txt' }

    foreach ($proj in (Get-ProjectDirs -Roots $ProjectRoots -ConfigDir $ide.ConfigDir)) {
        $bak = Join-Path $proj '.idea\workspace.xml.bak-arm64'
        if (Test-Path $bak) {
            Copy-Item $bak (Join-Path $proj '.idea\workspace.xml') -Force
            Write-Ok "恢复 $proj\.idea\workspace.xml"
        }
    }

    $envName = if ($ide.EnvVarBaseName) { "$($ide.EnvVarBaseName)_VM_OPTIONS" } else { 'DEVECOSTUDIO_VM_OPTIONS' }
    [Environment]::SetEnvironmentVariable('NODE_HOME', $null, 'User')
    [Environment]::SetEnvironmentVariable($envName, $null, 'User')
    Write-Ok '已清除用户变量 NODE_HOME 与可能的 *_VM_OPTIONS'
    Write-Note "ARM64 Node 目录保留：$NodeHome（不需要可手动删除）"
}

switch ($Action) {
    'Recon' { Invoke-Recon }
    'DeployNode' { Invoke-DeployNode }
    'Apply' { Invoke-Apply }
    'Verify' { Invoke-Verify }
    'Rollback' { Invoke-Rollback }
}
