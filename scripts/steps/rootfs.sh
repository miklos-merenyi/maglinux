#!/bin/bash
# Configure the main system: fresh copy of build/base -> build/rootfs, then apply
# the overlay, users, desktop, VNC and rebuild the initramfs.
. "$(dirname "$(realpath "$0")")/../lib.sh"
. "$CONFIG/settings.sh"

R="$ROOTFS_DIR"
sudo rm -rf "$R"
sudo cp -a --reflink=auto "$BASE_DIR" "$R"

# Git-tracked overlay, except home/ (copied once the default user exists, below)
shopt -s nullglob dotglob
for e in "$REPO"/overlay/*; do
    [[ $(basename "$e") == home ]] || sudo cp -r "$e" "$R/"
done
shopt -u nullglob dotglob
# initramfs-tools silently ignores hooks/scripts that are not executable
sudo find "$R/etc/initramfs-tools/hooks" "$R/etc/initramfs-tools/scripts" \
    -type f ! -name ORDER -exec chmod 755 {} +

# Hold the kernel: the card boots the kernel and initrd on the FAT partition (and the
# rescue system has modules for it), so a kernel upgraded by apt would never boot and
# could remove the running kernel's modules. A newer kernel comes with a rebuild
# (make refresh). The installed packages are held, whichever version they are.
mapfile -t kernel_pkgs < <(sudo chroot "$R" dpkg-query -W \
    -f '${db:Status-Abbrev} ${Package}\n' 'linux-image-*' | awk '$1 == "ii" {print $2}')
(( ${#kernel_pkgs[@]} )) || { echo "ERROR: no linux-image package installed" >&2; exit 1; }
sudo chroot "$R" apt-mark hold "${kernel_pkgs[@]}"

# fstab, hostname, hosts
echo "/dev/loop0 / btrfs defaults,compress=zstd:3,noatime 0 1" | sudo tee "$R/etc/fstab" >/dev/null
echo "$HOSTNAME_NEW" | sudo tee "$R/etc/hostname" >/dev/null
sudo tee "$R/etc/hosts" >/dev/null <<HOSTS
127.0.0.1	localhost
127.0.1.1	$HOSTNAME_NEW
::1		localhost ip6-localhost ip6-loopback
ff02::1		ip6-allnodes
ff02::2		ip6-allrouters
HOSTS

# Root password and default user (dialout: serial ports; rtc: the hardware clock;
# watchdog: /dev/watchdog; see etc/udev/rules.d/50-maglinux-*.rules in the overlay)
sudo chroot "$R" groupadd -r rtc
sudo chroot "$R" groupadd -r watchdog
sudo chroot "$R" useradd -m -s /bin/bash "$USER_NAME"
for g in sudo audio video plugdev netdev users dialout rtc watchdog; do
    if sudo chroot "$R" getent group "$g" >/dev/null; then
        sudo chroot "$R" usermod -aG "$g" "$USER_NAME"
    fi
done
printf '%s\n' "root:$ROOT_PASS" "$USER_NAME:$USER_PASS" | sudo chroot "$R" chpasswd

# overlay/home/<user>/ goes into the default user's home, owned by the user. Copying
# it before useradd would leave the home root-owned and without the /etc/skel files.
for d in "$REPO"/overlay/home/*; do
    [[ $(basename "$d") == "$USER_NAME" ]] || {
        echo "ERROR: overlay/home/$(basename "$d"): only $USER_NAME exists (USER_NAME in config/settings.sh)" >&2
        exit 1
    }
done
if [[ -d $REPO/overlay/home/$USER_NAME ]]; then
    H="$R/home/$USER_NAME"
    sudo cp -r "$REPO/overlay/home/$USER_NAME/." "$H/"
    sudo chroot "$R" chown -R -h "$USER_NAME:$USER_NAME" "/home/$USER_NAME"
    # No group/other write access (symlinks are skipped: chmod would follow them)
    sudo find "$H" -mindepth 1 \( -type d -o -type f \) -exec chmod go-w {} +
fi

# Documents on the desktop (config/desktop-docs: file names in docs/)
H="$R/home/$USER_NAME"
while IFS= read -r doc; do
    [[ $doc =~ ^[[:space:]]*(#|$) ]] && continue
    [[ -f $REPO/docs/$doc ]] || { echo "ERROR: docs/$doc (config/desktop-docs) not found" >&2; exit 1; }
    sudo install -D -m 644 "$REPO/docs/$doc" "$H/Desktop/$doc"
done < "$REPO/config/desktop-docs"
sudo chroot "$R" chown -R -h "$USER_NAME:$USER_NAME" "/home/$USER_NAME/Desktop"

# Local packages (debs/*.deb), after the default user exists (the maglin package gives
# it /opt/maglin). dpkg does not download anything: their dependencies must be listed
# in config/packages, otherwise the build fails here.
shopt -s nullglob
debs=("$REPO"/debs/*.deb)
shopt -u nullglob
if (( ${#debs[@]} )); then
    sudo mkdir -p "$R/tmp/debs"
    sudo cp "${debs[@]}" "$R/tmp/debs/"
    sudo chroot "$R" sh -c 'dpkg -i /tmp/debs/*.deb'
    sudo rm -rf "$R/tmp/debs"
fi

# The SD card's FAT partition (/run/sdcard, mounted in the initramfs) belongs to the
# default user; the initramfs script reads the numeric ids from this file
printf 'MAGLINUX_SDCARD_UID=%s\nMAGLINUX_SDCARD_GID=%s\n' \
    "$(sudo chroot "$R" id -u "$USER_NAME")" \
    "$(sudo chroot "$R" id -g "$USER_NAME")" \
    | sudo tee "$R/etc/initramfs-tools/conf.d/maglinux-sdcard" >/dev/null

# maglin's log directory, writable by the default user (maglin runs as that user):
# maglin-start appends maglin's stdout/stderr to maglin.out and maglin-start/stop
# write maglinux.log there (/opt/maglin/maglin.out and maglinux.log link here).
# systemd-tmpfiles creates it at every boot; logrotate keeps the files small
# (copytruncate: maglin keeps maglin.out open).
echo "d /var/log/maglin 0755 $USER_NAME $USER_NAME -" \
    | sudo tee "$R/etc/tmpfiles.d/maglinux-maglin-log.conf" >/dev/null
sudo tee "$R/etc/logrotate.d/maglin" >/dev/null <<LOGROTATE
/var/log/maglin/*.out /var/log/maglin/*.log {
	su $USER_NAME $USER_NAME
	weekly
	maxsize 10M
	rotate 4
	compress
	delaycompress
	missingok
	notifempty
	copytruncate
}
LOGROTATE

# Passwordless sudo for the default user (validated, a broken sudoers file fails the build)
echo "$USER_NAME ALL=(ALL:ALL) NOPASSWD: ALL" | sudo tee "$R/etc/sudoers.d/$USER_NAME" >/dev/null
sudo chmod 440 "$R/etc/sudoers.d/$USER_NAME"
sudo chroot "$R" visudo -c -q

# Local X: LightDM logs the default user into XFCE automatically
sudo mkdir -p "$R/etc/lightdm/lightdm.conf.d"
sudo tee "$R/etc/lightdm/lightdm.conf.d/50-autologin.conf" >/dev/null <<LIGHTDM
[Seat:*]
autologin-user=$USER_NAME
autologin-user-timeout=0
autologin-session=xfce
LIGHTDM

# VNC: the local X display is shared by Xorg itself (etc/X11/xorg.conf.d/50-maglinux-vnc.conf
# in the overlay); its password file, readable only by root (Xorg runs as root)
printf '%s\n' "$VNC_PASS" | sudo chroot "$R" vncpasswd -f | sudo tee "$R/etc/X11/vncpasswd" >/dev/null
sudo chmod 600 "$R/etc/X11/vncpasswd"
# The VNC on/off choice of the desktop switch (maglinux-vnc), applied at boot
sudo chroot "$R" systemctl enable -q maglinux-vnc.service

# WireGuard wg0, configured from the SD card (sdcard/config/wireguard/); the unit
# is skipped while the card has no wg0.conf
sudo chroot "$R" systemctl enable -q wg-quick@wg0.service

# Vortex86 watchdog driver (built by kmod.sh), loaded on Vortex86 CPUs by
# maglinux-watchdog.service
kver=$(cat "$B/kmod/kernel")
sudo install -D -m 644 "$B/kmod/alim6117_wdt.ko" "$R/lib/modules/$kver/updates/alim6117_wdt.ko"
sudo chroot "$R" depmod -a "$kver"
sudo chroot "$R" systemctl enable -q maglinux-watchdog.service
# Feeds the watchdog for maglin (watchdog=/run/maglin-wd.fifo), with alarms
sudo chroot "$R" systemctl enable -q maglinux-watchdogd.service

# FTP server: installed but off by default (ftp-start / ftp-stop); only the default
# user may log in (/etc/vsftpd.conf in the overlay)
sudo chroot "$R" systemctl disable -q vsftpd.service
echo "$USER_NAME" | sudo tee "$R/etc/vsftpd.user_list" >/dev/null

# Mail (dma): settings from the SD card at boot; the queue is flushed by a timer
# (dma's own cron job needs cron, which is not installed)
sudo chroot "$R" systemctl enable -q maglinux-mail-config.service dma-flush.timer
sudo rm -f "$R/etc/cron.d/dma"

# Hostname from the SD card (config/hostname.cfg, written by image.sh), set at boot
sudo chroot "$R" systemctl enable -q maglinux-hostname.service
# Wired network from the SD card (config/network.cfg: fixed address, otherwise DHCP)
sudo chroot "$R" systemctl enable -q maglinux-network.service

# Clock: maglin (as maguser) sets it from GPS (settimeofday, CAP_SYS_TIME from the
# maglin package) and then runs "hwclock --systohc", so hwclock gets CAP_SYS_TIME too;
# etc/apt/apt.conf.d/50maglinux-hwclock-cap in the overlay sets it again after upgrades.
# Without NTP the kernel sets the clock from the hardware clock at boot.
sudo chroot "$R" setcap cap_sys_time+ep /usr/sbin/hwclock
# The NTP client is installed but off: it would set the clock alongside maglin's GPS
# time. "sudo timedatectl set-ntp true / false" switches it on / off (kept across reboots).
sudo chroot "$R" systemctl disable -q systemd-timesyncd.service

# GSettings defaults from the overlay (usr/share/glib-2.0/schemas/*.gschema.override)
sudo chroot "$R" glib-compile-schemas --strict /usr/share/glib-2.0/schemas

sudo chroot "$R" update-initramfs -u
