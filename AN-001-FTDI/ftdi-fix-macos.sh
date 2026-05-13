#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Labs16 UXB — FTDI WebUSB Driver Fix (macOS)
# AN-001 · github.com/labs16
#
# Detects connected FTDI devices and applies the appropriate fix for your
# macOS version:
#
#   macOS 10.14–11  (Mojave–Big Sur)       kext approach via kextunload
#   macOS 12+       (Monterey and later)   System Extension — see notes
#
# Usage:
#   sudo ./ftdi-fix-macos.sh              # interactive mode
#   sudo ./ftdi-fix-macos.sh --session    # unload FTDI driver this session only
#   sudo ./ftdi-fix-macos.sh --status     # report current state
#   sudo ./ftdi-fix-macos.sh --revert     # reload FTDI driver
#
# Requirements: macOS 10.14+, bash 3.2+, system_profiler (built-in)
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# ── Constants ──────────────────────────────────────────────────────────────────

FTDI_VID="0x0403"
FTDI_KEXT_ID="com.apple.driver.AppleUSBFTDI"
FTDI_SYSEXT_ID="com.apple.driver.AppleUSBSerialDrivers"

FTDI_PIDS=("0x6001" "0x6010" "0x6011" "0x6014" "0x6015")
declare -A FTDI_CHIP_NAMES=(
    ["0x6001"]="FT232R"
    ["0x6010"]="FT2232H (Dual RS232-HS)"
    ["0x6011"]="FT4232H"
    ["0x6014"]="FT232H"
    ["0x6015"]="FT230X"
)

# ── Colours ────────────────────────────────────────────────────────────────────

RED='\033[0;31m'; YELLOW='\033[1;33m'; GREEN='\033[0;32m'
CYAN='\033[0;36m'; GRAY='\033[0;37m'; WHITE='\033[1;37m'; NC='\033[0m'

ok()   { echo -e "  ${GREEN}[OK]${NC}  $*"; }
warn() { echo -e "  ${YELLOW}[!!]${NC}  $*"; }
info() { echo -e "  ${GRAY}[--]${NC}  $*"; }
err()  { echo -e "  ${RED}[XX]${NC}  $*"; }
hdr()  { echo -e "\n${CYAN}──────────────────────────────────────────────────────────${NC}"; \
          echo -e "${CYAN}  $*${NC}"; \
          echo -e "${CYAN}──────────────────────────────────────────────────────────${NC}"; }

# ── OS Detection ───────────────────────────────────────────────────────────────

get_macos_version() {
    sw_vers -productVersion
}

get_major_version() {
    sw_vers -productVersion | cut -d. -f1
}

get_minor_version() {
    sw_vers -productVersion | cut -d. -f2
}

is_apple_silicon() {
    [[ "$(uname -m)" == "arm64" ]]
}

driver_type() {
    # Returns: "kext" for macOS ≤11, "sysext" for macOS ≥12
    local major
    major=$(get_major_version)
    if [[ "$major" -ge 12 ]]; then
        echo "sysext"
    else
        echo "kext"
    fi
}

# ── Device Detection ───────────────────────────────────────────────────────────

detect_ftdi_devices() {
    # Uses system_profiler to find USB devices with FTDI vendor ID
    local found=()
    local profiler_output
    profiler_output=$(system_profiler SPUSBDataType 2>/dev/null)

    local device_name=""
    local in_device=false

    while IFS= read -r line; do
        # Detect product entry
        if [[ "$line" =~ ^[[:space:]]+([^:]+):[[:space:]]*$ ]]; then
            device_name="${BASH_REMATCH[1]}"
        fi
        # Detect Vendor ID matching FTDI
        if [[ "$line" =~ Vendor\ ID:\ *0x0403 ]]; then
            # Read the next Product ID line from remaining output
            in_device=true
        fi
        if $in_device && [[ "$line" =~ Product\ ID:\ *(0x[0-9a-fA-F]+) ]]; then
            local pid="${BASH_REMATCH[1],,}"
            local chip_name="${FTDI_CHIP_NAMES[$pid]:-Unknown FTDI ($pid)}"
            found+=("$chip_name ($pid)")
            in_device=false
        fi
    done <<< "$profiler_output"

    printf '%s\n' "${found[@]:-}"
}

# ── Kext Approach (macOS ≤11) ──────────────────────────────────────────────────

kext_is_loaded() {
    kextstat 2>/dev/null | grep -q "$FTDI_KEXT_ID"
}

do_kext_unload() {
    if kext_is_loaded; then
        kextunload -b "$FTDI_KEXT_ID" 2>/dev/null && {
            ok "Unloaded kext: $FTDI_KEXT_ID"
        } || {
            err "kextunload failed. Try rebooting and running this script immediately after login."
            return 1
        }
    else
        info "Kext $FTDI_KEXT_ID is not currently loaded — nothing to unload."
    fi
}

