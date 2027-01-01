# SiNiSistar 2「全异常状态设定」Mod - 自动检测安装脚本
# 自动查找游戏目录（Steam 库 / 卸载登记 / 全盘递归 / 常见游戏位置），确认后安装。
# 已经装过旧版的话会自动更新：只覆盖有变化的文件，其余原样跳过。
# 也可以直接指定目录：install.ps1 -GameDir "D:\Games\SiNiSistar 2"
# 手动填的路径会做容错：去引号、去尾空格、填到 exe、填到外层目录、填到 Data 目录都能自动纠正。
# 兼容 Windows PowerShell 5.1，文件编码 UTF-8 BOM。

param(
    [string]$GameDir = "",
    [int]$SearchSeconds = 30,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$script:PlainConsole = $false

# 控制台安全输出：个别旧版控制台在 chcp 65001 下调用 Write-Host -ForegroundColor
# 会触发 Win32 0x1F（写入控制台输出缓冲区失败），命中一次后自动降级为纯文本输出。
function Write-Ui {
    param(
        [string]$Text = "",
        [string]$Color = ""
    )
    if (-not $script:PlainConsole) {
        try {
            if ([string]::IsNullOrEmpty($Color)) {
                Write-Host $Text
            } else {
                Write-Host $Text -ForegroundColor $Color
            }
            return
        } catch {
            $script:PlainConsole = $true
        }
    }
    try {
        [Console]::WriteLine($Text)
    } catch {
        try {
            [Console]::Out.WriteLine($Text)
        } catch { }
    }
}

# 递归搜索时跳过的目录名（小写比较）——避免钻进系统目录浪费时间
$script:SkipNames = @(
    'windows', 'winsxs', 'windowsapps', 'system volume information', '$recycle.bin',
    'programdata', 'appdata', 'application data', 'local settings',
    'node_modules', '.git', '.svn', '.vs', '.vscode', '.idea',
    'obj', 'bin', 'packages', 'driverstore', 'assembly', 'microsoft.net',
    'installer', 'softwaredistribution', 'temp', 'tmp', 'cache',
    'windows defender', 'common files', 'windows nt', 'wow6432node',
    'fonts', 'inf', 'logs', 'media', 'servicing', 'speech', 'twain_32'
)

# 常见游戏安装位置（相对盘根），优先扫这些能更快命中
# 注意：不要把 'program files' 放进来 —— 对它做限深递归要遍历几万个目录，
# 会把整个搜索时间预算吃光，而游戏极少直接装在它的根下。
$script:HotNames = @('games', 'game', 'steamapps', 'games library', 'gamelibrary',
                     'downloads', 'desktop', 'documents', 'pc games', 'pcgames')

# ------------------------------------------------------------------ 基础工具

# 路径归一：去引号 / 去尾空格 / 正斜杠转反斜杠
function Normalize-Path([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return "" }
    $p = $p.Trim()
    $p = $p.Trim('"').Trim("'").Trim()
    # 展开 ~ 开头：Test-Path -LiteralPath 不会替你展开，玩家从教程里复制的路径常带这个
    if ($p -eq '~') { $p = $HOME }
    elseif ($p -like '~\*' -or $p -like '~/*') { $p = Join-Path $HOME $p.Substring(2) }
    $p = $p -replace '/', '\'
    $p = $p.TrimEnd('\')
    # 只填了盘根（C:\ 变成 C:）：TrimEnd 把反斜杠吃掉了，而 PowerShell 里 'C:' 指的是
    # 「C 盘当前目录」而不是根目录，Find-GameUnder 会从错误的位置开始找。补回来。
    if ($p -match '^[A-Za-z]:$') { $p = $p + '\' }
    return $p
}

<#
 判定一个目录是不是 SiNiSistar 2 的游戏目录。
 指纹取自 <游戏名>_Data/app.info（内容是两行：开发商 Uu、游戏名 SiNiSistar2），
 而不是「有 *_Data + GameAssembly.dll 就算」—— 后者会把绝区零之类
 所有 Unity 游戏都误判进来。用 app.info 既能排除别的 Unity 游戏，
 也能认出 exe / Data 目录被改过名的整合版。
 命中任一即可：
   1) 存在 SiNiSistar2.exe
   2) 存在 SiNiSistar2_Data 目录，同时还有 UnityPlayer.dll 或 GameAssembly.dll
   3) 某个 *_Data 目录下的 app.info 里写着 SiNiSistar2

 第 2 条必须带上引擎文件，不能只看目录名 —— R18 内容补丁这类资源包解压后
 也带 SiNiSistar2_Data/StreamingAssets，只看目录名会把它当成游戏目录，
 结果 Mod 装进没有本体的空壳里（v1.0.27 修的就是这个）。
#>
function Test-GameDir([string]$dir) {
    if ([string]::IsNullOrWhiteSpace($dir)) { return $false }
    try {
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $false }
    } catch { return $false }

    $items = $null
    try {
        $items = Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue
    } catch { return $false }
    if (-not $items) { return $false }

    # 判据必须同时看「主程序 / 引擎文件」，不能只看有没有 SiNiSistar2_Data 目录。
    # 原因：R18 内容补丁这类资源包解压后也带 SiNiSistar2_Data\StreamingAssets，
    # 只看目录名会把它们当成游戏目录，结果 Mod 装进没有本体的空壳里。
    $hasExe = $false
    $hasData = $false
    $hasEngine = $false
    $dataDirs = @()
    foreach ($it in $items) {
        if ($it.PSIsContainer) {
            if ($it.Name -ieq 'SiNiSistar2_Data') { $hasData = $true }
            elseif ($it.Name -like '*_Data') { $dataDirs += $it.FullName }
        } else {
            if ($it.Name -ieq 'SiNiSistar2.exe') { $hasExe = $true }
            elseif ($it.Name -ieq 'UnityPlayer.dll' -or $it.Name -ieq 'GameAssembly.dll') { $hasEngine = $true }
        }
    }

    # 强判据一：主程序在，就是游戏目录
    if ($hasExe) { return $true }
    # 强判据二：Data 目录 + 引擎文件同时在 —— 排除只有资源包的补丁
    if ($hasData -and $hasEngine) { return $true }

    # 弱判据：其它 *_Data 目录的 app.info 里写着游戏名
    foreach ($d in $dataDirs) {
        $appInfo = Join-Path $d 'app.info'
        if (-not (Test-Path -LiteralPath $appInfo)) { continue }
        try {
            $c = Get-Content -LiteralPath $appInfo -Raw -ErrorAction SilentlyContinue
            if ($c -and ($c -match 'SiNiSistar2')) { return $true }
        } catch { }
    }
    return $false
}

# 广度优先在 $root 下找游戏目录，最多 $maxDepth 层；返回第一个命中的目录
function Find-GameUnder {
    param(
        [string]$root,
        [int]$maxDepth = 4,
        [int]$maxChildren = 200,
        [datetime]$deadline = [datetime]::MaxValue
    )
    if ([string]::IsNullOrWhiteSpace($root)) { return $null }
    try {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $null }
    } catch { return $null }

    $queue = New-Object System.Collections.Queue
    $queue.Enqueue(@($root, 0))
    $guard = 0

    while ($queue.Count -gt 0) {
        if ((Get-Date) -gt $deadline) { return $null }
        $guard++
        if ($guard -gt 20000) { return $null }

        $item = $queue.Dequeue()
        $dir = $item[0]
        $depth = [int]$item[1]

        if (Test-GameDir $dir) { return $dir }
        if ($depth -ge $maxDepth) { continue }

        $leaf = ""
        try { $leaf = (Split-Path -Leaf $dir).ToLower() } catch { }
        if ($script:SkipNames -contains $leaf) { continue }

        $subs = $null
        try {
            $subs = @(Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { -not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) })
            # 截断之前先让「名字像这个游戏」的排前面。原来直接 -First 是取文件系统
            # 枚举顺序的前 N 个，父目录里有 200+ 个子目录时，排在后面的游戏目录会被静默丢掉。
            if ($subs -and $subs.Count -gt $maxChildren) {
                $subs = @($subs | Sort-Object { if ($_.Name -match 'sinistar|sini|シニシスタ|sisis') { 0 } else { 1 } } |
                                 Select-Object -First $maxChildren)
            }
        } catch { continue }
        if (-not $subs) { continue }

        foreach ($s in $subs) {
            $queue.Enqueue(@($s.FullName, $depth + 1))
        }
    }
    return $null
}

