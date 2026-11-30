# 01 — Feather Drive: public product research and feature spec

Researched 2026-11-27 from public sources only. I did not install, open or inspect the app. I did not sign up, log in or buy anything, and I sent no personal details to any site. Everything below is in my own words. Where I quote, the snippet is short and attributed.

**Read this first: the vendor's terms restrict exactly this kind of work.** See [§11 Terms clauses on copying, scraping and cloning](#11-terms-clauses-on-copying-scraping-and-cloning). In short, the terms ask people not to scrape the site or run automated extraction on it, and not to "prompt ai systems to reproduce or clone it". I fetched seven pages with an automated HTTP tool before I read that clause. Once I had read it, I stopped fetching featherdrive.app. A human should decide how the project proceeds in light of it (see §11.3).

## Sources

Short labels used throughout. Each was fetched on 2026-11-27 unless noted.

| Label | URL | Page date |
|---|---|---|
| [HOME] | https://featherdrive.app/ (home, comparison table, FAQ and `#buy` pricing are all on this page) | not dated |
| [AGENTS] | https://featherdrive.app/ai-agents | updated 2026-11-19 |
| [CHANGELOG] | https://featherdrive.app/changelog | updated 2026-11-21 |
| [TERMS] | https://featherdrive.app/terms | updated 2026-11-18 |
| [PRIVACY] | https://featherdrive.app/privacy | updated 2026-11-18 |
| [SECURITY] | https://featherdrive.app/security | updated 2026-10-26 |
| [ABOUT] | https://featherdrive.app/about | not dated |
| [HN] | https://hn.algolia.com/api/v1/search?query=featherdrive (Hacker News search API) | — |

**Not read** (I stopped fetching after reading [TERMS]): https://featherdrive.app/pricing, https://featherdrive.app/press, https://featherdrive.app/blog, https://featherdrive.app/cancel and https://featherdrive.app/download. I know the blog post URLs below only from search-engine results, not from reading them:
- https://featherdrive.app/blog/google-drive-in-finder
- https://featherdrive.app/blog/open-large-videos-without-downloading
- https://featherdrive.app/blog/play-google-drive-video-in-vlc-iina
- https://featherdrive.app/blog/premiere-pro-google-drive
- https://featherdrive.app/blog/does-icloud-drive-take-up-space-on-mac
- https://featherdrive.app/blog/final-cut-pro-external-drive-or-cloud

---

## 1. The problem it solves

- **A small Mac disk and a large cloud plan the owner barely uses.** The maker says he edits video on a 256 GB Mac, spent a year juggling external disks, and already paid Google for 2 TB he rarely touched. He wanted that space to show up in Finder and act like a disk without copying everything back down. — [HOME] https://featherdrive.app/
- **The sync clients download whole files before opening them.** The vendor's own test: one 1.22 GB video took 1 min 44 s to open from Google Drive for desktop, which downloaded it first, and 1.7 s from Feather Drive, which still showed zero bytes on disk. This is a single test run by the vendor. Nobody has reproduced it independently (UNVERIFIED). — [HOME] https://featherdrive.app/
- **Paying again for storage you already have.** It sells software only and stores files in the user's own Google Drive, Dropbox or SFTP server. There is no storage bill from the vendor. — [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms
- **Target users** listed on the home page: AI agents, video editors, photographers, music makers and students. — [HOME] https://featherdrive.app/

Positioning in one line, from the vendor: "your cloud, as an infinite mac disk" — [HOME] https://featherdrive.app/

## 2. Supported clouds

| Backend | Since | Access scope | Source |
|---|---|---|---|
| Google Drive | 1.0 | OAuth `openid` + `email` + `drive.file`. The app sees only files it created or that the user opened or picked with it, inside a "Feather Drive" folder in the user's Drive. | [PRIVACY] https://featherdrive.app/privacy ; [CHANGELOG] https://featherdrive.app/changelog |
| Dropbox | 1.0 (the home and privacy pages name it; the 1.0 changelog says only "each cloud") | An "app folder" app: it can see only `Apps › Feather Drive`. It also reads the account email and storage usage. | [PRIVACY] https://featherdrive.app/privacy ; [HOME] https://featherdrive.app/ |
| Dropbox (Extended) | 1.2.0 | A second, optional Dropbox app with full-Dropbox access. It is used only to move files the user picks into the app folder. | [PRIVACY] https://featherdrive.app/privacy ; [CHANGELOG] https://featherdrive.app/changelog |
| SFTP (any SSH server: NAS, VPS, storage box) | 1.1.0 | Only the folder the user chooses on the server. Key or password login, kept in the Keychain. | [CHANGELOG] https://featherdrive.app/changelog ; [PRIVACY] https://featherdrive.app/privacy |
| Multiple Google / Dropbox accounts | 1.2.0 | Each account gets its own folder with a user-chosen name. | [CHANGELOG] https://featherdrive.app/changelog |
| "more coming" | — | Not named (UNVERIFIED) | [HOME] https://featherdrive.app/ |

