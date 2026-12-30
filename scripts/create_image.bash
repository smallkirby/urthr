#!/bin/bash

set -euo pipefail

source "$(dirname "$0")/lib/util.bash"

if [ "$#" -ne 4 ]; then
  echo_error "Usage: $0 <mbr|gpt> <fat32|ext4> <copy src> <output>"
  exit 1
fi

layout=$1
fstype=$2
cpsrc=$3
out=$4

case $fstype in
  fat32) mbr_type=0x0C ;; # W95 FAT32 (LBA)
  ext4)  mbr_type=0x83 ;; # Linux
  *)
    echo_error "Unknown filesystem type: $fstype"
    exit 1
    ;;
esac

case $layout in
  mbr)
    size_mib=2048
    ;;
  gpt)
    size_mib=4096
    # Leave the last MiB for the backup GPT.
    end_mib=$((size_mib - 1))
    ;;
  *)
    echo_error "Unknown disk layout: $layout"
    exit 1
    ;;
esac

readonly start_mib=1
readonly esp_size_mib=128
readonly sectors_per_mib=2048
readonly root_label="URTHR"

# Usage: format_fat32 <label> <start MiB> <size MiB> <copy src...>
function format_fat32()
{
  local label=$1
  local start=$2
  local size=$3
  shift 3

  # When the partition is small, use 1 sector per cluster to keep enough clusters for FAT32.
  local cluster=()
  if [ "$size" -le 260 ]; then
    cluster=(-s 1)
  fi

  mkfs.vfat \
    -F 32 \
    -n "$label" \
    "${cluster[@]}" \
    --offset=$((start * sectors_per_mib)) \
    "$out" \
    $((size * 1024)) \
    1>/dev/null

  mcopy \
    -i "$out"@@$((start * 1024 * 1024)) \
    -o \
    -s \
    "$@" \
    "::"
}

# Usage: format_ext4 <label> <start MiB> <size MiB> <copy src dir>
function format_ext4()
{
  local label=$1
  local start=$2
  local size=$3
  local src=$4

  fakeroot mkfs.ext4 \
    -q \
    -F \
    -L "$label" \
    -b 4096 \
    -O '^has_journal,^metadata_csum,^64bit,^dir_index' \
    -E offset=$((start * 1024 * 1024)) \
    -d "$src" \
    "$out" \
    "${size}M"
}

echo_normal "Creating disk image: $out"
rm -f "$out"
truncate -s "${size_mib}M" "$out"

case $layout in
  # MBR: only root partition.
  mbr)
    echo_normal "Creating MBR with $fstype partition"
    sfdisk "$out" 1>/dev/null <<< "$((start_mib * sectors_per_mib)),,$mbr_type,*"
    root_start_mib=$start_mib
    root_end_mib=$size_mib
    ;;

  # GPT: EFI System Partition and root partition.
  gpt)
    root_start_mib=$((start_mib + esp_size_mib))
    root_end_mib=$end_mib

    echo_normal "Creating GPT with ESP and root partition"
    parted -s "$out" \
      mklabel gpt \
      mkpart  ESP fat32 "${start_mib}MiB" "${root_start_mib}MiB" \
      set     1 esp on \
      mkpart  root "$fstype" "${root_start_mib}MiB" "${root_end_mib}MiB"

    echo_normal "Setting up ESP contents"
    format_fat32 "ESP" $start_mib $esp_size_mib "$cpsrc/efi"
    ;;
esac

echo_normal "Setting up $fstype contents"
root_size_mib=$((root_end_mib - root_start_mib))
case $fstype in
  fat32)
    find "$cpsrc" -type l -delete
    format_fat32 "$root_label" "$root_start_mib" "$root_size_mib" "$cpsrc"/*
    ;;
  ext4)
    format_ext4  "$root_label" "$root_start_mib" "$root_size_mib" "$cpsrc"
    ;;
esac

echo_normal "Done"
