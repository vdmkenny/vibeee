#!/bin/sh
# Write an image's system half to a card that already carries vibeee,
# keeping the card's partition table, /cfg and /home.
#
#   update-sd.sh IMAGE CARD CFG_SECTOR
#
# CFG_SECTOR is where /cfg begins. Sector 0 takes the image's boot code
# and keeps the card's partition table and signature (bytes 446 to 511):
# `grow` may have extended the card's /home entry, and that size stays.
# Sectors 1 up to CFG_SECTOR take the image's.
#
# The card's first two entries, the system partition and /cfg, must be the
# image's. A card laid out otherwise is refused and left untouched: the
# system half written at this image's offsets would land in its /cfg.
# `make sd` writes a whole card instead.
#
# SUDO prefixes the commands that read or write CARD; it defaults to sudo
# and is empty when CARD is a file.
set -eu

[ $# -eq 3 ] || { echo "usage: update-sd.sh IMAGE CARD CFG_SECTOR" >&2; exit 2; }
image=$1
card=$2
cfg_sector=$3
sudo=${SUDO-sudo}

# MBR: boot code to 446, four 16-byte entries, then the 0x55AA signature.
TABLE_AT=446
TABLE_BYTES=66
KEPT_ENTRIES_BYTES=32

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

dd if="$image" of="$work/image" bs=512 count=1 2>/dev/null
$sudo dd if="$card" of="$work/card" bs=512 count=1 2>/dev/null

tail -c "$TABLE_BYTES" "$work/image" | head -c "$KEPT_ENTRIES_BYTES" > "$work/image-entries"
tail -c "$TABLE_BYTES" "$work/card" | head -c "$KEPT_ENTRIES_BYTES" > "$work/card-entries"
if ! cmp -s "$work/image-entries" "$work/card-entries"; then
    echo "update-sd: the card's system or /cfg partition is not where the image puts it;" >&2
    echo "update-sd: nothing written. 'make sd' rewrites the whole card." >&2
    exit 1
fi

head -c "$TABLE_AT" "$work/image" > "$work/sector0"
tail -c "$TABLE_BYTES" "$work/card" >> "$work/sector0"

$sudo dd if="$work/sector0" of="$card" bs=512 count=1 conv=notrunc 2>/dev/null
# The first MiB a sector at a time, past sector 0; the rest a MiB at a
# time, since every partition starts on a MiB boundary.
MIB_SECTORS=2048
[ $((cfg_sector % MIB_SECTORS)) -eq 0 ] || { echo "update-sd: /cfg does not start on a MiB boundary" >&2; exit 1; }
$sudo dd if="$image" of="$card" bs=512 skip=1 seek=1 count=$((MIB_SECTORS - 1)) conv=notrunc 2>/dev/null
$sudo dd if="$image" of="$card" bs=1048576 skip=1 seek=1 count=$((cfg_sector / MIB_SECTORS - 1)) conv=notrunc 2>/dev/null
