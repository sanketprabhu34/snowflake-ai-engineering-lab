/* =====================================================================
   "Do You Still Need Airflow for Snowflake Pipelines?" : companion script
   Run top to bottom in a Snowsight SQL worksheet on a TRIAL account.

   TASK GRAPH objects, advanced branching and EXECUTE TASK GRAPH are
   PREVIEW features (Oct 2026). Syntax can change during Preview.

   Tasks run asynchronously: after any EXECUTE, wait ~30-60 seconds
   and re-run the monitoring queries.
   Cost: one XSMALL warehouse with 60s auto-suspend. The graph is never
   RESUMEd (no schedule runs), so it only runs when you EXECUTE it.
   ===================================================================== */


/* ---------------------------------------------------------------------
   STEP 0. Roles and privileges
   --------------------------------------------------------------------- */
USE ROLE ACCOUNTADMIN;

-- SYSADMIN will own everything. It needs these account-level privileges to run tasks.
GRANT EXECUTE TASK         ON ACCOUNT TO ROLE SYSADMIN;
GRANT EXECUTE MANAGED TASK ON ACCOUNT TO ROLE SYSADMIN;  -- only needed if a task ends up serverless

USE ROLE SYSADMIN;


/* ---------------------------------------------------------------------
   STEP 1. Warehouse, database, schemas
   --------------------------------------------------------------------- */
CREATE WAREHOUSE IF NOT EXISTS ETL_WH
  WAREHOUSE_SIZE = XSMALL
  AUTO_SUSPEND = 60
  AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE;

CREATE DATABASE IF NOT EXISTS TASKGRAPH_DEMO;

CREATE SCHEMA IF NOT EXISTS TASKGRAPH_DEMO.RAW;
CREATE SCHEMA IF NOT EXISTS TASKGRAPH_DEMO.SILVER;
CREATE SCHEMA IF NOT EXISTS TASKGRAPH_DEMO.GOLD;
CREATE SCHEMA IF NOT EXISTS TASKGRAPH_DEMO.OPS;        -- alerts, logs, flags
CREATE SCHEMA IF NOT EXISTS TASKGRAPH_DEMO.PIPELINES;  -- tasks and the task graph

USE WAREHOUSE ETL_WH;
USE SCHEMA TASKGRAPH_DEMO.PIPELINES;


/* ---------------------------------------------------------------------
   STEP 2. Tables
   --------------------------------------------------------------------- */
