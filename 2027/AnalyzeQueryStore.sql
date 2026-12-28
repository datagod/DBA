/*
  AnalyzeQueryStore.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.AnalyzeQueryStore
         @Database = N'YourDatabase',
         @Days     = 7,
         @Level    = 'default'

    EXEC dbo.AnalyzeQueryStore
         @Database = N'YourDatabase',
         @Days     = 7,
         @Level    = 'detailed',
         @TopN     = 25

  Analyzes Query Store on the named database for the past @Days (UTC).
  @Level = 'default' returns configuration/health, window totals, top queries
  by duration/CPU/reads, wait categories, and multi-plan or regressed queries.
  @Level = 'detailed' returns those grids plus per-plan metrics, plan regression
  comparison, per-query wait stats, and a workload trend.
  Duration, CPU, and wait times are reported in seconds. Query Store runtime
  stats store duration and CPU in microseconds; wait stats store milliseconds.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.AnalyzeQueryStore') IS NOT NULL
BEGIN
    PRINT 'Dropping: AnalyzeQueryStore'
    DROP PROCEDURE dbo.AnalyzeQueryStore
END
GO

PRINT 'Creating: AnalyzeQueryStore'
GO

CREATE PROCEDURE dbo.AnalyzeQueryStore
(
    @Database sysname,
    @Days     int         = 7,
    @Level    varchar(20) = 'default',
    @TopN     int         = 25
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Analyzes Query Store on a target database for the past @Days. Default level
--               returns a summary of recent workload; detailed level adds per-plan metrics,
--               plan regression, wait detail, and a workload trend. Requires SQL Server 2019+.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
DECLARE
    @MajorVersion           tinyint,
    @DatabaseId             int,
    @QuotedDatabase         nvarchar(260),
    @StateDesc              varchar(60),
    @IsQueryStoreOn         bit,
    @LevelNorm              varchar(20),
    @NowUtc                 datetimeoffset(7),
    @CutoffTime             datetimeoffset(7),
    @MidTime                datetimeoffset(7),
    @Sql                    nvarchar(max),
    @ActualState            nvarchar(60),
    @DesiredState           nvarchar(60),
    @ReadonlyReason         int,
    @CurrentStorageSizeMB   decimal(12, 2),
    @MaxStorageSizeMB       decimal(12, 2),
    @StorageUsedPct         decimal(9, 2),
    @FlushIntervalSeconds   int,
    @IntervalLengthMinutes  int,
    @StaleQueryThreshold    int,
    @MaxPlansPerQuery       int,
    @CaptureMode            nvarchar(60),
    @CleanupMode            nvarchar(60),
    @WaitStatsCaptureMode   nvarchar(60),
    @QueryStoreReadable     bit,
    @Note                   nvarchar(1000),
    @DistinctQueries        int,
    @TotalExecutions        bigint,
    @TotalCpuSeconds        decimal(28, 2),
    @TotalDurationSeconds   decimal(28, 2),
    @TotalLogicalReads      decimal(28, 1),
    @TrendGrain             varchar(10),
    @Message                nvarchar(1000)
SET @MajorVersion = CONVERT(tinyint, LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('AnalyzeQueryStore requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
IF @Database IS NULL OR LTRIM(RTRIM(@Database)) = N''
BEGIN
    RAISERROR('@Database is required.', 16, 1)
    RETURN
END
SET @Database = LTRIM(RTRIM(@Database))
SET @DatabaseId = DB_ID(@Database)
SET @QuotedDatabase = QUOTENAME(@Database)
IF @DatabaseId IS NULL
BEGIN
    RAISERROR('Database ''%s'' does not exist on this server.', 16, 1, @Database)
    RETURN
END
SELECT
    @StateDesc      = CONVERT(varchar(60), d.state_desc),
    @IsQueryStoreOn = d.is_query_store_on
  FROM sys.databases AS d
 WHERE d.database_id = @DatabaseId
IF @StateDesc <> N'ONLINE'
BEGIN
    RAISERROR('Database ''%s'' is not ONLINE (state=%s).', 16, 1, @Database, @StateDesc)
    RETURN
END
IF ISNULL(HAS_DBACCESS(@Database), 0) <> 1
BEGIN
    SELECT
        ReportSection = CONVERT(varchar(40), 'QUERY_STORE_UNAVAILABLE'),
        DatabaseName  = @Database,
        Message       = N'The current login cannot access database ' + @QuotedDatabase + N'.'
    RETURN
END
IF @Days IS NULL OR @Days < 1
BEGIN
    RAISERROR('@Days must be an integer greater than or equal to 1.', 16, 1)
    RETURN
END
SET @LevelNorm = LOWER(LTRIM(RTRIM(ISNULL(@Level, 'default'))))
IF @LevelNorm NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    RETURN
END
IF @TopN IS NULL OR @TopN < 1
    SET @TopN = 25
IF @TopN > 500
    SET @TopN = 500
SET @NowUtc     = TODATETIMEOFFSET(SYSUTCDATETIME(), '+00:00')
SET @CutoffTime = DATEADD(day, -@Days, @NowUtc)
SET @MidTime    = DATEADD(hour, -(@Days * 12), @NowUtc)
SET @TrendGrain = CASE WHEN @Days <= 2 THEN 'hour' ELSE 'day' END
SET @ActualState           = N'UNKNOWN'
SET @DesiredState          = N'UNKNOWN'
SET @ReadonlyReason        = NULL
SET @CurrentStorageSizeMB  = 0
SET @MaxStorageSizeMB      = 0
SET @StorageUsedPct        = NULL
SET @FlushIntervalSeconds  = 0
SET @IntervalLengthMinutes = 0
SET @StaleQueryThreshold   = 0
SET @MaxPlansPerQuery      = 0
SET @CaptureMode           = N'n/a'
SET @CleanupMode           = N'n/a'
SET @WaitStatsCaptureMode  = N'n/a'
SET @QueryStoreReadable    = 0
SET @Note                  = NULL
IF ISNULL(@IsQueryStoreOn, 0) = 0
BEGIN
    SELECT
        ReportSection = CONVERT(varchar(40), 'QUERY_STORE_UNAVAILABLE'),
        DatabaseName  = @Database,
        Message       = N'Query Store is not enabled on database ' + @QuotedDatabase
                        + N'. Enable it with ALTER DATABASE ' + @QuotedDatabase
                        + N' SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE);'
    RETURN
END
SET @Sql = N'
SELECT
    @ActualState           = qso.actual_state_desc,
    @DesiredState          = qso.desired_state_desc,
    @ReadonlyReason        = qso.readonly_reason,
    @CurrentStorageSizeMB  = qso.current_storage_size_mb,
    @MaxStorageSizeMB      = qso.max_storage_size_mb,
    @FlushIntervalSeconds  = qso.flush_interval_seconds,
    @IntervalLengthMinutes = qso.interval_length_minutes,
    @StaleQueryThreshold   = qso.stale_query_threshold_days,
    @MaxPlansPerQuery      = qso.max_plans_per_query,
    @CaptureMode           = qso.query_capture_mode_desc,
    @CleanupMode           = qso.size_based_cleanup_mode_desc,
    @WaitStatsCaptureMode  = qso.wait_stats_capture_mode_desc
FROM ' + @QuotedDatabase + N'.sys.database_query_store_options AS qso'
BEGIN TRY
    EXEC sys.sp_executesql @Sql, N'@ActualState nvarchar(60) OUTPUT, @DesiredState nvarchar(60) OUTPUT, @ReadonlyReason int OUTPUT, @CurrentStorageSizeMB decimal(12, 2) OUTPUT, @MaxStorageSizeMB decimal(12, 2) OUTPUT, @FlushIntervalSeconds int OUTPUT, @IntervalLengthMinutes int OUTPUT, @StaleQueryThreshold int OUTPUT, @MaxPlansPerQuery int OUTPUT, @CaptureMode nvarchar(60) OUTPUT, @CleanupMode nvarchar(60) OUTPUT, @WaitStatsCaptureMode nvarchar(60) OUTPUT', @ActualState = @ActualState OUTPUT, @DesiredState = @DesiredState OUTPUT, @ReadonlyReason = @ReadonlyReason OUTPUT, @CurrentStorageSizeMB = @CurrentStorageSizeMB OUTPUT, @MaxStorageSizeMB = @MaxStorageSizeMB OUTPUT, @FlushIntervalSeconds = @FlushIntervalSeconds OUTPUT, @IntervalLengthMinutes = @IntervalLengthMinutes OUTPUT, @StaleQueryThreshold = @StaleQueryThreshold OUTPUT, @MaxPlansPerQuery = @MaxPlansPerQuery OUTPUT, @CaptureMode = @CaptureMode OUTPUT, @CleanupMode = @CleanupMode OUTPUT, @WaitStatsCaptureMode = @WaitStatsCaptureMode OUTPUT
    SET @QueryStoreReadable = CASE WHEN @ActualState IN (N'READ_WRITE', N'READ_ONLY') THEN 1 ELSE 0 END
END TRY
BEGIN CATCH
    SET @ActualState = N'UNAVAILABLE'
    SET @DesiredState = N'UNAVAILABLE'
    SET @QueryStoreReadable = 0
    SET @Note = ERROR_MESSAGE()
END CATCH
IF @QueryStoreReadable = 0
BEGIN
    SET @Message = N'Query Store is not available for analysis on database ' + @QuotedDatabase
                 + N'. ActualState=' + ISNULL(@ActualState, N'?')
                 + N', DesiredState=' + ISNULL(@DesiredState, N'?')
                 + CASE WHEN @Note IS NOT NULL THEN N'. Error: ' + @Note ELSE N'' END
                 + N'. Query Store must be READ_WRITE or READ_ONLY.'
    SELECT
        ReportSection = CONVERT(varchar(40), 'QUERY_STORE_UNAVAILABLE'),
        DatabaseName  = @Database,
        ActualState   = @ActualState,
        DesiredState  = @DesiredState,
        Message       = @Message
    RETURN
END
IF @MaxStorageSizeMB > 0
    SET @StorageUsedPct = CONVERT(decimal(9, 2), @CurrentStorageSizeMB * 100.0 / @MaxStorageSizeMB)
IF @ActualState = N'READ_ONLY'
    SET @Note = N'Query Store is READ_ONLY. New runtime stats are not being captured. ReadonlyReason='
              + ISNULL(CAST(@ReadonlyReason AS nvarchar(20)), N'n/a') + N'.'
IF @CaptureMode = N'NONE'
    SET @Note = ISNULL(@Note + N' ', N'') + N'QUERY_CAPTURE_MODE is NONE; new queries are not captured.'
IF OBJECT_ID('tempdb..#QueryMeta') IS NOT NULL
    DROP TABLE #QueryMeta
CREATE TABLE #QueryMeta
(
    QueryID     bigint         NOT NULL PRIMARY KEY,
    ObjectID    bigint         NULL,
    ObjectName  nvarchar(500)  NULL,
    QueryHash   varbinary(8)   NULL,
    QueryText   nvarchar(max)  NULL
)
IF OBJECT_ID('tempdb..#PlanMeta') IS NOT NULL
    DROP TABLE #PlanMeta
CREATE TABLE #PlanMeta
(
    PlanID                   bigint         NOT NULL PRIMARY KEY,
    QueryID                  bigint         NOT NULL,
    IsForcedPlan             bit            NOT NULL,
    ForceFailureCount        bigint         NOT NULL,
    LastForceFailureReason   nvarchar(128)  NULL,
    IsParallelPlan           bit            NULL,
    PlanCompatibilityLevel   smallint       NULL
)
IF OBJECT_ID('tempdb..#Runtime') IS NOT NULL
    DROP TABLE #Runtime
CREATE TABLE #Runtime
(
    QueryID              bigint            NOT NULL,
    PlanID               bigint            NOT NULL,
    IntervalID           bigint            NOT NULL,
    IntervalStart        datetimeoffset(7) NOT NULL,
    IntervalEnd          datetimeoffset(7) NOT NULL,
    ExecutionType        tinyint           NOT NULL,
    Executions           bigint            NOT NULL,
    TotalDurationUs      float             NOT NULL,
    TotalCpuUs           float             NOT NULL,
    TotalLogicalReads    float             NOT NULL,
    TotalLogicalWrites   float             NOT NULL,
    TotalPhysicalReads   float             NOT NULL,
    MinDurationUs        float             NULL,
    MaxDurationUs        float             NULL,
    MinCpuUs             float             NULL,
    MaxCpuUs             float             NULL,
    TotalMemoryPages     float             NULL,
    FirstExecutionTime   datetimeoffset(7) NULL,
    LastExecutionTime    datetimeoffset(7) NULL
)
IF OBJECT_ID('tempdb..#WaitRaw') IS NOT NULL
    DROP TABLE #WaitRaw
CREATE TABLE #WaitRaw
(
    QueryID            bigint         NOT NULL,
    PlanID             bigint         NOT NULL,
    WaitCategory       nvarchar(60)   NOT NULL,
    TotalWaitMs        float          NOT NULL,
    AvgWaitMs          float          NOT NULL,
    IntervalID         bigint         NOT NULL
)
SET @Sql = N'
INSERT INTO #QueryMeta (QueryID, ObjectID, ObjectName, QueryHash, QueryText)
SELECT
    q.query_id,
    q.object_id,
    ObjectName = CASE
                     WHEN ISNULL(q.object_id, 0) = 0 THEN N''<ad hoc>''
                     ELSE COALESCE(
                            OBJECT_SCHEMA_NAME(CONVERT(int, q.object_id), @DatabaseId)
                            + N''.''
                            + OBJECT_NAME(CONVERT(int, q.object_id), @DatabaseId),
                            N''<object_id='' + CAST(q.object_id AS nvarchar(20)) + N''>'')
                 END,
    q.query_hash,
    qt.query_sql_text
FROM ' + @QuotedDatabase + N'.sys.query_store_query AS q
INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_query_text AS qt
    ON qt.query_text_id = q.query_text_id
WHERE ISNULL(q.is_internal_query, 0) = 0'
EXEC sys.sp_executesql @Sql, N'@DatabaseId int', @DatabaseId = @DatabaseId
SET @Sql = N'
INSERT INTO #PlanMeta (PlanID, QueryID, IsForcedPlan, ForceFailureCount, LastForceFailureReason, IsParallelPlan, PlanCompatibilityLevel)
SELECT
    p.plan_id,
    p.query_id,
    IsForcedPlan = ISNULL(p.is_forced_plan, 0),
    ForceFailureCount = ISNULL(p.force_failure_count, 0),
    LastForceFailureReason = p.last_force_failure_reason_desc,
    IsParallelPlan = p.is_parallel_plan,
    PlanCompatibilityLevel = p.compatibility_level
FROM ' + @QuotedDatabase + N'.sys.query_store_plan AS p
INNER JOIN #QueryMeta AS q
    ON q.QueryID = p.query_id'
EXEC sys.sp_executesql @Sql
SET @Sql = N'
INSERT INTO #Runtime
(
    QueryID, PlanID, IntervalID, IntervalStart, IntervalEnd, ExecutionType, Executions,
    TotalDurationUs, TotalCpuUs, TotalLogicalReads, TotalLogicalWrites, TotalPhysicalReads,
    MinDurationUs, MaxDurationUs, MinCpuUs, MaxCpuUs, TotalMemoryPages,
    FirstExecutionTime, LastExecutionTime
)
SELECT
    pm.QueryID,
    rs.plan_id,
    rs.runtime_stats_interval_id,
    rsi.start_time,
    rsi.end_time,
    rs.execution_type,
    Executions = CONVERT(bigint, rs.count_executions),
    TotalDurationUs = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_duration),
    TotalCpuUs = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_cpu_time),
    TotalLogicalReads = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_logical_io_reads),
    TotalLogicalWrites = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_logical_io_writes),
    TotalPhysicalReads = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_physical_io_reads),
    MinDurationUs = CONVERT(float, rs.min_duration),
    MaxDurationUs = CONVERT(float, rs.max_duration),
    MinCpuUs = CONVERT(float, rs.min_cpu_time),
    MaxCpuUs = CONVERT(float, rs.max_cpu_time),
    TotalMemoryPages = CONVERT(float, rs.count_executions) * CONVERT(float, rs.avg_query_max_used_memory),
    rs.first_execution_time,
    rs.last_execution_time
FROM ' + @QuotedDatabase + N'.sys.query_store_runtime_stats AS rs
INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_runtime_stats_interval AS rsi
    ON rsi.runtime_stats_interval_id = rs.runtime_stats_interval_id
INNER JOIN #PlanMeta AS pm
    ON pm.PlanID = rs.plan_id
WHERE rsi.end_time >= @CutoffTime
  AND rsi.start_time <= @NowUtc
OPTION (RECOMPILE)'
EXEC sys.sp_executesql @Sql, N'@CutoffTime datetimeoffset(7), @NowUtc datetimeoffset(7)', @CutoffTime = @CutoffTime, @NowUtc = @NowUtc
IF ISNULL(@WaitStatsCaptureMode, N'') <> N'OFF'
BEGIN
    SET @Sql = N'
    INSERT INTO #WaitRaw (QueryID, PlanID, WaitCategory, TotalWaitMs, AvgWaitMs, IntervalID)
    SELECT
        pm.QueryID,
        ws.plan_id,
        ws.wait_category_desc,
        TotalWaitMs = CONVERT(float, ws.total_query_wait_time_ms),
        AvgWaitMs = CONVERT(float, ws.avg_query_wait_time_ms),
        ws.runtime_stats_interval_id
    FROM ' + @QuotedDatabase + N'.sys.query_store_wait_stats AS ws
    INNER JOIN ' + @QuotedDatabase + N'.sys.query_store_runtime_stats_interval AS rsi
        ON rsi.runtime_stats_interval_id = ws.runtime_stats_interval_id
    INNER JOIN #PlanMeta AS pm
        ON pm.PlanID = ws.plan_id
    WHERE rsi.end_time >= @CutoffTime
      AND rsi.start_time <= @NowUtc
      AND ws.wait_category_desc <> N''Unknown''
    OPTION (RECOMPILE)'
    BEGIN TRY
        EXEC sys.sp_executesql @Sql, N'@CutoffTime datetimeoffset(7), @NowUtc datetimeoffset(7)', @CutoffTime = @CutoffTime, @NowUtc = @NowUtc
    END TRY
    BEGIN CATCH
        SET @Note = ISNULL(@Note + N' ', N'') + N'Wait stats collection skipped: ' + LEFT(ERROR_MESSAGE(), 400)
    END CATCH
END
ELSE
    SET @Note = ISNULL(@Note + N' ', N'') + N'Query Store wait-stats capture is OFF.'
CREATE CLUSTERED INDEX CX_Runtime_QueryPlan ON #Runtime (QueryID, PlanID, IntervalStart)
IF OBJECT_ID('tempdb..#QueryAgg') IS NOT NULL
    DROP TABLE #QueryAgg
CREATE TABLE #QueryAgg
(
    QueryID               bigint         NOT NULL PRIMARY KEY,
    ObjectName            nvarchar(500)  NULL,
    PlanCount             int            NOT NULL,
    ForcedPlanCount       int            NOT NULL,
    Executions            bigint         NOT NULL,
    FailedExecutions      bigint         NOT NULL,
    TotalDurationUs       float          NOT NULL,
    TotalCpuUs            float          NOT NULL,
    TotalLogicalReads     float          NOT NULL,
    TotalPhysicalReads    float          NOT NULL,
    AvgDurationUs         float          NOT NULL,
    AvgCpuUs              float          NOT NULL,
    AvgLogicalReads       float          NOT NULL,
    MinDurationUs         float          NULL,
    MaxDurationUs         float          NULL,
    MinCpuUs              float          NULL,
    MaxCpuUs              float          NULL,
    BaselineExecutions    bigint         NOT NULL,
    RecentExecutions      bigint         NOT NULL,
    BaselineAvgDurationUs float          NULL,
    RecentAvgDurationUs   float          NULL,
    FirstExecutionTime    datetimeoffset(7) NULL,
    LastExecutionTime     datetimeoffset(7) NULL,
    QueryTextShort        nvarchar(400)  NULL
)
;WITH Success AS
(
    SELECT *
      FROM #Runtime
     WHERE ExecutionType = 0
),
Failed AS
(
    SELECT QueryID, FailedExecutions = SUM(Executions)
      FROM #Runtime
     WHERE ExecutionType <> 0
     GROUP BY QueryID
),
SuccessAgg AS
(
    SELECT
        r.QueryID,
        ObjectName = MAX(qm.ObjectName),
        PlanCount = COUNT(DISTINCT r.PlanID),
        ForcedPlanCount = MAX(CASE WHEN pm.IsForcedPlan = 1 THEN 1 ELSE 0 END),
        Executions = SUM(r.Executions),
        TotalDurationUs = SUM(r.TotalDurationUs),
        TotalCpuUs = SUM(r.TotalCpuUs),
        TotalLogicalReads = SUM(r.TotalLogicalReads),
        TotalPhysicalReads = SUM(r.TotalPhysicalReads),
        AvgDurationUs = SUM(r.TotalDurationUs) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        AvgCpuUs = SUM(r.TotalCpuUs) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        AvgLogicalReads = SUM(r.TotalLogicalReads) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        MinDurationUs = MIN(r.MinDurationUs),
        MaxDurationUs = MAX(r.MaxDurationUs),
        MinCpuUs = MIN(r.MinCpuUs),
        MaxCpuUs = MAX(r.MaxCpuUs),
        BaselineExecutions = SUM(CASE WHEN r.IntervalStart < @MidTime THEN r.Executions ELSE CONVERT(bigint, 0) END),
        RecentExecutions = SUM(CASE WHEN r.IntervalStart >= @MidTime THEN r.Executions ELSE CONVERT(bigint, 0) END),
        BaselineAvgDurationUs = CASE
                                    WHEN SUM(CASE WHEN r.IntervalStart < @MidTime THEN CONVERT(float, r.Executions) ELSE 0 END) = 0 THEN NULL
                                    ELSE SUM(CASE WHEN r.IntervalStart < @MidTime THEN r.TotalDurationUs ELSE 0 END)
                                         / NULLIF(SUM(CASE WHEN r.IntervalStart < @MidTime THEN CONVERT(float, r.Executions) ELSE 0 END), 0)
                                END,
        RecentAvgDurationUs = CASE
                                  WHEN SUM(CASE WHEN r.IntervalStart >= @MidTime THEN CONVERT(float, r.Executions) ELSE 0 END) = 0 THEN NULL
                                  ELSE SUM(CASE WHEN r.IntervalStart >= @MidTime THEN r.TotalDurationUs ELSE 0 END)
                                       / NULLIF(SUM(CASE WHEN r.IntervalStart >= @MidTime THEN CONVERT(float, r.Executions) ELSE 0 END), 0)
                              END,
        FirstExecutionTime = MIN(r.FirstExecutionTime),
        LastExecutionTime = MAX(r.LastExecutionTime),
        QueryTextShort = LEFT(REPLACE(REPLACE(REPLACE(REPLACE(MAX(qm.QueryText), CHAR(13), N' '), CHAR(10), N' '), CHAR(9), N' '), N'  ', N' '), 400)
      FROM Success AS r
     INNER JOIN #QueryMeta AS qm
        ON qm.QueryID = r.QueryID
     INNER JOIN #PlanMeta AS pm
        ON pm.PlanID = r.PlanID
     GROUP BY r.QueryID
)
INSERT INTO #QueryAgg
(
    QueryID, ObjectName, PlanCount, ForcedPlanCount, Executions, FailedExecutions,
    TotalDurationUs, TotalCpuUs, TotalLogicalReads, TotalPhysicalReads,
    AvgDurationUs, AvgCpuUs, AvgLogicalReads,
    MinDurationUs, MaxDurationUs, MinCpuUs, MaxCpuUs,
    BaselineExecutions, RecentExecutions, BaselineAvgDurationUs, RecentAvgDurationUs,
    FirstExecutionTime, LastExecutionTime, QueryTextShort
)
SELECT
    s.QueryID,
    s.ObjectName,
    s.PlanCount,
    ForcedPlanCount = ISNULL(s.ForcedPlanCount, 0),
    s.Executions,
    FailedExecutions = ISNULL(f.FailedExecutions, 0),
    s.TotalDurationUs,
    s.TotalCpuUs,
    s.TotalLogicalReads,
    s.TotalPhysicalReads,
    AvgDurationUs = ISNULL(s.AvgDurationUs, 0),
    AvgCpuUs = ISNULL(s.AvgCpuUs, 0),
    AvgLogicalReads = ISNULL(s.AvgLogicalReads, 0),
    s.MinDurationUs,
    s.MaxDurationUs,
    s.MinCpuUs,
    s.MaxCpuUs,
    s.BaselineExecutions,
    s.RecentExecutions,
    s.BaselineAvgDurationUs,
    s.RecentAvgDurationUs,
    s.FirstExecutionTime,
    s.LastExecutionTime,
    s.QueryTextShort
FROM SuccessAgg AS s
LEFT JOIN Failed AS f
    ON f.QueryID = s.QueryID
UNION ALL
SELECT
    f.QueryID,
    qm.ObjectName,
    PlanCount = 0,
    ForcedPlanCount = 0,
    Executions = 0,
    f.FailedExecutions,
    TotalDurationUs = 0,
    TotalCpuUs = 0,
    TotalLogicalReads = 0,
    TotalPhysicalReads = 0,
    AvgDurationUs = 0,
    AvgCpuUs = 0,
    AvgLogicalReads = 0,
    MinDurationUs = NULL,
    MaxDurationUs = NULL,
    MinCpuUs = NULL,
    MaxCpuUs = NULL,
    BaselineExecutions = 0,
    RecentExecutions = 0,
    BaselineAvgDurationUs = NULL,
    RecentAvgDurationUs = NULL,
    FirstExecutionTime = NULL,
    LastExecutionTime = NULL,
    QueryTextShort = LEFT(REPLACE(REPLACE(REPLACE(REPLACE(qm.QueryText, CHAR(13), N' '), CHAR(10), N' '), CHAR(9), N' '), N'  ', N' '), 400)
FROM Failed AS f
INNER JOIN #QueryMeta AS qm
    ON qm.QueryID = f.QueryID
WHERE NOT EXISTS (SELECT 1 FROM SuccessAgg AS s WHERE s.QueryID = f.QueryID)
IF OBJECT_ID('tempdb..#PlanAgg') IS NOT NULL
    DROP TABLE #PlanAgg
CREATE TABLE #PlanAgg
(
    QueryID              bigint         NOT NULL,
    PlanID               bigint         NOT NULL,
    IsForcedPlan         bit            NOT NULL,
    ForceFailureCount    bigint         NOT NULL,
    LastForceFailureReason nvarchar(128) NULL,
    IsParallelPlan       bit            NULL,
    Executions           bigint         NOT NULL,
    FailedExecutions     bigint         NOT NULL,
    TotalDurationUs      float          NOT NULL,
    TotalCpuUs           float          NOT NULL,
    TotalLogicalReads    float          NOT NULL,
    TotalPhysicalReads   float          NOT NULL,
    AvgDurationUs        float          NOT NULL,
    AvgCpuUs             float          NOT NULL,
    MinDurationUs        float          NULL,
    MaxDurationUs        float          NULL,
    MinCpuUs             float          NULL,
    MaxCpuUs             float          NULL,
    AvgLogicalReads      float          NOT NULL,
    AvgPhysicalReads     float          NOT NULL,
    AvgMemoryGrantKB     float          NULL,
    FirstExecutionTime   datetimeoffset(7) NULL,
    LastExecutionTime    datetimeoffset(7) NULL,
    PRIMARY KEY (QueryID, PlanID)
)
;WITH Success AS
(
    SELECT *
      FROM #Runtime
     WHERE ExecutionType = 0
),
Failed AS
(
    SELECT QueryID, PlanID, FailedExecutions = SUM(Executions)
      FROM #Runtime
     WHERE ExecutionType <> 0
     GROUP BY QueryID, PlanID
),
SuccessAgg AS
(
    SELECT
        r.QueryID,
        r.PlanID,
        IsForcedPlan = MAX(CASE WHEN pm.IsForcedPlan = 1 THEN 1 ELSE 0 END),
        ForceFailureCount = MAX(pm.ForceFailureCount),
        LastForceFailureReason = MAX(pm.LastForceFailureReason),
        IsParallelPlan = MAX(CASE WHEN pm.IsParallelPlan = 1 THEN 1 ELSE 0 END),
        Executions = SUM(r.Executions),
        TotalDurationUs = SUM(r.TotalDurationUs),
        TotalCpuUs = SUM(r.TotalCpuUs),
        TotalLogicalReads = SUM(r.TotalLogicalReads),
        TotalPhysicalReads = SUM(r.TotalPhysicalReads),
        AvgDurationUs = SUM(r.TotalDurationUs) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        AvgCpuUs = SUM(r.TotalCpuUs) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        MinDurationUs = MIN(r.MinDurationUs),
        MaxDurationUs = MAX(r.MaxDurationUs),
        MinCpuUs = MIN(r.MinCpuUs),
        MaxCpuUs = MAX(r.MaxCpuUs),
        AvgLogicalReads = SUM(r.TotalLogicalReads) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        AvgPhysicalReads = SUM(r.TotalPhysicalReads) / NULLIF(SUM(CONVERT(float, r.Executions)), 0),
        AvgMemoryGrantKB = (SUM(ISNULL(r.TotalMemoryPages, 0)) / NULLIF(SUM(CONVERT(float, r.Executions)), 0)) * 8.0,
        FirstExecutionTime = MIN(r.FirstExecutionTime),
        LastExecutionTime = MAX(r.LastExecutionTime)
      FROM Success AS r
     INNER JOIN #PlanMeta AS pm
        ON pm.PlanID = r.PlanID
     GROUP BY r.QueryID, r.PlanID
)
INSERT INTO #PlanAgg
(
    QueryID, PlanID, IsForcedPlan, ForceFailureCount, LastForceFailureReason, IsParallelPlan,
    Executions, FailedExecutions, TotalDurationUs, TotalCpuUs, TotalLogicalReads, TotalPhysicalReads,
    AvgDurationUs, AvgCpuUs, MinDurationUs, MaxDurationUs, MinCpuUs, MaxCpuUs,
    AvgLogicalReads, AvgPhysicalReads, AvgMemoryGrantKB, FirstExecutionTime, LastExecutionTime
)
SELECT
    s.QueryID,
    s.PlanID,
    IsForcedPlan = CONVERT(bit, s.IsForcedPlan),
    s.ForceFailureCount,
    s.LastForceFailureReason,
    IsParallelPlan = CONVERT(bit, s.IsParallelPlan),
    s.Executions,
    FailedExecutions = ISNULL(f.FailedExecutions, 0),
    s.TotalDurationUs,
    s.TotalCpuUs,
    s.TotalLogicalReads,
    s.TotalPhysicalReads,
    AvgDurationUs = ISNULL(s.AvgDurationUs, 0),
    AvgCpuUs = ISNULL(s.AvgCpuUs, 0),
    s.MinDurationUs,
    s.MaxDurationUs,
    s.MinCpuUs,
    s.MaxCpuUs,
    AvgLogicalReads = ISNULL(s.AvgLogicalReads, 0),
    AvgPhysicalReads = ISNULL(s.AvgPhysicalReads, 0),
    s.AvgMemoryGrantKB,
    s.FirstExecutionTime,
    s.LastExecutionTime
FROM SuccessAgg AS s
LEFT JOIN Failed AS f
    ON f.QueryID = s.QueryID
   AND f.PlanID = s.PlanID
UNION ALL
SELECT
    f.QueryID,
    f.PlanID,
    pm.IsForcedPlan,
    pm.ForceFailureCount,
    pm.LastForceFailureReason,
    pm.IsParallelPlan,
    Executions = 0,
    f.FailedExecutions,
    TotalDurationUs = 0,
    TotalCpuUs = 0,
    TotalLogicalReads = 0,
    TotalPhysicalReads = 0,
    AvgDurationUs = 0,
    AvgCpuUs = 0,
    MinDurationUs = NULL,
    MaxDurationUs = NULL,
    MinCpuUs = NULL,
    MaxCpuUs = NULL,
    AvgLogicalReads = 0,
    AvgPhysicalReads = 0,
    AvgMemoryGrantKB = NULL,
    FirstExecutionTime = NULL,
    LastExecutionTime = NULL
FROM Failed AS f
INNER JOIN #PlanMeta AS pm
    ON pm.PlanID = f.PlanID
WHERE NOT EXISTS (SELECT 1 FROM SuccessAgg AS s WHERE s.QueryID = f.QueryID AND s.PlanID = f.PlanID)
SELECT
    @DistinctQueries      = COUNT(*),
    @TotalExecutions      = SUM(Executions),
    @TotalCpuSeconds      = CAST(SUM(TotalCpuUs) / 1000000.0 AS decimal(28, 2)),
    @TotalDurationSeconds = CAST(SUM(TotalDurationUs) / 1000000.0 AS decimal(28, 2)),
    @TotalLogicalReads    = CAST(SUM(TotalLogicalReads) AS decimal(28, 1))
  FROM #QueryAgg
SET @DistinctQueries      = ISNULL(@DistinctQueries, 0)
SET @TotalExecutions      = ISNULL(@TotalExecutions, 0)
SET @TotalCpuSeconds      = ISNULL(@TotalCpuSeconds, 0)
SET @TotalDurationSeconds = ISNULL(@TotalDurationSeconds, 0)
SET @TotalLogicalReads    = ISNULL(@TotalLogicalReads, 0)
IF @DistinctQueries = 0
    SET @Note = ISNULL(@Note + N' ', N'') + N'No Query Store runtime stats were found in the requested UTC window.'
---------------------------------------------------------------------------------------------------
-- Default result sets
---------------------------------------------------------------------------------------------------
SELECT
    ReportSection           = CONVERT(varchar(40), 'QUERY_STORE_HEALTH'),
    DatabaseName            = @Database,
    ReportTimeUtc           = @NowUtc,
    Days                    = @Days,
    Level                   = @LevelNorm,
    TopN                    = @TopN,
    WindowStartUtc          = @CutoffTime,
    WindowEndUtc            = @NowUtc,
    ActualState             = @ActualState,
    DesiredState            = @DesiredState,
    ReadonlyReason          = @ReadonlyReason,
    CurrentStorageSizeMB    = @CurrentStorageSizeMB,
    MaxStorageSizeMB        = @MaxStorageSizeMB,
    StorageUsedPct          = @StorageUsedPct,
    QueryCaptureMode        = @CaptureMode,
    SizeBasedCleanupMode    = @CleanupMode,
    WaitStatsCaptureMode    = @WaitStatsCaptureMode,
    FlushIntervalSeconds    = @FlushIntervalSeconds,
    IntervalLengthMinutes   = @IntervalLengthMinutes,
    StaleQueryThresholdDays = @StaleQueryThreshold,
    MaxPlansPerQuery        = @MaxPlansPerQuery,
    DistinctQueries         = @DistinctQueries,
    TotalExecutions         = @TotalExecutions,
    TotalCpuSeconds         = @TotalCpuSeconds,
    TotalDurationSeconds    = @TotalDurationSeconds,
    TotalLogicalReads       = @TotalLogicalReads,
    Notes                   = @Note
SELECT TOP (@TopN)
    ReportSection        = CONVERT(varchar(40), 'TOP_DURATION'),
    RankOrder            = ROW_NUMBER() OVER (ORDER BY q.TotalDurationUs DESC, q.QueryID),
    q.QueryID,
    q.ObjectName,
    q.Executions,
    AvgDurationSeconds   = CAST(q.AvgDurationUs / 1000000.0 AS decimal(18, 4)),
    TotalDurationSeconds = CAST(q.TotalDurationUs / 1000000.0 AS decimal(28, 2)),
    AvgCpuSeconds        = CAST(q.AvgCpuUs / 1000000.0 AS decimal(18, 4)),
    TotalCpuSeconds      = CAST(q.TotalCpuUs / 1000000.0 AS decimal(28, 2)),
    AvgLogicalReads      = CAST(q.AvgLogicalReads AS decimal(18, 1)),
    TotalLogicalReads    = CAST(q.TotalLogicalReads AS decimal(28, 1)),
    q.PlanCount,
    QueryTextShort       = q.QueryTextShort
  FROM #QueryAgg AS q
 WHERE q.Executions > 0
 ORDER BY q.TotalDurationUs DESC, q.QueryID
SELECT TOP (@TopN)
    ReportSection        = CONVERT(varchar(40), 'TOP_CPU'),
    RankOrder            = ROW_NUMBER() OVER (ORDER BY q.TotalCpuUs DESC, q.QueryID),
    q.QueryID,
    q.ObjectName,
    q.Executions,
    AvgDurationSeconds   = CAST(q.AvgDurationUs / 1000000.0 AS decimal(18, 4)),
    TotalDurationSeconds = CAST(q.TotalDurationUs / 1000000.0 AS decimal(28, 2)),
    AvgCpuSeconds        = CAST(q.AvgCpuUs / 1000000.0 AS decimal(18, 4)),
    TotalCpuSeconds      = CAST(q.TotalCpuUs / 1000000.0 AS decimal(28, 2)),
    AvgLogicalReads      = CAST(q.AvgLogicalReads AS decimal(18, 1)),
    TotalLogicalReads    = CAST(q.TotalLogicalReads AS decimal(28, 1)),
    q.PlanCount,
    QueryTextShort       = q.QueryTextShort
  FROM #QueryAgg AS q
 WHERE q.Executions > 0
 ORDER BY q.TotalCpuUs DESC, q.QueryID
SELECT TOP (@TopN)
    ReportSection        = CONVERT(varchar(40), 'TOP_READS'),
    RankOrder            = ROW_NUMBER() OVER (ORDER BY q.TotalLogicalReads DESC, q.QueryID),
    q.QueryID,
    q.ObjectName,
    q.Executions,
    AvgDurationSeconds   = CAST(q.AvgDurationUs / 1000000.0 AS decimal(18, 4)),
    TotalDurationSeconds = CAST(q.TotalDurationUs / 1000000.0 AS decimal(28, 2)),
    AvgCpuSeconds        = CAST(q.AvgCpuUs / 1000000.0 AS decimal(18, 4)),
    TotalCpuSeconds      = CAST(q.TotalCpuUs / 1000000.0 AS decimal(28, 2)),
    AvgLogicalReads      = CAST(q.AvgLogicalReads AS decimal(18, 1)),
    TotalLogicalReads    = CAST(q.TotalLogicalReads AS decimal(28, 1)),
    q.PlanCount,
    QueryTextShort       = q.QueryTextShort
  FROM #QueryAgg AS q
 WHERE q.Executions > 0
 ORDER BY q.TotalLogicalReads DESC, q.QueryID
IF EXISTS (SELECT 1 FROM #WaitRaw)
BEGIN
    SELECT
        ReportSection         = CONVERT(varchar(40), 'WAIT_CATEGORIES'),
        RankOrder             = ROW_NUMBER() OVER (ORDER BY SUM(w.TotalWaitMs) DESC, w.WaitCategory),
        WaitCategory          = w.WaitCategory,
        TotalWaitSeconds      = CAST(SUM(w.TotalWaitMs) / 1000.0 AS decimal(28, 2)),
        AvgWaitSeconds        = CAST(AVG(w.AvgWaitMs) / 1000.0 AS decimal(18, 4)),
        PlanCount             = COUNT(DISTINCT w.PlanID),
        QueryCount            = COUNT(DISTINCT w.QueryID),
        Notes                 = CONVERT(nvarchar(1000), NULL)
      FROM #WaitRaw AS w
     GROUP BY w.WaitCategory
     ORDER BY SUM(w.TotalWaitMs) DESC, w.WaitCategory
END
ELSE
BEGIN
    SELECT
        ReportSection    = CONVERT(varchar(40), 'WAIT_CATEGORIES'),
        RankOrder        = CONVERT(int, NULL),
        WaitCategory     = CONVERT(nvarchar(60), NULL),
        TotalWaitSeconds = CONVERT(decimal(28, 2), NULL),
        AvgWaitSeconds   = CONVERT(decimal(18, 4), NULL),
        PlanCount        = CONVERT(int, NULL),
        QueryCount       = CONVERT(int, NULL),
        Notes            = ISNULL(@Note, N'No Query Store wait stats were found in the requested UTC window.')
END
SELECT TOP (@TopN)
    ReportSection              = CONVERT(varchar(40), 'REGRESSED_QUERIES'),
    RankOrder                  = ROW_NUMBER() OVER (
                                     ORDER BY
                                         CASE
                                             WHEN q.BaselineAvgDurationUs > 0 AND q.RecentAvgDurationUs IS NOT NULL
                                                 THEN q.RecentAvgDurationUs / q.BaselineAvgDurationUs
                                             ELSE 0
                                         END DESC,
                                         q.PlanCount DESC,
                                         q.TotalDurationUs DESC,
                                         q.QueryID),
    q.QueryID,
    q.ObjectName,
    q.PlanCount,
    q.Executions,
    BaselineExecutions         = q.BaselineExecutions,
    RecentExecutions           = q.RecentExecutions,
    BaselineAvgDurationSeconds = CAST(q.BaselineAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    RecentAvgDurationSeconds   = CAST(q.RecentAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    DurationRegressionRatio    = CASE
                                     WHEN q.BaselineAvgDurationUs > 0 AND q.RecentAvgDurationUs IS NOT NULL
                                         THEN CAST(q.RecentAvgDurationUs / q.BaselineAvgDurationUs AS decimal(18, 2))
                                     ELSE NULL
                                 END,
    BestPlanAvgDurationSeconds = CAST(bp.BestAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    WorstPlanAvgDurationSeconds = CAST(wp.WorstAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    PlanDurationRatio          = CASE
                                     WHEN bp.BestAvgDurationUs > 0
                                         THEN CAST(wp.WorstAvgDurationUs / bp.BestAvgDurationUs AS decimal(18, 2))
                                     ELSE NULL
                                 END,
    QueryTextShort             = q.QueryTextShort
  FROM #QueryAgg AS q
  LEFT JOIN (
        SELECT QueryID, BestAvgDurationUs = MIN(AvgDurationUs)
          FROM #PlanAgg
         WHERE Executions > 0
         GROUP BY QueryID
  ) AS bp
    ON bp.QueryID = q.QueryID
  LEFT JOIN (
        SELECT QueryID, WorstAvgDurationUs = MAX(AvgDurationUs)
          FROM #PlanAgg
         WHERE Executions > 0
         GROUP BY QueryID
  ) AS wp
    ON wp.QueryID = q.QueryID
 WHERE q.Executions > 0
   AND (
            q.PlanCount > 1
         OR (
                q.BaselineAvgDurationUs > 0
            AND q.RecentAvgDurationUs >= q.BaselineAvgDurationUs * 1.5
            AND q.BaselineExecutions >= 1
            AND q.RecentExecutions >= 1
            )
       )
 ORDER BY
    CASE
        WHEN q.BaselineAvgDurationUs > 0 AND q.RecentAvgDurationUs IS NOT NULL
            THEN q.RecentAvgDurationUs / q.BaselineAvgDurationUs
        ELSE 0
    END DESC,
    q.PlanCount DESC,
    q.TotalDurationUs DESC,
    q.QueryID
IF @LevelNorm <> 'detailed'
    RETURN
---------------------------------------------------------------------------------------------------
-- Detailed result sets
---------------------------------------------------------------------------------------------------
SELECT TOP (@TopN)
    ReportSection          = CONVERT(varchar(40), 'PLAN_METRICS'),
    RankOrder              = ROW_NUMBER() OVER (ORDER BY p.TotalDurationUs DESC, p.QueryID, p.PlanID),
    p.QueryID,
    p.PlanID,
    qm.ObjectName,
    p.IsForcedPlan,
    FailedPlan             = CASE WHEN p.FailedExecutions > 0 OR p.ForceFailureCount > 0 THEN CONVERT(bit, 1) ELSE CONVERT(bit, 0) END,
    p.ForceFailureCount,
    p.LastForceFailureReason,
    p.IsParallelPlan,
    p.Executions,
    p.FailedExecutions,
    MinDurationSeconds     = CAST(p.MinDurationUs / 1000000.0 AS decimal(18, 4)),
    AvgDurationSeconds     = CAST(p.AvgDurationUs / 1000000.0 AS decimal(18, 4)),
    MaxDurationSeconds     = CAST(p.MaxDurationUs / 1000000.0 AS decimal(18, 4)),
    TotalDurationSeconds   = CAST(p.TotalDurationUs / 1000000.0 AS decimal(28, 2)),
    MinCpuSeconds          = CAST(p.MinCpuUs / 1000000.0 AS decimal(18, 4)),
    AvgCpuSeconds          = CAST(p.AvgCpuUs / 1000000.0 AS decimal(18, 4)),
    MaxCpuSeconds          = CAST(p.MaxCpuUs / 1000000.0 AS decimal(18, 4)),
    TotalCpuSeconds        = CAST(p.TotalCpuUs / 1000000.0 AS decimal(28, 2)),
    AvgLogicalReads        = CAST(p.AvgLogicalReads AS decimal(18, 1)),
    TotalLogicalReads      = CAST(p.TotalLogicalReads AS decimal(28, 1)),
    AvgPhysicalReads       = CAST(p.AvgPhysicalReads AS decimal(18, 1)),
    TotalPhysicalReads     = CAST(p.TotalPhysicalReads AS decimal(28, 1)),
    AvgMemoryGrantKB       = CAST(p.AvgMemoryGrantKB AS decimal(18, 1)),
    p.FirstExecutionTime,
    p.LastExecutionTime,
    QuerySqlText           = qm.QueryText
  FROM #PlanAgg AS p
 INNER JOIN #QueryMeta AS qm
    ON qm.QueryID = p.QueryID
 WHERE p.Executions > 0
    OR p.FailedExecutions > 0
 ORDER BY p.TotalDurationUs DESC, p.QueryID, p.PlanID
;WITH PlanRange AS
(
    SELECT
        p.QueryID,
        PlanCount = COUNT(*),
        BestPlanID = MIN(CASE WHEN p.AvgDurationUs = x.MinAvg THEN p.PlanID END),
        WorstPlanID = MIN(CASE WHEN p.AvgDurationUs = x.MaxAvg THEN p.PlanID END),
        MinAvgDurationUs = x.MinAvg,
        MaxAvgDurationUs = x.MaxAvg
      FROM #PlanAgg AS p
     INNER JOIN (
            SELECT QueryID, MinAvg = MIN(AvgDurationUs), MaxAvg = MAX(AvgDurationUs)
              FROM #PlanAgg
             WHERE Executions > 0
             GROUP BY QueryID
         ) AS x
        ON x.QueryID = p.QueryID
     WHERE p.Executions > 0
     GROUP BY p.QueryID, x.MinAvg, x.MaxAvg
),
RecentPlan AS
(
    SELECT
        p.QueryID,
        RecentPlanID = MIN(CASE WHEN p.LastExecutionTime = x.LastExec THEN p.PlanID END),
        RecentPlanAvgDurationUs = MIN(CASE WHEN p.LastExecutionTime = x.LastExec THEN p.AvgDurationUs END)
      FROM #PlanAgg AS p
     INNER JOIN (
            SELECT QueryID, LastExec = MAX(LastExecutionTime)
              FROM #PlanAgg
             WHERE Executions > 0
             GROUP BY QueryID
         ) AS x
        ON x.QueryID = p.QueryID
     WHERE p.Executions > 0
     GROUP BY p.QueryID
)
SELECT TOP (@TopN)
    ReportSection                 = CONVERT(varchar(40), 'PLAN_REGRESSION'),
    RankOrder                     = ROW_NUMBER() OVER (
                                        ORDER BY
                                            CASE WHEN pr.MinAvgDurationUs > 0 THEN pr.MaxAvgDurationUs / pr.MinAvgDurationUs ELSE 0 END DESC,
                                            q.TotalDurationUs DESC,
                                            q.QueryID),
    q.QueryID,
    q.ObjectName,
    pr.PlanCount,
    BestPlanID                    = pr.BestPlanID,
    BestPlanAvgDurationSeconds    = CAST(pr.MinAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    WorstPlanID                   = pr.WorstPlanID,
    WorstPlanAvgDurationSeconds   = CAST(pr.MaxAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    WorstToBestDurationRatio      = CASE
                                        WHEN pr.MinAvgDurationUs > 0
                                            THEN CAST(pr.MaxAvgDurationUs / pr.MinAvgDurationUs AS decimal(18, 2))
                                        ELSE NULL
                                    END,
    RecentPlanID                  = rp.RecentPlanID,
    RecentPlanAvgDurationSeconds  = CAST(rp.RecentPlanAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    RecentToBestDurationRatio     = CASE
                                        WHEN pr.MinAvgDurationUs > 0
                                            THEN CAST(rp.RecentPlanAvgDurationUs / pr.MinAvgDurationUs AS decimal(18, 2))
                                        ELSE NULL
                                    END,
    BaselineAvgDurationSeconds    = CAST(q.BaselineAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    RecentAvgDurationSeconds      = CAST(q.RecentAvgDurationUs / 1000000.0 AS decimal(18, 4)),
    WindowDurationRegressionRatio = CASE
                                        WHEN q.BaselineAvgDurationUs > 0 AND q.RecentAvgDurationUs IS NOT NULL
                                            THEN CAST(q.RecentAvgDurationUs / q.BaselineAvgDurationUs AS decimal(18, 2))
                                        ELSE NULL
                                    END,
    QueryTextShort                = q.QueryTextShort
  FROM #QueryAgg AS q
 INNER JOIN PlanRange AS pr
    ON pr.QueryID = q.QueryID
  LEFT JOIN RecentPlan AS rp
    ON rp.QueryID = q.QueryID
 WHERE q.Executions > 0
   AND (
            pr.PlanCount > 1
         OR (
                q.BaselineAvgDurationUs > 0
            AND q.RecentAvgDurationUs >= q.BaselineAvgDurationUs * 1.5
            )
       )
 ORDER BY
    CASE WHEN pr.MinAvgDurationUs > 0 THEN pr.MaxAvgDurationUs / pr.MinAvgDurationUs ELSE 0 END DESC,
    q.TotalDurationUs DESC,
    q.QueryID
IF EXISTS (SELECT 1 FROM #WaitRaw)
BEGIN
    SELECT TOP (@TopN)
        ReportSection    = CONVERT(varchar(40), 'WAIT_DETAIL'),
        RankOrder        = ROW_NUMBER() OVER (ORDER BY SUM(w.TotalWaitMs) DESC, w.QueryID, w.PlanID, w.WaitCategory),
        w.QueryID,
        w.PlanID,
        ObjectName       = MAX(qm.ObjectName),
        WaitCategory     = w.WaitCategory,
        TotalWaitSeconds = CAST(SUM(w.TotalWaitMs) / 1000.0 AS decimal(28, 2)),
        AvgWaitSeconds   = CAST(AVG(w.AvgWaitMs) / 1000.0 AS decimal(18, 4)),
        Notes            = CONVERT(nvarchar(1000), NULL)
      FROM #WaitRaw AS w
     INNER JOIN #QueryMeta AS qm
        ON qm.QueryID = w.QueryID
     GROUP BY w.QueryID, w.PlanID, w.WaitCategory
     ORDER BY SUM(w.TotalWaitMs) DESC, w.QueryID, w.PlanID, w.WaitCategory
END
ELSE
BEGIN
    SELECT
        ReportSection    = CONVERT(varchar(40), 'WAIT_DETAIL'),
        RankOrder        = CONVERT(int, NULL),
        QueryID          = CONVERT(bigint, NULL),
        PlanID           = CONVERT(bigint, NULL),
        ObjectName       = CONVERT(nvarchar(500), NULL),
        WaitCategory     = CONVERT(nvarchar(60), NULL),
        TotalWaitSeconds = CONVERT(decimal(28, 2), NULL),
        AvgWaitSeconds   = CONVERT(decimal(18, 4), NULL),
        Notes            = ISNULL(@Note, N'No Query Store wait stats were found in the requested UTC window.')
END
SELECT
    ReportSection        = CONVERT(varchar(40), 'WORKLOAD_TREND'),
    TrendGrain           = @TrendGrain,
    BucketStartUtc       = CASE
                               WHEN @TrendGrain = 'hour'
                                   THEN DATEADD(hour, DATEDIFF(hour, CONVERT(datetime2, '20000101'), CONVERT(datetime2, SWITCHOFFSET(r.IntervalStart, '+00:00'))), CONVERT(datetime2, '20000101'))
                               ELSE CONVERT(datetime2, CONVERT(date, SWITCHOFFSET(r.IntervalStart, '+00:00')))
                           END,
    DistinctQueries      = COUNT(DISTINCT r.QueryID),
    Executions           = SUM(CASE WHEN r.ExecutionType = 0 THEN r.Executions ELSE CONVERT(bigint, 0) END),
    FailedExecutions     = SUM(CASE WHEN r.ExecutionType <> 0 THEN r.Executions ELSE CONVERT(bigint, 0) END),
    TotalDurationSeconds = CAST(SUM(CASE WHEN r.ExecutionType = 0 THEN r.TotalDurationUs ELSE 0 END) / 1000000.0 AS decimal(28, 2)),
    TotalCpuSeconds      = CAST(SUM(CASE WHEN r.ExecutionType = 0 THEN r.TotalCpuUs ELSE 0 END) / 1000000.0 AS decimal(28, 2)),
    TotalLogicalReads    = CAST(SUM(CASE WHEN r.ExecutionType = 0 THEN r.TotalLogicalReads ELSE 0 END) AS decimal(28, 1))
  FROM #Runtime AS r
 GROUP BY
    CASE
        WHEN @TrendGrain = 'hour'
            THEN DATEADD(hour, DATEDIFF(hour, CONVERT(datetime2, '20000101'), CONVERT(datetime2, SWITCHOFFSET(r.IntervalStart, '+00:00'))), CONVERT(datetime2, '20000101'))
        ELSE CONVERT(datetime2, CONVERT(date, SWITCHOFFSET(r.IntervalStart, '+00:00')))
    END
 ORDER BY BucketStartUtc
RETURN 0
GO

PRINT 'Procedure created successfully.'
GO
