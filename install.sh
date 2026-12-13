#!/bin/zsh
# Установка и обновление Meetrec.
# Проверяет систему, ставит недостающее (Command Line Tools, Homebrew, ffmpeg, whisper.cpp),
# скачивает модели для расшифровки, собирает программу, включает автозапуск и запускает значок.
# Можно запускать повторно: обновит программу и докачает то, чего не хватает.

set -e
cd "${0:A:h}"
SUPPORT="$HOME/Library/Application Support/Meetrec"
MODELS="$SUPPORT/models"

step() { print -P "\n%B==> $1%b" }
fail() { print -P "\n%F{red}Не получилось:%f $1"; exit 1 }

# Если это копия из git, сначала подтягиваем свежую версию
if [[ -d .git ]] && git remote get-url origin >/dev/null 2>&1; then
  step "Проверяю обновления"
  git pull --ff-only --quiet || print "  Обновить не вышло, ставлю текущую версию"
fi

step "Проверяю систему"
ver=$(sw_vers -productVersion)
major=${ver%%.*}
minor=$(print $ver | cut -d. -f2)
if (( major < 14 || (major == 14 && minor < 4) )); then
  fail "нужна macOS 14.4 или новее, сейчас $ver. Обнови систему и запусти установку снова."
fi
print "  macOS $ver, процессор $(uname -m)"
[[ $(uname -m) == arm64 ]] || print "  Мак на Intel: запись работает, расшифровка будет в несколько раз медленнее."
free_gb=$(df -g "$HOME" | awk 'NR==2 {print $4}')
(( free_gb >= 5 )) || fail "нужно хотя бы 5 ГБ свободного места, сейчас $free_gb ГБ"

# Инструменты разработчика: компилятор Swift и git
if ! xcode-select -p >/dev/null 2>&1; then
  xcode-select --install 2>/dev/null || true
  fail "сейчас откроется окно установки инструментов разработчика (Command Line Tools).
Нажми \"Установить\", дождись конца (5-15 минут) и запусти установку Meetrec еще раз."
fi

# Homebrew: менеджер программ, через него ставятся ffmpeg и whisper.cpp
for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
  [[ -x $b ]] && eval "$($b shellenv)"
done
if ! command -v brew >/dev/null; then
  step "Ставлю Homebrew. Он попросит пароль от мака (при вводе символы не видны, это нормально)."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [[ -x $b ]] && eval "$($b shellenv)"
  done
  command -v brew >/dev/null || fail "Homebrew не установился"
fi

step "Ставлю ffmpeg и whisper.cpp"
for pkg in ffmpeg whisper-cpp; do
  if brew list --versions $pkg >/dev/null 2>&1; then
    print "  $pkg уже есть"
  else
    brew install $pkg || fail "не поставился $pkg"
  fi
done

step "Скачиваю модели для расшифровки (около 1,6 ГБ, только в первый раз)"
mkdir -p "$MODELS"
download() {  # файл, адрес, минимальный размер в байтах
  local f="$MODELS/$1"
  if [[ -f $f ]] && (( $(stat -f%z "$f") >= $3 )); then
    print "  $1 уже есть"
    return
  fi
  print "  $1"
  curl -fL --retry 3 --progress-bar -o "$f.part" "$2" || fail "не скачалась модель $1, проверь интернет и запусти снова"
  mv "$f.part" "$f"
}
download ggml-large-v3-turbo.bin "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin" 1600000000
download ggml-silero-v6.2.0.bin "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin" 800000

step "Собираю программу"
./build.sh --no-run || fail "сборка не прошла"

step "Включаю запуск при входе в систему"
mkdir -p ~/Library/LaunchAgents
cat > ~/Library/LaunchAgents/local.meetrec.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>local.meetrec</string>
	<key>ProgramArguments</key>
	<array><string>/usr/bin/open</string><string>-g</string><string>-a</string><string>$HOME/Applications/Meetrec.app</string></array>
	<key>RunAtLoad</key><true/>
</dict>
</plist>
EOF

open -g ~/Applications/Meetrec.app

print -P "
%B%F{green}Готово.%f%b В строке меню справа вверху появился значок микрофона, это Meetrec.

Что будет дальше:
  1. На первом созвоне macOS спросит доступ к микрофону и к записи системного звука
     для Meetrec. Нажми \"Разрешить\" в обоих окнах.
  2. Если созвон в Chrome, macOS спросит \"Meetrec управляет Google Chrome\".
     Это нужно, чтобы найти название встречи по ссылке. Нажми \"Разрешить\".
  3. Чтобы записи назывались как встречи в календаре, подключи Google Календарь:
     значок -> Настройки -> Подключить Google Календарь.

Записи и расшифровки лежат в папке ~/Meetings (Пользователь -> Meetings).
Обновить программу: снова запусти эту же команду установки.
"
