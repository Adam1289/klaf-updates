#!/bin/bash
# Klaf 1.6.4: the keys for pictures in Presentations (Pixabay) and search on the internet in Klaf AI (Tavily).
# For the owner, root, in the Hetzner console. The console there cannot type Shift symbols (& | " _ :),
# so this file holds the commands that need them. Start it with:
#   curl --proto-default https -fsSLo /root/k.sh raw.githubusercontent.com/Adam1289/klaf-updates/<commit>/server/keys.sh
#   bash /root/k.sh
# It installs boot.sh v5 (checked by SHA-256): v4 (calls: ufw UDP 3478 and 49160-49200, the TURN secret) plus the
# key name TAVILY_KEY. Then it asks for each key with hidden input (klaf-secret); any of them can be skipped.
# The keys are never printed, logged or sent anywhere from here.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Только root."; exit 1; }

SHA=591910c5c595366ed7d38e7dd63d5103747f3a03
SUM=eddfcbabcb6f4c5f5e05240b0e1c0a660e7995f73e2aaa2299ad2c2b4525d0a0

echo "1/3 boot.sh v5"
curl -fsSLo /root/klaf-boot.sh "https://raw.githubusercontent.com/Adam1289/klaf-updates/$SHA/server/boot.sh"
echo "$SUM  /root/klaf-boot.sh" | sha256sum -c
bash /root/klaf-boot.sh > /root/klaf-boot.log 2>&1 || { tail -n 30 /root/klaf-boot.log; echo "boot.sh упал, журнал: /root/klaf-boot.log"; exit 1; }
tail -n 12 /root/klaf-boot.log

# NAME, what it is for, how a real key looks
ask() {
  echo
  echo "$2"
  if grep -q "^$1=" /etc/klaf/owner.env 2>/dev/null; then
    read -r -p "Ключ $1 уже есть. Заменить? 1 и Enter — да, просто Enter — оставить: " a
    [ "$a" = 1 ] || { echo "Оставил."; return 0; }
  else
    read -r -p "1 и Enter — вставить ключ, просто Enter — пропустить: " a
    [ "$a" = 1 ] || { echo "Пропустил."; return 0; }
  fi
  echo "Вставь ключ: поле «Вставь сюда» внизу -> «В консоль» -> Enter. Символы не видны, так и должно быть."
  klaf-secret set "$1"
  v="$(grep "^$1=" /etc/klaf/owner.env | cut -d= -f2-)"
  if [[ "$v" =~ $3 ]]; then echo "Ключ сохранён."; else echo "Ключ сохранён, но выглядит странно (короткий или с лишними символами). Если что, запусти снова: bash /root/k.sh"; fi
  v=""
}

ask PIXABAY_KEY "2/3 ключ Pixabay — фото, стикеры и иллюстрации в Презентациях (pixabay.com/api/docs, после входа)" '^[0-9]+-[0-9a-f]{20,}$'
ask TAVILY_KEY "3/3 ключ Tavily — поиск в интернете в Klaf AI (app.tavily.com, бесплатно 1000 поисков в месяц)" '^tvly-[A-Za-z0-9-]{10,}$'

echo
echo "Готово. Напиши Claude: готово"
