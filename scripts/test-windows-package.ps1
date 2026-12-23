# Use a trusted local build. This test never invites a peer or enables screen sharing.
[CmdletBinding()]
param(
    [ValidateSet("x64", "arm64")]
    [string] $Architecture = $(if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or
        $env:PROCESSOR_ARCHITEW6432 -eq "ARM64") { "arm64" } else { "x64" }),
    [switch] $InspectOnly,
    [ValidateRange(1, 200)]
    [int] $Rounds = 2,
    [switch] $ExerciseVideo,
    [string] $DistributionDirectory,
    [string] $ResultFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
if ($InspectOnly -and ($ExerciseVideo -or $ResultFile)) {
    throw "Use -ExerciseVideo and -ResultFile only for a native Windows run"
}
$root = Split-Path -Parent $PSScriptRoot
$version = (Get-Content -LiteralPath (Join-Path $root "desktop/src/package.json") -Raw | ConvertFrom-Json).version
$relative = "windows/Foldreach-$version-windows-$Architecture.zip"
$dist = if ($DistributionDirectory) {
    (Resolve-Path -LiteralPath $DistributionDirectory).Path
} else {
    Join-Path $root "dist"
}
$fixture = Join-Path $PSScriptRoot "qa/windows-video.cjs"
if ($ExerciseVideo -and -not (Test-Path -LiteralPath $fixture -PathType Leaf)) { throw "No video fixture" }
if ($ResultFile -and (Test-Path -LiteralPath $ResultFile)) { throw "Choose a new report path" }
$zip = Join-Path $dist $relative
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
if ((Get-Content -LiteralPath (Join-Path $dist "SHA256SUMS")) -cnotcontains "$hash  $relative") {
    throw "Archive differs from SHA256SUMS"
}

function Test-FoldreachBinary([string] $File) {
    $reader = [System.IO.BinaryReader]::new([System.IO.File]::OpenRead($File))
    try {
        if ($reader.ReadUInt16() -ne 0x5a4d) { throw "Missing executable header" }
        $reader.BaseStream.Position = 60
        $reader.BaseStream.Position = $reader.ReadUInt32()
        if ($reader.ReadUInt32() -ne 0x4550) { throw "Missing PE signature" }
        $machine = $reader.ReadUInt16()
        if (($Architecture -eq "arm64" -and $machine -ne 0xaa64) -or
            ($Architecture -eq "x64" -and $machine -ne 0x8664)) { throw "Unexpected architecture" }
    } finally {
        $reader.Dispose()
    }
}

# Use only an ephemeral loopback listener owned by the test process. The helper
# is the bundled Node runtime, with no extra SDK or script installed on the PC.
function Test-SyntheticVideo([string] $Binary, [string] $ProfilePath, [int] $OwnerId) {
    $file = Join-Path $ProfilePath "DevToolsActivePort"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing test endpoint" }
    $port = [int](Get-Content -LiteralPath $file -TotalCount 1)
    if ($port -lt 1024 -or $port -gt 65535) { throw "Invalid test endpoint" }
    $bound = @(Get-NetTCPConnection -State Listen -LocalPort $port)
    if ($bound.Count -ne 1 -or $bound[0].OwningProcess -ne $OwnerId -or $bound[0].LocalAddress -ne "127.0.0.1") {
        throw "Unexpected owner or scope of the test endpoint"
    }
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $Binary
    $start.Arguments = '"' + $fixture + '" ' + $port
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables["ELECTRON_RUN_AS_NODE"] = "1"
    $start.EnvironmentVariables["FOLDREACH_TEST_SURFACE"] = "1"
    $helper = [Diagnostics.Process]::Start($start)
    try {
        $output = $helper.StandardOutput.ReadToEndAsync()
        $diagnostic = $helper.StandardError.ReadToEndAsync()
        if (-not $helper.WaitForExit(45000)) {
            $helper.Kill()
            $null = $helper.WaitForExit(3000)
            throw "Synthetic media helper timeout"
        }
        if ($helper.ExitCode -ne 0) {
            if ($diagnostic.Result -match 'Synthetic video failed (closed|renderer|exception|incomplete|invalid|timeout|socket|target|fixture|setup|ice|transport|render)\b') {
                throw ("Synthetic media " + $Matches[1])
            }
            throw "Synthetic media helper exited unexpectedly"
        }
        $data = $output.Result | ConvertFrom-Json
        if ($data.sent.Count -ne 3 -or $data.decoded.Count -ne 3 -or $data.codecs.Count -ne 3) {
            throw "Incomplete synthetic media"
        }
        return $data
    } finally { $helper.Dispose() }
}

