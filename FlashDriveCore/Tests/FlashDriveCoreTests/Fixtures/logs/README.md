# rclone JSON log fixtures (S7)

One rclone `--use-json-log` line per row: `{"time","level","msg","source",…}` (06 §5). Plain-text rows are
deliberate: the tailer must tolerate them (06 §6 item 11). Used by `ErrorClassifierTests`, `JSONLogTailerTests`
and `ActivityMonitorTests`. Fake secrets use the form `FIXTURE-SECRET-n`.

**What is real and what is not.** Only some lines have been seen from a real rclone v1.76.0. The rest were
written from rclone's source-visible message text, Go's `net` error strings, or the provider's documented error
reasons (04 §1.10 Google, 04 §2.9 Dropbox), because 06 could not use credentialed remotes (06 §7).
**Manual check M-11 replaces every "NOT OBSERVED LIVE" file with lines captured from a real account.**

| File | Status | Source of the text |
|---|---|---|
| `benign.jsonl` | **Observed live** (06 §5), except the `object`/`size` values and the rc user name, which are illustrative | `Serving remote control…`, `NFS Server running at…\n`, `vfs cache: queuing for upload in 5s`, `Copied (new)` / `Copied (replaced existing)`, `vfs cache: upload succeeded try #1`, `…Unauthorized request from <user>`, `Signal received: terminated`, `Unmounted rclone mount`, `Exiting...`, and the plain-text DEBUG `Setting --rc-pass … from environment variable` line |
| `unmount-detected.jsonl` | **Observed live** (review round 1: `unmount detected`, `nfs/handler.go:148`, level info) | verified string; time is illustrative |
| `password-failed.jsonl` | **Substring observed live** (review round 1): `password command failed: exit status 1`, `unable to decrypt configuration and not allowed to ask for password`. The `Failed to load config file: ` prefix, level and source are **reconstructed** | verified strings |
| `auth-expired.jsonl` | **NOT OBSERVED LIVE** | rclone `lib/oauthutil` wording (`couldn't fetch token … maybe token expired? - try refreshing with "rclone config reconnect …"`), golang.org/x/oauth2 `oauth2: cannot fetch token: 400 Bad Request` with Google's documented `invalid_grant` body, Dropbox's documented `expired_access_token` / `invalid_access_token` error tags |
| `rate-limited.jsonl` | **NOT OBSERVED LIVE** | Google's documented reasons `rateLimitExceeded` / `userRateLimitExceeded` in `googleapi: Error 403: …, <reason>` form; Dropbox's `too_many_requests`; an HTTP 429 line |
| `daily-upload-limit.jsonl` | **NOT OBSERVED LIVE** | reasons `uploadLimitExceeded` / `dailyLimitExceeded` (07 D11). The message text before the reason is invented. Note for M-11: rclone users commonly report the 750 GB cap as `Error 403: User rate limit exceeded., userRateLimitExceeded`, which classifies as `rateLimited` (health is `.rateLimited` either way; only the chip differs) |
| `quota.jsonl` | **NOT OBSERVED LIVE** | Google's documented `storageQuotaExceeded` ("The user's Drive storage quota has been exceeded."), Dropbox's `insufficient_space`, generic `quotaExceeded` |
| `network.jsonl` | **NOT OBSERVED LIVE** from rclone | Go `net` error strings (`no such host`, `network is unreachable`, `i/o timeout`, `connection refused`) wrapped in rclone's `vfs cache: failed to upload try #N, will retry in …` line (`writeback/writeback.go`) |

The verified fatal lines for `fuseMissing`, `portInUse`, `mountPointMissing` and `unknownRemote` (06 §5) are
written inline in `ErrorClassifierTests`, not as files: they end the process, so a running mount's tail rarely
sees them (S4's `ExitClassifier` owns them).
