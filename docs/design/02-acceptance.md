# 02 — FlashDrive v0.1: the owner's acceptance guide

This is the guide promised in section 9 (slice S10) of `docs/design/01-architecture.md`. Follow it from top to bottom. It has six parts:

1. **Try it in ten minutes.** Nothing gets installed and nothing real is touched. A trial folder stands in for your home folder, and a folder inside it stands in for Google Drive.
2. **The one-time setup** for the real thing: rclone, FUSE-T and your own Google sign-in details.
3. **Your four requirements (R1–R4)**, checked one by one against your real Google Drive.
4. **The remaining manual checks** (M-3 … M-26), grouped by theme.
5. **What to send back**, so that made-up test data can be replaced with real lines.
6. **What the automated tests have already proven**, and what they have not.

## How to read this guide

- **Commands.** You can copy every grey box whole and paste it into **Terminal** (Applications → Utilities → Terminal). Unless a step says otherwise, run the commands from the top folder of your FlashDrive checkout, the folder that holds `README.md`. If you are not sure where you are, go there first with `cd YOUR_CHECKOUT_FOLDER`. One way to do that: type `cd `, drag the folder from Finder into Terminal, then press Return.
- **Placeholders.** A word in capitals that starts with `YOUR_`, such as `YOUR_LARGE_FILE`, stands for one of your own values. Replace it before you press Return. `docs/SETUP.md` uses the same rule.
- **TO CONFIRM.** This marks a point that the code alone cannot settle. Only someone using the running app can see it. Write down what you see.
- **Recording results.** Each check ends with a result line. Fill it in here, or in a copy of this file:
  `Result: [ ] pass  [ ] fail   Notes: …`
- **Words used below.**
  - *The drive* is the volume FlashDrive shows in Finder. Normally it sits in the folder `~/FlashDrive`, under the name you gave it.
  - *The menu* is the panel that opens when you click FlashDrive's icon in the menu bar. Its last four lines are *Add storage…*, *Settings…*, *Setup checklist* and *Quit FlashDrive*.
  - *The setup checklist* is the window **Set up FlashDrive**. Choose *Setup checklist* in the menu to open it.
  - *FUSE-T* is the free add-on that the recommended route uses to show the drive in Finder.
  - *The experimental built-in mode* means "Use without installing anything (experimental)". Instead of FUSE-T, it uses rclone's own built-in NFS server. It is slower, and while it is on, other programs on this Mac can read the drive without a password (design §4.6, §6.3).

---

## Part 1 — Try it in ten minutes (nothing to install, nothing real touched)

This part shows the whole app working before you set anything up for real. Three stand-ins keep it apart from everything real:

- **A trial folder, `FlashDrive-trial`, stands in for your home folder.** It sits inside your home folder. For this run, FlashDrive keeps all of its own files there: its settings, its list of storage, rclone's settings, its logs, its cache and the folder the drive appears in. The password that locks rclone's settings is kept in a plain file inside the trial folder, not in the Keychain.
- **The folder `FlashDrive-trial/test-storage` stands in for Google Drive.**
- **The experimental built-in mode stands in for FUSE-T.**

FlashDrive uses the copy of rclone that is already in this checkout's `.tools` folder. You choose it inside the app, so you download nothing, install nothing and need no admin password.

**What this trial does not exercise:** it uses no Google account and no Keychain, and runs only on the experimental built-in mode, so Google Drive, the Keychain and FUSE-T are left for Parts 2 and 3.

**What you need:** the build tools listed under "What you need to build" in `README.md` (section "Build from source"): Xcode, `xcodegen` and `swiftlint`, or only the Command Line Tools with the fallback in Step 1.1. A Mac that already builds FlashDrive has them.

### Step 1.1 — Build the app

```sh
scripts/build.sh
```

**Should happen:**
- The build output scrolls by, then `verify: ok`.
- The last line is the path of the built app, `build/DerivedData/Build/Products/Debug/FlashDrive.app`.

This is the Debug build, which the trial needs. Only a Debug build accepts the trial folder. A Release build (`scripts/build.sh Release`) always uses your real home folder and the Keychain.

**If Xcode is not installed** (`scripts/build.sh` fails because `xcodebuild` requires Xcode, and `xcode-select -p` prints `/Library/Developer/CommandLineTools`), use the fallback, which needs only the Command Line Tools:

```sh
scripts/build-clt.sh
```

It ends the same way, with `verify: ok` and the app's path, `build/clt/Debug/FlashDrive.app`; use that path wherever this guide says `build/DerivedData/Build/Products/Debug/FlashDrive.app`. `scripts/install.sh` below picks the fallback by itself when Xcode is missing.

### If you use a menu bar manager such as Bartender

In the first trial, FlashDrive's icon could not be used inside Bartender 7 on macOS 27, and it worked once Bartender was quit. Running the copy in `/Applications` did not fix it. With Bartender 7.0.1, the icon showed as a blank space in the Bartender Bar. A click showed the real drive icon for a moment, then it vanished, and no menu opened.

So the menu bar item has been rebuilt: it is now the kind of item that menu bar managers are built for, with its own menu panel (design §6.1). Public sources still advise running an app from `/Applications` while a menu bar manager hides items (`docs/research/11-menu-bar-managers.md`, §2.2).

**Passed on 2026-11-28.** You installed the rebuilt item with `scripts/install.sh` (the Command Line Tools build), started the copy in `/Applications` with the trial command below on macOS 27, started the same Bartender 7 as in the first trial fourteen seconds later, clicked the item with Bartender running, and reported that it now works. FlashDrive's log of that run agrees: the item ran in the default plain-click mode (`mode=plain target/action`), and every click before and after Bartender started opened the menu panel. The other way of opening (step 2 below) was never turned on, so it is still untested under a manager, and it is not needed. No other menu bar manager has been tried. Repeat this check after any rebuild: run `scripts/install.sh` again and use the steps below.

So if you use a menu bar manager, put the app in `/Applications` and start that copy in Step 1.4 instead:

```sh
scripts/install.sh
```

It builds the Debug app, copies it to `/Applications/FlashDrive.app`, checks the copy's signature and prints the start command. For the trial that command is:

```sh
FLASHDRIVE_HOME="$HOME/FlashDrive-trial" /Applications/FlashDrive.app/Contents/MacOS/FlashDrive --dev-local-storage
```

- It needs no administrator password. If `/Applications` can't be written, it stops and changes nothing.
- It refuses while FlashDrive is running from `/Applications`. Quit FlashDrive first.
- Run it again after every rebuild, so the copy in `/Applications` is the new one.
- Also check **System Settings → Menu Bar**: FlashDrive must be allowed in the menu bar there.

If the icon still can't be used inside the manager, try these, in this order:

1. **Place the item first.** The rebuilt item has a new name for the manager. After the update it may come back as a new item, possibly filed under Hidden or in another section, and the place you gave it before is gone. Open the manager's settings, find FlashDrive, and put it where you want it, then try again. A hidden item that works can look like one that is still broken.
2. **Try the other way of opening.** By default the item opens its menu from an ordinary click only. A second way, macOS 27's own "expanded interface session" for menu bar items, can be turned on without a rebuild. Quit FlashDrive, run this, and start FlashDrive again:

   ```sh
   defaults write com.example.flashdrive StatusItemUsesSession -bool true
   ```

   To go back to the default, quit FlashDrive, run the next line, and start it again:

   ```sh
   defaults delete com.example.flashdrive StatusItemUsesSession
   ```

   The log tells which way is on: `status item ready: mode=…` (the log command is under "If something looks wrong" below). Note in your report which way worked, or that neither did.

### Step 1.2 — Check that the copy of rclone is there

```sh
ls -l .tools/rclone/rclone-v1.76.0-osx-arm64/rclone
(cd .tools/rclone && grep " rclone-v1.76.0-osx-arm64.zip\$" SHA256SUMS | shasum -a 256 -c -)
```

**Should happen:**
- The first line lists the file: about 89 MB, starting `-rwxr-xr-x`.
- The second prints `rclone-v1.76.0-osx-arm64.zip: OK`. This means the zip the copy was unpacked from matches rclone's published list of checksums.

If `ls` says `No such file or directory`, your checkout has no `.tools` folder. That folder is kept out of git, so a fresh clone does not have it. Go to "If the copy of rclone is missing" at the end of this part, then come back to Step 1.3.

Now put the copy's full path on the clipboard. You will paste it in Step 1.5:

```sh
printf '%s' "$PWD/.tools/rclone/rclone-v1.76.0-osx-arm64/rclone" | pbcopy
```

### Step 1.3 — Make the trial folder and the stand-in storage

```sh
mkdir -p "$HOME/FlashDrive-trial/test-storage"
echo "hello from the stand-in storage" > "$HOME/FlashDrive-trial/test-storage/hello.txt"
ls -la "$HOME/FlashDrive-trial/test-storage"
```

**Should happen:** `ls` lists `hello.txt`.

### Step 1.4 — Start FlashDrive on the trial folder

First make sure FlashDrive is not already running. If its icon is in the menu bar, open the menu and choose *Quit FlashDrive*. Only one FlashDrive can run at a time for your user account on this Mac, and that includes a trial copy and a normal copy. Starting a second one only brings the first one to the front, and then the second one stops, even when both are started at the same moment. Your trial would quietly be the other copy.

Then, from the checkout folder:

```sh
FLASHDRIVE_HOME="$HOME/FlashDrive-trial" build/DerivedData/Build/Products/Debug/FlashDrive.app/Contents/MacOS/FlashDrive --dev-local-storage
```

`FLASHDRIVE_HOME=…` points FlashDrive at the trial folder. `--dev-local-storage` adds the choice *Local folder (testing)* to *Add storage*. If you use a menu bar manager such as Bartender, start the copy in `/Applications` instead, with the command under "If you use a menu bar manager such as Bartender" above.

**Should happen:**
- Terminal shows no new prompt while FlashDrive runs, and may print a few lines. Leave this window open. The prompt comes back when you quit FlashDrive in Step 1.9.
- An outline drive icon appears in the menu bar. No Dock icon appears; that is by design.
- The setup checklist, **Set up FlashDrive**, opens in front by itself. The review found a start-up ordering problem that could stop it from opening. That is now fixed in code: if the app is not ready to open windows yet, it holds the checklist back and opens it as soon as it can. **TO CONFIRM:** nobody has seen this in the running app yet. If it does not open, please report it; see "If something looks wrong" below.

### Step 1.5 — Point FlashDrive at the copy of rclone

In **Set up FlashDrive**:

1. Step **1. Install rclone** reads "rclone isn't installed. Download the official build from rclone.org, or choose where your copy is." Choose **Choose rclone…**.
   - If step 1 shows a different sentence, it still has a **Choose rclone…** button, so use that.
   - If step 1 is already green, this Mac has a working rclone in `/usr/local/bin`. You can skip to Step 1.6.
