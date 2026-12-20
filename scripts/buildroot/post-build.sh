#!/bin/sh

set -eu

readonly target="$1"
readonly name=user
readonly id=1000

add_entry() {
  grep -q "^$name:" "$target/etc/$1" || echo "$2" >>"$target/etc/$1"
}

add_entry passwd "$name:x:$id:$id::/home/$name:/bin/sh"
add_entry shadow "$name::::::::"
add_entry group  "$name:x:$id:"
mkdir -p "$target/home/$name"
