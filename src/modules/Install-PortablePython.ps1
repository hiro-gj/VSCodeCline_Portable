# ============================================================
# Install-PortablePython.ps1
# ポータブル Python (Embeddable Package) の導入・更新・隔離・多層レジリエンス管理
# ============================================================

function Get-PortablePythonSiteCustomizeContent {
    $lines = @(
        'import os'
        'import sys'
        ''
        ''
        'def _init_portable_sys_path():'
        '    if os.environ.get("PYTHONSAFEPATH") or os.environ.get("PORTABLE_PYTHON_SAFE_PATH") == "1":'
        '        return'
        '    insert_paths = []'
        '    argv0 = sys.argv[0] if sys.argv else ""'
        '    if argv0 in ("", "-c", "-m", "-"):'
        '        try:'
        '            insert_paths.append(os.getcwd())'
        '        except OSError:'
        '            pass'
        '    else:'
        '        abs_arg0 = os.path.abspath(argv0)'
        '        if os.path.isdir(abs_arg0):'
        '            insert_paths.append(abs_arg0)'
        '        else:'
        '            insert_paths.append(os.path.dirname(abs_arg0))'
        '    if os.environ.get("PORTABLE_ENV_INITIALIZED") == "1":'
        '        raw_pypath = os.environ.get("PYTHONPATH", "")'
        '        if raw_pypath:'
        '            for entry in raw_pypath.split(os.pathsep):'
        '                cleaned = entry.strip().strip("\x27\x22")'
        '                if cleaned:'
        '                    insert_paths.append(os.path.abspath(cleaned))'
        '    existing = {os.path.normcase(os.path.abspath(p)) for p in sys.path if p}'
        '    pos = 0'
        '    for candidate in insert_paths:'
        '        norm = os.path.normcase(os.path.abspath(candidate))'
        '        if norm not in existing:'
        '            sys.path.insert(pos, candidate)'
        '            existing.add(norm)'
        '            pos += 1'
        ''
        ''
        '_init_portable_sys_path()'
    )
    return ($lines -join "`r`n") + "`r`n"
}

function Initialize-PortablePythonRuntime([string]$TargetPythonRoot = '') {
    $pyRoot = if (-not [string]::IsNullOrWhiteSpace($TargetPythonRoot)) {
        $TargetPythonRoot
    } else {
        (Get-PortableIsolationPaths).PythonRoot
    }
    if (-not (Test-Path -LiteralPath (Join-Path $pyRoot 'python.exe') -PathType Leaf)) {
        return $false
    }

    $pthFile = Get-ChildItem -LiteralPath $pyRoot -File -Filter 'python*._pth' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^python\d*\._pth$' } |
        Select-Object -First 1
    if (-not $pthFile) { return $false }

    $stdlibZipName = $pthFile.BaseName + '.zip'
    if (-not (Test-Path -LiteralPath (Join-Path $pyRoot $stdlibZipName) -PathType Leaf)) {
        $zipCand = Get-ChildItem -LiteralPath $pyRoot -File -Filter 'python*.zip' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $zipCand) { return $false }
        $stdlibZipName = $zipCand.Name
    }

    $libDir          = Join-Path $pyRoot 'Lib'
    $sitePackagesDir = Join-Path $libDir 'site-packages'
    $scriptsDir      = Join-Path $pyRoot 'Scripts'
    [void][IO.Directory]::CreateDirectory($sitePackagesDir)
    [void][IO.Directory]::CreateDirectory($scriptsDir)

    $desiredPth = (@($stdlibZipName, '.', 'Lib', 'Lib\site-packages', 'import site') -join "`r`n") + "`r`n"
    if ([IO.File]::ReadAllText($pthFile.FullName, [Text.Encoding]::UTF8) -cne $desiredPth) {
        [IO.File]::WriteAllText($pthFile.FullName, $desiredPth, (New-Object Text.UTF8Encoding($false)))
    }

    $siteCustomizePath = Join-Path $libDir 'sitecustomize.py'
    $siteCustomizeText = Get-PortablePythonSiteCustomizeContent
    if (-not (Test-Path -LiteralPath $siteCustomizePath -PathType Leaf) -or
        [IO.File]::ReadAllText($siteCustomizePath, [Text.Encoding]::UTF8) -cne $siteCustomizeText) {
        [IO.File]::WriteAllText($siteCustomizePath, $siteCustomizeText, (New-Object Text.UTF8Encoding($false)))
    }
    return $true
}

