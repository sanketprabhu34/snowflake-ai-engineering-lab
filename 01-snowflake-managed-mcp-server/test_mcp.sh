#!/usr/bin/env bash
# Smoke-test the Snowflake-managed MCP server with a programmatic access token.
# Usage:
#   cp .env.example .env   # fill in MCP_URL and SNOWFLAKE_PAT
#   source .env
#   ./test_mcp.sh            # runs all four calls
#   ./test_mcp.sh list       # or one of: list | analyst | search | udf
set -euo pipefail

: "${MCP_URL:?Set MCP_URL (see .env.example)}"
: "${SNOWFLAKE_PAT:?Set SNOWFLAKE_PAT (see .env.example)}"

call() {
  curl -sS -X POST "$MCP_URL" \
    -H "Authorization: Bearer $SNOWFLAKE_PAT" \
    -H "X-Snowflake-Authorization-Token-Type: PROGRAMMATIC_ACCESS_TOKEN" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    -d "$1"
  echo
}

list()    { echo "== tools/list";              call '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'; }
analyst() { echo "== policy-analyst";          call '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"policy-analyst","arguments":{"message":"What is the surrender rate by product?"}}}'; }
search()  { echo "== product-docs-search";     call '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"product-docs-search","arguments":{"query":"FIA 7 surrender charge schedule","limit":2}}}'; }
udf()     { echo "== surrender-charge (UDF)";  call '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"surrender-charge","arguments":{"product_code":"FIA7","years_held":2}}}'; }

case "${1:-all}" in
  list) list ;; analyst) analyst ;; search) search ;; udf) udf ;;
  all) list; analyst; search; udf ;;
  *) echo "Unknown command: $1 (use list | analyst | search | udf)"; exit 1 ;;
esac
