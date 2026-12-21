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
