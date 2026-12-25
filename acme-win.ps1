param([switch]$SkipMenu)

# acme.sh Windows launcher.
# Runtime: portable Cygwin (same packages as the upstream Windows workflow).
# The --home path must not contain spaces, which acme.sh enforces in __initHome.

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$script:Root           = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:EnvDir         = Join-Path $script:Root '.acme-env'
$script:CygRoot        = Join-Path $script:EnvDir 'cygwin'
$script:SetupExe       = Join-Path $script:EnvDir 'setup-x86_64.exe'
$script:AcmeHome       = Join-Path $script:Root '.acme-home'
$script:ConfigPath     = Join-Path $script:EnvDir 'config.json'
$script:TaskName       = 'acme.sh.cron'
$script:DefaultPackages = 'bash,curl,ca-certificates,openssl,socat,unzip,zip,git,xxd,wget'
$script:DefaultTaskConfigName = 'acme-tasks.json'
$script:TaskTemplateName = 'acme-tasks.example.json'
$script:Config         = $null

function Write-Title([string]$text) {
    Write-Host ''
    Write-Host ('=' * 64) -ForegroundColor DarkCyan
    Write-Host "  $text" -ForegroundColor Cyan
    Write-Host ('=' * 64) -ForegroundColor DarkCyan
}

function Write-Ok([string]$text)   { Write-Host "[OK] $text" -ForegroundColor Green }
function Write-Info([string]$text) { Write-Host $text -ForegroundColor Gray }
function Write-Warn([string]$text) { Write-Host "[!] $text" -ForegroundColor Yellow }
function Write-Err([string]$text)  { Write-Host "[X] $text" -ForegroundColor Red }

function Read-YesNo([string]$prompt, [bool]$default = $true) {
    $hint = if ($default) { 'Y/n' } else { 'y/N' }
    $answer = Read-Host "$prompt [$hint]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return ($answer.Trim().ToLowerInvariant() -in @('y', 'yes', '1'))
}

function Read-WithDefault([string]$prompt, [string]$default) {
    $answer = Read-Host "$prompt [$default]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer.Trim()
}

function Escape-ShArg([string]$value) {
    return "'" + $value.Replace("'", "'\''") + "'"
}

function Resolve-KeyLength([string]$value) {
    $text = ([string]$value).Trim()
    if ($text -eq 'ec-256') {
        Write-Warn 'ec-256 已被新版 acme.sh 弃用，已自动改用 ec-384。'
        return 'ec-384'
    }
    return $text
}

function Get-AcmeCertDirs {
    $cfg = Get-Config
    if (-not (Test-Path -LiteralPath $cfg.AcmeHome -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $cfg.AcmeHome -Directory | Where-Object { $_.Name -ne 'ca' } | ForEach-Object { $_.Name })
}

function Assert-AcmeCertDomain([string]$domain) {
    if (-not $domain) { return }
    $dirs = Get-AcmeCertDirs
    if ($dirs.Count -eq 0) {
        throw "尚未成功申请任何证书（AcmeHome 下没有证书目录）。请先修复申请证书的任务，成功后再安装/删除/撤销证书。"
    }
    if ($dirs -notcontains $domain -and $dirs -notcontains ($domain + '_ecc') -and $dirs -notcontains ($domain + '_mldsa')) {
        throw "证书名 '$domain' 不存在。当前可用的证书目录：$($dirs -join ' , ')。请使用 --list 显示的证书名（通配符任务的证书名带 *，例如 *.example.com）；ECC 证书目录带 _ecc 后缀，对应任务需设置 key_type=ecc。"
    }
}

function Test-AcmeAccountEmailConfigured {
    $conf = Join-Path (Get-Config).AcmeHome 'account.conf'
    if (Test-Path -LiteralPath $conf -PathType Leaf) {
        $line = Select-String -LiteralPath $conf -Pattern '^ACCOUNT_EMAIL=.+' | Select-Object -First 1
        if ($line) { return $true }
    }
    return $false
}

function Warn-MissingAcmeEmail([string]$server, [object]$task) {
    $email = if ($task) { [string]$task.email } else { '' }
    if ($email) { return }
    if ($server -match 'letsencrypt') { return }
    if (Test-AcmeAccountEmailConfigured) { return }
    if ((Get-Config).Email) { return }
    Write-Warn '当前 CA（默认 ZeroSSL）要求账户邮箱，否则注册账户会失败。请二选一：任务里加 "email": "you@example.com"，或设置 "server": "letsencrypt"；也可在菜单 15 设置默认邮箱。'
}

function Resolve-LauncherPath([string]$path) {
    $text = ([string]$path).Trim().Trim('"')
    if (-not $text) { return '' }
    if ($text -match '^~[\\/]') {
        $userHome = $env:USERPROFILE
        if (-not $userHome) { $userHome = "$env:HOMEDRIVE$env:HOMEPATH" }
        $text = Join-Path $userHome $text.Substring(2)
    }
    try {
        if ([IO.Path]::IsPathRooted($text)) { return [IO.Path]::GetFullPath($text) }
        return [IO.Path]::GetFullPath((Join-Path $script:Root $text))
    } catch { return $text }
}

function New-DefaultConfig {
    return [pscustomobject]@{
        Mirror     = 'https://mirrors.kernel.org/sourceware/cygwin/'
        SetupUrl   = 'https://www.cygwin.com/setup-x86_64.exe'
        SetupExe   = $script:SetupExe
        CygwinRoot    = $script:CygRoot
        CygwinManaged = '1'
        AcmeHome   = $script:AcmeHome
        AcmeSource = Join-Path $script:Root 'acme.sh'
        Packages   = $script:DefaultPackages
        TaskConfig = Join-Path $script:Root 'acme-tasks.json'
        Email      = ''
    }
}

function Get-Config {
    if ($null -ne $script:Config) { return $script:Config }
    $cfg = New-DefaultConfig
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            $loaded = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $cfg.PSObject.Properties.Name) {
                if ($loaded.PSObject.Properties.Name -contains $prop -and -not [string]::IsNullOrWhiteSpace([string]$loaded.$prop)) {
                    $cfg.$prop = [string]$loaded.$prop
                }
            }
        } catch {
            Write-Warn "配置文件读取失败，使用默认配置：$($_.Exception.Message)"
        }
    }
    foreach ($name in @('SetupExe', 'CygwinRoot', 'AcmeHome', 'AcmeSource', 'TaskConfig')) {
        $cfg.$name = Resolve-LauncherPath $cfg.$name
    }
    $script:Config = $cfg
    return $cfg
}

function Save-Config {
    $dir = Split-Path -Parent $script:ConfigPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Get-Config | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
}

function Assert-NoSpaces([string]$path) {
    if ($path -match '\s') {
        throw "acme.sh 要求 --home 路径不能包含空格：`n$path`n请从菜单 15 修改为不含空格的路径。"
    }
}

function Add-CygwinToPath {
    $root = (Get-Config).CygwinRoot
    $usrBin = Join-Path $root 'usr\bin'
    $bin = Join-Path $root 'bin'
    foreach ($p in @($usrBin, $bin)) {
        if ($env:PATH -notlike "*$p*") { $env:PATH = "$p;$env:PATH" }
    }
}

function Test-CygwinUsable([string]$root) {
    if ([string]::IsNullOrWhiteSpace($root)) { return $false }
    return ((Test-Path -LiteralPath (Join-Path $root 'bin\bash.exe')) -and
            (Test-Path -LiteralPath (Join-Path $root 'bin\cygpath.exe')))
}

function Find-CygwinRoot {
    $cfg = Get-Config
    $candidates = @($cfg.CygwinRoot, 'C:\cygwin64', 'C:\cygwin', 'C:\tools\cygwin')
    foreach ($candidate in $candidates) {
        if (Test-CygwinUsable $candidate) { return [string]$candidate }
    }
    $roots = @($env:PATH -split ';') | ForEach-Object {
        $p = ([string]$_).Trim()
        if ($p -match '\\usr\\bin$') { Split-Path -Parent (Split-Path -Parent $p) }
        elseif ($p -match '\\bin$') { Split-Path -Parent $p }
        else { $p }
    }
    foreach ($root in ($roots | Select-Object -Unique)) {
        if (Test-CygwinUsable $root) { return [string]$root }
    }
    return ''
}

function Get-SetupExePath {
    $cfg = Get-Config
    if ($cfg.SetupExe -and (Test-Path -LiteralPath $cfg.SetupExe)) { return [string]$cfg.SetupExe }
    if (Test-Path -LiteralPath $script:SetupExe) { return [string]$script:SetupExe }
    foreach ($p in @('C:\tools\cygwin\cygwinsetup.exe', 'C:\cygwin64\setup-x86_64.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return ''
}

function Get-AcmeSourcePath {
    $cfg = Get-Config
    $candidates = @($cfg.AcmeSource, (Join-Path $script:Root 'acme.sh'), (Join-Path $cfg.AcmeHome 'acme.sh'))
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return [string]$candidate }
    }
    $inPath = @($env:PATH -split ';') | Where-Object { $_ -and (Test-Path -LiteralPath (Join-Path $_ 'acme.sh') -PathType Leaf) } | Select-Object -First 1
    if ($inPath) { return (Join-Path $inPath 'acme.sh') }
    return ''
}

function ConvertTo-PosixPathFallback([string]$windowsPath) {
    $full = [System.IO.Path]::GetFullPath($windowsPath)
    $root = [System.IO.Path]::GetPathRoot($full)
    $drive = $root.TrimEnd('\').TrimEnd(':').ToLowerInvariant()
    $rest = $full.Substring($root.Length).TrimStart('\').Replace('\', '/')
    if ($rest) { return "/cygdrive/$drive/$rest" }
    return "/cygdrive/$drive"
}

function ConvertTo-PosixPath([string]$windowsPath) {
    Add-CygwinToPath
    $cygpath = Join-Path (Get-Config).CygwinRoot 'bin\cygpath.exe'
    $full = Resolve-LauncherPath $windowsPath
    if (Test-Path -LiteralPath $cygpath -PathType Leaf) {
        $oldEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $raw = @(& $cygpath -u $full 2>&1)
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $oldEap
        }
        if ($code -eq 0 -and $raw.Count -gt 0) { return ([string]$raw[0]).Trim() }
        $detail = @($raw | Where-Object { $_ }) | Select-Object -First 1
        Write-Warn "cygpath 转换失败（退出码 $code）：$detail"
        Write-Warn '已使用内置路径转换继续执行。'
    }
    return ConvertTo-PosixPathFallback $full
}

function Invoke-BashCommand([string]$command, [hashtable]$ExtraEnv = @{}, [switch]$NoHome) {
    $cfg = Get-Config
    Add-CygwinToPath
    $bash = Join-Path $cfg.CygwinRoot 'bin\bash.exe'
    if (-not (Test-Path -LiteralPath $bash)) { throw '找不到 bash.exe，请先安装运行环境。' }

    $saved = @{}
    foreach ($key in $ExtraEnv.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
        [Environment]::SetEnvironmentVariable($key, [string]$ExtraEnv[$key], 'Process')
    }
    $savedHome = [Environment]::GetEnvironmentVariable('HOME', 'Process')
    # Windows PowerShell 5.1 通过 -c 向 bash.exe 传参时会剥离参数中的双引号与反斜杠，
    # 导致 reloadcmd/自定义命令里的 Windows 路径和引号损坏；改为写入临时脚本文件执行。
    $cmdDir = $cfg.AcmeHome
    if (-not (Test-Path -LiteralPath $cmdDir -PathType Container)) {
        New-Item -ItemType Directory -Path $cmdDir -Force | Out-Null
    }
    $cmdFile = Join-Path $cmdDir ('.acme-cmd-' + [guid]::NewGuid().ToString('N') + '.sh')
    [System.IO.File]::WriteAllText($cmdFile, $command + "`n", (New-Object System.Text.UTF8Encoding($false)))
    $code = 1
    try {
        if (-not $NoHome) {
            [Environment]::SetEnvironmentVariable('HOME', (ConvertTo-PosixPath $cfg.AcmeHome), 'Process')
        }
        Push-Location $script:Root
        try {
            $oldEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $bash --login $cmdFile | Out-Host
                $code = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $oldEap
            }
        } finally {
            Pop-Location
        }
    } finally {
        Remove-Item -LiteralPath $cmdFile -Force -ErrorAction SilentlyContinue
        foreach ($key in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process')
        }
        [Environment]::SetEnvironmentVariable('HOME', $savedHome, 'Process')
    }
    return $code
}

