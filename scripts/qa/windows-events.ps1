# Read only Application Error records for the temporary executable.
# Never return the event message, path, user or diagnostic memory.
function Get-TestFaults([datetime] $Since, [string] $Binary) {
    $errorsFound = [Collections.Generic.List[object]]::new()
    $available = $true
    try {
        $filter = @{LogName="Application"; ProviderName="Application Error"; Id=1000; StartTime=$Since}
        foreach ($record in (Get-WinEvent -FilterHashtable $filter -ErrorAction Stop)) {
            $values = @{}
            foreach ($item in ([xml] $record.ToXml()).Event.EventData.Data) {
                $values[$item.GetAttribute("Name")] = $item.InnerText
            }
            if ($values["AppPath"] -ne $Binary) { continue }
            $module = $values["ModuleName"]
            $code = $values["ExceptionCode"]
            if ($module -notmatch '^[A-Za-z0-9._-]{1,64}$') { $module = "unknown" }
            if ($code -notmatch '^(0x)?[a-f0-9]{8}$') { $code = "unknown" }
            $errorsFound.Add([pscustomobject]@{module=$module; code=$code})
        }
    } catch {
        $available = $_.FullyQualifiedErrorId -like "NoMatchingEventsFound*"
    }
    return [pscustomobject]@{available=$available; faults=$errorsFound.ToArray()}
}

# Inspect names in the disposable profile only. Never read dump memory or
# serialize file names. If enumeration fails, coverage is unknown.
function Test-ProfileDump([string] $ProfilePath) {
    try {
        $found = Get-ChildItem -LiteralPath $ProfilePath -Filter '*.dmp' -File -Force -Recurse -ErrorAction Stop |
            Select-Object -First 1
        return ($null -ne $found)
    } catch { return $null }
}

# Sample only processes running this extracted binary. PID and creation time
# are temporary join keys. They must never be serialized in the test report.
function Get-TestDesktopSample([string] $Binary) {
    $times = @{}
    $bytes = 0L
    try {
        foreach ($item in (Get-Process -Name "Foldreach" -ErrorAction Stop)) {
            if ($item.Path -ne $Binary) { continue }
            $key = "{0}-{1}" -f $item.Id, $item.StartTime.Ticks
            $times[$key] = $item.TotalProcessorTime.TotalSeconds
            $bytes += $item.PrivateMemorySize64
        }
    } catch { return $null }
    if ($times.Count -eq 0) { return $null }
    return [pscustomobject]@{times=$times; privateMiB=[Math]::Round($bytes / 1MB, 2)}
}

function Get-TestDesktopUsage($First, $Last, [double] $Milliseconds) {
    if ($null -eq $First -or $null -eq $Last -or $Milliseconds -le 0) { return $null }
    $cpu = 0.0
    $retained = 0
    foreach ($key in $Last.times.Keys) {
        if (-not $First.times.ContainsKey($key)) { continue }
        $elapsed = $Last.times[$key] - $First.times[$key]
        if ($elapsed -lt 0) { return $null }
        $cpu += $elapsed
        $retained++
    }
    if ($retained -eq 0) { return $null }
    return [pscustomobject]@{
        processesBefore=$First.times.Count; processesAfter=$Last.times.Count; retained=$retained
        cpuPercent=[Math]::Round(100000 * $cpu / $Milliseconds, 2)
        privateMiBBefore=$First.privateMiB; privateMiBAfter=$Last.privateMiB
        sampleMs=[Math]::Round($Milliseconds, 1)
    }
}
