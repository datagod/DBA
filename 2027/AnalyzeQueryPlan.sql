/*
  AnalyzeQueryPlan.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml;
    EXEC dbo.AnalyzeQueryPlan @SessionId = 57;
    EXEC dbo.AnalyzeQueryPlan @PlanHandle = @PlanHandle;
    EXEC dbo.AnalyzeQueryPlan @Database = N'YourDatabase', @QueryId = 42;
    EXEC dbo.AnalyzeQueryPlan @PlanXml = @PlanXml, @Level = 'detailed', @TopN = 20;

  Reads one execution plan and returns prioritized findings the way a DBA
  reads showplan XML. Prefer an ACTUAL plan with runtime counters.
  @PlanXml accepts pasted showplan XML, including .sqlplan contents.
  @SessionId reads the live plan from sys.dm_exec_query_statistics_xml.
  Lightweight profiling must be available: default on SQL Server 2019+,
  otherwise trace flag 7412 or the LIGHTWEIGHT_QUERY_PROFILING database
  scoped configuration. VIEW SERVER STATE is required.
  @PlanHandle reads the last actual plan from sys.dm_exec_query_plan_stats.
  That DMV needs LAST_QUERY_PLAN_STATS ON or trace flag 2451. If the last
  actual plan is not available, the procedure falls back to the estimated
  plan from sys.dm_exec_query_plan and says so in SUMMARY.
  @Database + @QueryId reads a Query Store plan. Query Store plans are
  estimated only. Exactly one plan source is required. Actual-only checks
  are skipped for estimated plans. Optimizer cost percentages are not used
  as the primary signal. Times are reported in seconds.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.AnalyzeQueryPlan') IS NOT NULL
BEGIN
    PRINT 'Dropping: AnalyzeQueryPlan'
    DROP PROCEDURE dbo.AnalyzeQueryPlan
END
GO

PRINT 'Creating: AnalyzeQueryPlan'
GO

CREATE PROCEDURE dbo.AnalyzeQueryPlan
(
    @PlanXml     xml            = NULL,
    @SessionId   int            = NULL,
    @PlanHandle  varbinary(64)  = NULL,
    @Database    sysname        = NULL,
    @QueryId     bigint         = NULL,
    @TopN        int            = 10,
    @Level       varchar(10)    = 'summary'
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 30, 2026
-- Author:       William McEvoy
-- Description:  Analyzes one showplan XML document and returns prioritized findings: root statement
--               health, operator hotspots, cardinality misses, residual predicates, nested-loop and
--               lookup pressure, spills and other warnings, parallelism skew, and cheap-to-detect
--               scalar UDF, table variable, TOP, and eager spool notes. Accepts pasted XML, a live
--               session plan, a cached plan handle, or a Query Store plan. Requires SQL Server 2019+.
--               Does not execute the analyzed query and does not change plans or indexes.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 30, 2026
-- Author:       William McEvoy
-- Reason:       Initial release. Shreds showplan XML once into temp tables, reports ACTUAL versus
--               ESTIMATED, and skips actual-only checks when runtime counters are absent. Creates
--               and runs at compatibility level 100.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED
DECLARE
    @MajorVersion              tinyint,
    @LevelNorm                 varchar(10),
    @SourceCount               int,
    @PlanSource                varchar(30),
    @PlanType                  varchar(12),
    @PlanNote                  nvarchar(1000),
    @CatchMessage              nvarchar(400),
    @PlanText                  nvarchar(max),
    @QuotedDatabase            nvarchar(260),
    @DatabaseId                int,
    @Sql                       nvarchar(max),
    @StartedAt                 datetime2(3),
    @ElapsedSeconds            decimal(18, 3),
    @IsActual                  bit,
    @HasRuntime                bit,
    @StatementSeq              int,
    @StatementCount            int,
    @OperatorCount             int,
    @FindingCount              int,
    @StatementText             nvarchar(400),
    @StatementType             nvarchar(40),
    @StmtSubtreeCost           float,
    @StmtEstRows               float,
    @OptmLevel                 nvarchar(40),
    @EarlyAbort                nvarchar(80),
    @CeModel                   int,
    @Dop                       int,
    @NonParallelReason         nvarchar(120),
    @CompileTimeMs             int,
    @CompileCpuMs              int,
    @CompileMemoryKb           int,
    @CachedPlanSizeKb          int,
    @CpuMs                     bigint,
    @ElapsedMs                 bigint,
    @UdfCpuMs                  bigint,
    @UdfElapsedMs              bigint,
    @SerialDesiredKb           bigint,
    @RequestedKb               bigint,
    @GrantedKb                 bigint,
    @MaxUsedKb                 bigint,
    @GrantWaitMs               bigint,
    @WaitTotalMs               bigint,
    @TopWaitType               nvarchar(60),
    @TopWaitMs                 bigint,
    @MissingIndexCount         int,
    @MissingIndexText          nvarchar(1000),
    @ParamDiffCount            int,
    @RootCauseNodeId           int,
    @RootCauseStatementSeq     int,
    @ExclusiveTimes            bit,
    @DepthPass                 int,
    @QueryStoreState           nvarchar(60)
SET @StartedAt = SYSDATETIME()
SET @MajorVersion = CONVERT(tinyint, LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('AnalyzeQueryPlan requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
SET @LevelNorm = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'summary'))))
IF @LevelNorm NOT IN ('summary', 'detailed')
BEGIN
    RAISERROR('@Level must be ''summary'' or ''detailed''.', 16, 1)
    RETURN
END
IF @TopN IS NULL OR @TopN < 1
    SET @TopN = 10
IF @TopN > 500
    SET @TopN = 500
IF @Database IS NOT NULL
BEGIN
    SET @Database = LTRIM(RTRIM(@Database))
    IF @Database = N''
        SET @Database = NULL
END
SET @SourceCount = 0
IF @PlanXml IS NOT NULL
    SET @SourceCount = @SourceCount + 1
IF @SessionId IS NOT NULL
    SET @SourceCount = @SourceCount + 1
IF @PlanHandle IS NOT NULL
    SET @SourceCount = @SourceCount + 1
IF @Database IS NOT NULL OR @QueryId IS NOT NULL
    SET @SourceCount = @SourceCount + 1
IF @SourceCount = 0
BEGIN
    RAISERROR('Provide exactly one plan source: @PlanXml, @SessionId, @PlanHandle, or @Database with @QueryId.', 16, 1)
    RETURN
END
IF @SourceCount > 1
BEGIN
    RAISERROR('Provide exactly one plan source. Do not combine @PlanXml, @SessionId, @PlanHandle, and @Database/@QueryId.', 16, 1)
    RETURN
END
IF (@Database IS NOT NULL AND @QueryId IS NULL) OR (@Database IS NULL AND @QueryId IS NOT NULL)
BEGIN
    RAISERROR('Query Store lookup requires both @Database and @QueryId.', 16, 1)
    RETURN
END
SET @PlanNote = NULL
SET @PlanSource = NULL
IF @PlanXml IS NOT NULL
BEGIN
    SET @PlanSource = 'PlanXml'
END
ELSE IF @SessionId IS NOT NULL
BEGIN
    SET @PlanSource = 'SessionId'
    BEGIN TRY
        SELECT @PlanXml = s.query_plan
          FROM sys.dm_exec_query_statistics_xml(@SessionId) AS s
    END TRY
    BEGIN CATCH
        SET @CatchMessage = ERROR_MESSAGE()
        RAISERROR('Could not read sys.dm_exec_query_statistics_xml for session %d: %s. VIEW SERVER STATE is required. Lightweight profiling must be on (SQL Server 2019+ default, trace flag 7412, or LIGHTWEIGHT_QUERY_PROFILING).', 16, 1, @SessionId, @CatchMessage)
        RETURN
    END CATCH
    IF @PlanXml IS NULL
    BEGIN
        RAISERROR('No live query plan was returned for session %d. The session may be idle, or lightweight profiling is off. Enable lightweight profiling (SQL Server 2019+ default, trace flag 7412, or LIGHTWEIGHT_QUERY_PROFILING) and retry while the query is running.', 16, 1, @SessionId)
        RETURN
    END
END
ELSE IF @PlanHandle IS NOT NULL
BEGIN
    SET @PlanSource = 'PlanHandle'
    BEGIN TRY
        SELECT @PlanXml = s.query_plan
          FROM sys.dm_exec_query_plan_stats(@PlanHandle) AS s
    END TRY
    BEGIN CATCH
        SET @PlanXml = NULL
        SET @PlanNote = N'sys.dm_exec_query_plan_stats failed: ' + ERROR_MESSAGE()
    END CATCH
    IF @PlanXml IS NULL OR @PlanXml.exist('//*[local-name()="RelOp"]') = 0
    BEGIN
        BEGIN TRY
            SELECT @PlanXml = p.query_plan
              FROM sys.dm_exec_query_plan(@PlanHandle) AS p
        END TRY
        BEGIN CATCH
            SET @CatchMessage = ERROR_MESSAGE()
            RAISERROR('Could not read a plan for the supplied @PlanHandle: %s', 16, 1, @CatchMessage)
            RETURN
        END CATCH
        IF @PlanXml IS NULL
        BEGIN
            RAISERROR('No plan was found for the supplied @PlanHandle. The handle may have aged out of cache.', 16, 1)
            RETURN
        END
        SET @PlanNote = ISNULL(@PlanNote + N' ', N'') + N'Last actual plan was not available from sys.dm_exec_query_plan_stats. Enable LAST_QUERY_PLAN_STATS or trace flag 2451 for actual plans. Falling back to the estimated plan from sys.dm_exec_query_plan.'
        SET @PlanSource = 'PlanHandleEstimated'
    END
END
ELSE
BEGIN
    SET @PlanSource = 'QueryStore'
    SET @DatabaseId = DB_ID(@Database)
    SET @QuotedDatabase = QUOTENAME(@Database)
    IF @DatabaseId IS NULL
    BEGIN
        RAISERROR('Database ''%s'' does not exist on this server.', 16, 1, @Database)
        RETURN
    END
    IF ISNULL(HAS_DBACCESS(@Database), 0) <> 1
    BEGIN
        RAISERROR('The current login cannot access database ''%s''.', 16, 1, @Database)
        RETURN
    END
    SET @QueryStoreState = NULL
    SET @Sql = N'SELECT @QueryStoreState = actual_state_desc FROM ' + @QuotedDatabase + N'.sys.database_query_store_options'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@QueryStoreState nvarchar(60) OUTPUT', @QueryStoreState = @QueryStoreState OUTPUT
    END TRY
    BEGIN CATCH
        SET @CatchMessage = ERROR_MESSAGE()
        RAISERROR('Could not read Query Store options for database ''%s'': %s', 16, 1, @Database, @CatchMessage)
        RETURN
    END CATCH
    IF @QueryStoreState IS NULL OR @QueryStoreState NOT IN (N'READ_WRITE', N'READ_ONLY')
    BEGIN
        RAISERROR('Query Store is not readable on database ''%s'' (state=%s).', 16, 1, @Database, @QueryStoreState)
        RETURN
    END
    SET @Sql = N'
    SELECT TOP (1) @PlanText = p.query_plan
      FROM ' + @QuotedDatabase + N'.sys.query_store_query AS q
     INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_plan AS p
        ON p.query_id = q.query_id
     WHERE q.query_id = @QueryId
     ORDER BY p.last_execution_time DESC, p.plan_id DESC'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@QueryId bigint, @PlanText nvarchar(max) OUTPUT', @QueryId = @QueryId, @PlanText = @PlanText OUTPUT
    END TRY
    BEGIN CATCH
        SET @CatchMessage = ERROR_MESSAGE()
        RAISERROR('Could not read Query Store plan for query_id %I64d in database ''%s'': %s', 16, 1, @QueryId, @Database, @CatchMessage)
        RETURN
    END CATCH
    IF @PlanText IS NULL
    BEGIN
        RAISERROR('No Query Store plan was found for query_id %I64d in database ''%s''.', 16, 1, @QueryId, @Database)
        RETURN
    END
    BEGIN TRY
        SET @PlanXml = CONVERT(xml, @PlanText)
    END TRY
    BEGIN CATCH
        RAISERROR('The Query Store plan for query_id %I64d was not valid XML.', 16, 1, @QueryId)
        RETURN
    END CATCH
    SET @PlanNote = N'Query Store stores estimated plans only. Runtime counters, spills that appear only after execution, and actual-versus-estimate checks are not available from this source.'
END
IF @PlanXml IS NULL OR @PlanXml.exist('/*') = 0
BEGIN
    RAISERROR('The supplied plan XML is empty.', 16, 1)
    RETURN
END
IF OBJECT_ID('tempdb..#Stmt') IS NOT NULL DROP TABLE #Stmt
IF OBJECT_ID('tempdb..#RelOp') IS NOT NULL DROP TABLE #RelOp
IF OBJECT_ID('tempdb..#Child') IS NOT NULL DROP TABLE #Child
IF OBJECT_ID('tempdb..#Runtime') IS NOT NULL DROP TABLE #Runtime
IF OBJECT_ID('tempdb..#Wait') IS NOT NULL DROP TABLE #Wait
IF OBJECT_ID('tempdb..#Param') IS NOT NULL DROP TABLE #Param
IF OBJECT_ID('tempdb..#Warn') IS NOT NULL DROP TABLE #Warn
IF OBJECT_ID('tempdb..#Missing') IS NOT NULL DROP TABLE #Missing
IF OBJECT_ID('tempdb..#Findings') IS NOT NULL DROP TABLE #Findings
CREATE TABLE #Stmt
(
    StatementSeq           int            NOT NULL PRIMARY KEY,
    StatementId            int            NULL,
    StatementType          nvarchar(40)   NULL,
    StatementText          nvarchar(max)  NULL,
    StatementSubTreeCost   float          NULL,
    StatementEstRows       float          NULL,
    StatementOptmLevel     nvarchar(40)   NULL,
    EarlyAbortReason       nvarchar(80)   NULL,
    CeModelVersion         int            NULL,
    QueryHash              varchar(20)    NULL,
    QueryPlanHash          varchar(20)    NULL,
    DegreeOfParallelism    int            NULL,
    NonParallelPlanReason  nvarchar(120)  NULL,
    CompileTimeMs          int            NULL,
    CompileCpuMs           int            NULL,
    CompileMemoryKb        int            NULL,
    CachedPlanSizeKb       int            NULL,
    ExclusiveProfileTime   bit            NULL,
    SerialDesiredMemoryKb  bigint         NULL,
    RequestedMemoryKb      bigint         NULL,
    GrantedMemoryKb        bigint         NULL,
    MaxUsedMemoryKb        bigint         NULL,
    GrantWaitTimeMs        bigint         NULL,
    CpuTimeMs              bigint         NULL,
    ElapsedTimeMs          bigint         NULL,
    UdfCpuTimeMs           bigint         NULL,
    UdfElapsedTimeMs       bigint         NULL,
    StmtXml                xml            NULL
)
CREATE TABLE #RelOp
(
    StatementSeq           int            NOT NULL,
    NodeId                 int            NOT NULL,
    ParentNodeId           int            NULL,
    Depth                  int            NULL,
    ChildOrdinal           int            NULL,
    PhysicalOp             nvarchar(60)   NULL,
    LogicalOp              nvarchar(60)   NULL,
    ExecutionMode          varchar(10)    NULL,
    EstimateRows           float          NULL,
    EstimatedRowsRead      float          NULL,
    EstimateExecutions     float          NULL,
    EstimateRebinds        float          NULL,
    EstimateRewinds        float          NULL,
    EstimatedRowsAllExec   float          NULL,
    EstimatedSubtreeCost   float          NULL,
    TableCardinality       float          NULL,
    Parallel               bit            NULL,
    Lookup                 bit            NULL,
    IsInnerSide            bit            NOT NULL DEFAULT (0),
    DatabaseName           nvarchar(128)  NULL,
    SchemaName             nvarchar(128)  NULL,
    TableName              nvarchar(128)  NULL,
    IndexName              nvarchar(128)  NULL,
    PredicateText          nvarchar(1000) NULL,
    HasPredicate           bit            NOT NULL DEFAULT (0),
    HasSeekPredicate       bit            NOT NULL DEFAULT (0),
    ActualRows             bigint         NULL,
    ActualRowsRead         bigint         NULL,
    ActualExecutions       bigint         NULL,
    ActualElapsedMs        bigint         NULL,
    ActualCpuMs            bigint         NULL,
    SelfElapsedMs          bigint         NULL,
    SelfCpuMs              bigint         NULL,
    ActualLogicalReads     bigint         NULL,
    ActualPhysicalReads    bigint         NULL,
    ActualReadAheads       bigint         NULL,
    ThreadCount            int            NULL,
    MaxThreadRows          bigint         NULL,
    PRIMARY KEY (StatementSeq, NodeId)
)
CREATE TABLE #Child
(
    ChildMapId     int NOT NULL IDENTITY(1, 1) PRIMARY KEY,
    StatementSeq   int NOT NULL,
    ParentNodeId   int NOT NULL,
    ChildNodeId    int NOT NULL
)
CREATE TABLE #Runtime
(
    StatementSeq         int    NOT NULL,
    NodeId               int    NOT NULL,
    Thread               int    NOT NULL,
    ActualRows           bigint NULL,
    ActualRowsRead       bigint NULL,
    ActualExecutions     bigint NULL,
    ActualElapsedMs      bigint NULL,
    ActualCpuMs          bigint NULL,
    ActualLogicalReads   bigint NULL,
    ActualPhysicalReads  bigint NULL,
    ActualReadAheads     bigint NULL,
    ActualExecutionMode  varchar(10) NULL,
    PRIMARY KEY (StatementSeq, NodeId, Thread)
)
CREATE TABLE #Wait
(
    StatementSeq  int           NOT NULL,
    WaitType      nvarchar(60)  NOT NULL,
    WaitTimeMs    bigint        NULL,
    WaitCount     bigint        NULL
)
CREATE TABLE #Param
(
    StatementSeq     int            NOT NULL,
    ParameterName    nvarchar(128)  NOT NULL,
    DataType         nvarchar(128)  NULL,
    CompiledValue    nvarchar(400)  NULL,
    RuntimeValue     nvarchar(400)  NULL
)
CREATE TABLE #Warn
(
    StatementSeq   int            NOT NULL,
    NodeId         int            NULL,
    WarningType    nvarchar(80)   NOT NULL,
    WarningDetail  nvarchar(1000) NULL
)
CREATE TABLE #Missing
(
    StatementSeq  int            NOT NULL,
    Impact        float          NULL,
    DatabaseName  nvarchar(128)  NULL,
    SchemaName    nvarchar(128)  NULL,
    TableName     nvarchar(128)  NULL,
    EqualityCols  nvarchar(400)  NULL,
    InequalityCols nvarchar(400) NULL,
    IncludeCols   nvarchar(400)  NULL
)
CREATE TABLE #Findings
(
    FindingId       int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    SeverityRank    tinyint        NOT NULL,
    Severity        varchar(10)    NOT NULL,
    Category        varchar(30)    NOT NULL,
    StatementSeq    int            NULL,
    NodeId          int            NULL,
    PhysicalOp      nvarchar(60)   NULL,
    Finding         nvarchar(500)  NOT NULL,
    Evidence        nvarchar(1000) NULL,
    Recommendation  nvarchar(1000) NOT NULL,
    Score           decimal(18, 2) NOT NULL
)
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Stmt
(
    StatementSeq, StatementId, StatementType, StatementText, StatementSubTreeCost, StatementEstRows,
    StatementOptmLevel, EarlyAbortReason, CeModelVersion, QueryHash, QueryPlanHash, DegreeOfParallelism,
    NonParallelPlanReason, CompileTimeMs, CompileCpuMs, CompileMemoryKb, CachedPlanSizeKb, ExclusiveProfileTime,
    SerialDesiredMemoryKb, RequestedMemoryKb, GrantedMemoryKb, MaxUsedMemoryKb, GrantWaitTimeMs,
    CpuTimeMs, ElapsedTimeMs, UdfCpuTimeMs, UdfElapsedTimeMs, StmtXml
)
SELECT
    ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    s.n.value('@StatementId', 'int'),
    s.n.value('@StatementType', 'nvarchar(40)'),
    s.n.value('@StatementText', 'nvarchar(max)'),
    s.n.value('@StatementSubTreeCost', 'float'),
    s.n.value('@StatementEstRows', 'float'),
    s.n.value('@StatementOptmLevel', 'nvarchar(40)'),
    s.n.value('@StatementOptmEarlyAbortReason', 'nvarchar(80)'),
    s.n.value('@CardinalityEstimationModelVersion', 'int'),
    CONVERT(varchar(20), s.n.value('@QueryHash', 'varchar(20)')),
    CONVERT(varchar(20), s.n.value('@QueryPlanHash', 'varchar(20)')),
    s.n.value('(QueryPlan/@DegreeOfParallelism)[1]', 'int'),
    s.n.value('(QueryPlan/@NonParallelPlanReason)[1]', 'nvarchar(120)'),
    s.n.value('(QueryPlan/@CompileTime)[1]', 'int'),
    s.n.value('(QueryPlan/@CompileCPU)[1]', 'int'),
    s.n.value('(QueryPlan/@CompileMemory)[1]', 'int'),
    s.n.value('(QueryPlan/@CachedPlanSize)[1]', 'int'),
    s.n.value('(QueryPlan/@ExclusiveProfileTimeActive)[1]', 'bit'),
    s.n.value('(QueryPlan/MemoryGrantInfo/@SerialDesiredMemory)[1]', 'bigint'),
    s.n.value('(QueryPlan/MemoryGrantInfo/@RequestedMemory)[1]', 'bigint'),
    s.n.value('(QueryPlan/MemoryGrantInfo/@GrantedMemory)[1]', 'bigint'),
    s.n.value('(QueryPlan/MemoryGrantInfo/@MaxUsedMemory)[1]', 'bigint'),
    s.n.value('(QueryPlan/MemoryGrantInfo/@GrantWaitTime)[1]', 'bigint'),
    s.n.value('(QueryPlan/QueryTimeStats/@CpuTime)[1]', 'bigint'),
    s.n.value('(QueryPlan/QueryTimeStats/@ElapsedTime)[1]', 'bigint'),
    s.n.value('(QueryPlan/QueryTimeStats/@UdfCpuTime)[1]', 'bigint'),
    s.n.value('(QueryPlan/QueryTimeStats/@UdfElapsedTime)[1]', 'bigint'),
    s.n.query('.')
  FROM @PlanXml.nodes('//StmtSimple') AS s(n)
IF NOT EXISTS (SELECT 1 FROM #Stmt)
BEGIN
    ;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
    INSERT INTO #Stmt
    (
        StatementSeq, StatementId, StatementType, StatementText, StatementSubTreeCost, StatementEstRows,
        StatementOptmLevel, EarlyAbortReason, CeModelVersion, QueryHash, QueryPlanHash, DegreeOfParallelism,
        NonParallelPlanReason, CompileTimeMs, CompileCpuMs, CompileMemoryKb, CachedPlanSizeKb, ExclusiveProfileTime,
        SerialDesiredMemoryKb, RequestedMemoryKb, GrantedMemoryKb, MaxUsedMemoryKb, GrantWaitTimeMs,
        CpuTimeMs, ElapsedTimeMs, UdfCpuTimeMs, UdfElapsedTimeMs, StmtXml
    )
    SELECT
        ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
        s.n.value('@StatementId', 'int'),
        s.n.value('@StatementType', 'nvarchar(40)'),
        s.n.value('@StatementText', 'nvarchar(max)'),
        s.n.value('@StatementSubTreeCost', 'float'),
        s.n.value('@StatementEstRows', 'float'),
        s.n.value('@StatementOptmLevel', 'nvarchar(40)'),
        s.n.value('@StatementOptmEarlyAbortReason', 'nvarchar(80)'),
        s.n.value('@CardinalityEstimationModelVersion', 'int'),
        CONVERT(varchar(20), s.n.value('@QueryHash', 'varchar(20)')),
        CONVERT(varchar(20), s.n.value('@QueryPlanHash', 'varchar(20)')),
        s.n.value('(QueryPlan/@DegreeOfParallelism)[1]', 'int'),
        s.n.value('(QueryPlan/@NonParallelPlanReason)[1]', 'nvarchar(120)'),
        s.n.value('(QueryPlan/@CompileTime)[1]', 'int'),
        s.n.value('(QueryPlan/@CompileCPU)[1]', 'int'),
        s.n.value('(QueryPlan/@CompileMemory)[1]', 'int'),
        s.n.value('(QueryPlan/@CachedPlanSize)[1]', 'int'),
        s.n.value('(QueryPlan/@ExclusiveProfileTimeActive)[1]', 'bit'),
        s.n.value('(QueryPlan/MemoryGrantInfo/@SerialDesiredMemory)[1]', 'bigint'),
        s.n.value('(QueryPlan/MemoryGrantInfo/@RequestedMemory)[1]', 'bigint'),
        s.n.value('(QueryPlan/MemoryGrantInfo/@GrantedMemory)[1]', 'bigint'),
        s.n.value('(QueryPlan/MemoryGrantInfo/@MaxUsedMemory)[1]', 'bigint'),
        s.n.value('(QueryPlan/MemoryGrantInfo/@GrantWaitTime)[1]', 'bigint'),
        s.n.value('(QueryPlan/QueryTimeStats/@CpuTime)[1]', 'bigint'),
        s.n.value('(QueryPlan/QueryTimeStats/@ElapsedTime)[1]', 'bigint'),
        s.n.value('(QueryPlan/QueryTimeStats/@UdfCpuTime)[1]', 'bigint'),
        s.n.value('(QueryPlan/QueryTimeStats/@UdfElapsedTime)[1]', 'bigint'),
        s.n.query('.')
      FROM @PlanXml.nodes('//*[local-name()="StmtSimple"]') AS s(n)
END
IF NOT EXISTS (SELECT 1 FROM #Stmt)
BEGIN
    RAISERROR('The plan XML does not contain a StmtSimple showplan statement. Paste a complete ShowPlanXML document.', 16, 1)
    RETURN
END
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #RelOp
(
    StatementSeq, NodeId, PhysicalOp, LogicalOp, ExecutionMode, EstimateRows, EstimatedRowsRead,
    EstimateExecutions, EstimateRebinds, EstimateRewinds, EstimatedRowsAllExec, EstimatedSubtreeCost,
    TableCardinality, Parallel, Lookup, DatabaseName, SchemaName, TableName, IndexName, PredicateText,
    HasPredicate, HasSeekPredicate
)
SELECT
    st.StatementSeq,
    r.n.value('@NodeId', 'int'),
    r.n.value('@PhysicalOp', 'nvarchar(60)'),
    r.n.value('@LogicalOp', 'nvarchar(60)'),
    r.n.value('@EstimatedExecutionMode', 'varchar(10)'),
    r.n.value('@EstimateRows', 'float'),
    r.n.value('@EstimatedRowsRead', 'float'),
    CASE
        WHEN r.n.value('@EstimateRebinds', 'float') IS NULL AND r.n.value('@EstimateRewinds', 'float') IS NULL THEN 1
        ELSE ISNULL(r.n.value('@EstimateRebinds', 'float'), 0) + ISNULL(r.n.value('@EstimateRewinds', 'float'), 0) + 1
    END,
    r.n.value('@EstimateRebinds', 'float'),
    r.n.value('@EstimateRewinds', 'float'),
    r.n.value('@EstimateRowsAllExecutions', 'float'),
    r.n.value('@EstimatedTotalSubtreeCost', 'float'),
    r.n.value('@TableCardinality', 'float'),
    r.n.value('@Parallel', 'bit'),
    CASE WHEN r.n.value('(./*/@Lookup)[1]', 'int') = 1 OR r.n.value('@PhysicalOp', 'nvarchar(60)') IN (N'Key Lookup', N'RID Lookup') THEN 1 ELSE 0 END,
    REPLACE(REPLACE(r.n.value('(./*/Object/@Database)[1]', 'nvarchar(128)'), N'[', N''), N']', N''),
    REPLACE(REPLACE(r.n.value('(./*/Object/@Schema)[1]', 'nvarchar(128)'), N'[', N''), N']', N''),
    REPLACE(REPLACE(r.n.value('(./*/Object/@Table)[1]', 'nvarchar(128)'), N'[', N''), N']', N''),
    REPLACE(REPLACE(r.n.value('(./*/Object/@Index)[1]', 'nvarchar(128)'), N'[', N''), N']', N''),
    LEFT(r.n.value('(./*/Predicate/ScalarOperator/@ScalarString)[1]', 'nvarchar(1000)'), 1000),
    CASE WHEN r.n.exist('./*/Predicate') = 1 THEN 1 ELSE 0 END,
    CASE WHEN r.n.exist('./*/SeekPredicates') = 1 THEN 1 ELSE 0 END
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//RelOp') AS r(n)
 WHERE r.n.value('@NodeId', 'int') IS NOT NULL
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Child (StatementSeq, ParentNodeId, ChildNodeId)
SELECT
    st.StatementSeq,
    r.n.value('@NodeId', 'int'),
    c.n.value('@NodeId', 'int')
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//RelOp') AS r(n)
 CROSS APPLY r.n.nodes('./*/RelOp') AS c(n)
 WHERE r.n.value('@NodeId', 'int') IS NOT NULL
   AND c.n.value('@NodeId', 'int') IS NOT NULL
