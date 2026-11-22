#!/bin/bash
# Armbian runs /root/provisioning.sh once as root after the first login (its automatic first-boot
# configuration, docs.armbian.com/user-guide/autoconfig). By then Armbian has created the user
# from /root/.not_logged_in_yet. The network may not be up yet, so the real work is a systemd
# service that retries until it's done: helios-firstboot.service (prepare-board.sh installed it).
set -euo pipefail

# The presets hold the passwords in plain text; Armbian should have removed them already.
if [ -f /root/.not_logged_in_yet ]; then
    shred -u /root/.not_logged_in_yet || rm -f /root/.not_logged_in_yet
fi
systemctl daemon-reload
systemctl enable --now --no-block helios-firstboot.service
echo "helios-firstboot.service started; follow it with: journalctl -fu helios-firstboot"
