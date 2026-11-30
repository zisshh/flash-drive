# FlashDrive

FlashDrive is a menu bar app for macOS that shows your cloud storage as a drive in Finder. It does
not talk to the cloud itself: it starts and watches the open-source [rclone](https://rclone.org),
which does the work. Files are listed with their real sizes but use almost no space on your Mac
until you open them.

**Status:** a personal project at version 0.1.0. The project's author uses it with Google Drive on the
built-in mode described below. It is not signed with an Apple Developer ID and not notarised by
Apple, so macOS asks you to confirm the first time you open a downloaded copy. Much of it has not
yet been tried by a person; see [Project status](#project-status).

This guide covers Google Drive on the built-in mode, the only setup that has been used so far.

## What you need

- **A Mac with Apple silicon, running macOS 26 or newer.** FlashDrive has only been used on
  macOS 27.
- **rclone 1.76.0 or newer, the official build from rclone.org.** FlashDrive does not include
  rclone; you put it on your Mac yourself ([Set up](#set-up), step 1). FlashDrive looks for it in
  these places, in this order:
  1. `/usr/local/bin/rclone`
  2. `~/bin/rclone` (a folder named `bin` in your home folder)
  3. `~/.local/bin/rclone`

  FlashDrive uses the first rclone it finds, in this order, and does not look further. If an older
  copy is in `/usr/local/bin`, replace that one, or point FlashDrive at the right copy with
  **Choose rclone…**, which also works for a copy anywhere else.
- **Not the Homebrew build of rclone.** rclone's own install page says that build "will not support
  mount any more", and FlashDrive needs mount. If it finds that build, it says "The Homebrew build of
  rclone at … can't mount drives." and does not use it.
- **A Google account.** You make your own sign-in details for FlashDrive in the Google Cloud console
  ([Set up](#set-up), step 2). FlashDrive has none of its own, and you cannot use someone else's.
- **An internet connection**, and Terminal for a few copied commands.
- **Your Mac's administrator password**, only if you put rclone in `/usr/local/bin`. Without it, use
  the `bin` folder in your home folder instead.

Optional:

- **FUSE-T.** FlashDrive can run without it, on its *experimental built-in mode*. That mode uses
  rclone's own built-in NFS server and installs nothing more (NFS is the way rclone shows the drive
  to macOS; you need not know more). FUSE-T is the route the design
  recommends, but it has never been run with FlashDrive. To try it, see
  [`docs/SETUP.md`](docs/SETUP.md), Part 2. It is free for personal, non-commercial use.

## Install

1. Get the disk image `FlashDrive-0.1.0.dmg`: a file someone sent you, or from the
   [Releases page](../../releases/latest) of the project's repository, if you can open it. If the
   Releases page has no such file, no ready-made app has been published yet. Building FlashDrive
   yourself, as in [Build from source](#build-from-source), needs Apple's developer tools and is not
   a path for someone who is not a developer; [`docs/RELEASING.md`](docs/RELEASING.md) shows how to
   make the disk image.
2. Double-click the file to open the disk image. It holds **FlashDrive**, a shortcut to your
   **Applications** folder, and this guide as **Read Me First.html**.
3. Drag **FlashDrive** onto **Applications**.
4. If you are reading this guide from the disk image, first drag **Read Me First.html** to your
   Desktop, or keep it open in your browser: the steps after this one still need it. Eject the disk
   image: in Finder's sidebar, click the eject button next to it.
5. Open **FlashDrive** from your Applications folder. FlashDrive is signed only *ad hoc* and is not
   notarised by Apple, so macOS's own check rejects a downloaded copy. The first time, macOS does not
   open it; its message says, in words like these, that Apple could not verify that FlashDrive is
   free of malware. Click **Done**, not **Move to Trash**. This happens only to a copy that macOS
   marks as downloaded (through a browser, Mail, Messages or AirDrop); a copy built on the same Mac
   opens at once, and you skip step 6.
6. Open **System Settings → Privacy & Security**. Near the bottom it names FlashDrive as blocked.
   Click **Open Anyway**, confirm with your password or Touch ID, then click **Open** in the message
   that follows.

Nobody has yet watched steps 5 and 6 on this disk image, so the words on your Mac may differ a
little. Do this only with a copy from the project's repository or from someone you trust. macOS
remembers your choice for that copy, so you do it once. A new copy, after an update, may need it again.

When FlashDrive runs, an outline drive icon appears in the menu bar. There is no Dock icon; that is
by design. Click the icon to open *the menu*. Its last four lines are **Add storage…**,
**Settings…**, **Setup checklist** and **Quit FlashDrive**.

At the first start no window opens, because rclone is not on your Mac yet. Click the icon: the menu
says "FlashDrive needs rclone, and it isn't installed." and offers **Open setup checklist**. That is
expected; go on with [Set up](#set-up). The setup checklist, **Set up FlashDrive**, opens by itself
only once FlashDrive finds rclone.

If you use an app that hides menu bar icons, check **System Settings → Menu Bar**: FlashDrive must be
allowed in the menu bar there.

## Set up

FlashDrive can stay running in the menu bar meanwhile. Do steps 1 and 2 first, in Terminal and in
your web browser. Then, in the menu, choose **Setup checklist** (step 3).

### 1. Put rclone on your Mac

Open **Terminal** (Applications → Utilities → Terminal). Copy each grey box whole, paste it into
Terminal and press Return. In these boxes, `~` means your home folder.

This downloads the newest official rclone for Apple silicon, with rclone's list of checksums, and
checks the download against that list:

```sh
mkdir -p ~/rclone-download && cd ~/rclone-download
V=$(curl -fsS https://downloads.rclone.org/version.txt | awk '{print $2}')
echo "Latest rclone is $V"
curl -fO "https://downloads.rclone.org/$V/rclone-$V-osx-arm64.zip"
curl -fO "https://downloads.rclone.org/$V/SHA256SUMS"
grep " rclone-$V-osx-arm64.zip\$" SHA256SUMS | shasum -a 256 -c -
```

The last line should read `rclone-v1.76.0-osx-arm64.zip: OK`, with that version or a newer one. If it
says anything other than `OK`, stop and run the box again.

Then put rclone where FlashDrive finds it. Choose **one** of the two boxes. Each works in the same
Terminal window or in a new one, and running it twice does no harm. If Terminal says that it cannot
find a file, run the first box again.

With an administrator password (macOS asks for it; nothing shows while you type it):

```sh
cd ~/rclone-download
V=$(ls rclone-v*-osx-arm64.zip | sed 's/^rclone-\(.*\)-osx-arm64\.zip$/\1/' | sort -V | tail -1)
unzip -o "rclone-$V-osx-arm64.zip"
sudo mkdir -p /usr/local/bin
sudo mv "rclone-$V-osx-arm64/rclone" /usr/local/bin/rclone
```

Without one, into the `bin` folder in your home folder:

```sh
cd ~/rclone-download
V=$(ls rclone-v*-osx-arm64.zip | sed 's/^rclone-\(.*\)-osx-arm64\.zip$/\1/' | sort -V | tail -1)
unzip -o "rclone-$V-osx-arm64.zip"
mkdir -p ~/bin
mv "rclone-$V-osx-arm64/rclone" ~/bin/rclone
```

Afterwards you can move the `rclone-download` folder from your home folder to the Trash.

Why Terminal and not the browser: a file downloaded with `curl` is not marked by macOS as coming from
the internet, so macOS does not block it. If you download rclone with a browser instead, FlashDrive's
checklist says "macOS has quarantined rclone at …" and offers **Run it for me**.
[`docs/SETUP.md`](docs/SETUP.md), Part 1, also shows how to check rclone's signature, which needs an
extra tool.

### 2. Make your own Google sign-in details

FlashDrive signs in to Google with a client ID and secret that you create for yourself, and that
only you use. This follows
[`docs/SETUP.md`](docs/SETUP.md), Part 3, which has the reasons and sources for each step.

The steps use Google's *Personal mode*. A Personal-mode project works only for the Google account
that creates it. It needs no review by Google, no test users, and its sign-in does not run out after
7 days. The choice is permanent for that project.

1. In your browser, sign in to Google with **the account whose Google Drive you want in Finder**.
2. Open the Personal mode page of the Google Cloud console:
   https://console.cloud.google.com/auth/overview/personal
3. Let it create a new project (its default name is `personal-mode-app`), or choose
   **Create a new project**.
4. For **Application type**, choose **Desktop app**.
5. Leave **Use this client for an AI-powered agent** unticked. Accept the Terms of Service and click
   **Continue**.
6. The window **OAuth client created** shows a **Client ID** and a **Client secret**. Copy both into a
   safe place, such as a password manager, or click **Download JSON**. Google shows the whole secret
   only once. Do not send them to anyone.
7. Switch on the Google Drive API. Make sure your new project is selected at the top of the console.
   Go to **APIs & Services → Library**, search for **Google Drive API**, and click **Enable**.

If Personal mode is not offered to you, for example on some work or school accounts, see
[If Personal mode is not offered](#if-personal-mode-is-not-offered) below. On a work or school
account, an administrator may also have to allow Google Drive access for your app.

What these steps say about Personal mode was checked against Google's own help pages on 2026-11-29
(see [`docs/SETUP.md`](docs/SETUP.md), Part 3). The console screens themselves have been walked
through once, by the project's author; Google may have changed them since. If signing in fails
later, see [If signing in fails](#if-signing-in-fails).

#### If Personal mode is not offered

Nobody has used this route with FlashDrive yet. Follow rclone's own steps for making a client ID
instead: https://rclone.org/drive/#making-your-own-client-id. Stop once you have the client ID and
secret (and, if you publish, after **Publish app**): do not do rclone's last two steps, which give
them to `rclone config`, because FlashDrive does that in step 4 below. rclone's steps set up an
*External* app. Everything rclone needs is the same: a client ID and secret for a Desktop app, with
the Google Drive API switched on. Two things differ:

- Only accounts listed as test users can sign in. Add your own Google account under **Google Auth
  Platform → Audience**, with the button **+ Add users**.
- While the app is in *Testing*, Google ends the sign-in every 7 days. To stop that, go to **Google
  Auth Platform → Audience → Publish app**. rclone's page says that Google first wants a home page
  address and a privacy-policy address of your own. Without them the app stays in *Testing*, and
  you sign in again each week. A published app stays "unverified": you see a warning screen at
  sign-in, and it allows up to 100 users. That is fine for personal use.

Nobody has checked which message FlashDrive shows when your account is not a test user.

### 3. Prepare FlashDrive

In the menu, choose **Setup checklist**. FlashDrive looks for rclone again and shows the window
**Set up FlashDrive**:

1. Step **1. Install rclone** should be green and read "rclone 1.76.0 at …", with the place where
   you put it. If it is not green, read its sentence. To point FlashDrive at the file yourself,
   choose **Choose rclone…**; in the file chooser, press ⌘⇧G (Command-Shift-G), type the path, such
   as `/usr/local/bin/rclone`, press Return, then click **Choose rclone**. If you put rclone in place
   after this window opened, choose **Setup checklist** in the menu again; FlashDrive looks again.
2. At step **2. Install FUSE-T**, choose **Use without installing anything (experimental)**.
3. A window opens: **Use FlashDrive without installing anything?** Read its points. Two matter most:
   - "While mounted, other programs on this Mac can open your files through it without a password."
   - "It is experimental and slower."

   Click **Use without installing**. Do not press Return: the default button is **Cancel**.
4. Step 2 now reads "Skipped: using built-in NFS (experimental)", and step
   **3. Turn on the file system extension** reads "Not needed for built-in NFS (experimental)".

You can switch this mode off again under **Settings…**, where it is called "Use without installing
anything (experimental)".

### 4. Add your Google Drive

1. At step **4. Add your storage**, click **Add Google Drive**. (Or choose **Add storage…** in the
   menu.)
2. In the window **Add storage**, set **Storage** to **Google Drive**.
3. In **Name**, type the name the drive should have in Finder, at most 40 characters.
4. Paste your **Client ID** (it ends in `.apps.googleusercontent.com`) and your **Client secret**
   from step 2. Unless you followed [If Personal mode is not offered](#if-personal-mode-is-not-offered),
   ignore **Where do I get these?**: it leads to rclone's page, which takes a different route from
   this guide.
5. Click **Sign in**. Your browser opens Google's sign-in page. Sign in with **the same Google
   account** as in step 2 and allow access. Meanwhile the window reads "Waiting for you to finish in
   the browser" and shows **Open the browser again**: click it if your browser has not opened the
   page, or if you closed it. **Cancel** stops the sign-in and returns to the form; what you typed is
   kept. After 5 minutes without an answer, the sign-in gives up with "Sign-in timed out".
6. When the window says that your drive "is ready. Mount it now?", click **Mount now**.
7. macOS may ask whether FlashDrive may use the Keychain item "FlashDrive rclone config password".
   Choose **Always Allow**. FlashDrive keeps there the password that locks its saved sign-ins.

FlashDrive asks Google for access to your whole Google Drive, so the drive shows all the files in
your My Drive.

#### If signing in fails

The window shows one sentence and offers **Try again** and **Close**. **Try again** returns to the
form, with what you typed kept; click **Sign in** there to try once more.

- "The sign-in was turned down…": check that you signed in with the same Google account as in
  step 2, and that the Client ID and secret are complete. If they are, open the Google Cloud console,
  go to **Google Auth Platform → Data Access**, add `https://www.googleapis.com/auth/drive`, save,
  then click **Try again** and **Sign in**.
- "Another sign-in is still open": another sign-in is still waiting for its browser page, for
  example in another FlashDrive window or an rclone command in Terminal. Cancel it, or press
  Control-C in that Terminal window; an earlier FlashDrive sign-in otherwise holds on for up to
  5 minutes. Then click **Try again** and **Sign in**.
- If a firewall asks about rclone during the sign-in, allow it.
- If the drive's row later reads **Sign-in needed**, click **Sign in again**. If that happens about
  a week after every sign-in, your Google project is not in Personal mode; see
  [If Personal mode is not offered](#if-personal-mode-is-not-offered).

### 5. Mount the drive and open it in Finder

In the menu, the drive's row reads "Starting…" and then **Mounted · experimental**. From now on,
the drive mounts by itself whenever FlashDrive starts, even if you ejected it before you quit:
**Eject** lasts only until FlashDrive quits. If it reads **Not mounted**, click **Mount**.

1. On the drive's row, click **Open in Finder**. A Finder window opens on the drive's folder. It is
   in the folder `FlashDrive` in your home folder; **Settings…** → **Mount folder** changes that.
2. On this mode the drive has **no entry in Finder's sidebar** and no icon on the Desktop. To keep it
   one click away, drag its folder into **Favorites** in Finder's sidebar.

Using the drive:

- **Copying a file in.** Finder's copy ends when the file is on your Mac, before it has reached
  Google Drive. On this mode the upload starts about 30 seconds later. The drive's row shows the file
  under **Uploads**, "waiting … s" and then "uploading", and the menu bar icon becomes an up arrow
  with a count.
- **A new folder** is passed straight to Google Drive. There is no separate sync step.
- **Changes made elsewhere**, for example on the web, can take a while to show. **Refresh** looks for
  them. If a new file still does not show, choose **Remount**.
- **If something goes wrong**, the row says what to do. **Show log** opens the drive's technical
  log. It helps when you report a problem; you do not need to read it.

### 6. Eject and quit

- **Eject:** on the drive's row, click **Eject**. If uploads are still waiting, FlashDrive waits for
  them; the row says "Waiting for 1 upload to finish", for example, and offers **Eject now**. Files
  left waiting stay on your Mac and upload the next time you mount. The row then reads **Not
  mounted**. An eject normally takes a second or two, but can take up to about half a minute when the
  Mac is busy with other network volumes. The row may then read "Files still open" and offer
  **Force eject**, even when no file is open; it usually ends by itself a few seconds later.
- **Quit:** in the menu, choose **Quit FlashDrive**. If uploads are still waiting, a window
  **Uploads aren't finished** offers **Upload, then quit**, **Quit anyway** and **Cancel**.
  **Upload, then quit** waits up to 10 minutes; if files are still uploading then, the window says
  so and you can choose again. After **Quit anyway**, the files upload the next time FlashDrive
  mounts the drive. A quit, like an eject, can take up to about half a minute.
- FlashDrive does not start by itself when you log in. To start it, open it from your Applications
  folder. Only one FlashDrive can run for your user account; opening it again brings the running
  one to the front.

## What to expect

### Disk space on the built-in mode

- Files on the drive use no space on your Mac until you open them. Finder's Get Info may still show
  a file's full size as "on disk". The menu's "Cache …" figure for the drive is the true number.
- What you read, and about 2 MB beyond each place read, stays on your Mac for up to about a minute
  after you stop reading, even if the file is still open. Then it is given back by itself.
- Playing a whole video keeps the whole video for that minute, even if that is more than **Cache
  size** in **Settings…** (2 GB at first).
- **Keep free on disk** (5 GB at first): FlashDrive aims to keep this much free, but cannot promise
  it. On a nearly full Mac, a file being
  read can take the free space down to almost nothing, until rclone frees it and carries on. macOS may
  then warn that the disk is almost full, and other apps may fail to save at that moment.
- A file you copy in uses its full size until it has uploaded and up to about a minute has passed, or
  until you eject or quit.
- Ejecting a drive or quitting FlashDrive gives the cache back at once when nothing is left to
  upload. When an upload is still owed, the cache is kept, because it holds the only copy.
- **Free cached data after** does not apply on this mode; the time there is fixed.

**Clear cache…** on a row asks first, then ejects the drive and mounts it again. A file open from the
drive, such as a playing video, is interrupted.

### Known issues

The full list, with measurements, is in [`docs/STATUS.md`](docs/STATUS.md).

- **No sidebar entry** on the built-in mode. Use **Open in Finder**.
- **Other programs on this Mac** can open your files through the drive without a password while it
  is mounted on the built-in mode. The server it uses listens only on this Mac.
- **Many files at once are slow.** rclone answers one request at a time for the whole drive. A Finder
  folder of many videos in icon view may read several files at once; on a stand-in for a cloud drive,
  the slowest file then took about 20 seconds, and a preview opened meanwhile about 9. List view
  reads less.
- **Google Docs, Sheets and Slides files** have not been tried on this mode. They may fail to open or
  show an empty file.
- **Finder's hidden helper files** (`.DS_Store`, and names starting with `._`) stay on your Mac and
  are never uploaded. A file you copy in on purpose with such a name is not uploaded either. A copy
  may say that it could not copy tags or other Finder information.
- **No button removes a storage** in version 0.1. See [Remove](#remove).
- **After an update**, macOS may ask about the Keychain item again. Choose **Always Allow**.
- **Not tried by a person yet:** FUSE-T, macFUSE, other cloud providers, menu bar managers other
  than Bartender 7, and most of the app's windows by hand. Previews and playback of PDFs and videos
  on Google Drive have been confirmed by the project's author; how long a preview takes there has
  not been measured.

### What is stored where, and what leaves your Mac

| What | Where |
|---|---|
| Settings and the list of your storage | `~/Library/Application Support/com.example.flashdrive/` (`settings.json`, `remotes.json`) |
| Your client ID, client secret and Google's permission to reach your drive | FlashDrive's own rclone settings, encrypted, in `remotes/` in that same folder |
| The password that unlocks those settings | Your login Keychain, item "FlashDrive rclone config password" (its *Where* reads `com.example.flashdrive.rclone-config`) |
| The cache: parts of files read, and files waiting to upload | `vfs-cache/` in that same folder |
| rclone's logs, which include the names of files you use (at most 10 MB each, with 3 older copies) | `~/Library/Logs/com.example.flashdrive/` |
| FlashDrive's own error messages | The macOS log (in the Console app, search for `com.example.flashdrive`) |
| Window positions and one menu bar setting | macOS's preferences for `com.example.flashdrive` |
| The drive's folder | `~/FlashDrive/`, unless you changed **Mount folder** |

`~` is your home folder. The `Library` folder is hidden; in Finder, choose **Go → Go to Folder…** and
paste the path.

FlashDrive itself connects only to the rclone it started, on this Mac. rclone connects straight to
Google with your own sign-in details: your files, their names and your changes go to your Google
Drive. There is no FlashDrive server, and nothing is sent to the project's author or to anyone else.
The logs stay on your Mac unless you share them. The sign-in happens in your browser, on Google's
pages.

## Update

FlashDrive does not update itself.

1. In the menu, choose **Quit FlashDrive**. If **Uploads aren't finished** appears, choose **Upload,
   then quit** (it waits up to 10 minutes; see [Eject and quit](#6-eject-and-quit)).
2. Get the new disk image, as in [Install](#install), step 1: a file someone sent you, or from the
   [Releases page](../../releases/latest) of the project's repository. If there is none there, no
   new version has been published yet; ask the person who gave you FlashDrive, or, if you have the
   repository, see [Build from source](#build-from-source).
3. Open the disk image and drag **FlashDrive** onto **Applications**. Choose to replace the old copy.
4. Open it. macOS may block the new copy once more; follow [Install](#install), steps 5 and 6.
5. If macOS asks about the Keychain item "FlashDrive rclone config password", choose **Always
   Allow**.

Your settings, your storage and its sign-in are kept: they live outside the app.

To update rclone, quit FlashDrive and repeat [Set up](#set-up), step 1. The new file replaces the
old one in the same place.

## Remove

Version 0.1 cannot remove one storage from its list: there is no button for it. These steps remove
FlashDrive and everything it keeps. To keep some of your storage, remove everything, then set
FlashDrive up again and add back only what you want, with your saved client ID and secret.

1. **Let uploads finish.** Files still waiting to upload exist only in the cache, which step 4 moves
   to the Trash. Look at each drive's row in the menu:
   - If the drive is mounted, click **Eject** and let it wait for its uploads.
   - If the row reads **Not mounted** with a note that files "will upload next time you mount" it,
     the note stays until a mount has uploaded them. Click **Mount**, wait until the row shows no
     more **Uploads**, then click **Eject**.
   - If such a drive cannot mount, stop here. Copy the whole folder `vfs-cache` from
     `~/Library/Application Support/com.example.flashdrive/` to a safe place, such as an external
     disk, before step 4. Inside it, the files are stored under the storage's internal name, a short
     name made from the drive's name, not under the drive's name itself, and they are mixed with
     parts of files that were only read. Keep the whole folder.
2. Choose **Quit FlashDrive**.
3. Move **FlashDrive** from your Applications folder to the Trash.
4. In Finder, choose **Go → Go to Folder…**, and move each of these folders to the Trash:
   - `~/Library/Application Support/com.example.flashdrive` (settings, sign-ins and cache)
   - `~/Library/Logs/com.example.flashdrive` (logs)
   - `~/FlashDrive`, only if it is empty: it should hold only empty folders once every drive is
     ejected. If you changed **Mount folder**, check that folder instead.
5. Open **Keychain Access**: press ⌘-Space, type `Keychain Access` and press Return. Search for
   `FlashDrive rclone config password` and delete that item (its *Where* reads
   `com.example.flashdrive.rclone-config`). This cannot be undone: without that item, the sign-ins
   saved in the folder from step 4 can never be unlocked, even if you put that folder back from the
   Trash. To use FlashDrive again, you add your storage again with your client ID and secret.
6. Optional: forget the window positions by running `defaults delete com.example.flashdrive` in
   Terminal. An error saying that the domain was not found is fine.
7. **At Google:** open your Google Account's list of third-party apps with access to your account
   ([Google's help page](https://support.google.com/accounts/answer/13533235)), find the app you made
   in [Set up](#set-up), step 2, and remove its access. To delete the project too, open the Google
   Cloud console, go to **IAM & Admin → Manage resources**, select the project and choose **Delete**.
   Google deletes it fully after 30 days.
8. **rclone**, only if you use it for nothing else: in Finder, choose **Go → Go to Folder…**, type
   `~/bin` or, if you put it there, `/usr/local/bin`, press Return, and drag `rclone` to the Trash.
   For `/usr/local/bin`, macOS asks for your administrator password.

[`docs/SETUP.md`](docs/SETUP.md), Part 8, also undoes everything that guide sets up, including FUSE-T.

## Build from source

This part is for developers. All commands run from the repository root.

### What you need to build

- macOS 26 or later on an Apple-silicon Mac
- Xcode 26.5, the full app: the normal path. `scripts/build.sh` and `scripts/snapshots.sh` need its
  `xcodebuild`, and its bundled `swift-format` is used by `scripts/style.sh`
- `xcodegen` (generates the Xcode project) and `swiftlint`

Fallback with only the Command Line Tools (no full Xcode):
- `scripts/build-clt.sh` builds the Debug app with SwiftPM and `swiftc` into `build/clt/Debug/`, with
  the same Info.plist keys, ad-hoc signature and warnings-as-errors as the Xcode build, and
  `scripts/install.sh` uses it by itself when no full Xcode is active (it prints which build it used).
  `scripts/build-clt.sh Release` builds the Release app into `build/clt/Release/`, and
  `scripts/package-dmg.sh` packs that into the disk image ([`docs/RELEASING.md`](docs/RELEASING.md));
  `scripts/install.sh` still refuses a Release install with only the Command Line Tools.
- `scripts/test.sh`, `scripts/integration.sh` and `scripts/lint.sh` detect the Command Line Tools and add
  the settings they need (`scripts/toolchain.sh`); with Xcode active nothing changes.
- It cannot compile an asset catalog (the app's holds only an empty accent colour, which
  Xcode compiles to nothing too) or expand `#Preview` blocks (they are left out of that build).
  `scripts/build.sh`, and so `scripts/snapshots.sh`, still need Xcode: run the renderer on the
  fallback app by hand (`build/clt/Debug/FlashDrive.app/Contents/MacOS/FlashDrive --render-snapshots
  build/snapshots`). `scripts/style.sh` has not been tried with the Command Line Tools.

To run: the official rclone build, as in [Set up](#set-up). FUSE-T is optional, as above. The
integration tests need rclone too.

### Build, test, lint

```sh
scripts/check-prereqs.sh      # read-only report: rclone, FUSE runtimes, file-system extensions
scripts/bootstrap.sh          # generate FlashDrive.xcodeproj from project.yml
scripts/build.sh              # build the ad-hoc-signed app (Debug); prints its path last
scripts/build.sh Release      # same, Release configuration
scripts/build-clt.sh          # fallback without the full Xcode: Debug app in build/clt/Debug; path last
scripts/build-clt.sh Release  # same, Release app in build/clt/Release
scripts/package-dmg.sh        # Release app into build/dist/FlashDrive-<version>.dmg (docs/RELEASING.md)
scripts/install.sh            # build (Debug) and copy the app to /Applications; prints the start command
                              # (uses scripts/build-clt.sh when no full Xcode is active, and says so)
scripts/test.sh               # unit tests: no network, no rclone, no FUSE
scripts/test.sh --filter Redactor   # extra arguments go to swift test
scripts/lint.sh               # swiftlint, warnings fail the run
scripts/style.sh              # swift-format check; scripts/style.sh --fix rewrites files
scripts/readperf.sh --check   # read speed and cache use of the built-in mode's shipped flags, against
                              # a local stand-in with a cloud drive's first-byte delay; fails if too slow
                              # or if a jump starts more than 2 requests; removes its data afterwards
                              # (--keep-data keeps it)
```

`scripts/test.sh` also fails the run if the tests leave any scratch folders behind.

Integration tests run real rclone against a local folder. No cloud account is needed.

```sh
scripts/integration.sh               # rclone tests (skipped if rclone is not found)
scripts/integration.sh --fuse        # also tests that need FUSE-T with its extension on
scripts/integration.sh --keychain    # also tests that write a throwaway login-Keychain item
```

rclone is taken from `$FLASHDRIVE_RCLONE`, else a verified copy under `.tools/`, else
`/usr/local/bin/rclone`. The built app lands in `build/DerivedData/Build/Products/<configuration>/`.

### Try it without a Google account

Part 1 of [`docs/design/02-acceptance.md`](docs/design/02-acceptance.md) is a ten-minute trial that
installs nothing and touches nothing real. It uses a trial folder for the app's files, a local folder
for the storage, and the rclone copy in `.tools/`. Only a Debug build accepts the trial folder and
offers the local folder as storage.

## Project status

FlashDrive 0.1.0 is fully wired: it finds rclone, shows the setup checklist, adds storage, mounts,
uploads, ejects and quits. `scripts/test.sh` passes 878 tests in 91 suites. The owner has run the
first part of the acceptance trial by hand and uses the built-in mode on their real Google Drive,
where on 2026-11-29 they confirmed that previews and playback of PDFs and videos work. FUSE-T, a
real Google account other than the owner's, and most windows by hand are still untried. The full
status, with the test counts, the owner's trial, the defects it found and fixed, and every known
issue, is in [`docs/STATUS.md`](docs/STATUS.md).

Deliberately out of scope for v0.1: a file-system extension of its own; bundling rclone or FUSE-T;
auto-update, notarization and launch at login; SFTP, share links, conflict copies, bandwidth limits,
client-side encryption and dropping files onto the menu bar icon.

## Repository layout

| Path | What lives there |
|---|---|
| `App/` | The macOS app target: entry point, the AppKit menu bar item and its panel, the window host and the SwiftUI views |
| `FlashDriveCore/` | Swift package with all the logic and its tests; no AppKit or SwiftUI |
| `FlashDriveCore/Sources/FlashDriveCore/Interfaces/` | Every shared protocol and type (the frozen contract) |
| `FlashDriveCore/Sources/FlashDriveCore/Support/`, `Environment/`, `RC/`, `Settings/`, `Mount/`, `Remotes/`, `Credentials/`, `Telemetry/`, `Presentation/` | Implementations, one folder per area |
| `FlashDriveCore/Tests/` | Unit tests with fakes and fixtures; integration tests gated by environment variables |
| `scripts/` | Bootstrap, build, install, test, integration, lint, style and prerequisite scripts |
| `project.yml` | xcodegen spec; the generated `.xcodeproj` is not committed |
| `docs/` | Requirements, rules, setup guide, status, design and research |

`.re/`, `.tools/`, `.team/` and `build/` are local only and git-ignored.

## Docs

| Document | What it covers |
|---|---|
| [`docs/STATUS.md`](docs/STATUS.md) | Where the project stands: what is built and proven, the owner's trial, every known issue |
| [`docs/REQUIREMENTS.md`](docs/REQUIREMENTS.md) | The owner's requirements in their own words, and how each is covered |
| [`docs/CLEAN-ROOM.md`](docs/CLEAN-ROOM.md) | The rules this project follows; read it first |
| [`docs/SETUP.md`](docs/SETUP.md) | Setting up the Mac by hand: rclone, FUSE-T, your own Google client, smoke test, undo |
| [`docs/RELEASING.md`](docs/RELEASING.md) | Making the disk image, publishing it, and what its ad-hoc signature means at the first open |
| [`docs/design/00-environment.md`](docs/design/00-environment.md) | Whether this Mac's toolchain can build, sign and run the app |
| [`docs/design/01-architecture.md`](docs/design/01-architecture.md) | Architecture, module design, tests, slice plan and manual steps for v0.1; the order of the steps done by hand is in section 10 |
| [`docs/design/02-acceptance.md`](docs/design/02-acceptance.md) | The owner's acceptance guide: a ten-minute try, then every manual check with a result line |
| [`docs/research/01-product.md`](docs/research/01-product.md) | Public product research and the feature list v0.1 is measured against |
| [`docs/research/03-fskit-platform.md`](docs/research/03-fskit-platform.md) | Apple's user-space file-system platform as a possible base |
| [`docs/research/04-cloud-apis.md`](docs/research/04-cloud-apis.md) | Brief on the cloud storage APIs and their sign-in rules |
| [`docs/research/05-mount-options.md`](docs/research/05-mount-options.md) | Ways to show cloud storage in Finder, and the route chosen |
| [`docs/research/06-rclone-probe.md`](docs/research/06-rclone-probe.md) | What the official rclone binary actually did when run on this Mac |

FlashDrive is written from scratch under clean-room rules ([`docs/CLEAN-ROOM.md`](docs/CLEAN-ROOM.md)).

## Acknowledgements

- **[rclone](https://rclone.org)** (MIT licence) is the engine. FlashDrive drives the official
  binary; it does not bundle or modify it.
- **[FUSE-T](https://github.com/macos-fuse-t/fuse-t)** is the recommended file-system runtime. It is free for
  personal, non-commercial use, and you install it yourself.
- **[macFUSE](https://github.com/macfuse/macfuse)** is another file-system runtime that you may
  install yourself instead of FUSE-T. Its licence allows personal use; it may not be bundled with
  commercial software without written permission.
