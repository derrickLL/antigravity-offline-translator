[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'AntigravityOfflineTranslator'),
    [string]$ProxyUrl = '',
    [switch]$SkipSmokeTest
)

$ErrorActionPreference = 'Stop'
function Resolve-CleanFullPath([string]$RawPath) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RawPath)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($root -and $full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) { return $full }
    return $full.TrimEnd('\', '/')
}
$RepoRoot = Resolve-CleanFullPath (Split-Path -Parent $PSScriptRoot)
$resolvedInstall = Resolve-CleanFullPath $InstallDir

Write-Host '============================================================' -ForegroundColor Cyan
Write-Host '  Antigravity Offline Translator - One-Click Installer' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host "Target Directory: $resolvedInstall"

# Pre-flight ownership check: refuse installing into an unrelated non-empty directory
if (Test-Path -LiteralPath $resolvedInstall) {
    $existingItems = @(Get-ChildItem -LiteralPath $resolvedInstall -Force -ErrorAction SilentlyContinue)
    if ($existingItems.Count -gt 0) {
        $isOwned = (Test-Path -LiteralPath (Join-Path $resolvedInstall 'deployment.json')) -or
                   (Test-Path -LiteralPath (Join-Path $resolvedInstall 'translation-worker.py')) -or
                   (Test-Path -LiteralPath (Join-Path $resolvedInstall 'ResourceHost.exe'))
        if (-not $isOwned) {
            throw "安装预检拦截：目标目录 $resolvedInstall 已存在且非空，但不包含离线翻译包归属文件（deployment.json / translation-worker.py / ResourceHost.exe），为避免污染无关目录已终止安装。"
        }
    }
}

function Test-PythonCandidate([string]$ExePath, [string]$PrefixArg = '') {
    if (-not $ExePath) { return $null }
    if ($ExePath -match '(?i)\\Microsoft\\WindowsApps\\') { return $null }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo($ExePath)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $code = 'import sys; print("AGY_PY_OK|%d.%d|%s" % (sys.version_info[0], sys.version_info[1], sys.executable))'
        $psi.Arguments = $(if ($PrefixArg) { "$PrefixArg " } else { '' }) + "-c `"$($code.Replace('"', '\"'))`""
        $p = [System.Diagnostics.Process]::Start($psi)
        try {
            $outTask = $p.StandardOutput.ReadToEndAsync()
            [void]$p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit(8000)) { try { $p.Kill() } catch {}; return $null }
            if ($p.ExitCode -ne 0) { return $null }
            $stdout = $outTask.GetAwaiter().GetResult()
            foreach ($rawLine in ($stdout -split "\r?\n")) {
                $line = $rawLine.Trim()
                if ($line -match '^AGY_PY_OK\|3\.(\d+)\|(.+)$') {
                    $minor = [int]$Matches[1]
                    $resolvedExe = $Matches[2].Trim()
                    if ($minor -ge 9 -and (Test-Path -LiteralPath $resolvedExe)) {
                        return $resolvedExe
                    }
                }
            }
        } finally {
            $p.Dispose()
        }
    } catch {}
    return $null
}

function Resolve-PythonCommand {
    foreach ($cmd in @('python', 'py')) {
        $allFound = @(Get-Command $cmd -All -ErrorAction SilentlyContinue)
        foreach ($found in $allFound) {
            if (-not $found -or -not $found.Source) { continue }
            $prefix = if ($cmd -eq 'py') { '-3' } else { '' }
            $hit = Test-PythonCandidate -ExePath $found.Source -PrefixArg $prefix
            if ($hit) { return $hit }
        }
    }
    $localPyDirs = @()
    foreach ($base in @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python'),
        $env:ProgramFiles,
        'C:\Python*',
        'D:\Python*'
    )) {
        if ($base -and (Test-Path -Path $base)) {
            $localPyDirs += @(Get-ChildItem -Path $base -Directory -Filter 'Python3*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
        }
    }
    foreach ($dir in $localPyDirs) {
        $cand = Join-Path $dir.FullName 'python.exe'
        if (Test-Path -LiteralPath $cand) {
            $hit = Test-PythonCandidate -ExePath $cand
            if ($hit) { return $hit }
        }
    }
    throw "未找到可用的 Python 3.9+。请先从 https://www.python.org/downloads/ 安装 Python 3.10~3.13 并勾选 'Add python.exe to PATH'。"
}

function Resolve-CscCompiler {
    $c64 = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (Test-Path -LiteralPath $c64) { return $c64 }
    $c32 = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe'
    if (Test-Path -LiteralPath $c32) { return $c32 }
    throw '未找到系统内置 .NET Framework C# 编译器 (csc.exe)。'
}

New-Item -ItemType Directory -Path $resolvedInstall -Force | Out-Null

# 1. Compile ResourceHost.exe
Write-Host "`n[1/5] 正在编译低开销沙盒资源宿主 ResourceHost.exe..." -ForegroundColor Yellow
$csc = Resolve-CscCompiler
$hostSrc = Join-Path $RepoRoot 'src\TranslationResourceHost.cs'
$hostExe = Join-Path $resolvedInstall 'ResourceHost.exe'
$stagedExe = Join-Path $resolvedInstall 'ResourceHost.build.exe'
if (Test-Path -LiteralPath $stagedExe) { Remove-Item -LiteralPath $stagedExe -Force }

& $csc /nologo /target:exe /platform:anycpu /optimize+ /codepage:65001 "/out:$stagedExe" $hostSrc
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $stagedExe)) {
    throw "ResourceHost.exe 编译失败 (exit=$LASTEXITCODE)。"
}
# Stop any idle ResourceHost.exe currently running from this target directory before replacing binary
$installPrefix = $resolvedInstall.TrimEnd('\') + '\'
Get-Process -Name 'ResourceHost' -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.MainModule.FileName -and $_.MainModule.FileName.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}
Start-Sleep -Milliseconds 150
Move-Item -LiteralPath $stagedExe -Destination $hostExe -Force

