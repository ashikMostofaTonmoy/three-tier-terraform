# A small system report, run by Jenkins on a Windows agent (README §8).
# Exits non-zero if drive C: is over $Threshold % full, so the Jenkins
# stage turns red.
param([int]$Threshold = 90)
$ErrorActionPreference = 'Stop'

$os  = Get-CimInstance Win32_OperatingSystem
$c   = Get-PSDrive C
$memUsedGB  = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 1)
$memTotalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
$used = [math]::Round($c.Used / ($c.Used + $c.Free) * 100)

"host      : $env:COMPUTERNAME"
"os        : $($os.Caption) ($($os.Version))"
"user      : $env:USERNAME"
"cpus      : $env:NUMBER_OF_PROCESSORS"
"memory    : $memUsedGB GB used of $memTotalGB GB"
"disk C:   : $used% used (limit $Threshold%)"
if ($used -gt $Threshold) {
    "FAIL: drive C: is over $Threshold%"
    exit 1
}
"OK"
