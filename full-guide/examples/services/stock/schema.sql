-- Tables of the stock service. Run as the owner role, not as a superuser.
-- Every table carries the tenant, and every key starts with it.
CREATE TABLE books (
    tenant  text NOT NULL,
    id      int  NOT NULL,
    title   text NOT NULL,
    stock   int  NOT NULL,
    version int  NOT NULL DEFAULT 0, -- grows with every change of the row
    PRIMARY KEY (tenant, id),
    -- The last guard. It stops a negative number, not a lost update.
    CONSTRAINT stock_not_negative CHECK (stock >= 0)
);

CREATE TABLE orders (
    id         bigserial   PRIMARY KEY,
    tenant     text        NOT NULL,
    customer   text        NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
-- The order of GET /orders, newest first.
CREATE INDEX orders_page ON orders (tenant, created_at DESC, id DESC);

CREATE TABLE order_lines (
    order_id bigint NOT NULL REFERENCES orders (id) ON DELETE CASCADE,
    tenant   text   NOT NULL,
    book_id  int    NOT NULL,
    qty      int    NOT NULL CHECK (qty > 0),
    PRIMARY KEY (order_id, book_id)
);

-- One row for each key a tenant has used. It is written in the same
-- transaction as the order, so both exist or neither does.
CREATE TABLE idempotency_keys (
    tenant     text        NOT NULL,
    key        text        NOT NULL,
    body_hash  bytea       NOT NULL,
    response   text        NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant, key)
);

CREATE TABLE carts (
    id       bigserial PRIMARY KEY,
    tenant   text NOT NULL,
    customer text NOT NULL,
    status   text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed'))
);
-- A partial unique index: any number of closed carts, one open cart.
CREATE UNIQUE INDEX one_open_cart ON carts (tenant, customer) WHERE status = 'open';

GRANT SELECT, INSERT, UPDATE ON books, orders, order_lines, idempotency_keys, carts TO stock_app;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO stock_app;
