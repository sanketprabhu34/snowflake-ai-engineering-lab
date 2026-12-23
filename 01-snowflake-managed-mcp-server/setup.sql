/* =====================================================================
   Snowflake-managed MCP server demo
   Companion to: "Your AI Assistant Shouldn't Have a Snowflake Password"
   Run in a Snowsight SQL worksheet on a TRIAL account, top to bottom.

   Builds a fictional annuity company ("ANNUITY_LAB"): policies, premiums,
   product docs, a semantic view, a Cortex Search service, a UDF, and an
   MCP server exposing them as tools. Then grants, PAT + OAuth, and a
   least-privilege test.

   If a statement fails, copy the error and fix forward; nothing here is destructive
   outside ANNUITY_LAB / MCP_* objects.
   ===================================================================== */


/* ---------------------------------------------------------------------
   STEP 0. Roles, warehouse, database
   --------------------------------------------------------------------- */
USE ROLE ACCOUNTADMIN;

CREATE ROLE IF NOT EXISTS MCP_ADMIN;     -- builds and owns the objects
CREATE ROLE IF NOT EXISTS MCP_ANALYST;   -- what an AI assistant acts as (full tool access)
CREATE ROLE IF NOT EXISTS MCP_LIMITED;   -- server access but NOT the search tool (STEP 9)

SET my_user = CURRENT_USER();
GRANT ROLE MCP_ADMIN   TO USER IDENTIFIER($my_user);
GRANT ROLE MCP_ANALYST TO USER IDENTIFIER($my_user);
GRANT ROLE MCP_LIMITED TO USER IDENTIFIER($my_user);
GRANT ROLE MCP_ADMIN   TO ROLE SYSADMIN;

GRANT CREATE DATABASE  ON ACCOUNT TO ROLE MCP_ADMIN;
GRANT CREATE WAREHOUSE ON ACCOUNT TO ROLE MCP_ADMIN;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE MCP_ADMIN;

USE ROLE MCP_ADMIN;

CREATE WAREHOUSE IF NOT EXISTS MCP_WH
  WAREHOUSE_SIZE = XSMALL AUTO_SUSPEND = 60 AUTO_RESUME = TRUE INITIALLY_SUSPENDED = TRUE;

CREATE DATABASE IF NOT EXISTS ANNUITY_LAB;
CREATE SCHEMA IF NOT EXISTS ANNUITY_LAB.CORE;   -- data
CREATE SCHEMA IF NOT EXISTS ANNUITY_LAB.AI;     -- semantic view, search, UDF, MCP server

USE WAREHOUSE MCP_WH;
USE SCHEMA ANNUITY_LAB.CORE;


/* ---------------------------------------------------------------------
   STEP 1. Fictional data: 500 policies, their premiums, product docs
   --------------------------------------------------------------------- */
CREATE OR REPLACE TABLE ANNUITY_LAB.CORE.POLICIES AS
SELECT
  'POL-' || LPAD(SEQ4()::STRING, 5, '0')                                   AS policy_id,
  IFF(UNIFORM(0, 1, RANDOM()) = 0, 'MYGA5', 'FIA7')                         AS product_code,
  ARRAY_CONSTRUCT('IL', 'TX', 'FL', 'NY', 'CA')[UNIFORM(0, 4, RANDOM())]::STRING AS issue_state,
  DATEADD('day', -UNIFORM(30, 900, RANDOM()), CURRENT_DATE())               AS issue_date,
  IFF(UNIFORM(1, 100, RANDOM()) <= 8, 'SURRENDERED', 'IN_FORCE')            AS status
FROM TABLE(GENERATOR(ROWCOUNT => 500));

CREATE OR REPLACE TABLE ANNUITY_LAB.CORE.PREMIUMS AS
SELECT
  UUID_STRING()                                                AS premium_id,
  policy_id,
  issue_date                                                   AS received_date,
  ROUND(UNIFORM(25000, 400000, RANDOM()), -3)::NUMBER(12,2)    AS premium_amount
