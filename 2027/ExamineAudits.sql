/*
  ExamineAudits.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.ExamineAudits @AuditFilePath = N'C:\Audits\*.sqlaudit'
    EXEC dbo.ExamineAudits @AuditFilePath = N'C:\Audits', @Days = 7
    EXEC dbo.ExamineAudits @AuditFilePath = N'C:\Audits\LoginAudit.sqlaudit', @Level = 'detailed', @FailedOnly = 1, @TopN = 200

  Reads one .sqlaudit file, or a wildcard set such as
  C:\Audits\*.sqlaudit, with sys.fn_get_audit_file. A folder path with
  no file name or wildcard is treated as that folder plus *.sqlaudit.

  @Level = 'default' returns an overview and summaries by action,
  principal, and database / target object. @Level = 'detailed' returns
  the overview and chronological audit records. @TopN limits the
  detailed rows (default 500). @TopN = 0 returns every matching row.

  event_time in the audit file is UTC. @Days filters against UTC.
  duration_milliseconds is not present on every SQL Server 2019
  instance. DurationSeconds is populated only when that column exists.
  FindAudits lists configured audits and the files on disk.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.ExamineAudits') IS NOT NULL
BEGIN
    PRINT 'Dropping: ExamineAudits'
    DROP PROCEDURE dbo.ExamineAudits
END
GO

PRINT 'Creating: ExamineAudits'
GO

CREATE PROCEDURE dbo.ExamineAudits
(
    @AuditFilePath  nvarchar(4000),
    @Level          varchar(20)  = 'default',
    @Days           int          = NULL,
    @ActionId       varchar(10)  = NULL,
    @PrincipalName  sysname      = NULL,
    @DatabaseName   sysname      = NULL,
    @FailedOnly     bit          = 0,
    @TopN           int          = 500
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Summarizes or lists records from a SQL Server audit file or wildcard path.
--               Default level returns an overview plus action, principal, and object summaries.
--               Detailed level returns the overview plus chronological audit records.
--               Requires SQL Server 2019 or later. SQL Server 2019 needs CONTROL SERVER to
--               read audit files. SQL Server 2022 and later need VIEW SERVER SECURITY AUDIT.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON
SET XACT_ABORT OFF
---------------------------------------------------------------------
-- Locals                                                          --
---------------------------------------------------------------------
DECLARE
    @MajorVersion     tinyint,
    @ProductVersion   varchar(30),
    @Message          nvarchar(max),
    @ResolvedPath     nvarchar(260),
    @PathSeparator    nchar(1),
    @CutoffTime       datetime2(7),
    @HasDuration      bit,
    @DurationExpr     nvarchar(200),
    @Sql              nvarchar(max),
    @RowLimit         int,
    @EngineEdition    int,
    @CanReadAudit     bit
---------------------------------------------------------------------
-- Version: SQL Server 2019 (15.x) or later                        --
---------------------------------------------------------------------
SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint,
    LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('ExamineAudits requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
---------------------------------------------------------------------
-- Parameters                                                      --
---------------------------------------------------------------------
SET @AuditFilePath = NULLIF(LTRIM(RTRIM(@AuditFilePath)), N'')
IF @AuditFilePath IS NULL
BEGIN
    RAISERROR('@AuditFilePath is required. Pass a .sqlaudit file, a folder, or a wildcard such as C:\Audits\*.sqlaudit.', 16, 1)
    RETURN
END
IF LEN(@AuditFilePath) > 260
BEGIN
    RAISERROR('sys.fn_get_audit_file accepts a file pattern of at most 260 characters.', 16, 1)
    RETURN
END
SET @Level = LOWER(NULLIF(LTRIM(RTRIM(@Level)), ''))
IF @Level IS NULL
    SET @Level = 'default'
IF @Level NOT IN ('default', 'detailed')
BEGIN
    RAISERROR('@Level must be ''default'' or ''detailed''.', 16, 1)
    RETURN
END
IF @Days IS NOT NULL AND @Days < 0
BEGIN
    RAISERROR('@Days must be NULL (every event in the file) or a non-negative lookback in days.', 16, 1)
    RETURN
END
SET @ActionId = NULLIF(LTRIM(RTRIM(@ActionId)), '')
SET @PrincipalName = NULLIF(LTRIM(RTRIM(@PrincipalName)), N'')
SET @DatabaseName = NULLIF(LTRIM(RTRIM(@DatabaseName)), N'')
IF @FailedOnly IS NULL
    SET @FailedOnly = 0
IF @TopN IS NULL
    SET @TopN = 500
IF @TopN < 0
BEGIN
    RAISERROR('@TopN must be 0 (every matching event) or a positive row limit.', 16, 1)
    RETURN
END
---------------------------------------------------------------------
-- Resolve folder, file, or wildcard                               --
---------------------------------------------------------------------
SET @ResolvedPath = @AuditFilePath
WHILE LEN(@ResolvedPath) > 1 AND RIGHT(@ResolvedPath, 1) IN (N'\', N'/')
    SET @ResolvedPath = LEFT(@ResolvedPath, LEN(@ResolvedPath) - 1)
IF LEN(@ResolvedPath) = 2 AND RIGHT(@ResolvedPath, 1) = N':'
    SET @ResolvedPath = @ResolvedPath + N'\'
SET @PathSeparator = CASE
                         WHEN CHARINDEX(N'/', @ResolvedPath) > 0
                          AND CHARINDEX(N'\', @ResolvedPath) = 0
                         THEN N'/'
                         ELSE N'\'
                     END
IF CHARINDEX(N'*', @ResolvedPath) = 0
   AND CHARINDEX(N'?', @ResolvedPath) = 0
   AND LOWER(RIGHT(@ResolvedPath, 9)) <> N'.sqlaudit'
BEGIN
    IF RIGHT(@ResolvedPath, 1) NOT IN (N'\', N'/')
        SET @ResolvedPath = @ResolvedPath + @PathSeparator
    SET @ResolvedPath = @ResolvedPath + N'*.sqlaudit'
END
IF LEN(@ResolvedPath) > 260
BEGIN
    RAISERROR('sys.fn_get_audit_file accepts a file pattern of at most 260 characters.', 16, 1)
    RETURN
END
IF @Days IS NULL
    SET @CutoffTime = NULL
ELSE
    SET @CutoffTime = DATEADD(DAY, -@Days, SYSUTCDATETIME())
---------------------------------------------------------------------
-- Permissions                                                     --
---------------------------------------------------------------------
SET @CanReadAudit = 0
IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
    SET @CanReadAudit = 1
ELSE IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'CONTROL SERVER'), 0) = 1
    SET @CanReadAudit = 1
ELSE IF @MajorVersion >= 16
    AND ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER SECURITY AUDIT'), 0) = 1
    SET @CanReadAudit = 1
IF @CanReadAudit = 0
BEGIN
    SET @Message = N'ExamineAudits cannot read audit files with the current login. '
                 + N'SQL Server 2019 requires CONTROL SERVER. '
                 + N'SQL Server 2022 and later require VIEW SERVER SECURITY AUDIT.'
    PRINT @Message
    SELECT Message = @Message
    RETURN
END
---------------------------------------------------------------------
-- duration_milliseconds is Azure SQL Database / Managed Instance. --
-- Probe the function metadata so SQL Server 2019 on-premises does --
-- not reference a column that is not guaranteed to exist.         --
---------------------------------------------------------------------
SET @HasDuration = 0
SET @EngineEdition = CONVERT(int, SERVERPROPERTY('EngineEdition'))
BEGIN TRY
    IF EXISTS (
        SELECT 1
          FROM sys.dm_exec_describe_first_result_set(
                   N'SELECT duration_milliseconds FROM sys.fn_get_audit_file(@ProbePath, DEFAULT, DEFAULT);',
                   N'@ProbePath nvarchar(260)',
                   0) AS d
         WHERE d.name = N'duration_milliseconds'
           AND d.error_number IS NULL
    )
        SET @HasDuration = 1
END TRY
BEGIN CATCH
    SET @HasDuration = 0
END CATCH
IF @HasDuration = 0 AND @EngineEdition IN (5, 8)
    SET @HasDuration = 1
IF @HasDuration = 1
    SET @DurationExpr = N'CONVERT(decimal(23, 3), CONVERT(float, af.duration_milliseconds) / 1000e0)'
ELSE
    SET @DurationExpr = N'CONVERT(decimal(23, 3), NULL)'
---------------------------------------------------------------------
-- Staging                                                         --
---------------------------------------------------------------------
IF OBJECT_ID('tempdb..#AuditEvents') IS NOT NULL
    DROP TABLE #AuditEvents
CREATE TABLE #AuditEvents
(
    event_time               datetime2(7)   NOT NULL,
    sequence_number          int            NOT NULL,
    action_id                varchar(4)     NOT NULL,
    action_name              nvarchar(128)  NULL,
    class_type               varchar(2)     NULL,
    class_type_desc          nvarchar(35)   NULL,
    succeeded                bit            NOT NULL,
    server_principal_name    sysname        NULL,
    database_principal_name  sysname        NULL,
    database_name            sysname        NULL,
    schema_name              sysname        NULL,
    object_name              sysname        NULL,
    client_ip                nvarchar(128)  NULL,
    application_name         nvarchar(128)  NULL,
    host_name                nvarchar(128)  NULL,
    session_id               smallint       NULL,
    DurationSeconds          decimal(23, 3) NULL,
    statement                nvarchar(4000) NULL,
    file_name                nvarchar(260)  NULL
)
IF OBJECT_ID('tempdb..#ActionNames') IS NOT NULL
    DROP TABLE #ActionNames
CREATE TABLE #ActionNames
(
    action_id    varchar(4)    NOT NULL PRIMARY KEY,
    action_name  nvarchar(128) NOT NULL
)
INSERT INTO #ActionNames (action_id, action_name)
SELECT
    aa.action_id,
    MIN(aa.name)
  FROM sys.dm_audit_actions AS aa
 WHERE aa.action_id IS NOT NULL
   AND aa.action_in_log = 1
 GROUP BY aa.action_id
---------------------------------------------------------------------
-- Load matching audit records                                     --
---------------------------------------------------------------------
SET @Sql = N'
INSERT INTO #AuditEvents
(
    event_time, sequence_number, action_id, action_name, class_type, class_type_desc,
    succeeded, server_principal_name, database_principal_name, database_name,
    schema_name, object_name, client_ip, application_name, host_name, session_id,
    DurationSeconds, statement, file_name
)
SELECT
    af.event_time,
    af.sequence_number,
    af.action_id,
    an.action_name,
    af.class_type,
    ct.class_type_desc,
    af.succeeded,
    af.server_principal_name,
    af.database_principal_name,
    af.database_name,
    af.schema_name,
    af.object_name,
    af.client_ip,
    af.application_name,
    af.host_name,
    af.session_id,
    ' + @DurationExpr + N',
    af.statement,
    af.file_name
  FROM sys.fn_get_audit_file(@ResolvedPath, DEFAULT, DEFAULT) AS af
  LEFT JOIN #ActionNames AS an
    ON an.action_id = af.action_id
  LEFT JOIN sys.dm_audit_class_type_map AS ct
    ON ct.class_type = af.class_type
 WHERE (@CutoffTime IS NULL OR af.event_time >= @CutoffTime)
   AND (@ActionId IS NULL OR af.action_id = @ActionId)
   AND (
            @PrincipalName IS NULL
         OR af.server_principal_name = @PrincipalName
         OR af.database_principal_name = @PrincipalName
       )
   AND (@DatabaseName IS NULL OR af.database_name = @DatabaseName)
   AND (@FailedOnly = 0 OR af.succeeded = 0);'
BEGIN TRY
    EXEC sys.sp_executesql
        @Sql,
        N'@ResolvedPath nvarchar(260), @CutoffTime datetime2(7), @ActionId varchar(10), @PrincipalName sysname, @DatabaseName sysname, @FailedOnly bit',
        @ResolvedPath = @ResolvedPath,
        @CutoffTime = @CutoffTime,
        @ActionId = @ActionId,
        @PrincipalName = @PrincipalName,
        @DatabaseName = @DatabaseName,
        @FailedOnly = @FailedOnly
END TRY
BEGIN CATCH
    SET @Message = N'ExamineAudits could not read ' + @ResolvedPath + N'. ' + ERROR_MESSAGE()
    PRINT @Message
    SELECT Message = @Message
    RETURN
END CATCH
---------------------------------------------------------------------
-- Overview                                                        --
---------------------------------------------------------------------
PRINT ' '
PRINT 'EXAMINE AUDITS'
PRINT '=============='
PRINT ' '
PRINT 'File pattern: ' + @ResolvedPath
PRINT 'event_time values are UTC.'
IF @HasDuration = 0
    PRINT 'duration_milliseconds is not available on this instance. DurationSeconds is NULL.'
SELECT
    FilePattern = @ResolvedPath,
    EventCount = COUNT(*),
    FailedCount = ISNULL(SUM(CASE WHEN succeeded = 0 THEN 1 ELSE 0 END), 0),
    EarliestEventTime = MIN(event_time),
    LatestEventTime = MAX(event_time),
    DistinctPrincipals = COUNT(DISTINCT server_principal_name),
    DistinctDatabases = COUNT(DISTINCT database_name),
    DistinctActions = COUNT(DISTINCT action_id)
  FROM #AuditEvents
IF @Level = 'default'
BEGIN
    SELECT
        ActionId = action_id,
        ActionName = MAX(action_name),
        SucceededCount = SUM(CASE WHEN succeeded = 1 THEN 1 ELSE 0 END),
        FailedCount = SUM(CASE WHEN succeeded = 0 THEN 1 ELSE 0 END),
        DistinctPrincipals = COUNT(DISTINCT server_principal_name),
        FirstSeen = MIN(event_time),
        LastSeen = MAX(event_time)
      FROM #AuditEvents
     GROUP BY action_id
     ORDER BY
        FailedCount DESC,
        COUNT(*) DESC,
        action_id
    SELECT
        ServerPrincipalName = server_principal_name,
        TotalEvents = COUNT(*),
        FailedEvents = SUM(CASE WHEN succeeded = 0 THEN 1 ELSE 0 END),
        DistinctActions = COUNT(DISTINCT action_id),
        DistinctDatabases = COUNT(DISTINCT database_name),
        FirstSeen = MIN(event_time),
        LastSeen = MAX(event_time)
      FROM #AuditEvents
     GROUP BY server_principal_name
     ORDER BY
        FailedEvents DESC,
        COUNT(*) DESC,
        server_principal_name
    SELECT
        DatabaseName = database_name,
        SchemaName = schema_name,
        ObjectName = object_name,
        TotalEvents = COUNT(*),
        FailedEvents = SUM(CASE WHEN succeeded = 0 THEN 1 ELSE 0 END),
        DistinctPrincipals = COUNT(DISTINCT server_principal_name),
        DistinctActions = COUNT(DISTINCT action_id),
        FirstSeen = MIN(event_time),
        LastSeen = MAX(event_time)
      FROM #AuditEvents
     GROUP BY
        database_name,
        schema_name,
        object_name
     ORDER BY
        COUNT(*) DESC,
        FailedEvents DESC,
        database_name,
        schema_name,
        object_name
END
ELSE
BEGIN
    IF @TopN = 0
        SET @RowLimit = 2147483647
    ELSE
        SET @RowLimit = @TopN
    SELECT TOP (@RowLimit)
        EventTime = event_time,
        ActionId = action_id,
        ActionName = action_name,
        ClassTypeDesc = class_type_desc,
        Succeeded = succeeded,
        ServerPrincipalName = server_principal_name,
        DatabasePrincipalName = database_principal_name,
        DatabaseName = database_name,
        SchemaName = schema_name,
        ObjectName = object_name,
        ClientIp = client_ip,
        ApplicationName = application_name,
        HostName = host_name,
        SessionId = session_id,
        DurationSeconds = DurationSeconds,
        Statement = statement,
        FileName = file_name,
        SequenceNumber = sequence_number
      FROM #AuditEvents
     ORDER BY
        event_time,
        sequence_number,
        file_name
END
GO

IF OBJECT_ID('dbo.ExamineAudits') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
