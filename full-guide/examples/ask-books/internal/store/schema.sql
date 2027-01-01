CREATE EXTENSION IF NOT EXISTS vector;

-- The documents as their owners last handed them in. This is the truth; the
-- passages below are built from it and can be built again.
CREATE TABLE IF NOT EXISTS sources (
  tenant     text NOT NULL,
  doc        text NOT NULL,
  body       text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  deleted    boolean NOT NULL DEFAULT false,
  PRIMARY KEY (tenant, doc)
);

-- One row for each way of cutting and embedding that is kept up to date. The
-- service answers from the active one, and there is at most one.
CREATE TABLE IF NOT EXISTS indexes (
  name   text PRIMARY KEY,
  words  int NOT NULL,
  model  text NOT NULL,
  active boolean NOT NULL DEFAULT false
);
CREATE UNIQUE INDEX IF NOT EXISTS one_active ON indexes (active) WHERE active;

-- Which version of each source an index holds. A source that is newer than
-- this row, or has none, is work to do.
CREATE TABLE IF NOT EXISTS built (
  index_name text NOT NULL REFERENCES indexes ON DELETE CASCADE,
  tenant     text NOT NULL,
  doc        text NOT NULL,
  source_at  timestamptz NOT NULL,
  PRIMARY KEY (index_name, tenant, doc)
);

CREATE TABLE IF NOT EXISTS passages (
  id         bigserial PRIMARY KEY,
  index_name text NOT NULL REFERENCES indexes ON DELETE CASCADE,
  tenant     text NOT NULL,
  doc        text NOT NULL,
  ord        int NOT NULL,
  splitter   text NOT NULL,
  model      text NOT NULL,
  body       text NOT NULL,
  -- Both models of this lab give 384 numbers. The column cannot tell them
  -- apart; only the model column can.
  embedding  vector(384) NOT NULL,
  words      tsvector GENERATED ALWAYS AS (to_tsvector('english', body)) STORED
);
CREATE UNIQUE INDEX IF NOT EXISTS passages_once ON passages (index_name, tenant, doc, ord);
CREATE INDEX IF NOT EXISTS passages_words ON passages USING gin (words);

-- The service reads as ask_reader, which owns nothing. The owner of a table
-- and superusers pass row-level security, so the service must be neither. With
-- app.tenant unset, current_setting returns null, or an empty string on a
-- connection that served a tenant before, and no row matches.
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'ask_reader') THEN
    CREATE ROLE ask_reader LOGIN;
  END IF;
END $$;
GRANT SELECT ON indexes, passages TO ask_reader;
ALTER TABLE passages ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS own_tenant ON passages;
CREATE POLICY own_tenant ON passages FOR SELECT TO ask_reader
  USING (tenant = current_setting('app.tenant', true));