iCloud, OneDrive, S3 and WebDAV are **not** supported according to any page I read.

## 3. System requirements

- macOS 26 Tahoe or later. The site says it relies on file system extensions Apple added in macOS 26, so it cannot run on earlier versions. — [HOME] https://featherdrive.app/ ; [AGENTS] https://featherdrive.app/ai-agents
- A Google or Dropbox account, or an SFTP server. Storage capacity is whatever that plan provides: Google 15 GB free, Dropbox 2 GB free. — [HOME] https://featherdrive.app/
- An internet connection to open files. Writes made offline queue up and upload on reconnect. — [HOME] https://featherdrive.app/ ; [AGENTS] https://featherdrive.app/ai-agents
- Mac only. — [HOME] https://featherdrive.app/
- Apple silicon vs Intel support: not stated (UNVERIFIED).
- The underlying framework is probably Apple's FSKit. Apple documents FSKit as its API for user-space file systems (https://developer.apple.com/documentation/fskit). The vendor never names FSKit, so this is my inference (UNVERIFIED).
- The 1.0.5 changelog mentions macOS 27 behaviour, so it runs on 27 as well. — [CHANGELOG] https://featherdrive.app/changelog

## 4. User-visible features and flows

### 4.1 Download, onboarding and first run

1. **Get the app.** The site offers "download for mac", or "email me the link for later", which emails a download link. Downloads come from the vendor's own server. — [HOME] https://featherdrive.app/ ; [PRIVACY] https://featherdrive.app/privacy
2. **Trial with no card.** The 3-day trial includes every feature. — [HOME] https://featherdrive.app/
3. **Setup checklist in Settings** (since 1.0.1): connect a cloud → choose encryption (optional) → turn on the drive. — [CHANGELOG] https://featherdrive.app/changelog
4. **The drive waits for the encryption decision** before it appears, so nothing uploads unencrypted by accident. — [CHANGELOG] https://featherdrive.app/changelog
5. **Enabling the file system extension** (a one-time step). macOS asks the user to allow the extension in System Settings › General › Login Items & Extensions › Extensions (by category) › File System Extensions › Feather Drive. The app shows a step-by-step guide (1.0.1, made clearer in 1.0.4) with a "back to Feather Drive" button. On macOS 27 it opens System Settings directly at the switch (1.0.5). — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
6. **After setup:** a short demo and a guide card next to Finder (1.0.2). Sign-in retries automatically if the first attempt fails. — [CHANGELOG] https://featherdrive.app/changelog
7. **"Show me how" walkthroughs** (1.2.0): a cat mascot walks the user through a feature for real, step by step, from Help, one click from the palette. — [CHANGELOG] https://featherdrive.app/changelog
8. The vendor's summary of the flow: install, sign in with Google, drag your biggest folder in, "about a minute". — [HOME] https://featherdrive.app/

### 4.2 Connecting Google Drive

- **Sign-in** is OAuth with PKCE, with no client secret shipped in the app. Refresh tokens are stored in the macOS Keychain. — [SECURITY] https://featherdrive.app/security
- **Scopes:** `openid`, `email` (to show which account is connected in the menu bar and Settings), and `drive.file`. The app creates a "Feather Drive" folder in the user's Drive and works only inside it. — [PRIVACY] https://featherdrive.app/privacy
- **The user's other Drive files stay invisible** unless the user picks them (see 4.4). — [HOME] https://featherdrive.app/ ; [PRIVACY] https://featherdrive.app/privacy
- **Google's own limits apply**, such as a 750 GB/day upload cap. The app says it reports these limits but cannot get around them. — [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms
- The exact sign-in UI (browser window or embedded sheet) is not described (UNVERIFIED).

### 4.3 Connecting Dropbox

