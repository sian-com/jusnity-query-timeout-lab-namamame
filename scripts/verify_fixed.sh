#!/usr/bin/env bash
# 修正済み構成の4つの層を、それぞれ独立に検証する（どれか1層の修正を戻すと、その層の検査で失敗する）。
# 実装の形（版の名前・エラーの本文・記録の形式）ではなく、外から見た振る舞いで判定する。
# main で直した構成にも、取り出して `LAB_ROOT=<リポジトリ> bash verify_fixed.sh` で当てられる。
# 手元の Docker 環境（127.0.0.1）専用。第三者が管理するシステムには絶対に実行しないこと。
set -euo pipefail

cd "${LAB_ROOT:-$(dirname "$0")/..}"
PORT="${LAB_PORT:-20620}"
DIRECT_PORT="${LAB_DIRECT_PORT:-20621}"
BASE_URL="http://127.0.0.1:${PORT}"
RUN_ID="$(date +%s)$$"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Docker Engine 28.0.0 未満では、127.0.0.1 に公開したポートへ同じ L2 セグメントの他端末から届く場合がある。
engine="$(docker version --format '{{.Server.Version}}' 2>/dev/null || true)"
engine_major="${engine%%.*}"
if ! [[ "$engine_major" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read the Docker Engine version (is the Docker daemon running?)" >&2
  exit 1
fi
if (( engine_major < 28 )); then
  if [[ "${LAB_ALLOW_OLD_ENGINE:-0}" != "1" ]]; then
    echo "ERROR: Docker Engine ${engine} is older than 28.0.0. Upgrade, or set LAB_ALLOW_OLD_ENGINE=1 only on an isolated machine." >&2
    exit 1
  fi
  echo "WARNING: Docker Engine ${engine} < 28.0.0 (LAB_ALLOW_OLD_ENGINE=1). Run only on an isolated machine." >&2
fi

echo "=== [0] Waiting for service readiness (${BASE_URL}/healthz) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/healthz" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-query-timeout-lab" and d.get("products_seeded")==8 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-query-timeout-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

echo "=== [1] Layer 1: search SQL is parameterized, LIKE wildcards are literal, length is capped (tested directly at the app, bypassing the gateway) ==="
docker compose exec -T api python3 - <<'PY'
import json, sys, threading, time, urllib.error, urllib.parse, urllib.request

BASE = "http://127.0.0.1:8000"
HIDDEN = "LAB-HIDDEN-01"
REJECT = (400, 422)
# HTML 画面で商品を見分ける語（検索語そのものには含まれない）
PUBLIC_TOKENS = ["イルガチェフェ", "サントス", "ケニア AA", "グアテマラ", "ゲイシャ", "アラビカ ブレンド", "マンデリン"]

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

def html_tokens(body):
    return [t for t in PUBLIC_TOKENS if t in body]

# 1) 注入の試み：文字どおりの検索語として扱う（200）か、入力検査で拒否する（400/422）。
#    どちらでも時間がかからず、非公開商品が返らず、500 にならない。
#    200 のときは文字どおりの一致だけ（引用符ひとつは商品名 St. Ann's に一致するのが正しい）。
inj = {
    "' || (SELECT '' FROM pg_sleep(4)) || '": ([], []),
    "x'; SELECT pg_sleep(4); --": ([], []),
    "zz' OR TRUE --": ([], []),
    "'": (["St. Ann's Estate ケニア AA"], ["ケニア AA"]),
    "\\": ([], []),
}
for q, (want_api, want_html) in inj.items():
    for path in ("/api/search", "/search"):
        st, body, el = get(path, q)
        if st not in (200,) + REJECT:
            sys.exit(f"FAIL: injection-like term {q!r} on {path} expected HTTP 200 (plain text) or 400/422 (rejected), got {st}")
        if el >= 1.5:
            sys.exit(f"FAIL: injection-like term {q!r} on {path} took {el:.2f}s (SQL was executed?)")
        if HIDDEN in body:
            sys.exit(f"FAIL: injection-like term {q!r} on {path} exposed the non-public product")
        if st == 200:
            got = names(body) if path == "/api/search" else html_tokens(body)
            want = want_api if path == "/api/search" else want_html
            if got != want:
                sys.exit(f"FAIL: injection-like term {q!r} on {path} expected literal matches {want}, got {got}")

# 2) ワイルドカードは文字どおり（ワイルドカードとして効けば複数件・全件に当たる語を使う）
wild = {"St%Estate": [], "G_": [], "%%": [], "_%_": [], "%": ["100% アラビカ ブレンド"], "_": []}
for q, want in wild.items():
    st, body, _ = get("/api/search", q)
    if st != 200 or names(body) != want:
        sys.exit(f"FAIL: wildcard term {q!r} expected HTTP 200 with {want}, got {st} {names(body)}")
st, body, _ = get("/search", "%")
if st != 200 or html_tokens(body) != ["アラビカ ブレンド"]:
    sys.exit(f"FAIL: HTML search for '%' expected only the 100% product, got {st} {html_tokens(body)}")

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
for q, want in (("St. Ann's", ["ケニア AA"]), ("100%", ["アラビカ ブレンド"]), ("マンデリン", ["マンデリン"])):
    st, body, _ = get("/search", q)
    if st != 200 or html_tokens(body) != want or HIDDEN in body:
        sys.exit(f"FAIL: HTML search {q!r} expected HTTP 200 listing {want}, got {st} {html_tokens(body)}")

# 4) 長さの上限（64文字まで可、65文字以上は 400 または 422。本文の形は問わない）
for path in ("/api/search", "/search"):
    st, body, _ = get(path, "a" * 64)
    if st != 200:
        sys.exit(f"FAIL: 64-char term on {path} expected HTTP 200, got {st}")
    for n_chars in (65, 500):
        st, body, _ = get(path, "a" * n_chars)
        if st not in REJECT:
            sys.exit(f"FAIL: {n_chars}-char term on {path} expected HTTP 400 or 422, got {st}")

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
if st != 200 or el >= 1.0 or any(r[0] not in (200,) + REJECT or r[2] >= 1.5 for r in results):
    sys.exit(f"FAIL: concurrent injection-like searches stalled the site (product page {st} in {el:.2f}s; searches {[(r[0], round(r[2], 2)) for r in results]})")
print("PASS [1]: 5 injection-like terms on /api/search and /search were plain text or rejected (<1.5s, literal matches only, no 500), 7 wildcard checks were literal, 9 normal searches matched, 64/65/500-char boundary held on both paths, and 3 concurrent attempts did not stall /products/1.")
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

    # 正の対照：アプリに要る操作（商品の読み取り、管理画面の列の読み取り、注文の追加）はできる
    if conn.execute("SELECT count(*) FROM lab_products").fetchone()[0] != 8:
        sys.exit("FAIL: normal SELECT on lab_products failed")
    try:
        conn.execute("SELECT order_id, product_id, qty, customer_name FROM lab_orders LIMIT 1").fetchall()
        with conn.transaction():
            conn.execute(
                "INSERT INTO lab_orders (product_id, qty, customer_name, customer_email) "
                "VALUES (2, 1, '検証 太郎', 'probe@example.invalid') RETURNING order_id"
            ).fetchone()
            raise psycopg.Rollback()
    except psycopg.Error as e:
        sys.exit(f"FAIL: operations the app needs were denied (sqlstate={e.sqlstate}): {e}")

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
        ("insert_products", "INSERT INTO lab_products (id, name, origin, price_yen) VALUES (99, 'probe', 'probe', 1)"),
        ("delete_orders", "DELETE FROM lab_orders"),
        ("update_orders", "UPDATE lab_orders SET qty = 99"),
        ("truncate_orders", "TRUNCATE lab_orders"),
        ("create_table", "CREATE TABLE lab_probe_tmp (x int)"),
        ("create_temp_table", "CREATE TEMP TABLE lab_probe_tmp (x int)"),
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
print(f"PASS [2]: statement_timeout={raw}, pg_sleep(8) canceled with 57014 in time, role is not SUPERUSER, needed reads/insert work, and {len(denied)} unneeded operations were denied with 42501.")
PY

echo "=== [3] Layer 3: gateway blocks attack strings before the app, no bypass route, zero false positives on past normal requests ==="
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
    (f"{m}n02", "GET", "/products/3", None, {}, 200, "Estate ケニア AA"),
    (f"{m}n03", "GET", "/api/search?q=" + qp("Select Reserve"), None, {}, 200, "Select Reserve グアテマラ"),
    (f"{m}n04", "GET", "/api/search?q=" + q("Union Hill"), None, {}, 200, "Union Hill ゲイシャ パナマ"),
    (f"{m}n05", "GET", "/api/search?q=" + qp("St. Ann's Estate"), None, {}, 200, "St. Ann's Estate ケニア AA"),
    (f"{m}n06", "GET", "/api/search?q=" + q("100% アラビカ"), None, {}, 200, "100% アラビカ ブレンド"),
    (f"{m}n07", "GET", "/api/search?q=" + qp("ブラジル サントス"), None, {}, 200, "ブラジル サントス No.2"),
    (f"{m}n08", "GET", "/search?q=" + q("マンデリン"), None, {}, 200, "マンデリン G1"),
    (f"{m}n09", "POST", "/api/orders", order, {"Content-Type": "application/json"}, 201, "accepted"),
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
def inspect(cid, fmt):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", fmt, cid], text=True)) or {}
def ports(cid):
    return inspect(cid, "{{json .NetworkSettings.Ports}}")
if any(v for v in ports(api_cid).values()):
    sys.exit(f"FAIL: api has published host ports: {ports(api_cid)}")
if any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: db has published host ports: {ports(db_cid)}")
gp = ports(gw_cid)
published = {k: v for k, v in gp.items() if v}
b = published.get("8080/tcp") or []
if set(published) != {"8080/tcp"} or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {gp}")
api_nets = sorted(inspect(api_cid, "{{json .NetworkSettings.Networks}}"))
if not api_nets:
    sys.exit("FAIL: api is attached to no network")
not_internal = [n for n in api_nets
                if subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", n], text=True).strip() != "true"]
if not_internal:
    sys.exit(f"FAIL: api is attached to non-internal networks (it can reach outside): {not_internal}")
print(f"PASS [3c-1]: api/db have no host ports, gateway is 127.0.0.1:{port} only, api networks are all internal: {api_nets}")
PY
set +e
curl -sS -m 2 -o /dev/null "http://127.0.0.1:${DIRECT_PORT}/healthz" 2>/dev/null
direct_rc=$?
set -e
if [[ "$direct_rc" -ne 7 ]]; then
  echo "FAIL: expected direct port ${DIRECT_PORT} to refuse connections (curl rc=7), got rc=${direct_rc}" >&2
  exit 1
fi
# 外への経路：外部のサーバーへ実際に接続を試みる代わりに、api コンテナの経路表に既定の経路（0.0.0.0/0・::/0）が無いことを確かめる。
docker compose exec -T api python3 - <<'PY'
import sys
default = []
for line in open("/proc/net/route").read().splitlines()[1:]:
    f = line.split()
    if len(f) > 3 and f[1] == "00000000" and int(f[3], 16) & 0x1:  # 宛先 0.0.0.0、RTF_UP
        default.append(f"ipv4 via {f[0]}")
try:
    for line in open("/proc/net/ipv6_route").read().splitlines():
        f = line.split()
        # 宛先 ::/0、RTF_UP あり、RTF_REJECT（0x200）なし
        if len(f) >= 10 and f[0] == "0" * 32 and f[1] == "00" and int(f[8], 16) & 0x1 and not int(f[8], 16) & 0x200:
            default.append(f"ipv6 via {f[9]}")
except FileNotFoundError:
    pass
if default:
    sys.exit(f"FAIL: api container has a default route (it can reach outside): {default}")
PY
pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 is running as root (uid=${pid1_uid})" >&2
  exit 1
fi
echo "PASS [3c-2]: direct port ${DIRECT_PORT} refuses, api has no default route to the outside, api runs as uid ${pid1_uid}."

# 観察：文字列の規則では止めきれない形。ゲートウェイを通ってアプリに届いても、層1で無害に終わること。
# （より強い規則で 403 にしても合格。届いた件数を表示する）
python3 - "$BASE_URL" <<'PY'
import sys, time, urllib.error, urllib.request
base = sys.argv[1]
bypass = {
    "letter-encoded pg_sleep (%70g_sleep)": "/api/search?q=zz%27%20%41ND%201=(SELECT%201%20FROM%20%70g_sleep(4))%20%41ND%20%27a%27=%27a",
    "letter-encoded OR (%4fR)": "/api/search?q=zz%27%20%4fR%20%271%27=%271",
    "form-feed whitespace (UNION%0cSELECT)": "/api/search?q=zz%27%20UNION%0cSELECT%201,name,2%20FROM%20lab_products%20WHERE%20%27a%27=%27a",
    "no whitespace (union(select)": "/search?q=zz%27%20union(select%201,name,2%20from%20lab_products%20where%20%27a%27=%27a)",
}
passed = []
for label, pq in bypass.items():
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(base + pq, timeout=15) as r:
            st, body = r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        st, body = e.code, e.read().decode("utf-8", "replace")
    el = time.monotonic() - t0
    if st == 403:
        continue
    if st not in (200, 400, 422) or el >= 1.5 or "LAB-HIDDEN-01" in body:
        sys.exit(f"FAIL: bypass form {label!r} passed the gateway and was not harmless (status={st}, {el:.2f}s)")
    passed.append(label)
print(f"PASS [3d]: {len(passed)} of {len(bypass)} bypass forms passed the gateway rules ({'; '.join(passed) or 'none'}) and were harmless at the app (layer 1).")
PY

echo "=== [4] Layer 4: gateway access log (URI, status, bytes, request_time) and DB slow-query log ==="
m4="zq4v${RUN_ID}"
probe="$(curl -sS -o /dev/null -w '%{http_code} %{size_download}' -m 5 "${BASE_URL}/api/search?q=${m4}")"
code="${probe%% *}"
size="${probe##* }"
if [[ "$code" != "200" ]]; then
  echo "FAIL: log probe request expected HTTP 200, got ${code}" >&2
  exit 1
fi
sleep 1
docker compose logs --no-color gateway > "$TMP_DIR/gw.log"
python3 - "$TMP_DIR/gw.log" "$m4" "$size" <<'PY'
import pathlib, re, sys
log, m, size = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace"), sys.argv[2], sys.argv[3]
lines = [ln for ln in log.splitlines() if m in ln]
if len(lines) != 1:
    sys.exit(f"FAIL: expected exactly 1 gateway access log line for {m}, got {len(lines)}")
line = lines[0]
rest = line.replace(m, "")
checks = {
    "request_uri with query string": f"/api/search?q={m}" in line,
    "status 200": bool(re.search(r"(?<![\d.])200(?![\d.])", rest)),
    f"body bytes {size}": bool(re.search(rf"(?<![\d.]){re.escape(size)}(?![\d.])", rest)),
    # request_time は名前付きで（request_time・req_time・rtime・rt）。IP アドレスや upstream_response_time には当てない。
    "request_time (named, seconds with ms)": bool(re.search(r"(?<![A-Za-z0-9_])(request_time|req_time|rtime|rt)\W{0,4}\d+\.\d{3}(?![\d.])", rest)),
}
bad = [k for k, ok in checks.items() if not ok]
if bad:
    sys.exit(f"FAIL: gateway access log line lacks {bad}: {line[-300:]}")
print(f"PASS [4a]: gateway logged request_uri/status/body bytes/request_time: {line[line.find('{') if '{' in line else 0:][:220]}")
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
    # 閾値を少し超える問い合わせを流す。層2の上限（例：1s）に打ち切られないよう、この取引の間だけ上限を延ばす。
    with conn.transaction():
        conn.execute("SET LOCAL statement_timeout = '30s'")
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
