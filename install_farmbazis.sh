#!/usr/bin/env bash
set -Eeuo pipefail
umask 022

APP_DIR=/opt/farmbazis
ENV_FILE=/etc/farmbazis.env
SERVICE_NAME=farmbazis-autologin.service
SCHEDULED_NAME=farmbazis-autologin-scheduled.service
TIMER_NAME=farmbazis-autologin.timer
SYSTEMD_DIR=/etc/systemd/system
RUN_USER=farmbazis
JFX_PATH=/usr/share/openjfx/lib
JFX_MODULES=javafx.controls,javafx.fxml,javafx.web,javafx.swing,javafx.graphics
MAIN_CLASS=ru.farmnet.webclient.WebClient
JNLP_URL="${JNLP_URL:-https://office.farmbazis.ru/WebClient/WebClient.jnlp}"

usage() {
    cat <<'USAGE'
Использование
  sudo bash install_farmbazis.sh               Установить или обновить и спросить настройки и время запуска
  sudo bash install_farmbazis.sh --no-config   Установить или обновить без вопросов
  bash install_farmbazis.sh --check-downloads   Проверить загрузку JNLP, JAR и JAXB без установки

JAVA_BIN  Абсолютный путь к Java 21, если она установлена отдельно
JNLP_URL  HTTPS-адрес файла WebClient.jnlp, если нужен другой сервер
USAGE
}

fail() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

stage=
step=подготовка
trap 'printf "Сбой на этапе «%s», строка %s, код %s.\n" "$step" "$LINENO" "$?" >&2' ERR
trap 'if [[ -n "$stage" ]]; then rm -rf -- "$stage"; fi' EXIT