function Initialize-PortablePythonConfig {
    $paths = Get-PortableIsolationPaths
    foreach ($dir in @($paths.PythonStateRoot, $paths.PythonUserBase, $paths.PipCacheDir)) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    if (-not (Test-Path -LiteralPath $paths.PipConfigFile -PathType Leaf)) {
        $pipIni = (@('[global]', 'disable-pip-version-check = true') -join "`r`n") + "`r`n"
        [IO.File]::WriteAllText($paths.PipConfigFile, $pipIni, (New-Object Text.UTF8Encoding($false)))
    }
}

function Initialize-PortablePythonShims {
    $paths = Get-PortableIsolationPaths
    [void][IO.Directory]::CreateDirectory($paths.ToolsBinDir)
    $mode = if ($null -ne $script:PortablePythonState) {
        $script:PortablePythonState.Mode
    } elseif (Test-Path -LiteralPath $paths.PythonExe -PathType Leaf) {
        'Portable'
    } else {
        'Unavailable'
    }

    $shimSpecs = @{}
    if ($mode -eq 'Portable') {
        $commonLines = @(
            '@echo off'
            'setlocal'
            'for %%I in ("%~dp0..\..\python") do set "PORTABLE_PY_STATE=%%~fI"'
            'set "PYTHONUSERBASE=%PORTABLE_PY_STATE%\userbase"'
            'set "PIP_CACHE_DIR=%PORTABLE_PY_STATE%\pip-cache"'
            'set "PIP_CONFIG_FILE=%PORTABLE_PY_STATE%\pip.ini"'
            'set "PIP_DISABLE_PIP_VERSION_CHECK=1"'
        )
        $shimSpecs['python3.cmd'] = $commonLines + @('"%~dp0..\python\python.exe" %*')
        $shimSpecs['pip.cmd']     = $commonLines + @('"%~dp0..\python\python.exe" -m pip %*')
        $shimSpecs['pip3.cmd']    = $commonLines + @('"%~dp0..\python\python.exe" -m pip %*')
    }
    elseif ($mode -eq 'Host' -and $script:PortablePythonState.PythonExe) {
        $hostExe = [string]$script:PortablePythonState.PythonExe
        if ($hostExe.IndexOf('"') -lt 0) {
            $safeHostExe = $hostExe -replace '%', '%%'
            $commonLines = @(
                '@echo off'
                'setlocal'
                'for %%I in ("%~dp0..\..\python") do set "PORTABLE_PY_STATE=%%~fI"'
                'set "PYTHONUSERBASE=%PORTABLE_PY_STATE%\userbase"'
                'set "PIP_CACHE_DIR=%PORTABLE_PY_STATE%\pip-cache"'
                'set "PIP_CONFIG_FILE=%PORTABLE_PY_STATE%\pip.ini"'
                'set "PIP_DISABLE_PIP_VERSION_CHECK=1"'
            )
            $shimSpecs['python3.cmd'] = $commonLines + @(('"' + $safeHostExe + '" %*'))
            $shimSpecs['pip.cmd']     = $commonLines + @(('"' + $safeHostExe + '" -m pip %*'))
            $shimSpecs['pip3.cmd']    = $commonLines + @(('"' + $safeHostExe + '" -m pip %*'))
        }
    }

    foreach ($name in @('python3.cmd', 'pip.cmd', 'pip3.cmd')) {
        $shimPath = Join-Path $paths.ToolsBinDir $name
        if (-not $shimSpecs.ContainsKey($name)) {
            if (Test-Path -LiteralPath $shimPath -PathType Leaf) {
                Remove-Item -LiteralPath $shimPath -Force -ErrorAction SilentlyContinue
            }
            continue
        }
        $content = ($shimSpecs[$name] -join "`r`n") + "`r`n"
        if (-not (Test-Path -LiteralPath $shimPath -PathType Leaf) -or
            [IO.File]::ReadAllText($shimPath, [Text.Encoding]::UTF8) -cne $content) {
            [IO.File]::WriteAllText($shimPath, $content, (New-Object Text.UTF8Encoding($false)))
        }
    }
}

