# Dynamic Tables for SCD Type 2

Companion code for **Do You Still Need dbt Snapshots for SCD Type 2?** (link coming).

`setup.sql` has two parts:

- **Part A: the source already keeps history.** An SCD2 dimension from a change log using a top-level `LEAD` in its own dynamic table, with `is_current` one level down.
- **Part B: the source overwrites rows.** A custom incremental dynamic table captures each change with `CHANGES()`, and the same `LEAD` pattern builds SCD2 on top. Step B5 tests whether two updates between refreshes collapse into one version.

Check the current release notes for the GA/Preview status of the Dec 2026 LEAD/LAG optimization and of custom incremental dynamic tables.

All refreshes are manual, so nothing runs in the background. Cleanup is at the end.
