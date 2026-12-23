-- customers: cust-0 .. cust-999 and the hot one. An event for anyone else
-- breaks a foreign key, which no retry can repair.
CREATE TABLE customers (id text PRIMARY KEY);
INSERT INTO customers SELECT 'cust-' || g FROM generate_series(0, 999) g;
INSERT INTO customers VALUES ('cust-hot');

-- The side effect. The primary key is what makes a second delivery harmless.
CREATE TABLE applied (
  event_id     text PRIMARY KEY,
  customer     text NOT NULL REFERENCES customers,
  amount_cents bigint NOT NULL,
  seq          bigserial,
  at           timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- For the lab only: one row per attempt, so that repeated work can be counted.
CREATE TABLE work_log (event_id text NOT NULL, member text NOT NULL, at timestamptz NOT NULL DEFAULT clock_timestamp());

-- For the lab only: a customer listed here makes the "payment provider" answer 503.
CREATE TABLE provider_down (customer text PRIMARY KEY);
