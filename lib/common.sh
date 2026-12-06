# Shared by both platforms: constants, helpers, JavaScript snippets, and the commands that are the same
# everywhere. A platform file (ios.sh, android.sh) provides:
#   platform_init        select the device; export MOBILE_DEVICE and what its helpers need
#   hid CMD ARGS…        input helper (touch commands, buttons, keys)
#   web CMD ARGS…        browser-debugger helper (pages, eval, console, perf, net, reload)
#   screenshot FILE      full-resolution PNG of the screen
#   screen_text          visible text: "label<TAB>x y" in points
# and its own cmd_* functions. Coordinates are points everywhere (iOS points, Android dp = CSS px).

STATE_DIR="${TMPDIR:-/tmp}/mobile-sim"; mkdir -p "$STATE_DIR" "$ROOT/bin"   # bin/ is not in git: helpers are built on first use
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
ADB="$SDK/platform-tools/adb"; [[ -x "$ADB" ]] || ADB=$(command -v adb || true)
SHOT_SIZE=700          # default longest side of `shot`
TEXT_SETTLE=0.3        # seconds between the two reads that must agree before tapping text
THROTTLE_PORT=8900     # iOS `network`: the throttled origin, http://localhost:8900/

die() { echo "mobile: $*" >&2; exit 1; }

# Per-device state that outlives one command (orientation, live screen, recording, offline session…).
state_file() { echo "$STATE_DIR/$MOBILE_DEVICE.$1"; }
state_get() { cat "$(state_file "$1")" 2>/dev/null || echo "${2:-}"; }
state_set() { echo "$2" > "$(state_file "$1")"; }
state_rm() { rm -f "$(state_file "$1")"; }

# What is running, one device per line, its id first: booted simulators ("UDID  name"), connected Android devices.
booted_ios() { xcrun simctl list devices booted 2>/dev/null | sed -nE 's/^ *(.*) \(([0-9A-F-]{36})\) \(Booted\).*/\2  \1/p'; }
android_devices() { if [[ -n "$ADB" ]]; then "$ADB" devices 2>/dev/null | awk 'NR > 1 && $2 == "device" { print $1 }'; fi; }
# MOBILE_DEVICE, else the only device of the list in $1 ($2: what to say when there is none). With several it
# stops and lists them: another session may be driving one.
use_device() {
  if [[ -z "${MOBILE_DEVICE:-}" ]]; then
    [[ -n "$1" ]] || die "$2"
    [[ "$1" != *$'\n'* ]] || die "several devices are running: pick one with MOBILE_DEVICE=ID"$'\n'"$(sed 's/^/  /' <<< "$1")"
    MOBILE_DEVICE="${1%% *}"
  fi
  export MOBILE_DEVICE
}

# Builds bin/NAME from swift/shared/*.swift + swift/NAME/ when missing or older than its sources.
build() {
  local name="$1" bin="$ROOT/bin/$1" src
  for src in "$ROOT/swift/shared/"*.swift "$ROOT/swift/$name/"*; do
    [[ -x "$bin" && ! "$src" -nt "$bin" ]] || {
      xcrun swiftc -O -suppress-warnings -o "$bin" "$ROOT/swift/shared/"*.swift "$ROOT/swift/$name/main.swift" >/dev/null \
        || die "failed to build $name"
      return
    }
  done
}

img_size() { sips -g pixelWidth -g pixelHeight "$1" | awk '/pixelWidth/ { w = $2 } /pixelHeight/ { h = $2 } END { print w, h }'; }
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
# Web commands: an optional leading "-p MATCH" becomes MOBILE_PAGE, the page every later `web` call of this
# command picks (the web helper's default -p); the other arguments go to ARGS.
page_args() { ARGS=("$@"); if [[ "${1:-}" == -p ]]; then export MOBILE_PAGE="${2:?-p MATCH}"; ARGS=("${@:3}"); fi; }

