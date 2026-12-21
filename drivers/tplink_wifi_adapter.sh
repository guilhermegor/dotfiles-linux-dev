#!/bin/bash

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"

# Everything after the checks upgrades packages, enrolls a signing key and builds
# a kernel module, so any PC without the exact adapter must stop before that.
TPLINK_USB_VENDOR="2357"
# TP-Link product ids the rtw88 USB drivers claim (8822bu, 8812au, 8821au, 8814au).
RTW88_PRODUCTS=" 0115 0116 0117 012d 012e 0138 0101 0103 010d 010e 010f 0122 011e 011f 0120 0106 "
MODULES_ALIAS="${MODULES_ALIAS:-/lib/modules/$(uname -r)/modules.alias}"
# Without lsusb the check below would read "no adapter" and skip a PC that
# has one, so a missing tool is an error, not an absence.
if ! command -v lsusb > /dev/null 2>&1; then
    print_status "error" "lsusb not found — install it (sudo apt-get install -y usbutils) and re-run"
    exit 1
fi
products="$(lsusb -d "${TPLINK_USB_VENDOR}:" | grep -oiE "${TPLINK_USB_VENDOR}:[0-9a-f]{4}" | cut -d: -f2 | tr 'A-F' 'a-f')"
if [ -z "$products" ]; then
    print_status "warning" "No TP-Link USB adapter (vendor ${TPLINK_USB_VENDOR}) plugged in — nothing changed"
    exit 0
fi

target=""
for product in $products; do
    case "$RTW88_PRODUCTS" in *" $product "*) target="$product" ;; esac
done
if [ -z "$target" ]; then
    print_status "warning" "TP-Link USB device found (${products//$'\n'/, }) but it is not an adapter this driver supports — nothing changed"
    exit 0
fi

# Unreadable (the running kernel was removed by an upgrade) means unknown, not "no driver".
if [ ! -r "$MODULES_ALIAS" ]; then
    print_status "error" "Cannot read $MODULES_ALIAS — reboot and re-run; nothing changed"
    exit 1
fi
# Recent kernels ship rtw88 for these adapters: building it again gains nothing.
if grep -qiE "^alias usb:v${TPLINK_USB_VENDOR}p${target}d" "$MODULES_ALIAS" 2> /dev/null; then
    print_status "success" "The running kernel already has a driver for ${TPLINK_USB_VENDOR}:${target} — nothing to build"
    exit 0
fi

sudo apt update && sudo apt upgrade
sudo apt install linux-headers-"$(uname -r)" build-essential git
sudo openssl genrsa -out /var/lib/dkms/mok.key 2048
sudo openssl req -new -x509 -key /var/lib/dkms/mok.key -outform DER -out /var/lib/dkms/mok.pub -nodes -days 36500 -subj "/CN=DKMS Kernel Module Signing Key/"
sudo mokutil --import /var/lib/dkms/mok.pub # enter a password
mokutil --list-enrolled
cd /usr/src && sudo git clone https://github.com/lwfinger/rtw88.git rtw88-0.6
sudo dkms add -m rtw88 -v 0.6
sudo dkms build -m rtw88 -v 0.6
sudo dkms install -m rtw88 -v 0.6
dkms status

sudo dkms remove -m rtw88 -v 0.6 --all # Remove rtw88 from dkms
sudo rm -r /var/lib/dkms/rtw88 # Remove rtw88 dkms build files (if they exist)
sudo make -C /usr/src/rtw88-0.6 uninstall # Run uninstall target in Makefile
sudo rm -r /usr/src/rtw88-0.6 # Remove cloned source code directory

cd /home/$USER || exit 1
git clone https://github.com/lwfinger/rtw88
cd rtw88 || exit 1
# Firmware first: installed modules make the next run stop at the check above.
if ! { make && sudo make install_fw && sudo make install; }; then
    print_status "error" "rtw88 build or install failed — see the output above"
    exit 1
fi
print_status "warning" "Reboot to load the new WiFi driver"
