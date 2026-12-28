/*
  ProtectDatabaseDDL.sql
  2027 advanced procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.ProtectDatabaseDDL
         @Database = N'YourDatabase'

    EXEC dbo.ProtectDatabaseDDL
         @Database    = N'YourDatabase',
         @Action      = 'STATUS'

    EXEC dbo.ProtectDatabaseDDL
         @Database    = N'YourDatabase',
         @Action      = 'DISABLE'

    EXEC dbo.ProtectDatabaseDDL
         @Database    = N'YourDatabase',
         @Action      = 'DROP'

    EXEC dbo.ProtectDatabaseDDL
         @Database    = N'YourDatabase',
         @PreviewOnly = 1

  Adds and manages a database-level DDL trigger on a target database.
  The trigger blocks CREATE TABLE, ALTER TABLE, DROP TABLE, and table
  or table-column RENAME unless the current login is a sysadmin.
  The procedure lives in the tool database. The trigger is created in
  the target database named by @Database.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.ProtectDatabaseDDL') IS NOT NULL
BEGIN
    PRINT 'Dropping: ProtectDatabaseDDL'
    DROP PROCEDURE dbo.ProtectDatabaseDDL
END
GO

PRINT 'Creating: ProtectDatabaseDDL'
GO

CREATE PROCEDURE dbo.ProtectDatabaseDDL
(
    @Database    sysname      = NULL,
    @Action      varchar(20)  = 'ENABLE',
    @TriggerName sysname      = N'trg_ProtectDatabaseDDL_Tables',
    @PreviewOnly bit          = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: 2026-12-27
-- Author:       William McEvoy
-- Description:  Creates, updates, disables, drops, or reports a database DDL trigger that
--               prevents table changes unless the login is a member of sysadmin.
--               Requires SQL Server 2019 (15.x) or later. Does not protect against
--               TRUNCATE TABLE, index DDL, or permission changes.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: 2026-12-27
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
DECLARE
    @MajorVersion      tinyint,
    @ActionNorm        varchar(20),
    @DatabaseId        int,
    @StateDesc         nvarchar(60),
    @IsReadOnly        bit,
    @QuotedDatabase    nvarchar(260),
    @QuotedTrigger     nvarchar(260),
    @TriggerExists     bit,
    @IsDisabled        bit,
    @NameTaken         bit,
    @ActionPerformed   varchar(20),
    @Notes             nvarchar(400),
    @TriggerSql        nvarchar(max),
    @EnableSql         nvarchar(max),
    @DisableSql        nvarchar(max),
    @DropSql           nvarchar(max),
    @StatusSql         nvarchar(max),
    @ExecProc          nvarchar(300),
    @PrintChunk        nvarchar(max),
    @PrintOffset       int,
    @AlreadyExisted    bit
SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('ProtectDatabaseDDL requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
IF @Database IS NULL OR LTRIM(RTRIM(@Database)) = N''
BEGIN
    RAISERROR('ProtectDatabaseDDL requires @Database.', 16, 1)
    RETURN
END
SET @Database = LTRIM(RTRIM(@Database))
SET @QuotedDatabase = QUOTENAME(@Database)
IF @QuotedDatabase IS NULL
BEGIN
    RAISERROR('ProtectDatabaseDDL could not quote @Database.', 16, 1)
    RETURN
END
IF @TriggerName IS NULL OR LTRIM(RTRIM(@TriggerName)) = N''
    SET @TriggerName = N'trg_ProtectDatabaseDDL_Tables'
SET @TriggerName = LTRIM(RTRIM(@TriggerName))
SET @QuotedTrigger = QUOTENAME(@TriggerName)
IF @QuotedTrigger IS NULL
BEGIN
    RAISERROR('ProtectDatabaseDDL could not quote @TriggerName.', 16, 1)
    RETURN
END
IF @PreviewOnly IS NULL
    SET @PreviewOnly = 0
SET @ActionNorm = UPPER(LTRIM(RTRIM(ISNULL(@Action, 'ENABLE'))))
IF @ActionNorm IN ('ENABLE', 'CREATE')
    SET @ActionNorm = 'ENABLE'
ELSE IF @ActionNorm IN ('DROP', 'REMOVE')
    SET @ActionNorm = 'DROP'
ELSE IF @ActionNorm NOT IN ('DISABLE', 'STATUS')
BEGIN
    RAISERROR('ProtectDatabaseDDL @Action must be ENABLE, CREATE, DISABLE, DROP, REMOVE, or STATUS.', 16, 1)
    RETURN
END
SELECT
    @DatabaseId = d.database_id,
    @StateDesc  = d.state_desc,
    @IsReadOnly = d.is_read_only
FROM sys.databases AS d
WHERE d.name = @Database
IF @DatabaseId IS NULL
BEGIN
    RAISERROR('Database ''%s'' does not exist on this server.', 16, 1, @Database)
    RETURN
END
IF @DatabaseId IN (1, 2, 3, 4)
   OR @Database IN (N'master', N'model', N'msdb', N'tempdb')
BEGIN
    RAISERROR('ProtectDatabaseDDL does not manage system database ''%s''.', 16, 1, @Database)
    RETURN
END
IF @StateDesc <> N'ONLINE'
BEGIN
    RAISERROR('Database ''%s'' is not ONLINE (state %s).', 16, 1, @Database, @StateDesc)
    RETURN
END
IF HAS_DBACCESS(@Database) <> 1
BEGIN
    RAISERROR('The current login cannot access database ''%s''.', 16, 1, @Database)
    RETURN
END
IF @PreviewOnly = 0 AND @ActionNorm <> 'STATUS' AND ISNULL(@IsReadOnly, 0) = 1
BEGIN
    RAISERROR('Database ''%s'' is read-only. DDL trigger changes are not allowed.', 16, 1, @Database)
    RETURN
END
SET @TriggerExists = 0
SET @IsDisabled = NULL
SET @NameTaken = 0
SET @StatusSql = N'SELECT @TriggerExists = CASE WHEN t.parent_class = 0 THEN 1 ELSE @TriggerExists END, @IsDisabled = CASE WHEN t.parent_class = 0 THEN t.is_disabled ELSE @IsDisabled END, @NameTaken = CASE WHEN t.parent_class <> 0 THEN 1 ELSE @NameTaken END FROM ' + @QuotedDatabase + N'.sys.triggers AS t WHERE t.name = @TriggerName;'
EXEC sys.sp_executesql @StatusSql, N'@TriggerName sysname, @TriggerExists bit OUTPUT, @IsDisabled bit OUTPUT, @NameTaken bit OUTPUT', @TriggerName = @TriggerName, @TriggerExists = @TriggerExists OUTPUT, @IsDisabled = @IsDisabled OUTPUT, @NameTaken = @NameTaken OUTPUT
IF ISNULL(@NameTaken, 0) = 1 AND ISNULL(@TriggerExists, 0) = 0
BEGIN
    RAISERROR('Name ''%s'' is already used by a non-database trigger in ''%s''.', 16, 1, @TriggerName, @Database)
    RETURN
END
SET @AlreadyExisted = ISNULL(@TriggerExists, 0)
SET @TriggerSql = N'CREATE OR ALTER TRIGGER ' + @QuotedTrigger + N'
ON DATABASE
FOR CREATE_TABLE, ALTER_TABLE, DROP_TABLE, RENAME
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE
        @EventData         xml,
        @EventType         nvarchar(128),
        @SchemaName        sysname,
        @ObjectName        sysname,
        @ObjectType        nvarchar(128),
        @LoginName         sysname,
        @TsqlCommand       nvarchar(max),
        @TargetObjectName  sysname,
        @TargetObjectType  nvarchar(128),
        @NewObjectName     sysname,
        @ShouldBlock       bit,
        @ObjectLabel       nvarchar(512),
        @Msg               nvarchar(2048);
    SET @EventData = EVENTDATA();
    IF @EventData IS NULL
        RETURN;
    SET @EventType        = @EventData.value(N''(/EVENT_INSTANCE/EventType)[1]'', N''nvarchar(128)'');
    SET @SchemaName       = @EventData.value(N''(/EVENT_INSTANCE/SchemaName)[1]'', N''sysname'');
    SET @ObjectName       = @EventData.value(N''(/EVENT_INSTANCE/ObjectName)[1]'', N''sysname'');
    SET @ObjectType       = @EventData.value(N''(/EVENT_INSTANCE/ObjectType)[1]'', N''nvarchar(128)'');
    SET @LoginName        = @EventData.value(N''(/EVENT_INSTANCE/LoginName)[1]'', N''sysname'');
    SET @TsqlCommand      = @EventData.value(N''(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]'', N''nvarchar(max)'');
    SET @TargetObjectName = @EventData.value(N''(/EVENT_INSTANCE/TargetObjectName)[1]'', N''sysname'');
    SET @TargetObjectType = @EventData.value(N''(/EVENT_INSTANCE/TargetObjectType)[1]'', N''nvarchar(128)'');
    SET @NewObjectName    = @EventData.value(N''(/EVENT_INSTANCE/NewObjectName)[1]'', N''sysname'');
    SET @ShouldBlock = 0;
    IF @EventType IN (N''CREATE_TABLE'', N''ALTER_TABLE'', N''DROP_TABLE'')
        SET @ShouldBlock = 1;
    ELSE IF @EventType = N''RENAME''
    BEGIN
        IF @ObjectType IN (N''TABLE'')
            SET @ShouldBlock = 1;
        ELSE IF @ObjectType = N''OBJECT''
        BEGIN
            IF EXISTS
            (
                SELECT 1
                FROM sys.tables AS t
                WHERE t.is_ms_shipped = 0
                  AND t.schema_id = SCHEMA_ID(@SchemaName)
                  AND t.name IN (@ObjectName, @NewObjectName)
            )
                SET @ShouldBlock = 1;
        END
        ELSE IF @ObjectType = N''COLUMN''
        BEGIN
            IF UPPER(ISNULL(@TargetObjectType, N'''')) = N''TABLE''
                SET @ShouldBlock = 1;
            ELSE IF ISNULL(@TargetObjectType, N'''') = N''''
            BEGIN
                IF @TargetObjectName IS NOT NULL
                   AND EXISTS
                   (
                       SELECT 1
                       FROM sys.tables AS t
                       WHERE t.is_ms_shipped = 0
                         AND t.schema_id = SCHEMA_ID(@SchemaName)
                         AND t.name = @TargetObjectName
                   )
                    SET @ShouldBlock = 1;
                ELSE IF @TargetObjectName IS NULL
                    SET @ShouldBlock = 1;
            END
        END
    END
    IF @ShouldBlock = 1 AND ISNULL(IS_SRVROLEMEMBER(''sysadmin''), 0) <> 1
    BEGIN
        IF @EventType = N''RENAME'' AND @ObjectType = N''COLUMN''
            SET @ObjectLabel = ISNULL(@SchemaName, N''?'') + N''.'' + ISNULL(@TargetObjectName, N''?'') + N''.'' + ISNULL(@ObjectName, N''?'');
        ELSE IF @EventType = N''RENAME''
            SET @ObjectLabel = ISNULL(@SchemaName, N''?'') + N''.'' + ISNULL(@ObjectName, ISNULL(@NewObjectName, N''?'')) + N'' -> '' + ISNULL(@NewObjectName, N''?'');
        ELSE
            SET @ObjectLabel = ISNULL(@SchemaName, N''?'') + N''.'' + ISNULL(@ObjectName, N''?'');
        SET @Msg = N''ProtectDatabaseDDL blocked '' + ISNULL(@EventType, N''DDL'')
                 + N'' on '' + @ObjectLabel
                 + N'' ('' + ISNULL(@ObjectType, N''OBJECT'') + N'')''
                 + N'' by login '' + ISNULL(@LoginName, SUSER_SNAME())
                 + N''. sysadmin membership is required for table DDL changes.'';
        SET @Msg = REPLACE(@Msg, N''%'', N''%%'');
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        RAISERROR(@Msg, 16, 1);
    END
END'
SET @EnableSql  = N'ENABLE TRIGGER ' + @QuotedTrigger + N' ON DATABASE;'
SET @DisableSql = N'DISABLE TRIGGER ' + @QuotedTrigger + N' ON DATABASE;'
SET @DropSql    = N'DROP TRIGGER ' + @QuotedTrigger + N' ON DATABASE;'
SET @ExecProc   = @QuotedDatabase + N'.sys.sp_executesql'
IF @PreviewOnly = 1 AND @ActionNorm <> 'STATUS'
BEGIN
    SET @ActionPerformed = 'PREVIEW'
    SET @Notes = N'Preview only. DDL was printed and not executed.'
    PRINT 'ProtectDatabaseDDL preview for ' + @QuotedDatabase + N', action ' + @ActionNorm + N':'
    IF @ActionNorm = 'ENABLE'
        SET @PrintChunk = @TriggerSql + NCHAR(13) + NCHAR(10) + N'GO' + NCHAR(13) + NCHAR(10) + @EnableSql
    ELSE IF @ActionNorm = 'DISABLE'
        SET @PrintChunk = @DisableSql
    ELSE
        SET @PrintChunk = @DropSql
    SET @PrintOffset = 1
    WHILE @PrintOffset <= LEN(@PrintChunk)
    BEGIN
        PRINT SUBSTRING(@PrintChunk, @PrintOffset, 4000)
        SET @PrintOffset = @PrintOffset + 4000
    END
    SELECT
        DatabaseName    = @Database,
        TriggerName     = @TriggerName,
        ActionPerformed = @ActionPerformed,
        TriggerExists   = ISNULL(@TriggerExists, 0),
        IsDisabled      = @IsDisabled,
        Notes           = @Notes
    RETURN
END
IF @ActionNorm = 'STATUS'
BEGIN
    SET @ActionPerformed = 'STATUS'
    IF ISNULL(@TriggerExists, 0) = 0
        SET @Notes = N'Trigger does not exist on the target database.'
    ELSE IF ISNULL(@IsDisabled, 0) = 1
        SET @Notes = N'Trigger exists and is disabled.'
    ELSE
        SET @Notes = N'Trigger exists and is enabled.'
    IF ISNULL(@IsReadOnly, 0) = 1
        SET @Notes = @Notes + N' Database is read-only.'
END
ELSE IF @ActionNorm = 'ENABLE'
BEGIN
    EXEC @ExecProc @TriggerSql
    EXEC @ExecProc @EnableSql
    IF @AlreadyExisted = 1
    BEGIN
        SET @ActionPerformed = 'UPDATED'
        SET @Notes = N'Trigger existed and was updated, then enabled.'
    END
    ELSE
    BEGIN
        SET @ActionPerformed = 'CREATED'
        SET @Notes = N'Trigger was created and enabled.'
    END
END
ELSE IF @ActionNorm = 'DISABLE'
BEGIN
    IF ISNULL(@TriggerExists, 0) = 0
    BEGIN
        RAISERROR('Trigger ''%s'' does not exist on database ''%s''.', 16, 1, @TriggerName, @Database)
        RETURN
    END
    EXEC @ExecProc @DisableSql
    SET @ActionPerformed = 'DISABLED'
    SET @Notes = N'Trigger was disabled. Table DDL is no longer blocked.'
END
ELSE IF @ActionNorm = 'DROP'
BEGIN
    IF ISNULL(@TriggerExists, 0) = 0
    BEGIN
        SET @ActionPerformed = 'DROPPED'
        SET @Notes = N'Trigger did not exist. No drop was required.'
    END
    ELSE
    BEGIN
        EXEC @ExecProc @DropSql
        SET @ActionPerformed = 'DROPPED'
        SET @Notes = N'Trigger was dropped from the target database.'
    END
END
SET @TriggerExists = 0
SET @IsDisabled = NULL
SET @NameTaken = 0
EXEC sys.sp_executesql @StatusSql, N'@TriggerName sysname, @TriggerExists bit OUTPUT, @IsDisabled bit OUTPUT, @NameTaken bit OUTPUT', @TriggerName = @TriggerName, @TriggerExists = @TriggerExists OUTPUT, @IsDisabled = @IsDisabled OUTPUT, @NameTaken = @NameTaken OUTPUT
SELECT
    DatabaseName    = @Database,
    TriggerName     = @TriggerName,
    ActionPerformed = @ActionPerformed,
    TriggerExists   = ISNULL(@TriggerExists, 0),
    IsDisabled      = @IsDisabled,
    Notes           = @Notes
GO

PRINT 'Procedure created successfully.'
GO
