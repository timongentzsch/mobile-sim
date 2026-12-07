# mobile-sim

Drive iOS simulators and Android emulators from the command line, headless, through one interface — built as an [Agent Skill](https://agentskills.io) for any agent that reads `SKILL.md` (Claude Code, Codex, OpenCode and others), and usable on its own.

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
| Browser debugger | Safari Web Inspector: eval, console, timelines, frame timing, network log | Chrome DevTools: eval, console, frame timing, network log |
| PWA | install to the Home Screen through Safari's own flow, service workers, site reset, offline and throttled networks (local proxy), notifications from the installed web app | install through Chrome's own flow, service workers, site reset, offline and throttled networks, push into the service worker |
| Settings, apps | dark mode, text size, contrast, locale, location, clean status bar, clipboard, native app install | same |
| Stats | CPU, memory, energy per process; footprint/vmmap/heap | top, meminfo |

How to use it — platform and device choice, coordinates (points, the same as CSS pixels), every command, the PWA loop and each platform's limits — is in [SKILL.md](SKILL.md), the file the agent reads; `mobile help` lists the commands.

## Requirements

- macOS on Apple silicon with **Xcode** and an iOS simulator runtime (`xcodebuild -downloadPlatform iOS`). Xcode's `swiftc` also builds the Android helpers.
- For Android, the **Android SDK** — no Android Studio or Java needed:

  ```sh
  curl -fsSL https://dl.google.com/android/cli/latest/darwin_arm64/android -o ~/.local/bin/android && chmod +x ~/.local/bin/android
  android --no-metrics sdk install emulator platform-tools system-images/android-36/google_apis_playstore/arm64-v8a
  android --no-metrics emulator create medium_phone    # or foldable_1_1
  ```

Nothing else is installed: the helpers are small Swift programs compiled on first use, using only system frameworks.

## Install

One checkout in `~/.agents/skills`, where Codex, OpenCode and other Agent Skills clients look, linked into `~/.claude/skills` for Claude Code when it is installed:

```sh
curl -fsSL https://raw.githubusercontent.com/timongentzsch/mobile-sim/main/install.sh | bash
```

Or by hand:

```sh
git clone https://github.com/timongentzsch/mobile-sim.git ~/.agents/skills/mobile-sim   # Codex, OpenCode, …
ln -s ~/.agents/skills/mobile-sim ~/.claude/skills/mobile-sim                           # Claude Code
```

Update by running the installer again (or `git pull` in the checkout). Use it directly as `~/.agents/skills/mobile-sim/mobile`, or put that folder on your `PATH`.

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

With both platforms running, name one: `mobile ios …` / `mobile android …` (more in [SKILL.md](SKILL.md)).

## How it works

- **iOS input** goes over XPC to the simulator's `dtuhidd` services — the path Xcode 27's DeviceHub uses. Rotation uses DeviceHub's orientation control or the legacy GSEvent; the iPhone Duo fold goes through SpringBoard's display service from a small helper running inside the simulator.
- **iOS web** speaks webinspectord's RPC on the simulator's inspector socket (what Safari's Develop menu uses).
- **Android input** uses the emulator console's multitouch events, so fingers can stay down across steps; **Android web** is the Chrome DevTools Protocol over `adb forward`, with Foundation's WebSocket client.
- One gesture engine and orientation mapping (`swift/shared/`) serves both platforms; each helper only adds its transport.

```
mobile            entry point: platform choice, dispatch, `mobile help`
lib/common.sh     constants, state, build, shared JavaScript and commands
lib/ios.sh        iOS commands          lib/android.sh   Android commands
swift/shared/     gesture engine and orientation mapping, inspector values, page choice, request log, frame summary
swift/<helper>/   simhid    iOS input over XPC to dtuhidd
                  simweb    Safari inspector over webinspectord
                  simdev    runs inside the iOS simulator: hinge, display swap, stats
                  media     video, OCR, frames, images
                  throttle  iOS network proxy
                  droidhid  Android touch through the emulator console
                  droidweb  Chrome DevTools
```

State lives in `$TMPDIR/mobile-sim/`, per device (`<device>.shot.png`, `<device>.rec`, …), so sessions on different devices don't overwrite each other. Built helpers live in `~/Library/Caches/mobile-sim/<checksum of swift/>/` (`$XDG_CACHE_HOME/mobile-sim/` when set), outside the skill's folder, which may be read-only.

`evals/triggers.json` lists prompts that should and shouldn't load the skill; `python3 evals/run_triggers.py` measures how often an agent (Claude Code or Codex) loads it.

## Limits

What each simulator can't do is listed in [SKILL.md › Limits](SKILL.md#limits). Built and tested with Xcode 27.2 (iOS 27.2 runtime) and an Android 16 emulator; simulator internals change between Xcode releases.

## Credits

Wire formats and techniques learned from [facebook/idb](https://github.com/facebook/idb) (MIT), [ChrisThoma/devicehubctl](https://github.com/ChrisThoma/devicehubctl), [skarol/duoctl](https://github.com/skarol/duoctl), [artemnovichkov/hinge](https://github.com/artemnovichkov/hinge), [cameroncooke/AXe](https://github.com/cameroncooke/AXe), [google/ios-webkit-debug-proxy](https://github.com/google/ios-webkit-debug-proxy) and [appium/appium-remote-debugger](https://github.com/appium/appium-remote-debugger).

## License

MIT — see [LICENSE](LICENSE).
