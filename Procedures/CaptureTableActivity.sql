
CREATE OR ALTER PROCEDURE dbo.CaptureTableActivity
    @DatabaseName SYSNAME,
    @TimeInterval INT,       -- Minutes between snapshots
    @Duration INT            -- Total duration in minutes
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    ------------------------------------------------------------
    -- Validate parameters
    ------------------------------------------------------------

    IF @DatabaseName IS NULL
       OR DB_ID(@DatabaseName) IS NULL
    BEGIN
        THROW 50001,
            'Specified database does not exist or is not accessible.', 1;
    END;

    IF @TimeInterval IS NULL
       OR @TimeInterval < 1
       OR @TimeInterval > 1439
    BEGIN
        THROW 50002,
            'TimeInterval must be between 1 and 1439 minutes.', 1;
    END;

    IF @Duration IS NULL
       OR @Duration < 1
       OR @Duration > 10080
    BEGIN
        THROW 50003,
            'Duration must be between 1 and 10080 minutes.', 1;
    END;

    ------------------------------------------------------------
    -- Create snapshot table if necessary
    ------------------------------------------------------------

    IF OBJECT_ID('dbo.TableActivitySnapshots', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.TableActivitySnapshots
        (
            SnapshotID BIGINT IDENTITY(1,1) PRIMARY KEY,
            CaptureID UNIQUEIDENTIFIER NOT NULL,
            DatabaseName SYSNAME NOT NULL,
            SnapshotTime DATETIME2(3) NOT NULL,
            SchemaName SYSNAME NOT NULL,
            TableName SYSNAME NOT NULL,
            ObjectID INT NOT NULL,
            InsertCount BIGINT NOT NULL,
            UpdateCount BIGINT NOT NULL,
            DeleteCount BIGINT NOT NULL,
            IntervalSeconds INT NULL,
            InsertDelta BIGINT NULL,
            UpdateDelta BIGINT NULL,
            DeleteDelta BIGINT NULL
        );

        CREATE INDEX IX_TableActivitySnapshots_Capture
        ON dbo.TableActivitySnapshots
        (
            CaptureID,
            ObjectID,
            SnapshotTime
        );
    END;

    ------------------------------------------------------------
    -- Create capture-session table if necessary
    ------------------------------------------------------------

    IF OBJECT_ID('dbo.TableActivityCaptureSessions', 'U') IS NULL
    BEGIN
        CREATE TABLE dbo.TableActivityCaptureSessions
        (
            CaptureID UNIQUEIDENTIFIER NOT NULL PRIMARY KEY,
            DatabaseName SYSNAME NOT NULL,
            StartTime DATETIME2(3) NOT NULL,
            EndTime DATETIME2(3) NULL,
            TimeInterval INT NOT NULL,
            Duration INT NOT NULL,
            Status VARCHAR(20) NOT NULL,
            ErrorMessage NVARCHAR(4000) NULL
        );
    END;

    ------------------------------------------------------------
    -- Add sample timing columns if missing
    -- Supports existing capture-session tables
    ------------------------------------------------------------

    IF COL_LENGTH(
        'dbo.TableActivityCaptureSessions',
        'FirstSnapshotTime'
    ) IS NULL
    BEGIN
        ALTER TABLE dbo.TableActivityCaptureSessions
        ADD FirstSnapshotTime DATETIME2(3) NULL;
    END;

    IF COL_LENGTH(
        'dbo.TableActivityCaptureSessions',
        'LastSnapshotTime'
    ) IS NULL
    BEGIN
        ALTER TABLE dbo.TableActivityCaptureSessions
        ADD LastSnapshotTime DATETIME2(3) NULL;
    END;

    ------------------------------------------------------------
    -- Initialize capture
    ------------------------------------------------------------

    DECLARE
        @CaptureID UNIQUEIDENTIFIER = NEWID(),
        @StartTime DATETIME2(3) = SYSDATETIME(),
        @EndTime DATETIME2(3),
        @SnapshotTime DATETIME2(3),
        @PreviousTime DATETIME2(3) = NULL,
        @FirstSnapshotTime DATETIME2(3) = NULL,
        @LastSnapshotTime DATETIME2(3) = NULL,
        @IntervalSeconds INT,
        @Delay VARCHAR(12),
        @SQL NVARCHAR(MAX),
        @RemainingSeconds INT,
        @WaitSeconds INT;

    SET @EndTime = DATEADD(MINUTE, @Duration, @StartTime);

    ------------------------------------------------------------
    -- Create temporary snapshot tables
    ------------------------------------------------------------

    CREATE TABLE #CurrentSnapshot
    (
        ObjectID INT NOT NULL PRIMARY KEY,
        SchemaName SYSNAME NOT NULL,
        TableName SYSNAME NOT NULL,
        InsertCount BIGINT NOT NULL,
        UpdateCount BIGINT NOT NULL,
        DeleteCount BIGINT NOT NULL
    );

    CREATE TABLE #PreviousSnapshot
    (
        ObjectID INT NOT NULL PRIMARY KEY,
        InsertCount BIGINT NOT NULL,
        UpdateCount BIGINT NOT NULL,
        DeleteCount BIGINT NOT NULL
    );

    ------------------------------------------------------------
    -- Partition-safe DMV query
    --
    -- Only heap/clustered index activity is counted.
    -- All partitions are aggregated into one row per table.
    ------------------------------------------------------------

    SET @SQL = N'
        USE ' + QUOTENAME(@DatabaseName) + N';

        ;WITH IndexActivity AS
        (
            SELECT
                ios.object_id,
                SUM(ios.leaf_insert_count) AS InsertCount,
                SUM(ios.leaf_update_count) AS UpdateCount,
                SUM(ios.leaf_delete_count) AS DeleteCount
            FROM sys.dm_db_index_operational_stats
            (
                DB_ID(),
                NULL,
                NULL,
                NULL
            ) AS ios
            WHERE ios.index_id IN (0, 1)
            GROUP BY ios.object_id
        )
        INSERT INTO #CurrentSnapshot
        (
            ObjectID,
            SchemaName,
            TableName,
            InsertCount,
            UpdateCount,
            DeleteCount
        )
        SELECT
            t.object_id,
            s.name,
            t.name,
            COALESCE(a.InsertCount, 0),
            COALESCE(a.UpdateCount, 0),
            COALESCE(a.DeleteCount, 0)
        FROM sys.tables AS t
        INNER JOIN sys.schemas AS s
            ON t.schema_id = s.schema_id
        LEFT JOIN IndexActivity AS a
            ON t.object_id = a.object_id
        WHERE t.is_ms_shipped = 0;
    ';

    ------------------------------------------------------------
    -- Register capture session
    ------------------------------------------------------------

    INSERT INTO dbo.TableActivityCaptureSessions
    (
        CaptureID,
        DatabaseName,
        StartTime,
        TimeInterval,
        Duration,
        Status
    )
    VALUES
    (
        @CaptureID,
        @DatabaseName,
        @StartTime,
        @TimeInterval,
        @Duration,
        'Running'
    );

    ------------------------------------------------------------
    -- Capture loop
    ------------------------------------------------------------

    BEGIN TRY

        WHILE 1 = 1
        BEGIN

            TRUNCATE TABLE #CurrentSnapshot;

            ----------------------------------------------------
            -- Read current counters
            ----------------------------------------------------

            EXEC sys.sp_executesql @SQL;

            SET @SnapshotTime = SYSDATETIME();

            ----------------------------------------------------
            -- Track actual sample times
            ----------------------------------------------------

            IF @FirstSnapshotTime IS NULL
                SET @FirstSnapshotTime = @SnapshotTime;

            SET @LastSnapshotTime = @SnapshotTime;

            ----------------------------------------------------
            -- Calculate deltas after first snapshot
            ----------------------------------------------------

            IF @PreviousTime IS NOT NULL
            BEGIN

                SET @IntervalSeconds =
                    DATEDIFF(
                        SECOND,
                        @PreviousTime,
                        @SnapshotTime
                    );

                ------------------------------------------------
                -- Save only tables with actual activity
                ------------------------------------------------

                INSERT INTO dbo.TableActivitySnapshots
                (
                    CaptureID,
                    DatabaseName,
                    SnapshotTime,
                    SchemaName,
                    TableName,
                    ObjectID,
                    InsertCount,
                    UpdateCount,
                    DeleteCount,
                    IntervalSeconds,
                    InsertDelta,
                    UpdateDelta,
                    DeleteDelta
                )
                SELECT
                    @CaptureID,
                    @DatabaseName,
                    @SnapshotTime,
                    c.SchemaName,
                    c.TableName,
                    c.ObjectID,
                    c.InsertCount,
                    c.UpdateCount,
                    c.DeleteCount,
                    @IntervalSeconds,

                    c.InsertCount - p.InsertCount,
                    c.UpdateCount - p.UpdateCount,
                    c.DeleteCount - p.DeleteCount

                FROM #CurrentSnapshot AS c
                INNER JOIN #PreviousSnapshot AS p
                    ON c.ObjectID = p.ObjectID

                WHERE
                    -- Reject counter resets
                    c.InsertCount >= p.InsertCount
                    AND c.UpdateCount >= p.UpdateCount
                    AND c.DeleteCount >= p.DeleteCount

                    -- Require actual activity
                    AND
                    (
                           c.InsertCount > p.InsertCount
                        OR c.UpdateCount > p.UpdateCount
                        OR c.DeleteCount > p.DeleteCount
                    );

            END;

            ----------------------------------------------------
            -- Save current counters as next baseline
            ----------------------------------------------------

            TRUNCATE TABLE #PreviousSnapshot;

            INSERT INTO #PreviousSnapshot
            (
                ObjectID,
                InsertCount,
                UpdateCount,
                DeleteCount
            )
            SELECT
                ObjectID,
                InsertCount,
                UpdateCount,
                DeleteCount
            FROM #CurrentSnapshot;

            SET @PreviousTime = @SnapshotTime;

            ----------------------------------------------------
            -- Stop when duration reached
            ----------------------------------------------------

            IF SYSDATETIME() >= @EndTime
                BREAK;

            ----------------------------------------------------
            -- Calculate next wait
            --
            -- Never wait beyond requested duration.
            ----------------------------------------------------

            SET @RemainingSeconds =
                DATEDIFF(
                    SECOND,
                    SYSDATETIME(),
                    @EndTime
                );

            SET @WaitSeconds =
                CASE
                    WHEN @RemainingSeconds < @TimeInterval * 60
                    THEN @RemainingSeconds
                    ELSE @TimeInterval * 60
                END;

            IF @WaitSeconds <= 0
                BREAK;

            SET @Delay =
                CONVERT(
                    VARCHAR(8),
                    DATEADD(
                        SECOND,
                        @WaitSeconds,
                        CAST('00:00:00' AS DATETIME)
                    ),
                    108
                );

            WAITFOR DELAY @Delay;

        END;

        --------------------------------------------------------
        -- Mark capture complete
        --------------------------------------------------------

        UPDATE dbo.TableActivityCaptureSessions
        SET
            EndTime = SYSDATETIME(),
            FirstSnapshotTime = @FirstSnapshotTime,
            LastSnapshotTime = @LastSnapshotTime,
            Status = 'Completed'
        WHERE CaptureID = @CaptureID;

    END TRY
    BEGIN CATCH

        --------------------------------------------------------
        -- Record failure
        --------------------------------------------------------

        UPDATE dbo.TableActivityCaptureSessions
        SET
            EndTime = SYSDATETIME(),
            FirstSnapshotTime = @FirstSnapshotTime,
            LastSnapshotTime = @LastSnapshotTime,
            Status = 'Failed',
            ErrorMessage = ERROR_MESSAGE()
        WHERE CaptureID = @CaptureID;

        THROW;

    END CATCH;

    ------------------------------------------------------------
    -- Return capture information
    ------------------------------------------------------------

    SELECT
        CaptureID,
        DatabaseName,
        StartTime,
        EndTime,
        FirstSnapshotTime,
        LastSnapshotTime,
        TimeInterval AS TimeIntervalMinutes,
        Duration AS DurationMinutes,
        Status
    FROM dbo.TableActivityCaptureSessions
    WHERE CaptureID = @CaptureID;

END;
GO


