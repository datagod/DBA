/*
  AnalyzeBlocking.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.AnalyzeBlocking;
    EXEC dbo.AnalyzeBlocking @Database = N'YourDatabase';
    EXEC dbo.AnalyzeBlocking @MinWaitSeconds = 5, @IncludeLocks = 1;
    EXEC dbo.AnalyzeBlocking @IncludePlans = 1, @Level = 'detailed';
    EXEC dbo.AnalyzeBlocking @IncludeHistory = 1, @HistoryHours = 24;
    EXEC dbo.AnalyzeBlocking @Print = 1;

  Analyzes blocked processes on the instance right now and returns the
  detail an expert DBA collects during a blocking incident: chain trees,
  session context, decoded wait resources, locks, transactions, SQL, and
  findings. Optional history reads xml_deadlock_report from system_health
  and blocked_process_report from any Extended Events session that captures
  it (event_file preferred, ring_buffer fallback). VIEW SERVER STATE is
  required. Times are reported in seconds.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.AnalyzeBlocking') IS NOT NULL
BEGIN
    PRINT 'Dropping: AnalyzeBlocking'
    DROP PROCEDURE dbo.AnalyzeBlocking
END
GO

PRINT 'Creating: AnalyzeBlocking'
GO

CREATE PROCEDURE dbo.AnalyzeBlocking
(
    @Database         sysname        = NULL,
    @MinWaitSeconds   decimal(12, 3) = 0,
    @IncludePlans     bit            = 0,
    @IncludeLocks     bit            = 1,
    @IncludeHistory   bit            = 1,
    @HistoryHours     int            = 24,
    @Level            varchar(10)    = 'detailed',
    @Print            bit            = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 31, 2026
-- Author:       William McEvoy
-- Description:  Analyzes blocked processes on the instance at one snapshot time. Returns chain
--               trees, session detail, decoded wait resources, locks, transactions, SQL text,
--               prioritized findings, and optional deadlock / blocked-process history from
--               Extended Events. Requires SQL Server 2019+ and VIEW SERVER STATE. Does not kill
--               sessions or change server configuration.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 31, 2026
-- Author:       William McEvoy
-- Reason:       Initial release. Snapshots DMVs once, walks blocking chains including sleeping
--               heads and waiting tasks with no request, distinguishes CXPACKET self-waits from
--               lock blocking, and creates and runs at compatibility level 100.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED
SET DEADLOCK_PRIORITY LOW
SET LOCK_TIMEOUT 1000
DECLARE
    @MajorVersion              tinyint,
    @Version                   varchar(10),
    @LevelNorm                 varchar(10),
    @DatabaseId                int,
    @SnapshotTime              datetime,
    @StartedAt                 datetime,
    @ElapsedSeconds            decimal(12, 3),
    @BlockedProcessThreshold   int,
    @HeadBlockers              int,
    @BlockedSessions           int,
    @ChainCount                int,
    @SleepingHeadOpenTran      int,
    @ParallelWaitSessions      int,
    @FindingCount              int,
    @DeadlockCount             int,
    @BlockedProcessCount       int,
    @HistoryStartUtc           datetime2(3),
    @HistoryNote               nvarchar(1000),
    @SystemHealthRunning       bit,
    @BlockedProcessXeRunning   bit,
    @Sql                       nvarchar(max),
    @CatchMessage              nvarchar(400),
    @DecodeId                  int,
    @WaitResource              nvarchar(256),
    @WaitType                  nvarchar(60),
    @ResourceDescription       nvarchar(3072),
    @LockResourceType          nvarchar(60),
    @ResourceType              varchar(30),
    @DbId                      int,
    @DbName                    sysname,
    @DbStatus                  nvarchar(60),
    @FileId                    int,
    @PageId                    int,
    @SlotId                    int,
    @HobtId                    bigint,
    @ObjectId                  int,
    @IndexId                   int,
    @AllocUnitId               bigint,
    @SchemaName                sysname,
    @ObjectName                sysname,
    @IndexName                 sysname,
    @Decoded                   nvarchar(1000),
    @Token                     nvarchar(256),
    @Colon1                    int,
    @Colon2                    int,
    @Colon3                    int,
    @SpacePos                  int,
    @ParenPos                  int,
    @NumText                   nvarchar(40),
    @SessionId                 int,
    @RequestId                 int,
    @PlanHandle                varbinary(64),
    @PlanXml                   xml,
    @PlanSource                varchar(40),
    @PrintLine                 nvarchar(4000),
    @XeSession                 sysname,
    @XeKey                     nvarchar(600),
    @XePattern                 nvarchar(400),
    @XeFile                    nvarchar(400),
    @LogDirectory              nvarchar(260),
    @ErrorLogFile              nvarchar(260),
    @Pos                       int,
    @PosBack                   int,
    @PosFwd                    int,
    @TargetXml                 xml,
    @EventXml                  xml,
    @DeadlockXml               xml,
    @BlockedXml                xml,
    @EventTimeUtc              datetime2(3),
    @HistorySource             varchar(40),
    @VictimList                nvarchar(1000),
    @ProcessList               nvarchar(2000),
    @ResourceList              nvarchar(2000),
    @StatementList             nvarchar(max),
    @ObjectList                nvarchar(2000),
    @BlockedSpid               int,
    @BlockingSpid              int,
    @WaitMs                    int,
    @LockMode                  nvarchar(60),
    @BlockedStmt               nvarchar(max),
    @BlockingStmt              nvarchar(max),
    @BlockedWaitResource       nvarchar(256),
    @BlockedLogin              nvarchar(128),
    @BlockingLogin             nvarchar(128),
    @BlockedHost               nvarchar(128),
    @BlockingHost              nvarchar(128),
    @RcsiOffList               nvarchar(1000),
    @ConfigValue               sql_variant
SET @Version = '1.0'
SET @StartedAt = GETDATE()
SET @SnapshotTime = @StartedAt
SET @HistoryNote = N''
SET @DeadlockCount = 0
SET @BlockedProcessCount = 0
SET @SystemHealthRunning = 0
SET @BlockedProcessXeRunning = 0
SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('AnalyzeBlocking requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 0
   AND ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 0
BEGIN
    RAISERROR('AnalyzeBlocking requires VIEW SERVER STATE.', 16, 1)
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
IF @MinWaitSeconds IS NULL OR @MinWaitSeconds < 0
    SET @MinWaitSeconds = 0
IF @IncludePlans IS NULL
    SET @IncludePlans = 0
IF @IncludeLocks IS NULL
    SET @IncludeLocks = 1
IF @IncludeHistory IS NULL
    SET @IncludeHistory = 1
IF @HistoryHours IS NULL OR @HistoryHours < 1
    SET @HistoryHours = 24
IF @HistoryHours > 168
    SET @HistoryHours = 168
IF @Print IS NULL
    SET @Print = 0
SET @LevelNorm = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'detailed'))))
IF @LevelNorm NOT IN ('summary', 'detailed')
BEGIN
    RAISERROR('@Level must be summary or detailed.', 16, 1)
    RETURN
END
SET @HistoryStartUtc = DATEADD(hour, -@HistoryHours, SYSUTCDATETIME())
SELECT @BlockedProcessThreshold = CONVERT(int, c.value_in_use)
FROM sys.configurations AS c
WHERE c.name = N'blocked process threshold (s)'
IF OBJECT_ID('tempdb..#Sessions') IS NOT NULL DROP TABLE #Sessions
IF OBJECT_ID('tempdb..#Requests') IS NOT NULL DROP TABLE #Requests
IF OBJECT_ID('tempdb..#Connections') IS NOT NULL DROP TABLE #Connections
IF OBJECT_ID('tempdb..#WaitingTasks') IS NOT NULL DROP TABLE #WaitingTasks
IF OBJECT_ID('tempdb..#Grants') IS NOT NULL DROP TABLE #Grants
IF OBJECT_ID('tempdb..#Locks') IS NOT NULL DROP TABLE #Locks
IF OBJECT_ID('tempdb..#SessionTran') IS NOT NULL DROP TABLE #SessionTran
IF OBJECT_ID('tempdb..#ActiveTran') IS NOT NULL DROP TABLE #ActiveTran
IF OBJECT_ID('tempdb..#DbTran') IS NOT NULL DROP TABLE #DbTran
IF OBJECT_ID('tempdb..#Edges') IS NOT NULL DROP TABLE #Edges
IF OBJECT_ID('tempdb..#Wanted') IS NOT NULL DROP TABLE #Wanted
IF OBJECT_ID('tempdb..#Activity') IS NOT NULL DROP TABLE #Activity
IF OBJECT_ID('tempdb..#Chain') IS NOT NULL DROP TABLE #Chain
IF OBJECT_ID('tempdb..#Decode') IS NOT NULL DROP TABLE #Decode
IF OBJECT_ID('tempdb..#Findings') IS NOT NULL DROP TABLE #Findings
IF OBJECT_ID('tempdb..#Sql') IS NOT NULL DROP TABLE #Sql
IF OBJECT_ID('tempdb..#Deadlocks') IS NOT NULL DROP TABLE #Deadlocks
IF OBJECT_ID('tempdb..#BlockedReports') IS NOT NULL DROP TABLE #BlockedReports
IF OBJECT_ID('tempdb..#XeFiles') IS NOT NULL DROP TABLE #XeFiles
IF OBJECT_ID('tempdb..#HeadStats') IS NOT NULL DROP TABLE #HeadStats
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
    reads                       bigint         NULL,
    writes                      bigint         NULL,
    logical_reads               bigint         NULL,
    login_time                  datetime       NULL,
    last_request_start_time     datetime       NULL,
    last_request_end_time       datetime       NULL,
    is_user_process             bit            NULL,
    transaction_isolation_level smallint       NULL,
    lock_timeout                int            NULL,
    deadlock_priority           int            NULL
)
CREATE TABLE #Requests
(
    session_id                  int            NOT NULL,
    request_id                  int            NOT NULL,
    database_id                 smallint       NULL,
    status                      nvarchar(30)   NULL,
    command                     nvarchar(32)   NULL,
    blocking_session_id         smallint       NULL,
    wait_type                   nvarchar(60)   NULL,
    wait_time                   int            NULL,
    last_wait_type              nvarchar(60)   NULL,
    wait_resource               nvarchar(256)  NULL,
    cpu_time                    int            NULL,
    total_elapsed_time          int            NULL,
    reads                       bigint         NULL,
    writes                      bigint         NULL,
    logical_reads               bigint         NULL,
    granted_query_memory        int            NULL,
    open_transaction_count      int            NULL,
    transaction_isolation_level smallint       NULL,
    start_time                  datetime       NULL,
    statement_start_offset      int            NULL,
    statement_end_offset        int            NULL,
    sql_handle                  varbinary(64)  NULL,
    plan_handle                 varbinary(64)  NULL,
    PRIMARY KEY (session_id, request_id)
)
CREATE TABLE #Connections
(
    session_id             int            NOT NULL PRIMARY KEY,
    client_net_address     nvarchar(48)   NULL,
    most_recent_sql_handle varbinary(64)  NULL,
    last_read              datetime       NULL,
    last_write             datetime       NULL,
    num_reads              bigint         NULL,
    num_writes             bigint         NULL
)
CREATE TABLE #WaitingTasks
(
    session_id            int            NOT NULL,
    wait_type             nvarchar(60)   NULL,
    wait_duration_ms      bigint         NULL,
    blocking_session_id   smallint       NULL,
    resource_description  nvarchar(3072) NULL,
    resource_address      varbinary(8)   NULL
)
CREATE TABLE #Grants
(
    session_id        int            NOT NULL,
    request_id        int            NOT NULL,
    granted_memory_kb bigint         NULL,
    PRIMARY KEY (session_id, request_id)
)
CREATE TABLE #Locks
(
    request_session_id             int            NOT NULL,
    resource_type                  nvarchar(60)   NULL,
    resource_database_id           int            NULL,
    resource_associated_entity_id  bigint         NULL,
    resource_description           nvarchar(256)  NULL,
    request_mode                   nvarchar(60)   NULL,
    request_status                 nvarchar(60)   NULL,
    request_owner_type             nvarchar(60)   NULL
)
CREATE TABLE #SessionTran
(
    session_id             int            NOT NULL,
    transaction_id         bigint         NOT NULL,
    is_user_transaction    bit            NULL,
    open_transaction_count int            NULL
)
CREATE TABLE #ActiveTran
(
    transaction_id          bigint         NOT NULL PRIMARY KEY,
    name                    nvarchar(32)   NULL,
    transaction_begin_time  datetime       NULL,
    transaction_type        int            NULL,
    transaction_state       int            NULL
)
CREATE TABLE #DbTran
(
    transaction_id                               bigint         NOT NULL,
    database_id                                  int            NOT NULL,
    database_transaction_log_bytes_used          bigint         NULL,
    database_transaction_log_bytes_reserved      bigint         NULL,
    database_transaction_begin_time              datetime       NULL,
    database_transaction_state                   int            NULL,
    database_transaction_type                    int            NULL
)
CREATE TABLE #Edges
(
    session_id           int            NOT NULL,
    blocking_session_id  int            NOT NULL,
    wait_type            nvarchar(60)   NULL,
    wait_duration_ms     bigint         NULL,
    wait_resource        nvarchar(256)  NULL,
    resource_description nvarchar(3072) NULL,
    is_parallel_self     bit            NOT NULL,
    source               varchar(20)    NOT NULL
)
CREATE TABLE #Wanted
(
    session_id int NOT NULL PRIMARY KEY
)
CREATE TABLE #Activity
(
    SessionId                 int            NOT NULL PRIMARY KEY,
    RequestId                 int            NULL,
    BlockedBy                 int            NULL,
    HeadBlockerId             int            NULL,
    Role                      varchar(28)    NOT NULL,
    IsBlocker                 bit            NOT NULL,
    IsHeadBlocker             bit            NOT NULL,
    IsParallelSelfWait        bit            NOT NULL,
    SleepingWithOpenTran      bit            NOT NULL,
    LoginName                 nvarchar(128)  NULL,
    HostName                  nvarchar(128)  NULL,
    ProgramName               nvarchar(128)  NULL,
    ClientNetAddress          nvarchar(48)   NULL,
    DatabaseName              sysname        NULL,
    DatabaseId                int            NULL,
    Status                    nvarchar(30)   NULL,
    Command                   nvarchar(32)   NULL,
    WaitType                  nvarchar(60)   NULL,
    WaitSeconds               decimal(12, 3) NULL,
    LastWaitType              nvarchar(60)   NULL,
    WaitResource              nvarchar(256)  NULL,
    WaitResourceDecoded       nvarchar(1000) NULL,
    ResourceDescription       nvarchar(3072) NULL,
    BlockingSessionId         int            NULL,
    OpenTranCount             int            NULL,
    IsolationLevel            varchar(20)    NULL,
    LockTimeout               int            NULL,
    DeadlockPriority          int            NULL,
    CpuSeconds                decimal(12, 3) NULL,
    Reads                     bigint         NULL,
    Writes                    bigint         NULL,
    LogicalReads              bigint         NULL,
    GrantedMemoryMB           decimal(12, 2) NULL,
    ElapsedSeconds            decimal(12, 3) NULL,
    LastRequestStartTime      datetime       NULL,
    LastRequestEndTime        datetime       NULL,
    LoginTime                 datetime       NULL,
    ConnectionLastRead        datetime       NULL,
    ConnectionLastWrite       datetime       NULL,
    ObjectName                nvarchar(517)  NULL,
    SqlHandle                 varbinary(64)  NULL,
    PlanHandle                varbinary(64)  NULL,
    StatementStartOffset      int            NULL,
    StatementEndOffset        int            NULL
)
CREATE TABLE #Chain
(
    HeadSessionId    int            NOT NULL,
    ChainLevel       int            NOT NULL,
    TreePath         nvarchar(4000) NOT NULL,
    BlockingPath     nvarchar(4000) NOT NULL,
    NodePath         nvarchar(4000) NOT NULL,
    SessionId        int            NOT NULL,
    BlockedBy        int            NULL,
    PRIMARY KEY (HeadSessionId, SessionId)
)
CREATE TABLE #Decode
(
    DecodeId             int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    SessionId            int            NOT NULL,
    WaitResource         nvarchar(256)  NULL,
    WaitType             nvarchar(60)   NULL,
    ResourceDescription  nvarchar(3072) NULL,
    LockResourceType     nvarchar(60)   NULL,
    ResourceType         varchar(30)    NULL,
    DatabaseId           int            NULL,
    DatabaseName         sysname        NULL,
    SchemaName           sysname        NULL,
    ObjectName           sysname        NULL,
    IndexName            sysname        NULL,
    ObjectId             int            NULL,
    IndexId              int            NULL,
    FileId               int            NULL,
    PageId               int            NULL,
    SlotId               int            NULL,
    HobtId               bigint         NULL,
    Decoded              nvarchar(1000) NULL
)
CREATE TABLE #Findings
(
    FindingId       int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    Severity        varchar(12)    NOT NULL,
    Finding         nvarchar(200)  NOT NULL,
    Evidence        nvarchar(2000) NULL,
    Recommendation  nvarchar(1000) NULL
)
CREATE TABLE #Sql
(
    SessionId          int            NOT NULL PRIMARY KEY,
    ObjectName         nvarchar(517)  NULL,
    CurrentStatement   nvarchar(max)  NULL,
    MostRecentSql      nvarchar(max)  NULL,
    InputBuffer        nvarchar(max)  NULL,
    PlanSource         varchar(40)    NULL,
    QueryPlan          xml            NULL
)
CREATE TABLE #Deadlocks
(
    DeadlockId       int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    EventTimeUtc     datetime2(3)   NULL,
    HistorySource    varchar(40)    NULL,
    VictimProcess    nvarchar(1000) NULL,
    ProcessList      nvarchar(2000) NULL,
    ResourceList     nvarchar(2000) NULL,
    ObjectList       nvarchar(2000) NULL,
    StatementList    nvarchar(max)  NULL,
    DeadlockXml      xml            NULL
)
CREATE TABLE #BlockedReports
(
    ReportId             int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    EventTimeUtc         datetime2(3)   NULL,
    HistorySource        varchar(40)    NULL,
    XeSessionName        sysname        NULL,
    BlockedSessionId     int            NULL,
    BlockingSessionId    int            NULL,
    WaitSeconds          decimal(12, 3) NULL,
    LockMode             nvarchar(60)   NULL,
    WaitResource         nvarchar(256)  NULL,
    BlockedLogin         nvarchar(128)  NULL,
    BlockingLogin        nvarchar(128)  NULL,
    BlockedHost          nvarchar(128)  NULL,
    BlockingHost         nvarchar(128)  NULL,
    BlockedStatement     nvarchar(max)  NULL,
    BlockingStatement    nvarchar(max)  NULL
)
CREATE TABLE #XeFiles
(
    FileRowID     int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    SessionName   sysname        NOT NULL,
    FilePattern   nvarchar(400)  NOT NULL
)
CREATE TABLE #HeadStats
(
    HeadSessionId         int            NOT NULL PRIMARY KEY,
    BlockedSessionCount   int            NOT NULL,
    MaxChainDepth         int            NOT NULL,
    TotalWaitSeconds      decimal(12, 3) NULL,
    MaxWaitSeconds        decimal(12, 3) NULL
)
INSERT INTO #Sessions
(
    session_id, login_name, host_name, program_name, status, database_id,
    open_transaction_count, cpu_time, reads, writes, logical_reads, login_time,
    last_request_start_time, last_request_end_time, is_user_process,
    transaction_isolation_level, lock_timeout, deadlock_priority
)
SELECT
    s.session_id, s.login_name, s.host_name, s.program_name, s.status, s.database_id,
    s.open_transaction_count, s.cpu_time, s.reads, s.writes, s.logical_reads, s.login_time,
    s.last_request_start_time, s.last_request_end_time, s.is_user_process,
    s.transaction_isolation_level, s.lock_timeout, s.deadlock_priority
FROM sys.dm_exec_sessions AS s
WHERE s.session_id <> @@SPID
INSERT INTO #Requests
(
    session_id, request_id, database_id, status, command, blocking_session_id,
    wait_type, wait_time, last_wait_type, wait_resource, cpu_time, total_elapsed_time,
    reads, writes, logical_reads, granted_query_memory, open_transaction_count,
    transaction_isolation_level, start_time, statement_start_offset, statement_end_offset,
    sql_handle, plan_handle
)
SELECT
    r.session_id, r.request_id, r.database_id, r.status, r.command, r.blocking_session_id,
    r.wait_type, r.wait_time, r.last_wait_type, r.wait_resource, r.cpu_time, r.total_elapsed_time,
    r.reads, r.writes, r.logical_reads, r.granted_query_memory, r.open_transaction_count,
    r.transaction_isolation_level, r.start_time, r.statement_start_offset, r.statement_end_offset,
    r.sql_handle, r.plan_handle
FROM sys.dm_exec_requests AS r
WHERE r.session_id <> @@SPID
INSERT INTO #Connections
(
    session_id, client_net_address, most_recent_sql_handle, last_read, last_write, num_reads, num_writes
)
SELECT
    c.session_id,
    MAX(c.client_net_address),
    MAX(latest.most_recent_sql_handle),
    MAX(c.last_read),
    MAX(c.last_write),
    SUM(c.num_reads),
    SUM(c.num_writes)
FROM sys.dm_exec_connections AS c
OUTER APPLY
(
    SELECT TOP (1) c2.most_recent_sql_handle
    FROM sys.dm_exec_connections AS c2
    WHERE c2.session_id = c.session_id
    ORDER BY c2.connect_time DESC
) AS latest
GROUP BY c.session_id
INSERT INTO #WaitingTasks
(
    session_id, wait_type, wait_duration_ms, blocking_session_id, resource_description, resource_address
)
SELECT
    wt.session_id, wt.wait_type, wt.wait_duration_ms, wt.blocking_session_id, wt.resource_description, wt.resource_address
FROM sys.dm_os_waiting_tasks AS wt
WHERE wt.session_id <> @@SPID
INSERT INTO #Grants (session_id, request_id, granted_memory_kb)
SELECT mg.session_id, mg.request_id, mg.granted_memory_kb
FROM sys.dm_exec_query_memory_grants AS mg
WHERE mg.session_id <> @@SPID
IF @IncludeLocks = 1
BEGIN
    INSERT INTO #Locks
    (
        request_session_id, resource_type, resource_database_id, resource_associated_entity_id,
        resource_description, request_mode, request_status, request_owner_type
    )
    SELECT
        l.request_session_id, l.resource_type, l.resource_database_id, l.resource_associated_entity_id,
        l.resource_description, l.request_mode, l.request_status, l.request_owner_type
    FROM sys.dm_tran_locks AS l
    WHERE l.request_session_id <> @@SPID
END
INSERT INTO #SessionTran (session_id, transaction_id, is_user_transaction, open_transaction_count)
SELECT st.session_id, st.transaction_id, st.is_user_transaction, st.open_transaction_count
FROM sys.dm_tran_session_transactions AS st
WHERE st.session_id <> @@SPID
INSERT INTO #ActiveTran (transaction_id, name, transaction_begin_time, transaction_type, transaction_state)
SELECT at.transaction_id, at.name, at.transaction_begin_time, at.transaction_type, at.transaction_state
FROM sys.dm_tran_active_transactions AS at
INSERT INTO #DbTran
(
    transaction_id, database_id, database_transaction_log_bytes_used, database_transaction_log_bytes_reserved,
    database_transaction_begin_time, database_transaction_state, database_transaction_type
)
SELECT
    dt.transaction_id, dt.database_id, dt.database_transaction_log_bytes_used, dt.database_transaction_log_bytes_reserved,
    dt.database_transaction_begin_time, dt.database_transaction_state, dt.database_transaction_type
FROM sys.dm_tran_database_transactions AS dt
INSERT INTO #Edges
(
    session_id, blocking_session_id, wait_type, wait_duration_ms, wait_resource, resource_description, is_parallel_self, source
)
SELECT
    r.session_id,
    r.blocking_session_id,
    r.wait_type,
    r.wait_time,
    r.wait_resource,
    NULL,
    CASE
        WHEN r.blocking_session_id = r.session_id
          OR r.wait_type LIKE N'CX%'
          OR r.wait_type IN (N'EXCHANGE', N'CXPACKET', N'CXCONSUMER', N'CXSYNC_PORT', N'CXSYNC_CONSUMER')
        THEN 1 ELSE 0
    END,
    'request'
FROM #Requests AS r
WHERE r.blocking_session_id IS NOT NULL
  AND r.blocking_session_id <> 0
INSERT INTO #Edges
(
    session_id, blocking_session_id, wait_type, wait_duration_ms, wait_resource, resource_description, is_parallel_self, source
)
SELECT
    wt.session_id,
    wt.blocking_session_id,
    wt.wait_type,
    wt.wait_duration_ms,
    NULL,
    wt.resource_description,
    CASE
        WHEN wt.blocking_session_id = wt.session_id
          OR wt.wait_type LIKE N'CX%'
          OR wt.wait_type IN (N'EXCHANGE', N'CXPACKET', N'CXCONSUMER', N'CXSYNC_PORT', N'CXSYNC_CONSUMER')
        THEN 1 ELSE 0
    END,
    'waiting_task'
FROM #WaitingTasks AS wt
WHERE wt.blocking_session_id IS NOT NULL
  AND wt.blocking_session_id <> 0
  AND NOT EXISTS
  (
      SELECT 1
      FROM #Edges AS e
      WHERE e.session_id = wt.session_id
        AND e.blocking_session_id = wt.blocking_session_id
  )
UPDATE e
SET wait_resource = COALESCE(e.wait_resource, r.wait_resource),
    resource_description = COALESCE(e.resource_description, wt.resource_description),
    wait_type = COALESCE(e.wait_type, r.wait_type, wt.wait_type),
    wait_duration_ms = COALESCE(e.wait_duration_ms, r.wait_time, wt.wait_duration_ms)
FROM #Edges AS e
LEFT JOIN #Requests AS r
    ON r.session_id = e.session_id
OUTER APPLY
(
    SELECT TOP (1) w.resource_description, w.wait_type, w.wait_duration_ms
    FROM #WaitingTasks AS w
    WHERE w.session_id = e.session_id
    ORDER BY w.wait_duration_ms DESC
) AS wt
INSERT INTO #Wanted (session_id)
SELECT DISTINCT x.session_id
FROM
(
    SELECT e.session_id
    FROM #Edges AS e
    WHERE e.is_parallel_self = 0
      AND e.blocking_session_id > 0
      AND e.blocking_session_id <> e.session_id
    UNION
    SELECT e.blocking_session_id
    FROM #Edges AS e
    WHERE e.is_parallel_self = 0
      AND e.blocking_session_id > 0
      AND e.blocking_session_id <> e.session_id
    UNION
    SELECT e.session_id
    FROM #Edges AS e
    WHERE e.blocking_session_id < 0
) AS x
WHERE x.session_id IS NOT NULL
  AND x.session_id <> @@SPID
IF @DatabaseId IS NOT NULL
BEGIN
    DELETE w
    FROM #Wanted AS w
    LEFT JOIN #Sessions AS s
        ON s.session_id = w.session_id
    OUTER APPLY
    (
        SELECT TOP (1) r.database_id
        FROM #Requests AS r
        WHERE r.session_id = w.session_id
        ORDER BY CASE WHEN r.blocking_session_id <> 0 THEN 0 ELSE 1 END, r.request_id
    ) AS r
    WHERE COALESCE(r.database_id, s.database_id) <> @DatabaseId
      AND NOT EXISTS
      (
          SELECT 1
          FROM #Edges AS e
          INNER JOIN #Requests AS br
              ON br.session_id = e.session_id
          WHERE e.blocking_session_id = w.session_id
            AND br.database_id = @DatabaseId
      )
    WHILE 1 = 1
    BEGIN
        INSERT INTO #Wanted (session_id)
        SELECT DISTINCT x.session_id
        FROM
        (
            SELECT e.blocking_session_id AS session_id
            FROM #Edges AS e
            INNER JOIN #Wanted AS w
                ON w.session_id = e.session_id
            WHERE e.is_parallel_self = 0
              AND e.blocking_session_id > 0
            UNION
            SELECT e.session_id
            FROM #Edges AS e
            INNER JOIN #Wanted AS w
                ON w.session_id = e.blocking_session_id
            WHERE e.is_parallel_self = 0
        ) AS x
        WHERE x.session_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM #Wanted AS y WHERE y.session_id = x.session_id)
        IF @@ROWCOUNT = 0
            BREAK
    END
END
INSERT INTO #Activity
(
    SessionId, RequestId, BlockedBy, HeadBlockerId, Role, IsBlocker, IsHeadBlocker, IsParallelSelfWait,
    SleepingWithOpenTran, LoginName, HostName, ProgramName, ClientNetAddress, DatabaseName, DatabaseId,
    Status, Command, WaitType, WaitSeconds, LastWaitType, WaitResource, WaitResourceDecoded,
    ResourceDescription, BlockingSessionId, OpenTranCount, IsolationLevel, LockTimeout, DeadlockPriority,
    CpuSeconds, Reads, Writes, LogicalReads, GrantedMemoryMB, ElapsedSeconds, LastRequestStartTime,
    LastRequestEndTime, LoginTime, ConnectionLastRead, ConnectionLastWrite, ObjectName, SqlHandle,
    PlanHandle, StatementStartOffset, StatementEndOffset
)
SELECT
    s.session_id,
    r.request_id,
    CASE
        WHEN e.blocking_session_id IS NULL OR e.blocking_session_id = 0 OR e.is_parallel_self = 1 THEN NULL
        ELSE e.blocking_session_id
    END,
    NULL,
    'Running',
    CASE WHEN EXISTS (
        SELECT 1 FROM #Edges AS b
        WHERE b.blocking_session_id = s.session_id
          AND b.is_parallel_self = 0
          AND b.session_id <> s.session_id
    ) THEN 1 ELSE 0 END,
    0,
    CASE WHEN EXISTS (
        SELECT 1 FROM #Edges AS p
        WHERE p.session_id = s.session_id
          AND p.is_parallel_self = 1
    ) THEN 1 ELSE 0 END,
    CASE
        WHEN ISNULL(COALESCE(r.open_transaction_count, s.open_transaction_count), 0) > 0
         AND (
                ISNULL(s.status, N'') = N'sleeping'
             OR r.session_id IS NULL
             OR ISNULL(r.command, N'') IN (N'WAITFOR', N'AWAITING COMMAND')
             ) THEN 1
        ELSE 0
    END,
    s.login_name,
    s.host_name,
    s.program_name,
    c.client_net_address,
    DB_NAME(COALESCE(r.database_id, s.database_id)),
    COALESCE(r.database_id, s.database_id),
    COALESCE(r.status, s.status),
    r.command,
    COALESCE(e.wait_type, r.wait_type),
    CAST(CASE WHEN COALESCE(e.wait_duration_ms, r.wait_time) IS NULL THEN NULL ELSE COALESCE(e.wait_duration_ms, r.wait_time) / 1000.0 END AS decimal(12, 3)),
    r.last_wait_type,
    COALESCE(e.wait_resource, r.wait_resource),
    NULL,
    e.resource_description,
    CASE
        WHEN e.blocking_session_id IS NULL OR e.blocking_session_id = 0 THEN NULL
        ELSE e.blocking_session_id
    END,
    COALESCE(r.open_transaction_count, s.open_transaction_count, 0),
    CASE COALESCE(r.transaction_isolation_level, s.transaction_isolation_level)
        WHEN 1 THEN 'ReadUncommitted'
        WHEN 2 THEN 'ReadCommitted'
        WHEN 3 THEN 'RepeatableRead'
        WHEN 4 THEN 'Serializable'
        WHEN 5 THEN 'Snapshot'
        ELSE 'Unspecified'
    END,
    s.lock_timeout,
    s.deadlock_priority,
    CAST(COALESCE(r.cpu_time, s.cpu_time, 0) / 1000.0 AS decimal(12, 3)),
    COALESCE(r.reads, s.reads, c.num_reads, 0),
    COALESCE(r.writes, s.writes, c.num_writes, 0),
    COALESCE(r.logical_reads, s.logical_reads, 0),
    CAST(COALESCE(g.granted_memory_kb / 1024.0, r.granted_query_memory * 8.0 / 1024.0) AS decimal(12, 2)),
    CAST(
        CASE
            WHEN r.total_elapsed_time IS NOT NULL THEN r.total_elapsed_time / 1000.0
            WHEN s.last_request_start_time IS NULL THEN NULL
            WHEN s.last_request_start_time <= DATEADD(day, -24, @SnapshotTime) THEN 2073600
            ELSE DATEDIFF(millisecond, CASE WHEN s.last_request_start_time <= DATEADD(day, -24, @SnapshotTime) THEN @SnapshotTime ELSE s.last_request_start_time END, @SnapshotTime) / 1000.0
        END AS decimal(12, 3)),
    COALESCE(r.start_time, s.last_request_start_time),
    s.last_request_end_time,
    s.login_time,
    c.last_read,
    c.last_write,
    CASE
        WHEN st.objectid IS NOT NULL THEN QUOTENAME(OBJECT_SCHEMA_NAME(st.objectid, st.dbid)) + N'.' + QUOTENAME(OBJECT_NAME(st.objectid, st.dbid))
        ELSE NULL
    END,
    COALESCE(r.sql_handle, c.most_recent_sql_handle),
    r.plan_handle,
    r.statement_start_offset,
    r.statement_end_offset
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
OUTER APPLY
(
    SELECT TOP (1) ed.*
    FROM #Edges AS ed
    WHERE ed.session_id = s.session_id
      AND ed.is_parallel_self = 0
    ORDER BY ed.wait_duration_ms DESC
) AS e
LEFT JOIN #Connections AS c
    ON c.session_id = s.session_id
LEFT JOIN #Grants AS g
    ON g.session_id = s.session_id
   AND g.request_id = ISNULL(r.request_id, 0)
OUTER APPLY sys.dm_exec_sql_text(COALESCE(r.sql_handle, c.most_recent_sql_handle)) AS st
INSERT INTO #Activity
(
    SessionId, RequestId, BlockedBy, HeadBlockerId, Role, IsBlocker, IsHeadBlocker, IsParallelSelfWait,
    SleepingWithOpenTran, LoginName, HostName, ProgramName, ClientNetAddress, DatabaseName, DatabaseId,
    Status, Command, WaitType, WaitSeconds, LastWaitType, WaitResource, WaitResourceDecoded,
    ResourceDescription, BlockingSessionId, OpenTranCount, IsolationLevel, LockTimeout, DeadlockPriority,
    CpuSeconds, Reads, Writes, LogicalReads, GrantedMemoryMB, ElapsedSeconds, LastRequestStartTime,
    LastRequestEndTime, LoginTime, ConnectionLastRead, ConnectionLastWrite, ObjectName, SqlHandle,
    PlanHandle, StatementStartOffset, StatementEndOffset
)
SELECT
    w.session_id,
    r.request_id,
    CASE
        WHEN e.blocking_session_id IS NULL OR e.blocking_session_id = 0 OR e.is_parallel_self = 1 THEN NULL
        ELSE e.blocking_session_id
    END,
    NULL,
    'BlockedNoSession',
    0,
    0,
    0,
    0,
    NULL,
    NULL,
    NULL,
    c.client_net_address,
    DB_NAME(r.database_id),
    r.database_id,
    COALESCE(r.status, N'unknown'),
    r.command,
    COALESCE(e.wait_type, r.wait_type),
    CAST(CASE WHEN COALESCE(e.wait_duration_ms, r.wait_time) IS NULL THEN NULL ELSE COALESCE(e.wait_duration_ms, r.wait_time) / 1000.0 END AS decimal(12, 3)),
    r.last_wait_type,
    COALESCE(e.wait_resource, r.wait_resource),
    NULL,
    e.resource_description,
    e.blocking_session_id,
    ISNULL(r.open_transaction_count, 0),
    'Unspecified',
    NULL,
    NULL,
    CAST(ISNULL(r.cpu_time, 0) / 1000.0 AS decimal(12, 3)),
    ISNULL(r.reads, 0),
    ISNULL(r.writes, 0),
    ISNULL(r.logical_reads, 0),
    CAST(r.granted_query_memory * 8.0 / 1024.0 AS decimal(12, 2)),
    CAST(ISNULL(r.total_elapsed_time, 0) / 1000.0 AS decimal(12, 3)),
    r.start_time,
    NULL,
    NULL,
    c.last_read,
    c.last_write,
    NULL,
    r.sql_handle,
    r.plan_handle,
    r.statement_start_offset,
    r.statement_end_offset
FROM #Wanted AS w
LEFT JOIN #Sessions AS s
    ON s.session_id = w.session_id
OUTER APPLY
(
    SELECT TOP (1) req.*
    FROM #Requests AS req
    WHERE req.session_id = w.session_id
    ORDER BY req.request_id
) AS r
OUTER APPLY
(
    SELECT TOP (1) ed.*
    FROM #Edges AS ed
    WHERE ed.session_id = w.session_id
      AND ed.is_parallel_self = 0
    ORDER BY ed.wait_duration_ms DESC
) AS e
LEFT JOIN #Connections AS c
    ON c.session_id = w.session_id
WHERE s.session_id IS NULL
IF @MinWaitSeconds > 0
BEGIN
    DELETE a
    FROM #Activity AS a
    WHERE a.BlockedBy IS NOT NULL
      AND ISNULL(a.WaitSeconds, 0) < @MinWaitSeconds
      AND NOT EXISTS
      (
          SELECT 1
          FROM #Activity AS child
          WHERE child.BlockedBy = a.SessionId
            AND ISNULL(child.WaitSeconds, 0) >= @MinWaitSeconds
      )
    DELETE a
    FROM #Activity AS a
    WHERE a.IsBlocker = 1
      AND NOT EXISTS (SELECT 1 FROM #Activity AS child WHERE child.BlockedBy = a.SessionId)
      AND a.BlockedBy IS NULL
END
UPDATE a
SET
    IsHeadBlocker = CASE WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL THEN 1 ELSE 0 END,
    Role = CASE
        WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL AND a.SleepingWithOpenTran = 1 THEN 'SleepingHeadBlocker'
        WHEN a.IsBlocker = 1 AND a.BlockedBy IS NULL THEN 'HeadBlocker'
        WHEN a.BlockedBy IS NOT NULL AND a.IsBlocker = 1 THEN 'BlockedBlocker'
        WHEN a.BlockedBy IS NOT NULL THEN 'Blocked'
        WHEN a.IsParallelSelfWait = 1 THEN 'ParallelSelfWait'
        ELSE ISNULL(a.Status, 'Unknown')
    END
FROM #Activity AS a
;WITH ChainWalk AS
(
    SELECT
        HeadSessionId = a.SessionId,
        ChainLevel    = 0,
        TreePath      = CONVERT(nvarchar(4000), CONVERT(varchar(12), a.SessionId)),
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
        CONVERT(nvarchar(4000), REPLICATE(N'  ', w.ChainLevel + 1) + N'+- ' + CONVERT(varchar(12), a.SessionId)),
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
INSERT INTO #Chain (HeadSessionId, ChainLevel, TreePath, BlockingPath, NodePath, SessionId, BlockedBy)
SELECT HeadSessionId, ChainLevel, TreePath, BlockingPath, NodePath, SessionId, BlockedBy
FROM ChainWalk
OPTION (MAXRECURSION 50)
INSERT INTO #Chain (HeadSessionId, ChainLevel, TreePath, BlockingPath, NodePath, SessionId, BlockedBy)
SELECT
    a.SessionId,
    0,
    CONVERT(nvarchar(4000), CONVERT(varchar(12), a.SessionId) + N' blocked by ' + CONVERT(varchar(12), a.BlockedBy)),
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
INSERT INTO #HeadStats (HeadSessionId, BlockedSessionCount, MaxChainDepth, TotalWaitSeconds, MaxWaitSeconds)
SELECT
    c.HeadSessionId,
    SUM(CASE WHEN c.ChainLevel > 0 THEN 1 ELSE 0 END),
    MAX(c.ChainLevel),
    SUM(CASE WHEN c.ChainLevel > 0 THEN ISNULL(a.WaitSeconds, 0) ELSE 0 END),
    MAX(CASE WHEN c.ChainLevel > 0 THEN ISNULL(a.WaitSeconds, 0) ELSE 0 END)
FROM #Chain AS c
INNER JOIN #Activity AS a
    ON a.SessionId = c.SessionId
GROUP BY c.HeadSessionId
INSERT INTO #Decode (SessionId, WaitResource, WaitType, ResourceDescription, LockResourceType)
SELECT
    a.SessionId,
    a.WaitResource,
    a.WaitType,
    a.ResourceDescription,
    wl.resource_type
FROM #Activity AS a
OUTER APPLY
(
    SELECT TOP (1) l.resource_type
    FROM #Locks AS l
    WHERE l.request_session_id = a.SessionId
      AND l.request_status = N'WAIT'
    ORDER BY CASE WHEN l.resource_type IN (N'KEY', N'PAGE', N'RID', N'OBJECT', N'HOBT') THEN 0 ELSE 1 END
) AS wl
WHERE a.WaitResource IS NOT NULL
   OR a.ResourceDescription IS NOT NULL
   OR wl.resource_type IS NOT NULL
SET @DecodeId = 0
WHILE 1 = 1
BEGIN
    SELECT @DecodeId = MIN(d.DecodeId) FROM #Decode AS d WHERE d.DecodeId > @DecodeId
    IF @DecodeId IS NULL BREAK
    SELECT
        @WaitResource = d.WaitResource,
        @WaitType = d.WaitType,
        @ResourceDescription = d.ResourceDescription,
        @LockResourceType = d.LockResourceType,
        @SessionId = d.SessionId
    FROM #Decode AS d
    WHERE d.DecodeId = @DecodeId
    SET @ResourceType = NULL
    SET @DbId = NULL
    SET @DbName = NULL
    SET @DbStatus = NULL
    SET @FileId = NULL
    SET @PageId = NULL
    SET @SlotId = NULL
    SET @HobtId = NULL
    SET @ObjectId = NULL
    SET @IndexId = NULL
    SET @AllocUnitId = NULL
    SET @SchemaName = NULL
    SET @ObjectName = NULL
    SET @IndexName = NULL
    SET @Decoded = NULL
    SET @Token = LTRIM(RTRIM(ISNULL(@WaitResource, N'')))
    IF @Token LIKE N'KEY:%' SET @ResourceType = 'KEY'
    ELSE IF @Token LIKE N'PAGE:%' SET @ResourceType = 'PAGE'
    ELSE IF @Token LIKE N'RID:%' SET @ResourceType = 'RID'
    ELSE IF @Token LIKE N'OBJECT:%' OR @Token LIKE N'TAB:%' SET @ResourceType = 'OBJECT'
    ELSE IF @Token LIKE N'HOBT:%' SET @ResourceType = 'HOBT'
    ELSE IF @Token LIKE N'FILE:%' SET @ResourceType = 'FILE'
    ELSE IF @Token LIKE N'EXTENT:%' SET @ResourceType = 'EXTENT'
    ELSE IF @Token LIKE N'DATABASE:%' SET @ResourceType = 'DATABASE'
    ELSE IF @Token LIKE N'ALLOCATION_UNIT:%' OR @Token LIKE N'ALLOCUNIT:%' SET @ResourceType = 'ALLOCATION_UNIT'
    ELSE IF @Token LIKE N'METADATA:%' OR @Token LIKE N'metadata%' SET @ResourceType = 'METADATA'
    ELSE IF @Token LIKE N'APPLICATION:%' SET @ResourceType = 'APPLICATION'
    IF CHARINDEX(N':', @Token) > 0 AND LEFT(@Token, CHARINDEX(N':', @Token) - 1) NOT LIKE N'%[^A-Za-z_]%'
        SET @Token = LTRIM(SUBSTRING(@Token, CHARINDEX(N':', @Token) + 1, 256))
    IF @LockResourceType IS NOT NULL
        SET @ResourceType = CONVERT(varchar(30), @LockResourceType)
    ELSE IF @ResourceType IS NULL AND (@WaitType LIKE N'PAGELATCH%' OR @WaitType LIKE N'PAGEIOLATCH%')
        SET @ResourceType = 'PAGE'
    ELSE IF @ResourceType IS NULL AND @Token LIKE N'metadata%'
        SET @ResourceType = 'METADATA'
    ELSE IF @ResourceDescription LIKE N'%AppLock%' OR @Token LIKE N'%AppLock%'
        SET @ResourceType = 'APPLICATION'
    ELSE IF @ResourceType IS NULL AND CHARINDEX(N'(', @Token) > 0
        SET @ResourceType = 'KEY'
    IF @Token LIKE N'metadata%'
    BEGIN
        SET @ResourceType = 'METADATA'
        SET @Decoded = N'METADATA ' + ISNULL(@ResourceDescription, @Token)
    END
    ELSE IF @ResourceType = 'APPLICATION' OR @Token LIKE N'%DbId%'
    BEGIN
        SET @ResourceType = 'APPLICATION'
        SET @Decoded = N'APPLICATION ' + ISNULL(@ResourceDescription, @Token)
    END
    ELSE IF @Token <> N''
    BEGIN
        SET @Colon1 = CHARINDEX(N':', @Token)
        SET @Colon2 = CASE WHEN @Colon1 = 0 THEN 0 ELSE CHARINDEX(N':', @Token, @Colon1 + 1) END
        SET @Colon3 = CASE WHEN @Colon2 = 0 THEN 0 ELSE CHARINDEX(N':', @Token, @Colon2 + 1) END
        SET @SpacePos = CHARINDEX(N' ', @Token)
        SET @ParenPos = CHARINDEX(N'(', @Token)
        IF @Colon1 > 1
        BEGIN
            SET @NumText = LEFT(@Token, @Colon1 - 1)
            IF @NumText NOT LIKE N'%[^0-9]%' AND @NumText <> N''
                SET @DbId = CONVERT(int, @NumText)
        END
        ELSE IF @Token NOT LIKE N'%[^0-9]%' AND @Token <> N''
        BEGIN
            SET @DbId = CONVERT(int, @Token)
            IF @ResourceType IS NULL
                SET @ResourceType = 'DATABASE'
        END
        IF @ResourceType = 'OBJECT' AND @Colon1 > 0
        BEGIN
            SET @NumText = SUBSTRING(@Token, @Colon1 + 1, 20)
            IF @Colon2 > @Colon1 SET @NumText = SUBSTRING(@Token, @Colon1 + 1, @Colon2 - @Colon1 - 1)
            SET @NumText = LTRIM(RTRIM(@NumText))
            IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10
                SET @ObjectId = CONVERT(int, @NumText)
        END
        ELSE IF @Colon3 > 0
        BEGIN
            IF @ResourceType IS NULL SET @ResourceType = 'RID'
            SET @NumText = SUBSTRING(@Token, @Colon1 + 1, @Colon2 - @Colon1 - 1)
            IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @FileId = CONVERT(int, @NumText)
            SET @NumText = SUBSTRING(@Token, @Colon2 + 1, @Colon3 - @Colon2 - 1)
            IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @PageId = CONVERT(int, @NumText)
            SET @NumText = SUBSTRING(@Token, @Colon3 + 1, 20)
            IF CHARINDEX(N' ', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N' ', @NumText) - 1)
            IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @SlotId = CONVERT(int, @NumText)
        END
        ELSE IF @Colon2 > 0
        BEGIN
            IF @ResourceType IS NULL SET @ResourceType = 'PAGE'
            SET @NumText = SUBSTRING(@Token, @Colon1 + 1, @Colon2 - @Colon1 - 1)
            IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @FileId = CONVERT(int, @NumText)
            SET @NumText = SUBSTRING(@Token, @Colon2 + 1, 20)
            IF CHARINDEX(N' ', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N' ', @NumText) - 1)
            IF CHARINDEX(N'(', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N'(', @NumText) - 1)
            IF @ResourceType = 'OBJECT'
            BEGIN
                IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @ObjectId = CONVERT(int, @NumText)
            END
            ELSE IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10
                SET @PageId = CONVERT(int, @NumText)
        END
        ELSE IF @Colon1 > 0
        BEGIN
            SET @NumText = SUBSTRING(@Token, @Colon1 + 1, 40)
            IF @SpacePos > @Colon1 SET @NumText = SUBSTRING(@Token, @Colon1 + 1, @SpacePos - @Colon1 - 1)
            ELSE IF @ParenPos > @Colon1 SET @NumText = SUBSTRING(@Token, @Colon1 + 1, @ParenPos - @Colon1 - 1)
            IF CHARINDEX(N':', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N':', @NumText) - 1)
            SET @NumText = LTRIM(RTRIM(@NumText))
            IF @ParenPos > 0 OR @ResourceType = 'KEY'
            BEGIN
                SET @ResourceType = 'KEY'
                IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 19
                    SET @HobtId = CONVERT(bigint, @NumText)
            END
            ELSE IF @ResourceType IN ('FILE')
            BEGIN
                IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10 SET @FileId = CONVERT(int, @NumText)
            END
            ELSE IF @ResourceType IN ('ALLOCATION_UNIT', 'HOBT')
            BEGIN
                IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 19
                    SET @AllocUnitId = CONVERT(bigint, @NumText)
                IF @ResourceType = 'HOBT' SET @HobtId = @AllocUnitId
            END
            ELSE
            BEGIN
                IF @ResourceType IS NULL SET @ResourceType = 'OBJECT'
                IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10
                    SET @ObjectId = CONVERT(int, @NumText)
            END
        END
    END
    IF @DbId IS NULL AND @ResourceDescription LIKE N'%dbid=%'
    BEGIN
        SET @NumText = SUBSTRING(@ResourceDescription, CHARINDEX(N'dbid=', @ResourceDescription) + 5, 12)
        IF CHARINDEX(N' ', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N' ', @NumText) - 1)
        IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10
            SET @DbId = CONVERT(int, @NumText)
    END
    IF @HobtId IS NULL AND @ResourceDescription LIKE N'%hobtid=%'
    BEGIN
        SET @NumText = SUBSTRING(@ResourceDescription, CHARINDEX(N'hobtid=', @ResourceDescription) + 7, 20)
        IF CHARINDEX(N' ', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N' ', @NumText) - 1)
        IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 19
        BEGIN
            SET @HobtId = CONVERT(bigint, @NumText)
            IF @ResourceType IS NULL SET @ResourceType = 'KEY'
        END
    END
    IF @ObjectId IS NULL AND @ResourceDescription LIKE N'%objid=%'
    BEGIN
        SET @NumText = SUBSTRING(@ResourceDescription, CHARINDEX(N'objid=', @ResourceDescription) + 6, 12)
        IF CHARINDEX(N' ', @NumText) > 0 SET @NumText = LEFT(@NumText, CHARINDEX(N' ', @NumText) - 1)
        IF @NumText NOT LIKE N'%[^0-9]%' AND LEN(@NumText) BETWEEN 1 AND 10
            SET @ObjectId = CONVERT(int, @NumText)
    END
    IF @DbId IS NOT NULL
    BEGIN
        SET @DbName = DB_NAME(@DbId)
        SET @DbStatus = CONVERT(nvarchar(60), DATABASEPROPERTYEX(@DbName, 'Status'))
    END
    IF @DbId IS NOT NULL AND (@DbName IS NULL OR ISNULL(@DbStatus, N'') <> N'ONLINE')
        SET @Decoded = ISNULL(@ResourceType, 'RESOURCE') + N' dbid=' + CONVERT(varchar(12), @DbId) + N' (database missing or not ONLINE)'
    ELSE IF @ResourceType = 'KEY' AND @DbId IS NOT NULL AND @HobtId IS NOT NULL AND @DbName IS NOT NULL
    BEGIN
        BEGIN TRY
            SET @Sql = N'SELECT @ObjectId = p.object_id, @IndexId = p.index_id, @SchemaName = OBJECT_SCHEMA_NAME(p.object_id, @DbId), @ObjectName = OBJECT_NAME(p.object_id, @DbId), @IndexName = i.name FROM ' + QUOTENAME(@DbName) + N'.sys.partitions AS p INNER JOIN ' + QUOTENAME(@DbName) + N'.sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE p.hobt_id = @HobtId;'
            EXEC sys.sp_executesql @Sql,
                N'@HobtId bigint, @DbId int, @ObjectId int OUTPUT, @IndexId int OUTPUT, @SchemaName sysname OUTPUT, @ObjectName sysname OUTPUT, @IndexName sysname OUTPUT',
                @HobtId = @HobtId, @DbId = @DbId, @ObjectId = @ObjectId OUTPUT, @IndexId = @IndexId OUTPUT, @SchemaName = @SchemaName OUTPUT, @ObjectName = @ObjectName OUTPUT, @IndexName = @IndexName OUTPUT
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
        END CATCH
        SET @Decoded = N'KEY ' + ISNULL(@DbName, N'?') + N'.' + ISNULL(QUOTENAME(@SchemaName), N'?') + N'.' + ISNULL(QUOTENAME(@ObjectName), N'?') + N' index ' + ISNULL(@IndexName, N'?') + N' hobt_id=' + CONVERT(varchar(30), @HobtId)
    END
    ELSE IF @ResourceType IN ('PAGE', 'RID') AND @DbId IS NOT NULL AND @FileId IS NOT NULL AND @PageId IS NOT NULL
    BEGIN
        BEGIN TRY
            SELECT
                @ObjectId = p.object_id,
                @IndexId = p.index_id,
                @AllocUnitId = p.alloc_unit_id
            FROM sys.dm_db_page_info(@DbId, @FileId, @PageId, 'LIMITED') AS p
            BEGIN TRY
                SET @SchemaName = OBJECT_SCHEMA_NAME(@ObjectId, @DbId)
                SET @ObjectName = OBJECT_NAME(@ObjectId, @DbId)
            END TRY
            BEGIN CATCH
                SET @CatchMessage = ERROR_MESSAGE()
            END CATCH
            IF @DbName IS NOT NULL AND @ObjectId IS NOT NULL
            BEGIN
                SET @Sql = N'SELECT @IndexName = i.name FROM ' + QUOTENAME(@DbName) + N'.sys.indexes AS i WHERE i.object_id = @ObjectId AND i.index_id = @IndexId;'
                EXEC sys.sp_executesql @Sql,
                    N'@ObjectId int, @IndexId int, @IndexName sysname OUTPUT',
                    @ObjectId = @ObjectId, @IndexId = @IndexId, @IndexName = @IndexName OUTPUT
            END
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
        END CATCH
        SET @Decoded = ISNULL(@ResourceType, 'PAGE') + N' ' + ISNULL(@DbName, N'?') + N':' + CONVERT(varchar(12), @FileId) + N':' + CONVERT(varchar(12), @PageId)
            + CASE WHEN @SlotId IS NOT NULL THEN N':' + CONVERT(varchar(12), @SlotId) ELSE N'' END
            + N' ' + ISNULL(QUOTENAME(@SchemaName), N'') + CASE WHEN @ObjectName IS NOT NULL THEN N'.' + QUOTENAME(@ObjectName) ELSE N'' END
            + CASE WHEN @IndexName IS NOT NULL THEN N' index ' + @IndexName ELSE N'' END
        IF @DbId = 2 AND (@WaitType LIKE N'PAGELATCH%' OR @WaitType LIKE N'PAGEIOLATCH%')
            SET @Decoded = @Decoded + N' (tempdb page latch)'
    END
    ELSE IF @ResourceType IN ('OBJECT', 'TAB') AND @DbId IS NOT NULL AND @ObjectId IS NOT NULL
    BEGIN
        BEGIN TRY
            SET @SchemaName = OBJECT_SCHEMA_NAME(@ObjectId, @DbId)
            SET @ObjectName = OBJECT_NAME(@ObjectId, @DbId)
            IF @ObjectName IS NULL AND @DbName IS NOT NULL
            BEGIN
                SET @Sql = N'SELECT @SchemaName = s.name, @ObjectName = o.name FROM ' + QUOTENAME(@DbName) + N'.sys.objects AS o INNER JOIN ' + QUOTENAME(@DbName) + N'.sys.schemas AS s ON s.schema_id = o.schema_id WHERE o.object_id = @ObjectId;'
                EXEC sys.sp_executesql @Sql, N'@ObjectId int, @SchemaName sysname OUTPUT, @ObjectName sysname OUTPUT', @ObjectId = @ObjectId, @SchemaName = @SchemaName OUTPUT, @ObjectName = @ObjectName OUTPUT
            END
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
        END CATCH
        SET @Decoded = N'OBJECT ' + ISNULL(@DbName, N'?') + N'.' + ISNULL(QUOTENAME(@SchemaName), N'?') + N'.' + ISNULL(QUOTENAME(@ObjectName), N'?') + N' object_id=' + CONVERT(varchar(12), @ObjectId)
    END
    ELSE IF @ResourceType = 'FILE' AND @DbId IS NOT NULL
        SET @Decoded = N'FILE ' + ISNULL(@DbName, N'?') + N' file_id=' + ISNULL(CONVERT(varchar(12), @FileId), N'?')
    ELSE IF @ResourceType = 'EXTENT' AND @DbId IS NOT NULL
        SET @Decoded = N'EXTENT ' + ISNULL(@DbName, N'?') + N':' + ISNULL(CONVERT(varchar(12), @FileId), N'?') + N':' + ISNULL(CONVERT(varchar(12), @PageId), N'?')
    ELSE IF @ResourceType = 'DATABASE' AND @DbId IS NOT NULL
        SET @Decoded = N'DATABASE ' + ISNULL(@DbName, CONVERT(varchar(12), @DbId))
    ELSE IF @ResourceType = 'ALLOCATION_UNIT' AND @DbId IS NOT NULL AND @AllocUnitId IS NOT NULL AND @DbName IS NOT NULL AND ISNULL(@DbStatus, N'') = N'ONLINE'
    BEGIN
        BEGIN TRY
            SET @Sql = N'SELECT @ObjectId = p.object_id, @IndexId = p.index_id, @SchemaName = OBJECT_SCHEMA_NAME(p.object_id, @DbId), @ObjectName = OBJECT_NAME(p.object_id, @DbId), @IndexName = i.name FROM ' + QUOTENAME(@DbName) + N'.sys.allocation_units AS au INNER JOIN ' + QUOTENAME(@DbName) + N'.sys.partitions AS p ON (au.type IN (1, 3) AND p.partition_id = au.container_id) OR (au.type = 2 AND p.hobt_id = au.container_id) INNER JOIN ' + QUOTENAME(@DbName) + N'.sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE au.allocation_unit_id = @AllocUnitId;'
            EXEC sys.sp_executesql @Sql,
                N'@AllocUnitId bigint, @DbId int, @ObjectId int OUTPUT, @IndexId int OUTPUT, @SchemaName sysname OUTPUT, @ObjectName sysname OUTPUT, @IndexName sysname OUTPUT',
                @AllocUnitId = @AllocUnitId, @DbId = @DbId, @ObjectId = @ObjectId OUTPUT, @IndexId = @IndexId OUTPUT, @SchemaName = @SchemaName OUTPUT, @ObjectName = @ObjectName OUTPUT, @IndexName = @IndexName OUTPUT
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
        END CATCH
        SET @Decoded = N'ALLOCATION_UNIT ' + ISNULL(@DbName, N'?') + N'.' + ISNULL(QUOTENAME(@SchemaName), N'?') + N'.' + ISNULL(QUOTENAME(@ObjectName), N'?') + N' alloc_unit_id=' + CONVERT(varchar(30), @AllocUnitId)
    END
    ELSE IF @ResourceType = 'HOBT' AND @DbId IS NOT NULL AND @HobtId IS NOT NULL AND @DbName IS NOT NULL AND ISNULL(@DbStatus, N'') = N'ONLINE'
    BEGIN
        BEGIN TRY
            SET @Sql = N'SELECT @ObjectId = p.object_id, @IndexId = p.index_id, @SchemaName = OBJECT_SCHEMA_NAME(p.object_id, @DbId), @ObjectName = OBJECT_NAME(p.object_id, @DbId), @IndexName = i.name FROM ' + QUOTENAME(@DbName) + N'.sys.partitions AS p INNER JOIN ' + QUOTENAME(@DbName) + N'.sys.indexes AS i ON i.object_id = p.object_id AND i.index_id = p.index_id WHERE p.hobt_id = @HobtId;'
            EXEC sys.sp_executesql @Sql,
                N'@HobtId bigint, @DbId int, @ObjectId int OUTPUT, @IndexId int OUTPUT, @SchemaName sysname OUTPUT, @ObjectName sysname OUTPUT, @IndexName sysname OUTPUT',
                @HobtId = @HobtId, @DbId = @DbId, @ObjectId = @ObjectId OUTPUT, @IndexId = @IndexId OUTPUT, @SchemaName = @SchemaName OUTPUT, @ObjectName = @ObjectName OUTPUT, @IndexName = @IndexName OUTPUT
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
        END CATCH
        SET @Decoded = N'HOBT ' + ISNULL(@DbName, N'?') + N'.' + ISNULL(QUOTENAME(@SchemaName), N'?') + N'.' + ISNULL(QUOTENAME(@ObjectName), N'?') + N' hobt_id=' + CONVERT(varchar(30), @HobtId)
    END
    IF @Decoded IS NULL
        SET @Decoded = ISNULL(@ResourceType + N' ', N'') + ISNULL(@Token, N'') + CASE WHEN @ResourceDescription IS NOT NULL THEN N' | ' + LEFT(@ResourceDescription, 400) ELSE N'' END
    ELSE IF @ResourceDescription IS NOT NULL AND CHARINDEX(@ResourceDescription, @Decoded) = 0
        SET @Decoded = LEFT(@Decoded + N' | ' + LEFT(@ResourceDescription, 300), 1000)
    UPDATE d
    SET
        ResourceType = @ResourceType,
        DatabaseId = @DbId,
        DatabaseName = @DbName,
        SchemaName = @SchemaName,
        ObjectName = @ObjectName,
        IndexName = @IndexName,
        ObjectId = @ObjectId,
        IndexId = @IndexId,
        FileId = @FileId,
        PageId = @PageId,
        SlotId = @SlotId,
        HobtId = @HobtId,
        Decoded = @Decoded
    FROM #Decode AS d
    WHERE d.DecodeId = @DecodeId
END
UPDATE a
SET WaitResourceDecoded = d.Decoded
FROM #Activity AS a
INNER JOIN #Decode AS d
    ON d.SessionId = a.SessionId
INSERT INTO #Sql (SessionId, ObjectName, CurrentStatement, MostRecentSql, InputBuffer, PlanSource, QueryPlan)
SELECT
    a.SessionId,
    a.ObjectName,
    CASE
        WHEN st.encrypted = 1 THEN N'(encrypted)'
        WHEN st.text IS NULL THEN NULL
        WHEN a.StatementStartOffset IS NULL THEN st.text
        ELSE SUBSTRING(
            st.text,
            (a.StatementStartOffset / 2) + 1,
            CASE
                WHEN a.StatementEndOffset IS NULL OR a.StatementEndOffset < a.StatementStartOffset THEN 2147483647
                ELSE ((a.StatementEndOffset - a.StatementStartOffset) / 2) + 1
            END)
    END,
    CASE WHEN recent.encrypted = 1 THEN N'(encrypted)' ELSE recent.text END,
    ib.event_info,
    NULL,
    NULL
FROM #Activity AS a
LEFT JOIN #Connections AS c
    ON c.session_id = a.SessionId
OUTER APPLY sys.dm_exec_sql_text(a.SqlHandle) AS st
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS recent
OUTER APPLY sys.dm_exec_input_buffer(a.SessionId, a.RequestId) AS ib
IF @IncludePlans = 1
BEGIN
    SET @SessionId = 0
    WHILE 1 = 1
    BEGIN
        SELECT @SessionId = MIN(a.SessionId) FROM #Activity AS a WHERE a.SessionId > @SessionId
        IF @SessionId IS NULL BREAK
        SET @PlanXml = NULL
        SET @PlanSource = NULL
        SET @PlanHandle = NULL
        SELECT @PlanHandle = a.PlanHandle, @RequestId = a.RequestId
        FROM #Activity AS a
        WHERE a.SessionId = @SessionId
        BEGIN TRY
            SELECT @PlanXml = s.query_plan
            FROM sys.dm_exec_query_statistics_xml(@SessionId) AS s
            IF @PlanXml IS NOT NULL
                SET @PlanSource = 'query_statistics_xml'
        END TRY
        BEGIN CATCH
            SET @PlanXml = NULL
        END CATCH
        IF @PlanXml IS NULL AND @PlanHandle IS NOT NULL
        BEGIN
            BEGIN TRY
                SELECT @PlanXml = p.query_plan
                FROM sys.dm_exec_query_plan(@PlanHandle) AS p
                IF @PlanXml IS NOT NULL
                    SET @PlanSource = 'query_plan'
            END TRY
            BEGIN CATCH
                SET @PlanXml = NULL
            END CATCH
        END
        UPDATE q
        SET QueryPlan = @PlanXml, PlanSource = @PlanSource
        FROM #Sql AS q
        WHERE q.SessionId = @SessionId
    END
END
SELECT @HeadBlockers = COUNT(*) FROM #Activity WHERE IsHeadBlocker = 1
SELECT @BlockedSessions = COUNT(*) FROM #Activity WHERE BlockedBy IS NOT NULL
SELECT @ChainCount = COUNT(DISTINCT HeadSessionId) FROM #Chain
SELECT @SleepingHeadOpenTran = COUNT(*) FROM #Activity WHERE Role = 'SleepingHeadBlocker'
SELECT @ParallelWaitSessions = COUNT(*) FROM #Requests WHERE wait_type LIKE N'CX%' OR wait_type IN (N'EXCHANGE', N'CXPACKET', N'CXCONSUMER')
IF EXISTS (SELECT 1 FROM #Activity WHERE Role = 'SleepingHeadBlocker')
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    SELECT
        'Critical',
        N'Sleeping head blocker with an open transaction',
        N'Session ' + CONVERT(varchar(12), a.SessionId) + N' login ' + ISNULL(a.LoginName, N'?') + N' host ' + ISNULL(a.HostName, N'?') + N' program ' + ISNULL(a.ProgramName, N'?') + N' open_tran=' + CONVERT(varchar(12), a.OpenTranCount) + N' last_request_end=' + ISNULL(CONVERT(varchar(19), a.LastRequestEndTime, 120), N'?'),
        N'Find the application that left the transaction open. Kill only after confirming the session is abandoned; otherwise commit or roll back from the client.'
    FROM #Activity AS a
    WHERE a.Role = 'SleepingHeadBlocker'
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT
    CASE WHEN ISNULL(x.OpenTranSeconds, 0) >= 300 THEN 'High' ELSE 'Medium' END,
    N'Long-running open transaction',
    N'Session ' + CONVERT(varchar(12), x.SessionId) + N' transaction_id=' + CONVERT(varchar(30), x.transaction_id) + N' age_seconds=' + CONVERT(varchar(20), x.OpenTranSeconds) + N' name=' + ISNULL(x.name, N'?'),
    N'Identify the batch that began the transaction and why it has not committed. Long open transactions hold locks and delay log truncation.'
FROM
(
    SELECT
        st.session_id AS SessionId,
        at.transaction_id,
        at.name,
        OpenTranSeconds = CAST(CASE
            WHEN at.transaction_begin_time IS NULL THEN NULL
            WHEN at.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN 2073600
            ELSE DATEDIFF(millisecond, CASE WHEN at.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN @SnapshotTime ELSE at.transaction_begin_time END, @SnapshotTime) / 1000.0
        END AS decimal(12, 3))
    FROM #SessionTran AS st
    INNER JOIN #ActiveTran AS at
        ON at.transaction_id = st.transaction_id
    INNER JOIN #Activity AS a
        ON a.SessionId = st.session_id
    WHERE at.transaction_begin_time IS NOT NULL
) AS x
WHERE ISNULL(x.OpenTranSeconds, 0) >= 30
IF @IncludeLocks = 1
BEGIN
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    SELECT DISTINCT
        'High',
        N'Lock escalation or table-level lock held by a blocker',
        N'Session ' + CONVERT(varchar(12), l.request_session_id) + N' holds ' + l.request_mode + N' on OBJECT ' + ISNULL(DB_NAME(l.resource_database_id), N'?') + N' object_id=' + CONVERT(varchar(20), l.resource_associated_entity_id) + N' status=' + l.request_status,
        N'A table-level X/S/IX lock blocks many readers or writers. Check for missing indexes, large updates, or LOCK TABLE / TABLOCK hints.'
    FROM #Locks AS l
    INNER JOIN #Activity AS a
        ON a.SessionId = l.request_session_id
    WHERE l.resource_type = N'OBJECT'
      AND l.request_status = N'GRANT'
      AND l.request_mode IN (N'X', N'S', N'SIX', N'Sch-M', N'SCH-M')
      AND a.IsBlocker = 1
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    SELECT
        'Medium',
        N'Large lock count on one object',
        N'Session ' + CONVERT(varchar(12), x.request_session_id) + N' holds ' + CONVERT(varchar(12), x.LockCount) + N' locks on dbid=' + CONVERT(varchar(12), x.resource_database_id) + N' object_id=' + CONVERT(varchar(12), x.ObjectId),
        N'Lock counts in the thousands can escalate to a table lock. Review the statement, isolation level, and index coverage.'
    FROM
    (
        SELECT
            l.request_session_id,
            l.resource_database_id,
            ObjectId = CASE WHEN l.resource_type = N'OBJECT' THEN CONVERT(int, l.resource_associated_entity_id) ELSE NULL END,
            LockCount = COUNT(*)
        FROM #Locks AS l
        INNER JOIN #Activity AS a
            ON a.SessionId = l.request_session_id
        GROUP BY l.request_session_id, l.resource_database_id, CASE WHEN l.resource_type = N'OBJECT' THEN CONVERT(int, l.resource_associated_entity_id) ELSE NULL END
    ) AS x
    WHERE x.LockCount >= 5000
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    SELECT DISTINCT
        'High',
        N'Blocking on a schema modification lock',
        N'Session ' + CONVERT(varchar(12), a.SessionId) + N' waits ' + ISNULL(a.WaitType, N'?') + N' resource ' + ISNULL(a.WaitResourceDecoded, a.WaitResource) + N' blocked_by=' + CONVERT(varchar(12), a.BlockedBy),
        N'Sch-M is taken by DDL, index rebuilds, and some partition switches. Wait for the DDL to finish or reschedule it; do not add more schema work behind it.'
    FROM #Activity AS a
    WHERE a.BlockedBy IS NOT NULL
      AND (a.WaitType LIKE N'LCK_M_SCH_M%' OR a.WaitType LIKE N'LCK_M_SCH_S%' OR EXISTS (
            SELECT 1 FROM #Locks AS l
            WHERE l.request_session_id = a.SessionId
              AND l.request_status = N'WAIT'
              AND l.request_mode IN (N'Sch-M', N'Sch-S')
          ))
END
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT DISTINCT
    'Medium',
    N'SERIALIZABLE or REPEATABLE READ isolation',
    N'Session ' + CONVERT(varchar(12), a.SessionId) + N' isolation=' + a.IsolationLevel + N' role=' + a.Role,
    N'These isolation levels hold shared locks until the transaction ends. Prefer READ COMMITTED SNAPSHOT where the application can tolerate it.'
FROM #Activity AS a
WHERE a.IsolationLevel IN ('RepeatableRead', 'Serializable')
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT DISTINCT
    'Medium',
    N'Implicit transaction',
    N'Session ' + CONVERT(varchar(12), st.session_id) + N' transaction name=' + ISNULL(at.name, N'?'),
    N'IMPLICIT_TRANSACTIONS leaves a transaction open after each statement until COMMIT. Check connection settings and application code.'
FROM #SessionTran AS st
INNER JOIN #ActiveTran AS at
    ON at.transaction_id = st.transaction_id
INNER JOIN #Activity AS a
    ON a.SessionId = st.session_id
WHERE at.name = N'implicit_transaction'
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT
    'Medium',
    N'tempdb or PAGELATCH allocation contention',
    N'Session ' + CONVERT(varchar(12), a.SessionId) + N' wait_type=' + ISNULL(a.WaitType, N'?') + N' resource=' + ISNULL(a.WaitResource, N'?') + N' decoded=' + ISNULL(a.WaitResourceDecoded, N'?'),
    N'This is latch contention, not lock blocking. Check tempdb file count and size, PFS/GAM/SGAM hot pages, and heavy temp-table or hash spill workloads.'
FROM #Activity AS a
WHERE (a.WaitType LIKE N'PAGELATCH%' OR a.WaitType LIKE N'PAGEIOLATCH%')
  AND (a.DatabaseId = 2 OR a.WaitResource LIKE N'2:%' OR a.WaitResourceDecoded LIKE N'%tempdb%')
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT
    CASE WHEN hs.BlockedSessionCount >= 10 THEN 'High' ELSE 'Medium' END,
    N'Many sessions blocked behind one head',
    N'Head session ' + CONVERT(varchar(12), hs.HeadSessionId) + N' blocked_sessions=' + CONVERT(varchar(12), hs.BlockedSessionCount) + N' max_depth=' + CONVERT(varchar(12), hs.MaxChainDepth) + N' max_wait_seconds=' + CONVERT(varchar(20), hs.MaxWaitSeconds),
    N'Resolve the head blocker first. Downstream sessions usually clear as soon as the head commits, rolls back, or is killed.'
FROM #HeadStats AS hs
WHERE hs.BlockedSessionCount >= 5
INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
SELECT
    'Medium',
    N'Blocked on a KEY or PAGE in a hot index',
    N'Database ' + ISNULL(d.DatabaseName, N'?') + N' object ' + ISNULL(d.SchemaName, N'?') + N'.' + ISNULL(d.ObjectName, N'?') + N' index ' + ISNULL(d.IndexName, N'?') + N' waiter_count=' + CONVERT(varchar(12), COUNT(*)),
    N'Hot-spot indexes (identity, datetime, queue tables) serialize writers. Check fill factor, partitioning, and whether the blocker is a sleeping open transaction.'
FROM #Decode AS d
INNER JOIN #Activity AS a
    ON a.SessionId = d.SessionId
WHERE a.BlockedBy IS NOT NULL
  AND d.ResourceType IN ('KEY', 'PAGE', 'RID', 'HOBT')
  AND d.ObjectName IS NOT NULL
GROUP BY d.DatabaseName, d.SchemaName, d.ObjectName, d.IndexName
HAVING COUNT(*) >= 2
SET @RcsiOffList = STUFF((
    SELECT N', ' + d.name
    FROM sys.databases AS d
    WHERE d.is_read_committed_snapshot_on = 0
      AND d.database_id IN (SELECT a.DatabaseId FROM #Activity AS a WHERE a.DatabaseId IS NOT NULL)
    FOR XML PATH(''), TYPE
).value('.', 'nvarchar(max)'), 1, 2, N'')
IF @RcsiOffList IS NOT NULL
   AND EXISTS (
        SELECT 1
        FROM #Activity AS a
        WHERE a.BlockedBy IS NOT NULL
          AND (a.WaitType LIKE N'LCK_M_S%' OR a.WaitType LIKE N'LCK_M_IS%' OR a.Command LIKE N'SELECT%')
   )
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    VALUES (
        'Medium',
        N'Read committed snapshot is off while readers wait on writers',
        N'Databases with RCSI off: ' + @RcsiOffList,
        N'Enable READ_COMMITTED_SNAPSHOT on the database after testing so readers are not blocked by writers. This does not remove writer-writer blocking.'
    )
IF @ParallelWaitSessions > 0 AND @BlockedSessions > 0
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    VALUES (
        'Info',
        N'Parallel exchange waits are present and are not treated as lock blocking',
        N'CXPACKET/CXCONSUMER or related waits on ' + CONVERT(varchar(12), @ParallelWaitSessions) + N' request(s). Self-blocking exchange waits are excluded from chain heads.',
        N'Tune parallelism separately from blocking. CXPACKET alone is not a blocking chain.'
    )
IF ISNULL(@BlockedProcessThreshold, 0) = 0
    INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
    VALUES (
        'Low',
        N'Blocked process threshold is not configured',
        N'sp_configure ''blocked process threshold (s)'' is 0, so blocked_process_report events are not generated.',
        N'Set blocked process threshold to a value such as 5 or 10 seconds and capture blocked_process_report in an Extended Events session.'
    )
IF @IncludeHistory = 1
BEGIN
    IF EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'system_health')
        SET @SystemHealthRunning = 1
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
    BEGIN TRY
        INSERT INTO #XeFiles (SessionName, FilePattern)
        SELECT DISTINCT
            s.name,
            CASE
                WHEN CHARINDEX(N'\', CONVERT(nvarchar(400), f.value)) = 0
                 AND CHARINDEX(N'/', CONVERT(nvarchar(400), f.value)) = 0
                 AND @LogDirectory IS NOT NULL
                THEN @LogDirectory
                ELSE N''
            END
            + CASE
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
          AND (
                s.name = N'system_health'
                OR EXISTS (
                    SELECT 1
                    FROM sys.server_event_session_events AS e
                    WHERE e.event_session_id = s.event_session_id
                      AND e.name = N'blocked_process_report'
                )
              )
    END TRY
    BEGIN CATCH
        SET @HistoryNote = LEFT(@HistoryNote + N' Could not read Extended Events file-target catalog. ' + ERROR_MESSAGE(), 1000)
    END CATCH
    IF @LogDirectory IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM #XeFiles WHERE SessionName = N'system_health')
        INSERT INTO #XeFiles (SessionName, FilePattern) VALUES (N'system_health', @LogDirectory + N'system_health*.xel')
    SET @XeKey = N''
    WHILE 1 = 1
    BEGIN
        SELECT TOP (1)
            @XeSession = xf.SessionName,
            @XePattern = xf.FilePattern
        FROM #XeFiles AS xf
        WHERE xf.SessionName + N'|' + xf.FilePattern > @XeKey
        ORDER BY xf.SessionName, xf.FilePattern
        IF @@ROWCOUNT = 0 BREAK
        SET @XeKey = @XeSession + N'|' + @XePattern
        BEGIN TRY
            INSERT INTO #Deadlocks (EventTimeUtc, HistorySource, DeadlockXml)
            SELECT TOP (200)
                xf.timestamp_utc,
                'event_file:' + @XeSession,
                CAST(xf.event_data AS xml)
            FROM sys.fn_xe_file_target_read_file(@XePattern, NULL, NULL, NULL) AS xf
            WHERE xf.object_name = N'xml_deadlock_report'
              AND CONVERT(datetime2(3), xf.timestamp_utc) >= @HistoryStartUtc
            ORDER BY xf.timestamp_utc DESC
        END TRY
        BEGIN CATCH
            SET @HistoryNote = LEFT(@HistoryNote + N' event_file deadlock read failed for ' + @XePattern + N': ' + ERROR_MESSAGE(), 1000)
        END CATCH
        BEGIN TRY
            INSERT INTO #BlockedReports
            (
                EventTimeUtc, HistorySource, XeSessionName, BlockedSessionId, BlockingSessionId, WaitSeconds,
                LockMode, WaitResource, BlockedLogin, BlockingLogin, BlockedHost, BlockingHost, BlockedStatement, BlockingStatement
            )
            SELECT TOP (500)
                xf.timestamp_utc,
                'event_file',
                @XeSession,
                CASE WHEN blocked.spid NOT LIKE N'%[^0-9]%' AND blocked.spid <> N'' THEN CONVERT(int, blocked.spid) ELSE NULL END,
                CASE WHEN blocking.spid NOT LIKE N'%[^0-9]%' AND blocking.spid <> N'' THEN CONVERT(int, blocking.spid) ELSE NULL END,
                CASE WHEN blocked.waittime NOT LIKE N'%[^0-9]%' AND blocked.waittime <> N'' THEN CONVERT(decimal(12, 3), CONVERT(bigint, blocked.waittime) / 1000.0) ELSE NULL END,
                blocked.lockMode,
                blocked.waitresource,
                blocked.loginname,
                blocking.loginname,
                blocked.hostname,
                blocking.hostname,
                COALESCE(blocked.inputbuf, blocked.frame),
                COALESCE(blocking.inputbuf, blocking.frame)
            FROM sys.fn_xe_file_target_read_file(@XePattern, NULL, NULL, NULL) AS xf
            CROSS APPLY (SELECT EventXmlDoc = CAST(xf.event_data AS xml)) AS xd
            CROSS APPLY
            (
                SELECT
                    spid = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@spid)[1]', 'nvarchar(20)'),
                    waittime = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waittime)[1]', 'nvarchar(20)'),
                    lockMode = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@lockMode)[1]', 'nvarchar(60)'),
                    waitresource = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waitresource)[1]', 'nvarchar(256)'),
                    loginname = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@loginname)[1]', 'nvarchar(128)'),
                    hostname = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@hostname)[1]', 'nvarchar(128)'),
                    inputbuf = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/inputbuf)[1]', 'nvarchar(max)'),
                    frame = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/executionStack/frame)[1]', 'nvarchar(max)')
            ) AS blocked
            CROSS APPLY
            (
                SELECT
                    spid = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@spid)[1]', 'nvarchar(20)'),
                    loginname = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@loginname)[1]', 'nvarchar(128)'),
                    hostname = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@hostname)[1]', 'nvarchar(128)'),
                    inputbuf = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/inputbuf)[1]', 'nvarchar(max)'),
                    frame = xd.EventXmlDoc.value('(/event/data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/executionStack/frame)[1]', 'nvarchar(max)')
            ) AS blocking
            WHERE xf.object_name = N'blocked_process_report'
              AND CONVERT(datetime2(3), xf.timestamp_utc) >= @HistoryStartUtc
            ORDER BY xf.timestamp_utc DESC
        END TRY
        BEGIN CATCH
            SET @HistoryNote = LEFT(@HistoryNote + N' event_file blocked_process read failed for ' + @XePattern + N': ' + ERROR_MESSAGE(), 1000)
        END CATCH
    END
    IF NOT EXISTS (SELECT 1 FROM #Deadlocks) AND @SystemHealthRunning = 1
    BEGIN
        BEGIN TRY
            SELECT @TargetXml = CAST(t.target_data AS xml)
            FROM sys.dm_xe_sessions AS s
            INNER JOIN sys.dm_xe_session_targets AS t
                ON t.event_session_address = s.address
            WHERE s.name = N'system_health'
              AND t.target_name = N'ring_buffer'
            INSERT INTO #Deadlocks (EventTimeUtc, HistorySource, DeadlockXml)
            SELECT TOP (200)
                n.e.value('(@timestamp)[1]', 'datetime2(3)'),
                'ring_buffer:system_health',
                n.e.query('.')
            FROM @TargetXml.nodes('/RingBufferTarget/event[@name="xml_deadlock_report"]') AS n(e)
            WHERE n.e.value('(@timestamp)[1]', 'datetime2(3)') >= @HistoryStartUtc
            ORDER BY n.e.value('(@timestamp)[1]', 'datetime2(3)') DESC
        END TRY
        BEGIN CATCH
            SET @HistoryNote = LEFT(@HistoryNote + N' system_health ring_buffer deadlock read failed: ' + ERROR_MESSAGE(), 1000)
        END CATCH
    END
    BEGIN TRY
        DECLARE xe_blocked CURSOR LOCAL FAST_FORWARD FOR
        SELECT s.name
        FROM sys.dm_xe_sessions AS s
        INNER JOIN sys.dm_xe_session_events AS e
            ON e.event_session_address = s.address
        WHERE e.event_name = N'blocked_process_report'
        OPEN xe_blocked
        FETCH NEXT FROM xe_blocked INTO @XeSession
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @BlockedProcessXeRunning = 1
            IF NOT EXISTS (SELECT 1 FROM #BlockedReports WHERE XeSessionName = @XeSession)
            BEGIN
                BEGIN TRY
                    SELECT @TargetXml = CAST(t.target_data AS xml)
                    FROM sys.dm_xe_sessions AS s
                    INNER JOIN sys.dm_xe_session_targets AS t
                        ON t.event_session_address = s.address
                    WHERE s.name = @XeSession
                      AND t.target_name = N'ring_buffer'
                    IF @TargetXml IS NOT NULL
                    BEGIN
                        INSERT INTO #BlockedReports
                        (
                            EventTimeUtc, HistorySource, XeSessionName, BlockedSessionId, BlockingSessionId, WaitSeconds,
                            LockMode, WaitResource, BlockedLogin, BlockingLogin, BlockedHost, BlockingHost, BlockedStatement, BlockingStatement
                        )
                        SELECT TOP (500)
                            n.e.value('(@timestamp)[1]', 'datetime2(3)'),
                            'ring_buffer',
                            @XeSession,
                            CASE WHEN n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@spid)[1]', 'nvarchar(20)') NOT LIKE N'%[^0-9]%' THEN CONVERT(int, n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@spid)[1]', 'nvarchar(20)')) ELSE NULL END,
                            CASE WHEN n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@spid)[1]', 'nvarchar(20)') NOT LIKE N'%[^0-9]%' THEN CONVERT(int, n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@spid)[1]', 'nvarchar(20)')) ELSE NULL END,
                            CASE WHEN n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waittime)[1]', 'nvarchar(20)') NOT LIKE N'%[^0-9]%' THEN CONVERT(decimal(12, 3), CONVERT(bigint, n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waittime)[1]', 'nvarchar(20)')) / 1000.0) ELSE NULL END,
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@lockMode)[1]', 'nvarchar(60)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waitresource)[1]', 'nvarchar(256)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@loginname)[1]', 'nvarchar(128)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@loginname)[1]', 'nvarchar(128)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@hostname)[1]', 'nvarchar(128)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/@hostname)[1]', 'nvarchar(128)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/inputbuf)[1]', 'nvarchar(max)'),
                            n.e.value('(data[@name="blocked_process"]/value/blocked-process-report/blocking-process/process/inputbuf)[1]', 'nvarchar(max)')
                        FROM @TargetXml.nodes('/RingBufferTarget/event[@name="blocked_process_report"]') AS n(e)
                        WHERE n.e.value('(@timestamp)[1]', 'datetime2(3)') >= @HistoryStartUtc
                    END
                END TRY
                BEGIN CATCH
                    SET @HistoryNote = LEFT(@HistoryNote + N' ring_buffer blocked_process read failed for ' + @XeSession + N': ' + ERROR_MESSAGE(), 1000)
                END CATCH
            END
            FETCH NEXT FROM xe_blocked INTO @XeSession
        END
        CLOSE xe_blocked
        DEALLOCATE xe_blocked
    END TRY
    BEGIN CATCH
        SET @HistoryNote = LEFT(@HistoryNote + N' blocked_process session enumeration failed: ' + ERROR_MESSAGE(), 1000)
        IF CURSOR_STATUS('local', 'xe_blocked') >= 0
        BEGIN
            CLOSE xe_blocked
            DEALLOCATE xe_blocked
        END
    END CATCH
    UPDATE d
    SET
        VictimProcess = STUFF((
            SELECT N', ' + v.p.value('(@id)[1]', 'nvarchar(100)')
            FROM d.DeadlockXml.nodes('//victimProcess') AS v(p)
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N''),
        ProcessList = STUFF((
            SELECT N'; spid=' + ISNULL(p.n.value('(@spid)[1]', 'nvarchar(20)'), N'?')
                + N' login=' + ISNULL(p.n.value('(@loginname)[1]', 'nvarchar(128)'), N'?')
                + N' wait=' + ISNULL(p.n.value('(@waitresource)[1]', 'nvarchar(256)'), N'?')
            FROM d.DeadlockXml.nodes('//process-list/process') AS p(n)
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N''),
        ResourceList = STUFF((
            SELECT N'; ' + r.n.value('local-name(.)', 'nvarchar(60)')
                + N' object=' + ISNULL(r.n.value('(@objectname)[1]', 'nvarchar(256)'), N'?')
                + N' index=' + ISNULL(r.n.value('(@indexname)[1]', 'nvarchar(128)'), N'')
                + N' mode=' + ISNULL(r.n.value('(@mode)[1]', 'nvarchar(20)'), N'?')
            FROM d.DeadlockXml.nodes('//resource-list/*') AS r(n)
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N''),
        ObjectList = STUFF((
            SELECT DISTINCT N', ' + r.n.value('(@objectname)[1]', 'nvarchar(256)')
            FROM d.DeadlockXml.nodes('//resource-list/*') AS r(n)
            WHERE r.n.value('(@objectname)[1]', 'nvarchar(256)') IS NOT NULL
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 2, N''),
        StatementList = STUFF((
            SELECT N' | spid ' + ISNULL(p.n.value('(@spid)[1]', 'nvarchar(20)'), N'?') + N': ' + ISNULL(p.n.value('(inputbuf)[1]', 'nvarchar(max)'), p.n.value('(executionStack/frame)[1]', 'nvarchar(max)'))
            FROM d.DeadlockXml.nodes('//process-list/process') AS p(n)
            FOR XML PATH(''), TYPE
        ).value('.', 'nvarchar(max)'), 1, 3, N'')
    FROM #Deadlocks AS d
    SELECT @DeadlockCount = COUNT(*) FROM #Deadlocks
    SELECT @BlockedProcessCount = COUNT(*) FROM #BlockedReports
    IF @DeadlockCount = 0
        INSERT INTO #Findings (Severity, Finding, Evidence, Recommendation)
        VALUES (
            'Low',
            N'No deadlock history found in the requested window',
            N'system_health running=' + CASE WHEN @SystemHealthRunning = 1 THEN N'yes' ELSE N'no' END + N'; window hours=' + CONVERT(varchar(12), @HistoryHours) + ISNULL(N'; ' + NULLIF(@HistoryNote, N''), N''),
            N'Confirm the system_health Extended Events session is running and retaining xml_deadlock_report. Absence of rows can also mean no deadlock occurred.'
        )
END
SELECT @FindingCount = COUNT(*) FROM #Findings
SET @ElapsedSeconds = CAST(CASE WHEN DATEDIFF(millisecond, @StartedAt, GETDATE()) < 0 THEN 0 ELSE DATEDIFF(millisecond, @StartedAt, GETDATE()) END / 1000.0 AS decimal(12, 3))
IF @Print = 1
BEGIN
    PRINT '======================'
    PRINT '= BLOCKING ANALYSIS  ='
    PRINT '======================'
    PRINT CONVERT(char(19), @SnapshotTime, 120)
    PRINT 'Version ' + @Version
    PRINT ' '
    IF @BlockedSessions = 0
        PRINT 'No blocking detected'
    ELSE
    BEGIN
        SET @PrintLine = N'Head blockers: ' + CONVERT(varchar(8), @HeadBlockers)
        PRINT @PrintLine
        SET @PrintLine = N'Blocked SPIDs: ' + CONVERT(varchar(8), @BlockedSessions)
        PRINT @PrintLine
        SET @SessionId = 0
        WHILE 1 = 1
        BEGIN
            SELECT @SessionId = MIN(c.HeadSessionId) FROM #Chain AS c WHERE c.HeadSessionId > @SessionId
            IF @SessionId IS NULL BREAK
            PRINT ' '
            SET @PrintLine = N'Chain head ' + CONVERT(varchar(12), @SessionId)
            PRINT @PrintLine
            DECLARE chain_print CURSOR LOCAL FAST_FORWARD FOR
            SELECT
                CONVERT(nvarchar(4000),
                    c.TreePath + N'  ' + ISNULL(a.Role, N'') + N'  ' + ISNULL(a.LoginName, N'') + N'  '
                    + ISNULL(a.WaitType, N'') + N'  wait_s=' + ISNULL(CONVERT(varchar(20), a.WaitSeconds), N'')
                    + N'  ' + ISNULL(a.WaitResourceDecoded, ISNULL(a.WaitResource, N'')))
            FROM #Chain AS c
            INNER JOIN #Activity AS a
                ON a.SessionId = c.SessionId
            WHERE c.HeadSessionId = @SessionId
            ORDER BY c.ChainLevel, c.SessionId
            OPEN chain_print
            FETCH NEXT FROM chain_print INTO @PrintLine
            WHILE @@FETCH_STATUS = 0
            BEGIN
                PRINT @PrintLine
                FETCH NEXT FROM chain_print INTO @PrintLine
            END
            CLOSE chain_print
            DEALLOCATE chain_print
        END
    END
    SET @PrintLine = N'Elapsed seconds: ' + CONVERT(varchar(20), @ElapsedSeconds)
    PRINT @PrintLine
END
SELECT
    ReportSection            = CONVERT(varchar(40), 'SUMMARY'),
    SnapshotTime             = CONVERT(char(19), @SnapshotTime, 120),
    ProcedureVersion         = @Version,
    ServerName               = @@SERVERNAME,
    FilterDatabase           = @Database,
    Status                   = CASE WHEN @BlockedSessions = 0 THEN N'No blocking detected' ELSE N'Blocking detected' END,
    HeadBlockers             = @HeadBlockers,
    BlockedSessions          = @BlockedSessions,
    ChainCount               = @ChainCount,
    SleepingHeadOpenTran     = @SleepingHeadOpenTran,
    ParallelWaitSessions     = @ParallelWaitSessions,
    FindingCount             = @FindingCount,
    BlockedProcessThreshold  = @BlockedProcessThreshold,
    IncludeHistory           = @IncludeHistory,
    HistoryHours             = @HistoryHours,
    DeadlockHistoryCount     = @DeadlockCount,
    BlockedProcessHistoryCount = @BlockedProcessCount,
    HistoryNote              = NULLIF(@HistoryNote, N''),
    ElapsedSeconds           = @ElapsedSeconds
SELECT
    ReportSection   = CONVERT(varchar(40), 'FINDINGS'),
    Severity,
    Finding,
    Evidence,
    Recommendation
FROM #Findings
ORDER BY
    CASE Severity WHEN 'Critical' THEN 0 WHEN 'High' THEN 1 WHEN 'Medium' THEN 2 WHEN 'Low' THEN 3 ELSE 4 END,
    FindingId
SELECT
    ReportSection         = CONVERT(varchar(40), 'CHAINS'),
    c.HeadSessionId,
    hs.BlockedSessionCount,
    hs.MaxChainDepth,
    hs.TotalWaitSeconds,
    hs.MaxWaitSeconds,
    c.ChainLevel,
    c.TreePath,
    c.BlockingPath,
    c.SessionId,
    c.BlockedBy,
    a.Role,
    a.LoginName,
    a.HostName,
    a.DatabaseName,
    a.Status,
    a.WaitType,
    a.WaitSeconds,
    a.WaitResource,
    a.WaitResourceDecoded,
    a.OpenTranCount,
    a.SleepingWithOpenTran,
    CurrentStatement      = q.CurrentStatement
FROM #Chain AS c
INNER JOIN #Activity AS a
    ON a.SessionId = c.SessionId
LEFT JOIN #HeadStats AS hs
    ON hs.HeadSessionId = c.HeadSessionId
LEFT JOIN #Sql AS q
    ON q.SessionId = c.SessionId
ORDER BY c.HeadSessionId, c.ChainLevel, c.SessionId
IF @LevelNorm = 'detailed'
BEGIN
    SELECT
        ReportSection          = CONVERT(varchar(40), 'SESSIONS'),
        a.Role,
        a.SessionId,
        a.RequestId,
        a.BlockedBy,
        a.HeadBlockerId,
        a.IsHeadBlocker,
        a.SleepingWithOpenTran,
        a.IsParallelSelfWait,
        a.LoginName,
        a.HostName,
        a.ProgramName,
        a.ClientNetAddress,
        a.DatabaseName,
        a.Status,
        a.Command,
        a.WaitType,
        a.WaitSeconds,
        a.LastWaitType,
        a.WaitResource,
        a.WaitResourceDecoded,
        a.ResourceDescription,
        a.BlockingSessionId,
        a.OpenTranCount,
        a.IsolationLevel,
        a.LockTimeout,
        a.DeadlockPriority,
        a.CpuSeconds,
        a.Reads,
        a.Writes,
        a.LogicalReads,
        a.GrantedMemoryMB,
        a.ElapsedSeconds,
        a.LastRequestStartTime,
        a.LastRequestEndTime,
        a.LoginTime,
        a.ConnectionLastRead,
        a.ConnectionLastWrite
    FROM #Activity AS a
    ORDER BY
        CASE a.Role
            WHEN 'SleepingHeadBlocker' THEN 0
            WHEN 'HeadBlocker' THEN 1
            WHEN 'BlockedBlocker' THEN 2
            WHEN 'Blocked' THEN 3
            ELSE 4
        END,
        a.WaitSeconds DESC,
        a.SessionId
    IF @IncludeLocks = 1
        SELECT
            ReportSection                 = CONVERT(varchar(40), 'LOCKS'),
            l.request_session_id          AS SessionId,
            DatabaseName                  = DB_NAME(l.resource_database_id),
            l.resource_type               AS ResourceType,
            l.request_mode                AS RequestMode,
            l.request_status              AS RequestStatus,
            l.request_owner_type          AS OwnerType,
            ObjectName                    = CASE
                                                WHEN l.resource_type = N'OBJECT' THEN N'object_id=' + CONVERT(varchar(20), l.resource_associated_entity_id)
                                                WHEN l.resource_type IN (N'KEY', N'HOBT', N'PAGE', N'RID') THEN d.Decoded
                                                ELSE NULL
                                            END,
            l.resource_associated_entity_id AS AssociatedEntityId,
            l.resource_description        AS ResourceDescription,
            ConflictingGrantedMode        = g.request_mode,
            ConflictingSessionId          = g.request_session_id,
            LockCount                     = cnt.LockCount
        FROM #Locks AS l
        INNER JOIN #Activity AS a
            ON a.SessionId = l.request_session_id
        LEFT JOIN #Decode AS d
            ON d.SessionId = l.request_session_id
        OUTER APPLY
        (
            SELECT TOP (1) g.request_mode, g.request_session_id
            FROM #Locks AS g
            WHERE l.request_status = N'WAIT'
              AND g.request_status = N'GRANT'
              AND g.resource_type = l.resource_type
              AND g.resource_database_id = l.resource_database_id
              AND ISNULL(g.resource_associated_entity_id, 0) = ISNULL(l.resource_associated_entity_id, 0)
              AND ISNULL(g.resource_description, N'') = ISNULL(l.resource_description, N'')
            ORDER BY g.request_session_id
        ) AS g
        OUTER APPLY
        (
            SELECT LockCount = COUNT(*)
            FROM #Locks AS x
            WHERE x.request_session_id = l.request_session_id
              AND x.resource_database_id = l.resource_database_id
              AND x.resource_type = l.resource_type
              AND x.request_mode = l.request_mode
              AND x.request_status = l.request_status
        ) AS cnt
        ORDER BY l.request_session_id, l.request_status DESC, l.resource_type, l.request_mode
    SELECT
        ReportSection                 = CONVERT(varchar(40), 'TRANSACTIONS'),
        st.session_id                 AS SessionId,
        at.transaction_id             AS TransactionId,
        at.name                       AS TransactionName,
        TransactionBeginTime          = at.transaction_begin_time,
        AgeSeconds                    = CAST(CASE
                                            WHEN at.transaction_begin_time IS NULL THEN NULL
                                            WHEN at.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN 2073600
                                            ELSE DATEDIFF(millisecond, CASE WHEN at.transaction_begin_time <= DATEADD(day, -24, @SnapshotTime) THEN @SnapshotTime ELSE at.transaction_begin_time END, @SnapshotTime) / 1000.0
                                        END AS decimal(12, 3)),
        TransactionType               = CASE at.transaction_type WHEN 1 THEN 'Read/write' WHEN 2 THEN 'Read-only' WHEN 3 THEN 'System' WHEN 4 THEN 'Distributed' ELSE CONVERT(varchar(12), at.transaction_type) END,
        TransactionState              = CASE at.transaction_state WHEN 0 THEN 'Not initialized' WHEN 1 THEN 'Not started' WHEN 2 THEN 'Active' WHEN 3 THEN 'Ended' WHEN 4 THEN 'Commit initiated' WHEN 5 THEN 'Prepared' WHEN 6 THEN 'Committed' WHEN 7 THEN 'Rolling back' WHEN 8 THEN 'Rolled back' ELSE CONVERT(varchar(12), at.transaction_state) END,
        DatabaseName                  = DB_NAME(dt.database_id),
        LogBytesUsed                  = dt.database_transaction_log_bytes_used,
        LogBytesReserved              = dt.database_transaction_log_bytes_reserved,
        IsUserTransaction             = st.is_user_transaction,
        OpenTranCount                 = st.open_transaction_count,
        IsImplicit                    = CASE WHEN at.name = N'implicit_transaction' THEN 1 ELSE 0 END
    FROM #SessionTran AS st
    INNER JOIN #Activity AS a
        ON a.SessionId = st.session_id
    INNER JOIN #ActiveTran AS at
        ON at.transaction_id = st.transaction_id
    LEFT JOIN #DbTran AS dt
        ON dt.transaction_id = st.transaction_id
    ORDER BY AgeSeconds DESC, st.session_id, at.transaction_id
    SELECT
        ReportSection     = CONVERT(varchar(40), 'SQL'),
        q.SessionId,
        a.Role,
        q.ObjectName,
        q.CurrentStatement,
        q.MostRecentSql,
        q.InputBuffer,
        q.PlanSource,
        q.QueryPlan
    FROM #Sql AS q
    INNER JOIN #Activity AS a
        ON a.SessionId = q.SessionId
    ORDER BY q.SessionId
END
IF @IncludeHistory = 1
BEGIN
    SELECT
        ReportSection  = CONVERT(varchar(40), 'HISTORY_DEADLOCKS'),
        DeadlockId,
        EventTimeUtc,
        HistorySource,
        VictimProcess,
        ProcessList,
        ResourceList,
        ObjectList,
        StatementList
    FROM #Deadlocks
    ORDER BY EventTimeUtc DESC, DeadlockId DESC
    SELECT
        ReportSection  = CONVERT(varchar(40), 'HISTORY_BLOCKED_PROCESS'),
        ReportId,
        EventTimeUtc,
        HistorySource,
        XeSessionName,
        BlockedSessionId,
        BlockingSessionId,
        WaitSeconds,
        LockMode,
        WaitResource,
        BlockedLogin,
        BlockingLogin,
        BlockedHost,
        BlockingHost,
        BlockedStatement,
        BlockingStatement
    FROM #BlockedReports
    ORDER BY EventTimeUtc DESC, ReportId DESC
END
SET LOCK_TIMEOUT -1
SET DEADLOCK_PRIORITY NORMAL
SET TRANSACTION ISOLATION LEVEL READ COMMITTED
RETURN 0
GO

IF OBJECT_ID('dbo.AnalyzeBlocking') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
