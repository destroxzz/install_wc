cat <<'EOF' > /root/install_farmbazis.sh
#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Запустите установщик от root (sudo bash /root/install_farmbazis.sh)"
  exit 1
fi

JNLP_URL="${JNLP_URL:-https://office.farmbazis.ru/WebClient/WebClient.jnlp}"
APP_DIR="/opt/farmbazis"
JARS_DIR="${APP_DIR}/jars"
LIB_DIR="${JARS_DIR}/lib"
JNLP_FILE="${APP_DIR}/WebClient.jnlp"
ENV_FILE="/etc/farmbazis.env"
SERVICE_FILE="/etc/systemd/system/farmbazis-autologin.service"
SCRIPT_PATH="${APP_DIR}/farmbazis_autologin.py"
CLI_PATH="/usr/local/bin/farmbazis-ctl"

echo "[1/6] Установка системных пакетов, Java 21 и JavaFX..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq xvfb xdotool x11-utils imagemagick curl ca-certificates python3 openjdk-21-jre openjfx

mkdir -p "${LIB_DIR}" "${APP_DIR}/client"

echo "[2/6] Загрузка ${JNLP_URL} и извлечение JAR-файлов..."
curl -fsSL "${JNLP_URL}" -o "${JNLP_FILE}"

python3 - "${JNLP_FILE}" "${JNLP_URL}" "${JARS_DIR}" "${LIB_DIR}" <<'PYEOF'
from pathlib import Path
import re
import subprocess
import sys
from urllib.parse import urljoin
import xml.etree.ElementTree as ET

jnlp_path = Path(sys.argv[1])
jnlp_url = sys.argv[2]
jars_dir = Path(sys.argv[3])
lib_dir = Path(sys.argv[4])

raw_xml = jnlp_path.read_text(encoding="utf-8", errors="replace")
root = ET.fromstring(raw_xml)
codebase = root.attrib.get("codebase") or jnlp_url.rsplit("/", 1)[0] + "/"
if not codebase.endswith("/"):
    codebase += "/"

jar_entries = []
for elem in root.iter():
    if elem.tag.endswith("jar"):
        href = elem.attrib.get("href", "").strip()
        if href:
            main_attr = elem.attrib.get("main", "").strip().lower() in ("true", "yes", "1")
            jar_entries.append((href, main_attr))

if not jar_entries:
    raise RuntimeError("В WebClient.jnlp не найдено ни одного тега <jar href=...>")

downloaded = []
main_jar_path = jars_dir / "WebClient.jar"

for idx, (href, is_main) in enumerate(jar_entries):
    full_url = urljoin(codebase, href)
    clean_name = Path(href.split("?", 1)[0]).name
    if not clean_name.endswith(".jar"):
        clean_name = f"lib_{idx}.jar"

    if is_main or "webclient" in clean_name.lower() and idx == 0:
        target = main_jar_path
    else:
        target = lib_dir / clean_name

    subprocess.run(["curl", "-fsSL", full_url, "-o", str(target)], check=True)
    downloaded.append(target)

if not main_jar_path.exists():
    first_lib = sorted(lib_dir.glob("*.jar"))
    if first_lib:
        main_jar_path.write_bytes(first_lib[0].read_bytes())

print(f"Скачано JAR из JNLP: {len(downloaded)} (основной: {main_jar_path})")
PYEOF

echo "[3/6] Загрузка библиотек JAXB для совместимости с Java 21..."
download_jar() {
  local url="$1"
  local out="${LIB_DIR}/$2"
  if [[ ! -s "${out}" ]]; then
    curl -fsSL "${url}" -o "${out}"
  fi
}

download_jar "https://repo1.maven.org/maven2/javax/xml/bind/jaxb-api/2.3.1/jaxb-api-2.3.1.jar" "jaxb-api-2.3.1.jar"
download_jar "https://repo1.maven.org/maven2/org/glassfish/jaxb/jaxb-runtime/2.3.9/jaxb-runtime-2.3.9.jar" "jaxb-runtime-2.3.9.jar"
download_jar "https://repo1.maven.org/maven2/com/sun/istack/istack-commons-runtime/3.0.12/istack-commons-runtime-3.0.12.jar" "istack-commons-runtime-3.0.12.jar"
download_jar "https://repo1.maven.org/maven2/com/sun/activation/jakarta.activation/1.2.2/jakarta.activation-1.2.2.jar" "jakarta.activation-1.2.2.jar"

