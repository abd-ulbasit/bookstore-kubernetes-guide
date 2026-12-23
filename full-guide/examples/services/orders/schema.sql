CREATE TABLE IF NOT EXISTS orders (
    id         bigserial   PRIMARY KEY,
    book_id    int         NOT NULL,
    qty        int         NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    -- pending until the broker has confirmed the event, or has not.
    status     text        NOT NULL DEFAULT 'pending'
);
CREATE TABLE IF NOT EXISTS books (
    id    int  PRIMARY KEY,
    title text NOT NULL
);
INSERT INTO books (id, title)
SELECT n, 'book ' || n FROM generate_series(1, 100) AS n
ON CONFLICT DO NOTHING;
