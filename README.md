# Snowflake AI Engineering Lab

Hands-on code for my article series on **AI engineering in Snowflake**: agents, MCP, evaluation, security, cost and forecasting, built end to end on a Snowflake trial account.

Every lab uses the same small, **fictional** annuity company (policies, premiums, product documents), so each article builds on the last. No real company data is used anywhere.

Articles are published on [Snowflake's Medium publication](https://medium.com/snowflake). Each folder's README links to its article.

## Labs

| # | Lab | What you build | Article |
|---|---|---|---|
| 01 | [Snowflake-managed MCP server](01-snowflake-managed-mcp-server/) | A semantic view, Cortex Search service and UDF exposed to Claude/Cursor as MCP tools, with per-role access, PAT testing and OAuth | *Your AI Assistant Shouldn't Have a Snowflake Password* (link coming) |
| 02+ | Coming weekly | SSO for agents, semantic views for finance, eval suites, human-in-the-loop, forecasting, FinOps, MCP security review | |

## Standalone demos from earlier articles

| Demo | Article |
|---|---|
| [Task graphs vs Airflow](standalone/task-graphs-vs-airflow/) | [Do You Still Need Airflow for Snowflake Pipelines?](https://medium.com/snowflake/do-you-still-need-airflow-for-snowflake-pipelines-an-honest-answer-from-someone-whos-run-both-0e8d4a5a9036) |
| [Dynamic Tables for SCD Type 2](standalone/dynamic-tables-scd2/) | *Do You Still Need dbt Snapshots for SCD Type 2?* (link coming) |

## Before you start

- A Snowflake account where you can use `ACCOUNTADMIN`. A [free trial](https://signup.snowflake.com/) works.
- Run each `setup.sql` top to bottom in a Snowsight SQL worksheet. Every script has numbered steps and a commented-out cleanup step at the end.
- Several features used here are in **Preview** at the time of writing. Each script says which. Syntax can change, so check the current Snowflake docs if a statement fails.
- Scripts create small XSMALL warehouses with 60-second auto-suspend. Run the cleanup step when you're done.

## Security

- Never commit tokens or secrets. `.env` files are ignored by `.gitignore`; use the provided `.env.example` files.
- Programmatic access tokens in these labs are role-restricted, short-lived and issued to a dedicated service user.

## Found a problem?

Open an issue with the step number and the error message. Snowflake features move quickly, and corrections are welcome.

## License

[MIT](LICENSE)