echo "[4/6] Создание скрипта автологина ${SCRIPT_PATH}..."
cat <<'PYEOF' > "${SCRIPT_PATH}"
#!/usr/bin/env python3
import email
from email.header import decode_header
import imaplib
import os
import random
import re
import subprocess
import sys
import time
from datetime import datetime, timedelta
from pathlib import Path

DISPLAY = ":99"
BASE_HOUR = 8
BASE_MINUTE = 30
JITTER_MIN_MINUTES = -15
JITTER_MAX_MINUTES = 20

JAVA_BIN = "java"
JFX_MODULE_PATH = "/usr/share/openjfx/lib"
JFX_MODULES = "javafx.controls,javafx.fxml,javafx.web,javafx.swing,javafx.graphics"
CLASSPATH = (
    "/opt/farmbazis/jars/WebClient.jar:"
    "/opt/farmbazis/jars/lib/*:"
    "/opt/farmbazis/jars/lib/jaxb-api-2.3.1.jar:"
    "/opt/farmbazis/jars/lib/jaxb-runtime-2.3.9.jar:"
    "/opt/farmbazis/jars/lib/istack-commons-runtime-3.0.12.jar:"
    "/opt/farmbazis/jars/lib/jakarta.activation-1.2.2.jar"
)
MAIN_CLASS = "ru.farmnet.webclient.WebClient"
LOG_FILE = "/tmp/webclient_autologin.log"

USER_DX, USER_DY = 260, 36
PASS_DX, PASS_DY = 260, 75

POST_LOGIN_WAIT_MIN = 15
POST_LOGIN_WAIT_MAX = 25
SENDER_FILTER = "reports@farmbazis.ru"


def load_env_file(path: str = "/etc/farmbazis.env") -> dict[str, str]:
    data: dict[str, str] = {}
    p = Path(path)
    if not p.exists():
        return data
    for raw_line in p.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        data[k] = v
    return data


CFG = load_env_file()
FB_USER = os.getenv("FB_USER") or CFG.get("FB_USER", "")
FB_PASS = os.getenv("FB_PASS") or CFG.get("FB_PASS", "")
IMAP_HOST = os.getenv("IMAP_HOST") or CFG.get("IMAP_HOST", "imap.rambler.ru")
IMAP_PORT = int(os.getenv("IMAP_PORT") or CFG.get("IMAP_PORT", "993"))
IMAP_USER = os.getenv("IMAP_USER") or CFG.get("IMAP_USER", "")
IMAP_PASS = os.getenv("IMAP_PASS") or CFG.get("IMAP_PASS", "")


def log(msg: str):
    print(f"[{datetime.now():%F %T}] {msg}", flush=True)


def x_env():
    env = os.environ.copy()
    env["DISPLAY"] = DISPLAY
    return env