Copy-Item -LiteralPath (Join-Path $RepoRoot 'src\translation-worker.py') -Destination (Join-Path $resolvedInstall 'translation-worker.py') -Force
if ($RepoRoot.ToLowerInvariant() -ne $resolvedInstall.ToLowerInvariant()) {
    $srcUninstCmd = Join-Path $RepoRoot 'Uninstall.cmd'
    $srcUninstPs1 = Join-Path $RepoRoot 'scripts\Uninstall.ps1'
    if (Test-Path -LiteralPath $srcUninstCmd) {
        Copy-Item -LiteralPath $srcUninstCmd -Destination (Join-Path $resolvedInstall 'Uninstall.cmd') -Force
    }
    if (Test-Path -LiteralPath $srcUninstPs1) {
        $dstScriptsDir = Join-Path $resolvedInstall 'scripts'
        New-Item -ItemType Directory -Path $dstScriptsDir -Force | Out-Null
        Copy-Item -LiteralPath $srcUninstPs1 -Destination (Join-Path $dstScriptsDir 'Uninstall.ps1') -Force
    }
}

# 2. Setup Python venv & install dependencies
Write-Host '[2/5] 正在配置独立 Python 虚拟环境并安装 CTranslate2 + SentencePiece...' -ForegroundColor Yellow
$sysPython = Resolve-PythonCommand
$venvDir = Join-Path $resolvedInstall 'venv'
$venvPython = Join-Path $venvDir 'Scripts\python.exe'

if (-not (Test-Path -LiteralPath $venvPython)) {
    & $sysPython -m venv $venvDir
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $venvPython)) {
        throw '创建 Python 虚拟环境失败。'
    }
}

$pipProxyArgs = if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) { @('--proxy', $ProxyUrl) } else { @() }
& $venvPython -m pip install --upgrade pip --quiet @pipProxyArgs
& $venvPython -m pip install 'ctranslate2>=4.0.0' 'sentencepiece>=0.2.0' --quiet @pipProxyArgs
if ($LASTEXITCODE -ne 0) {
    throw '安装 ctranslate2 或 sentencepiece 失败，请检查网络连接。'
}

# 3. Download & verify Argos EN->ZH CTranslate2 int8 model
Write-Host '[3/5] 正在校验/下载离线翻译模型 (translate-en_zh-1_9, 约 70MB)...' -ForegroundColor Yellow
$setupScript = Join-Path $RepoRoot 'scripts\setup_model.py'
$setupArgs = @('-B', $setupScript, '--install-dir', $resolvedInstall)
if (-not [string]::IsNullOrWhiteSpace($ProxyUrl)) {
    $setupArgs += @('--proxy', $ProxyUrl)
}
& $venvPython @setupArgs | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw '离线翻译模型下载或校验失败。'
}

