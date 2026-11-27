[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'AntigravityOfflineTranslator')
)

$ErrorActionPreference = 'Stop'

function Resolve-CleanFullPath([string]$RawPath) {
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RawPath)
    $root = [System.IO.Path]::GetPathRoot($full)
    if ($root -and $full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) { return $full }
    return $full.TrimEnd('\', '/')
}

$repoRoot = Resolve-CleanFullPath (Split-Path -Parent $PSScriptRoot)
if (-not $PSBoundParameters.ContainsKey('InstallDir')) {
    $selfDeploy = Join-Path $repoRoot 'deployment.json'
    $isSelfSourceRepo = (Test-Path -LiteralPath (Join-Path $repoRoot '.git')) -or
                        (Test-Path -LiteralPath (Join-Path $repoRoot 'tests\smoke-test.cjs'))
    if ((-not $isSelfSourceRepo) -and (Test-Path -LiteralPath $selfDeploy)) {
        $InstallDir = $repoRoot
    }
}

$resolvedInstall = Resolve-CleanFullPath $InstallDir
$deployFile = Join-Path $resolvedInstall 'deployment.json'
$isSelfInstalledRun = ($repoRoot.ToLowerInvariant() -eq $resolvedInstall.ToLowerInvariant()) -and
                      (-not (Test-Path -LiteralPath (Join-Path $repoRoot '.git'))) -and
                      (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'tests\smoke-test.cjs'))) -and
                      ([bool]$env:AGY_OFFLINE_UNINSTALL_FROM_CMD) -and
                      ((Resolve-CleanFullPath $env:AGY_OFFLINE_UNINSTALL_FROM_CMD).ToLowerInvariant() -eq (Join-Path $resolvedInstall 'Uninstall.cmd').ToLowerInvariant())

if (Test-Path -LiteralPath $resolvedInstall) {
    $owned = $false
    if (Test-Path -LiteralPath $deployFile) {
        try {
            $dep = Get-Content -LiteralPath $deployFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($dep -and $dep.worker -and $dep.resourceHost -and $dep.modelRoot) {
                $owned = $true
            }
        } catch {}
    }
    if (-not $owned) {
        $existingEntries = @(Get-ChildItem -LiteralPath $resolvedInstall -Force -ErrorAction SilentlyContinue)
        if ($existingEntries.Count -gt 0) {
            throw "安全拦截：目录 $resolvedInstall 未包含有效的 Antigravity Offline Translator 部署回执 (deployment.json)，拒绝递归删除！"
        }
    }
}

