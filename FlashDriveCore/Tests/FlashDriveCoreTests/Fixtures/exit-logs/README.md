# exit-logs: real rclone v1.76.0 JSON logs at the moment a mount process exited (S4, ExitClassifier)

Captured 2026-11-27 by worker-2 on this Mac with the verified binary in `.tools/rclone/rclone-v1.76.0-osx-arm64/rclone`
(the review-round-1 raw captures are not on disk, so each one was reproduced with the same binary).
Every run used a named `local` remote, `--rc --rc-addr 127.0.0.1:<free port>` with credentials in the
environment, `--log-file … --log-level INFO --use-json-log`, its own `--config` and `--cache-dir` in a scratch
folder, and stdin `/dev/null`. **stderr was empty in every run** (rclone writes only to the log file).
The only edit: the scratch folder prefix was replaced by `/Users/tester/capture`.

| File | Command | Exit | Expected `ExitCause` |
|---|---|---|---|
| `port-in-use.jsonl` | nfsmount with the rc port already bound | 1 | `.portInUse` |
| `password-failed.jsonl` | encrypted config, `--password-command` helper exits 1 | 1 | `.configPasswordUnavailable` |
| `no-password.jsonl` | encrypted config, no password source, `--ask-password=false` | 1 | `.configPasswordUnavailable` |
| `fuse-missing.jsonl` | `rclone mount` (cmount) with no FUSE runtime installed | 1 | `.fuseMissing` |
| `fuse-init-race.jsonl` | **synthesised** from `fuse-missing.jsonl` with `: cgofuse: cannot find FUSE` removed (07 D1; replace with a real line from I3 or M-16) | 1 | `.fuseInitRace` |
| `mountpoint-missing.jsonl` | nfsmount onto a folder that does not exist | 1 | `.mountPointMissing` |
| `unknown-remote.jsonl` | nfsmount of `nosuchremote:` | 1 | `.unknownRemote` |
| `unmount-detected.jsonl` | a second `mount_nfs` of the export, then `/sbin/umount` of it; our mount stayed in the table (stale) | 0 | `.unmountDetected` |
| `sigterm-clean.jsonl` | SIGTERM while idle | 143 | (stop path; 0 or 143, I1 finding) |