2. A file chooser opens. Its button reads **Choose rclone**. The `.tools` folder is hidden, so press **⌘⇧G** (Command-Shift-G). Press **⌘V** to paste the path from Step 1.2, press Return, then click **Choose rclone**.
3. Step 1 turns green: "rclone 1.76.0 at …/.tools/rclone/rclone-v1.76.0-osx-arm64/rclone". This choice is saved only in the trial folder.

### Step 1.6 — Turn on the experimental built-in mode

1. At step **2. Install FUSE-T**, choose **Use without installing anything (experimental)**.
2. A small window opens: **Use FlashDrive without installing anything?** Read its seven points. Two of them matter most:
   - "While mounted, other programs on this Mac can open your files through it without a password."
   - "In this mode, FlashDrive keeps Finder's hidden helper files (.DS_Store and names starting with ._) on this Mac and never uploads them. They are discarded with the cache once nothing else is waiting to upload; ones already on your storage are left alone. This mode itself cannot keep tags and other Finder information on files you copy in, so a copy may say that it could not copy them."

   One more says where you will find the drive: "In this mode, the drive has no entry in Finder's sidebar or on the Desktop. Open it with “Open in Finder” in the FlashDrive menu; you can drag its folder into the sidebar's Favorites."

   Click **Use without installing**. Do not press Return: the default button is *Cancel*.
3. Now:
   - Step 2 reads "Skipped: using built-in NFS (experimental)".
   - Step **3. Turn on the file system extension** reads "Not needed for built-in NFS (experimental)".
   - Step **4. Add your storage** is open.
   - Step **5. Mount it** waits for step 4.

The same switch is in *Settings…* as "Use without installing anything (experimental)". Like everything else in this trial, it is saved only in the trial folder.

**What *Settings…* says about the cache.** Under *Cache size*, *Keep free on disk* and *Free cached data after* there are three grey lines. With this switch on, as in the trial, they read:
1. "Without FUSE-T or macFUSE, the built-in mode keeps what you read and a little beyond it for up to about a minute after you stop reading, even if the file is still open; “Free cached data after” does not apply to it. Playing a whole video keeps all of it for that time, even above the cache size, and a file being read can take the disk below “Keep free on disk”: on a nearly full Mac, down to almost nothing free until rclone frees it and carries on."
2. "With either installed, the parts you open are kept until 15 minutes unused, and a large file playing can briefly go over the cache size."
3. "Ejecting a drive or quitting FlashDrive gives the cache back at once when nothing is left to upload."

With the switch off (the normal FUSE-T setup of Part 3), the first two lines read instead "Only the parts of files you open are kept, and they are freed by themselves after 15 minutes unused." and "Cache size is a limit FlashDrive aims for: while a large file plays, the cache can briefly go over it." The third line is the same. "15 minutes" follows *Free cached data after*. On the built-in mode that setting does not apply, as line 1 says: the time there is fixed. Opening *Settings…* is optional here; if you do, close it with *Cancel*.

If step 2 was already green ("FUSE-T … is installed." or "Using macFUSE …"), this Mac already has a FUSE runtime. FlashDrive prefers it, so it does not offer the built-in choice. The trial then runs on that runtime instead. Carry on, and if step 3 turns red, follow Part 2, item 2.

### Step 1.7 — Add the stand-in storage and mount it

1. Click the FlashDrive icon and choose **Add storage…**. The **Add Google Drive** button at checklist step 4 opens the same window; you pick the kind of storage inside it.
2. In the window **Add storage**, set **Storage** to **Local folder (testing)**.
3. In **Name**, type `Test Drive`.
4. Next to **Folder**, click **Choose…**. In the chooser, press **⌘⇧G**, type `~/FlashDrive-trial/test-storage` and press Return. Then click **Use this folder**. The folder's path now shows next to *Folder*.
5. Click **Add**. The window says "Test Drive is ready. Mount it now?" Click **Mount now**.

No Keychain question appears, because in the trial the password is kept in the trial folder.

**Should happen:**
- In the menu, the **Test Drive** row's chip changes from "Starting…" to **Mounted · experimental**.
- The line under it starts with "Local folder ·" and names the folder `…/FlashDrive-trial/FlashDrive/Test Drive`. It may also give a used-of-total figure, which here is your Mac's own disk.
- Its buttons are *Open in Finder*, *Refresh*, *Eject*, *Remount* and *Clear cache…*.
- The menu-bar icon turns into a filled drive.
- Checklist step 5 reads "Test Drive is mounted."
- Finder's sidebar gets **no** new entry (in particular no **localhost**), and no drive icon appears on the Desktop. On this mode the drive is reached through its folder, with *Open in Finder* (Step 1.8).

### Step 1.8 — Use the drive in Finder

1. On the **Test Drive** row, click **Open in Finder**. A Finder window opens on the drive's folder, `…/FlashDrive-trial/FlashDrive/Test Drive`, and you should see `hello.txt`. This is the way into the drive on this mode: it has no entry in Finder's sidebar.
   - Optional: to keep it one click away, drag the **Test Drive** folder (from its parent folder, `…/FlashDrive-trial/FlashDrive`) into **Favorites** in Finder's sidebar.
2. Make a new folder (**File → New Folder**) and name it `made-in-finder`.
3. Drag any small file from your Desktop into that Finder window.
4. Open the menu. The row now shows **Uploads (1)**. Open it: the file says "waiting … s", then "uploading". While the upload waits, the menu-bar icon is an up arrow with a count.

Then check what reached the stand-in storage:

```sh
ls -la "$HOME/FlashDrive-trial/test-storage"
```

**Should happen:**
- `made-in-finder` is there at once. There is no separate sync step: this is R2 in miniature.
- The dragged file appears about 30 seconds after the copy ends: this is R3 in miniature. Uploads wait 30 seconds on the experimental mode and 5 seconds on FUSE-T.
- You should **not** see `.DS_Store` or files whose names start with `._`. These are Finder's hidden helper files; on this mode FlashDrive keeps them on this Mac and never uploads them, as the consent window said. Check M-22 finds out how Finder behaves, and checks FUSE-T too.

**Report it** if Finder's sidebar shows a **localhost** entry while the drive is mounted: on this mode the drive should have no sidebar entry at all (see "If something looks wrong"). A sidebar entry under the drive's own name is expected only on FUSE-T; check M-2 tests that case.

**Optional — quitting while an upload waits:**
1. Drag one more file onto the drive.
2. At once, choose *Quit FlashDrive*. A window **Uploads aren't finished** opens, with *Upload, then quit*, *Quit anyway* and *Cancel*.
3. Choose **Cancel**. FlashDrive keeps running.

**Optional — R4 in miniature:** to watch the disk use while a large file is read on this mode, do "See it for yourself during the trial" in Part 3, R4, now, then come back to Step 1.9.

### Step 1.9 — Eject, quit, and check that nothing is left behind

1. On the **Test Drive** row, choose **Eject**.
   - If an upload is still waiting, the chip reads "Ejecting (1 left) · experimental", with "Waiting for 1 upload to finish" and an *Eject now* button. (On this mode every chip ends in "· experimental" while rclone is running.)
   - Then it reads **Not mounted**, with no "· experimental": with rclone stopped, the row is on no mode at all.
   - An eject normally takes a second or two, but can take up to about half a minute when the Mac is busy with other network volumes. If it takes more than 10 seconds, the row reads "Files still open" with *Force eject*, even when nothing is open; it usually ends by itself a few seconds later. Note it in your report if it happens.
2. Look at the cache in the trial folder (one command):

```sh
du -sh "$HOME/FlashDrive-trial/Library/Application Support/com.example.flashdrive/vfs-cache"
```

   **Should happen:** it prints `0B` (at most a few KB), followed by the folder's path. Once nothing is left to upload, *Eject* gives the drive's cache back by itself, a moment after the drive unmounts. You do not need *Clear cache…*.
3. In the menu, choose **Quit FlashDrive**. The Terminal prompt comes back. Quitting gives back the cache of every drive with nothing left to upload, in the same way. Like an eject, a quit normally takes a second or two, but can take up to about half a minute when the Mac is busy with other network volumes: FlashDrive waits until the drive is really unmounted before it ends.
4. Check:

```sh
mount | grep -c FlashDrive-trial
ls "$HOME/FlashDrive-trial/test-storage"
du -sh "$HOME/FlashDrive-trial/Library/Application Support/com.example.flashdrive/vfs-cache"
```

**Should happen:**
- The first line prints `0`, which means nothing is still mounted.
- The second lists `hello.txt`, `made-in-finder` and the file or files you dragged in.
- The third prints `0B` again: no cached data is left in the trial folder after eject and quit.
- One exception, by design: if you quit with **Quit anyway** while an upload was still waiting, that file's cached copy is kept, because it is the only copy. It uploads once the drive is mounted again, and the space comes back after that.

**Result of the ten-minute try:**
`Result: [ ] pass  [ ] fail   Notes:`

**Afterwards.** The test storage and every trial setting live only in the trial folder. A normal start of FlashDrive, without `FLASHDRIVE_HOME`, never sees them, so there is nothing to undo in the app. (v0.1 has no button for removing storage, and none is needed here.)

When you no longer want the trial, drag the `FlashDrive-trial` folder from your home folder to the Trash. Do this only after Step 1.9 printed `0`. The folder holds the trial's password in a plain file, which locks only the trial's own settings.

Part 2 starts FlashDrive normally, so it begins with the experimental mode off and no rclone chosen.

### If the copy of rclone is missing

Only needed if Step 1.2 found no `.tools` folder. This downloads one file, the official rclone, into the trial folder's own `bin` folder. It does not install anything. While the trial folder is in use, FlashDrive looks in that `bin` folder by itself, so there is nothing to choose in Step 1.5.

```sh
mkdir -p "$HOME/FlashDrive-trial/download" "$HOME/FlashDrive-trial/bin" && cd "$HOME/FlashDrive-trial/download"
V=$(curl -fsS https://downloads.rclone.org/version.txt | awk '{print $2}')
echo "Latest rclone is $V"
curl -fO "https://downloads.rclone.org/$V/rclone-$V-osx-arm64.zip"
curl -fO "https://downloads.rclone.org/$V/SHA256SUMS"
grep " rclone-$V-osx-arm64.zip\$" SHA256SUMS | shasum -a 256 -c -
```

**Should happen:**
- `Latest rclone is v1.76.0` (or newer), then two download lines.
- Then `rclone-v1.76.0-osx-arm64.zip: OK`. If that last line says anything other than `OK`, stop and download again. (`docs/SETUP.md` Step 1.2 explains this check.)

Then, in the same Terminal window, because it needs the `V` set above:

```sh
unzip -o "rclone-$V-osx-arm64.zip"
mv "rclone-$V-osx-arm64/rclone" "$HOME/FlashDrive-trial/bin/rclone"
ls -l "$HOME/FlashDrive-trial/bin/rclone"
```