UPDATE o
   SET ParentNodeId = x.ParentNodeId,
       ChildOrdinal = x.ChildOrdinal
  FROM #RelOp AS o
 INNER JOIN
 (
     SELECT StatementSeq, ParentNodeId, ChildNodeId,
            ChildOrdinal = ROW_NUMBER() OVER (PARTITION BY StatementSeq, ParentNodeId ORDER BY ChildMapId)
       FROM #Child
 ) AS x
    ON x.StatementSeq = o.StatementSeq
   AND x.ChildNodeId = o.NodeId
UPDATE o
   SET IsInnerSide = 1
  FROM #RelOp AS o
 INNER JOIN #RelOp AS p
    ON p.StatementSeq = o.StatementSeq
   AND p.NodeId = o.ParentNodeId
 WHERE p.PhysicalOp IN (N'Nested Loops', N'Adaptive Join')
   AND o.ChildOrdinal > 1
UPDATE #RelOp SET Depth = 0 WHERE ParentNodeId IS NULL
SET @DepthPass = 0
WHILE @DepthPass < 200 AND EXISTS (SELECT 1 FROM #RelOp WHERE Depth IS NULL)
BEGIN
    UPDATE c
       SET Depth = p.Depth + 1
      FROM #RelOp AS c
     INNER JOIN #RelOp AS p
        ON p.StatementSeq = c.StatementSeq
       AND p.NodeId = c.ParentNodeId
     WHERE c.Depth IS NULL
       AND p.Depth IS NOT NULL
    SET @DepthPass = @DepthPass + 1
END
UPDATE #RelOp SET Depth = ISNULL(Depth, 0)
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Runtime
(
    StatementSeq, NodeId, Thread, ActualRows, ActualRowsRead, ActualExecutions, ActualElapsedMs, ActualCpuMs,
    ActualLogicalReads, ActualPhysicalReads, ActualReadAheads, ActualExecutionMode
)
SELECT
    st.StatementSeq,
    r.n.value('@NodeId', 'int'),
    ISNULL(t.n.value('@Thread', 'int'), 0),
    t.n.value('@ActualRows', 'bigint'),
    t.n.value('@ActualRowsRead', 'bigint'),
    t.n.value('@ActualExecutions', 'bigint'),
    t.n.value('@ActualElapsedms', 'bigint'),
    t.n.value('@ActualCPUms', 'bigint'),
    t.n.value('@ActualLogicalReads', 'bigint'),
    t.n.value('@ActualPhysicalReads', 'bigint'),
    t.n.value('@ActualReadAheads', 'bigint'),
    t.n.value('@ActualExecutionMode', 'varchar(10)')
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//RelOp') AS r(n)
 CROSS APPLY r.n.nodes('RunTimeInformation/RunTimeCountersPerThread') AS t(n)
 WHERE r.n.value('@NodeId', 'int') IS NOT NULL
UPDATE o
   SET ActualRows = a.ActualRows,
       ActualRowsRead = a.ActualRowsRead,
       ActualExecutions = a.ActualExecutions,
       ActualElapsedMs = a.ActualElapsedMs,
       ActualCpuMs = a.ActualCpuMs,
       ActualLogicalReads = a.ActualLogicalReads,
       ActualPhysicalReads = a.ActualPhysicalReads,
       ActualReadAheads = a.ActualReadAheads,
       ThreadCount = a.ThreadCount,
       MaxThreadRows = a.MaxThreadRows,
       ExecutionMode = ISNULL(a.ActualExecutionMode, o.ExecutionMode)
  FROM #RelOp AS o
 INNER JOIN
 (
     SELECT
         r.StatementSeq,
         r.NodeId,
         ActualRows = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualRows, 0) END),
         ActualRowsRead = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualRowsRead, 0) END),
         ActualExecutions = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualExecutions, 0) END),
         ActualElapsedMs = MAX(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualElapsedMs, 0) END),
         ActualCpuMs = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualCpuMs, 0) END),
         ActualLogicalReads = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualLogicalReads, 0) END),
         ActualPhysicalReads = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualPhysicalReads, 0) END),
         ActualReadAheads = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualReadAheads, 0) END),
         ThreadCount = SUM(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN 0 ELSE 1 END),
         MaxThreadRows = MAX(CASE WHEN w.HasWorker = 1 AND r.Thread = 0 THEN CONVERT(bigint, 0) ELSE ISNULL(r.ActualRows, 0) END),
         ActualExecutionMode = MAX(r.ActualExecutionMode)
       FROM #Runtime AS r
      INNER JOIN
      (
          SELECT StatementSeq, NodeId, HasWorker = CASE WHEN MAX(Thread) > 0 THEN 1 ELSE 0 END
            FROM #Runtime
           GROUP BY StatementSeq, NodeId
      ) AS w
         ON w.StatementSeq = r.StatementSeq
        AND w.NodeId = r.NodeId
      GROUP BY r.StatementSeq, r.NodeId
 ) AS a
    ON a.StatementSeq = o.StatementSeq
   AND a.NodeId = o.NodeId
