#!/bin/bash
# =====================================================================================================================
# Klaf · klaf-core-01 · boot.sh  (version 6)
#
# Запускает владелец, в консоли Hetzner, от root. Скачивается из конкретного коммита и сверяется по SHA-256:
#   curl -fsSLo /root/klaf-boot.sh https://raw.githubusercontent.com/Adam1289/klaf-updates/<коммит>/server/boot.sh
#   echo "<sha256>  /root/klaf-boot.sh" | sha256sum -c && bash /root/klaf-boot.sh
#
# Что делает:
#   1. обновления Ubuntu, автоматические обновления безопасности (без перезагрузок), swap 4 ГБ, лимиты журналов;
#   2. стена ufw: внутрь только 80 и 443 (веб-сервер) и для звонков UDP 3478 и UDP 49160–49200 (TURN-ретранслятор
#      Klaf). SSH (22) закрыт: управление идёт без него;
#   3. Docker Engine из официального репозитория Docker;
#   4. пользователь klafci для GitHub-runner'а: без пароля, без sudo, не в группе docker, без доступа к /etc/klaf,
#      /opt/klaf, /root и сокету Docker (systemd: ProtectSystem=strict, NoNewPrivileges, ProtectProc=invisible …);
#   5. klaf-agent (root): выполняет только свои действия из фиксированного списка, только из ветки main,
#      берёт из репозитория только данные (настройки, compose-оверлей после проверки правил, Caddyfile, функции),
#      скрывает секреты во всём, что пишет обратно;
#   6. GitHub runner только для репозитория Adam1289/klaf-ops: скачивается с github.com, сверяется по SHA-256,
#      регистрируется токеном, который владелец вводит сам (ввод скрыт, токен никуда не сохраняется).
#   7. klaf-secret: владелец кладёт секреты (SMTP, Google…) на сервер скрытым вводом, в /etc/klaf/owner.env (600).
# Чего не делает: не трогает Hetzner Firewall, DNS, Supabase Cloud, данные; ничего не удаляет; не открывает SSH;
# не запускает Supabase (это действие stack-install / stack-up из klaf-ops, по команде владельца).
# Повторный запуск безопасен: обновляет агента и настройки, runner второй раз не регистрирует.
# =====================================================================================================================
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
say() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m%s\033[0m\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "Запусти от root."
. /etc/os-release
[ "${ID:-}" = ubuntu ] || die "Нужна Ubuntu (здесь ${PRETTY_NAME:-?})."
[ "$(uname -m)" = x86_64 ] || die "Нужен x86_64 (CX33)."
case "${VERSION_ID:-}" in 24.04) ;; *) echo "Проверено на Ubuntu 24.04, здесь ${VERSION_ID:-?}: продолжаю осторожно." ;; esac
REPO_URL=https://github.com/Adam1289/klaf-ops

say "1/7 Обновления и пакеты"
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confold upgrade
apt-get -y -q install ca-certificates curl gnupg git jq openssl zstd age python3 python3-yaml python3-websockets \
  unattended-upgrades ufw chrony acl
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
sed -i 's|^//\?\s*Unattended-Upgrade::Automatic-Reboot .*|Unattended-Upgrade::Automatic-Reboot "false";|' /etc/apt/apt.conf.d/50unattended-upgrades || true
if ! swapon --show | grep -q .; then
  fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
echo 'vm.swappiness=10' > /etc/sysctl.d/90-klaf.conf && sysctl --system >/dev/null
mkdir -p /etc/systemd/journald.conf.d && printf '[Journal]\nSystemMaxUse=500M\n' > /etc/systemd/journald.conf.d/klaf.conf
systemctl restart systemd-journald

say "2/7 Стена ufw: внутрь только 80 и 443, для звонков UDP 3478 и 49160–49200"
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw allow 443/udp >/dev/null
# звонки: STUN/TURN (coturn) и его порты ретрансляции; TURN через TLS идёт по 443 (имя turn.klaf.site)
ufw allow 3478/udp comment 'Klaf calls: STUN/TURN' >/dev/null
ufw allow 49160:49200/udp comment 'Klaf calls: TURN relay' >/dev/null
ufw --force enable >/dev/null
ufw status | sed 's/^/  /'

say "3/7 Docker"
if ! command -v docker >/dev/null 2>&1; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get -y -q install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
mkdir -p /etc/docker
[ -f /etc/docker/daemon.json ] || printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "20m", "max-file": "5" },\n  "live-restore": true\n}\n' > /etc/docker/daemon.json
systemctl enable --now docker >/dev/null 2>&1
echo "  $(docker --version)"

say "4/7 Пользователь klafci (runner): без sudo и без Docker"
id klafci >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/klafci --shell /usr/sbin/nologin klafci
passwd -l klafci >/dev/null 2>&1 || true
gpasswd -d klafci docker >/dev/null 2>&1 || true
gpasswd -d klafci sudo >/dev/null 2>&1 || true
rm -f /etc/sudoers.d/klafci /etc/sudoers.d/klafops
chmod 750 /home/klafci
install -d -m 0700 /etc/klaf /opt/klaf /var/lib/klaf /var/lib/klaf/backup
install -d -m 0755 /var/lib/klaf-agent
install -d -m 1730 -o root -g klafci /var/lib/klaf-agent/inbox
install -d -m 0750 -o root -g klafci /var/lib/klaf-agent/outbox
install -d -m 0700 /var/lib/klaf-agent/work
echo "  $(id klafci)"

say "5/7 klaf-agent"
install -d -m 0755 /usr/local/lib/klaf-agent
# --- agent.py (sha256 cc304b7a3e8655ba828f2121cdeb90c20d6ea45f6a022f7388e9434fda45e06c)
install -m 0755 -o root -g root /dev/null /usr/local/lib/klaf-agent/agent.py
cat > /usr/local/lib/klaf-agent/agent.py <<'KLAF_CC304B7A3E86'
#!/usr/bin/env python3
"""
klaf-agent: the only thing on klaf-core-01 that acts as root on behalf of GitHub.

The GitHub runner works as the user `klafci`: no sudo, no Docker, no access to /etc/klaf, /opt/klaf or /root.
It can only drop a request into /var/lib/klaf-agent/inbox (a name from the fixed list of actions below plus the
files of the repository's server/ folder) and read the answer in /var/lib/klaf-agent/outbox.

This agent (installed by boot.sh, root-owned, never taken from the repository) then:
  * accepts only actions from ACTIONS, only from refs/heads/main, only with well-formed arguments;
  * copies the request into a root-only folder and checks the bundle's SHA-256 before using it;
  * unpacks the bundle safely (no links, devices or paths outside the folder);
  * uses the bundle only as data: settings (fixed keys, checked values), the compose overlay (checked by
    `lint` below), the Caddyfile and the edge functions' code. The code it runs is its own (actions.sh);
  * hides every known secret in what it writes back (the log the runner shows in GitHub).

  agent.py run            process the inbox (systemd klaf-agent.service)
  agent.py lint FILE      check a merged compose config (json) against the policy; exit 1 if it breaks it
  agent.py redact         filter stdin → stdout, hiding secrets
"""
import hashlib, json, os, re, shutil, subprocess, sys, tarfile, time

BASE = '/var/lib/klaf-agent'
INBOX, OUTBOX, WORK = f'{BASE}/inbox', f'{BASE}/outbox', f'{BASE}/work'
ACTIONS_SH = '/usr/local/lib/klaf-agent/actions.sh'
SECRET_FILES = ['/etc/klaf/cloud.env', '/etc/klaf/owner.env', '/etc/klaf/mail.env', '/etc/klaf/turn.env', '/opt/klaf/supabase/.env', '/opt/klaf/supabase/functions.env']
VERSION = '1'

# name → (changes the server?, the word that must be typed in "confirm", or None)
ACTIONS = {
    'status':          (False, None),     # what the server is and what runs on it
    'stack-check':     (False, None),     # merged compose config + policy + what is open to the internet
    'stack-install':   (True,  None),     # self-hosted Supabase in /opt/klaf/supabase (not started)
    'stack-up':        (True,  None),     # start / update the containers
    'stack-stop':      (True,  None),     # stop the containers (data stays)
    'stack-logs':      (False, None),     # last lines of one service (arg = service)
    'cloud-token':     (True,  None),     # one-time token for ops-export in Supabase Cloud (prints only its hash)
    'cloud-fetch':     (True,  None),     # take the connection string and secrets from ops-export (root-only file)
    'backup-cloud':    (True,  None),     # dump Supabase Cloud: roles, schema, data, vault, files + manifest
    'restore-test':    (True,  'RESET'),  # empty the TEST database and restore the newest backup into it
    'files-restore':   (True,  None),     # upload the backed-up files into the new Storage
    'verify':          (False, None),     # compare Supabase Cloud, the backup and the new server
    'smoke':           (True,  None),     # end-to-end checks with temporary users on the new server
    'backup-new-test': (True,  None),     # back up the new database and restore it into a throw-away copy
    'mail-test':       (True,  None),     # letters through the Klaf Mail API to Resend's test addresses + refusals
    'go-live':         (True,  'LIVE'),   # the move: jobs on as in the cloud, journal for undoing, Klaf lives here
    'go-back':         (True,  'BACK'),   # undoing the move: jobs off here, Klaf lives in the cloud again
}
ARG_RE = re.compile(r'^[a-z0-9_.-]{0,40}$')
CONFIRM_RE = re.compile(r'^[A-Z0-9-]{0,20}$')
ID_RE = re.compile(r'^[0-9]{1,20}-[0-9]{1,4}$')
SHA_RE = re.compile(r'^[0-9a-f]{40}$')
HEX64 = re.compile(r'^[0-9a-f]{64}$')
MAX_BUNDLE = 20 * 1024 * 1024

# ---------------------------------------------------------------- secrets out of everything written back

PATTERNS = [
    (re.compile(r'(postgres(?:ql)?://)[^:/\s@]+:[^@\s]+@'), r'\1***:***@'),
    (re.compile(r'eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}'), '***jwt***'),
    (re.compile(r'sb_secret_[A-Za-z0-9_-]{8,}'), 'sb_secret_***'),
    (re.compile(r'-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----', re.S), '***private key***'),
    (re.compile(r'(?i)((?:pass(?:word|wd)?|secret|token|api[_-]?key)["\']?\s*[:=]\s*["\']?)[^\s"\',;]{6,}'), r'\1***'),
]
SECRET_NAME = re.compile(r'(?i)(pass|secret|token|key|jwt|cookie|salt|_url$|^dsn)')


def secret_values():
    vals = set()
    for p in SECRET_FILES:
        try:
            with open(p) as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith('#') or '=' not in line:
                        continue
                    k, v = line.split('=', 1)
                    v = v.strip().strip('"').strip("'")
                    if len(v) >= 6 and SECRET_NAME.search(k) and not k.endswith('PUBLISHABLE_KEY'):
                        vals.add(v)
                        # pieces of JSON keys (JWT_KEYS) and URL passwords appear on their own too
                        for part in re.findall(r'"(?:d|k|x|y)"\s*:\s*"([^"]{16,})"', v):
                            vals.add(part)
        except OSError:
            pass
    return sorted(vals, key=len, reverse=True)


class Redactor:
    def __init__(self):
        self.vals, self.at = [], 0.0

    def __call__(self, text):
        if time.time() - self.at > 2:  # actions create secrets on the way: look again every 2 s
            self.vals, self.at = secret_values(), time.time()
        for v in self.vals:
            if v in text:
                text = text.replace(v, '***')
        for rx, rep in PATTERNS:
            text = rx.sub(rep, text)
        return text

# ---------------------------------------------------------------- compose policy


ALLOWED_IMAGES = ('supabase/', 'postgrest/postgrest:', 'envoyproxy/envoy:', 'kong/kong:', 'kong:', 'caddy:',
                  'ghcr.io/imgproxy/imgproxy:', 'darthsim/imgproxy:', 'coturn/coturn:', 'nginx:')
PUBLIC_PORTS = {('caddy', 80), ('caddy', 443)}
# the host's own network only for these two (by name and image), and then with no published ports:
#   turn: the call relay (coturn) needs the real address and the relay ports (a relay between two people
#         through Docker's NAT loses the sender's address); edge: port 443 split by name (turn.klaf.site → coturn,
#         everything else → Caddy with the visitor's address). ufw decides what is reachable from outside.
HOST_NET = {'turn': 'coturn/coturn:', 'edge': 'nginx:'}
STACK = '/opt/klaf/supabase'


def lint(cfg, stack=STACK):
    """Problems in a merged `docker compose config --format json`, as text lines (empty = fine)."""
    bad = []
    for name, s in (cfg.get('services') or {}).items():
        img = s.get('image', '')
        if not img.startswith(ALLOWED_IMAGES):
            bad.append(f'{name}: образ {img!r} не из списка разрешённых')
        if s.get('build'):
            bad.append(f'{name}: сборка образа на сервере запрещена')
        if s.get('privileged'):
            bad.append(f'{name}: privileged')
        for k in ('cap_add', 'devices', 'device_cgroup_rules', 'sysctls'):
            if s.get(k):
                bad.append(f'{name}: {k}')
        for k in ('network_mode', 'pid', 'ipc', 'userns_mode', 'uts', 'cgroup'):
            v = str(s.get(k) or '')
            if k == 'network_mode' and v == 'host' and name in HOST_NET and img.startswith(HOST_NET[name]) and not s.get('ports'):
                continue
            if v == 'host' or v.startswith('container:') or v.startswith('service:'):
                bad.append(f'{name}: {k}={v}')
        for opt in s.get('security_opt') or []:
            if 'unconfined' in opt or 'disable' in opt:
                bad.append(f'{name}: security_opt {opt}')
        for v in s.get('volumes') or []:
            if v.get('type') == 'bind':
                src = os.path.normpath(v.get('source', ''))
                if 'docker.sock' in src or not (src == stack or src.startswith(stack + '/')):
                    bad.append(f'{name}: папка хоста {src} вне {stack}')
            elif v.get('type') not in ('volume', 'tmpfs', None):
                bad.append(f'{name}: том типа {v.get("type")}')
        for p in s.get('ports') or []:
            ip = p.get('host_ip') or '0.0.0.0'
            pub = int(p.get('published') or 0) if str(p.get('published') or '0').isdigit() else -1
            if ip not in ('127.0.0.1', '::1') and (name, pub) not in PUBLIC_PORTS:
                bad.append(f'{name}: порт {pub} открыт наружу ({ip})')
    return bad

# ---------------------------------------------------------------- one request


def safe_extract(tgz, dest):
    with tarfile.open(tgz, 'r:gz') as t:
        members = t.getmembers()
        if len(members) > 5000:
            raise ValueError('слишком много файлов в пакете')
        for m in members:
            if not (m.isfile() or m.isdir()):
                raise ValueError(f'в пакете не файл и не папка: {m.name}')
            if m.name.startswith('/') or '..' in m.name.split('/'):
                raise ValueError(f'путь вне папки: {m.name}')
        t.extractall(dest, filter='data')


def write_out(path, text, mode=0o640):
    tmp = path + '.tmp'
    with open(tmp, 'w') as f:
        f.write(text)
    os.chmod(tmp, mode)
    shutil.chown(tmp, 'root', 'klafci')
    os.replace(tmp, path)


