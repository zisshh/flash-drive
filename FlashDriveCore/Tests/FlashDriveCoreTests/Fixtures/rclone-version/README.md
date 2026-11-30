# rclone version fixtures (S1)

| File | Origin |
|---|---|
| `official.txt` | Real stdout of `rclone version --config <scratch>/probe.conf --cache-dir <scratch>/cache` from the verified official binary `.tools/rclone/rclone-v1.76.0-osx-arm64/rclone` (06 §1), captured 2026-11-27 with an `env -i` child environment. |
| `brew.txt` | Hand-made: `official.txt` with `- go/tags: brew`, the tag Homebrew builds with (their `mount` is unsupported, 01 §3.1 [R10]). |
| `old.txt` | Hand-made: `official.txt` with `rclone v1.65.2` and `go1.21.6`, below the 1.76.0 minimum. |