UPDATE o
   SET SelfElapsedMs = CASE
                           WHEN ISNULL(st.ExclusiveProfileTime, 0) = 1 OR o.ExecutionMode = 'Batch' THEN o.ActualElapsedMs
                           ELSE CASE WHEN ISNULL(o.ActualElapsedMs, 0) - ISNULL(ch.ChildElapsedMs, 0) < 0 THEN 0 ELSE ISNULL(o.ActualElapsedMs, 0) - ISNULL(ch.ChildElapsedMs, 0) END
                       END,
       SelfCpuMs = CASE
                       WHEN ISNULL(st.ExclusiveProfileTime, 0) = 1 OR o.ExecutionMode = 'Batch' THEN o.ActualCpuMs
                       ELSE CASE WHEN ISNULL(o.ActualCpuMs, 0) - ISNULL(ch.ChildCpuMs, 0) < 0 THEN 0 ELSE ISNULL(o.ActualCpuMs, 0) - ISNULL(ch.ChildCpuMs, 0) END
                   END
  FROM #RelOp AS o
 INNER JOIN #Stmt AS st
    ON st.StatementSeq = o.StatementSeq
  LEFT JOIN
  (
      SELECT StatementSeq, ParentNodeId,
             ChildElapsedMs = SUM(ISNULL(ActualElapsedMs, 0)),
             ChildCpuMs = SUM(ISNULL(ActualCpuMs, 0))
        FROM #RelOp
       WHERE ParentNodeId IS NOT NULL
       GROUP BY StatementSeq, ParentNodeId
  ) AS ch
    ON ch.StatementSeq = o.StatementSeq
   AND ch.ParentNodeId = o.NodeId
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Wait (StatementSeq, WaitType, WaitTimeMs, WaitCount)
SELECT
    st.StatementSeq,
    w.n.value('@WaitType', 'nvarchar(60)'),
    w.n.value('@WaitTimeMs', 'bigint'),
    w.n.value('@WaitCount', 'bigint')
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//WaitStats/Wait') AS w(n)
 WHERE w.n.value('@WaitType', 'nvarchar(60)') IS NOT NULL
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Param (StatementSeq, ParameterName, DataType, CompiledValue, RuntimeValue)
SELECT
    st.StatementSeq,
    p.n.value('@Column', 'nvarchar(128)'),
    p.n.value('@ParameterDataType', 'nvarchar(128)'),
    p.n.value('@ParameterCompiledValue', 'nvarchar(400)'),
    p.n.value('@ParameterRuntimeValue', 'nvarchar(400)')
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//ParameterList/ColumnReference') AS p(n)
 WHERE p.n.value('@Column', 'nvarchar(128)') IS NOT NULL
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Warn (StatementSeq, NodeId, WarningType, WarningDetail)
SELECT
    st.StatementSeq,
    NULL,
    w.n.value('local-name(.)', 'nvarchar(80)'),
    LEFT(COALESCE(
        w.n.value('@ConvertIssue', 'nvarchar(80)') + N': ' + ISNULL(w.n.value('@Expression', 'nvarchar(800)'), N''),
        w.n.value('@GrantWarningKind', 'nvarchar(80)'),
        w.n.value('@SpillLevel', 'nvarchar(20)'),
        CONVERT(nvarchar(1000), w.n.query('.'))
    ), 1000)
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//QueryPlan/Warnings/*') AS w(n)
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Warn (StatementSeq, NodeId, WarningType, WarningDetail)
SELECT
    st.StatementSeq,
    r.n.value('@NodeId', 'int'),
    w.n.value('local-name(.)', 'nvarchar(80)'),
    LEFT(COALESCE(
        w.n.value('@ConvertIssue', 'nvarchar(80)') + N': ' + ISNULL(w.n.value('@Expression', 'nvarchar(800)'), N''),
        CASE WHEN w.n.value('@WritesToTempDb', 'bigint') IS NOT NULL THEN N'WritesToTempDb=' + CONVERT(nvarchar(20), w.n.value('@WritesToTempDb', 'bigint')) + N' ReadsFromTempDb=' + CONVERT(nvarchar(20), ISNULL(w.n.value('@ReadsFromTempDb', 'bigint'), 0)) + N' GrantedMemoryKb=' + CONVERT(nvarchar(20), ISNULL(w.n.value('@GrantedMemoryKb', 'bigint'), 0)) + N' UsedMemoryKb=' + CONVERT(nvarchar(20), ISNULL(w.n.value('@UsedMemoryKb', 'bigint'), 0)) END,
        w.n.value('@GrantWarningKind', 'nvarchar(80)'),
        w.n.value('@SpillLevel', 'nvarchar(20)'),
        CONVERT(nvarchar(1000), w.n.query('.'))
    ), 1000)
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//RelOp') AS r(n)
 CROSS APPLY r.n.nodes('Warnings/*') AS w(n)
 WHERE r.n.value('@NodeId', 'int') IS NOT NULL
   AND w.n.value('local-name(.)', 'nvarchar(80)') <> N'ColumnsWithNoStatistics'
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Warn (StatementSeq, NodeId, WarningType, WarningDetail)
SELECT
    st.StatementSeq,
    r.n.value('@NodeId', 'int'),
    N'ColumnsWithNoStatistics',
    LEFT(STUFF((
        SELECT N', ' + ISNULL(c.n.value('@Column', 'nvarchar(128)'), N'?')
          FROM r.n.nodes('Warnings/ColumnsWithNoStatistics/ColumnReference') AS c(n)
         FOR XML PATH(''), TYPE).value('.', 'nvarchar(1000)'), 1, 2, N''), 1000)
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//RelOp') AS r(n)
 WHERE r.n.exist('Warnings/ColumnsWithNoStatistics') = 1
