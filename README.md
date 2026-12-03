# EdgeToEdge

**See your Apple Photos on the whole screen of a MacBook with a camera notch or pill, including the strips beside the camera.**

EdgeToEdge was made for the MacBook Pro with PROLED XDR Display, whose small camera pill leaves almost the whole top of the screen free. It works the same on every MacBook Pro and MacBook Air with a notch.

Browse in Photos as usual and press **⌥Space** to see your selection edge to edge. Press **Esc**, **Space** or **⌥Space** to go back to Photos, or **Return** to edit the photo there.

## The problem

When Photos goes fullscreen, the photo stops below the camera. macOS keeps the band across the top of the screen, on both sides of the notch or pill, for the menu bar and leaves it black. That band is 3–4 % of the screen's height.

On the PROLED XDR Display, black pixels are switched off. In fullscreen Photos the top of the screen looks like a thick bezel, even though it's working screen with only a small pill in the middle.

## What EdgeToEdge does

It shows what you've selected in Photos on every pixel of the screen, the band beside the camera included. You choose between two modes:

- **Fit** shows the whole photo at the full height of the screen. 3:2, 4:3 and portrait photos come out 3–4 % larger than in Photos, and their top edge runs up beside the camera. Wider photos, such as 16:9, are limited by the screen's width and look the same as in Photos.
- **Fill** crops the photo so it covers the entire screen, the corners beside the camera included.

In both modes only the small area right behind the notch or pill is hidden. With the PROLED pill, that's very little.

It keeps what Photos does well: your edits, HDR using the display's full XDR headroom, originals downloaded from iCloud, RAW files and video. On the PROLED MacBook Pro you can swipe and pinch on the screen itself.

## How it works

Photos has no plug-in point for its viewer, and System Integrity Protection keeps other code out of it. EdgeToEdge therefore works next to Photos:

1. Browse in Photos as usual and press **⌥Space**.
2. EdgeToEdge asks Photos what's selected (AppleScript) and loads it from your library with PhotoKit: the full-quality version with your edits, in HDR.
3. It shows it in a borderless window above the menu bar that covers the whole display.
4. Press **Esc** to go back to Photos, at the photo you ended on, or **Return** to open that photo in Photos' editor.

## Requirements

- A MacBook with a camera notch or pill: the MacBook Pro with PROLED XDR Display, a 14- or 16-inch MacBook Pro from 2021 or later, or a MacBook Air with M2 or later. EdgeToEdge runs on other Macs too, but there's no hidden band to gain there.
- macOS 15 or later. Touch-screen gestures need macOS 27.
- The Command Line Tools for macOS 27 or later, to build it (`xcode-select --install`). Xcode isn't needed.
- Your library must be the **System Photo Library**, because PhotoKit can only read that one.

## Install

```bash
git clone https://github.com/Subfader/EdgeToEdge.git
cd EdgeToEdge
./"Update (build and install).command"
open /Applications/EdgeToEdge.app
```

You can also double-click **Update (build and install).command** in Finder. It copies the sources to `~/Developer/EdgeToEdge`, outside iCloud, builds there with `build.sh` and installs the app to `/Applications`. If EdgeToEdge is already running, it's restarted with the new version. `./build.sh` on its own only builds `build/EdgeToEdge.app`.

A ↖↘ icon appears in the menu bar. To start EdgeToEdge at login, add it under System Settings › General › Login Items.

On first use macOS asks for these permissions:

