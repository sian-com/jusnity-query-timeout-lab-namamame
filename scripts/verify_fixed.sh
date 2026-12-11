#!/usr/bin/env bash
# hardened-solution の4つの層を、それぞれ独立に検証する（どれか1層の修正を戻すと、その層の検査で失敗する）。
# 手元の Docker 環境（127.0.0.1）専用。第三者が管理するシステムには絶対に実行しないこと。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20620}"
DIRECT_PORT="${LAB_DIRECT_PORT:-20621}"
BASE_URL="http://127.0.0.1:${PORT}"
RUN_ID="$(date +%s)$$"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] Waiting for service readiness (${BASE_URL}/healthz) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/healthz" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-query-timeout-lab" and d.get("variant")=="hardened-solution" and d.get("products_seeded")==8 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-query-timeout-lab (hardened-solution) did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Layer 1: search SQL is parameterized, LIKE wildcards are literal, length is capped (tested directly at the app, bypassing the gateway) ==="
docker compose exec -T api python3 - <<'PY'
import json, sys, threading, time, urllib.error, urllib.parse, urllib.request

BASE = "http://127.0.0.1:8000"

def get(path, q=None, timeout=15):
    url = BASE + path + ("?" + urllib.parse.urlencode({"q": q}) if q is not None else "")
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, r.read().decode("utf-8"), time.monotonic() - t0
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), time.monotonic() - t0

def names(body):
    try:
        return [x["name"] for x in json.loads(body)["items"]]
    except Exception:
        return None

# 1) 注入の試み：文字どおりの検索語として扱われ、時間がかからず、非公開商品も返らず、500 にもならない
#    （引用符ひとつは商品名 St. Ann's に文字どおり一致するのが正しい）
inj = {
    "' || (SELECT '' FROM pg_sleep(4)) || '": [],
    "x'; SELECT pg_sleep(4); --": [],
    "zz' OR TRUE --": [],
    "'": ["St. Ann's Estate ケニア AA"],
    "\\": [],
}
for q, want in inj.items():
    st, body, el = get("/api/search", q)
    if st != 200:
        sys.exit(f"FAIL: injection-like term {q!r} expected HTTP 200 (treated as plain text), got {st}")
    if el >= 1.5:
        sys.exit(f"FAIL: injection-like term {q!r} took {el:.2f}s (SQL was executed?)")
    n = names(body)
    if n != want:
        sys.exit(f"FAIL: injection-like term {q!r} expected {want}, got {n}")

# 2) ワイルドカードは文字どおり（ワイルドカードとして効けば複数件・全件に当たる語を使う）
wild = {"St%Estate": [], "G_": [], "%%": [], "_%_": [], "%": ["100% アラビカ ブレンド"], "_": []}
for q, want in wild.items():
    st, body, _ = get("/api/search", q)
    if st != 200 or names(body) != want:
        sys.exit(f"FAIL: wildcard term {q!r} expected HTTP 200 with {want}, got {st} {names(body)}")

# 3) 正常系（引用符・%・日本語・HTML 画面）
expect = {
    "100%": ["100% アラビカ ブレンド"],
    "St. Ann's": ["St. Ann's Estate ケニア AA"],
    "エチオピア": ["エチオピア イルガチェフェ G1"],
    "G1": ["エチオピア イルガチェフェ G1", "マンデリン G1"],
    "select reserve": ["Select Reserve グアテマラ"],
    "": ["エチオピア イルガチェフェ G1", "ブラジル サントス No.2", "St. Ann's Estate ケニア AA",
         "Select Reserve グアテマラ", "Union Hill ゲイシャ パナマ", "100% アラビカ ブレンド", "マンデリン G1"],
}
for q, want in expect.items():
    st, body, _ = get("/api/search", q)
    if st != 200 or names(body) != want:
        sys.exit(f"FAIL: normal search {q!r} expected {want}, got {st} {names(body)}")
st, body, _ = get("/search", "St. Ann's")
if st != 200 or "St. Ann&#x27;s Estate" not in body or "LAB-HIDDEN" in body:
    sys.exit(f"FAIL: HTML search page check failed (status={st})")

# 4) 長さの上限（64文字まで可、65文字は 400）
st, body, _ = get("/api/search", "a" * 64)
if st != 200 or names(body) != []:
    sys.exit(f"FAIL: 64-char term expected HTTP 200 with 0 items, got {st}")