;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
INSERT INTO #Missing (StatementSeq, Impact, DatabaseName, SchemaName, TableName, EqualityCols, InequalityCols, IncludeCols)
SELECT
    st.StatementSeq,
    g.n.value('@Impact', 'float'),
    REPLACE(REPLACE(m.n.value('@Database', 'nvarchar(128)'), N'[', N''), N']', N''),
    REPLACE(REPLACE(m.n.value('@Schema', 'nvarchar(128)'), N'[', N''), N']', N''),
    REPLACE(REPLACE(m.n.value('@Table', 'nvarchar(128)'), N'[', N''), N']', N''),
    STUFF((SELECT N', ' + c.n.value('@Name', 'nvarchar(128)') FROM m.n.nodes('ColumnGroup[@Usage="EQUALITY"]/Column') AS c(n) FOR XML PATH(''), TYPE).value('.', 'nvarchar(400)'), 1, 2, N''),
    STUFF((SELECT N', ' + c.n.value('@Name', 'nvarchar(128)') FROM m.n.nodes('ColumnGroup[@Usage="INEQUALITY"]/Column') AS c(n) FOR XML PATH(''), TYPE).value('.', 'nvarchar(400)'), 1, 2, N''),
    STUFF((SELECT N', ' + c.n.value('@Name', 'nvarchar(128)') FROM m.n.nodes('ColumnGroup[@Usage="INCLUDE"]/Column') AS c(n) FOR XML PATH(''), TYPE).value('.', 'nvarchar(400)'), 1, 2, N'')
  FROM #Stmt AS st
 CROSS APPLY st.StmtXml.nodes('.//MissingIndexGroup') AS g(n)
 CROSS APPLY g.n.nodes('MissingIndex') AS m(n)
