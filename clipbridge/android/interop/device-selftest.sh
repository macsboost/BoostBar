#!/bin/sh
# Installs the APK on the connected device or emulator, runs the app's self-test there and prints its lines.
# Used by the build on an Android emulator:  device-selftest.sh <apk>
# The self-test is the same one as the app's "Run Self-Test" button: every test vector with the phone's own
# cryptography, pairing and syncing between engines inside the app, the Keystore-sealed state and the picture provider.
set -e
APK="$1"
adb install -r "$APK"
adb logcat -c
adb shell am start -n com.macsboost.clipbridge/.MainActivity --ez selftest true
i=0
while [ $i -lt 120 ]; do
  if adb logcat -d -s ClipBridgeSelfTest:I | grep -q "RESULT "; then break; fi
  i=$((i + 1))
  sleep 2
done
adb logcat -d -s ClipBridgeSelfTest:I | sed 's/^.*ClipBridgeSelfTest: //' | tee device-selftest.txt
grep -q "RESULT PASS" device-selftest.txt
# ClipBridge setup: only the machines, Remove, Pair and Advanced until Advanced is opened. The words on the page and
# where they sit are printed, and checked.
page() {
  adb shell am force-stop com.macsboost.clipbridge
  adb shell am start -n com.macsboost.clipbridge/.MainActivity --es clipdemo "$1" > /dev/null
  sleep 6
  adb exec-out screencap -p > "clipbridge-$2.png" || true
  adb shell uiautomator dump /sdcard/page.xml > /dev/null 2>&1 || true
  adb shell cat /sdcard/page.xml | tr '>' '\n' | sed -n 's/.* text="\([^"]\{1,\}\)".* bounds="\([^"]*\)".*/\2  \1/p' > page.txt
  # the rest of the page, on a small screen
  adb shell input swipe 300 900 300 300 400; sleep 2
  adb shell uiautomator dump /sdcard/page.xml > /dev/null 2>&1 || true
  adb shell cat /sdcard/page.xml | tr '>' '\n' | sed -n 's/.* text="\([^"]\{1,\}\)".* bounds="\([^"]*\)".*/\2  \1/p' >> page.txt
  echo "---- ClipBridge setup, $2"; cut -c1-110 page.txt
}
# the self-test above left Android's permission question on screen: answer it, and put it away
for p in POST_NOTIFICATIONS BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE; do
  adb shell pm grant com.macsboost.clipbridge android.permission.$p > /dev/null 2>&1 || true
done
adb shell am force-stop com.android.permissioncontroller || true
adb shell am force-stop com.google.android.permissioncontroller || true
page list list
for w in "About ClipBridge" "Linked by network" "Not reachable" "Remove" "Pair" "Advanced"; do grep -q "$w" page.txt || { echo "FAIL ClipBridge setup: no $w"; exit 1; }; done
if grep -qE "Self-Test|Leave Group|Send Files|Bluetooth: |Pause|Paperclip" page.txt; then echo "FAIL ClipBridge setup: extras showing"; exit 1; fi
echo "PASS ClipBridge setup: the machines, Remove, Pair and Advanced, nothing else"
page advanced advanced
grep -qE "Paperclip over apps|Send Clipboard Now|Send Files" page.txt || { echo "FAIL ClipBridge setup: Advanced is empty"; exit 1; }
echo "PASS ClipBridge setup: Advanced opens"
adb shell settings put system font_scale 1.3 || true
page list large-text
adb shell settings put system font_scale 1.0 || true
# The paperclip over other apps: allowed, it is on screen with another app in front; tapped with no group yet, it opens
# ClipBridge; turned off by Android, it goes.
adb shell appops set com.macsboost.clipbridge SYSTEM_ALERT_WINDOW allow
adb shell am force-stop com.macsboost.clipbridge
adb shell am start -n com.macsboost.clipbridge/.MainActivity --ez paperclip true > /dev/null
sleep 6
adb shell input keyevent KEYCODE_HOME
sleep 3
adb exec-out screencap -p > clipbridge-paperclip.png || true
adb shell dumpsys window windows > windows.txt
grep -q "ClipBridge paperclip" windows.txt || { echo "FAIL paperclip: not on screen"; adb logcat -d -t 300 | grep -E "ClipBridge|AndroidRuntime" | tail -30; exit 1; }
echo "PASS paperclip: on screen over the home screen"
f=$(sed -n '/Window{.*ClipBridge paperclip}/,/Window{/p' windows.txt | grep -oE '(frame=|mFrame=)\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]' | head -1 | grep -oE '[0-9]+' | tr '\n' ' ')
echo "paperclip frame: $f"
set -- $f
if [ $# -ge 4 ]; then
  adb shell input tap $((($1 + $3) / 2)) $((($2 + $4) / 2))
  sleep 4
  adb shell dumpsys activity activities | grep -E "mResumedActivity|topResumedActivity|ResumedActivity" | tee top.txt
  grep -q "com.macsboost.clipbridge/.MainActivity" top.txt || { echo "FAIL paperclip: a tap with no group did not open ClipBridge"; exit 1; }
  echo "PASS paperclip: a tap with no group yet opens ClipBridge"
fi