<#
 全盘找游戏目录。分两轮，先快后全：
   第一轮：只沿着「名字像游戏」的目录深入（sinistar / シニシスタ / sini 等关键词），
           以及常见游戏位置（Games、Downloads、steamapps…）——大多数机器这一步就命中了。
   第二轮：仍有时间预算的话，再对盘根做一次限深递归兜底。
 全程受 $SearchSeconds 时间预算约束，超时就返回已找到的结果。
#>
function Find-GameDirs {
    param([int]$seconds = 30)

    $results = New-Object System.Collections.Generic.List[string]
    $seen = New-Object System.Collections.Generic.HashSet[string]
    $deadline = (Get-Date).AddSeconds($seconds)

    $roots = @()
    try {
        foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            if ($d.Root -and (Test-Path -LiteralPath $d.Root)) { $roots += $d.Root }
        }
    } catch { }

    # 每个盘符：先在根目录的直接子目录里按名字筛
    foreach ($r in $roots) {
        if ((Get-Date) -gt $deadline) { break }
        $subs = $null
        try {
            $subs = Get-ChildItem -LiteralPath $r -Directory -Force -ErrorAction SilentlyContinue
        } catch { continue }
        if (-not $subs) { continue }

        foreach ($s in $subs) {
            if ((Get-Date) -gt $deadline) { break }
            $leaf = $s.Name
            $lower = $leaf.ToLower()

            # 候选 1：名字像这个游戏
            $nameHit = ($lower -match 'sinistar' -or $lower -match 'sini' -or
                        $lower -match 'シニシスタ' -or $lower -match 'sisis')
            # 候选 2：常见的游戏/下载目录
            $hotHit = ($script:HotNames -contains $lower)
            # 候选 3：本身就是游戏目录
            if (Test-GameDir $s.FullName) {
                if ($seen.Add($s.FullName.ToLower())) { [void]$results.Add($s.FullName) }
                continue
            }
            if (-not ($nameHit -or $hotHit)) { continue }
            # 已经有结果了（比如注册表里找到了 Steam 版）：这轮只认名字像这个
            # 游戏的目录，不再逐个翻 Games / Downloads 这类常见大目录，省好几秒。
            if ($results.Count -gt 0 -and -not $nameHit) { continue }

            # 单个目录最多找 4 秒：避免某个特别大的目录把预算全吃掉
            $subDeadline = (Get-Date).AddSeconds(4)
            if ($subDeadline -gt $deadline) { $subDeadline = $deadline }
            $hit = Find-GameUnder -root $s.FullName -maxDepth 5 -deadline $subDeadline
            if ($hit -and $seen.Add($hit.ToLower())) { [void]$results.Add($hit) }
        }
    }

    # 用户目录再扫一轮：很多人把整合包解压在 Downloads / Desktop 里，
    # 路径层级往往有 5~6 层，靠盘根浅扫够不到。
    # 但如果前面已经找到过游戏（Steam 版 / 卸载登记 / 盘根），
    # 这里就只快速看一眼常见解压位置 —— 不必为了多找一个副本让玩家干等半分钟。
    if ((Get-Date) -lt $deadline) {
        $alreadyFound = ($results.Count -gt 0)
        $userRoots = @()
        if (-not $alreadyFound) {
            foreach ($v in @($env:USERPROFILE, $env:PUBLIC)) {
                if ($v) { $userRoots += $v }
            }
        }
        if ($env:USERPROFILE) {
            foreach ($sub in @('Downloads', 'Desktop', 'Documents')) {
                $userRoots += (Join-Path $env:USERPROFILE $sub)
            }
        }
        if ($env:PUBLIC) { $userRoots += (Join-Path $env:PUBLIC 'Desktop') }
        $userDepth = 6
        if ($alreadyFound) { $userDepth = 4 }

        foreach ($u in $userRoots) {
            if ((Get-Date) -gt $deadline) { break }
            if (-not (Test-Path -LiteralPath $u -PathType Container)) { continue }
            if (Test-GameDir $u) {
                if ($seen.Add($u.ToLower())) { [void]$results.Add($u) }
                continue
            }
            # 单个目录最多找 5 秒
            $uDeadline = (Get-Date).AddSeconds(5)
            if ($uDeadline -gt $deadline) { $uDeadline = $deadline }
            $hit = Find-GameUnder -root $u -maxDepth $userDepth -maxChildren 500 -deadline $uDeadline
            if ($hit -and $seen.Add($hit.ToLower())) { [void]$results.Add($hit) }
        }
    }

    # 兜底：前面一无所获时，才对每个盘做一次限深递归（这步最慢，能省则省）
    if ($results.Count -eq 0 -and (Get-Date) -lt $deadline) {
        foreach ($r in $roots) {
            if ((Get-Date) -gt $deadline) { break }
            $hit = Find-GameUnder -root $r -maxDepth 4 -maxChildren 300 -deadline $deadline
            if ($hit -and $seen.Add($hit.ToLower())) { [void]$results.Add($hit) }
        }
    }

    return $results
}

# 容错解析用户手填的路径
function Resolve-GameDir([string]$raw) {
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $p = Normalize-Path $raw
    if ([string]::IsNullOrWhiteSpace($p)) { return $null }

    # 直接填了 exe 文件 -> 取所在目录
    if ($p -match '\.exe$') {
        try { $p = Split-Path -Path $p -Parent } catch { return $null }
    }
    # 填了 Data 目录 -> 取父目录（先确认它本身不是游戏根目录，防外层文件夹名恰好以 _Data 结尾时误砍一层）
    if ($p -match '_Data$' -and -not (Test-GameDir $p)) {
        try { $p = Split-Path -Path $p -Parent } catch { return $null }
    }

    if (-not (Test-Path -LiteralPath $p -PathType Container)) { return $null }

    # 1) 本身就是游戏目录
    if (Test-GameDir $p) {
        try { return (Get-Item -LiteralPath $p).FullName } catch { return $p }
    }

    # 2) 填得太深（在游戏目录里面）-> 向上找 3 层
    $up = $p
    for ($i = 0; $i -lt 3; $i++) {
        try { $up = Split-Path -Path $up -Parent } catch { break }
        if ([string]::IsNullOrWhiteSpace($up)) { break }
        if (Test-GameDir $up) {
            try { return (Get-Item -LiteralPath $up).FullName } catch { return $up }
        }
    }

    # 3) 填得太浅（在外面）-> 向下找 4 层
    return Find-GameUnder -root $p -maxDepth 4
}

# ------------------------------------------------------------------ 其它探测来源

