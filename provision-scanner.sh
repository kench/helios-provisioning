#!/bin/bash
# Provisions a Helios scanner (PROXmobil3) and writes the token and config to its USB drive.
# Kept for its familiar name and options: it runs provision-device.sh --target scanner, which
# also provisions the Debian boards (see prepare-board.sh). Options: provision-device.sh --help.
exec "$(dirname "$0")/provision-device.sh" --target scanner "$@"
