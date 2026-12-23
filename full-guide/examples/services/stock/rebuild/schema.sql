-- Two warehouses, three books, and a record of the transfers that were made.
-- Given: your answer may add constraints to these tables.
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS rebuild CASCADE;
CREATE SCHEMA rebuild;
CREATE TABLE rebuild.warehouse_stock (
    warehouse text NOT NULL,
    book      int  NOT NULL,
    qty       int  NOT NULL CHECK (qty >= 0),
    PRIMARY KEY (warehouse, book)
);
CREATE TABLE rebuild.transfers (
    request_id int  NOT NULL,
    book       int  NOT NULL,
    src        text NOT NULL,
    dst        text NOT NULL,
    qty        int  NOT NULL
);
INSERT INTO rebuild.warehouse_stock
SELECT w, b, 500 FROM unnest(ARRAY['east','west']) w, generate_series(1, 3) b;