def handle(req_path):
    rid = os.path.basename(req_path)[:-4]
    log_path, rc_path = f'{OUTBOX}/{rid}.log', f'{OUTBOX}/{rid}.rc'
    if not ID_RE.match(rid) or os.path.exists(rc_path):
        os.unlink(req_path)
        return
    red = Redactor()
    work = f'{WORK}/{rid}'
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work, mode=0o700)
    # copies, not renames: what klafci may still hold open is never what we use
    raw = open(req_path, 'rb').read(4096)
    os.unlink(req_path)
    bundle_src = f'{INBOX}/{rid}.tgz'
    bundle = f'{work}/bundle.tgz'
    try:
        with open(bundle_src, 'rb') as src, open(bundle, 'wb') as dst:
            n = 0
            while chunk := src.read(1 << 20):
                n += len(chunk)
                if n > MAX_BUNDLE:
                    raise ValueError('пакет больше 20 МБ')
                dst.write(chunk)
    except (OSError, ValueError) as e:
        bundle = None
        err = str(e)
    finally:
        try:
            os.unlink(bundle_src)
        except OSError:
            pass

    log = open(log_path + '.tmp', 'w')
    os.chmod(log_path + '.tmp', 0o640)
    shutil.chown(log_path + '.tmp', 'root', 'klafci')
    os.replace(log_path + '.tmp', log_path)

    def say(line):
        log.write(red(line.rstrip('\n')) + '\n')
        log.flush()

    def finish(code):
        log.close()
        write_out(rc_path, f'{code}\n')

    try:
        req = json.loads(raw)
        action, arg, confirm = req.get('action', ''), req.get('arg', ''), req.get('confirm', '')
        if action not in ACTIONS:
            raise ValueError(f'нет такого действия: {action!r}')
        if req.get('ref') != 'refs/heads/main':
            raise ValueError('действия выполняются только из ветки main')
        if not SHA_RE.match(req.get('sha', '')) or not HEX64.match(req.get('bundle_sha256', '')):
            raise ValueError('запрос неполный')
        if not ARG_RE.match(arg) or not CONFIRM_RE.match(confirm):
            raise ValueError('неверный аргумент')
        changes, word = ACTIONS[action]
        if word and confirm != word:
            raise ValueError(f'{action}: запусти с confirm = {word}')
        if bundle is None:
            raise ValueError(f'нет пакета: {err}')
        h = hashlib.sha256(open(bundle, 'rb').read()).hexdigest()
        if h != req['bundle_sha256']:
            raise ValueError('SHA-256 пакета не совпадает с запросом')
        safe_extract(bundle, f'{work}/bundle')
        server = f'{work}/bundle/server'
        if not os.path.isdir(server):
            raise ValueError('в пакете нет папки server/')
    except Exception as e:  # refuse, say why, nothing ran
        say(f'ОТКАЗ: {e}')
        finish(2)
        return

    say(f'klaf-agent {VERSION} · действие {action}{" " + arg if arg else ""} · коммит {req["sha"][:12]} · '
        f'{"меняет сервер" if changes else "только чтение"} · от {req.get("actor", "?")}')
    env = {'PATH': '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin', 'LANG': 'C.UTF-8',
           'HOME': '/root', 'KLAF_BUNDLE': server, 'KLAF_ARG': arg, 'KLAF_CONFIRM': confirm,
           'KLAF_REQ': rid, 'KLAF_SHA': req['sha'], 'KLAF_WORK': work}
    p = subprocess.Popen(['/bin/bash', ACTIONS_SH, action], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         stdin=subprocess.DEVNULL, env=env, cwd=work, text=True, errors='replace', bufsize=1)
    for line in p.stdout:
        say(line)
    code = p.wait()
    say(f'— готово, код {code}')
    finish(code)
    if code == 0:
        shutil.rmtree(work, ignore_errors=True)


def tidy():
    week = time.time() - 7 * 86400
    for d in (OUTBOX, WORK):
        for n in os.listdir(d):
            p = f'{d}/{n}'
            try:
                if os.path.getmtime(p) < week:
                    shutil.rmtree(p) if os.path.isdir(p) else os.unlink(p)
            except OSError:
                pass


def run():
    while True:
        reqs = sorted((f'{INBOX}/{n}' for n in os.listdir(INBOX) if n.endswith('.req')), key=os.path.getmtime)
        if not reqs:
            break
        for r in reqs:
            try:
                handle(r)
            except Exception as e:  # never leave the runner waiting forever
                rid = os.path.basename(r)[:-4]
                if ID_RE.match(rid):
                    write_out(f'{OUTBOX}/{rid}.rc', '3\n')
                print(f'klaf-agent: {r}: {e}', file=sys.stderr)
                try:
                    os.unlink(r)
                except OSError:
                    pass
    tidy()


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'run':
        run()
    elif cmd == 'lint':
        problems = lint(json.load(open(sys.argv[2])))
        for b in problems:
            print('  ✗ ' + b)
        sys.exit(1 if problems else 0)
    elif cmd == 'redact':
        r = Redactor()
        for line in sys.stdin:
            sys.stdout.write(r(line))
    else:
        sys.exit(__doc__)
KLAF_CC304B7A3E86
# --- actions.sh (sha256 be80dda2c281656e33666900369156dda18b63967318e4da1fa79c19361106e1)
install -m 0755 -o root -g root /dev/null /usr/local/lib/klaf-agent/actions.sh
cat > /usr/local/lib/klaf-agent/actions.sh <<'KLAF_BE80DDA2C281'
#!/bin/bash
# klaf-agent actions (root). Installed by boot.sh into /usr/local/lib/klaf-agent; never taken from the repository.
# From the repository only data is used ($KLAF_BUNDLE = its server/ folder): settings.env (fixed keys, checked
# values), override.yml (the merged compose config is checked by `agent.py lint`), the Caddyfile, the functions.
# Rules: no secret is ever printed; nothing outside the TEST database is deleted; Supabase Cloud is only read
# (except the one-time token table that the owner agreed to, filled by Claude, not from here).
set -euo pipefail
umask 077
ACTION="${1:-}"
B="${KLAF_BUNDLE:-}"
DIR=/opt/klaf/supabase
ETC=/etc/klaf
BK=/var/lib/klaf/backup
LIB=/usr/local/lib/klaf-agent
LOCAL_API=http://127.0.0.1:8000
FAILS=0

say() { printf '\n== %s\n' "$*"; }
ok() { printf '  ✓ %s\n' "$*"; }
no() { printf '  ✗ %s\n' "$*"; FAILS=$((FAILS + 1)); }
die() { printf 'ОШИБКА: %s\n' "$*"; exit 1; }

# ------------------------------------------------------------------ settings from the repository (checked)
declare -A RULE=(
  [SUPABASE_REF]='^self-hosted/v[0-9]+\.[0-9]+\.[0-9]+$'
  [PROXY_DOMAIN]='^[a-z0-9-]+(\.[a-z0-9-]+)+$'
  [SITE_URL]='^https://[a-z0-9.-]+(/[A-Za-z0-9/._-]*)?$'
  [ADDITIONAL_REDIRECT_URLS]='^[A-Za-z0-9:/*.,_-]*$'
  [PUBLISHABLE_KEY]='^sb_publishable_[A-Za-z0-9_-]{10,80}$'
  [OLD_REF]='^[a-z]{20}$'
  [STORAGE_BACKEND]='^file$'
  [JWT_FUNCTIONS]='^[a-z0-9,_-]*$'
  [ENABLE_EMAIL_SIGNUP]='^(true|false)$'
  [ENABLE_EMAIL_AUTOCONFIRM]='^(true|false)$'
  [ENABLE_PHONE_SIGNUP]='^(true|false)$'
  [ENABLE_ANONYMOUS_USERS]='^(true|false)$'
  [DISABLE_SIGNUP]='^(true|false)$'
  [JWT_EXPIRY]='^[0-9]{3,5}$'
  [SMTP_HOST]='^[a-z0-9.-]{0,80}$'
  [SMTP_PORT]='^[0-9]{2,5}$'
  [SMTP_USER]='^[A-Za-z0-9@._+-]{0,80}$'
  [SMTP_ADMIN_EMAIL]='^[A-Za-z0-9._+-]+@[a-z0-9.-]+$'
  [SMTP_SENDER_NAME]='^[A-Za-z0-9 ._-]{1,40}$'
  [GOOGLE_CLIENT_ID]='^[A-Za-z0-9._-]{0,120}$'
  [TURN_DOMAIN]='^[a-z0-9-]+(\.[a-z0-9-]+)+$'
)
load_settings() {
  local f="$B/stack/settings.env" line k v
  [ -n "$B" ] && [ -f "$f" ] || die "в пакете нет server/stack/settings.env"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    k="${line%%=*}"; v="${line#*=}"
    [[ -n "${RULE[$k]:-}" ]] || die "settings.env: неизвестный ключ $k"
    [[ "$v" =~ ${RULE[$k]} ]] || die "settings.env: недопустимое значение $k"
    printf -v "S_$k" '%s' "$v"
  done < "$f"
  for k in SUPABASE_REF PROXY_DOMAIN SITE_URL PUBLISHABLE_KEY OLD_REF; do
    v="S_$k"; [ -n "${!v:-}" ] || die "settings.env: нет $k"
  done
  OLD_API="https://${S_OLD_REF}.supabase.co"
}

