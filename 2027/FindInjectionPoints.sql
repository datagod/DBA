/*
  FindInjectionPoints.sql
  2027 advanced procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.FindInjectionPoints
    EXEC dbo.FindInjectionPoints @Database = N'YourDatabase'
    EXEC dbo.FindInjectionPoints @Database = N'YourDatabase', @SchemaName = N'dbo', @ProcedureName = N'YourProcedure'
    EXEC dbo.FindInjectionPoints @Database = N'YourDatabase', @MinCriticality = N'High'
    EXEC dbo.FindInjectionPoints @Database = N'YourDatabase', @ShowProgress = 0

  Scans stored procedures that have at least one input parameter for dynamic SQL
  that concatenates an input parameter into a string and then executes that
  string. That includes EXEC/EXECUTE of a built variable, inline
  EXEC/EXECUTE('...' + @param), and sp_executesql with or without a parameter
  list when an input parameter is concatenated into the command text. An input
  parameter copied into a local alias is treated as that parameter. CONCAT()
  counts as concatenation. Comments are stripped before matching so commented-out
  code is ignored. Procedures with no input parameters are not loaded. The
  initial load keeps only candidate procedures that have input parameters and
  could contain a reportable EXEC/EXECUTE or sp_executesql form. A definition is
  imported only when EXEC or EXECUTE is followed by '(' or '@', allowing spaces,
  tabs, newlines, and comments in between, or when the definition contains
  sp_executesql. Ordinary EXEC calls of other procedures are not imported.
  Progress messages are sent with RAISERROR ... WITH NOWAIT so they appear
  immediately in the client Messages tab. Pass @ShowProgress = 0 to suppress them.

  Criticality
    Critical  EXEC/EXECUTE of concatenated SQL, and a string input parameter
              (varchar/nvarchar/char/nchar/text/ntext/sysname) is concatenated
              without QUOTENAME or quote-doubling.
    High      EXEC/EXECUTE concatenates a non-string input parameter, or
              sp_executesql concatenates an input parameter into the command
              text, or a string parameter is concatenated only after REPLACE
              quote-doubling.
    Low       Every matched input parameter is wrapped with QUOTENAME.

  Result columns: DatabaseName, SchemaName, ProcedureName, FullName, LineNumber,
  Criticality, FindingReason, MatchedParameters, DynamicSqlSnippet, RecommendedAction.
  Ordered Critical first, then schema and procedure name.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID(N'dbo.FindInjectionPoints', N'P') IS NOT NULL
BEGIN
    PRINT 'Dropping: FindInjectionPoints'
    DROP PROCEDURE dbo.FindInjectionPoints
END
GO

PRINT 'Creating: FindInjectionPoints'
GO

CREATE PROCEDURE dbo.FindInjectionPoints
(
    @Database       sysname     = NULL,
    @SchemaName     sysname     = NULL,
    @ProcedureName  sysname     = NULL,
    @MinCriticality varchar(20) = NULL,
    @ShowProgress   bit         = 1
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: 2026-12-27
-- Author:       William McEvoy
-- Description:  Scans stored procedures that have input parameters for dynamic SQL that
--               concatenates an input parameter into a command string and then executes it.
--               Reports EXEC/EXECUTE of a concatenated string or variable and sp_executesql
--               whose command text concatenates an input parameter, ranks each finding, and
--               recommends parameterized sp_executesql with named parameters. Requires SQL
--               Server 2019 (15.x) or later. Does not rewrite code; use dbo.FixInjectionPoints
--               to generate a safer procedure definition.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: 2026-12-27
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
-- Version:      1.1
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Speed up scanning by buffering comment-strip and string-blanking output, and by
--               padding parser text once instead of concatenating the full definition on every
--               character or newline check. Detection rules are unchanged.
---------------------------------------------------------------------------------------------------
-- Version:      1.2
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Skip procedures that cannot contain the dynamic SQL forms v1.1 reports, and
--               replace per-character comment stripping and string blanking with a span scanner
--               that copies or blanks whole quoted, bracketed, and comment regions. Findings,
--               line numbers, and snippets stay the same.
---------------------------------------------------------------------------------------------------
-- Version:      1.3
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Report scan progress immediately in the client, skip loading procedures that
--               cannot contain a reportable dynamic SQL form, cache assignment text for each
--               dynamic SQL variable, and replace the remaining per-character EXEC, sp_executesql,
--               and assignment walks with span jumps. Findings stay the same as v1.2.
---------------------------------------------------------------------------------------------------
-- Version:      1.4
-- Date Revised: December 28, 2026
-- Author:       William McEvoy
-- Reason:       Report only dynamic SQL that concatenates an input parameter and then executes
--               that string. Skip procedures that have no input parameters before their
--               definitions are loaded. Drop findings that do not match an input parameter,
--               including static dynamic SQL and concatenations of unrelated local variables.
--               Existing parameters, result columns, and @ShowProgress behavior stay the same.
--               Import a definition only when it contains sp_executesql or EXEC/EXECUTE
--               followed by '(' or '@' after whitespace or comments. Ordinary procedure
--               calls are not imported. Findings stay the same.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON

DECLARE
    @MajorVersion     tinyint,
    @QuotedDatabase   nvarchar(260),
    @Sql              nvarchar(max),
    @MinRank          tinyint,
    @ObjectId         int,
    @Schema           sysname,
    @Proc             sysname,
    @Definition       nvarchar(max),
    @Clean            nvarchar(max),
    @CleanUpper       nvarchar(max),
    @CleanUpperPad    nvarchar(max),
    @CleanUpperPad10  nvarchar(max),
    @CodeOnly         nvarchar(max),
    @CodeUpper        nvarchar(max),
    @CleanBuf         nvarchar(max),
    @CodeBuf          nvarchar(max),
    @DefLen           int,
    @i                int,
    @ch               nchar(1),
    @nxt              nchar(1),
    @inString         bit,
    @inBracket        bit,
    @inQuoteIdent     bit,
    @inLineComment    bit,
    @inBlockComment   bit,
    @SearchFrom       int,
    @ExecPos          int,
    @ExecutePos       int,
    @KeywordLen       int,
    @PrevChar         nchar(1),
    @AfterChar        nchar(1),
    @CursorPos        int,
    @StmtEnd          int,
    @Depth            int,
    @ArgStart         int,
    @ArgEnd           int,
    @ArgText          nvarchar(max),
    @ArgUpper         nvarchar(max),
    @ExecKind         varchar(30),
    @SqlVar           sysname,
    @AssignText       nvarchar(max),
    @ScanText         nvarchar(max),
    @ScanUpper        nvarchar(max),
    @HasConcat        bit,
    @HasSpExecuteSql  bit,
    @HasParamList     bit,
    @LineNumber       int,
    @Snippet          nvarchar(400),
    @ParamName        sysname,
    @ParamType        sysname,
    @IsStringParam    bit,
    @ParamHit         bit,
    @StringUnescaped  bit,
    @StringEscaped    bit,
    @NonStringHit     bit,
    @QuoteNameGuard   bit,
    @ReplaceGuard     bit,
    @Matched          nvarchar(1000),
    @Criticality      varchar(20),
    @CritRank         tinyint,
    @FindingReason    nvarchar(500),
    @Recommended      nvarchar(500),
    @WorkName         sysname,
    @DotPos           int,
    @Token            nvarchar(256),
    @TokenStart       int,
    @AssignPos        int,
    @EqPos            int,
    @AliasLocal       sysname,
    @DefUpper         nvarchar(max),
    @MaybeDynamic     bit,
    @NextQuote        int,
    @NextBrack        int,
    @NextDQuote       int,
    @NextDash         int,
    @NextSlash        int,
    @NextExec         int,
    @NextExecute      int,
    @NoQuote          bit,
    @NoBrack          bit,
    @NoDQuote         bit,
    @NoDash           bit,
    @NoSlash          bit,
    @NoExec           bit,
    @NoExecute        bit,
    @Chunk            int,
    @SpanLen          int,
    @ClosePos         int,
    @NlPos            int,
    @ProcCount        int,
    @ProcTotal        int,
    @ProcIndex        int,
    @ScanStart        datetime2(3),
    @ProcStart        datetime2(3),
    @ProgressMsg      nvarchar(500),
    @FindingCount     int,
    @ProcFindingStart int,
    @NextOpen         int,
    @NextClose        int,
    @NextSemi         int,
    @NextComma        int,
    @AssignKey        sysname,
    @WsPos            int,
    @ScanUpperPad     nvarchar(max),
    @ScanNoSpace      nvarchar(max),
    @ScanNoSpaceNl    nvarchar(max),
    @ScanCacheHit     bit

SET @MajorVersion = CONVERT(tinyint, LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('FindInjectionPoints requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

IF @Database IS NULL OR LTRIM(RTRIM(@Database)) = N''
    SET @Database = DB_NAME()

IF @ProcedureName IS NOT NULL AND CHARINDEX(N'.', @ProcedureName) > 0 AND (@SchemaName IS NULL OR LTRIM(RTRIM(@SchemaName)) = N'')
BEGIN
    SET @DotPos = CHARINDEX(N'.', @ProcedureName)
    SET @SchemaName = PARSENAME(@ProcedureName, 2)
    SET @ProcedureName = PARSENAME(@ProcedureName, 1)
    IF @SchemaName IS NULL OR @ProcedureName IS NULL
    BEGIN
        RAISERROR('Could not parse @ProcedureName as Schema.Procedure.', 16, 1)
        RETURN
    END
END

IF @SchemaName IS NOT NULL AND LTRIM(RTRIM(@SchemaName)) = N''
    SET @SchemaName = NULL
IF @ProcedureName IS NOT NULL AND LTRIM(RTRIM(@ProcedureName)) = N''
    SET @ProcedureName = NULL

SET @MinCriticality = UPPER(LTRIM(RTRIM(ISNULL(@MinCriticality, N''))))
IF @MinCriticality = N''
    SET @MinRank = 1
ELSE
    SET @MinRank = CASE @MinCriticality WHEN 'CRITICAL' THEN 4 WHEN 'HIGH' THEN 3 WHEN 'MEDIUM' THEN 2 WHEN 'LOW' THEN 1 ELSE 0 END
IF @MinRank = 0
BEGIN
    RAISERROR('@MinCriticality must be Critical, High, Medium, Low, or NULL.', 16, 1)
    RETURN
END
IF @ShowProgress IS NULL
    SET @ShowProgress = 1

IF DB_ID(@Database) IS NULL
BEGIN
    RAISERROR('Database ''%s'' does not exist on this server.', 16, 1, @Database)
    RETURN
END
IF HAS_DBACCESS(@Database) = 0
BEGIN
    RAISERROR('The current login cannot access database ''%s''.', 16, 1, @Database)
    RETURN
END
IF EXISTS (SELECT 1 FROM sys.databases WHERE name = @Database AND state <> 0)
BEGIN
    RAISERROR('Database ''%s'' is not online.', 16, 1, @Database)
    RETURN
END

SET @QuotedDatabase = QUOTENAME(@Database)

IF OBJECT_ID(N'tempdb..#Procs') IS NOT NULL DROP TABLE #Procs
IF OBJECT_ID(N'tempdb..#Params') IS NOT NULL DROP TABLE #Params
IF OBJECT_ID(N'tempdb..#Findings') IS NOT NULL DROP TABLE #Findings
IF OBJECT_ID(N'tempdb..#Aliases') IS NOT NULL DROP TABLE #Aliases
IF OBJECT_ID(N'tempdb..#AssignCache') IS NOT NULL DROP TABLE #AssignCache
IF OBJECT_ID(N'tempdb..#ScanCache') IS NOT NULL DROP TABLE #ScanCache
IF OBJECT_ID(N'tempdb..#LoadBuf') IS NOT NULL DROP TABLE #LoadBuf

CREATE TABLE #Procs
(
    ObjectId       int            NOT NULL PRIMARY KEY,
    SchemaName     sysname        NOT NULL,
    ProcedureName  sysname        NOT NULL,
    Definition     nvarchar(max)  NULL
)
CREATE TABLE #LoadBuf
(
    ObjectId       int            NOT NULL PRIMARY KEY,
    SchemaName     sysname        NOT NULL,
    ProcedureName  sysname        NOT NULL,
    Definition     nvarchar(max)  NULL
)
CREATE TABLE #Params
(
    ObjectId       int            NOT NULL,
    ParamName      sysname        NOT NULL,
    TypeName       sysname        NOT NULL,
    IsStringType   bit            NOT NULL,
    PRIMARY KEY (ObjectId, ParamName)
)
CREATE TABLE #Aliases
(
    LocalName      sysname        NOT NULL,
    ParamName      sysname        NOT NULL,
    IsStringType   bit            NOT NULL
)
CREATE TABLE #AssignCache
(
    SqlVarUpper    sysname        NOT NULL PRIMARY KEY,
    AssignText     nvarchar(max)  NOT NULL
)
CREATE TABLE #ScanCache
(
    CacheId            int            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
    ScanText           nvarchar(max)  NOT NULL,
    Matched            nvarchar(1000) NOT NULL,
    StringUnescaped    bit            NOT NULL,
    StringEscaped      bit            NOT NULL,
    NonStringHit       bit            NOT NULL
)
CREATE TABLE #Findings
(
    FindingId          int            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
    DatabaseName       sysname        NOT NULL,
    SchemaName         sysname        NOT NULL,
    ProcedureName      sysname        NOT NULL,
    FullName           nvarchar(261)  NOT NULL,
    LineNumber         int            NULL,
    Criticality        varchar(20)    NOT NULL,
    CritRank           tinyint        NOT NULL,
    FindingReason      nvarchar(500)  NOT NULL,
    MatchedParameters  nvarchar(1000) NULL,
    DynamicSqlSnippet  nvarchar(400)  NULL,
    RecommendedAction  nvarchar(500)  NOT NULL
)

SET @Sql = N'
SELECT @ProcTotal = COUNT(*)
FROM ' + @QuotedDatabase + N'.sys.procedures AS p
INNER JOIN ' + @QuotedDatabase + N'.sys.schemas AS s ON s.schema_id = p.schema_id
WHERE p.is_ms_shipped = 0
  AND (@SchemaName IS NULL OR s.name = @SchemaName)
  AND (@ProcedureName IS NULL OR p.name = @ProcedureName)'
EXEC sys.sp_executesql @Sql, N'@SchemaName sysname, @ProcedureName sysname, @ProcTotal int OUTPUT', @SchemaName = @SchemaName, @ProcedureName = @ProcedureName, @ProcTotal = @ProcTotal OUTPUT

-- Import a definition only when it contains a reportable dynamic SQL form.
-- Procedures with no input parameters are excluded first. A cheap LIKE keeps
-- only definitions that mention EXEC or sp_executesql. The precise check then
-- looks at the short window after each EXEC/EXECUTE: spaces, tabs, newlines,
-- and comments may sit between the keyword and '(' or '@'. EXEC @rc = proc is
-- a procedure call, not dynamic SQL, and is not imported. No whole-definition
-- UPPER or REPLACE is used for this filter.
SET @Sql = N'
INSERT INTO #LoadBuf (ObjectId, SchemaName, ProcedureName, Definition)
SELECT p.object_id, s.name, p.name, m.definition
FROM ' + @QuotedDatabase + N'.sys.procedures AS p
INNER JOIN ' + @QuotedDatabase + N'.sys.schemas AS s ON s.schema_id = p.schema_id
LEFT JOIN ' + @QuotedDatabase + N'.sys.sql_modules AS m ON m.object_id = p.object_id
WHERE p.is_ms_shipped = 0
  AND (@SchemaName IS NULL OR s.name = @SchemaName)
  AND (@ProcedureName IS NULL OR p.name = @ProcedureName)
  AND EXISTS (
        SELECT 1
        FROM ' + @QuotedDatabase + N'.sys.parameters AS par
        WHERE par.object_id = p.object_id
          AND par.parameter_id > 0
          AND par.is_output = 0)
  AND (m.definition LIKE N''%EXEC%'' OR m.definition LIKE N''%SP_EXECUTESQL%'')'
EXEC sys.sp_executesql @Sql, N'@SchemaName sysname, @ProcedureName sysname', @SchemaName = @SchemaName, @ProcedureName = @ProcedureName

DECLARE LoadCursor CURSOR LOCAL FAST_FORWARD FOR
SELECT ObjectId, SchemaName, ProcedureName, Definition FROM #LoadBuf
OPEN LoadCursor
FETCH NEXT FROM LoadCursor INTO @ObjectId, @Schema, @Proc, @Definition
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @MaybeDynamic = 0
    IF @Definition IS NOT NULL AND CHARINDEX(N'SP_EXECUTESQL', @Definition) > 0
        SET @MaybeDynamic = 1
    ELSE IF @Definition IS NOT NULL AND CHARINDEX(N'EXEC', @Definition) > 0
    BEGIN
        SET @DefLen = CONVERT(int, DATALENGTH(@Definition) / 2)
        SET @SearchFrom = 1
        SET @NextExec = 0
        SET @NextExecute = 0
        SET @NoExec = 0
        SET @NoExecute = 0
        WHILE @MaybeDynamic = 0 AND @SearchFrom <= @DefLen
        BEGIN
            IF @NoExec = 0 AND (@NextExec = 0 OR @NextExec < @SearchFrom)
            BEGIN
                SET @NextExec = CHARINDEX(N'EXEC', @Definition, @SearchFrom)
                IF @NextExec = 0 SET @NoExec = 1
            END
            IF @NoExecute = 0 AND (@NextExecute = 0 OR @NextExecute < @SearchFrom)
            BEGIN
                SET @NextExecute = CHARINDEX(N'EXECUTE', @Definition, @SearchFrom)
                IF @NextExecute = 0 SET @NoExecute = 1
            END
            SET @ExecPos = CASE WHEN @NoExec = 1 THEN 0 ELSE @NextExec END
            SET @ExecutePos = CASE WHEN @NoExecute = 1 THEN 0 ELSE @NextExecute END
            IF @ExecPos = 0 AND @ExecutePos = 0 BREAK
            IF @ExecutePos > 0 AND (@ExecPos = 0 OR @ExecutePos <= @ExecPos)
            BEGIN
                SET @ExecPos = @ExecutePos
                SET @KeywordLen = 7
            END
            ELSE
                SET @KeywordLen = 4
            SET @PrevChar = CASE WHEN @ExecPos > 1 THEN SUBSTRING(@Definition, @ExecPos - 1, 1) ELSE N' ' END
            SET @AfterChar = CASE WHEN @ExecPos + @KeywordLen <= @DefLen THEN SUBSTRING(@Definition, @ExecPos + @KeywordLen, 1) ELSE N' ' END
            IF @PrevChar LIKE N'[A-Z0-9_@#]' OR @AfterChar LIKE N'[A-Z0-9_]'
            BEGIN
                SET @SearchFrom = @ExecPos + 1
                CONTINUE
            END
            SET @CursorPos = @ExecPos + @KeywordLen
            WHILE @CursorPos <= @DefLen
            BEGIN
                SET @ch = SUBSTRING(@Definition, @CursorPos, 1)
                SET @nxt = CASE WHEN @CursorPos < @DefLen THEN SUBSTRING(@Definition, @CursorPos + 1, 1) ELSE N'' END
                IF @ch IN (N' ', CHAR(9), CHAR(10), CHAR(13))
                    SET @CursorPos += 1
                ELSE IF @ch = N'-' AND @nxt = N'-'
                BEGIN
                    SET @NlPos = CHARINDEX(CHAR(10), @Definition, @CursorPos + 2)
                    IF @NlPos = 0 SET @CursorPos = @DefLen + 1 ELSE SET @CursorPos = @NlPos + 1
                END
                ELSE IF @ch = N'/' AND @nxt = N'*'
                BEGIN
                    SET @ClosePos = CHARINDEX(N'*/', @Definition, @CursorPos + 2)
                    IF @ClosePos = 0 SET @CursorPos = @DefLen + 1 ELSE SET @CursorPos = @ClosePos + 2
                END
                ELSE BREAK
            END
            IF @CursorPos <= @DefLen AND SUBSTRING(@Definition, @CursorPos, 1) = N'('
                SET @MaybeDynamic = 1
            ELSE IF @CursorPos <= @DefLen AND SUBSTRING(@Definition, @CursorPos, 1) = N'@'
            BEGIN
                SET @CursorPos += 1
                WHILE @CursorPos <= @DefLen AND SUBSTRING(@Definition, @CursorPos, 1) LIKE N'[A-Z0-9_@#]' SET @CursorPos += 1
                WHILE @CursorPos <= @DefLen AND SUBSTRING(@Definition, @CursorPos, 1) IN (N' ', CHAR(9), CHAR(10), CHAR(13)) SET @CursorPos += 1
                IF @CursorPos > @DefLen OR SUBSTRING(@Definition, @CursorPos, 1) <> N'='
                    SET @MaybeDynamic = 1
                ELSE
                    SET @SearchFrom = @ExecPos + @KeywordLen
            END
            ELSE
                SET @SearchFrom = @ExecPos + @KeywordLen
        END
    END
    IF @MaybeDynamic = 1
        INSERT INTO #Procs (ObjectId, SchemaName, ProcedureName, Definition)
        VALUES (@ObjectId, @Schema, @Proc, @Definition)
    FETCH NEXT FROM LoadCursor INTO @ObjectId, @Schema, @Proc, @Definition
