/* =====================================================================
   Dynamic Tables SCD Type 2 demo
   Companion to: "Do You Still Need dbt Snapshots for SCD Type 2?"
   Run top to bottom in a Snowsight SQL worksheet on a TRIAL account.

   PART A  Source already has history  -> Dynamic Table + LEAD (article section 3)
   PART B  Source overwrites rows      -> custom incremental DT captures changes
                                          with CHANGES(), then LEAD on top (section 4)
   PART C  Clean up

   Status note: check the GA/Preview label of the Dec 4 LEAD/LAG optimization and of
   custom incremental dynamic tables in the current release notes.
   Cost: one XSMALL warehouse (60s auto-suspend). Every refresh below is MANUAL;
   target lags are set long so nothing refreshes on its own in the background.
   ===================================================================== */


/* ---------------------------------------------------------------------
   STEP 0. Warehouse, database, schemas
   --------------------------------------------------------------------- */
USE ROLE SYSADMIN;

CREATE WAREHOUSE IF NOT EXISTS TRANSFORM_WH
  WAREHOUSE_SIZE = XSMALL
  AUTO_SUSPEND = 60
  AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE;

CREATE DATABASE IF NOT EXISTS DT_SCD2_DEMO;
CREATE SCHEMA IF NOT EXISTS DT_SCD2_DEMO.APP;        -- operational, current-state tables
CREATE SCHEMA IF NOT EXISTS DT_SCD2_DEMO.RAW;        -- history / change logs
CREATE SCHEMA IF NOT EXISTS DT_SCD2_DEMO.ANALYTICS;  -- SCD2 dimensions

USE WAREHOUSE TRANSFORM_WH;
USE DATABASE DT_SCD2_DEMO;


/* =====================================================================
   PART A. Source already keeps history (CDC feed / change log)
   ===================================================================== */

/* ---------------------------------------------------------------------
   STEP A1. Append-only change log: every version of a customer is a row.
   TIMESTAMP_NTZ on purpose: TIMESTAMP_TZ keys don't get the LEAD/LAG optimization.
   --------------------------------------------------------------------- */
CREATE OR REPLACE TABLE RAW.CUSTOMER_CHANGES (
  customer_id   NUMBER,
  customer_name STRING,
  plan_tier     STRING,
  updated_at    TIMESTAMP_NTZ
);

INSERT INTO RAW.CUSTOMER_CHANGES VALUES
  (1, 'Asha Patel',   'BASIC',   '2026-01-05 09:00:00'),
  (1, 'Asha Patel',   'PLUS',    '2026-04-12 14:30:00'),
  (2, 'Ben Carter',   'BASIC',   '2026-02-01 10:15:00'),
  (3, 'Chloe Nguyen', 'PREMIUM', '2026-03-20 08:45:00'),
  (3, 'Chloe Nguyen', 'PLUS',    '2026-07-01 16:00:00'),
  (3, 'Chloe Nguyen', 'PREMIUM', '2026-10-15 11:20:00');


/* ---------------------------------------------------------------------
   STEP A2. Dynamic table #1: the window function ALONE (article section 3, table 1)
   Rules for the Dec 4 optimization:
     - exactly one LEAD/LAG, with PARTITION BY
     - top-level: no QUALIFY or filter above it
     - picked up on CREATE OR REPLACE (CREATE OR ALTER is not enough)
   --------------------------------------------------------------------- */
CREATE OR REPLACE DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS
  TARGET_LAG = DOWNSTREAM
  WAREHOUSE = TRANSFORM_WH
AS
SELECT
  customer_id,
  customer_name,
  plan_tier,
  updated_at AS valid_from,
  LEAD(updated_at) OVER (PARTITION BY customer_id ORDER BY updated_at) AS valid_to
FROM RAW.CUSTOMER_CHANGES;


/* ---------------------------------------------------------------------
   STEP A3. Dynamic table #2: business-friendly SCD2 on top (article section 3, table 2)
   The is_current flag lives here, one level down, so it doesn't block the optimization.
   TARGET_LAG is long so it won't auto-refresh during the demo; we refresh manually.
   --------------------------------------------------------------------- */
CREATE OR REPLACE DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2
  TARGET_LAG = '1 day'
  WAREHOUSE = TRANSFORM_WH
AS
SELECT
  customer_id,
  customer_name,
  plan_tier,
  valid_from,
  valid_to,
  valid_to IS NULL AS is_current
FROM ANALYTICS.DIM_CUSTOMER_VERSIONS;


/* ---------------------------------------------------------------------
   STEP A4. Which refresh mode did Snowflake pick?
   Since Nov 20, the default AUTO resolves to ADAPTIVE (not INCREMENTAL) for new
   tables whose query supports incremental refresh.
   --------------------------------------------------------------------- */