# ------------------------------------------------------------------ the stack
installed() { [ -f "$DIR/.env" ]; }
need_stack() { installed || die "стек не установлен: сначала stack-install"; }
compose() { (cd "$DIR" && docker compose "$@"); }
envval() { grep -E "^$1=" "$DIR/.env" | tail -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//'; }
set_env() { # KEY VALUE → $DIR/.env (values never printed)
  python3 - "$DIR/.env" "$1" "$2" <<'PY'
import sys
p, k, v = sys.argv[1:]
lines = open(p).read().split('\n')
out, seen = [], False
for l in lines:
    if l.startswith(k + '='):
        if not seen:
            out.append(f'{k}={v}'); seen = True
    else:
        out.append(l)
if not seen:
    out.insert(len(out) - 1 if out and out[-1] == '' else len(out), f'{k}={v}')
open(p, 'w').write('\n'.join(out))
PY
}
dbq() { compose exec -T db psql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -X -qtA "$@"; }
pg_image() { awk '/image: supabase\/postgres:/{print $2; exit}' "$DIR/docker-compose.yml"; }

lint_stack() {
  local m="$KLAF_WORK/merged.json"
  compose config --format json > "$m" 2>"$KLAF_WORK/compose.err" || { sed -n '1,5p' "$KLAF_WORK/compose.err"; die "docker compose config не прошёл"; }
  if python3 "$LIB/agent.py" lint "$m"; then ok "конфигурация прошла проверку правил (порты, папки, права)"; else rm -f "$m"; die "конфигурация нарушает правила — не запускаю"; fi
  python3 - "$m" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
pub = [f"{n}:{p.get('published')}" for n, s in d['services'].items() for p in s.get('ports', []) if (p.get('host_ip') or '0.0.0.0') not in ('127.0.0.1', '::1')]
loc = [f"{n}:{p.get('published')}" for n, s in d['services'].items() for p in s.get('ports', []) if (p.get('host_ip') or '') in ('127.0.0.1', '::1')]
print('  наружу: ' + (', '.join(pub) or 'ничего'))
print('  только на сервере (127.0.0.1): ' + (', '.join(loc) or 'ничего'))
PY
  rm -f "$m"
}

wait_healthy() { # wait up to $1 seconds for every started service to be healthy or running
  local t=0 bad
  while :; do
    bad="$(compose ps --format '{{.Service}} {{.State}} {{.Health}}' | awk '$2 != "running" || ($3 != "" && $3 != "healthy") {print $1}')"
    [ -z "$bad" ] && return 0
    [ "$t" -ge "$1" ] && { echo "  не готовы: $(echo $bad)"; return 1; }
    sleep 5; t=$((t + 5))
  done
}

open_mounts() { # files the containers read must be readable by their own users (postgres, supavisor…), umask 077 makes them 0600
  find "$DIR/volumes" \( -path "$DIR/volumes/db/data" -o -path "$DIR/volumes/storage" \) -prune -o \
    \( -type d -exec chmod 0755 {} + \) -o \( -type f -exec chmod go+r {} + \)
  chmod 600 "$DIR/.env" "$DIR/functions.env" 2>/dev/null || true
}
caddy_check() { # Caddy reads its Caddyfile as soon as it changes (--watch): a new one must be valid before it is put there
  local t; t="$(mktemp -d)"
  install -m 0644 "$B/stack/Caddyfile" "$t/Caddyfile"
  if docker image inspect caddy:2 >/dev/null 2>&1; then
    if ! docker run --rm --network none -e PROXY_DOMAIN="${S_PROXY_DOMAIN:-localhost}" -v "$t:/etc/caddy:ro" caddy:2 \
         caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >"$t/out" 2>&1; then
      { grep -iE 'error|invalid' "$t/out" | tail -n 3 | sed 's/^/  /'; echo "ОШИБКА: новый Caddyfile не прошёл проверку — оставляю прежний"; } >&2
      rm -rf "$t"; exit 1
    fi
    echo "  Caddyfile проверен"
  fi
  rm -rf "$t"
}
copy_klaf_files() { # overlay, Caddyfile, functions, the edge's and the call relay's config from the bundle (data only)
  install -m 0644 "$B/stack/override.yml" "$DIR/docker-compose.klaf.yml"
  install -d -m 0755 "$DIR/volumes/proxy/caddy-klaf"
  caddy_check
  install -m 0644 "$B/stack/Caddyfile" "$DIR/volumes/proxy/caddy-klaf/Caddyfile"
  # port 443 split by name (edge, nginx) and the call relay (turn, coturn): plain config files, no secrets
  local d
  for d in edge turn; do
    [ -d "$B/stack/$d" ] || continue
    install -d -m 0755 "$DIR/volumes/$d"
    find "$DIR/volumes/$d" -maxdepth 1 -type f -delete
    for f in "$B/stack/$d"/*; do
      [ -f "$f" ] && [[ "$(basename "$f")" =~ ^[a-z0-9_.-]{1,40}$ ]] && install -m 0644 "$f" "$DIR/volumes/$d/$(basename "$f")"
    done
  done
  local f n
  for f in "$B"/functions/*/; do
    n="$(basename "$f")"
    [[ "$n" =~ ^[a-z0-9_-]{1,40}$ ]] && [ "$n" != main ] || continue
    rm -rf "$DIR/volumes/functions/$n"; cp -r "$f" "$DIR/volumes/functions/$n"
  done
  echo "  функции Klaf: $(cd "$B/functions" && ls -d */ | tr -d / | grep -v '^_' | tr '\n' ' ')"
  open_mounts
  # per-function sign-in check, like verify_jwt in Supabase Cloud
  local main="$DIR/volumes/functions/main/index.ts"
  if ! grep -q KLAF_JWT_FUNCTIONS "$main"; then
    python3 - "$main" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
m = re.search(r"const VERIFY_JWT = [^\n]+\n", s)
gate = re.search(r"if \(req\.method !== 'OPTIONS' && VERIFY_JWT\)", s)
if not m or not gate:
    sys.exit('main/index.ts изменился: проверку входа по функциям надо обновить')
s = s[:m.end()] + "// Klaf: functions that need a signed-in user (verify_jwt in Supabase Cloud)\nconst JWT_FUNCTIONS = new Set((Deno.env.get('KLAF_JWT_FUNCTIONS') ?? '').split(',').map((x) => x.trim()).filter(Boolean))\n" + s[m.end():]
s = s.replace("if (req.method !== 'OPTIONS' && VERIFY_JWT)", "if (req.method !== 'OPTIONS' && (VERIFY_JWT || JWT_FUNCTIONS.has(service_name)))", 1)
open(p, 'w').write(s)
PY
  fi
}

mail_secrets() { # generated once on this server, kept across restores (the hashes in the mail log depend on the pepper)
  local f="$ETC/mail.env"
  install -d -m 0700 "$ETC"
  if [ ! -s "$f" ]; then
    umask 077
    { printf 'KLAF_MAIL_HOOK_SECRET=v1,whsec_%s\n' "$(openssl rand -base64 32 | tr -d '\n')"
      printf 'KLAF_MAIL_TOKEN=%s\n' "$(openssl rand -hex 32)"
      printf 'KLAF_MAIL_PEPPER=%s\n' "$(openssl rand -hex 32)"; } > "$f.new"
    chmod 600 "$f.new"; mv "$f.new" "$f"
  fi
}
turn_secrets() { # the call relay's shared secret (TURN REST API): made once on this server, never leaves it except to km-turn and coturn
  local f="$ETC/turn.env"
  install -d -m 0700 "$ETC"
  if [ ! -s "$f" ]; then
    umask 077
    printf 'TURN_SECRET=%s\n' "$(openssl rand -hex 32)" > "$f.new"
    chmod 600 "$f.new"; mv "$f.new" "$f"
  fi
}
turn_secret() { grep -E '^TURN_SECRET=' "$ETC/turn.env" 2>/dev/null | cut -d= -f2- || true; }
public_ip() { # the address the server has on its own network card (Hetzner: the public one)
  ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1
}
mail_key() { grep -E '^RESEND_API_KEY=' "$ETC/owner.env" 2>/dev/null | cut -d= -f2- || true; }

write_functions_env() { # secrets of the edge functions: the cloud's own + the owner's keys + the Mail API (root-only, 600)
  mail_secrets
  umask 077
  { [ -s "$ETC/cloud.env" ] && grep -E '^FN_' "$ETC/cloud.env" | sed 's/^FN_//'
    grep -E '^(HACKERAI_KEY|RESEND_API_KEY|AIBOT_GOOGLE_KEY|NANOGPT_KEY|PIXABAY_KEY|TAVILY_KEY|KLIPY_KEY|OPENVERSE_CLIENT_ID|OPENVERSE_CLIENT_SECRET)=' "$ETC/owner.env" 2>/dev/null  # AIBOT_GOOGLE_KEY: /ai of @aitestbot; NANOGPT_KEY: klaf-moderate; PIXABAY_KEY, KLIPY_KEY, OPENVERSE_*: klaf-media; TAVILY_KEY: klaf-ai (search on the internet)
    cat "$ETC/mail.env"
    echo "MAIL_PROVIDER=resend"
    echo "MAIL_DOMAIN=klaf.site"
    echo "MAIL_OTP_MINUTES=60"
    echo "KLAF_PUBLIC_API=https://$S_PROXY_DOMAIN"
    echo "KLAF_SITE=$S_SITE_URL"
    # calls: km-turn gives short-lived TURN passwords made with this secret (STUN only while there is none)
    [ -n "$(turn_secret)" ] && echo "TURN_SECRET=$(turn_secret)"
    echo "TURN_HOST=$S_PROXY_DOMAIN"
    echo "TURN_TLS_HOST=${S_TURN_DOMAIN:-turn.klaf.site}"
  } | grep -v '^$' > "$DIR/functions.env.new" || true
  chmod 600 "$DIR/functions.env.new"; mv "$DIR/functions.env.new" "$DIR/functions.env"
  echo "  секреты функций: $(cut -d= -f1 "$DIR/functions.env" | tr '\n' ' ')"
}

apply_settings() {
  set_env COMPOSE_FILE "docker-compose.yml:docker-compose.caddy.yml:docker-compose.klaf.yml"
  set_env PROXY_DOMAIN "$S_PROXY_DOMAIN"
  set_env SUPABASE_PUBLIC_URL "https://$S_PROXY_DOMAIN"
  set_env API_EXTERNAL_URL "https://$S_PROXY_DOMAIN/auth/v1"
  set_env SITE_URL "$S_SITE_URL"
  set_env ADDITIONAL_REDIRECT_URLS "$S_ADDITIONAL_REDIRECT_URLS"
  set_env SUPABASE_PUBLISHABLE_KEY "$S_PUBLISHABLE_KEY"
  set_env API_GW_HTTP_PORT 8000
  set_env KLAF_JWT_FUNCTIONS "$S_JWT_FUNCTIONS"
  # the call relay (coturn, service turn): its secret, the address it relays on, its TLS name (port 443 via edge)
  turn_secrets
  set_env TURN_SECRET "$(turn_secret)"
  set_env TURN_PUBLIC_IP "$(public_ip)"
  set_env TURN_DOMAIN "${S_TURN_DOMAIN:-turn.klaf.site}"
  set_env STORAGE_TENANT_ID klaf
  set_env STUDIO_DEFAULT_ORGANIZATION Klaf
  set_env STUDIO_DEFAULT_PROJECT Klaf
  local k
  for k in ENABLE_EMAIL_SIGNUP ENABLE_EMAIL_AUTOCONFIRM ENABLE_PHONE_SIGNUP ENABLE_ANONYMOUS_USERS DISABLE_SIGNUP JWT_EXPIRY SMTP_PORT SMTP_ADMIN_EMAIL SMTP_SENDER_NAME; do
    v="S_$k"; [ -n "${!v:-}" ] && set_env "$k" "${!v}"
  done
  # mail and Google switch on only when the owner has typed their secrets on the server (klaf-secret)
  local own="$ETC/owner.env" sp="" gs="" sh="" su=""
  [ -f "$own" ] && { sp="$(grep -E '^SMTP_PASS=' "$own" | cut -d= -f2- || true)"; gs="$(grep -E '^GOOGLE_SECRET=' "$own" | cut -d= -f2- || true)"
                     sh="$(grep -E '^SMTP_HOST=' "$own" | cut -d= -f2- || true)"; su="$(grep -E '^SMTP_USER=' "$own" | cut -d= -f2- || true)"; }
  if [ -n "$(mail_key)" ]; then
    :  # letters go through the Klaf Mail API (below), SMTP is not needed
  elif [ -n "$sp" ] && [ -n "${S_SMTP_HOST:-$sh}" ]; then
    set_env SMTP_HOST "${S_SMTP_HOST:-$sh}"; set_env SMTP_USER "${S_SMTP_USER:-$su}"; set_env SMTP_PASS "$sp"
    echo "  письма: SMTP ${S_SMTP_HOST:-$sh}:${S_SMTP_PORT:-587}"
  else
    echo "  письма: SMTP ещё не задан (klaf-secret set SMTP_PASS) — подтверждение почты и сброс пароля не отправятся"
  fi
  if [ -n "$gs" ] && [ -n "${S_GOOGLE_CLIENT_ID:-}" ]; then
    set_env GOOGLE_ENABLED true; set_env GOOGLE_CLIENT_ID "$S_GOOGLE_CLIENT_ID"; set_env GOOGLE_SECRET "$gs"; echo "  Google: включён"
  else
    set_env GOOGLE_ENABLED false; echo "  Google: выключен (нужны GOOGLE_CLIENT_ID в settings.env и klaf-secret set GOOGLE_SECRET)"
  fi
  sp=""; gs=""
  # Klaf ID letters (confirmation, sign-in, password reset, security notices) go through the Klaf Mail API
  mail_secrets
  if [ -n "$(mail_key)" ]; then
    set_env KLAF_MAIL_HOOK_ENABLED true
    set_env KLAF_MAIL_HOOK_URI "https://$S_PROXY_DOMAIN/functions/v1/klaf-mail/hook"
    set_env KLAF_MAIL_HOOK_SECRET "$(grep -E '^KLAF_MAIL_HOOK_SECRET=' "$ETC/mail.env" | cut -d= -f2-)"
    echo "  письма: Klaf Mail API (Resend), отправители auth@ / security@ klaf.site"
  else
    set_env KLAF_MAIL_HOOK_ENABLED false
    echo "  письма: ключа Resend нет (klaf-secret set RESEND_API_KEY) — письма Klaf ID не отправятся"
  fi
  chmod 600 "$DIR/.env"
}

# ------------------------------------------------------------------ Supabase Cloud (read-only)
cloud_env() {
  [ -s "$ETC/cloud.env" ] || die "нет $ETC/cloud.env: сначала cloud-token, затем cloud-fetch"
  set -a; . "$ETC/cloud.env"; set +a
  [ -n "${CLOUD_DB:-}" ] || die "в $ETC/cloud.env нет рабочей строки подключения (cloud-fetch)"
}
# psql into Supabase Cloud from a throw-away container; the URL travels in the environment, never in arguments
cloudq() { PGURL="$CLOUD_DB" docker run --rm -i --network host -e PGURL "$(pg_image 2>/dev/null || echo supabase/postgres:17.6.1.136)" \
             sh -c 'exec psql "$PGURL" -v ON_ERROR_STOP=1 -X -qtA "$@"' psql "$@"; }
need_cli() {
  command -v supabase >/dev/null 2>&1 && return 0
  # v3 убрал --db-url у db dump, поэтому версия закреплена на последней v2; сумма — из checksums.txt выпуска
  local t v=2.122.1 f; t="$(mktemp -d)"; f="supabase_${v}_linux_amd64.tar.gz"
  curl -fsSL -o "$t/cli.tgz" "https://github.com/supabase/cli/releases/download/v$v/$f"
  curl -fsSL -o "$t/sums" "https://github.com/supabase/cli/releases/download/v$v/checksums.txt"
  (cd "$t" && grep " $f\$" sums | sed "s/$f\$/cli.tgz/" | grep -q . && grep " $f\$" sums | sed "s/$f\$/cli.tgz/" | sha256sum -c --quiet) || die "контрольная сумма Supabase CLI не совпала"
  tar xzf "$t/cli.tgz" -C "$t" supabase && install -m 0755 "$t/supabase" /usr/local/bin/supabase && rm -rf "$t"
  echo "  Supabase CLI $v (контрольная сумма совпала)"
}

# ================================================================== actions

act_status() {
  say "Сервер"
  . /etc/os-release; echo "  $(hostname), $PRETTY_NAME, ядро $(uname -r), $(uptime -p)"
  echo "  $(nproc) vCPU · память $(free -h | awk '/Mem:/{print $2" всего, "$7" свободно"}') · диск / $(df -h / | awk 'NR==2{print $4" свободно из "$2}')"
  say "Адреса"
  ip -br addr | grep -v '^lo' | sed 's/^/  /'
  say "Порты, открытые не только на самом сервере"
  ss -ltnH | awk '{print $4}' | grep -vE '^(127\.|\[::1\]|::1)' | sort -u | sed 's/^/  /' || true
  say "Стена ufw"
  ufw status | sed 's/^/  /'
  say "Права runner'а (klafci)"
  echo "  $(id klafci)"
  if sudo -l -U klafci 2>/dev/null | grep -q 'may run'; then no "у klafci есть sudo"; else ok "sudo нет"; fi
  if id -nG klafci | grep -qw docker; then no "klafci в группе docker"; else ok "доступа к Docker нет"; fi
  say "Docker и стек"
  echo "  Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'нет')"
  if installed; then echo "  Supabase $(cat "$DIR/.klaf-ref" 2>/dev/null || echo '?')"; compose ps --format '  {{.Service}}: {{.State}} {{.Health}}' 2>/dev/null; else echo "  стек не установлен"; fi
  say "Выход в интернет"
  local u
  for u in https://github.com https://registry-1.docker.io/v2/ https://pqkgmkolwlotvrezllie.supabase.co/auth/v1/health; do
    printf '  %-55s %s\n' "$u" "$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$u" || echo '—')"
  done
  say "Секреты на сервере (только имена)"
  for u in "$ETC"/*.env; do [ -f "$u" ] && echo "  $(basename "$u"): $(cut -d= -f1 "$u" | tr '\n' ' ')"; done
  say "Резервные копии"
  ls -1 "$BK" 2>/dev/null | sed 's/^/  /' || echo "  нет"
}

act_stack_check() {
  load_settings
  if installed; then copy_klaf_files >/dev/null; apply_settings >/dev/null; lint_stack; else echo "Стек не установлен: проверю после stack-install."; fi
}

act_stack_install() {
  load_settings
  local src="/opt/klaf/src/${S_SUPABASE_REF//\//_}"
  if [ ! -d "$src/docker" ]; then
    rm -rf "$src.tmp"; install -d -m 0755 /opt/klaf/src
    umask 022; git clone -q --depth 1 --branch "$S_SUPABASE_REF" --filter=blob:none --sparse https://github.com/supabase/supabase.git "$src.tmp"
    git -C "$src.tmp" sparse-checkout set docker
    mv "$src.tmp" "$src"; umask 077
  fi
  say "Supabase $S_SUPABASE_REF (коммит $(git -C "$src" rev-parse --short=12 HEAD))"
  if ! installed; then
    install -d -m 0700 "$DIR"
    cp -a "$src/docker/." "$DIR/"
    cp "$DIR/.env.example" "$DIR/.env"; chmod 600 "$DIR/.env"
    # the helper scripts print the keys they make: their output goes nowhere
    (cd "$DIR" && sh utils/generate-keys.sh --update-env </dev/null >/dev/null 2>&1) || die "не удалось создать ключи (generate-keys.sh)"
    (cd "$DIR" && sh utils/add-new-auth-keys.sh --update-env </dev/null >/dev/null 2>&1) || die "не удалось создать ключи (add-new-auth-keys.sh)"
    ok "ключи и пароли созданы на сервере (в лог не выводятся)"
  else
    local was; was="$(cat "$DIR/.klaf-ref" 2>/dev/null || true)"
    [ "$was" = "$S_SUPABASE_REF" ] || die "установлен $was, а в settings.env $S_SUPABASE_REF: обновление версии — отдельное действие (ещё не готово)"
    ok "стек уже установлен: обновляю настройки Klaf, Caddyfile и функции"
  fi
  printf '%s\n' "$S_SUPABASE_REF" > "$DIR/.klaf-ref"
  [ -f "$DIR/functions.env" ] || install -m 0600 /dev/null "$DIR/functions.env"
  say "Файлы Klaf"; copy_klaf_files
  say "Настройки"; apply_settings
  say "Проверка"; lint_stack
  echo; echo "Не запущено. Дальше: stack-up."
}

act_stack_up() {
  load_settings; need_stack
  copy_klaf_files >/dev/null; apply_settings; write_functions_env
  lint_stack
  say "Образы"; compose pull -q 2>&1 | tail -n 3
  local ip dns svc=""
  ip="$(curl -4 -s -m 10 https://api.ipify.org || true)"
  dns="$(getent ahostsv4 "$S_PROXY_DOMAIN" | awk 'NR==1{print $1}' || true)"
  if [ -n "$ip" ] && [ "$dns" = "$ip" ]; then
    ok "$S_PROXY_DOMAIN → $ip: Caddy получит сертификат HTTPS"
  else
    echo "  $S_PROXY_DOMAIN ещё не указывает на этот сервер (${dns:-нет записи}, сервер ${ip:-?}): Caddy пока не запускаю"
    svc="$(compose config --services | grep -vx caddy | tr '\n' ' ')"
  fi
  local tn="${S_TURN_DOMAIN:-turn.klaf.site}" tdns
  tdns="$(getent ahostsv4 "$tn" | awk 'NR==1{print $1}' || true)"
  if [ -n "$ip" ] && [ "$tdns" = "$ip" ]; then ok "$tn → $ip: звонки получат TURN через TLS на 443"
  else echo "  $tn ещё не указывает на этот сервер (${tdns:-нет записи}): TURN работает по UDP 3478, TLS на 443 — когда появится запись"; fi
  say "Запуск"
  # shellcheck disable=SC2086
  compose up -d --remove-orphans $svc 2>&1 | grep -vE '^\s*$' | tail -n 30
  if wait_healthy 300; then ok "все службы работают"; else no "не все службы поднялись (stack-logs <служба>)"; fi
  compose ps --format '  {{.Service}}: {{.State}} {{.Health}}'
  if [ -z "$svc" ]; then
    local code
    code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' --resolve "$S_PROXY_DOMAIN:443:127.0.0.1" "https://$S_PROXY_DOMAIN/auth/v1/health" || echo 000)"
    if [ "$code" != 000 ]; then ok "HTTPS через 443 отвечает ($code)"; else no "HTTPS через 443 не отвечает (stack-logs edge, stack-logs caddy)"; fi
  fi
  [ "$FAILS" = 0 ]
}

act_stack_stop() { need_stack; compose stop 2>&1 | tail -n 20; ok "остановлено, данные на месте"; }

act_stack_logs() {
  need_stack
  local s="${KLAF_ARG:-}"
  [ -n "$s" ] || die "укажи службу в arg (например auth, storage, realtime, functions, db, caddy)"
  compose config --services | grep -qx "$s" || die "нет службы $s"
  compose logs --no-color --tail 200 "$s" 2>&1
}

act_cloud_token() {
  install -d -m 0700 "$ETC"
  local tok h
  tok="$(openssl rand -hex 32)"
  printf 'EXPORT_TOKEN=%s\n' "$tok" > "$ETC/export.env"; chmod 600 "$ETC/export.env"
  h="$(printf '%s' "$tok" | sha256sum | cut -d' ' -f1)"; tok=""
  echo "SHA-256 одноразового токена (это не секрет, по нему токен не восстановить):"
  echo "  $h"
  echo "Claude впишет его в Supabase Cloud (ops.export_tokens, срок 2 часа), потом: cloud-fetch."
}

act_cloud_fetch() {
  load_settings
  [ -s "$ETC/export.env" ] || die "нет токена: сначала cloud-token"
  . "$ETC/export.env"
  local hdr resp code
  hdr="$(mktemp)"; resp="$(mktemp)"
  printf 'x-klaf-ops: %s\ncontent-type: application/json\n' "$EXPORT_TOKEN" > "$hdr"
  code="$(curl -sS -m 30 -o "$resp" -w '%{http_code}' -X POST -H @"$hdr" --data '{}' "$OLD_API/functions/v1/ops-export" || echo 000)"
  rm -f "$hdr"
  [ "$code" = 200 ] || { rm -f "$resp"; die "ops-export ответил $code (токен не вписан, истёк или функция не развёрнута)"; }
  python3 - "$resp" "$ETC/cloud.env" "$S_OLD_REF" <<'PY'
import json, re, sys, urllib.parse
d = json.load(open(sys.argv[1])); out, ref = sys.argv[2], sys.argv[3]
lines = []
u = d.get('db_url') or ''
if u:
    lines.append(f'CLOUD_DB_DIRECT={u}')
    p = urllib.parse.urlsplit(u)
    pw = urllib.parse.unquote(p.password or '')
    q = urllib.parse.quote(pw, safe='')
    for host in ('aws-1-eu-central-1.pooler.supabase.com', 'aws-0-eu-central-1.pooler.supabase.com'):
        lines.append(f'CLOUD_DB_POOLER_{host.split("-")[1]}=postgresql://postgres.{ref}:{q}@{host}:5432/postgres?sslmode=require')
if d.get('service_key'):
    lines.append(f"CLOUD_SERVICE_KEY={d['service_key']}")
for k, v in sorted((d.get('functions') or {}).items()):
    if re.fullmatch(r'[A-Z0-9_]{1,40}', k) and v and '\n' not in v:
        lines.append(f'FN_{k}={v}')
open(out, 'w').write('\n'.join(lines) + '\n')
print('  получено: ' + ', '.join(l.split('=')[0] for l in lines))
PY
  rm -f "$resp"; chmod 600 "$ETC/cloud.env"
  say "Подключение к базе Supabase Cloud"
  set -a; . "$ETC/cloud.env"; set +a
  local c
  for c in CLOUD_DB_POOLER_1 CLOUD_DB_POOLER_0 CLOUD_DB_DIRECT; do
    [ -n "${!c:-}" ] || continue
    CLOUD_DB="${!c}"
    if v="$(cloudq -c 'select version()' 2>/dev/null)"; then
      ok "${c}: $(echo "$v" | cut -d' ' -f1-2)"
      grep -v '^CLOUD_DB=' "$ETC/cloud.env" > "$ETC/cloud.env.new"; printf 'CLOUD_DB=%s\n' "$CLOUD_DB" >> "$ETC/cloud.env.new"
      chmod 600 "$ETC/cloud.env.new"; mv "$ETC/cloud.env.new" "$ETC/cloud.env"
      break
    else
      echo "  $c: не подключился"
    fi
  done
  grep -q '^CLOUD_DB=' "$ETC/cloud.env" || die "ни один способ подключения к базе облака не сработал"
  say "Версии в облаке"
  echo "  auth: $(curl -s -m 10 "$OLD_API/auth/v1/health" -H "apikey: $S_PUBLISHABLE_KEY" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("version","?"))' 2>/dev/null || echo '?')"
  echo "  открытые ключи подписи входа (JWKS): $(curl -s -m 10 "$OLD_API/auth/v1/.well-known/jwks.json" | python3 -c 'import json,sys; k=json.load(sys.stdin).get("keys",[]); print(", ".join(x.get("alg","?") for x in k) or "нет (облако подписывает общим секретом)")' 2>/dev/null || echo '?')"
}

act_backup_cloud() {
  load_settings; cloud_env; need_cli
  local ts d; ts="$(date -u +%Y%m%dT%H%M%SZ)"; d="$BK/$ts"
  install -d -m 0700 "$BK" "$d"
  say "Отпечаток облака до копии"
  cloudq -F $'\t' -f - < "$LIB/census.sql" > "$d/census.before.tsv"
  echo "  $(grep -c . "$d/census.before.tsv") строк сверки"
  say "База: роли, схема, данные (Supabase CLI; облако только читается)"
  ( cd "$d"
    supabase db dump --db-url "$CLOUD_DB" -f roles.sql --role-only >/dev/null 2>"$d/dump.err" || { tail -n 5 "$d/dump.err"; exit 1; }
    supabase db dump --db-url "$CLOUD_DB" -f schema.sql >/dev/null 2>>"$d/dump.err" || { tail -n 5 "$d/dump.err"; exit 1; }
    supabase db dump --db-url "$CLOUD_DB" -f data.sql --use-copy --data-only -x vault.secrets -x storage.buckets_vectors -x storage.vector_indexes >/dev/null 2>>"$d/dump.err" || { tail -n 5 "$d/dump.err"; exit 1; } )
  ok "дамп: roles $(du -h "$d/roles.sql" | cut -f1), schema $(du -h "$d/schema.sql" | cut -f1), data $(du -h "$d/data.sql" | cut -f1)"
  say "То, что дамп Supabase не берёт"
  cloudq -F $'\t' -c "select name, translate(encode(convert_to(decrypted_secret,'UTF8'),'base64'), E'\\n', ''), translate(coalesce(description,''), E'\\t\\n\\r', '   ') from vault.decrypted_secrets order by name" > "$d/vault.tsv"
  echo "  секреты vault: $(wc -l < "$d/vault.tsv") (значения только в файле root)"
  cloudq -c "select format('drop policy if exists %I on %I.%I; create policy %I on %I.%I as %s for %s to %s%s%s;', policyname, schemaname, tablename, policyname, schemaname, tablename, permissive, cmd, (select string_agg(case when r = 'public' then 'public' else quote_ident(r) end, ',') from unnest(roles) r), coalesce(' using (' || qual || ')', ''), coalesce(' with check (' || with_check || ')', '')) from pg_policies where schemaname in ('storage', 'realtime') order by schemaname, tablename, policyname" > "$d/policies.sql"
  echo "  правила доступа storage/realtime: $(grep -c . "$d/policies.sql")"
  cloudq -c "select pg_get_triggerdef(t.oid) || ';' from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace where not t.tgisinternal and n.nspname = 'auth' and c.relname = 'users'" > "$d/auth-triggers.sql"
  echo "  триггеры auth.users: $(grep -c . "$d/auth-triggers.sql")"
  cloudq -F $'\t' -c "select jobname, schedule, translate(encode(convert_to(command,'UTF8'),'base64'), E'\\n', ''), active from cron.job order by jobname" > "$d/cron.tsv"
  echo "  задачи cron: $(wc -l < "$d/cron.tsv")"
  cloudq -c "select format('insert into supabase_migrations.schema_migrations(version, statements, name, created_by, idempotency_key, rollback) values (%L, %L, %L, %L, %L, %L) on conflict (version) do nothing;', version, statements, name, created_by, idempotency_key, rollback) from supabase_migrations.schema_migrations order by version" > "$d/migrations.sql"
  echo "  история миграций: $(grep -c '^insert into supabase_migrations' "$d/migrations.sql")"
  cloudq -f - < "$LIB/acl.sql" > "$d/acl.sql"
  echo "  права доступа anon/authenticated/service_role: $(grep -c . "$d/acl.sql") команд"
  say "Файлы Storage"
  cloudq -c "select coalesce(json_agg(json_build_object('bucket', bucket_id, 'name', name, 'size', (metadata->>'size')::bigint, 'type', metadata->>'mimetype', 'cache', metadata->>'cacheControl') order by bucket_id, name), '[]') from storage.objects" > "$d/objects.json"
  SRC_API="$OLD_API" SRC_KEY="$CLOUD_SERVICE_KEY" python3 "$LIB/storage.py" backup "$d/objects.json" "$d" || no "не все файлы скачались"
  say "Отпечаток облака после копии"
  cloudq -F $'\t' -f - < "$LIB/census.sql" > "$d/census.after.tsv"
  local changed; changed="$(diff <(grep -v $'^size\t' "$d/census.before.tsv") <(grep -v $'^size\t' "$d/census.after.tsv") | grep -c '^>' || true)"
  if [ "$changed" = 0 ]; then ok "за время копии в облаке ничего не изменилось: копия согласована"; else echo "  за время копии изменилось строк сверки: $changed (люди пользуются Klaf — для пробы это нормально)"; fi
  chmod -R go-rwx "$d"
  printf '%s\n' "$ts" > "$BK/LATEST"
  say "Копия $ts"
  echo "  $(du -sh "$d" | cut -f1) в $d (только root)"
  [ "$FAILS" = 0 ]
}

latest_backup() { [ -s "$BK/LATEST" ] || die "нет резервной копии: сначала backup-cloud"; echo "$BK/$(cat "$BK/LATEST")"; }

trust_old_keys() { # new server also accepts the cloud's still-valid sign-ins (its public keys only)
  local jwks; jwks="$(curl -s -m 10 "$OLD_API/auth/v1/.well-known/jwks.json" || true)"
  python3 - "$DIR/.env" "$jwks" <<'PY'
import json, sys
p, raw = sys.argv[1], sys.argv[2]
try:
    old = [k for k in json.loads(raw).get('keys', []) if k.get('kty') in ('EC', 'RSA', 'OKP') and 'd' not in k]
except Exception:
    old = []
lines = open(p).read().split('\n')
env = {l.split('=', 1)[0]: l.split('=', 1)[1] for l in lines if '=' in l and not l.startswith('#')}
def load(k, default):
    try:
        return json.loads(env.get(k) or default)
    except Exception:
        return json.loads(default)
keys, jwks = load('JWT_KEYS', '[]'), load('JWT_JWKS', '{"keys":[]}')
have = {k.get('kid') for k in keys}
added = 0
for k in old:
    if k.get('kid') in have:
        continue
    v = {**k, 'key_ops': ['verify']}
    keys.append(v); jwks.setdefault('keys', []).append(v); added += 1
env_out = []
for l in lines:
    if l.startswith('JWT_KEYS='):
        l = 'JWT_KEYS=' + json.dumps(keys, separators=(',', ':'))
    elif l.startswith('JWT_JWKS='):
        l = 'JWT_JWKS=' + json.dumps(jwks, separators=(',', ':'))
    env_out.append(l)
open(p, 'w').write('\n'.join(env_out))
print(f'  открытых ключей облака добавлено для проверки: {added}' if old else
      '  в облаке нет открытых ключей (оно подписывает общим секретом): прежние токены приложение обменяет само при первом запросе')
PY
  chmod 600 "$DIR/.env"
}

act_restore_test() {
  load_settings; need_stack; cloud_env
  local d; d="$(latest_backup)"
  for f in roles.sql schema.sql data.sql vault.tsv policies.sql auth-triggers.sql cron.tsv; do [ -f "$d/$f" ] || die "в копии нет $f"; done
  say "Тестовая база стирается (подтверждено RESET) и создаётся заново из копии $(basename "$d")"
  compose down --remove-orphans 2>&1 | tail -n 2
  rm -rf "$DIR/volumes/db/data" "$DIR/volumes/storage/klaf"
  copy_klaf_files >/dev/null; apply_settings >/dev/null
  trust_old_keys
  lint_stack
  say "Пустой Supabase: база и службы создают свои схемы"
  compose up -d db >/dev/null 2>&1; wait_healthy 180 || die "база не поднялась"
  compose up -d auth storage realtime rest meta imgproxy >/dev/null 2>&1; wait_healthy 240 || die "службы не поднялись"
  compose stop auth storage realtime rest >/dev/null 2>&1
  say "Восстановление (одна транзакция: всё или ничего)"
  { cat "$d/roles.sql" "$d/schema.sql"; echo 'SET session_replication_role = replica;'; cat "$d/data.sql"; } \
    | compose exec -T db psql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -X -q --single-transaction > "$KLAF_WORK/restore.out" 2>&1 \
    || { grep -E 'ERROR|ОШИБКА' "$KLAF_WORK/restore.out" | head -n 5; die "восстановление не прошло (база осталась пустой)"; }
  ok "схема и данные восстановлены"
  say "Что дамп не переносит"
  local n=0 name b64 desc
  while IFS=$'\t' read -r name b64 desc; do
    [ -n "$name" ] || continue
    printf "select vault.create_secret(convert_from(decode('%s','base64'),'UTF8'), '%s', '%s') where not exists (select 1 from vault.secrets where name = '%s');\n" \
      "$b64" "${name//\'/}" "${desc//\'/}" "${name//\'/}" | dbq >/dev/null
    n=$((n + 1))
  done < "$d/vault.tsv"
  ok "секреты vault: $n"
  dbq -f - < "$d/policies.sql" >/dev/null && ok "правила доступа storage/realtime: $(grep -c . "$d/policies.sql")"
  dbq -c "$(sed 's/^CREATE TRIGGER/CREATE OR REPLACE TRIGGER/' "$d/auth-triggers.sql")" >/dev/null && ok "триггеры auth.users: $(grep -c . "$d/auth-triggers.sql")"
  if [ -s "$d/migrations.sql" ]; then
    dbq >/dev/null <<'SQL'
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text,
  created_by text, idempotency_key text, rollback text[]);
SQL
    dbq -f - < "$d/migrations.sql" >/dev/null && ok "история миграций: $(grep -c '^insert into supabase_migrations' "$d/migrations.sql")"
  fi
  local job sched cmd act
  : > "$KLAF_WORK/cron-active"
  while IFS=$'\t' read -r job sched cmd act; do
    [ -n "$job" ] || continue
    printf "select cron.schedule('%s', '%s', convert_from(decode('%s','base64'),'UTF8'));\n" "${job//\'/}" "${sched//\'/}" "$cmd" | dbq >/dev/null
    [ "${act:-t}" = f ] || echo "${job//\'/}" >> "$KLAF_WORK/cron-active"
  done < "$d/cron.tsv"
  # which jobs ran in the cloud: go-live turns exactly these on here
  install -m 0600 "$KLAF_WORK/cron-active" "$BK/cron-active"
  dbq >/dev/null <<SQL
update cron.job set command = replace(command, '$OLD_API', 'http://api-gw:8000') where command like '%$OLD_API%';
do \$\$ declare r record; begin
  for r in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.prosrc like '%$OLD_API%' loop
    execute replace(pg_get_functiondef(r.oid), '$OLD_API', 'http://api-gw:8000');
  end loop; end \$\$;
-- test copy: scheduled jobs stay off (the janitor would clean the shared R2 bucket)
update cron.job set active = false;
-- the new server says Klaf lives here (apps pinned to it for checking stay; nobody else talks to it yet)
do \$\$ begin if to_regclass('public.klaf_where') is not null then update public.klaf_where set server = 'hetzner', changed = now(); end if; end \$\$;
SQL
  ok "задачи cron: $(dbq -c 'select count(*) from cron.job') (на тестовой копии выключены), адреса функций → этот сервер"
  # the restore ran under this database's default privileges (anon/authenticated get everything): set the cloud's own
  if [ -s "$d/acl.sql" ]; then
    dbq -1 -f - < "$d/acl.sql" >/dev/null && ok "права доступа как в облаке: $(grep -c . "$d/acl.sql") команд"
  else
    no "в копии нет acl.sql: права anon/authenticated не выровнены с облаком (сделай новую копию)"
  fi
  say "Секреты функций"
  write_functions_env
  say "Запуск"
  # shellcheck disable=SC2046  # service names, one word each
  compose up -d $(compose config --services | grep -vx caddy) >/dev/null 2>&1
  wait_healthy 300 && ok "службы работают" || no "не все службы поднялись"
  echo; echo "Дальше: files-restore, затем verify и smoke."
  [ "$FAILS" = 0 ]
}

new_keys() { SERVICE="$(envval SERVICE_ROLE_KEY)"; PUB="$(envval SUPABASE_PUBLISHABLE_KEY)"; export SERVICE PUB; }

act_files_restore() {
  need_stack; local d; d="$(latest_backup)"; new_keys
  say "Файлы из копии $(basename "$d") → новый Storage"
  # who owns each file and when it was made: kept aside (in a schema the API does not serve) while the files upload
  dbq -c "create schema if not exists klaf_ops; revoke all on schema klaf_ops from public, anon, authenticated;
          drop table if exists klaf_ops.objects_keep;
          create table klaf_ops.objects_keep as select id, owner, owner_id, created_at, user_metadata from storage.objects;" >/dev/null
  DST_API="$LOCAL_API" DST_KEY="$SERVICE" python3 "$LIB/storage.py" restore "$d/files.json" "$d/files" || no "не все файлы загрузились"
  dbq -c "update storage.objects o set owner = k.owner, owner_id = k.owner_id, created_at = k.created_at, user_metadata = k.user_metadata
            from klaf_ops.objects_keep k where k.id = o.id; drop table klaf_ops.objects_keep;" >/dev/null
  ok "владельцы и даты файлов возвращены как были"
  DST_API="$LOCAL_API" DST_KEY="$SERVICE" python3 "$LIB/storage.py" check "$d/files.json" || no "файлы отличаются"
  [ "$FAILS" = 0 ]
}

act_verify() {
  need_stack; load_settings; local d; d="$(latest_backup)"
  say "Сверка: копия $(basename "$d") ↔ новый сервер ↔ облако сейчас"
  dbq -F $'\t' -f - < "$LIB/census.sql" > "$KLAF_WORK/new.tsv"
  local live="$KLAF_WORK/live.tsv"; : > "$live"
  if [ -s "$ETC/cloud.env" ]; then cloud_env; cloudq -F $'\t' -f - < "$LIB/census.sql" > "$live" 2>/dev/null || : > "$live"; fi
  python3 - "$d/census.after.tsv" "$KLAF_WORK/new.tsv" "$live" "$d/census.before.tsv" <<'PY' || FAILS=$((FAILS + 1))
import sys
def load(p):
    out = {}
    try:
        for l in open(p):
            parts = l.rstrip('\n').split('\t')
            if len(parts) == 3:
                out[(parts[0], parts[1])] = parts[2]
    except OSError:
        pass
    return out
bk, new, live, before = (load(p) for p in sys.argv[1:5])
info = {'size', 'cron-active'}
# a table that changed while the copy was being made (presence, counters) cannot match row for row: shown, not counted
moving = {k for k in bk if k[0] == 'rows' and before and before.get(k) != bk.get(k)}
# a table the new Supabase version adds and the cloud does not have yet: shown, not counted
added = {k for k in new if k[0] == 'rows' and k not in bk and new.get(k, '').startswith('0 ')}
bad = 0
groups = {}
for k in sorted(set(bk) | set(new)):
    groups.setdefault(k[0], []).append(k)
for g, keys in groups.items():
    good = [k for k in keys if bk.get(k) == new.get(k)]
    soft = [k for k in keys if bk.get(k) != new.get(k) and (k in moving or k in added or (g == 'extensions' and bk.get(k) and new.get(k)))]
    wrong = [k for k in keys if bk.get(k) != new.get(k) and k not in soft]
    if g in info:
        for k in keys:
            print(f'  · {g} {k[1]}: копия {bk.get(k, "—")}, новый {new.get(k, "—")}')
        continue
    mark = '✓' if not wrong else '✗'
    print(f'  {mark} {g}: совпало {len(good)} из {len(keys)}' + (f', объяснимых отличий {len(soft)}' if soft else ''))
    for k in wrong[:15]:
        print(f'      ≠ {k[1]}: копия {bk.get(k, "—")} · новый {new.get(k, "—")}')
    for k in soft:
        why = 'менялась во время копии' if k in moving else ('новая пустая таблица новой версии' if k in added else 'есть, другая версия расширения')
        print(f'      · {k[1]}: {why} (копия {bk.get(k, "—")} · новый {new.get(k, "—")})')
    bad += len(wrong)
u = lambda m, n: m.get(('users', n), '—')
print()
print(f'  Аккаунты: в копии {u(bk, "count")}, на новом {u(new, "count")}; ID {"совпали" if u(bk, "ids") == u(new, "ids") else "НЕ совпали"};'
      f' хеши паролей {"совпали — входить прежними паролями" if u(bk, "password hashes") == u(new, "password hashes") else "НЕ совпали"};'
      f' двухэтапный вход {"совпал" if u(bk, "mfa factors") == u(new, "mfa factors") else "НЕ совпал"}')
if live:
    moved = [k for k in bk if k[0] == 'rows' and live.get(k) != bk.get(k)]
    print(f'  Облако с момента копии: изменились таблицы: {len(moved)}' + (f' ({", ".join(k[1] for k in moved[:8])}{"…" if len(moved) > 8 else ""})' if moved else ''))
print(f'  Итог сверки: {"всё совпало" if not bad else f"расхождений: {bad}"}')
sys.exit(1 if bad else 0)
PY
  say "Файлы"
  new_keys
  DST_API="$LOCAL_API" DST_KEY="$SERVICE" python3 "$LIB/storage.py" check "$d/files.json" || no "файлы отличаются"
  say "Функции"
  local fn code
  for fn in $(cd "$B/functions" && ls -d */ | tr -d / | grep -v '^_'); do
    code="$(curl -s -o /dev/null -m 15 -w '%{http_code}' -X OPTIONS -H 'origin: https://klaf.site' "$LOCAL_API/functions/v1/$fn" || echo 000)"
    if [[ "$code" =~ ^[1-4][0-9][0-9]$ && "$code" != 404 ]]; then ok "$fn отвечает ($code)"; else no "$fn: $code (нет функции или она падает)"; fi
  done
  [ "$FAILS" = 0 ]
}