SELECT @HasRuntime = CASE WHEN EXISTS (SELECT 1 FROM #Runtime) OR EXISTS (SELECT 1 FROM #Stmt WHERE ElapsedTimeMs IS NOT NULL OR CpuTimeMs IS NOT NULL) THEN 1 ELSE 0 END
SET @IsActual = @HasRuntime
SET @PlanType = CASE WHEN @IsActual = 1 THEN 'ACTUAL' ELSE 'ESTIMATED' END
IF @IsActual = 0 AND @PlanNote IS NULL
    SET @PlanNote = N'This is an estimated plan. Runtime counters are absent, so actual-only checks were skipped.'
IF @PlanSource = 'QueryStore' AND @IsActual = 1
    SET @PlanNote = ISNULL(@PlanNote + N' ', N'') + N'Query Store plan unexpectedly contained runtime counters.'
SELECT TOP (1)
    @StatementSeq = StatementSeq,
    @StatementText = LEFT(REPLACE(REPLACE(ISNULL(StatementText, N''), NCHAR(13), N' '), NCHAR(10), N' '), 400),
    @StatementType = StatementType,
    @StmtSubtreeCost = StatementSubTreeCost,
    @StmtEstRows = StatementEstRows,
    @OptmLevel = StatementOptmLevel,
    @EarlyAbort = EarlyAbortReason,
    @CeModel = CeModelVersion,
    @Dop = DegreeOfParallelism,
    @NonParallelReason = NonParallelPlanReason,
    @CompileTimeMs = CompileTimeMs,
    @CompileCpuMs = CompileCpuMs,
    @CompileMemoryKb = CompileMemoryKb,
    @CachedPlanSizeKb = CachedPlanSizeKb,
    @CpuMs = CpuTimeMs,
    @ElapsedMs = ElapsedTimeMs,
    @UdfCpuMs = UdfCpuTimeMs,
    @UdfElapsedMs = UdfElapsedTimeMs,
    @SerialDesiredKb = SerialDesiredMemoryKb,
    @RequestedKb = RequestedMemoryKb,
    @GrantedKb = GrantedMemoryKb,
    @MaxUsedKb = MaxUsedMemoryKb,
    @GrantWaitMs = GrantWaitTimeMs,
    @ExclusiveTimes = ExclusiveProfileTime
  FROM #Stmt
 ORDER BY ISNULL(ElapsedTimeMs, 0) DESC, ISNULL(StatementSubTreeCost, 0) DESC, StatementSeq
SELECT @StatementCount = COUNT(*) FROM #Stmt
SELECT @OperatorCount = COUNT(*) FROM #RelOp
SELECT @WaitTotalMs = SUM(ISNULL(WaitTimeMs, 0)) FROM #Wait WHERE StatementSeq = @StatementSeq
SELECT TOP (1) @TopWaitType = WaitType, @TopWaitMs = WaitTimeMs
  FROM #Wait
 WHERE StatementSeq = @StatementSeq
 ORDER BY ISNULL(WaitTimeMs, 0) DESC, WaitType
SELECT @MissingIndexCount = COUNT(*) FROM #Missing
SELECT TOP (1) @MissingIndexText = N'Impact=' + CONVERT(nvarchar(20), CONVERT(decimal(9, 2), ISNULL(Impact, 0))) + N' ' + ISNULL(QUOTENAME(SchemaName), N'') + N'.' + ISNULL(QUOTENAME(TableName), N'') + N' EQ(' + ISNULL(EqualityCols, N'') + N') IQ(' + ISNULL(InequalityCols, N'') + N') INCLUDE(' + ISNULL(IncludeCols, N'') + N')'
  FROM #Missing
 ORDER BY ISNULL(Impact, 0) DESC
SELECT @ParamDiffCount = COUNT(*)
  FROM #Param
 WHERE RuntimeValue IS NOT NULL
   AND CompiledValue IS NOT NULL
   AND RuntimeValue <> CompiledValue
IF @IsActual = 1
BEGIN
    SELECT TOP (1)
        @RootCauseStatementSeq = o.StatementSeq,
        @RootCauseNodeId = o.NodeId
      FROM #RelOp AS o
     WHERE o.ActualRows IS NOT NULL
       AND ISNULL(o.ActualExecutions, 1) > 0
       AND (
                ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) >= 100
             OR o.ActualRows >= 100
             OR ISNULL(o.ActualRowsRead, 0) >= 100
           )
       AND (
                (ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) > 0 AND o.ActualRows >= 10.0 * ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)))
             OR (o.ActualRows > 0 AND ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) >= 10.0 * o.ActualRows)
             OR (ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) = 0 AND o.ActualRows >= 100)
           )
     ORDER BY o.Depth DESC, o.NodeId DESC, o.StatementSeq
END
IF @IsActual = 1 AND @ElapsedMs IS NOT NULL AND @CpuMs IS NOT NULL AND @ElapsedMs > 0
BEGIN
    IF @CpuMs * 1.0 / @ElapsedMs >= 0.70
        INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
        VALUES (3, 'Medium', 'ROOT', @StatementSeq,
                N'Statement looks CPU-bound: CPU time is close to elapsed time.',
                N'CpuSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @CpuMs / 1000.0)) + N' ElapsedSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @ElapsedMs / 1000.0)),
                N'Look at the operators with the highest self CPU and reads. Parallelism, scalar work, and residual predicates are the usual CPU drivers.',
                400 + (@CpuMs / 1000.0))
    ELSE IF @ElapsedMs >= 1000 AND @CpuMs * 1.0 / @ElapsedMs <= 0.40
        INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
        VALUES (2, 'High', 'ROOT', @StatementSeq,
                N'Statement looks wait-bound: elapsed time is much larger than CPU time.',
                N'CpuSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @CpuMs / 1000.0)) + N' ElapsedSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @ElapsedMs / 1000.0)) + N' TopWait=' + ISNULL(@TopWaitType, N'n/a'),
                N'Inspect WAITS and blocking, I/O, memory grant, or parallelism waits before rewriting the query. The top wait is the first place to look.',
                1200 + ((@ElapsedMs - @CpuMs) / 1000.0))
