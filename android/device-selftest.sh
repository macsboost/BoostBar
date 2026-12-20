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
