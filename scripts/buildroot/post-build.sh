#!/bin/sh

set -eu

readonly target="$1"

add_entry() {
  grep -q "^$name:" "$target/etc/$1" || echo "$2" >>"$target/etc/$1"
}

add_user() {
  name=user
  id=1000

  add_entry passwd "$name:x:$id:$id::/home/$name:/bin/sh"
  add_entry shadow "$name::::::::"
  add_entry group  "$name:x:$id:"
  mkdir -p "$target/home/$name"
}

install_zig() {
  readonly version=0.17.0
  case "$URTHR_ARCH" in
    x86_64)  sha256=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026 ;;
    aarch64) sha256=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8 ;;
    riscv64) sha256=18ff032ac6cecf746a84259f6463264f13160ff88bc3b80722ce06f9479b82ed ;;
  esac
  readonly archive="zig-$URTHR_ARCH-linux-$version"
  readonly tarball="$BR2_DL_DIR/$archive.tar.xz"

  if [ ! -f "$tarball" ]; then
    mkdir -p "$BR2_DL_DIR"
    wget -q -O "$tarball.tmp" "https://ziglang.org/download/$version/$archive.tar.xz"
    mv "$tarball.tmp" "$tarball"
  fi
  echo "$sha256 $tarball" | sha256sum -c - >/dev/null

  rm -rf "$target/opt/zig"
  mkdir -p "$target/opt/zig"
  tar -xJf "$tarball" -C "$target/opt/zig" --strip-components=1

  cat >"$target/usr/bin/zig" <<'EOS'
#!/bin/sh
exec /opt/zig/zig "$@"
EOS
  chmod +x "$target/usr/bin/zig"
}

add_user
install_zig