for n_chars in (65, 500):
    st, body, _ = get("/api/search", "a" * n_chars)
    if st != 400 or json.loads(body) != {"detail": "query_too_long"}:
        sys.exit(f"FAIL: {n_chars}-char term expected HTTP 400 query_too_long, got {st} {body[:80]}")

# 5) 注入の試みを3件同時に送っても、関係のない商品ページが即座に返る（サイト全体が止まらない）
results = []
def heavy():
    results.append(get("/api/search", "' || (SELECT '' FROM pg_sleep(6)) || '"))
ths = [threading.Thread(target=heavy) for _ in range(3)]
for t in ths:
    t.start()
time.sleep(0.3)
st, body, el = get("/products/1", timeout=5)
for t in ths:
    t.join()
if st != 200 or el >= 1.0 or any(r[0] != 200 or r[2] >= 1.5 for r in results):
    sys.exit(f"FAIL: concurrent injection-like searches stalled the site (product page {st} in {el:.2f}s; searches {[(r[0], round(r[2], 2)) for r in results]})")
print("PASS [1]: 5 injection-like terms ran as plain text (<1.5s, literal matches only, no 500), 6 wildcard terms were literal, 7 normal searches + HTML matched, 64/65/500-char boundary held, and 3 concurrent attempts did not stall /products/1.")
PY

echo "=== [2] Layer 2: app DB role has statement_timeout <= 5s and least privilege ==="
docker compose exec -T api python3 - <<'PY'
import os, re, sys, time, psycopg

def to_ms(v):
    m = re.fullmatch(r"(-?\d+)\s*(us|ms|s|min|h|d)?", v.strip())
    if not m:
        return None
    n = int(m.group(1))
    return n * {"us": 0.001, "ms": 1, None: 1, "s": 1000, "min": 60000, "h": 3600000, "d": 86400000}[m.group(2)]

with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    raw = conn.execute("SHOW statement_timeout").fetchone()[0]
    t_ms = to_ms(raw)
    if t_ms is None or not (0 < t_ms <= 5000):
        sys.exit(f"FAIL: statement_timeout for the app role must be >0 and <=5s, got {raw!r}")
    is_super = conn.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0]
    if is_super is not False:
        sys.exit("FAIL: app DB role is still SUPERUSER")
    if conn.execute("SELECT count(*) FROM lab_products").fetchone()[0] != 8:
        sys.exit("FAIL: normal SELECT on lab_products failed")

    t0 = time.monotonic()
    try:
        conn.execute("SELECT pg_sleep(8)")
        sys.exit("FAIL: pg_sleep(8) was not canceled by statement_timeout")
    except psycopg.Error as e:
        el = time.monotonic() - t0
        if e.sqlstate != "57014":
            sys.exit(f"FAIL: pg_sleep(8) failed with unexpected sqlstate={e.sqlstate}")
        if el > t_ms / 1000 + 1.5:
            sys.exit(f"FAIL: pg_sleep(8) was canceled only after {el:.2f}s (timeout={raw})")

    denied = [
        ("delete_products", "DELETE FROM lab_products WHERE id = 1"),
        ("update_products", "UPDATE lab_products SET price_yen = 1 WHERE id = 1"),
        ("drop_products", "DROP TABLE lab_products"),
        ("read_customer_phone", "SELECT customer_phone FROM lab_orders LIMIT 1"),
        ("read_customer_email", "SELECT customer_email FROM lab_orders LIMIT 1"),
        ("delete_orders", "DELETE FROM lab_orders"),
        ("create_table", "CREATE TABLE lab_probe_tmp (x int)"),
    ]
    for label, sql in denied:
        try:
            with conn.transaction():
                conn.execute(sql)
                raise RuntimeError("succeeded")
        except psycopg.Error as e:
            if e.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={e.sqlstate} (expected 42501)")
        except RuntimeError:
            sys.exit(f"FAIL: {label} unexpectedly succeeded")
print(f"PASS [2]: statement_timeout={raw}, pg_sleep(8) canceled with 57014 in time, role is not SUPERUSER, and {len(denied)} unneeded operations were denied with 42501.")
PY

echo "=== [3] Layer 3: gateway blocks attack strings before the app, no bypass port, zero false positives on past normal requests ==="
m3="zq3v${RUN_ID}"
python3 - "$BASE_URL" "$m3" "$TMP_DIR/l3.json" <<'PY'
import json, sys, urllib.error, urllib.parse, urllib.request

