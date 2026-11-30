# iOS simulator (Xcode DeviceHub). Platform contract: see common.sh. Needs only Xcode.

booted_udid() { xcrun simctl list devices booted | awk 'match($0, /[0-9A-F-]{36}/) && !u { u = substr($0, RSTART, RLENGTH) } END { print u }'; }

platform_init() {
  export MOBILE_DEVICE="${MOBILE_DEVICE:-$(booted_udid)}"
  [[ -n "$MOBILE_DEVICE" ]] || die "no booted iOS simulator (mobile ios boot \"iPhone 18 Pro Max\")"
  build simhid; build simweb; build simvid; build_simdev
  # iPhone Duo: on the inner screen (after `hinge`), touches go to its digitizer (target 3) in its own
  # coordinates and screenshots/recordings default to display 3.
  local live panel; read -r live panel <<< "$(state_get screen outer)"
  SCREEN="$live"; DISPLAY_ID="${MOBILE_DISPLAY:-1}"
  if [[ "$live" == inner ]]; then export MOBILE_TARGET=3 MOBILE_PANEL="$panel"; DISPLAY_ID="${MOBILE_DISPLAY:-3}"; fi
  export MOBILE_ORIENT="$(state_get "orient.$SCREEN" portrait)"
}
# simdev runs inside the simulator; signed with the entitlement SpringBoard's display service checks.
build_simdev() {
  local bin="$ROOT/bin/simdev" src="$ROOT/swift/simdev"
  [[ -x "$bin" && ! "$src/main.m" -nt "$bin" && ! "$src/simdev.entitlements" -nt "$bin" ]] && return
  xcrun -sdk iphonesimulator clang -fobjc-arc -O2 -arch arm64 -mios-simulator-version-min=17.0 -framework Foundation -framework CoreMotion \
    -Wl,-sectcreate,__TEXT,__entitlements,"$src/simdev.entitlements" "$src/main.m" -o "$bin" && codesign -f -s - "$bin" 2>/dev/null \
    || die "failed to build simdev"
}
hid() {
  # While recording, contacts are logged next to the video (touch indicators on sheets/GIFs).
  local rec file; rec=$(state_get rec)
  if [[ -n "$rec" ]]; then file="${rec#* }"; export MOBILE_TOUCHLOG="${file%.*}.touches"; fi
  "$ROOT/bin/simhid" "$@"
}
web() { "$ROOT/bin/simweb" "$@"; }
dev() { xcrun simctl spawn "$MOBILE_DEVICE" "$ROOT/bin/simdev" "$@"; }
framed() { [[ "${MOBILE_FRAME:-1}" == 1 && "$DISPLAY_ID" == 1 ]]; }   # frame artwork exists for the main display
screenshot() { xcrun simctl io "$MOBILE_DEVICE" screenshot --display="$DISPLAY_ID" $(framed && echo --mask=alpha) "$1" >/dev/null 2>&1; }
frame_shot() { framed && "$ROOT/bin/simvid" frame "$1" "$1" "$(hid chrome)" "$MOBILE_ORIENT" >/dev/null || true; }
screen_text() {   # Vision OCR: iOS has no element tree for other apps
  local f="$STATE_DIR/ocr.png" k; k=$(hid scale)
  xcrun simctl io "$MOBILE_DEVICE" screenshot --display="$DISPLAY_ID" "$f" >/dev/null 2>&1
  "$ROOT/bin/simvid" text "$f" | awk -F'\t' -v k="$k" '{ split($2, b, " "); printf "%s\t%d %d\n", $1, b[1] / k, b[2] / k }'
}

# Device
cmd_devices() { xcrun simctl list devices available | grep -E '^\s+\S' | sed -E 's/^ +//'; }
cmd_boot() {
  local udid; udid=$(xcrun simctl list devices available | awk -v n="${1:?boot NAME}" 'index($0, n " (") && match($0, /[0-9A-F-]{36}/) { print substr($0, RSTART, RLENGTH); exit }')
  [[ -n "$udid" ]] || die "no simulator named \"$1\" (try: devices)"
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" >/dev/null && echo "booted $1 ($udid)"
}
cmd_size() { echo "$(hid size) $(hid scale)"; }

# Input
cmd_button() { hid button "$@"; }
cmd_buttons() { hid buttons; }
cmd_type() { hid type "$@"; }
cmd_key() { hid key "$@"; }