# Text in a screenshot by OCR, as screen_text prints it (pixels to points: $SCALE).
ocr_text() { "$ROOT/bin/media" text "$1" | awk -F'\t' -v k="$SCALE" '{ split($2, b, " "); printf "%s\t%d %d\n", $1, b[1] / k, b[2] / k }'; }
# Text on screen -> centre of the first match ("x y"): exact (case-insensitive) first, then substring
# unless $2 is "exact". Lines are "label<TAB>x y".
find_text() {
  awk -F'\t' -v q="$1" -v m="${2:-}" '
    tolower($1) == tolower(q) && !e { e = $2 } index(tolower($1), tolower(q)) && !s { s = $2 }
    END { if (e) print e; else if (m != "exact" && s) print s }'
}
# The first of LABELs on screen within SECS, as "label<TAB>x y". MODE: exact (the whole label, any case), native
# (exact, and only the platform's own controls: native_text, Android), else substrings too. Never fatal: status 1
# when none showed.
wait_text() {
  local end=$((SECONDS + ${1%.*})) mode="$2" read=screen_text text l hit; shift 2
  if [[ "$mode" == native ]]; then read=native_text; mode=exact; fi
  while :; do
    text=$($read)
    for l in "$@"; do hit=$(find_text "$l" "$mode" <<< "$text"); [[ -z "$hit" ]] || { printf '%s\t%s\n' "$l" "$hit"; return; }; done
    (( SECONDS < end )) || return 1
    sleep "$TEXT_SETTLE"
  done
}
# Taps the first of LABELs once it is on screen and still (two reads agree), waiting up to SECS (MODE as
# wait_text); when time is up the latest read is used.
tap_text() {
  local end=$((SECONDS + ${1%.*})) mode="$2" hit last=""; shift 2
  while :; do
    hit=$(wait_text 0 "$mode" "$@") || hit=""
    [[ -n "$hit" && "$hit" == "$last" ]] && break
    if (( SECONDS >= end )); then [[ -n "$hit" ]] && break; die "no $(printf '"%s" or ' "$@" | sed 's/ or $//') on screen (try: text)"; fi
    last="$hit"; sleep "$TEXT_SETTLE"
  done
  sleep "$TEXT_SETTLE"   # a still frame can come a moment before a sheet accepts touches
  hid tap ${hit#*$'\t'} >/dev/null && echo "tap ${hit#*$'\t'} (\"${hit%%$'\t'*}\")"
}
# Asks the page in front for notification permission (as a user gesture) and answers the prompt; prints the
# permission. Asks unless granted: iOS reports "denied" for a web app that never asked.
ask_notifications() {
  if [[ "$(web eval "Notification.permission")" != granted ]]; then
    web eval "Notification.requestPermission(); 'asked'" >/dev/null
    tap_text 8 exact Allow >/dev/null; sleep 1   # the page sees the answer a moment after the prompt closes
  fi
  web eval "Notification.permission"
}

# JavaScript used on both platforms.
js_service_workers() {   # $1: list | update | unregister
  echo "(async () => {
    if (!navigator.serviceWorker) return 'no service worker support here (not a secure context?)';
    const regs = await navigator.serviceWorker.getRegistrations();
    if ('$1' == 'update') await Promise.all(regs.map(r => r.update()));
    if ('$1' == 'unregister') { await Promise.all(regs.map(r => r.unregister())); return 'unregistered ' + regs.length }
    return regs.length ? regs.map(r => { const w = r.active || r.waiting || r.installing;
      return r.scope + '  ' + (w ? w.scriptURL.replace(location.origin, '') + ' (' + w.state + ')' : '-') + (r.waiting ? '  update waiting' : '') }).join('\\n')
      + '\\ncontrols this page: ' + (navigator.serviceWorker.controller ? 'yes' : 'no') : 'none registered' })()"
}
JS_PAGE_TIMING="(() => { const n = performance.getEntriesByType('navigation')[0] || {}, r = performance.getEntriesByType('resource');
  const fcp = performance.getEntriesByName('first-contentful-paint')[0];
  return 'page (ms) ' + JSON.stringify({ttfb: Math.round(n.responseStart || 0), domContentLoaded: Math.round(n.domContentLoadedEventEnd || 0),
    load: Math.round(n.loadEventEnd || 0), fcp: fcp ? Math.round(fcp.startTime) : null, resources: r.length,
    transferKB: Math.round(r.reduce((s, e) => s + (e.transferSize || 0), 0) / 1024), domNodes: document.getElementsByTagName('*').length}) })()"
