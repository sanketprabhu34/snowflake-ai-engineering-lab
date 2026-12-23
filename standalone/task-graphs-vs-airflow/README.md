# Task graphs vs Airflow

Companion code for **[Do You Still Need Airflow for Snowflake Pipelines? An Honest Answer From Someone Who's Run Both](https://medium.com/snowflake/do-you-still-need-airflow-for-snowflake-pipelines-an-honest-answer-from-someone-whos-run-both-0e8d4a5a9036)**.

`setup.sql` builds a raw → silver → gold pipeline as a Snowflake **task graph**, then walks through:

- Creating member tasks, the graph, `COMMIT` and `EXECUTE TASK GRAPH`
- A failure branch with `SYSTEM$PREDECESSORS_STATE('ALL_FAILED')`
- Retrying only the failed part with `EXECUTE TASK GRAPH ... RETRY LAST`
- Atomic deployment: staging a change, inspecting `has_pending_changes`, then committing

Task graph objects and advanced branching were **Preview** features when this was written (Oct 2026).

Run it top to bottom in Snowsight. The graph is never resumed on its schedule, so it only uses credits when you run it. Cleanup is at the end.