FROM ANNUITY_LAB.CORE.POLICIES;

CREATE OR REPLACE TABLE ANNUITY_LAB.CORE.PRODUCT_DOCS (
  doc_id       STRING,
  product_code STRING,
  title        STRING,
  content      STRING
);

INSERT INTO ANNUITY_LAB.CORE.PRODUCT_DOCS VALUES
  ('D1', 'MYGA5', 'MYGA 5 product guide',
   'The MYGA 5 is a five-year multi-year guaranteed annuity. The crediting rate is guaranteed for the full term. Surrender charges apply in years 1 through 5: 7%, 6%, 5%, 4%, 3%. Up to 10% of the account value may be withdrawn each year without a surrender charge after the first policy year.'),
  ('D2', 'FIA7', 'FIA 7 product guide',
   'The FIA 7 is a seven-year fixed indexed annuity. Interest is credited based on an index with a cap and a 0% floor, so the account value never declines due to index performance. Surrender charges apply in years 1 through 7: 9%, 8%, 7%, 6%, 5%, 4%, 3%. A 10% annual free withdrawal is available.'),
  ('D3', NULL, 'Surrender process overview',
   'A full surrender ends the contract. The surrender value equals the account value minus any surrender charge and market value adjustment. Requests are processed within 7 business days after receipt of a completed form.');

SELECT product_code, status, COUNT(*) FROM ANNUITY_LAB.CORE.POLICIES GROUP BY 1, 2 ORDER BY 1, 2;


/* ---------------------------------------------------------------------
   STEP 2. Semantic view (the "policy-analyst" tool)
   NOTE: syntax written from the CREATE SEMANTIC VIEW reference shape.
       If it errors, check clause order (TABLES, RELATIONSHIPS, FACTS, DIMENSIONS, METRICS).
   --------------------------------------------------------------------- */
CREATE OR REPLACE SEMANTIC VIEW ANNUITY_LAB.AI.POLICY_SV
  TABLES (
    policies AS ANNUITY_LAB.CORE.POLICIES
      PRIMARY KEY (policy_id)
      WITH SYNONYMS ('contracts', 'annuities')
      COMMENT = 'One row per annuity policy',
    premiums AS ANNUITY_LAB.CORE.PREMIUMS
      PRIMARY KEY (premium_id)
      COMMENT = 'Premium payments received'
  )
  RELATIONSHIPS (
    premiums_to_policies AS premiums (policy_id) REFERENCES policies
  )
  FACTS (
    premiums.premium_amount_fact AS premium_amount
  )
  DIMENSIONS (
    policies.product_code AS product_code
      WITH SYNONYMS ('product', 'plan')
      COMMENT = 'MYGA5 = 5-year MYGA, FIA7 = 7-year fixed indexed annuity',
    policies.issue_state AS issue_state,
    policies.policy_status AS status,
    policies.issue_year AS YEAR(issue_date)
  )
  METRICS (
    premiums.total_premium AS SUM(premiums.premium_amount_fact)
      COMMENT = 'Total premium received',
    policies.policy_count AS COUNT(policies.policy_id),
    policies.surrender_count AS COUNT_IF(policies.status = 'SURRENDERED'),
    policies.surrender_rate AS COUNT_IF(policies.status = 'SURRENDERED') / NULLIF(COUNT(policies.policy_id), 0)
      COMMENT = 'Share of policies surrendered'
  )
  COMMENT = 'Fictional annuity policies and premiums for the MCP demo';

-- Quick check that the semantic view answers a question.
SELECT * FROM SEMANTIC_VIEW(
  ANNUITY_LAB.AI.POLICY_SV
  DIMENSIONS policies.product_code
  METRICS policies.policy_count, policies.surrender_rate, premiums.total_premium
);


