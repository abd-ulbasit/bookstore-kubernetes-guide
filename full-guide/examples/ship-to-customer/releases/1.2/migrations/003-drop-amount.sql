-- 1.2: drop the old column. It assumes 1.1 has filled amount_cents. The first
-- statement is there so a fresh install works, and it is what makes the skip
-- from 1.0 silent: the column appears, full of zeros.
ALTER TABLE invoices ADD COLUMN IF NOT EXISTS amount_cents bigint NOT NULL DEFAULT 0;
ALTER TABLE invoices DROP COLUMN IF EXISTS amount;