# 4. Link with AntigravityPlus config if installed
Write-Host '[4/5] 正在检查并自动关联 Antigravity Plus 主程序配置...' -ForegroundColor Yellow
try {
    $agyPlusRoot = if ($env:AGY_PLUS_ROOT -and (Test-Path -LiteralPath $env:AGY_PLUS_ROOT -ErrorAction SilentlyContinue)) {
        Resolve-CleanFullPath $env:AGY_PLUS_ROOT
    } else {
        Join-Path $env:LOCALAPPDATA 'AntigravityPlus'
    }
    $agyPlusManagePs1 = Join-Path $agyPlusRoot 'scripts\Manage.ps1'
    $agyPlusConfigPath = Join-Path $agyPlusRoot 'config.json'
    if (Test-Path -LiteralPath $agyPlusManagePs1 -ErrorAction Stop) {
        $prevPsMod = $env:PSModulePath
        try {
            Remove-Item Env:PSModulePath -ErrorAction SilentlyContinue
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $agyPlusManagePs1 -InstallRoot $agyPlusRoot 'set-offline-root' $resolvedInstall 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Manage.ps1 exit=$LASTEXITCODE" }
            Write-Host "      已向 Antigravity Plus 注册并热同步离线引擎路径: $resolvedInstall" -ForegroundColor Green
        } catch {
            Write-Host "      提示：未能自动热同步，可稍后在 Antigravity Plus 面板中设置路径。" -ForegroundColor DarkYellow
        } finally {
            if ($null -ne $prevPsMod) { $env:PSModulePath = $prevPsMod }
        }
    } elseif (Test-Path -LiteralPath $agyPlusConfigPath -ErrorAction Stop) {
        $cfg = Get-Content -LiteralPath $agyPlusConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $cfg.translation) {
            $cfg | Add-Member -NotePropertyName 'translation' -NotePropertyValue ([PSCustomObject]@{ mode = 'hybrid'; offlineRoot = $resolvedInstall })
        } else {
            $cfg.translation.offlineRoot = $resolvedInstall
            if (-not $cfg.translation.mode -or $cfg.translation.mode -eq 'online') {
                $cfg.translation.mode = 'hybrid'
            }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($agyPlusConfigPath, ($cfg | ConvertTo-Json -Depth 8) + "`n", $utf8NoBom)
        Write-Host "      已自动注册离线引擎路径至: $agyPlusConfigPath" -ForegroundColor Green
    } else {
        Write-Host '      未检测到已安装的 Antigravity Plus，稍后安装主程序时将自动识别本目录。' -ForegroundColor Gray
    }
} catch {
    Write-Host "      提示：未能访问 Antigravity Plus 配置目录，可稍后在面板中设置路径。" -ForegroundColor DarkYellow
}

# 5. Smoke test
if (-not $SkipSmokeTest) {
    Write-Host '[5/5] 正在运行离线推理端到端自检...' -ForegroundColor Yellow
    $deploy = Get-Content -LiteralPath (Join-Path $resolvedInstall 'deployment.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $psi = New-Object System.Diagnostics.ProcessStartInfo($deploy.resourceHost)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONDONTWRITEBYTECODE'] = '1'
    $psi.EnvironmentVariables['HF_HUB_OFFLINE'] = '1'
    $psi.Arguments = "`"$($deploy.python)`" `"$($deploy.worker)`" `"$($deploy.modelRoot)`""
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $errTask = $proc.StandardError.ReadToEndAsync()
        $readyTask = $proc.StandardOutput.ReadLineAsync()
        if (-not $readyTask.Wait(25000)) {
            try { $proc.Kill() } catch {}
            throw '离线引擎自检启动超时 (25s)。'
        }
        $readyLine = $readyTask.Result
        if ([string]::IsNullOrWhiteSpace($readyLine)) {
            $proc.WaitForExit(3000) | Out-Null
            throw ("离线引擎未能就绪: " + $errTask.GetAwaiter().GetResult().Trim())
        }
        $reqJson = '{"id":1,"texts":["Inspecting [C0] configuration and running unit tests."]}' + "`n"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($reqJson)
        $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $proc.StandardInput.Flush()
        $proc.StandardInput.Close()
        $respTask = $proc.StandardOutput.ReadLineAsync()
        if (-not $respTask.Wait(25000)) {
            try { $proc.Kill() } catch {}
            throw '离线引擎自检翻译响应超时 (25s)。'
        }
        $respLine = $respTask.Result
        $proc.WaitForExit(10000) | Out-Null
        if ([string]::IsNullOrWhiteSpace($respLine)) {
            throw ("自检无译文输出: " + $errTask.GetAwaiter().GetResult().Trim())
        }
        $parsed = $respLine | ConvertFrom-Json
        if (-not $parsed.texts -or $parsed.texts[0] -notmatch '\[C0\]') {
            throw "自检译文异常: $respLine"
        }
        Write-Host "      自检通过！示例译文: $($parsed.texts[0])" -ForegroundColor Green
    } finally {
        if (-not $proc.HasExited) { try { $proc.Kill() } catch {} }
        $proc.Dispose()
    }
}

Write-Host "`n[完成] Antigravity Offline Translator 已就绪：$resolvedInstall" -ForegroundColor Green