CREATE OR REPLACE TABLE TASKGRAPH_DEMO.RAW.ORDERS (
  order_id    STRING,
  customer_id NUMBER,
  region      STRING,
  amount      NUMBER(10,2),
  order_ts    TIMESTAMP_NTZ,
  loaded_at   TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE TASKGRAPH_DEMO.OPS.ALERTS (
  alert_ts TIMESTAMP_NTZ,
  message  STRING
);

CREATE OR REPLACE TABLE TASKGRAPH_DEMO.OPS.PIPELINE_LOG (
  log_ts  TIMESTAMP_NTZ,
  step    STRING,
  message STRING
);

-- Toggle used to simulate a failure in the gold layer (STEP 9).
CREATE OR REPLACE TABLE TASKGRAPH_DEMO.OPS.PIPELINE_FLAGS (
  flag_name  STRING,
  flag_value BOOLEAN
);
INSERT INTO TASKGRAPH_DEMO.OPS.PIPELINE_FLAGS VALUES ('FAIL_GOLD', FALSE);


/* ---------------------------------------------------------------------
   STEP 3. Stored procedures (the "work" each task does)
   --------------------------------------------------------------------- */

-- Raw: simulate a new batch of 1,000 orders landing.
CREATE OR REPLACE PROCEDURE TASKGRAPH_DEMO.OPS.LOAD_RAW_BATCH()
RETURNS STRING
LANGUAGE SQL
AS
$$
BEGIN
  INSERT INTO TASKGRAPH_DEMO.RAW.ORDERS (order_id, customer_id, region, amount, order_ts)
  SELECT
    UUID_STRING(),
    UNIFORM(1, 500, RANDOM()),
    ARRAY_CONSTRUCT('ON', 'QC', 'BC', 'AB', 'NS')[UNIFORM(0, 4, RANDOM())]::STRING,
    UNIFORM(-20, 900, RANDOM())::NUMBER(10,2),   -- a few negatives so silver has something to clean
    DATEADD('minute', -UNIFORM(0, 10080, RANDOM()), CURRENT_TIMESTAMP())
  FROM TABLE(GENERATOR(ROWCOUNT => 1000));
  INSERT INTO TASKGRAPH_DEMO.OPS.PIPELINE_LOG VALUES (CURRENT_TIMESTAMP(), 'raw', 'loaded 1000 rows');
  RETURN 'raw loaded';
END;
$$;

-- Silver: dedupe and drop bad amounts.
CREATE OR REPLACE PROCEDURE TASKGRAPH_DEMO.OPS.BUILD_SILVER()
RETURNS STRING
LANGUAGE SQL
AS
$$
BEGIN
  CREATE OR REPLACE TABLE TASKGRAPH_DEMO.SILVER.ORDERS AS
  SELECT DISTINCT order_id, customer_id, region, amount, order_ts
  FROM TASKGRAPH_DEMO.RAW.ORDERS
  WHERE amount > 0;
  INSERT INTO TASKGRAPH_DEMO.OPS.PIPELINE_LOG VALUES (CURRENT_TIMESTAMP(), 'silver', 'rebuilt silver.orders');
  RETURN 'silver built';
END;
$$;

-- Gold: daily revenue by region. Fails on purpose when FAIL_GOLD = TRUE.
CREATE OR REPLACE PROCEDURE TASKGRAPH_DEMO.OPS.BUILD_GOLD()
RETURNS STRING
LANGUAGE SQL
AS
$$
DECLARE
  fail_flag BOOLEAN DEFAULT FALSE;
  simulated_failure EXCEPTION (-20001, 'Simulated gold-layer failure');
BEGIN
  SELECT flag_value INTO :fail_flag
  FROM TASKGRAPH_DEMO.OPS.PIPELINE_FLAGS
  WHERE flag_name = 'FAIL_GOLD';

  IF (fail_flag) THEN
    RAISE simulated_failure;
  END IF;

  CREATE OR REPLACE TABLE TASKGRAPH_DEMO.GOLD.DAILY_REVENUE AS
  SELECT TO_DATE(order_ts) AS order_date,
         region,
         COUNT(*)          AS orders,
         SUM(amount)       AS revenue
  FROM TASKGRAPH_DEMO.SILVER.ORDERS
  GROUP BY 1, 2;
  INSERT INTO TASKGRAPH_DEMO.OPS.PIPELINE_LOG VALUES (CURRENT_TIMESTAMP(), 'gold', 'rebuilt gold.daily_revenue');
  RETURN 'gold built';
END;
$$;

-- Failure path: writes to an alerts table (stand-in for paging on-call).
CREATE OR REPLACE PROCEDURE TASKGRAPH_DEMO.OPS.NOTIFY_ONCALL(msg STRING)
RETURNS STRING
LANGUAGE SQL
AS
$$
BEGIN
  INSERT INTO TASKGRAPH_DEMO.OPS.ALERTS VALUES (CURRENT_TIMESTAMP(), :msg);
  RETURN 'alert written';
END;
$$;

-- Quick sanity check that the procedures work before wiring tasks.
CALL TASKGRAPH_DEMO.OPS.LOAD_RAW_BATCH();
CALL TASKGRAPH_DEMO.OPS.BUILD_SILVER();
CALL TASKGRAPH_DEMO.OPS.BUILD_GOLD();
SELECT * FROM TASKGRAPH_DEMO.GOLD.DAILY_REVENUE ORDER BY order_date DESC, region LIMIT 20;


/* ---------------------------------------------------------------------
   STEP 4. Member tasks (create tasks FIRST, then the graph)
   Members are plain tasks joined by AFTER. No SCHEDULE on members:
   graph-level properties live on the TASK GRAPH.
   --------------------------------------------------------------------- */
CREATE OR REPLACE TASK T_LOAD_RAW
  WAREHOUSE = ETL_WH
AS
  CALL TASKGRAPH_DEMO.OPS.LOAD_RAW_BATCH();

CREATE OR REPLACE TASK T_BUILD_SILVER
  WAREHOUSE = ETL_WH
  AFTER T_LOAD_RAW
AS
  CALL TASKGRAPH_DEMO.OPS.BUILD_SILVER();

CREATE OR REPLACE TASK T_BUILD_GOLD
  WAREHOUSE = ETL_WH
  AFTER T_BUILD_SILVER
AS
  CALL TASKGRAPH_DEMO.OPS.BUILD_GOLD();

-- Advanced branching: runs ONLY when its predecessor failed.
CREATE OR REPLACE TASK T_NOTIFY_ON_FAILURE
  WAREHOUSE = ETL_WH
  AFTER T_BUILD_GOLD
  WHEN SYSTEM$PREDECESSORS_STATE('ALL_FAILED')
AS
  CALL TASKGRAPH_DEMO.OPS.NOTIFY_ONCALL('finance_daily failed in gold layer');

-- Finalizer: no AFTER. It is attached via FINALIZER = on the graph and runs last, pass or fail.
CREATE OR REPLACE TASK T_CLEANUP
  WAREHOUSE = ETL_WH
AS
  INSERT INTO TASKGRAPH_DEMO.OPS.PIPELINE_LOG VALUES (CURRENT_TIMESTAMP(), 'finalizer', 'run finished');


/* ---------------------------------------------------------------------
   STEP 5. The task graph (article section 2, first snippet)
   ERROR_INTEGRATION is left out: it needs a notification integration
   (e.g. SNS / Event Grid / Pub/Sub) that a trial account won't have.
   --------------------------------------------------------------------- */
CREATE OR ALTER TASK GRAPH FINANCE_DAILY
  SCHEDULE = 'USING CRON 0 5 * * * America/Toronto'
  ROOTS = ( T_LOAD_RAW )
  FINALIZER = T_CLEANUP
  OVERLAP_POLICY = NO_OVERLAP
  TASK_AUTO_RETRY_ATTEMPTS = 2
  SUSPEND_TASK_AFTER_NUM_FAILURES = 3
  -- ERROR_INTEGRATION = pipeline_alerts
  TASK_DEFAULTS ( WAREHOUSE = ETL_WH, LOG_LEVEL = 'INFO' );

-- Freeze the current shape as a committed version.
ALTER TASK GRAPH FINANCE_DAILY COMMIT;

SHOW TASK GRAPHS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;
SHOW COMMITTED TASKS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;

SELECT GET_DDL('TASK GRAPH', 'TASKGRAPH_DEMO.PIPELINES.FINANCE_DAILY');
-- Optional: the whole pipeline as one re-runnable script.


/* ---------------------------------------------------------------------
   STEP 6. Run it once (no RESUME needed, so no schedule credits)
   This is also the call an external orchestrator would make in the
   hybrid pattern (article section 5).
   --------------------------------------------------------------------- */
EXECUTE TASK GRAPH FINANCE_DAILY;

-- Wait ~30-60 seconds, then:
SELECT name, state, scheduled_time, completed_time, error_message
FROM TABLE(TASKGRAPH_DEMO.INFORMATION_SCHEMA.TASK_HISTORY(
       SCHEDULED_TIME_RANGE_START => DATEADD('hour', -1, CURRENT_TIMESTAMP())))
ORDER BY scheduled_time DESC;
-- Expect: T_LOAD_RAW, T_BUILD_SILVER, T_BUILD_GOLD = SUCCEEDED,
--         T_NOTIFY_ON_FAILURE = SKIPPED (its WHEN was false), T_CLEANUP = SUCCEEDED.

-- Graph-level run status (what an external orchestrator would poll):
SELECT *
FROM TABLE(TASKGRAPH_DEMO.INFORMATION_SCHEMA.COMPLETE_TASK_GRAPHS())
ORDER BY completed_time DESC
LIMIT 5;


/* ---------------------------------------------------------------------
   STEP 7. Snowsight graph view
   Data > Databases > TASKGRAPH_DEMO > PIPELINES > Tasks > T_LOAD_RAW
   (or the FINANCE_DAILY task graph) > Graph / Run History tabs.
       (this is the "Snowsight task graph view" half of the side-by-side image cue)
   --------------------------------------------------------------------- */


/* ---------------------------------------------------------------------
   STEP 8. Check the data the run produced
   --------------------------------------------------------------------- */
SELECT * FROM TASKGRAPH_DEMO.OPS.PIPELINE_LOG ORDER BY log_ts DESC LIMIT 20;
SELECT * FROM TASKGRAPH_DEMO.GOLD.DAILY_REVENUE ORDER BY order_date DESC, region LIMIT 20;


/* ---------------------------------------------------------------------
   STEP 9. Failure branch (article section 2, second snippet)
   Make gold fail, run again, and watch the notify task fire.
   Note: TASK_AUTO_RETRY_ATTEMPTS = 2, so the graph retries before it
   gives up. Give this run a few minutes.
   --------------------------------------------------------------------- */
UPDATE TASKGRAPH_DEMO.OPS.PIPELINE_FLAGS SET flag_value = TRUE WHERE flag_name = 'FAIL_GOLD';

EXECUTE TASK GRAPH FINANCE_DAILY;

-- Wait, then:
SELECT name, state, attempt_number, scheduled_time, error_message
FROM TABLE(TASKGRAPH_DEMO.INFORMATION_SCHEMA.TASK_HISTORY(
       SCHEDULED_TIME_RANGE_START => DATEADD('hour', -1, CURRENT_TIMESTAMP())))
ORDER BY scheduled_time DESC;
-- Expect: T_BUILD_GOLD = FAILED ('Simulated gold-layer failure'),
--         T_NOTIFY_ON_FAILURE = SUCCEEDED, T_CLEANUP = SUCCEEDED.

SELECT * FROM TASKGRAPH_DEMO.OPS.ALERTS ORDER BY alert_ts DESC;


/* ---------------------------------------------------------------------
   STEP 10. Fix and retry only the failed part (relevant to article section 4,
   "backfills and reruns"). RETRY LAST restarts from the failed tasks,
   within 14 days of the failed run.
   --------------------------------------------------------------------- */
UPDATE TASKGRAPH_DEMO.OPS.PIPELINE_FLAGS SET flag_value = FALSE WHERE flag_name = 'FAIL_GOLD';

EXECUTE TASK GRAPH FINANCE_DAILY RETRY LAST;

-- Wait, then re-run the TASK_HISTORY query from STEP 9.
-- Expect: only T_BUILD_GOLD (and downstream) re-run; raw/silver are not re-run.


/* ---------------------------------------------------------------------
   STEP 11. Atomic deployment: stage a change, inspect, then commit
   (article section 2, "atomic deployment" paragraph)
   --------------------------------------------------------------------- */

-- Add a new gold task. This is STAGED; it does not affect the committed version yet.
CREATE OR REPLACE TASK T_GOLD_REGION_KPIS
  WAREHOUSE = ETL_WH
  AFTER T_BUILD_SILVER
AS
  CREATE OR REPLACE TABLE TASKGRAPH_DEMO.GOLD.REGION_KPIS AS
  SELECT region, COUNT(*) AS orders, AVG(amount) AS avg_order_value
  FROM TASKGRAPH_DEMO.SILVER.ORDERS
  GROUP BY region;

-- Graph-level change, also staged:
ALTER TASK GRAPH FINANCE_DAILY SET TASK_AUTO_RETRY_ATTEMPTS = 1;

SHOW TASK GRAPHS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;      -- has_pending_changes = true
SHOW TASKS           IN SCHEMA TASKGRAPH_DEMO.PIPELINES;  -- latest (staged) state, includes T_GOLD_REGION_KPIS
SHOW COMMITTED TASKS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;  -- what is actually deployed, no new task yet

-- Ship it as one version:
ALTER TASK GRAPH FINANCE_DAILY COMMIT;
SHOW TASK GRAPHS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;      -- has_pending_changes = false

-- Optional: run again to see the new task in the graph.
EXECUTE TASK GRAPH FINANCE_DAILY;

-- If you'd rather throw a staged change away instead of committing:
-- ALTER TASK GRAPH FINANCE_DAILY REVERT;


/* ---------------------------------------------------------------------
   STEP 12 (optional). Scheduled mode
   Only do this if you want to see the schedule in action. It will run
   daily at 05:00 Toronto time and use credits until you suspend it.
   --------------------------------------------------------------------- */
-- ALTER TASK GRAPH FINANCE_DAILY RESUME;
-- SHOW TASK GRAPHS IN SCHEMA TASKGRAPH_DEMO.PIPELINES;   -- state = STARTED
-- ALTER TASK GRAPH FINANCE_DAILY SUSPEND;


/* ---------------------------------------------------------------------
   NOT IN THIS SCRIPT: DCM `DEFINE TASK GRAPH` (article section 2).
   It only works inside DCM Project definition files, not in a worksheet.
   Same syntax as CREATE OR ALTER TASK GRAPH with DEFINE in its place,
   plus STARTED / SUSPENDED for desired state.
   --------------------------------------------------------------------- */


/* ---------------------------------------------------------------------
   STEP 13. Clean up
   --------------------------------------------------------------------- */
-- ALTER TASK GRAPH FINANCE_DAILY SUSPEND;
-- USE ROLE SYSADMIN;
-- DROP DATABASE IF EXISTS TASKGRAPH_DEMO;
-- DROP WAREHOUSE IF EXISTS ETL_WH;
