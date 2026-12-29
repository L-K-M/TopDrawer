# Changelog

## Unreleased

- After you rearrange a drawer, Space now previews the same item that
  Return would open when nothing is selected.

## 2.6.0 - 2026-12-28

- Linux: releases attach an `.rpm` for Fedora and openSUSE next to the `.deb`.
- Linux: the `.deb` installs on Ubuntu 26.04. The daemon no longer links
  `libxml2`, whose library name changed.
- Linux: Disks no longer offers to eject the drive the system runs from, and
  finds drives with accented names. Launchers saved with Windows line endings
  work.
- Drag items out of a drawer into Finder, Mail or an upload dialog. Inside the
  drawer the same gesture still reorders.
- The folder pop-up opens subfolders in place, with a Back button.
- Typing starts a search in small drawers too, and Space previews the top
  result.
- A drawer that opens as the pointer passes its tab leaves the keyboard to the
  app you are typing in. Closing a drawer or one of its dialogs hands the
  keyboard back to that app.
- Removing a tab that still holds items asks first, and Delete Group keeps the
  items of the group.
- Tabs show their name and hotkey in a tooltip. **Locate Tab** in Settings
  outlines a tab on the screen.
- Pick tab and icon colours from a row of swatches next to the colour well.
- Items light up under the pointer.
- Clipboard search shows and highlights the match, also deep inside a long
  clip.
- Folder tabs, Disks and Network open at their last size instead of growing
  once they are read. A folder that can't be read says so.
- Filing files into a folder and ejecting a disk no longer freeze the drawers,
  and files that could not be moved are named.
- Top Drawer says when it can't save your tabs, and keeps a damaged list of
  recent items instead of overwriting it.
- ⌘[ and ⌘] switch tabs on keyboards where the brackets need Option, and with
  Caps Lock on.
- The Clear button next to a tab's shortcut recorder hides while the recorder
  is listening; press ⌫ to clear from the keyboard.
- A hotkey press that arrives just as its shortcut is changed or turned off no
  longer fires the old action (Keycap 0.1.1).
- When GitHub's rate limit stops a Check for Updates, the alert says when to
  try again instead of showing a bare HTTP 403 (Updraft 0.2.0).
- Stored tab and drawer colours accept `#RGB`/`#RGBA` shorthand and keep their
  alpha when written back.
- Per-tab hotkeys now use the shared Keycap package: the recorder captures chords
  that are menu key equivalents, refuses system-reserved shortcuts such as ⌘Q and
  ⇧⌘4 with a beep, and keeps the existing Clear button. A reserved shortcut saved
  by an older version is no longer registered, and the Tabs pane says so under
  the recorder. Key names follow the current keyboard layout.
- Software updates now use the shared Updraft package: downloaded releases are
  size-checked, SHA-256-verified when the release provides a digest, and
  quarantined for Gatekeeper; Linux `.deb` assets on the same release are never
  offered; skipping a version survives a re-tag; a failed download shows an
  alert offering the release page instead of opening it silently; and the
  "Couldn't compare versions" alert now names the string it couldn't read, and
  its button, now called Open Release Page, only opens a page of Top Drawer's
  own repository.

## 2.5.1 and earlier

- Add Quick Look, folder pop-ups, Open With menus, and optional website previews.
- Add keyboard navigation without a search and optional scroll/swipe tab switching.
- Add per-item editing locks, lock-all/new-item controls, per-tab label settings,
  typography, and Glass, Flat, and High Contrast presets.
- Add macOS Clipboard tabs with searchable text history,
  click-to-copy, and individual removal or Clear History.
- Add an opt-in **Keep history after quitting** setting for Clipboard tabs.
- Fix the notes caret jumping to the end of the note after each typed
  character.