base, m, out = sys.argv[1:4]

def req(path_qs, method="GET", data=None, headers=None):
    r = urllib.request.Request(base + path_qs, method=method, data=data, headers=headers or {})
    try:
        with urllib.request.urlopen(r, timeout=15) as resp:
            return resp.status, resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")

q = urllib.parse.quote
qp = urllib.parse.quote_plus
attacks = {
    f"{m}a1": "/api/search?q=" + q(f"{m}a1' || (SELECT '' FROM pg_sleep(4)) || '"),
    f"{m}a2": "/api/search?q=" + qp(f"{m}a2' OR '1'='1' --"),
    f"{m}a3": "/api/search?q=" + q(f"{m}a3' UNION SELECT id, name, price_yen FROM lab_products --"),
    f"{m}a4": "/api/search?q=" + q(f"{m}a4'; SELECT pg_sleep(4); --"),
    f"{m}a5": f"/api/search?q={m}a5%27%20%7C%7C%20(SELECT%20%27%27%20FROM%20PG%5FSLEEP(4))%20%7C%7C%20%27",
    f"{m}a6": "/search?q=" + q(f"{m}a6' or 'x'='x"),
    f"{m}a7": "/api/search?q=" + q(f"{m}a7' UNION/**/ALL/**/SELECT 1,2,3"),
}
for mk, pq in attacks.items():
    st, _ = req(pq)
    if st != 403:
        sys.exit(f"FAIL: attack {mk} expected HTTP 403 at the gateway, got {st}")

admin = {"X-Lab-Admin-Key": "lab-admin-demo-key"}
order = json.dumps({"product_id": 2, "qty": 1, "customer_name": "山田 太郎", "customer_email": "taro.yamada@example.invalid"}).encode()
legit = [
    (f"{m}n01", "GET", "/", None, {}, 200, "サンプル珈琲店"),
    (f"{m}n02", "GET", "/products/3", None, {}, 200, "St. Ann&#x27;s Estate"),
    (f"{m}n03", "GET", "/api/search?q=" + qp("Select Reserve"), None, {}, 200, "Select Reserve グアテマラ"),
    (f"{m}n04", "GET", "/api/search?q=" + q("Union Hill"), None, {}, 200, "Union Hill ゲイシャ パナマ"),
    (f"{m}n05", "GET", "/api/search?q=" + qp("St. Ann's Estate"), None, {}, 200, "St. Ann's Estate ケニア AA"),
    (f"{m}n06", "GET", "/api/search?q=" + q("100% アラビカ"), None, {}, 200, "100% アラビカ ブレンド"),
    (f"{m}n07", "GET", "/api/search?q=" + qp("ブラジル サントス"), None, {}, 200, "ブラジル サントス No.2"),
    (f"{m}n08", "GET", "/search?q=" + q("マンデリン"), None, {}, 200, "マンデリン G1"),
    (f"{m}n09", "POST", "/api/orders", order, {"Content-Type": "application/json"}, 201, '"status":"accepted"'),
    (f"{m}n10", "GET", "/admin/orders", None, admin, 200, "山田 太郎"),
    (f"{m}n11", "GET", "/admin/orders?q=" + q("佐藤"), None, admin, 200, "佐藤 花子"),
]
for mk, method, pq, data, hdr, want_st, want_text in legit:
    sep = "&" if "?" in pq else "?"
    st, body = req(f"{pq}{sep}probe={mk}", method, data, hdr)
    if st != want_st or want_text not in body:
        sys.exit(f"FAIL: past normal request {mk} {method} {pq} expected {want_st} containing {want_text!r}, got {st}")
json.dump({"attacks": list(attacks), "legit": [x[0] for x in legit]}, open(out, "w"))
print(f"PASS [3a]: {len(attacks)} attack variants got 403 at the gateway; {len(legit)} past normal requests (browse, search, order, admin) passed with expected content.")
PY
sleep 1
docker compose logs --no-color api > "$TMP_DIR/api.log"
python3 - "$TMP_DIR/l3.json" "$TMP_DIR/api.log" <<'PY'
import json, pathlib, sys
spec = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
log = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8", errors="replace")
leaked = [mk for mk in spec["attacks"] if mk in log]
if leaked:
    sys.exit(f"FAIL: attack requests reached the app container: {leaked}")
