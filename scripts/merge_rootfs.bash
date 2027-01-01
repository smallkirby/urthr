#!/bin/bash

set -euo pipefail

source "$(dirname "$0")/lib/util.bash"

if [ "$#" -ne 3 ]; then
  echo_error "Usage: $0 <external rootfs dir> <bootfs staging dir> <fat32|ext4>"
  exit 1
fi

src=$1
dst=$2
fstype=$3

if [ ! -d "$src" ]; then
  echo_error "External rootfs directory not found: $src"
  exit 1
fi

echo_normal "Merging external rootfs from $src into $dst"
opts=()
if [ "$fstype" = ext4 ]; then
  opts+=(--keep-symlinks)
fi
python3 "$(dirname "$0")/lib/materialize_symlinks.py" "${opts[@]}" "$src" "$dst"

# Large files are not supported on FAT32.
if [ "$fstype" = fat32 ]; then
  rm -rf "$dst/opt/zig" "$dst/usr/bin/zig"
fi

echo_normal "Done"