download_release() {
    python3 - "$1" "$JNLP_URL" "$MAIN_CLASS" <<'DOWNLOAD_PY'
import http.client
from pathlib import Path, PurePosixPath
import platform
import shutil
import ssl
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
import xml.etree.ElementTree as ET
import zipfile


MAVEN = "https://repo.maven.apache.org/maven2/"
JAXB = (
    "jakarta/xml/bind/jakarta.xml.bind-api/2.3.3/jakarta.xml.bind-api-2.3.3.jar",
    "org/glassfish/jaxb/jaxb-runtime/2.3.9/jaxb-runtime-2.3.9.jar",
    "org/glassfish/jaxb/txw2/2.3.9/txw2-2.3.9.jar",
    "com/sun/istack/istack-commons-runtime/3.0.12/istack-commons-runtime-3.0.12.jar",
    "com/sun/activation/jakarta.activation/1.2.2/jakarta.activation-1.2.2.jar",
)
RETRY_HTTP = {408, 429, 500, 502, 503, 504}


def https_url(url):
    try:
        parts = urlsplit(url)
        if parts.scheme == "https" and parts.hostname and parts.username is None:
            return parts
    except ValueError:
        pass
    raise ValueError("JNLP, библиотеки и перенаправления должны использовать HTTPS без логина в URL")


class HTTPSRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        https_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def download(opener, url, target):
    parts = https_url(url)
    label = f"{target.name} ({parts.hostname})"
    for attempt in range(1, 4):
        try:
            request = Request(url, headers={"User-Agent": "FarmBazis-installer/1"})
            with opener.open(request, timeout=20) as response, target.open("wb") as file:
                if response.status != 200:
                    raise RuntimeError(f"{label}: неожиданный HTTP {response.status}")
                shutil.copyfileobj(response, file, length=1024 * 128)
                size = response.headers.get("Content-Length")
                if size is not None and file.tell() != int(size):
                    raise http.client.IncompleteRead(b"", int(size) - file.tell())
                return response.geturl()
        except HTTPError as exc:
            exc.close()
            reason = f"HTTP {exc.code}"
            if exc.code not in RETRY_HTTP:
                raise RuntimeError(f"{label}: {reason}") from None
        except (URLError, TimeoutError, ConnectionError, http.client.HTTPException) as exc:
            cause = getattr(exc, "reason", exc)
            if isinstance(cause, ssl.SSLCertVerificationError):
                raise RuntimeError(f"{label}: TLS, {cause.verify_message}") from None
            reason = str(cause)
        if attempt < 3:
            print(f"{label}: {reason}. Повтор загрузки {attempt}/2.", file=sys.stderr)
            time.sleep(attempt)
    raise RuntimeError(f"{label}: {reason}")


def check_jar(path, main_class=None):
    try:
        with zipfile.ZipFile(path) as jar:
            if not jar.namelist():
                raise RuntimeError(f"{path.name}: пустой JAR")
            if jar.testzip() is not None:
                raise RuntimeError(f"{path.name}: повреждённый JAR")
            if main_class and main_class not in jar.namelist():
                raise RuntimeError(f"{path.name}: не найден класс запуска WebClient")
    except (zipfile.BadZipFile, NotImplementedError):
        raise RuntimeError(f"{path.name}: ожидался JAR, сервер прислал другой файл") from None


def listed_jars(jnlp, effective_url):
    try:
        root = ET.parse(jnlp).getroot()
    except ET.ParseError:
        raise RuntimeError("Вместо WebClient.jnlp сервер вернул содержимое, которое не является XML JNLP") from None
    if root.tag.rsplit("}", 1)[-1] != "jnlp":
        raise RuntimeError("Ожидался файл JNLP. Проверьте адрес и переадресацию на страницу входа")

    codebase = root.get("codebase", "").strip()
    base_url = urljoin(effective_url, codebase.rstrip("/") + "/" if codebase else ".")
    https_url(base_url)
    machine = platform.machine().lower()
    architectures = {
        "x86_64": {"x86_64", "amd64"},
        "amd64": {"x86_64", "amd64"},
        "aarch64": {"aarch64", "arm64"},
        "arm64": {"aarch64", "arm64"},
    }.get(machine, {machine})
    entries = {}
    main_urls = set()
    for resources in root.findall("{*}resources"):
        systems = resources.get("os", "").lower().split()
        variants = resources.get("arch", "").lower().split()
        if (systems and "linux" not in systems) or (variants and not architectures.intersection(variants)):
            continue
        for jar in resources.findall("{*}jar"):
            href = jar.get("href", "").strip()
            if not href:
                raise RuntimeError("В JNLP найден <jar> без адреса href")
            url = urljoin(base_url, href)
            name = PurePosixPath(https_url(url).path).name
            if not name.lower().endswith(".jar"):
                raise RuntimeError("В JNLP найден ресурс без имени файла .jar")
            if name in entries and entries[name] != url:
                raise RuntimeError(f"В JNLP несколько разных адресов для {name}")
            entries[name] = url
            if jar.get("main", "").lower() == "true" or name.lower() == "webclient.jar":
                main_urls.add(url)

    if len(main_urls) != 1:
        raise RuntimeError("В JNLP должен быть один основной WebClient.jar или JAR с main=\"true\"")
    return entries, main_urls.pop()


def main():
    release, url, main_class = sys.argv[1:]
    release = Path(release)
    jars = release / "jars"
    (jars / "lib").mkdir(parents=True)
    (jars / "compat").mkdir()
    opener = build_opener(HTTPSRedirects())
    jnlp = release / "WebClient.jnlp"
    print("Скачиваю WebClient.jnlp", flush=True)
    effective_url = download(opener, url, jnlp)
    entries, main_url = listed_jars(jnlp, effective_url)
    print(f"Скачиваю и проверяю {len(entries)} JAR из JNLP", flush=True)
    for name, url in entries.items():
        is_main = url == main_url
        path = jars / "WebClient.jar" if is_main else jars / "lib" / name
        download(opener, url, path)
        check_jar(path, main_class.replace(".", "/") + ".class" if is_main else None)
    print(f"Скачиваю и проверяю {len(JAXB)} библиотек JAXB из Maven Central", flush=True)
    for artifact in JAXB:
        path = jars / "compat" / PurePosixPath(artifact).name
        download(opener, MAVEN + artifact, path)
        check_jar(path)
    print("JNLP и все JAR проверены", flush=True)


try:
    main()
except (RuntimeError, ValueError, OSError) as exc:
    sys.exit(f"Ошибка загрузки: {exc}")
DOWNLOAD_PY
}