function Find-SteamGameDir {
    $candidates = @()
    $steamPath = $null
    try { $steamPath = (Get-ItemProperty -Path "HKCU:\Software\Valve\Steam" -Name SteamPath -ErrorAction SilentlyContinue).SteamPath } catch { }
    if (-not $steamPath) {
        try { $steamPath = (Get-ItemProperty -Path "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam" -Name InstallPath -ErrorAction SilentlyContinue).InstallPath } catch { }
    }
    if (-not $steamPath -and (Test-Path "C:\Program Files (x86)\Steam")) { $steamPath = "C:\Program Files (x86)\Steam" }
    if ($steamPath) {
        $steamPath = $steamPath -replace "/", "\"
        $libRoots = @()
        $libRoots += Join-Path $steamPath "steamapps"
        $vdf = Join-Path $steamPath "steamapps\libraryfolders.vdf"
        if (Test-Path $vdf) {
            try {
                $vdfContent = Get-Content $vdf -Raw
                foreach ($m in [regex]::Matches($vdfContent, '"path"\s+"([^"]+)"')) {
                    $p = $m.Groups[1].Value -replace "\\\\", "\"
                    $libRoots += (Join-Path $p "steamapps")
                }
            } catch { }
        }
        foreach ($lib in $libRoots) {
            try {
                if (-not (Test-Path -LiteralPath $lib)) { continue }
                Get-ChildItem -LiteralPath (Join-Path $lib "common") -Directory -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match 'SiNiSistar|シニシスタ' } |
                    ForEach-Object { if (Test-GameDir $_.FullName) { $candidates += $_.FullName } }
            } catch { }
        }
    }
    return $candidates
}

function Find-UninstallEntries {
    $candidates = @()
    $roots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    foreach ($r in $roots) {
        try {
            $items = Get-ItemProperty $r -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match "SiNiSistar|シニシスタ" }
            foreach ($it in $items) {
                $loc = Normalize-Path $it.InstallLocation
                if ($loc) {
                    $ok = Resolve-GameDir $loc
                    if ($ok) { $candidates += $ok }
                }
            }
        } catch { }
    }
    return $candidates
}

function Get-AllCandidates {
    $all = @()
    $all += Find-SteamGameDir
    $all += Find-UninstallEntries
    $all += Find-GameDirs -seconds $SearchSeconds
    $seen = @{}
    $result = @()
    foreach ($c in $all) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        $key = $c.ToLower()
        if (-not $seen.ContainsKey($key)) { $seen[$key] = $true; $result += $c }
    }
    return $result
}

# ------------------------------------------------------------------ 安装

# 检测 .NET 运行时：MelonLoader 0.7.x 是 net6.0 编译的，它的 runtimeconfig.json 写着
#   "rollForward": "LatestMinor"  +  framework = Microsoft.NETCore.App 6.0.0
# → 只认 6.x：只在 6.x 里向前滚，**不会**跨大版本用 7 / 8 / 9 / 10。
#
# ⚠ 2026-12-15 玩家实测教训：
#   有玩家机器上装着 .NET 8（hostfxr 8.0.21），MelonLoader 仍报
#   「Failed to initialize a .NET domain」，然后自动去下载 .NET 6（网络又卡住）。
#   所以「主版本 >= 6」是错的判据 —— 必须是「存在 6.x」。
#
# 判据分两路，任一命中即视为可用：
#   ① dotnet --list-runtimes 输出里出现 Microsoft.NETCore.App / WindowsDesktop.App 且主版本 == 6
#   ② 注册表卸载项里有「.NET Runtime」/「Windows Desktop Runtime」且主版本 == 6
function Test-DotNetRuntime {
    $majors = New-Object System.Collections.ArrayList
    $hasX64_6 = $false
    $hasX86_6 = $false

    $pf64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $pf86 = ${env:ProgramFiles(x86)}

    # ① 直接扫描 64 位 Program Files 下的 shared 运行时目录（不受 PATH 或 x86 dotnet 遮蔽影响）
    if ($pf64) {
        foreach ($fw in @('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App')) {
            $fwDir = Join-Path $pf64 ("dotnet\shared\" + $fw)
            if (-not (Test-Path -LiteralPath $fwDir -PathType Container)) { continue }
            try {
                foreach ($vd in (Get-ChildItem -LiteralPath $fwDir -Directory -ErrorAction SilentlyContinue)) {
                    if ($vd.Name -match '^(\d+)\.') {
                        $mj = [int]$Matches[1]
                        [void]$majors.Add($mj)
                        if ($mj -eq 6) { $hasX64_6 = $true }
                    }
                }
            } catch { }
        }
    }

    # ② 调用 dotnet --list-runtimes（优先 64 位 dotnet.exe），并按路径区分 x64 / x86
    $dotnetExe = $null
    if ($pf64) {
        $cand64 = Join-Path $pf64 'dotnet\dotnet.exe'
        if (Test-Path -LiteralPath $cand64 -PathType Leaf) { $dotnetExe = $cand64 }
    }
    if (-not $dotnetExe) { $dotnetExe = 'dotnet' }
    try {
        $lines = & $dotnetExe --list-runtimes 2>$null
        foreach ($ln in $lines) {
            if ($ln -match 'Microsoft\.(NETCore|WindowsDesktop)\.App\s+(\d+)\.[^\[]*\[([^\]]+)\]') {
                $mj = [int]$Matches[2]
                $rtPath = $Matches[3]
                [void]$majors.Add($mj)
                $isX86 = ($pf86 -and $rtPath.StartsWith($pf86, [System.StringComparison]::OrdinalIgnoreCase)) -or ($rtPath -match 'Program Files \(x86\)')
                if ($mj -eq 6) {
                    if ($isX86) { $hasX86_6 = $true } else { $hasX64_6 = $true }
                }
            }
        }
    } catch { }

    # ③ 始终扫 64 位与 32 位卸载注册表补充检测（不再因上面搜到 8/9/10 就跳过 6.x）
    foreach ($regPath in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )) {
        try {
            $keys = Get-ItemProperty $regPath -ErrorAction SilentlyContinue
            foreach ($k in $keys) {
                $dn = $k.DisplayName
                if ($null -eq $dn) { continue }
                if ($dn -match '(Windows Desktop Runtime|Microsoft \.NET Runtime|Microsoft ASP\.NET Core Runtime).*?(\d+)\.') {
                    $mj = [int]$Matches[2]
                    [void]$majors.Add($mj)
                    if ($mj -eq 6) {
                        if ($dn -match '\(x86\)|\bx86\b') { $hasX86_6 = $true }
                        else { $hasX64_6 = $true }
                    }
                }
            }
        } catch { }
    }

    $max = 0
    foreach ($m in $majors) { if ($m -gt $max) { $max = $m } }
    return @{ Ok = $hasX64_6; MaxMajor = $max; HasX86Only = (-not $hasX64_6 -and $hasX86_6) }
}

function Get-GameVersion($dir) {
    $bf = Join-Path $dir "build_info.txt"
    if (Test-Path $bf) { try { return (Get-Content $bf -Raw).Trim() } catch { return "?" } }
    return "?"
}

# 读一个 dll 的版本号（1.0.9.0 -> 1.0.9）
function Get-DllVersion($dllPath) {
    if (-not (Test-Path $dllPath)) { return $null }
    try {
        $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($dllPath)
        $v = $vi.FileVersion
        if ([string]::IsNullOrWhiteSpace($v)) { $v = $vi.ProductVersion }
        if ([string]::IsNullOrWhiteSpace($v)) { return "?" }
        return ($v -replace "\.0$", "")
    } catch {
        return "?"
    }
}