act_smoke() {
  need_stack; new_keys
  API="$LOCAL_API" python3 "$LIB/smoke.py"
}

act_backup_new_test() {
  need_stack
  local t img v rc=0; t="$(mktemp -d /var/lib/klaf/restoretest.XXXX)"; img="$(pg_image)"; v="klaf-restoretest-$$"
  say "Резервная копия новой базы"
  compose exec -T db pg_dump -U supabase_admin -d postgres -Fc > "$t/db.dump"
  ok "pg_dump: $(du -h "$t/db.dump" | cut -f1)"
  say "Восстановление в одноразовую копию (отдельный контейнер, без сети)"
  docker volume create "$v" >/dev/null
  docker run -d --name "$v" --network none -v "$v:/var/lib/postgresql/data" -e POSTGRES_PASSWORD="$(openssl rand -hex 16)" "$img" >/dev/null
  # the image starts a temporary server while it initialises: wait for the real one, not the first pg_isready
  local _; for _ in $(seq 90); do docker logs "$v" 2>&1 | grep -q 'init process complete' && docker exec "$v" pg_isready -U postgres -q 2>/dev/null && break; sleep 2; done
  # roles that the stack's own init scripts add (the bare image does not): only grants refer to them
  docker exec -i "$v" psql -U supabase_admin -d postgres -X -q >/dev/null 2>&1 <<'SQL'
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'supabase_functions_admin') then create role supabase_functions_admin; end if;
  if not exists (select 1 from pg_roles where rolname = 'supabase_realtime_admin') then create role supabase_realtime_admin; end if;
