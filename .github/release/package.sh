#!/usr/bin/env bash
# Pack each BINARIES/speedy-PLATFORM/speedy[.exe] with the README and the licences into
# OUT/speedy-PLATFORM.tar.gz (.zip for Windows), and list the checksums in OUT/SHA256SUMS.
# Usage: package.sh BINARIES OUT
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$2"
out=$(cd "$2" && pwd)
cd "$1"

for name in speedy-*; do
  install -m 644 "$root/README.md" "$root/LICENSE-MIT" "$root/LICENSE-APACHE" "$name/"
  if [[ $name == speedy-windows-* ]]; then
    # The test machine has Microsoft's C++ runtime, a user's may not.
    libraries=$(objdump -p "$name/speedy.exe" | grep 'DLL Name')
    if grep -iE 'vcruntime|msvcp' <<< "$libraries"; then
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
