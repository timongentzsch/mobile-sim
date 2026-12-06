# iOS simulator (Xcode DeviceHub). Platform contract: see common.sh. Needs only Xcode.

export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"   # the Xcode in use (simhid loads its CoreSimulator)

# The booted simulator; several booted (another session may be driving one): none, the caller lists them.
booted_udid() { xcrun simctl list devices booted | awk 'match($0, /[0-9A-F-]{36}/) { n++; u = substr($0, RSTART, RLENGTH) } END { if (n == 1) print u }'; }

platform_init() {
  export MOBILE_DEVICE="${MOBILE_DEVICE:-$(booted_udid)}"
  [[ -n "$MOBILE_DEVICE" ]] || { local list; list=$(xcrun simctl list devices booted | grep -E '[0-9A-F-]{36}' | sed 's/^ */  /')
    [[ -n "$list" ]] && die "several simulators are booted: pick one with MOBILE_DEVICE=UDID"$'\n'"$list"
    die "no booted iOS simulator (mobile ios boot \"iPhone 18 Pro Max\")"; }
  build simhid; build simweb; build media; build_simdev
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
# The UI orientation an open page reports, as `orient` names it (empty: no page).
page_orient() {
  case "$(web eval "screen.orientation.type" 2>/dev/null || true)" in
    landscape-primary) echo landscape-left ;; landscape-secondary) echo landscape-right ;; portrait-*) echo portrait ;;
  esac
}
# The stored orientation can lag the screen (a rotation can finish after `orient` gave up): when a
# shot's shape disagrees, take the page's (else landscape-right, as iOS 27.2 turns) and store it, so the
# frame and later taps follow the screen (the inner screen too, which has no frame).
frame_shot() {
  local w h o="$MOBILE_ORIENT"; read -r w h <<< "$(img_size "$1")"
  if { (( w > h )) && [[ "$o" != landscape-* ]]; } || { (( w <= h )) && [[ "$o" == landscape-* ]]; }; then
    o=$(page_orient); [[ -n "$o" ]] || { (( w > h )) && o=landscape-right || o=portrait; }
    state_set "orient.$SCREEN" "$o"; export MOBILE_ORIENT="$o"
  fi
  framed && "$ROOT/bin/media" frame "$1" "$1" "$(hid chrome)" "$o" "$(hid scale)" >/dev/null || true
}
screen_text() {   # Vision OCR: iOS has no element tree for other apps
  local f k; f=$(state_file ocr.png); k=$(hid scale)
  xcrun simctl io "$MOBILE_DEVICE" screenshot --display="$DISPLAY_ID" "$f" >/dev/null 2>&1
  "$ROOT/bin/media" text "$f" | awk -F'\t' -v k="$k" '{ split($2, b, " "); printf "%s\t%d %d\n", $1, b[1] / k, b[2] / k }'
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
  if [[ "$o" == pud && "$SCREEN" != inner ]] && ! xcrun simctl list devices | grep -F "$MOBILE_DEVICE" | grep -q iPad; then
    echo "iPhone UI stays $MOBILE_ORIENT (apps don't rotate upside down)"; return
  fi
  # Runtimes with device motion (iPhone Duo: it has a hinge sensor) rotate through DeviceHub's orientation
  # control; others only through the legacy GSEvent, as idb decides. Remembered per device.
  local via; via=$(state_get rotation)
  [[ -n "$via" ]] || { via=$(dev hinge >/dev/null 2>&1 && echo control || echo gsevent); state_set rotation "$via"; }
  # The Duo's inner panel sits a quarter turn from the device: its UI is upright when the device lies on
  # its left side (checked with screen.orientation.type), so the device turns a quarter further.
  local dev_o="$o"
  [[ "$SCREEN" == inner ]] && case "$o" in portrait) dev_o=landscape-left ;; pud) dev_o=landscape-right ;;
    landscape-right) dev_o=portrait ;; landscape-left) dev_o=pud ;; esac
  if [[ "$via" == control ]]; then hid orient "$dev_o"
  elif [[ "$o" != face* ]]; then local codes=(portrait:1 pud:2 landscape-left:3 landscape-right:4) c
    for c in "${codes[@]}"; do [[ "${c%%:*}" == "$o" ]] && hid purple-orient "${c#*:}"; done
  fi
  [[ "$o" == face* ]] && { echo "$o"; return; }
  # Wait until it turned (screenshot shape; up to 8 s, DeviceHub can be slow), then for the animation to finish.
  local w h turned=0; [[ "$o" == landscape-* ]] && wide=1 || wide=0
  for _ in $(seq 16); do
    sleep 0.5; screenshot "$(state_file orient.png)"; read -r w h <<< "$(img_size "$(state_file orient.png)")"
    (( (w > h) == wide )) && { turned=1; break; }
  done
  (( turned )) || die "the screen did not rotate to $o (the app in front may not allow it: the iPhone Home Screen never does)"
  state_set "orient.$SCREEN" "$o"; sleep 1.2; echo "$o"
}