END
CLOSE LoadCursor
DEALLOCATE LoadCursor
DROP TABLE #LoadBuf

SET @Sql = N'
INSERT INTO #Params (ObjectId, ParamName, TypeName, IsStringType)
SELECT par.object_id, par.name, t.name,
       CASE WHEN t.name IN (N''varchar'', N''nvarchar'', N''char'', N''nchar'', N''text'', N''ntext'', N''sysname'', N''xml'') THEN 1 ELSE 0 END
FROM ' + @QuotedDatabase + N'.sys.parameters AS par
INNER JOIN ' + @QuotedDatabase + N'.sys.types AS t ON t.user_type_id = par.user_type_id
INNER JOIN #Procs AS p ON p.ObjectId = par.object_id
WHERE par.parameter_id > 0
  AND par.is_output = 0'
EXEC sys.sp_executesql @Sql

SELECT @ProcCount = COUNT(*) FROM #Procs
SET @ProcIndex = 0
SET @ScanStart = SYSDATETIME()
IF @ShowProgress = 1
BEGIN
    SET @ProgressMsg = N'FindInjectionPoints: scanning ' + @Database + N', ' + CONVERT(varchar(20), @ProcCount) + N' candidate procedures of ' + CONVERT(varchar(20), @ProcTotal) + N'.'
    SET @ProgressMsg = REPLACE(@ProgressMsg, N'%', N'%%')
    RAISERROR(@ProgressMsg, 0, 1) WITH NOWAIT
