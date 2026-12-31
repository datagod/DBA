/*
  AnalyzeJobs.sql
  2027
  Requires SQL Server 2019 (15.x) or later on the instance.
  Deploy to the tool database, then execute:
    EXEC dbo.AnalyzeJobs;
    EXEC dbo.AnalyzeJobs @Hours = 24;
    EXEC dbo.AnalyzeJobs @Hours = 1, @FailedOnly = 1;
    EXEC dbo.AnalyzeJobs @JobName = N'%Backup%', @IncludeSteps = 0;
    EXEC dbo.AnalyzeJobs @Hours = 24, @Level = 'detailed';
    EXEC dbo.AnalyzeJobs @IncludeReportServerJobs = 1;
  Shows SQL Agent jobs and steps that ran over the past @Hours hours.
  Job, step, category, and owner names are resolved from msdb; job_id is
  never the only identifier. Run duration is converted from the Agent
  HHMMSS integer to seconds, including durations of 100 hours or more.
  Result sets are SUMMARY, JOB_RUNS, STEP_RUNS (when @IncludeSteps = 1),
  RUNNING_NOW, and FAILURES. Times are reported in seconds.
  @IncludeReportServerJobs defaults to 0 and excludes SSRS Report Server
  jobs from every result set. Pass 1 to include them. When the flag is 0,
  Report Server jobs are skipped before any temp table is loaded.
*/
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
IF OBJECT_ID('dbo.AnalyzeJobs') IS NOT NULL
BEGIN
    PRINT 'Dropping: AnalyzeJobs'
    DROP PROCEDURE dbo.AnalyzeJobs
END
GO
PRINT 'Creating: AnalyzeJobs'
GO
CREATE PROCEDURE dbo.AnalyzeJobs
(
    @Hours                   int           = 24,
    @JobName                 nvarchar(128) = NULL,
    @FailedOnly              bit           = 0,
    @IncludeSteps            bit           = 1,
    @IncludeMessages         bit           = 1,
    @Level                   varchar(10)   = 'summary',
    @IncludeReportServerJobs bit           = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 31, 2026
-- Author:       William McEvoy
-- Description:  Reports SQL Agent jobs and steps that ran over the past @Hours hours, with job
--               name, step name, category, owner, duration in seconds, and success or failure.
--               Includes a per-job summary versus the prior 30-day average, currently running
--               jobs with the matching SPID, and a compact failure list. Requires SQL Server
--               2019+ and permission to read msdb job history. Does not start, stop, or change jobs.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Initial release. Converts run_date / run_time / run_duration without
--               msdb.dbo.agent_datetime, includes overlapping runs, decodes Agent job-step
--               SPIDs from program_name, and creates and runs at compatibility level 100.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Added @IncludeReportServerJobs (default 0) to exclude SSRS Report Server jobs
--               from every result set. Jobs are identified by category Report Server, or by a
--               GUID job name whose step command calls ReportServer AddEvent. When the
--               parameter is 1, those jobs are included and report path / subscription
--               description are resolved from a Report Server catalog when that lookup succeeds.
---------------------------------------------------------------------------------------------------
-- Version:      1.2
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       When @IncludeReportServerJobs is 0, Report Server jobs are excluded before any
--               temp table is loaded. Eligible job_ids are collected first, msdb history reads
--               stay sargable on run_date and job_id, the 30-day baseline is aggregated only
--               for those jobs, and Report Server catalog lookup runs only when the flag is 1.
--               Result sets and caller-facing behavior are otherwise unchanged.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED
DECLARE
    @MajorVersion                tinyint,
    @Version                     varchar(10),
    @LevelNorm                   varchar(10),
    @JobFilter                   nvarchar(128),
    @SnapshotTime                datetime,
    @StartedAt                   datetime,
    @WindowStart                 datetime,
    @BaselineStart               datetime,
    @HistoryFrom                 datetime,
    @HistoryFromDate             int,
    @BaselineFromDate            int,
    @WindowStartDate             int,
    @AgentSessionId              int,
    @ElapsedSeconds              decimal(12, 3),
    @CatchMessage                nvarchar(400),
    @ExcludedReportServerJobs    int,
    @RsDatabase                  sysname,
    @RsSql                       nvarchar(max)
SET @Version = '1.2'
SET @StartedAt = GETDATE()
SET @SnapshotTime = @StartedAt
SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('AnalyzeJobs requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
IF @Hours IS NULL
    SET @Hours = 24
IF @Hours < 1
BEGIN
    RAISERROR('@Hours must be an integer greater than or equal to 1.', 16, 1)
    RETURN
END
IF @Hours > 8760
BEGIN
    RAISERROR('@Hours cannot exceed 8760 (one year).', 16, 1)
    RETURN
END
IF @FailedOnly IS NULL
    SET @FailedOnly = 0
IF @IncludeSteps IS NULL
    SET @IncludeSteps = 1
IF @IncludeMessages IS NULL
    SET @IncludeMessages = 1
IF @IncludeReportServerJobs IS NULL
    SET @IncludeReportServerJobs = 0
SET @LevelNorm = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'summary'))))
IF @LevelNorm NOT IN ('summary', 'detailed')
BEGIN
    RAISERROR('@Level must be summary or detailed.', 16, 1)
    RETURN
END
IF @JobName IS NOT NULL
BEGIN
    SET @JobName = LTRIM(RTRIM(@JobName))
    IF @JobName = N''
        SET @JobName = NULL
END
SET @JobFilter = @JobName
IF @JobFilter IS NOT NULL
   AND CHARINDEX(N'%', @JobFilter) = 0
   AND CHARINDEX(N'[', @JobFilter) = 0
    SET @JobFilter = N'%' + @JobFilter + N'%'
IF OBJECT_ID(N'msdb.dbo.sysjobs', N'U') IS NULL
   OR OBJECT_ID(N'msdb.dbo.sysjobhistory', N'U') IS NULL
BEGIN
    RAISERROR('AnalyzeJobs requires msdb SQL Agent tables (sysjobs, sysjobhistory).', 16, 1)
    RETURN
