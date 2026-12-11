# Автовход в FarmBazis WebClient

Установщик разворачивает WebClient на Linux-сервере без графического рабочего стола. Служба открывает клиент через Xvfb, получает код подтверждения через IMAP и закрывает клиент через 15–25 секунд после ввода кода. Исходный сценарий проверен с почтой Rambler.

## Требования

- Debian 13 или Ubuntu 24.04 с работающим systemd и пакетами Java 21 и OpenJFX в apt. В Ubuntu пакет OpenJFX находится в репозитории Universe.
- Для Debian 12 с отдельно установленной Java 21 передайте её путь командой `sudo env JAVA_BIN=/путь/к/bin/java bash install_farmbazis.sh`.
- Git для клонирования, доступ к GitHub, репозиториям apt, `office.farmbazis.ru`, Maven Central и вашему IMAP-серверу.

## Установка

Для установки и управления службой нужны права root. Из обычной учётной записи используйте `sudo`.

```bash
git clone --branch main https://github.com/destroxzz/install_wc.git
cd install_wc
sudo bash install_farmbazis.sh
```

Установщик предложит настроить WebClient и почту. Введите телефон или логин WebClient, пароль, адрес почты и пароль приложения для IMAP. На новой машине эти поля пустые, ввод паролей скрыт. Для Rambler оставьте `imap.rambler.ru` и порт `993`. Включите доступ по IMAP и создайте пароль приложения в настройках почты, если он ещё не выпущен.

При установке без вопросов используйте `sudo bash install_farmbazis.sh --no-config`. Чтобы ввести или изменить данные позже и включить расписание, выполните `sudo farmbazis-ctl config`. Параметры хранятся на сервере в `/etc/farmbazis.env` с правами `0600`.

## Проверка и управление

```bash
sudo farmbazis-ctl test-imap
sudo farmbazis-ctl run-now
sudo farmbazis-ctl status
```

`test-imap` проверяет подключение и доступ к папке INBOX. `run-now` запускает один сеанс через systemd. Этапы запуска видны в журнале.

```bash
sudo journalctl -u farmbazis-autologin.service -n 50 --no-pager
```

Автозапуск работает по будням с 08:15 до 08:50 по времени сервера. Для остановки расписания используйте `sudo systemctl disable --now farmbazis-autologin.timer`. Для включения используйте `sudo systemctl enable --now farmbazis-autologin.timer`.

## Обновление

Выполните из каталога репозитория.

```bash
git pull --ff-only origin main
sudo bash install_farmbazis.sh --no-config
```

Установщик использует существующие настройки и сохраняет состояние расписания. Перед переключением `/opt/farmbazis/current` он проверяет загрузки, запуск Xvfb и загрузку класса WebClient в Java. Если загрузка прервётся, служба продолжит использовать текущий выпуск. Данные нового сеанса клиента хранятся в `/var/lib/farmbazis`.

## Если установка прервалась

| Этап | Что проверить |
| --- | --- |
| GitHub | `git ls-remote https://github.com/destroxzz/install_wc.git refs/heads/main` должен вернуть хеш ветки. При ошибке DNS или TLS проверьте сеть и системные сертификаты на сервере. |
| Пакеты apt | При отсутствии `openjdk-21-jre` укажите путь к установленной Java 21 через `JAVA_BIN`. При отсутствии `openjfx` проверьте источники apt. |
| JNLP и JAR | Из каталога клона запустите `bash install_farmbazis.sh --check-downloads`. Команда проверит загрузки с FarmBazis и Maven Central. Для неё достаточно Python 3 и системных сертификатов. |
| Почта | Запустите `sudo farmbazis-ctl test-imap`. Проверьте адрес почты, пароль приложения, доступ по IMAP и получение письма с кодом. |
| Служба | Если окно «Авторизация» не найдено, проверьте журнал службы и файл `/var/lib/farmbazis/xvfb.log`. |
