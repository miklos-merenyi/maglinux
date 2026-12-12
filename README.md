# Host Build Environment Setup (Linux Mint)

This document covers the host-level packages, keyrings, and services required on **Linux Mint** to build and test the Debian 12 (`bookworm`) `i386` SD card image. These dependencies live on the build machine and are not tracked inside this Git repository.

---

## 1. Required Host Packages

Install the tools needed for bootstrapping Debian, creating Btrfs/FAT32 filesystems, installing the Syslinux bootloader, and running QEMU tests:

```bash
sudo apt update
sudo apt install -y \
    mmdebstrap \
    debian-archive-keyring \
    btrfs-progs \
    dosfstools \
    mtools \
    syslinux \
    syslinux-common \
    parted \
    kpartx \
    squashfs-tools \
    qemu-system-x86 \
    apt-cacher-ng \
    git \
    make
```

### Why These Are Needed
* **`mmdebstrap` & `debian-archive-keyring`:** Linux Mint does not ship with Debian's repository GPG keys by default. `debian-archive-keyring` provides `/usr/share/keyrings/debian-archive-keyring.gpg` so `mmdebstrap` can verify `bookworm` packages.
* **`btrfs-progs`, `dosfstools`, `mtools`:** Create and manipulate the compressed `rootfs.btrfs` image and the `vfat` (FAT32) SD card partition.
* **`syslinux` & `syslinux-common`:** Provides the `syslinux` installer and `/usr/lib/syslinux/mbr/mbr.bin` required to make the raw disk image bootable.
* **`parted` & `kpartx`:** Partition the raw disk image and map partitions to `/dev/mapper/loop*` devices during the build.
* **`qemu-system-x86`:** Provides `qemu-system-i386` with KVM acceleration for testing the generated image locally.

---

## 2. Local Package Cache (`apt-cacher-ng`)

The build script routes `apt` traffic through `http://127.0.0.1:3142` via `mmdebstrap` (`--aptopt='Acquire::http::Proxy "http://127.0.0.1:3142";'`) so repeated builds do not re-download `.deb` packages from the internet.

Ensure the caching proxy service is enabled and running on the host:

```bash
sudo systemctl enable --now apt-cacher-ng
```

*(Note: During `apt-cacher-ng` installation, if prompted whether to allow HTTP tunnels, choose **No**.)*

### Verify the Cache Service
```bash
systemctl status apt-cacher-ng
```
* **Cache location on host:** `/var/cache/apt-cacher-ng/`
* **Web admin/stats interface:** `http://127.0.0`

---

## 3. QEMU / KVM Permissions

To run `qemu-system-i386 -enable-kvm` without `sudo`, ensure your user belongs to the `kvm` group:

```bash
sudo usermod -aG kvm "\$USER"
```
*(Log out and back in for group membership changes to take effect.)*

---

## 4. Quick Start

Once the host prerequisites above are installed:

1. **Build the 8GB SD card image** (run as your normal user; the steps use `sudo`):
   ```bash
   make
   ```
   `make` only reruns the build stages whose inputs changed; see
   [section 5](#5-build-system).
2. **Test the image in QEMU (with VNC port `5901` forwarded):**
   ```bash
   qemu-system-i386 \
       -enable-kvm \
       -m 1024 \
       -drive file=build/sdcard-8g.img,format=raw,if=ide \
       -netdev user,id=net0,hostfwd=tcp::5901-:5901 \
       -device e1000,netdev=net0 \
       -nographic
   ```
3. **Write to a physical 8GB SD card** *(replace `/dev/sdX` with your actual SD card device)*:
   ```bash
   sudo dd if=build/sdcard-8g.img of=/dev/sdX bs=4M status=progress conv=fsync
   ```
   A larger card works too: on the first boot the initramfs grows the FAT partition
   to the end of the card, up to `FAT_MAX_SIZE` (`config/settings.sh`). The FAT
   tables are already sized for that at build time, so only the size fields in the
   MBR and the boot sector change; no data is moved.

---

## 5. Build System

The build is a `Makefile` that runs one script per stage (`scripts/steps/*.sh`).
Run it as your normal user; the steps call `sudo` themselves. A stage is rebuilt
only when one of its inputs changed.

### Stages

```
config/packages ─────────> base ──> rootfs ──> rootfs.btrfs ──┐
                            └─(kernel modules)─┐              ├──> sdcard-8g.img
config/rescue-packages ──> rescue-base ──> rescue ────────────┘
```

* **`base` / `rescue-base`:** the slow `mmdebstrap` runs that download and install the
  Debian packages (`build/base`, `build/rescue-base`). These trees are never modified.
* **`rootfs` / `rescue`:** take a fresh copy of the matching base and apply the
  overlay, users, passwords, desktop and VNC settings (`build/rootfs`), or build the
  rescue initramfs and `rescue.sqfs` (`build/rescue/`). Changing the configuration
  therefore never triggers a new Debian bootstrap.
* **`kmod`:** compiles the out-of-tree kernel modules in `third_party/` (the Vortex86
  watchdog driver) for the kernel in `build/base`, in a build chroot (`build/kbuild`
  with gcc and that kernel's headers; bootstrapped again only for a new kernel).
* **`btrfs`:** packs `build/rootfs` into the compressed `build/rootfs.btrfs`.
* **`image`:** assembles the bootable `build/sdcard-8g.img`.

### What a change rebuilds

| You change | Stages rerun |
|---|---|
| a file in `overlay/` or `config/settings.sh` | rootfs, btrfs, image |
| a `.deb` in `debs/` | rootfs, btrfs, image |
| a file in `rescue/` or `config/rescue-settings.sh` | rescue, image |
| `config/packages` | base, rootfs, btrfs, rescue (for the kernel modules), image |
| `config/sources.list`, or after `make refresh` | everything |
| nothing | nothing |

### Configuration (`config/`)

| File | Contents |
|---|---|
| `packages` | Packages of the main system, one per line (`#` comments allowed) |
| `rescue-packages` | Packages of the rescue system |
| `sources.list` | APT sources used for the bootstrap and written into the images |
| `settings.sh` | Hostname, user name, passwords, image sizes |
| `rescue-settings.sh` | Rescue system hostname and root password |

Every `.deb` in `debs/` is installed into the main system with `dpkg -i` in the
`rootfs` stage (e.g. `maglin`, into `/opt/maglin`). `dpkg` does not download
anything, so the packages' dependencies must be listed in `config/packages`
(for `maglin`: `libgtkmm-2.4-1v5`, `libglade2-0`); a missing one fails the build.
To update a package, replace the old `.deb` with the new one: deleting a file is
not noticed by `make`, so run `make clean` if you only remove one.

The `maglin` and `confedit` packages are built in the maglin repository (here
`../maglin`): `make all` builds both programs and both packages into its
`deb-build/` (in its i386 build container, see its `Dockerfile`). Copy them here
replacing the old ones, so that `debs/` holds only one version of each package
(`dpkg -i` with two versions of the same package installs one of them, whichever
comes last):

```sh
cd ../maglin
docker run --rm -v "$PWD":/src -u "$(id -u):$(id -g)" maglin-build make all
cd ../maglinux
rm -f debs/maglin_*.deb debs/confedit_*.deb
cp ../maglin/deb-build/maglin_*.deb ../maglin/deb-build/confedit_*.deb debs/
ls debs/
```

`deb-build/` keeps older versions too: if it holds more than one `maglin_*.deb` or
`confedit_*.deb`, copy only the newest one of each.

Files in `overlay/` are copied into the main system's root. `overlay/home/maguser/`
(the default user, `USER_NAME`) is copied after the user is created and is owned
by the user; another directory under `overlay/home/` fails the build.

Files in `sdcard/` are copied as-is onto the SD card's FAT partition (mounted at
`/run/sdcard` on the device, owned by the default user).

### Targets

| Command | Effect |
|---|---|
| `make` | Build `build/sdcard-8g.img`, rerunning only what changed |
| `make <stage>` | Build up to one stage: `base`, `kmod`, `rootfs`, `btrfs`, `rescue-base`, `rescue`, `image` |
| `make refresh` | Bootstrap both systems again on the next build, to pick up new Debian package versions (e.g. security updates) when no config file changed |
| `make run` | Build if needed, then boot the image in QEMU (`scripts/run_qemu`) |
| `make clean` | Remove all build output except the two bootstraps |
| `make distclean` | Remove the whole `build/` directory |

Set `APT_PROXY=` (empty) to download packages directly instead of through
`apt-cacher-ng`, e.g. `APT_PROXY= make`.

### Notes

* **The kernel is held on the device** (`apt-mark hold`): the card boots the kernel and
  initrd on its FAT partition, so a kernel upgraded by apt would never boot. A newer
  kernel comes with a rebuild (`make refresh && make`), which holds that version.
* **A file deleted from `overlay/`, `rescue/` or `sdcard/` is not noticed** (only changed and new
  files are). Run `make clean` after deleting one.
* **The two bootstraps need extra disk space**, roughly 1.5 GB in total, because they
  are kept next to the configured copies.
* **An interrupted build never leaves a finished-looking image:** images are built
  under a `.tmp` name and renamed when complete, and each step unmounts and detaches
  its own loop devices on exit.
* `make clean` and `make distclean` use `rm --one-file-system`, so they do not delete
  into anything still mounted inside `build/`.

---

## 6. WireGuard

The tunnel is configured from the SD card, so it can be set up from any PC
without booting the device:

1. On the card's FAT partition, copy `config/wireguard/wg0.conf.example` to
   `config/wireguard/wg0.conf` and fill in the keys, addresses and endpoint.
2. Boot the device. `maglinux-wireguard-import.service` copies every
   `config/wireguard/*.conf` to `/etc/wireguard/` (root only, Windows line endings
   removed), then `wg-quick@wg0` brings up the tunnel.

* **No `wg0.conf` on the card:** `wg-quick@wg0` is skipped without an error.
* **The card is the source of truth:** deleting `wg0.conf` from it removes the
  imported copy on the next boot.
* **After editing on the running device** (`/run/sdcard/config/wireguard/wg0.conf`):
  `sudo systemctl restart wg-quick@wg0` imports it again.
* **Do not add a `DNS =` line:** `resolvconf` is not installed, and `wg-quick` fails with it.
* **The clock must be right:** the server rejects handshakes with a timestamp older
  than the last one it saw. In the main system maglin sets the clock from GPS and
  writes it to the hardware clock, which the kernel reads at boot, so the tunnel
  starts with the hardware clock's time. Its NTP client (`systemd-timesyncd`) is
  installed but off; `sudo timedatectl set-ntp true` switches it on (kept across
  reboots; `false`: off again), but then it sets the clock alongside maglin's GPS
  time. The rescue system always uses NTP and waits for the first sync (outgoing UDP
  port 123), at most 2 minutes.
* **The rescue system brings up the same tunnel**, from the same
  `config/wireguard/wg0.conf` on the card. Both systems use the same key, so only
  one of them can be up at a time, which is always the case on one device.
* **More tunnels:** add `wg1.conf` to the card and run `sudo systemctl enable wg-quick@wg1` on
  the device.

---

## 7. Pendrives

A pendrive plugged in while maguser's XFCE session runs is mounted at
`/media/maguser/<label>` (thunar-volman and udisks2; FAT, exFAT and NTFS).
No window opens; Thunar shows the drive in its side pane, where it can be ejected.

* **Settings:** maguser's `~/.config/xfce4/xfconf/xfce-perchannel-xml/thunar-volman.xml`
  (from `overlay/home/maguser/`), or Settings → Removable Drives and Media.
* **No password:** `/etc/polkit-1/rules.d/50-plugdev-udisks2.rules` lets the `plugdev`
  group mount, eject and power off removable drives, also over SSH.
* **Safe removal:** the eject button next to the drive in Thunar's side pane, or in a
  terminal `udisksctl unmount -b /dev/sdX1 && udisksctl power-off -b /dev/sdX` (no
  password) or `sudo eject /dev/sdX` (`eject` needs root for the device).
* **Only on hot-plug:** a pendrive that is already in the device when it boots is not
  mounted automatically; click it in Thunar's side pane.
* **Desktop launchers:** with gvfs, XFCE asks before running a launcher that is not
  marked as trusted. `/usr/local/lib/maglinux/trust-launchers` marks the MagLin
  launchers at every login (`~/.config/autostart/maglinux-trust-launchers.desktop`).
* **MagLin Settings:** the desktop launcher and the application menu's top entry
  (above Terminal Emulator) open `maglin.ini` in ConfEdit
  (`cd /opt/maglin && confedit maglin.confdef`, from the confedit package in `debs/`).
  The menu entry is `/usr/share/applications/maglin-confedit.desktop`, placed by
  maguser's `~/.config/menus/xfce-applications.menu` (the system menu with its
  Layout extended); without the confedit package the entry is hidden.
