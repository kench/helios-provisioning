#!/bin/sh
# Helios scanner (PROXmobil3) autorun, run at boot by the PROXdongl3 from the root of the
# USB drive labelled MP_SD (mounted at /init/efad/mp_sd), in place of the stock UI. It runs
# as root. The drive stays plugged in.
#
# Never remounts / read-write (Software Architecture, Development Notes). /etc and /root get
# OverlayFS mounts with their writable layers in tmpfs, so every change is gone at reboot and
# made again by this script.
#
# The vendor kernel (4.9.166-fsl-imx-INIT-004) was built without OverlayFS, so the module
# comes from this drive (built by scanner-kernel/build-overlay.sh). If it is missing or won't
# load, for example after a kernel update, /etc and /root are copied into tmpfs and the copies
# bind-mounted over them instead, which works with the stock kernel.
#
# Then SSH: key-only root login with host keys kept on the drive.
#
# Then Helios (LLD 1, section 4.9): the helios user, the binaries and SoftHSM2 copied into
# tmpfs (/ is read-only, so nothing can go in /usr), /etc/helios, the SoftHSM2 token restored
# from the drive's master copy into tmpfs, and helios.service, started once the scanner is
# provisioned. Writes in normal use go to RAM; save-token.sh writes the token back to the drive.
#
# For the SOBA ticket check-in (LLD 14): helios joins dialout for the barcode engine's port, and
# helios-checkin-log.service runs `helios checkin-log serve` as root, the only writer of the
# drive's checkins/ (the drive is root-only and its permissions can't change while mounted).
#
# For remote reboot and power-off (Helios's power.reboot and power.poweroff): helios-power.path
# watches for the request Helios leaves in /run/helios/power and starts helios-power.service,
# which runs `helios power-apply` as root (helios's dist/systemd units, adapted).
#
# The userland is BusyBox 1.29.3 with util-linux mount, systemd 241, and OpenSSH 7.9p1 started
# by sshd.socket (one sshd -i per connection, so a new config applies to the next connection).
# There is no adduser, so the helios user is added to the overlay's passwd, group and shadow.
#
# Files on the drive:
#   /autorun.sh                                    this script
#   /helios/modules/<uname -r>/overlay.ko          OverlayFS for the scanner's kernel
#   /helios/ssh/authorized_keys                    public keys allowed to log in as root
#   /helios/ssh/ssh_host_*_key[.pub]               SSH host keys (created on first boot)
#   /helios/bin/helios, /helios/bin/softhsm2-util  Helios and SoftHSM2's tool (armv7, glibc 2.28)
#   /helios/bin/ntpd                               NTP client (minimal BusyBox, scanner-ntp)
#   /helios/lib/softhsm/libsofthsm2.so             the SoftHSM2 PKCS#11 module
#   /helios/fonts/*.otf, *.ttf                     licensed display fonts, copied to /run/helios/fonts
#   /helios/etc/*                                  copied to /etc/helios (helios.toml, CA bundle)
#   /helios/softhsm/tokens/                        master copy of the token (from save-token.sh)
#   /helios/save-token.sh                          saves the running token back to the drive
#   /helios/autorun.log                            what this script did on the last boot
#   /checkins/<date>-<event>.csv                   the check-in's scan log (helios-checkin-log)
#
# In tmpfs, besides the copies: /run/helios/boot-clock, the clock before NTP set it.

# The boot clock mark for Helios's clock checks (LLD 1, section 4.11): the system time and the
# boot time (/proc/uptime counts CLOCK_BOOTTIME), taken first, before NTP steps the clock.
BOOT_CLOCK="$(date +%s) $(cut -d' ' -f1 /proc/uptime)"

DRIVE=$(cd "$(dirname "$0")" && pwd)
STATE=$DRIVE/helios
LOG=$STATE/autorun.log
RUN=/run/helios
MODULE=$STATE/modules/$(uname -r)/overlay.ko

# Helios, all under $RUN (tmpfs). The PKCS#11 module isn't at Helios's default path, so
# helios.toml sets identity.pkcs11_module = "/run/helios/lib/softhsm/libsofthsm2.so".
HELIOS_ID=300
BIN=$RUN/bin
NTP_PEERS="-p 0.pool.ntp.org -p 1.pool.ntp.org -p 2.pool.ntp.org -p 3.pool.ntp.org"
LIB=$RUN/lib/softhsm
TOKENS=$RUN/softhsm/tokens
MASTER=$STATE/softhsm/tokens

