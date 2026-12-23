SELECT count(*), sum(total_cents) FROM orders
WHERE date(created_at AT TIME ZONE 'UTC') = date '2025-06-01';
