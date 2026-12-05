<#
.SYNOPSIS
    HANU SOFTWARE INSTALLER - console installer engine (PowerShell 5.1+).

.DESCRIPTION
    Reads software-list.json, downloads installers from the configured GitHub
    repository (HTTPS only, trusted hosts only), verifies them, and runs them
    one after another. Includes an uninstall menu and a built-in self-test.

.PARAMETER SelfTest
    Runs offline self-tests (no installers needed) and exits.
.PARAMETER UpdateHashes
    Computes SHA-256 and size of the local installer files found next to this
    script and writes them into software-list.json (a .bak copy is kept).
.PARAMETER Elevated
    Set by the launcher after an administrator restart (suppresses the prompt).
.PARAMETER ManifestPath
    Optional path to a different software-list.json.
#>
[CmdletBinding()]
param(
    [switch]$SelfTest,
    [switch]$UpdateHashes,
    [switch]$Elevated,
    [string]$ManifestPath
)

$ErrorActionPreference = 'Stop'

$script:AppName    = 'HANU SOFTWARE INSTALLER'
$script:AppVersion = '1.0.0'
$script:Root = $PSScriptRoot
if ([string]::IsNullOrEmpty($script:Root)) { $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
if ([string]::IsNullOrEmpty($ManifestPath)) { $ManifestPath = Join-Path $script:Root 'software-list.json' }
$script:ManifestPath = $ManifestPath
$script:Manifest     = $null
$script:Software     = @()
$script:Ansi         = $false
$script:IsAdmin      = $false
$script:LogFile      = $null
$script:LogDir       = $null
$script:DownloadDir  = $null
$script:TestInput    = $null
$script:CancelAll    = $false
$script:W            = 56

try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ======================================================================
#  CONSOLE HELPERS
# ======================================================================
$script:NativeCode = @"
using System;
using System.Runtime.InteropServices;
public static class HanuNative {
    [DllImport("kernel32.dll", SetLastError=true)] static extern IntPtr GetStdHandle(int h);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll", SetLastError=true)] static extern bool SetConsoleMode(IntPtr h, uint m);
    public static bool EnableVt() {
        IntPtr h = GetStdHandle(-11);
        uint m;
        if (!GetConsoleMode(h, out m)) return false;
        return SetConsoleMode(h, m | 0x0004);
    }
}
"@

$script:AnsiCodes = @{
    Black = 30; Red = 91; Green = 92; Yellow = 93; Blue = 94; Magenta = 95
    Cyan = 96; White = 97; Gray = 37; DarkGray = 90; DarkCyan = 36
}

function Initialize-Console {
    try { $Host.UI.RawUI.WindowTitle = $script:AppName } catch { }
    $script:Ansi = $false
    try {
        if (-not ('HanuNative' -as [type])) { Add-Type -TypeDefinition $script:NativeCode -ErrorAction Stop }
        $script:Ansi = [HanuNative]::EnableVt()
    } catch { $script:Ansi = $false }
}

function Write-Color {
    param([string]$Text, [string]$Color = 'White', [switch]$NoNewLine)
    if ($script:Ansi) {
        $e = [char]27
        $t = "$e[$($script:AnsiCodes[$Color])m$Text$e[0m"
        if ($NoNewLine) { Write-Host $t -NoNewline } else { Write-Host $t }
    } else {
        if ($NoNewLine) { Write-Host $Text -ForegroundColor $Color -NoNewline }
        else { Write-Host $Text -ForegroundColor $Color }
    }
}

function Write-ProgressLine {
    param([string]$Text)
    $w = 79
    try { $w = [Console]::WindowWidth - 1 } catch { }
    if ($w -lt 20) { $w = 79 }
    if ($Text.Length -gt $w) { $Text = $Text.Substring(0, $w) }
    Write-Host ("`r" + $Text.PadRight($w)) -NoNewline
}

function Read-Input {
    param([string]$Prompt)
    if ($null -ne $script:TestInput) {
        if ($script:TestInput.Count -gt 0) { return [string]($script:TestInput.Dequeue()) }
        return ''
    }
    $v = Read-Host $Prompt
    if ($null -eq $v) { return '' }
    return [string]$v
}

function Test-CancelKey {
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::Escape) { return $true }
            if ($k.Key -eq [ConsoleKey]::C -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) { return $true }
        }
    } catch { }
    return $false
}

function Format-Bytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Format-Elapsed {
    param([TimeSpan]$Span)
    return ('{0:00}:{1:00}' -f [int][Math]::Floor($Span.TotalMinutes), $Span.Seconds)
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ======================================================================
#  LOGGING
# ======================================================================
function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    if ([string]::IsNullOrEmpty($script:LogFile)) { return }
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level.PadRight(5), $Message
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
}

