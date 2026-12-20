# Exercise the privacy filter with fabricated XML only. Runs on PowerShell 7 on Linux as well.
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "../../scripts/qa/windows-events.ps1")

function Get-WinEvent($FilterHashtable, $ErrorAction) {
    if ($FilterHashtable.Id -ne 1000 -or $FilterHashtable.ProviderName -ne "Application Error") { throw "Wrong query" }
    if ($script:failQuery) { throw "Unavailable diagnostic log" }
    foreach ($row in @(
        @("unrelated.exe","foo.dll","0xc0000005"),
        @("probe.exe","ntdll.dll","c000001d"),
        @("probe.exe","private\directory\other.dll","secret")
    )) {
        $entry = [pscustomobject]@{data = $row}
        $entry | Add-Member -MemberType ScriptMethod -Name ToXml -Value {
            return '<Event><EventData><Data Name="AppPath">{0}</Data><Data Name="ModuleName">{1}</Data><Data Name="ExceptionCode">{2}</Data></EventData></Event>' -f $this.data[0],$this.data[1],$this.data[2]
        }
        $entry
    }
}
$script:failQuery = $false
$result = Get-TestFaults (Get-Date) "probe.exe"
if (-not $result.available -or $result.faults.Count -ne 2 -or
    $result.faults[0].code -ne "c000001d" -or $result.faults[0].module -ne "ntdll.dll" -or
    $result.faults[1].code -ne "unknown" -or $result.faults[1].module -ne "unknown") {
    throw "Fault filter or redaction failed"
}
$empty = Get-TestFaults (Get-Date) "other.exe"
if (-not $empty.available -or $empty.faults.Count) { throw "Unrelated process included" }
$script:failQuery = $true
$missing = Get-TestFaults (Get-Date) "probe.exe"
if ($missing.available -or $missing.faults.Count) { throw "Unavailable log reported as a pass" }
Write-Output "PASS Windows synthetic fault filtering and log availability"

# Never merge a process whose ID was reused, nor include another installation.
function Get-Process($Name, $ErrorAction) {
    foreach ($item in @(
        @("C:\qa\Foldreach.exe", 51, 10, 2.00, 4),
        @("C:\qa\Foldreach.exe", 52, 30, 4.00, 9),
        @("C:\other\Foldreach.exe", 53, 10, 150.00, 50)
    )) {
        [pscustomobject]@{Path=$item[0]; Id=$item[1]; StartTime=[datetime]::new($item[2])
            TotalProcessorTime=[timespan]::FromSeconds($item[3]); PrivateMemorySize64=$item[4]*1MB}
    }
}
$first = Get-TestDesktopSample "C:\qa\Foldreach.exe"
if ($first.privateMiB -ne 13 -or $first.times.Count -ne 2) { throw "Wrong process scope" }
$second = Get-TestDesktopSample "C:\qa\Foldreach.exe"
$second.times.Remove("52-30")
$second.times["52-40"] = 100.00
$second.times["51-10"] = 2.75
$usage = Get-TestDesktopUsage $first $second 1500
if ($usage.retained -ne 1 -or $usage.cpuPercent -ne 50 -or $usage.privateMiBAfter -ne 13 -or
    ($usage | ConvertTo-Json) -match '52-40|51-10|Foldreach') { throw "Unexpected result or private fields" }
if ($null -ne (Get-TestDesktopUsage $first $second 0)) { throw "Invalid interval accepted" }
if ($null -ne (Get-TestDesktopUsage $first $null 200)) { throw "Missing sample accepted" }
$second.times["51-10"] = 0.5
if ($null -ne (Get-TestDesktopUsage $first $second 1000)) { throw "Counter reset accepted" }
Write-Output "PASS Windows sample scope, CPU interval and process replacement"

# Query a fabricated directory listing. Only the presence of a dump may escape.
function Get-ChildItem($LiteralPath, $Filter, [switch]$File, [switch]$Force, [switch]$Recurse, $ErrorAction) {
    if ($LiteralPath -ne 'probe' -or $Filter -ne '*.dmp' -or -not $File -or -not $Recurse) {
        throw 'Unexpected dump scope'
    }
    if ($script:entries -eq 2) { throw 'Private path unavailable' }
    if ($script:entries -eq 1) { return [pscustomobject]@{Name='sensitive.dmp'} }
}
$script:entries=0
if ($false -ne (Test-ProfileDump 'probe')) { throw 'Clean profile check failed' }
$script:entries=1
$flag=Test-ProfileDump 'probe'
if ($flag -isnot [bool] -or -not $flag) { throw 'Dump flag must be boolean' }
$script:entries=2
if ($null -ne (Test-ProfileDump 'probe')) { throw 'Unreadable directory must remain unknown' }
Write-Output "PASS Windows dump presence only, scoped to the temporary test profile"
