<#
.SYNOPSIS
    Striim 5.x+ install/verify/repair wizard for Windows (Forwarding Agent first, Node secondary).
.NOTES
    Compatibility floor: Windows PowerShell 5.1; pwsh 7 compatible.
    For Striim 4.x use the legacy msjetchecker.ps1.
#>
#region Bootstrap
[CmdletBinding()]
param(
    # Target Striim version (used with -DownloadOnly; interview default otherwise).
    [Parameter()] [string]$Version,

    # Path to a DPAPI-protected plan file. Set by the elevated relaunch; skips straight to Execute.
    [Parameter()] [string]$PlanFile,

    # Download all dependencies into downloads\ and exit (offline bundling). Requires -Version and -Agent or -Node.
    [Parameter()] [switch]$DownloadOnly,

    # With -DownloadOnly: bundle Forwarding Agent files.
    [Parameter()] [switch]$Agent,

    # With -DownloadOnly: bundle Node files.
    [Parameter()] [switch]$Node,

    # Test hook: define all functions, execute nothing (used by the Pester suite to dot-source this file).
    [Parameter()] [switch]$NoRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# The classic PowerShell download penalty fix - never show Write-Progress from cmdlets.
$ProgressPreference = 'SilentlyContinue'

# System.Net.Http is not auto-loaded on Windows PowerShell 5.1.
try { Add-Type -AssemblyName System.Net.Http -ErrorAction Stop } catch { }
# Windows PowerShell 5.1 runs on .NET Framework with a default of SSL3/TLS 1.0 unless the OS opts it
# in, and GitHub/Striim downloads require TLS 1.2. Set it once, for every .NET web call in this run
# (the release-URL check used to fail on exactly this and report 'could not confirm' for a version
# that existed).
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

$script:ScriptPath  = $PSCommandPath
$script:ScriptDir   = Split-Path -Parent $PSCommandPath

# Runtime artifacts (downloads\, install-plan.json) live beside the script by default - that keeps
# an offline/air-gapped bundle self-contained. But the script's own directory is not always
# writable: if it was downloaded into C:\Windows\System32 (the default working dir of an elevated
# prompt, so 'iwr -OutFile Install-Striim.ps1' lands it there), a later non-admin run cannot write
# next to it and plan-file save fails with 'Access denied'. Probe for write access and fall back to
# a per-user writable directory when the script dir is read-only.
$script:WorkingDir = $script:ScriptDir
$script:WorkingDirFallback = $false
try {
    $probe = Join-Path $script:ScriptDir ('.striim-writetest-{0}.tmp' -f $PID)
    New-Item -ItemType File -Path $probe -Force -ErrorAction Stop | Out-Null
    Remove-Item -Path $probe -Force -ErrorAction SilentlyContinue
} catch {
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } elseif ($env:TEMP) { $env:TEMP } else { $script:ScriptDir }
    $script:WorkingDir = Join-Path $base 'Striim\installer'
    New-Item -ItemType Directory -Force -Path $script:WorkingDir -ErrorAction SilentlyContinue | Out-Null
    $script:WorkingDirFallback = $true
}
function Resolve-DownloadDir {
    # Where the bundle lives: <working dir>\downloads, EXCEPT when the working dir is itself an offline
    # bundle's downloads\ folder - i.e. the script was dropped INSIDE downloads\ rather than beside it.
    # That layout is easy to produce (copy the script in with the downloaded files) and made the
    # installer look in downloads\downloads\, find nothing, and try to download everything on a host
    # with no internet. A folder named 'downloads' holding manifest.json (written by -DownloadOnly) is
    # accepted as the bundle itself.
    param([Parameter(Mandatory)][string]$WorkingDir)
    if ((Split-Path $WorkingDir -Leaf) -ieq 'downloads' -and (Test-Path (Join-Path $WorkingDir 'manifest.json'))) {
        return $WorkingDir
    }
    return (Join-Path $WorkingDir 'downloads')
}
$script:DownloadDir = Resolve-DownloadDir -WorkingDir $script:WorkingDir
$script:TranscriptPath = $null
$script:WarningsCollected = New-Object System.Collections.ArrayList

# Version of THIS installer script. Bump on every change that ships. Shown in the header and the
# transcript together with a hash of the file actually running, so a stale copy (raw.githubusercontent
# caches for a few minutes) or a locally edited one is obvious from a screenshot or a log.
$script:InstallerVersion = '2026.12.10.1'

$script:DefaultStriimVersion   = '5.4.0.6'
$script:MinSupportedVersion    = [version]'5.0'
$script:Java17EraVersion       = [version]'5.0.6'   # builds below this are the Java-11 era
# Striim's 5.4.2 release notes: upgrading a Forwarding Agent to 5.4.2 requires converting the agent
# keystore from JKS to PKCS12 (FIPS 140-2), using bin\migrateAgentKeystore.bat from the NEW version.
$script:AgentPkcs12KeystoreVersion = [version]'5.4.2'
$script:AgentKeystoreMigrateScript = 'bin\migrateAgentKeystore.bat'
$script:KnownGoodOleDbVersions = @('18.2.3.0', '18.7.4.0')  # extend as QA'd

# The yajsw service definition embeds the install path roughly eight times. Windows caps a process
# command line at 32767 chars, but the practical ceiling is far lower once the JVM args, classpath and
# library paths are added; installs at C:\striim\Agent (15 chars) are safe, and field failures have
# been seen from profile-relative paths around 45 chars. Warn past this, do not block.
$script:MaxComfortableInstallPathLength = 40

# Set by New-KeystoreStep when the keystore script could not be run non-interactively (no
# passwords supplied). Show-InstallSummary turns this into an ACTION REQUIRED block.
$script:KeystoreDeferred = $false

# sqljdbc_auth.dll is NOT shipped in Striim's lib\ (verified absent on 5.4.0.2A and 5.4.0.6 Agent
# packages) despite the other SQL Server natives being there. It ships only in Microsoft's JDBC auth
# package. GitHub release assets are immutable, so this URL either works or 404s - it never silently
# returns different content. Pinned to the JDBC line Striim supports (12.x; 13.x is unsupported).
$script:SqljdbcAuthVersion = '12.10.0'

# Oracle Instant Client for OJet. Striim's release notes: 'OJet requires Oracle Instant Client version
# 21.6', and its driver docs use exactly this download. The zip extracts to instantclient_21_6\. If a
# future Striim release needs another version, change the manifest entry, the zip name and this folder
# name together.
$script:OracleInstantClientZip = 'instantclient-basic-windows.x64-21.6.0.0.0dbru.zip'
$script:OracleInstantClientDirName = 'instantclient_21_6'
$script:SqljdbcAuthUrl = "https://github.com/microsoft/mssql-jdbc/releases/download/v$script:SqljdbcAuthVersion/mssql-jdbc_auth.zip"

# Shared exit-code table (field lore from msjetchecker.ps1) - one place, no per-step magic numbers.
$script:ExitCodeTable = @{
    0    = [pscustomobject]@{ Result = 'Pass';            Message = 'Success';                                              Hint = '' }
    3010 = [pscustomobject]@{ Result = 'PassWithWarning'; Message = 'Success - reboot required';                            Hint = 'A reboot is recommended once the install completes.' }
    1638 = [pscustomobject]@{ Result = 'Pass';            Message = 'Another version of this product is already installed'; Hint = '' }
    1618 = [pscustomobject]@{ Result = 'Fail';            Message = 'Another MSI installation is already in progress';      Hint = 'Wait for Windows Update or the other installer to finish, then choose Retry.' }
    5100 = [pscustomobject]@{ Result = 'Fail';            Message = 'A newer version of this runtime is already installed'; Hint = "Striim MSJet requires the VC++ 2015-2019 (14.2x) runtime. Uninstall 'Microsoft Visual C++ 2015-2022 Redistributable (x64)' via Settings > Apps, then choose Retry." }
}

function Get-ExitCodeMeaning {
    param([Parameter(Mandatory)][int]$Code)
    if ($script:ExitCodeTable.ContainsKey($Code)) { return $script:ExitCodeTable[$Code] }
    return [pscustomobject]@{ Result = 'Fail'; Message = "Installer exited with unexpected code $Code"; Hint = '' }
}

function Write-Log {
    param(
        [ValidateSet('Info', 'Success', 'Warn', 'Error', 'Step')] [string]$Level = 'Info',
        [Parameter(Mandatory)][string]$Message
    )
    $color = switch ($Level) {
        'Success' { 'Green' } 'Warn' { 'Yellow' } 'Error' { 'Red' } 'Step' { 'Cyan' } default { 'Gray' }
    }
    if ($Level -eq 'Warn') { [void]$script:WarningsCollected.Add($Message) }
    Write-Host ('[{0,-7}] {1}' -f $Level.ToUpper(), $Message) -ForegroundColor $color
}

function Start-InstallTranscript {
    param([Parameter(Mandatory)][string]$InstallPath)
    $logDir = Join-Path $InstallPath 'logs'
    if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    $script:TranscriptPath = Join-Path $logDir ('install-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Start-Transcript -Path $script:TranscriptPath -Append | Out-Null
    Write-Log -Level Info -Message "Transcript started: $script:TranscriptPath"
    return $script:TranscriptPath
}

function Stop-InstallTranscript {
    try { Stop-Transcript | Out-Null } catch { }
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}
#endregion Bootstrap

#region UI
function Get-InstallerIdentity {
    # 'v<version> (sha256 <first 12>)' for the running script file.
    $hash = 'unknown'
    try { $hash = (Get-FileHash -LiteralPath $script:ScriptPath -Algorithm SHA256).Hash.Substring(0, 12).ToLower() } catch { }
    return 'v{0} (sha256 {1})' -f $script:InstallerVersion, $hash
}

function Show-Header {
    Write-Host ('=' * 74) -ForegroundColor Cyan
    Write-Host '            STRIIM  -  Install-Striim.ps1  Setup & Maintenance Wizard' -ForegroundColor White
    Write-Host ('            Installer {0}' -f (Get-InstallerIdentity)) -ForegroundColor Gray
    Write-Host ('=' * 74) -ForegroundColor Cyan
    Write-Host ''
}

function Confirm-UserChoice {
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [string]$DefaultChoice = 'y'
    )
    $validChoices = 'y', 'n'
    if ($DefaultChoice.ToLower() -notin $validChoices) { $DefaultChoice = 'y' }
    $promptHint = if ($DefaultChoice.ToLower() -eq 'y') { '(Y/n)' } else { '(y/N)' }
    while ($true) {
        $response = Read-Host -Prompt "$Prompt $promptHint"
        if ([string]::IsNullOrWhiteSpace($response)) { return $DefaultChoice.ToLower() -eq 'y' }
        if ($response.ToLower() -in $validChoices) { return $response.ToLower() -eq 'y' }
        Write-Log -Level Warn -Message "Invalid input. Please enter 'y' or 'n'."
    }
}

function Read-PromptWithDefault {
    # Read-Host with an optional prefill shown in brackets; Enter accepts the default.
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [AllowEmptyString()][string]$Default
    )
    if ([string]::IsNullOrWhiteSpace($Default)) { return (Read-Host -Prompt $Prompt) }
    $raw = Read-Host -Prompt "$Prompt [$Default]"
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    return $raw
}

function Show-PickList {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][object[]]$Items,
        [Parameter(Mandatory)][scriptblock]$DisplayWith
    )
    Write-Host "`n$Title" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ('  [{0}] {1}' -f ($i + 1), (& $DisplayWith $Items[$i]))
    }
    while ($true) {
        $raw = Read-Host -Prompt ('Select 1-{0}' -f $Items.Count)
        $idx = 0
        if ([int]::TryParse($raw, [ref]$idx) -and $idx -ge 1 -and $idx -le $Items.Count) {
            return $Items[$idx - 1]
        }
        Write-Log -Level Warn -Message 'Invalid selection.'
    }
}

function ConvertTo-SelectionIndexes {
    # Parses multi-select input like "1,3 5" / "all" / "" into sorted unique 1-based indexes.
    param(
        [AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][int]$OptionCount
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $trimmed = $Text.Trim().ToLower()
    if ($trimmed -in @('none', '0')) { return @() }
    if ($trimmed -in @('a', 'all')) { return @(1..$OptionCount) }
    $indexes = New-Object System.Collections.ArrayList
    foreach ($token in ($Text -split '[,\s]+')) {
        if ([string]::IsNullOrWhiteSpace($token)) { continue }
        $n = 0
        if (-not [int]::TryParse($token, [ref]$n) -or $n -lt 1 -or $n -gt $OptionCount) {
            throw "Invalid selection '$token'. Enter numbers between 1 and $OptionCount, 'all', or press Enter for none."
        }
        if (-not $indexes.Contains($n)) { [void]$indexes.Add($n) }
    }
    return @($indexes | Sort-Object)
}
#endregion UI

#region VersionGate
function ConvertTo-StriimVersion {
    # Striim hotfix releases append letters to the build number (e.g. 5.4.0.2A).
    # [version] only parses numeric segments, so strip a trailing letter suffix
    # for comparisons; callers keep the raw string for URLs and display.
    param([Parameter(Mandatory)][string]$VersionString)
    if ($VersionString -notmatch '^(\d+(\.\d+)*)[A-Za-z]*$') { return $null }
    $numeric = $Matches[1]
    $parsed = $null
    if ([version]::TryParse($numeric, [ref]$parsed)) { return $parsed }
    return $null
}

function Test-StriimVersionSupported {
    # Gate: 5.x+ only. <5.0 -> reject (msjetchecker.ps1 handles 4.x).
    # 5.0 <= v < 5.0.6 -> allowed with a Java-11-era warning (this wizard supports the Java-17 line only).
    param([Parameter(Mandatory)][string]$VersionString)
    $v = ConvertTo-StriimVersion -VersionString $VersionString
    if ($null -eq $v) {
        return [pscustomobject]@{
            Supported = $false; Warning = $null
            Reason    = "'$VersionString' is not a valid version. Use a format like 5.4.0.6."
        }
    }
    if ($v -lt $script:MinSupportedVersion) {
        return [pscustomobject]@{
            Supported = $false; Warning = $null
            Reason    = "Striim $VersionString is below 5.0. This wizard supports 5.x+ only - use the legacy msjetchecker.ps1 for 4.x installs."
        }
    }
    $warning = $null
    if ($v -lt $script:Java17EraVersion) {
        $warning = "Striim $VersionString is an early-5.0.x build from the Java 11 era. This wizard only supports the Java-17 line (~5.0.6 and later). Prefer upgrading Striim, or use msjetchecker.ps1."
    }
    return [pscustomobject]@{ Supported = $true; Warning = $warning; Reason = $null }
}
#endregion VersionGate

#region Manifest
# Central manifest of all downloadable files. 5.x-only scope: no Java 8, no 4.2.0.20 patch jars.
# NodeType 'A' = Agent, 'N' = Node, $null = common to both.
# Category 'Patch' entries (none today) use TargetFile + Min/MaxVersion - the generic version-gated
# patch-jar step type (Task 14) consumes them, so future 5.x field patches are manifest-only changes.
$script:AllDownloads = @(
    # NOTE: the ICU/MSSQLNative lib\ DLLs and the GitHub (StriimQueryAutoLoader) sources were
    # removed - they were 4.2.0.20-era fixes; Striim 5.x ships its own natives.

    # sqljdbc_auth.dll (Integrated Security). Striim does NOT ship this in lib\ - verified absent on
    # 5.4.0.2A and 5.4.0.6 Agent packages - so it has to come from Microsoft. Listed here so that
    # -DownloadOnly bundles it for air-gapped installs; the zip is unpacked by the auth DLL step,
    # which takes x64\mssql-jdbc_auth-*.x64.dll and renames it. Pinned to the JDBC line Striim
    # supports (12.x; 13.x is unsupported). GitHub release assets are immutable.
    [pscustomobject]@{ Name = 'mssql-jdbc_auth.zip'; Url = $script:SqljdbcAuthUrl; Category = 'Prereq'; NodeType = $null; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }

    # Java 17 (Microsoft Build of OpenJDK) - the only Java this wizard installs
    [pscustomobject]@{ Name = 'microsoft-jdk-17-windows-x64.msi'; Url = 'https://aka.ms/download-jdk/microsoft-jdk-17-windows-x64.msi'; Category = 'Java'; NodeType = $null; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }

    # OS prerequisites
    # VS 2019 (vs/16) pinned link: MSJet needs the 2015-2019 runtime line, NOT 2015-2022 (see Test-VcRedistInstalled).
    [pscustomobject]@{ Name = 'vc_redist.x64.exe'; Url = 'https://aka.ms/vs/16/release/14.29.30133/VC_Redist.x64.exe'; Category = 'Prereq'; NodeType = $null; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'msoledbsql.msi';    Url = 'https://go.microsoft.com/fwlink/?linkid=2278907';        Category = 'Prereq'; NodeType = $null; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }

    # JDBC drivers (Agent only)
    [pscustomobject]@{ Name = 'mariadb-java-client-2.4.3.jar';                       Url = 'https://repo1.maven.org/maven2/org/mariadb/jdbc/mariadb-java-client/2.4.3/mariadb-java-client-2.4.3.jar';                       Category = 'Driver'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'mysql-connector-java-8.0.30.jar';                        Url = 'https://repo1.maven.org/maven2/mysql/mysql-connector-java/8.0.30/mysql-connector-java-8.0.30.jar';                         Category = 'Driver'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'instantclient-basic-windows.x64-21.6.0.0.0dbru.zip';  Url = 'https://download.oracle.com/otn_software/nt/instantclient/216000/instantclient-basic-windows.x64-21.6.0.0.0dbru.zip';        Category = 'Driver'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'postgresql-42.2.27.jar';                              Url = 'https://jdbc.postgresql.org/download/postgresql-42.2.27.jar';                                                                 Category = 'Driver'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }

    # Main Striim application zips
    [pscustomobject]@{ Name = 'Striim_Agent_{VERSION}.zip'; Url = 'https://striim-downloads.striim.com/Releases/{VERSION}/Striim_Agent_{VERSION}.zip'; Category = 'MainInstaller'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'Striim_{VERSION}.zip';       Url = 'https://striim-downloads.striim.com/Releases/{VERSION}/Striim_{VERSION}.zip';       Category = 'MainInstaller'; NodeType = 'N'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }

    # Windows service wrapper zips (yajsw)
    [pscustomobject]@{ Name = 'Striim_windowsAgent_{VERSION}.zip';   Url = 'https://striim-downloads.striim.com/Releases/{VERSION}/Striim_windowsAgent_{VERSION}.zip';   Category = 'ServiceInstaller'; NodeType = 'A'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
    [pscustomobject]@{ Name = 'Striim_windowsService_{VERSION}.zip'; Url = 'https://striim-downloads.striim.com/Releases/{VERSION}/Striim_windowsService_{VERSION}.zip'; Category = 'ServiceInstaller'; NodeType = 'N'; TargetFile = $null; MinVersion = '5.0'; MaxVersion = '99.9'; Sha256 = $null }
)

function Resolve-ManifestEntry {
    param(
        [Parameter(Mandatory)][object]$Entry,
        [Parameter(Mandatory)][string]$TargetVersion
    )
    return [pscustomobject]@{
        Name       = $Entry.Name.Replace('{VERSION}', $TargetVersion)
        Url        = $Entry.Url.Replace('{VERSION}', $TargetVersion)
        Category   = $Entry.Category
        NodeType   = $Entry.NodeType
        TargetFile = $Entry.TargetFile
        MinVersion = $Entry.MinVersion
        MaxVersion = $Entry.MaxVersion
        Sha256     = $Entry.Sha256
    }
}

function Get-ManifestFiles {
    param(
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][string]$TargetVersion,
        [string[]]$Categories,
        [object[]]$ManifestEntries = $script:AllDownloads
    )
    $v = ConvertTo-StriimVersion -VersionString $TargetVersion
    if ($null -eq $v) { throw "Invalid Striim version '$TargetVersion'." }
    $matched = $ManifestEntries | Where-Object {
        ($v -ge [version]$_.MinVersion) -and ($v -le [version]$_.MaxVersion) -and
        ($null -eq $_.NodeType -or $_.NodeType -eq $NodeType) -and
        ((-not $Categories) -or ($Categories -contains $_.Category))
    }
    return @($matched | ForEach-Object { Resolve-ManifestEntry -Entry $_ -TargetVersion $TargetVersion })
}
#endregion Manifest

#region Downloads
function Test-FileSha256 {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedSha256
    )
    $actual = (Get-FileHash -Path $Path -Algorithm SHA256).Hash
    return ($actual -ieq $ExpectedSha256)
}

function Get-CurlArguments {
    # curl.exe ships with Windows 10 1809+/Server 2019+: HTTP/2, redirects, retries, resume.
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )
    return @(
        '--location', '--fail',
        '--retry', '3', '--retry-delay', '2',
        '--continue-at', '-',
        '--progress-bar',
        '--output', $OutFile,
        $Uri
    )
}

function Invoke-HttpClientDownload {
    # Last-resort buffered stream with progress redraws throttled to ~2/sec.
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )
    $client = $null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $client = New-Object System.Net.Http.HttpClient
        $client.Timeout = [TimeSpan]::FromMinutes(30)
        # GetAwaiter().GetResult(), not .Result: a failed .Result surfaced in PowerShell as $null, and the
        # real cause (e.g. 'host could not be resolved') was replaced by "property 'IsSuccessStatusCode'
        # cannot be found on this object".
        $response = $client.GetAsync($Uri, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) { throw "HTTP $([int]$response.StatusCode) $($response.StatusCode)" }
        $total = $response.Content.Headers.ContentLength
        $inStream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $outStream = [System.IO.File]::Create($OutFile)
        try {
            $buffer = New-Object byte[] 1048576
            $done = [long]0
            $lastDraw = [DateTime]::MinValue
            while ($true) {
                $read = $inStream.Read($buffer, 0, $buffer.Length)
                if ($read -le 0) { break }
                $outStream.Write($buffer, 0, $read)
                $done += $read
                if (((Get-Date) - $lastDraw).TotalMilliseconds -ge 500) {
                    $lastDraw = Get-Date
                    if ($total) {
                        $pct = [math]::Round(($done / $total) * 100)
                        Write-Host ("`r  {0,3}%  ({1:N0} / {2:N0} MB)" -f $pct, ($done / 1MB), ($total / 1MB)) -NoNewline
                    } else {
                        Write-Host ("`r  {0:N0} MB" -f ($done / 1MB)) -NoNewline
                    }
                }
            }
            Write-Host ''
        } finally {
            $outStream.Dispose()
            $inStream.Dispose()
        }
        return $true
    } catch {
        Write-Log -Level Error -Message "HttpClient download failed: $($_.Exception.Message)"
        return $false
    } finally {
        if ($client) { $client.Dispose() }
    }
}

function Get-RemoteFile {
    # Single downloader used everywhere: cache -> curl.exe -> BITS -> HttpClient.
    # Partial files land in <name>.partial and resume (curl --continue-at -); completed files move into place.
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile,
        [string]$Sha256
    )
    if (Test-Path $OutFile) {
        if ($Sha256) {
            if (Test-FileSha256 -Path $OutFile -ExpectedSha256 $Sha256) {
                Write-Log -Level Success -Message "Cached: $(Split-Path $OutFile -Leaf)"
                return $true
            }
            Write-Log -Level Warn -Message "Cached $(Split-Path $OutFile -Leaf) failed its checksum - re-downloading."
            Remove-Item -Path $OutFile -Force
        } else {
            Write-Log -Level Success -Message "Cached: $(Split-Path $OutFile -Leaf)"
            return $true
        }
    }
    $outDir = Split-Path -Parent $OutFile
    if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    $partial = "$OutFile.partial"
    $ok = $false

    # 1) curl.exe (primary)
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        Write-Log -Level Info -Message "Downloading $(Split-Path $OutFile -Leaf) via curl.exe..."
        $curlArgs = Get-CurlArguments -Uri $Uri -OutFile $partial
        try {
            & $curl.Source @curlArgs
            if ($LASTEXITCODE -eq 0) { $ok = $true }
            else { Write-Log -Level Warn -Message "curl.exe failed (exit $LASTEXITCODE); trying BITS..." }
        } catch {
            # Unlike the BITS/HttpClient fallbacks below, a bare '& curl.exe' has no try/catch of
            # its own - under $ErrorActionPreference = 'Stop' a native-command error here (e.g. a
            # NativeCommandError surfaced as terminating) would otherwise skip the $LASTEXITCODE
            # check entirely and abort the whole download instead of falling through to BITS.
            Write-Log -Level Warn -Message "curl.exe threw an error ($($_.Exception.Message)); trying BITS..."
        }
    }

    # 2) BITS (Server 2016 / curl-less boxes)
    if (-not $ok) {
        try {
            Import-Module BitsTransfer -ErrorAction Stop
            Write-Log -Level Info -Message "Downloading $(Split-Path $OutFile -Leaf) via BITS..."
            Start-BitsTransfer -Source $Uri -Destination $partial -ErrorAction Stop
            $ok = $true
        } catch {
            Write-Log -Level Warn -Message "BITS unavailable or failed ($($_.Exception.Message)); trying HttpClient..."
        }
    }

    # 3) HttpClient buffered stream (last resort)
    if (-not $ok) {
        Write-Log -Level Info -Message "Downloading $(Split-Path $OutFile -Leaf) via HttpClient..."
        $ok = Invoke-HttpClientDownload -Uri $Uri -OutFile $partial
    }

    if (-not $ok) {
        # Keep the .partial so curl can resume on Retry rather than restart.
        return $false
    }
    Move-Item -Path $partial -Destination $OutFile -Force

    if ($Sha256 -and -not (Test-FileSha256 -Path $OutFile -ExpectedSha256 $Sha256)) {
        Write-Log -Level Warn -Message "SHA-256 mismatch for $(Split-Path $OutFile -Leaf)."
        if (-not (Confirm-UserChoice -Prompt 'Checksum mismatch - keep the file anyway?' -DefaultChoice 'n')) {
            Remove-Item -Path $OutFile -Force
            return $false
        }
    }
    return $true
}

function Build-DownloadManifest {
    # JSON document written next to the bundle so the offline side can validate it.
    param(
        [Parameter(Mandatory)][object[]]$Files,
        [Parameter(Mandatory)][string]$TargetVersion,
        [Parameter(Mandatory)][string]$NodeType
    )
    $items = foreach ($f in $Files) {
        [pscustomobject]@{
            Name      = $f.Name
            Url       = $f.Url
            Category  = $f.Category
            SizeBytes = $f.SizeBytes
            Sha256    = $f.Sha256
        }
    }
    $doc = [pscustomobject]@{
        GeneratedUtc  = (Get-Date).ToUniversalTime().ToString('o')
        StriimVersion = $TargetVersion
        NodeType      = $NodeType
        Files         = @($items)
    }
    return ($doc | ConvertTo-Json -Depth 4)
}

function Invoke-DownloadOnly {
    param(
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][string]$TargetVersion,
        [Parameter(Mandatory)][string]$DownloadDir
    )
    $gate = Test-StriimVersionSupported -VersionString $TargetVersion
    if (-not $gate.Supported) { throw $gate.Reason }
    if ($gate.Warning) { Write-Log -Level Warn -Message $gate.Warning }

    if (-not (Test-Path $DownloadDir)) { New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null }
    $files = Get-ManifestFiles -NodeType $NodeType -TargetVersion $TargetVersion
    $bundled = New-Object System.Collections.ArrayList
    $failed = New-Object System.Collections.ArrayList
    foreach ($file in $files) {
        $target = Join-Path $DownloadDir $file.Name
        if (Get-RemoteFile -Uri $file.Url -OutFile $target -Sha256 $file.Sha256) {
            $hash = (Get-FileHash -Path $target -Algorithm SHA256).Hash
            [void]$bundled.Add([pscustomobject]@{
                Name      = $file.Name
                Url       = $file.Url
                Category  = $file.Category
                SizeBytes = (Get-Item $target).Length
                Sha256    = $hash
            })
        } else {
            [void]$failed.Add($file.Name)
            Write-Log -Level Error -Message "Failed to download $($file.Name)."
        }
    }
    $manifestPath = Join-Path $DownloadDir 'manifest.json'
    Build-DownloadManifest -Files @($bundled) -TargetVersion $TargetVersion -NodeType $NodeType |
        Set-Content -Path $manifestPath -Encoding UTF8
    Write-Log -Level Success -Message "Bundle complete: $($bundled.Count) file(s) in $DownloadDir; manifest at $manifestPath."
    if ($failed.Count -gt 0) {
        Write-Log -Level Warn -Message "Failed downloads: $($failed -join ', '). Re-run to resume."
    }
    Write-Log -Level Info -Message 'Copy this whole directory (script + downloads\) to the offline machine and run the script normally.'
}
#endregion Downloads

#region StepEngine
function New-InstallStep {
    # -Deferrable: the Action deliberately does NOT satisfy the Test, because the work cannot be
    # completed unattended and has been handed back to the user (currently: keystore generation when
    # no passwords were supplied). Without this the loop re-Tests after the Action, sees the goal
    # unmet, and drops into the failure menu - so a run that behaved exactly as designed looks like
    # it failed at the last step. A Deferrable step whose Action completes without throwing is
    # recorded as Deferred and the run continues.
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Test,
        [scriptblock]$Action = { },
        [switch]$Critical,
        [switch]$Deferrable
    )
    return [pscustomobject]@{
        Name       = $Name
        Test       = $Test
        Action     = $Action
        Critical   = [bool]$Critical
        Deferrable = [bool]$Deferrable
    }
}

function Show-FailureMenu {
    # Pause menu on step failure. Critical steps hide [S]kip.
    param(
        [Parameter(Mandatory)][string]$StepName,
        [Parameter(Mandatory)][bool]$Critical,
        [string]$ErrorMessage
    )
    Write-Log -Level Error -Message "Step failed: $StepName"
    if ($ErrorMessage) { Write-Log -Level Error -Message "  $ErrorMessage" }
    if ($script:TranscriptPath) { Write-Log -Level Info -Message "Full log: $script:TranscriptPath" }
    $options = if ($Critical) { '[R]etry / [A]bort (critical step - cannot skip)' } else { '[R]etry / [S]kip / [A]bort' }
    while ($true) {
        $choice = (Read-Host -Prompt $options).Trim().ToUpper()
        if ($choice -eq 'R') { return 'Retry' }
        if ($choice -eq 'A') { return 'Abort' }
        if ($choice -eq 'S' -and -not $Critical) { return 'Skip' }
        Write-Log -Level Warn -Message 'Invalid choice.'
    }
}

$script:ClosureAutomaticNames = $null
function Get-ClosureCapturedVariables {
    # Pull the variables a .GetNewClosure() block captured out of its dynamic module so they can be
    # re-supplied when the block is re-bound to the script scope (see Invoke-StepBlock). Captured
    # values sit at scope 1 of the module (scope 0 is the transient scope of the probe block); the
    # automatic variables present in any fresh closure module are computed once and filtered out.
    param([Parameter(Mandatory)][scriptblock]$Block)
    $list = New-Object 'System.Collections.Generic.List[System.Management.Automation.PSVariable]'
    if (-not $Block.Module) { return , $list }
    if ($null -eq $script:ClosureAutomaticNames) {
        $script:ClosureAutomaticNames = @(& ({ }.GetNewClosure().Module) { Get-Variable -Scope 1 -ErrorAction SilentlyContinue } | ForEach-Object Name)
    }
    foreach ($v in (& $Block.Module { Get-Variable -Scope 1 -ErrorAction SilentlyContinue })) {
        if ($script:ClosureAutomaticNames -notcontains $v.Name) {
            $list.Add((New-Object System.Management.Automation.PSVariable($v.Name, $v.Value)))
        }
    }
    return , $list
}

function Invoke-StepBlock {
    # Run a step's Test/Action block so that it (and any installer functions it calls, including
    # nested calls between them) resolves reliably on EVERY PowerShell version. The blocks are built
    # with .GetNewClosure(), which binds them to an isolated dynamic-module SessionState; under
    # Windows PowerShell 5.1 that module does not resolve this script's script-scoped functions, so a
    # step like 'Backup-StriimConfig ...' fails as 'not recognized'. We re-create the block from its
    # source text (binding it to this script's session state, where all functions live) and re-supply
    # the closure's captured variables via InvokeWithContext.
    param([Parameter(Mandatory)][scriptblock]$Block)
    $rebound = [scriptblock]::Create($Block.ToString())
    return $rebound.InvokeWithContext($null, (Get-ClosureCapturedVariables -Block $Block))
}

function Test-StepCondition {
    # Invoke a step Test block and coerce its output to a single boolean (InvokeWithContext returns a
    # collection; the block's result is its last output).
    param([Parameter(Mandatory)]$Step)
    $out = @(Invoke-StepBlock -Block $Step.Test)
    if ($out.Count -eq 0) { return $false }
    return [bool]$out[-1]
}

function Invoke-StepList {
    # The core loop: Test -> satisfied? skip : run Action -> re-Test -> failure menu.
    # Mode Verify runs all Tests and changes nothing (maintenance [1]).
    param(
        [Parameter(Mandatory)][object[]]$Steps,
        [ValidateSet('Execute', 'Verify')][string]$Mode = 'Execute'
    )
    $steps = @($Steps)
    $results = New-Object System.Collections.ArrayList
    $total = $steps.Count
    $n = 0
    foreach ($step in $steps) {
        $n++
        Write-Log -Level Step -Message ('[{0}/{1}] {2}' -f $n, $total, $step.Name)
        $passed = $false
        try { $passed = Test-StepCondition -Step $step } catch { $passed = $false }

        if ($Mode -eq 'Verify') {
            $status = if ($passed) { 'Passed' } else { 'Failed' }
            [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = $status; Detail = '' })
            continue
        }

        if ($passed) {
            Write-Log -Level Success -Message '  Already present - nothing to do.'
            [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = 'AlreadyPresent'; Detail = '' })
            continue
        }

        $done = $false
        while (-not $done) {
            $err = ''
            try {
                Invoke-StepBlock -Block $step.Action | Out-Host
                if ($step.PSObject.Properties['Deferrable'] -and $step.Deferrable) {
                    # Action ran cleanly; the goal is intentionally still unmet. Do not re-Test.
                    Write-Log -Level Warn -Message '  Deferred - see the instructions at the end of this run.'
                    [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = 'Deferred'; Detail = '' })
                    $done = $true
                    break
                }
                $passed = Test-StepCondition -Step $step
            } catch {
                $passed = $false
                # InvokeWithContext wraps the real error - surface the inner message when present.
                $err = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            }
            if ($passed) {
                Write-Log -Level Success -Message '  Done.'
                [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = 'Fixed'; Detail = '' })
                $done = $true
                break
            }
            $decision = Show-FailureMenu -StepName $step.Name -Critical $step.Critical -ErrorMessage $err
            if ($decision -eq 'Skip') {
                Write-Log -Level Warn -Message "Skipped: $($step.Name)"
                [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = 'Skipped'; Detail = $err })
                $done = $true
            } elseif ($decision -eq 'Abort') {
                [void]$results.Add([pscustomobject]@{ Name = $step.Name; Status = 'Failed'; Detail = $err })
                throw "Aborted at step '$($step.Name)'."
            }
            # 'Retry' falls through and loops.
        }
    }
    return @($results)
}
#endregion StepEngine