cmd_orient() {
  local o="${1:-}" wide
  [[ "$o" =~ ^(portrait|pud|landscape-left|landscape-right|faceup|facedown)$ ]] || die "orient portrait|landscape-left|landscape-right|pud|faceup|facedown"
  if [[ "$o" == pud ]] && ! xcrun simctl list devices | grep -F "$MOBILE_DEVICE" | grep -q iPad; then
    echo "iPhone UI stays $MOBILE_ORIENT (apps don't rotate upside down)"; return
  fi
  # Runtimes with device motion (iPhone Duo: it has a hinge sensor) rotate through DeviceHub's orientation
  # control; others only through the legacy GSEvent, as idb decides. Remembered per device.
  local via; via=$(state_get rotation)
  [[ -n "$via" ]] || { via=$(dev hinge >/dev/null 2>&1 && echo control || echo gsevent); state_set rotation "$via"; }
  if [[ "$via" == control ]]; then hid orient "$o"
  elif [[ "$o" != face* ]]; then local codes=(portrait:1 pud:2 landscape-left:3 landscape-right:4) c
    for c in "${codes[@]}"; do [[ "${c%%:*}" == "$o" ]] && hid purple-orient "${c#*:}"; done
  fi
  [[ "$o" == face* ]] && { echo "$o"; return; }
  # Check it turned (screenshot shape), then wait for the rotation animation to finish.
  sleep 1; screenshot "$STATE_DIR/orient.png"; read -r w h <<< "$(img_size "$STATE_DIR/orient.png")"
  [[ "$o" == landscape-* ]] && wide=1 || wide=0
  (( (w > h) == wide )) || die "the screen did not rotate to $o"
  state_set "orient.$SCREEN" "$o"; sleep 1.2; echo "$o"
}

cmd_hinge() {
  local from; from=$(dev hinge) || die "no hinge on this device"
  [[ $# -gt 0 ]] || { echo "$from ($SCREEN screen live)"; return; }
  # Hand the display over through SpringBoard's display service (touch routing follows it), then sweep the
  # angle sensor so apps read the new angle.
  dev swap "$1" "${2:-1}" || die "SpringBoard refused the fold"
  hid hinge "$1" 0.3 "$from"; sleep 1
  local f="$STATE_DIR/hinge.png" w h o
  xcrun simctl io "$MOBILE_DEVICE" screenshot --display=1 "$f" >/dev/null 2>&1
  if "$ROOT/bin/simvid" black "$f"; then   # the outer screen goes dark when the inner one takes over
    xcrun simctl io "$MOBILE_DEVICE" screenshot --display=3 "$f" >/dev/null 2>&1; read -r w h <<< "$(img_size "$f")"
    state_set screen "inner $(( (w < h ? w : h) / 3 ))x$(( (w < h ? h : w) / 3 ))"   # native panel in points (portrait)
    # Its UI orientation: an open page knows it; else the screenshot's shape (iOS 27.2 unfolds to landscape-secondary).
    case "$(web eval "screen.orientation.type" 2>/dev/null || true)" in
      landscape-primary) o=landscape-left ;; landscape-secondary) o=landscape-right ;; portrait-*) o=portrait ;;
      *) (( w > h )) && o=landscape-right || o=portrait ;;
    esac
    state_set orient.inner "$o"; echo "hinge $1: inner screen live"
  else
    state_set screen outer; echo "hinge $1: outer screen live"
  fi
  state_rm origin
}

