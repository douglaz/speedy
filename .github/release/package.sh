#!/usr/bin/env bash
# Pack each BINARIES/speedy-PLATFORM/speedy[.exe] with the README, speedy's licences and the file
# THIRD_PARTY_LICENSES into OUT/speedy-PLATFORM.tar.gz (.zip for Windows), and list the checksums
# in OUT/SHA256SUMS. OUT must not exist yet.
# Usage: package.sh BINARIES THIRD_PARTY_LICENSES OUT
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
licenses=$(realpath "$2")
mkdir "$3"
out=$(cd "$3" && pwd)
cd "$1"

# Each of these is tested before the release. Nothing may be missing, or come along untested.
names=(speedy-linux-x86_64-static speedy-macos-aarch64 speedy-macos-x86_64 speedy-windows-x86_64)
if [ "$(ls -A)" != "$(printf '%s\n' "${names[@]}")" ]; then
  echo "Expected ${names[*]}, but there is:" >&2
  ls -A >&2
  exit 1
fi

for name in "${names[@]}"; do
  program=speedy
  if [[ $name == speedy-windows-* ]]; then program=speedy.exe; fi
  if [ "$(ls -A "$name")" != "$program" ]; then
    echo "Expected only $program in $name" >&2
    exit 1
  fi
  install -m 644 "$root/README.md" "$root/LICENSE-MIT" "$root/LICENSE-APACHE" "$name/"
  install -m 644 "$licenses" "$name/THIRD-PARTY-LICENSES"
  if [[ $name == speedy-windows-* ]]; then
    # The test machine has Microsoft's C++ runtime, a user's may not.
    libraries=$(objdump -p "$name/speedy.exe" | grep 'DLL Name')
    if grep -iE 'vcruntime|msvcp|msvcr[0-9]|concrt|vcomp' <<< "$libraries"; then
      echo "speedy.exe needs the Visual C++ runtime" >&2
      exit 1
    fi
    zip -qr "$out/$name.zip" "$name"
  else
    chmod 755 "$name/speedy"
    tar -czf "$out/$name.tar.gz" --owner=0 --group=0 --numeric-owner "$name"
  fi
done

cd "$out"
sha256sum -- speedy-* > SHA256SUMS
cat SHA256SUMS