- **App-folder permission:** only `Apps › Feather Drive`. It also reads the account email and storage usage, the latter to warn when the account is full. — [PRIVACY] https://featherdrive.app/privacy
- **A second, optional "Feather Drive (Extended)" app** is approved the first time the user chooses "add files from Dropbox…". It is used only to read the account email, read details of the files ticked in Dropbox's picker, and move those files into the app folder. It is removed and revoked when the user signs out of that account. — [PRIVACY] https://featherdrive.app/privacy
- **Shared links have limits:** Dropbox pauses a shared link with very heavy traffic for 24 hours. — [HOME] https://featherdrive.app/

### 4.4 Adding files already in the cloud (1.2.0)

- The user opens it from the ⌃⌥F palette ("add files from Google Drive…" / "add files from Dropbox…") or by right-clicking a folder inside Feather Drive. — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
- The user picks files in Google's or Dropbox's **own file picker**. On Google it opens in the browser. — [PRIVACY] https://featherdrive.app/privacy
- The picked files are **moved** (not copied, not re-uploaded) into the Feather Drive folder. — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
- **Side effect:** anyone who could see a file only through its old folder's sharing loses access to it. — [TERMS] https://featherdrive.app/terms

### 4.5 How files appear in Finder

- **One "Feather Drive" location** in Finder's sidebar, with a subfolder per connected cloud, account or server. It shows names, folders and sizes. — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
- **Path:** `~/Library/Feather Drive/<Cloud name>`, for example `~/Library/Feather Drive/Google Drive` and `.../Dropbox`. — [AGENTS] https://featherdrive.app/ai-agents
- **Zero bytes on disk:** Get Info shows the real size but "Zero bytes on disk". — [HOME] https://featherdrive.app/
- **Normal Finder operations** work: drag in, rename, delete. — [HOME] https://featherdrive.app/
- **Changes made elsewhere show up:** files renamed or deleted on another device or on the website lose their old names in Finder automatically (1.0.3). — [CHANGELOG] https://featherdrive.app/changelog
- **Several Macs, one folder:** every Mac signed in to the same account sees the same folder. — [AGENTS] https://featherdrive.app/ai-agents
- **Conflicts:** if a file changed in the cloud while another Mac was saving it, the save lands next to it as a conflict copy named after the Mac and the time. — [AGENTS] https://featherdrive.app/ai-agents
- **Deletes:** on Google Drive, deleted files go to a 30-day trash. On Dropbox they go to Dropbox's own deleted files (30 days). — [PRIVACY] https://featherdrive.app/privacy
- **Eject and quit safety** (1.0.3): ejecting while uploads or saves are in progress is refused with a reason. Quitting asks first if uploads are in flight. Uploads that were queued before a force-eject resume when the drive comes back. — [CHANGELOG] https://featherdrive.app/changelog
- **Developer-grade file semantics** (1.2.1): symlinks, `chmod +x` and permissions work on all three backends. Delete, mkdir, link, chmod and touch return instantly (even `rm -rf`) and the cloud catches up in the background. Freshly written files open from the Mac without a re-download. Vendor figures: `npm install` dropped from ~2 min to 5 s, `git commit` from ~4 min to 8 s, `git status` after restart from ~15 s to ~1 s. — [CHANGELOG] https://featherdrive.app/changelog
  - Note the tension: the AI-agents page (dated 2 days before 1.2.1) still advises keeping code repos on the Mac because many tiny files are slow over any cloud. — [AGENTS] https://featherdrive.app/ai-agents

### 4.6 Opening and streaming files

- **Byte-range streaming:** macOS asks the app for specific byte ranges as another app reads a file. The app fetches those ranges plus some read-ahead, hands them over, and passes them through a small, capped cache that is then cleared. — [HOME] https://featherdrive.app/
- **Targets and numbers from the vendor:** under 1.5 s from click to first frame. Encrypted segments are 4 MiB and fetched one at a time. A 92 GB file opens on a Mac with 10 GB free. — [HOME] https://featherdrive.app/
- **Works with any app**, for example Final Cut Pro, DaVinci Resolve, CapCut, Premiere Pro, Logic Pro, Lightroom, VLC and IINA. QuickTime plays a big clip in about a second. — [HOME] https://featherdrive.app/
- **Faster video (1.0.5):** streaming up to 2× faster and smooth 4K playback. — [CHANGELOG] https://featherdrive.app/changelog
- **Cache priority (1.0.5):** browsing a folder of videos in icon or gallery view no longer evicts the project you're working on. Files you return to stay cached, and one-off previews are evicted first. — [CHANGELOG] https://featherdrive.app/changelog
- **Connection drops (1.2.0):** if the network drops while a file is open, the app says it's waiting for the network. — [CHANGELOG] https://featherdrive.app/changelog
- **Cache contents and size:** file metadata (names, sizes, tree) plus the capped piece cache are stored locally. The cache can be cleared in Settings. — [PRIVACY] https://featherdrive.app/privacy. The cap size is not published (UNVERIFIED).

