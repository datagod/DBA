/*
  FixInjectionPoints.sql
  2027 advanced procedures

  Requires SQL Server 2019 (15.x) or later on the instance.

  Deploy to the tool database, then execute:
    EXEC dbo.FixInjectionPoints @Database = N'YourDatabase', @ProcedureName = N'YourProcedure'
    EXEC dbo.FixInjectionPoints @Database = N'YourDatabase', @ProcedureName = N'dbo.YourProcedure'
    EXEC dbo.FixInjectionPoints @Database = N'YourDatabase', @SchemaName = N'dbo', @ProcedureName = N'YourProcedure', @Execute = 0
    EXEC dbo.FixInjectionPoints @Database = N'YourDatabase', @ProcedureName = N'YourProcedure', @Execute = 1

  Rewrites one stored procedure so concatenated EXEC(@sql) / EXECUTE(@sql) calls
  become sys.sp_executesql with named parameters. Value concatenations such as
  ''' + @Param + ''' are turned into @Param placeholders. Identifier concatenations
  (table, schema, column, database names) are wrapped with QUOTENAME instead of
  being forced into a parameter, because T-SQL cannot parameterize identifiers.

  @Execute = 0 (default) returns a preview: summary row plus the full rewritten
  CREATE OR ALTER PROCEDURE script as nvarchar(max). @Execute = 1 applies that
  script in @Database. Review the preview before applying. ManualReviewNotes
  lists sites that could not be rewritten safely.
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO

IF OBJECT_ID(N'dbo.FixInjectionPoints', N'P') IS NOT NULL
BEGIN
    PRINT 'Dropping: FixInjectionPoints'
    DROP PROCEDURE dbo.FixInjectionPoints
END
GO

PRINT 'Creating: FixInjectionPoints'
GO

CREATE PROCEDURE dbo.FixInjectionPoints
(
    @Database       sysname = NULL,
    @ProcedureName  sysname,
    @SchemaName     sysname = N'dbo',
    @Execute        bit     = 0
)
AS
---------------------------------------------------------------------------------------------------
-- Date Created: 2026-12-27
-- Author:       William McEvoy
-- Description:  Rewrites a target stored procedure to replace injectable EXEC/EXECUTE dynamic SQL
--               with sys.sp_executesql and named parameters. Previews by default. Requires SQL
--               Server 2019 (15.x) or later. Does not scan a whole database; use
--               dbo.FindInjectionPoints for that.
---------------------------------------------------------------------------------------------------
-- Version:      1.0
-- Date Revised: 2026-12-27
-- Author:       William McEvoy
-- Reason:       Initial release.
---------------------------------------------------------------------------------------------------
SET NOCOUNT ON

DECLARE
    @MajorVersion      tinyint,
    @QuotedDatabase    nvarchar(260),
    @Sql               nvarchar(max),
    @ObjectId          int,
    @Definition        nvarchar(max),
    @Clean             nvarchar(max),
    @CleanUpper        nvarchar(max),
    @CodeOnly          nvarchar(max),
    @CodeUpper         nvarchar(max),
    @NewDef            nvarchar(max),
    @DefLen            int,
    @i                 int,
    @ch                nchar(1),
    @nxt               nchar(1),
    @inString          bit,
    @inBracket         bit,
    @inQuoteIdent      bit,
    @inLineComment     bit,
    @inBlockComment    bit,
    @SearchFrom        int,
    @ExecPos           int,
    @ExecutePos        int,
    @KeywordLen        int,
    @PrevChar          nchar(1),
    @AfterChar         nchar(1),
    @CursorPos         int,
    @Depth             int,
    @ArgStart          int,
    @ArgEnd            int,
    @ArgText           nvarchar(max),
    @ExecKind          varchar(20),
    @SqlVar            sysname,
    @DotPos            int,
    @Token             nvarchar(256),
    @WorkSchema        sysname,
    @WorkProc          sysname,
    @AssignPos         int,
    @EqPos             int,
    @RhsStart          int,
    @RhsEnd            int,
    @RhsText           nvarchar(max),
    @StmtEnd           int,
    @RewrittenRhs      nvarchar(max),
    @ChangesMade       nvarchar(max),
    @ManualNotes       nvarchar(max),
    @AppliedFlag       bit,
    @ApplyError        nvarchar(4000),
    @HeaderComments    nvarchar(max),
    @BodyAsPos         int,
    @CreatePos         int,
    @CreateEnd         int,
    @ParamName         sysname,
    @ParamType         nvarchar(200),
    @IsStringParam     bit,
    @ParamDefs         nvarchar(max),
    @ParamAssign       nvarchar(max),
    @UsedParams        nvarchar(max),
    @IdentParams       nvarchar(max),
    @LineNumber        int,
    @FixVar            sysname,
    @FixVarSeq         int,
    @NeedDeclare       bit,
    @DeclareBlock      nvarchar(max),
    @InsertPos         int,
    @PieceNo           int,
    @PieceText         nvarchar(max),
    @PieceKind         varchar(20),
    @Decoded           nvarchar(max),
    @Frag              nvarchar(max),
    @OutExpr           nvarchar(max),
    @SkipLeadQuote     bit,
    @LookKind          varchar(20),
    @LookText          nvarchar(max),
    @InnerParam        sysname,
    @ContextUpper      nvarchar(max),
    @IsIdentContext    bit,
    @IsValueParam      bit,
    @EditStart         int,
    @EditEnd           int,
    @SiteRewritten     bit,
    @AnyChange         bit,
    @BeginPos          int,
    @SpExecSql         nvarchar(max),
    @OrigDb            sysname,
    @UseSql            nvarchar(300),
    @PrevWord          nvarchar(30),
    @HasParamList      bit,
    @WorkName          nvarchar(256)

SET @MajorVersion = CONVERT(tinyint, LEFT(CAST(SERVERPROPERTY('ProductVersion') AS varchar(30)), NULLIF(CHARINDEX('.', CAST(SERVERPROPERTY('ProductVersion') AS varchar(30))), 0) - 1))
IF @MajorVersion < 15
BEGIN
    RAISERROR('FixInjectionPoints requires SQL Server 2019 (15.x) or later. This instance is version %d.', 16, 1, @MajorVersion)
    RETURN
END

IF @Database IS NULL OR LTRIM(RTRIM(@Database)) = N''
    SET @Database = DB_NAME()
IF @ProcedureName IS NULL OR LTRIM(RTRIM(@ProcedureName)) = N''
BEGIN
    RAISERROR('@ProcedureName is required.', 16, 1)
    RETURN
END
IF @SchemaName IS NULL OR LTRIM(RTRIM(@SchemaName)) = N''
    SET @SchemaName = N'dbo'
IF @Execute IS NULL
    SET @Execute = 0

SET @WorkSchema = @SchemaName
SET @WorkProc = @ProcedureName
IF CHARINDEX(N'.', @ProcedureName) > 0
BEGIN
    SET @WorkSchema = PARSENAME(@ProcedureName, 2)
    SET @WorkProc = PARSENAME(@ProcedureName, 1)
    IF @WorkSchema IS NULL OR @WorkProc IS NULL
    BEGIN
        RAISERROR('Could not parse @ProcedureName as Schema.Procedure.', 16, 1)
        RETURN
    END
END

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

SET @QuotedDatabase = QUOTENAME(@Database)
SET @ChangesMade = N''
SET @ManualNotes = N''
SET @AppliedFlag = 0
SET @AnyChange = 0
SET @FixVarSeq = 0
SET @NeedDeclare = 0
SET @DeclareBlock = N''
SET @UsedParams = N''
SET @IdentParams = N''

IF OBJECT_ID(N'tempdb..#Params') IS NOT NULL DROP TABLE #Params
IF OBJECT_ID(N'tempdb..#Edits') IS NOT NULL DROP TABLE #Edits
IF OBJECT_ID(N'tempdb..#Pieces') IS NOT NULL DROP TABLE #Pieces
IF OBJECT_ID(N'tempdb..#ValueParams') IS NOT NULL DROP TABLE #ValueParams
IF OBJECT_ID(N'tempdb..#AssignDone') IS NOT NULL DROP TABLE #AssignDone

CREATE TABLE #Params
(
    ParamName      sysname        NOT NULL PRIMARY KEY,
    TypeDecl       nvarchar(200)  NOT NULL,
    IsStringType   bit            NOT NULL
)
CREATE TABLE #Edits
(
    EditId         int            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
    StartPos       int            NOT NULL,
    EndPos         int            NOT NULL,
    NewText        nvarchar(max)  NOT NULL
)
CREATE TABLE #Pieces
(
    PieceNo        int            NOT NULL PRIMARY KEY,
    PieceText      nvarchar(max)  NOT NULL,
    PieceKind      varchar(20)    NOT NULL
)
CREATE TABLE #ValueParams
(
    ParamName      sysname        NOT NULL PRIMARY KEY
)
CREATE TABLE #AssignDone
(
    StartPos       int            NOT NULL PRIMARY KEY
)

SET @Sql = N'
SELECT @ObjectId = p.object_id, @Definition = m.definition
FROM ' + @QuotedDatabase + N'.sys.procedures AS p
INNER JOIN ' + @QuotedDatabase + N'.sys.schemas AS s ON s.schema_id = p.schema_id
LEFT JOIN ' + @QuotedDatabase + N'.sys.sql_modules AS m ON m.object_id = p.object_id
WHERE s.name = @WorkSchema AND p.name = @WorkProc'
EXEC sys.sp_executesql @Sql, N'@WorkSchema sysname, @WorkProc sysname, @ObjectId int OUTPUT, @Definition nvarchar(max) OUTPUT', @WorkSchema = @WorkSchema, @WorkProc = @WorkProc, @ObjectId = @ObjectId OUTPUT, @Definition = @Definition OUTPUT

IF @ObjectId IS NULL
BEGIN
    RAISERROR('Stored procedure %s.%s was not found in database ''%s''.', 16, 1, @WorkSchema, @WorkProc, @Database)
    RETURN
END
IF @Definition IS NULL OR LEN(@Definition) = 0
BEGIN
    RAISERROR('Stored procedure %s.%s is encrypted or has no readable definition.', 16, 1, @WorkSchema, @WorkProc)
    RETURN
END

SET @Sql = N'
INSERT INTO #Params (ParamName, TypeDecl, IsStringType)
SELECT par.name,
       t.name + CASE
           WHEN t.name IN (N''varchar'', N''char'', N''varbinary'', N''binary'') THEN N''('' + CASE WHEN par.max_length = -1 THEN N''max'' ELSE CONVERT(varchar(10), par.max_length) END + N'')''
           WHEN t.name IN (N''nvarchar'', N''nchar'') THEN N''('' + CASE WHEN par.max_length = -1 THEN N''max'' ELSE CONVERT(varchar(10), par.max_length / 2) END + N'')''
           WHEN t.name IN (N''decimal'', N''numeric'') THEN N''('' + CONVERT(varchar(10), par.precision) + N'','' + CONVERT(varchar(10), par.scale) + N'')''
           WHEN t.name IN (N''datetime2'', N''time'', N''datetimeoffset'') THEN N''('' + CONVERT(varchar(10), par.scale) + N'')''
           WHEN t.name = N''sysname'' THEN N''(128)''
           ELSE N''''
       END,
       CASE WHEN t.name IN (N''varchar'', N''nvarchar'', N''char'', N''nchar'', N''text'', N''ntext'', N''sysname'', N''xml'') THEN 1 ELSE 0 END
FROM ' + @QuotedDatabase + N'.sys.parameters AS par
INNER JOIN ' + @QuotedDatabase + N'.sys.types AS t ON t.user_type_id = par.user_type_id
WHERE par.object_id = @ObjectId
  AND par.parameter_id > 0
  AND par.is_output = 0'
EXEC sys.sp_executesql @Sql, N'@ObjectId int', @ObjectId = @ObjectId

SET @Definition = REPLACE(REPLACE(@Definition, CHAR(13) + CHAR(10), CHAR(10)), CHAR(13), CHAR(10))
SET @DefLen = CONVERT(int, DATALENGTH(@Definition) / 2)
SET @Clean = N''
SET @i = 1
SET @inString = 0
SET @inBracket = 0
SET @inQuoteIdent = 0
SET @inLineComment = 0
SET @inBlockComment = 0

WHILE @i <= @DefLen
BEGIN
    SET @ch = SUBSTRING(@Definition, @i, 1)
    SET @nxt = CASE WHEN @i < @DefLen THEN SUBSTRING(@Definition, @i + 1, 1) ELSE N'' END
    IF @inLineComment = 1
    BEGIN
        IF @ch = CHAR(10) BEGIN SET @Clean += @ch SET @inLineComment = 0 END ELSE SET @Clean += N' '
        SET @i += 1
        CONTINUE
    END
    IF @inBlockComment = 1
    BEGIN
        IF @ch = N'*' AND @nxt = N'/' BEGIN SET @Clean += N'  ' SET @inBlockComment = 0 SET @i += 2 CONTINUE END
        IF @ch = CHAR(10) SET @Clean += @ch ELSE SET @Clean += N' '
        SET @i += 1
        CONTINUE
    END
    IF @inString = 1
    BEGIN
        SET @Clean += @ch
        IF @ch = N''''
        BEGIN
            IF @nxt = N'''' BEGIN SET @Clean += @nxt SET @i += 2 CONTINUE END
            SET @inString = 0
        END
        SET @i += 1
        CONTINUE
    END
    IF @inBracket = 1
    BEGIN
        SET @Clean += @ch
        IF @ch = N']' SET @inBracket = 0
        SET @i += 1
        CONTINUE
    END
    IF @inQuoteIdent = 1
    BEGIN
        SET @Clean += @ch
        IF @ch = N'"' SET @inQuoteIdent = 0
        SET @i += 1
        CONTINUE
    END
    IF @ch = N'-' AND @nxt = N'-' BEGIN SET @Clean += N'  ' SET @inLineComment = 1 SET @i += 2 CONTINUE END
    IF @ch = N'/' AND @nxt = N'*' BEGIN SET @Clean += N'  ' SET @inBlockComment = 1 SET @i += 2 CONTINUE END
    IF @ch = N'''' BEGIN SET @Clean += @ch SET @inString = 1 SET @i += 1 CONTINUE END
    IF @ch = N'[' BEGIN SET @Clean += @ch SET @inBracket = 1 SET @i += 1 CONTINUE END
    IF @ch = N'"' BEGIN SET @Clean += @ch SET @inQuoteIdent = 1 SET @i += 1 CONTINUE END
    SET @Clean += @ch
    SET @i += 1
END

SET @CleanUpper = UPPER(@Clean)
SET @CodeOnly = @Clean
SET @i = 1
SET @inString = 0
WHILE @i <= @DefLen
BEGIN
    SET @ch = SUBSTRING(@CodeOnly, @i, 1)
    SET @nxt = CASE WHEN @i < @DefLen THEN SUBSTRING(@CodeOnly, @i + 1, 1) ELSE N'' END
    IF @inString = 1
    BEGIN
        IF @ch = N'''' AND @nxt = N''''
        BEGIN
            SET @CodeOnly = STUFF(@CodeOnly, @i, 2, N'  ')
            SET @i += 2
            CONTINUE
        END
        IF @ch = N'''' SET @inString = 0
        ELSE SET @CodeOnly = STUFF(@CodeOnly, @i, 1, N' ')
        SET @i += 1
        CONTINUE
    END
    IF @ch = N'''' SET @inString = 1
    SET @i += 1
END
SET @CodeUpper = UPPER(@CodeOnly)
SET @NewDef = @Definition

SET @SearchFrom = 1
WHILE @SearchFrom <= @DefLen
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
    SET @AfterChar = SUBSTRING(@CleanUpper + N' ', @ExecPos + @KeywordLen, 1)
    IF @PrevChar LIKE N'[A-Z0-9_@#]' OR @AfterChar LIKE N'[A-Z0-9_]'
    BEGIN
        SET @SearchFrom = @ExecPos + 1
        CONTINUE
    END

    SET @CursorPos = @ExecPos + @KeywordLen
    WHILE @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CursorPos += 1
    IF @CursorPos > @DefLen BEGIN SET @SearchFrom = @ExecPos + @KeywordLen CONTINUE END

    SET @ExecKind = NULL
    SET @SqlVar = NULL
    SET @ArgText = N''
    SET @ArgStart = @CursorPos
    SET @ArgEnd = @CursorPos

    IF SUBSTRING(@CleanUpper, @CursorPos, 1) = N'@'
    BEGIN
        SET @i = @CursorPos + 1
        WHILE @i <= @DefLen AND SUBSTRING(@CleanUpper, @i, 1) LIKE N'[A-Z0-9_@#]' SET @i += 1
        SET @Token = SUBSTRING(@Clean, @CursorPos, @i - @CursorPos)
        SET @CursorPos = @i
        WHILE @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CursorPos += 1
        IF @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) = N'='
        BEGIN
            SET @SearchFrom = @CursorPos + 1
            CONTINUE
        END
        SET @ExecKind = 'EXEC_VAR'
        SET @SqlVar = @Token
        SET @ArgStart = @ExecPos
        SET @ArgEnd = @i - 1
        SET @ArgText = @Token
    END
    ELSE IF SUBSTRING(@CleanUpper, @CursorPos, 1) = N'('
    BEGIN
        SET @Depth = 1
        SET @inString = 0
        SET @ArgStart = @CursorPos + 1
        SET @CursorPos += 1
        WHILE @CursorPos <= @DefLen AND @Depth > 0
        BEGIN
            SET @ch = SUBSTRING(@Clean, @CursorPos, 1)
            SET @nxt = CASE WHEN @CursorPos < @DefLen THEN SUBSTRING(@Clean, @CursorPos + 1, 1) ELSE N'' END
            IF @inString = 1
            BEGIN
                IF @ch = N''''
                BEGIN
                    IF @nxt = N'''' SET @CursorPos += 1 ELSE SET @inString = 0
                END
            END
            ELSE
            BEGIN
                IF @ch = N'''' SET @inString = 1
                ELSE IF @ch = N'(' SET @Depth += 1
                ELSE IF @ch = N')' SET @Depth -= 1
            END
            IF @Depth > 0 SET @CursorPos += 1
        END
        SET @ArgEnd = @CursorPos
        SET @ArgText = LTRIM(RTRIM(SUBSTRING(@Clean, @ArgStart, CASE WHEN @CursorPos - 1 >= @ArgStart THEN @CursorPos - @ArgStart ELSE 0 END)))
        IF LEFT(UPPER(@ArgText), 1) = N'@' AND CHARINDEX(N'+', @ArgText) = 0 AND CHARINDEX(N' ', @ArgText) = 0 AND CHARINDEX(CHAR(10), @ArgText) = 0
        BEGIN
            SET @ExecKind = 'EXEC_VAR'
            SET @SqlVar = @ArgText
        END
        ELSE IF CHARINDEX(N'+', @ArgText) > 0 OR CHARINDEX(N'CONCAT', UPPER(@ArgText)) > 0
            SET @ExecKind = 'EXEC_CONCAT'
        ELSE
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
    END
    ELSE
    BEGIN
        SET @WorkName = N''
        WHILE @CursorPos <= @DefLen AND (SUBSTRING(@CleanUpper, @CursorPos, 1) LIKE N'[A-Z0-9_@#.]' OR SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N'[', N']'))
        BEGIN
            SET @WorkName += SUBSTRING(@Clean, @CursorPos, 1)
            SET @CursorPos += 1
        END
        SET @WorkName = REPLACE(REPLACE(@WorkName, N'[', N''), N']', N'')
        IF CHARINDEX(N'.', @WorkName) > 0
            SET @WorkName = PARSENAME(@WorkName, 1)
        IF UPPER(ISNULL(@WorkName, N'')) <> N'SP_EXECUTESQL'
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
        WHILE @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CursorPos += 1
        SET @ArgStart = @CursorPos
        SET @Depth = 0
        SET @inString = 0
        SET @HasParamList = 0
        WHILE @CursorPos <= @DefLen
        BEGIN
            SET @ch = SUBSTRING(@Clean, @CursorPos, 1)
            SET @nxt = CASE WHEN @CursorPos < @DefLen THEN SUBSTRING(@Clean, @CursorPos + 1, 1) ELSE N'' END
            IF @inString = 1
            BEGIN
                IF @ch = N''''
                BEGIN
                    IF @nxt = N'''' SET @CursorPos += 1 ELSE SET @inString = 0
                END
            END
            ELSE
            BEGIN
                IF @ch = N'''' SET @inString = 1
                ELSE IF @ch = N'(' SET @Depth += 1
                ELSE IF @ch = N')' AND @Depth > 0 SET @Depth -= 1
                ELSE IF @ch = N',' AND @Depth = 0 BEGIN SET @HasParamList = 1 BREAK END
                ELSE IF @ch = N';' AND @Depth = 0 BREAK
                ELSE IF @ch = CHAR(10) AND @Depth = 0
                BEGIN
                    SET @StmtEnd = @CursorPos + 1
                    WHILE @StmtEnd <= @DefLen AND SUBSTRING(@CleanUpper, @StmtEnd, 1) IN (N' ', CHAR(10), CHAR(9)) SET @StmtEnd += 1
                    IF @StmtEnd <= @DefLen AND (
                        SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'SET[^A-Z0-9_]%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'IF[^A-Z0-9_]%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'END[^A-Z0-9_]%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXEC[^A-Z0-9_]%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXEC(%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'SELECT[^A-Z0-9_]%'
                        OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'DECLARE[^A-Z0-9_]%'
                    )
                        BREAK
                END
            END
            SET @CursorPos += 1
        END
        SET @ArgEnd = @CursorPos - 1
        WHILE @ArgEnd >= @ArgStart AND SUBSTRING(@Clean, @ArgEnd, 1) IN (N' ', CHAR(10), CHAR(9), N';') SET @ArgEnd -= 1
        SET @ArgText = LTRIM(RTRIM(SUBSTRING(@Clean, @ArgStart, CASE WHEN @ArgEnd >= @ArgStart THEN @ArgEnd - @ArgStart + 1 ELSE 0 END)))
        IF @HasParamList = 1
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
        IF LEFT(UPPER(@ArgText), 1) = N'@' AND CHARINDEX(N'+', @ArgText) = 0 AND CHARINDEX(N' ', @ArgText) = 0 AND CHARINDEX(CHAR(10), @ArgText) = 0
        BEGIN
            SET @ExecKind = 'EXEC_VAR'
            SET @SqlVar = @ArgText
            SET @ArgStart = @ExecPos
        END
        ELSE IF CHARINDEX(N'+', @ArgText) > 0 OR CHARINDEX(N'CONCAT', UPPER(@ArgText)) > 0
            SET @ExecKind = 'EXEC_CONCAT'
        ELSE
        BEGIN
            SET @SearchFrom = @ExecPos + @KeywordLen
            CONTINUE
        END
    END

    SET @SiteRewritten = 0
    DELETE FROM #ValueParams
    SET @LineNumber = 1 + LEN(SUBSTRING(@Definition, 1, @ExecPos - 1)) - LEN(REPLACE(SUBSTRING(@Definition, 1, @ExecPos - 1), CHAR(10), N''))

    IF @ExecKind = 'EXEC_VAR' AND @SqlVar IS NOT NULL
    BEGIN
        SET @AssignPos = 1
        WHILE @AssignPos <= @DefLen
        BEGIN
            SET @EqPos = CHARINDEX(UPPER(@SqlVar), @CleanUpper, @AssignPos)
            IF @EqPos = 0 BREAK
            SET @PrevChar = CASE WHEN @EqPos > 1 THEN SUBSTRING(@CleanUpper, @EqPos - 1, 1) ELSE N' ' END
            SET @AfterChar = SUBSTRING(@CleanUpper + N' ', @EqPos + LEN(@SqlVar), 1)
            IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_@#(]'
            BEGIN
                SET @CursorPos = @EqPos + LEN(@SqlVar)
                WHILE @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CursorPos += 1
                IF @CursorPos <= @DefLen AND SUBSTRING(@CleanUpper, @CursorPos, 1) = N'=' AND SUBSTRING(@CleanUpper, @CursorPos, 2) <> N'=='
                BEGIN
                    SET @RhsStart = @CursorPos + 1
                    WHILE @RhsStart <= @DefLen AND SUBSTRING(@Clean, @RhsStart, 1) IN (N' ', CHAR(10), CHAR(9)) SET @RhsStart += 1
                    SET @RhsEnd = @RhsStart
                    SET @Depth = 0
                    SET @inString = 0
                    WHILE @RhsEnd <= @DefLen
                    BEGIN
                        SET @ch = SUBSTRING(@Clean, @RhsEnd, 1)
                        SET @nxt = CASE WHEN @RhsEnd < @DefLen THEN SUBSTRING(@Clean, @RhsEnd + 1, 1) ELSE N'' END
                        IF @inString = 1
                        BEGIN
                            IF @ch = N''''
                            BEGIN
                                IF @nxt = N'''' SET @RhsEnd += 1 ELSE SET @inString = 0
                            END
                        END
                        ELSE
                        BEGIN
                            IF @ch = N'''' SET @inString = 1
                            ELSE IF @ch = N'(' SET @Depth += 1
                            ELSE IF @ch = N')' AND @Depth > 0 SET @Depth -= 1
                            ELSE IF @ch = N';' AND @Depth = 0 BREAK
                            ELSE IF @ch = CHAR(10) AND @Depth = 0
                            BEGIN
                                SET @StmtEnd = @RhsEnd + 1
                                WHILE @StmtEnd <= @DefLen AND SUBSTRING(@CleanUpper, @StmtEnd, 1) IN (N' ', CHAR(10), CHAR(9)) SET @StmtEnd += 1
                                IF @StmtEnd <= @DefLen AND (
                                    SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'SET[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'IF[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'END[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXEC[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXEC(%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXECUTE[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'EXECUTE(%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'SELECT[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'INSERT[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'UPDATE[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'DELETE[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'RETURN[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'WHILE[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'BEGIN[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'DECLARE[^A-Z0-9_]%'
                                    OR SUBSTRING(@CleanUpper + N'          ', @StmtEnd, 10) LIKE N'PRINT[^A-Z0-9_]%'
                                )
                                    BREAK
                            END
                        END
                        SET @RhsEnd += 1
                    END
                    SET @RhsEnd -= 1
                    WHILE @RhsEnd >= @RhsStart AND SUBSTRING(@Clean, @RhsEnd, 1) IN (N' ', CHAR(10), CHAR(9), N';') SET @RhsEnd -= 1
                    IF @RhsEnd >= @RhsStart AND NOT EXISTS (SELECT 1 FROM #AssignDone WHERE StartPos = @RhsStart)
                    BEGIN
                        INSERT INTO #AssignDone (StartPos) VALUES (@RhsStart)
                        SET @RhsText = SUBSTRING(@Clean, @RhsStart, @RhsEnd - @RhsStart + 1)
                        SET @rewrittenRhs = NULL
                        SET @Frag = N''
                        SET @OutExpr = N''
                        SET @SkipLeadQuote = 0
                        DELETE FROM #Pieces
                        SET @PieceNo = 0
                        SET @i = 1
                        SET @Depth = 0
                        SET @inString = 0
                        SET @PieceText = N''
                        WHILE @i <= LEN(@RhsText + N'#') - 1
                        BEGIN
                            SET @ch = SUBSTRING(@RhsText, @i, 1)
                            SET @nxt = CASE WHEN @i < LEN(@RhsText + N'#') - 1 THEN SUBSTRING(@RhsText, @i + 1, 1) ELSE N'' END
                            IF @inString = 1
                            BEGIN
                                SET @PieceText += @ch
                                IF @ch = N''''
                                BEGIN
                                    IF @nxt = N'''' BEGIN SET @PieceText += @nxt SET @i += 2 CONTINUE END
                                    SET @inString = 0
                                    SET @PieceNo += 1
                                    INSERT INTO #Pieces (PieceNo, PieceText, PieceKind) VALUES (@PieceNo, @PieceText, 'LITERAL')
                                    SET @PieceText = N''
                                END
                                SET @i += 1
                                CONTINUE
                            END
                            IF @ch IN (N' ', CHAR(10), CHAR(9)) BEGIN SET @i += 1 CONTINUE END
                            IF @ch = N'+' BEGIN SET @i += 1 CONTINUE END
                            IF (@ch = N'N' OR @ch = N'n') AND @nxt = N''''
                            BEGIN
                                SET @PieceText = N'N'''
                                SET @inString = 1
                                SET @i += 2
                                CONTINUE
                            END
                            IF @ch = N''''
                            BEGIN
                                SET @PieceText = N''''
                                SET @inString = 1
                                SET @i += 1
                                CONTINUE
                            END
                            SET @CursorPos = @i
                            SET @Depth = 0
                            WHILE @i <= LEN(@RhsText + N'#') - 1
                            BEGIN
                                SET @ch = SUBSTRING(@RhsText, @i, 1)
                                SET @nxt = CASE WHEN @i < LEN(@RhsText + N'#') - 1 THEN SUBSTRING(@RhsText, @i + 1, 1) ELSE N'' END
                                IF @ch = N''''
                                BEGIN
                                    SET @i += 1
                                    WHILE @i <= LEN(@RhsText + N'#') - 1
                                    BEGIN
                                        IF SUBSTRING(@RhsText, @i, 1) = N''''
                                        BEGIN
                                            IF @i < LEN(@RhsText + N'#') - 1 AND SUBSTRING(@RhsText, @i + 1, 1) = N'''' SET @i += 2
                                            ELSE BEGIN SET @i += 1 BREAK END
                                        END
                                        ELSE SET @i += 1
                                    END
                                    CONTINUE
                                END
                                IF @ch = N'(' SET @Depth += 1
                                IF @ch = N')' AND @Depth > 0 SET @Depth -= 1
                                IF @ch = N'+' AND @Depth = 0 BREAK
                                SET @i += 1
                            END
                            SET @PieceText = LTRIM(RTRIM(SUBSTRING(@RhsText, @CursorPos, @i - @CursorPos)))
                            IF @PieceText <> N''
                            BEGIN
                                SET @PieceNo += 1
                                INSERT INTO #Pieces (PieceNo, PieceText, PieceKind)
                                VALUES (@PieceNo, @PieceText, CASE WHEN LEFT(@PieceText, 1) = N'@' AND CHARINDEX(N'(', @PieceText) = 0 THEN 'PARAM' ELSE 'OTHER' END)
                            END
                            SET @PieceText = N''
                            CONTINUE
                        END

                        SET @Frag = N''
                        SET @OutExpr = N''
                        SET @SkipLeadQuote = 0
                        SET @PieceNo = 1
                        WHILE EXISTS (SELECT 1 FROM #Pieces WHERE PieceNo = @PieceNo)
                        BEGIN
                            SELECT @PieceText = PieceText, @PieceKind = PieceKind FROM #Pieces WHERE PieceNo = @PieceNo
                            IF @PieceKind = 'LITERAL'
                            BEGIN
                                SET @Decoded = @PieceText
                                IF LEFT(@Decoded, 1) IN (N'N', N'n') SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                                IF LEFT(@Decoded, 1) = N'''' SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                                IF RIGHT(@Decoded + N'#', 2) = N'''#' OR RIGHT(@Decoded, 1) = N'''' SET @Decoded = LEFT(@Decoded, LEN(@Decoded + N'#') - 2)
                                SET @Decoded = REPLACE(@Decoded, N'''''', N'''')
                                IF @SkipLeadQuote = 1 AND LEFT(@Decoded, 1) = N''''
                                BEGIN
                                    SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                                    SET @SkipLeadQuote = 0
                                END
                                SET @Frag += ISNULL(@Decoded, N'')
                            END
                            ELSE
                            BEGIN
                                SET @InnerParam = NULL
                                SET @IsValueParam = 0
                                SET @IsIdentContext = 0
                                IF @PieceKind = 'PARAM' AND EXISTS (SELECT 1 FROM #Params WHERE ParamName = @PieceText)
                                    SET @InnerParam = @PieceText
                                ELSE IF UPPER(@PieceText) LIKE N'QUOTENAME(%'
                                BEGIN
                                    SET @InnerParam = LTRIM(RTRIM(SUBSTRING(@PieceText, 11, CASE WHEN CHARINDEX(N')', @PieceText) > 11 THEN CHARINDEX(N')', @PieceText) - 11 ELSE 0 END)))
                                    IF LEFT(@InnerParam, 1) <> N'@' SET @InnerParam = NULL
                                END
                                ELSE IF UPPER(@PieceText) LIKE N'CAST(%' OR UPPER(@PieceText) LIKE N'CONVERT(%' OR UPPER(@PieceText) LIKE N'REPLACE(%'
                                BEGIN
                                    SELECT TOP (1) @InnerParam = ParamName FROM #Params WHERE CHARINDEX(UPPER(ParamName), UPPER(@PieceText)) > 0 ORDER BY LEN(ParamName) DESC
                                END
                                SET @ContextUpper = UPPER(RTRIM(@Frag))
                                IF @ContextUpper LIKE N'%FROM' OR @ContextUpper LIKE N'%JOIN' OR @ContextUpper LIKE N'%INTO' OR @ContextUpper LIKE N'%UPDATE' OR @ContextUpper LIKE N'%TABLE' OR @ContextUpper LIKE N'%EXEC' OR @ContextUpper LIKE N'%EXECUTE' OR @ContextUpper LIKE N'%DATABASE' OR @ContextUpper LIKE N'%SCHEMA' OR @ContextUpper LIKE N'%PROC' OR @ContextUpper LIKE N'%PROCEDURE' OR @ContextUpper LIKE N'%VIEW' OR @ContextUpper LIKE N'%INDEX' OR @ContextUpper LIKE N'%.' OR @ContextUpper LIKE N'%USE'
                                    SET @IsIdentContext = 1
                                IF @InnerParam IS NOT NULL AND EXISTS (SELECT 1 FROM #Params WHERE ParamName = @InnerParam)
                                BEGIN
                                    SELECT @IsStringParam = IsStringType FROM #Params WHERE ParamName = @InnerParam
                                    IF @IsIdentContext = 1 OR (UPPER(@PieceText) LIKE N'QUOTENAME(%')
                                    BEGIN
                                        IF @Frag <> N''
                                        BEGIN
                                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
                                            SET @Frag = N''
                                        END
                                        IF UPPER(@PieceText) LIKE N'QUOTENAME(%'
                                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + @PieceText
                                        ELSE
                                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'QUOTENAME(' + @InnerParam + N')'
                                        IF CHARINDEX(@InnerParam, ISNULL(@IdentParams, N'')) = 0
                                            SET @IdentParams = CASE WHEN @IdentParams = N'' THEN @InnerParam ELSE @IdentParams + N', ' + @InnerParam END
                                    END
                                    ELSE
                                    BEGIN
                                        IF RIGHT(@Frag, 1) = N'''' SET @Frag = LEFT(@Frag, LEN(@Frag + N'#') - 2)
                                        SET @Frag += @InnerParam
                                        SET @SkipLeadQuote = 1
                                        IF NOT EXISTS (SELECT 1 FROM #ValueParams WHERE ParamName = @InnerParam)
                                            INSERT INTO #ValueParams (ParamName) VALUES (@InnerParam)
                                        IF CHARINDEX(@InnerParam, ISNULL(@UsedParams, N'')) = 0
                                            SET @UsedParams = CASE WHEN @UsedParams = N'' THEN @InnerParam ELSE @UsedParams + N', ' + @InnerParam END
                                    END
                                END
                                ELSE
                                BEGIN
                                    IF @Frag <> N''
                                    BEGIN
                                        SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
                                        SET @Frag = N''
                                    END
                                    SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + @PieceText
                                    IF CHARINDEX(N'+', @RhsText) > 0 OR CHARINDEX(N'@', @PieceText) > 0
                                        SET @ManualNotes += CASE WHEN @ManualNotes = N'' THEN N'' ELSE N' ' END + N'Line ' + CONVERT(varchar(10), @LineNumber) + N': concatenation piece [' + LEFT(@PieceText, 80) + N'] needs manual review.'
                                END
                            END
                            SET @PieceNo += 1
                        END
                        IF @Frag <> N''
                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
                        IF @OutExpr IS NULL OR @OutExpr = N''
                            SET @OutExpr = @RhsText
                        IF @OutExpr <> @RhsText
                        BEGIN
                            INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@RhsStart, @RhsEnd, @OutExpr)
                            SET @SiteRewritten = 1
                            SET @AnyChange = 1
                        END
                    END
                END
            END
            SET @AssignPos = @EqPos + LEN(@SqlVar)
        END

        SET @ParamDefs = N''
        SET @ParamAssign = N''
        DECLARE ValCursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT p.ParamName, p.TypeDecl FROM #ValueParams AS v INNER JOIN #Params AS p ON p.ParamName = v.ParamName ORDER BY p.ParamName
        OPEN ValCursor
        FETCH NEXT FROM ValCursor INTO @ParamName, @ParamType
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @ParamDefs += CASE WHEN @ParamDefs = N'' THEN N'' ELSE N', ' END + @ParamName + N' ' + @ParamType
            SET @ParamAssign += CASE WHEN @ParamAssign = N'' THEN N'' ELSE N', ' END + @ParamName + N' = ' + @ParamName
            FETCH NEXT FROM ValCursor INTO @ParamName, @ParamType
        END
        CLOSE ValCursor
        DEALLOCATE ValCursor

        IF @ParamDefs <> N''
            SET @SpExecSql = N'EXEC sys.sp_executesql ' + @SqlVar + N', N''' + REPLACE(@ParamDefs, N'''', N'''''') + N''', ' + @ParamAssign
        ELSE
            SET @SpExecSql = N'EXEC sys.sp_executesql ' + @SqlVar

        IF @ExecKind = 'EXEC_VAR'
        BEGIN
            INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@ExecPos, @ArgEnd, @SpExecSql)
            SET @AnyChange = 1
            SET @SiteRewritten = 1
            SET @ChangesMade += CASE WHEN @ChangesMade = N'' THEN N'' ELSE N' ' END + N'Line ' + CONVERT(varchar(10), @LineNumber) + N': converted EXEC/EXECUTE of ' + @SqlVar + N' to sys.sp_executesql' + CASE WHEN @UsedParams = N'' THEN N'.' ELSE N' with named parameters ' + @UsedParams + N'.' END
        END
    END
    ELSE IF @ExecKind = 'EXEC_CONCAT'
    BEGIN
        SET @FixVarSeq += 1
        SET @FixVar = N'@FixInjectionSql' + CASE WHEN @FixVarSeq = 1 THEN N'' ELSE CONVERT(varchar(10), @FixVarSeq) END
        SET @NeedDeclare = 1
        SET @DeclareBlock += N'    DECLARE ' + @FixVar + N' nvarchar(max)' + CHAR(10)
        SET @RhsText = @ArgText
        SET @Frag = N''
        SET @OutExpr = N''
        SET @SkipLeadQuote = 0
        DELETE FROM #Pieces
        SET @PieceNo = 0
        SET @i = 1
        SET @inString = 0
        SET @PieceText = N''
        WHILE @i <= LEN(@RhsText + N'#') - 1
        BEGIN
            SET @ch = SUBSTRING(@RhsText, @i, 1)
            SET @nxt = CASE WHEN @i < LEN(@RhsText + N'#') - 1 THEN SUBSTRING(@RhsText, @i + 1, 1) ELSE N'' END
            IF @inString = 1
            BEGIN
                SET @PieceText += @ch
                IF @ch = N''''
                BEGIN
                    IF @nxt = N'''' BEGIN SET @PieceText += @nxt SET @i += 2 CONTINUE END
                    SET @inString = 0
                    SET @PieceNo += 1
                    INSERT INTO #Pieces (PieceNo, PieceText, PieceKind) VALUES (@PieceNo, @PieceText, 'LITERAL')
                    SET @PieceText = N''
                END
                SET @i += 1
                CONTINUE
            END
            IF @ch IN (N' ', CHAR(10), CHAR(9)) BEGIN SET @i += 1 CONTINUE END
            IF @ch = N'+' BEGIN SET @i += 1 CONTINUE END
            IF (@ch = N'N' OR @ch = N'n') AND @nxt = N''''
            BEGIN
                SET @PieceText = N'N'''
                SET @inString = 1
                SET @i += 2
                CONTINUE
            END
            IF @ch = N''''
            BEGIN
                SET @PieceText = N''''
                SET @inString = 1
                SET @i += 1
                CONTINUE
            END
            SET @CursorPos = @i
            SET @Depth = 0
            WHILE @i <= LEN(@RhsText + N'#') - 1
            BEGIN
                SET @ch = SUBSTRING(@RhsText, @i, 1)
                IF @ch = N''''
                BEGIN
                    SET @i += 1
                    WHILE @i <= LEN(@RhsText + N'#') - 1
                    BEGIN
                        IF SUBSTRING(@RhsText, @i, 1) = N''''
                        BEGIN
                            IF @i < LEN(@RhsText + N'#') - 1 AND SUBSTRING(@RhsText, @i + 1, 1) = N'''' SET @i += 2
                            ELSE BEGIN SET @i += 1 BREAK END
                        END
                        ELSE SET @i += 1
                    END
                    CONTINUE
                END
                IF @ch = N'(' SET @Depth += 1
                IF @ch = N')' AND @Depth > 0 SET @Depth -= 1
                IF @ch = N'+' AND @Depth = 0 BREAK
                SET @i += 1
            END
            SET @PieceText = LTRIM(RTRIM(SUBSTRING(@RhsText, @CursorPos, @i - @CursorPos)))
            IF @PieceText <> N''
            BEGIN
                SET @PieceNo += 1
                INSERT INTO #Pieces (PieceNo, PieceText, PieceKind)
                VALUES (@PieceNo, @PieceText, CASE WHEN LEFT(@PieceText, 1) = N'@' AND CHARINDEX(N'(', @PieceText) = 0 THEN 'PARAM' ELSE 'OTHER' END)
            END
            SET @PieceText = N''
        END

        SET @PieceNo = 1
        WHILE EXISTS (SELECT 1 FROM #Pieces WHERE PieceNo = @PieceNo)
        BEGIN
            SELECT @PieceText = PieceText, @PieceKind = PieceKind FROM #Pieces WHERE PieceNo = @PieceNo
            IF @PieceKind = 'LITERAL'
            BEGIN
                SET @Decoded = @PieceText
                IF LEFT(@Decoded, 1) IN (N'N', N'n') SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                IF LEFT(@Decoded, 1) = N'''' SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                IF RIGHT(@Decoded, 1) = N'''' SET @Decoded = LEFT(@Decoded, LEN(@Decoded + N'#') - 2)
                SET @Decoded = REPLACE(@Decoded, N'''''', N'''')
                IF @SkipLeadQuote = 1 AND LEFT(@Decoded, 1) = N''''
                BEGIN
                    SET @Decoded = SUBSTRING(@Decoded, 2, LEN(@Decoded + N'#') - 1)
                    SET @SkipLeadQuote = 0
                END
                SET @Frag += ISNULL(@Decoded, N'')
            END
            ELSE
            BEGIN
                SET @InnerParam = NULL
                SET @IsIdentContext = 0
                IF @PieceKind = 'PARAM' AND EXISTS (SELECT 1 FROM #Params WHERE ParamName = @PieceText)
                    SET @InnerParam = @PieceText
                ELSE IF UPPER(@PieceText) LIKE N'QUOTENAME(%'
                BEGIN
                    SET @InnerParam = LTRIM(RTRIM(SUBSTRING(@PieceText, 11, CASE WHEN CHARINDEX(N')', @PieceText) > 11 THEN CHARINDEX(N')', @PieceText) - 11 ELSE 0 END)))
                    IF LEFT(@InnerParam, 1) <> N'@' SET @InnerParam = NULL
                END
                ELSE IF UPPER(@PieceText) LIKE N'CAST(%' OR UPPER(@PieceText) LIKE N'CONVERT(%' OR UPPER(@PieceText) LIKE N'REPLACE(%'
                    SELECT TOP (1) @InnerParam = ParamName FROM #Params WHERE CHARINDEX(UPPER(ParamName), UPPER(@PieceText)) > 0 ORDER BY LEN(ParamName) DESC
                SET @ContextUpper = UPPER(RTRIM(@Frag))
                IF @ContextUpper LIKE N'%FROM' OR @ContextUpper LIKE N'%JOIN' OR @ContextUpper LIKE N'%INTO' OR @ContextUpper LIKE N'%UPDATE' OR @ContextUpper LIKE N'%TABLE' OR @ContextUpper LIKE N'%EXEC' OR @ContextUpper LIKE N'%EXECUTE' OR @ContextUpper LIKE N'%.'
                    SET @IsIdentContext = 1
                IF @InnerParam IS NOT NULL AND EXISTS (SELECT 1 FROM #Params WHERE ParamName = @InnerParam)
                BEGIN
                    IF @IsIdentContext = 1 OR UPPER(@PieceText) LIKE N'QUOTENAME(%'
                    BEGIN
                        IF @Frag <> N''
                        BEGIN
                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
                            SET @Frag = N''
                        END
                        IF UPPER(@PieceText) LIKE N'QUOTENAME(%'
                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + @PieceText
                        ELSE
                            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'QUOTENAME(' + @InnerParam + N')'
                        IF CHARINDEX(@InnerParam, ISNULL(@IdentParams, N'')) = 0
                            SET @IdentParams = CASE WHEN @IdentParams = N'' THEN @InnerParam ELSE @IdentParams + N', ' + @InnerParam END
                    END
                    ELSE
                    BEGIN
                        IF RIGHT(@Frag, 1) = N'''' SET @Frag = LEFT(@Frag, LEN(@Frag + N'#') - 2)
                        SET @Frag += @InnerParam
                        SET @SkipLeadQuote = 1
                        IF NOT EXISTS (SELECT 1 FROM #ValueParams WHERE ParamName = @InnerParam)
                            INSERT INTO #ValueParams (ParamName) VALUES (@InnerParam)
                        IF CHARINDEX(@InnerParam, ISNULL(@UsedParams, N'')) = 0
                            SET @UsedParams = CASE WHEN @UsedParams = N'' THEN @InnerParam ELSE @UsedParams + N', ' + @InnerParam END
                    END
                END
                ELSE
                BEGIN
                    IF @Frag <> N''
                    BEGIN
                        SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
                        SET @Frag = N''
                    END
                    SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + @PieceText
                    SET @ManualNotes += CASE WHEN @ManualNotes = N'' THEN N'' ELSE N' ' END + N'Line ' + CONVERT(varchar(10), @LineNumber) + N': concatenation piece [' + LEFT(@PieceText, 80) + N'] needs manual review.'
                END
            END
            SET @PieceNo += 1
        END
        IF @Frag <> N''
            SET @OutExpr += CASE WHEN @OutExpr = N'' THEN N'' ELSE N' + ' END + N'N''' + REPLACE(@Frag, N'''', N'''''') + N''''
        IF @OutExpr IS NULL OR @OutExpr = N'' SET @OutExpr = @RhsText

        SET @ParamDefs = N''
        SET @ParamAssign = N''
        DECLARE ValCursor2 CURSOR LOCAL FAST_FORWARD FOR
        SELECT p.ParamName, p.TypeDecl FROM #ValueParams AS v INNER JOIN #Params AS p ON p.ParamName = v.ParamName ORDER BY p.ParamName
        OPEN ValCursor2
        FETCH NEXT FROM ValCursor2 INTO @ParamName, @ParamType
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @ParamDefs += CASE WHEN @ParamDefs = N'' THEN N'' ELSE N', ' END + @ParamName + N' ' + @ParamType
            SET @ParamAssign += CASE WHEN @ParamAssign = N'' THEN N'' ELSE N', ' END + @ParamName + N' = ' + @ParamName
            FETCH NEXT FROM ValCursor2 INTO @ParamName, @ParamType
        END
        CLOSE ValCursor2
        DEALLOCATE ValCursor2

        IF @ParamDefs <> N''
            SET @SpExecSql = N'SET ' + @FixVar + N' = ' + @OutExpr + CHAR(10) + N'    EXEC sys.sp_executesql ' + @FixVar + N', N''' + REPLACE(@ParamDefs, N'''', N'''''') + N''', ' + @ParamAssign
        ELSE
            SET @SpExecSql = N'SET ' + @FixVar + N' = ' + @OutExpr + CHAR(10) + N'    EXEC sys.sp_executesql ' + @FixVar
        INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@ExecPos, @ArgEnd, @SpExecSql)
        SET @AnyChange = 1
        SET @ChangesMade += CASE WHEN @ChangesMade = N'' THEN N'' ELSE N' ' END + N'Line ' + CONVERT(varchar(10), @LineNumber) + N': converted EXEC(...) concatenation to ' + @FixVar + N' and sys.sp_executesql' + CASE WHEN @UsedParams = N'' THEN N'.' ELSE N' with named parameters ' + @UsedParams + N'.' END
    END

    IF @SiteRewritten = 0 AND @ExecKind = 'EXEC_VAR'
        SET @ManualNotes += CASE WHEN @ManualNotes = N'' THEN N'' ELSE N' ' END + N'Line ' + CONVERT(varchar(10), @LineNumber) + N': EXEC/EXECUTE of ' + ISNULL(@SqlVar, N'@sql') + N' could not be fully rewritten automatically.'

    SET @SearchFrom = @ExecPos + @KeywordLen
END

IF @IdentParams <> N''
    SET @ChangesMade += CASE WHEN @ChangesMade = N'' THEN N'' ELSE N' ' END + N'Wrapped identifier parameter(s) with QUOTENAME: ' + @IdentParams + N'.'

IF @AnyChange = 0 AND @ManualNotes = N''
    SET @ManualNotes = N'No EXEC/EXECUTE concatenation sites were rewritten. The procedure may already use parameterized sp_executesql, or the dynamic SQL pattern needs a manual rewrite.'

SET @HeaderComments =
    CHAR(10) + N'---------------------------------------------------------------------------------------------------' + CHAR(10)
    + N'-- FixInjectionPoints rewrite' + CHAR(10)
    + N'-- Date: ' + CONVERT(char(10), GETDATE(), 23) + CHAR(10)
    + N'-- This procedure was rewritten by dbo.FixInjectionPoints.' + CHAR(10)
    + N'-- EXEC/EXECUTE dynamic SQL was converted to sys.sp_executesql with named parameters where' + CHAR(10)
    + N'-- value parameterization was valid. Identifier concatenations were wrapped with QUOTENAME.' + CHAR(10)
    + N'-- Changes: ' + CASE WHEN @ChangesMade = N'' THEN N'none' ELSE @ChangesMade END + CHAR(10)
    + N'-- Manual review: ' + CASE WHEN @ManualNotes = N'' THEN N'none' ELSE @ManualNotes END + CHAR(10)
    + N'---------------------------------------------------------------------------------------------------' + CHAR(10)

SET @CreatePos = CHARINDEX(N'CREATE', @CleanUpper)
IF @CreatePos > 0
BEGIN
    SET @CreateEnd = @CreatePos + 5
    WHILE @CreateEnd <= @DefLen AND SUBSTRING(@CleanUpper, @CreateEnd + 1, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CreateEnd += 1
    IF SUBSTRING(@CleanUpper, @CreateEnd + 1, 2) = N'OR'
    BEGIN
        SET @CreateEnd += 2
        WHILE @CreateEnd <= @DefLen AND SUBSTRING(@CleanUpper, @CreateEnd + 1, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CreateEnd += 1
        IF SUBSTRING(@CleanUpper, @CreateEnd + 1, 5) = N'ALTER' SET @CreateEnd += 5
    END
    WHILE @CreateEnd <= @DefLen AND SUBSTRING(@CleanUpper, @CreateEnd + 1, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CreateEnd += 1
    IF SUBSTRING(@CleanUpper, @CreateEnd + 1, 9) = N'PROCEDURE' SET @CreateEnd += 9
    ELSE IF SUBSTRING(@CleanUpper, @CreateEnd + 1, 4) = N'PROC' SET @CreateEnd += 4
    INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@CreatePos, @CreateEnd, N'CREATE OR ALTER PROCEDURE')
END

SET @BodyAsPos = 0
SET @i = CASE WHEN @CreateEnd > 0 THEN @CreateEnd + 1 ELSE 1 END
SET @Depth = 0
SET @inString = 0
WHILE @i <= @DefLen
BEGIN
    SET @ch = SUBSTRING(@CleanUpper, @i, 1)
    SET @nxt = CASE WHEN @i < @DefLen THEN SUBSTRING(@CleanUpper, @i + 1, 1) ELSE N'' END
    IF @inString = 1
    BEGIN
        IF @ch = N''''
        BEGIN
            IF @nxt = N'''' SET @i += 1 ELSE SET @inString = 0
        END
        SET @i += 1
        CONTINUE
    END
    IF @ch = N'''' BEGIN SET @inString = 1 SET @i += 1 CONTINUE END
    IF @ch = N'(' SET @Depth += 1
    IF @ch = N')' AND @Depth > 0 SET @Depth -= 1
    IF @Depth = 0 AND @ch = N'A' AND @nxt = N'S'
    BEGIN
        SET @PrevChar = CASE WHEN @i > 1 THEN SUBSTRING(@CleanUpper, @i - 1, 1) ELSE N' ' END
        SET @AfterChar = SUBSTRING(@CleanUpper + N' ', @i + 2, 1)
        IF @PrevChar NOT LIKE N'[A-Z0-9_@#]' AND @AfterChar NOT LIKE N'[A-Z0-9_]'
        BEGIN
            SET @CursorPos = @i - 1
            WHILE @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @CursorPos -= 1
            SET @PrevWord = N''
            WHILE @CursorPos >= 1 AND SUBSTRING(@CleanUpper, @CursorPos, 1) LIKE N'[A-Z]'
            BEGIN
                SET @PrevWord = SUBSTRING(@CleanUpper, @CursorPos, 1) + @PrevWord
                SET @CursorPos -= 1
            END
            IF @PrevWord <> N'EXECUTE'
            BEGIN
                SET @BodyAsPos = @i
                BREAK
            END
        END
    END
    SET @i += 1
END

IF @BodyAsPos > 0
BEGIN
    SET @InsertPos = @BodyAsPos + 2
    SET @BeginPos = @InsertPos
    WHILE @BeginPos <= @DefLen AND SUBSTRING(@CleanUpper, @BeginPos, 1) IN (N' ', CHAR(10), CHAR(9)) SET @BeginPos += 1
    IF SUBSTRING(@CleanUpper, @BeginPos, 5) = N'BEGIN'
        SET @InsertPos = @BeginPos + 4
    IF @NeedDeclare = 1
        INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@InsertPos + 1, @InsertPos, @HeaderComments + @DeclareBlock)
    ELSE
        INSERT INTO #Edits (StartPos, EndPos, NewText) VALUES (@InsertPos + 1, @InsertPos, @HeaderComments)
END

DECLARE EditCursor CURSOR LOCAL FAST_FORWARD FOR
SELECT StartPos, EndPos, NewText FROM #Edits ORDER BY StartPos DESC, EditId DESC
OPEN EditCursor
FETCH NEXT FROM EditCursor INTO @EditStart, @EditEnd, @RhsText
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @EditEnd < @EditStart
        SET @NewDef = STUFF(@NewDef, @EditStart, 0, @RhsText)
    ELSE
        SET @NewDef = STUFF(@NewDef, @EditStart, @EditEnd - @EditStart + 1, @RhsText)
    FETCH NEXT FROM EditCursor INTO @EditStart, @EditEnd, @RhsText
END
CLOSE EditCursor
DEALLOCATE EditCursor

IF @Execute = 1 AND @AnyChange = 1
BEGIN
    BEGIN TRY
        SET @OrigDb = DB_NAME()
        SET @Sql = N'USE ' + QUOTENAME(@Database) + N'; EXEC(@Definition);'
        EXEC sys.sp_executesql @Sql, N'@Definition nvarchar(max)', @Definition = @NewDef
        SET @AppliedFlag = 1
    END TRY
    BEGIN CATCH
        SET @AppliedFlag = 0
        SET @ApplyError = ERROR_MESSAGE()
        SET @ManualNotes += CASE WHEN @ManualNotes = N'' THEN N'' ELSE N' ' END + N'Apply failed: ' + @ApplyError
        IF @OrigDb IS NOT NULL AND DB_NAME() <> @OrigDb
        BEGIN
            SET @UseSql = N'USE ' + QUOTENAME(@OrigDb)
            EXEC(@UseSql)
        END
    END CATCH
END
ELSE IF @Execute = 1 AND @AnyChange = 0
    SET @ManualNotes += CASE WHEN @ManualNotes = N'' THEN N'' ELSE N' ' END + N'@Execute = 1 was requested, but no safe rewrite was produced, so the procedure was not altered.'

IF @ChangesMade = N''
    SET @ChangesMade = N'No automatic changes.'

SELECT
    DatabaseName = @Database,
    ProcedureName = @WorkSchema + N'.' + @WorkProc,
    ChangesMade = @ChangesMade,
    ManualReviewNotes = NULLIF(@ManualNotes, N''),
    AppliedFlag = @AppliedFlag

SELECT RewrittenDefinition = CONVERT(nvarchar(max), @NewDef)
GO

PRINT 'Procedure created successfully.'
GO