SHOW DYNAMIC TABLES IN SCHEMA DT_SCD2_DEMO.ANALYTICS;

SELECT "name", "refresh_mode", "refresh_mode_reason", "target_lag", "scheduling_state"
FROM TABLE(RESULT_SCAN(LAST_QUERY_ID()));
-- Expect refresh_mode = ADAPTIVE (or INCREMENTAL) for both. If either says FULL,
-- read refresh_mode_reason to see why.


/* ---------------------------------------------------------------------
   STEP A5. Initial result
   --------------------------------------------------------------------- */
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2 REFRESH;

SELECT * FROM ANALYTICS.DIM_CUSTOMER_SCD2 ORDER BY customer_id, valid_from;
-- Expect 6 rows. Customer 1: BASIC closed at 2026-04-12, PLUS is_current.


/* ---------------------------------------------------------------------
   STEP A6. A new version arrives: Ben upgrades
   --------------------------------------------------------------------- */
INSERT INTO RAW.CUSTOMER_CHANGES VALUES
  (2, 'Ben Carter', 'PLUS', '2026-12-01 09:00:00');

ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2 REFRESH;

SELECT * FROM ANALYTICS.DIM_CUSTOMER_SCD2 WHERE customer_id = 2 ORDER BY valid_from;
-- Expect: BASIC row now has valid_to = 2026-12-01 and is_current = FALSE;
--         PLUS row is_current = TRUE. No merge logic written anywhere.


/* ---------------------------------------------------------------------
   STEP A7. How did it refresh? (INCREMENTAL vs FULL vs REINITIALIZE)
   --------------------------------------------------------------------- */
SELECT name, state, refresh_action, refresh_trigger, data_timestamp,
       refresh_start_time, refresh_end_time
FROM TABLE(DT_SCD2_DEMO.INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY())
WHERE name IN ('DIM_CUSTOMER_VERSIONS', 'DIM_CUSTOMER_SCD2')
ORDER BY refresh_start_time DESC;
-- Expect refresh_action = INCREMENTAL on the latest refreshes.


/* ---------------------------------------------------------------------
   STEP A8 (optional). The dynamic table graph in Snowsight
   Data > Databases > DT_SCD2_DEMO > ANALYTICS > Dynamic Tables >
   DIM_CUSTOMER_SCD2 > Graph tab.
   --------------------------------------------------------------------- */


/* =====================================================================
   PART B. Source OVERWRITES rows (current-state table)
   A plain dynamic table can't build history here: there is none in the source.
   A custom incremental dynamic table reads CHANGES() and captures versions.
   ===================================================================== */

/* ---------------------------------------------------------------------
   STEP B1. Operational table that updates rows in place
   --------------------------------------------------------------------- */
CREATE OR REPLACE TABLE APP.CUSTOMERS (
  customer_id   NUMBER,
  customer_name STRING,
  plan_tier     STRING,
  updated_at    TIMESTAMP_NTZ
)
CHANGE_TRACKING = TRUE;   -- required for CHANGES(); also enabled on DT create if possible

INSERT INTO APP.CUSTOMERS VALUES
  (10, 'Dev Sharma',   'BASIC',   '2026-11-01 09:00:00'),
  (11, 'Elena Rossi',  'PLUS',    '2026-11-02 10:00:00'),
  (12, 'Farah Haddad', 'PREMIUM', '2026-11-03 11:00:00');


/* ---------------------------------------------------------------------
   STEP B2. Custom incremental DT that captures every new row image
   (article section 4 sketch). Explicit column list is required.
   The first refresh replays all existing source rows through the DML,
   so the 3 starting rows become the first versions.
   --------------------------------------------------------------------- */
CREATE OR REPLACE DYNAMIC TABLE RAW.CUSTOMER_CHANGES_CAPTURED (
  customer_id   NUMBER,
  customer_name STRING,
  plan_tier     STRING,
  updated_at    TIMESTAMP_NTZ
)
  TARGET_LAG = DOWNSTREAM
  WAREHOUSE = TRANSFORM_WH
  REFRESH USING (
    -- the new image of every inserted or updated row becomes a version
    INSERT INTO SELF
    SELECT customer_id, customer_name, plan_tier, updated_at
    FROM DT_SCD2_DEMO.APP.CUSTOMERS CHANGES(INFORMATION => DEFAULT)
    WHERE METADATA$ACTION = 'INSERT'
  );

SHOW DYNAMIC TABLES LIKE 'CUSTOMER_CHANGES_CAPTURED' IN SCHEMA DT_SCD2_DEMO.RAW;
-- Expect refresh_mode = CUSTOM_INCREMENTAL.


