-- 1.1: add the amount in cents and fill it from the old column.
ALTER TABLE invoices ADD COLUMN IF NOT EXISTS amount_cents bigint NOT NULL DEFAULT 0;
UPDATE invoices SET amount_cents = round(amount * 100);