write_runtime() {
    cat > "$1/farmbazis.py" <<'RUNTIME_PY'
from datetime import date, timedelta
import email.policy
from email.parser import BytesParser
from email.utils import parseaddr, parsedate_to_datetime
import getpass
import imaplib
import os
from pathlib import Path
import random
import re
import ssl
import subprocess
import sys
import tempfile
import time


ENV_PATH = Path("/etc/farmbazis.env")
CALENDAR_PATH = Path("/etc/farmbazis-calendar.conf")
SERVICE = "farmbazis-autologin.service"
SCHEDULED = "farmbazis-autologin-scheduled.service"
TIMER = "farmbazis-autologin.timer"
START_TIME_PATH = Path("/etc/systemd/system") / f"{TIMER}.d" / "60-farmbazis-start-time.conf"
DEFAULT_START_WINDOW = "08:15–08:50"
CLOCK_PATTERN = r"(?:[01][0-9]|2[0-3]):[0-5][0-9]"
RELEASE = Path(__file__).resolve().parent
DEFAULTS = {
    "FB_USER": "",
    "FB_PASS": "",
    "IMAP_HOST": "imap.rambler.ru",
    "IMAP_PORT": "993",
    "IMAP_USER": "",
    "IMAP_PASS": "",
}
SENDER = "reports@farmbazis.ru"
FEDERAL_HOLIDAYS = ((2, 23), (3, 8), (5, 1), (5, 9), (6, 12), (11, 4))
# Переносы из постановлений Правительства РФ № 1466 на 2026 год и № 1187 на 2027 год.
MOVED_DAYS = {
    date(2026, 1, 9): False,
    date(2026, 12, 31): False,
    date(2027, 2, 20): True,
    date(2027, 2, 22): False,
    date(2027, 11, 5): False,
    date(2027, 12, 31): False,
}


def read_config(path=ENV_PATH):
    config = DEFAULTS.copy()
    if path.exists():
        for raw in path.read_text(encoding="utf-8").split("\n"):
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = (part.strip() for part in line.split("=", 1))
            if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
                value = value[1:-1]
            config[key] = value
    return config


def write_text_atomically(path, content, mode):
    fd, name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            file.write(content)
        os.chmod(name, mode)
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def write_config(config):
    if any("\n" in value or "\r" in value for value in config.values()):
        raise ValueError("Параметры должны быть однострочными")
    content = "".join(f"{key}='{value}'\n" for key, value in config.items())
    write_text_atomically(ENV_PATH, content, 0o600)


def clock_minutes(value):
    hours, minutes = map(int, value.split(":"))
    return hours * 60 + minutes


def parse_schedule(value):
    if value == "default":
        return "", 0
    match = re.fullmatch(rf"({CLOCK_PATTERN})(?:\s*[-–—]\s*({CLOCK_PATTERN}))?", value)
    if match is None:
        raise ValueError("Введите время 08:55, интервал 08:55-09:07 или default")
    start, end = match.groups()
    if end is None:
        return start, 0
    delay = clock_minutes(end) - clock_minutes(start)
    if delay <= 0:
        raise ValueError("Конец интервала должен быть позже начала в пределах одних суток")
    return start, delay


def format_schedule(schedule):
    start, delay = schedule
    if not start:
        return DEFAULT_START_WINDOW
    if not delay:
        return start
    hours, minutes = divmod(clock_minutes(start) + delay, 60)
    return f"{start}–{hours:02d}:{minutes:02d}"


def read_schedule():
    try:
        content = START_TIME_PATH.read_text(encoding="utf-8")
    except FileNotFoundError:
        return "", 0
    start = re.search(rf"^OnCalendar=\*-\*-\* ({CLOCK_PATTERN}):00$", content, re.MULTILINE)
    delay = re.search(r"^RandomizedDelaySec=(?:([0-9]{1,4})min|0)$", content, re.MULTILINE)
    if start and delay:
        minutes = int(delay[1] or "0")
        if clock_minutes(start[1]) + minutes < 24 * 60:
            return start[1], minutes
    raise ValueError(f"Проверьте время в {START_TIME_PATH} или задайте его через farmbazis-ctl set-time")


def save_schedule(schedule):
    start, delay = schedule
    if not start:
        START_TIME_PATH.unlink(missing_ok=True)
        return
    START_TIME_PATH.parent.mkdir(mode=0o755, exist_ok=True)
    content = f"[Timer]\nOnCalendar=\nOnCalendar=*-*-* {start}:00\nRandomizedDelaySec={delay}min\n"
    write_text_atomically(START_TIME_PATH, content, 0o644)


def parse_date(value):
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", value):
        raise ValueError("Введите дату в формате ГГГГ-ММ-ДД")
    return date.fromisoformat(value)


def calendar_override(day):
    try:
        lines = CALENDAR_PATH.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return None
    override = None
    for number, line in enumerate(lines, start=1):
        parts = line.partition("#")[0].split()
        if not parts:
            continue
        try:
            action, interval = parts
            start, separator, end = interval.partition("..")
            first = parse_date(start)
            last = parse_date(end) if separator else first
            if action not in ("off", "work") or last < first:
                raise ValueError
        except ValueError:
            raise ValueError(
                f"{CALENDAR_PATH}, строка {number}. Укажите off или work и дату "
                "ГГГГ-ММ-ДД либо диапазон ГГГГ-ММ-ДД..ГГГГ-ММ-ДД"
            ) from None
        if first <= day <= last:
            override = action == "work"
    return override


def is_workday(day):
    override = calendar_override(day)
    if override is not None:
        return override
    if day in MOVED_DAYS:
        return MOVED_DAYS[day]
    if day.weekday() >= 5 or (day.month == 1 and day.day <= 8):
        return False
    for month, number in FEDERAL_HOLIDAYS:
        holiday = date(day.year, month, number)
        if day == holiday:
            return False
        if holiday.weekday() >= 5 and day == holiday + timedelta(days=7 - holiday.weekday()):
            return False
    return True


def validate(config, *keys):
    missing = [key for key in keys if not config.get(key)]
    if missing:
        raise ValueError("Заполните " + ", ".join(missing))
    try:
        port = int(config["IMAP_PORT"])
        if 1 <= port <= 65535:
            return
    except ValueError:
        pass
    raise ValueError("Порт IMAP должен быть числом от 1 до 65535")


def configure():
    if not sys.stdin.isatty():
        raise ValueError("Для ввода настроек откройте терминал")
    config = read_config()
    fields = (
        ("FB_USER", "Телефон или логин WebClient"),
        ("FB_PASS", "Пароль WebClient"),
        ("IMAP_HOST", "Сервер IMAP"),
        ("IMAP_PORT", "Порт IMAP"),
        ("IMAP_USER", "Адрес почты"),
        ("IMAP_PASS", "Пароль приложения почты"),
    )
    for key, label in fields:
        current = config[key] or DEFAULTS[key]
        hint = ""
        if DEFAULTS[key]:
            hint = f" [{current}]"
        elif current:
            hint = " (Enter — оставить текущее значение)"
        if key in ("FB_PASS", "IMAP_PASS"):
            value = getpass.getpass(f"{label}{hint}: ")
        else:
            value = input(f"{label}{hint}: ").strip()
        config[key] = value or current
    validate(config, "FB_USER", "FB_PASS", "IMAP_HOST", "IMAP_USER", "IMAP_PASS")
    current_schedule = read_schedule()
    print(f"Время сервера. Пример 08:55 или 08:55-09:07. default возвращает {DEFAULT_START_WINDOW}.")
    while True:
        choice = input(f"Автозапуск [{format_schedule(current_schedule)}], Enter — оставить: ").strip()
        try:
            schedule = parse_schedule(choice) if choice else current_schedule
        except ValueError as exc:
            print(exc)
            continue
        break
    write_config(config)
    if schedule != current_schedule:
        save_schedule(schedule)
    print(f"Настройки сохранены в {ENV_PATH}.")
    print(f"Время автозапуска: {format_schedule(schedule)} по времени сервера.")


def open_imap(config):
    validate(config, "IMAP_HOST", "IMAP_USER", "IMAP_PASS")
    mailbox = imaplib.IMAP4_SSL(
        config["IMAP_HOST"], int(config["IMAP_PORT"]),
        ssl_context=ssl.create_default_context(), timeout=12,
    )
    try:
        mailbox.login(config["IMAP_USER"], config["IMAP_PASS"])
        status, _ = mailbox.select("INBOX", readonly=True)
        if status != "OK":
            raise RuntimeError("IMAP не открыл INBOX")
    except Exception:
        try:
            mailbox.shutdown()
        except OSError:
            pass
        raise
    return mailbox


def fetch_confirm_code(config, since):
    deadline = time.monotonic() + 90
    with open_imap(config) as mailbox:
        while time.monotonic() < deadline:
            status, data = mailbox.uid("SEARCH", None, f'(HEADER FROM "{SENDER}")')
            if status != "OK":
                raise RuntimeError("Сервер IMAP отклонил поиск письма")
            messages = data[0] if data and data[0] else b""
            for uid in reversed(messages.split()[-15:]):
                status, parts = mailbox.uid("FETCH", uid, "(BODY.PEEK[HEADER.FIELDS (FROM DATE SUBJECT)])")
                if status != "OK":
                    continue
                raw = next((part[1] for part in (parts or []) if isinstance(part, tuple)), None)
                if raw is None:
                    continue
                msg = BytesParser(policy=email.policy.default).parsebytes(raw)
                if parseaddr(str(msg.get("From", "")))[1].lower() != SENDER:
                    continue
                match = re.search(r"Код подтверждения\s+([0-9]{5})(?![0-9])", str(msg.get("Subject", "")))
                try:
                    sent = parsedate_to_datetime(str(msg.get("Date", ""))).timestamp()
                except (ValueError, TypeError, OverflowError):
                    continue
                if match and sent + 10 >= since:
                    return match.group(1)
            time.sleep(3)
    raise TimeoutError("Письмо с кодом подтверждения не получено за 90 секунд")


def xdo(*args, text=None):
    return subprocess.run(
        ["xdotool", *args], input=text, text=True, encoding="utf-8",
        check=True, timeout=15,
    )


def auth_window(proc, timeout, min_height=0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"Java завершилась с кодом {proc.returncode}. Подробности в журнале службы")
        found = subprocess.run(
            ["xdotool", "search", "--onlyvisible", "--name", "Авторизация"],
            capture_output=True, text=True, timeout=5,
        ).stdout.split()
        if found:
            window = found[-1]
            result = subprocess.run(
                ["xdotool", "getwindowgeometry", "--shell", window],
                capture_output=True, text=True, timeout=5,
            )
            geometry = dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)
            if result.returncode == 0 and {"WIDTH", "HEIGHT"} <= geometry.keys():
                width, height = int(geometry["WIDTH"]), int(geometry["HEIGHT"])
                if height > min_height:
                    return window, width, height
        time.sleep(0.3)
    if min_height:
        raise TimeoutError("Форма выбора E-Mail не появилась после ввода пароля")
    raise TimeoutError("Окно «Авторизация» не появилось")