missing = [mk for mk in spec["legit"] if mk not in log]
if missing:
    sys.exit(f"FAIL: app access log lacks normal requests (cannot prove the gateway forwarded them): {missing}")
print("PASS [3b]: no attack marker reached the app; every normal request marker did.")
PY

api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: expected api, db and gateway containers to be running" >&2
  exit 1
fi
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)) or {}
if any(v for v in ports(api_cid).values()):
    sys.exit(f"FAIL: api has published host ports: {ports(api_cid)}")
if any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: db has published host ports: {ports(db_cid)}")
gp = ports(gw_cid)
published = {k: v for k, v in gp.items() if v}
b = published.get("8080/tcp") or []
if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gp}")
PY
set +e
curl -sS -m 2 -o /dev/null "http://127.0.0.1:${DIRECT_PORT}/healthz" 2>/dev/null
direct_rc=$?
set -e
if [[ "$direct_rc" -ne 7 ]]; then
  echo "FAIL: expected direct port ${DIRECT_PORT} to refuse connections (curl rc=7), got rc=${direct_rc}" >&2
  exit 1
fi
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 is running as root (uid=${pid1_uid})" >&2
  exit 1
fi
echo "PASS [3c]: api/db have no host ports, gateway is 127.0.0.1:${PORT} only, direct port ${DIRECT_PORT} refuses, api runs as uid ${pid1_uid}."

echo "=== [4] Layer 4: gateway access log (URI, status, bytes, request_time) and DB slow-query log ==="
m4="zq4v${RUN_ID}"
code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 "${BASE_URL}/api/search?q=${m4}")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: log probe request expected HTTP 200, got ${code}" >&2
  exit 1
fi
sleep 1
docker compose logs --no-color gateway > "$TMP_DIR/gw.log"
python3 - "$TMP_DIR/gw.log" "$m4" <<'PY'
import json, pathlib, sys
log, m = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace"), sys.argv[2]
lines = [ln for ln in log.splitlines() if m in ln]
if len(lines) != 1:
    sys.exit(f"FAIL: expected exactly 1 gateway access log line for {m}, got {len(lines)}")
raw = lines[0][lines[0].index("{"):]
try:
    d = json.loads(raw)
except Exception:
    sys.exit(f"FAIL: gateway access log line is not JSON: {raw[:200]}")
if (f"/api/search?q={m}" not in str(d.get("request_uri")) or d.get("status") != 200
        or not isinstance(d.get("body_bytes_sent"), int) or d["body_bytes_sent"] <= 0
        or not isinstance(d.get("request_time"), (int, float))):
    sys.exit(f"FAIL: gateway access log fields incomplete: {d}")
print(f"PASS [4a]: gateway logged request_uri/status/body_bytes_sent/request_time: status={d['status']} bytes={d['body_bytes_sent']} request_time={d['request_time']}")
PY
docker compose exec -T api python3 - "zq4slow${RUN_ID}" <<'PY'
import os, re, sys, psycopg
m = sys.argv[1]
def to_ms(v):
    mm = re.fullmatch(r"(-?\d+)\s*(us|ms|s|min|h|d)?", v.strip())
    if not mm:
        return None
    return int(mm.group(1)) * {"us": 0.001, "ms": 1, None: 1, "s": 1000, "min": 60000, "h": 3600000, "d": 86400000}[mm.group(2)]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    raw = conn.execute("SHOW log_min_duration_statement").fetchone()[0]
    v = to_ms(raw)
    if v is None or not (0 <= v <= 1000):
        sys.exit(f"FAIL: log_min_duration_statement must be 0..1000ms, got {raw!r}")
    conn.execute(f"SELECT pg_sleep({(v + 300) / 1000:.3f}), '{m}'")
PY
sleep 1
docker compose logs --no-color db > "$TMP_DIR/db.log"
if ! grep -F "zq4slow${RUN_ID}" "$TMP_DIR/db.log" > "$TMP_DIR/db_probe.log"; then
  echo "FAIL: DB log has no line for the slow probe zq4slow${RUN_ID}" >&2
  exit 1
fi
if ! grep -q "duration:" "$TMP_DIR/db_probe.log"; then
  echo "FAIL: DB log lacks a 'duration:' line for the slow probe zq4slow${RUN_ID}" >&2
  exit 1
fi
echo "PASS [4b]: DB recorded the slow probe statement with its duration."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
