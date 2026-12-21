#!/usr/bin/env bash
# Chapter 10.06, FinOps steps: the FOCUS 1.0 sample data queried with DuckDB.
# No cluster is needed and no cluster is touched.
#
# What it shows. A billing export in the FOCUS 1.0 format, read the way a
# FinOps engineer reads one before any dashboard: what the cost columns hold
# and which one is safe to use, cost by service and by tag, the share of spend
# that carries no tag, the largest day-over-day rise found and attributed to a
# sub-account and an instance type, the Kubernetes lines of the bill, and
# commitment sizing from the hourly on-demand baseline as arithmetic with an
# assumed discount. It also shows a read that fails on this file with the
# defaults (deliberate), and why.
#
# What it creates. A temporary directory with the DuckDB command-line client,
# the sample file and one DuckDB database file. It creates no namespace, no
# workload and no cluster, runs no kubectl or docker command, and deletes the
# directory at the end. The only network traffic is two downloads from GitHub,
# each checked against a SHA-256 before it is used. Nothing reaches a cloud.
#
# Where the data comes from. The FinOps Foundation's FOCUS-Sample-Data
# repository, directory FOCUS-1.0, license CC BY 4.0 (its license.md). The
# script pins the commit of the repository and the SHA-256 of
# focus_sample_100000.csv.gz, the README's "100,000 line sample". The data is
# anonymised real billing data of four providers and it is FOCUS 1.0: a later
# FOCUS version renames and adds columns (ProviderName, which this script uses,
# was removed in FOCUS 1.4), so the queries here are for this file only.
#
# Tools. DuckDB v2.0.1 from the release assets of github.com/duckdb/duckdb
# (MIT), checked against the SHA-256 listed on duckdb.org/docs/2.0/installation
# and in the release's asset digest. Linux amd64 and arm64 and macOS are
# supported; any other machine stops before a download. curl, tar and
# sha256sum (or shasum on macOS) are taken from the machine.
#
# Run it from anywhere. Its output is appended to the chapter's transcript as
# steps 4a to 4i. About a minute.
set +e

DUCKDB_TAG=v2.0.1
SAMPLE_COMMIT=adbdd17a132984d6e8583c149c236d2199c3f5bc
SAMPLE_FILE=focus_sample_100000.csv.gz
SAMPLE_SHA=76e9158659d40cdef0fecfe6fbc8b874a438ef9fb440205b9190ed1600bf6f8a
# What a commitment is assumed to save on the hours it covers. An assumption of
# this lab, not a quoted rate: change it and read the table again.
DISCOUNT=0.30

case "$(uname -s)-$(uname -m)" in
  Linux-x86_64)
    ASSET=duckdb-cli-linux-amd64.tar.gz
    ASSET_SHA=b676268be4d39e4e41a904442c9796c9914e645cc085c7505f048f2c992b5eca ;;
  Linux-aarch64|Linux-arm64)
    ASSET=duckdb-cli-linux-arm64.tar.gz
    ASSET_SHA=84e37891fcc45c887e30220f51a4914995cd8174139e87f8efd311ac83c956a7 ;;
  Darwin-*)
    ASSET=duckdb-cli-osx-universal.tar.gz
    ASSET_SHA=9d6ea079e8c3b5698f559fc64e7e5e43dd21a51e8a618b29b18de4716299ca40 ;;
  *) echo "unsupported machine: $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac
if command -v sha256sum >/dev/null 2>&1; then SHA256="sha256sum"; else SHA256="shasum -a 256"; fi

# Read a command from stdin, print it exactly as it runs, then run it.
run() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" 2>&1; echo; }
fail() { echo "FAIL: $*" >&2; exit 1; }

work=$(mktemp -d) && trap 'rm -rf "$work"' EXIT
cd "$work" || exit 2
export DUCKDB_TAG SAMPLE_COMMIT SAMPLE_FILE SAMPLE_SHA DISCOUNT ASSET ASSET_SHA SHA256
# duckdb: the client from the tarball. -no-agent keeps the output the same when
# an AI agent's environment variable is set (the client changes its output then).
duckdb() { "$work/bin/duckdb" -no-agent "$@"; }