### 4.7 Freeing disk space ("offloading")

- **Moving a folder in frees local space straight away.** — [HOME] https://featherdrive.app/
- There is no separate "offload" or "evict" button that I could find. Freeing space means moving files from the local disk into the Feather Drive volume, where they then live only in the cloud (UNVERIFIED as a complete description; no docs page covers it).
- **Upload durability:** every change is saved on the Mac before the app acknowledges it, so a power cut can't lose it (1.2.1). Uploads resume from the last byte after sleep, lid close or a dropped connection (1.0). — [CHANGELOG] https://featherdrive.app/changelog ; [HOME] https://featherdrive.app/
- How long a just-written file stays local before it becomes zero bytes on disk is not stated (UNVERIFIED).

### 4.8 Menu bar UI and the "palette"

- **Menu bar icon** (a feather). Drag files onto it to upload. When several drives are connected, the user picks a destination, with the last one pre-selected. — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
- **Global search hotkey ⌃⌥F** searches the whole drive from any app. — [HOME] https://featherdrive.app/ ; [CHANGELOG] https://featherdrive.app/changelog
- **The palette** (opened by ⌃⌥F or the menu bar) offers, across the changelog:
  - search across all connected drives — [CHANGELOG] https://featherdrive.app/changelog
  - "add files from Google Drive… / Dropbox…" — [HOME] https://featherdrive.app/
  - upload "pills" with progress; hover and click ✕ to cancel (1.0.3, 1.1.0) — [CHANGELOG] https://featherdrive.app/changelog
  - storage used per cloud and server (1.1.0) — [CHANGELOG] https://featherdrive.app/changelog
  - "hide from Dock" (1.1.0) — [CHANGELOG] https://featherdrive.app/changelog
  - Help → "show me how" walkthroughs (1.2.0) — [CHANGELOG] https://featherdrive.app/changelog
  - connected account shown by email — [PRIVACY] https://featherdrive.app/privacy
  - opens instantly as of 1.2.1 — [CHANGELOG] https://featherdrive.app/changelog
- **Dock icon** (1.1.0): clicking it opens Settings and it can be hidden. — [CHANGELOG] https://featherdrive.app/changelog
- The exact layout and visual design of the palette are not described in text (UNVERIFIED, and deliberately not studied; see §11).

### 4.9 Share links

- **⌘⇧C** on a file found in search copies a link that opens in any browser. — [HOME] https://featherdrive.app/ ; [AGENTS] https://featherdrive.app/ai-agents
- **Unencrypted items:** the app makes the item readable by anyone with the link on Google Drive or Dropbox. The recipient's browser fetches the file from Google or Dropbox directly. — [PRIVACY] https://featherdrive.app/privacy
- **Encrypted items:** the file key goes in the URL fragment (after `#`), which browsers don't send to servers, so neither Google nor the vendor ever receives it. The link decrypts only that one file or folder. — [SECURITY] https://featherdrive.app/security ; [PRIVACY] https://featherdrive.app/privacy
- **Hosted share pages:** the terms mention the vendor's "share link pages", so links appear to open a page on the vendor's own web host, which then decrypts in the browser. — [TERMS] https://featherdrive.app/terms. The domain and how the page works are UNVERIFIED.
- Expiry, revocation and password options for links: not described (UNVERIFIED).

### 4.10 AI-agent access and the bundled MCP connector

- **Main pitch: it's just a folder.** Claude Code, Codex CLI, Copilot CLI, Gemini CLI, Cursor, Aider or a script can work in `~/Library/Feather Drive/...` with "no api, no mcp server and no token to set up". Agents see only what's in Feather Drive. — [AGENTS] https://featherdrive.app/ai-agents ; [HOME] https://featherdrive.app/
- **But a connector exists:** the privacy policy says the app includes an optional MCP server that the user can add, in Settings, to an AI app on the Mac such as Claude or Cursor. It is off until added. Once added, that AI app can list, read and save files in Feather Drive. It runs only locally and sends nothing to the vendor. — [PRIVACY] https://featherdrive.app/privacy
- **Supported AI apps in Settings:** 1.2.1 adds Codex, Gemini CLI, GitHub Copilot CLI and VS Code next to Claude Code. — [CHANGELOG] https://featherdrive.app/changelog
- **The pages disagree on this.** The marketing pages say no MCP server is needed. The privacy policy says one ships. I read these as compatible: the folder works without any setup, and the connector is an optional extra. The connector's tool names, transport and config format are not published (UNVERIFIED).
- **Vendor advice for agents:** point an agent at a subfolder rather than the whole drive, because `grep -r` fetches every file it reads. Keep code repos local (see the tension in 4.5). Cloud-hosted agents should use Google's or Dropbox's own APIs, which only works for unencrypted files. — [AGENTS] https://featherdrive.app/ai-agents