JS_STANDALONE="matchMedia('(display-mode: standalone)').matches"
# `frames`: a jank timeline from requestAnimationFrame — frames longer than $1 ms with their start time, touches
# and in-page route changes. Kept in the page until `frames stop` (a reload ends it).
js_frames_start() {
  echo "(() => { window.__mobileFrames?.stop(); const t0 = performance.now(), ev = [], gaps = [], long = $1;
    let last = 0, on = true, at = location.pathname + location.search;
    const mark = name => ev.push([performance.now() - t0, name]), touch = e => mark(e.type), types = ['touchstart', 'touchend', 'touchcancel'];
    const f = t => { if (last) { gaps.push(t - last); if (t - last > long) ev.push([last - t0, 'frame ' + Math.round(t - last) + ' ms']) }
      last = t; const now = location.pathname + location.search; if (now != at) { at = now; mark('route ' + now) } if (on) requestAnimationFrame(f) };
    requestAnimationFrame(f); types.forEach(t => addEventListener(t, touch, {capture: true, passive: true}));
    window.__mobileFrames = { stop() { on = false; types.forEach(t => removeEventListener(t, touch, {capture: true}));
      const s = [...gaps].sort((a, b) => a - b), n = s.length;
      return n + ' frames, ' + gaps.filter(g => g > long).length + ' over ' + long + ' ms, worst ' + Math.round(s[n - 1] || 0) + ' ms, median ' + Math.round(s[n >> 1] || 0) + ' ms'
        + ev.sort((a, b) => a[0] - b[0]).map(([t, e]) => '\\n' + Math.round(t) + ' ms  ' + e).join('') } };
    return 'recording frames over ' + long + ' ms (frames stop prints them)' })()"
}
JS_FRAMES_STOP="window.__mobileFrames ? (() => { const r = __mobileFrames.stop(); delete window.__mobileFrames; return r })() : 'not recording (frames start)'"

