/*
  ShowBlackBox.sql
  2027 advanced procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.ShowBlackBox
    EXEC dbo.ShowBlackBox @Level = 'detailed', @Hours = 48, @TopN = 200
    EXEC dbo.ShowBlackBox @TraceId = 1, @EventCategory = N'Security Audit', @LoginName = N'sa'
    EXEC dbo.ShowBlackBox @TraceFilePath = N'C:\Temp\blackbox.trc', @Hours = NULL, @Level = 'detailed'
    EXEC dbo.ShowBlackBox @DatabaseName = N'YourDatabase', @Hours = 24

  Dumps SQL Server's default trace (the instance "black box") and any other
  active file traces registered in sys.traces, including a black-box trace
  created with sp_trace_create option 8. Reads rollover files through
  sys.fn_trace_gettable. @Level = 'default' returns trace metadata, a summary
  by event and category, and recent key events. @Level = 'detailed' returns
  trace metadata and a verbose event dump.

  Parameters
    @TraceId         NULL reads the default trace and every other running file
                     trace. A number reads that id from sys.traces.
    @TraceFilePath   Optional .trc path override. When set, events are read
                     from that file (and its rollover siblings) instead of
                     from sys.traces.path.
    @Level           'default' or 'detailed'.
    @Hours           Lookback window in hours. NULL keeps every event in the
                     rollover files that were opened. Default 24.
    @EventCategory   Optional exact match on sys.trace_categories.name.
    @DatabaseName    Optional exact match on DatabaseName.
    @LoginName       Optional exact match on LoginName.
    @TopN            Row cap for the detailed dump and for recent key events.
                     Default 500. 0 returns every matching row.

  Permissions
    ALTER TRACE. sys.traces and sys.fn_trace_gettable both require it.

  Rollover files
    sys.traces.path is the file currently being written, for example
    ...\Log\log_142.trc. Passing that numbered name to fn_trace_gettable with
    DEFAULT looks for log_142_1.trc, not log_141.trc. This procedure strips
    the trailing _NNN suffix, then calls fn_trace_gettable(base_path, DEFAULT)
    so log.trc / blackbox.trc open the rollover chain. If the base file is
    missing, it falls back to the current path with DEFAULT, then opens
    remaining siblings one file at a time. Rowset traces (path IS NULL) are
    skipped. When no file trace is running, the procedure returns a Message
    row and does not raise.

    sys.fn_trace_getinfo returns traceid, property, and value. It has no path
    column. Trace file locations come from sys.traces.path.

  Duration and CPU
    Trace Duration is microseconds. Trace CPU is milliseconds. Both are
    reported in seconds.

  This is not the Performance Tuning Framework trace. StartPerformanceTrace
  and ShowTraceInfo use PerformanceTraceControl. ShowBlackBox reads the
  server default trace and other file traces directly.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.ShowBlackBox') IS NOT NULL
BEGIN
    PRINT 'Dropping: ShowBlackBox'
    DROP PROCEDURE dbo.ShowBlackBox
END
GO

PRINT 'Creating: ShowBlackBox'
GO

CREATE PROCEDURE dbo.ShowBlackBox
(
    @TraceId        int            = NULL,
    @TraceFilePath  nvarchar(4000) = NULL,
    @Level          varchar(20)    = 'default',
    @Hours          int            = 24,
    @EventCategory  nvarchar(128)  = NULL,
    @DatabaseName   sysname        = NULL,
    @LoginName      sysname        = NULL,
    @TopN           int            = 500
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: 2026-12-27
-- Author:       William McEvoy
-- Description:  Dumps the SQL Server default trace and any active black-box or file traces from
--               sys.traces. Default level returns metadata, an event/category summary, and recent
--               key events. Detailed level returns metadata and a verbose event dump. Duration
--               and CPU are reported in seconds. Requires ALTER TRACE and SQL Server 2019 or later.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: 2026-12-27
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET XACT_ABORT OFF

DECLARE
    @MajorVersion         tinyint,
    @ProductVersion       varchar(30),
    @DefaultTraceEnabled  int,
    @Message              nvarchar(max),
    @CutoffTime           datetime,
    @RowLimit             int,
    @RowID                int,
    @CurrentTraceID       int,
    @CurrentPath          nvarchar(260),
    @BasePath             nvarchar(260),
    @MaxFiles             int,
    @IsRollover           bit,
    @IsDefault            bit,
    @IsBlackBox           bit,
    @TraceRole            nvarchar(20),
    @TraceStatus          nvarchar(10),
    @FileName             nvarchar(260),
    @Directory            nvarchar(260),
    @Stem                 nvarchar(260),
    @BaseStem             nvarchar(260),
    @Suffix               nvarchar(20),
    @Sequence             int,
    @FileWindow           int,
    @Lowest               int,
    @n                    int,
    @Candidate            nvarchar(260),
    @PosBack              int,
    @PosFwd               int,
    @Pos                  int,
    @RevUs                int,
    @ReadOk               bit,
    @LoadedForTrace       int,
    @ErrNum               int,
    @ErrMsg               nvarchar(4000),
    @ErrorID              int,
    @Banner               nvarchar(max),
    @FilePathToRead       nvarchar(260),
    @BasePathToRead       nvarchar(260),
    @UseDefaultFiles      bit,
    @NumberFiles          int,
    @ChainOpened          bit,
    @IsActiveFile         bit

DECLARE @FileErrors TABLE
(
    ErrorID      int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID      int NULL,
    FilePath     nvarchar(260) NULL,
    ErrorNumber  int NULL,
    ErrorMessage nvarchar(4000) NULL,
    IsActiveFile bit NOT NULL
)

SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint, LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))

IF @MajorVersion < 15
BEGIN
    RAISERROR('ShowBlackBox requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

SET @Level = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'default'))))
SET @TraceFilePath = NULLIF(LTRIM(RTRIM(@TraceFilePath)), N'')
SET @EventCategory = NULLIF(LTRIM(RTRIM(@EventCategory)), N'')
SET @DatabaseName = NULLIF(LTRIM(RTRIM(@DatabaseName)), N'')
SET @LoginName = NULLIF(LTRIM(RTRIM(@LoginName)), N'')

IF @Level NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    RETURN
END

IF @Hours IS NOT NULL AND @Hours < 0
BEGIN
    RAISERROR('@Hours must be NULL (all available events) or a non-negative lookback in hours.', 16, 1)
    RETURN
END

IF @TopN IS NULL
    SET @TopN = 500

IF @TopN < 0
BEGIN
    RAISERROR('@TopN must be 0 (every matching event) or a positive row limit.', 16, 1)
    RETURN
END

IF @Hours IS NULL
    SET @CutoffTime = NULL
ELSE
    SET @CutoffTime = DATEADD(HOUR, -@Hours, GETDATE())

IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER TRACE'), 0) <> 1
BEGIN
    SET @Message = N'ShowBlackBox needs ALTER TRACE on this server. The current login cannot list sys.traces or read trace files. Grant ALTER TRACE, then run the procedure again.'
    PRINT @Message
    SELECT Message = @Message
    RETURN
END

IF OBJECT_ID('tempdb..#Candidates') IS NOT NULL
    DROP TABLE #Candidates

CREATE TABLE #Candidates
(
    RowID              int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID            int NULL,
    Status             int NULL,
    TracePath          nvarchar(260) NULL,
    MaxSize            bigint NULL,
    StopTime           datetime NULL,
    MaxFiles           int NULL,
    IsRowset           bit NOT NULL,
    IsRollover         bit NOT NULL,
    IsShutdown         bit NULL,
    IsDefault          bit NOT NULL,
    IsBlackBox         bit NOT NULL,
    BufferCount        int NULL,
    BufferSize         int NULL,
    FilePosition       bigint NULL,
    ReaderSpid         int NULL,
    TraceStartTime     datetime NULL,
    LastEventTime      datetime NULL,
    EventCount         bigint NULL,
    DroppedEventCount  int NULL,
    TraceRole          nvarchar(20) NOT NULL,
    TraceStatus        nvarchar(10) NOT NULL
)

IF @TraceFilePath IS NOT NULL
BEGIN
    INSERT INTO #Candidates
    (
        TraceID, Status, TracePath, MaxSize, StopTime, MaxFiles, IsRowset, IsRollover,
        IsShutdown, IsDefault, IsBlackBox, BufferCount, BufferSize, FilePosition, ReaderSpid,
        TraceStartTime, LastEventTime, EventCount, DroppedEventCount, TraceRole, TraceStatus
    )
    VALUES
    (
        @TraceId, NULL, CONVERT(nvarchar(260), @TraceFilePath), NULL, NULL, NULL, 0, 1,
        NULL, 0, CASE WHEN LOWER(@TraceFilePath) LIKE N'%blackbox%.trc' THEN 1 ELSE 0 END,
        NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        CASE WHEN LOWER(@TraceFilePath) LIKE N'%blackbox%.trc' THEN N'Black box' ELSE N'File override' END,
        N'Override'
    )
END
ELSE
BEGIN
    BEGIN TRY
        INSERT INTO #Candidates
        (
            TraceID, Status, TracePath, MaxSize, StopTime, MaxFiles, IsRowset, IsRollover,
            IsShutdown, IsDefault, IsBlackBox, BufferCount, BufferSize, FilePosition, ReaderSpid,
            TraceStartTime, LastEventTime, EventCount, DroppedEventCount, TraceRole, TraceStatus
        )
        SELECT
            t.id,
            t.status,
            NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(260), t.path))), N''),
            t.max_size,
            t.stop_time,
            t.max_files,
            CASE WHEN t.is_rowset = 1 OR NULLIF(LTRIM(RTRIM(CONVERT(nvarchar(260), t.path))), N'') IS NULL THEN 1 ELSE 0 END,
            CASE WHEN t.is_rollover = 1 THEN 1 ELSE 0 END,
            t.is_shutdown,
            CASE WHEN t.is_default = 1 THEN 1 ELSE 0 END,
            CASE
                WHEN fn.FileNameLower = N'blackbox.trc' THEN 1
                WHEN bb.BlackBoxSuffix IS NOT NULL AND bb.BlackBoxSuffix NOT LIKE N'%[^0-9]%' THEN 1
                ELSE 0
            END,
            t.buffer_count,
            t.buffer_size,
            t.file_position,
            t.reader_spid,
            t.start_time,
            t.last_event_time,
            t.event_count,
            t.dropped_event_count,
            N'File trace',
            CASE WHEN t.status = 1 THEN N'Running' ELSE N'Stopped' END
          FROM sys.traces AS t
         CROSS APPLY
         (
            SELECT FileNameLower =
                LOWER(
                    CASE
                        WHEN t.path IS NULL THEN N''
                        WHEN CHARINDEX(N'\', REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\')) = 0 THEN CONVERT(nvarchar(260), t.path)
                        ELSE RIGHT(CONVERT(nvarchar(260), t.path), CHARINDEX(N'\', REVERSE(REPLACE(CONVERT(nvarchar(260), t.path), N'/', N'\'))) - 1)
                    END
                )
         ) AS fn
         CROSS APPLY
         (
            SELECT BlackBoxSuffix =
                CASE
                    WHEN LEN(fn.FileNameLower) > 13
                     AND RIGHT(fn.FileNameLower, 4) = N'.trc'
                     AND LEFT(fn.FileNameLower, 9) = N'blackbox_'
                    THEN SUBSTRING(fn.FileNameLower, 10, LEN(fn.FileNameLower) - 13)
                    ELSE NULL
                END
         ) AS bb
         WHERE (@TraceId IS NOT NULL AND t.id = @TraceId)
            OR (@TraceId IS NULL AND (t.is_default = 1 OR t.status = 1))
         ORDER BY
            CASE WHEN t.is_default = 1 THEN 0 ELSE 1 END,
            t.id
    END TRY
    BEGIN CATCH
        SET @Message = N'Could not read sys.traces. ' + ERROR_MESSAGE() + N' ShowBlackBox requires ALTER TRACE.'
        PRINT @Message
        SELECT Message = @Message
        RETURN
    END CATCH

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
        -- Filename detection above still marks a blackbox.trc path.
    END CATCH

    UPDATE #Candidates
       SET TraceRole = CASE
                           WHEN IsDefault = 1 THEN N'Default trace'
                           WHEN IsBlackBox = 1 THEN N'Black box'
                           WHEN IsRowset = 1 THEN N'Rowset trace'
                           ELSE N'File trace'
                       END
END

IF @TraceId IS NOT NULL AND @TraceFilePath IS NULL AND NOT EXISTS (SELECT 1 FROM #Candidates)
BEGIN
    SET @Message = N'Trace ' + CONVERT(nvarchar(11), @TraceId) + N' was not found in sys.traces.'
    PRINT @Message
    SELECT Message = @Message
    RETURN
END

IF NOT EXISTS (SELECT 1 FROM #Candidates)
BEGIN
    SET @DefaultTraceEnabled = NULL
    BEGIN TRY
        SELECT @DefaultTraceEnabled = TRY_CONVERT(int, cfg.value_in_use)
          FROM sys.configurations AS cfg
         WHERE cfg.name = N'default trace enabled'
    END TRY
    BEGIN CATCH
        SET @DefaultTraceEnabled = NULL
    END CATCH

    SET @Message = N'No file trace is running. sys.traces has no default trace and no other active file trace.'
    IF @DefaultTraceEnabled = 0
        SET @Message = @Message + N' sys.configurations shows ''default trace enabled'' = 0.'
    ELSE IF @DefaultTraceEnabled = 1
        SET @Message = @Message + N' ''default trace enabled'' is 1, but sys.traces has no default trace row.'
    SET @Message = @Message + N' Pass @TraceId for a specific trace, or @TraceFilePath to read a .trc file that is still on disk.'
    PRINT @Message
    SELECT Message = @Message
    RETURN
END

IF OBJECT_ID('tempdb..#TraceFiles') IS NOT NULL
    DROP TABLE #TraceFiles

CREATE TABLE #TraceFiles
(
    FileID       int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    TraceID      int NULL,
    FilePath     nvarchar(260) NOT NULL,
    BasePath     nvarchar(260) NOT NULL,
    NumberFiles  int NULL,
    UseDefault   bit NOT NULL,
    IsActiveFile bit NOT NULL,
    TraceRole    nvarchar(20) NOT NULL,
    TraceStatus  nvarchar(10) NOT NULL
)

IF OBJECT_ID('tempdb..#LoadedFiles') IS NOT NULL
    DROP TABLE #LoadedFiles

CREATE TABLE #LoadedFiles
(
    TraceID  int NULL,
    FilePath nvarchar(260) NOT NULL
)

SET @RowID = 0

WHILE 1 = 1
BEGIN
    SELECT @RowID = MIN(RowID)
      FROM #Candidates
     WHERE RowID > @RowID

    IF @RowID IS NULL
        BREAK

    SELECT
        @CurrentTraceID = TraceID,
        @CurrentPath    = TracePath,
        @MaxFiles       = MaxFiles,
        @IsRollover     = IsRollover,
        @IsDefault      = IsDefault,
        @IsBlackBox     = IsBlackBox,
        @TraceRole      = TraceRole,
        @TraceStatus    = TraceStatus
      FROM #Candidates
     WHERE RowID = @RowID

    IF EXISTS (SELECT 1 FROM #Candidates WHERE RowID = @RowID AND (IsRowset = 1 OR TracePath IS NULL))
        CONTINUE

    SET @PosBack = CHARINDEX(N'\', REVERSE(@CurrentPath))
    SET @PosFwd = CHARINDEX(N'/', REVERSE(@CurrentPath))

    IF @PosBack = 0
        SET @Pos = @PosFwd
    ELSE IF @PosFwd = 0
        SET @Pos = @PosBack
    ELSE IF @PosBack < @PosFwd
        SET @Pos = @PosBack
    ELSE
        SET @Pos = @PosFwd

    IF @Pos = 0
    BEGIN
        SET @Directory = N''
        SET @FileName = @CurrentPath
    END
    ELSE
    BEGIN
        SET @FileName = RIGHT(@CurrentPath, @Pos - 1)
        SET @Directory = LEFT(@CurrentPath, LEN(@CurrentPath) - @Pos + 1)
    END

    SET @Sequence = NULL
    SET @Stem = @FileName
    SET @BaseStem = @FileName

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

    IF LEN(@BaseStem) = 0
        SET @BaseStem = @Stem

    SET @BasePath = @Directory + @BaseStem + N'.trc'

    -- Prefer the unnumbered base path with DEFAULT so fn_trace_gettable walks rollover files.
    INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, NumberFiles, UseDefault, IsActiveFile, TraceRole, TraceStatus)
    VALUES (@CurrentTraceID, @BasePath, @BasePath, NULL, 1, CASE WHEN LOWER(@BasePath) = LOWER(@CurrentPath) THEN 1 ELSE 0 END, @TraceRole, @TraceStatus)

    IF LOWER(@BasePath) <> LOWER(@CurrentPath)
    BEGIN
        INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, NumberFiles, UseDefault, IsActiveFile, TraceRole, TraceStatus)
        VALUES (@CurrentTraceID, @CurrentPath, @BasePath, NULL, 1, 1, @TraceRole, @TraceStatus)
    END

    INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, NumberFiles, UseDefault, IsActiveFile, TraceRole, TraceStatus)
    VALUES (@CurrentTraceID, @CurrentPath, @BasePath, 1, 0, 1, @TraceRole, @TraceStatus)

    IF @IsDefault = 1
        SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
    ELSE IF @IsBlackBox = 1
        SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 2)
    ELSE IF @IsRollover = 1 OR @Sequence IS NOT NULL
    BEGIN
        SET @FileWindow = COALESCE(NULLIF(@MaxFiles, 0), 5)
        IF @MaxFiles IS NULL AND @Sequence IS NOT NULL
        BEGIN
            IF @Sequence + 1 < 256
                SET @FileWindow = @Sequence + 1
            ELSE
                SET @FileWindow = 256
        END
    END
    ELSE
        SET @FileWindow = 1

    IF @FileWindow > 256
        SET @FileWindow = 256
    IF @FileWindow < 1
        SET @FileWindow = 1

    IF @Sequence IS NOT NULL AND @FileWindow > 1 AND LEN(@BaseStem) > 0
    BEGIN
        SET @Lowest = @Sequence - @FileWindow + 1
        IF @Lowest < 0
            SET @Lowest = 0
        SET @n = @Sequence
        WHILE @n >= @Lowest
        BEGIN
            IF @n = 0
                SET @Candidate = @Directory + @BaseStem + N'.trc'
            ELSE
                SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'

            IF NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1) AND FilePath = @Candidate AND UseDefault = 0 AND NumberFiles = 1)
            BEGIN
                INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, NumberFiles, UseDefault, IsActiveFile, TraceRole, TraceStatus)
                VALUES (@CurrentTraceID, @Candidate, @BasePath, 1, 0, CASE WHEN LOWER(@Candidate) = LOWER(@CurrentPath) THEN 1 ELSE 0 END, @TraceRole, @TraceStatus)
            END
            SET @n = @n - 1
        END
    END
    ELSE IF @Sequence IS NULL AND (@IsBlackBox = 1 OR @IsRollover = 1) AND @FileWindow > 1 AND LEN(@BaseStem) > 0
    BEGIN
        SET @n = 1
        WHILE @n < @FileWindow
        BEGIN
            SET @Candidate = @Directory + @BaseStem + N'_' + CONVERT(nvarchar(11), @n) + N'.trc'
            IF NOT EXISTS (SELECT 1 FROM #TraceFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1) AND FilePath = @Candidate AND UseDefault = 0)
            BEGIN
                INSERT INTO #TraceFiles (TraceID, FilePath, BasePath, NumberFiles, UseDefault, IsActiveFile, TraceRole, TraceStatus)
                VALUES (@CurrentTraceID, @Candidate, @BasePath, 1, 0, 0, @TraceRole, @TraceStatus)
            END
            SET @n = @n + 1
        END
    END
END

IF EXISTS (SELECT 1 FROM #Candidates WHERE IsRowset = 1 OR TracePath IS NULL)
    PRINT 'A matching trace has no file path and was skipped. Rowset traces cannot be read with fn_trace_gettable.'

IF NOT EXISTS (SELECT 1 FROM #TraceFiles)
BEGIN
    SET @Message = N'No file trace is available to read. Matching traces are rowset traces, or sys.traces.path is NULL.'
    PRINT @Message
    SELECT
        TraceId = TraceID,
        Status,
        Path = TracePath,
        MaxSizeMB = MaxSize,
        StopTime,
        MaxFiles,
        IsRowset,
        IsRollover,
        IsShutdown,
        IsDefault,
        IsBlackBox,
        BufferCount,
        BufferSizeKB = BufferSize,
        FilePosition,
        ReaderSpid,
        StartTime = TraceStartTime,
        LastEventTime,
        EventCount,
        DroppedEventCount,
        TraceRole,
        TraceStatus
      FROM #Candidates
     ORDER BY CASE WHEN IsDefault = 1 THEN 0 ELSE 1 END, TraceID
    SELECT Message = @Message
    RETURN
END

IF OBJECT_ID('tempdb..#Events') IS NOT NULL
    DROP TABLE #Events

CREATE TABLE #Events
(
    TraceID          int            NULL,
    TraceRole        nvarchar(20)   NOT NULL,
    TraceStatus      nvarchar(10)   NOT NULL,
    SourceFile       nvarchar(260)  NOT NULL,
    EventClass       int            NULL,
    EventSubClass    int            NULL,
    TextData         nvarchar(max)  NULL,
    DatabaseID       int            NULL,
    DatabaseName     nvarchar(256)  NULL,
    ObjectName       nvarchar(256)  NULL,
    LoginName        nvarchar(256)  NULL,
    HostName         nvarchar(256)  NULL,
    ApplicationName  nvarchar(256)  NULL,
    SPID             int            NULL,
    Duration         bigint         NULL,
    CPU              int            NULL,
    Reads            bigint         NULL,
    Writes           bigint         NULL,
    RowCounts        bigint         NULL,
    StartTime        datetime       NULL,
    EndTime          datetime       NULL,
    EventSequence    bigint         NULL,
    Error            int            NULL,
    Severity         int            NULL,
    Success          int            NULL,
    DatabaseFileName nvarchar(260)  NULL,
    IntegerData      bigint         NULL,
    SessionLoginName nvarchar(256)  NULL,
    NTUserName       nvarchar(256)  NULL,
    NTDomainName     nvarchar(256)  NULL,
    ObjectType       int            NULL,
    IndexID          int            NULL
)

DECLARE @FileID int
SET @FileID = 0
SET @ChainOpened = 0
SET @CurrentTraceID = NULL

WHILE 1 = 1
BEGIN
    SELECT @FileID = MIN(FileID)
      FROM #TraceFiles
     WHERE FileID > @FileID

    IF @FileID IS NULL
        BREAK

    SELECT
        @CurrentTraceID  = TraceID,
        @FilePathToRead  = FilePath,
        @BasePathToRead  = BasePath,
        @NumberFiles     = NumberFiles,
        @UseDefaultFiles = UseDefault,
        @IsActiveFile    = IsActiveFile,
        @TraceRole       = TraceRole,
        @TraceStatus     = TraceStatus
      FROM #TraceFiles
     WHERE FileID = @FileID

    IF @FileID = (SELECT MIN(FileID) FROM #TraceFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1))
        SET @ChainOpened = 0

    -- Once the unnumbered base path opened with DEFAULT, skip later fallbacks for this trace.
    IF @ChainOpened = 1
        CONTINUE

    IF EXISTS (SELECT 1 FROM #LoadedFiles WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1) AND FilePath = @FilePathToRead)
        CONTINUE

    SET @ReadOk = 0
    BEGIN TRY
        IF @UseDefaultFiles = 1
        BEGIN
            INSERT INTO #Events
            (
                TraceID, TraceRole, TraceStatus, SourceFile,
                EventClass, EventSubClass, TextData, DatabaseID, DatabaseName,
                ObjectName, LoginName, HostName, ApplicationName, SPID,
                Duration, CPU, Reads, Writes, RowCounts,
                StartTime, EndTime, EventSequence, Error, Severity, Success,
                DatabaseFileName, IntegerData, SessionLoginName, NTUserName, NTDomainName,
                ObjectType, IndexID
            )
            SELECT
                @CurrentTraceID,
                @TraceRole,
                @TraceStatus,
                @FilePathToRead,
                tr.EventClass,
                tr.EventSubClass,
                CONVERT(nvarchar(max), tr.TextData),
                tr.DatabaseID,
                CONVERT(nvarchar(256), tr.DatabaseName),
                CONVERT(nvarchar(256), tr.ObjectName),
                CONVERT(nvarchar(256), tr.LoginName),
                CONVERT(nvarchar(256), tr.HostName),
                CONVERT(nvarchar(256), tr.ApplicationName),
                tr.SPID,
                tr.Duration,
                tr.CPU,
                tr.Reads,
                tr.Writes,
                tr.RowCounts,
                tr.StartTime,
                tr.EndTime,
                tr.EventSequence,
                tr.Error,
                tr.Severity,
                tr.Success,
                CONVERT(nvarchar(260), tr.FileName),
                CONVERT(bigint, tr.IntegerData),
                CONVERT(nvarchar(256), tr.SessionLoginName),
                CONVERT(nvarchar(256), tr.NTUserName),
                CONVERT(nvarchar(256), tr.NTDomainName),
                tr.ObjectType,
                tr.IndexID
              FROM sys.fn_trace_gettable(@FilePathToRead, DEFAULT) AS tr
             WHERE (@CutoffTime IS NULL OR COALESCE(tr.StartTime, tr.EndTime) >= @CutoffTime)
               AND (@DatabaseName IS NULL OR tr.DatabaseName = @DatabaseName)
               AND (@LoginName IS NULL OR tr.LoginName = @LoginName)
        END
        ELSE
        BEGIN
            INSERT INTO #Events
            (
                TraceID, TraceRole, TraceStatus, SourceFile,
                EventClass, EventSubClass, TextData, DatabaseID, DatabaseName,
                ObjectName, LoginName, HostName, ApplicationName, SPID,
                Duration, CPU, Reads, Writes, RowCounts,
                StartTime, EndTime, EventSequence, Error, Severity, Success,
                DatabaseFileName, IntegerData, SessionLoginName, NTUserName, NTDomainName,
                ObjectType, IndexID
            )
            SELECT
                @CurrentTraceID,
                @TraceRole,
                @TraceStatus,
                @FilePathToRead,
                tr.EventClass,
                tr.EventSubClass,
                CONVERT(nvarchar(max), tr.TextData),
                tr.DatabaseID,
                CONVERT(nvarchar(256), tr.DatabaseName),
                CONVERT(nvarchar(256), tr.ObjectName),
                CONVERT(nvarchar(256), tr.LoginName),
                CONVERT(nvarchar(256), tr.HostName),
                CONVERT(nvarchar(256), tr.ApplicationName),
                tr.SPID,
                tr.Duration,
                tr.CPU,
                tr.Reads,
                tr.Writes,
                tr.RowCounts,
                tr.StartTime,
                tr.EndTime,
                tr.EventSequence,
                tr.Error,
                tr.Severity,
                tr.Success,
                CONVERT(nvarchar(260), tr.FileName),
                CONVERT(bigint, tr.IntegerData),
                CONVERT(nvarchar(256), tr.SessionLoginName),
                CONVERT(nvarchar(256), tr.NTUserName),
                CONVERT(nvarchar(256), tr.NTDomainName),
                tr.ObjectType,
                tr.IndexID
              FROM sys.fn_trace_gettable(@FilePathToRead, @NumberFiles) AS tr
             WHERE (@CutoffTime IS NULL OR COALESCE(tr.StartTime, tr.EndTime) >= @CutoffTime)
               AND (@DatabaseName IS NULL OR tr.DatabaseName = @DatabaseName)
               AND (@LoginName IS NULL OR tr.LoginName = @LoginName)
        END

        SET @ReadOk = 1
        INSERT INTO #LoadedFiles (TraceID, FilePath) VALUES (@CurrentTraceID, @FilePathToRead)

        -- DEFAULT on the unnumbered base path is the full rollover chain.
        -- DEFAULT on a numbered current file usually returns only that file, so siblings still load.
        IF @UseDefaultFiles = 1 AND LOWER(@FilePathToRead) = LOWER(@BasePathToRead)
            SET @ChainOpened = 1
    END TRY
    BEGIN CATCH
        SET @ErrNum = ERROR_NUMBER()
        SET @ErrMsg = ERROR_MESSAGE()
        IF (
                @IsActiveFile = 1
             OR (
                    @ErrNum <> 567
                    AND @ErrMsg NOT LIKE N'%does not exist%'
                    AND @ErrMsg NOT LIKE N'%not a recognizable trace file%'
                    AND @ErrMsg NOT LIKE N'%Cannot open%'
                    AND @ErrMsg NOT LIKE N'%cannot find the file%'
                )
           )
           AND NOT EXISTS (
                SELECT 1
                  FROM @FileErrors
                 WHERE ISNULL(TraceID, -1) = ISNULL(@CurrentTraceID, -1)
                   AND FilePath = @FilePathToRead
           )
        BEGIN
            INSERT INTO @FileErrors (TraceID, FilePath, ErrorNumber, ErrorMessage, IsActiveFile)
            VALUES (@CurrentTraceID, @FilePathToRead, @ErrNum, @ErrMsg, @IsActiveFile)
        END
    END CATCH
END

IF @EventCategory IS NOT NULL
BEGIN
    DELETE e
      FROM #Events AS e
      LEFT JOIN sys.trace_events AS te
        ON te.trace_event_id = e.EventClass
      LEFT JOIN sys.trace_categories AS tc
        ON tc.category_id = te.category_id
     WHERE tc.name IS NULL
        OR tc.name <> @EventCategory
END

PRINT ' '
PRINT 'SHOW BLACK BOX'
PRINT '=============='
PRINT ' '

SET @RowID = 0
WHILE 1 = 1
BEGIN
    SELECT @RowID = MIN(RowID)
      FROM #Candidates
     WHERE RowID > @RowID

    IF @RowID IS NULL
        BREAK

    SELECT @Banner =
        N'Trace ' + ISNULL(CONVERT(nvarchar(11), TraceID), N'(file)')
        + N' (' + TraceRole + N', ' + TraceStatus + N')  '
        + ISNULL(TracePath, N'(no file path)')
        + CASE WHEN DroppedEventCount > 0 THEN N'  (dropped events: ' + CONVERT(nvarchar(11), DroppedEventCount) + N')' ELSE N'' END
      FROM #Candidates
     WHERE RowID = @RowID
    PRINT @Banner
END

IF @Hours IS NULL
    PRINT 'Lookback: all events in the opened rollover files.'
ELSE
    PRINT 'Lookback hours: ' + CONVERT(varchar(11), @Hours)

IF @EventCategory IS NOT NULL
    PRINT 'Event category: ' + @EventCategory
IF @DatabaseName IS NOT NULL
    PRINT 'Database: ' + @DatabaseName
IF @LoginName IS NOT NULL
    PRINT 'Login: ' + @LoginName

IF EXISTS (SELECT 1 FROM @FileErrors)
BEGIN
    SET @ErrorID = 0
    WHILE 1 = 1
    BEGIN
        SELECT @ErrorID = MIN(ErrorID)
          FROM @FileErrors
         WHERE ErrorID > @ErrorID
        IF @ErrorID IS NULL
            BREAK
        SELECT @Banner = N'Could not read ' + FilePath + N'. ' + ErrorMessage
          FROM @FileErrors
         WHERE ErrorID = @ErrorID
        PRINT @Banner
    END
END

PRINT ' '

-- Result set 1: trace metadata from sys.traces (or the file override).
IF @TraceFilePath IS NULL
BEGIN
    SELECT
        TraceId = t.id,
        t.status,
        t.path,
        MaxSizeMB = t.max_size,
        t.stop_time,
        t.max_files,
        t.is_rowset,
        t.is_rollover,
        t.is_shutdown,
        t.is_default,
        IsBlackBox = CASE WHEN c.IsBlackBox = 1 THEN 1 ELSE 0 END,
        t.buffer_count,
        BufferSizeKB = t.buffer_size,
        t.file_position,
        t.reader_spid,
        t.start_time,
        t.last_event_time,
        t.event_count,
        t.dropped_event_count,
        TraceRole = CASE
                        WHEN t.is_default = 1 THEN N'Default trace'
                        WHEN c.IsBlackBox = 1 THEN N'Black box'
                        WHEN t.is_rowset = 1 THEN N'Rowset trace'
                        ELSE N'File trace'
                    END,
        TraceStatus = CASE WHEN t.status = 1 THEN N'Running' ELSE N'Stopped' END,
        EventsLoaded = (SELECT COUNT(*) FROM #Events AS e WHERE e.TraceID = t.id)
      FROM sys.traces AS t
      LEFT JOIN #Candidates AS c
        ON c.TraceID = t.id
     WHERE @TraceId IS NULL
        OR t.id = @TraceId
     ORDER BY CASE WHEN t.is_default = 1 THEN 0 ELSE 1 END, t.id
END
ELSE
BEGIN
    SELECT
        TraceId = c.TraceID,
        Status = c.Status,
        Path = c.TracePath,
        MaxSizeMB = c.MaxSize,
        StopTime = c.StopTime,
        MaxFiles = c.MaxFiles,
        IsRowset = c.IsRowset,
        IsRollover = c.IsRollover,
        IsShutdown = c.IsShutdown,
        IsDefault = c.IsDefault,
        IsBlackBox = c.IsBlackBox,
        BufferCount = c.BufferCount,
        BufferSizeKB = c.BufferSize,
        FilePosition = c.FilePosition,
        ReaderSpid = c.ReaderSpid,
        StartTime = c.TraceStartTime,
        LastEventTime = c.LastEventTime,
        EventCount = c.EventCount,
        DroppedEventCount = c.DroppedEventCount,
        TraceRole = c.TraceRole,
        TraceStatus = c.TraceStatus,
        EventsLoaded = (SELECT COUNT(*) FROM #Events AS e WHERE ISNULL(e.TraceID, -1) = ISNULL(c.TraceID, -1))
      FROM #Candidates AS c
     ORDER BY c.TraceID
END

IF NOT EXISTS (SELECT 1 FROM #Events)
BEGIN
    IF EXISTS (SELECT 1 FROM @FileErrors)
    BEGIN
        SELECT Message =
            N'Trace ' + ISNULL(CONVERT(nvarchar(11), TraceID), N'(file)')
            + N' could not be read from ' + FilePath
            + N'. ' + ErrorMessage
          FROM @FileErrors
         ORDER BY ErrorID
    END
    ELSE
    BEGIN
        SET @Message = N'The trace files were read, and no events matched the current filters.'
        IF @Hours IS NOT NULL OR @EventCategory IS NOT NULL OR @DatabaseName IS NOT NULL OR @LoginName IS NOT NULL
            SET @Message = @Message + N' Clear @Hours, @EventCategory, @DatabaseName, or @LoginName to widen the search.'
        PRINT @Message
        SELECT Message = @Message
    END
    RETURN
END

IF @TopN = 0
    SET @RowLimit = 2147483647
ELSE
    SET @RowLimit = @TopN

IF @Level = 'default'
BEGIN
    -- Result set 2: summary by event and category.
    SELECT
        TraceId = e.TraceID,
        e.TraceRole,
        EventCategory = tc.name,
        EventName = te.name,
        e.EventClass,
        EventCount = COUNT(*),
        DurationSeconds = CONVERT(decimal(23, 6), SUM(CONVERT(float, ISNULL(e.Duration, 0))) / 1000000e0),
        CpuSeconds = CONVERT(decimal(23, 6), SUM(CONVERT(float, ISNULL(e.CPU, 0))) / 1000e0),
        TotalReads = SUM(ISNULL(e.Reads, 0)),
        TotalWrites = SUM(ISNULL(e.Writes, 0)),
        FirstEventTime = MIN(COALESCE(e.StartTime, e.EndTime)),
        LastEventTime = MAX(COALESCE(e.StartTime, e.EndTime)),
        DistinctDatabases = COUNT(DISTINCT e.DatabaseName),
        DistinctLogins = COUNT(DISTINCT e.LoginName)
      FROM #Events AS e
      LEFT JOIN sys.trace_events AS te
        ON te.trace_event_id = e.EventClass
      LEFT JOIN sys.trace_categories AS tc
        ON tc.category_id = te.category_id
     GROUP BY
        e.TraceID,
        e.TraceRole,
        tc.name,
        te.name,
        e.EventClass
     ORDER BY
        COUNT(*) DESC,
        tc.name,
        te.name

    -- Result set 3: recent key events (security, DDL, file growth, errors, start/stop).
    SELECT TOP (@RowLimit)
        EventTime = COALESCE(e.StartTime, e.EndTime),
        e.StartTime,
        e.EndTime,
        EventName = te.name,
        EventCategory = tc.name,
        Subclass = tsv.subclass_name,
        DatabaseName = COALESCE(NULLIF(e.DatabaseName, N''), DB_NAME(e.DatabaseID)),
        e.LoginName,
        e.SessionLoginName,
        e.HostName,
        e.ApplicationName,
        e.ObjectName,
        e.TextData,
        e.SPID,
        DurationSeconds = CONVERT(decimal(23, 6), CONVERT(float, e.Duration) / 1000000e0),
        CpuSeconds = CONVERT(decimal(23, 6), CONVERT(float, e.CPU) / 1000e0),
        e.Reads,
        e.Writes,
        e.RowCounts,
        e.Error,
        e.Severity,
        e.Success,
        FileGrowthMB = CASE
                           WHEN e.EventClass IN (92, 93) AND e.IntegerData IS NOT NULL
                           THEN CONVERT(decimal(18, 2), (CONVERT(float, e.IntegerData) * 8e0) / 1024e0)
                           ELSE NULL
                       END,
        e.DatabaseFileName,
        e.TraceID,
        e.TraceRole,
        e.EventClass,
        e.EventSubClass,
        e.EventSequence,
        e.SourceFile
      FROM #Events AS e
      LEFT JOIN sys.trace_events AS te
        ON te.trace_event_id = e.EventClass
      LEFT JOIN sys.trace_categories AS tc
        ON tc.category_id = te.category_id
      LEFT JOIN sys.trace_subclass_values AS tsv
        ON tsv.trace_event_id = e.EventClass
       AND tsv.subclass_value = e.EventSubClass
       AND tsv.trace_column_id = 21
     WHERE e.EventClass IN (14, 18, 20, 22, 46, 47, 92, 93, 94, 95, 102, 103, 104, 105, 106, 108, 109, 110, 111, 115, 116, 117, 152, 153, 164)
        OR ISNULL(e.Error, 0) <> 0
        OR ISNULL(e.Severity, 0) >= 11
        OR NOT EXISTS (
            SELECT 1
              FROM #Events AS k
             WHERE k.EventClass IN (14, 18, 20, 22, 46, 47, 92, 93, 94, 95, 102, 103, 104, 105, 106, 108, 109, 110, 111, 115, 116, 117, 152, 153, 164)
                OR ISNULL(k.Error, 0) <> 0
                OR ISNULL(k.Severity, 0) >= 11
        )
     ORDER BY
        COALESCE(e.StartTime, e.EndTime) DESC,
        e.EventSequence DESC,
        e.TraceID
END
ELSE
BEGIN
    -- Result set 2: verbose event dump.
    SELECT TOP (@RowLimit)
        EventTime = COALESCE(e.StartTime, e.EndTime),
        e.StartTime,
        e.EndTime,
        EventName = te.name,
        EventCategory = tc.name,
        Subclass = tsv.subclass_name,
        DatabaseName = COALESCE(NULLIF(e.DatabaseName, N''), DB_NAME(e.DatabaseID)),
        e.DatabaseID,
        e.LoginName,
        e.SessionLoginName,
        e.NTUserName,
        e.NTDomainName,
        e.HostName,
        e.ApplicationName,
        e.ObjectName,
        e.ObjectType,
        e.IndexID,
        e.TextData,
        e.SPID,
        DurationSeconds = CONVERT(decimal(23, 6), CONVERT(float, e.Duration) / 1000000e0),
        CpuSeconds = CONVERT(decimal(23, 6), CONVERT(float, e.CPU) / 1000e0),
        e.Reads,
        e.Writes,
        e.RowCounts,
        e.Error,
        e.Severity,
        e.Success,
        FileGrowthMB = CASE
                           WHEN e.EventClass IN (92, 93) AND e.IntegerData IS NOT NULL
                           THEN CONVERT(decimal(18, 2), (CONVERT(float, e.IntegerData) * 8e0) / 1024e0)
                           ELSE NULL
                       END,
        e.IntegerData,
        e.DatabaseFileName,
        e.TraceID,
        e.TraceRole,
        e.TraceStatus,
        e.EventClass,
        e.EventSubClass,
        e.EventSequence,
        e.SourceFile
      FROM #Events AS e
      LEFT JOIN sys.trace_events AS te
        ON te.trace_event_id = e.EventClass
      LEFT JOIN sys.trace_categories AS tc
        ON tc.category_id = te.category_id
      LEFT JOIN sys.trace_subclass_values AS tsv
        ON tsv.trace_event_id = e.EventClass
       AND tsv.subclass_value = e.EventSubClass
       AND tsv.trace_column_id = 21
     ORDER BY
        COALESCE(e.StartTime, e.EndTime) DESC,
        e.EventSequence DESC,
        e.TraceID,
        e.SourceFile
END
GO

PRINT 'Procedure created successfully.'
GO