def click(window, x, y):
    xdo("mousemove", "--window", window, str(x), str(y), "click", "1")
    time.sleep(0.15)


def type_value(value):
    xdo("type", "--delay", "35", "--file", "-", text=value)


def run_login(config):
    validate(config, "FB_USER", "FB_PASS", "IMAP_HOST", "IMAP_USER", "IMAP_PASS")
    Path("client").mkdir(exist_ok=True)
    jars = RELEASE / "jars"
    classpath = ":".join(str(jars / path) for path in ("WebClient.jar", "lib/*", "compat/*"))
    proc = subprocess.Popen([
        str(RELEASE / "java"), "--module-path", "/usr/share/openjfx/lib", "--add-modules",
        "javafx.controls,javafx.fxml,javafx.web,javafx.swing,javafx.graphics",
        "-Dfile.encoding=UTF-8", "-Xmx1G", "-cp", classpath, "ru.farmnet.webclient.WebClient",
    ])
    try:
        window, _, height = auth_window(proc, 40)
        xdo("windowfocus", window)
        for y, value in ((36, config["FB_USER"]), (75, config["FB_PASS"])):
            click(window, 260, y)
            xdo("key", "ctrl+a", "BackSpace")
            type_value(value)
        xdo("key", "Return")

        window, width, expanded_height = auth_window(proc, 12, height + 10)
        xdo("windowfocus", window)
        coordinates = (
            ("FB_EMAIL_DX", int(width * 0.36)), ("FB_EMAIL_DY", int(expanded_height * 0.72)),
            ("FB_CODE_DX", int(width * 0.65)), ("FB_CODE_DY", int(expanded_height * 0.56)),
        )
        email_x, email_y, code_x, code_y = (int(config.get(key) or value) for key, value in coordinates)
        since = time.time()
        click(window, email_x, email_y)
        print("Запрошен код по E-Mail, ожидаю письмо.")
        code = fetch_confirm_code(config, since)
        click(window, code_x, code_y)
        type_value(code)
        xdo("key", "Return")
        print("Код передан клиенту. Закрываю клиент через 15–25 секунд.")
        time.sleep(random.uniform(15, 25))
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def main():
    args = sys.argv[1:]
    if args in ([], ["help"], ["--help"]):
        print(
            "farmbazis-ctl config          — настроить WebClient, почту и время автозапуска\n"
            "farmbazis-ctl set-time 08:55 или 08:55-09:07 — задать время или интервал по серверу\n"
            "farmbazis-ctl set-time default — вернуть интервал 08:15–08:50\n"
            "farmbazis-ctl calendar [ГГГГ-ММ-ДД] — проверить день по календарю\n"
            "farmbazis-ctl test-imap       — проверить подключение к INBOX\n"
            "farmbazis-ctl run-now         — запустить один вход через systemd\n"
            "farmbazis-ctl status          — показать таймер и журнал запусков\n"
            "farmbazis-ctl restart         — перезапустить расписание"
        )
        return
    if args == ["--login"]:
        path = Path(os.environ["CREDENTIALS_DIRECTORY"]) / ENV_PATH.name
        run_login(read_config(path))
        return
    if args == ["--check-calendar"]:
        day = date.today()
        if not is_workday(day):
            print(f"Автозапуск пропущен. {day:%d.%m.%Y} — выходной по календарю.")
            sys.exit(1)
        return
    if args[:1] == ["calendar"] and len(args) <= 2:
        day = parse_date(args[1]) if len(args) == 2 else date.today()
        day_type = "рабочий день" if is_workday(day) else "выходной"
        print(f"{day:%d.%m.%Y} — {day_type} по календарю автозапуска")
        return
    if args == ["status"]:
        try:
            schedule = read_schedule()
        except PermissionError:
            print("Время автозапуска можно посмотреть через sudo farmbazis-ctl status.", flush=True)
        else:
            print(f"Время автозапуска: {format_schedule(schedule)} по времени сервера.", flush=True)
        subprocess.run(["systemctl", "list-timers", "--all", "--no-pager", TIMER], check=True)
        subprocess.run(["journalctl", "--unit", SCHEDULED, "--unit", SERVICE, "--no-pager", "-n", "15"], check=True)
        return
    if os.geteuid() != 0:
        raise ValueError("Запустите команду через sudo")
    if args == ["--init-config"]:
        if not ENV_PATH.exists():
            write_config(DEFAULTS)
        if not CALENDAR_PATH.exists():
            write_text_atomically(
                CALENDAR_PATH,
                "# Дополнительные правила автозапуска. Даты в формате ГГГГ-ММ-ДД.\n"
                "# off 2027-07-12..2027-07-16\n"
                "# work 2027-07-17\n",
                0o644,
            )
    elif args == ["--check-config"]:
        validate(read_config(), "FB_USER", "FB_PASS", "IMAP_HOST", "IMAP_USER", "IMAP_PASS")
    elif args == ["--configure-only"]:
        configure()
    elif args in (["config"], ["set"], ["creds"]):
        configure()
        subprocess.run(["systemctl", "enable", TIMER], check=True)
        subprocess.run(["systemctl", "restart", TIMER], check=True)
    elif args[:1] == ["set-time"] and len(args) == 2:
        schedule = parse_schedule(args[1].strip())
        save_schedule(schedule)
        subprocess.run(["systemctl", "daemon-reload"], check=True)
        subprocess.run(["systemctl", "try-restart", TIMER], check=True)
        print(f"Время автозапуска: {format_schedule(schedule)} по времени сервера.")
    elif args == ["test-imap"]:
        with open_imap(read_config()):
            print("IMAP OK. Папка INBOX доступна.")
    elif args == ["run-now"]:
        validate(read_config(), "FB_USER", "FB_PASS", "IMAP_HOST", "IMAP_USER", "IMAP_PASS")
        subprocess.run(["systemctl", "start", SERVICE], check=True)
        print(f"Запуск завершён. Журнал: sudo journalctl -u {SERVICE} -n 25 --no-pager")
    elif args == ["restart"]:
        subprocess.run(["systemctl", "restart", TIMER], check=True)
    else:
        raise ValueError("Неизвестная команда. Список: farmbazis-ctl --help")


