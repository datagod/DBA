# 2027

This folder holds advanced SQL Server procedures. Deploy `dbaHelp.sql` first, then the other scripts, and run `EXEC dbo.dbaHelp;` for the catalog.

| Procedure | File | Description |
|-----------|------|-------------|
| `dbo.dbaHelp` | `dbaHelp.sql` | Lists the 2027 procedures, installation status, and how to call each one. |
| `dbo.AnalyzeQueryStore` | `AnalyzeQueryStore.sql` | Analyzes Query Store on a target database for recent duration, CPU, reads, waits, and plan changes. |
| `dbo.FindInjectionPoints` | `FindInjectionPoints.sql` | Scans stored procedures that have input parameters for dynamic SQL that concatenates an input parameter, then ranks each finding. |
| `dbo.FixInjectionPoints` | `FixInjectionPoints.sql` | Rewrites one stored procedure to replace concatenated EXEC/EXECUTE SQL with parameterized `sp_executesql`. |
| `dbo.FindAudits` | `FindAudits.sql` | Lists configured SQL Server Audits and available `.sqlaudit` files on disk. |
| `dbo.ExamineAudits` | `ExamineAudits.sql` | Summarizes or lists records from a SQL Server audit file, folder, or wildcard path. |
| `dbo.ShowBlackBox` | `ShowBlackBox.sql` | Dumps the default trace and other active file traces from `sys.traces`. |
| `dbo.FindSuspiciousActivity` | `FindSuspiciousActivity.sql` | Scans the error log, default / black-box traces, and server file audits for suspicious activity. |
| `dbo.ProtectDatabaseDDL` | `ProtectDatabaseDDL.sql` | Manages a database DDL trigger that blocks table changes unless the login is a sysadmin. |
| `dbo.DefineExtendedEvent` | `DefineExtendedEvent.sql` | Generates T-SQL for an Extended Events session that captures SQL statements, logins, and logouts. Optional login filter. Does not execute the generated session DDL. |
| `dbo.ShowLoginActivity` | `ShowLoginActivity.sql` | Searches traces, audits, Extended Events, error logs, live sessions, and login metadata for proof of logins for one login name. Default window is 7 days; `@StartDate` / `@EndDate` set an explicit range. |
| `dbo.AnalyzeStatistics` | `AnalyzeStatistics.sql` | Read-only statistics diagnostic for stale stats, sample rates, confirmed ascending keys, histogram skew, and expensive or flipping queries. Uses Query Store when available and otherwise the plan cache. Recommends `UPDATE STATISTICS` without executing it. |

## ShowLoginActivity

```sql
EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin';
EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @Days = 7;
EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @StartDate = '20261201', @EndDate = '20261228';
EXEC dbo.ShowLoginActivity @LoginName = N'DOMAIN\SomeLogin', @Days = 30, @Level = 'detailed', @TopN = 200;
EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @Days = 0, @IncludeOrphanedFiles = 1;
```

`@Days` defaults to 7. `@StartDate` / `@EndDate` override `@Days`. `@Days = 0` scans every retained event. Leftover `.trc` / `.xel` / `.sqlaudit` files are skipped unless `@IncludeOrphanedFiles = 1`. The second result set reports the active date window and elapsed seconds for each source.

## AnalyzeStatistics

```sql
EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase';
EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @SchemaName = N'dbo', @TableName = N'Orders', @Level = 'detailed';
EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @ProcedureName = N'dbo.SlowReport', @Days = 7;
EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @QuerySource = 'plancache';
EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @QueryId = 42, @Level = 'detailed';
```

Default result sets are settings, a finding summary, ranked findings with a ready-to-run `UPDATE STATISTICS` statement, and query performance from Query Store or the plan cache. `@QuerySource` defaults to `auto`: Query Store when it is readable, otherwise the plan cache. The plan cache only covers plans currently cached. Detailed adds the statistics inventory, ascending-key checks, and histogram skew. An ascending-key finding is reported only when the current max is confirmed beyond the last histogram step. Durations are reported in seconds. The procedure does not update statistics.
