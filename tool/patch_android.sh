#!/usr/bin/env bash
# Ajusta la carpeta android/ que genera `flutter create`:
# permisos, nombre visible de la app y desugaring (lo pide flutter_local_notifications).
set -euo pipefail
M=android/app/src/main/AndroidManifest.xml
PERMS='    <uses-permission android:name="android.permission.INTERNET"/>\
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION"/>\
    <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION"/>\
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE"/>\
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_LOCATION"/>\
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS"/>\
    <uses-permission android:name="android.permission.VIBRATE"/>\
    <uses-permission android:name="android.permission.WAKE_LOCK"/>'
grep -q ACCESS_FINE_LOCATION "$M" || sed -i "s#^\(\s*\)<application#$PERMS\n\1<application#" "$M"
sed -i 's#android:label="[^"]*"#android:label="Paradas en vivo"#' "$M"
# Para abrir teléfono, WhatsApp, mapas y webs desde la ficha de cada sitio
Q='<intent><action android:name="android.intent.action.VIEW"/><data android:scheme="https"/></intent><intent><action android:name="android.intent.action.DIAL"/><data android:scheme="tel"/></intent>'
if ! grep -q 'android:scheme="tel"' "$M"; then
  if grep -q '<queries>' "$M"; then
    sed -i "0,/<queries>/s##<queries>$Q#" "$M"
  else
    sed -i "s#^\(\s*\)<application#\1<queries>$Q</queries>\n\1<application#" "$M"
  fi
fi

if [ -f android/app/build.gradle ]; then
  G=android/app/build.gradle
  grep -q coreLibraryDesugaringEnabled "$G" || sed -i 's#compileOptions {#compileOptions {\n        coreLibraryDesugaringEnabled true#' "$G"
  grep -q desugar_jdk_libs "$G" || printf "\ndependencies {\n    coreLibraryDesugaring 'com.android.tools:desugar_jdk_libs:2.0.4'\n}\n" >> "$G"
else
  G=android/app/build.gradle.kts
  grep -q isCoreLibraryDesugaringEnabled "$G" || sed -i 's#compileOptions {#compileOptions {\n        isCoreLibraryDesugaringEnabled = true#' "$G"
  grep -q desugar_jdk_libs "$G" || printf '\ndependencies {\n    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.0.4")\n}\n' >> "$G"
fi
echo "--- Manifest"; cat "$M"; echo "--- Gradle"; cat "$G"
