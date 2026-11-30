# Clean-room rules

FlashDrive is an original app. To keep it that way, everyone working on this repository
(people and agents alike) follows these rules. If a change would break one of them, don't
make it.

## Studying other software

1. **Behaviour only.** We may study an installed third-party app only to understand how it
   behaves: what it does, and how it feels to use.
2. **No licence or trial circumvention.** We never bypass, patch or tamper with its
   licensing, trial or activation in any way.
3. **Copy nothing.** We never copy its code, decompiler output, assets, sounds, videos,
   icons, name or branding into this project.
4. **No borrowed credentials.** We never reuse its embedded API keys, OAuth client IDs or
   any other credentials it ships with.
5. **No use of its backend.** We never call its servers or APIs.

## Building FlashDrive

6. **Our own identity.** FlashDrive has its own name, its own bundle identifier, and its
   own credentials, registered by us.
7. **Written from scratch.** All code in this repository is written from scratch. Findings
   go into `docs/research/` in our own words, never as pasted output.

## Raw analysis output

8. **`.re/` stays local.** Raw dumps and decompiler output live only in `.re/`. That
   directory is git-ignored and is never committed, pushed or shared.