. (Join-Path $PSScriptRoot "qa/windows-events.ps1")

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ("foldreach-test-" + [guid]::NewGuid())
$process = $null
$results = [Collections.Generic.List[object]]::new()
$current = $null
try {
    $null = New-Item -ItemType Directory -Path $temp
    Expand-Archive -LiteralPath $zip -DestinationPath $temp
    $app = Join-Path $temp "Foldreach"
    $exe = Join-Path $app "Foldreach.exe"
    Test-FoldreachBinary $exe
    Test-FoldreachBinary (Join-Path $app "resources/app/native/foldreach-input.exe")
    foreach ($name in "main.cjs", "preload.cjs", "book.cjs", "lan.cjs", "capture.cjs", "viewer.cjs",
            "settings.cjs", "update.cjs", "update-config.json", "client/tap.js", "client/app.js", "client/index.html",
            "client/app.css", "client/NOTICE.txt") {
        if (-not (Test-Path -LiteralPath (Join-Path $app "resources/app/$name") -PathType Leaf)) {
            throw "Missing desktop asset"
        }
    }
    Write-Output "PASS Windows $Architecture ZIP, digest, executables and resources"
    if ($InspectOnly) { return }
    if ($env:OS -ne "Windows_NT") { throw "Use -InspectOnly outside Windows" }
    if (Get-Process -Name "Foldreach" -ErrorAction SilentlyContinue) {
        throw "Use an isolated Windows test session without a running Foldreach instance"
    }
    $profileDir = Join-Path $temp "profile"
    $book = Join-Path $profileDir "devices/book.db"
    $before = $null
    # Late events from a previous round must still fail this test. The
    # executable path is unique to this run and is never exported.
    $since = Get-Date
    foreach ($run in 1..$Rounds) {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $current = [ordered]@{round=$run; stage="startup"; exitCode=$null; decoded=@(); codecs=@()
            startupMs=$null; elapsedMs=$null; eventLog=$null; profileDump=$null; faults=@(); videoUsage=$null}
        $arguments = '--user-data-dir="' + $profileDir + '"'
        if ($ExerciseVideo) {
            $endpoint = Join-Path $profileDir "DevToolsActivePort"
            if (Test-Path -LiteralPath $endpoint) { Remove-Item -LiteralPath $endpoint -Force }
            $arguments += ' --remote-debugging-address=127.0.0.1 --remote-debugging-port=0'
        }
        $process = Start-Process -FilePath $exe -WorkingDirectory $app -PassThru -ArgumentList $arguments
        $limit = [DateTime]::UtcNow.AddSeconds(30)
        do {
            Start-Sleep -Milliseconds 250
            $process.Refresh()
            if ($process.HasExited) { throw "Unexpected exit during startup. Exit code $($process.ExitCode)" }
            if ([DateTime]::UtcNow -gt $limit) { throw "No visible workbench or isolated book" }
        } until ($process.MainWindowHandle -ne [IntPtr]::Zero -and (Test-Path -LiteralPath $book -PathType Leaf))
        $current.startupMs = $timer.ElapsedMilliseconds
        $current.stage = "profile"
        $file = [System.IO.File]::OpenRead($book)
        try {
            $tag = [byte[]]::new(6)
            if ($file.Read($tag, 0, 6) -ne 6 -or [Text.Encoding]::ASCII.GetString($tag) -cne "FRD1E:") {
                throw "Expected a protected Windows book"
            }
        } finally { $file.Dispose() }
        $after = (Get-FileHash -LiteralPath $book -Algorithm SHA256).Hash
        if ($run -gt 1 -and $before -ne $after) { throw "Device book unexpectedly changed on restart" }
        $before = $after
        $listening = Get-NetTCPConnection -State Listen | Where-Object {
            $_.OwningProcess -eq $process.Id -and $_.LocalPort -eq 46172
        }
        if ($listening) { throw "Unexpected sharing listener" }
        if ($ExerciseVideo) {
            $current.stage = "video"
            try {
                $first = Get-TestDesktopSample $exe
                $sampleTimer = [Diagnostics.Stopwatch]::StartNew()
                $media = Test-SyntheticVideo $exe $profileDir $process.Id
                $last = Get-TestDesktopSample $exe
                $current.videoUsage = Get-TestDesktopUsage $first $last $sampleTimer.Elapsed.TotalMilliseconds
                $current.decoded = [int[]]$media.decoded
                $current.codecs = [string[]]$media.codecs
            } catch {
                if ($_.Exception.Message -match '^Synthetic media ([a-z]+)$') {
                    $current.stage = "video-" + $Matches[1]
                }
                throw
            }
            Write-Output ("PASS synthetic video, decoded frames " + ($current.decoded -join ", "))
        }
        $current.stage = "shutdown"
        if (-not $process.CloseMainWindow() -or -not $process.WaitForExit(12000) -or $process.ExitCode -ne 0) {
            throw "The workbench did not close normally"
        }
        $current.exitCode = "0x00000000"
        $current.elapsedMs = $timer.ElapsedMilliseconds
        $current.stage = "diagnostics"
        if ($run -eq $Rounds) { Start-Sleep -Milliseconds 1000 }
        $current.profileDump = Test-ProfileDump $profileDir
        $events = Get-TestFaults $since $exe
        $current.eventLog = $events.available
        $current.faults = $events.faults
        if ($events.faults.Count) { throw "Windows recorded an application fault during this test" }
        if ($current.profileDump) { throw "A crash dump appeared in the isolated profile" }
        if ($null -eq $current.profileDump) { Write-Warning "Profile crash check unavailable" }
        if (-not $events.available) { Write-Warning "Application fault records unavailable" }
        $current.stage = "passed"
        $results.Add($current)
        $current = $null
        $process.Dispose()
        $process = $null
        Write-Output "PASS launch $run, protected profile, idle workbench and normal exit"
    }
} catch {
    if ($null -ne $current) {
        # A lost process handle can leave the exit code unavailable. Converting
        # a missing value to an integer would incorrectly report a clean exit.
        try {
            if ($null -ne $process -and $process.HasExited) {
                $status = $process.ExitCode
                if ($null -ne $status) { $current.exitCode = "0x{0:X8}" -f [int]$status }
            }
        } catch { Write-Warning "Exit code unavailable" }
        $current.elapsedMs = $timer.ElapsedMilliseconds
        if ($null -eq $current.profileDump) { $current.profileDump = Test-ProfileDump $profileDir }
        if ($null -eq $current.eventLog) {
            $events = Get-TestFaults $since $exe
            $current.eventLog = $events.available
            $current.faults = $events.faults
        }
        $results.Add($current)
        Write-Warning ("Failed round " + $run + ", stage " + $current.stage + ", exit " + $current.exitCode)
    }
    throw
} finally {
    # Cleanup may race a failing window. Preserve the original failure and
    # only remove the profile after the test process is known to have exited.
    if ($null -ne $process) {
        try {
            if (-not $process.HasExited) {
                $null = $process.CloseMainWindow()
                $null = $process.WaitForExit(8000)
            }
            if ($process.HasExited) {
                $process.Dispose()
                $process = $null
            }
        } catch { Write-Warning "Could not confirm test process shutdown" }
    }
    if ($null -eq $process) {
        try {
            if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
        } catch {
            Write-Warning "Cleanup incomplete. After closing the test, remove the test directory at $temp"
        }
    } else {
        Write-Warning "Shutdown not confirmed. Its temporary profile remains at $temp"
    }
    if ($ResultFile -and $results.Count -gt 0) {
        $summary = [ordered]@{version=$version; architecture=$Architecture; sha256=$hash; video=[bool]$ExerciseVideo; requested=$Rounds; runs=$results.ToArray()}
        $summary | ConvertTo-Json -Depth 6 | Out-File -LiteralPath $ResultFile -Encoding utf8 -NoClobber
    }
}
