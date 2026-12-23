# Run with Windows PowerShell 5.1; no external test framework required.
$ErrorActionPreference = 'Stop'
$modulesRoot = $PSScriptRoot
$sourceRoot  = Split-Path -LiteralPath $modulesRoot
$repoParent  = Split-Path -LiteralPath $sourceRoot
foreach ($name in @('Common-Helpers.ps1', 'Initialize-Portable.ps1', 'Install-PortableEnvironment.ps1', 'Set-PortableJapanese.ps1', 'Install-PortableGit.ps1')) {
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot $name), [Text.Encoding]::UTF8)))
}
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }

$vscodeDir   = Join-Path $repoParent 'VSCode'
$hadVSCode   = Test-Path -LiteralPath $vscodeDir
$testTmpBase = Join-Path $vscodeDir 'data\tmp'
[void][IO.Directory]::CreateDirectory($testTmpBase)
$sandbox = Join-Path $testTmpBase ('portable-tests-' + [guid]::NewGuid().ToString('N'))
$data = Join-Path $sandbox 'data'
$root = $sandbox
$code = Join-Path $root 'Code.exe'
$cline = Join-Path $data 'home\.cline'

try {
    # 1. Verify src and src\modules structure and UTF-8 (no BOM) + CRLF encoding consistency
    $looseFiles = @(Get-ChildItem -LiteralPath $sourceRoot -File | Where-Object { $_.Name -ine 'Start-VSCodeCline_Portable.cmd' })
    Assert ($looseFiles.Count -eq 0) 'src root must contain only Start-VSCodeCline_Portable.cmd'
    Assert (Test-Path -LiteralPath (Join-Path $modulesRoot 'start-mcp.js') -PathType Leaf) 'start-mcp.js missing in src\modules'
    Assert (Test-Path -LiteralPath (Join-Path $modulesRoot 'verify-mcp.js') -PathType Leaf) 'verify-mcp.js missing in src\modules'
    Assert (Test-Path -LiteralPath (Join-Path $modulesRoot 'playwright-mcp-snapshot.md') -PathType Leaf) 'Rule template missing in src\modules'
    foreach ($srcFile in (Get-ChildItem -LiteralPath $sourceRoot -Recurse -File)) {
        $rawBytes = [IO.File]::ReadAllBytes($srcFile.FullName)
        $hasUtf8Bom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
        Assert (-not $hasUtf8Bom) "UTF-8 BOM must not be present: $($srcFile.Name)"
        $utf8Strict = New-Object Text.UTF8Encoding($false, $true)
        $decodedText = $utf8Strict.GetString($rawBytes)
        Assert (([regex]::Matches($decodedText, "(?<!`r)`n")).Count -eq 0) "LF-only line endings found (must be CRLF): $($srcFile.Name)"
    }
    Write-Host '[PASS] Directory structure and UTF-8 (no BOM) + CRLF consistency'

    $extension = Join-Path $data 'extensions\ms-ceintl.vscode-language-pack-ja-1.0.0'
    [void][IO.Directory]::CreateDirectory((Join-Path $extension 'translations'))
    [IO.File]::WriteAllText((Join-Path $extension 'translations\main.i18n.json'), '{}')
    Write-PortableJson (Join-Path $extension 'package.json') @{
        name = 'vscode-language-pack-ja'; publisher = 'MS-CEINTL'; version = '1.0.0'
        __metadata = @{ id = 'test-uuid' }
        contributes = @{ localizations = @(@{ languageId = 'ja'; localizedLanguageName = 'Japanese'; translations = @(@{ id = 'vscode'; path = './translations/main.i18n.json' }) }) }
    }
    function Get-InstalledExtensionVersion { return '1.0.0' }
    Set-PortableJapanese
    $cachePath = Join-Path $data 'user-data\languagepacks.json'
    $cache = [IO.File]::ReadAllText($cachePath) | ConvertFrom-Json
    Assert ($cache.ja.translations.vscode -eq (Join-Path $extension 'translations\main.i18n.json')) 'Fresh install: incorrect translation path'
    Assert ($cache.ja.extensions[0].extensionIdentifier.uuid -eq 'test-uuid') 'UUID lost'
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $expected = ([BitConverter]::ToString($md5.ComputeHash([Text.Encoding]::UTF8.GetBytes('test-uuid1.0.0')))).Replace('-', '').ToLowerInvariant() }
    finally { $md5.Dispose() }
    Assert ($cache.ja.hash -eq $expected) 'Incorrect VS Code cache hash'
    Set-PortableProperty $cache 'fr' ([pscustomobject]@{ label = 'Keep me' })
    $cache.ja.translations.vscode = 'Z:\old-drive\main.i18n.json'
    Write-PortableJson $cachePath $cache
    Set-PortableJapanese
    $cache = [IO.File]::ReadAllText($cachePath) | ConvertFrom-Json
    Assert ($cache.fr.label -eq 'Keep me') 'Other language was overwritten'
    Assert (Test-Path -LiteralPath $cache.ja.translations.vscode) 'Drive relocation was not repaired'
    $before = [IO.File]::ReadAllText($cachePath)
    Set-PortableJapanese
    Assert ([IO.File]::ReadAllText($cachePath) -ceq $before) 'Cache preparation is not idempotent'
    Write-Host '[PASS] Japanese cache: fresh install, hash, drive relocation, preservation, idempotency'

    # Verify the real ZIP extraction/copy/hash logic without an Internet download.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $fixture = Join-Path $sandbox 'git-fixture'
    [void][IO.Directory]::CreateDirectory((Join-Path $fixture 'cmd'))
    [IO.File]::WriteAllText((Join-Path $fixture 'cmd\git.exe'), 'fixture')
    $zip = Join-Path $sandbox 'fixture.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($fixture, $zip)
    $script:fixtureHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    function Initialize-NetworkConfig {}
    function Get-PortableCodeArchitecture { return @{ Arch = 'x64' } }
    function Invoke-RestMethod {
        return @{ assets = @(@{ name = 'MinGit-1.2.3-64-bit.zip'; digest = 'sha256:' + $script:fixtureHash; browser_download_url = 'https://fixture.invalid/git.zip' }) }
    }
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot 'Update-VSCodeOnline.ps1'), [Text.Encoding]::UTF8)))
    # Restore only the downloader mock after loading the real ZIP helper.
    function Save-UrlToFile($Url, $DestinationPath) {
        [void][IO.Directory]::CreateDirectory((Split-Path -LiteralPath $DestinationPath))
        [IO.File]::Copy($zip, $DestinationPath, $true)
    }
    # Intercept native execution in this test using DI probe handler; the live smoke test uses git.exe.
    $script:PortableGitProbeHandler = {
        param([string]$ExePath, [int]$Attempts)
        return [pscustomobject]@{
            Success           = $true
            Version           = 'git version fixture'
            ExitCode          = 0
            Win32ErrorCode    = 0
            IsPolicyBlocked   = $false
            DiagnosticMessage = ''
        }
    }
    try {
        Install-PortableGit
        Assert (Test-Path -LiteralPath (Join-Path $data 'tools\git\cmd\git.exe')) 'Git was not installed'
        $info = New-Object Diagnostics.ProcessStartInfo
        $originalPath = $env:PATH
        Set-PortableGitEnvironment $info
        Assert ($info.EnvironmentVariables['PATH'].StartsWith((Join-Path $data 'tools\git\cmd') + ';')) 'Child PATH was not configured'
        Assert ($env:PATH -ceq $originalPath) 'Parent PATH was changed'
        function Invoke-RestMethod { throw 'An existing installation must not access the network' }
        Install-PortableGit
        $data = Join-Path $sandbox 'bad-hash-data'
        function Invoke-RestMethod { return @{ assets = @(@{ name = 'MinGit-1.2.3-64-bit.zip'; digest = 'sha256:' + ('0' * 64); browser_download_url = 'https://fixture.invalid/git.zip' }) } }
        $rejected = $false
        try { Install-PortableGit } catch { $rejected = $_.Exception.Message -like '*SHA-256*' }
        Assert $rejected 'Invalid Git hash was not rejected'
        Assert (-not (Test-Path -LiteralPath (Join-Path $data 'tools\git\cmd\git.exe'))) 'Invalid Git archive was installed'
        Write-Host '[PASS] Git: ZIP install, child-only PATH, offline reuse, SHA-256 rejection'
    }
    finally {
        $script:PortableGitProbeHandler = $null
        $script:PortableGitState        = $null
    }

    # 4. Verify portable isolation, global rules deployment, legacy cline migration, child env
    $sandboxData = Join-Path $sandbox 'data'
    $data = $sandboxData
    $cline = Join-Path $data 'home\.cline'
    $legacyDir = Join-Path $data 'cline\data\settings'
    [void][IO.Directory]::CreateDirectory($legacyDir)
    [IO.File]::WriteAllText((Join-Path $legacyDir 'legacy.json'), '{}')

    [void][IO.Directory]::CreateDirectory((Join-Path $data 'tools\git\cmd'))
    [void][IO.Directory]::CreateDirectory((Join-Path $data 'tools\git\usr\bin'))
    [void][IO.Directory]::CreateDirectory((Join-Path $data 'tools\git\etc'))
    [IO.File]::WriteAllText((Join-Path $data 'tools\git\cmd\git.exe'), 'fixture')
    [IO.File]::WriteAllText((Join-Path $data 'tools\git\usr\bin\ssh.exe'), 'fixture')
    [IO.File]::WriteAllText((Join-Path $data 'tools\git\etc\gitconfig'), "[include]`r`n`tpath = C:/Program Files/Git/etc/gitconfig`r`n")

    Initialize-Portable

    Assert (Test-Path -LiteralPath (Join-Path $cline 'data\settings\legacy.json') -PathType Leaf) 'Legacy cline data was not migrated'
    $deployedRule = Join-Path $cline 'rules\playwright-mcp-snapshot.md'
    Assert (Test-Path -LiteralPath $deployedRule -PathType Leaf) 'playwright-mcp-snapshot.md was not deployed to .cline\rules'
    Assert ([IO.File]::ReadAllText($deployedRule, [Text.Encoding]::UTF8) -ceq [IO.File]::ReadAllText((Join-Path $modulesRoot 'playwright-mcp-snapshot.md'), [Text.Encoding]::UTF8)) 'Rule content mismatch'

    $childInfo = New-Object Diagnostics.ProcessStartInfo
    $childInfo.EnvironmentVariables['OneDrive'] = 'C:\HostOneDrive'
    $origUserProfile = $env:USERPROFILE
    Set-PortableChildEnvironment -Info $childInfo -IncludeGitPath

    Assert ($childInfo.EnvironmentVariables['USERPROFILE'] -eq (Join-Path $data 'home')) 'Child USERPROFILE not isolated'
    Assert ($childInfo.EnvironmentVariables['CLINE_DIR'] -eq $cline) 'Child CLINE_DIR does not match home\.cline'
    Assert ($childInfo.EnvironmentVariables['GCM_CREDENTIAL_STORE'] -eq 'dpapi') 'GCM store not set to dpapi'
    Assert (-not $childInfo.EnvironmentVariables.ContainsKey('OneDrive')) 'OneDrive variable was not stripped'
    Assert ($childInfo.EnvironmentVariables['PATH'].StartsWith((Join-Path $data 'tools\git\cmd') + ';' + (Join-Path $data 'tools\bin') + ';')) 'Child PATH order incorrect'
    Assert ($env:USERPROFILE -ceq $origUserProfile) 'Parent USERPROFILE was mutated'
    $vsSettings = [IO.File]::ReadAllText((Join-Path $data 'user-data\User\settings.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json
    Assert ($vsSettings.'extensions.autoUpdate' -eq $false) 'extensions.autoUpdate was not disabled by default'
    Write-Host '[PASS] Modules layout, .cline\rules deployment, legacy migration, and full portable isolation'

    # 5. Verify multi-version Cline exFAT MCP compatibility patch and Set-PortableMcpSettings
    $clineVariants = [ordered]@{
        '4.1.26' = @{
            Source   = 'async function Ok(t){let e=aA.join(t,JA.mcpSettings),r=`${e}.tmp.${process.pid}.${Date.now()}`;try{await db.default.writeFile(r,JSON.stringify({mcpServers:{}},null,2),{encoding:"utf8",flag:"wx"}),await db.default.link(r,e)}catch(i){if(i.code!=="EEXIST")throw i}finally{await db.default.unlink(r).catch(()=>{})}return e}'
            Expected = 'await db.default.copyFile(r,e,1)'
            Patched  = $true
        }
        '4.1.27' = @{
            Source   = 'async function Dk(t){let e=oA.join(t,ey.mcpSettings),r=`${e}.tmp.${process.pid}.${Date.now()}`;try{await cb.default.writeFile(r,JSON.stringify({mcpServers:{}},null,2),{encoding:"utf8",flag:"wx"}),await cb.default.link(r,e)}catch(i){if(i.code!=="EEXIST")throw i}finally{await cb.default.unlink(r).catch(()=>{})}return e}'
            Expected = 'await cb.default.copyFile(r,e,1)'
            Patched  = $true
        }
        '4.99.0' = @{
            Source   = 'const z9=async n=>{const a=(0,p1.join)(n,G2.mcpSettings);const b=`${a}.tmp.${process.pid}`;try{await (0,fs1.writeFile)(b,"{}",{encoding:"utf-8",flag:"wx"});await (0,fs1.link)(b,a)}catch(c){if(c.code!=="EEXIST")throw c}finally{await (0,fs1.unlink)(b).catch(()=>{})}return a}'
            Expected = 'await (0,fs1.copyFile)(b,a,1)'
            Patched  = $true
        }
        '5.0.0'  = @{
            Source   = 'async function Up(t){let e=oA.join(t,ey.mcpSettings);await cb.default.writeFile(e,"{}",{encoding:"utf8",flag:"wx"}).catch(i=>{if(i.code!=="EEXIST")throw i});return e}'
            Expected = 'await cb.default.writeFile(e,"{}",{encoding:"utf8",flag:"wx"})'
            Patched  = $false
        }
    }
    foreach ($ver in $clineVariants.Keys) {
        $extFolder = Join-Path $data ("extensions\saoudrizwan.claude-dev-$ver")
        [void][IO.Directory]::CreateDirectory((Join-Path $extFolder 'dist'))
        Write-PortableJson (Join-Path $extFolder 'package.json') @{ publisher = 'saoudrizwan'; name = 'claude-dev'; version = $ver }
        [IO.File]::WriteAllText((Join-Path $extFolder 'dist\extension.js'), $clineVariants[$ver].Source, (New-Object Text.UTF8Encoding($false)))
    }
    Repair-ClineMcpExfat -Force
    $snapshotsAfterFirst = @{}
    foreach ($ver in $clineVariants.Keys) {
        $bundlePath = Join-Path $data ("extensions\saoudrizwan.claude-dev-$ver\dist\extension.js")
        $afterText  = [IO.File]::ReadAllText($bundlePath, [Text.Encoding]::UTF8)
        $snapshotsAfterFirst[$ver] = $afterText
        Assert ($afterText.Contains($clineVariants[$ver].Expected)) "Cline $ver was not expectedly handled"
        $backupFolder = Join-Path $cline ("compatibility\backups\saoudrizwan.claude-dev-$ver")
        if ($clineVariants[$ver].Patched) {
            Assert (-not $afterText.Contains('.link(')) "Cline $ver still contains .link("
            Assert (Test-Path -LiteralPath $backupFolder -PathType Container) "Backup missing for Cline $ver"
        }
        else {
            Assert ($afterText -ceq $clineVariants[$ver].Source) "Upstream-fixed Cline $ver should remain untouched"
            Assert (-not (Test-Path -LiteralPath $backupFolder)) "Unnecessary backup created for Cline $ver"
        }
    }
    Repair-ClineMcpExfat -Force
    foreach ($ver in $clineVariants.Keys) {
        $bundlePath = Join-Path $data ("extensions\saoudrizwan.claude-dev-$ver\dist\extension.js")
        Assert ([IO.File]::ReadAllText($bundlePath, [Text.Encoding]::UTF8) -ceq $snapshotsAfterFirst[$ver]) "Repair-ClineMcpExfat not idempotent for $ver"
    }

    $mcpDir = Join-Path $cline 'mcp\playwright'
    [void][IO.Directory]::CreateDirectory($mcpDir)
    [IO.File]::WriteAllText((Join-Path $mcpDir 'start-mcp.js'), '// stub', (New-Object Text.UTF8Encoding($false)))
    $mcpSettingsPath = Join-Path $cline 'data\settings\cline_mcp_settings.json'
    [IO.File]::WriteAllText($mcpSettingsPath, '', (New-Object Text.UTF8Encoding($false)))
    Set-PortableMcpSettings
    $mcpJson = [IO.File]::ReadAllText($mcpSettingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    Assert ($mcpJson.mcpServers.playwright.command -eq $code) 'Set-PortableMcpSettings did not set command from empty file'
    Assert ($mcpJson.mcpServers.playwright.cwd -eq $mcpDir) 'Set-PortableMcpSettings did not set cwd'
    Assert (-not $mcpJson.mcpServers.playwright.env.PSObject.Properties['PLAYWRIGHT_BROWSERS_PATH']) 'PLAYWRIGHT_BROWSERS_PATH should not be set'
    Assert ($mcpJson.mcpServers.playwright.env.PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD -eq '1') 'PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD missing'

    Set-PortableProperty $mcpJson.mcpServers 'otherServer' ([pscustomobject]@{ type = 'stdio'; command = 'node' })
    Set-PortableProperty $mcpJson.mcpServers.playwright 'command' 'Z:\old\Code.exe'
    Set-PortableProperty $mcpJson.mcpServers.playwright.env 'PLAYWRIGHT_BROWSERS_PATH' 'Z:\legacy\browsers'
    Set-PortableProperty $mcpJson.mcpServers.playwright 'autoApprove' @('browser_navigate')
    Write-PortableJson $mcpSettingsPath $mcpJson
    Set-PortableMcpSettings
    $mcpJson2 = [IO.File]::ReadAllText($mcpSettingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    Assert ($mcpJson2.mcpServers.playwright.command -eq $code) 'Relocated command was not repaired'
    Assert (-not $mcpJson2.mcpServers.playwright.env.PSObject.Properties['PLAYWRIGHT_BROWSERS_PATH']) 'Legacy PLAYWRIGHT_BROWSERS_PATH was not removed'
    Assert ($mcpJson2.mcpServers.playwright.env.PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD -eq '1') 'PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD missing after repair'
    Assert ($mcpJson2.mcpServers.playwright.autoApprove[0] -eq 'browser_navigate') 'autoApprove was lost'
    Assert ($mcpJson2.mcpServers.otherServer.command -eq 'node') 'Custom MCP server was lost'
    Write-Host '[PASS] Multi-version Cline MCP exFAT fix (4.1.26/4.1.27/future/upstream) and MCP settings resilience'

    # 6. Verify unpinned MCP policy, local Edge resolver, and 4-component metadata
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot 'Get-PortableMetadata.ps1'), [Text.Encoding]::UTF8)))
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot 'Install-FromLocalPackage.ps1'), [Text.Encoding]::UTF8)))
    $installEnvSource = [IO.File]::ReadAllText((Join-Path $modulesRoot 'Install-PortableEnvironment.ps1'), [Text.Encoding]::UTF8)
    $readmeSource = [IO.File]::ReadAllText((Join-Path $repoParent 'README.md'), [Text.Encoding]::UTF8)
    $startMcpSource = [IO.File]::ReadAllText((Join-Path $modulesRoot 'start-mcp.js'), [Text.Encoding]::UTF8)
    $verifyMcpSource = [IO.File]::ReadAllText((Join-Path $modulesRoot 'verify-mcp.js'), [Text.Encoding]::UTF8)
    Assert (-not $installEnvSource.Contains('0.0.85')) 'Hardcoded 0.0.85 pin still present in Install-PortableEnvironment.ps1'
    Assert (-not $readmeSource.Contains('0.0.85')) 'Hardcoded 0.0.85 pin restriction still present in README.md'
    Assert (-not $installEnvSource.Contains('Install-PortableChromium')) 'Install-PortableChromium still present'
    Assert (-not $startMcpSource.Contains('chromium.executablePath')) 'start-mcp.js still uses chromium.executablePath()'
    Assert ($startMcpSource.Contains("'--browser', 'msedge'")) 'start-mcp.js must default to --browser msedge'
    Assert ($verifyMcpSource.Contains("channel: 'msedge'")) 'verify-mcp.js must launch msedge channel'

    $resolvedEdge = Get-LocalEdgeExecutablePath
    Assert ($resolvedEdge -and (Test-Path -LiteralPath $resolvedEdge -PathType Leaf)) 'Get-LocalEdgeExecutablePath failed to find local Edge'

    Assert ((ConvertTo-ComparableGitVersion 'git version 2.56.1.windows.1') -eq '2.56.1.1') 'Comparable Git version (windows.1) mismatch'
    Assert ((ConvertTo-ComparableGitVersion 'v2.56.1.windows.2') -eq '2.56.1.2') 'Comparable Git version (windows.2) mismatch'
    Assert ((ConvertTo-ComparableGitVersion 'MinGit-2.56.1-64-bit.zip') -eq '2.56.1.1') 'Comparable Git version (MinGit 3-part) mismatch'
    Assert ((Compare-VersionString (ConvertTo-ComparableGitVersion '2.56.1.windows.1') (ConvertTo-ComparableGitVersion '2.56.1.windows.2')) -lt 0) 'Git windows.1 -> windows.2 comparison failed'

    [void][IO.Directory]::CreateDirectory((Join-Path $mcpDir 'node_modules\@playwright\mcp'))
    [IO.File]::WriteAllText((Join-Path $mcpDir 'node_modules\@playwright\mcp\cli.js'), '// cli', (New-Object Text.UTF8Encoding($false)))
    Write-PortableJson (Join-Path $mcpDir 'node_modules\@playwright\mcp\package.json') @{ name = '@playwright/mcp'; version = '0.0.86' }
    Assert ((Get-InstalledPlaywrightMcpVersion) -eq '0.0.86') 'Get-InstalledPlaywrightMcpVersion failed'

    Write-PortableJson (Join-Path $data 'tools\git\portable-install.json') @{ version = 'git version 2.56.1.windows.1'; sha256 = ('a' * 64); asset = 'MinGit-2.56.1-64-bit.zip' }
    $gitInstalled = Get-InstalledPortableGitInfo
    Assert ($gitInstalled.Version -eq '2.56.1.windows.1') 'Get-InstalledPortableGitInfo display version mismatch'
    Assert ($gitInstalled.ComparableVersion -eq '2.56.1.1') 'Get-InstalledPortableGitInfo comparable version mismatch'
    Assert (Test-ZipContainsMinGit $zip) 'Test-ZipContainsMinGit did not detect MinGit fixture archive'
    Write-Host '[PASS] Unpinned MCP policy, local Edge resolver, and 4-component update metadata'

    # 7. Verify Windows KnownFolder (home\AppData\Local) creation & cross-drive terminal env isolation
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\AppData\Local') -PathType Container) 'home\AppData\Local was not created for Edge PathService(112)'
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\AppData\Roaming') -PathType Container) 'home\AppData\Roaming was not created'
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\AppData\LocalLow') -PathType Container) 'home\AppData\LocalLow was not created'
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\Downloads') -PathType Container) 'home\Downloads was not created'
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\Desktop') -PathType Container) 'home\Desktop was not created'

    Remove-Item -LiteralPath (Join-Path $data 'home\AppData\Local') -Recurse -Force
    $kfProbeCmd = '[Console]::OutputEncoding = [Text.Encoding]::UTF8; Write-Output ([Environment]::GetFolderPath("LocalApplicationData"))'
    $kfEncoded  = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($kfProbeCmd))
    $kfPsi      = New-Object Diagnostics.ProcessStartInfo
    $kfPsi.FileName = Join-Path $PSHOME 'powershell.exe'
    $kfPsi.Arguments = "-NoLogo -NoProfile -NonInteractive -EncodedCommand $kfEncoded"
    $kfPsi.UseShellExecute = $false
    $kfPsi.RedirectStandardOutput = $true
    Set-PortableChildEnvironment -Info $kfPsi
    Assert (Test-Path -LiteralPath (Join-Path $data 'home\AppData\Local') -PathType Container) 'Set-PortableChildEnvironment did not recreate home\AppData\Local'
    Assert ($kfPsi.EnvironmentVariables['npm_config_update_notifier'] -eq 'false') 'npm_config_update_notifier not set to false'
    $kfProc = [Diagnostics.Process]::Start($kfPsi)
    try {
        $kfResolved = ($kfProc.StandardOutput.ReadToEnd()).Trim()
        [void]$kfProc.WaitForExit(10000)
        Assert ($kfResolved -ieq (Join-Path $data 'home\AppData\Local')) "Child KnownFolder LocalApplicationData mismatch: $kfResolved"
    }
    finally { $kfProc.Dispose() }

    $vsTermSettings = ([IO.File]::ReadAllText((Join-Path $data 'user-data\User\settings.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json).'terminal.integrated.env.windows'
    if ((Join-Path $data 'home') -match '^([A-Za-z]:)(\\.*)$') {
        Assert ($vsTermSettings.HOMEDRIVE -ieq $Matches[1]) 'Terminal HOMEDRIVE not isolated'
        Assert ($vsTermSettings.HOMEPATH  -ieq $Matches[2]) 'Terminal HOMEPATH not isolated'
    }
    Assert ($vsTermSettings.TMPDIR -eq (Join-Path $data 'tmp')) 'Terminal TMPDIR not isolated'
    Write-Host '[PASS] Windows KnownFolder (PathService key 112) profile layout and cross-drive terminal isolation'

    # 8. Verify Write-Progress integration, ParentId hierarchy, sanitizing, exception cleanup, and UTF-8 stream relay
    $global:progressEvents = New-Object Collections.Generic.List[object]
    $script:PortableProgressHandler = {
        param(
            [int]$Id = 0,
            [int]$ParentId = -1,
            [string]$Activity = '',
            [string]$Status = '',
            [int]$PercentComplete = -1,
            [switch]$Completed
        )
        $global:progressEvents.Add([pscustomobject]@{
            Id              = $Id
            ParentId        = $ParentId
            Activity        = $Activity
            Status          = $Status
            PercentComplete = $PercentComplete
            Completed       = [bool]$Completed
        })
    }
    $env:PORTABLE_FORCE_PROGRESS = '1'
    try {
        $cleanText = Format-PortableProgressText ("`r`n" + [char]0x1B + "[31mInjected" + [char]0x1B + "[0m`tLine")
        Assert ($cleanText -ceq 'Injected Line') 'Format-PortableProgressText failed to strip ANSI/control chars'

        Write-PortableStage 1 'Stage test'
        $procPsi = New-Object Diagnostics.ProcessStartInfo
        $procPsi.FileName = Join-Path $PSHOME 'powershell.exe'
        $procPsi.Arguments = '-NoLogo -NoProfile -NonInteractive -Command "[Console]::OutputEncoding=[Text.Encoding]::UTF8; Write-Output ''Stream relay test OK''"'
        $procPsi.UseShellExecute = $false
        $procPsi.RedirectStandardOutput = $true
        $procPsi.RedirectStandardError = $true
        $procPsi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $procPsi.StandardErrorEncoding = [Text.Encoding]::UTF8
        $testProc = [Diagnostics.Process]::Start($procPsi)
        try {
            $capturedOut = Wait-PortableProcess -Process $testProc -Activity 'Process test' -PassThruStandardOutput
            Assert ($capturedOut.Trim() -ceq 'Stream relay test OK') "Async stream capture mismatch: $capturedOut"
        }
        finally {
            $testProc.Dispose()
            Complete-PortableStage
        }

        Assert (@($global:progressEvents | Where-Object { $_.Id -eq 10 -and -not $_.Completed }).Count -ge 1) 'Stage Write-Progress (Id=10) not emitted'
        Assert (@($global:progressEvents | Where-Object { $_.Id -eq 11 -and $_.ParentId -eq 10 -and -not $_.Completed }).Count -ge 1) 'Child process Write-Progress (Id=11, ParentId=10) not emitted'
        Assert (@($global:progressEvents | Where-Object { $_.Id -eq 11 -and $_.Completed }).Count -ge 1) 'Child process Write-Progress (Id=11) not completed'
        Assert (@($global:progressEvents | Where-Object { $_.Id -eq 10 -and $_.Completed }).Count -ge 1) 'Stage Write-Progress (Id=10) not completed'
        Assert ($script:ActiveProgressIds.Count -eq 0) 'ActiveProgressIds must be empty after completion'
        Write-Host '[PASS] Write-Progress lifecycle, hierarchy, ANSI sanitization, and stream relay'
    }
    finally {
        $env:PORTABLE_FORCE_PROGRESS = $null
        $script:PortableProgressHandler = $null; $global:progressEvents = $null
    }

    # 9. Verify Code Integrity policy block (0xC0E90002 / Win32 4551) fallback to host Git, OpenSSH isolation, and graceful degradation
    Assert (Test-CodeIntegrityBlockedCode -ExitCode -1058471934 -Win32ErrorCode 0) '0xC0E90002 was not recognized as policy block'
    Assert (Test-CodeIntegrityBlockedCode -ExitCode 0 -Win32ErrorCode 4551) 'Win32 error 4551 was not recognized as policy block'
    Assert (-not (Test-CodeIntegrityBlockedCode -ExitCode 1 -Win32ErrorCode 0)) 'Generic exit code 1 should not be treated as policy block'
    $diagHex = Format-ExecutableBlockDiagnostic -ExitCode -1058471934 -Win32ErrorCode 0 -ErrorMessage ''
    Assert ($diagHex.Contains('0xC0E90002')) "Expected 0xC0E90002 in diagnostic, got: $diagHex"

    $mockHostBase = Join-Path $testTmpBase ('mock-host-git-' + [guid]::NewGuid().ToString('N'))
    $mockHostDir  = Join-Path $mockHostBase 'cmd'
    [void][IO.Directory]::CreateDirectory($mockHostDir)
    $mockHostGit  = Join-Path $mockHostDir 'git.exe'
    [IO.File]::WriteAllText($mockHostGit, 'host-git-fixture', (New-Object Text.UTF8Encoding($false)))

    $savedHostPath = $script:HostPath
    $script:HostPath = $mockHostDir
    $script:PortableSignatureCheckHandler = { param([string]$Path) return $true }
    $script:PortableGitProbeHandler = {
        param([string]$ExePath, [int]$Attempts)
        if ($ExePath -ieq $mockHostGit) {
            return [pscustomobject]@{ Success = $true; Version = 'git version 2.56.1.windows.1'; ExitCode = 0; Win32ErrorCode = 0; IsPolicyBlocked = $false; DiagnosticMessage = '' }
        }
        return [pscustomobject]@{ Success = $false; Version = ''; ExitCode = -1058471934; Win32ErrorCode = 0; IsPolicyBlocked = $true; DiagnosticMessage = 'ExitCode=0xC0E90002 (-1058471934)' }
    }
    try {
        Resolve-PortableGitRuntime
        Initialize-PortableGitConfig
        Initialize-PortableSshShims
        Assert ($script:PortableGitState.Mode -eq 'Host') "Expected Host mode, got: $($script:PortableGitState.Mode)"
        Assert ($script:PortableGitState.GitExe -ieq $mockHostGit) 'Host Git executable mismatch'

        $fbPsi = New-Object Diagnostics.ProcessStartInfo
        Set-PortableChildEnvironment -Info $fbPsi -IncludeGitPath
        Assert ($fbPsi.EnvironmentVariables['PATH'].StartsWith($mockHostDir + ';')) 'Host Git cmd dir not prepended to PATH'
        Assert (-not $fbPsi.EnvironmentVariables['PATH'].StartsWith((Join-Path $data 'tools\git\cmd') + ';')) 'Blocked portable git dir must not be prepended'
        if (Get-LocalOpenSshDirectory) {
            $gitSshWrapper = Join-Path $data 'tools\bin\git-ssh.cmd'
            Assert (Test-Path -LiteralPath $gitSshWrapper -PathType Leaf) 'System OpenSSH wrapper git-ssh.cmd was not generated'
            $wrapperText = [IO.File]::ReadAllText($gitSshWrapper, [Text.Encoding]::UTF8)
            Assert ($wrapperText.Contains('UserKnownHostsFile=')) 'System OpenSSH wrapper must isolate UserKnownHostsFile'
            Assert ($fbPsi.EnvironmentVariables['GIT_SSH'] -ieq $gitSshWrapper) 'GIT_SSH was not switched to system OpenSSH wrapper'
        }

        # Both portable and host Git unavailable -> graceful degradation without throwing
        $script:HostPath = Join-Path $sandbox 'empty-host-path'
        $script:PortableSignatureCheckHandler = { param([string]$Path) return $false }
        Resolve-PortableGitRuntime
        Assert ($script:PortableGitState.Mode -eq 'Unavailable') "Expected Unavailable mode, got: $($script:PortableGitState.Mode)"
        $degPsi = New-Object Diagnostics.ProcessStartInfo
        Set-PortableChildEnvironment -Info $degPsi -IncludeGitPath
        Assert (-not $degPsi.EnvironmentVariables['PATH'].Contains((Join-Path $data 'tools\git\cmd'))) 'Unavailable mode must exclude blocked portable git path'
        Write-Host '[PASS] Code Integrity (0xC0E90002) host Git fallback, OpenSSH isolation, and graceful degradation'
    }
    finally {
        if (Test-Path -LiteralPath $mockHostBase) {
            Remove-Item -LiteralPath $mockHostBase -Recurse -Force -ErrorAction SilentlyContinue
        }
        $script:HostPath                      = $savedHostPath
        $script:PortableSignatureCheckHandler = $null
        $script:PortableGitProbeHandler       = $null
        $script:PortableGitState              = $null
    }

    # 10. Verify obsolete VSCode ZIP removal, data\tmp\update folder cleanup, rollback protection, Cline history-linked tmp cleanup, and OWASP A01 boundary checks
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot 'Cleanup-PortableArtifacts.ps1'), [Text.Encoding]::UTF8)))
    Assert (Test-Path -LiteralPath (Join-Path $modulesRoot 'Watch-ClineHistoryTmp.ps1') -PathType Leaf) 'Watch-ClineHistoryTmp.ps1 missing in src\modules'
    Assert ((Get-PortableIsolationPaths).UpdateTmpDir -eq (Join-Path $data 'tmp\update')) 'UpdateTmpDir path mismatch'

    # (a) Obsolete VSCode ZIP archives removed; current and custom archives kept
    [IO.File]::WriteAllText((Join-Path $root 'VSCode-win32-x64-1.98.0.zip'), 'old1')
    [IO.File]::WriteAllText((Join-Path $root 'VSCode-win32-x64-1.99.0.zip'), 'old2')
    [IO.File]::WriteAllText((Join-Path $root 'VSCode-win32-x64-1.100.0.zip'), 'current')
    [IO.File]::WriteAllText((Join-Path $root 'custom-user-archive.zip'), 'keep')
    [void](Remove-ObsoleteVSCodeZipArchives -KeepZipPath (Join-Path $root 'VSCode-win32-x64-1.100.0.zip') -CurrentVersion '1.100.0' -CurrentPlatform 'win32-x64-archive')
    Assert (-not (Test-Path -LiteralPath (Join-Path $root 'VSCode-win32-x64-1.98.0.zip'))) '1.98.0 zip should be deleted'
    Assert (-not (Test-Path -LiteralPath (Join-Path $root 'VSCode-win32-x64-1.99.0.zip'))) '1.99.0 zip should be deleted'
    Assert (Test-Path -LiteralPath (Join-Path $root 'VSCode-win32-x64-1.100.0.zip')) 'Current 1.100.0 zip must be kept'
    Assert (Test-Path -LiteralPath (Join-Path $root 'custom-user-archive.zip')) 'Custom user zip must not be deleted'

    # (b) data\tmp\update whole-folder cleanup, defer flag, data\tmp\cline isolation, and incomplete rollback protection
    $updDir   = (Get-PortableIsolationPaths).UpdateTmpDir
    $clineTmp = Join-Path $data 'tmp\cline'
    [void][IO.Directory]::CreateDirectory((Join-Path $updDir 'portable-npm'))
    [IO.File]::WriteAllText((Join-Path $updDir 'MinGit-2.56.1-64-bit.zip'), 'gitzip')
    [void][IO.Directory]::CreateDirectory($clineTmp)
    [IO.File]::WriteAllText((Join-Path $clineTmp 'large-output-1760000005000-keep1.log'), 'live')

    $script:PortableDeferUpdateTmpCleanup = $true
    try {
        $deferredRes = Clear-PortableUpdateTmp
        Assert $deferredRes.Deferred 'Clear-PortableUpdateTmp must honor defer flag'
        Assert (Test-Path -LiteralPath $updDir -PathType Container) 'Deferred cleanup must not delete data\tmp\update'
    }
    finally {
        $script:PortableDeferUpdateTmpCleanup = $false
    }
    [void](Clear-PortableUpdateTmp)
    Assert (-not (Test-Path -LiteralPath $updDir)) 'data\tmp\update folder must be deleted as a whole'
    Assert (Test-Path -LiteralPath (Join-Path $clineTmp 'large-output-1760000005000-keep1.log')) 'Active Cline tmp file must remain untouched'

    $rbDir = Join-Path $updDir 'vscode-update\inc01'
    [void][IO.Directory]::CreateDirectory($rbDir)
    [IO.File]::WriteAllText((Join-Path $rbDir 'rollback-incomplete.marker'), 'marker')
    [IO.File]::WriteAllText((Join-Path $updDir 'npm-10.9.2.tgz'), 'tgz')
    [void](Clear-PortableUpdateTmp)
    Assert (Test-Path -LiteralPath (Join-Path $rbDir 'rollback-incomplete.marker')) 'Incomplete rollback backup must be protected'
    Assert (-not (Test-Path -LiteralPath (Join-Path $updDir 'npm-10.9.2.tgz'))) 'Non-protected update artifact should be deleted'
    Remove-Item -LiteralPath $updDir -Recurse -Force

    # (c) Cline history-linked tmp cleanup (SDK 4.x + Legacy 3.x + shared ref + drive relocation + traversal defense)
    $s1Dir = Join-Path $cline 'data\sessions\1760000000000_sessA'
    $s2Dir = Join-Path $cline 'data\sessions\1760000500000_sessB'
    $t3Dir = Join-Path $cline 'data\tasks\1760000900000'
    [void][IO.Directory]::CreateDirectory($s1Dir)
    [void][IO.Directory]::CreateDirectory($s2Dir)
    [void][IO.Directory]::CreateDirectory($t3Dir)
    [void][IO.Directory]::CreateDirectory($updDir)
    $fA = Join-Path $clineTmp 'large-output-1760000010000-aaa11.log'
    $fB = Join-Path $clineTmp 'large-output-1760000510000-bbb22.log'
    $fShared = Join-Path $clineTmp 'shared-output-1760000011000-sh1.log'
    $fLegacy = Join-Path $clineTmp 'task-1760000900000.log'
    $fUpdKeep = Join-Path $updDir 'keep-during-history-delete.tmp'
    $outsideSecret = Join-Path $data 'home\.ssh\known_hosts'
    [IO.File]::WriteAllText($fA, 'outA')
    [IO.File]::WriteAllText($fB, 'outB')
    [IO.File]::WriteAllText($fShared, 'shared')
    [IO.File]::WriteAllText($fLegacy, 'legacy')
    [IO.File]::WriteAllText($fUpdKeep, 'upd')
    [IO.File]::WriteAllText((Join-Path $s1Dir '1760000000000_sessA.messages.json'), '{"ref":"E:\\Portable\\VSCode\\data\\tmp\\cline\\large-output-1760000010000-aaa11.log","shared":"E:\\Portable\\VSCode\\data\\tmp\\cline\\shared-output-1760000011000-sh1.log","evil":"E:\\Portable\\VSCode\\data\\tmp\\..\\home\\.ssh\\known_hosts","upd":"E:\\Portable\\VSCode\\data\\tmp\\update\\keep-during-history-delete.tmp"}')
    [IO.File]::WriteAllText((Join-Path $s2Dir '1760000500000_sessB.messages.json'), '{"ref":"E:\\Portable\\VSCode\\data\\tmp\\cline\\large-output-1760000510000-bbb22.log","shared":"E:\\Portable\\VSCode\\data\\tmp\\cline\\shared-output-1760000011000-sh1.log"}')
    [IO.File]::WriteAllText((Join-Path $t3Dir 'api_conversation_history.json'), '{"legacy":"ok"}')
    [void](Sync-ClineHistoryTmpCleanup -Silent)

    Remove-Item -LiteralPath $s1Dir -Recurse -Force
    [void](Sync-ClineHistoryTmpCleanup -Silent)
    Assert (-not (Test-Path -LiteralPath $fA)) 'Deleted session tmp file fA must be removed'
    Assert (Test-Path -LiteralPath $fB) 'Remaining session tmp file fB must be kept'
    Assert (Test-Path -LiteralPath $fShared) 'Shared tmp file referenced by remaining session must be kept'
    Assert (Test-Path -LiteralPath $fUpdKeep) 'Update tmp file must not be deleted by history cleanup'
    Assert (Test-Path -LiteralPath $outsideSecret) 'Traversal target outside data\tmp must never be deleted'

    Remove-Item -LiteralPath $t3Dir -Recurse -Force
    [void](Sync-ClineHistoryTmpCleanup -Silent)
    Assert (-not (Test-Path -LiteralPath $fLegacy)) 'Deleted legacy task ID-matched tmp file must be removed'

    $npmCacheKeepDir = (Get-PortableIsolationPaths).NpmCacheDir
    [void][IO.Directory]::CreateDirectory($npmCacheKeepDir)
    [IO.File]::WriteAllText((Join-Path $npmCacheKeepDir 'keep-cache.idx'), 'cache')
    $pycacheDir    = Join-Path $data 'tmp\__pycache__'
    $oldTsDir      = Join-Path $data 'tmp\vscode-typescript-old01'
    $activeTsDir   = Join-Path $data 'tmp\vscode-typescript-live01'
    [void][IO.Directory]::CreateDirectory($pycacheDir)
    [void][IO.Directory]::CreateDirectory($oldTsDir)
    [void][IO.Directory]::CreateDirectory($activeTsDir)
    [IO.File]::WriteAllText((Join-Path $pycacheDir 'probe.cpython-315.pyc'), 'pyc')
    $rootLogFile   = Join-Path $data 'tmp\chrome_installer.log'
    $rootImgFile   = Join-Path $data 'tmp\temp_image_1760000515000.png'
    $lockedTmpFile = Join-Path $data 'tmp\dc7386cc-3495-4be5-9ae1-4ec5207a5c66.tmp'
    [IO.File]::WriteAllText($rootLogFile, 'log')
    [IO.File]::WriteAllText($rootImgFile, 'img')
    [IO.File]::WriteAllText($lockedTmpFile, 'locked')

    $codeStartUtc = (Get-Date).ToUniversalTime()
    [IO.Directory]::SetCreationTimeUtc($oldTsDir, $codeStartUtc.AddMinutes(-30))
    [IO.Directory]::SetLastWriteTimeUtc($oldTsDir, $codeStartUtc.AddMinutes(-30))
    [IO.Directory]::SetCreationTimeUtc($activeTsDir, $codeStartUtc.AddSeconds(2))
    [IO.Directory]::SetLastWriteTimeUtc($activeTsDir, $codeStartUtc.AddSeconds(2))

    $lockStream = [IO.File]::Open($lockedTmpFile, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $script:PortableRunningCodeStateProvider = {
        return [pscustomobject]@{ IsRunning = $true; EarliestStartUtc = $codeStartUtc }
    }
    try {
        Assert (Test-IsPortableFileLocked $lockedTmpFile) 'Exclusively opened file must be detected as locked'
        Remove-Item -LiteralPath $s2Dir -Recurse -Force
        [void](Sync-ClineHistoryTmpCleanup -Silent)
        Assert (-not (Test-Path -LiteralPath $fB)) 'All history deleted: remaining cline tmp file must be removed'
        Assert (-not (Test-Path -LiteralPath $fShared)) 'All history deleted: shared cline tmp file must be removed'
        Assert (-not (Test-Path -LiteralPath $clineTmp)) 'All history deleted: empty data\tmp\cline folder must be removed'
        Assert (-not (Test-Path -LiteralPath $pycacheDir)) 'All history deleted: data\tmp\__pycache__ must be removed'
        Assert (-not (Test-Path -LiteralPath $rootLogFile)) 'All history deleted: data\tmp root log must be removed'
        Assert (-not (Test-Path -LiteralPath $rootImgFile)) 'All history deleted: data\tmp root temp_image must be removed'
        Assert (-not (Test-Path -LiteralPath $oldTsDir)) 'All history deleted: stale vscode-typescript-* from older session must be removed'
        Assert (Test-Path -LiteralPath $activeTsDir -PathType Container) 'Active vscode-typescript-* of running VSCode must be protected'
        Assert (Test-Path -LiteralPath $lockedTmpFile -PathType Leaf) 'Locked .tmp file must be safely skipped while VSCode is running'
        Assert (Test-Path -LiteralPath $fUpdKeep -PathType Leaf) 'All history deleted: update tmp file must still be untouched'
        Assert (Test-Path -LiteralPath (Join-Path $npmCacheKeepDir 'keep-cache.idx') -PathType Leaf) 'All history deleted: data\tmp\npm-cache must be preserved'
    }
    finally {
        $lockStream.Dispose()
        $script:PortableRunningCodeStateProvider = $null
    }

    $orphanAfterZero = Join-Path $data 'tmp\cline\orphan-after-zero.log'
    [void][IO.Directory]::CreateDirectory($clineTmp)
    [IO.File]::WriteAllText($orphanAfterZero, 'orphan')
    [void](Sync-ClineHistoryTmpCleanup -Silent -SessionEnding)
    Assert (-not (Test-Path -LiteralPath $orphanAfterZero)) 'Zero-history resync must purge orphan cline tmp files even when removedEntries is 0'
    Assert (-not (Test-Path -LiteralPath $activeTsDir)) 'SessionEnding must remove exited session vscode-typescript-* folder'
    Assert (-not (Test-Path -LiteralPath $lockedTmpFile)) 'SessionEnding must remove unlocked GUID .tmp file'

    # (d) JSON double-escape (\"...\\data\\tmp\\...\") and \n escape termination + polluted index self-healing
    $sEscDir = Join-Path $cline 'data\sessions\1760002000000_esc1'
    [void][IO.Directory]::CreateDirectory($sEscDir)
    $escSubDir  = Join-Path $data 'tmp\new-folder'
    [void][IO.Directory]::CreateDirectory($escSubDir)
    [void][IO.Directory]::CreateDirectory($clineTmp)
    $fDoubleEsc = Join-Path $clineTmp 'large-output-1760002001000-escA1.log'
    $fNewline   = Join-Path $escSubDir 'test_report.log'
    [IO.File]::WriteAllText($fDoubleEsc, 'dbl')
    [IO.File]::WriteAllText($fNewline, 'nl')
    $escJson = '{"nested":"{\"ref\":\"E:\\\\Portable\\\\VSCode\\\\data\\\\tmp\\\\cline\\\\large-output-1760002001000-escA1.log\"}","msg":"Saved to E:\\Portable\\VSCode\\data\\tmp\\new-folder\\test_report.log\nNext line"}'
    [IO.File]::WriteAllText((Join-Path $sEscDir '1760002000000_esc1.messages.json'), $escJson)
    [void](Sync-ClineHistoryTmpCleanup -Silent)
    $idxLoaded = Read-ClineHistoryTmpIndex -TmpDir (Join-Path $data 'tmp')
    $recordedRels = @($idxLoaded['sdk:1760002000000_esc1'].tmpRelPaths)
    Assert ($recordedRels -contains 'cline\large-output-1760002001000-escA1.log') "Double-escaped tmp path had trailing backslash or failed extraction: $($recordedRels -join ', ')"
    Assert ($recordedRels -contains 'new-folder\test_report.log') "Newline-terminated tmp path with \n/\t folder names failed extraction: $($recordedRels -join ', ')"

    # Simulate legacy polluted tmp-refs-index.json with trailing backslash and verify self-healing on delete
    $idxPathForHeal = Get-ClineHistoryTmpIndexPath
    $pollutedRaw = [IO.File]::ReadAllText($idxPathForHeal, [Text.Encoding]::UTF8).Replace('large-output-1760002001000-escA1.log"', 'large-output-1760002001000-escA1.log\\"')
    [IO.File]::WriteAllText($idxPathForHeal, $pollutedRaw, (New-Object Text.UTF8Encoding($false)))
    Remove-Item -LiteralPath $sEscDir -Recurse -Force
    [void](Sync-ClineHistoryTmpCleanup -Silent)
    Assert (-not (Test-Path -LiteralPath $fDoubleEsc)) 'Self-healed polluted index entry must delete target tmp file'
    Assert (-not (Test-Path -LiteralPath $fNewline)) 'Newline-terminated referenced tmp file must be deleted on session removal'
    Assert ($installEnvSource -match 'Clear-PortableUpdateTmp') 'Install-PortableEnvironment must invoke Clear-PortableUpdateTmp on completion'

    # (e) OWASP A01: Reparse point (junction) must not traverse into external target
    $tmpRootDrive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($data))
    $isNtfsVolume = ($tmpRootDrive -match '^[A-Za-z]:\\$') -and ((New-Object IO.DriveInfo($tmpRootDrive)).DriveFormat -ieq 'NTFS')
    if ($isNtfsVolume) {
        $extTargetDir  = Join-Path $sandbox 'external-sensitive-dir'
        $extTargetFile = Join-Path $extTargetDir 'keep-me.txt'
        $junctionPath  = Join-Path $data 'tmp\junction-probe'
        [void][IO.Directory]::CreateDirectory($extTargetDir)
        [IO.File]::WriteAllText($extTargetFile, 'sensitive')
        $null = New-Item -ItemType Junction -Path $junctionPath -Target $extTargetDir
        $jRes = Remove-PortablePathSafely -TargetPath $junctionPath -AllowedBaseDirectory (Join-Path $data 'tmp')
        Assert $jRes.Deleted 'Junction link itself should be deleted'
        Assert (-not (Test-Path -LiteralPath $junctionPath)) 'Junction link should no longer exist'
        Assert (Test-Path -LiteralPath $extTargetFile -PathType Leaf) 'External file behind junction must NEVER be deleted'
    }
    Remove-Item -LiteralPath $updDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host '[PASS] Obsolete VSCode ZIP cleanup, data\tmp\update cleanup, rollback protection, Cline history-linked & root data\tmp cleanup, JSON escape handling, and OWASP A01 boundaries'

    # 11. Verify Portable Python (Embeddable)
    . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $modulesRoot 'Install-PortablePython.ps1'), [Text.Encoding]::UTF8)))
    $pyFixture314 = Join-Path $sandbox 'py-fixture-314'
    [void][IO.Directory]::CreateDirectory($pyFixture314)
    [IO.File]::WriteAllText((Join-Path $pyFixture314 'python.exe'), 'py-314', (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $pyFixture314 'python314.zip'), 'stdlib-314', (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $pyFixture314 'python314._pth'), "python314.zip`r`n.`r`n#import site`r`n", (New-Object Text.UTF8Encoding($false)))
    $pyZip314 = Join-Path $sandbox 'python-3.14.9-embed-amd64.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($pyFixture314, $pyZip314)
    Assert (Test-ZipContainsPythonEmbeddable $pyZip314) 'Test-ZipContainsPythonEmbeddable failed on -embed- fixture'
    Assert (-not (Test-ZipContainsMinGit $pyZip314)) 'MinGit detector must not match Python Embeddable ZIP'

    $pyFixture315 = Join-Path $sandbox 'py-fixture-315'
    [void][IO.Directory]::CreateDirectory($pyFixture315)
    [IO.File]::WriteAllText((Join-Path $pyFixture315 'python.exe'), 'py-315', (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $pyFixture315 'python315.zip'), 'stdlib-315', (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText((Join-Path $pyFixture315 'python315._pth'), "python315.zip`r`n.`r`n#import site`r`n", (New-Object Text.UTF8Encoding($false)))
    $pyZip315 = Join-Path $sandbox 'python-3.15.3-embeddable-amd64.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($pyFixture315, $pyZip315)
    Assert (Test-ZipContainsPythonEmbeddable $pyZip315) 'Test-ZipContainsPythonEmbeddable failed on -embeddable- fixture'

    $badPyRel = [pscustomobject]@{
        Version           = '3.15.3'
        ComparableVersion = '3.15.3'
        AssetName         = 'python-3.15.3-embeddable-amd64.zip'
        Url               = 'https://www.python.org/ftp/python/3.15.3/python-3.15.3-embeddable-amd64.zip'
        Sha256            = ('0' * 64)
    }
    $pyZipForDlMock = $pyZip315
    function Save-UrlToFile($Url, $DestinationPath) {
        [void][IO.Directory]::CreateDirectory((Split-Path -LiteralPath $DestinationPath))
        [IO.File]::Copy($pyZipForDlMock, $DestinationPath, $true)
    }
    $badHashRejected = $false
    try { Install-PortablePython -TargetRelease $badPyRel -Force } catch { $badHashRejected = $_.Exception.Message -like '*SHA-256*' }
    Assert $badHashRejected 'Invalid Python Embeddable SHA-256 was not rejected'
    Assert (-not (Test-Path -LiteralPath (Join-Path $data 'tools\python\python.exe'))) 'Invalid Python archive must not be installed'

    $script:PortablePythonProbeHandler = {
        param([string]$ExePath, [int]$Attempts)
        if ($ExePath -like '*\python.exe') {
            $ver = if ([IO.File]::Exists($ExePath) -and [IO.File]::ReadAllText($ExePath) -eq 'py-314') { 'Python 3.14.9' } else { 'Python 3.15.3' }
            return [pscustomobject]@{ Success = $true; Version = $ver; ExitCode = 0; Win32ErrorCode = 0; IsPolicyBlocked = $false; DiagnosticMessage = '' }
        }
        return [pscustomobject]@{ Success = $false; Version = ''; ExitCode = 1; Win32ErrorCode = 0; IsPolicyBlocked = $false; DiagnosticMessage = 'not found' }
    }
    try {
        Install-PortablePython -LocalZipPath $pyZip314 -Force
        $installedPth = [IO.File]::ReadAllText((Join-Path $data 'tools\python\python314._pth'), [Text.Encoding]::UTF8)
        Assert ($installedPth.Contains('import site') -and $installedPth.Contains('Lib\site-packages')) 'python314._pth was not properly configured'
        Assert (Test-Path -LiteralPath (Join-Path $data 'tools\python\Lib\sitecustomize.py') -PathType Leaf) 'sitecustomize.py missing'
        Assert (Test-Path -LiteralPath (Join-Path $data 'tools\bin\python3.cmd') -PathType Leaf) 'python3.cmd shim missing'
        Assert (Test-Path -LiteralPath (Join-Path $data 'tools\bin\pip.cmd') -PathType Leaf) 'pip.cmd shim missing'
        Assert (Test-Path -LiteralPath (Join-Path $data 'tools\bin\pip3.cmd') -PathType Leaf) 'pip3.cmd shim missing'
        $markerPkgDir = Join-Path $data 'tools\python\Lib\site-packages\sample_pkg'
        [void][IO.Directory]::CreateDirectory($markerPkgDir)
        [IO.File]::WriteAllText((Join-Path $markerPkgDir '__init__.py'), '# keep', (New-Object Text.UTF8Encoding($false)))
        Install-PortablePython -LocalZipPath $pyZip314 -Force
        Assert (Test-Path -LiteralPath (Join-Path $markerPkgDir '__init__.py') -PathType Leaf) 'Same major.minor update must preserve site-packages'
        Install-PortablePython -LocalZipPath $pyZip315 -Force
        Assert (-not (Test-Path -LiteralPath (Join-Path $markerPkgDir '__init__.py'))) 'Different major.minor update must not mix old site-packages'
        $pyBackups = @(Get-ChildItem -LiteralPath (Join-Path $data 'python') -Directory -Filter 'site-packages-backup-py314-*' -ErrorAction SilentlyContinue)
        Assert ($pyBackups.Count -ge 1) 'Old major.minor site-packages must be backed up under data\python'

        $pyChild = New-Object Diagnostics.ProcessStartInfo
        $pyChild.EnvironmentVariables['PYTHONPATH'] = 'C:\HostPollutedPath'
        $pyChild.EnvironmentVariables['PYTHONHOME'] = 'C:\HostPythonHome'
        Set-PortableChildEnvironment -Info $pyChild -IncludeGitPath
        Assert (-not $pyChild.EnvironmentVariables.ContainsKey('PYTHONPATH')) 'Host PYTHONPATH was not stripped'
        Assert (-not $pyChild.EnvironmentVariables.ContainsKey('PYTHONHOME')) 'Host PYTHONHOME was not stripped'
        Assert ($pyChild.EnvironmentVariables['PYTHONUSERBASE'] -eq (Join-Path $data 'python\userbase')) 'PYTHONUSERBASE not isolated'
        Assert ($pyChild.EnvironmentVariables['PIP_CACHE_DIR'] -eq (Join-Path $data 'python\pip-cache')) 'PIP_CACHE_DIR not isolated'
        Assert ($pyChild.EnvironmentVariables['PATH'].StartsWith((Join-Path $data 'tools\git\cmd') + ';' + (Join-Path $data 'tools\bin') + ';')) 'Git/ToolsBin PATH prefix regressed'
        Assert ($pyChild.EnvironmentVariables['PATH'].Contains((Join-Path $data 'tools\python') + ';')) 'Portable Python dir missing from child PATH'

        $vsSettingsPath = Join-Path $data 'user-data\User\settings.json'
        $vsObj = [IO.File]::ReadAllText($vsSettingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        Set-PortableProperty $vsObj 'python.defaultInterpreterPath' 'Z:\OldDrive\VSCode\data\tools\python\python.exe'
        Write-PortableJson $vsSettingsPath $vsObj
        Update-PortableVSCodeTerminalSettings
        $vsObj2 = [IO.File]::ReadAllText($vsSettingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        Assert ($vsObj2.'python.defaultInterpreterPath' -eq (Join-Path $data 'tools\python\python.exe')) 'Relocated portable python.defaultInterpreterPath was not repaired'
        Set-PortableProperty $vsObj2 'python.defaultInterpreterPath' 'C:\CustomProject\.venv\Scripts\python.exe'
        Write-PortableJson $vsSettingsPath $vsObj2
        Update-PortableVSCodeTerminalSettings
        $vsObj3 = [IO.File]::ReadAllText($vsSettingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
        Assert ($vsObj3.'python.defaultInterpreterPath' -eq 'C:\CustomProject\.venv\Scripts\python.exe') 'User custom venv interpreter path must be preserved'

        $mockPyBase    = Join-Path $testTmpBase ('mock-host-py-' + [guid]::NewGuid().ToString('N'))
        $mockWaDir     = Join-Path $mockPyBase 'Microsoft\WindowsApps'
        $mockHostPyDir = Join-Path $mockPyBase 'HostPython315'
        [void][IO.Directory]::CreateDirectory($mockWaDir)
        [void][IO.Directory]::CreateDirectory($mockHostPyDir)
        $mockWaExe   = Join-Path $mockWaDir 'python.exe'
        $mockHostExe = Join-Path $mockHostPyDir 'python.exe'
        [IO.File]::WriteAllText($mockWaExe, 'store-stub', (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText($mockHostExe, 'host-py-fixture', (New-Object Text.UTF8Encoding($false)))
        $savedHostPathPy = $script:HostPath
        $script:HostPath = "$mockWaDir;$mockHostPyDir"
        $script:PortableSignatureCheckHandler = { param([string]$Path) return $true }
        $script:PortablePythonProbeHandler = {
            param([string]$ExePath, [int]$Attempts)
            if ($ExePath -ieq $mockWaExe) { throw 'WindowsApps stub must NEVER be probed!' }
            if ($ExePath -ieq $mockHostExe) {
                return [pscustomobject]@{ Success = $true; Version = 'Python 3.15.3'; ExitCode = 0; Win32ErrorCode = 0; IsPolicyBlocked = $false; DiagnosticMessage = '' }
            }
            return [pscustomobject]@{ Success = $false; Version = ''; ExitCode = -1058471934; Win32ErrorCode = 0; IsPolicyBlocked = $true; DiagnosticMessage = 'ExitCode=0xC0E90002 (-1058471934)' }
        }
        try {
            Resolve-PortablePythonRuntime
            Assert ($script:PortablePythonState.Mode -eq 'Host') "Expected Python Host mode, got: $($script:PortablePythonState.Mode)"
            Assert ($script:PortablePythonState.PythonExe -ieq $mockHostExe) 'Host Python fallback executable mismatch'
            $script:HostPath = $mockWaDir
            Resolve-PortablePythonRuntime
            Assert ($script:PortablePythonState.Mode -eq 'Unavailable') "Expected Python Unavailable mode when only WindowsApps exists, got: $($script:PortablePythonState.Mode)"
            Initialize-PortablePythonShims
            Assert (-not (Test-Path -LiteralPath (Join-Path $data 'tools\bin\python3.cmd'))) 'Unavailable mode must remove python3.cmd shim'
        }
        finally {
            if (Test-Path -LiteralPath $mockPyBase) { Remove-Item -LiteralPath $mockPyBase -Recurse -Force -ErrorAction SilentlyContinue }
            $script:HostPath                      = $savedHostPathPy
            $script:PortableSignatureCheckHandler = $null
        }
        Write-Host '[PASS] Portable Python Embeddable: ZIP detection, SHA-256 check, ._pth/sitecustomize, shims, PATH non-regression, drive relocation, ABI backup, WindowsApps rejection, and 0xC0E90002 fallback'
    }
    finally {
        $script:PortablePythonProbeHandler = $null
        $script:PortablePythonState        = $null
    }
}
finally {
    # The target is the unique sandbox created above, never an application folder.
    if ($sandbox -and (Split-Path -Leaf $sandbox) -like 'portable-tests-*') {
        $extSandbox = ConvertTo-ExtendedPath $sandbox
        if ([IO.Directory]::Exists($extSandbox)) {
            [IO.Directory]::Delete($extSandbox, $true)
        }
    }
    if (-not $hadVSCode -and (Test-Path -LiteralPath $vscodeDir)) {
        $remaining = @(Get-ChildItem -LiteralPath (ConvertTo-ExtendedPath $vscodeDir) -Recurse -File -Force -ErrorAction SilentlyContinue)
        if ($remaining.Count -eq 0) {
            [IO.Directory]::Delete((ConvertTo-ExtendedPath $vscodeDir), $true)
        }
    }
}