function Invoke-Acme([string]$arguments, [hashtable]$Env = @{}, [string]$FromPath = '') {
    $cfg = Get-Config
    if ($FromPath) {
        $scriptPath = $FromPath
    } else {
        $scriptPath = Join-Path $cfg.AcmeHome 'acme.sh'
    }
    if (Test-Path -LiteralPath $scriptPath -PathType Container) {
        throw "AcmeSource 指向的是目录而不是 acme.sh 文件：$scriptPath`n请把 AcmeSource 改为具体的 acme.sh 文件路径。"
    }
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) { throw "找不到 acme.sh 脚本文件：$scriptPath" }

    $homePath = ConvertTo-PosixPath $cfg.AcmeHome
    $sourceDir = ConvertTo-PosixPath (Split-Path -Parent (Resolve-LauncherPath $scriptPath))
    $prefix = Escape-ShArg (ConvertTo-PosixPath $scriptPath)
    $body = if ($arguments -match '(^|\s)--home(\s|$)') { "$prefix $arguments" } else { "$prefix $arguments --home $(Escape-ShArg $homePath)" }
    $cmd = "cd $(Escape-ShArg $sourceDir) && $body"
    $code = Invoke-BashCommand -command $cmd -ExtraEnv $Env
    if ($code -ne 0) { Write-Warn "acme.sh 退出码：$code" }
    return $code
}

function Ensure-SetupExe {
    $cfg = Get-Config
    if ($cfg.SetupExe -and (Test-Path -LiteralPath $cfg.SetupExe)) { return [string]$cfg.SetupExe }
    $existing = Get-SetupExePath
    if ($existing) {
        $cfg.SetupExe = $existing
        Save-Config
        return [string]$existing
    }
    $target = if ($cfg.SetupExe) { [string]$cfg.SetupExe } else { [string]$script:SetupExe }
    $dir = Split-Path -Parent $target
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Write-Info "正在下载 Cygwin 安装程序到：$target"
    Write-Info "下载地址：$($cfg.SetupUrl)"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -UseBasicParsing -Uri $cfg.SetupUrl -OutFile $target
    if (-not (Test-Path -LiteralPath $target)) { throw 'Cygwin 安装程序下载失败。' }
    $cfg.SetupExe = $target
    Save-Config
    Write-Ok 'Cygwin 安装程序已下载。'
    return $target
}

function Get-MissingCygwinTools([string]$root) {
    $missing = @()
    foreach ($tool in @('bash.exe', 'cygpath.exe', 'curl.exe', 'openssl.exe', 'socat.exe', 'xxd.exe', 'unzip.exe', 'git.exe')) {
        $candidates = @((Join-Path $root "bin\$tool"), (Join-Path $root "usr\bin\$tool"))
        if (-not ($candidates | Where-Object { Test-Path -LiteralPath $_ })) { $missing += $tool }
    }
    return $missing
}

function Assert-CygwinTools {
    $missing = @(Get-MissingCygwinTools (Get-Config).CygwinRoot)
    if ($missing.Count -gt 0) { throw "Cygwin 缺少必要工具：$($missing -join ', ')" }
}

function Install-Acme([switch]$NonInteractive, [bool]$WithTaskDefault = $true) {
    $cfg = Get-Config
    $source = Get-AcmeSourcePath
    if (-not $source) {
        if ($NonInteractive) { throw '找不到 acme.sh 脚本文件（AcmeSource），无法自动安装环境；请先用菜单 15 设置 AcmeSource 或菜单 13 下载 acme.sh。' }
        $source = Read-Host '未找到 acme.sh 脚本，请输入下载好的 acme.sh 文件完整路径（可直接拖入窗口）'
        $source = Resolve-LauncherPath $source
        if (Test-Path -LiteralPath $source -PathType Container) { throw "这是目录，不是 acme.sh 文件：$source" }
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "文件不存在：$source" }
        $cfg.AcmeSource = $source
        Save-Config
    }
    Write-Info "acme.sh 来源：$source"

    if ($NonInteractive) {
        $email = $cfg.Email
    } else {
        $email = Read-Host "ACME 账户邮箱（直接回车使用配置值：$($cfg.Email)）"
        if ([string]::IsNullOrWhiteSpace($email)) {
            $email = $cfg.Email
        } else {
            $cfg.Email = $email.Trim()
            Save-Config
        }
    }
    $withTask = if ($NonInteractive) { $WithTaskDefault } else { Read-YesNo '是否创建自动续期计划任务 acme.sh.cron？' $WithTaskDefault }

    $argsText = '--install --noprofile'
    if (-not $withTask) { $argsText += ' --no-cron' }
    if ($email) { $argsText += " -m $(Escape-ShArg $email)" }

    Write-Info "正在安装 acme.sh 到 $($cfg.AcmeHome) ..."
    if ($withTask) { Write-Info '如果选择了计划任务，acme.sh 接下来会提示输入 Windows 账户密码。' }
    $code = Invoke-Acme -arguments $argsText -FromPath $source
    if ($code -ne 0) { throw "acme.sh 安装失败，退出码：$code" }
    Write-Ok 'acme.sh 安装完成。'
}

function Invoke-CygwinSetup([string]$setup, [string]$root, [string]$mirror, [string]$packages, [string[]]$extraArgs) {
    $oldEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $setup @extraArgs -R $root -s $mirror -P $packages 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEap
    }
    return [pscustomobject]@{ Code = $exitCode; Output = ([string]$output) }
}

function Show-SetupOutputTail([string]$output) {
    if (-not $output) { return }
    $lines = @($output -split "`n" | Where-Object { $_.Trim() })
    if ($lines.Count -gt 25) { $lines = @($lines | Select-Object -Last 25) }
    foreach ($line in $lines) { Write-Info "  setup: $($line.TrimEnd())" }
}

function Install-Cygwin([switch]$UseConfigPackages, [switch]$NonInteractive) {
    $cfg = Get-Config
    Assert-NoSpaces $cfg.CygwinRoot
    $found = Find-CygwinRoot
    if ($found -and $found -ne $cfg.CygwinRoot) {
        Write-Info "检测到已安装的 Cygwin：$found"
        if ($NonInteractive -or (Read-YesNo '是否直接使用它？' $true)) {
            $cfg.CygwinRoot = $found
            $cfg.CygwinManaged = '0'
            Save-Config
        }
    }
    if (Test-CygwinUsable $cfg.CygwinRoot) {
        Write-Ok "Cygwin 已就绪：$($cfg.CygwinRoot)"
        return
    }
    $setup = Ensure-SetupExe
    $packages = if ($UseConfigPackages) { $cfg.Packages } else { Read-WithDefault 'Cygwin 包列表（逗号分隔，回车=默认）' $cfg.Packages }
    $cfg.Packages = $packages
    Save-Config
    Write-Info "正在安装 Cygwin 运行环境：$($cfg.CygwinRoot)"
    $attempts = @(
        @('-qgnNdO', '--no-admin'),
        @('-q', '--no-admin', '--no-version-check')
    )
    foreach ($extra in $attempts) {
        Write-Info "运行 Cygwin 安装程序（参数：$($extra -join ' ')）..."
        $result = Invoke-CygwinSetup $setup $cfg.CygwinRoot $cfg.Mirror $packages $extra
        if ($result.Code -ne 0) { Write-Err "Cygwin 安装程序退出码：$($result.Code)" }
        Show-SetupOutputTail $result.Output
        if (Test-CygwinUsable $cfg.CygwinRoot) { break }
    }
    if (-not (Test-CygwinUsable $cfg.CygwinRoot)) {
        $log = Join-Path $cfg.CygwinRoot 'var\log\setup.log.full'
        throw "Cygwin 安装后仍未找到 bash.exe / cygpath.exe。安装目录：$($cfg.CygwinRoot)`n请查看安装日志：$log`n常见原因：镜像不可达、杀毒软件拦截解压、磁盘空间不足，或目标目录不可写。可换国内镜像后重试，或手动安装 Cygwin 并在菜单 15 指定 CygwinRoot。"
    }
    Assert-CygwinTools
    Write-Ok 'Cygwin 运行环境已就绪。'
}

function Select-EnvironmentSource {
    Write-Title '安装环境 - 选择参数来源'
    Write-Host ' 1) 使用默认配置（.acme-env\config.json）'
    Write-Host ' 2) 读取任务配置文件的 environment 段'
    Write-Host ' 3) 手动输入关键路径'
    $choice = Read-Host '请选择 [1]'
    switch ($choice) {
        '2' {
            $p = Read-WithDefault '请输入任务配置文件路径' (Get-TaskConfigPath)
            $obj = Read-TaskConfigObject $p
            Apply-EnvironmentOverridesFromObject $obj
            if (-not (Get-TaskBool $obj.persist_environment)) {
                if (Read-YesNo '是否把读取到的环境参数写回 .acme-env\config.json，供以后运行使用？' $true) {
                    Save-Config
                    Write-Ok '参数已写回配置文件。'
                }
            }
        }
        '3' {
            $cfg = Get-Config
            $cfg.CygwinRoot  = Resolve-LauncherPath (Read-WithDefault 'Cygwin 安装目录' $cfg.CygwinRoot)
            $cfg.SetupExe    = Resolve-LauncherPath (Read-WithDefault 'Cygwin setup 程序路径（已下载文件或下载目标）' $cfg.SetupExe)
            $cfg.AcmeSource  = Resolve-LauncherPath (Read-WithDefault 'acme.sh 脚本文件路径' $cfg.AcmeSource)
            $cfg.AcmeHome    = Resolve-LauncherPath (Read-WithDefault 'acme.sh 工作目录（不能含空格）' $cfg.AcmeHome)
            $cfg.Packages    = Read-WithDefault 'Cygwin 包列表' $cfg.Packages
            $cfg.Email       = Read-WithDefault '默认 ACME 邮箱' $cfg.Email
            if (Read-YesNo '是否保存这些参数到 .acme-env\config.json？' $true) {
                Save-Config
                Write-Ok '参数已写回配置文件。'
            }
        }
        default { Write-Info '使用默认配置。' }
    }
}

function Install-Environment([switch]$SkipSourceSelection) {
    if (-not $SkipSourceSelection) { Select-EnvironmentSource }
    $cfg = Get-Config
    Assert-NoSpaces $cfg.AcmeHome
    Install-Cygwin
    Install-Acme
}

