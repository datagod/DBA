/***************************************************************************************************
Procedure:     dbo.LogBlockingSessions

Purpose:
    Captures active blocking events and records both the blocked and blocking
    sessions along with their currently executing SQL statements.

Usage:
    -- Run indefinitely every 15 seconds
    EXEC dbo.usp_LogBlockingSessions;

    -- Run every 30 seconds
    EXEC dbo.usp_LogBlockingSessions @DelaySeconds = 30;

    -- Run 240 samples (1 hour @ 15-second intervals)
    EXEC dbo.usp_LogBlockingSessions @MaxIterations = 240;

Parameters:
    @DelaySeconds
        Number of seconds between samples.
        Default = 15

    @MaxIterations
        Number of samples to collect.
        NULL = Run continuously until cancelled.
        Default = NULL

Requirements:
    - VIEW SERVER STATE permission

Notes:
    - Creates dbo.BlockingLog automatically if it does not exist.
    - Uses RAISERROR(...,0,1) WITH NOWAIT to provide live status messages.
    - RAISERROR at severity 0 does NOT write to the SQL Server Error Log.
    - Captures both the full SQL batch and the currently executing statement
      for blocked and blocking sessions.

Author:
    William McEvoy

Modification History:
    Date         Author             Description
    ----------   -----------------  --------------------------------------------
    2026-12-01   William McEvoy     Initial Version

***************************************************************************************************/
CREATE OR ALTER PROCEDURE dbo.LogBlockingSessions
(
      @DelaySeconds  int = 15
    , @MaxIterations int = NULL
)
AS
BEGIN
    SET NOCOUNT ON;

    declare @rowcount int = 0

    -----------------------------------------------------------------------------------------------
    -- Create logging table if necessary
    -----------------------------------------------------------------------------------------------
    IF OBJECT_ID('dbo.BlockingLog','U') IS NULL
    BEGIN
        print 'Creating table BlockingLog'
        CREATE TABLE dbo.BlockingLog
        (
            BlockingLogID          bigint IDENTITY(1,1) NOT NULL
                CONSTRAINT PK_BlockingLog PRIMARY KEY,

            CaptureTime            datetime2(0) NOT NULL
                CONSTRAINT DF_BlockingLog_CaptureTime
                DEFAULT (SYSDATETIME()),

            session_id             smallint NULL,
            blocking_session_id    smallint NULL,

            wait_type              nvarchar(120) NULL,
            wait_time_ms           bigint NULL,
            wait_resource          nvarchar(256) NULL,

            login_name             nvarchar(128) NULL,
            host_name              nvarchar(128) NULL,
            program_name           nvarchar(256) NULL,
            database_name          sysname NULL,

            command                nvarchar(32) NULL,
            status                 nvarchar(30) NULL,
            cpu_time               int NULL,
            total_elapsed_time_ms  int NULL,

            blocked_statement      nvarchar(max) NULL,
            blocking_statement     nvarchar(max) NULL,

            blocked_sql_text       nvarchar(max) NULL,
            blocking_sql_text      nvarchar(max) NULL
        );

        CREATE INDEX IX_BlockingLog_CaptureTime
            ON dbo.BlockingLog (CaptureTime);

        CREATE INDEX IX_BlockingLog_BlockingSession
            ON dbo.BlockingLog (blocking_session_id, CaptureTime);

        CREATE INDEX IX_BlockingLog_Session
            ON dbo.BlockingLog (session_id, CaptureTime);
    END;

    -----------------------------------------------------------------------------------------------
    -- Variables
    -----------------------------------------------------------------------------------------------
    DECLARE @Iteration int = 0;
    DECLARE @Delay char(8);
    DECLARE @Message varchar(200);

    SET @Delay =
        RIGHT('00' + CONVERT(varchar(2), @DelaySeconds / 3600), 2) + ':' +
        RIGHT('00' + CONVERT(varchar(2), (@DelaySeconds % 3600) / 60), 2) + ':' +
        RIGHT('00' + CONVERT(varchar(2), @DelaySeconds % 60), 2);

    -----------------------------------------------------------------------------------------------
    -- Collection Loop
    -----------------------------------------------------------------------------------------------
    WHILE (@MaxIterations IS NULL OR @Iteration < @MaxIterations)
    BEGIN

        INSERT dbo.BlockingLog
        (
            session_id,
            blocking_session_id,
            wait_type,
            wait_time_ms,
            wait_resource,
            login_name,
            host_name,
            program_name,
            database_name,
            command,
            status,
            cpu_time,
            total_elapsed_time_ms,
            blocked_statement,
            blocking_statement,
            blocked_sql_text,
            blocking_sql_text
        )
        SELECT
            r.session_id,
            r.blocking_session_id,

            r.wait_type,
            r.wait_time,
            r.wait_resource,

            s.login_name,
            s.host_name,
            s.program_name,
            DB_NAME(r.database_id),

            r.command,
            r.status,
            r.cpu_time,
            r.total_elapsed_time,

            SUBSTRING(
                blocked_sql.text,
                (r.statement_start_offset / 2) + 1,
                (
                    (
                        CASE r.statement_end_offset
                            WHEN -1 THEN DATALENGTH(blocked_sql.text)
                            ELSE r.statement_end_offset
                        END
                        - r.statement_start_offset
                    ) / 2
                ) + 1
            ),

            SUBSTRING(
                blocking_sql.text,
                (br.statement_start_offset / 2) + 1,
                (
                    (
                        CASE br.statement_end_offset
                            WHEN -1 THEN DATALENGTH(blocking_sql.text)
                            ELSE br.statement_end_offset
                        END
                        - br.statement_start_offset
                    ) / 2
                ) + 1
            ),

            blocked_sql.text,
            blocking_sql.text

        FROM sys.dm_exec_requests r

        INNER JOIN sys.dm_exec_sessions s
            ON r.session_id = s.session_id

        OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) blocked_sql

        LEFT JOIN sys.dm_exec_requests br
            ON r.blocking_session_id = br.session_id

        OUTER APPLY sys.dm_exec_sql_text(br.sql_handle) blocking_sql

        WHERE r.blocking_session_id <> 0;

        select @rowcount = @@ROWCOUNT
        IF @rowcount > 0
          print '--Block detected--'

        SET @Iteration += 1;

        SET @Message =
            CONCAT(
                'Blocking sample ',
                @Iteration,
                ' captured at ',
                CONVERT(varchar(19), GETDATE(), 120)
            );

        RAISERROR('%s', 0, 1, @Message) WITH NOWAIT;

        IF @MaxIterations IS NULL
           OR @Iteration < @MaxIterations
        BEGIN
            WAITFOR DELAY @Delay;
        END;
    END;
END;
GO

LogBlockingSessions