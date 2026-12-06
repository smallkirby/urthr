#!/bin/bash
#
# Fetch the Zig release tarball and place it in the staging directory of the board.
#
# Usage: bench/tar/setup.bash [board [staging dir]]
#   board: q35 | virt | rpi4b | rpi5 | rv64virt
#

set -euo pipefail

source "$(dirname "$0")/../../scripts/lib/util.bash"

VERSION=0.17.1

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"

board="${1:-q35}"
case "$board" in
  q35)
    arch=x86_64
    default_dir="$repo_root/zig-out/q35/esp"
    ;;
  virt | rpi4b | rpi5)
    arch=aarch64
    default_dir="$repo_root/zig-out/$board/bootfs/boot"
    ;;
  rv64virt)
    arch=riscv64
    default_dir="$repo_root/zig-out/rv64virt/bootfs/boot"
    ;;
  *)
    echo_error "Usage: $0 [board [staging dir]]"
    echo_error "  board: q35 | virt | rpi4b | rpi5 | rv64virt"
    exit 1
    ;;
esac
staging_dir="${2:-$default_dir}"

name="zig-${arch}-linux-${VERSION}.tar.xz"
url="https://ziglang.org/download/${VERSION}/${name}"

build_dir="$script_dir/build"
mkdir -p "$build_dir"

tarball="$build_dir/$name"
if [ ! -f "$tarball" ]; then
  echo_normal "Downloading $url"
  wget -q --show-progress -O "$tarball" "$url"
else
  echo_normal "Reusing $tarball"
fi

mkdir -p "$staging_dir"
install -m 644 "$tarball" "$staging_dir/$name"

echo_normal "Installed: $staging_dir/$name"
