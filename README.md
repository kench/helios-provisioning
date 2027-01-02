# helios-provisioning

Provisioning for Helios devices: their identity (a SoftHSM2 token with the device key and
certificate), their registration with the bootstrap service, and the media they first boot
from: the PROXmobil3 scanner's USB drive and the Debian boards' SD cards. Everything runs on a
separate computer, never on the device. CC0-1.0 (`LICENSE`).

| Path | What |
| --- | --- |
| `provision-device.sh` | A device's token, `helios.toml`, provisioning record and registration |
| `register-device.sh` | Registration with the bootstrap service (SigV4), also on its own to retry |
| `update-device-token.sh` | Re-provisioning: the new token's PIN and challenge key on an existing record |
| `provision-scanner.sh` | `provision-device.sh --target scanner`, for the scanner's USB drive |
| `prepare-board.sh` | Puts a board's staged files on a flashed Armbian or Raspberry Pi OS SD card |
| `prepare-board-ssh.sh` | Provisions a board that's already running (no one at it), over SSH |
| `prepare-nas.sh` | Provisions a Synology NAS that runs the Helios package, over SSH; runs on macOS too |
| `prepare-mudi.sh` | Provisions a GL.iNet Mudi 7 router that runs the Helios package, over SSH; runs on macOS too |
| `add-console.sh` | Adds the on-device console to a board that's already running, over SSH |
| `add-storage-safety.sh` | Makes a running board's storage safer for power cuts, over SSH |
| `board/` | The boards' first boot: `provisioning.sh`, `helios-firstboot` and its service, `install-board.sh` (`prepare-board-ssh.sh`'s half on the board); `helios-console-setup`; `helios-storage-setup` and `helios-apt-lists-check` |
| `nas/` | The NAS's runbook (`README.md`) and `install-nas.sh`, the NAS's half of `prepare-nas.sh` (runs there with sudo) |
| `mudi/` | The Mudi 7's runbook (`README.md`) and `install-mudi.sh`, the router's half of `prepare-mudi.sh` |
| `scanner/` | The scanner's USB drive: `autorun.sh` (OverlayFS, SSH, NTP, Helios) and `save-token.sh` |
| `keys/` | The public keys of the Helios APT repository's three suites (`prepare-board.sh` checks their fingerprints) |

**Never in git** (`.gitignore`, and CI refuses them): provisioning records (`provisioned/`, which
hold SO PINs, user and console passwords and certificates), tokens, private keys, the licensed Roobert TW
Bold font, the scanner's diagnostic dumps, vendor software, and downloaded packages such as an
unpacked `pkcs11-provider/`.

## Devices (provisioning on a separate computer)

Helios devices are provisioned on this computer (LLD 1, section 4.9, decided 2026-11-20):
`provision-device.sh` makes the SoftHSM2 token with the device key and certificate, the
challenge key, `helios.toml` and the provisioning record, and registers the device with the
bootstrap service. It writes the result for one of two targets:

- `--target scanner`: the PROXmobil3's USB drive. `provision-scanner.sh` is a shortcut for this,
  with the same options as before.
- `--target board`: a staging directory for a Debian board (role `transcoder`), which
  `prepare-board.sh` puts on the board's SD card (below).

Run `./provision-device.sh --help` for the options.

```sh
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning ./provision-scanner.sh --drive /media/$USER/MP_SD \
    --mac <the scanner's MAC> --helios ../helios/target/release/helios
```

The `helios-provisioning` profile in `~/.aws/config` assumes the role of that name
(helios-cloud, `Provisioning` stack). That role can only create AWS IoT things and certificates,
attach them, and call `RegisterDevice` and `GetDevice` on the bootstrap admin API.

- Needs `softhsm2` (2.6.1), `opensc`, `openssl` 3 with `pkcs11-provider`, `python3`, `curl`
  7.75 or later (`--aws-sigv4`), the AWS CLI, and an x86-64 `helios` (`cargo build --release`).
- `pkcs11-provider` without root: `apt download pkcs11-provider`, `dpkg-deb -x` it, and pass
  `--pkcs11-provider <dir>/usr/lib/x86_64-linux-gnu/ossl-modules/pkcs11.so`. A copy unpacked
  that way can live in `pkcs11-provider/` here (Debian 1.0-3), which git ignores.