try:
    main()
except (EOFError, KeyboardInterrupt):
    sys.exit("Настройка прервана")
except imaplib.IMAP4.error:
    sys.exit("Ошибка IMAP. Проверьте, что IMAP включён, и укажите действующий пароль приложения.")
except subprocess.CalledProcessError as exc:
    sys.exit(f"Команда {exc.cmd[0]} завершилась с ошибкой (код {exc.returncode})")
except subprocess.TimeoutExpired as exc:
    sys.exit(f"Истекло время ожидания команды {exc.cmd[0]}")
except (ValueError, OSError, RuntimeError) as exc:
    sys.exit(f"Ошибка: {exc}")
RUNTIME_PY
}

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    --check-downloads)
        [[ $# == 1 ]] || fail "Укажите только --check-downloads"
        command -v python3 >/dev/null || fail "Установите python3 для проверки загрузок"
        stage="$(mktemp -d)"
        step=загрузка
        download_release "$stage"
        exit 0
        ;;
    ""|--no-config)
        [[ $# -le 1 ]] || fail "Список параметров: --help"
        ;;
    *)
        fail "Неизвестный параметр. Список: --help"
        ;;
esac

[[ $EUID -eq 0 ]] || fail "Запустите через sudo bash install_farmbazis.sh"
command -v apt-get >/dev/null || fail "Нужен Linux с apt (Debian или Ubuntu)"
command -v flock >/dev/null || fail "Нужен flock из util-linux"
systemd_version="$(systemctl show --property=Version --value)" || fail "Нужен запущенный systemd"
[[ "$systemd_version" =~ ^([0-9]+) && ${BASH_REMATCH[1]} -ge 247 ]] \
    || fail "Нужен systemd версии 247 или новее"
exec 9>/run/lock/farmbazis-install.lock
flock -n 9 || fail "Установщик FarmBazis уже запущен"

configure_now=false
if [[ ${1:-} != --no-config ]]; then
    [[ -t 0 ]] || fail "Откройте терминал для настройки или передайте --no-config"
    while true; do
        read -r -p "Настроить WebClient, почту и время автозапуска после установки? [Д/н] " answer
        case "$answer" in
            ""|д|Д|да|Да|y|Y|yes) configure_now=true; break ;;
            н|Н|нет|Нет|n|N|no) break ;;
            *) printf 'Введите Д или Н.\n' ;;
        esac
    done
