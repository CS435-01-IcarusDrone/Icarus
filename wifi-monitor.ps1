<#
.SYNOPSIS
    Checks Wi-Fi and internet connectivity on a schedule and stops when the connection drops.

.DESCRIPTION
    Every few minutes (5 by default) the script checks that:
      1. The Wi-Fi adapter is connected, and
      2. At least one test host on the internet can be reached.
    Each check is written to a log file next to the script. When a check fails, it is retried a
    few times to rule out a momentary blip. If it still fails, the script logs how long the
    machine stayed online and exits.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\wifi-monitor.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\wifi-monitor.ps1 -IntervalMinutes 1 -ConfirmAttempts 2
#>

param(
    # Minutes between checks.
    [double]$IntervalMinutes = 5,

    # How many times to re-check after a failure before declaring the connection lost.
    [int]$ConfirmAttempts = 3,

    # Seconds to wait between those re-checks.
    [int]$ConfirmDelaySeconds = 20,

    # Where to write the log. Defaults to wifi-monitor.log next to this script.
    [string]$LogPath = ""
)

if ($IntervalMinutes -le 0) { throw "IntervalMinutes must be greater than 0." }

if (-not $LogPath) {
    $dir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
    $LogPath = Join-Path $dir "wifi-monitor.log"
}

# Internet hosts to test. The connection counts as online if ANY of them answers.
# TCP port 443 is used instead of ping because many school networks block ping.
$Targets = @(
    @{ Name = "1.1.1.1";                    Port = 443 },
    @{ Name = "8.8.8.8";                    Port = 443 },
    @{ Name = "controlplane.tailscale.com"; Port = 443 }
)

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0}  {1,-5}  {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $line
    Add-Content -Path $LogPath -Value $line
}

function Format-Duration {
    param([TimeSpan]$Span)
    "{0}h {1:00}m {2:00}s" -f [math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds
}

function Get-WifiAdapter {
    # NdisPhysicalMedium 9 = Native 802.11 (a wireless adapter).
    Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.NdisPhysicalMedium -eq 9 }
}

function Get-WifiSsid {
    try {
        $match = netsh wlan show interfaces 2>$null |
            Select-String -Pattern '^\s*SSID\s*:\s*(.+)$' |
            Select-Object -First 1
        if ($match) { return $match.Matches[0].Groups[1].Value.Trim() }
    } catch { }
    return $null
}

function Test-TcpPort {
    param([string]$ComputerName, [int]$Port, [int]$TimeoutMs = 3000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $task = $client.ConnectAsync($ComputerName, $Port)
        if ($task.Wait($TimeoutMs)) { return $client.Connected }
        return $false
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

function Test-Connectivity {
    $result = [ordered]@{ Ok = $false; Reason = ""; Reached = @() }

    if ($HasWifiAdapter) {
        $connected = @(Get-WifiAdapter | Where-Object { $_.Status -eq "Up" })
        if ($connected.Count -eq 0) {
            $result.Reason = "Wi-Fi adapter is not connected"
            return [pscustomobject]$result
        }
    }

    foreach ($t in $Targets) {
        if (Test-TcpPort -ComputerName $t.Name -Port $t.Port) {
            $result.Reached += $t.Name
        }
    }

    if ($result.Reached.Count -gt 0) {
        $result.Ok = $true
    } else {
        $result.Reason = "no internet (none of the test hosts could be reached)"
    }
    return [pscustomobject]$result
}

# --- Setup -------------------------------------------------------------------

$HasWifiAdapter = $false
try { $HasWifiAdapter = @(Get-WifiAdapter).Count -gt 0 } catch { }

$start     = Get-Date
$lastOk    = $null
$lastCheck = $null
$checks    = 0
$dropped   = $false

Write-Log "Monitoring started on $env:COMPUTERNAME. Checking every $IntervalMinutes minute(s)."
Write-Log "Log file: $LogPath"
if (-not $HasWifiAdapter) {
    Write-Log "No Wi-Fi adapter found. Only internet access will be checked." "WARN"
}

# --- Main loop ---------------------------------------------------------------

try {
    while ($true) {
        $now = Get-Date
        if ($lastCheck) {
            $gap = $now - $lastCheck
            if ($gap.TotalMinutes -gt ($IntervalMinutes * 2)) {
                Write-Log ("Checks were paused for {0}. The computer may have been asleep." -f (Format-Duration $gap)) "WARN"
            }
        }
        $lastCheck = $now
        $checks++

        $r = Test-Connectivity
        $attempt = 0
        while (-not $r.Ok -and $attempt -lt $ConfirmAttempts) {
            $attempt++
            Write-Log ("Check failed: {0}. Re-checking ({1}/{2}) in {3}s..." -f $r.Reason, $attempt, $ConfirmAttempts, $ConfirmDelaySeconds) "WARN"
            Start-Sleep -Seconds $ConfirmDelaySeconds
            $r = Test-Connectivity
        }

        if ($r.Ok) {
            $lastOk = Get-Date
            $ssid = Get-WifiSsid
            $ssidText = if ($ssid) { $ssid } else { "unknown" }
            Write-Log ("Online. Up for {0}. Wi-Fi: {1}. Reached: {2}" -f (Format-Duration ($lastOk - $start)), $ssidText, ($r.Reached -join ", "))
        } else {
            $dropped = $true
            $detected = Get-Date
            Write-Log "CONNECTION LOST: $($r.Reason)." "ERROR"
            if ($lastOk) {
                Write-Log ("Last successful check: {0:yyyy-MM-dd HH:mm:ss}" -f $lastOk) "ERROR"
                Write-Log ("Stayed online for at least {0}. The drop happened between {1:HH:mm:ss} and {2:HH:mm:ss}." -f (Format-Duration ($lastOk - $start)), $lastOk, $detected) "ERROR"
            } else {
                Write-Log "The connection was already down on the first check." "ERROR"
            }
            Write-Log "Monitoring stopped after $checks check(s)."
            exit 1
        }

        Start-Sleep -Seconds ([int][math]::Round($IntervalMinutes * 60))
    }
}
finally {
    # Runs if someone presses Ctrl+C before a drop is detected.
    if (-not $dropped) {
        $upFor = if ($lastOk) { Format-Duration ($lastOk - $start) } else { "0h 00m 00s" }
        Write-Log "Monitoring stopped manually after $checks check(s). Online the whole time (at least $upFor)."
    }
}
