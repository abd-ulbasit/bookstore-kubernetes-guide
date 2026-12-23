-- Two ordinary roles: one owns the tables, one serves requests. Neither is a
-- superuser. The password comes from PGPASSWORD, so it is in no file.
\getenv pw PGPASSWORD
CREATE ROLE stock_owner LOGIN PASSWORD :'pw';
CREATE ROLE stock_app LOGIN PASSWORD :'pw';
GRANT CREATE, USAGE ON SCHEMA public TO stock_owner;
GRANT USAGE ON SCHEMA public TO stock_app;
