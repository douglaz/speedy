| System | File |
| --- | --- |
| Linux (x86-64) | `speedy-linux-x86_64-static.tar.gz` |
| macOS, Apple silicon | `speedy-macos-aarch64.tar.gz` |
| macOS, Intel | `speedy-macos-x86_64.tar.gz` |
| Windows (x86-64) | `speedy-windows-x86_64.zip` |

Speedy needs FFmpeg. The [quick start](https://github.com/douglaz/speedy/blob/@TAG@/README.md#quick-start)
says which version, how to install both, and what to do when macOS or Windows
warns about an unsigned program.

To check your download, get `SHA256SUMS` too and run the line for your
system in the same folder:

```bash
# Linux
grep speedy-linux-x86_64-static.tar.gz SHA256SUMS | sha256sum --check
# macOS, Apple silicon
grep speedy-macos-aarch64.tar.gz SHA256SUMS | shasum -a 256 --check
# macOS, Intel
grep speedy-macos-x86_64.tar.gz SHA256SUMS | shasum -a 256 --check
```

```powershell
# Windows: prints True
(Get-FileHash speedy-windows-x86_64.zip).Hash -eq (-split (Select-String windows SHA256SUMS).Line)[0]
```

These files were built from commit @COMMIT@.