END
IF @IsActual = 1 AND ISNULL(@UdfElapsedMs, 0) > 0
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (2, 'High', 'UDF', @StatementSeq,
            N'Scalar UDF time is present in QueryTimeStats.',
            N'UdfCpuSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), ISNULL(@UdfCpuMs, 0) / 1000.0)) + N' UdfElapsedSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @UdfElapsedMs / 1000.0)),
            N'Replace scalar UDFs with inline table-valued functions or set-based expressions. Scalar UDFs often serialize the plan and hide their cost inside CPU time.',
            1500 + (@UdfElapsedMs / 1000.0))
IF @IsActual = 1 AND @TopWaitType IS NOT NULL AND ISNULL(@TopWaitMs, 0) >= 100
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (CASE WHEN @TopWaitMs >= 1000 THEN 2 ELSE 3 END, CASE WHEN @TopWaitMs >= 1000 THEN 'High' ELSE 'Medium' END, 'WAIT', @StatementSeq,
            N'Top wait in the plan is ' + @TopWaitType + N'.',
            N'WaitSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @TopWaitMs / 1000.0)) + N' TotalWaitSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), ISNULL(@WaitTotalMs, 0) / 1000.0)),
            N'Map the wait to a cause: PAGEIOLATCH/WRITELOG for I/O, RESOURCE_SEMAPHORE for memory grants, CXPACKET/CXCONSUMER for parallelism, LCK_* for blocking, SOS_SCHEDULER_YIELD for CPU pressure.',
            900 + (@TopWaitMs / 1000.0))
IF @IsActual = 1 AND ISNULL(@GrantedKb, 0) > 0 AND ISNULL(@MaxUsedKb, 0) > 0 AND @GrantedKb >= 10 * @MaxUsedKb AND @GrantedKb >= 10240
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (2, 'High', 'MEMORY', @StatementSeq,
            N'Memory grant is excessive relative to max used memory.',
            N'RequestedKB=' + CONVERT(nvarchar(20), ISNULL(@RequestedKb, 0)) + N' GrantedKB=' + CONVERT(nvarchar(20), @GrantedKb) + N' MaxUsedKB=' + CONVERT(nvarchar(20), @MaxUsedKb) + N' SerialDesiredKB=' + CONVERT(nvarchar(20), ISNULL(@SerialDesiredKb, 0)),
            N'A grant about 10x larger than used wastes workspace and can delay other queries. Check cardinality overestimates on sorts and hashes, then update statistics or fix the estimate root cause.',
            1400 + (@GrantedKb / 1024.0))
IF ISNULL(@GrantWaitMs, 0) > 0 OR EXISTS (SELECT 1 FROM #Wait WHERE WaitType = N'RESOURCE_SEMAPHORE')
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (2, 'High', 'MEMORY', @StatementSeq,
            N'The query waited for a memory grant.',
            N'GrantWaitSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), ISNULL(@GrantWaitMs, 0) / 1000.0)) + N' RequestedKB=' + CONVERT(nvarchar(20), ISNULL(@RequestedKb, 0)) + N' GrantedKB=' + CONVERT(nvarchar(20), ISNULL(@GrantedKb, 0)),
            N'Reduce the grant by fixing overestimates, adding a useful index so the plan sorts or hashes less data, or lowering concurrent grant pressure. RESOURCE_SEMAPHORE waits belong with this finding.',
            1600 + (ISNULL(@GrantWaitMs, 0) / 1000.0))
IF EXISTS (SELECT 1 FROM #Warn WHERE WarningType = N'MemoryGrantWarning')
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
    SELECT TOP (1) 1, 'Critical', 'MEMORY', w.StatementSeq, w.NodeId, o.PhysicalOp,
           N'Memory grant warning: the grant was too small or used inefficiently.',
           ISNULL(w.WarningDetail, N'MemoryGrantWarning'),
           N'Increase the grant only after checking for spills and estimate errors. A too-small grant plus a spill is usually a cardinality or missing-index problem.',
           2000
      FROM #Warn AS w
      LEFT JOIN #RelOp AS o
        ON o.StatementSeq = w.StatementSeq
       AND o.NodeId = w.NodeId
     WHERE w.WarningType = N'MemoryGrantWarning'
IF @ParamDiffCount > 0
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (2, 'High', 'PARAMETER', @StatementSeq,
            N'Compiled parameter values differ from runtime values. Parameter sniffing is possible.',
            N'DifferingParameters=' + CONVERT(nvarchar(20), @ParamDiffCount),
            N'Compare PARAMETERS compiled versus runtime values. If the plan is sensitive, inspect the sniffed predicate, update statistics, and consider OPTIMIZE FOR, recompile, or a targeted plan only after measuring.',
            1300 + @ParamDiffCount)
IF @EarlyAbort IS NOT NULL
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (CASE WHEN @EarlyAbort IN (N'TimeOut', N'MemoryLimitExceeded') THEN 2 ELSE 4 END,
            CASE WHEN @EarlyAbort IN (N'TimeOut', N'MemoryLimitExceeded') THEN 'High' ELSE 'Low' END,
            'COMPILE', @StatementSeq,
            N'Optimizer early abort: ' + @EarlyAbort + N'.',
            N'StatementOptmEarlyAbortReason=' + @EarlyAbort + N' OptmLevel=' + ISNULL(@OptmLevel, N''),
            N'TimeOut or MemoryLimitExceeded means the optimizer stopped before a thorough search. Simplify the query, reduce joins, or update statistics. GoodEnoughPlanFound is common and usually informational.',
            CASE WHEN @EarlyAbort IN (N'TimeOut', N'MemoryLimitExceeded') THEN 1100 ELSE 100 END)
IF @NonParallelReason IS NOT NULL
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (4, 'Low', 'PARALLEL', @StatementSeq,
            N'Plan is non-parallel: ' + @NonParallelReason + N'.',
            N'NonParallelPlanReason=' + @NonParallelReason + N' DOP=' + CONVERT(nvarchar(10), ISNULL(@Dop, 0)),
            N'Confirm whether serial execution is expected. MAXDOP 1, scalar UDFs, and some inserts force a serial plan.',
            80)
IF @CeModel IS NOT NULL
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (4, 'Low', 'COMPILE', @StatementSeq,
            N'Cardinality estimation model version is ' + CONVERT(nvarchar(10), @CeModel) + N'.',
            N'CardinalityEstimationModelVersion=' + CONVERT(nvarchar(10), @CeModel) + N' CompileTimeSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), ISNULL(@CompileTimeMs, 0) / 1000.0)) + N' CompileMemoryKB=' + CONVERT(nvarchar(20), ISNULL(@CompileMemoryKb, 0)),
            N'Model 70 is legacy CE. If estimates are poor on a compatibility level 120+ database, confirm the database is not pinned to legacy CE.',
            50)
IF ISNULL(@CompileTimeMs, 0) >= 1000
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (3, 'Medium', 'COMPILE', @StatementSeq,
            N'Compile time is high.',
            N'CompileTimeSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), @CompileTimeMs / 1000.0)) + N' CompileCPUSeconds=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 3), ISNULL(@CompileCpuMs, 0) / 1000.0)) + N' CompileMemoryKB=' + CONVERT(nvarchar(20), ISNULL(@CompileMemoryKb, 0)) + N' CachedPlanSizeKB=' + CONVERT(nvarchar(20), ISNULL(@CachedPlanSizeKb, 0)),
            N'Long compiles often follow large queries, missing statistics, or plan-affecting conversions. Parameterize and simplify before adding hints.',
            500 + (@CompileTimeMs / 1000.0))
IF @MissingIndexCount > 0
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (3, 'Medium', 'INDEX', @StatementSeq,
            N'The optimizer suggested one or more missing indexes.',
            LEFT(ISNULL(@MissingIndexText, N'') + N' Count=' + CONVERT(nvarchar(10), @MissingIndexCount), 1000),
            N'Treat missing-index hints as clues, not instructions. Check existing indexes, write cost, and whether the suggested key matches the residual predicate or join.',
            600 + @MissingIndexCount)
IF @IsActual = 1
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
    SELECT
        CASE WHEN o.NodeId = @RootCauseNodeId AND o.StatementSeq = @RootCauseStatementSeq THEN 1 ELSE 2 END,
        CASE WHEN o.NodeId = @RootCauseNodeId AND o.StatementSeq = @RootCauseStatementSeq THEN 'Critical' ELSE 'High' END,
        'CARDINALITY',
        o.StatementSeq,
        o.NodeId,
        o.PhysicalOp,
        CASE WHEN o.NodeId = @RootCauseNodeId AND o.StatementSeq = @RootCauseStatementSeq
             THEN N'Likely root-cause cardinality miss: deepest / leaf-most operator with a 10x estimate error.'
             ELSE N'Estimated rows and actual rows differ by 10x or more.'
        END,
        N'EstRowsAllExec=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 2), ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1))))
            + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0))
            + N' EstimateExecutions=' + CONVERT(nvarchar(20), CONVERT(decimal(18, 2), ISNULL(o.EstimateExecutions, 1)))
            + N' ActualExecutions=' + CONVERT(nvarchar(20), ISNULL(o.ActualExecutions, 0))
            + N' Object=' + ISNULL(QUOTENAME(o.SchemaName) + N'.' + QUOTENAME(o.TableName), N''),
        N'Fix the first large miss, not every downstream echo. Update statistics, remove implicit conversions, replace table variables with temp tables, and check multi-column correlation. Inner-side loop estimates use EstimateRows times executions.',
        1800 + ABS(ISNULL(o.ActualRows, 0) - ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)))
      FROM #RelOp AS o
     WHERE o.ActualRows IS NOT NULL
       AND ISNULL(o.ActualExecutions, 1) > 0
       AND (
                ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) >= 100
             OR o.ActualRows >= 100
             OR ISNULL(o.ActualRowsRead, 0) >= 100
           )
       AND (
                (ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) > 0 AND o.ActualRows >= 10.0 * ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)))
             OR (o.ActualRows > 0 AND ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) >= 10.0 * o.ActualRows)
             OR (ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) = 0 AND o.ActualRows >= 100)
           )
