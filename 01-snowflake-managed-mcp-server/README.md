# Lab 01: Snowflake-managed MCP server

Give AI assistants (Claude, Cursor, ChatGPT) governed access to Snowflake data tools, where every tool call runs with the calling user's own role.

**Article:** *Your AI Assistant Shouldn't Have a Snowflake Password: Setting Up the Snowflake-Managed MCP Server* (link coming)

## What you build

- Fictional annuity data: 500 policies, premiums and three product guides
- `POLICY_SV`: a semantic view for plain-English questions (Cortex Analyst)
- `PRODUCT_DOCS_SEARCH`: a Cortex Search service over product guides
- `SURRENDER_CHARGE_PCT`: a SQL UDF exposed as a custom tool
- `ANNUITY_MCP`: an MCP server exposing those three plus read-only SQL
- Two roles to show least privilege: `MCP_ANALYST` (all tools) and `MCP_LIMITED` (no search)
- A service user with a network policy and role-restricted programmatic access tokens (PATs)
- An OAuth security integration so Claude users sign in as themselves

## Files

| File | Purpose |
|---|---|
| `setup.sql` | Everything in Snowflake, steps 0 to 12 |
| `test_mcp.sh` | curl smoke tests: `tools/list` and one call per tool |
| `.env.example` | Template for `MCP_URL` and `SNOWFLAKE_PAT` |
| `clients/cursor-mcp.json` | Cursor MCP config (OAuth) |

## Run it

1. Run `setup.sql` **steps 0 to 7** in Snowsight. Step 7 prints your MCP server URL.
2. Get your public IPv4 with `curl -4 -s https://ifconfig.me`, put it into the network rule in **step 8**, and run step 8. Copy both token secrets; they're shown once.
3. In a terminal:
   ```bash
   cp .env.example .env    # paste MCP_URL and the MCP_ANALYST_TEST token
   source .env
   ./test_mcp.sh
   ```
4. **Least-privilege test (step 9):** put the `MCP_LIMITED_TEST` token in `.env`, `source .env`, then `./test_mcp.sh search`. The search tool should be refused even though the server is visible.
5. **Connect Claude (step 11):** create the OAuth integration, then in Claude go to Settings > Connectors > Add custom connector with the URL, client ID and client secret.
6. **Clean up (step 12)** when you're done.

## Gotchas you may hit

- `390432: Network policy is required`: Snowflake requires a network policy before it accepts a PAT. Step 8 handles this with a dedicated service user so your own login isn't restricted to one IP.
- **`CREATE OR REPLACE MCP SERVER` drops all grants on the server.** There is no `ALTER MCP SERVER`. Re-run step 6 after any change.
- Use hyphens, not underscores, in the account part of the URL.
- `tools/call` responses come back as a Server-Sent Events stream, so keep the `Accept: application/json, text/event-stream` header.

## Docs

- [Snowflake-managed MCP server](https://docs.snowflake.com/en/user-guide/snowflake-cortex/cortex-agents-mcp)
- [CREATE MCP SERVER](https://docs.snowflake.com/en/sql-reference/sql/create-mcp-server)
