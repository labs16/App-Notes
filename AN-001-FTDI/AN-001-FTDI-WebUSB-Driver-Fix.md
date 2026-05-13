# AN-001 — FTDI Devices and WebUSB: Driver Configuration

**Applies to:** UXB-300, UXB-500, Dongle King · All platforms  
**Affected hardware:** Any USB dongle based on an FTDI chip (FT232R, FT232H, FT2232H, FT4232H, FT230X)  
**Symptom:** Connection attempt fails with **"Claim Interface failed"** after selecting the device in the WebUSB permission dialog  

---

## Contents

1. [What Is Happening](#1-what-is-happening)
2. [Common FTDI Chips and USB IDs](#2-common-ftdi-chips-and-usb-ids)
3. [Windows](#3-windows)
4. [Linux](#4-linux)
5. [macOS](#5-macos)
6. [Verifying the Fix](#6-verifying-the-fix)
7. [Reverting to the Original Driver](#7-reverting-to-the-original-driver)
8. [Scripts Quick-Reference](#8-scripts-quick-reference)

---

## 1. What Is Happening

When an FTDI device is plugged in, the operating system automatically loads its own FTDI serial driver and **claims exclusive ownership** of the USB interface. The WebUSB API — which UXB uses to talk to dongles directly from the browser — calls `claimInterface()` to take control of that same interface. Because the OS driver got there first, `claimInterface()` fails.

The fix on every platform is the same in principle: **prevent the OS driver from binding to the FTDI device**, either for the current session only or permanently.

```
Without fix:                         With fix:
┌─────────┐                          ┌─────────┐
│  FTDI   │◄── OS serial driver ─── │  FTDI   │◄── (no OS driver)
│ device  │    claims interface      │ device  │
└─────────┘    WebUSB blocked        └─────────┘    WebUSB can claim ✓
```

> **Note:** This issue affects WebUSB access only. If you are connecting via **WebSerial** (where UXB uses the OS serial port), the OS driver should remain installed and this guide does not apply.

---

## 2. Common FTDI Chips and USB IDs

| Chip | USB VID | USB PID | Ports | Notes |
|------|---------|---------|-------|-------|
| FT232R | 0403 | 6001 | 1 | Most common single-channel UART |
| FT232H | 0403 | 6014 | 1 | High-speed, supports I2C/SPI/JTAG |
| FT2232H | 0403 | 6010 | 2 | "Dual RS232-HS" — both interfaces affected |
| FT4232H | 0403 | 6011 | 4 | Quad-port |
| FT230X | 0403 | 6015 | 1 | Low-cost UART |

The scripts in this guide target all of these by FTDI's vendor ID (0403).

---

## 3. Windows

### How Windows binds FTDI devices

Windows loads either FTDI's own VCP (Virtual COM Port) driver or Microsoft's `Usbser.sys` when an FTDI device is connected. Either driver holds the interface. The required fix is to replace the driver for the affected interface with **WinUSB**, which is a generic kernel driver designed specifically to allow user-space (and WebUSB) access.

> **Tool required:** [Zadig](https://zadig.akeo.ie/) — a free, signed Microsoft-approved utility for driver replacement. No installation required; it is a single portable `.exe`.

### Session fix vs. persistent fix

Unlike Linux and macOS, there is no lightweight "unbind for this session" option on Windows. A Zadig driver swap is essentially permanent — it survives reboots and will persist until you explicitly revert it (see [Section 7](#7-reverting-to-the-original-driver)) or Windows Update reinstalls the original driver.

Because of this, the Windows workflow is a single procedure with one optional hardening step.

---

### 3.1 Step-by-step: Replace driver with Zadig

1. **Download Zadig** from [https://zadig.akeo.ie](https://zadig.akeo.ie) and run it (no installation needed).

2. In the Zadig menu, select **Options → List All Devices** so that already-claimed devices are visible.

3. In the device drop-down, find your FTDI device. For the FT2232H it will appear as two entries:
   - `Dual RS232-HS (Interface 0)`
   - `Dual RS232-HS (Interface 1)`

   Select the **interface you need for WebUSB** (typically Interface 0 for I2C/SPI).

4. In the driver selector on the right side of the arrow, choose **WinUSB**. Do **not** choose `libusb-win32` or `libusbK` — WebUSB requires WinUSB specifically.

5. Click **Replace Driver** (or **Install Driver** if no driver is currently shown on the left).

6. Wait for completion. Zadig will confirm success.

7. Reload the UXB application page and try connecting again.

> **Dual-interface devices (FT2232H, FT4232H):** You can treat each interface independently. If you need Interface 1 to remain a COM port for terminal access, leave it untouched. Only replace the driver on the interface used by UXB.

---

### 3.2 Windows PowerShell helper script

The script `ftdi-fix-windows.ps1` (in the `scripts/` folder of this repository) will:

- Detect connected FTDI devices and display their current driver assignment
- Download Zadig automatically if it is not already present
- Launch Zadig with the correct device pre-selected where possible
- After you complete the Zadig steps, re-run the script to confirm WinUSB is active

**Usage:**

```powershell
# Allow script execution for this session (not permanent)
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

.\scripts\ftdi-fix-windows.ps1
```

> If Windows Defender SmartScreen warns about the script, click **More info → Run anyway**. The script contains no network calls other than the optional Zadig download; you can inspect it in any text editor before running.

---

### 3.3 Windows: important caveats

- **Windows Update** occasionally silently reinstalls the original FTDI VCP driver, reverting the Zadig change. If UXB stops working after a Windows Update, re-run the Zadig procedure.
- **UAC prompt:** Zadig requires administrator rights to replace drivers. Run it as Administrator if it does not prompt automatically.
- **FTDI VCP driver conflicts:** If FTDI's official VCP driver package was installed separately (not via Windows Update), it may fight with WinUSB. If problems persist, use Device Manager to uninstall the FTDI VCP driver package entirely, then redo the Zadig step.

---

## 4. Linux

### How Linux binds FTDI devices

The `ftdi_sio` kernel module is loaded automatically when any FTDI device is plugged in. It creates `/dev/ttyUSBx` nodes and holds the USB interface. The fix is to either **unbind the module from the device for the current session**, or **install a udev rule** that prevents the module from binding at all for the target device.

---

### 4.1 Session fix: manual unbind

This removes the OS driver from the device until the device is unplugged or the system is rebooted. No permanent changes are made.

```bash
# Step 1: Identify your device's bus and port
lsusb | grep -i ftdi
# Example output:
# Bus 003 Device 007: ID 0403:6010 Future Technology Devices International, Ltd FT2232C/D/H Dual UART/FIFO IC

# Step 2: Find the sysfs path for this device
# Bus 3, Device 7 → look for 3-x.x under /sys/bus/usb/devices/
ls /sys/bus/usb/devices/ | grep "^3-"

# Step 3: Unbind each FTDI interface from ftdi_sio
# Replace 3-2.1 with your actual device path
echo "3-2.1:1.0" | sudo tee /sys/bus/usb/drivers/ftdi_sio/unbind
echo "3-2.1:1.1" | sudo tee /sys/bus/usb/drivers/ftdi_sio/unbind   # FT2232H only

# Step 4: Confirm the interfaces are unbound
ls /sys/bus/usb/drivers/ftdi_sio/
# Your device path should no longer appear
```

To restore the original driver without unplugging the device:

```bash
echo "3-2.1:1.0" | sudo tee /sys/bus/usb/drivers/ftdi_sio/bind
```

---

### 4.2 Persistent fix: udev rule

A udev rule tells the kernel not to bind `ftdi_sio` to a specific device whenever it is plugged in. This survives reboots.

Create the file `/etc/udev/rules.d/99-ftdi-webusb.rules`:

```
# Prevent ftdi_sio from claiming FTDI devices used by WebUSB (UXB)
SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6001", ENV{ID_MM_DEVICE_IGNORE}="1", ATTR{authorized}="1", RUN{program}+="/bin/sh -c 'echo %k:1.0 > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true'"
SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6010", ENV{ID_MM_DEVICE_IGNORE}="1", ATTR{authorized}="1", RUN{program}+="/bin/sh -c 'echo %k:1.0 > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true; echo %k:1.1 > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true'"
SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6011", ENV{ID_MM_DEVICE_IGNORE}="1", ATTR{authorized}="1", RUN{program}+="/bin/sh -c 'for i in 0 1 2 3; do echo %k:1.$i > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true; done'"
SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6014", ENV{ID_MM_DEVICE_IGNORE}="1", ATTR{authorized}="1", RUN{program}+="/bin/sh -c 'echo %k:1.0 > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true'"
SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", ATTRS{idProduct}=="6015", ENV{ID_MM_DEVICE_IGNORE}="1", ATTR{authorized}="1", RUN{program}+="/bin/sh -c 'echo %k:1.0 > /sys/bus/usb/drivers/ftdi_sio/unbind 2>/dev/null || true'"
```

Then reload udev:

```bash
sudo udevadm control --reload-rules
sudo udevadm trigger
# Unplug and replug your FTDI device
```

> **Alternative: module blacklist.** If the FTDI device is used exclusively by UXB and you never need it as a serial port, you can blacklist the module entirely:
> ```bash
> echo "blacklist ftdi_sio" | sudo tee /etc/modprobe.d/ftdi-webusb.conf
> sudo modprobe -r ftdi_sio
> ```
> This prevents `ftdi_sio` from loading for *all* FTDI devices on the system. Use the udev rule approach if you have other FTDI devices that need to remain as serial ports.

---

### 4.3 Linux helper script

The script `ftdi-fix-linux.sh` will:

- Detect connected FTDI devices via `lsusb`
- Resolve their sysfs paths automatically
- Offer a **session unbind** or **install the persistent udev rule**
- Optionally blacklist `ftdi_sio` entirely

**Usage:**

```bash
chmod +x scripts/ftdi-fix-linux.sh
sudo ./scripts/ftdi-fix-linux.sh
```

---

### 4.4 Linux: permissions for WebUSB

After removing the `ftdi_sio` binding, you may also need to grant your user permission to access the raw USB device node:

```bash
# Add your user to the plugdev group (Debian/Ubuntu)
sudo usermod -aG plugdev $USER
# Log out and back in, then replug the device

# OR: add a direct udev permission rule
# Add this line to the udev rules file above:
# SUBSYSTEM=="usb", ATTRS{idVendor}=="0403", MODE="0664", GROUP="plugdev"
```

---

## 5. macOS

macOS handling differs significantly between older Intel Macs and modern systems. **Identify your macOS version before proceeding.**

```bash
sw_vers -productVersion
```

| macOS Version | Driver Type | Fix Method |
|---------------|-------------|------------|
| 10.14 Mojave and earlier | Kernel Extension (kext) | `kextunload` |
| 10.15 Catalina – 11 Big Sur | Transitional (kext still functional) | `kextunload` |
| 12 Monterey and later | DriverKit System Extension | More complex — see below |

---

### 5.1 macOS 10.14–11 (Mojave through Big Sur): kext approach

Apple's `AppleUSBFTDI` kernel extension loads when an FTDI device is connected.

**Session fix — unload the kext until next reboot:**

```bash
sudo kextunload -b com.apple.driver.AppleUSBFTDI
```

To verify the kext is unloaded:

```bash
kextstat | grep -i ftdi
# Should return no output
```

To restore before rebooting:

```bash
sudo kextload -b com.apple.driver.AppleUSBFTDI
```

**Persistent fix — block the kext on future boots:**

```bash
# Create a kext exclusion entry (requires SIP partial adjustment on Catalina/Big Sur)
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.Boot.plist \
  "Kernel Flags" "ftdi=0"

# More reliable: add a boot argument via nvram to blacklist the kext
# This method works on Intel Macs with SIP configured to allow nvram writes
sudo nvram boot-args="ftdi=0"
```

> A simpler persistent approach on Mojave–Big Sur is to rename the kext so it cannot load. This is more invasive and is not recommended unless the udev-style approach above fails. See `ftdi-fix-macos.sh` for an automated option.

---

### 5.2 macOS 12 Monterey and later: System Extension approach

On macOS 12+, Apple replaced the FTDI kext with a **DriverKit System Extension** (`AppleUSBSerialDrivers`). System Extensions are managed by the OS security model and cannot be unloaded with `kextunload`. This makes the fix more involved.

**Option A — Use a USB hub with a non-FTDI chipset (recommended)**

On modern macOS, the cleanest workaround is to use a dongle based on a chipset that macOS does not natively claim. See [Alternate Hardware Recommendations](#alternate-hardware-recommendations) at the end of this document.

**Option B — Disable SIP and block the System Extension (advanced users only)**

> ⚠️ Disabling System Integrity Protection reduces system security. Only do this on a machine dedicated to embedded development where you understand the tradeoff.

1. Reboot into Recovery Mode: hold **⌘R** on Intel, or hold the **power button** on Apple Silicon until "Loading startup options" appears.
2. Open **Terminal** from the Utilities menu.
3. Run: `csrutil disable`
4. Reboot normally.
5. Block the FTDI driver:

```bash
# Intel Mac
sudo nvram boot-args="amfi_get_out_of_my_way=0x1"

# Then remove the System Extension binding for FTDI
sudo systemextensionsctl list
# Find the FTDI entry and note its identifier

sudo systemextensionsctl uninstall <team-id> com.apple.driver.AppleUSBSerialDrivers
```

6. Replug the FTDI device. WebUSB should now be able to claim the interface.

**Option C — macOS Ventura 13+ with reduced security (Apple Silicon)**

On Apple Silicon:
1. Shut down.
2. Hold the power button until "Loading startup options" appears.
3. Select your volume → **Continue** → **Options → Startup Security Utility**.
4. Set security to **Reduced Security** and enable **Allow user management of kernel extensions**.
5. Proceed with the System Extension removal steps from Option B.

---

### 5.3 macOS helper script

The script `ftdi-fix-macos.sh` will:

- Detect your macOS version and hardware architecture
- Apply the appropriate session or persistent fix automatically
- Warn clearly before making any persistent changes

**Usage:**

```bash
chmod +x scripts/ftdi-fix-macos.sh
sudo ./scripts/ftdi-fix-macos.sh
```

---

## 6. Verifying the Fix

After applying any of the above fixes, use this procedure to confirm WebUSB can claim the interface:

1. Open your Chromium-based browser (Chrome, Edge, Opera — not Firefox or Safari).
2. Navigate to the UXB application.
3. Click **Connect Dongle**.
4. In the WebUSB permission dialog, your FTDI device should appear.
5. Select it and click **Connect**.
6. If connection succeeds and no "Claim Interface failed" error appears, the fix is working.

You can also open **chrome://device-log/** in Chrome immediately after a failed connection attempt to see detailed USB error messages that may help diagnose remaining issues.

---

## 7. Reverting to the Original Driver

If you need to restore normal serial port access to your FTDI device (for use with other software), follow the steps for your platform:

**Windows:** Run Zadig again, select the same interface, and replace the driver with **FTDI USB Serial (USB Serial)** or reinstall FTDI's official VCP driver from [ftdichip.com](https://ftdichip.com/drivers/vcp-drivers/). Alternatively, use Device Manager → right-click the device → **Update driver → Search automatically**, which will reinstall the Windows default.

**Linux:**

```bash
# Re-bind ftdi_sio to the device (session only)
echo "<device-path>:1.0" | sudo tee /sys/bus/usb/drivers/ftdi_sio/bind

# Or remove the udev rule and reload
sudo rm /etc/udev/rules.d/99-ftdi-webusb.rules
sudo udevadm control --reload-rules
# Unplug and replug

# Or re-enable the module if blacklisted
sudo rm /etc/modprobe.d/ftdi-webusb.conf
sudo modprobe ftdi_sio
```

**macOS (Mojave–Big Sur):**

```bash
sudo kextload -b com.apple.driver.AppleUSBFTDI
# For persistent revert, remove the nvram boot-args entry
sudo nvram -d boot-args
```

**macOS (Monterey+):** Re-enable SIP via Recovery Mode (reverse of the steps in Section 5.2). The System Extension will be restored automatically.

---

## 8. Scripts Quick-Reference

All scripts are in the `scripts/` subdirectory of this repository.

| Script | Platform | What it does |
|--------|----------|-------------|
| `ftdi-fix-windows.ps1` | Windows 10/11 | Detects FTDI devices, downloads Zadig, verifies WinUSB |
| `ftdi-fix-linux.sh` | Linux (Debian/Ubuntu/Arch) | Session unbind or persistent udev rule install |
| `ftdi-fix-macos.sh` | macOS 10.14–13+ | Auto-selects kext or System Extension fix by OS version |

---

## Alternate Hardware Recommendations

FTDI chips are ubiquitous and well-supported for serial console use, but the driver conflict described in this note is an inherent property of how FTDI is handled across all major operating systems. If you are purchasing new hardware specifically for use with UXB, consider dongles based on the following chipsets, which do **not** have pre-installed OS drivers that conflict with WebUSB:

| Chipset | Vendor | Interface support | Notes |
|---------|--------|-------------------|-------|
| CH347 | WCH | I2C, SPI, JTAG, UART | Windows/Linux/macOS; no driver conflict |
| CP2112 | Silicon Labs | I2C, GPIO | HID-based; works via WebHID, zero config |
| MCP2221A | Microchip | I2C, UART, ADC/DAC | HID-based; WebHID; very common in maker tools |
| FX2LP (EZ-USB) | Infineon/Cypress | Flexible; firmware-defined | Loads custom firmware on connect; no persistent driver |

> Labs16 intends to publish a **Hardware Compatibility FAQ** listing confirmed-working I2C and SPI dongles. The recommendations above are a starting point; specific boards will be documented as they are tested.

---

*Labs16 · Application Note AN-001 · UXB Platform*  
*For support, open an issue at [github.com/labs16](https://github.com/labs16) or visit the community forum.*