#region Detect
function Get-ProfileArtifacts {
    # One table of per-profile names. Service names are exactly 'Striim Agent' / 'Striim' (field lore).
    param([Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType)
    if ($NodeType -eq 'A') {
        return [pscustomobject]@{
            NodeType = 'A'; ProfileName = 'Forwarding Agent'; ServiceName = 'Striim Agent'
            ConfigFile = 'conf\agent.conf'
            WrapperConfRelPath = $script:WrapperConfRelPaths['A']
            JksFile = 'conf\aks.jks'; PwdFile = 'conf\aksKey.pwd'; KeystoreScript = 'bin\aksConfig.bat'
            # The keystore script emits PKCS12 (.p12) instead of JKS when the host runs in FIPS mode
            # - JKS is not FIPS-compliant. Seen in the field: aksConfig.bat reported 'Successfully
            # updated Striim AgentKeyStore' and wrote conf\aks.p12, but every check looked only for
            # aks.jks, so the step failed on a keystore that had been created correctly. JksFile
            # stays as the display/default name; KeystoreFiles is what existence checks and the
            # backup enumerate.
            KeystoreFiles = @('conf\aks.jks', 'conf\aks.p12')
            ServiceSetupScript = 'setupWindowsAgent.ps1'; ServiceConfigDir = 'conf\windowsAgent'
            CompanionServiceNames = @()
            DefaultSubPath = 'striim\Agent'
        }
    }
    return [pscustomobject]@{
        NodeType = 'N'; ProfileName = 'Node'; ServiceName = 'Striim'
        ConfigFile = 'conf\startUp.properties'
        WrapperConfRelPath = $script:WrapperConfRelPaths['N']
        JksFile = 'conf\sks.jks'; PwdFile = 'conf\sksKey.pwd'; KeystoreScript = 'bin\sksConfig.bat'
        KeystoreFiles = @('conf\sks.jks', 'conf\sks.p12')
        ServiceSetupScript = 'setupWindowsService.ps1'; ServiceConfigDir = 'conf\windowsService'
        # setupWindowsService.ps1 registers a second yajsw service, 'Derby' (the metadata repository),
        # and makes 'Striim' depend on it. Stop/deregister must handle it too, or an uninstall leaves
        # an orphaned Derby service pointing at a deleted directory.
        CompanionServiceNames = @('Derby')
        DefaultSubPath = 'striim'
    }
}

function Get-FixedDriveRoots {
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction SilentlyContinue)
    return @($disks | ForEach-Object { $_.DeviceID + '\' })
}

function Get-CandidateInstallPaths {
    param(
        [Parameter(Mandatory)][string[]]$DriveRoots,
        [string]$CurrentDirectory,
        [string]$ScriptDirectory
    )
    $candidates = New-Object System.Collections.ArrayList
    foreach ($root in $DriveRoots) {
        foreach ($sub in @('striim\Agent', 'striim', 'agent', 'Striim Agent')) {
            [void]$candidates.Add((Join-Path $root $sub))
        }
    }
    foreach ($extra in @($CurrentDirectory, $ScriptDirectory)) {
        if (-not [string]::IsNullOrWhiteSpace($extra)) { [void]$candidates.Add($extra) }
    }
    $seen = @{}
    $unique = New-Object System.Collections.ArrayList
    foreach ($c in $candidates) {
        $key = $c.TrimEnd('\').ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            [void]$unique.Add($c)
        }
    }
    return @($unique)
}

function Get-PlatformJarVersion {
    # Version may carry a hotfix letter suffix (Platform-5.4.0.2A.jar) - keep it,
    # since release URLs and display use the full string.
    param([Parameter(Mandatory)][string]$JarFileName)
    # An optional build-tag suffix is ignored (Platform-5.4.2.2-Striim-Nov1.jar -> 5.4.2.2).
    if ($JarFileName -match '^Platform-(\d+(\.\d+)*[A-Za-z]*)(-[A-Za-z0-9_.-]+)?\.jar$') { return $Matches[1] }
    return $null
}

function Test-StriimInstallDir {
    # A path counts as an install when lib\ holds a Platform jar, or when conf markers
    # (conf\agent.conf / conf\startUp.properties) exist ALONGSIDE a lib\ directory.
    # conf remnants WITHOUT lib\ are NOT an install: the wizard goes to the fresh-install
    # interview instead of a maintenance menu it cannot version (field request).
    param([Parameter(Mandatory)][string]$Path)
    $result = [pscustomobject]@{ IsInstall = $false; Type = $null; Version = $null; Path = $Path }
    if (-not (Test-Path $Path -PathType Container)) { return $result }
    $agentConf = Join-Path $Path 'conf\agent.conf'
    $nodeProps = Join-Path $Path 'conf\startUp.properties'
    $libPath = Join-Path $Path 'lib'
    $hasLib = Test-Path $libPath -PathType Container
    $jar = $null
    if ($hasLib) {
        # Use Where-Object + -match (case-insensitive) instead of -Filter to avoid
        # case-sensitivity differences between Windows PowerShell 5.1 and pwsh 7.
        $jar = Get-ChildItem -Path $libPath -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^platform-\d' } |
            Select-Object -First 1
    }
    if ($jar) { $result.Version = Get-PlatformJarVersion -JarFileName $jar.Name }
    if (Test-Path $agentConf)      { $result.Type = 'A' }
    elseif (Test-Path $nodeProps)  { $result.Type = 'N' }
    elseif ($jar) {
        # Jar but no conf: type from the directory name as a best guess.
        $result.Type = if ((Split-Path $Path -Leaf) -imatch 'agent') { 'A' } else { 'N' }
    }
    $result.IsInstall = ($null -ne $jar) -or (($null -ne $result.Type) -and $hasLib)
    return $result
}

function ConvertFrom-ServicePathName {
    # Win32_Service.PathName is either "quoted exe" args or unquoted-exe args.
    #
    # The extracted token is NOT guaranteed to be a rooted path. When yajsw cannot resolve a java
    # executable it logs 'no java exe found. check configuration file. -> using default "java"' and
    # registers the service with a bare 'java.exe ...' command line. Callers that Test-Path the
    # result would then resolve it against the current directory and get $false for a service that
    # registered perfectly well - use Resolve-ServiceExePath instead of Test-Path directly.
    param([Parameter(Mandatory)][string]$PathName)
    if ($PathName -match '^"([^"]+)"') { return $Matches[1] }
    return ($PathName -split '\s+')[0]
}

function Resolve-ServiceExePath {
    # Returns a full path to the service executable, or $null when it cannot be resolved.
    # Handles the bare-name case (e.g. 'java.exe') by falling back to PATH lookup, which is how the
    # SCM itself will resolve it at start time.
    param([Parameter(Mandatory)][string]$PathName)
    $exe = ConvertFrom-ServicePathName -PathName $PathName
    if ([System.IO.Path]::IsPathRooted($exe)) {
        if (Test-Path -LiteralPath $exe) { return $exe }
        return $null
    }
    $cmd = Get-Command -Name $exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return $null
}

function Find-InstallRootFromPath {
    # Walk up parent dirs from a wrapper exe/path until Test-StriimInstallDir passes.
    param([Parameter(Mandatory)][string]$StartPath)
    $dir = $StartPath
    if ($dir -match '\.[A-Za-z0-9]+$') { $dir = Split-Path -Parent $dir }
    while (-not [string]::IsNullOrEmpty($dir)) {
        if ((Test-StriimInstallDir -Path $dir).IsInstall) { return $dir }
        $parent = Split-Path -Parent $dir
        if ([string]::IsNullOrEmpty($parent) -or $parent -eq $dir) { return $null }
        $dir = $parent
    }
    return $null
}

function Find-StriimInstalls {
    # Read-only, no admin. Three layers, cheapest-and-most-reliable first:
    # 1) SCM service PathName, 2) candidate path list on all fixed drives + CWD + script dir,
    # 3) shallow one-level *striim* scan of each drive root. No recursive walking.
    $found = New-Object System.Collections.ArrayList
    $seen = @{}
    $addInstall = {
        param($info, $serviceState)
        $key = $info.Path.TrimEnd('\').ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            [void]$found.Add([pscustomobject]@{
                Path = $info.Path; Type = $info.Type; Version = $info.Version; ServiceState = $serviceState
            })
        }
    }

    # Layer 1: Service Control Manager
    $services = @(Get-CimInstance Win32_Service -Filter "Name='Striim Agent' OR Name='Striim'" -ErrorAction SilentlyContinue)
    foreach ($svc in $services) {
        if ([string]::IsNullOrWhiteSpace($svc.PathName)) { continue }
        $exe = ConvertFrom-ServicePathName -PathName $svc.PathName
        $root = Find-InstallRootFromPath -StartPath $exe
        if ($root) { & $addInstall (Test-StriimInstallDir -Path $root) $svc.State }
    }

    # Layer 2: candidate paths on every fixed drive + CWD + script dir
    $roots = @(Get-FixedDriveRoots)
    $candidates = Get-CandidateInstallPaths -DriveRoots $roots -CurrentDirectory (Get-Location).Path -ScriptDirectory $script:ScriptDir
    foreach ($candidate in $candidates) {
        $info = Test-StriimInstallDir -Path $candidate
        if ($info.IsInstall) { & $addInstall $info $null }
    }

    # Layer 3: shallow drive-root scan (one level deep only)
    foreach ($root in $roots) {
        $dirs = @(Get-ChildItem -Path $root -Directory -Filter '*striim*' -ErrorAction SilentlyContinue)
        foreach ($d in $dirs) {
            $info = Test-StriimInstallDir -Path $d.FullName
            if ($info.IsInstall) { & $addInstall $info $null }
        }
    }

    # Fill in service state for installs found by path
    foreach ($install in $found) {
        if ($null -eq $install.ServiceState) {
            $artifacts = Get-ProfileArtifacts -NodeType $install.Type
            $svc = Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue
            if ($svc) { $install.ServiceState = [string]$svc.Status } else { $install.ServiceState = 'not registered' }
        }
    }

    # Deduplicate: if path A is a proper ancestor of path B and both are the same install type,
    # drop A (the more specific child path is the real install root).
    # This prevents C:\striim from appearing alongside C:\striim\Agent as a second entry.
    $deduped = New-Object System.Collections.ArrayList
    foreach ($a in $found) {
        $aLower = $a.Path.TrimEnd('\').ToLowerInvariant()
        $dominated = $false
        foreach ($b in $found) {
            if ($a.Path -ieq $b.Path) { continue }
            $bLower = $b.Path.TrimEnd('\').ToLowerInvariant()
            if ($a.Type -eq $b.Type -and $bLower.StartsWith($aLower + '\')) {
                $dominated = $true; break
            }
        }
        if (-not $dominated) { [void]$deduped.Add($a) }
    }
    return @($deduped)
}

function Select-StriimInstall {
    # Always offer a manual path, even when exactly one install was auto-detected.
    #
    # Discovery only reaches an install through the SCM (so only if its service is registered), a
    # fixed candidate path list, a one-level *striim* scan of each drive root, or the current/script
    # directory. An install at a non-standard path such as C:\Striim-2\Agent is therefore invisible
    # whenever its service is deregistered - which is exactly the state a half-finished uninstall
    # leaves behind, and precisely when you most need to point the wizard at it. Without this the
    # only workaround is to cd into the directory first.
    param([Parameter(Mandatory)][object[]]$Installs)
    $list = @($Installs)
    $manual = [pscustomobject]@{ IsManualEntry = $true }
    $choice = Show-PickList -Title 'Striim installs found - pick one:' -Items (@($list) + @($manual)) -DisplayWith {
        param($i)
        if ($i.PSObject.Properties['IsManualEntry']) { return 'Enter a path not listed above' }
        $typeName = if ($i.Type -eq 'A') { 'Agent' } else { 'Node' }
        $ver = if ($i.Version) { $i.Version } else { 'unknown version' }
        '{0}  ({1}, {2}, service: {3})' -f $i.Path, $typeName, $ver, $i.ServiceState
    }
    if (-not $choice.PSObject.Properties['IsManualEntry']) { return $choice }

    while ($true) {
        $entered = Read-Host 'Full path to the Striim install (e.g. C:\Striim-2\Agent)'
        if ([string]::IsNullOrWhiteSpace($entered)) { return $null }
        $entered = $entered.Trim().Trim('"')
        $info = Test-StriimInstallDir -Path $entered
        if ($info.IsInstall) {
            $artifacts = Get-ProfileArtifacts -NodeType $info.Type
            $svc = Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue
            return [pscustomobject]@{
                Path = $info.Path; Type = $info.Type; Version = $info.Version
                ServiceState = if ($svc) { [string]$svc.Status } else { 'not registered' }
            }
        }
        # Someone choosing 'enter a path' wants a location the wizard did not find, and there are
        # two reasons for that: discovery missed an existing install, or they want to install here.
        # Rejecting the second case with a warning about Platform jars sends them hunting for the
        # right menu, so offer it directly.
        Write-Log -Level Warn -Message "$entered does not contain a Striim install (no lib\ with a Platform jar)."
        if (Confirm-UserChoice -Prompt "Install a new Striim there instead?" -DefaultChoice 'y') {
            return [pscustomobject]@{ IsFreshInstallTarget = $true; Path = $entered }
        }
        Write-Log -Level Info -Message 'Enter another path, or press Enter to go back.'
    }
}

function Find-StriimConfigBackups {
    # Read-only scan of <fixed drive>:\striim_backups\*\ for completed config backups.
    # backup-manifest.txt is written LAST by Backup-StriimConfig, so its presence marks a
    # complete backup; the conf file must match the profile being installed (agent vs node).
    param([Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType)
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $found = New-Object System.Collections.ArrayList
    foreach ($root in @(Get-FixedDriveRoots)) {
        $backupRoot = Join-Path $root 'striim_backups'
        if (-not (Test-Path $backupRoot -PathType Container)) { continue }
        foreach ($dir in @(Get-ChildItem -Path $backupRoot -Directory -ErrorAction SilentlyContinue)) {
            $manifest = Join-Path $dir.FullName 'backup-manifest.txt'
            if (-not (Test-Path $manifest)) { continue }
            $confPath = Join-Path $dir.FullName $artifacts.ConfigFile
            if (-not (Test-Path $confPath)) { continue }
            [void]$found.Add([pscustomobject]@{
                Path        = $dir.FullName
                Name        = $dir.Name
                When        = $dir.LastWriteTime
                Source      = [string](Get-Content -Path $manifest -TotalCount 1)
                ConfigPath  = $confPath
                HasKeystore = ($null -ne (Get-ExistingKeystorePath -InstallPath $dir.FullName -NodeType $artifacts.NodeType)) -and
                              (Test-Path (Join-Path $dir.FullName $artifacts.PwdFile))
                JarNames    = @(Get-ChildItem -Path (Join-Path $dir.FullName 'lib') -Filter '*.jar' -File -ErrorAction SilentlyContinue |
                                  ForEach-Object { $_.Name })
            })
        }
    }
    return @($found | Sort-Object When -Descending)
}
#endregion Detect

#region Interview
function Get-DefaultMemMax {
    # Suggested MEM_MAX for a fresh install: 65% of physical RAM, rounded to the nearest GB
    # (minimum 1g). '' when RAM cannot be read, which keeps Striim's own default.
    $ram = (Get-SystemSpecs).RamGB
    if (-not $ram) { return '' }
    $gb = [math]::Max(1, [int][math]::Round([double]$ram * 0.65, [MidpointRounding]::AwayFromZero))
    return "${gb}g"
}

function Get-SystemSpecs {
    $ram = $null; $cores = $null
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    if ($cs) { $ram = [math]::Round([double]$cs.TotalPhysicalMemory / 1GB, 2) }
    $procs = @(Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue)
    if ($procs.Count -gt 0) {
        $cores = 0
        foreach ($p in $procs) { $cores += $p.NumberOfCores }
    }
    return [pscustomobject]@{ Cores = $cores; RamGB = $ram }
}

function Get-DriveTable {
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' -ErrorAction SilentlyContinue)
    $systemDrive = $env:SystemDrive
    return @($disks | ForEach-Object {
        [pscustomobject]@{
            Drive       = $_.DeviceID
            FreeGB      = [math]::Round([double]$_.FreeSpace / 1GB, 1)
            TotalGB     = [math]::Round([double]$_.Size / 1GB, 1)
            PercentFree = if ($_.Size) { [math]::Round(([double]$_.FreeSpace / [double]$_.Size) * 100, 1) } else { 0 }
            Note        = if ($_.DeviceID -ieq $systemDrive) { '(system)' } else { '' }
        }
    })
}

function Show-DriveTable {
    param([Parameter(Mandatory)][object[]]$Drives)
    Write-Host ''
    Write-Host ('{0,-7} {1,10} {2,10}   {3}' -f 'Drive', 'Free', 'Total', 'Note') -ForegroundColor Cyan
    foreach ($d in $Drives) {
        Write-Host ('{0,-7} {1,7} GB {2,7} GB   {3}' -f $d.Drive, $d.FreeGB, $d.TotalGB, $d.Note)
    }
}

function Show-SystemSnapshot {
    $specs = Get-SystemSpecs
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    Write-Host "`n--- System snapshot ---" -ForegroundColor Cyan
    Write-Host ('  OS:          {0}' -f $(if ($os) { $os.Caption } else { 'unknown' }))
    Write-Host ('  PowerShell:  {0}' -f $PSVersionTable.PSVersion)
    Write-Host ('  CPU cores:   {0}' -f $specs.Cores)
    Write-Host ('  RAM:         {0} GB' -f $specs.RamGB)
    Write-Host ''
    Write-Host '--- Striim agent requirements (for reference) ---' -ForegroundColor Cyan
    Write-Host '  Disk: 500 MB minimum; never let the drive drop below 10% free.'
    Write-Host '  RAM:  256 MB - 1 GB depending on adapters in use.'
    Write-Host '  CPU:  plan +1 core per 2 MSJet instances (N cores ~ 2N MSJet sources).'
    if ($specs.RamGB -and $specs.RamGB -lt 1) {
        Write-Log -Level Warn -Message 'This machine has less than 1 GB RAM - below the comfortable range for most adapters.'
    }
}

function Get-RemoteUrlStatus {
    # Does a release URL exist? Returns Exists = $true / $false / $null (could not tell) plus a Detail
    # for the message. Typo'd versions fail in about a second, not after a 10-minute download.
    #
    # The old check was one .NET HEAD request whose every failure - TLS handshake, proxy, timeout,
    # a server that rejects HEAD - came back as $false, so the user was told the version might not
    # exist when the real problem was the check itself. Now: curl.exe first (Schannel, honours the
    # same settings as the actual download), then HttpClient; HEAD first, then a 1-byte ranged GET
    # when HEAD is refused; and a network failure is reported as such, not as 'not found'.
    param([Parameter(Mandatory)][string]$Uri)
    $codes = New-Object System.Collections.ArrayList
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($mode in @('head', 'range')) {
                $curlArgs = @('--location', '--silent', '--max-time', '15', '--output', 'NUL', '--write-out', '%{http_code}')
                $curlArgs += if ($mode -eq 'head') { @('--head') } else { @('--range', '0-0') }
                $out = (& $curl.Source @curlArgs $Uri 2>$null | Out-String).Trim()
                $code = 0
                [void][int]::TryParse($out, [ref]$code)
                if ($code -eq 0) {
                    return [pscustomobject]@{ Exists = $null; Detail = "could not connect (curl exit $LASTEXITCODE)" }
                }
                [void]$codes.Add($code)
                if ($code -ge 200 -and $code -lt 300) { return [pscustomobject]@{ Exists = $true; Detail = "HTTP $code" } }
                if ($code -eq 404) { return [pscustomobject]@{ Exists = $false; Detail = 'HTTP 404' } }
                # 403/405 etc. on HEAD: some servers refuse HEAD - retry as a ranged GET.
            }
        } finally {
            $ErrorActionPreference = $old
        }
    } else {
        $client = $null
        try {
            $client = New-Object System.Net.Http.HttpClient
            $client.Timeout = [TimeSpan]::FromSeconds(15)
            foreach ($mode in @('head', 'range')) {
                $method = if ($mode -eq 'head') { [System.Net.Http.HttpMethod]::Head } else { [System.Net.Http.HttpMethod]::Get }
                $request = New-Object System.Net.Http.HttpRequestMessage ($method, $Uri)
                if ($mode -eq 'range') { $request.Headers.Range = New-Object System.Net.Http.Headers.RangeHeaderValue (0, 0) }
                $response = $client.SendAsync($request, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
                $code = [int]$response.StatusCode
                $response.Dispose()
                [void]$codes.Add($code)
                if ($code -ge 200 -and $code -lt 300) { return [pscustomobject]@{ Exists = $true; Detail = "HTTP $code" } }
                if ($code -eq 404) { return [pscustomobject]@{ Exists = $false; Detail = 'HTTP 404' } }
            }
        } catch {
            $e = $_.Exception
            while ($e.InnerException) { $e = $e.InnerException }
            return [pscustomobject]@{ Exists = $null; Detail = "could not connect ($($e.Message))" }
        } finally {
            if ($client) { $client.Dispose() }
        }
    }
    # Only non-404 errors seen (e.g. 403 from a storage bucket for a missing key, or a proxy block).
    return [pscustomobject]@{ Exists = $null; Detail = "server answered HTTP $(@($codes) -join ', ')" }
}

function Read-StriimVersion {
    # -SuggestedVersion pre-fills the prompt with the version already installed, so a reinstall of
    # an existing 5.4.0.2A does not default to the newest known release and quietly become an
    # upgrade. Explicitly typing another version still works; option [6] remains the upgrade path.
    param(
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [string]$SuggestedVersion
    )
    $default = if ($SuggestedVersion) { $SuggestedVersion } else { $script:DefaultStriimVersion }
    while ($true) {
        $raw = Read-Host -Prompt "Striim version to install [$default]"
        if ([string]::IsNullOrWhiteSpace($raw)) { $raw = $default }
        $raw = $raw.Trim()
        $gate = Test-StriimVersionSupported -VersionString $raw
        if (-not $gate.Supported) {
            Write-Log -Level Warn -Message $gate.Reason
            continue
        }
        if ($gate.Warning) {
            Write-Log -Level Warn -Message $gate.Warning
            if (-not (Confirm-UserChoice -Prompt 'Continue with this early-5.0.x version anyway?' -DefaultChoice 'n')) { continue }
        }
        $mainEntry = $script:AllDownloads | Where-Object { $_.Category -eq 'MainInstaller' -and $_.NodeType -eq $NodeType } | Select-Object -First 1
        $resolved = Resolve-ManifestEntry -Entry $mainEntry -TargetVersion $raw
        # Offline bundle: the installer is already staged in downloads\, so there is nothing to check.
        if (Test-Path -LiteralPath (Join-Path $script:DownloadDir $resolved.Name)) {
            Write-Log -Level Success -Message "Found $($resolved.Name) in $script:DownloadDir - using the staged download (release server not checked)."
            return $raw
        }
        Write-Log -Level Info -Message "Checking the release server: $($resolved.Url)"
        $status = Get-RemoteUrlStatus -Uri $resolved.Url
        if ($status.Exists -eq $true) {
            Write-Log -Level Success -Message "Version $raw is available on the release server."
            return $raw
        }
        if ($status.Exists -eq $false) {
            Write-Log -Level Warn -Message "Striim $raw was not found on the release server ($($status.Detail)). Check the version number."
            if (Confirm-UserChoice -Prompt 'Use this version anyway (only if you have a pre-staged downloads\ bundle)?' -DefaultChoice 'n') {
                return $raw
            }
            continue
        }
        # Could not tell. Not evidence that the version is wrong, so default to continuing.
        Write-Log -Level Warn -Message "Could not check $raw against the release server: $($status.Detail). The download step will show whether it exists."
        if (Confirm-UserChoice -Prompt "Continue with ${raw}?" -DefaultChoice 'y') {
            return $raw
        }
    }
}

function Resolve-InstallPathChoice {
    # Bare letter -> <letter>:\striim\Agent (Agent) or <letter>:\striim (Node); otherwise full rooted path.
    param(
        [AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][string]$DefaultPath
    )
    if ([string]::IsNullOrWhiteSpace($Text)) { return $DefaultPath }
    $trimmed = $Text.Trim()
    if ($trimmed -match '^([A-Za-z]):?$') {
        $letter = $Matches[1].ToUpper()
        $sub = (Get-ProfileArtifacts -NodeType $NodeType).DefaultSubPath
        return Join-Path "${letter}:\" $sub
    }
    if ($trimmed -match '^[A-Za-z]:\\') { return $trimmed }
    throw "Enter a drive letter (e.g. 'D') or a full path (e.g. 'D:\striim\Agent')."
}

function Read-InstallPath {
    # -SuggestedPath pre-fills the prompt. Used when the user already named a path earlier in the
    # flow (e.g. typed one at the install picker), so they are not asked for it twice.
    param(
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [string]$SuggestedPath
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $default = if ($SuggestedPath) { $SuggestedPath } else { Join-Path "$env:SystemDrive\" $artifacts.DefaultSubPath }
    $drives = @(Get-DriveTable)
    Show-DriveTable -Drives $drives
    while ($true) {
        $raw = Read-Host -Prompt "Install path [$default]  (pick a letter, e.g. 'D', or type a full path)"
        $resolved = $null
        try {
            $resolved = Resolve-InstallPathChoice -Text $raw -NodeType $NodeType -DefaultPath $default
        } catch {
            Write-Log -Level Warn -Message $_.Exception.Message
            continue
        }
        $letter = $resolved.Substring(0, 1).ToUpper()
        $info = $drives | Where-Object { $_.Drive -ieq "${letter}:" } | Select-Object -First 1
        if (-not $info) {
            Write-Log -Level Warn -Message "Drive ${letter}: is not a fixed local drive."
            continue
        }
        # The 500 MB / 10%-free check runs against the CHOSEN drive.
        if ($info.FreeGB -lt 0.5) {
            Write-Log -Level Warn -Message "Drive ${letter}: has under 500 MB free - below the Striim minimum."
            if (-not (Confirm-UserChoice -Prompt 'Continue anyway?' -DefaultChoice 'n')) { continue }
        } elseif ($info.PercentFree -lt 10) {
            Write-Log -Level Warn -Message "Drive ${letter}: is under 10% free - Striim must never drop below 10% free disk."
            if (-not (Confirm-UserChoice -Prompt 'Continue anyway?' -DefaultChoice 'n')) { continue }
        }
        if ($NodeType -eq 'N' -and $info.FreeGB -lt 15) {
            Write-Log -Level Warn -Message 'Node installs: 15 GB free is recommended (advisory - not blocking).'
        }
        # The yajsw service definition repeats the install path ~8 times (wrapper_home, wrapper.config,
        # working.dir, jna_tmpdir x2, classpath, java.library.path, com.webaction.agent.home). A long
        # path pushes the generated command line past the Windows limit, and the service then fails to
        # spawn with 'The filename or extension is too long' in yajsw_agent\log\wrapper.log - while the
        # agent's own logs stay empty, because the JVM never starts. Warn before that happens.
        if ($resolved.Length -gt $script:MaxComfortableInstallPathLength) {
            Write-Log -Level Warn -Message ("Install path is {0} characters. The Windows service definition repeats it several times and can exceed the command-line length limit, leaving a registered service that cannot start ('The filename or extension is too long'). A short path such as {1}\{2} is strongly recommended." -f $resolved.Length, $resolved.Substring(0, 2), (Get-ProfileArtifacts -NodeType $NodeType).DefaultSubPath)
            if (-not (Confirm-UserChoice -Prompt 'Use this long path anyway?' -DefaultChoice 'n')) { continue }
        }
        return $resolved
    }
}

$script:JdbcDriverCatalog = @(
    [pscustomobject]@{ Key = 'mariadb';  Label = 'MariaDB (v2.4.3)';                                          Kind = 'Download'; ManifestName = 'mariadb-java-client-2.4.3.jar';                      RequiredFiles = @();                                    PathIsDirectory = $false }
    [pscustomobject]@{ Key = 'mysql';    Label = 'MySQL / MemSQL (Connector/J 8.0.30)';                       Kind = 'Download'; ManifestName = 'mysql-connector-java-8.0.30.jar';                       RequiredFiles = @();                                    PathIsDirectory = $false }
    [pscustomobject]@{ Key = 'oracle';   Label = 'Oracle Instant Client (for OJet)';                          Kind = 'Download'; ManifestName = 'instantclient-basic-windows.x64-21.6.0.0.0dbru.zip'; RequiredFiles = @();                                    PathIsDirectory = $false }
    [pscustomobject]@{ Key = 'postgres'; Label = 'PostgreSQL (v42.2.27)';                                     Kind = 'Download'; ManifestName = 'postgresql-42.2.27.jar';                             RequiredFiles = @();                                    PathIsDirectory = $false }
    [pscustomobject]@{ Key = 'nonstop';  Label = 'HP NonStop (manual path to t4sqlmx.jar)';                   Kind = 'Manual';   ManifestName = $null;                                               RequiredFiles = @('t4sqlmx.jar');                       PathIsDirectory = $false }
    [pscustomobject]@{ Key = 'teradata'; Label = 'Teradata (manual dir with terajdbc4.jar + tdgssconfig.jar)'; Kind = 'Manual';  ManifestName = $null;                                               RequiredFiles = @('terajdbc4.jar', 'tdgssconfig.jar'); PathIsDirectory = $true }
    [pscustomobject]@{ Key = 'vertica';  Label = 'Vertica (manual path to vertica-jdbc-*.jar)';               Kind = 'Manual';   ManifestName = $null;                                               RequiredFiles = @('vertica-jdbc-*.jar');                PathIsDirectory = $false }
)

function Test-ClusterReachability {
    # servernode.address may be a comma-separated list (HA clusters) - reachable when ANY
    # listed address answers on the auth port. Raw TcpClient with a 5 s cap per address:
    # Test-NetConnection has no timeout and hangs ~21 s+ per unreachable host.
    param(
        [Parameter(Mandatory)][string]$ServerAddress,
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 5000
    )
    foreach ($addr in @($ServerAddress -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $task = $client.ConnectAsync($addr, $Port)
            if ($task.Wait($TimeoutMs) -and $client.Connected) { return $true }
        } catch {
            # Connection refused / DNS failure surfaces as AggregateException - just not reachable.
        } finally {
            $client.Dispose()
        }
    }
    return $false
}

function Read-ClusterSettings {
    # Optional -Defaults (from a prior config backup or the live config) prefill the
    # prompts; Enter accepts the bracketed value, typing replaces it.
    param([object]$Defaults = $null, [ValidateSet('A', 'N')][string]$NodeType = 'A')
    $defCluster = if ($Defaults) { [string]$Defaults.ClusterName } else { '' }
    $defServer  = if ($Defaults) { [string]$Defaults.ServerAddress } else { '' }
    $defHttps   = if ($Defaults -and -not $Defaults.HttpsEnabled) { 'n' } else { 'y' }
    $clusterName = ''
    while ([string]::IsNullOrWhiteSpace($clusterName)) { $clusterName = Read-PromptWithDefault -Prompt 'Cluster name' -Default $defCluster }
    if ($NodeType -eq 'N') {
        # A Node IS the cluster member: there is no remote server to name and nothing listening yet,
        # so the server-address/port/HTTPS questions and the reachability probe are Agent-only.
        # Asking them here produced a guaranteed 'port 9081 unreachable' warning on every fresh Node
        # install, and Write-AgentConfig never wrote the answers to startUp.properties anyway.
        return [pscustomobject]@{
            ClusterName = $clusterName.Trim(); ServerAddress = ''; HttpsEnabled = $true; AuthPort = 9081
            HttpPort = ''; HttpsPort = ''; HazelcastPort = ''; SmartRouting = 'true'
            Reachable = $true   # nothing to probe - see above
        }
    }
    $serverAddress = ''
    while ([string]::IsNullOrWhiteSpace($serverAddress)) { $serverAddress = Read-PromptWithDefault -Prompt 'Striim server node address (hostname or IP)' -Default $defServer }
    $https = Confirm-UserChoice -Prompt 'Is HTTPS enabled on the cluster?' -DefaultChoice $defHttps
    # Transport ports. 9080/9081/5701 are the Striim defaults, but a cluster reached through
    # Kubernetes NodePorts, a load balancer, or a port-remapping proxy listens elsewhere - seen in
    # the field on 30002/30003/30000. The installer never asked for these and never wrote them, so
    # the values had to be hand-edited into agent.conf after every install, and an upgrade silently
    # reset them. Defaults are pre-filled from the existing install on reinstall/upgrade.
    $defHttpPort  = if ($Defaults -and $Defaults.PSObject.Properties['HttpPort']  -and $Defaults.HttpPort)  { [string]$Defaults.HttpPort }  else { '9080' }
    $defHttpsPort = if ($Defaults -and $Defaults.PSObject.Properties['HttpsPort'] -and $Defaults.HttpsPort) { [string]$Defaults.HttpsPort } else { '9081' }
    $defHazelcast = if ($Defaults -and $Defaults.PSObject.Properties['HazelcastPort'] -and $Defaults.HazelcastPort) { [string]$Defaults.HazelcastPort } else { '' }
    $defSmart     = if ($Defaults -and $Defaults.PSObject.Properties['SmartRouting'] -and $Defaults.SmartRouting -eq 'false') { 'n' } else { 'y' }
    $httpPort  = Read-PortValue -Prompt 'Cluster HTTP port'  -Default $defHttpPort
    $httpsPort = Read-PortValue -Prompt 'Cluster HTTPS port' -Default $defHttpsPort
    $hazelcastPort = Read-PortValue -Prompt 'Hazelcast port (Enter to leave at the cluster default)' -Default $defHazelcast -AllowEmpty
    # smartrouting=false tells the Hazelcast client not to connect to individual cluster members,
    # which is required whenever members are not directly reachable (NodePorts, LB, NAT).
    $smartRouting = Confirm-UserChoice -Prompt 'Can this host reach every cluster member directly? (answer n behind a load balancer or Kubernetes NodePorts)' -DefaultChoice $defSmart
    $port = if ($https) { [int]$httpsPort } else { [int]$httpPort }
    # Immediate, non-blocking reachability probe - surface firewall problems NOW. Uses the port the
    # agent will actually use, not a hardcoded 9080/9081.
    $reachable = Test-ClusterReachability -ServerAddress $serverAddress.Trim() -Port $port
    if ($reachable) {
        Write-Log -Level Success -Message "Cluster auth port $port on $serverAddress is reachable."
    } else {
        Write-Log -Level Warn -Message "Cannot reach $serverAddress on auth port $port from this host right now. Fix your firewall/VPN - you can continue anyway. (FYI for your network team: the agent also needs inbound TCP 5701 (Hazelcast) and outbound TCP 49152-65535.)"
    }
    return [pscustomobject]@{
        ClusterName   = $clusterName.Trim()
        ServerAddress = $serverAddress.Trim()
        HttpsEnabled  = $https
        AuthPort      = $port
        HttpPort      = $httpPort
        HttpsPort     = $httpsPort
        HazelcastPort = $hazelcastPort
        SmartRouting  = if ($smartRouting) { 'true' } else { 'false' }
        Reachable     = $reachable
    }
}

function Read-PortValue {
    # A TCP port, or empty when -AllowEmpty and the user skips. Rejects anything outside 1-65535 so
    # a typo cannot silently produce an unreachable agent.
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [AllowEmptyString()][string]$Default = '',
        [switch]$AllowEmpty
    )
    while ($true) {
        $raw = (Read-PromptWithDefault -Prompt $Prompt -Default $Default).Trim()
        if ([string]::IsNullOrWhiteSpace($raw)) {
            if ($AllowEmpty) { return '' }
            Write-Log -Level Warn -Message 'A port is required.'
            continue
        }
        if ($raw -match '^\d+$' -and [int]$raw -ge 1 -and [int]$raw -le 65535) { return $raw }
        Write-Log -Level Warn -Message "'$raw' is not a valid TCP port (1-65535)."
    }
}

function Read-ManualDriverPath {
    # Validated immediately at interview time (spec 2.2.8) - not at execute time.
    param([Parameter(Mandatory)][object]$Driver)
    while ($true) {
        $what = if ($Driver.PathIsDirectory) { 'directory containing' } else { 'full path to' }
        $raw = Read-Host -Prompt ("[{0}] Enter the {1} {2} (or 'skip')" -f $Driver.Label, $what, ($Driver.RequiredFiles -join ' + '))
        if ($raw.Trim().ToLower() -eq 'skip') { return $null }
        $candidate = $raw.Trim().Trim('"')
        if ($Driver.PathIsDirectory) {
            $allFound = $true
            foreach ($req in $Driver.RequiredFiles) {
                if (-not (Test-Path (Join-Path $candidate $req))) { $allFound = $false }
            }
            if ($allFound) { return $candidate }
            Write-Log -Level Warn -Message "Could not find $($Driver.RequiredFiles -join ' and ') in '$candidate'."
        } else {
            $pattern = $Driver.RequiredFiles[0]
            if ((Test-Path $candidate -PathType Leaf) -and ((Split-Path $candidate -Leaf) -like $pattern)) { return $candidate }
            Write-Log -Level Warn -Message "'$candidate' does not exist or does not match $pattern."
        }
    }
}

function Read-JdbcDriverSelection {
    # One multi-select checklist replaces the OG loop-menu.
    Write-Host "`nJDBC drivers to install into lib\:" -ForegroundColor Cyan
    for ($i = 0; $i -lt $script:JdbcDriverCatalog.Count; $i++) {
        Write-Host ('  [{0}] {1}' -f ($i + 1), $script:JdbcDriverCatalog[$i].Label)
    }
    $indexes = @()
    while ($true) {
        $raw = Read-Host -Prompt "Select drivers (e.g. '1,4'), 'all', or Enter for none"
        try {
            $indexes = ConvertTo-SelectionIndexes -Text $raw -OptionCount $script:JdbcDriverCatalog.Count
            break
        } catch {
            Write-Log -Level Warn -Message $_.Exception.Message
        }
    }
    $selection = New-Object System.Collections.ArrayList
    foreach ($idx in $indexes) {
        $driver = $script:JdbcDriverCatalog[$idx - 1]
        $manualPath = $null
        if ($driver.Kind -eq 'Manual') {
            $manualPath = Read-ManualDriverPath -Driver $driver
            if ($null -eq $manualPath) {
                Write-Log -Level Info -Message "Skipping $($driver.Label)."
                continue
            }
        }
        [void]$selection.Add([pscustomobject]@{
            Key = $driver.Key; Label = $driver.Label; Kind = $driver.Kind
            ManifestName = $driver.ManifestName; ManualPath = $manualPath
        })
    }
    return @($selection)
}

function Read-OptionalSecurePassword {
    param([Parameter(Mandatory)][string]$Prompt)
    Write-Host "$Prompt (press Enter to skip)" -ForegroundColor Yellow
    $secure = Read-Host -AsSecureString
    if ($secure.Length -eq 0) { return $null }
    return $secure
}

function Get-OptionalProperty {
    # $Object.$Name, or $null when the object or property is absent (Set-StrictMode-safe).
    param($Object, [Parameter(Mandatory)][string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

function Test-JoinCluster {
    # True for the 'NEW server joining an EXISTING cluster' profile.
    param([Parameter(Mandatory)][object]$Interview)
    return [bool](Get-OptionalProperty $Interview 'JoinCluster')
}

function Test-NoDerby {
    # True when the Node's service is (to be) registered WITHOUT the bundled Derby service:
    # setupWindowsService.ps1 -noderby, as Striim documents for servers added to a cluster.
    param([Parameter(Mandatory)][object]$Interview)
    return [bool](Get-OptionalProperty $Interview 'NoDerby')
}

function Get-DefaultIPv4Address {
    # This host's primary IPv4 address (the one on the default route), or '' when it cannot be read.
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Sort-Object RouteMetric | Select-Object -First 1
        $ip = Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex -ErrorAction Stop | Select-Object -First 1
        if ($ip) { return [string]$ip.IPAddress }
    } catch { }
    return ''
}

function Read-JoinClusterInterview {
    # Interview for installing a NEW Striim Node on this machine and joining it to an existing cluster,
    # following Striim's 'Adding a server to a cluster in Microsoft Windows':
    #   - service registered with setupWindowsService.ps1 -noderby (no Derby on added servers)
    #   - sks.p12 (or sks.jks), sksKey.pwd and startUp.properties copied from the first server; no
    #     sksConfig run here
    #   - Interfaces set to this server's IP if it is set; with IsTcpIpCluster=true, this IP added to
    #     ServerNodeAddress, which must be identical on every server (so the others need the same edit)
    # The three files are copied at interview time (unelevated) into the working dir: the elevated run
    # cannot see the user's mapped drives, and an offline host has no other way to reach them.
    param([string]$SuggestedPath, [string]$SuggestedVersion)
    $n = Get-ProfileArtifacts -NodeType 'N'
    Write-Host ''
    Write-Host ('!' * 74) -ForegroundColor Yellow
    Write-Host '  ADD A NEW SERVER TO AN EXISTING CLUSTER' -ForegroundColor Yellow
    Write-Host '  This installs a NEW Striim Node on THIS machine and joins it to a cluster that is'
    Write-Host '  already running. It does not install anything on, or change, the existing servers -'
    Write-Host '  if the cluster uses TCP/IP discovery you will be given one line to add on each of them.'
    Write-Host ''
    Write-Host '  You need these 3 files from the first server''s striim\conf folder:'
    Write-Host '    sks.p12 (or sks.jks), sksKey.pwd, startUp.properties'
    Write-Host '  Copy them to this machine, or use a network path (e.g. \\node1\c$\striim\conf).'
    Write-Host '  They hold secrets - delete your copies after the install.'
    Write-Host '  This server must run the same Striim version as the cluster.'
    Write-Host ('!' * 74) -ForegroundColor Yellow
    if (-not (Confirm-UserChoice -Prompt 'Create a NEW Node here and join it to an existing cluster?' -DefaultChoice 'y')) { return $null }

    # --- the first server's files ---
    $staging = Join-Path $script:WorkingDir 'join-cluster'
    while ($true) {
        $src = (Read-Host -Prompt 'Folder with sks.p12, sksKey.pwd and startUp.properties (Enter to go back)').Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($src)) {
            Write-Log -Level Info -Message 'No folder given - back to the profile menu. Get the three files from the first server, then pick option 3 again.'
            return $null
        }
        $ks = @($n.KeystoreFiles | ForEach-Object { Split-Path $_ -Leaf } | Where-Object { Test-Path -LiteralPath (Join-Path $src $_) })
        $missing = @()
        if ($ks.Count -eq 0) { $missing += 'sks.p12 (or sks.jks)' }
        foreach ($f in @((Split-Path $n.PwdFile -Leaf), (Split-Path $n.ConfigFile -Leaf))) {
            if (-not (Test-Path -LiteralPath (Join-Path $src $f))) { $missing += $f }
        }
        if ($missing.Count -eq 0) { break }
        Write-Log -Level Warn -Message "Not found in ${src}: $($missing -join ', ')."
    }
    if (Test-Path $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $staging | Out-Null
    foreach ($f in @($ks + (Split-Path $n.PwdFile -Leaf) + (Split-Path $n.ConfigFile -Leaf))) {
        Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $staging $f) -Force
    }
    Write-Log -Level Info -Message "Copied the cluster's keystore and startUp.properties to $staging (removed once installed)."
    $srcProps = Join-Path $staging (Split-Path $n.ConfigFile -Leaf)
    $clusterName = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'WAClusterName')
    if ([string]::IsNullOrWhiteSpace($clusterName)) { throw "startUp.properties from $src has no WAClusterName - is it from a configured Striim server?" }
    $license = [ordered]@{}
    foreach ($prop in @('CompanyName', 'LicenceKey', 'ProductKey')) {
        $v = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName $prop)
        if (-not [string]::IsNullOrWhiteSpace($v)) { $license[$prop] = $v }
    }
    if (-not $license.Contains('LicenceKey')) {
        Write-Log -Level Warn -Message 'The copied startUp.properties has no LicenceKey. Striim cannot form a multi-server cluster on a trial licence.'
    }
    $mdb = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'MetadataDb')
    if ([string]::IsNullOrWhiteSpace($mdb) -or $mdb -ieq 'derby') {
        Write-Log -Level Warn -Message "The cluster's metadata repository is Derby on the first server. Striim recommends Oracle or PostgreSQL for multi-server clusters, and this server will not run its own Derby. Check that MetaDataRepositoryLocation in startUp.properties points at the first server (not localhost) before starting."
    } else {
        Write-Log -Level Info -Message "Cluster '$clusterName' uses a $mdb metadata repository - this server will use the same one. Do NOT re-run the repository SQL scripts."
    }

    # Files first, so going back from a missing-files prompt loses no other answers.
    Write-Host "`nEnter the version the existing cluster runs - all servers in a cluster must match." -ForegroundColor Cyan
    $targetVersion = Read-StriimVersion -NodeType 'N' -SuggestedVersion $SuggestedVersion
    $installPath = Read-InstallPath -NodeType 'N' -SuggestedPath $SuggestedPath

    # --- this server's address and cluster discovery ---
    $myIp = ''
    while ([string]::IsNullOrWhiteSpace($myIp)) { $myIp = (Read-PromptWithDefault -Prompt "This server's IP address (as the other servers reach it)" -Default (Get-DefaultIPv4Address)).Trim() }
    $setInterfaces = -not [string]::IsNullOrWhiteSpace([string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'Interfaces'))
    $tcp = ([string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'IsTcpIpCluster')) -ieq 'true'
    $existingList = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'ServerNodeAddress')
    $newList = ''
    if ($tcp) {
        $addrs = @($existingList -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($addrs -notcontains $myIp) { $addrs += $myIp }
        $newList = $addrs -join ','
        $others = @($addrs | Where-Object { $_ -ne $myIp })
        if ($others.Count -gt 0) {
            if (Test-ClusterReachability -ServerAddress ($others -join ',') -Port 5701) {
                Write-Log -Level Success -Message 'Cluster port 5701 answers on an existing server.'
            } else {
                Write-Log -Level Warn -Message "Cannot reach TCP 5701 on $($others -join ', ') from here. Open 5701 between all servers (both directions) before starting - you can continue anyway."
            }
        }
    } else {
        Write-Log -Level Info -Message 'The cluster uses multicast discovery (IsTcpIpCluster is not true) - no address list to update.'
    }

    $memSrc = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'MEM_MAX')
    $memDefault = if ($memSrc) { $memSrc } else { Get-DefaultMemMax }
    $memMax = Read-HeapSizeValue -Prompt 'MEM_MAX max heap for THIS server (default: the first server''s value, else 65% of RAM)' -Default $memDefault
    $integratedSecurity = Confirm-UserChoice -Prompt 'Use SQL Server Integrated Security (NT auth, places sqljdbc_auth.dll in System32)?' -DefaultChoice 'n'
    $installService = Confirm-UserChoice -Prompt 'Register Striim as a Windows service (without Derby)?' -DefaultChoice 'y'

    return [pscustomobject]@{
        NodeType = 'N'; Version = $targetVersion; InstallPath = $installPath
        ClusterName = $clusterName; ServerAddress = ''; HttpsEnabled = $true; AuthPort = 9081
        HttpPort = ''; HttpsPort = ''; HazelcastPort = ''; SmartRouting = 'true'; ClusterReachable = $true
        NodeLicense = $license; MemMax = $memMax
        MemMin = [string](Get-ConfigProperty -ConfigPath $srcProps -PropertyName 'MEM_MIN')
        IntegratedSecurity = $integratedSecurity; Drivers = @(); InstallService = $installService
        KeystorePassword = $null; SysPassword = $null; AdminPassword = $null
        MdrType = $null; MdrPassword = $null; MdrLocation = $null; MdrDbName = $null; MdrUser = $null
        RestoreFrom = $null; RestoreKeystore = $false
        JoinCluster = $true; NoDerby = $true; JoinStagingDir = $staging
        NodeAddress = $myIp; SetInterfaces = $setInterfaces; IsTcpIpCluster = $tcp; ServerNodeAddress = $newList
        SourceMetadataDb = $(if ($mdb) { $mdb } else { 'derby' })
    }
}

function Get-MdrEndpoint {
    # Host list + port from a metadata-repository location, for the reachability probe. $null when the
    # form is not recognised (e.g. an Oracle DESCRIPTION=... URL) - the probe is then skipped.
    #   Postgres: <host>[,<host>...]:<port>/<database>
    #   Oracle:   jdbc:oracle:thin:@<host>:<port>/<service>  or  ...@<host>:<port>:<SID>
    param([Parameter(Mandatory)][string]$MdrType, [AllowEmptyString()][string]$Location)
    if ([string]::IsNullOrWhiteSpace($Location)) { return $null }
    if ($MdrType -eq 'Postgres' -and $Location -match '^(?<h>[^:/\s]+):(?<p>\d+)/') {
        return [pscustomobject]@{ Hosts = $Matches['h']; Port = [int]$Matches['p'] }
    }
    if ($MdrType -eq 'Oracle' -and $Location -match '@(?:/{2})?(?<h>[A-Za-z0-9.\-]+):(?<p>\d+)[:/]') {
        return [pscustomobject]@{ Hosts = $Matches['h']; Port = [int]$Matches['p'] }
    }
    return $null
}

function Read-ExternalMdrSettings {
    # Connection settings for a metadata repository hosted on Oracle or PostgreSQL. Property names and
    # value formats are from Striim's 'Configuring Striim's metadata repository' page; they are written
    # to startUp.properties by Write-AgentConfig. The password is NOT stored here - it goes into the
    # keystore via sksConfig -p.
    param([Parameter(Mandatory)][ValidateSet('Oracle', 'Postgres')][string]$MdrType)
    Write-Host "`n$MdrType metadata repository connection" -ForegroundColor Cyan
    Write-Host ("  The repository database, user and tables must already exist: run DefineMetadataRepos{0}.sql and" -f $MdrType)
    Write-Host ("  DefineMeteringRepos{0}.sql (shipped in the Striim conf\ folder) on the database first." -f $MdrType)
    if ($MdrType -eq 'Postgres') {
        Write-Host '  Location format: <host>:<port>/<database>, e.g. 192.0.2.100:5432/striimrepo (several hosts: host1,host2:5432/striimrepo)'
        $pattern = '^[^\s/]+:\d+/\S+$'
        $defUser = 'striim'
    } else {
        Write-Host '  Location format: jdbc:oracle:thin:@<host>:<port>/<service name>  or  jdbc:oracle:thin:@<host>:<port>:<SID>'
        $pattern = '^jdbc:oracle:thin:@\S+$'
        $defUser = 'striimrepo'
    }
    $location = ''
    while ($true) {
        $location = (Read-Host -Prompt 'Repository location (press Enter to skip and configure it after the install)').Trim()
        if ([string]::IsNullOrWhiteSpace($location)) {
            # Skipping keeps the choice of MDR type but writes nothing for it, and defers the keystore:
            # a keystore stored with -t Oracle/Postgres next to a startUp.properties still pointing at
            # Derby would be inconsistent. Show-NextSteps prints what to set by hand.
            Write-Log -Level Warn -Message "Repository connection skipped. The install will leave startUp.properties on Derby and defer the keystore; the end of the run lists what to set."
            return $null
        }
        if ($location -match $pattern) { break }
        Write-Log -Level Warn -Message "That does not look like a $MdrType repository location - see the format above."
    }
    $dbName = ''
    while ([string]::IsNullOrWhiteSpace($dbName)) { $dbName = (Read-PromptWithDefault -Prompt 'Repository database name' -Default 'striimrepo').Trim() }
    $user = ''
    while ([string]::IsNullOrWhiteSpace($user)) { $user = (Read-PromptWithDefault -Prompt 'Repository user' -Default $defUser).Trim() }
    $endpoint = Get-MdrEndpoint -MdrType $MdrType -Location $location
    if ($endpoint) {
        if (Test-ClusterReachability -ServerAddress $endpoint.Hosts -Port $endpoint.Port) {
            Write-Log -Level Success -Message "Repository port $($endpoint.Port) on $($endpoint.Hosts) is reachable."
        } else {
            Write-Log -Level Warn -Message "Cannot reach $($endpoint.Hosts) on port $($endpoint.Port) from this host right now. The Node will not start until it can - you can continue anyway."
        }
    }
    Write-Log -Level Info -Message ("SSL to the repository is not configured by this wizard. If it needs SSL, set {0} in conf\startUp.properties after the install." -f $(if ($MdrType -eq 'Postgres') { 'PostgresMDRCertPath' } else { 'the SSL URL and OracleMDRTrustStore / OracleMDRTrustStoreType' }))
    return [pscustomobject]@{ Location = $location; DbName = $dbName; User = $user }
}

function Test-ExternalMdr {
    # True when the interview chose Oracle or PostgreSQL for the metadata repository (Node only).
    param([Parameter(Mandatory)][object]$Interview)
    return ($Interview.NodeType -eq 'N' -and $Interview.PSObject.Properties['MdrType'] -and
            $Interview.MdrType -in @('Oracle', 'Postgres') -and
            $Interview.PSObject.Properties['MdrLocation'] -and $Interview.MdrLocation)
}

function Read-NodeLicenseSettings {
    # Node profile only: startUp.properties required props the Agent flow never needs.
    # Optional -Defaults (from a prior config backup) prefill each prompt.
    param([System.Collections.IDictionary]$Defaults = $null)
    $values = [ordered]@{}
    foreach ($prop in @('CompanyName', 'LicenceKey', 'ProductKey')) {
        $def = if ($Defaults -and $Defaults.Contains($prop)) { [string]$Defaults[$prop] } else { '' }
        $v = ''
        while ([string]::IsNullOrWhiteSpace($v)) { $v = Read-PromptWithDefault -Prompt "$prop (required for Node)" -Default $def }
        $values[$prop] = $v.Trim()
    }
    return $values
}

function Get-BackupConfigDefaults {
    # Interview default values held in a backed-up (or live) config file.
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    if ($NodeType -eq 'A') {
        return [pscustomobject]@{
            ClusterName   = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'striim.cluster.clusterName')
            ServerAddress = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'striim.node.servernode.address')
            HttpsEnabled  = ((Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'striim.cluster.https.enabled') -ne 'false')
            MemMax        = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'MEM_MAX')
            MemMin        = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'MEM_MIN')
            NodeLicense   = $null
        }
    }
    $license = [ordered]@{}
    foreach ($prop in @('CompanyName', 'LicenceKey', 'ProductKey')) {
        $v = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName $prop)
        if (-not [string]::IsNullOrWhiteSpace($v)) { $license[$prop] = $v }
    }
    return [pscustomobject]@{
        ClusterName   = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'WAClusterName')
        ServerAddress = ''
        HttpsEnabled  = $true
        MemMax        = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'MEM_MAX')
        MemMin        = [string](Get-ConfigProperty -ConfigPath $ConfigPath -PropertyName 'MEM_MIN')
        NodeLicense   = $license
    }
}

