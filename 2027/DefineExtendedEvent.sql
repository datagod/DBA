/*
  DefineExtendedEvent.sql
  2027 advanced procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.DefineExtendedEvent
    EXEC dbo.DefineExtendedEvent @LoginName = N'SomeLogin'
    EXEC dbo.DefineExtendedEvent @LoginName = N'DOMAIN\SomeLogin', @SessionName = N'WatchOneLogin'
    EXEC dbo.DefineExtendedEvent @Target = 'ring_buffer'
    EXEC dbo.DefineExtendedEvent @FilePath = N'/var/opt/mssql/log', @MaxFileSizeMB = 100, @MaxRolloverFiles = 10

  Generates the T-SQL that creates an Extended Events session capturing
  SQL statements, successful logins, and logouts. The procedure prints
  and returns that script. It does not create, start, stop, or drop an
  event session.

  Events
    sqlserver.sql_batch_completed   Ad-hoc batches, with duration, CPU, reads, writes, and batch_text.
    sqlserver.rpc_completed         Remote procedure calls, with the same metrics and statement text.
    sqlserver.login                 Successful logins, including connection-pool reuse (is_cached).
    sqlserver.logout                Logouts.

  Failed logins are not captured. Those surface as sqlserver.error_reported
  events (error 18456) and are outside this session.

  Login filter
    @LoginName NULL or blank captures every login.
    A value filters each event on sqlserver.server_principal_name and
    sqlserver.session_server_principal_name. Those global predicate sources
    are valid on sql_batch_completed, rpc_completed, login, and logout in
    SQL Server 2019 and later. sqlserver.username is the database user and
    is collected as an action, but it is not used as the login filter.
    Single quotes in the login name are doubled in the generated predicate.

  Target
    event_file (default) writes .xel files. When @FilePath is omitted, the
    file is placed in the instance error-log directory from
    SERVERPROPERTY('ErrorLogFileName'). ring_buffer keeps events in memory.

  Review the generated script before running it. sql_batch_completed and
  rpc_completed for every login can be high volume on a busy instance.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.DefineExtendedEvent') IS NOT NULL
BEGIN
    PRINT 'Dropping: DefineExtendedEvent'
    DROP PROCEDURE dbo.DefineExtendedEvent
END
GO

PRINT 'Creating: DefineExtendedEvent'
GO

CREATE PROCEDURE dbo.DefineExtendedEvent
(
    @LoginName              sysname        = NULL,
    @SessionName            sysname        = NULL,
    @Target                 varchar(20)    = 'event_file',
    @FilePath               nvarchar(4000) = NULL,
    @MaxFileSizeMB          int            = 50,
    @MaxRolloverFiles       int            = 5,
    @IncludeSystemSessions  bit            = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 28, 2026
-- Author:       William McEvoy
-- Description:  Generates T-SQL that creates an Extended Events session for sql_batch_completed,
--               rpc_completed, login, and logout. Optional @LoginName filters the session to one
--               login. Prints and returns the script. Does not execute CREATE EVENT SESSION.
--               Requires SQL Server 2019 (15.x) or later.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET XACT_ABORT OFF

---------------------------------------------------------------------
-- Locals                                                          --
---------------------------------------------------------------------
DECLARE
    @MajorVersion        tinyint,
    @ProductVersion      varchar(30),
    @TargetNorm          varchar(20),
    @CRLF                nchar(2),
    @QuotedSession       nvarchar(258),
    @SessionLiteral      nvarchar(270),
    @LoginLiteral        nvarchar(300),
    @FileLiteral         nvarchar(max),
    @ReadFileLiteral     nvarchar(max),
    @ReadFilePath        nvarchar(4000),
    @ResolvedFilePath    nvarchar(4000),
    @ErrorLogFile        nvarchar(4000),
    @LogDirectory        nvarchar(4000),
    @DefaultFileName     nvarchar(260),
    @SafeFileStem        nvarchar(128),
    @WhereSql            nvarchar(max),
    @ActionSql           nvarchar(max),
    @EventSql            nvarchar(max),
    @TargetSql           nvarchar(max),
    @ReadSql             nvarchar(max),
    @GeneratedSql        nvarchar(max),
    @Notes               nvarchar(1000),
    @PrintOffset         int,
    @i                   int,
    @ch                  nchar(1),
    @SessionExists       bit,
    @CanReadSessions     bit

---------------------------------------------------------------------
-- Version: SQL Server 2019 (15.x) or later                        --
---------------------------------------------------------------------
SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint,
    LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('DefineExtendedEvent requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

---------------------------------------------------------------------
-- Parameters                                                      --
---------------------------------------------------------------------
SET @CRLF = NCHAR(13) + NCHAR(10)
SET @LoginName = NULLIF(LTRIM(RTRIM(@LoginName)), N'')
SET @SessionName = NULLIF(LTRIM(RTRIM(@SessionName)), N'')
SET @FilePath = NULLIF(LTRIM(RTRIM(@FilePath)), N'')
SET @TargetNorm = LOWER(LTRIM(RTRIM(ISNULL(@Target, 'event_file'))))

IF @SessionName IS NULL
    SET @SessionName = N'CaptureSqlAndLogins'

IF LEN(@SessionName) > 128
BEGIN
    RAISERROR('@SessionName must be 128 characters or fewer.', 16, 1)
    RETURN
END

SET @QuotedSession = QUOTENAME(@SessionName)
IF @QuotedSession IS NULL
BEGIN
    RAISERROR('DefineExtendedEvent could not quote @SessionName.', 16, 1)
    RETURN
END

SET @SessionLiteral = N'N''' + REPLACE(@SessionName, N'''', N'''''') + N''''

IF @TargetNorm NOT IN ('event_file', 'ring_buffer')
BEGIN
    RAISERROR('@Target must be event_file or ring_buffer.', 16, 1)
    RETURN
END

IF @MaxFileSizeMB IS NULL
    SET @MaxFileSizeMB = 50
IF @MaxFileSizeMB < 1 OR @MaxFileSizeMB > 1024
BEGIN
    RAISERROR('@MaxFileSizeMB must be between 1 and 1024.', 16, 1)
    RETURN
END

IF @MaxRolloverFiles IS NULL
    SET @MaxRolloverFiles = 5
IF @MaxRolloverFiles < 0 OR @MaxRolloverFiles > 1000
BEGIN
    RAISERROR('@MaxRolloverFiles must be between 0 and 1000. 0 retains only the current file.', 16, 1)
    RETURN
END

IF @IncludeSystemSessions IS NULL
    SET @IncludeSystemSessions = 0

IF @LoginName IS NOT NULL
    SET @LoginLiteral = N'N''' + REPLACE(@LoginName, N'''', N'''''') + N''''

---------------------------------------------------------------------
-- Default event_file path: instance error-log directory           --
---------------------------------------------------------------------
SET @ResolvedFilePath = NULL
SET @ErrorLogFile = CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName'))

SET @SafeFileStem = @SessionName
SET @i = 1
WHILE @i <= LEN(@SafeFileStem)
BEGIN
    SET @ch = SUBSTRING(@SafeFileStem, @i, 1)
    IF @ch IN (N'\', N'/', N':', N'*', N'?', N'"', N'<', N'>', N'|')
        SET @SafeFileStem = STUFF(@SafeFileStem, @i, 1, N'_')
    SET @i = @i + 1
END
IF @SafeFileStem = N''
    SET @SafeFileStem = N'CaptureSqlAndLogins'
SET @DefaultFileName = @SafeFileStem + N'.xel'

IF @TargetNorm = 'event_file'
BEGIN
    IF @FilePath IS NULL
    BEGIN
        SET @LogDirectory = NULL
        IF @ErrorLogFile IS NOT NULL AND LEN(@ErrorLogFile) > 0
        BEGIN
            SET @i = LEN(@ErrorLogFile)
            WHILE @i >= 1 AND SUBSTRING(@ErrorLogFile, @i, 1) NOT IN (N'\', N'/')
                SET @i = @i - 1
            IF @i >= 1
                SET @LogDirectory = LEFT(@ErrorLogFile, @i)
        END
        IF @LogDirectory IS NOT NULL
            SET @ResolvedFilePath = @LogDirectory + @DefaultFileName
        ELSE
            SET @ResolvedFilePath = @DefaultFileName
    END
    ELSE IF RIGHT(@FilePath, 1) IN (N'\', N'/')
        SET @ResolvedFilePath = @FilePath + @DefaultFileName
    ELSE IF LOWER(RIGHT(@FilePath, 4)) = N'.xel'
        SET @ResolvedFilePath = @FilePath
    ELSE
        SET @ResolvedFilePath = @FilePath + N'.xel'

    IF LEN(@ResolvedFilePath) > 260
    BEGIN
        RAISERROR('The event_file path must be 260 characters or fewer.', 16, 1)
        RETURN
    END

    SET @FileLiteral = N'N''' + REPLACE(@ResolvedFilePath, N'''', N'''''') + N''''
    SET @ReadFilePath = LEFT(@ResolvedFilePath, LEN(@ResolvedFilePath) - 4) + N'*.xel'
    SET @ReadFileLiteral = N'N''' + REPLACE(@ReadFilePath, N'''', N'''''') + N''''
END

---------------------------------------------------------------------
-- Optional catalog check. Generation does not require it.         --
---------------------------------------------------------------------
SET @SessionExists = 0
SET @CanReadSessions = 0
IF ISNULL(HAS_PERMS_BY_NAME(N'sys.server_event_sessions', N'OBJECT', N'SELECT'), 0) = 1
    SET @CanReadSessions = 1
IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
    SET @CanReadSessions = 1
IF @CanReadSessions = 1
   AND EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = @SessionName)
    SET @SessionExists = 1

---------------------------------------------------------------------
-- Predicate, actions, events                                      --
-- sql_batch_completed, rpc_completed, login, and logout have no   --
-- login-name data column. Filter with global pred_source fields.  --
---------------------------------------------------------------------
SET @WhereSql = N''
IF @IncludeSystemSessions = 0 AND @LoginName IS NOT NULL
    SET @WhereSql =
          N'        WHERE' + @CRLF
        + N'        (' + @CRLF
        + N'            [sqlserver].[is_system] = (0)' + @CRLF
        + N'            AND' + @CRLF
        + N'            (' + @CRLF
        + N'                [sqlserver].[server_principal_name] = ' + @LoginLiteral + @CRLF
        + N'                OR [sqlserver].[session_server_principal_name] = ' + @LoginLiteral + @CRLF
        + N'            )' + @CRLF
        + N'        )' + @CRLF
ELSE IF @IncludeSystemSessions = 0
    SET @WhereSql =
          N'        WHERE ([sqlserver].[is_system] = (0))' + @CRLF
ELSE IF @LoginName IS NOT NULL
    SET @WhereSql =
          N'        WHERE' + @CRLF
        + N'        (' + @CRLF
        + N'            [sqlserver].[server_principal_name] = ' + @LoginLiteral + @CRLF
        + N'            OR [sqlserver].[session_server_principal_name] = ' + @LoginLiteral + @CRLF
        + N'        )' + @CRLF

SET @ActionSql =
      N'        sqlserver.client_app_name,' + @CRLF
    + N'        sqlserver.client_hostname,' + @CRLF
    + N'        sqlserver.database_name,' + @CRLF
    + N'        sqlserver.session_id,' + @CRLF
    + N'        sqlserver.sql_text,' + @CRLF
    + N'        sqlserver.username,' + @CRLF
    + N'        sqlserver.server_principal_name,' + @CRLF
    + N'        sqlserver.session_server_principal_name' + @CRLF

SET @EventSql =
      N'ADD EVENT sqlserver.sql_batch_completed' + @CRLF
    + N'(' + @CRLF
    + N'    ACTION' + @CRLF
    + N'    (' + @CRLF
    + @ActionSql
    + N'    )' + @CRLF
    + @WhereSql
    + N'),' + @CRLF
    + N'ADD EVENT sqlserver.rpc_completed' + @CRLF
    + N'(' + @CRLF
    + N'    ACTION' + @CRLF
    + N'    (' + @CRLF
    + @ActionSql
    + N'    )' + @CRLF
    + @WhereSql
    + N'),' + @CRLF
    + N'ADD EVENT sqlserver.login' + @CRLF
    + N'(' + @CRLF
    + N'    SET collect_options_text = (1)' + @CRLF
    + N'    ACTION' + @CRLF
    + N'    (' + @CRLF
    + @ActionSql
    + N'    )' + @CRLF
    + @WhereSql
    + N'),' + @CRLF
    + N'ADD EVENT sqlserver.logout' + @CRLF
    + N'(' + @CRLF
    + N'    ACTION' + @CRLF
    + N'    (' + @CRLF
    + @ActionSql
    + N'    )' + @CRLF
    + @WhereSql
    + N')' + @CRLF

IF @TargetNorm = 'event_file'
    SET @TargetSql =
          N'ADD TARGET package0.event_file' + @CRLF
        + N'(' + @CRLF
        + N'    SET filename = ' + @FileLiteral + N',' + @CRLF
        + N'        max_file_size = (' + CONVERT(nvarchar(11), @MaxFileSizeMB) + N'),' + @CRLF
        + N'        max_rollover_files = (' + CONVERT(nvarchar(11), @MaxRolloverFiles) + N')' + @CRLF
        + N')' + @CRLF
ELSE
    SET @TargetSql =
          N'ADD TARGET package0.ring_buffer' + @CRLF
        + N'(' + @CRLF
        + N'    SET max_memory = (4096)' + @CRLF
        + N')' + @CRLF

IF @TargetNorm = 'event_file'
    SET @ReadSql =
          N'-- Read captured events after the session has collected data:' + @CRLF
        + N'-- SELECT' + @CRLF
        + N'--     event_time_utc = CAST(event_data AS xml).value(N''(event/@timestamp)[1]'', N''datetime2''),' + @CRLF
        + N'--     event_name     = CAST(event_data AS xml).value(N''(event/@name)[1]'', N''sysname''),' + @CRLF
        + N'--     login_name     = CAST(event_data AS xml).value(N''(event/action[@name="server_principal_name"]/value)[1]'', N''sysname''),' + @CRLF
        + N'--     database_name  = CAST(event_data AS xml).value(N''(event/action[@name="database_name"]/value)[1]'', N''sysname''),' + @CRLF
        + N'--     sql_text       = COALESCE(' + @CRLF
        + N'--                          CAST(event_data AS xml).value(N''(event/data[@name="batch_text"]/value)[1]'', N''nvarchar(max)''),' + @CRLF
        + N'--                          CAST(event_data AS xml).value(N''(event/data[@name="statement"]/value)[1]'', N''nvarchar(max)''),' + @CRLF
        + N'--                          CAST(event_data AS xml).value(N''(event/action[@name="sql_text"]/value)[1]'', N''nvarchar(max)'')),' + @CRLF
        + N'--     duration_us    = CAST(event_data AS xml).value(N''(event/data[@name="duration"]/value)[1]'', N''bigint'')' + @CRLF
        + N'-- FROM sys.fn_xe_file_target_read_file(' + @ReadFileLiteral + N', NULL, NULL, NULL);' + @CRLF
ELSE
    SET @ReadSql =
          N'-- Read captured events from the ring buffer while the session is running:' + @CRLF
        + N'-- SELECT CAST(t.target_data AS xml) AS target_data' + @CRLF
        + N'-- FROM sys.dm_xe_session_targets AS t' + @CRLF
        + N'-- INNER JOIN sys.dm_xe_sessions AS s' + @CRLF
        + N'--     ON s.address = t.event_session_address' + @CRLF
        + N'-- WHERE s.name = ' + @SessionLiteral + @CRLF
        + N'--   AND t.target_name = N''ring_buffer'';' + @CRLF

---------------------------------------------------------------------
-- Build the copy-paste script. Do not execute it.                 --
---------------------------------------------------------------------
SET @GeneratedSql =
      N'-- Generated by dbo.DefineExtendedEvent' + @CRLF
    + N'-- Session: ' + @SessionName + @CRLF
    + N'-- Login filter: ' + ISNULL(@LoginName, N'(all logins)') + @CRLF
    + N'-- Target: ' + CONVERT(nvarchar(20), @TargetNorm) + @CRLF
    + CASE WHEN @TargetNorm = 'event_file'
           THEN N'-- File: ' + @ResolvedFilePath + @CRLF
           ELSE N''
      END
    + N'-- Review this script, then run it to create and start the session.' + @CRLF
    + N'-- dbo.DefineExtendedEvent does not execute this script.' + @CRLF
    + N'IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = ' + @SessionLiteral + N')' + @CRLF
    + N'BEGIN' + @CRLF
    + N'    IF EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = ' + @SessionLiteral + N')' + @CRLF
    + N'        ALTER EVENT SESSION ' + @QuotedSession + N' ON SERVER STATE = STOP;' + @CRLF
    + N'    DROP EVENT SESSION ' + @QuotedSession + N' ON SERVER;' + @CRLF
    + N'END' + @CRLF
    + N'GO' + @CRLF
    + N'CREATE EVENT SESSION ' + @QuotedSession + N' ON SERVER' + @CRLF
    + @EventSql
    + @TargetSql
    + N'WITH' + @CRLF
    + N'(' + @CRLF
    + N'    MAX_MEMORY = 4096 KB,' + @CRLF
    + N'    EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS,' + @CRLF
    + N'    MAX_DISPATCH_LATENCY = 5 SECONDS,' + @CRLF
    + N'    MAX_EVENT_SIZE = 0 KB,' + @CRLF
    + N'    MEMORY_PARTITION_MODE = NONE,' + @CRLF
    + N'    TRACK_CAUSALITY = OFF,' + @CRLF
    + N'    STARTUP_STATE = OFF' + @CRLF
    + N');' + @CRLF
    + N'GO' + @CRLF
    + N'ALTER EVENT SESSION ' + @QuotedSession + N' ON SERVER STATE = START;' + @CRLF
    + N'GO' + @CRLF
    + @CRLF
    + N'-- Stop the session:' + @CRLF
    + N'-- ALTER EVENT SESSION ' + @QuotedSession + N' ON SERVER STATE = STOP;' + @CRLF
    + N'-- Drop the session:' + @CRLF
    + N'-- IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = ' + @SessionLiteral + N')' + @CRLF
    + N'--     DROP EVENT SESSION ' + @QuotedSession + N' ON SERVER;' + @CRLF
    + @CRLF
    + @ReadSql

SET @Notes = N'Generated only. CREATE EVENT SESSION was not executed. Review the script, then run it. Creating the session needs ALTER ANY EVENT SESSION (SQL Server 2019) or CREATE ANY EVENT SESSION / ALTER ANY EVENT SESSION (SQL Server 2022 and later).'
IF @LoginName IS NULL
    SET @Notes = @Notes + N' No login filter: the session captures every login.'
ELSE
    SET @Notes = @Notes + N' Login filter uses sqlserver.server_principal_name and sqlserver.session_server_principal_name.'
IF @IncludeSystemSessions = 0
    SET @Notes = @Notes + N' System sessions are excluded (sqlserver.is_system = 0).'
IF @SessionExists = 1
    SET @Notes = @Notes + N' A session with this name already exists; the generated script drops it before create.'
IF @LoginName IS NULL AND @TargetNorm = 'event_file'
    SET @Notes = @Notes + N' Capturing every batch and RPC can be high volume; prefer a login filter or a short capture window.'

PRINT 'DefineExtendedEvent generated script. It was not executed.'
PRINT ' '
SET @PrintOffset = 1
WHILE @PrintOffset <= LEN(@GeneratedSql)
BEGIN
    PRINT SUBSTRING(@GeneratedSql, @PrintOffset, 4000)
    SET @PrintOffset = @PrintOffset + 4000
END

SELECT
    SessionName     = @SessionName,
    LoginName       = @LoginName,
    TargetName      = @TargetNorm,
    FilePath        = @ResolvedFilePath,
    SessionExists   = @SessionExists,
    Notes           = @Notes,
    GeneratedSql    = @GeneratedSql
GO

PRINT 'Procedure created successfully.'
GO
