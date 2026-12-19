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