function Sync-AcmeFiles([string]$sourceScript = '') {
    $cfg = Get-Config
    if (-not $sourceScript) { $sourceScript = Get-AcmeSourcePath }
    if (-not $sourceScript) { throw '找不到可用于同步的 acme.sh 源文件。' }
    $sourceDir = Split-Path -Parent $sourceScript

    if (-not (Test-Path -LiteralPath $cfg.AcmeHome)) { New-Item -ItemType Directory -Path $cfg.AcmeHome -Force | Out-Null }
    Copy-Item -LiteralPath $sourceScript -Destination (Join-Path $cfg.AcmeHome 'acme.sh') -Force
    $completion = Join-Path $sourceDir 'acme.sh.completion'
    if (Test-Path -LiteralPath $completion) {
        Copy-Item -LiteralPath $completion -Destination (Join-Path $cfg.AcmeHome 'acme.sh.completion') -Force
    }
    foreach ($folder in @('dnsapi', 'deploy', 'notify')) {
        $folderSource = Join-Path $sourceDir $folder
        if (Test-Path -LiteralPath $folderSource) {
            $targetDir = Join-Path $cfg.AcmeHome $folder
            if (-not (Test-Path -LiteralPath $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
            Copy-Item -Path (Join-Path $folderSource '*') -Destination $targetDir -Recurse -Force
        }
    }
    Write-Ok "已从 $sourceScript 同步 acme.sh（及同目录下的 dnsapi / deploy / notify，如果存在）。"
}

function Update-Environment([switch]$UseConfigPackages) {
    $cfg = Get-Config
    $setup = Ensure-SetupExe
    $packages = if ($UseConfigPackages) { $cfg.Packages } else { Read-WithDefault 'Cygwin 包列表（逗号分隔，回车=配置值）' $cfg.Packages }
    $cfg.Packages = $packages
    Save-Config
    Write-Info '正在升级 Cygwin 软件包...'
    $result = Invoke-CygwinSetup $setup $cfg.CygwinRoot $cfg.Mirror $packages @('-qgnNdO', '--no-admin')
    if ($result.Code -ne 0) { Write-Err "Cygwin 更新程序退出码：$($result.Code)" }
    Show-SetupOutputTail $result.Output
    Assert-CygwinTools
    Write-Ok 'Cygwin 软件包已更新。'
    $source = Get-AcmeSourcePath
    if ($source -and (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)) {
        Sync-AcmeFiles $source
    } else {
        Write-Warn '未找到可同步的 acme.sh 来源或尚未安装，已跳过源码同步。'
    }
}

function Uninstall-Environment {
    $cfg = Get-Config
    if (Read-YesNo "删除自动续期计划任务 $($script:TaskName)？" $true) {
        & schtasks.exe /delete /f /tn $script:TaskName 2>$null | Out-Null
        Write-Ok '已尝试删除自动续期计划任务。'
    }
    if (Test-Path -LiteralPath $cfg.CygwinRoot) {
        $managed = ($cfg.CygwinManaged -ne '0')
        if (-not $managed) { Write-Warn "该 Cygwin 目录可能是您手动安装的，默认不会被删除：$($cfg.CygwinRoot)" }
        if (Read-YesNo "删除 Cygwin 目录 $($cfg.CygwinRoot)？" $managed) {
            Remove-Item -LiteralPath $cfg.CygwinRoot -Recurse -Force
            Write-Ok 'Cygwin 目录已删除。'
        }
    }
    if (Test-Path -LiteralPath $cfg.AcmeHome) {
        if (Read-YesNo "同时删除证书与配置目录 $($cfg.AcmeHome)？此操作不可恢复！" $false) {
            Remove-Item -LiteralPath $cfg.AcmeHome -Recurse -Force
            Write-Ok '证书与配置目录已删除。'
        } else {
            Write-Info '已保留证书与配置目录。'
        }
    }
}

function Reinstall-Environment {
    Uninstall-Environment
    Install-Environment
}

function Require-Environment {
    $cfg = Get-Config
    if (-not (Test-CygwinUsable $cfg.CygwinRoot)) {
        $found = Find-CygwinRoot
        if ($found) {
            Write-Info "检测到已安装的 Cygwin：$found，已自动采用。"
            $cfg.CygwinRoot = $found
            $cfg.CygwinManaged = '0'
            Save-Config
        } else {
            Write-Warn '尚未安装 Cygwin 运行环境。'
            if (Read-YesNo '是否现在安装？' $true) { Install-Environment -SkipSourceSelection } else { throw '操作已取消。' }
        }
    }
    $cfg = Get-Config
    if (-not (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)) {
        $source = Get-AcmeSourcePath
        Write-Warn "acme.sh 尚未安装到工作目录：$($cfg.AcmeHome)"
        if ($source) { Write-Info "检测到 acme.sh 源文件：$source，将自动安装到工作目录。" }
        Install-Acme
        $cfg = Get-Config
        if (-not (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)) {
            throw "acme.sh 安装未完成，工作目录中仍没有 acme.sh：$($cfg.AcmeHome)"
        }
        Write-Ok 'acme.sh 已自动安装到工作目录。'
    }
}

function Test-ScheduledTaskExists {
    try {
        & schtasks.exe /query /tn $script:TaskName 2>$null | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch { return $false }
}

function Install-CronTask {
    $cfg = Get-Config
    if (-not (Test-CygwinUsable $cfg.CygwinRoot) -or
        -not (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)) {
        Write-Warn '运行环境尚未就绪（缺少 Cygwin 或 acme.sh），请先执行菜单 1 安装环境。'
        return
    }
    if (Test-ScheduledTaskExists) {
        if (-not (Read-YesNo "计划任务 $($script:TaskName) 已存在，是否删除并重新创建？" $false)) {
            Write-Info '已取消创建。'
            return
        }
        Uninstall-CronTask -SkipConfirm
    }
    $crontab = Join-Path $cfg.CygwinRoot 'bin\crontab.exe'
    if (Test-Path -LiteralPath $crontab) {
        Write-Warn "检测到 Cygwin 自带 crontab：acme.sh --install 会优先写 crontab 而不创建 Windows 计划任务。本菜单改为直接注册 Windows 计划任务 $($script:TaskName)。"
    }
    $myname = (& whoami).Trim()
    if (-not $myname) { throw '无法获取当前 Windows 用户名。' }
    $secure = Read-Host "请输入当前 Windows 账户 $myname 的密码" -AsSecureString
    $password = [System.Runtime.InteropServices.Marshal]::PtrToStringUni(
        [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))
    try {
        # 使用无空格路径的 .cmd 包装器调用 bash，避免 schtasks /TR 的复杂引号转义
        $winBash = Join-Path $cfg.CygwinRoot 'bin\bash.exe'
        $posixHome = ConvertTo-PosixPath $cfg.AcmeHome
        $posixAcme = ConvertTo-PosixPath (Join-Path $cfg.AcmeHome 'acme.sh')
        $cronCmd = "'" + $posixAcme + "' --cron --home '" + $posixHome + "'"
        $wrapper = Join-Path $cfg.AcmeHome 'acme-cron.cmd'
        $bat = '@echo off' + "`r`n" + '"' + $winBash + '" --login -c "' + $cronCmd + '"'
        [System.IO.File]::WriteAllText($wrapper, $bat + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $st = '00:{0:00}' -f (Get-Date).Minute
        Write-Info "正在创建计划任务 $($script:TaskName)（每天 $st 执行自动续期，无需登录）..."
        $oldEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & schtasks.exe /create /SC DAILY /TN $script:TaskName /F /ST $st /RU $myname /RP $password /TR $wrapper 2>&1 | Out-Host
        } finally {
            $ErrorActionPreference = $oldEap
        }
        if (Test-ScheduledTaskExists) { Write-Ok "计划任务 $($script:TaskName) 已创建（每天 $st 运行）。" }
        else { Write-Err "计划任务 $($script:TaskName) 创建失败，请检查上方 schtasks 输出、账户密码及当前权限。" }
    } finally {
        $password = $null
    }
}

function Uninstall-CronTask([switch]$SkipConfirm) {
    if (-not (Test-ScheduledTaskExists)) {
        Write-Warn "计划任务 $($script:TaskName) 不存在，无需删除。"
        return
    }
    if (-not $SkipConfirm -and -not (Read-YesNo "确定删除自动续期计划任务 $($script:TaskName)？删除后证书将不会再自动续期。" $true)) {
        Write-Info '已取消删除。'
        return
    }
    & schtasks.exe /delete /f /tn $script:TaskName 2>$null | Out-Null
    if (Test-ScheduledTaskExists) { Write-Err "删除计划任务 $($script:TaskName) 失败，请检查当前权限。" }
    else { Write-Ok "已删除计划任务 $($script:TaskName)。" }
}

function Read-DnsEnv {
    $values = @{}
    Write-Info '请输入 DNS API 环境变量，每行一个，格式 NAME=value，空行结束：'
    while ($true) {
        $line = Read-Host '> '
        if ([string]::IsNullOrWhiteSpace($line)) { break }
        if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $values[$Matches[1]] = $Matches[2].Trim()
        } else {
            Write-Warn "格式不正确，已忽略：$line"
        }
    }
    return $values
}

function Read-KeyTypeArgument {
    $choice = Read-Host '密钥类型：1=默认 2=ECC 3=ML-DSA [1]'
    switch ($choice) {
        '2' { return '--ecc' }
        '3' { return '--mldsa' }
        default { return '' }
    }
}

function List-Certificates {
    Require-Environment
    $domain = Read-Host '输入域名查看详细配置（直接回车=列出全部证书）'
    if ([string]::IsNullOrWhiteSpace($domain)) {
        Invoke-Acme '--list' | Out-Null
    } else {
        Assert-AcmeCertDomain $domain.Trim()
        Invoke-Acme "--info -d $(Escape-ShArg $domain.Trim())" | Out-Null
    }
}

function Issue-Certificate {
    Require-Environment
    $raw = Read-Host '请输入域名（第一个为主域名，多个用空格分隔，支持 *.example.com）'
    $domains = @($raw -split '\s+' | Where-Object { $_ })
    if ($domains.Count -eq 0) { throw '至少需要输入一个域名。' }

    $argsText = '--issue'
    foreach ($domain in $domains) { $argsText += " -d $(Escape-ShArg $domain)" }

    Write-Host ''
    Write-Host '验证方式：' -ForegroundColor Cyan
    Write-Host ' 1) 网站根目录 webroot（默认）'
    Write-Host ' 2) 独立服务 standalone（需占用 80 端口）'
    Write-Host ' 3) TLS-ALPN alpn（需占用 443 端口）'
    Write-Host ' 4) 手动 DNS（按提示添加 TXT 记录）'
    Write-Host ' 5) DNS API 自动验证（如 dns_cf）'
    Write-Host ' 6) Apache'
    Write-Host ' 7) Nginx'
    $method = Read-Host '请选择 [1]'
    $dnsEnv = @{}
    switch ($method) {
        '2' { $argsText += ' --standalone' }
        '3' { $argsText += ' --alpn' }
        '4' { $argsText += ' --dns' }
        '5' {
            $provider = Read-Host 'DNS API 名称（例如 dns_cf、dns_ali）'
            if ([string]::IsNullOrWhiteSpace($provider)) { throw '未输入 DNS API 名称。' }
            $argsText += " --dns $(Escape-ShArg $provider.Trim())"
            $dnsEnv = Read-DnsEnv
        }
        '6' { $argsText += ' --apache' }
        '7' { $argsText += ' --nginx' }
        default {
            $webroot = Read-Host '网站根目录（Windows 路径）'
            if ([string]::IsNullOrWhiteSpace($webroot)) { throw '未输入网站根目录。' }
            $argsText += " -w $(Escape-ShArg (ConvertTo-PosixPath $webroot.Trim()))"
        }
    }

    $keyLength = Read-Host '密钥长度（回车=默认，可填 2048 / 4096 / ec-384 / ec-512）'
    if ($keyLength) { $argsText += " --keylength $(Escape-ShArg (Resolve-KeyLength $keyLength))" }
    $server = Read-Host 'CA 服务器别名（回车=默认，如 letsencrypt / letsencrypt_test）'
    if ($server) { $argsText += " --server $(Escape-ShArg $server.Trim())" }
    $email = Read-Host 'ACME 邮箱（回车=使用已保存的邮箱）'
    if (-not $email) { $email = (Get-Config).Email }
    if (-not $email -and -not (Test-AcmeAccountEmailConfigured) -and (-not $server -or $server.Trim() -notmatch 'letsencrypt')) {
        Write-Warn 'ZeroSSL（默认 CA）要求 ACME 账户邮箱，否则注册账户会失败。'
        $email = Read-Host '请输入 ACME 邮箱（直接回车=继续，可能失败）'
    }
    if ($email) { $argsText += " -m $(Escape-ShArg $email.Trim())" }
    $days = Read-Host '提前续期天数（回车=默认）'
    if ($days) { $argsText += " --days $(Escape-ShArg $days.Trim())" }
    if (Read-YesNo '强制签发（忽略已有证书）？' $false) { $argsText += ' --force' }

    Invoke-Acme -arguments $argsText -Env $dnsEnv | Out-Null
}

function Renew-Certificates {
    Require-Environment
    $raw = Read-Host '要更新的域名（多个用空格分隔，直接回车=更新全部）'
    $argsText = if ([string]::IsNullOrWhiteSpace($raw)) { '--renew-all' } else { '--renew' }
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        foreach ($domain in ($raw -split '\s+' | Where-Object { $_ })) {
            $argsText += " -d $(Escape-ShArg $domain)"
        }
    }
    if (Read-YesNo '强制更新？' $false) { $argsText += ' --force' }
    $keyType = Read-KeyTypeArgument
    if ($keyType) { $argsText += " $keyType" }
    $server = Read-Host 'CA 服务器别名（回车=保持原设置）'
    if ($server) { $argsText += " --server $(Escape-ShArg $server.Trim())" }
    Invoke-Acme $argsText | Out-Null
}

function Install-CertToFiles {
    $cfgPath = Get-TaskConfigPath
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $raw = Read-TaskConfigObject $cfgPath
            $cfgTasks = if ($raw.PSObject.Properties.Name -contains 'tasks') { @($raw.tasks) } else { @($raw) }
            $certTasks = @($cfgTasks | Where-Object {
                (([string]$_.action).Trim().ToLowerInvariant() -eq 'install_cert') -and (Get-TaskEnabled $_)
            })
            if ($certTasks.Count -gt 0) {
                Write-Info "配置文件 $cfgPath 中有 $($certTasks.Count) 个启用的 install_cert 任务。"
                if (Read-YesNo '是否根据配置文件自动执行这些安装证书任务？' $true) {
                    Invoke-TaskConfig $cfgPath -OnlyAction 'install_cert'
                    return
                }
            }
        } catch {
            Write-Warn "读取配置文件失败：$($_.Exception.Message)，改用手动输入。"
        }
    }
    Require-Environment
    $domain = Read-Host '证书名（请用菜单 5 的 --list 输出中的主域名；ECC 证书请同时选 ECC 密钥类型）'
    if ([string]::IsNullOrWhiteSpace($domain)) { throw '未输入域名。' }
    Assert-AcmeCertDomain $domain.Trim()
    $argsText = "--install-cert -d $(Escape-ShArg $domain.Trim())"
    $keyType = Read-KeyTypeArgument
    if ($keyType) { $argsText += " $keyType" }

    $targets = @(
        @{ Prompt = '证书文件 fullchain（Windows 路径，可留空）'; Flag = '--fullchain-file' },
        @{ Prompt = '证书文件 cert（Windows 路径，可留空）'; Flag = '--cert-file' },
        @{ Prompt = '私钥文件 key（Windows 路径，可留空）'; Flag = '--key-file' },
        @{ Prompt = '中间证书 ca（Windows 路径，可留空）'; Flag = '--ca-file' }
    )
    foreach ($target in $targets) {
        $path = Read-Host $target.Prompt
        if (-not [string]::IsNullOrWhiteSpace($path)) {
            $argsText += " $($target.Flag) $(Escape-ShArg (ConvertTo-PosixPath $path.Trim()))"
        }
    }
    $reload = Read-Host '证书更新后执行的命令（可留空；重启服务需管理员权限，详见说明文档）'
    if ($reload) { $argsText += " --reloadcmd $(Escape-ShArg $reload.Trim())" }
    Invoke-Acme $argsText | Out-Null
}