mkdir -p "$STATE" 2>/dev/null
exec >"$LOG" 2>&1
echo "helios autorun: $(date) on $(uname -a)"
echo "drive: $DRIVE"
set -x

fail() {
    echo "FAILED: $*"
    sync
    exit 1
}

mounted() {
    grep -q " $1 " /proc/mounts
}

have_overlay() {
    grep -qw overlay /proc/filesystems
}

# Makes $1 writable without writing to the root filesystem: an OverlayFS mount with its upper
# layer in tmpfs, or without OverlayFS, a tmpfs copy bind-mounted over it.
writable() {
    dir=$1
    name=$(echo "$dir" | tr / _)
    if mounted "$dir"; then
        # Already done on this boot.
        return 0
    fi
    mode=$(stat -c %a "$dir")
    if have_overlay; then
        layer=$RUN/overlay$name
        mkdir -p "$layer/upper" "$layer/work" || fail "can't create $layer"
        chmod 0700 "$layer"
        chmod "$mode" "$layer/upper"
        if mount -t overlay overlay \
            -o "lowerdir=$dir,upperdir=$layer/upper,workdir=$layer/work" "$dir"; then
            return 0
        fi
        echo "WARNING: OverlayFS mount on $dir failed; using a tmpfs copy"
        rm -rf "$layer"
    fi
    copy=$RUN/copy$name
    rm -rf "$copy"
    mkdir -p "$copy/dir" || fail "can't create $copy"
    chmod 0700 "$copy"
    cp -a "$dir/." "$copy/dir/" || fail "can't copy $dir"
    chmod "$mode" "$copy/dir"
    mount --bind "$copy/dir" "$dir" || fail "can't bind-mount over $dir"
}

# Adds a line to a passwd-style file unless an entry with that name is already there.
add_entry() {
    file=$1
    name=$2
    line=$3
    grep -q "^$name:" "$file" && return 0
    echo "$line" >>"$file" || fail "can't add $name to $file"
}

# Adds user $2 to the members of group $1 in /etc/group, unless it's there already.
add_member() {
    group=$1
    user=$2
    line=$(grep "^$group:" /etc/group) || {
        echo "WARNING: no $group group; $user not added"
        return 0
    }
    case ",${line##*:}," in
    *",$user,"*) return 0 ;;
    esac
    case "$line" in
    *:) line="$line$user" ;;
    *) line="$line,$user" ;;
    esac
    sed -i "s/^$group:.*/$line/" /etc/group || fail "can't add $user to $group"
}

# /run is tmpfs on this system. $RUN is world-searchable so the helios user can reach its
# binaries and token; the overlay layers inside it are 0700.
if ! mkdir -p "$RUN" || ! chmod 0755 "$RUN"; then
    fail "can't create $RUN"
fi
# Helios reads it once NTP has fixed the clock, and reports how far off it was at power-on.
echo "$BOOT_CLOCK" >"$RUN/boot-clock" && chmod 0644 "$RUN/boot-clock" \
    || echo "WARNING: can't write $RUN/boot-clock"

# The screen belongs to Helios's display module (LLD 9, section 3; agreed 2026-11-21): detach
# the kernel's framebuffer console from /dev/fb0 so its text and cursor don't draw over Helios's
# screens. The screen keeps its last image until Helios draws. The boot log is still in the
# journal and autorun.log. Undo with: echo 1 > /sys/class/vtconsole/vtconN/bind
for vt in /sys/class/vtconsole/vtcon*; do
    [ -f "$vt/name" ] || continue
    case "$(cat "$vt/name")" in
    *"frame buffer device"*)
        if [ "$(cat "$vt/bind")" = 1 ]; then
            echo 0 >"$vt/bind" && echo "console detached from the framebuffer ($vt)" \
                || echo "WARNING: can't detach the console ($vt)"
        fi
        ;;
    esac
done

if ! have_overlay; then
    if [ -f "$MODULE" ]; then
        insmod "$MODULE" || echo "WARNING: can't load $MODULE; using tmpfs copies"
    else
        echo "WARNING: no $MODULE for this kernel; using tmpfs copies"
    fi
fi
writable /etc
writable /root
grep -E " /etc | /root " /proc/mounts

