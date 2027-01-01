# Changelog

## 0.1.3 (1 Jan 2027)

- **Undo and Redo** inside an archive go back (and forward) more than one step; before, the second Undo said the
  archive had been changed by another app.
- **AppleScript:** `test` no longer stops the app, and `list contents of` works.
- **Test** reports each damaged ZIP entry on its own and still checks the entries after it.
- The Archive menu fits on a laptop screen: the fixed places are under Archive › Extract To, and Split File… and
  Join Parts… moved to Tools.
- Rename selects the name without its extension and asks again with what you typed when a name can't be used.
- File choosers name their action (Add, Compress, Join); wording for one item ("1 error", "brings it back"); menu
  paths in messages match the menus; Split and Join say what they made; Keep Both is no longer shown as a warning.
- Settings › Jobs says when notifications are turned off for the app in System Settings.
- "All jobs complete" only after more than one job.

## 0.1.2 (31 Dec 2026)

- What's New lists every version again (0.1.1 was missing).
- README and Help: the app's own Shortcuts actions don't run in the free build (macOS runs them only from apps signed
  through Apple's developer program); Help shows how to use the command-line tool from Shortcuts' Run Shell Script
  action instead, also as a Finder Quick Action.

## 0.1.1 (31 Dec 2026)

- **Jobs window:** the last job is no longer cut off at the bottom. The window now fits its jobs when it opens,
  grows while it's open as jobs are added (up to the height of the screen), and scrolls to show each new job.

## 0.1.0 (31 Dec 2026)

First version.

- **Extract** ZIP, 7z, RAR, tar, gzip, bzip2, xz, zstd, lz4, ISO, Apple Archive, disk images, comic book archives and
  more, with smart folders, keep-or-replace choices and correct names in any language.
- **Browse** archives like folders, with a preview pane and Quick Look; open, edit and save files inside them.
- **Create** ZIP, 7z, tar and Apple Archive files with presets, methods, solid blocks and splitting into parts.
- **Edit** ZIP, 7z and tar archives in place (add, delete, rename, move, comment), with Undo.
- **Passwords**: AES-256 7z and ZIP, strength meter and generator, saved passwords in the Keychain behind Touch ID.
- **RAR** opening through the unRAR library (passwords, comments, multi-part sets, recovery volumes); never creating.
- **Test, checksums, ZIP repair** and a benchmark; **Convert** between archive types.
- **Finder** menu and toolbar button, Services, Quick Look and Spotlight for what's inside archives.
- **Automation**: Shortcuts, AppleScript, links, a command-line tool and scheduled archiving.
- Drop Bar, menu bar icon, collecting copied files, job list, Assistant, in-app help and update checks.