* **maglin.ini on the desktop:** opens `/run/sdcard/config/maglin.ini` in Mousepad as
  UTF-8 (`mousepad --encoding=UTF-8`). The file is UTF-8 (now plain ASCII, comments in
  English): maglin runs in the C.UTF-8 locale and passes the values to GTK unchanged, so
  accented letters in a Latin-2 file would show as "?". A UTF-8 byte order mark (BOM,
  written e.g. by older Windows Notepad) is skipped by maglin and ConfEdit (the INI
  parser, `units/c/ini_file.cpp` in maglin), and ConfEdit keeps it when saving; older
  maglin versions misread the first line then, so the file starts with a comment.
* **Manuals on the desktop:** the PDFs listed in `config/desktop-docs` are copied
  from `docs/` to `~/Desktop` in the rootfs stage (a changed list or PDF reruns it);
  they open in Atril.

---

## 8. VNC

The local desktop (display `:0`, the automatic login of maguser) is shared over VNC
on port **5901**; there is no separate VNC desktop. A VNC viewer and the screen of
the device show the same session, with one mouse and keyboard.

* **Password:** `VNC_PASS` in `config/settings.sh` (VNC passwords have at most 8
  characters), stored in `/etc/X11/vncpasswd` (root only).
* **How:** TigerVNC's Xorg module (`tigervnc-xorg-extension`), loaded by
  `/etc/X11/xorg.conf.d/50-maglinux-vnc.conf`; the port and the password are set there.
