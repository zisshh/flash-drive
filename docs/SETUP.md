# FlashDrive — setting up your Mac by hand

FlashDrive is our own personal-use menu-bar app. It shows cloud storage in Finder by running **rclone**, either on top of the **FUSE-T** runtime (decision: `docs/research/05-mount-options.md` §4) or on its experimental *built-in mode*, which installs nothing (Part 9).

The app exists now. This document is the detailed manual for three things:
- preparing a Mac by hand, with the checks and sources behind each step;
- the FUSE-T route (Part 2), which no person has tried with the app yet;
- the smoke test without the app (Part 6), which proves rclone and FUSE-T work on their own.

The short guide for the built-in mode, the only setup a person has used so far, is in the [README](../README.md) (its **Set up** section). Read that first if you only want FlashDrive running. Everything below is done by you, in Terminal and in your web browser, and every step can be undone (Part 8).

Written 2026-11-27 for macOS 27 on an Apple-silicon (arm64) Mac, and brought up to date with the app on 2026-11-29. Versions at that date: rclone v1.76.0, FUSE-T 1.2.9.

**Where FlashDrive's own setup checklist fits.** The app opens a checklist with five steps: **Install rclone**, **Install FUSE-T**, **Turn on the file system extension**, **Add your storage**, **Mount it**. Parts 1 and 2 of this document do the first three by hand. For step 4 the app needs only the client ID and secret from Part 3 (Step 3.1); it creates its own rclone remote and you sign in inside the app. Steps 3.4, 4.5 and 5.4 make remotes for the smoke test only.
Source: `FlashDriveCore/Sources/FlashDriveCore/Presentation/FirstRunChecklistBuilder.swift` (step titles).

## How to read this guide

- **Tags on every step.**
  - **[ONE-TIME]**: do it once per Mac.
  - **[PER-REMOTE]**: repeat it for each cloud account you add. rclone calls each account a "remote".
  - **[ADMIN]**: macOS will ask for your Mac login password. You need to be an administrator.
- **Placeholders.** Any word in capitals that starts with `YOUR_` is something you must replace with your own value before you press Return. Examples: `YOUR_CLIENT_ID`, `YOUR_SFTP_HOST`. Never paste your real values into this file, a chat, or git.
- **Copying commands.** Every grey box is meant to be copied whole and pasted into **Terminal** (Applications → Utilities → Terminal). Lines starting with `#` are comments; Terminal ignores them.
- **Sources.** Each step ends with **Source:** links to the official documentation it comes from.
  - **UNVERIFIED** means no official page I could read confirms that detail. Treat it as a best guess and check it on screen.
  - **Design** means a FlashDrive decision, not a vendor fact.
- **Your own credentials only.** You create your *own* Google OAuth client and your *own* Dropbox app. Never use a client ID or key taken from another app (`docs/CLEAN-ROOM.md`, rule 4).

## Overview

| Part | What | Tag | Admin password? |
|---|---|---|---|
| 1 | Install rclone (official build) and verify it | ONE-TIME | **Yes** (moving it into `/usr/local/bin`) |
| 2 | Install FUSE-T and switch on its file-system extension | ONE-TIME | **Yes** (installer package) |
| 3 | Google Drive: your own OAuth client, plus an rclone remote | Google project: ONE-TIME. rclone remote: PER-REMOTE | No |
| 4 | Dropbox: your own app, plus an rclone remote | Dropbox app: ONE-TIME. rclone remote: PER-REMOTE | No |
| 5 | SFTP server with key login (optional) | PER-REMOTE | No |
| 6 | Smoke test: mount, read, write, unmount | PER-REMOTE | No |
| 7 | Troubleshooting | n/a | Only for a forced unmount, sometimes |
| 8 | Undo everything | ONE-TIME | **Yes** (removing FUSE-T and rclone) |
| 9 | FlashDrive's built-in mode (no FUSE-T) | ONE-TIME choice in the app | No |

You need about 45 minutes, a Google and/or Dropbox account of your own, and an internet connection.

---

## Part 1 — Install rclone (official precompiled build)

**Why not Homebrew?** rclone's own install page says the Homebrew build "will not support mount any more". FlashDrive needs `rclone mount`, so use the official binary from rclone.org.
Source: https://rclone.org/install/ (section "Installation with brew")

FlashDrive checks this itself. If `rclone version` lists `brew` among its go tags, the checklist says "The Homebrew build of rclone at … can't mount drives" and the app does not use it. It also needs rclone **1.76.0 or newer**; an older copy reads "rclone … is too old. FlashDrive needs 1.76.0 or newer."
Source: `FlashDriveCore/Sources/FlashDriveCore/Environment/RcloneLocator.swift` (`minimumVersion`, the Homebrew check), `RcloneVersionParser.swift` (`isHomebrewBuild`: the `brew` tag), `Presentation/FirstRunChecklistBuilder.swift` (the texts).

### Step 1.1 — Download rclone and its checksum list  [ONE-TIME]

This makes a scratch folder, asks rclone.org for the current version number, and downloads two files: the macOS arm64 zip and the signed `SHA256SUMS` list.

rclone's docs say downloading with `curl` (instead of a browser) avoids the Gatekeeper quarantine prompt.

```sh
mkdir -p ~/rclone-download && cd ~/rclone-download
V=$(curl -fsS https://downloads.rclone.org/version.txt | awk '{print $2}')
echo "Latest rclone is $V"
curl -fO "https://downloads.rclone.org/$V/rclone-$V-osx-arm64.zip"
curl -fO "https://downloads.rclone.org/$V/SHA256SUMS"
```

**Healthy output:** `Latest rclone is v1.76.0` (or newer), followed by two download progress lines.

Notes:
- `version.txt` contains one line, e.g. `rclone v1.76.0`. The `awk` keeps the second word.
- If you close Terminal partway through this part, run `cd ~/rclone-download` and the `V=…` line again before you continue.

Source:
- https://rclone.org/install/ ("Precompiled binary, using curl")
- https://rclone.org/downloads/ (osx-arm64 links)
- https://rclone.org/release_signing/ (`SHA256SUMS` lives in each release directory)

### Step 1.2 — Verify the checksum (required) and the signature (recommended)  [ONE-TIME]

**A. Checksum.** This needs only tools that ship with macOS. It proves the zip matches the published list.

```sh
cd ~/rclone-download
grep " rclone-$V-osx-arm64.zip\$" SHA256SUMS | shasum -a 256 -c -
```

**Healthy output:** `rclone-v1.76.0-osx-arm64.zip: OK`. Anything else, such as `FAILED` or no output, means **stop**: delete the folder and download again.

**B. Signature.** This proves the checksum list itself came from the rclone developers. It needs GnuPG (`gpg`), which macOS does not include. GnuPG's official download page is https://gnupg.org/download/. If you do not have `gpg`, step A alone is still a meaningful check.

```sh
cd ~/rclone-download
# 1. Import rclone's release signing key by its published fingerprint
gpg --keyserver keyserver.ubuntu.com --receive-keys FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA
# 2. Cross-check the fingerprint through DNS. Expect the same 40 characters back.
dig +short key.rclone.org txt
# 3. Check the signature on the checksum list
gpg --verify SHA256SUMS
# 4. Extract the signed list and check the zip against it
gpg --output SHA256SUMS.signed --decrypt SHA256SUMS
shasum -a 256 -c --ignore-missing SHA256SUMS.signed
```

