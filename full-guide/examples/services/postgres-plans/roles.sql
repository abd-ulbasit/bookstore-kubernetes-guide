-- Two roles, neither a superuser. The lab passes the password in PGPASSWORD, so
-- it is never written in a file or on a command line that the lab prints.
-- The server keeps this text in pg_stat_statements until it is reset; the lab resets it later.
\getenv pw PGPASSWORD
CREATE EXTENSION pg_stat_statements;

-- The application: reads and writes its own rows, owns nothing.
CREATE ROLE app LOGIN PASSWORD :'pw';
GRANT SELECT, INSERT, UPDATE, DELETE ON books, orders, inventory TO app;

-- For a person who reads plans. pg_read_all_stats shows other roles' statement
-- text in pg_stat_activity and pg_stat_statements, which is sensitive by itself.
CREATE ROLE plan_reader LOGIN PASSWORD :'pw';
GRANT pg_read_all_stats TO plan_reader;
GRANT SELECT ON books, orders, inventory TO plan_reader;
-- A default, not a limit: the role can change it in its own session.
ALTER ROLE plan_reader SET statement_timeout = '5s';