fi

[[ ! -L "$ENV_FILE" && ( ! -e "$ENV_FILE" || -f "$ENV_FILE" ) ]] \
    || fail "$ENV_FILE должен быть обычным файлом"
[[ ! -e "$APP_DIR/current" || -L "$APP_DIR/current" ]] \
    || fail "$APP_DIR/current должен быть ссылкой на выпуск"

step=пакеты
packages=(ca-certificates python3 xvfb xauth xdotool openjfx)
export DEBIAN_FRONTEND=noninteractive
printf 'Проверяю пакеты apt\n'
apt-get -o Acquire::Retries=3 --error-on=any update
if [[ -z "${JAVA_BIN:-}" ]]; then
    candidate="$(LC_ALL=C apt-cache policy openjdk-21-jre | awk '/Candidate:/ { print $2 }')"
    [[ -n "$candidate" && "$candidate" != "(none)" ]] \
        || fail "Нет пакета openjdk-21-jre. Установите Java 21 и передайте sudo env JAVA_BIN=/путь/к/bin/java bash install_farmbazis.sh."
    packages+=(openjdk-21-jre)
    JAVA_BIN="/usr/lib/jvm/java-21-openjdk-$(dpkg --print-architecture)/bin/java"
fi
apt-get -o Acquire::Retries=3 install -y "${packages[@]}"
[[ "$JAVA_BIN" = /* && -x "$JAVA_BIN" ]] || fail "JAVA_BIN должен указывать на исполняемый файл Java 21"
java_version="$("$JAVA_BIN" -XshowSettings:properties -version 2>&1)"
[[ "$java_version" =~ java\.specification\.version[[:space:]]*=[[:space:]]*21([[:space:]]|$) ]] \
    || fail "Выбранный JAVA_BIN не относится к Java 21"
[[ -r "$JFX_PATH/javafx.controls.jar" ]] || fail "Не найдены модули JavaFX в $JFX_PATH"

step=загрузка
install -d -m 0755 "$APP_DIR/releases"
stage="$(mktemp -d "$APP_DIR/releases/.install.XXXXXXXX")"
mkdir "$stage/release"
download_release "$stage/release"
write_runtime "$stage/release"
ln -s -- "$JAVA_BIN" "$stage/release/java"

step="проверка Java и systemd"
if ! id -u "$RUN_USER" >/dev/null 2>&1; then
    useradd --system --user-group --home-dir /var/lib/farmbazis --no-create-home --shell /usr/sbin/nologin "$RUN_USER"
fi
chmod 0755 "$stage"
jars="$stage/release/jars"
xvfb_log="$stage/xvfb.log"
install -o "$RUN_USER" -m 0600 /dev/null "$xvfb_log"
if ! runuser -u "$RUN_USER" -- /usr/bin/xvfb-run \
    -a -e "$xvfb_log" -s "-screen 0 1280x720x24 -nolisten tcp" \
    "$JAVA_BIN" --module-path "$JFX_PATH" --add-modules "$JFX_MODULES" \
    --dry-run -cp "$jars/WebClient.jar:$jars/lib/*:$jars/compat/*" "$MAIN_CLASS"; then
    cat "$xvfb_log" >&2
    fail "Проверка Xvfb или Java не прошла"
fi

cat > "$stage/$SERVICE_NAME" <<'SERVICE'
[Unit]
Description=FarmBazis WebClient login
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
User=farmbazis
StateDirectory=farmbazis
StateDirectoryMode=0750
WorkingDirectory=/var/lib/farmbazis
Environment=HOME=/var/lib/farmbazis
LoadCredential=farmbazis.env:/etc/farmbazis.env
UMask=0077
NoNewPrivileges=true
TimeoutStartSec=4min
ExecStart=/usr/bin/xvfb-run -a -e /var/lib/farmbazis/xvfb.log -s "-screen 0 1280x720x24 -nolisten tcp" /usr/bin/python3 -u /opt/farmbazis/current/farmbazis.py --login
SERVICE

cat > "$stage/$SCHEDULED_NAME" <<'SCHEDULED'
[Unit]
Description=FarmBazis WebClient scheduled login calendar check

[Service]
Type=oneshot
ExecCondition=/usr/bin/python3 -u /opt/farmbazis/current/farmbazis.py --check-calendar
ExecStart=/usr/bin/systemctl --no-block start farmbazis-autologin.service
SCHEDULED

cat > "$stage/$TIMER_NAME" <<'TIMER'
[Unit]
Description=FarmBazis WebClient login schedule

[Timer]
OnCalendar=*-*-* 08:15:00
RandomizedDelaySec=35min
AccuracySec=1s
Persistent=false
Unit=farmbazis-autologin-scheduled.service

[Install]
WantedBy=timers.target
TIMER

systemd-analyze verify "$stage/$SERVICE_NAME" "$stage/$SCHEDULED_NAME" "$stage/$TIMER_NAME"

step=настройка
umask 077
runtime="$stage/release/farmbazis.py"
python3 "$runtime" --init-config
chown root:root "$ENV_FILE"
chmod 0600 "$ENV_FILE"
if "$configure_now"; then
    python3 "$runtime" --configure-only
fi

step=развёртывание
umask 022
enable_timer="$configure_now"
if systemctl is-enabled --quiet "$TIMER_NAME" 2>/dev/null || systemctl is-active --quiet "$TIMER_NAME"; then
    enable_timer=true
fi
if [[ ! -L "$APP_DIR/current" && -f "$SYSTEMD_DIR/$SERVICE_NAME" ]]; then
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        enable_timer=true
        systemctl stop "$SERVICE_NAME"
    fi
    if systemctl is-enabled --quiet "$SERVICE_NAME"; then
        enable_timer=true
        systemctl disable "$SERVICE_NAME"
    fi
fi

release="$(date -u +%Y%m%dT%H%M%SZ)-${stage##*.}"
mv -T -- "$stage/release" "$APP_DIR/releases/$release"
ln -s -- "releases/$release" "$stage/current"
install -m 0644 "$stage/$SERVICE_NAME" "$stage/$SCHEDULED_NAME" "$stage/$TIMER_NAME" "$SYSTEMD_DIR/"
cat > "$stage/farmbazis-ctl" <<'CTL'
#!/bin/sh
exec /usr/bin/python3 /opt/farmbazis/current/farmbazis.py "$@"
CTL
install -D -m 0755 "$stage/farmbazis-ctl" /usr/local/bin/farmbazis-ctl
mv -Tf -- "$stage/current" "$APP_DIR/current"

if "$enable_timer" && python3 "$APP_DIR/current/farmbazis.py" --check-config; then
    systemctl --no-reload enable "$TIMER_NAME"
    systemctl daemon-reload
    systemctl restart "$TIMER_NAME"
    printf 'Готово. Расписание включено. Проверка: sudo farmbazis-ctl test-imap\n'
else
    systemctl daemon-reload
    if systemctl is-active --quiet "$TIMER_NAME" || systemctl is-enabled --quiet "$TIMER_NAME" 2>/dev/null; then
        systemctl disable --now "$TIMER_NAME"
    fi
    printf 'Готово. Чтобы ввести настройки и включить расписание: sudo farmbazis-ctl config\n'
fi
