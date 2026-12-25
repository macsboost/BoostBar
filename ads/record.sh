#!/bin/bash
# Records the footage for the ClipBridge videos: the published 0.5.1 app on an emulator beside the published Linux app.
APK="$1"; CODE=/tmp/code; OUT=ads/out; RAW=/tmp/raw; P=com.macsboost.clipbridge; export DISPLAY=:99
mkdir -p $OUT $RAW; exec > >(tee $OUT/log.txt) 2>&1
ui() { for _ in 1 2 3 4; do adb shell "echo > /sdcard/p.xml"; adb shell uiautomator dump /sdcard/p.xml > /dev/null 2>&1; adb shell "grep -q hierarchy /sdcard/p.xml" && break; sleep 2; done; adb shell cat /sdcard/p.xml | tr '>' '\n'; }
words() { ui | grep -oE '(text|content-desc)="[^"]+"' | sort -u | tr '\n' ' ' | cut -c1-1500; echo; }
shot() { ffmpeg -loglevel error -y -f x11grab -video_size 1920x1300 -i :99 -frames:v 1 -q:v 4 "$OUT/$1.jpg"; }
need() { for _ in 1 2 3 4 5 6 7 8; do ui | grep -qE "$1" && return 0; sleep 2; done; echo "MISSING $1"; words; shot failed-$2; return 1; }
at() { ui | grep -iE "$1" | head -1 | sed 's/.*bounds="\[\([0-9]*\),\([0-9]*\)\]\[\([0-9]*\),\([0-9]*\)\].*/\1 \2 \3 \4/'; }
tap() { set -- $(at "$1"); [ $# -ge 4 ] || { echo "NOT FOUND"; words; return 1; }; TX=$((($1 + $3) / 2)); TY=$((($2 + $4) / 2)); adb shell input tap $TX $TY; }
rec() { ffmpeg -loglevel error -y -f x11grab -framerate 20 -video_size 1920x1300 -i :99 -c:v libx264 -preset ultrafast -crf 14 $RAW/$1.mp4 < /dev/null & FF=$!; T0=$(date +%s.%N); M=$OUT/$1.marks; : > $M; }
mark() { echo "$(echo "$(date +%s.%N) - $T0" | bc) $* ${TX:-} ${TY:-}" | tee -a $M; }
stop() { mark end; kill -INT $FF; wait $FF; ffmpeg -loglevel error -y -i $RAW/$1.mp4 -c:v libx264 -preset medium -crf 17 -pix_fmt yuv420p $OUT/$1.mp4; }
adb shell wm size 720x1600; adb shell wm density 300; adb shell settings put global hide_error_dialogs 1
for i in $(seq 40); do sleep 5; l=$(adb shell cat /proc/loadavg | cut -d' ' -f1); [ "$(echo "$l < 3.5" | bc)" = 1 ] && [ $i -gt 6 ] && break; done
adb shell input keyevent KEYCODE_HOME
adb install -r "$APK"; adb push ads/SkyRacer.jpg /sdcard/Pictures/SkyRacer.jpg; adb push "/tmp/Race Day 4K.mp4" "/sdcard/Download/Race Day 4K.mp4"
for f in "Pictures/SkyRacer.jpg" "Download/Race%20Day%204K.mp4"; do adb shell am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d "file:///sdcard/$f" > /dev/null; done
for p in POST_NOTIFICATIONS BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE; do adb shell pm grant $P android.permission.$p; done
for p in READ_MEDIA_IMAGES READ_MEDIA_VIDEO POST_NOTIFICATIONS; do adb shell pm grant com.google.android.apps.photos android.permission.$p; done
adb shell settings put global device_name "Pixel"; adb shell svc power stayon true
adb reverse tcp:47999 tcp:47866
nohup python3 ads/relay.py > $OUT/relay.txt 2>&1 &
adb shell am start -n $P/.MainActivity > /dev/null; sleep 5; need 'text="Pair"' a || exit 1
tap 'text="Pair"'; sleep 6
for try in 1 2 3 4 5; do
  tap 'text="Type a Code'; sleep 3; need 'text="Join"' b || exit 1
  adb shell input text "$(cat $CODE)"; sleep 1; tap 'text="Join"'
  for i in 1 2 3 4 5 6; do sleep 3; w=$(ui); echo "$w" | grep -qE 'text="Not now"|No machine is showing' && break; done
  echo "$w" | grep -q 'text="Not now"' && break; echo "pairing try $try: $(tail -1 $OUT/relay.txt)"
done
tap 'text="Not now"'; sleep 2
adb shell am start -n $P/.MainActivity > /dev/null; sleep 4; need 'Linked by' d || { sleep 15; need 'Linked by' d2; } || exit 1; echo PAIRED
# the gallery's first start, off camera
ID=$(adb shell content query --uri content://media/external/images/media --projection _id:_display_name | grep SkyRacer | sed 's/.*_id=\([0-9]*\).*/\1/' | tail -1); echo "picture $ID"
view() { adb shell am start -a android.intent.action.VIEW -d content://media/external/images/media/$ID -t image/jpeg > /dev/null; }
nohup ./scrcpy/scrcpy --no-control --no-audio --max-fps 20 --max-size 1280 --video-bit-rate 8M --render-driver=software --window-title Phone --window-borderless --window-x 0 --window-y 0 --window-height 1280 > $OUT/scrcpy.txt 2>&1 &
view; sleep 15; words; shot gallery-first
for t in 'text="Skip"' 'text="Not now"' 'text="Don.t allow"' 'text="No thanks"' 'text="Got it"' 'text="Allow"'; do ui | grep -q "$t" && { echo "tap $t"; tap "$t"; sleep 4; }; done
words; shot gallery-second; adb shell input keyevent KEYCODE_HOME; sleep 2
W=$(xdotool search --name 'Race weekend' | tail -1); xdotool windowsize $W 1060 640; xdotool windowmove $W 750 90; sleep 2; wmctrl -lG; shot placed

echo "== text"; adb shell am start -a android.intent.action.INSERT -t vnd.android.cursor.dir/contact > /dev/null; sleep 5; need 'EditText' e; tap 'class="android.widget.EditText"'; sleep 3
rec text; sleep 2; mark copy; xdotool windowactivate --sync $W; xdotool key ctrl+a; sleep 1; xdotool key ctrl+c; sleep 3
mark paste; adb shell input keyevent KEYCODE_PASTE; sleep 3; shot text; ui | grep -q "Riverside Marina" && echo "TEXT OK" || echo "TEXT FAILED"; stop text
adb shell am force-stop com.google.android.contacts; adb shell input keyevent KEYCODE_HOME; sleep 2

echo "== photo"; view; sleep 6; words; rec photo; mark open; sleep 2
S=$(at 'content-desc="Share"|text="Share"'); echo "share at $S"; [ -n "$S" ] || { adb shell input tap 360 700; sleep 2; }
tap 'content-desc="Share"|text="Share"'; mark share; sleep 5; words; shot photo-sheet
ui | grep -q 'ClipBridge' || { tap 'text="More"|content-desc="More"|text="More apps"'; sleep 3; words; shot photo-sheet2; }
ui | grep -q 'ClipBridge' || { adb shell input swipe 360 1300 360 500 300; sleep 2; words; shot photo-sheet3; }
tap 'ClipBridge'; mark send; sleep 6; shot photo-sent; words
mark pastepc; xdotool windowactivate --sync $W; xdotool key ctrl+End; xdotool key ctrl+v; sleep 4; shot photo-pasted; xdotool getwindowname $W; timeout 5 xclip -o -selection clipboard -t TARGETS | tr '\n' ' '; stop photo
adb shell am force-stop com.google.android.apps.photos; adb shell input keyevent KEYCODE_HOME

echo "== big"; xdotool windowminimize $W; V="$HOME/Race videos"; mkdir -p "$V"; (pcmanfm "$V" > /dev/null 2>&1 &); sleep 5
F=$(xdotool search --name 'Race videos' | tail -1); xdotool windowsize $F 1060 640; xdotool windowmove $F 750 90
adb shell am start -n $P/.MainActivity > /dev/null; sleep 4; tap 'text="Advanced'; sleep 3; words; shot big-start
rec big; mark open; sleep 1; tap 'text="Send Files'; mark pick; sleep 5; words; shot big-picker
ui | grep -q 'Race Day' || { tap 'content-desc="Show roots"'; sleep 2; tap 'text="Downloads"'; sleep 3; words; }
tap 'text="Race Day 4K'; mark chosen; sleep 2; ui | grep -qE 'text="(Open|OPEN|SELECT|Select)"' && tap 'text="(Open|OPEN|SELECT|Select)"'; mark send; shot big-sending
for i in $(seq 120); do sleep 1; [ $i = 4 ] && shot big-4; [ $i = 10 ] && shot big-10; timeout 3 xclip -o -selection clipboard -t text/uri-list 2>/dev/null | grep -q "Race" && break; done
mark arrived; sleep 3; shot big-arrived; xdotool windowactivate --sync $F; xdotool mousemove 1300 560 click 1; xdotool key ctrl+v; mark pastepc; sleep 7; shot big-pasted; ls -l "$V"; stop big
sha256sum "/tmp/Race Day 4K.mp4" "$V/"*
grep -h "Race\|files" ~/.config/clipbridge-beta/log.jsonl | tail -8 | cut -c1-400
exit 0
