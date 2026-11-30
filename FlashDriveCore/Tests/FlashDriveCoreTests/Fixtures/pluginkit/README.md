# pluginkit fixtures (S1)

Output of `pluginkit -m -v -p com.apple.fskit.fsmodule`. Column 1 is the user's election (`+` use, `-` ignore,
blank = default; 00-environment.md §4), then four spaces, then tab-separated `bundleID(version)`, UUID, date, path.

| File | Origin |
|---|---|
| `fuse-t-absent.txt` | Real output from the dev Mac (2026-11-27), **sanitised**: the Apple lines are verbatim; the one third-party entry was replaced by the neutral placeholder `com.example.other.fsmodule` (bundle ID, version, UUID, app name and path all replaced). |
| `fuse-t-enabled.txt` | Hand-made: `fuse-t-absent.txt` plus a `+` FUSE-T line. |
| `fuse-t-disabled.txt` | Hand-made: the same with a `-` FUSE-T line. |
| `both-runtimes.txt` | Hand-made: a blank-election FUSE-T line and a `+` macFUSE line. |

The FUSE-T and macFUSE lines are placeholders (`com.example.fuse-t.fsmodule`, `com.example.macfuse.fsmodule`):
the real FSKit module bundle IDs are UNVERIFIED (01 §3.2). The parser matches `fuse-t` / `macfuse` anywhere in
the bundle ID or the path, case-insensitively, so these lines exercise the same rule a real line would.
No real third-party product names may appear in these files.
