# Автоматическая установка Zabbix + Grafana (Debian 13)

Скрипт полностью автоматизирует экзаменационное задание: ставит и настраивает
Zabbix Server + Agent + PostgreSQL + Apache, ставит Grafana, подключает плагин
Zabbix, создаёт Data Source и дашборд `Exam_Dashboard_<Фамилия>` с живым
графиком CPU.

## Состав

| Файл | Назначение |
|------|------------|
| `exam_zabbix_grafana.sh` | Основной скрипт установки и настройки (запуск от `root`). |
| `check_exam.sh` | Быстрая проверка готовности стенда (службы, ZBX, Data Source, дашборд). |

## Требования

- Чистая **Debian 13 (trixie)**, архитектура amd64/arm64.
- Права `root` (или `sudo`).
- Доступ в интернет (репозитории Debian, `repo.zabbix.com`,
  `apt.grafana.com` или `dl.grafana.com` и `api.github.com` для установки
  Grafana, `grafana.com` для плагина).
- Свободные порты `80`, `3000`, `10050`, `10051`.
- Время установки: примерно 5–10 минут.

## Запуск

Скопируйте папку со скриптами на сервер Debian 13 (например, через `scp`) и
выполните:

```bash
cd zabbix-grafana-exam
chmod +x exam_zabbix_grafana.sh check_exam.sh

# вариант 1 — фамилия аргументом
sudo bash exam_zabbix_grafana.sh Ivanov

# вариант 2 — фамилия через переменную окружения
sudo SURNAME=Ivanov bash exam_zabbix_grafana.sh

# вариант 3 — без аргумента (спросит интерактивно; без TTY будет "Student")
sudo bash exam_zabbix_grafana.sh
```

Фамилия подставляется в название дашборда: `Exam_Dashboard_<Фамилия>`
(кириллица тоже поддерживается: `sudo bash exam_zabbix_grafana.sh Иванов`).

Если скрипт запущен не от root, он сам перезапустится через `sudo`.

## Что делает скрипт

### Блок 1 (40 б.) — Zabbix + PostgreSQL + Apache

1. Подключает официальный репозиторий Zabbix 7.0 LTS для Debian 13
   (`zabbix-release_latest_7.0+debian13_all.deb`).
2. Устанавливает `zabbix-server-pgsql`, `zabbix-frontend-php`,
   `zabbix-apache-conf`, `zabbix-sql-scripts`, `zabbix-agent`, PostgreSQL,
   Apache и PHP-модули. Пакет `zabbix-sql-scripts` обязателен: именно он
   содержит `/usr/share/zabbix-sql-scripts/postgresql/server.sql.gz`.
3. Создаёт роль PostgreSQL `zabbix` (пароль `zabbix`) и базу `zabbix`,
   импортирует начальную схему `server.sql.gz`. При повторном запуске импорт
   пропускается, если схема уже есть.
4. В `/etc/zabbix/zabbix_server.conf` прописывает `DBHost=127.0.0.1`,
   `DBName=zabbix`, `DBUser=zabbix`, `DBPassword=zabbix`, `StartPollers=5`.
5. В `/etc/zabbix/zabbix_agentd.conf` прописывает `Server=127.0.0.1`,
   `ServerActive=127.0.0.1`, `Hostname=Debian13-Exam`.
6. Генерирует `/etc/zabbix/web/zabbix.conf.php` — веб-мастер первичной
   настройки не потребуется.
7. Включает конфигурацию Apache для `/zabbix`, добавляет службы
   `postgresql`, `apache2`, `zabbix-server`, `zabbix-agent` в автозагрузку и
   запускает их.
8. Через Zabbix API переименовывает стандартный хост «Zabbix server» в
   `Debian13-Exam` (группа `Zabbix servers`, agent-интерфейс `127.0.0.1:10050`),
   ждёт зелёный статус ZBX и первые данные элемента «CPU utilization».

### Блок 2 (20 б.) — Grafana

1. Подключает официальный репозиторий Grafana (`apt.grafana.com`, ключ в
   `/etc/apt/keyrings/grafana.gpg`).
2. Если `apt.grafana.com` недоступен (например, HTTP 403) или не удалось
   обновить индекс пакетов, скрипт автоматически переходит на запасной
   способ: скачивает официальный `.deb` Grafana с `dl.grafana.com`
   (версия из GitHub Releases, иначе `13.4.0`; архитектура через
   `dpkg --print-architecture`; если скачать последнюю версию не удалось —
   запасная `13.4.0`), сверяет SHA-256 с опубликованным `.sha256` и
   устанавливает через `apt-get install -y <файл>.deb`.
3. Устанавливает пакет `grafana` (или `.deb`), добавляет `grafana-server`
   в автозагрузку, запускает и ждёт ответа
   `http://127.0.0.1:3000/api/health`.

### Блок 3 (25 б.) — Интеграция Zabbix и Grafana

1. Ставит плагин `alexanderzobnin-zabbix-app` через `grafana cli plugins install`.
2. Включает плагин через Grafana API.
3. Создаёт (или обновляет) Data Source «Zabbix»:
   - URL: `http://127.0.0.1/zabbix/api_jsonrpc.php`
   - Username: `Admin`, Password: `zabbix`
   - проверяет health-check («Data source is working») и тестовым запросом
     через `/api/ds/query` убеждается, что приходят точки CPU.

### Блок 4 (15 б.) — Дашборд

1. Создаёт (или перезаписывает) дашборд `Exam_Dashboard_<Фамилия>`
   (`uid=exam-dashboard`, автообновление `10s`, диапазон `now-15m .. now`).
