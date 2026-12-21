#!/usr/bin/env bash
# ============================================================================
#  Автоматическая установка и настройка стека Zabbix + Grafana (Debian 13)
# ----------------------------------------------------------------------------
#  Что делает скрипт:
#   Блок 1 (40 б.): репозиторий Zabbix, zabbix-server-pgsql, zabbix-frontend-php,
#                   zabbix-apache-conf, zabbix-agent; PostgreSQL + импорт схемы;
#                   zabbix_server.conf (БД, StartPollers=5); zabbix_agentd.conf
#                   (Server/ServerActive=127.0.0.1, Hostname=Debian13-Exam);
#                   автозагрузка служб; переименование хоста "Zabbix server"
#                   в "Debian13-Exam" через Zabbix API; проверка ZBX.
#   Блок 2 (20 б.): официальный репозиторий Grafana, пакет grafana,
#                   служба grafana-server в автозагрузке.
#   Блок 3 (25 б.): плагин alexanderzobnin-zabbix-app через grafana cli,
#                   включение плагина, Data Source "Zabbix" + проверка.
#   Блок 4 (15 б.): дашборд Exam_Dashboard_<Фамилия> с панелью Time series
#                   (CPU utilization, группа Zabbix servers, хост Debian13-Exam).
#
#  Запуск (от root):
#     sudo bash exam_zabbix_grafana.sh Иванов
#  или:
#     sudo SURNAME=Ivanov bash exam_zabbix_grafana.sh
#
#  Скрипт идемпотентен: повторный запуск не ломает уже настроенную систему.
# ============================================================================
set -Eeuo pipefail

# ----------------------------- Параметры ------------------------------------
ZABBIX_VERSION="${ZABBIX_VERSION:-7.0}"          # 7.0 LTS (Debian 13 поддерживается)
ZABBIX_HOST="${ZABBIX_HOST:-Debian13-Exam}"
ZABBIX_GROUP="${ZABBIX_GROUP:-Zabbix servers}"
ZABBIX_ITEM="${ZABBIX_ITEM:-CPU utilization}"
DB_NAME="${DB_NAME:-zabbix}"
DB_USER="${DB_USER:-zabbix}"
DB_PASS="${DB_PASS:-zabbix}"
ZBX_ADMIN_USER="${ZBX_ADMIN_USER:-Admin}"
ZBX_ADMIN_PASS="${ZBX_ADMIN_PASS:-zabbix}"
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASS="${GRAFANA_PASS:-admin}"
GRAFANA_PLUGIN="${GRAFANA_PLUGIN:-alexanderzobnin-zabbix-app}"
GRAFANA_DS_NAME="${GRAFANA_DS_NAME:-Zabbix}"
GRAFANA_VERSION="${GRAFANA_VERSION:-}"          # версия для запасной установки .deb (иначе — latest)
GRAFANA_DEB_URL="${GRAFANA_DEB_URL:-}"          # прямой URL .deb (необязательно)
SURNAME="${1:-${SURNAME:-}}"
LOG_FILE="${LOG_FILE:-/var/log/exam-zabbix-grafana-install.log}"
TMP_DEB=""
TMP_GRAFANA_DEB=""

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export PYTHONUTF8=1
export PYTHONIOENCODING=utf-8