cmd_hinge() {
  local from; from=$(dev hinge) || die "no hinge on this device"
  [[ $# -gt 0 ]] || { echo "$from ($SCREEN screen live)"; return; }
  # Hand the display over through SpringBoard's display service (touch routing follows it), then sweep the
  # angle sensor so apps read the new angle.
  dev swap "$1" "${2:-1}" || die "SpringBoard refused the fold"
  hid hinge "$1" 0.3 "$from"
  # The outer screen goes dark when the inner one takes over; the hand-over can take a few seconds, so wait
  # (up to 6 s) until the outer screen shows the state the angle asks for (open past 90°: dark).
  local f w h o dark; f=$(state_file hinge.png)
  for _ in $(seq 12); do
    sleep 0.5; xcrun simctl io "$MOBILE_DEVICE" screenshot --display=1 "$f" >/dev/null 2>&1
    "$ROOT/bin/media" black "$f" && dark=1 || dark=0
    (( dark == ($(awk -v a="$1" 'BEGIN { print (a > 90) }')) )) && break
  done
  if (( dark )); then
    xcrun simctl io "$MOBILE_DEVICE" screenshot --display=3 "$f" >/dev/null 2>&1; read -r w h <<< "$(img_size "$f")"
    state_set screen "inner $(( (w < h ? w : h) / 3 ))x$(( (w < h ? h : w) / 3 ))"   # native panel in points (portrait)
    # Its UI orientation: an open page knows it; else the screenshot's shape (iOS 27.2 unfolds to landscape-secondary).
    o=$(page_orient); [[ -n "$o" ]] || { (( w > h )) && o=landscape-right || o=portrait; }
    state_set orient.inner "$o"; echo "hinge $1: inner screen live"
  else
    state_set screen outer; echo "hinge $1: outer screen live"
  fi
  state_rm origin
}

# Apps
cmd_open() {   # retried: right after SpringBoard restarts, opening times out
  for _ in 1 2 3 4; do xcrun simctl openurl "$MOBILE_DEVICE" "${1:?open URL}" 2>/dev/null && { echo "opened $1"; return; }; sleep 3; done
  die "could not open $1"
}
cmd_launch() { xcrun simctl launch "$MOBILE_DEVICE" "${1:?launch BUNDLE}" >/dev/null && echo "launched $1"; }
cmd_kill() { xcrun simctl terminate "$MOBILE_DEVICE" "${1:?kill BUNDLE}"; }
cmd_apps() { xcrun simctl listapps "$MOBILE_DEVICE" | grep -oE '^ {4}"?[A-Za-z0-9.-]+"? = ' | tr -d ' "='; }
cmd_openapp() {
  # Home Screen app (web apps included) by its label: page through the Home Screen, tap the icon above the label.
  local want="${1:?openapp LABEL}" hit w h; read -r w h <<< "$(hid size)"
  hid button home >/dev/null; sleep 1; hid button home >/dev/null; sleep 1.2   # out of any app, then page 1
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    hit=$(screen_text | find_text "$want" exact); [[ -n "$hit" ]] && break
    if (( i == 6 )); then   # a new icon can show a few seconds late: a second pass from page 1
      sleep 2; hid button home >/dev/null; sleep 1.2; continue
    fi
    hid swipe $((w * 70 / 100)) $((h / 2)) $((w * 10 / 100)) $((h / 2)) 0.25 >/dev/null; sleep 1.2   # inside the app area (Duo: status column at the right)
  done
  [[ -n "$hit" ]] || die "no Home Screen app labelled \"$want\" (just installed? SpringBoard can take a few seconds)"
  read -r x y <<< "$hit"; hid tap "$x" $((y - 34)) >/dev/null && echo "opened $want"
}
# Safari's own Add to Home Screen, a step at a time, each waiting for its sheet: page menu (left of the address
# in the bottom toolbar, portrait) → Share → View More → Add to Home Screen → Add. Done when the new web clip
# exists and SpringBoard shows it; prints its label for openapp.
sheet_step() {   # $1 label, $2 row|exact|"", $3 what must show next ("": none), $4 its mode
  local x y try
  [[ -n "$3" ]] && seen_text "$3" 0 "${4:-}" && return 0   # already there (the previous tap went through late)
  for try in 1 2 3; do
    seen_text "$1" 6 "$([[ $2 == exact ]] && echo exact)" || die "no \"$1\" on screen (try: text, shot)"
    sleep 0.6; read -r x y <<< "$(screen_text | find_text "$1" "$([[ $2 == exact ]] && echo exact)")"
    [[ -n "${y:-}" ]] || continue
    [[ "$2" == row ]] && x=$(( $(hid size | cut -d' ' -f1) / 2 ))
    hid tap "$x" "$y" >/dev/null
    [[ -z "$3" ]] && return 0
    seen_text "$3" 4 "${4:-}" && return 0
  done
  die "\"$1\" did not open \"$3\" (try: text, shot)"
}
seen_text() {   # $1 on screen within $2 seconds ($3: exact)? Unlike tap_text, never fatal.
  local end=$((SECONDS + $2))
  until screen_text | find_text "$1" "${3:-}" | grep -q .; do (( SECONDS < end )) || return 1; sleep 0.5; done
}
cmd_install_pwa() {
  local url="${1:?install-pwa URL}" host clips before w h x y f new title i
  host=${url#*://}; host=${host%%[/:?#]*}
  clips="$(xcrun simctl getenv "$MOBILE_DEVICE" HOME)/Library/WebClips"
  before=$({ ls -d "$clips"/*.webclip 2>/dev/null || true; } | sort)
  read -r w h <<< "$(hid size)"; (( w < h )) || die "install-pwa needs portrait (orient portrait)"
  for f in 0.293 0.26 0.32; do   # the page menu button's place across iPhone widths
    cmd_open "$url" >/dev/null
    for i in $(seq 15); do   # the page loaded: its host in the address bar; Safari's first-run notice answered
      seen_text Continue 0 exact && tap_text Continue 1 exact >/dev/null
      seen_text "$host" 0 && break; sleep 1
    done
    read -r _ y <<< "$(screen_text | find_text "$host")"; [[ -n "${y:-}" ]] || die "Safari shows no address with $host (try: text)"
    x=$(awk -v w="$w" -v f="$f" 'BEGIN { printf "%d", w * f }')
    hid tap "$x" "$y" >/dev/null
    seen_text Share 4 && break
    f=""   # missed (it may have opened the address field): reopen the page and try the next place
  done
  [[ -n "$f" ]] || die "could not open Safari's page menu (try: text, shot)"
  # Each step taps, then waits for the next sheet; a tap while a sheet still moves is ignored, so it taps
  # again. Menu rows are tapped in the row's middle (OCR can read an icon into the word: "Ù Share").
  sheet_step Share row "View More"; sheet_step "View More" "" "Add to Home Screen"
  sheet_step "Add to Home Screen" row "Open as Web App"
  # Safari makes the clip's folder when this sheet opens; it is installed once Add writes its Info.plist.
  # The keyboard comes up with the sheet, and a tap meanwhile is ignored: tap Add until that happens.
  local try; for try in 1 2 3 4; do
    sleep 1; tap_text Add 4 exact >/dev/null
    for i in $(seq 8); do
      new=$(comm -13 <(echo "$before") <({ ls -d "$clips"/*.webclip 2>/dev/null || true; } | sort) | while read -r c; do if [[ -f "$c/Info.plist" ]]; then echo "$c"; fi; done | head -1)
      [[ -n "$new" ]] && break 2; sleep 0.5
    done
  done
  [[ -n "$new" ]] || die "no new web app after Add (try: text, shot)"
  title=$(clip_value "$new" Title); sleep 2   # SpringBoard places the icon a moment later
  echo "installed web app \"$title\" ($(clip_value "$new" URL)): openapp \"$title\""
}
cmd_webapps() {   # installed web apps, newest first: title, URL
  local clips c; clips="$(xcrun simctl getenv "$MOBILE_DEVICE" HOME)/Library/WebClips"
  for c in $(ls -td "$clips"/*.webclip 2>/dev/null); do
    if [[ -f "$c/Info.plist" ]]; then printf '%s\t%s\n' "$(clip_value "$c" Title)" "$(clip_value "$c" URL)"; fi   # no Info.plist: an Add sheet left open
  done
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
  # A native app by bundle id, else an installed web app by title or URL. Never a default: without a
  # target web_clip would pick the newest web app.
  local want="${1:-}"; [[ -n "$want" ]] || die "uninstall BUNDLE_ID|WEBAPP_TITLE|URL"
  if cmd_apps | grep -qxF "$want"; then xcrun simctl uninstall "$MOBILE_DEVICE" "$want" && echo "uninstalled $want"; return; fi
  local clip; clip=$(web_clip "$want"); rm -rf "$clip"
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
cmd_reset_site() {
  # Everything a PWA keeps for this origin, then a reload, so the next load is a first visit.
  page_args "$@"
  web eval ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} "(async () => { const done = [];
    if (self.caches) { const k = await caches.keys(); await Promise.all(k.map(n => caches.delete(n))); done.push(k.length + ' caches') }
    if (indexedDB.databases) { const d = await indexedDB.databases(); d.forEach(x => indexedDB.deleteDatabase(x.name)); done.push(d.length + ' databases') }
    done.push(localStorage.length + sessionStorage.length + ' storage keys'); localStorage.clear(); sessionStorage.clear();
    if (navigator.serviceWorker) { const r = await navigator.serviceWorker.getRegistrations(); await Promise.all(r.map(x => x.unregister())); done.push(r.length + ' service workers') }
    setTimeout(() => location.reload(), 2000); return 'cleared ' + done.join(', ') + ', cookies' })()"
  web clearcookies ${PAGE_ARGS[@]+"${PAGE_ARGS[@]}"} >/dev/null   # HttpOnly cookies too (page JavaScript can't reach those)
}
cmd_network() {   # iOS 27.2's inspector can't throttle, so a local proxy shapes the dev server: the page is opened through it
  local pid; pid=$(state_get throttle)
  [[ "${1:-}" == stop ]] && { [[ -n "$pid" ]] && kill "$pid" 2>/dev/null; state_rm throttle; echo stopped; return; }
  local profile; profile=$(network_profile "${1:-}")
  if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then   # one proxy, so the origin stays the same across profiles
    [[ -n "${2:-}" ]] || die "network PROFILE DEV_PORT: the first call puts the dev server on DEV_PORT behind http://localhost:$THROTTLE_PORT/"
    build throttle
    nohup "$ROOT/bin/throttle" "$THROTTLE_PORT" "$2" "$STATE_DIR/throttle.mode" > "$STATE_DIR/throttle.log" 2>&1 &
    pid=$!; sleep 0.3; kill -0 "$pid" 2>/dev/null || die "$(cat "$STATE_DIR/throttle.log")"; state_set throttle "$pid"
  fi
  echo "$profile" > "$STATE_DIR/throttle.mode"
  echo "$1: http://localhost:$THROTTLE_PORT/ (page and service worker; the whole Mac: Network Link Conditioner)"
}

cmd_clipboard() {
  if [[ $# -gt 0 ]]; then printf '%s' "$1" | xcrun simctl pbcopy "$MOBILE_DEVICE" && echo copied; else xcrun simctl pbpaste "$MOBILE_DEVICE"; echo; fi
}

# Push to an installed web app (a real notification as that app; iOS runs no service-worker code for it).
cmd_push_permission() {
  local clip title state; clip=$(web_clip "${1:-}"); title=$(clip_value "$clip" Title)
  cmd_openapp "$title" >/dev/null
  # Wait for the app's own (standalone) page, then ask as a user gesture and answer the prompt.
  for _ in $(seq 10); do web eval "$JS_STANDALONE && document.readyState == 'complete'" 2>/dev/null | grep -q true && break; sleep 2; done
  # iOS reports "denied" for a web app that never asked, so ask unless granted.
  if [[ "$(web eval "Notification.permission")" != granted ]]; then
    web eval "Notification.requestPermission(); 'asked'" >/dev/null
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
  # Several can match (Safari: one WebContent per tab, and tabs come back after `kill`): a pid picks one.
  local pid=${1:?mem MATCH|PID [footprint|vmmap|heap]} all
  if [[ ! $pid =~ ^[0-9]+$ ]]; then
    all=$(dev stats "$1" 0.05 | awk 'NR > 1 && $2 ~ /^[0-9]+$/ { print $2 }'); pid=${all%%$'\n'*}
    [[ -n "$pid" ]] || die "no process matching \"$1\" (try: stats)"
    [[ $all == "$pid" ]] || echo "$(wc -l <<< "$all" | tr -d ' ') match \"$1\", measuring the busiest ($pid); pass a pid from \`stats $1\` for another" >&2
  fi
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
      local file="${2:-$(state_file "rec-$(date +%H%M%S).mp4")}"; rm -f "${file%.*}.touches" "${file%.*}.start"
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