# ======================================================================
#  MANIFEST
# ======================================================================
function Get-Opt {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

# Always assign the result:  $a = Get-OptArray $obj 'name'   (never wrap in @())
function Get-OptArray {
    param($Object, [string]$Name)
    $v = Get-Opt $Object $Name
    if ($null -eq $v) { return , @() }
    return , @($v)
}

function Get-Setting {
    param([string]$Name, $Default = $null)
    return (Get-Opt $script:Manifest.settings $Name $Default)
}

function Test-RelativeRepoPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if ($Path -match '^[\\/]' -or $Path.Contains(':') -or $Path.Contains('\')) { return $false }
    foreach ($seg in $Path.Split('/')) {
        if ($seg -eq '' -or $seg -match '^\.+$') { return $false }
        if ($seg -notmatch '^[A-Za-z0-9._()\- ]+$') { return $false }
    }
    return $true
}

function Read-Manifest {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Manifest not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    try { $m = $raw | ConvertFrom-Json } catch { throw "software-list.json is not valid JSON: $($_.Exception.Message)" }

    $errs = @()
    if ((Get-Opt $m 'schemaVersion') -ne 1) { $errs += 'schemaVersion must be 1.' }
    $base = [string](Get-Opt (Get-Opt $m 'repository') 'rawBaseUrl' '')
    if ($base -notmatch '^https://[^/]+/.*/$') { $errs += 'repository.rawBaseUrl must be an https URL ending with "/".' }
    if ($null -eq (Get-Opt $m 'settings')) { $errs += 'settings section is missing.' }

    $list = Get-OptArray $m 'software'
    if ($list.Count -lt 1) { $errs += 'software list is empty.' }
    $ids = @{}
    $n = 0
    foreach ($s in $list) {
        $n++
        $tag = "software[$n]"
        $id = [string](Get-Opt $s 'id' '')
        if ($id -notmatch '^[a-z0-9\-]+$') { $errs += "$tag id must be lowercase letters, digits, hyphens." }
        elseif ($ids.ContainsKey($id)) { $errs += "$tag duplicate id '$id'." }
        else { $ids[$id] = $true }
        if ([string]::IsNullOrWhiteSpace([string](Get-Opt $s 'name' ''))) { $errs += "$tag name is missing." }
        if (-not (Test-RelativeRepoPath ([string](Get-Opt $s 'path' '')))) { $errs += "$tag path is not a safe relative path using '/'." }
        $mode = ([string](Get-Opt $s 'installMode' 'interactive')).ToLowerInvariant()
        if ($mode -ne 'silent' -and $mode -ne 'interactive') { $errs += "$tag installMode must be 'silent' or 'interactive'." }
        if ($mode -eq 'silent' -and [string]::IsNullOrWhiteSpace([string](Get-Opt $s 'silentArgs' ''))) { $errs += "$tag installMode is silent but silentArgs is empty." }
        foreach ($an in @('silentArgs', 'interactiveArgs')) {
            if ([string](Get-Opt $s $an '') -match '[\x00-\x08\x0A-\x1F]') { $errs += "$tag $an contains control characters." }
        }
        $sha = [string](Get-Opt $s 'sha256' '')
        if ($sha -ne '' -and $sha -notmatch '^[0-9a-fA-F]{64}$') { $errs += "$tag sha256 must be 64 hex characters or null." }
        $du = [string](Get-Opt $s 'downloadUrl' '')
        if ($du -ne '' -and $du -notmatch '^https://') { $errs += "$tag downloadUrl must be https." }
        foreach ($rx in (Get-OptArray $s 'uninstallMatch')) {
            try { [void][regex]::new([string]$rx) } catch { $errs += "$tag uninstallMatch has an invalid regex: $rx" }
        }
        foreach ($c in (Get-OptArray $s 'successExitCodes')) {
            if ($c -isnot [int] -and $c -isnot [long]) { $errs += "$tag successExitCodes must be integers." }
        }
        foreach ($af in (Get-OptArray $s 'additionalFiles')) {
            if (-not (Test-RelativeRepoPath ([string](Get-Opt $af 'path' '')))) { $errs += "$tag additionalFiles has an unsafe path." }
            $adu = [string](Get-Opt $af 'downloadUrl' '')
            if ($adu -ne '' -and $adu -notmatch '^https://') { $errs += "$tag additionalFiles downloadUrl must be https." }
        }
        $ar = Get-Opt $s 'archive'
        if ($null -ne $ar) {
            $arp = [string](Get-Opt $ar 'path' '')
            if (-not (Test-RelativeRepoPath $arp) -or -not $arp.ToLowerInvariant().EndsWith('.zip')) { $errs += "$tag archive.path must be a safe relative .zip path." }
            $ardu = [string](Get-Opt $ar 'downloadUrl' '')
            if ($ardu -ne '' -and $ardu -notmatch '^https://') { $errs += "$tag archive.downloadUrl must be https." }
        }
    }
    if ($errs.Count -gt 0) { throw ("Manifest validation failed:`n - " + ($errs -join "`n - ")) }
    return $m
}

function Get-SoftwareList {
    $items = @()
    foreach ($s in (Get-OptArray $script:Manifest 'software')) {
        if ([bool](Get-Opt $s 'enabled' $true)) { $items += $s }
    }
    return , $items
}

function Initialize-Paths {
    $dl  = [Environment]::ExpandEnvironmentVariables([string](Get-Setting 'downloadDirectory' '%LOCALAPPDATA%\HanuInstaller\Downloads'))
    $lg  = [Environment]::ExpandEnvironmentVariables([string](Get-Setting 'logDirectory' '%LOCALAPPDATA%\HanuInstaller\Logs'))
    foreach ($d in @($dl, $lg)) {
        if (-not [IO.Path]::IsPathRooted($d)) { throw "Directory setting must be an absolute path: $d" }
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    $script:DownloadDir = $dl
    $script:LogDir = $lg
    $script:LogFile = Join-Path $lg ('Hanu-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Write-Log ("=== {0} {1} started. User={2} Admin={3} PS={4} Manifest={5} ===" -f $script:AppName, $script:AppVersion, $env:USERNAME, $script:IsAdmin, $PSVersionTable.PSVersion, $script:ManifestPath)
}

# ======================================================================
#  URL SAFETY + DOWNLOAD
# ======================================================================
function Assert-TrustedUrl {
    param([string]$Url)
    try { $uri = [Uri]$Url } catch { throw "Invalid URL: $Url" }
    if ($uri.Scheme -ne 'https') { throw "Blocked: only HTTPS downloads are allowed ($Url)" }
    $hosts = @()
    foreach ($h in (Get-OptArray $script:Manifest.settings 'trustedHosts')) { $hosts += ([string]$h).ToLowerInvariant() }
    if ($hosts -notcontains $uri.Host.ToLowerInvariant()) { throw "Blocked: host '$($uri.Host)' is not in settings.trustedHosts." }
}

function Get-ItemUrl {
    param([string]$RelPath, [string]$Override)
    if (-not [string]::IsNullOrWhiteSpace($Override)) { $u = $Override }
    else {
        if (-not (Test-RelativeRepoPath $RelPath)) { throw "Unsafe repository path: $RelPath" }
        $segs = @()
        foreach ($seg in $RelPath.Split('/')) { $segs += [Uri]::EscapeDataString($seg) }
        $u = ([string]$script:Manifest.repository.rawBaseUrl) + ($segs -join '/')
    }
    Assert-TrustedUrl $u
    return $u
}

function Get-WebErrorInfo {
    param($WebEx)
    $code = 0
    if ($WebEx.Response) { try { $code = [int]$WebEx.Response.StatusCode } catch { } }
    $info = @{ Text = $WebEx.Message; Fatal = $false }
    if ($code -eq 404) {
        $info.Text = 'HTTP 404: file not found in the repository. Upload it to the expected path or fix the path in software-list.json.'
        $info.Fatal = $true
    } elseif ($code -eq 401 -or $code -eq 403) {
        $info.Text = "HTTP ${code}: access denied (private repository, or GitHub is blocking the request)."
        $info.Fatal = $true
    } elseif ($code -eq 429) {
        $info.Text = 'HTTP 429: too many requests (GitHub rate limit). Try again later.'
    } elseif ($code -ge 500) {
        $info.Text = "HTTP ${code}: server error. Try again later."
    } elseif ($WebEx.Status -eq [System.Net.WebExceptionStatus]::Timeout) {
        $info.Text = 'The connection timed out.'
    } elseif ($WebEx.Status -eq [System.Net.WebExceptionStatus]::NameResolutionFailure -or
             $WebEx.Status -eq [System.Net.WebExceptionStatus]::ConnectFailure) {
        $info.Text = 'Cannot reach the server. Check the internet connection, proxy or firewall.'
    }
    return $info
}

function Get-RemoteLength {
    param([string]$Url)
    $resp = $null
    try {
        Assert-TrustedUrl $Url
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'HEAD'
        $req.Timeout = 10000
        $req.UserAgent = "HanuInstaller/$($script:AppVersion)"
        $resp = $req.GetResponse()
        Assert-TrustedUrl $resp.ResponseUri.AbsoluteUri
        return [long]$resp.ContentLength
    } catch { return [long]-1 }
    finally { if ($null -ne $resp) { $resp.Close() } }
}

function Show-DownloadLine {
    param([long]$Got, [long]$Total, [double]$Speed)
    if ($Total -gt 0) {
        $pct = [int][Math]::Floor(100.0 * $Got / $Total)
        $barW = 24
        $fill = [int][Math]::Floor($barW * $pct / 100)
        $bar = ('#' * $fill) + ('.' * ($barW - $fill))
        $t = '  [{0}] {1,3}%  {2} / {3}  {4}/s' -f $bar, $pct, (Format-Bytes $Got), (Format-Bytes $Total), (Format-Bytes $Speed)
    } else {
        $t = '  Downloaded {0}  {1}/s  (total size unknown)' -f (Format-Bytes $Got), (Format-Bytes $Speed)
    }
    Write-ProgressLine $t
}

function Invoke-HanuDownload {
    param([string]$Url, [string]$Destination, [string]$Sha256 = '', $SizeBytes = $null)
    $result = @{ Ok = $false; Error = ''; Cancelled = $false; Fatal = $false; Verified = 'none' }
    $part = $Destination + '.part'
    $resp = $null; $in = $null; $out = $null
    try {
        Assert-TrustedUrl $Url
        $dir = Split-Path -Parent $Destination
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }

        $timeoutMs = [int](Get-Setting 'downloadTimeoutSec' 60) * 1000
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.UserAgent = "HanuInstaller/$($script:AppVersion)"
        $req.Timeout = $timeoutMs
        $req.ReadWriteTimeout = $timeoutMs
        $req.AllowAutoRedirect = $true
        $req.MaximumAutomaticRedirections = 5
        $resp = $req.GetResponse()
        Assert-TrustedUrl $resp.ResponseUri.AbsoluteUri

        $total = [long]$resp.ContentLength
        $in = $resp.GetResponseStream()
        $out = New-Object System.IO.FileStream($part, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $buf = New-Object byte[] 81920
        $got = [long]0
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $lastUi = -1000; $lastBytes = [long]0; $lastT = [long]0; $speed = 0.0

        while ($true) {
            $n = $in.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $out.Write($buf, 0, $n)
            $got += $n
            $now = $sw.ElapsedMilliseconds
            if (($now - $lastUi) -ge 250) {
                $dt = ($now - $lastT) / 1000.0
                if ($dt -gt 0) {
                    $inst = ($got - $lastBytes) / $dt
                    if ($speed -eq 0) { $speed = $inst } else { $speed = (0.7 * $speed) + (0.3 * $inst) }
                }
                $lastBytes = $got; $lastT = $now; $lastUi = $now
                Show-DownloadLine -Got $got -Total $total -Speed $speed
                if (Test-CancelKey) { throw (New-Object System.OperationCanceledException('Cancelled by user.')) }
            }
        }
        $out.Flush(); $out.Dispose(); $out = $null
        $in.Dispose(); $in = $null

        $avg = 0.0
        if ($sw.Elapsed.TotalSeconds -gt 0) { $avg = $got / $sw.Elapsed.TotalSeconds }
        Show-DownloadLine -Got $got -Total $(if ($total -gt 0) { $total } else { 0 }) -Speed $avg
        Write-Host ''

        if ($total -gt 0 -and $got -ne $total) { throw "Incomplete download ($got of $total bytes)." }
        if ($got -le 0) { throw 'The downloaded file is empty.' }
        if ($null -ne $SizeBytes -and "$SizeBytes" -ne '') {
            if ($got -ne [long]$SizeBytes) { throw "Size mismatch: expected $SizeBytes bytes, received $got." }
            $result.Verified = 'size'
        }
        if (-not [string]::IsNullOrEmpty($Sha256)) {
            $h = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash
            if ($h -ne $Sha256) { throw "SHA-256 mismatch. Expected $Sha256 but got $h." }
            $result.Verified = 'sha256'
        }
        Move-Item -LiteralPath $part -Destination $Destination -Force
        $result.Ok = $true
    }
    catch {
        Write-Host ''
        $ex = $_.Exception
        while ($null -ne $ex.InnerException -and -not ($ex -is [System.Net.WebException]) -and -not ($ex -is [System.OperationCanceledException])) {
            $ex = $ex.InnerException
        }
        if ($ex -is [System.OperationCanceledException]) {
            $result.Cancelled = $true; $result.Error = 'Cancelled by user.'
        } elseif ($ex -is [System.Net.WebException]) {
            $wi = Get-WebErrorInfo $ex
            $result.Error = $wi.Text; $result.Fatal = $wi.Fatal
        } else {
            $result.Error = $_.Exception.Message
        }
    }
    finally {
        if ($null -ne $out) { $out.Dispose() }
        if ($null -ne $in) { $in.Dispose() }
        if ($null -ne $resp) { $resp.Close() }
        if (-not $result.Ok -and (Test-Path -LiteralPath $part)) { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
    }
    return $result
}

# ======================================================================
#  LOCAL FILE VERIFICATION + PAYLOAD RESOLUTION
# ======================================================================
function New-FileSpec {
    param($Obj, [string]$Rel)
    return @{
        Rel  = $Rel
        Url  = [string](Get-Opt $Obj 'downloadUrl' '')
        Sha  = [string](Get-Opt $Obj 'sha256' '')
        Size = (Get-Opt $Obj 'sizeBytes' $null)
    }
}

function Test-LocalFile {
    param([string]$Path, $Spec, [string]$Url = '')
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Valid = $false; Reason = 'missing'; Verified = 'none' } }
    $len = (Get-Item -LiteralPath $Path).Length
    if ($len -le 0) { return @{ Valid = $false; Reason = 'file is empty'; Verified = 'none' } }
    $hasSize = ($null -ne $Spec.Size -and "$($Spec.Size)" -ne '')
    if ($hasSize -and $len -ne [long]$Spec.Size) {
        return @{ Valid = $false; Reason = "size $len differs from expected $($Spec.Size)"; Verified = 'none' }
    }
    if (-not [string]::IsNullOrEmpty($Spec.Sha)) {
        $h = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
        if ($h -ne $Spec.Sha) { return @{ Valid = $false; Reason = 'SHA-256 does not match the manifest'; Verified = 'none' } }
        return @{ Valid = $true; Reason = 'ok'; Verified = 'sha256' }
    }
    if ($hasSize) { return @{ Valid = $true; Reason = 'ok'; Verified = 'size' } }
    if ($Url -ne '') {
        $rl = Get-RemoteLength $Url
        if ($rl -gt 0) {
            if ($rl -eq $len) { return @{ Valid = $true; Reason = 'ok'; Verified = 'size' } }
            return @{ Valid = $false; Reason = "size $len differs from the file on GitHub ($rl)"; Verified = 'none' }
        }
    }
    return @{ Valid = $true; Reason = 'ok (could not compare with GitHub)'; Verified = 'none' }
}

function Get-VerifiedFile {
    param($Spec, [string[]]$BaseDirs = $null)
    if ($null -eq $BaseDirs -or $BaseDirs.Count -eq 0) { $BaseDirs = @($script:Root, $script:DownloadDir) }
    $rel = ([string]$Spec.Rel).Replace('/', '\')
    $url = Get-ItemUrl $Spec.Rel $Spec.Url
    $r = @{ Ok = $false; Path = ''; Verified = 'none'; Error = ''; Cancelled = $false; Retryable = $false; Source = '' }

    foreach ($b in $BaseDirs) {
        $cand = Join-Path $b $rel
        if (Test-Path -LiteralPath $cand -PathType Leaf) {
            $t = Test-LocalFile -Path $cand -Spec $Spec -Url $url
            if ($t.Valid) {
                Write-Color ("  [OK] Using existing local file ({0}): {1}" -f $t.Verified, $cand) Green
                Write-Log "Local file accepted: $cand verified=$($t.Verified)"
                $r.Ok = $true; $r.Path = $cand; $r.Verified = $t.Verified; $r.Source = 'local'
                return $r
            }
            Write-Color ("  [WARN] Existing file rejected ({0}): {1}" -f $t.Reason, $cand) Yellow
            Write-Log "Local file rejected: $cand reason=$($t.Reason)" 'WARN'
        }
    }

    $dest = Join-Path $BaseDirs[$BaseDirs.Count - 1] $rel
    $attempts = [int](Get-Setting 'maxDownloadRetries' 2) + 1
    $delay = [int](Get-Setting 'retryDelaySec' 3)
    for ($i = 1; $i -le $attempts; $i++) {
        Write-Color ("  Downloading (attempt {0}/{1})  [Esc = cancel]" -f $i, $attempts) Gray
        Write-Color ("  {0}" -f $url) DarkGray
        Write-Log "Download attempt $i/$attempts $url -> $dest"
        $d = Invoke-HanuDownload -Url $url -Destination $dest -Sha256 $Spec.Sha -SizeBytes $Spec.Size
        if ($d.Ok) {
            Write-Color ("  [OK] Download complete, verified: {0}" -f $d.Verified) Green
            Write-Log "Download OK verified=$($d.Verified)"
            $r.Ok = $true; $r.Path = $dest; $r.Verified = $d.Verified; $r.Source = 'download'
            return $r
        }
        $r.Error = $d.Error
        Write-Color ("  [FAIL] {0}" -f $d.Error) Red
        Write-Log "Download failed: $($d.Error)" 'ERROR'
        if ($d.Cancelled) { $r.Cancelled = $true; return $r }
        if ($d.Fatal) { break }
        if ($i -lt $attempts) {
            Write-Color ("  Retrying in {0} s ..." -f $delay) Yellow
            Start-Sleep -Seconds $delay
        }
    }
    $r.Retryable = $true
    return $r
}

function Expand-ItemArchive {
    param([string]$Zip, [string]$DestDir)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zi = Get-Item -LiteralPath $Zip
    $stamp = '{0}|{1}' -f $zi.Length, $zi.LastWriteTimeUtc.Ticks
    $marker = Join-Path $DestDir '.hanu-extracted'
    if ((Test-Path -LiteralPath $marker) -and ((Get-Content -LiteralPath $marker -Raw).Trim() -eq $stamp)) {
        Write-Color '  [OK] Package already extracted.' Green
        return
    }
    Write-Color ("  Extracting package to {0} ..." -f $DestDir) Gray
    if (-not (Test-Path -LiteralPath $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }
    $destFull = [IO.Path]::GetFullPath($DestDir).TrimEnd('\') + '\'
    $za = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($e in $za.Entries) {
            $target = [IO.Path]::GetFullPath((Join-Path $DestDir $e.FullName))
            if (-not $target.StartsWith($destFull, [StringComparison]::OrdinalIgnoreCase)) { throw "Unsafe path inside archive: $($e.FullName)" }
            if ($e.FullName.EndsWith('/') -or $e.FullName.EndsWith('\')) {
                if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            } else {
                $parent = Split-Path -Parent $target
                if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
                [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $target, $true)
            }
        }
    } finally { $za.Dispose() }
    Set-Content -LiteralPath $marker -Value $stamp -Encoding ASCII
    Write-Color '  [OK] Extraction complete.' Green
}

function Get-ItemPayload {
    param($Item)
    $path = [string](Get-Opt $Item 'path' '')
    $rel = $path.Replace('/', '\')
    $archive = Get-Opt $Item 'archive'
    $extras = Get-OptArray $Item 'additionalFiles'
    $res = @{ Ok = $false; MainFile = ''; MainVerified = 'none'; Error = ''; Cancelled = $false; Retryable = $false }

    if ($null -ne $archive) {
        $spec = New-FileSpec $archive ([string](Get-Opt $archive 'path' ''))
        $r = Get-VerifiedFile -Spec $spec
        if (-not $r.Ok) { $res.Error = $r.Error; $res.Cancelled = $r.Cancelled; $res.Retryable = $r.Retryable; return $res }
        $dir = Join-Path $script:DownloadDir (Split-Path -Parent $rel)
        try { Expand-ItemArchive -Zip $r.Path -DestDir $dir }
        catch { $res.Error = "Extraction failed: $($_.Exception.Message)"; return $res }
        $main = Join-Path $script:DownloadDir $rel
        if (-not (Test-Path -LiteralPath $main -PathType Leaf)) { $res.Error = "The package did not contain $path"; return $res }
        $res.Ok = $true; $res.MainFile = $main; $res.MainVerified = $r.Verified
        return $res
    }

    $bases = $null
    if ($extras.Count -gt 0) {
        if (Test-Path -LiteralPath (Join-Path $script:Root $rel) -PathType Leaf) { $bases = @($script:Root) }
        else { $bases = @($script:DownloadDir) }
    }
    $r = Get-VerifiedFile -Spec (New-FileSpec $Item $path) -BaseDirs $bases
    if (-not $r.Ok) { $res.Error = $r.Error; $res.Cancelled = $r.Cancelled; $res.Retryable = $r.Retryable; return $res }
    $res.MainFile = $r.Path; $res.MainVerified = $r.Verified
    foreach ($af in $extras) {
        $r2 = Get-VerifiedFile -Spec (New-FileSpec $af ([string](Get-Opt $af 'path' ''))) -BaseDirs $bases
        if (-not $r2.Ok) { $res.Error = $r2.Error; $res.Cancelled = $r2.Cancelled; $res.Retryable = $r2.Retryable; return $res }
    }
    $res.Ok = $true
    return $res
}

function Get-SignatureInfo {
    param([string]$File)
    try {
        $s = Get-AuthenticodeSignature -LiteralPath $File
        $who = ''
        if ($s.SignerCertificate) { $who = ($s.SignerCertificate.Subject -replace '^.*?CN=([^,]+).*$', '$1') }
        return @{ Status = [string]$s.Status; Signer = $who }
    } catch { return @{ Status = 'Unknown'; Signer = '' } }
}

# ======================================================================
#  PROCESS WAITING
# ======================================================================
function Add-Descendants {
    param([hashtable]$Known, [datetime]$Since, [string[]]$Ignore)
    try { $all = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, CreationDate -ErrorAction Stop) }
    catch { return }
    $changed = $true
    while ($changed) {
        $changed = $false
        foreach ($p in $all) {
            $pid2 = [int]$p.ProcessId
            if ($Known.ContainsKey($pid2)) { continue }
            if (-not $Known.ContainsKey([int]$p.ParentProcessId)) { continue }
            if ($null -ne $p.CreationDate -and $p.CreationDate -lt $Since) { continue }
            $nm = ([string]$p.Name -replace '\.exe$', '').ToLowerInvariant()
            if ($Ignore -contains $nm) { continue }
            $Known[$pid2] = $nm
            $changed = $true
        }
    }
}

function Wait-InstallerProcess {
    param(
        [System.Diagnostics.Process]$Process,
        [bool]$FollowChildren = $false,
        [int]$TimeoutMinutes = 60,
        [bool]$Quiet = $false
    )
    $r = @{ ExitCode = $null; Stopped = $false; Elapsed = [TimeSpan]::Zero }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $known = @{}
    $known[[int]$Process.Id] = $Process.ProcessName
    $ignore = @()
    foreach ($n in (Get-OptArray $script:Manifest.settings 'ignoreChildProcessNames')) { $ignore += ([string]$n).ToLowerInvariant() }
    $since = Get-Date
    try { $since = $Process.StartTime } catch { }
    $spin = @('|', '/', '-', '\'); $si = 0; $lastScan = -5000; $nextTimeout = $TimeoutMinutes

    while ($true) {
        if ($FollowChildren -and (($sw.ElapsedMilliseconds - $lastScan) -ge 2000)) {
            Add-Descendants -Known $known -Since $since -Ignore $ignore
            $lastScan = $sw.ElapsedMilliseconds
        }
        $alive = @()
        foreach ($id in @($known.Keys)) {
            if ($id -eq [int]$Process.Id) {
                if (-not $Process.HasExited) { $alive += $Process.ProcessName }
            } else {
                $pp = Get-Process -Id $id -ErrorAction SilentlyContinue
                if ($pp) { $alive += $pp.ProcessName }
            }
        }
        if ($alive.Count -eq 0) { break }

        if (-not $Quiet) {
            $names = (@($alive | Select-Object -Unique) -join ', ')
            Write-ProgressLine ("  {0} Installing...  elapsed {1}  running: {2}   [Esc = stop waiting]" -f $spin[$si % 4], (Format-Elapsed $sw.Elapsed), $names)
            $si++
        }
        if (Test-CancelKey) {
            Write-Host ''
            $a = Read-Input '  Stop waiting and cancel the remaining installations? The running installer is NOT closed. [Y/N]'
            if ($a.Trim().ToUpperInvariant() -eq 'Y') { $r.Stopped = $true; break }
        }
        if ($sw.Elapsed.TotalMinutes -ge $nextTimeout) {
            Write-Host ''
            $a = Read-Input ("  Still running after {0} minutes. Keep waiting? [Y/N]" -f $nextTimeout)
            if ($a.Trim().ToUpperInvariant() -eq 'Y') { $nextTimeout += $TimeoutMinutes }
            else { $r.Stopped = $true; break }
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $Quiet) { Write-ProgressLine ''; Write-Host '' }
    $r.Elapsed = $sw.Elapsed
    if (-not $r.Stopped) { try { $Process.WaitForExit(); $r.ExitCode = $Process.ExitCode } catch { $r.ExitCode = $null } }
    return $r
}

# ======================================================================
#  INSTALLATION
# ======================================================================
function Install-One {
    param($Item, [int]$Index, [int]$Total)
    $name = [string]$Item.name
    $res = @{ Id = [string]$Item.id; Name = $name; Status = 'FAILED'; Detail = ''; Retryable = $false; Seconds = 0; Item = $Item }

    Write-Host ''
    Write-Color ('-' * $script:W) DarkGray
    Write-Color (' [{0}/{1}] {2}' -f $Index, $Total, $name) Cyan
    Write-Color ('-' * $script:W) DarkGray
    Write-Log "BEGIN $name"

    try {
        if ([bool](Get-Opt $Item 'requiresAdmin' $true) -and -not $script:IsAdmin) {
            $res.Status = 'SKIPPED'
            $res.Detail = 'Needs Administrator. Restart the tool as Administrator and try again.'
            Write-Color ('  [SKIP] ' + $res.Detail) Yellow
            Write-Log "SKIPPED $name : $($res.Detail)" 'WARN'
            return $res
        }

        Write-Color '  Step 1/2: Locate / download installer' Gray
        $pl = Get-ItemPayload $Item
        if (-not $pl.Ok) {
            if ($pl.Cancelled) { $res.Status = 'CANCELLED'; $script:CancelAll = $true }
            else { $res.Status = 'FAILED-DOWNLOAD'; $res.Retryable = [bool]$pl.Retryable }
            $res.Detail = $pl.Error
            Write-Log "END $name status=$($res.Status) $($res.Detail)" 'ERROR'
            return $res
        }
        $file = $pl.MainFile

        if ([bool](Get-Setting 'requireSha256' $false) -and $pl.MainVerified -ne 'sha256') {
            $res.Status = 'BLOCKED'
            $res.Detail = 'settings.requireSha256 is on, but no verified SHA-256 is configured for this installer.'
            Write-Color ('  [BLOCKED] ' + $res.Detail) Red
            Write-Log "BLOCKED $name : $($res.Detail)" 'ERROR'
            return $res
        }
        if ($pl.MainVerified -ne 'sha256') {
            Write-Color '  [WARN] No SHA-256 verified for this installer (integrity checked by size only). Run: HanuInstaller.ps1 -UpdateHashes' Yellow
        }
        $sig = Get-SignatureInfo $file
        Write-Log "Signature: $($sig.Status) $($sig.Signer)"
        if ($sig.Status -eq 'Valid') { Write-Color ("  Digital signature: Valid ({0})" -f $sig.Signer) Gray }
        else { Write-Color ("  Digital signature: {0}" -f $sig.Status) Yellow }
        if ([bool](Get-Setting 'requireValidSignature' $false) -and $sig.Status -ne 'Valid') {
            $res.Status = 'BLOCKED'
            $res.Detail = "settings.requireValidSignature is on, signature status is $($sig.Status)."
            Write-Color ('  [BLOCKED] ' + $res.Detail) Red
            Write-Log "BLOCKED $name : $($res.Detail)" 'ERROR'
            return $res
        }

        $mode = ([string](Get-Opt $Item 'installMode' 'interactive')).ToLowerInvariant()
        if ($mode -eq 'silent') { $argText = [string](Get-Opt $Item 'silentArgs' '') }
        else { $argText = [string](Get-Opt $Item 'interactiveArgs' '') }
        $argText = $argText.Replace('{FILEDIR}', (Split-Path -Parent $file))

        Write-Color ("  Step 2/2: Running installer ({0} mode)" -f $mode) Gray
        if ($mode -eq 'interactive') { Write-Color '  The setup wizard will open. Complete it to continue.' Gray }
        Write-Log "Start: $file args=[$argText] mode=$mode"

        $sp = @{ FilePath = $file; WorkingDirectory = (Split-Path -Parent $file); PassThru = $true }
        if ($argText.Trim().Length -gt 0) { $sp.ArgumentList = $argText }
        $proc = Start-Process @sp
        $null = $proc.Handle

        $w = Wait-InstallerProcess -Process $proc -FollowChildren ([bool](Get-Opt $Item 'waitForChildProcesses' $false)) -TimeoutMinutes ([int](Get-Setting 'installTimeoutMinutes' 60))
        if ($w.Stopped) {
            $res.Status = 'STOPPED-WAITING'
            $res.Detail = 'You stopped waiting. The installer may still be running.'
            $script:CancelAll = $true
            Write-Color ('  [STOP] ' + $res.Detail) Yellow
            Write-Log "END $name STOPPED-WAITING" 'WARN'
            return $res
        }

        $codes = @()
        foreach ($c in (Get-OptArray $Item 'successExitCodes')) { $codes += [int]$c }
        if ($codes.Count -eq 0) { $codes = @(0, 1641, 3010) }
        $ec = $w.ExitCode
        if ($null -ne $ec -and ($codes -contains [int]$ec)) {
            $res.Status = 'SUCCESS'
            $res.Detail = 'Exit code {0}.' -f $ec
            if ($ec -eq 3010 -or $ec -eq 1641) { $res.Detail += ' A restart is required to finish.' }
            Write-Color ('  [ OK ] {0} finished. {1}' -f $name, $res.Detail) Green
            Write-Log "END $name SUCCESS exit=$ec elapsed=$(Format-Elapsed $w.Elapsed)"
        } else {
            $res.Status = 'FAILED-INSTALL'
            $res.Detail = 'Installer returned exit code {0} (setup may have been cancelled or failed).' -f $ec
            Write-Color ('  [FAIL] ' + $res.Detail) Red
            Write-Log "END $name FAILED-INSTALL exit=$ec" 'ERROR'
        }
        return $res
    }
    catch {
        $res.Status = 'FAILED-INSTALL'
        $res.Detail = $_.Exception.Message
        Write-Color ('  [FAIL] ' + $res.Detail) Red
        Write-Log "END $name EXCEPTION $($_.Exception.Message)" 'ERROR'
        return $res
    }
}

function Invoke-PauseBetween {
    param([string]$NextName, [int]$Seconds)
    if ($Seconds -le 0 -or $null -ne $script:TestInput) { return 'continue' }
    Write-Host ''
    Write-Color ('  Next: ' + $NextName) Yellow
    Write-Color '  [Enter] start now    [S] skip it    [Q] cancel the rest' Gray
    $deadline = (Get-Date).AddSeconds($Seconds)
    $action = 'continue'
    while ((Get-Date) -lt $deadline) {
        $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
        Write-ProgressLine ('  Starting in {0} s ...' -f $left)
        try {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::Enter) { break }
                if ($k.Key -eq [ConsoleKey]::S) { $action = 'skip'; break }
                if ($k.Key -eq [ConsoleKey]::Q -or $k.Key -eq [ConsoleKey]::Escape) { $action = 'cancel'; break }
                if ($k.Key -eq [ConsoleKey]::C -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) { $action = 'cancel'; break }
            }
        } catch { }
        Start-Sleep -Milliseconds 100
    }
    Write-ProgressLine ''
    Write-Host ''
    return $action
}

function Show-Summary {
    param($Results)
    Write-Host ''
    Write-Color ('=' * $script:W) Cyan
    Write-Color '  INSTALLATION SUMMARY' White
    Write-Color ('=' * $script:W) Cyan
    foreach ($r in $Results) {
        $tag = '[FAIL]'; $col = 'Red'
        if ($r.Status -eq 'SUCCESS') { $tag = '[ OK ]'; $col = 'Green' }
        elseif ($r.Status -eq 'SKIPPED') { $tag = '[SKIP]'; $col = 'Yellow' }
        elseif ($r.Status -eq 'CANCELLED' -or $r.Status -eq 'STOPPED-WAITING') { $tag = '[STOP]'; $col = 'Yellow' }
        Write-Color (' {0} {1} {2}' -f $tag, $r.Name.PadRight(28), $r.Status) $col
        if ($r.Detail) { Write-Color ('        ' + $r.Detail) DarkGray }
        Write-Log ("RESULT {0} = {1} {2}" -f $r.Name, $r.Status, $r.Detail)
    }
    Write-Color ('=' * $script:W) Cyan
    Write-Color (' Log file: ' + $script:LogFile) DarkGray
}

function Invoke-InstallQueue {
    param($Items)
    $queue = @($Items)
    while ($true) {
        $script:CancelAll = $false
        $results = @()
        $old = $false
        try { $old = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true } catch { }
        try {
            $n = $queue.Count; $i = 0
            foreach ($it in $queue) {
                $i++
                if ($script:CancelAll) {
                    $results += @{ Id = [string]$it.id; Name = [string]$it.name; Status = 'CANCELLED'; Detail = 'Cancelled before start.'; Retryable = $false; Seconds = 0; Item = $it }
                    continue
                }
                if ($i -gt 1) {
                    $act = Invoke-PauseBetween -NextName ([string]$it.name) -Seconds ([int](Get-Setting 'pauseBetweenInstallsSec' 5))
                    if ($act -eq 'cancel') {
                        $script:CancelAll = $true
                        $results += @{ Id = [string]$it.id; Name = [string]$it.name; Status = 'CANCELLED'; Detail = 'Cancelled by user.'; Retryable = $false; Seconds = 0; Item = $it }
                        continue
                    }
                    if ($act -eq 'skip') {
                        $results += @{ Id = [string]$it.id; Name = [string]$it.name; Status = 'SKIPPED'; Detail = 'Skipped by user.'; Retryable = $false; Seconds = 0; Item = $it }
                        continue
                    }
                }
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $r = Install-One -Item $it -Index $i -Total $n
                $r.Seconds = [int]$sw.Elapsed.TotalSeconds
                $results += $r
            }
        } finally {
            try { [Console]::TreatControlCAsInput = $old } catch { }
        }
        Show-Summary $results
        $failed = @($results | Where-Object { $_.Retryable })
        if ($failed.Count -eq 0) { break }
        $a = Read-Input (' Retry {0} failed item(s)? [Y/N]' -f $failed.Count)
        if ($a.Trim().ToUpperInvariant() -ne 'Y') { break }
        $queue = @($failed | ForEach-Object { $_.Item })
    }
}

# ======================================================================
#  SELECTION PARSING
# ======================================================================
function ConvertTo-Selection {
    param([string]$InputText, [int]$Max)
    $out = @{ Ok = $false; Indexes = @(); Error = '' }
    if ([string]::IsNullOrWhiteSpace($InputText)) { $out.Error = 'Nothing was entered.'; return $out }
    $set = @{}
    $bad = @(); $range = @()
    foreach ($tok in ($InputText.Trim() -split '[,;\s]+')) {
        if ($tok -eq '') { continue }
        if ($tok -match '^(\d{1,3})$') {
            $v = [int]$Matches[1]
            if ($v -lt 1 -or $v -gt $Max) { $range += $tok } else { $set[$v] = $true }
        } elseif ($tok -match '^(\d{1,3})-(\d{1,3})$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b -or $a -lt 1 -or $b -gt $Max) { $range += $tok }
            else { for ($x = $a; $x -le $b; $x++) { $set[$x] = $true } }
        } else { $bad += $tok }
    }
    $msg = @()
    if ($bad.Count -gt 0) { $msg += ('Not a valid entry: ' + ($bad -join ', ')) }
    if ($range.Count -gt 0) { $msg += ('Out of range: ' + ($range -join ', ') + " (valid numbers are 1-$Max)") }
    if ($msg.Count -gt 0) { $out.Error = ($msg -join '. '); return $out }
    $out.Indexes = @($set.Keys | Sort-Object)
    $out.Ok = $true
    return $out
}

# ======================================================================
#  UNINSTALL
# ======================================================================
function Get-InstalledPrograms {
    $roots = @(
        @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Machine = $true },
        @{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Machine = $true },
        @{ Path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Machine = $false }
    )
    $out = @(); $seen = @{}
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r.Path)) { continue }
        foreach ($k in (Get-ChildItem -LiteralPath $r.Path -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            $dn = [string](Get-Opt $p 'DisplayName' '')
            $us = [string](Get-Opt $p 'UninstallString' '')
            if ($dn -eq '' -or $us -eq '') { continue }
            if ([int](Get-Opt $p 'SystemComponent' 0) -eq 1) { continue }
            if ([string](Get-Opt $p 'ParentKeyName' '') -ne '') { continue }
            $ver = [string](Get-Opt $p 'DisplayVersion' '')
            $dk = "$dn|$ver"
            if ($seen.ContainsKey($dk)) { continue }
            $seen[$dk] = $true
            $out += [pscustomobject]@{ Name = $dn; Version = $ver; Publisher = [string](Get-Opt $p 'Publisher' ''); Command = $us; Machine = $r.Machine; Key = $k.Name }
        }
    }
    return ($out | Sort-Object Name)
}

function ConvertTo-SafeUninstall {
    param([string]$Command)
    $res = @{ Safe = $false; File = ''; Args = ''; Reason = '' }
    $c = $Command.Trim()
    if ($c -match '[\x00-\x1F]') { $res.Reason = 'The command contains control characters.'; return $res }

    if ($c -match '^"?(?:[A-Za-z]:\\[^"]*\\)?msiexec(?:\.exe)?"?\s+/[IiXx]\s*(\{[0-9A-Fa-f\-]{36}\})(?:\s.*)?$') {
        $res.Safe = $true
        $res.File = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $res.Args = '/X ' + $Matches[1]
        return $res
    }

    $file = ''; $args2 = ''
    if ($c -match '^"([^"]+)"\s*(.*)$') { $file = $Matches[1]; $args2 = $Matches[2] }
    elseif ($c -match '^(.+?\.exe)(?:\s+(.*))?$') { $file = $Matches[1]; $args2 = [string]$Matches[2] }
    else { $res.Reason = 'The command is not in a recognised format.'; return $res }

    if (-not [IO.Path]::IsPathRooted($file) -or $file.StartsWith('\\')) { $res.Reason = 'The program path is not a local absolute path.'; return $res }
    if (-not $file.ToLowerInvariant().EndsWith('.exe')) { $res.Reason = 'The command does not point to an .exe file.'; return $res }
    $leaf = [IO.Path]::GetFileName($file).ToLowerInvariant()
    $blocked = @('cmd.exe', 'powershell.exe', 'pwsh.exe', 'wscript.exe', 'cscript.exe', 'mshta.exe', 'regsvr32.exe', 'rundll32.exe', 'bitsadmin.exe', 'certutil.exe', 'msbuild.exe')
    if ($blocked -contains $leaf) { $res.Reason = "$leaf is a general-purpose interpreter and is blocked for safety."; return $res }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { $res.Reason = 'The uninstaller file does not exist.'; return $res }

    $full = [IO.Path]::GetFullPath($file)
    $allowed = @()
    foreach ($v in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:SystemRoot, $env:LOCALAPPDATA)) {
        if (-not [string]::IsNullOrEmpty($v)) { $allowed += ([IO.Path]::GetFullPath($v).TrimEnd('\') + '\') }
    }
    $ok = $false
    foreach ($a in $allowed) { if ($full.StartsWith($a, [StringComparison]::OrdinalIgnoreCase)) { $ok = $true } }
    if (-not $ok) { $res.Reason = 'The uninstaller is outside Program Files, ProgramData, Windows or LocalAppData.'; return $res }

    $res.Safe = $true; $res.File = $full; $res.Args = $args2.Trim()
    return $res
}

function Confirm-Typed {
    param([string]$Prompt, [string]$Word = 'YES')
    $a = Read-Input ("{0} (type {1} to confirm)" -f $Prompt, $Word)
    return ($a.Trim().ToUpperInvariant() -eq $Word.ToUpperInvariant())
}

function Invoke-UninstallMenu {
    Write-Host ''
    Write-Color ' Reading installed programs from the Windows registry ...' Gray
    $apps = @(Get-InstalledPrograms)
    Write-Log "Uninstall menu: $($apps.Count) registry entries"
    $matched = @(); $seenKeys = @{}
    foreach ($sw in $script:Software) {
        foreach ($a in $apps) {
            foreach ($pat in (Get-OptArray $sw 'uninstallMatch')) {
                if ($a.Name -match [string]$pat) {
                    if (-not $seenKeys.ContainsKey($a.Key)) { $seenKeys[$a.Key] = $true; $matched += $a }
                    break
                }
            }
        }
    }
    $showAll = $false
    while ($true) {
        $list = $matched
        if ($showAll) { $list = $apps }
        Write-Host ''
        Write-Color ('=' * $script:W) Cyan
        if ($showAll) { Write-Color '  ALL INSTALLED PROGRAMS' White } else { Write-Color '  INSTALLED HANU SOFTWARE (detected)' White }
        Write-Color ('=' * $script:W) Cyan
        if ($list.Count -eq 0) { Write-Color '  Nothing detected.' Yellow }
        for ($i = 0; $i -lt $list.Count; $i++) {
            Write-Color (' [{0:00}] {1}  {2}' -f ($i + 1), $list[$i].Name, $list[$i].Version) White
        }
        Write-Color ('=' * $script:W) Cyan
        Write-Color ' Enter a number to uninstall, [A] list all programs, [M] matched only, [B] back' Gray
        $c = (Read-Input ' Select').Trim().ToUpperInvariant()
        if ($c -eq 'B') { return }
        if ($c -eq 'A') { $showAll = $true; continue }
        if ($c -eq 'M') { $showAll = $false; continue }
        $sel = ConvertTo-Selection -InputText $c -Max $list.Count
        if (-not $sel.Ok -or $sel.Indexes.Count -ne 1) {
            $m = $sel.Error; if (-not $m) { $m = 'Choose exactly one program.' }
            Write-Color ('  [!] ' + $m) Red
            continue
        }
        $app = $list[[int]$sel.Indexes[0] - 1]
        $safe = ConvertTo-SafeUninstall $app.Command
        if (-not $safe.Safe) {
            Write-Color ('  [BLOCKED] ' + $safe.Reason) Red
            Write-Color '  Use Windows Settings > Apps > Installed apps to remove this program.' Gray
            Write-Log "Uninstall blocked for $($app.Name): $($safe.Reason)" 'WARN'
            continue
        }
        if ($app.Machine -and -not $script:IsAdmin) {
            Write-Color '  [!] This program was installed for all users. Restart the tool as Administrator to remove it.' Yellow
            continue
        }
        Write-Host ''
        Write-Color ('  Program : ' + $app.Name) White
        Write-Color ('  Command : "{0}" {1}' -f $safe.File, $safe.Args) DarkGray
        Write-Color '  Only the program itself is removed by its own uninstaller. Personal documents are not touched by this tool.' Gray
        if (-not (Confirm-Typed ("  Uninstall {0}?" -f $app.Name))) {
            Write-Color '  Cancelled. Nothing was changed.' Yellow
            Write-Log "Uninstall declined: $($app.Name)"
            continue
        }
        Write-Log "Uninstall start: $($app.Name) cmd=$($safe.File) $($safe.Args)"
        try {
            $sp = @{ FilePath = $safe.File; PassThru = $true }
            if ($safe.Args.Length -gt 0) { $sp.ArgumentList = $safe.Args }
            $p = Start-Process @sp
            $null = $p.Handle
            $w = Wait-InstallerProcess -Process $p -FollowChildren $false -TimeoutMinutes 30
            if ($w.Stopped) { Write-Color '  Stopped waiting.' Yellow }
            else {
                Write-Color ('  [ OK ] Uninstaller finished with exit code {0}.' -f $w.ExitCode) Green
                Write-Log "Uninstall end: $($app.Name) exit=$($w.ExitCode)"
            }
        } catch {
            Write-Color ('  [FAIL] ' + $_.Exception.Message) Red
            Write-Log "Uninstall error $($app.Name): $($_.Exception.Message)" 'ERROR'
        }
        $apps = @(Get-InstalledPrograms)
        return
    }
}

# ======================================================================
#  MANIFEST REFRESH + HASH TOOL
# ======================================================================
function Update-ManifestFromGitHub {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('hanu-manifest-{0}.json' -f [guid]::NewGuid().ToString('N'))
    try {
        $url = Get-ItemUrl 'software-list.json' ''
        Write-Color (' Downloading ' + $url) Gray
        $d = Invoke-HanuDownload -Url $url -Destination $tmp
        if (-not $d.Ok) { Write-Color (' [FAIL] ' + $d.Error) Red; Write-Log "Manifest refresh failed: $($d.Error)" 'ERROR'; return }
        $new = Read-Manifest $tmp
        $bak = $script:ManifestPath + '.bak'
        Copy-Item -LiteralPath $script:ManifestPath -Destination $bak -Force
        Move-Item -LiteralPath $tmp -Destination $script:ManifestPath -Force
        $script:Manifest = $new
        $script:Software = Get-SoftwareList
        Write-Color (' [ OK ] Software list refreshed. Previous copy saved as software-list.json.bak' ) Green
        Write-Log 'Manifest refreshed from GitHub'
    } catch {
        Write-Color (' [FAIL] ' + $_.Exception.Message) Red
        Write-Log "Manifest refresh error: $($_.Exception.Message)" 'ERROR'
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-UpdateHashes {
    $raw = Get-Content -LiteralPath $script:ManifestPath -Raw -Encoding UTF8
    $m = $raw | ConvertFrom-Json
    $count = 0
    $setHash = {
        param($obj, $rel)
        $f = Join-Path $script:Root ($rel.Replace('/', '\'))
        if (Test-Path -LiteralPath $f -PathType Leaf) {
            $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLowerInvariant()
            $len = (Get-Item -LiteralPath $f).Length
            $obj | Add-Member -NotePropertyName sha256 -NotePropertyValue $h -Force
            $obj | Add-Member -NotePropertyName sizeBytes -NotePropertyValue $len -Force
            Write-Color ("  [OK] {0}  {1}  {2}" -f $rel, $h.Substring(0, 12), (Format-Bytes $len)) Green
            return $true
        }
        Write-Color ("  [--] {0} not found locally, left unchanged" -f $rel) Yellow
        return $false
    }
    Write-Color ' Computing SHA-256 for local installer files ...' Cyan
    foreach ($s in $m.software) {
        $ar = Get-Opt $s 'archive'
        if ($null -ne $ar) { if (& $setHash $ar ([string]$ar.path)) { $count++ } }
        else { if (& $setHash $s ([string]$s.path)) { $count++ } }
        foreach ($af in (Get-OptArray $s 'additionalFiles')) { if (& $setHash $af ([string]$af.path)) { $count++ } }
    }
    $json = $m | ConvertTo-Json -Depth 12
    $tmp = $script:ManifestPath + '.new'
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    [void](Read-Manifest $tmp)
    Copy-Item -LiteralPath $script:ManifestPath -Destination ($script:ManifestPath + '.bak') -Force
    Move-Item -LiteralPath $tmp -Destination $script:ManifestPath -Force
    Write-Color (" Updated {0} file(s) in software-list.json (backup: software-list.json.bak)." -f $count) Cyan
    Write-Color ' Commit and push software-list.json so other PCs use the same hashes.' Gray
}

# ======================================================================
#  MENUS
# ======================================================================
function Show-MainMenu {
    Clear-Host
    $line = '=' * $script:W
    $title = 'HANU SOFTWARE INSTALLER'
    $pad = [Math]::Max(0, [int](($script:W - $title.Length) / 2))
    Write-Color $line Cyan
    Write-Color ((' ' * $pad) + $title) White
    Write-Color $line Cyan
    Write-Host ''
    Write-Color (' GITHUB: ' + [string]$script:Manifest.repository.owner) Gray
    if ($script:IsAdmin) { Write-Color ' MODE  : Administrator' Green }
    else { Write-Color ' MODE  : Standard user (installers that need Administrator will be skipped)' Yellow }
    Write-Host ''
    Write-Color ' AVAILABLE SOFTWARE' Yellow
    Write-Host ''
    for ($i = 0; $i -lt $script:Software.Count; $i++) {
        Write-Color (' [{0:00}] ' -f ($i + 1)) Green -NoNewLine
        Write-Color ([string]$script:Software[$i].name) White
    }
    Write-Host ''
    Write-Color $line Cyan
    Write-Host ''
    Write-Color ' [A] INSTALL ALL SOFTWARE' White
    Write-Color ' [S] SELECT SOFTWARE' White
    Write-Color ' [I] INSTALL INDIVIDUAL SOFTWARE' White
    Write-Color ' [R] REFRESH SOFTWARE LIST' White
    Write-Color ' [U] UNINSTALL SOFTWARE' White
    Write-Color ' [L] OPEN LOG FOLDER' White
    Write-Color ' [Q] EXIT' White
    Write-Host ''
    Write-Color $line Cyan
    Write-Host ''
}

function Read-Selection {
    param([string]$Prompt, [bool]$Single)
    while ($true) {
        $t = Read-Input $Prompt
        if ($t.Trim().ToUpperInvariant() -eq 'B') { return $null }
        $s = ConvertTo-Selection -InputText $t -Max $script:Software.Count
        if (-not $s.Ok) { Write-Color ('  [!] ' + $s.Error) Red; continue }
        if ($Single -and $s.Indexes.Count -ne 1) { Write-Color '  [!] Enter exactly one number.' Red; continue }
        $items = @()
        foreach ($ix in $s.Indexes) { $items += $script:Software[[int]$ix - 1] }
        return , $items
    }
}

function Start-MainMenu {
    while ($true) {
        Show-MainMenu
        $c = (Read-Input 'Select an option').Trim().ToUpperInvariant()
        Write-Log "Menu choice: $c"
        if ($c -eq 'A') {
            $a = Read-Input (" Install all {0} programs one after another? [Y/N]" -f $script:Software.Count)
            if ($a.Trim().ToUpperInvariant() -eq 'Y') { Invoke-InstallQueue -Items $script:Software }
            [void](Read-Input ' Press Enter to return to the menu')
        }
        elseif ($c -eq 'S') {
            Write-Color ' Enter numbers separated by commas (example: 1,3,5,10). Ranges like 2-4 work too. [B] = back.' Gray
            $items = Read-Selection -Prompt ' Software numbers' -Single $false
            if ($null -ne $items) { Invoke-InstallQueue -Items $items; [void](Read-Input ' Press Enter to return to the menu') }
        }
        elseif ($c -eq 'I') {
            $items = Read-Selection -Prompt ' Software number (B = back)' -Single $true
            if ($null -ne $items) { Invoke-InstallQueue -Items $items; [void](Read-Input ' Press Enter to return to the menu') }
        }
        elseif ($c -eq 'R') {
            $a = Read-Input ' Replace the local software list with the latest version from GitHub? [Y/N]'
            if ($a.Trim().ToUpperInvariant() -eq 'Y') { Update-ManifestFromGitHub }
            [void](Read-Input ' Press Enter to return to the menu')
        }
        elseif ($c -eq 'U') { Invoke-UninstallMenu; [void](Read-Input ' Press Enter to return to the menu') }
        elseif ($c -eq 'L') { try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:LogDir) } catch { Write-Color (' [!] ' + $_.Exception.Message) Red; [void](Read-Input ' Press Enter') } }
        elseif ($c -eq 'Q') { Write-Log 'Exit'; return }
        else { Write-Color ' [!] Invalid option. Use A, S, I, R, U, L or Q.' Red; Start-Sleep -Milliseconds 1200 }
    }
}

function Request-Elevation {
    $need = $false
    foreach ($s in $script:Software) { if ([bool](Get-Opt $s 'requiresAdmin' $true)) { $need = $true } }
    if ($script:IsAdmin -or $Elevated -or -not $need) { return }
    Write-Host ''
    Write-Color ' Some installers need Administrator rights.' Yellow
    $a = Read-Input ' Restart as Administrator now? A Windows UAC prompt will appear. [Y/N]'
    if ($a.Trim().ToUpperInvariant() -ne 'Y') { Write-Log 'User continued without elevation'; return }
    try {
        $launcher = $env:HANU_LAUNCHER
        if ($launcher -and (Test-Path -LiteralPath $launcher -PathType Leaf)) {
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList ('/c ""{0}" -Elevated"' -f $launcher) -Verb RunAs
        } else {
            $self = Join-Path $script:Root 'HanuInstaller.ps1'
            Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Elevated' -f $self) -Verb RunAs
        }
        Write-Log 'Elevation requested; exiting this instance'
        exit 0
    } catch {
        Write-Color (' [!] Elevation was cancelled or failed: ' + $_.Exception.Message) Red
        Write-Log "Elevation failed: $($_.Exception.Message)" 'WARN'
        Start-Sleep -Seconds 2
    }
}

# ======================================================================
#  SELF-TEST  (offline, needs no installer files)
# ======================================================================
function Invoke-SelfTest {
    $script:TestPass = 0; $script:TestFail = 0
    $tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('hanu-selftest-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
    $script:LogDir = $tmpRoot; $script:LogFile = Join-Path $tmpRoot 'selftest.log'; $script:DownloadDir = Join-Path $tmpRoot 'dl'
    $t = {
        param([string]$Name, [scriptblock]$Body)
        try {
            $r = & $Body
            if ($r -eq $true) { Write-Color ("  [PASS] {0}" -f $Name) Green; $script:TestPass++ }
            else { Write-Color ("  [FAIL] {0}  ->  {1}" -f $Name, $r) Red; $script:TestFail++ }
        } catch { Write-Color ("  [FAIL] {0}  ->  exception: {1}" -f $Name, $_.Exception.Message) Red; $script:TestFail++ }
    }
    Write-Color "`n HANU SELF-TEST" Cyan

    & $t 'Manifest is valid JSON and passes validation' {
        $script:Manifest = Read-Manifest $script:ManifestPath
        $script:Software = Get-SoftwareList
        $true
    }
    if ($null -eq $script:Manifest) { Write-Color ' Cannot continue without a valid manifest.' Red; return 1 }

    & $t 'Exactly 10 software entries, in the specified order' {
        $exp = @('WinRAR', 'Google Chrome', 'Adobe Acrobat Reader', 'Winamp', 'Picasa', 'Kruti Dev', 'Google Input Tools Hindi', 'Mozilla Firefox', 'K-Lite Codec Pack', 'Microsoft Office 2010')
        $got = @($script:Software | ForEach-Object { [string]$_.name })
        if ($got.Count -ne 10) { return "count is $($got.Count)" }
        for ($i = 0; $i -lt 10; $i++) { if ($got[$i] -ne $exp[$i]) { return "item $($i + 1) is '$($got[$i])'" } }
        $true
    }
    & $t 'GitHub URL construction matches the required paths' {
        $paths = @('Software/WinRAR.exe', 'Software/ChromeSetup.exe', 'Software/AcrobatReader.exe', 'Software/Winamp.exe', 'Software/Picasa.exe', 'Software/KrutiDev.exe', 'Software/GoogleInputToolsHindi.exe', 'Software/FirefoxSetup.exe', 'Software/KLiteCodecPack.exe', 'MS-Office-2010/Setup.exe')
        $base = 'https://raw.githubusercontent.com/sagarcomputer1987-del/Hanu-CMD-Software-Installer/main/'
        for ($i = 0; $i -lt 10; $i++) {
            $item = $script:Software[$i]
            if ([string]$item.path -ne $paths[$i]) { return "path mismatch at $($i + 1): $($item.path)" }
            $u = Get-ItemUrl ([string]$item.path) ''
            if ($u -ne ($base + $paths[$i])) { return "URL mismatch: $u" }
        }
        $true
    }
    & $t 'HTTP and untrusted hosts are rejected' {
        $a = $false; $b = $false
        try { Assert-TrustedUrl 'http://raw.githubusercontent.com/x/y.exe' } catch { $a = $true }
        try { Assert-TrustedUrl 'https://evil.example.com/y.exe' } catch { $b = $true }
        ($a -and $b)
    }
    & $t 'Unsafe repository paths are rejected' {
        $bad = @('../x.exe', 'Software/../x.exe', '/abs.exe', 'C:/x.exe', 'a\b.exe', 'a//b.exe', '')
        foreach ($p in $bad) { if (Test-RelativeRepoPath $p) { return "accepted: '$p'" } }
        (Test-RelativeRepoPath 'Software/WinRAR.exe')
    }
    & $t 'Invalid manifest (http base URL) is rejected' {
        $p = Join-Path $tmpRoot 'bad.json'
        $j = (Get-Content -LiteralPath $script:ManifestPath -Raw -Encoding UTF8) -replace 'https://raw\.githubusercontent\.com', 'http://raw.githubusercontent.com'
        [IO.File]::WriteAllText($p, $j)
        $threw = $false
        try { [void](Read-Manifest $p) } catch { $threw = $true }
        $threw
    }
    & $t 'Selection parser: valid input (1,3,5,10 and 2-4)' {
        $a = ConvertTo-Selection '1,3,5,10' 10
        $b = ConvertTo-Selection '2-4, 1' 10
        ($a.Ok -and ($a.Indexes -join ',') -eq '1,3,5,10' -and $b.Ok -and ($b.Indexes -join ',') -eq '1,2,3,4')
    }
    & $t 'Selection parser: invalid input is rejected (abc, 0, 11, empty, 5-2)' {
        foreach ($x in @('abc', '0', '11', '', '5-2', '1,x')) {
            if ((ConvertTo-Selection $x 10).Ok) { return "accepted: '$x'" }
        }
        $true
    }
    & $t 'Missing-file handling' {
        $r = Test-LocalFile -Path (Join-Path $tmpRoot 'nope.exe') -Spec @{ Rel = 'x'; Url = ''; Sha = ''; Size = $null }
        (-not $r.Valid)
    }
    & $t 'SHA-256 verification accepts right hash, rejects wrong hash' {
        $f = Join-Path $tmpRoot 'sample.bin'
        [IO.File]::WriteAllBytes($f, [byte[]](1..200))
        $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
        $ok = Test-LocalFile -Path $f -Spec @{ Rel = 'x'; Url = ''; Sha = $h; Size = $null }
        $bad = Test-LocalFile -Path $f -Spec @{ Rel = 'x'; Url = ''; Sha = ('0' * 64); Size = $null }
        $sz = Test-LocalFile -Path $f -Spec @{ Rel = 'x'; Url = ''; Sha = ''; Size = 5 }
        ($ok.Valid -and $ok.Verified -eq 'sha256' -and -not $bad.Valid -and -not $sz.Valid)
    }
    & $t 'Download failure handling (unreachable host, no .part left behind)' {
        $old = $script:Manifest.settings.trustedHosts
        $oldTimeout = $script:Manifest.settings.downloadTimeoutSec
        $script:Manifest.settings.trustedHosts = @('127.0.0.1')
        $script:Manifest.settings.downloadTimeoutSec = 5
        try {
            $dest = Join-Path $tmpRoot 'fail.exe'
            $r = Invoke-HanuDownload -Url 'https://127.0.0.1:9/fail.exe' -Destination $dest
        } finally {
            $script:Manifest.settings.trustedHosts = $old
            $script:Manifest.settings.downloadTimeoutSec = $oldTimeout
        }
        Write-Host ''
        (-not $r.Ok -and $r.Error -ne '' -and -not (Test-Path -LiteralPath ($dest + '.part')) -and -not (Test-Path -LiteralPath $dest))
    }
    & $t 'Sequential process waiting (real child process, exit code 7, ~2 s)' {
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $p = Start-Process -FilePath $ps -ArgumentList '-NoProfile -Command "Start-Sleep -Seconds 2; exit 7"' -WindowStyle Hidden -PassThru
        $null = $p.Handle
        $w = Wait-InstallerProcess -Process $p -Quiet $true
        if ($w.ExitCode -ne 7) { return "exit code was $($w.ExitCode)" }
        if ($w.Elapsed.TotalSeconds -lt 1.5) { return "returned too early ($($w.Elapsed.TotalSeconds) s)" }
        $true
    }
    & $t 'Log file generation' {
        Write-Log 'selftest-marker-123'
        ((Test-Path -LiteralPath $script:LogFile) -and ((Get-Content -LiteralPath $script:LogFile -Raw) -match 'selftest-marker-123'))
    }
    & $t 'Uninstall confirmation: anything except YES declines' {
        $script:TestInput = New-Object System.Collections.Queue
        $script:TestInput.Enqueue('no'); $script:TestInput.Enqueue(''); $script:TestInput.Enqueue('y'); $script:TestInput.Enqueue('YES')
        $r1 = Confirm-Typed 'x'; $r2 = Confirm-Typed 'x'; $r3 = Confirm-Typed 'x'; $r4 = Confirm-Typed 'x'
        $script:TestInput = $null
        (-not $r1 -and -not $r2 -and -not $r3 -and $r4)
    }
    & $t 'Uninstall command safety rules' {
        $msi = ConvertTo-SafeUninstall 'MsiExec.exe /X{12345678-1234-1234-1234-123456789ABC} /qn'
        if (-not $msi.Safe -or $msi.Args -ne '/X {12345678-1234-1234-1234-123456789ABC}') { return 'MSI command not normalised' }
        foreach ($bad in @('cmd.exe /c rd /s /q C:\', '"C:\Windows\System32\cmd.exe" /c echo x', '\\server\share\un.exe', '"C:\NoSuchFolder\un.exe" /S', 'powershell -c calc')) {
            if ((ConvertTo-SafeUninstall $bad).Safe) { return "accepted: $bad" }
        }
        $true
    }

    Write-Host ''
    Write-Color (" Passed: {0}   Failed: {1}" -f $script:TestPass, $script:TestFail) $(if ($script:TestFail -eq 0) { 'Green' } else { 'Red' })
    Write-Color (" Temp files: {0}" -f $tmpRoot) DarkGray
    if ($script:TestFail -eq 0) { return 0 } else { return 1 }
}

# ======================================================================
#  ENTRY POINT
# ======================================================================
try {
    $script:IsAdmin = Test-Admin
    Initialize-Console

    if ($SelfTest) { $rc = Invoke-SelfTest; exit $rc }

    $script:Manifest = Read-Manifest $script:ManifestPath
    if ($UpdateHashes) { Invoke-UpdateHashes; exit 0 }

    Initialize-Paths
    $script:Software = Get-SoftwareList
    Request-Elevation
    Start-MainMenu
    exit 0
}
catch {
    Write-Host ''
    Write-Color (' [FATAL] ' + $_.Exception.Message) Red
    Write-Log ('FATAL ' + $_.Exception.Message) 'ERROR'
    Write-Host ''
    [void](Read-Host ' Press Enter to close')
    exit 1
}
