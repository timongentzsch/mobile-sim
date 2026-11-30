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
SHOT_SIZE=700          # default longest side of `shot`
TEXT_SETTLE=0.3        # seconds between the two reads that must agree before tapping text

die() { echo "mobile: $*" >&2; exit 1; }

# Per-device state that outlives one command (orientation, live screen, recording, offline session…).
state_file() { echo "$STATE_DIR/$MOBILE_DEVICE.$1"; }
state_get() { cat "$(state_file "$1")" 2>/dev/null || echo "${2:-}"; }
state_set() { echo "$2" > "$(state_file "$1")"; }
state_rm() { rm -f "$(state_file "$1")"; }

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
# Splits an optional leading "-p MATCH" into PAGE_ARGS (for web commands); the rest stays in ARGS.
page_args() { PAGE_ARGS=(); ARGS=("$@"); if [[ "${1:-}" == -p ]]; then PAGE_ARGS=(-p "$2"); ARGS=("${@:3}"); fi; }

# Text on screen -> centre of the first match ("x y"): exact (case-insensitive) first, then substring
# unless $2 is "exact". Lines are "label<TAB>x y".
find_text() {
  awk -F'\t' -v q="$1" -v m="${2:-}" '
    tolower($1) == tolower(q) && !e { e = $2 } index(tolower($1), tolower(q)) && !s { s = $2 }
    END { if (e) print e; else if (m != "exact" && s) print s }'
}
# Taps a label once it is on screen and still (two reads agree), waiting up to $2 seconds; when time is up the
# latest read is used.
tap_text() {
  local want="$1" mode="${3:-}" hit last="" end=$((SECONDS + ${2%.*}))
  while :; do
    hit=$(screen_text | find_text "$want" "$mode")
    [[ -n "$hit" && "$hit" == "$last" ]] && break
    if (( SECONDS >= end )); then [[ -n "$hit" ]] && break; die "no \"$want\" on screen (try: text)"; fi
    last="$hit"; sleep "$TEXT_SETTLE"
  done
  sleep "$TEXT_SETTLE"   # a still frame can come a moment before a sheet accepts touches
  hid tap $hit >/dev/null && echo "tap $hit (\"$want\")"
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

# Commands that are the same on both platforms.
for c in tap doubletap swipe pinch rotate twofinger edge gesture; do eval "cmd_$c() { hid $c \"\$@\"; }"; done
for c in pages eval console reload net; do eval "cmd_$c() { web $c \"\$@\"; }"; done
cmd_perf() { page_args "$@"; web perf ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "${ARGS[@]}"; web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "$JS_PAGE_TIMING"; }
cmd_sw() {
  page_args "$@"; local act="${ARGS[0]:-list}"
  [[ "$act" =~ ^(list|update|unregister)$ ]] || die "sw [-p MATCH] [list|update|unregister]"
  web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "$(js_service_workers "$act")"
}
cmd_text() { screen_text; }
cmd_taptext() { tap_text "${1:?taptext LABEL [waitSec] [exact]}" "${2:-0}" "${3:-}"; }
cmd_shot() {
  local out="$STATE_DIR/shot.png"
  screenshot "$out"; sips -Z "${1:-$SHOT_SIZE}" "$out" >/dev/null
  # Inside a gesture's `run` step the fingers down are known: mark them on request.
  if [[ "${MOBILE_SHOW_TOUCHES:-}" == 1 && -n "${MOBILE_TOUCHES:-}" ]]; then
    "$ROOT/bin/simvid" mark "$out" "$out" "$MOBILE_SCREEN" "$MOBILE_TOUCHES" >/dev/null
  fi
  frame_shot "$out"; sips -Z "${1:-$SHOT_SIZE}" "$out" >/dev/null; echo "$out"
}
cmd_sheet() { "$ROOT/bin/simvid" sheet "${1:?sheet VIDEO [frames] [start] [end]}" "${1%.*}-sheet.png" "${@:2}"; }
cmd_gif() { "$ROOT/bin/simvid" gif "${1:?gif VIDEO [fps] [width] [start] [end]}" "${1%.*}.gif" "${@:2}"; }