$installPrefix = $resolvedInstall.TrimEnd('\') + '\'
Get-Process -Name 'ResourceHost' -ErrorAction SilentlyContinue | ForEach-Object {
    try {
        if ($_.MainModule.FileName -and $_.MainModule.FileName.StartsWith($installPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

Start-Sleep -Milliseconds 300

if (Test-Path -LiteralPath $resolvedInstall) {
    $ownedNames = @(
        'ResourceHost.exe',
        'ResourceHost.build.exe',
        'translation-worker.py',
        'deployment.json',
        'venv',
        'model-package',
        'translate-en_zh-1_9.argosmodel',
        '__pycache__'
    )
    if (-not $isSelfInstalledRun) {
        $ownedNames += 'Uninstall.cmd'
    }
    foreach ($itemName in $ownedNames) {
        $targetItem = Join-Path $resolvedInstall $itemName
        if (Test-Path -LiteralPath $targetItem) {
            Remove-Item -LiteralPath $targetItem -Recurse -Force
        }
    }
    $scriptsDir = Join-Path $resolvedInstall 'scripts'
    if (Test-Path -LiteralPath $scriptsDir) {
        $uninstPs1 = Join-Path $scriptsDir 'Uninstall.ps1'
        if (Test-Path -LiteralPath $uninstPs1) {
            Remove-Item -LiteralPath $uninstPs1 -Force -ErrorAction SilentlyContinue
        }
        if (@(Get-ChildItem -LiteralPath $scriptsDir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            Remove-Item -LiteralPath $scriptsDir -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($tmpItem in @(Get-ChildItem -LiteralPath $resolvedInstall -Force -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -like 'model-package.staging-*' -or
        $_.Name -like 'model-package.old-*' -or
        $_.Name -like 'translate-en_zh-1_9.argosmodel.tmp-*' -or
        $_.Name -like 'deployment.json.tmp-*'
    })) {
        Remove-Item -LiteralPath $tmpItem.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }

    $remaining = @(Get-ChildItem -LiteralPath $resolvedInstall -Force -ErrorAction SilentlyContinue)
    if ($remaining.Count -eq 0) {
        Remove-Item -LiteralPath $resolvedInstall -Force -ErrorAction SilentlyContinue
        Write-Host "[已卸载] 已删除离线翻译运行目录: $resolvedInstall" -ForegroundColor Green
    } elseif ($isSelfInstalledRun -and $remaining.Count -eq 1 -and $remaining[0].Name -ieq 'Uninstall.cmd') {
        Set-Location $env:TEMP
        $cmdExe = Join-Path $env:WINDIR 'System32\cmd.exe'
        $selfCmd = Join-Path $resolvedInstall 'Uninstall.cmd'
        $delCmd = "ping 127.0.0.1 -n 2 >nul & del /f /q `"$selfCmd`" >nul 2>nul & rmdir `"$resolvedInstall`" >nul 2>nul"
        Start-Process -FilePath $cmdExe -ArgumentList "/c $delCmd" -WindowStyle Hidden -ErrorAction SilentlyContinue
        Write-Host "[已卸载] 已清理离线翻译全部组件，并将在退出后自动移除自身入口与空目录: $resolvedInstall" -ForegroundColor Green
    } else {
        $keptList = ($remaining | ForEach-Object { $_.Name }) -join ', '
        Write-Host "[已卸载] 已清理离线翻译全部组件；目录中存在无关文件未删除 ($resolvedInstall): $keptList" -ForegroundColor Yellow
    }
} else {
    Write-Host "[跳过] 未检测到安装目录: $resolvedInstall" -ForegroundColor Yellow
}

try {
    $agyPlusRoot = if ($env:AGY_PLUS_ROOT -and (Test-Path -LiteralPath $env:AGY_PLUS_ROOT -ErrorAction SilentlyContinue)) {
        Resolve-CleanFullPath $env:AGY_PLUS_ROOT
    } else {
        Join-Path $env:LOCALAPPDATA 'AntigravityPlus'
    }
    $agyPlusManagePs1 = Join-Path $agyPlusRoot 'scripts\Manage.ps1'
    $agyPlusConfigPath = Join-Path $agyPlusRoot 'config.json'
    if (Test-Path -LiteralPath $agyPlusConfigPath -ErrorAction Stop) {
        $cfg = Get-Content -LiteralPath $agyPlusConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $cfgOffNorm = if ($cfg.translation -and $cfg.translation.offlineRoot) {
            (Resolve-CleanFullPath ([string]$cfg.translation.offlineRoot)).ToLowerInvariant()
        } else { '' }
        $targetNorm = $resolvedInstall.ToLowerInvariant()
        if ($cfgOffNorm -and ($cfgOffNorm -eq $targetNorm)) {
            $syncedViaManage = $false
            if (Test-Path -LiteralPath $agyPlusManagePs1 -ErrorAction SilentlyContinue) {
                $prevPsMod = $env:PSModulePath
                try {
                    Remove-Item Env:PSModulePath -ErrorAction SilentlyContinue
                    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $agyPlusManagePs1 -InstallRoot $agyPlusRoot 'set-offline-root' '' 2>$null | Out-Null
                    if ($LASTEXITCODE -eq 0) { $syncedViaManage = $true }
                } finally {
                    if ($null -ne $prevPsMod) { $env:PSModulePath = $prevPsMod }
                }
            }
            if (-not $syncedViaManage) {
                $cfg.translation.offlineRoot = ''
                if ($cfg.translation.mode -eq 'offline') {
                    $cfg.translation.mode = 'hybrid'
                }
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                [System.IO.File]::WriteAllText($agyPlusConfigPath, ($cfg | ConvertTo-Json -Depth 8) + "`n", $utf8NoBom)
            }
            Write-Host "[已清理] 已从 Antigravity Plus 配置中移除离线引擎路径并平滑回退模式。" -ForegroundColor Green
        }
    }
} catch {}
