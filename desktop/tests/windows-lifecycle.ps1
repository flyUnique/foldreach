# Verify the report written by the real retest script. The miniature ZIP has
# header stubs only. All process and Windows event calls are local test doubles.
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("foldreach-report-" + [guid]::NewGuid())
$testScript = Join-Path $PSScriptRoot "../../scripts/test-windows-package.ps1"
$manifest = Join-Path $PSScriptRoot "../src/package.json"
$buildVersion = (Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json).version

function New-HeaderFixture {
    $folder = Join-Path $testRoot "fixture/Foldreach"
    $resources = Join-Path $folder "resources/app"
    $null = New-Item -ItemType Directory -Path "$resources/native", "$resources/client", "$testRoot/windows" -Force
    $header = [byte[]]::new(70)
    $header[0] = 77
    $header[1] = 90
    $header[60] = 64
    $header[64] = 80
    $header[65] = 69
    $header[68] = 0x64
    $header[69] = 0xaa
    [IO.File]::WriteAllBytes("$folder/Foldreach.exe", $header)
    [IO.File]::WriteAllBytes("$resources/native/foldreach-input.exe", $header)
    foreach ($name in "main.cjs", "preload.cjs", "book.cjs", "lan.cjs", "capture.cjs", "viewer.cjs",
            "settings.cjs", "update.cjs", "update-config.json", "client/tap.js", "client/app.js", "client/index.html",
            "client/app.css", "client/NOTICE.txt") {
        [IO.File]::WriteAllText("$resources/$name", "")
    }
    $relativePath = "windows/Foldreach-$buildVersion-windows-arm64.zip"
    [IO.Compression.ZipFile]::CreateFromDirectory("$testRoot/fixture", "$testRoot/$relativePath")
    $digest = (Get-FileHash -LiteralPath "$testRoot/$relativePath" -Algorithm SHA256).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText("$testRoot/SHA256SUMS", "$digest  $relativePath")
}

function Get-Process($Name, $ErrorAction) {}
function Start-Sleep($Milliseconds) {}
function Get-NetTCPConnection($State, $LocalPort) {
    if ($LocalPort) {
        return [pscustomobject]@{OwningProcess=5402; LocalAddress="127.0.0.1"; LocalPort=$LocalPort}
    }
    if ($probe.test -eq "listener") {
        return [pscustomobject]@{OwningProcess=5401; LocalAddress="0.0.0.0"; LocalPort=46172}
    }
}
function Get-WinEvent($FilterHashtable, $ErrorAction) {
    if ($probe.test -eq "late" -and $probe.launches -eq 2) {
        $event = [pscustomobject]@{binary=[Security.SecurityElement]::Escape($probe.binary)}
        $event | Add-Member -MemberType ScriptMethod -Name ToXml -Value {
            return '<Event><EventData><Data Name="AppPath">{0}</Data><Data Name="ModuleName">example.dll</Data><Data Name="ExceptionCode">c000001d</Data></EventData></Event>' -f $this.binary
        }
        return $event
    }
}

function Start-Process($FilePath, $WorkingDirectory, [switch]$PassThru, $ArgumentList) {
    if (-not $ArgumentList.StartsWith('--user-data-dir="') -or -not $PassThru) { throw "Unexpected launch arguments" }
    $dir = $ArgumentList.Split('"')[1]
    $prefix = Join-Path ([IO.Path]::GetTempPath()) "foldreach-test-"
    if (-not $dir.StartsWith($prefix)) { throw "Expected a temporary directory" }
    $probe.binary = $FilePath
    $probe.directory = $dir
    $probe.launches++
    $device = Join-Path $dir "devices/book.db"
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $device) -Force
    if (-not (Test-Path -LiteralPath $device)) { [IO.File]::WriteAllText($device, "FRD1E:temporary") }
    elseif ($probe.test -eq "change") { [IO.File]::WriteAllText($device, "FRD1E:changed") }
    if ($ArgumentList.Contains('--remote-debugging-port=0')) { [IO.File]::WriteAllText("$dir/DevToolsActivePort", "38124") }
    if ($probe.test -eq "dump") { [IO.File]::WriteAllText("$dir/devices/fixture.dmp", "") }
    $item = [pscustomobject]@{Id=5401; HasExited=$false; ExitCode=0; MainWindowHandle=[IntPtr]::new(5); TestName=$probe.test}
    if ($probe.test -eq "early") { $item.HasExited=$true; $item.ExitCode=-1073741795 }
    if ($probe.test -eq "crash") { $item.ExitCode=-1073741795 }
    if ($probe.test -eq "noCode") { $item.ExitCode=$null }
    if ($probe.test -eq "statusError") {
        $item | Add-Member -Force -MemberType ScriptProperty -Name ExitCode -Value { throw "Process handle closed" }
    }
    $item | Add-Member -MemberType ScriptMethod -Name Refresh -Value {}
    $item | Add-Member -MemberType ScriptMethod -Name CloseMainWindow -Value {
        if ($this.TestName -eq "closeError") { throw "Window handle unavailable" }
        $this.HasExited=$true
        return $true
    }
    $item | Add-Member -MemberType ScriptMethod -Name WaitForExit -Value { return $this.HasExited }
    $item | Add-Member -MemberType ScriptMethod -Name Dispose -Value {}
    return $item
}

