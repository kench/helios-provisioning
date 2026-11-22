# Scanner USB drive (PROXdongl3)

Copy everything in this directory to the root of the USB drive: FAT32, label `MP_SD`.

```
autorun.sh                                         run at boot by the PROXdongl3, in place of the stock UI
helios/modules/4.9.166-fsl-imx-INIT-004/overlay.ko OverlayFS for the scanner's kernel (../scanner-kernel)
helios/ssh/authorized_keys                         public keys allowed to log in as root
helios/bin/helios                                  Helios, armv7 / glibc 2.28 (helios repo, cargo zigbuild)
helios/bin/softhsm2-util                           SoftHSM2's token tool (../scanner-softhsm/build-softhsm.sh)
helios/lib/softhsm/libsofthsm2.so                  the SoftHSM2 PKCS#11 module (same build)
helios/bin/ntpd                                    NTP client: minimal BusyBox (../scanner-ntp/build-ntpd.sh)
helios/save-token.sh                               saves the running token back to the drive
helios/etc/                                        optional: copied to /etc/helios (helios.toml, CA bundle)
```

On the first boot `autorun.sh` adds:

```
helios/ssh/ssh_host_*_key[.pub]   the scanner's SSH host keys, kept so its identity survives reboots
helios/autorun.log                what the script did on the last boot, including the IP address
```

and, after provisioning, `save-token.sh` adds `helios/softhsm/tokens/`: the master copy of the
SoftHSM2 token.

What `autorun.sh` does, without remounting `/` read-write (Software Architecture,
Development Notes):

0. Before anything else, records the clock in `/run/helios/boot-clock`: the system time and the
   boot time (`/proc/uptime`). Helios compares it with the right time once NTP has set the clock
   and reports how far off the clock was at power-on (`clock.boot_offset_s` in the `helios`
   shadow; LLD 1, section 4.11).
   Then detaches the kernel's framebuffer console from the screen (`/sys/class/vtconsole/*/bind`),
   so the display module owns `/dev/fb0` (LLD 9, section 3). The screen keeps its last image
   until Helios draws; the boot log is still in the journal and `helios/autorun.log`.
1. Loads `overlay.ko` from the drive and mounts OverlayFS on `/etc` and `/root`, with the
   writable layers in tmpfs. The vendor kernel was built without OverlayFS. If the module is
   missing or won't load, it copies `/etc` and `/root` into tmpfs and bind-mounts the copies
   instead. Either way everything is undone at reboot and done again by the script.
2. Installs the host keys from the drive, and writes an `sshd_config` that allows key-only root
   login (no passwords).
3. Installs `authorized_keys` for root and starts `sshd.socket`.
4. If `helios/bin/ntpd` is on the drive: sets the clock. The image has no NTP client, and the
   RTC was about 6 hours slow. `helios-ntpdate.service` steps the clock once the network is up
   (giving up after 90 s), and `helios-ntpd.service` keeps it in sync, both as the image's
   `systemd-timesync` user with only `CAP_SYS_TIME`. The kernel then writes UTC to the RTC every
   11 minutes (`CONFIG_RTC_SYSTOHC`). Even so, the clock still comes up about 5 h 55 min slow
   after every boot, warm or cold (found 2026-11-21; the cause is unknown), so the scanner
   depends on NTP. `helios.service` starts after the one-shot sync.
5. If Helios is on the drive (LLD 1, section 4.9):
   - adds the `helios` user and group (300) to the overlay's `passwd`, `group` and `shadow`,
     and adds `helios` to the `video` group for the screen (`/dev/fb0`, LLD 9); the unit also
     has `SupplementaryGroups=video`;
   - copies `helios/fonts/*.otf` and `*.ttf` to `/run/helios/fonts`: display fonts licensed for this
     project that mustn't be compiled into Helios (see `helios/fonts/NOTICE.txt`);
   - copies the binaries and the module into tmpfs: `/run/helios/bin`, `/run/helios/lib/softhsm`
     (`/` is read-only, so `helios.toml` needs
     `pkcs11_module = "/run/helios/lib/softhsm/libsofthsm2.so"`);
   - copies `helios/etc/*` to `/etc/helios` and writes `/etc/helios/softhsm2.conf`;
   - restores the token from `helios/softhsm/tokens` into `/run/helios/softhsm/tokens` (tmpfs,
     `helios`, `0700`), once per boot;
   - writes `/etc/systemd/system/helios.service` and starts it, but only when
     `helios/etc/helios.toml` and a token are both on the drive.

Running Helios's tools as the `helios` user (there is no `su` login for it):

```sh
H="systemd-run --quiet --uid=helios --gid=helios --wait --pipe -p WorkingDirectory=/tmp -E SOFTHSM2_CONF=/etc/helios/softhsm2.conf"
M=/run/helios/lib/softhsm/libsofthsm2.so
$H /run/helios/bin/softhsm2-util --module $M --show-slots
$H /run/helios/bin/helios provision show --module $M
```

After changing the token (provisioning), save it to the drive, with Helios stopped:

```sh
systemctl stop helios.service
sh /init/efad/mp_sd/helios/save-token.sh
```

It writes `tokens.new`, syncs and checks it, then swaps it in. FAT has no journal, so a power cut
mid-save leaves `tokens`, `tokens.new` or `tokens.old`, and `autorun.sh` uses them in that order.

Scanner facts (from `helios-diag.txt`): Linux 4.9.166-fsl-imx-INIT-004 (no built-in OverlayFS), glibc
2.28, BusyBox 1.29.3 with util-linux 2.32.1 `mount`, OpenSSH 7.9p1 with `sshd.socket`, no
`sftp-server`. The drive is mounted at `/init/efad/mp_sd` (vfat, `fmask=0022`).

Then, from this machine:

```sh
ssh root@<scanner-ip>
scp -O <file> root@<scanner-ip>:/tmp/   # scp needs the legacy protocol (-O) on the scanner
```

If SSH doesn't come up, put the drive back in this machine and read `helios/autorun.log`.

The host keys are private: anyone with the drive can impersonate the scanner's SSH server.
Keep the drive with the device.
