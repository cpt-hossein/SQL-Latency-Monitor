/*
    Read-only login for the PRTG latency sensor (SqlLatencyProbe.ps1).

    Run this in master on the SQL Server instance that is monitored. Replace the
    password before running it; the same password goes into the credential file on
    the probe machine (see README.md).

    The sensor only runs SELECT 1, so the login needs nothing but CONNECT. The
    VIEW SERVER STATE grant is only needed for the optional channels of
    -IncludeServerStats (active sessions and blocked requests).
*/

USE [master];
GO

CREATE LOGIN [prtg_monitor]
    WITH PASSWORD = N'CHANGE-ME-STRONG-PASSWORD',
         CHECK_POLICY = ON,
         CHECK_EXPIRATION = OFF;
GO

GRANT CONNECT SQL TO [prtg_monitor];
GO

GRANT VIEW SERVER STATE TO [prtg_monitor];
GO
