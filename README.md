# TrackpadBack

A tiny macOS menu bar app that turns trackpad taps into Back, Forward, Close, Reopen and app switching. Free, about 450 lines of Swift, no dependencies.

## Gestures

| Fingers | Tap | Double tap, or Shift+tap |
|---|---|---|
| 2 | Back (mouse button 4) | Forward (mouse button 5) |
| 3 | Close tab (`⌘W`) | Reopen closed tab (`⌘⇧T`) |
| 4 | `⌘Tab`, one step per tap | Shift+tap steps backwards |

**Three-finger sideways swipe** switches windows of the front app: left sends `` ⌘` `` (next window), right sends `` ⌘⇧` `` (previous window). Four fingers still switch Spaces. Turn off the system three-finger sideways swipe first; the Settings app may leave it on, so set it directly:

```bash
defaults write com.apple.AppleMultitouchTrackpad TrackpadThreeFingerHorizSwipeGesture -int 0
defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad TrackpadThreeFingerHorizSwipeGesture -int 0
killall Dock
```

**Four-finger vertical scroll** opens the `⌘Tab` switcher too. Move the fingers down to go to the next app, up to go back, and lift them to pick the app. Turn off the four-finger Mission Control and App Exposé swipes first (**System Settings → Trackpad → More Gestures**), or they fire at the same time. Moving them to three fingers can leave the four-finger swipe on too; this turns it off:

```bash
defaults write com.apple.AppleMultitouchTrackpad TrackpadFourFingerVertSwipeGesture -int 0
defaults write com.apple.driver.AppleBluetoothMultitouch.trackpad TrackpadFourFingerVertSwipeGesture -int 0
killall Dock
```

- **Back and Forward** are sent as mouse buttons 4 and 5, the same signal as a mouse's side buttons. Chrome, Firefox and VS Code understand them.
- **Close and Reopen** press the front app's menu item that has that shortcut, through the Accessibility API. If the app has no such item, they send the keystroke instead.
- **App switching** holds `⌘` down between taps, so the switcher stays open. It lets go once you stop tapping.

## Build and install

```bash
./build.sh
cp -R TrackpadBack.app ~/Applications/
open ~/Applications/TrackpadBack.app
```

Then turn on **TrackpadBack** in **System Settings → Privacy & Security → Accessibility**. The app needs that permission to send clicks and keys.

To start it at login, add it in **System Settings → General → Login Items**.

## Settings

Change these with `defaults write`, then quit and reopen the app. No rebuild needed.

| Key | Default | Meaning |
|---|---|---|
| `doubleTapSeconds` | `0.2` | How long a tap waits for a second tap. `0` turns double tap off. |
| `switcherSeconds` | `0.6` | How long after the last four-finger tap `⌘` is released. |
| `maxTwoFingerSpreadMM` | `35` | Two-finger taps with the fingers farther apart than this are ignored. This filters out palms while typing. |
| `minTwoFingerSpreadMM` | `10` | Two-finger taps with the fingers closer than this are ignored. Real fingertips can't be that close, so it's one finger or a palm read as two. |
| `switcherScrollStepMM` | `12` | How far four fingers move to step one app in the switcher. |
| `windowSwipeMM` | `15` | How far three fingers move sideways to switch windows. |
| `useMouseButtons` | `true` | `false` sends `⌘[` and `⌘]` for Back and Forward instead. |

```bash
defaults write local.trackpadback doubleTapSeconds -float 0.1
```

## How it works

- It reads raw touches through `MultitouchSupport.framework`, the private framework macOS uses for trackpads.
- A tap counts only if the fingers barely move and lift quickly. Two-finger taps must be quicker still, and they're ignored right after a scroll or when the fingers are too far apart or too close.
- A touch that includes a physical click, such as a two-finger right-click, is ignored.
- With the system's three- and four-finger swipes off, macOS would scroll the page and move the pointer with those fingers. An event filter drops the scrolling and clicks, and holds the pointer still.
- When a trackpad connects or reconnects (Bluetooth, or a charging cable), the app picks it up.

Every action goes to `~/Library/Logs/TrackpadBack.log`.

## Notes

- `build.sh` signs the app ad hoc, pinned to its bundle ID. That way macOS keeps the Accessibility permission across rebuilds.
- If taps stop working, check the menu bar icon. A ⚠️ means the Accessibility permission is missing.
