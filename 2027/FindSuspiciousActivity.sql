/*
  FindSuspiciousActivity.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.FindSuspiciousActivity
    EXEC dbo.FindSuspiciousActivity @Hours = 48, @Level = 'detailed'
    EXEC dbo.FindSuspiciousActivity @Hours = 24, @FailedLoginThreshold = 10, @LoginBurstThreshold = 500

  Scans the SQL Server error log, the default / black-box traces, and any
  enabled server file audits for login bursts, privilege changes, audit or
  trace tampering, and other security-relevant activity in the lookback
  window. A source that is disabled or not readable is recorded and skipped.
  The procedure still returns its three result sets.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.FindSuspiciousActivity') IS NOT NULL
BEGIN
    PRINT 'Dropping: FindSuspiciousActivity'
    DROP PROCEDURE dbo.FindSuspiciousActivity
END
GO

PRINT 'Creating: FindSuspiciousActivity'
GO

CREATE PROCEDURE dbo.FindSuspiciousActivity
(
    @Hours                int         = 24,
    @FailedLoginThreshold int         = 10,
    @LoginBurstThreshold  int         = 500,
    @Level                varchar(20) = 'default',
    @IncludeErrorLog      bit         = 1,
    @IncludeBlackBox      bit         = 1,
    @IncludeAudits        bit         = 1,
    @MaxLogArchives       int         = 3
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Looks across the SQL Server error log, default / black-box traces, and server
--               file audits for suspicious activity in the last @Hours. Missing or unreadable
--               sources are noted; the procedure still succeeds. Requires SQL Server 2019 or
--               later. Reading the error log needs EXECUTE on xp_readerrorlog, traces need
--               ALTER TRACE, and audit files need CONTROL SERVER on 2019.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET XACT_ABORT OFF

---------------------------------------------------------------------
-- Locals                                                          --
---------------------------------------------------------------------
DECLARE
    @MajorVersion          tinyint,
    @ProductVersion        varchar(30),
    @StartTime             datetime,
    @EndTime               datetime,
    @StartTimeUtc          datetime2(0),
    @LevelNorm             varchar(20),
    @ArchiveNo             int,
    @ArchiveMax            int,
    @EventsExamined        int,
    @FindingsBefore        int,
    @FindingsAfter         int,
    @Notes                 nvarchar(1000),
    @Status                varchar(20),
    @ErrMsg                nvarchar(4000),
    @DefaultTraceEnabled   int,
    @RowID                 int,
    @CurrentTraceID        int,
    @ActivePath            nvarchar(260),
    @MaxFiles              int,
    @IsRollover            bit,
    @IsDefault             bit,
    @IsBlackBox            bit,
    @TraceRole             nvarchar(20),
    @FileName              nvarchar(260),
    @Directory             nvarchar(260),
    @Stem                  nvarchar(260),
    @BaseStem              nvarchar(260),
    @Suffix                nvarchar(20),
    @Sequence              int,
    @FileWindow            int,
    @Lowest                int,
    @n                     int,
    @Candidate             nvarchar(260),
    @PosBack               int,
    @PosFwd                int,
    @Pos                   int,
    @RevUs                 int,
    @FileID                int,
    @CurrentFile           nvarchar(260),
    @IsActiveFile          bit,
    @FilesRead             int,
    @FilesFailed           int,
    @AuditID               int,
    @AuditName             sysname,
    @LogFilePath           nvarchar(260),
    @LogFileName           nvarchar(260),
    @FilePattern           nvarchar(260),
    @AuditEnabled          bit,
    @AuditsFound           int,
    @AuditsRead            int,
    @AuditsFailed          int,
    @UtcOffsetMinutes      int

---------------------------------------------------------------------
-- Version: SQL Server 2019 (15.x) or later                        --
---------------------------------------------------------------------
SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint, LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('FindSuspiciousActivity requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

---------------------------------------------------------------------
-- Parameters                                                      --
---------------------------------------------------------------------
IF @Hours IS NULL SET @Hours = 24
IF @FailedLoginThreshold IS NULL SET @FailedLoginThreshold = 10
IF @LoginBurstThreshold IS NULL SET @LoginBurstThreshold = 500
IF @Level IS NULL SET @Level = 'default'
IF @IncludeErrorLog IS NULL SET @IncludeErrorLog = 1
IF @IncludeBlackBox IS NULL SET @IncludeBlackBox = 1
IF @IncludeAudits IS NULL SET @IncludeAudits = 1
IF @MaxLogArchives IS NULL SET @MaxLogArchives = 3
IF @Hours < 1
BEGIN
    RAISERROR('@Hours must be 1 or greater.', 16, 1)
    RETURN
END
IF @Hours > 8760 SET @Hours = 8760
IF @FailedLoginThreshold < 1 SET @FailedLoginThreshold = 1
IF @LoginBurstThreshold < 1 SET @LoginBurstThreshold = 1
IF @MaxLogArchives < 1 SET @MaxLogArchives = 1
IF @MaxLogArchives > 99 SET @MaxLogArchives = 99
SET @LevelNorm = LOWER(LTRIM(RTRIM(@Level)))
IF @LevelNorm NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    RETURN
END
SET @EndTime = GETDATE()
SET @StartTime = DATEADD(HOUR, -@Hours, @EndTime)
SET @StartTimeUtc = DATEADD(HOUR, -@Hours, SYSUTCDATETIME())
SET @UtcOffsetMinutes = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME())
SET @ArchiveMax = @MaxLogArchives - 1

---------------------------------------------------------------------
-- Work tables                                                     --
---------------------------------------------------------------------
IF OBJECT_ID('tempdb..#Sources') IS NOT NULL DROP TABLE #Sources
IF OBJECT_ID('tempdb..#Findings') IS NOT NULL DROP TABLE #Findings
IF OBJECT_ID('tempdb..#ErrorLog') IS NOT NULL DROP TABLE #ErrorLog
IF OBJECT_ID('tempdb..#ErrorLogRaw') IS NOT NULL DROP TABLE #ErrorLogRaw
IF OBJECT_ID('tempdb..#TraceEvents') IS NOT NULL DROP TABLE #TraceEvents
IF OBJECT_ID('tempdb..#AuditEvents') IS NOT NULL DROP TABLE #AuditEvents
IF OBJECT_ID('tempdb..#Candidates') IS NOT NULL DROP TABLE #Candidates
IF OBJECT_ID('tempdb..#TraceFiles') IS NOT NULL DROP TABLE #TraceFiles
IF OBJECT_ID('tempdb..#AuditFiles') IS NOT NULL DROP TABLE #AuditFiles
CREATE TABLE #Sources
(
    SourceID        int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    Source          nvarchar(80)  NOT NULL,
    Status          varchar(20)   NOT NULL,
    EventsExamined  int           NOT NULL,
    FindingsCount   int           NOT NULL,
    Notes           nvarchar(1000) NULL
)
CREATE TABLE #Findings
(
    FindingID        int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    EventTime        datetime       NULL,
    Severity         varchar(10)    NOT NULL,
    Category         nvarchar(60)   NOT NULL,
    Source           nvarchar(80)   NOT NULL,
    PrincipalName    nvarchar(256)  NULL,
    DatabaseName     nvarchar(256)  NULL,
    ClientHostOrIP   nvarchar(256)  NULL,
    Detail           nvarchar(2000) NULL,
    IsAggregate      bit            NOT NULL
)
CREATE TABLE #ErrorLog
(
    RowID        int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    ArchiveNo    int            NOT NULL,
    LogDate      datetime       NULL,
    ProcessInfo  nvarchar(100)  NULL,
    Text         nvarchar(4000) NULL
)
CREATE TABLE #ErrorLogRaw
(
    LogDate      datetime       NULL,
    ProcessInfo  nvarchar(100)  NULL,
    Text         nvarchar(4000) NULL
)
CREATE TABLE #TraceEvents
(
    TraceID          int            NOT NULL,
    TraceRole        nvarchar(20)   NOT NULL,
    SourceFile       nvarchar(260)  NOT NULL,
    EventClass       int            NULL,
    EventName        nvarchar(128)  NULL,
    EventSubClass    int            NULL,
    TextData         nvarchar(max)  NULL,
    DatabaseName     nvarchar(256)  NULL,
    ObjectName       nvarchar(256)  NULL,
    LoginName        nvarchar(256)  NULL,
    HostName         nvarchar(256)  NULL,
    ApplicationName  nvarchar(256)  NULL,
    TargetLoginName  nvarchar(256)  NULL,
    TargetUserName   nvarchar(256)  NULL,
    RoleName         nvarchar(256)  NULL,
    StartTime        datetime       NULL,
    Success          int            NULL,
    ObjectType       int            NULL,
    SPID             int            NULL
)
CREATE TABLE #AuditEvents
(
    AuditName                       sysname        NULL,
    EventTimeUtc                    datetime2(0)   NULL,
    EventTimeLocal                  datetime       NULL,
    ActionID                        varchar(4)     NULL,
    ActionName                      nvarchar(128)  NULL,
    Succeeded                       bit            NULL,
    ClassType                       varchar(2)     NULL,
    ServerPrincipalName             nvarchar(256)  NULL,
    SessionServerPrincipalName      nvarchar(256)  NULL,
    DatabasePrincipalName           nvarchar(256)  NULL,
    TargetServerPrincipalName       nvarchar(256)  NULL,
    TargetDatabasePrincipalName     nvarchar(256)  NULL,
    DatabaseName                    nvarchar(256)  NULL,
    SchemaName                      nvarchar(256)  NULL,
    ObjectName                      nvarchar(256)  NULL,
    StatementText                   nvarchar(4000) NULL,
    ClientIP                        nvarchar(128)  NULL,
    HostName                        nvarchar(128)  NULL,
    ApplicationName                 nvarchar(128)  NULL
)
CREATE TABLE #Candidates
(
    RowID       int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID     int           NOT NULL,
    TracePath   nvarchar(260) NULL,
    MaxFiles    int           NULL,
    IsRollover  bit           NOT NULL,
    IsDefault   bit           NOT NULL,
    IsBlackBox  bit           NOT NULL,
    TraceRole   nvarchar(20)  NOT NULL
)
CREATE TABLE #TraceFiles
(
    FileID       int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID      int           NOT NULL,
    FilePath     nvarchar(260) NOT NULL,
    IsActiveFile bit           NOT NULL,
    TraceRole    nvarchar(20)  NOT NULL
)
CREATE TABLE #AuditFiles
(
    AuditRowID   int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    AuditID      int            NOT NULL,
    AuditName    sysname        NOT NULL,
    IsEnabled    bit            NOT NULL,
    LogFilePath  nvarchar(260)  NULL,
    LogFileName  nvarchar(260)  NULL
)

---------------------------------------------------------------------
-- SQL Server Error Log                                            --
---------------------------------------------------------------------
IF @IncludeErrorLog = 0
BEGIN
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'SQL Server Error Log', 'Skipped', 0, 0, N'@IncludeErrorLog = 0.')
END
ELSE
BEGIN
    SET @EventsExamined = 0
    SET @FindingsBefore = (SELECT COUNT(*) FROM #Findings)
    SET @Notes = N'Scanned archives 0 through ' + CONVERT(nvarchar(11), @ArchiveMax) + N'.'
    SET @Status = 'Scanned'
    SET @ArchiveNo = 0
    WHILE @ArchiveNo <= @ArchiveMax
    BEGIN
        BEGIN TRY
            TRUNCATE TABLE #ErrorLogRaw
            INSERT INTO #ErrorLogRaw (LogDate, ProcessInfo, Text) EXEC sys.xp_readerrorlog @ArchiveNo, 1, NULL, NULL, @StartTime, @EndTime, N'asc'
            INSERT INTO #ErrorLog (ArchiveNo, LogDate, ProcessInfo, Text)
            SELECT @ArchiveNo, LogDate, ProcessInfo, Text FROM #ErrorLogRaw
        END TRY
        BEGIN CATCH
            SET @ErrMsg = ERROR_MESSAGE()
            IF @ArchiveNo = 0
            BEGIN
                SET @Status = 'Unavailable'
                SET @Notes = N'Could not read the current SQL Server error log. ' + @ErrMsg
            END
            ELSE
            BEGIN
                IF @Status = 'Scanned' SET @Status = 'Partial'
                SET @Notes = @Notes + N' Archive ' + CONVERT(nvarchar(11), @ArchiveNo) + N' was not readable.'
            END
        END CATCH
        SET @ArchiveNo = @ArchiveNo + 1
    END
    DELETE FROM #ErrorLog WHERE LogDate IS NULL OR LogDate < @StartTime OR LogDate > @EndTime
    SELECT @EventsExamined = COUNT(*) FROM #ErrorLog
    IF @EventsExamined > 0 AND @Status = 'Unavailable'
        SET @Status = 'Partial'
    IF @EventsExamined > 0 OR @Status IN ('Scanned', 'Partial')
    BEGIN
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            MAX(e.LogDate),
            CASE WHEN COUNT(*) >= (@FailedLoginThreshold * 5) THEN 'Critical' ELSE 'High' END,
            N'Failed Login Burst',
            N'SQL Server Error Log',
            p.PrincipalName,
            NULL,
            c.ClientHostOrIP,
            N'Failed logins: ' + CONVERT(nvarchar(11), COUNT(*))
                + N' for ' + ISNULL(p.PrincipalName, N'(unknown)')
                + N' from ' + ISNULL(c.ClientHostOrIP, N'(unknown)')
                + N' between ' + CONVERT(varchar(19), MIN(e.LogDate), 120)
                + N' and ' + CONVERT(varchar(19), MAX(e.LogDate), 120) + N'.',
            1
        FROM #ErrorLog AS e
        CROSS APPLY (SELECT Quote1 = CHARINDEX(N'''', e.Text)) AS q1
        CROSS APPLY (SELECT Quote2 = CASE WHEN q1.Quote1 > 0 THEN CHARINDEX(N'''', e.Text, q1.Quote1 + 1) ELSE 0 END) AS q2
        CROSS APPLY (SELECT PrincipalName = CASE WHEN q2.Quote2 > q1.Quote1 THEN NULLIF(SUBSTRING(e.Text, q1.Quote1 + 1, q2.Quote2 - q1.Quote1 - 1), N'') ELSE NULL END) AS p
        CROSS APPLY (SELECT ClientPos = CHARINDEX(N'[CLIENT:', e.Text)) AS cp
        CROSS APPLY (SELECT ClientEnd = CASE WHEN cp.ClientPos > 0 THEN CHARINDEX(N']', e.Text, cp.ClientPos) ELSE 0 END) AS ce
        CROSS APPLY (SELECT ClientHostOrIP = CASE WHEN ce.ClientEnd > cp.ClientPos THEN NULLIF(LTRIM(RTRIM(SUBSTRING(e.Text, cp.ClientPos + 8, ce.ClientEnd - cp.ClientPos - 8))), N'') ELSE NULL END) AS c
        WHERE e.Text LIKE N'%Login failed for user%'
        GROUP BY p.PrincipalName, c.ClientHostOrIP
        HAVING COUNT(*) >= @FailedLoginThreshold
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            MAX(e.LogDate),
            'High',
            N'Login Volume Spike',
            N'SQL Server Error Log',
            p.PrincipalName,
            NULL,
            c.ClientHostOrIP,
            N'Successful logins: ' + CONVERT(nvarchar(11), COUNT(*))
                + N' for ' + ISNULL(p.PrincipalName, N'(unknown)')
                + N' from ' + ISNULL(c.ClientHostOrIP, N'(unknown)')
                + N' between ' + CONVERT(varchar(19), MIN(e.LogDate), 120)
                + N' and ' + CONVERT(varchar(19), MAX(e.LogDate), 120) + N'.',
            1
        FROM #ErrorLog AS e
        CROSS APPLY (SELECT Quote1 = CHARINDEX(N'''', e.Text)) AS q1
        CROSS APPLY (SELECT Quote2 = CASE WHEN q1.Quote1 > 0 THEN CHARINDEX(N'''', e.Text, q1.Quote1 + 1) ELSE 0 END) AS q2
        CROSS APPLY (SELECT PrincipalName = CASE WHEN q2.Quote2 > q1.Quote1 THEN NULLIF(SUBSTRING(e.Text, q1.Quote1 + 1, q2.Quote2 - q1.Quote1 - 1), N'') ELSE NULL END) AS p
        CROSS APPLY (SELECT ClientPos = CHARINDEX(N'[CLIENT:', e.Text)) AS cp
        CROSS APPLY (SELECT ClientEnd = CASE WHEN cp.ClientPos > 0 THEN CHARINDEX(N']', e.Text, cp.ClientPos) ELSE 0 END) AS ce
        CROSS APPLY (SELECT ClientHostOrIP = CASE WHEN ce.ClientEnd > cp.ClientPos THEN NULLIF(LTRIM(RTRIM(SUBSTRING(e.Text, cp.ClientPos + 8, ce.ClientEnd - cp.ClientPos - 8))), N'') ELSE NULL END) AS c
        WHERE e.Text LIKE N'%Login succeeded for user%'
        GROUP BY p.PrincipalName, c.ClientHostOrIP
        HAVING COUNT(*) >= @LoginBurstThreshold
        IF NOT EXISTS (SELECT 1 FROM #ErrorLog WHERE Text LIKE N'%Login succeeded for user%')
            SET @Notes = @Notes + N' No successful-login messages were present; login auditing may be off.'
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            e.LogDate,
            CASE
                WHEN e.Text LIKE N'%xp_cmdshell%'
                  OR e.Text LIKE N'%clr enabled%'
                  OR e.Text LIKE N'%Ole Automation Procedures%'
                  OR e.Text LIKE N'%Ad Hoc Distributed Queries%'
                  OR e.Text LIKE N'%remote access%'
                THEN 'Critical'
                ELSE 'Medium'
            END,
            N'Configuration Change',
            N'SQL Server Error Log',
            NULL,
            NULL,
            NULL,
            LEFT(e.Text, 2000),
            0
        FROM #ErrorLog AS e
        WHERE e.Text LIKE N'%Configuration option%changed%'
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            e.LogDate,
            'Critical',
            N'Trace or Audit Tampering',
            N'SQL Server Error Log',
            NULL,
            NULL,
            NULL,
            LEFT(e.Text, 2000),
            0
        FROM #ErrorLog AS e
        WHERE e.Text LIKE N'%SQL Trace stopped%'
           OR e.Text LIKE N'%Trace stopped%'
           OR e.Text LIKE N'%audit%stopped%'
           OR e.Text LIKE N'%Audit%shut down%'
           OR e.Text LIKE N'%C2 Audit%'
           OR (e.Text LIKE N'%default trace%' AND (e.Text LIKE N'%disabled%' OR e.Text LIKE N'%stopped%'))
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            e.LogDate,
            'Info',
            N'Startup or Shutdown',
            N'SQL Server Error Log',
            NULL,
            NULL,
            NULL,
            LEFT(e.Text, 2000),
            0
        FROM #ErrorLog AS e
        WHERE e.Text LIKE N'%SQL Server is starting%'
           OR e.Text LIKE N'%SQL Server is terminating%'
           OR e.Text LIKE N'%SQL Server shutdown has been initiated%'
           OR e.Text LIKE N'%SQL Server is now ready for client connections%'
        INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
        SELECT
            e.LogDate,
            'High',
            N'Fatal Security Error',
            N'SQL Server Error Log',
            NULL,
            NULL,
            NULL,
            LEFT(e.Text, 2000),
            0
        FROM #ErrorLog AS e
        WHERE e.Text LIKE N'%Severity: 2[0-5]%'
           OR e.Text LIKE N'%login packet%structurally invalid%'
           OR e.Text LIKE N'%Could not connect because the maximum number%has been reached%'
           OR e.Text LIKE N'%Stack Dump%'
           OR e.Text LIKE N'%BEGIN STACK DUMP%'
        IF @LevelNorm = 'detailed'
        BEGIN
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                e.LogDate,
                'Medium',
                N'Login Failed',
                N'SQL Server Error Log',
                p.PrincipalName,
                NULL,
                c.ClientHostOrIP,
                LEFT(e.Text, 2000),
                0
            FROM #ErrorLog AS e
            CROSS APPLY (SELECT Quote1 = CHARINDEX(N'''', e.Text)) AS q1
            CROSS APPLY (SELECT Quote2 = CASE WHEN q1.Quote1 > 0 THEN CHARINDEX(N'''', e.Text, q1.Quote1 + 1) ELSE 0 END) AS q2
            CROSS APPLY (SELECT PrincipalName = CASE WHEN q2.Quote2 > q1.Quote1 THEN NULLIF(SUBSTRING(e.Text, q1.Quote1 + 1, q2.Quote2 - q1.Quote1 - 1), N'') ELSE NULL END) AS p
            CROSS APPLY (SELECT ClientPos = CHARINDEX(N'[CLIENT:', e.Text)) AS cp
            CROSS APPLY (SELECT ClientEnd = CASE WHEN cp.ClientPos > 0 THEN CHARINDEX(N']', e.Text, cp.ClientPos) ELSE 0 END) AS ce
            CROSS APPLY (SELECT ClientHostOrIP = CASE WHEN ce.ClientEnd > cp.ClientPos THEN NULLIF(LTRIM(RTRIM(SUBSTRING(e.Text, cp.ClientPos + 8, ce.ClientEnd - cp.ClientPos - 8))), N'') ELSE NULL END) AS c
            WHERE e.Text LIKE N'%Login failed for user%'
        END
        ELSE IF EXISTS (SELECT 1 FROM #ErrorLog WHERE Text LIKE N'%Login failed for user%')
             AND NOT EXISTS (SELECT 1 FROM #Findings WHERE Source = N'SQL Server Error Log' AND Category = N'Failed Login Burst')
        BEGIN
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                MAX(e.LogDate),
                'Medium',
                N'Login Failed',
                N'SQL Server Error Log',
                NULL,
                NULL,
                NULL,
                N'Failed logins in the lookback window: ' + CONVERT(nvarchar(11), COUNT(*))
                    + N'. None reached @FailedLoginThreshold = ' + CONVERT(nvarchar(11), @FailedLoginThreshold) + N'.',
                1
            FROM #ErrorLog AS e
            WHERE e.Text LIKE N'%Login failed for user%'
        END
    END
    SET @FindingsAfter = (SELECT COUNT(*) FROM #Findings)
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'SQL Server Error Log', @Status, ISNULL(@EventsExamined, 0), @FindingsAfter - @FindingsBefore, @Notes)
END

---------------------------------------------------------------------
-- Default Trace / Black Box Trace                                 --
---------------------------------------------------------------------
IF @IncludeBlackBox = 0
BEGIN
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'Default Trace / Black Box', 'Skipped', 0, 0, N'@IncludeBlackBox = 0.')
END
ELSE
BEGIN
    SET @EventsExamined = 0
    SET @FindingsBefore = (SELECT COUNT(*) FROM #Findings)
    SET @FilesRead = 0
    SET @FilesFailed = 0
    SET @Notes = N''
    SET @Status = 'Scanned'
    SET @DefaultTraceEnabled = NULL
    BEGIN TRY
        SELECT @DefaultTraceEnabled = TRY_CONVERT(int, cfg.value_in_use)
          FROM sys.configurations AS cfg
         WHERE cfg.name = N'default trace enabled'
    END TRY
    BEGIN CATCH
        SET @DefaultTraceEnabled = NULL
    END CATCH
    BEGIN TRY
        INSERT INTO #Candidates (TraceID, TracePath, MaxFiles, IsRollover, IsDefault, IsBlackBox, TraceRole)
        SELECT
            t.id,
            NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(260), t.path))), N''),
            t.max_files,
            CASE WHEN t.is_rollover = 1 THEN 1 ELSE 0 END,
            CASE WHEN t.is_default = 1 THEN 1 ELSE 0 END,
            CASE
                WHEN LOWER(RIGHT(REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\'), 12)) = N'blackbox.trc' THEN 1
                WHEN LOWER(REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\')) LIKE N'%blackbox[_]%.trc' THEN 1
                ELSE 0
            END,
            N'File trace'
          FROM sys.traces AS t
         WHERE t.status = 1
           AND t.is_rowset = 0
           AND NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(260), t.path))), N'') IS NOT NULL
           AND (t.is_default = 1
                OR LOWER(RIGHT(REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\'), 12)) = N'blackbox.trc'
                OR LOWER(REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\')) LIKE N'%blackbox[_]%.trc')
        BEGIN TRY
            UPDATE c
               SET IsBlackBox = 1
              FROM #Candidates AS c
              INNER JOIN
              (
                  SELECT g.traceid, TraceOptions = TRY_CONVERT(int, g.value)
                    FROM sys.fn_trace_getinfo(DEFAULT) AS g
                   WHERE g.property = 1
              ) AS opt
                ON opt.traceid = c.TraceID
             WHERE (opt.TraceOptions & 8) = 8
        END TRY
        BEGIN CATCH
            SET @ErrMsg = ERROR_MESSAGE()
        END CATCH
        UPDATE #Candidates
           SET TraceRole = CASE WHEN IsDefault = 1 THEN N'Default trace' WHEN IsBlackBox = 1 THEN N'Black box' ELSE N'File trace' END
        DELETE FROM #Candidates WHERE IsDefault = 0 AND IsBlackBox = 0
        IF NOT EXISTS (SELECT 1 FROM #Candidates)
        BEGIN
            SET @Status = 'Not enabled'
            SET @Notes = N'No running default trace or black-box trace was found.'
            IF @DefaultTraceEnabled = 0
                SET @Notes = @Notes + N' default trace enabled = 0.'
        END
        ELSE
        BEGIN
            SET @RowID = 0
            WHILE 1 = 1
            BEGIN
                SELECT @RowID = MIN(RowID) FROM #Candidates WHERE RowID > @RowID AND TracePath IS NOT NULL
                IF @RowID IS NULL BREAK
                SELECT @CurrentTraceID = TraceID, @ActivePath = TracePath, @MaxFiles = MaxFiles, @IsRollover = IsRollover, @IsDefault = IsDefault, @IsBlackBox = IsBlackBox, @TraceRole = TraceRole
                  FROM #Candidates WHERE RowID = @RowID
                SET @PosBack = CHARINDEX(N'\', REVERSE(@ActivePath))
                SET @PosFwd = CHARINDEX(N'/', REVERSE(@ActivePath))
                IF @PosBack = 0 SET @Pos = @PosFwd
                ELSE IF @PosFwd = 0 SET @Pos = @PosBack
                ELSE IF @PosBack < @PosFwd SET @Pos = @PosBack
                ELSE SET @Pos = @PosFwd
                IF @Pos = 0
                BEGIN
                    SET @Directory = N''
                    SET @FileName = @ActivePath
                END
                ELSE
                BEGIN
                    SET @FileName = RIGHT(@ActivePath, @Pos - 1)
                    SET @Directory = LEFT(@ActivePath, LEN(@ActivePath) - @Pos + 1)
                END
                SET @Sequence = NULL
                SET @Stem = @FileName
                IF LEN(@FileName) > 4 AND LOWER(RIGHT(@FileName, 4)) = N'.trc'
                    SET @Stem = LEFT(@FileName, LEN(@FileName) - 4)
                SET @BaseStem = @Stem
                SET @RevUs = CHARINDEX(N'_', REVERSE(@Stem))
                IF @RevUs > 1
                BEGIN
                    SET @Suffix = RIGHT(@Stem, @RevUs - 1)
                    IF @Suffix NOT LIKE N'%[^0-9]%' AND LEN(@Suffix) BETWEEN 1 AND 9
                        SET @Sequence = TRY_CONVERT(int, @Suffix)
                    IF @Sequence IS NOT NULL
                        SET @BaseStem = LEFT(@Stem, LEN(@Stem) - @RevUs)
                END
                IF @IsDefault = 1 SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
                ELSE IF @IsBlackBox = 1 SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 2)
                ELSE IF @IsRollover = 1 SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
                ELSE SET @FileWindow = 1
                IF @FileWindow > 256 SET @FileWindow = 256
                IF @FileWindow < 1 SET @FileWindow = 1
                INSERT INTO #TraceFiles (TraceID, FilePath, IsActiveFile, TraceRole)
                VALUES (@CurrentTraceID, @ActivePath, 1, @TraceRole)
                IF @Sequence IS NOT NULL AND @FileWindow > 1 AND LEN(@BaseStem) > 0
                BEGIN
                    SET @Lowest = @Sequence - @FileWindow + 1
                    IF @Lowest < 0 SET @Lowest = 0
                    SET @n = @Sequence - 1
                    WHILE @n >= @Lowest
                    BEGIN
                        IF @n = 0 SET @Candidate = @Directory + @BaseStem + N'.trc'
                        ELSE SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'
                        IF LOWER(@Candidate) <> LOWER(@ActivePath)
                           AND NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE TraceID = @CurrentTraceID AND FilePath = @Candidate)
                            INSERT INTO #TraceFiles (TraceID, FilePath, IsActiveFile, TraceRole)
                            VALUES (@CurrentTraceID, @Candidate, 0, @TraceRole)
                        SET @n = @n - 1
                    END
                END
                ELSE IF @Sequence IS NULL AND @IsBlackBox = 1 AND @FileWindow > 1 AND LEN(@BaseStem) > 0
                BEGIN
                    SET @n = 1
                    WHILE @n < @FileWindow
                    BEGIN
                        SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'
                        IF NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE TraceID = @CurrentTraceID AND FilePath = @Candidate)
                            INSERT INTO #TraceFiles (TraceID, FilePath, IsActiveFile, TraceRole)
                            VALUES (@CurrentTraceID, @Candidate, 0, @TraceRole)
                        SET @n = @n + 1
                    END
                END
                ELSE IF @Sequence IS NULL AND @IsDefault = 1 AND @FileWindow > 1
                BEGIN
                    SET @Candidate = @Directory + N'log.trc'
                    IF LOWER(@Candidate) <> LOWER(@ActivePath)
                       AND NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE TraceID = @CurrentTraceID AND FilePath = @Candidate)
                        INSERT INTO #TraceFiles (TraceID, FilePath, IsActiveFile, TraceRole)
                        VALUES (@CurrentTraceID, @Candidate, 0, @TraceRole)
                    SET @n = 1
                    WHILE @n < @FileWindow
                    BEGIN
                        SET @Candidate = @Directory + N'log_' + CONVERT(nvarchar(11), @n) + N'.trc'
                        IF LOWER(@Candidate) <> LOWER(@ActivePath)
                           AND NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE TraceID = @CurrentTraceID AND FilePath = @Candidate)
                            INSERT INTO #TraceFiles (TraceID, FilePath, IsActiveFile, TraceRole)
                            VALUES (@CurrentTraceID, @Candidate, 0, @TraceRole)
                        SET @n = @n + 1
                    END
                END
            END
            SET @FileID = 0
            WHILE 1 = 1
            BEGIN
                SELECT @FileID = MIN(FileID) FROM #TraceFiles WHERE FileID > @FileID
                IF @FileID IS NULL BREAK
                SELECT @CurrentTraceID = TraceID, @CurrentFile = FilePath, @IsActiveFile = IsActiveFile, @TraceRole = TraceRole
                  FROM #TraceFiles WHERE FileID = @FileID
                BEGIN TRY
                    INSERT INTO #TraceEvents (TraceID, TraceRole, SourceFile, EventClass, EventName, EventSubClass, TextData, DatabaseName, ObjectName, LoginName, HostName, ApplicationName, TargetLoginName, TargetUserName, RoleName, StartTime, Success, ObjectType, SPID)
                    SELECT @CurrentTraceID, @TraceRole, @CurrentFile, tr.EventClass, te.name, tr.EventSubClass, CONVERT(nvarchar(max), tr.TextData), CONVERT(nvarchar(256), COALESCE(NULLIF(tr.DatabaseName, N''), DB_NAME(tr.DatabaseID))), CONVERT(nvarchar(256), tr.ObjectName), CONVERT(nvarchar(256), tr.LoginName), CONVERT(nvarchar(256), tr.HostName), CONVERT(nvarchar(256), tr.ApplicationName), CONVERT(nvarchar(256), tr.TargetLoginName), CONVERT(nvarchar(256), tr.TargetUserName), CONVERT(nvarchar(256), tr.RoleName), tr.StartTime, tr.Success, tr.ObjectType, tr.SPID
                      FROM sys.fn_trace_gettable(@CurrentFile, 1) AS tr
                      LEFT JOIN sys.trace_events AS te ON te.trace_event_id = tr.EventClass
                     WHERE tr.StartTime >= @StartTime
                    SET @FilesRead = @FilesRead + 1
                END TRY
                BEGIN CATCH
                    SET @ErrMsg = ERROR_MESSAGE()
                    IF @IsActiveFile = 1
                       OR (@ErrMsg NOT LIKE N'%does not exist%' AND @ErrMsg NOT LIKE N'%not a recognizable trace file%' AND ERROR_NUMBER() <> 567)
                    BEGIN
                        SET @FilesFailed = @FilesFailed + 1
                        SET @Notes = LEFT(@Notes + N' Could not read ' + @CurrentFile + N'. ' + @ErrMsg, 1000)
                    END
                END CATCH
            END
            SELECT @EventsExamined = COUNT(*) FROM #TraceEvents
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                MAX(t.StartTime),
                CASE WHEN COUNT(*) >= (@FailedLoginThreshold * 5) THEN 'Critical' ELSE 'High' END,
                N'Failed Login Burst',
                N'Default Trace / Black Box',
                t.LoginName,
                NULL,
                t.HostName,
                N'Failed logins: ' + CONVERT(nvarchar(11), COUNT(*))
                    + N' for ' + ISNULL(t.LoginName, N'(unknown)')
                    + N' from ' + ISNULL(t.HostName, N'(unknown)')
                    + N' between ' + CONVERT(varchar(19), MIN(t.StartTime), 120)
                    + N' and ' + CONVERT(varchar(19), MAX(t.StartTime), 120) + N'.',
                1
            FROM #TraceEvents AS t
            WHERE t.EventClass = 20 OR t.EventName = N'Audit Login Failed'
            GROUP BY t.LoginName, t.HostName
            HAVING COUNT(*) >= @FailedLoginThreshold
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                t.StartTime,
                CASE
                    WHEN t.EventClass = 117 OR t.EventName = N'Audit Change Audit Event' THEN 'Critical'
                    WHEN t.EventClass = 175 OR t.EventName = N'Audit Server Alter Trace Event' THEN 'Critical'
                    WHEN t.EventClass = 108 OR t.EventName = N'Audit Add Login to Server Role Event' THEN
                        CASE WHEN ISNULL(t.RoleName, N'') IN (N'sysadmin', N'securityadmin', N'serveradmin')
                               OR ISNULL(t.ObjectName, N'') IN (N'sysadmin', N'securityadmin', N'serveradmin')
                             THEN 'Critical' ELSE 'High' END
                    WHEN t.EventClass = 110 OR t.EventName = N'Audit Add Member to DB Role Event' THEN
                        CASE WHEN ISNULL(t.RoleName, N'') IN (N'db_owner', N'db_securityadmin', N'db_accessadmin')
                               OR ISNULL(t.ObjectName, N'') IN (N'db_owner', N'db_securityadmin', N'db_accessadmin')
                             THEN 'Critical' ELSE 'High' END
                    WHEN t.EventClass IN (104, 105, 107) OR t.EventName IN (N'Audit Addlogin Event', N'Audit Login GDR Event', N'Audit Login Change Password Event') THEN
                        CASE WHEN ISNULL(t.TargetLoginName, N'') = N'sa' OR t.EventClass = 107 OR t.EventName = N'Audit Login Change Password Event' THEN 'Critical' ELSE 'High' END
                    WHEN t.EventClass IN (102, 103, 109, 111, 152, 153) THEN 'High'
                    WHEN t.EventClass IN (46, 47, 164) THEN 'Medium'
                    WHEN t.EventClass = 18 THEN 'Info'
                    WHEN t.EventClass = 20 THEN 'Medium'
                    ELSE 'Medium'
                END,
                CASE
                    WHEN t.EventClass = 20 OR t.EventName = N'Audit Login Failed' THEN N'Login Failed'
                    WHEN t.EventClass IN (104, 105, 106, 107) THEN N'Login Change'
                    WHEN t.EventClass IN (108, 110, 111) THEN N'Role Membership Change'
                    WHEN t.EventClass = 109 THEN N'Database User Change'
                    WHEN t.EventClass IN (102, 103) THEN N'Permission Change'
                    WHEN t.EventClass IN (117, 175) OR t.EventName IN (N'Audit Change Audit Event', N'Audit Server Alter Trace Event') THEN N'Trace or Audit Tampering'
                    WHEN t.EventClass IN (152, 153) THEN N'Ownership Change'
                    WHEN t.EventClass IN (46, 47, 164) THEN N'DDL Change'
                    WHEN t.EventClass = 18 THEN N'Startup or Shutdown'
                    ELSE ISNULL(t.EventName, N'Security Audit')
                END,
                N'Default Trace / Black Box',
                COALESCE(NULLIF(t.TargetLoginName, N''), NULLIF(t.LoginName, N''), NULLIF(t.TargetUserName, N'')),
                NULLIF(t.DatabaseName, N''),
                NULLIF(t.HostName, N''),
                LEFT(
                    ISNULL(t.TraceRole, N'Trace') + N': ' + ISNULL(t.EventName, N'Event ' + CONVERT(nvarchar(11), t.EventClass))
                    + CASE WHEN NULLIF(t.RoleName, N'') IS NOT NULL THEN N'; Role=' + t.RoleName ELSE N'' END
                    + CASE WHEN NULLIF(t.ObjectName, N'') IS NOT NULL THEN N'; Object=' + t.ObjectName ELSE N'' END
                    + CASE WHEN NULLIF(t.TargetUserName, N'') IS NOT NULL THEN N'; TargetUser=' + t.TargetUserName ELSE N'' END
                    + CASE WHEN NULLIF(CONVERT(nvarchar(400), t.TextData), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), t.TextData) ELSE N'' END
                , 2000),
                0
            FROM #TraceEvents AS t
            WHERE (
                    t.EventClass IN (18, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 117, 152, 153)
                 OR t.EventName IN (N'Audit Server Starts and Stops', N'Audit Database Scope GDR Event', N'Audit Schema Object GDR Event', N'Audit Addlogin Event', N'Audit Login GDR Event', N'Audit Login Change Property Event', N'Audit Login Change Password Event', N'Audit Add Login to Server Role Event', N'Audit Add DB User Event', N'Audit Add Member to DB Role Event', N'Audit Add Role Event', N'Audit Change Audit Event', N'Audit Change Database Owner', N'Audit Schema Object Take Ownership Event')
                 OR (
                        (t.EventClass IN (46, 47, 164) OR t.EventName IN (N'Object:Created', N'Object:Deleted', N'Object:Altered'))
                    AND ISNULL(t.DatabaseName, N'') <> N'tempdb'
                    AND ISNULL(t.ObjectName, N'') NOT LIKE N'#%'
                    AND ISNULL(t.ObjectName, N'') NOT LIKE N'sys%'
                    )
                 OR ((t.EventClass = 20 OR t.EventName = N'Audit Login Failed') AND @LevelNorm = 'detailed')
                 OR (
                        (t.EventClass = 175 OR t.EventName = N'Audit Server Alter Trace Event')
                    AND (
                            t.TextData LIKE N'%sp_trace_setstatus%'
                         OR t.TextData LIKE N'%sp_trace_create%'
                         OR t.TextData LIKE N'%sp_trace_generateevent%'
                        )
                    )
                  )
            IF @LevelNorm <> 'detailed'
               AND EXISTS (SELECT 1 FROM #TraceEvents WHERE EventClass = 20 OR EventName = N'Audit Login Failed')
               AND NOT EXISTS (SELECT 1 FROM #Findings WHERE Source = N'Default Trace / Black Box' AND Category = N'Failed Login Burst')
            BEGIN
                INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
                SELECT MAX(t.StartTime), 'Medium', N'Login Failed', N'Default Trace / Black Box', NULL, NULL, NULL,
                    N'Failed logins in the lookback window: ' + CONVERT(nvarchar(11), COUNT(*))
                    + N'. None reached @FailedLoginThreshold = ' + CONVERT(nvarchar(11), @FailedLoginThreshold) + N'.',
                    1
                FROM #TraceEvents AS t
                WHERE t.EventClass = 20 OR t.EventName = N'Audit Login Failed'
            END
            SET @Notes = N'Trace files read: ' + CONVERT(nvarchar(11), @FilesRead) + N'.' + CASE WHEN @FilesFailed > 0 THEN N' Files that failed: ' + CONVERT(nvarchar(11), @FilesFailed) + N'.' ELSE N'' END + ISNULL(N' ' + NULLIF(@Notes, N''), N'')
            IF @FilesRead = 0 AND @FilesFailed > 0 SET @Status = 'Unavailable'
            ELSE IF @FilesFailed > 0 SET @Status = 'Partial'
        END
    END TRY
    BEGIN CATCH
        SET @Status = 'Unavailable'
        SET @Notes = N'Could not read default / black-box traces. ALTER TRACE is required. ' + ERROR_MESSAGE()
        SET @EventsExamined = 0
    END CATCH
    SET @FindingsAfter = (SELECT COUNT(*) FROM #Findings)
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'Default Trace / Black Box', @Status, ISNULL(@EventsExamined, 0), @FindingsAfter - @FindingsBefore, NULLIF(@Notes, N''))
END

---------------------------------------------------------------------
-- SQL Server File Audits                                          --
---------------------------------------------------------------------
IF @IncludeAudits = 0
BEGIN
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'SQL Server File Audits', 'Skipped', 0, 0, N'@IncludeAudits = 0.')
END
ELSE
BEGIN
    SET @EventsExamined = 0
    SET @FindingsBefore = (SELECT COUNT(*) FROM #Findings)
    SET @AuditsFound = 0
    SET @AuditsRead = 0
    SET @AuditsFailed = 0
    SET @Notes = N''
    SET @Status = 'Scanned'
    BEGIN TRY
        INSERT INTO #AuditFiles (AuditID, AuditName, IsEnabled, LogFilePath, LogFileName)
        SELECT a.audit_id, a.name, CASE WHEN a.is_state_enabled = 1 THEN 1 ELSE 0 END, CONVERT(nvarchar(260), fa.log_file_path), CONVERT(nvarchar(260), fa.log_file_name)
          FROM sys.server_audits AS a
          INNER JOIN sys.server_file_audits AS fa ON fa.audit_id = a.audit_id
        SELECT @AuditsFound = COUNT(*) FROM #AuditFiles
        IF @AuditsFound = 0
        BEGIN
            SET @Status = 'Not enabled'
            SET @Notes = N'No server file audits were found on this instance.'
        END
        ELSE
        BEGIN
            SET @RowID = 0
            WHILE 1 = 1
            BEGIN
                SELECT @RowID = MIN(AuditRowID) FROM #AuditFiles WHERE AuditRowID > @RowID
                IF @RowID IS NULL BREAK
                SELECT @AuditID = AuditID, @AuditName = AuditName, @AuditEnabled = IsEnabled, @LogFilePath = LogFilePath, @LogFileName = LogFileName
                  FROM #AuditFiles WHERE AuditRowID = @RowID
                IF @AuditEnabled = 0
                BEGIN
                    SET @Notes = LEFT(@Notes + N' Audit ' + @AuditName + N' exists but is stopped.', 1000)
                    INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
                    VALUES (@EndTime, 'High', N'Trace or Audit Tampering', N'SQL Server File Audits', NULL, NULL, NULL, N'Server file audit ' + @AuditName + N' is present and currently stopped.', 1)
                END
                IF @LogFilePath IS NULL
                BEGIN
                    SET @AuditsFailed = @AuditsFailed + 1
                    SET @Notes = LEFT(@Notes + N' Audit ' + @AuditName + N' has no log_file_path.', 1000)
                END
                ELSE
                BEGIN
                    SET @FilePattern = @LogFilePath
                    IF RIGHT(@FilePattern, 1) NOT IN (N'\', N'/')
                        SET @FilePattern = @FilePattern + CASE WHEN CHARINDEX(N'/', @FilePattern) > 0 AND CHARINDEX(N'\', @FilePattern) = 0 THEN N'/' ELSE N'\' END
                    SET @FilePattern = @FilePattern + @AuditName + N'*'
                    BEGIN TRY
                        INSERT INTO #AuditEvents (AuditName, EventTimeUtc, EventTimeLocal, ActionID, ActionName, Succeeded, ClassType, ServerPrincipalName, SessionServerPrincipalName, DatabasePrincipalName, TargetServerPrincipalName, TargetDatabasePrincipalName, DatabaseName, SchemaName, ObjectName, StatementText, ClientIP, HostName, ApplicationName)
                        SELECT @AuditName, CONVERT(datetime2(0), f.event_time), DATEADD(MINUTE, @UtcOffsetMinutes, CONVERT(datetime, f.event_time)), RTRIM(f.action_id), da.name, f.succeeded, f.class_type, CONVERT(nvarchar(256), f.server_principal_name), CONVERT(nvarchar(256), f.session_server_principal_name), CONVERT(nvarchar(256), f.database_principal_name), CONVERT(nvarchar(256), f.target_server_principal_name), CONVERT(nvarchar(256), f.target_database_principal_name), CONVERT(nvarchar(256), f.database_name), CONVERT(nvarchar(256), f.schema_name), CONVERT(nvarchar(256), f.object_name), CONVERT(nvarchar(4000), f.statement), CONVERT(nvarchar(128), f.client_ip), CONVERT(nvarchar(128), f.host_name), CONVERT(nvarchar(128), f.application_name)
                          FROM sys.fn_get_audit_file(@FilePattern, DEFAULT, DEFAULT) AS f
                          LEFT JOIN (SELECT action_id, name = MIN(name) FROM sys.dm_audit_actions GROUP BY action_id) AS da ON da.action_id = f.action_id
                         WHERE f.event_time >= @StartTimeUtc
                        SET @AuditsRead = @AuditsRead + 1
                    END TRY
                    BEGIN CATCH
                        SET @ErrMsg = ERROR_MESSAGE()
                        SET @FilePattern = @LogFilePath
                        IF RIGHT(@FilePattern, 1) NOT IN (N'\', N'/')
                            SET @FilePattern = @FilePattern + CASE WHEN CHARINDEX(N'/', @FilePattern) > 0 AND CHARINDEX(N'\', @FilePattern) = 0 THEN N'/' ELSE N'\' END
                        SET @FilePattern = @FilePattern + N'*'
                        BEGIN TRY
                            INSERT INTO #AuditEvents (AuditName, EventTimeUtc, EventTimeLocal, ActionID, ActionName, Succeeded, ClassType, ServerPrincipalName, SessionServerPrincipalName, DatabasePrincipalName, TargetServerPrincipalName, TargetDatabasePrincipalName, DatabaseName, SchemaName, ObjectName, StatementText, ClientIP, HostName, ApplicationName)
                            SELECT @AuditName, CONVERT(datetime2(0), f.event_time), DATEADD(MINUTE, @UtcOffsetMinutes, CONVERT(datetime, f.event_time)), RTRIM(f.action_id), da.name, f.succeeded, f.class_type, CONVERT(nvarchar(256), f.server_principal_name), CONVERT(nvarchar(256), f.session_server_principal_name), CONVERT(nvarchar(256), f.database_principal_name), CONVERT(nvarchar(256), f.target_server_principal_name), CONVERT(nvarchar(256), f.target_database_principal_name), CONVERT(nvarchar(256), f.database_name), CONVERT(nvarchar(256), f.schema_name), CONVERT(nvarchar(256), f.object_name), CONVERT(nvarchar(4000), f.statement), CONVERT(nvarchar(128), f.client_ip), CONVERT(nvarchar(128), f.host_name), CONVERT(nvarchar(128), f.application_name)
                              FROM sys.fn_get_audit_file(@FilePattern, DEFAULT, DEFAULT) AS f
                              LEFT JOIN (SELECT action_id, name = MIN(name) FROM sys.dm_audit_actions GROUP BY action_id) AS da ON da.action_id = f.action_id
                             WHERE f.event_time >= @StartTimeUtc
                            SET @AuditsRead = @AuditsRead + 1
                        END TRY
                        BEGIN CATCH
                            SET @AuditsFailed = @AuditsFailed + 1
                            SET @Notes = LEFT(@Notes + N' Could not read audit ' + @AuditName + N'. ' + ERROR_MESSAGE() + N' First error: ' + @ErrMsg, 1000)
                        END CATCH
                    END CATCH
                END
            END
            SELECT @EventsExamined = COUNT(*) FROM #AuditEvents
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                MAX(a.EventTimeLocal),
                CASE WHEN COUNT(*) >= (@FailedLoginThreshold * 5) THEN 'Critical' ELSE 'High' END,
                N'Failed Login Burst',
                N'SQL Server File Audits',
                COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')),
                NULL,
                COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N'')),
                N'Failed logins: ' + CONVERT(nvarchar(11), COUNT(*))
                    + N' for ' + ISNULL(COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')), N'(unknown)')
                    + N' from ' + ISNULL(COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N'')), N'(unknown)')
                    + N' between ' + CONVERT(varchar(19), MIN(a.EventTimeLocal), 120)
                    + N' and ' + CONVERT(varchar(19), MAX(a.EventTimeLocal), 120) + N'.',
                1
            FROM #AuditEvents AS a
            WHERE a.ActionID IN ('LGIF', 'LGFL')
            GROUP BY COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')), COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N''))
            HAVING COUNT(*) >= @FailedLoginThreshold
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                MAX(a.EventTimeLocal),
                'High',
                N'Login Volume Spike',
                N'SQL Server File Audits',
                COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')),
                NULL,
                COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N'')),
                N'Successful logins: ' + CONVERT(nvarchar(11), COUNT(*))
                    + N' for ' + ISNULL(COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')), N'(unknown)')
                    + N' from ' + ISNULL(COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N'')), N'(unknown)')
                    + N' between ' + CONVERT(varchar(19), MIN(a.EventTimeLocal), 120)
                    + N' and ' + CONVERT(varchar(19), MAX(a.EventTimeLocal), 120) + N'.',
                1
            FROM #AuditEvents AS a
            WHERE a.ActionID = 'LGIS'
            GROUP BY COALESCE(NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N'')), COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N''))
            HAVING COUNT(*) >= @LoginBurstThreshold
            INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
            SELECT
                a.EventTimeLocal,
                CASE
                    WHEN a.ActionID = 'ALTR' THEN 'Critical'
                    WHEN a.ActionID = 'AUSC' AND (ISNULL(a.StatementText, N'') LIKE N'%STATE%OFF%' OR a.Succeeded = 0) THEN 'Critical'
                    WHEN a.ActionID = 'AUSC' THEN 'Info'
                    WHEN ISNULL(a.ObjectName, N'') IN (N'sysadmin', N'securityadmin', N'serveradmin', N'db_owner', N'db_securityadmin') THEN 'Critical'
                    WHEN a.ActionID IN ('PWCH', 'PWC', 'PWCG') OR ISNULL(a.ActionName, N'') LIKE N'%PASSWORD%' THEN 'Critical'
                    WHEN a.Succeeded = 0 AND a.ActionID NOT IN ('LGIF', 'LGFL', 'LGIS') THEN 'High'
                    WHEN a.ActionID IN ('ADSP', 'ADDP', 'APRL', 'DPRL', 'G', 'D', 'R', 'CR', 'AL', 'DR') THEN 'High'
                    ELSE 'Medium'
                END,
                CASE
                    WHEN a.ActionID IN ('LGIF', 'LGFL') THEN N'Login Failed'
                    WHEN a.ActionID IN ('ADSP', 'ADDP', 'APRL', 'DPRL') THEN N'Role Membership Change'
                    WHEN a.ActionID IN ('G', 'D', 'R') THEN N'Permission Change'
                    WHEN a.ActionID IN ('AUSC', 'ALTR') THEN N'Trace or Audit Tampering'
                    WHEN a.ActionID IN ('PWCH', 'PWC', 'PWCG') OR ISNULL(a.ActionName, N'') LIKE N'%PASSWORD%' THEN N'Login Change'
                    WHEN a.ActionID IN ('CR', 'AL', 'DR') THEN N'Principal or Object Change'
                    ELSE ISNULL(a.ActionName, N'Audit Event')
                END,
                N'SQL Server File Audits',
                COALESCE(NULLIF(a.TargetServerPrincipalName, N''), NULLIF(a.ServerPrincipalName, N''), NULLIF(a.SessionServerPrincipalName, N''), NULLIF(a.TargetDatabasePrincipalName, N'')),
                NULLIF(a.DatabaseName, N''),
                COALESCE(NULLIF(a.ClientIP, N''), NULLIF(a.HostName, N'')),
                LEFT(
                    ISNULL(a.AuditName, N'Audit') + N': ' + ISNULL(a.ActionName, a.ActionID)
                    + CASE WHEN a.Succeeded = 0 THEN N'; succeeded=0' ELSE N'' END
                    + CASE WHEN NULLIF(a.ObjectName, N'') IS NOT NULL THEN N'; Object=' + a.ObjectName ELSE N'' END
                    + CASE WHEN NULLIF(a.TargetServerPrincipalName, N'') IS NOT NULL THEN N'; TargetLogin=' + a.TargetServerPrincipalName ELSE N'' END
                    + CASE WHEN NULLIF(a.StatementText, N'') IS NOT NULL THEN N'; ' + a.StatementText ELSE N'' END
                , 2000),
                0
            FROM #AuditEvents AS a
            WHERE a.ActionID IN ('LGIF', 'LGFL', 'G', 'D', 'R', 'ADDP', 'ADSP', 'APRL', 'DPRL', 'AUSC', 'ALTR', 'PWCH', 'PWC', 'PWCG')
               OR (a.ActionID IN ('CR', 'AL', 'DR') AND (a.ClassType IN ('LX', 'SL', 'WL', 'US', 'RL', 'SR', 'AL') OR ISNULL(a.StatementText, N'') LIKE N'%LOGIN%' OR ISNULL(a.StatementText, N'') LIKE N'%USER%' OR ISNULL(a.StatementText, N'') LIKE N'%ROLE%'))
               OR ISNULL(a.ActionName, N'') LIKE N'%PASSWORD%'
               OR ISNULL(a.ActionName, N'') LIKE N'%ROLE%'
               OR (a.Succeeded = 0 AND a.ActionID NOT IN ('LGIS', 'LGO'))
            IF @LevelNorm <> 'detailed'
            BEGIN
                DELETE FROM #Findings
                 WHERE Source = N'SQL Server File Audits'
                   AND Category = N'Login Failed'
                   AND IsAggregate = 0
                IF EXISTS (SELECT 1 FROM #AuditEvents WHERE ActionID IN ('LGIF', 'LGFL'))
                   AND NOT EXISTS (SELECT 1 FROM #Findings WHERE Source = N'SQL Server File Audits' AND Category = N'Failed Login Burst')
                BEGIN
                    INSERT INTO #Findings (EventTime, Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP, Detail, IsAggregate)
                    SELECT MAX(a.EventTimeLocal), 'Medium', N'Login Failed', N'SQL Server File Audits', NULL, NULL, NULL,
                        N'Failed logins in the lookback window: ' + CONVERT(nvarchar(11), COUNT(*))
                        + N'. None reached @FailedLoginThreshold = ' + CONVERT(nvarchar(11), @FailedLoginThreshold) + N'.',
                        1
                    FROM #AuditEvents AS a
                    WHERE a.ActionID IN ('LGIF', 'LGFL')
                END
            END
            SET @Notes = N'File audits found: ' + CONVERT(nvarchar(11), @AuditsFound)
                + N'. Read: ' + CONVERT(nvarchar(11), @AuditsRead)
                + N'. Failed: ' + CONVERT(nvarchar(11), @AuditsFailed) + N'.'
                + ISNULL(N' ' + NULLIF(@Notes, N''), N'')
            IF @AuditsRead = 0 AND @AuditsFailed > 0 SET @Status = 'Unavailable'
            ELSE IF @AuditsFailed > 0 SET @Status = 'Partial'
        END
    END TRY
    BEGIN CATCH
        SET @Status = 'Unavailable'
        SET @Notes = N'Could not list or read server file audits. CONTROL SERVER is required on SQL Server 2019. ' + ERROR_MESSAGE()
        SET @EventsExamined = 0
    END CATCH
    SET @FindingsAfter = (SELECT COUNT(*) FROM #Findings)
    INSERT INTO #Sources (Source, Status, EventsExamined, FindingsCount, Notes)
    VALUES (N'SQL Server File Audits', @Status, ISNULL(@EventsExamined, 0), @FindingsAfter - @FindingsBefore, NULLIF(@Notes, N''))
END

---------------------------------------------------------------------
-- Result sets                                                     --
---------------------------------------------------------------------
SELECT
    Source,
    Status,
    EventsExamined,
    FindingsCount,
    Notes
  FROM #Sources
 ORDER BY SourceID
SELECT
    Severity,
    Category,
    Source,
    FindingCount = COUNT(*),
    FirstSeen = MIN(EventTime),
    LastSeen = MAX(EventTime),
    SampleDetail = MIN(Detail)
  FROM #Findings
 GROUP BY Severity, Category, Source
 ORDER BY
    CASE Severity WHEN 'Critical' THEN 1 WHEN 'High' THEN 2 WHEN 'Medium' THEN 3 ELSE 4 END,
    Category,
    Source
IF @LevelNorm = 'detailed'
BEGIN
    SELECT
        EventTime,
        Severity,
        Category,
        Source,
        PrincipalName,
        DatabaseName,
        ClientHostOrIP,
        Detail
      FROM #Findings
     ORDER BY
        CASE Severity WHEN 'Critical' THEN 1 WHEN 'High' THEN 2 WHEN 'Medium' THEN 3 ELSE 4 END,
        EventTime DESC,
        FindingID DESC
END
ELSE
BEGIN
    SELECT
        EventTime = MAX(EventTime),
        Severity,
        Category,
        Source,
        PrincipalName,
        DatabaseName,
        ClientHostOrIP,
        Detail = MIN(Detail)
      FROM #Findings
     GROUP BY Severity, Category, Source, PrincipalName, DatabaseName, ClientHostOrIP
     ORDER BY
        CASE Severity WHEN 'Critical' THEN 1 WHEN 'High' THEN 2 WHEN 'Medium' THEN 3 ELSE 4 END,
        MAX(EventTime) DESC
END
GO

PRINT 'Procedure created successfully.'
GO
