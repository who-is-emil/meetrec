#!/bin/zsh
# Сборка Meetrec.app и установка в ~/Applications. Xcode не нужен, хватает Command Line Tools.
set -e
cd "${0:A:h}"
APP=build/Meetrec.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp App/Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.4" -o "$APP/Contents/MacOS/meetrec" Sources/*.swift \
  -framework CoreAudio -framework AVFoundation -framework AppKit
# Подпись без сертификата. После пересборки macOS может спросить разрешения заново.
codesign --force --sign - "$APP"

# Установка: закрыть запущенную копию, заменить, запустить значок
DEST=~/Applications/Meetrec.app
# если идет запись, программа сохранит ее перед выходом, ждем до 60 с
if pkill -x meetrec 2>/dev/null; then
  for i in {1..60}; do pgrep -x meetrec >/dev/null || break; sleep 1; done
fi
mkdir -p ~/Applications
rm -rf "$DEST"
cp -R "$APP" "$DEST"
echo "Установлено: $DEST"
if [[ "$1" != "--no-run" ]]; then open -g "$DEST"; echo "Значок запущен"; fi
