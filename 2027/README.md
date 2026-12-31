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
| `dbo.AnalyzeStatistics2012` | `AnalyzeStatistics2012.sql` | Same read-only statistics diagnostic for SQL Server 2012 and later. Uses the plan cache and `DBCC SHOW_STATISTICS`. This is the 2012+ procedure; `dbo.AnalyzeStatistics` remains the 2019+ version. |
| `dbo.Now` | `Now.sql` | Snapshot of current instance activity: active sessions, head blockers and blocking chains, the submitted batch, the SQL currently running, and pending file I/O. |
| `dbo.AnalyzeQueryPlan` | `AnalyzeQueryPlan.sql` | Analyzes one execution plan from pasted showplan XML, a live session, a plan handle, or Query Store, and returns prioritized findings. |
| `dbo.AnalyzeBlocking` | `AnalyzeBlocking.sql` | Analyzes blocked processes right now: chain trees, session detail, decoded wait resources, locks, transactions, SQL, findings, and optional deadlock / blocked-process history. |
| `dbo.AnalyzeJobs` | `AnalyzeJobs.sql` | Reports SQL Agent jobs and steps that ran over the past `@Hours` hours, with names, duration in seconds, success or failure, running jobs, and a failure list. Report Server jobs are excluded unless `@IncludeReportServerJobs = 1`. |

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

Default result sets are settings, a finding summary, ranked findings with a ready-to-run `UPDATE STATISTICS` statement, and query performance from Query Store or the plan cache. `@QuerySource` defaults to `auto`: Query Store when it is readable, otherwise the plan cache. The plan cache only covers plans currently cached. Detailed adds the statistics inventory, ascending-key checks, and histogram skew. An ascending-key finding is reported only when the current max is confirmed beyond the last histogram step. Durations are reported in seconds. The procedure does not update statistics. The procedure creates and runs at database compatibility level 100.

## AnalyzeStatistics2012

This procedure supports SQL Server 2012 and later. Use it on 2012, 2014, 2016, and 2017, or whenever Query Store and `sys.dm_db_stats_histogram` are unavailable. `dbo.AnalyzeStatistics` is unchanged and still requires SQL Server 2019.

```sql
EXEC dbo.AnalyzeStatistics2012 @Database = N'YourDatabase';
EXEC dbo.AnalyzeStatistics2012 @Database = N'YourDatabase', @SchemaName = N'dbo', @TableName = N'Orders', @Level = 'detailed';
EXEC dbo.AnalyzeStatistics2012 @Database = N'YourDatabase', @ProcedureName = N'dbo.SlowReport', @Days = 7;
EXEC dbo.AnalyzeStatistics2012 @Database = N'YourDatabase', @QuerySource = 'plancache';
EXEC dbo.AnalyzeStatistics2012 @Database = N'YourDatabase', @QuerySource = 'none';
```

Default result sets match `dbo.AnalyzeStatistics`: settings, a finding summary, ranked findings with a ready-to-run `UPDATE STATISTICS` statement, and query performance. Query analysis uses the plan cache only. `@QuerySource = 'none'` skips query analysis. `@QueryId` is not supported. Histograms come from `DBCC SHOW_STATISTICS` for a bounded candidate set. `sys.dm_db_stats_properties` requires SQL Server 2012 SP1; on 2012 RTM the procedure falls back to `STATS_DATE` and `STAT_HEADER`. Compatibility level below 130 uses the legacy auto-update threshold. The procedure creates and runs at database compatibility level 100. Generated `UPDATE STATISTICS` text does not use `PERSIST_SAMPLE_PERCENT`. Durations are reported in seconds. The procedure does not update statistics.

## Now

```sql
EXEC dbo.Now;
EXEC dbo.Now @Database = N'YourDatabase';
EXEC dbo.Now @IncludeSleeping = 1;
EXEC dbo.Now @Print = 1;
EXEC dbo.Now @WaitIfBlocked = 1, @WaitSeconds = 3;
```

`EXEC dbo.Now` with no parameters returns five result sets: snapshot summary, blocking chains, session activity, current statement plus batch and input buffer, and pending file I/O. Sleeping sessions are omitted unless they are blocking, blocked, holding an open transaction, or `@IncludeSleeping = 1`. `@Database` limits the snapshot and still includes related blockers. Default output is result sets; `@Print = 1` adds summary banners. The three-second wait after blocking is off unless `@WaitIfBlocked = 1`. Durations are reported in seconds. The procedure creates and runs at database compatibility level 100. `Procedures/Now.sql` remains the SQL Server 2012 variant.