end $$;
SQL
  docker exec -i "$v" pg_restore -U supabase_admin -d postgres --no-owner --clean --if-exists < "$t/db.dump" > "$t/restore.log" 2>&1 || true
  local a b
  a="$(dbq -c "select (select count(*) from auth.users), (select count(*) from storage.objects), (select count(*) from pg_tables where schemaname = 'public')" )"
  b="$(docker exec "$v" psql -U supabase_admin -d postgres -X -qtA -c "select (select count(*) from auth.users), (select count(*) from storage.objects), (select count(*) from pg_tables where schemaname = 'public')" 2>/dev/null || echo '?')"
  echo "  новая база: аккаунты|файлы|таблицы = $a"
  echo "  из копии:   аккаунты|файлы|таблицы = $b"
  if [ "$a" = "$b" ]; then ok "копия восстанавливается (замечаний pg_restore: $(grep -c ERROR "$t/restore.log" || true))"
  else no "копия восстановилась не полностью ($(grep -c ERROR "$t/restore.log" || true) ошибок)"; grep -m 5 'ERROR' "$t/restore.log" | cut -c1-160 | sed 's/^/    /'; rc=1; fi
  docker rm -f "$v" >/dev/null; docker volume rm "$v" >/dev/null; rm -rf "$t"
  ok "одноразовая копия удалена"
  return $rc
}

act_mail_test() {
  need_stack; new_keys
  [ -n "$(mail_key)" ] || die "ключа Resend на сервере нет: klaf-secret set RESEND_API_KEY, затем stack-up"
  API="$LOCAL_API" python3 "$LIB/mailtest.py"
}

klaf_where() { dbq -c "do \$\$ begin if to_regclass('public.klaf_where') is not null then update public.klaf_where set server = '$1', changed = now(); end if; end \$\$;" >/dev/null; }

act_go_live() {
  need_stack
  say "Задачи по расписанию (как работали в облаке)"
  [ -s "$BK/cron-active" ] || die "нет списка задач из облака: сначала restore-test"
  local j
  while read -r j; do [ -n "$j" ] && printf "update cron.job set active = true where jobname = '%s';\n" "${j//\'/}"; done < "$BK/cron-active" | dbq >/dev/null
  ok "включены: $(dbq -c "select coalesce(string_agg(jobname, ', ' order by jobname), '—') from cron.job where active")"
  say "Журнал изменений (для возможного отката в облако)"
  dbq >/dev/null <<'SQL'
create schema if not exists klaf_ops;
create table if not exists klaf_ops.journal (
  id bigint generated always as identity primary key, at timestamptz not null default now(),
  tbl text not null, op text not null, pk jsonb, row jsonb);
create or replace function klaf_ops.journal_row() returns trigger language plpgsql security definer set search_path = '' as $$
declare k text[]; o jsonb;
begin
  select array_agg(a.attname::text order by a.attnum) into k from pg_catalog.pg_index i
    join pg_catalog.pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
    where i.indrelid = TG_RELID and i.indisprimary;
  o := case when TG_OP = 'DELETE' then to_jsonb(OLD) else to_jsonb(NEW) end;
  insert into klaf_ops.journal (tbl, op, pk, row) values (TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME, TG_OP,
    (select jsonb_object_agg(x, o -> x) from unnest(k) x), case when TG_OP = 'DELETE' then null else o end);
  return null;
end $$;
do $$ declare t record; begin
  for t in select n.nspname s, c.relname r from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where c.relkind = 'r' and ((n.nspname = 'public' and c.relname not in ('km_presence'))
       or (n.nspname = 'auth' and c.relname in ('users', 'identities', 'mfa_factors'))
       or (n.nspname = 'storage' and c.relname = 'objects'))
  loop
    execute format('create or replace trigger klaf_journal after insert or update or delete on %I.%I for each row execute function klaf_ops.journal_row()', t.s, t.r);
  end loop; end $$;
SQL
  ok "журнал на $(dbq -c "select count(*) from pg_trigger where tgname = 'klaf_journal'") таблицах"
  say "Klaf живёт здесь"
  klaf_where hetzner
  ok "klaf_where = $(dbq -c "select server from public.klaf_where")"
  [ "$FAILS" = 0 ]
}

act_go_back() {
  need_stack
  say "Откат: задачи выключены, Klaf снова в облаке"
  dbq -c "update cron.job set active = false" >/dev/null
  klaf_where cloud
  ok "задачи cron выключены, klaf_where = $(dbq -c "select server from public.klaf_where")"
  ok "изменений в журнале после переключения: $(dbq -c "select count(*) from klaf_ops.journal" 2>/dev/null || echo 0)"
  echo "Данные из журнала переносятся в облако отдельно (после проверки), облако снимается с паузы из Supabase."
}

case "$ACTION" in
  status) act_status ;;
  stack-check) act_stack_check ;;
  stack-install) act_stack_install ;;
  stack-up) act_stack_up ;;
  stack-stop) act_stack_stop ;;
  stack-logs) act_stack_logs ;;
  cloud-token) act_cloud_token ;;
  cloud-fetch) act_cloud_fetch ;;
  backup-cloud) act_backup_cloud ;;
  restore-test) act_restore_test ;;
  files-restore) act_files_restore ;;
  verify) act_verify ;;
  smoke) act_smoke ;;
  backup-new-test) act_backup_new_test ;;
  mail-test) act_mail_test ;;
  go-live) act_go_live ;;
  go-back) act_go_back ;;
  *) die "нет действия $ACTION" ;;
esac
KLAF_BE80DDA2C281
# --- storage.py (sha256 b293ac1c4053606eaeee98bb743f13a77bc92e2239147d5e3d1b8691b1c8a34e)
install -m 0755 -o root -g root /dev/null /usr/local/lib/klaf-agent/storage.py
cat > /usr/local/lib/klaf-agent/storage.py <<'KLAF_B293AC1C4053'
#!/usr/bin/env python3
"""
Klaf Storage files: copy out of Supabase Cloud, put into the new server, compare.
Keys come only from the environment (root-only files read by actions.sh); nothing secret is printed.

  storage.py backup  LIST.json OUTDIR     download every object in LIST (from storage.objects) → OUTDIR/files,
                                           write OUTDIR/files.json (bucket, name, size, sha256, type, cache)
  storage.py restore MANIFEST FILESDIR    upload into the new Storage (upsert), same bucket and name
  storage.py check   MANIFEST             download each object from the new Storage, compare SHA-256
Environment: SRC_API, SRC_KEY (backup) · DST_API, DST_KEY (restore, check)
"""
import hashlib, json, os, sys, time, urllib.error, urllib.parse, urllib.request


def req(api, key, method, path, data=None, headers=None, timeout=300):
    h = {'Authorization': f'Bearer {key}', 'apikey': key}
    h.update(headers or {})
    r = urllib.request.Request(api.rstrip('/') + path, data=data, method=method, headers=h)
    return urllib.request.urlopen(r, timeout=timeout)


def opath(bucket, name):
    return f'/storage/v1/object/{urllib.parse.quote(bucket)}/{urllib.parse.quote(name)}'


def local_name(o):
    return hashlib.sha256(f"{o['bucket']}/{o['name']}".encode()).hexdigest()