function Export-Pfx {
    Require-Environment
    $domain = Read-Host '要导出 PFX 的域名'
    if ([string]::IsNullOrWhiteSpace($domain)) { throw '未输入域名。' }
    Assert-AcmeCertDomain $domain.Trim()
    $argsText = "--to-pkcs12 -d $(Escape-ShArg $domain.Trim())"
    $keyType = Read-KeyTypeArgument
    if ($keyType) { $argsText += " $keyType" }
    $password = Read-Host 'PFX 密码（回车=无密码）'
    if ($password) { $argsText += " --password $(Escape-ShArg $password)" }
    Invoke-Acme $argsText | Out-Null
}

function Remove-Certificate {
    Require-Environment
    $domain = Read-Host '要删除的域名'
    if ([string]::IsNullOrWhiteSpace($domain)) { throw '未输入域名。' }
    Assert-AcmeCertDomain $domain.Trim()
    $argsText = "--remove -d $(Escape-ShArg $domain.Trim())"
    $keyType = Read-KeyTypeArgument
    if ($keyType) { $argsText += " $keyType" }
    Invoke-Acme $argsText | Out-Null
}

function Revoke-Certificate {
    Require-Environment
    $domain = Read-Host '要撤销的域名'
    if ([string]::IsNullOrWhiteSpace($domain)) { throw '未输入域名。' }
    Assert-AcmeCertDomain $domain.Trim()
    Invoke-Acme "--revoke -d $(Escape-ShArg $domain.Trim())" | Out-Null
}

function Run-Cron {
    Require-Environment
    Invoke-Acme '--cron' | Out-Null
}

function Import-AcmeFromFile {
    $path = Read-Host '请输入下载好的 acme.sh 文件完整路径（可直接拖入窗口）'
    $path = Resolve-LauncherPath $path
    if (Test-Path -LiteralPath $path -PathType Container) { throw "这是目录，不是 acme.sh 文件：$path" }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "文件不存在：$path" }
    $cfg = Get-Config
    $cfg.AcmeSource = $path
    Save-Config
    Sync-AcmeFiles $path
}

function Download-AcmeFromGitHub {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tmp = Join-Path $script:EnvDir 'acme-download'
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $zip = Join-Path $tmp 'acme.sh.zip'
    Write-Info '正在从 GitHub 下载 acme.sh 最新版...'
    Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.zip' -OutFile $zip
    Expand-Archive -Path $zip -DestinationPath $tmp -Force
    $extracted = Get-ChildItem -LiteralPath $tmp -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'acme.sh') } | Select-Object -First 1
    if (-not $extracted) { throw '下载的包中没有找到 acme.sh 脚本。' }
    $source = Join-Path $extracted.FullName 'acme.sh'
    $cfg = Get-Config
    $cfg.AcmeSource = $source
    Save-Config
    Sync-AcmeFiles $source
}

function Update-AcmeMenu {
    while ($true) {
        Write-Title '更新 acme.sh'
        Write-Host ' 1) 在线升级（调用 acme.sh --upgrade）'
        Write-Host ' 2) 从本地文件导入（手动下载的 acme.sh）'
        Write-Host ' 3) 从 GitHub 下载最新版并导入'
        Write-Host ' 0) 返回主菜单'
        $choice = Read-Host '请选择'
        try {
            switch ($choice) {
                '1' {
                    Require-Environment
                    if (Read-YesNo '继续执行在线升级？' $true) { Invoke-Acme '--upgrade' | Out-Null }
                }
                '2' { Import-AcmeFromFile }
                '3' { Download-AcmeFromGitHub }
                '0' { return }
                default { Write-Warn "无效选择：$choice" }
            }
        } catch {
            Write-Err "操作失败：$($_.Exception.Message)"
        }
        if ($choice -ne '0') { [void](Read-Host '按回车返回更新菜单') }
    }
}

function Run-CustomCommand {
    Require-Environment
    Write-Info '参数将直接传给 acme.sh，脚本会自动附加 --home。'
    Write-Info '路径请使用 POSIX 形式（例如 /cygdrive/f/www），不要包含 --home。'
    $extra = Read-Host '请输入参数（例如 --renew-all --force --debug）'
    if ([string]::IsNullOrWhiteSpace($extra)) { throw '未输入参数。' }
    Invoke-Acme ($extra.Trim()) | Out-Null
}

function Edit-Settings {
    $cfg = Get-Config
    $cfg.Mirror     = Read-WithDefault 'Cygwin 镜像地址' $cfg.Mirror
    $cfg.SetupUrl   = Read-WithDefault 'Cygwin setup 下载地址' $cfg.SetupUrl
    $cfg.SetupExe   = Read-WithDefault 'Cygwin setup 程序路径（支持手动下载的文件）' $cfg.SetupExe
    $cfg.CygwinRoot = Read-WithDefault 'Cygwin 安装目录（支持手动安装）' $cfg.CygwinRoot
    $cfg.CygwinManaged = Read-WithDefault 'Cygwin 是否由本脚本管理（卸载时删除？1=是 0=否）' $cfg.CygwinManaged
    $cfg.AcmeHome   = Read-WithDefault 'acme.sh 工作目录（不能含空格）' $cfg.AcmeHome
    $cfg.AcmeSource = Read-WithDefault 'acme.sh 脚本来源路径（支持手动下载的文件）' $cfg.AcmeSource
    $cfg.Packages   = Read-WithDefault 'Cygwin 包列表（逗号分隔）' $cfg.Packages
    $cfg.TaskConfig = Read-WithDefault '默认任务配置文件路径' $cfg.TaskConfig
    $cfg.Email      = Read-WithDefault '默认 ACME 邮箱' $cfg.Email
    foreach ($name in @('SetupExe', 'CygwinRoot', 'AcmeHome', 'AcmeSource', 'TaskConfig')) {
        $cfg.$name = Resolve-LauncherPath $cfg.$name
    }
    Save-Config
    Write-Ok "配置已保存到 $($script:ConfigPath)"
}

function Show-EnvironmentInfo {
    try { Clear-Host } catch { Write-Host '' }
    Write-Title '运行环境信息与手动下载渠道'
    $cfg = Get-Config

    Write-Host '【当前配置】' -ForegroundColor Cyan
    Write-Host ' 说明：相对路径按脚本所在目录解析，支持 .\ 与 ~\ 前缀。'
    Write-Host " Cygwin 目录   : $($cfg.CygwinRoot)"
    Write-Host " Cygwin 状态   : $(if (Test-CygwinUsable $cfg.CygwinRoot) { '可用' } else { '未就绪' })"
    Write-Host " Cygwin 管理   : $($cfg.CygwinManaged) （1=卸载时删除，0=保留外部安装）"
    Write-Host " setup 程序    : $($cfg.SetupExe)"
    Write-Host " setup 状态    : $(if (Test-Path -LiteralPath $cfg.SetupExe) { '存在' } else { '不存在' })"
    Write-Host " acme.sh 来源  : $($cfg.AcmeSource)"
    Write-Host " 来源状态      : $(if (Test-Path -LiteralPath $cfg.AcmeSource) { '存在' } else { '不存在' })"
    Write-Host " 工作目录      : $($cfg.AcmeHome)"
    Write-Host " 已安装 acme.sh: $(if (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf) { '是' } else { '否' })"
    Write-Host " 包列表        : $($cfg.Packages)"
    Write-Host " Cygwin 镜像   : $($cfg.Mirror)"
    Write-Host " setup 地址    : $($cfg.SetupUrl)"
    Write-Host " 任务配置      : $($cfg.TaskConfig)"
    Write-Host " 默认邮箱      : $($cfg.Email)"

    Write-Host ''
    Write-Host '【工具检查】' -ForegroundColor Cyan
    if (Test-CygwinUsable $cfg.CygwinRoot) {
        foreach ($tool in @('bash.exe', 'cygpath.exe', 'curl.exe', 'openssl.exe', 'socat.exe', 'xxd.exe', 'unzip.exe', 'git.exe')) {
            $found = @((Join-Path $cfg.CygwinRoot "bin\$tool"), (Join-Path $cfg.CygwinRoot "usr\bin\$tool")) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            $color = if ($found) { 'Green' } else { 'Yellow' }
            $state = if ($found) { "OK  $found" } else { '缺失' }
            Write-Host ("  {0,-14} {1}" -f $tool, $state) -ForegroundColor $color
        }
    } else {
        Write-Warn 'Cygwin 尚未就绪，无法检查工具。'
    }
    $taskState = '未安装'
    try {
        & schtasks.exe /query /tn $script:TaskName 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $taskState = '已安装' }
    } catch { }
    Write-Host " 计划任务 $($script:TaskName): $taskState"

    Write-Host ''
    Write-Host '【Cygwin 手动下载渠道】' -ForegroundColor Cyan
    Write-Host ' 1) setup 程序（64 位） : https://www.cygwin.com/setup-x86_64.exe'
    Write-Host ' 2) setup 程序（32 位） : https://www.cygwin.com/setup-x86.exe'
    Write-Host ' 3) 安装说明页          : https://www.cygwin.com/install.html'
    Write-Host ' 4) 官方镜像列表        : https://cygwin.com/mirrors.html'
    Write-Host ' 5) 默认镜像            : https://mirrors.kernel.org/sourceware/cygwin/'
    Write-Host ' 6) 国内镜像（中科大）  : https://mirrors.ustc.edu.cn/cygwin/'
    Write-Host ' 7) 国内镜像（清华）    : https://mirrors.tuna.tsinghua.edu.cn/sourceware/cygwin/'
    Write-Host ' 8) 国内镜像（阿里云）  : https://mirrors.aliyun.com/cygwin/'
    Write-Host ' 9) 国内镜像（网易）    : https://mirrors.163.com/cygwin/'
    Write-Host '10) 国内镜像（华为云）  : https://mirrors.huaweicloud.com/cygwin/'
    Write-Host '11) 国内镜像（腾讯）    : https://mirrors.tencent.com/cygwin/'
    Write-Host '12) 国内镜像（上交）    : https://mirrors.sjtug.sjtu.edu.cn/cygwin/'
    Write-Host ' 手动安装后：菜单 15 把 CygwinRoot 指向安装目录（例如 C:\cygwin64），CygwinManaged 填 0 以免被卸载。'
    Write-Host ' 也可把下载的 setup-x86_64.exe 放到 .acme-env\ 目录，脚本会自动识别。'
    Write-Host ' 本脚本静默安装时带 --no-admin 参数，安装到当前用户目录，不需要管理员权限。'

    Write-Host ''
    Write-Host '【Cygwin 必需包说明】' -ForegroundColor Cyan
    foreach ($line in @(
        'bash             交互式 shell，用于执行 acme.sh',
        'curl / wget      HTTP 请求，与 ACME 服务器通信',
        'ca-certificates  HTTPS 证书信任链',
        'openssl          生成私钥、CSR，导出 PFX',
        'socat            独立验证 / ALPN 验证需要监听端口',
        'git              部分部署脚本与在线升级使用',
        'unzip / zip      解压与打包',
        'xxd              部分 DNS API 需要十六进制转换'
    )) { Write-Host "  $line" }

    Write-Host ''
    Write-Host '【acme.sh 手动下载渠道】' -ForegroundColor Cyan
    Write-Host ' 1) GitHub 仓库主页   : https://github.com/acmesh-official/acme.sh'
    Write-Host ' 2) 单文件脚本        : https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh'
    Write-Host ' 3) 完整源码 ZIP      : https://github.com/acmesh-official/acme.sh/archive/refs/heads/master.zip'
    Write-Host ' 4) Releases 页面     : https://github.com/acmesh-official/acme.sh/releases'
    Write-Host ' 下载后：菜单 15 把 AcmeSource 指向 acme.sh 文件；ZIP 需先解压，再指向解压目录中的 acme.sh。'
    Write-Host ' 也可在任务配置文件的 environment 段填写 AcmeSource / SetupExe / CygwinRoot / Packages。'
}