**Healthy output:**
- Step 2 prints `"FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA"`.
- Step 3 prints `Good signature from "…"` (the rclone release key's owner) and `using DSA key FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA`.
- Step 4 prints `rclone-v1.76.0-osx-arm64.zip: OK`.

gpg may also warn that the key "is not certified with a trusted signature". That warning is normal for a key you have just imported. What matters is "Good signature" and the matching fingerprint.

Source:
- https://rclone.org/release_signing/ (key fingerprint, the `dig key.rclone.org txt` cross-check, and the `gpg --verify` / `--decrypt` steps)

Adaptations (UNVERIFIED):
- rclone's page uses Linux's `sha256sum`. macOS's built-in `shasum -a 256 -c` and its `--ignore-missing` flag do the same job. I checked this with `shasum --help` on macOS 27, not against an official web page.
- The "not certified" warning is general gpg behaviour, not stated on rclone's page.

### Step 1.3 — Unzip and move rclone onto your PATH  [ONE-TIME] [ADMIN]

```sh
cd ~/rclone-download
unzip -o "rclone-$V-osx-arm64.zip" && cd "rclone-$V-osx-arm64"
sudo mkdir -p /usr/local/bin
sudo mv rclone /usr/local/bin/
cd ~ && rm -rf ~/rclone-download
```

`sudo` asks for your Mac login password. Nothing appears on screen while you type it; that is normal.

**Why `unzip -o` and not rclone's `unzip -a`.** rclone's install page shows `unzip -a`. The `-a` option only converts the line endings of files the zip marks as text; the Mac needs no conversion, and the rclone program itself is extracted the same way with or without it. `-o` overwrites files left from an earlier try without asking, so the box is safe to paste a second time. It is the form the README uses too.
Source: `man unzip` on macOS 27 ("-a convert text files … converting line endings"; "-o overwrite existing files without prompting"). UNVERIFIED against an official web page.

**Where FlashDrive looks for rclone.** A Mac app does not get your Terminal's `PATH`, so FlashDrive looks in fixed places, in this order:
1. the file you picked yourself: **Choose rclone…** in the checklist's step 1, or **Choose…** next to **rclone** in Settings (**Find automatically** there goes back to the fixed places below);
2. `/usr/local/bin/rclone`;
3. `~/bin/rclone`;
4. `~/.local/bin/rclone`;
5. `/opt/homebrew/bin/rclone` (normally a Homebrew build, which it reports and does not use).

It uses the **first file it finds** and does not go on to the next one. So an old or broken copy in `/usr/local/bin` makes step 1 report "too old" or "won't run", even when a good copy sits in `~/bin`. Replace that copy, or use **Choose rclone…**.

`/usr/local/bin` is the simplest place: Terminal finds it too, so the commands in this guide work as written. If you cannot use `sudo`, `~/bin` also works for the app. Terminal then finds rclone only if `~/bin` is on your `PATH`; otherwise type `~/bin/rclone` wherever this guide says `rclone`.

If you put rclone in place while FlashDrive is open, open the setup checklist from the menu again; it looks again.

Source:
- https://rclone.org/install/ ("Move rclone to your $PATH. You will be prompted for your password.")
- `FlashDriveCore/Sources/FlashDriveCore/Environment/RcloneLocator.swift` (`candidates`: the order; `locate`: "The first candidate that exists … is the one checked; a broken binary is reported rather than silently skipped")
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/StatusText.swift` (**Choose rclone…**), `SettingsPresenter.swift` and `App/Sources/Views/SettingsView.swift` (**Choose…** and **Find automatically** next to **rclone**)

UNVERIFIED: that reopening the checklist makes the app look again. This comes from a review of the app, not from a test.

### Step 1.4 — Clear the quarantine flag, if there is one  [ONE-TIME]

A file downloaded with `curl` normally has no quarantine flag. If you downloaded the zip with a browser instead, macOS blocks it with *"rclone" cannot be opened because the developer cannot be verified.* Check for the flag and clear it:

```sh
xattr -l /usr/local/bin/rclone
xattr -d com.apple.quarantine /usr/local/bin/rclone
```

**Healthy output:**
- The first command prints nothing, or a list that does not contain `com.apple.quarantine`.
- The second command then prints `No such xattr: com.apple.quarantine`. That is fine: it means there was nothing to clear.

Apple's GUI route also works: try to run rclone once, then go to System Settings → Privacy & Security and click **Open Anyway**.

FlashDrive checks for the flag too. If it is set, the checklist's step 1 says "macOS has quarantined rclone at …" and offers the same `xattr -d com.apple.quarantine …` command to copy.
Source: `FlashDriveCore/Sources/FlashDriveCore/Presentation/FirstRunChecklistBuilder.swift` and `StatusText.swift` (`quarantineCommand`).

Source:
- https://rclone.org/install/ ("Precompiled binary, using a web browser": `xattr -d com.apple.quarantine rclone`)
- https://support.apple.com/en-us/102445 ("Open Anyway")

### Step 1.5 — Confirm the version and that `mount` exists  [ONE-TIME]

```sh
which -a rclone
rclone version
rclone mount --help | head -n 3
```

**Healthy output:**
- `which -a rclone` prints exactly one line: `/usr/local/bin/rclone`.
  - If it also lists `/opt/homebrew/bin/rclone`, a Homebrew copy is shadowing the official one in Terminal. Remove it with `brew uninstall rclone`. (FlashDrive itself looks in `/usr/local/bin` first, so it is not affected; see Step 1.3.)
- `rclone version` starts with `rclone v1.76.0` (or newer) and includes `- os/type: darwin` and `- os/arch: arm64`.
- `rclone mount --help` prints a usage line that starts with "Mount the remote as file system on a mountpoint".

Source:
- https://rclone.org/commands/rclone_version/ (the fields `rclone version` prints)
- https://rclone.org/commands/rclone_mount/ (the mount command)

UNVERIFIED:
- The exact wording of the first help line. The point is that the command exists and does not say "not supported".
- That the official macOS build lists `cmount` under `go/tags`.

---

## Part 2 — Install FUSE-T and switch on its file-system extension

FUSE-T lets programs such as rclone show a folder in Finder without a kernel extension. On macOS 26 and later it can use Apple's FSKit. FlashDrive's recommended command uses that backend (`-o backend=fskit`).

You may skip this part. FlashDrive also runs without FUSE-T, on its built-in mode (Part 9). No person has yet used FlashDrive with FUSE-T; the built-in mode is the only route tried so far.

Source:
- https://github.com/macos-fuse-t/fuse-t (README)
- https://github.com/macos-fuse-t/fuse-t/wiki ("Supported mount options": `-backend=[smb|nfs|fskit]`)

### Step 2.1 — Read the licence first  [ONE-TIME]

The FUSE-T binary is **free for non-commercial use**. Commercial use, or bundling it with commercial software, needs a commercial licence from the FUSE-T authors. The libfuse library it includes is LGPL.

Personal use on your own Mac fits the free terms. FlashDrive does **not** bundle FUSE-T; you install it yourself.

Source: https://github.com/macos-fuse-t/fuse-t/blob/main/License.txt

### Step 2.2 — Download the installer and check it  [ONE-TIME]

1. Open https://github.com/macos-fuse-t/fuse-t/releases and download the newest `fuse-t-macos-installer-<version>.pkg`. On 2026-11-27 that was 1.2.9, which lists "Various compatibility issues with macOS 27" as fixed.
2. Check the file against the SHA-256 digest that GitHub shows next to the asset on the release page. For 1.2.9 that digest is `a1b893740ded8ea034f1acc522ded1144f4a567a1f416daef8c1441cf2662f7f`. Then check the package's Apple signature:

```sh
cd ~/Downloads
shasum -a 256 fuse-t-macos-installer-YOUR_FUSE_T_VERSION.pkg
pkgutil --check-signature fuse-t-macos-installer-YOUR_FUSE_T_VERSION.pkg
```

Replace `YOUR_FUSE_T_VERSION` with the version you downloaded, e.g. `1.2.9`.

**Healthy output:**
- `shasum` prints the same 64 characters as the release page.
- `pkgutil` prints `Status: signed by a developer certificate issued by Apple` (or `… for distribution`), followed by a certificate chain that ends in `Apple Root CA`. It may also mention notarization.

Source:
- https://github.com/macos-fuse-t/fuse-t/releases (assets, release notes, digest)
- https://developer.apple.com/documentation/security/resolving-common-notarization-issues (`pkgutil --check-signature /path/to/file.pkg`)

UNVERIFIED: the exact `Status:` wording, and whether this package is notarized.

### Step 2.3 — Install the package  [ONE-TIME] [ADMIN]

Double-click the `.pkg` and follow the installer. It asks for your Mac password because it writes to system folders:

- headers in `/usr/local/include/fuse`
- `libfuse-t.dylib` in `/usr/local/lib`
- servers in `/Library/Application Support/fuse-t`

FUSE-T's own README also offers `brew install macos-fuse-t/homebrew-cask/fuse-t`. That is fine too, but this guide uses the `.pkg`.

Source:
- https://github.com/macos-fuse-t/fuse-t/wiki ("The installation package copies the following files…")
- https://github.com/macos-fuse-t/fuse-t (README)

UNVERIFIED: that the installer prompts for the admin password. That is inferred from the system locations it writes to.

### Step 2.4 — Switch on the FSKit extension  [ONE-TIME] [ADMIN, maybe]

1. Open **`fuse-t.app`** from `/Applications` once and follow its on-screen instructions. FUSE-T's release notes say this is how to enable the FSKit extension.
2. The setting itself lives in **System Settings → General → Login Items & Extensions**. Scroll down to **Extensions** and click the **By Category** tab. In the **File System Extensions** row, click the **ⓘ** button, find the FUSE-T entry, and switch its toggle **on**.

Source:
- https://github.com/macos-fuse-t/fuse-t/releases (1.1.0 notes: "Run fuse-t.app from /Applications and follow instructions to manually enable the FSKit extension")
- https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system ("By Category" → File System Extensions → ⓘ → toggle)
- https://support.apple.com/guide/mac-help/change-login-items-extensions-settings-mtusr003/mac (where the Login Items & Extensions pane is)

UNVERIFIED:
- The exact name the FUSE-T entry shows in that list.
- Whether macOS asks for an admin password at the toggle.

### Step 2.5 — Confirm FUSE-T is installed and its extension is active  [ONE-TIME]

```sh
ls "/Library/Application Support/fuse-t"
ls -l /usr/local/lib/libfuse-t.dylib
pluginkit -m -v -p com.apple.fskit.fsmodule
```

**Healthy output:**
- The first two commands list files, with no "No such file or directory".
- `pluginkit` lists the file-system modules macOS knows about. Apple's own (msdos, exfat and others) appear, plus one FUSE-T line. A `+` at the start of a line means the module is enabled; `-` means it is disabled.

The real test is the mount in Part 6.

Source:
- https://github.com/macos-fuse-t/fuse-t/wiki (installed paths)
- https://developer.apple.com/documentation/fskit (FSKit modules; the extension point is `com.apple.fskit.fsmodule`, see `docs/research/03-fskit-platform.md`)

UNVERIFIED:
- The meaning of `+` and `-` in `pluginkit` output comes from `man pluginkit` on macOS, not an official web page.
- The bundle ID of FUSE-T's module.

**Fallback without FSKit:** FUSE-T's default backend is NFS, which needs no extension toggle. If FSKit gives you trouble, use `-o backend=nfs` in Part 6 instead. On NFS, macOS may ask you to allow **Network Volumes** for Terminal (System Settings → Privacy & Security → Files and Folders).

FlashDrive has the same fallback. If its setup checklist cannot confirm the FSKit extension, step 3 offers **Use FUSE-T's NFS mode instead**; it is also in FlashDrive's Settings. macOS may then ask you to allow **Network Volumes** for FlashDrive. Design: `docs/design/01-architecture.md` §4.2 (route c1n).
Source: https://github.com/macos-fuse-t/fuse-t/wiki ("The default is NFS") and https://github.com/macos-fuse-t/fuse-t (README, "Possible Issues")

---

## Part 3 — Google Drive: your own OAuth client, then an rclone remote

**Why your own client?** rclone's shared Google client ID "is being retired and will stop working during 2026… creating one is now required rather than merely recommended."
Source: https://rclone.org/drive/#making-your-own-client-id

### How this differs from rclone's own instructions

rclone's Drive page has you create an **External** consent screen. You then either keep it in **Testing**, where grants expire after a week, or **publish** it unverified and click through a "very scary" warning screen.

Google now offers **Personal mode**, which suits a single-person app better. It:
- works only for the Google account that creates it
- needs no verification
- has no user cap and no 7-day token expiry for test users
- shows no unverified-app screen

The catch: Personal mode is a **one-time choice** for that project. It cannot later be switched to External or Internal. Any other Google account that tries to sign in gets a `client_user_mismatch` error.

**Checked against Google's own help pages on 2026-11-29** (fetched as public pages, without signing in and without opening the console):
- Confirmed by https://support.google.com/cloud/answer/15549945 ("Manage App Audience"): Personal mode apps "do not require" verification; they "limit authorization requests exclusively to the single Google Account that created the application"; they "are not subject to the OAuth user cap or 7-day test user token expiration"; they "do not display the unverified app screen"; a project set to Personal "cannot be changed to External or Internal"; any other account gets a `client_user_mismatch` error.
- Confirmed by https://support.google.com/cloud/answer/15544987 ("Get started with the Google Auth Platform"): "Personal mode is a one-time selection when configuring a new application", and the steps of Step 3.1 below.
- Still UNVERIFIED: that the console screens look and are labelled as those help pages describe; no one has created a Personal-mode client for FlashDrive yet. Whether a Personal-mode project needs the Data Access step in Step 3.2.

This guide uses Personal mode, as `docs/research/04-cloud-apis.md` §1.2 and §7.1 recommend. Everything rclone needs (a Desktop-app client ID and secret, with the Drive API enabled) is the same either way.

**If your project is already External and in Testing,** two things apply. No one has used this route with FlashDrive yet.
- Only accounts listed as **test users** can sign in, up to 100 of them. Add your own Google account under Google Auth Platform → **Audience**, with the button **+ Add users** (as rclone's page names it). Without it, Google blocks the sign-in (UNVERIFIED: which of the messages in "If signing in fails" below FlashDrive then shows).
- Google ends the sign-in every 7 days: an External app in Testing "is issued a refresh token expiring in 7 days". To fix it, go to Google Auth Platform → **Audience** → **Publish app**. rclone's page says that Google first wants a home page address and a privacy-policy address of your own (under **Branding**). Without them the app stays in Testing, and you sign in again each week. A published app stays "unverified": you see a warning screen at sign-in, and it allows up to 100 users. That is fine for personal use. Personal mode remains the simpler choice for a new project.

Source:
- https://rclone.org/drive/#making-your-own-client-id ("Testing … grants will expire after a week"; publishing unverified; "+ Add users"; "Google now requires a homepage URL and a privacy policy URL before publishing, even for a personal single-user app"). Checked 2026-11-30.
- https://support.google.com/cloud/answer/15549945 (Testing apps "are limited to up to 100 test users listed in the OAuth consent screen"; the **Publish app** button). Checked 2026-11-29.
- https://developers.google.com/identity/protocols/oauth2 (section on refresh token expiration: the 7-day rule for External apps in Testing). Checked 2026-11-29.

The section names Google Auth Platform, **Audience**, **Branding**, **Clients** and **Data Access** appear on those help pages (checked 2026-11-29). The label **+ Add users** and the fields wanted before publishing ("Application home page" and "Application privacy policy link" under **Branding**, then "Authorized domains") are as rclone's page gives them (checked 2026-11-30); the console itself was not opened.

Source:
- https://rclone.org/drive/#making-your-own-client-id
- https://support.google.com/cloud/answer/15549945 (user types and Personal mode)
- https://support.google.com/cloud/answer/15544987 ("Quick setup for personal use (Personal mode)")

### The scope choice, and what it means

rclone asks for one Drive "scope". The scope is fixed into the token rclone receives. To change it later, edit the remote and sign in again (`rclone config reconnect`, Part 7).

| Scope | What FlashDrive would show in Finder | Consequence |
|---|---|---|
| `drive` (**recommended**) | Your whole My Drive | Full read and write. Choose this if you want your existing files in Finder. |
| `drive.file` | Only files and folders that rclone itself created | Privacy first, but anything you uploaded through the web or other apps is **invisible**. "File authorization is revoked when the user deauthorizes the app." |
| `drive.readonly` | Everything, but read-only | Copying files in (Part 6) will fail. |

Google classes `drive` as a *restricted* scope. That matters only for public apps that need verification; Personal mode skips verification.

**FlashDrive itself always asks for `drive`.** The app has no scope choice; the table applies to a remote you make by hand for the smoke test.
Source: `FlashDriveCore/Sources/FlashDriveCore/Remotes/RcloneConfigCommands.swift` (`scope=drive` for every Google Drive remote).

Source:
- https://rclone.org/drive/#scopes
- https://developers.google.com/workspace/drive/api/guides/api-specific-auth (scope classes)
- https://support.google.com/cloud/answer/15549945 (Personal mode needs no verification)

### Step 3.1 — Create a Personal-mode project and Desktop client  [ONE-TIME]

1. In your browser, sign in to Google with **the same account whose Drive you want to mount**. Personal mode works only for its creator. (rclone's page says any account will do; that is true for External apps, not Personal mode.)
2. Open the Personal mode onboarding page: https://console.cloud.google.com/auth/overview/personal
3. Let it create a new Personal-mode project (default name `personal-mode-app`), or choose **Create a new project**.
4. For **Application type**, choose **Desktop app**. Desktop clients use a loopback redirect, which rclone needs (Step 3.3).
5. Leave **Use this client for an AI-powered agent** unticked. Accept the Terms of Service and click **Continue**.
6. In the **OAuth client created** dialog, copy the **Client ID** and **Client secret** into a password manager, or click **Download JSON**. Google shows the full secret only once.

These steps, the default name `personal-mode-app`, the **Use this client for an AI-powered agent** box and the "shown only once" rule for the secret were checked against Google's page on 2026-11-29. The screens themselves were not opened.

Source:
- https://support.google.com/cloud/answer/15544987 ("Create a Personal mode application and OAuth client", steps 1–7)
- https://developers.google.com/identity/protocols/oauth2/native-app (Desktop apps use a loopback address on any port)

### Step 3.2 — Enable the Google Drive API for that project  [ONE-TIME]

1. In the Cloud console, make sure your Personal-mode project is selected at the top.
2. Go to **APIs & Services → Library**, search for **Google Drive API**, and click **Enable**.

Source:
- https://rclone.org/drive/#making-your-own-client-id (step 3: "search for 'Drive', and enable the 'Google Drive API'")
- https://developers.google.com/workspace/guides/enable-apis
- https://support.google.com/cloud/answer/15544987 (APIs may need enabling by hand after onboarding: the page says so when the warning "Some requested APIs could not be auto-enabled" appears; checked 2026-11-29).

**If Step 3.4 later shows a scope or consent error:** open **Google Auth Platform → Data Access**, add `https://www.googleapis.com/auth/drive`, save, and run Step 3.4 again. This is rclone's step 6 for External apps. UNVERIFIED: whether a Personal-mode project needs this at all.
Source: https://rclone.org/drive/#making-your-own-client-id (step 6)

**Workspace (work or school) accounts:** an administrator may need to allow Drive access for the app. Google's page says that even in Personal mode, restricted Workspace scopes "might still require configuration by your organization's administrators" (checked 2026-11-29).
Source: https://support.google.com/cloud/answer/15549945

**If Personal mode is unavailable to you:** follow rclone's External-app steps instead. Then choose between **Testing**, where you must reconnect every 7 days, and **publishing unverified**, where you click through a warning screen once.
Source: https://rclone.org/drive/#making-your-own-client-id (steps 5–10)

### Step 3.3 — Know what the browser sign-in will do  [ONE-TIME]

During setup, rclone runs a tiny web server on **`http://127.0.0.1:53682/`**, but only until your browser hands back the sign-in code. Your browser opens Google's consent page. When you approve, Google redirects back to that local address.

If a firewall prompt appears, allow it for the moment.

Source:
- https://rclone.org/drive/ ("rclone runs a webserver on your local machine … on http://127.0.0.1:53682/")
- https://github.com/rclone/rclone/blob/master/lib/oauthutil/oauthutil.go (`RedirectURL = "http://127.0.0.1:53682/"`)
- https://github.com/rclone/rclone/blob/master/backend/drive/drive.go (Drive uses `oauthutil.RedirectURL`)

### Step 3.4 — Create the rclone remote  [PER-REMOTE]

**Option A: interactive (recommended).** Your secret is not saved in shell history.

```sh
rclone config
```

Answer the prompts like this:

| Prompt | Answer |
|---|---|
| `n/s/q>` | `n` (new remote) |
| `name>` | `gdrive` (any short name; this guide uses `gdrive`) |
| `Storage>` | `drive` |
| `client_id>` | `YOUR_CLIENT_ID` (paste from Step 3.1; it ends in `.apps.googleusercontent.com`) |
| `client_secret>` | `YOUR_CLIENT_SECRET` |
| `scope>` | `1` for `drive` (or your choice from the table above) |
| `service_account_file>` | press Return (leave blank) |
| `Edit advanced config?` | `n` |
| `Use web browser to automatically authenticate…?` | `y` |
| (browser) | Sign in with the **same** Google account and click **Allow** |
| `Configure this as a Shared Drive (Team Drive)?` | `n` |
| `Keep this "gdrive" remote?` | `y` |
| `e/n/d/r/c/s/q>` | `q` (quit) |

**Option B: one command.** The secret ends up in your shell history.

```sh
rclone config create gdrive drive client_id YOUR_CLIENT_ID client_secret YOUR_CLIENT_SECRET scope drive
```

Your browser opens for the sign-in, as in Option A. For any question you did not answer on the command line, rclone takes the default.

**Check it works:**

```sh
rclone lsd gdrive:
rclone about gdrive:
```

**Healthy output:**
- `lsd` lists your top-level Drive folders.
- `about` prints `Total:`, `Used:` and `Free:` figures.

Source:
- https://rclone.org/drive/ (example `rclone config` session, prompts and answers)
- https://rclone.org/commands/rclone_config_create/ (`rclone config create name type [key value]*`, defaults taken for unanswered questions)

UNVERIFIED: the exact menu letters, such as `n/s/q>`, change with rclone's version. Read the prompt text.

### Step 3.5 — Where your tokens now live, and how to protect them (recommended)  [ONE-TIME]

**What FlashDrive does for you, and what is left to you.** FlashDrive keeps its own rclone settings and does not use `~/.config/rclone/rclone.conf`; every rclone command it runs names its own file with `--config`:
- Each storage you add in the app gets its own settings file, `~/Library/Application Support/com.example.flashdrive/remotes/<id>.conf`. FlashDrive encrypts it with rclone's config encryption *before* it writes any sign-in detail into it.
- The password for those files is 32 random bytes, made by the app the first time it needs one. It is kept only in your **login Keychain**, as a password item named `com.example.flashdrive.rclone-config` (account `default`). It does not sync through iCloud.
- When FlashDrive starts rclone, it passes `--password-command` with FlashDrive's own program and the argument `--rclone-config-password`, plus `--ask-password=false`. rclone runs that, and FlashDrive prints the password from the Keychain to rclone and to nothing else.

So, for FlashDrive, you **no longer** make a Keychain item, set `RCLONE_PASSWORD_COMMAND`, edit `~/.zprofile`, or run `rclone config encryption set`. What is still yours to do:
- When macOS asks whether FlashDrive may use that Keychain item, allow it (**Always Allow** saves you the question next time). If you refuse, FlashDrive says "FlashDrive can't unlock its saved sign-ins. Allow access when macOS asks, then try again."
- Do not delete that Keychain item while you still use FlashDrive. Without it, every saved sign-in is lost: rclone has no way to recover an encrypted file without its password.
- The rest of this step is about the **smoke-test** remotes of Steps 3.4, 4.5 and 5.4 only. They live in rclone's own file, in plain text. Because Step 6.5 deletes them after the test, encrypting that file is optional.

Source:
- `FlashDriveCore/Sources/FlashDriveCore/Support/AppPaths.swift` (`remotes/<id>.conf` under Application Support)
- `FlashDriveCore/Sources/FlashDriveCore/Credentials/ConfigPasswordProvider.swift` (32 random bytes, service `com.example.flashdrive.rclone-config`, account `default`, created only if missing; "Losing it loses every saved sign-in")
- `FlashDriveCore/Sources/FlashDriveCore/Credentials/KeychainSecretStore.swift` (login Keychain, generic password, not synchronizable)
- `FlashDriveCore/Sources/FlashDriveCore/Credentials/PasswordHelper.swift` (the helper prints only the password)
- `FlashDriveCore/Sources/FlashDriveCore/Remotes/RemoteStore.swift` (`encryption set` first, then `config create`)
- `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/*.golden.txt` (`--password-command`, `--ask-password=false` on every route)
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/AddRemoteFlow.swift` (the message)

UNVERIFIED: the exact wording of macOS's Keychain prompt, and when it appears (the code marks this as a manual check, M-8).

**The smoke-test remotes.** rclone saves the client ID, client secret and the Google refresh token in **`~/.config/rclone/rclone.conf`**, in plain text unless you encrypt it. Show the path with:

```sh
rclone config file
```

To encrypt the file with a password kept in your macOS Keychain, use rclone's Mac "cheatsheet":

```sh
security add-generic-password -a rclone -s config -w "$(openssl rand -base64 40)"
echo 'export RCLONE_PASSWORD_COMMAND="/usr/bin/security find-generic-password -a rclone -s config -w"' >> ~/.zprofile
export RCLONE_PASSWORD_COMMAND="/usr/bin/security find-generic-password -a rclone -s config -w"
rclone config encryption set
```

When `rclone config encryption set` asks for a password, copy it from the Keychain first:

```sh
security find-generic-password -a rclone -s config -w | pbcopy
```

Then paste it at the prompt.

This Keychain item (`-a rclone -s config`) is rclone's, not FlashDrive's. FlashDrive neither makes nor reads it.

Source:
- https://rclone.org/docs/#config-string (default config location `~/.config/rclone/rclone.conf`)
- https://rclone.org/docs/#configuration-encryption-cheatsheet (the Mac commands)
- https://rclone.org/commands/rclone_config_encryption/ (`set`, `remove`, `check`)
- https://rclone.org/commands/rclone_config_file/

UNVERIFIED: whether `config encryption set` reads the password from `RCLONE_PASSWORD_COMMAND` or always prompts. The `pbcopy` line covers both cases.

### If signing in fails (in FlashDrive or in rclone)

When you add a Google Drive in FlashDrive, the sign-in runs in your browser, as in Step 3.3. If it fails, the app shows one fixed sentence. What each one means, and what to do:

| FlashDrive says | Likely cause | What to do |
|---|---|---|
| "The sign-in was turned down. Check the ID and secret, and that your account may use this app." | Google refused the client or the consent: a wrong client ID or secret, a different Google account from the one that made a Personal-mode project (`client_user_mismatch`), an External app in Testing without you as a test user, or the Drive scope not allowed. | Copy the ID and secret again from Step 3.1. Sign in with the account that created the project. For an External app in Testing, add yourself as a test user (Part 3). If it still fails, add the Drive scope under **Data Access** (Step 3.2) and try again. |
| "Another sign-in is still open" | rclone's sign-in uses one fixed port (53682). Another sign-in holds it: another FlashDrive sign-in, or an `rclone config` running in Terminal for the smoke test. | Finish or close the other sign-in (press Control-C in that Terminal window), wait a minute, and try again. |
| "Sign-in timed out" | The browser did not hand back the sign-in within 5 minutes. | Try again and finish in the browser sooner. If a firewall prompt appeared, allow it (Step 3.3). |
| "Some of the details weren't accepted. Check the name, ID and secret, then try again." | rclone did not accept what was typed. | Check the name, ID and secret for stray spaces. |
| "FlashDrive can't unlock its saved sign-ins. Allow access when macOS asks, then try again." | The Keychain did not give FlashDrive its password (Step 3.5). | Try again, and allow access when macOS asks. |
| "Sign-in stopped before the storage was saved. Try again." or "rclone stopped before the storage was saved. Try again." | The sign-in ended without a result. | Try again. If it repeats, check rclone in the checklist's step 1. |

Google may also show its error in the browser and never send you back. FlashDrive then waits, and after 5 minutes says "Sign-in timed out" (UNVERIFIED: which errors Google shows only in the browser).

**A drive that worked stops after about 7 days.** The drive's row then says "Your sign-in for … has expired." with a **Sign in again** button. Your project is an External app in **Testing**, not Personal mode: Google gives such apps a refresh token that runs out after 7 days.
1. Click **Sign in again**. That buys another 7 days.
2. To stop it for good, publish the app: Google Auth Platform → **Audience** → **Publish app** (Part 3). Publishing keeps the same client ID and secret, so **Sign in again** once more is enough.
3. A new Personal-mode project has a new client ID. FlashDrive 0.1 cannot change the client ID of a storage it already has, so you would add the drive again in FlashDrive, under another name.

The same 7-day expiry hits the smoke-test remote. There, `rclone config reconnect gdrive:` signs in again (Step 7.3).

Source:
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/AddRemoteFlow.swift` (`message(for:)` and `genericFailureMessage`: the fixed sentences)
- `FlashDriveCore/Sources/FlashDriveCore/Remotes/AuthOutputParser.swift` (what counts as turned down: `invalid_client`, `unauthorized_client`, `access_denied`, `invalid_grant`, `invalid_scope`, `redirect_uri_mismatch`; "address already in use" counts as another sign-in)
- `FlashDriveCore/Sources/FlashDriveCore/Remotes/RemoteStore.swift` (one sign-in at a time on port 53682; the 300-second sign-in limit)
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/StatusText.swift` ("Your sign-in for … has expired.", **Sign in again**) and `Mount/ExitClassifier.swift` (`invalid_grant` and "token expired" in rclone's log mark an expired sign-in)
- https://support.google.com/cloud/answer/15549945 (`client_user_mismatch`; test users) and https://developers.google.com/identity/protocols/oauth2 (the 7-day refresh token), both checked 2026-11-29

UNVERIFIED:
- Nobody has yet hit these failures with a real Google project; the causes in the table come from the code and Google's pages, not from a test.
- That **Sign in again** keeps working for an app in Testing week after week.
- That a storage added again under another name is the only way to change its client ID. No button removes a storage in version 0.1; see the README's **Remove** section.

---

## Part 4 — Dropbox: your own app, then an rclone remote

rclone's Dropbox page explains that by default you share rclone's App ID with every other rclone user. You will make your own instead.
Source: https://rclone.org/dropbox/#get-your-own-dropbox-app-id

### Step 4.1 — Create the Dropbox app  [ONE-TIME]

1. Sign in to your own Dropbox account and open the App Console: https://www.dropbox.com/developers/apps/create
2. **Choose an API:** **Dropbox API** (scoped access).
3. **Choose the type of access:**
   - **App folder**: least privilege. FlashDrive would see only `/Apps/<your app name>/`.
   - **Full Dropbox**: your whole account. Needed for Team Folders.

   Treat this choice as permanent. UNVERIFIED whether it can be changed later.
4. **Name your app.** Names are global across all of Dropbox, so pick something unique and original, e.g. `FlashDrive-YOUR_INITIALS-1`. Do not use "rclone" or another product's name.
5. Click **Create app**.

Source:
- https://rclone.org/dropbox/#get-your-own-dropbox-app-id (steps 1–5)
- https://www.dropbox.com/developers/reference/developer-guide (App folder vs Full Dropbox; development status)

### Step 4.2 — Set permissions  [ONE-TIME]

On the app's **Permissions** tab, tick at least these:
- `account_info.read`
- `files.metadata.write`
- `files.content.write`
- `files.content.read`
- `sharing.write`

`files.metadata.read` and `sharing.read` get ticked automatically. Click **Submit**.

These are exactly the scopes rclone asks for when you sign in.

Source:
- https://rclone.org/dropbox/#get-your-own-dropbox-app-id (step 6)
- https://github.com/rclone/rclone/blob/master/backend/dropbox/dropbox.go (the `Scopes` list)

UNVERIFIED: whether sign-in fails, or just loses features, if one of these is missing. Tick them all.

### Step 4.3 — Register rclone's redirect URI  [ONE-TIME]

On the app's **Settings** tab, under **OAuth 2 → Redirect URIs**, type exactly this and click **Add**:

```
http://localhost:53682/
```

It must match character for character: `localhost` (not `127.0.0.1`), port `53682`, and the trailing `/`. That is the address rclone's Dropbox sign-in sends. Dropbox requires an exact match against a registered URI, "even 'localhost' must be listed".

How this relates to `docs/research/04-cloud-apis.md` §7.2:
- 04 suggests `http://127.0.0.1:53682/dropbox` and **Allow public clients** (PKCE). Those are for a *future* FlashDrive-native Dropbox client, not for rclone.
- rclone uses the app key **and secret**, so for this guide you need neither. Registering both URIs does no harm.

Source:
- https://rclone.org/dropbox/#get-your-own-dropbox-app-id (step 7: "Fill OAuth2 - Redirect URIs as http://localhost:53682/")
- https://github.com/rclone/rclone/blob/master/lib/oauthutil/oauthutil.go (`RedirectLocalhostURL = "http://localhost:" + bindPort + "/"`, with `bindPort = "53682"`)
- https://github.com/rclone/rclone/blob/master/backend/dropbox/dropbox.go (`RedirectURL: oauthutil.RedirectLocalhostURL`)
- https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization (exact-match rule)

### Step 4.4 — Copy the App key and App secret  [ONE-TIME]

On the **Settings** tab, copy the **App key** and the **App secret** (click *Show*) into your password manager. In rclone:
- App key = `client_id`
- App secret = `client_secret`

Leave the app in **Development** status. It already works for your own account.

Source:
- https://rclone.org/dropbox/#get-your-own-dropbox-app-id (step 8)
- https://www.dropbox.com/developers/reference/developer-guide (development status)

### Step 4.5 — Create the rclone remote  [PER-REMOTE]

**Option A: interactive (recommended).**

```sh
rclone config
```

| Prompt | Answer |
|---|---|
| `n/s/q>` | `n` |
| `name>` | `dropbox` |
| `Storage>` | `dropbox` |
| `client_id>` | `YOUR_DROPBOX_APP_KEY` |
| `client_secret>` | `YOUR_DROPBOX_APP_SECRET` |
| `Edit advanced config?` | `n` |
| `Use web browser to automatically authenticate…?` | `y` |
| (browser) | Sign in to Dropbox and click **Allow** |
| `Keep this "dropbox" remote?` | `y` |
| `e/n/d/r/c/s/q>` | `q` |

**Option B: one command.** The secret ends up in your shell history.

```sh
rclone config create dropbox dropbox client_id YOUR_DROPBOX_APP_KEY client_secret YOUR_DROPBOX_APP_SECRET
```

**Check it works:**

```sh
rclone lsd dropbox:
rclone about dropbox:
```

**Healthy output:** your Dropbox folders (with App folder access, an empty list at first is normal), then `Total:`, `Used:` and `Free:` figures.

During sign-in, rclone listens on `http://127.0.0.1:53682/` (the same port as Google). Dropbox sends your browser back to the `localhost` address you registered in Step 4.3.

Source:
- https://rclone.org/dropbox/ (configuration walkthrough; "This is on http://127.0.0.1:53682/")
- https://rclone.org/commands/rclone_config_create/

UNVERIFIED: the exact prompt order in today's version. Read each prompt.

---

## Part 5 — Optional: an SFTP server with key login

Skip this part if you have no SFTP server. You need its address, your username on it, and a way to add a key to it.

### Step 5.1 — Make a key just for FlashDrive  [PER-REMOTE]

rclone's `key_file` option accepts only **unencrypted** OpenSSH keys, or old-style PEM-encrypted keys. A passphrase-protected modern key works only through `ssh-agent`, and rclone notes that ssh-agent has problems on macOS.

So the simple route is a dedicated key, without a passphrase, used for this one server only, readable only by you:

```sh
ssh-keygen -t ed25519 -N "" -C "flashdrive-sftp" -f ~/.ssh/flashdrive_sftp_ed25519
chmod 600 ~/.ssh/flashdrive_sftp_ed25519
```

The trade-off: anyone who can read that file can log in to that server. Use the server's own controls (a restricted account, or a chroot) if that matters to you.

Source:
- https://rclone.org/sftp/#ssh-authentication ("Only unencrypted OpenSSH or PEM encrypted files are supported"; "Using an ssh-agent is the only way to load encrypted OpenSSH keys at the moment")
- https://rclone.org/sftp/#ssh-agent-on-macos
- https://man.openbsd.org/ssh-keygen (`-t ed25519`, `-N`, `-C`, `-f`)

### Step 5.2 — Put the public key on the server  [PER-REMOTE]

Add the contents of `~/.ssh/flashdrive_sftp_ed25519.pub` as one new line in `~/.ssh/authorized_keys` of `YOUR_SFTP_USER` on the server. macOS ships a helper that does this over a password login:

```sh
ssh-copy-id -i ~/.ssh/flashdrive_sftp_ed25519.pub -p YOUR_SFTP_PORT YOUR_SFTP_USER@YOUR_SFTP_HOST
```

Use `22` for `YOUR_SFTP_PORT` unless your server uses another port.

Source:
- https://man.openbsd.org/sshd.8 (section "AUTHORIZED_KEYS FILE FORMAT")

UNVERIFIED: `ssh-copy-id` is present on macOS 27 (`/usr/bin/ssh-copy-id`), but I found no official OpenSSH web manual page for it. If it is missing, paste the `.pub` line into the server's `authorized_keys` by hand.

### Step 5.3 — Check the server's identity, then log in once  [PER-REMOTE]

Ask the server's owner for its **host key fingerprint** through a channel other than this connection. Then log in once by hand. When ssh shows `ED25519 key fingerprint is SHA256:…`, compare it, and type `yes` only if it matches. That saves the host key in `~/.ssh/known_hosts`, which rclone will check.

```sh
ssh -i ~/.ssh/flashdrive_sftp_ed25519 -p YOUR_SFTP_PORT YOUR_SFTP_USER@YOUR_SFTP_HOST exit
```

**Healthy output:** after the first-time fingerprint question, no password prompt at all. That proves the key works.

Source:
- https://man.openbsd.org/ssh-keyscan
- https://www.rfc-editor.org/rfc/rfc4251 (§4.1: verify host keys out of band)
- https://rclone.org/sftp/#using-the-openssh-known-hosts-file

### Step 5.4 — Create the rclone remote  [PER-REMOTE]

```sh
rclone config create mysftp sftp host YOUR_SFTP_HOST user YOUR_SFTP_USER port YOUR_SFTP_PORT key_file ~/.ssh/flashdrive_sftp_ed25519 known_hosts_file ~/.ssh/known_hosts
rclone lsd mysftp:YOUR_SFTP_PATH
```

`YOUR_SFTP_PATH` is the folder on the server you want, e.g. `/home/YOUR_SFTP_USER/files`. Leave it empty to list your home folder.

**Healthy output:** a folder listing, and no warning about host keys.

Source:
- https://rclone.org/sftp/ (options `host`, `user`, `port`, `key_file`, `known_hosts_file`)
- https://rclone.org/commands/rclone_config_create/

---

## Part 6 — Smoke test: mount one remote and use it in Finder

Do this once for each remote, to prove that rclone, FUSE-T and your sign-in work on their own, without the app. It is optional: if FlashDrive already mounts your drive, you do not need it. It tests the FUSE-T route only; the built-in mode (Part 9) needs no FUSE-T and is not tested here. The examples use `gdrive`; swap in `dropbox` or `mysftp:YOUR_SFTP_PATH` as needed.

**This test remote is for the smoke test only.** FlashDrive does not use it. FlashDrive creates its own encrypted remote, and you sign in again inside the app. When the test passes, delete the test remote as described at the end of Step 6.5.

**Quit FlashDrive before you start** (its menu → **Quit**), if it is running. Some commands in Parts 6 to 8 reach every rclone and every mount on the Mac, FlashDrive's included: `pkill … rclone` would stop FlashDrive's rclone too, and `mount | grep FlashDrive` also lists FlashDrive's own drives in `~/FlashDrive`.
Source: `FlashDriveCore/Sources/FlashDriveCore/Interfaces/Settings.swift` (`defaultMountRoot`: `~/FlashDrive`).

### Step 6.1 — Make an empty mount folder  [PER-REMOTE]

```sh
mkdir -p ~/FlashDrive/gdrive
ls -A ~/FlashDrive/gdrive
```

**Healthy output:** `ls -A` prints nothing. rclone wants "an empty existing directory".

Source: https://rclone.org/commands/rclone_mount/ ("where /path/to/local/mount is an empty existing directory")

### Step 6.2 — Mount with the recommended flags  [PER-REMOTE]

Run this in its own Terminal window and leave the window open. rclone runs in the foreground and shows its log there.

```sh
rclone mount gdrive: ~/FlashDrive/gdrive \
  -o backend=fskit \
  --vfs-cache-mode full \
  --vfs-cache-max-size 2G \
  --vfs-cache-min-free-space 5G \
  --vfs-cache-max-age 15m \
  --vfs-read-ahead 64M \
  --exclude "._*" \
  --exclude ".DS_Store" \
  --volname "Google Drive" \
  -v
```

These are the values FlashDrive passes on its FUSE-T route with the default settings (`docs/design/01-architecture.md` §4.2). FlashDrive adds a few more, such as Drive's change polling, which the smoke test does not need. The built-in mode uses different, fixed read values. Both are listed under "The flags FlashDrive itself passes" below.

What each flag does:

| Flag | Meaning |
|---|---|
| `-o backend=fskit` | Passed to FUSE-T: use its FSKit backend. Use `-o backend=nfs` as the fallback from Step 2.5. |
| `--vfs-cache-mode full` | Reads are fetched in byte ranges and cached sparsely on disk. Writes go to the cache first, then upload. Needed for apps that seek or write. On FUSE-T's FSKit backend it is required: that backend opens every file for reading and writing, which the `off` mode refuses. |
| `--vfs-cache-max-size 2G` | Cap on the local cache: at most 2 GB, the app's default (owner requirement R4 in `docs/REQUIREMENTS.md`). The cache can briefly exceed it, because open files cannot be evicted. |
| `--vfs-cache-min-free-space 5G` | rclone evicts cached files when your disk's free space drops below this, so at least 5 GB stays free (R4). Like the size cap, it is checked periodically, not instantly. |
| `--vfs-cache-max-age 15m` | Cached pieces are removed about 15 minutes after their last use, so the space comes back soon after you close a file (R4). rclone's own default is 1 hour. FlashDrive's built-in mode uses a fixed `30s` instead. |
| `--vfs-read-ahead 64M` | Read-ahead for smoother streaming of big files. FlashDrive's built-in mode uses a fixed `2M` instead. |
| `--exclude "._*"` / `--exclude ".DS_Store"` | Keep Finder's hidden sidecar files out of the cloud. `--noappledouble` alone has let `._` files through (see 7.5). |
| `--volname "Google Drive"` | Name shown for the volume. FUSE-T may still show the server as "localhost" in Finder. |
| `-v` | Log at INFO level, so you can watch uploads. |

The smoke test's cache lives in `~/Library/Caches/rclone`, rclone's default, because this command gives no `--cache-dir`.

FlashDrive's cache is somewhere else: `~/Library/Application Support/com.example.flashdrive/vfs-cache`. It is kept in Application Support, not in Caches, because it holds files that have not uploaded yet. So the two never share a cache, and deleting `~/Library/Caches/rclone` (Step 8.3) does not touch FlashDrive's.
Source: `FlashDriveCore/Sources/FlashDriveCore/Support/AppPaths.swift` ("The VFS cache lives in Application Support, not ~/Library/Caches, because it holds not-yet-uploaded writes"; `cacheDir` = `vfs-cache`).

Source:
- https://rclone.org/commands/rclone_mount/ (`--vfs-cache-mode full`, `--vfs-cache-max-size`, `--vfs-cache-min-free-space`, `--vfs-cache-max-age` ("evict files from the cache after the set time since last access"), `--vfs-read-ahead`, `--volname`, `-o`; foreground by default; in `off` mode "Files can't be opened for both read AND write")
- https://rclone.org/filtering/ (`--exclude`)
- `docs/research/06-rclone-probe.md` §6 item 8 (`._` files reached the backend despite `--noappledouble`)
- https://rclone.org/docs/#cache-dir-string (`$HOME/Library/Caches/rclone` on macOS)
- https://github.com/macos-fuse-t/fuse-t/wiki (`-backend=`, `volname`, "localhost" naming)
- `docs/research/05-mount-options.md` §4 (Design: the command line FlashDrive will use)

**Healthy output:**
- In the mount window, rclone stays running and does not exit with an error.
- In a **second** Terminal window:

```sh
mount | grep FlashDrive
ls ~/FlashDrive/gdrive | head
df -h ~/FlashDrive/gdrive
```

- `mount` prints one line for `~/FlashDrive/gdrive`.
- `ls` shows your Drive's top-level items.
- `df` reports a size taken from your Drive quota.
- In Finder (Go → Home → FlashDrive → gdrive), the same files appear with their real sizes.

UNVERIFIED:
- The exact log lines rclone prints on a healthy start.
- The file-system type `mount` reports for an FSKit-backed FUSE-T volume.

#### The flags FlashDrive itself passes

FlashDrive builds rclone's command line itself; it never goes through a shell. The values below are copied from the app's test fixtures, which pin the exact command for each route with the default settings (`FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/`). Which route the app takes:
- **FUSE-T, FSKit** (route c1, file `c1.golden.txt`; Google Drive: `c1-drive.golden.txt`): FUSE-T is installed. This is the default when it is.
- **FUSE-T, NFS** (route c1n, `c1n.golden.txt`): FUSE-T is installed and **Use FUSE-T's NFS mode** is on.
- **Built-in mode** (route a, `a.golden.txt`): no FUSE runtime is installed and you agreed to **Use without installing anything (experimental)** (Part 9).
- A fourth route, macFUSE (`c2.golden.txt`), is not covered by this guide.

| | FUSE-T, FSKit | FUSE-T, NFS | Built-in mode |
|---|---|---|---|
| Command | `rclone mount` | `rclone mount` | `rclone nfsmount`, with `--addr 127.0.0.1:0` |
| `-o` options | `backend=fskit`, `location=<name>` | `backend=nfs`, `location=<name>` | `nobrowse` |
| `--vfs-cache-mode` | `full` | `full` | `full` |
| `--vfs-cache-max-size` (setting **Cache size**) | `2G` | `2G` | `2G` |
| `--vfs-cache-min-free-space` (setting **Keep free on disk**) | `5G` | `5G` | `5G` |
| `--vfs-cache-max-age` | `15m` (setting **Free cached data after**) | `15m` (setting) | `30s`, fixed |
| `--vfs-cache-poll-interval` | `30s` | `30s` | `30s` |
| `--vfs-read-ahead` | `64M` (setting **Read ahead**) | `64M` (setting) | `2M`, fixed |
| `--buffer-size` | `16M` | `16M` | `0`, fixed |
| `--vfs-write-back` | `5s` | `30s` | `30s` |
| `--dir-cache-time` / `--poll-interval` | `5m` / `1m` | `5m` / `1m` | `5m` / `1m` |
| Environment | `CGOFUSE_LIBFUSE_PATH=/usr/local/lib/libfuse-t.dylib` | the same | none: no FUSE is used |

Notes on the table:
- **Google Drive** remotes get `--dir-cache-time 1000h`, `--poll-interval 30s` and `--drive-chunk-size 64M` in place of the directory values above (`c1-drive.golden.txt`). The app does this on every route, the built-in mode included; only the FSKit case has a fixture.
- On the built-in mode, the cache age, read-ahead and buffer are fixed, whatever Settings say. They were measured in `docs/research/12-read-performance-built-in-mode.md` ("Measured outcome" and "Several files at once"). A local folder added as storage also gets `--vfs-fast-fingerprint` there (`a-local.golden.txt`).
- On every route FlashDrive also passes:
  - `--config <Application Support>/remotes/<id>.conf`, `--password-command`, `--ask-password=false` (Step 3.5);
  - `--cache-dir ~/Library/Application Support/com.example.flashdrive/vfs-cache`;
  - `--volname <name>`, `--exclude ._*` and `--exclude .DS_Store`;
  - `--rc --rc-addr 127.0.0.1:<port>`, so the app can talk to rclone on this Mac only;
  - `--log-file ~/Library/Logs/com.example.flashdrive/<id>.log`, `--log-level INFO`, `--use-json-log`, `--log-file-max-size 10M`, `--log-file-max-backups 3`.
- The log at INFO level records the names and paths of files, for example of each upload. It stays on your Mac. UNVERIFIED: exactly which events rclone logs at this level.
- `<name>` is the name you gave the storage. The drive's folder is `~/FlashDrive/<name>` unless you changed **Mount folder** in Settings.

Source:
- `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/c1.golden.txt`, `c1-drive.golden.txt`, `c1n.golden.txt`, `a.golden.txt`, `a-local.golden.txt`, `c2.golden.txt`
- `FlashDriveCore/Sources/FlashDriveCore/Mount/MountCommandBuilder.swift` (`route(for:settings:)`: which route; `vfsFlags`: the Drive values do not depend on the route, and the built-in mode's read values are fixed)
- `FlashDriveCore/Sources/FlashDriveCore/Interfaces/Settings.swift` (default settings and `~/FlashDrive`)

### Step 6.3 — Open a large file  [PER-REMOTE]

Pick a large file (1 GB or more) already in your Drive, for example a video. In Finder, double-click it, or press **Space** for Quick Look. Then skip forward in it.

To see the byte-range behaviour from Terminal, read just the first 100 MB, then look at the cache size:

```sh
dd if="$HOME/FlashDrive/gdrive/YOUR_LARGE_FILE" of=/dev/null bs=1m count=100
du -sh ~/Library/Caches/rclone/vfs
```

**Healthy result:**
- The video starts within seconds and seeking works without waiting for a full download.
- `dd` reports about `104857600 bytes transferred`.
- `du` shows the cache grew by roughly what you read, not by the whole file size.
- About 15 minutes after you last touched the file (plus up to a minute for rclone's cache check), run the same `du` again: the cache is back near zero, without you doing anything.

Source: https://rclone.org/commands/rclone_mount/ (section "VFS File Caching": in `full` mode only the parts read are downloaded, stored as sparse files)

UNVERIFIED: whether `du` reports sparse cache files at their true allocated size through every macOS file system, and how close to zero the cache falls after the 15 minutes (being measured in `docs/research/09-cache-footprint.md`).

### Step 6.4 — Copy a file in  [PER-REMOTE]

```sh
mkdir -p ~/FlashDrive/gdrive/FlashDrive-smoke-test
echo "hello from FlashDrive setup" > /tmp/flashdrive-smoke.txt
cp /tmp/flashdrive-smoke.txt ~/FlashDrive/gdrive/FlashDrive-smoke-test/
```

Wait about 10 seconds. rclone uploads a file 5 seconds after its last use (`--vfs-write-back`, default 5 s). Then ask the cloud directly, bypassing the mount:

```sh
rclone lsl gdrive:FlashDrive-smoke-test
```

**Healthy output:** one line that shows the file at `28` bytes. In the mount window, `-v` shows log lines about the upload. The file also appears at drive.google.com.

Source: https://rclone.org/commands/rclone_mount/ (`--vfs-write-back duration … (default 5s)`)

**Known quirk:** viewing a file in Finder can change its modification time on FUSE-T mounts, which can make rclone upload the whole file again. If you see unexpected uploads after merely previewing files, remount with `-o nomtime` added.
Source: https://rclone.org/commands/rclone_mount/ (section "FUSE-T Limitations, Caveats, and Notes") and https://github.com/macos-fuse-t/fuse-t/wiki (`-nomtime`)

### Step 6.5 — Unmount cleanly  [PER-REMOTE]

1. Close any Finder windows and Terminal tabs that are inside `~/FlashDrive/gdrive`.
2. Make sure Step 6.4's upload has finished: `rclone lsl` shows the file.
3. Then do **one** of the following:
   - In the mount window, press **Control-C**, or
   - In another window, run:

```sh
umount ~/FlashDrive/gdrive
```

Then confirm it is gone:

```sh
mount | grep FlashDrive
```

**Healthy output:** rclone exits in the mount window, and `mount | grep FlashDrive` prints nothing. Clean up the test file with `rclone purge gdrive:FlashDrive-smoke-test` if you like.

Source: https://rclone.org/commands/rclone_mount/ ("When the program ends while in foreground mode, either via Ctrl+C or receiving a SIGINT or SIGTERM signal, the mount should be automatically stopped"; "OS X … umount /path/to/local/mount")

**Do not** run two rclone mounts of the same remote at the same time with one shared cache. rclone warns this can corrupt data.
Source: https://rclone.org/commands/rclone_mount/ ("You should not run two copies of rclone using the same VFS cache…")

**When the smoke test passes, delete the test remote before you sign in to FlashDrive.** Its refresh token is stored unencrypted in `~/.config/rclone/rclone.conf`.
1. Run `rclone config disconnect gdrive:`. This is Step 8.2, step 1 only.
2. Run `rclone config delete gdrive` and remove the cache folder, as in Step 8.3.
3. Keep everything else. You still need rclone, FUSE-T and your OAuth client.

Once FlashDrive has signed in, **do not** remove the app's access in your Google or Dropbox account (Step 8.2, steps 2–3). FlashDrive uses the same OAuth client, so it would be signed out too.

---

## Part 7 — Troubleshooting

### 7.1 — The mount fails at once, or Finder shows nothing (extension disabled)

**Likely cause:** the FUSE-T FSKit extension is switched off. This also happens if macOS turned it off after an update (UNVERIFIED).

**Fix:**
1. Repeat Step 2.4 and check the toggle under **By Category → File System Extensions → ⓘ**.
2. Run `pluginkit -m -v -p com.apple.fskit.fsmodule` again (Step 2.5).
3. To tell an extension problem from an rclone problem, mount once with `-o backend=nfs`. If NFS works and FSKit does not, the problem is the extension.

Source:
- https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system
- https://github.com/macos-fuse-t/fuse-t/releases (1.1.0 notes)
- https://github.com/macos-fuse-t/fuse-t/wiki

**"Operation not permitted" when listing the mounted folder in Terminal (NFS backend):** allow **Network Volumes** for your terminal app under System Settings → Privacy & Security → Files and Folders.
Source: https://github.com/macos-fuse-t/fuse-t (README, "Possible Issues")

### 7.2 — "Resource busy" on unmount, or "directory not empty" on mount (mount point busy)

rclone says plainly: "The umount operation can fail, for example when the mountpoint is busy. When that happens, it is the user's responsibility to stop the mount manually."

**Fix:**
1. Close Finder windows, Quick Look previews, and any Terminal tab whose current folder is inside the mount. Also quit apps that have a file open there.
2. Find what still holds files open (`lsof` prints the process name and ID):

```sh
lsof +D ~/FlashDrive/gdrive
```

3. Retry `umount ~/FlashDrive/gdrive`. As a last resort, force it [ADMIN]:

```sh
sudo umount -f ~/FlashDrive/gdrive
```

Then stop the rclone process if it is still running: `pkill -x rclone`. This stops **every** rclone on the Mac, FlashDrive's included, so quit FlashDrive first (Part 6). For a drive mounted by FlashDrive, use its own **Force eject** instead.

A forced unmount can lose writes that have not uploaded yet. Check with `rclone lsl` first.

4. **Mount refuses because the folder is not empty:** a failed earlier mount left files there, or you picked the wrong folder. Make sure nothing is mounted, then move the stray files out. rclone has `--allow-non-empty`, but do not use it: it hides whatever is underneath.

Source:
- https://rclone.org/commands/rclone_mount/ (umount can fail when busy; mount point must be an empty existing directory; `--allow-non-empty`)
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/StatusText.swift` (**Force eject**: "Eject even though files are open. Waiting uploads stay on this Mac.")

UNVERIFIED:
- `lsof +D`, `umount -f` and `pkill -x` come from the macOS man pages (`man lsof`, `man umount`, `man pkill`), not an official web page.
- The exact error text.

### 7.3 — "invalid_grant", "token expired", or a sudden sign-in failure (token expiry)

**Google causes:**
- the project is an External app in **Testing**, whose grants expire after 7 days (Personal mode, or publishing the app as in Part 3, avoids this)
- the token went unused for 6 months
- you revoked access
- you signed in more than 100 times with the same client, which silently retires the oldest token
- a Workspace admin restricted the app

**Dropbox:** rclone asks for offline access, so the refresh token does not expire on its own. It stops working only if you revoke the app or delete it.

**Fix (both):**

```sh
rclone config reconnect gdrive:
```

This runs the browser sign-in again, keeping the remote's other settings. Use `dropbox:` for Dropbox.

**If it keeps happening every 7 days** (External app in Testing), reconnecting only buys another week. Publish the app instead: Google Auth Platform → **Audience** → **Publish app**, as described in Part 3 under "How this differs from rclone's own instructions". Then reconnect once more.

To change the Drive scope, run `rclone config`, choose `e` to edit `gdrive`, set the new `scope`, and say `y` to replacing the token.

Source:
- https://rclone.org/commands/rclone_config_reconnect/
- https://rclone.org/drive/#making-your-own-client-id ("Testing … grants will expire after a week")
- https://support.google.com/cloud/answer/15549945 (Personal mode has no 7-day expiry)
- https://developers.google.com/identity/protocols/oauth2 (reasons a refresh token stops working; 100-token limit)
- https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization (offline refresh tokens "won't expire automatically")
- https://github.com/rclone/rclone/blob/master/backend/dropbox/dropbox.go (`token_access_type=offline`)

### 7.4 — Changes made elsewhere take minutes to show up (slow directory refresh)

**Why:** FUSE-T cannot push change notifications to macOS on its FSKit or NFS backends. Finder therefore only sees remote changes when rclone's directory cache refreshes. That happens:
- after `--dir-cache-time`, default **5 minutes**, or
- sooner, when rclone's change polling notices them: `--poll-interval`, default **1 minute**.

Polling works for Google Drive and Dropbox, but not SFTP. SFTP changes appear only after the directory cache expires.

**Fixes:**
- **Refresh right now.** Tell the running rclone to drop its directory cache. (rclone's page uses `pidof`, which macOS lacks; `pkill -HUP` sends the same signal.)

```sh
pkill -HUP -x rclone
```

This reaches every rclone on the Mac, FlashDrive's included; that is harmless, but quit FlashDrive during the smoke test anyway (Part 6). For a drive mounted by FlashDrive, use **Refresh** in its row instead; if a new file still does not show, **Remount**.

- **Refresh faster in general.** Remount with shorter times, for example `--dir-cache-time 1m --poll-interval 15s`. The poll interval must be smaller than the directory cache time. Shorter times mean more API calls.
- **On Google Drive, rely on polling instead.** Drive reports its changes, so a short poll with a long directory cache works well: `--dir-cache-time 1000h --poll-interval 30s`. This is what FlashDrive uses for Drive (`docs/design/01-architecture.md` §4.2). If a change is ever missed, the `pkill -HUP` refresh above clears it.
- **A new file still says "No such file" after a refresh:** unmount and mount again (Step 6.5, then Step 6.2). FUSE-T probably remembers the "not found" answer above rclone (UNVERIFIED).

Source:
- https://rclone.org/commands/rclone_mount/ (`--dir-cache-time` default 5m, `--poll-interval` default 1m "only on supported remotes", SIGHUP flushes directory caches)
- https://github.com/macos-fuse-t/fuse-t/wiki ("Notifications: Works for SMB backend, unsupported for NFS and FSKit")
- https://github.com/rclone/rclone/blob/master/backend/drive/drive.go and https://github.com/rclone/rclone/blob/master/backend/dropbox/dropbox.go (both implement `ChangeNotify`)
- https://github.com/rclone/rclone/blob/master/backend/sftp/sftp.go (does not)
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/StatusText.swift` (**Refresh**: "Look for changes made elsewhere. If a new file still doesn't show, choose Remount.")

### 7.5 — `._` files or `.DS_Store` appearing in the cloud

rclone's `--noappledouble` flag is on by default, but it is described for macFUSE, and `._` files have reached the backend despite it (`docs/research/06-rclone-probe.md` §6 item 8, under `rclone nfsmount`).

**Fix, first choice:** mount with `--exclude "._*" --exclude ".DS_Store"`, as Step 6.2 now does. FlashDrive passes the same two filters on every route.

**Fix, second choice:** if `._` files still upload, also add FUSE-T's own `-o noappledouble`, which FUSE-T 1.2.9 added.

Source:
- https://rclone.org/commands/rclone_mount/ (`--noappledouble`, default true)
- https://rclone.org/filtering/ (`--exclude`)
- https://github.com/macos-fuse-t/fuse-t/releases (1.2.9: "Added `noappledouble` option")

UNVERIFIED:
- rclone documents filters as controlling which files are *visible*. Whether `--exclude` also stops an excluded file written through the mount from uploading is checked by FlashDrive's integration test I3a (`docs/design/01-architecture.md` §8.2).
- Which of `--noappledouble` and `-o noappledouble` takes effect with FUSE-T.

---

## Part 8 — Undo everything

Work from the top down. Each step can be done on its own.

### Step 8.1 — Unmount every remote  [PER-REMOTE]

Follow Step 6.5 for every mounted remote, then check:

```sh
mount | grep FlashDrive
```

**Healthy output:** prints nothing.
Source: https://rclone.org/commands/rclone_mount/

### Step 8.2 — Revoke the tokens  [PER-REMOTE]

1. Ask rclone to revoke the token. Not every backend supports this; an error here is harmless, so carry on with steps 2 and 3.

```sh
rclone config disconnect gdrive:
rclone config disconnect dropbox:
```

2. **Google:** open your Google Account's list of connected third-party apps, find your Personal-mode app, and remove its access.
3. **Dropbox:** go to Dropbox Settings → **Connected apps**, find your app, and disconnect it.

Source:
- https://rclone.org/commands/rclone_config_disconnect/ ("This normally means revoking the oauth token")
- https://support.google.com/accounts/answer/13533235 (manage links between your Google Account and third-party apps)
- https://help.dropbox.com/integrations/third-party-apps

### Step 8.3 — Delete the remotes, the config file and the cache  [PER-REMOTE, then ONE-TIME]

```sh
rclone config delete gdrive
rclone config delete dropbox
rclone config delete mysftp
rclone config file
```

The last command prints the config file's path, normally `~/.config/rclone/rclone.conf`. Once no remotes are left, you can delete it:

```sh
rm ~/.config/rclone/rclone.conf
rm -rf ~/Library/Caches/rclone
rmdir ~/FlashDrive/gdrive ~/FlashDrive/dropbox ~/FlashDrive 2>/dev/null
```

These commands remove the smoke test's files only. FlashDrive's own settings, cache, logs and Keychain item are separate (Step 3.5 and Step 6.2): removing FlashDrive is described in the README's **Remove** section. Do not delete `~/Library/Application Support/com.example.flashdrive/` while a drive still has files waiting to upload; its `vfs-cache` folder holds the only copy.

If you made the Keychain password in Step 3.5, remove it and the line you added to `~/.zprofile`. This is rclone's item (`-a rclone -s config`), not FlashDrive's `com.example.flashdrive.rclone-config`:

```sh
security delete-generic-password -a rclone -s config
sed -i '' '/RCLONE_PASSWORD_COMMAND/d' ~/.zprofile
```

Source:
- https://rclone.org/commands/rclone_config_delete/
- https://rclone.org/commands/rclone_config_file/
- https://rclone.org/docs/#cache-dir-string (cache location)
- https://rclone.org/docs/#configuration-encryption-cheatsheet (the Keychain item's names `-a rclone -s config`)

UNVERIFIED: `security delete-generic-password` and the BSD `sed -i ''` form come from macOS man pages, not an official web page.

### Step 8.4 — Delete your Google project and Dropbox app  [ONE-TIME]

- **Google:** in the Cloud console, open **IAM & Admin → Manage resources**, select your Personal-mode project and choose **Delete** (shut down). Google fully deletes it after 30 days. This also invalidates its client ID and secret.
- **Dropbox:** in the App Console (https://www.dropbox.com/developers/apps), open your app. On its **Settings** tab, use the delete option at the bottom.

Source:
- https://cloud.google.com/resource-manager/docs/creating-managing-projects ("schedule some projects to be deleted after 30 days on the Manage Resources page")
- https://www.dropbox.com/developers/apps

UNVERIFIED: the exact label of Dropbox's delete control.

### Step 8.5 — Remove the SFTP key  [PER-REMOTE]

1. On the server, delete the `flashdrive-sftp` line from `~/.ssh/authorized_keys`.
2. On your Mac:

```sh
rm ~/.ssh/flashdrive_sftp_ed25519 ~/.ssh/flashdrive_sftp_ed25519.pub
```

Source: https://man.openbsd.org/sshd.8 ("AUTHORIZED_KEYS FILE FORMAT")

### Step 8.6 — Uninstall FUSE-T  [ONE-TIME] [ADMIN]

First switch its toggle **off** in File System Extensions (Step 2.4). Then run FUSE-T's own uninstaller:

```sh
sudo "/Library/Application Support/fuse-t/uninstall.sh"
```

Check what is left:

```sh
ls "/Library/Application Support/fuse-t" /usr/local/lib/libfuse-t.dylib /Applications/fuse-t.app
```

**Healthy output:** "No such file or directory" for each path. If you installed with Homebrew instead, use `brew uninstall --cask fuse-t`.

Source: https://github.com/macos-fuse-t/fuse-t/wiki (FAQ: "How to uninstall FUSE-T — Run sudo "/Library/Application Support/fuse-t/uninstall.sh"")

UNVERIFIED:
- Whether the script also removes `/Applications/fuse-t.app` and the framework in `/Library/Frameworks/fuse-t.framework`. If either is still there, drag it to the Trash.
- The Homebrew cask command, which is not on FUSE-T's pages.

### Step 8.7 — Uninstall rclone  [ONE-TIME] [ADMIN]

rclone is one file, so removing it reverses Step 1.3:

```sh
sudo rm /usr/local/bin/rclone
which -a rclone
```

**Healthy output:** `which -a rclone` prints nothing.

Source: https://rclone.org/install/ ("Rclone is a Go program and comes as a single binary file"; installed by moving it to `/usr/local/bin`)

UNVERIFIED: rclone's site has no uninstall page. This step is simply the reverse of Step 1.3.

---

## Part 9 — FlashDrive's built-in mode (no FUSE-T)

The short, step-by-step guide for this mode is in the [README](../README.md) (**Set up**). This part says what the mode is and what it keeps, with the sources. The details and measurements are in [`docs/research/12-read-performance-built-in-mode.md`](research/12-read-performance-built-in-mode.md).

### What it is

On the built-in mode, FlashDrive runs `rclone nfsmount`. rclone serves your drive as a small NFS server on this Mac only (address `127.0.0.1`, a random port), and macOS mounts that like a network volume. No FUSE-T, no macFUSE and no file-system extension is used, and **nothing gets installed**. You still need rclone (Part 1) and your own sign-in details (Part 3 for Google). Skip Part 2.

It is the **only route a person has used with FlashDrive so far**: the owner uses it on their real Google Drive. The app marks it as experimental and slower.

FlashDrive uses this mode only when no FUSE runtime is installed and you have agreed to it. If FUSE-T or macFUSE is installed, the app takes that route instead at the next mount.

Source:
- `FlashDriveCore/Sources/FlashDriveCore/Mount/MountCommandBuilder.swift` (`route(for:settings:)`: the built-in route only when no FUSE runtime is found and the setting is on; `nfsmount … --addr 127.0.0.1:0`)
- `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/argv/a.golden.txt` (the full command)
- the README's project status (the owner's use on their real Google Drive)

UNVERIFIED: what the checklist shows if you install FUSE-T after choosing this mode. Its text then suggests turning the setting off, while the route rule switches by itself; no one has tried it.

### The consent it asks for

You turn it on in one of two places:
- the checklist's step **2. Install FUSE-T**: **Use without installing anything (experimental)**;
- Settings: the switch **Use without installing anything (experimental)**.

Either way, FlashDrive first shows a sheet titled "Use FlashDrive without installing anything?". It says, among other things:
- "FlashDrive will use rclone's built-in NFS server instead of FUSE-T. Nothing gets installed."
- "It is experimental and slower."
- "While mounted, other programs on this Mac can open your files through it without a password." (shown in bold)
- The drive has no entry in Finder's sidebar or on the Desktop; open it with **Open in Finder** in the FlashDrive menu.
- Finder's hidden helper files (`.DS_Store` and names starting with `._`) stay on this Mac and are never uploaded, and a copy may say that it could not copy tags or other Finder information.
- "You can switch it off in Settings."

Click **Use without installing** to agree. **Cancel** is the default button, so pressing Return cancels. Afterwards the checklist's step 2 reads "Skipped: using built-in NFS (experimental)" and step 3 reads "Not needed for built-in NFS (experimental)".

Source:
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/SettingsPresenter.swift` (`NFSConsentText`: title, lines, **Use without installing**, "Cancel is the default button"; `nfsFallbackLabel`)
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/FirstRunChecklistBuilder.swift` (the offer in step 2, and the two "Skipped"/"Not needed" texts)

### What it keeps on disk, and for how long

Everything lives in FlashDrive's own folders (Step 6.2): the cache in `~/Library/Application Support/com.example.flashdrive/vfs-cache`, the logs in `~/Library/Logs/com.example.flashdrive/`.
- Files use no space on your Mac until you open them. Only the parts you read are kept, plus about 2 MB beyond each place read.
- What you read stays for **up to about a minute** after you stop reading, even if the file is still open, then is given back by itself. That is a fixed 30-second age plus up to one 30-second clean-up pass. The setting **Free cached data after** does not apply on this mode.
- Playing a whole video keeps all of it for that minute, even above **Cache size**.
- **Keep free on disk** is a target, not a floor: on a nearly full Mac, a file being read can take the free space down to almost nothing until rclone frees it.
- A file you copy in is kept at full size until it has uploaded and aged out. It uploads about 30 seconds after its last use.
- Ejecting a drive or quitting FlashDrive gives the cache back at once when nothing is left to upload. When an upload is still owed, the cache is kept, because it holds the only copy.

Source:
- `FlashDriveCore/Sources/FlashDriveCore/Presentation/SettingsPresenter.swift` (the help text under the cache settings, and its notes: the 5 s grace, the fixed 30 s age, the 30 s poll)
- `FlashDriveCore/Sources/FlashDriveCore/Mount/MountCommandBuilder.swift` (`nfsmountCacheMaxAge` 30 s, `nfsmountReadAhead` 2 MiB, `nfsmountBufferSize` 0, `nfsMinimumWriteBack` 30 s)
- `docs/research/12-read-performance-built-in-mode.md` (§6, "Measured outcome"; `MountCommandBuilder.swift` sums it up: the space came back 35–51 s after the last read)

UNVERIFIED: the timings come from a stand-in with an artificial delay and from the owner's own drive; they were not measured on other Macs or other cloud providers.

---

## Sources (all official)

- rclone:
  - https://rclone.org/install/
  - https://rclone.org/downloads/
  - https://rclone.org/release_signing/
  - https://rclone.org/commands/rclone_mount/
  - https://rclone.org/drive/
  - https://rclone.org/dropbox/
  - https://rclone.org/sftp/
  - https://rclone.org/docs/
  - https://rclone.org/commands/rclone_config_create/
  - https://rclone.org/commands/rclone_config_reconnect/
  - https://rclone.org/commands/rclone_config_disconnect/
  - https://rclone.org/commands/rclone_config_delete/
  - https://rclone.org/commands/rclone_config_file/
  - https://rclone.org/commands/rclone_config_encryption/
  - https://rclone.org/commands/rclone_version/
- rclone source:
  - https://github.com/rclone/rclone/blob/master/lib/oauthutil/oauthutil.go
  - https://github.com/rclone/rclone/blob/master/backend/dropbox/dropbox.go
  - https://github.com/rclone/rclone/blob/master/backend/drive/drive.go
  - https://github.com/rclone/rclone/blob/master/backend/sftp/sftp.go
- FUSE-T:
  - https://github.com/macos-fuse-t/fuse-t
  - https://github.com/macos-fuse-t/fuse-t/wiki
  - https://github.com/macos-fuse-t/fuse-t/releases
  - https://github.com/macos-fuse-t/fuse-t/blob/main/License.txt
- Google:
  - https://support.google.com/cloud/answer/15549945
  - https://support.google.com/cloud/answer/15544987
  - https://console.cloud.google.com/auth/overview/personal
  - https://developers.google.com/identity/protocols/oauth2/native-app
  - https://developers.google.com/identity/protocols/oauth2
  - https://developers.google.com/workspace/drive/api/guides/api-specific-auth
  - https://developers.google.com/workspace/guides/enable-apis
  - https://support.google.com/accounts/answer/13533235
  - https://cloud.google.com/resource-manager/docs/creating-managing-projects
- Dropbox:
  - https://www.dropbox.com/developers/apps/create
  - https://www.dropbox.com/developers/reference/developer-guide
  - https://docs.dropboxapi.com/dropbox-api/docs/get-started/authorization
  - https://help.dropbox.com/integrations/third-party-apps
- Apple:
  - https://developer.apple.com/documentation/fskit/building-a-passthrough-file-system
  - https://developer.apple.com/documentation/fskit
  - https://developer.apple.com/documentation/security/resolving-common-notarization-issues
  - https://support.apple.com/guide/mac-help/change-login-items-extensions-settings-mtusr003/mac
  - https://support.apple.com/en-us/102445
- OpenSSH, IETF and GnuPG:
  - https://man.openbsd.org/ssh-keygen
  - https://man.openbsd.org/ssh-keyscan
  - https://man.openbsd.org/sshd.8
  - https://www.rfc-editor.org/rfc/rfc4251
  - https://gnupg.org/download/
