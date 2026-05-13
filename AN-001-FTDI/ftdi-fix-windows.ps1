#Requires -Version 5.1
<#
.SYNOPSIS
    Labs16 UXB — FTDI WebUSB Driver Fix (Windows)

.DESCRIPTION
    Detects connected FTDI USB devices, reports their current driver assignment,
    optionally downloads Zadig, and verifies that WinUSB is active after the fix.

    Run this script before and after using Zadig to confirm the fix is applied.

.NOTES
    Labs16 · AN-001 · github.com/labs16
    Requires: Windows 10 or 11, PowerShell 5.1+
    Must be run as Administrator for driver information queries.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ── Constants ───────────────────────────────────────────────────────────────────

$FTDI_VID = "VID_0403"

$FTDI_PIDS = @{
    "PID_6001" = "FT232R  (single UART)"
    "PID_6010" = "FT2232H (dual — Dual RS232-HS)"
    "PID_6011" = "FT4232H (quad)"
    "PID_6014" = "FT232H  (single high-speed)"
    "PID_6015" = "FT230X  (single low-cost)"
}

$ZADIG_URL  = "https://github.com/pbatard/rufus/releases/download/Zadig_2.9/zadig-2.9.exe"
$ZADIG_PATH = "$env:TEMP\zadig.exe"

# ── Helpers ──────────────────────────────────────────────────────────────────────

function Write-Header {
    param([string]$Text)
    Write-Host ""
    Write-Host ("─" * 60) -ForegroundColor DarkGray
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ("─" * 60) -ForegroundColor DarkGray
}

function Write-Ok   { param([string]$Msg) Write-Host "  [OK]  $Msg" -ForegroundColor Green  }
function Write-Warn { param([string]$Msg) Write-Host "  [!!]  $Msg" -ForegroundColor Yellow }
function Write-Info { param([string]$Msg) Write-Host "  [--]  $Msg" -ForegroundColor Gray   }
function Write-Err  { param([string]$Msg) Write-Host "  [XX]  $Msg" -ForegroundColor Red    }

function Require-Admin {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
        Write-Err "This script must be run as Administrator."
        Write-Info "Right-click PowerShell and choose 'Run as administrator', then re-run."
        exit 1
    }
}

# ── Device Detection ─────────────────────────────────────────────────────────────

function Get-FtdiDevices {
    $devices = @()

    # Query PnP devices matching FTDI VID
    $pnpDevices = Get-PnpDevice -ErrorAction SilentlyContinue |
        Where-Object { $_.InstanceId -match $FTDI_VID }

    foreach ($dev in $pnpDevices) {
        $pid = $null
        $description = "Unknown FTDI chip"
        foreach ($entry in $FTDI_PIDS.GetEnumerator()) {
            if ($dev.InstanceId -match $entry.Key) {
                $pid         = $entry.Key
                $description = $entry.Value
                break
            }
        }

        # Get the driver currently assigned
        $driverName = "None / Unknown"
        try {
            $driverQuery = Get-WmiObject Win32_PnPSignedDriver -Filter "DeviceID='$($dev.InstanceId -replace '\\','\\\\')'" -ErrorAction SilentlyContinue
            if ($driverQuery -and $driverQuery.DriverName) {
                $driverName = $driverQuery.DriverName
            }
        } catch {
            # WMI may not always resolve driver name; fall through
        }

        $devices += [PSCustomObject]@{
            FriendlyName = $dev.FriendlyName
            InstanceId   = $dev.InstanceId
            Status       = $dev.Status
            Chip         = $description
            DriverName   = $driverName
        }
    }

    return $devices
}

function Test-WinUsbActive {
    param([string]$InstanceId)
    try {
        $drv = Get-WmiObject Win32_PnPSignedDriver `
            -Filter "DeviceID='$($InstanceId -replace '\\','\\\\')'" `
            -ErrorAction SilentlyContinue
        if ($drv -and $drv.DriverName -match "WinUSB|winusb") {
            return $true
        }
    } catch { }
    return $false
}

# ── Zadig Download ───────────────────────────────────────────────────────────────

function Get-Zadig {
    if (Test-Path $ZADIG_PATH) {
        Write-Ok "Zadig already present at: $ZADIG_PATH"
        return $true
    }

    Write-Info "Downloading Zadig from GitHub releases..."
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $ZADIG_URL -OutFile $ZADIG_PATH -UseBasicParsing
        Write-Ok "Downloaded: $ZADIG_PATH"
        return $true
    } catch {
        Write-Err "Download failed: $_"
        Write-Info "Download manually from: https://zadig.akeo.ie"
        return $false
    }
}

# ── Main ─────────────────────────────────────────────────────────────────────────

Clear-Host
Write-Host ""
Write-Host "  Labs16 UXB — FTDI WebUSB Driver Fix" -ForegroundColor White
Write-Host "  AN-001 · Windows Helper Script" -ForegroundColor DarkGray
Write-Host ""

Require-Admin

# ── Step 1: Detect FTDI devices ──────────────────────────────────────────────────

Write-Header "Step 1 — Scanning for FTDI USB devices"