END

DECLARE ProcCursor CURSOR LOCAL FAST_FORWARD FOR
SELECT ObjectId, SchemaName, ProcedureName, Definition FROM #Procs ORDER BY SchemaName, ProcedureName
OPEN ProcCursor
FETCH NEXT FROM ProcCursor INTO @ObjectId, @Schema, @Proc, @Definition

WHILE @@FETCH_STATUS = 0
BEGIN
    SET @ProcIndex += 1
    SET @ProcStart = SYSDATETIME()
    SET @ProcFindingStart = (SELECT COUNT(*) FROM #Findings)
    IF @ShowProgress = 1
    BEGIN
        SET @ProgressMsg = N'FindInjectionPoints: ' + CONVERT(varchar(20), @ProcIndex) + N' of ' + CONVERT(varchar(20), @ProcCount) + N' ' + @Schema + N'.' + @Proc + N' (' + CONVERT(varchar(20), CASE WHEN @Definition IS NULL THEN 0 ELSE DATALENGTH(@Definition) / 2 END) + N' chars)'
        SET @ProgressMsg = REPLACE(@ProgressMsg, N'%', N'%%')
        RAISERROR(@ProgressMsg, 0, 1) WITH NOWAIT
    END
    IF @Definition IS NULL OR LEN(@Definition) = 0
        GOTO NextProc
    IF NOT EXISTS (SELECT 1 FROM #Params WHERE ObjectId = @ObjectId)
        GOTO NextProc

    SET @Definition = REPLACE(REPLACE(REPLACE(@Definition, CHAR(13) + CHAR(10), CHAR(10)), CHAR(13), CHAR(10)), CHAR(9), N' ')
    SET @DefLen = CONVERT(int, DATALENGTH(@Definition) / 2)
    SET @DefUpper = UPPER(@Definition) + N' '

    -- Conservative prefilter: never skip a procedure v1.1 could report.
    -- Ordinary EXEC/EXECUTE of a procedure name is ignored. EXEC/EXECUTE followed
    -- by '(' or '@', including after comments or newlines, is kept. Any
    -- SP_EXECUTESQL occurrence is kept, including bracketed or schema-qualified names.
    SET @MaybeDynamic = 0
    IF CHARINDEX(N'SP_EXECUTESQL', @DefUpper) > 0
        SET @MaybeDynamic = 1
    ELSE IF CHARINDEX(N'EXEC', @DefUpper) > 0
    BEGIN
        SET @SearchFrom = 1
        SET @NextExec = 0
        SET @NextExecute = 0
        SET @NoExec = 0
        SET @NoExecute = 0
        WHILE @MaybeDynamic = 0 AND @SearchFrom <= @DefLen
        BEGIN
            IF @NoExec = 0 AND (@NextExec = 0 OR @NextExec < @SearchFrom)
            BEGIN
                SET @NextExec = CHARINDEX(N'EXEC', @DefUpper, @SearchFrom)
                IF @NextExec = 0 SET @NoExec = 1
            END
            IF @NoExecute = 0 AND (@NextExecute = 0 OR @NextExecute < @SearchFrom)
            BEGIN
                SET @NextExecute = CHARINDEX(N'EXECUTE', @DefUpper, @SearchFrom)
                IF @NextExecute = 0 SET @NoExecute = 1
            END
            SET @ExecPos = CASE WHEN @NoExec = 1 THEN 0 ELSE @NextExec END
            SET @ExecutePos = CASE WHEN @NoExecute = 1 THEN 0 ELSE @NextExecute END
            IF @ExecPos = 0 AND @ExecutePos = 0 BREAK
            IF @ExecutePos > 0 AND (@ExecPos = 0 OR @ExecutePos <= @ExecPos)
            BEGIN
                SET @ExecPos = @ExecutePos
                SET @KeywordLen = 7
            END
            ELSE
                SET @KeywordLen = 4
            SET @PrevChar = CASE WHEN @ExecPos > 1 THEN SUBSTRING(@DefUpper, @ExecPos - 1, 1) ELSE N' ' END
            SET @AfterChar = SUBSTRING(@DefUpper, @ExecPos + @KeywordLen, 1)
            IF @PrevChar LIKE N'[A-Z0-9_@#]' OR @AfterChar LIKE N'[A-Z0-9_]'
            BEGIN
                SET @SearchFrom = @ExecPos + 1
                CONTINUE
            END
            SET @CursorPos = @ExecPos + @KeywordLen
            WHILE @CursorPos <= @DefLen
            BEGIN
                SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@DefUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
                SET @CursorPos = @CursorPos + @WsPos - 1
                IF @CursorPos > @DefLen BREAK
                SET @ch = SUBSTRING(@DefUpper, @CursorPos, 1)
                SET @nxt = CASE WHEN @CursorPos < @DefLen THEN SUBSTRING(@DefUpper, @CursorPos + 1, 1) ELSE N'' END
                IF @ch = N'-' AND @nxt = N'-'
                BEGIN
                    SET @NlPos = CHARINDEX(CHAR(10), @Definition, @CursorPos + 2)
                    IF @NlPos = 0 SET @CursorPos = @DefLen + 1 ELSE SET @CursorPos = @NlPos + 1
                END
                ELSE IF @ch = N'/' AND @nxt = N'*'
                BEGIN
                    SET @ClosePos = CHARINDEX(N'*/', @Definition, @CursorPos + 2)
                    IF @ClosePos = 0 SET @CursorPos = @DefLen + 1 ELSE SET @CursorPos = @ClosePos + 2
                END
                ELSE BREAK
            END
            IF @CursorPos <= @DefLen AND SUBSTRING(@DefUpper, @CursorPos, 1) IN (N'(', N'@')
                SET @MaybeDynamic = 1
            ELSE
                SET @SearchFrom = @ExecPos + @KeywordLen
        END
    END
    IF @MaybeDynamic = 0
        GOTO NextProc
    DELETE FROM #AssignCache
    DELETE FROM #ScanCache

    -- Span scanner: jump to the next quote, bracket, quoted identifier, or comment
    -- marker and copy or blank whole regions. Marker searches are cached so a
    -- missing token is not rescanned from every later position.
    SET @Clean = N''
    SET @CleanBuf = N''
    SET @i = 1
    SET @NextQuote = 0
    SET @NextBrack = 0
    SET @NextDQuote = 0
    SET @NextDash = 0
    SET @NextSlash = 0
    SET @NoQuote = 0
    SET @NoBrack = 0
    SET @NoDQuote = 0
    SET @NoDash = 0
    SET @NoSlash = 0
    WHILE @i <= @DefLen
    BEGIN
        IF @NoQuote = 0 AND (@NextQuote = 0 OR @NextQuote < @i)
        BEGIN
            SET @NextQuote = CHARINDEX(N'''', @Definition, @i)
            IF @NextQuote = 0 SET @NoQuote = 1
        END
        IF @NoBrack = 0 AND (@NextBrack = 0 OR @NextBrack < @i)
        BEGIN
            SET @NextBrack = CHARINDEX(N'[', @Definition, @i)
            IF @NextBrack = 0 SET @NoBrack = 1
        END
        IF @NoDQuote = 0 AND (@NextDQuote = 0 OR @NextDQuote < @i)
        BEGIN
            SET @NextDQuote = CHARINDEX(N'"', @Definition, @i)
            IF @NextDQuote = 0 SET @NoDQuote = 1
        END
        IF @NoDash = 0 AND (@NextDash = 0 OR @NextDash < @i)
        BEGIN
            SET @NextDash = CHARINDEX(N'--', @Definition, @i)
            IF @NextDash = 0 SET @NoDash = 1
        END
        IF @NoSlash = 0 AND (@NextSlash = 0 OR @NextSlash < @i)
        BEGIN
            SET @NextSlash = CHARINDEX(N'/*', @Definition, @i)
            IF @NextSlash = 0 SET @NoSlash = 1
        END
        SET @CursorPos = @DefLen + 1
        IF @NoQuote = 0 AND @NextQuote > 0 AND @NextQuote < @CursorPos SET @CursorPos = @NextQuote
        IF @NoBrack = 0 AND @NextBrack > 0 AND @NextBrack < @CursorPos SET @CursorPos = @NextBrack
        IF @NoDQuote = 0 AND @NextDQuote > 0 AND @NextDQuote < @CursorPos SET @CursorPos = @NextDQuote
        IF @NoDash = 0 AND @NextDash > 0 AND @NextDash < @CursorPos SET @CursorPos = @NextDash
        IF @NoSlash = 0 AND @NextSlash > 0 AND @NextSlash < @CursorPos SET @CursorPos = @NextSlash
        IF @CursorPos > @i
        BEGIN
            SET @CleanBuf += SUBSTRING(@Definition, @i, @CursorPos - @i)
            SET @i = @CursorPos
            IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
        END
        IF @i > @DefLen BREAK
        SET @ch = SUBSTRING(@Definition, @i, 1)
        SET @nxt = CASE WHEN @i < @DefLen THEN SUBSTRING(@Definition, @i + 1, 1) ELSE N'' END
        IF @ch = N'-' AND @nxt = N'-'
        BEGIN
            SET @CleanBuf += N'  '
            SET @i += 2
            SET @NlPos = CHARINDEX(CHAR(10), @Definition, @i)
            IF @NlPos = 0 SET @NlPos = @DefLen + 1
            SET @SpanLen = @NlPos - @i
            WHILE @SpanLen > 0
            BEGIN
                SET @Chunk = CASE WHEN @SpanLen > 4000 THEN 4000 ELSE @SpanLen END
                SET @CleanBuf += REPLICATE(N' ', @Chunk)
                SET @SpanLen -= @Chunk
                IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
            END
            SET @i = @NlPos
            IF @i <= @DefLen AND SUBSTRING(@Definition, @i, 1) = CHAR(10)
            BEGIN
                SET @CleanBuf += CHAR(10)
                SET @i += 1
            END
        END
        ELSE IF @ch = N'/' AND @nxt = N'*'
        BEGIN
            SET @CleanBuf += N'  '
            SET @i += 2
            SET @ClosePos = CHARINDEX(N'*/', @Definition, @i)
            IF @ClosePos = 0 SET @ClosePos = @DefLen + 1
            WHILE @i < @ClosePos
            BEGIN
                SET @NlPos = CHARINDEX(CHAR(10), @Definition, @i)
                IF @NlPos = 0 OR @NlPos >= @ClosePos
                BEGIN
                    SET @SpanLen = @ClosePos - @i
                    WHILE @SpanLen > 0
                    BEGIN
                        SET @Chunk = CASE WHEN @SpanLen > 4000 THEN 4000 ELSE @SpanLen END
                        SET @CleanBuf += REPLICATE(N' ', @Chunk)
                        SET @SpanLen -= @Chunk
                        IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
                    END
                    SET @i = @ClosePos
                END
                ELSE
                BEGIN
                    SET @SpanLen = @NlPos - @i
                    WHILE @SpanLen > 0
                    BEGIN
                        SET @Chunk = CASE WHEN @SpanLen > 4000 THEN 4000 ELSE @SpanLen END
                        SET @CleanBuf += REPLICATE(N' ', @Chunk)
                        SET @SpanLen -= @Chunk
                        IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
                    END
                    SET @CleanBuf += CHAR(10)
                    SET @i = @NlPos + 1
                    IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
                END
            END
            IF @ClosePos <= @DefLen
            BEGIN
                SET @CleanBuf += N'  '
                SET @i = @ClosePos + 2
            END
        END
        ELSE IF @ch = N''''
        BEGIN
            SET @CleanBuf += N''''
            SET @i += 1
            SET @inString = 1
            WHILE @inString = 1 AND @i <= @DefLen
            BEGIN
                SET @ClosePos = CHARINDEX(N'''', @Definition, @i)
                IF @ClosePos = 0
                BEGIN
                    SET @CleanBuf += SUBSTRING(@Definition, @i, @DefLen - @i + 1)
                    SET @i = @DefLen + 1
                    SET @inString = 0
                END
                ELSE
                BEGIN
                    SET @CleanBuf += SUBSTRING(@Definition, @i, @ClosePos - @i + 1)
                    SET @i = @ClosePos + 1
                    IF @i <= @DefLen AND SUBSTRING(@Definition, @i, 1) = N''''
                    BEGIN
                        SET @CleanBuf += N''''
                        SET @i += 1
                    END
                    ELSE SET @inString = 0
                END
                IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
            END
        END
        ELSE IF @ch = N'['
        BEGIN
            SET @ClosePos = CHARINDEX(N']', @Definition, @i + 1)
            IF @ClosePos = 0
            BEGIN
                SET @CleanBuf += SUBSTRING(@Definition, @i, @DefLen - @i + 1)
                SET @i = @DefLen + 1
            END
            ELSE
            BEGIN
                SET @CleanBuf += SUBSTRING(@Definition, @i, @ClosePos - @i + 1)
                SET @i = @ClosePos + 1
            END
        END
        ELSE IF @ch = N'"'
        BEGIN
            SET @ClosePos = CHARINDEX(N'"', @Definition, @i + 1)
            IF @ClosePos = 0
            BEGIN
                SET @CleanBuf += SUBSTRING(@Definition, @i, @DefLen - @i + 1)
                SET @i = @DefLen + 1
            END
            ELSE
            BEGIN
                SET @CleanBuf += SUBSTRING(@Definition, @i, @ClosePos - @i + 1)
                SET @i = @ClosePos + 1
            END
        END
        ELSE
        BEGIN
            SET @CleanBuf += @ch
            SET @i += 1
        END
        IF DATALENGTH(@CleanBuf) >= 8000 BEGIN SET @Clean += @CleanBuf SET @CleanBuf = N'' END
    END
    IF DATALENGTH(@CleanBuf) > 0 SET @Clean += @CleanBuf

    -- Blank string contents with the same quote rules as v1.1, jumping from quote to quote.
    SET @CodeOnly = N''
    SET @CodeBuf = N''
    SET @i = 1
    WHILE @i <= @DefLen
    BEGIN
        SET @ClosePos = CHARINDEX(N'''', @Clean, @i)
        IF @ClosePos = 0
        BEGIN
            SET @CodeBuf += SUBSTRING(@Clean, @i, @DefLen - @i + 1)
            SET @i = @DefLen + 1
        END
        ELSE
        BEGIN
            IF @ClosePos > @i SET @CodeBuf += SUBSTRING(@Clean, @i, @ClosePos - @i)
            SET @CodeBuf += N''''
            SET @i = @ClosePos + 1
            SET @inString = 1
            WHILE @inString = 1 AND @i <= @DefLen
            BEGIN
                SET @ClosePos = CHARINDEX(N'''', @Clean, @i)
                IF @ClosePos = 0
                BEGIN
                    SET @SpanLen = @DefLen - @i + 1
                    WHILE @SpanLen > 0
                    BEGIN
                        SET @Chunk = CASE WHEN @SpanLen > 4000 THEN 4000 ELSE @SpanLen END
                        SET @CodeBuf += REPLICATE(N' ', @Chunk)
                        SET @SpanLen -= @Chunk
                        IF DATALENGTH(@CodeBuf) >= 8000 BEGIN SET @CodeOnly += @CodeBuf SET @CodeBuf = N'' END
                    END
                    SET @i = @DefLen + 1
                    SET @inString = 0
                END
                ELSE
                BEGIN
                    SET @SpanLen = @ClosePos - @i
                    WHILE @SpanLen > 0
                    BEGIN
                        SET @Chunk = CASE WHEN @SpanLen > 4000 THEN 4000 ELSE @SpanLen END
                        SET @CodeBuf += REPLICATE(N' ', @Chunk)
                        SET @SpanLen -= @Chunk
                        IF DATALENGTH(@CodeBuf) >= 8000 BEGIN SET @CodeOnly += @CodeBuf SET @CodeBuf = N'' END
                    END
                    IF @ClosePos < @DefLen AND SUBSTRING(@Clean, @ClosePos + 1, 1) = N''''
                    BEGIN
                        SET @CodeBuf += N'  '
                        SET @i = @ClosePos + 2
                    END
                    ELSE
                    BEGIN
                        SET @CodeBuf += N''''
                        SET @i = @ClosePos + 1
                        SET @inString = 0
                    END
                END
                IF DATALENGTH(@CodeBuf) >= 8000 BEGIN SET @CodeOnly += @CodeBuf SET @CodeBuf = N'' END
            END
        END
        IF DATALENGTH(@CodeBuf) >= 8000 BEGIN SET @CodeOnly += @CodeBuf SET @CodeBuf = N'' END
    END
    IF DATALENGTH(@CodeBuf) > 0 SET @CodeOnly += @CodeBuf

    SET @CleanUpper = UPPER(@Clean)
    SET @CodeUpper = UPPER(@CodeOnly)
    SET @CleanUpperPad = @CleanUpper + N' '
    SET @CleanUpperPad10 = @CleanUpper + N'          '
    DELETE FROM #Aliases

    DECLARE ParamCursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT ParamName, TypeName, IsStringType FROM #Params WHERE ObjectId = @ObjectId
    OPEN ParamCursor
    FETCH NEXT FROM ParamCursor INTO @ParamName, @ParamType, @IsStringParam
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @SearchFrom = 1
        WHILE @SearchFrom <= LEN(@CleanUpper)
        BEGIN
            SET @AssignPos = CHARINDEX(UPPER(@ParamName), @CleanUpper, @SearchFrom)
            IF @AssignPos = 0 BREAK
            SET @PrevChar = CASE WHEN @AssignPos > 1 THEN SUBSTRING(@CleanUpper, @AssignPos - 1, 1) ELSE N' ' END
            SET @AfterChar = SUBSTRING(@CleanUpperPad, @AssignPos + LEN(@ParamName), 1)
            IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_@#]'
            BEGIN
                SET @CursorPos = @AssignPos - 1
                WHILE @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10)) SET @CursorPos -= 1
                IF @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) = N'='
                BEGIN
                    SET @CursorPos -= 1
                    WHILE @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10)) SET @CursorPos -= 1
                    SET @Token = N''
                    WHILE @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) LIKE N'[A-Z0-9_@#]'
                    BEGIN
                        SET @Token = SUBSTRING(@CleanUpper, @CursorPos, 1) + @Token
                        SET @CursorPos -= 1
                    END
                    IF LEFT(@Token, 1) = N'@' AND @Token <> UPPER(@ParamName) AND NOT EXISTS (SELECT 1 FROM #Params WHERE ObjectId = @ObjectId AND UPPER(ParamName) = @Token)
                    BEGIN
                        IF NOT EXISTS (SELECT 1 FROM #Aliases WHERE LocalName = @Token)
                            INSERT INTO #Aliases (LocalName, ParamName, IsStringType) VALUES (@Token, @ParamName, @IsStringParam)
                    END
                END
            END
            SET @SearchFrom = @AssignPos + LEN(@ParamName)
        END
        FETCH NEXT FROM ParamCursor INTO @ParamName, @ParamType, @IsStringParam
    END
    CLOSE ParamCursor
    DEALLOCATE ParamCursor

    SET @SearchFrom = 1
    WHILE @SearchFrom <= LEN(@CleanUpper)
    BEGIN
        SET @ExecPos = CHARINDEX(N'EXEC', @CodeUpper, @SearchFrom)
        SET @ExecutePos = CHARINDEX(N'EXECUTE', @CodeUpper, @SearchFrom)
        IF @ExecPos = 0 AND @ExecutePos = 0 BREAK
        IF @ExecutePos > 0 AND (@ExecPos = 0 OR @ExecutePos <= @ExecPos)
        BEGIN
            SET @ExecPos = @ExecutePos
            SET @KeywordLen = 7
        END
        ELSE
            SET @KeywordLen = 4

        SET @PrevChar = CASE WHEN @ExecPos > 1 THEN SUBSTRING(@CleanUpper, @ExecPos - 1, 1) ELSE N' ' END
        SET @AfterChar = SUBSTRING(@CleanUpperPad, @ExecPos + @KeywordLen, 1)
        IF @PrevChar LIKE N'[A-Z0-9_@#]' OR @AfterChar LIKE N'[A-Z0-9_]'
        BEGIN
            SET @SearchFrom = @ExecPos + 1
            CONTINUE
        END

        SET @CursorPos = @ExecPos + @KeywordLen
        IF @CursorPos <= @DefLen
        BEGIN
            SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
            SET @CursorPos = @CursorPos + @WsPos - 1
        END
        IF @CursorPos > @DefLen BEGIN SET @SearchFrom = @ExecPos + @KeywordLen CONTINUE END

        SET @ExecKind = NULL
        SET @SqlVar = NULL
        SET @ArgText = N''
        SET @HasSpExecuteSql = 0
        SET @HasParamList = 0
        SET @ArgStart = @CursorPos
        SET @ArgEnd = @CursorPos

        IF SUBSTRING(@CleanUpper, @CursorPos, 1) = N'@'
        BEGIN
            SET @TokenStart = @CursorPos
            SET @CursorPos += 1
            WHILE @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) LIKE N'[A-Z0-9_@#]' SET @CursorPos += 1
            SET @Token = SUBSTRING(@Clean, @TokenStart, @CursorPos - @TokenStart)
            IF @CursorPos <= @DefLen
            BEGIN
                SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
                SET @CursorPos = @CursorPos + @WsPos - 1
            END
            IF @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) = N'='
            BEGIN
                SET @SearchFrom = @CursorPos + 1
                CONTINUE
            END
            SET @ExecKind = 'EXEC_VAR'
            SET @SqlVar = @Token
            SET @ArgText = @Token
            SET @ArgEnd = @CursorPos - 1
        END
        ELSE IF SUBSTRING(@CleanUpper, @CursorPos, 1) = N'('
        BEGIN
            SET @Depth = 1
            SET @inString = 0
            SET @ArgStart = @CursorPos + 1
            SET @CursorPos += 1
            WHILE @CursorPos <= @DefLen AND @Depth > 0
            BEGIN
                IF @inString = 1
                BEGIN
                    SET @ClosePos = CHARINDEX(N'''', @Clean, @CursorPos)
                    IF @ClosePos = 0 BEGIN SET @CursorPos = @DefLen + 1 BREAK END
                    SET @nxt = CASE WHEN @ClosePos < @DefLen THEN SUBSTRING(@Clean, @ClosePos + 1, 1) ELSE N'' END
                    IF @nxt = N'''' SET @CursorPos = @ClosePos + 2
                    ELSE BEGIN SET @inString = 0 SET @CursorPos = @ClosePos + 1 END
                END
                ELSE
                BEGIN
                    SET @ch = SUBSTRING(@Clean, @CursorPos, 1)
                    IF @ch = N'''' BEGIN SET @inString = 1 SET @CursorPos += 1 END
                    ELSE IF @ch = N'(' BEGIN SET @Depth += 1 SET @CursorPos += 1 END
                    ELSE IF @ch = N')' BEGIN SET @Depth -= 1 IF @Depth > 0 SET @CursorPos += 1 END
                    ELSE
                    BEGIN
                        SET @NextQuote = CHARINDEX(N'''', @Clean, @CursorPos)
                        SET @NextOpen = CHARINDEX(N'(', @Clean, @CursorPos)
                        SET @NextClose = CHARINDEX(N')', @Clean, @CursorPos)
                        SET @ClosePos = @DefLen + 1
                        IF @NextQuote > 0 AND @NextQuote < @ClosePos SET @ClosePos = @NextQuote
                        IF @NextOpen > 0 AND @NextOpen < @ClosePos SET @ClosePos = @NextOpen
                        IF @NextClose > 0 AND @NextClose < @ClosePos SET @ClosePos = @NextClose
                        SET @CursorPos = @ClosePos
                    END
                END
            END
            SET @ArgEnd = @CursorPos - 1
            SET @ArgText = LTRIM(RTRIM(SUBSTRING(@Clean, @ArgStart, CASE WHEN @ArgEnd >= @ArgStart THEN @ArgEnd - @ArgStart + 1 ELSE 0 END)))
            SET @ArgUpper = UPPER(@ArgText)
            IF LEFT(@ArgUpper, 1) = N'@' AND CHARINDEX(N'+', @ArgText) = 0 AND CHARINDEX(N'CONCAT', @ArgUpper) = 0 AND CHARINDEX(N' ', @ArgText) = 0 AND CHARINDEX(CHAR(10), @ArgText) = 0
            BEGIN
                SET @ExecKind = 'EXEC_VAR'
                SET @SqlVar = @ArgText
            END
            ELSE
                SET @ExecKind = 'EXEC_PAREN'
        END
        ELSE
        BEGIN
            SET @Token = N''
            SET @WorkName = N''
            WHILE @CursorPos <= @DefLen
            BEGIN
                SET @ch = SUBSTRING(@CleanUpper, @CursorPos, 1)
                IF @ch LIKE N'[A-Z0-9_@#.]' OR @ch = N']' OR @ch = N'['
                BEGIN
                    SET @WorkName += SUBSTRING(@Clean, @CursorPos, 1)
                    SET @CursorPos += 1
                END
                ELSE BREAK
            END
            SET @WorkName = REPLACE(REPLACE(REPLACE(@WorkName, N'[', N''), N']', N''), N' ', N'')
            IF CHARINDEX(N'.', @WorkName) > 0
                SET @WorkName = PARSENAME(@WorkName, 1)
            IF UPPER(@WorkName) <> N'SP_EXECUTESQL'
            BEGIN
                SET @SearchFrom = @ExecPos + @KeywordLen
                CONTINUE
            END
            SET @HasSpExecuteSql = 1
            SET @ExecKind = 'SP_EXECUTESQL'
            IF @CursorPos <= @DefLen
            BEGIN
                SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
                SET @CursorPos = @CursorPos + @WsPos - 1
            END
            SET @ArgStart = @CursorPos
            SET @Depth = 0
            SET @inString = 0
            SET @HasParamList = 0
            WHILE @CursorPos <= @DefLen
            BEGIN
                IF @inString = 1
                BEGIN
                    SET @ClosePos = CHARINDEX(N'''', @Clean, @CursorPos)
                    IF @ClosePos = 0 BEGIN SET @CursorPos = @DefLen + 1 BREAK END
                    SET @nxt = CASE WHEN @ClosePos < @DefLen THEN SUBSTRING(@Clean, @ClosePos + 1, 1) ELSE N'' END
                    IF @nxt = N'''' SET @CursorPos = @ClosePos + 2
                    ELSE BEGIN SET @inString = 0 SET @CursorPos = @ClosePos + 1 END
                END
                ELSE
                BEGIN
                    SET @ch = SUBSTRING(@Clean, @CursorPos, 1)
                    IF @ch = N'''' BEGIN SET @inString = 1 SET @CursorPos += 1 END
                    ELSE IF @ch = N'(' BEGIN SET @Depth += 1 SET @CursorPos += 1 END
                    ELSE IF @ch = N')' AND @Depth > 0 BEGIN SET @Depth -= 1 SET @CursorPos += 1 END
                    ELSE IF @ch = N',' AND @Depth = 0 BEGIN SET @HasParamList = 1 BREAK END
                    ELSE IF @ch = N';' AND @Depth = 0 BREAK
                    ELSE IF @ch = CHAR(10) AND @Depth = 0
                    BEGIN
                        SET @StmtEnd = @CursorPos + 1
                        IF @StmtEnd <= @DefLen
                        BEGIN
                            SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @StmtEnd, @DefLen - @StmtEnd + 1) + N'!')
                            SET @StmtEnd = @StmtEnd + @WsPos - 1
                        END
                        IF @StmtEnd <= @DefLen AND (
                            SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SET[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'IF[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'END[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC(%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXECUTE[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXECUTE(%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SELECT[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'INSERT[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'UPDATE[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DELETE[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'RETURN[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'WHILE[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'BEGIN[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DECLARE[^A-Z0-9_]%'
                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'PRINT[^A-Z0-9_]%'
                        )
                            BREAK
                        SET @CursorPos += 1
                    END
                    ELSE
                    BEGIN
                        SET @NextQuote = CHARINDEX(N'''', @Clean, @CursorPos)
                        SET @NextOpen = CHARINDEX(N'(', @Clean, @CursorPos)
                        SET @NextClose = CHARINDEX(N')', @Clean, @CursorPos)
                        SET @NextComma = CHARINDEX(N',', @Clean, @CursorPos)
                        SET @NextSemi = CHARINDEX(N';', @Clean, @CursorPos)
                        SET @NlPos = CHARINDEX(CHAR(10), @Clean, @CursorPos)
                        SET @ClosePos = @DefLen + 1
                        IF @NextQuote > 0 AND @NextQuote < @ClosePos SET @ClosePos = @NextQuote
                        IF @NextOpen > 0 AND @NextOpen < @ClosePos SET @ClosePos = @NextOpen
                        IF @NextClose > 0 AND @NextClose < @ClosePos SET @ClosePos = @NextClose
                        IF @NextComma > 0 AND @NextComma < @ClosePos SET @ClosePos = @NextComma
                        IF @NextSemi > 0 AND @NextSemi < @ClosePos SET @ClosePos = @NextSemi
                        IF @NlPos > 0 AND @NlPos < @ClosePos SET @ClosePos = @NlPos
                        IF @ClosePos <= @CursorPos SET @CursorPos += 1 ELSE SET @CursorPos = @ClosePos
                    END
                END
            END
            SET @ArgEnd = @CursorPos - 1
            SET @ArgText = LTRIM(RTRIM(SUBSTRING(@Clean, @ArgStart, CASE WHEN @ArgEnd >= @ArgStart THEN @ArgEnd - @ArgStart + 1 ELSE 0 END)))
            IF LEFT(UPPER(@ArgText), 1) = N'@' AND CHARINDEX(N'+', @ArgText) = 0 AND CHARINDEX(N' ', LTRIM(RTRIM(@ArgText))) = 0
                SET @SqlVar = LTRIM(RTRIM(@ArgText))
        END

        IF @ExecKind IS NULL
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END

        IF @HasSpExecuteSql = 1 AND @HasParamList = 1
        BEGIN
            SET @ScanText = @ArgText
            SET @ScanUpper = UPPER(@ScanText)
            SET @HasConcat = CASE WHEN CHARINDEX(N'+', @ScanText) > 0 OR CHARINDEX(N'CONCAT(', @ScanUpper) > 0 THEN 1 ELSE 0 END
            IF @SqlVar IS NOT NULL
            BEGIN
                SET @AssignKey = UPPER(@SqlVar)
                SET @AssignText = NULL
                SELECT @AssignText = AssignText FROM #AssignCache WHERE SqlVarUpper = @AssignKey
                IF @AssignText IS NULL
                BEGIN
                    SET @AssignText = N''
                    SET @AssignPos = 1
                    WHILE @AssignPos <= LEN(@CleanUpper)
                    BEGIN
                        SET @EqPos = CHARINDEX(UPPER(@SqlVar), @CleanUpper, @AssignPos)
                        IF @EqPos = 0 BREAK
                        SET @PrevChar = CASE WHEN @EqPos > 1 THEN SUBSTRING(@CleanUpper, @EqPos - 1, 1) ELSE N' ' END
                        SET @AfterChar = SUBSTRING(@CleanUpperPad, @EqPos + LEN(@SqlVar), 1)
                        IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_@#(]'
                        BEGIN
                            SET @CursorPos = @EqPos + LEN(@SqlVar)
                            IF @CursorPos <= @DefLen
                            BEGIN
                                SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
                                SET @CursorPos = @CursorPos + @WsPos - 1
                            END
                            IF @CursorPos <= @DefLen AND (SUBSTRING(@CleanUpper, @CursorPos, 1) = N'=' OR SUBSTRING(@CleanUpper, @CursorPos, 2) = N'+=')
                            BEGIN
                                SET @ArgEnd = @CursorPos
                                SET @Depth = 0
                                SET @inString = 0
                                WHILE @ArgEnd <= @DefLen
                                BEGIN
                                    IF @inString = 1
                                    BEGIN
                                        SET @ClosePos = CHARINDEX(N'''', @Clean, @ArgEnd)
                                        IF @ClosePos = 0 BEGIN SET @ArgEnd = @DefLen + 1 BREAK END
                                        SET @nxt = CASE WHEN @ClosePos < @DefLen THEN SUBSTRING(@Clean, @ClosePos + 1, 1) ELSE N'' END
                                        IF @nxt = N'''' SET @ArgEnd = @ClosePos + 2
                                        ELSE BEGIN SET @inString = 0 SET @ArgEnd = @ClosePos + 1 END
                                    END
                                    ELSE
                                    BEGIN
                                        SET @ch = SUBSTRING(@Clean, @ArgEnd, 1)
                                        IF @ch = N'''' BEGIN SET @inString = 1 SET @ArgEnd += 1 END
                                        ELSE IF @ch = N'(' BEGIN SET @Depth += 1 SET @ArgEnd += 1 END
                                        ELSE IF @ch = N')' AND @Depth > 0 BEGIN SET @Depth -= 1 SET @ArgEnd += 1 END
                                        ELSE IF @ch = N';' AND @Depth = 0 BREAK
                                        ELSE IF @ch = CHAR(10) AND @Depth = 0
                                        BEGIN
                                            SET @StmtEnd = @ArgEnd + 1
                                            IF @StmtEnd <= @DefLen
                                            BEGIN
                                                SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @StmtEnd, @DefLen - @StmtEnd + 1) + N'!')
                                                SET @StmtEnd = @StmtEnd + @WsPos - 1
                                            END
                                            IF @StmtEnd <= @DefLen AND (
                                                SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SET[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'IF[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'END[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC(%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXECUTE[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SELECT[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DECLARE[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'INSERT[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'UPDATE[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DELETE[^A-Z0-9_]%'
                                                OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'RETURN[^A-Z0-9_]%'
                                            )
                                                BREAK
                                            SET @ArgEnd += 1
                                        END
                                        ELSE
                                        BEGIN
                                            SET @NextQuote = CHARINDEX(N'''', @Clean, @ArgEnd)
                                            SET @NextOpen = CHARINDEX(N'(', @Clean, @ArgEnd)
                                            SET @NextClose = CHARINDEX(N')', @Clean, @ArgEnd)
                                            SET @NextSemi = CHARINDEX(N';', @Clean, @ArgEnd)
                                            SET @NlPos = CHARINDEX(CHAR(10), @Clean, @ArgEnd)
                                            SET @ClosePos = @DefLen + 1
                                            IF @NextQuote > 0 AND @NextQuote < @ClosePos SET @ClosePos = @NextQuote
                                            IF @NextOpen > 0 AND @NextOpen < @ClosePos SET @ClosePos = @NextOpen
                                            IF @NextClose > 0 AND @NextClose < @ClosePos SET @ClosePos = @NextClose
                                            IF @NextSemi > 0 AND @NextSemi < @ClosePos SET @ClosePos = @NextSemi
                                            IF @NlPos > 0 AND @NlPos < @ClosePos SET @ClosePos = @NlPos
                                            IF @ClosePos <= @ArgEnd SET @ArgEnd += 1 ELSE SET @ArgEnd = @ClosePos
                                        END
                                    END
                                END
                                SET @AssignText += N' ' + SUBSTRING(@Clean, @EqPos, CASE WHEN @ArgEnd >= @EqPos THEN @ArgEnd - @EqPos + 1 ELSE 0 END)
                            END
                        END
                        SET @AssignPos = @EqPos + LEN(@SqlVar)
                    END
                    INSERT INTO #AssignCache (SqlVarUpper, AssignText) VALUES (@AssignKey, @AssignText)
                END
                SET @ScanText += N' ' + @AssignText
                SET @ScanUpper = UPPER(@ScanText)
                IF CHARINDEX(N'+', @AssignText) > 0 OR CHARINDEX(N'CONCAT(', UPPER(@AssignText)) > 0 SET @HasConcat = 1
            END
            IF @HasConcat = 0
            BEGIN
                SET @SearchFrom = @ExecPos + @KeywordLen
                CONTINUE
            END
        END

        SET @ScanText = ISNULL(@ArgText, N'')
        SET @AssignText = N''
        IF @SqlVar IS NOT NULL
        BEGIN
            SET @AssignKey = UPPER(@SqlVar)
            SET @AssignText = NULL
            SELECT @AssignText = AssignText FROM #AssignCache WHERE SqlVarUpper = @AssignKey
            IF @AssignText IS NULL
            BEGIN
                SET @AssignText = N''
                SET @AssignPos = 1
                WHILE @AssignPos <= LEN(@CleanUpper)
                BEGIN
                    SET @EqPos = CHARINDEX(UPPER(@SqlVar), @CleanUpper, @AssignPos)
                    IF @EqPos = 0 BREAK
                    SET @PrevChar = CASE WHEN @EqPos > 1 THEN SUBSTRING(@CleanUpper, @EqPos - 1, 1) ELSE N' ' END
                    SET @AfterChar = SUBSTRING(@CleanUpperPad, @EqPos + LEN(@SqlVar), 1)
                    IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_@#(]'
                    BEGIN
                        SET @CursorPos = @EqPos + LEN(@SqlVar)
                        IF @CursorPos <= @DefLen
                        BEGIN
                            SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @CursorPos, @DefLen - @CursorPos + 1) + N'!')
                            SET @CursorPos = @CursorPos + @WsPos - 1
                        END
                        IF @CursorPos <= @DefLen AND (SUBSTRING(@CleanUpper, @CursorPos, 1) = N'=' OR SUBSTRING(@CleanUpper, @CursorPos, 2) = N'+=')
                        BEGIN
                            SET @ArgEnd = @CursorPos
                            SET @Depth = 0
                            SET @inString = 0
                            WHILE @ArgEnd <= @DefLen
                            BEGIN
                                IF @inString = 1
                                BEGIN
                                    SET @ClosePos = CHARINDEX(N'''', @Clean, @ArgEnd)
                                    IF @ClosePos = 0 BEGIN SET @ArgEnd = @DefLen + 1 BREAK END
                                    SET @nxt = CASE WHEN @ClosePos < @DefLen THEN SUBSTRING(@Clean, @ClosePos + 1, 1) ELSE N'' END
                                    IF @nxt = N'''' SET @ArgEnd = @ClosePos + 2
                                    ELSE BEGIN SET @inString = 0 SET @ArgEnd = @ClosePos + 1 END
                                END
                                ELSE
                                BEGIN
                                    SET @ch = SUBSTRING(@Clean, @ArgEnd, 1)
                                    IF @ch = N'''' BEGIN SET @inString = 1 SET @ArgEnd += 1 END
                                    ELSE IF @ch = N'(' BEGIN SET @Depth += 1 SET @ArgEnd += 1 END
                                    ELSE IF @ch = N')' AND @Depth > 0 BEGIN SET @Depth -= 1 SET @ArgEnd += 1 END
                                    ELSE IF @ch = N';' AND @Depth = 0 BREAK
                                    ELSE IF @ch = CHAR(10) AND @Depth = 0
                                    BEGIN
                                        SET @StmtEnd = @ArgEnd + 1
                                        IF @StmtEnd <= @DefLen
                                        BEGIN
                                            SET @WsPos = PATINDEX(N'%[^' + N' ' + CHAR(10) + N']%', SUBSTRING(@CleanUpper, @StmtEnd, @DefLen - @StmtEnd + 1) + N'!')
                                            SET @StmtEnd = @StmtEnd + @WsPos - 1
                                        END
                                        IF @StmtEnd <= @DefLen AND (
                                            SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SET[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'IF[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'END[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXEC(%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'EXECUTE[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'SELECT[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DECLARE[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'INSERT[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'UPDATE[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'DELETE[^A-Z0-9_]%'
                                            OR SUBSTRING(@CleanUpperPad10, @StmtEnd, 10) LIKE N'RETURN[^A-Z0-9_]%'
                                        )
                                            BREAK
                                        SET @ArgEnd += 1
                                    END
                                    ELSE
                                    BEGIN
                                        SET @NextQuote = CHARINDEX(N'''', @Clean, @ArgEnd)
                                        SET @NextOpen = CHARINDEX(N'(', @Clean, @ArgEnd)
                                        SET @NextClose = CHARINDEX(N')', @Clean, @ArgEnd)
                                        SET @NextSemi = CHARINDEX(N';', @Clean, @ArgEnd)
                                        SET @NlPos = CHARINDEX(CHAR(10), @Clean, @ArgEnd)
                                        SET @ClosePos = @DefLen + 1
                                        IF @NextQuote > 0 AND @NextQuote < @ClosePos SET @ClosePos = @NextQuote
                                        IF @NextOpen > 0 AND @NextOpen < @ClosePos SET @ClosePos = @NextOpen
                                        IF @NextClose > 0 AND @NextClose < @ClosePos SET @ClosePos = @NextClose
                                        IF @NextSemi > 0 AND @NextSemi < @ClosePos SET @ClosePos = @NextSemi
                                        IF @NlPos > 0 AND @NlPos < @ClosePos SET @ClosePos = @NlPos
                                        IF @ClosePos <= @ArgEnd SET @ArgEnd += 1 ELSE SET @ArgEnd = @ClosePos
                                    END
                                END
                            END
                            SET @AssignText += N' ' + SUBSTRING(@Clean, @EqPos, CASE WHEN @ArgEnd >= @EqPos THEN @ArgEnd - @EqPos + 1 ELSE 0 END)
                        END
                    END
                    SET @AssignPos = @EqPos + LEN(@SqlVar)
                END
                INSERT INTO #AssignCache (SqlVarUpper, AssignText) VALUES (@AssignKey, @AssignText)
            END
            SET @ScanText += N' ' + @AssignText
        END
        SET @ScanUpper = UPPER(@ScanText)
        SET @HasConcat = CASE WHEN CHARINDEX(N'+', @ScanText) > 0 OR CHARINDEX(N'CONCAT(', @ScanUpper) > 0 THEN 1 ELSE 0 END

        IF @HasSpExecuteSql = 1 AND @HasParamList = 1 AND @HasConcat = 0
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
        IF @HasSpExecuteSql = 0 AND @ExecKind = 'EXEC_PAREN' AND @HasConcat = 0 AND LEFT(LTRIM(@ArgText), 1) IN (N'''', N'N')
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
        IF NOT EXISTS (SELECT 1 FROM #Params WHERE ObjectId = @ObjectId AND CHARINDEX(UPPER(ParamName), @ScanUpper) > 0)
           AND NOT EXISTS (SELECT 1 FROM #Aliases WHERE CHARINDEX(LocalName, @ScanUpper) > 0)
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END

        SET @Matched = N''
        SET @StringUnescaped = 0
        SET @StringEscaped = 0
        SET @NonStringHit = 0
        SET @QuoteNameGuard = 0
        SET @ReplaceGuard = 0
        SET @ScanCacheHit = 0
        SELECT @Matched = Matched, @StringUnescaped = StringUnescaped, @StringEscaped = StringEscaped, @NonStringHit = NonStringHit, @ScanCacheHit = 1
        FROM #ScanCache WHERE ScanText = @ScanText
        IF @ScanCacheHit = 0
        BEGIN
            SET @ScanUpperPad = @ScanUpper + N' '
            SET @ScanNoSpace = REPLACE(@ScanUpper, N' ', N'')
            SET @ScanNoSpaceNl = REPLACE(@ScanNoSpace, CHAR(10), N'')

            DECLARE HitCursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT ParamName, IsStringType, ParamName FROM #Params WHERE ObjectId = @ObjectId
            UNION ALL
            SELECT LocalName, IsStringType, ParamName FROM #Aliases
            OPEN HitCursor
            FETCH NEXT FROM HitCursor INTO @WorkName, @IsStringParam, @ParamName
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @ParamHit = 0
                SET @SearchFrom = 1
                WHILE @SearchFrom <= LEN(@ScanUpper)
                BEGIN
                    SET @AssignPos = CHARINDEX(UPPER(@WorkName), @ScanUpper, @SearchFrom)
                    IF @AssignPos = 0 BREAK
                    SET @PrevChar = CASE WHEN @AssignPos > 1 THEN SUBSTRING(@ScanUpper, @AssignPos - 1, 1) ELSE N' ' END
                    SET @AfterChar = SUBSTRING(@ScanUpperPad, @AssignPos + LEN(@WorkName), 1)
                    IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_@#]'
                    BEGIN
                        SET @CursorPos = @AssignPos - 1
                        WHILE @CursorPos >= 1 AND SUBSTRING(@ScanUpper, @CursorPos, 1) IN (N' ', CHAR(10)) SET @CursorPos -= 1
                        SET @Token = N''
                        SET @i = @CursorPos
                        WHILE @i >= 1 AND SUBSTRING(@ScanUpper, @i, 1) LIKE N'[A-Z0-9_]'
                        BEGIN
                            SET @Token = SUBSTRING(@ScanUpper, @i, 1) + @Token
                            SET @i -= 1
                        END
                        SET @i = @AssignPos + LEN(@WorkName)
                        WHILE @i <= LEN(@ScanUpper) AND SUBSTRING(@ScanUpper, @i, 1) IN (N' ', CHAR(10)) SET @i += 1
                        SET @AfterChar = CASE WHEN @i <= LEN(@ScanUpper) THEN SUBSTRING(@ScanUpper, @i, 1) ELSE N' ' END
                        IF @CursorPos >= 1 AND SUBSTRING(@ScanUpper, @CursorPos, 1) = N'+'
                            SET @ParamHit = 1
                        IF @AfterChar = N'+'
                            SET @ParamHit = 1
                        IF @Token IN (N'QUOTENAME', N'REPLACE', N'CAST', N'CONVERT', N'CONCAT')
                            SET @ParamHit = 1
                        IF @Token = N'QUOTENAME' SET @QuoteNameGuard = 1
                        IF @Token = N'REPLACE' SET @ReplaceGuard = 1
                        IF CHARINDEX(N'QUOTENAME(' + UPPER(@WorkName), @ScanNoSpace) > 0
                           OR CHARINDEX(N'QUOTENAME(' + UPPER(@WorkName), @ScanNoSpaceNl) > 0
                            SET @QuoteNameGuard = 1
                        IF CHARINDEX(N'REPLACE(' + UPPER(@WorkName), @ScanNoSpace) > 0
                            SET @ReplaceGuard = 1
                    END
                    SET @SearchFrom = @AssignPos + LEN(@WorkName)
                END
                IF @ParamHit = 1
                BEGIN
                    IF CHARINDEX(@ParamName, ISNULL(@Matched, N'')) = 0
                        SET @Matched = CASE WHEN @Matched = N'' THEN @ParamName ELSE @Matched + N', ' + @ParamName END
                    IF @QuoteNameGuard = 1 AND CHARINDEX(N'QUOTENAME(' + UPPER(@WorkName), @ScanNoSpaceNl) > 0
                       AND CHARINDEX(N'+' + UPPER(@WorkName), @ScanNoSpaceNl) = 0
                       AND CHARINDEX(UPPER(@WorkName) + N'+', @ScanNoSpaceNl) = 0
                        SET @ParamHit = 1
                    ELSE IF @IsStringParam = 1 AND @ReplaceGuard = 1 AND CHARINDEX(N'REPLACE(' + UPPER(@WorkName), @ScanNoSpace) > 0
                        SET @StringEscaped = 1
                    ELSE IF @IsStringParam = 1
                        SET @StringUnescaped = 1
                    ELSE
                        SET @NonStringHit = 1
                END
                SET @QuoteNameGuard = 0
                SET @ReplaceGuard = 0
                FETCH NEXT FROM HitCursor INTO @WorkName, @IsStringParam, @ParamName
            END
            CLOSE HitCursor
            DEALLOCATE HitCursor

            INSERT INTO #ScanCache (ScanText, Matched, StringUnescaped, StringEscaped, NonStringHit)
            VALUES (@ScanText, ISNULL(@Matched, N''), @StringUnescaped, @StringEscaped, @NonStringHit)
        END

        SET @Criticality = NULL
        SET @CritRank = 0
        SET @FindingReason = NULL
        SET @Recommended = N'Rewrite the dynamic SQL to use sys.sp_executesql with named parameters. Keep values out of the command text. Wrap identifier concatenations with QUOTENAME.'

        IF @StringUnescaped = 1 AND @HasSpExecuteSql = 0
        BEGIN
            SET @Criticality = 'Critical'
            SET @CritRank = 4
            SET @FindingReason = N'EXEC/EXECUTE runs concatenated dynamic SQL and a string input parameter is concatenated without QUOTENAME or quote-doubling.'
        END
        ELSE IF @StringUnescaped = 1 AND @HasSpExecuteSql = 1 AND @HasParamList = 0
        BEGIN
            SET @Criticality = 'High'
            SET @CritRank = 3
            SET @FindingReason = N'sp_executesql is called without a parameter list and a string input parameter is concatenated into the command text.'
        END
        ELSE IF @StringUnescaped = 1 AND @HasSpExecuteSql = 1 AND @HasParamList = 1
        BEGIN
            SET @Criticality = 'High'
            SET @CritRank = 3
            SET @FindingReason = N'sp_executesql still concatenates a string input parameter into the command text, so the parameter list does not protect that value.'
        END
        ELSE IF @StringEscaped = 1
        BEGIN
            SET @Criticality = 'High'
            SET @CritRank = 3
            SET @FindingReason = N'A string input parameter is concatenated after REPLACE quote-doubling. That reduces risk but is not a substitute for named parameters.'
        END
        ELSE IF @NonStringHit = 1 AND @HasSpExecuteSql = 0
        BEGIN
            SET @Criticality = 'High'
            SET @CritRank = 3
            SET @FindingReason = N'EXEC/EXECUTE concatenates a non-string input parameter into dynamic SQL instead of using a named sp_executesql parameter.'
        END
        ELSE IF @NonStringHit = 1 AND @HasSpExecuteSql = 1
        BEGIN
            SET @Criticality = 'High'
            SET @CritRank = 3
            SET @FindingReason = N'sp_executesql concatenates a non-string input parameter into the command text.'
        END
        ELSE IF @Matched <> N'' AND @HasConcat = 1
        BEGIN
            SET @Criticality = 'Low'
            SET @CritRank = 1
            SET @FindingReason = N'Dynamic SQL concatenates an input parameter, and the matched parameter is guarded with QUOTENAME.'
        END
        IF @Matched <> N'' AND @Criticality IS NOT NULL AND @CritRank >= @MinRank
        BEGIN
            SET @LineNumber = 1 + LEN(SUBSTRING(@Definition, 1, @ExecPos - 1)) - LEN(REPLACE(SUBSTRING(@Definition, 1, @ExecPos - 1), CHAR(10), N''))
            SET @Snippet = LEFT(LTRIM(RTRIM(REPLACE(REPLACE(SUBSTRING(@Definition, @ExecPos, 400), CHAR(10), N' '), CHAR(9), N' '))), 400)
            INSERT INTO #Findings (DatabaseName, SchemaName, ProcedureName, FullName, LineNumber, Criticality, CritRank, FindingReason, MatchedParameters, DynamicSqlSnippet, RecommendedAction)
            VALUES (@Database, @Schema, @Proc, @Schema + N'.' + @Proc, @LineNumber, @Criticality, @CritRank, @FindingReason, NULLIF(@Matched, N''), @Snippet, @Recommended)
        END

        SET @SearchFrom = @ExecPos + @KeywordLen
    END

NextProc:
    IF @ShowProgress = 1
    BEGIN
        SET @ProgressMsg = N'FindInjectionPoints: finished ' + @Schema + N'.' + @Proc + N' in ' + CONVERT(varchar(20), CONVERT(decimal(12, 3), CASE WHEN DATEDIFF(millisecond, @ProcStart, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF(millisecond, @ProcStart, SYSDATETIME()) END / 1000.0)) + N' s, ' + CONVERT(varchar(20), (SELECT COUNT(*) FROM #Findings) - @ProcFindingStart) + N' findings.'
        SET @ProgressMsg = REPLACE(@ProgressMsg, N'%', N'%%')
        RAISERROR(@ProgressMsg, 0, 1) WITH NOWAIT
    END
    FETCH NEXT FROM ProcCursor INTO @ObjectId, @Schema, @Proc, @Definition
END
CLOSE ProcCursor
DEALLOCATE ProcCursor

SELECT @FindingCount = COUNT(*) FROM #Findings
IF @ShowProgress = 1
BEGIN
    SET @ProgressMsg = N'FindInjectionPoints: finished ' + @Database + N', ' + CONVERT(varchar(20), @FindingCount) + N' findings in ' + CONVERT(varchar(20), CONVERT(decimal(12, 3), CASE WHEN DATEDIFF(millisecond, @ScanStart, SYSDATETIME()) < 0 THEN 0 ELSE DATEDIFF(millisecond, @ScanStart, SYSDATETIME()) END / 1000.0)) + N' s.'
    SET @ProgressMsg = REPLACE(@ProgressMsg, N'%', N'%%')
    RAISERROR(@ProgressMsg, 0, 1) WITH NOWAIT
END

SELECT DatabaseName, SchemaName, ProcedureName, FullName, LineNumber, Criticality, FindingReason, MatchedParameters, DynamicSqlSnippet, RecommendedAction
FROM #Findings
ORDER BY CritRank DESC, SchemaName, ProcedureName, LineNumber
GO

PRINT 'Procedure created successfully.'
GO
