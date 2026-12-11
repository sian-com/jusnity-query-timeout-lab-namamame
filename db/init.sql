-- 教材用の架空データベース初期化スクリプト（実在の店舗・商品・人物・認証情報は一切含まない）
-- hardened-solution 版

-- 層2の修正：アプリ接続ロールを非スーパーユーザーにし、問い合わせの実行時間に上限を設ける。
-- 公式発表の対策は「上限時間（60秒）」。このラボは検証を短時間で終えるため 3秒にしている（教材上の値）。
CREATE ROLE lab_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD 'lab_app_demo_pass';
ALTER ROLE lab_app SET statement_timeout = '3s';
ALTER ROLE lab_app SET lock_timeout = '2s';
ALTER ROLE lab_app SET idle_in_transaction_session_timeout = '10s';

CREATE TABLE lab_products (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL,
    origin TEXT NOT NULL,
    price_yen INTEGER NOT NULL,
    is_public BOOLEAN NOT NULL DEFAULT TRUE
);

INSERT INTO lab_products (id, name, origin, price_yen, is_public) VALUES
    (1, 'エチオピア イルガチェフェ G1', 'サンプル高原（架空）', 1800, TRUE),
    (2, 'ブラジル サントス No.2', 'サンプル農園（架空）', 1200, TRUE),
    (3, 'St. Ann''s Estate ケニア AA', 'サンプル丘陵（架空）', 2100, TRUE),
    (4, 'Select Reserve グアテマラ', 'サンプル火山帯（架空）', 1900, TRUE),
    (5, 'Union Hill ゲイシャ パナマ', 'サンプル渓谷（架空）', 4800, TRUE),
    (6, '100% アラビカ ブレンド', 'サンプル焙煎所（架空）', 1500, TRUE),
    (7, 'マンデリン G1', 'サンプル島（架空）', 1700, TRUE),
    (8, '試作ロット LAB-HIDDEN-01（非公開）', '社外秘の試作（架空）', 9999, FALSE);

CREATE TABLE lab_orders (
    order_id SERIAL PRIMARY KEY,
    product_id INTEGER NOT NULL REFERENCES lab_products(id),
    qty INTEGER NOT NULL,
    customer_name TEXT NOT NULL,
    customer_email TEXT NOT NULL,
    customer_phone TEXT NOT NULL DEFAULT '090-0000-0000',
    customer_address TEXT NOT NULL DEFAULT '東京都サンプル区',
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO lab_orders (product_id, qty, customer_name, customer_email, customer_phone, customer_address) VALUES
    (1, 2, '山田 太郎', 'taro.yamada@example.invalid', '090-0000-0011', '東京都サンプル区1-1-1'),
    (6, 1, '佐藤 花子', 'hanako.sato@example.invalid', '090-0000-0022', '東京都サンプル区2-2-2'),
    (3, 3, '鈴木 一郎', 'ichiro.suzuki@example.invalid', '090-0000-0033', '東京都サンプル区3-3-3');

-- 層2の修正（教材用に足した関連対策）：必要なテーブルへの必要な操作だけを許可する。
REVOKE ALL ON SCHEMA public FROM PUBLIC;
-- 一時表を作る権限（TEMPORARY）は初めから全員（PUBLIC）に与えられているため、これも取り消す。
REVOKE TEMPORARY ON DATABASE lab_shop FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO lab_app;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
GRANT SELECT ON lab_products TO lab_app;
GRANT SELECT (order_id, product_id, qty, customer_name) ON lab_orders TO lab_app;
GRANT INSERT (product_id, qty, customer_name, customer_email) ON lab_orders TO lab_app;
GRANT USAGE ON SEQUENCE lab_orders_order_id_seq TO lab_app;
