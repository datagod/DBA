/*
  FindAudits.sql
  2027

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.FindAudits
    EXEC dbo.FindAudits @IncludeDisabled = 0
    EXEC dbo.FindAudits @AuditPath = N'C:\Audits'

  Lists configured SQL Server Audits and the .sqlaudit files that are
  available on disk. Result set 1 is the server audit catalog, including
  file-target settings, current status, and linked server and database
  audit specifications. Result set 2 is every .sqlaudit file found in
  the configured file-audit folders, plus @AuditPath when that value is
  supplied. Each file row includes an ExamineAudits command that can be
  copied into SSMS.

  Folder enumeration uses sys.dm_os_enumerate_filesystem. A missing
  folder or a permission error on one folder is reported and skipped.
  The procedure does not read audit file contents. Use ExamineAudits
  for that.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.FindAudits') IS NOT NULL
BEGIN
    PRINT 'Dropping: FindAudits'
    DROP PROCEDURE dbo.FindAudits
END
GO

PRINT 'Creating: FindAudits'
GO

CREATE PROCEDURE dbo.FindAudits
(
    @AuditPath       nvarchar(4000) = NULL,
    @IncludeDisabled bit            = 1
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Lists configured SQL Server Audits and available .sqlaudit files. Result set 1
--               covers sys.server_audits, file-target settings, runtime status, and linked
--               server and database audit specifications. Result set 2 enumerates .sqlaudit
--               files in each configured log_file_path and in @AuditPath when supplied.
--               Requires SQL Server 2019 or later. Does not read audit records.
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
    @MajorVersion       tinyint,
    @ProductVersion     varchar(30),
    @DirectoryPath      nvarchar(4000),
    @ScanDirectory      nvarchar(4000),
    @RowID              int,
    @DatabaseName       sysname,
    @Sql                nvarchar(max),
    @ErrMsg             nvarchar(4000),
    @CanReadCatalog     bit,
    @CanReadStatus      bit,
    @CanEnumerate       bit
---------------------------------------------------------------------
-- Version: SQL Server 2019 (15.x) or later                        --
---------------------------------------------------------------------
SET @ProductVersion = CONVERT(varchar(30), SERVERPROPERTY('ProductVersion'))
SET @MajorVersion = CONVERT(tinyint,
    LEFT(@ProductVersion, NULLIF(CHARINDEX('.', @ProductVersion), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('FindAudits requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END
---------------------------------------------------------------------
-- Parameters                                                      --
---------------------------------------------------------------------
IF @IncludeDisabled IS NULL
    SET @IncludeDisabled = 1
SET @AuditPath = NULLIF(LTRIM(RTRIM(@AuditPath)), N'')
IF @AuditPath IS NOT NULL
BEGIN
    WHILE LEN(@AuditPath) > 1 AND RIGHT(@AuditPath, 1) IN (N'\', N'/')
        SET @AuditPath = LEFT(@AuditPath, LEN(@AuditPath) - 1)
    IF LEN(@AuditPath) = 2 AND RIGHT(@AuditPath, 1) = N':'
        SET @AuditPath = @AuditPath + N'\'
END
---------------------------------------------------------------------
-- Permissions                                                     --
---------------------------------------------------------------------
SET @CanReadCatalog = 0
SET @CanReadStatus = 0
SET @CanEnumerate = 0
IF ISNULL(HAS_PERMS_BY_NAME(N'sys.server_audits', N'OBJECT', N'SELECT'), 0) = 1
    SET @CanReadCatalog = 1
IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 1
BEGIN
    SET @CanReadCatalog = 1
    SET @CanReadStatus = 1
    SET @CanEnumerate = 1
END
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER SECURITY STATE'), 0) = 1
    SET @CanReadStatus = 1
IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 1
    SET @CanEnumerate = 1
---------------------------------------------------------------------
-- Staging                                                         --
---------------------------------------------------------------------
IF OBJECT_ID('tempdb..#AuditStatus') IS NOT NULL
    DROP TABLE #AuditStatus
CREATE TABLE #AuditStatus
(
    audit_id         int            NOT NULL PRIMARY KEY,
    status_desc      nvarchar(256)  NULL,
    audit_file_path  nvarchar(260)  NULL,
    audit_file_size  bigint         NULL
)
IF OBJECT_ID('tempdb..#ServerSpecs') IS NOT NULL
    DROP TABLE #ServerSpecs
CREATE TABLE #ServerSpecs
(
    audit_guid           uniqueidentifier NOT NULL,
    specification_name   sysname          NOT NULL,
    is_state_enabled     tinyint          NULL
)
IF OBJECT_ID('tempdb..#DatabaseSpecs') IS NOT NULL
    DROP TABLE #DatabaseSpecs
CREATE TABLE #DatabaseSpecs
(
    audit_guid           uniqueidentifier NOT NULL,
    database_name        sysname          NOT NULL,
    specification_name   sysname          NOT NULL,
    is_state_enabled     bit              NULL
)
IF OBJECT_ID('tempdb..#Databases') IS NOT NULL
    DROP TABLE #Databases
CREATE TABLE #Databases
(
    database_name sysname NOT NULL PRIMARY KEY
)
IF OBJECT_ID('tempdb..#ScanFolders') IS NOT NULL
    DROP TABLE #ScanFolders
CREATE TABLE #ScanFolders
(
    RowID          int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    DirectoryPath  nvarchar(4000)    NOT NULL,
    SourceName     nvarchar(128)     NOT NULL
)
IF OBJECT_ID('tempdb..#AuditFiles') IS NOT NULL
    DROP TABLE #AuditFiles
CREATE TABLE #AuditFiles
(
    FullFilePath      nvarchar(4000) NOT NULL,
    DirectoryPath     nvarchar(4000) NULL,
    FileName          nvarchar(260)  NULL,
    SizeMB            decimal(18, 2) NULL,
    LastModifiedTime  datetime       NULL
)
IF OBJECT_ID('tempdb..#ScanErrors') IS NOT NULL
    DROP TABLE #ScanErrors
CREATE TABLE #ScanErrors
(
    DirectoryPath  nvarchar(4000) NOT NULL,
    ErrorMessage   nvarchar(4000) NULL
)
---------------------------------------------------------------------
-- Catalog: audits, status, specifications                         --
---------------------------------------------------------------------
IF @CanReadStatus = 1
BEGIN
    BEGIN TRY
        INSERT INTO #AuditStatus (audit_id, status_desc, audit_file_path, audit_file_size)
        SELECT
            s.audit_id,
            s.status_desc,
            s.audit_file_path,
            s.audit_file_size
          FROM sys.dm_server_audit_status AS s
    END TRY
    BEGIN CATCH
        SET @CanReadStatus = 0
        PRINT 'FindAudits could not read sys.dm_server_audit_status. ' + ERROR_MESSAGE()
    END CATCH
END
ELSE
    PRINT 'FindAudits needs VIEW SERVER SECURITY STATE to read sys.dm_server_audit_status. Status columns will be NULL.'
IF @CanReadCatalog = 1
BEGIN
    BEGIN TRY
        INSERT INTO #ServerSpecs (audit_guid, specification_name, is_state_enabled)
        SELECT
            sas.audit_guid,
            sas.name,
            sas.is_state_enabled
          FROM sys.server_audit_specifications AS sas
    END TRY
    BEGIN CATCH
        PRINT 'FindAudits could not read sys.server_audit_specifications. ' + ERROR_MESSAGE()
    END CATCH
    INSERT INTO #Databases (database_name)
    SELECT d.name
      FROM sys.databases AS d
     WHERE d.state_desc = N'ONLINE'
       AND HAS_DBACCESS(d.name) = 1
    SET @DatabaseName = N''
    WHILE 1 = 1
    BEGIN
        SELECT @DatabaseName = MIN(database_name)
          FROM #Databases
         WHERE database_name > @DatabaseName
        IF @DatabaseName IS NULL
            BREAK
        SET @Sql = N'
INSERT INTO #DatabaseSpecs (audit_guid, database_name, specification_name, is_state_enabled)
SELECT das.audit_guid, @DatabaseName, das.name, das.is_state_enabled
  FROM ' + QUOTENAME(@DatabaseName) + N'.sys.database_audit_specifications AS das;'
        BEGIN TRY
            EXEC sys.sp_executesql @Sql, N'@DatabaseName sysname', @DatabaseName = @DatabaseName
        END TRY
        BEGIN CATCH
            PRINT 'FindAudits could not read database audit specifications in '
                + @DatabaseName + '. ' + ERROR_MESSAGE()
        END CATCH
    END
END
ELSE
    PRINT 'FindAudits needs VIEW ANY DEFINITION or ALTER ANY SERVER AUDIT to read sys.server_audits. Result set 1 will be empty.'
---------------------------------------------------------------------
-- Result set 1: configured server audits                          --
---------------------------------------------------------------------
PRINT ' '
PRINT 'FIND AUDITS'
PRINT '==========='
PRINT ' '
IF @CanReadCatalog = 1
BEGIN
    SELECT
        AuditName = a.name,
        Enabled = CONVERT(bit, a.is_state_enabled),
        Destination = a.type_desc,
        LogFilePath = fa.log_file_path,
        CurrentAuditFile = st.audit_file_path,
        AuditFileSizeMB = CONVERT(decimal(18, 2), CONVERT(float, st.audit_file_size) / 1048576e0),
        MaxFileSizeMB = fa.max_file_size,
        MaxRolloverFiles = fa.max_rollover_files,
        StatusDesc = st.status_desc,
        FilterPredicate = COALESCE(fa.predicate, a.predicate),
        ServerAuditSpecifications = srv.SpecificationList,
        DatabaseAuditSpecifications = db.SpecificationList
      FROM sys.server_audits AS a
      LEFT JOIN sys.server_file_audits AS fa
        ON fa.audit_id = a.audit_id
      LEFT JOIN #AuditStatus AS st
        ON st.audit_id = a.audit_id
     OUTER APPLY
     (
        SELECT SpecificationList =
            STRING_AGG(
                CONVERT(nvarchar(max), ss.specification_name
                    + CASE WHEN ss.is_state_enabled = 1 THEN N'' ELSE N' (disabled)' END),
                N'; ')
            WITHIN GROUP (ORDER BY ss.specification_name)
          FROM #ServerSpecs AS ss
         WHERE ss.audit_guid = a.audit_guid
     ) AS srv
     OUTER APPLY
     (
        SELECT SpecificationList =
            STRING_AGG(
                CONVERT(nvarchar(max), ds.database_name + N'.' + ds.specification_name
                    + CASE WHEN ds.is_state_enabled = 1 THEN N'' ELSE N' (disabled)' END),
                N'; ')
            WITHIN GROUP (ORDER BY ds.database_name, ds.specification_name)
          FROM #DatabaseSpecs AS ds
         WHERE ds.audit_guid = a.audit_guid
     ) AS db
     WHERE (@IncludeDisabled = 1 OR a.is_state_enabled = 1)
     ORDER BY a.name
END
ELSE
BEGIN
    SELECT
        AuditName = CONVERT(sysname, NULL),
        Enabled = CONVERT(bit, NULL),
        Destination = CONVERT(nvarchar(60), NULL),
        LogFilePath = CONVERT(nvarchar(260), NULL),
        CurrentAuditFile = CONVERT(nvarchar(260), NULL),
        AuditFileSizeMB = CONVERT(decimal(18, 2), NULL),
        MaxFileSizeMB = CONVERT(bigint, NULL),
        MaxRolloverFiles = CONVERT(int, NULL),
        StatusDesc = CONVERT(nvarchar(256), NULL),
        FilterPredicate = CONVERT(nvarchar(3000), NULL),
        ServerAuditSpecifications = CONVERT(nvarchar(max), NULL),
        DatabaseAuditSpecifications = CONVERT(nvarchar(max), NULL)
     WHERE 1 = 0
END
---------------------------------------------------------------------
-- Folders to scan                                                 --
---------------------------------------------------------------------
IF @CanReadCatalog = 1
BEGIN
    INSERT INTO #ScanFolders (DirectoryPath, SourceName)
    SELECT DISTINCT
        DirectoryPath =
            CASE
                WHEN LEN(p.NormalizedPath) = 2 AND RIGHT(p.NormalizedPath, 1) = N':'
                THEN p.NormalizedPath + N'\'
                ELSE p.NormalizedPath
            END,
        SourceName = N'Configured audit'
      FROM sys.server_file_audits AS fa
     CROSS APPLY
     (
        SELECT TrimmedPath =
            CASE
                WHEN RIGHT(LTRIM(RTRIM(fa.log_file_path)), 1) IN (N'\', N'/')
                 AND LEN(LTRIM(RTRIM(fa.log_file_path))) > 1
                THEN LEFT(LTRIM(RTRIM(fa.log_file_path)), LEN(LTRIM(RTRIM(fa.log_file_path))) - 1)
                ELSE LTRIM(RTRIM(fa.log_file_path))
            END
     ) AS t
     CROSS APPLY
     (
        SELECT NormalizedPath = NULLIF(t.TrimmedPath, N'')
     ) AS p
     WHERE fa.log_file_path IS NOT NULL
       AND p.NormalizedPath IS NOT NULL
END
IF @AuditPath IS NOT NULL
   AND NOT EXISTS (
        SELECT 1
          FROM #ScanFolders AS f
         WHERE f.DirectoryPath = @AuditPath
   )
BEGIN
    INSERT INTO #ScanFolders (DirectoryPath, SourceName)
    VALUES (@AuditPath, N'@AuditPath')
END
---------------------------------------------------------------------
-- Result set 2: .sqlaudit files on disk                           --
---------------------------------------------------------------------
IF @CanEnumerate = 0
BEGIN
    PRINT 'FindAudits needs VIEW SERVER STATE to call sys.dm_os_enumerate_filesystem. File listing skipped.'
END
ELSE
BEGIN
    SET @RowID = 0
    WHILE 1 = 1
    BEGIN
        SELECT @RowID = MIN(RowID)
          FROM #ScanFolders
         WHERE RowID > @RowID
        IF @RowID IS NULL
            BREAK
        SELECT @DirectoryPath = DirectoryPath
          FROM #ScanFolders
         WHERE RowID = @RowID
        SET @ScanDirectory = @DirectoryPath
        BEGIN TRY
            INSERT INTO #AuditFiles
            (
                FullFilePath,
                DirectoryPath,
                FileName,
                SizeMB,
                LastModifiedTime
            )
            SELECT
                fs.full_filesystem_path,
                fs.parent_directory,
                fs.file_or_directory_name,
                CONVERT(decimal(18, 2), CONVERT(float, fs.size_in_bytes) / 1048576e0),
                fs.last_write_time
              FROM sys.dm_os_enumerate_filesystem(@ScanDirectory, N'*.sqlaudit') AS fs
             WHERE fs.is_directory = 0
               AND NOT EXISTS (
                    SELECT 1
                      FROM #AuditFiles AS af
                     WHERE af.FullFilePath = fs.full_filesystem_path
               )
        END TRY
        BEGIN CATCH
            SET @ErrMsg = ERROR_MESSAGE()
            INSERT INTO #ScanErrors (DirectoryPath, ErrorMessage)
            VALUES (@DirectoryPath, @ErrMsg)
            PRINT 'FindAudits could not scan ' + @DirectoryPath + '. ' + @ErrMsg
        END CATCH
    END
END
SELECT
    FullFilePath = af.FullFilePath,
    DirectoryPath = af.DirectoryPath,
    FileName = af.FileName,
    SizeMB = af.SizeMB,
    LastModifiedTime = af.LastModifiedTime,
    ExamineCommand = N'EXEC dbo.ExamineAudits @AuditFilePath = N'''
                   + REPLACE(af.FullFilePath, N'''', N'''''')
                   + N''';'
  FROM #AuditFiles AS af
 ORDER BY
    af.DirectoryPath,
    af.FileName,
    af.FullFilePath
IF NOT EXISTS (SELECT 1 FROM #ScanFolders)
    PRINT 'No file-audit folders were found. Pass @AuditPath to scan an additional directory.'
ELSE IF NOT EXISTS (SELECT 1 FROM #AuditFiles) AND NOT EXISTS (SELECT 1 FROM #ScanErrors)
    PRINT 'No .sqlaudit files were found in the scanned folders.'
GO

IF OBJECT_ID('dbo.FindAudits') IS NOT NULL
    PRINT 'Procedure created successfully.'
ELSE
    PRINT 'Procedure NOT created.'
GO