END
SET @WindowStart = DATEADD(hour, -@Hours, @SnapshotTime)
SET @BaselineStart = DATEADD(day, -30, @WindowStart)
SET @HistoryFrom = DATEADD(day, -7, @BaselineStart)
SET @HistoryFromDate = CONVERT(int, CONVERT(char(8), @HistoryFrom, 112))
SET @BaselineFromDate = CONVERT(int, CONVERT(char(8), @BaselineStart, 112))
SET @WindowStartDate = CONVERT(int, CONVERT(char(8), @WindowStart, 112))
IF OBJECT_ID('tempdb..#EligibleJobs') IS NOT NULL DROP TABLE #EligibleJobs
IF OBJECT_ID('tempdb..#Jobs') IS NOT NULL DROP TABLE #Jobs
IF OBJECT_ID('tempdb..#History') IS NOT NULL DROP TABLE #History
IF OBJECT_ID('tempdb..#JobRuns') IS NOT NULL DROP TABLE #JobRuns
IF OBJECT_ID('tempdb..#StepRuns') IS NOT NULL DROP TABLE #StepRuns
IF OBJECT_ID('tempdb..#Baseline') IS NOT NULL DROP TABLE #Baseline
IF OBJECT_ID('tempdb..#NextRun') IS NOT NULL DROP TABLE #NextRun
IF OBJECT_ID('tempdb..#Running') IS NOT NULL DROP TABLE #Running
IF OBJECT_ID('tempdb..#AgentSpid') IS NOT NULL DROP TABLE #AgentSpid
IF OBJECT_ID('tempdb..#RsCatalog') IS NOT NULL DROP TABLE #RsCatalog
CREATE TABLE #EligibleJobs
(
    JobId uniqueidentifier NOT NULL PRIMARY KEY
)
CREATE TABLE #Jobs
(
    JobId                    uniqueidentifier NOT NULL PRIMARY KEY,
    JobName                  sysname          NOT NULL,
    Category                 sysname          NULL,
    OwnerName                nvarchar(128)    NULL,
    Enabled                  bit              NOT NULL,
    IsReportServerJob        bit              NOT NULL,
    IsGuidName               bit              NOT NULL,
    ReportName               nvarchar(425)    NULL,
    SubscriptionDescription  nvarchar(512)    NULL
)
CREATE TABLE #RsCatalog
(
    DatabaseName sysname NOT NULL PRIMARY KEY
)
CREATE TABLE #History
(
    InstanceId        int              NOT NULL PRIMARY KEY,
    JobId             uniqueidentifier NOT NULL,
    JobName           sysname          NOT NULL,
    Category          sysname          NULL,
    OwnerName         nvarchar(128)    NULL,
    StepId            int              NOT NULL,
    StepName          sysname          NULL,
    Subsystem         nvarchar(40)     NULL,
    DatabaseName      sysname          NULL,
    SqlMessageId      int              NULL,
    SqlSeverity       int              NULL,
    MessageText       nvarchar(4000)   NULL,
    RunStatus         int              NOT NULL,
    StatusText        varchar(20)      NOT NULL,
    StartTime         datetime         NULL,
    EndTime           datetime         NULL,
    DurationSeconds   int              NULL,
    RetriesAttempted  int              NULL,
    ServerName        nvarchar(128)    NULL,
    OnSuccessAction   tinyint          NULL,
    OnFailAction      tinyint          NULL,
    InWindow          bit              NOT NULL,
    OverlapsWindow    bit              NOT NULL
)
CREATE TABLE #JobRuns
(
    InstanceId        int              NOT NULL PRIMARY KEY,
    JobId             uniqueidentifier NOT NULL,
    JobName           sysname          NOT NULL,
    Category          sysname          NULL,
    OwnerName         nvarchar(128)    NULL,
    StepName          sysname          NULL,
    StartTime         datetime         NULL,
    EndTime           datetime         NULL,
    DurationSeconds   int              NULL,
    RunStatus         int              NOT NULL,
    StatusText        varchar(20)      NOT NULL,
    RetriesAttempted  int              NULL,
    ServerName        nvarchar(128)    NULL,
    MessageText       nvarchar(4000)   NULL,
    SqlMessageId      int              NULL,
    SqlSeverity       int              NULL,
    LongerThanUsual   bit              NOT NULL
)
CREATE TABLE #StepRuns
(
    InstanceId              int              NOT NULL PRIMARY KEY,
    JobRunInstanceId        int              NULL,
    JobId                   uniqueidentifier NOT NULL,
    JobName                 sysname          NOT NULL,
    Category                sysname          NULL,
    OwnerName               nvarchar(128)    NULL,
    StepId                  int              NOT NULL,
    StepName                sysname          NULL,
    Subsystem               nvarchar(40)     NULL,
    DatabaseName            sysname          NULL,
    StartTime               datetime         NULL,
    EndTime                 datetime         NULL,
    DurationSeconds         int              NULL,
    RunStatus               int              NOT NULL,
    StatusText              varchar(20)      NOT NULL,
    RetriesAttempted        int              NULL,
    SqlMessageId            int              NULL,
    SqlSeverity             int              NULL,
    MessageText             nvarchar(4000)   NULL,
    OnFailAction            tinyint          NULL,
    OnSuccessAction         tinyint          NULL,
    JobOutcomeStatus        int              NULL,
    FailedButJobSucceeded   bit              NOT NULL
)
CREATE TABLE #Baseline
(
    JobId                     uniqueidentifier NOT NULL PRIMARY KEY,
    AvgDurationSeconds30Day   decimal(12, 1)   NULL,
    BaselineRuns              int              NOT NULL
)
CREATE TABLE #NextRun
(
    JobId             uniqueidentifier NOT NULL PRIMARY KEY,
    NextScheduledRun  datetime         NULL
)
CREATE TABLE #Running
(
    JobId             uniqueidentifier NOT NULL PRIMARY KEY,
    JobName           sysname          NOT NULL,
    Category          sysname          NULL,
    OwnerName         nvarchar(128)    NULL,
    CurrentStepId     int              NULL,
    CurrentStepName   sysname          NULL,
    StartTime         datetime         NULL,
    ElapsedSeconds    int              NULL,
    LastExecutedStepId int             NULL
)
CREATE TABLE #AgentSpid
(
    SessionId           int              NOT NULL PRIMARY KEY,
    JobId               uniqueidentifier NULL,
    JobName             sysname          NULL,
    StepId              int              NULL,
    StepName            sysname          NULL,
    ProgramName         nvarchar(128)    NULL,
    LoginName           nvarchar(128)    NULL,
    HostName            nvarchar(128)    NULL,
    Status              nvarchar(30)     NULL,
    WaitType            nvarchar(60)     NULL,
    BlockingSessionId   smallint         NULL,
    DatabaseName        sysname          NULL,
    Command             nvarchar(32)     NULL
)
BEGIN TRY
    INSERT INTO #EligibleJobs (JobId)
    SELECT j.job_id
    FROM msdb.dbo.sysjobs AS j
    LEFT JOIN msdb.dbo.syscategories AS c
        ON c.category_id = j.category_id
    WHERE (@JobFilter IS NULL OR j.name LIKE @JobFilter)
      AND (
            @IncludeReportServerJobs = 1
            OR ISNULL(c.name, N'') <> N'Report Server'
          )
    IF @IncludeReportServerJobs = 0
        DELETE e
        FROM #EligibleJobs AS e
        INNER JOIN msdb.dbo.sysjobs AS j
            ON j.job_id = e.JobId
        WHERE LEN(j.name) = 36
          AND SUBSTRING(j.name, 9, 1) = N'-'
          AND SUBSTRING(j.name, 14, 1) = N'-'
          AND SUBSTRING(j.name, 19, 1) = N'-'
          AND SUBSTRING(j.name, 24, 1) = N'-'
          AND REPLACE(j.name, N'-', N'') NOT LIKE N'%[^0-9A-Fa-f]%'
          AND EXISTS
          (
              SELECT 1
              FROM msdb.dbo.sysjobsteps AS js
              WHERE js.job_id = j.job_id
                AND js.command LIKE N'%AddEvent%'
                AND (
                      js.command LIKE N'%ReportServer%'
                      OR js.database_name LIKE N'ReportServer%'
                    )
          )
    IF @IncludeReportServerJobs = 0
        SELECT @ExcludedReportServerJobs = COUNT(*)
        FROM msdb.dbo.sysjobs AS j
        LEFT JOIN msdb.dbo.syscategories AS c
            ON c.category_id = j.category_id
        WHERE (@JobFilter IS NULL OR j.name LIKE @JobFilter)
          AND (
                c.name = N'Report Server'
                OR (
                    ISNULL(c.name, N'') <> N'Report Server'
                    AND LEN(j.name) = 36
                    AND SUBSTRING(j.name, 9, 1) = N'-'
                    AND SUBSTRING(j.name, 14, 1) = N'-'
                    AND SUBSTRING(j.name, 19, 1) = N'-'
                    AND SUBSTRING(j.name, 24, 1) = N'-'
                    AND REPLACE(j.name, N'-', N'') NOT LIKE N'%[^0-9A-Fa-f]%'
                    AND EXISTS
                    (
                        SELECT 1
                        FROM msdb.dbo.sysjobsteps AS js
                        WHERE js.job_id = j.job_id
                          AND js.command LIKE N'%AddEvent%'
                          AND (
                                js.command LIKE N'%ReportServer%'
                                OR js.database_name LIKE N'ReportServer%'
                              )
                    )
                  )
              )
    INSERT INTO #Jobs (JobId, JobName, Category, OwnerName, Enabled, IsReportServerJob, IsGuidName, ReportName, SubscriptionDescription)
    SELECT
        j.job_id,
        j.name,
        c.name,
        SUSER_SNAME(j.owner_sid),
        j.enabled,
        0,
        CASE
            WHEN LEN(j.name) = 36
             AND SUBSTRING(j.name, 9, 1) = N'-'
             AND SUBSTRING(j.name, 14, 1) = N'-'
             AND SUBSTRING(j.name, 19, 1) = N'-'
             AND SUBSTRING(j.name, 24, 1) = N'-'
             AND REPLACE(j.name, N'-', N'') NOT LIKE N'%[^0-9A-Fa-f]%' THEN 1
            ELSE 0
        END,
        NULL,
        NULL
    FROM msdb.dbo.sysjobs AS j
    INNER JOIN #EligibleJobs AS e
        ON e.JobId = j.job_id
    LEFT JOIN msdb.dbo.syscategories AS c
        ON c.category_id = j.category_id
    IF @IncludeReportServerJobs = 1
        UPDATE j
        SET IsReportServerJob = 1
        FROM #Jobs AS j
        WHERE j.Category = N'Report Server'
           OR (
                j.IsGuidName = 1
                AND EXISTS
                (
                    SELECT 1
                    FROM msdb.dbo.sysjobsteps AS js
                    WHERE js.job_id = j.JobId
                      AND js.command LIKE N'%AddEvent%'
                      AND (
                            js.command LIKE N'%ReportServer%'
                            OR js.database_name LIKE N'ReportServer%'
                          )
                )
              )
    IF @IncludeReportServerJobs = 1
       AND EXISTS (SELECT 1 FROM #Jobs WHERE IsReportServerJob = 1 AND IsGuidName = 1)
    BEGIN
        INSERT INTO #RsCatalog (DatabaseName)
        SELECT d.name
        FROM sys.databases AS d
        WHERE d.state = 0
          AND d.database_id > 4
          AND HAS_DBACCESS(d.name) = 1
        SET @RsDatabase = NULL
        SELECT TOP (1) @RsDatabase = DatabaseName
        FROM #RsCatalog
        ORDER BY CASE WHEN DatabaseName = N'ReportServer' THEN 0 WHEN DatabaseName LIKE N'ReportServer%' THEN 1 ELSE 2 END, DatabaseName
        WHILE @RsDatabase IS NOT NULL
        BEGIN
            BEGIN TRY
                IF OBJECT_ID(QUOTENAME(@RsDatabase) + N'.[dbo].[ReportSchedule]', N'U') IS NOT NULL
                   AND OBJECT_ID(QUOTENAME(@RsDatabase) + N'.[dbo].[Subscriptions]', N'U') IS NOT NULL
                   AND OBJECT_ID(QUOTENAME(@RsDatabase) + N'.[dbo].[Catalog]', N'U') IS NOT NULL
                BEGIN
                    SET @RsSql = N'UPDATE j SET ReportName = ISNULL(NULLIF(c.Path, N''''), c.Name), SubscriptionDescription = s.Description FROM #Jobs AS j INNER JOIN ' + QUOTENAME(@RsDatabase) + N'.dbo.ReportSchedule AS rs ON j.IsGuidName = 1 AND rs.ScheduleID = CONVERT(uniqueidentifier, j.JobName) INNER JOIN ' + QUOTENAME(@RsDatabase) + N'.dbo.Catalog AS c ON c.ItemID = rs.ReportID LEFT JOIN ' + QUOTENAME(@RsDatabase) + N'.dbo.Subscriptions AS s ON s.SubscriptionID = rs.SubscriptionID WHERE j.IsReportServerJob = 1 AND j.ReportName IS NULL;'
                    EXEC sys.sp_executesql @RsSql
                    SET @RsSql = N'UPDATE j SET ReportName = ISNULL(NULLIF(c.Path, N''''), c.Name), SubscriptionDescription = s.Description FROM #Jobs AS j INNER JOIN ' + QUOTENAME(@RsDatabase) + N'.dbo.Subscriptions AS s ON j.IsGuidName = 1 AND s.SubscriptionID = CONVERT(uniqueidentifier, j.JobName) INNER JOIN ' + QUOTENAME(@RsDatabase) + N'.dbo.Catalog AS c ON c.ItemID = s.Report_OID WHERE j.IsReportServerJob = 1 AND j.ReportName IS NULL;'
                    EXEC sys.sp_executesql @RsSql
                END
            END TRY
            BEGIN CATCH
            END CATCH
            DELETE FROM #RsCatalog WHERE DatabaseName = @RsDatabase
            SET @RsDatabase = NULL
            SELECT TOP (1) @RsDatabase = DatabaseName
            FROM #RsCatalog
            ORDER BY CASE WHEN DatabaseName = N'ReportServer' THEN 0 WHEN DatabaseName LIKE N'ReportServer%' THEN 1 ELSE 2 END, DatabaseName
        END
    END
    SELECT @AgentSessionId = MAX(session_id)
    FROM msdb.dbo.syssessions
    INSERT INTO #NextRun (JobId, NextScheduledRun)
    SELECT
        js.job_id,
        MIN(
            CASE
                WHEN js.next_run_date IS NULL OR js.next_run_date = 0 THEN NULL
                ELSE DATEADD(second,
                    (js.next_run_time / 10000) * 3600
                    + ((js.next_run_time / 100) % 100) * 60
                    + (js.next_run_time % 100),
                    CONVERT(datetime, CONVERT(char(8), js.next_run_date), 112))
            END)
    FROM msdb.dbo.sysjobschedules AS js
    INNER JOIN #Jobs AS j
        ON j.JobId = js.job_id
    INNER JOIN msdb.dbo.sysschedules AS s
        ON s.schedule_id = js.schedule_id
    WHERE s.enabled = 1
    GROUP BY js.job_id
    INSERT INTO #NextRun (JobId, NextScheduledRun)
    SELECT
        a.job_id,
        MIN(a.next_scheduled_run_date)
    FROM msdb.dbo.sysjobactivity AS a
    INNER JOIN #Jobs AS j
        ON j.JobId = a.job_id
    WHERE a.session_id = @AgentSessionId
      AND a.next_scheduled_run_date IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM #NextRun AS n WHERE n.JobId = a.job_id)
    GROUP BY a.job_id
    UPDATE n
    SET NextScheduledRun = a.NextScheduledRun
    FROM #NextRun AS n
    INNER JOIN
    (
        SELECT job_id, NextScheduledRun = MIN(next_scheduled_run_date)
        FROM msdb.dbo.sysjobactivity
        WHERE session_id = @AgentSessionId
          AND next_scheduled_run_date IS NOT NULL
        GROUP BY job_id
    ) AS a
        ON a.job_id = n.JobId
    WHERE n.NextScheduledRun IS NULL
    INSERT INTO #History
    (
        InstanceId, JobId, JobName, Category, OwnerName, StepId, StepName, Subsystem, DatabaseName,
        SqlMessageId, SqlSeverity, MessageText, RunStatus, StatusText, StartTime, EndTime,
        DurationSeconds, RetriesAttempted, ServerName, OnSuccessAction, OnFailAction,
        InWindow, OverlapsWindow
    )
    SELECT
        h.instance_id,
        h.job_id,
        ISNULL(j.JobName, N'(unknown job)'),
        j.Category,
        j.OwnerName,
        h.step_id,
        CASE WHEN h.step_id = 0 THEN ISNULL(NULLIF(h.step_name, N''), N'(Job outcome)') ELSE ISNULL(NULLIF(h.step_name, N''), js.step_name) END,
        js.subsystem,
        js.database_name,
        h.sql_message_id,
        h.sql_severity,
        h.message,
        h.run_status,
        CASE h.run_status
            WHEN 0 THEN 'Failed'
            WHEN 1 THEN 'Succeeded'
            WHEN 2 THEN 'Retry'
            WHEN 3 THEN 'Canceled'
            WHEN 4 THEN 'In Progress'
            ELSE 'Unknown'
        END,
        CASE
            WHEN h.run_date IS NULL OR h.run_date = 0 THEN NULL
            ELSE DATEADD(second,
                (h.run_time / 10000) * 3600
                + ((h.run_time / 100) % 100) * 60
                + (h.run_time % 100),
                CONVERT(datetime, CONVERT(char(8), h.run_date), 112))
        END,
        CASE
            WHEN h.run_date IS NULL OR h.run_date = 0 THEN NULL
            ELSE DATEADD(second,
                ((h.run_duration / 10000) * 3600
                 + ((h.run_duration / 100) % 100) * 60
                 + (h.run_duration % 100))
                + (h.run_time / 10000) * 3600
                + ((h.run_time / 100) % 100) * 60
                + (h.run_time % 100),
                CONVERT(datetime, CONVERT(char(8), h.run_date), 112))
        END,
        CASE
            WHEN h.run_duration IS NULL THEN NULL
            ELSE (h.run_duration / 10000) * 3600
               + ((h.run_duration / 100) % 100) * 60
               + (h.run_duration % 100)
        END,
        h.retries_attempted,
        h.server,
        js.on_success_action,
        js.on_fail_action,
        0,
        0
    FROM msdb.dbo.sysjobhistory AS h
    INNER JOIN #EligibleJobs AS e
        ON e.JobId = h.job_id
    INNER JOIN #Jobs AS j
        ON j.JobId = h.job_id
    LEFT JOIN msdb.dbo.sysjobsteps AS js
        ON js.job_id = h.job_id
       AND js.step_id = h.step_id
    WHERE h.run_date >= @HistoryFromDate
    IF @JobFilter IS NULL
        INSERT INTO #History
        (
            InstanceId, JobId, JobName, Category, OwnerName, StepId, StepName, Subsystem, DatabaseName,
            SqlMessageId, SqlSeverity, MessageText, RunStatus, StatusText, StartTime, EndTime,
            DurationSeconds, RetriesAttempted, ServerName, OnSuccessAction, OnFailAction,
            InWindow, OverlapsWindow
        )
        SELECT
            h.instance_id,
            h.job_id,
            N'(unknown job)',
            NULL,
            NULL,
            h.step_id,
            CASE WHEN h.step_id = 0 THEN ISNULL(NULLIF(h.step_name, N''), N'(Job outcome)') ELSE ISNULL(NULLIF(h.step_name, N''), js.step_name) END,
            js.subsystem,
            js.database_name,
            h.sql_message_id,
            h.sql_severity,
            h.message,
            h.run_status,
            CASE h.run_status
                WHEN 0 THEN 'Failed'
                WHEN 1 THEN 'Succeeded'
                WHEN 2 THEN 'Retry'
                WHEN 3 THEN 'Canceled'
                WHEN 4 THEN 'In Progress'
                ELSE 'Unknown'
            END,
            CASE
                WHEN h.run_date IS NULL OR h.run_date = 0 THEN NULL
                ELSE DATEADD(second,
                    (h.run_time / 10000) * 3600
                    + ((h.run_time / 100) % 100) * 60
                    + (h.run_time % 100),
                    CONVERT(datetime, CONVERT(char(8), h.run_date), 112))
            END,
            CASE
                WHEN h.run_date IS NULL OR h.run_date = 0 THEN NULL
                ELSE DATEADD(second,
                    ((h.run_duration / 10000) * 3600
                     + ((h.run_duration / 100) % 100) * 60
                     + (h.run_duration % 100))
                    + (h.run_time / 10000) * 3600
                    + ((h.run_time / 100) % 100) * 60
                    + (h.run_time % 100),
                    CONVERT(datetime, CONVERT(char(8), h.run_date), 112))
            END,
            CASE
                WHEN h.run_duration IS NULL THEN NULL
                ELSE (h.run_duration / 10000) * 3600
                   + ((h.run_duration / 100) % 100) * 60
                   + (h.run_duration % 100)
            END,
            h.retries_attempted,
            h.server,
            js.on_success_action,
            js.on_fail_action,
            0,
            0
        FROM msdb.dbo.sysjobhistory AS h
        LEFT JOIN msdb.dbo.sysjobs AS sj
            ON sj.job_id = h.job_id
        LEFT JOIN msdb.dbo.sysjobsteps AS js
            ON js.job_id = h.job_id
           AND js.step_id = h.step_id
        WHERE h.run_date >= @HistoryFromDate
          AND sj.job_id IS NULL
    CREATE NONCLUSTERED INDEX IX_History_JobStepInstance ON #History (JobId, StepId, InstanceId) INCLUDE (StartTime, EndTime, OverlapsWindow, RunStatus, DurationSeconds, RetriesAttempted)
    UPDATE #History
    SET
        InWindow = CASE WHEN StartTime >= @WindowStart AND StartTime <= @SnapshotTime THEN 1 ELSE 0 END,
        OverlapsWindow = CASE
            WHEN StartTime IS NULL THEN 0
            WHEN StartTime <= @SnapshotTime
             AND ISNULL(EndTime, @SnapshotTime) >= @WindowStart THEN 1
            ELSE 0
        END
    UPDATE outcome
    SET RetriesAttempted = retry.RetryCount
    FROM #History AS outcome
    CROSS APPLY
    (
        SELECT RetryCount = MAX(v.RetryValue)
        FROM
        (
            SELECT RetryValue = ISNULL(outcome.RetriesAttempted, 0)
            UNION ALL
            SELECT MAX(ISNULL(s.RetriesAttempted, 0))
            FROM #History AS s
            WHERE s.JobId = outcome.JobId
              AND s.StepId > 0
              AND s.InstanceId < outcome.InstanceId
              AND s.InstanceId > ISNULL((
                    SELECT MAX(prev.InstanceId)
                    FROM #History AS prev
                    WHERE prev.JobId = outcome.JobId
                      AND prev.StepId = 0
                      AND prev.InstanceId < outcome.InstanceId
                  ), 0)
            UNION ALL
            SELECT COUNT(*)
            FROM #History AS s
            WHERE s.JobId = outcome.JobId
              AND s.StepId > 0
              AND s.RunStatus = 2
              AND s.InstanceId < outcome.InstanceId
              AND s.InstanceId > ISNULL((
                    SELECT MAX(prev.InstanceId)
                    FROM #History AS prev
                    WHERE prev.JobId = outcome.JobId
                      AND prev.StepId = 0
                      AND prev.InstanceId < outcome.InstanceId
                  ), 0)
        ) AS v
    ) AS retry
    WHERE outcome.StepId = 0
      AND outcome.OverlapsWindow = 1
    INSERT INTO #Baseline (JobId, AvgDurationSeconds30Day, BaselineRuns)
    SELECT
        h.job_id,
        CAST(AVG(CAST(
            (h.run_duration / 10000) * 3600
            + ((h.run_duration / 100) % 100) * 60
            + (h.run_duration % 100) AS decimal(12, 1))) AS decimal(12, 1)),
        COUNT(*)
    FROM msdb.dbo.sysjobhistory AS h
    INNER JOIN #EligibleJobs AS e
        ON e.JobId = h.job_id
    WHERE h.step_id = 0
      AND h.run_date >= @BaselineFromDate
      AND h.run_date <= @WindowStartDate
      AND h.run_duration IS NOT NULL
      AND h.run_status IN (0, 1, 3)
      AND h.run_date IS NOT NULL
      AND h.run_date <> 0
      AND DATEADD(second,
            (h.run_time / 10000) * 3600
            + ((h.run_time / 100) % 100) * 60
            + (h.run_time % 100),
            CONVERT(datetime, CONVERT(char(8), h.run_date), 112)) >= @BaselineStart
      AND DATEADD(second,
            (h.run_time / 10000) * 3600
            + ((h.run_time / 100) % 100) * 60
            + (h.run_time % 100),
            CONVERT(datetime, CONVERT(char(8), h.run_date), 112)) < @WindowStart
    GROUP BY h.job_id
    INSERT INTO #JobRuns
    (
        InstanceId, JobId, JobName, Category, OwnerName, StepName, StartTime, EndTime,
        DurationSeconds, RunStatus, StatusText, RetriesAttempted, ServerName, MessageText,
        SqlMessageId, SqlSeverity, LongerThanUsual
    )
    SELECT
        h.InstanceId,
        h.JobId,
        h.JobName,
        h.Category,
        h.OwnerName,
        h.StepName,
        h.StartTime,
        h.EndTime,
        h.DurationSeconds,
        h.RunStatus,
        h.StatusText,
        h.RetriesAttempted,
        h.ServerName,
        h.MessageText,
        h.SqlMessageId,
        h.SqlSeverity,
        CASE
            WHEN h.DurationSeconds IS NOT NULL
             AND b.AvgDurationSeconds30Day IS NOT NULL
             AND b.AvgDurationSeconds30Day > 0
             AND h.DurationSeconds >= (2 * b.AvgDurationSeconds30Day) THEN 1
            ELSE 0
        END
    FROM #History AS h
    LEFT JOIN #Baseline AS b
        ON b.JobId = h.JobId
    WHERE h.StepId = 0
      AND h.OverlapsWindow = 1
      AND (@FailedOnly = 0 OR h.RunStatus = 0)
    INSERT INTO #StepRuns
    (
        InstanceId, JobRunInstanceId, JobId, JobName, Category, OwnerName, StepId, StepName,
        Subsystem, DatabaseName, StartTime, EndTime, DurationSeconds, RunStatus, StatusText,
        RetriesAttempted, SqlMessageId, SqlSeverity, MessageText, OnFailAction, OnSuccessAction,
        JobOutcomeStatus, FailedButJobSucceeded
    )
    SELECT
        s.InstanceId,
        outcome.InstanceId,
        s.JobId,
        s.JobName,
        s.Category,
        s.OwnerName,
        s.StepId,
        s.StepName,
        s.Subsystem,
        s.DatabaseName,
        s.StartTime,
        s.EndTime,
        s.DurationSeconds,
        s.RunStatus,
        s.StatusText,
        s.RetriesAttempted,
        s.SqlMessageId,
        s.SqlSeverity,
        s.MessageText,
        s.OnFailAction,
        s.OnSuccessAction,
        outcome.RunStatus,
        CASE
            WHEN s.RunStatus = 0
             AND outcome.RunStatus = 1
             AND ISNULL(s.OnFailAction, 0) IN (1, 3) THEN 1
            ELSE 0
        END
    FROM #History AS s
    OUTER APPLY
    (
        SELECT TOP (1)
            jr.InstanceId,
            jr.RunStatus
        FROM #History AS jr
        WHERE jr.JobId = s.JobId
          AND jr.StepId = 0
          AND jr.InstanceId > s.InstanceId
        ORDER BY jr.InstanceId
    ) AS outcome
    WHERE s.StepId > 0
      AND (
            s.OverlapsWindow = 1
            OR EXISTS (
                SELECT 1
                FROM #JobRuns AS r
                WHERE r.InstanceId = outcome.InstanceId
            )
          )
      AND (@FailedOnly = 0 OR s.RunStatus = 0)
    INSERT INTO #Running
    (
        JobId, JobName, Category, OwnerName, CurrentStepId, CurrentStepName,
        StartTime, ElapsedSeconds, LastExecutedStepId
    )
    SELECT
        j.JobId,
        j.JobName,
        j.Category,
        j.OwnerName,
        ISNULL(a.last_executed_step_id, 0) + 1,
        ISNULL(cur.step_name, N'(starting)'),
        a.start_execution_date,
        CASE
            WHEN a.start_execution_date IS NULL THEN NULL
            ELSE DATEDIFF(second, a.start_execution_date, @SnapshotTime)
        END,
        a.last_executed_step_id
    FROM msdb.dbo.sysjobactivity AS a
    INNER JOIN #Jobs AS j
        ON j.JobId = a.job_id
    LEFT JOIN msdb.dbo.sysjobsteps AS cur
        ON cur.job_id = a.job_id
       AND cur.step_id = ISNULL(a.last_executed_step_id, 0) + 1
    WHERE a.session_id = @AgentSessionId
      AND a.start_execution_date IS NOT NULL
      AND a.stop_execution_date IS NULL
      AND (@IncludeReportServerJobs = 1 OR j.IsReportServerJob = 0)
      AND NOT EXISTS
      (
          SELECT 1
          FROM msdb.dbo.sysjobactivity AS newer
          WHERE newer.job_id = a.job_id
            AND newer.session_id = a.session_id
            AND newer.start_execution_date > a.start_execution_date
      )
END TRY
BEGIN CATCH
    SET @CatchMessage = ERROR_MESSAGE()
    RAISERROR('AnalyzeJobs could not read msdb job history: %s', 16, 1, @CatchMessage)
    RETURN
END CATCH
BEGIN TRY
    INSERT INTO #AgentSpid
    (
        SessionId, JobId, JobName, StepId, StepName, ProgramName, LoginName, HostName,
        Status, WaitType, BlockingSessionId, DatabaseName, Command
    )
    SELECT
        s.session_id,
        CASE
            WHEN parsed.HexText IS NOT NULL THEN CONVERT(uniqueidentifier, CONVERT(binary(16), parsed.HexText, 1))
            ELSE NULL
        END,
        j.name,
        parsed.StepId,
        js.step_name,
        s.program_name,
        s.login_name,
        s.host_name,
        COALESCE(r.status, s.status),
        r.wait_type,
        CASE WHEN r.blocking_session_id IS NULL OR r.blocking_session_id = 0 THEN NULL ELSE r.blocking_session_id END,
        DB_NAME(COALESCE(r.database_id, s.database_id)),
        r.command
    FROM sys.dm_exec_sessions AS s
    LEFT JOIN sys.dm_exec_requests AS r
        ON r.session_id = s.session_id
    CROSS APPLY
    (
        SELECT
            HexStart = CHARINDEX('0x', s.program_name),
            StepMark = CHARINDEX(': Step ', s.program_name)
    ) AS loc
    CROSS APPLY
    (
        SELECT
            HexText = CASE
                WHEN s.program_name LIKE N'SQLAgent - TSQL JobStep%'
                 AND loc.HexStart > 0
                 AND LEN(SUBSTRING(s.program_name, loc.HexStart, 34)) = 34
                 AND SUBSTRING(s.program_name, loc.HexStart + 2, 32) NOT LIKE '%[^0-9A-Fa-f]%'
                    THEN SUBSTRING(s.program_name, loc.HexStart, 34)
                ELSE NULL
            END,
            StepId = CASE
                WHEN loc.StepMark > 0
                 AND SUBSTRING(s.program_name, loc.StepMark + 7, 10) NOT LIKE '%[^0-9)]%'
                    THEN CONVERT(int, LEFT(SUBSTRING(s.program_name, loc.StepMark + 7, 10), NULLIF(CHARINDEX(')', SUBSTRING(s.program_name, loc.StepMark + 7, 10) + ')'), 0) - 1))
                ELSE NULL
            END
    ) AS parsed
    LEFT JOIN msdb.dbo.sysjobs AS j
        ON parsed.HexText IS NOT NULL
       AND j.job_id = CONVERT(uniqueidentifier, CONVERT(binary(16), parsed.HexText, 1))
    LEFT JOIN msdb.dbo.sysjobsteps AS js
        ON js.job_id = j.job_id
       AND js.step_id = parsed.StepId
    WHERE s.program_name LIKE N'SQLAgent - TSQL JobStep%'
      AND (@JobFilter IS NULL OR j.name LIKE @JobFilter)
      AND (
            j.job_id IS NULL
            OR EXISTS (SELECT 1 FROM #EligibleJobs AS e WHERE e.JobId = j.job_id)
          )
END TRY
BEGIN CATCH
    SET @CatchMessage = ERROR_MESSAGE()
END CATCH
UPDATE r
SET
    CurrentStepId = sp.StepId,
    CurrentStepName = ISNULL(sp.StepName, r.CurrentStepName)
FROM #Running AS r
INNER JOIN #AgentSpid AS sp
    ON sp.JobId = r.JobId
WHERE sp.StepId IS NOT NULL
SET @ElapsedSeconds = CAST(DATEDIFF(millisecond, @StartedAt, GETDATE()) / 1000.0 AS decimal(12, 3))
IF @IncludeReportServerJobs = 0 AND ISNULL(@ExcludedReportServerJobs, 0) > 0
    PRINT 'AnalyzeJobs excluded ' + CONVERT(varchar(12), @ExcludedReportServerJobs) + ' Report Server job(s). Pass @IncludeReportServerJobs = 1 to include them.'
IF @LevelNorm = 'summary'
BEGIN
    SELECT
        ReportSection              = CONVERT(varchar(40), 'SUMMARY'),
        JobName                    = x.JobName,
        ReportName                 = x.ReportName,
        SubscriptionDescription    = x.SubscriptionDescription,
        Category                   = x.Category,
        OwnerName                  = x.OwnerName,
        Enabled                    = x.Enabled,
        Runs                       = x.Runs,
        Succeeded                  = x.Succeeded,
        Failed                     = x.Failed,
        Retried                    = x.Retried,
        Canceled                   = x.Canceled,
        LastOutcome                = x.LastOutcome,
        LastStart                  = x.LastStart,
        AvgDurationSeconds         = x.AvgDurationSeconds,
        MaxDurationSeconds         = x.MaxDurationSeconds,
        MinDurationSeconds         = x.MinDurationSeconds,
        AvgDurationSeconds30Day    = x.AvgDurationSeconds30Day,
        NextScheduledRun           = x.NextScheduledRun,
        SnapshotTime               = CONVERT(char(19), @SnapshotTime, 120),
        WindowStart                = CONVERT(char(19), @WindowStart, 120),
        ProcedureSeconds           = @ElapsedSeconds
    FROM
    (
        SELECT
            j.JobName,
            ReportName = MAX(j.ReportName),
            SubscriptionDescription = MAX(j.SubscriptionDescription),
            j.Category,
            j.OwnerName,
            j.Enabled,
            Runs = COUNT(*),
            Succeeded = SUM(CASE WHEN h.RunStatus = 1 THEN 1 ELSE 0 END),
            Failed = SUM(CASE WHEN h.RunStatus = 0 THEN 1 ELSE 0 END),
            Retried = SUM(CASE WHEN ISNULL(h.RetriesAttempted, 0) > 0 THEN 1 ELSE 0 END),
            Canceled = SUM(CASE WHEN h.RunStatus = 3 THEN 1 ELSE 0 END),
            LastOutcome = MAX(CASE WHEN h.InstanceId = lastRun.InstanceId THEN h.StatusText END),
            LastStart = MAX(h.StartTime),
            AvgDurationSeconds = CAST(AVG(CAST(h.DurationSeconds AS decimal(12, 1))) AS decimal(12, 1)),
            MaxDurationSeconds = MAX(h.DurationSeconds),
            MinDurationSeconds = MIN(h.DurationSeconds),
            AvgDurationSeconds30Day = MAX(b.AvgDurationSeconds30Day),
            NextScheduledRun = MAX(n.NextScheduledRun)
        FROM #History AS h
        INNER JOIN #Jobs AS j
            ON j.JobId = h.JobId
        LEFT JOIN #Baseline AS b
            ON b.JobId = h.JobId
        LEFT JOIN #NextRun AS n
            ON n.JobId = h.JobId
        OUTER APPLY
        (
            SELECT TOP (1) h2.InstanceId
            FROM #History AS h2
            WHERE h2.JobId = h.JobId
              AND h2.StepId = 0
              AND h2.OverlapsWindow = 1
            ORDER BY h2.StartTime DESC, h2.InstanceId DESC
        ) AS lastRun
        WHERE h.StepId = 0
          AND h.OverlapsWindow = 1
          AND (@IncludeReportServerJobs = 1 OR j.IsReportServerJob = 0)
        GROUP BY j.JobName, j.Category, j.OwnerName, j.Enabled
    ) AS x
    WHERE @FailedOnly = 0
       OR x.Failed > 0
    ORDER BY x.JobName
    SELECT
        ReportSection        = CONVERT(varchar(40), 'JOB_RUNS'),
        JobName              = r.JobName,
        ReportName           = jn.ReportName,
        SubscriptionDescription = jn.SubscriptionDescription,
        Category             = r.Category,
        OwnerName            = r.OwnerName,
        StepName             = r.StepName,
        StartTime            = r.StartTime,
        EndTime              = r.EndTime,
        DurationSeconds      = r.DurationSeconds,
        Status               = r.StatusText,
        Retries              = r.RetriesAttempted,
        ServerName           = r.ServerName,
        Message              = CASE WHEN @IncludeMessages = 1 THEN r.MessageText ELSE NULL END,
        LongerThanUsual      = r.LongerThanUsual
    FROM #JobRuns AS r
    LEFT JOIN #Jobs AS jn
        ON jn.JobId = r.JobId
    WHERE @IncludeReportServerJobs = 1
       OR ISNULL(jn.IsReportServerJob, 0) = 0
    ORDER BY r.StartTime DESC, r.JobName, r.InstanceId DESC
END
ELSE
BEGIN
    SELECT
        ReportSection              = CONVERT(varchar(40), 'SUMMARY'),
        JobName                    = x.JobName,
        ReportName                 = x.ReportName,
        SubscriptionDescription    = x.SubscriptionDescription,
        Category                   = x.Category,
        OwnerName                  = x.OwnerName,
        Enabled                    = x.Enabled,
        Runs                       = x.Runs,
        Succeeded                  = x.Succeeded,
        Failed                     = x.Failed,
        Retried                    = x.Retried,
        Canceled                   = x.Canceled,
        LastOutcome                = x.LastOutcome,
        LastStart                  = x.LastStart,
        LastDurationSeconds        = x.LastDurationSeconds,
        AvgDurationSeconds         = x.AvgDurationSeconds,
        MaxDurationSeconds         = x.MaxDurationSeconds,
        MinDurationSeconds         = x.MinDurationSeconds,
        AvgDurationSeconds30Day    = x.AvgDurationSeconds30Day,
        NextScheduledRun           = x.NextScheduledRun,
        JobId                      = x.JobId,
        SnapshotTime               = CONVERT(char(19), @SnapshotTime, 120),
        WindowStart                = CONVERT(char(19), @WindowStart, 120),
        Hours                      = @Hours,
        ProcedureSeconds           = @ElapsedSeconds
    FROM
    (
        SELECT
            j.JobId,
            j.JobName,
            ReportName = MAX(j.ReportName),
            SubscriptionDescription = MAX(j.SubscriptionDescription),
            j.Category,
            j.OwnerName,
            j.Enabled,
            Runs = COUNT(*),
            Succeeded = SUM(CASE WHEN h.RunStatus = 1 THEN 1 ELSE 0 END),
            Failed = SUM(CASE WHEN h.RunStatus = 0 THEN 1 ELSE 0 END),
            Retried = SUM(CASE WHEN ISNULL(h.RetriesAttempted, 0) > 0 THEN 1 ELSE 0 END),
            Canceled = SUM(CASE WHEN h.RunStatus = 3 THEN 1 ELSE 0 END),
            LastOutcome = MAX(CASE WHEN h.InstanceId = lastRun.InstanceId THEN h.StatusText END),
            LastStart = MAX(h.StartTime),
            LastDurationSeconds = MAX(CASE WHEN h.InstanceId = lastRun.InstanceId THEN h.DurationSeconds END),
            AvgDurationSeconds = CAST(AVG(CAST(h.DurationSeconds AS decimal(12, 1))) AS decimal(12, 1)),
            MaxDurationSeconds = MAX(h.DurationSeconds),
            MinDurationSeconds = MIN(h.DurationSeconds),
            AvgDurationSeconds30Day = MAX(b.AvgDurationSeconds30Day),
            NextScheduledRun = MAX(n.NextScheduledRun)
        FROM #History AS h
        INNER JOIN #Jobs AS j
            ON j.JobId = h.JobId
        LEFT JOIN #Baseline AS b
            ON b.JobId = h.JobId
        LEFT JOIN #NextRun AS n
            ON n.JobId = h.JobId
        OUTER APPLY
        (
            SELECT TOP (1) h2.InstanceId
            FROM #History AS h2
            WHERE h2.JobId = h.JobId
              AND h2.StepId = 0
              AND h2.OverlapsWindow = 1
            ORDER BY h2.StartTime DESC, h2.InstanceId DESC
        ) AS lastRun
        WHERE h.StepId = 0
          AND h.OverlapsWindow = 1
          AND (@IncludeReportServerJobs = 1 OR j.IsReportServerJob = 0)
        GROUP BY j.JobId, j.JobName, j.Category, j.OwnerName, j.Enabled
    ) AS x
    WHERE @FailedOnly = 0
       OR x.Failed > 0
    ORDER BY x.JobName
    SELECT
        ReportSection        = CONVERT(varchar(40), 'JOB_RUNS'),
        JobName              = r.JobName,
        ReportName           = jn.ReportName,
        SubscriptionDescription = jn.SubscriptionDescription,
        Category             = r.Category,
        OwnerName            = r.OwnerName,
        StepName             = r.StepName,
        StartTime            = r.StartTime,
        EndTime              = r.EndTime,
        DurationSeconds      = r.DurationSeconds,
        Status               = r.StatusText,
        Retries              = r.RetriesAttempted,
        ServerName           = r.ServerName,
        Message              = CASE WHEN @IncludeMessages = 1 THEN r.MessageText ELSE NULL END,
        LongerThanUsual      = r.LongerThanUsual,
        SqlMessageId         = r.SqlMessageId,
        SqlSeverity          = r.SqlSeverity,
        InstanceId           = r.InstanceId,
        JobId                = r.JobId
    FROM #JobRuns AS r
    LEFT JOIN #Jobs AS jn
        ON jn.JobId = r.JobId
    WHERE @IncludeReportServerJobs = 1
       OR ISNULL(jn.IsReportServerJob, 0) = 0
    ORDER BY r.StartTime DESC, r.JobName, r.InstanceId DESC
END
IF @IncludeSteps = 1
BEGIN
    IF @LevelNorm = 'summary'
        SELECT
            ReportSection            = CONVERT(varchar(40), 'STEP_RUNS'),
            JobName                  = s.JobName,
            ReportName               = jn.ReportName,
            SubscriptionDescription  = jn.SubscriptionDescription,
            Category                 = s.Category,
            OwnerName                = s.OwnerName,
            StepId                   = s.StepId,
            StepName                 = s.StepName,
            Subsystem                = s.Subsystem,
            DatabaseName             = s.DatabaseName,
            StartTime                = s.StartTime,
            EndTime                  = s.EndTime,
            DurationSeconds          = s.DurationSeconds,
            Status                   = s.StatusText,
            RetriesAttempted         = s.RetriesAttempted,
            SqlMessageId             = s.SqlMessageId,
            SqlSeverity              = s.SqlSeverity,
            Message                  = CASE WHEN @IncludeMessages = 1 THEN s.MessageText ELSE NULL END,
            FailedButJobSucceeded    = s.FailedButJobSucceeded
        FROM #StepRuns AS s
        LEFT JOIN #Jobs AS jn
            ON jn.JobId = s.JobId
        WHERE @IncludeReportServerJobs = 1
           OR ISNULL(jn.IsReportServerJob, 0) = 0
        ORDER BY s.StartTime DESC, s.JobName, s.StepId, s.InstanceId DESC
    ELSE
        SELECT
            ReportSection            = CONVERT(varchar(40), 'STEP_RUNS'),
            JobName                  = s.JobName,
            ReportName               = jn.ReportName,
            SubscriptionDescription  = jn.SubscriptionDescription,
            Category                 = s.Category,
            OwnerName                = s.OwnerName,
            StepId                   = s.StepId,
            StepName                 = s.StepName,
            Subsystem                = s.Subsystem,
            DatabaseName             = s.DatabaseName,
            StartTime                = s.StartTime,
            EndTime                  = s.EndTime,
            DurationSeconds          = s.DurationSeconds,
            Status                   = s.StatusText,
            RetriesAttempted         = s.RetriesAttempted,
            SqlMessageId             = s.SqlMessageId,
            SqlSeverity              = s.SqlSeverity,
            Message                  = CASE WHEN @IncludeMessages = 1 THEN s.MessageText ELSE NULL END,
            FailedButJobSucceeded    = s.FailedButJobSucceeded,
            OnFailAction             = CASE s.OnFailAction
                                           WHEN 1 THEN 'Quit with success'
                                           WHEN 2 THEN 'Quit with failure'
                                           WHEN 3 THEN 'Go to next step'
                                           WHEN 4 THEN 'Go to step'
                                           ELSE CONVERT(varchar(12), s.OnFailAction)
                                       END,
            OnSuccessAction          = CASE s.OnSuccessAction
                                           WHEN 1 THEN 'Quit with success'
                                           WHEN 2 THEN 'Quit with failure'
                                           WHEN 3 THEN 'Go to next step'
                                           WHEN 4 THEN 'Go to step'
                                           ELSE CONVERT(varchar(12), s.OnSuccessAction)
                                       END,
            JobOutcomeStatus         = CASE s.JobOutcomeStatus
                                           WHEN 0 THEN 'Failed'
                                           WHEN 1 THEN 'Succeeded'
                                           WHEN 2 THEN 'Retry'
                                           WHEN 3 THEN 'Canceled'
                                           WHEN 4 THEN 'In Progress'
                                           ELSE NULL
                                       END,
            InstanceId               = s.InstanceId,
            JobRunInstanceId         = s.JobRunInstanceId,
            JobId                    = s.JobId
        FROM #StepRuns AS s
        LEFT JOIN #Jobs AS jn
            ON jn.JobId = s.JobId
        WHERE @IncludeReportServerJobs = 1
           OR ISNULL(jn.IsReportServerJob, 0) = 0
        ORDER BY s.StartTime DESC, s.JobName, s.StepId, s.InstanceId DESC
END
IF @LevelNorm = 'summary'
    SELECT
        ReportSection        = CONVERT(varchar(40), 'RUNNING_NOW'),
        JobName              = r.JobName,
        ReportName           = jn.ReportName,
        SubscriptionDescription = jn.SubscriptionDescription,
        Category             = r.Category,
        OwnerName            = r.OwnerName,
        CurrentStepId        = COALESCE(sp.StepId, r.CurrentStepId),
        CurrentStepName      = COALESCE(sp.StepName, r.CurrentStepName),
        StartTime            = r.StartTime,
        ElapsedSeconds       = r.ElapsedSeconds,
        SessionId            = sp.SessionId,
        SessionStatus        = sp.Status,
        WaitType             = sp.WaitType,
        BlockingSessionId    = sp.BlockingSessionId
    FROM #Running AS r
    LEFT JOIN #AgentSpid AS sp
        ON sp.JobId = r.JobId
    LEFT JOIN #Jobs AS jn
        ON jn.JobId = r.JobId
    ORDER BY r.StartTime, r.JobName, sp.SessionId
ELSE
    SELECT
        ReportSection        = CONVERT(varchar(40), 'RUNNING_NOW'),
        JobName              = COALESCE(r.JobName, sp.JobName),
        ReportName           = jn.ReportName,
        SubscriptionDescription = jn.SubscriptionDescription,
        Category             = r.Category,
        OwnerName            = r.OwnerName,
        CurrentStepId        = COALESCE(sp.StepId, r.CurrentStepId),
        CurrentStepName      = COALESCE(sp.StepName, r.CurrentStepName),
        StartTime            = r.StartTime,
        ElapsedSeconds       = r.ElapsedSeconds,
        SessionId            = sp.SessionId,
        SessionStatus        = sp.Status,
        WaitType             = sp.WaitType,
        BlockingSessionId    = sp.BlockingSessionId,
        ProgramName          = sp.ProgramName,
        LoginName            = sp.LoginName,
        HostName             = sp.HostName,
        DatabaseName         = sp.DatabaseName,
        Command              = sp.Command,
        JobId                = COALESCE(r.JobId, sp.JobId)
    FROM #Running AS r
    FULL JOIN #AgentSpid AS sp
        ON sp.JobId = r.JobId
    LEFT JOIN #Jobs AS jn
        ON jn.JobId = COALESCE(r.JobId, sp.JobId)
    WHERE (COALESCE(r.JobName, sp.JobName) IS NOT NULL
       OR sp.SessionId IS NOT NULL)
      AND (
            @IncludeReportServerJobs = 1
            OR ISNULL(jn.IsReportServerJob, 0) = 0
          )
    ORDER BY r.StartTime, COALESCE(r.JobName, sp.JobName), sp.SessionId
SELECT
    ReportSection        = CONVERT(varchar(40), 'FAILURES'),
    FailureTime          = f.StartTime,
    JobName              = f.JobName,
    ReportName           = f.ReportName,
    SubscriptionDescription = f.SubscriptionDescription,
    Category             = f.Category,
    OwnerName            = f.OwnerName,
    StepId               = f.StepId,
    StepName             = f.StepName,
    Status               = f.StatusText,
    DurationSeconds      = f.DurationSeconds,
    Message              = CASE WHEN @IncludeMessages = 1 THEN f.MessageText ELSE NULL END
FROM
(
    SELECT
        h.StartTime,
        h.JobName,
        ReportName = jn.ReportName,
        SubscriptionDescription = jn.SubscriptionDescription,
        h.Category,
        h.OwnerName,
        h.StepId,
        h.StepName,
        h.StatusText,
        h.DurationSeconds,
        h.MessageText,
        h.InstanceId
    FROM #History AS h
    LEFT JOIN #Jobs AS jn
        ON jn.JobId = h.JobId
    WHERE h.OverlapsWindow = 1
      AND h.RunStatus = 0
      AND (@JobFilter IS NULL OR h.JobName LIKE @JobFilter)
      AND (@IncludeReportServerJobs = 1 OR ISNULL(jn.IsReportServerJob, 0) = 0)
) AS f
ORDER BY f.StartTime DESC, f.InstanceId DESC
SET TRANSACTION ISOLATION LEVEL READ COMMITTED
RETURN 0
GO
IF OBJECT_ID('dbo.AnalyzeJobs') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
