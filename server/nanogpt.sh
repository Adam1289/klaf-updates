#!/bin/bash
# Klaf 1.3.1: one-time setup of the NanoGPT key for AI moderation (klaf-moderate).
# For the owner, root, in the Hetzner console. The console there cannot type Shift symbols (& | " _ :),
# so this file holds the commands that need them. Start it with:
#   curl --proto-default https -fsSLo /root/n.sh raw.githubusercontent.com/Adam1289/klaf-updates/<commit>/server/nanogpt.sh
#   bash /root/n.sh
# It installs boot.sh v3 (checked by SHA-256), then asks for the key with hidden input (klaf-secret).
# The key is never printed, logged or sent anywhere from here.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Только root."; exit 1; }

SHA=bced39742b62437db4c59750ceff693a8c09dcb8
SUM=39de7adc046d53ea2a608c819041f0224d1ae42ce0c03fc28852ae0036e7a1b2

echo "1/2 boot.sh v3"
curl -fsSLo /root/klaf-boot.sh "https://raw.githubusercontent.com/Adam1289/klaf-updates/$SHA/server/boot.sh"
echo "$SUM  /root/klaf-boot.sh" | sha256sum -c
bash /root/klaf-boot.sh > /root/klaf-boot.log 2>&1 || { tail -n 30 /root/klaf-boot.log; echo "boot.sh упал, журнал: /root/klaf-boot.log"; exit 1; }
tail -n 12 /root/klaf-boot.log

echo
echo "2/2 ключ NanoGPT"
echo "Вставь ключ: поле «Вставь сюда» внизу -> «В консоль» -> Enter. Символы не видны, так и должно быть."
klaf-secret set NANOGPT_KEY

v="$(grep '^NANOGPT_KEY=' /etc/klaf/owner.env | cut -d= -f2-)"
if [[ "$v" =~ ^[A-Za-z0-9-]{20,}$ ]]; then
  echo "Ключ сохранён."
else
  echo "Ключ сохранён, но выглядит странно (короткий или с лишними символами). Если что, повтори: bash /root/n.sh"
fi
v=""
echo
echo "Готово. Напиши Claude: готово"