/* ---------------------------------------------------------------------
   STEP 3. Cortex Search service (the "product-docs-search" tool)
   Takes a minute or two to build the first time.
   --------------------------------------------------------------------- */
CREATE OR REPLACE CORTEX SEARCH SERVICE ANNUITY_LAB.AI.PRODUCT_DOCS_SEARCH
  ON content
  ATTRIBUTES product_code, title
  WAREHOUSE = MCP_WH
  TARGET_LAG = '1 day'
AS (
  SELECT doc_id, product_code, title, content
  FROM ANNUITY_LAB.CORE.PRODUCT_DOCS
);

-- Quick check:
SELECT PARSE_JSON(
  SNOWFLAKE.CORTEX.SEARCH_PREVIEW(
    'ANNUITY_LAB.AI.PRODUCT_DOCS_SEARCH',
    '{"query": "surrender charge in year 3", "columns": ["title", "content"], "limit": 2}'
  )
)['results'] AS results;


/* ---------------------------------------------------------------------
   STEP 4. Custom UDF (the "surrender-charge" GENERIC tool)
   --------------------------------------------------------------------- */
CREATE OR REPLACE FUNCTION ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT(product_code VARCHAR, years_held NUMBER)
RETURNS NUMBER(5,2)
COMMENT = 'Surrender charge % for a product and full policy years held (0 once the schedule ends)'
AS
$$
  CASE
    WHEN product_code = 'MYGA5' THEN
      CASE WHEN years_held < 5 THEN 7 - years_held ELSE 0 END
    WHEN product_code = 'FIA7' THEN
      CASE WHEN years_held < 7 THEN 9 - years_held ELSE 0 END
    ELSE NULL
  END
$$;

SELECT ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT('MYGA5', 2) AS myga_year3,   -- expect 5
       ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT('FIA7', 2)  AS fia_year3,    -- expect 7
       ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT('FIA7', 8)  AS fia_after;    -- expect 0


/* ---------------------------------------------------------------------
   STEP 5. The MCP server (article section 3)
   --------------------------------------------------------------------- */
GRANT CREATE MCP SERVER ON SCHEMA ANNUITY_LAB.AI TO ROLE MCP_ADMIN;  -- no-op if MCP_ADMIN owns the schema

CREATE OR REPLACE MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP
  FROM SPECIFICATION $$
  tools:
    - name: "policy-analyst"
      type: "CORTEX_ANALYST_MESSAGE"
      identifier: "ANNUITY_LAB.AI.POLICY_SV"
      title: "Policy and premium analyst"
      description: "Answers questions about annuity policies, products, premiums and surrenders using governed metric definitions."
    - name: "product-docs-search"
      type: "CORTEX_SEARCH_SERVICE_QUERY"
      identifier: "ANNUITY_LAB.AI.PRODUCT_DOCS_SEARCH"
      title: "Product document search"
      description: "Searches product guides for surrender schedules, crediting rules and product features."
    - name: "surrender-charge"
      type: "GENERIC"
      identifier: "ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT"
      title: "Surrender charge calculator"
      description: "Returns the surrender charge percentage for a product code and number of full years held."
      config:
        type: "function"
        warehouse: "MCP_WH"
        input_schema:
          type: "object"
          properties:
            product_code:
              type: "string"
              description: "MYGA5 or FIA7"
            years_held:
              type: "number"
              description: "Full policy years held"
          required: ["product_code", "years_held"]
    - name: "readonly-sql"
      type: "SYSTEM_EXECUTE_SQL"
      title: "Read-only SQL"
      description: "Runs read-only SQL against the annuity lab database."
      config:
        read_only: true
        query_timeout: 120
        warehouse: "MCP_WH"
  $$;

SHOW MCP SERVERS IN SCHEMA ANNUITY_LAB.AI;
DESCRIBE MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP;