function Show-AcmeHelp {
    Require-Environment
    Invoke-Acme '--help' | Out-Null
}

function Add-CheckIssue([string]$level, [string]$name, [string]$detail, [string]$fix) {
    $script:CheckIssues += [pscustomobject]@{ Level = $level; Name = $name; Detail = $detail; Fix = $fix }
}

function Write-CheckLine([string]$level, [string]$name, [string]$detail) {
    $tag = '    '
    $color = 'Gray'
    if ($level -eq 'OK') { $tag = '[OK]'; $color = 'Green' }
    elseif ($level -eq 'WARN') { $tag = '[!] '; $color = 'Yellow' }
    elseif ($level -eq 'ERROR') { $tag = '[X] '; $color = 'Red' }
    Write-Host ("  {0} {1,-22} {2}" -f $tag, $name, $detail) -ForegroundColor $color
}

function Get-AcmeVersionFromFile([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    $line = Get-Content -LiteralPath $path -TotalCount 20 | Where-Object { $_ -match '^VER=' } | Select-Object -First 1
    if ($line) { return ($line -replace '^VER=', '').Trim() }
    return ''
}

function Show-EnvironmentCheck([switch]$NoClear) {
    if (-not $NoClear) { try { Clear-Host } catch { Write-Host '' } }
    Write-Title '运行环境预检（不修改配置或安装软件，仅做一次目录可写探测）'
    $script:CheckIssues = @()
    $cfg = Get-Config

    Write-Host '【基础检查】' -ForegroundColor Cyan
    if ($PSVersionTable.PSVersion.Major -ge 5) {
        Write-CheckLine 'OK' 'PowerShell' "版本 $($PSVersionTable.PSVersion)"
    } else {
        Write-CheckLine 'ERROR' 'PowerShell' "版本过低：$($PSVersionTable.PSVersion)"
        Add-CheckIssue 'ERROR' 'PowerShell 版本过低' '需要 Windows PowerShell 5.0 或更高版本' '升级 PowerShell，或直接使用 Windows 10/11 自带的 powershell.exe'
    }
    foreach ($file in @('acme-win.bat', 'acme-win.ps1', 'acme-tasks.example.json', 'acme-win-guide.html')) {
        $full = Join-Path $script:Root $file
        if (Test-Path -LiteralPath $full) { Write-CheckLine 'OK' "文件 $file" '存在' }
        else {
            Write-CheckLine 'ERROR' "文件 $file" '缺失'
            Add-CheckIssue 'ERROR' "缺少文件 $file" '启动器文件不完整' '从完整发布包重新复制该文件到脚本目录'
        }
    }
    foreach ($entry in @(
        @{ Name = '脚本目录'; Path = $script:Root; Level = 'WARN' },
        @{ Name = 'CygwinRoot'; Path = $cfg.CygwinRoot; Level = 'ERROR' },
        @{ Name = 'AcmeHome'; Path = $cfg.AcmeHome; Level = 'ERROR' }
    )) {
        if ([string]$entry.Path -match '\s') {
            Write-CheckLine $entry.Level $entry.Name "路径含空格：$($entry.Path)"
            Add-CheckIssue $entry.Level "$($entry.Name) 含空格" $entry.Path '移到不含空格的路径；若脚本目录含空格，菜单 15 中把 AcmeHome、CygwinRoot 改到不含空格的位置'
        } else {
            Write-CheckLine 'OK' $entry.Name '路径无空格'
        }
    }
    $probeDir = if (Test-Path -LiteralPath $cfg.AcmeHome -PathType Container) { $cfg.AcmeHome } else { Split-Path -Parent $cfg.AcmeHome }
    if ($probeDir -and (Test-Path -LiteralPath $probeDir -PathType Container)) {
        $probe = Join-Path $probeDir ('.acme-write-test-' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [System.IO.File]::WriteAllText($probe, 'test')
            Remove-Item -LiteralPath $probe -Force
            Write-CheckLine 'OK' '工作目录可写' $probeDir
        } catch {
            Write-CheckLine 'ERROR' '工作目录可写' "不可写：$probeDir"
            Add-CheckIssue 'ERROR' '工作目录不可写' $_.Exception.Message '改用当前用户有写权限的目录（如 D:\acme\.acme-home），不要放在 Program Files 或只读盘；检查磁盘空间与杀毒软件锁定'
        }
    }
    if (Test-Path -LiteralPath $script:ConfigPath) {
        try {
            Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null
            Write-CheckLine 'OK' '环境配置文件' 'JSON 可解析'
        } catch {
            Write-CheckLine 'ERROR' '环境配置文件' 'JSON 解析失败'
            Add-CheckIssue 'ERROR' 'config.json 解析失败' $_.Exception.Message '用记事本检查逗号、引号和反斜杠转义；必要时删除该文件让脚本重建默认配置'
        }
    } else {
        Write-CheckLine 'WARN' '环境配置文件' '不存在，使用内置默认值'
        Add-CheckIssue 'WARN' '环境配置文件不存在' '尚未生成 .acme-env\config.json' '执行菜单 15 保存一次设置即可生成'
    }

    Write-Host ''
    Write-Host '【Cygwin 运行环境】' -ForegroundColor Cyan
    $cygOk = Test-CygwinUsable $cfg.CygwinRoot
    if ($cygOk) {
        Write-CheckLine 'OK' 'Cygwin 主目录' $cfg.CygwinRoot
    } else {
        $found = Find-CygwinRoot
        if ($found) {
            Write-CheckLine 'WARN' 'Cygwin 主目录' "配置的目录不可用，但检测到 $found"
            Add-CheckIssue 'WARN' 'CygwinRoot 指向错误' "检测到可用目录：$found" '菜单 15 把 CygwinRoot 改为检测到的目录，并把 CygwinManaged 设为 0'
        } else {
            Write-CheckLine 'ERROR' 'Cygwin 主目录' "缺少 bash.exe / cygpath.exe：$($cfg.CygwinRoot)"
            Add-CheckIssue 'ERROR' 'Cygwin 未安装或路径错误' $cfg.CygwinRoot '执行菜单 1 安装环境；或手动安装 Cygwin 后用菜单 15 指向安装目录'
        }
    }
    if ($cygOk) {
        $missingTools = @()
        foreach ($tool in @('bash.exe', 'cygpath.exe', 'curl.exe', 'openssl.exe', 'socat.exe', 'xxd.exe', 'unzip.exe', 'git.exe')) {
            $foundTool = @((Join-Path $cfg.CygwinRoot "bin\$tool"), (Join-Path $cfg.CygwinRoot "usr\bin\$tool")) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            if ($foundTool) { Write-CheckLine 'OK' "工具 $tool" ([string]$foundTool) }
            else {
                Write-CheckLine 'ERROR' "工具 $tool" '缺失'
                $missingTools += $tool
            }
        }
        if ($missingTools.Count -gt 0) {
            Add-CheckIssue 'ERROR' 'Cygwin 缺少必要工具' ($missingTools -join ', ') '执行菜单 2 更新环境，并在提示包列表时补全 bash,curl,ca-certificates,openssl,socat,unzip,zip,git,xxd,wget'
        }
    } else {
        Write-CheckLine 'WARN' '工具检查' 'Cygwin 未就绪，跳过'
    }
    $setup = Get-SetupExePath
    if ($setup) { Write-CheckLine 'OK' 'Cygwin setup 程序' $setup }
    else {
        Write-CheckLine 'WARN' 'Cygwin setup 程序' '未找到，安装时会自动下载'
        Add-CheckIssue 'WARN' '未找到 setup 程序' '自动安装时会从 SetupUrl 下载' '如需手动下载，放到 .acme-env\ 目录或用菜单 15 设置 SetupExe'
    }
    $neededPackages = @('bash', 'curl', 'ca-certificates', 'openssl', 'socat', 'unzip', 'zip', 'git', 'xxd', 'wget')
    $missingPackages = @($neededPackages | Where-Object { $cfg.Packages -notmatch "(^|,)\s*$_\s*(,|$)" })
    if ($missingPackages.Count -eq 0) { Write-CheckLine 'OK' 'Cygwin 包列表' '包含全部必需包' }
    else {
        Write-CheckLine 'ERROR' 'Cygwin 包列表' "缺少：$($missingPackages -join ', ')"
        Add-CheckIssue 'ERROR' '包列表不完整' ($missingPackages -join ', ') '菜单 15 修改 Packages，补上缺失包；再执行菜单 2 更新环境'
    }
    if ($cfg.Mirror -notmatch '/$') {
        Write-CheckLine 'WARN' 'Cygwin 镜像' '地址未以 / 结尾'
        Add-CheckIssue 'WARN' '镜像地址格式' $cfg.Mirror '在菜单 15 中把 Mirror 改为以 / 结尾，例如 https://mirrors.aliyun.com/cygwin/'
    } else {
        Write-CheckLine 'OK' 'Cygwin 镜像' $cfg.Mirror
    }
    if ($cfg.CygwinManaged -in @('0', '1')) { Write-CheckLine 'OK' 'CygwinManaged' $cfg.CygwinManaged }
    else {
        Write-CheckLine 'WARN' 'CygwinManaged' "值无效：$($cfg.CygwinManaged)"
        Add-CheckIssue 'WARN' 'CygwinManaged 值无效' '只接受 1 或 0' '菜单 15 改为 1（本脚本管理）或 0（外部安装，卸载时保留）'
    }

    Write-Host ''
    Write-Host '【acme.sh 与证书目录】' -ForegroundColor Cyan
    $source = Get-AcmeSourcePath
    if ($source) {
        $ver = Get-AcmeVersionFromFile $source
        Write-CheckLine 'OK' 'acme.sh 来源' "$source  VER=$ver"
    } else {
        Write-CheckLine 'ERROR' 'acme.sh 来源' '未找到可用的 acme.sh 脚本'
        Add-CheckIssue 'ERROR' '找不到 acme.sh 源文件' $cfg.AcmeSource '手动下载 acme.sh 后，用菜单 15 设置 AcmeSource，或在手动菜单选 13 更新 acme.sh'
    }
    $installed = Join-Path $cfg.AcmeHome 'acme.sh'
    if (Test-Path -LiteralPath $installed -PathType Leaf) {
        $installedVer = Get-AcmeVersionFromFile $installed
        Write-CheckLine 'OK' 'acme.sh 已安装' "VER=$installedVer  目录=$($cfg.AcmeHome)"
        if ($source -and $ver -and $installedVer -and $ver -ne $installedVer) {
            Add-CheckIssue 'WARN' '已安装版本与来源版本不同' "来源 VER=$ver，已安装 VER=$installedVer" '执行菜单 2 更新环境，或菜单 13 从本地文件/在线更新 acme.sh'
        }
    } else {
        Write-CheckLine 'WARN' 'acme.sh 已安装' '尚未安装到工作目录'
        Add-CheckIssue 'WARN' 'acme.sh 尚未安装' $cfg.AcmeHome '执行菜单 1 安装环境'
    }

    Write-Host ''
    Write-Host '【任务与计划任务】' -ForegroundColor Cyan
    $taskConfig = Get-TaskConfigPath
    if (Test-Path -LiteralPath $taskConfig) {
        try {
            $parsed = Get-Content -LiteralPath $taskConfig -Raw -Encoding UTF8 | ConvertFrom-Json
            $count = if ($parsed.PSObject.Properties.Name -contains 'tasks') { @($parsed.tasks).Count } else { 1 }
            Write-CheckLine 'OK' '任务配置文件' "$taskConfig（$count 个任务）"
        } catch {
            Write-CheckLine 'ERROR' '任务配置文件' 'JSON 解析失败'
            Add-CheckIssue 'ERROR' '任务配置 JSON 解析失败' $_.Exception.Message '用记事本检查逗号、引号与反斜杠转义；可先用菜单 3 重新生成模板'
        }
    } else {
        Write-CheckLine 'WARN' '任务配置文件' '不存在，配置文件模式需先生成'
        Add-CheckIssue 'WARN' '任务配置文件不存在' $taskConfig '在配置文件菜单选择 3 生成示例配置文件'
    }
    $taskState = '无法查询'
    try {
        & schtasks.exe /query /tn $script:TaskName 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $taskState = '已安装' } else { $taskState = '未安装' }
    } catch { }
    if ($taskState -eq '已安装') { Write-CheckLine 'OK' '自动续期任务' "$($script:TaskName) 已安装" }
    else {
        Write-CheckLine 'WARN' '自动续期任务' "$taskState：$($script:TaskName)"
        Add-CheckIssue 'WARN' '自动续期任务未安装' '证书不会自动续期' '菜单 20 单独创建自动续期计划任务（或菜单 1 安装环境时选择创建）；也可菜单 11 手动执行续期'
    }

    $errors = @($script:CheckIssues | Where-Object { $_.Level -eq 'ERROR' }).Count
    $warns = @($script:CheckIssues | Where-Object { $_.Level -eq 'WARN' }).Count
    Write-Title "预检完成：错误 $errors 项，警告 $warns 项"
    if ($errors -eq 0 -and $warns -eq 0) {
        Write-Ok '运行环境完全就绪。'
        return
    }
    Write-Host '【修复建议】' -ForegroundColor Cyan
    $i = 0
    foreach ($issue in $script:CheckIssues) {
        $i++
        Write-Host (" {0}. [{1}] {2}" -f $i, $issue.Level, $issue.Name) -ForegroundColor $(if ($issue.Level -eq 'ERROR') { 'Red' } else { 'Yellow' })
        Write-Host "    问题：$($issue.Detail)"
        Write-Host "    处理：$($issue.Fix)"
    }
}

