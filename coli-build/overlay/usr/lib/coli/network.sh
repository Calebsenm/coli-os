#!/bin/sh
# Load the first NIC driver that matches and keep a DHCP lease.
# virtio = QEMU, e1000/e1000e = VirtualBox, r8169 = Dell.
# virtio_pci is the transport: without it the virtio bus has no device
# and virtio_net loads but creates no eth0 (no udev autoloads it).
for m in virtio_pci virtio_net e1000 e1000e r8169; do
    modprobe -q "$m" 2>/dev/null || true
    ip link show eth0 >/dev/null 2>&1 && break
done
if ! ip link show eth0 >/dev/null 2>&1; then
    echo "network: no eth0"
    exit 1
fi
ip link set eth0 up
# udhcpc runs this script on every lease event; it must be executable.
[ -x /etc/udhcpc.sh ] || chmod +x /etc/udhcpc.sh
# -f: stay in the foreground so Horust supervises the lease daemon.
exec udhcpc -f -i eth0 -s /etc/udhcpc.sh
