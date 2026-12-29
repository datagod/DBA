CREATE OR ALTER PROCEDURE dbo.GetTableMetadata
(
    @TableList NVARCHAR(MAX)
)
AS
BEGIN
    SET NOCOUNT ON;

    -------------------------------------------------------------------------
    -- Parse input list into temp table
    -------------------------------------------------------------------------
    CREATE TABLE #RequestedTables
    (
        TableName SYSNAME PRIMARY KEY
    );

    INSERT INTO #RequestedTables (TableName)
    SELECT DISTINCT
        LTRIM(RTRIM(value))
    FROM STRING_SPLIT(@TableList, ',')
    WHERE LTRIM(RTRIM(value)) <> '';

    -------------------------------------------------------------------------
    -- RESULT SET #1
    -- Column Metadata
    -------------------------------------------------------------------------
    SELECT
        DB_NAME() AS DatabaseName,
        s.name AS SchemaName,
        t.name AS TableName,

        CASE t.temporal_type
            WHEN 0 THEN 'NON_TEMPORAL_TABLE'
            WHEN 1 THEN 'HISTORY_TABLE'
            WHEN 2 THEN 'SYSTEM_VERSIONED_TEMPORAL_TABLE'
        END AS TemporalType,

        hs.name AS HistorySchemaName,
        ht.name AS HistoryTableName,

        c.column_id AS ColumnOrder,
        c.name AS ColumnName,

        CASE
            WHEN ty.name IN ('varchar','char')
                THEN ty.name + '(' +
                     CASE
                         WHEN c.max_length = -1 THEN 'MAX'
                         ELSE CAST(c.max_length AS VARCHAR(10))
                     END + ')'

            WHEN ty.name IN ('nvarchar','nchar')
                THEN ty.name + '(' +
                     CASE
                         WHEN c.max_length = -1 THEN 'MAX'
                         ELSE CAST(c.max_length / 2 AS VARCHAR(10))
                     END + ')'

            WHEN ty.name IN ('decimal','numeric')
                THEN ty.name + '(' +
                     CAST(c.precision AS VARCHAR(10)) + ',' +
                     CAST(c.scale AS VARCHAR(10)) + ')'

            WHEN ty.name IN ('datetime2','datetimeoffset','time')
                THEN ty.name + '(' +
                     CAST(c.scale AS VARCHAR(10)) + ')'

            ELSE ty.name
        END AS DataType,

        c.max_length AS MaxLength,
        c.precision,
        c.scale,
        c.is_nullable,
        c.is_identity,
        c.is_computed,
        c.is_hidden,

        CASE c.generated_always_type
            WHEN 0 THEN NULL
            WHEN 1 THEN 'AS_ROW_START'
            WHEN 2 THEN 'AS_ROW_END'
            WHEN 5 THEN 'AS_TRANSACTION_ID_START'
            WHEN 6 THEN 'AS_TRANSACTION_ID_END'
            WHEN 7 THEN 'AS_SEQUENCE_NUMBER_START'
            WHEN 8 THEN 'AS_SEQUENCE_NUMBER_END'
        END AS GeneratedAlwaysType,

        dc.definition AS DefaultDefinition,

        CASE
            WHEN pk.column_id IS NOT NULL THEN 1
            ELSE 0
        END AS IsPrimaryKey

    FROM #RequestedTables rt
    INNER JOIN sys.tables t
        ON t.name = rt.TableName
    INNER JOIN sys.schemas s
        ON t.schema_id = s.schema_id
    INNER JOIN sys.columns c
        ON t.object_id = c.object_id
    INNER JOIN sys.types ty
        ON c.user_type_id = ty.user_type_id
    LEFT JOIN sys.tables ht
        ON t.history_table_id = ht.object_id
    LEFT JOIN sys.schemas hs
        ON ht.schema_id = hs.schema_id
    LEFT JOIN sys.default_constraints dc
        ON c.default_object_id = dc.object_id
    LEFT JOIN
    (
        SELECT
            ic.object_id,
            ic.column_id
        FROM sys.indexes i
        INNER JOIN sys.index_columns ic
            ON i.object_id = ic.object_id
            AND i.index_id = ic.index_id
        WHERE i.is_primary_key = 1
    ) pk
        ON c.object_id = pk.object_id
        AND c.column_id = pk.column_id
    ORDER BY
        s.name,
        t.name,
        c.column_id;

    -------------------------------------------------------------------------
    -- RESULT SET #2
    -- Table-Level Metadata / Temporal Inventory
    -------------------------------------------------------------------------
    SELECT
        DB_NAME() AS DatabaseName,
        s.name AS SchemaName,
        t.name AS TableName,

        CASE t.temporal_type
            WHEN 0 THEN 'NON_TEMPORAL_TABLE'
            WHEN 1 THEN 'HISTORY_TABLE'
            WHEN 2 THEN 'SYSTEM_VERSIONED_TEMPORAL_TABLE'
        END AS TemporalType,

        hs.name AS HistorySchemaName,
        ht.name AS HistoryTableName,

        ps.name AS PeriodStartColumn,
        pe.name AS PeriodEndColumn,

        pk.name AS PrimaryKeyName,
        ix.name AS ClusteredIndexName,

        t.history_retention_period,
        t.history_retention_period_unit_desc,

        t.create_date,
        t.modify_date

    FROM #RequestedTables rt
    INNER JOIN sys.tables t
        ON t.name = rt.TableName
    INNER JOIN sys.schemas s
        ON t.schema_id = s.schema_id

    LEFT JOIN sys.tables ht
        ON t.history_table_id = ht.object_id
    LEFT JOIN sys.schemas hs
        ON ht.schema_id = hs.schema_id

    LEFT JOIN sys.periods p
        ON p.object_id = t.object_id

    LEFT JOIN sys.columns ps
        ON ps.object_id = p.object_id
        AND ps.column_id = p.start_column_id

    LEFT JOIN sys.columns pe
        ON pe.object_id = p.object_id
        AND pe.column_id = p.end_column_id

    LEFT JOIN sys.key_constraints pk
        ON pk.parent_object_id = t.object_id
        AND pk.type = 'PK'

    LEFT JOIN sys.indexes ix
        ON ix.object_id = t.object_id
        AND ix.index_id = 1

    ORDER BY
        s.name,
        t.name;

    DROP TABLE #RequestedTables;
END
GO


GO 
EXEC dbo.GetTableMetadata
    @TableList = 'customer,customertype,department,employee,employmentstatus,jobtitle,payfrequency,salary';