do_kext_reload() {
    if ! kext_is_loaded; then
        kextload -b "$FTDI_KEXT_ID" 2>/dev/null && {
            ok "Reloaded kext: $FTDI_KEXT_ID"
        } || {
            warn "kextload failed. The kext may reload automatically on next replug or reboot."
        }
    else
        info "Kext $FTDI_KEXT_ID is already loaded."
    fi
}

kext_status() {
    if kext_is_loaded; then
        warn "FTDI kext is LOADED — WebUSB will be blocked"
    else
        ok   "FTDI kext is NOT loaded — WebUSB should be able to claim the interface"
    fi
}

# ── System Extension Approach (macOS ≥12) ─────────────────────────────────────

sysext_is_active() {
    systemextensionsctl list 2>/dev/null | grep -q "AppleUSBSerial\|AppleUSBFTDI" || return 1
}

print_monterey_guidance() {
    echo ""
    warn "macOS 12+ (Monterey and later) detected."
    echo ""
    echo -e "  ${WHITE}On modern macOS, Apple's FTDI driver is a DriverKit System Extension.${NC}"
    echo -e "  System Extensions cannot be unloaded with kextunload."
    echo ""
    echo -e "  ${CYAN}Options — in order of recommendation:${NC}"
    echo ""
    echo "  ┌─────────────────────────────────────────────────────────────────┐"
    echo "  │  Option A  Use a non-FTDI dongle (easiest, no OS changes)       │"
    echo "  │                                                                  │"
    echo "  │  Chipsets that work with WebUSB on macOS without driver fixes:  │"
    echo "  │    • CP2112   (Silicon Labs) — HID-based, WebHID, zero config   │"
    echo "  │    • MCP2221A (Microchip)    — HID-based, WebHID, zero config   │"
    echo "  │    • CH347    (WCH)          — WebUSB friendly                  │"
    echo "  └─────────────────────────────────────────────────────────────────┘"
    echo ""
    echo "  ┌─────────────────────────────────────────────────────────────────┐"
    echo "  │  Option B  Disable SIP + remove System Extension (advanced)     │"
    echo "  │                                                                  │"
    echo "  │  ⚠️  This reduces system security. Development machines only.   │"
    echo "  │                                                                  │"
    echo "  │  1. Reboot into Recovery Mode:                                  │"
    if is_apple_silicon; then
    echo "  │       Hold power button → Loading startup options               │"
    else
    echo "  │       Hold ⌘R at startup                                        │"
    fi
    echo "  │  2. Open Terminal from Utilities menu                           │"
    echo "  │  3. Run: csrutil disable                                        │"
    echo "  │  4. Reboot and run this script again with: --disable-sysext     │"
    echo "  └─────────────────────────────────────────────────────────────────┘"
    echo ""
    if is_apple_silicon; then
        echo "  ┌─────────────────────────────────────────────────────────────────┐"
        echo "  │  Option C  Apple Silicon — Reduced Security mode                │"
        echo "  │                                                                  │"
        echo "  │  1. Shut down completely                                         │"
        echo "  │  2. Hold power button until 'Loading startup options' appears   │"
        echo "  │  3. Select volume → Continue → Options                          │"
        echo "  │  4. Startup Security Utility → Reduced Security                 │"
        echo "  │     + Allow user management of kernel extensions               │"
        echo "  │  5. Then proceed with Option B steps from Recovery Terminal     │"
        echo "  └─────────────────────────────────────────────────────────────────┘"
        echo ""
    fi
}

do_disable_sysext() {
    # Only callable after SIP is already disabled by the user
    local sip_status
    sip_status=$(csrutil status 2>/dev/null || echo "unknown")

    if [[ "$sip_status" == *"enabled"* ]]; then
        err "SIP is still enabled. You must disable SIP in Recovery Mode first."
        info "See --help or AN-001 for instructions."
        return 1
    fi

    warn "SIP is disabled. Proceeding with System Extension removal."
    echo ""

    # List system extensions to find the FTDI-related one
    local ext_list
    ext_list=$(systemextensionsctl list 2>/dev/null)
    echo "$ext_list"
    echo ""

    # Look for team ID
    local team_id
    team_id=$(echo "$ext_list" | grep -oE '[A-Z0-9]{10}.*AppleUSBSerial' | awk '{print $1}' | head -1)

    if [[ -z "$team_id" ]]; then
        warn "Could not auto-detect FTDI System Extension team ID."
        info "Run 'systemextensionsctl list' and look for AppleUSBSerial or AppleUSBFTDI."
        info "Then run: sudo systemextensionsctl uninstall <TEAM_ID> $FTDI_SYSEXT_ID"
        return 1
    fi

    systemextensionsctl uninstall "$team_id" "$FTDI_SYSEXT_ID" && {
        ok "System Extension uninstalled: $FTDI_SYSEXT_ID"
        info "Replug your FTDI device and try connecting via UXB."
    } || {
        err "systemextensionsctl uninstall failed."
        info "You may need to perform this step manually in Recovery Terminal."
    }
}