function Select-StriimConfigBackup {
    # Prior uninstall/reinstall/upgrade backups (spec 2.7) seed a new install: cluster settings
    # become interview defaults; keystore + log4j config + non-default jars are restored after extraction.
    param([Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType)
    $backups = @(Find-StriimConfigBackups -NodeType $NodeType)
    if ($backups.Count -eq 0) {
        Write-Log -Level Info -Message 'No prior config backups found (searched <drive>:\striim_backups\ on all fixed drives).'
        return $null
    }
    $fresh = [pscustomobject]@{
        Path = $null; Name = '(none - answer everything fresh)'; When = $null
        Source = ''; ConfigPath = $null; HasKeystore = $false; JarNames = @()
    }
    $picked = Show-PickList -Title 'Prior Striim config backups found under striim_backups\ - restore settings from one?' `
        -Items (@($backups) + @($fresh)) -DisplayWith {
        param($b)
        if ($null -eq $b.Path) { return $b.Name }
        $parts = @('config')
        if ($b.HasKeystore) { $parts += 'keystore' }
        if (@($b.JarNames).Count -gt 0) { $parts += "$(@($b.JarNames).Count) extra jar(s)" }
        '{0}  ({1})  {2}' -f $b.Name, ($parts -join ' + '), $b.Source
    }
    if ($null -eq $picked.Path) { return $null }
    return $picked
}

function Read-InstallInterview {
    # All user decisions, collected once, in spec 2.2 order. No admin required.
    param([string]$SuggestedPath, [string]$SuggestedVersion)
    Show-SystemSnapshot
    while ($true) {
        $profile = Show-PickList -Title 'Install profile:' -Items @(
            [pscustomobject]@{ NodeType = 'A'; Join = $false; Label = 'Forwarding Agent' },
            [pscustomobject]@{ NodeType = 'N'; Join = $false; Label = 'Node - First server in cluster' },
            [pscustomobject]@{ NodeType = 'N'; Join = $true;  Label = 'Node - Join an existing cluster' }
        ) -DisplayWith { param($i) $i.Label }
        if (-not $profile.Join) { break }
        $joined = Read-JoinClusterInterview -SuggestedPath $SuggestedPath -SuggestedVersion $SuggestedVersion
        if ($joined) { return $joined }   # $null = declined at the confirmation: pick again
    }
    $nodeType = $profile.NodeType
    $targetVersion = Read-StriimVersion -NodeType $nodeType -SuggestedVersion $SuggestedVersion
    $installPath = Read-InstallPath -NodeType $nodeType -SuggestedPath $SuggestedPath
    $restoreBackup = Select-StriimConfigBackup -NodeType $nodeType
    $backupDefaults = $null
    if ($restoreBackup) { $backupDefaults = Get-BackupConfigDefaults -ConfigPath $restoreBackup.ConfigPath -NodeType $nodeType }
    $cluster = Read-ClusterSettings -Defaults $backupDefaults -NodeType $nodeType
    # The keystore is bound to its cluster: restore it only while the cluster name still matches.
    $restoreKeystore = $false
    if ($restoreBackup -and $restoreBackup.HasKeystore) {
        if ($cluster.ClusterName -eq [string]$backupDefaults.ClusterName) {
            $restoreKeystore = $true
        } else {
            Write-Log -Level Warn -Message "Cluster name differs from the backup's ('$($backupDefaults.ClusterName)') - the backed-up keystore belongs to that cluster and will NOT be restored; a new one will be generated."
        }
    }
    $nodeLicense = $null
    if ($nodeType -eq 'N') {
        $licenseDefaults = if ($backupDefaults) { $backupDefaults.NodeLicense } else { $null }
        $nodeLicense = Read-NodeLicenseSettings -Defaults $licenseDefaults
    }
    $memMaxDefault = if ($backupDefaults -and $backupDefaults.MemMax) { [string]$backupDefaults.MemMax } else { Get-DefaultMemMax }
    $memMax = Read-HeapSizeValue -Prompt 'MEM_MAX max heap (default: 65% of RAM, or the backed-up value)' -Default $memMaxDefault
    $memMin = if ($backupDefaults) { [string]$backupDefaults.MemMin } else { '' }
    $integratedSecurity = Confirm-UserChoice -Prompt 'Use SQL Server Integrated Security (NT auth, places sqljdbc_auth.dll in System32)?' -DefaultChoice 'n'
    $drivers = @()
    if ($nodeType -eq 'A') {
        if ($restoreBackup -and @($restoreBackup.JarNames).Count -gt 0) {
            Write-Log -Level Info -Message "Backed-up driver jars ($(@($restoreBackup.JarNames) -join ', ')) will be restored automatically - select below only drivers you want ADDED or refreshed."
        }
        $drivers = Read-JdbcDriverSelection
    }
    $installService = Confirm-UserChoice -Prompt 'Register Striim as a Windows service?' -DefaultChoice 'y'
    $keystorePassword = $null; $sysPassword = $null; $adminPassword = $null
    $mdrType = $null; $mdrPassword = $null
    $mdrLocation = $null; $mdrDbName = $null; $mdrUser = $null
    if ($restoreKeystore) {
        Write-Log -Level Info -Message 'Keystore will be restored from the backup - skipping the keystore password prompts.'
    } else {
        if ($nodeType -eq 'N') {
            # sksConfig also stores the metadata repository (MDR) credentials, and aborts with
            # 'Unsupported MDR type: "' when it is given no type - after it has already written
            # sks.p12/sksKey.pwd, so the keystore looks present but is incomplete. Flags verified
            # in sksConfig.bat (5.4.4.0): -t MDR Type, -p MDR Password. Both are needed for the
            # non-interactive run - see Get-KeystoreDeferralReason.
            $mdrType = Show-PickList -Title 'Metadata repository (MDR) type:' -Items @('Derby', 'Oracle', 'Postgres') -DisplayWith {
                param($i) if ($i -eq 'Derby') { 'Derby (bundled with the Node - default)' } else { $i }
            }
            if ($mdrType -ne 'Derby') {
                $ext = Read-ExternalMdrSettings -MdrType $mdrType
                if ($ext) { $mdrLocation = $ext.Location; $mdrDbName = $ext.DbName; $mdrUser = $ext.User }
            }
            if ($mdrType -eq 'Oracle') {
                Write-Log -Level Warn -Message 'Oracle MDR over SSL (sksConfig -l/-e/-r) is not handled by this wizard. If your Oracle MDR needs SSL, skip the MDR password below and run the keystore script yourself at the end.'
            }
        }
        # Loop until the passwords are usable or the user chooses to defer. Previously a skipped or
        # unusable password silently deferred keystore generation, and the summary could only say 'a
        # password was skipped, or cannot be passed' - with no way to tell which, or to fix it.
        while ($true) {
            Write-Host "`nKeystore setup (skip any to run the keystore script yourself at the end):" -ForegroundColor Cyan
            $keystorePassword = Read-OptionalSecurePassword -Prompt "$(if ($nodeType -eq 'N') { 'Node' } else { 'Agent' }) keystore password"
            $sysPassword = Read-OptionalSecurePassword -Prompt "Cluster 'sys' user password"
            if ($nodeType -eq 'N') {
                # sksConfig.bat (Node) also sets the 'admin' user's password; aksConfig.bat (Agent) has no such option.
                $adminPassword = Read-OptionalSecurePassword -Prompt "Cluster 'admin' user password"
                $mdrPassword = Read-OptionalSecurePassword -Prompt "MDR ($mdrType) database password"
            }
            $reason = Get-KeystoreDeferralReason -Interview ([pscustomobject]@{
                NodeType = $nodeType; KeystorePassword = $keystorePassword; SysPassword = $sysPassword
                AdminPassword = $adminPassword; MdrType = $mdrType; MdrPassword = $mdrPassword
            })
            if ($null -eq $reason) {
                Write-Log -Level Success -Message 'Keystore passwords accepted - the keystore will be generated automatically.'
                break
            }
            Write-Log -Level Warn -Message "Keystore generation would be deferred - $reason."
            if (-not (Confirm-UserChoice -Prompt 'Re-enter the keystore passwords now?' -DefaultChoice 'y')) {
                Write-Log -Level Info -Message 'Keystore generation deferred: the command to run is printed at the end of the install.'
                break
            }
        }
    }
    return [pscustomobject]@{
        NodeType           = $nodeType
        Version            = $targetVersion
        InstallPath        = $installPath
        ClusterName        = $cluster.ClusterName
        ServerAddress      = $cluster.ServerAddress
        HttpsEnabled       = $cluster.HttpsEnabled
        AuthPort           = $cluster.AuthPort
        # Transport ports MUST be carried through. Read-ClusterSettings collects and returns them,
        # but they were not copied onto the interview object, so Write-AgentConfig never saw them
        # and a fresh install silently kept the shipped 9080/9081 defaults - even though the user
        # had been prompted for, and entered, the correct NodePorts. Only the maintenance settings
        # flow assigned them, which is why the fresh-install path went unnoticed.
        HttpPort           = $cluster.HttpPort
        HttpsPort          = $cluster.HttpsPort
        HazelcastPort      = $cluster.HazelcastPort
        SmartRouting       = $cluster.SmartRouting
        ClusterReachable   = $cluster.Reachable
        NodeLicense        = $nodeLicense
        MemMax             = $memMax
        MemMin             = $memMin
        IntegratedSecurity = $integratedSecurity
        Drivers            = @($drivers)
        InstallService     = $installService
        KeystorePassword   = $keystorePassword
        SysPassword        = $sysPassword
        AdminPassword      = $adminPassword
        MdrType            = $mdrType
        MdrPassword        = $mdrPassword
        MdrLocation        = $mdrLocation
        MdrDbName          = $mdrDbName
        MdrUser            = $mdrUser
        RestoreFrom        = $(if ($restoreBackup) { $restoreBackup.Path } else { $null })
        RestoreKeystore    = $restoreKeystore
    }
}
#endregion Interview

#region Plan
function ConvertTo-PlainText {
    param([Parameter(Mandatory)][securestring]$Secure)
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

function New-InstallPlan {
    # Pure: derives the "will do" card from interview answers PLUS probe results.
    # Only missing things get install actions; present things become "verify only" or are omitted.
    param(
        [Parameter(Mandatory)][object]$Interview,
        [Parameter(Mandatory)][object]$Probes,
        [ValidateSet('Install', 'Drivers', 'Reconfigure', 'Reinstall', 'Upgrade', 'Service')][string]$Mode = 'Install',
        # Pre-removal backup decision (Reinstall/Upgrade) - built by New-ConfigBackupChoice.
        [object]$Backup = $null
    )
    $artifacts = Get-ProfileArtifacts -NodeType $Interview.NodeType
    $mainZip = "Striim_$(if ($Interview.NodeType -eq 'A') { 'Agent_' })$($Interview.Version).zip"
    $actions = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $needs = [pscustomobject]@{
        Java17   = (-not $Probes.Java17Resolvable)
        VcRedist = (-not $Probes.VcRedistInstalled)
        OleDb    = (-not $Probes.OleDb.Present)
    }
    $cachedNote = if ($Probes.CachedFiles -contains $mainZip) { 'cached: yes' } else { 'cached: no' }
    $add = { param($desc) [void]$actions.Add([pscustomobject]@{ Order = $actions.Count + 1; Description = $desc }) }

    if ($Mode -in @('Install', 'Reinstall', 'Upgrade')) {
        if ($Backup -and $Backup.DoBackup) {
            & $add "Back up config, keystore, log4j, service wrapper.conf, and non-default jars -> $($Backup.BackupDir)"
        }
        if ($Mode -eq 'Upgrade') {
            & $add "Stop + deregister '$($artifacts.ServiceName)' service (the wrapper is version-specific)"
        }
        if ($Mode -in @('Reinstall', 'Upgrade')) {
            & $add "Stop '$($artifacts.ServiceName)' service before cleaning"
            & $add "Clean existing files under $($Interview.InstallPath) (preserving downloads\, logs\, scripts and oracle_instant_client\)"
        }
        & $add "Download $mainZip  ($cachedNote)"
        if ($needs.Java17) { & $add 'Download + silently install Microsoft Build of OpenJDK 17  (missing)' }
        else { & $add 'Verify Java 17 (already resolvable)  (present)' }
        if ($needs.VcRedist) { & $add 'Install Visual C++ 2015-2019 Redistributable x64 14.29 (MSJet requires the 2015-2019 line)  (missing)' }
        if ($needs.OleDb) { & $add 'Install Microsoft OLE DB Driver for SQL Server  (missing)' }
        else { & $add "Verify MS OLE DB Driver $($Probes.OleDb.Version)  (present)" }
        # NOTE: this list is hand-maintained and must mirror Get-InstallSteps. It drifted once
        # already - the keystore was reordered in the executor but still displayed last here, so the
        # plan card described an order the run did not follow.
        & $add "Extract $($artifacts.ProfileName) -> $($Interview.InstallPath)"
        if ($Interview.IntegratedSecurity) { & $add "Place sqljdbc_auth.dll into C:\Windows\System32" }
        & $add "Add $($Interview.InstallPath)\lib to the system PATH"
        $httpsLabel = if ($Interview.HttpsEnabled) { 'HTTPS' } else { 'HTTP' }
        if (Test-JoinCluster -Interview $Interview) {
            & $add "Copy the cluster's keystore + startUp.properties (cluster '$($Interview.ClusterName)', $($Interview.SourceMetadataDb) repository)"
            $joinNote = @("this server = $($Interview.NodeAddress)")
            if ($Interview.IsTcpIpCluster) { $joinNote += "ServerNodeAddress=$($Interview.ServerNodeAddress)" }
            & $add "Set startUp.properties for this server ($($joinNote -join ', '))"
            if ($Interview.InstallService) {
                & $add "Register '$($artifacts.ServiceName)' Windows service WITHOUT Derby (setupWindowsService.ps1 -noderby)"
                & $add 'Sync service wrapper.conf JVM args with conf settings'
            }
        } elseif ($Interview.NodeType -eq 'A') {
            & $add "Write $($artifacts.ConfigFile) (cluster=$($Interview.ClusterName), server=$($Interview.ServerAddress), $httpsLabel)"
        } else {
            $mdrNote = if (Test-ExternalMdr -Interview $Interview) { ", $($Interview.MdrType) repository $($Interview.MdrLocation) as $($Interview.MdrUser)" } else { '' }
            & $add "Write $($artifacts.ConfigFile) (cluster=$($Interview.ClusterName), licence details$mdrNote)"
        }
        if (Test-JoinCluster -Interview $Interview) {
            # Joining: no keystore generation, drivers or Derby handling - listed above.
        } else {
        if ($Interview.RestoreFrom) {
            $restoreWhat = if ($Interview.RestoreKeystore) { 'keystore, log4j config, and non-default jars' } else { 'log4j config and non-default jars' }
            & $add "Restore $restoreWhat from $($Interview.RestoreFrom)"
        }
        $pwNote = if ($Interview.RestoreKeystore) { 'restored from backup - generation will be skipped' }
                  elseif (Test-KeystorePasswordsProvided -Interview $Interview) { 'passwords provided' }
                  else { "DEFERRED - $(Get-KeystoreDeferralReason -Interview $Interview)" }
        & $add "Generate keystore via $(Split-Path $artifacts.KeystoreScript -Leaf)  ($pwNote)"
        if ([bool](Get-OptionalProperty $Interview 'MigrateKeystore')) {
            & $add 'Convert agent keystore to PKCS12 via migrateAgentKeystore.bat (aks.jks -> aks.p12, required for 5.4.2+)'
        }
        if (@($Interview.Drivers).Count -gt 0) {
            & $add "Install JDBC drivers: $(@($Interview.Drivers | ForEach-Object { $_.Label }) -join ', ')"
        }
        if ($Interview.InstallService) {
            & $add "Register '$($artifacts.ServiceName)' Windows service"
            & $add 'Sync service wrapper.conf JVM args with conf settings'
            if ($Backup -and $Backup.DoBackup) { & $add 'Copy custom JVM options from the previous wrapper.conf into the new one' }
            if (Test-ExternalMdr -Interview $Interview) { & $add 'Disable the bundled Derby service (repository is external)' }
        }
        }
    } elseif ($Mode -eq 'Drivers') {
        & $add "Install JDBC drivers: $(@($Interview.Drivers | ForEach-Object { $_.Label }) -join ', ')"
        & $add "Restart '$($artifacts.ServiceName)' service if registered"
    } elseif ($Mode -eq 'Reconfigure') {
        & $add "Rewrite $($artifacts.ConfigFile) (cluster=$($Interview.ClusterName), server=$($Interview.ServerAddress))"
        & $add "Restart '$($artifacts.ServiceName)' service if registered"
    }

    # Agent only: a Node is the cluster, and is not running yet at plan time.
    if ($Interview.NodeType -eq 'A' -and -not $Interview.ClusterReachable) {
        [void]$warnings.Add("cluster auth port $($Interview.AuthPort) on $($Interview.ServerAddress) was unreachable from this host")
    }
    if ($Interview.IntegratedSecurity) {
        # Acquire this BEFORE the plan is shown. Previously this was only a warning and the step
        # failed at position 8 - after the agent had been downloaded and extracted - which is a poor
        # place to discover a missing prerequisite. Note lib\ is deliberately not consulted here:
        # on a reinstall the clean step wipes it before the auth step runs, so a hit there would be
        # misleading.
        if (-not (Test-Path 'C:\Windows\System32\sqljdbc_auth.dll')) {
            $dllPreInstall = Get-SqljdbcAuthDllSource
            if (-not $dllPreInstall) { $dllPreInstall = Install-SqljdbcAuthDllFromWeb }
            if (-not $dllPreInstall) {
                [void]$warnings.Add((Get-SqljdbcAuthManualInstructions))
            }
        }
    }
    if ($Probes.OleDb.Present -and -not $Probes.OleDb.KnownGood) {
        [void]$warnings.Add("OLE DB Driver $($Probes.OleDb.Version) is installed but not in the known-good list ($($script:KnownGoodOleDbVersions -join ', ')) - proceeding anyway")
    }
    return [pscustomobject]@{
        PlanFormatVersion = 1
        Mode              = $Mode
        CreatedUtc        = (Get-Date).ToUniversalTime().ToString('o')
        Interview         = $Interview
        Needs             = $needs
        Actions           = @($actions)
        Warnings          = @($warnings)
        Backup            = $Backup
    }
}

function Show-PlanReview {
    param([Parameter(Mandatory)][object]$Plan)
    $artifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    Write-Host ''
    Write-Host ('+' + ('-' * 72)) -ForegroundColor Cyan
    Write-Host ("| {0} PLAN - Striim {1} {2} -> {3}" -f $Plan.Mode.ToUpper(), $artifacts.ProfileName, $Plan.Interview.Version, $Plan.Interview.InstallPath) -ForegroundColor White
    if (Test-JoinCluster -Interview $Plan.Interview) {
        Write-Host ("| NEW SERVER: installs a new Node on THIS machine and joins existing cluster '{0}'." -f $Plan.Interview.ClusterName) -ForegroundColor Yellow
        Write-Host '|             Nothing is installed on or changed on the existing servers.' -ForegroundColor Yellow
    }
    foreach ($action in $Plan.Actions) {
        Write-Host ('| {0,2}. {1}' -f $action.Order, $action.Description)
    }
    foreach ($warning in $Plan.Warnings) {
        Write-Host ("| Warning: $warning") -ForegroundColor Yellow
    }
    Write-Host ('+' + ('-' * 72)) -ForegroundColor Cyan
}

function ConvertTo-PlanDocument {
    # Serializable copy: SecureStrings -> DPAPI strings (user-scoped; readable only by the
    # same user's elevated process, useless to anyone else or any other machine).
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $ksEnc = $null; $sysEnc = $null; $adminEnc = $null
    if ($iv.KeystorePassword) { $ksEnc = ConvertFrom-SecureString -SecureString $iv.KeystorePassword }
    if ($iv.SysPassword) { $sysEnc = ConvertFrom-SecureString -SecureString $iv.SysPassword }
    if ($iv.PSObject.Properties['AdminPassword'] -and $iv.AdminPassword) { $adminEnc = ConvertFrom-SecureString -SecureString $iv.AdminPassword }
    $mdrEnc = $null
    if ($iv.PSObject.Properties['MdrPassword'] -and $iv.MdrPassword) { $mdrEnc = ConvertFrom-SecureString -SecureString $iv.MdrPassword }
    $mdrTypeDoc = if ($iv.PSObject.Properties['MdrType']) { $iv.MdrType } else { $null }
    $interviewDoc = [pscustomobject]@{
        NodeType = $iv.NodeType; Version = $iv.Version; InstallPath = $iv.InstallPath
        ClusterName = $iv.ClusterName; ServerAddress = $iv.ServerAddress
        HttpsEnabled = $iv.HttpsEnabled; AuthPort = $iv.AuthPort; ClusterReachable = $iv.ClusterReachable
        NodeLicense = $iv.NodeLicense; MemMax = $iv.MemMax; MemMin = $iv.MemMin; IntegratedSecurity = $iv.IntegratedSecurity
        Drivers = @($iv.Drivers); InstallService = $iv.InstallService
        KeystorePasswordEnc = $ksEnc; SysPasswordEnc = $sysEnc; AdminPasswordEnc = $adminEnc
        MdrType = $mdrTypeDoc; MdrPasswordEnc = $mdrEnc
        MdrLocation = $(if ($iv.PSObject.Properties['MdrLocation']) { $iv.MdrLocation } else { $null })
        MdrDbName   = $(if ($iv.PSObject.Properties['MdrDbName']) { $iv.MdrDbName } else { $null })
        MdrUser     = $(if ($iv.PSObject.Properties['MdrUser']) { $iv.MdrUser } else { $null })
        RestoreFrom = $iv.RestoreFrom; RestoreKeystore = [bool]$iv.RestoreKeystore
        JoinCluster = [bool](Get-OptionalProperty $iv 'JoinCluster'); NoDerby = [bool](Get-OptionalProperty $iv 'NoDerby')
        JoinStagingDir = (Get-OptionalProperty $iv 'JoinStagingDir'); NodeAddress = (Get-OptionalProperty $iv 'NodeAddress')
        SetInterfaces = [bool](Get-OptionalProperty $iv 'SetInterfaces'); IsTcpIpCluster = [bool](Get-OptionalProperty $iv 'IsTcpIpCluster')
        ServerNodeAddress = (Get-OptionalProperty $iv 'ServerNodeAddress'); SourceMetadataDb = (Get-OptionalProperty $iv 'SourceMetadataDb')
        MigrateKeystore = [bool](Get-OptionalProperty $iv 'MigrateKeystore')
    }
    $uninstallDoc = if ($Plan.PSObject.Properties['Uninstall']) { $Plan.Uninstall } else { $null }
    $backupDoc = if ($Plan.PSObject.Properties['Backup']) { $Plan.Backup } else { $null }
    $serviceDoc = if ($Plan.PSObject.Properties['Service']) { $Plan.Service } else { $null }
    return [pscustomobject]@{
        PlanFormatVersion = $Plan.PlanFormatVersion; Mode = $Plan.Mode; CreatedUtc = $Plan.CreatedUtc
        Interview = $interviewDoc; Needs = $Plan.Needs; Actions = @($Plan.Actions); Warnings = @($Plan.Warnings)
        Uninstall = $uninstallDoc; Backup = $backupDoc; Service = $serviceDoc
    }
}

function ConvertFrom-PlanDocument {
    param([Parameter(Mandatory)][object]$Document)
    $iv = $Document.Interview
    $ks = $null; $sys = $null; $admin = $null
    if ($iv.KeystorePasswordEnc) { $ks = ConvertTo-SecureString -String $iv.KeystorePasswordEnc }
    if ($iv.SysPasswordEnc) { $sys = ConvertTo-SecureString -String $iv.SysPasswordEnc }
    if ($iv.PSObject.Properties['AdminPasswordEnc'] -and $iv.AdminPasswordEnc) { $admin = ConvertTo-SecureString -String $iv.AdminPasswordEnc }
    $mdr = $null
    if ($iv.PSObject.Properties['MdrPasswordEnc'] -and $iv.MdrPasswordEnc) { $mdr = ConvertTo-SecureString -String $iv.MdrPasswordEnc }
    $mdrTypeValue = if ($iv.PSObject.Properties['MdrType']) { $iv.MdrType } else { $null }
    $interview = [pscustomobject]@{
        NodeType = $iv.NodeType; Version = $iv.Version; InstallPath = $iv.InstallPath
        ClusterName = $iv.ClusterName; ServerAddress = $iv.ServerAddress
        HttpsEnabled = [bool]$iv.HttpsEnabled; AuthPort = [int]$iv.AuthPort; ClusterReachable = [bool]$iv.ClusterReachable
        NodeLicense = $iv.NodeLicense; MemMax = $iv.MemMax; MemMin = $iv.MemMin; IntegratedSecurity = [bool]$iv.IntegratedSecurity
        Drivers = @($iv.Drivers); InstallService = [bool]$iv.InstallService
        KeystorePassword = $ks; SysPassword = $sys; AdminPassword = $admin
        MdrType = $mdrTypeValue; MdrPassword = $mdr
        MdrLocation = $(if ($iv.PSObject.Properties['MdrLocation']) { $iv.MdrLocation } else { $null })
        MdrDbName   = $(if ($iv.PSObject.Properties['MdrDbName']) { $iv.MdrDbName } else { $null })
        MdrUser     = $(if ($iv.PSObject.Properties['MdrUser']) { $iv.MdrUser } else { $null })
        RestoreFrom = $iv.RestoreFrom; RestoreKeystore = [bool]$iv.RestoreKeystore
        JoinCluster = [bool](Get-OptionalProperty $iv 'JoinCluster'); NoDerby = [bool](Get-OptionalProperty $iv 'NoDerby')
        JoinStagingDir = (Get-OptionalProperty $iv 'JoinStagingDir'); NodeAddress = (Get-OptionalProperty $iv 'NodeAddress')
        SetInterfaces = [bool](Get-OptionalProperty $iv 'SetInterfaces'); IsTcpIpCluster = [bool](Get-OptionalProperty $iv 'IsTcpIpCluster')
        ServerNodeAddress = (Get-OptionalProperty $iv 'ServerNodeAddress'); SourceMetadataDb = (Get-OptionalProperty $iv 'SourceMetadataDb')
        MigrateKeystore = [bool](Get-OptionalProperty $iv 'MigrateKeystore')
    }
    $uninstall = if ($Document.PSObject.Properties['Uninstall']) { $Document.Uninstall } else { $null }
    $backup = if ($Document.PSObject.Properties['Backup']) { $Document.Backup } else { $null }
    $service = if ($Document.PSObject.Properties['Service']) { $Document.Service } else { $null }
    return [pscustomobject]@{
        PlanFormatVersion = $Document.PlanFormatVersion; Mode = $Document.Mode; CreatedUtc = $Document.CreatedUtc
        Interview = $interview; Needs = $Document.Needs; Actions = @($Document.Actions); Warnings = @($Document.Warnings)
        Uninstall = $uninstall; Backup = $backup; Service = $service
    }
}

function Save-PlanFile {
    param(
        [Parameter(Mandatory)][object]$Plan,
        [Parameter(Mandatory)][string]$Path
    )
    ConvertTo-PlanDocument -Plan $Plan | ConvertTo-Json -Depth 8 | Set-Content -Path $Path -Encoding UTF8
}

function Read-PlanFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { throw "Plan file not found: $Path" }
    $doc = Get-Content -Raw -Path $Path | ConvertFrom-Json
    return ConvertFrom-PlanDocument -Document $doc
}

