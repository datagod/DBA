
USE [DBATools];
GO

CREATE OR ALTER PROCEDURE dbo.ReportTableActivity
    @CaptureID UNIQUEIDENTIFIER = NULL
AS
BEGIN
    SET NOCOUNT ON;

    -- Validate CaptureID only when one is specified
    IF @CaptureID IS NOT NULL
       AND NOT EXISTS
       (
           SELECT 1
           FROM dbo.TableActivitySnapshots
           WHERE CaptureID = @CaptureID
       )
    BEGIN
        RAISERROR('Specified CaptureID was not found.', 16, 1);
        RETURN;
    END;

    -- Ensure activity snapshots exist
    IF NOT EXISTS
    (
        SELECT 1
        FROM dbo.TableActivitySnapshots
    )
    BEGIN
        RAISERROR('No activity snapshots found.', 16, 1);
        RETURN;
    END;

    ;WITH Activity AS
    (
        SELECT
            DatabaseName,
            SchemaName,
            TableName,
            ObjectID,

            SUM(InsertDelta) AS TotalInserts,
            SUM(UpdateDelta) AS TotalUpdates,
            SUM(DeleteDelta) AS TotalDeletes,

            SUM(CASE
                WHEN InsertDelta IS NOT NULL
                THEN IntervalSeconds ELSE 0
            END) AS InsertSeconds,

            SUM(CASE
                WHEN UpdateDelta IS NOT NULL
                THEN IntervalSeconds ELSE 0
            END) AS UpdateSeconds,

            SUM(CASE
                WHEN DeleteDelta IS NOT NULL
                THEN IntervalSeconds ELSE 0
            END) AS DeleteSeconds,

            SUM(CASE
                WHEN UpdateDelta IS NOT NULL
                 AND DeleteDelta IS NOT NULL
                THEN UpdateDelta + DeleteDelta
                ELSE 0
            END) AS HistoryRows,

            SUM(CASE
                WHEN UpdateDelta IS NOT NULL
                 AND DeleteDelta IS NOT NULL
                THEN IntervalSeconds ELSE 0
            END) AS HistorySeconds

        FROM dbo.TableActivitySnapshots

        -- NULL means include ALL captures
        WHERE (@CaptureID IS NULL OR CaptureID = @CaptureID)

        GROUP BY
            DatabaseName,
            SchemaName,
            TableName,
            ObjectID

        HAVING
               COALESCE(SUM(InsertDelta), 0) > 0
            OR COALESCE(SUM(UpdateDelta), 0) > 0
            OR COALESCE(SUM(DeleteDelta), 0) > 0
    )
    SELECT
        CASE
            WHEN @CaptureID IS NULL THEN 'ALL'
            ELSE CONVERT(VARCHAR(36), @CaptureID)
        END AS CaptureID,

        DatabaseName,
        SchemaName,
        TableName,

        TotalInserts,
        TotalUpdates,
        TotalDeletes,

        CAST(
            TotalInserts * 3600.0 /
            NULLIF(InsertSeconds, 0)
            AS DECIMAL(19,2)
        ) AS InsertsPerHour,

        CAST(
            TotalUpdates * 3600.0 /
            NULLIF(UpdateSeconds, 0)
            AS DECIMAL(19,2)
        ) AS UpdatesPerHour,

        CAST(
            TotalDeletes * 3600.0 /
            NULLIF(DeleteSeconds, 0)
            AS DECIMAL(19,2)
        ) AS DeletesPerHour,

        CAST(
            HistoryRows * 3600.0 /
            NULLIF(HistorySeconds, 0)
            AS DECIMAL(19,2)
        ) AS EstimatedHistoryRowsPerHour,

        CAST(
            HistoryRows * 86400.0 /
            NULLIF(HistorySeconds, 0)
            AS DECIMAL(19,2)
        ) AS EstimatedHistoryRowsPerDay,

        CAST(
            HistoryRows * 2592000.0 /
            NULLIF(HistorySeconds, 0)
            AS DECIMAL(19,2)
        ) AS EstimatedHistoryRowsPer30Days

    FROM Activity

    ORDER BY
        EstimatedHistoryRowsPerHour DESC,
        SchemaName,
        TableName;

END;
GO