# Commands that are the same on both platforms.
for c in tap doubletap swipe pinch rotate twofinger edge; do eval "cmd_$c() { hid $c \"\$@\"; }"; done
cmd_gesture() { export PATH="$ROOT:$PATH"; hid gesture "$@"; }   # `run` steps can call `mobile` (this device: MOBILE_DEVICE)
for c in pages eval console reload net; do eval "cmd_$c() { web $c \"\$@\"; }"; done
cmd_perf() { web perf "$@"; page_args "$@"; web eval "$JS_PAGE_TIMING"; }
cmd_frames() {
  page_args "$@"; local act="${ARGS[0]:-}" ms="${ARGS[1]:-40}"
  case "$act" in
    start) [[ "$ms" =~ ^[0-9]+$ ]] || die "frames [-p MATCH] start [MS]"; web eval "$(js_frames_start "$ms")" ;;
    stop) web eval "$JS_FRAMES_STOP" ;;
    *) die "frames [-p MATCH] start [MS] | stop" ;;
  esac
}
cmd_sw() {
  page_args "$@"; local act="${ARGS[0]:-list}"
  [[ "$act" =~ ^(list|update|unregister)$ ]] || die "sw [-p MATCH] [list|update|unregister]"
  web eval "$(js_service_workers "$act")"
}
cmd_tapel() {
  # A real touch at the element's centre. Browser toolbars move the page on screen, so each tap checks itself:
  # a one-time listener reports where it landed; a miss is swallowed (nothing reaches the page), gives the
  # page's real origin, and is retried there.
  page_args "$@"; local sel ox oy xy ex ey tx ty hit ok hx hy
  sel=$(json_escape "${ARGS[0]:?tapel [-p MATCH] SELECTOR}")
  read -r ox oy <<< "$(state_get origin "0 0")"
  for attempt in 1 2 3; do
    xy=$(web eval "(() => { const e = document.querySelector(\"$sel\"); if (!e) return 'none';
      if ($attempt == 1) e.scrollIntoView({block: 'center'});
      const r = e.getBoundingClientRect(), v = visualViewport, opts = {capture: true, passive: false};
      const types = ['pointerdown', 'pointerup', 'touchstart', 'touchend', 'mousedown', 'mouseup', 'click'];
      let miss = false; const block = ev => { if (miss) { ev.preventDefault(); ev.stopImmediatePropagation() } };
      // The first of these that arrives (an iOS simulator tap can reach a page as mouse events only).
      const first = ev => { if (window.__mobileHit) return; const p = ev.touches?.[0] ?? ev; miss = !e.contains(ev.target);
        window.__mobileHit = [miss ? 0 : 1, (p.clientX - v.offsetLeft) * v.scale, (p.clientY - v.offsetTop) * v.scale]; block(ev) };
      ['pointerdown', 'touchstart', 'mousedown'].forEach(t => addEventListener(t, first, {capture: true}));
      types.forEach(t => addEventListener(t, block, opts));
      window.__mobileDone = () => { types.forEach(t => removeEventListener(t, block, opts)); ['pointerdown', 'touchstart', 'mousedown'].forEach(t => removeEventListener(t, first, {capture: true})) };
      setTimeout(window.__mobileDone, 3000);
      return Math.round((r.left + r.width / 2 - v.offsetLeft) * v.scale) + ' ' + Math.round((r.top + r.height / 2 - v.offsetTop) * v.scale) })()")
    [[ "$xy" != none && -n "$xy" ]] || die "no element matches \"${ARGS[0]}\""
    read -r ex ey <<< "$xy"; tx=$((ex + ox)); ty=$((ey + oy))
    hid tap "$tx" "$ty"
    # Waits for the touch to arrive (the simulator can take longer than a fixed pause: a late tap
    # read as a miss, was retried elsewhere, and the first one then hit the element anyway).
    hit=$(web eval "for (let i = 0; i < 50 && !window.__mobileHit; i++) await new Promise(r => setTimeout(r, 20));
      const h = window.__mobileHit; delete window.__mobileHit; window.__mobileDone?.(); return h ? h.map(Math.round).join(' ') : 'none'")
    if [[ "$hit" == none ]]; then ox=0; oy=0; continue; fi   # landed on browser chrome: retry from no offset
    read -r ok hx hy <<< "$hit"; ox=$((tx - hx)); oy=$((ty - hy)); state_set origin "$ox $oy"
    [[ "$ok" == 1 ]] && { echo "tap $tx $ty"; return; }
  done
  die "could not hit \"${ARGS[0]}\" (covered or off screen?)"
}
# Network profiles as Chrome DevTools' throttling menu has them: "LATENCY_MS DOWN UP" (bytes/s), or offline/online.
network_profile() {
  case "${1:-}" in
    offline|online) echo "$1" ;; slow-3g) echo "2000 50000 50000" ;; fast-3g) echo "563 180000 84375" ;; 4g) echo "170 1125000 375000" ;;
    *) die "network offline|slow-3g|fast-3g|4g|online" ;;
  esac
}
cmd_text() { screen_text; }
cmd_taptext() { tap_text "${2:-0}" "${3:-}" "${1:?taptext LABEL [waitSec] [exact]}"; }
cmd_shot() {
  local out; out=$(state_file shot.png)
  screenshot "$out"; sips -Z "${1:-$SHOT_SIZE}" "$out" >/dev/null
  # Inside a gesture's `run` step the fingers down are known: mark them on request.
  if [[ "${MOBILE_SHOW_TOUCHES:-}" == 1 && -n "${MOBILE_TOUCHES:-}" ]]; then
    "$ROOT/bin/media" mark "$out" "$out" "$MOBILE_SCREEN" "$MOBILE_TOUCHES" >/dev/null
  fi
  frame_shot "$out"; sips -Z "${1:-$SHOT_SIZE}" "$out" >/dev/null; echo "$out"
}
# A platform's record_begin FILE starts its recorder in the background and stores "PID FILE" as the rec state;
# record_end PID FILE stops it and leaves FILE complete.
cmd_record() {
  local rec; rec=$(state_get rec)
  case "${1:-}" in
    start)
      [[ -z "$rec" ]] || die "already recording (${rec#* })"
      local file="${2:-$(state_file "rec-$(date +%H%M%S).mp4")}"
      record_begin "$file"; echo "recording $file" ;;
    stop)
      [[ -n "$rec" ]] || die "not recording"
      state_rm rec; record_end "${rec%% *}" "${rec#* }"; echo "${rec#* }" ;;
    *) die "record start [FILE.mp4] | record stop" ;;
  esac
}
wait_exit() { for _ in $(seq 100); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; return 1; }   # up to 20 s
cmd_sheet() { "$ROOT/bin/media" sheet "${1:?sheet VIDEO [frames] [start] [end]}" "${1%.*}-sheet.png" "${@:2}"; }
cmd_gif() { "$ROOT/bin/media" gif "${1:?gif VIDEO [fps] [width] [start] [end]}" "${1%.*}.gif" "${@:2}"; }
