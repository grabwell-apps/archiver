# Grabwell Archiver

**Open, browse, create and convert archives on your Mac, free.** ZIP, 7z, RAR, tar, gzip, xz, zstd, ISO, Apple
Archive, disk images and more: look inside without unpacking, take out just what you need, add or rename files in
place, and make encrypted 7z and ZIP archives with a strength meter and Touch ID-protected saved passwords.

Everything works from Finder too: a right-click menu, a toolbar button, Quick Look previews of what's inside an
archive, and Spotlight finding an archive by the name of a file in it.

Free and open source (MIT). macOS 14 Sonoma or later.

## What it does

| | |
| --- | --- |
| **Extract** | Double-click to unpack with smart folders (one item comes out as is, many go into a folder). Extract here, to a folder, to the Desktop or somewhere you pick; keep or replace files that already exist; a whole folder of archives at once. Names in any language come out right. |
| **Browse** | An archive opens like a folder: tree, list or columns, sort and search, a preview pane, Quick Look on any file, and archives inside archives open in place. Open, edit and save a file inside an archive, and the archive is updated. |
| **Create** | ZIP, 7z, tar.gz, tar.xz, tar.zst, tar.bz2, Apple Archive and more, with presets, levels, methods, solid blocks, splitting into parts, and leaving out Mac clutter such as `.DS_Store`. Name archives by date, or make one archive per folder. |
| **Edit** | Add, delete, rename and move files inside ZIP, 7z and tar archives, with Undo. Set or change a password and comment. |
| **Passwords** | AES-256 7z (file names hidden too) and ZIP archives, a strength meter and generator, and saved passwords in your Keychain behind Touch ID, tried automatically when you open an archive. Passwords never go into settings, logs or presets. |
| **RAR and more** | Opens RAR (every version, passwords, comments, multi-part sets, repair from recovery volumes), split sets from any part, ISO and disk images, comic book archives, and any file that is really an archive (Open as Archive). It never creates RAR files. |
| **Test and repair** | Test archives for damage, check checksums (CRC, MD5, SHA-1, SHA-256, BLAKE2…), rescue what's readable from a damaged ZIP, and run a speed benchmark. |
| **Convert** | Turn one archive type into another, keeping passwords and dates, one job per archive with its own progress and result. |
| **Finder** | Right-click menu and toolbar button (Extract Here, Extract to, Compress, Test, Convert…), Services, Quick Look previews of archive contents, Spotlight search inside archives, and readable kinds and icons for 32 archive types. |
| **Automation** | AppleScript, `grabwell-archiver://` links and a command-line tool for scripts, which Shortcuts can run through its Run Shell Script action (the app's own Shortcuts actions need a build signed through Apple's developer program, which the free download isn't). Scheduled archiving makes dated backups of folders at the times you set. |
| **Handy extras** | A Drop Bar to drop files on for a quick extract or compress, a menu bar icon, a collection you fill with copied files, a job list with pause and stop, and an Assistant that walks you through a task step by step. |

## Install

1. Download `Grabwell-Archiver-<version>.dmg` from the Releases page, open it and drag **Grabwell Archiver** to
   Applications.
2. The app is free and isn't signed with a paid Apple Developer ID, so the first time macOS says it can't check it.
   Open it once, then go to **System Settings › Privacy & Security** and click **Open Anyway**. Or, in Terminal:

   ```sh
   xattr -dr com.apple.quarantine "/Applications/Grabwell Archiver.app"
   ```

3. The welcome window offers to make Grabwell Archiver the app that opens archives (you can change this later in
   **Settings › Integration**).
4. For the Finder menu and toolbar button, switch on the extension in **System Settings › General › Login Items &
   Extensions** (Settings › Integration › Extension Settings… takes you there).

`SHA256SUMS.txt` next to each release lets you check the download.

To uninstall, quit the app and drag it to the Bin. **Help › Uninstalling Grabwell Archiver…** lists what else to
remove, and **Settings › Integration › Give All Back** returns archive types to the apps that opened them before.

## Permissions, and why

| Permission | Why |
| --- | --- |
| Files and folders | macOS asks the first time the app opens or writes in Desktop, Documents, Downloads or a removable disk. If it's refused, the message says so and opens the right System Settings page. |
| Finder extension | For the right-click menu and toolbar button. Off until you switch it on. |
| Notifications | To tell you when a long job finishes while the app is in the background. |
| Background items | Only for scheduled archiving: each task you set up runs at its time, even when the app is closed. Removing the task removes it from macOS too. |
| Keychain and Touch ID | Only if you save passwords: they stay in your login Keychain, unlocked with Touch ID or your Mac password. |

## Privacy

Everything stays on your Mac: no accounts, no analytics, no error reports sent. A diagnostic report is a file you
look at and send yourself, and it leaves out file and archive names unless you choose to include them.

The only time the app goes online is to check GitHub for new versions, and you can turn that off in Settings.

## Licence

MIT, © 2026 Grabwell Utilities, for our own code. See [LICENSE](LICENSE). The code by others that the app includes
is listed with its licences in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md). RAR archives are opened with
the unRAR library, which keeps its own licence: it is free to use for opening RAR archives, not for creating them,
and Settings › Advanced › Free software only switches it off. The changes in each version are in
[CHANGELOG.md](CHANGELOG.md).