function Show-Guide {
    $guide = Join-Path $script:Root 'acme-win-guide.html'
    if (-not (Test-Path -LiteralPath $guide)) { throw "说明文档不存在：$guide" }
    Invoke-Item -LiteralPath $guide
}

function Get-TaskConfigPath {
    return [string](Get-Config).TaskConfig
}

function Read-TaskConfigObject([string]$path) {
    $path = Resolve-LauncherPath $path
    if (-not (Test-Path -LiteralPath $path)) { throw "配置文件不存在：$path" }
    return Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Set-TaskConfigPath([string]$path) {
    $path = Resolve-LauncherPath $path
    if (-not $path) { throw '未输入配置文件路径。' }
    $cfg = Get-Config
    $cfg.TaskConfig = $path
    Save-Config
    Write-Ok "默认任务配置文件：$path"
}

function Get-TaskBool([object]$value) {
    if ($null -eq $value) { return $false }
    if ($value -is [bool]) { return $value }
    return (([string]$value).Trim().ToLowerInvariant() -in @('1', 'true', 'yes', 'y', 'on'))
}

function Get-TaskEnabled([object]$task) {
    if ($task.PSObject.Properties.Name -notcontains 'enabled') { return $true }
    return Get-TaskBool $task.enabled
}

function ConvertTo-DomainList([object]$value) {
    if ($null -eq $value) { return @() }
    if ($value -is [array]) { return @($value | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
    return @((([string]$value) -replace ',', ' ') -split '\s+' | Where-Object { $_ })
}

function Get-TaskEnv([object]$task) {
    $result = @{}
    foreach ($obj in @($task.env, $task.dns_env)) {
        if ($null -eq $obj) { continue }
        if ($obj -is [string]) {
            throw 'env / dns_env 必须写成对象，例如 "dns_env": { "CF_Key": "...", "CF_Email": "..." }，不能是字符串。'
        }
        foreach ($prop in $obj.PSObject.Properties) {
            if ($prop.Name -match '^[A-Za-z_][A-Za-z0-9_]*$') { $result[$prop.Name] = [string]$prop.Value }
            else { Write-Warn "忽略无效环境变量名：$($prop.Name)" }
        }
    }
    return $result
}

function Apply-EnvironmentOverridesFromObject([object]$root) {
    if ($null -eq $root) { return }
    $cfg = Get-Config
    $applied = @()
    foreach ($source in @($root, $root.environment)) {
        if ($null -eq $source) { continue }
        foreach ($name in @('Mirror', 'SetupUrl', 'SetupExe', 'CygwinRoot', 'CygwinManaged', 'AcmeHome', 'AcmeSource', 'Packages', 'Email')) {
            if ($source.PSObject.Properties.Name -notcontains $name) { continue }
            $value = $source.$name
            if ($null -eq $value) { continue }
            if ($value -is [bool]) { $text = if ($value) { '1' } else { '0' } }
            else { $text = [string]$value }
            if ([string]::IsNullOrWhiteSpace($text)) { continue }
            if ($name -in @('AcmeSource', 'SetupExe', 'CygwinRoot', 'AcmeHome')) { $text = Resolve-LauncherPath $text }
            if (-not $text) { continue }
            $cfg.$name = $text
            $applied += "  $name = $text"
        }
    }
    if ($applied.Count -eq 0) { return }
    Write-Info '已从配置文件载入环境参数：'
    $applied | ForEach-Object { Write-Info $_ }
    if (Get-TaskBool $root.persist_environment) {
        Save-Config
        Write-Ok '环境参数已写回 .acme-env\config.json'
    } else {
        Write-Info '这些参数仅对本次运行生效；需要持久化请设置 persist_environment=true。'
    }
}

function Get-TaskKeyType([object]$task) {
    switch (([string]$task.key_type).Trim().ToLowerInvariant()) {
        'ecc' { return '--ecc' }
        'mldsa' { return '--mldsa' }
        default { return '' }
    }
}

function Build-AcmeArgsFromTask([object]$task) {
    $action = ([string]$task.action).Trim().ToLowerInvariant()
    if (-not $action) { throw '任务缺少 action 字段。' }
    $domains = @(ConvertTo-DomainList $task.domains)
    $domain = if ($task.domain) { [string]$task.domain } elseif ($domains.Count -gt 0) { $domains[0] } else { '' }
    $sb = New-Object System.Text.StringBuilder

    switch ($action) {
        'issue' {
            if ($domains.Count -eq 0) { throw 'issue 任务需要 domains 字段。' }
            [void]$sb.Append('--issue')
            foreach ($d in $domains) { [void]$sb.Append(" -d $(Escape-ShArg $d)") }
            $validation = ([string]$task.validation).Trim().ToLowerInvariant()
            switch ($validation) {
                'standalone' { [void]$sb.Append(' --standalone') }
                'alpn'       { [void]$sb.Append(' --alpn') }
                'dns'        { [void]$sb.Append(' --dns') }
                'dns_api'    {
                    $provider = [string]$task.dns_provider
                    if (-not $provider) { throw 'dns_api 验证需要 dns_provider 字段。' }
                    [void]$sb.Append(" --dns $(Escape-ShArg $provider)")
                }
                'apache' { [void]$sb.Append(' --apache') }
                'nginx'  { [void]$sb.Append(' --nginx') }
                default {
                    if (-not $task.webroot) { throw 'issue 任务需要 validation 或 webroot 字段。' }
                    [void]$sb.Append(" -w $(Escape-ShArg (ConvertTo-PosixPath ([string]$task.webroot)))")
                }
            }
            if ($task.keylength)  { [void]$sb.Append(" --keylength $(Escape-ShArg (Resolve-KeyLength ([string]$task.keylength)))") }
            if ($task.server)     { [void]$sb.Append(" --server $(Escape-ShArg ([string]$task.server))") }
            if ($task.email)      { [void]$sb.Append(" -m $(Escape-ShArg ([string]$task.email))") }
            if ($task.days)       { [void]$sb.Append(" --days $(Escape-ShArg ([string]$task.days))") }
            if (Get-TaskBool $task.force) { [void]$sb.Append(' --force') }
        }
        'renew' {
            if ($domains.Count -eq 0) {
                [void]$sb.Append('--renew-all')
            } else {
                [void]$sb.Append('--renew')
                foreach ($d in $domains) { [void]$sb.Append(" -d $(Escape-ShArg $d)") }
            }
            if (Get-TaskBool $task.force) { [void]$sb.Append(' --force') }
            $keyArg = Get-TaskKeyType $task
            if ($keyArg) { [void]$sb.Append(" $keyArg") }
            if ($task.server) { [void]$sb.Append(" --server $(Escape-ShArg ([string]$task.server))") }
        }
        'renew_all' {
            [void]$sb.Append('--renew-all')
            if (Get-TaskBool $task.force) { [void]$sb.Append(' --force') }
            $keyArg = Get-TaskKeyType $task
            if ($keyArg) { [void]$sb.Append(" $keyArg") }
        }
        'list' {
            if ($domain) { [void]$sb.Append("--info -d $(Escape-ShArg $domain)") }
            else { [void]$sb.Append('--list') }
        }
        'info' {
            if (-not $domain) { throw 'info 任务需要 domain 字段。' }
            [void]$sb.Append("--info -d $(Escape-ShArg $domain)")
        }
        'install_cert' {
            if (-not $domain) { throw 'install_cert 任务需要 domain 字段。' }
            [void]$sb.Append("--install-cert -d $(Escape-ShArg $domain)")
            $keyArg = Get-TaskKeyType $task
            if ($keyArg) { [void]$sb.Append(" $keyArg") }
            foreach ($pair in @(
                @{ Prop = 'fullchain'; Flag = '--fullchain-file' },
                @{ Prop = 'cert'; Flag = '--cert-file' },
                @{ Prop = 'key'; Flag = '--key-file' },
                @{ Prop = 'ca'; Flag = '--ca-file' }
            )) {
                $value = $task.($pair.Prop)
                if ($value -and -not [string]::IsNullOrWhiteSpace([string]$value)) {
                    [void]$sb.Append(" $($pair.Flag) $(Escape-ShArg (ConvertTo-PosixPath ([string]$value)))")
                }
            }
            if ($task.reloadcmd) { [void]$sb.Append(" --reloadcmd $(Escape-ShArg ([string]$task.reloadcmd))") }
        }
        'remove' {
            if (-not $domain) { throw 'remove 任务需要 domain 字段。' }
            [void]$sb.Append("--remove -d $(Escape-ShArg $domain)")
            $keyArg = Get-TaskKeyType $task
            if ($keyArg) { [void]$sb.Append(" $keyArg") }
        }
        'revoke' {
            if (-not $domain) { throw 'revoke 任务需要 domain 字段。' }
            [void]$sb.Append("--revoke -d $(Escape-ShArg $domain)")
        }
        'to_pkcs12' {
            if (-not $domain) { throw 'to_pkcs12 任务需要 domain 字段。' }
            [void]$sb.Append("--to-pkcs12 -d $(Escape-ShArg $domain)")
            $keyArg = Get-TaskKeyType $task
            if ($keyArg) { [void]$sb.Append(" $keyArg") }
            if ($task.password) { [void]$sb.Append(" --password $(Escape-ShArg ([string]$task.password))") }
        }
        'cron'     { [void]$sb.Append('--cron') }
        'upgrade'  { [void]$sb.Append('--upgrade') }
        'custom'   {
            if (-not $task.args) { throw 'custom 任务需要 args 字段。' }
            [void]$sb.Append([string]$task.args)
        }
        default { throw "不支持的 action：$action" }
    }
    if ($task.extra_args) { [void]$sb.Append(" " + (([string]$task.extra_args).Trim())) }
    if ($action -ne 'custom' -and $task.args -and (([string]$task.args).Trim())) {
        [void]$sb.Append(" " + (([string]$task.args).Trim()))
    }
    if ($null -ne $task.debug) {
        $level = ([string]$task.debug).Trim()
        if ($level -eq '' -or $level -eq 'true' -or $level -eq 'True') { $level = '2' }
        if ($level -ne '0' -and $level -ne 'false' -and $level -ne 'False') { [void]$sb.Append(" --debug $(Escape-ShArg $level)") }
    }
    if (Get-TaskBool $task.log) { [void]$sb.Append(' --log') }
    return $sb.ToString()
}

function Invoke-TaskConfig([string]$path, [switch]$SkipEnvironmentCheck, [string]$OnlyAction = '') {
    $path = Resolve-LauncherPath $path
    if (-not (Test-Path -LiteralPath $path)) { throw "配置文件不存在：$path" }
    $raw = Read-TaskConfigObject $path
    Apply-EnvironmentOverridesFromObject $raw
    if (-not $SkipEnvironmentCheck) {
        if (-not (Assert-EnvironmentBeforeRun)) { return }
    }
    $stopOnError = $false
    if ($raw.PSObject.Properties.Name -contains 'tasks') {
        $tasks = @($raw.tasks)
        $stopOnError = Get-TaskBool $raw.stop_on_error
    } else {
        $tasks = @($raw)
    }
    if ($OnlyAction) {
        $wanted = $OnlyAction.Trim().ToLowerInvariant()
        $tasks = @($tasks | Where-Object { (([string]$_.action).Trim().ToLowerInvariant()) -eq $wanted })
        if ($tasks.Count -eq 0) { throw "配置文件中没有 $OnlyAction 类型的任务。" }
    }
    if ($tasks.Count -eq 0) { throw '配置文件中没有任务。' }

    Write-Info "配置文件：$path，共 $($tasks.Count) 个任务"
    if (@($tasks | Where-Object { Get-TaskEnabled $_ }).Count -gt 0) { Require-Environment }

    $ok = 0; $fail = 0; $skip = 0; $shouldStop = $false; $index = 0
    foreach ($task in $tasks) {
        $index++
        $label = if ($task.description) { [string]$task.description } else { "任务 $index" }
        if (-not (Get-TaskEnabled $task)) {
            Write-Warn "[跳过] $label"
            $skip++
            continue
        }
        try {
            Write-Host "--- $label ---" -ForegroundColor Cyan
            if (([string]$task.action).Trim().ToLowerInvariant() -eq 'custom' -and $task.args -and (([string]$task.args).Trim())) {
                $argText = ([string]$task.args).Trim()
            } else {
                $argText = Build-AcmeArgsFromTask $task
            }
            Write-Info "执行：acme.sh $argText"
            $actionLower = ([string]$task.action).Trim().ToLowerInvariant()
            $validationLower = (([string]$task.validation).Trim().ToLowerInvariant())
            $taskEnv = Get-TaskEnv $task
            if ($actionLower -eq 'issue' -and $validationLower -eq 'dns_api' -and $taskEnv.Count -eq 0) {
                throw 'dns_api 任务需要 dns_env（对象形式），例如 "dns_env": { "CF_Key": "...", "CF_Email": "..." }；请确认它写在 tasks 数组中该任务内部。'
            }
            if ($actionLower -eq 'issue') { Warn-MissingAcmeEmail ([string]$task.server) $task }
            if ($actionLower -in @('install_cert', 'remove', 'revoke', 'to_pkcs12', 'info')) {
                $certName = if ($task.domain) { [string]$task.domain } else { ((ConvertTo-DomainList $task.domains) | Select-Object -First 1) }
                if ($certName) { Assert-AcmeCertDomain $certName }
            }
            $code = Invoke-Acme -arguments $argText -Env $taskEnv
            if ($code -eq 0) {
                $ok++
                Write-Ok "[完成] $label"
            } elseif ($code -eq 2) {
                $skip++
                Write-Warn "[跳过] $label（证书已存在且域名未变，无需重新申请；如需强制申请，把任务的 force 改为 true）"
            } else {
                $fail++
                Write-Err "[失败] $label（退出码 $code）请查看上方 acme.sh 输出的具体错误；必要时在任务里加 'debug': 2 获取详细日志，或加 'log': true 写日志文件"
                if ($stopOnError) { $shouldStop = $true }
            }
        } catch {
            $fail++
            Write-Err "[失败] $label：$($_.Exception.Message)"
            if ($stopOnError) { $shouldStop = $true }
        }
        if ($shouldStop) { Write-Warn 'stop_on_error=true，已停止后续任务。'; break }
    }
    Write-Title "执行汇总：成功 $ok / 失败 $fail / 跳过 $skip"
}

function Get-NormalizedText([string]$path) {
    $text = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    return ($text -replace "`r`n", "`n").TrimEnd()
}

function Get-BundledTaskTemplateContent {
    return @'
{
  "_readme": "这是任务配置参考模板，不会被自动执行。请用启动器菜单 1 -> 3 生成 acme-tasks.json，或把本文件复制为 acme-tasks.json 后按需修改。",
  "_usage": [
    "双击 acme-win.bat -> 选择 1（读取配置文件执行）-> 选择 3（生成示例配置文件）",
    "只有 enabled 为 true 的任务才会执行；不写 enabled 时默认是 true",
    "路径字段可写绝对路径，也可写相对于脚本所在目录的相对路径（例如 .\\acme.sh、.\\.acme-env\\cygwin），脚本会自动转换成绝对路径和 Cygwin/POSIX 路径",
    "DNS API 的密钥写在 dns_env 中，例如 CF_Token+CF_Account_ID 或 CF_Key+CF_Email",
    "custom 任务的 args 会原样传给 acme.sh，可用于新版新增的参数",
    "调试：在任务里加 \"debug\": 2 可输出详细日志；加 \"log\": true 会把日志写到工作目录 acme.sh.log",
    "ZeroSSL 需要账户邮箱：任务加 email 字段，或在菜单 15 设置默认邮箱；Let's Encrypt 可不填",
    "未知字段会被忽略，因此可以用 description / _note 做说明",
    "environment 段可覆盖 Mirror、SetupUrl、AcmeSource、Packages、SetupExe、CygwinRoot、CygwinManaged 等运行参数；留空表示沿用 .acme-env/config.json",
    "persist_environment=true 时，覆盖后的运行参数会写回 .acme-env/config.json；默认仅本次运行生效",
    "nssm/nginx 服务的 icacls 授权账户用 sc qc nginx 查 SERVICE_START_NAME：LocalSystem 填 SYSTEM（或 SID *S-1-5-18），NetworkService 填 NT AUTHORITY\\NETWORK SERVICE，自定义账户填 .\\用户名；示例 7 给出先 icacls 授权再触发提权计划任务 acme-reload-nginx 平滑重载的写法"
  ],
  "stop_on_error": false,
  "persist_environment": false,
  "environment": {
    "_note": "下面预填的是与脚本默认值等价的相对路径，均相对于脚本所在目录解析；JSON 中反斜杠必须写两份。Email 留空以免覆盖您的邮箱。CygwinManaged 可写 true/false 或 1/0。",
    "Mirror":"https://mirrors.ustc.edu.cn/cygwin/",
    "SetupUrl":"https://www.cygwin.com/setup-x86_64.exe",
    "AcmeSource": ".\\acme.sh",
    "Packages": "bash,curl,ca-certificates,openssl,socat,unzip,zip,git,xxd,wget",
    "SetupExe": ".\\.acme-env\\setup-x86_64.exe",
    "CygwinRoot": ".\\.acme-env\\cygwin",
    "CygwinManaged": "1",
    "AcmeHome": ".\\.acme-home",
    "Email": ""
  },
  "tasks": [
    {
      "description": "示例 1：查看证书列表（安全，默认启用）",
      "action": "list",
      "enabled": true
    },
    {
      "description": "示例 2：webroot 验证申请证书（改好域名和目录后把 enabled 改为 true）",
      "_note": "必填：action、domains、validation、webroot；可选：email、keylength、server、days、force",
      "action": "issue",
      "enabled": false,
      "domains": ["example.com", "www.example.com"],
      "validation": "webroot",
      "webroot": "C:\\wwwroot\\example.com",
      "email": "me@example.com",
      "keylength": "ec-384",
      "server": "letsencrypt",
      "days": 30,
      "force": false
    },
    {
      "description": "示例 3：DNS API 申请通配符证书（填写 dns_env 后启用）",
      "_note": "validation=dns_api 时必须提供 dns_provider；凭据放入 dns_env，脚本会作为环境变量传给 acme.sh。Cloudflare 二选一：CF_Token+CF_Account_ID（推荐，CF_Zone_ID 可选），或 CF_Key+CF_Email。ZeroSSL 需要账户邮箱，未填邮箱时可改用 letsencrypt",
      "action": "issue",
      "enabled": false,
      "domains": ["*.example.com", "example.com"],
      "validation": "dns_api",
      "dns_provider": "dns_cf",
      "dns_env": {
        "CF_Token": "在此填写 API Token",
        "CF_Account_ID": "在此填写 Account ID"
      },
      "email": "me@example.com",
      "keylength": "ec-384",
      "debug": 2
    },
    {
      "description": "示例 4：手动 DNS 验证（执行后按 acme.sh 提示添加 TXT 记录）",
      "action": "issue",
      "enabled": false,
      "domains": ["example.com"],
      "validation": "dns",
      "email": "me@example.com"
    },
    {
      "description": "示例 5：更新全部证书",
      "_note": "force=true 表示忽略续期时间强制更新；key_type 可填 ecc 或 mldsa",
      "action": "renew_all",
      "enabled": false,
      "force": false
    },
    {
      "description": "示例 6：更新指定域名证书并强制续期",
      "action": "renew",
      "enabled": false,
      "domains": ["example.com"],
      "force": true,
      "key_type": "ecc"
    },
    {
      "description": "示例 7：把证书安装到 Windows 指定路径",
      "_note": "路径字段支持 fullchain / cert / key / ca，均为 Windows 路径；domain 必须与申请时一致，通配符任务的证书名带 *（如 *.example.com），ECC 证书需设置 key_type=ecc；reloadcmd 是证书更新后执行的命令，下面示例一键完成：icacls 给 nginx 服务账户（以 SYSTEM/LocalSystem 为例，其他账户见 _usage 与说明文档）授予私钥读权限、自动创建最高权限计划任务 acme-reload-nginx（执行 nginx -s reload）、并立即触发，避免 nssm 重启时的 SERVICE_PAUSED 与拒绝访问；创建提权任务需要以管理员身份运行 acme-win.bat，请按实际路径与账户修改后启用",
      "action": "install_cert",
      "enabled": false,
      "domain": "example.com",
      "fullchain": "C:\\certs\\example.com\\fullchain.pem",
      "cert": "C:\\certs\\example.com\\cert.pem",
      "key": "C:\\certs\\example.com\\privkey.pem",
      "ca": "C:\\certs\\example.com\\ca.pem",
      "reloadcmd": "icacls \"C:\\certs\\example.com\" /grant \"SYSTEM:(RX)\" /T >/dev/null && icacls \"C:\\certs\\example.com\\privkey.pem\" /reset >/dev/null && icacls \"C:\\certs\\example.com\\privkey.pem\" /grant \"SYSTEM:(R)\" >/dev/null && schtasks /create /tn acme-reload-nginx /tr '\"C:\\nginx\\nginx.exe\" -s reload -p \"C:\\nginx\"' /sc once /st 00:00 /ru SYSTEM /rl highest /f && schtasks /run /tn acme-reload-nginx"
    },
    {
      "description": "示例 8：导出 PFX",
      "action": "to_pkcs12",
      "enabled": false,
      "domain": "example.com",
      "password": ""
    },
    {
      "description": "示例 9：删除某个域名的证书记录",
      "action": "remove",
      "enabled": false,
      "domain": "example.com"
    },
    {
      "description": "示例 10：通用参数逃生通道（新版 acme.sh 若有新参数可写在这里）",
      "_note": "args 会原样传给 acme.sh，脚本仍会自动附加 --home；不要自行填写 --home",
      "action": "custom",
      "enabled": false,
      "args": "--renew-all --force --debug"
    }
  ]
}
'@
}

function New-ExampleTaskConfig([string]$path = '') {
    if (-not $path) { $path = Get-TaskConfigPath }
    $template = Join-Path $script:Root $script:TaskTemplateName
    if (-not (Test-Path -LiteralPath $template)) {
        Write-Warn "模板文件不存在，已用内置模板重建：$template"
        $templateDir = Split-Path -Parent $template
        if ($templateDir -and -not (Test-Path -LiteralPath $templateDir)) { New-Item -ItemType Directory -Path $templateDir -Force | Out-Null }
        Get-BundledTaskTemplateContent | Set-Content -LiteralPath $template -Encoding UTF8
    }

    if (Test-Path -LiteralPath $path) {
        $same = ((Get-NormalizedText $path) -eq (Get-NormalizedText $template))
        if ($same) {
            Write-Ok "当前配置文件与模板一致，无需重新生成：$path"
            return
        }
        Write-Warn '当前配置文件与模板内容不同（可能是旧版本生成，或您修改过参数）。'
        if (-not (Read-YesNo "是否用模板覆盖？`n$path" $false)) {
            Write-Info '已保留原文件。若要参考最新格式，请查看模板，或备份原文件后再执行菜单 3。'
            return
        }
    }

    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Copy-Item -LiteralPath $template -Destination $path -Force
    Write-Ok "示例配置文件已从模板生成：$path"
}

function Show-TaskConfigMenu {
    while ($true) {
        try { Clear-Host } catch { Write-Host '' }
        Write-Title '配置文件执行'
        $path = Get-TaskConfigPath
        Write-Host " 默认配置文件：$path"
        Write-Host " 参考模板     ：$(Join-Path $script:Root 'acme-tasks.example.json')"
        Write-Host ' 提示：配置文件可用 environment 段覆盖 AcmeSource / Packages / SetupExe / CygwinRoot / CygwinManaged'
        Write-Host ('-' * 64) -ForegroundColor DarkCyan
        Write-Host ' 1) 使用默认配置文件执行'
        Write-Host ' 2) 指定其他配置文件执行'
        Write-Host ' 3) 生成示例配置文件'
        Write-Host ' 4) 用记事本编辑默认配置文件'
        Write-Host ' 5) 修改默认配置文件路径'
        Write-Host ' 6) 查看运行环境与下载渠道'
        Write-Host ' 7) 打开说明文档（HTML）'
        Write-Host ' 8) 环境预检（检查运行环境与修复建议）'
        Write-Host ' 0) 返回上一级'
        $choice = Read-Host '请选择'
        try {
            switch ($choice) {
                '1' { Invoke-TaskConfig $path }
                '2' {
                    $p = Read-Host '请输入配置文件路径（可直接拖入窗口）'
                    Invoke-TaskConfig $p
                }
                '3' { New-ExampleTaskConfig }
                '4' {
                    if (Test-Path -LiteralPath $path) { Start-Process notepad.exe -ArgumentList ('"{0}"' -f $path) }
                    else { Write-Warn '配置文件不存在，请先生成示例配置文件。' }
                }
                '5' {
                    $p = Read-Host '请输入新的默认配置文件路径'
                    Set-TaskConfigPath $p
                }
                '6' { Show-EnvironmentInfo }
                '7' { Show-Guide }
                '8' { Show-EnvironmentCheck }
                '0' { return }
                default { Write-Warn "无效选择：$choice" }
            }
        } catch {
            Write-Err "操作失败：$($_.Exception.Message)"
        }
        if ($choice -ne '0') { [void](Read-Host '按回车返回配置文件菜单') }
    }
}

function Show-Menu {
    try { Clear-Host } catch { Write-Host '' }
    Write-Title 'acme.sh Windows 启动器'
    $cfg = Get-Config
    Write-Host " Cygwin 目录 : $($cfg.CygwinRoot)"
    Write-Host " acme.sh 目录: $($cfg.AcmeHome)"
    Write-Host ''
    Write-Host ' 【环境管理】' -ForegroundColor Cyan
    Write-Host '  1) 安装环境（Cygwin + acme.sh，自动识别已有环境）'
    Write-Host '  2) 更新环境（升级 Cygwin 包 + 同步 acme.sh）'
    Write-Host '  3) 卸载环境'
    Write-Host '  4) 重装环境'
    Write-Host ' 【证书管理】' -ForegroundColor Cyan
    Write-Host '  5) 查看证书'
    Write-Host '  6) 申请证书'
    Write-Host '  7) 更新证书'
    Write-Host '  8) 安装证书到文件'
    Write-Host '  9) 删除证书'
    Write-Host ' 10) 撤销证书'
    Write-Host ' 11) 立即执行自动续期（--cron）'
    Write-Host ' 12) 导出 PFX（--to-pkcs12）'
    Write-Host ' 【acme.sh / 通用】' -ForegroundColor Cyan
    Write-Host ' 13) 更新 acme.sh（在线 / 本地文件 / GitHub）'
    Write-Host ' 14) 自定义命令（直接传参给 acme.sh）'
    Write-Host ' 【其他】' -ForegroundColor Cyan
    Write-Host ' 15) 设置（镜像 / 目录 / 源 / 包 / 邮箱）'
    Write-Host ' 16) 查看 acme.sh 帮助'
    Write-Host ' 17) 查看运行环境与下载渠道'
    Write-Host ' 18) 打开说明文档（HTML）'
    Write-Host ' 19) 环境预检（检查运行环境与修复建议）'
    Write-Host ' 20) 创建自动续期计划任务（acme.sh.cron）'
    Write-Host ' 21) 删除自动续期计划任务（acme.sh.cron）'
    Write-Host '  0) 退出'
    Write-Host ('-' * 64) -ForegroundColor DarkCyan
}

function Show-MenuLoop {
    while ($true) {
        Show-Menu
        $choice = Read-Host '请选择'
        if ($choice -eq '0') { return }
        try {
            switch ($choice) {
                '1'  { Install-Environment }
                '2'  { Update-Environment }
                '3'  { Uninstall-Environment }
                '4'  { Reinstall-Environment }
                '5'  { List-Certificates }
                '6'  { Issue-Certificate }
                '7'  { Renew-Certificates }
                '8'  { Install-CertToFiles }
                '9'  { Remove-Certificate }
                '10' { Revoke-Certificate }
                '11' { Run-Cron }
                '12' { Export-Pfx }
                '13' { Update-AcmeMenu }
                '14' { Run-CustomCommand }
                '15' { Edit-Settings }
                '16' { Show-AcmeHelp }
                '17' { Show-EnvironmentInfo }
                '18' { Show-Guide }
                '19' { Show-EnvironmentCheck }
                '20' { Install-CronTask }
                '21' { Uninstall-CronTask }
                default { Write-Warn "无效选择：$choice" }
            }
        } catch {
            Write-Err "操作失败：$($_.Exception.Message)"
        }
        [void](Read-Host '按回车返回主菜单')
    }
}

function Get-StartupConfigCandidates {
    if (-not (Test-Path -LiteralPath $script:Root)) { return @() }
    return @(Get-ChildItem -LiteralPath $script:Root -Filter '*.json' -File | Where-Object {
        $_.Name -ne $script:DefaultTaskConfigName -and
        $_.Name -ne $script:TaskTemplateName -and
        $_.Name -ne 'config.json'
    } | Sort-Object Name)
}

function Show-DefaultConfigGenerated([string]$path) {
    Write-Ok "默认配置文件已生成：$path"
    Write-Info '请修改其中的参数（enabled=true 的任务才会执行），然后重新双击 acme-win.bat 运行。'
    if (Read-YesNo '现在用记事本打开它？' $true) {
        Invoke-Item -LiteralPath $path
    }
}

function Test-EnvironmentInstallNeeded {
    $cfg = Get-Config
    $names = @($script:CheckIssues | ForEach-Object { $_.Name })
    return ((-not (Test-CygwinUsable $cfg.CygwinRoot)) -or
            (@($names | Where-Object { $_ -in @('Cygwin 缺少必要工具', '包列表不完整') }).Count -gt 0) -or
            (-not (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)))
}

function Install-EnvironmentFromConfig {
    $cfg = Get-Config
    Assert-NoSpaces $cfg.AcmeHome
    Assert-NoSpaces $cfg.CygwinRoot
    $requiredPackages = @('bash', 'curl', 'ca-certificates', 'openssl', 'socat', 'unzip', 'zip', 'git', 'xxd', 'wget')
    $pkgList = @($cfg.Packages -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $missingPkgs = @($requiredPackages | Where-Object { $_ -notin $pkgList })
    if ($missingPkgs.Count -gt 0) {
        Write-Warn "配置文件包列表缺少必需包，已自动补全：$($missingPkgs -join ', ')"
        $cfg.Packages = (@($pkgList) + $missingPkgs) -join ','
    }
    $source = Get-AcmeSourcePath
    if (-not $source) {
        throw '找不到 acme.sh 源文件（AcmeSource），无法自动安装环境；请先用菜单 15 设置 AcmeSource 或菜单 13 下载 acme.sh。'
    }
    $cfg.AcmeSource = $source
    $needSetup = -not (Test-CygwinUsable $cfg.CygwinRoot)
    $missingTools = if ($needSetup) { @() } else { @(Get-MissingCygwinTools $cfg.CygwinRoot) }
    $needUpdate = (-not $needSetup) -and (($missingPkgs.Count -gt 0) -or ($missingTools.Count -gt 0))
    if ($needSetup) {
        Write-Info "按配置文件安装 Cygwin 到 $($cfg.CygwinRoot) ..."
        Install-Cygwin -UseConfigPackages -NonInteractive
    } elseif ($needUpdate) {
        Write-Info 'Cygwin 缺少必需工具或包，按配置文件更新环境...'
        Update-Environment -UseConfigPackages
    }
    Install-Acme -NonInteractive
    Assert-CygwinTools
    if (-not (Test-Path -LiteralPath (Join-Path $cfg.AcmeHome 'acme.sh') -PathType Leaf)) {
        throw "acme.sh 未成功安装到工作目录：$($cfg.AcmeHome)"
    }
    Save-Config
    Write-Ok '环境安装完成，安装参数已写入 .acme-env\config.json，继续执行配置文件中的证书任务。'
}

function Assert-EnvironmentBeforeRun {
    Show-EnvironmentCheck
    if (Test-EnvironmentInstallNeeded) {
        Write-Warn '环境预检发现运行环境尚未安装或不完整（Cygwin / 必需工具 / acme.sh）。'
        if (Read-YesNo '是否现在根据配置文件安装环境，安装完成后继续执行证书任务？' $true) {
            try {
                Install-EnvironmentFromConfig
            } catch {
                Write-Err "环境安装失败：$($_.Exception.Message)"
                return $false
            }
            Show-EnvironmentCheck -NoClear
            if (Test-EnvironmentInstallNeeded) {
                Write-Err '环境安装后预检仍未通过，已停止执行配置文件。'
                return $false
            }
        } else {
            Write-Warn '已跳过环境安装，证书任务无法在当前环境执行。'
            return $false
        }
    }
    $errors = @($script:CheckIssues | Where-Object { $_.Level -eq 'ERROR' }).Count
    if ($errors -gt 0) {
        Write-Err "环境预检发现 $errors 个错误，建议先按上面的修复建议处理。"
        if (-not (Read-YesNo '是否仍要继续执行配置文件？' $false)) { return $false }
    }
    return $true
}

function Show-StartupFlow {
    $default = Join-Path $script:Root $script:DefaultTaskConfigName
    if (Test-Path -LiteralPath $default) {
        try { Clear-Host } catch { Write-Host '' }
        Write-Title '发现默认配置文件，将优先执行'
        Write-Host " 配置文件：$default"
        $startupChoice = Read-Host '直接回车=执行该配置文件；输入 m=进入手动菜单'
        if ($startupChoice -match '^(m|M)$') { Show-MenuLoop; return }
        Invoke-TaskConfig $default
        if (Read-YesNo '是否继续进入手动菜单？' $false) { Show-MenuLoop }
        return
    }

    $candidates = @(Get-StartupConfigCandidates)
    if ($candidates.Count -gt 0) {
        while ($true) {
            try { Clear-Host } catch { Write-Host '' }
            Write-Title '选择要执行的配置文件'
            Write-Info "未发现默认配置文件 $($script:DefaultTaskConfigName)，但找到以下配置文件："
            for ($i = 0; $i -lt $candidates.Count; $i++) {
                Write-Host (" {0}) {1}" -f ($i + 1), $candidates[$i].Name)
            }
            Write-Host ' g) 生成默认配置文件 acme-tasks.json'
            Write-Host ' m) 手动输入参数执行'
            Write-Host ' 0) 退出'
            $choice = Read-Host '请选择'
            try {
                if ($choice -match '^\d+$' -and [int]$choice -ge 1 -and [int]$choice -le $candidates.Count) {
                    Invoke-TaskConfig $candidates[[int]$choice - 1].FullName
                    return
                } elseif ($choice -in @('g', 'G')) {
                    New-ExampleTaskConfig $default
                    Show-DefaultConfigGenerated $default
                    return
                } elseif ($choice -in @('m', 'M')) {
                    Show-MenuLoop
                    return
                } elseif ($choice -eq '0') {
                    return
                } else {
                    Write-Warn "无效选择：$choice"
                }
            } catch {
                Write-Err "操作失败：$($_.Exception.Message)"
            }
            [void](Read-Host '按回车返回')
        }
    }

    try { Clear-Host } catch { Write-Host '' }
    Write-Title '未发现任何任务配置文件'
    Write-Host ' 1) 手动输入参数执行'
    Write-Host ' 2) 生成默认配置文件 acme-tasks.json（修改后再运行脚本）'
    Write-Host ' 0) 退出'
    $choice = Read-Host '请选择 [1]'
    switch ($choice) {
        '2' { New-ExampleTaskConfig $default; Show-DefaultConfigGenerated $default }
        '0' { Write-Host '已退出。' }
        default { Show-MenuLoop }
    }
}

if (-not $SkipMenu) { Show-StartupFlow }
