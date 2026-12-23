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
            $subs = Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue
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
    # 填了 Data 目录 -> 取父目录
    if ($p -match '_Data$') {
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
    $has6 = $false

    # ① dotnet --list-runtimes
    try {
        $lines = & dotnet --list-runtimes 2>$null
        foreach ($ln in $lines) {
            if ($ln -match 'Microsoft\.(NETCore|WindowsDesktop)\.App\s+(\d+)\.') {
                $mj = [int]$Matches[2]
                [void]$majors.Add($mj)
                if ($mj -eq 6) { $has6 = $true }
            }
        }
    } catch { }

    # ② 注册表兜底（dotnet 命令不在 PATH 时）
    if ($majors.Count -eq 0) {
        try {
            $keys = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue
            foreach ($k in $keys) {
                $dn = $k.DisplayName
                if ($null -eq $dn) { continue }
                if ($dn -match '(Windows Desktop Runtime|Microsoft \.NET Runtime|Microsoft ASP\.NET Core Runtime).*?(\d+)\.') {
                    $mj = [int]$Matches[2]
                    [void]$majors.Add($mj)
                    if ($mj -eq 6) { $has6 = $true }
                }
            }
        } catch { }
    }

    $max = 0
    foreach ($m in $majors) { if ($m -gt $max) { $max = $m } }
    return @{ Ok = $has6; MaxMajor = $max }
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
function Sync-Tree($srcDir, $dstDir) {
    $copied = 0
    $skipped = 0
    if (-not (Test-Path $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
    foreach ($f in (Get-ChildItem $srcDir -Recurse -File -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring($srcDir.Length).TrimStart("\")
        $target = Join-Path $dstDir $rel
        $targetParent = Split-Path $target -Parent
        if (-not (Test-Path $targetParent)) { New-Item -ItemType Directory -Path $targetParent -Force | Out-Null }
        $needCopy = $true
        if (Test-Path -LiteralPath $target) {
            try {
                $dst = Get-Item -LiteralPath $target
                # 判据从「只看大小」升级成「大小 + 修改时间都相同」。
                # 只看大小的坑：语言包里改一个词（同字节数替换）新旧文件大小完全一样，
                # 于是这个文件永远不会被更新，而安装器照样打印「更新完成」——假成功。
                if ($dst.Length -eq $f.Length -and $dst.LastWriteTimeUtc -eq $f.LastWriteTimeUtc) {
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
        $text = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($cfgPath))
        $new = [regex]::Replace($text, '(?im)^([ \t]*force_offline_generation[ \t]*=[ \t]*)false([ \t]*)(\r?)$', '${1}true${2}${3}')
        if ($new -ceq $text) { return $false }
        [System.IO.File]::WriteAllText($cfgPath, $new, (New-Object System.Text.UTF8Encoding($false)))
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

function Install-Into($gameDir) {
    $srcRoot = Join-Path $PSScriptRoot "ModData"

    # ⓪ 安装包完整性：源目录缺 ModData 就没法往下走。
    #    2026-12-15 玩家截图：解压不完整（只有 install.bat、没有 ModData），
    #    但报错一路走到「写入 version.dll 失败 → 请确认游戏已关闭后重试」，方向完全错了。
    $verProbe = Join-Path $srcRoot "version.dll"
    if (-not (Test-Path -LiteralPath $verProbe)) {
        Write-Host ""
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host "  【重要】安装包不完整 —— 找不到 ModData\version.dll" -ForegroundColor Red
        Write-Host ""
        Write-Host "  你现在运行的是 install.bat，但它旁边的 ModData 文件夹缺失或不完整。" -ForegroundColor Yellow
        Write-Host "  ModData 里装着 MelonLoader 运行时（约 120 MB）。" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  请把下载的 zip 整个解压出来再运行，别只把 install.bat 单独拿出来。" -ForegroundColor White
        Write-Host "  解压到纯英文路径更稳（例如 D:\SiNiSistar2-Mod）。" -ForegroundColor White
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host ""
        return
    }

    # ---- 装之前先查几个会直接导致失败的环境问题，别等写一半才炸 ----
    if (-not $DryRun) {
        # ① 游戏开着：Mods\AllAbnormalMod.dll 和 MelonLoader 的 dll 都被锁，
        #    写到一半必然抛异常，留下「框架新、mod 旧」这类半更新状态。
        $running = @(Get-Process -Name "SiNiSistar2" -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            Write-Host ""
            Write-Host "==========================================================" -ForegroundColor Red
            Write-Host "  【重要】游戏正在运行，现在装会失败" -ForegroundColor Red
            Write-Host ""
            Write-Host "  安装要覆盖 Mods\AllAbnormalMod.dll 和 MelonLoader 里的文件，" -ForegroundColor Yellow
            Write-Host "  游戏开着的时候这些文件是锁住的，写不进去。" -ForegroundColor Yellow
            Write-Host "  更麻烦的是会装到一半中断 —— 框架换了、mod 没换，反而更乱。" -ForegroundColor Yellow
            Write-Host ""
            Write-Host "  请先关掉游戏，再重新运行 install.bat。" -ForegroundColor White
            Write-Host "==========================================================" -ForegroundColor Red
            Write-Host ""
            return
        }

        # ② .NET 运行时：这是 MelonLoader 起不来的头号原因，而且症状是
        #    「Fatal error - Failed to load il2cpp」，玩家根本看不出是缺运行时。
        #    只提示、不阻止安装 —— 检测可能有盲区（精简版系统 / 绿色版运行时），
        #    因为检测不到就拒绝装，反而会把能跑的人挡在外面。
        $dn = Test-DotNetRuntime
        if (-not $dn.Ok) {
            Write-Host ""
            Write-Host "==========================================================" -ForegroundColor Yellow
            Write-Host "  【注意】没检测到 .NET 6 运行时" -ForegroundColor Yellow
            Write-Host ""
            if ($dn.MaxMajor -gt 6) {
                Write-Host "  检测到的是 .NET $($dn.MaxMajor)，但 MelonLoader 只认 6.x。" -ForegroundColor DarkGray
                Write-Host "  它的 runtimeconfig 写死 rollForward: LatestMinor —— 只在 6.x 内向前滚，" -ForegroundColor DarkGray
                Write-Host "  不会跨大版本用 8 / 9 / 10。光装 8.0 不够，得再装一个 .NET 6。" -ForegroundColor DarkGray
            } elseif ($dn.MaxMajor -gt 0) {
                Write-Host "  检测到的最高主版本：$($dn.MaxMajor)（需要 6）" -ForegroundColor DarkGray
            } else {
                Write-Host "  这台机器上没找到任何 .NET 运行时。" -ForegroundColor DarkGray
            }
            Write-Host ""
            Write-Host "  MelonLoader 需要它才能启动。系统自带的 .NET Framework 4.x 不算，" -ForegroundColor Yellow
            Write-Host "  那是另外一套东西 —— 缺了它游戏启动时会弹：" -ForegroundColor Yellow
            Write-Host "      Fatal error - Failed to load il2cpp" -ForegroundColor DarkGray
            Write-Host ""
            Write-Host "  下载（选 x64 的 Desktop Runtime）：" -ForegroundColor White
            Write-Host "      https://dotnet.microsoft.com/download/dotnet/6.0" -ForegroundColor Cyan
            Write-Host ""
            Write-Host "  装完不用重装本 Mod，直接启动游戏即可。" -ForegroundColor DarkGray
            Write-Host "  如果游戏本来就能跑，忽略这条继续装就行。" -ForegroundColor DarkGray
            Write-Host "==========================================================" -ForegroundColor Yellow
            Write-Host ""
        }

        # ③ 游戏在 Program Files 下：普通权限写不进去（Steam 默认库就在这儿）
        if ($gameDir -match '^[A-Za-z]:\\Program Files( \(x86\))?\\') {
            $isAdmin = $false
            try {
                $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
            } catch { }
            if (-not $isAdmin) {
                Write-Host ""
                Write-Host "==========================================================" -ForegroundColor Red
                Write-Host "  【重要】游戏装在 Program Files 下，需要管理员权限" -ForegroundColor Red
                Write-Host ""
                Write-Host "    $gameDir" -ForegroundColor Yellow
                Write-Host ""
                Write-Host "  Program Files 对普通用户是只读的，安装会报「拒绝访问」。" -ForegroundColor Yellow
                Write-Host ""
                Write-Host "  办法：右键 install.bat，选「以管理员身份运行」。" -ForegroundColor White
                Write-Host "==========================================================" -ForegroundColor Red
                Write-Host ""
                return
            }
        }
    }

    if ((Test-NonAsciiPath $gameDir) -and -not $DryRun) {
        Write-Host ""
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host "  【重要】这个游戏路径里有中文或其他非英文字符" -ForegroundColor Red
        Write-Host ""
        Write-Host "    $gameDir" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  MelonLoader 遇到这种路径会启动失败 —— 文件能装进去，" -ForegroundColor Yellow
        Write-Host "  但进游戏后按 Home / Delete 不会有任何反应。" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  这是 MelonLoader 自身的 bug（官方 issue #910，至今未修），" -ForegroundColor DarkGray
        Write-Host "  与本 Mod 无关。解决办法：" -ForegroundColor DarkGray
        Write-Host "    1. 关掉本安装器" -ForegroundColor White
        Write-Host "    2. 把游戏文件夹改成纯英文名，或整个移到纯英文路径" -ForegroundColor White
        Write-Host "       （例：D:\Games\SiNiSistar2）" -ForegroundColor DarkGray
        Write-Host "    3. 再运行一次 install.bat" -ForegroundColor White
        Write-Host ""
        Write-Host "  * 只改外层的文件夹，游戏目录里面的东西一律别动 —— 尤其是" -ForegroundColor Red
        Write-Host "    SiNiSistar2_Data 这个名字，改了就启动不了（会弹 Data folder not found）。" -ForegroundColor Red
        Write-Host ""
        Write-Host "  只改文件夹名不会丢存档，也不用重新下载游戏。" -ForegroundColor DarkGray
        Write-Host "==========================================================" -ForegroundColor Red
        Write-Host ""
        $go = "n"
        try { $go = Read-Host "  仍然要装到这个目录吗？（装好后面板一样打不开）(y/N)" } catch { }
        if ($null -ne $go) { $go = $go.Trim() }
        if ($go -ne "y" -and $go -ne "Y") {
            Write-Host ""
            Write-Host "  已取消。请先把游戏移到纯英文路径，再运行安装器。" -ForegroundColor Yellow
            Write-Host ""
            return
        }
        Write-Host ""
        Write-Host "  继续安装。路径问题仍然存在，这一步需要你自己改。" -ForegroundColor Yellow
    }
    $newVer = Get-DllVersion (Join-Path $srcRoot "Mods\AllAbnormalMod.dll")
    $oldVer = Get-DllVersion (Join-Path $gameDir "Mods\AllAbnormalMod.dll")
    $isUpdate = ($null -ne $oldVer)

    Write-Host ""
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  游戏目录: $gameDir" -ForegroundColor Cyan
    $ver = Get-GameVersion $gameDir
    if ($ver -ne "?") {
        Write-Host "  游戏版本: $ver" -ForegroundColor Cyan
        # 只取 build_info 里 '-' 前面的版本段。
        # 整串直接过滤非数字会把 build hash 一起吃进来：
        # v1.3.1-2b770f7 -> 1.3.127707（把 2b770f7 的数字当成了第四段）。
        # 碰巧不影响和 1.2.0 的比较结果，但语义是错的，将来加版本判断会踩坑。
        $vnum = ($ver -split '-')[0] -replace "[^0-9.]", ""
        if ([string]::IsNullOrEmpty($vnum)) { $vnum = "1.0" }
        try {
            if ([version]$vnum -lt [version]"1.2.0") {
                Write-Host "  [注意] 游戏版本较旧，如异常请升级到 1.3.1" -ForegroundColor Yellow
            }
            # 1.5 ~ 1.9 这个区间的编号有两个来源，光看数字分不出来：
            #   1) 2023 年的「動作確認用ROM」v1.7.1 —— 开发中的测试版，
            #      接口与正式版完全不同，本 Mod 在上面跑不起来；
            #   2) 将来可能出现的正式版。
            # 数字比较在这里帮倒忙：1.7.1 比 1.3.1「大」，所以上面那条
            # 「版本较旧」永远不会命中，玩家装了用不了还不知道为什么。
            # 不能断言（可能误伤未来正式版），只给提示让玩家自己确认。
            if ($vnum -match '^1\.[5-9]\.') {
                Write-Host "  [注意] 游戏版本是 v$ver，这个编号比较特殊" -ForegroundColor Yellow
                Write-Host "         如果它是 2023 年的「動作確認用ROM」（开发测试版），本 Mod 无法在上面运行；" -ForegroundColor Yellow
                Write-Host "         正式版从 v1.0.1 重新编号，目前最新为 v1.3.1。" -ForegroundColor DarkGray
            }
        } catch { }
    }
    if (-not $isUpdate) {
        Write-Host "  Mod 状态: 没装过，将全新安装 v$newVer" -ForegroundColor Green
    } elseif ($oldVer -eq $newVer) {
        Write-Host "  Mod 状态: 已装 v$oldVer（与安装包同版本，将校验并修复缺失文件）" -ForegroundColor Green
    } else {
        Write-Host "  Mod 状态: 已装 v$oldVer  ->  将更新到 v$newVer" -ForegroundColor Green
    }
    Write-Host "==========================================================" -ForegroundColor Cyan

    # 早期安装器留下的嵌套目录先清掉：它不但占地方，还会让后面的同步白做
    if (Remove-NestedResidue $gameDir) {
        Write-Host "  [清理] 发现旧版安装器留下的嵌套目录 MelonLoader\MelonLoader\，已删除" -ForegroundColor Yellow
    }

    Write-Host "[1/4] 同步 MelonLoader 运行框架（含离线 IL2CPP 依赖）..."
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
            Write-Host "      写入 version.dll 失败：$($_.Exception.Message)" -ForegroundColor Red
            Write-Host "      可能是游戏还开着（文件被占用），或者没有管理员权限。" -ForegroundColor Yellow
            return
        }
    }
    try {
        $r1 = Sync-Tree (Join-Path $srcRoot "MelonLoader") (Join-Path $gameDir "MelonLoader")
        Write-Host "      写入 $($r1.Copied) 个，跳过 $($r1.Skipped) 个已是最新的"
    } catch {
        Write-Host "      同步 MelonLoader 失败：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "      可能是游戏还开着（文件被占用），或者没有管理员权限。" -ForegroundColor Yellow
        return
    }
    Write-Host "[2/4] 安装 Mod 插件..."
    $modDir = Join-Path $gameDir "Mods"
    if (-not (Test-Path $modDir)) { New-Item -ItemType Directory -Path $modDir -Force | Out-Null }
    try {
        Copy-Item -LiteralPath (Join-Path $srcRoot "Mods\AllAbnormalMod.dll") -Destination (Join-Path $modDir "AllAbnormalMod.dll") -Force -ErrorAction Stop
    } catch {
        Write-Host "      写入 AllAbnormalMod.dll 失败：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "      请确认游戏已关闭后重试。" -ForegroundColor Yellow
        return
    }
    Write-Host "[3/4] 安装简体中文语言包..."
    $lcDir = Join-Path $gameDir "Mod\Localize\ZH_CN"
    if (-not (Test-Path $lcDir)) { New-Item -ItemType Directory -Path $lcDir -Force | Out-Null }
    try {
        $r3 = Sync-Tree (Join-Path $srcRoot "Localize\ZH_CN") $lcDir
        Write-Host "      写入 $($r3.Copied) 个，跳过 $($r3.Skipped) 个已是最新的"
    } catch {
        Write-Host "      同步语言包失败：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "      请确认游戏已关闭后重试。" -ForegroundColor Yellow
        return
    }
    Write-Host "[4/4] 检查 MelonLoader 配置..."
    $loaderCfg = Join-Path $gameDir "UserData\Loader.cfg"
    if (Test-Path $loaderCfg) {
        if (Set-OfflineGeneration $loaderCfg) {
            Write-Host "      已关闭 RemoteAPI 联网检查（force_offline_generation: false -> true）"
        } else {
            Write-Host "      RemoteAPI 联网检查已是关闭状态，跳过"
        }
    } else {
        Write-Host "      游戏还没跑过（没有 UserData\Loader.cfg），首次启动后 MelonLoader 会自己生成，跳过"
    }
    Write-Host ""
    if ($isUpdate) {
        if ($oldVer -eq $newVer) { Write-Host "校验完成！当前版本 v$newVer" -ForegroundColor Green }
        else { Write-Host "更新完成！v$oldVer  ->  v$newVer" -ForegroundColor Green }
        Write-Host "  说明：屏蔽清单 Mods\AllAbnormalMod_blocked.txt、控制台设置等都会原样保留。" -ForegroundColor DarkGray
    } else {
        Write-Host "安装完成！" -ForegroundColor Green
    }
    Write-Host "  (AllAbnormalMod by 大赢经直插白皮赢道&汐蓝)" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  ==========================================================" -ForegroundColor Cyan
    Write-Host "   >> 面板在游戏里面：没有桌面图标，也没有快捷方式 <<" -ForegroundColor Yellow
    Write-Host "   >> 启动游戏后，在游戏里按 Home 或 Delete 就会弹出来 <<" -ForegroundColor Yellow
    Write-Host "      （笔记本的 Home 可能要按 Fn+Home）" -ForegroundColor DarkGray
    Write-Host "  ==========================================================" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  1) 从 Steam（或你的游戏启动器）正常启动游戏"
    Write-Host "     （安装包已内置 IL2CPP 离线依赖，首次启动不需要从 GitHub 下载任何东西）"
    Write-Host "  2) 游戏内：设置 - 语言 - 简体中文"
    Write-Host "  3) 游戏中任意界面按 Home 或 Delete 打开 Mod 面板（它在游戏里，不是桌面图标；图鉴里也会自动出现，无需通关解锁）"
    Write-Host "     W/S 选择   A/D 调等级   鼠标左键/右键点行切换   Home 或 Delete 再按一下关闭面板"
    Write-Host "     面板顶部或边框按住左键可以拖动面板"
    Write-Host "  4) （可选）想让游戏更流畅、不显示黑色控制台窗口："
    Write-Host "     用记事本打开 <游戏目录>\UserData\Loader.cfg，把 hide_console = false 改成 true"
    Write-Host "     （日志仍会写入 MelonLoader\Latest.log）"
    Write-Host ""
}

# ------------------------------------------------------------------ 主流程

Write-Host ""
Write-Host "=== SiNiSistar 2「全异常状态设定」Mod 安装器 ===" -ForegroundColor Cyan

# 允许直接指定游戏目录（高级用法，也方便自动化测试）
if ($GameDir) {
    $resolved = Resolve-GameDir $GameDir
    if ($resolved) {
        if ($DryRun) { Write-Host "解析结果: $resolved" -ForegroundColor Green }
        else { Install-Into $resolved }
    } else {
        Write-Host "在指定的目录里没找到游戏：$GameDir" -ForegroundColor Red
        Write-Host "请填「包含 SiNiSistar2.exe 的那个文件夹」。" -ForegroundColor Yellow
    }
    return
}

Write-Host "正在自动查找游戏目录（最多 $SearchSeconds 秒）..." -ForegroundColor DarkGray
$candidates = @(Get-AllCandidates)

# -DryRun 在自动搜索这条路上也要生效，不然测试时会真的写盘
if ($DryRun) {
    Write-Host ""
    Write-Host "=== -DryRun：只列出找到的候选目录，不安装 ===" -ForegroundColor Green
    if ($candidates.Count -eq 0) {
        Write-Host "  没找到任何候选" -ForegroundColor Yellow
    } else {
        for ($i = 0; $i -lt $candidates.Count; $i++) {
            $v = Get-GameVersion $candidates[$i]
            Write-Host ("  [{0}] {1}  (版本: {2})" -f ($i + 1), $candidates[$i], $v)
        }
    }
    Write-Host ""
    return
}

function Select-And-Install($list) {
    if ($list.Count -eq 1) {
        Write-Host ""
        Write-Host "已自动找到游戏目录：" -ForegroundColor Green
        Install-Into $list[0]
        return $true
    }
    Write-Host ""
    Write-Host "找到多个游戏目录，请选择要安装的目录：" -ForegroundColor Green
    for ($i = 0; $i -lt $list.Count; $i++) {
        $ver = Get-GameVersion $list[$i]
        Write-Host "  [$($i+1)] $($list[$i])  (版本: $ver)"
    }
    $sel = $null
    try { $sel = Read-Host "输入编号 (1-$($list.Count))，直接回车取消" } catch { }
    if ($null -ne $sel) { $sel = $sel.Trim() }
    $idx = 0
    if ([int]::TryParse($sel, [ref]$idx) -and $idx -ge 1 -and $idx -le $list.Count) {
        Install-Into $list[$idx-1]
        return $true
    }
    return $false
}

$done = $false

if ($candidates.Count -gt 0) {
    $done = Select-And-Install $candidates
}

# 没找到、或者选择时取消了 -> 让玩家手填，填错可以重填
if (-not $done) {
    Write-Host ""
    if ($candidates.Count -eq 0) {
        Write-Host "没能自动找到游戏目录。麻烦手动填一下。" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "怎么填（任选一种都行）：" -ForegroundColor Cyan
    Write-Host "  1. 打开游戏文件夹，找到 SiNiSistar2.exe"
    Write-Host "     右键它 -> 打开文件所在的位置 -> 点地址栏复制路径"
    Write-Host "  2. 或者直接把「有 SiNiSistar2.exe 的那个文件夹」拖进这个窗口"
    Write-Host "     （拖进来如果带引号也没关系，会自动去掉）"
    Write-Host "  3. 填上一级文件夹也可以，会自动往下找。"
    Write-Host ""
    Write-Host "  注意：不要填 exe 文件本身以外的无关目录；填 SiNiSistar2.exe 也能认。" -ForegroundColor DarkGray
    Write-Host ""

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $manual = $null
        try { $manual = Read-Host "请粘贴或拖入游戏目录（直接回车退出）" } catch { }
        if ([string]::IsNullOrWhiteSpace($manual)) {
            Write-Host "已取消安装。" -ForegroundColor Yellow
            break
        }
        $resolved = Resolve-GameDir $manual
        if ($resolved) {
            Install-Into $resolved
            $done = $true
            break
        }
        Write-Host "这个路径里没找到游戏。再试一次吧（还能试 $(5 - $attempt) 次）：" -ForegroundColor Red
        Write-Host "  你填的是：$manual" -ForegroundColor DarkGray
    }

    if (-not $done) {
        Write-Host ""
        Write-Host "安装取消。可以去视频评论区留言告诉我你的游戏装在哪，我来适配。" -ForegroundColor Yellow
    }
}
