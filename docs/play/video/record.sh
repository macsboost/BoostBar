#!/bin/bash
# Records ClipBridge on an emulator beside the published Linux app:  record.sh <apk> <code file> <out folder>
APK="$1"; CODE="$2"; OUT="$3"; P=com.macsboost.clipbridge; export DISPLAY=:99
mkdir -p "$OUT"; exec > >(tee "$OUT/log.txt") 2>&1
ui() { for _ in 1 2 3 4; do adb shell rm -f /sdcard/p.xml; adb shell uiautomator dump /sdcard/p.xml > /dev/null 2>&1; adb shell "[ -s /sdcard/p.xml ]" && break; sleep 2; done; adb shell cat /sdcard/p.xml | tr '>' '\n'; }
need() { for _ in 1 2 3 4 5 6 7 8; do ui | grep -qE "$1" && return 0; sleep 3; done; echo "MISSING $1"; ui | grep -oE '(text|content-desc)="[^"]+"' | head -40; shot failed; exit 1; }
at() { ui | grep -iE "$1" | head -1 | sed 's/.*bounds="\[\([0-9]*\),\([0-9]*\)\]\[\([0-9]*\),\([0-9]*\)\].*/\1 \2 \3 \4/'; }
tap() { set -- $(at "$1") ; [ $# -ge 4 ] || { echo "NOT FOUND"; ui | grep -oE '(text|content-desc)="[^"]+"' | head -40; return 1; }; adb shell input tap $((($1 + $3) / 2)) $((($2 + $4) / 2)); }
shot() { ffmpeg -loglevel error -y -f x11grab -video_size 1920x1080 -i :99 -frames:v 1 "$OUT/$1.png"; }
adb shell wm size 720x1600; adb shell wm density 280
adb shell settings put global hide_error_dialogs 1
for i in $(seq 40); do sleep 5; l=$(adb shell cat /proc/loadavg | cut -d' ' -f1); [ "$(echo "$l < 3.5" | bc)" = 1 ] && [ $i -gt 6 ] && break; done; adb shell uptime
adb shell input keyevent KEYCODE_HOME
adb shell am start -a android.intent.action.INSERT -t vnd.android.cursor.dir/contact > /dev/null; sleep 20    # its first start is slow
adb shell am force-stop com.google.android.contacts
adb install -r "$APK"
for p in POST_NOTIFICATIONS BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE; do adb shell pm grant $P android.permission.$p; done
adb shell settings put global device_name "Pixel"
adb reverse tcp:47999 tcp:47866
M=$(xdotool search --class mousepad | tail -1)
contact() { adb shell am start -a android.intent.action.INSERT -t vnd.android.cursor.dir/contact > /dev/null; sleep 3; need 'class="android.widget.EditText"'; tap 'class="android.widget.EditText"'; sleep 2; }
# Control: before the two are paired, a copy on the computer must not reach the phone by any other way.
contact; xdotool windowactivate --sync $M; xdotool key ctrl+a; sleep 1; xdotool key ctrl+c; sleep 4
adb shell input text zz; adb shell input keyevent KEYCODE_PASTE; sleep 2
need 'text="zz'
echo "the computer's clipboard: $(timeout 5 xclip -o -selection clipboard)"
[ "$(timeout 5 xclip -o -selection clipboard)" = "Riverside Marina" ] || { echo "CONTROL NOT VALID"; exit 1; }
if ui | grep -q Riverside; then echo "CONTROL FAILED: the copy reached the phone without ClipBridge"; exit 1; fi
echo "CONTROL PASS: not paired, nothing arrives"; adb shell am force-stop com.google.android.contacts
adb shell uptime
nohup python3 docs/play/video/relay.py > "$OUT/relay.txt" 2>&1 &
adb shell svc power stayon true
adb shell am start -n $P/.MainActivity; sleep 5; need 'text="Pair"'
cat "$CODE"; echo
tap 'text="Pair"'; sleep 3; need 'Type a Code'
tap 'text="Type a Code'; sleep 2; need 'text="Join"'
adb shell input text "$(cat "$CODE")"; sleep 1
tap 'text="Join"'; sleep 12; need 'text="Not now"'; tap 'text="Not now"'; sleep 2
adb shell input keyevent KEYCODE_HOME
adb shell am force-stop com.android.permissioncontroller
adb shell am start -n $P/.MainActivity; sleep 6
ui | grep -oE 'text="[^"]+"'
shot 0-before; adb shell uptime
need 'Linked by'
# The phone's screen, to look at only: no input and no clipboard go through this window, and the emulator has none.
nohup ./scrcpy/scrcpy --no-control --no-audio --max-fps 10 --max-size 960 --video-bit-rate 3M --render-driver=software --window-title Phone --window-borderless \
  --window-x 1420 --window-y 10 --window-height 960 > "$OUT/scrcpy.txt" 2>&1 &
sleep 6
wmctrl -l -G
# where the windows go
xdotool windowsize $M 780 420; xdotool windowmove $M 560 40
C=$(xdotool search --name '^ClipBridge$' | tail -1); xdotool windowsize $C 520 900; xdotool windowmove $C 10 40
sleep 3; wmctrl -l -G; shot 1-placed
ffmpeg -loglevel error -y -f x11grab -framerate 15 -video_size 1920x1080 -i :99 -c:v libx264 -preset ultrafast -crf 16 "$OUT/raw.mp4" < /dev/null & FF=$!
T0=$(date +%s.%N); : > "$OUT/marks.txt"
mark() { echo "$(echo "$(date +%s.%N) - $T0" | bc) $*" | tee -a "$OUT/marks.txt"; }
mark "ClipBridge on the phone, linked to the computer on the left"; sleep 4
adb shell input keyevent KEYCODE_HOME; sleep 1
mark "ClipBridge is now in the background. Its notification shows that it stays connected"; adb shell cmd statusbar expand-notifications; sleep 6; shot 2-notification
adb shell cmd statusbar collapse; sleep 1
mark "Another app is open on the phone. Text is copied on the computer..."
contact; xdotool windowactivate --sync $M; xdotool key ctrl+a; sleep 1; xdotool key ctrl+c; sleep 4; shot 3-copied
mark "...and pasted on the phone: ClipBridge received it in the background"
adb shell input keyevent KEYCODE_PASTE; sleep 4; shot 4-pasted
ui | grep -q "Riverside Marina" && echo "PASTED ON THE PHONE" || { echo "NOT PASTED"; exit 1; }
mark "The other way: copy on the phone, then Send clipboard in the notification"
adb shell input keycombination 113 29; sleep 1; adb shell input keyevent KEYCODE_MOVE_END
adb shell input text "%sPhone"; sleep 1; adb shell input keycombination 113 29; sleep 1; adb shell input keycombination 113 31; sleep 2
adb shell cmd statusbar expand-notifications; sleep 2
tap 'text="Send clipboard"' || { tap 'text="ClipBridge"'; sleep 2; }
sleep 5; shot 5-sent
mark "and paste on the computer"
xdotool windowactivate --sync $M; xdotool key ctrl+End; xdotool key Return; xdotool key ctrl+v; sleep 5; shot 6-back; echo "the computer now has: $(timeout 5 xclip -o -selection clipboard)"
mark end
kill -INT $FF; wait $FF
adb exec-out screencap -p > "$OUT/phone.png"
# captions under the picture
python3 - "$OUT" <<'PY'
import sys
o=sys.argv[1]; m=[l.rstrip("\n").split(" ",1) for l in open(o+"/marks.txt")]
f=lambda t:"%d:%02d:%05.2f"%(t//3600,t%3600//60,t%60)
s="[Script Info]\nPlayResX: 1920\nPlayResY: 1080\n[V4+ Styles]\nFormat: Name,Fontname,Fontsize,PrimaryColour,BackColour,Bold,BorderStyle,Outline,Shadow,Alignment,MarginL,MarginR,MarginV\nStyle: D,DejaVu Sans,38,&H00FFFFFF,&H00000000,1,1,0,0,2,40,40,28\n[Events]\nFormat: Start,End,Style,Text\n"
for (a,t),(b,_) in zip(m,m[1:]): s+="Dialogue: %s,%s,D,%s\n"%(f(float(a)),f(float(b)),t)
open(o+"/captions.ass","w").write(s)
PY
END=$(tail -1 "$OUT/marks.txt" | cut -d' ' -f1)
ffmpeg -loglevel error -y -i "$OUT/raw.mp4" -t "$END" -vf "drawbox=y=985:h=95:c=0x0b1626:t=fill,ass=$OUT/captions.ass" -c:v libx264 -preset slow -crf 23 -pix_fmt yuv420p -movflags +faststart "$OUT/clipbridge-background-service.mp4"
rm -f "$OUT/raw.mp4"; ls -l "$OUT"; exit 0
