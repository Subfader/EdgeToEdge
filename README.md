# EdgeToEdge

Edge-to-edge viewing for the Photos app on MacBooks with a camera notch or pill.

In fullscreen, macOS keeps the strips beside the camera cutout for the menu bar and paints them black, so Photos never uses the top ~47 pt of the panel. EdgeToEdge shows your Photos selection in a window that covers **every pixel of the panel**, including the strips around the cutout.

## Why this isn't a Photos plug-in

Photos has no extension point for its viewer. Editing, sharing and project extensions can't change how Photos goes fullscreen. Photos is also protected by System Integrity Protection, so code can't be injected into it. EdgeToEdge therefore works alongside Photos instead:

1. You browse in Photos as usual and press **⌥Space**.
2. EdgeToEdge asks Photos what is selected (AppleScript) and loads those items from your library (PhotoKit). It uses the full-quality file with your edits, downloads from iCloud when needed, and keeps HDR.
3. It shows them in a borderless window at screen-saver level, above the menu bar, sized to the whole display.

## Build and install

You need Command Line Tools (`xcode-select --install`). Xcode isn't required.

```bash
./build.sh
```

`build.sh` builds the app and installs it to `/Applications`, outside iCloud-synced folders such as Documents. If EdgeToEdge is running, it's restarted with the new version. Start it the first time with:

```bash
open /Applications/EdgeToEdge.app
```

A ↖↘ icon appears in the menu bar. To start EdgeToEdge automatically, add it under System Settings › General › Login Items.

On first use macOS asks for two permissions:

- **Automation → Photos**, so EdgeToEdge can read the selection.
- **Photos library access**, so it can load the images.

`build.sh` signs with your Apple Development certificate when one is present, so the permissions survive rebuilds.

## Use

Press **⌥Space**. No selection is needed. What opens depends on what's selected in Photos:

| In Photos | EdgeToEdge shows |
| --- | --- |
| One photo open or selected | That photo; browse its album (when opened from one) or the whole library in date order from there |
| Several selected | Only those |
| Nothing selected, or Photos closed | The whole library, starting at the newest |

When a photo is open, Photos names an album in its reply; if that's one of your albums (or a smart album such as Favourites), ←/→ follow it. A single photo selected in the grid falls back to the library; to step through just one album from the grid, select its photos with ⌘A first.

| Touch screen / trackpad / mouse | Keys | Action |
| --- | --- | --- |
| Swipe or drag sideways; two-finger swipe on the trackpad | ← → | Previous / next |
| Pinch; mouse wheel | Z, + − 0 | Zoom (Z toggles actual pixels) |
| Double-tap / double-click; two-finger double-tap on the trackpad | | Zoom to actual pixels and back |
| Drag while zoomed; two-finger scroll on the trackpad | | Move around |
| | F | Switch between Fit and Fill (remembered) |
| | Space | Play / pause video |
| | Esc, Q or ⌥Space | Close and return to Photos, at the photo you were last on |

Photos are requested from Photos itself at screen size, in HDR. The current photo loads first, then the next ones ahead. Photos you've seen stay in memory (up to an eighth of your RAM, at most 2 GB). RAW files take Photos about 1.5 s to render the first time; a lower-resolution version shows meanwhile. When you zoom in, EdgeToEdge loads the full-size image once and redraws only the visible part, sharp.

- **Fit** shows the whole photo using the full panel height. Photos narrower than about 1.59:1 (3:2, 4:3, portrait) appear about 3.7 % larger than in Photos, and their top edge runs up beside the cutout. 16:9 content is limited by the panel's width, so it looks the same as in Photos.
- **Fill** crops the photo so every pixel of the panel is covered, the corners beside the cutout included. A small part behind the cutout is hidden.

The viewer opens on the display under the mouse pointer. It closes automatically when you switch to another app.

If you moved to another photo, closing with Esc, Q or ⌥Space leaves Photos at that photo, selected in the library grid. If you didn't move, or you left by switching apps, Photos stays as it was.

Scripts can't set Photos' selection. EdgeToEdge therefore opens the photo with Photos' Spotlight command, then presses Esc in Photos to go back to the grid. Pressing a key in another app needs permission to control the computer: macOS asks the first time, or turn on EdgeToEdge under System Settings › Privacy & Security › Device Control and Data Access (called Accessibility before macOS 27), then quit and reopen EdgeToEdge, because macOS only applies it at launch. Without it, Photos shows the photo opened, and Esc in Photos takes you to the grid.

For testing without Photos, you can open local files:

```bash
open /Applications/EdgeToEdge.app --args --open ~/Pictures/a.heic ~/Movies/b.mov
```

`--reveal <id>` does to Photos what closing the viewer does, for a PhotoKit id such as `9F3C…/L0/001`. Both options only apply when EdgeToEdge starts, so quit it first.

## Limits

- Only works with the library set as the **System Photo Library**, because PhotoKit can only read that library.
- Live Photos are shown as stills.
- A single photo selected in the grid (not opened) is browsed in library date order, because Photos only names the album for an opened photo.
- While the log stream below runs, EdgeToEdge logs load times and input events, which helps when something is slow:

  ```bash
  /usr/bin/log stream --level debug --predicate 'subsystem == "local.edgetoedge"'
  ```
- While EdgeToEdge runs, ⌥Space opens the viewer instead of typing a non-breaking space in other apps.
- If ⌥Space is already used by another app, EdgeToEdge logs that and you can open the viewer from the menu-bar icon instead.