- `--test-certificate` uses a throwaway local CA instead of AWS IoT, for testing the flow.
- At the end it registers the device with the bootstrap service (`register-device.sh`, which
  signs `RegisterDevice` with SigV4), and `helios.toml` points `bootstrap.url` at the same
  service (`--bootstrap-url`, default the HeliosCloud stack's `BootstrapUrl`). After a successful
  registration the record's `pin` file is deleted: the service holds the PIN. If registration
  fails, the record keeps it; retry with
  `AWS_PROFILE=helios-provisioning ./register-device.sh provisioned/<thing>`. `--no-register`
  skips the step.
- The `helios.toml` it writes also turns on the display module (`[modules.display]`, US Pacific
  time, the drive's Roobert TW Bold for bold text; LLD 9), so re-provisioning keeps the scanner's
  screen, and the usb module (`[modules.usb]`, LLD 5). The scanner's Helios must be built with
  `--features module-display,module-usb`. Boards get `[modules.usb]` too; their package from the
  APT repository is built with `module-usb`.
- The record directory (`./provisioned/<thing>/`) keeps the SO PIN, the certificate, the
  challenge public key and `registered-device.json`. Keep it private.

Two pkcs11-provider 1.0 quirks the script works around: with SoftHSM2 it crashes at exit
unless configured with `pkcs11-module-quirks = no-deinit`, and it misreads PINs longer than
24 characters from a `pin-source` file, so the user PIN is 24 hex characters (96 bits).

Tested 2026-11-20 with `--test-certificate`: the resulting token passed
`helios provision verify` on the scanner. Run against AWS on 2026-11-21, before registration
existed: Helios got AWS credentials with the token on this computer and on the scanner (that
test identity was then deleted).

**A scanner's AWS access (Helios LLD 14):** for `--target scanner`, the certificate also gets
`helios-scanner-policy`, and helios.toml's `[aws] role_alias` (and the registration) is
`helios-scanner-role-alias` (helios-cloud's `ScannerAccess` stack). Its credentials can only do
the SOBA ticket check-in: write `BarcodeScans` and read `BevyTickets`, `TwitchAccountsBevyTickets`
and `TwitchAccounts`. Boards keep `helios-device-role-alias` and never get the scanner policy.
`--scanner-policy ""` provisions a scanner without it, with the device role alias. A scanner
provisioned before this (2026-11-29) gets the policy once, by hand:
`aws iot attach-policy --policy-name helios-scanner-policy --target <certificate-arn>` from its
record, and the role alias in its helios.toml.

## Debian boards (Orange Pi 5 Plus, Raspberry Pi 5)

Decided 2026-11-21: boards are provisioned on this computer like the scanner, the stock Armbian
image is flashed and then edited, and the operator logs in as a named sudo user with an SSH key.

1. Flash Armbian to the SD card and mount its root partition (for example `/media/$USER/armbi_root`).
2. Prepare it (Helios and helios-console must already be published to the APT repository):

   ```sh
   AWS_PROFILE=helios-provisioning ./prepare-board.sh --rootfs /media/$USER/armbi_root \
       --role transcoder --mac <board's Ethernet MAC> --user <your login> \
       --console-name <short name> --helios ../helios/target/release/helios
   ```

   `--helios` must be built with `cargo build --release --features module-web`: it hashes the
   board's console password (see **On-device console** below).

   It provisions the board (token staged in tmpfs), checks the APT key's fingerprint, and
   writes with sudo: Armbian's first-boot presets (`/root/.not_logged_in_yet`: your user with a
   random password, kept only in the record as `user-password` for sudo, a throwaway root
   password, `en_US.UTF-8`, US Pacific time), `/root/provisioning.sh`, the staged files in
   `/root/helios-provision` (0700), and `helios-firstboot` with its service. Your SSH key comes
   from `--ssh-key`, or the first ED25519 key in ssh-agent.
3. Unmount, boot the board on Ethernet, and follow it with
   `ssh <you>@<board> journalctl -fu helios-firstboot`.

**Raspberry Pi 5:** flash Raspberry Pi OS Lite (arm64, Trixie), mount both partitions (`rootfs`
and `bootfs`), and pass the boot partition too:

```sh
AWS_PROFILE=helios-provisioning ./prepare-board.sh --rootfs /media/$USER/rootfs \
    --bootfs /media/$USER/bootfs --role transcoder --mac <eth0 MAC> --mac <wlan0 MAC> \
    --user <your login> --console-name <short name> --helios ../helios/target/release/helios
```

Instead of Armbian's presets it writes a cloud-init NoCloud seed to the boot partition:
`user-data` (your user, the sudo password's SHA-512 hash only, your SSH key, the hostname, US
Pacific time), `meta-data` and `network-config` (DHCP on `eth0`), plus an empty `ssh` file,
which Raspberry Pi OS needs to start SSH (`sshswitch.service`; cloud-init alone leaves it off).
The staged files and `helios-firstboot` go on the root filesystem as for Armbian, with the
service enabled on the card and ordered after cloud-init, which creates the user first. It
refuses a card that has already booted (cloud-init's `/var/lib/cloud/instance` exists).

At first boot Armbian creates the user from the presets and runs `provisioning.sh`, which
removes the presets and starts `helios-firstboot.service`. That retries every minute until it
has: added the Helios APT repository's two suites, each `signed-by` its own staged key (`stable`
for Helios, `trixie` for kench/helios-packages; `prepare-board.sh` checks both fingerprints) and
installed `helios`, `helios-srtla-send` and `unattended-upgrades` (daily,
for both suites); installed the token in `/var/lib/helios/softhsm/tokens`
(`helios`, 0700), `/etc/helios/helios.toml`, the CAs and `softhsm2.conf`; made SSH key-only with
no root login and locked root's password; set up the on-device console and the hostname
`helios-<console name>` (below); started
`helios.service`; and shredded the staged files. The board's MAC addresses are needed for the
bootstrap registration: read them from the board's label, or boot the stock image once and run
`ip link`.

On an RK3588 board (from the device tree) first boot also adds helios-packages' `rk3588`
component and installs `helios-ffmpeg-rk3588` and `helios-gst-rockchip-rk3588`; every board gets
nginx with the RTMP module, nftables, the adaptive bitrate encoders (`helios-belacoder`,
`helios-ceracoder`), `iw` (to check the Wi-Fi adapter by hand, `iw dev <if> scan`) and gpsd with
gpsd-clients, and the stream daemon and rtmp-ingest start if `helios.toml` enables them.

**GPS** (LLD 10): first boot sets gpsd to read without clients and never write to a receiver
(`GPSD_OPTIONS="-n -b"`, `USBAUTO="true"`), and the board's `helios.toml` enables
`[modules.gps]`. gpsd opens receivers its udev rules know by itself; for one behind a USB serial
bridge they don't know (the owner's receiver is behind a Microchip MCP2221), pass its stable path
to `prepare-board.sh` as `--gps-device /dev/serial/by-id/...`, and Helios asks gpsd to open it.
The board's `helios.toml` also turns on the network position (`[modules.gps.network]`, LLD 18;
Helios 0.31.0 and later) with Bluetooth: while there's no good GPS fix, at most every 15 minutes,
Helios sends the fixed addresses and signals of the Wi-Fi access points and Bluetooth devices
around the board (never a network's name) for the cloud to look up with BeaconDB. First boot
installs `bluez` for `bluetoothctl`. A board provisioned before needs the two lines added to
its `helios.toml` by hand (`enabled = true`, `bluetooth = true`) and Helios restarted.
The board's `helios.toml` also enables `[modules.net]`. Its `[identity]` sets `token_copy = "tmpfs"`: SoftHSM runs on a
copy of the token in `/run/helios/token`, and the master on disk is written only when Helios
changes the token (LLD 1, section 4.12), since SoftHSM rewrites the token at every login and a
power cut then could destroy it.

**Bonding uplinks** (LLD 3, section 5): first boot adds `[modules.stream]` with `srtla_uplinks =
["net:ethernet", "net:wifi", "usb:ethernet", "usb:cellular", "usb:wifi"]`, so an `srtla://`
destination bonds the board's own Ethernet and Wi-Fi ports (whatever they're called) as well as USB
uplinks, each once it has an address and a default route. A port that gets a cable later joins by
itself. `net:*` needs Helios 0.13.0 or later. It also adds standard profiles for any source (test
pattern, camera or RTMP), through belacoder, adaptive, with AAC audio: on an RK3588, `hevc-480p`
(HEVC on the hardware encoder, 848x480, 500 to 2000 kbit/s, 1000 to start); on a Raspberry Pi 5,
which has no hardware video encoder, `x264-480p` (H.264 in software, the same range), `x264-720p`
(1000 to 4000 kbit/s) and `x264-1080p` (3000 to 6000 kbit/s, for a camera that sends 1080p MJPEG,
such as the Osmo Pocket 3), with Raspberry Pi OS's own FFmpeg (`/usr/bin/ffmpeg`). Streaming stays
off (`enabled` isn't set) until an operator turns it on, and a staged `helios.toml` that already has
`[modules.stream]` is left alone. First boot also enables `helios-routes` (source routing for bonded
uplinks) and `helios-wifi.path`, which the helios package enables only on an upgrade.

**Raspberry Pi 5 notes** (from the first one, 2026-11-26): USB-C Power Delivery offers at most 3 A
at 5 V, so with any supply but Raspberry Pi's 27 W one the Pi limits its USB ports to 600 mA in
total, and a camera that charges from USB (the Osmo Pocket 3) trips over-current until
`usb_max_current_enable=1` is set in `config.txt`. The Pocket's own H.264 can't be captured on the
Pi 5 (the driver gets no buffer size): use its MJPEG with `x264-1080p`.

**On-device console** (LLD 13): every board serves the Helios console itself, for a phone or
laptop on the same network with no internet, at `http://helios-<name>.local:8080/` (plain HTTP;
Helios's firewall lets only private and link-local addresses reach port 8080, so use it on
networks you trust). `--console-name` is the board's short name (1 to 56 lower-case letters,
digits and `-`, such as `pocket`), and the board's hostname is `helios-<name>`, so Avahi answers
that `.local` name by itself. `provision-device.sh` makes one random password per board (8
lower-case letters and digits, short enough to type on a phone; Helios slows wrong guesses from
each address, up to a minute apart), keeps it only in the record as `console-password`
(0600), and writes `[modules.web]` with its Argon2id hash (from `helios web hash-password`, on
stdin) into the staged `helios.toml`. At first boot `helios-console-setup` adds the
helios-console suite (`console`, `signed-by` its own key, checked like the others), installs
`avahi-daemon`, `libnss-mdns` and `helios-console` (unattended-upgrades covers that suite too),
sets the hostname, and copies the helios package's DNS-SD file to `/etc/avahi/services/`.

