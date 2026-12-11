#!/bin/bash
# Подписывает сборку и загружает её в TestFlight.
# Нужны переменные: ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_P8, APPLE_TEAM_ID, BUILD_NUMBER.
# Пишет короткие логи в out/ (без имён сертификатов).
set -u
mkdir -p out build
KEY="$RUNNER_TEMP/AuthKey_$ASC_KEY_ID.p8"
printf '%s\n' "$ASC_KEY_P8" > "$KEY"
trap 'rm -f "$KEY"' EXIT
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$KEY" -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$ASC_ISSUER_ID")
COMMON=(-project Linza.xcodeproj -scheme Linza -configuration Release -destination 'generic/platform=iOS')

cat > build/ExportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$APPLE_TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

summarize() { # $1 = log, $2 = name
  grep -E "error:|warning: .*(sign|provision|profile|entitlement)|Signing|No profiles|no devices|requires a provisioning|ARCHIVE|EXPORT|Upload|upload" "$1" | sort -u | head -150 > "out/$2-errors.txt"
  tail -60 "$1" > "out/$2-tail.txt"
}

# 1. Обычный путь: архив с автоматической подписью разработчика.
xcodebuild "${COMMON[@]}" -derivedDataPath build/dd2 -archivePath build/Linza.xcarchive "${AUTH[@]}" \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" CODE_SIGN_STYLE=Automatic CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  archive > build/archive.log 2>&1
rc=$?
summarize build/archive.log archive
MODE=signed-archive
if [ $rc -ne 0 ]; then
  echo "Архив с подписью не собрался (код $rc), пробую архив без подписи и подпись при выгрузке"
  # 2. Запасной путь: без зарегистрированных устройств профиль разработчика не создать,
  #    поэтому архивируем без подписи, а подписывает облачный сертификат при выгрузке.
  rm -rf build/Linza.xcarchive
  xcodebuild "${COMMON[@]}" -derivedDataPath build/dd2 -archivePath build/Linza.xcarchive \
    DEVELOPMENT_TEAM="$APPLE_TEAM_ID" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" archive > build/archive2.log 2>&1
  rc=$?
  summarize build/archive2.log archive-unsigned
  [ $rc -ne 0 ] && { echo "Архив без подписи тоже не собрался"; exit $rc; }
  MODE=unsigned-archive
fi
echo "mode=$MODE" > out/testflight-mode.txt

xcodebuild -exportArchive -archivePath build/Linza.xcarchive -exportOptionsPlist build/ExportOptions.plist \
  -exportPath build/export "${AUTH[@]}" > build/export.log 2>&1
rc=$?
summarize build/export.log export
exit $rc
