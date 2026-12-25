#!/bin/sh
# The Google Play listing's phone pictures, taken from the app itself on an emulator:  play-pictures.sh <debug apk> <folder>
# The machine names on the page are the debug build's sample ones.
set -e
APK="$1"; OUT="$2"; P=com.macsboost.clipbridge
mkdir -p "$OUT"
adb install -r "$APK"
for p in POST_NOTIFICATIONS BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE; do adb shell pm grant $P android.permission.$p || true; done
adb shell appops set $P SYSTEM_ALERT_WINDOW allow
adb shell settings put global sysui_demo_allowed 1
adb shell am broadcast -a com.android.systemui.demo -e command enter
adb shell am broadcast -a com.android.systemui.demo -e command clock -e hhmm 0941
adb shell am broadcast -a com.android.systemui.demo -e command battery -e level 100 -e plugged false
adb shell am broadcast -a com.android.systemui.demo -e command notifications -e visible false
shot() { adb exec-out screencap -p > "$OUT/clipbridge-$1.png"; }
open() { adb shell am force-stop $P; adb shell am start -n $P/.MainActivity "$@" > /dev/null; sleep 7; }
tap() {
  adb shell uiautomator dump /sdcard/p.xml > /dev/null 2>&1
  b=$(adb shell cat /sdcard/p.xml | tr '>' '\n' | grep "text=\"$1" | head -1 | sed 's/.*bounds="\[\([0-9]*\),\([0-9]*\)\]\[\([0-9]*\),\([0-9]*\)\].*/\1 \2 \3 \4/')
  set -- $b; adb shell input tap $((($1 + $3) / 2)) $((($2 + $4) / 2)); sleep 4
}
open --es clipdemo list; shot 1-machines
tap Pair; shot 2-pair
open --es clipdemo advanced; shot 4-advanced
open --ez paperclip true; adb shell input keyevent KEYCODE_HOME; sleep 4; shot 3-paperclip
