# Releasing FlashDrive as a disk image

This is how to make a FlashDrive disk image (DMG) that a person can download and install without cloning the
repository, and how to publish it.

## Make the DMG

```sh
scripts/package-dmg.sh
```

It needs only the Command Line Tools; the full Xcode is not used. It:

1. renders the install and setup guide from `README.md` with `scripts/render-guide.py` into one self-contained
   HTML page (inline CSS only; no script, no remote stylesheet, font or image). It holds the README's title and
   its sections from **What you need** to **Remove**; **Build from source** and the sections after it are left
   out. A note at the top names the version and says that the documents it names are in the project's
   repository. Links to headings in the guide work in the page, web links stay clickable, and links to files of
   the repository become plain text. This comes first, so that a README the renderer cannot handle stops the
   script in seconds, before the build;
2. builds the Release app with `scripts/build-clt.sh Release` into `build/clt/Release/FlashDrive.app`: optimised
   (`-O`, whole-module), no `DEBUG`, no debug info, source paths mapped to `.`, the executable stripped, and signed
   ad hoc with no entitlements;
3. packs the app, a link to `/Applications` and the guide as **Read Me First.html** into
   `build/dist/FlashDrive-<version>.dmg`: compressed (UDZO), read-only, volume name **FlashDrive**;
4. writes the image's SHA-256 to `build/dist/FlashDrive-<version>.dmg.sha256` (check it with
   `shasum -a 256 -c FlashDrive-<version>.dmg.sha256`), and the guide, byte for byte the same as on the image, to
   `build/dist/FlashDrive-<version>-guide.html`.

`<version>` is `MARKETING_VERSION` in `project.yml` (`CFBundleShortVersionString`); the build number is
`CURRENT_PROJECT_VERSION`. Raise them there before a new release. The guide's note takes the same version. The
README's guide must name the new image, `FlashDrive-<version>.dmg`, and say `version <version>`: the renderer
stops otherwise, and so does `scripts/lint.sh`, which checks the README against `project.yml`. Running the script
again replaces all three files.
A run that stops with an error does not clear `build/dist`: the files of the previous run are still there, so
never publish after an error; fix it and run the script again.

The README is the only source of the guide. The people you give the image to cannot open the repository, so
every sentence in those sections has to be true for someone who has only the image. `scripts/render-guide.py`
stops, naming the README line, on Markdown it does not handle and on any Markdown marker that would be left in the
page; `scripts/lint.sh` runs its checks (`scripts/test_render_guide.py`), which also render the README. A link
to a README heading outside those sections, such as **Build from source**, becomes plain text in the page: its
label in quotes, then "in README.md". To read
the page as plain text without opening a window:
`textutil -convert txt -output /tmp/guide.txt build/dist/FlashDrive-<version>-guide.html`.

`build/` is ignored by git. Never commit the DMG.

### What the script checks

Any failed check stops the script with an error. It checks the built app and the rendered guide first, then the
copies on the finished image:

- the signature verifies (`codesign --verify --deep --strict`), and the executable is arm64 only;
- no file in the bundle contains `/Users/`, the builder's home folder or the builder's user name (`id -un`). A path
  like that would show where and by whom the app was built;
- rclone is not inside the bundle. FlashDrive does not bundle rclone, and the person installs it as the setup
  checklist says (see [SETUP.md](SETUP.md));
- the guide renders, and it does not contain `/Users/`, the builder's home folder or user name either;
- the built app's version (`CFBundleShortVersionString`) is the one the guide was rendered for;
- the image passes `hdiutil verify`. Attached read-only and hidden from Finder (`-nobrowse`), it holds exactly
  `FlashDrive.app`, `Applications -> /Applications` and `Read Me First.html`, and that guide is the same, byte for
  byte, as the rendered one. The script detaches the image before it exits.

The app runs on Apple silicon (arm64) only and needs macOS 26.0 or later (`LSMinimumSystemVersion`, and `minos` in
the executable).

## Publish it as a GitHub release

With the DMG, its checksum and the guide built from a clean, committed `main`, and the release notes written in
`docs/releases/<version>.md` and committed:

```sh
version=0.1.0     # the version in the DMG's name
git tag -a "v$version" -m "FlashDrive $version"
git push origin "v$version"
gh release create "v$version" \
    "build/dist/FlashDrive-$version.dmg" \
    "build/dist/FlashDrive-$version.dmg.sha256" \
    "build/dist/FlashDrive-$version-guide.html" \
    --title "FlashDrive $version" \
    --notes-file "docs/releases/$version.md"
```

The release notes must hold the first-open steps below, so that a person reads them before downloading. The guide
is attached as a third file so that it can be read before the image is downloaded; it is the same page as
**Read Me First.html** on the image.

## Signing: ad hoc and not notarised

The app is signed **ad hoc** (`codesign --sign -`). The Mac that builds it has no Developer ID certificate, so the
app is **not notarised**. Gatekeeper rejects it. On the packaged app, given the quarantine flag that a browser adds
to a download, the checks print:

```
$ spctl --assess --type execute -vv FlashDrive.app
FlashDrive.app: rejected

$ codesign -dv FlashDrive.app
Identifier=com.example.flashdrive
Format=app bundle with Mach-O thin (arm64)
CodeDirectory v=20400 size=4271 flags=0x2(adhoc) hashes=127+3 location=embedded
Signature=adhoc
Info.plist entries=19
TeamIdentifier=not set
Sealed Resources version=2 rules=13 files=0
Internal requirements count=0 size=12
```

The DMG itself is not signed (`spctl` reports `source=no usable signature`).

### What a person does at the first open

1. Open the downloaded DMG and drag **FlashDrive** onto **Applications**. Eject the DMG.
2. Open FlashDrive from Applications. macOS refuses it with a dialog saying that Apple could not verify it is free
   of malware. Click **Done**, not **Move to Trash**.
3. Open **System Settings → Privacy & Security**. Near the bottom it names FlashDrive as blocked. Click
   **Open Anyway**, confirm with your password or Touch ID, then click **Open** in the dialog that follows.
4. From then on FlashDrive opens normally. There is no Dock icon: it lives in the menu bar.

On macOS 15 and later, Control-clicking the app and choosing Open no longer gets past this. The steps above are
Apple's general behaviour for apps that are not notarised. Nobody has yet watched them on this DMG, so check the
exact wording at the first real install.

## What notarising would need

- A paid Apple Developer Program membership and a **Developer ID Application** certificate in the builder's Keychain.
- Signing with that identity, the **hardened runtime** and a secure timestamp:
  `codesign --force --options runtime --timestamp --sign "Developer ID Application: …"`. Check that the app still
  runs rclone and reaches FUSE-T under the hardened runtime; it may need entitlements it does not have today.
- Signing the DMG with the same identity, then sending it to Apple with
  `xcrun notarytool submit FlashDrive-<version>.dmg --keychain-profile <profile> --wait`, then
  `xcrun stapler staple FlashDrive-<version>.dmg`. `notarytool` and `stapler` come with the Command Line Tools too.
- Then `spctl --assess --type execute -vv` should print `accepted` with `source=Notarized Developer ID`, and the
  first-open steps above are no longer needed. Compute the SHA-256 after stapling, because stapling changes the file.