* **Change the password on the device:** `sudo vncpasswd /etc/X11/vncpasswd`, then
  log out or reboot (the password is read when X starts).
* **Resolution:** the device's own screen resolution.
* **On/off:** the "VNC on/off" button in the top panel (next to the status line) asks, then switches remote
  access without a password (polkit, local session) and without restarting the
  desktop: "off" drops port 5901 with an nftables rule and closes open VNC
  connections. The choice is kept across reboots. From a terminal:
  `sudo maglinux-vnc on|off|status`.

---

## 9. Hostname

The hostname comes from `config/hostname.cfg` on the SD card's FAT partition
(`/run/sdcard/config/hostname.cfg` on the device), so it can be changed from any PC.
The image writes it with `HOSTNAME_NEW` from `config/settings.sh`.

* **Format:** the first line that is not empty or a `#` comment; letters, digits and
  hyphens, at most 63 characters (it is lowercased). Windows line endings are fine.
* **Applied at every boot** by `maglinux-hostname.service`, before the network (DHCP
  sends the name) and before the desktop: the hostname, `/etc/hostname`, the
  `127.0.1.1` line of `/etc/hosts` and the VNC desktop name.
* **Rescue system:** the same name with `-rescue` appended (e.g. `petofi9mon-rescue`).
* **Missing file or invalid name:** the hostname stays as it is; the reason is in
  `journalctl -u maglinux-hostname`.
* **After editing on the device:** reboot. Restarting the service would change the
  name under the running desktop.

---

## 10. Fixed IP address (wired network)

The wired network uses DHCP unless `config/network.cfg` on the SD card's FAT partition
(`/run/sdcard/config/network.cfg` on the device) sets a fixed address. Copy
`config/network.cfg.example` to `network.cfg` and edit it:

```
address=192.168.1.50/24
gateway=192.168.1.1
dns=192.168.1.1 8.8.8.8
```

* **`address`** with the prefix length is required for a fixed address; `gateway` and
  `dns` (separated by spaces or commas) are optional. `#` starts a comment; Windows
  line endings are fine.
* **Applied at every boot** by `maglinux-network.service`, before the network starts:
  it writes the NetworkManager connection `maglinux-wired` (used for every wired
  interface), or removes it for DHCP.
* **Rescue system:** the same file, through systemd-networkd
  (`/etc/systemd/network/40-maglinux-wired.network`).
* **Back to DHCP:** delete `network.cfg` (or its `address` line) and reboot. An invalid
  value also means DHCP; the reason is in `journalctl -u maglinux-network`.
* **WiFi** is not affected: set a fixed address there in the connection's settings
  (network icon in the panel → Edit Connections).

