#!/usr/bin/env bash
# Print the licences of what the released programs contain besides speedy itself: the Rust
# libraries, Rust's standard library, LLVM's libunwind and musl. Each Rust library has to offer the
# MIT licence, and is used under it. Any other one stops the release until somebody has read it and changed this file.
# Run by `nix build .#third-party-licenses`.
# Usage: third-party-licenses.sh CRATES RUST MUSL
#   CRATES   folder with the source of each library in Cargo.lock, as NAME-VERSION
#   RUST     the Rust toolchain, with the source of the standard library
#   MUSL     the source archive of musl
set -euo pipefail
shopt -s inherit_errexit   # or a failing `cargo tree` in $(...) goes unnoticed

crates=$1
rust=$2
musl=$3

targets=(x86_64-unknown-linux-musl x86_64-apple-darwin aarch64-apple-darwin x86_64-pc-windows-msvc)
offers_mit='^([A-Za-z0-9. -]+ OR |[A-Za-z0-9.-]+/)*MIT( OR [A-Za-z0-9. -]+|/[A-Za-z0-9.-]+)*$'

heading() {
  printf '\n%s\n%s\n\n' "$(printf '=%.0s' {1..80})" "$1"
}

# Print the licence of each library that ends up in a program on any of the systems.
# Usage: libraries FOLDER_WITH_SOURCES [CARGO_TREE_OPTION...]
libraries() {
  local sources=$1 list name license files text target
  shift
  list=$(for target in "${targets[@]}"; do
    cargo tree --locked --offline --target "$target" --edges normal,no-proc-macro \
      --prefix none --no-dedupe --format '{p}|{l}' "$@" \
      --config 'source.crates-io.replace-with="local"' --config "source.local.directory='$sources'"
  done)
  # Packages with a path are speedy or the standard library itself.
  list=$(grep -v ' (/' <<< "$list" | sort -u)
  while IFS='|' read -r name license; do
    if [[ ! $license =~ $offers_mit ]]; then
      echo "$name does not offer the MIT licence, but '$license'" >&2
      return 1
    fi
    # Texts for other parts, such as tables of Unicode, may be in folders below.
    files=$(find -L "$sources/${name/ v/-}" -type f -iname 'licen[sc]e*' \
      ! -iname '*apache*' ! -iname '*zlib*' ! -iname '*0bsd*' | sort)
    if [ -z "$files" ] || ! text=$(tr '\n' '\0' <<< "$files" | xargs -0 cat --) ||
      ! grep -q 'Permission is hereby granted' <<< "$text"; then
      echo "$name has no file with the MIT licence" >&2
      return 1
    fi
    heading "$name"
    echo "$text"
  done <<< "$list"
}

version=$(rustc --version | cut -d " " -f 2)
echo "The speedy programs are built with Rust $version and contain the software below."
libraries "$crates" --package speedy-cli

library=$rust/lib/rustlib/src/rust/library
heading "Rust standard library"
sed -n '/id="in-tree-files"/,/id="out-of-tree-dependencies"/p' "$rust/share/doc/rust/COPYRIGHT-library.html" |
  sed 's/<[^>]*>//g; /^[[:space:]]*$/d' | grep -C 999 'The Rust Project Developers'
cat "$rust/share/doc/rust/licenses/Unicode-3.0.txt" "$library/compiler-builtins/LICENSE.txt"   # and MIT
export RUSTC_BOOTSTRAP=1   # the standard library uses unfinished features of Cargo
libraries "$library/vendor" --manifest-path "$library/std/Cargo.toml" --features backtrace,panic-unwind

heading "LLVM libunwind (in the Linux program)"
cat "$rust/lib/rustlib/src/rust/src/llvm-project/libunwind/LICENSE.TXT"

heading "musl (in the Linux program)"
tar -xzOf "$musl" --wildcards '*/COPYRIGHT'