## AnalyzeQueryPlan

```sql
EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml;
EXEC dbo.AnalyzeQueryPlan @SessionId = 57;
EXEC dbo.AnalyzeQueryPlan @PlanHandle = @PlanHandle;
EXEC dbo.AnalyzeQueryPlan @Database = N'YourDatabase', @QueryId = 42;
EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml, @Level = 'detailed', @TopN = 20;
```

Provide exactly one plan source. Prefer an actual plan with runtime counters. `@SessionId` reads `sys.dm_exec_query_statistics_xml` and needs lightweight profiling. `@PlanHandle` reads `sys.dm_exec_query_plan_stats` when `LAST_QUERY_PLAN_STATS` or trace flag 2451 is on, and otherwise falls back to the estimated cached plan. Query Store plans are estimated only. Default result sets are SUMMARY, FINDINGS, OPERATORS, and WAITS or PARAMETERS when those elements are present. `@Level = 'detailed'` returns every operator. Times are reported in seconds. The procedure creates and runs at database compatibility level 100.

## AnalyzeBlocking

```sql
EXEC dbo.AnalyzeBlocking;
EXEC dbo.AnalyzeBlocking @Database = N'YourDatabase';
EXEC dbo.AnalyzeBlocking @MinWaitSeconds = 5, @IncludeLocks = 1;
EXEC dbo.AnalyzeBlocking @IncludePlans = 1, @Level = 'detailed';
EXEC dbo.AnalyzeBlocking @IncludeHistory = 1, @HistoryHours = 24;
EXEC dbo.AnalyzeBlocking @Print = 1;
```

`EXEC dbo.AnalyzeBlocking` with no parameters snapshots current blocking. Default result sets are SUMMARY, FINDINGS, CHAINS, SESSIONS, LOCKS, TRANSACTIONS, SQL, and HISTORY_DEADLOCKS / HISTORY_BLOCKED_PROCESS. `@Level = 'summary'` returns SUMMARY, FINDINGS, CHAINS, and history. When nothing is blocked, SUMMARY reports `No blocking detected` and history is still returned if requested. Wait resources are decoded for KEY, PAGE, RID, OBJECT, and related lock types. CXPACKET self-waits are excluded from lock-blocking chains. `@Print = 1` writes a readable chain tree. Times are reported in seconds. Requires VIEW SERVER STATE. The procedure creates and runs at database compatibility level 100.

## AnalyzeJobs

```sql
EXEC dbo.AnalyzeJobs;
EXEC dbo.AnalyzeJobs @Hours = 24;
EXEC dbo.AnalyzeJobs @Hours = 1, @FailedOnly = 1;
EXEC dbo.AnalyzeJobs @JobName = N'%Backup%', @IncludeSteps = 0;
EXEC dbo.AnalyzeJobs @Hours = 24, @Level = 'detailed';
EXEC dbo.AnalyzeJobs @IncludeReportServerJobs = 1;
```

`EXEC dbo.AnalyzeJobs` with no parameters looks back 24 hours. Result sets are SUMMARY (per job: runs, succeeded, failed, retried, canceled, last outcome, duration seconds versus the prior 30-day average, enabled, next scheduled run), JOB_RUNS (job outcome rows), STEP_RUNS (when `@IncludeSteps = 1`), RUNNING_NOW (current Agent session plus the matching SPID decoded from `SQLAgent - TSQL JobStep` program names), and FAILURES (always returned, newest first). Job, step, category, and owner names are shown; `job_id` appears only as an extra detailed column. `@JobName` is a LIKE filter. `@FailedOnly = 1` keeps failed jobs and steps. `@Level` is `summary` or `detailed`. `@IncludeReportServerJobs` defaults to 0 and excludes SSRS Report Server jobs from every result set; pass 1 to include them and resolve report path / subscription description when a Report Server catalog is readable. Run duration is converted from the Agent HHMMSS integer, including values of 100 hours or more. Times are reported in seconds. Needs permission to read msdb job history. VIEW SERVER STATE is needed to decode Agent job-step SPIDs. The procedure creates and runs at database compatibility level 100.
