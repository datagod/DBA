/*
  dbaHelp.sql
  2027 Advanced Procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.dbaHelp;
    EXEC dbo.dbaHelp @ProcedureName = N'dbaHelp';
    EXEC dbo.dbaHelp @Search = N'help';

  Lists the 2027 advanced procedures, what each one is for, whether it is
  installed in the current database, and how to call it. Pass @ProcedureName
  for full details, usage examples, and live sys.parameters metadata. Pass
  @Search to filter by keyword across name, category, or description.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.dbaHelp') IS NOT NULL
BEGIN
    PRINT 'Dropping: dbaHelp'
    DROP PROCEDURE dbo.dbaHelp
END
GO

PRINT 'Creating: dbaHelp'
GO

CREATE PROCEDURE dbo.dbaHelp
(
    @ProcedureName sysname       = NULL,
    @Search        nvarchar(100) = NULL
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Catalog of the 2027 advanced procedures. With no arguments, returns a grid of
--               registered procedures, category, description, installation status, and example
--               EXEC calls. @ProcedureName returns full details, usage examples, and live
--               sys.parameters metadata. @Search filters by keyword across name, category, or
--               description. Installation status is read from sys.procedures in the current
--               database. Requires SQL Server 2019 (15.x) or later. Does not list procedures
--               outside the 2027 catalog.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Registered all 8 new 2027 procedures in the catalog.
---------------------------------------------------------------------------------------------------
-- Version:      1.2
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.DefineExtendedEvent, which generates Extended Events session DDL
--               for SQL statements, logins, and logouts without executing that DDL.
---------------------------------------------------------------------------------------------------
-- Version:      1.3
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.ShowLoginActivity.
---------------------------------------------------------------------------------------------------
-- Version:      1.4
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Documented ShowLoginActivity date-range parameters, the 7-day default window,
--               and per-source elapsed seconds.
---------------------------------------------------------------------------------------------------
-- Version:      1.5
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Documented FindInjectionPoints progress messages and the optional @ShowProgress
--               parameter. Finding rows and existing parameters are unchanged.
---------------------------------------------------------------------------------------------------
-- Version:      1.6
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.AnalyzeStatistics, including plan-cache fallback when Query Store is off.
---------------------------------------------------------------------------------------------------
-- Version:      1.7
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Documented that FindInjectionPoints now reports only dynamic SQL that
--               concatenates an input parameter, and that procedures with no input
--               parameters are skipped. Existing parameters and result columns are unchanged.
---------------------------------------------------------------------------------------------------
-- Version:      1.8
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.AnalyzeStatistics2012, the SQL Server 2012+ statistics diagnostic
--               that uses the plan cache and DBCC SHOW_STATISTICS instead of Query Store and
--               sys.dm_db_stats_histogram.
---------------------------------------------------------------------------------------------------
-- Version:      1.9
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.Now, the SQL Server 2019+ current-activity snapshot for active
--               sessions, blocking chains, running SQL, input buffers, and pending file I/O.
---------------------------------------------------------------------------------------------------
-- Version:      1.10
-- Date Revised: December 30, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.AnalyzeQueryPlan, which shreds one showplan XML document and returns
--               prioritized findings for actual or estimated plans.
---------------------------------------------------------------------------------------------------
-- Version:      1.11
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.AnalyzeBlocking, which snapshots current blocking chains and
--               optional deadlock / blocked-process history with decoded wait resources.
---------------------------------------------------------------------------------------------------
-- Version:      1.12
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Registered dbo.AnalyzeJobs, which reports SQL Agent jobs and steps that ran
--               over the past @Hours hours with names, duration in seconds, and success or failure.
---------------------------------------------------------------------------------------------------
-- Version:      1.13
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Documented AnalyzeJobs @IncludeReportServerJobs (default 0), which excludes
--               SSRS Report Server jobs unless the caller asks to include them.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON

DECLARE
    @MajorVersion   tinyint,
    @SchemaFilter   sysname,
    @NameFilter     sysname,
    @MatchCount     int,
    @DetailSchema   sysname,
    @DetailName     sysname,
    @DetailObjectId int,
    @HowToCall      nvarchar(400)

SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))

IF @MajorVersion < 15
BEGIN
    RAISERROR('dbaHelp requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

IF @ProcedureName IS NOT NULL
BEGIN
    SET @ProcedureName = REPLACE(REPLACE(LTRIM(RTRIM(@ProcedureName)), N'[', N''), N']', N'')
    IF @ProcedureName = N''
        SET @ProcedureName = NULL
END

IF @Search IS NOT NULL
BEGIN
    SET @Search = LTRIM(RTRIM(@Search))
    IF @Search = N''
        SET @Search = NULL
    ELSE IF CHARINDEX(N'%', @Search) = 0 AND CHARINDEX(N'[', @Search) = 0
        SET @Search = N'%' + @Search + N'%'
END

SET @SchemaFilter = NULL
SET @NameFilter = @ProcedureName

IF @ProcedureName IS NOT NULL
   AND CHARINDEX(N'.', @ProcedureName) > 0
   AND CHARINDEX(N'%', @ProcedureName) = 0
   AND CHARINDEX(N'[', @ProcedureName) = 0
BEGIN
    SET @SchemaFilter = PARSENAME(@ProcedureName, 2)
    SET @NameFilter = PARSENAME(@ProcedureName, 1)
END

DECLARE @Catalog TABLE
(
    SortOrder     int            NOT NULL PRIMARY KEY,
    SchemaName    sysname        NOT NULL,
    ProcedureName sysname        NOT NULL,
    Category      nvarchar(40)   NOT NULL,
    Description   nvarchar(400)  NOT NULL,
    Parameters    nvarchar(500)  NOT NULL,
    HowToCall     nvarchar(400)  NOT NULL,
    Notes         nvarchar(1000) NULL
)

DECLARE @Usage TABLE
(
    ProcedureName sysname       NOT NULL,
    ExampleOrder  int           NOT NULL,
    ExampleCall   nvarchar(400) NOT NULL,
    PRIMARY KEY (ProcedureName, ExampleOrder)
)

INSERT INTO @Catalog
(
    SortOrder, SchemaName, ProcedureName, Category, Description, Parameters, HowToCall, Notes
)
VALUES
    (1, N'dbo', N'dbaHelp', N'Help',
     N'Lists 2027 advanced procedures, explains what each is for, and shows how to call them.',
     N'@ProcedureName sysname = NULL, @Search nvarchar(100) = NULL',
     N'EXEC dbo.dbaHelp;',
     N'Pass @ProcedureName for full details and live sys.parameters metadata. Pass @Search to filter by keyword across name, category, or description.'),
    (2, N'dbo', N'AnalyzeQueryStore', N'Performance',
     N'Analyzes Query Store on a target database for the past @Days. Default level returns configuration, totals, top queries, waits, and multi-plan or regressed queries. Detailed adds per-plan metrics, plan regression, wait detail, and a workload trend.',
     N'@Database sysname, @Days int = 7, @Level varchar(20) = ''default'', @TopN int = 25',
     N'EXEC dbo.AnalyzeQueryStore @Database = N''YourDatabase'';',
     N'@Database is required. Query Store must be enabled and READ_WRITE or READ_ONLY. @Days must be 1 or greater. @Level is default or detailed. @TopN defaults to 25 and is capped at 500. Duration, CPU, and wait times are reported in seconds.'),
    (3, N'dbo', N'FindInjectionPoints', N'Security',
     N'Scans stored procedures that have input parameters for dynamic SQL that concatenates an input parameter into a command string and then executes it. Reports EXEC/EXECUTE of a concatenated string or variable and sp_executesql whose command text concatenates an input parameter, ranks each finding, and recommends parameterized sp_executesql.',
     N'@Database sysname = NULL, @SchemaName sysname = NULL, @ProcedureName sysname = NULL, @MinCriticality varchar(20) = NULL, @ShowProgress bit = 1',
     N'EXEC dbo.FindInjectionPoints;',
     N'@Database defaults to the current database. Procedures with no input parameters are skipped. @MinCriticality is Critical, High, Medium, Low, or NULL. @ShowProgress defaults to 1 and writes scan progress to the client Messages tab, including candidate count versus total procedures; pass 0 to suppress those messages. Does not rewrite code; use dbo.FixInjectionPoints for that. Needs access to the target database and readable procedure definitions.'),
    (4, N'dbo', N'FixInjectionPoints', N'Security',
     N'Rewrites one stored procedure so concatenated EXEC/EXECUTE dynamic SQL becomes sys.sp_executesql with named parameters. Identifier concatenations are wrapped with QUOTENAME. Previews by default.',
     N'@Database sysname = NULL, @ProcedureName sysname, @SchemaName sysname = N''dbo'', @Execute bit = 0',
     N'EXEC dbo.FixInjectionPoints @Database = N''YourDatabase'', @ProcedureName = N''YourProcedure'';',
     N'@ProcedureName is required. @Database defaults to the current database. @SchemaName defaults to dbo. @Execute = 0 previews; @Execute = 1 applies CREATE OR ALTER. Review ManualReviewNotes before applying. Does not scan a whole database.'),
    (5, N'dbo', N'FindAudits', N'Audit',
     N'Lists configured SQL Server Audits and available .sqlaudit files. Result set 1 covers server audits, file-target settings, status, and linked specifications. Result set 2 enumerates .sqlaudit files on disk.',
     N'@AuditPath nvarchar(4000) = NULL, @IncludeDisabled bit = 1',
     N'EXEC dbo.FindAudits;',
     N'Does not read audit records; use dbo.ExamineAudits for that. VIEW SERVER SECURITY STATE is needed for audit status. VIEW SERVER STATE is needed to enumerate folders. @IncludeDisabled defaults to 1. @AuditPath adds an extra folder to scan.'),
    (6, N'dbo', N'ExamineAudits', N'Audit',
     N'Summarizes or lists records from a SQL Server audit file, folder, or wildcard path. Default level returns an overview plus action, principal, and object summaries. Detailed level returns chronological audit records.',
     N'@AuditFilePath nvarchar(4000), @Level varchar(20) = ''default'', @Days int = NULL, @ActionId varchar(10) = NULL, @PrincipalName sysname = NULL, @DatabaseName sysname = NULL, @FailedOnly bit = 0, @TopN int = 500',
     N'EXEC dbo.ExamineAudits @AuditFilePath = N''C:\Audits\*.sqlaudit'';',
     N'@AuditFilePath is required. A folder path is treated as that folder plus *.sqlaudit. SQL Server 2019 needs CONTROL SERVER; SQL Server 2022 and later need VIEW SERVER SECURITY AUDIT. @Days filters against UTC. @TopN defaults to 500; 0 returns every matching row.'),
    (7, N'dbo', N'ShowBlackBox', N'Trace',
     N'Dumps the SQL Server default trace and any active black-box or file traces from sys.traces. Default level returns metadata, an event/category summary, and recent key events. Detailed level returns a verbose event dump.',
     N'@TraceId int = NULL, @TraceFilePath nvarchar(4000) = NULL, @Level varchar(20) = ''default'', @Hours int = 24, @EventCategory nvarchar(128) = NULL, @DatabaseName sysname = NULL, @LoginName sysname = NULL, @TopN int = 500',
     N'EXEC dbo.ShowBlackBox;',
     N'Requires ALTER TRACE. @Hours defaults to 24; NULL keeps every event in the opened rollover files. @TopN defaults to 500; 0 returns every matching row. Duration and CPU are reported in seconds. This is not the Performance Tuning Framework trace.'),
    (8, N'dbo', N'FindSuspiciousActivity', N'Security',
     N'Scans the SQL Server error log, default / black-box traces, and enabled server file audits for login bursts, privilege changes, audit or trace tampering, and other security-relevant activity in the last @Hours.',
     N'@Hours int = 24, @FailedLoginThreshold int = 10, @LoginBurstThreshold int = 500, @Level varchar(20) = ''default'', @IncludeErrorLog bit = 1, @IncludeBlackBox bit = 1, @IncludeAudits bit = 1, @MaxLogArchives int = 3',
     N'EXEC dbo.FindSuspiciousActivity;',
     N'Missing or unreadable sources are noted; the procedure still succeeds. Error log needs EXECUTE on xp_readerrorlog, traces need ALTER TRACE, and audit files need CONTROL SERVER on SQL Server 2019. @Level is default or detailed. @Hours must be 1 or greater.'),
    (9, N'dbo', N'ProtectDatabaseDDL', N'Security',
     N'Creates, updates, disables, drops, or reports a database DDL trigger that blocks CREATE TABLE, ALTER TABLE, DROP TABLE, and table or table-column RENAME unless the login is a sysadmin.',
     N'@Database sysname = NULL, @Action varchar(20) = ''ENABLE'', @TriggerName sysname = N''trg_ProtectDatabaseDDL_Tables'', @PreviewOnly bit = 0',
     N'EXEC dbo.ProtectDatabaseDDL @Database = N''YourDatabase'';',
     N'@Database is required and cannot be a system database. @Action defaults to ENABLE; also accepts CREATE, DISABLE, DROP, REMOVE, and STATUS. @PreviewOnly = 1 prints the script without applying it. Does not protect TRUNCATE TABLE, index DDL, or permission changes.'),
    (10, N'dbo', N'DefineExtendedEvent', N'Trace',
     N'Generates T-SQL that creates an Extended Events session for sql_batch_completed, rpc_completed, login, and logout. Optional @LoginName filters the session to one login. Prints and returns the script and does not execute CREATE EVENT SESSION.',
     N'@LoginName sysname = NULL, @SessionName sysname = NULL, @Target varchar(20) = ''event_file'', @FilePath nvarchar(4000) = NULL, @MaxFileSizeMB int = 50, @MaxRolloverFiles int = 5, @IncludeSystemSessions bit = 0',
     N'EXEC dbo.DefineExtendedEvent;',
     N'@LoginName NULL captures every login. A value filters on sqlserver.server_principal_name and sqlserver.session_server_principal_name. @SessionName defaults to CaptureSqlAndLogins. @Target is event_file or ring_buffer. @FilePath defaults to the instance error-log directory. Review the script before running it. Failed logins are not included.'),
    (11, N'dbo', N'ShowLoginActivity', N'Security',
     N'Searches traces, audits, Extended Events, error logs, live sessions, login metadata, ring buffers, and leftover log-folder files for proof of logins for one login name. Lists time, login name, and source of each match.',
     N'@LoginName sysname, @Days int = 7, @StartDate datetime2(0) = NULL, @EndDate datetime2(0) = NULL, @Level varchar(20) = ''default'', @TopN int = 500, @MaxLogArchives int = 6, @IncludeOrphanedFiles bit = 0',
     N'EXEC dbo.ShowLoginActivity @LoginName = N''SomeLogin'';',
     N'@LoginName is required. Default window is the last 7 days. @StartDate / @EndDate set an explicit local-time range and override @Days. @Days = 0 keeps every retained event. @IncludeOrphanedFiles = 1 scans leftover log-folder files. The source summary reports the date window and elapsed seconds. @Level is default or detailed. Missing or unreadable sources are noted; the procedure still succeeds. Traces need ALTER TRACE, audit files need CONTROL SERVER on SQL Server 2019, and the error log needs EXECUTE on xp_readerrorlog.'),
    (12, N'dbo', N'AnalyzeStatistics', N'Performance',
     N'Read-only statistics diagnostic. Reports stale stats, sample rates, confirmed ascending keys, histogram skew, and expensive or flipping queries. Uses Query Store when available and otherwise the plan cache. Does not update statistics.',
     N'@Database sysname, @SchemaName sysname = NULL, @TableName sysname = NULL, @ProcedureName sysname = NULL, @QueryId bigint = NULL, @QuerySource varchar(20) = ''auto'', @Days int = 7, @Level varchar(20) = ''default'', @TopN int = 50, @CheckAscendingKey bit = 1',
     N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'';',
     N'@Database is required. Optional @SchemaName / @TableName, @ProcedureName, or @QueryId narrow the scan. @QuerySource is auto, querystore, plancache, or none; auto prefers Query Store and falls back to the plan cache. The plan cache only covers plans currently cached. @Days defaults to 7. @Level is default or detailed. @TopN defaults to 50 and is capped at 500. @CheckAscendingKey defaults to 1 and confirms ascending keys with IDENT_CURRENT or a single-row index seek. Duration values are reported in seconds.'),
    (13, N'dbo', N'AnalyzeStatistics2012', N'Performance',
     N'Read-only statistics diagnostic for SQL Server 2012 and later. Reports stale stats, sample rates, confirmed ascending keys, histogram skew, and expensive or flipping queries from the plan cache. Does not update statistics.',
     N'@Database sysname, @SchemaName sysname = NULL, @TableName sysname = NULL, @ProcedureName sysname = NULL, @QuerySource varchar(20) = ''auto'', @Days int = 7, @Level varchar(20) = ''default'', @TopN int = 50, @CheckAscendingKey bit = 1',
     N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'';',
     N'@Database is required. Optional @SchemaName / @TableName or @ProcedureName narrow the scan. @QuerySource is auto, plancache, or none; auto and plancache both use the plan cache, which only covers plans currently cached. Query Store and @QueryId are not used. @Days defaults to 7. @Level is default or detailed. @TopN defaults to 50 and is capped at 500. @CheckAscendingKey defaults to 1. Histograms are read with DBCC SHOW_STATISTICS. sys.dm_db_stats_properties needs SQL Server 2012 SP1. Duration values are reported in seconds. Requires SQL Server 2012 (11.x) or later.'),
    (14, N'dbo', N'Now', N'Monitoring',
     N'Snapshot of current instance activity: active sessions, head blockers and blocking chains, the submitted batch, the SQL currently running, and pending file I/O.',
     N'@Database sysname = NULL, @IncludeSleeping bit = 0, @Print bit = 0, @WaitIfBlocked bit = 0, @WaitSeconds tinyint = 3',
     N'EXEC dbo.Now;',
     N'EXEC dbo.Now with no parameters works. @Database limits the snapshot to one database and still walks related blockers. Sleeping sessions are omitted unless they are blocking, blocked, holding an open transaction, or @IncludeSleeping = 1. Default output is result sets; @Print = 1 adds summary banners. @WaitIfBlocked defaults to 0. Durations are reported in seconds. Requires VIEW SERVER STATE.'),
    (15, N'dbo', N'AnalyzeQueryPlan', N'Performance',
     N'Analyzes one execution plan by shredding showplan XML and returning prioritized findings: root metrics, hotspots, cardinality misses, residual predicates, lookups, spills, waits, and parameter sniffing.',
     N'@PlanXml xml = NULL, @SessionId int = NULL, @PlanHandle varbinary(64) = NULL, @Database sysname = NULL, @QueryId bigint = NULL, @TopN int = 10, @Level varchar(10) = ''summary''',
     N'EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml;',
     N'Provide exactly one source: @PlanXml, @SessionId, @PlanHandle, or @Database with @QueryId. Prefer an actual plan. @SessionId needs lightweight profiling and VIEW SERVER STATE. @PlanHandle uses last-query-plan stats when LAST_QUERY_PLAN_STATS or trace flag 2451 is on, otherwise the estimated cached plan. Query Store plans are estimated only. @Level is summary or detailed. @TopN defaults to 10. Times are reported in seconds.'),
    (16, N'dbo', N'AnalyzeBlocking', N'Monitoring',
     N'Analyzes blocked processes right now: chain trees, session detail, decoded wait resources, locks, transactions, SQL, findings, and optional deadlock / blocked-process history.',
     N'@Database sysname = NULL, @MinWaitSeconds decimal(12,3) = 0, @IncludePlans bit = 0, @IncludeLocks bit = 1, @IncludeHistory bit = 1, @HistoryHours int = 24, @Level varchar(10) = ''detailed'', @Print bit = 0',
     N'EXEC dbo.AnalyzeBlocking;',
     N'EXEC dbo.AnalyzeBlocking with no parameters works. @Database limits the snapshot and still walks related blockers. @MinWaitSeconds defaults to 0. @IncludeLocks defaults to 1. @IncludeHistory defaults to 1 and reads system_health deadlocks plus blocked_process_report from any XE session that captures it. @HistoryHours defaults to 24 and is capped at 168. @Level is summary or detailed. @Print = 1 writes a readable chain tree. Returns a No blocking detected summary row when nothing is blocked. Times are reported in seconds. Requires VIEW SERVER STATE.'),
    (17, N'dbo', N'AnalyzeJobs', N'Monitoring',
     N'Reports SQL Agent jobs and steps that ran over the past @Hours hours. Shows job name, step name, category, owner, duration in seconds, and success or failure, plus currently running jobs and a compact failure list. Report Server jobs are excluded unless requested.',
     N'@Hours int = 24, @JobName nvarchar(128) = NULL, @FailedOnly bit = 0, @IncludeSteps bit = 1, @IncludeMessages bit = 1, @Level varchar(10) = ''summary'', @IncludeReportServerJobs bit = 0',
     N'EXEC dbo.AnalyzeJobs;',
     N'@Hours defaults to 24 and must be 1 to 8760. @JobName is a LIKE filter; a value with no wildcard is wrapped in %. @FailedOnly = 1 keeps failed jobs, runs, and steps. @IncludeSteps defaults to 1. @IncludeMessages defaults to 1. @Level is summary or detailed. @IncludeReportServerJobs defaults to 0 and excludes SSRS jobs in category Report Server, plus GUID-named jobs whose step calls ReportServer AddEvent. Pass 1 to include them; report path and subscription description are resolved when a Report Server catalog is readable. Result sets are SUMMARY, JOB_RUNS, STEP_RUNS, RUNNING_NOW, and FAILURES. FAILURES is always returned. Times are reported in seconds. Needs permission to read msdb job history. VIEW SERVER STATE is needed to decode Agent job-step SPIDs.')
;

INSERT INTO @Usage
(
    ProcedureName, ExampleOrder, ExampleCall
)
VALUES
    (N'dbaHelp', 1, N'EXEC dbo.dbaHelp;'),
    (N'dbaHelp', 2, N'EXEC dbo.dbaHelp @ProcedureName = N''dbaHelp'';'),
    (N'dbaHelp', 3, N'EXEC dbo.dbaHelp @Search = N''help'';'),
    (N'AnalyzeQueryStore', 1, N'EXEC dbo.AnalyzeQueryStore @Database = N''YourDatabase'', @Days = 7, @Level = ''default'';'),
    (N'AnalyzeQueryStore', 2, N'EXEC dbo.AnalyzeQueryStore @Database = N''YourDatabase'', @Days = 7, @Level = ''detailed'', @TopN = 25;'),
    (N'FindInjectionPoints', 1, N'EXEC dbo.FindInjectionPoints;'),
    (N'FindInjectionPoints', 2, N'EXEC dbo.FindInjectionPoints @Database = N''YourDatabase'';'),
    (N'FindInjectionPoints', 3, N'EXEC dbo.FindInjectionPoints @Database = N''YourDatabase'', @SchemaName = N''dbo'', @ProcedureName = N''YourProcedure'';'),
    (N'FindInjectionPoints', 4, N'EXEC dbo.FindInjectionPoints @Database = N''YourDatabase'', @MinCriticality = N''High'';'),
    (N'FindInjectionPoints', 5, N'EXEC dbo.FindInjectionPoints @Database = N''YourDatabase'', @ShowProgress = 0;'),
    (N'FixInjectionPoints', 1, N'EXEC dbo.FixInjectionPoints @Database = N''YourDatabase'', @ProcedureName = N''YourProcedure'';'),
    (N'FixInjectionPoints', 2, N'EXEC dbo.FixInjectionPoints @Database = N''YourDatabase'', @ProcedureName = N''dbo.YourProcedure'';'),
    (N'FixInjectionPoints', 3, N'EXEC dbo.FixInjectionPoints @Database = N''YourDatabase'', @SchemaName = N''dbo'', @ProcedureName = N''YourProcedure'', @Execute = 0;'),
    (N'FixInjectionPoints', 4, N'EXEC dbo.FixInjectionPoints @Database = N''YourDatabase'', @ProcedureName = N''YourProcedure'', @Execute = 1;'),
    (N'FindAudits', 1, N'EXEC dbo.FindAudits;'),
    (N'FindAudits', 2, N'EXEC dbo.FindAudits @IncludeDisabled = 0;'),
    (N'FindAudits', 3, N'EXEC dbo.FindAudits @AuditPath = N''C:\Audits'';'),
    (N'ExamineAudits', 1, N'EXEC dbo.ExamineAudits @AuditFilePath = N''C:\Audits\*.sqlaudit'';'),
    (N'ExamineAudits', 2, N'EXEC dbo.ExamineAudits @AuditFilePath = N''C:\Audits'', @Days = 7;'),
    (N'ExamineAudits', 3, N'EXEC dbo.ExamineAudits @AuditFilePath = N''C:\Audits\LoginAudit.sqlaudit'', @Level = ''detailed'', @FailedOnly = 1, @TopN = 200;'),
    (N'ShowBlackBox', 1, N'EXEC dbo.ShowBlackBox;'),
    (N'ShowBlackBox', 2, N'EXEC dbo.ShowBlackBox @Level = ''detailed'', @Hours = 48, @TopN = 200;'),
    (N'ShowBlackBox', 3, N'EXEC dbo.ShowBlackBox @TraceId = 1, @EventCategory = N''Security Audit'', @LoginName = N''sa'';'),
    (N'ShowBlackBox', 4, N'EXEC dbo.ShowBlackBox @TraceFilePath = N''C:\Temp\blackbox.trc'', @Hours = NULL, @Level = ''detailed'';'),
    (N'FindSuspiciousActivity', 1, N'EXEC dbo.FindSuspiciousActivity;'),
    (N'FindSuspiciousActivity', 2, N'EXEC dbo.FindSuspiciousActivity @Hours = 48, @Level = ''detailed'';'),
    (N'FindSuspiciousActivity', 3, N'EXEC dbo.FindSuspiciousActivity @Hours = 24, @FailedLoginThreshold = 10, @LoginBurstThreshold = 500;'),
    (N'ProtectDatabaseDDL', 1, N'EXEC dbo.ProtectDatabaseDDL @Database = N''YourDatabase'';'),
    (N'ProtectDatabaseDDL', 2, N'EXEC dbo.ProtectDatabaseDDL @Database = N''YourDatabase'', @Action = ''STATUS'';'),
    (N'ProtectDatabaseDDL', 3, N'EXEC dbo.ProtectDatabaseDDL @Database = N''YourDatabase'', @Action = ''DISABLE'';'),
    (N'ProtectDatabaseDDL', 4, N'EXEC dbo.ProtectDatabaseDDL @Database = N''YourDatabase'', @PreviewOnly = 1;'),
    (N'DefineExtendedEvent', 1, N'EXEC dbo.DefineExtendedEvent;'),
    (N'DefineExtendedEvent', 2, N'EXEC dbo.DefineExtendedEvent @LoginName = N''SomeLogin'';'),
    (N'DefineExtendedEvent', 3, N'EXEC dbo.DefineExtendedEvent @LoginName = N''DOMAIN\SomeLogin'', @SessionName = N''WatchOneLogin'';'),
    (N'DefineExtendedEvent', 4, N'EXEC dbo.DefineExtendedEvent @Target = ''ring_buffer'';'),
    (N'ShowLoginActivity', 1, N'EXEC dbo.ShowLoginActivity @LoginName = N''SomeLogin'';'),
    (N'ShowLoginActivity', 2, N'EXEC dbo.ShowLoginActivity @LoginName = N''SomeLogin'', @Days = 7;'),
    (N'ShowLoginActivity', 3, N'EXEC dbo.ShowLoginActivity @LoginName = N''SomeLogin'', @StartDate = ''20261201'', @EndDate = ''20261228'';'),
    (N'ShowLoginActivity', 4, N'EXEC dbo.ShowLoginActivity @LoginName = N''DOMAIN\SomeLogin'', @Days = 30, @Level = ''detailed'', @TopN = 200;'),
    (N'ShowLoginActivity', 5, N'EXEC dbo.ShowLoginActivity @LoginName = N''SomeLogin'', @Days = 0, @IncludeOrphanedFiles = 1;'),
    (N'AnalyzeStatistics', 1, N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'';'),
    (N'AnalyzeStatistics', 2, N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'', @SchemaName = N''dbo'', @TableName = N''Orders'', @Level = ''detailed'';'),
    (N'AnalyzeStatistics', 3, N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'', @ProcedureName = N''dbo.SlowReport'', @Days = 7;'),
    (N'AnalyzeStatistics', 4, N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'', @QuerySource = ''plancache'';'),
    (N'AnalyzeStatistics', 5, N'EXEC dbo.AnalyzeStatistics @Database = N''YourDatabase'', @QueryId = 42, @Level = ''detailed'';'),
    (N'AnalyzeStatistics2012', 1, N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'';'),
    (N'AnalyzeStatistics2012', 2, N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'', @SchemaName = N''dbo'', @TableName = N''Orders'', @Level = ''detailed'';'),
    (N'AnalyzeStatistics2012', 3, N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'', @ProcedureName = N''dbo.SlowReport'', @Days = 7;'),
    (N'AnalyzeStatistics2012', 4, N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'', @QuerySource = ''plancache'';'),
    (N'AnalyzeStatistics2012', 5, N'EXEC dbo.AnalyzeStatistics2012 @Database = N''YourDatabase'', @QuerySource = ''none'';'),
    (N'Now', 1, N'EXEC dbo.Now;'),
    (N'Now', 2, N'EXEC dbo.Now @Database = N''YourDatabase'';'),
    (N'Now', 3, N'EXEC dbo.Now @IncludeSleeping = 1;'),
    (N'Now', 4, N'EXEC dbo.Now @Print = 1;'),
    (N'Now', 5, N'EXEC dbo.Now @WaitIfBlocked = 1, @WaitSeconds = 3;'),
    (N'AnalyzeQueryPlan', 1, N'EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml;'),
    (N'AnalyzeQueryPlan', 2, N'EXEC dbo.AnalyzeQueryPlan @SessionId = 57;'),
    (N'AnalyzeQueryPlan', 3, N'EXEC dbo.AnalyzeQueryPlan @PlanHandle = @PlanHandle;'),
    (N'AnalyzeQueryPlan', 4, N'EXEC dbo.AnalyzeQueryPlan @Database = N''YourDatabase'', @QueryId = 42;'),
    (N'AnalyzeQueryPlan', 5, N'EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml, @Level = ''detailed'', @TopN = 20;'),
    (N'AnalyzeBlocking', 1, N'EXEC dbo.AnalyzeBlocking;'),
    (N'AnalyzeBlocking', 2, N'EXEC dbo.AnalyzeBlocking @Database = N''YourDatabase'';'),
    (N'AnalyzeBlocking', 3, N'EXEC dbo.AnalyzeBlocking @MinWaitSeconds = 5, @IncludeLocks = 1;'),
    (N'AnalyzeBlocking', 4, N'EXEC dbo.AnalyzeBlocking @IncludePlans = 1, @Level = ''detailed'';'),
    (N'AnalyzeBlocking', 5, N'EXEC dbo.AnalyzeBlocking @IncludeHistory = 1, @HistoryHours = 24;'),
    (N'AnalyzeBlocking', 6, N'EXEC dbo.AnalyzeBlocking @Print = 1;'),
    (N'AnalyzeJobs', 1, N'EXEC dbo.AnalyzeJobs;'),
    (N'AnalyzeJobs', 2, N'EXEC dbo.AnalyzeJobs @Hours = 24;'),
    (N'AnalyzeJobs', 3, N'EXEC dbo.AnalyzeJobs @Hours = 1, @FailedOnly = 1;'),
    (N'AnalyzeJobs', 4, N'EXEC dbo.AnalyzeJobs @JobName = N''%Backup%'', @IncludeSteps = 0;'),
    (N'AnalyzeJobs', 5, N'EXEC dbo.AnalyzeJobs @Hours = 24, @Level = ''detailed'';'),
    (N'AnalyzeJobs', 6, N'EXEC dbo.AnalyzeJobs @IncludeReportServerJobs = 1;')
;

DECLARE @Matches TABLE
(
    SortOrder     int            NOT NULL PRIMARY KEY,
    SchemaName    sysname        NOT NULL,
    ProcedureName sysname        NOT NULL,
    Category      nvarchar(40)   NOT NULL,
    Description   nvarchar(400)  NOT NULL,
    Parameters    nvarchar(500)  NOT NULL,
    HowToCall     nvarchar(400)  NOT NULL,
    Notes         nvarchar(1000) NULL,
    Installed     nvarchar(3)    NOT NULL,
    CreateDate    datetime       NULL,
    ModifyDate    datetime       NULL
)

INSERT INTO @Matches
(
    SortOrder, SchemaName, ProcedureName, Category, Description, Parameters, HowToCall, Notes,
    Installed, CreateDate, ModifyDate
)
SELECT
    c.SortOrder,
    c.SchemaName,
    c.ProcedureName,
    c.Category,
    c.Description,
    c.Parameters,
    c.HowToCall,
    c.Notes,
    Installed  = CASE WHEN p.object_id IS NOT NULL THEN N'Yes' ELSE N'No' END,
    CreateDate = p.create_date,
    ModifyDate = p.modify_date
FROM @Catalog AS c
LEFT JOIN sys.schemas AS s
    ON s.name = c.SchemaName
LEFT JOIN sys.procedures AS p
    ON p.schema_id = s.schema_id
   AND p.name = c.ProcedureName
WHERE (@SchemaFilter IS NULL OR c.SchemaName = @SchemaFilter)
  AND (
        @NameFilter IS NULL
        OR (
            (CHARINDEX(N'%', @NameFilter) > 0 OR CHARINDEX(N'[', @NameFilter) > 0)
            AND c.ProcedureName LIKE @NameFilter
           )
        OR (
            CHARINDEX(N'%', @NameFilter) = 0
            AND CHARINDEX(N'[', @NameFilter) = 0
            AND c.ProcedureName = @NameFilter
           )
      )
  AND (
        @Search IS NULL
        OR c.ProcedureName LIKE @Search
        OR c.Category LIKE @Search
        OR c.Description LIKE @Search
      )

SELECT @MatchCount = COUNT(*) FROM @Matches

IF @MatchCount = 0
BEGIN
    SELECT
        Message = CASE
            WHEN @ProcedureName IS NOT NULL AND @Search IS NOT NULL
                THEN N'No 2027 procedure matched @ProcedureName and @Search. Run EXEC dbo.dbaHelp; to list the catalog.'
            WHEN @ProcedureName IS NOT NULL
                THEN N'No 2027 procedure matched @ProcedureName. Run EXEC dbo.dbaHelp; to list the catalog.'
            WHEN @Search IS NOT NULL
                THEN N'No 2027 procedure matched @Search. Run EXEC dbo.dbaHelp; to list the catalog.'
            ELSE N'The 2027 catalog is empty.'
        END
    RETURN
END

IF @ProcedureName IS NOT NULL AND @MatchCount = 1
BEGIN
    SELECT
        @DetailSchema = SchemaName,
        @DetailName   = ProcedureName,
        @HowToCall    = HowToCall
    FROM @Matches

    SET @DetailObjectId = OBJECT_ID(QUOTENAME(@DetailSchema) + N'.' + QUOTENAME(@DetailName), N'P')

    SELECT
        ProcedureName,
        SchemaName,
        Category,
        Description,
        Installed,
        Parameters,
        HowToCall,
        Notes,
        CreateDate,
        ModifyDate
    FROM @Matches

    IF EXISTS (SELECT 1 FROM @Usage WHERE ProcedureName = @DetailName)
        SELECT ExampleOrder, ExampleCall
        FROM @Usage
        WHERE ProcedureName = @DetailName
        ORDER BY ExampleOrder
    ELSE
        SELECT ExampleOrder = 1, ExampleCall = @HowToCall

    IF @DetailObjectId IS NULL
        SELECT Message = N'This procedure is registered in the 2027 catalog but is not installed in the current database. Deploy the procedure, then run dbaHelp again for live sys.parameters metadata.'
    ELSE
        SELECT
            ParameterOrder   = p.parameter_id,
            ParameterName    = p.name,
            DataType         = TYPE_NAME(p.user_type_id),
            MaxLength        = CASE
                                   WHEN TYPE_NAME(p.user_type_id) IN (N'nvarchar', N'nchar') AND p.max_length > 0
                                       THEN p.max_length / 2
                                   ELSE p.max_length
                               END,
            Precision        = p.precision,
            Scale            = p.scale,
            IsOutput         = p.is_output
        FROM sys.parameters AS p
        WHERE p.object_id = @DetailObjectId
        ORDER BY p.parameter_id

    RETURN
END

SELECT
    ProcedureName,
    Category,
    Description,
    Installed,
    Parameters,
    HowToCall
FROM @Matches
ORDER BY SortOrder, ProcedureName
GO

PRINT 'Procedure created successfully.'
GO