function Test-Lifecycle($Scenario, $ExpectedStage, $Count, $Code) {
    $probe = @{test=$Scenario; launches=0; binary=""; directory=""}
    $outputPath = Join-Path $testRoot "$Scenario.json"
    $failed = $false
    try {
        $null = & $testScript -Architecture arm64 -DistributionDirectory $testRoot -Rounds 2 `
            -ExerciseVideo:($Scenario -eq "video") -ResultFile $outputPath -WarningAction SilentlyContinue
    } catch {
        $failed = $true
        if ($Scenario -eq "normal" -or -not (Test-Path -LiteralPath $outputPath)) { throw }
    } finally {
        if ($Scenario -eq "closeError" -and $probe.directory) {
            if (-not (Test-Path -LiteralPath $probe.directory)) { throw "Profile removed before shutdown confirmation" }
            # A failed close must leave the profile alone. The mock owns no real process.
            Remove-Item -LiteralPath (Split-Path -Parent $probe.directory) -Recurse -Force
        }
    }
    $text = Get-Content -Raw -LiteralPath $outputPath
    $records = ($text | ConvertFrom-Json).runs
    $last = $records[-1]
    if ($failed -ne ($Scenario -ne "normal") -or $records.Count -ne $Count -or $probe.launches -ne $Count -or
        $last.stage -ne $ExpectedStage -or $last.exitCode -ne $Code) { throw "Report mismatch for $Scenario" }
    if ($last.profileDump -ne ($Scenario -eq "dump") -or -not $last.eventLog) { throw "Incorrect diagnostic flags" }
    if ($Scenario -eq "late" -and $last.faults[0].code -ne "c000001d") { throw "Late event missing" }
    if (Test-Path -LiteralPath $probe.directory) { throw "Profile kept" }
    if ($text -match 'foldreach-test-|temporary|FRD1E:|fixture[.]dmp') { throw "Private details in test report" }
    Write-Output "PASS simulated Windows lifecycle $Scenario"
}

$prior = $env:OS
try {
    New-HeaderFixture
    $env:OS = "Windows_NT"
    $failures = 0
    foreach ($case in @(
        @("normal","passed",2,"0x00000000"), @("early","startup",1,"0xC000001D"), @("crash","shutdown",1,"0xC000001D"),
        @("change","profile",2,$null), @("listener","profile",1,$null), @("video","video",1,$null),
        @("late","diagnostics",2,"0x00000000"), @("dump","diagnostics",1,"0x00000000"),
        @("noCode","shutdown",1,$null), @("statusError","shutdown",1,$null), @("closeError","shutdown",1,$null)
    )) {
        try { Test-Lifecycle @case }
        catch {
            $failures++
            Write-Warning ("Scenario " + $case[0] + " failed. " + $_.Exception.Message)
        }
    }
    if ($failures) { throw "$failures lifecycle tests failed" }
} finally {
    $env:OS = $prior
    if (Test-Path -LiteralPath $testRoot) { Remove-Item -LiteralPath $testRoot -Recurse -Force }
}