def ensure_xvfb():
    env = x_env()
    chk = subprocess.run(["xdpyinfo"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if chk.returncode != 0:
        subprocess.Popen(
            ["Xvfb", DISPLAY, "-screen", "0", "1280x720x24"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        time.sleep(1.5)


def start_webclient() -> subprocess.Popen:
    cmd = [
        JAVA_BIN,
        "--module-path", JFX_MODULE_PATH,
        "--add-modules", JFX_MODULES,
        "-Xmx1G",
        "-cp", CLASSPATH,
        MAIN_CLASS,
    ]
    log_f = open(LOG_FILE, "ab")
    return subprocess.Popen(cmd, cwd="/opt/farmbazis", env=x_env(), stdout=log_f, stderr=log_f)


def stop_webclient(proc: subprocess.Popen | None):
    if proc is not None and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=3)
    subprocess.run(["pkill", "-f", MAIN_CLASS], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def xdo(*args):
    subprocess.run(["xdotool", *args], env=x_env(), check=True)


def get_auth_geometry() -> tuple[str, int, int, int, int] | None:
    res = subprocess.run(
        ["xdotool", "search", "--onlyvisible", "--name", "Авторизация"],
        env=x_env(),
        capture_output=True,
        text=True,
    )
    ids = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    if not ids:
        return None
    win_id = ids[-1]
    geom = subprocess.run(
        ["xdotool", "getwindowgeometry", win_id],
        env=x_env(),
        capture_output=True,
        text=True,
    ).stdout
    m_pos = re.search(r"Position:\s*(\d+),(\d+)", geom)
    m_geo = re.search(r"Geometry:\s*(\d+)x(\d+)", geom)
    wx = int(m_pos.group(1)) if m_pos else 450
    wy = int(m_pos.group(2)) if m_pos else 302
    ww = int(m_geo.group(1)) if m_geo else 381
    wh = int(m_geo.group(2)) if m_geo else 116
    return win_id, wx, wy, ww, wh


def wait_auth_window(timeout: int = 40) -> tuple[str, int, int, int, int]:
    deadline = time.time() + timeout
    while time.time() < deadline:
        info = get_auth_geometry()
        if info:
            return info
        time.sleep(0.5)
    raise TimeoutError("Окно 'Авторизация' не появилось")


def wait_expanded_auth(
    initial_h: int,
    fallback_info: tuple[str, int, int, int, int],
    timeout: int = 12,
) -> tuple[str, int, int, int, int]:
    deadline = time.time() + timeout
    last_info = fallback_info
    while time.time() < deadline:
        info = get_auth_geometry()
        if info:
            last_info = info
            if info[4] > initial_h + 10:
                return info
        time.sleep(0.3)
    return last_info


def fetch_confirm_code(since_ts: float, timeout: int = 90) -> str:
    if not (IMAP_HOST and IMAP_USER and IMAP_PASS):
        raise ValueError("Не заданы IMAP_HOST / IMAP_USER / IMAP_PASS")

    deadline = time.time() + timeout
    while time.time() < deadline:
        imap = imaplib.IMAP4_SSL(IMAP_HOST, IMAP_PORT)
        try:
            imap.login(IMAP_USER, IMAP_PASS)
            imap.select("INBOX")
            status, data = imap.search(None, f'(HEADER FROM "{SENDER_FILTER}")')
            if status == "OK" and data and data[0]:
                for mid in reversed(data[0].split()[-15:]):
                    st, msg_data = imap.fetch(mid, "(RFC822)")
                    if st != "OK" or not msg_data:
                        continue
                    raw = msg_data[0][1]
                    msg = email.message_from_bytes(raw)

                    subj_parts = decode_header(msg.get("Subject", ""))
                    subject = "".join(
                        part.decode(enc or "utf-8", errors="replace") if isinstance(part, bytes) else part
                        for part, enc in subj_parts
                    )
                    m = re.search(r"Код подтверждения\s+(\d{5})", subject)
                    if not m:
                        continue

                    date_hdr = msg.get("Date")
                    if date_hdr:
                        try:
                            dt = email.utils.parsedate_to_datetime(date_hdr)
                            if dt.timestamp() + 10 < since_ts:
                                continue
                        except Exception:
                            pass

                    return m.group(1)
        finally:
            try:
                imap.logout()
            except Exception:
                pass
        time.sleep(3)

    raise TimeoutError("5-значный код подтверждения по IMAP не получен")


def run_login_once():
    if not FB_PASS:
        raise ValueError("Не задан пароль FB_PASS")

    ensure_xvfb()
    stop_webclient(None)
    proc = start_webclient()

    try:
        win_id, wx, wy, ww, wh = wait_auth_window(timeout=40)
        log(f"Шаг 1: Окно 'Авторизация' найдено (ID={win_id}, pos={wx},{wy}, size={ww}x{wh})")
        xdo("windowfocus", "--sync", win_id)
        time.sleep(0.2)

        if FB_USER:
            xdo("mousemove", str(wx + USER_DX), str(wy + USER_DY), "click", "1")
            time.sleep(0.15)
            xdo("key", "ctrl+a", "BackSpace")
            xdo("type", "--delay", "35", FB_USER)
            time.sleep(0.2)

        xdo("mousemove", str(wx + PASS_DX), str(wy + PASS_DY), "click", "1")
        time.sleep(0.15)
        xdo("key", "ctrl+a", "BackSpace")
        xdo("type", "--delay", "35", FB_PASS)
        time.sleep(0.2)

        xdo("mousemove", str(wx + PASS_DX), str(wy + PASS_DY), "click", "1")
        time.sleep(0.15)
        xdo("key", "Return")
        log("Нажат Return после ввода пароля, ждем форму выбора E-Mail / Android...")

        win_id2, wx2, wy2, ww2, wh2 = wait_expanded_auth(wh, (win_id, wx, wy, ww, wh), timeout=10)
        log(f"Шаг 2: Окно авторизации готово (ID={win_id2}, pos={wx2},{wy2}, size={ww2}x{wh2})")
        xdo("windowfocus", "--sync", win_id2)
        time.sleep(0.2)

        email_dx = int(os.getenv("FB_EMAIL_DX") or CFG.get("FB_EMAIL_DX") or str(int(ww2 * 0.36)))
        email_dy = int(os.getenv("FB_EMAIL_DY") or CFG.get("FB_EMAIL_DY") or str(int(wh2 * 0.72)))
        code_dx = int(os.getenv("FB_CODE_DX") or CFG.get("FB_CODE_DX") or str(int(ww2 * 0.65)))
        code_dy = int(os.getenv("FB_CODE_DY") or CFG.get("FB_CODE_DY") or str(int(wh2 * 0.56)))

        req_ts = time.time()
        xdo("mousemove", str(wx2 + email_dx), str(wy2 + email_dy), "click", "1")
        log(f"Клик по кнопке E-Mail ({wx2 + email_dx}, {wy2 + email_dy}), ожидаем письмо...")

        subprocess.run(
            ["import", "-window", "root", "/tmp/step2_after_email.png"],
            env=x_env(),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

        code = fetch_confirm_code(req_ts, timeout=90)
        log(f"Получен код подтверждения: {code}")

        time.sleep(0.3)
        xdo("mousemove", str(wx2 + code_dx), str(wy2 + code_dy), "click", "1")
        time.sleep(0.15)
        xdo("type", "--delay", "40", code)
        xdo("key", "Return")

        wait_sec = random.uniform(POST_LOGIN_WAIT_MIN, POST_LOGIN_WAIT_MAX)
        log(f"Код введен ({wx2 + code_dx}, {wy2 + code_dy}). Ждем {wait_sec:.1f} с и закрываем клиент...")
        time.sleep(wait_sec)
    finally:
        stop_webclient(proc)
        log("Клиент закрыт")


def next_weekday_target() -> datetime:
    now = datetime.now()
    for day_offset in range(0, 8):
        base = (now + timedelta(days=day_offset)).replace(
            hour=BASE_HOUR, minute=BASE_MINUTE, second=0, microsecond=0
        )
        if base.weekday() < 5:
            jitter = random.randint(JITTER_MIN_MINUTES, JITTER_MAX_MINUTES)
            candidate = base + timedelta(minutes=jitter)
            if candidate > now:
                return candidate
    raise RuntimeError("Не удалось подобрать следующее время запуска")


def scheduler_loop():
    while True:
        target = next_weekday_target()
        delay = (target - datetime.now()).total_seconds()
        log(f"Следующий вход запланирован на {target:%F %T} (через {delay:.0f} с)")
        if delay > 0:
            time.sleep(delay)

        try:
            run_login_once()
            log("Разовый вход успешно выполнен")
        except Exception as exc:
            log(f"Ошибка при выполнении входа: {exc}")

        time.sleep(70)


if __name__ == "__main__":
    if "--now" in sys.argv:
        run_login_once()
    else:
        scheduler_loop()
PYEOF
chmod +x "${SCRIPT_PATH}"

echo "[5/6] Создание утилиты управления ${CLI_PATH}..."
cat <<'CTLEOF' > "${CLI_PATH}"
#!/usr/bin/env python3
import getpass
import imaplib
from pathlib import Path
import subprocess
import sys

ENV_PATH = Path("/etc/farmbazis.env")
SERVICE_NAME = "farmbazis-autologin.service"
SCRIPT_PATH = "/opt/farmbazis/farmbazis_autologin.py"


def read_env() -> dict[str, str]:
    data: dict[str, str] = {}
    if not ENV_PATH.exists():
        return data
    for raw in ENV_PATH.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        data[k] = v
    return data


def write_env(data: dict[str, str]):
    lines = [f"{k}={v}" for k, v in data.items()]
    ENV_PATH.write_text("\n".join(lines) + "\n", encoding="utf-8")
    ENV_PATH.chmod(0o600)


def restart_service():
    subprocess.run(["systemctl", "daemon-reload"], check=False)
    subprocess.run(["systemctl", "restart", SERVICE_NAME], check=True)
    print(f"Сервис {SERVICE_NAME} перезапущен.")


def configure_interactive():
    cur = read_env()
    print("=== Настройка логина, пароля веб-клиента и почты (IMAP) ===")
    fb_user = input(f"Логин веб-клиента [{cur.get('FB_USER', '')}]: ").strip()
    if fb_user:
        cur["FB_USER"] = fb_user
    elif "FB_USER" not in cur:
        cur["FB_USER"] = ""

    fb_pass = getpass.getpass("Пароль веб-клиента (Enter — оставить текущий): ")
    if fb_pass:
        cur["FB_PASS"] = fb_pass

    imap_host = input(f"IMAP сервер [{cur.get('IMAP_HOST', 'imap.rambler.ru')}]: ").strip()
    cur["IMAP_HOST"] = imap_host or cur.get("IMAP_HOST", "imap.rambler.ru")

    imap_port = input(f"IMAP порт [{cur.get('IMAP_PORT', '993')}]: ").strip()
    cur["IMAP_PORT"] = imap_port or cur.get("IMAP_PORT", "993")

    imap_user = input(f"Почта (логин IMAP) [{cur.get('IMAP_USER', '')}]: ").strip()
    if imap_user:
        cur["IMAP_USER"] = imap_user

    imap_pass = getpass.getpass("Пароль / пароль приложения почты (Enter — оставить текущий): ")
    if imap_pass:
        cur["IMAP_PASS"] = imap_pass

    write_env(cur)
    print("Сохранено в /etc/farmbazis.env")
    restart_service()


def test_imap():
    cfg = read_env()
    host = cfg.get("IMAP_HOST", "imap.rambler.ru")
    port = int(cfg.get("IMAP_PORT", "993"))
    user = cfg.get("IMAP_USER", "")
    pwd = cfg.get("IMAP_PASS", "")
    m = imaplib.IMAP4_SSL(host, port)
    try:
        m.login(user, pwd)
        status, count = m.select("INBOX")
        print(f"IMAP OK ({host}:{port}, {user}): {status}, писем в INBOX: {count[0].decode()}")
    finally:
        try:
            m.logout()
        except Exception:
            pass


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "help"
    if cmd in ("config", "set", "creds"):
        configure_interactive()
    elif cmd == "test-imap":
        test_imap()
    elif cmd == "run-now":
        subprocess.run(["python3", SCRIPT_PATH, "--now"], check=True)
    elif cmd == "status":
        subprocess.run(["systemctl", "status", SERVICE_NAME, "--no-pager", "-n", "10"], check=False)
    elif cmd == "restart":
        restart_service()
    else:
        print(
            "Использование:\n"
            "  farmbazis-ctl config     — сменить логин/пароль клиента и почту/пароль IMAP\n"
            "  farmbazis-ctl test-imap  — проверить вход в почтовый ящик по IMAP\n"
            "  farmbazis-ctl run-now    — выполнить тестовый вход прямо сейчас\n"
            "  farmbazis-ctl status     — посмотреть статус службы и следующее время входа\n"
            "  farmbazis-ctl restart    — перезапустить фоновую службу"
        )


if __name__ == "__main__":
    main()
CTLEOF
chmod +x "${CLI_PATH}"

if [[ ! -f "${ENV_FILE}" ]]; then
  cat <<'ENVEOF' > "${ENV_FILE}"
FB_USER=
FB_PASS=
IMAP_HOST=imap.rambler.ru
IMAP_PORT=993
IMAP_USER=
IMAP_PASS=
ENVEOF
  chmod 600 "${ENV_FILE}"
fi

echo "[6/6] Запуск и включение systemd-сервиса..."
cat <<'SVCEOF' > "${SERVICE_FILE}"
[Unit]
Description=FarmBazis WebClient Weekday Autologin
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 /opt/farmbazis/farmbazis_autologin.py
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable --now "${SERVICE_NAME}"

echo ""
echo "Готово! Дальше выполните:"
echo "  1) farmbazis-ctl config"
echo "  2) farmbazis-ctl test-imap"
echo "  3) farmbazis-ctl run-now"
EOF
chmod +x /root/install_farmbazis.sh