function Invoke-ElevatedExecution {
    # The single UAC prompt. The elevated process skips straight to Execute via -PlanFile.
    param([Parameter(Mandatory)][string]$PlanPath)
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -PlanFile "{1}"' -f $script:ScriptPath, $PlanPath
    $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -Verb RunAs -PassThru
    $process.WaitForExit()
    return $process.ExitCode
}
#endregion Plan

#region ExecuteSteps
function Get-PlanDownloadList {
    # Everything this plan needs from the network, resolved against the manifest.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $all = Get-ManifestFiles -NodeType $iv.NodeType -TargetVersion $iv.Version
    $wanted = New-Object System.Collections.ArrayList
    if ($Plan.Mode -eq 'Drivers') {
        # Maintenance "Add drivers" needs only the selected driver jars - never the install bundle.
        foreach ($f in $all) {
            if ($f.Category -eq 'Driver' -and @($iv.Drivers | Where-Object { $_.ManifestName -eq $f.Name }).Count -gt 0) {
                [void]$wanted.Add($f)
            }
        }
        return @($wanted)
    }
    foreach ($f in $all) {
        $include = switch ($f.Category) {
            'MainInstaller'   { $true }
            'ServiceInstaller' { [bool]$iv.InstallService }
            'Java'            { [bool]$Plan.Needs.Java17 }
            'Patch'           { $true }
            'Prereq'          {
                if ($f.Name -eq 'vc_redist.x64.exe') { [bool]$Plan.Needs.VcRedist }
                elseif ($f.Name -eq 'msoledbsql.msi') { [bool]$Plan.Needs.OleDb }
                else { $false }
            }
            'Driver'          { @($iv.Drivers | Where-Object { $_.ManifestName -eq $f.Name }).Count -gt 0 }
            default           { $false }
        }
        if ($include) { [void]$wanted.Add($f) }
    }
    return @($wanted)
}

function New-DownloadBatchStep {
    # One critical step: all downloads run as a single batch immediately after plan approval
    # (approval was the consent - no per-file prompts).
    param([Parameter(Mandatory)][object]$Plan)
    $files = Get-PlanDownloadList -Plan $Plan
    # GetNewClosure() binds the block to a fresh dynamic module where $script: resolves to
    # an EMPTY module scope (field bug: Join-Path got a null Path) - capture locals instead.
    $downloadDir = $script:DownloadDir
    return New-InstallStep -Name "Download required files ($(@($files).Count) item(s))" -Critical -Test {
        $missing = @($files | Where-Object { -not (Test-Path (Join-Path $downloadDir $_.Name)) })
        $missing.Count -eq 0
    }.GetNewClosure() -Action {
        foreach ($f in $files) {
            $target = Join-Path $downloadDir $f.Name
            if (-not (Get-RemoteFile -Uri $f.Url -OutFile $target -Sha256 $f.Sha256)) {
                throw ("Failed to download $($f.Name) from $($f.Url). For an offline install it must already be at " +
                       "$target - check that the bundle's downloads\ folder sits beside Install-Striim.ps1.")
            }
        }
    }.GetNewClosure()
}

function Get-JavaMajorVersion {
    param([AllowEmptyString()][string]$VersionString)
    if ([string]::IsNullOrWhiteSpace($VersionString)) { return 0 }
    if ($VersionString -match '^1\.(\d+)') { return [int]$Matches[1] }   # legacy 1.8.0_x -> 8
    if ($VersionString -match '^(\d+)') { return [int]$Matches[1] }      # modern 17.0.x -> 17
    return 0
}

function Get-JavaVersionFromOutput {
    param([Parameter(Mandatory)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Output)
    foreach ($line in $Output) {
        if ($line -match 'version "([^"]+)"') { return $Matches[1] }
    }
    return $null
}

function Get-JavaVersionProbeOutput {
    # 'java -version' prints its banner to STDERR. Under this script's
    # $ErrorActionPreference = 'Stop', a 2>&1 merge turns the first stderr line into a
    # TERMINATING NativeCommandError on Windows PowerShell 5.1 - the banner itself became
    # the step-failure message (field bug: "[ERROR] openjdk version ..."). Probe with EAP
    # relaxed and unwrap ErrorRecords back into plain text.
    param([Parameter(Mandatory)][string]$JavaExe)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        return @(& $JavaExe -version 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        })
    } catch {
        return @()
    } finally {
        $ErrorActionPreference = $old
    }
}

function Find-JavaInstallations {
    # PATH + JAVA_HOME + JDK registry keys. The old draft only checked PATH - insufficient.
    $findings = New-Object System.Collections.ArrayList
    # 1) PATH
    $javaCmd = Get-Command java -ErrorAction SilentlyContinue
    if ($javaCmd) {
        $versionString = Get-JavaVersionFromOutput -Output @(Get-JavaVersionProbeOutput -JavaExe $javaCmd.Source)
        if ($versionString) {
            [void]$findings.Add([pscustomobject]@{ Source = 'PATH'; Version = $versionString; Major = (Get-JavaMajorVersion -VersionString $versionString); Path = $javaCmd.Source })
        }
    }
    # 2) JAVA_HOME
    if ($env:JAVA_HOME) {
        $javaExe = Join-Path $env:JAVA_HOME 'bin\java.exe'
        if (Test-Path $javaExe) {
            $versionString = Get-JavaVersionFromOutput -Output @(Get-JavaVersionProbeOutput -JavaExe $javaExe)
            if ($versionString) {
                [void]$findings.Add([pscustomobject]@{ Source = 'JAVA_HOME'; Version = $versionString; Major = (Get-JavaMajorVersion -VersionString $versionString); Path = $env:JAVA_HOME })
            }
        }
    }
    # 3) Registry (Microsoft JDK, Eclipse Adoptium, JavaSoft)
    foreach ($regRoot in @('HKLM:\SOFTWARE\Microsoft\JDK', 'HKLM:\SOFTWARE\Eclipse Adoptium\JDK', 'HKLM:\SOFTWARE\JavaSoft\JDK', 'HKLM:\SOFTWARE\JavaSoft\Java Development Kit')) {
        if (Test-Path $regRoot) {
            foreach ($child in @(Get-ChildItem -Path $regRoot -ErrorAction SilentlyContinue)) {
                [void]$findings.Add([pscustomobject]@{ Source = 'Registry'; Version = $child.PSChildName; Major = (Get-JavaMajorVersion -VersionString $child.PSChildName); Path = $regRoot })
            }
        }
    }
    return ,@($findings)
}

function Test-Java17Resolvable {
    # Pass when a JDK 17 is resolvable by the agent: PATH or JAVA_HOME (registry alone is not enough).
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings)
    return @($Findings | Where-Object { $_.Major -eq 17 -and $_.Source -in @('PATH', 'JAVA_HOME') }).Count -gt 0
}

function Update-SessionEnvironment {
    # Re-read machine env into this session so Verify reports the truth without "restart your terminal".
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($machinePath, $userPath) | Where-Object { $_ }) -join ';'
    $javaHome = [Environment]::GetEnvironmentVariable('JAVA_HOME', 'Machine')
    if ($javaHome) { $env:JAVA_HOME = $javaHome }
}

function Install-Java17 {
    # Microsoft Build of OpenJDK 17 MSI, fully silent. FeatureEnvironment + FeatureJavaHome set
    # PATH and JAVA_HOME machine-wide with no clicking.
    $msiPath = Join-Path $script:DownloadDir 'microsoft-jdk-17-windows-x64.msi'
    if (-not (Test-Path $msiPath)) { throw "Java MSI not found at $msiPath (download step should have fetched it)." }
    $msiArgs = '/i "{0}" /qn ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJavaHome' -f $msiPath
    $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru
    $meaning = Get-ExitCodeMeaning -Code $process.ExitCode
    if ($meaning.Result -eq 'Fail') {
        $hint = if ($meaning.Hint) { " $($meaning.Hint)" } else { '' }
        throw "Java 17 MSI failed: $($meaning.Message).$hint"
    }
    if ($meaning.Result -eq 'PassWithWarning') { Write-Log -Level Warn -Message "Java 17: $($meaning.Message). $($meaning.Hint)" }
    Update-SessionEnvironment
}

function Show-JavaCoexistenceWarning {
    # If another Java (8/11) sits earlier on PATH, say exactly which Java the agent will resolve.
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Findings)
    $pathJava = $Findings | Where-Object { $_.Source -eq 'PATH' } | Select-Object -First 1
    if ($pathJava -and $pathJava.Major -ne 17) {
        $era = if ($pathJava.Major -eq 11) { ' (Java 11 - an early-5.0.x leftover; the Java-17 line is required)' } else { '' }
        Write-Log -Level Warn -Message "PATH resolves java to $($pathJava.Version)$era at $($pathJava.Path). The agent will use whatever 'java' resolves first; ensure JAVA_HOME points at JDK 17 or reorder PATH so JDK 17 wins."
    }
}

function New-Java17Step {
    param([Parameter(Mandatory)][object]$Plan)
    return New-InstallStep -Name 'Java 17 (Microsoft Build of OpenJDK)' -Critical -Test {
        $findings = Find-JavaInstallations
        Test-Java17Resolvable -Findings $findings
    } -Action {
        $before = Find-JavaInstallations
        foreach ($f in $before) { Write-Log -Level Info -Message "Found Java: $($f.Version) via $($f.Source) ($($f.Path))" }
        Install-Java17
        Show-JavaCoexistenceWarning -Findings (Find-JavaInstallations)
    }
}

function Test-VcRedistInstalled {
    # Registry, not WMI: instant and side-effect-free (Win32_Product triggers MSI repair storms).
    # MSJet wants the VC++ 2015-2019 runtime line, >= 14.28.29914 (OG checker's pin). The 14.x
    # runtime upgrades in place, so a 2015-2022 (14.30+) install REPLACES 2015-2019 and the
    # 2015-2019 installer refuses to downgrade - warn but PASS in that case (warn, not block,
    # same policy as the OLE DB known-good check).
    $key = 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64'
    try {
        $props = Get-ItemProperty -Path $key -ErrorAction Stop
        if ([int]$props.Installed -ne 1) { return $false }
        $v = [version](([string]$props.Version).TrimStart('v', 'V'))
        if ($v -ge [version]'14.30') {
            Write-Log -Level Warn -Message "VC++ 2015-2022 runtime $v is installed; Striim MSJet expects the 2015-2019 line (14.28.29914 - 14.29.x). Continuing - if MSJet later reports native DLL errors, uninstall 'Microsoft Visual C++ 2015-2022 Redistributable (x64)' via Settings > Apps and re-run this wizard to install the 2015-2019 runtime."
            return $true
        }
        return ($v -ge [version]'14.28.29914')
    } catch {
        return $false
    }
}

function Test-OleDbVersionKnownGood {
    param([Parameter(Mandatory)][string]$VersionString)
    return [bool]($script:KnownGoodOleDbVersions -contains $VersionString)
}

function Get-OleDbDriverInfo {
    # Uninstall registry keys (64- and 32-bit views), DisplayName match - never Win32_Product.
    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path $root)) { continue }
        foreach ($key in @(Get-ChildItem -Path $root -ErrorAction SilentlyContinue)) {
            $props = Get-ItemProperty -Path $key.PSPath -ErrorAction SilentlyContinue
            $displayName = if ($props.PSObject.Properties['DisplayName']) { [string]$props.DisplayName } else { '' }
            if ($displayName -like '*Microsoft OLE DB Driver*SQL Server*') {
                $ver = if ($props.PSObject.Properties['DisplayVersion']) { [string]$props.DisplayVersion } else { '' }
                return [pscustomobject]@{
                    Present   = $true
                    Version   = $ver
                    KnownGood = (Test-OleDbVersionKnownGood -VersionString $ver)
                }
            }
        }
    }
    return [pscustomobject]@{ Present = $false; Version = $null; KnownGood = $false }
}

function Install-VcRedist {
    $exe = Join-Path $script:DownloadDir 'vc_redist.x64.exe'
    if (-not (Test-Path $exe)) { throw "vc_redist.x64.exe not found in $script:DownloadDir." }
    $process = Start-Process -FilePath $exe -ArgumentList '/install /quiet /norestart' -Wait -PassThru
    $meaning = Get-ExitCodeMeaning -Code $process.ExitCode
    if ($meaning.Result -eq 'Fail') { throw "VC++ Redistributable failed: $($meaning.Message). $($meaning.Hint)" }
    if ($meaning.Result -eq 'PassWithWarning') { Write-Log -Level Warn -Message "VC++ Redistributable: $($meaning.Message). $($meaning.Hint)" }
}

function Install-OleDbDriver {
    $msi = Join-Path $script:DownloadDir 'msoledbsql.msi'
    if (-not (Test-Path $msi)) { throw "msoledbsql.msi not found in $script:DownloadDir." }
    # IACCEPTMSOLEDBSQLLICENSETERMS=YES is required for a silent msoledbsql install.
    $msiArgs = '/i "{0}" /qn IACCEPTMSOLEDBSQLLICENSETERMS=YES' -f $msi
    $process = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru
    $meaning = Get-ExitCodeMeaning -Code $process.ExitCode
    if ($meaning.Result -eq 'Fail') { throw "OLE DB Driver install failed: $($meaning.Message). $($meaning.Hint)" }
    if ($meaning.Result -eq 'PassWithWarning') { Write-Log -Level Warn -Message "OLE DB Driver: $($meaning.Message). $($meaning.Hint)" }
}

function Merge-DirectoryTree {
    # Move everything under $Source into $Destination, merging into directories that already exist
    # and replacing files that already exist. Move-Item alone cannot do this: moving a directory onto
    # an existing one throws 'Cannot create a file when that file already exists', -Force or not.
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )
    if (-not (Test-Path -LiteralPath $Destination)) { New-Item -ItemType Directory -Force -Path $Destination | Out-Null }
    foreach ($item in @(Get-ChildItem -LiteralPath $Source -Force)) {
        $target = Join-Path $Destination $item.Name
        if ($item.PSIsContainer) {
            if (Test-Path -LiteralPath $target -PathType Container) {
                Merge-DirectoryTree -Source $item.FullName -Destination $target
                continue
            }
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
        } else {
            if (Test-Path -LiteralPath $target -PathType Container) {
                throw "Cannot place file '$($item.Name)': a directory of that name already exists at $target."
            }
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force }
        }
        Move-Item -LiteralPath $item.FullName -Destination $target
    }
}