## A running board, over SSH (no one at it)

For a Raspberry Pi 5 (or an Orange Pi with Armbian) that's already running Raspberry Pi OS or
Armbian (Trixie, arm64) somewhere you can't get to: `prepare-board-ssh.sh` does what
`prepare-board.sh` and the first boot do, over SSH. The board needs a user who can `sudo` and
logs in with an SSH key, and no Helios yet. Check it first; `--check` creates nothing:

```sh
./prepare-board-ssh.sh --host <you>@<board> --console-name <short name> --check
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning ./prepare-board-ssh.sh --host <you>@<board> --console-name <short name> \
    --helios ../helios/target/release/helios
```

1. Over SSH, without sudo, it checks the OS, that Helios isn't installed, that you're in the
   `sudo` group and logged in with a key (`BatchMode`), and reads the board's built-in MAC
   addresses (not USB or virtual adapters; `--mac` gives them instead).
2. `provision-device.sh --target board` provisions the device here, as for an SD card: the
   token in tmpfs, `helios.toml` with a new console password's hash, the record and the
   registration.
3. The stage (with the board's current `authorized_keys`, plus your ssh-agent ED25519 key or
   `--ssh-key` if it's missing) and the `board/` scripts go over SSH's stdin to a tmpfs folder of
   yours on the board, with their SHA-256 sums.
4. `board/install-board.sh` runs there with `sudo` (your password on the board): it checks the
   sums, installs everything where `prepare-board.sh` would put it on the card, shreds the
   copy, and runs `helios-firstboot.service` with its log shown until it's done. If it fails (no
   network to the APT repository, say), the service tries again every minute:
   `ssh <you>@<board> journalctl -fu helios-firstboot`.

