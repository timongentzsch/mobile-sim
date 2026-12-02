# mobile-sim

Drive iOS simulators and Android emulators from the command line, headless, through one interface — built as an agent skill for [Claude Code](https://claude.com/claude-code) and [Codex](https://github.com/openai/codex), and usable on its own.

```sh
mobile ios open http://localhost:8080/        # Safari in the iOS simulator
mobile tapel "#signup"                         # tap an element by CSS selector
mobile gesture "down 100 500; move 300 500 0.4; run mobile shot; up"
mobile android network slow-3g                 # Chrome + its service worker on a slow network
mobile android push "Hello" "from the push handler"
```

It was made for PWA development: touch the app like a person would, read and run JavaScript in the page, and measure what happens — on both platforms, without a window and without extra dependencies.

## What it does

| | iOS simulator (Xcode DeviceHub) | Android emulator |
|---|---|---|
| Touch | tap, swipe, drag, pinch, rotate, two-finger, edge gestures, scripted multi-step gestures that keep fingers down | same |
| Keys and device | hardware buttons, typing, rotation, iPhone Duo hinge (both screens) | buttons, typing, rotation, foldable AVDs |
| Screen | screenshots in the device frame, recordings, contact sheets and GIFs with touch indicators, text lookup by OCR | screenshots in a plain phone body, recordings with touch dots, accessibility tree |
| Browser debugger | Safari Web Inspector: eval, console, timelines, network log | Chrome DevTools: eval, console, frame timing, network log |
| PWA | service workers, site reset, offline and throttled networks (local proxy), notifications from the installed web app | service workers, site reset, offline and throttled networks, push into the service worker |
| Settings, apps | dark mode, text size, contrast, locale, location, clean status bar, clipboard, native app install | same |
| Stats | CPU, memory, energy per process; footprint/vmmap/heap | top, meminfo |

Coordinates are **points** on both platforms (iOS points, Android dp) — the same units as CSS pixels in the page, so `getBoundingClientRect`, on-screen text positions and `tap` agree. The full command reference is in [SKILL.md](SKILL.md), or run `mobile help`.

## Requirements

- macOS on Apple silicon with **Xcode** and an iOS simulator runtime (`xcodebuild -downloadPlatform iOS`). Xcode's `swiftc` also builds the Android helpers.
- For Android, the **Android SDK** — no Android Studio or Java needed:

  ```sh
  curl -fsSL https://dl.google.com/android/cli/latest/darwin_arm64/android -o ~/.local/bin/android && chmod +x ~/.local/bin/android
  android --no-metrics sdk install emulator platform-tools system-images/android-36/google_apis_playstore/arm64-v8a
  android --no-metrics emulator create medium_phone
  ```

Nothing else is installed: the helpers are small Swift programs compiled on first use, using only system frameworks.

## Install

For Claude Code and Codex at once (links one checkout into `~/.claude/skills` and `~/.codex/skills`, for whichever is installed):

```sh
curl -fsSL https://raw.githubusercontent.com/timongentzsch/mobile-sim/main/install.sh | bash
```

Or by hand:

```sh
git clone https://github.com/timongentzsch/mobile-sim.git ~/.local/share/mobile-sim
ln -s ~/.local/share/mobile-sim ~/.claude/skills/mobile-sim   # Claude Code
ln -s ~/.local/share/mobile-sim ~/.codex/skills/mobile-sim    # Codex
```

Update by running the installer again (or `git pull` in the checkout). Use it directly as `~/.local/share/mobile-sim/mobile`, or put that folder on your `PATH`.

## Quick start

```sh
mobile ios boot "iPhone 18 Pro Max"            # or: mobile android boot medium_phone
mobile open http://localhost:8080/             # Android forwards localhost to your Mac
mobile eval "document.title"
mobile tapel "button.primary"
mobile record start && mobile swipe 100 600 320 600 && mobile record stop
mobile sheet /path/to/recording.mp4            # one image of 12 labelled frames
mobile perf 3                                  # while something animates
```

With both platforms running, name one: `mobile ios …` / `mobile android …`, or set `MOBILE_PLATFORM`. `MOBILE_DEVICE` picks a device by UDID or adb serial.

## How it works

- **iOS input** goes over XPC to the simulator's `dtuhidd` services — the path Xcode 27's DeviceHub uses. Rotation uses DeviceHub's orientation control or the legacy GSEvent; the iPhone Duo fold goes through SpringBoard's display service from a small helper running inside the simulator.
- **iOS web** speaks webinspectord's RPC on the simulator's inspector socket (what Safari's Develop menu uses).
- **Android input** uses the emulator console's multitouch events, so fingers can stay down across steps; **Android web** is the Chrome DevTools Protocol over `adb forward`, with Foundation's WebSocket client.
- One gesture engine and orientation mapping (`swift/shared/`) serves both platforms; each helper only adds its transport.

```
mobile            entry point: platform choice, dispatch
lib/common.sh     constants, state, build, shared JavaScript and commands
lib/ios.sh        iOS commands          lib/android.sh   Android commands
swift/shared/     gesture engine, orientation, inspector output
swift/<helper>/   simhid simweb simdev media throttle droidhid droidweb
```

## Limits

- iOS 27.2's inspector can't throttle, so `mobile ios network` shapes the dev server through a local proxy (`http://localhost:8900/`). Apple's Network Link Conditioner (Additional Tools for Xcode) throttles the whole Mac instead.
- iOS `push` runs no service-worker code: iOS 27.2 lists no service workers to the inspector, and the simulator can't receive real Web Push. Test the handler on Android.
- iOS native UI is found by OCR; Android has the accessibility tree.
- Android screenshots get a plain phone body with the corners and display cutout the device reports (emulator skins have no artwork); recordings stop after 180 s before Android 14.
- Built and tested with Xcode 27.2 (iOS 27.2 runtime) and an Android 16 emulator. Simulator internals change between Xcode releases.

## Credits

Wire formats and techniques learned from [facebook/idb](https://github.com/facebook/idb) (MIT), [ChrisThoma/devicehubctl](https://github.com/ChrisThoma/devicehubctl), [skarol/duoctl](https://github.com/skarol/duoctl), [artemnovichkov/hinge](https://github.com/artemnovichkov/hinge), [cameroncooke/AXe](https://github.com/cameroncooke/AXe), [google/ios-webkit-debug-proxy](https://github.com/google/ios-webkit-debug-proxy) and [appium/appium-remote-debugger](https://github.com/appium/appium-remote-debugger).

## License

MIT — see [LICENSE](LICENSE).