# Apps
cmd_open() { xcrun simctl openurl "$MOBILE_DEVICE" "${1:?open URL}" && echo "opened $1"; }
cmd_launch() { xcrun simctl launch "$MOBILE_DEVICE" "${1:?launch BUNDLE}" >/dev/null && echo "launched $1"; }
cmd_kill() { xcrun simctl terminate "$MOBILE_DEVICE" "${1:?kill BUNDLE}"; }
cmd_apps() { xcrun simctl listapps "$MOBILE_DEVICE" | grep -oE '^ {4}"?[A-Za-z0-9.-]+"? = ' | tr -d ' "='; }
cmd_openapp() {
  # Home Screen app (web apps included) by its label: page through the Home Screen, tap the icon above the label.
  local want="${1:?openapp LABEL}" hit w h; read -r w h <<< "$(hid size)"
  hid button home >/dev/null; sleep 1; hid button home >/dev/null; sleep 1.2   # out of any app, then page 1
  for _ in 1 2 3 4 5 6; do
    hit=$(screen_text | find_text "$want" exact); [[ -n "$hit" ]] && break
    hid swipe $((w * 70 / 100)) $((h / 2)) $((w * 10 / 100)) $((h / 2)) 0.25 >/dev/null; sleep 1.2   # inside the app area (Duo: status column at the right)
  done
  [[ -n "$hit" ]] || die "no Home Screen app labelled \"$want\""
  read -r x y <<< "$hit"; hid tap "$x" $((y - 34)) >/dev/null && echo "opened $want"
}
# Installed web apps are web clips in the simulator's data folder; each has its own push bundle id.
web_clip() {   # $1: title or URL part (empty: newest) -> clip folder
  local clips c t u; clips="$(xcrun simctl getenv "$MOBILE_DEVICE" HOME)/Library/WebClips"
  for c in $(ls -td "$clips"/*.webclip 2>/dev/null); do
    [[ -f "$c/Info.plist" ]] || continue   # iOS may still be writing a new one
    t=$(plutil -extract Title raw "$c/Info.plist" 2>/dev/null); u=$(plutil -extract URL raw "$c/Info.plist" 2>/dev/null)
    [[ -z "${1:-}" || "$t" == "$1" || "$u" == *"$1"* ]] && { echo "$c"; return; }
  done
  die "no installed web app${1:+ matching \"$1\"} (SKILL.md: Installing a PWA)"
}
clip_value() { plutil -extract "$2" raw "$1/Info.plist"; }
cmd_install() { xcrun simctl install "$MOBILE_DEVICE" "${1:?install APP.app}" && echo "installed $(plutil -extract CFBundleIdentifier raw "$1/Info.plist" 2>/dev/null || echo "$1")"; }
cmd_uninstall() {
  # A native app by bundle id, else an installed web app by title or URL.
  if [[ -n "${1:-}" ]] && cmd_apps | grep -qxF "$1"; then xcrun simctl uninstall "$MOBILE_DEVICE" "$1" && echo "uninstalled $1"; return; fi
  local clip; clip=$(web_clip "${1:-}"); rm -rf "$clip"
  xcrun simctl spawn "$MOBILE_DEVICE" launchctl kickstart -k user/foreground/com.apple.SpringBoard >/dev/null 2>&1; sleep 4
  echo "uninstalled web app $(basename "$clip")"
}

# Settings
cmd_appearance() { xcrun simctl ui "$MOBILE_DEVICE" appearance ${1:+"$1"}; }
cmd_contrast() { xcrun simctl ui "$MOBILE_DEVICE" increase_contrast ${1:+"$1"}; }
cmd_textsize() { xcrun simctl ui "$MOBILE_DEVICE" content_size ${1:+"$1"}; }
cmd_location() {
  [[ "${1:-}" == clear ]] && { xcrun simctl location "$MOBILE_DEVICE" clear; return; }
  xcrun simctl location "$MOBILE_DEVICE" set "${1:?location LAT LON|clear},${2:?location LAT LON}" && echo "location $1,$2"
}
cmd_locale() {   # applies to apps started afterwards; Safari and web apps are restarted
  local l="${1:?locale de-DE}"; l="${l//-/_}"
  xcrun simctl spawn "$MOBILE_DEVICE" defaults write -g AppleLocale "$l"
  xcrun simctl spawn "$MOBILE_DEVICE" defaults write -g AppleLanguages -array "${l%%_*}"
  xcrun simctl terminate "$MOBILE_DEVICE" com.apple.mobilesafari 2>/dev/null || true; xcrun simctl terminate "$MOBILE_DEVICE" com.apple.webapp 2>/dev/null || true
  echo "locale $l (Safari restarted; reopen the page)"
}
cmd_statusbar() {
  if [[ "${1:-clean}" == clear ]]; then xcrun simctl status_bar "$MOBILE_DEVICE" clear; echo "status bar live"; return; fi
  xcrun simctl status_bar "$MOBILE_DEVICE" override --time 9:41 --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --operatorName "" --batteryState charged --batteryLevel 100 && echo "status bar clean (9:41)"
}

# Web
cmd_tapel() {
  # Safari's toolbars move the page on screen, so each tap checks itself: a one-time listener reports where
  # the touch landed; a miss is swallowed (nothing reaches the page), gives the page's real origin, retries.
  page_args "$@"; local sel ox oy xy ex ey tx ty hit ok hx hy
  sel=$(json_escape "${ARGS[0]:?tapel [-p MATCH] SELECTOR}")
  read -r ox oy <<< "$(state_get origin "0 0")"
  for attempt in 1 2 3; do
    xy=$(web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "(() => { const e = document.querySelector(\"$sel\"); if (!e) return 'none';
      if ($attempt == 1) e.scrollIntoView({block: 'center'});
      const r = e.getBoundingClientRect(), v = visualViewport, opts = {capture: true, passive: false};
      const types = ['pointerdown', 'pointerup', 'touchstart', 'touchend', 'mousedown', 'mouseup', 'click'];
      let miss = false; const block = ev => { if (miss) { ev.preventDefault(); ev.stopImmediatePropagation() } };
      addEventListener('pointerdown', ev => { miss = !e.contains(ev.target);
        window.__mobileHit = [miss ? 0 : 1, (ev.clientX - v.offsetLeft) * v.scale, (ev.clientY - v.offsetTop) * v.scale]; block(ev) }, {capture: true, once: true});
      types.forEach(t => addEventListener(t, block, opts));
      window.__mobileDone = () => types.forEach(t => removeEventListener(t, block, opts)); setTimeout(window.__mobileDone, 3000);
      return Math.round((r.left + r.width / 2 - v.offsetLeft) * v.scale) + ' ' + Math.round((r.top + r.height / 2 - v.offsetTop) * v.scale) })()")
    [[ "$xy" != none && -n "$xy" ]] || die "no element matches \"${ARGS[0]}\""
    read -r ex ey <<< "$xy"; tx=$((ex + ox)); ty=$((ey + oy))
    hid tap "$tx" "$ty"; sleep 0.15   # let the trailing click meet the listener
    hit=$(web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "(() => { const h = window.__mobileHit; delete window.__mobileHit; window.__mobileDone?.(); return h ? h.map(Math.round).join(' ') : 'none' })()")
    if [[ "$hit" == none ]]; then ox=0; oy=0; continue; fi   # landed on browser chrome: retry from no offset
    read -r ok hx hy <<< "$hit"; ox=$((tx - hx)); oy=$((ty - hy)); state_set origin "$ox $oy"
    [[ "$ok" == 1 ]] && { echo "tap $tx $ty"; return; }
  done
  die "could not hit \"${ARGS[0]}\" (covered or off screen?)"
}
cmd_reset_site() {
  # Everything a PWA keeps for this origin, then a reload, so the next load is a first visit.
  page_args "$@"
  web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "(async () => { const done = [];
    if (self.caches) { const k = await caches.keys(); await Promise.all(k.map(n => caches.delete(n))); done.push(k.length + ' caches') }
    if (indexedDB.databases) { const d = await indexedDB.databases(); d.forEach(x => indexedDB.deleteDatabase(x.name)); done.push(d.length + ' databases') }
    done.push(localStorage.length + sessionStorage.length + ' storage keys'); localStorage.clear(); sessionStorage.clear();
    const c = document.cookie.split(';').filter(Boolean); c.forEach(x => document.cookie = x.split('=')[0].trim() + '=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/'); done.push(c.length + ' cookies');
    if (navigator.serviceWorker) { const r = await navigator.serviceWorker.getRegistrations(); await Promise.all(r.map(x => x.unregister())); done.push(r.length + ' service workers') }
    setTimeout(() => location.reload(), 50); return 'cleared ' + done.join(', ') })()"
}
cmd_network() { die "network: the iOS 27.2 inspector has no throttling and can't block service-worker requests, and the simulator shares the Mac's network; stop the dev server for offline, or use Android"; }

cmd_clipboard() {
  if [[ $# -gt 0 ]]; then printf '%s' "$1" | xcrun simctl pbcopy "$MOBILE_DEVICE" && echo copied; else xcrun simctl pbpaste "$MOBILE_DEVICE"; echo; fi
}

# Push to an installed web app (a real notification as that app; iOS runs no service-worker code for it).
cmd_push_permission() {
  local clip title state; clip=$(web_clip "${1:-}"); title=$(clip_value "$clip" Title)
  cmd_openapp "$title" >/dev/null
  # Wait for the app's own (standalone) page, then ask like a user would: a tap that requests, then Allow.
  for _ in $(seq 10); do web eval "$JS_STANDALONE && document.readyState == 'complete'" 2>/dev/null | grep -q true && break; sleep 2; done
  # iOS reports "denied" for a web app that never asked, so ask unless granted.
  if web eval "(() => { if (Notification.permission == 'granted') return 'granted';
      const b = document.createElement('button'); b.id = '__mobileperm'; b.textContent = 'Allow notifications';
      b.style.cssText = 'position:fixed;inset:40% 10% auto;z-index:2147483647;font-size:24px;padding:24px';
      b.onclick = () => { Notification.requestPermission(); b.remove() }; document.body.append(b); return 'asking' })()" | grep -q asking; then
    cmd_tapel "#__mobileperm" >/dev/null 2>&1 || true   # the button removes itself, so tapel can't confirm the hit
    tap_text Allow 8 exact >/dev/null; sleep 1
  fi
  state=$(web eval "Notification.permission"); echo "$title notifications: $state"
  [[ "$state" == granted ]] || die "a refusal stays until the app is removed (uninstall, add it again)"
}
cmd_push() {
  local clip title out; clip=$(web_clip "${3:-}"); title=$(clip_value "$clip" Title)
  out=$(printf '{"aps":{"alert":{"title":"%s","body":"%s"},"sound":"default"}}' "$(json_escape "${1:?push TITLE [BODY] [APP]}")" "$(json_escape "${2:-}")" \
    | xcrun simctl push "$MOBILE_DEVICE" "$(clip_value "$clip" PlaceholderBundleIdentifier)" - 2>&1) \
    || { grep -q "not authorized" <<< "$out" && die "$title may not send notifications yet (push-permission)"; die "$out"; }
  echo "pushed to $title"
}

# Stats and video
cmd_stats() { dev stats "$@"; }
cmd_mem() {
  # The Mac's own tools read simulator processes without root; the process is picked inside the simulator.
  local pid; pid=$(dev stats "${1:?mem MATCH [footprint|vmmap|heap]}" 0.05 | awk 'NR == 2 && $2 ~ /^[0-9]+$/ { print $2 }')
  [[ -n "$pid" ]] || die "no process matching \"$1\" (try: stats)"
  case "${2:-footprint}" in
    footprint) footprint "$pid" 2>/dev/null | sed -n '2p;5,20p' ;;
    vmmap) vmmap --summary "$pid" 2>/dev/null | grep -v '^DYLD_SHARED_REGION' | sed -n '/^Physical footprint/,/^$/p;/^REGION TYPE/,/^TOTAL/p' | head -45 ;;
    heap) heap -s "$pid" 2>/dev/null | grep -E '^All zones: .*bytes' | head -1; heap -s "$pid" 2>/dev/null | sed -n '/COUNT/,+22p' | grep -v '=====' ;;
    *) die "mem MATCH [footprint|vmmap|heap]" ;;
  esac
}
cmd_record() {
  local rec; rec=$(state_get rec)
  case "${1:-}" in
    start)
      [[ -z "$rec" ]] || die "already recording (${rec#* })"
      local file="${2:-$STATE_DIR/rec-$(date +%H%M%S).mp4}"; rm -f "${file%.*}.touches" "${file%.*}.start"
      xcrun simctl io "$MOBILE_DEVICE" recordVideo --codec=h264 --display="$DISPLAY_ID" --force "$file" > "${file%.*}.log" 2>&1 &
      state_set rec "$! $file"
      # The first frame is captured when simctl says so: stamp that moment to align touch indicators.
      for _ in $(seq 50); do grep -q "Recording started" "${file%.*}.log" 2>/dev/null && break; sleep 0.1; done
      perl -MTime::HiRes=time -e 'printf "%.4f\n", time' > "${file%.*}.start"
      echo "recording $file" ;;
    stop)
      [[ -n "$rec" ]] || die "not recording"
      local pid="${rec%% *}" file="${rec#* }"; state_rm rec
      kill -INT "$pid" 2>/dev/null || true
      while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done   # until the file is finalised
      rm -f "${file%.*}.log"; echo "$file" ;;
    *) die "record start [file.mp4] | record stop" ;;
  esac
}
