#!/usr/bin/env bash
# ============================================================================
#  Быстрая проверка результатов экзаменационного задания (Zabbix + Grafana)
#  Запуск от root:  sudo bash check_exam.sh
# ============================================================================
set -uo pipefail

ZBX_HOST="${ZBX_HOST:-Debian13-Exam}"
ZBX_USER="${ZBX_USER:-Admin}"
ZBX_PASS="${ZBX_PASS:-zabbix}"
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASS="${GRAFANA_PASS:-admin}"
export ZBX_HOST ZBX_USER ZBX_PASS GRAFANA_USER GRAFANA_PASS PYTHONUTF8=1 PYTHONIOENCODING=utf-8

echo "=== 1. Службы systemd ==============================================="
ALL_OK=1
for svc in zabbix-server zabbix-agent grafana-server postgresql apache2; do
    state="$(systemctl is-active "$svc" 2>/dev/null || true)"
    if [[ "$state" == "active" ]]; then
        echo "  [OK]   $svc — active (running)"
    else
        echo "  [FAIL] $svc — ${state:-unknown}"
        ALL_OK=0
    fi
done

echo
echo "=== 2. Веб-интерфейсы ==============================================="
code_zbx="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1/zabbix/index.php || true)"
code_graf="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:3000/api/health || true)"
echo "  Zabbix  http://<IP>/zabbix  — HTTP ${code_zbx:-нет ответа}"
echo "  Grafana http://<IP>:3000    — HTTP ${code_graf:-нет ответа}"

echo
echo "=== 3. Zabbix API, хост и статус ZBX ================================"
python3 - <<'PY'
import base64, json, os, sys, urllib.request

ZBX_API = "http://127.0.0.1/zabbix/api_jsonrpc.php"
HOST = os.environ["ZBX_HOST"]

def post(payload, headers=None):
    h = {"Content-Type": "application/json"}
    if headers: h.update(headers)
    req = urllib.request.Request(ZBX_API, data=json.dumps(payload).encode(), headers=h, method="POST")
    with urllib.request.urlopen(req, timeout=15) as r:
        return json.loads(r.read().decode())

try:
    token = post({"jsonrpc": "2.0", "method": "user.login",
                  "params": {"username": os.environ["ZBX_USER"], "password": os.environ["ZBX_PASS"]}, "id": 1})["result"]
    hosts = post({"jsonrpc": "2.0", "method": "host.get", "id": 2,
                  "params": {"output": ["hostid", "host", "name", "status"],
                             "selectInterfaces": ["ip", "port", "type", "available"],
                             "selectGroups": ["name"],
                             "filter": {"host": HOST}}},
                 {"Authorization": "Bearer " + token})["result"]
    if not hosts:
        print(f"  [FAIL] Хост «{HOST}» не найден в Zabbix")
        sys.exit(1)
    host = hosts[0]
    groups = ", ".join(g["name"] for g in host.get("groups", []))
    ifaces = [i for i in host.get("interfaces", []) if str(i.get("type")) == "1"]
    avail = [i.get("available") for i in ifaces]
    status = "зелёный (available)" if "1" in avail else ("НЕДОСТУПЕН (red)" if "2" in avail else "ещё неизвестен (подождите 1–2 мин)")
    print(f"  [OK]   Хост: {host['host']} (hostid={host['hostid']}, группа: {groups})")
    print(f"  [{'OK' if '1' in avail else 'WAIT'}]   ZBX: {status}; agent-интерфейс: {[(i.get('ip'), i.get('port')) for i in ifaces]}")
except Exception as exc:
    print(f"  [FAIL] Zabbix API: {exc}")
    sys.exit(1)
PY

echo
echo "=== 4. Grafana: Data Source и дашборд ==============================="
python3 - <<'PY'
import base64, json, os, urllib.request, urllib.error

BASE = "http://127.0.0.1:3000"
AUTH = base64.b64encode(f"{os.environ['GRAFANA_USER']}:{os.environ['GRAFANA_PASS']}".encode()).decode()

def get(path):
    req = urllib.request.Request(BASE + path, headers={"Authorization": "Basic " + AUTH})
    with urllib.request.urlopen(req, timeout=15) as r:
        return r.status, json.loads(r.read().decode())

try:
    s, r = get("/api/datasources/name/Zabbix")
    print(f"  [OK]   Data Source «{r.get('name')}»: type={r.get('type')}, url={r.get('url')}")
    try:
        s, h = get(f"/api/datasources/uid/{r['uid']}/health")
        status = str(h.get("status", "")).upper()
        print(f"  [{'OK' if status == 'OK' else 'WARN'}]   Save & Test: {h.get('message') or h}")
    except Exception as exc:
        print(f"  [WARN] Health-check: {exc}")
except Exception as exc:
    print(f"  [FAIL] Data Source «Zabbix»: {exc}")

try:
    s, r = get("/api/dashboards/uid/exam-dashboard")
    dash = r.get("dashboard", {})
    meta = r.get("meta", {})
    print(f"  [OK]   Дашборд: {dash.get('title')} (панелей: {len(dash.get('panels', []))}, uid={dash.get('uid')})")
    print(f"         URL: {BASE}/d/exam-dashboard")
except Exception as exc:
    print(f"  [FAIL] Дашборд exam-dashboard: {exc}")
PY

echo
echo "=== 5. Полный статус служб (как для сдачи) =========================="
systemctl --no-pager --full status zabbix-server zabbix-agent grafana-server 2>/dev/null | grep -E '^[●○]|^ +Active:|^ +Loaded:' || true

echo
if [[ "$ALL_OK" == "1" ]]; then
    echo "ИТОГ: все основные службы active (running)."
else
    echo "ИТОГ: есть неактивные службы — смотрите вывод выше."
fi