# 按需同步：文件大小一样就跳过，只复制真正有变化的。
# 更新时通常只有 AllAbnormalMod.dll 变了，几秒钟就能装完。
function Sync-Tree($srcDir, $dstDir, [switch]$VerifyHash, [string[]]$SkipPrefixes = @()) {
    $copied = 0
    $skipped = 0
    if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
    foreach ($f in (Get-ChildItem $srcDir -Recurse -File -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring($srcDir.Length).TrimStart("\")
        $shouldSkipPrefix = $false
        if ($SkipPrefixes -and $SkipPrefixes.Count -gt 0) {
            foreach ($pfx in $SkipPrefixes) {
                if (-not [string]::IsNullOrEmpty($pfx) -and $rel.StartsWith($pfx, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $shouldSkipPrefix = $true
                    break
                }
            }
        }
        if ($shouldSkipPrefix) {
            $skipped++
            continue
        }
        $target = Join-Path $dstDir $rel
        $targetParent = Split-Path $target -Parent
        if (-not (Test-Path $targetParent)) { New-Item -ItemType Directory -Path $targetParent -Force | Out-Null }
        $needCopy = $true
        if (Test-Path -LiteralPath $target) {
            try {
                $dst = Get-Item -LiteralPath $target
                if ($VerifyHash) {
                    if ($dst.Length -eq $f.Length) {
                        $hSrc = (Get-FileHash -Algorithm SHA256 -LiteralPath $f.FullName).Hash
                        $hDst = (Get-FileHash -Algorithm SHA256 -LiteralPath $target).Hash
                        if ($hSrc -and $hSrc -eq $hDst) { $needCopy = $false }
                    }
                } elseif ($dst.Length -eq $f.Length -and $dst.LastWriteTimeUtc -eq $f.LastWriteTimeUtc) {
                    $needCopy = $false
                }
            } catch { }
        }
        if ($needCopy) {
            try {
                Copy-Item -LiteralPath $f.FullName -Destination $target -Force -ErrorAction Stop
                $copied++
            } catch {
                # 复制失败（最常见是游戏开着、文件被占用）：必须中断，
                # 否则会留下「一半旧一半新」的状态。
                throw "写入 $target 失败：$($_.Exception.Message)"
            }
        } else { $skipped++ }
    }
    return @{ Copied = $copied; Skipped = $skipped }
}

# 早期安装器有个毛病：目标目录已存在时会把 MelonLoader 整个塞进去，
# 结果在 MelonLoader\MelonLoader\ 下留下一整套运行时文件（几十 MB 垃圾，
# 而且真正该更新的依赖根本没更新到）。这里认出来就清掉。
function Remove-NestedResidue($gameDir) {
    $nested = Join-Path $gameDir "MelonLoader\MelonLoader"
    # 判据：这个嵌套目录存在就清。正常安装绝不可能产生 MelonLoader\MelonLoader。
    # 原来要求 net6\MelonLoader.dll 存在才清 —— 玩家删过那个文件、或只有 net35/net472 时
    # 会被判成「无残留」而跳过，几十 MB 垃圾一直留着。
    if (-not (Test-Path -LiteralPath $nested -PathType Container)) { return $false }
    try {
        Remove-Item -LiteralPath $nested -Recurse -Force -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

# MelonLoader 0.7.x 的 bootstrap 用 ANSI 路径去定位 UnityPlayer.dll，
# 路径里只要有一个非 ASCII 字符（中文、日文、俄文……）就会失败。
# 现象：安装一路成功，但进游戏后按 Home / Delete 毫无反应，Mod 一次都没被加载；
#       MelonLoader\Latest.log 只有一行 plthook_open error: Cannot get module ...
# 这是 MelonLoader 自己的 bug（官方 issue #910，0.7.1 到 0.7.3 一直没修），
# 与本 Mod 无关，只能在安装环节提前拦住，让玩家先把路径改掉。
# 把 Loader.cfg 里的 force_offline_generation 从 false 改成 true。
# MelonLoader 每次启动都会去 api.melonloader.com 查现成的调试缓存，而本作在官方
# API 上返回 Game Not Found，国内还经常解析不了域名 —— 纯属白等，控制台里还多一行
# 「不知道这样的主机」。我们的包内置了离线依赖，用不上它，所以顺手关掉。
# 逐字节读、按原编码写回，只动这一行，BOM / 换行 / 其余内容都不碰。
function Set-OfflineGeneration([string]$cfgPath) {
    try {
        $raw = [System.IO.File]::ReadAllBytes($cfgPath)
        $hasBom = ($raw.Length -ge 3 -and $raw[0] -eq 0xEF -and $raw[1] -eq 0xBB -and $raw[2] -eq 0xBF)
        $offset = if ($hasBom) { 3 } else { 0 }
        $text = [System.Text.Encoding]::UTF8.GetString($raw, $offset, $raw.Length - $offset)
        $new = [regex]::Replace($text, '(?im)^([ \t]*force_offline_generation[ \t]*=[ \t]*)false([ \t]*)(\r?)$', '${1}true${2}${3}')
        if ($new -ceq $text) { return $false }
        [System.IO.File]::WriteAllText($cfgPath, $new, (New-Object System.Text.UTF8Encoding($hasBom)))
        return $true
    } catch {
        return $false
    }
}

function Test-NonAsciiPath([string]$dir) {
    if ([string]::IsNullOrEmpty($dir)) { return $false }
    foreach ($ch in $dir.ToCharArray()) {
        if ([int]$ch -gt 127) { return $true }
    }
    return $false
}

function Get-NonAsciiSegments([string]$dir) {
    $hits = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrEmpty($dir)) { return @() }
    foreach ($seg in ($dir -split '[\\/]+')) {
        if ([string]::IsNullOrEmpty($seg)) { continue }
        $hasNonAscii = $false
        foreach ($ch in $seg.ToCharArray()) {
            if ([int]$ch -gt 127) { $hasNonAscii = $true; break }
        }
        if ($hasNonAscii -and -not ($hits -contains $seg)) {
            [void]$hits.Add($seg)
        }
    }
    return @($hits.ToArray())
}

function Install-Into($gameDir) {
    $srcRoot = Join-Path $PSScriptRoot "ModData"

    # ⓪ 安装包完整性：一次核查 4 个关键源路径，缺任一项都提前给出明确原因
    $requiredItems = @(
        @{ Path = (Join-Path $srcRoot "version.dll"); Label = "ModData\version.dll"; IsDir = $false },
        @{ Path = (Join-Path $srcRoot "MelonLoader"); Label = "ModData\MelonLoader\"; IsDir = $true },
        @{ Path = (Join-Path $srcRoot "Mods\AllAbnormalMod.dll"); Label = "ModData\Mods\AllAbnormalMod.dll"; IsDir = $false },
        @{ Path = (Join-Path $srcRoot "Localize\ZH_CN"); Label = "ModData\Localize\ZH_CN\"; IsDir = $true }
    )
    $missingItems = @()
    foreach ($req in $requiredItems) {
        $pt = if ($req.IsDir) { 'Container' } else { 'Leaf' }
        if (-not (Test-Path -LiteralPath $req.Path -PathType $pt)) {
            $missingItems += $req.Label
        }
    }
    if ($missingItems.Count -gt 0) {
        Write-Ui ""
        Write-Ui "==========================================================" -Color Red
        Write-Ui ("  【重要】安装包不完整 —— 缺少 " + ($missingItems -join "、")) -Color Red
        Write-Ui ""
        Write-Ui "  ModData 里装着 MelonLoader 运行时、Mod 本体与语言包（解包约 66 MB）。" -Color Yellow
        Write-Ui "  常见原因是没有完整解压 zip，或者文件被杀毒软件误删/隔离。" -Color Yellow
        Write-Ui ""
        Write-Ui "  请把下载的 zip 整个解压到纯英文文件夹（例如 D:\SiNiSistar2-Mod）再运行，" -Color White
        Write-Ui "  如被杀软拦截请先恢复或加入白名单后重新解压。" -Color White
        Write-Ui "==========================================================" -Color Red
        Write-Ui ""
        return $false
    }

    # ---- 装之前先查几个会直接导致失败的环境问题，别等写一半才炸 ----
    $missingDotNet6 = $false
    if (-not $DryRun) {
        # ① 游戏开着：Mods\AllAbnormalMod.dll 和 MelonLoader 的 dll 都被锁，
        #    写到一半必然抛异常，留下「框架新、mod 旧」这类半更新状态。
        $running = @(Get-Process -Name "SiNiSistar2" -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            Write-Ui ""
            Write-Ui "==========================================================" -Color Red
            Write-Ui "  【重要】游戏正在运行，现在装会失败" -Color Red
            Write-Ui ""
            Write-Ui "  安装要覆盖 Mods\AllAbnormalMod.dll 和 MelonLoader 里的文件，" -Color Yellow
            Write-Ui "  游戏开着的时候这些文件是锁住的，写不进去。" -Color Yellow
            Write-Ui "  更麻烦的是会装到一半中断 —— 框架换了、mod 没换，反而更乱。" -Color Yellow
            Write-Ui ""
            Write-Ui "  请先关掉游戏，再重新运行 install.bat。" -Color White
            Write-Ui "==========================================================" -Color Red
            Write-Ui ""
            return $false
        }

        # ①.5 误装在 2023 年「動作確認用ROM」（Mono 编译开发测试版）：缺少正式版的 GameAssembly.dll
        $gameAsmPath = Join-Path $gameDir "GameAssembly.dll"
        if (-not (Test-Path -LiteralPath $gameAsmPath -PathType Leaf)) {
            $isMonoRom = $false
            if (Test-Path -LiteralPath (Join-Path $gameDir "MonoBleedingEdge") -PathType Container) {
                $isMonoRom = $true
            } else {
                foreach ($dd in (Get-ChildItem -LiteralPath $gameDir -Filter "*_Data" -Directory -ErrorAction SilentlyContinue)) {
                    if (Test-Path -LiteralPath (Join-Path $dd.FullName "Managed") -PathType Container) {
                        $isMonoRom = $true
                        break
                    }
                }
            }
            if ($isMonoRom) {
                Write-Ui ""
                Write-Ui "==========================================================" -Color Red
                Write-Ui "  【重要】这个目录不是正式版游戏，无法运行本 Mod" -Color Red
                Write-Ui ""
                Write-Ui "    $gameDir" -Color Yellow
                Write-Ui ""
                Write-Ui "  检测到它是 2023 年「動作確認用ROM」（Mono 编译测试版）：" -Color Yellow
                Write-Ui "  目录里没有正式版必须的 GameAssembly.dll（存在 MonoBleedingEdge / Managed）。" -Color DarkGray
                Write-Ui "  本 Mod 基于 IL2CPP 正式版（v1.0.1 ~ v1.3.1）开发，接口完全不同。" -Color Yellow
                Write-Ui ""
                Write-Ui "  解决办法：请改为选择包含 GameAssembly.dll 的正式版游戏目录。" -Color White
                Write-Ui "==========================================================" -Color Red
                Write-Ui ""
                return $false
            }
        }

        # ①.6 SiNiSistar2_Data 被改名（如 SiNiSistar2_Data-备份），导致启动报错 Data folder not found
        $exeExists = Test-Path -LiteralPath (Join-Path $gameDir "SiNiSistar2.exe") -PathType Leaf
        $stdDataExists = Test-Path -LiteralPath (Join-Path $gameDir "SiNiSistar2_Data") -PathType Container
        if ($exeExists -and -not $stdDataExists) {
            $renamedData = @(Get-ChildItem -LiteralPath $gameDir -Filter "*_Data*" -Directory -ErrorAction SilentlyContinue)
            Write-Ui ""
            Write-Ui "==========================================================" -Color Red
            Write-Ui "  【重要】游戏数据目录 SiNiSistar2_Data 不存在（疑似被改名）" -Color Red
            Write-Ui ""
            if ($renamedData.Count -gt 0) {
                Write-Ui ("  在目录中发现其它 Data 文件夹：" + (($renamedData | ForEach-Object { $_.Name }) -join "、")) -Color Yellow
            }
            Write-Ui "  主程序 SiNiSistar2.exe 写死了只认「SiNiSistar2_Data」这个名字，" -Color Yellow
            Write-Ui "  改了名字游戏自己就会弹窗「Data folder not found」彻底打不开。" -Color Yellow
            Write-Ui ""
            Write-Ui "  解决办法：请把它改回原名 SiNiSistar2_Data，然后重新运行 install.bat。" -Color White
            Write-Ui "  （避坑：要改纯英文路径时，只能改最外层游戏文件夹，里面所有名字一律别动！）" -Color DarkGray
            Write-Ui "==========================================================" -Color Red
            Write-Ui ""
            return $false
        }

        # ② .NET 运行时：必须存在 x64 的 6.x
        $dn = Test-DotNetRuntime
        if (-not $dn.Ok) {
            $missingDotNet6 = $true
            Write-Ui ""
            Write-Ui "==========================================================" -Color Yellow
            Write-Ui "  【注意】没检测到 x64 的 .NET 6 运行时" -Color Yellow
            Write-Ui ""
            if ($dn.HasX86Only) {
                Write-Ui "  检测到的是 32 位 (x86) 的 .NET 6，但游戏与 MelonLoader 是 64 位 (x64)，" -Color DarkGray
                Write-Ui "  请另外下载并安装 x64 版本的 .NET Desktop Runtime 6.0。" -Color DarkGray
            } elseif ($dn.MaxMajor -gt 6) {
                Write-Ui "  检测到的是 .NET $($dn.MaxMajor)，但 MelonLoader 只认 6.x。" -Color DarkGray
                Write-Ui "  它的 runtimeconfig 写死 rollForward: LatestMinor —— 只在 6.x 内向前滚，" -Color DarkGray
                Write-Ui "  不会跨大版本用 8 / 9 / 10。光装高版本不够，得再装一个 x64 的 .NET 6。" -Color DarkGray
            } elseif ($dn.MaxMajor -gt 0) {
                Write-Ui "  检测到的最高主版本：$($dn.MaxMajor)（需要 x64 的 6.x）" -Color DarkGray
            } else {
                Write-Ui "  这台机器上没找到任何 .NET 运行时。" -Color DarkGray
            }
            Write-Ui ""
            Write-Ui "  MelonLoader 需要它才能启动。系统自带的 .NET Framework 4.x 不算，" -Color Yellow
            Write-Ui "  那是另外一套东西 —— 缺了它游戏启动时会弹：" -Color Yellow
            Write-Ui "      Fatal error - Failed to load il2cpp" -Color DarkGray
            Write-Ui ""
            Write-Ui "  下载（选 x64 的 Desktop Runtime）：" -Color White
            Write-Ui "      https://dotnet.microsoft.com/download/dotnet/6.0" -Color Cyan
            Write-Ui ""
            Write-Ui "  装完不用重装本 Mod，直接启动游戏即可。" -Color DarkGray
            Write-Ui "  如果游戏本来就能跑，忽略这条继续装就行。" -Color DarkGray
            Write-Ui "==========================================================" -Color Yellow
            Write-Ui ""
        }

        # ③ 游戏在 Program Files 下：普通权限写不进去（Steam 默认库就在这儿）
        if ($gameDir -match '^[A-Za-z]:\\Program Files( \(x86\))?\\') {
            $isAdmin = $false
            try {
                $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            } catch { }
            if (-not $isAdmin) {
                Write-Ui ""
                Write-Ui "==========================================================" -Color Red
                Write-Ui "  【重要】游戏装在 Program Files 下，需要管理员权限" -Color Red
                Write-Ui ""
                Write-Ui "    $gameDir" -Color Yellow
                Write-Ui ""
                Write-Ui "  Program Files 对普通用户是只读的，安装会报「拒绝访问」。" -Color Yellow
                Write-Ui ""
                Write-Ui "  办法：右键 install.bat，选「以管理员身份运行」。" -Color White
                Write-Ui "==========================================================" -Color Red
                Write-Ui ""
                return $false
            }
        }

        # ④ 复制前先做一次真实写权限探测，避免写到一半因只读或安全软件拦截中断
        $writeProbe = Join-Path $gameDir (".allabnormalmod_writetest_" + [guid]::NewGuid().ToString("N") + ".tmp")
        try {
            [System.IO.File]::WriteAllText($writeProbe, "ok")
            Remove-Item -LiteralPath $writeProbe -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Ui ""
            Write-Ui "==========================================================" -Color Red
            Write-Ui "  【重要】当前没有该游戏目录的写入权限" -Color Red
            Write-Ui ""
            Write-Ui "    $gameDir" -Color Yellow
            Write-Ui ""
            Write-Ui "  可能原因：目录被设为只读、需要管理员权限，或被安全软件拦截。" -Color Yellow
            Write-Ui "  细节：$($_.Exception.Message)" -Color DarkGray
            Write-Ui "  请右键 install.bat 选「以管理员身份运行」，或检查目录权限后重试。" -Color White
            Write-Ui "==========================================================" -Color Red
            Write-Ui ""
            return $false
        }
    }

    if ((Test-NonAsciiPath $gameDir) -and -not $DryRun) {
        $badSegs = @(Get-NonAsciiSegments $gameDir)
        Write-Ui ""
        Write-Ui "==========================================================" -Color Red
        Write-Ui "  【重要】这个游戏路径里有中文或其他非英文字符" -Color Red
        Write-Ui ""
        Write-Ui "    $gameDir" -Color Yellow
        Write-Ui ""
        if ($badSegs.Count -gt 0) {
            Write-Ui ("  共有 " + $badSegs.Count + " 段目录含非英文字符（每一段都必须改成纯英文）：") -Color Red
            for ($si = 0; $si -lt $badSegs.Count; $si++) {
                Write-Ui ("    [" + ($si + 1) + "] " + $badSegs[$si]) -Color Yellow
            }
            Write-Ui "  常见踩坑：只改了最里层或最外层，中间层还留着中文父文件夹，游戏一样会启动失败。" -Color DarkGray
            Write-Ui ""
        }
        Write-Ui "  MelonLoader 遇到这种路径会启动失败 —— 文件能装进去，" -Color Yellow
        Write-Ui "  但进游戏后按 Home / Delete / F9 不会有任何反应。" -Color Yellow
        Write-Ui ""
        Write-Ui "  这是 MelonLoader 自身的 bug（官方 issue #910，至今未修），" -Color DarkGray
        Write-Ui "  与本 Mod 无关。解决办法：" -Color DarkGray
        Write-Ui "    1. 关掉本安装器" -Color White
        Write-Ui "    2. 把游戏文件夹改成纯英文名，或整个移到纯英文路径" -Color White
        Write-Ui "       （例：D:\Games\SiNiSistar2）" -Color DarkGray
        Write-Ui "    3. 再运行一次 install.bat" -Color White
        Write-Ui ""
        Write-Ui "  * 只改外层的文件夹，游戏目录里面的东西一律别动 —— 尤其是" -Color Red
        Write-Ui "    SiNiSistar2_Data 这个名字，改了就启动不了（会弹 Data folder not found）。" -Color Red
        Write-Ui ""
        Write-Ui "  只改文件夹名不会丢存档，也不用重新下载游戏。" -Color DarkGray
        Write-Ui "==========================================================" -Color Red
        Write-Ui ""
        $go = "n"
        try { $go = Read-Host "  仍然要装到这个目录吗？（装好后面板一样打不开）(y/N)" } catch { }
        if ($null -ne $go) { $go = $go.Trim() }
        if ($go -ne "y" -and $go -ne "Y") {
            Write-Ui ""
            Write-Ui "  已取消。请先把游戏移到纯英文路径，再运行安装器。" -Color Yellow
            Write-Ui ""
            return $false
        }
        Write-Ui ""
        Write-Ui "  继续安装。路径问题仍然存在，这一步需要你自己改。" -Color Yellow
    }
    $newVer = Get-DllVersion (Join-Path $srcRoot "Mods\AllAbnormalMod.dll")
    $oldVer = Get-DllVersion (Join-Path $gameDir "Mods\AllAbnormalMod.dll")
    $isUpdate = ($null -ne $oldVer)

    Write-Ui ""
    Write-Ui "==========================================================" -Color Cyan
    Write-Ui "  游戏目录: $gameDir" -Color Cyan
    $ver = Get-GameVersion $gameDir
    if ($ver -ne "?") {
        Write-Ui "  游戏版本: $ver" -Color Cyan
        # 只取 build_info 里 '-' 前面的版本段。
        # 整串直接过滤非数字会把 build hash 一起吃进来：
        # v1.3.1-2b770f7 -> 1.3.127707（把 2b770f7 的数字当成了第四段）。
        # 碰巧不影响和 1.2.0 的比较结果，但语义是错的，将来加版本判断会踩坑。
        $vnum = ($ver -split '-')[0] -replace "[^0-9.]", ""
        if ([string]::IsNullOrEmpty($vnum)) { $vnum = "1.0" }
        try {
            if ([version]$vnum -lt [version]"1.2.0") {
                Write-Ui "  [注意] 游戏版本较旧，如异常请升级到 1.3.1" -Color Yellow
            }
            # 1.5 ~ 1.9 这个区间的编号有两个来源，光看数字分不出来：
            #   1) 2023 年的「動作確認用ROM」v1.7.1 —— 开发中的测试版，
            #      接口与正式版完全不同，本 Mod 在上面跑不起来；
            #   2) 将来可能出现的正式版。
            # 数字比较在这里帮倒忙：1.7.1 比 1.3.1「大」，所以上面那条
            # 「版本较旧」永远不会命中，玩家装了用不了还不知道为什么。
            # 不能断言（可能误伤未来正式版），只给提示让玩家自己确认。
            if ($vnum -match '^1\.[5-9]\.') {
                Write-Ui "  [注意] 游戏版本是 $ver，这个编号比较特殊" -Color Yellow
                Write-Ui "         如果它是 2023 年的「動作確認用ROM」（开发测试版），本 Mod 无法在上面运行；" -Color Yellow
                Write-Ui "         正式版从 v1.0.1 重新编号，目前最新为 v1.3.1。" -Color DarkGray
            }
        } catch { }
    }
    if (-not $isUpdate) {
        Write-Ui "  Mod 状态: 没装过，将全新安装 v$newVer" -Color Green
    } elseif ($oldVer -eq $newVer) {
        Write-Ui "  Mod 状态: 已装 v$oldVer（与安装包同版本，将校验并修复缺失文件）" -Color Green
    } else {
        Write-Ui "  Mod 状态: 已装 v$oldVer  ->  将更新到 v$newVer" -Color Green
    }
    Write-Ui "==========================================================" -Color Cyan

    # 早期安装器留下的嵌套目录先清掉：它不但占地方，还会让后面的同步白做
    if (Remove-NestedResidue $gameDir) {
        Write-Ui "  [清理] 发现旧版安装器留下的嵌套目录 MelonLoader\MelonLoader\，已删除" -Color Yellow
    }

    Write-Ui "[1/4] 同步 MelonLoader 运行框架（含离线 IL2CPP 依赖）..."
    # version.dll 有 11 MB，同版本重复运行时没必要再写一遍：大小一致就跳过
    $verSrc = Join-Path $srcRoot "version.dll"
    $verDst = Join-Path $gameDir "version.dll"
    $needVer = $true
    if (Test-Path -LiteralPath $verDst) {
        try {
            $d = Get-Item -LiteralPath $verDst
            $s = Get-Item -LiteralPath $verSrc
            if ($d.Length -eq $s.Length -and $d.LastWriteTimeUtc -eq $s.LastWriteTimeUtc) { $needVer = $false }
        } catch { }
    }
    if ($needVer) {
        try {
            Copy-Item -LiteralPath $verSrc -Destination $verDst -Force -ErrorAction Stop
        } catch {
            Write-Ui "      写入 version.dll 失败：$($_.Exception.Message)" -Color Red
            Write-Ui "      可能是游戏还开着（文件被占用），或者没有管理员权限。" -Color Yellow
            return $false
        }
    }
    $mlSkipPrefixes = @()
    $existingIl2cppDll = Join-Path $gameDir "MelonLoader\Il2CppAssemblies\Il2CppSiNiSistar2.dll"
    if ($ver -ne "?" -and (Test-Path -LiteralPath $existingIl2cppDll -PathType Leaf)) {
        $verNumOnly = ($ver -split '-')[0] -replace "[^0-9.]", ""
        if (-not [string]::IsNullOrEmpty($verNumOnly) -and -not ($verNumOnly -match '^1\.3\.1(\.|$)')) {
            $mlSkipPrefixes = @("Il2CppAssemblies\")
            Write-Ui "      [保护] 游戏版本为 $ver（非 1.3.1）且已有本地生成的 Il2CppAssemblies，已跳过覆盖" -Color Yellow
        }
    }
    try {
        $r1 = Sync-Tree (Join-Path $srcRoot "MelonLoader") (Join-Path $gameDir "MelonLoader") -SkipPrefixes $mlSkipPrefixes
        Write-Ui "      写入 $($r1.Copied) 个，跳过 $($r1.Skipped) 个已是最新的"
    } catch {
        Write-Ui "      同步 MelonLoader 失败：$($_.Exception.Message)" -Color Red
        Write-Ui "      可能是游戏还开着（文件被占用），或者没有管理员权限。" -Color Yellow
        return $false
    }
    Write-Ui "[2/4] 安装 Mod 插件..."
    $modDir = Join-Path $gameDir "Mods"
    if (-not (Test-Path $modDir)) { New-Item -ItemType Directory -Path $modDir -Force | Out-Null }
    $srcModDll = Join-Path $srcRoot "Mods\AllAbnormalMod.dll"
    $dstModDll = Join-Path $modDir "AllAbnormalMod.dll"
    try {
        Copy-Item -LiteralPath $srcModDll -Destination $dstModDll -Force -ErrorAction Stop
        if ((Get-Item -LiteralPath $dstModDll).Length -ne (Get-Item -LiteralPath $srcModDll).Length) {
            throw "复制后的文件大小与安装包不一致"
        }
    } catch {
        Write-Ui "      写入 AllAbnormalMod.dll 失败：$($_.Exception.Message)" -Color Red
        Write-Ui "      请确认游戏已关闭后重试。" -Color Yellow
        return $false
    }
    Write-Ui "[3/4] 安装简体中文语言包..."
    $lcDir = Join-Path $gameDir "Mod\Localize\ZH_CN"
    if (-not (Test-Path $lcDir)) { New-Item -ItemType Directory -Path $lcDir -Force | Out-Null }
    try {
        $r3 = Sync-Tree (Join-Path $srcRoot "Localize\ZH_CN") $lcDir -VerifyHash
        Write-Ui "      写入 $($r3.Copied) 个，跳过 $($r3.Skipped) 个已是最新的"
    } catch {
        Write-Ui "      同步语言包失败：$($_.Exception.Message)" -Color Red
        Write-Ui "      请确认游戏已关闭后重试。" -Color Yellow
        return $false
    }
    Write-Ui "[4/4] 检查 MelonLoader 配置..."
    $loaderCfg = Join-Path $gameDir "UserData\Loader.cfg"
    if (Test-Path $loaderCfg) {
        if (Set-OfflineGeneration $loaderCfg) {
            Write-Ui "      已关闭 RemoteAPI 联网检查（force_offline_generation: false -> true）"
        } else {
            Write-Ui "      RemoteAPI 联网检查已是关闭状态，跳过"
        }
    } else {
        Write-Ui "      游戏还没跑过（没有 UserData\Loader.cfg），首次启动后 MelonLoader 会自己生成，跳过"
    }
    Write-Ui ""
    if ($isUpdate) {
        if ($oldVer -eq $newVer) { Write-Ui "校验完成！当前版本 v$newVer" -Color Green }
        else { Write-Ui "更新完成！v$oldVer  ->  v$newVer" -Color Green }
        Write-Ui "  说明：屏蔽清单 Mods\AllAbnormalMod_blocked.txt、控制台设置等都会原样保留。" -Color DarkGray
    } else {
        Write-Ui "安装完成！" -Color Green
    }
    Write-Ui "  (AllAbnormalMod by 大赢经直插白皮赢道&汐蓝)" -Color DarkGray
    Write-Ui ""
    Write-Ui "  ==========================================================" -Color Cyan
    Write-Ui "   >> 面板在游戏里面：没有桌面图标，也没有快捷方式 <<" -Color Yellow
    Write-Ui "   >> 启动游戏后，在游戏里按 Home / Delete / F9 就会弹出来 <<" -Color Yellow
    Write-Ui "      （笔记本推荐直接按 F9，免去 Fn 组合键）" -Color DarkGray
    Write-Ui "  ==========================================================" -Color Cyan
    Write-Ui ""
    Write-Ui "  1) 从 Steam（或你的游戏启动器）正常启动游戏"
    Write-Ui "     （安装包已内置 IL2CPP 离线依赖，首次启动不需要从 GitHub 下载任何东西）"
    Write-Ui "  2) 游戏内：设置 - 语言 - 简体中文"
    Write-Ui "  3) 游戏中任意界面按 Home / Delete / F9 打开 Mod 面板（它在游戏里，不是桌面图标；图鉴里也会自动出现，无需通关解锁）"
    Write-Ui "     W/S 选择   A/D 调等级   鼠标左键/右键点行切换   再按一次 Home / Delete / F9 关闭面板"
    Write-Ui "     面板顶部或边框按住左键可以拖动面板"
    Write-Ui "  4) （可选）想让游戏更流畅、不显示黑色控制台窗口："
    Write-Ui "     用记事本打开 <游戏目录>\UserData\Loader.cfg，把 hide_console = false 改成 true"
    Write-Ui "     （日志仍会写入 MelonLoader\Latest.log）"
    Write-Ui ""
    $insideMode = "none"
    try {
        $srcRootNorm = ([System.IO.Path]::GetFullPath($PSScriptRoot)).TrimEnd('\')
        $dstRootNorm = ([System.IO.Path]::GetFullPath($gameDir)).TrimEnd('\')
        if ($srcRootNorm.Equals($dstRootNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
            $insideMode = "same"
        } elseif ($srcRootNorm.StartsWith(($dstRootNorm + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            $insideMode = "sub"
        }
    } catch { }
    if ($insideMode -eq "sub") {
        Write-Ui ("  [提示] 你把安装包解压在了游戏目录里面 —— 装好后可以将安装包文件夹「" + (Split-Path -Leaf $PSScriptRoot) + "」整个删掉，避免占空间。") -Color Yellow
        Write-Ui ""
    } elseif ($insideMode -eq "same") {
        Write-Ui "  [提示] 检测到安装包文件直接解压散落在游戏根目录中；装完后无需保留安装器，但请注意勿误删游戏本体文件。" -Color Yellow
        Write-Ui ""
    }
    if ($missingDotNet6) {
        Write-Ui "==========================================================" -Color Yellow
        Write-Ui "  【重要提醒】文件已装好，但本机仍缺少 x64 的 .NET 6 运行时" -Color Yellow
        Write-Ui "  现在直接启动游戏，极大概率报错 Failed to load il2cpp / hostfxr！" -Color Red
        Write-Ui ""
        Write-Ui "  方式一（官网下载，请选 Desktop Runtime 的 x64 安装包）：" -Color White
        Write-Ui "      https://dotnet.microsoft.com/download/dotnet/6.0" -Color Cyan
        Write-Ui "  方式二（在 PowerShell / 终端执行一行命令自动装）：" -Color White
        Write-Ui "      winget install Microsoft.DotNet.DesktopRuntime.6 -a x64" -Color Cyan
        Write-Ui "==========================================================" -Color Yellow
        $canPromptBrowser = $false
        try {
            $isNonInteractiveArg = ([Environment]::GetCommandLineArgs() -contains '-NonInteractive')
            $canPromptBrowser = [Environment]::UserInteractive -and (-not [Console]::IsInputRedirected) -and (-not $isNonInteractiveArg)
        } catch { }
        if ($canPromptBrowser) {
            $openDn = "n"
            try { $openDn = Read-Host "  是否现在用浏览器打开 .NET 6 官方下载页？(y/N)" } catch { }
            if ($null -ne $openDn -and ($openDn.Trim() -eq "y" -or $openDn.Trim() -eq "Y")) {
                try { Start-Process "https://dotnet.microsoft.com/download/dotnet/6.0" } catch { }
            }
        }
        Write-Ui ""
    }
    return $true
}

function Select-And-Install($list) {
    if ($list.Count -eq 1) {
        Write-Ui ""
        Write-Ui "已自动找到游戏目录：" -Color Green
        [bool]$ok = Install-Into $list[0]
        if ($ok) { return 'ok' }
        return 'failed'
    }
    Write-Ui ""
    Write-Ui "找到多个游戏目录，请选择要安装的目录：" -Color Green
    for ($i = 0; $i -lt $list.Count; $i++) {
        $ver = Get-GameVersion $list[$i]
        Write-Ui "  [$($i+1)] $($list[$i])  (版本: $ver)"
    }
    $sel = $null
    try { $sel = Read-Host "输入编号 (1-$($list.Count))，直接回车取消" } catch { }
    if ($null -ne $sel) { $sel = $sel.Trim() }
    $idx = 0
    if ([int]::TryParse($sel, [ref]$idx) -and $idx -ge 1 -and $idx -le $list.Count) {
        [bool]$ok = Install-Into $list[$idx-1]
        if ($ok) { return 'ok' }
        return 'failed'
    }
    return 'cancelled'
}

# ------------------------------------------------------------------ 主流程

try {
    Write-Ui ""
    Write-Ui "=== SiNiSistar 2「全异常状态设定」Mod 安装器 ===" -Color Cyan

    # 允许直接指定游戏目录（高级用法，也方便自动化测试）
    if ($GameDir) {
        $resolved = Resolve-GameDir $GameDir
        if ($resolved) {
            if ($DryRun) {
                Write-Ui "解析结果: $resolved" -Color Green
                exit 0
            }
            [bool]$ok = Install-Into $resolved
            if (-not $ok) { exit 1 }
            exit 0
        } else {
            Write-Ui "在指定的目录里没找到游戏：$GameDir" -Color Red
            Write-Ui "请填「包含 SiNiSistar2.exe 的那个文件夹」。" -Color Yellow
            exit 1
        }
    }

    Write-Ui "正在自动查找游戏目录（最多 $SearchSeconds 秒）..." -Color DarkGray
    $candidates = @(Get-AllCandidates)

    # -DryRun 在自动搜索这条路上也要生效，不然测试时会真的写盘
    if ($DryRun) {
        Write-Ui ""
        Write-Ui "=== -DryRun：只列出找到的候选目录，不安装 ===" -Color Green
        if ($candidates.Count -eq 0) {
            Write-Ui "  没找到任何候选" -Color Yellow
        } else {
            for ($i = 0; $i -lt $candidates.Count; $i++) {
                $v = Get-GameVersion $candidates[$i]
                Write-Ui ("  [{0}] {1}  (版本: {2})" -f ($i + 1), $candidates[$i], $v)
            }
        }
        Write-Ui ""
        exit 0
    }

    $state = 'cancelled'
    if ($candidates.Count -gt 0) {
        $state = Select-And-Install $candidates
    }

    if ($state -eq 'ok') { exit 0 }
    if ($state -eq 'failed') { exit 1 }

    # 没找到、或者多选目录时取消了选择 -> 让玩家手填，填错可以重填
    Write-Ui ""
    if ($candidates.Count -eq 0) {
        Write-Ui "没能自动找到游戏目录。麻烦手动填一下。" -Color Yellow
    }
    Write-Ui ""
    Write-Ui "怎么填（任选一种都行）：" -Color Cyan
    Write-Ui "  1. 打开游戏文件夹，找到 SiNiSistar2.exe"
    Write-Ui "     右键它 -> 打开文件所在的位置 -> 点地址栏复制路径"
    Write-Ui "  2. 或者直接把「有 SiNiSistar2.exe 的那个文件夹」拖进这个窗口"
    Write-Ui "     （拖进来如果带引号也没关系，会自动去掉）"
    Write-Ui "  3. 填上一级文件夹也可以，会自动往下找。"
    Write-Ui ""
    Write-Ui "  注意：不要填 exe 文件本身以外的无关目录；填 SiNiSistar2.exe 也能认。" -Color DarkGray
    Write-Ui ""

    $done = $false
    $abortedOnInstall = $false
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $manual = $null
        try { $manual = Read-Host "请粘贴或拖入游戏目录（直接回车退出）" } catch { }
        if ([string]::IsNullOrWhiteSpace($manual)) {
            Write-Ui "已取消安装。" -Color Yellow
            break
        }
        $resolved = Resolve-GameDir $manual
        if ($resolved) {
            [bool]$ok = Install-Into $resolved
            if ($ok) { $done = $true } else { $abortedOnInstall = $true }
            break
        }
        Write-Ui "这个路径里没找到游戏。再试一次吧（还能试 $(5 - $attempt) 次）：" -Color Red
        Write-Ui "  你填的是：$manual" -Color DarkGray
    }

    if (-not $done) {
        if (-not $abortedOnInstall) {
            Write-Ui ""
            Write-Ui "安装取消。可以去视频评论区留言告诉我你的游戏装在哪，我来适配。" -Color Yellow
        }
        exit 1
    }
    exit 0
} catch {
    Write-Ui ""
    Write-Ui ("  [错误] 安装过程发生异常：" + $_.Exception.Message) -Color Red
    Write-Ui "  可尝试右键「在终端中打开」手动执行 .\install.ps1，或参考 README.md 手动安装。" -Color Yellow
    exit 1
}
