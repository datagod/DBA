/*
  ShowLoginActivity.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin';
    EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @Days = 7;
    EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @StartDate = '20261201', @EndDate = '20261228';
    EXEC dbo.ShowLoginActivity @LoginName = N'DOMAIN\SomeLogin', @Days = 30, @Level = 'detailed', @TopN = 200;
    EXEC dbo.ShowLoginActivity @LoginName = N'SomeLogin', @Days = 0, @IncludeOrphanedFiles = 1;

  Searches every reachable SQL Server login-evidence source for one login
  name and lists the time, login name, and source of each match, plus
  outcome, host, application, database, and detail when the source has
  them. Sources are the default / black-box / file traces, server file
  audits, Extended Events (event_file and ring_buffer, including
  system_health and telemetry_xevents), SQL Server and SQL Agent error
  logs, live sessions and connections, login security metadata, OS
  connectivity and security ring buffers, and leftover .trc / .xel /
  .sqlaudit files in the instance log folder.

  A source that is disabled, empty, or not readable is recorded in the
  second result set and skipped. The procedure still returns both result
  sets. The default window is the last 7 days. @StartDate / @EndDate set
  an explicit local-time range and override @Days. @Days = 0 keeps every
  retained event. @IncludeOrphanedFiles = 1 also scans leftover log-folder
  files. @Level = 'default' returns login, logout, failed-login, and
  account-activity evidence. @Level = 'detailed' also returns other
  matching trace, audit, and Extended Events rows for that login.
  Windows names match either DOMAIN\login or the login suffix. Matching
  is case-insensitive. The source summary reports the active date window
  and elapsed seconds for each source.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.ShowLoginActivity') IS NOT NULL
BEGIN
    PRINT 'Dropping: ShowLoginActivity'
    DROP PROCEDURE dbo.ShowLoginActivity
END
GO

PRINT 'Creating: ShowLoginActivity'
GO

CREATE PROCEDURE dbo.ShowLoginActivity
(
    @LoginName             sysname,
    @Days                  int          = 7,
    @StartDate             datetime2(0) = NULL,
    @EndDate               datetime2(0) = NULL,
    @Level                 varchar(20)  = 'default',
    @TopN                  int          = 500,
    @MaxLogArchives        int          = 6,
    @IncludeOrphanedFiles  bit          = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 28, 2026
-- Author:       William McEvoy
-- Description:  Searches traces, audits, Extended Events, error logs, live DMVs, login metadata,
--               ring buffers, and leftover log-folder files for proof of logins for @LoginName.
--               Result set 1 lists time, login name, source, and context. Result set 2 lists
--               each source, match count, date window, elapsed seconds, and skip or error notes.
--               Missing permissions or disabled sources are noted; the procedure still succeeds.
--               Requires SQL Server 2019 or later.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Default the scan to 7 days, add @StartDate / @EndDate, push date and login
--               filters into every source, skip leftover log-folder files unless requested,
--               and report per-source elapsed seconds.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET XACT_ABORT OFF

---------------------------------------------------------------------
-- Locals                                                          --
---------------------------------------------------------------------
DECLARE
    @MajorVersion          tinyint,
    @ProductVersion        varchar(30),
    @LevelNorm             varchar(20),
    @LoginNameLower        nvarchar(256),
    @LoginLike             nvarchar(256),
    @LoginHasDomain        bit,
    @StartTime             datetime2(0),
    @EndTime               datetime2(0),
    @StartTimeUtc          datetime2(0),
    @EndTimeUtc            datetime2(0),
    @UtcOffsetMinutes      int,
    @SourceStarted         datetime2(7),
    @ElapsedSeconds        decimal(10, 3),
    @RowLimit              int,
    @ArchiveNo             int,
    @ArchiveMax            int,
    @EventsExamined        int,
    @MatchesBefore         int,
    @MatchesAfter          int,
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
    @BasePath              nvarchar(260),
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
    @UseDefaultFiles       bit,
    @ChainOpened           bit,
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
    @SessionName           sysname,
    @XePattern             nvarchar(400),
    @SessionsFound         int,
    @SessionsRead          int,
    @SessionsFailed        int,
    @ErrorLogFile          nvarchar(260),
    @LogDirectory          nvarchar(260),
    @CanEnumerate          bit,
    @MatchLogin            nvarchar(256),
    @BadPasswordTime       datetime,
    @LockoutTime           datetime,
    @PasswordLastSetTime   datetime,
    @BadPasswordCount      int,
    @IsLocked              int,
    @IsExpired             int,
    @PrincipalCreate       datetime,
    @PrincipalModify       datetime,
    @PrincipalType         nvarchar(60),
    @PrincipalDisabled     bit,
    @LoginExists           bit

---------------------------------------------------------------------
-- Version: SQL Server 2019 (15.x) or later                        --
---------------------------------------------------------------------
SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint, LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('ShowLoginActivity requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

---------------------------------------------------------------------
-- Parameters                                                      --
---------------------------------------------------------------------
SET @LoginName = NULLIF(LTRIM(RTRIM(@LoginName)), N'')
IF @LoginName IS NULL
BEGIN
    RAISERROR('@LoginName is required. Pass the SQL Server or Windows login to search for.', 16, 1)
    RETURN
END
IF @Level IS NULL SET @Level = 'default'
IF @TopN IS NULL SET @TopN = 500
IF @MaxLogArchives IS NULL SET @MaxLogArchives = 6
IF @Days IS NULL SET @Days = 7
IF @IncludeOrphanedFiles IS NULL SET @IncludeOrphanedFiles = 0
IF @Days < 0
BEGIN
    RAISERROR('@Days must be 0 (every retained event) or a lookback of 1 or greater. The default is 7.', 16, 1)
    RETURN
END
IF @Days > 3650 SET @Days = 3650
IF @TopN < 0
BEGIN
    RAISERROR('@TopN must be 0 (every matching event) or a positive row limit.', 16, 1)
    RETURN
END
IF @MaxLogArchives < 1 SET @MaxLogArchives = 1
IF @MaxLogArchives > 99 SET @MaxLogArchives = 99
SET @LevelNorm = LOWER(LTRIM(RTRIM(@Level)))
IF @LevelNorm NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    RETURN
END
IF @StartDate IS NOT NULL AND @EndDate IS NOT NULL AND @StartDate > @EndDate
BEGIN
    RAISERROR('@StartDate must be less than or equal to @EndDate.', 16, 1)
    RETURN
END

SET @LoginNameLower = LOWER(@LoginName)
SET @LoginLike = REPLACE(REPLACE(REPLACE(@LoginName, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]')
SET @LoginHasDomain = CASE WHEN CHARINDEX(N'\', @LoginName) > 0 THEN 1 ELSE 0 END
SET @UtcOffsetMinutes = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME())
IF @EndDate IS NOT NULL
    SET @EndTime = @EndDate
ELSE
    SET @EndTime = CONVERT(datetime2(0), SYSDATETIME())
IF @StartDate IS NOT NULL
    SET @StartTime = @StartDate
ELSE IF @Days = 0
    SET @StartTime = NULL
ELSE
    SET @StartTime = DATEADD(DAY, -@Days, @EndTime)
IF @StartTime IS NOT NULL AND @StartTime > @EndTime
BEGIN
    RAISERROR('The resolved start of the date window is after the end of the date window.', 16, 1)
    RETURN
END
IF @StartTime IS NULL
    SET @StartTimeUtc = NULL
ELSE
    SET @StartTimeUtc = DATEADD(MINUTE, -@UtcOffsetMinutes, CONVERT(datetime2(0), @StartTime))
IF @EndDate IS NULL
    SET @EndTimeUtc = SYSUTCDATETIME()
ELSE
    SET @EndTimeUtc = DATEADD(MINUTE, -@UtcOffsetMinutes, CONVERT(datetime2(0), @EndTime))
SET @ArchiveMax = @MaxLogArchives - 1
IF @TopN = 0
    SET @RowLimit = 2147483647
ELSE
    SET @RowLimit = @TopN

---------------------------------------------------------------------
-- Work tables                                                     --
---------------------------------------------------------------------
IF OBJECT_ID('tempdb..#Sources') IS NOT NULL DROP TABLE #Sources
IF OBJECT_ID('tempdb..#Activity') IS NOT NULL DROP TABLE #Activity
IF OBJECT_ID('tempdb..#ErrorLog') IS NOT NULL DROP TABLE #ErrorLog
IF OBJECT_ID('tempdb..#ErrorLogRaw') IS NOT NULL DROP TABLE #ErrorLogRaw
IF OBJECT_ID('tempdb..#Candidates') IS NOT NULL DROP TABLE #Candidates
IF OBJECT_ID('tempdb..#TraceFiles') IS NOT NULL DROP TABLE #TraceFiles
IF OBJECT_ID('tempdb..#LoadedFiles') IS NOT NULL DROP TABLE #LoadedFiles
IF OBJECT_ID('tempdb..#AuditFiles') IS NOT NULL DROP TABLE #AuditFiles
IF OBJECT_ID('tempdb..#XeSessions') IS NOT NULL DROP TABLE #XeSessions
IF OBJECT_ID('tempdb..#XeFiles') IS NOT NULL DROP TABLE #XeFiles
IF OBJECT_ID('tempdb..#XeReadFiles') IS NOT NULL DROP TABLE #XeReadFiles
IF OBJECT_ID('tempdb..#DiskFiles') IS NOT NULL DROP TABLE #DiskFiles

CREATE TABLE #Sources
(
    SourceID        int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    Source          nvarchar(80)   NOT NULL,
    Status          varchar(20)    NOT NULL,
    EventsExamined  int            NOT NULL,
    MatchCount      int            NOT NULL,
    WindowStart     datetime2(0)   NULL,
    WindowEnd       datetime2(0)   NULL,
    ElapsedSeconds  decimal(10, 3) NOT NULL,
    Notes           nvarchar(1000) NULL
)
CREATE TABLE #Activity
(
    ActivityID       int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    EventTime        datetime2(0)   NULL,
    EventTimeUtc     datetime2(0)   NULL,
    LoginName        nvarchar(256)  NULL,
    Source           nvarchar(80)   NOT NULL,
    EventType        nvarchar(80)   NULL,
    Outcome          nvarchar(40)   NULL,
    HostName         nvarchar(256)  NULL,
    ApplicationName  nvarchar(256)  NULL,
    DatabaseName     nvarchar(256)  NULL,
    ClientAddress    nvarchar(128)  NULL,
    SessionId        int            NULL,
    Detail           nvarchar(2000) NULL,
    SourceFile       nvarchar(400)  NULL
)
CREATE TABLE #ErrorLog
(
    RowID        int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    ArchiveNo    int            NOT NULL,
    LogType      tinyint        NOT NULL,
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
    FileID          int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID         int           NULL,
    FilePath        nvarchar(260) NOT NULL,
    BasePath        nvarchar(260) NOT NULL,
    UseDefault      bit           NOT NULL,
    IsActiveFile    bit           NOT NULL,
    TraceRole       nvarchar(20)  NOT NULL
)
CREATE TABLE #LoadedFiles
(
    TraceID  int           NULL,
    FilePath nvarchar(400) NOT NULL
)
CREATE TABLE #AuditFiles
(
    AuditRowID   int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    AuditID      int            NULL,
    AuditName    sysname        NOT NULL,
    IsEnabled    bit            NOT NULL,
    LogFilePath  nvarchar(260)  NULL,
    LogFileName  nvarchar(260)  NULL,
    FilePattern  nvarchar(260)  NULL
)
CREATE TABLE #XeSessions
(
    SessionRowID  int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    SessionName   sysname        NOT NULL,
    IsRunning     bit            NOT NULL
)
CREATE TABLE #XeFiles
(
    FileRowID     int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    SessionName   sysname        NOT NULL,
    FilePattern   nvarchar(400)  NOT NULL
)
CREATE TABLE #XeReadFiles
(
    FileRowID     int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    SessionName   sysname        NOT NULL,
    FilePath      nvarchar(400)  NOT NULL
)
CREATE TABLE #DiskFiles
(
    FileRowID      int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    FileKind       varchar(10)    NOT NULL,
    FullFilePath   nvarchar(400)  NOT NULL,
    LastWriteTime  datetime       NULL
)

---------------------------------------------------------------------
-- Login security metadata                                         --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N''
SET @Status = 'Scanned'
SET @LoginExists = 0
BEGIN TRY
    SELECT TOP (1)
        @LoginExists = 1,
        @PrincipalType = p.type_desc,
        @PrincipalDisabled = p.is_disabled,
        @PrincipalCreate = p.create_date,
        @PrincipalModify = p.modify_date
      FROM sys.server_principals AS p
     WHERE p.name = @LoginName
        OR LOWER(p.name) = @LoginNameLower
        OR (
                @LoginHasDomain = 0
            AND CHARINDEX(N'\', p.name) > 0
            AND LOWER(SUBSTRING(p.name, CHARINDEX(N'\', p.name) + 1, 256)) = @LoginNameLower
           )
     ORDER BY CASE WHEN p.name = @LoginName THEN 0 WHEN LOWER(p.name) = @LoginNameLower THEN 1 ELSE 2 END, p.name

    IF @LoginExists = 0
    BEGIN
        SET @Status = 'Scanned'
        SET @Notes = N'No matching row in sys.server_principals. Failed-login evidence can still exist for a missing login.'
        SET @EventsExamined = 0
    END
    ELSE
    BEGIN
        SET @EventsExamined = 1
        SET @MatchLogin = @LoginName
        SELECT TOP (1) @MatchLogin = p.name
          FROM sys.server_principals AS p
         WHERE p.name = @LoginName
            OR LOWER(p.name) = @LoginNameLower
            OR (
                    @LoginHasDomain = 0
                AND CHARINDEX(N'\', p.name) > 0
                AND LOWER(SUBSTRING(p.name, CHARINDEX(N'\', p.name) + 1, 256)) = @LoginNameLower
               )
         ORDER BY CASE WHEN p.name = @LoginName THEN 0 WHEN LOWER(p.name) = @LoginNameLower THEN 1 ELSE 2 END, p.name

        IF @PrincipalCreate IS NOT NULL
           AND (@StartTime IS NULL OR @PrincipalCreate >= @StartTime)
           AND @PrincipalCreate <= @EndTime
        BEGIN
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            VALUES (
                CONVERT(datetime2(0), @PrincipalCreate),
                NULL,
                @MatchLogin,
                N'Login Security Metadata',
                N'Login created',
                N'Metadata',
                NULL, NULL, NULL, NULL, NULL,
                N'sys.server_principals.create_date. Type=' + ISNULL(@PrincipalType, N'')
                    + N'; disabled=' + CONVERT(nvarchar(1), ISNULL(@PrincipalDisabled, 0)) + N'.',
                N'sys.server_principals'
            )
        END

        IF @PrincipalModify IS NOT NULL
           AND (@PrincipalCreate IS NULL OR @PrincipalModify <> @PrincipalCreate)
           AND (@StartTime IS NULL OR @PrincipalModify >= @StartTime)
           AND @PrincipalModify <= @EndTime
        BEGIN
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            VALUES (
                CONVERT(datetime2(0), @PrincipalModify),
                NULL,
                @MatchLogin,
                N'Login Security Metadata',
                N'Login modified',
                N'Metadata',
                NULL, NULL, NULL, NULL, NULL,
                N'sys.server_principals.modify_date. Type=' + ISNULL(@PrincipalType, N'')
                    + N'; disabled=' + CONVERT(nvarchar(1), ISNULL(@PrincipalDisabled, 0)) + N'.',
                N'sys.server_principals'
            )
        END

        BEGIN TRY
            SET @BadPasswordTime = TRY_CONVERT(datetime, LOGINPROPERTY(@MatchLogin, 'BadPasswordTime'))
            SET @LockoutTime = TRY_CONVERT(datetime, LOGINPROPERTY(@MatchLogin, 'LockoutTime'))
            SET @PasswordLastSetTime = TRY_CONVERT(datetime, LOGINPROPERTY(@MatchLogin, 'PasswordLastSetTime'))
            IF @BadPasswordTime IS NOT NULL AND @BadPasswordTime <= CONVERT(datetime, '19000101', 112)
                SET @BadPasswordTime = NULL
            IF @LockoutTime IS NOT NULL AND @LockoutTime <= CONVERT(datetime, '19000101', 112)
                SET @LockoutTime = NULL
            IF @PasswordLastSetTime IS NOT NULL AND @PasswordLastSetTime <= CONVERT(datetime, '19000101', 112)
                SET @PasswordLastSetTime = NULL
            SET @BadPasswordCount = TRY_CONVERT(int, LOGINPROPERTY(@MatchLogin, 'BadPasswordCount'))
            SET @IsLocked = TRY_CONVERT(int, LOGINPROPERTY(@MatchLogin, 'IsLocked'))
            SET @IsExpired = TRY_CONVERT(int, LOGINPROPERTY(@MatchLogin, 'IsExpired'))
        END TRY
        BEGIN CATCH
            SET @Notes = N'LOGINPROPERTY could not be read. ' + ERROR_MESSAGE()
            SET @BadPasswordTime = NULL
            SET @LockoutTime = NULL
            SET @PasswordLastSetTime = NULL
        END CATCH

        IF @BadPasswordTime IS NOT NULL
           AND (@StartTime IS NULL OR @BadPasswordTime >= @StartTime)
           AND @BadPasswordTime <= @EndTime
        BEGIN
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            VALUES (
                CONVERT(datetime2(0), @BadPasswordTime),
                NULL,
                @MatchLogin,
                N'Login Security Metadata',
                N'Bad password',
                N'Failed login metadata',
                NULL, NULL, NULL, NULL, NULL,
                N'LOGINPROPERTY BadPasswordTime. Proof of a failed SQL login attempt. BadPasswordCount='
                    + ISNULL(CONVERT(nvarchar(11), @BadPasswordCount), N'NULL')
                    + N'; IsLocked=' + ISNULL(CONVERT(nvarchar(11), @IsLocked), N'NULL') + N'.',
                N'LOGINPROPERTY'
            )
        END

        IF @LockoutTime IS NOT NULL
           AND (@StartTime IS NULL OR @LockoutTime >= @StartTime)
           AND @LockoutTime <= @EndTime
        BEGIN
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            VALUES (
                CONVERT(datetime2(0), @LockoutTime),
                NULL,
                @MatchLogin,
                N'Login Security Metadata',
                N'Lockout',
                N'Failed login metadata',
                NULL, NULL, NULL, NULL, NULL,
                N'LOGINPROPERTY LockoutTime. Proof of account lockout after failed logins. IsLocked='
                    + ISNULL(CONVERT(nvarchar(11), @IsLocked), N'NULL') + N'.',
                N'LOGINPROPERTY'
            )
        END

        IF @PasswordLastSetTime IS NOT NULL
           AND (@StartTime IS NULL OR @PasswordLastSetTime >= @StartTime)
           AND @PasswordLastSetTime <= @EndTime
        BEGIN
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            VALUES (
                CONVERT(datetime2(0), @PasswordLastSetTime),
                NULL,
                @MatchLogin,
                N'Login Security Metadata',
                N'Password last set',
                N'Account activity metadata',
                NULL, NULL, NULL, NULL, NULL,
                N'LOGINPROPERTY PasswordLastSetTime. Account activity, not a session login. IsExpired='
                    + ISNULL(CONVERT(nvarchar(11), @IsExpired), N'NULL') + N'.',
                N'LOGINPROPERTY'
            )
        END

        SET @Notes = N'Principal ' + @MatchLogin + N' (' + ISNULL(@PrincipalType, N'') + N').'
            + CASE WHEN @BadPasswordTime IS NULL THEN N' BadPasswordTime is NULL.' ELSE N'' END
            + CASE WHEN @LockoutTime IS NULL THEN N' LockoutTime is NULL.' ELSE N'' END
            + CASE WHEN @PasswordLastSetTime IS NULL THEN N' PasswordLastSetTime is NULL.' ELSE N'' END
            + ISNULL(N' ' + NULLIF(@Notes, N''), N'')
    END
END TRY
BEGIN CATCH
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not read login security metadata. ' + ERROR_MESSAGE()
    SET @EventsExamined = 0
END CATCH
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'Login Security Metadata', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- Active sessions and connections                                 --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N''
SET @Status = 'Scanned'
BEGIN TRY
    SELECT @EventsExamined = COUNT(*)
      FROM sys.dm_exec_sessions AS s
     WHERE s.is_user_process = 1

    INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
    SELECT
        CONVERT(datetime2(0), s.login_time),
        NULL,
        COALESCE(NULLIF(s.login_name, N''), NULLIF(s.original_login_name, N'')),
        N'Active Sessions',
        N'Session login',
        N'Connected',
        NULLIF(s.host_name, N''),
        NULLIF(s.program_name, N''),
        DB_NAME(s.database_id),
        NULLIF(c.client_net_address, N''),
        s.session_id,
        N'sys.dm_exec_sessions.login_time. status=' + ISNULL(s.status, N'')
            + N'; original_login=' + ISNULL(s.original_login_name, N'')
            + CASE WHEN c.auth_scheme IS NOT NULL THEN N'; auth=' + c.auth_scheme ELSE N'' END
            + CASE WHEN c.connect_time IS NOT NULL THEN N'; connect_time=' + CONVERT(varchar(19), c.connect_time, 120) ELSE N'' END
            + N'.',
        N'sys.dm_exec_sessions'
      FROM sys.dm_exec_sessions AS s
     OUTER APPLY
     (
        SELECT TOP (1)
            c.client_net_address,
            c.connect_time,
            c.auth_scheme
          FROM sys.dm_exec_connections AS c
         WHERE c.session_id = s.session_id
         ORDER BY c.connect_time DESC
     ) AS c
     WHERE s.is_user_process = 1
       AND (
                LOWER(ISNULL(s.login_name, N'')) = @LoginNameLower
             OR LOWER(ISNULL(s.original_login_name, N'')) = @LoginNameLower
             OR (
                    @LoginHasDomain = 0
                AND CHARINDEX(N'\', ISNULL(s.login_name, N'')) > 0
                AND LOWER(SUBSTRING(s.login_name, CHARINDEX(N'\', s.login_name) + 1, 256)) = @LoginNameLower
                )
             OR (
                    @LoginHasDomain = 0
                AND CHARINDEX(N'\', ISNULL(s.original_login_name, N'')) > 0
                AND LOWER(SUBSTRING(s.original_login_name, CHARINDEX(N'\', s.original_login_name) + 1, 256)) = @LoginNameLower
                )
           )
       AND (@StartTime IS NULL OR s.login_time >= @StartTime)
       AND s.login_time <= @EndTime

    IF @LevelNorm = 'detailed'
    BEGIN
        INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
        SELECT
            CONVERT(datetime2(0), s.last_request_start_time),
            NULL,
            COALESCE(NULLIF(s.login_name, N''), NULLIF(s.original_login_name, N'')),
            N'Active Sessions',
            N'Last request',
            N'Session activity',
            NULLIF(s.host_name, N''),
            NULLIF(s.program_name, N''),
            DB_NAME(s.database_id),
            NULLIF(c.client_net_address, N''),
            s.session_id,
            N'sys.dm_exec_sessions.last_request_start_time. This is current session activity, not a new login.',
            N'sys.dm_exec_sessions'
          FROM sys.dm_exec_sessions AS s
         OUTER APPLY
         (
            SELECT TOP (1)
                c.client_net_address
              FROM sys.dm_exec_connections AS c
             WHERE c.session_id = s.session_id
             ORDER BY c.connect_time DESC
         ) AS c
         WHERE s.is_user_process = 1
           AND (
                    LOWER(ISNULL(s.login_name, N'')) = @LoginNameLower
                 OR LOWER(ISNULL(s.original_login_name, N'')) = @LoginNameLower
                 OR (
                        @LoginHasDomain = 0
                    AND CHARINDEX(N'\', ISNULL(s.login_name, N'')) > 0
                    AND LOWER(SUBSTRING(s.login_name, CHARINDEX(N'\', s.login_name) + 1, 256)) = @LoginNameLower
                    )
                 OR (
                        @LoginHasDomain = 0
                    AND CHARINDEX(N'\', ISNULL(s.original_login_name, N'')) > 0
                    AND LOWER(SUBSTRING(s.original_login_name, CHARINDEX(N'\', s.original_login_name) + 1, 256)) = @LoginNameLower
                    )
               )
           AND s.last_request_start_time IS NOT NULL
           AND (@StartTime IS NULL OR s.last_request_start_time >= @StartTime)
           AND s.last_request_start_time <= @EndTime
    END

    SET @Notes = N'Live DMV snapshot. VIEW SERVER STATE is required to see other logins.'
END TRY
BEGIN CATCH
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not read sys.dm_exec_sessions / sys.dm_exec_connections. ' + ERROR_MESSAGE()
    SET @EventsExamined = 0
END CATCH
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'Active Sessions', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- SQL Server error log                                            --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N'Scanned SQL Server error log archives 0 through ' + CONVERT(nvarchar(11), @ArchiveMax)
    + N' with xp_readerrorlog date bounds'
    + CASE WHEN @StartTime IS NULL THEN N' (open start)' ELSE N' from ' + CONVERT(varchar(19), @StartTime, 120) END
    + N' through ' + CONVERT(varchar(19), @EndTime, 120) + N'.'
SET @Status = 'Scanned'
SET @ArchiveNo = 0
WHILE @ArchiveNo <= @ArchiveMax
BEGIN
    BEGIN TRY
        TRUNCATE TABLE #ErrorLogRaw
        INSERT INTO #ErrorLogRaw (LogDate, ProcessInfo, Text)
        EXEC sys.xp_readerrorlog @ArchiveNo, 1, N'Login failed for user', @LoginName, @StartTime, @EndTime, N'asc'
        INSERT INTO #ErrorLog (ArchiveNo, LogType, LogDate, ProcessInfo, Text)
        SELECT @ArchiveNo, 1, LogDate, ProcessInfo, Text FROM #ErrorLogRaw

        TRUNCATE TABLE #ErrorLogRaw
        INSERT INTO #ErrorLogRaw (LogDate, ProcessInfo, Text)
        EXEC sys.xp_readerrorlog @ArchiveNo, 1, N'Login succeeded for user', @LoginName, @StartTime, @EndTime, N'asc'
        INSERT INTO #ErrorLog (ArchiveNo, LogType, LogDate, ProcessInfo, Text)
        SELECT @ArchiveNo, 1, LogDate, ProcessInfo, Text FROM #ErrorLogRaw

        IF @LevelNorm = 'detailed'
        BEGIN
            TRUNCATE TABLE #ErrorLogRaw
            INSERT INTO #ErrorLogRaw (LogDate, ProcessInfo, Text)
            EXEC sys.xp_readerrorlog @ArchiveNo, 1, @LoginName, NULL, @StartTime, @EndTime, N'asc'
            INSERT INTO #ErrorLog (ArchiveNo, LogType, LogDate, ProcessInfo, Text)
            SELECT @ArchiveNo, 1, r.LogDate, r.ProcessInfo, r.Text
              FROM #ErrorLogRaw AS r
             WHERE NOT EXISTS (
                    SELECT 1
                      FROM #ErrorLog AS e
                     WHERE e.ArchiveNo = @ArchiveNo
                       AND e.LogType = 1
                       AND ISNULL(e.LogDate, '19000101') = ISNULL(r.LogDate, '19000101')
                       AND ISNULL(e.Text, N'') = ISNULL(r.Text, N'')
                   )
        END
    END TRY
    BEGIN CATCH
        SET @ErrMsg = ERROR_MESSAGE()
        IF @ArchiveNo = 0
        BEGIN
            SET @Status = 'Unavailable'
            SET @Notes = N'Could not read the current SQL Server error log. EXECUTE on xp_readerrorlog is required. ' + @ErrMsg
        END
        ELSE
        BEGIN
            IF @Status = 'Scanned' SET @Status = 'Partial'
            SET @Notes = LEFT(@Notes + N' Archive ' + CONVERT(nvarchar(11), @ArchiveNo) + N' was not readable.', 1000)
        END
    END CATCH
    SET @ArchiveNo = @ArchiveNo + 1
END
DELETE FROM #ErrorLog
 WHERE LogType = 1
   AND (LogDate IS NULL OR (@StartTime IS NOT NULL AND LogDate < @StartTime) OR LogDate > @EndTime)
SELECT @EventsExamined = COUNT(*) FROM #ErrorLog WHERE LogType = 1
IF @EventsExamined > 0 AND @Status = 'Unavailable'
    SET @Status = 'Partial'
IF @EventsExamined > 0 OR @Status IN ('Scanned', 'Partial')
BEGIN
    INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
    SELECT
        CONVERT(datetime2(0), e.LogDate),
        NULL,
        p.PrincipalName,
        N'SQL Server Error Log',
        CASE
            WHEN e.Text LIKE N'%Login succeeded for user%' THEN N'Login succeeded'
            WHEN e.Text LIKE N'%Login failed for user%' THEN N'Login failed'
            ELSE N'Error log mention'
        END,
        CASE
            WHEN e.Text LIKE N'%Login succeeded for user%' THEN N'Succeeded'
            WHEN e.Text LIKE N'%Login failed for user%' THEN N'Failed'
            ELSE N'Recorded'
        END,
        c.ClientHostOrIP,
        NULL,
        NULL,
        c.ClientHostOrIP,
        NULL,
        LEFT(e.Text, 2000),
        N'ERRORLOG archive ' + CONVERT(nvarchar(11), e.ArchiveNo)
      FROM #ErrorLog AS e
     CROSS APPLY (SELECT Quote1 = CHARINDEX(N'''', e.Text)) AS q1
     CROSS APPLY (SELECT Quote2 = CASE WHEN q1.Quote1 > 0 THEN CHARINDEX(N'''', e.Text, q1.Quote1 + 1) ELSE 0 END) AS q2
     CROSS APPLY (SELECT PrincipalName = CASE WHEN q2.Quote2 > q1.Quote1 THEN NULLIF(SUBSTRING(e.Text, q1.Quote1 + 1, q2.Quote2 - q1.Quote1 - 1), N'') ELSE NULL END) AS p
     CROSS APPLY (SELECT ClientPos = CHARINDEX(N'[CLIENT:', e.Text)) AS cp
     CROSS APPLY (SELECT ClientEnd = CASE WHEN cp.ClientPos > 0 THEN CHARINDEX(N']', e.Text, cp.ClientPos) ELSE 0 END) AS ce
     CROSS APPLY (SELECT ClientHostOrIP = CASE WHEN ce.ClientEnd > cp.ClientPos THEN NULLIF(LTRIM(RTRIM(SUBSTRING(e.Text, cp.ClientPos + 8, ce.ClientEnd - cp.ClientPos - 8))), N'') ELSE NULL END) AS c
     WHERE e.LogType = 1
       AND (
                e.Text LIKE N'%Login failed for user%'
             OR e.Text LIKE N'%Login succeeded for user%'
             OR @LevelNorm = 'detailed'
           )
       AND (
                LOWER(ISNULL(p.PrincipalName, N'')) = @LoginNameLower
             OR (
                    @LoginHasDomain = 0
                AND CHARINDEX(N'\', ISNULL(p.PrincipalName, N'')) > 0
                AND LOWER(SUBSTRING(p.PrincipalName, CHARINDEX(N'\', p.PrincipalName) + 1, 256)) = @LoginNameLower
                )
             OR (
                    p.PrincipalName IS NULL
                AND (
                        e.Text LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                     OR (
                            @LoginHasDomain = 0
                        AND e.Text LIKE N'%\' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                        )
                    )
                )
           )
    IF NOT EXISTS (SELECT 1 FROM #ErrorLog WHERE LogType = 1 AND Text LIKE N'%Login succeeded for user%')
        SET @Notes = @Notes + N' No successful-login messages were present; login auditing may be set to failed logins only.'
END
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'SQL Server Error Log', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- SQL Agent error log                                             --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N'Scanned SQL Agent error log archives 0 through ' + CONVERT(nvarchar(11), @ArchiveMax) + N'.'
SET @Status = 'Scanned'
SET @ArchiveNo = 0
WHILE @ArchiveNo <= @ArchiveMax
BEGIN
    BEGIN TRY
        TRUNCATE TABLE #ErrorLogRaw
        INSERT INTO #ErrorLogRaw (LogDate, ProcessInfo, Text)
        EXEC sys.xp_readerrorlog @ArchiveNo, 2, @LoginName, NULL, @StartTime, @EndTime, N'asc'
        INSERT INTO #ErrorLog (ArchiveNo, LogType, LogDate, ProcessInfo, Text)
        SELECT @ArchiveNo, 2, LogDate, ProcessInfo, Text FROM #ErrorLogRaw
    END TRY
    BEGIN CATCH
        SET @ErrMsg = ERROR_MESSAGE()
        IF @ArchiveNo = 0
        BEGIN
            SET @Status = 'Unavailable'
            SET @Notes = N'Could not read the current SQL Agent error log. ' + @ErrMsg
        END
        ELSE
        BEGIN
            IF @Status = 'Scanned' SET @Status = 'Partial'
            SET @Notes = LEFT(@Notes + N' Archive ' + CONVERT(nvarchar(11), @ArchiveNo) + N' was not readable.', 1000)
        END
    END CATCH
    SET @ArchiveNo = @ArchiveNo + 1
END
DELETE FROM #ErrorLog
 WHERE LogType = 2
   AND (LogDate IS NULL OR (@StartTime IS NOT NULL AND LogDate < @StartTime) OR LogDate > @EndTime)
SELECT @EventsExamined = COUNT(*) FROM #ErrorLog WHERE LogType = 2
IF @EventsExamined > 0 AND @Status = 'Unavailable'
    SET @Status = 'Partial'
IF @EventsExamined > 0 OR @Status IN ('Scanned', 'Partial')
BEGIN
    INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
    SELECT
        CONVERT(datetime2(0), e.LogDate),
        NULL,
        @LoginName,
        N'SQL Agent Error Log',
        N'Agent log mention',
        N'Recorded',
        NULL,
        N'SQLAgent',
        NULL,
        NULL,
        NULL,
        LEFT(e.Text, 2000),
        N'SQLAGENT archive ' + CONVERT(nvarchar(11), e.ArchiveNo)
      FROM #ErrorLog AS e
     WHERE e.LogType = 2
       AND (
                e.Text LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
             OR e.Text LIKE N'%' + REPLACE(REPLACE(REPLACE(@LoginName, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') + N'%'
           )
       AND (
                @LevelNorm = 'detailed'
             OR e.Text LIKE N'%login%'
             OR e.Text LIKE N'%Login%'
             OR e.Text LIKE N'%logon%'
           )
END
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'SQL Agent Error Log', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- Default trace / black box / stored file traces                  --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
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
    IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER TRACE'), 0) <> 1
       AND ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) <> 1
    BEGIN
        SET @Status = 'Unavailable'
        SET @Notes = N'ALTER TRACE is required to list sys.traces and read trace files.'
    END
    ELSE
    BEGIN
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
         WHERE t.is_rowset = 0
           AND NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(260), t.path))), N'') IS NOT NULL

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

        IF NOT EXISTS (SELECT 1 FROM #Candidates)
        BEGIN
            SET @Status = 'Not enabled'
            SET @Notes = N'No file trace with a path was found in sys.traces.'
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
                SELECT
                    @CurrentTraceID = TraceID,
                    @ActivePath = TracePath,
                    @MaxFiles = MaxFiles,
                    @IsRollover = IsRollover,
                    @IsDefault = IsDefault,
                    @IsBlackBox = IsBlackBox,
                    @TraceRole = TraceRole
                  FROM #Candidates
                 WHERE RowID = @RowID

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
                    BEGIN
                        SET @Sequence = TRY_CONVERT(int, @Suffix)
                        IF @Sequence IS NOT NULL
                            SET @BaseStem = LEFT(@Stem, LEN(@Stem) - @RevUs)
                    END
                END
                IF LEN(@BaseStem) = 0 SET @BaseStem = @Stem
                SET @BasePath = @Directory + @BaseStem + N'.trc'
                IF @IsDefault = 1 SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
                ELSE IF @IsBlackBox = 1 SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 2)
                ELSE IF @IsRollover = 1 OR @Sequence IS NOT NULL SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
                ELSE SET @FileWindow = 1
                IF @FileWindow > 256 SET @FileWindow = 256
                IF @FileWindow < 1 SET @FileWindow = 1

                INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, UseDefault, IsActiveFile, TraceRole)
                VALUES (@CurrentTraceID, @BasePath, @BasePath, 1, CASE WHEN LOWER(@BasePath) = LOWER(@ActivePath) THEN 1 ELSE 0 END, @TraceRole)

                IF LOWER(@BasePath) <> LOWER(@ActivePath)
                    INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, UseDefault, IsActiveFile, TraceRole)
                    VALUES (@CurrentTraceID, @ActivePath, @BasePath, 1, 1, @TraceRole)

                INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, UseDefault, IsActiveFile, TraceRole)
                VALUES (@CurrentTraceID, @ActivePath, @BasePath, 0, 1, @TraceRole)

                IF @Sequence IS NOT NULL AND @FileWindow > 1 AND LEN(@BaseStem) > 0
                BEGIN
                    SET @Lowest = @Sequence - @FileWindow + 1
                    IF @Lowest < 0 SET @Lowest = 0
                    SET @n = @Sequence
                    WHILE @n >= @Lowest
                    BEGIN
                        IF @n = 0 SET @Candidate = @Directory + @BaseStem + N'.trc'
                        ELSE SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'
                        IF NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE ISNULL(TraceID, -1) = @CurrentTraceID AND FilePath = @Candidate AND UseDefault = 0)
                            INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, UseDefault, IsActiveFile, TraceRole)
                            VALUES (@CurrentTraceID, @Candidate, @BasePath, 0, CASE WHEN LOWER(@Candidate) = LOWER(@ActivePath) THEN 1 ELSE 0 END, @TraceRole)
                        SET @n = @n - 1
                    END
                END
                ELSE IF @Sequence IS NULL AND (@IsBlackBox = 1 OR @IsRollover = 1 OR @IsDefault = 1) AND @FileWindow > 1 AND LEN(@BaseStem) > 0
                BEGIN
                    SET @n = 1
                    WHILE @n < @FileWindow
                    BEGIN
                        SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'
                        IF NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE ISNULL(TraceID, -1) = @CurrentTraceID AND FilePath = @Candidate AND UseDefault = 0)
                            INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, UseDefault, IsActiveFile, TraceRole)
                            VALUES (@CurrentTraceID, @Candidate, @BasePath, 0, 0, @TraceRole)
                        SET @n = @n + 1
                    END
                END
            END

            SET @FileID = 0
            SET @ChainOpened = 0
            SET @CurrentTraceID = NULL
            WHILE 1 = 1
            BEGIN
                SELECT @FileID = MIN(FileID) FROM #TraceFiles WHERE FileID > @FileID
                IF @FileID IS NULL BREAK
                SELECT
                    @CurrentTraceID = TraceID,
                    @CurrentFile = FilePath,
                    @BasePath = BasePath,
                    @UseDefaultFiles = UseDefault,
                    @IsActiveFile = IsActiveFile,
                    @TraceRole = TraceRole
                  FROM #TraceFiles
                 WHERE FileID = @FileID

                IF @FileID = (SELECT MIN(FileID) FROM #TraceFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1))
                    SET @ChainOpened = 0
                IF @ChainOpened = 1 CONTINUE
                IF EXISTS (SELECT 1 FROM #LoadedFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1) AND FilePath = @CurrentFile)
                    CONTINUE

                BEGIN TRY
                    IF @UseDefaultFiles = 1
                    BEGIN
                        INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                        SELECT
                            CONVERT(datetime2(0), COALESCE(tr.StartTime, tr.EndTime)),
                            NULL,
                            CASE
                                WHEN LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                                  OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.TargetLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.TargetLoginName)) + 1, 256)) = @LoginNameLower
                                     )
                                THEN CONVERT(nvarchar(256), tr.TargetLoginName)
                                WHEN LOWER(ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) = @LoginNameLower
                                  OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.LoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.LoginName)) + 1, 256)) = @LoginNameLower
                                     )
                                THEN CONVERT(nvarchar(256), tr.LoginName)
                                ELSE COALESCE(NULLIF(CONVERT(nvarchar(256), tr.SessionLoginName), N''), NULLIF(CONVERT(nvarchar(256), tr.LoginName), N''), NULLIF(CONVERT(nvarchar(256), tr.TargetLoginName), N''), @LoginName)
                            END,
                            N'Default Trace / Black Box',
                            ISNULL(te.name, N'Event ' + CONVERT(nvarchar(11), tr.EventClass)),
                            CASE
                                WHEN tr.EventClass = 20 OR te.name = N'Audit Login Failed' THEN N'Failed'
                                WHEN tr.EventClass = 14 OR te.name = N'Audit Login' THEN N'Succeeded'
                                WHEN tr.EventClass = 15 OR te.name = N'Audit Logout' THEN N'Logout'
                                WHEN ISNULL(tr.Success, 1) = 0 THEN N'Failed'
                                ELSE N'Recorded'
                            END,
                            NULLIF(CONVERT(nvarchar(256), tr.HostName), N''),
                            NULLIF(CONVERT(nvarchar(256), tr.ApplicationName), N''),
                            COALESCE(NULLIF(CONVERT(nvarchar(256), tr.DatabaseName), N''), DB_NAME(tr.DatabaseID)),
                            NULL,
                            tr.SPID,
                            LEFT(
                                ISNULL(@TraceRole, N'Trace')
                                + N': ' + ISNULL(te.name, N'Event ' + CONVERT(nvarchar(11), tr.EventClass))
                                + CASE WHEN NULLIF(CONVERT(nvarchar(256), tr.TargetLoginName), N'') IS NOT NULL THEN N'; TargetLogin=' + CONVERT(nvarchar(256), tr.TargetLoginName) ELSE N'' END
                                + CASE WHEN NULLIF(CONVERT(nvarchar(400), tr.TextData), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), tr.TextData) ELSE N'' END
                            , 2000),
                            @CurrentFile
                          FROM sys.fn_trace_gettable(@CurrentFile, DEFAULT) AS tr
                          LEFT JOIN sys.trace_events AS te
                            ON te.trace_event_id = tr.EventClass
                         WHERE (@StartTime IS NULL OR COALESCE(tr.StartTime, tr.EndTime) >= @StartTime)
                           AND COALESCE(tr.StartTime, tr.EndTime) <= @EndTime
                           AND (
                                    LOWER(ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.SessionLoginName), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.LoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.LoginName)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.SessionLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.SessionLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.SessionLoginName)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.TargetLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.TargetLoginName)) + 1, 256)) = @LoginNameLower
                                    )
                               )
                           AND (
                                    @LevelNorm = 'detailed'
                                 OR tr.EventClass IN (14, 15, 20, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 152, 153)
                                 OR te.name IN (N'Audit Login', N'Audit Logout', N'Audit Login Failed')
                               )
                    END
                    ELSE
                    BEGIN
                        INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                        SELECT
                            CONVERT(datetime2(0), COALESCE(tr.StartTime, tr.EndTime)),
                            NULL,
                            CASE
                                WHEN LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                                  OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.TargetLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.TargetLoginName)) + 1, 256)) = @LoginNameLower
                                     )
                                THEN CONVERT(nvarchar(256), tr.TargetLoginName)
                                WHEN LOWER(ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) = @LoginNameLower
                                  OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.LoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.LoginName)) + 1, 256)) = @LoginNameLower
                                     )
                                THEN CONVERT(nvarchar(256), tr.LoginName)
                                ELSE COALESCE(NULLIF(CONVERT(nvarchar(256), tr.SessionLoginName), N''), NULLIF(CONVERT(nvarchar(256), tr.LoginName), N''), NULLIF(CONVERT(nvarchar(256), tr.TargetLoginName), N''), @LoginName)
                            END,
                            N'Default Trace / Black Box',
                            ISNULL(te.name, N'Event ' + CONVERT(nvarchar(11), tr.EventClass)),
                            CASE
                                WHEN tr.EventClass = 20 OR te.name = N'Audit Login Failed' THEN N'Failed'
                                WHEN tr.EventClass = 14 OR te.name = N'Audit Login' THEN N'Succeeded'
                                WHEN tr.EventClass = 15 OR te.name = N'Audit Logout' THEN N'Logout'
                                WHEN ISNULL(tr.Success, 1) = 0 THEN N'Failed'
                                ELSE N'Recorded'
                            END,
                            NULLIF(CONVERT(nvarchar(256), tr.HostName), N''),
                            NULLIF(CONVERT(nvarchar(256), tr.ApplicationName), N''),
                            COALESCE(NULLIF(CONVERT(nvarchar(256), tr.DatabaseName), N''), DB_NAME(tr.DatabaseID)),
                            NULL,
                            tr.SPID,
                            LEFT(
                                ISNULL(@TraceRole, N'Trace')
                                + N': ' + ISNULL(te.name, N'Event ' + CONVERT(nvarchar(11), tr.EventClass))
                                + CASE WHEN NULLIF(CONVERT(nvarchar(256), tr.TargetLoginName), N'') IS NOT NULL THEN N'; TargetLogin=' + CONVERT(nvarchar(256), tr.TargetLoginName) ELSE N'' END
                                + CASE WHEN NULLIF(CONVERT(nvarchar(400), tr.TextData), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), tr.TextData) ELSE N'' END
                            , 2000),
                            @CurrentFile
                          FROM sys.fn_trace_gettable(@CurrentFile, 1) AS tr
                          LEFT JOIN sys.trace_events AS te
                            ON te.trace_event_id = tr.EventClass
                         WHERE (@StartTime IS NULL OR COALESCE(tr.StartTime, tr.EndTime) >= @StartTime)
                           AND COALESCE(tr.StartTime, tr.EndTime) <= @EndTime
                           AND (
                                    LOWER(ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.SessionLoginName), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.LoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.LoginName)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.SessionLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.SessionLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.SessionLoginName)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.TargetLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.TargetLoginName)) + 1, 256)) = @LoginNameLower
                                    )
                               )
                           AND (
                                    @LevelNorm = 'detailed'
                                 OR tr.EventClass IN (14, 15, 20, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 152, 153)
                                 OR te.name IN (N'Audit Login', N'Audit Logout', N'Audit Login Failed')
                               )
                    END

                    SET @FilesRead = @FilesRead + 1
                    INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (@CurrentTraceID, @CurrentFile)
                    IF @UseDefaultFiles = 1 AND LOWER(@CurrentFile) = LOWER(@BasePath)
                        SET @ChainOpened = 1
                END TRY
                BEGIN CATCH
                    SET @ErrMsg = ERROR_MESSAGE()
                    IF @IsActiveFile = 1
                       OR (
                            ERROR_NUMBER() <> 567
                            AND @ErrMsg NOT LIKE N'%does not exist%'
                            AND @ErrMsg NOT LIKE N'%not a recognizable trace file%'
                            AND @ErrMsg NOT LIKE N'%Cannot open%'
                            AND @ErrMsg NOT LIKE N'%cannot find the file%'
                          )
                    BEGIN
                        SET @FilesFailed = @FilesFailed + 1
                        SET @Notes = LEFT(@Notes + N' Could not read ' + @CurrentFile + N'. ' + @ErrMsg, 1000)
                    END
                END CATCH
            END

            INSERT INTO #LoadedFiles (TraceID, FilePath)
            SELECT tf.TraceID, tf.FilePath
              FROM #TraceFiles AS tf
             WHERE NOT EXISTS (
                    SELECT 1
                      FROM #LoadedFiles AS lf
                     WHERE ISNULL(lf.TraceID, -1) = ISNULL(tf.TraceID, -1)
                       AND lf.FilePath = tf.FilePath
                   )

            SET @EventsExamined = @FilesRead
            SET @Notes = N'Trace files read: ' + CONVERT(nvarchar(11), @FilesRead) + N'.'
                + CASE WHEN @FilesFailed > 0 THEN N' Files that failed: ' + CONVERT(nvarchar(11), @FilesFailed) + N'.' ELSE N'' END
                + ISNULL(N' ' + NULLIF(@Notes, N''), N'')
            IF @FilesRead = 0 AND @FilesFailed > 0 SET @Status = 'Unavailable'
            ELSE IF @FilesFailed > 0 SET @Status = 'Partial'
        END
    END
END TRY
BEGIN CATCH
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not read default / black-box / file traces. ALTER TRACE is required. ' + ERROR_MESSAGE()
    SET @EventsExamined = 0
END CATCH
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'Default Trace / Black Box', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- SQL Server file audits                                          --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @AuditsFound = 0
SET @AuditsRead = 0
SET @AuditsFailed = 0
SET @Notes = N''
SET @Status = 'Scanned'
BEGIN TRY
    INSERT INTO #AuditFiles (AuditID, AuditName, IsEnabled, LogFilePath, LogFileName, FilePattern)
    SELECT
        a.audit_id,
        a.name,
        CASE WHEN a.is_state_enabled = 1 THEN 1 ELSE 0 END,
        CONVERT(nvarchar(260), fa.log_file_path),
        CONVERT(nvarchar(260), fa.log_file_name),
        NULL
      FROM sys.server_audits AS a
     INNER JOIN sys.server_file_audits AS fa
        ON fa.audit_id = a.audit_id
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
            SELECT
                @AuditID = AuditID,
                @AuditName = AuditName,
                @AuditEnabled = IsEnabled,
                @LogFilePath = LogFilePath,
                @LogFileName = LogFileName
              FROM #AuditFiles
             WHERE AuditRowID = @RowID
            IF @AuditEnabled = 0
                SET @Notes = LEFT(@Notes + N' Audit ' + @AuditName + N' exists but is stopped; leftover files are still read.', 1000)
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
                    INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                    SELECT
                        CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, CONVERT(datetime, f.event_time))),
                        CONVERT(datetime2(0), f.event_time),
                        COALESCE(NULLIF(CONVERT(nvarchar(256), f.server_principal_name), N''), NULLIF(CONVERT(nvarchar(256), f.session_server_principal_name), N''), NULLIF(CONVERT(nvarchar(256), f.target_server_principal_name), N'')),
                        N'SQL Server File Audits',
                        ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id)),
                        CASE
                            WHEN RTRIM(f.action_id) IN ('LGIF', 'LGFL') THEN N'Failed'
                            WHEN RTRIM(f.action_id) = 'LGIS' THEN N'Succeeded'
                            WHEN RTRIM(f.action_id) = 'LGO' THEN N'Logout'
                            WHEN f.succeeded = 0 THEN N'Failed'
                            ELSE N'Recorded'
                        END,
                        NULLIF(CONVERT(nvarchar(128), f.host_name), N''),
                        NULLIF(CONVERT(nvarchar(128), f.application_name), N''),
                        NULLIF(CONVERT(nvarchar(256), f.database_name), N''),
                        NULLIF(CONVERT(nvarchar(128), f.client_ip), N''),
                        f.session_id,
                        LEFT(
                            ISNULL(@AuditName, N'Audit') + N': ' + ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id))
                            + CASE WHEN NULLIF(CONVERT(nvarchar(256), f.target_server_principal_name), N'') IS NOT NULL THEN N'; TargetLogin=' + CONVERT(nvarchar(256), f.target_server_principal_name) ELSE N'' END
                            + CASE WHEN NULLIF(CONVERT(nvarchar(400), f.statement), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), f.statement) ELSE N'' END
                            + N'; event_time UTC=' + CONVERT(varchar(19), f.event_time, 120)
                        , 2000),
                        CONVERT(nvarchar(400), f.file_name)
                      FROM sys.fn_get_audit_file(@FilePattern, DEFAULT, DEFAULT) AS f
                      LEFT JOIN (SELECT action_id, name = MIN(name) FROM sys.dm_audit_actions GROUP BY action_id) AS da
                        ON da.action_id = f.action_id
                     WHERE (@StartTimeUtc IS NULL OR f.event_time >= @StartTimeUtc)
                       AND f.event_time <= @EndTimeUtc
                       AND (
                                CONVERT(nvarchar(256), f.server_principal_name) LIKE N'%' + @LoginLike + N'%'
                             OR CONVERT(nvarchar(256), f.session_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                             OR CONVERT(nvarchar(256), f.target_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                             OR CONVERT(nvarchar(256), f.database_principal_name) LIKE N'%' + @LoginLike + N'%'
                           )
                       AND (
                                LOWER(ISNULL(CONVERT(nvarchar(256), f.server_principal_name), N'')) = @LoginNameLower
                             OR LOWER(ISNULL(CONVERT(nvarchar(256), f.session_server_principal_name), N'')) = @LoginNameLower
                             OR LOWER(ISNULL(CONVERT(nvarchar(256), f.target_server_principal_name), N'')) = @LoginNameLower
                             OR LOWER(ISNULL(CONVERT(nvarchar(256), f.database_principal_name), N'')) = @LoginNameLower
                             OR (
                                    @LoginHasDomain = 0
                                AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.server_principal_name), N'')) > 0
                                AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.server_principal_name)) + 1, 256)) = @LoginNameLower
                                )
                             OR (
                                    @LoginHasDomain = 0
                                AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.session_server_principal_name), N'')) > 0
                                AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.session_server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.session_server_principal_name)) + 1, 256)) = @LoginNameLower
                                )
                             OR (
                                    @LoginHasDomain = 0
                                AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.target_server_principal_name), N'')) > 0
                                AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.target_server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.target_server_principal_name)) + 1, 256)) = @LoginNameLower
                                )
                           )
                       AND (
                                @LevelNorm = 'detailed'
                             OR RTRIM(f.action_id) IN ('LGIS', 'LGIF', 'LGFL', 'LGO', 'ADSP', 'ADDP', 'CR', 'AL', 'DR', 'PWCH', 'PWC', 'PWCG')
                             OR ISNULL((da.name COLLATE DATABASE_DEFAULT), N'') LIKE N'%LOGIN%'
                             OR ISNULL((da.name COLLATE DATABASE_DEFAULT), N'') LIKE N'%PASSWORD%'
                           )
                    SET @AuditsRead = @AuditsRead + 1
                    UPDATE #AuditFiles SET FilePattern = @FilePattern WHERE AuditRowID = @RowID
                    INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @FilePattern)
                END TRY
                BEGIN CATCH
                    SET @ErrMsg = ERROR_MESSAGE()
                    SET @FilePattern = @LogFilePath
                    IF RIGHT(@FilePattern, 1) NOT IN (N'\', N'/')
                        SET @FilePattern = @FilePattern + CASE WHEN CHARINDEX(N'/', @FilePattern) > 0 AND CHARINDEX(N'\', @FilePattern) = 0 THEN N'/' ELSE N'\' END
                    SET @FilePattern = @FilePattern + N'*'
                    BEGIN TRY
                        INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                        SELECT
                            CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, CONVERT(datetime, f.event_time))),
                            CONVERT(datetime2(0), f.event_time),
                            COALESCE(NULLIF(CONVERT(nvarchar(256), f.server_principal_name), N''), NULLIF(CONVERT(nvarchar(256), f.session_server_principal_name), N''), NULLIF(CONVERT(nvarchar(256), f.target_server_principal_name), N'')),
                            N'SQL Server File Audits',
                            ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id)),
                            CASE
                                WHEN RTRIM(f.action_id) IN ('LGIF', 'LGFL') THEN N'Failed'
                                WHEN RTRIM(f.action_id) = 'LGIS' THEN N'Succeeded'
                                WHEN RTRIM(f.action_id) = 'LGO' THEN N'Logout'
                                WHEN f.succeeded = 0 THEN N'Failed'
                                ELSE N'Recorded'
                            END,
                            NULLIF(CONVERT(nvarchar(128), f.host_name), N''),
                            NULLIF(CONVERT(nvarchar(128), f.application_name), N''),
                            NULLIF(CONVERT(nvarchar(256), f.database_name), N''),
                            NULLIF(CONVERT(nvarchar(128), f.client_ip), N''),
                            f.session_id,
                            LEFT(
                                ISNULL(@AuditName, N'Audit') + N': ' + ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id))
                                + CASE WHEN NULLIF(CONVERT(nvarchar(256), f.target_server_principal_name), N'') IS NOT NULL THEN N'; TargetLogin=' + CONVERT(nvarchar(256), f.target_server_principal_name) ELSE N'' END
                                + CASE WHEN NULLIF(CONVERT(nvarchar(400), f.statement), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), f.statement) ELSE N'' END
                                + N'; event_time UTC=' + CONVERT(varchar(19), f.event_time, 120)
                            , 2000),
                            CONVERT(nvarchar(400), f.file_name)
                          FROM sys.fn_get_audit_file(@FilePattern, DEFAULT, DEFAULT) AS f
                          LEFT JOIN (SELECT action_id, name = MIN(name) FROM sys.dm_audit_actions GROUP BY action_id) AS da
                            ON da.action_id = f.action_id
                         WHERE (@StartTimeUtc IS NULL OR f.event_time >= @StartTimeUtc)
                           AND f.event_time <= @EndTimeUtc
                           AND (
                                    CONVERT(nvarchar(256), f.server_principal_name) LIKE N'%' + @LoginLike + N'%'
                                 OR CONVERT(nvarchar(256), f.session_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                                 OR CONVERT(nvarchar(256), f.target_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                                 OR CONVERT(nvarchar(256), f.database_principal_name) LIKE N'%' + @LoginLike + N'%'
                               )
                           AND (
                                    LOWER(ISNULL(CONVERT(nvarchar(256), f.server_principal_name), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), f.session_server_principal_name), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), f.target_server_principal_name), N'')) = @LoginNameLower
                                 OR LOWER(ISNULL(CONVERT(nvarchar(256), f.database_principal_name), N'')) = @LoginNameLower
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.server_principal_name), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.server_principal_name)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.session_server_principal_name), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.session_server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.session_server_principal_name)) + 1, 256)) = @LoginNameLower
                                    )
                                 OR (
                                        @LoginHasDomain = 0
                                    AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), f.target_server_principal_name), N'')) > 0
                                    AND LOWER(SUBSTRING(CONVERT(nvarchar(256), f.target_server_principal_name), CHARINDEX(N'\', CONVERT(nvarchar(256), f.target_server_principal_name)) + 1, 256)) = @LoginNameLower
                                    )
                               )
                           AND (
                                    @LevelNorm = 'detailed'
                                 OR RTRIM(f.action_id) IN ('LGIS', 'LGIF', 'LGFL', 'LGO', 'ADSP', 'ADDP', 'CR', 'AL', 'DR', 'PWCH', 'PWC', 'PWCG')
                                 OR ISNULL((da.name COLLATE DATABASE_DEFAULT), N'') LIKE N'%LOGIN%'
                                 OR ISNULL((da.name COLLATE DATABASE_DEFAULT), N'') LIKE N'%PASSWORD%'
                               )
                        SET @AuditsRead = @AuditsRead + 1
                        UPDATE #AuditFiles SET FilePattern = @FilePattern WHERE AuditRowID = @RowID
                        INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @FilePattern)
                    END TRY
                    BEGIN CATCH
                        SET @AuditsFailed = @AuditsFailed + 1
                        SET @Notes = LEFT(@Notes + N' Could not read audit ' + @AuditName + N'. CONTROL SERVER is required on SQL Server 2019; VIEW SERVER SECURITY AUDIT on 2022. ' + ERROR_MESSAGE() + N' First error: ' + @ErrMsg, 1000)
                    END CATCH
                END CATCH
            END
        END
        SET @EventsExamined = @AuditsRead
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
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'SQL Server File Audits', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- Extended Events                                                 --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @SessionsFound = 0
SET @SessionsRead = 0
SET @SessionsFailed = 0
SET @Notes = N''
SET @Status = 'Scanned'
BEGIN TRY
    INSERT INTO #XeSessions (SessionName, IsRunning)
    SELECT
        s.name,
        CASE WHEN dx.name IS NOT NULL THEN 1 ELSE 0 END
      FROM sys.server_event_sessions AS s
      LEFT JOIN sys.dm_xe_sessions AS dx
        ON dx.name = s.name

    IF NOT EXISTS (SELECT 1 FROM #XeSessions WHERE SessionName = N'system_health')
        INSERT INTO #XeSessions (SessionName, IsRunning) VALUES (N'system_health', 0)
    IF NOT EXISTS (SELECT 1 FROM #XeSessions WHERE SessionName = N'telemetry_xevents')
        INSERT INTO #XeSessions (SessionName, IsRunning) VALUES (N'telemetry_xevents', 0)

    SELECT @SessionsFound = COUNT(*) FROM #XeSessions

    -- Ring buffers from running sessions.
    BEGIN TRY
        INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
        SELECT
            CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, ev.EventTimeUtc)),
            CONVERT(datetime2(0), ev.EventTimeUtc),
            COALESCE(ev.LoginFromEvent, @LoginName),
            N'Extended Events',
            ev.EventName,
            CASE
                WHEN ev.EventName IN (N'login', N'login_event') THEN N'Succeeded'
                WHEN ev.EventName = N'logout' THEN N'Logout'
                WHEN ev.ErrorNumber = 18456 OR ev.EventXml LIKE N'%Login failed%' THEN N'Failed'
                ELSE N'Recorded'
            END,
            ev.HostName,
            ev.ApplicationName,
            ev.DatabaseName,
            ev.ClientAddress,
            ev.SessionId,
            LEFT(N'ring_buffer ' + sess.name + N': ' + ev.EventName
                + CASE WHEN ev.ErrorNumber IS NOT NULL THEN N'; error=' + CONVERT(nvarchar(11), ev.ErrorNumber) ELSE N'' END
                + CASE WHEN ev.MessageText IS NOT NULL THEN N'; ' + ev.MessageText ELSE N'' END
            , 2000),
            N'ring_buffer:' + sess.name
          FROM sys.dm_xe_sessions AS sess
         INNER JOIN sys.dm_xe_session_targets AS tgt
            ON tgt.event_session_address = sess.address
         CROSS APPLY (SELECT TargetText = CONVERT(nvarchar(max), tgt.target_data)) AS tt
         CROSS APPLY (SELECT TargetXml = TRY_CONVERT(xml, tgt.target_data)) AS tx
         CROSS APPLY tx.TargetXml.nodes('/RingBufferTarget/event') AS n(e)
         CROSS APPLY
         (
            SELECT
                EventName = n.e.value('@name', 'nvarchar(128)'),
                EventTimeUtc = n.e.value('@timestamp', 'datetime2(7)'),
                EventXml = CONVERT(nvarchar(max), n.e.query('.')),
                LoginFromEvent = COALESCE(
                    NULLIF(n.e.value('(action[@name="username"]/value)[1]', 'nvarchar(256)'), N''),
                    NULLIF(n.e.value('(action[@name="server_principal_name"]/value)[1]', 'nvarchar(256)'), N''),
                    NULLIF(n.e.value('(action[@name="session_server_principal_name"]/value)[1]', 'nvarchar(256)'), N''),
                    NULLIF(n.e.value('(data[@name="username"]/value)[1]', 'nvarchar(256)'), N'')
                ),
                HostName = NULLIF(n.e.value('(action[@name="client_hostname"]/value)[1]', 'nvarchar(256)'), N''),
                ApplicationName = NULLIF(n.e.value('(action[@name="client_app_name"]/value)[1]', 'nvarchar(256)'), N''),
                DatabaseName = NULLIF(n.e.value('(action[@name="database_name"]/value)[1]', 'nvarchar(256)'), N''),
                ClientAddress = COALESCE(
                    NULLIF(n.e.value('(action[@name="client_connection_id"]/value)[1]', 'nvarchar(128)'), N''),
                    NULLIF(n.e.value('(data[@name="client_address"]/value)[1]', 'nvarchar(128)'), N'')
                ),
                SessionId = TRY_CONVERT(int, n.e.value('(action[@name="session_id"]/value)[1]', 'nvarchar(20)')),
                ErrorNumber = TRY_CONVERT(int, n.e.value('(data[@name="error_number"]/value)[1]', 'nvarchar(20)')),
                MessageText = LEFT(COALESCE(
                    n.e.value('(data[@name="message"]/value)[1]', 'nvarchar(2000)'),
                    n.e.value('(data[@name="error_message"]/value)[1]', 'nvarchar(2000)')
                ), 1500)
         ) AS ev
         WHERE tgt.target_name = N'ring_buffer'
           AND tt.TargetText LIKE N'%' + @LoginLike + N'%'
           AND tx.TargetXml IS NOT NULL
           AND (@StartTimeUtc IS NULL OR ev.EventTimeUtc >= @StartTimeUtc)
           AND ev.EventTimeUtc <= @EndTimeUtc
           AND (
                    LOWER(ISNULL(ev.LoginFromEvent, N'')) = @LoginNameLower
                 OR (
                        @LoginHasDomain = 0
                    AND CHARINDEX(N'\', ISNULL(ev.LoginFromEvent, N'')) > 0
                    AND LOWER(SUBSTRING(ev.LoginFromEvent, CHARINDEX(N'\', ev.LoginFromEvent) + 1, 256)) = @LoginNameLower
                    )
                 OR ev.EventXml LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                 OR (
                        @LoginHasDomain = 0
                    AND ev.EventXml LIKE N'%\' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                    )
                 OR (
                        @LevelNorm = 'detailed'
                    AND ev.EventXml LIKE N'%' + REPLACE(REPLACE(REPLACE(@LoginName, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') + N'%'
                    )
               )
           AND (
                    @LevelNorm = 'detailed'
                 OR ev.EventName IN (N'login', N'logout', N'error_reported', N'security_error_ring_buffer_recorded', N'connectivity_ring_buffer_recorded')
                 OR ev.ErrorNumber = 18456
                 OR ev.EventXml LIKE N'%Login failed%'
                 OR ev.EventXml LIKE N'%Login succeeded%'
               )
        SET @SessionsRead = @SessionsRead + 1
    END TRY
    BEGIN CATCH
        SET @SessionsFailed = @SessionsFailed + 1
        SET @Notes = LEFT(@Notes + N' Could not read Extended Events ring buffers. ' + ERROR_MESSAGE(), 1000)
    END CATCH

    -- event_file targets from catalog and running sessions.
    BEGIN TRY
        INSERT INTO #XeFiles (SessionName, FilePattern)
        SELECT DISTINCT
            s.name,
            CASE
                WHEN RIGHT(CONVERT(nvarchar(400), f.value), 4) IN (N'.xel', N'.xem')
                THEN LEFT(CONVERT(nvarchar(400), f.value), LEN(CONVERT(nvarchar(400), f.value)) - 4) + N'*.xel'
                ELSE CONVERT(nvarchar(400), f.value)
            END
          FROM sys.server_event_sessions AS s
         INNER JOIN sys.server_event_session_targets AS t
            ON t.event_session_id = s.event_session_id
         INNER JOIN sys.server_event_session_fields AS f
            ON f.event_session_id = s.event_session_id
           AND f.object_id = t.target_id
         WHERE t.name = N'event_file'
           AND f.name = N'filename'
           AND NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(400), f.value))), N'') IS NOT NULL
    END TRY
    BEGIN CATCH
        SET @Notes = LEFT(@Notes + N' Could not read Extended Events file-target catalog. ' + ERROR_MESSAGE(), 1000)
    END CATCH

    SET @ErrorLogFile = CONVERT(nvarchar(260), SERVERPROPERTY('ErrorLogFileName'))
    SET @LogDirectory = NULL
    IF @ErrorLogFile IS NOT NULL
    BEGIN
        SET @PosBack = CHARINDEX(N'\', REVERSE(@ErrorLogFile))
        SET @PosFwd = CHARINDEX(N'/', REVERSE(@ErrorLogFile))
        IF @PosBack = 0 SET @Pos = @PosFwd
        ELSE IF @PosFwd = 0 SET @Pos = @PosBack
        ELSE IF @PosBack < @PosFwd SET @Pos = @PosBack
        ELSE SET @Pos = @PosFwd
        IF @Pos > 0
            SET @LogDirectory = LEFT(@ErrorLogFile, LEN(@ErrorLogFile) - @Pos + 1)
    END
    IF @LogDirectory IS NOT NULL
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM #XeFiles WHERE SessionName = N'system_health')
            INSERT INTO #XeFiles (SessionName, FilePattern) VALUES (N'system_health', @LogDirectory + N'system_health*.xel')
        IF NOT EXISTS (SELECT 1 FROM #XeFiles WHERE SessionName = N'telemetry_xevents')
            INSERT INTO #XeFiles (SessionName, FilePattern) VALUES (N'telemetry_xevents', @LogDirectory + N'telemetry_xevents*.xel')
        INSERT INTO #XeFiles (SessionName, FilePattern)
        SELECT xs.SessionName, @LogDirectory + xs.SessionName + N'*.xel'
          FROM #XeSessions AS xs
         WHERE NOT EXISTS (SELECT 1 FROM #XeFiles AS xf WHERE xf.SessionName = xs.SessionName)
    END

    SET @CanEnumerate = 0
    IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
        SET @CanEnumerate = 1
    ELSE IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 1
        SET @CanEnumerate = 1

    SET @RowID = 0
    WHILE 1 = 1
    BEGIN
        SELECT @RowID = MIN(FileRowID) FROM #XeFiles WHERE FileRowID > @RowID
        IF @RowID IS NULL BREAK
        SELECT @SessionName = SessionName, @XePattern = FilePattern
          FROM #XeFiles
         WHERE FileRowID = @RowID

        SET @PosBack = CHARINDEX(N'\', REVERSE(@XePattern))
        SET @PosFwd = CHARINDEX(N'/', REVERSE(@XePattern))
        IF @PosBack = 0 SET @Pos = @PosFwd
        ELSE IF @PosFwd = 0 SET @Pos = @PosBack
        ELSE IF @PosBack < @PosFwd SET @Pos = @PosBack
        ELSE SET @Pos = @PosFwd
        IF @Pos = 0
        BEGIN
            SET @Directory = N''
            SET @FileName = @XePattern
        END
        ELSE
        BEGIN
            SET @FileName = RIGHT(@XePattern, @Pos - 1)
            SET @Directory = LEFT(@XePattern, LEN(@XePattern) - @Pos + 1)
        END

        IF @CanEnumerate = 1 AND @Directory <> N'' AND CHARINDEX(N'*', @FileName) > 0
        BEGIN
            BEGIN TRY
                INSERT INTO #XeReadFiles (SessionName, FilePath)
                SELECT @SessionName, fs.full_filesystem_path
                  FROM sys.dm_os_enumerate_filesystem(@Directory, @FileName) AS fs
                 WHERE fs.is_directory = 0
                   AND (@StartTime IS NULL OR fs.last_write_time IS NULL OR fs.last_write_time >= @StartTime)
            END TRY
            BEGIN CATCH
                INSERT INTO #XeReadFiles (SessionName, FilePath)
                VALUES (@SessionName, @XePattern)
            END CATCH
        END
        ELSE
            INSERT INTO #XeReadFiles (SessionName, FilePath)
            VALUES (@SessionName, @XePattern)
    END

    SET @RowID = 0
    WHILE 1 = 1
    BEGIN
        SELECT @RowID = MIN(FileRowID) FROM #XeReadFiles WHERE FileRowID > @RowID
        IF @RowID IS NULL BREAK
        SELECT @SessionName = SessionName, @XePattern = FilePath
          FROM #XeReadFiles
         WHERE FileRowID = @RowID
        IF EXISTS (SELECT 1 FROM #LoadedFiles WHERE FilePath = @XePattern)
            CONTINUE
        BEGIN TRY
            INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
            SELECT
                CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, ev.EventTimeUtc)),
                CONVERT(datetime2(0), ev.EventTimeUtc),
                COALESCE(ev.LoginFromEvent, @LoginName),
                N'Extended Events',
                ev.EventName,
                CASE
                    WHEN ev.EventName IN (N'login', N'login_event') THEN N'Succeeded'
                    WHEN ev.EventName = N'logout' THEN N'Logout'
                    WHEN ev.ErrorNumber = 18456 OR ev.EventXml LIKE N'%Login failed%' THEN N'Failed'
                    ELSE N'Recorded'
                END,
                ev.HostName,
                ev.ApplicationName,
                ev.DatabaseName,
                ev.ClientAddress,
                ev.SessionId,
                LEFT(N'event_file ' + @SessionName + N': ' + ev.EventName
                    + CASE WHEN ev.ErrorNumber IS NOT NULL THEN N'; error=' + CONVERT(nvarchar(11), ev.ErrorNumber) ELSE N'' END
                    + CASE WHEN ev.MessageText IS NOT NULL THEN N'; ' + ev.MessageText ELSE N'' END
                , 2000),
                CONVERT(nvarchar(400), xf.file_name)
              FROM
              (
                    SELECT
                        xf.file_name,
                        xf.object_name,
                        xf.timestamp_utc,
                        xf.event_data
                      FROM sys.fn_xe_file_target_read_file(@XePattern, NULL, NULL, NULL) AS xf
                     WHERE (@StartTimeUtc IS NULL OR xf.timestamp_utc >= @StartTimeUtc)
                       AND (xf.timestamp_utc IS NULL OR xf.timestamp_utc <= @EndTimeUtc)
                       AND xf.event_data LIKE N'%' + @LoginLike + N'%'
                       AND (
                                @LevelNorm = 'detailed'
                             OR xf.object_name IN (N'login', N'logout', N'error_reported', N'security_error_ring_buffer_recorded', N'connectivity_ring_buffer_recorded')
                             OR xf.event_data LIKE N'%Login failed%'
                             OR xf.event_data LIKE N'%Login succeeded%'
                             OR xf.event_data LIKE N'%18456%'
                           )
              ) AS xf
             CROSS APPLY (SELECT EventXmlDoc = TRY_CONVERT(xml, xf.event_data)) AS xd
             CROSS APPLY
             (
                SELECT
                    EventName = COALESCE(NULLIF(xf.object_name, N''), xd.EventXmlDoc.value('(/event/@name)[1]', 'nvarchar(128)')),
                    EventTimeUtc = COALESCE(xf.timestamp_utc, xd.EventXmlDoc.value('(/event/@timestamp)[1]', 'datetime2(7)')),
                    EventXml = CONVERT(nvarchar(max), xf.event_data),
                    LoginFromEvent = COALESCE(
                        NULLIF(xd.EventXmlDoc.value('(/event/action[@name="username"]/value)[1]', 'nvarchar(256)'), N''),
                        NULLIF(xd.EventXmlDoc.value('(/event/action[@name="server_principal_name"]/value)[1]', 'nvarchar(256)'), N''),
                        NULLIF(xd.EventXmlDoc.value('(/event/action[@name="session_server_principal_name"]/value)[1]', 'nvarchar(256)'), N''),
                        NULLIF(xd.EventXmlDoc.value('(/event/data[@name="username"]/value)[1]', 'nvarchar(256)'), N'')
                    ),
                    HostName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="client_hostname"]/value)[1]', 'nvarchar(256)'), N''),
                    ApplicationName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="client_app_name"]/value)[1]', 'nvarchar(256)'), N''),
                    DatabaseName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="database_name"]/value)[1]', 'nvarchar(256)'), N''),
                    ClientAddress = NULLIF(xd.EventXmlDoc.value('(/event/data[@name="client_address"]/value)[1]', 'nvarchar(128)'), N''),
                    SessionId = TRY_CONVERT(int, xd.EventXmlDoc.value('(/event/action[@name="session_id"]/value)[1]', 'nvarchar(20)')),
                    ErrorNumber = TRY_CONVERT(int, xd.EventXmlDoc.value('(/event/data[@name="error_number"]/value)[1]', 'nvarchar(20)')),
                    MessageText = LEFT(COALESCE(
                        xd.EventXmlDoc.value('(/event/data[@name="message"]/value)[1]', 'nvarchar(2000)'),
                        xd.EventXmlDoc.value('(/event/data[@name="error_message"]/value)[1]', 'nvarchar(2000)')
                    ), 1500)
             ) AS ev
             WHERE xd.EventXmlDoc IS NOT NULL
               AND (@StartTimeUtc IS NULL OR ev.EventTimeUtc >= @StartTimeUtc)
               AND ev.EventTimeUtc <= @EndTimeUtc
               AND (
                        LOWER(ISNULL(ev.LoginFromEvent, N'')) = @LoginNameLower
                     OR (
                            @LoginHasDomain = 0
                        AND CHARINDEX(N'\', ISNULL(ev.LoginFromEvent, N'')) > 0
                        AND LOWER(SUBSTRING(ev.LoginFromEvent, CHARINDEX(N'\', ev.LoginFromEvent) + 1, 256)) = @LoginNameLower
                        )
                     OR ev.EventXml LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                     OR (
                            @LoginHasDomain = 0
                        AND ev.EventXml LIKE N'%\' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                        )
                     OR (
                            @LevelNorm = 'detailed'
                        AND ev.EventXml LIKE N'%' + @LoginLike + N'%'
                        )
                   )
               AND (
                        @LevelNorm = 'detailed'
                     OR ev.EventName IN (N'login', N'logout', N'error_reported', N'security_error_ring_buffer_recorded', N'connectivity_ring_buffer_recorded')
                     OR ev.ErrorNumber = 18456
                     OR ev.EventXml LIKE N'%Login failed%'
                     OR ev.EventXml LIKE N'%Login succeeded%'
                   )
            SET @SessionsRead = @SessionsRead + 1
            INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @XePattern)
        END TRY
        BEGIN CATCH
            SET @ErrMsg = ERROR_MESSAGE()
            IF @ErrMsg NOT LIKE N'%does not exist%'
               AND @ErrMsg NOT LIKE N'%Cannot open%'
               AND @ErrMsg NOT LIKE N'%cannot find%'
               AND @ErrMsg NOT LIKE N'%Unable to open%'
            BEGIN
                SET @SessionsFailed = @SessionsFailed + 1
                SET @Notes = LEFT(@Notes + N' Could not read ' + @XePattern + N'. ' + @ErrMsg, 1000)
            END
        END CATCH
    END

    SET @EventsExamined = @SessionsRead
    SET @Notes = N'XE sessions listed: ' + CONVERT(nvarchar(11), @SessionsFound)
        + N'. Reads succeeded: ' + CONVERT(nvarchar(11), @SessionsRead)
        + N'. Failed: ' + CONVERT(nvarchar(11), @SessionsFailed) + N'.'
        + N' login/logout events match when the session captures a username action or the event text contains the login.'
        + ISNULL(N' ' + NULLIF(@Notes, N''), N'')
    IF @SessionsRead = 0 AND @SessionsFailed > 0 SET @Status = 'Unavailable'
    ELSE IF @SessionsFailed > 0 SET @Status = 'Partial'
    ELSE IF @SessionsFound = 0 SET @Status = 'Not enabled'
END TRY
BEGIN CATCH
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not read Extended Events. VIEW SERVER STATE is usually required. ' + ERROR_MESSAGE()
    SET @EventsExamined = 0
END CATCH
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'Extended Events', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- OS connectivity and security ring buffers                       --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N''
SET @Status = 'Scanned'
BEGIN TRY
    SELECT @EventsExamined = COUNT(*)
      FROM sys.dm_os_ring_buffers AS rb
     WHERE rb.ring_buffer_type IN (N'RING_BUFFER_CONNECTIVITY', N'RING_BUFFER_SECURITY_ERROR')

    INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
    SELECT
        CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, DATEADD(SECOND, -1 * ((ts.MsTicksNow - rb.timestamp) / 1000), GETUTCDATE()))),
        CONVERT(datetime2(0), DATEADD(SECOND, -1 * ((ts.MsTicksNow - rb.timestamp) / 1000), GETUTCDATE())),
        @LoginName,
        N'OS Ring Buffers',
        rb.ring_buffer_type,
        CASE
            WHEN rb.ring_buffer_type = N'RING_BUFFER_SECURITY_ERROR' THEN N'Failed'
            ELSE N'Recorded'
        END,
        NULL,
        NULL,
        NULL,
        NULL,
        TRY_CONVERT(int, rx.RecordXml.value('(//SPID)[1]', 'nvarchar(20)')),
        LEFT(CONVERT(nvarchar(2000), rb.record), 2000),
        rb.ring_buffer_type
      FROM
      (
            SELECT
                rb.ring_buffer_type,
                rb.timestamp,
                rb.record
              FROM sys.dm_os_ring_buffers AS rb
             WHERE rb.ring_buffer_type IN (N'RING_BUFFER_CONNECTIVITY', N'RING_BUFFER_SECURITY_ERROR')
               AND CONVERT(nvarchar(max), rb.record) LIKE N'%' + @LoginLike + N'%'
      ) AS rb
     CROSS APPLY (SELECT RecordXml = TRY_CONVERT(xml, rb.record)) AS rx
     CROSS APPLY (SELECT MsTicksNow = ms_ticks FROM sys.dm_os_sys_info) AS ts
     WHERE rx.RecordXml IS NOT NULL
       AND (
                CONVERT(nvarchar(max), rb.record) LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
             OR (
                    @LoginHasDomain = 0
                AND CONVERT(nvarchar(max), rb.record) LIKE N'%\' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                )
             OR CONVERT(nvarchar(max), rb.record) LIKE N'%' + @LoginLike + N'%'
           )
       AND (
                @StartTime IS NULL
             OR DATEADD(MINUTE, @UtcOffsetMinutes, DATEADD(SECOND, -1 * ((ts.MsTicksNow - rb.timestamp) / 1000), GETUTCDATE())) >= @StartTime
           )
       AND DATEADD(MINUTE, @UtcOffsetMinutes, DATEADD(SECOND, -1 * ((ts.MsTicksNow - rb.timestamp) / 1000), GETUTCDATE())) <= @EndTime
    SET @Notes = N'sys.dm_os_ring_buffers connectivity and security records that mention the login. VIEW SERVER STATE is required.'
END TRY
BEGIN CATCH
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not read sys.dm_os_ring_buffers. ' + ERROR_MESSAGE()
    SET @EventsExamined = 0
END CATCH
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'OS Ring Buffers', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- Leftover .trc / .xel / .sqlaudit files in the log folder        --
---------------------------------------------------------------------
SET @SourceStarted = SYSDATETIME()
SET @EventsExamined = 0
SET @MatchesBefore = (SELECT COUNT(*) FROM #Activity)
SET @Notes = N''
SET @Status = 'Scanned'
SET @CanEnumerate = 0
IF @IncludeOrphanedFiles = 0
BEGIN
    SET @Status = 'Skipped'
    SET @Notes = N'Leftover .trc, .xel, and .sqlaudit files are not scanned unless @IncludeOrphanedFiles = 1.'
END
ELSE
BEGIN
IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
    SET @CanEnumerate = 1
ELSE IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 1
    SET @CanEnumerate = 1
IF @LogDirectory IS NULL
BEGIN
    SET @ErrorLogFile = CONVERT(nvarchar(260), SERVERPROPERTY('ErrorLogFileName'))
    IF @ErrorLogFile IS NOT NULL
    BEGIN
        SET @PosBack = CHARINDEX(N'\', REVERSE(@ErrorLogFile))
        SET @PosFwd = CHARINDEX(N'/', REVERSE(@ErrorLogFile))
        IF @PosBack = 0 SET @Pos = @PosFwd
        ELSE IF @PosFwd = 0 SET @Pos = @PosBack
        ELSE IF @PosBack < @PosFwd SET @Pos = @PosBack
        ELSE SET @Pos = @PosFwd
        IF @Pos > 0
            SET @LogDirectory = LEFT(@ErrorLogFile, LEN(@ErrorLogFile) - @Pos + 1)
    END
END
IF @CanEnumerate = 0
BEGIN
    SET @Status = 'Unavailable'
    SET @Notes = N'VIEW SERVER STATE is required to enumerate leftover files with sys.dm_os_enumerate_filesystem.'
END
ELSE IF @LogDirectory IS NULL
BEGIN
    SET @Status = 'Unavailable'
    SET @Notes = N'Could not resolve the instance log folder from SERVERPROPERTY(''ErrorLogFileName'').'
END
ELSE
BEGIN
    BEGIN TRY
        INSERT INTO #DiskFiles (FileKind, FullFilePath, LastWriteTime)
        SELECT N'trc', fs.full_filesystem_path, fs.last_write_time
          FROM sys.dm_os_enumerate_filesystem(@LogDirectory, N'*.trc') AS fs
         WHERE fs.is_directory = 0
           AND (@StartTime IS NULL OR fs.last_write_time IS NULL OR fs.last_write_time >= @StartTime)
        INSERT INTO #DiskFiles (FileKind, FullFilePath, LastWriteTime)
        SELECT N'xel', fs.full_filesystem_path, fs.last_write_time
          FROM sys.dm_os_enumerate_filesystem(@LogDirectory, N'*.xel') AS fs
         WHERE fs.is_directory = 0
           AND (@StartTime IS NULL OR fs.last_write_time IS NULL OR fs.last_write_time >= @StartTime)
        INSERT INTO #DiskFiles (FileKind, FullFilePath, LastWriteTime)
        SELECT N'sqlaudit', fs.full_filesystem_path, fs.last_write_time
          FROM sys.dm_os_enumerate_filesystem(@LogDirectory, N'*.sqlaudit') AS fs
         WHERE fs.is_directory = 0
           AND (@StartTime IS NULL OR fs.last_write_time IS NULL OR fs.last_write_time >= @StartTime)
    END TRY
    BEGIN CATCH
        SET @Status = 'Unavailable'
        SET @Notes = N'Could not enumerate ' + @LogDirectory + N'. ' + ERROR_MESSAGE()
    END CATCH

    SELECT @EventsExamined = COUNT(*) FROM #DiskFiles
    SET @RowID = 0
    WHILE 1 = 1
    BEGIN
        SELECT @RowID = MIN(FileRowID) FROM #DiskFiles WHERE FileRowID > @RowID
        IF @RowID IS NULL BREAK
        SELECT @CurrentFile = FullFilePath, @FilePattern = FileKind
          FROM #DiskFiles
         WHERE FileRowID = @RowID

        IF EXISTS (
            SELECT 1
              FROM #LoadedFiles AS lf
             WHERE lf.FilePath = @CurrentFile
                OR (
                        RIGHT(lf.FilePath, 1) = N'*'
                    AND @CurrentFile LIKE REPLACE(REPLACE(LEFT(lf.FilePath, LEN(lf.FilePath) - 1), N'[', N'[[]'), N'%', N'[%]') + N'%'
                   )
                OR (
                        CHARINDEX(N'*', lf.FilePath) > 0
                    AND @CurrentFile LIKE REPLACE(REPLACE(REPLACE(lf.FilePath, N'[', N'[[]'), N'%', N'[%]'), N'*', N'%')
                   )
           )
            CONTINUE

        IF @FilePattern = N'trc'
        BEGIN
            BEGIN TRY
                INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                SELECT
                    CONVERT(datetime2(0), COALESCE(tr.StartTime, tr.EndTime)),
                    NULL,
                    CASE
                        WHEN LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                          OR (
                                @LoginHasDomain = 0
                            AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) > 0
                            AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.TargetLoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.TargetLoginName)) + 1, 256)) = @LoginNameLower
                             )
                        THEN CONVERT(nvarchar(256), tr.TargetLoginName)
                        ELSE COALESCE(NULLIF(CONVERT(nvarchar(256), tr.LoginName), N''), NULLIF(CONVERT(nvarchar(256), tr.SessionLoginName), N''), @LoginName)
                    END,
                    N'Log Folder Files',
                    ISNULL(te.name, N'Trace event'),
                    CASE
                        WHEN tr.EventClass = 20 THEN N'Failed'
                        WHEN tr.EventClass = 14 THEN N'Succeeded'
                        WHEN tr.EventClass = 15 THEN N'Logout'
                        ELSE N'Recorded'
                    END,
                    NULLIF(CONVERT(nvarchar(256), tr.HostName), N''),
                    NULLIF(CONVERT(nvarchar(256), tr.ApplicationName), N''),
                    COALESCE(NULLIF(CONVERT(nvarchar(256), tr.DatabaseName), N''), DB_NAME(tr.DatabaseID)),
                    NULL,
                    tr.SPID,
                    LEFT(N'Leftover trace file. ' + ISNULL(te.name, N'') + CASE WHEN NULLIF(CONVERT(nvarchar(400), tr.TextData), N'') IS NOT NULL THEN N'; ' + CONVERT(nvarchar(400), tr.TextData) ELSE N'' END, 2000),
                    @CurrentFile
                  FROM sys.fn_trace_gettable(@CurrentFile, 1) AS tr
                  LEFT JOIN sys.trace_events AS te
                    ON te.trace_event_id = tr.EventClass
                 WHERE (@StartTime IS NULL OR COALESCE(tr.StartTime, tr.EndTime) >= @StartTime)
                   AND COALESCE(tr.StartTime, tr.EndTime) <= @EndTime
                   AND (
                            LOWER(ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) = @LoginNameLower
                         OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.SessionLoginName), N'')) = @LoginNameLower
                         OR LOWER(ISNULL(CONVERT(nvarchar(256), tr.TargetLoginName), N'')) = @LoginNameLower
                         OR (
                                @LoginHasDomain = 0
                            AND CHARINDEX(N'\', ISNULL(CONVERT(nvarchar(256), tr.LoginName), N'')) > 0
                            AND LOWER(SUBSTRING(CONVERT(nvarchar(256), tr.LoginName), CHARINDEX(N'\', CONVERT(nvarchar(256), tr.LoginName)) + 1, 256)) = @LoginNameLower
                            )
                       )
                   AND (
                            @LevelNorm = 'detailed'
                         OR tr.EventClass IN (14, 15, 20, 104, 105, 106, 107, 108, 109, 110, 111)
                       )
                INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @CurrentFile)
            END TRY
            BEGIN CATCH
                SET @Notes = LEFT(@Notes + N' Could not read leftover trace ' + @CurrentFile + N'. ' + ERROR_MESSAGE(), 1000)
            END CATCH
        END
        ELSE IF @FilePattern = N'xel'
        BEGIN
            BEGIN TRY
                SET @XePattern = @CurrentFile
                INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                SELECT
                    CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, ev.EventTimeUtc)),
                    CONVERT(datetime2(0), ev.EventTimeUtc),
                    COALESCE(ev.LoginFromEvent, @LoginName),
                    N'Log Folder Files',
                    ev.EventName,
                    CASE
                        WHEN ev.EventName IN (N'login') THEN N'Succeeded'
                        WHEN ev.EventName = N'logout' THEN N'Logout'
                        WHEN ev.ErrorNumber = 18456 OR ev.EventXml LIKE N'%Login failed%' THEN N'Failed'
                        ELSE N'Recorded'
                    END,
                    ev.HostName,
                    ev.ApplicationName,
                    ev.DatabaseName,
                    NULL,
                    ev.SessionId,
                    LEFT(N'Leftover XE file. ' + ev.EventName + CASE WHEN ev.MessageText IS NOT NULL THEN N'; ' + ev.MessageText ELSE N'' END, 2000),
                    @CurrentFile
                  FROM
                  (
                        SELECT
                            xf.file_name,
                            xf.object_name,
                            xf.timestamp_utc,
                            xf.event_data
                          FROM sys.fn_xe_file_target_read_file(@XePattern, NULL, NULL, NULL) AS xf
                         WHERE (@StartTimeUtc IS NULL OR xf.timestamp_utc >= @StartTimeUtc)
                           AND (xf.timestamp_utc IS NULL OR xf.timestamp_utc <= @EndTimeUtc)
                           AND xf.event_data LIKE N'%' + @LoginLike + N'%'
                           AND (
                                    @LevelNorm = 'detailed'
                                 OR xf.object_name IN (N'login', N'logout', N'error_reported', N'security_error_ring_buffer_recorded', N'connectivity_ring_buffer_recorded')
                                 OR xf.event_data LIKE N'%Login failed%'
                                 OR xf.event_data LIKE N'%18456%'
                               )
                  ) AS xf
                 CROSS APPLY (SELECT EventXmlDoc = TRY_CONVERT(xml, xf.event_data)) AS xd
                 CROSS APPLY
                 (
                    SELECT
                        EventName = COALESCE(NULLIF(xf.object_name, N''), xd.EventXmlDoc.value('(/event/@name)[1]', 'nvarchar(128)')),
                        EventTimeUtc = COALESCE(xf.timestamp_utc, xd.EventXmlDoc.value('(/event/@timestamp)[1]', 'datetime2(7)')),
                        EventXml = CONVERT(nvarchar(max), xf.event_data),
                        LoginFromEvent = COALESCE(
                            NULLIF(xd.EventXmlDoc.value('(/event/action[@name="username"]/value)[1]', 'nvarchar(256)'), N''),
                            NULLIF(xd.EventXmlDoc.value('(/event/action[@name="server_principal_name"]/value)[1]', 'nvarchar(256)'), N'')
                        ),
                        HostName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="client_hostname"]/value)[1]', 'nvarchar(256)'), N''),
                        ApplicationName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="client_app_name"]/value)[1]', 'nvarchar(256)'), N''),
                        DatabaseName = NULLIF(xd.EventXmlDoc.value('(/event/action[@name="database_name"]/value)[1]', 'nvarchar(256)'), N''),
                        SessionId = TRY_CONVERT(int, xd.EventXmlDoc.value('(/event/action[@name="session_id"]/value)[1]', 'nvarchar(20)')),
                        ErrorNumber = TRY_CONVERT(int, xd.EventXmlDoc.value('(/event/data[@name="error_number"]/value)[1]', 'nvarchar(20)')),
                        MessageText = LEFT(xd.EventXmlDoc.value('(/event/data[@name="message"]/value)[1]', 'nvarchar(2000)'), 1500)
                 ) AS ev
                 WHERE xd.EventXmlDoc IS NOT NULL
                   AND (@StartTimeUtc IS NULL OR ev.EventTimeUtc >= @StartTimeUtc)
                   AND ev.EventTimeUtc <= @EndTimeUtc
                   AND (
                            LOWER(ISNULL(ev.LoginFromEvent, N'')) = @LoginNameLower
                         OR ev.EventXml LIKE N'%''' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                         OR (
                                @LoginHasDomain = 0
                            AND ev.EventXml LIKE N'%\' + REPLACE(@LoginName, N'''', N'''''') + N'''%'
                            )
                       )
                   AND (
                            @LevelNorm = 'detailed'
                         OR ev.EventName IN (N'login', N'logout', N'error_reported', N'security_error_ring_buffer_recorded', N'connectivity_ring_buffer_recorded')
                         OR ev.ErrorNumber = 18456
                       )
                INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @CurrentFile)
            END TRY
            BEGIN CATCH
                SET @Notes = LEFT(@Notes + N' Could not read leftover XE file ' + @CurrentFile + N'. ' + ERROR_MESSAGE(), 1000)
            END CATCH
        END
        ELSE IF @FilePattern = N'sqlaudit'
        BEGIN
            BEGIN TRY
                SET @XePattern = @CurrentFile
                INSERT INTO #Activity (EventTime, EventTimeUtc, LoginName, Source, EventType, Outcome, HostName, ApplicationName, DatabaseName, ClientAddress, SessionId, Detail, SourceFile)
                SELECT
                    CONVERT(datetime2(0), DATEADD(MINUTE, @UtcOffsetMinutes, CONVERT(datetime, f.event_time))),
                    CONVERT(datetime2(0), f.event_time),
                    COALESCE(NULLIF(CONVERT(nvarchar(256), f.server_principal_name), N''), NULLIF(CONVERT(nvarchar(256), f.session_server_principal_name), N''), @LoginName),
                    N'Log Folder Files',
                    ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id)),
                    CASE
                        WHEN RTRIM(f.action_id) IN ('LGIF', 'LGFL') THEN N'Failed'
                        WHEN RTRIM(f.action_id) = 'LGIS' THEN N'Succeeded'
                        WHEN RTRIM(f.action_id) = 'LGO' THEN N'Logout'
                        WHEN f.succeeded = 0 THEN N'Failed'
                        ELSE N'Recorded'
                    END,
                    NULLIF(CONVERT(nvarchar(128), f.host_name), N''),
                    NULLIF(CONVERT(nvarchar(128), f.application_name), N''),
                    NULLIF(CONVERT(nvarchar(256), f.database_name), N''),
                    NULLIF(CONVERT(nvarchar(128), f.client_ip), N''),
                    f.session_id,
                    LEFT(N'Leftover audit file. ' + ISNULL((da.name COLLATE DATABASE_DEFAULT), RTRIM(f.action_id)), 2000),
                    CONVERT(nvarchar(400), f.file_name)
                  FROM sys.fn_get_audit_file(@XePattern, DEFAULT, DEFAULT) AS f
                  LEFT JOIN (SELECT action_id, name = MIN(name) FROM sys.dm_audit_actions GROUP BY action_id) AS da
                    ON da.action_id = f.action_id
                 WHERE (@StartTimeUtc IS NULL OR f.event_time >= @StartTimeUtc)
                   AND f.event_time <= @EndTimeUtc
                   AND (
                            CONVERT(nvarchar(256), f.server_principal_name) LIKE N'%' + @LoginLike + N'%'
                         OR CONVERT(nvarchar(256), f.session_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                         OR CONVERT(nvarchar(256), f.target_server_principal_name) LIKE N'%' + @LoginLike + N'%'
                       )
                   AND (
                            LOWER(ISNULL(CONVERT(nvarchar(256), f.server_principal_name), N'')) = @LoginNameLower
                         OR LOWER(ISNULL(CONVERT(nvarchar(256), f.session_server_principal_name), N'')) = @LoginNameLower
                         OR LOWER(ISNULL(CONVERT(nvarchar(256), f.target_server_principal_name), N'')) = @LoginNameLower
                       )
                   AND (
                            @LevelNorm = 'detailed'
                         OR RTRIM(f.action_id) IN ('LGIS', 'LGIF', 'LGFL', 'LGO')
                       )
                INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (NULL, @CurrentFile)
            END TRY
            BEGIN CATCH
                SET @Notes = LEFT(@Notes + N' Could not read leftover audit file ' + @CurrentFile + N'. ' + ERROR_MESSAGE(), 1000)
            END CATCH
        END
    END
    IF @Notes = N''
        SET @Notes = N'Scanned leftover .trc, .xel, and .sqlaudit files in ' + @LogDirectory + N'.'
    ELSE
        SET @Notes = LEFT(N'Scanned leftover files in ' + @LogDirectory + N'. ' + @Notes, 1000)
END
END
SET @MatchesAfter = (SELECT COUNT(*) FROM #Activity)
SET @ElapsedSeconds = CONVERT(decimal(10, 3), CASE WHEN DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF_BIG(MICROSECOND, @SourceStarted, SYSDATETIME()) / 1000000.0 END)
INSERT INTO #Sources (Source, Status, EventsExamined, MatchCount, WindowStart, WindowEnd, ElapsedSeconds, Notes)
VALUES (N'Log Folder Files', @Status, ISNULL(@EventsExamined, 0), @MatchesAfter - @MatchesBefore, @StartTime, @EndTime, @ElapsedSeconds, NULLIF(@Notes, N''))

---------------------------------------------------------------------
-- Result sets                                                     --
---------------------------------------------------------------------
PRINT ' '
PRINT 'SHOW LOGIN ACTIVITY'
PRINT '==================='
PRINT ' '
PRINT 'Login: ' + @LoginName
IF @StartTime IS NULL
    PRINT 'Window start: every retained event'
ELSE
    PRINT 'Window start: ' + CONVERT(varchar(19), @StartTime, 120)
PRINT 'Window end: ' + CONVERT(varchar(19), @EndTime, 120)
IF @StartDate IS NULL AND @Days = 0
    PRINT 'Lookback: every retained event (@Days = 0).'
ELSE IF @StartDate IS NOT NULL
    PRINT 'Lookback: explicit @StartDate / @EndDate window.'
ELSE
    PRINT 'Lookback days: ' + CONVERT(varchar(11), @Days)
PRINT 'Level: ' + @LevelNorm
PRINT 'Include orphaned files: ' + CONVERT(varchar(1), @IncludeOrphanedFiles)
PRINT ' '

SELECT TOP (@RowLimit)
    EventTime,
    LoginName,
    Source,
    EventType,
    Outcome,
    HostName,
    ApplicationName,
    DatabaseName,
    ClientAddress,
    SessionId,
    Detail,
    EventTimeUtc,
    SourceFile
  FROM #Activity
 WHERE EventTime IS NULL
    OR (
            (@StartTime IS NULL OR EventTime >= @StartTime)
        AND EventTime <= @EndTime
       )
 ORDER BY
    CASE WHEN EventTime IS NULL THEN 1 ELSE 0 END,
    EventTime DESC,
    ActivityID DESC

SELECT
    Source,
    Status,
    EventsExamined,
    MatchCount,
    WindowStart,
    WindowEnd,
    ElapsedSeconds,
    Notes
  FROM #Sources
 ORDER BY SourceID
GO

IF OBJECT_ID('dbo.ShowLoginActivity') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