function Set-PortablePythonEnvironment($Info) {
    $paths = Get-PortableIsolationPaths
    $pyDirs = New-Object Collections.Generic.List[string]
    if ($null -ne $script:PortablePythonState) {
        if ($script:PortablePythonState.Mode -in @('Portable', 'Host') -and
            -not [string]::IsNullOrWhiteSpace($script:PortablePythonState.PythonDir) -and
            (Test-Path -LiteralPath (Join-Path $script:PortablePythonState.PythonDir 'python.exe') -PathType Leaf)) {
            $pyDirs.Add($script:PortablePythonState.PythonDir)
            if (-not [string]::IsNullOrWhiteSpace($script:PortablePythonState.ScriptsDir) -and
                (Test-Path -LiteralPath $script:PortablePythonState.ScriptsDir -PathType Container)) {
                $pyDirs.Add($script:PortablePythonState.ScriptsDir)
            }
        }
    }
    elseif (Test-Path -LiteralPath $paths.PythonExe -PathType Leaf) {
        $pyDirs.Add($paths.PythonRoot)
        if (Test-Path -LiteralPath $paths.PythonScriptsDir -PathType Container) {
            $pyDirs.Add($paths.PythonScriptsDir)
        }
    }
    if ($pyDirs.Count -eq 0) { return }

    # <GitCmdDir>;<ToolsBinDir>; の直後（ホスト PATH の直前）へ挿入し既存 PATH 先頭契約を100%維持
    $curPath = [string]$Info.EnvironmentVariables['PATH']
    $toolsBinPrefix = $paths.ToolsBinDir + ';'
    $idx = $curPath.IndexOf($toolsBinPrefix, [StringComparison]::OrdinalIgnoreCase)
    $pySegment = ($pyDirs -join ';') + ';'
    if ($idx -ge 0) {
        $insertAt = $idx + $toolsBinPrefix.Length
        $Info.EnvironmentVariables['PATH'] = $curPath.Substring(0, $insertAt) + $pySegment + $curPath.Substring($insertAt)
    }
    else {
        $Info.EnvironmentVariables['PATH'] = $pySegment + $curPath
    }
}

