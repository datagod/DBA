/*
  AnalyzeStatistics.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase';
    EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @SchemaName = N'dbo', @TableName = N'Orders', @Level = 'detailed';
    EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @ProcedureName = N'dbo.SlowReport', @Days = 7;
    EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @QuerySource = 'plancache';
    EXEC dbo.AnalyzeStatistics @Database = N'YourDatabase', @QueryId = 42, @Level = 'detailed';

  Read-only diagnostic for optimizer statistics on a busy database. Points at
  statistics most likely to make a report flip from minutes to hours after a
  batch stats update: stale or fast-changing stats, auto-update threshold
  pressure, low sample rates, NORECOMPUTE, confirmed ascending keys beyond the
  last histogram step, histogram skew, and expensive or flipping queries.
  @QuerySource = 'auto' uses Query Store when it is readable and otherwise
  falls back to the plan cache. The plan cache only covers plans currently
  cached. Recommends a ready-to-run UPDATE STATISTICS statement where
  appropriate. Does not execute any changes and does not scan table data
  except optional single-row index seeks for ascending-key confirmation.
  Duration values are reported in seconds.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.AnalyzeStatistics') IS NOT NULL
BEGIN
    PRINT 'Dropping: AnalyzeStatistics'
    DROP PROCEDURE dbo.AnalyzeStatistics
END
GO

PRINT 'Creating: AnalyzeStatistics'
GO

CREATE PROCEDURE dbo.AnalyzeStatistics
(
    @Database           sysname,
    @SchemaName         sysname     = NULL,
    @TableName          sysname     = NULL,
    @ProcedureName      sysname     = NULL,
    @QueryId            bigint      = NULL,
    @QuerySource        varchar(20) = 'auto',
    @Days               int         = 7,
    @Level              varchar(20) = 'default',
    @TopN               int         = 50,
    @CheckAscendingKey  bit         = 1
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 29, 2026
-- Author:       William McEvoy
-- Description:  Read-only statistics diagnostic for a target database. Reports database settings,
--               stale or fast-changing statistics, sample-rate problems, confirmed ascending-key
--               drift, histogram skew, and expensive or flipping queries tied to those tables.
--               Query analysis uses Query Store when available and otherwise the plan cache.
--               Default level returns settings, a summary, ranked findings with UPDATE STATISTICS
--               text, and query connections. Detailed adds the statistics inventory, ascending-key
--               checks, and histogram skew detail. Requires SQL Server 2019+. Does not update
--               statistics or change database settings.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Initial release. Query analysis falls back to the plan cache when Query Store is
--               off or unreadable. Ascending-key findings require a confirmed current max beyond
--               the last histogram step.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: December 29, 2026
-- Author:       William McEvoy
-- Reason:       Removed TRY_CONVERT so the procedure creates and runs at compatibility level 100.
--               TRY_CONVERT is unavailable below compatibility level 110. Unconvertible and
--               out-of-range values are skipped without aborting the procedure or the other
--               checks. The script reports success only when the procedure exists. Parameters
--               and result sets are unchanged.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED
SET DEADLOCK_PRIORITY LOW
SET LOCK_TIMEOUT 3000
DECLARE
    @MajorVersion            tinyint,
    @DatabaseId              int,
    @QuotedDatabase          nvarchar(260),
    @StateDesc               varchar(60),
    @CompatibilityLevel      tinyint,
    @AutoCreateStats         bit,
    @AutoCreateStatsInc      bit,
    @AutoUpdateStats         bit,
    @AutoUpdateStatsAsync    bit,
    @IsQueryStoreOn          bit,
    @QueryStoreReadable      bit,
    @QueryStoreState         nvarchar(60),
    @QuerySourceNorm         varchar(20),
    @ActiveQuerySource       varchar(20),
    @LevelNorm               varchar(20),
    @Sql                     nvarchar(max),
    @ProcSchema              sysname,
    @ProcName                sysname,
    @ProcObjectId            int,
    @ParsedSchema            sysname,
    @ParsedTable             sysname,
    @CutoffTime              datetimeoffset(7),
    @MidTime                 datetimeoffset(7),
    @NowUtc                  datetimeoffset(7),
    @CatchMessage            nvarchar(400),
    @StartedAt               datetime2(3),
    @ElapsedSeconds          decimal(18, 3),
    @Note                    nvarchar(1000),
    @HistogramReadable       bit,
    @HistogramError          nvarchar(400),
    @ScopeRestricted         bit,
    @MinRowsDefault          bigint,
    @AscChecks               int,
    @AscCheckLimit           int,
    @CheckId                 int,
    @CheckMaxId              int,
    @WorkSchema              sysname,
    @WorkTable               sysname,
    @WorkColumn              sysname,
    @WorkIndex               sysname,
    @WorkObjectId            int,
    @WorkStatsId             int,
    @MaxOut                  nvarchar(100),
    @MaxSql                  nvarchar(max),
    @FindingCount            int,
    @StatsCount              int,
    @TableCount              int,
    @PlanHandle              varbinary(64),
    @QuerySeq                int,
    @QueryPlanId             bigint,
    @QueryPlanText           nvarchar(max),
    @ConvNum                 decimal(38, 10),
    @ConvDate                datetime2(7)
SET @StartedAt = SYSDATETIME()
SET @MajorVersion = CONVERT(tinyint, LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('AnalyzeStatistics requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF @Database IS NULL OR LTRIM(RTRIM(@Database)) = N''
BEGIN
    RAISERROR('@Database is required.', 16, 1)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
SET @Database = LTRIM(RTRIM(@Database))
SET @DatabaseId = DB_ID(@Database)
SET @QuotedDatabase = QUOTENAME(@Database)
IF @DatabaseId IS NULL
BEGIN
    RAISERROR('Database ''%s'' does not exist on this server.', 16, 1, @Database)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
SELECT
    @StateDesc            = CONVERT(varchar(60), d.state_desc),
    @CompatibilityLevel   = d.compatibility_level,
    @AutoCreateStats      = d.is_auto_create_stats_on,
    @AutoCreateStatsInc   = d.is_auto_create_stats_incremental_on,
    @AutoUpdateStats      = d.is_auto_update_stats_on,
    @AutoUpdateStatsAsync = d.is_auto_update_stats_async_on,
    @IsQueryStoreOn       = d.is_query_store_on
  FROM sys.databases AS d
 WHERE d.database_id = @DatabaseId
IF @StateDesc <> N'ONLINE'
BEGIN
    RAISERROR('Database ''%s'' is not ONLINE (state=%s).', 16, 1, @Database, @StateDesc)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF ISNULL(HAS_DBACCESS(@Database), 0) <> 1
BEGIN
    RAISERROR('The current login cannot access database ''%s''.', 16, 1, @Database)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
SET @LevelNorm = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'default'))))
IF @LevelNorm NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF @Days IS NULL OR @Days < 1
BEGIN
    RAISERROR('@Days must be an integer greater than or equal to 1.', 16, 1)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF @TopN IS NULL OR @TopN < 1
    SET @TopN = 50
IF @TopN > 500
    SET @TopN = 500
IF @CheckAscendingKey IS NULL
    SET @CheckAscendingKey = 1
SET @QuerySourceNorm = LOWER(LTRIM(RTRIM(ISNULL(@QuerySource, 'auto'))))
IF @QuerySourceNorm NOT IN ('auto', 'querystore', 'plancache', 'none')
BEGIN
    RAISERROR('@QuerySource must be ''auto'', ''querystore'', ''plancache'', or ''none''.', 16, 1)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF @SchemaName IS NOT NULL
BEGIN
    SET @SchemaName = REPLACE(REPLACE(LTRIM(RTRIM(@SchemaName)), N'[', N''), N']', N'')
    IF @SchemaName = N''
        SET @SchemaName = NULL
END
IF @TableName IS NOT NULL
BEGIN
    SET @TableName = REPLACE(REPLACE(LTRIM(RTRIM(@TableName)), N'[', N''), N']', N'')
    IF @TableName = N''
        SET @TableName = NULL
END
IF @TableName IS NOT NULL AND CHARINDEX(N'.', @TableName) > 0 AND @SchemaName IS NULL
BEGIN
    SET @ParsedSchema = PARSENAME(@TableName, 2)
    SET @ParsedTable  = PARSENAME(@TableName, 1)
    IF @ParsedTable IS NOT NULL
    BEGIN
        SET @SchemaName = @ParsedSchema
        SET @TableName  = @ParsedTable
    END
END
IF @ProcedureName IS NOT NULL
BEGIN
    SET @ProcedureName = REPLACE(REPLACE(LTRIM(RTRIM(@ProcedureName)), N'[', N''), N']', N'')
    IF @ProcedureName = N''
        SET @ProcedureName = NULL
END
IF @ProcedureName IS NOT NULL
BEGIN
    SET @ProcSchema = ISNULL(PARSENAME(@ProcedureName, 2), N'dbo')
    SET @ProcName   = PARSENAME(@ProcedureName, 1)
    IF @ProcName IS NULL
    BEGIN
        RAISERROR('Could not parse @ProcedureName ''%s''.', 16, 1, @ProcedureName)
        SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
    END
END
SET @NowUtc     = TODATETIMEOFFSET(SYSUTCDATETIME(), '+00:00')
SET @CutoffTime = DATEADD(day, -@Days, @NowUtc)
SET @MidTime    = DATEADD(hour, -(@Days * 12), @NowUtc)
SET @Note       = NULL
SET @HistogramReadable = 0
SET @HistogramError    = NULL
SET @QueryStoreReadable = 0
SET @QueryStoreState    = N'OFF'
SET @ActiveQuerySource  = 'none'
SET @MinRowsDefault     = 500
SET @ScopeRestricted    = CASE WHEN @SchemaName IS NOT NULL OR @TableName IS NOT NULL OR @ProcedureName IS NOT NULL OR @QueryId IS NOT NULL THEN 1 ELSE 0 END
SET @AscCheckLimit      = CASE WHEN @ScopeRestricted = 1 THEN 100 ELSE 40 END
SET @AscChecks          = 0
IF OBJECT_ID('tempdb..#ScopeTables') IS NOT NULL DROP TABLE #ScopeTables
CREATE TABLE #ScopeTables
(
    ObjectId     int           NOT NULL PRIMARY KEY,
    SchemaName   sysname       NOT NULL,
    TableName    sysname       NOT NULL,
    IsHeap       bit           NOT NULL,
    RowCnt       bigint        NOT NULL,
    HasIdentity  bit           NOT NULL
)
IF OBJECT_ID('tempdb..#Stats') IS NOT NULL DROP TABLE #Stats
CREATE TABLE #Stats
(
    ObjectId               int            NOT NULL,
    StatsId                int            NOT NULL,
    SchemaName             sysname        NOT NULL,
    TableName              sysname        NOT NULL,
    StatsName              sysname        NOT NULL,
    LeadingColumn          sysname        NULL,
    LeadingType            sysname        NULL,
    IsIdentity             bit            NOT NULL,
    AutoCreated            bit            NOT NULL,
    UserCreated            bit            NOT NULL,
    NoRecompute            bit            NOT NULL,
    HasFilter              bit            NOT NULL,
    FilterDefinition       nvarchar(max)  NULL,
    IsIncremental          bit            NOT NULL,
    HasPersistedSample     bit            NOT NULL,
    LastUpdated            datetime2(0)   NULL,
    StatsRows              bigint         NULL,
    RowsSampled            bigint         NULL,
    Steps                  int            NULL,
    UnfilteredRows         bigint         NULL,
    ModificationCounter    bigint         NULL,
    PersistedSamplePercent float          NULL,
    SamplePercent          decimal(9, 2)  NULL,
    PctModified            decimal(18, 4) NULL,
    AutoUpdateThreshold    decimal(18, 2) NULL,
    ThresholdPercent       decimal(18, 2) NULL,
    HistogramLastKey       nvarchar(200)  NULL,
    HistogramLastKeyDate   datetime2(7)   NULL,
    HistogramLastKeyNum    decimal(38, 10) NULL,
    HistogramKeyBaseType   varchar(30)    NULL,
    AscendingUnconfirmed   bit            NOT NULL DEFAULT (0),
    MaxEqualRows           bigint         NULL,
    MaxStepPercent         decimal(9, 2)  NULL,
    SkewRatio              decimal(18, 2) NULL,
    CurrentMaxValue        nvarchar(200)  NULL,
    CurrentMaxSource       varchar(30)    NULL,
    AscendingBeyond        bit            NOT NULL DEFAULT (0),
    IndexForMax            sysname        NULL,
    IsHeap                 bit            NOT NULL,
    TableRows              bigint         NOT NULL,
    PRIMARY KEY (ObjectId, StatsId)
)
IF OBJECT_ID('tempdb..#Findings') IS NOT NULL DROP TABLE #Findings
CREATE TABLE #Findings
(
    FindingId              int            IDENTITY(1, 1) NOT NULL PRIMARY KEY,
    SeverityRank           tinyint        NOT NULL,
    Severity               varchar(10)    NOT NULL,
    Score                  decimal(18, 2) NOT NULL,
    FindingType            varchar(40)    NOT NULL,
    SchemaName             sysname        NULL,
    TableName              sysname        NULL,
    StatsName              sysname        NULL,
    LeadingColumn          sysname        NULL,
    LastUpdated            datetime2(0)   NULL,
    StatsRows              bigint         NULL,
    ModificationCounter    bigint         NULL,
    PctModified            decimal(18, 4) NULL,
    SamplePercent          decimal(9, 2)  NULL,
    AutoUpdateThreshold    decimal(18, 2) NULL,
    ThresholdPercent       decimal(18, 2) NULL,
    NoRecompute            bit            NULL,
    HistogramLastKey       nvarchar(200)  NULL,
    CurrentMaxValue        nvarchar(200)  NULL,
    Detail                 nvarchar(1000) NOT NULL,
    Recommendation         nvarchar(1000) NOT NULL,
    UpdateStatisticsSql    nvarchar(1000) NULL
)
IF OBJECT_ID('tempdb..#QsQuery') IS NOT NULL DROP TABLE #QsQuery
CREATE TABLE #QsQuery
(
    QuerySeq                   int            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
    QuerySource                varchar(20)    NOT NULL,
    QueryID                    bigint         NULL,
    QueryHash                  varchar(20)    NULL,
    ObjectID                   bigint         NULL,
    ObjectName                 nvarchar(500)  NULL,
    PlanCount                  int            NOT NULL,
    Executions                 bigint         NOT NULL,
    FastPlanId                 bigint         NULL,
    SlowPlanId                 bigint         NULL,
    FastAvgDurationSeconds     decimal(18, 6) NULL,
    SlowAvgDurationSeconds     decimal(18, 6) NULL,
    MinDurationSeconds         decimal(18, 6) NULL,
    MaxDurationSeconds         decimal(18, 6) NULL,
    DurationFlipRatio          decimal(18, 2) NULL,
    BaselineAvgDurationSeconds decimal(18, 4) NULL,
    RecentAvgDurationSeconds   decimal(18, 4) NULL,
    QueryTextShort             nvarchar(400)  NULL
)
IF OBJECT_ID('tempdb..#QsTables') IS NOT NULL DROP TABLE #QsTables
CREATE TABLE #QsTables
(
    QuerySeq    int     NOT NULL,
    SchemaName  sysname NOT NULL,
    TableName   sysname NOT NULL,
    PRIMARY KEY (QuerySeq, SchemaName, TableName)
)
SET @Sql = N'
INSERT INTO #ScopeTables (ObjectId, SchemaName, TableName, IsHeap, RowCnt, HasIdentity)
SELECT
    o.object_id,
    s.name,
    o.name,
    IsHeap = CASE WHEN EXISTS (
                    SELECT 1
                      FROM ' + @QuotedDatabase + N'.sys.indexes AS i
                     WHERE i.object_id = o.object_id
                       AND i.index_id = 0) THEN 1 ELSE 0 END,
    RowCnt = ISNULL((
                SELECT SUM(p.rows)
                  FROM ' + @QuotedDatabase + N'.sys.partitions AS p
                 WHERE p.object_id = o.object_id
                   AND p.index_id IN (0, 1)), 0),
    HasIdentity = CASE WHEN EXISTS (
                    SELECT 1
                      FROM ' + @QuotedDatabase + N'.sys.identity_columns AS ic
                     WHERE ic.object_id = o.object_id) THEN 1 ELSE 0 END
  FROM ' + @QuotedDatabase + N'.sys.objects AS o
 INNER JOIN ' + @QuotedDatabase + N'.sys.schemas AS s
    ON s.schema_id = o.schema_id
 WHERE o.type = ''U''
   AND o.is_ms_shipped = 0
   AND (@SchemaName IS NULL OR s.name = @SchemaName)
   AND (@TableName IS NULL OR o.name = @TableName)'
EXEC sys.sp_executesql @Sql, N'@SchemaName sysname, @TableName sysname', @SchemaName = @SchemaName, @TableName = @TableName
IF @ProcedureName IS NOT NULL
BEGIN
    SET @Sql = N'
    SELECT @ProcObjectId = p.object_id
      FROM ' + @QuotedDatabase + N'.sys.procedures AS p
     INNER JOIN ' + @QuotedDatabase + N'.sys.schemas AS s
        ON s.schema_id = p.schema_id
     WHERE s.name = @ProcSchema
       AND p.name = @ProcName'
    EXEC sys.sp_executesql @Sql, N'@ProcSchema sysname, @ProcName sysname, @ProcObjectId int OUTPUT', @ProcSchema = @ProcSchema, @ProcName = @ProcName, @ProcObjectId = @ProcObjectId OUTPUT
    IF @ProcObjectId IS NULL
    BEGIN
        RAISERROR('Procedure ''%s.%s'' was not found in database ''%s''.', 16, 1, @ProcSchema, @ProcName, @Database)
        SET LOCK_TIMEOUT -1
        SET DEADLOCK_PRIORITY NORMAL
        SET TRANSACTION ISOLATION LEVEL READ COMMITTED
        RETURN
    END
    IF OBJECT_ID('tempdb..#ProcTables') IS NOT NULL DROP TABLE #ProcTables
    CREATE TABLE #ProcTables (SchemaName sysname NOT NULL, TableName sysname NOT NULL, PRIMARY KEY (SchemaName, TableName))
    SET @Sql = N'
    INSERT INTO #ProcTables (SchemaName, TableName)
    SELECT DISTINCT
        SchemaName = COALESCE(d.referenced_schema_name, N''dbo''),
        TableName  = d.referenced_entity_name
      FROM ' + @QuotedDatabase + N'.sys.sql_expression_dependencies AS d
     INNER JOIN ' + @QuotedDatabase + N'.sys.objects AS o
        ON o.object_id = d.referenced_id
     WHERE d.referencing_id = @ProcObjectId
       AND o.type = ''U'''
    EXEC sys.sp_executesql @Sql, N'@ProcObjectId int', @ProcObjectId = @ProcObjectId
    SET @Sql = N'
    INSERT INTO #ProcTables (SchemaName, TableName)
    SELECT DISTINCT
        SchemaName = COALESCE(d.referenced_schema_name, N''dbo''),
        TableName  = d.referenced_entity_name
      FROM ' + @QuotedDatabase + N'.sys.sql_expression_dependencies AS d
     INNER JOIN ' + @QuotedDatabase + N'.sys.objects AS v
        ON v.object_id = d.referenced_id
     INNER JOIN ' + @QuotedDatabase + N'.sys.sql_expression_dependencies AS d2
        ON d2.referencing_id = v.object_id
     INNER JOIN ' + @QuotedDatabase + N'.sys.objects AS o
        ON o.object_id = d2.referenced_id
     WHERE d.referencing_id = @ProcObjectId
       AND v.type = ''V''
       AND o.type = ''U''
       AND NOT EXISTS (SELECT 1 FROM #ProcTables AS p WHERE p.SchemaName = COALESCE(d2.referenced_schema_name, N''dbo'') AND p.TableName = d2.referenced_entity_name)'
    EXEC sys.sp_executesql @Sql, N'@ProcObjectId int', @ProcObjectId = @ProcObjectId
END
IF ISNULL(@IsQueryStoreOn, 0) = 1
BEGIN
    SET @Sql = N'SELECT @QueryStoreState = actual_state_desc FROM ' + @QuotedDatabase + N'.sys.database_query_store_options'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@QueryStoreState nvarchar(60) OUTPUT', @QueryStoreState = @QueryStoreState OUTPUT
        SET @QueryStoreReadable = CASE WHEN @QueryStoreState IN (N'READ_WRITE', N'READ_ONLY') THEN 1 ELSE 0 END
    END TRY
    BEGIN CATCH
        SET @QueryStoreReadable = 0
        SET @QueryStoreState = N'UNAVAILABLE'
        SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store options could not be read: ' + ERROR_MESSAGE()
    END CATCH
END
IF @QuerySourceNorm IN ('auto', 'querystore') AND @QueryStoreReadable = 1
    SET @ActiveQuerySource = 'querystore'
ELSE IF @QuerySourceNorm IN ('auto', 'plancache')
    SET @ActiveQuerySource = 'plancache'
ELSE
    SET @ActiveQuerySource = 'none'
IF @QuerySourceNorm = 'querystore' AND @QueryStoreReadable = 0
    SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store was requested but is not readable. Query analysis was skipped.'
IF @QueryId IS NOT NULL AND @ActiveQuerySource <> 'querystore'
BEGIN
    RAISERROR('@QueryId requires Query Store. Use @QuerySource = ''querystore'' or ''auto'' when Query Store is readable.', 16, 1, @Database)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
IF @ActiveQuerySource = 'querystore'
BEGIN
    SET @Sql = N'
    ;WITH Runtime AS
    (
        SELECT
            q.query_id,
            q.object_id,
            p.plan_id,
            Executions = SUM(CASE WHEN rs.execution_type = 0 THEN CONVERT(bigint, rs.count_executions) ELSE CONVERT(bigint, 0) END),
            TotalDurationUs = SUM(CASE WHEN rs.execution_type = 0 THEN CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_duration) ELSE 0 END),
            MinDurationUs = MIN(CASE WHEN rs.execution_type = 0 THEN CONVERT(float, rs.min_duration) END),
            MaxDurationUs = MAX(CASE WHEN rs.execution_type = 0 THEN CONVERT(float, rs.max_duration) END),
            BaselineDurationUs = SUM(CASE WHEN rs.execution_type = 0 AND rsi.end_time < @MidTime THEN CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_duration) ELSE 0 END),
            BaselineExecutions = SUM(CASE WHEN rs.execution_type = 0 AND rsi.end_time < @MidTime THEN CONVERT(bigint, rs.count_executions) ELSE CONVERT(bigint, 0) END),
            RecentDurationUs = SUM(CASE WHEN rs.execution_type = 0 AND rsi.end_time >= @MidTime THEN CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_duration) ELSE 0 END),
            RecentExecutions = SUM(CASE WHEN rs.execution_type = 0 AND rsi.end_time >= @MidTime THEN CONVERT(bigint, rs.count_executions) ELSE CONVERT(bigint, 0) END)
          FROM ' + @QuotedDatabase + N'.sys.query_store_runtime_stats AS rs
         INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_runtime_stats_interval AS rsi
            ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
         INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_plan AS p
            ON p.plan_id = rs.plan_id
         INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_query AS q
            ON q.query_id = p.query_id
         WHERE rsi.end_time >= @CutoffTime
           AND ISNULL(q.is_internal_query, 0) = 0
           AND (@QueryId IS NULL OR q.query_id = @QueryId)
           AND (@ProcObjectId IS NULL OR q.object_id = @ProcObjectId)
         GROUP BY q.query_id, q.object_id, p.plan_id
    ),
    PlanAgg AS
    (
        SELECT
            query_id,
            object_id,
            plan_id,
            Executions,
            AvgDurationUs = CASE WHEN Executions > 0 THEN TotalDurationUs / Executions ELSE NULL END,
            MinDurationUs,
            MaxDurationUs,
            BaselineDurationUs,
            BaselineExecutions,
            RecentDurationUs,
            RecentExecutions
          FROM Runtime
         WHERE Executions > 0
    ),
    QueryAgg AS
    (
        SELECT
            query_id,
            object_id = MAX(object_id),
            PlanCount = COUNT(*),
            Executions = SUM(Executions),
            MinPlanAvgUs = MIN(AvgDurationUs),
            MaxPlanAvgUs = MAX(AvgDurationUs),
            MinDurationUs = MIN(MinDurationUs),
            MaxDurationUs = MAX(MaxDurationUs),
            FastPlanId = MIN(CASE WHEN AvgDurationUs = MinPlanAvgUs THEN plan_id END),
            SlowPlanId = MIN(CASE WHEN AvgDurationUs = MaxPlanAvgUs THEN plan_id END),
            BaselineAvgUs = CASE WHEN SUM(BaselineExecutions) > 0 THEN SUM(BaselineDurationUs) / SUM(BaselineExecutions) END,
            RecentAvgUs = CASE WHEN SUM(RecentExecutions) > 0 THEN SUM(RecentDurationUs) / SUM(RecentExecutions) END
          FROM (
                SELECT
                    query_id,
                    object_id,
                    plan_id,
                    Executions,
                    AvgDurationUs,
                    MinDurationUs,
                    MaxDurationUs,
                    BaselineDurationUs,
                    BaselineExecutions,
                    RecentDurationUs,
                    RecentExecutions,
                    MinPlanAvgUs = MIN(AvgDurationUs) OVER (PARTITION BY query_id),
                    MaxPlanAvgUs = MAX(AvgDurationUs) OVER (PARTITION BY query_id)
                  FROM PlanAgg
               ) AS PlanWin
         GROUP BY query_id, MinPlanAvgUs, MaxPlanAvgUs
    )
    INSERT INTO #QsQuery
    (
        QuerySource, QueryID, QueryHash, ObjectID, ObjectName, PlanCount, Executions, FastPlanId, SlowPlanId,
        FastAvgDurationSeconds, SlowAvgDurationSeconds, MinDurationSeconds, MaxDurationSeconds,
        DurationFlipRatio, BaselineAvgDurationSeconds, RecentAvgDurationSeconds, QueryTextShort
    )
    SELECT TOP (@TopN)
        ''querystore'',
        q.query_id,
        CONVERT(varchar(20), qq.query_hash, 1),
        q.object_id,
        ObjectName = CASE
                         WHEN ISNULL(q.object_id, 0) = 0 THEN N''<ad hoc>''
                         ELSE COALESCE(OBJECT_SCHEMA_NAME(CONVERT(int, q.object_id), @DatabaseId) + N''.'' + OBJECT_NAME(CONVERT(int, q.object_id), @DatabaseId), N''<object_id='' + CAST(q.object_id AS nvarchar(20)) + N''>'')
                     END,
        q.PlanCount,
        q.Executions,
        q.FastPlanId,
        q.SlowPlanId,
        FastAvgDurationSeconds = CAST(q.MinPlanAvgUs / 1000000.0 AS decimal(18, 6)),
        SlowAvgDurationSeconds = CAST(q.MaxPlanAvgUs / 1000000.0 AS decimal(18, 6)),
        MinDurationSeconds = CAST(q.MinDurationUs / 1000000.0 AS decimal(18, 6)),
        MaxDurationSeconds = CAST(q.MaxDurationUs / 1000000.0 AS decimal(18, 6)),
        DurationFlipRatio = CASE
                                WHEN q.MinPlanAvgUs > 0 THEN CAST(q.MaxPlanAvgUs / q.MinPlanAvgUs AS decimal(18, 2))
                                WHEN q.MinDurationUs > 0 THEN CAST(q.MaxDurationUs / q.MinDurationUs AS decimal(18, 2))
                                ELSE NULL
                            END,
        BaselineAvgDurationSeconds = CAST(q.BaselineAvgUs / 1000000.0 AS decimal(18, 6)),
        RecentAvgDurationSeconds = CAST(q.RecentAvgUs / 1000000.0 AS decimal(18, 6)),
        QueryTextShort = LEFT(qt.query_sql_text, 400)
      FROM QueryAgg AS q
     INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_query AS qq
        ON qq.query_id = q.query_id
     INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_query_text AS qt
        ON qt.query_text_id = qq.query_text_id
     WHERE q.Executions >= 2
       AND (
                @QueryId IS NOT NULL
             OR (q.PlanCount > 1 AND q.MinPlanAvgUs > 0 AND q.MaxPlanAvgUs >= q.MinPlanAvgUs * 4.0)
             OR (q.MinDurationUs > 0 AND q.MaxDurationUs >= q.MinDurationUs * 10.0)
             OR (q.BaselineAvgUs > 0 AND q.RecentAvgUs >= q.BaselineAvgUs * 2.0)
           )
     ORDER BY
        CASE WHEN q.MinPlanAvgUs > 0 THEN q.MaxPlanAvgUs / q.MinPlanAvgUs WHEN q.MinDurationUs > 0 THEN q.MaxDurationUs / q.MinDurationUs ELSE 0 END DESC,
        q.Executions DESC,
        q.query_id'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@CutoffTime datetimeoffset(7), @MidTime datetimeoffset(7), @QueryId bigint, @ProcObjectId int, @TopN int, @DatabaseId int', @CutoffTime = @CutoffTime, @MidTime = @MidTime, @QueryId = @QueryId, @ProcObjectId = @ProcObjectId, @TopN = @TopN, @DatabaseId = @DatabaseId
    END TRY
    BEGIN CATCH
        SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store runtime stats could not be read: ' + ERROR_MESSAGE()
        DELETE FROM #QsQuery
    END CATCH
    IF EXISTS (SELECT 1 FROM #QsQuery)
    BEGIN
        IF OBJECT_ID('tempdb..#QsPlan') IS NOT NULL DROP TABLE #QsPlan
        CREATE TABLE #QsPlan
        (
            QuerySeq   int            NOT NULL,
            PlanId     bigint         NOT NULL,
            QueryPlan  nvarchar(max)  NULL,
            PRIMARY KEY (QuerySeq, PlanId)
        )
        IF OBJECT_ID('tempdb..#QsPlanXml') IS NOT NULL DROP TABLE #QsPlanXml
        CREATE TABLE #QsPlanXml
        (
            QuerySeq  int     NOT NULL,
            PlanId    bigint  NOT NULL,
            PlanXml   xml     NOT NULL,
            PRIMARY KEY (QuerySeq, PlanId)
        )
        SET @Sql = N'
        INSERT INTO #QsPlan (QuerySeq, PlanId, QueryPlan)
        SELECT qq.QuerySeq, p.plan_id, p.query_plan
          FROM #QsQuery AS qq
         INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_plan AS p
            ON p.query_id = qq.QueryID'
        BEGIN TRY
            EXEC sys.sp_executesql @Sql
        END TRY
        BEGIN CATCH
            SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store plan XML could not be parsed: ' + ERROR_MESSAGE()
            DELETE FROM #QsPlan
        END CATCH
        WHILE EXISTS (SELECT 1 FROM #QsPlan)
        BEGIN
            SELECT TOP (1) @QuerySeq = QuerySeq, @QueryPlanId = PlanId, @QueryPlanText = QueryPlan
              FROM #QsPlan
             ORDER BY QuerySeq, PlanId
            BEGIN TRY
                IF @QueryPlanText IS NOT NULL
                    INSERT INTO #QsPlanXml (QuerySeq, PlanId, PlanXml)
                    VALUES (@QuerySeq, @QueryPlanId, CONVERT(xml, @QueryPlanText))
            END TRY
            BEGIN CATCH
                DELETE FROM #QsPlanXml WHERE QuerySeq = @QuerySeq AND PlanId = @QueryPlanId
            END CATCH
            DELETE FROM #QsPlan WHERE QuerySeq = @QuerySeq AND PlanId = @QueryPlanId
        END
        SET @Sql = N'
        ;WITH XMLNAMESPACES (DEFAULT ''http://schemas.microsoft.com/sqlserver/2004/07/showplan'')
        INSERT INTO #QsTables (QuerySeq, SchemaName, TableName)
        SELECT DISTINCT
            x.QuerySeq,
            SchemaName = REPLACE(REPLACE(ISNULL(n.value(''@Schema'', ''sysname''), N''dbo''), N''['', N''''), N'']'', N''''),
            TableName  = REPLACE(REPLACE(n.value(''@Table'', ''sysname''), N''['', N''''), N'']'', N'''')
          FROM #QsPlanXml AS x
         CROSS APPLY x.PlanXml.nodes(''//Object[@Table]'') AS t(n)
         WHERE n.value(''@Table'', ''sysname'') IS NOT NULL
           AND n.value(''@Table'', ''sysname'') NOT LIKE N''#%'''
        BEGIN TRY
            EXEC sys.sp_executesql @Sql
        END TRY
        BEGIN CATCH
            SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store plan XML could not be parsed: ' + ERROR_MESSAGE()
        END CATCH
    END
END
IF @ActiveQuerySource = 'plancache'
BEGIN
    SET @Note = ISNULL(@Note + N' ', N'') + N'Query analysis used the plan cache. The plan cache only covers plans currently cached.'
    IF OBJECT_ID('tempdb..#PcRaw') IS NOT NULL DROP TABLE #PcRaw
    CREATE TABLE #PcRaw
    (
        PlanHandle         varbinary(64)  NOT NULL,
        QueryHash          binary(8)      NULL,
        QueryPlanHash      binary(8)      NULL,
        ObjectID           int            NULL,
        Executions         bigint         NOT NULL,
        TotalDurationUs    bigint         NOT NULL,
        MinDurationUs      bigint         NOT NULL,
        MaxDurationUs      bigint         NOT NULL,
        QueryTextShort     nvarchar(400)  NULL
    )
    SET @Sql = N'
    INSERT INTO #PcRaw (PlanHandle, QueryHash, QueryPlanHash, ObjectID, Executions, TotalDurationUs, MinDurationUs, MaxDurationUs, QueryTextShort)
    SELECT TOP (200)
        qs.plan_handle,
        qs.query_hash,
        qs.query_plan_hash,
        st.objectid,
        CONVERT(bigint, qs.execution_count),
        CONVERT(bigint, qs.total_elapsed_time),
        CONVERT(bigint, qs.min_elapsed_time),
        CONVERT(bigint, qs.max_elapsed_time),
        LEFT(st.text, 400)
      FROM sys.dm_exec_query_stats AS qs
     CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
     WHERE qs.last_execution_time >= DATEADD(day, -@Days, GETDATE())
       AND (
                st.dbid = @DatabaseId
             OR EXISTS (
                    SELECT 1
                      FROM sys.dm_exec_plan_attributes(qs.plan_handle) AS pa
                     WHERE pa.attribute = N''dbid''
                       AND CASE WHEN SQL_VARIANT_PROPERTY(pa.value, ''BaseType'') IN (''tinyint'', ''smallint'', ''int'', ''bigint'', ''decimal'', ''numeric'') THEN CONVERT(int, pa.value) ELSE NULL END = @DatabaseId)
           )
       AND (@ProcObjectId IS NULL OR st.objectid = @ProcObjectId)
     ORDER BY qs.max_elapsed_time DESC, qs.total_elapsed_time DESC'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@Days int, @DatabaseId int, @ProcObjectId int', @Days = @Days, @DatabaseId = @DatabaseId, @ProcObjectId = @ProcObjectId
    END TRY
    BEGIN CATCH
        SET @Note = ISNULL(@Note + N' ', N'') + N'Plan cache query stats could not be read (VIEW SERVER STATE is required): ' + ERROR_MESSAGE()
        DELETE FROM #PcRaw
    END CATCH
    IF @ProcObjectId IS NOT NULL
    BEGIN
        SET @Sql = N'
        INSERT INTO #PcRaw (PlanHandle, QueryHash, QueryPlanHash, ObjectID, Executions, TotalDurationUs, MinDurationUs, MaxDurationUs, QueryTextShort)
        SELECT
            ps.plan_handle,
            NULL,
            NULL,
            ps.object_id,
            CONVERT(bigint, ps.execution_count),
            CONVERT(bigint, ps.total_elapsed_time),
            CONVERT(bigint, ps.min_elapsed_time),
            CONVERT(bigint, ps.max_elapsed_time),
            LEFT(OBJECT_SCHEMA_NAME(ps.object_id, ps.database_id) + N''.'' + OBJECT_NAME(ps.object_id, ps.database_id), 400)
          FROM sys.dm_exec_procedure_stats AS ps
         WHERE ps.database_id = @DatabaseId
           AND ps.object_id = @ProcObjectId
           AND ps.last_execution_time >= DATEADD(day, -@Days, GETDATE())
           AND NOT EXISTS (SELECT 1 FROM #PcRaw AS r WHERE r.PlanHandle = ps.plan_handle)'
        BEGIN TRY
            EXEC sys.sp_executesql @Sql, N'@Days int, @DatabaseId int, @ProcObjectId int', @Days = @Days, @DatabaseId = @DatabaseId, @ProcObjectId = @ProcObjectId
        END TRY
        BEGIN CATCH
            SET @Note = ISNULL(@Note + N' ', N'') + N'Plan cache procedure stats could not be read: ' + ERROR_MESSAGE()
        END CATCH
    END
    ;WITH HashAgg AS
    (
        SELECT
            QueryHash,
            ObjectID = MAX(ObjectID),
            PlanCount = COUNT(DISTINCT ISNULL(QueryPlanHash, PlanHandle)),
            Executions = SUM(Executions),
            MinDurationUs = MIN(MinDurationUs),
            MaxDurationUs = MAX(MaxDurationUs),
            TotalDurationUs = SUM(TotalDurationUs),
            FastPlanHandle = MIN(PlanHandle),
            QueryTextShort = MAX(QueryTextShort)
          FROM #PcRaw
         GROUP BY QueryHash
    )
    INSERT INTO #QsQuery
    (
        QuerySource, QueryID, QueryHash, ObjectID, ObjectName, PlanCount, Executions, FastPlanId, SlowPlanId,
        FastAvgDurationSeconds, SlowAvgDurationSeconds, MinDurationSeconds, MaxDurationSeconds,
        DurationFlipRatio, BaselineAvgDurationSeconds, RecentAvgDurationSeconds, QueryTextShort
    )
    SELECT TOP (@TopN)
        'plancache',
        NULL,
        CONVERT(varchar(20), h.QueryHash, 1),
        h.ObjectID,
        ObjectName = CASE
                         WHEN ISNULL(h.ObjectID, 0) = 0 THEN N'<ad hoc>'
                         ELSE COALESCE(OBJECT_SCHEMA_NAME(h.ObjectID, @DatabaseId) + N'.' + OBJECT_NAME(h.ObjectID, @DatabaseId), N'<object_id=' + CAST(h.ObjectID AS nvarchar(20)) + N'>')
                     END,
        h.PlanCount,
        h.Executions,
        NULL,
        NULL,
        FastAvgDurationSeconds = CAST(h.MinDurationUs / 1000000.0 AS decimal(18, 6)),
        SlowAvgDurationSeconds = CAST(h.MaxDurationUs / 1000000.0 AS decimal(18, 6)),
        MinDurationSeconds = CAST(h.MinDurationUs / 1000000.0 AS decimal(18, 6)),
        MaxDurationSeconds = CAST(h.MaxDurationUs / 1000000.0 AS decimal(18, 6)),
        DurationFlipRatio = CASE WHEN h.MinDurationUs > 0 THEN CAST(h.MaxDurationUs * 1.0 / h.MinDurationUs AS decimal(18, 2)) ELSE NULL END,
        NULL,
        NULL,
        h.QueryTextShort
      FROM HashAgg AS h
     WHERE h.Executions >= 1
       AND (
                @ProcObjectId IS NOT NULL
             OR (h.PlanCount > 1 AND h.MinDurationUs > 0 AND h.MaxDurationUs >= h.MinDurationUs * 4.0)
             OR (h.MinDurationUs > 0 AND h.MaxDurationUs >= h.MinDurationUs * 10.0)
             OR h.TotalDurationUs >= 1000000
           )
     ORDER BY
        CASE WHEN h.MinDurationUs > 0 THEN h.MaxDurationUs * 1.0 / h.MinDurationUs ELSE 0 END DESC,
        h.TotalDurationUs DESC
    IF EXISTS (SELECT 1 FROM #QsQuery WHERE QuerySource = 'plancache')
    BEGIN
        IF OBJECT_ID('tempdb..#PcPlan') IS NOT NULL DROP TABLE #PcPlan
        CREATE TABLE #PcPlan
        (
            QuerySeq    int            NOT NULL,
            PlanHandle  varbinary(64)  NOT NULL,
            PRIMARY KEY (QuerySeq, PlanHandle)
        )
        INSERT INTO #PcPlan (QuerySeq, PlanHandle)
        SELECT DISTINCT q.QuerySeq, r.PlanHandle
          FROM #QsQuery AS q
         INNER JOIN #PcRaw AS r
            ON (q.QueryHash IS NOT NULL AND CONVERT(varchar(20), r.QueryHash, 1) = q.QueryHash)
            OR (q.QueryHash IS NULL AND r.ObjectID = q.ObjectID)
         WHERE q.QuerySource = 'plancache'
        IF OBJECT_ID('tempdb..#PcPlanXml') IS NOT NULL DROP TABLE #PcPlanXml
        CREATE TABLE #PcPlanXml
        (
            QuerySeq    int            NOT NULL,
            PlanHandle  varbinary(64)  NOT NULL,
            PlanXml     xml            NOT NULL,
            PRIMARY KEY (QuerySeq, PlanHandle)
        )
        WHILE EXISTS (SELECT 1 FROM #PcPlan)
        BEGIN
            SELECT TOP (1) @QuerySeq = QuerySeq, @PlanHandle = PlanHandle
              FROM #PcPlan
             ORDER BY QuerySeq, PlanHandle
            BEGIN TRY
                INSERT INTO #PcPlanXml (QuerySeq, PlanHandle, PlanXml)
                SELECT @QuerySeq, @PlanHandle, CONVERT(xml, qp.query_plan)
                  FROM sys.dm_exec_query_plan(@PlanHandle) AS qp
                 WHERE qp.query_plan IS NOT NULL
            END TRY
            BEGIN CATCH
                DELETE FROM #PcPlanXml WHERE QuerySeq = @QuerySeq AND PlanHandle = @PlanHandle
            END CATCH
            DELETE FROM #PcPlan WHERE QuerySeq = @QuerySeq AND PlanHandle = @PlanHandle
        END
        SET @Sql = N'
        ;WITH XMLNAMESPACES (DEFAULT ''http://schemas.microsoft.com/sqlserver/2004/07/showplan'')
        INSERT INTO #QsTables (QuerySeq, SchemaName, TableName)
        SELECT DISTINCT
            x.QuerySeq,
            SchemaName = REPLACE(REPLACE(ISNULL(n.value(''@Schema'', ''sysname''), N''dbo''), N''['', N''''), N'']'', N''''),
            TableName  = REPLACE(REPLACE(n.value(''@Table'', ''sysname''), N''['', N''''), N'']'', N'''')
          FROM #PcPlanXml AS x
         CROSS APPLY x.PlanXml.nodes(''//Object[@Table]'') AS t(n)
         WHERE n.value(''@Table'', ''sysname'') IS NOT NULL
           AND n.value(''@Table'', ''sysname'') NOT LIKE N''#%'''
        BEGIN TRY
            EXEC sys.sp_executesql @Sql
        END TRY
        BEGIN CATCH
            SET @Note = ISNULL(@Note + N' ', N'') + N'Plan cache plan XML could not be parsed: ' + ERROR_MESSAGE()
        END CATCH
    END
END
IF @ProcedureName IS NOT NULL
BEGIN
    INSERT INTO #ProcTables (SchemaName, TableName)
    SELECT DISTINCT t.SchemaName, t.TableName
      FROM #QsTables AS t
     INNER JOIN #QsQuery AS q
        ON q.QuerySeq = t.QuerySeq
     WHERE NOT EXISTS (SELECT 1 FROM #ProcTables AS p WHERE p.SchemaName = t.SchemaName AND p.TableName = t.TableName)
    DELETE st
      FROM #ScopeTables AS st
     WHERE NOT EXISTS (SELECT 1 FROM #ProcTables AS p WHERE p.SchemaName = st.SchemaName AND p.TableName = st.TableName)
END
IF @QueryId IS NOT NULL
BEGIN
    DELETE st
      FROM #ScopeTables AS st
     WHERE NOT EXISTS (SELECT 1 FROM #QsTables AS t WHERE t.SchemaName = st.SchemaName AND t.TableName = st.TableName)
END
IF @SchemaName IS NOT NULL OR @TableName IS NOT NULL
BEGIN
    DELETE t
      FROM #QsTables AS t
     WHERE NOT EXISTS (SELECT 1 FROM #ScopeTables AS st WHERE st.SchemaName = t.SchemaName AND st.TableName = t.TableName)
    DELETE q
      FROM #QsQuery AS q
     WHERE NOT EXISTS (SELECT 1 FROM #QsTables AS t WHERE t.QuerySeq = q.QuerySeq)
       AND @QueryId IS NULL
END
SET @Sql = N'
INSERT INTO #Stats
(
    ObjectId, StatsId, SchemaName, TableName, StatsName, LeadingColumn, LeadingType, IsIdentity,
    AutoCreated, UserCreated, NoRecompute, HasFilter, FilterDefinition, IsIncremental, HasPersistedSample,
    LastUpdated, StatsRows, RowsSampled, Steps, UnfilteredRows, ModificationCounter, PersistedSamplePercent,
    SamplePercent, PctModified, AutoUpdateThreshold, ThresholdPercent, IsHeap, TableRows
)
SELECT
    st.object_id,
    st.stats_id,
    sc.SchemaName,
    sc.TableName,
    st.name,
    c.name,
    TYPE_NAME(c.user_type_id),
    IsIdentity = ISNULL(c.is_identity, 0),
    st.auto_created,
    st.user_created,
    st.no_recompute,
    st.has_filter,
    st.filter_definition,
    st.is_incremental,
    HasPersistedSample = ISNULL(st.has_persisted_sample, 0),
    LastUpdated = CONVERT(datetime2(0), sp.last_updated),
    StatsRows = sp.rows,
    RowsSampled = sp.rows_sampled,
    Steps = sp.steps,
    UnfilteredRows = sp.unfiltered_rows,
    ModificationCounter = sp.modification_counter,
    PersistedSamplePercent = sp.persisted_sample_percent,
    SamplePercent = CASE WHEN sp.rows > 0 THEN CAST(sp.rows_sampled * 100.0 / sp.rows AS decimal(9, 2)) ELSE NULL END,
    PctModified = CASE WHEN sp.rows > 0 THEN CAST(sp.modification_counter * 100.0 / sp.rows AS decimal(18, 4)) ELSE NULL END,
    AutoUpdateThreshold = NULL,
    ThresholdPercent = NULL,
    sc.IsHeap,
    sc.RowCnt
  FROM #ScopeTables AS sc
 INNER JOIN ' + @QuotedDatabase + N'.sys.stats AS st
    ON st.object_id = sc.ObjectId
  LEFT JOIN ' + @QuotedDatabase + N'.sys.stats_columns AS stc
    ON stc.object_id = st.object_id
   AND stc.stats_id = st.stats_id
   AND stc.stats_column_id = 1
  LEFT JOIN ' + @QuotedDatabase + N'.sys.columns AS c
    ON c.object_id = stc.object_id
   AND c.column_id = stc.column_id
 OUTER APPLY ' + @QuotedDatabase + N'.sys.dm_db_stats_properties(st.object_id, st.stats_id) AS sp'
BEGIN TRY
    EXEC sys.sp_executesql @Sql
END TRY
BEGIN CATCH
    SET @CatchMessage = ERROR_MESSAGE()
    RAISERROR('Could not read statistics metadata from database ''%s'': %s', 16, 1, @Database, @CatchMessage)
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END CATCH
UPDATE #Stats
   SET AutoUpdateThreshold = CASE
                                 WHEN @CompatibilityLevel >= 130 THEN
                                     CASE
                                         WHEN ISNULL(StatsRows, 0) <= 0 THEN 500.0
                                         WHEN SQRT(1000.0 * StatsRows) < (500.0 + (0.20 * StatsRows)) THEN SQRT(1000.0 * StatsRows)
                                         ELSE 500.0 + (0.20 * StatsRows)
                                     END
                                 ELSE
                                     CASE WHEN ISNULL(StatsRows, 0) <= 500 THEN 500.0 ELSE 500.0 + (0.20 * StatsRows) END
                             END
UPDATE #Stats
   SET ThresholdPercent = CASE WHEN AutoUpdateThreshold > 0 THEN CAST(ModificationCounter * 100.0 / AutoUpdateThreshold AS decimal(18, 2)) ELSE NULL END
SET @Sql = N'
UPDATE s
   SET IndexForMax = i.name
  FROM #Stats AS s
 INNER JOIN ' + @QuotedDatabase + N'.sys.stats_columns AS stc
    ON stc.object_id = s.ObjectId
   AND stc.stats_id = s.StatsId
   AND stc.stats_column_id = 1
 INNER JOIN ' + @QuotedDatabase + N'.sys.index_columns AS ic
    ON ic.object_id = stc.object_id
   AND ic.column_id = stc.column_id
   AND ic.key_ordinal = 1
   AND ic.is_included_column = 0
 INNER JOIN ' + @QuotedDatabase + N'.sys.indexes AS i
    ON i.object_id = ic.object_id
   AND i.index_id = ic.index_id
 WHERE i.index_id > 0
   AND i.is_disabled = 0
   AND i.has_filter = 0
   AND s.IndexForMax IS NULL'
EXEC sys.sp_executesql @Sql
IF OBJECT_ID('tempdb..#HistNeed') IS NOT NULL DROP TABLE #HistNeed
CREATE TABLE #HistNeed (ObjectId int NOT NULL, StatsId int NOT NULL, PRIMARY KEY (ObjectId, StatsId))
INSERT INTO #HistNeed (ObjectId, StatsId)
SELECT s.ObjectId, s.StatsId
  FROM #Stats AS s
 WHERE s.StatsRows IS NOT NULL
   AND (
            @LevelNorm = 'detailed'
         OR @ScopeRestricted = 1
         OR s.LeadingType IN (N'date', N'datetime', N'datetime2', N'smalldatetime', N'datetimeoffset')
         OR s.IsIdentity = 1
         OR ISNULL(s.StatsRows, 0) >= 10000
         OR ISNULL(s.ModificationCounter, 0) > 0
         OR s.NoRecompute = 1
       )
SET @Sql = N'
UPDATE s
   SET HistogramLastKey     = CONVERT(nvarchar(200), h.range_high_key),
       HistogramKeyBaseType = CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')),
       MaxEqualRows         = x.MaxEqualRows,
       MaxStepPercent       = CASE WHEN s.StatsRows > 0 THEN CAST(x.MaxEqualRows * 100.0 / s.StatsRows AS decimal(9, 2)) ELSE NULL END,
       SkewRatio            = CASE WHEN x.AvgEqualRows > 0 THEN CAST(x.MaxEqualRows * 1.0 / x.AvgEqualRows AS decimal(18, 2)) ELSE NULL END
  FROM #Stats AS s
 INNER JOIN #HistNeed AS n
    ON n.ObjectId = s.ObjectId
   AND n.StatsId = s.StatsId
 CROSS APPLY
 (
     SELECT
         MaxEqualRows = MAX(hh.equal_rows),
         AvgEqualRows = AVG(CONVERT(float, ISNULL(hh.equal_rows, 0))),
         MaxStep      = MAX(hh.step_number)
       FROM ' + @QuotedDatabase + N'.sys.dm_db_stats_histogram(s.ObjectId, s.StatsId) AS hh
 ) AS x
 CROSS APPLY
 (
     SELECT TOP (1) hh.range_high_key
       FROM ' + @QuotedDatabase + N'.sys.dm_db_stats_histogram(s.ObjectId, s.StatsId) AS hh
      ORDER BY hh.step_number DESC
 ) AS h'
BEGIN TRY
    EXEC sys.sp_executesql @Sql
    SET @HistogramReadable = 1
END TRY
BEGIN CATCH
    SET @HistogramReadable = 0
    SET @HistogramError = ERROR_MESSAGE()
    SET @Note = ISNULL(@Note + N' ', N'') + N'Histogram DMV was not readable (needs SELECT on the table or membership in db_owner/db_ddladmin). Ascending-key and skew checks that need the histogram were skipped. ' + @HistogramError
END CATCH
IF @HistogramReadable = 1
BEGIN
    SET @Sql = N'
    UPDATE s
       SET HistogramLastKeyDate = CASE WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''date'', ''datetime'', ''datetime2'', ''smalldatetime'', ''datetimeoffset'') THEN CONVERT(datetime2(7), h.range_high_key) ELSE NULL END,
           HistogramLastKeyNum  = CASE
                                      WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''tinyint'', ''smallint'', ''int'', ''bigint'', ''decimal'', ''numeric'', ''money'', ''smallmoney'') THEN CONVERT(decimal(38, 10), h.range_high_key)
                                      WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''float'', ''real'') THEN CASE WHEN CONVERT(float, h.range_high_key) = CONVERT(float, h.range_high_key) AND CONVERT(float, h.range_high_key) < 9.999999999999999e27 AND CONVERT(float, h.range_high_key) > -9.999999999999999e27 THEN CONVERT(decimal(38, 10), CONVERT(float, h.range_high_key)) ELSE NULL END
                                      ELSE NULL
                                  END,
           HistogramLastKey = CASE WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''date'', ''datetime'', ''datetime2'', ''smalldatetime'', ''datetimeoffset'') THEN CONVERT(nvarchar(30), CONVERT(datetime2(7), h.range_high_key), 126) ELSE s.HistogramLastKey END
      FROM #Stats AS s
     CROSS APPLY (
            SELECT TOP (1) hh.range_high_key
              FROM ' + @QuotedDatabase + N'.sys.dm_db_stats_histogram(s.ObjectId, s.StatsId) AS hh
             ORDER BY hh.step_number DESC
     ) AS h
     WHERE s.HistogramLastKey IS NOT NULL'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql
    END TRY
    BEGIN CATCH
        SET @Note = ISNULL(@Note + N' ', N'') + N'Set-based histogram key conversion failed; retrying one statistic at a time. ' + ERROR_MESSAGE()
        IF OBJECT_ID('tempdb..#HistConv') IS NOT NULL DROP TABLE #HistConv
        CREATE TABLE #HistConv (ObjectId int NOT NULL, StatsId int NOT NULL, PRIMARY KEY (ObjectId, StatsId))
        INSERT INTO #HistConv (ObjectId, StatsId)
        SELECT ObjectId, StatsId FROM #Stats WHERE HistogramLastKey IS NOT NULL
        SELECT @CheckId = 1, @CheckMaxId = COUNT(*) FROM #HistConv
        WHILE @CheckId <= ISNULL(@CheckMaxId, 0)
        BEGIN
            SELECT @WorkObjectId = ObjectId, @WorkStatsId = StatsId
              FROM (SELECT ObjectId, StatsId, RowNum = ROW_NUMBER() OVER (ORDER BY ObjectId, StatsId) FROM #HistConv) AS x
             WHERE RowNum = @CheckId
            BEGIN TRY
                SET @Sql = N'
                UPDATE s
                   SET HistogramLastKeyDate = CASE WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''date'', ''datetime'', ''datetime2'', ''smalldatetime'', ''datetimeoffset'') THEN CONVERT(datetime2(7), h.range_high_key) ELSE NULL END,
                       HistogramLastKeyNum  = CASE
                                                  WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''tinyint'', ''smallint'', ''int'', ''bigint'', ''decimal'', ''numeric'', ''money'', ''smallmoney'') THEN CONVERT(decimal(38, 10), h.range_high_key)
                                                  WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''float'', ''real'') THEN CASE WHEN CONVERT(float, h.range_high_key) = CONVERT(float, h.range_high_key) AND CONVERT(float, h.range_high_key) < 9.999999999999999e27 AND CONVERT(float, h.range_high_key) > -9.999999999999999e27 THEN CONVERT(decimal(38, 10), CONVERT(float, h.range_high_key)) ELSE NULL END
                                                  ELSE NULL
                                              END,
                       HistogramLastKey = CASE WHEN CONVERT(varchar(30), SQL_VARIANT_PROPERTY(h.range_high_key, ''BaseType'')) IN (''date'', ''datetime'', ''datetime2'', ''smalldatetime'', ''datetimeoffset'') THEN CONVERT(nvarchar(30), CONVERT(datetime2(7), h.range_high_key), 126) ELSE s.HistogramLastKey END
                  FROM #Stats AS s
                 CROSS APPLY (
                        SELECT TOP (1) hh.range_high_key
                          FROM ' + @QuotedDatabase + N'.sys.dm_db_stats_histogram(s.ObjectId, s.StatsId) AS hh
                         ORDER BY hh.step_number DESC
                 ) AS h
                 WHERE s.ObjectId = @WorkObjectId
                   AND s.StatsId = @WorkStatsId'
                EXEC sys.sp_executesql @Sql, N'@WorkObjectId int, @WorkStatsId int', @WorkObjectId = @WorkObjectId, @WorkStatsId = @WorkStatsId
            END TRY
            BEGIN CATCH
                SET @Note = ISNULL(@Note + N' ', N'') + N'Histogram key conversion skipped for object_id ' + CAST(@WorkObjectId AS nvarchar(20)) + N' stats_id ' + CAST(@WorkStatsId AS nvarchar(20)) + N': ' + ERROR_MESSAGE()
            END CATCH
            SET @CheckId = @CheckId + 1
        END
    END CATCH
    UPDATE s
       SET CurrentMaxValue  = CONVERT(nvarchar(200), IDENT_CURRENT(@QuotedDatabase + N'.' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName))),
           CurrentMaxSource = 'IDENT_CURRENT'
      FROM #Stats AS s
     WHERE s.IsIdentity = 1
       AND s.LeadingColumn IS NOT NULL
    IF OBJECT_ID('tempdb..#IdentNeed') IS NOT NULL DROP TABLE #IdentNeed
    CREATE TABLE #IdentNeed
    (
        CheckId             int            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        ObjectId            int            NOT NULL,
        StatsId             int            NOT NULL,
        CurrentMaxValue     nvarchar(200)  NULL,
        HistogramLastKeyNum decimal(38, 10) NOT NULL
    )
    INSERT INTO #IdentNeed (ObjectId, StatsId, CurrentMaxValue, HistogramLastKeyNum)
    SELECT s.ObjectId, s.StatsId, s.CurrentMaxValue, s.HistogramLastKeyNum
      FROM #Stats AS s
     WHERE s.HistogramLastKeyNum IS NOT NULL
       AND s.CurrentMaxSource = 'IDENT_CURRENT'
    SELECT @CheckId = MIN(CheckId), @CheckMaxId = MAX(CheckId) FROM #IdentNeed
    WHILE @CheckId IS NOT NULL AND @CheckId <= ISNULL(@CheckMaxId, 0)
    BEGIN
        SELECT @WorkObjectId = ObjectId, @WorkStatsId = StatsId, @MaxOut = LEFT(CurrentMaxValue, 100)
          FROM #IdentNeed
         WHERE CheckId = @CheckId
        BEGIN TRY
            SET @ConvNum = CONVERT(decimal(38, 10), @MaxOut)
            IF @ConvNum IS NOT NULL
                UPDATE #Stats
                   SET AscendingBeyond = CASE WHEN @ConvNum > HistogramLastKeyNum THEN 1 ELSE 0 END
                 WHERE ObjectId = @WorkObjectId AND StatsId = @WorkStatsId
        END TRY
        BEGIN CATCH
            SET @ConvNum = NULL
        END CATCH
        SET @CheckId = @CheckId + 1
    END
END
IF @CheckAscendingKey = 1 AND @HistogramReadable = 1
BEGIN
    IF OBJECT_ID('tempdb..#AscSeek') IS NOT NULL DROP TABLE #AscSeek
    CREATE TABLE #AscSeek
    (
        CheckId    int     NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        ObjectId   int     NOT NULL,
        StatsId    int     NOT NULL,
        SchemaName sysname NOT NULL,
        TableName  sysname NOT NULL,
        ColumnName sysname NOT NULL,
        IndexName  sysname NOT NULL
    )
    INSERT INTO #AscSeek (ObjectId, StatsId, SchemaName, TableName, ColumnName, IndexName)
    SELECT TOP (@AscCheckLimit)
        s.ObjectId, s.StatsId, s.SchemaName, s.TableName, s.LeadingColumn, s.IndexForMax
      FROM #Stats AS s
     WHERE s.IndexForMax IS NOT NULL
       AND s.LeadingColumn IS NOT NULL
       AND (
                s.LeadingType IN (N'date', N'datetime', N'datetime2', N'smalldatetime', N'datetimeoffset')
             OR s.IsIdentity = 1
             OR (s.LeadingType IN (N'tinyint', N'smallint', N'int', N'bigint', N'decimal', N'numeric') AND s.IndexForMax IS NOT NULL)
           )
       AND (
                @ScopeRestricted = 1
             OR ISNULL(s.ModificationCounter, 0) > 0
             OR s.LastUpdated < DATEADD(day, -2, SYSDATETIME())
             OR s.IsIdentity = 1
             OR s.LeadingType IN (N'date', N'datetime', N'datetime2', N'smalldatetime', N'datetimeoffset')
           )
     ORDER BY s.ModificationCounter DESC, s.StatsRows DESC
    SELECT @CheckId = MIN(CheckId), @CheckMaxId = MAX(CheckId) FROM #AscSeek
    WHILE @CheckId IS NOT NULL AND @CheckId <= ISNULL(@CheckMaxId, 0)
    BEGIN
        SELECT
            @WorkObjectId = ObjectId,
            @WorkStatsId  = StatsId,
            @WorkSchema   = SchemaName,
            @WorkTable    = TableName,
            @WorkColumn   = ColumnName,
            @WorkIndex    = IndexName
          FROM #AscSeek
         WHERE CheckId = @CheckId
        SET @MaxOut = NULL
        SET @MaxSql = N'SELECT TOP (1) @MaxOut = CONVERT(nvarchar(100), t.' + QUOTENAME(@WorkColumn) + N', 126) FROM ' + @QuotedDatabase + N'.' + QUOTENAME(@WorkSchema) + N'.' + QUOTENAME(@WorkTable) + N' AS t WITH (NOLOCK, INDEX(' + QUOTENAME(@WorkIndex) + N')) WHERE t.' + QUOTENAME(@WorkColumn) + N' IS NOT NULL ORDER BY t.' + QUOTENAME(@WorkColumn) + N' DESC'
        BEGIN TRY
            EXEC sys.sp_executesql @MaxSql, N'@MaxOut nvarchar(100) OUTPUT', @MaxOut = @MaxOut OUTPUT
            SET @AscChecks = @AscChecks + 1
            SET @ConvDate = NULL
            SET @ConvNum = NULL
            BEGIN TRY
                SET @ConvDate = CONVERT(datetime2(7), @MaxOut, 126)
            END TRY
            BEGIN CATCH
                SET @ConvDate = NULL
            END CATCH
            BEGIN TRY
                SET @ConvNum = CONVERT(decimal(38, 10), @MaxOut)
            END TRY
            BEGIN CATCH
                SET @ConvNum = NULL
            END CATCH
            UPDATE #Stats
               SET CurrentMaxValue  = @MaxOut,
                   CurrentMaxSource = 'INDEX_SEEK',
                   AscendingBeyond  = CASE
                                          WHEN HistogramLastKeyDate IS NOT NULL AND @ConvDate > HistogramLastKeyDate THEN 1
                                          WHEN HistogramLastKeyNum IS NOT NULL AND @ConvNum > HistogramLastKeyNum THEN 1
                                          ELSE 0
                                      END,
                   AscendingUnconfirmed = 0
             WHERE ObjectId = @WorkObjectId
               AND StatsId = @WorkStatsId
        END TRY
        BEGIN CATCH
            SET @Note = ISNULL(@Note + N' ', N'') + N'Ascending-key seek skipped for ' + QUOTENAME(@WorkSchema) + N'.' + QUOTENAME(@WorkTable) + N'.' + QUOTENAME(@WorkColumn) + N': ' + ERROR_MESSAGE()
        END CATCH
        SET @CheckId = @CheckId + 1
    END
END
IF @HistogramReadable = 1
    UPDATE s
       SET AscendingUnconfirmed = 1
      FROM #Stats AS s
     WHERE s.AscendingBeyond = 0
       AND ISNULL(s.CurrentMaxSource, '') <> 'INDEX_SEEK'
       AND NOT (s.IsIdentity = 1 AND s.CurrentMaxSource = 'IDENT_CURRENT' AND s.HistogramLastKeyNum IS NOT NULL)
       AND (
                s.LeadingType IN (N'date', N'datetime', N'datetime2', N'smalldatetime', N'datetimeoffset')
             OR s.IsIdentity = 1
           )
       AND (s.HistogramLastKeyDate IS NOT NULL OR s.HistogramLastKeyNum IS NOT NULL OR s.HistogramLastKey IS NOT NULL)
IF @AutoCreateStats = 0
    INSERT INTO #Findings (SeverityRank, Severity, Score, FindingType, Detail, Recommendation, UpdateStatisticsSql)
    VALUES (1, 'Critical', 3000, 'AUTO_CREATE_STATS_OFF',
            N'AUTO_CREATE_STATISTICS is OFF. The optimizer cannot create missing single-column statistics, so new predicates compile with guesses.',
            N'ALTER DATABASE ' + @QuotedDatabase + N' SET AUTO_CREATE_STATISTICS ON;',
            NULL)
IF @AutoUpdateStats = 0
    INSERT INTO #Findings (SeverityRank, Severity, Score, FindingType, Detail, Recommendation, UpdateStatisticsSql)
    VALUES (1, 'Critical', 3100, 'AUTO_UPDATE_STATS_OFF',
            N'AUTO_UPDATE_STATISTICS is OFF. After the batch job updates statistics, later modifications never refresh them, which matches a report that is fast after the job and slow a few days later.',
            N'ALTER DATABASE ' + @QuotedDatabase + N' SET AUTO_UPDATE_STATISTICS ON; keep a targeted UPDATE STATISTICS job for large tables after loads.',
            NULL)
IF @AutoUpdateStatsAsync = 1
    INSERT INTO #Findings (SeverityRank, Severity, Score, FindingType, Detail, Recommendation, UpdateStatisticsSql)
    VALUES (4, 'Low', 100, 'AUTO_UPDATE_STATS_ASYNC',
            N'AUTO_UPDATE_STATISTICS_ASYNC is ON. Compiles proceed with stale statistics while the update runs, so the same report can be fast or slow depending on timing.',
            N'Keep ASYNC if compile waits are worse than occasional stale plans. For the flipping report, update the critical statistics in the batch job and consider RECOMPILE or a plan guide only after measuring.',
            NULL)
IF @CompatibilityLevel < 130
    INSERT INTO #Findings (SeverityRank, Severity, Score, FindingType, Detail, Recommendation, UpdateStatisticsSql)
    VALUES (3, 'Medium', 400, 'LEGACY_STATS_THRESHOLD',
            N'Compatibility level ' + CAST(@CompatibilityLevel AS nvarchar(10)) + N' uses the legacy auto-update threshold of 500 + 20% of rows. Large tables stay stale far longer than on level 130+.',
            N'Evaluate raising compatibility level to 130 or higher after testing. Until then, update large-table statistics on a schedule; do not wait for auto-update.',
            NULL)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    1, 'Critical', 2500 + ISNULL(s.ModificationCounter, 0), 'NORECOMPUTE',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Statistics were created or updated WITH NORECOMPUTE. Auto-update will not refresh them. Mods=' + CAST(ISNULL(s.ModificationCounter, 0) AS nvarchar(20)) + N', last_updated=' + ISNULL(CONVERT(nvarchar(19), s.LastUpdated, 120), N'NULL') + N'.',
    N'If NORECOMPUTE was unintentional, update without that option so auto-update can resume. If it was intentional, the batch job must refresh this statistic after loads.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.NoRecompute = 1
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault OR ISNULL(s.ModificationCounter, 0) > 0)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    1, 'Critical', 2400 + ISNULL(s.ThresholdPercent, 0), 'PAST_AUTO_UPDATE_THRESHOLD',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Modification counter ' + CAST(ISNULL(s.ModificationCounter, 0) AS nvarchar(20)) + N' is at or past the auto-update threshold of ' + CAST(CAST(s.AutoUpdateThreshold AS bigint) AS nvarchar(20)) + N' (' + CAST(ISNULL(s.ThresholdPercent, 0) AS nvarchar(20)) + N'% of threshold). Auto-update has not refreshed this statistic yet, or AUTO_UPDATE_STATISTICS is off / NORECOMPUTE is on.',
    N'Update this statistic now. If the report is parameter-sensitive, FULLSCAN the leading statistic used by the predicate. Confirm AUTO_UPDATE_STATISTICS is ON and NORECOMPUTE is OFF.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE ISNULL(s.ModificationCounter, 0) >= ISNULL(s.AutoUpdateThreshold, 500)
   AND ISNULL(s.AutoUpdateThreshold, 0) > 0
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    1, 'Critical',
    2200 + ISNULL(s.ModificationCounter, 0) / 100.0,
    'ASCENDING_KEY',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Confirmed ascending key on ' + ISNULL(s.LeadingColumn, N'?') + N'. Histogram last step=' + ISNULL(s.HistogramLastKey, N'NULL') + N', current max=' + ISNULL(s.CurrentMaxValue, N'NULL') + N' (' + ISNULL(s.CurrentMaxSource, N'probe') + N'). New rows beyond the last step are often estimated as 1 row, which matches a report that degrades over a few days after a stats update.',
    N'Update this statistic after loads and consider a nightly or more frequent refresh for this ascending key. FULLSCAN is preferred. A filtered statistic on recent dates can help if the report always reads the newest slice. Do not rely on auto-update alone for this pattern.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.AscendingBeyond = 1
   AND s.CurrentMaxSource IN ('INDEX_SEEK', 'IDENT_CURRENT')
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    4, 'Low', 300 + ISNULL(s.ModificationCounter, 0) / 100.0, 'ASCENDING_KEY_UNCONFIRMED',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Unconfirmed ascending-key candidate on ' + ISNULL(s.LeadingColumn, N'?') + N'. Histogram last step=' + ISNULL(s.HistogramLastKey, N'NULL') + N'. Current max was not probed, so this is not treated as a confirmed out-of-range key.',
    N'If this column is filtered by the slow report, confirm the current max with a single-row index seek or enable @CheckAscendingKey, then update the statistic if the max is beyond the last histogram step.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.AscendingUnconfirmed = 1
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    2, 'High', 1800 + ISNULL(s.ThresholdPercent, 0), 'NEAR_AUTO_UPDATE_THRESHOLD',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Modification counter is at ' + CAST(ISNULL(s.ThresholdPercent, 0) AS nvarchar(20)) + N'% of the auto-update threshold (' + CAST(ISNULL(s.ModificationCounter, 0) AS nvarchar(20)) + N' of ' + CAST(CAST(s.AutoUpdateThreshold AS bigint) AS nvarchar(20)) + N'). The statistic is changing quickly and will go stale again soon after the batch job.',
    N'Add this statistic to the post-load update list. If the table is large, persist a higher sample rate so the next auto-update does not rebuild from a tiny default sample.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN, PERSIST_SAMPLE_PERCENT = ON;'
  FROM #Stats AS s
 WHERE ISNULL(s.ThresholdPercent, 0) >= 70
   AND ISNULL(s.ModificationCounter, 0) < ISNULL(s.AutoUpdateThreshold, 500)
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    2, 'High', 1600 + ISNULL(100.0 - s.SamplePercent, 0), 'LOW_SAMPLE',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Sample rate is ' + CAST(ISNULL(s.SamplePercent, 0) AS nvarchar(20)) + N'% (' + CAST(ISNULL(s.RowsSampled, 0) AS nvarchar(20)) + N' of ' + CAST(ISNULL(s.StatsRows, 0) AS nvarchar(20)) + N' rows). Default sampling shrinks as the table grows, so a large table can keep a histogram built from a small sample after the batch job.',
    N'Rebuild with FULLSCAN if the table can afford it, or SAMPLE 30 PERCENT or higher and persist that rate so later auto-updates do not drop back to the default sample.',
    CASE
        WHEN ISNULL(s.StatsRows, 0) <= 20000000
            THEN N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN, PERSIST_SAMPLE_PERCENT = ON;'
        ELSE N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH SAMPLE 30 PERCENT, PERSIST_SAMPLE_PERCENT = ON;'
    END
  FROM #Stats AS s
 WHERE ISNULL(s.StatsRows, 0) >= 100000
   AND (
            (ISNULL(s.StatsRows, 0) >= 1000000 AND ISNULL(s.SamplePercent, 100) < 20.0)
         OR (ISNULL(s.StatsRows, 0) >= 100000 AND ISNULL(s.SamplePercent, 100) < 5.0)
         OR (ISNULL(s.StatsRows, 0) >= 10000000 AND ISNULL(s.RowsSampled, 0) < 100000)
         OR (s.HasPersistedSample = 1 AND ISNULL(s.PersistedSamplePercent, 100) > 0 AND s.PersistedSamplePercent < 10.0 AND ISNULL(s.StatsRows, 0) >= 1000000)
       )
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    2, 'High', 1500 + ISNULL(s.MaxStepPercent, 0), 'HISTOGRAM_SKEW',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Histogram is skewed: the hottest step holds ' + CAST(ISNULL(s.MaxEqualRows, 0) AS nvarchar(20)) + N' rows (' + CAST(ISNULL(s.MaxStepPercent, 0) AS nvarchar(20)) + N'% of the statistic, skew ratio ' + CAST(ISNULL(s.SkewRatio, 0) AS nvarchar(20)) + N'). Parameter-sensitive plans are likely if the report sniffs a rare value or the hot value.',
    N'Update the statistic with FULLSCAN so the histogram is current. If the report still flips, inspect the sniffed parameter and consider OPTIMIZE FOR, recompile on that statement, or a filtered statistic for the hot subset. Do not add a blanket RECOMPILE without measuring.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.MaxEqualRows IS NOT NULL
   AND ISNULL(s.StatsRows, 0) >= 1000
   AND (
            ISNULL(s.MaxStepPercent, 0) >= 20.0
         OR (ISNULL(s.SkewRatio, 0) >= 25.0 AND ISNULL(s.MaxEqualRows, 0) >= 1000)
       )
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    3, 'Medium', 900 + DATEDIFF(day, ISNULL(s.LastUpdated, '20000101'), SYSDATETIME()), 'STALE_STATS',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Statistics last updated ' + ISNULL(CONVERT(nvarchar(19), s.LastUpdated, 120), N'never') + N' with ' + CAST(ISNULL(s.ModificationCounter, 0) AS nvarchar(20)) + N' modifications (' + CAST(ISNULL(s.PctModified, 0) AS nvarchar(20)) + N'% of rows). Age plus modifications is enough to drift a plan even before the auto-update threshold.',
    N'Update this statistic if the table feeds the slow report. Prefer FULLSCAN on the predicate columns the report filters.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE (
            s.LastUpdated IS NULL
         OR (s.LastUpdated < DATEADD(day, -7, SYSDATETIME()) AND ISNULL(s.ModificationCounter, 0) > 0)
       )
   AND (@ScopeRestricted = 1 OR ISNULL(s.TableRows, 0) >= @MinRowsDefault)
   AND NOT EXISTS (
            SELECT 1
              FROM #Findings AS f
             WHERE f.SchemaName = s.SchemaName
               AND f.TableName = s.TableName
               AND f.StatsName = s.StatsName
               AND f.FindingType IN ('PAST_AUTO_UPDATE_THRESHOLD', 'NORECOMPUTE', 'ASCENDING_KEY')
       )
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
    LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
    NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    3, 'Medium', 800, 'FILTERED_STATS',
    s.SchemaName, s.TableName, s.StatsName, s.LeadingColumn,
    s.LastUpdated, s.StatsRows, s.ModificationCounter, s.PctModified, s.SamplePercent, s.AutoUpdateThreshold, s.ThresholdPercent,
    s.NoRecompute, s.HistogramLastKey, s.CurrentMaxValue,
    N'Filtered statistic ' + ISNULL(s.FilterDefinition, N'') + N' is stale or lightly sampled. Filtered stats help a report that always uses the same predicate, but only while they stay current.',
    N'Update the filtered statistic with FULLSCAN after loads. Confirm the report predicate still matches the filter; a mismatch makes the optimizer ignore it.',
    N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.HasFilter = 1
   AND (
            s.LastUpdated IS NULL
         OR s.LastUpdated < DATEADD(day, -3, SYSDATETIME())
         OR ISNULL(s.ModificationCounter, 0) > 0
         OR ISNULL(s.SamplePercent, 100) < 20.0
       )
   AND (@ScopeRestricted = 1 OR ISNULL(s.StatsRows, 0) >= 100)
INSERT INTO #Findings
(
    SeverityRank, Severity, Score, FindingType, SchemaName, TableName, Detail, Recommendation, UpdateStatisticsSql
)
SELECT
    3, 'Medium', 700, 'NO_STATISTICS',
    sc.SchemaName, sc.TableName,
    N'User table has ' + CAST(sc.RowCnt AS nvarchar(20)) + N' rows and no statistics objects. Predicates on this table compile with guessed cardinality.',
    N'Create statistics on the columns the report filters, or turn AUTO_CREATE_STATISTICS ON and run the report once so the optimizer can create them.',
    N'CREATE STATISTICS [_WA_manual_' + sc.TableName + N'] ON ' + QUOTENAME(sc.SchemaName) + N'.' + QUOTENAME(sc.TableName) + N' (' + N'<leading_predicate_column>' + N') WITH FULLSCAN;'
  FROM #ScopeTables AS sc
 WHERE sc.RowCnt >= CASE WHEN @ScopeRestricted = 1 THEN 1 ELSE @MinRowsDefault END
   AND NOT EXISTS (SELECT 1 FROM #Stats AS s WHERE s.ObjectId = sc.ObjectId)
IF @LevelNorm = 'detailed'
    INSERT INTO #Findings
    (
        SeverityRank, Severity, Score, FindingType, SchemaName, TableName, Detail, Recommendation, UpdateStatisticsSql
    )
    SELECT
        4, 'Low', 200, 'HEAP_TABLE',
        sc.SchemaName, sc.TableName,
        N'Heap with ' + CAST(sc.RowCnt AS nvarchar(20)) + N' rows. forwarded records and missing clustering keys do not replace statistics, but a heap plus stale stats often shows up as unstable report plans.',
        N'Review whether a clustered index is warranted. Keep statistics current on the predicate columns either way.',
        NULL
      FROM #ScopeTables AS sc
     WHERE sc.IsHeap = 1
       AND sc.RowCnt >= CASE WHEN @ScopeRestricted = 1 THEN 1 ELSE 10000 END
IF EXISTS (SELECT 1 FROM #QsQuery)
    INSERT INTO #Findings
    (
        SeverityRank, Severity, Score, FindingType, SchemaName, TableName, StatsName, LeadingColumn,
        LastUpdated, StatsRows, ModificationCounter, PctModified, SamplePercent, AutoUpdateThreshold, ThresholdPercent,
        NoRecompute, HistogramLastKey, CurrentMaxValue, Detail, Recommendation, UpdateStatisticsSql
    )
    SELECT
        2, 'High', 1700 + ISNULL(q.DurationFlipRatio, 0), 'QUERY_FLIP',
        t.SchemaName, t.TableName, NULL, NULL,
        NULL, NULL, NULL, NULL, NULL, NULL, NULL,
        NULL, NULL, NULL,
        N'Source=' + q.QuerySource + N'. Query ' + ISNULL(CAST(q.QueryID AS nvarchar(20)), ISNULL(q.QueryHash, N'?')) + N' (' + ISNULL(q.ObjectName, N'<ad hoc>') + N') ran between ' + CAST(ISNULL(q.FastAvgDurationSeconds, q.MinDurationSeconds) AS nvarchar(30)) + N' s and ' + CAST(ISNULL(q.SlowAvgDurationSeconds, q.MaxDurationSeconds) AS nvarchar(30)) + N' s (ratio ' + CAST(ISNULL(q.DurationFlipRatio, 0) AS nvarchar(20)) + N'). Table ' + QUOTENAME(t.SchemaName) + N'.' + QUOTENAME(t.TableName) + N' is in the plan. Related statistics findings on this table: ' + CAST((SELECT COUNT(*) FROM #Findings AS f WHERE f.SchemaName = t.SchemaName AND f.TableName = t.TableName) AS nvarchar(20)) + N'.',
        N'Update the statistics on this table that support the report predicates, then compare the fast and slow plans. If the slow plan returns after the next load, schedule this UPDATE STATISTICS in the batch job.',
        N'UPDATE STATISTICS ' + QUOTENAME(t.SchemaName) + N'.' + QUOTENAME(t.TableName) + N' WITH FULLSCAN;'
      FROM #QsQuery AS q
     INNER JOIN #QsTables AS t
        ON t.QuerySeq = q.QuerySeq
     WHERE EXISTS (SELECT 1 FROM #ScopeTables AS sc WHERE sc.SchemaName = t.SchemaName AND sc.TableName = t.TableName)
SELECT @FindingCount = COUNT(*) FROM #Findings
SELECT @StatsCount = COUNT(*) FROM #Stats
SELECT @TableCount = COUNT(*) FROM #ScopeTables
SET @ElapsedSeconds = CAST(DATEDIFF(millisecond, @StartedAt, SYSDATETIME()) / 1000.0 AS decimal(18, 3))
SELECT
    ReportSection              = CONVERT(varchar(40), 'SETTINGS'),
    DatabaseName               = @Database,
    CompatibilityLevel         = @CompatibilityLevel,
    AutoCreateStatistics       = @AutoCreateStats,
    AutoCreateStatsIncremental = @AutoCreateStatsInc,
    AutoUpdateStatistics       = @AutoUpdateStats,
    AutoUpdateStatisticsAsync  = @AutoUpdateStatsAsync,
    AutoUpdateThresholdRule    = CASE WHEN @CompatibilityLevel >= 130 THEN N'MIN(500 + 20% of rows, SQRT(1000 * rows))' ELSE N'500 + 20% of rows (legacy)' END,
    QueryStoreOn               = @IsQueryStoreOn,
    QueryStoreState            = @QueryStoreState,
    QuerySourceRequested       = @QuerySourceNorm,
    QuerySourceUsed            = @ActiveQuerySource,
    HistogramReadable          = @HistogramReadable,
    SchemaFilter               = @SchemaName,
    TableFilter                = @TableName,
    ProcedureFilter            = @ProcedureName,
    QueryIdFilter              = @QueryId,
    Days                       = @Days,
    Level                      = @LevelNorm,
    TopN                       = @TopN,
    CheckAscendingKey          = @CheckAscendingKey,
    TablesInScope              = @TableCount,
    StatisticsInScope          = @StatsCount,
    AscendingKeySeeks          = @AscChecks,
    FindingCount               = @FindingCount,
    ElapsedSeconds             = @ElapsedSeconds,
    Notes                      = @Note
SELECT
    ReportSection = CONVERT(varchar(40), 'SUMMARY'),
    FindingType,
    Severity,
    FindingCount  = COUNT(*),
    ElapsedSeconds = @ElapsedSeconds
  FROM #Findings
 GROUP BY FindingType, Severity
 ORDER BY MIN(SeverityRank), FindingType
IF NOT EXISTS (SELECT 1 FROM #Findings)
    SELECT
        ReportSection = CONVERT(varchar(40), 'SUMMARY'),
        FindingType   = CONVERT(varchar(40), 'NONE'),
        Severity      = CONVERT(varchar(10), 'Low'),
        FindingCount  = 0,
        ElapsedSeconds = @ElapsedSeconds
SELECT TOP (@TopN)
    ReportSection         = CONVERT(varchar(40), 'FINDINGS'),
    RankOrder             = ROW_NUMBER() OVER (ORDER BY f.SeverityRank, f.Score DESC, f.FindingId),
    f.Severity,
    f.FindingType,
    f.SchemaName,
    f.TableName,
    f.StatsName,
    f.LeadingColumn,
    f.LastUpdated,
    Rows                  = f.StatsRows,
    f.ModificationCounter,
    f.PctModified,
    f.SamplePercent,
    f.AutoUpdateThreshold,
    f.ThresholdPercent,
    f.NoRecompute,
    f.HistogramLastKey,
    f.CurrentMaxValue,
    f.Detail,
    f.Recommendation,
    f.UpdateStatisticsSql
  FROM #Findings AS f
 ORDER BY f.SeverityRank, f.Score DESC, f.FindingId
IF @ActiveQuerySource = 'none' OR NOT EXISTS (SELECT 1 FROM #QsQuery)
    SELECT
        ReportSection              = CONVERT(varchar(40), 'QUERY_PERF'),
        QuerySource                = @ActiveQuerySource,
        QueryID                    = CONVERT(bigint, NULL),
        QueryHash                  = CONVERT(varchar(20), NULL),
        ObjectName                 = CONVERT(nvarchar(500), NULL),
        PlanCount                  = CONVERT(int, NULL),
        Executions                 = CONVERT(bigint, NULL),
        FastPlanId                 = CONVERT(bigint, NULL),
        SlowPlanId                 = CONVERT(bigint, NULL),
        FastAvgDurationSeconds     = CONVERT(decimal(18, 6), NULL),
        SlowAvgDurationSeconds     = CONVERT(decimal(18, 6), NULL),
        MinDurationSeconds         = CONVERT(decimal(18, 6), NULL),
        MaxDurationSeconds         = CONVERT(decimal(18, 6), NULL),
        DurationFlipRatio          = CONVERT(decimal(18, 2), NULL),
        BaselineAvgDurationSeconds = CONVERT(decimal(18, 4), NULL),
        RecentAvgDurationSeconds   = CONVERT(decimal(18, 4), NULL),
        TablesTouched              = CONVERT(nvarchar(1000), NULL),
        RelatedStatsFindings       = CONVERT(int, NULL),
        QueryTextShort             = CONVERT(nvarchar(400), NULL),
        Notes                      = CASE
                                         WHEN @ActiveQuerySource = 'none' THEN N'Query analysis was skipped. Statistics findings above still apply.'
                                         WHEN @ActiveQuerySource = 'plancache' THEN N'Plan cache source. No cached queries for this database met the expensive, multi-plan, or min/max duration thresholds. The plan cache only covers plans currently cached.'
                                         ELSE N'Query Store is ' + @QueryStoreState + N'. No queries in the last ' + CAST(@Days AS nvarchar(10)) + N' day(s) met the flip or regression thresholds (plan duration ratio 4x, min/max 10x, or recent/baseline 2x).'
                                     END
ELSE
    SELECT
        ReportSection              = CONVERT(varchar(40), 'QUERY_PERF'),
        q.QuerySource,
        q.QueryID,
        q.QueryHash,
        q.ObjectName,
        q.PlanCount,
        q.Executions,
        q.FastPlanId,
        q.SlowPlanId,
        q.FastAvgDurationSeconds,
        q.SlowAvgDurationSeconds,
        q.MinDurationSeconds,
        q.MaxDurationSeconds,
        q.DurationFlipRatio,
        q.BaselineAvgDurationSeconds,
        q.RecentAvgDurationSeconds,
        TablesTouched              = STUFF((SELECT N', ' + QUOTENAME(t.SchemaName) + N'.' + QUOTENAME(t.TableName) FROM #QsTables AS t WHERE t.QuerySeq = q.QuerySeq ORDER BY t.SchemaName, t.TableName FOR XML PATH(''), TYPE).value('.', 'nvarchar(1000)'), 1, 2, N''),
        RelatedStatsFindings       = (SELECT COUNT(*) FROM #Findings AS f INNER JOIN #QsTables AS t ON t.SchemaName = f.SchemaName AND t.TableName = f.TableName WHERE t.QuerySeq = q.QuerySeq),
        q.QueryTextShort,
        Notes                      = CASE WHEN q.QuerySource = 'plancache' THEN N'Plan cache only covers plans currently cached.' ELSE CONVERT(nvarchar(1000), NULL) END
      FROM #QsQuery AS q
     ORDER BY q.DurationFlipRatio DESC, q.Executions DESC, q.QuerySeq
IF @LevelNorm <> 'detailed'
BEGIN
    SET LOCK_TIMEOUT -1
    SET DEADLOCK_PRIORITY NORMAL
    SET TRANSACTION ISOLATION LEVEL READ COMMITTED
    RETURN
END
SELECT TOP (CASE WHEN @ScopeRestricted = 1 THEN 5000 ELSE 500 END)
    ReportSection          = CONVERT(varchar(40), 'STATS_INVENTORY'),
    s.SchemaName,
    s.TableName,
    s.StatsName,
    s.LeadingColumn,
    s.LeadingType,
    s.IsIdentity,
    s.AutoCreated,
    s.UserCreated,
    s.NoRecompute,
    s.HasFilter,
    s.IsIncremental,
    s.LastUpdated,
    Rows                   = s.StatsRows,
    s.RowsSampled,
    s.SamplePercent,
    s.PersistedSamplePercent,
    s.Steps,
    s.ModificationCounter,
    s.PctModified,
    s.AutoUpdateThreshold,
    s.ThresholdPercent,
    s.HistogramLastKey,
    s.CurrentMaxValue,
    s.CurrentMaxSource,
    s.AscendingBeyond,
    s.MaxStepPercent,
    s.SkewRatio,
    s.IsHeap,
    s.TableRows
  FROM #Stats AS s
 ORDER BY s.ModificationCounter DESC, s.TableRows DESC, s.SchemaName, s.TableName, s.StatsName
SELECT TOP (@TopN)
    ReportSection     = CONVERT(varchar(40), 'ASCENDING_KEY'),
    RankOrder         = ROW_NUMBER() OVER (ORDER BY s.AscendingBeyond DESC, s.ModificationCounter DESC, s.StatsRows DESC),
    s.SchemaName,
    s.TableName,
    s.StatsName,
    s.LeadingColumn,
    s.LeadingType,
    s.IsIdentity,
    s.LastUpdated,
    Rows              = s.StatsRows,
    s.ModificationCounter,
    s.HistogramLastKey,
    s.CurrentMaxValue,
    s.CurrentMaxSource,
    s.AscendingBeyond,
    s.AscendingUnconfirmed,
    s.IndexForMax,
    Recommendation    = CASE WHEN s.AscendingBeyond = 1 THEN N'Confirmed: current max is beyond the last histogram step. Update this statistic after loads; FULLSCAN preferred.' WHEN s.AscendingUnconfirmed = 1 THEN N'Unconfirmed: current max was not probed.' ELSE N'Current max is not beyond the last histogram step.' END,
    UpdateStatisticsSql = CASE WHEN s.AscendingBeyond = 1 THEN N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;' ELSE NULL END
  FROM #Stats AS s
 WHERE s.LeadingType IN (N'date', N'datetime', N'datetime2', N'smalldatetime', N'datetimeoffset')
    OR s.IsIdentity = 1
    OR s.AscendingBeyond = 1
    OR s.AscendingUnconfirmed = 1
 ORDER BY s.AscendingBeyond DESC, s.AscendingUnconfirmed DESC, s.ModificationCounter DESC, s.StatsRows DESC
SELECT TOP (@TopN)
    ReportSection     = CONVERT(varchar(40), 'HISTOGRAM_SKEW'),
    RankOrder         = ROW_NUMBER() OVER (ORDER BY s.MaxStepPercent DESC, s.SkewRatio DESC, s.StatsRows DESC),
    s.SchemaName,
    s.TableName,
    s.StatsName,
    s.LeadingColumn,
    Rows              = s.StatsRows,
    s.MaxEqualRows,
    s.MaxStepPercent,
    s.SkewRatio,
    s.SamplePercent,
    s.LastUpdated,
    Recommendation    = N'FULLSCAN this statistic and check whether the report sniffs a rare or hot parameter value.',
    UpdateStatisticsSql = N'UPDATE STATISTICS ' + QUOTENAME(s.SchemaName) + N'.' + QUOTENAME(s.TableName) + N' (' + QUOTENAME(s.StatsName) + N') WITH FULLSCAN;'
  FROM #Stats AS s
 WHERE s.MaxEqualRows IS NOT NULL
   AND ISNULL(s.StatsRows, 0) >= 100
 ORDER BY s.MaxStepPercent DESC, s.SkewRatio DESC, s.StatsRows DESC
SET LOCK_TIMEOUT -1
SET DEADLOCK_PRIORITY NORMAL
SET TRANSACTION ISOLATION LEVEL READ COMMITTED
RETURN 0
GO

IF OBJECT_ID('dbo.AnalyzeStatistics') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