/* ---------------------------------------------------------------------
   STEP 6. Grants for MCP_ANALYST (article section 4)
   Re-run this whole step after ANY CREATE OR REPLACE of the MCP server:
   replace drops every grant on it.
   NOTE: object keywords SEMANTIC VIEW / CORTEX SEARCH SERVICE / MCP SERVER in GRANT.
   --------------------------------------------------------------------- */
GRANT USAGE ON WAREHOUSE MCP_WH                         TO ROLE MCP_ANALYST;
GRANT USAGE ON DATABASE ANNUITY_LAB                     TO ROLE MCP_ANALYST;
GRANT USAGE ON SCHEMA ANNUITY_LAB.CORE                  TO ROLE MCP_ANALYST;
GRANT USAGE ON SCHEMA ANNUITY_LAB.AI                    TO ROLE MCP_ANALYST;
GRANT SELECT ON ALL TABLES IN SCHEMA ANNUITY_LAB.CORE   TO ROLE MCP_ANALYST;  -- analyst + read-only SQL run as caller

GRANT USAGE  ON MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP                       TO ROLE MCP_ANALYST;
GRANT SELECT ON SEMANTIC VIEW ANNUITY_LAB.AI.POLICY_SV                       TO ROLE MCP_ANALYST;
GRANT USAGE  ON CORTEX SEARCH SERVICE ANNUITY_LAB.AI.PRODUCT_DOCS_SEARCH     TO ROLE MCP_ANALYST;
GRANT USAGE  ON FUNCTION ANNUITY_LAB.AI.SURRENDER_CHARGE_PCT(VARCHAR, NUMBER) TO ROLE MCP_ANALYST;

USE ROLE ACCOUNTADMIN;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE MCP_ANALYST;
GRANT DATABASE ROLE SNOWFLAKE.CORTEX_USER TO ROLE MCP_LIMITED;

-- MCP_LIMITED: same as above EXCEPT the search service (for STEP 9).
USE ROLE MCP_ADMIN;
GRANT USAGE ON WAREHOUSE MCP_WH                         TO ROLE MCP_LIMITED;
GRANT USAGE ON DATABASE ANNUITY_LAB                     TO ROLE MCP_LIMITED;
GRANT USAGE ON SCHEMA ANNUITY_LAB.CORE                  TO ROLE MCP_LIMITED;
GRANT USAGE ON SCHEMA ANNUITY_LAB.AI                    TO ROLE MCP_LIMITED;
GRANT SELECT ON ALL TABLES IN SCHEMA ANNUITY_LAB.CORE   TO ROLE MCP_LIMITED;
GRANT USAGE  ON MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP   TO ROLE MCP_LIMITED;
GRANT SELECT ON SEMANTIC VIEW ANNUITY_LAB.AI.POLICY_SV  TO ROLE MCP_LIMITED;
-- (deliberately NO usage on PRODUCT_DOCS_SEARCH)

SHOW GRANTS ON MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP;


/* ---------------------------------------------------------------------
   STEP 7. Your MCP server URL
   --------------------------------------------------------------------- */
SELECT 'https://' || LOWER(REPLACE(CURRENT_ORGANIZATION_NAME() || '-' || CURRENT_ACCOUNT_NAME(), '_', '-'))
       || '.snowflakecomputing.com/api/v2/databases/ANNUITY_LAB/schemas/AI/mcp-servers/ANNUITY_MCP'
       AS mcp_server_url;
-- Copy this. You'll use it for curl and for the Claude/Cursor connector.


/* ---------------------------------------------------------------------
   STEP 8. Smoke test with a programmatic access token (PAT)
   Snowflake requires a network policy before a PAT can be used
   (error 390432 "Network policy is required" otherwise). Rather than put a
   network policy on your own login (and risk locking yourself out if your
   home IP changes), use a dedicated SERVICE user that only the MCP test uses.

   First, in your Mac terminal, get your public IPv4 address:
       curl -4 -s https://ifconfig.me
   and paste it below in place of 203.0.113.10.
   --------------------------------------------------------------------- */
