
CREATE OR ALTER PROCEDURE dbo.ReportArchivedTables
(
    @PrimaryName SYSNAME,
    @ArchiveName SYSNAME
)
AS
BEGIN
    SET NOCOUNT ON;

    -------------------------------------------------------
    -- Validate databases
    -------------------------------------------------------

    IF DB_ID(@PrimaryName) IS NULL
    BEGIN
        RAISERROR('Primary database does not exist.', 16, 1);
        RETURN;
    END;

    IF DB_ID(@ArchiveName) IS NULL
    BEGIN
        RAISERROR('Archive database does not exist.', 16, 1);
        RETURN;
    END;

    -------------------------------------------------------
    -- Build dynamic SQL
    -------------------------------------------------------

    DECLARE @SQL NVARCHAR(MAX);

    SET @SQL = N'
    ;WITH ArchiveTables AS
    (
        SELECT
            s.name AS SchemaName,
            t.name AS TableName
        FROM ' + QUOTENAME(@ArchiveName) + N'.sys.tables t
        INNER JOIN ' + QUOTENAME(@ArchiveName) + N'.sys.schemas s
            ON t.schema_id = s.schema_id
        WHERE t.is_ms_shipped = 0
    ),
    PrimaryTables AS
    (
        SELECT
            s.name AS SchemaName,
            t.name AS TableName,
            t.object_id AS ObjectID
        FROM ' + QUOTENAME(@PrimaryName) + N'.sys.tables t
        INNER JOIN ' + QUOTENAME(@PrimaryName) + N'.sys.schemas s
            ON t.schema_id = s.schema_id
        WHERE t.is_ms_shipped = 0
    ),
    TriggerInfo AS
    (
        SELECT
            tr.parent_id AS ObjectID,
            tr.name AS TriggerName,
            tr.is_disabled AS IsDisabled,
            sm.definition AS TriggerDefinition
        FROM ' + QUOTENAME(@PrimaryName) + N'.sys.triggers tr
        INNER JOIN ' + QUOTENAME(@PrimaryName) + N'.sys.sql_modules sm
            ON tr.object_id = sm.object_id
        WHERE tr.parent_class = 1
    )
    SELECT
        p.SchemaName,
        p.TableName,
        tr.TriggerName,

        CASE
            WHEN tr.TriggerName IS NULL
                THEN ''NO TRIGGER''

            WHEN tr.IsDisabled = 1
                THEN ''DISABLED''

            WHEN tr.TriggerDefinition LIKE
                 ''%'' + @ArchiveName + ''.%''
                THEN ''ARCHIVED''

            WHEN tr.TriggerDefinition LIKE
                 ''%['' + @ArchiveName + '']%''
                THEN ''ARCHIVED''

            ELSE ''NOT ARCHIVED''
        END AS ArchiveStatus,

        CASE
            WHEN tr.IsDisabled = 1 THEN 0
            WHEN tr.TriggerDefinition LIKE
                 ''%'' + @ArchiveName + ''.%''
                THEN 1
            WHEN tr.TriggerDefinition LIKE
                 ''%['' + @ArchiveName + '']%''
                THEN 1
            ELSE 0
        END AS IsArchived

    FROM ArchiveTables a

    INNER JOIN PrimaryTables p
        ON a.SchemaName = p.SchemaName
       AND a.TableName = p.TableName

    LEFT JOIN TriggerInfo tr
        ON p.ObjectID = tr.ObjectID

    ORDER BY
        p.SchemaName,
        p.TableName,
        tr.TriggerName;
    ';

    -------------------------------------------------------
    -- Execute report
    -------------------------------------------------------

    EXEC sys.sp_executesql
        @SQL,
        N'@ArchiveName SYSNAME',
        @ArchiveName = @ArchiveName;

END;
GO