What differs from an SD card: SSH turns key-only, but the keys already in `authorized_keys`
stay, so nobody who logs in today is locked out; your password, the time zone and the network
are left as they are, so the record has no `user-password`. The hostname becomes
`helios-<name>`: keep reaching the board by its address. A board that already has Helios's
identity is refused: re-provision it instead (below).

## Synology NAS (DS220+, DS1621+)

A NAS runs Helios as a DSM package (helios's `dist/synology`), with the `ptz`, `web`, `net`
(read-only) and `synology` modules, and streaming when an operator turns it on. Unlike the other
devices, **a NAS makes its own key** (owner's decision, 2026-12-25): the package's Helios and
SoftHSM create the token and device key on the NAS, and only the certification request leaves
it. `prepare-nas.sh` runs on macOS (its own bash 3.2 is enough) or Linux and does the AWS and
bootstrap steps over SSH; `nas/install-nas.sh` is its half on the NAS.

```sh
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning ./prepare-nas.sh --host <you>@<NAS> --console-name <short name>
```

[`nas/README.md`](nas/README.md) is the whole procedure: what you need, installing the package
and its package source, provisioning step by step, checking the device, keeping the record,
changing the config afterwards, re-provisioning and retiring, and what to do when a step fails.

## GL.iNet Mudi 7

The router runs Helios as an OpenWrt package (helios's `dist/openwrt`, LLD 19) that reports its
network interfaces and addresses, with the role `router`. It makes its own key, as a NAS does.
`prepare-mudi.sh` runs on macOS (its own bash 3.2 and LibreSSL are enough) or Linux, and
`mudi/install-mudi.sh` is its half on the router.

```sh
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning ./prepare-mudi.sh --host root@192.168.8.1
```

[`mudi/README.md`](mudi/README.md) is the whole procedure. It hasn't been run on a real router
yet.

## Adding the console to a running board

For a board provisioned before the console (the Orange Pi and the Pi 5): with the owner's OK for
each board, and once the board runs a Helios release with the web module (it comes from the
`stable` suite by itself):

```sh
./add-console.sh --host <you>@<board> --record provisioned/t-... --console-name <short name> \
    --helios ../helios/target/release/helios
```

It makes `console-password` in the board's record (or uses the one there), copies
`helios-console-setup`, the console suite's key and a `[modules.web]` section with the hash to a
temporary folder on the board, and runs the setup with sudo: the record's `user-password` goes
to `sudo -S` on stdin (`--sudo-password-file` for another file). The setup does what first boot
does, adds `[modules.web]` to `/etc/helios/helios.toml` if it has none, restarts Helios, and
removes the folder. The board's hostname becomes `helios-<name>`, so add `--ssh-option
HostKeyAlias=...` or update `known_hosts` if you reach it by name. It can run again.

**A new console password** for a board that has one: run it again with `--new-password`. It makes
the new password in the record as `console-password.new`, replaces the hash in the board's
`[modules.web]` and restarts Helios (which signs everyone out), and only then moves it over
`console-password`. If the run fails part way, the board may have either one.

## Storage that survives power cuts

The boards lose power without shutting down, and Armbian's defaults for its ext4 root
(`journal_data_writeback` in the superblock, `commit=120` in `/etc/fstab`) let a power cut leave
a file with the right name and the wrong contents. That broke the Orange Pi's token
(2026-11-22) and one of its APT package lists (2026-11-28: "Problem parsing dependency", and
no upgrades until the list was deleted). At first boot `helios-storage-setup`:

- removes `journal_data_writeback` with `tune2fs`, so the root is mounted in ordered mode from the
  next boot (a file's contents reach the card before its new name and size), and removes
  `commit=` from `/` in `/etc/fstab` (ext4's 5 seconds), remounting with `commit=5` at once;
- installs `helios-apt-lists-check` and a drop-in that runs it before each of `apt-daily.service`'s
  updates: lists that don't match their `InRelease` hashes are removed and downloaded again.
  apt itself checks a list only when it downloads it, so it would keep a bad one.

Raspberry Pi OS already uses ordered mode with no `commit=`, so on the Pi 5 only the APT check
changes. For a board that's already running, with the owner's OK for each:

```sh
./add-storage-safety.sh --host <you>@<board> --record provisioned/t-...
```

It copies both scripts to a temporary folder on the board and runs the setup with sudo (the
record's `user-password` on stdin, `--sudo-password-file` for another file). Ordered mode
applies from the board's next boot. It can run again.

## Re-provisioning a board remotely

For a board whose token is lost or damaged (SoftHSM: "Token integrity check failed", Helios:
`no token with label "helios"`), or whose key must be replaced. The board keeps its thing name
and device ID, so its shadows, streams, Wi-Fi networks and config stay as they are; only the
token is new. Done for the Orange Pi on 2026-11-22. Needs SSH and sudo on the board, and
helios-cloud with SetDevicePin and PutChallengeKey (helios-cloud #22).

1. **Look up the board**: its thing name and device ID, from the old record's
   `registered-device.json` or `heliosctl devices get <thing>`.
2. **Build the new token** in tmpfs on this computer, for the same thing, without registering.
   This creates a new certificate attached to the thing and the device policy, and a new
   challenge key. Use a new record directory: the old one keeps the board's `user-password`.

   ```sh
   STAGE=$(mktemp -d /dev/shm/helios-stage.XXXXXXXX); chmod 0700 "$STAGE"
   AWS_PROFILE=helios-provisioning ./provision-device.sh --target board --stage "$STAGE" \
       --role transcoder --mac <a board MAC> --console-name <its console name> --thing-name t-... \
       --out provisioned/t-...-reprovisioned-$(date +%F) \
       --helios ../helios/target/release/helios --no-register
   ```

   `--mac` only fills in the record's RegisterDevice body, which isn't used; the staged
   `helios.toml` and the new record's `console-password` aren't used either (only the token is). The stage holds the
   only copy of the new device key until step 4: if this computer reboots, start again (and
   deactivate the certificate that run made).
3. **Point the record at the new token**, before the board sees it (the board fetches its PIN at
   bootstrap; the old PIN on the new token spends a PIN try and stops Helios):

   ```sh
   AWS_PROFILE=helios-provisioning ./update-device-token.sh provisioned/t-...-reprovisioned-<date> d-...
   ```

4. **Swap the token on the board.** Copy it into the board's tmpfs, then, on the board, stop
   Helios, move the old token aside (with `tokens.new` and `tokens.old`, which a board with
   `identity.token_copy = "tmpfs"` keeps: a fallback to one of them would bring the old identity
   back), install the new one and start Helios. `helios.toml` is left alone.

   ```sh
   tar -C "$STAGE" -cf - tokens | ssh <you>@<board> \
       'umask 077; mkdir -m 700 /dev/shm/helios-new-token && tar -C /dev/shm/helios-new-token -xf -'
   ssh <you>@<board>
   sudo systemctl stop helios
   T=/var/lib/helios/softhsm/tokens; D=$(date +%F)
   for d in "$T" "$T.new" "$T.old"; do [ ! -e "$d" ] || sudo mv "$d" "$d.broken-$D"; done
   sudo cp -r /dev/shm/helios-new-token/tokens "$T"
   sudo chown -R helios:helios "$T"
   sudo find "$T" -type d -exec chmod 700 {} +; sudo find "$T" -type f -exec chmod 600 {} +
   sync; sudo systemctl start helios
   journalctl -fu helios     # "bootstrapped", "identity ready", "MQTT connected"
   rm -rf /dev/shm/helios-new-token
   ```

5. **Finish**: delete the stage (`rm -rf "$STAGE"`); check from the cloud with `heliosctl devices
   get t-...`; deactivate the old certificate (`aws iot update-certificate --certificate-id <id>
   --new-status INACTIVE`: the provisioning role can't, so the owner does). Keep the moved-aside
   token until you're sure it isn't needed, then delete it.

Helios creates a new `helios-secrets` key on the new token, so values sealed to the old one (a
Wi-Fi passphrase in flight) can't be opened: set them again.

## The scanner's USB drive

`scanner/README.md` describes the drive's layout and `autorun.sh`. The drive also holds files that
never come here: the built Helios, SoftHSM2 and BusyBox `ntpd`, `overlay.ko`, the token, SSH host
and authorized keys, and the Roobert font.