function Install-PortablePython([object]$TargetRelease = $null, [string]$LocalZipPath = '', [switch]$Force) {
    $paths = Get-PortableIsolationPaths
    $pyRoot = $paths.PythonRoot
    $pyExe  = $paths.PythonExe
    $explicitInstall = ($Force.IsPresent -or -not [string]::IsNullOrWhiteSpace($LocalZipPath))

    if ($explicitInstall -or -not (Test-Path -LiteralPath $pyExe -PathType Leaf)) {
        $updTmp = $paths.UpdateTmpDir
        [void][IO.Directory]::CreateDirectory($updTmp)
        $archive = $null
        $expectedHash = ''
        $assetName = ''
        $fallbackVersion = ''

        if (-not [string]::IsNullOrWhiteSpace($LocalZipPath)) {
            if (-not (Test-Path -LiteralPath $LocalZipPath -PathType Leaf)) {
                throw "指定された Python Embeddable ZIP が見つかりません: $LocalZipPath"
            }
            Write-Host '[設定] ローカル ZIP からポータブル Python (Embeddable) を導入／更新しています...'
            $archive = $LocalZipPath
            $assetName = Split-Path -Leaf $LocalZipPath
            $expectedHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash
            $fallbackVersion = if ($assetName -match 'python-(\d+\.\d+\.\d+)') { $Matches[1] } else { $assetName }
        }
        else {
            Initialize-NetworkConfig
            Write-Host '[設定] ポータブル Python (Embeddable) を導入／更新しています...'
            $rel = if ($TargetRelease) { $TargetRelease } else { Get-LatestPortablePythonRelease }
            if (-not $rel -or
                ([string]$rel.Url -notmatch '^https://www\.python\.org/ftp/python/\d+\.\d+\.\d+/python-\d+\.\d+\.\d+-embed(?:dable)?-(?:amd64|arm64|win32)\.zip$') -or
                ([string]$rel.Sha256 -notmatch '^[a-fA-F0-9]{64}$')) {
                throw '公式 Python Embeddable リリース情報（URL または SHA-256）が不正です。'
            }
            $expectedHash = [string]$rel.Sha256
            $assetName = [IO.Path]::GetFileName([string]$rel.AssetName)
            if ([string]::IsNullOrWhiteSpace($assetName) -or $assetName -cne [string]$rel.AssetName) {
                throw '公式 Python Embeddable アセット名が不正です。'
            }
            $fallbackVersion = [string]$rel.Version
            $archive = Join-Path $updTmp $assetName
            if (-not (Test-Path -LiteralPath $archive -PathType Leaf) -or (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $expectedHash) {
                Save-UrlToFile $rel.Url $archive 'ポータブル Python をダウンロードしています'
            }
            if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ine $expectedHash) {
                Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
                throw 'Python Embeddable ZIP の SHA-256 検証に失敗しました。'
            }
        }

        $stage      = Join-Path $updTmp ('python-stage-' + [guid]::NewGuid().ToString('N'))
        $backupDir  = Join-Path $updTmp ('python-backup-' + [guid]::NewGuid().ToString('N'))
        $keepBackup = $false
        try {
            Expand-ZipArchiveFast $archive $stage 'ポータブル Python (Embeddable) を展開中...'
            $stageRoot = $null
            if (Test-Path -LiteralPath (Join-Path $stage 'python.exe') -PathType Leaf) {
                $stageRoot = $stage
            }
            else {
                $subDirs = @(Get-ChildItem -LiteralPath $stage -Directory -ErrorAction SilentlyContinue)
                if ($subDirs.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $subDirs[0].FullName 'python.exe') -PathType Leaf)) {
                    $stageRoot = $subDirs[0].FullName
                }
            }
            if (-not $stageRoot -or -not (Initialize-PortablePythonRuntime -TargetPythonRoot $stageRoot)) {
                throw "Python Embeddable ZIP の展開または ._pth 初期化に失敗しました: $stage"
            }
            $stagedExe  = Join-Path $stageRoot 'python.exe'
            $stageProbe = Invoke-PythonExecutableProbe -PythonExePath $stagedExe -MaxAttempts 3 -RetryDelayMs 400
            if (-not $stageProbe.Success) {
                if (-not ($stageProbe.IsPolicyBlocked -and (Test-TrustedExecutableSignature $stagedExe))) {
                    throw "Python Embeddable の動作確認に失敗しました ($($stageProbe.DiagnosticMessage))"
                }
                Write-Host "[注意] 展開した Python はセキュリティポリシーにより実行制限されていますが、署名・整合性確認済みのため配置を継続します ($($stageProbe.DiagnosticMessage))" -ForegroundColor Yellow
            }
            $recordedVer = if ($stageProbe.Success -and $stageProbe.Version) { $stageProbe.Version } else { "Python $fallbackVersion" }
            $newPth = Get-ChildItem -LiteralPath $stageRoot -File -Filter 'python*._pth' | Where-Object { $_.Name -match '^python\d*\._pth$' } | Select-Object -First 1
            $newMajorMinor = if ($newPth -and $newPth.BaseName -match '^python(\d+)$') { $Matches[1] } else { '' }
            $oldPth = if (Test-Path -LiteralPath $pyRoot -PathType Container) {
                Get-ChildItem -LiteralPath $pyRoot -File -Filter 'python*._pth' -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match '^python\d*\._pth$' } |
                    Select-Object -First 1
            } else { $null }
            $oldMajorMinor = if ($oldPth -and $oldPth.BaseName -match '^python(\d+)$') { $Matches[1] } else { '' }

            $hadExisting = Test-Path -LiteralPath $pyRoot -PathType Container
            if ($hadExisting) { Move-UpdateItem -Source $pyRoot -Destination $backupDir }
            try {
                [void][IO.Directory]::CreateDirectory((Split-Path -LiteralPath $pyRoot))
                Copy-UpdateItem -Source $stageRoot -Destination $pyRoot
                if ($hadExisting) {
                    if (-not $oldMajorMinor -or $oldMajorMinor -ieq $newMajorMinor) {
                        foreach ($relSub in @('Lib\site-packages', 'Scripts')) {
                            $oldSub = Join-Path $backupDir $relSub
                            if (Test-Path -LiteralPath $oldSub -PathType Container) {
                                $destSub = Join-Path $pyRoot $relSub
                                [void][IO.Directory]::CreateDirectory($destSub)
                                foreach ($it in @(Get-ChildItem -LiteralPath $oldSub -Force -ErrorAction SilentlyContinue)) {
                                    Copy-Item -LiteralPath $it.FullName -Destination $destSub -Recurse -Force
                                }
                            }
                        }
                    }
                    else {
                        $oldSitePkg = Join-Path $backupDir 'Lib\site-packages'
                        if ((Test-Path -LiteralPath $oldSitePkg -PathType Container) -and @(Get-ChildItem -LiteralPath $oldSitePkg -Force -ErrorAction SilentlyContinue).Count -gt 0) {
                            $archiveSite = Join-Path $paths.PythonStateRoot ("site-packages-backup-py$oldMajorMinor-" + (Get-Date -Format 'yyyyMMddHHmmss'))
                            [void][IO.Directory]::CreateDirectory($paths.PythonStateRoot)
                            Copy-Item -LiteralPath $oldSitePkg -Destination $archiveSite -Recurse -Force
                            Write-Host "[保全] Python マイナー系列変更 ($oldMajorMinor -> $newMajorMinor) のため旧 site-packages を退避しました: $archiveSite" -ForegroundColor Yellow
                        }
                    }
                }
                Write-PortableJson (Join-Path $pyRoot 'portable-install.json') @{
                    version    = $recordedVer
                    majorMinor = $newMajorMinor
                    sha256     = $expectedHash.ToLowerInvariant()
                    asset      = $assetName
                }
            }
            catch {
                if (Test-Path -LiteralPath $pyRoot) { Remove-Item -LiteralPath $pyRoot -Recurse -Force -ErrorAction SilentlyContinue }
                if ($hadExisting -and (Test-Path -LiteralPath $backupDir)) {
                    try {
                        Move-UpdateItem -Source $backupDir -Destination $pyRoot
                    }
                    catch {
                        $keepBackup = $true
                        $safeBackup = Join-Path $paths.PythonStateRoot ('rollback-backup-' + (Get-Date -Format 'yyyyMMddHHmmss'))
                        try {
                            [void][IO.Directory]::CreateDirectory($paths.PythonStateRoot)
                            Move-UpdateItem -Source $backupDir -Destination $safeBackup
                            Write-Warning "Python ロールバック未完了のためバックアップを保全しました: $safeBackup"
                        }
                        catch {
                            Write-Warning "Python ロールバック未完了のためバックアップを保持しました: $backupDir"
                        }
                    }
                }
                throw
            }
        }
        finally {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
            if (-not $keepBackup -and (Test-Path -LiteralPath $backupDir)) { Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    Resolve-PortablePythonRuntime
    Initialize-PortablePythonConfig
    Initialize-PortablePythonShims
}

function Resolve-PortablePythonRuntime {
    $paths = Get-PortableIsolationPaths
    [void](Initialize-PortablePythonRuntime -TargetPythonRoot $paths.PythonRoot)
    $probe = Invoke-PythonExecutableProbe -PythonExePath $paths.PythonExe -MaxAttempts 3 -RetryDelayMs 400

    if ($probe.Success) {
        $script:PortablePythonState = [pscustomobject]@{
            Mode        = 'Portable'
            PythonExe   = $paths.PythonExe
            PythonDir   = $paths.PythonRoot
            ScriptsDir  = $paths.PythonScriptsDir
            Version     = $probe.Version
            Diagnostic  = ''
            PolicyBlock = $false
        }
        Write-Host "[Python] $($probe.Version)"
        return
    }

    $hostPy = Get-LocalPythonExecutablePath
    if ($hostPy) {
        $script:PortablePythonState = [pscustomobject]@{
            Mode        = 'Host'
            PythonExe   = $hostPy.Path
            PythonDir   = $hostPy.PythonDir
            ScriptsDir  = $hostPy.ScriptsDir
            Version     = $hostPy.Version
            Diagnostic  = $probe.DiagnosticMessage
            PolicyBlock = [bool]$probe.IsPolicyBlocked
        }
        Write-Host "[注意] ポータブル Python の実行がブロックまたは失敗しました ($($probe.DiagnosticMessage))。" -ForegroundColor Yellow
        Write-Host "[Python] ホスト PC の Python へ自動フォールバックしました: $($hostPy.Version) ($($hostPy.Path)) （パッケージ・キャッシュは VSCode\data\python 配下に分離されます）" -ForegroundColor Green
        return
    }

    if (Repair-PortablePythonFromCachedArchive) {
        $reProbe = Invoke-PythonExecutableProbe -PythonExePath $paths.PythonExe -MaxAttempts 2 -RetryDelayMs 400
        if ($reProbe.Success) {
            $script:PortablePythonState = [pscustomobject]@{
                Mode        = 'Portable'
                PythonExe   = $paths.PythonExe
                PythonDir   = $paths.PythonRoot
                ScriptsDir  = $paths.PythonScriptsDir
                Version     = $reProbe.Version
                Diagnostic  = ''
                PolicyBlock = $false
            }
            Write-Host "[修復] キャッシュ済みアーカイブからポータブル Python を再展開し復旧しました: $($reProbe.Version)" -ForegroundColor Green
            return
        }
    }

    $script:PortablePythonState = [pscustomobject]@{
        Mode        = 'Unavailable'
        PythonExe   = ''
        PythonDir   = ''
        ScriptsDir  = ''
        Version     = ''
        Diagnostic  = $probe.DiagnosticMessage
        PolicyBlock = [bool]$probe.IsPolicyBlocked
    }
    if ($env:PORTABLE_REQUIRE_PYTHON -eq '1') {
        throw "ポータブル Python を実行できません: $($paths.PythonExe) ($($probe.DiagnosticMessage))"
    }
    Write-Host "[警告] ポータブル Python を実行できず、ホスト PC 上にも利用可能な署名済み Python 3 が見つかりませんでした ($($probe.DiagnosticMessage))。" -ForegroundColor Yellow
    if ($probe.IsPolicyBlocked) {
        Write-Host '  -> Windows セキュリティのコード整合性ポリシー（Smart App Control / WDAC 等）によるブロックが検出されました。' -ForegroundColor Yellow
        Write-Host '  -> [対処1] 初回接続直後の一時保留の場合は PC を再起動すると解消する場合があります。' -ForegroundColor Yellow
        Write-Host '  -> [対処2] リムーバブル領域が制限されている場合はホスト PC に公式 Python 3 を導入すると次回起動時から自動連携されます。' -ForegroundColor Yellow
    }
    Write-Host '  -> Python 機能を除き、ポータブル版 VSCode / Cline / Git / Playwright MCP の起動を継続します。' -ForegroundColor Yellow
}
function Repair-PortablePythonFromCachedArchive {
    $paths      = Get-PortableIsolationPaths
    $markerPath = Join-Path $paths.PythonRoot 'portable-install.json'
    if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
    try {
        $marker = [IO.File]::ReadAllText($markerPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $asset  = if ($marker.asset)  { ([string]$marker.asset).Trim() }  else { '' }
        $sha    = if ($marker.sha256) { ([string]$marker.sha256).Trim() } else { '' }
        if (-not $asset -or $sha -notmatch '^[a-fA-F0-9]{64}$') { return $false }
        $safeLeaf = [IO.Path]::GetFileName($asset)
        if ($safeLeaf -cne $asset) { return $false }
        $cachedZip = Join-Path $paths.UpdateTmpDir $safeLeaf
        if (-not (Test-Path -LiteralPath $cachedZip -PathType Leaf)) { return $false }
        if ((Get-FileHash -LiteralPath $cachedZip -Algorithm SHA256).Hash -ine $sha) { return $false }
        $stage = Join-Path $paths.UpdateTmpDir ('python-repair-' + [guid]::NewGuid().ToString('N'))
        try {
            Expand-ZipArchiveFast $cachedZip $stage 'ポータブル Python キャッシュから修復展開中...'
            if (-not (Initialize-PortablePythonRuntime -TargetPythonRoot $stage)) { return $false }
            $probe = Invoke-PythonExecutableProbe -PythonExePath (Join-Path $stage 'python.exe') -MaxAttempts 2 -RetryDelayMs 400
            if (-not $probe.Success) { return $false }
            Copy-UpdateItem -Source $stage -Destination $paths.PythonRoot
            return $true
        }
        finally {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    catch {
        return $false
    }
}

function Update-PythonOnline([object]$PrefetchedRelease) {
    $curPy = Get-InstalledPortablePythonInfo
    $rel = if ($PrefetchedRelease) { $PrefetchedRelease } else {
        Write-Host 'python.org 公式インデックスへポータブル Python (Embeddable) の最新バージョンを確認しています...'
        Get-LatestPortablePythonRelease
    }
    $curLabel = if ($curPy) { $curPy.Version } else { '未インストール' }
    Write-Host "  ポータブル Python : 現在 $curLabel -> 最新 $($rel.Version)"
    $sameHash = ($curPy -and $curPy.Sha256 -and $rel.Sha256 -and ($curPy.Sha256 -ieq $rel.Sha256))
    $cmp = if ($curPy) { Compare-VersionString $curPy.ComparableVersion $rel.ComparableVersion } else { -1 }
    if (-not $curPy) {
        if (-not (Confirm-Action "ポータブル Python ($($rel.Version)) をインストールしますか？")) { return $false }
    }
    elseif ($sameHash -or $cmp -ge 0) {
        Write-Host '  -> ポータブル Python は既に最新バージョンです。' -ForegroundColor Green
        if (-not (Confirm-Action 'ポータブル Python を強制再インストールしますか？')) { return $false }
    }
    else {
        if (-not (Confirm-Action "ポータブル Python を $curLabel から $($rel.Version) へアップデートしますか？")) { return $false }
    }
    if (-not (Wait-PortableCodeClosed -Required $false)) {
        Write-Host '[中止] ポータブル Python の更新をキャンセルしました。'
        return $false
    }
    if (-not (Wait-PortablePythonClosed -Required $true)) {
        Write-Host '[中止] ポータブル Python の更新をキャンセルしました。'
        return $false
    }
    Install-PortablePython -TargetRelease $rel -Force
    Initialize-Portable
    $afterPy = Get-InstalledPortablePythonInfo
    $afterLabel = if ($afterPy) { $afterPy.Version } else { $rel.Version }
    [void](Clear-PortableUpdateTmp)
    Write-Host "[完了] ポータブル Python バージョン: $afterLabel" -ForegroundColor Green
    return $true
}