function Expand-StriimArchive {
    # Striim zips wrap everything in one top-level folder - flatten it into Destination.
    #
    # Extracts into a private staging folder, then MERGES into Destination. The old version
    # extracted straight into Destination and flattened with Move-Item, which cannot merge
    # directories, so any top-level name already present in Destination aborted the step with
    # 'Cannot create a file when that file already exists'. Destination is never empty here:
    # Start-InstallTranscript has already created logs\ (and is writing to it), and the Node zip
    # ships its own logs\ - so every fresh Node install failed at Extract. The half-moved tree also
    # made Retry dangerous: the next pass saw several top-level folders, skipped flattening, and the
    # step's Test then passed on an install with half its folders still nested. Staging makes every
    # pass start clean; existing files (downloads\, logs\, this script, the plan file) are left alone
    # unless the zip carries the same name.
    param(
        [Parameter(Mandatory)][string]$ZipPath,
        [Parameter(Mandatory)][string]$Destination
    )
    if (-not (Test-Path $Destination)) { New-Item -ItemType Directory -Force -Path $Destination | Out-Null }
    # Inside Destination: same volume (so the merge is a rename, not a copy) and known writable.
    $staging = Join-Path $Destination ('.extract-{0}' -f [guid]::NewGuid().ToString('N'))
    try {
        Expand-Archive -Path $ZipPath -DestinationPath $staging -Force
        $topDirs = @(Get-ChildItem -LiteralPath $staging -Directory -Force)
        if ($topDirs.Count -eq 1) {
            Merge-DirectoryTree -Source $topDirs[0].FullName -Destination $Destination
            Remove-Item -LiteralPath $topDirs[0].FullName -Recurse -Force
        }
        # Loose top-level files (and everything, when the zip is not wrapped in one folder).
        Merge-DirectoryTree -Source $staging -Destination $Destination
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

function Get-SqljdbcAuthDllSource {
    # Locate a usable sqljdbc_auth.dll WITHOUT downloading. Returns a path or $null.
    #
    # Two naming conventions are accepted. Microsoft distributes this file as
    # 'mssql-jdbc_auth-<version>.x64.dll' inside mssql-jdbc_auth.zip; the classic name is
    # 'sqljdbc_auth.dll'. Anyone who downloads it themselves gets the versioned name, so matching
    # only the classic one made a correctly-obtained driver package fail to satisfy this step.
    #
    # Search order matters on a REINSTALL: the clean and extract steps run before the auth step and
    # wipe everything under the install path except downloads\, so a copy left in lib\ or beside a
    # script that lives inside the install dir is destroyed before it can be used. downloads\ is the
    # only location that survives, so it is checked first.
    param([string]$InstallPath)
    $dirs = @($script:DownloadDir, $script:ScriptDir)
    if ($InstallPath) { $dirs += (Join-Path $InstallPath 'lib') }
    foreach ($dir in $dirs) {
        if (-not $dir -or -not (Test-Path $dir)) { continue }
        $exact = Join-Path $dir 'sqljdbc_auth.dll'
        if (Test-Path $exact) { return $exact }
        $versioned = Get-ChildItem -Path $dir -Filter 'mssql-jdbc_auth-*.x64.dll' -File -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending | Select-Object -First 1
        if ($versioned) { return $versioned.FullName }
    }
    return $null
}

function Get-SqljdbcAuthManualInstructions {
    # One message, used by both the plan-time gate and the step failure, so the user is told the
    # same actionable thing either way. The old error named three directories and no remedy.
    return @"
sqljdbc_auth.dll could not be found or downloaded.

It ships only inside Microsoft's JDBC auth package - Striim's own lib\ does not contain it:
  $script:SqljdbcAuthUrl

Download it, extract x64\mssql-jdbc_auth-*.x64.dll, and place that file in:
  $script:DownloadDir
(no rename needed), then re-run this wizard.

Alternatively drop the whole mssql-jdbc_auth.zip into that directory - this wizard will
unpack it. On an air-gapped host, running -DownloadOnly on a connected machine bundles
that zip for you.

Alternatively answer 'n' to Integrated Security if you are using SQL Server authentication.
"@
}

function Install-SqljdbcAuthDllFromWeb {
    # Obtain Microsoft's auth package and extract the x64 DLL into downloads\.
    #
    # Air-gapped installs: mssql-jdbc_auth.zip is in the manifest, so -DownloadOnly bundles it into
    # downloads\ on the internet-connected machine. This function finds that copy and extracts from
    # it WITHOUT any network access - the Get-RemoteFile call below is skipped entirely when the zip
    # is already present. Nothing else is needed to make Integrated Security work offline.
    #
    # Returns the extracted path, or $null on any failure: a download problem must degrade to the
    # manual instructions, never abort the install.
    $dest = Join-Path $script:DownloadDir 'mssql-jdbc_auth.zip'
    $work = Join-Path $script:DownloadDir 'mssql-jdbc_auth_extract'
    try {
        if (Test-Path $dest) {
            Write-Log -Level Info -Message "Using bundled $(Split-Path $dest -Leaf) from downloads\ (no download needed)."
        } else {
            Write-Log -Level Info -Message "Downloading sqljdbc_auth.dll from $script:SqljdbcAuthUrl"
            Get-RemoteFile -Uri $script:SqljdbcAuthUrl -OutFile $dest
        }
        if (Test-Path $work) { Remove-Item -Path $work -Recurse -Force }
        Expand-Archive -Path $dest -DestinationPath $work -Force
        $dll = Get-ChildItem -Path $work -Recurse -Filter 'mssql-jdbc_auth-*.x64.dll' -File -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $dll) {
            Write-Log -Level Warn -Message 'Downloaded auth package did not contain an x64 DLL.'
            return $null
        }
        $final = Join-Path $script:DownloadDir 'sqljdbc_auth.dll'
        Copy-Item -Path $dll.FullName -Destination $final -Force
        Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
        return $final
    } catch {
        Write-Log -Level Warn -Message "Could not download sqljdbc_auth.dll: $($_.Exception.Message)"
        return $null
    }
}

function Install-SqljdbcAuthDll {
    # Place the DLL into System32 under the classic name, which is what the JDBC driver loads.
    # Local copies first, then the download; the download is attempted here as well as at plan time
    # so that -Retry after a transient network failure can succeed without a full re-run.
    param([Parameter(Mandatory)][string]$InstallPath)
    $source = Get-SqljdbcAuthDllSource -InstallPath $InstallPath
    if (-not $source) { $source = Install-SqljdbcAuthDllFromWeb }
    if (-not $source) { throw (Get-SqljdbcAuthManualInstructions) }
    Copy-Item -Path $source -Destination 'C:\Windows\System32\sqljdbc_auth.dll' -Force
    Write-Log -Level Info -Message "Placed sqljdbc_auth.dll into System32 (from $source)"
}

function Update-PathValue {
    # Pure: case-insensitive compare with trailing-backslash trimming to avoid duplicate entries.
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$CurrentPath,
        [Parameter(Mandatory)][string]$NewEntry
    )
    $entries = @($CurrentPath -split ';' | Where-Object { $_ -ne '' })
    $normalizedNew = $NewEntry.TrimEnd('\')
    foreach ($entry in $entries) {
        if ($entry.TrimEnd('\') -ieq $normalizedNew) { return ($entries -join ';') }
    }
    return ((@($entries) + $NewEntry) -join ';')
}

function Add-MachinePathEntry {
    # Machine-scope write requires elevation (we are elevated during Execute).
    param([Parameter(Mandatory)][string]$Entry)
    $current = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $updated = Update-PathValue -CurrentPath $current -NewEntry $Entry
    if ($updated -ne $current) {
        [Environment]::SetEnvironmentVariable('Path', $updated, 'Machine')
    }
    Update-SessionEnvironment
}

function Get-SystemProbes {
    # Read-only pre-elevation probes feeding New-InstallPlan (spec 2.3: plan = answers + probes).
    $cached = @()
    if (Test-Path $script:DownloadDir) {
        $cached = @(Get-ChildItem -Path $script:DownloadDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    }
    return [pscustomobject]@{
        Java17Resolvable  = (Test-Java17Resolvable -Findings (Find-JavaInstallations))
        VcRedistInstalled = (Test-VcRedistInstalled)
        OleDb             = (Get-OleDbDriverInfo)
        CachedFiles       = $cached
    }
}

function New-VcRedistStep {
    return New-InstallStep -Name 'Visual C++ 2015-2019 Redistributable (x64)' -Test {
        Test-VcRedistInstalled
    } -Action {
        Install-VcRedist
    }
}

function New-OleDbStep {
    return New-InstallStep -Name 'Microsoft OLE DB Driver for SQL Server' -Test {
        $info = Get-OleDbDriverInfo
        if ($info.Present -and -not $info.KnownGood) {
            Write-Log -Level Warn -Message "OLE DB Driver $($info.Version) present but not in the known-good list ($($script:KnownGoodOleDbVersions -join ', ')) - continuing (warn, not block)."
        }
        $info.Present
    } -Action {
        Install-OleDbDriver
    }
}

function New-ExtractStep {
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $mainZipName = if ($iv.NodeType -eq 'A') { "Striim_Agent_$($iv.Version).zip" } else { "Striim_$($iv.Version).zip" }
    $downloadDir = $script:DownloadDir   # $script: is unreachable inside GetNewClosure blocks
    return New-InstallStep -Name "Extract Striim -> $($iv.InstallPath)" -Critical -Test {
        (Test-StriimInstallDir -Path $iv.InstallPath).IsInstall
    }.GetNewClosure() -Action {
        $zip = Join-Path $downloadDir $mainZipName
        if (-not (Test-Path $zip)) { throw "$mainZipName not found in $downloadDir." }
        Expand-StriimArchive -ZipPath $zip -Destination $iv.InstallPath
    }.GetNewClosure()
}

function New-AuthDllStep {
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    return New-InstallStep -Name 'Place sqljdbc_auth.dll into System32 (Integrated Security)' -Test {
        Test-Path 'C:\Windows\System32\sqljdbc_auth.dll'
    } -Action {
        Install-SqljdbcAuthDll -InstallPath $iv.InstallPath
    }.GetNewClosure()
}

function New-PathStep {
    param([Parameter(Mandatory)][object]$Plan)
    $libPath = Join-Path $Plan.Interview.InstallPath 'lib'
    return New-InstallStep -Name "Add $libPath to the system PATH" -Test {
        $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        (Update-PathValue -CurrentPath $machine -NewEntry $libPath) -eq $machine
    }.GetNewClosure() -Action {
        Add-MachinePathEntry -Entry $libPath
    }.GetNewClosure()
}

function Get-ConfigProperty {
    # Field lore: split on the FIRST = only; commented lines do not count as values.
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$PropertyName
    )
    if (-not (Test-Path $ConfigPath)) { return $null }
    $line = Get-Content $ConfigPath | Where-Object {
        $_ -match "^\s*$([regex]::Escape($PropertyName))\s*=" -and -not $_.TrimStart().StartsWith('#')
    } | Select-Object -First 1
    if ($line) { return $line.Split('=', 2)[1].Trim() }
    return $null
}

function Update-ConfigContent {
    # Pure: set/uncomment each property in place; append when absent. Interview already
    # collected the values, so this is non-interactive (unlike the OG's prompt-per-property).
    param(
        # AllowEmptyString is LOAD-BEARING: Mandatory validates EVERY array element, and any
        # blank line in the config file is an empty string (field bug: binding error at the
        # config-write step on Striim's own template). AllowEmptyCollection covers empty files.
        [Parameter(Mandatory)][AllowEmptyString()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Properties
    )
    $result = New-Object System.Collections.ArrayList
    foreach ($l in $Lines) { [void]$result.Add($l) }
    foreach ($name in $Properties.Keys) {
        $value = $Properties[$name]
        $pattern = "^#?\s*$([regex]::Escape($name))\s*="
        $found = $false
        for ($i = 0; $i -lt $result.Count; $i++) {
            if ($result[$i] -match $pattern) {
                $result[$i] = "$name=$value"
                $found = $true
                break
            }
        }
        if (-not $found) { [void]$result.Add("$name=$value") }
    }
    return @($result)
}

function Set-ConfigFileProperties {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Properties
    )
    if (-not (Test-Path $ConfigPath)) { throw "Configuration file not found: $ConfigPath" }
    $updated = Update-ConfigContent -Lines @(Get-Content $ConfigPath) -Properties $Properties
    Set-Content -Path $ConfigPath -Value $updated
}

function Get-ConfigFileProperties {
    # Parse a Striim .conf/.properties file into an ordered key/value map. Commented and blank lines
    # are ignored; only live 'key=value' lines are returned.
    param([Parameter(Mandatory)][string]$ConfigPath)
    $map = [ordered]@{}
    if (-not (Test-Path $ConfigPath)) { return $map }
    foreach ($line in @(Get-Content -LiteralPath $ConfigPath)) {
        if ($line -match '^\s*[#;]') { continue }
        if ($line -match '^\s*(?<k>[^=\s]+)\s*=\s*(?<v>.*)$') {
            $map[$Matches['k']] = $Matches['v'].Trim()
        }
    }
    return $map
}

function Get-CarryForwardProperties {
    # Properties to preserve from a previous agent.conf across a reinstall/upgrade.
    #
    # Reinstall and Upgrade clean the install directory and extract a FRESH config from the zip, so
    # anything the operator had customised is replaced by the shipped defaults. Write-AgentConfig
    # then sets only the handful of properties the interview collects, and the restore step does not
    # cover agent.conf. Everything else was therefore silently lost.
    #
    # Seen in the field on an agent talking to a Kubernetes-hosted cluster: httpPort/httpsPort had
    # been moved to the NodePort range and smartrouting disabled, and an upgrade reset them to 9080
    # /9081. The agent then timed out connecting, with nothing in the output to suggest why.
    #
    # Returns old values that (a) differ from the freshly-extracted default, and (b) are not owned by
    # the interview - the user's answers must always win over a stale backup.
    param(
        [Parameter(Mandatory)][string]$OldConfigPath,
        [Parameter(Mandatory)][string]$NewConfigPath,
        [Parameter(Mandatory)][string[]]$InterviewOwnedKeys
    )
    $carry = [ordered]@{}
    if (-not (Test-Path $OldConfigPath)) { return $carry }
    $oldProps = Get-ConfigFileProperties -ConfigPath $OldConfigPath
    $newProps = Get-ConfigFileProperties -ConfigPath $NewConfigPath
    foreach ($key in $oldProps.Keys) {
        if ($InterviewOwnedKeys -contains $key) { continue }
        $oldValue = [string]$oldProps[$key]
        $newValue = if ($newProps.Contains($key)) { [string]$newProps[$key] } else { $null }
        if ($oldValue -ne $newValue) { $carry[$key] = $oldValue }
    }
    return $carry
}

function Write-AgentConfig {
    # Required/optional props carried from the OG:
    #   Agent: striim.cluster.clusterName, striim.node.servernode.address (+ striim.cluster.https.enabled, MEM_MAX)
    #   Node:  CompanyName, LicenceKey, ProductKey, WAClusterName (+ MEM_MAX)
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $configPath = Join-Path $iv.InstallPath $artifacts.ConfigFile
    $props = [ordered]@{}
    if ($iv.NodeType -eq 'A') {
        $props['striim.cluster.clusterName'] = $iv.ClusterName
        $props['striim.node.servernode.address'] = $iv.ServerAddress
        $props['striim.cluster.https.enabled'] = if ($iv.HttpsEnabled) { 'true' } else { 'false' }
        # Transport ports - written explicitly so a non-default deployment (Kubernetes NodePorts,
        # load balancer, port-remapping proxy) survives a reinstall or upgrade instead of silently
        # reverting to the shipped 9080/9081.
        if ($iv.PSObject.Properties['HttpPort']  -and $iv.HttpPort)  { $props['striim.node.httpPort']  = [string]$iv.HttpPort }
        if ($iv.PSObject.Properties['HttpsPort'] -and $iv.HttpsPort) { $props['striim.node.httpsPort'] = [string]$iv.HttpsPort }
        if ($iv.PSObject.Properties['HazelcastPort'] -and $iv.HazelcastPort) { $props['striim.node.hazelcast.port'] = [string]$iv.HazelcastPort }
        if ($iv.PSObject.Properties['SmartRouting'] -and $iv.SmartRouting -eq 'false') { $props['striim.hazelcast.client.smartrouting'] = 'false' }
    } else {
        $props['CompanyName'] = $iv.NodeLicense.CompanyName
        $props['LicenceKey']  = $iv.NodeLicense.LicenceKey
        $props['ProductKey']  = $iv.NodeLicense.ProductKey
        $props['WAClusterName'] = $iv.ClusterName
        if (Test-ExternalMdr -Interview $iv) {
            # Striim docs: MetadataDb=postgres|oracle plus location, database name and user. The
            # password lives in the keystore (sksConfig -p), never in this file.
            $props['MetadataDb'] = ([string]$iv.MdrType).ToLower()
            $props['MetaDataRepositoryLocation'] = $iv.MdrLocation
            $props['MetaDataRepositoryDBname'] = $iv.MdrDbName
            $props['MetaDataRepositoryUname'] = $iv.MdrUser
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($iv.MemMax)) { $props['MEM_MAX'] = $iv.MemMax }
    if (-not [string]::IsNullOrWhiteSpace($iv.MemMin)) { $props['MEM_MIN'] = $iv.MemMin }
    # Carry forward customisations from the previous install's config, which the clean+extract
    # replaced with shipped defaults. Applied BEFORE the interview values below, so the user's
    # answers always win. Only runs when a backup of the old config exists (reinstall/upgrade).
    if ($Plan.PSObject.Properties['Backup'] -and $Plan.Backup -and $Plan.Backup.BackupDir) {
        $oldConfig = Join-Path $Plan.Backup.BackupDir $artifacts.ConfigFile
        $carry = Get-CarryForwardProperties -OldConfigPath $oldConfig -NewConfigPath $configPath `
                                            -InterviewOwnedKeys @($props.Keys)
        if ($carry.Count -gt 0) {
            Set-ConfigFileProperties -ConfigPath $configPath -Properties $carry
            Write-Log -Level Info -Message ("Carried forward {0} customised setting(s) from the previous {1}: {2}" -f `
                $carry.Count, $artifacts.ConfigFile, (($carry.Keys) -join ', '))
        }
    }
    Set-ConfigFileProperties -ConfigPath $configPath -Properties $props
    # Keep wrapper.conf (yajsw service JVM args) in lockstep so the service does not silently override
    # agent.conf at JVM start. On a FRESH install wrapper.conf does not exist yet at this point - it is
    # created later by the service-registration step - so this is a no-op here and the real sync happens
    # in New-WrapperSyncStep after registration. See Update-WrapperConfFromInterview.
    [void](Update-WrapperConfFromInterview -Interview $iv)
}

function Update-WrapperConfFromInterview {
    # Write the interview's cluster/heap values into the service wrapper.conf JVM args.
    # Returns $true when wrapper.conf was found and synced, $false when it is absent.
    #
    # Split out of Write-AgentConfig because the ordering matters: the config step runs BEFORE the
    # service step, and the service step is what creates wrapper.conf. Syncing only from the config
    # step therefore always skipped on a fresh install, leaving yajsw's generated wrapper.conf with
    # EMPTY -Dstriim.cluster.clusterName= / -Dstriim.node.servernode.address= args. Because those args
    # override agent.conf at JVM start, the registered service then started a JVM with nowhere to
    # connect - silently, since the install itself reported success.
    param([Parameter(Mandatory)][object]$Interview)
    if (-not (Resolve-WrapperConfPath -InstallPath $Interview.InstallPath -NodeType $Interview.NodeType)) {
        Write-Log -Level Info -Message 'No wrapper.conf (Windows service wrapper) present - skipped JVM-arg sync; agent.conf is authoritative.'
        return $false
    }
    $fieldByKey = @{
        MEM_MAX       = $Interview.MemMax
        MEM_MIN       = $Interview.MemMin
        ClusterName   = $Interview.ClusterName
        ServerAddress = $Interview.ServerAddress
    }
    foreach ($entry in $script:WrapperPropertyMap) {
        $val = [string]$fieldByKey[$entry.Key]
        if ([string]::IsNullOrWhiteSpace($val)) { continue }   # never write a blank arg
        Set-WrapperProperty -InstallPath $Interview.InstallPath -NodeType $Interview.NodeType -MapEntry $entry -NewValue $val
    }
    return $true
}

function Test-WrapperConfInSync {
    # $true when wrapper.conf is absent (nothing to sync) or every mapped arg already carries the
    # interview value. A blank arg counts as OUT of sync: a blank -D arg still clobbers agent.conf.
    param([Parameter(Mandatory)][object]$Interview)
    if (-not (Resolve-WrapperConfPath -InstallPath $Interview.InstallPath -NodeType $Interview.NodeType)) { return $true }
    $fieldByKey = @{
        MEM_MAX       = $Interview.MemMax
        MEM_MIN       = $Interview.MemMin
        ClusterName   = $Interview.ClusterName
        ServerAddress = $Interview.ServerAddress
    }
    foreach ($entry in $script:WrapperPropertyMap) {
        $want = [string]$fieldByKey[$entry.Key]
        if ([string]::IsNullOrWhiteSpace($want)) { continue }   # we never write these, so never check them
        $have = Get-WrapperProperty -InstallPath $Interview.InstallPath -NodeType $Interview.NodeType -MapEntry $entry
        # $null = arg absent entirely (agent.conf wins, no conflict); '' or a different value = out of sync.
        if ($null -eq $have) { continue }
        if ($have -ne $want) { return $false }
    }
    return $true
}

function Test-AgentConfigWritten {
    # Required props present, non-empty, AND matching what the interview collected.
    #
    # This used to check presence only, which made the step a no-op on any flow where the config
    # already had values - i.e. every Reconfigure. Changing a port (or the cluster name, or the
    # server address) via maintenance option 3 was accepted at the prompt, echoed in the plan card,
    # reported [OK], and then never written. Comparing values is what makes the step actually
    # idempotent rather than merely inert.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $configPath = Join-Path $iv.InstallPath $artifacts.ConfigFile
    if (-not (Test-Path $configPath)) { return $false }

    # key -> expected value ($null = only require non-empty, e.g. licence fields we do not re-derive)
    $expected = [ordered]@{}
    if ($iv.NodeType -eq 'A') {
        $expected['striim.cluster.clusterName']        = [string]$iv.ClusterName
        $expected['striim.node.servernode.address']    = [string]$iv.ServerAddress
        $expected['striim.cluster.https.enabled']      = if ($iv.HttpsEnabled) { 'true' } else { 'false' }
        if ($iv.PSObject.Properties['HttpPort']  -and $iv.HttpPort)  { $expected['striim.node.httpPort']  = [string]$iv.HttpPort }
        if ($iv.PSObject.Properties['HttpsPort'] -and $iv.HttpsPort) { $expected['striim.node.httpsPort'] = [string]$iv.HttpsPort }
        if ($iv.PSObject.Properties['HazelcastPort'] -and $iv.HazelcastPort) { $expected['striim.node.hazelcast.port'] = [string]$iv.HazelcastPort }
        if ($iv.PSObject.Properties['SmartRouting'] -and $iv.SmartRouting -eq 'false') { $expected['striim.hazelcast.client.smartrouting'] = 'false' }
    } else {
        foreach ($p in @('CompanyName', 'LicenceKey', 'ProductKey')) { $expected[$p] = $null }
        $expected['WAClusterName'] = [string]$iv.ClusterName
        if (Test-ExternalMdr -Interview $iv) {
            $expected['MetadataDb'] = ([string]$iv.MdrType).ToLower()
            $expected['MetaDataRepositoryLocation'] = [string]$iv.MdrLocation
            $expected['MetaDataRepositoryDBname'] = [string]$iv.MdrDbName
            $expected['MetaDataRepositoryUname'] = [string]$iv.MdrUser
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($iv.MemMax)) { $expected['MEM_MAX'] = [string]$iv.MemMax }
    if (-not [string]::IsNullOrWhiteSpace($iv.MemMin)) { $expected['MEM_MIN'] = [string]$iv.MemMin }

    foreach ($prop in $expected.Keys) {
        $actual = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName $prop)
        if ([string]::IsNullOrWhiteSpace($actual)) { return $false }
        $want = $expected[$prop]
        if ($null -ne $want -and $actual.Trim() -ne $want.Trim()) { return $false }
    }
    return $true
}

function New-ConfigStep {
    param([Parameter(Mandatory)][object]$Plan)
    $artifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    return New-InstallStep -Name "Write $($artifacts.ConfigFile)" -Critical -Test {
        Test-AgentConfigWritten -Plan $Plan
    }.GetNewClosure() -Action {
        Write-AgentConfig -Plan $Plan
    }.GetNewClosure()
}

function Get-ServiceWrapperZipPath {
    # The yajsw wrapper zip (Category 'ServiceInstaller') for this profile/version - shared by
    # Install-StriimService and Uninstall-StriimWindowsService so both extract the same file.
    param([Parameter(Mandatory)][object]$Interview)
    $zipName = if ($Interview.NodeType -eq 'A') { "Striim_windowsAgent_$($Interview.Version).zip" } else { "Striim_windowsService_$($Interview.Version).zip" }
    return Join-Path $script:DownloadDir $zipName
}

function Get-Java17ExePath {
    # Full path to a JDK 17 java.exe (JAVA_HOME first, then PATH), or $null.
    # Plain assignment, not @(...): Find-JavaInstallations already returns ,@(...), and wrapping it
    # again nests the list, so the filters below match the whole list and .Path becomes an array.
    $findings = Find-JavaInstallations
    $home17 = $findings | Where-Object { $_.Source -eq 'JAVA_HOME' -and $_.Major -eq 17 } | Select-Object -First 1
    if ($home17) { return (Join-Path $home17.Path 'bin\java.exe') }
    $path17 = $findings | Where-Object { $_.Source -eq 'PATH' -and $_.Major -eq 17 } | Select-Object -First 1
    if ($path17) { return $path17.Path }
    return $null
}

function Set-WrapperTemplateJavaCommand {
    # Root cause of the bare 'java.exe' service ImagePath: every Striim yajsw template
    # (wrapper.conf.agent; wrapper.conf.server and wrapper.conf.derby on a Node) ships
    # 'wrapper.java.command = java'. yajsw's WindowsJavaHome.findJava() returns a relative command
    # unchanged, so the service is registered as 'java.exe ...' whatever JAVA_HOME or PATH say at
    # install time. The SCM then resolves it against the PATH services.exe had at boot: that fails
    # after a fresh JDK install, and can pick up an older Java first.
    # Point the templates at the full JDK 17 path before the setup script copies them into
    # wrapper.conf. yajsw then registers the quoted full path, and the application JVM it launches
    # uses the same java.exe. Backslashes are doubled: wrapper.conf is a properties file, and the
    # setup scripts escape <working-dir> the same way.
    param([Parameter(Mandatory)][string]$ServiceConfigDir, [Parameter(Mandatory)][string]$JavaExe)
    $templates = @(Get-ChildItem -LiteralPath $ServiceConfigDir -Recurse -File -Filter 'wrapper.conf.*' -ErrorAction SilentlyContinue)
    if ($templates.Count -eq 0) { throw "No yajsw wrapper.conf.* template found under $ServiceConfigDir." }
    $line = 'wrapper.java.command = ' + ($JavaExe -replace '\\', '\\')
    foreach ($t in $templates) {
        $found = $false
        $out = @(Get-Content -LiteralPath $t.FullName | ForEach-Object {
            if ($_ -match '^\s*wrapper\.java\.command\s*=') { $found = $true; $line } else { $_ }
        })
        if (-not $found) { $out += $line }
        Set-Content -LiteralPath $t.FullName -Value $out -Encoding Default
    }
}

function Split-ServiceCommandLine {
    # Win32_Service.PathName -> executable + the rest of the command line, verbatim. Unlike
    # ConvertFrom-ServicePathName this keeps an UNQUOTED path with spaces whole when it ends in
    # java.exe/javaw.exe (the form the regedit workaround usually leaves behind).
    param([Parameter(Mandatory)][string]$PathName)
    if ($PathName -match '^"(?<exe>[^"]+)"(?<rest>.*)$') { return [pscustomobject]@{ Exe = $Matches['exe']; Rest = $Matches['rest']; Quoted = $true } }
    if ($PathName -match '^(?<exe>.*?javaw?\.exe)(?<rest>(\s.*)?)$') { return [pscustomobject]@{ Exe = $Matches['exe']; Rest = $Matches['rest']; Quoted = $false } }
    $exe = ($PathName -split '\s+')[0]
    return [pscustomobject]@{ Exe = $exe; Rest = $PathName.Substring($exe.Length); Quoted = $false }
}

function Get-ExpectedYajswServiceNames {
    # The SCM names this profile's setup script registers: wrapper.ntservice.name from each yajsw
    # template beside it (Agent: wrapper.conf.agent; Node: wrapper.conf.server + wrapper.conf.derby).
    param([Parameter(Mandatory)][string]$ServiceConfigDir, [string[]]$Exclude = @())
    $names = foreach ($t in @(Get-ChildItem -LiteralPath $ServiceConfigDir -File -Filter 'wrapper.conf.*' -ErrorAction SilentlyContinue)) {
        foreach ($l in @(Get-Content -LiteralPath $t.FullName)) {
            if ($l -match '^\s*wrapper\.ntservice\.name\s*=\s*(\S.*?)\s*$') { $Matches[1]; break }
        }
    }
    return @($names | Where-Object { $_ -and $Exclude -notcontains $_ } | Select-Object -Unique)
}

function Test-ServiceOwnedBy {
    # True when the service's yajsw config file lives inside this installation's service folder
    # (directory boundary, so conf\windowsService-old does not match conf\windowsService).
    param([Parameter(Mandatory)][string]$PathName, [Parameter(Mandatory)][string]$ServiceConfigDir)
    $prefix = '-Dwrapper.config=' + $ServiceConfigDir.TrimEnd('\') + '\'
    return $PathName.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

function Test-YajswServiceSet {
    # Read-only. Every service the profile registers (Get-ExpectedYajswServiceNames) exists, belongs
    # to this installation, and starts an existing, rooted, safely quoted executable. Used after
    # setup and as the service step's idempotence check, so a missing or bare Derby fails both.
    # -Exclude: names deliberately not registered (a -noderby server: 'Derby').
    param([Parameter(Mandatory)][string]$ServiceConfigDir, [string[]]$Exclude = @())
    $names = @(Get-ExpectedYajswServiceNames -ServiceConfigDir $ServiceConfigDir -Exclude $Exclude)
    if ($names.Count -eq 0) { return $false }
    foreach ($n in $names) {
        $svc = Get-CimInstance Win32_Service -Filter "Name='$n'" -ErrorAction SilentlyContinue
        if ($null -eq $svc -or -not $svc.PathName) { return $false }
        if (-not (Test-ServiceOwnedBy -PathName $svc.PathName -ServiceConfigDir $ServiceConfigDir)) { return $false }
        $cmd = Split-ServiceCommandLine -PathName $svc.PathName
        if (-not [System.IO.Path]::IsPathRooted($cmd.Exe)) { return $false }
        if (-not (Test-Path -LiteralPath $cmd.Exe)) { return $false }
        if (-not $cmd.Quoted -and $cmd.Exe -match '\s') { return $false }
    }
    return $true
}

function Repair-ServiceJavaPath {
    # Safety net after registration. Only the services this profile's setup script registers
    # (Get-ExpectedYajswServiceNames: Agent; Striim + Derby on a Node - Striim depends on Derby), and
    # only when their yajsw config lives in this installation (Test-ServiceOwnedBy):
    #   bare java / java.exe / javaw.exe  -> "<JavaExe>" ...   (the regedit workaround, via the SCM)
    #   unquoted rooted path with spaces  -> the same path, quoted
    # Everything else is left alone: absent services, other installations' services, non-Java bare
    # executables. Test-YajswServiceSet then decides whether the registration is good.
    param([Parameter(Mandatory)][string]$ServiceConfigDir, [Parameter(Mandatory)][string]$JavaExe, [string[]]$Exclude = @())
    foreach ($n in @(Get-ExpectedYajswServiceNames -ServiceConfigDir $ServiceConfigDir -Exclude $Exclude)) {
        $svc = Get-CimInstance Win32_Service -Filter "Name='$n'" -ErrorAction SilentlyContinue
        if ($null -eq $svc -or -not $svc.PathName) { continue }
        if (-not (Test-ServiceOwnedBy -PathName $svc.PathName -ServiceConfigDir $ServiceConfigDir)) { continue }
        $cmd = Split-ServiceCommandLine -PathName $svc.PathName
        $newExe = $null
        if (-not [System.IO.Path]::IsPathRooted($cmd.Exe)) {
            if ($cmd.Exe -match '^javaw?(\.exe)?$') { $newExe = $JavaExe }
        } elseif (-not $cmd.Quoted -and $cmd.Exe -match '\s' -and (Test-Path -LiteralPath $cmd.Exe)) {
            $newExe = $cmd.Exe
        }
        if ($null -eq $newExe) { continue }
        $newPathName = '"{0}"{1}' -f $newExe, $cmd.Rest
        $r = Invoke-CimMethod -InputObject $svc -MethodName Change -Arguments @{ PathName = $newPathName }
        if ($r.ReturnValue -ne 0) { throw "Could not update service '$($svc.Name)' command line (Win32_Service.Change returned $($r.ReturnValue))." }
        Write-Log -Level Warn -Message "Service '$($svc.Name)' started with '$($cmd.Exe)'; it now starts `"$newExe`"."
    }
}

function Install-StriimService {
    # yajsw setup scripts require the CURRENT LOCATION to be their folder when invoked (field lore).
    # Always deregister any existing registration first (no-op if none) - a stale service left over
    # from a prior attempt (e.g. one with no extracted ServiceConfigDir) must not block a fresh
    # setupWindowsAgent.ps1/setupWindowsService.ps1 run, and yajsw's installer can fail outright if a
    # service by that name already exists.
    param([Parameter(Mandatory)][object]$Plan)
    Uninstall-StriimWindowsService -Plan $Plan
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $zipPath = Get-ServiceWrapperZipPath -Interview $iv
    if (-not (Test-Path $zipPath)) { throw "$(Split-Path $zipPath -Leaf) not found in $script:DownloadDir." }
    $serviceConfigDir = Join-Path $iv.InstallPath $artifacts.ServiceConfigDir
    if (Test-Path $serviceConfigDir) { Remove-Item -Path $serviceConfigDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $serviceConfigDir | Out-Null
    Expand-StriimArchive -ZipPath $zipPath -Destination $serviceConfigDir
    $setupScript = Join-Path $serviceConfigDir $artifacts.ServiceSetupScript
    if (-not (Test-Path $setupScript)) { throw "Setup script $($artifacts.ServiceSetupScript) not found after extraction." }
    $javaExe = Get-Java17ExePath
    if (-not $javaExe) { throw 'Java 17 was not found on JAVA_HOME or PATH; the service cannot be registered with a full java.exe path.' }
    Set-WrapperTemplateJavaCommand -ServiceConfigDir $serviceConfigDir -JavaExe $javaExe
    # yajsw's own installer JVM (bat\setenv.bat) runs %JAVA_HOME%\bin\java, else 'java' from PATH.
    # Point JAVA_HOME at the JDK only when <home>\bin\java.exe exists - a PATH shim such as Oracle's
    # ...\Common Files\Oracle\Java\javapath\java.exe has no such layout, and setenv.bat would then
    # run a java that does not exist - otherwise unset it so setenv.bat uses PATH. Restore it after,
    # so the Verify phase reports the machine's real JAVA_HOME, not this temporary value.
    $oldJavaHome = $env:JAVA_HOME
    $candidateHome = Split-Path (Split-Path $javaExe -Parent) -Parent
    $env:JAVA_HOME = if (Test-Path -LiteralPath (Join-Path $candidateHome 'bin\java.exe')) { $candidateHome } else { $null }
    Push-Location $serviceConfigDir
    try {
        if (Test-NoDerby -Interview $iv) {
            # Striim's 'Adding a server to a cluster': setupWindowsService.ps1 -noderby - the cluster's
            # repository lives elsewhere, so this server registers only the Striim service.
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupScript -noderby
        } else {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setupScript
        }
        if ($LASTEXITCODE -ne 0) { throw "Service setup script exited with code $LASTEXITCODE." }
    } finally {
        Pop-Location
        $env:JAVA_HOME = $oldJavaHome
    }
    # setupWindows*.ps1 does not pass installService.bat's exit code on, so check the result itself.
    $exclude = if (Test-NoDerby -Interview $iv) { @($artifacts.CompanionServiceNames) } else { @() }
    Repair-ServiceJavaPath -ServiceConfigDir $serviceConfigDir -JavaExe $javaExe -Exclude $exclude
    if (-not (Test-YajswServiceSet -ServiceConfigDir $serviceConfigDir -Exclude $exclude)) {
        $expected = (Get-ExpectedYajswServiceNames -ServiceConfigDir $serviceConfigDir -Exclude $exclude) -join ', '
        throw "After $($artifacts.ServiceSetupScript), not every expected service ($expected) is registered for $serviceConfigDir with a full java.exe path."
    }
}

function New-ServiceStep {
    # Test must not trust bare existence. Three ways a registered service can still be broken:
    #
    # 1. A prior failed attempt left a registration whose wrapper exe was never extracted.
    # 2. yajsw registers under its own internal Name (e.g. 'com.webaction.agent.Agent') and puts
    #    'Striim Agent' in DisplayName only, so a bare Name='<ServiceName>' filter finds nothing even
    #    though registration succeeded - hence Get-StriimServiceCim, which falls back to DisplayName.
    # 3. On a REINSTALL the clean step deletes conf\windowsAgent (and with it wrapper.conf and the
    #    yajsw bat files) while the SCM registration survives, because deregistration is not part of
    #    a reinstall. A Test that only asks 'is a service registered?' then reports 'Already present',
    #    skips re-running yajsw, and the install completes reporting success with a service pointing
    #    at a wrapper directory the same run just deleted. The service cannot start, and the wrapper
    #    sync step skips too, so nothing downstream notices.
    #
    # So: confirm the SCM entry, that its exe resolves, AND that yajsw's own wrapper.conf is on disk.
    # Failing the last check makes this step self-healing on reinstall.
    param([Parameter(Mandatory)][object]$Plan)
    $artifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    $iv = $Plan.Interview
    return New-InstallStep -Name "Register '$($artifacts.ServiceName)' Windows service" -Test {
        # Every service the profile registers (Node: Striim AND Derby) must exist, belong to this
        # installation and start a rooted java.exe. A bare 'java.exe' can resolve via PATH here yet
        # not for the SCM at start time (it uses the PATH services.exe had at boot): treat as broken
        # so a reinstall/upgrade re-registers it.
        $exclude = if (Test-NoDerby -Interview $iv) { @($artifacts.CompanionServiceNames) } else { @() }
        if (-not (Test-YajswServiceSet -ServiceConfigDir (Join-Path $iv.InstallPath $artifacts.ServiceConfigDir) -Exclude $exclude)) { return $false }
        $null -ne (Resolve-WrapperConfPath -InstallPath $iv.InstallPath -NodeType $iv.NodeType)
    }.GetNewClosure() -Action {
        Install-StriimService -Plan $Plan
    }.GetNewClosure()
}

function New-WrapperSyncStep {
    # Runs AFTER New-ServiceStep, because registration is what creates wrapper.conf. Without this the
    # service starts a JVM with empty -Dstriim.cluster.clusterName= / -Dstriim.node.servernode.address=
    # args (they override agent.conf), and the agent has nowhere to connect - with no error at install
    # time. Idempotent: the Test passes once every mapped arg carries the interview value.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    return New-InstallStep -Name 'Sync service wrapper.conf JVM args with conf settings' -Test {
        Test-WrapperConfInSync -Interview $iv
    }.GetNewClosure() -Action {
        [void](Update-WrapperConfFromInterview -Interview $iv)
    }.GetNewClosure()
}

function Test-CmdSafeSecret {
    # True when a password survives being passed inside "..." to a .bat via cmd.exe /c unchanged.
    # cmd expands %VAR% (and !VAR!), and " & | < > ^ end or alter the argument - part of the secret
    # could then run as a command or reach the console and the transcript. Conservative allowlist;
    # never logs the value.
    param([Parameter(Mandatory)][securestring]$Secure)
    $plain = ConvertTo-PlainText -Secure $Secure
    try { return [bool]($plain -cmatch '^[A-Za-z0-9@#$*_+\-\[\]{}:./?~]+$') } finally { $plain = $null }
}

function Get-KeystoreDeferralReason {
    # $null when the keystore can be generated unattended; otherwise one line naming which password
    # was skipped or is unusable. Never includes a password or any character from one.
    param([Parameter(Mandatory)][object]$Interview)
    if ($Interview.NodeType -eq 'N' -and -not ($Interview.PSObject.Properties['MdrType'] -and $Interview.MdrType)) {
        return 'no MDR type was chosen'
    }
    if ($Interview.NodeType -eq 'N' -and $Interview.MdrType -in @('Oracle', 'Postgres') -and
        -not ($Interview.PSObject.Properties['MdrLocation'] -and $Interview.MdrLocation)) {
        return "the $($Interview.MdrType) repository connection details were skipped"
    }
    $labels = [ordered]@{ KeystorePassword = 'keystore password'; SysPassword = "'sys' password" }
    if ($Interview.NodeType -eq 'N') {
        # Required, not optional: sksConfig.bat initialises every option as SET X="" and forwards it
        # as -D...="%X%", so an omitted flag reaches Java as a literal '"' rather than as 'unset'.
        # That is exactly the 'Unsupported MDR type: "' abort - and an omitted -p would store '"' as
        # the MDR password.
        $labels['AdminPassword'] = "'admin' password"
        $labels['MdrPassword'] = 'MDR password'
    }
    $skipped = @(); $unsafe = @()
    foreach ($k in $labels.Keys) {
        $v = if ($Interview.PSObject.Properties[$k]) { $Interview.$k } else { $null }
        if (-not $v) { $skipped += $labels[$k]; continue }
        if (-not (Test-CmdSafeSecret -Secure $v)) { $unsafe += $labels[$k] }
    }
    $parts = @()
    if ($skipped.Count -gt 0) { $parts += "skipped: $($skipped -join ', ')" }
    if ($unsafe.Count -gt 0) {
        $parts += ("cannot be passed on the command line: $($unsafe -join ', ') (allowed characters: " +
                   'letters, digits and @#$*_+-[]{}:./?~ - not ! % & ^ = , ; ( ) quotes or spaces)')
    }
    if ($parts.Count -eq 0) { return $null }
    return ($parts -join '; ')
}

function Test-KeystorePasswordsProvided {
    # Non-interactive keystore generation needs every password the profile's script takes, each
    # cmd-safe (Test-CmdSafeSecret): Agent aksConfig.bat: keystore + sys. Node sksConfig.bat:
    # keystore + sys + admin + MDR type + MDR password. False means the keystore step is deferred to the interactive script -
    # the plan card, the step and Invoke-KeystoreConfig all decide with this one function.
    param([Parameter(Mandatory)][object]$Interview)
    return ($null -eq (Get-KeystoreDeferralReason -Interview $Interview))
}

function Invoke-CmdCapture {
    # Run a cmd.exe command line, echo its output (so the transcript keeps it) and return the lines.
    # EAP is relaxed for the call: under 'Stop', a 2>&1 merge on Windows PowerShell 5.1 turns the
    # first stderr line into a terminating NativeCommandError (see Get-JavaVersionProbeOutput).
    # $LASTEXITCODE is left as cmd.exe set it.
    param([Parameter(Mandatory)][string]$CommandLine)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& cmd.exe /c $CommandLine 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ }
        })
    } finally {
        $ErrorActionPreference = $old
    }
    foreach ($l in $lines) { Write-Host $l }
    return , $lines
}

function Invoke-KeystoreConfig {
    # .bat files run via cmd /c with the working directory set to their folder - direct
    # invocation from PowerShell is unreliable (field lore).
    # Passwords provided -> automatic flags; skipped -> interactive final step.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $batPath = Join-Path $iv.InstallPath $artifacts.KeystoreScript
    if (-not (Test-Path $batPath)) { throw "Keystore script not found: $batPath" }
    # GenerateAgentConfig (invoked by the keystore script) reads striim.node.servernode.address from
    # agent.conf and builds https://<value>:<port>/security/nodeAuth WITHOUT splitting on commas.
    # agent.conf legitimately holds a comma-separated list for a multi-server cluster - the agent
    # runtime parses it correctly - but here it produces a malformed hostname:
    #   https://10.0.0.1,10.0.0.2:9081/...  ->  UnknownHostException
    # Reducing the value to its first entry for the duration of the call fixes it; any one reachable
    # cluster member can authenticate 'sys'. Leaving the value EMPTY is not an option either: that
    # falls back to https://localhost:9081 and is refused. Both behaviours verified on a two-node
    # cluster. Restored in the finally below so the agent keeps its full failover list.
    $confPath = Join-Path $iv.InstallPath $artifacts.ConfigFile
    $addrProperty = 'striim.node.servernode.address'
    $originalConfLines = $null
    if ((Test-Path $confPath) -and $iv.ServerAddress -and $iv.ServerAddress -match ',') {
        $firstAddr = ($iv.ServerAddress -split ',')[0].Trim()
        $originalConfLines = @(Get-Content -LiteralPath $confPath)
        $temp = $originalConfLines | ForEach-Object {
            if ($_ -match "^\s*$([regex]::Escape($addrProperty))\s*=") { "$addrProperty=$firstAddr" } else { $_ }
        }
        Set-Content -LiteralPath $confPath -Value $temp -Encoding ASCII
        Write-Log -Level Info -Message "Temporarily set $addrProperty to $firstAddr for keystore generation (the script cannot parse a comma-separated list); the full list is restored afterwards."
    }
    Push-Location $iv.InstallPath
    try {
        if (Test-KeystorePasswordsProvided -Interview $iv) {
            $ksPlain = ConvertTo-PlainText -Secure $iv.KeystorePassword
            $sysPlain = ConvertTo-PlainText -Secure $iv.SysPassword
            $adminPlain = if ($iv.NodeType -eq 'N') { ConvertTo-PlainText -Secure $iv.AdminPassword } else { $null }
            $mdrPlain = if ($iv.NodeType -eq 'N' -and $iv.PSObject.Properties['MdrPassword'] -and $iv.MdrPassword) { ConvertTo-PlainText -Secure $iv.MdrPassword } else { $null }
            # Snapshot which keystore files already exist, so a failed run removes only what IT wrote.
            $preExisting = @(@(@($artifacts.KeystoreFiles) + $artifacts.PwdFile) | Where-Object { Test-Path (Join-Path $iv.InstallPath $_) })
            $ksOutput = @()
            try {
                # aksConfig.bat takes flagged arguments only - its :PROCESSARGS loop reads
                # option/value pairs and rejects anything that is not -h/-?/-p/-k:
                #   Usage: "aksConfig.bat" [-p USER_PASSWORD] [-k KEYSTORE_PASSWORD]
                # Passing the passwords positionally printed 'Invalid Option: "<first value>"',
                # jumped to :Usage, and never invoked GenerateAgentConfig at all - so no keystore
                # was produced and the step failed with no useful message.
                #
                # The flags also set COMMAND_LINE_ARGS_PASSED, which the script forwards as
                # -Dstriim.cluster.argsPassed; that is what selects non-interactive mode. Positional
                # args therefore could never have worked, regardless of parsing.
                #
                # The Node's sksConfig.bat uses different letters: -s is the sys password and -p is the
                # MDR (metadata repository) password, so the Agent's '-p sys' would set the wrong one.
                # Full Node usage (sksConfig.bat line 48, 5.4.4.0):
                #   [-a Admin] [-u SaaSAdmin] [-s Sys] [-t MDR Type] [-p MDR Password] [-m Metering]
                #   [-k KeyStore] [-l Oracle MDR SSL] [-e Oracle MDR KeyStore] [-r Oracle MDR TrustStore]
                #   [-v true activate admin] [-x HttpsKeystore] [-y HttpsKeystoreManager]
                # -t is required: without it the script writes the keystore, then aborts with
                # 'Unsupported MDR type: "' and still exits 0.
                if ($iv.NodeType -eq 'N') {
                    $cmdLine = "`"$batPath`" -k `"$ksPlain`" -s `"$sysPlain`" -a `"$adminPlain`" -t `"$($iv.MdrType)`""
                    $cmdLine += " -p `"$mdrPlain`""   # always present: Test-KeystorePasswordsProvided requires it
                    # External MDR: the metering tables (DefineMeteringRepos*.sql) are created by the same
                    # database user as the metadata tables, so the metering password is the MDR password.
                    # Omitting -m would store a literal '"' (see Get-KeystoreDeferralReason).
                    if (Test-ExternalMdr -Interview $iv) { $cmdLine += " -m `"$mdrPlain`"" }
                } else {
                    $cmdLine = "`"$batPath`" -k `"$ksPlain`" -p `"$sysPlain`""
                }
                $ksOutput = Invoke-CmdCapture -CommandLine $cmdLine
            } finally {
                $ksPlain = $null; $sysPlain = $null; $adminPlain = $null; $mdrPlain = $null; $cmdLine = $null
            }
            # The keystore scripts exit 0 even when they abort, so read what they said. Remove any
            # keystore file this run created: a half-written sks.p12 would otherwise satisfy the
            # step's Test on the next run and the failure would be hidden for good.
            $failLine = @($ksOutput | Where-Object { $_ -match '(?i)\baborting\b|^\s*Usage:|Invalid Option' }) | Select-Object -First 1
            if ($failLine) {
                foreach ($rel in @(@($artifacts.KeystoreFiles) + $artifacts.PwdFile)) {
                    if ($preExisting -notcontains $rel) { Remove-Item -LiteralPath (Join-Path $iv.InstallPath $rel) -Force -ErrorAction SilentlyContinue }
                }
                throw "Keystore script reported a failure: '$($failLine.Trim())'. Partial keystore files from this attempt were removed."
            }
        } else {
            Write-Log -Level Info -Message 'One final step needs your input: keystore configuration.'
            & cmd.exe /c "`"$batPath`""
        }
        if ($LASTEXITCODE -ne 0) { throw "Keystore script exited with code $LASTEXITCODE." }
    } finally {
        Pop-Location
        if ($null -ne $originalConfLines) {
            Set-Content -LiteralPath $confPath -Value $originalConfLines -Encoding ASCII
            Write-Log -Level Info -Message "Restored $addrProperty to $($iv.ServerAddress)."
        }
    }
}

function Get-ExistingKeystorePath {
    # Full path to whichever keystore format is present (.jks or .p12), or $null. Callers must not
    # assume .jks - a FIPS-mode host produces PKCS12 and both are equally valid.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][string]$NodeType
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $candidates = if ($artifacts.PSObject.Properties['KeystoreFiles']) { @($artifacts.KeystoreFiles) } else { @($artifacts.JksFile) }
    foreach ($relative in $candidates) {
        $full = Join-Path $InstallPath $relative
        if (Test-Path $full) { return $full }
    }
    return $null
}

function Test-KeystoreFilesExist {
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    return ($null -ne (Get-ExistingKeystorePath -InstallPath $iv.InstallPath -NodeType $iv.NodeType)) -and
           (Test-Path (Join-Path $iv.InstallPath $artifacts.PwdFile))
}

function Test-AgentPkcs12KeystoreRequired {
    # True when the target Agent version needs a PKCS12 agent keystore (5.4.2+).
    param(
        [AllowNull()][AllowEmptyString()][string]$NodeType,
        [AllowNull()][AllowEmptyString()][string]$Version
    )
    if ($NodeType -ne 'A' -or [string]::IsNullOrWhiteSpace($Version)) { return $false }
    $v = ConvertTo-StriimVersion -VersionString $Version
    return ($null -ne $v) -and ($v -ge $script:AgentPkcs12KeystoreVersion)
}

function Test-AgentKeystoreIsJksOnly {
    # True when the agent still has only the JKS keystore (conf\aks.jks present, conf\aks.p12 absent).
    param([Parameter(Mandatory)][string]$InstallPath)
    (Test-Path (Join-Path $InstallPath 'conf\aks.jks')) -and -not (Test-Path (Join-Path $InstallPath 'conf\aks.p12'))
}

function Invoke-AgentKeystoreMigration {
    # Runs the NEW version's migrateAgentKeystore.bat interactively (it may prompt), the same way the
    # interactive keystore path does: cmd /c from the install root. Striim's keystore scripts can
    # exit 0 after aborting, so success is judged by the step's Test (conf\aks.p12 exists), not the
    # exit code alone. The original aks.jks is also in the pre-upgrade backup for rollback.
    param([Parameter(Mandatory)][string]$InstallPath)
    $batPath = Join-Path $InstallPath $script:AgentKeystoreMigrateScript
    if (-not (Test-Path -LiteralPath $batPath)) {
        throw "Keystore migration script not found: $batPath. Check that this Striim version ships it, or contact Striim support."
    }
    Write-Log -Level Info -Message 'Converting the agent keystore from JKS to PKCS12 (aks.jks -> aks.p12). Answer any prompts from the script below.'
    Push-Location $InstallPath
    try {
        & cmd.exe /c "`"$batPath`""
        if ($LASTEXITCODE -ne 0) { throw "migrateAgentKeystore.bat exited with code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
    if (-not (Test-Path (Join-Path $InstallPath 'conf\aks.p12'))) {
        throw 'migrateAgentKeystore.bat finished but conf\aks.p12 was not created. Check its output above.'
    }
}

function New-AgentKeystoreMigrationStep {
    # Upgrade to 5.4.2+ with a JKS agent keystore, and the user confirmed the conversion at interview
    # time. Runs after the restore + keystore steps (so the restored aks.jks is in place) and before the
    # service is registered and started. Not Critical: a skip leaves the JKS keystore, and the
    # verify phase then reports it.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    return New-InstallStep -Name 'Convert agent keystore to PKCS12 via migrateAgentKeystore.bat (aks.jks -> aks.p12, required for 5.4.2+)' -Test {
        Test-Path (Join-Path $iv.InstallPath 'conf\aks.p12')
    }.GetNewClosure() -Action {
        Invoke-AgentKeystoreMigration -InstallPath $iv.InstallPath
    }.GetNewClosure()
}

function New-KeystoreStep {
    # When passwords were supplied at interview time this runs the keystore script non-interactively
    # and the install is genuinely complete.
    #
    # When they were skipped, the script needs a terminal. Running it here - inside the elevated
    # child process, as the last step of a plan - produces a confusing flow: the wizard prints
    # 'One final step needs your input', the batch file emits its own icacls/copy output, and if it
    # fails the user is dropped into a [R]etry/[S]kip/[A]bort menu with no way to tell whether the
    # install itself succeeded. It also cannot be answered at all in an unattended run.
    #
    # So the step is DEFERRED instead: the install completes cleanly, and Show-InstallSummary prints
    # the exact command to run. Test still short-circuits when the keystore already exists (e.g.
    # restored from a backup), in which case nothing is deferred.
    param([Parameter(Mandatory)][object]$Plan)
    $artifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    $iv = $Plan.Interview
    $scriptLeaf = Split-Path $artifacts.KeystoreScript -Leaf
    $hasPasswords = Test-KeystorePasswordsProvided -Interview $iv
    $stepName = if ($hasPasswords) { "Generate keystore via $scriptLeaf" }
                else { "Keystore via $scriptLeaf (deferred - needs your input after this run)" }
    return New-InstallStep -Name $stepName -Test {
        Test-KeystoreFilesExist -Plan $Plan
    }.GetNewClosure() -Action {
        if ($hasPasswords) {
            Invoke-KeystoreConfig -Plan $Plan
        } else {
            $script:KeystoreDeferred = $true
            Write-Log -Level Info -Message "Keystore generation deferred: $scriptLeaf needs interactive input. The command is printed at the end of this run."
        }
    }.GetNewClosure() -Deferrable:(-not $hasPasswords)
}

function Get-RestorableBackupFiles {
    # Relative paths a restore copies back: the keystore pair (only while the cluster still
    # matches - it is bound to its cluster), the backed-up log4j*.properties logging config,
    # and every backed-up lib\ jar. The main conf file (agent.conf/startUp.properties) is
    # NOT copied: the wizard rewrites it from interview answers the backup already prefilled.
    # log4j IS copied - it has no interview to regenerate from, and is cluster-independent so
    # it restores regardless of keystore/cluster match.
    param(
        [Parameter(Mandatory)][string]$BackupDir,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [bool]$IncludeKeystore = $true
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $files = New-Object System.Collections.ArrayList
    if ($IncludeKeystore) {
        foreach ($relative in @(@($artifacts.KeystoreFiles) + $artifacts.PwdFile)) {
            if (Test-Path (Join-Path $BackupDir $relative)) { [void]$files.Add($relative) }
        }
    }
    foreach ($relative in @(Get-Log4jConfigFiles -RootPath $BackupDir)) {
        [void]$files.Add($relative)
    }
    foreach ($jar in @(Get-ChildItem -Path (Join-Path $BackupDir 'lib') -Filter '*.jar' -File -ErrorAction SilentlyContinue)) {
        [void]$files.Add("lib\$($jar.Name)")
    }
    return @($files)
}

function New-RestoreBackupStep {
    # Runs before New-KeystoreStep: a restored keystore makes that step's Test pass, so generation
    # is skipped and the agent keeps its cluster identity. Restores the keystore pair, log4j config
    # and non-default jars - NOT agent.conf, which the config step writes from the interview.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $what = if ($iv.RestoreKeystore) { 'keystore, log4j config, and non-default jars' } else { 'log4j config and non-default jars' }
    return New-InstallStep -Name "Restore $what from $($iv.RestoreFrom)" -Test {
        $files = @(Get-RestorableBackupFiles -BackupDir $iv.RestoreFrom -NodeType $iv.NodeType -IncludeKeystore $iv.RestoreKeystore)
        @($files | Where-Object { -not (Test-Path (Join-Path $iv.InstallPath $_)) }).Count -eq 0
    }.GetNewClosure() -Action {
        foreach ($relative in @(Get-RestorableBackupFiles -BackupDir $iv.RestoreFrom -NodeType $iv.NodeType -IncludeKeystore $iv.RestoreKeystore)) {
            Copy-Item -Path (Join-Path $iv.RestoreFrom $relative) -Destination (Join-Path $iv.InstallPath $relative) -Force
        }
    }.GetNewClosure()
}

function Install-JdbcDriver {
    param(
        [Parameter(Mandatory)][object]$Driver,    # interview selection entry: Key/Kind/ManifestName/ManualPath
        [Parameter(Mandatory)][string]$InstallPath
    )
    $libPath = Join-Path $InstallPath 'lib'
    switch ($Driver.Key) {
        'mariadb' {
            Copy-Item -Path (Join-Path $script:DownloadDir 'mariadb-java-client-2.4.3.jar') -Destination $libPath -Force
        }
        'postgres' {
            Copy-Item -Path (Join-Path $script:DownloadDir 'postgresql-42.2.27.jar') -Destination $libPath -Force
        }
        'mysql' {
            Copy-Item -Path (Join-Path $script:DownloadDir 'mysql-connector-java-8.0.30.jar') -Destination $libPath -Force
        }
        'oracle' {
            # Instant Client extracts to <install>\oracle_instant_client\instantclient_21_6. NATIVE_LIBS
            # points at that exact folder - not 'the first subfolder', which could pick an older client
            # left beside it - and the folder goes on the machine PATH, as Striim's instructions require
            # (without it: 'ocijdbc21.dll: Can't find dependent libraries').
            $agentConf = Join-Path $InstallPath 'conf\agent.conf'
            $oldNative = [string](Get-ConfigProperty -ConfigPath $agentConf -PropertyName 'NATIVE_LIBS')
            $zip = Join-Path $script:DownloadDir $script:OracleInstantClientZip
            $targetDir = Join-Path $InstallPath 'oracle_instant_client'
            Expand-Archive -Path $zip -DestinationPath $targetDir -Force
            $clientDir = Join-Path $targetDir $script:OracleInstantClientDirName
            if (-not (Test-Path -LiteralPath (Join-Path $clientDir 'oci.dll'))) {
                throw "Expected the Instant Client in $clientDir after extracting $($script:OracleInstantClientZip), but oci.dll is not there."
            }
            Set-ConfigFileProperties -ConfigPath $agentConf -Properties ([ordered]@{ 'NATIVE_LIBS' = $clientDir })
            if ($oldNative -and ($oldNative.TrimEnd('\') -ine $clientDir.TrimEnd('\'))) {
                Remove-MachinePathEntry -Entry $oldNative   # a previous client version's PATH entry
            }
            Add-MachinePathEntry -Entry $clientDir
        }
        'nonstop' {
            Copy-Item -Path $Driver.ManualPath -Destination $libPath -Force
        }
        'teradata' {
            Copy-Item -Path (Join-Path $Driver.ManualPath 'terajdbc4.jar') -Destination $libPath -Force
            Copy-Item -Path (Join-Path $Driver.ManualPath 'tdgssconfig.jar') -Destination $libPath -Force
        }
        'vertica' {
            Copy-Item -Path $Driver.ManualPath -Destination $libPath -Force
        }
        default { throw "Unknown JDBC driver key '$($Driver.Key)'." }
    }
}

function Test-JdbcDriverInstalled {
    param(
        [Parameter(Mandatory)][object]$Driver,
        [Parameter(Mandatory)][string]$InstallPath
    )
    $libPath = Join-Path $InstallPath 'lib'
    switch ($Driver.Key) {
        'mariadb'  { return (Test-Path (Join-Path $libPath 'mariadb-java-client-2.4.3.jar')) }
        'postgres' { return (Test-Path (Join-Path $libPath 'postgresql-42.2.27.jar')) }
        'mysql'    { return (Test-Path (Join-Path $libPath 'mysql-connector-java-8.0.30.jar')) }
        'oracle'   {
            # Installed = NATIVE_LIBS names the required client version's folder, that folder holds
            # oci.dll, and it is on the machine PATH. Any other state (missing, an older client, no
            # PATH entry) makes 'Add/refresh JDBC drivers' re-install it rather than report it present.
            return (Test-OracleInstantClientReady -InstallPath $InstallPath)
        }
        'nonstop'  { return (Test-Path (Join-Path $libPath 't4sqlmx.jar')) }
        'teradata' { return (Test-Path (Join-Path $libPath 'terajdbc4.jar')) -and (Test-Path (Join-Path $libPath 'tdgssconfig.jar')) }
        'vertica'  { return @(Get-ChildItem -Path $libPath -Filter 'vertica-jdbc-*.jar' -ErrorAction SilentlyContinue).Count -gt 0 }
        default    { return $false }
    }
}

function Test-OracleInstantClientReady {
    param([Parameter(Mandatory)][string]$InstallPath)
    $native = [string](Get-ConfigProperty -ConfigPath (Join-Path $InstallPath 'conf\agent.conf') -PropertyName 'NATIVE_LIBS')
    if ([string]::IsNullOrWhiteSpace($native)) { return $false }
    if ((Split-Path $native.TrimEnd('\') -Leaf) -ine $script:OracleInstantClientDirName) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $native 'oci.dll'))) { return $false }
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    return ((Update-PathValue -CurrentPath $machine -NewEntry $native) -eq $machine)
}

function Get-JdbcDriverSteps {
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $steps = New-Object System.Collections.ArrayList
    foreach ($driver in @($iv.Drivers)) {
        $d = $driver
        [void]$steps.Add((New-InstallStep -Name "Install JDBC driver: $($d.Label)" -Test {
            Test-JdbcDriverInstalled -Driver $d -InstallPath $iv.InstallPath
        }.GetNewClosure() -Action {
            Install-JdbcDriver -Driver $d -InstallPath $iv.InstallPath
        }.GetNewClosure()))
    }
    return @($steps)
}

function Get-PatchSteps {
    # Generic version-gated "replace jar in lib\" step type. The manifest carries no Patch
    # entries today (4.2.0.20 fixes were dropped with 4.x), but 5.x field patches will happen
    # again and must not repeat the OG's manifest-without-application gap.
    param(
        [Parameter(Mandatory)][string]$TargetVersion,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][string]$LibPath,
        [object[]]$ManifestEntries = $script:AllDownloads
    )
    $patches = Get-ManifestFiles -NodeType $NodeType -TargetVersion $TargetVersion -Categories @('Patch') -ManifestEntries $ManifestEntries
    $steps = New-Object System.Collections.ArrayList
    $downloadDir = $script:DownloadDir   # $script: is unreachable inside GetNewClosure blocks
    foreach ($patch in $patches) {
        $p = $patch
        [void]$steps.Add((New-InstallStep -Name "Apply patch: $($p.Name) -> $($p.TargetFile)" -Test {
            $target = Join-Path $LibPath $p.TargetFile
            $source = Join-Path $downloadDir $p.Name
            (Test-Path $target) -and (Test-Path $source) -and
                ((Get-FileHash $target -Algorithm SHA256).Hash -eq (Get-FileHash $source -Algorithm SHA256).Hash)
        }.GetNewClosure() -Action {
            $source = Join-Path $downloadDir $p.Name
            if (-not (Test-Path $source)) {
                if (-not (Get-RemoteFile -Uri $p.Url -OutFile $source -Sha256 $p.Sha256)) { throw "Failed to download patch $($p.Name)." }
            }
            Copy-Item -Path $source -Destination (Join-Path $LibPath $p.TargetFile) -Force
        }.GetNewClosure()))
    }
    return @($steps)
}

function New-ScriptCopyStep {
    # OG behavior: the script copies itself into the install dir so future maintenance runs work from there.
    param([Parameter(Mandatory)][object]$Plan)
    $sourcePath = $script:ScriptPath   # $script: is unreachable inside GetNewClosure blocks
    $target = Join-Path $Plan.Interview.InstallPath (Split-Path $sourcePath -Leaf)
    return New-InstallStep -Name 'Copy installer script into the install directory' -Test {
        (Test-Path $target) -and ((Get-Item $target).Length -eq (Get-Item $sourcePath).Length)
    }.GetNewClosure() -Action {
        Copy-Item -Path $sourcePath -Destination $target -Force
    }.GetNewClosure()
}

function Get-InstallSteps {
    # The full install step list in execution order. The engine's Tests make this idempotent:
    # present things report "already present" instead of redoing work.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $steps = New-Object System.Collections.ArrayList
    [void]$steps.Add((New-DownloadBatchStep -Plan $Plan))
    [void]$steps.Add((New-Java17Step -Plan $Plan))
    [void]$steps.Add((New-VcRedistStep))
    [void]$steps.Add((New-OleDbStep))
    [void]$steps.Add((New-ExtractStep -Plan $Plan))
    [void]$steps.Add((New-ScriptCopyStep -Plan $Plan))
    if ($iv.IntegratedSecurity) { [void]$steps.Add((New-AuthDllStep -Plan $Plan)) }
    [void]$steps.Add((New-PathStep -Plan $Plan))
    if (Test-JoinCluster -Interview $iv) {
        # Joining an existing cluster: the cluster's own keystore and startUp.properties replace the
        # config + keystore generation of a first server. No sksConfig, no repository setup.
        [void]$steps.Add((New-JoinCopyStep -Plan $Plan))
        [void]$steps.Add((New-JoinConfigStep -Plan $Plan))
        foreach ($s in (Get-PatchSteps -TargetVersion $iv.Version -NodeType $iv.NodeType -LibPath (Join-Path $iv.InstallPath 'lib'))) { [void]$steps.Add($s) }
        if ($iv.InstallService) {
            [void]$steps.Add((New-ServiceStep -Plan $Plan))
            [void]$steps.Add((New-WrapperSyncStep -Plan $Plan))
        }
        return @($steps)
    }
    [void]$steps.Add((New-ConfigStep -Plan $Plan))
    # Restore before the keystore step: it brings back the keystore pair (but not agent.conf), which
    # makes that step's Test pass so generation is correctly skipped for a restored agent.
    if ($iv.RestoreFrom) { [void]$steps.Add((New-RestoreBackupStep -Plan $Plan)) }
    # Keystore AFTER config, and after restore. aksConfig -> GenerateAgentConfig reads
    # servernode.address out of agent.conf to build its validation URL, so the address must already
    # be written (an empty value falls back to https://localhost:9081 and is refused). It also does
    # not split the value on commas, so Invoke-KeystoreConfig temporarily reduces a multi-server
    # list to its first entry for the duration of the call. Both constraints verified on a
    # two-node cluster.
    [void]$steps.Add((New-KeystoreStep -Plan $Plan))
    # 5.4.2+ Agent upgrade: convert the restored JKS keystore to PKCS12 before the service starts.
    if ([bool](Get-OptionalProperty $iv 'MigrateKeystore')) { [void]$steps.Add((New-AgentKeystoreMigrationStep -Plan $Plan)) }
    foreach ($s in (Get-JdbcDriverSteps -Plan $Plan)) { [void]$steps.Add($s) }
    foreach ($s in (Get-PatchSteps -TargetVersion $iv.Version -NodeType $iv.NodeType -LibPath (Join-Path $iv.InstallPath 'lib'))) { [void]$steps.Add($s) }
    if ($iv.InstallService) {
        [void]$steps.Add((New-ServiceStep -Plan $Plan))
        # Must follow registration: the service step is what creates wrapper.conf, so this is the
        # first point at which the JVM args can be synced with agent.conf.
        [void]$steps.Add((New-WrapperSyncStep -Plan $Plan))
        # Upgrade / clean reinstall: the old wrapper.conf was backed up before the clean.
        if ($Plan.PSObject.Properties['Backup'] -and $Plan.Backup -and $Plan.Backup.DoBackup) {
            [void]$steps.Add((New-WrapperCarryForwardStep -Plan $Plan))
        }
        if (Test-ExternalMdr -Interview $iv) { [void]$steps.Add((New-DisableDerbyStep -Plan $Plan)) }
    }
    return @($steps)
}

function Get-WrapperAdditionalArgs {
    # Live 'wrapper.java.additional.<N> = <arg>' lines of a yajsw wrapper.conf, in file order.
    # '.N.stripquotes'-style sub-keys and commented lines are not JVM options and are skipped.
    param([Parameter(Mandatory)][string]$Path)
    $out = New-Object System.Collections.ArrayList
    foreach ($line in @(Get-Content -LiteralPath $Path)) {
        if ($line.TrimStart().StartsWith('#')) { continue }
        if ($line -match '^\s*wrapper\.java\.additional\.(?<n>\d+)\s*=\s*(?<arg>.*?)\s*$' -and $Matches['arg']) {
            [void]$out.Add([pscustomobject]@{ Index = [int]$Matches['n']; Arg = $Matches['arg'] })
        }
    }
    return @($out)
}

function Get-JvmOptionKey {
    # Identity of a JVM option, for matching old against new regardless of value:
    #   -Dname=value -> -Dname     -XX:+Flag / -XX:Name=v -> -XX:Name     -Xmx4g -> -Xmx (also -Xms -Xss -Xmn)
    # Anything else (--add-opens=..., -javaagent:..., repeatable options) is matched on the whole arg.
    param([Parameter(Mandatory)][string]$Arg)
    $a = $Arg.Trim().Trim('"')
    if ($a -match '^-D([^=\s]+)') { return "-D$($Matches[1])" }
    if ($a -match '^-XX:[+-]?([A-Za-z0-9_]+)') { return "-XX:$($Matches[1])" }
    if ($a -match '^(-Xmx|-Xms|-Xss|-Xmn)') { return $Matches[1] }
    return $a
}

$script:WrapperCarryMarker = '# Install-Striim.ps1: JVM options carried forward from '

function Get-WrapperCarryForward {
    # What to copy from the previous version's wrapper.conf (in the backup) into the new one.
    #   ToAdd  - options the new file does not have at all: copied verbatim
    #   Differ - options the new version also sets, to a different value: the NEW value is kept, since
    #            it may be a deliberate change in the new release; listed so the user can decide
    # Heap and the cluster settings are excluded: Update-WrapperConfFromInterview owns them (from
    # agent.conf / startUp.properties), and the interview always wins.
    param(
        [Parameter(Mandatory)][string]$BackupDir,
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $result = [pscustomobject]@{ OldPath = $null; NewPath = $null; ToAdd = @(); Differ = @(); Done = $false }
    $old = Join-Path $BackupDir $script:WrapperConfRelPaths[$NodeType]
    if (-not (Test-Path -LiteralPath $old)) {
        $old = Get-ChildItem -LiteralPath $BackupDir -Recurse -Filter 'wrapper.conf' -File -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    $new = Resolve-WrapperConfPath -InstallPath $InstallPath -NodeType $NodeType
    if (-not $old -or -not $new) { return $result }
    $result.OldPath = $old; $result.NewPath = $new
    $result.Done = [bool](Select-String -LiteralPath $new -SimpleMatch $script:WrapperCarryMarker -Quiet)
    $owned = @('-Xmx', '-Xms', '-Dstriim.cluster.clusterName', '-Dstriim.node.servernode.address')
    $newByKey = @{}
    foreach ($e in (Get-WrapperAdditionalArgs -Path $new)) {
        $k = Get-JvmOptionKey -Arg $e.Arg
        if (-not $newByKey.ContainsKey($k)) { $newByKey[$k] = $e.Arg }
    }
    $add = New-Object System.Collections.ArrayList
    $differ = New-Object System.Collections.ArrayList
    foreach ($e in (Get-WrapperAdditionalArgs -Path $old)) {
        $k = Get-JvmOptionKey -Arg $e.Arg
        if ($owned -contains $k) { continue }
        if ($newByKey.ContainsKey($k)) {
            if ($newByKey[$k].Trim() -ne $e.Arg.Trim() -and -not $differ.Contains($k)) { [void]$differ.Add($k) }
        } elseif (-not $add.Contains($e.Arg)) {
            [void]$add.Add($e.Arg)
        }
    }
    $result.ToAdd = @($add); $result.Differ = @($differ)
    return $result
}

function Add-WrapperAdditionalArgs {
    # Append JVM options as new wrapper.java.additional.<N> lines (N continuing after the highest
    # index in use), plus a marker comment, before any 'include =' line. Same encoding as
    # Set-WrapperProperty: UTF-8 without BOM, CRLF.
    param(
        [Parameter(Mandatory)][string]$Path,
        [AllowEmptyCollection()][string[]]$JvmArgs = @(),
        [Parameter(Mandatory)][string]$Marker
    )
    $lines = @(Get-Content -LiteralPath $Path)
    $max = 0
    foreach ($e in (Get-WrapperAdditionalArgs -Path $Path)) { if ($e.Index -gt $max) { $max = $e.Index } }
    $newLines = @($Marker)
    foreach ($a in $JvmArgs) { $max++; $newLines += "wrapper.java.additional.$max = $a" }
    $includeIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*include\s*=') { $includeIdx = $i; break } }
    if ($includeIdx -gt 0) {
        $lines = @($lines[0..($includeIdx - 1)]) + $newLines + @($lines[$includeIdx..($lines.Count - 1)])
    } elseif ($includeIdx -eq 0) {
        $lines = $newLines + @($lines)
    } else {
        $lines = @($lines) + $newLines
    }
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
}

function New-WrapperCarryForwardStep {
    # Runs after the new service is registered and wrapper.conf synced. Only option NAMES are logged,
    # never values - a JVM option can carry a password (-Djavax.net.ssl.keyStorePassword=...).
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $backupDir = [string]$Plan.Backup.BackupDir
    $marker = $script:WrapperCarryMarker + $backupDir
    return New-InstallStep -Name 'Carry custom JVM options from the previous wrapper.conf' -Test {
        $r = Get-WrapperCarryForward -BackupDir $backupDir -InstallPath $iv.InstallPath -NodeType $iv.NodeType
        (-not $r.OldPath) -or (-not $r.NewPath) -or $r.Done
    }.GetNewClosure() -Action {
        $r = Get-WrapperCarryForward -BackupDir $backupDir -InstallPath $iv.InstallPath -NodeType $iv.NodeType
        if (-not $r.OldPath -or -not $r.NewPath) { return }
        Add-WrapperAdditionalArgs -Path $r.NewPath -JvmArgs $r.ToAdd -Marker $marker
        if ($r.ToAdd.Count -gt 0) {
            $names = @($r.ToAdd | ForEach-Object { Get-JvmOptionKey -Arg $_ }) -join ', '
            Write-Log -Level Info -Message "Copied $($r.ToAdd.Count) custom JVM option(s) into the new wrapper.conf: $names"
        } else {
            Write-Log -Level Info -Message 'No custom JVM options in the previous wrapper.conf to carry forward.'
        }
        if ($r.Differ.Count -gt 0) {
            Write-Log -Level Warn -Message ("The new version sets these JVM options to a different value than before; the NEW value was kept: {0}. Previous file: {1}" -f ($r.Differ -join ', '), $r.OldPath)
        }
    }.GetNewClosure()
}

function New-JoinCopyStep {
    # Copy the cluster's keystore pair and startUp.properties (staged at interview time) into conf\,
    # then delete the staged copies - sksKey.pwd unlocks the cluster keystore and should not linger.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType 'N'
    $staging = [string]$iv.JoinStagingDir
    $confDir = Join-Path $iv.InstallPath 'conf'
    return New-InstallStep -Name "Copy the cluster's keystore and startUp.properties into conf\" -Critical -Test {
        $configPath = Join-Path $iv.InstallPath $artifacts.ConfigFile
        ($null -ne (Get-ExistingKeystorePath -InstallPath $iv.InstallPath -NodeType 'N')) -and
            (Test-Path (Join-Path $iv.InstallPath $artifacts.PwdFile)) -and
            ([string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'WAClusterName') -eq [string]$iv.ClusterName)
    }.GetNewClosure() -Action {
        if (-not (Test-Path -LiteralPath $staging)) {
            throw "The copied cluster files are no longer at $staging. Re-run the installer and point it at the first server's conf folder again."
        }
        foreach ($f in @(Get-ChildItem -LiteralPath $staging -File)) {
            Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $confDir $f.Name) -Force
        }
        Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    }.GetNewClosure()
}

function Get-JoinConfigProperties {
    # startUp.properties values that differ on this server from the copied file.
    param([Parameter(Mandatory)][object]$Interview)
    $props = [ordered]@{}
    if ((Get-OptionalProperty $Interview 'SetInterfaces') -and $Interview.NodeAddress) { $props['Interfaces'] = [string]$Interview.NodeAddress }
    if ((Get-OptionalProperty $Interview 'IsTcpIpCluster') -and $Interview.ServerNodeAddress) { $props['ServerNodeAddress'] = [string]$Interview.ServerNodeAddress }
    if (-not [string]::IsNullOrWhiteSpace([string]$Interview.MemMax)) { $props['MEM_MAX'] = [string]$Interview.MemMax }
    return $props
}

function New-JoinConfigStep {
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $configPath = Join-Path $iv.InstallPath (Get-ProfileArtifacts -NodeType 'N').ConfigFile
    return New-InstallStep -Name 'Set this server''s address and memory in startUp.properties' -Test {
        $props = Get-JoinConfigProperties -Interview $iv
        @($props.Keys | Where-Object { [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName $_) -ne [string]$props[$_] }).Count -eq 0
    }.GetNewClosure() -Action {
        $props = Get-JoinConfigProperties -Interview $iv
        if ($props.Count -gt 0) { Set-ConfigFileProperties -ConfigPath $configPath -Properties $props }
    }.GetNewClosure()
}

function New-DisableDerbyStep {
    # With the repository on Oracle/PostgreSQL the bundled Derby is unused. setupWindowsService.ps1
    # still registers it and makes 'Striim' depend on it, so it would start with every Striim start.
    # Striim's docs say to disable it; here: drop the dependency, stop it, set it to Disabled. The
    # registration is kept (uninstall removes it), so switching back to Derby is a re-enable.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    return New-InstallStep -Name 'Disable the bundled Derby service (repository is external)' -Test {
        $derby = @(Get-OwnedCompanionServices -InstallPath $iv.InstallPath -NodeType $iv.NodeType)
        if ($derby.Count -eq 0) { return $true }
        $main = Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue
        $deps = if ($main) { @($main.ServicesDependedOn | ForEach-Object { $_.Name }) } else { @() }
        @($derby | Where-Object { $_.StartMode -ne 'Disabled' -or $deps -contains $_.Name }).Count -eq 0
    }.GetNewClosure() -Action {
        $main = Get-StriimServiceCim -ServiceName $artifacts.ServiceName
        if ($main) {
            & sc.exe config "$($main.Name)" depend= / | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "sc.exe could not remove the Derby dependency from '$($main.Name)' (exit $LASTEXITCODE)." }
        }
        foreach ($d in @(Get-OwnedCompanionServices -InstallPath $iv.InstallPath -NodeType $iv.NodeType)) {
            if ($d.State -ne 'Stopped') { Stop-Service -Name $d.Name -Force -ErrorAction SilentlyContinue }
            Set-Service -Name $d.Name -StartupType Disabled
        }
    }.GetNewClosure()
}
#endregion ExecuteSteps

#region Verify
function Get-VerifySteps {
    # Every requirement as a Test-only step (spec 2.6); also reachable via maintenance [1].
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $steps = New-Object System.Collections.ArrayList
    if ($iv.InstallService) {
        # Bare Get-Service is not enough: a clean reinstall deletes yajsw's wrapper directory while
        # leaving the SCM registration intact, so this reported PASS on an install whose service
        # could never start. Check the wrapper is on disk too.
        [void]$steps.Add((New-InstallStep -Name "Windows service '$($artifacts.ServiceName)' registered and wrapper present" -Test {
            if ($null -eq (Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue)) { return $false }
            $null -ne (Resolve-WrapperConfPath -InstallPath $iv.InstallPath -NodeType $iv.NodeType)
        }.GetNewClosure()))
    }
    [void]$steps.Add((New-InstallStep -Name 'Java 17 resolvable (PATH and JAVA_HOME)' -Test {
        $findings = Find-JavaInstallations
        $pathOk = @($findings | Where-Object { $_.Source -eq 'PATH' -and $_.Major -eq 17 }).Count -gt 0
        $homeOk = @($findings | Where-Object { $_.Source -eq 'JAVA_HOME' -and $_.Major -eq 17 }).Count -gt 0
        if (-not ($pathOk -and $homeOk)) {
            $pathJava = $findings | Where-Object { $_.Source -eq 'PATH' -and $_.Major -eq 17 } | Select-Object -First 1
            if ($pathJava -and -not $homeOk) {
                # Derive the JDK root from ...\<jdk>\bin\java.exe and hand the user the exact fix.
                $jdkRoot = Split-Path (Split-Path $pathJava.Path -Parent) -Parent
                Write-Log -Level Warn -Message "JAVA_HOME is not set to Java 17 (java 17 is on PATH at $($pathJava.Path)). Run in an elevated PowerShell, then open a NEW window: [Environment]::SetEnvironmentVariable('JAVA_HOME', '$jdkRoot', 'Machine')"
            } elseif (-not $pathOk -and $homeOk) {
                Write-Log -Level Warn -Message "JAVA_HOME points at Java 17 but 'java' on PATH does not resolve to it. Put %JAVA_HOME%\bin first in the machine PATH, then open a NEW PowerShell window."
            } else {
                Write-Log -Level Warn -Message "Java 17 was not found on PATH or JAVA_HOME. Install the Microsoft Build of OpenJDK 17, then re-run Verify."
            }
        }
        $pathOk -and $homeOk
    }))
    if ($iv.IntegratedSecurity) {
        [void]$steps.Add((New-InstallStep -Name 'sqljdbc_auth.dll in System32' -Test {
            Test-Path 'C:\Windows\System32\sqljdbc_auth.dll'
        }))
    }
    [void]$steps.Add((New-InstallStep -Name "Required config props non-empty in $($artifacts.ConfigFile)" -Test {
        Test-AgentConfigWritten -Plan $Plan
    }.GetNewClosure()))
    if ($iv.NodeType -eq 'A') {
        # Agent only: a freshly installed Node is not started yet, so its own port always fails here.
        [void]$steps.Add((New-InstallStep -Name "Cluster auth port $($iv.AuthPort) reachable" -Test {
            Test-ClusterReachability -ServerAddress $iv.ServerAddress -Port $iv.AuthPort
        }.GetNewClosure()))
    }
    if (Test-ExternalMdr -Interview $iv) {
        $mdrEndpoint = Get-MdrEndpoint -MdrType $iv.MdrType -Location $iv.MdrLocation
        if ($mdrEndpoint) {
            [void]$steps.Add((New-InstallStep -Name "Metadata repository port $($mdrEndpoint.Port) on $($mdrEndpoint.Hosts) reachable" -Test {
                Test-ClusterReachability -ServerAddress $mdrEndpoint.Hosts -Port $mdrEndpoint.Port
            }.GetNewClosure()))
        }
    }
    if ($iv.NodeType -eq 'A' -and (Get-ConfigProperty -ConfigPath (Join-Path $iv.InstallPath 'conf\agent.conf') -PropertyName 'NATIVE_LIBS')) {
        # OJet agents: after an upgrade this is the check that shows the Instant Client survived.
        [void]$steps.Add((New-InstallStep -Name "Oracle Instant Client $($script:OracleInstantClientDirName) (NATIVE_LIBS) present and on PATH" -Test {
            Test-OracleInstantClientReady -InstallPath $iv.InstallPath
        }.GetNewClosure()))
    }
    [void]$steps.Add((New-InstallStep -Name 'Install drive has >= 10% free disk' -Test {
        $letter = $iv.InstallPath.Substring(0, 1).ToUpper()
        $drive = Get-DriveTable | Where-Object { $_.Drive -ieq "${letter}:" } | Select-Object -First 1
        $null -ne $drive -and $drive.PercentFree -ge 10
    }.GetNewClosure()))
    # The service cannot start without these, so a run that deferred keystore generation must not
    # report an unqualified all-clear. But a deliberate deferral is not a failure either - the
    # summary carries an ACTION REQUIRED block for it - so only assert this when the run was
    # supposed to create them.
    if (-not $script:KeystoreDeferred) {
        [void]$steps.Add((New-InstallStep -Name 'Keystore present (aks/sks .jks and .pwd)' -Test {
            Test-KeystoreFilesExist -Plan $Plan
        }.GetNewClosure()))
    }
    if (Test-AgentPkcs12KeystoreRequired -NodeType $iv.NodeType -Version $iv.Version) {
        # 5.4.2+: a JKS-only agent keystore means migrateAgentKeystore.bat was skipped or failed.
        [void]$steps.Add((New-InstallStep -Name 'Agent keystore is PKCS12 (conf\aks.p12, required for 5.4.2+)' -Test {
            -not (Test-AgentKeystoreIsJksOnly -InstallPath $iv.InstallPath)
        }.GetNewClosure()))
    }
    return @($steps)
}

function Show-SummaryCard {
    param(
        [Parameter(Mandatory)][object[]]$Results,
        [object[]]$VerifyResults = @()
    )
    Write-Host ("`n" + ('=' * 74)) -ForegroundColor Cyan
    Write-Host ' INSTALL SUMMARY' -ForegroundColor White
    Write-Host ('=' * 74) -ForegroundColor Cyan
    foreach ($r in $Results) {
        $tag, $color = switch ($r.Status) {
            'Fixed'          { '[DONE]', 'Green' }
            'AlreadyPresent' { '[OK]  ', 'Green' }
            'Passed'         { '[PASS]', 'Green' }
            'Skipped'        { '[SKIP]', 'Yellow' }
            'Deferred'       { '[TODO]', 'Yellow' }
            default          { '[FAIL]', 'Red' }
        }
        Write-Host (' {0} {1}' -f $tag, $r.Name) -ForegroundColor $color
    }
    if (@($VerifyResults).Count -gt 0) {
        Write-Host "`n Verification:" -ForegroundColor Cyan
        foreach ($r in $VerifyResults) {
            $tag = if ($r.Status -eq 'Passed') { '[PASS]' } else { '[FAIL]' }
            $color = if ($r.Status -eq 'Passed') { 'Green' } else { 'Red' }
            Write-Host (' {0} {1}' -f $tag, $r.Name) -ForegroundColor $color
        }
    }
    if ($script:WarningsCollected.Count -gt 0) {
        Write-Host "`n Warnings:" -ForegroundColor Yellow
        foreach ($w in @($script:WarningsCollected | Select-Object -Unique)) { Write-Host "  - $w" -ForegroundColor Yellow }
    }
    if ($script:TranscriptPath) {
        Write-Host "`n Transcript (send this file to Striim support if anything failed):" -ForegroundColor Cyan
        Write-Host "  $script:TranscriptPath"
    }
}

function Show-NextSteps {
    param([Parameter(Mandatory)][object]$Plan)
    $artifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    Write-Host "`n Next steps:" -ForegroundColor Cyan
    # Key off the filesystem, not the deferral flag: the keystore is equally absent when the step
    # was DEFERRED (no passwords given) and when it FAILED and was skipped. The latter used to print
    # no instructions at all and then told the user to start a service that cannot start.
    $ksArtifacts = Get-ProfileArtifacts -NodeType $Plan.Interview.NodeType
    $ksMissing = -not (Test-KeystoreFilesExist -Plan $Plan)
    if ($ksMissing) {
        $ksBat = Join-Path $Plan.Interview.InstallPath $ksArtifacts.KeystoreScript
        Write-Host ''
        Write-Host '  ACTION REQUIRED - the keystore has not been generated yet.' -ForegroundColor Yellow
        if ($script:KeystoreDeferred) {
            Write-Host ("  Reason: {0}." -f (Get-KeystoreDeferralReason -Interview $Plan.Interview))
        } else {
            Write-Host '  The keystore step did not complete.'
        }
        Write-Host '  Everything else in this run finished - generate the keystore and you are done.'
        Write-Host ''
        Write-Host '  Run this now, from an elevated prompt:' -ForegroundColor Yellow
        Write-Host ("    cd `"{0}`"" -f $Plan.Interview.InstallPath)
        Write-Host ("    `"{0}`"" -f $ksBat)
        Write-Host ''
        $pwList = if ($Plan.Interview.NodeType -eq 'N') { "the keystore password, the cluster 'sys' and 'admin' passwords, and the metadata repository (MDR) type - Derby, Oracle or Postgres - and its password" } else { "the keystore password and the cluster 'sys' password" }
        Write-Host ("  It will prompt for {0}, then" -f $pwList)
        Write-Host ("  create {0} and {1}." -f $ksArtifacts.JksFile, $ksArtifacts.PwdFile)
        Write-Host ("  The service will not start until those files exist.") -ForegroundColor Yellow
        if ($Plan.Interview.ServerAddress -and $Plan.Interview.ServerAddress -match ',') {
            $firstAddr = ($Plan.Interview.ServerAddress -split ',')[0].Trim()
            Write-Host ''
            Write-Host '  NOTE - your cluster has more than one server address.' -ForegroundColor Yellow
            Write-Host '  This script reads servernode.address from agent.conf and does not split on'
            Write-Host '  commas, so it will fail with UnknownHostException. Before running it, set'
            Write-Host ("  that property to a single address in {0}\conf\agent.conf:" -f $Plan.Interview.InstallPath)
            Write-Host ("    striim.node.servernode.address={0}" -f $firstAddr)
            Write-Host ("  then restore the full list afterwards:")
            Write-Host ("    striim.node.servernode.address={0}" -f $Plan.Interview.ServerAddress)
        }
        Write-Host ''
    }
    if ($ksMissing) {
        Write-Host ("  Start the service:   BLOCKED until the keystore exists - run {0} first" -f (Split-Path $artifacts.KeystoreScript -Leaf)) -ForegroundColor Yellow
    } else {
        Write-Host ("  Start the service:   Start-Service '{0}'" -f $artifacts.ServiceName)
    }
    $ivp = $Plan.Interview
    if (Test-JoinCluster -Interview $ivp) {
        Write-Host ''
        Write-Host ("  JOINING CLUSTER '{0}' - finish on the EXISTING servers:" -f $ivp.ClusterName) -ForegroundColor Yellow
        $stepNo = 1
        if ($ivp.IsTcpIpCluster) {
            Write-Host ("  {0}. On EVERY existing server, set this line in striim\conf\startUp.properties and restart Striim" -f $stepNo); $stepNo++
            Write-Host '     (it must be identical on all servers):'
            Write-Host ("       ServerNodeAddress={0}" -f $ivp.ServerNodeAddress)
        }
        Write-Host ("  {0}. Open TCP 5701 between this server and every existing server, in both directions." -f $stepNo); $stepNo++
        Write-Host ("  {0}. Check this server's clock is in sync with the existing servers." -f $stepNo); $stepNo++
        Write-Host ("  {0}. If Striim issued a new LicenceKey for the extra server, update it on every server." -f $stepNo); $stepNo++
        Write-Host ("  {0}. Start this server (below), then confirm it appears on the Monitor page of the cluster's web console." -f $stepNo)
        Write-Host ''
    }
    if ($ivp.NodeType -eq 'N' -and $ivp.PSObject.Properties['MdrType'] -and $ivp.MdrType -in @('Oracle', 'Postgres') -and
        -not (Test-ExternalMdr -Interview $ivp)) {
        $t = $ivp.MdrType
        Write-Host ''
        Write-Host ("  ACTION REQUIRED - {0} repository details were skipped; the Node is still set up for Derby." -f $t) -ForegroundColor Yellow
        Write-Host ("  1. Run DefineMetadataRepos{0}.sql and DefineMeteringRepos{0}.sql from {1}\conf on the database." -f $t, $ivp.InstallPath)
        Write-Host ("  2. In {0}\conf\startUp.properties set:" -f $ivp.InstallPath)
        Write-Host ("       MetadataDb={0}" -f $t.ToLower())
        Write-Host ("       MetaDataRepositoryLocation={0}" -f $(if ($t -eq 'Postgres') { '<host>:<port>/striimrepo' } else { 'jdbc:oracle:thin:@<host>:<port>/<service name>' }))
        Write-Host '       MetaDataRepositoryDBname=striimrepo'
        Write-Host ("       MetaDataRepositoryUname={0}" -f $(if ($t -eq 'Postgres') { 'striim' } else { 'striimrepo' }))
        Write-Host ("  3. Run sksConfig.bat (above) with MDR type {0} and the repository password." -f $t)
        # Disabling Derby alone would stop Striim starting: setupWindowsService.ps1 makes Striim depend
        # on it. Name the SCM service so the sc.exe line can be pasted as-is.
        $mainSvc = Get-StriimServiceCim -ServiceName $artifacts.ServiceName
        $mainName = if ($mainSvc) { $mainSvc.Name } else { '<Striim service name>' }
        Write-Host "  4. Optional - the bundled Derby is then unused. Remove Striim's dependency on it first, then disable it:"
        Write-Host ("       sc.exe config `"{0}`" depend= /" -f $mainName)
        Write-Host "       Set-Service Derby -StartupType Disabled"
        Write-Host ''
    }
    if (Test-ExternalMdr -Interview $Plan.Interview) {
        $t = $Plan.Interview.MdrType
        Write-Host ''
        Write-Host ("  BEFORE FIRST START - the {0} repository tables must exist." -f $t) -ForegroundColor Yellow
        Write-Host ("  If not done yet, run {0}\conf\DefineMetadataRepos{1}.sql and DefineMeteringRepos{1}.sql" -f $Plan.Interview.InstallPath, $t)
        Write-Host ("  on {0} as user '{1}'. The Node cannot start without them." -f $Plan.Interview.MdrLocation, $Plan.Interview.MdrUser)
        Write-Host ''
    }
    Write-Host ("  Stop the service:    Stop-Service '{0}'" -f $artifacts.ServiceName)
    if ($Plan.Interview.NodeType -eq 'N') {
        Write-Host ("  Server logs:         {0}\logs\" -f $Plan.Interview.InstallPath)
        Write-Host '  Web console:         http://localhost:9080 (https://localhost:9081 with HTTPS) - log in as admin.'
    } else {
        Write-Host ("  Agent logs:          {0}\logs\" -f $Plan.Interview.InstallPath)
        Write-Host ("  In the Striim console: once started, the agent appears under Monitor > Agents for cluster '{0}'." -f $Plan.Interview.ClusterName)
    }
    if ($script:TranscriptPath) { Write-Host ("  Install transcript:  {0}" -f $script:TranscriptPath) }
}
#endregion Verify

#region SettingsProfile
# wrapper.conf (the yajsw Windows-service JVM-arg file) silently overrides agent.conf at JVM start.
# This region gives a unified read/write view over both files so the wizard can keep them in lockstep.

# EXPECTED locations, not verified at runtime - treated as a fast-path hint only.
# Resolve-WrapperConfPath falls back to a -Recurse search if the hint misses. The Node hint matters:
# the setup script leaves the original yajsw\ beside its yajsw_server\ and yajsw_derby\ copies.
# Verify on a real install: Get-ChildItem -Path <InstallPath> -Recurse -Filter wrapper.conf | % FullName
$script:WrapperConfRelPaths = @{
    A = 'conf\windowsAgent\yajsw_agent\conf\wrapper.conf'   # VERIFIED (Agent)
    N = 'conf\windowsService\yajsw_server\conf\wrapper.conf' # VERIFIED (Node, 5.4.4.0 install log: setup copies yajsw -> yajsw_server + yajsw_derby)
}

# One row per setting that lives in BOTH files. Kind drives parse/emit:
#   Flag  - value is glued to the flag (-Xmx4096m): read = strip Flag; write = Flag + value.
#   DProp - -D<key>=<value>: read = text after first '='; write = -D<key>=<value>.
# deploymentGroups is intentionally excluded (agent.conf 'Agents' vs wrapper 'agent' is by design).
$script:WrapperPropertyMap = @(
    [pscustomobject]@{ Key = 'MEM_MAX';       Label = 'Max heap (MEM_MAX)';     AgentProp = 'MEM_MAX';                        Match = '^-Xmx';                                 Kind = 'Flag';  Flag = '-Xmx' }
    [pscustomobject]@{ Key = 'MEM_MIN';       Label = 'Min heap (MEM_MIN)';     AgentProp = 'MEM_MIN';                        Match = '^-Xms';                                 Kind = 'Flag';  Flag = '-Xms' }
    [pscustomobject]@{ Key = 'ClusterName';   Label = 'Cluster name';           AgentProp = 'striim.cluster.clusterName';     Match = '^-Dstriim\.cluster\.clusterName=';      Kind = 'DProp'; DKey = 'striim.cluster.clusterName' }
    [pscustomobject]@{ Key = 'ServerAddress'; Label = 'Server address';         AgentProp = 'striim.node.servernode.address'; Match = '^-Dstriim\.node\.servernode\.address='; Kind = 'DProp'; DKey = 'striim.node.servernode.address' }
)

function Resolve-WrapperConfPath {
    # Discovery order (design "Discovery order at runtime"): hint -> -Recurse search of the profile's
    # ServiceConfigDir (mirrors Uninstall-StriimWindowsService) -> prefer the file naming the service,
    # then shallowest. Returns $null when no wrapper.conf exists (the no-service-wrapper case).
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $hint = Join-Path $InstallPath $script:WrapperConfRelPaths[$NodeType]
    if (Test-Path $hint) { return $hint }
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $serviceConfigDir = Join-Path $InstallPath $artifacts.ServiceConfigDir
    if (-not (Test-Path $serviceConfigDir)) { return $null }
    $hits = @(Get-ChildItem -Path $serviceConfigDir -Recurse -Filter 'wrapper.conf' -File -ErrorAction SilentlyContinue)
    if ($hits.Count -eq 0) { return $null }
    if ($hits.Count -eq 1) { return $hits[0].FullName }
    $named = @($hits | Where-Object {
        Select-String -Path $_.FullName -Pattern '^\s*wrapper\.ntservice\.name\s*=' -Quiet -ErrorAction SilentlyContinue
    })
    $pool = if ($named.Count -gt 0) { $named } else { $hits }
    return ($pool | Sort-Object { ($_.FullName -split '[\\/]').Count } | Select-Object -First 1).FullName
}

function Get-WrapperProperty {
    # Returns: $null  = wrapper.conf absent OR the arg line is absent (no conflict).
    #          ''     = arg present but blank (a blank -D arg DOES clobber agent.conf -> conflict).
    #          string = the extracted value.
    # SENTINEL DISCIPLINE: $null and '' are different. Never test with IsNullOrEmpty/IsNullOrWhiteSpace.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][object]$MapEntry
    )
    $path = Resolve-WrapperConfPath -InstallPath $InstallPath -NodeType $NodeType
    if (-not $path) { return $null }
    $argValue = $null
    foreach ($raw in Get-Content -Path $path) {
        if ($raw.TrimStart().StartsWith('#')) { continue }
        if ($raw -notmatch '^\s*wrapper\.java\.additional\.\d+\s*=') { continue }
        $arg = ($raw -split '=', 2)[1].Trim()
        if ($arg -match $MapEntry.Match) { $argValue = $arg; break }
    }
    if ($null -eq $argValue) { return $null }
    if ($MapEntry.Kind -eq 'Flag') {
        return ($argValue -replace ('^' + [regex]::Escape($MapEntry.Flag)), '')
    }
    # DProp: everything after the first '=' inside the arg (may be '').
    $eq = $argValue.IndexOf('=')
    if ($eq -lt 0) { return '' }
    return $argValue.Substring($eq + 1)
}

function Set-WrapperProperty {
    # Line-level read-modify-write of the single matched wrapper.java.additional.* arg; every other
    # line is left exactly as-is (preserves backslash escapes/quotes elsewhere, e.g. java.library.path).
    # No-op + one Warn when wrapper.conf is absent. Append (before 'include =') only if the arg is missing.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][object]$MapEntry,
        [Parameter(Mandatory)][AllowEmptyString()][string]$NewValue
    )
    $path = Resolve-WrapperConfPath -InstallPath $InstallPath -NodeType $NodeType
    if (-not $path) {
        Write-Log -Level Warn -Message "wrapper.conf not found under $InstallPath - skipped syncing $($MapEntry.Key) (no Windows service wrapper installed)."
        return
    }
    $newArg = if ($MapEntry.Kind -eq 'Flag') { "$($MapEntry.Flag)$NewValue" } else { "-D$($MapEntry.DKey)=$NewValue" }
    $lines = @(Get-Content -Path $path)
    $found = $false
    $maxIndex = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].TrimStart().StartsWith('#')) { continue }
        if ($lines[$i] -match '^(?<pre>\s*wrapper\.java\.additional\.(?<n>\d+)\s*)(?<sep>=\s*)(?<arg>.*)$') {
            # Capture the groups NOW. $Matches is a single automatic variable and the -match below
            # overwrites it, so reading $Matches['pre'] after that inner match yields $null and the
            # rebuilt line loses its 'wrapper.java.additional.N = ' key entirely - leaving a bare
            # '-Xms256m' that yajsw cannot parse and silently drops.
            $pre = $Matches['pre']
            $sep = $Matches['sep']
            $arg = $Matches['arg']
            $n   = [int]$Matches['n']
            if ($n -gt $maxIndex) { $maxIndex = $n }
            if ($arg.Trim() -match $MapEntry.Match) {
                $lines[$i] = "$pre$sep$newArg"
                $found = $true
                break
            }
        }
    }
    if (-not $found) {
        $newLine = "wrapper.java.additional.$($maxIndex + 1) = $newArg"
        $includeIdx = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*include\s*=') { $includeIdx = $i; break }
        }
        if ($includeIdx -ge 0) {
            $lines = @($lines[0..($includeIdx - 1)]) + $newLine + @($lines[$includeIdx..($lines.Count - 1)])
        } else {
            $lines = @($lines) + $newLine
        }
    }
    # UTF-8 WITHOUT BOM: yajsw/Java read this file and a BOM can break the first directive. WriteAllLines
    # emits CRLF (Environment.NewLine) on Windows, matching the original file's line endings. Cast to
    # [string[]] so the object[] from Get-Content binds to the (string, string[], Encoding) overload.
    [System.IO.File]::WriteAllLines($path, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
}

function ConvertFrom-HeapSize {
    # JVM heap string -> bytes for the MEM_MIN <= MEM_MAX guard. Suffixes k/m/g (case-insensitive);
    # bare number = bytes. $null when unparseable/blank (caller then skips the comparison).
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    $v = $Value.Trim()
    if ([string]::IsNullOrWhiteSpace($v)) { return $null }
    if ($v -match '^(?<n>\d+)(?<u>[kKmMgG]?)$') {
        $n = [int64]$Matches['n']
        switch ($Matches['u'].ToLower()) {
            'k' { return $n * 1KB }
            'm' { return $n * 1MB }
            'g' { return $n * 1GB }
            default { return $n }
        }
    }
    return $null
}

function Read-HeapSizeValue {
    # Collect a JVM heap value and guarantee it carries a unit.
    #
    # The JVM treats a bare number as BYTES, so a user answering '4096' (meaning 4 GB) produces
    # -Xmx4096 = 4 KB, which is below the 256m minimum. The JVM then refuses to start with
    #   Error occurred during initialization of VM
    #   Initial heap size set to a larger value than the maximum heap size
    # and the agent restart-loops. That message never reaches the installer, the service log, or the
    # agent log - it is only visible if you run agent.bat in the foreground - so the value has to be
    # validated here, at the point it is entered.
    #
    # A bare number is almost always intended as megabytes, so offer that rather than just rejecting.
    param(
        [Parameter(Mandatory)][string]$Prompt,
        [AllowEmptyString()][string]$Default = ''
    )
    while ($true) {
        $raw = (Read-PromptWithDefault -Prompt $Prompt -Default $Default).Trim()
        if ([string]::IsNullOrWhiteSpace($raw)) { return '' }   # skipping is valid: agent uses its own default
        if ($raw -match '^\d+[kKmMgG]$') { return $raw }
        if ($raw -match '^\d+$') {
            $suggested = "${raw}m"
            Write-Log -Level Warn -Message "'$raw' has no unit. The JVM reads a bare number as BYTES, so this would set the heap to $raw bytes and the agent would fail to start."
            if (Confirm-UserChoice -Prompt "Use $suggested (megabytes) instead?" -DefaultChoice 'y') { return $suggested }
            continue
        }
        Write-Log -Level Warn -Message "Enter a number with a unit - k, m, or g (for example 2048m) - or press Enter to skip."
    }
}

function Test-HeapOrder {
    # True when MemMin <= MemMax, or when either is blank/unparseable (nothing to enforce - the
    # design says only validate when MEM_MIN was collected and is non-blank).
    param(
        [AllowEmptyString()][string]$MemMin,
        [AllowEmptyString()][string]$MemMax
    )
    $min = ConvertFrom-HeapSize -Value $MemMin
    $max = ConvertFrom-HeapSize -Value $MemMax
    if ($null -eq $min -or $null -eq $max) { return $true }
    return ($min -le $max)
}

function Read-SettingsProfile {
    # Merged agent.conf + wrapper.conf view, one row per mapped setting, with a conflict flag.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $configPath = Join-Path $InstallPath $artifacts.ConfigFile
    # File-absent short-circuit: decide presence ONCE here; do not infer it from Get-WrapperProperty's
    # $null (that same value also means "line not found in an existing file").
    $wrapperPresent = [bool](Resolve-WrapperConfPath -InstallPath $InstallPath -NodeType $NodeType)
    $result = New-Object System.Collections.ArrayList
    foreach ($entry in $script:WrapperPropertyMap) {
        $agentVal = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName $entry.AgentProp)
        $wrapperVal = if ($wrapperPresent) { Get-WrapperProperty -InstallPath $InstallPath -NodeType $NodeType -MapEntry $entry } else { $null }
        $hasConflict = $false
        if ($null -ne $wrapperVal) {
            if ($wrapperVal -eq '') { $hasConflict = $true }                       # blank arg clobbers agent.conf
            elseif ($wrapperVal.Trim() -ne $agentVal.Trim()) { $hasConflict = $true } # differing non-blank value
        }
        [void]$result.Add([pscustomobject]@{
            Key = $entry.Key; Label = $entry.Label
            AgentValue = $agentVal; WrapperValue = $wrapperVal; HasConflict = $hasConflict
        })
    }
    return @($result)
}

function Read-SettingsInterview {
    # Conflict-aware replacement for Read-ClusterSettings in the [3] flow. agent.conf is the bracketed
    # default (Enter accepts, resolving any wrapper conflict on write). wrapper.conf is surfaced only
    # where it conflicts. MEM_MIN is shown only when it conflicts. Preserves the reachability probe.
    param(
        [Parameter(Mandatory)][object]$Install,
        [Parameter(Mandatory)][object]$Defaults
    )
    $byKey = @{}
    foreach ($e in @(Read-SettingsProfile -InstallPath $Install.Path -NodeType $Install.Type)) { $byKey[$e.Key] = $e }
    $showConflict = {
        param($entry)
        if ($entry -and $entry.HasConflict) {
            $av = if ([string]::IsNullOrEmpty($entry.AgentValue)) { '(blank)' } else { $entry.AgentValue }
            $wv = if ($entry.WrapperValue -eq '') { '(blank - will be synced)' } else { $entry.WrapperValue }
            Write-Host ("  agent.conf:   {0}" -f $av)
            Write-Host ("  wrapper.conf: {0}  <- conflict" -f $wv) -ForegroundColor Yellow
        }
    }

    Write-Host "`n--- Connection settings ---" -ForegroundColor Cyan
    & $showConflict $byKey['ClusterName']
    $clusterName = ''
    while ([string]::IsNullOrWhiteSpace($clusterName)) { $clusterName = Read-PromptWithDefault -Prompt 'Cluster name' -Default ([string]$Defaults.ClusterName) }
    & $showConflict $byKey['ServerAddress']
    $serverAddress = ''
    while ([string]::IsNullOrWhiteSpace($serverAddress)) { $serverAddress = Read-PromptWithDefault -Prompt 'Striim server node address (hostname or IP)' -Default ([string]$Defaults.ServerAddress) }
    $defHttps = if (-not $Defaults.HttpsEnabled) { 'n' } else { 'y' }
    $https = Confirm-UserChoice -Prompt 'Is HTTPS enabled on the cluster?' -DefaultChoice $defHttps
    # Transport ports, pre-filled from the current config. This is the path an operator reaches for
    # when the cluster moves behind a load balancer or NodePorts, so it must be changeable here and
    # not only during a reinstall.
    $defHttpPort  = if ($Defaults.PSObject.Properties['HttpPort']  -and $Defaults.HttpPort)  { [string]$Defaults.HttpPort }  else { '9080' }
    $defHttpsPort = if ($Defaults.PSObject.Properties['HttpsPort'] -and $Defaults.HttpsPort) { [string]$Defaults.HttpsPort } else { '9081' }
    $defHazelcast = if ($Defaults.PSObject.Properties['HazelcastPort'] -and $Defaults.HazelcastPort) { [string]$Defaults.HazelcastPort } else { '' }
    $defSmart     = if ($Defaults.PSObject.Properties['SmartRouting'] -and $Defaults.SmartRouting -eq 'false') { 'n' } else { 'y' }
    $httpPort  = Read-PortValue -Prompt 'Cluster HTTP port'  -Default $defHttpPort
    $httpsPort = Read-PortValue -Prompt 'Cluster HTTPS port' -Default $defHttpsPort
    $hazelcastPort = Read-PortValue -Prompt 'Hazelcast port (Enter to leave at the cluster default)' -Default $defHazelcast -AllowEmpty
    $smartRouting = Confirm-UserChoice -Prompt 'Can this host reach every cluster member directly? (answer n behind a load balancer or Kubernetes NodePorts)' -DefaultChoice $defSmart
    $port = if ($https) { [int]$httpsPort } else { [int]$httpPort }

    Write-Host "`n--- JVM / Memory ---" -ForegroundColor Cyan
    & $showConflict $byKey['MEM_MAX']
    # Read-HeapSizeValue, not Read-PromptWithDefault: a bare number is bytes to the JVM, so an
    # unsuffixed value silently produces an agent that cannot start.
    $memMax = Read-HeapSizeValue -Prompt 'Max heap (MEM_MAX)' -Default ([string]$Defaults.MemMax)
    $memMin = [string]$Defaults.MemMin
    $minEntry = $byKey['MEM_MIN']
    if ($minEntry -and $minEntry.HasConflict) {
        & $showConflict $minEntry
        $memMin = Read-HeapSizeValue -Prompt 'Min heap (MEM_MIN)' -Default ([string]$Defaults.MemMin)
    }
    # Cross-field guard - never write a config that crashes the JVM at startup.
    while (-not (Test-HeapOrder -MemMin $memMin -MemMax $memMax)) {
        Write-Log -Level Warn -Message "MEM_MIN ($memMin) must be <= MEM_MAX ($memMax). Re-enter both."
        $memMax = Read-HeapSizeValue -Prompt 'Max heap (MEM_MAX)' -Default ([string]$memMax)
        $memMin = Read-HeapSizeValue -Prompt 'Min heap (MEM_MIN)' -Default ([string]$memMin)
    }

    # Reachability probe - preserved from Read-ClusterSettings (design Section 2 "Reachability probe").
    $reachable = Test-ClusterReachability -ServerAddress $serverAddress.Trim() -Port $port
    if ($reachable) {
        Write-Log -Level Success -Message "Cluster auth port $port on $serverAddress is reachable."
    } else {
        Write-Log -Level Warn -Message "Cannot reach $serverAddress on auth port $port from this host right now. Fix your firewall/VPN - you can continue anyway. (FYI for your network team: the agent also needs inbound TCP 5701 (Hazelcast) and outbound TCP 49152-65535.)"
    }
    return [pscustomobject]@{
        ClusterName = $clusterName.Trim(); ServerAddress = $serverAddress.Trim()
        HttpsEnabled = $https; AuthPort = $port; ClusterReachable = $reachable
        HttpPort = $httpPort; HttpsPort = $httpsPort
        HazelcastPort = $hazelcastPort
        SmartRouting = if ($smartRouting) { 'true' } else { 'false' }
        MemMax = $memMax.Trim(); MemMin = $memMin.Trim()
    }
}
#endregion SettingsProfile

#region Maintenance
function Clear-InstallDirectory {
    # Clean-reinstall clearing ALWAYS preserves downloads\, logs\, and the script files themselves (field lore).
    param([Parameter(Mandatory)][string]$Path)
    # Windows will not delete a directory that is any process's working directory, and the usual
    # holder is the shell the wizard was launched from - the user cd'd into the install before
    # running it. This step is Critical and cannot be skipped, so step out rather than abort.
    if (Test-PathIsInside -Candidate (Get-Location).Path -Parent $Path) {
        $escape = [System.IO.Path]::GetPathRoot($Path)
        Write-Log -Level Info -Message "Current directory is inside $Path; moving to $escape so it can be cleaned."
        Set-Location -LiteralPath $escape
    }
    # oracle_instant_client\ (OJet) is kept too: it doesn't depend on the Striim version, agent.conf's
    # NATIVE_LIBS (carried forward on upgrade) and the machine PATH both point into it, and deleting it
    # left every OJet source on an upgraded agent unable to load its native libraries.
    $preserveDirs = @('downloads', 'logs', 'oracle_instant_client')
    $preserveFiles = @((Split-Path $script:ScriptPath -Leaf), 'msjetchecker.ps1', 'install-plan.json')
    try {
        Get-ChildItem -Path $Path -Force | Where-Object {
            if ($_.PSIsContainer) { $preserveDirs -notcontains $_.Name }
            else { $preserveFiles -notcontains $_.Name }
        } | Remove-Item -Recurse -Force -ErrorAction Stop
    } catch {
        # 'used by another process' on its own gives the user nothing to act on - name the holders.
        $holders = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and (Test-PathIsInside -Candidate $_.Path -Parent $Path) } |
            Select-Object -ExpandProperty Name -Unique)
        $hint = if ($holders.Count -gt 0) {
            "These processes are running from inside the directory: $($holders -join ', '). Stop them (a foreground agent.bat is the usual culprit) and choose Retry."
        } else {
            'Close any shell, editor, or Explorer window open inside the directory and choose Retry.'
        }
        throw "$($_.Exception.Message) $hint"
    }
}

function ConvertTo-InterviewFromInstall {
    # Rebuild an interview skeleton from a detected install so maintenance flows reuse the plan machinery.
    param([Parameter(Mandatory)][object]$Install)
    $artifacts = Get-ProfileArtifacts -NodeType $Install.Type
    $version = $Install.Version
    if ([string]::IsNullOrWhiteSpace([string]$version)) {
        # Conf-only detection (no lib\Platform-*.jar) leaves Version null - the manifest needs a real one.
        Write-Log -Level Warn -Message "Could not detect the installed Striim version under $($Install.Path) (no Platform-*.jar in lib\). Please confirm it."
        $version = Read-StriimVersion -NodeType $Install.Type
    }
    $configPath = Join-Path $Install.Path $artifacts.ConfigFile
    $clusterName = ''; $serverAddress = ''; $httpsEnabled = $true; $nodeLicense = $null
    # Agent-only transport settings; stay empty for Node installs, which take the else branch below.
    $httpPort = ''; $httpsPort = ''; $hazelcastPort = ''; $smartRouting = ''
    if ($Install.Type -eq 'A') {
        $clusterName = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.cluster.clusterName')
        $serverAddress = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.node.servernode.address')
        $httpsEnabled = ((Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.cluster.https.enabled') -ne 'false')
        $httpPort      = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.node.httpPort')
        $httpsPort     = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.node.httpsPort')
        $hazelcastPort = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.node.hazelcast.port')
        $smartRouting  = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'striim.hazelcast.client.smartrouting')
    } else {
        $clusterName = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'WAClusterName')
        # Carry the license over when complete; flows that need it ask when any prop is missing.
        $license = [ordered]@{}
        foreach ($prop in @('CompanyName', 'LicenceKey', 'ProductKey')) {
            $v = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName $prop)
            if (-not [string]::IsNullOrWhiteSpace($v)) { $license[$prop] = $v }
        }
        if ($license.Count -eq 3) { $nodeLicense = $license }
    }
    # Probe the port the agent actually uses. Hardcoding 9080/9081 meant that on a cluster reached
    # through non-default ports this reported success (or failure) against a port nothing was
    # listening on, so it could not catch the very misconfiguration it exists to catch.
    $authPort = if ($httpsEnabled) {
        if ($httpsPort) { [int]$httpsPort } else { 9081 }
    } else {
        if ($httpPort) { [int]$httpPort } else { 9080 }
    }
    $reachable = $false
    if (-not [string]::IsNullOrWhiteSpace($serverAddress)) {
        $reachable = Test-ClusterReachability -ServerAddress $serverAddress -Port $authPort
    }
    return [pscustomobject]@{
        NodeType = $Install.Type
        Version = $version
        InstallPath = $Install.Path
        ClusterName = $clusterName
        ServerAddress = $serverAddress
        HttpsEnabled = $httpsEnabled
        AuthPort = $authPort
        # Carried so Read-SettingsInterview / Read-InstallInterview can pre-fill them, rather than
        # offering 9080/9081 to someone whose cluster listens elsewhere.
        HttpPort = $httpPort
        HttpsPort = $httpsPort
        HazelcastPort = $hazelcastPort
        SmartRouting = $smartRouting
        ClusterReachable = $reachable
        NodeLicense = $nodeLicense
        MemMax = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'MEM_MAX')
        MemMin = [string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'MEM_MIN')
        IntegratedSecurity = (Test-Path 'C:\Windows\System32\sqljdbc_auth.dll')
        # An OJet agent (NATIVE_LIBS set) carries the Oracle Instant Client as a driver, so upgrade and
        # reinstall-from-install keep it correct: the driver step skips a client that is already right
        # (kept through the clean, on PATH) and re-installs one that is missing, outdated or off PATH.
        Drivers = @(if ($Install.Type -eq 'A' -and -not [string]::IsNullOrWhiteSpace([string](Get-ConfigProperty -ConfigPath $configPath -PropertyName 'NATIVE_LIBS'))) {
            $o = $script:JdbcDriverCatalog | Where-Object { $_.Key -eq 'oracle' } | Select-Object -First 1
            @([pscustomobject]@{ Key = $o.Key; Label = $o.Label; Kind = $o.Kind; ManifestName = $o.ManifestName; ManualPath = $null })
        } else { @() })
        InstallService = ($Install.ServiceState -ne 'not registered')
        KeystorePassword = $null
        SysPassword = $null
        AdminPassword = $null
        MdrType = $null
        MdrPassword = $null
        MdrLocation = $null
        MdrDbName = $null
        MdrUser = $null
        RestoreFrom = $null
        RestoreKeystore = $false
        JoinCluster = $false
        # A Node whose Striim service is registered but has no Derby of its own was added to a cluster
        # with -noderby: keep it that way on reinstall/upgrade.
        NoDerby = ($Install.Type -eq 'N' -and $Install.ServiceState -ne 'not registered' -and
                   @(Get-OwnedCompanionServices -InstallPath $Install.Path -NodeType 'N').Count -eq 0)
    }
}

function Invoke-MaintenanceVerify {
    # Maintenance [1]: run every Test, change nothing.
    param([Parameter(Mandatory)][object]$Install)
    $interview = ConvertTo-InterviewFromInstall -Install $Install
    $plan = [pscustomobject]@{
        PlanFormatVersion = 1; Mode = 'Install'; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        Interview = $interview
        Needs = [pscustomobject]@{ Java17 = $false; VcRedist = $false; OleDb = $false }
        Actions = @(); Warnings = @()
    }
    $results = Invoke-StepList -Steps (Get-VerifySteps -Plan $plan) -Mode Verify
    Show-SummaryCard -Results $results
    Show-NextSteps -Plan $plan
}

function Invoke-MaintenanceAddDrivers {
    # Maintenance [2]: driver checklist -> mini-plan -> review -> elevate -> execute (same engine).
    param([Parameter(Mandatory)][object]$Install)
    $interview = ConvertTo-InterviewFromInstall -Install $Install
    $interview.Drivers = @(Read-JdbcDriverSelection)
    if (@($interview.Drivers).Count -eq 0) { Write-Log -Level Info -Message 'No drivers selected.'; return }
    $plan = New-InstallPlan -Interview $interview -Probes (Get-SystemProbes) -Mode 'Drivers'
    Show-PlanReview -Plan $plan
    if (Confirm-UserChoice -Prompt 'Proceed?' -DefaultChoice 'y') { Invoke-PlanHandoff -Plan $plan }
}

function Invoke-MaintenanceUpdateSettings {
    # Maintenance [3]: conflict-aware settings update. Shows agent.conf + wrapper.conf, defaults to
    # agent.conf on Enter, rewrites BOTH files (Write-AgentConfig now syncs wrapper.conf), restarts.
    param([Parameter(Mandatory)][object]$Install)
    $interview = ConvertTo-InterviewFromInstall -Install $Install
    $settings = Read-SettingsInterview -Install $Install -Defaults $interview
    $interview.ClusterName = $settings.ClusterName
    $interview.ServerAddress = $settings.ServerAddress
    $interview.HttpsEnabled = $settings.HttpsEnabled
    $interview.AuthPort = $settings.AuthPort
    $interview.ClusterReachable = $settings.ClusterReachable
    $interview.HttpPort = $settings.HttpPort
    $interview.HttpsPort = $settings.HttpsPort
    $interview.HazelcastPort = $settings.HazelcastPort
    $interview.SmartRouting = $settings.SmartRouting
    $interview.MemMax = $settings.MemMax
    $interview.MemMin = $settings.MemMin
    if ($Install.Type -eq 'N') { $interview.NodeLicense = Read-NodeLicenseSettings }
    $plan = New-InstallPlan -Interview $interview -Probes (Get-SystemProbes) -Mode 'Reconfigure'
    Show-PlanReview -Plan $plan
    if (Confirm-UserChoice -Prompt 'Proceed?' -DefaultChoice 'y') { Invoke-PlanHandoff -Plan $plan }
}

function Get-StriimServiceCim {
    # Win32_Service gives State + StartName (account) + ProcessId; fall back to DisplayName because SCM
    # may store yajsw's internal name as Name. Returns $null when not registered.
    param([Parameter(Mandatory)][string]$ServiceName)
    $svc = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($null -eq $svc) { $svc = Get-CimInstance Win32_Service -Filter "DisplayName='$ServiceName'" -ErrorAction SilentlyContinue }
    return $svc
}

function Invoke-MaintenanceManageService {
    # Maintenance [4]: live service status + Start/Stop/Restart. Actions ride the plan engine
    # (Mode='Service') through the single-UAC Invoke-PlanHandoff - the script param() block has no
    # command passthrough, so bare 'Start-Process -Verb RunAs -Command' would lose all script functions.
    param([Parameter(Mandatory)][object]$Install)
    $artifacts = Get-ProfileArtifacts -NodeType $Install.Type
    $serviceName = $artifacts.ServiceName
    while ($true) {
        $svc = Get-StriimServiceCim -ServiceName $serviceName
        $state = if ($svc) { $svc.State } else { 'not registered' }
        Write-Host "`n--- Service: $serviceName ---" -ForegroundColor Cyan
        Write-Host ("  Status:  {0}" -f $state)
        if ($svc) {
            Write-Host ("  Account: {0}" -f $svc.StartName)
            if ($state -eq 'Running') { Write-Host ("  PID:     {0}" -f $svc.ProcessId) }
        }
        Write-Host ''
        Write-Host '  [1] Start'
        Write-Host '  [2] Stop'
        Write-Host '  [3] Restart'
        Write-Host '  [0] Back'
        $choice = (Read-Host -Prompt 'Select').Trim()
        # switch-as-expression so the 'continue' below sits in the while body, not inside the switch
        # (continue/break inside a switch nested in a loop is ambiguous in PowerShell).
        $action = switch ($choice) {
            '1' { 'Start' }
            '2' { 'Stop' }
            '3' { 'Restart' }
            '0' { return }
            default { $null }
        }
        if ($null -eq $action) { Write-Log -Level Warn -Message 'Invalid selection.'; continue }
        # Guard conditions - no plan spawned when the action is a no-op or the state is transitional.
        if ($null -eq $svc) { Write-Log -Level Warn -Message "Service '$serviceName' is not registered - nothing to $action."; continue }
        # Win32_Service.State uses space-separated values ('Start Pending'), not the Get-Service enum.
        if ($state -in @('Start Pending', 'Stop Pending', 'Pause Pending', 'Continue Pending')) {
            Write-Log -Level Warn -Message "Service is in a transitional state ($state) - try again in a moment."; continue
        }
        if ($action -eq 'Start' -and $state -eq 'Running') { Write-Log -Level Info -Message 'Service is already running.'; continue }
        if ($action -eq 'Stop' -and $state -eq 'Stopped') { Write-Log -Level Info -Message 'Service is already stopped.'; continue }

        $interview = ConvertTo-InterviewFromInstall -Install $Install
        $plan = [pscustomobject]@{
            PlanFormatVersion = 1; Mode = 'Service'; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
            Interview = $interview
            Needs = [pscustomobject]@{ Java17 = $false; VcRedist = $false; OleDb = $false }
            Actions = @(); Warnings = @()
            Service = [pscustomobject]@{ ServiceAction = $action }
        }
        Invoke-PlanHandoff -Plan $plan
    }
}

function New-ConfigBackupChoice {
    # Shared pre-removal backup decision for the destructive maintenance flows (spec 2.7 item 2).
    # -Required (Upgrade) skips the prompt: the backup is the carrier of the restored settings.
    param(
        [Parameter(Mandatory)][object]$Install,
        [Parameter(Mandatory)][string]$FlowName,
        [switch]$Required
    )
    $artifacts = Get-ProfileArtifacts -NodeType $Install.Type
    $drive = [System.IO.Path]::GetPathRoot($Install.Path)   # e.g. 'C:\'
    $backupRoot = Join-Path $drive 'striim_backups'
    $versionLabel = if ([string]::IsNullOrWhiteSpace([string]$Install.Version)) { 'unknown' } else { $Install.Version }
    $backupDir = Join-Path $backupRoot ('{0}_{1}_{2}' -f $FlowName, $versionLabel, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $doBackup = $true
    if ($Required) {
        Write-Log -Level Info -Message "Config, keystore, log4j config, service wrapper.conf, and non-default lib\ jars will be backed up to $backupDir first."
    } else {
        $doBackup = Confirm-UserChoice -Prompt "Back up $($artifacts.ConfigFile | Split-Path -Leaf), the keystore pair, log4j config, service wrapper.conf, and non-default lib\ jars to $backupDir first?" -DefaultChoice 'y'
    }
    return [pscustomobject]@{
        DoBackup = $doBackup; BackupRoot = $backupRoot; BackupDir = $backupDir
        InstallPath = $Install.Path; NodeType = $Install.Type
    }
}

function Invoke-MaintenanceCleanReinstall {
    # Maintenance [4]: full interview (the wizard pre-fills nothing risky), purge-first plan, same engine.
    # The purge destroys conf + keystore, so the same pre-removal backup as uninstall is offered first;
    # the interview then offers prior backups (including older ones) as the seed for the new install.
    param([Parameter(Mandatory)][object]$Install)
    Write-Log -Level Warn -Message "Clean reinstall clears $($Install.Path) except downloads\, logs\, and scripts."
    if (-not (Confirm-UserChoice -Prompt 'Continue with a clean reinstall?' -DefaultChoice 'n')) { return }
    $backup = New-ConfigBackupChoice -Install $Install -FlowName 'reinstall'
    # Pre-fill the path of the install being reinstalled. Without this the prompt defaulted to the
    # standard C:\striim\Agent, so on a machine with more than one install pressing Enter would
    # silently reinstall over a DIFFERENT directory than the one selected from the picker.
    $interview = Read-InstallInterview -SuggestedPath $Install.Path -SuggestedVersion $Install.Version
    if ($interview.InstallPath.TrimEnd('\') -ine $Install.Path.TrimEnd('\')) {
        Write-Log -Level Warn -Message "Path changed from $($Install.Path) to $($interview.InstallPath); the backup just taken is from $($Install.Path)."
    }
    $plan = New-InstallPlan -Interview $interview -Probes (Get-SystemProbes) -Mode 'Reinstall' -Backup $backup
    Show-PlanReview -Plan $plan
    if (Confirm-UserChoice -Prompt 'Proceed?' -DefaultChoice 'y') { Invoke-PlanHandoff -Plan $plan }
}

function Invoke-MaintenanceUpgrade {
    # Maintenance [5]: the official upgrade procedure as one plan - settings are read from the
    # live config BEFORE anything is touched, then: mandatory backup -> stop + deregister the old
    # service (the wrapper is version-specific) -> purge -> install the new version -> restore
    # keystore + log4j config + non-default jars. Cluster identity is preserved by construction.
    param([Parameter(Mandatory)][object]$Install)
    $interview = ConvertTo-InterviewFromInstall -Install $Install
    $artifacts = Get-ProfileArtifacts -NodeType $Install.Type
    $installedVersion = $interview.Version
    Write-Host ("`nInstalled version: {0}. Enter the version to upgrade to." -f $installedVersion) -ForegroundColor Cyan
    $targetVersion = Read-StriimVersion -NodeType $Install.Type
    $current = ConvertTo-StriimVersion -VersionString $interview.Version
    $target = ConvertTo-StriimVersion -VersionString $targetVersion
    if ($current -and $target -and $target -le $current) {
        Write-Log -Level Warn -Message "Target $targetVersion is not newer than the installed $($interview.Version)."
        if (-not (Confirm-UserChoice -Prompt 'Continue anyway (effectively a reinstall at that version)?' -DefaultChoice 'n')) { return }
    }
    if ($Install.Type -eq 'N' -and $null -eq $interview.NodeLicense) {
        Write-Log -Level Warn -Message 'Node license properties are incomplete in the current config - please confirm them.'
        $interview.NodeLicense = Read-NodeLicenseSettings
    }
    $backup = New-ConfigBackupChoice -Install $Install -FlowName 'upgrade' -Required
    $interview.Version = $targetVersion
    $interview.RestoreFrom = $backup.BackupDir
    $interview.RestoreKeystore = ($null -ne (Get-ExistingKeystorePath -InstallPath $Install.Path -NodeType $Install.Type)) -and
                                 (Test-Path (Join-Path $Install.Path $artifacts.PwdFile))
    if (-not $interview.RestoreKeystore) {
        Write-Log -Level Warn -Message 'No keystore pair found in the current install - a new keystore will be generated interactively at the end.'
    }
    # 5.4.2+ requires a PKCS12 agent keystore. The restored aks.jks would otherwise come back unchanged,
    # so offer to run the new version's migrateAgentKeystore.bat as part of the plan.
    $interview | Add-Member -NotePropertyName MigrateKeystore -NotePropertyValue $false -Force
    $keystoreMigrationDeclined = $false
    if ($interview.RestoreKeystore -and
        (Test-AgentPkcs12KeystoreRequired -NodeType $Install.Type -Version $targetVersion) -and
        (Test-AgentKeystoreIsJksOnly -InstallPath $Install.Path)) {
        Write-Host ''
        Write-Log -Level Warn -Message "Striim $targetVersion requires the agent keystore in PKCS12 format, but this agent has conf\aks.jks (JKS)."
        Write-Host '  The upgrade can run the new version''s bin\migrateAgentKeystore.bat to convert aks.jks -> aks.p12' -ForegroundColor Gray
        Write-Host '  before the service starts. The original aks.jks stays in the pre-upgrade backup for rollback.' -ForegroundColor Gray
        if (Confirm-UserChoice -Prompt 'Convert the agent keystore to PKCS12 during the upgrade?' -DefaultChoice 'y') {
            $interview.MigrateKeystore = $true
        } else {
            $keystoreMigrationDeclined = $true
            Write-Log -Level Warn -Message "Keystore conversion skipped. Run `"$(Join-Path $Install.Path $script:AgentKeystoreMigrateScript)`" from an elevated prompt before starting the agent."
        }
    }
    $plan = New-InstallPlan -Interview $interview -Probes (Get-SystemProbes) -Mode 'Upgrade' -Backup $backup
    if ($keystoreMigrationDeclined) {
        $plan.Warnings = @($plan.Warnings) + "agent keystore stays JKS (aks.jks); $targetVersion expects PKCS12 - run $($script:AgentKeystoreMigrateScript) before starting the agent"
    }
    Show-PlanReview -Plan $plan
    if (Confirm-UserChoice -Prompt "Upgrade from $installedVersion to $targetVersion now?" -DefaultChoice 'y') { Invoke-PlanHandoff -Plan $plan }
}

function Remove-PathEntry {
    # Pure: removal counterpart of Update-PathValue - same normalization (case-insensitive
    # compare with trailing-backslash trimming), so the entry is matched however it was written.
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$CurrentPath,
        [Parameter(Mandatory)][string]$Entry
    )
    $normalized = $Entry.TrimEnd('\')
    $kept = @($CurrentPath -split ';' | Where-Object {
        $_ -ne '' -and $_.TrimEnd('\') -ine $normalized
    })
    return ($kept -join ';')
}

function Remove-MachinePathEntry {
    # Machine-scope write requires elevation (we are elevated during Execute). Mirrors Add-MachinePathEntry.
    param([Parameter(Mandatory)][string]$Entry)
    $current = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $updated = Remove-PathEntry -CurrentPath $current -Entry $Entry
    if ($updated -ne $current) {
        [Environment]::SetEnvironmentVariable('Path', $updated, 'Machine')
    }
    Update-SessionEnvironment
}

# "Non-default" jars = the user-added driver set Install-JdbcDriver can place (spec 2.7 item 2).
# Default Striim jars (Platform-<ver>.jar and the bundled third-party set) are not backed up.
$script:NonDefaultJarPatterns = @(
    'mariadb-java-client-*.jar', 'postgresql-*.jar', 'mysql-connector-*.jar',
    'ojdbc*.jar', 't4sqlmx*.jar', 'terajdbc4.jar', 'tdgssconfig.jar', 'vertica-jdbc-*.jar'
)

function Get-NonDefaultLibJars {
    param([Parameter(Mandatory)][string]$LibPath)
    if (-not (Test-Path $LibPath)) { return @() }
    $result = New-Object System.Collections.ArrayList
    foreach ($jar in @(Get-ChildItem -Path $LibPath -Filter '*.jar' -File -ErrorAction SilentlyContinue)) {
        foreach ($pattern in $script:NonDefaultJarPatterns) {
            if ($jar.Name -like $pattern) { [void]$result.Add($jar); break }
        }
    }
    return @($result)
}

function Get-Log4jConfigFiles {
    # Customer-customizable logging config to preserve across uninstall/reinstall/upgrade:
    # every conf\log4j*.properties (agent: log4j.agent.properties; node: log4j.console/server/
    # upgrade.properties). The *.distribute shipped templates are EXCLUDED - only live
    # .properties files are matched. Returns relative paths (conf\<name>) so a live install
    # (backup source) and a backup dir (restore source) enumerate identically.
    param([Parameter(Mandatory)][string]$RootPath)
    $confDir = Join-Path $RootPath 'conf'
    if (-not (Test-Path $confDir -PathType Container)) { return @() }
    return @(Get-ChildItem -Path $confDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'log4j*' -and $_.Extension -eq '.properties' } |
        ForEach-Object { "conf\$($_.Name)" })
}

function Backup-StriimConfig {
    # Spec 2.7 item 2: pre-removal backup of agent.conf/startUp.properties, the keystore pair
    # (aks.jks+aksKey.pwd / sks.*, per Get-ProfileArtifacts), the log4j*.properties logging
    # config, and non-default jars in lib\.
    # backup-manifest.txt is written LAST - its presence is the step's completion marker.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType,
        [Parameter(Mandatory)][string]$BackupDir
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    New-Item -ItemType Directory -Force -Path (Join-Path $BackupDir 'conf') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $BackupDir 'lib') | Out-Null
    $copied = New-Object System.Collections.ArrayList
    foreach ($relative in @(@($artifacts.ConfigFile) + @($artifacts.KeystoreFiles) + $artifacts.PwdFile)) {
        $source = Join-Path $InstallPath $relative
        if (Test-Path $source) {
            Copy-Item -Path $source -Destination (Join-Path $BackupDir $relative) -Force
            [void]$copied.Add($relative)
        } else {
            Write-Log -Level Warn -Message "Backup: $relative not found under $InstallPath - skipped."
        }
    }
    foreach ($relative in @(Get-Log4jConfigFiles -RootPath $InstallPath)) {
        Copy-Item -Path (Join-Path $InstallPath $relative) -Destination (Join-Path $BackupDir $relative) -Force
        [void]$copied.Add($relative)
    }
    foreach ($jar in @(Get-NonDefaultLibJars -LibPath (Join-Path $InstallPath 'lib'))) {
        Copy-Item -Path $jar.FullName -Destination (Join-Path $BackupDir 'lib') -Force
        [void]$copied.Add("lib\$($jar.Name)")
    }
    # The service wrapper.conf (yajsw JVM options). Upgrade and clean reinstall delete it and let the
    # new version's setup script generate a fresh one, so hand-added JVM options (-Duser.timezone=...,
    # -XX:... tuning) were silently lost. It is backed up here at its own relative path and never
    # restored wholesale - the file is version-specific; New-WrapperCarryForwardStep copies only the
    # extra JVM options into the new file.
    $wrapper = Resolve-WrapperConfPath -InstallPath $InstallPath -NodeType $NodeType
    if ($wrapper) {
        $relative = $wrapper.Substring($InstallPath.TrimEnd('\').Length).TrimStart('\')
        $dest = Join-Path $BackupDir $relative
        New-Item -ItemType Directory -Force -Path (Split-Path $dest -Parent) | Out-Null
        Copy-Item -LiteralPath $wrapper -Destination $dest -Force
        [void]$copied.Add($relative)
    }
    Set-Content -Path (Join-Path $BackupDir 'backup-manifest.txt') -Value (
        @("Backed up from $InstallPath on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')") + @($copied))
    return $BackupDir
}

function Start-UninstallTranscript {
    # The install dir (the normal transcript home) is about to be deleted - the uninstall
    # transcript lives beside the backup dir instead (spec 2.7 item 9 still reports its path).
    param([Parameter(Mandatory)][string]$BackupRoot)
    if (-not (Test-Path $BackupRoot)) { New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null }
    $script:TranscriptPath = Join-Path $BackupRoot ('uninstall-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Start-Transcript -Path $script:TranscriptPath -Append | Out-Null
    Write-Log -Level Info -Message "Transcript started: $script:TranscriptPath"
    return $script:TranscriptPath
}

function Stop-StriimServiceForce {
    # Spec 2.7 item 3: Stop-Service with a 30 s timeout, then force-kill the yajsw wrapper
    # java process (identified by the install path appearing in its command line).
    param(
        [Parameter(Mandatory)][string]$ServiceName,
        [Parameter(Mandatory)][string]$InstallPath,
        # When given, this install's companion services (Node: Derby) are stopped too - after the
        # main service, which depends on them. Without it the wait below would sit out the full
        # timeout on Derby's still-running JVM and then force-kill it.
        [ValidateSet('A', 'N')][string]$NodeType,
        [int]$TimeoutSeconds = 30
    )
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    $companions = if ($NodeType) { @(Get-OwnedCompanionServices -InstallPath $InstallPath -NodeType $NodeType) } else { @() }
    if ($null -eq $svc -and $companions.Count -eq 0) { return }
    $toStop = @()
    if ($svc) { $toStop += $svc.Name }
    $toStop += @($companions | ForEach-Object { $_.Name })
    foreach ($name in $toStop) {
        $s = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($null -eq $s -or $s.Status -eq 'Stopped') { continue }
        try {
            Stop-Service -Name $name -Force -ErrorAction Stop
            $s.WaitForStatus('Stopped', [TimeSpan]::FromSeconds($TimeoutSeconds))
        } catch {
            Write-Log -Level Warn -Message "Service '$name' did not stop within $TimeoutSeconds s - force-killing the wrapper java process."
        }
    }
    $escaped = [regex]::Escape($InstallPath)
    $findWrappers = {
        @(Get-CimInstance Win32_Process -Filter "Name = 'java.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match $escaped })
    }.GetNewClosure()

    # The SCM reports Stopped as soon as the wrapper acknowledges the stop, but its JVM child can
    # still be shutting down and holding open file handles under lib\. A clean/remove immediately
    # afterwards then fails with 'the process cannot access the file <jar> because it is being used
    # by another process' - seen on a reinstall failing at commons-cli-1.4.jar, where Retry
    # succeeded purely because a few seconds had passed. Wait for the children to actually exit
    # rather than trusting the service state.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((& $findWrappers).Count -gt 0 -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
    }

    foreach ($proc in @(& $findWrappers)) {
        Write-Log -Level Warn -Message "Killing wrapper process PID $($proc.ProcessId) (still running after $TimeoutSeconds s)."
        Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
    }
    # Windows releases handles slightly after process exit; a short settle avoids a spurious
    # first-attempt failure that only succeeds on Retry.
    Start-Sleep -Seconds 2
}

function Get-OwnedCompanionServices {
    # Win32_Service objects for this profile's companion services (Node: Derby) that belong to THIS
    # installation - their yajsw config lives under its ServiceConfigDir. Another installation's
    # Derby on the same box is never returned, so it is never stopped or deleted. Ownership is read
    # from the registered command line, so an orphan whose directory is already gone still matches.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    $dir = Join-Path $InstallPath $artifacts.ServiceConfigDir
    $owned = foreach ($n in @($artifacts.CompanionServiceNames)) {
        $c = Get-StriimServiceCim -ServiceName $n
        if ($c -and $c.PathName -and (Test-ServiceOwnedBy -PathName $c.PathName -ServiceConfigDir $dir)) { $c }
    }
    return @($owned)
}

function Test-StriimServicesStopped {
    param(
        [Parameter(Mandatory)][string]$ServiceName,
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') { return $false }
    return @(Get-OwnedCompanionServices -InstallPath $InstallPath -NodeType $NodeType | Where-Object { $_.State -ne 'Stopped' }).Count -eq 0
}

function Test-StriimServicesRemoved {
    # The main service AND this install's companions are gone. Checking the main service alone let an
    # uninstall report success with Derby still registered.
    param(
        [Parameter(Mandatory)][string]$ServiceName,
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    if ($null -ne (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) { return $false }
    return @(Get-OwnedCompanionServices -InstallPath $InstallPath -NodeType $NodeType).Count -eq 0
}

function Remove-StriimCompanionServices {
    # Stop + sc.exe delete each companion service owned by this install. Runs after the main service
    # is removed: 'Striim' depends on 'Derby', so Derby must outlive it. Also called with no main
    # service present, which is how an orphan left by an older version of this wizard gets cleaned.
    param(
        [Parameter(Mandatory)][string]$InstallPath,
        [Parameter(Mandatory)][ValidateSet('A', 'N')][string]$NodeType
    )
    $artifacts = Get-ProfileArtifacts -NodeType $NodeType
    foreach ($n in @($artifacts.CompanionServiceNames)) {
        $c = Get-StriimServiceCim -ServiceName $n
        if ($c -and -not (@(Get-OwnedCompanionServices -InstallPath $InstallPath -NodeType $NodeType) | Where-Object { $_.Name -eq $c.Name })) {
            Write-Log -Level Warn -Message "Service '$($c.Name)' exists but belongs to another installation - left in place."
        }
    }
    foreach ($c in @(Get-OwnedCompanionServices -InstallPath $InstallPath -NodeType $NodeType)) {
        if ($c.State -ne 'Stopped') {
            try {
                Stop-Service -Name $c.Name -Force -ErrorAction Stop
                (Get-Service -Name $c.Name).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
            } catch {
                Write-Log -Level Warn -Message "Service '$($c.Name)' did not stop cleanly ($($_.Exception.Message)); deleting it anyway."
            }
        }
        & sc.exe delete "$($c.Name)" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "sc.exe delete '$($c.Name)' failed with code $LASTEXITCODE." }
        $gone = $false
        for ($i = 0; $i -lt 10; $i++) {
            if ($null -eq (Get-StriimServiceCim -ServiceName $c.Name)) { $gone = $true; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $gone) { throw "Service '$($c.Name)' is still registered after sc.exe delete." }
        Write-Log -Level Info -Message "Deregistered service '$($c.Name)'."
    }
}

function Uninstall-StriimWindowsService {
    # Deregister the main service, then this install's companions (Node: Derby). Also used by
    # Install-StriimService before re-registering, so a leftover Derby cannot block a reinstall.
    param([Parameter(Mandatory)][object]$Plan)
    Uninstall-StriimMainService -Plan $Plan
    Remove-StriimCompanionServices -InstallPath $Plan.Interview.InstallPath -NodeType $Plan.Interview.NodeType
}

function Uninstall-StriimMainService {
    # Spec 2.7 item 4. yajsw bats require cwd = their folder and run via cmd /c (field lore,
    # same pattern as Invoke-KeystoreConfig). Agent: conf\windowsAgent\yajsw_agent\bat\
    # uninstallService.bat; Node: the equivalent under conf\windowsService - found by a
    # recursive search of the profile's ServiceConfigDir so yajsw layout drift cannot break it.
    # Fallback: sc.exe delete. Removal is confirmed via Get-Service.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $serviceName = $artifacts.ServiceName
    if ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) { return }

    $serviceConfigDir = Join-Path $iv.InstallPath $artifacts.ServiceConfigDir
    $bat = $null
    if (Test-Path $serviceConfigDir) {
        $bat = Get-ChildItem -Path $serviceConfigDir -Recurse -Filter 'uninstallService.bat' -ErrorAction SilentlyContinue |
            Select-Object -First 1
    }
    if (-not $bat) {
        # ServiceConfigDir missing/empty (e.g. a prior attempt registered the service but never
        # extracted its wrapper) - the SCM's real service name doesn't always match $serviceName
        # (see Get-StriimServiceCim's DisplayName fallback), so a raw sc.exe delete below can miss
        # it; re-extract the wrapper so its own uninstallService.bat can find and remove it correctly.
        $zipPath = Get-ServiceWrapperZipPath -Interview $iv
        if (Test-Path $zipPath) {
            if (Test-Path $serviceConfigDir) { Remove-Item -Path $serviceConfigDir -Recurse -Force }
            New-Item -ItemType Directory -Force -Path $serviceConfigDir | Out-Null
            Expand-StriimArchive -ZipPath $zipPath -Destination $serviceConfigDir
            $bat = Get-ChildItem -Path $serviceConfigDir -Recurse -Filter 'uninstallService.bat' -ErrorAction SilentlyContinue |
                Select-Object -First 1
        }
    }
    if ($bat) {
        Push-Location $bat.DirectoryName
        try {
            & cmd.exe /c "`"$($bat.FullName)`""
            if ($LASTEXITCODE -ne 0) {
                Write-Log -Level Warn -Message "uninstallService.bat exited with code $LASTEXITCODE - falling back to sc.exe delete."
            }
        } finally {
            Pop-Location
        }
    } else {
        Write-Log -Level Warn -Message "uninstallService.bat not found under $serviceConfigDir - falling back to sc.exe delete."
    }
    $svc = Get-StriimServiceCim -ServiceName $serviceName
    if ($null -ne $svc) {
        # sc.exe needs the SCM's real Name, not the DisplayName - they can differ (see
        # Get-StriimServiceCim), and deleting by the wrong one fails with error 1060 (does not exist)
        # even though Get-Service just found it by DisplayName.
        & sc.exe delete "$($svc.Name)" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "sc.exe delete '$($svc.Name)' failed with code $LASTEXITCODE." }
    }
    # SCM removal can lag a beat after delete - poll briefly before declaring success.
    for ($i = 0; $i -lt 10; $i++) {
        if ($null -eq (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
    throw "Service '$serviceName' is still registered after deregistration attempts."
}

function Test-PathIsInside {
    # $true when $Candidate is $Parent or sits underneath it. Used to detect the case where the
    # shell's working directory (or the running script) lives inside a directory we are about to
    # delete, which Windows blocks with 'because it is in use'.
    param(
        [Parameter(Mandatory)][string]$Candidate,
        [Parameter(Mandatory)][string]$Parent
    )
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    $c = $Candidate.TrimEnd('\').ToLowerInvariant()
    $p = $Parent.TrimEnd('\').ToLowerInvariant()
    return ($c -eq $p) -or $c.StartsWith($p + '\')
}

function Remove-StriimInstallDirectory {
    # Spec 2.7 item 5: the backup dir lives OUTSIDE the install dir (<drive>:\striim_backups\)
    # so it survives by construction; downloads\ is optionally relocated next to the backup dir
    # (its parent is being deleted) before the tree goes.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $un = $Plan.Uninstall
    if (-not (Test-Path $iv.InstallPath)) { return }
    if ($un.KeepDownloads) {
        $downloads = Join-Path $iv.InstallPath 'downloads'
        if (Test-Path $downloads) {
            $dest = "$($un.BackupDir)_downloads"
            New-Item -ItemType Directory -Force -Path $un.BackupRoot | Out-Null
            if (Test-Path $dest) { Remove-Item -Path $dest -Recurse -Force }
            Move-Item -Path $downloads -Destination $dest
            Write-Log -Level Info -Message "downloads\ kept at $dest (reusable for a future install)."
        }
    }
    # Windows will not delete a directory that is any process's working directory, and the most
    # common holder is this very shell - the user cd'd in before running the wizard. Step out first
    # rather than failing a Critical step that cannot be skipped.
    if (Test-PathIsInside -Candidate (Get-Location).Path -Parent $iv.InstallPath) {
        $escape = [System.IO.Path]::GetPathRoot($iv.InstallPath)
        Write-Log -Level Info -Message "Current directory is inside $($iv.InstallPath); moving to $escape so the tree can be removed."
        Set-Location -LiteralPath $escape
    }
    try {
        Remove-Item -Path $iv.InstallPath -Recurse -Force -ErrorAction Stop
    } catch {
        # Name the likely holders instead of just re-throwing 'because it is in use'.
        $holders = @(Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -and (Test-PathIsInside -Candidate $_.Path -Parent $iv.InstallPath) } |
            Select-Object -ExpandProperty Name -Unique)
        $hint = if ($holders.Count -gt 0) {
            "These running processes are executing from inside the directory: $($holders -join ', '). Stop them and choose Retry."
        } else {
            'Close any shell, editor, or Explorer window open inside the directory and choose Retry.'
        }
        throw "$($_.Exception.Message) $hint"
    }
    Write-Log -Level Info -Message "Removed $($iv.InstallPath)"
}

function New-UninstallStepList {
    # Spec 2.7 as a step list on the section-3 engine - same objects, loop, and failure menu.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $un = $Plan.Uninstall
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $libPath = Join-Path $iv.InstallPath 'lib'
    $steps = New-Object System.Collections.ArrayList

    if ($un.DoBackup) {
        [void]$steps.Add((New-InstallStep -Name "Back up config, keystore, log4j, service wrapper.conf, and non-default jars -> $($un.BackupDir)" -Test {
            Test-Path (Join-Path $un.BackupDir 'backup-manifest.txt')
        }.GetNewClosure() -Action {
            Backup-StriimConfig -InstallPath $iv.InstallPath -NodeType $iv.NodeType -BackupDir $un.BackupDir | Out-Null
        }.GetNewClosure()))
    }

    [void]$steps.Add((New-InstallStep -Name "Stop '$($artifacts.ServiceName)' service" -Test {
        Test-StriimServicesStopped -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
    }.GetNewClosure() -Action {
        Stop-StriimServiceForce -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
    }.GetNewClosure()))

    [void]$steps.Add((New-InstallStep -Name "Deregister '$($artifacts.ServiceName)' Windows service" -Critical -Test {
        Test-StriimServicesRemoved -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
    }.GetNewClosure() -Action {
        Uninstall-StriimWindowsService -Plan $Plan
    }.GetNewClosure()))

    $removeName = if ($un.KeepDownloads) { "Remove $($iv.InstallPath) (keeping downloads\ beside the backup dir)" }
                  else { "Remove $($iv.InstallPath)" }
    [void]$steps.Add((New-InstallStep -Name $removeName -Critical -Test {
        -not (Test-Path $iv.InstallPath)
    }.GetNewClosure() -Action {
        Remove-StriimInstallDirectory -Plan $Plan
    }.GetNewClosure()))

    [void]$steps.Add((New-InstallStep -Name "Remove $libPath from the system PATH" -Test {
        $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        (Remove-PathEntry -CurrentPath $machine -Entry $libPath) -eq $machine
    }.GetNewClosure() -Action {
        Remove-MachinePathEntry -Entry $libPath
    }.GetNewClosure()))

    # The Instant Client folder goes with the install directory; its PATH entry has to go explicitly.
    # Read now - the steps are built before the directory (and agent.conf with it) is removed.
    $oracleNative = if ($iv.NodeType -eq 'A') { [string](Get-ConfigProperty -ConfigPath (Join-Path $iv.InstallPath 'conf\agent.conf') -PropertyName 'NATIVE_LIBS') } else { '' }
    if ($oracleNative -and (Test-PathIsInside -Candidate $oracleNative -Parent $iv.InstallPath)) {
        [void]$steps.Add((New-InstallStep -Name "Remove $oracleNative from the system PATH" -Test {
            $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
            (Remove-PathEntry -CurrentPath $machine -Entry $oracleNative) -eq $machine
        }.GetNewClosure() -Action {
            Remove-MachinePathEntry -Entry $oracleNative
        }.GetNewClosure()))
    }

    if ($un.RemoveAuthDll) {
        [void]$steps.Add((New-InstallStep -Name 'Remove sqljdbc_auth.dll from C:\Windows\System32' -Test {
            -not (Test-Path 'C:\Windows\System32\sqljdbc_auth.dll')
        } -Action {
            Remove-Item -Path 'C:\Windows\System32\sqljdbc_auth.dll' -Force
        }))
    }
    return @($steps)
}

function Show-UninstallScopeCard {
    # Spec 2.7 item 1: exactly what will be removed vs. kept, shown BEFORE the default-No confirm.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $un = $Plan.Uninstall
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    $libPath = Join-Path $iv.InstallPath 'lib'
    Write-Host ''
    Write-Host ('+' + ('-' * 72)) -ForegroundColor Cyan
    Write-Host ("| UNINSTALL PLAN - Striim {0} {1} at {2}" -f $artifacts.ProfileName, $iv.Version, $iv.InstallPath) -ForegroundColor White
    Write-Host '| Will REMOVE:' -ForegroundColor Red
    Write-Host ("|   - Windows service '{0}' (stopped, then deregistered)" -f $artifacts.ServiceName)
    foreach ($c in @(Get-OwnedCompanionServices -InstallPath $iv.InstallPath -NodeType $iv.NodeType)) {
        Write-Host ("|   - Windows service '{0}' ({1} depends on it; stopped, then deregistered)" -f $c.Name, $artifacts.ServiceName)
    }
    Write-Host (
        "|   - {0} (entire directory: conf\, lib\, bin\, logs\, modules\, downloads\ ...)" -f $iv.InstallPath)
    Write-Host ("|   - {0} entry on the machine PATH" -f $libPath)
    if ($un.RemoveAuthDll) { Write-Host '|   - C:\Windows\System32\sqljdbc_auth.dll' }
    Write-Host '| Will KEEP:' -ForegroundColor Green
    if ($un.DoBackup) { Write-Host ("|   - Backup of config, keystore, log4j, service wrapper.conf, and non-default jars -> {0}" -f $un.BackupDir) }
    if ($un.KeepDownloads) { Write-Host ("|   - downloads\ cache -> {0}_downloads" -f $un.BackupDir) }
    if (-not $un.RemoveAuthDll) { Write-Host '|   - C:\Windows\System32\sqljdbc_auth.dll (other SQL tooling may use it)' }
    Write-Host '|   - Shared components: Java 17, VC++ redistributable, MS OLE DB driver (manual removal hints in the summary)'
    if (Test-PathIsInside -Candidate (Get-Location).Path -Parent $iv.InstallPath) {
        Write-Host '| NOTE:' -ForegroundColor Yellow
        Write-Host '|   This shell is currently inside the directory being removed. The wizard will'
        Write-Host '|   step out to the drive root before deleting it.'
    }
    Write-Host ('+' + ('-' * 72)) -ForegroundColor Cyan
}

function Show-UninstallSummary {
    # Spec 2.7 items 8-9: what was kept, the deliberate leave-behinds with one-line manual
    # removal hints, the backup location, and the transcript path.
    param([Parameter(Mandatory)][object]$Plan)
    $un = $Plan.Uninstall
    Write-Host "`n Kept on this machine:" -ForegroundColor Cyan
    if ($un.DoBackup) { Write-Host ("  Backup:    {0}" -f $un.BackupDir) }
    if ($un.KeepDownloads) { Write-Host ("  Downloads: {0}_downloads" -f $un.BackupDir) }
    Write-Host "`n Shared components deliberately left in place (other software may depend on them):" -ForegroundColor Cyan
    Write-Host '  - Java 17 (Microsoft Build of OpenJDK): Settings > Apps > "Microsoft Build of OpenJDK 17" > Uninstall'
    Write-Host '  - Visual C++ 2015-2019 Redistributable (x64): Settings > Apps > "Microsoft Visual C++ 2015-2019 Redistributable (x64)" > Uninstall'
    Write-Host '  - Microsoft OLE DB Driver for SQL Server: Settings > Apps > "Microsoft OLE DB Driver for SQL Server" > Uninstall'
    if ($script:TranscriptPath) {
        Write-Host ("`n Uninstall transcript: {0}" -f $script:TranscriptPath) -ForegroundColor Cyan
    }
}

function Invoke-MaintenanceUninstall {
    # Maintenance [6]: all questions are answered unelevated, then the plan rides the same
    # Invoke-PlanHandoff single-UAC handoff (spec 2.4) as every other elevated flow.
    param([Parameter(Mandatory)][object]$Install)
    $interview = ConvertTo-InterviewFromInstall -Install $Install
    $artifacts = Get-ProfileArtifacts -NodeType $Install.Type
    $drive = [System.IO.Path]::GetPathRoot($Install.Path)   # e.g. 'C:\'
    $backupRoot = Join-Path $drive 'striim_backups'
    $backupDir = Join-Path $backupRoot ('uninstall_{0}_{1}' -f $Install.Version, (Get-Date -Format 'yyyyMMdd-HHmmss'))

    $doBackup = Confirm-UserChoice -Prompt "Back up $($artifacts.ConfigFile | Split-Path -Leaf), the keystore pair, log4j config, service wrapper.conf, and non-default lib\ jars to $backupDir first?" -DefaultChoice 'y'
    $keepDownloads = $false
    if (Test-Path (Join-Path $Install.Path 'downloads')) {
        $keepDownloads = Confirm-UserChoice -Prompt 'Keep the downloads\ cache (useful for a future reinstall; it will move next to the backup dir)?' -DefaultChoice 'y'
    }
    $removeAuthDll = $false
    if (Test-Path 'C:\Windows\System32\sqljdbc_auth.dll') {
        $removeAuthDll = Confirm-UserChoice -Prompt 'Also remove sqljdbc_auth.dll from System32? Other SQL tooling on this box may use it.' -DefaultChoice 'n'
    }

    $plan = [pscustomobject]@{
        PlanFormatVersion = 1; Mode = 'Uninstall'; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
        Interview = $interview
        Needs = [pscustomobject]@{ Java17 = $false; VcRedist = $false; OleDb = $false }
        Actions = @(); Warnings = @()
        Uninstall = [pscustomobject]@{
            ServiceName = $artifacts.ServiceName
            DoBackup = $doBackup; KeepDownloads = $keepDownloads; RemoveAuthDll = $removeAuthDll
            BackupRoot = $backupRoot; BackupDir = $backupDir
        }
    }
    Show-UninstallScopeCard -Plan $plan
    if (-not (Confirm-UserChoice -Prompt "Remove this Striim $($artifacts.ProfileName) and its Windows service?" -DefaultChoice 'n')) {
        Write-Log -Level Info -Message 'Uninstall cancelled. Nothing was changed.'
        return
    }
    Invoke-PlanHandoff -Plan $plan
}

function Show-MaintenanceMenu {
    param([Parameter(Mandatory)][object]$Install)
    $typeName = if ($Install.Type -eq 'A') { 'Agent' } else { 'Node' }
    $verLabel = if ($Install.Version) { $Install.Version } else { '(version unknown - no Platform jar in lib\)' }
    while ($true) {
        Write-Host ("`nExisting Striim $typeName $verLabel at $($Install.Path) (service: $($Install.ServiceState))") -ForegroundColor Cyan
        Write-Host '  [1] Verify install health'
        Write-Host '  [2] Add/refresh JDBC drivers'
        Write-Host '  [3] Update Striim settings'
        Write-Host '  [4] Manage service'
        Write-Host '  [5] Clean reinstall'
        Write-Host '  [6] Upgrade version'
        Write-Host '  [7] Uninstall'
        Write-Host '  [8] New install (full interview - another path, or over this install)'
        Write-Host '  [0] Exit'
        $choice = (Read-Host -Prompt 'Select').Trim()
        switch ($choice) {
            '1' { Invoke-MaintenanceVerify -Install $Install }
            '2' { Invoke-MaintenanceAddDrivers -Install $Install }
            '3' { Invoke-MaintenanceUpdateSettings -Install $Install }
            '4' { Invoke-MaintenanceManageService -Install $Install }
            '5' { Invoke-MaintenanceCleanReinstall -Install $Install }
            '6' { Invoke-MaintenanceUpgrade -Install $Install; return }
            '7' { Invoke-MaintenanceUninstall -Install $Install; return }
            '8' { Invoke-FreshInstallFlow -ExistingInstall $Install -SuggestedPath $Install.Path; return }
            '0' { return }
            default { Write-Log -Level Warn -Message 'Invalid selection.' }
        }
    }
}
#endregion Maintenance

#region Main
function Get-ConfigBackupSteps {
    # 0-or-1 step: the pre-removal backup carried in the plan's Backup section
    # (same Test/Action as the uninstall flow's backup step - manifest marks completion).
    param(
        [Parameter(Mandatory)][object]$Plan,
        [switch]$Critical
    )
    if (-not ($Plan.PSObject.Properties['Backup'] -and $Plan.Backup -and $Plan.Backup.DoBackup)) { return @() }
    $bk = $Plan.Backup
    return @(New-InstallStep -Name "Back up config, keystore, log4j, service wrapper.conf, and non-default jars -> $($bk.BackupDir)" -Critical:$Critical -Test {
        Test-Path (Join-Path $bk.BackupDir 'backup-manifest.txt')
    }.GetNewClosure() -Action {
        Backup-StriimConfig -InstallPath $bk.InstallPath -NodeType $bk.NodeType -BackupDir $bk.BackupDir | Out-Null
    }.GetNewClosure())
}

function Get-ExecutionSteps {
    # Maintenance flows are smaller step lists on the same engine, same logging, same failure menu.
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    $artifacts = Get-ProfileArtifacts -NodeType $iv.NodeType
    switch ($Plan.Mode) {
        'Install' { return @(Get-InstallSteps -Plan $Plan) }
        'Reinstall' {
            $steps = New-Object System.Collections.ArrayList
            foreach ($s in (Get-ConfigBackupSteps -Plan $Plan)) { [void]$steps.Add($s) }
            # Stop the service before cleaning. A running agent holds bin\ and lib\ open, so the
            # clean step - which is Critical and cannot be skipped - fails with 'used by another
            # process' and aborts the whole reinstall. The Upgrade path already does this; Reinstall
            # did not, so reinstalling over a running agent could never succeed.
            [void]$steps.Add((New-InstallStep -Name "Stop '$($artifacts.ServiceName)' service before cleaning" -Test {
                Test-StriimServicesStopped -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
            }.GetNewClosure() -Action {
                Stop-StriimServiceForce -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
            }.GetNewClosure()))
            [void]$steps.Add((New-InstallStep -Name "Clean $($iv.InstallPath) (preserving downloads\, logs\, scripts and oracle_instant_client\)" -Critical -Test {
                -not (Test-StriimInstallDir -Path $iv.InstallPath).IsInstall
            }.GetNewClosure() -Action {
                Clear-InstallDirectory -Path $iv.InstallPath
            }.GetNewClosure()))
            foreach ($s in (Get-InstallSteps -Plan $Plan)) { [void]$steps.Add($s) }
            return @($steps)
        }
        'Upgrade' {
            $steps = New-Object System.Collections.ArrayList
            # Backup first (Critical - it carries the keystore + jars the restore step copies back).
            foreach ($s in (Get-ConfigBackupSteps -Plan $Plan -Critical)) { [void]$steps.Add($s) }
            [void]$steps.Add((New-InstallStep -Name "Stop '$($artifacts.ServiceName)' service" -Test {
                Test-StriimServicesStopped -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
            }.GetNewClosure() -Action {
                Stop-StriimServiceForce -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
            }.GetNewClosure()))
            # The yajsw wrapper is version-specific: deregister now, New-ServiceStep re-registers
            # the new version's wrapper later in the install step list.
            [void]$steps.Add((New-InstallStep -Name "Deregister '$($artifacts.ServiceName)' Windows service (old wrapper)" -Critical -Test {
                Test-StriimServicesRemoved -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
            }.GetNewClosure() -Action {
                Uninstall-StriimWindowsService -Plan $Plan
            }.GetNewClosure()))
            [void]$steps.Add((New-InstallStep -Name "Clean $($iv.InstallPath) (preserving downloads\, logs\, scripts and oracle_instant_client\)" -Critical -Test {
                -not (Test-StriimInstallDir -Path $iv.InstallPath).IsInstall
            }.GetNewClosure() -Action {
                Clear-InstallDirectory -Path $iv.InstallPath
            }.GetNewClosure()))
            foreach ($s in (Get-InstallSteps -Plan $Plan)) { [void]$steps.Add($s) }
            return @($steps)
        }
        'Drivers' {
            $steps = New-Object System.Collections.ArrayList
            [void]$steps.Add((New-DownloadBatchStep -Plan $Plan))
            foreach ($s in (Get-JdbcDriverSteps -Plan $Plan)) { [void]$steps.Add($s) }
            # Do-once restart: a running service must still be restarted to pick up new jars,
            # so the Test only passes when no service is registered or the Action already ran.
            $restartState = @{ Done = $false }
            [void]$steps.Add((New-InstallStep -Name "Restart '$($artifacts.ServiceName)' service" -Test {
                $restartState.Done -or ($null -eq (Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue))
            }.GetNewClosure() -Action {
                Restart-Service -Name $artifacts.ServiceName -Force
                $restartState.Done = $true
            }.GetNewClosure()))
            return @($steps)
        }
        'Uninstall' { return @(New-UninstallStepList -Plan $Plan) }
        'Reconfigure' {
            $steps = New-Object System.Collections.ArrayList
            [void]$steps.Add((New-ConfigStep -Plan $Plan))
            # Do-once restart: a running service must still be restarted to load the new config,
            # so the Test only passes when no service is registered or the Action already ran.
            $restartState = @{ Done = $false }
            [void]$steps.Add((New-InstallStep -Name "Restart '$($artifacts.ServiceName)' service" -Test {
                $restartState.Done -or ($null -eq (Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue))
            }.GetNewClosure() -Action {
                Restart-Service -Name $artifacts.ServiceName -Force
                $restartState.Done = $true
            }.GetNewClosure()))
            return @($steps)
        }
        'Service' {
            # Start/Stop/Restart on the same engine. Stop uses Stop-StriimServiceForce (30s timeout +
            # java.exe force-kill for hung yajsw wrappers) - never bare Stop-Service.
            $action = $Plan.Service.ServiceAction
            $steps = New-Object System.Collections.ArrayList
            if ($action -in @('Stop', 'Restart')) {
                [void]$steps.Add((New-InstallStep -Name "Stop '$($artifacts.ServiceName)' service" -Test {
                    Test-StriimServicesStopped -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
                }.GetNewClosure() -Action {
                    Stop-StriimServiceForce -ServiceName $artifacts.ServiceName -InstallPath $iv.InstallPath -NodeType $iv.NodeType
                }.GetNewClosure()))
            }
            if ($action -in @('Start', 'Restart')) {
                [void]$steps.Add((New-InstallStep -Name "Start '$($artifacts.ServiceName)' service" -Test {
                    $svc = Get-Service -Name $artifacts.ServiceName -ErrorAction SilentlyContinue
                    ($null -ne $svc) -and ($svc.Status -eq 'Running')
                }.GetNewClosure() -Action {
                    # Without the keystore the agent starts, fails to authenticate against the
                    # cluster, and the SCM still reports Running - the service looks healthy while
                    # being unusable. Refuse rather than produce that state. This is the common
                    # follow-on from an install where the keystore step was deferred.
                    $jks = Get-ExistingKeystorePath -InstallPath $iv.InstallPath -NodeType $iv.NodeType
                    $pwdFile = Join-Path $iv.InstallPath $artifacts.PwdFile
                    if (-not (($null -ne $jks) -and (Test-Path $pwdFile))) {
                        $ksBat = Join-Path $iv.InstallPath $artifacts.KeystoreScript
                        throw ("Keystore missing ({0} / {1}). The service would start but could not " +
                               "authenticate to cluster '{2}'. Generate it first from an elevated prompt:`n    `"{3}`"" -f
                               $artifacts.JksFile, $artifacts.PwdFile, $iv.ClusterName, $ksBat)
                    }
                    Start-Service -Name $artifacts.ServiceName
                }.GetNewClosure()))
            }
            return @($steps)
        }
    }
    throw "Unknown plan mode '$($Plan.Mode)'."
}

function Invoke-PlanExecution {
    # The Execute + Verify phases. Runs elevated (via -PlanFile relaunch or already-admin).
    param([Parameter(Mandatory)][object]$Plan)
    $iv = $Plan.Interview
    if ($Plan.Mode -eq 'Uninstall') {
        # The install dir is about to be deleted - the transcript lives beside the backup instead.
        Start-UninstallTranscript -BackupRoot $Plan.Uninstall.BackupRoot | Out-Null
    } else {
        if (-not (Test-Path $iv.InstallPath)) { New-Item -ItemType Directory -Force -Path $iv.InstallPath | Out-Null }
        Start-InstallTranscript -InstallPath $iv.InstallPath | Out-Null
    }
    try {
        # The elevated process inherits the launching shell's environment, which can predate a machine-wide
        # Java install (JAVA_HOME/PATH). The Java probes and yajsw's installer JVM read that environment.
        Update-SessionEnvironment
        Write-Log -Level Info -Message "Installer $(Get-InstallerIdentity) - $($script:ScriptPath)"
        # Echo interview answers into the transcript - passwords excluded by construction.
        Write-Log -Level Info -Message ("Plan: mode={0} version={1} path={2} cluster={3} server={4}:{5} service={6} integratedSecurity={7} drivers=[{8}]" -f `
            $Plan.Mode, $iv.Version, $iv.InstallPath, $iv.ClusterName, $iv.ServerAddress, $iv.AuthPort, $iv.InstallService, $iv.IntegratedSecurity, (@($iv.Drivers | ForEach-Object { $_.Key }) -join ','))
        foreach ($w in $Plan.Warnings) { Write-Log -Level Warn -Message "Plan warning: $w" }
        $results = Invoke-StepList -Steps (Get-ExecutionSteps -Plan $Plan) -Mode Execute
        if ($Plan.Mode -eq 'Uninstall') {
            # Nothing to verify - the install is gone. Summarize removals and leave-behinds instead.
            Show-SummaryCard -Results $results
            Show-UninstallSummary -Plan $Plan
        } elseif ($Plan.Mode -eq 'Service') {
            # A service action - just report the step outcome; the sub-menu refreshes the live header.
            Show-SummaryCard -Results $results
        } else {
            $verifyResults = Invoke-StepList -Steps (Get-VerifySteps -Plan $Plan) -Mode Verify
            Show-SummaryCard -Results $results -VerifyResults $verifyResults
            Show-NextSteps -Plan $Plan
        }
    } finally {
        Stop-InstallTranscript
    }
}

function Invoke-PlanHandoff {
    # Already elevated -> run in-process. Otherwise serialize (DPAPI) and relaunch once via UAC.
    param([Parameter(Mandatory)][object]$Plan)
    if (Test-IsAdmin) {
        Invoke-PlanExecution -Plan $Plan
        return
    }
    $planPath = Join-Path $script:WorkingDir 'install-plan.json'
    if ($script:WorkingDirFallback) {
        Write-Log -Level Warn -Message "Script directory is not writable ($($script:ScriptDir)); using $($script:WorkingDir) for the plan and downloads."
    }
    Save-PlanFile -Plan $Plan -Path $planPath
    Write-Log -Level Info -Message 'One UAC prompt follows - the elevated process executes the whole plan unattended.'
    try {
        $exitCode = Invoke-ElevatedExecution -PlanPath $planPath
        if ($exitCode -ne 0) {
            Write-Log -Level Warn -Message "Elevated installer exited with code $exitCode. Check the transcript under <install>\logs."
        }
        if (Test-Path $planPath) { Remove-Item -Path $planPath -Force -ErrorAction SilentlyContinue }
    } catch {
        Write-Log -Level Warn -Message "UAC elevation failed: $($_.Exception.Message)"
        Write-Log -Level Warn -Message "Your install plan was saved to: $planPath"
        Write-Log -Level Warn -Message "Open an already-elevated PowerShell prompt and run:"
        Write-Log -Level Warn -Message "  & '$($script:ScriptPath)' -PlanFile '$planPath'"
    }
}

function Invoke-FreshInstallFlow {
    # The fresh-install path: interview -> plan -> review -> handoff. Reached when no install
    # is detected, or explicitly via maintenance [7] (broken install, second copy, new path).
    # -ExistingInstall: the detected install; choosing its path again switches to a purge-first
    # reinstall plan (with the same pre-removal backup offer as maintenance [4]).
    param([object]$ExistingInstall = $null, [string]$SuggestedPath)
    $interview = Read-InstallInterview -SuggestedPath $SuggestedPath
    $mode = 'Install'
    $backup = $null
    if ($ExistingInstall -and ($interview.InstallPath.TrimEnd('\') -ieq $ExistingInstall.Path.TrimEnd('\'))) {
        Write-Log -Level Warn -Message 'That path holds the detected install - switching to a clean-reinstall plan (purge first, preserving downloads\, logs\, and scripts).'
        $mode = 'Reinstall'
        $backup = New-ConfigBackupChoice -Install $ExistingInstall -FlowName 'reinstall'
    }
    $plan = New-InstallPlan -Interview $interview -Probes (Get-SystemProbes) -Mode $mode -Backup $backup
    Show-PlanReview -Plan $plan
    if (-not (Confirm-UserChoice -Prompt 'Proceed? (approval covers all listed downloads and installs)' -DefaultChoice 'y')) {
        Write-Log -Level Info -Message 'Stopped at plan review. Nothing was changed.'
        return
    }
    Invoke-PlanHandoff -Plan $plan
}

function Invoke-Main {
    if (-not [Environment]::Is64BitOperatingSystem) {
        throw 'Striim requires 64-bit Windows. This system is 32-bit.'
    }
    Show-Header

    # Branch 1: offline bundling utility mode.
    if ($DownloadOnly) {
        if ([string]::IsNullOrWhiteSpace($Version)) { throw '-Version is required with -DownloadOnly (e.g. -Version 5.4.0.6).' }
        if (($Agent -and $Node) -or (-not $Agent -and -not $Node)) { throw 'Specify exactly one of -Agent or -Node with -DownloadOnly.' }
        $nodeType = if ($Agent) { 'A' } else { 'N' }
        Invoke-DownloadOnly -NodeType $nodeType -TargetVersion $Version -DownloadDir $script:DownloadDir
        return
    }

    # Branch 2: elevated execution phase - no re-asked questions; plan file deleted on completion.
    if ($PlanFile) {
        if (-not (Test-IsAdmin)) { throw 'The -PlanFile execution phase must run elevated (it is launched by the wizard via UAC).' }
        # Follow the plan file's directory for downloads so the elevated process reuses the working
        # dir the (possibly non-admin) parent chose - otherwise, when this process re-probes and finds
        # its own dir writable, downloads would scatter into e.g. C:\Windows\System32\downloads.
        $script:WorkingDir  = Split-Path -Parent $PlanFile
        $script:DownloadDir = Resolve-DownloadDir -WorkingDir $script:WorkingDir
        $plan = Read-PlanFile -Path $PlanFile
        try {
            Invoke-PlanExecution -Plan $plan
        } finally {
            Remove-Item -Path $PlanFile -Force -ErrorAction SilentlyContinue
        }
        Read-Host -Prompt 'Press Enter to close this window' | Out-Null
        return
    }

    # Branch 2b: already elevated and a saved plan exists (e.g. prior UAC-blocked attempt).
    # A prior (possibly non-admin) run may have saved the plan beside the script or in the per-user
    # fallback dir - check both so an elevated resume finds it either way.
    $planCandidates = @(
        (Join-Path $script:WorkingDir 'install-plan.json'),
        (Join-Path $script:ScriptDir 'install-plan.json')
    )
    if ($env:LOCALAPPDATA) { $planCandidates += (Join-Path $env:LOCALAPPDATA 'Striim\installer\install-plan.json') }
    $savedPlanPath = $planCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ((Test-IsAdmin) -and $savedPlanPath) {
        Write-Log -Level Info -Message "Found a saved install plan at: $savedPlanPath"
        if (Confirm-UserChoice -Prompt 'Resume from saved plan?' -DefaultChoice 'y') {
            $plan = Read-PlanFile -Path $savedPlanPath
            try {
                Invoke-PlanExecution -Plan $plan
            } finally {
                Remove-Item -Path $savedPlanPath -Force -ErrorAction SilentlyContinue
            }
            Read-Host -Prompt 'Press Enter to close this window' | Out-Null
            return
        }
        Remove-Item -Path $savedPlanPath -Force -ErrorAction SilentlyContinue
    }

    # Branch 3: detect -> maintenance menu (existing install) or interview -> plan -> execute (fresh).
    $installs = @(Find-StriimInstalls)
    if ($installs.Count -gt 0) {
        $install = Select-StriimInstall -Installs $installs
        # A path the user typed that holds no install: go straight to the fresh-install interview
        # with it pre-filled, rather than making them find maintenance option 8.
        if ($null -ne $install -and $install.PSObject.Properties['IsFreshInstallTarget']) {
            Invoke-FreshInstallFlow -SuggestedPath $install.Path
            return
        }
        # $null when the user chose 'enter a path' and then backed out with an empty line.
        if ($null -ne $install) {
            Show-MaintenanceMenu -Install $install
            return
        }
    }
    Write-Log -Level Info -Message 'No existing Striim installation detected - starting the install interview.'
    Invoke-FreshInstallFlow
}
#endregion Main

# ---- entry point ----
if (-not $NoRun) {
    try {
        Invoke-Main
    } catch {
        Write-Log -Level Error -Message $_.Exception.Message
        if ($script:TranscriptPath) { Write-Log -Level Info -Message "Transcript: $script:TranscriptPath" }
        Stop-InstallTranscript
        exit 1
    }
}