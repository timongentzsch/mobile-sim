---
name: mobile-sim
description: Operates and inspects iPhone and Android simulators and emulators (touch, gestures, typing, screenshots, recordings, app and Home Screen install) and debugs the pages in them with Safari Web Inspector or Chrome DevTools (console, network, performance, service workers, push, offline and slow networks). Mainly for testing web apps and PWAs on phones. Use when something has to be tried, seen or captured on an iPhone or Android device, web or not (a layout, keyboard, gesture or animation that misbehaves in iOS Safari or Chrome on Android, a PWA that won't install, update or notify, phone screenshots), even if no simulator is mentioned. Not for giving the user a link to open on their own device (live-preview), desktop responsive or device-emulation tests, or building and shipping native apps.
license: MIT
compatibility: macOS on Apple silicon with Xcode (iOS simulator runtime); for Android, the Android SDK (emulator, platform-tools). Helpers compile on first use with Xcode's swiftc.
---

# mobile-sim

```
<this skill's folder>/mobile [ios|android] COMMAND [ARGS]      # `mobile help` lists every command
```
(`<this skill's folder>` is the directory holding this SKILL.md, e.g. `~/.agents/skills/mobile-sim`)

- Platform: the first argument, else `MOBILE_PLATFORM`, else whichever one is running. Device: `MOBILE_DEVICE` (UDID / adb serial), else the only booted one — with several booted it stops and lists them (another session may be driving one).
- Coordinates are **points as currently shown** on both platforms (iOS points, Android dp) — the same units as CSS px in the page, so `getBoundingClientRect` values, `text` output and `tap` agree. `size` prints width, height and the pixel scale (screenshot px = points × scale).
- Every command exits non-zero with a reason.
- Setup (Xcode runtime, Android SDK and AVD without Android Studio): [README.md › Requirements](README.md#requirements). Then `mobile ios devices` and `mobile ios boot NAME` with a name it lists (Android: `mobile android devices` lists AVDs, e.g. `boot medium_phone`). First Chrome start on Android: `mobile taptext "Use without an account"`, then `No thanks`, `Got it`.

## Commands

| Area | Commands |
|---|---|
| Device | `devices` · `boot NAME` (headless) · `size` · `shot [px]` (in a device frame: iOS its DeviceKit one, Android a plain body with its reported corners and display cutout; `MOBILE_FRAME=0` bare) |
| Touch | `tap X Y [hold]` (held 0.15 s by default: iOS glass buttons ignore shorter touches) · `doubletap` · `swipe X1 Y1 X2 Y2 [sec] [hold]` · `pinch CX CY R1 R2 [sec]` · `rotate CX CY R DEG [sec]` · `twofinger X1 Y1 X2 Y2 [sec]` |
| Scripted gesture | `gesture "down X Y [X2 Y2]; move X Y [X2 Y2] [sec]; hold SEC; run CMD; up"` — fingers stay down between steps; `run` executes a shell command mid-gesture, with `mobile` on PATH for this device (`run mobile ios shot 400`, `run mobile ios eval …`) |
| System | `edge left\|right\|top\|bottom\|topright [sec]` (back/forward, notifications, home, Control Center) · `button NAME [hold]` · `buttons` (every name `button` takes) · `type TEXT` · `key CODE` |
| Screen | `text` (visible text with centre; Android: accessibility tree, iOS: OCR) · `taptext LABEL [wait] [exact]` · `orient portrait\|landscape-left\|landscape-right\|pud` (iOS also `faceup\|facedown`) · `hinge [DEG [sec]]` (iPhone Duo: no DEG prints the angle; foldable AVD: `hinge DEG`, below 90 folds; later commands follow the live screen) |
| Apps | `open URL` · `launch ID` · `kill ID` · `apps` · `openapp LABEL` (Home Screen, web apps too) · `install APP.app\|APK` · `install-pwa URL` (the browser's own Add to Home Screen; PWA loop) · `webapps` (iOS: installed web apps) · `uninstall ID` (always names its target; iOS also a web app by title or URL; Android `chrome-shortcuts` removes all of Chrome's plain web shortcuts) · `clipboard [TEXT]` (get / set; Android goes through the Chrome page in front) |
| Settings | `appearance light\|dark` · `contrast enabled\|disabled` · `textsize NAME` (iOS size names) · `locale de-DE` · `location LAT LON` (iOS: `location clear`) · `statusbar [clean\|clear]` (09:41) |
| Web | `pages` · `eval [-p M] JS` (runs as a user gesture; top-level await — multi-statement code with await ends in `return`; prints console output it caused) · `console [-p M] [sec]` · `reload` · `tapel [-p M] SELECTOR` (a real touch at the element, checked where it landed) · `perf [-p M] [sec]` · `frames [-p M] start [ms]` … `frames stop` (frames slower than ms, default 40, with touches and route changes) · `net [-p M] [sec] [reload]` · `sw [-p M] [list\|update\|unregister]` · `reset-site [-p M]` (storage, caches, service workers and cookies, HttpOnly ones too; then reloads) · `network offline\|slow-3g\|fast-3g\|4g\|online` (page and service worker; iOS: `network PROFILE DEV_PORT` once, then open the page through `http://localhost:8900/`; `network stop` ends the proxy) |
| Push | `push-permission [APP]` · `push TITLE [BODY] [APP]` — iOS: a real notification from the installed web app (`APP`: its title or URL; default the newest); Android: the service worker's `push` handler of the page in front runs with `event.data` = `{title, body}` |
| Stats | `stats [MATCH]` (per process) · `mem MATCH\|PID [footprint\|vmmap\|heap]` (iOS: the busiest match unless a pid is given) · `mem PACKAGE` (Android: meminfo) |
| Video | `record start [FILE]` · `record stop` · `sheet VIDEO [frames] [start] [end]` (one labelled grid image) · `gif VIDEO [fps] [width] [start] [end]` |

`-p M` picks a page by URL or title; default: the page in front (iOS, right after `openapp`: it waits up to 5 s for the app's page to load rather than take a Safari tab behind it; Android tells an installed web app's page from Chrome tabs by the activity in front). `MOBILE_SHOW_TOUCHES=1`: touch indicators (iOS draws dots on sheets/GIFs and on `shot` inside `gesture … run`; Android shows its own dots in recordings). `MOBILE_DISPLAY=N`: the iOS display `shot`, `text` and `record` use (default: the live one).

## Working efficiently

- Prefer text: read state with `eval`, act with `tapel` / `taptext`; take a small `shot 400` only for visuals.
- Animations: `record start`, drive with `gesture` (`hold` / `run` to freeze mid-gesture), `record stop`, then read one `sheet VIDEO 12`. Jank: `frames start`, drive, `frames stop` — which frames were slow and when, next to the touches.
- Batch steps in one shell call. iOS allows one inspector client per page: don't run web commands in parallel there.

## PWA loop

1. Serve locally. `open http://localhost:PORT/` works on both (Android sets up `adb reverse`): a secure context, so service workers work.
2. Install once with `install-pwa URL`, which goes through the browser's own install flow and waits for each sheet.
   - iOS (portrait, ~45 s): Safari's page menu → Share → View More → Add to Home Screen → Add; prints the label for `openapp`. `webapps` lists installed web apps.
   - Android (~25 s): Chrome first asks Google's server for a WebAPK; for localhost it refuses and adds a shortcut, which the launcher asks to confirm. Without internet that attempt takes up to 60 s first; `install-pwa` gives up 90 s after Chrome's Install. A manifest Chrome doesn't find installable (e.g. no icon of 144 px or more) gives a plain bookmark that opens in a Chrome tab, not standalone. In the installed web app `text` / `taptext` read the page by OCR when Chrome shows only a bare "Web View" to accessibility.
   Then `openapp NAME` (Android: the manifest's `short_name`); `eval "matchMedia('(display-mode: standalone)').matches"` is true.
3. `push-permission` once; then edit → `reload` → `eval` / `tapel` / `gesture` / `console 3` / `perf 3` / `frames start`…`stop` / `net reload` / `orient`.
4. Offline and slow networks: `network offline` (or `slow-3g`) / `net reload` / `network online`. Android emulates it in Chrome for the page and its service workers. iOS's inspector can't, so a local proxy shapes the dev server: `mobile ios network slow-3g 8080`, then `open http://localhost:8900/` (one origin for all profiles; offline refuses connections). To throttle the whole Mac instead, use Apple's Network Link Conditioner (Additional Tools for Xcode). `reset-site` returns to a first visit.

## Limits

- iOS: `network` covers only the dev server behind the proxy (a different origin from the server's own port), not other hosts; its port 8900 serves one simulator at a time. `push` runs no service-worker code (iOS lists no service workers to the inspector; no real Web Push in the simulator) — test the handler on Android.
- iOS: a refused notification permission sticks until the web app is removed (`uninstall`, add again). Native UI is read by OCR (icons without text need coordinates). iPhone apps don't rotate upside down. Duo inner-screen shots are unframed; its orientation is read from an open page, else assumed landscape-right (how it unfolds). Its panel sits a quarter turn from the device, so `orient` turns the device a quarter further (UI `portrait` = device on its left side); it can also be upside down. Taps, swipes and `gesture` land where aimed there, upright and sideways (checked against the page's pointer events).
- Android: touch (and what taps: `taptext`, `tapel`, `openapp`, `install-pwa`) needs an emulator — it goes through the emulator console; a USB device gets the other commands. Screenshots get a plain phone body (emulators report no corner radius: a typical one is drawn). Simulate a display cutout with `adb shell cmd overlay enable com.android.internal.display.cutout.emulation.hole` (`corner`, `tall`, `double`, `waterfall`; `disable` undoes it); a page sees it only as `env(safe-area-inset-*)` installed full screen with `viewport-fit=cover` (0 in a Chrome tab). Recordings stop after 180 s before Android 14; localhost installs are Chrome shortcuts, not WebAPKs (share targets and app info differ); `clipboard` needs a Chrome page in front; a page needs Chrome's location permission before `location` reaches it.
- CPU/energy come from the Mac's CPU — compare runs on the same machine. iPhone Camera Control isn't simulated.
- Sandboxed agents can't reach simulators or emulators (Codex workspace-write blocks CoreSimulator's connection and adb's localhost server, and the first build writes to `~/Library/Caches`): run `mobile` outside the sandbox, or approve it to run unsandboxed.
- Tested with Xcode 27.2 (iOS 27.2 runtime) and an Android 16 (API 36) emulator; simulator internals change between Xcode releases.
