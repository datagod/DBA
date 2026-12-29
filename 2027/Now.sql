/*
  Now.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.Now;
    EXEC dbo.Now @Database = N'YourDatabase';
    EXEC dbo.Now @IncludeSleeping = 1;
    EXEC dbo.Now @Print = 1;
    EXEC dbo.Now @WaitIfBlocked = 1, @WaitSeconds = 3;

  Snapshot of what the instance is doing right now: active sessions,
  blockers, the batch they submitted, the SQL currently running, and
  pending file I/O. Default output is result sets for SSMS. Sleeping
  sessions are omitted unless they are blocking, blocked, holding an
  open transaction, or @IncludeSleeping = 1. Durations are seconds.
  The three-second pause after blocking is off unless @WaitIfBlocked = 1.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.Now') IS NOT NULL
BEGIN
    PRINT 'Dropping: Now'
    DROP PROCEDURE dbo.Now
END
GO

PRINT 'Creating: Now'
GO

CREATE PROCEDURE dbo.Now
(
    @Database        sysname = NULL,
    @IncludeSleeping bit     = 0,
    @Print           bit     = 0,
    @WaitIfBlocked   bit     = 0,
    @WaitSeconds     tinyint = 3
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: February 11, 2007
-- Author:       Bill McEvoy
-- Description:  Produces a report of current SQL Server activity. Each session that is
--               actively running, blocking, or blocked is listed with login, host, database,
--               I/O, CPU, the input buffer, and the SQL currently executing.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: April 22, 2014
-- Author:       Bill McEvoy
-- Reason:       Wrap database names in square brackets so names with spaces and other
--               non-alphanumeric characters display correctly.
---------------------------------------------------------------------------------------------------
-- Version:      1.2
-- Date Revised: August 16, 2026
-- Author:       Bill McEvoy
-- Reason:       Replace master.dbo.sysprocesses, ::fn_get_sql, and the old 20-byte sql_handle
--               with sys.dm_exec_sessions, sys.dm_exec_requests, sys.dm_exec_connections,
--               and sys.dm_exec_sql_text. Those DMVs exist on SQL Server 2012 and later.
--               Pending file I/O now uses sys.master_files instead of sp_msforeachdb.
--               Report layout (PRINT banners and SELECT result sets) is unchanged.
---------------------------------------------------------------------------------------------------
-- Version:      2.0
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Rewrite for SQL Server 2019 and later. Replaces the per-session cursor and
--               DBCC INPUTBUFFER with set-based reads of sys.dm_exec_sessions,
--               sys.dm_exec_requests, sys.dm_exec_connections, sys.dm_exec_input_buffer,
--               sys.dm_exec_sql_text, sys.dm_exec_query_memory_grants,
--               sys.dm_db_session_space_usage, sys.dm_tran_session_transactions, and
--               sys.dm_io_pending_io_requests. Shows the exact running statement from
--               statement_start_offset and statement_end_offset beside the full batch and
--               input buffer. Identifies head blockers and the blocking chain, including
--               sleeping sessions that hold open transactions. Reports wait, elapsed, CPU,
--               reads, memory grant, DOP, tempdb, and open-transaction context in seconds.
--               Default output is result sets; @Print = 1 adds the original-style banners.
--               The three-second WAITFOR is optional and off by default. Avoids TRY_CONVERT,
--               TRY_CAST, and TRY_PARSE so the procedure creates and runs at compatibility
--               level 100. ElapsedSeconds and OpenTranSeconds cap at 24 days (2073600 seconds)
--               so DATEDIFF(millisecond) cannot overflow. Procedures/Now.sql remains the SQL
--               Server 2012 variant.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED
SET DEADLOCK_PRIORITY LOW
SET LOCK_TIMEOUT 3000
DECLARE
    @MajorVersion       tinyint,
    @Version            varchar(10),
    @DatabaseId         int,
    @SnapshotTime       datetime,
    @StartedAt          datetime,
    @TotalSessions      int,
    @ActiveSessions     int,
    @BlockedSessions    int,
    @HeadBlockers       int,
    @SleepingOpenTran   int,
    @ListedSessions     int,
    @PendingIoRequests  int,
    @SnapshotSeconds    decimal(12, 3),
    @Delay              varchar(8),
    @PrintLine          nvarchar(400)
SET @Version = '2.0'
SET @StartedAt = GETDATE()
SET @SnapshotTime = @StartedAt
SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('Now requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
IF @Database IS NOT NULL
BEGIN
    SET @Database = LTRIM(RTRIM(@Database))
    IF @Database = N''
        SET @Database = NULL
END
IF @Database IS NOT NULL
BEGIN
    SET @DatabaseId = DB_ID(@Database)
    IF @DatabaseId IS NULL
    BEGIN
        RAISERROR('Database %s was not found.', 16, 1, @Database)
        RETURN
    END
END
IF @WaitSeconds IS NULL
    SET @WaitSeconds = 3
IF OBJECT_ID('tempdb..#Requests') IS NOT NULL DROP TABLE #Requests
IF OBJECT_ID('tempdb..#Sessions') IS NOT NULL DROP TABLE #Sessions
IF OBJECT_ID('tempdb..#Connections') IS NOT NULL DROP TABLE #Connections
IF OBJECT_ID('tempdb..#Space') IS NOT NULL DROP TABLE #Space
IF OBJECT_ID('tempdb..#Grants') IS NOT NULL DROP TABLE #Grants
IF OBJECT_ID('tempdb..#Trans') IS NOT NULL DROP TABLE #Trans
IF OBJECT_ID('tempdb..#Wanted') IS NOT NULL DROP TABLE #Wanted
IF OBJECT_ID('tempdb..#Activity') IS NOT NULL DROP TABLE #Activity
IF OBJECT_ID('tempdb..#Chain') IS NOT NULL DROP TABLE #Chain
IF OBJECT_ID('tempdb..#PendingIO') IS NOT NULL DROP TABLE #PendingIO
CREATE TABLE #Requests
(
    session_id                     int            NOT NULL,
    request_id                     int            NOT NULL,
    database_id                    smallint       NULL,
    status                         nvarchar(30)   NULL,
    command                        nvarchar(32)   NULL,
    blocking_session_id            smallint       NULL,
    wait_type                      nvarchar(60)   NULL,
    wait_time                      int            NULL,
    wait_resource                  nvarchar(256)  NULL,
    cpu_time                       int            NULL,
    total_elapsed_time             int            NULL,
    reads                          bigint         NULL,
    writes                         bigint         NULL,
    logical_reads                  bigint         NULL,
    granted_query_memory           int            NULL,
    dop                            smallint       NULL,
    open_transaction_count         int            NULL,
    percent_complete               real           NULL,
    transaction_isolation_level    smallint       NULL,
    start_time                     datetime       NULL,
    statement_start_offset         int            NULL,
    statement_end_offset           int            NULL,
    sql_handle                     varbinary(64)  NULL,
    plan_handle                    varbinary(64)  NULL,
    PRIMARY KEY (session_id, request_id)
)
CREATE TABLE #Sessions
(
    session_id                  int            NOT NULL PRIMARY KEY,
    login_name                  nvarchar(128)  NULL,
    host_name                   nvarchar(128)  NULL,
    program_name                nvarchar(128)  NULL,
    status                      nvarchar(30)   NULL,
    database_id                 smallint       NULL,
    open_transaction_count      int            NULL,
    cpu_time                    int            NULL,
    memory_usage                int            NULL,
    login_time                  datetime       NULL,
    last_request_start_time     datetime       NULL,
    last_request_end_time       datetime       NULL,
    is_user_process             bit            NULL,
    transaction_isolation_level smallint       NULL
)
CREATE TABLE #Connections
(
    session_id              int            NOT NULL PRIMARY KEY,
    phys_reads              bigint         NULL,
    phys_writes             bigint         NULL,
    client_net_address      nvarchar(48)   NULL,
    most_recent_sql_handle  varbinary(64)  NULL
)
CREATE TABLE #Space
(
    session_id     int            NOT NULL PRIMARY KEY,
    tempdb_pages   bigint         NULL
)
CREATE TABLE #Grants
(
    session_id         int            NOT NULL,
    request_id         int            NOT NULL,
    granted_memory_kb  bigint         NULL,
    dop                int            NULL,
    PRIMARY KEY (session_id, request_id)
)
CREATE TABLE #Trans
(
    session_id              int            NOT NULL PRIMARY KEY,
    open_tran_count         int            NULL,
    transaction_begin_time  datetime       NULL
)
CREATE TABLE #Wanted
(
    session_id int NOT NULL PRIMARY KEY
)
CREATE TABLE #Activity
(
    SessionId            int            NOT NULL PRIMARY KEY,
    RequestId            int            NULL,
    BlockedBy            int            NULL,
    HeadBlockerId        int            NULL,
    Role                 varchar(24)    NOT NULL,
    IsBlocker            bit            NOT NULL,
    IsHeadBlocker        bit            NOT NULL,
    LoginName            nvarchar(128)  NULL,
    HostName             nvarchar(128)  NULL,
    ProgramName          nvarchar(128)  NULL,
    DatabaseName         sysname        NULL,
    DatabaseId           int            NULL,
    Status               nvarchar(30)   NULL,
    Command              nvarchar(32)   NULL,
    WaitType             nvarchar(60)   NULL,
    WaitSeconds          decimal(12, 3) NULL,
    WaitResource         nvarchar(256)  NULL,
    ElapsedSeconds       decimal(12, 3) NULL,
    CpuSeconds           decimal(12, 3) NULL,
    Reads                bigint         NULL,
    Writes               bigint         NULL,
    LogicalReads         bigint         NULL,
    GrantMB              decimal(12, 2) NULL,
    Dop                  int            NULL,
    TempdbMB             decimal(12, 2) NULL,
    OpenTranCount        int            NULL,
    OpenTranSeconds      decimal(12, 3) NULL,
    PercentComplete      decimal(6, 2)  NULL,
    IsolationLevel       varchar(20)    NULL,
    ClientAddress        nvarchar(48)   NULL,
    ObjectName           nvarchar(517)  NULL,
    LoginTime            datetime       NULL,
    LastRequestTime      datetime       NULL,
    CurrentStatement     nvarchar(max)  NULL,
    BatchText            nvarchar(max)  NULL,
    InputBuffer          nvarchar(max)  NULL
)
CREATE TABLE #Chain
(
    HeadSessionId    int            NOT NULL,
    ChainLevel       int            NOT NULL,
    BlockingPath     nvarchar(4000) NOT NULL,
    NodePath         nvarchar(4000) NOT NULL,
    SessionId        int            NOT NULL,
    BlockedBy        int            NULL,
    PRIMARY KEY (HeadSessionId, SessionId)
)
CREATE TABLE #PendingIO
(
    DatabaseName     sysname        NULL,
    FileName         sysname        NULL,
    FilePath         nvarchar(260)  NULL,
    FileId           int            NULL,
    IoType           nvarchar(60)   NULL,
    PendingSeconds   decimal(12, 3) NULL,
    IoPending        bit            NULL,
    IoOffset         bigint         NULL
)
INSERT INTO #Sessions
(
    session_id, login_name, host_name, program_name, status, database_id,
    open_transaction_count, cpu_time, memory_usage, login_time,
    last_request_start_time, last_request_end_time, is_user_process,
    transaction_isolation_level
)
SELECT
    s.session_id,
    s.login_name,
    s.host_name,
    s.program_name,
    s.status,
    s.database_id,
    s.open_transaction_count,
    s.cpu_time,
    s.memory_usage,
    s.login_time,
    s.last_request_start_time,
    s.last_request_end_time,
    s.is_user_process,
    s.transaction_isolation_level
FROM sys.dm_exec_sessions AS s
WHERE s.session_id <> @@SPID
INSERT INTO #Requests
(
    session_id, request_id, database_id, status, command, blocking_session_id,
    wait_type, wait_time, wait_resource, cpu_time, total_elapsed_time, reads,
    writes, logical_reads, granted_query_memory, dop, open_transaction_count,
    percent_complete, transaction_isolation_level, start_time,
    statement_start_offset, statement_end_offset, sql_handle, plan_handle
)
SELECT
    r.session_id,
    r.request_id,
    r.database_id,
    r.status,
    r.command,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time,
    r.wait_resource,
    r.cpu_time,
    r.total_elapsed_time,
    r.reads,
    r.writes,
    r.logical_reads,
    r.granted_query_memory,
    r.dop,
    r.open_transaction_count,
    r.percent_complete,
    r.transaction_isolation_level,
    r.start_time,
    r.statement_start_offset,
    r.statement_end_offset,
    r.sql_handle,
    r.plan_handle
FROM sys.dm_exec_requests AS r
WHERE r.session_id <> @@SPID
INSERT INTO #Connections
(
    session_id, phys_reads, phys_writes, client_net_address, most_recent_sql_handle
)
SELECT
    c.session_id,
    SUM(c.num_reads),
    SUM(c.num_writes),
    MAX(c.client_net_address),
    MAX(latest.most_recent_sql_handle)
FROM sys.dm_exec_connections AS c
OUTER APPLY
(
    SELECT TOP (1) c2.most_recent_sql_handle
    FROM sys.dm_exec_connections AS c2
    WHERE c2.session_id = c.session_id
    ORDER BY c2.connect_time DESC
) AS latest
GROUP BY c.session_id
INSERT INTO #Space (session_id, tempdb_pages)
SELECT
    ssu.session_id,
    ISNULL(ssu.user_objects_alloc_page_count, 0)
        + ISNULL(ssu.internal_objects_alloc_page_count, 0)
        - ISNULL(ssu.user_objects_dealloc_page_count, 0)
        - ISNULL(ssu.internal_objects_dealloc_page_count, 0)
FROM sys.dm_db_session_space_usage AS ssu
WHERE ssu.session_id <> @@SPID
INSERT INTO #Grants (session_id, request_id, granted_memory_kb, dop)
SELECT
    mg.session_id,
    mg.request_id,
    mg.granted_memory_kb,
    mg.dop
FROM sys.dm_exec_query_memory_grants AS mg
WHERE mg.session_id <> @@SPID
INSERT INTO #Trans (session_id, open_tran_count, transaction_begin_time)
SELECT
    st.session_id,
    MAX(st.open_transaction_count),
    MIN(at.transaction_begin_time)
FROM sys.dm_tran_session_transactions AS st
INNER JOIN sys.dm_tran_active_transactions AS at
    ON at.transaction_id = st.transaction_id
WHERE st.session_id <> @@SPID
GROUP BY st.session_id
INSERT INTO #Wanted (session_id)
SELECT DISTINCT x.session_id
FROM
(
    SELECT r.session_id
    FROM #Requests AS r
    INNER JOIN #Sessions AS s
        ON s.session_id = r.session_id
    WHERE s.is_user_process = 1
      AND r.status NOT IN (N'sleeping', N'background')
    UNION
    SELECT r.session_id
    FROM #Requests AS r
    WHERE r.blocking_session_id <> 0
      AND r.blocking_session_id <> r.session_id
    UNION
    SELECT r.blocking_session_id
    FROM #Requests AS r
    WHERE r.blocking_session_id > 0
      AND r.blocking_session_id <> r.session_id
    UNION
    SELECT s.session_id
    FROM #Sessions AS s
    WHERE s.is_user_process = 1
      AND ISNULL(s.open_transaction_count, 0) > 0
    UNION
    SELECT s.session_id
    FROM #Sessions AS s
    WHERE @IncludeSleeping = 1
      AND s.is_user_process = 1
) AS x
WHERE x.session_id IS NOT NULL
  AND x.session_id <> @@SPID
IF @DatabaseId IS NOT NULL
BEGIN
    DELETE w
    FROM #Wanted AS w
    INNER JOIN #Sessions AS s
        ON s.session_id = w.session_id
    OUTER APPLY
    (
        SELECT TOP (1) r.database_id
        FROM #Requests AS r
        WHERE r.session_id = s.session_id
        ORDER BY CASE WHEN r.blocking_session_id <> 0 THEN 0 ELSE 1 END, r.total_elapsed_time DESC, r.request_id
    ) AS r
    WHERE COALESCE(r.database_id, s.database_id) <> @DatabaseId
    WHILE 1 = 1
    BEGIN
        INSERT INTO #Wanted (session_id)
        SELECT DISTINCT x.session_id
        FROM
        (
            SELECT r.blocking_session_id AS session_id
            FROM #Requests AS r
            INNER JOIN #Wanted AS w
                ON w.session_id = r.session_id
            WHERE r.blocking_session_id > 0
              AND r.blocking_session_id <> r.session_id
            UNION
            SELECT r.session_id
            FROM #Requests AS r
            INNER JOIN #Wanted AS w
                ON w.session_id = r.blocking_session_id
            WHERE r.blocking_session_id <> r.session_id
        ) AS x
        WHERE x.session_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM #Wanted AS y WHERE y.session_id = x.session_id)
        IF @@ROWCOUNT = 0
            BREAK
    END
END
INSERT INTO #Activity
(
    SessionId, RequestId, BlockedBy, HeadBlockerId, Role, IsBlocker, IsHeadBlocker,
    LoginName, HostName, ProgramName, DatabaseName, DatabaseId, Status, Command,
    WaitType, WaitSeconds, WaitResource, ElapsedSeconds, CpuSeconds, Reads, Writes,
    LogicalReads, GrantMB, Dop, TempdbMB, OpenTranCount, OpenTranSeconds,
    PercentComplete, IsolationLevel, ClientAddress, ObjectName, LoginTime,
    LastRequestTime, CurrentStatement, BatchText, InputBuffer
)
SELECT
    s.session_id,
    r.request_id,
    CASE
        WHEN r.blocking_session_id IS NULL OR r.blocking_session_id = 0 OR r.blocking_session_id = s.session_id THEN NULL
        ELSE r.blocking_session_id
    END,
    NULL,
    'Running',
    CASE WHEN EXISTS (
        SELECT 1 FROM #Requests AS b
        WHERE b.blocking_session_id = s.session_id
          AND b.blocking_session_id <> b.session_id
    ) THEN 1 ELSE 0 END,
    0,
    s.login_name,
    s.host_name,
    s.program_name,
    DB_NAME(COALESCE(r.database_id, s.database_id)),
    COALESCE(r.database_id, s.database_id),
    COALESCE(r.status, s.status),
    r.command,
    COALESCE(r.wait_type, NULL),
    CAST(CASE WHEN r.session_id IS NULL THEN NULL ELSE ISNULL(r.wait_time, 0) / 1000.0 END AS decimal(12, 3)),
    r.wait_resource,
    CAST(
        CASE
            WHEN r.total_elapsed_time IS NOT NULL THEN r.total_elapsed_time / 1000.0
            WHEN s.last_request_start_time IS NULL THEN NULL
            WHEN s.last_request_start_time <= DATEADD(day, -24, @SnapshotTime) THEN 2073600
            ELSE DATEDIFF(millisecond, CASE WHEN s.last_request_start_time <= DATEADD(day, -24, @SnapshotTime) THEN @SnapshotTime ELSE s.last_request_start_time END, @SnapshotTime) / 1000.0
        END AS decimal(12, 3)),
    CAST(COALESCE(r.cpu_time, s.cpu_time, 0) / 1000.0 AS decimal(12, 3)),
    COALESCE(r.reads, c.phys_reads, 0),
    COALESCE(r.writes, c.phys_writes, 0),
    ISNULL(r.logical_reads, 0),
    CAST(COALESCE(g.granted_memory_kb / 1024.0, r.granted_query_memory * 8.0 / 1024.0) AS decimal(12, 2)),
    COALESCE(g.dop, r.dop),
    CAST(ISNULL(sp.tempdb_pages, 0) * 8.0 / 1024.0 AS decimal(12, 2)),
    COALESCE(r.open_transaction_count, s.open_transaction_count, t.open_tran_count, 0),
    CAST(CASE
            WHEN t.transaction_begin_time IS NULL THEN NULL
            WHEN t.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN 2073600
            ELSE DATEDIFF(millisecond, CASE WHEN t.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN @SnapshotTime ELSE t.transaction_begin_time END, @SnapshotTime) / 1000.0
        END AS decimal(12, 3)),
    CAST(NULLIF(r.percent_complete, 0) AS decimal(6, 2)),
    CASE COALESCE(r.transaction_isolation_level, s.transaction_isolation_level)
        WHEN 1 THEN 'ReadUncommitted'
        WHEN 2 THEN 'ReadCommitted'
        WHEN 3 THEN 'RepeatableRead'
        WHEN 4 THEN 'Serializable'
        WHEN 5 THEN 'Snapshot'
        ELSE 'Unspecified'
    END,
    c.client_net_address,
    CASE
        WHEN st.objectid IS NOT NULL THEN QUOTENAME(OBJECT_SCHEMA_NAME(st.objectid, st.dbid)) + N'.' + QUOTENAME(OBJECT_NAME(st.objectid, st.dbid))
        ELSE NULL
    END,
    s.login_time,
    s.last_request_end_time,
    CASE
        WHEN st.encrypted = 1 THEN N'(encrypted)'
        WHEN st.text IS NULL THEN NULL
        WHEN r.statement_start_offset IS NULL THEN st.text
        ELSE SUBSTRING(
            st.text,
            (r.statement_start_offset / 2) + 1,
            CASE
                WHEN r.statement_end_offset IS NULL OR r.statement_end_offset < r.statement_start_offset THEN 2147483647
                ELSE ((r.statement_end_offset - r.statement_start_offset) / 2) + 1
            END)
    END,
    CASE WHEN st.encrypted = 1 THEN N'(encrypted)' ELSE st.text END,
    ib.event_info
FROM #Wanted AS w
INNER JOIN #Sessions AS s
    ON s.session_id = w.session_id
OUTER APPLY
(
    SELECT TOP (1) req.*
    FROM #Requests AS req
    WHERE req.session_id = s.session_id
    ORDER BY CASE WHEN req.blocking_session_id <> 0 AND req.blocking_session_id <> req.session_id THEN 0 ELSE 1 END,
             req.total_elapsed_time DESC,
             req.request_id
) AS r
LEFT JOIN #Connections AS c
    ON c.session_id = s.session_id
LEFT JOIN #Space AS sp
    ON sp.session_id = s.session_id
LEFT JOIN #Grants AS g
    ON g.session_id = s.session_id
   AND g.request_id = ISNULL(r.request_id, 0)
LEFT JOIN #Trans AS t
    ON t.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(COALESCE(r.sql_handle, c.most_recent_sql_handle)) AS st
OUTER APPLY sys.dm_exec_input_buffer(s.session_id, r.request_id) AS ib
UPDATE a
SET
    IsHeadBlocker = CASE WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL THEN 1 ELSE 0 END,
    Role = CASE
        WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL AND a.Status = N'sleeping' THEN 'SleepingHeadBlocker'
        WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL THEN 'HeadBlocker'
        WHEN a.BlockedBy IS NOT NULL THEN 'Blocked'
        WHEN a.IsBlocker = 1 THEN 'Blocker'
        WHEN ISNULL(a.OpenTranCount, 0) > 0 AND (a.RequestId IS NULL OR a.Status = N'sleeping') THEN 'SleepingOpenTran'
        WHEN a.RequestId IS NOT NULL AND a.Status NOT IN (N'sleeping', N'background') THEN 'Running'
        ELSE ISNULL(a.Status, 'Unknown')
    END
FROM #Activity AS a
;WITH ChainWalk AS
(
    SELECT
        HeadSessionId = a.SessionId,
        ChainLevel    = 0,
        BlockingPath  = CONVERT(nvarchar(4000), CONVERT(varchar(12), a.SessionId)),
        NodePath      = CONVERT(nvarchar(4000), N'|' + CONVERT(varchar(12), a.SessionId) + N'|'),
        SessionId     = a.SessionId,
        BlockedBy     = a.BlockedBy
    FROM #Activity AS a
    WHERE a.IsHeadBlocker = 1
    UNION ALL
    SELECT
        w.HeadSessionId,
        w.ChainLevel + 1,
        CONVERT(nvarchar(4000), w.BlockingPath + N' -> ' + CONVERT(varchar(12), a.SessionId)),
        CONVERT(nvarchar(4000), w.NodePath + CONVERT(varchar(12), a.SessionId) + N'|'),
        a.SessionId,
        a.BlockedBy
    FROM ChainWalk AS w
    INNER JOIN #Activity AS a
        ON a.BlockedBy = w.SessionId
    WHERE w.ChainLevel < 50
      AND CHARINDEX(N'|' + CONVERT(varchar(12), a.SessionId) + N'|', w.NodePath) = 0
)
INSERT INTO #Chain (HeadSessionId, ChainLevel, BlockingPath, NodePath, SessionId, BlockedBy)
SELECT HeadSessionId, ChainLevel, BlockingPath, NodePath, SessionId, BlockedBy
FROM ChainWalk
OPTION (MAXRECURSION 50)
INSERT INTO #Chain (HeadSessionId, ChainLevel, BlockingPath, NodePath, SessionId, BlockedBy)
SELECT
    a.SessionId,
    0,
    CONVERT(nvarchar(4000), CONVERT(varchar(12), a.SessionId) + N' -> blocked by ' + CONVERT(varchar(12), a.BlockedBy)),
    CONVERT(nvarchar(4000), N'|' + CONVERT(varchar(12), a.SessionId) + N'|'),
    a.SessionId,
    a.BlockedBy
FROM #Activity AS a
WHERE a.BlockedBy < 0
  AND NOT EXISTS (SELECT 1 FROM #Chain AS c WHERE c.SessionId = a.SessionId)
UPDATE a
SET HeadBlockerId = c.HeadSessionId
FROM #Activity AS a
INNER JOIN #Chain AS c
    ON c.SessionId = a.SessionId
INSERT INTO #PendingIO
(
    DatabaseName, FileName, FilePath, FileId, IoType, PendingSeconds, IoPending, IoOffset
)
SELECT
    DB_NAME(COALESCE(vfs.database_id, mf.database_id)),
    mf.name,
    COALESCE(mf.physical_name, ior.io_handle_path),
    COALESCE(vfs.file_id, mf.file_id),
    ior.io_type,
    CAST(ior.io_pending_ms_ticks / 1000.0 AS decimal(12, 3)),
    ior.io_pending,
    ior.io_offset
FROM sys.dm_io_pending_io_requests AS ior
LEFT JOIN sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
    ON vfs.file_handle = ior.io_handle
LEFT JOIN sys.master_files AS mf
    ON mf.database_id = vfs.database_id
   AND mf.file_id = vfs.file_id
WHERE @DatabaseId IS NULL
   OR vfs.database_id = @DatabaseId
   OR mf.database_id = @DatabaseId
SELECT @TotalSessions     = COUNT(*) FROM sys.dm_exec_sessions
SELECT @ListedSessions    = COUNT(*) FROM #Activity
SELECT @ActiveSessions    = COUNT(*) FROM #Activity WHERE RequestId IS NOT NULL AND Status NOT IN (N'sleeping', N'background')
SELECT @BlockedSessions   = COUNT(*) FROM #Activity WHERE BlockedBy IS NOT NULL
SELECT @HeadBlockers      = COUNT(*) FROM #Activity WHERE IsHeadBlocker = 1
SELECT @SleepingOpenTran  = COUNT(*) FROM #Activity WHERE Role IN ('SleepingOpenTran', 'SleepingHeadBlocker')
SELECT @PendingIoRequests = COUNT(*) FROM #PendingIO
SET @SnapshotSeconds = CAST(DATEDIFF(millisecond, @StartedAt, GETDATE()) / 1000.0 AS decimal(12, 3))
IF @Print = 1
BEGIN
    PRINT '===================='
    PRINT '= CURRENT ACTIVITY ='
    PRINT '===================='
    PRINT CONVERT(char(19), @SnapshotTime, 120)
    PRINT 'Version ' + @Version
    PRINT ' '
    SET @PrintLine = N'Active  SPIDs: ' + CONVERT(varchar(8), @ActiveSessions)
    PRINT @PrintLine
    SET @PrintLine = N'Blocked SPIDs: ' + CONVERT(varchar(8), @BlockedSessions)
    PRINT @PrintLine
    SET @PrintLine = N'Head blockers: ' + CONVERT(varchar(8), @HeadBlockers)
    PRINT @PrintLine
    SET @PrintLine = N'Total   SPIDs: ' + CONVERT(varchar(8), @TotalSessions)
    PRINT @PrintLine
    SET @PrintLine = N'Snapshot seconds: ' + CONVERT(varchar(20), @SnapshotSeconds)
    PRINT @PrintLine
END
SELECT
    SnapshotTime      = CONVERT(char(19), @SnapshotTime, 120),
    ProcedureVersion  = @Version,
    ServerName        = @@SERVERNAME,
    FilterDatabase    = @Database,
    ActiveSessions    = @ActiveSessions,
    BlockedSessions   = @BlockedSessions,
    HeadBlockers      = @HeadBlockers,
    SleepingOpenTran  = @SleepingOpenTran,
    ListedSessions    = @ListedSessions,
    TotalSessions     = @TotalSessions,
    PendingIoRequests = @PendingIoRequests,
    SnapshotSeconds   = @SnapshotSeconds
SELECT
    c.HeadSessionId,
    c.ChainLevel,
    c.BlockingPath,
    a.SessionId,
    a.BlockedBy,
    a.Role,
    a.LoginName,
    a.HostName,
    a.DatabaseName,
    a.Status,
    a.WaitType,
    a.WaitSeconds,
    a.OpenTranCount,
    a.OpenTranSeconds,
    a.ElapsedSeconds,
    a.CurrentStatement
FROM #Chain AS c
INNER JOIN #Activity AS a
    ON a.SessionId = c.SessionId
ORDER BY c.HeadSessionId, c.ChainLevel, c.SessionId
SELECT
    a.Role,
    a.SessionId,
    a.RequestId,
    a.BlockedBy,
    a.HeadBlockerId,
    a.LoginName,
    a.HostName,
    a.ProgramName,
    a.DatabaseName,
    a.Status,
    a.Command,
    a.WaitType,
    a.WaitSeconds,
    a.WaitResource,
    a.ElapsedSeconds,
    a.CpuSeconds,
    a.Reads,
    a.Writes,
    a.LogicalReads,
    a.GrantMB,
    a.Dop,
    a.TempdbMB,
    a.OpenTranCount,
    a.OpenTranSeconds,
    a.PercentComplete,
    a.IsolationLevel,
    a.ClientAddress,
    a.ObjectName,
    a.LoginTime,
    a.LastRequestTime
FROM #Activity AS a
ORDER BY
    CASE a.Role
        WHEN 'SleepingHeadBlocker' THEN 0
        WHEN 'HeadBlocker' THEN 1
        WHEN 'Blocker' THEN 2
        WHEN 'Blocked' THEN 3
        WHEN 'SleepingOpenTran' THEN 4
        WHEN 'Running' THEN 5
        ELSE 6
    END,
    a.ElapsedSeconds DESC,
    a.SessionId
SELECT
    a.SessionId,
    a.Role,
    a.ObjectName,
    a.CurrentStatement,
    a.BatchText,
    a.InputBuffer
FROM #Activity AS a
ORDER BY a.SessionId
SELECT
    DatabaseName,
    FileName,
    FilePath,
    FileId,
    IoType,
    PendingSeconds,
    IoPending,
    IoOffset
FROM #PendingIO
ORDER BY PendingSeconds DESC, DatabaseName, FileId
IF @WaitIfBlocked = 1 AND @BlockedSessions > 0 AND @WaitSeconds > 0
BEGIN
    SET @Delay = CONVERT(varchar(8), DATEADD(second, @WaitSeconds, 0), 108)
    WAITFOR DELAY @Delay
END
SET LOCK_TIMEOUT -1
SET DEADLOCK_PRIORITY NORMAL
SET TRANSACTION ISOLATION LEVEL READ COMMITTED
RETURN 0
GO

IF OBJECT_ID('dbo.Now') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