# Host keys live on the drive so the scanner keeps the same SSH identity across reboots and
# doesn't use the keys baked into the vendor image. The drive is mounted world-readable
# (fmask=0022), so sshd gets private copies.
for type in ed25519 rsa; do
    key=$STATE/ssh/ssh_host_${type}_key
    if [ ! -s "$key" ]; then
        rm -f "/tmp/host_$type" "/tmp/host_$type.pub"
        ssh-keygen -q -t "$type" -N "" -f "/tmp/host_$type" || fail "can't create a $type host key"
        if ! cp "/tmp/host_$type" "$key" || ! cp "/tmp/host_$type.pub" "$key.pub"; then
            fail "can't save the $type host key to the drive"
        fi
        rm -f "/tmp/host_$type" "/tmp/host_$type.pub"
    fi
    install -m 0600 -o root -g root "$key" "/etc/ssh/ssh_host_${type}_key" \
        || fail "can't install the $type host key"
    install -m 0644 -o root -g root "$key.pub" "/etc/ssh/ssh_host_${type}_key.pub" \
        || fail "can't install the $type host public key"
done

# Key-only root login. The whole config is written here: there is no sftp-server on the
# scanner, so scp needs -O (the legacy protocol).
cat >/etc/ssh/sshd_config <<CONFIG || fail "can't write sshd_config"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
Port 22
HostKey /etc/ssh/ssh_host_ed25519_key
HostKey /etc/ssh/ssh_host_rsa_key
PermitRootLogin prohibit-password
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys
PasswordAuthentication no
ChallengeResponseAuthentication no
PermitEmptyPasswords no
X11Forwarding no
CONFIG
chmod 0644 /etc/ssh/sshd_config
/usr/sbin/sshd -t -f /etc/ssh/sshd_config || fail "sshd rejects the new config"

install -d -m 0700 -o root -g root /root/.ssh || fail "can't create /root/.ssh"
install -m 0600 -o root -g root "$STATE/ssh/authorized_keys" /root/.ssh/authorized_keys \
    || fail "can't install authorized_keys"

systemctl start sshd.socket || fail "can't start sshd.socket"

set +x
echo "SSH is up. Host key fingerprints:"
for type in ed25519 rsa; do
    ssh-keygen -l -f "/etc/ssh/ssh_host_${type}_key.pub"
done
echo "Addresses:"
ip -4 -o addr show 2>/dev/null || ifconfig

# Time. The image has no NTP client (no systemd-timesyncd, and BusyBox without ntpd), and its
# RTC was found about 6 hours slow (it seems to hold US Central time). The drive's ntpd is a
# minimal BusyBox build (scanner-ntp/build-ntpd.sh). helios-ntpdate steps the clock once the
# network is up and helios.service waits for it; helios-ntpd then keeps it in sync. Both run as
# the image's systemd-timesync user with only CAP_SYS_TIME. Once ntpd has synced, the kernel
# (CONFIG_RTC_SYSTOHC=y) writes UTC to the RTC every 11 minutes, which corrects it for good
# (agreed 2026-11-20), so the scanner also boots with the right time without the drive.
if [ -f "$STATE/bin/ntpd" ]; then
    set -x
    install -d -m 0755 "$BIN" || fail "can't create $BIN"
    install -m 0755 "$STATE/bin/ntpd" "$BIN/ntpd" || fail "can't install ntpd"
    for unit in helios-ntpdate helios-ntpd; do
        if [ "$unit" = helios-ntpdate ]; then
            description="Set the clock from NTP once"
            service="Type=oneshot
ExecStart=$BIN/ntpd -n -q $NTP_PEERS
TimeoutStartSec=90"
            order="Wants=network-online.target
After=network-online.target"
        else
            description="Keep the clock in sync with NTP"
            service="ExecStart=$BIN/ntpd -n $NTP_PEERS
Restart=always
RestartSec=60"
            order="After=helios-ntpdate.service"
        fi
        cat >"/etc/systemd/system/$unit.service" <<UNIT || fail "can't write $unit.service"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
[Unit]
Description=$description (Helios autorun)
$order

[Service]
$service
User=systemd-timesync
AmbientCapabilities=CAP_SYS_TIME
CapabilityBoundingSet=CAP_SYS_TIME
NoNewPrivileges=yes
UNIT
        chmod 0644 "/etc/systemd/system/$unit.service"
    done
    systemctl daemon-reload || fail "systemctl daemon-reload failed"
    systemctl start --no-block helios-ntpdate.service helios-ntpd.service \
        || fail "can't start the NTP units"
    set +x
    echo "NTP started (clock now $(date -u))"
