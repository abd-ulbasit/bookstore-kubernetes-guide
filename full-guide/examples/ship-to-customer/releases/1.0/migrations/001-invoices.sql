-- 1.0: invoices, with the amount in currency units.
CREATE TABLE IF NOT EXISTS invoices (id bigserial PRIMARY KEY, customer text NOT NULL, amount numeric(12,2));
