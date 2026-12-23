# ============================================================
# Watch-ClineHistoryTmp.ps1
# VSCode 稼働中の Cline 履歴削除をリアルタイム検知し該当 data\tmp を同時削除
# ============================================================
$ErrorActionPreference = 'Stop'
$root        = $env:PORTABLE_WATCH_ROOT
$modulesRoot = $env:PORTABLE_WATCH_MODULES
if ([string]::IsNullOrWhiteSpace($root) -or [string]::IsNullOrWhiteSpace($modulesRoot)) { exit 0 }
if (-not (Test-Path -LiteralPath $root -PathType Container)) { exit 0 }

$data  = Join-Path $root 'data'
$code  = Join-Path $root 'Code.exe'
$cline = Join-Path $data 'home\.cline'

foreach ($mod in @('Common-Helpers.ps1', 'Get-PortableMetadata.ps1', 'Cleanup-PortableArtifacts.ps1')) {
    $modPath = Join-Path $modulesRoot $mod
    if (-not (Test-Path -LiteralPath $modPath -PathType Leaf)) { exit 0 }
    . ([scriptblock]::Create([IO.File]::ReadAllText($modPath, [Text.Encoding]::UTF8)))
}

$sha = [Security.Cryptography.SHA256]::Create()
try {
    $hashBytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(([IO.Path]::GetFullPath($root)).ToLowerInvariant()))
    $mutexKey  = ([BitConverter]::ToString($hashBytes)).Replace('-', '').Substring(0, 24)
}
finally { $sha.Dispose() }

$createdNew = $false
$mutex = New-Object Threading.Mutex($true, "Local\VSCodeClinePortable-HistoryWatcher-$mutexKey", [ref]$createdNew)
if (-not $createdNew) {
    $mutex.Dispose()
    exit 0
}

$watchers = New-Object Collections.Generic.List[IO.FileSystemWatcher]
$subs     = New-Object Collections.Generic.List[object]
$global:PortableHistoryDirty = $true

try {
    foreach ($watchDir in @(
        (Join-Path $cline 'data'),
        (Join-Path $data 'user-data\User\globalStorage\saoudrizwan.claude-dev')
    )) {
        [void][IO.Directory]::CreateDirectory($watchDir)
        $fsw = New-Object IO.FileSystemWatcher($watchDir)
        $fsw.IncludeSubdirectories = $true
        $fsw.NotifyFilter = [IO.NotifyFilters]::FileName -bor [IO.NotifyFilters]::DirectoryName -bor [IO.NotifyFilters]::LastWrite
        foreach ($ev in @('Created', 'Changed', 'Deleted', 'Renamed')) {
            $subs.Add((Register-ObjectEvent -InputObject $fsw -EventName $ev -Action { $global:PortableHistoryDirty = $true }))
        }
        $fsw.EnableRaisingEvents = $true
        $watchers.Add($fsw)
    }

    $graceWatch = [Diagnostics.Stopwatch]::StartNew()
    $pollWatch  = [Diagnostics.Stopwatch]::StartNew()
    $seenCode   = $false
    while ($true) {
        $shouldSync = $false
        if ($global:PortableHistoryDirty) {
            Start-Sleep -Milliseconds 1000
            $global:PortableHistoryDirty = $false
            $shouldSync = $true
        }
        elseif ($pollWatch.ElapsedMilliseconds -ge 3000) {
            $shouldSync = $true
        }

        if ($shouldSync) {
            $pollWatch.Restart()
            try { [void](Sync-ClineHistoryTmpCleanup -Silent -ActiveWatch) } catch {}
        }

        $running = @(Get-RunningPortableProcesses $root)
        if ($running.Count -gt 0) {
            $seenCode = $true
        }
        elseif ($seenCode -or $graceWatch.Elapsed.TotalSeconds -ge 15) {
            if ($seenCode) { Start-Sleep -Milliseconds 300 }
            try { [void](Sync-ClineHistoryTmpCleanup -Silent -SessionEnding) } catch {}
            break
        }
        Start-Sleep -Milliseconds 1000
    }
}
finally {
    foreach ($s in $subs) {
        try { Unregister-Event -SubscriptionId $s.Id -ErrorAction SilentlyContinue } catch {}
        try { Remove-Job -Id $s.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    foreach ($w in $watchers) {
        try { $w.EnableRaisingEvents = $false; $w.Dispose() } catch {}
    }
    try { $mutex.ReleaseMutex() } catch {}
    $mutex.Dispose()
}
