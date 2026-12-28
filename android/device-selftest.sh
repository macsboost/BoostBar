#!/bin/sh
# Installs the APK on the connected device or emulator, runs the app's self-test there, prints its lines and takes a
# screenshot of the app. Used by the build on an Android emulator:  device-selftest.sh <apk>
# The self-test is the same one as the app's "Self-test" button.
set -e
APK="$1"
adb install -r "$APK"
adb logcat -c
adb shell am start -n com.macsboost.boostbar/.MainActivity --ez selftest true
i=0
while [ $i -lt 90 ]; do
  if adb logcat -d -s BoostBarSelfTest:I | grep -q "RESULT "; then break; fi
  i=$((i + 1))
  sleep 2
done
sleep 3
adb exec-out screencap -p > device-screen.png || true
adb logcat -d -s BoostBarSelfTest:I | sed 's/^.*BoostBarSelfTest: //' | tee device-selftest.txt
if ! grep -q "RESULT " device-selftest.txt; then adb logcat -d -t 200 '*:E' || true; fi
grep -q "RESULT PASS" device-selftest.txt
# ClipBridge inside BoostBar: its own self-test (the shared test messages with Android's cryptography, the
# Keystore-sealed store, the picture provider)
adb logcat -c
adb shell am force-stop com.macsboost.boostbar      # a fresh start, so the request is read when the screen is made
adb shell am start -n com.macsboost.boostbar/.MainActivity --ez clipselftest true
i=0
while [ $i -lt 120 ]; do
  if adb logcat -d -s ClipBridgeSelfTest:I | grep -q "RESULT "; then break; fi
  i=$((i + 1))
  sleep 2
done
adb logcat -d -s ClipBridgeSelfTest:I | sed 's/^.*ClipBridgeSelfTest: //' | tee device-clipbridge-selftest.txt
if ! grep -q "RESULT " device-clipbridge-selftest.txt; then adb logcat -d -t 3000 | grep -E "AndroidRuntime|FATAL|boostbar|ActivityTaskManager|ActivityManager: Start" | tail -60 || true; fi
grep -q "RESULT PASS" device-clipbridge-selftest.txt
# ClipBridge setup: only the machines, Remove, Pair and Advanced until Advanced is opened. The words on the page and
# where they sit are printed, and checked.
page() {
  adb shell am force-stop com.macsboost.boostbar
  adb shell am start -n com.macsboost.boostbar/.MainActivity --es clipdemo "$1" > /dev/null
  sleep 6
  adb exec-out screencap -p > "settings-clipbridge-$2.png" || true
  adb shell uiautomator dump /sdcard/page.xml > /dev/null 2>&1 || true
  adb shell cat /sdcard/page.xml | tr '>' '\n' | sed -n 's/.* text="\([^"]\{1,\}\)".* bounds="\([^"]*\)".*/\2  \1/p' > page.txt
  # the rest of the page, on a small screen
  adb shell input swipe 160 520 160 140 400; sleep 2
  adb shell uiautomator dump /sdcard/page.xml > /dev/null 2>&1 || true
  adb shell cat /sdcard/page.xml | tr '>' '\n' | sed -n 's/.* text="\([^"]\{1,\}\)".* bounds="\([^"]*\)".*/\2  \1/p' >> page.txt
  echo "---- ClipBridge setup, $2"; cut -c1-110 page.txt
}
# the self-test above left Android's permission question on screen: answer it, and put it away
for p in POST_NOTIFICATIONS BLUETOOTH_SCAN BLUETOOTH_CONNECT BLUETOOTH_ADVERTISE; do
  adb shell pm grant com.macsboost.boostbar android.permission.$p > /dev/null 2>&1 || true
done
adb shell am force-stop com.android.permissioncontroller || true
adb shell am force-stop com.google.android.permissioncontroller || true
page list list
for w in "Linked by network" "Not reachable" "Remove" "Pair" "Advanced"; do grep -q "$w" page.txt || { echo "FAIL ClipBridge setup: no $w"; exit 1; }; done
if grep -qE "Self-Test|Leave Group|Send Files|Bluetooth: |Pause" page.txt; then echo "FAIL ClipBridge setup: extras showing"; exit 1; fi
echo "PASS ClipBridge setup: the machines, Remove, Pair and Advanced, nothing else"
page advanced advanced
grep -qE "Send Clipboard Now|Send Files" page.txt || { echo "FAIL ClipBridge setup: Advanced is empty"; exit 1; }
echo "PASS ClipBridge setup: Advanced opens"
adb shell settings put system font_scale 1.3 || true
page list large-text
adb shell settings put system font_scale 1.0 || true
# Pictures of the settings screen in both of Holiday mode's layouts, on a 412 dp and a 360 dp wide screen and with
# the largest common text size, to look at in the build's files
shot() {
  adb shell am force-stop com.macsboost.boostbar
  adb shell am start -n com.macsboost.boostbar/.MainActivity "$@" > /dev/null
  sleep 5
}
shot --es holiday on;                    adb exec-out screencap -p > settings-holiday-on.png || true
shot --es holiday on --es jump Lights;   adb exec-out screencap -p > settings-holiday-on-lights.png || true
shot --es holiday off;                   adb exec-out screencap -p > settings-holiday-off.png || true
shot --es holiday off --es jump Eyes;    adb exec-out screencap -p > settings-holiday-off-eyes.png || true
adb shell wm density 480 || true
shot --es holiday on;                    adb exec-out screencap -p > settings-holiday-on-360dp.png || true
adb shell wm density reset || true
adb shell settings put system font_scale 1.3 || true
shot --es holiday off;                   adb exec-out screencap -p > settings-holiday-off-large-text.png || true
shot --es holiday on --es jump Lights;   adb exec-out screencap -p > settings-holiday-on-large-text.png || true
adb shell settings put system font_scale 1.0 || true
shot --es holiday december
