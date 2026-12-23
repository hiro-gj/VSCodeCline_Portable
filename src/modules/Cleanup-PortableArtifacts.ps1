# ============================================================
# Cleanup-PortableArtifacts.ps1
# 旧世代 VSCode ZIP 削除・アップデート一時領域一括削除・Cline 履歴削除連動クリーンナップ
# ============================================================

function ConvertFrom-ExtendedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if ($Path.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { return '\\' + $Path.Substring(8) }
    if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $Path.Substring(4) }
    return $Path
}

function ConvertTo-UnixTimeMilliseconds([datetime]$UtcDateTime) {
    $utc = if ($UtcDateTime.Kind -eq [DateTimeKind]::Utc) { $UtcDateTime } else { $UtcDateTime.ToUniversalTime() }
    $epoch = New-Object DateTime(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    return [long][Math]::Floor(($utc - $epoch).TotalMilliseconds)
}

function Test-PathWithinBaseDirectory([string]$CandidatePath, [string]$BaseDirectory) {
    if ([string]::IsNullOrWhiteSpace($CandidatePath) -or [string]::IsNullOrWhiteSpace($BaseDirectory)) { return $false }
    try {
        $baseNorm = ([IO.Path]::GetFullPath((ConvertFrom-ExtendedPath $BaseDirectory))).TrimEnd('\') + '\'
        $candNorm = [IO.Path]::GetFullPath((ConvertFrom-ExtendedPath $CandidatePath))
        if ($candNorm.TrimEnd('\') -ieq $baseNorm.TrimEnd('\')) { return $false }
        return $candNorm.StartsWith($baseNorm, [StringComparison]::OrdinalIgnoreCase)
    }
    catch { return $false }
}

function Test-IsReparsePointPath([string]$TargetPath) {
    try {
        $attrs = [IO.File]::GetAttributes((ConvertTo-ExtendedPath $TargetPath))
        return (($attrs -band [IO.FileAttributes]::ReparsePoint) -ne 0)
    }
    catch { return $false }
}

function Remove-PortablePathSafely([string]$TargetPath, [string]$AllowedBaseDirectory, [int]$MaxAttempts = 3) {
    $normTarget = ConvertFrom-ExtendedPath $TargetPath
    $result = [pscustomobject]@{ Deleted = $false; Skipped = $false; Reason = ''; Path = $normTarget }
    if (-not (Test-PathWithinBaseDirectory -CandidatePath $normTarget -BaseDirectory $AllowedBaseDirectory)) {
        $result.Skipped = $true
        $result.Reason = 'OutsideAllowedBase'
        return $result
    }
    $fullTarget = [IO.Path]::GetFullPath($normTarget)
    $extTarget  = ConvertTo-ExtendedPath $fullTarget
    if (-not [IO.File]::Exists($extTarget) -and -not [IO.Directory]::Exists($extTarget)) { return $result }

    # OWASP A01: シンボリックリンク / ジャンクション先は追従せずリンク自体のみ削除する
    if (Test-IsReparsePointPath $fullTarget) {
        try {
            if ([IO.Directory]::Exists($extTarget)) { [IO.Directory]::Delete($extTarget, $false) }
            else { [IO.File]::Delete($extTarget) }
            $result.Deleted = $true
            return $result
        }
        catch {
            $result.Skipped = $true
            $result.Reason = "ReparsePointRemoveFailed: $($_.Exception.GetBaseException().Message)"
            return $result
        }
    }

    if ([IO.Directory]::Exists($extTarget)) {
        try { $childEntries = [IO.Directory]::GetFileSystemEntries($extTarget) }
        catch {
            $result.Skipped = $true
            $result.Reason = "EnumerateFailed: $($_.Exception.GetBaseException().Message)"
            return $result
        }
        $hadChildSkip = $false
        foreach ($childExt in $childEntries) {
            $sub = Remove-PortablePathSafely -TargetPath (ConvertFrom-ExtendedPath $childExt) -AllowedBaseDirectory $AllowedBaseDirectory -MaxAttempts $MaxAttempts
            if ($sub.Skipped) { $hadChildSkip = $true }
        }
        if ($hadChildSkip) {
            $result.Skipped = $true
            $result.Reason = 'ChildItemLockedOrSkipped'
            return $result
        }
        for ($attempt = 0; $attempt -lt $MaxAttempts; $attempt++) {
            try {
                $attrs = [IO.File]::GetAttributes($extTarget)
                if (($attrs -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                    [IO.File]::SetAttributes($extTarget, ($attrs -band (-bnot [IO.FileAttributes]::ReadOnly)))
                }
                [IO.Directory]::Delete($extTarget, $false)
                $result.Deleted = $true
                return $result
            }
            catch {
                if ($attempt -eq ($MaxAttempts - 1)) {
                    $result.Skipped = $true
                    $result.Reason = $_.Exception.GetBaseException().Message
                    return $result
                }
                Start-Sleep -Milliseconds (150 * ($attempt + 1))
            }
        }
        return $result
    }

    for ($attempt = 0; $attempt -lt $MaxAttempts; $attempt++) {
        try {
            $attrs = [IO.File]::GetAttributes($extTarget)
            if (($attrs -band [IO.FileAttributes]::ReadOnly) -ne 0) {
                [IO.File]::SetAttributes($extTarget, ($attrs -band (-bnot [IO.FileAttributes]::ReadOnly)))
            }
            [IO.File]::Delete($extTarget)
            $result.Deleted = $true
            return $result
        }
        catch {
            if ($attempt -eq ($MaxAttempts - 1)) {
                $result.Skipped = $true
                $result.Reason = $_.Exception.GetBaseException().Message
                return $result
            }
            Start-Sleep -Milliseconds (150 * ($attempt + 1))
        }
    }
    return $result
}

function Remove-ObsoleteVSCodeZipArchives(
    [string]$KeepZipPath = '',
    [string]$CurrentVersion = '',
    [string]$CurrentPlatform = ''
) {
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        return [pscustomobject]@{ DeletedCount = 0; SkippedCount = 0 }
    }
    $keepFull = ''
    if (-not [string]::IsNullOrWhiteSpace($KeepZipPath)) {
        try { $keepFull = [IO.Path]::GetFullPath($KeepZipPath) } catch {}
    }
    $keepExpectedName = ''
    if (-not [string]::IsNullOrWhiteSpace($CurrentVersion) -and -not [string]::IsNullOrWhiteSpace($CurrentPlatform)) {
        $plat = $CurrentPlatform -replace '-archive$', ''
        $keepExpectedName = "VSCode-$plat-$CurrentVersion.zip"
    }

    $deleted = 0
    $skipped = 0
    $zipPattern = '^VSCode-(?:win32|win32-x64|win32-arm64)-\d+(?:\.\d+)+(?:-[0-9A-Za-z.-]+)?\.zip$'
    foreach ($file in @(Get-ChildItem -LiteralPath $root -File -ErrorAction SilentlyContinue)) {
        if ($file.Name -notmatch $zipPattern) { continue }
        if ($keepFull -and ($file.FullName -ieq $keepFull)) { continue }
        if ($keepExpectedName -and ($file.Name -ieq $keepExpectedName)) { continue }

        $res = Remove-PortablePathSafely -TargetPath $file.FullName -AllowedBaseDirectory $root
        if ($res.Deleted) {
            $deleted++
            Write-Host "[整理] 旧世代の VSCode ZIP アーカイブを削除しました: $($file.Name)"
        }
        elseif ($res.Skipped) {
            $skipped++
            Write-Host "[注意] 旧世代の VSCode ZIP アーカイブを削除できませんでした: $($file.Name) ($(Format-PortableProgressText $res.Reason))" -ForegroundColor Yellow
        }
    }
    return [pscustomobject]@{ DeletedCount = $deleted; SkippedCount = $skipped }
}

function Clear-PortableUpdateTmp([switch]$Force) {
    if (-not $Force -and $script:PortableDeferUpdateTmpCleanup) {
        return [pscustomobject]@{ Deferred = $true; Deleted = $false; ProtectedCount = 0 }
    }
    $paths        = Get-PortableIsolationPaths
    $tmpDir       = $paths.TmpDir
    $updateTmpDir = $paths.UpdateTmpDir
    [void][IO.Directory]::CreateDirectory($tmpDir)
    if (-not (Test-Path -LiteralPath $updateTmpDir -PathType Container)) {
        return [pscustomobject]@{ Deferred = $false; Deleted = $false; ProtectedCount = 0 }
    }

    # 未完了ロールバック保護マーカー (rollback-incomplete.marker) の有無を確認
    $protectedCount   = 0
    $vscodeUpdRoot    = Join-Path $updateTmpDir 'vscode-update'
    $isUpdateRootLink = Test-IsReparsePointPath $updateTmpDir
    $isVscodeUpdLink  = (-not $isUpdateRootLink) -and (Test-Path -LiteralPath $vscodeUpdRoot -PathType Container) -and (Test-IsReparsePointPath $vscodeUpdRoot)

    if (-not $isUpdateRootLink -and -not $isVscodeUpdLink -and (Test-Path -LiteralPath $vscodeUpdRoot -PathType Container)) {
        foreach ($sub in @(Get-ChildItem -LiteralPath $vscodeUpdRoot -Directory -ErrorAction SilentlyContinue)) {
            if (Test-IsReparsePointPath $sub.FullName) { continue }
            if (Test-Path -LiteralPath (Join-Path $sub.FullName 'rollback-incomplete.marker') -PathType Leaf) {
                $protectedCount++
            }
        }
    }

    if ($protectedCount -eq 0) {
        $res = Remove-PortablePathSafely -TargetPath $updateTmpDir -AllowedBaseDirectory $tmpDir
        if ($res.Deleted) {
            Write-Host "[整理] アップデート用一時フォルダを削除しました: $updateTmpDir"
            return [pscustomobject]@{ Deferred = $false; Deleted = $true; ProtectedCount = 0 }
        }
        if ($res.Skipped) {
            Write-Host "[注意] アップデート用一時フォルダの一部を削除できませんでした: $(Format-PortableProgressText $res.Reason)" -ForegroundColor Yellow
        }
        return [pscustomobject]@{ Deferred = $false; Deleted = $false; ProtectedCount = 0 }
    }

    # 保護対象がある場合は保護対象以外のエントリのみ削除
    foreach ($entry in @(Get-ChildItem -LiteralPath $updateTmpDir -Force -ErrorAction SilentlyContinue)) {
        if ($entry.Name -ieq 'vscode-update' -and $entry.PSIsContainer -and -not (Test-IsReparsePointPath $entry.FullName)) {
            foreach ($sub in @(Get-ChildItem -LiteralPath $entry.FullName -Directory -ErrorAction SilentlyContinue)) {
                if (-not (Test-IsReparsePointPath $sub.FullName) -and (Test-Path -LiteralPath (Join-Path $sub.FullName 'rollback-incomplete.marker') -PathType Leaf)) {
                    Write-Host "[保全] 未完了ロールバックのバックアップを保護しました: $($sub.FullName)" -ForegroundColor Yellow
                    continue
                }
                [void](Remove-PortablePathSafely -TargetPath $sub.FullName -AllowedBaseDirectory $updateTmpDir)
            }
            continue
        }
        [void](Remove-PortablePathSafely -TargetPath $entry.FullName -AllowedBaseDirectory $updateTmpDir)
    }
    return [pscustomobject]@{ Deferred = $false; Deleted = $false; ProtectedCount = $protectedCount }
}
function Get-ClineHistoryTmpIndexPath {
    return (Join-Path $cline 'compatibility\tmp-refs-index.json')
}

function Test-IsPortableFileLocked([string]$FilePath) {
    if ([string]::IsNullOrWhiteSpace($FilePath)) { return $false }
    $stream = $null
    try {
        $ext = ConvertTo-ExtendedPath ([IO.Path]::GetFullPath((ConvertFrom-ExtendedPath $FilePath)))
        if (-not [IO.File]::Exists($ext)) { return $false }
        $stream = [IO.File]::Open($ext, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        return $false
    }
    catch [IO.IOException] {
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Get-PortableRunningCodeSessionState {
    if ($null -ne $script:PortableRunningCodeStateProvider) {
        return (& $script:PortableRunningCodeStateProvider)
    }
    if (-not (Get-Command Get-RunningPortableProcesses -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ IsRunning = $false; EarliestStartUtc = $null }
    }
    $running = @(Get-RunningPortableProcesses $root)
    if ($running.Count -eq 0) {
        return [pscustomobject]@{ IsRunning = $false; EarliestStartUtc = $null }
    }
    $earliest = $null
    foreach ($procInfo in $running) {
        try {
            $p = Get-Process -Id $procInfo.Id -ErrorAction Stop
            $stUtc = $p.StartTime.ToUniversalTime()
            if ($null -eq $earliest -or $stUtc -lt $earliest) { $earliest = $stUtc }
        }
        catch {}
    }
    return [pscustomobject]@{ IsRunning = $true; EarliestStartUtc = $earliest }
}

function Read-ClineHistoryTmpIndex([string]$TmpDir = '') {
    $map = @{}
    $idxPath = Get-ClineHistoryTmpIndexPath
    if (-not (Test-Path -LiteralPath $idxPath -PathType Leaf)) { return $map }
    $effectiveTmp = if (-not [string]::IsNullOrWhiteSpace($TmpDir)) { $TmpDir } else { (Get-PortableIsolationPaths).TmpDir }
    try {
        $raw = [IO.File]::ReadAllText((ConvertTo-ExtendedPath $idxPath), [Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $map }
        $parsed = $raw | ConvertFrom-Json
        if ($parsed -and $parsed.entries) {
            foreach ($prop in $parsed.entries.PSObject.Properties) {
                $val = $prop.Value
                if ($null -ne $val -and $val.PSObject.Properties['tmpRelPaths']) {
                    $normSet = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
                    foreach ($rp in @($val.tmpRelPaths)) {
                        $cleanRel = ConvertTo-ValidatedTmpRelativePath -RelativeCandidate ([string]$rp) -TmpDir $effectiveTmp
                        if ($cleanRel) { [void]$normSet.Add($cleanRel) }
                    }
                    $val.tmpRelPaths = @($normSet)
                }
                $map[$prop.Name] = $val
            }
        }
    }
    catch {}
    return $map
}

function Write-ClineHistoryTmpIndex([hashtable]$EntriesMap) {
    $idxPath = Get-ClineHistoryTmpIndexPath
    $idxDir  = Split-Path -LiteralPath $idxPath
    [void][IO.Directory]::CreateDirectory((ConvertTo-ExtendedPath $idxDir))
    $ordered = [ordered]@{}
    foreach ($k in ($EntriesMap.Keys | Sort-Object)) { $ordered[$k] = $EntriesMap[$k] }
    $payload = [ordered]@{ version = 1; updatedAtUtc = (Get-Date).ToUniversalTime().ToString('o'); entries = $ordered }
    $json = ($payload | ConvertTo-Json -Depth 10) + "`r`n"
    $tmpWrite = Join-Path $idxDir ('tmp-refs-index.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText((ConvertTo-ExtendedPath $tmpWrite), $json, (New-Object Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $idxPath -PathType Leaf) {
            Remove-Item -LiteralPath $idxPath -Force -ErrorAction Stop
        }
        [IO.File]::Move((ConvertTo-ExtendedPath $tmpWrite), (ConvertTo-ExtendedPath $idxPath))
    }
    finally {
        if (Test-Path -LiteralPath $tmpWrite -PathType Leaf) {
            Remove-Item -LiteralPath $tmpWrite -Force -ErrorAction SilentlyContinue
        }
    }
}

function ConvertTo-ValidatedTmpRelativePath([string]$RelativeCandidate, [string]$TmpDir) {
    if ([string]::IsNullOrWhiteSpace($RelativeCandidate)) { return $null }
    $clean = (($RelativeCandidate.Trim() -replace '/', '\') -replace '\\+', '\').Trim('\', '"', "'", '`', ' ', "`t")
    if ([string]::IsNullOrWhiteSpace($clean)) { return $null }
    if ($clean.IndexOfAny([char[]]@('<', '>', ':', '"', '|', '?', '*')) -ge 0) { return $null }
    if ($clean -match '[\x00-\x1F]') { return $null }
    if ($clean.StartsWith('update\', [StringComparison]::OrdinalIgnoreCase) -or ($clean -ieq 'update')) {
        return $null
    }
    if ($clean.StartsWith('npm-cache\', [StringComparison]::OrdinalIgnoreCase) -or ($clean -ieq 'npm-cache')) {
        return $null
    }
    $joined = Join-Path $TmpDir $clean
    if (-not (Test-PathWithinBaseDirectory -CandidatePath $joined -BaseDirectory $TmpDir)) { return $null }
    $baseFull = ([IO.Path]::GetFullPath($TmpDir)).TrimEnd('\') + '\'
    $normFull = ([IO.Path]::GetFullPath($joined)).TrimEnd('\')
    if ($normFull.Length -le $baseFull.Length) { return $null }
    return $normFull.Substring($baseFull.Length)
}

function Split-JsonEscapedTmpCandidate([string]$RawTail, [string]$SeparatorSample) {
    if ([string]::IsNullOrWhiteSpace($RawTail)) { return @() }
    $cut = $RawTail
    $bsCount = ([regex]::Match($SeparatorSample, '\\+')).Value.Length
    if ($bsCount -ge 4) {
        $mEsc = [regex]::Match($cut, '(?<!\\)\\{1,3}(?:["nrtbf]|u[0-9a-fA-F]{4})')
        if ($mEsc.Success) { $cut = $cut.Substring(0, $mEsc.Index) }
    }
    else {
        $mEsc = [regex]::Match($cut, '(?<!\\)(?:\\\\)*\\(?:["nrtbf]|u[0-9a-fA-F]{4})')
        if ($mEsc.Success) { $cut = $cut.Substring(0, $mEsc.Index) }
    }
    $results = New-Object Collections.Generic.List[string]
    $results.Add($cut)
    $mToken = [regex]::Match($cut, '^([^\s,;)\]\}`'']+)')
    if ($mToken.Success -and $mToken.Groups[1].Value -cne $cut) {
        $results.Add($mToken.Groups[1].Value)
    }
    return $results.ToArray()
}

function Get-TmpRefsFromHistoryDirectory([string]$HistoryDir, [string]$TmpDir) {
    $refs = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $HistoryDir -PathType Container)) { return @() }
    $rx = '(?i)[\\\/]+data([\\\/]+)tmp[\\\/]+([^"\r\n<>|*?\x00-\x1F]+)'
    foreach ($file in @(Get-ChildItem -LiteralPath $HistoryDir -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $text = [IO.File]::ReadAllText((ConvertTo-ExtendedPath $file.FullName), [Text.Encoding]::UTF8)
            foreach ($m in [regex]::Matches($text, $rx)) {
                foreach ($cand in @(Split-JsonEscapedTmpCandidate -RawTail $m.Groups[2].Value -SeparatorSample $m.Groups[1].Value)) {
                    $rel = ConvertTo-ValidatedTmpRelativePath -RelativeCandidate $cand -TmpDir $TmpDir
                    if ($rel) { [void]$refs.Add($rel) }
                }
            }
        }
        catch {}
    }
    return @($refs)
}

function Get-DirectorySignature([string]$DirPath) {
    $files = @(Get-ChildItem -LiteralPath $DirPath -File -Filter '*.json' -ErrorAction SilentlyContinue)
    $maxTicks = 0L
    foreach ($f in $files) {
        if ($f.LastWriteTimeUtc.Ticks -gt $maxTicks) { $maxTicks = $f.LastWriteTimeUtc.Ticks }
    }
    return "$($files.Count):$maxTicks"
}

function Get-CurrentClineHistorySnapshot([string]$TmpDir, [hashtable]$PreviousMap) {
    $snapshot = @{}

    # 1. SDK 4.x (data\home\.cline\data\sessions)
    $sessionsDir = Join-Path $cline 'data\sessions'
    $indexMeta = @{}
    $sessIdxFile = Join-Path $sessionsDir 'sessions.index.json'
    if (Test-Path -LiteralPath $sessIdxFile -PathType Leaf) {
        try {
            $idxObj = [IO.File]::ReadAllText((ConvertTo-ExtendedPath $sessIdxFile), [Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($idxObj -and $idxObj.sessions) {
                foreach ($p in $idxObj.sessions.PSObject.Properties) { $indexMeta[$p.Name] = $p.Value }
            }
        }
        catch {}
    }
    if (Test-Path -LiteralPath $sessionsDir -PathType Container) {
        foreach ($dir in @(Get-ChildItem -LiteralPath $sessionsDir -Directory -ErrorAction SilentlyContinue)) {
            $sid = $dir.Name
            $key = "sdk:$sid"
            $sig = Get-DirectorySignature $dir.FullName
            $prev = if ($PreviousMap.ContainsKey($key)) { $PreviousMap[$key] } else { $null }
            $refs = if ($prev -and ($prev.signature -ceq $sig)) { @($prev.tmpRelPaths) } else { Get-TmpRefsFromHistoryDirectory -HistoryDir $dir.FullName -TmpDir $TmpDir }
            $startMs = ConvertTo-UnixTimeMilliseconds $dir.CreationTimeUtc
            $endMs   = ConvertTo-UnixTimeMilliseconds $dir.LastWriteTimeUtc
            if ($indexMeta.ContainsKey($sid)) {
                $row = $indexMeta[$sid]
                try { if ($row.startedAt) { $startMs = ConvertTo-UnixTimeMilliseconds ([datetime]::Parse([string]$row.startedAt).ToUniversalTime()) } } catch {}
                try {
                    $endSrc = if ($row.updatedAt) { [string]$row.updatedAt } elseif ($row.endedAt) { [string]$row.endedAt } else { '' }
                    if ($endSrc) { $endMs = [Math]::Max($endMs, (ConvertTo-UnixTimeMilliseconds ([datetime]::Parse($endSrc).ToUniversalTime()))) }
                } catch {}
            }
            $snapshot[$key] = [pscustomobject]@{
                id          = $sid
                kind        = 'sdk'
                startedAtMs = $startMs
                endedAtMs   = [Math]::Max($startMs, $endMs)
                signature   = $sig
                tmpRelPaths = @($refs)
            }
        }
    }

    # 2. Legacy 3.x (data\home\.cline\data\tasks および globalStorage)
    foreach ($tasksRoot in @((Join-Path $cline 'data\tasks'), (Join-Path $data 'user-data\User\globalStorage\saoudrizwan.claude-dev\tasks'))) {
        if (-not (Test-Path -LiteralPath $tasksRoot -PathType Container)) { continue }
        foreach ($dir in @(Get-ChildItem -LiteralPath $tasksRoot -Directory -ErrorAction SilentlyContinue)) {
            $tid = $dir.Name
            $key = "legacy:$tid"
            if ($snapshot.ContainsKey($key)) { continue }
            $sig = Get-DirectorySignature $dir.FullName
            $prev = if ($PreviousMap.ContainsKey($key)) { $PreviousMap[$key] } else { $null }
            $refs = if ($prev -and ($prev.signature -ceq $sig)) { @($prev.tmpRelPaths) } else { Get-TmpRefsFromHistoryDirectory -HistoryDir $dir.FullName -TmpDir $TmpDir }
            $startMs = if ($tid -match '^\d{13}$') { [long]$tid } else { ConvertTo-UnixTimeMilliseconds $dir.CreationTimeUtc }
            $endMs   = [Math]::Max($startMs, (ConvertTo-UnixTimeMilliseconds $dir.LastWriteTimeUtc))
            $snapshot[$key] = [pscustomobject]@{
                id          = $tid
                kind        = 'legacy'
                startedAtMs = $startMs
                endedAtMs   = $endMs
                signature   = $sig
                tmpRelPaths = @($refs)
            }
        }
    }
    return $snapshot
}

function Test-TmpPathReferencedByLiveHistory(
    [string]$CandidateAbsPath,
    [string]$TmpDir,
    [Collections.Generic.HashSet[string]]$LiveRefs
) {
    if ($null -eq $LiveRefs -or $LiveRefs.Count -eq 0) { return $false }
    try {
        $baseFull = ([IO.Path]::GetFullPath((ConvertFrom-ExtendedPath $TmpDir))).TrimEnd('\') + '\'
        $candFull = ([IO.Path]::GetFullPath((ConvertFrom-ExtendedPath $CandidateAbsPath))).TrimEnd('\')
        if (-not $candFull.StartsWith($baseFull, [StringComparison]::OrdinalIgnoreCase)) { return $false }
        $rel = $candFull.Substring($baseFull.Length)
        if ($LiveRefs.Contains($rel)) { return $true }
        $relPrefix = $rel + '\'
        foreach ($lr in $LiveRefs) {
            if ($lr.StartsWith($relPrefix, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    catch {}
    return $false
}

function Test-IsProtectedRootTmpEntry(
    [IO.FileSystemInfo]$Item,
    [string]$TmpDir,
    [string]$UpdateTmpDir,
    [string]$NpmCacheDir,
    [psobject]$CodeState,
    [Collections.Generic.HashSet[string]]$LiveRefs
) {
    if ($null -eq $Item) { return $true }
    if ($Item.FullName -ieq $UpdateTmpDir -or $Item.Name -ieq 'update') { return $true }
    if ($Item.FullName -ieq $NpmCacheDir -or $Item.Name -ieq 'npm-cache') { return $true }
    if ($Item.Name -imatch '^(?:portable-tests|mock-host)-') { return $true }
    if (Test-TmpPathReferencedByLiveHistory -CandidateAbsPath $Item.FullName -TmpDir $TmpDir -LiveRefs $LiveRefs) {
        return $true
    }
    if ($null -ne $CodeState -and $CodeState.IsRunning -and ($Item.Name -imatch '^vscode-')) {
        if ($null -eq $CodeState.EarliestStartUtc) { return $true }
        $activeCutoffUtc = ([datetime]$CodeState.EarliestStartUtc).AddSeconds(-15)
        if ($Item.LastWriteTimeUtc -ge $activeCutoffUtc -or $Item.CreationTimeUtc -ge $activeCutoffUtc) {
            return $true
        }
    }
    return $false
}

function Sync-ClineHistoryTmpCleanup([switch]$Silent, [switch]$ActiveWatch, [switch]$SessionEnding) {
    $paths        = Get-PortableIsolationPaths
    $tmpDir       = $paths.TmpDir
    $updateTmpDir = $paths.UpdateTmpDir
    $npmCacheDir  = $paths.NpmCacheDir
    if (-not (Test-Path -LiteralPath $tmpDir -PathType Container)) {
        return [pscustomobject]@{ RemovedHistoryCount = 0; DeletedTmpCount = 0 }
    }

    $previousMap = Read-ClineHistoryTmpIndex -TmpDir $tmpDir
    $currentMap  = Get-CurrentClineHistorySnapshot -TmpDir $tmpDir -PreviousMap $previousMap
    $codeState   = if ($SessionEnding) {
        [pscustomobject]@{ IsRunning = $false; EarliestStartUtc = $null }
    } else {
        $detectedState = Get-PortableRunningCodeSessionState
        if ($ActiveWatch -and -not $detectedState.IsRunning) {
            [pscustomobject]@{ IsRunning = $true; EarliestStartUtc = $null }
        } else {
            $detectedState
        }
    }

    $liveRefs = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $currentMap.Values) {
        foreach ($rel in @($entry.tmpRelPaths)) { [void]$liveRefs.Add($rel) }
    }

    $removedEntries = New-Object Collections.Generic.List[object]
    foreach ($key in $previousMap.Keys) {
        if (-not $currentMap.ContainsKey($key)) {
            $removedEntries.Add($previousMap[$key])
        }
    }

    $toDeleteAbs = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $clineTmpDir = Join-Path $tmpDir 'cline'

    if ($removedEntries.Count -gt 0) {
        foreach ($rem in $removedEntries) {
            # 1) 削除履歴が JSON 内で明示参照していた data/tmp ファイル（残存履歴から未参照のもの）
            foreach ($rel in @($rem.tmpRelPaths)) {
                if (-not $liveRefs.Contains($rel)) {
                    [void]$toDeleteAbs.Add((Join-Path $tmpDir $rel))
                }
            }
            # 2) data/tmp 直下および data/tmp/cline 配下で履歴 ID を名前に含むエントリ（保護対象は除外）
            if ($rem.id -and ([string]$rem.id).Length -ge 6) {
                foreach ($scanDir in @($tmpDir, $clineTmpDir)) {
                    if (-not (Test-Path -LiteralPath $scanDir -PathType Container)) { continue }
                    foreach ($item in @(Get-ChildItem -LiteralPath $scanDir -Force -ErrorAction SilentlyContinue)) {
                        if ($scanDir -ieq $tmpDir -and (Test-IsProtectedRootTmpEntry -Item $item -TmpDir $tmpDir -UpdateTmpDir $updateTmpDir -NpmCacheDir $npmCacheDir -CodeState $codeState -LiveRefs $liveRefs)) { continue }
                        if ($item.Name.IndexOf([string]$rem.id, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                            [void]$toDeleteAbs.Add($item.FullName)
                        }
                    }
                }
            }
            # 3) data/tmp/cline 配下および data/tmp 直下 Cline 既知一時ファイルの稼働時間窓一致エントリ
            $winStart = [long]$rem.startedAtMs - 5000L
            $winEnd   = [long]$rem.endedAtMs + 60000L
            if ($winStart -gt 0 -and $winEnd -ge $winStart) {
                if (Test-Path -LiteralPath $clineTmpDir -PathType Container) {
                    foreach ($f in @(Get-ChildItem -LiteralPath $clineTmpDir -File -ErrorAction SilentlyContinue)) {
                        $rel = 'cline\' + $f.Name
                        if ($liveRefs.Contains($rel)) { continue }
                        $fileTsMs = if ($f.Name -match '-(\d{13})-[0-9a-zA-Z]+\.log$') { [long]$Matches[1] } else { ConvertTo-UnixTimeMilliseconds $f.LastWriteTimeUtc }
                        if ($fileTsMs -ge $winStart -and $fileTsMs -le $winEnd) {
                            $overlapsLive = $false
                            foreach ($live in $currentMap.Values) {
                                if ($fileTsMs -ge ([long]$live.startedAtMs - 5000L) -and $fileTsMs -le ([long]$live.endedAtMs + 60000L)) { $overlapsLive = $true; break }
                            }
                            if (-not $overlapsLive) { [void]$toDeleteAbs.Add($f.FullName) }
                        }
                    }
                }
                foreach ($rf in @(Get-ChildItem -LiteralPath $tmpDir -File -Force -ErrorAction SilentlyContinue)) {
                    if ($rf.Name -notmatch '^(?:temp_image_(\d{13})\..+|cline-remote-.+\.md)$') { continue }
                    if ($liveRefs.Contains($rf.Name)) { continue }
                    $rfTsMs = if ($Matches[1]) { [long]$Matches[1] } else { ConvertTo-UnixTimeMilliseconds $rf.LastWriteTimeUtc }
                    if ($rfTsMs -ge $winStart -and $rfTsMs -le $winEnd) {
                        $overlapsLive = $false
                        foreach ($live in $currentMap.Values) {
                            if ($rfTsMs -ge ([long]$live.startedAtMs - 5000L) -and $rfTsMs -le ([long]$live.endedAtMs + 60000L)) { $overlapsLive = $true; break }
                        }
                        if (-not $overlapsLive) { [void]$toDeleteAbs.Add($rf.FullName) }
                    }
                }
            }
        }
    }

    # 4) 残存履歴が 0 件の場合（全履歴削除直後・起動時初期化・定期同期）は data/tmp/cline および data/tmp 直下の不要一時物を一掃
    $isImmediateSweep = ($removedEntries.Count -gt 0) -or $SessionEnding.IsPresent -or (-not $codeState.IsRunning)
    $recentGuardUtc   = (Get-Date).ToUniversalTime().AddSeconds(-10)
    if ($currentMap.Count -eq 0) {
        if (Test-Path -LiteralPath $clineTmpDir -PathType Container) {
            foreach ($f in @(Get-ChildItem -LiteralPath $clineTmpDir -Force -ErrorAction SilentlyContinue)) {
                if (-not $isImmediateSweep -and ($f.LastWriteTimeUtc -ge $recentGuardUtc -or $f.CreationTimeUtc -ge $recentGuardUtc)) { continue }
                [void]$toDeleteAbs.Add($f.FullName)
            }
        }
        foreach ($item in @(Get-ChildItem -LiteralPath $tmpDir -Force -ErrorAction SilentlyContinue)) {
            if ($item.FullName -ieq $clineTmpDir) { continue }
            if (Test-IsProtectedRootTmpEntry -Item $item -TmpDir $tmpDir -UpdateTmpDir $updateTmpDir -NpmCacheDir $npmCacheDir -CodeState $codeState -LiveRefs $liveRefs) { continue }
            if (-not $isImmediateSweep -and ($item.LastWriteTimeUtc -ge $recentGuardUtc -or $item.CreationTimeUtc -ge $recentGuardUtc)) { continue }
            [void]$toDeleteAbs.Add($item.FullName)
        }
    }
    elseif ($SessionEnding.IsPresent -or (-not $codeState.IsRunning)) {
        # 5) 履歴残存時のセッション終了・非稼働時残骸回収（未参照かつロック解放済みのセッション一時物のみ）
        foreach ($item in @(Get-ChildItem -LiteralPath $tmpDir -Force -ErrorAction SilentlyContinue)) {
            if ($item.FullName -ieq $clineTmpDir) { continue }
            if (Test-IsProtectedRootTmpEntry -Item $item -TmpDir $tmpDir -UpdateTmpDir $updateTmpDir -NpmCacheDir $npmCacheDir -CodeState $codeState -LiveRefs $liveRefs) { continue }
            $isSessionArtifact = ($item.Name -imatch '^vscode-') -or
                ($item.Name -in @('__pycache__', 'chrome-debug-profile', 'system-commandline-sentinel-files', 'chrome_installer.log')) -or
                (-not $item.PSIsContainer -and ($item.Name -imatch '^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\.tmp$'))
            if ($isSessionArtifact) {
                [void]$toDeleteAbs.Add($item.FullName)
            }
        }
    }

    $deletedTmpCount = 0
    foreach ($absPath in $toDeleteAbs) {
        if ($absPath -ieq $updateTmpDir -or (Test-PathWithinBaseDirectory -CandidatePath $absPath -BaseDirectory $updateTmpDir)) { continue }
        if ($absPath -ieq $npmCacheDir -or (Test-PathWithinBaseDirectory -CandidatePath $absPath -BaseDirectory $npmCacheDir)) { continue }
        if (Test-TmpPathReferencedByLiveHistory -CandidateAbsPath $absPath -TmpDir $tmpDir -LiveRefs $liveRefs) { continue }
        if (Test-IsPortableFileLocked $absPath) { continue }
        $res = Remove-PortablePathSafely -TargetPath $absPath -AllowedBaseDirectory $tmpDir -MaxAttempts 1
        if ($res.Deleted) { $deletedTmpCount++ }
    }

    if ($currentMap.Count -eq 0 -and (Test-Path -LiteralPath $clineTmpDir -PathType Container)) {
        if (@(Get-ChildItem -LiteralPath $clineTmpDir -Force -ErrorAction SilentlyContinue).Count -eq 0) {
            [void](Remove-PortablePathSafely -TargetPath $clineTmpDir -AllowedBaseDirectory $tmpDir -MaxAttempts 1)
        }
    }

    Write-ClineHistoryTmpIndex -EntriesMap $currentMap
    if (-not $Silent -and $deletedTmpCount -gt 0) {
        Write-Host "[整理] 削除された Cline 履歴に該当する data\tmp ファイルを削除しました ($deletedTmpCount 件)"
    }
    return [pscustomobject]@{ RemovedHistoryCount = $removedEntries.Count; DeletedTmpCount = $deletedTmpCount }
}

function Start-ClineHistoryTmpWatcher {
    $modDir = if ($modulesRoot) { $modulesRoot } elseif ($sourceRoot) { Join-Path $sourceRoot 'modules' } else { $PSScriptRoot }
    $watcherScript = Join-Path $modDir 'Watch-ClineHistoryTmp.ps1'
    if (-not (Test-Path -LiteralPath $watcherScript -PathType Leaf)) { return }

    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName         = Join-Path $PSHOME 'powershell.exe'
    $psi.Arguments        = '-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ' + (ConvertTo-NativeArgument $watcherScript)
    $psi.WorkingDirectory = $env:SystemRoot
    $psi.UseShellExecute  = $false
    $psi.CreateNoWindow   = $true
    Set-PortableChildEnvironment -Info $psi -ExtraEnvironment @{
        PORTABLE_WATCH_ROOT    = [IO.Path]::GetFullPath($root)
        PORTABLE_WATCH_MODULES = [IO.Path]::GetFullPath($modDir)
    }
    try {
        $p = [Diagnostics.Process]::Start($psi)
        if ($null -ne $p) { $p.Dispose() }
    }
    catch {}
}