- **Automation → Photos**, so EdgeToEdge can read what's selected in Photos.
- **Photos** library access, so it can load the photos.
- **Device Control and Data Access** (called Accessibility before macOS 27). This one is optional; see [Back to Photos](#back-to-photos).

`build.sh` signs the app with your Apple Development certificate if you have one, so the permissions survive rebuilds. Otherwise it signs ad hoc, and macOS may ask again after each rebuild.

## Use

Press **⌥Space**, or choose **Show Photos Edge-to-Edge** from the menu-bar icon. No selection is needed. What opens depends on Photos:

| In Photos | EdgeToEdge shows |
| --- | --- |
| One photo open | That photo. ← → step through the album you opened it from, or else the whole library in date order |
| One photo selected in the grid | That photo, then the whole library in date order |
| Several photos selected | Only those |
| Nothing selected, or Photos closed | The whole library, starting at the newest |

To step through just one album from the grid, select its photos with ⌘A first.

| Action | Touch screen | Trackpad / mouse | Keys |
| --- | --- | --- | --- |
| Previous / next | Swipe | Two-finger swipe; drag | ← → |
| Zoom | Pinch | Pinch; scroll wheel | + − (0 resets) |
| Actual pixels and back | Double-tap | Double-click; two-finger double-tap | Z |
| Move around while zoomed | Drag | Drag; two-finger scroll | |
| Switch Fit / Fill (remembered) | | | F |
| Close and go back to Photos | | Two-finger swipe down | Esc, Space or ⌥Space |
| Close and edit the photo in Photos | | | Return |
| Play / pause video | | | Space |

Fit / Fill can also be switched from the menu-bar icon.

The viewer opens on the display under the pointer. It closes by itself when you switch to another app.

While the viewer is open, that display runs at full brightness. When it closes, the brightness goes back to where it was, unless you changed it with the brightness keys meanwhile. This works on the built-in display and Apple's own external displays.

### Back to Photos

If you moved to another photo and close with Esc, Space, ⌥Space or a two-finger swipe down, Photos is left at that photo, selected in the library grid. If you didn't move, or you left by switching apps, Photos stays as it was.

If you close with Return, Photos opens the photo you ended on in its editor, wherever you opened the viewer from. If Photos isn't running, it's started first.

Scripts can't set Photos' selection. EdgeToEdge therefore opens the photo with Photos' Spotlight command, then presses Esc in Photos to go back to the grid, or Return to open the editor. Pressing a key in another app needs **Device Control and Data Access** (Accessibility before macOS 27). macOS asks the first time. You can also turn on EdgeToEdge under System Settings › Privacy & Security › Device Control and Data Access, then quit and reopen EdgeToEdge, because macOS only applies it at launch. Without it, Photos shows the photo opened: Esc in Photos takes you to the grid, Return to the editor.

### Speed and memory

Photos are requested from Photos itself at screen size, in HDR. The current photo loads first, then the next ones in the direction you're going. Photos you've seen stay in memory, up to an eighth of your RAM and at most 2 GB.

RAW files take Photos about 1.5 s to render the first time; a lower-resolution version shows meanwhile. When you zoom in, EdgeToEdge loads the full-size image once and redraws only the visible part, sharp.

## Privacy

EdgeToEdge has no network code of its own. It reads your library on your Mac through PhotoKit. When an original is only in iCloud, Photos downloads it, as it would for itself.

## Limits

- Only the **System Photo Library** can be shown.
- Live Photos are shown as stills.
- On a video, Space plays and pauses, as in Photos. Close it with Esc or ⌥Space.
- A single photo selected in the grid (not opened) is browsed in library date order, because Photos only names the album for an opened photo.
- While EdgeToEdge runs, ⌥Space opens the viewer instead of typing a non-breaking space in other apps.
- If another app already uses ⌥Space, EdgeToEdge logs that. Open the viewer from the menu-bar icon instead.

## Troubleshooting and testing

While this log stream runs, EdgeToEdge logs load times and input events, which helps when something is slow:

```bash
/usr/bin/log stream --level debug --predicate 'subsystem == "local.edgetoedge"'
```

To test without Photos, open local files:

```bash
open /Applications/EdgeToEdge.app --args --open ~/Pictures/a.heic ~/Movies/b.mov
```

`--reveal <id>` does to Photos what closing the viewer does, for a PhotoKit id such as `9F3C…/L0/001`. `--edit <id>` does what closing with Return does. These options only apply when EdgeToEdge starts, so quit it first.

## License

MIT. See [LICENSE](LICENSE).

## Not affiliated with Apple

EdgeToEdge is an independent project. It isn't made or endorsed by Apple. Apple, Photos, MacBook Pro and MacBook Air are trademarks of Apple Inc.