---

## 11. maglin's priority and serial timing

* **Priority:** `maglin-start` (from the maglin package) starts maglin with
  `nice -n -10`. maguser may do that without root:
  `/etc/security/limits.d/50-maglinux-nice.conf` allows nice values down to -10,
  applied at login. Another level: set `MAGLIN_NICE` (e.g. `MAGLIN_NICE=-5
  maglin-start`); below -10 needs a lower limit in that file.
* **USB serial adapters (FTDI):** `/etc/udev/rules.d/50-maglinux-usb-serial-latency.rules`
  sets their `latency_timer` from 16 ms to 1 ms, so received bytes are passed on
  without that delay. Check with `cat /sys/bus/usb-serial/devices/ttyUSB0/latency_timer`.

---

## 12. Status line in the panel

The top panel shows "System info"; hovering over it shows the hostname, the IP address,
the load and the other details (updated every 5 seconds). Next to it are buttons:

* **maglin running/stopped** (green/red): a click stops maglin (after asking,
  `maglin-stop`) or starts it (`maglin-start`).
* **VNC on/off** (green/red): a click switches remote access (section 8).

The "System info" tooltip: the hostname, the IP address, maglin and VNC, all addresses, the load,
memory, free space on the SD card, CPU temperature (if the hardware reports it),
uptime and the time.

* **Scripts:** `/usr/local/bin/maglinux-status`, `maglinux-maglin-panel` and
  `maglinux-vnc-panel`, run by the panel's Generic Monitor plugins
  (`xfce4-genmon-plugin`, settings in `~/.config/xfce4/panel/genmon-23/25/24.rc`).
* **Panel layout:** maguser's `~/.config/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml`
  (from `overlay/home/maguser/`) is XFCE's default panel plus this plugin.

---

## 13. Updating a device (kernel, initrd, rescue system, main system)

`make update` builds the update set in `build/update/`, in the card's layout:

```
boot/vmlinuz.new  boot/initrd.img.new  rescue/initramfs.gz.new
rescue/rescue.sqfs.new  rootfs.btrfs.new  update.sha256
```

Copy all of it to the root of the device's card (from a PC, or over SSH to
`/run/sdcard/`; about 2.2 GB) and reboot. At the next boot the initramfs:

1. checks the set: all six files present, the checksums in `update.sha256` match
   (a few minutes on the device), and `rootfs.btrfs.new` has kernel modules for the
   new kernel's version (read from `vmlinuz.new`). A set that fails a check is
   renamed to `*.rejected` and the current system boots;
2. renames each part to `*.old` and its `*.new` into its place, so `*.old` is the
   complete previous set;
3. reboots into the new set.

* **Space:** only renames, so the card needs room for the copied set, not more.
* **Log:** `rootfs-update.log` on the card (`/run/sdcard/rootfs-update.log`).
* **Power loss during the update:** repaired at the next boot (a missing part is
  taken from its `.new`, or from its `.old`).
* **Back to the previous set:** the boot menu's "previous system" boots
  `vmlinuz.old`, `initrd.img.old` and `rootfs.btrfs.old`; "rescue system, previous
  kernel" boots the old rescue system. No file is changed. Until the first update
  the `.old` kernel, initrd and rescue files are copies of the current ones, and the
  previous system boots `rootfs.btrfs`. To make the old set the default again,
  rename the files (e.g. from the rescue system).
* **Freeing the space of the previous set:** `maglinux-remove-old` (as maguser; `-y`
  does not ask) deletes all `*.old` files; the two "previous" boot menu entries then
  have nothing to boot until the next update.

---

## 14. Watchdog: reboot when maglin hangs, hardware reset when Linux hangs

**`maglinux-watchdogd`** (root service) does two jobs:

1. **maglin hangs or crashes → clean reboot.** maglin (`watchdog=/run/maglin-wd.fifo` in
   `maglin.ini`) feeds the service once a second. Without feeds:
   * after **240 s**: alarm to all terminals (`wall`: SSH sessions, console logins) and a
     pop-up on the desktop; again after **300 s**;
   * the pop-up's **Reset watchdog** (or `wd-reset` in a terminal) gives maglin another
     360 s;
   * after **360 s**: `systemctl reboot`, logged to the journal and to
     `/var/log/maglin/maglinux.log`.

   maglin is not watched while it is not running or after it ended on purpose (closed,
   `maglin-stop`, the panel button, a fatal error such as a configuration error).
   Times: `/etc/default/maglinux-watchdog`.