$devices = Get-FtdiDevices

if ($devices.Count -eq 0) {
    Write-Warn "No FTDI devices found."
    Write-Info "Make sure the dongle is plugged in and try again."
    Write-Info "If the device is very new, Windows may not have enumerated it yet."
    exit 0
}

Write-Host ""
$i = 1
foreach ($dev in $devices) {
    Write-Host "  [$i] $($dev.FriendlyName)" -ForegroundColor White
    Write-Info "Chip       : $($dev.Chip)"
    Write-Info "Instance   : $($dev.InstanceId)"
    Write-Info "Status     : $($dev.Status)"
    Write-Info "Driver     : $($dev.DriverName)"

    $needsFix = -not (Test-WinUsbActive -InstanceId $dev.InstanceId)
    if ($needsFix) {
        Write-Warn "WinUSB is NOT active — this interface will block WebUSB"
    } else {
        Write-Ok   "WinUSB is active — this interface should work with WebUSB"
    }
    Write-Host ""
    $i++
}

# ── Step 2: Check if fix is already applied ──────────────────────────────────────

Write-Header "Step 2 — Assess fix requirement"

$needsFixCount = ($devices | Where-Object { -not (Test-WinUsbActive -InstanceId $_.InstanceId) }).Count

if ($needsFixCount -eq 0) {
    Write-Ok "All detected FTDI devices already have WinUSB active."
    Write-Info "If you are still seeing 'Claim Interface failed', try:"
    Write-Info "  1. Reload the UXB page (Ctrl+Shift+R)"
    Write-Info "  2. Unplug and replug the dongle"
    Write-Info "  3. Check chrome://device-log/ for detailed error messages"
    exit 0
}

Write-Warn "$needsFixCount device interface(s) need the WinUSB driver replacement."
Write-Host ""

# ── Step 3: Offer Zadig ──────────────────────────────────────────────────────────

Write-Header "Step 3 — Apply fix with Zadig"

Write-Host ""
Write-Host "  Zadig will replace the FTDI serial driver with WinUSB." -ForegroundColor White
Write-Host "  This change persists across reboots." -ForegroundColor White
Write-Host "  You can revert it at any time by running Zadig again." -ForegroundColor White
Write-Host ""

$response = Read-Host "  Download and launch Zadig now? [Y/n]"
if ($response -match "^[Nn]") {
    Write-Info "Skipped. Download Zadig manually from https://zadig.akeo.ie"
    exit 0
}

$downloaded = Get-Zadig
if (-not $downloaded) { exit 1 }

Write-Host ""
Write-Host "  Zadig Instructions:" -ForegroundColor Cyan
Write-Host ""
Write-Host "   1.  In Zadig: Options → List All Devices"
Write-Host "   2.  Select your FTDI interface from the drop-down"
Write-Host "       (e.g. 'Dual RS232-HS (Interface 0)')"
Write-Host "   3.  Set the right-side driver to: WinUSB"
Write-Host "   4.  Click 'Replace Driver' (or 'Install Driver')"
Write-Host "   5.  Wait for completion, then close Zadig"
Write-Host "   6.  Re-run this script to verify the fix"
Write-Host ""
Write-Host "  For FT2232H / FT4232H: replace only the interface(s) used by UXB."
Write-Host "  Other interfaces can keep their serial port drivers."
Write-Host ""

Start-Process -FilePath $ZADIG_PATH
Write-Ok "Zadig launched. Follow the instructions above."
Write-Host ""
Write-Info "After completing Zadig, press Enter to verify..."
Read-Host | Out-Null

# ── Step 4: Verify ───────────────────────────────────────────────────────────────

Write-Header "Step 4 — Verification"

$devices = Get-FtdiDevices
$allFixed = $true

foreach ($dev in $devices) {
    $fixed = Test-WinUsbActive -InstanceId $dev.InstanceId
    if ($fixed) {
        Write-Ok "$($dev.FriendlyName) — WinUSB active"
    } else {
        Write-Warn "$($dev.FriendlyName) — WinUSB NOT detected (driver: $($dev.DriverName))"
        $allFixed = $false
    }
}

Write-Host ""
if ($allFixed) {
    Write-Ok "Fix verified. Return to the UXB application and try connecting."
} else {
    Write-Warn "Some interfaces may not be fixed yet."
    Write-Info "If you only replaced one interface of a dual/quad device, this is expected."
    Write-Info "If you expected WinUSB on all interfaces and it is not showing, repeat the Zadig steps."
}

Write-Host ""
Write-Host "  Troubleshooting tips:" -ForegroundColor DarkGray
Write-Host "   - Unplug and replug the dongle after driver replacement" -ForegroundColor DarkGray
Write-Host "   - Reload UXB (Ctrl+Shift+R) before retrying connection" -ForegroundColor DarkGray
Write-Host "   - Open chrome://device-log/ for detailed WebUSB error messages" -ForegroundColor DarkGray
Write-Host "   - If Windows Update reverted the fix, re-run Zadig" -ForegroundColor DarkGray
Write-Host ""