echo '## step 4a: the client and the sample file, pinned and checked'
run <<'CMD'
curl -fsSL --proto '=https' --proto-redir '=https' -o "$ASSET" "https://github.com/duckdb/duckdb/releases/download/$DUCKDB_TAG/$ASSET"
echo "$ASSET_SHA  $ASSET" | $SHA256 -c -
CMD
echo "$ASSET_SHA  $ASSET" | $SHA256 -c - >/dev/null 2>&1 || { rm -f "$ASSET"; fail "the DuckDB archive does not match its pinned SHA-256"; }
mkdir bin && tar -xzf "$ASSET" -C bin || fail "could not unpack the DuckDB archive"
run <<'CMD'
duckdb --version
CMD
run <<'CMD'
curl -fsSL --proto '=https' --proto-redir '=https' -o focus.csv.gz "https://raw.githubusercontent.com/FinOps-Open-Cost-and-Usage-Spec/FOCUS-Sample-Data/$SAMPLE_COMMIT/FOCUS-1.0/$SAMPLE_FILE"
echo "$SAMPLE_SHA  focus.csv.gz" | $SHA256 -c -
CMD
echo "$SAMPLE_SHA  focus.csv.gz" | $SHA256 -c - >/dev/null 2>&1 || { rm -f focus.csv.gz; fail "the sample file does not match its pinned SHA-256"; }

echo '## step 4b: loading the file (a read with the defaults fails, deliberate)'
# DELIBERATE: the type detection looks at the first 20,480 lines only. A
# "NULL" in ContractedCost on line 93,345 breaks the DOUBLE it guessed.
run <<'CMD'
duckdb -c "SELECT sum(ContractedCost) FROM read_csv('focus.csv.gz', header=true)" 2>&1 | grep -E '^(Conversion Error|Error when converting)'
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
CREATE OR REPLACE TABLE focus AS
SELECT * REPLACE (
  CAST(BilledCost AS DOUBLE) AS BilledCost,
  CAST(EffectiveCost AS DOUBLE) AS EffectiveCost,
  CAST(ListCost AS DOUBLE) AS ListCost,
  CAST(ListUnitPrice AS DOUBLE) AS ListUnitPrice,
  CAST(ChargePeriodStart AS TIMESTAMP) AS ChargePeriodStart)
FROM read_csv('focus.csv.gz', header=true, all_varchar=true, nullstr=['NULL', '']);
SELECT ProviderName, count(*) AS rows_,
  min(ChargePeriodStart)::DATE AS first_day, max(ChargePeriodStart)::DATE AS last_day,
  string_agg(DISTINCT BillingCurrency, ',') AS currency
FROM focus GROUP BY 1 ORDER BY 2 DESC"
CMD
# Fail closed on the columns the later steps name (ContractedCost appears only
# in the failing read of step 4b): a file without one of them is not the file
# this lab was written for.
cols=$(duckdb focus.duckdb -noheader -csv -c "SELECT count(*) FROM information_schema.columns WHERE table_name='focus' AND column_name IN ('ProviderName','ServiceName','SubAccountName','ChargeCategory','ChargeDescription','ChargePeriodStart','BilledCost','EffectiveCost','ListCost','ListUnitPrice','PricingUnit','ResourceType','BillingCurrency','Tags')" 2>/dev/null)
[ "$cols" = 14 ] || fail "the sample file lacks a column this lab queries ($cols of 14 found)"

echo '## step 4c: which cost column to trust, before using it'
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT ChargeCategory, count(*) AS n, round(sum(ListCost),2) AS list_cost,
  round(sum(BilledCost),2) AS billed_cost, round(sum(EffectiveCost),2) AS effective_cost
FROM focus WHERE ProviderName='AWS' GROUP BY 1 ORDER BY 1"
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT count(*) AS usage_rows,
  count(*) FILTER (WHERE EffectiveCost = round(EffectiveCost)) AS whole_number_effective,
  count(*) FILTER (WHERE ListCost > 0 AND EffectiveCost = 0) AS zero_effective_with_list_cost
FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage'"
CMD

echo '## step 4d: cost by service and by tag'
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT ServiceName, count(*) AS n, round(sum(BilledCost),2) AS billed_cost
FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage'
GROUP BY 1 ORDER BY 3 DESC LIMIT 6"
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT coalesce(json_extract_string(Tags, '\$.environment'), '(no environment tag)') AS environment,
  count(*) AS n, round(sum(BilledCost),2) AS billed_cost
FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage'
GROUP BY 1 ORDER BY 3 DESC"
CMD

echo '## step 4e: tagging coverage, the share of spend with no tag'
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT ProviderName, round(sum(BilledCost),2) AS billed_cost,
  round(100 * coalesce(sum(BilledCost) FILTER (WHERE Tags IS NULL), 0) / sum(BilledCost), 1) AS pct_untagged,
  round(100 * coalesce(sum(BilledCost) FILTER (WHERE
    coalesce(json_extract_string(Tags, '\$.env'), json_extract_string(Tags, '\$.environment')) IS NULL), 0)
    / sum(BilledCost), 1) AS pct_no_env_key
FROM focus WHERE ChargeCategory='Usage' GROUP BY 1 ORDER BY 2 DESC"
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT k AS tag_key, count(*) AS rows_with_key
FROM (SELECT unnest(json_keys(Tags::JSON)) AS k FROM focus
      WHERE ProviderName='Microsoft' AND Tags IS NOT NULL)
GROUP BY 1 ORDER BY 2 DESC LIMIT 8"
CMD