USE ROLE ACCOUNTADMIN;

CREATE DATABASE IF NOT EXISTS SECURITY_DB;
CREATE SCHEMA IF NOT EXISTS SECURITY_DB.NETWORK;

CREATE OR REPLACE NETWORK RULE SECURITY_DB.NETWORK.MCP_TEST_IPS
  MODE = INGRESS
  TYPE = IPV4
  VALUE_LIST = ('203.0.113.10/32');   -- <<< your IP from ifconfig.me

CREATE OR REPLACE NETWORK POLICY MCP_TEST_POLICY
  ALLOWED_NETWORK_RULE_LIST = ('SECURITY_DB.NETWORK.MCP_TEST_IPS')
  COMMENT = 'Only my IP can use the MCP test service user';

CREATE USER IF NOT EXISTS MCP_TEST_SVC
  TYPE = SERVICE
  DEFAULT_ROLE = MCP_ANALYST
  DEFAULT_WAREHOUSE = MCP_WH
  COMMENT = 'Service identity for MCP curl tests';

ALTER USER MCP_TEST_SVC SET NETWORK_POLICY = MCP_TEST_POLICY;
GRANT ROLE MCP_ANALYST TO USER MCP_TEST_SVC;
GRANT ROLE MCP_LIMITED TO USER MCP_TEST_SVC;

-- If you created PATs on your own user in the earlier version of this step, remove them:
-- ALTER USER IDENTIFIER($my_user) REMOVE PROGRAMMATIC ACCESS TOKEN MCP_ANALYST_TEST;
-- ALTER USER IDENTIFIER($my_user) REMOVE PROGRAMMATIC ACCESS TOKEN MCP_LIMITED_TEST;

ALTER USER MCP_TEST_SVC ADD PROGRAMMATIC ACCESS TOKEN MCP_ANALYST_TEST
  ROLE_RESTRICTION = 'MCP_ANALYST'
  DAYS_TO_EXPIRY = 7
  COMMENT = 'MCP demo smoke test';
-- Copy the token_secret from the result NOW. It's shown once.

ALTER USER MCP_TEST_SVC ADD PROGRAMMATIC ACCESS TOKEN MCP_LIMITED_TEST
  ROLE_RESTRICTION = 'MCP_LIMITED'
  DAYS_TO_EXPIRY = 7
  COMMENT = 'MCP demo least-privilege test';
-- Copy this token_secret too.

-- If curl later returns a network-policy or IP error, your IP probably changed
-- (or your network uses IPv6). Re-check ifconfig.me and update the network rule.

/* Run these from your terminal (not in Snowflake):

export MCP_URL='<url from STEP 7>'
export SNOWFLAKE_PAT='<MCP_ANALYST_TEST token_secret>'

# 1) List tools
curl -sS -X POST "$MCP_URL" \
  -H "Authorization: Bearer $SNOWFLAKE_PAT" \
  -H "X-Snowflake-Authorization-Token-Type: PROGRAMMATIC_ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'

# 2) Ask the analyst tool a question
curl -sS -X POST "$MCP_URL" \
  -H "Authorization: Bearer $SNOWFLAKE_PAT" \
  -H "X-Snowflake-Authorization-Token-Type: PROGRAMMATIC_ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"policy-analyst","arguments":{"message":"What is the surrender rate by product?"}}}'

# 3) Search product docs
curl -sS -X POST "$MCP_URL" \
  -H "Authorization: Bearer $SNOWFLAKE_PAT" \
  -H "X-Snowflake-Authorization-Token-Type: PROGRAMMATIC_ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"product-docs-search","arguments":{"query":"FIA 7 surrender charge schedule","limit":2}}}'

# 4) Call the UDF tool
curl -sS -X POST "$MCP_URL" \
  -H "Authorization: Bearer $SNOWFLAKE_PAT" \
  -H "X-Snowflake-Authorization-Token-Type: PROGRAMMATIC_ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"surrender-charge","arguments":{"product_code":"FIA7","years_held":2}}}'

*/


