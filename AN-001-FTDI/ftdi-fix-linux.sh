#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Labs16 UXB — FTDI WebUSB Driver Fix (Linux)
# AN-001 · github.com/labs16
#
# Detects connected FTDI devices, unbinds ftdi_sio for the current session,
# or installs a persistent udev rule so the fix survives reboots.
#
# Usage:
#   sudo ./ftdi-fix-linux.sh              # interactive mode
#   sudo ./ftdi-fix-linux.sh --session    # non-interactive session unbind
#   sudo ./ftdi-fix-linux.sh --persistent # non-interactive udev rule install
#   sudo ./ftdi-fix-linux.sh --status     # show current binding status only
#   sudo ./ftdi-fix-linux.sh --revert     # remove udev rule and re-bind
#
# Requirements: bash, lsusb (usbutils), udevadm, sudo
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# ── Constants ──────────────────────────────────────────────────────────────────

FTDI_VID="0403"
UDEV_RULE_FILE="/etc/udev/rules.d/99-ftdi-webusb.rules"

# PID → chip name → interface count
declare -A FTDI_PIDS=(
    ["6001"]="FT232R:1"
    ["6010"]="FT2232H:2"
    ["6011"]="FT4232H:4"
    ["6014"]="FT232H:1"
    ["6015"]="FT230X:1"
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

# ── Preflight ──────────────────────────────────────────────────────────────────

check_root() {
    if [[ $EUID -ne 0 ]]; then
        err "This script must be run as root (use sudo)."
        exit 1
    fi
}

check_deps() {
    local missing=()
    for cmd in lsusb udevadm; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        err "Missing required tools: ${missing[*]}"
        info "Install with: sudo apt install usbutils  (Debian/Ubuntu)"
        info "              sudo pacman -S usbutils     (Arch)"
        exit 1
    fi
}

# ── Device Detection ───────────────────────────────────────────────────────────

# Returns lines of: "PID CHIPNAME IFACE_COUNT SYSFS_PATH"
detect_ftdi_devices() {
    local results=()

    while IFS= read -r line; do
        # lsusb line: Bus 003 Device 007: ID 0403:6010 ...
        if [[ "$line" =~ ID\ 0403:([0-9a-fA-F]{4}) ]]; then
            local pid="${BASH_REMATCH[1],,}"  # lowercase
            local bus dev
            bus=$(echo "$line" | grep -oP 'Bus \K\d+')
            dev=$(echo  "$line" | grep -oP 'Device \K\d+')

            if [[ -z "${FTDI_PIDS[$pid]:-}" ]]; then
                continue  # not a chip we handle
            fi

            local chip_info="${FTDI_PIDS[$pid]}"
            local chip_name="${chip_info%%:*}"
            local iface_count="${chip_info##*:}"

            # Find the sysfs path: /sys/bus/usb/devices/<bus>-<port...>
            # The device number alone isn't enough; scan by matching busnum/devnum
            local sysfs_path=""
            while IFS= read -r sysdev; do
                local b d
                b=$(cat "$sysdev/busnum"  2>/dev/null || true)
                d=$(cat "$sysdev/devnum"  2>/dev/null || true)
                if [[ "$b" == "$((10#$bus))" && "$d" == "$((10#$dev))" ]]; then
                    sysfs_path="$sysdev"
                    break
                fi
            done < <(find /sys/bus/usb/devices -maxdepth 1 -name '[0-9]*-[0-9]*' ! -name '*:*' 2>/dev/null)

            if [[ -z "$sysfs_path" ]]; then
                warn "Could not resolve sysfs path for $chip_name (Bus $bus Dev $dev)"
                continue
            fi

            results+=("$pid $chip_name $iface_count $sysfs_path")
        fi
    done < <(lsusb)

    printf '%s\n' "${results[@]:-}"
}

# Check if a given sysfs interface path is bound to ftdi_sio
is_bound() {
    local iface_sysfs="$1"
    local driver_link="$iface_sysfs/driver"
    if [[ -L "$driver_link" ]]; then
        local driver
        driver=$(basename "$(readlink -f "$driver_link")")
        [[ "$driver" == "ftdi_sio" ]] && return 0
    fi
    return 1
}

# ── Session Unbind ─────────────────────────────────────────────────────────────

do_session_unbind() {
    local sysfs_path="$1"
    local iface_count="$2"
    local chip_name="$3"
    local sysfs_name
    sysfs_name=$(basename "$sysfs_path")
    local any_unbound=false

    for (( i=0; i<iface_count; i++ )); do
        local iface_key="${sysfs_name}:1.${i}"
        local iface_sysfs="${sysfs_path}:1.${i}"

        if is_bound "$iface_sysfs"; then
            echo "$iface_key" > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null && {
                ok "Unbound ftdi_sio from $chip_name interface $i ($iface_key)"
                any_unbound=true
            } || warn "Could not unbind $iface_key (may already be detached)"
        else
            info "$chip_name interface $i — not bound to ftdi_sio, skipping"
        fi
    done

    $any_unbound || info "Nothing to unbind for $chip_name"
}

# ── Persistent udev Rule ───────────────────────────────────────────────────────

udev_rule_for_pid() {
    local pid="$1"
    local iface_count="$2"

    local unbind_cmds=""
    for (( i=0; i<iface_count; i++ )); do
        unbind_cmds+="echo %k:1.$i > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true; "
    done

    echo "SUBSYSTEM==\"usb\", ATTRS{idVendor}==\"${FTDI_VID}\", ATTRS{idProduct}==\"${pid}\", ENV{ID_MM_DEVICE_IGNORE}=\"1\", RUN{program}+=\"/bin/sh -c '${unbind_cmds}'\""
}

install_udev_rule() {
    local devices_info=("$@")

    if [[ -f "$UDEV_RULE_FILE" ]]; then
        warn "Existing udev rule found at $UDEV_RULE_FILE"
        read -rp "  Overwrite? [y/N] " confirm
        [[ "$confirm" =~ ^[Yy]$ ]] || { info "Skipped."; return; }
    fi

    {
        echo "# Labs16 UXB — FTDI WebUSB driver fix"
        echo "# Prevents ftdi_sio from claiming FTDI devices at plug-in time"
        echo "# Generated by ftdi-fix-linux.sh · $(date -u +%Y-%m-%dT%H:%MZ)"
        echo "# To revert: sudo ./ftdi-fix-linux.sh --revert"
        echo ""
        echo "# Allow non-root WebUSB access (add user to plugdev group separately)"
        echo "SUBSYSTEM==\"usb\", ATTRS{idVendor}==\"${FTDI_VID}\", MODE=\"0664\", GROUP=\"plugdev\""
        echo ""

        # Emit a rule for every known FTDI PID regardless of what's currently connected
        for pid in "${!FTDI_PIDS[@]}"; do
            local chip_info="${FTDI_PIDS[$pid]}"
            local chip_name="${chip_info%%:*}"
            local iface_count="${chip_info##*:}"
            echo "# $chip_name"
            udev_rule_for_pid "$pid" "$iface_count"
        done
    } > "$UDEV_RULE_FILE"

    ok "udev rule written to $UDEV_RULE_FILE"

    udevadm control --reload-rules
    udevadm trigger
    ok "udev rules reloaded"

    info "Unplug and replug your FTDI device to activate the rule."
}

# ── Revert ─────────────────────────────────────────────────────────────────────

do_revert() {
    if [[ -f "$UDEV_RULE_FILE" ]]; then
        rm -f "$UDEV_RULE_FILE"
        ok "Removed $UDEV_RULE_FILE"
        udevadm control --reload-rules
        udevadm trigger
        ok "udev rules reloaded"
    else
        info "No udev rule found at $UDEV_RULE_FILE — nothing to remove"
    fi

    info "Re-binding ftdi_sio to any currently connected FTDI devices..."
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local pid chip_name iface_count sysfs_path
        read -r pid chip_name iface_count sysfs_path <<< "$line"
        local sysfs_name
        sysfs_name=$(basename "$sysfs_path")
        for (( i=0; i<iface_count; i++ )); do
            local iface_key="${sysfs_name}:1.${i}"
            echo "$iface_key" > /sys/bus/usb/drivers/ftdi_sio/bind 2>/dev/null \
                && ok "Re-bound $chip_name interface $i" \
                || info "$chip_name interface $i — bind failed or not available (may need replug)"
        done
    done < <(detect_ftdi_devices)

    info "You may need to unplug and replug the device for /dev/ttyUSBx to reappear."
}

# ── Status Display ─────────────────────────────────────────────────────────────

show_status() {
    local udev_active=false
    [[ -f "$UDEV_RULE_FILE" ]] && udev_active=true

    echo ""
    info "Persistent udev rule: $( $udev_active && echo 'INSTALLED' || echo 'not installed' )"
    echo ""

    local found=false
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        found=true
        local pid chip_name iface_count sysfs_path
        read -r pid chip_name iface_count sysfs_path <<< "$line"
        local sysfs_name
        sysfs_name=$(basename "$sysfs_path")

        echo -e "  ${WHITE}$chip_name${NC} (PID 0403:$pid)  →  $sysfs_name"
        for (( i=0; i<iface_count; i++ )); do
            local iface_sysfs="${sysfs_path}:1.${i}"
            if is_bound "$iface_sysfs"; then
                warn "  Interface $i — BOUND to ftdi_sio  (WebUSB will fail)"
            else
                ok   "  Interface $i — unbound  (WebUSB can claim)"
            fi
        done
        echo ""
    done < <(detect_ftdi_devices)

    $found || warn "No FTDI devices currently detected. Is the dongle plugged in?"
}

# ── Interactive Menu ───────────────────────────────────────────────────────────

interactive_menu() {
    local devices_info=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && devices_info+=("$line")
    done < <(detect_ftdi_devices)

    if [[ ${#devices_info[@]} -eq 0 ]]; then
        warn "No FTDI devices found. Is the dongle plugged in?"
        exit 0
    fi

    echo ""
    echo -e "  ${WHITE}Detected FTDI devices:${NC}"
    echo ""
    for line in "${devices_info[@]}"; do
        local pid chip_name iface_count sysfs_path
        read -r pid chip_name iface_count sysfs_path <<< "$line"
        echo -e "  • ${CYAN}$chip_name${NC}  (0403:$pid, $iface_count interface(s))  →  $(basename "$sysfs_path")"
    done

    echo ""
    echo "  What would you like to do?"
    echo ""
    echo "  [1]  Session fix    — unbind ftdi_sio now (lost on replug/reboot)"
    echo "  [2]  Persistent fix — install udev rule (recommended)"
    echo "  [3]  Revert         — remove udev rule and re-bind ftdi_sio"
    echo "  [4]  Status only    — show current binding state"
    echo "  [5]  Exit"
    echo ""
    read -rp "  Choice [1-5]: " choice

    case "$choice" in
        1)
            hdr "Session Fix — Unbinding ftdi_sio"
            for line in "${devices_info[@]}"; do
                local pid chip_name iface_count sysfs_path
                read -r pid chip_name iface_count sysfs_path <<< "$line"
                do_session_unbind "$sysfs_path" "$iface_count" "$chip_name"
            done
            echo ""
            ok "Session fix applied. Reload the UXB page and try connecting."
            info "This will revert when the device is unplugged or the system reboots."
            ;;
        2)
            hdr "Persistent Fix — Installing udev Rule"
            install_udev_rule "${devices_info[@]}"
            echo ""
            ok "Persistent fix installed."
            info "Unplug and replug your dongle, then reload the UXB page."
            ;;
        3)
            hdr "Revert — Restoring ftdi_sio"
            do_revert
            ;;
        4)
            hdr "Status"
            show_status
            ;;
        5) exit 0 ;;
        *) err "Invalid choice."; exit 1 ;;
    esac
}

# ── Entry Point ────────────────────────────────────────────────────────────────

echo ""
echo -e "  ${WHITE}Labs16 UXB — FTDI WebUSB Driver Fix${NC}"
echo -e "  ${GRAY}AN-001 · Linux Helper Script${NC}"

check_root
check_deps

case "${1:-}" in
    --session)
        hdr "Session Fix"
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            read -r pid chip_name iface_count sysfs_path <<< "$line"
            do_session_unbind "$sysfs_path" "$iface_count" "$chip_name"
        done < <(detect_ftdi_devices)
        ;;
    --persistent)
        hdr "Persistent Fix"
        mapfile -t dev_info < <(detect_ftdi_devices)
        install_udev_rule "${dev_info[@]}"
        ;;
    --revert)
        hdr "Revert"
        do_revert
        ;;
    --status)
        hdr "Status"
        show_status
        ;;
    "")
        interactive_menu
        ;;
    *)
        echo "Usage: $0 [--session|--persistent|--revert|--status]"
        exit 1
        ;;
esac

echo ""