echo '## step 4f: a day-over-day spike, found and attributed'
run <<'CMD'
duckdb focus.duckdb -markdown -c "
WITH d AS (SELECT ChargePeriodStart::DATE AS day, sum(BilledCost) AS cost
           FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage' GROUP BY 1)
SELECT day, round(cost, 2) AS cost, round(cost - lag(cost) OVER (ORDER BY day), 2) AS rise
FROM d ORDER BY rise DESC NULLS LAST LIMIT 3"
CMD
run <<'CMD'
spike=$(duckdb focus.duckdb -noheader -csv -c "
WITH d AS (SELECT ChargePeriodStart::DATE AS day, sum(BilledCost) AS cost
           FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage' GROUP BY 1)
SELECT day FROM d ORDER BY cost - lag(cost) OVER (ORDER BY day) DESC NULLS LAST LIMIT 1")
echo "largest rise: $spike"
duckdb focus.duckdb -markdown -c "
SELECT ServiceName, SubAccountName,
  regexp_extract(ChargeDescription, '([a-z0-9]+\.[a-z0-9]+) Instance Hour', 1) AS instance_type,
  round(coalesce(sum(BilledCost) FILTER (WHERE ChargePeriodStart::DATE = DATE '$spike'), 0)
      - coalesce(sum(BilledCost) FILTER (WHERE ChargePeriodStart::DATE = DATE '$spike' - 1), 0), 2) AS rise
FROM focus WHERE ProviderName='AWS' AND ChargeCategory='Usage'
  AND ChargePeriodStart::DATE IN (DATE '$spike', DATE '$spike' - 1)
GROUP BY ALL ORDER BY rise DESC NULLS LAST LIMIT 5"
CMD

echo '## step 4g: the Kubernetes lines of the bill'
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT regexp_replace(ChargeDescription, ' in .*', '') AS line, ListUnitPrice AS list_unit_price,
  PricingUnit AS unit, count(*) AS n, round(sum(BilledCost),2) AS billed_cost
FROM focus WHERE ProviderName='AWS' AND ServiceName LIKE '%Kubernetes%'
GROUP BY ALL ORDER BY 5 DESC"
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
SELECT count(*) AS rows_, count(*) FILTER (WHERE ResourceType='instance') AS instance_rows,
  count(*) FILTER (WHERE Tags ILIKE '%eks%' OR Tags ILIKE '%karpenter%' OR Tags ILIKE '%kubernetes.io%') AS rows_naming_a_cluster
FROM focus WHERE ProviderName='AWS' AND ServiceName='Amazon Elastic Compute Cloud'"
CMD

echo '## step 4h: commitment sizing from the hourly on-demand baseline'
# On-demand EC2 instance hours of every operating system, at list price, one
# value per hour of the billing month; an hour with no row counts as zero. A
# commitment of L dollars of list-price usage per hour costs L * (1 - DISCOUNT)
# every hour, used or not. It saves min(usage, L) - L * (1 - DISCOUNT) in each
# hour, so it pays only when the hours it covers fill at least 1 - DISCOUNT of
# it.
run <<'CMD'
duckdb focus.duckdb -markdown -c "
CREATE OR REPLACE TABLE hourly AS
WITH span AS (SELECT min(ChargePeriodStart) AS a, max(ChargePeriodStart) AS b
              FROM focus WHERE ProviderName='AWS'),
h AS (SELECT unnest(generate_series(a, b, INTERVAL 1 HOUR)) AS t FROM span),
u AS (SELECT ChargePeriodStart AS t, sum(ListCost) AS usage
      FROM focus WHERE ProviderName='AWS' AND ServiceName='Amazon Elastic Compute Cloud'
        AND ChargeCategory='Usage' AND ChargeDescription LIKE '%On Demand%Instance Hour%'
      GROUP BY 1)
SELECT h.t, coalesce(u.usage, 0) AS usage FROM h LEFT JOIN u USING (t);
SELECT count(*) AS hours_, round(sum(usage),2) AS on_demand_total,
  round(min(usage),3) AS lowest, round(quantile_cont(usage,0.10),3) AS p10,
  round(quantile_cont(usage,0.25),3) AS p25, round(quantile_cont(usage,0.50),3) AS median,
  round(avg(usage),3) AS mean, round(max(usage),3) AS highest
FROM hourly"
CMD
run <<'CMD'
duckdb focus.duckdb -markdown -c "
WITH q AS (SELECT unnest([0.10, 0.20, 0.25, 0.30, 0.40, 0.50, 0.75]) AS p,
                  unnest(quantile_cont(usage, [0.10, 0.20, 0.25, 0.30, 0.40, 0.50, 0.75])) AS level
           FROM hourly)
SELECT 'p' || cast(round(p*100) AS INT) AS commitment_at, round(level,3) AS per_hour,
  round(100 * sum(least(usage, level)) / (count(*) * level), 1) AS pct_used,
  round(sum(least(usage, level)) - count(*) * level * (1 - $DISCOUNT), 2) AS saving,
  round(100 * (sum(least(usage, level)) - count(*) * level * (1 - $DISCOUNT)) / (SELECT sum(usage) FROM hourly), 1) AS pct_of_total
FROM hourly, q GROUP BY p, level ORDER BY p"
CMD

echo '## step 4i: footprint and cleanup'
run <<'CMD'
duckdb focus.duckdb -markdown -c "SELECT tag, round(memory_usage_bytes / 1048576.0, 1) AS memory_mib FROM duckdb_memory() ORDER BY 2 DESC LIMIT 3"
du -sk bin focus.csv.gz focus.duckdb | awk '{printf "%s %.1f MiB\n", $2, $1 / 1024}'
command -v free >/dev/null && free -m
[ -r /proc/pressure/memory ] && cat /proc/pressure/memory
CMD
# The peak resident memory of the DuckDB process while it reads the whole file
# into a table (all columns as text, which is more than the lab keeps).
run <<'CMD'
python3 -I -c 'import resource, subprocess, sys
subprocess.run(sys.argv[1:], check=True, stdout=subprocess.DEVNULL)
div = 1048576 if sys.platform == "darwin" else 1024
print("peak resident memory of a full read of the file: %.0f MiB" % (resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / div))' "$work/bin/duckdb" -no-agent :memory: -c "CREATE TABLE f AS SELECT * FROM read_csv('focus.csv.gz', header=true, all_varchar=true, nullstr=['NULL', ''])"
CMD
run <<'CMD'
cd .. && rm -rf "$work" && echo removed
CMD
cd / || exit 2
echo '## done'