**Should happen:** `ls` lists the file, starting `-rwxr-xr-x`.

Go back to your checkout (`cd YOUR_CHECKOUT_FOLDER`) and carry on at Step 1.3. In Step 1.5, step 1 should already be green, naming `…/FlashDrive-trial/bin/rclone`. If it names `/usr/local/bin/rclone` instead, that copy was found first. That is fine as long as step 1 is green.

### If something looks wrong

- **The Terminal prompt came back at once and no new icon appeared.** Another FlashDrive was running, so it was brought to the front instead. Choose *Quit FlashDrive* in its menu, then run Step 1.4 again.
- **The icon cannot be used while a menu bar manager is running** (it works once Bartender or a similar app is quit).
  - Running from `/Applications` alone did not fix this in the first trial. The item has been rebuilt since, and on 2026-11-28 the rebuilt item worked inside Bartender 7; make sure you run a build that includes that change, from `/Applications`, as "If you use a menu bar manager such as Bartender" above explains.
  - Check that FlashDrive is allowed in **System Settings → Menu Bar**.
  - What should happen now: the drive icon shows in the manager's bar (not a blank space), one click opens the FlashDrive menu under it, and a second click, Escape or a click elsewhere closes it.
  - Try the two steps under "If you use a menu bar manager such as Bartender" above: place the item first, then the other way of opening.
  - If it still can't be used, write down what you see: whether the icon is shown at all, whether a click does nothing, and whether the menu flashes or opens somewhere else. Also note where you clicked it: in the menu bar or in the manager's own bar.
  - Then, within five minutes, copy what FlashDrive logged about the menu into a file and keep it for the report: `log show --last 5m --predicate 'subsystem == "com.example.flashdrive" AND category == "menubar"' > ~/Desktop/flashdrive-menubar.log`. It says whether your click reached FlashDrive, which way the menu was asked to open, and where it was placed.
- **Terminal says `no such file or directory` for the app.** Either you are not in the checkout folder, or the build is missing. Run `cd YOUR_CHECKOUT_FOLDER`, then Step 1.1.
- **The setup checklist did not open by itself.** Click the icon and choose *Setup checklist* in the menu, then carry on. Please note that it did not open by itself; it is worth reporting.
  - The app opens it only once per run, only while a step is still open, and only after it has looked for rclone.
  - Windows are opened by the app itself from launch, so the checklist no longer waits for the menu-bar icon. A checklist asked for before that is held back and opened once windows can open; that is tested in code, but this start-up path has never been watched by a person.
- **A window opens behind other windows, or ⌘V does not paste into it.** Click the FlashDrive icon, then click the window. Write it down under check M-15.
- **There is no *Local folder (testing)* in *Add storage*.** FlashDrive was started without `--dev-local-storage`, or an older FlashDrive was still running. Quit it and repeat Step 1.4 exactly.
- **Step 1 stays red after *Choose rclone…*.** Read its sentence:
  - If it says the file is quarantined, choose *Run it for me*, or *Copy command* and run that in Terminal.
  - If it says rclone won't run, or is too old, the wrong file was chosen. Choose again: the file named `rclone` inside `rclone-v1.76.0-osx-arm64`.
- **The row says "Setup needed".** A checklist step is still open. Choose *Open setup checklist*.
- **The row says "Folder isn't empty" or "Can't use the mount folder".** Something is in the way at `FlashDrive-trial/FlashDrive/Test Drive`. Look with *Open in Finder* where it is offered, then choose *Retry*.
- **The row says "Error" or "Retrying in … s".** Choose *Show log*, which opens the drive's activity window with its recent errors. In the trial, the full logs are in `~/FlashDrive-trial/Library/Logs/com.example.flashdrive/`. Part 5 explains what to send.
- **The consent window and *Uploads aren't finished* open as small separate windows, not attached to another window.** That is by design: a menu-bar app has no main window to attach them to. Closing *Uploads aren't finished* counts as *Cancel*.
- **Quitting seems to take a while.** FlashDrive finishes waiting uploads first. *Uploads aren't finished* offers *Quit anyway*: the files then upload the next time the drive mounts. With nothing left to upload, a quit or an eject can still take up to about half a minute when the Mac is busy with other network volumes, because macOS is slow to let go of the drive; that is expected.
- **Finder's sidebar shows a *localhost* entry while Test Drive is mounted.** This mode is meant to hide it, so please report it (Part 5). Do not drop files onto that entry or onto its listing under *Network*: Finder refuses with "Modifying "localhost" requires an administrator name and password". Use *Open in Finder* on the row instead. Then run `mount | grep FlashDrive-trial` and copy the line it prints into your report: its list in brackets should include `nobrowse`.
- **`mount | grep -c FlashDrive-trial` prints more than `0`.** Wait ten seconds and run it again. If it still prints more than `0`, do not move the trial folder to the Trash. Run Step 1.4 again and quit once more: at every start, FlashDrive cleans up mounts left over from an earlier run.
- **The `du` command in Step 1.9 prints more than a few KB.** Wait a minute and run it again: the cache is given back just after the drive has unmounted. If the figure stays, write it down, and run this to see what FlashDrive decided about the cache (it names the storage by its internal ID only):

```sh
/usr/bin/log show --last 30m --style compact --predicate 'subsystem == "com.example.flashdrive" AND category == "cache"'
```

  A line such as "Cache of … given back after eject: … bytes." is the normal case. "Cache of … kept at quit: 1 upload pending." means an upload was still owed, so the cache was kept on purpose. Send any other line back (Part 5).

### After installing the rebuilt menu bar item: checks only you can do

The menu bar item and the windows were rebuilt (design §6.1). The automated tests can't see these, so please go through them once with the Debug build from `/Applications`, and note any that fails.

Status on 2026-11-28: the item works inside Bartender (passed, see "If you use a menu bar manager such as Bartender" above). The FlashDrive log of that run also listed the main menu: macOS supplied the app menu, Edit (Undo, Redo, Cut, Copy, Paste, Select All), View and Window, without Close, and FlashDrive added Close. **Steps 1 to 11 below are still open: nobody has done them by hand yet.** That includes closing a window to cancel (steps 2, 6 and 7), ⌘W and pasting into a text field by hand (step 3), reopening from the Finder (step 9) and windows coming back where you left them (step 11). The hand-over when a second copy is started (Step 1.4) is also still open, and so are the other way of opening under a menu bar manager, any manager other than Bartender, a build with the full Xcode, and, as before, a real Google account, the Keychain and FUSE-T.

1. **Start it.** The setup checklist opens by itself, in front, and the menu bar icon is there.
2. **Close the checklist with the red button.** The icon stays and FlashDrive keeps running.
3. **Add storage.** Click into the client ID field and press ⌘V: it pastes. Try ⌘A, ⌘C and ⌘Z too. Then press ⌘W: the window closes (M-15).
4. **Settings.** Paste a path into the rclone field and press Escape: Settings closes without saving. Open it again from the menu: it shows the saved values, not your edit.
5. **Settings → built-in mode on.** The consent window opens in front. Close it with the red button: the switch stays off. Do it again and confirm: the switch is on.
6. **Clear cache on a drive.** Close the window with the red button: nothing is cleared. Open it again: the question is back. Choose *Cancel*: nothing happens. Choose *Clear cache*: it clears once.
7. **Quit with an upload waiting.** Close *Uploads aren't finished* with the red button: FlashDrive keeps running. Quit again: the window must come back (if nothing happens, Force Quit and report it). Then choose *Cancel*, quit again and choose *Quit anyway*: it quits.
8. ***Show log* on a row.** The activity window opens, grows to fit its content, and closes with the red button.
9. **With FlashDrive running, double-click `/Applications/FlashDrive.app`.** The setup checklist should appear if a step is still open, otherwise the FlashDrive menu. An empty "Settings" window is a bug.
10. **Press ⌘, while a FlashDrive window (not the menu) is in front.** Nothing should open.
11. **Move a window, close it and open it again.** It comes back where you left it.

