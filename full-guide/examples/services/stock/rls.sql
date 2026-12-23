-- Row level security: the database filters by tenant too. The service sets
-- app.tenant in each transaction. Unset, it matches no row.
-- FORCE makes the policy apply to the table owner. A superuser, or a role with
-- BYPASSRLS, is never filtered.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['books', 'orders', 'order_lines', 'idempotency_keys', 'carts'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY by_tenant ON %I
        USING (tenant = current_setting(''app.tenant'', true))
        WITH CHECK (tenant = current_setting(''app.tenant'', true))', t);
  END LOOP;
END $$;