def backup(list_json, out):
    api, key = os.environ['SRC_API'], os.environ['SRC_KEY']
    objs = json.load(open(list_json))
    os.makedirs(f'{out}/files', mode=0o700, exist_ok=True)
    manifest, failed, total = [], 0, 0
    for i, o in enumerate(objs, 1):
        dest = f"{out}/files/{local_name(o)}"
        try:
            sha, n = hashlib.sha256(), 0
            with req(api, key, 'GET', '/storage/v1/object/authenticated' + opath(o['bucket'], o['name'])[len('/storage/v1/object'):]) as r, open(dest, 'wb') as f:
                while chunk := r.read(1 << 20):
                    sha.update(chunk); f.write(chunk); n += len(chunk)
            manifest.append({**o, 'sha256': sha.hexdigest(), 'got': n, 'file': local_name(o)})
            total += n
        except Exception as e:  # keep going, count it
            failed += 1
            print(f"  ✗ {o['bucket']}/{o['name'][:60]}: {type(e).__name__} {getattr(e, 'code', '')}")
        if i % 100 == 0:
            print(f'  … {i}/{len(objs)}')
    json.dump(manifest, open(f'{out}/files.json', 'w'))
    os.chmod(f'{out}/files.json', 0o600)
    mism = sum(1 for m in manifest if m.get('size') is not None and m['size'] != m['got'])
    print(f'Скачано: {len(manifest)} из {len(objs)} файлов, {total / 1048576:.1f} МБ; ошибок: {failed}; размер не совпал: {mism}')
    return 1 if failed or mism else 0


def restore(manifest_path, files):
    api, key = os.environ['DST_API'], os.environ['DST_KEY']
    done = failed = 0
    for o in json.load(open(manifest_path)):
        try:
            with open(f"{files}/{o['file']}", 'rb') as f:
                body = f.read()
            hdr = {'x-upsert': 'true', 'content-type': o.get('type') or 'application/octet-stream'}
            if o.get('cache'):
                hdr['cache-control'] = o['cache']
            for attempt in range(3):
                try:
                    with req(api, key, 'POST', opath(o['bucket'], o['name']), data=body, headers=hdr):
                        break
                except urllib.error.HTTPError as e:
                    if e.code < 500 or attempt == 2:
                        raise
                    time.sleep(2)
            done += 1
        except Exception as e:
            failed += 1
            print(f"  ✗ {o['bucket']}/{o['name'][:60]}: {type(e).__name__} {getattr(e, 'code', '')}")
    print(f'Загружено в новый Storage: {done}, ошибок: {failed}')
    return 1 if failed else 0


def check(manifest_path):
    api, key = os.environ['DST_API'], os.environ['DST_KEY']
    same = diff = missing = 0
    by_bucket = {}
    for o in json.load(open(manifest_path)):
        b = by_bucket.setdefault(o['bucket'], [0, 0])
        try:
            sha = hashlib.sha256()
            with req(api, key, 'GET', '/storage/v1/object/authenticated' + opath(o['bucket'], o['name'])[len('/storage/v1/object'):]) as r:
                while chunk := r.read(1 << 20):
                    sha.update(chunk)
            if sha.hexdigest() == o['sha256']:
                same += 1; b[0] += 1
            else:
                diff += 1; b[1] += 1
                print(f"  ✗ другое содержимое: {o['bucket']}/{o['name'][:60]}")
        except Exception as e:
            missing += 1; b[1] += 1
            print(f"  ✗ нет на новом сервере: {o['bucket']}/{o['name'][:60]} ({getattr(e, 'code', type(e).__name__)})")
    for k, (good, bad) in sorted(by_bucket.items()):
        print(f'  {"✓" if not bad else "✗"} {k}: {good} совпали, {bad} нет')
    print(f'Файлы: совпали по SHA-256 {same}, отличаются {diff}, отсутствуют {missing}')
    return 1 if diff or missing else 0


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'backup':
        sys.exit(backup(sys.argv[2], sys.argv[3]))
    if cmd == 'restore':
        sys.exit(restore(sys.argv[2], sys.argv[3]))
    if cmd == 'check':
        sys.exit(check(sys.argv[2]))
    sys.exit(__doc__)
KLAF_B293AC1C4053
# --- smoke.py (sha256 1593ffa5eb4c7dc4b24143b62ebd8e8e7cc169618dc6c93112d5f65f0f0725bf)
install -m 0755 -o root -g root /dev/null /usr/local/lib/klaf-agent/smoke.py
cat > /usr/local/lib/klaf-agent/smoke.py <<'KLAF_1593FFA5EB4C'
#!/usr/bin/env python3
"""
Klaf: end-to-end checks of the NEW server with two temporary users (created and removed here, never on
Supabase Cloud). Prints only results. Environment: API (http://127.0.0.1:8000), PUB (publishable key),
SERVICE (service role key of the new server).
"""
import asyncio, json, os, re, secrets, sys, urllib.error, urllib.request, uuid

API, PUB, SERVICE = os.environ['API'].rstrip('/'), os.environ['PUB'], os.environ['SERVICE']
fails = 0


