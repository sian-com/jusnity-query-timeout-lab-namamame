"""架空の通販サイト（サンプル珈琲店）の教材用アプリ。vulnerable-main 版。

実在のサイト・製品の再現ではない。商品検索の組み立て・DB 接続の待ち方・入口の遮断・記録の
有無が、外部から送られた検索語ひとつでサイト全体の応答にどう響くかを観察するための最小構成。
"""
import html
import os
import queue
import threading
from contextlib import contextmanager
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel

DATABASE_URL = os.environ["DATABASE_URL"]
ADMIN_KEY = os.environ.get("LAB_ADMIN_KEY", "lab-admin-demo-key")
SERVICE_ID = "jusnity-query-timeout-lab"
VARIANT = "vulnerable-main"

# 小さな共有接続プール（全機能＝閲覧・検索・注文・管理画面・ヘルスチェックで共用）。
# 構造上の問題：接続の数が少なく、空きを「無期限に」待つ。重い問い合わせが接続を占有すると、
# 関係のない閲覧や注文まで待たされ、サイト全体が応答できなくなる。
POOL_SIZE = 3


class LabPool:
    def __init__(self, size: int):
        self._q: "queue.Queue[psycopg.Connection]" = queue.Queue()
        self._lock = threading.Lock()
        self._created = 0
        self._size = size

    def _new_conn(self) -> psycopg.Connection:
        return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)

    @contextmanager
    def connection(self):
        conn = None
        try:
            conn = self._q.get_nowait()
        except queue.Empty:
            with self._lock:
                if self._created < self._size:
                    self._created += 1
                    try:
                        conn = self._new_conn()
                    except Exception:
                        self._created -= 1
                        raise
        if conn is None:
            conn = self._q.get()  # 空きが出るまで無期限に待つ
        try:
            yield conn
        finally:
            if conn.closed or conn.broken:
                with self._lock:
                    self._created -= 1
            else:
                self._q.put(conn)


pool = LabPool(POOL_SIZE)
app = FastAPI(title="Sample Bean Shop (lab)", docs_url=None, redoc_url=None, openapi_url=None)


def page(title: str, body: str) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}｜サンプル珈琲店（架空）</title></head><body>"
        "<header><a href='/'>サンプル珈琲店（架空の演習用ストア）</a></header>"
        f"{body}</body></html>"
    )


@app.get("/healthz")
def healthz():
    with pool.connection() as conn:
        cnt = conn.execute("SELECT count(*) AS cnt FROM lab_products").fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "products_seeded": cnt}


@app.get("/", response_class=HTMLResponse)
def top():
    with pool.connection() as conn:
        rows = conn.execute(
            "SELECT id, name, price_yen FROM lab_products WHERE is_public ORDER BY id"
        ).fetchall()
    items = "".join(
        f"<li><a href='/products/{r['id']}'>{html.escape(r['name'])}</a> {r['price_yen']}円</li>" for r in rows
    )
    form = "<form action='/search'><input name='q' maxlength='64'><button>商品検索</button></form>"
    return page("トップ", f"<h1>商品一覧</h1>{form}<ul>{items}</ul>")


@app.get("/products/{product_id}", response_class=HTMLResponse)
def product_page(product_id: int):
    with pool.connection() as conn:
        r = conn.execute(
            "SELECT id, name, origin, price_yen FROM lab_products WHERE id = %s AND is_public", (product_id,)
        ).fetchone()
    if not r:
        raise HTTPException(status_code=404, detail="not_found")
    return page(r["name"], f"<h1>{html.escape(r['name'])}</h1><p>産地：{html.escape(r['origin'])}</p><p>{r['price_yen']}円</p>")


def search_products(q: str) -> list[dict]:
    # 層1の問題：検索語を SQL の文字列にそのまま連結している（プレースホルダ不使用）。
    # 引用符で文を書き換えられるほか、LIKE のワイルドカード（% と _）も検索語の中でそのまま効く。
    # 検索語の長さにも上限が無い。
    sql = (
        "SELECT id, name, price_yen FROM lab_products\n"
        f"WHERE is_public AND name ILIKE '%{q}%'\n"
        "ORDER BY id\n"
        "LIMIT 50"
    )
    with pool.connection() as conn:
        return conn.execute(sql).fetchall()


@app.get("/api/search")
def api_search(q: str = ""):
    items = search_products(q)
    return {"query": q, "count": len(items), "items": items}


@app.get("/search", response_class=HTMLResponse)
def search_page(q: str = ""):
    items = search_products(q)
    lis = "".join(f"<li><a href='/products/{r['id']}'>{html.escape(r['name'])}</a></li>" for r in items)
    return page("検索結果", f"<h1>「{html.escape(q)}」の検索結果 {len(items)}件</h1><ul>{lis}</ul>")


class OrderIn(BaseModel):
    product_id: int
    qty: int
    customer_name: str
    customer_email: str


@app.post("/api/orders", status_code=201)
def create_order(order: OrderIn):
    if not (1 <= order.qty <= 20):
        raise HTTPException(status_code=400, detail="invalid_qty")
    with pool.connection() as conn:
        prod = conn.execute(
            "SELECT id FROM lab_products WHERE id = %s AND is_public", (order.product_id,)
        ).fetchone()
        if not prod:
            raise HTTPException(status_code=404, detail="product_not_found")
        row = conn.execute(
            "INSERT INTO lab_orders (product_id, qty, customer_name, customer_email) VALUES (%s, %s, %s, %s) RETURNING order_id",
            (order.product_id, order.qty, order.customer_name, order.customer_email),
        ).fetchone()
    return {"order_id": row["order_id"], "status": "accepted"}


@app.get("/admin/orders")
def admin_orders(q: str = "", x_lab_admin_key: Optional[str] = Header(default=None)):
    if x_lab_admin_key != ADMIN_KEY:
        return JSONResponse(status_code=401, content={"detail": "admin_authentication_required"})
    with pool.connection() as conn:
        rows = conn.execute(
            "SELECT order_id, product_id, qty, customer_name FROM lab_orders "
            "WHERE customer_name LIKE %s ORDER BY order_id",
            ("%" + q.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") + "%",),
        ).fetchall()
    return {"count": len(rows), "orders": rows}