### 4.11 End-to-end encryption (optional)

- **Off by default.** The user chooses during setup. A single setting covers all drives. — [CHANGELOG] https://featherdrive.app/changelog ; [HOME] https://featherdrive.app/
- **Keys:** a random 256-bit master key is generated on the Mac. The user's passphrase is stretched with Argon2id (64 MiB, 3 passes, random salt) and wraps one copy. A 24-word BIP39 recovery key wraps a second copy. The wrapped copies are stored in the drive so a new Mac can unlock. The unwrapped keys are kept in the Keychain. — [SECURITY] https://featherdrive.app/security
- **Files:** each file has its own key, wrapped by the master key, stored in a file header. Content is encrypted with AES-256-GCM in 4 MiB segments, each with its own nonce and tag and with its position and an "is last" flag bound in. Names and original sizes are encrypted too. — [SECURITY] https://featherdrive.app/security
- **The user must save the recovery key** before continuing. If both the passphrase and the recovery key are lost, the data is unrecoverable. — [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms
- **Key file:** stored at the top of the cloud folder (`.fd-meta` on Google/Dropbox, "Feather Drive Key" on SFTP). — [HOME] https://featherdrive.app/
- **No off switch yet.** A per-drive toggle is promised. For now, turning encryption off is a manual procedure: copy the files out, remove the drive, delete the ciphertext and the key file. — [HOME] https://featherdrive.app/
- **Threat model stated by the vendor:** protects against the storage provider or server operator. It does not protect against malware on an unlocked Mac or against link recipients. Sizes and timing are roughly visible. — [SECURITY] https://featherdrive.app/security

### 4.12 Settings (everything I could find mentioned)

| Setting / area | Source |
|---|---|
| Setup checklist (connect cloud → encryption → turn on drive) | [CHANGELOG] https://featherdrive.app/changelog |
| License: paste key (Settings → License) | [HOME] https://featherdrive.app/ |
| Accounts: add multiple, rename each folder, remove a drive, sign out (deletes tokens and local cache) | [CHANGELOG] https://featherdrive.app/changelog ; [HOME] https://featherdrive.app/ ; [PRIVACY] https://featherdrive.app/privacy |
| SFTP servers: add/remove (host, user, key or password) | [CHANGELOG] https://featherdrive.app/changelog ; [PRIVACY] https://featherdrive.app/privacy |
| Clear cache | [PRIVACY] https://featherdrive.app/privacy |
| AI apps: add the MCP connector to Claude Code / Codex / Gemini CLI / Copilot CLI / VS Code | [CHANGELOG] https://featherdrive.app/changelog ; [PRIVACY] https://featherdrive.app/privacy |
| General → share anonymous usage stats (on/off) | [PRIVACY] https://featherdrive.app/privacy |
| Hide from Dock (in the palette) | [CHANGELOG] https://featherdrive.app/changelog |
| Send feedback (by email, with attachments) | [PRIVACY] https://featherdrive.app/privacy |
| Encryption on/off per drive | promised, not shipped: [HOME] https://featherdrive.app/ |
| Cache size, read-ahead, bandwidth limits, launch at login | not mentioned (UNVERIFIED) |

## 5. Pricing: free vs paid

| | Trial | 1 month | Lifetime | Monthly auto-renew |
|---|---|---|---|---|
| Price | free | $4.99 (₹299 in India) | $19.99 (₹1,299 in India), shown as a "launch price"; the regular price didn't render (UNVERIFIED) | not stated; "where it's offered" |
| Length | 3 days | 30 days, no renewal | forever, with free 1.x updates | renews monthly by card or UPI until cancelled |
| Macs | — | 1 | up to 3 | 1 |
| Features | everything | everything | everything, including E2E encryption | everything |
| Source | [HOME] https://featherdrive.app/ | [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms | [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms | [TERMS] https://featherdrive.app/terms ; cancel page https://featherdrive.app/cancel (not read) |

- **There is no free tier, only the trial.** Every paid plan has every feature. The plans differ only in duration and number of Macs. — [HOME] https://featherdrive.app/
- **After a trial or plan ends:** files keep opening for 7 more days. After that, opening unencrypted files and adding or changing files need a license. Encrypted files always open. — [CHANGELOG] https://featherdrive.app/changelog ; [TERMS] https://featherdrive.app/terms
- **Checkout** goes through Razorpay (cards, UPI and more). The key arrives by email and unlocks the trial install without a reinstall. There is an "email me my key again" option. — [HOME] https://featherdrive.app/ ; [TERMS] https://featherdrive.app/terms
- **Refunds:** within 2 days of purchase, after which the refunded key stops working. — [TERMS] https://featherdrive.app/terms. An older search-engine snippet said 14 days, so the policy has changed. The current page says 2 days.
- **Promotions:** a creator offer (50% off the lifetime license at 5,000 organic views, 75% at 15,000+) ends 2026-11-27. A giveaway has ended. — [HOME] https://featherdrive.app/ ; [PRIVACY] https://featherdrive.app/privacy

## 6. What the vendor's own backend appears to be used for

The vendor says no server of theirs receives, stores or relays user files or cloud tokens. — [PRIVACY] https://featherdrive.app/privacy ; [ABOUT] https://featherdrive.app/about. Things that do touch the vendor or its processors:

| Purpose | What is sent or stored | Source |
|---|---|---|
| License activation and device counting | license key, a one-way hash of the Mac's hardware ID, and the Mac's name, checked against the per-key Mac limit (3 / 1) | [PRIVACY] https://featherdrive.app/privacy |
| Purchase records | email, license key, Razorpay payment/order IDs; for monthly plans, the subscription ID and paid-until date | [PRIVACY] https://featherdrive.app/privacy |
| License email, "email me my key again", "email me the link" | email (the download-link address is kept only to rate-limit to once a day) | [PRIVACY] https://featherdrive.app/privacy ; [HOME] https://featherdrive.app/ |
| App downloads | served from the vendor's own server | [PRIVACY] https://featherdrive.app/privacy |
| Share link pages | web pages for share links; for encrypted links the key stays in the `#` fragment | [TERMS] https://featherdrive.app/terms ; [SECURITY] https://featherdrive.app/security |
| Infrastructure dependency | Cloudflare, listed among the services it relies on (probably hosting or CDN; its role is UNVERIFIED) | [TERMS] https://featherdrive.app/terms |
| In-app analytics (opt-out) | anonymous PostHog events: app open, onboarding drop-off page, days used, upload completion with size bucket, trial and license milestones, keyed by a hashed hardware ID; no file or folder names | [PRIVACY] https://featherdrive.app/privacy |
| Crash reports | "better crash reports behind the scenes" (1.0.4); the destination is not stated (UNVERIFIED) | [CHANGELOG] https://featherdrive.app/changelog |
| Website analytics | Google Analytics, with cookies only after consent; counts download clicks and checkout steps | [PRIVACY] https://featherdrive.app/privacy |
| Giveaways | email, Instagram handle, referrer, kept in a separate database that is deleted after winners get keys | [PRIVACY] https://featherdrive.app/privacy |
| Feedback | sent by email | [PRIVACY] https://featherdrive.app/privacy |

There is no OAuth token exchange on the backend: Google sign-in uses PKCE without a client secret. — [SECURITY] https://featherdrive.app/security

## 7. Comparison claims made by the vendor

The vendor's own table, "as of October 2026" — [HOME] https://featherdrive.app/. Feather Drive claims:
- It is the only one in the table that opens big files without downloading them first. — https://featherdrive.app/
- Optional end-to-end encryption. — https://featherdrive.app/
- Google, Dropbox and SFTP in one app. — https://featherdrive.app/
- A one-time price. — https://featherdrive.app/

It compares itself against Google Drive for desktop, iCloud Drive and Dropbox. All of these are vendor claims, not independently checked.

Third-party apps in the same space found in search (not evaluated):
- DriveMyMac, an FSKit-based drive app on Product Hunt: https://www.producthunt.com/products/drivemymac
- CloudMounter: https://apps.apple.com/app/id1130254674
- rclone's macOS FSKit threads: https://forum.rclone.org/t/macos-rclone-mount-with-fuse-t-via-fskit/53608 and https://forum.rclone.org/t/macfuse-fskit-backend/53037

A search-engine summary also said the vendor's blog compares against rclone, Mountain Duck, CloudMounter and ExpanDrive (UNVERIFIED, blog not read).

## 8. Third-party coverage: launch posts, reviews, demos

- **Launch:** 1.0 was the first public release on 2026-10-26. — [CHANGELOG] https://featherdrive.app/changelog. The maker is Sumit Paul, an independent developer in India with no investors. — [ABOUT] https://featherdrive.app/about
- **X:** the home page embeds nine short user posts. I did not open the X links because x.com needs a login. Their wording is therefore as shown on the vendor's page, and both their authenticity and their context are UNVERIFIED. Recurring themes: using Google Drive storage you already pay for as extra Mac storage; it works as described; a good connection is needed. Example: https://x.com/Nikhil33064989/status/2115683228699009272 ; https://x.com/AkshatSurolia/status/2115686964078977481 ; https://x.com/Ayush_095/status/2115821409259893103 (all linked from [HOME] https://featherdrive.app/). The maker's account is https://x.com/sumitp01 — [ABOUT] https://featherdrive.app/about
- **Product Hunt:** I found no Feather Drive listing in web search. The "Feather" products that came up are unrelated. Status: UNVERIFIED (none found).
- **Hacker News:** the HN search API returns no story or comment about this product; its one hit is an unrelated 2020 comment. — [HN] https://hn.algolia.com/api/v1/search?query=featherdrive
- **Reddit:** none found by web search. Reddit's search endpoint refused the request (HTTP 403). Status: UNVERIFIED.
- **YouTube / demo videos:** none found by web search. The only demo I know of is the vendor's own side-by-side video against Google Drive, linked from the home page (`/media/google-drive-vs-feather-drive.mp4`; not watched). The creator discount program suggests user videos exist on Instagram and similar sites (UNVERIFIED).

## 9. Notable product details worth learning from

These are generic engineering ideas, not their implementation.
- Scoped cloud permissions (`drive.file`, Dropbox app folder) as a privacy feature, plus an explicit, picker-driven "bring existing files in" path for content outside that scope. — [PRIVACY] https://featherdrive.app/privacy
- The drive stays hidden until the encryption decision is made, so plaintext can't leak. — [CHANGELOG] https://featherdrive.app/changelog
- Cache eviction that tells working-set files apart from one-off thumbnail and preview reads. — [CHANGELOG] https://featherdrive.app/changelog
- Safe eject and quit while writes are pending, and a durable local journal before acknowledging writes. — [CHANGELOG] https://featherdrive.app/changelog
- Conflict copies named by machine and time. — [AGENTS] https://featherdrive.app/ai-agents
- Trial expiry that never locks users out of their own data. — [TERMS] https://featherdrive.app/terms

## 10. Gaps (UNVERIFIED / not found)

- Exact onboarding screens, the palette layout, and the full Settings window contents.
- MCP connector tool list, transport and config format.
- Read-cache size cap, read-ahead size, and how long freshly written files stay cached.
- Whether thumbnails and Quick Look previews prefetch content, and Spotlight indexing behaviour.
- Share-link expiry and revocation; the share-page domain.
- Apple silicon or Intel support; the minimum point release of macOS 26.
- Contents of /pricing, /press, /blog, /cancel (not read, see §11).
- Any in-app EULA. I could not check one without opening the app, which this task forbids.


## 11. Terms clauses on copying, scraping and cloning

### 11.1 What the documents say

- **Scraping and AI cloning** — [TERMS] https://featherdrive.app/terms, section "use of this site". The terms ask users not to copy or scrape the site or its share link pages, and not to run automated extraction on them. They also bar using the site or app (its content, design, artwork or code) to train AI systems, or to "prompt ai systems to reproduce or clone it". Linking and quoting short bits with credit are explicitly allowed.
- **Redistribution** — [TERMS] https://featherdrive.app/terms, section "the license". The vendor keeps all rights and asks people not to resell or redistribute modified copies.
- **Footer on every page** — [HOME] https://featherdrive.app/: the site, app, artwork and code "are not licensed for copying or for training ai".
- **Reverse engineering:** none of the pages I read has a clause that uses the words "reverse engineer", "decompile" or "disassemble". An in-app EULA may exist (UNVERIFIED, see §10).

### 11.2 What I did about it

- I fetched seven pages (/, /ai-agents, /changelog, /terms, /privacy, /security, /about) with an automated HTTP client **before** I read the scraping clause. After reading it, I made no further requests to featherdrive.app. Everything else came from search-engine results, the Hacker News API and pages on other sites.
- This spec describes **capabilities** in my own words and quotes only short attributed snippets, which the terms allow. I did not copy the vendor's text, layout, visual design, artwork, mascot, naming or code. I deliberately did not study their UI visually.

### 11.3 Decision needed from a human (not legal advice)

- The overall project ("design our own app with similar capabilities", built by an AI fleet) is close to what the clause names: prompting AI systems to "reproduce or clone it".
  - The capability itself is generic. Streaming a cloud drive into Finder on demand through a user-space file system is offered by several independent products (§7) and built on public Apple, Google and Dropbox APIs. Functional ideas are generally not protected, unlike copied text, design, artwork or code.
  - The vendor has still clearly said they object to AI-driven cloning.
- **Recommendation:**
  1. Treat the clause as a hard design constraint: our own name, brand, UI, copy and artwork; no use of their binaries, code, text or assets; nothing modelled on their screens.
  2. Base the design on platform documentation (FSKit, Google Drive API, Dropbox API, SFTP) and on first principles, not on this product.
  3. Keep the app personal-use only, as briefed.
  4. Have the project owner decide explicitly whether to continue on that basis before any build work, and do no further automated access to featherdrive.app.

---

## 12. Prioritized feature list for our own app (personal use)

This is a list of capabilities, not a copy of theirs. Personal use means no licensing, payments, trial logic or vendor telemetry.

### Must

1. **Mount cloud storage as a Finder location** (macOS user-space file system, probably FSKit on macOS 26+), with real sizes and zero bytes on disk for remote files. *(Parity with 4.5 / 4.6.)*
2. **On-demand byte-range reads** with read-ahead, so large media opens fast and plays in normal apps (QuickTime, VLC, editors). *(4.6)*
3. **A bounded local read cache** with LRU eviction that protects the working set from preview and thumbnail reads, plus a "clear cache" control. *(4.6)*
4. **Google Drive backend.** Our own OAuth client with PKCE and refresh tokens in the Keychain. Choose the scope deliberately: `drive.file` for privacy, or broader for personal convenience. *(4.2)*
5. **Writes and uploads:** copy or move into the drive to free local space. Durable local staging before acknowledging a write. Resumable chunked uploads that survive sleep and network loss. An offline write queue. *(4.7)*
6. **Remote change detection:** renames and deletes made on other devices show up in Finder. *(4.5)*
7. **Safe eject and quit** while uploads are pending (refuse with a reason, or confirm). *(4.5)*
8. **Minimal menu bar status:** connection state, upload queue with progress and cancel, and an error surface for quota or rate-limit hits. *(4.8, 4.2)*
9. **First-run guide for enabling the file system extension** in System Settings. *(4.1)*
10. **Credentials only in the Keychain.** No backend server at all. *(4.2, 6)*

### Should

1. **Dropbox backend** (app-folder or full-access scope; personal choice). *(4.3)*
2. **Multiple accounts**, each as its own named subfolder. *(2)*
3. **SFTP backend** (key or password) for NAS and VPS storage. *(2)*
4. **Global search hotkey** across connected drives, with open and reveal actions. *(4.8)*
5. **Copy a share link** for the selected file (an "anyone with link" permission on the provider). *(4.9)*
6. **Drop onto the menu bar icon to upload**, with a destination picker that remembers the last choice. *(4.8)*
7. **Storage usage per account** in the menu bar. *(4.8)*
8. **Conflict copies** named by machine and time when the same file changes on two Macs. *(4.5)*
9. **Trash safety:** deletes go to the provider's trash, never a hard delete. *(4.5)*
10. **POSIX niceties** (symlinks, chmod, fast metadata ops) so scripts and CLI tools behave. *(4.5)*

### Could

1. **Optional client-side encryption**: segmented AEAD for random access, encrypted names, passphrase plus recovery phrase, and a hidden drive until the user chooses. Use standard published constructions; their parameters are documented but not something we need to match. *(4.11)*
2. **Encrypted share links** with the key in the URL fragment. This needs some static decrypt page, which conflicts with having no backend, so it is lowest priority. *(4.9)*
3. **Import existing cloud files** through the provider's picker, moving them into the managed folder. *(4.4)*
4. **A local MCP server** exposing list, read, write and search over the mounted drive for AI apps, plus agent-friendly docs. The folder already covers most of this. *(4.10)*
5. **Read-only offline pinning** of chosen folders, which they do not offer. *(3)*
6. **Bandwidth limits and a cache-size setting**, not mentioned by them. *(4.12)*
7. **Guided in-app walkthroughs.** *(4.1)*