2. **Linux hangs or crashes → hardware reset.** The Vortex86DX3's ALi M6117-compatible
   watchdog (driver `alim6117_wdt`, `third_party/alim6117_wdt/`, built by the `kmod`
   stage, loaded by `maglinux-watchdog.service` on Vortex86 CPUs only) is fed by the
   service every 2 s, from boot on. If Linux or the service stop, the hardware resets
   the machine after **511 s**, the driver's maximum (`/etc/modprobe.d/alim6117_wdt.conf`). It also covers a
   reboot: from its start nothing feeds it, so a hung shutdown is reset too; at the end
   of a normal shutdown the driver stops it. Stopping the service by hand (`systemctl
   stop`) stops the hardware watchdog too.

The top panel's **WD** item shows the seconds since maglin's last feed (green, orange
from 240 s, red from 300 s), "idle" while maglin is not running, "disabled" (orange)
when switched off by hand. A click shows the status, with Reset watchdog and Disable /
Enable watchdog.

* **Disable / enable** (the WD dialog, or `wd-stop` / `wd-start`): switches off both
  jobs: no reboot when maglin hangs, no hardware watchdog. It stays disabled, also after
  a reboot, until enabled again.
* **Terminal commands:** `wd-query` (state, seconds since maglin's last feed, the
  hardware watchdog; exit code 0 when on), `wd-reset`, `wd-stop`, `wd-start`; long form:
  `maglinux-watchdog status|reset|disable|enable`.
* **Check:** `wd-query`; `wdctl`; `journalctl -u maglinux-watchdogd`.
* **Using the device directly from maglin instead** (no clean reboot, no alarms):
  `watchdog=/dev/watchdog` and `watchdog_timeout=<seconds>` (1-511) in `maglin.ini`;
  then disable the service's hardware watchdog (`wd-stop`), only one can use it.
* **Restarting `maglinux-watchdogd` while maglin runs:** maglin's feeds no longer reach
  the new service ("WD idle"); restart maglin afterwards.
* Needs a maglin package that sends "stop" when it ends on purpose.

---

## 15. FTP server (off by default)

`vsftpd` is installed but off. In a terminal (as maguser):

* **`ftp-start`**: start it, and keep it on across reboots; prints the address
  (`ftp://<address>/`);
* **`ftp-stop`**: stop it, and keep it off;
* **`ftp-query`**: on or off (exit code 0 when on).

Long form: `maglinux-ftp enable|disable|status`. Log in as maguser with its password;
anonymous and root logins are off, uploads are allowed, and the whole file system is
reachable as far as maguser may (its home, the SD card in `/run/sdcard`). Passive mode
uses ports 40000-40100. Settings: `/etc/vsftpd.conf` (from `overlay/`).

**Plain FTP sends the password unencrypted:** use it only on the local network or through
the WireGuard tunnel. SFTP (`sftp maguser@<address>`, or FileZilla/WinSCP with SFTP) goes
through the SSH server, is encrypted and always available.

---

## 16. Mail (send only)

The device sends mail through a mail server (`dma`, with a queue: mail that cannot be
sent, e.g. while offline, is tried again every 5 minutes). The settings come from
`config/mail.cfg` on the SD card, read at every boot (copy `config/mail.cfg.example`
and edit it): `server`, `port`, `tls` (`starttls`, `tls` or `none`), `user`,
`password` (e.g. a Gmail app password), `from`, `to`. Mail to root and maguser goes to
`to`. Without `mail.cfg`, mail stays on the device (`/var/mail/maguser`).

* **`maglinux-mail status`**: where mail goes; **`maglinux-mail test [address]`**: a
  test mail; **`maglinux-mail queue`** / **`flush`**: the waiting mails / send them now.
* **From scripts:** `mail -s "subject" root` (or an address); the sender is `from`.
  `/etc/default/maglinux-mail` has `MAIL_FROM` and `MAIL_TO`.
* **Log:** `sudo journalctl -t dma`.
* The password is on the card unencrypted (and on the device readable only by root and
  dma): use a mail account just for the devices.