/* ---------------------------------------------------------------------
   STEP 9. Least-privilege test (article section 4)
   In the terminal, swap to the MCP_LIMITED token and repeat calls 1 and 3:

export SNOWFLAKE_PAT='<MCP_LIMITED_TEST token_secret>'

   Expect: tools/list still works; product-docs-search FAILS (no USAGE on the
   search service).
   --------------------------------------------------------------------- */


/* ---------------------------------------------------------------------
   STEP 10. The "replace drops grants" gotcha (article section 3)
   --------------------------------------------------------------------- */
-- (Optional) Re-run the STEP 5 CREATE OR REPLACE, then:
-- SHOW GRANTS ON MCP SERVER ANNUITY_LAB.AI.ANNUITY_MCP;
-- Expect the USAGE grants to MCP_ANALYST / MCP_LIMITED to be gone.
-- Re-run STEP 6 to restore them.


/* ---------------------------------------------------------------------
   STEP 11. OAuth for Claude (article section 5): users sign in as themselves
   --------------------------------------------------------------------- */
USE ROLE ACCOUNTADMIN;

CREATE OR REPLACE SECURITY INTEGRATION MCP_CLAUDE_OAUTH
  TYPE = OAUTH
  OAUTH_CLIENT = CUSTOM
  ENABLED = TRUE
  OAUTH_CLIENT_TYPE = 'PUBLIC'
  OAUTH_REDIRECT_URI = 'https://claude.ai/api/mcp/auth_callback'
  OAUTH_USE_SECONDARY_ROLES = NONE
  ALLOWED_ROLES_LIST = ('MCP_ANALYST');

SELECT SYSTEM$SHOW_OAUTH_CLIENT_SECRETS('MCP_CLAUDE_OAUTH');   -- name must be UPPERCASE
-- Copy OAUTH_CLIENT_ID and OAUTH_CLIENT_SECRET (don't screenshot the secret).

-- Sessions from Claude should start in the MCP role and warehouse:
ALTER USER IDENTIFIER($my_user) SET DEFAULT_ROLE = 'MCP_ANALYST' DEFAULT_WAREHOUSE = 'MCP_WH';
-- NOTE: this changes your default role in Snowsight too. Undo in STEP 12.

/* In Claude: Settings > Connectors > Add custom connector
   - Name: Snowflake annuity lab
   - URL: <url from STEP 7>
   - Client ID / Client secret: from above
   Then sign in to Snowflake and approve.

   Try: "Which product had the highest surrender rate, and what is its surrender
         charge in year 3?"
   (Claude Desktop may show a localhost redirect URI during setup; if sign-in fails,
    add it with OAUTH_ALTERNATE_REDIRECT_URIS.)
*/


/* ---------------------------------------------------------------------
   STEP 12. Clean up
   --------------------------------------------------------------------- */
-- USE ROLE ACCOUNTADMIN;
-- ALTER USER IDENTIFIER($my_user) SET DEFAULT_ROLE = 'ACCOUNTADMIN';     -- or your previous default
-- DROP USER IF EXISTS MCP_TEST_SVC;                 -- removes its PATs too
-- DROP NETWORK POLICY IF EXISTS MCP_TEST_POLICY;
-- DROP DATABASE IF EXISTS SECURITY_DB;
-- DROP SECURITY INTEGRATION IF EXISTS MCP_CLAUDE_OAUTH;
-- DROP DATABASE IF EXISTS ANNUITY_LAB;
-- DROP WAREHOUSE IF EXISTS MCP_WH;
-- DROP ROLE IF EXISTS MCP_ANALYST; DROP ROLE IF EXISTS MCP_LIMITED; DROP ROLE IF EXISTS MCP_ADMIN;
