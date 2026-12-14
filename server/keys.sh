#!/bin/bash
# Klaf 1.6.7: the keys for GIFs, stickers and clips in Messenger (KLIPY) and for public-domain photos, music and sounds
# (Openverse, OAuth2: Client ID + Client Secret; the server swaps them for a short-lived access token by itself).
# For the owner, root, in the Hetzner console. Start it with:
#   curl --proto-default https -fsSLo /root/k.sh raw.githubusercontent.com/Adam1289/klaf-updates/<commit>/server/keys.sh
#   bash /root/k.sh
# It installs boot.sh v6 (checked by SHA-256): v5 plus the key names KLIPY_KEY, OPENVERSE_CLIENT_ID and
# OPENVERSE_CLIENT_SECRET. Then it asks for each key with hidden input; Enter alone skips it.
# No Openverse keys yet? It can register Klaf with Openverse from here (your e-mail is needed for their confirmation
# letter); the Client ID and Secret then go straight into klaf-secret and are never shown.
# The keys are never printed, logged or sent anywhere except to their own service.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Только root."; exit 1; }

SHA=b35c2c8d393ecd5ff9b0c97e29d5d4ad6b684138
SUM=17cf9f8657fb472d7438242818b9bdf6f61fc0c81cf8a9b41bf2b7118029a698

echo "1/3 boot.sh v6"
curl -fsSLo /root/klaf-boot.sh "https://raw.githubusercontent.com/Adam1289/klaf-updates/$SHA/server/boot.sh"
echo "$SUM  /root/klaf-boot.sh" | sha256sum -c
bash /root/klaf-boot.sh > /root/klaf-boot.log 2>&1 || { tail -n 30 /root/klaf-boot.log; echo "boot.sh упал, журнал: /root/klaf-boot.log"; exit 1; }
tail -n 6 /root/klaf-boot.log

has() { grep -q "^$1=" /etc/klaf/owner.env 2>/dev/null; }

# NAME, what it is, how a real key looks. Hidden input; Enter alone = skip (an existing key stays).
ask() {
  echo
  echo "$2"
  has "$1" && echo "(ключ $1 уже есть — Enter оставит его)"
  local v=""
  read -r -s -p "Вставь $1 (поле «Вставь сюда» -> «В консоль»), символы не видны. Пусто + Enter — пропустить: " v; echo
  v="$(printf '%s' "$v" | tr -d '\r\n ')"
  if [ -z "$v" ]; then echo "Пропустил."; return 0; fi
  printf '%s\n' "$v" | klaf-secret set "$1" >/dev/null
  if [[ "$v" =~ $3 ]]; then echo "Сохранено: $1."; else echo "Сохранено: $1, но ключ выглядит странно (короткий или с лишними символами). Если что, запусти снова: bash /root/k.sh"; fi
  v=""
}

ask KLIPY_KEY "2/3 ключ KLIPY — GIF, стикеры и клипы в Мессенджере (partner.klipy.com -> API key)" '^[A-Za-z0-9_-]{16,}$'

echo
echo "3/3 Openverse — фото, музыка и звуки CC0 и Public Domain (OAuth2: Client ID и Client Secret)"
ask OPENVERSE_CLIENT_ID "Client ID Openverse" '^[A-Za-z0-9]{20,}$'
ask OPENVERSE_CLIENT_SECRET "Client Secret Openverse" '^[A-Za-z0-9]{40,}$'

if ! has OPENVERSE_CLIENT_ID || ! has OPENVERSE_CLIENT_SECRET; then
  echo
  echo "Ключей Openverse нет. Могу зарегистрировать Klaf в Openverse прямо отсюда: Client ID и Secret сразу сохранятся,"
  echo "на экран они не попадут. Openverse пришлёт письмо со ссылкой — её надо открыть, тогда лимиты станут выше."
  read -r -p "Email для письма Openverse (пусто + Enter — не регистрировать): " mail
  mail="$(printf '%s' "$mail" | tr -d '\r\n ')"
  if [ -n "$mail" ]; then
    MAIL="$mail" python3 - <<'PY'
import json, os, secrets, subprocess, urllib.request
body = json.dumps({'name': f'Klaf {secrets.token_hex(3)}', 'description': 'Klaf (klaf.site): public-domain photos, music and sounds in Klaf Slides and Klaf Messenger', 'email': os.environ['MAIL']}).encode()
req = urllib.request.Request('https://api.openverse.org/v1/auth_tokens/register/', data=body, headers={'Content-Type': 'application/json', 'User-Agent': 'Klaf/1.0 (https://klaf.site)'})
try:
    d = json.load(urllib.request.urlopen(req, timeout=30))
except Exception as e:
    raise SystemExit(f'Openverse не ответил: {getattr(e, "code", "")} {getattr(e, "reason", e)}')
for name, key in (('OPENVERSE_CLIENT_ID', 'client_id'), ('OPENVERSE_CLIENT_SECRET', 'client_secret')):
    v = d.get(key) or ''
    if not v: raise SystemExit('Openverse ответил без ключей.')
    subprocess.run(['klaf-secret', 'set', name], input=(v + '\n').encode(), check=True, stdout=subprocess.DEVNULL)
print('Зарегистрировано, Client ID и Secret сохранены. Открой письмо от Openverse и нажми ссылку подтверждения.')
PY
  fi
fi

echo
echo "Готово. Напиши Claude: готово"