fi

if [ ! -f "$STATE/bin/helios" ] || [ ! -f "$STATE/lib/softhsm/libsofthsm2.so" ]; then
    echo "No Helios on the drive; done: $(date)"
    sync
    exit 0
fi
set -x

# The helios user and group (system IDs, unused in the vendor image). Locked password.
if grep -q "^[^:]*:x:$HELIOS_ID:" /etc/passwd && ! grep -q "^helios:x:$HELIOS_ID:" /etc/passwd; then
    fail "UID $HELIOS_ID is taken"
fi
add_entry /etc/group helios "helios:x:$HELIOS_ID:"
add_entry /etc/passwd helios "helios:x:$HELIOS_ID:$HELIOS_ID:Helios agent:$RUN:/bin/false"
add_entry /etc/shadow helios "helios:!::0:99999:7:::"
# The display module writes to /dev/fb0 (root:video 0660; LLD 9, section 10).
add_member video helios
# The barcode module reads the engine's port, /dev/ttyUSB0 (root:dialout 0660; LLD 8).
add_member dialout helios

# Binaries into tmpfs, so Helios doesn't depend on the drive after boot.
install -d -m 0755 "$BIN" "$LIB" || fail "can't create $BIN and $LIB"
install -m 0755 "$STATE/bin/helios" "$BIN/helios" || fail "can't install helios"
if [ -f "$STATE/bin/softhsm2-util" ]; then
    install -m 0755 "$STATE/bin/softhsm2-util" "$BIN/softhsm2-util" \
        || fail "can't install softhsm2-util"
fi
install -m 0755 "$STATE/lib/softhsm/libsofthsm2.so" "$LIB/libsofthsm2.so" \
    || fail "can't install libsofthsm2.so"

