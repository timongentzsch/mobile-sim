# Android emulator or device. Platform contract: see common.sh. Needs the Android SDK (adb, emulator) and Xcode's swiftc.
# Points are dp (= CSS px in Chrome): screenshot pixels / scale (density / 160).

ADB="$SDK/platform-tools/adb"; [[ -x "$ADB" ]] || ADB=$(command -v adb || true)
adb() { "$ADB" -s "$MOBILE_DEVICE" "$@"; }
ash() { adb shell "$@" | tr -d '\r'; }   # device shell, without the CRs adb adds
# The connected device; several (another session may be driving one): none, the caller lists them.
first_device() { "$ADB" devices 2>/dev/null | awk 'NR > 1 && $2 == "device" { n++; d = $1 } END { if (n == 1) print d }'; }

platform_init() {
  [[ -x "$ADB" ]] || die "no adb (Android SDK platform-tools)"
  export MOBILE_DEVICE="${MOBILE_DEVICE:-$(first_device)}"
  [[ -n "$MOBILE_DEVICE" ]] || { local list; list=$("$ADB" devices 2>/dev/null | awk 'NR > 1 && $2 == "device" { print "  " $1 }')
    [[ -n "$list" ]] && die "several Android devices are connected: pick one with MOBILE_DEVICE=SERIAL"$'\n'"$list"
    die "no Android device (mobile android boot AVD)"; }
  build droidhid; build droidweb; build media
  # One round trip: screen size (an override line comes last and wins), density, rotation, SDK level.
  local px density rot orients=(portrait landscape-left pud landscape-right)
  read -r px density rot SDK_LEVEL <<< "$(ash 'wm size; wm density; dumpsys window displays | grep -o "mRotation=[0-3]"; getprop ro.build.version.sdk' |
    awk -F'[:=] *' '/size/ { s = $2 } /density/ { d = $2 } /mRotation/ && r == "" { r = $2 } /^[0-9]+$/ { v = $1 } END { print s, d, r, v }')"
  SCALE=$(awk -v d="$density" 'BEGIN { printf "%.4g", d / 160 }')
  export MOBILE_PANEL=$(awk -v s="$px" -v k="$SCALE" 'BEGIN { split(s, a, "x"); printf "%gx%g", a[1] / k, a[2] / k }')
  export MOBILE_ORIENT="${orients[${rot:-0}]}"
}
hid() {   # touch goes through the emulator console (fingers stay down across steps); a real device has none
  [[ "$MOBILE_DEVICE" == emulator-* ]] || die "touch needs an emulator: $MOBILE_DEVICE has no emulator console"
  MOBILE_CONSOLE="${MOBILE_DEVICE#emulator-}" "$ROOT/bin/droidhid" "$@"
}
# Chrome's devtools socket, forwarded once per device to a local port.
cdp_port() {
  local port; port=$("$ADB" forward --list | awk -v s="$MOBILE_DEVICE" '$1 == s && $3 == "localabstract:chrome_devtools_remote" { p = $2 } END { sub("tcp:", "", p); print p }')
  [[ -n "$port" ]] && echo "$port" || adb forward tcp:0 localabstract:chrome_devtools_remote
}
# Which kind of Chrome activity is in front tells droidweb whether the page on screen is an installed web app.
web() {
  local top; top=$(ash dumpsys activity activities | awk '/topResumedActivity/ && !f { print; f = 1 }')
  MOBILE_WEBAPP=$([[ "$top" == *webapps.* || "$top" == *WebApk* ]] && echo 1 || echo 0) MOBILE_CDP_PORT="$(cdp_port)" "$ROOT/bin/droidweb" "$@"
}
screenshot() { adb exec-out screencap -p > "$1"; }
frame_shot() {   # no artwork for emulator skins: a plain body, with the screen's corners and cutout as reported
  [[ "${MOBILE_FRAME:-1}" == 1 ]] || return 0
  local d r=0 spec=; d=$(ash 'dumpsys window displays')
  [[ $d =~ TopLeft,\ radius=([0-9]+) ]] && r=${BASH_REMATCH[1]}
  [[ $d =~ cutoutSpec=\{([^\}]*) ]] && spec=${BASH_REMATCH[1]}
  "$ROOT/bin/media" bezel "$1" "$1" "$MOBILE_ORIENT" "${MOBILE_PANEL%x*}" "$SCALE" "$r" "$spec" >/dev/null || true
}
ocr_text() {
  screenshot "$(state_file ocr.png)"
  "$ROOT/bin/media" text "$(state_file ocr.png)" | awk -F'\t' -v k="$SCALE" '{ split($2, b, " "); printf "%s\t%d %d\n", $1, b[1] / k, b[2] / k }'
}
# The accessibility tree, one element per line; nothing when uiautomator can't dump it (it fails while the
# screen animates). Read only after a dump that worked, never an earlier one left on the device.
ui_dump() {
  for _ in 1 2 3; do
    adb shell uiautomator dump /sdcard/mobile-ui.xml 2>/dev/null | grep "dumped to" >/dev/null && { ash cat /sdcard/mobile-ui.xml | tr '>' '\n'; return; }
    sleep 0.4
  done
}
screen_text() {
  # The accessibility tree (final layout positions); OCR when it has nothing (e.g. drawn text, or no dump), and
  # added when a web view shows none of its page (Chrome fills it in lazily, often never in an installed app:
  # just "Web View").
  local lines xml
  xml=$(ui_dump)
  lines=$(grep -v 'class="android.webkit.WebView"' <<< "$xml" | { grep -oE '(text|content-desc)="[^"]+"[^>]*bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' || true; } \
    | sed -E 's/^(text|content-desc)="([^"]*)".*bounds="\[([0-9]+),([0-9]+)\]\[([0-9]+),([0-9]+)\]"/\2 \3 \4 \5 \6/' \
    | sed -e 's/&quot;/"/g' -e "s/&apos;/'/g" -e 's/&lt;/</g' -e 's/&gt;/>/g' -e 's/&amp;/\&/g' \
    | awk -v k="$SCALE" '{ n = NF; printf "%s", $1; for (i = 2; i <= n - 4; i++) printf " %s", $i; printf "\t%d %d\n", ($(n-3) + $(n-1)) / 2 / k, ($(n-2) + $n) / 2 / k }')
  if grep -q 'class="android.webkit.WebView"' <<< "$xml" && ! grep -E '(text|content-desc)="[^"]+"' <<< "$xml" \
    | grep -v 'class="android.webkit.WebView"' | grep -q 'resource-id="" class="[^"]*" package="com.android.chrome"'; then
    lines=$(printf '%s\n%s\n' "$lines" "$(ocr_text)" | sed '/^$/d')
  fi
  if [[ -n "$lines" ]]; then echo "$lines"; return; fi
  ocr_text
}
screen_size() { awk -v s="$MOBILE_PANEL" -v o="$MOBILE_ORIENT" 'BEGIN { split(s, a, "x"); w = a[1]; h = a[2]; if (o ~ /^landscape/) { t = w; w = h; h = t } printf "%d %d\n", w, h }'; }