# ── Status ─────────────────────────────────────────────────────────────────────

show_status() {
    local version
    version=$(get_macos_version)
    local arch
    arch=$(uname -m)
    local drv_type
    drv_type=$(driver_type)

    echo ""
    info "macOS version : $version ($arch)"
    info "Driver type   : $drv_type"
    echo ""

    local devices
    mapfile -t devices < <(detect_ftdi_devices)

    if [[ ${#devices[@]} -eq 0 ]]; then
        warn "No FTDI devices currently detected (is the dongle plugged in?)"
    else
        echo -e "  ${WHITE}Connected FTDI devices:${NC}"
        for d in "${devices[@]}"; do
            echo "    • $d"
        done
    fi

    echo ""

    if [[ "$drv_type" == "kext" ]]; then
        kext_status
    else
        if sysext_is_active; then
            warn "FTDI System Extension is active — WebUSB will be blocked on macOS 12+"
        else
            ok   "No active FTDI System Extension detected"
        fi
        info "Run this script for guidance on macOS 12+ fixes."
    fi
    echo ""
}

# ── Interactive ────────────────────────────────────────────────────────────────

interactive_menu() {
    local drv_type
    drv_type=$(driver_type)
    local version
    version=$(get_macos_version)

    echo ""
    info "macOS $version detected — driver type: $drv_type"
    echo ""

    local devices
    mapfile -t devices < <(detect_ftdi_devices)

    if [[ ${#devices[@]} -eq 0 ]]; then
        warn "No FTDI devices found. Is the dongle plugged in?"
    else
        echo -e "  ${WHITE}Connected FTDI devices:${NC}"
        for d in "${devices[@]}"; do
            echo "    • $d"
        done
    fi

    echo ""

    if [[ "$drv_type" == "kext" ]]; then
        echo "  What would you like to do?"
        echo ""
        echo "  [1]  Session fix — unload FTDI kext until next reboot"
        echo "  [2]  Revert     — reload FTDI kext"
        echo "  [3]  Status     — show current driver state"
        echo "  [4]  Exit"
        echo ""
        read -rp "  Choice [1-4]: " choice

        case "$choice" in
            1)
                hdr "Session Fix — Unloading FTDI kext"
                do_kext_unload
                echo ""
                ok "Done. Reload the UXB page and try connecting."
                info "The kext will reload after reboot. Re-run this script as needed."
                ;;
            2)
                hdr "Revert — Reloading FTDI kext"
                do_kext_reload
                ;;
            3)
                hdr "Status"
                kext_status
                ;;
            4) exit 0 ;;
            *) err "Invalid choice."; exit 1 ;;
        esac
    else
        # macOS 12+
        print_monterey_guidance

        echo "  [1]  Show current System Extension status"
        echo "  [2]  Attempt System Extension removal (requires SIP disabled)"
        echo "  [3]  Exit"
        echo ""
        read -rp "  Choice [1-3]: " choice

        case "$choice" in
            1) systemextensionsctl list 2>/dev/null || warn "systemextensionsctl not available" ;;
            2) do_disable_sysext ;;
            3) exit 0 ;;
            *) err "Invalid choice."; exit 1 ;;
        esac
    fi
}

# ── Entry Point ────────────────────────────────────────────────────────────────

echo ""
echo -e "  ${WHITE}Labs16 UXB — FTDI WebUSB Driver Fix${NC}"
echo -e "  ${GRAY}AN-001 · macOS Helper Script${NC}"

if [[ $EUID -ne 0 ]]; then
    err "This script must be run as root (use sudo)."
    exit 1
fi

case "${1:-}" in
    --session)
        if [[ "$(driver_type)" == "kext" ]]; then
            hdr "Session Fix — Unload FTDI kext"
            do_kext_unload
        else
            hdr "macOS 12+ — Session Fix Not Available via kext"
            print_monterey_guidance
        fi
        ;;
    --revert)
        if [[ "$(driver_type)" == "kext" ]]; then
            hdr "Revert — Reload FTDI kext"
            do_kext_reload
        else
            info "On macOS 12+, revert by re-enabling SIP in Recovery Mode."
        fi
        ;;
    --status)
        hdr "Status"
        show_status
        ;;
    --disable-sysext)
        hdr "Disable FTDI System Extension (macOS 12+)"
        do_disable_sysext
        ;;
    "")
        interactive_menu
        ;;
    --help | -h)
        echo ""
        echo "  Usage: sudo $0 [option]"
        echo ""
        echo "  Options:"
        echo "    (none)            Interactive mode"
        echo "    --session         Unload FTDI driver for this session only"
        echo "    --revert          Reload FTDI driver"
        echo "    --status          Show driver status"
        echo "    --disable-sysext  Remove FTDI System Extension (macOS 12+, requires SIP disabled)"
        echo ""
        ;;
    *)
        echo "Unknown option: $1  (use --help for usage)"
        exit 1
        ;;
esac

echo ""