Then save what FlashDrive logged, and send it with your notes (it lists the main menu's commands and how the menu was opened):

```sh
log show --last 10m --predicate 'subsystem == "com.example.flashdrive"' > ~/Desktop/flashdrive-shell.log
```

---

## Part 2 — The one-time setup (summary)

The long form, with every command, check and undo step, is `docs/SETUP.md`. The order once the app exists is section 10 of `docs/design/01-architecture.md`. In short:

1. **Install the official rclone** (SETUP Part 1). The checklist expects the official build, not Homebrew's, which cannot mount. The `.tools` copy chosen in Part 1 was saved only in the trial folder. A normal start looks in the usual places again: `/usr/local/bin/rclone`, `~/bin/rclone`, then `~/.local/bin/rclone` (design §3.1). You can also point to a copy yourself, under *Settings…* → *rclone* → *Choose…*, then *Save*.
2. **Install FUSE-T and switch on its file-system extension** (SETUP Part 2). FUSE-T is free for personal, non-commercial use. Open `fuse-t.app` once, then go to **System Settings → General → Login Items & Extensions**, click **By Category**, and switch FUSE-T on under **File System Extensions**. If you cannot switch it on, FlashDrive offers *Use FUSE-T's NFS mode instead* at checklist step 3.
3. **Create your own Google sign-in details** (SETUP Part 3): a project in Personal mode with a **Desktop app** OAuth client and the Google Drive API switched on. Keep the Client ID and Client secret at hand. Never put them in a file in this checkout, a chat or git.
4. **(Optional) Dropbox** (SETUP Part 4): your own app, with the redirect address `http://localhost:53682/`, and its App key and App secret.
5. **(Optional) The smoke test** (SETUP Part 6) proves rclone and FUSE-T work before FlashDrive is involved. **If you ran it, delete that test remote before signing in inside FlashDrive**, as SETUP Step 6.5 explains; its sign-in token is stored unencrypted. Do not revoke the app's access in your Google account afterwards, because FlashDrive uses the same sign-in details.
6. **Install and open FlashDrive** without the developer option. `scripts/install.sh` builds the app and puts the copy in `/Applications`. It works without Xcode: with only the Command Line Tools it builds with `scripts/build-clt.sh` and says so.

```sh
scripts/install.sh
open /Applications/FlashDrive.app
```

7. **In the setup checklist:** steps 1–3 should be green. The experimental mode is off at a normal start, because Part 1 saved it only in the trial folder. Then choose *Add storage…* with *Storage* set to *Google Drive*, paste the Client ID and Client secret, choose *Sign in*, finish in the browser, and choose *Mount now*.
8. **Keychain:** if macOS asks about "com.example.flashdrive.rclone-config", choose **Always Allow**. Expect the question again after each rebuild (check M-8).

`Result (setup done): [ ] pass  [ ] fail   Notes:`

---

## Part 3 — Your four requirements

**Before you start:** FUSE-T is installed with its extension on, the experimental mode is off, and your Google Drive is mounted from the menu. In the commands below, `YOUR_DRIVE_NAME` is the display name you gave your Google Drive in *Add storage*, so the drive is the folder `~/FlashDrive/YOUR_DRIVE_NAME`.

### R1 — The drive appears in Finder (checks M-1 and M-2)

> "i want that particular drive in my finder"

**What to do**
1. Before mounting, note the size of FlashDrive's cache folder:

```sh
du -sh "$HOME/Library/Application Support/com.example.flashdrive/vfs-cache"
```

2. Mount your Google Drive from the menu (or check it shows *Mounted*).
3. Open Finder. Look at the sidebar, and open `~/FlashDrive/YOUR_DRIVE_NAME` (**Go → Go to Folder…**).
4. Pick three files you know and compare their sizes in Finder (**File → Get Info**) with the sizes at drive.google.com.
5. Browse a few folders without opening any file. Then run the `du` command from step 1 again.
6. Compare the used/total figure on the drive's row in the menu with Google's storage page (https://drive.google.com/settings/storage).

**What should happen**
- The volume appears in Finder with your display name, **not** "localhost" (M-2).
- File sizes match drive.google.com (M-1).
- The cache folder stays at about zero until you open a file (M-1).
- The used/total figure matches Google's figure, which counts Gmail and Photos too.

**Write down**
- The name shown in Finder's sidebar, and where in the sidebar it appears (M-2).
- Both `du` figures.
- The used/total figure from the menu and from Google's page.

`Result R1 / M-1: [ ] pass  [ ] fail   Notes:`
`Result M-2: [ ] pass  [ ] fail   Sidebar shows:`

### R2 — A folder made on the drive is made on Google Drive (check M-18)

> "the moment i create a folder on that drive on my mac, it should also create a folder on the google drive"

**What to do**
1. Open the drive in Finder.
2. Choose **File → New Folder** and name it `FlashDrive R2 test`.
3. Open https://drive.google.com in your browser and look for the folder. Reload the page if needed.
4. Inside the new folder, make a second folder, `inner`, and check again.

**What should happen**
- Both folders appear at drive.google.com within a few seconds. There is no separate sync step to start.

**Write down**
- Roughly how many seconds each took to show up.

`Result R2 / M-18: [ ] pass  [ ] fail   Notes:`

### R3 — A file dropped on the drive uploads to Google Drive (check M-19)

> "if i drag and drop a particular file onto that drive on my mac it should directly upload it to the google drive"

**What to do**
1. Pick a file on your Desktop of a few megabytes, for example a photo or a PDF. Note its size in Finder (**Get Info**).
2. Drag it from the Desktop onto the drive in Finder.
3. Open the menu straight away and watch the drive's upload list.
4. When the menu shows it done, find the file at drive.google.com and compare its size.

**What should happen**
- Finder's copy finishes quickly: that is the moment the file is staged in FlashDrive's local cache, **before** the upload ends. This is expected (`docs/REQUIREMENTS.md`, R3).
- The menu shows the file waiting (for about 5 seconds on FUSE-T), then uploading with a progress bar, then gone from the list.
- The file then appears at drive.google.com with the same size.

**Write down**
- The seconds from the end of Finder's copy to "done" in the menu.
- The size at drive.google.com.
- Whether anything else appeared at drive.google.com, such as `.DS_Store` or a file starting with `._` (see M-22).

`Result R3 / M-19: [ ] pass  [ ] fail   Notes:`

### R4 — Almost no disk space used, and given back after use (checks M-4 and the R4 playback check)

> "i dont want it to even show any disk space ... when i watch the video and it's completed, what will happen to the space? will it get cleared"

FlashDrive's defaults for this are: a cache of at most 2 GB, cached pieces removed about 15 minutes after their last use, and at least 5 GB of the Mac's disk kept free. All three are in *Settings…* (*Cache size*, *Free cached data after*, *Keep free on disk*).

**How the two kinds of mount differ.** The experimental built-in mode (*Use without installing anything*) keeps what you read on the Mac, and about 2 MB beyond each place read, **for up to about a minute after you stop reading**, also when the file is still open but idle; that time is fixed and does not follow *Free cached data after*. Playing a whole video keeps the whole video for that time, even above the cache size, and a file being read can take the disk below *Keep free on disk* (see the honest behaviour below). Until 2026-11-28 this mode kept nothing at all while reading, but on a real cloud drive that made every small read a new download, so previews and playback did not work (`docs/research/12-read-performance-built-in-mode.md`, section 6). FUSE-T, the recommended route, keeps the parts you read for 15 minutes, as described below. *Settings…* says the same in the three grey lines under the cache settings (their exact words are in Part 1, Step 1.6).

**On every route, the cache is given back after use.** When you eject a drive and nothing is left to upload, FlashDrive deletes that drive's cache a moment after it has unmounted. Quitting does the same for every drive, and so does the next start, for anything an earlier run left behind. You do not need to press *Clear cache…*. When an upload is still owed (for example after *Quit anyway*, or *Eject now*), the cache is kept on purpose, because it holds the only copy; it is given back after the file has uploaded and the drive is ejected or FlashDrive quits.

**Previews and playback passed on your Google Drive on 2026-11-29.** At 23:48 on 2026-11-28 you installed the build of main at the merge of fix/readmany with `scripts/install.sh` (the Command Line Tools build). The installed program was checked to be byte-identical to that build, and the drive's rclone runs the built-in mode with exactly `--vfs-cache-mode full --vfs-cache-max-age 30s --vfs-read-ahead 2M --buffer-size 0`, on macOS 27. Shortly after midnight you reported "the videos and pdfs are playing": previews and playback of PDF and video files on your real Google Drive work. On the build before, Finder showed the spinning wheel and a preview of a PDF or an MP4 never showed. This is the first time the read fix was tried on Google Drive; every figure below comes from a stand-in or a local folder. At 00:18, with the drive mounted and nothing being read, the cache folder held 16 KB in all, so nothing read earlier was still kept. **The rest of R4 / M-4 is still open:** how long a preview takes to appear (step 3), the disk used while a video plays and how soon it is given back (steps 4 to 6), the Google Docs, Sheets and Slides files (step 8), and a folder of videos in icon view against list view (step 9). So are M-22 on the built-in mode (whether any new `.DS_Store` or `._` file appears at drive.google.com, and Finder's message when a tagged file is copied) and its App Nap column. You have asked what the disk use while reading means and been answered; whether you accept it is still yours to say.

**What has been measured already.** These figures are from `docs/research/09-cache-footprint.md` and from the automated tests. They were measured with rclone 1.76.0 on the experimental built-in mode, a local folder and no Google account. Nothing has been measured on FUSE-T.
- **The built-in mode as it works now, against a stand-in for a cloud drive** that waits 1.2 seconds before the first byte of every request (research 12, section 6): a 200 KB file opened in 1.24 s, each jump in a 300 MB video took 1.24 to 1.31 s when one file was read at a time, and 20 MB in order ran at 6.8 MB/s. The streaming mode it replaced took 15.8 s for the small file and 17 to 39 s per jump. A preview (start, end, middle, 20 MB in order) kept 21 MB on the Mac, 25 MB since the mode reads 2 MB ahead; playing the whole video kept all 300 MB. With nothing pressed, it was given back 35 to 51 s after the last read.
- **The same, on every test run** (Part 6, I7): reading 16 MB of a 320 MB file kept 16 MB while the file was open (20 MB since the mode reads 2 MB ahead), and the cache was back to 0 KB 58 seconds after closing: that is the 30-second age at work. Reading the whole file with the cache limit lowered to 64 MB kept all 320 MB, above the limit, and it was given back 29 seconds after closing, at the first clean-up after reading stopped, because it was over the 64 MB limit: that shows the limit, not the age. A drained eject gave the cache back 1.5 seconds after *Eject* was chosen; quitting gave it back before the quit finished. Folders and copied files still worked, and the copies arrived identical.
- **Given back after eject and quit** (Part 6, the end-to-end test): after a drained eject the drive's cache folders were deleted (720,896 bytes in one run). After *Quit anyway* with one upload owed, the cache was kept at quit and at the next start; the file then uploaded, and the cache was given back at the final quit (311,296 bytes).
- **Caching, as FUSE-T still works:** the table below. These runs used the built-in mode with the 15-minute cache, before it changed. To finish in time, the "free after" time was set to 2 minutes instead of the shipped 15.

| What was read | Space used on the Mac | When it was given back |
|---|---|---|
| The first tenth of the 5 GB file | 593 MB | By itself, about 2 minutes after the last read (the 2-minute test setting). With the shipped 15 minutes, expect about 15 minutes; that figure is worked out, not measured |
| 50 MB at the start and 50 MB in the middle | 262 MB. The 2.87 GB in between was never fetched | The same way, about 2 minutes after the last read |
| The whole file, start to end, at about video speed | It grew with playback up to **5.00 GB, the whole file**. The 2 GB limit did **not** hold while the file was being played | By itself, **19 seconds after playback stopped reading**. It stayed at zero for the 5 minutes that were watched |
| The whole file, with the old defaults (10 GB, 30 days) | 5.00 GB | **Not given back**: still there 5 minutes after closing, and still there after rclone stopped |

Two more measured facts:
- On this mode, Finder's "on disk" figure always shows the file's full size, whether nothing is cached or 593 MB is. The app's own cache figure is the true number.
- One extra rclone setting kept a full play within 0.12 GB of the 2 GB limit, in both of the runs that tried it. Its cost on a real cloud drive has not been measured, so it is not switched on yet.

**The honest current behaviour:** on the built-in mode, what you read, and about 2 MB beyond each place read, stays on the Mac for up to about a minute after you stop reading (also while the file is open but idle), up to the whole file, even above the cache size. *Keep free on disk* does not protect a file while it is being read: on a nearly full Mac, playing a video can take the disk down to almost nothing free, until rclone frees that file and carries on (a test left 3.7 MB free, and playback continued); macOS may warn that the disk is almost full, and other apps' saves may fail at that moment. With several files read at once (a Finder folder of videos in icon view may do that), each can still take about 20 seconds on a stand-in for a cloud drive (it was up to 88 seconds before the built-in mode read 2 MB ahead), and a preview opened meanwhile waits behind them (about 9 seconds); rclone answers one request at a time for the whole drive, and that is not fixed. A file you copy in uses its size until it has uploaded and aged out, or until you eject or quit, whichever comes first. On FUSE-T, a full play of a file larger than the cache limit can take up to the file's size on your Mac until playback stops; the space is then given back by itself, without you pressing anything. Nothing about the FUSE-T route has been measured yet. There, the space may be given back when the file is closed rather than when reading stops; that is worked out, not tested.

**See it for yourself during the trial (Part 1, optional).** This needs no Google account, and it reads a large file on the built-in mode while you watch the disk use. Do it between Step 1.8 and Step 1.9.
1. Make a 1 GB test file in the stand-in storage. It is created sparse, so it takes almost no real disk space there:

```sh
mkfile -n 1g "$HOME/FlashDrive-trial/test-storage/big-test-file"
```

2. The drive only notices a file made outside it after a few minutes, so in the menu choose **Eject** on the **Test Drive** row, wait for "Not mounted", then choose **Mount**.
3. Read the whole file through the drive, while the cache size is shown every two seconds:

```sh
cat "$HOME/FlashDrive-trial/FlashDrive/Test Drive/big-test-file" > /dev/null & for i in 1 2 3 4 5 6 7 8 9 10; do du -sh "$HOME/FlashDrive-trial/Library/Application Support/com.example.flashdrive/vfs-cache"; sleep 2; done; wait
```

**Should happen:** the figures grow while the file is read, because this mode keeps what is read for up to about a minute after it was read: they can reach the whole 1 GB. That is expected, not a fail. If the read is still running after the ten lines, the prompt comes back when it ends.

4. When the prompt is back, wait one and a half minutes without touching anything, then show the cache size again:

```sh
sleep 90; du -sh "$HOME/FlashDrive-trial/Library/Application Support/com.example.flashdrive/vfs-cache"
```

**Should happen:** it prints `0B`, or at most a few KB: the space was given back by itself, within about a minute after the read ended. A figure still near 1 GB is a fail; write it down. The menu's cache figure should be back near zero too. Leave `big-test-file` where it is if you like; it goes with the trial folder.

**What to do**
1. Pick a large video already in your Google Drive, ideally bigger than 2 GB. Note its size. In the commands, `YOUR_LARGE_FILE` is its path inside the drive.
2. Note the cache figure on the menu ("Cache … of …") and the cache folder size:

```sh
du -sh "$HOME/Library/Application Support/com.example.flashdrive/vfs-cache"
```

3. Double-click the video on the drive. Note how long it takes to start. Skip forward a few times.
4. While it plays, check the menu's cache figure and run the `du` command again, two or three times. On the built-in mode, also watch the Mac's free space during a long play, especially if the disk is nearly full (in a second Terminal window; stop it with Control-C):

```sh
while true; do df -h "$HOME" | tail -1; sleep 5; done
```
5. Close the video. Run the `du` command again at once, and note the menu's figure.
6. Wait without touching the file: **2 minutes on the built-in mode**, 20 minutes on FUSE-T (15 minutes for the age limit, plus a little for the cache check). Do not press *Clear cache*. Then check both figures again.
7. Optional, from Terminal: read only the first 100 MB of the file, then look at the cache:

```sh
dd if="$HOME/FlashDrive/YOUR_DRIVE_NAME/YOUR_LARGE_FILE" of=/dev/null bs=1m count=100
du -sh "$HOME/Library/Application Support/com.example.flashdrive/vfs-cache"
```

8. On the built-in mode only: double-click one Google Doc and one Google Sheet on the drive (a Slides file too, if you have one). Note whether each opens, shows an empty file, or gives an error. This has not been tested anywhere.
9. On the built-in mode only: open a Finder folder that holds many videos (ten or more) in icon view, and press the space bar on one of them while the icons are still appearing. Then show the same folder in list view.
10. Make sure the menu shows no upload waiting, then choose *Eject* on the drive's row. When it reads *Not mounted*, run the `du` command from step 2 once more. Mount the drive again afterwards if you want to carry on with Part 4.

**What should happen**
- Playback starts before the whole file has downloaded, and seeking works without a long wait (M-4).
- **On the built-in mode:** Quick Look shows the video (you confirmed previews and playback on 2026-11-29), playback starts within a few seconds, and each jump takes about as long as the first start. The cache grows by roughly what was played; a whole video can take its full size, even above the cache size, while it plays. Within about a minute of closing it, it falls back to near zero without you pressing anything. That point decides pass or fail. The free space in step 4 can drop below *Keep free on disk* while the video plays, on a nearly full Mac to almost nothing; that is the known behaviour above, not a fail on its own, but note the lowest figure and any warning macOS showed. After the `dd` read in step 7 the cache is about 100 MB, and back near zero a minute later. A folder of videos in icon view (step 9) may still be slow: Finder reads several files at once and this mode answers one request at a time, so on a stand-in each file took about 20 seconds and a Quick Look meanwhile about 9; list view reads less. That is a known limit, not a fail on its own. Whether Google Docs, Sheets and Slides open (step 8) is unknown: they may fail or show an empty file; note what happens.
- **On FUSE-T** (this and the next two points): if you watch only part of the video, the cache grows by roughly what was played, plus about 80 MB read ahead, and never by the whole file.
- If you watch a video larger than 2 GB from start to end, the cache can grow up to the video's size while it plays. This is the current, known behaviour described above, and on its own it is not a fail. Note the highest figure you see.
- After you close the file and wait, the cache falls back to near zero **without you pressing anything**. This is the line that decides pass or fail.
- After the `dd` read, the cache grew by about 100 MB plus the read-ahead (under 200 MB in all), not by the file's full size.
- **On both:** when you eject the drive with nothing left to upload, the `du` figure drops to about zero within a minute of the row reading *Not mounted*, without *Clear cache…*. The same happens when you quit FlashDrive.

**Write down**
- The video's size and how long it took to start.
- Every cache figure, with the time: before, during (2–3 readings, and the highest you saw), just after closing, after the wait in step 6, and after the eject in step 10. Note both the menu's figure and the `du` figure.
- On the built-in mode: the lowest free space you saw in step 4, any warning macOS showed, and what each Google Doc, Sheet or Slides file did in step 8.
- On the built-in mode, for step 9: how many videos the folder holds, how long the icons took to appear, how long the Quick Look took, and whether list view was quicker.
- Which mode the drive was mounted with (FUSE-T or the built-in mode), whether you watched the whole video or only part of it, and whether playback stuttered or jumps were slow.
- Finder's Get Info "on disk" figure for the video, for information only: the design does not control it, and the app's own cache figure is the true number (`docs/REQUIREMENTS.md`, R4).

`Result R4 / M-4: [ ] pass  [ ] fail   Notes:`

---

## Part 4 — The remaining manual checks

Same shape as Part 3. The check numbers are those of section 8.3 of `docs/design/01-architecture.md`.

### Theme A — Runtimes and the setup checklist

#### M-3 — The extension switched off, then on again

**What to do**
1. Eject the drive and quit FlashDrive.
2. In **System Settings → General → Login Items & Extensions → By Category → File System Extensions**, switch FUSE-T **off**.
3. Open FlashDrive and open the setup checklist.
4. At step 3, choose *Open System Settings* and see whether it opens the right pane.
5. Copy whatever error text step 3 shows.
6. Switch FUSE-T back **on**, then choose *Check again*.
7. Optional, from Terminal, for the exact message: run the probe test with the extension off. It prints the probe's log.

```sh
pluginkit -m -v -p com.apple.fskit.fsmodule
FLASHDRIVE_FUSE_EXTENSION=off scripts/integration.sh --fuse
```

**What should happen**
- With the extension off, step 3 turns red. With it on again and *Check again*, it turns green.
- *Open System Settings* opens the Login Items & Extensions pane (the link itself has never been tried, design §11).

**Write down**
- Whether step 3 went red. **If it did not**, the error text is exactly what is needed: the app's list of words that mean "extension disabled" is a guess, never seen from a real FUSE-T (design §3.2).
- The error text from step 3, and the probe log lines from the optional command.
- The FUSE-T line from `pluginkit`, including its bundle ID.

`Result M-3: [ ] pass  [ ] fail   Notes:`

#### M-3b — FUSE-T's NFS mode

**What to do**
1. With the extension still **off** (from M-3, before switching it back on), choose *Use FUSE-T's NFS mode instead* at checklist step 3.
2. Repeat R1 / M-1 (Part 3) and M-6 (Theme C) on this route.

**What should happen**
- The drive mounts without the extension. macOS may ask you to allow **Network Volumes** for FlashDrive (SETUP Step 2.5).

**Write down**
- Any macOS prompt, word for word.
- The results of M-1 and M-6 on this route.

`Result M-3b: [ ] pass  [ ] fail   Notes:`

#### M-10 — The macFUSE fallback (optional)

**What to do**
1. Install macFUSE 5.5 and switch on its file-system extension the same way as FUSE-T's (design §10, H9).
2. In *Settings…*, set the runtime to macFUSE, save, and remount.
3. Repeat M-1, M-4 and M-6 on this route.

**What should happen**
- All three behave as on FUSE-T. A 2025 report said reads and writes failed on this backend, which is why this check exists (design §4.5).

**Write down**
- The result of each repeated check.

`Result M-10: [ ] pass  [ ] fail  [ ] skipped   Notes:`

### Theme B — Cache and disk space

#### M-5 — A small cache, then *Clear cache*

**What to do**
1. In *Settings…*, set *Cache size* to 1 GB and save. Remount if asked.
2. Open, or read with `dd`, about 2 GB of different files on the drive.
3. Watch the menu's cache figure for a few minutes.
4. Make sure no upload is waiting, then choose *Clear cache…* on the drive's row. A small window asks first. Press *Cancel*.
5. Choose *Clear cache…* again, and this time press *Clear cache* in the window.
6. Set *Cache size* back to 2 GB.

**What should happen**
- On FUSE-T, the cache settles near 1 GB, not 2 GB. (On the built-in mode reading keeps nothing, so the figure stays near zero.)
- *Clear cache…* asks first. The window's title reads "Remove SIZE of downloaded copies from this Mac?", where SIZE is the drive's own cache figure (with one drive, the menu's cache line). Below it: "FlashDrive will eject YOUR_DRIVE_NAME and mount it again, so any file open from it, such as a playing video, will be interrupted. Your files stay in YOUR_DRIVE_NAME and download again when opened." *Cancel* is the highlighted button, so Return cancels.
- After *Cancel* (or closing the window) nothing happens: the drive stays mounted and the figure does not change.
- After *Clear cache*, the drive is ejected, its cache is emptied and it is mounted again. Afterwards the figure is near zero.
- If an upload is still waiting, *Clear cache…* does not ask; it refuses at once with "YOUR_DRIVE_NAME still has 1 file to upload. Clear the cache once they're uploaded." (with your drive's name and the real count; design §7, F16).
**Write down**
- The cache figures before, during and after.

`Result M-5: [ ] pass  [ ] fail   Notes:`

### Theme C — Uploads, network, sleep, quit and eject

#### M-6 — Many files, no network, and quitting mid-upload

**What to do**
1. Copy 20 files (a few MB each) onto the drive.
2. Straight away, switch Wi-Fi off (or unplug the network cable).
3. Look at the menu: the drive should say *Offline*, and the upload list should show retries.
4. Switch the network back on, and wait until all 20 are uploaded.
5. Copy 5 more files. While they are uploading, choose *Quit FlashDrive*. In the quit sheet, choose **Upload, then quit**.
6. Open FlashDrive again. Copy 5 more files, and while they upload, quit again, this time with **Quit anyway**.
7. Open FlashDrive again and mount the drive.

**What should happen**
- While offline, the files stay in the queue and retry; nothing is lost.
- Back online, all 20 upload.
- **Upload, then quit** shows "Uploading… N files left" and quits only when the count reaches 0.
- After **Quit anyway** and a relaunch, the 5 files upload by themselves once the drive is mounted.
- In every case, each file at drive.google.com has its full size, never 0 bytes.

**Write down**
- What the menu showed while offline.
- Any file that arrived with the wrong size.
- If you can, the exact text of any error in the menu.

`Result M-6: [ ] pass  [ ] fail   Notes:`

#### M-13 — Sleep and wake

**What to do**
1. With the drive mounted, sleep the Mac (Apple menu → Sleep) for 10 minutes.
2. Wake it, open the drive in Finder, and open a file.

**What should happen**
- The drive still works, or recovers by itself within a minute (the row may say *Reconnecting…* for a moment).

**Write down**
- What the row said after waking, and for how long.

`Result M-13: [ ] pass  [ ] fail   Notes:`

#### M-16 — Ejecting the drive from Finder

**What to do**
1. With the drive mounted on FUSE-T (the default route), eject it **in Finder** (the eject button in the sidebar), not from the menu.
2. Look at the menu row.
3. Find out whether the rclone program stopped by itself:

```sh
pgrep -lf "rclone mount"
```

4. Mount the drive again from the menu.

**What should happen**
- The row shows *Not mounted*, and FlashDrive does not remount it by itself.

**Write down**
- Whether `pgrep` printed a line (rclone still running) or nothing (it stopped).
- If you can find it, the last lines of the drive's log (see Part 5 for where logs live), including the exit code if it is shown, and any line containing `mount stopped before calling Init` after you mounted again.

`Result M-16: [ ] pass  [ ] fail   Notes:`

#### M-22 — Finder's hidden helper files on FUSE-T

On the experimental built-in mode, the filters only hide Finder's hidden helper files (`.DS_Store` and files whose names start with `._`), so FlashDrive keeps new ones on this Mac: it holds them back in the upload queue, never uploads them, and they are discarded with the cache once nothing else is waiting to upload. It does the same on FUSE-T, because a cache kept from the built-in mode can be mounted there later. Ones already on the storage are left alone. The automated tests prove that with a local folder. This mode itself refuses tags and other extended attributes on its files, so a copy may say that it could not copy them; the hold does not cause that. What Finder shows, and whether it keeps a folder's view after an eject, is not known yet. This check finds that out, and checks that none reaches the storage on FUSE-T (design §11).

**What to do**
1. Mount the drive on FUSE-T (route c1). Make a new folder on it, `FlashDrive M-22 test`.
2. Open that folder in Finder and change its view a few times (icons, list), so Finder writes a `.DS_Store`.
3. Copy into it a file that carries extra Finder information, for example a file you have given a colour tag in Finder.
4. Wait at least 30 seconds, then look at the folder at drive.google.com. Look there, not in Finder: on the drive in Finder these files are hidden either way.
5. If you used FUSE-T's NFS mode (M-3b), repeat on that route.
6. Repeat steps 1 to 4 on the built-in mode. Then close the folder's window, wait a minute, and open it again. Then eject the drive, mount it again, and open the folder once more.

**What should happen**
- Neither `.DS_Store` nor any `._…` file appears at drive.google.com.
- On the built-in mode, the copy arrives but its colour tag does not, and Finder may warn that it could not copy some information: that is expected, not a failure. Finder keeps the folder's view while the drive stays mounted, and may have forgotten it after an eject: that is the open question, not a failure.

**Write down**
- Exactly which hidden files appeared, on which route. If any did on FUSE-T, the planned fix is FUSE-T's own `noappledouble` option (SETUP §7.5), which can then be tested.
- On the built-in mode: what Finder showed when copying the tagged file (any message, word for word), whether the copied file kept its tag while mounted, and whether Finder kept the folder's view before and after the eject.
- While the drive is mounted, in Activity Monitor's Energy tab, the App Nap column (add it from View > Columns if it is not shown): whether FlashDrive reads "No". FlashDrive keeps itself out of App Nap while a drive is mounted, so its 5-second poll keeps holding these files back.

`Result M-22 (FUSE-T): [ ] pass  [ ] fail   Notes:`
`Result M-22 (FUSE-T NFS mode): [ ] pass  [ ] fail  [ ] skipped   Notes:`
`Result M-22 (built-in mode): [ ] pass  [ ] fail   View kept: [ ] yes  [ ] no   Notes:`

#### M-23 — How FUSE-T opens files, before it may stream too

FUSE-T keeps the parts you read for 15 minutes. Whether it could use a shorter-lived mode depends on how it opens files: for reading only, or for reading **and** writing, in which case a mode that does not keep reads would copy each opened file whole to the Mac. (The built-in mode streamed with nothing kept until 2026-11-28; it now keeps what is read for up to about a minute after the last read, research 12.) So FUSE-T keeps its cache until this check shows how files are opened there (design §3.6, §8.3).

**What to do**
1. Mount the drive on FUSE-T (route c1) with rclone's log at debug level. Ask the person who built the app how: it is a one-line change to `--log-level`, and the log then shows a line `OpenFile: flags=…` for every file opened.
2. In Finder, select an image and a video and press Space (Quick Look). Then open the image in Preview and the video in QuickTime Player (or the video player you use), and play the video.
3. For each of these, find its `OpenFile: flags=` lines in the log and note whether they say `O_RDONLY` (read only) or `O_RDWR` (read and write).
4. Play a video larger than the cache size from start to end, and note the cache folder's size during and after the play with the `du` command from R4. Then ask for a build that streams on FUSE-T, and repeat the play and the `du` readings. In that build, also repeat the new-folder step of M-18 and the copy step of M-19.
5. If you used FUSE-T's NFS mode (M-3b), repeat on that route.

**What should happen**
- Every Quick Look, preview and playback open says `O_RDONLY`. If any says `O_RDWR`, FUSE-T must keep its cache: write down which app did it.
- In the streaming build, the cache stays near zero during the full play, and the folder and the copy still reach Google Drive.

**Write down**
- The flags of each open, per app, and both sets of `du` readings (cache, then streaming), with the video's size.

`Result M-23 (FUSE-T): [ ] pass  [ ] fail   Notes:`
`Result M-23 (FUSE-T NFS mode): [ ] pass  [ ] fail  [ ] skipped   Notes:`

### Theme D — Changes made elsewhere, previews and deleting

#### M-7 — Quick Look and modified dates

**What to do**
1. At drive.google.com, note a file's modified date.
2. In Finder, select that file on the drive and press Space (Quick Look). Close it.
3. Watch the menu for a minute, then check the modified date at drive.google.com again.
4. In *Settings…*, switch on "Don't let previews change modified dates", save, remount, and repeat with another file.

**What should happen**
- Ideally, a preview changes nothing and uploads nothing. This check finds out whether it does.

**Write down**
- Whether the date changed and whether an upload appeared in the menu, with the setting off and on.

`Result M-7: [ ] pass  [ ] fail   Notes:`

#### M-12 — Changes made on the web

**What to do**
1. At drive.google.com, rename a file in a folder you have open in Finder on the drive. Time how long until Finder shows the new name.
2. At drive.google.com, upload a new file to that folder. Time how long until Finder shows it.
3. Make another change on the web and choose *Refresh* on the drive's row in the menu at once.
4. The tricky case: decide on a new name, for example `m12-later.txt`. In Terminal, look it up on the drive **before** it exists:

```sh
ls -l "$HOME/FlashDrive/YOUR_DRIVE_NAME/m12-later.txt"
```

   It should say "No such file". Then upload a file with that name at drive.google.com, choose *Refresh*, and run the same `ls` again. If it still says "No such file", choose *Remount* on the row and try once more.
5. If you added Dropbox, repeat steps 1–3 there.

**What should happen**
- On Google Drive, changes show within about 30 seconds; after *Refresh*, at once.
- On Dropbox, within about 6 minutes; after *Refresh*, at once.
- In step 4, if *Refresh* is not enough, *Remount* fixes it (design §7, F18).

**Write down**
- The times for steps 1–3, and whether step 4 needed *Remount*.

`Result M-12: [ ] pass  [ ] fail   Notes:`

#### M-14 — Deleting a file

**What to do**
1. Copy a throwaway file onto the drive and wait until it shows at drive.google.com.
2. In Finder, move it to the Trash (⌘⌫).
3. Look in the Mac's Trash and in Google Drive's Trash (drive.google.com → Trash).

**What should happen**
- This is an open question; there is no right answer yet.

**Write down**
- Where the file went: the Mac's Trash, Google Drive's Trash, both, or asked to delete immediately.

`Result M-14: [ ] noted   Notes:`

### Theme E — Sign-in, Keychain, errors and storage links

#### M-8 — The Keychain question after a rebuild

**What to do**
1. Quit FlashDrive. Rebuild it: `scripts/build.sh`.
2. Open it again.

**What should happen**
- macOS may ask whether FlashDrive may use "com.example.flashdrive.rclone-config". Choose **Always Allow**. Then the drive mounts.

**Write down**
- Whether the question appeared, and whether the drive mounted after *Always Allow*.

`Result M-8: [ ] pass  [ ] fail   Notes:`

#### M-9 — Signing in again after access is removed

**What to do**
1. With the drive mounted, open your Google Account (https://myaccount.google.com), go to its list of apps that have access to your account, find the OAuth client you made in SETUP Part 3, and remove its access.
2. Open a few files on the drive, or copy one onto it, so FlashDrive has to talk to Google.
3. Watch the menu.
4. Choose *Sign in again*. Do not finish in the browser yet: close the browser's sign-in page, wait half a minute, then click **Open the browser again** in the window.
5. While the window still waits, choose *Sign in again* in the menu once more.
6. Finish in the browser. Watch the window while it says "Saving".

**What should happen**
- The row shows *Sign-in needed*, and the menu-bar icon shows a warning triangle.
- At step 4 the window reads "Waiting for you to finish in the browser", with **Open the browser again** and **Cancel**. The button is still there after half a minute, and it opens Google's sign-in page again. (Changed on 2026-11-29; before, the button was gone a moment after the browser opened.)
- At step 5 the window reads "Starting sign-in…" until the first attempt has gone, then the browser step comes again. It never reads "Another sign-in is still open", and it never shows a window with only *Close*.
- At step 6, *Cancel* is greyed out while the window says "Saving".
- *Sign in again* works, the drive comes back, and anything that was waiting to upload is uploaded.
- Steps 4 to 6 are proven only by unit tests and two code reviews. **TO CONFIRM:** nobody has seen them in the running app.

**Write down**
- How long until *Sign-in needed* appeared.
- The exact error text, if the menu or the log shows one. This is one of the lines Part 5 asks for.
- At steps 4 to 6: whether the button stayed, about how long "Starting sign-in…" showed, and whether *Cancel* was greyed out during "Saving".

`Result M-9: [ ] pass  [ ] fail   Notes:`

#### M-11 — Real error lines

This is done through Part 5: send back the real log lines for the errors you met (expired sign-in from M-9; a rate limit, a full quota or a network error if they happen). Also note which wording Google used if you ever hit its daily upload limit (750 GB a day): whether the menu said *Daily upload limit* or *Rate-limited*.

`Result M-11: [ ] lines sent   Notes:`

#### M-20 — The *Manage storage* links

These links only appear when storage is full, so you may not see them in normal use.

**What to do**
1. Open these two addresses in your browser while signed in:
   - https://drive.google.com/settings/storage
   - https://www.dropbox.com/account/plan
2. If your storage is ever full, choose *Manage storage* on the row and check it opens the same page.

**What should happen**
- Each opens your signed-in storage or plan page. Neither address has been checked against the providers' own documentation yet.

**Write down**
- Whether each page opened correctly, or where it went instead.

`Result M-20: [ ] pass  [ ] fail   Notes:`

#### M-26 — The sign-in window in *Add storage*: the button, *Cancel*, "Saving" and a second sign-in

The sign-in window was changed on 2026-11-29. Unit tests and two code reviews cover it. **TO CONFIRM:** nobody has seen it in the running app.

Do this in the trial of Part 1, not on your real settings. A storage whose sign-in finishes is added to the list, and version 0.1 cannot remove one storage. In the trial it is added only to the trial folder. You need your Client ID and Client secret (SETUP Part 3).

**What to do**
1. Quit FlashDrive (*Quit FlashDrive* in the menu). Then start the trial copy as in Step 1.4. If the trial folder is new, choose the copy of rclone as in Step 1.5.
2. Choose *Add storage…*. Set **Storage** to **Google Drive**, type `Sign-in Test` in **Name**, paste your Client ID and Client secret, and click **Sign in**. Do not finish in the browser.
3. Close the browser's sign-in page. Wait half a minute. Click **Open the browser again**. Do it a second time.
4. Click **Cancel**.
5. At once click **Sign in** again.
6. This time, finish in the browser with the same Google account as your real drive. Watch the window while it says "Saving".
7. When the window says that `Sign-in Test` "is ready. Mount it now?", click **Not now**. Do not mount it.
8. Quit the trial copy. When you no longer want the trial, put the `FlashDrive-trial` folder in the Trash, as "Afterwards" in Step 1.9 says: it now also holds this sign-in. Do not remove the app's access in your Google Account: your real drive uses the same sign-in details and would need *Sign in again* (M-9).

**What should happen**
- At step 2 the window reads "Waiting for you to finish in the browser", with **Open the browser again** on the left and **Cancel** on the right.
- At step 3 the button is still there after half a minute, and each click opens Google's sign-in page again.
- At step 4 the form comes back at once, with *Storage*, *Name*, *Client ID* and *Client secret* as you typed them (the secret as dots). No red line appears, and in particular not "Sign-in stopped before the storage was saved. Try again."
- At step 5 the window reads "Starting sign-in…" for a moment, then the browser step comes again. It does not read "Another sign-in is still open". That line comes only if the cancelled rclone has not stopped within 7 seconds, which a person cannot easily make happen; the tests cover it.
- At step 6, *Cancel* is greyed out while the window says "Saving", and pressing Escape does nothing. "Saving" may show only for a moment.

**Write down**
- For each step, what the window showed, if it differed from the above. A screenshot helps (⇧⌘4, then Space, then click the window).
- About how long "Starting sign-in…" showed at step 5.
- Whether you saw "Saving", and whether *Cancel* was greyed out then.

`Result M-26: [ ] pass  [ ] fail   Notes:`

### Theme F — The app itself

#### M-15 — Pasting, and windows opening in front

**What to do**
1. Open *Add storage…*. Paste a Client ID with ⌘V into its field. Also try ⌘A, ⌘C, ⌘X and ⌘Z. Cancel without signing in.
2. Open *Settings…*, choose a custom rclone path, and try the same keys in any text field. Cancel.
3. Do steps 1–2 three times: after starting FlashDrive from Finder (double-click the app), after starting it from Terminal with `open`, and after it started at login. v0.1 has no launch-at-login setting of its own, so for the last one add it by hand under **System Settings → General → Login Items & Extensions → Open at Login**, log out and log in again.
4. Each time, check that the window opens in front of the app you were using.

**What should happen**
- All the keys work, and every window opens in front.

**Write down**
- Any key that did not work, and how FlashDrive was started.

`Result M-15: [ ] pass  [ ] fail   Notes:`

#### M-17 — Opening FlashDrive twice

**What to do**
1. With FlashDrive running, double-click the app again in Finder.
2. Quit FlashDrive. Then start two copies at the same moment, from the checkout folder in Terminal, and count them after a few seconds:

```sh
open -n build/DerivedData/Build/Products/Debug/FlashDrive.app; open -n build/DerivedData/Build/Products/Debug/FlashDrive.app
sleep 5; pgrep -x FlashDrive | wc -l
```

**What should happen**
- The running FlashDrive comes to the front. No second icon appears in the menu bar.
- After starting two at once, the count prints `1` and exactly one icon appears. FlashDrive now takes a lock for your user account before it starts any rclone, so the second copy always gives way (design §7, F19). This has been proven with three copies started at once, but never watched by a person.

`Result M-17: [ ] pass  [ ] fail   Notes:`

#### M-21 — The live menu and checklist

**What to do**
1. Render the reference pictures of every screen:

```sh
scripts/snapshots.sh
```

   They are written to the folder `build/snapshots` (light and dark).
2. Open the menu and the setup checklist in the running app, and compare them with the matching pictures (`menu-…` and `checklist-…`).

**What should happen**
- The live app looks like the pictures. Until now only the pictures have been checked, never the live app.

**Write down**
- Anything cut off, overlapping, unreadable or different from the pictures. A screenshot helps (⇧⌘4, then Space, then click the window).

`Result M-21: [ ] pass  [ ] fail   Notes:`

### Theme G — The disk image and the Release build

#### M-24 — Opening the disk image on a Mac that downloaded it

The disk image holds the Release build, signed only *ad hoc* and not notarised (`docs/RELEASING.md`). macOS treats a downloaded copy differently from one built on the same Mac. **TO CONFIRM:** nobody has watched what macOS shows at the first open. README "Install", steps 5 and 6, describes it from Apple's general behaviour.

**What to do**
1. Make the disk image (or take it from the repository's Releases page, if one has been published):

```sh
scripts/package-dmg.sh
```

   It ends with the image's path, `build/dist/FlashDrive-0.1.0.dmg`, and writes `FlashDrive-0.1.0.dmg.sha256` beside it.
2. Get the image onto a Mac the way a person who receives it would: AirDrop it to another Mac, or send it to yourself by Mail or Messages and save the attachment, or download it in a browser. A copy made only in Finder is not marked as downloaded, and macOS then asks nothing.
3. In Terminal, check that the copy is marked as downloaded (replace `YOUR_DOWNLOADED_DMG` with its path; drag the file into Terminal to type it):

```sh
xattr -p com.apple.quarantine YOUR_DOWNLOADED_DMG
```

   It should print one line. "No such xattr" means the copy is not marked; get it another way.
4. **If this is the Mac where your FlashDrive runs, do M-25's step 1 now**: quit FlashDrive first. Steps 6 to 8 put the Release build in the place of your installed copy and start it on your real settings.
5. Double-click the image. Write down any message.
6. Drag **FlashDrive** onto **Applications**. If macOS asks, choose to replace the old copy. Eject the image.
7. Open **FlashDrive** from the Applications folder. If a message appears, write down its exact words and its buttons, then click **Done**, not **Move to Trash**.
8. Open **System Settings → Privacy & Security**. Look near the bottom for FlashDrive. Click **Open Anyway**, confirm with your password or Touch ID, and write down the exact words of the message that follows and its buttons. Click **Open**.
9. Quit FlashDrive and open it again from the Applications folder.

**What should happen**
- Step 3 prints one line.
- Step 7: macOS does not open FlashDrive. Its message says, in words like these, that Apple could not verify that FlashDrive is free of malware.
- Step 8: Privacy & Security names FlashDrive as blocked, and after **Open Anyway** and **Open** FlashDrive starts: its icon appears in the menu bar.
- Step 9: FlashDrive opens with no message.

**Write down**
- macOS's exact words at steps 5, 7 and 8, with the button names. A screenshot of each helps (⇧⌘4, then Space, then click the message).
- The macOS version (Apple menu → About This Mac), whether this Mac is the one FlashDrive was built on, and how the image came to it (step 2).
- Whether anything differed from README "Install", steps 2 to 6.

`Result M-24: [ ] pass  [ ] fail   Notes:`

#### M-25 — The first start of the Release build with your existing settings

The Release build has never been started as an app by anyone; only its picture-rendering mode has run. It has the same app identifier, `com.example.flashdrive`, as the Debug copy you installed with `scripts/install.sh`, so it uses the same settings, list of storage, sign-ins, cache, logs and Keychain item. A Release build has no trial folder: it always uses your real ones.

**What to do**
1. Let any uploads finish. Then choose **Quit FlashDrive** in the menu, and wait until its icon has gone from the menu bar. Only one FlashDrive can run for your user account: if the installed copy still runs, opening the new one only brings the old one to the front.
2. Put the Release build in the Applications folder from the disk image, as in M-24, steps 5 to 8 (on this Mac, a copy that was not downloaded opens at once).
3. Open **FlashDrive** from the Applications folder.
4. If macOS asks whether FlashDrive may use "com.example.flashdrive.rclone-config", choose **Always Allow**.
5. Use it as you do every day for a while: mount your drive, *Open in Finder*, preview a PDF, play a video, copy a file onto the drive and wait until it has uploaded. Then *Eject*, quit, open FlashDrive again, and check the drive mounts.
6. Save what FlashDrive logged:

```sh
log show --last 30m --predicate 'subsystem == "com.example.flashdrive"' > ~/Desktop/flashdrive-release.log
```

7. To go back to the Debug build afterwards, quit FlashDrive and run `scripts/install.sh`.

**What should happen**
- The Keychain question may appear once, because the Release build has a new signature (as after a rebuild, M-8). After **Always Allow** it does not come again.
- Your storage is listed as before and the drive mounts on the same mode as before, without signing in again.
- The menu bar item, the menu and Finder behave as with the Debug copy, also inside Bartender.
- Previews, playback and the upload work as with the Debug copy.

**Write down**
- Whether the Keychain question appeared, and whether it came back after **Always Allow**.
- Whether the drive mounted without signing in again.
- Anything that differs from the Debug copy, however small. Send the log of step 6 with your notes; remove your own file names first (Part 5).

`Result M-25: [ ] pass  [ ] fail   Notes:`

---

## Part 5 — What to send back

Some test data in the code was written from documentation, because no real Google or Dropbox account was available during the build. Your real log lines replace it (check M-11; the list is in `FlashDriveCore/Tests/FlashDriveCoreTests/Fixtures/logs/README.md`).

**Remove secrets and personal names first.** Before you send anything:
- Delete any line or part of a line that contains a token, a password, a Client secret or App secret, or anything that looks like a long random string after `token`, `password`, `secret` or `Authorization`.
- Replace your own file and folder names with neutral ones such as `file1.pdf`, and your email address with `user@example.com`.
- FlashDrive already blanks the secrets it knows about in its own displays, but check by eye anyway.

**Where the logs are:** one file per storage, in `~/Library/Logs/com.example.flashdrive/` (*Settings… → Reveal logs* opens it). The file names are FlashDrive's internal storage IDs. To see them:

```sh
ls -l ~/Library/Logs/com.example.flashdrive/
```

**What is wanted**, if it happens to you. Each line was never seen live:

| Situation | Where it comes up | Words to search for |
|---|---|---|
| Sign-in expired or revoked | M-9 | `invalid_grant`, `token expired`, `cannot fetch token`, `expired_access_token`, `invalid_access_token` |
| Rate limit | heavy use | `rateLimitExceeded`, `userRateLimitExceeded`, `too_many_requests`, `429` |
| Google's daily upload limit | uploading more than 750 GB in a day | `uploadLimitExceeded`, `dailyLimitExceeded`, `User rate limit exceeded` |
| Storage full | a full account | `storageQuotaExceeded`, `insufficient_space`, `quotaExceeded` |
| Network lost during an upload | M-6 | `no such host`, `network is unreachable`, `i/o timeout`, `connection refused` |
| FUSE-T extension off | M-3 | the error text the checklist shows, and the probe log lines |

To pull out matching lines (replace `YOUR_STORAGE_ID` with a file name from the `ls` above, without `.log`):

```sh
grep -i -E 'invalid_grant|token expired|cannot fetch token|access_token|ratelimit|too_many_requests|429|uploadlimit|dailylimit|quota|insufficient_space|no such host|unreachable|i/o timeout|connection refused' ~/Library/Logs/com.example.flashdrive/YOUR_STORAGE_ID.log
```

**Two status snapshots from rclone**, if you are comfortable with Terminal. They are read from the running rclone while the drive is mounted. The first should be taken **while a file is uploading**, ideally just after an error. FlashDrive keeps the control port and a one-time password for it in a small file per mounted storage. That password is a secret: do not send it.

```sh
RUN="$HOME/Library/Application Support/com.example.flashdrive/run/YOUR_STORAGE_ID.json"
PORT=$(plutil -extract rcPort raw "$RUN")
RCUSER=$(plutil -extract rcUser raw "$RUN")
RCPASS=$(plutil -extract rcPassword raw "$RUN")
rclone rc --url "http://127.0.0.1:$PORT/" --user "$RCUSER" --pass "$RCPASS" core/stats
rclone rc --url "http://127.0.0.1:$PORT/" --user "$RCUSER" --pass "$RCPASS" operations/about fs=YOUR_STORAGE_ID:
```

The first prints the upload status (wanted: the parts called `lastError` and `transferring`). The second prints your Google storage figures (wanted: whether a field called `other` is present). Replace file names before sending.

**Also send back:** this file, or a copy, with the result lines filled in.

---

## Part 6 — What the automated tests have already proven

Stated plainly, as of the last merge into main:
- **A folder on the Mac stood in for the cloud.** No test has used a real Google or Dropbox account.
- **Only the experimental built-in mode** (rclone's own NFS server, route a) has mounted anything. **The recommended FUSE-T route has never run**, because FUSE-T is not installed on the build Mac; nor have FUSE-T's NFS mode or macFUSE.
- The app's screens have been checked only as rendered pictures. The built app has been started, left running for 10 seconds and quit, and three copies have been started at the same moment on a scratch folder (one stayed, two gave way). Nobody has clicked through its windows yet. Part 1 is the first time that happens. **The Release build in the disk image has never been started as an app:** only its picture-rendering mode has run (M-24, M-25).
- **The integration tests (I1 to I7 and the end-to-end test) need the real rclone copy** in `.tools/` (or one named by `FLASHDRIVE_RCLONE`), so `scripts/test.sh` alone skips them. They are run with `scripts/integration.sh`. Their last full run, on the code now on main (2026-11-28, after the read, teardown and helper-file fixes), passed **21 tests in 11 suites, with no known issue**, in about 135 seconds; the hidden helper files are now held back and that test passes plainly (below). The FUSE-T tests (I3, I4) and the Keychain test (I5) were skipped there, because FUSE-T is not installed and the Keychain test must be asked for.

| Proof | What it did | What it did not cover |
|---|---|---|
| **Unit tests** (`scripts/test.sh`): 878 tests in 91 suites, all passing. That count includes 21 integration and Keychain tests, which are skipped there | Every piece of logic against stand-ins: the mount state machine, an eject or quit waiting until FlashDrive's own forced unmount has finished, the exact rclone command line for all four routes, error classification, the menu and checklist text for every state, settings checks, the quit, eject and clear-cache decisions, when the cache is given back or kept, the single-instance lock (of 16 attempts at once, exactly one wins; another process sees the lock), the checklist opening whatever the start-up order, and the sign-in window: *Open the browser again* kept for the whole wait, *Cancel* back to the form, no *Cancel* while saving, a restarted sign-in, and the wait of at most 7 seconds for a cancelled one (`OpenBrowserAgainTests`, `SignInCancelTests`, the single sign-in slot tests) | No real rclone, network, FUSE-T or Keychain. Several error lines they use were written from documentation, not seen live (Part 5) |
| **I1** — the control connection to a real rclone | Uploads queued, forced and counted through rclone's control port; a wrong or missing password is refused; a clean stop. Passed 25 times out of 25 | rclone's `serve webdav`, not a mount; a local folder, not the cloud |
| **I2** — creating a storage entry | A real rclone creates FlashDrive's encrypted settings file for a local folder; it is private to you (file mode 0600) and encrypted; a broken password helper is detected | A local folder only. Google and Dropbox sign-in has never run |
| **I3a** — the built-in mode, end to end | Mount, write, wait for the upload, eject; the drive is mounted hidden from Finder's sidebar (`nobrowse`) and still takes a new folder and a file, read back byte for byte; recovery when the control port is taken; recovery when another program unmounts the drive; recovery after rclone is killed mid-upload, with the upload resuming. Since the review fixes, it also checks that an eject which waited for the uploads ends with nothing owed, and that the cache is then given back, even when FlashDrive's last note of the cache still counted an upload | Built-in mode only; a local folder only |
| **I3a sidecar check** — Finder's hidden helper files | Wrote `._probe` and `.DS_Store` through the drive with the app's poll running: FlashDrive held them back and they never reached the backing folder, also after a rewrite, a rename, a folder rename, *Quit anyway* and a restart (both reloaded and held again); an eject did not wait for them and the clean-up then discarded them with the cache. A helper file uploaded before the poll ran kept its stored copy when rewritten. A `.DS_Store` and a `._` file already in the backing folder stay there, unchanged, after Finder-style writes of the same names and an eject that waited. A `cp` of a file with an extended attribute landed intact, with no `._` file. Unit tests: the FUSE routes hold a reloaded helper file at every poll and drain reading too | FUSE-T itself; that is check M-22 |
| **I6** — your R2 and R3, on a local folder | A folder and a nested folder made on the drive exist in the backing folder at once; a copied file, and a file in a new folder, arrive byte-for-byte identical after the upload delay | Built-in mode, local folder: not Google Drive, not FUSE-T. Checks M-18 and M-19 cover the real thing |
| **The whole app logic, end to end** (new with the final wiring, S9b) | The same start-up and actions the app uses, with a real rclone: add a local folder as storage, mount it on the built-in mode, see the row reach "Mounted · experimental", write a 700 KB file through the drive and read it back byte for byte, eject once the upload is done, and find the identical file in the backing folder. After that eject the row reads "Not mounted" (no "· experimental") and the drive's cache folders are deleted by themselves. Then it mounts again, writes a file that is still owed, and quits with *Quit anyway*: the cache is kept at quit and at the next start, the next start mounts the drive and uploads the file, and the final quit gives the cache back. Quit leaves no mount and no rclone running. No Keychain and no cloud account were used. Passed in each of the last three full runs on main | The windows and buttons themselves; nobody has clicked them. Built-in mode and a local folder only |
| **Clear cache against a real mount** | Clears exactly the cache folders that rclone reports for the storage, and nothing else | Built-in mode and a local folder only |
| **Picture renders** (`scripts/snapshots.sh`) | Every screen in every prepared state, light and dark (86 pictures, including Settings with the built-in mode on and the sign-in window waiting and saving), looked at by eye | The live app (M-21) |
| **Not run yet** | I3 (mount through FUSE-T), I4 (the FUSE-T extension probe), I5 (the real Keychain) | — |
| **R4 footprint** (`docs/research/09-cache-footprint.md`, `docs/research/12-read-performance-built-in-mode.md`) | The cache settings (2 GB, 15 minutes, 5 GB free) are on every command line, and the unit tests pin them, as they pin the built-in mode's own values (kept for 30 seconds, no extra read buffer). Measured on the built-in mode against a stand-in with a cloud drive's 1.2 s first-byte wait (`scripts/readperf.sh --check`): a small file opens in 1.24 s and each jump takes 1.24–1.31 s, against 15.8 s and 17–39 s for the streaming it replaced; a preview kept 21 MB and a full play the whole 300 MB, given back 35–51 seconds after the last read. On FUSE-T's cache mode, measured earlier on the built-in mode with a 5 GB file: partial viewing used 262–593 MB and a full play grew to the whole 5 GB, over the 2 GB limit (Part 3, R4) | FUSE-T, Google Drive itself (its real first-byte wait, Quick Look and real video players), and the shipped 15-minute timing on FUSE-T (the test used 2 minutes) |
| **I7** — your R4 on the built-in mode, on every run | Mounts a local folder and checks the running rclone keeps what is read for up to about a minute. Reads 16 MB of a 320 MB file, 8 MB in each of two places: **20 MB** in the cache while it is open (what was read plus 2 MB read ahead at each place), **0 KB 58 seconds after closing**, with nothing pressed; this is the 30-second age at work. Reads the whole file with the limit lowered to 64 MB: the whole 320 MB is kept while it is read, above the limit, and the limit gives it back **29 seconds after closing**, at the first clean-up after reading stops; this shows the limit, not the age. Ejecting with nothing to upload deletes the cache 1.5 seconds after *Eject*, and quitting deletes it before the quit finishes. Then a new folder is in the backing folder at once, and a copied file arrives byte-for-byte identical | Built-in mode, local folder: not Google Drive, not FUSE-T (check M-23) |
