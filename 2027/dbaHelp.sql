/*
  dbaHelp.sql
  2027 Advanced Procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.dbaHelp;
    EXEC dbo.dbaHelp @ProcedureName = N'dbaHelp';
    EXEC dbo.dbaHelp @Search = N'help';

  Lists the 2027 advanced procedures, what each one is for, whether it is
  installed in the current database, and how to call it. Pass @ProcedureName
  for full details, usage examples, and live sys.parameters metadata. Pass
  @Search to filter by keyword across name, category, or description.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID('dbo.dbaHelp') IS NOT NULL
BEGIN
    PRINT 'Dropping: dbaHelp'
    DROP PROCEDURE dbo.dbaHelp
END
GO

PRINT 'Creating: dbaHelp'
GO

CREATE PROCEDURE dbo.dbaHelp
(
    @ProcedureName sysname       = NULL,
    @Search        nvarchar(100) = NULL
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: December 27, 2026
-- Author:       William McEvoy
-- Description:  Catalog of the 2027 advanced procedures. With no arguments, returns a grid of
--               registered procedures, category, description, installation status, and example
--               EXEC calls. @ProcedureName returns full details, usage examples, and live
--               sys.parameters metadata. @Search filters by keyword across name, category, or
--               description. Installation status is read from sys.procedures in the current
--               database. Requires SQL Server 2019 (15.x) or later. Does not list procedures
--               outside the 2027 catalog.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: December 27, 2026
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON

DECLARE
    @MajorVersion   tinyint,
    @SchemaFilter   sysname,
    @NameFilter     sysname,
    @MatchCount     int,
    @DetailSchema   sysname,
    @DetailName     sysname,
    @DetailObjectId int,
    @HowToCall      nvarchar(400)

SET @MajorVersion = CONVERT(tinyint,
    LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)),
         NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))

IF @MajorVersion < 15
BEGIN
    RAISERROR('dbaHelp requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

IF @ProcedureName IS NOT NULL
BEGIN
    SET @ProcedureName = REPLACE(REPLACE(LTRIM(RTRIM(@ProcedureName)), N'[', N''), N']', N'')
    IF @ProcedureName = N''
        SET @ProcedureName = NULL
END

IF @Search IS NOT NULL
BEGIN
    SET @Search = LTRIM(RTRIM(@Search))
    IF @Search = N''
        SET @Search = NULL
    ELSE IF CHARINDEX(N'%', @Search) = 0 AND CHARINDEX(N'[', @Search) = 0
        SET @Search = N'%' + @Search + N'%'
END

SET @SchemaFilter = NULL
SET @NameFilter = @ProcedureName

IF @ProcedureName IS NOT NULL
   AND CHARINDEX(N'.', @ProcedureName) > 0
   AND CHARINDEX(N'%', @ProcedureName) = 0
   AND CHARINDEX(N'[', @ProcedureName) = 0
BEGIN
    SET @SchemaFilter = PARSENAME(@ProcedureName, 2)
    SET @NameFilter = PARSENAME(@ProcedureName, 1)
END

DECLARE @Catalog TABLE
(
    SortOrder     int            NOT NULL PRIMARY KEY,
    SchemaName    sysname        NOT NULL,
    ProcedureName sysname        NOT NULL,
    Category      nvarchar(40)   NOT NULL,
    Description   nvarchar(400)  NOT NULL,
    Parameters    nvarchar(500)  NOT NULL,
    HowToCall     nvarchar(400)  NOT NULL,
    Notes         nvarchar(1000) NULL
)

DECLARE @Usage TABLE
(
    ProcedureName sysname       NOT NULL,
    ExampleOrder  int           NOT NULL,
    ExampleCall   nvarchar(400) NOT NULL,
    PRIMARY KEY (ProcedureName, ExampleOrder)
)

INSERT INTO @Catalog
(
    SortOrder, SchemaName, ProcedureName, Category, Description, Parameters, HowToCall, Notes
)
VALUES
    -- 2027 catalog: add one VALUES row per new procedure. Keep SortOrder unique; dbaHelp stays 1.
    (1, N'dbo', N'dbaHelp', N'Help',
     N'Lists 2027 advanced procedures, explains what each is for, and shows how to call them.',
     N'@ProcedureName sysname = NULL, @Search nvarchar(100) = NULL',
     N'EXEC dbo.dbaHelp;',
     N'Pass @ProcedureName for full details and live sys.parameters metadata. Pass @Search to filter by keyword across name, category, or description.')
    --,(2, N'dbo', N'NextProcedure', N'Category', N'Description of what the procedure is for.', N'@Param type = default', N'EXEC dbo.NextProcedure;', N'Optional notes.')
;

INSERT INTO @Usage
(
    ProcedureName, ExampleOrder, ExampleCall
)
VALUES
    -- 2027 usage examples: add one or more EXEC rows per procedure. Keep ExampleOrder unique per name.
    (N'dbaHelp', 1, N'EXEC dbo.dbaHelp;'),
    (N'dbaHelp', 2, N'EXEC dbo.dbaHelp @ProcedureName = N''dbaHelp'';'),
    (N'dbaHelp', 3, N'EXEC dbo.dbaHelp @Search = N''help'';')
    --,(N'NextProcedure', 1, N'EXEC dbo.NextProcedure;')
;

DECLARE @Matches TABLE
(
    SortOrder     int            NOT NULL PRIMARY KEY,
    SchemaName    sysname        NOT NULL,
    ProcedureName sysname        NOT NULL,
    Category      nvarchar(40)   NOT NULL,
    Description   nvarchar(400)  NOT NULL,
    Parameters    nvarchar(500)  NOT NULL,
    HowToCall     nvarchar(400)  NOT NULL,
    Notes         nvarchar(1000) NULL,
    Installed     nvarchar(3)    NOT NULL,
    CreateDate    datetime       NULL,
    ModifyDate    datetime       NULL
)

INSERT INTO @Matches
(
    SortOrder, SchemaName, ProcedureName, Category, Description, Parameters, HowToCall, Notes,
    Installed, CreateDate, ModifyDate
)
SELECT
    c.SortOrder,
    c.SchemaName,
    c.ProcedureName,
    c.Category,
    c.Description,
    c.Parameters,
    c.HowToCall,
    c.Notes,
    Installed  = CASE WHEN p.object_id IS NOT NULL THEN N'Yes' ELSE N'No' END,
    CreateDate = p.create_date,
    ModifyDate = p.modify_date
FROM @Catalog AS c
LEFT JOIN sys.schemas AS s
    ON s.name = c.SchemaName
LEFT JOIN sys.procedures AS p
    ON p.schema_id = s.schema_id
   AND p.name = c.ProcedureName
WHERE (@SchemaFilter IS NULL OR c.SchemaName = @SchemaFilter)
  AND (
        @NameFilter IS NULL
        OR (
            (CHARINDEX(N'%', @NameFilter) > 0 OR CHARINDEX(N'[', @NameFilter) > 0)
            AND c.ProcedureName LIKE @NameFilter
           )
        OR (
            CHARINDEX(N'%', @NameFilter) = 0
            AND CHARINDEX(N'[', @NameFilter) = 0
            AND c.ProcedureName = @NameFilter
           )
      )
  AND (
        @Search IS NULL
        OR c.ProcedureName LIKE @Search
        OR c.Category LIKE @Search
        OR c.Description LIKE @Search
      )

SELECT @MatchCount = COUNT(*) FROM @Matches

IF @MatchCount = 0
BEGIN
    SELECT
        Message = CASE
            WHEN @ProcedureName IS NOT NULL AND @Search IS NOT NULL
                THEN N'No 2027 procedure matched @ProcedureName and @Search. Run EXEC dbo.dbaHelp; to list the catalog.'
            WHEN @ProcedureName IS NOT NULL
                THEN N'No 2027 procedure matched @ProcedureName. Run EXEC dbo.dbaHelp; to list the catalog.'
            WHEN @Search IS NOT NULL
                THEN N'No 2027 procedure matched @Search. Run EXEC dbo.dbaHelp; to list the catalog.'
            ELSE N'The 2027 catalog is empty.'
        END
    RETURN
END

IF @ProcedureName IS NOT NULL AND @MatchCount = 1
BEGIN
    SELECT
        @DetailSchema = SchemaName,
        @DetailName   = ProcedureName,
        @HowToCall    = HowToCall
    FROM @Matches

    SET @DetailObjectId = OBJECT_ID(QUOTENAME(@DetailSchema) + N'.' + QUOTENAME(@DetailName), N'P')

    SELECT
        ProcedureName,
        SchemaName,
        Category,
        Description,
        Installed,
        Parameters,
        HowToCall,
        Notes,
        CreateDate,
        ModifyDate
    FROM @Matches

    IF EXISTS (SELECT 1 FROM @Usage WHERE ProcedureName = @DetailName)
        SELECT ExampleOrder, ExampleCall
        FROM @Usage
        WHERE ProcedureName = @DetailName
        ORDER BY ExampleOrder
    ELSE
        SELECT ExampleOrder = 1, ExampleCall = @HowToCall

    IF @DetailObjectId IS NULL
        SELECT Message = N'This procedure is registered in the 2027 catalog but is not installed in the current database. Deploy the procedure, then run dbaHelp again for live sys.parameters metadata.'
    ELSE
        SELECT
            ParameterOrder   = p.parameter_id,
            ParameterName    = p.name,
            DataType         = TYPE_NAME(p.user_type_id),
            MaxLength        = CASE
                                   WHEN TYPE_NAME(p.user_type_id) IN (N'nvarchar', N'nchar') AND p.max_length > 0
                                       THEN p.max_length / 2
                                   ELSE p.max_length
                               END,
            Precision        = p.precision,
            Scale            = p.scale,
            IsOutput         = p.is_output
        FROM sys.parameters AS p
        WHERE p.object_id = @DetailObjectId
        ORDER BY p.parameter_id

    RETURN
END

SELECT
    ProcedureName,
    Category,
    Description,
    Installed,
    Parameters,
    HowToCall
FROM @Matches
ORDER BY SortOrder, ProcedureName
GO

PRINT 'Procedure created successfully.'
GO
