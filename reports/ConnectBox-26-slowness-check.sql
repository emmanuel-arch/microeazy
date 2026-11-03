-- ─────────────────────────────────────────────────────────────────────────────
-- WHY IS .26 (servicesuiteai, SQLEXPRESS01) SLOW? — read-only, 28 Oct 2026.
--
-- Run in SSMS on 45.150.188.26 as SERVICESUITEAI\Administrator (CallBox's own
-- login cannot read these views). Run it WHILE CallBox is slow, then copy every
-- result grid into a reply. It changes nothing: SELECTs on system views only.
--
-- Measured from outside at 12:05–12:10 EAT: the network to .26 is steady
-- (TCP connect 20–74 ms), but `SELECT 1` — no work at all — took 300 ms to
-- 2.3 s on about one call in five. That stall is inside this server.
-- ─────────────────────────────────────────────────────────────────────────────
SET NOCOUNT ON;

-- 1. The edition and the memory settings.
SELECT SERVERPROPERTY('Edition') AS edition, SERVERPROPERTY('ProductVersion') AS version,
       (SELECT value_in_use FROM sys.configurations WHERE name = 'max server memory (MB)') AS max_server_memory_mb,
       (SELECT value_in_use FROM sys.configurations WHERE name = 'min server memory (MB)') AS min_server_memory_mb,
       (SELECT value_in_use FROM sys.configurations WHERE name = 'max degree of parallelism') AS maxdop;

-- 2. Machine memory, and how much SQL holds. Low "available" or a small SQL target = squeezed (19 Oct: target 472 MB).
SELECT m.total_physical_memory_kb / 1024 AS machine_mb, m.available_physical_memory_kb / 1024 AS available_mb, m.system_memory_state_desc,
       i.committed_kb / 1024 AS sql_committed_mb, i.committed_target_kb / 1024 AS sql_target_mb, i.cpu_count
  FROM sys.dm_os_sys_memory m CROSS JOIN sys.dm_os_sys_info i;

SELECT RTRIM(counter_name) AS counter, cntr_value
  FROM sys.dm_os_performance_counters
 WHERE (counter_name = 'Page life expectancy' AND object_name LIKE '%Buffer Manager%')
    OR counter_name IN ('Memory Grants Pending', 'Memory Grants Outstanding', 'User Connections', 'Batch Requests/sec');