def call(method, path, body=None, token=None, key=None, headers=None, raw=False):
    h = {'apikey': key or PUB}
    if body is not None:  # Storage refuses an empty body that says it is JSON
        h['content-type'] = 'application/json'
    if token:
        h['Authorization'] = f'Bearer {token}'
    h.update(headers or {})
    data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
    r = urllib.request.Request(API + path, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(r, timeout=30) as resp:
            out = resp.read()
            return resp.status, (out if raw else (json.loads(out) if out else None))
    except urllib.error.HTTPError as e:
        out = e.read()
        try:
            return e.code, json.loads(out)
        except Exception:
            return e.code, None


def check(ok, what, detail=''):
    global fails
    print(f"  {'✓' if ok else '✗'} {what}{(' — ' + detail) if detail and not ok else ''}")
    if not ok:
        fails += 1


def admin_user(email, password):
    code, j = call('POST', '/auth/v1/admin/users', {'email': email, 'password': password, 'email_confirm': True,
                                                    'user_metadata': {'name': 'smoke'}}, token=SERVICE, key=SERVICE)
    return j['id'] if code in (200, 201) else None


def main():
    tag = secrets.token_hex(4)
    pw = secrets.token_urlsafe(18)
    ea, eb = f'smoke-a-{tag}@example.com', f'smoke-b-{tag}@example.com'
    print('== Вход (временные пользователи только на новом сервере)')
    ua, ub = admin_user(ea, pw), admin_user(eb, pw)
    check(bool(ua and ub), 'созданы 2 временных пользователя')
    if not (ua and ub):
        return
    try:
        code, j = call('POST', '/auth/v1/token?grant_type=password', {'email': ea, 'password': pw})
        check(code == 200 and j.get('access_token'), 'вход по паролю', str(code))
        ta = j.get('access_token') if code == 200 else None
        ra = j.get('refresh_token') if code == 200 else None
        code, j = call('POST', '/auth/v1/token?grant_type=password', {'email': eb, 'password': pw})
        tb = j.get('access_token') if code == 200 else None
        code, j = call('POST', '/auth/v1/token?grant_type=password', {'email': ea, 'password': pw + 'x'})
        check(code == 400, 'неверный пароль не пускает', str(code))
        code, j = call('GET', '/auth/v1/user', token=ta)
        check(code == 200 and j.get('id') == ua, 'токен принимается (/auth/v1/user)', str(code))
        code, j = call('POST', '/auth/v1/token?grant_type=refresh_token', {'refresh_token': ra})
        check(code == 200 and j.get('access_token'), 'обновление входа (refresh token)', str(code))

        print('== База через API (RLS)')
        code, _ = call('GET', '/rest/v1/km_chats?select=id&limit=1', token=ta)
        check(code == 200, 'REST: чтение своих чатов', str(code))
        code, j = call('POST', '/rest/v1/rpc/km_communities_mine', {}, token=ta)
        check(code == 200, 'RPC km_communities_mine', str(code))
        code, j = call('GET', '/rest/v1/km_chats?select=id&limit=1')
        check(code in (200, 401) and (code == 401 or j == []), 'без входа чужие чаты не видны', str(code))

        print('== Файлы (Storage)')
        name = f'_smoke/{tag}.txt'
        body = f'klaf smoke {tag}'.encode()
        code, _ = call('POST', f'/storage/v1/object/km-files/{name}', body, token=SERVICE, key=SERVICE,
                       headers={'content-type': 'text/plain', 'x-upsert': 'true'})
        check(code in (200, 201), 'загрузка файла в приватный km-files', str(code))
        code, got = call('GET', f'/storage/v1/object/authenticated/km-files/{name}', token=SERVICE, key=SERVICE, raw=True)
        check(code == 200 and got == body, 'файл читается тем, кому можно (ключ сервера)', str(code))
        code, _ = call('GET', f'/storage/v1/object/public/km-files/{name}', raw=True)
        check(code in (400, 403, 404), 'приватный файл не открывается по публичной ссылке', str(code))
        code, _ = call('GET', f'/storage/v1/object/authenticated/km-files/{name}', token=tb, raw=True)
        check(code in (400, 403, 404), 'чужой пользователь не читает чужой файл', str(code))
        code, _ = call('DELETE', f'/storage/v1/object/km-files/{name}', token=SERVICE, key=SERVICE, raw=True)
        check(code in (200, 204), 'пробный файл удалён', str(code))
        # files left by earlier runs (their delete was refused before the header fix): only _smoke/<8 hex>.txt
        def leftovers():
            c, lst = call('POST', '/storage/v1/object/list/km-files', {'prefix': '_smoke/', 'limit': 1000, 'offset': 0},
                          token=SERVICE, key=SERVICE)
            names = [o.get('name', '') for o in (lst if isinstance(lst, list) else []) if isinstance(o, dict) and o.get('id')]
            return c, [f'_smoke/{n}' for n in names if re.fullmatch(r'[0-9a-f]{8}\.txt', n)]
        code, left = leftovers()
        if code == 200 and left:
            code, _ = call('DELETE', '/storage/v1/object/km-files', {'prefixes': left}, token=SERVICE, key=SERVICE)
            check(code == 200, f'пробные файлы прошлых запусков убраны ({len(left)})', str(code))
        code, left = leftovers()
        check(code == 200 and not left, 'пробных файлов в km-files не осталось', f'{code}, {len(left)}')
        code, _ = call('GET', '/storage/v1/object/public/km-pics/_nothing_here.png', raw=True)
        check(code in (400, 404), 'публичный бакет km-pics отвечает', str(code))

        print('== Живые сообщения (Realtime)')
        rt = asyncio.run(realtime(ta, tag))
        check(rt[0], 'подключение и рассылка в канале')
        check(rt[1], 'закрытый канал чужого чата не пускает (права Realtime работают)')

        print('== Функции')
        for fn in ('km-turn', 'km-r2', 'km-unfurl', 'km-aibot', 'km-janitor', 'km-pay-checkout', 'km-pay-webhook', 'hackerai'):
            code, _ = call('OPTIONS', f'/functions/v1/{fn}', headers={'origin': 'https://klaf.site'}, raw=True)
            check(code != 404 and code < 500, f'{fn}: развёрнута и отвечает', str(code))
        code, _ = call('POST', '/functions/v1/km-turn', {}, raw=True)
        check(code == 401, 'km-turn без входа: 401 (проверка входа как в облаке)', str(code))
    finally:
        for u in (ua, ub):
            call('DELETE', f'/auth/v1/admin/users/{u}', token=SERVICE, key=SERVICE)
        print('  временные пользователи удалены')


async def realtime(token, tag):
    import websockets
    url = API.replace('http', 'ws', 1) + f'/realtime/v1/websocket?apikey={PUB}&vsn=1.0.0'
    ok_broadcast = ok_denied = False
    try:
        async with websockets.connect(url, open_timeout=15) as ws:
            async def send(topic, event, payload, ref):
                await ws.send(json.dumps({'topic': topic, 'event': event, 'payload': payload, 'ref': ref}))

            async def wait(pred, sec=10):
                end = asyncio.get_event_loop().time() + sec
                while asyncio.get_event_loop().time() < end:
                    try:
                        m = json.loads(await asyncio.wait_for(ws.recv(), timeout=end - asyncio.get_event_loop().time()))
                    except asyncio.TimeoutError:
                        return None
                    if pred(m):
                        return m
                return None
            topic = f'realtime:smoke-{tag}'
            await send(topic, 'phx_join', {'config': {'broadcast': {'self': True}, 'private': False}, 'access_token': token}, '1')
            r = await wait(lambda m: m.get('ref') == '1')
            if r and r['payload'].get('status') == 'ok':
                await send(topic, 'broadcast', {'type': 'broadcast', 'event': 'ping', 'payload': {'x': tag}}, '2')
                got = await wait(lambda m: m.get('event') == 'broadcast' and m['payload'].get('payload', {}).get('x') == tag)
                ok_broadcast = got is not None
            other = f'realtime:kmchat:{uuid.uuid4()}'
            await send(other, 'phx_join', {'config': {'private': True}, 'access_token': token}, '3')
            r = await wait(lambda m: m.get('ref') == '3' or (m.get('topic') == other and m.get('event') in ('phx_error', 'system')))
            ok_denied = r is not None and (r['payload'].get('status') == 'error' or r.get('event') == 'phx_error'
                                           or 'Unauthorized' in json.dumps(r['payload']))
    except Exception as e:
        print(f'  (realtime: {type(e).__name__})')
    return ok_broadcast, ok_denied


if __name__ == '__main__':
    main()
    print(f'Итог: {"всё прошло" if not fails else f"не прошло проверок: {fails}"}')
    sys.exit(1 if fails else 0)
KLAF_1593FFA5EB4C
# --- mailtest.py (sha256 e940edff03a92704e0d5509d5879dee9097f5d25d6850f09f1c7c9cbdcdd5bbd)
install -m 0755 -o root -g root /dev/null /usr/local/lib/klaf-agent/mailtest.py
cat > /usr/local/lib/klaf-agent/mailtest.py <<'KLAF_E940EDFF03A9'
#!/usr/bin/env python3
"""
Klaf: checks of the Klaf Mail API on this server (run by the agent, `mail-test`). Letters go only to Resend's test
addresses (delivered@resend.dev, they are accepted and dropped), so no real person gets anything. About a dozen
letters of the free daily quota are used. Prints only results; keys and codes are never printed.
Environment: API (http://127.0.0.1:8000), PUB (publishable key), SERVICE (secret key), and /etc/klaf/mail.env.
"""
import base64, hashlib, hmac, json, os, sys, time, urllib.error, urllib.request, uuid

API = os.environ['API'].rstrip('/')
PUB, SERVICE = os.environ['PUB'], os.environ['SERVICE']
M = dict(l.rstrip('\n').split('=', 1) for l in open('/etc/klaf/mail.env') if '=' in l)
TOKEN, HOOK = M['KLAF_MAIL_TOKEN'], M['KLAF_MAIL_HOOK_SECRET']
FN = f'{API}/functions/v1/klaf-mail'
RUN = uuid.uuid4().hex[:8]
fails = 0


def check(ok, what, detail=''):
    global fails
    print(f"  {'✓' if ok else '✗'} {what}" + (f' ({detail})' if detail and not ok else ''))
    if not ok:
        fails += 1


def call(method, url, body=None, headers=None, raw=False):
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    h = {'Content-Type': 'application/json', **(headers or {})}
    r = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(r, timeout=40) as resp:
            b = resp.read()
            return resp.status, (b if raw else json.loads(b or b'null')), resp.headers
    except urllib.error.HTTPError as e:
        b = e.read()
        try:
            return e.code, (b if raw else json.loads(b or b'null')), e.headers
        except Exception:
            return e.code, b.decode(errors='replace')[:200], e.headers


def sign(body: bytes, ts=None):
    wid, ts = f'msg_{uuid.uuid4().hex}', int(ts or time.time())
    key = base64.b64decode(HOOK.split('whsec_', 1)[1])
    sig = base64.b64encode(hmac.new(key, f'{wid}.{ts}.'.encode() + body, hashlib.sha256).digest()).decode()
    return {'webhook-id': wid, 'webhook-timestamp': str(ts), 'webhook-signature': f'v1,{sig}'}


def hook(action, user, data=None, ts=None):
    body = json.dumps({'user': user, 'email_data': {'email_action_type': action, 'redirect_to': 'https://klaf.site/',
                                                     'site_url': 'https://api.klaf.site/auth/v1', **(data or {})}}).encode()
    return call('POST', f'{FN}/hook', body, sign(body, ts))


def addr(tag):
    return f'delivered+klaf-{RUN}-{tag}@resend.dev'


tok = {'Authorization': f'Bearer {TOKEN}'}
print('== Mail API: защита')
c, b, h = call('GET', f'{FN}/logo.png', raw=True)
check(c == 200 and h.get('content-type', '').startswith('image/png') and b[:4] == b'\x89PNG', 'логотип для писем отдаётся', str(c))
c, _, _ = call('POST', f'{FN}/send', {'template': 'notice', 'to': addr('x'), 'data': {'title': 't', 'text': 't'}}, {'Authorization': 'Bearer wrong'})
check(c == 403, 'без ключа приложение не может слать письма', str(c))
body = b'{"user":{},"email_data":{"email_action_type":"signup"}}'
c, _, _ = call('POST', f'{FN}/hook', body, {'webhook-id': 'msg_x', 'webhook-timestamp': str(int(time.time())), 'webhook-signature': 'v1,AAAA'})
check(c == 401, 'хук с чужой подписью отклонён', str(c))
c, _, _ = hook('signup', {'id': str(uuid.uuid4()), 'email': addr('old')}, {'token': '123456', 'token_hash': 'h'}, ts=time.time() - 900)
check(c == 401, 'хук со старой подписью (15 мин) отклонён', str(c))
c, _, _ = call('POST', f'{FN}/send', {'template': 'notice', 'to': 'not-an-address', 'data': {'title': 't', 'text': 't'}}, tok)
check(c == 400, 'неверный адрес отклонён', str(c))
c, _, _ = call('POST', f'{FN}/send', {'template': 'news', 'to': addr('news'), 'data': {'title': 't', 'text': 't'}}, tok)
check(c == 400, 'новость без ссылки отписки отклонена', str(c))
c, _, _ = call('POST', f'{FN}/send', {'template': 'raw-html', 'to': addr('x'), 'data': {}}, tok)
check(c == 400, 'неизвестный шаблон отклонён', str(c))

print('== Mail API: письма (на тестовые адреса Resend)')
c, j, _ = call('POST', f'{FN}/send', {'template': 'notice', 'to': addr('notice'), 'lang': 'ru',
                                       'data': {'title': 'Проверка Klaf Mail', 'text': 'Тестовое письмо.\n\n<script>не выполнится</script>',
                                                'link': 'https://evil.example/', 'button': 'Открыть'}}, tok)
check(c == 200 and j.get('ok') and j.get('id'), 'уведомление (noreply@) принято Resend', f'{c} {j}')
c, j, _ = call('POST', f'{FN}/send', {'template': 'receipt', 'to': addr('receipt'), 'lang': 'en',
                                       'data': {'item': 'Klaf Plus', 'amount': '$0.00', 'date': '2026-12-07', 'id': 'TEST-1'}}, tok)
check(c == 200 and j.get('ok'), 'чек (billing@) принят Resend', f'{c} {j}')
c, j, _ = call('POST', f'{FN}/code/send', {'purpose': 'test', 'to': addr('code'), 'lang': 'he'}, tok)
check(c == 200 and j.get('ok') and j.get('id'), 'одноразовый код отправлен (иврит, справа налево)', f'{c} {j}')
cid = j.get('id') if isinstance(j, dict) else None
if cid:
    res = [call('POST', f'{FN}/code/verify', {'id': cid, 'code': '000000' if i % 2 else '999999'}, tok)[1].get('reason') for i in range(6)]
    check(res[0] in ('wrong',) and res[4] == 'locked' and res[5] == 'locked', 'неверный код: 5 попыток, потом код заблокирован', ','.join(map(str, res)))
c, j, _ = call('POST', f'{FN}/code/verify', {'id': str(uuid.uuid4()), 'code': '123456'}, tok)
check(j.get('ok') is False and j.get('reason') == 'missing', 'чужой номер кода не проходит', str(j))

uid = str(uuid.uuid4())
c, _, _ = hook('signup', {'id': uid, 'email': addr('signup'), 'user_metadata': {'name': 'Тест', 'lang': 'ru'}}, {'token': '123456', 'token_hash': 'pkce_test'})
check(c == 200, 'хук: подтверждение регистрации (auth@, русский)', str(c))
c, _, _ = hook('recovery', {'id': uid, 'email': addr('recovery'), 'user_metadata': {'lang': 'ar'}}, {'token': '654321', 'token_hash': 'h2'})
check(c == 200, 'хук: сброс пароля (security@, арабский)', str(c))
c, _, _ = hook('email_change', {'id': uid, 'email': addr('cur'), 'new_email': addr('new')},
               {'token': '111111', 'token_hash': 'hn', 'token_new': '222222', 'token_hash_new': 'hc'})
check(c == 200, 'хук: смена почты — два письма (старый и новый адрес)', str(c))
c, _, _ = hook('password_changed_notification', {'id': uid, 'email': addr('pw')})
check(c == 200, 'хук: уведомление «пароль изменён» (security@)', str(c))
c, _, _ = hook('some_future_notification', {'id': uid, 'email': addr('future')})
check(c == 200, 'хук: неизвестный тип не ломает вход (письма нет)', str(c))

print('== Mail API: лимиты')
to = addr('limit')
codes = [call('POST', f'{FN}/send', {'template': 'notice', 'to': to, 'data': {'title': 'Limit', 'text': str(i)}}, tok)[0] for i in range(6)]
check(codes[:5] == [200] * 5 and codes[5] == 429, 'шестое письмо одному адресу за час отклонено (429)', ','.join(map(str, codes)))
c, j, _ = call('GET', f'{FN}/usage', None, tok)
check(c == 200 and isinstance(j, dict) and j.get('day_limit') == 100 and j.get('month_limit') == 3000,
      f"учёт квоты Resend: сегодня {j.get('day') if isinstance(j, dict) else '?'} из 100, за месяц {j.get('month') if isinstance(j, dict) else '?'} из 3000", str(j)[:160])

print('== Вход Klaf ID → письмо (настоящий путь через сервер входа)')
adm = {'apikey': SERVICE, 'Authorization': f'Bearer {SERVICE}'}
c, u, _ = call('POST', f'{API}/auth/v1/admin/users', {'email': addr('gotrue'), 'password': uuid.uuid4().hex + 'Aa1!', 'email_confirm': True,
                                                       'user_metadata': {'lang': 'en'}}, adm)
if c in (200, 201) and isinstance(u, dict) and u.get('id'):
    try:
        c, j, _ = call('POST', f'{API}/auth/v1/recover', {'email': addr('gotrue')}, {'apikey': PUB})
        check(c == 200, 'сброс пароля: сервер входа вызвал Klaf Mail API и письмо ушло', f'{c} {str(j)[:160]}')
    finally:
        call('DELETE', f"{API}/auth/v1/admin/users/{u['id']}", None, adm)
        print('  временный пользователь удалён')
else:
    check(False, 'временный пользователь для проверки входа', f'{c} {str(u)[:120]}')

print(f'\n— проверок с ошибкой: {fails}')
sys.exit(1 if fails else 0)
KLAF_E940EDFF03A9
# --- census.sql (sha256 6245f30ea5f276010e8a0d0fe5318f327d3f2c21bfa7601126caf34bd63bf931)
install -m 0644 -o root -g root /dev/null /usr/local/lib/klaf-agent/census.sql
cat > /usr/local/lib/klaf-agent/census.sql <<'KLAF_6245F30EA5F2'
-- Klaf: a fingerprint of the database, the same on Supabase Cloud and on the new server, for comparing them.
-- Output: kind <tab> name <tab> value. Only counts and md5 sums: no user data, no secrets leave the database.
-- Rows are hashed one by one and the hashes sorted, so the physical order of rows does not matter.
set timezone = 'UTC';
set datestyle = 'ISO, YMD';
set extra_float_digits = 1;
set intervalstyle = 'postgres';
set bytea_output = 'hex';
-- the same search_path on both sides: otherwise auth.uid() in a policy prints as uid() where auth is on the path
set search_path to "$user", public, extensions;

create temp table _census(kind text, name text, value text);

do $$
declare r record; n bigint; h text;
begin
  for r in
    select c.oid, n.nspname s, c.relname t
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where c.relkind in ('r', 'p') and not c.relispartition
      and n.nspname in ('public', 'auth', 'storage', 'supabase_migrations')
      and not (n.nspname = 'auth' and c.relname in ('audit_log_entries', 'flow_state', 'schema_migrations'))
      and not (n.nspname = 'storage' and c.relname in ('migrations', 's3_multipart_uploads', 's3_multipart_uploads_parts'))
    order by 1
  loop
    if r.s = 'storage' and r.t = 'objects' then
      -- re-uploaded files get a new id, version, eTag and upload time: compare what the user sees (contents: by SHA-256 in files)
      select count(*), coalesce(md5(string_agg(md5(x::text), '' order by md5(x::text))), '-') into n, h
        from (select bucket_id, name, owner_id, created_at, metadata->>'size' sz, metadata->>'mimetype' mt from storage.objects) x;
    else
      execute format('select count(*), coalesce(md5(string_agg(md5(x::text), '''' order by md5(x::text))), ''-'') from %I.%I x', r.s, r.t)
        into n, h;
    end if;
    insert into _census values ('rows', r.s || '.' || r.t, n || ' ' || left(h, 12));
  end loop;
end $$;

insert into _census
select 'users', 'count', count(*)::text from auth.users
union all select 'users', 'ids', left(md5(string_agg(id::text, ',' order by id)), 12) from auth.users
union all select 'users', 'password hashes', left(md5(string_agg(id::text || coalesce(encrypted_password, ''), ',' order by id)), 12) from auth.users
union all select 'users', 'emails', left(md5(string_agg(id::text || coalesce(lower(email), ''), ',' order by id)), 12) from auth.users
union all select 'users', 'mfa factors', count(*)::text || ' ' || left(coalesce(md5(string_agg(id::text || coalesce(secret, ''), ',' order by id)), '-'), 12) from auth.mfa_factors
union all select 'users', 'sessions', count(*)::text from auth.sessions
union all select 'users', 'identities', count(*)::text || ' ' || coalesce(string_agg(distinct provider, ','), '-') from auth.identities
union all select 'storage', 'bucket ' || id, public::text || ' ' || coalesce(file_size_limit::text, '-') || ' ' || coalesce(array_to_string(allowed_mime_types, ','), '-') from storage.buckets
union all select 'storage', 'files ' || bucket_id, count(*)::text || ' ' || sum(coalesce((metadata->>'size')::bigint, 0))::text from storage.objects group by bucket_id
union all select 'policies', schemaname, count(*)::text || ' ' || left(md5(string_agg(tablename || policyname || cmd || coalesce(qual, '') || coalesce(with_check, '') || array_to_string(roles, ','), ';' order by tablename, policyname)), 12)
  from pg_policies where schemaname in ('public', 'storage', 'realtime') group by schemaname
union all select 'triggers', n.nspname || '.' || c.relname || '.' || t.tgname, left(md5(pg_get_triggerdef(t.oid)), 12)
  from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
  where not t.tgisinternal and (n.nspname = 'public' or (n.nspname = 'auth' and c.relname = 'users' and t.tgname not like 'pgrst%'))
union all select 'functions', 'public', count(*)::text || ' ' || left(md5(string_agg(p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' || md5(regexp_replace(p.prosrc, 'https://[a-z]{20}\.supabase\.co|http://api-gw:8000', 'API', 'g')), ';' order by p.proname, pg_get_function_identity_arguments(p.oid))), 12)
  from pg_proc p join pg_namespace s on s.oid = p.pronamespace where s.nspname = 'public'
union all select 'cron', jobname, schedule || ' ' || left(md5(regexp_replace(command, 'https://[a-z]{20}\.supabase\.co|http://api-gw:8000', 'API', 'g')), 12) from cron.job
union all select 'cron-active', jobname, case when active then 'включена' else 'выключена' end from cron.job
union all select 'vault', name, 'есть' from vault.secrets
union all select 'realtime', 'publication', string_agg(schemaname || '.' || tablename, ',' order by tablename) from pg_publication_tables where pubname = 'supabase_realtime'
union all select 'extensions', extname, extversion from pg_extension where extname not in ('plpgsql')
union all select 'size', 'database', pg_size_pretty(pg_database_size(current_database()));

-- access rights of anon / authenticated / service_role / PUBLIC (the restore must leave them exactly as in the cloud)
insert into _census
select 'acl', s || ' ' || k, count(*)::text || ' ' || left(md5(string_agg(line, '|' order by line collate "C")), 12) from (
  select n.nspname s, case when c.relkind = 'S' then 'sequences' else 'tables' end k,
    c.relname || '=' || coalesce((select string_agg(case when a.grantee = 0 then 'public' else pg_get_userbyid(a.grantee) end || ':' || a.privilege_type || case when a.is_grantable then '*' else '' end, ','
        order by case when a.grantee = 0 then 'public' else pg_get_userbyid(a.grantee) end collate "C", a.privilege_type collate "C")
      from aclexplode(coalesce(c.relacl, acldefault(case when c.relkind = 'S' then 's' else 'r' end::"char", c.relowner))) a
      where a.grantee = 0 or pg_get_userbyid(a.grantee) in ('anon', 'authenticated', 'service_role')), '') line
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('public', 'klaf_mail') and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S')
  union all
  select n.nspname, 'columns', c.relname || '.' || t.attname || '=' || (select string_agg(case when a.grantee = 0 then 'public' else pg_get_userbyid(a.grantee) end || ':' || a.privilege_type, ','
        order by case when a.grantee = 0 then 'public' else pg_get_userbyid(a.grantee) end collate "C", a.privilege_type collate "C") from aclexplode(t.attacl) a)
  from pg_attribute t join pg_class c on c.oid = t.attrelid join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('public', 'klaf_mail') and t.attacl is not null and t.attnum > 0 and not t.attisdropped
  union all
  select n.nspname, 'functions', p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')=' || concat_ws(',',
      case when has_function_privilege('anon', p.oid, 'execute') then 'anon' end,
      case when has_function_privilege('authenticated', p.oid, 'execute') then 'authenticated' end,
      case when has_function_privilege('service_role', p.oid, 'execute') then 'service_role' end)
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'klaf_mail')
) x group by s, k;

select kind, name, value from _census order by kind, name;
KLAF_6245F30EA5F2
# --- acl.sql (sha256 d8b1952ff7612b3910cae5aec98d08101d8ef74b196f2c1a1a1f9130e2e04ec1)
install -m 0644 -o root -g root /dev/null /usr/local/lib/klaf-agent/acl.sql
cat > /usr/local/lib/klaf-agent/acl.sql <<'KLAF_D8B1952FF761'
-- Klaf: the cloud's access rights for anon / authenticated / service_role / PUBLIC, as statements that set them exactly.
-- Why: the restore creates every object while the new database's default privileges are in force, so without this
-- anon and authenticated get rights the cloud had taken away (service-only functions, column-level grants).
-- Only objects owned by postgres, outside extensions, in the app's schemas. Output: one statement per line.
with obj as (
  select c.oid, n.nspname s, c.relname nm, c.relkind k, coalesce(c.relacl, acldefault(case when c.relkind = 'S' then 's' else 'r' end::"char", c.relowner)) acl,
         case when c.relkind = 'S' then 'sequence' else 'table' end what,
         format('%I.%I', n.nspname, c.relname) ident
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('public', 'klaf_mail') and c.relkind in ('r', 'p', 'v', 'm', 'f', 'S') and c.relowner = 'postgres'::regrole
    and not exists (select 1 from pg_depend d where d.classid = 'pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
), fn as (
  select p.oid, coalesce(p.proacl, acldefault('f', p.proowner)) acl,
         format('%I.%I(%s)', n.nspname, p.proname, pg_get_function_identity_arguments(p.oid)) ident
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('public', 'klaf_mail') and p.proowner = 'postgres'::regrole
    and not exists (select 1 from pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
), who as (select 0::oid id, 'public' nm union all select oid, quote_ident(rolname) from pg_roles where rolname in ('anon', 'authenticated', 'service_role'))
select line from (
  select 1 o, ident, format('revoke all on %s %s from anon, authenticated, service_role, public;', what, ident) line from obj
  union all
  select 2, o.ident, format('grant %s on %s %s to %s%s;', a.privilege_type, o.what, o.ident, w.nm, case when a.is_grantable then ' with grant option' else '' end)
    from obj o, aclexplode(o.acl) a join who w on w.id = a.grantee
  union all
  select 3, o.ident || '.' || t.attname, format('grant %s (%I) on table %s to %s%s;', a.privilege_type, t.attname, o.ident, w.nm, case when a.is_grantable then ' with grant option' else '' end)
    from obj o join pg_attribute t on t.attrelid = o.oid and t.attnum > 0 and not t.attisdropped and t.attacl is not null, aclexplode(t.attacl) a join who w on w.id = a.grantee
  union all
  select 4, ident, format('revoke all on routine %s from anon, authenticated, service_role, public;', ident) from fn
  union all
  select 5, f.ident, format('grant %s on routine %s to %s%s;', a.privilege_type, f.ident, w.nm, case when a.is_grantable then ' with grant option' else '' end)
    from fn f, aclexplode(f.acl) a join who w on w.id = a.grantee
) x order by o, ident collate "C", line collate "C";
KLAF_D8B1952FF761
# --- klaf-submit (sha256 2588efb478cf3a1c1dd51dad38879f6524737314964b2010b8997613037a9f7c)
install -m 0755 -o root -g root /dev/null /usr/local/bin/klaf-submit
cat > /usr/local/bin/klaf-submit <<'KLAF_2588EFB478CF'
#!/bin/bash
# klaf-submit: the runner's (user klafci) only way to ask the server for something.
# Packs the repository's server/ folder, puts the request into klaf-agent's inbox and prints the agent's log
# until the agent writes the exit code. The runner itself never gets root, Docker or secrets.
#   klaf-submit <action> [arg] [confirm]      (called by .github/workflows/deploy.yml)
set -euo pipefail
ACTION="${1:-}"; ARG="${2:-}"; CONFIRM="${3:-}"
INBOX=/var/lib/klaf-agent/inbox; OUTBOX=/var/lib/klaf-agent/outbox
[[ "$ACTION" =~ ^[a-z0-9-]{1,40}$ ]] || { echo "неверное действие"; exit 2; }
[[ "$ARG" =~ ^[a-z0-9_.-]{0,40}$ ]] || { echo "неверный аргумент"; exit 2; }
[[ "$CONFIRM" =~ ^[A-Z0-9-]{0,20}$ ]] || { echo "неверное подтверждение"; exit 2; }
: "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}" "${GITHUB_SHA:?}" "${GITHUB_REF:?}" "${GITHUB_WORKSPACE:?}"
ID="${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
cd "$GITHUB_WORKSPACE"
[ -d server ] || { echo "в репозитории нет папки server/"; exit 2; }

umask 027
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2026-01-01' -czf "$tmp/b.tgz" server
SUM="$(sha256sum "$tmp/b.tgz" | cut -d' ' -f1)"
cp "$tmp/b.tgz" "$INBOX/$ID.tgz"
python3 - "$tmp/r.json" <<PY
import json, os, sys
json.dump({'id': '$ID', 'action': '$ACTION', 'arg': '$ARG', 'confirm': '$CONFIRM', 'sha': os.environ['GITHUB_SHA'],
           'ref': os.environ['GITHUB_REF'], 'actor': os.environ.get('GITHUB_ACTOR', ''), 'bundle_sha256': '$SUM'},
          open(sys.argv[1], 'w'))
PY
cp "$tmp/r.json" "$INBOX/$ID.req.part" && mv "$INBOX/$ID.req.part" "$INBOX/$ID.req"
echo "Запрос $ID передан агенту (пакет sha256 ${SUM:0:16}…). Жду ответа."

# follow the log; give up after 4 hours
shown=0; start=$(date +%s)
while :; do
  if [ -f "$OUTBOX/$ID.log" ]; then
    total=$(wc -l < "$OUTBOX/$ID.log")
    if [ "$total" -gt "$shown" ]; then tail -n +"$((shown + 1))" "$OUTBOX/$ID.log" | head -n "$((total - shown))"; shown=$total; fi
  fi
  if [ -f "$OUTBOX/$ID.rc" ]; then
    sleep 1
    [ -f "$OUTBOX/$ID.log" ] && tail -n +"$((shown + 1))" "$OUTBOX/$ID.log"
    exit "$(tr -dc '0-9' < "$OUTBOX/$ID.rc")"
  fi
  [ $(( $(date +%s) - start )) -lt 14400 ] || { echo "агент не ответил за 4 часа"; exit 124; }
  sleep 2
done
KLAF_2588EFB478CF
# --- klaf-secret (sha256 18b442c5402b417dd10084bd0ea94bd9fd958fc2859b4e26df5a97b239340a45)
install -m 0700 -o root -g root /dev/null /usr/local/sbin/klaf-secret
cat > /usr/local/sbin/klaf-secret <<'KLAF_18B442C5402B'
#!/bin/bash
# klaf-secret: for the owner, in the Hetzner console (root). Keeps a secret in /etc/klaf/owner.env (root-only, 600).
# The value is typed hidden; it never appears on the screen, in shell history, in GitHub or in the agent's logs.
#   klaf-secret set NAME     (for example: klaf-secret set RESEND_API_KEY)
#   klaf-secret list         (names only)
#   klaf-secret forget NAME
set -euo pipefail
F=/etc/klaf/owner.env
[ "$(id -u)" = 0 ] || { echo "Только root."; exit 1; }
install -d -m 0700 /etc/klaf
[ -f "$F" ] || install -m 0600 /dev/null "$F"
NAMES='SMTP_PASS SMTP_USER SMTP_HOST GOOGLE_SECRET S3_ACCESS_KEY S3_SECRET_KEY CLOUD_DB_PASSWORD HACKERAI_KEY RESEND_API_KEY AIBOT_GOOGLE_KEY NANOGPT_KEY PIXABAY_KEY TAVILY_KEY KLIPY_KEY OPENVERSE_CLIENT_ID OPENVERSE_CLIENT_SECRET'
case "${1:-}" in
  set)
    n="${2:-}"
    [[ " $NAMES " == *" $n "* ]] || { echo "Имя одно из: $NAMES"; exit 1; }
    v=""; while [ -z "$v" ]; do read -r -s -p "$n (ввод скрыт): " v; echo; done
    v="$(printf '%s' "$v" | tr -d '\r\n')"
    grep -v "^$n=" "$F" > "$F.new" || true
    printf '%s=%s\n' "$n" "$v" >> "$F.new"; v=""
    chmod 600 "$F.new"; mv "$F.new" "$F"
    echo "Сохранено: $n (длина скрыта)." ;;
  list) cut -d= -f1 "$F" | sed 's/^/  /' ;;
  forget)
    n="${2:-}"; grep -v "^$n=" "$F" > "$F.new" || true; chmod 600 "$F.new"; mv "$F.new" "$F"; echo "Удалено: $n" ;;
  *) sed -n '2,6p' "$0" ;;
esac
KLAF_18B442C5402B
# --- klaf-agent.service (sha256 8cdabc6971bd76a82b430fa6963dccc361a9f849443b7bc15a561538158a02b4)
install -m 0644 -o root -g root /dev/null /etc/systemd/system/klaf-agent.service
cat > /etc/systemd/system/klaf-agent.service <<'KLAF_8CDABC6971BD'
[Unit]
Description=Klaf agent (root): runs only its own checked actions for requests from klaf-ops
After=docker.service network-online.target
Wants=docker.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /usr/local/lib/klaf-agent/agent.py run
TimeoutStartSec=5h
Nice=5
KLAF_8CDABC6971BD
# --- klaf-agent.path (sha256 ed4d7f94a7ffb0feb33610e5b0ff0409734c286538e5c322ad4b532cd53f02f8)
install -m 0644 -o root -g root /dev/null /etc/systemd/system/klaf-agent.path
cat > /etc/systemd/system/klaf-agent.path <<'KLAF_ED4D7F94A7FF'
[Unit]
Description=Klaf agent: a request from the runner is waiting

[Path]
PathExistsGlob=/var/lib/klaf-agent/inbox/*.req
Unit=klaf-agent.service

[Install]
WantedBy=multi-user.target
KLAF_ED4D7F94A7FF
# --- klaf-runner.service (sha256 50c1f0c13acccbba15e801390cdaf072ed15e99c336184cafbd3f094065b920a)
install -m 0644 -o root -g root /dev/null /etc/systemd/system/klaf-runner.service
cat > /etc/systemd/system/klaf-runner.service <<'KLAF_50C1F0C13ACC'
[Unit]
Description=Klaf: GitHub runner for Adam1289/klaf-ops (user klafci: no sudo, no Docker, no secrets)
After=network-online.target
Wants=network-online.target

[Service]
User=klafci
Group=klafci
WorkingDirectory=/home/klafci/runner
ExecStart=/home/klafci/runner/run.sh
Restart=always
RestartSec=10
# mixed: a restart must not leave the old listener running with a /tmp that no longer exists
KillMode=mixed
TimeoutStopSec=5min
UMask=0027
# the runner may write only its own folder and the agent's inbox; everything of Klaf is out of its sight
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
ReadWritePaths=/home/klafci /var/lib/klaf-agent/inbox
ReadOnlyPaths=/var/lib/klaf-agent/outbox
InaccessiblePaths=-/etc/klaf -/opt/klaf -/var/lib/klaf -/root -/var/lib/docker -/var/lib/klaf-agent/work -/run/docker.sock -/var/run/docker.sock -/run/containerd
PrivateTmp=yes
PrivateDevices=yes
ProtectProc=invisible
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallArchitectures=native

[Install]
WantedBy=multi-user.target
KLAF_50C1F0C13ACC
systemctl daemon-reload
systemctl enable --now klaf-agent.path >/dev/null 2>&1
echo "  действия: status, stack-check, stack-install, stack-up, stack-stop, stack-logs, cloud-token, cloud-fetch,"
echo "            backup-cloud, restore-test, files-restore, verify, smoke, backup-new-test,
            mail-test, go-live, go-back"

say "6/7 GitHub runner (только для $REPO_URL)"
R=/home/klafci/runner
if [ -f "$R/.runner" ]; then
  echo "  уже зарегистрирован — пропускаю (новая регистрация: удали $R/.runner вручную)"
else
  install -d -m 0750 -o klafci -g klafci "$R"
  rel="$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)"
  V="$(printf '%s' "$rel" | jq -r .tag_name | sed 's/^v//')"
  [[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "не удалось узнать версию runner'а"
  F="actions-runner-linux-x64-$V.tar.gz"
  want="$(printf '%s' "$rel" | jq -r --arg f "$F" '.assets[] | select(.name == $f) | .digest // empty' | sed 's/^sha256://')"
  [ -n "$want" ] || want="$(printf '%s' "$rel" | jq -r .body | tr -d '\r' | sed -n 's/.*<!-- BEGIN SHA linux-x64 -->\([0-9a-f]\{64\}\)<!-- END SHA linux-x64 -->.*/\1/p' | head -n1)"
  [[ "$want" =~ ^[0-9a-f]{64}$ ]] || die "нет контрольной суммы runner'а в выпуске GitHub"
  curl -fsSL -o "/tmp/$F" "https://github.com/actions/runner/releases/download/v$V/$F"
  echo "$want  /tmp/$F" | sha256sum -c --quiet || die "SHA-256 runner'а не совпала — ничего не установлено"
  tar xzf "/tmp/$F" -C "$R" && rm -f "/tmp/$F" && chown -R klafci:klafci "$R"
  "$R/bin/installdependencies.sh" >/dev/null 2>&1 || true
  echo "  runner $V скачан, SHA-256 совпала"
  echo
  echo "  Токен регистрации: GitHub → klaf-ops → Settings → Actions → Runners → New self-hosted runner,"
  echo "  строка ./config.sh … --token XXXX. Скопируй только сам токен. Он действует 1 час и годится только для регистрации."
  TOKEN=""
  while [ -z "$TOKEN" ]; do read -r -s -p "  Токен (ввод скрыт): " TOKEN; echo; done
  TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
  [[ "$TOKEN" =~ ^[A-Z0-9]{20,40}$ ]] || die "это не похоже на токен регистрации (ожидаются латинские заглавные буквы и цифры)"
  ( cd "$R" && RUNNER_TOKEN="$TOKEN" su -s /bin/bash klafci -c \
      './config.sh --unattended --replace --url '"$REPO_URL"' --token "$RUNNER_TOKEN" --name klaf-core-01 --labels klaf-core-01 --work _work' ) \
    >/tmp/klaf-runner-config.log 2>&1 || { TOKEN=""; tail -n 5 /tmp/klaf-runner-config.log; die "регистрация не прошла (токен истёк или неверный?)"; }
  TOKEN=""; rm -f /tmp/klaf-runner-config.log
  echo "  зарегистрирован как klaf-core-01"
fi
systemctl daemon-reload
systemctl enable --now klaf-runner.service >/dev/null 2>&1
systemctl restart klaf-runner.service

say "7/7 Проверка"
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; FAILED=1; }
FAILED=0
sudo -l -U klafci 2>/dev/null | grep -q 'may run' && bad "у klafci есть sudo" || ok "у klafci нет sudo"
id -nG klafci | grep -qw docker && bad "klafci в группе docker" || ok "klafci не в группе docker"
su -s /bin/bash klafci -c 'test -r /etc/klaf/owner.env || test -r /opt/klaf/supabase/.env || ls /root' >/dev/null 2>&1 && bad "klafci видит секреты" || ok "klafci не видит /etc/klaf, /opt/klaf, /root"
su -s /bin/bash klafci -c 'test -w /var/run/docker.sock' && bad "klafci может писать в сокет Docker" || ok "сокет Docker klafci недоступен"
systemctl is-active --quiet klaf-agent.path && ok "klaf-agent ждёт запросов" || bad "klaf-agent.path не запущен"
sleep 3; systemctl is-active --quiet klaf-runner.service && ok "runner работает" || bad "runner не запустился (journalctl -u klaf-runner)"
ufw status | grep -qE '^22(/tcp)?\s+ALLOW' && bad "ufw пускает SSH" || ok "ufw: снаружи только 80 и 443 (и UDP 3478, 49160–49200 для звонков)"
ufw status | grep -qE '^3478/udp\s+ALLOW' && ok "ufw: звонки (UDP 3478) открыты" || bad "ufw: нет правила для звонков (UDP 3478)"
echo
if [ "$FAILED" = 0 ]; then
  echo "ГОТОВО. klaf-core-01 подключён к klaf-ops. Напиши Claude «готово» — он запустит status."
else
  echo "Есть замечания выше. Пришли Claude снимок экрана."
fi