/* ---------------------------------------------------------------------
   STEP B3. Same LEAD pattern on top of the captured history.
   Open question tested here: can a regular dynamic table sit
   downstream of a custom incremental one? If CREATE fails here, a downstream
   dynamic table is not supported on top of a custom incremental one.
   --------------------------------------------------------------------- */
CREATE OR REPLACE DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS_V2
  TARGET_LAG = DOWNSTREAM
  WAREHOUSE = TRANSFORM_WH
AS
SELECT
  customer_id,
  customer_name,
  plan_tier,
  updated_at AS valid_from,
  LEAD(updated_at) OVER (PARTITION BY customer_id ORDER BY updated_at) AS valid_to
FROM RAW.CUSTOMER_CHANGES_CAPTURED;

CREATE OR REPLACE DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2_V2
  TARGET_LAG = '1 day'
  WAREHOUSE = TRANSFORM_WH
AS
SELECT customer_id, customer_name, plan_tier, valid_from, valid_to,
       valid_to IS NULL AS is_current
FROM ANALYTICS.DIM_CUSTOMER_VERSIONS_V2;

-- Helper: refresh the whole Part B chain in order.
-- (Re-run these three lines after every source change below.)
ALTER DYNAMIC TABLE RAW.CUSTOMER_CHANGES_CAPTURED REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS_V2 REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2_V2 REFRESH;

SELECT * FROM ANALYTICS.DIM_CUSTOMER_SCD2_V2 ORDER BY customer_id, valid_from;
-- Expect 3 rows, all is_current = TRUE.


/* ---------------------------------------------------------------------
   STEP B4. Update a row IN PLACE (the old value is gone from the source)
   --------------------------------------------------------------------- */
UPDATE APP.CUSTOMERS
SET plan_tier = 'PLUS', updated_at = '2026-12-05 09:00:00'
WHERE customer_id = 10;

ALTER DYNAMIC TABLE RAW.CUSTOMER_CHANGES_CAPTURED REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS_V2 REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2_V2 REFRESH;

SELECT * FROM APP.CUSTOMERS WHERE customer_id = 10;                         -- source: 1 row, PLUS only
SELECT * FROM ANALYTICS.DIM_CUSTOMER_SCD2_V2 WHERE customer_id = 10 ORDER BY valid_from;
-- Expect 2 versions: BASIC (closed at 2026-12-05) and PLUS (current),
-- even though the source table only has the PLUS row.


/* ---------------------------------------------------------------------
   STEP B5. Net-change test:
   two updates BETWEEN refreshes. Does history keep both, or only the net result?
   --------------------------------------------------------------------- */
UPDATE APP.CUSTOMERS
SET plan_tier = 'PLUS', updated_at = '2026-12-06 09:00:00'
WHERE customer_id = 11;     -- PLUS -> PLUS with new timestamp (intermediate)

UPDATE APP.CUSTOMERS
SET plan_tier = 'PREMIUM', updated_at = '2026-12-07 09:00:00'
WHERE customer_id = 11;     -- -> PREMIUM (final)

ALTER DYNAMIC TABLE RAW.CUSTOMER_CHANGES_CAPTURED REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_VERSIONS_V2 REFRESH;
ALTER DYNAMIC TABLE ANALYTICS.DIM_CUSTOMER_SCD2_V2 REFRESH;

SELECT * FROM ANALYTICS.DIM_CUSTOMER_SCD2_V2 WHERE customer_id = 11 ORDER BY valid_from;
-- Expected (per stream semantics): 2 versions, the original PLUS and PREMIUM.
-- The 2026-12-06 intermediate version is NOT captured: net change only.
-- If you see 3 versions, intermediate changes were captured. Please open an issue and share it.


/* ---------------------------------------------------------------------
   STEP B6. Refresh history for the whole Part B chain
   --------------------------------------------------------------------- */
SELECT name, state, refresh_action, refresh_trigger, refresh_start_time
FROM TABLE(DT_SCD2_DEMO.INFORMATION_SCHEMA.DYNAMIC_TABLE_REFRESH_HISTORY())
WHERE name IN ('CUSTOMER_CHANGES_CAPTURED', 'DIM_CUSTOMER_VERSIONS_V2', 'DIM_CUSTOMER_SCD2_V2')
ORDER BY refresh_start_time DESC;


/* =====================================================================
   PART C. Clean up (uncomment)
   ===================================================================== */
-- USE ROLE SYSADMIN;
-- DROP DATABASE IF EXISTS DT_SCD2_DEMO;
-- DROP WAREHOUSE IF EXISTS TRANSFORM_WH;
