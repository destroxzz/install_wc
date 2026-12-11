# install_wc
Автомат коннекта в веб

VDS/VPS OC Debian 12, Debian 13 (проверено), Ubuntu

1. **Запустите установщик:**
```bash
bash /root/install_farmbazis.sh

```


*Проверка:* В конце выводится `Готово!` и `Скачано JAR из JNLP: ... (основной: /opt/farmbazis/jars/WebClient.jar)`.
2. **Укажите логин/пароль веб-клиента и почту/пароль приложения IMAP:**
```bash
farmbazis-ctl config

```


*Проверка:* Скрипт сохранит значения в `/etc/farmbazis.env` и перезапустит службу.
3. **Проверьте почту и тестовый запуск:**
```bash
farmbazis-ctl test-imap
farmbazis-ctl run-now

```


*Проверка:* `test-imap` выведет `IMAP OK`, а `run-now` пройдёт оба шага авторизации, введёт код из письма и закроет клиент через 15–25 секунд.

Если при разборе `WebClient.jnlp` на новом сервере окажется, что главный JAR называется иначе или лежит в другом теге — покажите вывод `cat /opt/farmbazis/WebClient.jnlp`, сразу поправим разбор в установщике.


/////////////////////////////////////

Стек:

Установщик ставит минимальный набор для запуска JavaFX-клиента без монитора и автоматического чтения 5-значных кодов из почты.

Java и интерфейс: openjdk-21-jre и openjfx для запуска Java-клиента и его окон

Виртуальный экран и клики: xvfb (виртуальный дисплей :99), xdotool (нажатия клавиш и клики), x11-utils и imagemagick (проверка окна и скриншоты при отладке)

Сеть и утилиты: curl, ca-certificates и python3 (из стандартной библиотеки python3 используются imaplib, email и re)

Библиотеки JAXB: jaxb-api, jaxb-runtime, istack-commons-runtime и jakarta.activation — кладутся в /opt/farmbazis/jars/lib/, чтобы клиент не падал на Java 21 при формировании кода авторизации

Клиент FarmBazis: скачивается из WebClient.jnlp в /opt/farmbazis/jars/ (основной WebClient.jar и зависимости)

Скрипты и служба: /opt/farmbazis/farmbazis_autologin.py (логика входа, почты и буднего расписания), /usr/local/bin/farmbazis-ctl (смена логина, пароля и почты), /etc/farmbazis.env (конфиг с правами 600) и systemd-сервис farmbazis-autologin.service

Почта:

Проверено на почте rambler.ru
Но в самой почте в личном кабинете в разедел Настройки - Безопасность, включить "Доступ к почтовому ящику с помощью почтовых клиентов", сгенерировать пароль и сохранить его, он нужен для алгоритма, который будет ходить на почту и забирать пароль авторизации. Основной пароль использовать не надо.

IMAP
Сервер imap.rambler.ru
порт 993
Пароль приложений из ЛК рамблер.

Можно использовать и другую почту, но без двойной аутентификации и всяких подтверждений в приложении, mail не подойдет в этом плане, Gmail скорее всего тоже.

//////////////////////////////////////

Удаление

systemctl stop farmbazis-autologin.service 2>/dev/null || true
systemctl disable farmbazis-autologin.service 2>/dev/null || true
pkill -f "ru.farmnet.webclient.WebClient" 2>/dev/null || true
pkill -f "farmbazis_autologin.py" 2>/dev/null || true

rm -rf /opt/farmbazis
rm -f /etc/systemd/system/farmbazis-autologin.service
rm -f /usr/local/bin/farmbazis-ctl
rm -f /etc/farmbazis.env
rm -f /tmp/webclient_autologin.log /tmp/after_enter.png /tmp/step2_after_email.png
systemctl daemon-reload

Проверка 

ls -la /opt/farmbazis /etc/farmbazis.env /usr/local/bin/farmbazis-ctl 2>/dev/null ничего не выводит — старые файлы удалены.
