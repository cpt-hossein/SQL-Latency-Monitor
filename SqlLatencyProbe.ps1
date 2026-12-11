<#
.SYNOPSIS
    PRTG EXE/Script Advanced sensor: measures Microsoft SQL Server latency.

.DESCRIPTION
    Opens a new, unpooled connection to a SQL Server instance and reports:

      * Query latency  - median round-trip time of a trivial SELECT on that
                         connection (primary channel, drives the sensor state)
      * Login latency  - time to open the connection, that is TCP connect plus
                         authentication
      * Active sessions / Blocked requests - only with -IncludeServerStats

    Output is PRTG XML on standard output. When the instance cannot be reached the
    PRTG error format is returned, so the sensor goes Down and shows the reason in
    its message. Only Write-Output is used, so the sensor also works when the
    PowerShell Security Enhancement feature is enabled.

.PARAMETER Server
    SQL Server host name or IP address. In the sensor's Parameters field use %host
    when the PRTG device is the SQL Server itself.

.PARAMETER Port
    TCP port of the instance, for a named instance the port of its SQL Browser
    entry. Default 1433.

.PARAMETER Database
    Initial database. Any database the login may connect to is enough, because the
    measured query touches no table. Default master.

.PARAMETER User
    SQL login of a read-only monitoring account. Omit it to use Windows
    authentication with the account the PRTG probe service runs as.

.PARAMETER PasswordFile
    File holding the password, written with ConvertFrom-SecureString by the same
    account that runs the sensor.
    Default: C:\ProgramData\PRTG-SqlLatency\sql-credential.secure

.PARAMETER TimeoutSeconds
    Connect and command timeout in seconds. Default 10.

.PARAMETER Rounds
    Number of queries measured, the median of which is reported. Default 3.

.PARAMETER Encrypt
    Request an encrypted connection. The server certificate is trusted, which is
    what an on-premises instance with a self-signed certificate needs.

.PARAMETER WarnLoginMs
    Initial warning limit of the login channel in milliseconds. Default 50.

.PARAMETER ErrorLoginMs
    Initial error limit of the login channel in milliseconds. Default 200.

.PARAMETER WarnQueryMs
    Initial warning limit of the query channel in milliseconds. Default 100.

.PARAMETER ErrorQueryMs
    Initial error limit of the query channel in milliseconds. Default 500.

.PARAMETER IncludeServerStats
    Also report the number of active user sessions and blocked requests.
    Needs VIEW SERVER STATE for the login.

.EXAMPLE
    .\SqlLatencyProbe.ps1 -Server sql01 -User prtg_monitor -IncludeServerStats

.EXAMPLE
    Test it on the probe before creating the sensor:
    powershell -ExecutionPolicy Bypass -File .\SqlLatencyProbe.ps1 -Server sql01
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Server,

    [int]$Port = 1433,

    [string]$Database = 'master',

    [string]$User,

    [string]$PasswordFile,

    [int]$TimeoutSeconds = 10,

    [int]$Rounds = 3,

    [switch]$Encrypt,

    [double]$WarnLoginMs = 50,
    [double]$ErrorLoginMs = 200,
    [double]$WarnQueryMs = 100,
    [double]$ErrorQueryMs = 500,

    [switch]$IncludeServerStats
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data

$culture = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Ms {
    param([double]$Value)
    return [string]::Format($culture, '{0:0.0}', $Value)
}

# PRTG clips a sensor message at a number sign and cannot show line breaks.
function Format-Text {
    param([string]$Value)
    $text = $Value -replace '[\r\n]+', ' '
    return $text -replace '#', ' '
}

function Write-PrtgError {
    param([string]$Message)
    $escaped = [System.Security.SecurityElement]::Escape((Format-Text $Message))
    Write-Output ('<prtg><error>1</error><text>{0}</text></prtg>' -f $escaped)
}

function Get-Median {
    param([double[]]$Values)
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 0) { return 0 }
    $mid = [int][Math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return $sorted[$mid] }
    return ($sorted[$mid - 1] + $sorted[$mid]) / 2
}

if ($Rounds -lt 1) { $Rounds = 1 }

# --- Credentials ----------------------------------------------------------
# The password is never part of the sensor's parameters, only the file that holds
# it, encrypted for the account that runs this script (the PRTG probe service).

if (-not $PasswordFile) {
    $PasswordFile = Join-Path $env:ProgramData 'PRTG-SqlLatency\sql-credential.secure'
}

$password = $null
if ($User) {
    if (-not (Test-Path -LiteralPath $PasswordFile)) {
        Write-PrtgError "Credential file not found: $PasswordFile"
        exit 0
    }
    try {
        $secure = (Get-Content -LiteralPath $PasswordFile -Raw).Trim() | ConvertTo-SecureString
        $password = (New-Object System.Net.NetworkCredential -ArgumentList '', $secure).Password
    }
    catch {
        Write-PrtgError "Cannot read the credential file $PasswordFile with the current account: $($_.Exception.Message)"
        exit 0
    }
}

# --- Connection string ----------------------------------------------------
# Pooling is disabled on purpose: a pooled connection would skip TCP connect and
# authentication, and the login latency would measure nothing.

$builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
$builder.DataSource = "tcp:$Server,$Port"
$builder.InitialCatalog = $Database
$builder.ConnectTimeout = $TimeoutSeconds
$builder.Pooling = $false
$builder.ApplicationName = 'PRTG SqlLatency'

if ($User) {
    $builder.UserID = $User
    $builder.Password = $password
}
else {
    $builder.IntegratedSecurity = $true
}

if ($Encrypt) {
    $builder.Encrypt = $true
    $builder.TrustServerCertificate = $true
}

# --- Measure login and query latency ---------------------------------------

$connection = New-Object System.Data.SqlClient.SqlConnection -ArgumentList $builder.ConnectionString
$loginMs = 0.0
$queryMs = 0.0
$activeSessions = $null
$blockedRequests = $null
$note = ''

# Login latency: TCP connect plus authentication of a fresh connection.
try {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $connection.Open()
    $watch.Stop()
    $loginMs = $watch.Elapsed.TotalMilliseconds
}
catch {
    Write-PrtgError ("Cannot connect to {0},{1} / {2}: {3}" -f $Server, $Port, $Database, $_.Exception.Message)
    exit 0
}

# Query latency: one warm-up call, then the median of -Rounds round trips.
try {
    $command = $connection.CreateCommand()
    $command.CommandTimeout = $TimeoutSeconds
    $command.CommandText = 'SELECT 1'
    [void]$command.ExecuteScalar() # warm-up, keeps plan compilation out of the samples

    $samples = New-Object System.Collections.Generic.List[double]
    for ($round = 1; $round -le $Rounds; $round++) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        [void]$command.ExecuteScalar()
        $watch.Stop()
        $samples.Add($watch.Elapsed.TotalMilliseconds)
    }
    $queryMs = Get-Median -Values $samples.ToArray()
}
catch {
    Write-PrtgError ("Query failed on {0} / {1}: {2}" -f $Server, $Database, $_.Exception.Message)
    exit 0
}
finally {
    $connection.Close()
    $connection.Dispose()
}

# Optional server statistics. This is a second connection because the measured
# one is already closed above, and it is what the extra login is for; without
# VIEW SERVER STATE the channels are left out and the message says why.
if ($IncludeServerStats) {
    $statsConnection = $null
    try {
        $statsConnection = New-Object System.Data.SqlClient.SqlConnection -ArgumentList $builder.ConnectionString
        $statsConnection.Open()

        $statsCommand = $statsConnection.CreateCommand()
        $statsCommand.CommandTimeout = $TimeoutSeconds
        $statsCommand.CommandText = @'
SELECT
    ActiveSessions = (SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE is_user_process = 1),
    BlockedRequests = (SELECT COUNT(*) FROM sys.dm_exec_requests WHERE blocking_session_id <> 0)
'@
        $reader = $statsCommand.ExecuteReader()
        try {
            if ($reader.Read()) {
                $activeSessions = $reader.GetInt32(0)
                $blockedRequests = $reader.GetInt32(1)
            }
        }
        finally {
            $reader.Close()
        }
    }
    catch {
        $note = " (server stats unavailable: $($_.Exception.Message))"
    }
    finally {
        if ($statsConnection) {
            $statsConnection.Close()
            $statsConnection.Dispose()
        }
    }
}

# --- PRTG XML -------------------------------------------------------------

$queryText = Format-Ms $queryMs
$loginText = Format-Ms $loginMs
$warnQueryText = Format-Ms $WarnQueryMs
$errorQueryText = Format-Ms $ErrorQueryMs
$warnLoginText = Format-Ms $WarnLoginMs
$errorLoginText = Format-Ms $ErrorLoginMs

$xml = New-Object System.Text.StringBuilder
[void]$xml.AppendLine('<prtg>')

[void]$xml.AppendLine(@"
  <result>
    <channel>Query latency</channel>
    <value>$queryText</value>
    <unit>TimeResponse</unit>
    <float>1</float>
    <limitmode>1</limitmode>
    <limitmaxwarning>$warnQueryText</limitmaxwarning>
    <limitmaxerror>$errorQueryText</limitmaxerror>
  </result>
  <result>
    <channel>Login latency</channel>
    <value>$loginText</value>
    <unit>TimeResponse</unit>
    <float>1</float>
    <limitmode>1</limitmode>
    <limitmaxwarning>$warnLoginText</limitmaxwarning>
    <limitmaxerror>$errorLoginText</limitmaxerror>
  </result>
"@)

if ($null -ne $activeSessions) {
    [void]$xml.AppendLine(@"
  <result>
    <channel>Active sessions</channel>
    <value>$activeSessions</value>
    <unit>Count</unit>
    <mode>Absolute</mode>
  </result>
  <result>
    <channel>Blocked requests</channel>
    <value>$blockedRequests</value>
    <unit>Count</unit>
    <mode>Absolute</mode>
  </result>
"@)
}

$message = Format-Text "SQL $Server, query median $queryText ms, login $loginText ms$note"
[void]$xml.AppendLine(('  <text>{0}</text>' -f [System.Security.SecurityElement]::Escape($message)))
[void]$xml.Append('</prtg>')

Write-Output $xml.ToString()
exit 0