# Device
cmd_devices() { [[ -x "$ADB" ]] && "$ADB" devices -l | tail -n +2; echo "AVDs:"; "$SDK/emulator/emulator" -list-avds 2>/dev/null; }
cmd_boot() {   # headless; quick boot from the default snapshot when there is one
  local avd="${1:?boot AVD (see devices)}" port=5554 pid log="$STATE_DIR/emulator-$1.log"
  "$SDK/emulator/emulator" -list-avds 2>/dev/null | grep -xF "$avd" >/dev/null || die "no AVD named \"$avd\" (try: devices)"
  while "$ADB" devices | grep "^emulator-$port" >/dev/null; do port=$((port + 2)); done   # next free console port
  nohup "$SDK/emulator/emulator" -avd "$avd" -port "$port" -no-window -no-audio -no-boot-anim -gpu host > "$log" 2>&1 &
  pid=$!
  # Until Android says it finished booting (adb answers nothing before the device is up), at most 3 minutes.
  for _ in $(seq 180); do
    [[ "$("$ADB" -s "emulator-$port" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == 1 ]] && { echo "booted $avd (emulator-$port)"; return; }
    kill -0 "$pid" 2>/dev/null || die "the emulator stopped: $(tail -3 "$log")"
    sleep 1
  done
  die "$avd did not finish booting in 3 minutes (log: $log)"
}
cmd_size() { echo "$(screen_size) $SCALE"; }

# Input
ANDROID_KEYS="home:HOME back:BACK recents:APP_SWITCH power:POWER lock:POWER volup:VOLUME_UP voldown:VOLUME_DOWN camera:CAMERA menu:MENU"
cmd_buttons() { tr ' ' '\n' <<< "$ANDROID_KEYS" | cut -d: -f1; }
cmd_button() {
  local b="${1:?button NAME [holdSec]}" k=""
  for m in $ANDROID_KEYS; do [[ "${m%%:*}" == "$b" ]] && k="${m#*:}"; done
  [[ -n "$k" ]] || die "button $(cmd_buttons | tr '\n' '|')"
  ash input keyevent ${2:+--longpress} "KEYCODE_$k"
}
cmd_type() { ash input text "$(printf '%s' "${1:?type TEXT}" | sed -e 's/ /%s/g' -e "s/[\"'\`\\\\&|;<>()\$*?]/\\\\&/g")"; }
cmd_key() { ash input keyevent "${1:?key KEYCODE_…}"; }
cmd_orient() {
  local orients=(portrait landscape-left pud landscape-right) i
  for i in 0 1 2 3; do
    if [[ "${orients[$i]}" == "${1:-}" ]]; then
      ash settings put system accelerometer_rotation 0; ash settings put system user_rotation "$i"
      for _ in $(seq 20); do ash dumpsys window displays | grep "mRotation=$i" >/dev/null && break; sleep 0.2; done   # applied
      sleep 0.5; echo "$1"; return   # let the rotation animation finish
    fi
  done
  die "orient portrait|landscape-left|landscape-right|pud"
}
cmd_hinge() {   # foldable AVDs: the console knows folded and open
  [[ -n "${1:-}" ]] || die "hinge DEG (foldable AVDs: below 90 folds, else opens)"
  adb emu "$( (( ${1%.*} < 90 )) && echo fold || echo unfold )" | head -1
}

# Apps
cmd_open() {
  # localhost on the device -> the Mac (adb reverse): same URL, still a secure context for service workers.
  [[ "${1:?open URL}" =~ ^https?://(localhost|127\.0\.0\.1):([0-9]+) ]] && adb reverse "tcp:${BASH_REMATCH[2]}" "tcp:${BASH_REMATCH[2]}" >/dev/null
  ash am start -a android.intent.action.VIEW -d "$1" com.android.chrome >/dev/null && echo "opened $1"
}
cmd_launch() { ash monkey -p "${1:?launch PACKAGE}" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 && echo "launched $1"; }
cmd_kill() { ash am force-stop "${1:?kill PACKAGE}"; }
cmd_apps() { ash pm list packages -3 | sed 's/^package://'; }
cmd_openapp() {
  # Home Screen pages (shortcuts and installed web apps live there), then the app drawer.
  local want="${1:?openapp LABEL}" w h hit; read -r w h <<< "$(screen_size)"
  ash input keyevent KEYCODE_HOME; sleep 0.6; ash input keyevent KEYCODE_HOME; sleep 1
  for _ in 1 2 3 4 5; do
    hit=$(screen_text | find_text "$want" exact); [[ -n "$hit" ]] && break
    hid swipe $((w * 85 / 100)) $((h / 2)) $((w * 15 / 100)) $((h / 2)) 0.25; sleep 1
  done
  if [[ -z "$hit" ]]; then
    ash input keyevent KEYCODE_HOME; sleep 0.8; hid swipe $((w / 2)) $((h * 85 / 100)) $((w / 2)) $((h * 25 / 100)) 0.3; sleep 1
    hit=$(screen_text | find_text "$want" exact)
  fi
  [[ -n "$hit" ]] || die "no app labelled \"$want\""
  hid tap $hit >/dev/null && echo "opened $want"
}
# Taps the first of LABELs that shows up within $1 seconds; $2 "exact" or "" (substrings too, like find_text); prints it.
tap_first() {
  local end=$((SECONDS + $1)) mode="$2" l hit text; shift 2
  while (( SECONDS < end )); do
    text=$(screen_text)
    for l in "$@"; do
      hit=$(find_text "$l" "$mode" <<< "$text")
      [[ -n "$hit" ]] && { sleep "$TEXT_SETTLE"; hid tap $hit >/dev/null; echo "$l"; return; }
    done
    sleep 1
  done
  return 1
}
# Taps the first of the labels (any case) on a native control: one with a resource id (Chrome's own dialogs) or
# of another app (the launcher), never page content (Chrome's, without ids), so a page's own "Install" button
# can't match; waits up to $1 seconds.
tap_native() {
  local end=$((SECONDS + $1)) l b xml; shift
  while (( SECONDS < end )); do
    xml=$(ui_dump)
    for l in "$@"; do
      b=$(grep -iF "text=\"$l\"" <<< "$xml" | grep -E 'resource-id="[^"]+"|package="[^"]+"' | grep -vE 'resource-id="" class="[^"]*" package="com\.android\.chrome"' \
        | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -1 | grep -oE '[0-9]+' | tr '\n' ' ')
      if [[ -n "$b" ]]; then
        sleep "$TEXT_SETTLE"
        hid tap $(awk -v k="$SCALE" '{ printf "%d %d", ($1 + $3) / 2 / k, ($2 + $4) / 2 / k }' <<< "$b") >/dev/null; echo "$l"; return
      fi
    done
    sleep 1
  done
  return 1
}
cmd_install_pwa() {
  # Chrome first asks Google's server for a WebAPK; when that fails (localhost; no network: up to 60 s) it adds a
  # shortcut instead, which the launcher asks to confirm. The tab must stay open until then. Dialog buttons are
  # tapped only as native controls, so the page's own "Install" button never matches.
  local url="${1:?install-pwa URL}" webapks end
  webapks=$(ash pm list packages org.chromium.webapk | wc -l)
  cmd_open "$url" >/dev/null; sleep 2
  tap_first 8 "" "Customize and control Google Chrome" "More options" >/dev/null || die "no Chrome menu button (try: text)"
  tap_first 5 exact "Install app" "Add to Home screen" >/dev/null || die "no install item in Chrome's menu (try: text)"
  tap_native 10 "Install" "Add" >/dev/null || die "no Install / Add in Chrome's dialog (try: text)"
  end=$((SECONDS + 90))
  while (( SECONDS < end )); do
    tap_native 3 "Add to home screen" "Add automatically" >/dev/null && { echo "added to the Home Screen (Chrome shortcut): openapp SHORT_NAME"; return; }
    (( $(ash pm list packages org.chromium.webapk | wc -l) > webapks )) && { echo "installed as a WebAPK: openapp SHORT_NAME"; return; }
  done
  die "no launcher confirmation or WebAPK after 90 s (try: text, shot)"
}

# Settings
cmd_appearance() { ash cmd uimode night "$([[ ${1:-} == dark ]] && echo yes || echo no)"; }
cmd_contrast() { ash settings put secure high_text_contrast_enabled "$([[ ${1:-} == enabled ]] && echo 1 || echo 0)"; }
cmd_textsize() {   # iOS content-size names or a scale
  local v; v=$(awk -v n="${1:?textsize NAME|SCALE}" 'BEGIN { split("extra-small .85 small .9 medium .95 large 1 extra-large 1.15 extra-extra-large 1.3 extra-extra-extra-large 1.5", m, " ")
    for (i = 1; i < length(m); i += 2) if (m[i] == n) { print m[i + 1]; exit } print (n ~ /^accessibility/ ? 2 : n) }')
  ash settings put system font_scale "$v" && echo "font scale $v"
}
cmd_location() { adb emu geo fix "${2:?location LAT LON}" "$1" | head -1; }   # the console takes longitude first
cmd_locale() {   # Chrome's own language (per-app locale, no root); Chrome restarts
  local l="${1:?locale de-DE}"; l="${l//_/-}"
  ash cmd locale set-app-locales com.android.chrome --locales "$l"; ash am force-stop com.android.chrome; echo "Chrome locale $l (restarted)"
}
cmd_statusbar() {   # SystemUI demo mode
  local demo="am broadcast -a com.android.systemui.demo -e command"
  if [[ "${1:-clean}" == clear ]]; then ash $demo exit >/dev/null; echo "status bar live"; return; fi
  ash settings put global sysui_demo_allowed 1
  for a in "enter" "clock -e hhmm 0941" "battery -e level 100 -e plugged false" "network -e wifi show -e level 4 -e mobile show -e level 4" "notifications -e visible false"; do
    ash $demo $a >/dev/null
  done
  echo "status bar clean (09:41)"
}

# Web (Chrome DevTools)
cmd_reset_site() { web clear "$@"; }
cmd_network() {   # held by a background DevTools session on the page and its service workers
  local profile pid; profile=$(network_profile "${1:-}"); pid=$(state_get network)
  [[ -n "$pid" ]] && kill "$pid" 2>/dev/null; state_rm network
  [[ "$profile" == online ]] && { echo online; return; }
  MOBILE_CDP_PORT="$(cdp_port)" nohup "$ROOT/bin/droidweb" network $profile > "$(state_file network.log)" 2>&1 &
  state_set network "$!"; sleep 1.5; echo "$1: $(cat "$(state_file network.log)")"
}
cmd_clipboard() {   # through the Chrome page in front (Android has no adb clipboard command)
  [[ $# -gt 0 ]] && { web clipboard "$1"; return; }
  web clipboard > "$(state_file clipboard)" 2>&1 & local pid=$! hit
  sleep 1.5   # a first read raises Chrome's paste permission prompt: answer it
  if kill -0 "$pid" 2>/dev/null; then hit=$(screen_text | find_text Allow exact); [[ -n "$hit" ]] && hid tap $hit; fi
  local rc=0; wait "$pid" || rc=$?; cat "$(state_file clipboard)"; return $rc
}
cmd_push_permission() {
  # Android's permission for Chrome (13+), then the site's: Chrome ignores DevTools grants, so the page asks
  # (as a user gesture) and Chrome's prompt is answered. The page must be in front.
  ash pm grant com.android.chrome android.permission.POST_NOTIFICATIONS 2>/dev/null || true
  local state; state=$(web eval "Notification.permission")
  if [[ "$state" != granted ]]; then
    web eval "Notification.requestPermission(); 'asked'" >/dev/null
    tap_text Allow 6 exact >/dev/null; sleep 0.5; state=$(web eval "Notification.permission")
  fi
  echo "notifications: $state"
  [[ "$state" == granted ]] || die "Chrome did not grant it (a site once blocked stays blocked: Chrome › Site settings › Notifications)"
}
cmd_push() {   # runs the service worker's push handler; event.data is {title, body}
  web push "{\"title\":\"$(json_escape "${1:?push TITLE [BODY]}")\",\"body\":\"$(json_escape "${2:-}")\"}"
}
cmd_install() { adb install -r "${1:?install APP.apk}" | tail -1; }
cmd_uninstall() {   # a package (WebAPKs are org.chromium.webapk.*); Chrome's plain web shortcuts can only be removed all at once
  [[ "${1:-}" == chrome-shortcuts ]] && { ash cmd shortcut clear-shortcuts com.android.chrome && echo "removed Chrome's Home Screen web shortcuts"; return; }
  adb uninstall "${1:?uninstall PACKAGE | chrome-shortcuts}"
}

# Stats and video
cmd_stats() { ash top -b -n 1 -o PID,%CPU,RES,NAME | awk -v m="${1:-}" 'NR <= 5 || (m != "" && index(tolower($0), tolower(m)))' | head -25; }
cmd_mem() { ash dumpsys meminfo "${1:?mem PACKAGE}" | sed -n '/App Summary/,/TOTAL SWAP/p'; }
cmd_record() {   # no time limit on Android 14+ (API 34); older versions stop after 180 s
  local rec; rec=$(state_get rec)
  case "${1:-}" in
    start)
      [[ -z "$rec" ]] || die "already recording"
      local file="${2:-$(state_file "rec-$(date +%H%M%S).mp4")}"
      [[ "${MOBILE_SHOW_TOUCHES:-}" == 1 ]] && ash settings put system show_touches 1   # Android's own touch dots
      local limit=(); (( ${SDK_LEVEL:-0} >= 34 )) && limit=(--time-limit 0)
      adb shell screenrecord --bit-rate 8000000 ${limit[@]+"${limit[@]}"} /sdcard/mobile-rec.mp4 >/dev/null 2>&1 &
      state_set rec "$! $file"; sleep 0.8; echo "recording $file" ;;
    stop)
      [[ -n "$rec" ]] || die "not recording"
      local pid="${rec%% *}" file="${rec#* }"; state_rm rec
      ash pkill -INT screenrecord || true
      for _ in $(seq 50); do ash pidof screenrecord >/dev/null || break; sleep 0.2; done   # the mp4 is finalised when it exits
      adb pull /sdcard/mobile-rec.mp4 "$file" >/dev/null 2>&1 && ash rm -f /sdcard/mobile-rec.mp4
      ash settings put system show_touches 0; echo "$file" ;;
    *) die "record start [file.mp4] | record stop" ;;
  esac
}
