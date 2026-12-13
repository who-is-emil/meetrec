#!/bin/zsh
# Удаление Meetrec. Записи в ~/Meetings остаются, если не ответить "да" на вопрос о них.
# ffmpeg и whisper.cpp не удаляются: ими могут пользоваться другие программы.

SUPPORT="$HOME/Library/Application Support/Meetrec"

print "Закрываю Meetrec (если идет запись, она сохранится)..."
if pkill -x meetrec 2>/dev/null; then
  for i in {1..60}; do pgrep -x meetrec >/dev/null || break; sleep 1; done
fi

rm -rf ~/Applications/Meetrec.app
rm -f ~/Library/LaunchAgents/local.meetrec.plist
defaults delete local.meetrec 2>/dev/null
for svc in meetrec-ical meetrec-ical-2 meetrec-ical-3; do
  security delete-generic-password -s $svc >/dev/null 2>&1
done
rm -rf "$SUPPORT"
tccutil reset All local.meetrec >/dev/null 2>&1
print "Программа, настройки, ссылки на календари, модели и разрешения удалены."

if [[ -d ~/Meetings ]]; then
  read "answer?Удалить и все записи с расшифровками в ~/Meetings? Это нельзя отменить. [да/нет]: "
  if [[ $answer == "да" ]]; then
    rm -rf ~/Meetings
    print "Записи удалены."
  else
    print "Записи остались в ~/Meetings."
  fi
fi
print "Если ffmpeg и whisper.cpp больше не нужны: brew uninstall whisper-cpp ffmpeg"
