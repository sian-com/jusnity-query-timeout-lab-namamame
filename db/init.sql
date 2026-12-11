-- 教材用の架空データベース初期化スクリプト（実在の店舗・商品・人物・認証情報は一切含まない）
-- vulnerable-main 版

-- 層2の問題：アプリ接続ロールがスーパーユーザーで、問い合わせの実行時間に上限（statement_timeout）が無い。
-- 1件の重い問い合わせが、終わるまで接続を占有し続ける。
CREATE ROLE lab_app WITH SUPERUSER LOGIN PASSWORD 'lab_app_demo_pass';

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

-- スーパーユーザーなので個別の GRANT は不要（ここが問題）。