# ----------------------------- Утилиты --------------------------------------
if [[ $EUID -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        SCRIPT_PATH="$(readlink -f "$0")"
        echo "Требуются права root — перезапуск через sudo..."
        exec sudo -E bash "$SCRIPT_PATH" "$@"
    fi
    echo "ОШИБКА: запустите скрипт от root: sudo bash $0" >&2
    exit 1
fi

# Логирование всего вывода в файл (удобно для разбора ошибок).
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

cleanup() {
    local f
    for f in "$TMP_DEB" "$TMP_GRAFANA_DEB"; do
        if [[ -n "$f" && -f "$f" ]]; then rm -f "$f"; fi
    done
}
trap cleanup EXIT

on_error() {
    local code=$?
    echo >&2
    echo "===================================================================" >&2
    echo " ОШИБКА (код $code): команда «$BASH_COMMAND» (строка $LINENO)" >&2
    echo " Полный лог: $LOG_FILE" >&2
    echo "===================================================================" >&2
    exit "$code"
}
trap on_error ERR

step() { echo; echo "================================================================"; echo "  $*"; echo "================================================================"; }
info() { echo "[*] $*"; }
ok()   { echo "[+] $*"; }
warn() { echo "[!] $*"; }

# Установить/заменить активный параметр в плоском конфиге Zabbix.
set_zabbix_conf() {
    local file="$1" key="$2" value="$3"
    [[ -f "$file" ]] || { echo "Не найден конфиг: $file" >&2; return 1; }
    sed -i -E "/^[[:space:]]*${key}=/d" "$file"
    printf '%s=%s\n' "$key" "$value" >> "$file"
}

# Ждать, пока systemd-служба станет active (с таймаутом).
wait_service_active() {
    local svc="$1" timeout="${2:-30}" i
    for ((i = 1; i <= timeout; i++)); do
        systemctl is-active --quiet "$svc" && return 0
        sleep 1
    done
    return 1
}

show_service_failure() {
    local svc="$1"
    echo "--- journalctl -u ${svc} (последние 40 строк) ---" >&2
    journalctl -u "$svc" -n 40 --no-pager >&2 || true
}

# ----------------------------- Проверка ОС ----------------------------------
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
fi
info "ОС: ${PRETTY_NAME:-неизвестно}"
if [[ "${ID:-}" != "debian" || "${VERSION_CODENAME:-}" != "trixie" ]]; then
    warn "Скрипт рассчитан на Debian 13 (trixie). Обнаружено: ${PRETTY_NAME:-неизвестно}"
    if [[ "${FORCE:-0}" != "1" ]]; then
        if [[ -t 0 ]]; then
            read -r -p "Продолжить всё равно? [y/N] " answer || true
            [[ "${answer:-}" =~ ^[Yy]$ ]] || { echo "Отменено."; exit 1; }
        else
            echo "Для продолжения на другой ОС задайте FORCE=1" >&2
            exit 1
        fi
    fi
fi

# Фамилия для имени дашборда.
if [[ -z "$SURNAME" ]]; then
    if [[ -t 0 ]]; then
        read -r -p "Введите фамилию для названия дашборда (например, Ivanov): " SURNAME || true
    fi
fi
SURNAME="${SURNAME:-Student}"
info "Дашборд будет называться: Exam_Dashboard_${SURNAME}"

# ============================================================================
#  БЛОК 1. Установка и базовая настройка Zabbix
# ============================================================================
step "БЛОК 1/4. Установка Zabbix ${ZABBIX_VERSION} (репозиторий, пакеты, PostgreSQL)"

info "Обновление списка пакетов и установка базовых зависимостей..."
apt-get update -y
apt-get install -y \
    ca-certificates curl gnupg wget python3 \
    postgresql apache2 \
    php php-cli php-pgsql php-bcmath php-gd php-mbstring php-xml php-curl libapache2-mod-php

# --- 1.1 Официальный репозиторий Zabbix -------------------------------------
step "Блок 1.1. Подключение официального репозитория Zabbix ${ZABBIX_VERSION}"
ZBX_REPO_BASE="https://repo.zabbix.com/zabbix/${ZABBIX_VERSION}/debian/pool/main/z/zabbix-release"
TMP_DEB="$(mktemp /tmp/zabbix-release.XXXXXX.deb)"

download_zabbix_release() {
    local candidates=(
        "${ZBX_REPO_BASE}/zabbix-release_latest_${ZABBIX_VERSION}+debian13_all.deb"
        "${ZBX_REPO_BASE}/zabbix-release_latest+debian13_all.deb"
    )
    local url listing deb
    for url in "${candidates[@]}"; do
        if curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP_DEB" "$url"; then
            info "Скачан пакет репозитория: $url"
            return 0
        fi
    done
    info "Пробуем найти пакет zabbix-release для Debian 13 в листинге каталога..."
    listing="$(curl -fsSL --retry 3 --connect-timeout 20 "${ZBX_REPO_BASE}/" || true)"
    deb="$(printf '%s' "$listing" \
        | grep -oE 'zabbix-release_[^"<> ]*\+debian13_all\.deb' \
        | sort -V | tail -n1 || true)"
    if [[ -n "$deb" ]] && curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP_DEB" "${ZBX_REPO_BASE}/${deb}"; then
        info "Скачан пакет репозитория: $deb"
        return 0
    fi
    return 1
}

if ! download_zabbix_release; then
    echo "Не удалось скачать zabbix-release для Zabbix ${ZABBIX_VERSION} / Debian 13." >&2
    echo "Проверьте версию (например, ZABBIX_VERSION=7.4 или 8.0) и доступ в интернет." >&2
    exit 1
fi
dpkg -i "$TMP_DEB"
apt-get update -y

# --- 1.2 Установка пакетов Zabbix ------------------------------------------
step "Блок 1.2. Установка пакетов Zabbix (server-pgsql, frontend, apache-conf, agent)"
apt-get install -y \
    zabbix-server-pgsql \
    zabbix-frontend-php \
    zabbix-apache-conf \
    zabbix-sql-scripts \
    zabbix-agent
ok "Пакеты Zabbix установлены (включая zabbix-sql-scripts с server.sql.gz)."

# --- 1.3 PostgreSQL: роль, БД, импорт схемы --------------------------------
step "Блок 1.3. Настройка PostgreSQL (БД ${DB_NAME}, пользователь ${DB_USER})"
systemctl enable postgresql >/dev/null
systemctl start postgresql
wait_service_active postgresql 30 || { show_service_failure postgresql; exit 1; }

if [[ "$(runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'")" != "1" ]]; then
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -v pw="$DB_PASS" >/dev/null <<SQL
CREATE ROLE ${DB_USER} LOGIN PASSWORD :'pw';
SQL
    info "Создана роль PostgreSQL: ${DB_USER}"
else
    runuser -u postgres -- psql -v ON_ERROR_STOP=1 -v pw="$DB_PASS" >/dev/null <<SQL
ALTER ROLE ${DB_USER} WITH LOGIN PASSWORD :'pw';
SQL
    info "Роль PostgreSQL ${DB_USER} уже существует — пароль синхронизирован."
fi

if [[ "$(runuser -u postgres -- psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'")" != "1" ]]; then
    runuser -u postgres -- createdb -O "$DB_USER" "$DB_NAME"
    info "Создана база данных: ${DB_NAME} (владелец ${DB_USER})"
else
    info "База данных ${DB_NAME} уже существует."
fi

SCHEMA_OK="$(PGPASSWORD="$DB_PASS" psql -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -tAc \
    "SELECT to_regclass('public.users') IS NOT NULL" 2>/dev/null || true)"
if [[ "$SCHEMA_OK" != "t" ]]; then
    SCHEMA_FILE="/usr/share/zabbix-sql-scripts/postgresql/server.sql.gz"
    if [[ ! -f "$SCHEMA_FILE" ]]; then
        SCHEMA_FILE="$(find /usr/share -path '*postgresql*' -name 'server.sql.gz' 2>/dev/null | head -n1 || true)"
    fi
    [[ -n "$SCHEMA_FILE" && -f "$SCHEMA_FILE" ]] || {
        echo "Не найден файл начальной схемы server.sql.gz (пакет zabbix-sql-scripts)." >&2
        exit 1
    }
    info "Импорт начальной схемы: ${SCHEMA_FILE} (может занять 30–90 секунд)..."
    zcat "$SCHEMA_FILE" | PGPASSWORD="$DB_PASS" psql -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" \
        -v ON_ERROR_STOP=1 -q
    ok "Схема БД Zabbix импортирована."
else
    info "Схема Zabbix в БД уже присутствует — импорт пропущен."
fi

# --- 1.4 Конфигурация zabbix_server.conf ------------------------------------
step "Блок 1.4. Настройка /etc/zabbix/zabbix_server.conf"
ZBX_SERVER_CONF="/etc/zabbix/zabbix_server.conf"
set_zabbix_conf "$ZBX_SERVER_CONF" "DBHost" "127.0.0.1"
set_zabbix_conf "$ZBX_SERVER_CONF" "DBName" "$DB_NAME"
set_zabbix_conf "$ZBX_SERVER_CONF" "DBUser" "$DB_USER"
set_zabbix_conf "$ZBX_SERVER_CONF" "DBPassword" "$DB_PASS"
set_zabbix_conf "$ZBX_SERVER_CONF" "StartPollers" "5"
set_zabbix_conf "$ZBX_SERVER_CONF" "CacheSize" "128M"
ok "Параметры БД и StartPollers=5 прописаны в $ZBX_SERVER_CONF"

# --- 1.5 Конфигурация zabbix_agentd.conf ------------------------------------
step "Блок 1.5. Настройка /etc/zabbix/zabbix_agentd.conf"
ZBX_AGENT_CONF="/etc/zabbix/zabbix_agentd.conf"
set_zabbix_conf "$ZBX_AGENT_CONF" "Server" "127.0.0.1"
set_zabbix_conf "$ZBX_AGENT_CONF" "ServerActive" "127.0.0.1"
set_zabbix_conf "$ZBX_AGENT_CONF" "Hostname" "$ZABBIX_HOST"
ok "Server=127.0.0.1, ServerActive=127.0.0.1, Hostname=${ZABBIX_HOST}"

# --- 1.6 Конфигурация веб-интерфейса Zabbix --------------------------------
step "Блок 1.6. Конфигурация веб-интерфейса (/etc/zabbix/web/zabbix.conf.php)"
install -d -o www-data -g www-data -m 0755 /etc/zabbix/web
DB_PASS_PHP="${DB_PASS//\\/\\\\}"
DB_PASS_PHP="${DB_PASS_PHP//\'/\\\'}"
cat > /etc/zabbix/web/zabbix.conf.php <<PHP
<?php
// Zabbix GUI configuration file (создано экзаменационным скриптом).

\$DB['TYPE']				= 'POSTGRESQL';
\$DB['SERVER']			= '127.0.0.1';
\$DB['PORT']				= '0';
\$DB['DATABASE']			= '${DB_NAME}';
\$DB['USER']				= '${DB_USER}';
\$DB['PASSWORD']			= '${DB_PASS_PHP}';

// Schema name. Used for PostgreSQL.
\$DB['SCHEMA']			= '';

// Used for TLS connection.
\$DB['ENCRYPTION']		= false;
\$DB['KEY_FILE']			= '';
\$DB['CERT_FILE']		= '';
\$DB['CA_FILE']			= '';
\$DB['VERIFY_HOST']		= true;
\$DB['CIPHER_LIST']		= '';

// Vault configuration. Used if database credentials are stored in Vault secrets manager.
\$DB['VAULT']			= '';
\$DB['VAULT_URL']		= '';
\$DB['VAULT_PREFIX']		= '';
\$DB['VAULT_DB_PATH']	= '';
\$DB['VAULT_TOKEN']		= '';
\$DB['VAULT_CERT_FILE']	= '';
\$DB['VAULT_KEY_FILE']	= '';

// Uncomment and set to desired values to override Zabbix hostname/IP and port.
// \$ZBX_SERVER			= '';
// \$ZBX_SERVER_PORT		= '';

\$ZBX_SERVER_NAME		= '';

\$IMAGE_FORMAT_DEFAULT	= IMAGE_FORMAT_PNG;
PHP
chown www-data:www-data /etc/zabbix/web/zabbix.conf.php
chmod 640 /etc/zabbix/web/zabbix.conf.php
ok "Файл конфигурации веб-интерфейса создан (мастер первичной установки не потребуется)."

# --- 1.7 Apache: включаем конфигурацию Zabbix ------------------------------
step "Блок 1.7. Включение конфигурации Apache для /zabbix"
if [[ -f /etc/apache2/conf-available/zabbix.conf ]]; then
    a2enconf zabbix >/dev/null 2>&1 || true
elif [[ -f /etc/zabbix/apache.conf && ! -e /etc/apache2/conf-enabled/zabbix.conf ]]; then
    ln -s /etc/zabbix/apache.conf /etc/apache2/conf-enabled/zabbix.conf
fi
if command -v a2enmod >/dev/null 2>&1; then
    PHP_LOAD="$(find /etc/apache2/mods-available -maxdepth 1 -name 'php*.load' -print -quit 2>/dev/null || true)"
    if [[ -n "$PHP_LOAD" ]]; then
        PHP_MOD="$(basename "$PHP_LOAD" .load)"
        a2enmod "$PHP_MOD" >/dev/null 2>&1 || true
    fi
fi

# --- 1.8 Запуск и автозагрузка служб ---------------------------------------
step "Блок 1.8. Запуск и добавление в автозагрузку служб Zabbix/Apache/PostgreSQL"
systemctl daemon-reload
systemctl enable postgresql apache2 zabbix-server zabbix-agent >/dev/null
systemctl restart apache2
systemctl restart zabbix-agent
systemctl restart zabbix-server

for svc in postgresql apache2 zabbix-agent zabbix-server; do
    if ! wait_service_active "$svc" 30; then
        echo "Служба ${svc} не перешла в состояние active (running)." >&2
        show_service_failure "$svc"
        exit 1
    fi
    ok "Служба ${svc}: active (running)"
done

# Ждём, пока веб-интерфейс Zabbix начнёт отвечать по HTTP.
info "Ожидание доступности веб-интерфейса Zabbix (http://127.0.0.1/zabbix/)..."
ZBX_WEB_UP=0
for _ in $(seq 1 30); do
    if curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1/zabbix/index.php"; then
        ZBX_WEB_UP=1
        break
    fi
    sleep 2
done
if [[ "$ZBX_WEB_UP" != "1" ]]; then
    warn "Веб-интерфейс Zabbix пока не отвечает — проверьте Apache/PHP."
    show_service_failure apache2
else
    ok "Веб-интерфейс Zabbix доступен локально."
fi

# ============================================================================
#  БЛОК 2. Установка Grafana
# ============================================================================
step "БЛОК 2/4. Установка Grafana из официального репозитория"

install -d -m 0755 /etc/apt/keyrings
GRAFANA_REPO_READY=0
GPG_TMP="/tmp/grafana-gpg.key"
if curl -fsSL --retry 3 --connect-timeout 20 -o "$GPG_TMP" https://apt.grafana.com/gpg.key \
    && gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg < "$GPG_TMP"; then
    rm -f "$GPG_TMP"
    cat > /etc/apt/sources.list.d/grafana.list <<'EOF'
deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main
EOF
    if apt-get update -y; then
        GRAFANA_REPO_READY=1
    else
        warn "Не удалось обновить индекс пакетов из репозитория Grafana — переходим на официальный .deb."
        rm -f /etc/apt/sources.list.d/grafana.list
        apt-get update -y || true
    fi
else
    rm -f "$GPG_TMP"
    warn "Репозиторий apt.grafana.com недоступен (сеть/HTTP 403) — переходим на официальный .deb с dl.grafana.com."
fi

GRAFANA_INSTALLED=0
if [[ "$GRAFANA_REPO_READY" == "1" ]] && apt-get install -y grafana; then
    GRAFANA_INSTALLED=1
    ok "Grafana установлена из официального репозитория (apt.grafana.com)."
fi

if [[ "$GRAFANA_INSTALLED" != "1" ]]; then
    # Запасной путь: официальный .deb с dl.grafana.com (если apt.grafana.com заблокирован).
    GRAFANA_ARCH="$(dpkg --print-architecture)"
    GRAFANA_VER="$GRAFANA_VERSION"
    GRAFANA_URL_EXPLICIT=0
    if [[ -n "$GRAFANA_DEB_URL" ]]; then GRAFANA_URL_EXPLICIT=1; fi
    if [[ -z "$GRAFANA_VER" && "$GRAFANA_URL_EXPLICIT" == "0" ]]; then
        GRAFANA_VER="$(curl -fsSL --retry 2 --connect-timeout 15 --max-time 30 \
            https://api.github.com/repos/grafana/grafana/releases/latest 2>/dev/null \
            | python3 -c 'import json,sys; print((json.load(sys.stdin).get("tag_name") or "").lstrip("v"))' 2>/dev/null || true)"
    fi
    if [[ "$GRAFANA_URL_EXPLICIT" == "0" && ! "$GRAFANA_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        GRAFANA_VER="13.4.0"   # известная стабильная версия; файл хранится на dl.grafana.com
    fi
    if [[ "$GRAFANA_URL_EXPLICIT" == "0" ]]; then
        GRAFANA_DEB_URL="https://dl.grafana.com/oss/release/grafana_${GRAFANA_VER}_${GRAFANA_ARCH}.deb"
    fi
    TMP_GRAFANA_DEB="$(mktemp /tmp/grafana.XXXXXX.deb)"
    info "Скачивание Grafana ${GRAFANA_VER} (${GRAFANA_ARCH}): ${GRAFANA_DEB_URL}"
    if ! curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP_GRAFANA_DEB" "$GRAFANA_DEB_URL"; then
        if [[ "$GRAFANA_URL_EXPLICIT" == "0" && "$GRAFANA_VER" != "13.4.0" ]]; then
            warn "Не удалось скачать Grafana ${GRAFANA_VER} — пробуем проверенную версию 13.4.0."
            GRAFANA_VER="13.4.0"
            GRAFANA_DEB_URL="https://dl.grafana.com/oss/release/grafana_13.4.0_${GRAFANA_ARCH}.deb"
            curl -fsSL --retry 3 --connect-timeout 20 -o "$TMP_GRAFANA_DEB" "$GRAFANA_DEB_URL"
        else
            echo "ОШИБКА: не удалось скачать пакет Grafana: ${GRAFANA_DEB_URL}" >&2
            exit 1
        fi
    fi
    if curl -fsSL --retry 2 --connect-timeout 15 --max-time 30 -o "${TMP_GRAFANA_DEB}.sha256" "${GRAFANA_DEB_URL}.sha256" 2>/dev/null; then
        EXPECTED_SHA="$(awk 'NR==1{print $1}' "${TMP_GRAFANA_DEB}.sha256" | tr -d '\r')"
        ACTUAL_SHA="$(sha256sum "$TMP_GRAFANA_DEB" | awk '{print $1}')"
        rm -f "${TMP_GRAFANA_DEB}.sha256"
        if [[ -n "$EXPECTED_SHA" && "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
            echo "ОШИБКА: контрольная сумма скачанного .deb Grafana не совпала с ${GRAFANA_DEB_URL}.sha256" >&2
            exit 1
        fi
        ok "SHA-256 файла Grafana совпала с опубликованной."
    else
        warn "Файл контрольной суммы .sha256 недоступен — пропускаем проверку."
    fi
    apt-get install -y "$TMP_GRAFANA_DEB"
    rm -f "$TMP_GRAFANA_DEB"
    TMP_GRAFANA_DEB=""
    GRAFANA_INSTALLED=1
    ok "Grafana ${GRAFANA_VER} установлена из официального .deb (dl.grafana.com)."
fi

systemctl daemon-reload
systemctl enable grafana-server >/dev/null
systemctl restart grafana-server
if ! wait_service_active grafana-server 30; then
    echo "Служба grafana-server не запустилась." >&2
    show_service_failure grafana-server
    exit 1
fi

info "Ожидание Grafana на http://127.0.0.1:3000 ..."
GRAFANA_UP=0
for _ in $(seq 1 45); do
    if curl -fsS --max-time 5 "http://127.0.0.1:3000/api/health" >/dev/null 2>&1; then
        GRAFANA_UP=1
        break
    fi
    sleep 2
done
if [[ "$GRAFANA_UP" != "1" ]]; then
    echo "Grafana не отвечает на порту 3000." >&2
    show_service_failure grafana-server
    exit 1
fi
ok "Grafana доступна: http://<IP>:3000 (admin / admin)"

# ============================================================================
#  БЛОК 3. Интеграция Zabbix и Grafana (плагин + Data Source + проверка)
# ============================================================================
step "БЛОК 3/4. Установка плагина Zabbix для Grafana"

PLUGIN_DIR="/var/lib/grafana/plugins"
if [[ ! -d "${PLUGIN_DIR}/${GRAFANA_PLUGIN}" && ! -d "${PLUGIN_DIR}/alexanderzobnin-zabbix-datasource" ]]; then
    info "Установка плагина ${GRAFANA_PLUGIN} через grafana cli..."
    if command -v grafana >/dev/null 2>&1; then
        grafana cli plugins install "$GRAFANA_PLUGIN"
    elif [[ -x /usr/sbin/grafana ]]; then
        /usr/sbin/grafana cli plugins install "$GRAFANA_PLUGIN"
    elif command -v grafana-cli >/dev/null 2>&1; then
        grafana-cli plugins install "$GRAFANA_PLUGIN"
    elif [[ -x /usr/share/grafana/bin/grafana ]]; then
        /usr/share/grafana/bin/grafana cli --homepath /usr/share/grafana \
            --config /etc/grafana/grafana.ini --pluginsDir "$PLUGIN_DIR" \
            plugins install "$GRAFANA_PLUGIN"
    else
        echo "Не найдена утилита grafana cli." >&2
        exit 1
    fi
    if [[ ! -d "${PLUGIN_DIR}/${GRAFANA_PLUGIN}" ]]; then
        echo "Плагин ${GRAFANA_PLUGIN} не появился в ${PLUGIN_DIR}." >&2
        exit 1
    fi
else
    info "Плагин ${GRAFANA_PLUGIN} уже установлен."
fi
chown -R grafana:grafana "${PLUGIN_DIR}"

info "Перезапуск grafana-server для загрузки плагина..."
systemctl restart grafana-server
wait_service_active grafana-server 30 || { show_service_failure grafana-server; exit 1; }

for _ in $(seq 1 45); do
    if curl -fsS --max-time 5 "http://127.0.0.1:3000/api/health" >/dev/null 2>&1; then
        break
    fi
    sleep 2
done

# --- 3.1–3.3 Включение плагина, Data Source, дашборд (через API) -----------
step "Блоки 3.2–3.3 и 4. Включение плагина, создание Data Source и дашборда через API"

export ZBX_API_URL="http://127.0.0.1/zabbix/api_jsonrpc.php"
export GRAFANA_URL="http://127.0.0.1:3000"
export ZABBIX_HOST ZABBIX_GROUP ZABBIX_ITEM SURNAME
export ZBX_ADMIN_USER ZBX_ADMIN_PASS GRAFANA_USER GRAFANA_PASS GRAFANA_PLUGIN GRAFANA_DS_NAME

python3 - <<'PY'
# -*- coding: utf-8 -*-
"""Интеграция Zabbix <-> Grafana через официальные HTTP API."""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def env(name, default=""):
    return os.environ.get(name) or default


ZBX_API = env("ZBX_API_URL", "http://127.0.0.1/zabbix/api_jsonrpc.php")
GRAFANA = env("GRAFANA_URL", "http://127.0.0.1:3000").rstrip("/")
ZBX_USER = env("ZBX_ADMIN_USER", "Admin")
ZBX_PASS = env("ZBX_ADMIN_PASS", "zabbix")
G_USER = env("GRAFANA_USER", "admin")
G_PASS = env("GRAFANA_PASS", "admin")
PLUGIN_ID = env("GRAFANA_PLUGIN", "alexanderzobnin-zabbix-app")
DS_TYPE = "alexanderzobnin-zabbix-datasource"
DS_NAME = env("GRAFANA_DS_NAME", "Zabbix")
HOST_NAME = env("ZABBIX_HOST", "Debian13-Exam")
GROUP_NAME = env("ZABBIX_GROUP", "Zabbix servers")
ITEM_NAME = env("ZABBIX_ITEM", "CPU utilization")
SURNAME = env("SURNAME", "Student")
DS_URL = "http://127.0.0.1/zabbix/api_jsonrpc.php"

zbx_token = None


def log(msg):
    print(msg, flush=True)


def http(method, url, payload=None, auth=None, timeout=30, headers=None):
    """Возвращает (http_status, распарсенный_ответ). status=0 — сетевая ошибка."""
    data = None
    hdrs = {"Accept": "application/json"}
    if headers:
        hdrs.update(headers)
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        hdrs["Content-Type"] = "application/json"
    if auth:
        token = base64.b64encode(f"{auth[0]}:{auth[1]}".encode("utf-8")).decode("ascii")
        hdrs["Authorization"] = "Basic " + token
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", "replace")
            try:
                parsed = json.loads(raw) if raw else None
            except json.JSONDecodeError:
                parsed = raw
            return resp.status, parsed
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", "replace")
        try:
            parsed = json.loads(raw)
        except Exception:
            parsed = raw
        return exc.code, parsed
    except Exception as exc:  # URLError, timeout и т.п.
        return 0, str(exc)


def wait_soft(fn, timeout, interval=3):
    """Повторяет fn() -> (ok, value), пока не ok или не истечёт timeout."""
    deadline = time.time() + timeout
    last = None
    while True:
        try:
            ok, value = fn()
        except Exception as exc:
            ok, value = False, str(exc)
        if ok:
            return True, value
        last = value
        if time.time() >= deadline:
            return False, last
        time.sleep(interval)


def wait_required(desc, fn, timeout, interval=3):
    ok, value = wait_soft(fn, timeout, interval)
    if not ok:
        raise RuntimeError(f"{desc}: не удалось за {timeout} с. Последнее состояние: {value}")
    return value


# ----------------------------- Zabbix API -----------------------------------
def zbx(method, params=None, use_auth=True, timeout=30):
    # Авторизация через заголовок Authorization: Bearer — работает в Zabbix 7.0, 7.4 и 8.0
    # (свойство auth в теле запроса в 7.4+ удалено).
    payload = {"jsonrpc": "2.0", "method": method, "params": params or {}, "id": 1}
    headers = {}
    if use_auth and zbx_token:
        headers["Authorization"] = "Bearer " + zbx_token
    status, resp = http("POST", ZBX_API, payload, timeout=timeout, headers=headers)
    if status != 200 or not isinstance(resp, dict):
        raise RuntimeError(f"Zabbix API {method}: HTTP {status}, ответ: {str(resp)[:300]}")
    if resp.get("error"):
        err = resp["error"]
        if isinstance(err, dict):
            raise RuntimeError(f"Zabbix API {method}: {err.get('message')} — {err.get('data')}")
        raise RuntimeError(f"Zabbix API {method}: {err}")
    return resp.get("result")


def try_login():
    try:
        token = zbx("user.login", {"username": ZBX_USER, "password": ZBX_PASS}, use_auth=False)
        if isinstance(token, str) and token:
            return True, token
        return False, f"пустой токен: {token!r}"
    except Exception as exc:
        return False, str(exc)


def get_host(host_name):
    hosts = zbx("host.get", {
        "output": ["hostid", "host", "name", "status"],
        "selectInterfaces": ["interfaceid", "ip", "dns", "port", "type", "main", "useip", "available"],
        "selectGroups": ["groupid", "name"],
        "filter": {"host": host_name},
    })
    return hosts[0] if hosts else None


def make_target(uid, ref_id="A"):
    return {
        "datasource": {"type": DS_TYPE, "uid": uid},
        "refId": ref_id,
        "queryType": "0",
        "schema": 13,
        "group": {"filter": GROUP_NAME},
        "host": {"filter": HOST_NAME},
        "application": {"filter": ""},
        "item": {"filter": ITEM_NAME},
        "itemTag": {"filter": ""},
        "macro": {"filter": ""},
        "proxy": {"filter": ""},
        "trigger": {"filter": ""},
        "tags": {"filter": ""},
        "textFilter": "",
        "evaltype": "0",
        "functions": [],
        "options": {
            "showDisabledItems": False,
            "skipEmptyValues": False,
            "disableDataAlignment": False,
            "useTrends": "default",
            "useZabbixValueMapping": False,
        },
    }


def main():
    global zbx_token

    # ----- 1. Zabbix API: вход ---------------------------------------------
    log("[*] Подключение к Zabbix API и вход (Admin / zabbix)...")
    zbx_token = wait_required("Вход в Zabbix API", try_login, timeout=180)
    log("[+] Zabbix API доступен, авторизация успешна.")

    # ----- 2. Хост Debian13-Exam -------------------------------------------
    host = get_host(HOST_NAME)
    if host is None:
        base = get_host("Zabbix server")
        if base is None:
            raise RuntimeError(
                "В Zabbix не найден ни хост 'Debian13-Exam', ни стандартный хост 'Zabbix server'. "
                "Проверьте, что схема БД импортирована в чистую базу."
            )
        zbx("host.update", {"hostid": base["hostid"], "host": HOST_NAME, "name": HOST_NAME})
        log(f"[+] Стандартный хост «Zabbix server» переименован в «{HOST_NAME}».")
        host = get_host(HOST_NAME)
        if host is None:
            raise RuntimeError("Не удалось переименовать хост Zabbix server.")
    else:
        log(f"[*] Хост «{HOST_NAME}» уже существует (hostid={host['hostid']}).")

    hostid = host["hostid"]

    # Гарантируем: статус monitored, нужная группа, agent-интерфейс 127.0.0.1:10050.
    update = {}
    if host.get("status") != "0":
        update["status"] = 0

    groups = host.get("groups", [])
    if not any(g.get("name") == GROUP_NAME for g in groups):
        found = zbx("hostgroup.get", {"output": ["groupid", "name"], "filter": {"name": GROUP_NAME}})
        if not found:
            created = zbx("hostgroup.create", {"name": GROUP_NAME})
            gid = created["groupids"][0]
        else:
            gid = found[0]["groupid"]
        update["groupids"] = [g["groupid"] for g in groups] + [gid]
        log(f"[*] Хост добавлен в группу «{GROUP_NAME}».")

    ifaces = host.get("interfaces", [])
    agent_iface = next((i for i in ifaces if str(i.get("type")) == "1"), None)
    if agent_iface is None:
        raise RuntimeError(f"У хоста «{HOST_NAME}» отсутствует Zabbix agent интерфейс.")
    if (agent_iface.get("ip") != "127.0.0.1" or agent_iface.get("port") != "10050"
            or str(agent_iface.get("useip")) != "1"):
        new_ifaces = []
        for i in ifaces:
            item = {
                "interfaceid": i["interfaceid"],
                "type": i.get("type", "1"),
                "main": i.get("main", "1"),
                "useip": i.get("useip", "1"),
                "ip": i.get("ip", ""),
                "dns": i.get("dns", ""),
                "port": i.get("port", "10050"),
            }
            if i is agent_iface:
                item.update({"useip": "1", "ip": "127.0.0.1", "dns": "", "port": "10050"})
            new_ifaces.append(item)
        update["interfaces"] = new_ifaces
        log(f"[*] Agent-интерфейс хоста исправлен на 127.0.0.1:10050.")

    if update:
        update["hostid"] = hostid
        zbx("host.update", update)

    # ----- 3. Элемент данных CPU utilization -------------------------------
    items = zbx("item.get", {
        "output": ["itemid", "name", "key_", "value_type", "status"],
        "hostids": hostid,
        "filter": {"name": ITEM_NAME},
    })
    if not items:
        items = zbx("item.get", {
            "output": ["itemid", "name", "key_", "value_type", "status"],
            "hostids": hostid,
            "search": {"name": ITEM_NAME},
        })
    if not items:
        items = zbx("item.get", {
            "output": ["itemid", "name", "key_", "value_type", "status"],
            "hostids": hostid,
            "filter": {"key_": "system.cpu.util"},
        })
    if not items:
        raise RuntimeError(
            f"У хоста «{HOST_NAME}» не найден элемент данных «{ITEM_NAME}». "
            "Проверьте, что к хосту привязан шаблон 'Linux by Zabbix agent'."
        )
    # Предпочитаем точный ключ system.cpu.util (item "CPU utilization").
    items.sort(key=lambda i: (0 if i.get("key_") == "system.cpu.util" else 1, i.get("key_", "")))
    item = items[0]
    itemid = item["itemid"]
    log(f"[+] Элемент данных: «{item['name']}» (key={item.get('key_')}, itemid={itemid}).")

    # Просим Zabbix выполнить проверку немедленно (не критично, если API не разрешит).
    try:
        zbx("task.create", {"type": 6, "request": {"itemid": itemid}})
        log("[*] Запрошена немедленная проверка элемента данных (Check now).")
    except Exception as exc:
        log(f"[!] Немедленная проверка не запрошена (не критично): {exc}")

    # ----- 4. Ждём зелёный статус ZBX (agent availability) ------------------
    def host_available():
        h = zbx("host.get", {
            "output": ["hostid"],
            "selectInterfaces": ["available", "type", "ip", "port"],
            "hostids": hostid,
        })
        ifs = [i for i in h[0].get("interfaces", []) if str(i.get("type")) == "1"]
        values = [i.get("available") for i in ifs]
        return ("1" in values), values

    log("[*] Ожидание зелёного статуса ZBX (до 3 минут)...")
    ok_avail, avail_val = wait_soft(host_available, timeout=180, interval=5)
    if ok_avail:
        log("[+] Статус ZBX: available (зелёный).")
    else:
        log(f"[!] Статус ZBX пока не стал зелёным (available={avail_val}).")
        log("    Проверьте вручную: systemctl status zabbix-agent zabbix-server; tail -n 30 /var/log/zabbix/zabbix_server.log")

    # ----- 5. Ждём первые данные CPU в истории Zabbix ----------------------
    vtype = int(str(item.get("value_type", "0")) or 0)

    def latest_history():
        rows = zbx("history.get", {
            "output": ["clock", "value"],
            "history": vtype,
            "itemids": itemid,
            "sortfield": "clock",
            "sortorder": "DESC",
            "limit": 1,
        })
        if rows:
            return True, rows[0]
        return False, "история по элементу пока пуста"

    log("[*] Ожидание первых значений CPU в истории Zabbix (до 3 минут)...")
    ok_hist, hist = wait_soft(latest_history, timeout=180, interval=5)
    if ok_hist:
        log(f"[+] Данные CPU поступают: последнее значение = {hist.get('value')}% , время (unix) = {hist.get('clock')}.")
    else:
        log(f"[!] Данных CPU пока нет: {hist}.")
        log("    График начнёт заполняться сразу после первых проверок агента (1–2 минуты).")

    # ----- 6. Grafana: доступность и вход ----------------------------------
    def graf_health():
        s, r = http("GET", GRAFANA + "/api/health")
        return (s == 200), f"HTTP {s}: {r}"

    wait_required("Grafana /api/health", graf_health, timeout=90)

    def gapi(method, path, payload=None, timeout=30):
        return http(method, GRAFANA + path, payload, auth=(G_USER, G_PASS), timeout=timeout)

    s, r = gapi("GET", "/api/user")
    if s != 200:
        raise RuntimeError(
            f"Не удалось войти в Grafana как «{G_USER}» (HTTP {s}: {r}). "
            f"Проверьте GRAFANA_USER/GRAFANA_PASS. Сброс пароля: "
            f"sudo -u grafana grafana cli admin reset-admin-password admin"
        )
    log(f"[+] Grafana API доступен, вход выполнен (пользователь: {r.get('login', G_USER)}).")

    # ----- 7. Включение плагина Zabbix -------------------------------------
    log(f"[*] Включение плагина {PLUGIN_ID} (аналог Plugins -> Zabbix -> Enable)...")
    s, r = gapi("POST", f"/api/plugins/{PLUGIN_ID}/settings", {
        "enabled": True,
        "pinned": True,
        "jsonData": {},
        "secureJsonData": {},
    })
    if s not in (200, 201):
        s2, r2 = gapi("GET", f"/api/plugins/{PLUGIN_ID}/settings")
        if s2 == 200 and isinstance(r2, dict) and r2.get("enabled"):
            log(f"[*] Плагин {PLUGIN_ID} уже был включён.")
        else:
            raise RuntimeError(
                f"Не удалось включить плагин {PLUGIN_ID}: HTTP {s}: {r}. "
                "Откройте Grafana -> Administration -> Plugins -> Zabbix -> Enable вручную."
            )
    else:
        log(f"[+] Плагин {PLUGIN_ID} включён.")

    # ----- 8. Data Source "Zabbix" -----------------------------------------
    ds_payload = {
        "name": DS_NAME,
        "type": DS_TYPE,
        "access": "proxy",
        "url": DS_URL,
        "basicAuth": False,
        "isDefault": True,
        "jsonData": {
            "authType": "userLogin",
            "username": ZBX_USER,
            "trends": True,
            "trendsFrom": "7d",
            "trendsRange": "4d",
            "cacheTTL": "1h",
            "timeout": 30,
            "dbConnectionEnable": False,
            "disableReadOnlyUsersAck": False,
            "disableDataAlignment": False,
        },
        "secureJsonData": {"password": ZBX_PASS},
    }

    def upsert_datasource():
        s_, existing = gapi("GET", f"/api/datasources/name/{urllib.parse.quote(DS_NAME, safe='')}")
        if s_ == 200 and isinstance(existing, dict) and existing.get("uid"):
            uid_ = existing["uid"]
            ds_id = existing.get("id")
            payload_ = dict(ds_payload)
            payload_.update({"uid": uid_, "id": ds_id})
            st, rp = gapi("PUT", f"/api/datasources/uid/{uid_}", payload_)
            if st not in (200, 201) and ds_id is not None:
                st, rp = gapi("PUT", f"/api/datasources/{ds_id}", payload_)
            if st in (200, 201):
                return True, (uid_, "updated", rp)
            return False, (st, rp)
        st, rp = gapi("POST", "/api/datasources", ds_payload)
        if st in (200, 201):
            s2, ds2 = gapi("GET", f"/api/datasources/name/{urllib.parse.quote(DS_NAME, safe='')}")
            if s2 == 200 and isinstance(ds2, dict) and ds2.get("uid"):
                return True, (ds2["uid"], "created", rp)
            uid_ = None
            if isinstance(rp, dict):
                uid_ = (rp.get("datasource") or {}).get("uid") or rp.get("uid")
            if uid_:
                return True, (uid_, "created", rp)
            return False, (st, rp)
        return False, (st, rp)

    log(f"[*] Создание/обновление Data Source «{DS_NAME}» ({DS_TYPE})...")
    ok_ds, ds_info = wait_soft(upsert_datasource, timeout=60, interval=3)
    if not ok_ds:
        raise RuntimeError(
            f"Не удалось создать Data Source «{DS_NAME}»: {ds_info}. "
            "Проверьте, что плагин Zabbix установлен и включён."
        )
    ds_uid, ds_action, _ = ds_info
    log(f"[+] Data Source «{DS_NAME}» {('создан' if ds_action == 'created' else 'обновлён')} "
        f"(uid={ds_uid}, URL={DS_URL}, пользователь={ZBX_USER}).")

    # Аналог кнопки "Save & Test" (health endpoint Grafana).
    s, r = gapi("GET", f"/api/datasources/uid/{ds_uid}/health", timeout=60)
    h_status = ""
    h_msg = ""
    if isinstance(r, dict):
        h_status = str(r.get("status", ""))
        h_msg = str(r.get("message", ""))
    else:
        h_msg = str(r)
    if s == 200 and h_status.upper() == "OK":
        log(f"[+] Save & Test: Data source is working ({h_msg or 'OK'}).")
    else:
        log(f"[!] Health-check вернул HTTP {s}: status={h_status or '—'}, message={h_msg or '—'}")
        log("    (Для старых версий плагина health-check может быть недоступен — проверим запросом данных.)")

    # ----- 9. Проверка запроса данных через Grafana ------------------------
    def grafana_query_ok():
        s_, r_ = gapi("POST", "/api/ds/query", {
            "from": "now-15m",
            "to": "now",
            "queries": [make_target(ds_uid, "A")],
        }, timeout=60)
        if s_ != 200 or not isinstance(r_, dict):
            return False, f"HTTP {s_}: {str(r_)[:300]}"
        res = (r_.get("results") or {}).get("A") or {}
        if res.get("error"):
            return False, res["error"]
        frames = res.get("frames") or []
        points = 0
        for frame in frames:
            values = ((frame.get("data") or {}).get("values")) or []
            for series in values[1:]:
                points += len(series or [])
        if points > 0:
            return True, f"получено серий: {len(frames)}, точек: {points}"
        return False, f"пустой ответ (frames={len(frames)}): {str(r_)[:300]}"

    log("[*] Проверка запроса «CPU utilization» через Grafana (до 2 минут)...")
    ok_q, q_info = wait_soft(grafana_query_ok, timeout=120, interval=5)
    if ok_q:
        log(f"[+] Запрос через Grafana возвращает данные: {q_info}.")
    else:
        log(f"[!] Тестовый запрос через /api/ds/query не вернул данные: {q_info}")
        log("    Если плагин старый (без backend), это нормально — график строится в браузере.")

    # ----- 10. Дашборд Exam_Dashboard_<Фамилия> ----------------------------
    dash_title = f"Exam_Dashboard_{SURNAME}"
    panel = {
        "id": 1,
        "type": "timeseries",
        "title": f"CPU utilization — {HOST_NAME}",
        "description": "Живой график загрузки CPU из Zabbix (обновляется автоматически).",
        "datasource": {"type": DS_TYPE, "uid": ds_uid},
        "gridPos": {"h": 14, "w": 24, "x": 0, "y": 0},
        "fieldConfig": {
            "defaults": {
                "unit": "percent",
                "min": 0,
                "max": 100,
                "color": {"mode": "palette-classic"},
                "custom": {
                    "axisBorderShow": False,
                    "axisCenteredZero": False,
                    "axisColorMode": "text",
                    "axisLabel": "",
                    "axisPlacement": "auto",
                    "barAlignment": 0,
                    "drawStyle": "line",
                    "fillOpacity": 20,
                    "gradientMode": "none",
                    "hideFrom": {"legend": False, "tooltip": False, "viz": False},
                    "lineInterpolation": "linear",
                    "lineWidth": 2,
                    "pointSize": 5,
                    "scaleDistribution": {"type": "linear"},
                    "showPoints": "never",
                    "spanNulls": True,
                    "stacking": {"group": "A", "mode": "none"},
                    "thresholdsStyle": {"mode": "off"},
                },
                "mappings": [],
                "thresholds": {
                    "mode": "absolute",
                    "steps": [
                        {"color": "green", "value": None},
                        {"color": "red", "value": 80},
                    ],
                },
            },
            "overrides": [],
        },
        "options": {
            "legend": {
                "calcs": ["lastNotNull", "mean", "max"],
                "displayMode": "table",
                "placement": "bottom",
                "showLegend": True,
            },
            "tooltip": {"mode": "multi", "sort": "desc"},
        },
        "targets": [make_target(ds_uid, "A")],
    }
    dashboard = {
        "uid": "exam-dashboard",
        "title": dash_title,
        "description": "Экзаменационный дашборд: Zabbix -> Grafana (CPU utilization).",
        "tags": ["exam", "zabbix"],
        "timezone": "browser",
        "editable": True,
        "schemaVersion": 40,
        "refresh": "10s",
        "time": {"from": "now-15m", "to": "now"},
        "annotations": {
            "list": [{
                "builtIn": 1,
                "datasource": {"type": "grafana", "uid": "-- Grafana --"},
                "enable": True,
                "hide": True,
                "iconColor": "rgba(0, 211, 255, 1)",
                "name": "Annotations & Alerts",
                "type": "dashboard",
            }]
        },
        "templating": {"list": []},
        "links": [],
        "panels": [panel],
        "version": 0,
    }
    s, r = gapi("POST", "/api/dashboards/db", {
        "dashboard": dashboard,
        "overwrite": True,
        "message": f"Exam setup: {dash_title}",
        "folderUid": "",
    })
    if s != 200 or not isinstance(r, dict) or r.get("status") != "success":
        raise RuntimeError(f"Не удалось сохранить дашборд «{dash_title}»: HTTP {s}: {r}")
    dash_url = GRAFANA + (r.get("url") or f"/d/{dashboard['uid']}")
    log(f"[+] Дашборд «{dash_title}» сохранён: {dash_url}")

    # Итог для bash-части (файл со ссылкой).
    with open("/tmp/exam_dashboard_url", "w", encoding="utf-8") as fh:
        fh.write(dash_url + "\n")
    with open("/tmp/exam_dashboard_title", "w", encoding="utf-8") as fh:
        fh.write(dash_title + "\n")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"\n[ОШИБКА] {exc}", file=sys.stderr, flush=True)
        sys.exit(1)
PY

DASHBOARD_TITLE="$(cat /tmp/exam_dashboard_title 2>/dev/null || echo "Exam_Dashboard_${SURNAME}")"
DASHBOARD_URL="$(cat /tmp/exam_dashboard_url 2>/dev/null || echo "http://127.0.0.1:3000/d/exam-dashboard")"

# ============================================================================
#  БЛОК 4. Финальная проверка и итоговая информация
# ============================================================================
step "БЛОК 4/4. Проверка служб и итоговая информация"

# Открыть порты, если вдруг включён ufw (по умолчанию в Debian его нет).
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    info "Обнаружен активный ufw — открываем 80/tcp, 3000/tcp, 10050/tcp, 10051/tcp..."
    ufw allow 80/tcp >/dev/null 2>&1 || true
    ufw allow 3000/tcp >/dev/null 2>&1 || true
    ufw allow 10050/tcp >/dev/null 2>&1 || true
    ufw allow 10051/tcp >/dev/null 2>&1 || true
fi

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
SERVER_IP="${SERVER_IP:-<IP-адрес-сервера>}"

echo
echo "================================================================"
echo "  ГОТОВО! Стек Zabbix + Grafana развёрнут и настроен."
echo "================================================================"
echo "  Zabbix Web UI : http://${SERVER_IP}/zabbix     (логин: ${ZBX_ADMIN_USER} / пароль: ${ZBX_ADMIN_PASS})"
echo "  Grafana Web UI: http://${SERVER_IP}:3000        (логин: ${GRAFANA_USER} / пароль: ${GRAFANA_PASS})"
echo "  Data Source   : ${GRAFANA_DS_NAME} -> ${ZBX_API_URL}"
echo "  Дашборд       : ${DASHBOARD_TITLE}"
DASHBOARD_PATH="${DASHBOARD_URL#http://127.0.0.1:3000}"
echo "                  http://${SERVER_IP}:3000${DASHBOARD_PATH}"
echo "  Хост в Zabbix : ${ZABBIX_HOST} (группа «${ZABBIX_GROUP}», элемент «${ZABBIX_ITEM}»)"
echo "  Лог установки : ${LOG_FILE}"
echo "================================================================"
echo
echo "--- Статус служб (для сдачи экзаменатору) ---"
systemctl --no-pager --full status zabbix-server zabbix-agent grafana-server postgresql apache2 || true
echo
echo "Полезные команды:"
echo "  systemctl status zabbix-server zabbix-agent grafana-server"
echo "  tail -f /var/log/zabbix/zabbix_server.log"
echo "  journalctl -u grafana-server -f"
echo
echo "Если Grafana попросит сменить пароль admin/admin — можно пропустить (Skip) или задать свой."
echo "Если нужно пересоздать дашборд с другой фамилией:"
echo "  sudo SURNAME=Ivanov bash $0"