2. Панель **Time series** «CPU utilization — Debian13-Exam»:
   - Group: `Zabbix servers`
   - Host: `Debian13-Exam`
   - Item: `CPU utilization` (ключ `system.cpu.util`)
   - единицы: проценты, шкала 0–100.

## После установки

Скрипт напечатает итоговые адреса (IP берётся из `hostname -I`):

| Что | Адрес | Логин / пароль |
|-----|-------|----------------|
| Zabbix Web UI | `http://<IP>/zabbix` | `Admin` / `zabbix` |
| Grafana Web UI | `http://<IP>:3000` | `admin` / `admin` |
| Дашборд | `http://<IP>:3000/d/exam-dashboard` | — |

- При первом входе Grafana может предложить сменить пароль `admin/admin` —
  можно нажать **Skip** (или сменить, тогда передайте новый пароль скрипту
  через `GRAFANA_PASS=...`).
- Полный лог установки: `/var/log/exam-zabbix-grafana-install.log`.

## Проверка для сдачи

Автоматически:

```bash
sudo bash check_exam.sh
```

Вручную:

```bash
systemctl status zabbix-server zabbix-agent grafana-server
```

Все три службы должны быть `active (running)`. Затем:

1. Открыть `http://<IP>/zabbix` → **Monitoring → Hosts**: хост
   `Debian13-Exam` в группе `Zabbix servers` с зелёным значком **ZBX**.
2. Открыть `http://<IP>:3000` → **Connections → Data sources → Zabbix**:
   URL `http://127.0.0.1/zabbix/api_jsonrpc.php`, пользователь `Admin`;
   кнопка **Save & test** → «Data source is working».
3. Открыть дашборд `Exam_Dashboard_<Фамилия>` — на панели **Time series**
   должен идти живой график CPU (обновляется каждые 10 секунд).

## Повторный запуск и изменение параметров

Скрипт идемпотентен: повторный запуск обновляет конфиги, Data Source и
дашборд, не ломая уже настроенную систему.

Пересоздать дашборд с другой фамилией:

```bash
sudo bash exam_zabbix_grafana.sh Петров
# или
sudo SURNAME=Petrov bash exam_zabbix_grafana.sh
```

Дополнительные переменные окружения (значения по умолчанию в скобках):

| Переменная | Назначение |
|------------|------------|
| `SURNAME` | Фамилия в имени дашборда (иначе аргумент или `Student`). |
| `ZABBIX_VERSION` (`7.0`) | Версия Zabbix из официального репозитория (например, `7.4`). |
| `ZABBIX_HOST` (`Debian13-Exam`) | Имя хоста в Zabbix и `Hostname` агента. |
| `ZABBIX_GROUP` (`Zabbix servers`) | Группа хоста в Zabbix. |
| `ZABBIX_ITEM` (`CPU utilization`) | Имя элемента данных для панели. |
| `DB_NAME` / `DB_USER` / `DB_PASS` (`zabbix`) | Параметры PostgreSQL. |
| `ZBX_ADMIN_USER` / `ZBX_ADMIN_PASS` (`Admin` / `zabbix`) | Учётные данные Zabbix API. |
| `GRAFANA_USER` / `GRAFANA_PASS` (`admin` / `admin`) | Учётные данные Grafana API. |
| `GRAFANA_DS_NAME` (`Zabbix`) | Имя Data Source в Grafana. |
| `GRAFANA_PLUGIN` (`alexanderzobnin-zabbix-app`) | ID плагина Zabbix для Grafana. |
| `GRAFANA_VERSION` (пусто = latest) | Версия Grafana для запасной установки из `.deb` (например, `13.4.0`); если пусто — берётся последний релиз с GitHub, при сбое — `13.4.0`. |
| `GRAFANA_DEB_URL` (пусто) | Прямой URL `.deb` Grafana (переопределяет версию и зеркало). |
| `FORCE=1` | Продолжить на ОС, отличной от Debian 13 (trixie). |

Пример: `sudo ZABBIX_VERSION=7.4 SURNAME=Ivanov bash exam_zabbix_grafana.sh`.

## Если что-то пошло не так

- Смотрите лог: `tail -n 100 /var/log/exam-zabbix-grafana-install.log`.
- Журналы служб: `journalctl -u zabbix-server -n 50`,
  `journalctl -u zabbix-agent -n 50`, `journalctl -u grafana-server -n 50`.
- Если Grafana не пускает по `admin/admin` (пароль был изменён ранее):
  `sudo -u grafana grafana cli admin reset-admin-password admin`,
  затем повторите запуск с `GRAFANA_PASS=admin`.
- Если служба Zabbix не стартует — проверьте подключение к БД:
  `PGPASSWORD=zabbix psql -h 127.0.0.1 -U zabbix -d zabbix -c 'select count(*) from hosts;'`.
- Если график пуст первые 1–2 минуты — это нормально: агенту нужно время на
  первые проверки; скрипт уже запрашивает немедленную проверку элемента
  «CPU utilization» и ждёт появления данных.
- Если на сервере включён `ufw`, скрипт сам откроет порты 80, 3000, 10050,
  10051/tcp.

## Ограничения и примечания

- Скрипт написан под чистую Debian 13 (trixie); на других ОС запуск возможен
  только с `FORCE=1` и не гарантируется.
- Нужен доступ в интернет на момент установки.
- Проверка на реальном сервере Debian 13 не выполнялась (разработка велась в
  среде Windows); синтаксис bash и Python проверен, логика интеграции
  протестирована на mock-сервере Zabbix/Grafana API.