-- 3. CPU, minute by minute, last ~2 hours: SQL Server's share vs every OTHER process on the machine.
--    High other_cpu_pct = something else on .26 is starving SQL. High sql_cpu_pct = a query is.
WITH rb AS (
  SELECT CONVERT(xml, record) AS r, [timestamp]
    FROM sys.dm_os_ring_buffers
   WHERE ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR' AND record LIKE N'%<SystemHealth>%')
SELECT TOP 120
       DATEADD(ms, -1 * ((SELECT ms_ticks FROM sys.dm_os_sys_info) - rb.[timestamp]), GETDATE()) AS at,
       rb.r.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int') AS sql_cpu_pct,
       100 - rb.r.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int')
           - rb.r.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int') AS other_cpu_pct
  FROM rb ORDER BY rb.[timestamp] DESC;

-- 4. What SQL Server has been waiting on since it started. The top rows name the bottleneck:
--    SOS_SCHEDULER_YIELD / THREADPOOL = CPU; RESOURCE_SEMAPHORE / PAGEIOLATCH_* = memory or disk;
--    LCK_M_* = queries blocking each other; WRITELOG = the log disk; ASYNC_NETWORK_IO = a slow client.
SELECT TOP 15 wait_type, CAST(wait_time_ms / 1000.0 AS decimal(12,1)) AS wait_s, waiting_tasks_count,
       CAST(signal_wait_time_ms / 1000.0 AS decimal(12,1)) AS cpu_queue_s
  FROM sys.dm_os_wait_stats
 WHERE wait_type NOT IN (
   'SLEEP_TASK','LAZYWRITER_SLEEP','SQLTRACE_BUFFER_FLUSH','SQLTRACE_INCREMENTAL_FLUSH_SLEEP','REQUEST_FOR_DEADLOCK_SEARCH','CHECKPOINT_QUEUE',
   'DIRTY_PAGE_POLL','LOGMGR_QUEUE','XE_TIMER_EVENT','XE_DISPATCHER_WAIT','XE_DISPATCHER_JOIN','BROKER_TO_FLUSH','BROKER_TASK_STOP','BROKER_EVENTHANDLER',
   'BROKER_RECEIVE_WAITFOR','BROKER_TRANSMITTER','FT_IFTS_SCHEDULER_IDLE_WAIT','FT_IFTSHC_MUTEX','SP_SERVER_DIAGNOSTICS_SLEEP','WAITFOR','ONDEMAND_TASK_QUEUE',
   'HADR_FILESTREAM_IOMGR_IOCOMPLETION','SOS_WORK_DISPATCHER','QDS_PERSIST_TASK_MAIN_LOOP_SLEEP','QDS_ASYNC_QUEUE','QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP',
   'CLR_AUTO_EVENT','CLR_MANUAL_EVENT','DISPATCHER_QUEUE_SEMAPHORE','PREEMPTIVE_XE_DISPATCHER','PWAIT_EXTENSIBILITY_CLEANUP_TASK','SLEEP_SYSTEMTASK','SLEEP_BPOOL_FLUSH',
   'PARALLEL_REDO_WORKER_WAIT_WORK','PARALLEL_REDO_DRAIN_WORKER','SNI_HTTP_ACCEPT','STARTUP_DEPENDENCY_MANAGER','VDI_CLIENT_OTHER','WAIT_XTP_OFFLINE_CKPT_NEW_LOG')
   AND wait_time_ms > 0
 ORDER BY wait_time_ms DESC;

-- 5. Which DATABASE burns this instance's CPU and reads (about 30 share it).
SELECT TOP 15 DB_NAME(CONVERT(int, pa.value)) AS db,
       CAST(SUM(qs.total_worker_time) / 1000000.0 AS decimal(14,1)) AS cpu_s,
       SUM(qs.total_logical_reads) AS logical_reads, SUM(qs.execution_count) AS executions
  FROM sys.dm_exec_query_stats qs
 CROSS APPLY sys.dm_exec_plan_attributes(qs.plan_handle) pa
 WHERE pa.attribute = 'dbid'
 GROUP BY pa.value
 ORDER BY cpu_s DESC;

-- 6. The 20 statements that cost the most CPU, with their database.
SELECT TOP 20 DB_NAME(st.dbid) AS db, qs.execution_count,
       qs.total_worker_time / 1000 AS total_cpu_ms, qs.total_worker_time / NULLIF(qs.execution_count, 0) / 1000 AS avg_cpu_ms,
       qs.total_logical_reads / NULLIF(qs.execution_count, 0) AS avg_reads,
       LEFT(REPLACE(REPLACE(SUBSTRING(st.text, qs.statement_start_offset / 2 + 1,
            (CASE WHEN qs.statement_end_offset = -1 THEN DATALENGTH(st.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1), CHAR(10), ' '), CHAR(13), ' '), 220) AS statement
  FROM sys.dm_exec_query_stats qs
 CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) st
 ORDER BY qs.total_worker_time DESC;

-- 7. What is running RIGHT NOW, longest first, and who is blocking whom.
SELECT r.session_id, DB_NAME(r.database_id) AS db, s.program_name, s.host_name, s.login_name, r.status, r.command,
       r.wait_type, r.wait_time AS wait_ms, r.cpu_time AS cpu_ms, r.total_elapsed_time AS elapsed_ms, r.blocking_session_id,
       LEFT(REPLACE(REPLACE(t.text, CHAR(10), ' '), CHAR(13), ' '), 220) AS sql_text
  FROM sys.dm_exec_requests r
  JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
 OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
 WHERE r.session_id <> @@SPID AND s.is_user_process = 1
 ORDER BY r.total_elapsed_time DESC;

-- 8. Who is connected: programs, machines and databases (CallBox's pools, ConnectBoxAPI, the LMS refresh worker, the other apps).
SELECT s.program_name, s.host_name, s.login_name, DB_NAME(s.database_id) AS db, COUNT(*) AS sessions,
       SUM(CASE WHEN s.status = 'running' THEN 1 ELSE 0 END) AS running
  FROM sys.dm_exec_sessions s
 WHERE s.is_user_process = 1
 GROUP BY s.program_name, s.host_name, s.login_name, DB_NAME(s.database_id)
 ORDER BY sessions DESC;

-- 9. Size of every database on the instance (all share one Express buffer pool).
SELECT DB_NAME(database_id) AS db, CAST(SUM(size) * 8 / 1024.0 AS decimal(12,0)) AS size_mb
  FROM sys.master_files GROUP BY database_id ORDER BY size_mb DESC;