# Fonts for the display module that are licensed for this project but mustn't be compiled into
# Helios (helios.toml's modules.display.bold_font points here; LLD 9). Helios falls back to its
# built-in font if one is missing, so a failed copy is only a warning.
if [ -d "$STATE/fonts" ]; then
    install -d -m 0755 "$RUN/fonts" || echo "WARNING: can't create $RUN/fonts"
    for f in "$STATE"/fonts/*.otf "$STATE"/fonts/*.ttf; do
        [ -f "$f" ] || continue
        install -m 0644 "$f" "$RUN/fonts/$(basename "$f")" || echo "WARNING: can't install $f"
    done
fi

# /etc/helios: the drive's helios/etc files, and the SoftHSM2 config.
install -d -m 0755 /etc/helios || fail "can't create /etc/helios"
for f in "$STATE"/etc/*; do
    [ -f "$f" ] || continue
    install -m 0644 "$f" "/etc/helios/$(basename "$f")" || fail "can't install $f"
done
cat >/etc/helios/softhsm2.conf <<CONFIG || fail "can't write softhsm2.conf"
# Written by the Helios autorun.sh at boot. The token is a tmpfs copy of the drive's master
# copy (LLD 1, section 4.9); save-token.sh writes it back.
directories.tokendir = $TOKENS
objectstore.backend = file
log.level = INFO
slots.removable = false
slots.mechanisms = ALL
CONFIG
chmod 0644 /etc/helios/softhsm2.conf

# The token: restored once per boot. A second run keeps the tmpfs copy, which may hold
# changes not yet saved to the drive. If save-token.sh was interrupted, tokens.new is
# complete whenever tokens is missing (it is synced before the swap), then tokens.old.
install -d -m 0750 -o root -g helios "$RUN/softhsm" || fail "can't create $RUN/softhsm"
if [ -d "$TOKENS" ]; then
    echo "token already restored on this boot; keeping $TOKENS"
else
    src=
    for candidate in "$MASTER" "$MASTER.new" "$MASTER.old"; do
        if [ -d "$candidate" ]; then
            src=$candidate
            break
        fi
    done
    if [ -n "$src" ]; then
        cp -r "$src" "$TOKENS" || fail "can't copy the token from $src"
    else
        echo "no token on the drive yet (not provisioned)"
        mkdir "$TOKENS" || fail "can't create $TOKENS"
    fi
    chown -R helios:helios "$TOKENS" || fail "can't chown $TOKENS"
    chmod -R u=rwX,go= "$TOKENS" || fail "can't chmod $TOKENS"
fi

# The check-in's scan log helper (LLD 14, section 5a), for a Helios that has it: the only
# process that writes the drive's checkins/, as root, for lines Helios sends over its socket
# (0660, group helios). It can append CSV lines to <date>-<event>.csv files there and nothing
# else. Without it, check-in still works; only the log on the drive is missing.
HELPER=
if "$BIN/helios" checkin-log --help >/dev/null 2>&1; then
    HELPER=helios-checkin-log.service
    cat >/etc/systemd/system/helios-checkin-log.service <<UNIT || fail "can't write helios-checkin-log.service"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
[Unit]
Description=Helios check-in scan log helper (the USB drive's checkins/)
Before=helios.service

[Service]
ExecStart=$BIN/helios checkin-log serve --dir $DRIVE/checkins --socket $RUN/checkin-log.sock --socket-gid $HELIOS_ID
Restart=always
RestartSec=2
NoNewPrivileges=yes
LimitCORE=0
UNIT
    chmod 0644 /etc/systemd/system/helios-checkin-log.service
fi

# Remote reboot and power-off, for a Helios that has them: as on the boards (helios's
# dist/systemd/helios-power.*), Helios leaves a request in its runtime directory
# /run/helios/power and helios-power.path starts helios-power.service, which runs
# `helios power-apply` as root: it checks the request, waits the few seconds Helios asked for,
# syncs and runs `systemctl reboot` or `systemctl poweroff`.
POWER=
if "$BIN/helios" power-apply --help >/dev/null 2>&1; then
    POWER=helios-power.path
    cat >/etc/systemd/system/helios-power.path <<UNIT || fail "can't write helios-power.path"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
[Unit]
Description=Watch for Helios's power requests

[Path]
PathExists=$RUN/power/request
Unit=helios-power.service
UNIT
    cat >/etc/systemd/system/helios-power.service <<UNIT || fail "can't write helios-power.service"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
[Unit]
Description=Restart or power off as Helios asked

[Service]
Type=oneshot
ExecStart=$BIN/helios power-apply
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectKernelModules=yes
RestrictSUIDSGID=yes
LockPersonality=yes
LimitCORE=0
UNIT
    chmod 0644 /etc/systemd/system/helios-power.path /etc/systemd/system/helios-power.service
fi

# The unit, in the /etc overlay. Based on the repo's dist/systemd/helios.service.
cat >/etc/systemd/system/helios.service <<UNIT || fail "can't write helios.service"
# Written by the Helios autorun.sh at boot (in tmpfs; the root filesystem is unchanged).
[Unit]
Description=Helios on-device agent
Wants=network-online.target helios-ntpdate.service $HELPER
After=network-online.target helios-ntpdate.service $HELPER

[Service]
User=helios
# The screen (/dev/fb0, root:video) for the display module, and the barcode engine's port
# (/dev/ttyUSB0, root:dialout) for the barcode module.
SupplementaryGroups=video dialout
ExecStart=$BIN/helios
Restart=on-failure
# Exit code 78 (EX_CONFIG): a wrong or locked PIN, or a certificate that doesn't match the key.
# Restarting would spend another PIN try.
RestartPreventExitStatus=78
LimitCORE=0
Environment=SOFTHSM2_CONF=/etc/helios/softhsm2.conf
# Where the power module leaves its request for helios-power.path (emptied when Helios stops).
RuntimeDirectory=helios/power
RuntimeDirectoryMode=0700
UNIT
chmod 0644 /etc/systemd/system/helios.service
systemctl daemon-reload || fail "systemctl daemon-reload failed"

# Started only once provisioned. --no-block: this script runs inside init-rc.service, which
# waits for it, and helios.service waits for network-online.target.
set +x
if [ ! -f /etc/helios/helios.toml ]; then
    echo "Helios installed, not started: no helios/etc/helios.toml on the drive"
elif [ -z "$(ls -A "$TOKENS")" ]; then
    echo "Helios installed, not started: no token yet (provision, then run save-token.sh)"
else
    if [ -n "$HELPER" ]; then
        systemctl start --no-block "$HELPER" || echo "WARNING: can't start $HELPER"
    fi
    if [ -n "$POWER" ]; then
        systemctl start --no-block "$POWER" || echo "WARNING: can't start $POWER"
    fi
    systemctl start --no-block helios.service || fail "can't start helios.service"
    echo "Helios started"
fi
echo "done: $(date)"
sync