IF @IsActual = 1
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
    SELECT
        2, 'High', 'PREDICATE', o.StatementSeq, o.NodeId, o.PhysicalOp,
        N'Residual predicate discarded most of the rows this operator read.',
        N'ActualRowsRead=' + CONVERT(nvarchar(20), ISNULL(o.ActualRowsRead, 0)) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)) + N' Predicate=' + ISNULL(o.PredicateText, N'') + N' Object=' + ISNULL(QUOTENAME(o.SchemaName) + N'.' + QUOTENAME(o.TableName), N'') + N'.' + ISNULL(QUOTENAME(o.IndexName), N''),
        N'A seek or scan with a residual predicate is doing leftover filtering. Put the selective column in the index key, or rewrite the predicate so it can seek. Implicit conversions often cause this pattern.',
        1250 + ISNULL(o.ActualRowsRead, 0) / 100.0
      FROM #RelOp AS o
     WHERE o.HasPredicate = 1
       AND (o.PhysicalOp LIKE N'%Scan%' OR o.PhysicalOp LIKE N'%Seek%' OR o.Lookup = 1)
       AND ISNULL(o.ActualRowsRead, 0) >= 100
       AND ISNULL(o.ActualRowsRead, 0) >= 10.0 * CASE WHEN ISNULL(o.ActualRows, 0) < 1 THEN 1 ELSE o.ActualRows END
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    3, 'Medium', 'SCAN', o.StatementSeq, o.NodeId, o.PhysicalOp,
    N'Scan on a large table or result.',
    N'EstimateRows=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 2), ISNULL(o.EstimateRows, 0))) + N' ActualRowsRead=' + CONVERT(nvarchar(20), ISNULL(o.ActualRowsRead, 0)) + N' TableCardinality=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 0), ISNULL(o.TableCardinality, 0))) + N' LogicalReads=' + CONVERT(nvarchar(20), ISNULL(o.ActualLogicalReads, 0)) + N' Object=' + ISNULL(QUOTENAME(o.SchemaName) + N'.' + QUOTENAME(o.TableName), N''),
    N'If the query needs a small slice, add or fix an index that matches the predicate. A scan of a large table is expected for unselective filters; confirm the predicate is SARGable.',
    550 + ISNULL(o.TableCardinality, ISNULL(o.EstimateRows, 0)) / 1000.0
  FROM #RelOp AS o
 WHERE o.PhysicalOp LIKE N'%Scan%'
   AND (
            ISNULL(o.TableCardinality, 0) >= 10000
         OR ISNULL(o.ActualRowsRead, 0) >= 10000
         OR ISNULL(o.EstimateRows, 0) >= 10000
       )
IF @IsActual = 1
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
    SELECT
        CASE WHEN ISNULL(o.ActualExecutions, 0) >= 10000 THEN 1 ELSE 2 END,
        CASE WHEN ISNULL(o.ActualExecutions, 0) >= 10000 THEN 'Critical' ELSE 'High' END,
        CASE WHEN o.Lookup = 1 OR o.PhysicalOp IN (N'Key Lookup', N'RID Lookup') THEN 'LOOKUP' ELSE 'LOOP' END,
        o.StatementSeq, o.NodeId, o.PhysicalOp,
        CASE WHEN o.Lookup = 1 OR o.PhysicalOp IN (N'Key Lookup', N'RID Lookup')
             THEN N'Key or RID lookup executed many times.'
             ELSE N'Nested Loops inner side executed many times.'
        END,
        N'ActualExecutions=' + CONVERT(nvarchar(20), ISNULL(o.ActualExecutions, 0)) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)) + N' EstimateExecutions=' + CONVERT(nvarchar(20), CONVERT(decimal(18, 2), ISNULL(o.EstimateExecutions, 1))) + N' Object=' + ISNULL(QUOTENAME(o.SchemaName) + N'.' + QUOTENAME(o.TableName), N''),
        N'High inner-side executions amplify every extra read. Cover the lookup columns, reduce the outer row count, or consider a hash/merge join if the outer input is large.',
        1450 + ISNULL(o.ActualExecutions, 0)
      FROM #RelOp AS o
     WHERE ISNULL(o.ActualExecutions, 0) >= 100
       AND (
                o.Lookup = 1
             OR o.PhysicalOp IN (N'Key Lookup', N'RID Lookup')
             OR o.IsInnerSide = 1
           )
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    1, 'Critical', 'SPILL', w.StatementSeq, w.NodeId, o.PhysicalOp,
    N'Operator spilled to tempdb.',
    w.WarningType + N' ' + ISNULL(w.WarningDetail, N''),
    N'Spills mean the memory grant was too small or the operator processed more rows than estimated. Fix the cardinality miss, add a supporting index, or raise the grant after the estimate is honest.',
    2200
  FROM #Warn AS w
  LEFT JOIN #RelOp AS o
    ON o.StatementSeq = w.StatementSeq
   AND o.NodeId = w.NodeId
 WHERE w.WarningType IN (N'SpillToTempDb', N'SortSpillDetails', N'HashSpillDetails', N'ExchangeSpillDetails')
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    CASE WHEN w.WarningDetail LIKE N'Seek Plan%' THEN 1 ELSE 2 END,
    CASE WHEN w.WarningDetail LIKE N'Seek Plan%' THEN 'Critical' ELSE 'High' END,
    'CONVERT', w.StatementSeq, w.NodeId, o.PhysicalOp,
    N'Plan-affecting conversion, usually CONVERT_IMPLICIT, changed the seek or the estimate.',
    ISNULL(w.WarningDetail, N'PlanAffectingConvert'),
    N'Match the predicate data type to the column type. An implicit conversion on the column side blocks seeks and poisons cardinality estimates.',
    1900
  FROM #Warn AS w
  LEFT JOIN #RelOp AS o
    ON o.StatementSeq = w.StatementSeq
   AND o.NodeId = w.NodeId
 WHERE w.WarningType = N'PlanAffectingConvert'
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    1, 'Critical', 'JOIN', w.StatementSeq, w.NodeId, o.PhysicalOp,
    N'Join has no join predicate. This is a Cartesian product.',
    ISNULL(o.PhysicalOp, N'Join') + N' NoJoinPredicate',
    N'Add the missing join predicate. A no-join-predicate warning is almost always a bug or an accidental cross join.',
    2500
  FROM #Warn AS w
  LEFT JOIN #RelOp AS o
    ON o.StatementSeq = w.StatementSeq
   AND o.NodeId = w.NodeId
 WHERE w.WarningType = N'NoJoinPredicate'
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    2, 'High', 'STATS', w.StatementSeq, w.NodeId, o.PhysicalOp,
    N'Columns with no statistics were used by the optimizer.',
    ISNULL(w.WarningDetail, N'ColumnsWithNoStatistics'),
    N'Create or update statistics on the listed columns. Missing statistics force guessed cardinality.',
    1350
  FROM #Warn AS w
  LEFT JOIN #RelOp AS o
    ON o.StatementSeq = w.StatementSeq
   AND o.NodeId = w.NodeId
 WHERE w.WarningType = N'ColumnsWithNoStatistics'
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    3, 'Medium', 'INDEX', w.StatementSeq, w.NodeId, o.PhysicalOp,
    N'Unmatched indexes warning.',
    ISNULL(w.WarningDetail, N'UnmatchedIndexes'),
    N'Review filtered indexes and indexed views. An unmatched index warning means a useful index could not be used for this statement.',
    500
  FROM #Warn AS w
  LEFT JOIN #RelOp AS o
    ON o.StatementSeq = w.StatementSeq
   AND o.NodeId = w.NodeId
 WHERE w.WarningType = N'UnmatchedIndexes'
IF @IsActual = 1
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
    SELECT
        2, 'High', 'PARALLEL', o.StatementSeq, o.NodeId, o.PhysicalOp,
        N'Parallel operator work is skewed onto one thread.',
        N'ThreadCount=' + CONVERT(nvarchar(10), ISNULL(o.ThreadCount, 0)) + N' MaxThreadRows=' + CONVERT(nvarchar(20), ISNULL(o.MaxThreadRows, 0)) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)),
        N'Skew often follows a bad estimate, a unique-ish partition key, or a serial zone in a parallel plan. Check the partitioning column and the upstream estimate.',
        1150 + ISNULL(o.MaxThreadRows, 0)
      FROM #RelOp AS o
     WHERE ISNULL(o.ThreadCount, 0) > 1
       AND ISNULL(o.ActualRows, 0) >= 1000
       AND ISNULL(o.MaxThreadRows, 0) >= 0.70 * o.ActualRows
IF @PlanXml.exist('//*[local-name()="UserDefinedFunction"]') = 1
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (2, 'High', 'UDF', @StatementSeq,
            N'The plan contains a user-defined function operator.',
            N'UserDefinedFunction element present',
            N'Inspect scalar and table-valued functions in the statement. Scalar UDFs in particular can dominate elapsed time even when the rest of the plan looks cheap.',
            1000)
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    3, 'Medium', 'TABLEVAR', o.StatementSeq, o.NodeId, o.PhysicalOp,
    N'Table variable access. Cardinality is often estimated as 1 row unless deferred compilation or a recompile hint is used.',
    N'Object=' + ISNULL(o.TableName, N'') + N' EstimateRows=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 2), ISNULL(o.EstimateRows, 0))) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)),
    N'If the table variable holds many rows, use a temp table with statistics, or OPTION (RECOMPILE) so the actual row count is visible.',
    700
  FROM #RelOp AS o
 WHERE o.TableName LIKE N'@%'
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    4, 'Low', 'TOP', o.StatementSeq, o.NodeId, o.PhysicalOp,
    N'TOP operator. Row goals can make upstream estimates look accurate while the rest of the table is ignored.',
    N'EstimateRows=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 2), ISNULL(o.EstimateRows, 0))) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)),
    N'If the query later removes the TOP or the row goal is wrong, re-check cardinality. TOP is not itself a problem.',
    60
  FROM #RelOp AS o
 WHERE o.PhysicalOp = N'Top'
INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, NodeId, PhysicalOp, Finding, Evidence, Recommendation, Score)
SELECT
    3, 'Medium', 'SPOOL', o.StatementSeq, o.NodeId, o.PhysicalOp,
    N'Eager spool. The spool consumes its input immediately and can hide a large intermediate result.',
    N'EstimateRows=' + CONVERT(nvarchar(30), CONVERT(decimal(18, 2), ISNULL(o.EstimateRows, 0))) + N' ActualRows=' + CONVERT(nvarchar(20), ISNULL(o.ActualRows, 0)) + N' LogicalReads=' + CONVERT(nvarchar(20), ISNULL(o.ActualLogicalReads, 0)),
    N'Find why the optimizer needed an eager spool, often Halloween protection or a missing index on a modification. Check tempdb use if the spool is large.',
    450
  FROM #RelOp AS o
 WHERE o.PhysicalOp LIKE N'%Eager%Spool%'
    OR o.LogicalOp LIKE N'%Eager%Spool%'
IF @IsActual = 0
    INSERT INTO #Findings (SeverityRank, Severity, Category, StatementSeq, Finding, Evidence, Recommendation, Score)
    VALUES (3, 'Medium', 'PLANTYPE', @StatementSeq,
            N'This is an estimated plan. Runtime findings were skipped.',
            N'PlanType=ESTIMATED Source=' + @PlanSource,
            N'Capture an actual plan with SET STATISTICS XML ON, last-query-plan stats, or a live session plan before treating estimates as proven.',
            300)
SELECT @FindingCount = COUNT(*) FROM #Findings
SET @ElapsedSeconds = CAST(DATEDIFF(millisecond, @StartedAt, SYSDATETIME()) / 1000.0 AS decimal(18, 3))
SELECT
    ReportSection            = CONVERT(varchar(40), 'SUMMARY'),
    PlanType                 = @PlanType,
    PlanSource               = @PlanSource,
    StatementCount           = @StatementCount,
    OperatorCount            = @OperatorCount,
    FindingCount             = @FindingCount,
    StatementType            = @StatementType,
    StatementText            = @StatementText,
    StatementSubTreeCost     = @StmtSubtreeCost,
    StatementEstRows         = @StmtEstRows,
    CpuSeconds               = CAST(ISNULL(@CpuMs, 0) / 1000.0 AS decimal(18, 3)),
    ElapsedSeconds           = CAST(ISNULL(@ElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
    UdfCpuSeconds            = CAST(ISNULL(@UdfCpuMs, 0) / 1000.0 AS decimal(18, 3)),
    UdfElapsedSeconds        = CAST(ISNULL(@UdfElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
    CompileTimeSeconds       = CAST(ISNULL(@CompileTimeMs, 0) / 1000.0 AS decimal(18, 3)),
    CompileCpuSeconds        = CAST(ISNULL(@CompileCpuMs, 0) / 1000.0 AS decimal(18, 3)),
    CompileMemoryKB          = @CompileMemoryKb,
    DegreeOfParallelism      = @Dop,
    NonParallelPlanReason    = @NonParallelReason,
    EarlyAbortReason         = @EarlyAbort,
    CardinalityModel         = @CeModel,
    RequestedMemoryKB        = @RequestedKb,
    GrantedMemoryKB          = @GrantedKb,
    MaxUsedMemoryKB          = @MaxUsedKb,
    GrantWaitSeconds         = CAST(ISNULL(@GrantWaitMs, 0) / 1000.0 AS decimal(18, 3)),
    TopWaitType              = @TopWaitType,
    TopWaitSeconds           = CAST(ISNULL(@TopWaitMs, 0) / 1000.0 AS decimal(18, 3)),
    ParameterSniffCount      = @ParamDiffCount,
    MissingIndexCount        = @MissingIndexCount,
    RootCauseNodeId          = @RootCauseNodeId,
    Level                    = @LevelNorm,
    TopN                     = @TopN,
    ProcedureSeconds         = @ElapsedSeconds,
    Notes                    = @PlanNote
SELECT
    ReportSection   = CONVERT(varchar(40), 'FINDINGS'),
    RankOrder       = ROW_NUMBER() OVER (ORDER BY f.SeverityRank, f.Score DESC, f.FindingId),
    f.Severity,
    f.Category,
    f.StatementSeq,
    f.NodeId,
    f.PhysicalOp,
    f.Finding,
    Evidence        = f.Evidence,
    f.Recommendation
  FROM #Findings AS f
 ORDER BY f.SeverityRank, f.Score DESC, f.FindingId
IF @LevelNorm = 'detailed'
    SELECT
        ReportSection          = CONVERT(varchar(40), 'OPERATORS'),
        o.StatementSeq,
        o.NodeId,
        o.ParentNodeId,
        o.Depth,
        o.PhysicalOp,
        o.LogicalOp,
        o.ExecutionMode,
        o.IsInnerSide,
        o.Lookup,
        o.SchemaName,
        o.TableName,
        o.IndexName,
        EstimateRows           = CAST(o.EstimateRows AS decimal(18, 2)),
        EstimateExecutions     = CAST(o.EstimateExecutions AS decimal(18, 2)),
        EstimatedRowsAllExec   = CAST(ISNULL(o.EstimatedRowsAllExec, o.EstimateRows * ISNULL(NULLIF(o.EstimateExecutions, 0), 1)) AS decimal(18, 2)),
        o.ActualRows,
        o.ActualRowsRead,
        o.ActualExecutions,
        ActualElapsedSeconds   = CAST(ISNULL(o.ActualElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
        ActualCpuSeconds       = CAST(ISNULL(o.ActualCpuMs, 0) / 1000.0 AS decimal(18, 3)),
        SelfElapsedSeconds     = CAST(ISNULL(o.SelfElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
        SelfCpuSeconds         = CAST(ISNULL(o.SelfCpuMs, 0) / 1000.0 AS decimal(18, 3)),
        o.ActualLogicalReads,
        o.ActualPhysicalReads,
        o.ActualReadAheads,
        o.ThreadCount,
        EstimatedSubtreeCost   = CAST(o.EstimatedSubtreeCost AS decimal(18, 4)),
        o.PredicateText
      FROM #RelOp AS o
     ORDER BY o.StatementSeq, o.NodeId
ELSE
    SELECT TOP (@TopN)
        ReportSection          = CONVERT(varchar(40), 'OPERATORS'),
        RankOrder              = ROW_NUMBER() OVER (ORDER BY ISNULL(o.SelfElapsedMs, 0) DESC, ISNULL(o.ActualLogicalReads, 0) DESC, ISNULL(o.EstimatedSubtreeCost, 0) DESC, o.NodeId),
        o.StatementSeq,
        o.NodeId,
        o.PhysicalOp,
        o.LogicalOp,
        o.ExecutionMode,
        o.SchemaName,
        o.TableName,
        o.IndexName,
        EstimateRows           = CAST(o.EstimateRows AS decimal(18, 2)),
        o.ActualRows,
        o.ActualRowsRead,
        o.ActualExecutions,
        ActualElapsedSeconds   = CAST(ISNULL(o.ActualElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
        SelfElapsedSeconds     = CAST(ISNULL(o.SelfElapsedMs, 0) / 1000.0 AS decimal(18, 3)),
        SelfCpuSeconds         = CAST(ISNULL(o.SelfCpuMs, 0) / 1000.0 AS decimal(18, 3)),
        o.ActualLogicalReads,
        o.ActualPhysicalReads,
        o.ActualReadAheads,
        EstimatedSubtreeCost   = CAST(o.EstimatedSubtreeCost AS decimal(18, 4))
      FROM #RelOp AS o
     ORDER BY ISNULL(o.SelfElapsedMs, 0) DESC, ISNULL(o.ActualLogicalReads, 0) DESC, ISNULL(o.EstimatedSubtreeCost, 0) DESC, o.NodeId
IF EXISTS (SELECT 1 FROM #Wait)
    SELECT
        ReportSection  = CONVERT(varchar(40), 'WAITS'),
        StatementSeq,
        WaitType,
        WaitSeconds    = CAST(ISNULL(WaitTimeMs, 0) / 1000.0 AS decimal(18, 3)),
        WaitCount
      FROM #Wait
     ORDER BY ISNULL(WaitTimeMs, 0) DESC, WaitType
IF EXISTS (SELECT 1 FROM #Param)
    SELECT
        ReportSection  = CONVERT(varchar(40), 'PARAMETERS'),
        StatementSeq,
        ParameterName,
        DataType,
        CompiledValue,
        RuntimeValue,
        ValuesDiffer   = CASE WHEN RuntimeValue IS NOT NULL AND CompiledValue IS NOT NULL AND RuntimeValue <> CompiledValue THEN 1 ELSE 0 END
      FROM #Param
     ORDER BY StatementSeq, ParameterName
SET TRANSACTION ISOLATION LEVEL READ COMMITTED
RETURN 0
GO

IF OBJECT_ID('dbo.AnalyzeQueryPlan') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
