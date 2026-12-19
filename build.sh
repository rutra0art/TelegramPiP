#!/bin/zsh
# Собирает TelegramPiP.app рядом с этим скриптом.
set -euo pipefail
cd "$(dirname "$0")"

# Подписываем вне синхронизируемой папки, где Finder добавляет метаданные.
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/TelegramPiP.XXXXXXXX")
trap 'rm -rf "$STAGE"' EXIT

# Используем ту же локальную подпись для всех обновлений. Связка ключей
# предназначена только для сборки TelegramPiP. В приложение она не входит.
SIGNING_DIR=${TELEGRAMPIP_SIGNING_DIR:-"$PWD/.signing"}
KEYCHAIN="$SIGNING_DIR/TelegramPiP-signing.keychain-db"
ADHOC=${TELEGRAMPIP_ADHOC:-0}
if [[ "$ADHOC" == 1 && -e TelegramPiP.app ]]; then
    print -u2 "Для тестовой сборки без постоянной подписи нужна папка без TelegramPiP.app."
    exit 1
fi
if [[ -d TelegramPiP.app && ! -d "$SIGNING_DIR" ]]; then
    print -u2 "У существующей копии нет папки .signing. Для обновления используйте исходную папку проекта с прежней подписью."
    exit 1
fi
if [[ "$ADHOC" != 1 && ! -d "$SIGNING_DIR" ]]; then
    (
        umask 077
        mkdir "$SIGNING_DIR"
        cd "$STAGE"
        openssl rand -hex 32 > "$SIGNING_DIR/password"
        password=$(<"$SIGNING_DIR/password")
        cat > signing.cnf <<'CONFIG'
[req]
distinguished_name = name
x509_extensions = code_signing
prompt = no
[name]
CN = TelegramPiP Local Signing
[code_signing]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CONFIG
        openssl req -new -x509 -newkey rsa:3072 -nodes -days 3650 -config signing.cnf \
            -keyout signing-key.pem -out "$SIGNING_DIR/certificate.pem" 2>/dev/null
        # OpenSSL 3 требует -legacy для импорта в связку ключей. В LibreSSL такого флага нет.
        pkcs12_flags=()
        if [[ "$(openssl version)" == "OpenSSL 3."* ]]; then
            pkcs12_flags=(-legacy)
        fi
        openssl pkcs12 -export "${pkcs12_flags[@]}" -macalg sha1 -inkey signing-key.pem \
            -in "$SIGNING_DIR/certificate.pem" -out identity.p12 -passout "pass:$password"
        security create-keychain -p "$password" "$KEYCHAIN"
        security import identity.p12 -k "$KEYCHAIN" -P "$password" -T /usr/bin/codesign
        security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$KEYCHAIN" >/dev/null
    )
fi
if [[ "$ADHOC" != 1 && ( ! -f "$KEYCHAIN" || ! -f "$SIGNING_DIR/certificate.pem" || ! -f "$SIGNING_DIR/password" ) ]]; then
    print -u2 "Не найдены файлы постоянной подписи TelegramPiP в $SIGNING_DIR."
    exit 1
fi

APP="$STAGE/TelegramPiP.app"
ICONSET="$STAGE/AppIcon.iconset"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$ICONSET"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" Assets/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/TelegramPiP"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.telegram-pip</string>
    <key>CFBundleName</key><string>TelegramPiP</string>
    <key>CFBundleExecutable</key><string>TelegramPiP</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.9.5</string>
    <key>CFBundleVersion</key><string>24</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAccessibilityUsageDescription</key><string>Чтобы передавать нажатия, перетаскивание и прокрутку из плавающего окна в «Видеоповтор iPhone».</string>
    <key>NSScreenCaptureUsageDescription</key><string>Для показа выбранного окна Telegram, FaceTime или «Видеоповтор iPhone» поверх других окон.</string>
</dict>
</plist>
PLIST

if [[ "$ADHOC" == 1 ]]; then
    codesign --force --sign - "$APP"
else
    password=$(<"$SIGNING_DIR/password")
    security unlock-keychain -p "$password" "$KEYCHAIN"
    trap 'security lock-keychain "$KEYCHAIN" 2>/dev/null || true; rm -rf "$STAGE"' EXIT
    identity=$(openssl x509 -in "$SIGNING_DIR/certificate.pem" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)
    codesign --force --keychain "$KEYCHAIN" --timestamp=none --sign "$identity" "$APP"
fi
codesign --verify --strict "$APP"
if [[ -d TelegramPiP.app ]]; then
    # Смена сертификата сделала бы обновление отдельной программой для macOS.
    before=$(codesign -d -r- TelegramPiP.app 2>&1 | grep '^designated =>')
    after=$(codesign -d -r- "$APP" 2>&1 | grep '^designated =>')
    if [[ -z "$before" || "$before" != "$after" ]]; then
        print -u2 "Обновление остановлено. Подпись отличается от установленной версии TelegramPiP."
        exit 1
    fi
fi
ditto "$APP" TelegramPiP.app
xattr -d com.apple.FinderInfo TelegramPiP.app 2>/dev/null || true
# Finder может сразу вернуть FinderInfo. Строгая проверка выполнена до копирования.
codesign --verify --deep TelegramPiP.app
echo "Готово: $(pwd)/TelegramPiP.app"
