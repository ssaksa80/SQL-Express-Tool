#requires -version 5.1
<#
.SYNOPSIS
  Backs up every database on this host's SQL Server instance to a file share, on a
  6-hour schedule that runs unattended forever.

.DESCRIPTION
  SQL Server Express has no SQL Agent, so it has no native scheduled backup. This
  supplies the schedule from Windows instead - as a Scheduled Task or as an NSSM
  service - and does the parts a naive BACKUP DATABASE loop gets wrong.

  DELIBERATELY STANDALONE: it dot-sources nothing and needs no bundle, so an
  operator can copy this one file to a server and run it, on a box that may never
  receive an application deployment at all.

  WHAT IT ACTUALLY GUARANTEES
    * SQL writes every .bak to a LOCAL staging folder first, and it is proved with
      RESTORE VERIFYONLY before it counts. A share outage therefore costs you the
      offsite copy, not the backup - the verified file is still on disk and the
      next run copies it up before starting anything new.
    * Retention is 3 rolling copies per database plus one archive per calendar day.
      The daily promotion asks "does today already have one?" rather than matching
      a schedule time, because a clock match silently produces NO daily for a day
      whose midnight run was missed - rebooting host, share down, overrunning pass.
    * One failing database does not abort the pass. Exit code says how it went:
      0 = every database was backed up AND landed on the share, 1 = partial (a
      database failed, or a copy is still waiting for the share), 2 = none did.

  THE CREDENTIAL
    Sealed the same way server/src/crypto/masterKey.js seals the app's master key,
    so this host has one crypto story rather than two. A 32-byte key is protected
    with DPAPI LocalMachine plus secondary entropy; the password is then AES-256-CBC
    encrypted under that key and authenticated with HMAC-SHA256 (encrypt-then-MAC).
    AesGcm does not exist on .NET Framework 4.8, which is what PowerShell 5.1 has;
    this is the strongest in-box equivalent.

    Be clear about the limit: any administrator or SYSTEM process on THIS host can
    reverse the sealing, because an unattended service has to be able to. What it
    buys you is that the files are worthless anywhere else - DPAPI LocalMachine
    binds them to this machine. That is also why -Setup steers you toward a login
    holding only dbcreator + db_backupoperator instead of sa.

    The password is never a command-line argument, never logged, and never becomes
    a managed string: it travels SecureString -> SqlCredential, and every byte
    buffer it passes through is zeroed in a finally.

  EVERY MODE NEEDS AN ELEVATED CONSOLE
    The key files are ACL'd to SYSTEM and Administrators with inheritance off, so a
    non-elevated process cannot read them even when the user is an administrator -
    a filtered token does not carry the group. -Status is included in that, because
    it reads the same locked config. The check is up front and says so; without it
    -Setup writes the files, locks them, and then fails reading its own key back.

.EXAMPLE
  Double-click deploy\Backup-SqlExpress.cmd and choose [1] Self test.
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-SqlExpressBackup.ps1 -SelfTest
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-SqlExpressBackup.ps1 -Setup
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-SqlExpressBackup.ps1 -Install -As Task
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-SqlExpressBackup.ps1 -Run
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-SqlExpressBackup.ps1 -Status
#>
[CmdletBinding()]
param(
  [switch]$Setup,
  [switch]$Install,
  [ValidateSet('Task', 'Service')]
  [string]$As = 'Task',
  [switch]$Run,
  [switch]$Loop,                  # service mode: keep running, one pass per interval
  [switch]$BackupLog,             # transaction-log-only pass for FULL-recovery databases
  [switch]$Status,
  [switch]$Reschedule,            # change interval/retention in config and re-register the schedule
  [switch]$SelfTest,
  [switch]$RestoreList,
  [string]$RestoreInspect,
  [string]$RestoreVerify,
  [switch]$RestoreRun,
  [string]$RestoreFrom,
  [string]$RestoreAs,
  [string]$RestoreDataDir,
  [string]$RestoreLogDir,
  [switch]$RestoreReplace,
  [switch]$RestoreRestrictedUser,
  [switch]$RestoreCloseConnections,
  [string]$RestoreRecoveryState = 'RECOVERY',
  [switch]$RestoreToPoint,
  [switch]$AllowUnencryptedSource,
  [string]$Database,
  [datetime]$StopAt,
  [switch]$FullInstall,
  [string]$ShareName = 'SqlBackups',
  [string]$ShareFolder = 'C:\SqlBackups',
  [switch]$Uninstall,
  [switch]$Purge,                 # with -Uninstall: also delete config and key material
  [string]$Instance,              # pin an instance instead of being asked
  [string]$SharePath,
  [string]$StagingPath,
  [int]$IntervalHours = 6,
  [int]$HourlyKeep = 3,
  [int]$DailyKeepDays = 7,
  [ValidateSet('Simple', 'Full')]
  [string]$RecoveryMode = 'Simple', # point-in-time recovery mode; -Reschedule still gates on ContainsKey, so omitting it there means "leave as-is"
  [int]$LogIntervalMinutes = 15,    # Full mode only: how often -BackupLog runs; same ContainsKey gating in -Reschedule
  [int]$FullEveryHours = 24,        # Full mode only: how often the data pass takes a full instead of a diff; same ContainsKey gating in -Reschedule
  [switch]$CompressBackups,       # zip every .bak/.dif/.trn to the share, with a facts sidecar; same ContainsKey gating in -Reschedule
  [switch]$NoCompressBackups,     # turn compression OFF - the spelling of -CompressBackups:$false that powershell.exe -File can pass
  # Alerting. -ConfigureAlerts sets what is bound and leaves the rest (like -Reschedule);
  # secrets come from -AlertSecretsFile (DPAPI CurrentUser JSON, deleted after reading)
  # or -AlertPromptSecrets, never from the command line where they would sit in history.
  # Restore testing: -TestRestore runs one test now (the task runs it daily); -RestoreTesting
  # On|Off and -RestoreTestTime set it up on -Setup/-Reschedule (unbound = unchanged).
  # Encryption. -SetupEncryption makes the key (passphrase + a one-time recovery key);
  # -ImportEncryptionKey brings a key back onto a rebuilt server from its escrow;
  # -EncryptBackups On|Off on -Reschedule switches it for new backups (keys are kept).
  # Immutable offsite copy (S3-compatible with Object Lock). -ConfigureOffsite sets it up
  # and proves a locked upload works; -SyncOffsite runs one sync (the task runs it every
  # 30 minutes); -FetchOffsite downloads backups back for a restore (-SharePath <folder>).
  [switch]$ConfigureOffsite,
  [switch]$DisableOffsite,
  [switch]$SyncOffsite,
  [switch]$FetchOffsite,
  [string]$OffsiteEndpoint,
  [string]$OffsiteRegion,
  [string]$OffsiteBucket,
  [string]$OffsitePrefix,
  [int]$OffsiteLockDays = 30,
  [ValidateSet('Compliance', 'Governance')]
  [string]$OffsiteLockMode = 'Compliance',
  [string]$OffsiteSecretsFile,      # DPAPI CurrentUser JSON {AccessKeyId, SecretAccessKey} from the app
  [string]$Destination,             # -FetchOffsite: where the downloaded backups go
  [switch]$SetupEncryption,
  [switch]$RotateKey,
  [switch]$ImportEncryptionKey,
  [string]$EncryptionKeyFile,       # an escrow file to import from, instead of the share
  [string]$RecoveryKeyOutFile,     # -SetupEncryption/-RotateKey: write the recovery key here (DPAPI CurrentUser JSON) instead of printing it
  [string]$EncryptionSecretsFile,   # DPAPI CurrentUser JSON {Passphrase|RecoveryKey} from the app, deleted after reading
  [ValidateSet('On', 'Off')]
  [string]$EncryptBackups = 'Off',
  [switch]$TestRestore,
  [ValidateSet('On', 'Off')]
  [string]$RestoreTesting = 'Off',
  [ValidatePattern('^([01]\d|2[0-3]):[0-5]\d$')]
  [string]$RestoreTestTime = '03:30',
  [switch]$ConfigureAlerts,
  [switch]$ClearAlerts,           # remove every alert setting, alert.dat and the watchdog task
  [switch]$TestAlert,             # send a test through every configured channel, report each
  [switch]$Watchdog,              # the dead-man check the watchdog task runs
  [string]$AlertEmailTo,          # comma-separated
  [string]$AlertEmailFrom,
  [string]$AlertSmtpHost,
  [int]$AlertSmtpPort = 587,
  [ValidateSet('On', 'Off')]
  [string]$AlertSmtpTls = 'On',   # STARTTLS; Off only for an internal relay on port 25
  [string]$AlertSmtpUser,
  [ValidateSet('None', 'Teams', 'Slack', 'Generic')]
  [string]$AlertWebhookKind = 'None',
  [int]$AlertRemindHours = 24,
  [int]$AlertStaleHours = 0,      # 0 = derive from the schedule (2 x interval + 1h)
  [int]$AlertPendingMinutes = 60,
  [string]$AlertSecretsFile,
  [switch]$AlertPromptSecrets,
  [switch]$UseWindowsAuth,
  [switch]$NoHashVerify,          # verify copies by length only (very large databases)
  [string]$NssmPath,
  [string]$ConfigDir = "$env:ProgramData\SqlExpressBackup",
  [switch]$DotSourceOnly          # for tests: define the functions, do nothing
)

$ErrorActionPreference = 'Stop'

# powershell.exe -File (how the app and the scheduled task start this) cannot pass
# -CompressBackups:$false - the "$false" arrives as a string and binding fails - so once
# compression was on there was no way to turn it off from the app. -NoCompressBackups is
# that same "bound, and false", which is exactly how -Setup/-Reschedule then see it.
if ($NoCompressBackups) {
  if ($CompressBackups) { throw 'pass -CompressBackups or -NoCompressBackups, not both' }
  $PSBoundParameters['CompressBackups'] = [switch]$false
}

$script:SebTaskName    = 'SqlExpressBackup'
$script:SebServiceName = 'SqlExpressBackup'
$script:SebEventSource = 'SqlExpressBackup'
$script:SebConfigDir   = $ConfigDir
$script:SebCompression = 'unknown'   # unknown | on | off, probed once per pass

# The ONLY config keys whose VALUES are ever printed. Everything else is reported
# by name with the value replaced. A config file grows fields over time and the
# next one added may well be a secret; an allow-list stays correct when that
# happens, a deny-list does not.
$script:SebShowKeys = @(
  'Instance', 'InstanceName', 'DataSource', 'SharePath', 'StagingPath',
  'IntervalHours', 'HourlyKeep', 'DailyKeepDays', 'RecoveryMode', 'LogIntervalMinutes',
  'FullEveryHours', 'CompressBackups', 'SqlUser', 'UseWindowsAuth',
  'AlertEmailTo', 'AlertEmailFrom', 'AlertSmtpHost', 'AlertSmtpPort', 'AlertSmtpTls', 'AlertSmtpUser',
  'AlertWebhookKind', 'AlertRemindHours', 'AlertStaleHours', 'AlertPendingMinutes',
  'AlertHasSmtpPassword', 'AlertHasWebhook', 'AlertHasHeartbeat', 'RestoreTesting', 'RestoreTestTime',
  'EncryptBackups', 'ActiveKeyId',
  'OffsiteEnabled', 'OffsiteEndpoint', 'OffsiteRegion', 'OffsiteBucket', 'OffsitePrefix', 'OffsiteLockDays', 'OffsiteLockMode',
  'OffsiteHasCredentials',
  'NoHashVerify', 'CreatedUtc', 'Version'
)


# ---------------------------------------------------------------------------
# Windows PowerShell must not search PowerShell 7's module directories.
#
# Installing PowerShell 7 puts its Modules folders on the MACHINE-WIDE
# PSModulePath, ahead of Windows PowerShell's own. A 5.1 process then discovers
# PS7's manifest for a shipped module first, cannot load it because it targets
# Core, and the cmdlets inside it simply do not exist - reported as "the command
# was found in the module 'X', but the module could not be loaded".
#
# It hit Set-Acl first and Get-FileHash immediately after, so fixing it cmdlet by
# cmdlet is whack-a-mole; the search path is the actual fault. Whether it bites at
# all depends on the PSModulePath the process inherits, which is why it appears
# when the one-click launcher starts powershell.exe from cmd and NOT when the same
# script is started from an existing PowerShell session.
function Initialize-SebModulePath {
  if ($PSVersionTable.PSEdition -ne 'Desktop') { return }
  $own = (Join-Path $PSHOME 'Modules').TrimEnd('\')
  $keep = New-Object System.Collections.ArrayList
  [void]$keep.Add($own)
  foreach ($entry in ($env:PSModulePath -split ';')) {
    if ([string]::IsNullOrWhiteSpace($entry)) { continue }
    $trimmed = $entry.TrimEnd('\')
    if ($trimmed -ieq $own) { continue }
    # Anything under a PowerShell 7 installation is Core-only.
    if ($trimmed -imatch '\\PowerShell\\7[^\\]*\\Modules$') { continue }
    if ($trimmed -imatch '\\Program Files\\PowerShell\\Modules$') { continue }
    [void]$keep.Add($trimmed)
  }
  $env:PSModulePath = ($keep -join ';')
}

# Belt and braces for the same fault: load a shipped module straight out of
# $PSHOME when the command it provides is still missing. Idempotent.
function Import-SebShippedModule {
  param([string]$Command, [string]$Module)
  if (Get-Command $Command -ErrorAction SilentlyContinue) { return }
  Import-Module (Join-Path $PSHOME (Join-Path 'Modules' $Module)) -ErrorAction Stop
}

Initialize-SebModulePath

# =====================================================================
# Pure helpers. No I/O, no clock, no registry - every branch is driven
# directly by deploy/test/sqlexpress-backup.test.ps1.
# =====================================================================

# SQL returns NULL as DBNull, which is NOT $null and is truthy in PowerShell. Every
# nullable column read below goes through here first, or "-not $row.col" silently
# means the opposite of what it reads like.
function Get-SebValue {
  param($Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [System.DBNull]) { return $null }
  return $Value
}

# Database names may legally contain characters that are illegal in a path.
function Get-SebSafeName {
  param([string]$Name)
  if ([string]::IsNullOrWhiteSpace($Name)) { return '_' }
  $safe = $Name -replace '[\\/:*?"<>|]', '_'
  $safe = $safe.Trim().TrimEnd('.')
  if ([string]::IsNullOrWhiteSpace($safe)) { return '_' }
  # Every name that reached the share comes out of the two lines above, and keeps that folder. One that still
  # ends in a space or a control character ('sales .') never did: Windows will not hold it.
  if ([int]$safe[$safe.Length - 1] -gt 32) { return $safe }
  # Trim dots and spaces until nothing changes, and add part of a hash of the real name, or 'sales .' would
  # land in the folder of 'sales' and the two databases' backups would mix.
  do { $length = $safe.Length; $safe = $safe.Trim().TrimEnd('.') } while ($safe.Length -ne $length)
  if ([string]::IsNullOrWhiteSpace($safe)) { return '_' }
  return ($safe + '-' + (Get-SebSha256Hex ([System.Text.Encoding]::UTF8.GetBytes($Name))).Substring(0, 8))
}

function Get-SebQuotedName {
  param([string]$Name)
  return '[' + ($Name -replace '\]', ']]') + ']'
}

# Always a Unicode (N'') literal: without it SQL converts the text to the instance's code page, and a name
# outside that page silently matches nothing.
function Get-SebSqlLiteral {
  param([string]$Text)
  return "N'" + ($Text -replace "'", "''") + "'"
}

# Which databases are worth backing up, given sys.databases-shaped rows.
#   tempdb  - cannot be backed up at all.
#   model   - a template; nothing in it is worth a restore.
#   master and msdb ARE included: without them a rebuilt instance has lost every
#           login and job, which is exactly the situation you are restoring in.
# Snapshots are derived files, and a standby database is already someone else's
# log-shipping target - backing either up produces a file you cannot use.
function Select-SebDatabase {
  param([object[]]$Rows = @())
  $excluded = @('tempdb', 'model')
  $keep = New-Object System.Collections.ArrayList
  foreach ($row in $Rows) {
    $name = [string](Get-SebValue $row.name)
    if ([string]::IsNullOrWhiteSpace($name)) { continue }
    if ($excluded -contains $name.ToLowerInvariant()) { continue }

    $state = Get-SebValue $row.state
    if ($null -eq $state -or [int]$state -ne 0) { continue }          # 0 = ONLINE

    $source = Get-SebValue $row.source_database_id
    if ($null -ne $source -and [int]$source -gt 0) { continue }       # a snapshot

    $standby = Get-SebValue $row.is_in_standby
    if ($null -ne $standby -and [bool]$standby) { continue }

    [void]$keep.Add($name)
  }
  return , @($keep.ToArray())
}

# Which of the backed-up databases take part in Full-mode point-in-time recovery. master
# and msdb stay full-only, as the PITR design says: master accepts nothing but a full
# backup, so enrolling it failed every differential and every log pass. A read-only
# database cannot be ALTERed to FULL and has no log activity to capture anyway.
function Test-SebPitrEligible {
  param([string]$Name, $ReadOnly)
  if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
  if (@('master', 'msdb', 'model', 'tempdb') -contains $Name.ToLowerInvariant()) { return $false }
  $ro = Get-SebValue $ReadOnly
  if ($null -ne $ro -and [bool]$ro) { return $false }
  return $true
}

# Databases in FULL recovery whose log this tool is NOT backing up: a Simple-mode host
# (including one switched back from Full - nothing reverts the databases it enrolled), or
# a database Full mode leaves full-only (master/msdb, read-only). A FULL log is only
# truncated by a log backup, so without one it grows until the disk fills. Warned, never
# ALTERed back: the DBA may have set FULL on purpose and run log backups some other way.
function Get-SebUnmanagedFullLogWarnings {
  param([object[]]$Rows = @(), [string[]]$Databases = @(), [bool]$FullMode, [hashtable]$ReadOnlyMap = @{})
  $out = New-Object System.Collections.ArrayList
  foreach ($row in $Rows) {
    $name = [string](Get-SebValue $row.name)
    if (-not $name -or @($Databases) -notcontains $name) { continue }
    if ([string](Get-SebValue $row.recovery_model_desc) -ne 'FULL') { continue }
    if ($FullMode -and (Test-SebPitrEligible -Name $name -ReadOnly $ReadOnlyMap[$name])) { continue }
    $why = 'point-in-time mode is off'
    if ($FullMode) { $why = 'point-in-time mode leaves it full-only' }
    [void]$out.Add(('{0} is in FULL recovery but this tool takes no log backups of it ({1}) - its log will grow until something does. Set it to SIMPLE, or back its log up another way.' -f $name, $why))
  }
  return @($out.ToArray())
}

# name -> is_read_only, from sys.databases-shaped rows, for Test-SebPitrEligible.
function Get-SebReadOnlyMap {
  param([object[]]$Rows = @())
  $map = @{}
  foreach ($row in $Rows) {
    $name = [string](Get-SebValue $row.name)
    if ($name -and $row.PSObject.Properties['is_read_only']) { $map[$name] = Get-SebValue $row.is_read_only }
  }
  return $map
}

function Get-SebBackupPath {
  param(
    [string]$Root,
    [string]$HostName,
    [string]$InstanceLabel,
    [string]$Database,
    [ValidateSet('hourly', 'daily', 'diff', 'log')]
    [string]$Kind
  )
  $path = Join-Path $Root (Get-SebSafeName $HostName)
  $path = Join-Path $path (Get-SebSafeName $InstanceLabel)
  $path = Join-Path $path (Get-SebSafeName $Database)
  return (Join-Path $path $Kind)
}

function Get-SebFileName {
  param([string]$Database, [datetime]$Stamp, [ValidateSet('bak','dif','trn')][string]$Extension = 'bak')
  return ('{0}_{1}.{2}' -f (Get-SebSafeName $Database), $Stamp.ToString('yyyyMMdd-HHmmss', [System.Globalization.CultureInfo]::InvariantCulture), $Extension)
}

function Get-SebCompressedName { param([string]$PlainName) return ($PlainName + '.zip') }
function Get-SebSidecarName { param([string]$Name) return ($Name + '.meta.json') }

# Trust the name over the mtime. Copying a file to a share can move LastWriteTime,
# and retention that sorts on a timestamp the copy rewrote will delete the wrong
# file. The stamp is baked into the name at BACKUP time and never changes after.
function Get-SebStampFromName {
  param([string]$Name, [datetime]$Fallback)
  $match = [regex]::Match($Name, '_(\d{8})-(\d{6})\.(bak|dif|trn)(\.zip)?(\.enc)?$')
  if (-not $match.Success) { return $Fallback }
  $parsed = [datetime]::MinValue
  $ok = [datetime]::TryParseExact(
    ($match.Groups[1].Value + $match.Groups[2].Value),
    'yyyyMMddHHmmss',
    [System.Globalization.CultureInfo]::InvariantCulture,
    [System.Globalization.DateTimeStyles]::None,
    [ref]$parsed)
  if ($ok) { return $parsed }
  return $Fallback
}

# The whole retention decision, as one pure function.
#
# HourlyFiles is the list as it will be AFTER this pass writes its file, so the
# caller appends the new one before calling. DailyFiles is the list as it is NOW,
# before any promotion - the promotion decision is this function's to make.
#
# Returns PromoteToDaily plus the exact names to delete from each folder.
function Get-SebRetentionPlan {
  param(
    [object[]]$HourlyFiles = @(),
    [object[]]$DailyFiles = @(),
    [datetime]$Now,
    [int]$HourlyKeep = 3,
    [int]$DailyKeepDays = 7
  )
  if ($HourlyKeep -lt 1) { $HourlyKeep = 1 }
  if ($DailyKeepDays -lt 1) { $DailyKeepDays = 1 }

  $hourly = @($HourlyFiles | Sort-Object -Property Timestamp -Descending)
  $hourlyDelete = @()
  if ($hourly.Count -gt $HourlyKeep) {
    $hourlyDelete = @($hourly[$HourlyKeep..($hourly.Count - 1)] | ForEach-Object { $_.Name })
  }

  $daily = @($DailyFiles | Sort-Object -Property Timestamp -Descending)
  $today = @($daily | Where-Object { $_.Timestamp.Date -eq $Now.Date })
  $promote = ($today.Count -eq 0)

  # A promotion consumes one of the slots, so the existing files compete for one
  # fewer. Without this the folder sits at DailyKeepDays + 1 for the rest of the day.
  $promoteCount = 0
  if ($promote) { $promoteCount = 1 }
  $keepExisting = $DailyKeepDays - $promoteCount
  if ($keepExisting -lt 0) { $keepExisting = 0 }

  $dailyDelete = @()
  if ($daily.Count -gt $keepExisting) {
    $dailyDelete = @($daily[$keepExisting..($daily.Count - 1)] | ForEach-Object { $_.Name })
  }

  return [pscustomobject]@{
    PromoteToDaily = $promote
    HourlyDelete   = @($hourlyDelete)
    DailyDelete    = @($dailyDelete)
  }
}

# Chain-safe retention for FULL-recovery databases. Keep the oldest full that is still
# newer than the horizon (that is the base a restore to the oldest recoverable point
# needs) and every full newer than it; keep every diff/log whose LastLSN reaches into or
# past that retained full (i.e. still needed to roll it forward). Prune only segments
# that end strictly before the retained full begins. If every full is already at or
# before the horizon, keep the single newest one instead - never leave zero fulls. GFS
# (a later feature) layers extra "keep" rules on top of this floor.
function Get-SebChainRetentionPlan {
  param(
    [object[]]$Fulls = @(),
    [object[]]$Diffs = @(),
    [object[]]$Logs = @(),
    [datetime]$Now,
    [int]$DailyKeepDays = 7
  )
  if ($DailyKeepDays -lt 1) { $DailyKeepDays = 1 }
  $result = [pscustomobject]@{ FullDelete = @(); DiffDelete = @(); LogDelete = @() }
  $fullsSorted = @($Fulls | Sort-Object -Property Timestamp, FirstLSN)   # oldest first
  if ($fullsSorted.Count -eq 0) { return $result }

  $horizon = $Now.AddDays(-1 * $DailyKeepDays)
  # The oldest full we must keep: the OLDEST full that is still newer than the horizon
  # anchors the window - it is the base a restore to the oldest recoverable point needs,
  # so it and every full newer than it are kept, and every full older than it is
  # prunable. If every full is already at or before the horizon, keep the single newest
  # one instead - never leave zero fulls.
  $inHorizon = @($fullsSorted | Where-Object { $_.Timestamp -gt $horizon })
  if ($inHorizon.Count -gt 0) {
    $anchor = $inHorizon[0]
  }
  else {
    $anchor = $fullsSorted[$fullsSorted.Count - 1]
  }
  $anchorLsn = [decimal]$anchor.FirstLSN

  $result.FullDelete = @($fullsSorted | Where-Object { [decimal]$_.FirstLSN -lt $anchorLsn } | ForEach-Object { $_.Name })
  # A diff/log is prunable only if it ends before the anchor begins.
  $result.DiffDelete = @($Diffs | Where-Object { [decimal]$_.LastLSN -lt $anchorLsn } | ForEach-Object { $_.Name })
  $result.LogDelete  = @($Logs  | Where-Object { [decimal]$_.LastLSN -lt $anchorLsn } | ForEach-Object { $_.Name })
  return $result
}

# Render a config object for human eyes. Allow-list only; see $SebShowKeys.
function Format-SebConfigFacts {
  param($Config)
  $lines = New-Object System.Collections.ArrayList
  if ($null -eq $Config) { return , @() }
  foreach ($prop in @($Config.PSObject.Properties)) {
    if ($script:SebShowKeys -contains $prop.Name) {
      [void]$lines.Add(('   {0} = {1}' -f $prop.Name, $prop.Value))
    }
    else {
      [void]$lines.Add(('   {0} = (value hidden)' -f $prop.Name))
    }
  }
  return , @($lines.ToArray())
}

# Instance discovery. The registry and service lookups are injected so this is
# testable on a machine with no SQL Server on it at all.
function Get-SebInstanceList {
  param(
    [scriptblock]$RegistryReader,
    [scriptblock]$ServiceReader,
    [string]$HostName = $env:COMPUTERNAME
  )
  if (-not $RegistryReader) {
    $RegistryReader = { param([string]$Path) Get-ItemProperty -Path $Path -ErrorAction SilentlyContinue }
  }
  if (-not $ServiceReader) {
    $ServiceReader = { param([string]$Name) Get-Service -Name $Name -ErrorAction SilentlyContinue }
  }

  $names = & $RegistryReader 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
  if ($null -eq $names) { return , @() }

  $found = New-Object System.Collections.ArrayList
  foreach ($prop in @($names.PSObject.Properties)) {
    if ($prop.Name -like 'PS*') { continue }
    $instanceName = $prop.Name
    $instanceId = [string]$prop.Value
    if ([string]::IsNullOrWhiteSpace($instanceId)) { continue }

    $edition = ''
    $version = ''
    $setup = & $RegistryReader ('HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\' + $instanceId + '\Setup')
    if ($null -ne $setup) {
      if ($setup.PSObject.Properties['Edition']) { $edition = [string]$setup.Edition }
      if ($setup.PSObject.Properties['Version']) { $version = [string]$setup.Version }
    }

    $serviceName = 'MSSQLSERVER'
    $dataSource = $HostName
    if ($instanceName -ne 'MSSQLSERVER') {
      $serviceName = 'MSSQL$' + $instanceName
      $dataSource = $HostName + '\' + $instanceName
    }

    $serviceStatus = 'not-found'
    $service = & $ServiceReader $serviceName
    if ($null -ne $service) { $serviceStatus = [string]$service.Status }

    [void]$found.Add([pscustomobject]@{
        InstanceName  = $instanceName
        InstanceId    = $instanceId
        Edition       = $edition
        Version       = $version
        ServiceName   = $serviceName
        ServiceStatus = $serviceStatus
        DataSource    = $dataSource
        IsExpress     = ($edition -match 'Express')
      })
  }
  return , @($found.ToArray())
}

# =====================================================================
# Sealing. Protect-/Unprotect-SebBytes are pure given a key, so the
# round-trip and the tamper rejection are both testable without DPAPI.
# =====================================================================

function Get-SebSubKey {
  param([byte[]]$Master, [string]$Label)
  $mac = New-Object System.Security.Cryptography.HMACSHA256(, $Master)
  try { return $mac.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($Label)) }
  finally { $mac.Dispose() }
}

function Test-SebFixedTimeEqual {
  param([byte[]]$Left, [byte[]]$Right)
  if ($null -eq $Left -or $null -eq $Right) { return $false }
  if ($Left.Length -ne $Right.Length) { return $false }
  $diff = 0
  for ($i = 0; $i -lt $Left.Length; $i++) { $diff = $diff -bor ($Left[$i] -bxor $Right[$i]) }
  return ($diff -eq 0)
}

# Layout: [version 1][IV 16][ciphertext][HMAC-SHA256 32], base64.
# Encrypt-then-MAC over version+IV+ciphertext, with separate keys derived for
# encryption and authentication so neither is used for two purposes.
function Protect-SebBytes {
  param(
    [Parameter(Mandatory = $true)][byte[]]$Plain,
    [Parameter(Mandatory = $true)][byte[]]$Master
  )
  $encKey = Get-SebSubKey -Master $Master -Label 'seb-enc-v1'
  $macKey = Get-SebSubKey -Master $Master -Label 'seb-mac-v1'
  $aes = [System.Security.Cryptography.Aes]::Create()
  try {
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $encKey
    $aes.GenerateIV()

    $encryptor = $aes.CreateEncryptor()
    try { $cipher = $encryptor.TransformFinalBlock($Plain, 0, $Plain.Length) }
    finally { $encryptor.Dispose() }

    $body = New-Object byte[] (1 + $aes.IV.Length + $cipher.Length)
    $body[0] = 1
    [System.Array]::Copy($aes.IV, 0, $body, 1, $aes.IV.Length)
    [System.Array]::Copy($cipher, 0, $body, 1 + $aes.IV.Length, $cipher.Length)

    $mac = New-Object System.Security.Cryptography.HMACSHA256(, $macKey)
    try { $tag = $mac.ComputeHash($body) } finally { $mac.Dispose() }

    $sealed = New-Object byte[] ($body.Length + $tag.Length)
    [System.Array]::Copy($body, 0, $sealed, 0, $body.Length)
    [System.Array]::Copy($tag, 0, $sealed, $body.Length, $tag.Length)
    return [Convert]::ToBase64String($sealed)
  }
  finally {
    [System.Array]::Clear($encKey, 0, $encKey.Length)
    [System.Array]::Clear($macKey, 0, $macKey.Length)
    $aes.Dispose()
  }
}

function Unprotect-SebBytes {
  param(
    [Parameter(Mandatory = $true)][string]$Blob,
    [Parameter(Mandatory = $true)][byte[]]$Master
  )
  $sealed = [Convert]::FromBase64String($Blob)
  if ($sealed.Length -lt (1 + 16 + 32 + 16)) {
    throw 'sealed value is too short to be a valid seal'
  }

  $macKey = Get-SebSubKey -Master $Master -Label 'seb-mac-v1'
  $encKey = Get-SebSubKey -Master $Master -Label 'seb-enc-v1'
  $aes = [System.Security.Cryptography.Aes]::Create()
  try {
    $bodyLength = $sealed.Length - 32
    $body = New-Object byte[] $bodyLength
    [System.Array]::Copy($sealed, 0, $body, 0, $bodyLength)
    $tag = New-Object byte[] 32
    [System.Array]::Copy($sealed, $bodyLength, $tag, 0, 32)

    # Authenticate BEFORE decrypting. Decrypting first and checking after leaks a
    # padding oracle, and returns attacker-chosen bytes on the paths that forget.
    $mac = New-Object System.Security.Cryptography.HMACSHA256(, $macKey)
    try { $expected = $mac.ComputeHash($body) } finally { $mac.Dispose() }
    if (-not (Test-SebFixedTimeEqual $expected $tag)) {
      throw 'sealed value failed its integrity check - it was truncated, corrupted or tampered with'
    }
    if ($body[0] -ne 1) { throw ('unsupported seal version {0}' -f $body[0]) }

    $iv = New-Object byte[] 16
    [System.Array]::Copy($body, 1, $iv, 0, 16)
    $cipherLength = $bodyLength - 17
    $cipher = New-Object byte[] $cipherLength
    [System.Array]::Copy($body, 17, $cipher, 0, $cipherLength)

    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $encKey
    $aes.IV = $iv
    $decryptor = $aes.CreateDecryptor()
    try { return $decryptor.TransformFinalBlock($cipher, 0, $cipher.Length) }
    finally { $decryptor.Dispose() }
  }
  finally {
    [System.Array]::Clear($macKey, 0, $macKey.Length)
    [System.Array]::Clear($encKey, 0, $encKey.Length)
    $aes.Dispose()
  }
}

# String forms exist so the round-trip is directly testable. The live credential
# path never uses them - it goes SecureString to SecureString.
function Protect-SebString {
  param([Parameter(Mandatory = $true)][string]$Plain, [Parameter(Mandatory = $true)][byte[]]$Master)
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Plain)
  try { return Protect-SebBytes -Plain $bytes -Master $Master }
  finally { [System.Array]::Clear($bytes, 0, $bytes.Length) }
}

function Unprotect-SebString {
  param([Parameter(Mandatory = $true)][string]$Blob, [Parameter(Mandatory = $true)][byte[]]$Master)
  $bytes = Unprotect-SebBytes -Blob $Blob -Master $Master
  try { return [System.Text.Encoding]::UTF8.GetString($bytes) }
  finally { [System.Array]::Clear($bytes, 0, $bytes.Length) }
}

function ConvertFrom-SebSecureToPlain {
  # SecureString -> plain text for the encryption CLI. The unmanaged BSTR that holds the secret is
  # always zeroed and freed. The managed string it returns is not scrubbable (inherent to in-box PBKDF2).
  param([Parameter(Mandatory = $true)][System.Security.SecureString]$Secret)
  $bstr = [IntPtr]::Zero
  try {
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)
    return [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
  }
  finally {
    if ($bstr -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  }
}

function Protect-SebSecureString {
  param(
    [Parameter(Mandatory = $true)][System.Security.SecureString]$Secret,
    [Parameter(Mandatory = $true)][byte[]]$Master
  )
  $bstr = [IntPtr]::Zero
  $chars = $null
  $bytes = $null
  try {
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secret)
    $length = [System.Runtime.InteropServices.Marshal]::ReadInt32($bstr, -4) / 2
    $chars = New-Object char[] $length
    for ($i = 0; $i -lt $length; $i++) {
      $chars[$i] = [char][System.Runtime.InteropServices.Marshal]::ReadInt16($bstr, $i * 2)
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($chars)
    return Protect-SebBytes -Plain $bytes -Master $Master
  }
  finally {
    if ($null -ne $chars) { [System.Array]::Clear($chars, 0, $chars.Length) }
    if ($null -ne $bytes) { [System.Array]::Clear($bytes, 0, $bytes.Length) }
    if ($bstr -ne [IntPtr]::Zero) { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  }
}

function Unprotect-SebSecureString {
  param(
    [Parameter(Mandatory = $true)][string]$Blob,
    [Parameter(Mandatory = $true)][byte[]]$Master
  )
  $bytes = Unprotect-SebBytes -Blob $Blob -Master $Master
  $chars = $null
  try {
    $chars = [System.Text.Encoding]::UTF8.GetChars($bytes)
    $secure = New-Object System.Security.SecureString
    foreach ($char in $chars) { $secure.AppendChar($char) }
    $secure.MakeReadOnly()
    return $secure
  }
  finally {
    if ($null -ne $chars) { [System.Array]::Clear($chars, 0, $chars.Length) }
    [System.Array]::Clear($bytes, 0, $bytes.Length)
  }
}

# =====================================================================
# Backup encryption. SQL Express cannot encrypt a backup itself, so the file is
# encrypted after SQL writes it: compress -> encrypt -> copy.
#
# File layout v1 "SEBENC01" (8) | key id (16 ASCII hex) | IV (16) | AES-256-CBC
# ciphertext | HMAC-SHA256 (32) over everything before it. v2 "SEBENC02" inserts
# ctxLen (uint16 BE) | ctx right after the IV (the MAC covers it too). Encrypt-then-MAC with
# separate keys derived from the data key, the same construction as the credential
# seal. Streamed, pure .NET - no Add-Type, which application control can block.
# =====================================================================

$script:SebEncMagic = 'SEBENC01'
$script:SebEncMagicV2 = 'SEBENC02'   # v1 plus an authenticated context block (ctxLen uint16 BE | ctx) before the ciphertext
$script:SebEncHeaderLength = 40   # magic 8 + key id 16 + IV 16

# The platform floor. Two members the encryption stands on first shipped in .NET Framework
# 4.7.2: CryptoStream's leaveOpen constructor (Protect-/Unprotect-SebFile) and
# Rfc2898DeriveBytes' HashAlgorithmName constructor (Get-SebPassphraseKek). The rest of this
# tool needs only 4.x, so a host can run all of it and still lack them - and the first sign
# would be a constructor-not-found error in the middle of a restore, after the key was typed. Every
# path that touches encryption therefore asks Assert-SebDotNet first; a host that never turns
# encryption on is never asked. 461808 is the lowest Release 4.7.2 writes to NDP\v4\Full (461814 on some OS builds; the -ge test admits both).
$script:SebMinDotNetRelease = 461808

# The Release DWORD under NDP\v4\Full, or $null when the key or the value is not there.
function Get-SebDotNetRelease {
  try { return (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name 'Release' -ErrorAction Stop).Release }
  catch { return $null }
}

# The reader is injected so the suite can put a host on either side of the floor.
function Assert-SebDotNet {
  param([scriptblock]$ReleaseReader)
  if (-not $ReleaseReader) { $ReleaseReader = { Get-SebDotNetRelease } }
  $release = & $ReleaseReader
  if ($null -ne $release -and [int]$release -ge $script:SebMinDotNetRelease) { return }
  $found = 'none'
  if ($null -ne $release) { $found = [string]$release }
  throw ('encryption needs .NET Framework 4.7.2 or later (found Release={0}); install it before setting up or restoring encrypted backups' -f $found)
}

# The first 8 bytes of SHA-256 of the key, in hex: names a key in every file header, so
# the right one is found in the keyring instead of guessed.
function Get-SebKeyId {
  param([byte[]]$Key)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try { $h = $sha.ComputeHash($Key) } finally { $sha.Dispose() }
  return (($h[0..7] | ForEach-Object { $_.ToString('x2') }) -join '')
}

function New-SebRandomBytes {
  param([int]$Count)
  $b = New-Object byte[] $Count
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($b) } finally { $rng.Dispose() }
  return , $b
}

# HMAC over a byte range of an open stream, in chunks - a 10 GB backup is never in memory.
function Get-SebStreamMac {
  param([System.IO.Stream]$Stream, [long]$Length, [byte[]]$MacKey)
  $mac = New-Object System.Security.Cryptography.HMACSHA256(, $MacKey)
  try {
    $buf = New-Object byte[] 1048576
    [void]$Stream.Seek(0, [System.IO.SeekOrigin]::Begin)
    $left = $Length
    while ($left -gt 0) {
      $want = [int][math]::Min([long]$buf.Length, $left)
      $n = $Stream.Read($buf, 0, $want)
      if ($n -le 0) { throw 'the file ended early' }
      [void]$mac.TransformBlock($buf, 0, $n, $null, 0)
      $left -= $n
    }
    [void]$mac.TransformFinalBlock((New-Object byte[] 0), 0, 0)
    return , $mac.Hash
  }
  finally { $mac.Dispose() }
}

# The context a SEBENC02 file carries: where the backup was taken (host, instance, database),
# its plain file name and the hash of its sidecar. It sits inside the MAC, so a backup that is
# relocated, substituted or renamed fails verification instead of restoring quietly.
function Get-SebEncContextLine {
  param([hashtable]$Ctx)
  $vals = @()
  foreach ($k in @('Host', 'Instance', 'Db', 'PlainName', 'SidecarHash')) {
    $v = [string]$Ctx[$k]
    if ($v.Contains('|') -or $v.Contains("`r") -or $v.Contains("`n")) { throw ('encryption context field {0} may not contain a pipe or a line break' -f $k) }
    $vals += $v
  }
  return ('seb-ctx-v1|' + ($vals -join '|'))
}

function ConvertFrom-SebEncContextLine {
  param([string]$Line)
  $f = @($Line -split '\|')
  if ($f.Count -ne 6 -or $f[0] -ne 'seb-ctx-v1') { throw 'the encryption context is not a seb-ctx-v1 line with 5 fields' }
  return @{ Host = $f[1]; Instance = $f[2]; Db = $f[3]; PlainName = $f[4]; Sidecar = $f[5] }
}

function Protect-SebFile {
  param([string]$Source, [string]$Destination, [byte[]]$Key, [byte[]]$Context)
  if ($null -eq $Context) { $Context = New-Object byte[] 0 }
  if ($Context.Length -gt 65535) { throw 'the encryption context is longer than 65535 bytes' }
  $encKey = Get-SebSubKey -Master $Key -Label 'seb-file-enc-v1'
  $macKey = Get-SebSubKey -Master $Key -Label 'seb-file-mac-v1'
  $aes = [System.Security.Cryptography.Aes]::Create()
  $in = $null; $out = $null
  try {
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $encKey
    $aes.GenerateIV()
    $in = [System.IO.File]::OpenRead($Source)
    $out = New-Object System.IO.FileStream($Destination, [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $ctxLen = [byte[]]@(([int]($Context.Length -shr 8) -band 255), ([int]($Context.Length -band 255)))   # uint16 big-endian
    $header = [byte[]]([System.Text.Encoding]::ASCII.GetBytes($script:SebEncMagicV2 + (Get-SebKeyId $Key)) + $aes.IV + $ctxLen + $Context)
    $out.Write($header, 0, $header.Length)
    $cs = New-Object System.Security.Cryptography.CryptoStream($out, $aes.CreateEncryptor(), [System.Security.Cryptography.CryptoStreamMode]::Write, $true)
    try { $in.CopyTo($cs, 1048576); $cs.FlushFinalBlock() } finally { $cs.Dispose() }
    # The MAC runs over every byte written so far: magic | keyId | IV | ctxLen | ctx | ciphertext.
    $tag = Get-SebStreamMac -Stream $out -Length $out.Length -MacKey $macKey
    [void]$out.Seek(0, [System.IO.SeekOrigin]::End)
    $out.Write($tag, 0, $tag.Length)
  }
  catch {
    if ($null -ne $out) { $out.Dispose(); $out = $null }
    Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue   # never leave a half-written .enc
    throw
  }
  finally {
    if ($null -ne $in) { $in.Dispose() }
    if ($null -ne $out) { $out.Dispose() }
    [System.Array]::Clear($encKey, 0, $encKey.Length); [System.Array]::Clear($macKey, 0, $macKey.Length)
    $aes.Dispose()
  }
}

# One spelling of a path, for COMPARING two paths only (never for opening a file). Relative paths resolve
# against the PowerShell location; '.', '..', doubled separators, trailing dots and spaces, the \\?\ prefix and
# 8.3 short names (for a path that exists) all fold into the plain form.
function ConvertTo-SebCanonicalPath {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
  $bs = [string][char]92
  $p = $Path.Replace('/', $bs)
  if ($p.StartsWith($bs + $bs + '?' + $bs)) {
    $p = $p.Substring(4)
    if ($p.StartsWith('UNC' + $bs, [System.StringComparison]::OrdinalIgnoreCase)) { $p = $bs + $bs + $p.Substring(4) }
  }
  # Windows ignores trailing dots and spaces on a path segment ('.' and '..' are not such segments).
  $p = (@($p.Split([char]92) | ForEach-Object { if ($_ -eq '.' -or $_ -eq '..') { $_ } else { $_.TrimEnd([char[]]@('.', ' ')) } })) -join $bs
  try { $p = [System.IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p)) } catch { }
  return $p.TrimEnd([char]92)
}

# The canonical form(s) of a path: as written, plus the folder behind it when it is a UNC to this host.
# Both are kept because the share may be named one way and a file listed the other.
function Get-SebPathForms {
  param([string]$Path)
  $plain = ConvertTo-SebCanonicalPath $Path
  if ($plain -eq '') { return @() }
  $forms = @($plain)
  $local = ConvertTo-SebCanonicalPath ([string](Resolve-SebLocalShare -Root $plain))
  if ($local -ne '' -and $local -ne $plain) { $forms += $local }
  return $forms
}

# True when the path lies under the effective share root (whether or not it is in a valid slot).
function Test-SebPathUnderShare {
  param([string]$Path, [string]$SharePath)
  $bs = [string][char]92
  foreach ($p in @(Get-SebPathForms $Path)) {
    foreach ($root in @(Get-SebPathForms $SharePath)) {
      if ($p.StartsWith($root + $bs, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
  }
  return $false
}

# The slot a backup file sits in, read from its PATH: only a file at exactly
# <SharePath>\<host>\<instance>\<database>\<hourly|daily|diff|log>\<file> has one. Anchored under the
# given share and a valid KIND folder - never a walk up from the file, which a deep or spoofed path could
# steer. Anything else (a lone file, another layout) has no slot and returns $null. Both sides are compared
# in canonical form, so an oddly spelled share path cannot switch the check off.
function Resolve-SebExpectedFromPath {
  param([string]$Path, [string]$SharePath)
  if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($SharePath)) { return $null }
  $bs = [string][char]92
  foreach ($p in @(Get-SebPathForms $Path)) {
    foreach ($root in @(Get-SebPathForms $SharePath)) {
      if (-not $p.StartsWith($root + $bs, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
      $segs = @($p.Substring($root.Length + 1).Split([char]92))
      if ($segs.Count -ne 5) { continue }
      if (@('hourly', 'daily', 'diff', 'log') -notcontains $segs[3].ToLowerInvariant()) { continue }
      return @{ Host = $segs[0]; Instance = $segs[1]; Db = $segs[2] }
    }
  }
  return $null
}

# Compare an authenticated SEBENC02 context with what is actually in front of us; throw on any mismatch.
# Called only after the MAC has verified, so the context can be believed. $Expected is the slot the file
# sits in (Host/Instance/Db) or $null when it has none (a lone file) - the name and the sidecar are
# checked either way.
function Assert-SebEncContext {
  param([string]$Source, [byte[]]$ContextBytes, [hashtable]$Expected, [switch]$Quiet)
  $leaf = Split-Path -Leaf $Source
  $ctx = $null
  try { $ctx = ConvertFrom-SebEncContextLine -Line ([System.Text.Encoding]::UTF8.GetString($ContextBytes)) }
  catch { throw ('{0} carries no readable backup context ({1}) and was not restored' -f $leaf, $_.Exception.Message) }
  if ($null -ne $Expected) {
    foreach ($k in @('Host', 'Instance', 'Db')) {
      # Ordinal: -ine is culture-sensitive (sharp-s equals ss, a soft hyphen is ignored).
      if ($Expected.ContainsKey($k) -and -not [string]::Equals([string]$ctx[$k], [string]$Expected[$k], [System.StringComparison]::OrdinalIgnoreCase)) {
        throw ('{0} was taken from {1} {2} but sits in {3} {4} - it was moved or substituted, and was not restored' -f $leaf, $k, $ctx[$k], $k, $Expected[$k])
      }
    }
  }
  elseif (-not $Quiet) {
    Write-SebLog ('{0}: positional binding not verified (the file is not in the share layout); checking its name and sidecar only' -f $leaf) 'WARN'
  }
  $plain = $leaf
  if ($plain -like '*.enc') { $plain = $plain.Substring(0, $plain.Length - 4) }
  if ($plain -like '*.zip') { $plain = $plain.Substring(0, $plain.Length - 4) }
  if (-not [string]::Equals($plain, [string]$ctx.PlainName, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw ('{0} was written as {1} but has been renamed - it was not restored' -f $leaf, $ctx.PlainName)
  }
  if ($ctx.Sidecar -ne '-') {
    $meta = Get-SebSidecarName $Source
    if (-not (Test-Path -LiteralPath $meta -PathType Leaf)) {
      throw ('{0} is bound to a sidecar ({1}) that is missing - it was not restored' -f $leaf, (Split-Path -Leaf $meta))
    }
    $actual = Get-SebSha256Hex ([System.IO.File]::ReadAllBytes($meta))
    if ($actual -cne ([string]$ctx.Sidecar).ToLowerInvariant()) {
      throw ('{0}: its sidecar does not match the one it was written with - it was not restored' -f $leaf)
    }
  }
}

# The key id an encrypted file was written with, or '' for a file that is not one.
function Get-SebEncryptedKeyId {
  param([string]$Path)
  $fs = [System.IO.File]::OpenRead($Path)
  try {
    if ($fs.Length -lt ($script:SebEncHeaderLength + 32)) { return '' }
    $h = New-Object byte[] 24
    [void]$fs.Read($h, 0, 24)
    $text = [System.Text.Encoding]::ASCII.GetString($h)
    $magic = $text.Substring(0, 8)
    if ($magic -ceq $script:SebEncMagic) { }
    elseif ($magic -ceq $script:SebEncMagicV2) { if ($fs.Length -lt ($script:SebEncHeaderLength + 2 + 32)) { return '' } }
    else { return '' }
    return $text.Substring(8)
  }
  finally { $fs.Dispose() }
}

# Verify the whole file, THEN decrypt: a tampered or truncated backup is refused before a
# byte of it reaches RESTORE. Keyring is { keyId = [byte[]] }.
# -VerifyOnly stops after the MAC and the context check: nothing is decrypted and no file is written (the
# restore pre-checks every file of a chain this way before the first RESTORE).
function Unprotect-SebFile {
  param([string]$Source, [string]$Destination, [hashtable]$Keyring, [hashtable]$Expected = $null, [switch]$SkipContextCheck, [switch]$VerifyOnly)
  $keyId = Get-SebEncryptedKeyId -Path $Source
  if ($keyId -eq '') { throw ('{0} is not an encrypted backup (or is damaged beyond reading its header)' -f (Split-Path -Leaf $Source)) }
  if ($null -eq $Keyring -or -not $Keyring.ContainsKey($keyId)) {
    throw ('{0} was encrypted with key {1}, which this server does not have. On a rebuilt server, run -ImportEncryptionKey with the passphrase or the recovery key.' -f (Split-Path -Leaf $Source), $keyId)
  }
  $key = $Keyring[$keyId]
  $encKey = Get-SebSubKey -Master $key -Label 'seb-file-enc-v1'
  $macKey = Get-SebSubKey -Master $key -Label 'seb-file-mac-v1'
  $aes = [System.Security.Cryptography.Aes]::Create()
  $in = $null; $out = $null
  try {
    $in = [System.IO.File]::OpenRead($Source)
    $bodyLength = $in.Length - 32
    $macCalc = Get-SebStreamMac -Stream $in -Length $bodyLength -MacKey $macKey
    $tag = New-Object byte[] 32
    [void]$in.Seek($bodyLength, [System.IO.SeekOrigin]::Begin)
    [void]$in.Read($tag, 0, 32)
    if (-not (Test-SebFixedTimeEqual -Left $macCalc -Right $tag)) {
      throw ('{0} failed its integrity check - it has been altered or damaged, and was not restored' -f (Split-Path -Leaf $Source))
    }
    # Only now, with the MAC verified, is the layout trusted: v1 ciphertext starts at 40; v2 has
    # ctxLen (uint16 BE) at 40 and the ciphertext after the context. The context is not compared
    # to anything here - it only has to be authentic; the caller decides what it must say.
    $mg = New-Object byte[] 8
    [void]$in.Seek(0, [System.IO.SeekOrigin]::Begin)
    [void]$in.Read($mg, 0, 8)
    $cipherStart = $script:SebEncHeaderLength
    if ([System.Text.Encoding]::ASCII.GetString($mg) -ceq $script:SebEncMagicV2) {
      $cl = New-Object byte[] 2
      [void]$in.Seek($script:SebEncHeaderLength, [System.IO.SeekOrigin]::Begin)
      [void]$in.Read($cl, 0, 2)
      $cipherStart = $script:SebEncHeaderLength + 2 + (([int]$cl[0] -shl 8) -bor [int]$cl[1])
      if ($cipherStart -gt $bodyLength) { throw ('{0} has a malformed context block' -f (Split-Path -Leaf $Source)) }
      # The MAC has passed, so the context is authentic - and only now is it compared with where this
      # file actually is. Every refusal here happens before the output file is opened.
      if (-not $SkipContextCheck) {
        $ctxReadLen = $cipherStart - $script:SebEncHeaderLength - 2
        if ($ctxReadLen -gt 0) {
          $ctxBytes = New-Object byte[] $ctxReadLen
          [void]$in.Read($ctxBytes, 0, $ctxBytes.Length)   # the stream is already positioned just after ctxLen
          Assert-SebEncContext -Source $Source -ContextBytes $ctxBytes -Expected $Expected -Quiet:$VerifyOnly
        }
        elseif (-not $VerifyOnly) {
          # An empty context (ctxLen 0) is a v2 file written before context binding was wired in. There is
          # nothing to check, and the length is MAC-covered so it cannot be forged down to zero. Restore it,
          # but say the binding was not verified - the same footing as a lone file with no slot.
          Write-SebLog ('{0}: no authenticated context to verify (written before context binding) - restored without a slot, name or sidecar check' -f (Split-Path -Leaf $Source)) 'WARN'
        }
      }
    }
    if ($VerifyOnly) { return }
    $iv = New-Object byte[] 16
    [void]$in.Seek(24, [System.IO.SeekOrigin]::Begin)
    [void]$in.Read($iv, 0, 16)
    $aes.KeySize = 256
    $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key = $encKey
    $aes.IV = $iv
    $out = New-Object System.IO.FileStream($Destination, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $cs = New-Object System.Security.Cryptography.CryptoStream($out, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Write, $true)
    try {
      $buf = New-Object byte[] 1048576
      [void]$in.Seek($cipherStart, [System.IO.SeekOrigin]::Begin)
      $left = $bodyLength - $cipherStart
      while ($left -gt 0) {
        $n = $in.Read($buf, 0, [int][math]::Min([long]$buf.Length, $left))
        if ($n -le 0) { throw 'the file ended early' }
        $cs.Write($buf, 0, $n)
        $left -= $n
      }
      $cs.FlushFinalBlock()
    }
    finally { $cs.Dispose() }
  }
  catch {
    if ($null -ne $out) { $out.Dispose(); $out = $null }
    if (-not $VerifyOnly) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }
    throw
  }
  finally {
    if ($null -ne $in) { $in.Dispose() }
    if ($null -ne $out) { $out.Dispose() }
    [System.Array]::Clear($encKey, 0, $encKey.Length); [System.Array]::Clear($macKey, 0, $macKey.Length)
    $aes.Dispose()
  }
}

# ---- keys: recovery key, escrow, keyring --------------------------------------------

# 32 random bytes as 64 hex characters in groups of 8 - long, but it is typed once in a
# disaster, and hex survives being read aloud, printed, and retyped.
function Format-SebRecoveryKey {
  param([byte[]]$Bytes)
  $hex = (($Bytes | ForEach-Object { $_.ToString('X2') }) -join '')
  return ((0..7 | ForEach-Object { $hex.Substring($_ * 8, 8) }) -join '-')
}

function ConvertFrom-SebRecoveryKey {
  param([string]$Text)
  $hex = ($Text -replace '[\s-]', '').ToUpperInvariant()
  if ($hex -notmatch '^[0-9A-F]{64}$') { throw 'a recovery key is 64 hexadecimal characters (dashes and spaces are ignored)' }
  $b = New-Object byte[] 32
  for ($i = 0; $i -lt 32; $i++) { $b[$i] = [Convert]::ToByte($hex.Substring($i * 2, 2), 16) }
  return , $b
}

# The most PBKDF2 rounds an escrow may ask for; new escrows use 600,000. The count is read back from a
# file on the share, so it is untrusted: Open-SebEscrow refuses anything above this BEFORE deriving. Kept
# near ~4x the default (not 10M+, which is ~1 minute of CPU per attempt on a slow box) to bound the
# denial-of-service a tampered count can cause while still allowing a deliberately raised cost.
$script:SebEscrowMaxIterations = 2500000

# -NormalizeNfc: one visible passphrase can be typed as different code points (an accented letter as one
# character, or as a base letter plus a combining mark) and those derive different keys. Version 2
# escrows normalize to FormC before deriving; Version 1 escrows were derived as typed, so they are
# opened without it.
function Get-SebPassphraseKek {
  param([string]$Passphrase, [byte[]]$Salt, [int]$Iterations, [switch]$NormalizeNfc)
  if ($NormalizeNfc) { $Passphrase = $Passphrase.Normalize([System.Text.NormalizationForm]::FormC) }
  $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Passphrase, $Salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
  try { return , $kdf.GetBytes(32) } finally { $kdf.Dispose() }
}

# The recovery key is 256 random bits already - no stretching needed, only separation
# from every other use of those bits.
function Get-SebRecoveryKek {
  param([byte[]]$RecoveryKey)
  return , (Get-SebSubKey -Master $RecoveryKey -Label 'seb-recovery-kek-v1')
}

# The passphrases attackers try first. One of these is a match when it is the WHOLE passphrase, with or
# without digits and separators (- _ . and space) before and after it ('Password1234', '2024-backup'), and
# in its usual symbol disguise (below) - never when it is merely a part of a longer one:
# 'my-nightly-backup-vault-7xQ' is a good passphrase. Lower case; matched without regard to case.
$script:SebPassphraseBlocklist = @(
  'password', 'passw0rd', 'qwerty', 'letmein', 'admin', 'welcome', 'iloveyou', 'changeme', '123456', 'abc123',
  'sqlserver', 'sqlexpress', 'backup', 'database'
)

# The symbols that stand in for a letter in the usual disguises of a common password: p@ssword, pa$$word,
# adm!n. They are folded to that letter before the blocklist match, so a disguised base is the same
# password. Digits (0 for o, 3 for e, ...) are deliberately NOT folded: the blocklist already carries the
# digit forms that matter (passw0rd, 123456, abc123), a digit at either end is ignored anyway, and folding
# every digit as well would only risk refusing a passphrase that merely contains one.
$script:SebPassphraseSymbolFold = @(@('@', 'a'), @('$', 's'), @('!', 'i'))

# True when every character is the next one up - or every one the next one down - in the digits 0-9 or in
# the letters a-z (case ignored), wrapping at the end: 9 then 0, z then a. So 123456789012, which runs on
# past 9 to 0, 1, 2, is a run just as abcdefghijkl is.
function Test-SebCharacterRun {
  param([string]$Text)
  $lower = $Text.ToLowerInvariant()
  foreach ($alphabet in @('0123456789', 'abcdefghijklmnopqrstuvwxyz')) {
    $n = $alphabet.Length
    $at = New-Object System.Collections.Generic.List[int]
    foreach ($c in $lower.ToCharArray()) {
      $i = $alphabet.IndexOf($c)
      if ($i -lt 0) { break }
      $at.Add($i)
    }
    if ($at.Count -ne $lower.Length -or $at.Count -lt 2) { continue }
    $up = $true; $down = $true
    for ($k = 1; $k -lt $at.Count; $k++) {
      $step = ($at[$k] - $at[$k - 1] + $n) % $n
      if ($step -ne 1) { $up = $false }
      if ($step -ne ($n - 1)) { $down = $false }
    }
    if ($up -or $down) { return $true }
  }
  return $false
}

# Refuses the passphrases that are guessed first; it asks for no mix of character classes, which only
# breeds 'Password1!'. Every rule is measured on the NFC form, because that is what the key derivation
# hashes (a Version 2 escrow normalizes before deriving): a letter typed as a base plus a combining mark is
# two UTF-16 units but one character once composed, and the gate must count what the derivation sees.
#   - at least 12 characters, and at least 6 different ones (so one character repeated is refused too);
#   - not a straight run that covers the whole passphrase (Test-SebCharacterRun);
#   - not a blocklisted base: digits and separators around it are ignored, and a symbol standing in for
#     a letter (@ $ !) counts as that letter (the two lists above);
#   - not dominated by the host name or the instance name: one of them, counted in all its occurrences,
#     making up MORE THAN HALF of the passphrase. Both are in the share's folder names and in the escrow
#     itself, so anyone who can read the share has them. A name that is merely a part of a longer
#     passphrase is no reason to refuse it.
# A refusal says which rule fired and never repeats the passphrase.
function Test-SebPassphrase {
  param([string]$Passphrase, [string]$HostName = '', [string]$InstanceLabel = '')
  $text = ''
  if (-not [string]::IsNullOrEmpty($Passphrase)) {
    try { $text = $Passphrase.Normalize([System.Text.NormalizationForm]::FormC) }
    catch { throw 'the passphrase contains a character that is not valid text (half of a surrogate pair) - retype it' }
  }
  if ($text.Length -lt 12) { throw 'the passphrase must be at least 12 characters - it is all that protects the key copy on the share' }
  $seen = New-Object 'System.Collections.Generic.HashSet[char]'
  foreach ($c in $text.ToCharArray()) { [void]$seen.Add($c) }
  if ($seen.Count -lt 6) { throw 'the passphrase repeats too few different characters - it needs at least 6 different ones (a few unrelated words strung together is easy to remember and hard to guess)' }
  if (Test-SebCharacterRun $text) { throw 'the passphrase is a straight run of consecutive characters (like 123456 or abcdef), which is among the first things anyone tries - use a few unrelated words instead' }
  $lower = $text.ToLowerInvariant()
  # The blocklist is matched on the symbol-folded form, built from the NFC text like every other rule. It
  # differs from $lower only where a symbol stood in for a letter and no list entry holds a symbol, so it
  # matches everything the plain form would, and the host screen below keeps the form as typed.
  $folded = $lower
  foreach ($pair in $script:SebPassphraseSymbolFold) { $folded = $folded.Replace($pair[0], $pair[1]) }
  $common = ($script:SebPassphraseBlocklist | ForEach-Object { [regex]::Escape($_) }) -join '|'
  # A common base stays common under decoration: digits, separators, OR trailing/leading symbols (! @ # ...).
  # Match on BOTH the symbol-folded form (a symbol standing IN for a letter mid-word: adm!n -> admin) and the
  # raw lower form (a symbol decorating the ends: password123! -> password), with symbols in the strip class
  # so either way the bare base is what is compared. Anchored, so a base merely CONTAINED in a longer
  # passphrase (welcome-to-the-purple-moon) is never refused.
  $edge = '[0-9 ._!@#$%&*+=~-]*'
  $blockRe = '^' + $edge + '(?:' + $common + ')' + $edge + '$'
  if ($folded -match $blockRe -or $lower -match $blockRe) { throw 'the passphrase is a very common password - digits, separators or symbols around it, or @ $ ! standing in for letters, do not change that - use a few unrelated words instead' }
  foreach ($context in @(@('host name', $HostName), @('instance name', $InstanceLabel))) {
    $name = ([string]$context[1]).Trim().ToLowerInvariant()
    if ($name -eq '') { continue }   # an empty needle is an error to String.Replace, and screens nothing
    $covered = $lower.Length - $lower.Replace($name, '').Length
    if ($covered * 2 -gt $lower.Length) { throw ('the passphrase is mostly the {0}, which anyone who can read the share can also see - use something that does not lean on it' -f $context[0]) }
  }
}

# The escrow: the data key wrapped twice, by the passphrase and by the recovery key. It
# holds nothing usable without one of them.
function New-SebEscrow {
  param([byte[]]$DataKey, [string]$Passphrase, [byte[]]$RecoveryKey, [int]$Iterations = 600000, [string]$HostName = $env:COMPUTERNAME, [string]$InstanceLabel = '')
  Test-SebPassphrase $Passphrase -HostName $HostName -InstanceLabel $InstanceLabel
  $salt = New-SebRandomBytes 16
  $pk = Get-SebPassphraseKek -Passphrase $Passphrase -Salt $salt -Iterations $Iterations -NormalizeNfc
  $rk = Get-SebRecoveryKek -RecoveryKey $RecoveryKey
  try {
    return [pscustomobject]@{
      # Version 2: the passphrase was normalized (NFC) before it was stretched. Version 1 used it as typed.
      Version = 2; KeyId = (Get-SebKeyId $DataKey); Kdf = 'PBKDF2-SHA256'; Iterations = $Iterations
      Salt = [Convert]::ToBase64String($salt)
      PassphraseWrapped = (Protect-SebBytes -Plain $DataKey -Master $pk)
      RecoveryWrapped = (Protect-SebBytes -Plain $DataKey -Master $rk)
      CreatedUtc = (Get-Date).ToUniversalTime().ToString('o'); Host = $HostName; Instance = $InstanceLabel
    }
  }
  finally { [System.Array]::Clear($pk, 0, $pk.Length); [System.Array]::Clear($rk, 0, $rk.Length) }
}

# Unwrap with the passphrase OR the recovery key. A wrong one fails the HMAC, never
# yields a wrong key.
function Open-SebEscrow {
  param($Escrow, [string]$Passphrase = '', [string]$RecoveryKey = '')
  if ([string]$Escrow.Kdf -ne 'PBKDF2-SHA256') { throw ('unknown key-derivation {0} in the escrow' -f $Escrow.Kdf) }
  $kek = $null
  $blob = ''
  if ($RecoveryKey -ne '') { $kek = Get-SebRecoveryKek -RecoveryKey (ConvertFrom-SebRecoveryKey $RecoveryKey); $blob = [string]$Escrow.RecoveryWrapped }
  elseif ($Passphrase -ne '') {
    # The escrow is read back from the share, so its iteration count is untrusted: a tampered 2^31-1 would
    # keep the derivation busy for hours (a denial of service - a wrong key still fails the HMAC). Refused
    # here, BEFORE anything is derived. Only this branch uses the count; the recovery key does not, so a
    # damaged count cannot lock that out.
    if ([double]$Escrow.Iterations -gt $script:SebEscrowMaxIterations) {
      throw ('escrow iteration count {0} is outside the accepted range (max {1}) - it may be corrupt or tampered' -f $Escrow.Iterations, $script:SebEscrowMaxIterations)
    }
    # Version 1 derived from the passphrase exactly as typed; Version 2 and later normalize it first.
    $normalize = ($null -ne $Escrow.Version -and [int]$Escrow.Version -ge 2)
    $kek = Get-SebPassphraseKek -Passphrase $Passphrase -Salt ([Convert]::FromBase64String([string]$Escrow.Salt)) -Iterations ([int]$Escrow.Iterations) -NormalizeNfc:$normalize
    $blob = [string]$Escrow.PassphraseWrapped
  }
  else { throw 'give the passphrase or the recovery key' }
  try {
    try { $key = [byte[]](Unprotect-SebBytes -Blob $blob -Master $kek) }
    catch { throw 'that passphrase or recovery key does not open this key' }
    if ((Get-SebKeyId $key) -ne [string]$Escrow.KeyId) { throw 'the unwrapped key does not match the escrow''s key id' }
    return , $key
  }
  finally { [System.Array]::Clear($kek, 0, $kek.Length) }
}

# Import may be handed one credential that could be either kind: a passphrase that happens
# to be 64 hex characters is indistinguishable from a recovery key, and either might carry
# whitespace that is part of it. Try the recovery key first, then the passphrase, before
# giving up - so an ambiguous or edge-whitespace credential still opens a rebuilt server's
# backups rather than being rejected with no second chance.
function Open-SebEscrowEither {
  param($Escrow, [string]$Passphrase = '', [string]$RecoveryKey = '')
  if ($RecoveryKey -ne '') {
    try { $k = [byte[]](Open-SebEscrow -Escrow $Escrow -RecoveryKey $RecoveryKey); return , $k } catch { }
    # The recovery-key shape also fits a 64-hex passphrase; try it as one before failing.
    if ($Passphrase -eq '') {
      try { $k = [byte[]](Open-SebEscrow -Escrow $Escrow -Passphrase $RecoveryKey); return , $k } catch { }
    }
  }
  if ($Passphrase -ne '') { $k = [byte[]](Open-SebEscrow -Escrow $Escrow -Passphrase $Passphrase); return , $k }
  throw 'that passphrase or recovery key does not open this key'
}

function Get-SebKeyringPath { return (Join-Path $script:SebConfigDir 'keyring.dat') }
# One escrow per key, so a rotated-away key stays recoverable for the backups it wrote.
function Get-SebEscrowName { param([string]$KeyId) return ('encryption-key-{0}.json' -f $KeyId) }
function Get-SebEscrowShareDir {
  param($Config)
  return (Join-Path (Join-Path ([string]$Config.SharePath) (Get-SebSafeName $env:COMPUTERNAME)) (Get-SebSafeName ([string]$Config.InstanceName)))
}

# Write an escrow into this server's config folder and lock it to SYSTEM + Administrators, as the
# keyring beside it is. Only this LOCAL copy: the one Sync-SebEscrowToShare puts on the share is meant
# to be readable there (a rebuilt server finds it that way), so it never comes through here. The lock is
# a replaceable scriptblock so the suite can observe that it is applied, and when.
function Write-SebEscrowFile {
  param([object]$Escrow, [string]$Path, [scriptblock]$AclSetter)
  if (-not $AclSetter) { $AclSetter = { param($p) Set-SebSecretAcl $p } }
  Set-Content -LiteralPath $Path -Value ($Escrow | ConvertTo-Json) -Encoding ASCII
  & $AclSetter $Path
}

# Put every local escrow on the share, beside the backups it unlocks, if it is missing or
# different there. Run by the data pass (SYSTEM, which can already write the share) - the
# operator who ran -SetupEncryption may not be able to. Returns whether all are there.
function Sync-SebEscrowToShare {
  param($Config)
  $local = @(Get-ChildItem -LiteralPath $script:SebConfigDir -Filter 'encryption-key-*.json' -File -ErrorAction SilentlyContinue)
  if ($local.Count -eq 0) { return $false }
  $dir = Get-SebEscrowShareDir -Config $Config
  $allThere = $true
  foreach ($f in $local) {
    $dest = Join-Path $dir $f.Name
    try {
      $same = (Test-Path -LiteralPath $dest) -and ((Get-Content -LiteralPath $dest -Raw) -eq (Get-Content -LiteralPath $f.FullName -Raw))
      if (-not $same) {
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        Copy-Item -LiteralPath $f.FullName -Destination $dest -Force
        Write-SebLog ('encryption key escrow {0} copied to the share' -f $f.Name)
      }
    }
    catch { $allThere = $false; Write-SebLog ('could not put the encryption key escrow {0} on the share: {1}' -f $f.Name, $_.Exception.Message) 'WARN' }
  }
  return $allThere
}

# { keyId = [byte[]] } for every key this server can decrypt with, sealed to the machine.
function Read-SebKeyring {
  $path = Get-SebKeyringPath
  $ring = @{}
  if (-not (Test-Path -LiteralPath $path)) { return $ring }
  $master = Get-SebMasterKey
  try {
    $obj = (Unprotect-SebString -Blob ((Get-Content -LiteralPath $path -Raw).Trim()) -Master $master) | ConvertFrom-Json
    foreach ($p in @($obj.PSObject.Properties)) { $ring[$p.Name] = [Convert]::FromBase64String([string]$p.Value) }
  }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  return $ring
}

function Write-SebKeyring {
  param([hashtable]$Keyring)
  $map = [ordered]@{}
  foreach ($k in @($Keyring.Keys | Sort-Object)) { $map[$k] = [Convert]::ToBase64String($Keyring[$k]) }
  $master = Get-SebMasterKey -Create
  try { $blob = Protect-SebString -Plain ($map | ConvertTo-Json -Compress) -Master $master }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  $path = Get-SebKeyringPath
  Set-Content -LiteralPath $path -Value $blob -Encoding ASCII
  Set-SebSecretAcl $path
}

# A config that names no key takes the newest of these (by CreatedUtc) - the key import's rule, and -Setup's
# for keys imported before there was a config. Returns whether it set one. EncryptBackups is not touched.
function Set-SebActiveKeyIfNone {
  param($Config, [object[]]$Escrows = @())
  if ($Config.PSObject.Properties['ActiveKeyId'] -and [string]$Config.ActiveKeyId -ne '') { return $false }
  if (@($Escrows).Count -eq 0) { return $false }
  $newest = @($Escrows | Sort-Object CreatedUtc)[-1]
  Add-Member -InputObject $Config -MemberType NoteProperty -Name 'ActiveKeyId' -Value ([string]$newest.KeyId) -Force
  return $true
}

# The escrows in the config folder whose key this server really holds (it is in the keyring). A server that
# never set up or imported a key has none.
function Get-SebLocalKeyEscrows {
  $files = @(Get-ChildItem -LiteralPath $script:SebConfigDir -Filter 'encryption-key-*.json' -File -ErrorAction SilentlyContinue)
  if ($files.Count -eq 0) { return @() }
  try { $ring = Read-SebKeyring }
  catch {
    Write-SebLog ('there is a key escrow here but the keyring cannot be read ({0}) - run -ImportEncryptionKey again' -f $_.Exception.Message) 'WARN'
    return @()
  }
  $held = @()
  foreach ($f in $files) {
    try {
      $escrow = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
      if ($ring.ContainsKey([string]$escrow.KeyId)) { $held += $escrow }
    }
    catch { Write-SebLog ('ignoring an unreadable key escrow {0}' -f $f.Name) 'WARN' }
  }
  return $held
}

# The key new backups are encrypted with, from config and the keyring - or a clear refusal.
function Get-SebActiveEncryptionKey {
  param($Config)
  $id = ''
  if ($Config.PSObject.Properties['ActiveKeyId']) { $id = [string]$Config.ActiveKeyId }
  if ($id -eq '') { throw 'encryption is on but no key has been set up - run -SetupEncryption' }
  $ring = Read-SebKeyring
  if (-not $ring.ContainsKey($id)) { throw ('encryption is on but key {0} is not in this server''s keyring - run -ImportEncryptionKey' -f $id) }
  return , $ring[$id]
}

# =====================================================================
# S3 Signature Version 4, pure. Hand-rolled because there is no SDK on a bare server and
# must not be one: every byte of the canonical request is tested against AWS's own
# published examples.
# =====================================================================

function Get-SebSha256Hex {
  param([byte[]]$Bytes)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try { $h = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
  return (($h | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-SebHmacBytes {
  param([byte[]]$Key, [string]$Text)
  $mac = New-Object System.Security.Cryptography.HMACSHA256(, $Key)
  try { return , $mac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) } finally { $mac.Dispose() }
}

# RFC 3986 percent-encoding as SigV4 wants it: unreserved characters stay, every other
# UTF-8 byte becomes %XX (uppercase). -KeepSlash for a path, where '/' separates segments.
function ConvertTo-SebUriEncoded {
  param([string]$Text, [switch]$KeepSlash)
  $sb = New-Object System.Text.StringBuilder
  foreach ($b in [System.Text.Encoding]::UTF8.GetBytes($Text)) {
    $c = [char]$b
    if (($b -ge 0x41 -and $b -le 0x5A) -or ($b -ge 0x61 -and $b -le 0x7A) -or ($b -ge 0x30 -and $b -le 0x39) -or $c -eq '-' -or $c -eq '_' -or $c -eq '.' -or $c -eq '~' -or ($KeepSlash -and $c -eq '/')) {
      [void]$sb.Append($c)
    }
    else { [void]$sb.Append('%' + $b.ToString('X2')) }
  }
  return $sb.ToString()
}

# Signs one request. Headers: name -> value (any case; host and x-amz-date must be among
# them). Query: name -> value, unencoded. Path: the object path, unencoded ('/bucket/key').
# Returns the Authorization header value plus the intermediate strings, which the tests
# compare against AWS's examples.
function New-SebSigV4 {
  param([string]$Method, [string]$Path, [hashtable]$Query = @{}, [hashtable]$Headers, [string]$PayloadHash,
        [string]$AccessKey, [string]$SecretKey, [string]$Region, [string]$Service = 's3')
  $canonUri = ConvertTo-SebUriEncoded -Text $Path -KeepSlash
  if ($canonUri -eq '') { $canonUri = '/' }
  $canonQuery = (@($Query.Keys | ForEach-Object { [string]$_ } | Sort-Object -CaseSensitive | ForEach-Object {
        (ConvertTo-SebUriEncoded $_) + '=' + (ConvertTo-SebUriEncoded ([string]$Query[$_]))
      }) -join '&')
  $h = @{}
  foreach ($k in @($Headers.Keys)) { $h[([string]$k).ToLowerInvariant()] = (([string]$Headers[$k]).Trim() -replace '\s+', ' ') }
  $names = @($h.Keys | Sort-Object -CaseSensitive)
  $canonHeaders = (($names | ForEach-Object { $_ + ':' + $h[$_] + "`n" }) -join '')
  $signed = $names -join ';'
  $canonRequest = $Method + "`n" + $canonUri + "`n" + $canonQuery + "`n" + $canonHeaders + "`n" + $signed + "`n" + $PayloadHash
  $amzDate = $h['x-amz-date']
  $date = $amzDate.Substring(0, 8)
  $scope = '{0}/{1}/{2}/aws4_request' -f $date, $Region, $Service
  $stringToSign = "AWS4-HMAC-SHA256`n" + $amzDate + "`n" + $scope + "`n" + (Get-SebSha256Hex ([System.Text.Encoding]::UTF8.GetBytes($canonRequest)))
  $k = Get-SebHmacBytes -Key ([System.Text.Encoding]::UTF8.GetBytes('AWS4' + $SecretKey)) -Text $date
  $k = Get-SebHmacBytes -Key $k -Text $Region
  $k = Get-SebHmacBytes -Key $k -Text $Service
  $k = Get-SebHmacBytes -Key $k -Text 'aws4_request'
  $sig = ((Get-SebHmacBytes -Key $k -Text $stringToSign) | ForEach-Object { $_.ToString('x2') }) -join ''
  return [pscustomobject]@{
    Authorization = ('AWS4-HMAC-SHA256 Credential={0}/{1}, SignedHeaders={2}, Signature={3}' -f $AccessKey, $scope, $signed, $sig)
    Signature = $sig; SignedHeaders = $signed; CanonicalRequest = $canonRequest; StringToSign = $stringToSign
  }
}

# =====================================================================
# S3 client: just the calls the offsite copy needs, over HttpWebRequest, streamed.
# =====================================================================

$script:SebS3PartBytes = 64MB

# The offsite settings with defaults. Virtual-hosted addressing for AWS itself; path style
# for everything else (MinIO, Wasabi, B2 and most S3-compatibles expect or accept it).
function Get-SebOffsiteConfig {
  param($Config)
  $get = { param($n, $d) if ($null -ne $Config -and $Config.PSObject.Properties[$n] -and [string]$Config.$n -ne '') { return $Config.$n }; return $d }
  $endpoint = ([string](& $get 'OffsiteEndpoint' '')).TrimEnd('/')
  $uri = $null
  if ($endpoint -ne '') { [void][System.Uri]::TryCreate($endpoint, [System.UriKind]::Absolute, [ref]$uri) }
  $mode = ([string](& $get 'OffsiteLockMode' 'Compliance'))
  return [pscustomobject]@{
    Enabled   = [bool](& $get 'OffsiteEnabled' $false)
    Endpoint  = $endpoint
    Uri       = $uri
    Region    = [string](& $get 'OffsiteRegion' 'us-east-1')
    Bucket    = [string](& $get 'OffsiteBucket' '')
    Prefix    = ([string](& $get 'OffsitePrefix' 'sqlexpress-backup')).Trim('/')
    LockDays  = [int](& $get 'OffsiteLockDays' 30)
    LockMode  = $(if ($mode -eq 'Governance') { 'GOVERNANCE' } else { 'COMPLIANCE' })
    BacklogHours = [int](& $get 'OffsiteBacklogHours' 24)
    VirtualHosted = ($null -ne $uri -and $uri.Host -like '*.amazonaws.com')
  }
}

function Test-SebOffsiteEndpoint {
  param([string]$Endpoint)
  $u = $null
  if (-not [System.Uri]::TryCreate($Endpoint, [System.UriKind]::Absolute, [ref]$u)) { return $false }
  if ($u.Scheme -eq 'https') { return $true }
  return ($u.Scheme -eq 'http' -and $u.IsLoopback)   # tests only; it never leaves the machine
}

# Where a key lives: the request URI, the Host header, and the unencoded path SigV4 signs.
function Get-SebS3Target {
  param($Offsite, [string]$Key)
  $u = $Offsite.Uri
  $hostHeader = $u.Host
  if (-not $u.IsDefaultPort) { $hostHeader = '{0}:{1}' -f $u.Host, $u.Port }
  $base = $u.AbsolutePath.TrimEnd('/')
  if ($Offsite.VirtualHosted) {
    $hostHeader = $Offsite.Bucket + '.' + $hostHeader
    $path = $base + '/' + $Key
  }
  else { $path = $base + '/' + $Offsite.Bucket + $(if ($Key -ne '') { '/' + $Key } else { '/' }) }
  return [pscustomobject]@{ Host = $hostHeader; Path = $path; Base = ('{0}://{1}' -f $u.Scheme, $hostHeader) }
}

# SHA-256 (hex, for SigV4) and MD5 (base64, for Content-MD5 - Object Lock requires it) of a
# byte range of a file, in one streamed read.
function Get-SebRangeHashes {
  param([string]$Path, [long]$Offset, [long]$Length)
  $sha = [System.Security.Cryptography.SHA256]::Create(); $md5 = [System.Security.Cryptography.MD5]::Create()
  $fs = [System.IO.File]::OpenRead($Path)
  try {
    [void]$fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buf = New-Object byte[] 1048576
    $left = $Length
    while ($left -gt 0) {
      $n = $fs.Read($buf, 0, [int][math]::Min([long]$buf.Length, $left))
      if ($n -le 0) { throw 'the file ended early' }
      [void]$sha.TransformBlock($buf, 0, $n, $null, 0); [void]$md5.TransformBlock($buf, 0, $n, $null, 0)
      $left -= $n
    }
    $empty = New-Object byte[] 0
    [void]$sha.TransformFinalBlock($empty, 0, 0); [void]$md5.TransformFinalBlock($empty, 0, 0)
    return [pscustomobject]@{ Sha256Hex = (($sha.Hash | ForEach-Object { $_.ToString('x2') }) -join ''); Md5Base64 = [Convert]::ToBase64String($md5.Hash); Md5Hex = (($md5.Hash | ForEach-Object { $_.ToString('x2') }) -join '') }
  }
  finally { $fs.Dispose(); $sha.Dispose(); $md5.Dispose() }
}

# One signed request. Body: $BodyBytes, or a file range ($BodyPath/$BodyOffset/$BodyLength)
# streamed without buffering. Returns { Status; Headers; Body }. An S3 error becomes an
# exception carrying S3's own code and message - never the credentials or a signature.
function Invoke-SebS3Request {
  param($Offsite, [hashtable]$Secrets, [string]$Method, [string]$Key = '', [hashtable]$Query = @{}, [hashtable]$Headers = @{},
        [byte[]]$BodyBytes, [string]$BodyPath, [long]$BodyOffset = 0, [long]$BodyLength = -1, [string]$PayloadHash = '', [string]$OutFile)
  Set-SebTls12
  $target = Get-SebS3Target -Offsite $Offsite -Key $Key
  $amzDate = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ', [System.Globalization.CultureInfo]::InvariantCulture)
  if ($PayloadHash -eq '') {
    if ($null -ne $BodyBytes) { $PayloadHash = Get-SebSha256Hex $BodyBytes } else { $PayloadHash = Get-SebSha256Hex (New-Object byte[] 0) }
  }
  $sign = @{ host = $target.Host; 'x-amz-date' = $amzDate; 'x-amz-content-sha256' = $PayloadHash }
  foreach ($k in @($Headers.Keys)) { $sign[([string]$k).ToLowerInvariant()] = [string]$Headers[$k] }
  $sig = New-SebSigV4 -Method $Method -Path $target.Path -Query $Query -Headers $sign -PayloadHash $PayloadHash `
    -AccessKey ([string]$Secrets['AccessKeyId']) -SecretKey ([string]$Secrets['SecretAccessKey']) -Region $Offsite.Region
  $qs = (@($Query.Keys | Sort-Object -CaseSensitive | ForEach-Object { (ConvertTo-SebUriEncoded $_) + '=' + (ConvertTo-SebUriEncoded ([string]$Query[$_])) }) -join '&')
  $url = $target.Base + (ConvertTo-SebUriEncoded -Text $target.Path -KeepSlash) + $(if ($qs -ne '') { '?' + $qs } else { '' })
  $req = [System.Net.HttpWebRequest]::Create($url)
  $req.Method = $Method
  $req.Timeout = 600000; $req.ReadWriteTimeout = 600000
  $req.AllowWriteStreamBuffering = $false
  if ($target.Host -ne $req.Host) { $req.Host = $target.Host }
  $req.Headers['x-amz-date'] = $amzDate
  $req.Headers['x-amz-content-sha256'] = $PayloadHash
  $req.Headers['Authorization'] = $sig.Authorization
  foreach ($k in @($Headers.Keys)) {
    if ([string]$k -ieq 'content-type') { $req.ContentType = [string]$Headers[$k] } else { $req.Headers[[string]$k] = [string]$Headers[$k] }
  }
  if ($null -ne $BodyBytes -or $BodyPath) {
    $len = $(if ($null -ne $BodyBytes) { [long]$BodyBytes.Length } else { $BodyLength })
    $req.ContentLength = $len
    $rs = $req.GetRequestStream()
    try {
      if ($null -ne $BodyBytes) { $rs.Write($BodyBytes, 0, $BodyBytes.Length) }
      else {
        $fs = [System.IO.File]::OpenRead($BodyPath)
        try {
          [void]$fs.Seek($BodyOffset, [System.IO.SeekOrigin]::Begin)
          $buf = New-Object byte[] 1048576
          $left = $len
          while ($left -gt 0) { $n = $fs.Read($buf, 0, [int][math]::Min([long]$buf.Length, $left)); if ($n -le 0) { throw 'the file ended early' }; $rs.Write($buf, 0, $n); $left -= $n }
        }
        finally { $fs.Dispose() }
      }
    }
    finally { $rs.Dispose() }
  }
  elseif ($Method -eq 'PUT' -or $Method -eq 'POST') { $req.ContentLength = 0 }
  $resp = $null
  try { $resp = $req.GetResponse() }
  catch [System.Net.WebException] {
    $er = $_.Exception.Response
    if ($null -eq $er) { throw ('offsite storage unreachable: {0}' -f $_.Exception.Message) }
    $text = ''
    try { $sr = New-Object System.IO.StreamReader($er.GetResponseStream()); $text = $sr.ReadToEnd(); $sr.Dispose() } catch { }
    $code = [int]$er.StatusCode
    $er.Dispose()
    $s3Code = ''; $s3Msg = ''
    if ($text -match '<Code>([^<]*)</Code>') { $s3Code = $Matches[1] }
    if ($text -match '<Message>([^<]*)</Message>') { $s3Msg = $Matches[1] }
    if ($Method -eq 'HEAD' -and $code -eq 404) { return [pscustomobject]@{ Status = 404; Headers = @{}; Body = '' } }
    throw ('offsite storage refused {0} {1}: HTTP {2} {3} {4}' -f $Method, $Key, $code, $s3Code, $s3Msg).Trim()
  }
  try {
    $hdrs = @{}
    foreach ($n in $resp.Headers.AllKeys) { $hdrs[$n.ToLowerInvariant()] = $resp.Headers[$n] }
    $body = ''
    $stream = $resp.GetResponseStream()
    try {
      if ($OutFile) { $out = [System.IO.File]::Create($OutFile); try { $stream.CopyTo($out, 1048576) } finally { $out.Dispose() } }
      else { $sr = New-Object System.IO.StreamReader($stream); $body = $sr.ReadToEnd(); $sr.Dispose() }
    }
    finally { $stream.Dispose() }
    return [pscustomobject]@{ Status = [int]$resp.StatusCode; Headers = $hdrs; Body = $body }
  }
  finally { $resp.Dispose() }
}

function Get-SebLockHeaders {
  param([string]$Mode, [datetime]$RetainUntilUtc)
  return @{ 'x-amz-object-lock-mode' = $Mode; 'x-amz-object-lock-retain-until-date' = $RetainUntilUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }
}

# Pure. The object came back locked as asked: same mode, retained at least until the date
# requested (to the second, allowing the store to round up).
function Test-SebOffsiteLock {
  param([hashtable]$Headers, [string]$Mode, [datetime]$RetainUntilUtc)
  $got = [string]$Headers['x-amz-object-lock-mode']
  if ($got -ine $Mode) { return $false }
  $until = ConvertFrom-SebUtc ([string]$Headers['x-amz-object-lock-retain-until-date'])
  if ($null -eq $until) { return $false }
  return ($until -ge $RetainUntilUtc.AddSeconds(-1))
}

# Pure. How a file of Size bytes goes up: one PUT, or multipart parts of PartBytes.
function Get-SebUploadPlan {
  param([long]$Size, [long]$PartBytes = $script:SebS3PartBytes)
  if ($Size -le $PartBytes) { return [pscustomobject]@{ Multipart = $false; Parts = @() } }
  $parts = New-Object System.Collections.ArrayList
  $offset = [long]0; $n = 1
  while ($offset -lt $Size) {
    $len = [long][math]::Min($PartBytes, $Size - $offset)
    [void]$parts.Add([pscustomobject]@{ Number = $n; Offset = $offset; Length = $len })
    $offset += $len; $n++
  }
  return [pscustomobject]@{ Multipart = $true; Parts = @($parts.ToArray()) }
}

# Upload one file under Key, locked until RetainUntilUtc, then read the lock back. A bucket
# without Object Lock refuses the locked PUT, so misconfiguration is loud, never an
# unlocked copy that merely looks fine.
function Send-SebOffsiteObject {
  param($Offsite, [hashtable]$Secrets, [string]$Key, [string]$Path, [datetime]$RetainUntilUtc)
  $size = (Get-Item -LiteralPath $Path).Length
  $lock = Get-SebLockHeaders -Mode $Offsite.LockMode -RetainUntilUtc $RetainUntilUtc
  $plan = Get-SebUploadPlan -Size $size
  $etag = ''
  if (-not $plan.Multipart) {
    $h = Get-SebRangeHashes -Path $Path -Offset 0 -Length $size
    $headers = @{ 'Content-MD5' = $h.Md5Base64 } + $lock
    $r = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'PUT' -Key $Key -Headers $headers -BodyPath $Path -BodyLength $size -PayloadHash $h.Sha256Hex
    $etag = ([string]$r.Headers['etag']).Trim('"')
    if ($etag -ne '' -and $etag -ine $h.Md5Hex) { throw ('the store''s checksum for {0} does not match the file sent' -f $Key) }
  }
  else {
    $init = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'POST' -Key $Key -Query @{ uploads = '' } -Headers $lock
    if ($init.Body -notmatch '<UploadId>([^<]+)</UploadId>') { throw 'the store did not start a multipart upload' }
    $uploadId = $Matches[1]
    try {
      $done = New-Object System.Text.StringBuilder
      [void]$done.Append('<CompleteMultipartUpload>')
      foreach ($part in $plan.Parts) {
        $h = Get-SebRangeHashes -Path $Path -Offset $part.Offset -Length $part.Length
        $r = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'PUT' -Key $Key -Query @{ partNumber = [string]$part.Number; uploadId = $uploadId } `
          -Headers @{ 'Content-MD5' = $h.Md5Base64 } -BodyPath $Path -BodyOffset $part.Offset -BodyLength $part.Length -PayloadHash $h.Sha256Hex
        [void]$done.Append(('<Part><PartNumber>{0}</PartNumber><ETag>{1}</ETag></Part>' -f $part.Number, [System.Security.SecurityElement]::Escape([string]$r.Headers['etag'])))
      }
      [void]$done.Append('</CompleteMultipartUpload>')
      $bytes = [System.Text.Encoding]::UTF8.GetBytes($done.ToString())
      $md5 = [System.Security.Cryptography.MD5]::Create()
      try { $cm = [Convert]::ToBase64String($md5.ComputeHash($bytes)) } finally { $md5.Dispose() }
      $c = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'POST' -Key $Key -Query @{ uploadId = $uploadId } -Headers @{ 'Content-MD5' = $cm; 'Content-Type' = 'application/xml' } -BodyBytes $bytes
      if ($c.Body -match '<Error>') { throw ('the store refused to complete the upload of {0}' -f $Key) }
      if ($c.Body -match '<ETag>([^<]+)</ETag>') { $etag = $Matches[1].Replace('&quot;', '').Trim('"') }
    }
    catch {
      try { [void](Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'DELETE' -Key $Key -Query @{ uploadId = $uploadId }) } catch { }
      throw
    }
  }
  $head = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'HEAD' -Key $Key
  if ($head.Status -ne 200) { throw ('{0} is not in the bucket after uploading it' -f $Key) }
  if (-not (Test-SebOffsiteLock -Headers $head.Headers -Mode $Offsite.LockMode -RetainUntilUtc $RetainUntilUtc)) {
    throw ('SEB_OFFSITE_UNLOCKED {0} was stored without the requested {1} lock - is Object Lock enabled on the bucket?' -f $Key, $Offsite.LockMode)
  }
  return [pscustomobject]@{ Key = $Key; Size = $size; ETag = $etag; RetainUntilUtc = $RetainUntilUtc.ToString('o') }
}

# Every object under a prefix: { Key; Size }. ListObjectsV2, following continuation.
function Get-SebOffsiteList {
  param($Offsite, [hashtable]$Secrets, [string]$Prefix)
  $out = New-Object System.Collections.ArrayList
  $token = ''
  do {
    $q = @{ 'list-type' = '2'; prefix = $Prefix }
    if ($token -ne '') { $q['continuation-token'] = $token }
    $r = Invoke-SebS3Request -Offsite $Offsite -Secrets $Secrets -Method 'GET' -Key '' -Query $q
    $xml = [xml]$r.Body
    foreach ($c in @($xml.ListBucketResult.Contents)) { if ($null -ne $c) { [void]$out.Add([pscustomobject]@{ Key = [string]$c.Key; Size = [long]$c.Size }) } }
    $token = ''
    if ([string]$xml.ListBucketResult.IsTruncated -eq 'true') { $token = [string]$xml.ListBucketResult.NextContinuationToken }
  } while ($token -ne '')
  return @($out.ToArray())
}

function Get-SebOffsiteSecretsPath { return (Join-Path $script:SebConfigDir 'offsite.dat') }

function Read-SebOffsiteSecrets {
  $path = Get-SebOffsiteSecretsPath
  $out = @{}
  if (-not (Test-Path -LiteralPath $path)) { return $out }
  $master = Get-SebMasterKey
  try {
    $obj = (Unprotect-SebString -Blob ((Get-Content -LiteralPath $path -Raw).Trim()) -Master $master) | ConvertFrom-Json
    foreach ($p in @($obj.PSObject.Properties)) { $out[$p.Name] = [string]$p.Value }
  }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  return $out
}

function Write-SebOffsiteSecrets {
  param([hashtable]$Secrets)
  $master = Get-SebMasterKey -Create
  try { $blob = Protect-SebString -Plain ($Secrets | ConvertTo-Json -Compress) -Master $master }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  $path = Get-SebOffsiteSecretsPath
  Set-Content -LiteralPath $path -Value $blob -Encoding ASCII
  Set-SebSecretAcl $path
}

# =====================================================================
# The offsite sync: what is on the share goes offsite, locked.
# =====================================================================

function Get-SebOffsiteStatePath { return (Join-Path $script:SebConfigDir 'offsite-state.json') }

function Read-SebOffsiteState {
  $path = Get-SebOffsiteStatePath
  $st = [pscustomobject]@{ LastRunUtc = ''; LastResult = 'never'; LastError = ''; Backlog = 0; OldestPendingUtc = ''; Objects = [pscustomobject]@{} }
  if (-not (Test-Path -LiteralPath $path)) { return $st }
  try { $read = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { return $st }
  foreach ($p in @($read.PSObject.Properties)) { Add-Member -InputObject $st -MemberType NoteProperty -Name $p.Name -Value $p.Value -Force }
  if ($null -eq $st.Objects) { $st.Objects = [pscustomobject]@{} }
  return $st
}

function Write-SebOffsiteState {
  param($State)
  $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Get-SebOffsiteStatePath) -Encoding ASCII
}

# Pure-ish (file listing only). The share files for this host/instance that belong offsite -
# backups, their sidecars, the key escrows - as { Path; Key; Size; Written }, oldest first so
# a chain arrives in order. Key = <prefix>/<HOST>/<INSTANCE>/<relative path with '/'>.
function Get-SebOffsiteCandidates {
  param([string]$ShareHostDir, [string]$Prefix, [string]$HostLabel, [string]$InstanceLabel)
  if (-not (Test-Path -LiteralPath $ShareHostDir)) { return @() }
  $rootLen = $ShareHostDir.TrimEnd('\').Length + 1
  $files = @(Get-ChildItem -LiteralPath $ShareHostDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
      $_.Name -match '\.(bak|dif|trn)(\.zip)?(\.enc)?(\.meta\.json)?$' -or $_.Name -match '^encryption-key-[0-9a-f]{16}\.json$'
    })
  $out = foreach ($f in $files) {
    $rel = $f.FullName.Substring($rootLen).Replace('\', '/')
    $key = (@($Prefix, (Get-SebSafeName $HostLabel), (Get-SebSafeName $InstanceLabel), $rel) | Where-Object { $_ -ne '' }) -join '/'
    [pscustomobject]@{ Path = $f.FullName; Key = $key; Size = $f.Length; Written = $f.LastWriteTimeUtc }
  }
  return @($out | Sort-Object Written, Key)
}

# Pure. What still has to go up: a candidate with no record, or one recorded at another size.
function Get-SebOffsitePending {
  param([object[]]$Candidates = @(), $Objects)
  return @($Candidates | Where-Object {
      $rec = $null
      if ($null -ne $Objects -and $Objects.PSObject.Properties[$_.Key]) { $rec = $Objects.($_.Key) }
      $null -eq $rec -or [long]$rec.Size -ne [long]$_.Size
    })
}

function Get-SebOffsiteConditions {
  param($Result, [int]$BacklogHours, [datetime]$NowUtc)
  $out = New-Object System.Collections.ArrayList
  if ($Result.Unlocked -gt 0) {
    [void]$out.Add((New-SebAlertCondition -Key 'offsite-lock-missing' -Severity 'critical' -Owner 'offsite' -Message (
          '{0} backup(s) were stored offsite WITHOUT the requested lock - the offsite copy is not immutable. Check that Object Lock is enabled on the bucket.' -f $Result.Unlocked)))
  }
  if ($Result.Error -ne '' -or $Result.Failed -gt 0) {
    $why = $Result.Error
    if ($why -eq '') { $why = ('{0} upload(s) failed' -f $Result.Failed) }
    [void]$out.Add((New-SebAlertCondition -Key 'offsite-failed' -Severity 'warning' -Owner 'offsite' -Message ('The offsite copy did not complete: {0}' -f $why)))
  }
  $oldest = ConvertFrom-SebUtc $Result.OldestPendingUtc
  if ($null -ne $oldest -and ($NowUtc - $oldest).TotalHours -ge $BacklogHours) {
    [void]$out.Add((New-SebAlertCondition -Key 'offsite-backlog' -Severity 'critical' -Owner 'offsite' -Message (
          '{0} backup file(s) are not offsite; the oldest has waited {1} hours. If the share is lost now, they are gone.' -f $Result.Backlog, [int][math]::Floor(($NowUtc - $oldest).TotalHours))))
  }
  return @($out.ToArray())
}

# One sync run. Own mutex (never the backup one, which log backups need); state saved after
# every upload, so a killed run loses nothing it had finished.
function Invoke-SebOffsiteSync {
  param($Config)
  $os = Get-SebOffsiteConfig $Config
  $now = (Get-Date).ToUniversalTime()
  $result = [pscustomobject]@{ Uploaded = 0; Failed = 0; Unlocked = 0; Backlog = 0; OldestPendingUtc = ''; Error = '' }
  $state = Read-SebOffsiteState
  try {
    if (-not (Test-SebOffsiteEndpoint $os.Endpoint) -or $os.Bucket -eq '') { throw 'the offsite endpoint or bucket is not configured' }
    $secrets = Read-SebOffsiteSecrets
    if (-not $secrets.ContainsKey('AccessKeyId') -or -not $secrets.ContainsKey('SecretAccessKey')) { throw 'the offsite credentials are not stored - run -ConfigureOffsite' }
    $shareDir = Join-Path (Join-Path ([string]$Config.SharePath) (Get-SebSafeName $env:COMPUTERNAME)) (Get-SebSafeName ([string]$Config.InstanceName))
    $cands = @(Get-SebOffsiteCandidates -ShareHostDir $shareDir -Prefix $os.Prefix -HostLabel $env:COMPUTERNAME -InstanceLabel ([string]$Config.InstanceName))
    foreach ($c in @(Get-SebOffsitePending -Candidates $cands -Objects $state.Objects)) {
      if (-not (Test-Path -LiteralPath $c.Path)) { continue }   # pruned by retention since the listing
      $until = (Get-Date).ToUniversalTime().AddDays($os.LockDays)
      try {
        $rec = Send-SebOffsiteObject -Offsite $os -Secrets $secrets -Key $c.Key -Path $c.Path -RetainUntilUtc $until
        Add-Member -InputObject $state.Objects -MemberType NoteProperty -Name $c.Key -Value ([pscustomobject]@{ Size = $rec.Size; UploadedUtc = (Get-Date).ToUniversalTime().ToString('o'); RetainUntilUtc = $rec.RetainUntilUtc; ETag = $rec.ETag }) -Force
        $result.Uploaded++
        Write-SebOffsiteState $state
        Write-SebLog ('offsite: {0} stored, locked until {1:yyyy-MM-dd}' -f $c.Key, $until)
      }
      catch {
        $m = Protect-SebAlertText ([string]$_.Exception.Message)
        if ($m -like 'SEB_OFFSITE_UNLOCKED*') { $result.Unlocked++; $m = $m.Substring(21) }
        $result.Failed++
        $result.Error = $m
        Write-SebLog ('offsite: {0} failed - {1}' -f $c.Key, $m) 'WARN'
        # A store that cannot be reached will not be reached by the next file either.
        if ($m -like 'offsite storage unreachable*' -or $m -like '*InvalidAccessKeyId*' -or $m -like '*SignatureDoesNotMatch*' -or $m -like '*NoSuchBucket*' -or $m -like '*AccessDenied*') { break }
      }
    }
    # What is still not offsite, and how long the oldest of it has waited.
    $left = @(Get-SebOffsitePending -Candidates $cands -Objects $state.Objects | Where-Object { Test-Path -LiteralPath $_.Path })
    $result.Backlog = $left.Count
    if ($left.Count -gt 0) { $result.OldestPendingUtc = ($left[0].Written).ToUniversalTime().ToString('o') }
  }
  catch { $result.Error = Protect-SebAlertText ([string]$_.Exception.Message); Write-SebLog ('offsite sync failed: {0}' -f $result.Error) 'WARN' }
  $state.LastRunUtc = $now.ToString('o')
  $state.LastResult = $(if ($result.Error -eq '' -and $result.Failed -eq 0) { 'ok' } else { 'failed' })
  $state.LastError = $result.Error
  $state.Backlog = $result.Backlog
  $state.OldestPendingUtc = $result.OldestPendingUtc
  Write-SebOffsiteState $state
  Invoke-SebAlertEvaluation -Config $Config -Owners @('offsite') -Conditions @(Get-SebOffsiteConditions -Result $result -BacklogHours $os.BacklogHours -NowUtc $now)
  return $result
}

# SYSTEM and Administrators, inheritance off. These files are the whole point of
# the exercise; leaving them to inherit whatever ProgramData hands out is not a
# decision anyone made on purpose.
# The .bak is created by the SQL Server SERVICE ACCOUNT, not by whoever runs this
# script. On Express that account is normally a virtual account - NT Service\MSSQL$
# plus the instance name - which is a member of nothing and therefore has no write
# access to a folder an administrator just created. Assuming "SQL can obviously
# write to a local folder" is how this fails on every install with
# "Operating system error 5(Access is denied.)" and nothing else to go on.
# The account a service runs as, out of the registry. Same value Win32_Service
# reports in StartName, and the registry is where the SCM keeps it.
#
# This exists for speed, and the margin is not marginal. Win32_Service took 12.6
# SECONDS on the first call on this host and 3.4 on later ones; the registry read is
# 21ms warm. WMI is heavily instrumented by endpoint protection, so every query pays
# for that inspection, and this call sits on the critical path of both setup and the
# self test. It was measured, not guessed: a live self test spent four and a half
# minutes between two adjacent log lines, and this was the line.
function Get-SebServiceAccountFromRegistry {
  param([string]$ServiceName, [scriptblock]$Reader)
  if ([string]::IsNullOrWhiteSpace($ServiceName)) { return '' }
  # A service name is a registry KEY name, so it cannot contain a separator. Refuse
  # rather than sanitise: there is then no escaping to reason about.
  #
  # -LiteralPath below already makes traversal impossible, so this guard is belt and
  # braces - and that made its first test VACUOUS, which the mutation check caught:
  # removing the guard changed no result, because the path never resolved either way.
  # The seam exists so the guard's real behaviour can be asserted: it must refuse
  # BEFORE touching the registry at all, which is observable even when both paths
  # would return the same empty string.
  if ($ServiceName.Contains([char]92) -or $ServiceName.Contains('/')) { return '' }
  $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $ServiceName
  try {
    if ($Reader) { $v = & $Reader $key }
    else { $v = (Get-ItemProperty -LiteralPath $key -Name 'ObjectName' -ErrorAction SilentlyContinue).ObjectName }
    if ($null -eq $v) { return '' }
    return [string]$v
  }
  catch { return '' }
}

function Get-SebServiceAccount {
  param([string]$ServiceName, [scriptblock]$ServiceQuery)
  # An injected query wins outright - that is how the suite drives this without a
  # real service, and a fast path that ignored it would make those tests vacuous.
  if ($ServiceQuery) {
    $service = & $ServiceQuery $ServiceName
    if ($null -eq $service) { return '' }
    return [string]$service.StartName
  }

  $fromRegistry = Get-SebServiceAccountFromRegistry -ServiceName $ServiceName
  if (-not [string]::IsNullOrWhiteSpace($fromRegistry)) { return $fromRegistry }

  # Fall back to WMI rather than concluding the service has no account. An empty
  # answer here means staging never gets granted, which is the defect that makes
  # every backup fail with operating system error 5 - worth three slow seconds.
  $service = Get-CimInstance -ClassName Win32_Service `
    -Filter ("Name='" + ($ServiceName -replace "'", "''") + "'") -ErrorAction SilentlyContinue
  if ($null -eq $service) { return '' }
  return [string]$service.StartName
}

# The instance's own service account, asked of the running instance - no service name or
# registry access needed. Used to grant that account read on a restore temp folder holding a
# decompressed backup, since RESTORE reads that file as this account. Empty on any failure
# (the caller then skips the grant and the restore falls back to the clear read-permission error).
function Get-SebSqlServiceAccount {
  param($Connection)
  try {
    $rows = Invoke-SebSqlTable -Connection $Connection -Sql "SELECT TOP 1 service_account AS a FROM sys.dm_server_services WHERE servicename LIKE 'SQL Server (%'"
    if (@($rows).Count -eq 0) { return '' }
    return (Get-SebAclIdentity ([string](Get-SebValue $rows[0].a)))
  }
  catch { return '' }
}

# Win32_Service reports the built-in accounts under names an ACL rule will not
# accept. Everything else - a virtual account, a domain account - is already in the
# form NTAccount wants.
function Get-SebAclIdentity {
  param([string]$StartName)
  if ([string]::IsNullOrWhiteSpace($StartName)) { return '' }
  $name = $StartName.Trim()
  if ($name -eq 'LocalSystem' -or $name -eq '.\LocalSystem') { return 'NT AUTHORITY\SYSTEM' }
  if ($name -eq 'LocalService') { return 'NT AUTHORITY\LOCAL SERVICE' }
  if ($name -eq 'NetworkService') { return 'NT AUTHORITY\NETWORK SERVICE' }
  return $name
}

# Staging is NOT a secret store, so it does not get Set-SebSecretAcl's two-identity
# lockdown: the SQL service account has to be able to create files here, and the
# account running the pass has to be able to read and delete them.
function Set-SebStagingAcl {
  param([string]$Path, [string]$SqlAccount, [string[]]$AlsoGrant = @())
  Import-SebShippedModule -Command 'Set-Acl' -Module 'Microsoft.PowerShell.Security'
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
  $none = [System.Security.AccessControl.PropagationFlags]::None
  foreach ($sid in @(
      (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)),
      (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)))) {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, $none, 'Allow')))
  }
  foreach ($extra in (@($SqlAccount) + @($AlsoGrant))) {
    if ([string]::IsNullOrWhiteSpace($extra)) { continue }
    $account = New-Object System.Security.Principal.NTAccount($extra)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($account, 'Modify', $inherit, $none, 'Allow')))
  }
  Set-Acl -Path $Path -AclObject $acl
}

# Prove it rather than assert it. A real BACKUP is the only thing that actually
# answers "can the engine write here" - a probe file written by THIS process proves
# nothing, because this process is not the one that writes the .bak. model is the
# smallest database on any instance, and COPY_ONLY means the probe disturbs no
# differential base.
function Test-SebStagingWritable {
  param($Connection, [string]$Staging, [string]$SqlAccount)
  $probe = Join-Path $Staging ('seb-write-probe-' + [Guid]::NewGuid().ToString('N') + '.bak')
  try {
    Invoke-SebSqlNonQuery -Connection $Connection -Sql (
      'BACKUP DATABASE [model] TO DISK = {0} WITH COPY_ONLY, INIT, FORMAT' -f (Get-SebSqlLiteral $probe))
  }
  catch {
    if ($_.Exception.Message -match 'Operating system error 5') {
      throw ("SQL Server cannot write to the staging folder '$Staging'. The .bak is created by the SQL " +
        "Server service account (" + $SqlAccount + "), not by you, so that account needs Modify there. " +
        "Setup tried to grant it and the engine still refused - check that the folder is on a local " +
        "drive the service account can reach. Original error: " + $_.Exception.Message)
    }
    throw
  }
  finally {
    # Never let the cleanup throw. The probe file is created by the SQL service
    # account, so removing it can fail on rights - and a throw here replaces the
    # real diagnostic with an unrelated one from the finally block.
    try { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue } catch { }
  }
}

function Set-SebSecretAcl {
  param([string]$Path)
  Import-SebShippedModule -Command 'Set-Acl' -Module 'Microsoft.PowerShell.Security'
  $isContainer = Test-Path -LiteralPath $Path -PathType Container

  # Build a FRESH security object rather than reading the existing one and editing
  # it. Two reasons, both of which have bitten:
  #   * Get-Acl reads the audit section too, and Set-Acl then tries to write it
  #     back. That needs SeSecurityPrivilege, which even an elevated console does
  #     not necessarily hold - so the call fails with a privilege error about a
  #     section nobody asked to change.
  #   * FileInfo.GetAccessControl() is an instance method on .NET Framework and was
  #     removed on .NET Core, so that route works under 5.1 and breaks under pwsh 7.
  # A fresh object touches only the access rules, so Set-Acl writes only the DACL,
  # and SetAccessRuleProtection($true, $false) means the result is exactly the two
  # rules below with nothing inherited behind them.
  if ($isContainer) { $acl = New-Object System.Security.AccessControl.DirectorySecurity }
  else { $acl = New-Object System.Security.AccessControl.FileSecurity }
  $acl.SetAccessRuleProtection($true, $false)
  $sids = @(
    (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)),
    (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null))
  )
  $inherit = [System.Security.AccessControl.InheritanceFlags]::None
  if ($isContainer) {
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
  }
  foreach ($sid in $sids) {
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
      $sid, 'FullControl', $inherit, [System.Security.AccessControl.PropagationFlags]::None, 'Allow')
    $acl.AddAccessRule($rule)
  }
  Set-Acl -Path $Path -AclObject $acl
}

# Every mode needs elevation, and it is better to say so than to let the operator
# discover it as "Access to the path is denied" three steps into -Setup - by which
# point the key files exist, are locked, and cannot be read back by the process
# that just wrote them. SYSTEM passes this check too: its token carries
# BUILTIN\Administrators enabled, which is what runs the scheduled pass.
function Test-SebElevated {
  $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
  $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
  return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-SebElevated {
  param([string]$Mode, [scriptblock]$ElevationCheck)
  $check = $ElevationCheck
  if (-not $check) { $check = { Test-SebElevated } }
  if (& $check) { return }
  throw ("-$Mode needs an elevated console. The sealed credential is deliberately readable " +
    "only by SYSTEM and Administrators, and registering the schedule to run as SYSTEM needs " +
    "elevation as well. Re-run this from a 'Run as administrator' prompt.")
}

function Get-SebKeyPath { return (Join-Path $script:SebConfigDir 'key.bin') }
function Get-SebEntropyPath { return (Join-Path $script:SebConfigDir 'key.entropy') }
function Get-SebCredPath { return (Join-Path $script:SebConfigDir 'cred.dat') }
function Get-SebConfigPath { return (Join-Path $script:SebConfigDir 'config.json') }
function Get-SebStatePath { return (Join-Path $script:SebConfigDir 'state.json') }
# The config folder itself: SYSTEM and Administrators full, Users read-only, owned by
# Administrators. Its secrets are each locked on their own, but that is not enough on its
# own: a folder first created by an unelevated process inherits CREATOR OWNER full
# control for that user, and full control of the PARENT lets them rename the locked
# engine\ folder away and put their own script where the SYSTEM task will run it. The
# owner matters as much as the rules - an owner can always rewrite the rules - so the
# owner moves to Administrators too. Users keep read: public.json and the logs are the
# unelevated dashboard's whole view.
function New-SebConfigDirSecurity {
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  $admins = New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
  $system = New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)
  $users = New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
  $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
  $none = [System.Security.AccessControl.PropagationFlags]::None
  $allow = [System.Security.AccessControl.AccessControlType]::Allow
  foreach ($sid in @($system, $admins)) {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $none, $allow)))
  }
  $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($users, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inherit, $none, $allow)))
  $acl.SetOwner($admins)
  return $acl
}

function Protect-SebConfigDir {
  param([string]$Path)
  Import-SebShippedModule -Command 'Set-Acl' -Module 'Microsoft.PowerShell.Security'
  Set-Acl -LiteralPath $Path -AclObject (New-SebConfigDirSecurity)
}

function Get-SebPublicPath { return (Join-Path $script:SebConfigDir 'public.json') }
function Get-SebLogDir { return (Join-Path $script:SebConfigDir 'logs') }

# The secondary entropy sits beside the key on purpose, and it is worth being
# honest about what that does and does not buy. It does NOT stop an administrator
# here - they have both files. It DOES stop any other process on this machine from
# calling Unprotect on a stolen key.bin, which a LocalMachine blob with no entropy
# would otherwise permit outright.
function Get-SebMasterKey {
  param([switch]$Create)
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $keyPath = Get-SebKeyPath
  $entropyPath = Get-SebEntropyPath

  if ((Test-Path -LiteralPath $keyPath) -and (Test-Path -LiteralPath $entropyPath)) {
    $sealed = [System.IO.File]::ReadAllBytes($keyPath)
    $entropy = [System.IO.File]::ReadAllBytes($entropyPath)
    try {
      return [System.Security.Cryptography.ProtectedData]::Unprotect(
        $sealed, $entropy, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
    }
    catch {
      throw ("DPAPI could not open $keyPath on this machine. The seal is machine-bound: " +
        "if this host was rebuilt or the files were copied from another server, the sealed " +
        "credential cannot be recovered - re-run -Setup. (" + $_.Exception.Message + ')')
    }
  }

  if (-not $Create) { throw "no sealed key at $keyPath - run -Setup first" }

  $master = New-Object byte[] 32
  $entropy = New-Object byte[] 32
  $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
  try { $rng.GetBytes($master); $rng.GetBytes($entropy) } finally { $rng.Dispose() }

  $sealed = [System.Security.Cryptography.ProtectedData]::Protect(
    $master, $entropy, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
  [System.IO.File]::WriteAllBytes($keyPath, $sealed)
  [System.IO.File]::WriteAllBytes($entropyPath, $entropy)
  [System.Array]::Clear($entropy, 0, $entropy.Length)
  Set-SebSecretAcl $keyPath
  Set-SebSecretAcl $entropyPath
  return $master
}

# =====================================================================
# Logging
# =====================================================================

function Write-SebLog {
  param(
    [string]$Message,
    [ValidateSet('INFO', 'WARN', 'ERROR')]
    [string]$Level = 'INFO'
  )
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  if ($Level -eq 'ERROR') { Write-Host $line -ForegroundColor Red }
  elseif ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow }
  else { Write-Host $line }

  $logDir = Get-SebLogDir
  try {
    if (-not (Test-Path -LiteralPath $logDir)) { [void](New-Item -ItemType Directory -Path $logDir -Force) }
    $file = Join-Path $logDir ('backup-{0}.log' -f (Get-Date -Format 'yyyyMM'))
    Add-Content -LiteralPath $file -Value $line -Encoding ASCII
  }
  catch {
    # A log that cannot be written must not take the backup down with it.
    Write-Host ('   (log write failed: {0})' -f $_.Exception.Message)
  }

  if ($Level -ne 'INFO') {
    try {
      if (-not [System.Diagnostics.EventLog]::SourceExists($script:SebEventSource)) {
        New-EventLog -LogName Application -Source $script:SebEventSource -ErrorAction Stop
      }
      $entryType = 'Warning'
      if ($Level -eq 'ERROR') { $entryType = 'Error' }
      Write-EventLog -LogName Application -Source $script:SebEventSource -EntryType $entryType -EventId 9001 -Message $Message -ErrorAction Stop
    }
    catch {
      # Source registration needs admin. Not fatal - the file log still has it.
    }
  }
}

function Remove-SebOldLog {
  param([int]$KeepMonths = 6)
  $logDir = Get-SebLogDir
  if (-not (Test-Path -LiteralPath $logDir)) { return }
  $cutoff = (Get-Date).AddMonths(-$KeepMonths)
  Get-ChildItem -LiteralPath $logDir -Filter 'backup-*.log' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt $cutoff } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}

# =====================================================================
# Config and state
# =====================================================================

# A NON-SECRET summary, readable without elevation.
#
# config.json is locked to SYSTEM + Administrators, which is right for a file that
# sits beside a sealed credential - but it means an unelevated dashboard cannot show
# even the share path or the last run result. Rather than loosen the real config,
# write a second file containing ONLY the keys already on the display allow-list,
# plus the run summary. Same allow-list as Format-SebConfigFacts, so a field added
# to config.json in future is excluded from BOTH by default rather than leaking into
# this one. Nothing here is a secret and nothing here is read back as authority.
function Write-SebPublicSummary {
  param($Config, $State)
  $public = New-Object psobject
  if ($null -ne $Config) {
    foreach ($prop in @($Config.PSObject.Properties)) {
      if ($script:SebShowKeys -contains $prop.Name) {
        Add-Member -InputObject $public -MemberType NoteProperty -Name $prop.Name -Value $prop.Value -Force
      }
    }
  }
  if ($null -ne $State) {
    Add-Member -InputObject $public -MemberType NoteProperty -Name 'LastRunUtc' -Value $State.LastRunUtc -Force
    Add-Member -InputObject $public -MemberType NoteProperty -Name 'LastResult' -Value $State.LastResult -Force
    Add-Member -InputObject $public -MemberType NoteProperty -Name 'PendingCount' -Value (@($State.Pending).Count) -Force
    # Open alerts for the dashboard: what is wrong and since when. Condition messages name
    # databases and counts - the same things the logs beside this file already say - never
    # a secret or a path to one.
    if ($State.PSObject.Properties['Alerts'] -and $null -ne $State.Alerts) {
      $open = @()
      $map = $State.Alerts
      $keys = @()
      if ($map -is [System.Collections.IDictionary]) { $keys = @($map.Keys) } else { $keys = @($map.PSObject.Properties | ForEach-Object { $_.Name }) }
      foreach ($k in $keys) {
        $a = $map.$k
        $open += [pscustomobject]@{ Key = [string]$k; Severity = [string]$a.Severity; Message = [string]$a.Message; SinceUtc = [string]$a.SinceUtc }
      }
      Add-Member -InputObject $public -MemberType NoteProperty -Name 'Alerts' -Value @($open) -Force
    }
    # The last restore test of each database: when, what came of it, how far it proved.
    if ($State.PSObject.Properties['RestoreTests'] -and $null -ne $State.RestoreTests) {
      $tests = @()
      $tmap = $State.RestoreTests
      $tkeys = @()
      if ($tmap -is [System.Collections.IDictionary]) { $tkeys = @($tmap.Keys) } else { $tkeys = @($tmap.PSObject.Properties | ForEach-Object { $_.Name }) }
      foreach ($k in $tkeys) {
        $t = $tmap.$k
        $tests += [pscustomobject]@{
          Database = [string]$k; Result = [string]$t.Result; Message = [string]$t.Message; LastUtc = [string]$t.LastUtc
          RecoveredToUtc = [string]$t.RecoveredToUtc; DurationSeconds = [int]$t.DurationSeconds
        }
      }
      Add-Member -InputObject $public -MemberType NoteProperty -Name 'RestoreTests' -Value @($tests) -Force
    }
  }
  # The offsite sync's summary, for the dashboard (no keys, no credentials - just progress).
  try {
    if (Test-Path -LiteralPath (Get-SebOffsiteStatePath)) {
      $ost = Read-SebOffsiteState
      Add-Member -InputObject $public -MemberType NoteProperty -Name 'Offsite' -Value ([pscustomobject]@{
          LastRunUtc = [string]$ost.LastRunUtc; LastResult = [string]$ost.LastResult; LastError = [string]$ost.LastError
          Backlog = [int]$ost.Backlog; OldestPendingUtc = [string]$ost.OldestPendingUtc; Objects = @($ost.Objects.PSObject.Properties).Count
        }) -Force
    }
  }
  catch { }
  Add-Member -InputObject $public -MemberType NoteProperty -Name 'HostName' -Value $env:COMPUTERNAME -Force
  Add-Member -InputObject $public -MemberType NoteProperty -Name 'WrittenUtc' -Value ((Get-Date).ToUniversalTime().ToString('o')) -Force
  try {
    $public | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Get-SebPublicPath) -Encoding ASCII
  }
  catch {
    # A dashboard convenience must never take a backup down with it.
    Write-Host ('   (could not write the public summary: {0})' -f $_.Exception.Message)
  }
}

function Read-SebConfig {
  $path = Get-SebConfigPath
  if (-not (Test-Path -LiteralPath $path)) { throw "no config at $path - run -Setup first" }
  return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
}

# -Setup on a host that is already configured must not reset what the caller did not
# pass. The app's reconfigure only sends instance/share/cadence/keeps, so without this a
# Full-mode host dropped back to Simple, and the -Reschedule that follows removed the log
# task - point-in-time recovery switched off with nothing said. Same rule -Reschedule
# already follows: a parameter that was not bound means "leave it as it is on disk".
function Get-SebSetupCarryOver {
  param($Existing, [string[]]$Bound, [hashtable]$Values)
  $out = @{}
  foreach ($k in @($Values.Keys)) {
    $out[$k] = $Values[$k]
    if ($null -ne $Existing -and @($Bound) -notcontains $k -and $Existing.PSObject.Properties[$k]) {
      $out[$k] = $Existing.$k
    }
  }
  return $out
}

# Setup's fresh config, plus every key of the previous one that setup does not set itself
# (alerting, the active encryption key, OnlyDatabase ...), and the original CreatedUtc.
function Merge-SebPreservedConfig {
  param($New, $Previous)
  if ($null -eq $Previous) { return $New }
  foreach ($p in @($Previous.PSObject.Properties)) {
    if ($p.Name -eq 'CreatedUtc') { Add-Member -InputObject $New -MemberType NoteProperty -Name 'CreatedUtc' -Value $p.Value -Force; continue }
    if (-not $New.PSObject.Properties[$p.Name]) { Add-Member -InputObject $New -MemberType NoteProperty -Name $p.Name -Value $p.Value }
  }
  return $New
}

function Write-SebConfig {
  param($Config)
  $path = Get-SebConfigPath
  $Config | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding ASCII
  Set-SebSecretAcl $path
  # Deliberately AFTER the lockdown, and deliberately not locked itself.
  Write-SebPublicSummary -Config $Config -State (Read-SebState)
}

function Read-SebState {
  $path = Get-SebStatePath
  if (-not (Test-Path -LiteralPath $path)) {
    return [pscustomobject]@{ LastRunUtc = ''; LastResult = 'never'; Pending = @() }
  }
  try { return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json) }
  catch { return [pscustomobject]@{ LastRunUtc = ''; LastResult = 'unreadable'; Pending = @() } }
}

function Write-SebState {
  param($State)
  # Keep what the caller did not set. Three writers share this file - the data pass, the
  # log pass and the watchdog - and each only knows its own fields; writing a fresh object
  # used to erase the others' (alert state, the log pass's last success).
  $path = Get-SebStatePath
  if (Test-Path -LiteralPath $path) {
    $previous = $null
    try { $previous = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { }
    if ($null -ne $previous) {
      foreach ($prop in @($previous.PSObject.Properties)) {
        if (-not $State.PSObject.Properties[$prop.Name]) {
          Add-Member -InputObject $State -MemberType NoteProperty -Name $prop.Name -Value $prop.Value -Force
        }
      }
    }
  }
  $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding ASCII
  # NOT ACL'd. Locking it stops an unelevated -SelfTest rewriting its own throwaway
  # state, and it was never the right control anyway: what matters is that the pass
  # does not act on paths it reads back. See Test-SebPendingEntry.
  $cfg = $null
  try { $cfg = Read-SebConfig } catch { $cfg = $null }
  Write-SebPublicSummary -Config $cfg -State $State
}

# =====================================================================
# Alerting
# =====================================================================
#
# Conditions are raised by the pass that can see them (its "owner"), kept in state.json
# under Alerts, and turned into notifications by Update-SebAlertState: once when a
# condition starts, a reminder every AlertRemindHours while it lasts, once when it clears.
# A condition is only ever resolved by an evaluation of its own owner - the data pass
# must not clear a log-pass alert just because it did not look at logs. Channels: the
# event log (always), SMTP email and an HTTPS webhook (when configured), plus a success
# ping to an external monitor for the case no in-box check can see: a dead host.
# Nothing in here may take a backup down - every entry point catches and logs.

# When the current run of pending copies started: kept while copies stay pending, set
# when they first appear, cleared when the list drains. copy-pending ages off this.
function Get-SebPendingSince {
  param([string]$Previous, [int]$Count, [datetime]$NowUtc)
  if ($Count -le 0) { return '' }
  if (-not [string]::IsNullOrWhiteSpace($Previous)) { return $Previous }
  return $NowUtc.ToString('o')
}

# A round-trip ('o') timestamp from state.json back to UTC, or $null. Untyped on purpose:
# PowerShell 7's ConvertFrom-Json hands back [datetime], 5.1 hands back the string.
function ConvertFrom-SebUtc {
  param($Value)
  if ($null -eq $Value) { return $null }
  if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
  $text = [string]$Value
  if ([string]::IsNullOrWhiteSpace($text)) { return $null }
  $parsed = [datetime]::MinValue
  if ([datetime]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
    return $parsed.ToUniversalTime()
  }
  return $null
}

function New-SebAlertCondition {
  param([string]$Key, [ValidateSet('warning', 'critical')][string]$Severity, [string]$Owner, [string]$Message)
  return [pscustomobject]@{ Key = $Key; Severity = $Severity; Owner = $Owner; Message = $Message }
}

# Everything alert-related from config, with the defaults filled in. Staleness derives from
# the schedule when not set: two missed data passes plus an hour, four missed log passes.
function Get-SebAlertConfig {
  param($Config)
  $get = {
    param([string]$Name, $Default)
    if ($null -ne $Config -and $Config.PSObject.Properties[$Name] -and $null -ne $Config.$Name -and [string]$Config.$Name -ne '') { return $Config.$Name }
    return $Default
  }
  $interval = [int](& $get 'IntervalHours' 6)
  $logMinutes = [int](& $get 'LogIntervalMinutes' 15)
  $stale = [double](& $get 'AlertStaleHours' 0)
  if ($stale -le 0) { $stale = 2 * $interval + 1 }
  $to = @(([string](& $get 'AlertEmailTo' '')) -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  $kind = ([string](& $get 'AlertWebhookKind' '')).ToLowerInvariant()
  if ($kind -eq 'none') { $kind = '' }
  $ac = [pscustomobject]@{
    EmailTo         = $to
    EmailFrom       = [string](& $get 'AlertEmailFrom' '')
    SmtpHost        = [string](& $get 'AlertSmtpHost' '')
    SmtpPort        = [int](& $get 'AlertSmtpPort' 587)
    SmtpTls         = [bool](& $get 'AlertSmtpTls' $true)
    SmtpUser        = [string](& $get 'AlertSmtpUser' '')
    WebhookKind     = $kind
    RemindHours     = [double](& $get 'AlertRemindHours' 24)
    StaleHours      = $stale
    LogStaleMinutes = 4 * $logMinutes
    PendingMinutes  = [int](& $get 'AlertPendingMinutes' 60)
    EmailConfigured = $false
  }
  $ac.EmailConfigured = ($ac.EmailTo.Count -gt 0 -and $ac.SmtpHost -ne '' -and $ac.EmailFrom -ne '')
  return $ac
}

function Get-SebAlertSecretsPath { return (Join-Path $script:SebConfigDir 'alert.dat') }

# The SMTP password and the webhook / heartbeat URLs (both carry their own tokens) - sealed
# with the same machine key and AES+HMAC scheme as cred.dat, locked like it, never printed.
function Read-SebAlertSecrets {
  $path = Get-SebAlertSecretsPath
  $out = @{}
  if (-not (Test-Path -LiteralPath $path)) { return $out }
  $master = Get-SebMasterKey
  try {
    $json = Unprotect-SebString -Blob ((Get-Content -LiteralPath $path -Raw).Trim()) -Master $master
    $obj = $json | ConvertFrom-Json
    foreach ($p in @($obj.PSObject.Properties)) { if ([string]$p.Value -ne '') { $out[$p.Name] = [string]$p.Value } }
  }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  return $out
}

function Write-SebAlertSecrets {
  param([hashtable]$Secrets)
  $path = Get-SebAlertSecretsPath
  $clean = @{}
  foreach ($k in @($Secrets.Keys)) { if ([string]$Secrets[$k] -ne '') { $clean[$k] = [string]$Secrets[$k] } }
  if ($clean.Count -eq 0) {
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    return
  }
  $master = Get-SebMasterKey -Create
  try { $blob = Protect-SebString -Plain ($clean | ConvertTo-Json -Compress) -Master $master }
  finally { [System.Array]::Clear($master, 0, $master.Length) }
  Set-Content -LiteralPath $path -Value $blob -Encoding ASCII
  Set-SebSecretAcl $path
}

function Test-SebAlertsConfigured {
  param($AlertConfig, [hashtable]$Secrets)
  if ($AlertConfig.EmailConfigured) { return $true }
  if ($AlertConfig.WebhookKind -ne '' -and $Secrets.ContainsKey('WebhookUrl')) { return $true }
  if ($Secrets.ContainsKey('HeartbeatUrl')) { return $true }
  return $false
}

# Anything URL-shaped out of text that is about to be logged or sent: a delivery error
# from a webhook can quote the URL, and the URL IS the credential.
function Protect-SebAlertText {
  param([string]$Text)
  if ($null -eq $Text) { return '' }
  return ($Text -replace '(?i)\b[a-z][a-z0-9+.-]*://\S+', '<url>')
}

# The notification decision, pure. Previous is state.json's Alerts (a pscustomobject from
# JSON, or a hashtable); Current the conditions this evaluation found; Owners the owners
# this evaluation speaks for. Returns the next Alerts map and what to send. LastSentUtc is
# NOT set here - only once delivery succeeded (Complete-SebAlertDelivery), so a failed
# send is retried at the next evaluation instead of being marked done.
function Update-SebAlertState {
  param($Previous, [object[]]$Current = @(), [string[]]$Owners = @(), [datetime]$NowUtc, [double]$RemindHours = 24)
  $prev = [ordered]@{}
  if ($null -ne $Previous) {
    if ($Previous -is [System.Collections.IDictionary]) { foreach ($k in @($Previous.Keys)) { $prev[[string]$k] = $Previous[$k] } }
    else { foreach ($p in @($Previous.PSObject.Properties)) { $prev[$p.Name] = $p.Value } }
  }
  $next = [ordered]@{}
  $notes = New-Object System.Collections.ArrayList

  # Other owners' alerts pass through untouched.
  foreach ($k in @($prev.Keys)) {
    if (@($Owners) -notcontains [string]$prev[$k].Owner) { $next[$k] = $prev[$k] }
  }

  $seen = @{}
  foreach ($c in @($Current)) {
    if ($null -eq $c -or $seen.ContainsKey($c.Key)) { continue }
    $seen[$c.Key] = $true
    if ($prev.Contains($c.Key) -and @($Owners) -contains [string]$prev[$c.Key].Owner) {
      $old = $prev[$c.Key]
      $entry = [pscustomobject]@{
        Severity = $c.Severity; Owner = $c.Owner; Message = $c.Message
        SinceUtc = [string]$old.SinceUtc; LastSentUtc = [string]$old.LastSentUtc
      }
      $lastSent = ConvertFrom-SebUtc $old.LastSentUtc
      $event = ''
      if ($null -eq $lastSent -or [string]$old.Severity -ne $c.Severity) { $event = 'raised' }   # never delivered, or it got worse
      elseif (($NowUtc - $lastSent).TotalHours -ge $RemindHours) { $event = 'reminder' }
      if ($event) { [void]$notes.Add([pscustomobject]@{ Event = $event; Key = $c.Key; Severity = $c.Severity; Message = $c.Message; SinceUtc = $entry.SinceUtc }) }
      $next[$c.Key] = $entry
    }
    else {
      $since = $NowUtc.ToString('o')
      $next[$c.Key] = [pscustomobject]@{ Severity = $c.Severity; Owner = $c.Owner; Message = $c.Message; SinceUtc = $since; LastSentUtc = '' }
      [void]$notes.Add([pscustomobject]@{ Event = 'raised'; Key = $c.Key; Severity = $c.Severity; Message = $c.Message; SinceUtc = $since })
    }
  }

  foreach ($k in @($prev.Keys)) {
    $old = $prev[$k]
    if (@($Owners) -contains [string]$old.Owner -and -not $seen.ContainsKey($k)) {
      # Only announce a clear for something that was actually announced.
      if ($null -ne (ConvertFrom-SebUtc $old.LastSentUtc)) {
        [void]$notes.Add([pscustomobject]@{ Event = 'resolved'; Key = $k; Severity = [string]$old.Severity; Message = [string]$old.Message; SinceUtc = [string]$old.SinceUtc })
      }
    }
  }
  return [pscustomobject]@{ Alerts = $next; Notifications = @($notes.ToArray()) }
}

function Complete-SebAlertDelivery {
  param($Alerts, [object[]]$Notifications = @(), [datetime]$NowUtc)
  foreach ($n in @($Notifications)) {
    if ($n.Event -ne 'resolved' -and $Alerts.Contains($n.Key)) { $Alerts[$n.Key].LastSentUtc = $NowUtc.ToString('o') }
  }
}

# ---- conditions -----------------------------------------------------------------

function Get-SebPendingCondition {
  param([int]$Count, $SinceUtc, [datetime]$NowUtc, [int]$PendingMinutes = 60)
  if ($Count -le 0) { return @() }
  $since = ConvertFrom-SebUtc $SinceUtc
  if ($null -eq $since) { return @() }
  $minutes = [int][math]::Floor(($NowUtc - $since).TotalMinutes)
  if ($minutes -lt $PendingMinutes) { return @() }
  return @(New-SebAlertCondition -Key 'copy-pending' -Severity 'warning' -Owner 'pending' -Message (
      '{0} backup copy(s) have been waiting for the share for {1} minute(s) - until the share is reachable those backups exist only on this server.' -f $Count, $minutes))
}

function Get-SebDataPassConditions {
  param([int]$Succeeded, [int]$Failed, [string[]]$FailedDatabases = @(), [string]$FailureMessage = '')
  $names = (@($FailedDatabases) | Where-Object { $_ }) -join ', '
  if ($FailureMessage -ne '') {
    return @(New-SebAlertCondition -Key 'data-pass-failed' -Severity 'critical' -Owner 'data' -Message ('The backup pass failed before backing anything up: {0}' -f $FailureMessage))
  }
  if ($Succeeded -eq 0 -and $Failed -gt 0) {
    return @(New-SebAlertCondition -Key 'data-pass-failed' -Severity 'critical' -Owner 'data' -Message ('The backup pass backed up nothing - every database failed: {0}' -f $names))
  }
  if ($Failed -gt 0) {
    return @(New-SebAlertCondition -Key 'data-pass-partial' -Severity 'warning' -Owner 'data' -Message ('{0} database(s) failed to back up: {1}' -f $Failed, $names))
  }
  return @()
}

function Get-SebLogPassConditions {
  param([int]$Failed, [string[]]$FailedDatabases = @(), [string]$FailureMessage = '')
  if ($FailureMessage -ne '') {
    return @(New-SebAlertCondition -Key 'log-pass-failed' -Severity 'critical' -Owner 'log' -Message ('The transaction-log backup pass failed: {0}' -f $FailureMessage))
  }
  if ($Failed -gt 0) {
    return @(New-SebAlertCondition -Key 'log-pass-failed' -Severity 'critical' -Owner 'log' -Message (
        'Transaction-log backups failed for {0} database(s): {1} - point-in-time recovery for them stops at the last good log.' -f $Failed, ((@($FailedDatabases) | Where-Object { $_ }) -join ', ')))
  }
  return @()
}

# Encryption is on and a non-.enc log backup is stranded in staging because its encrypted
# publish failed. It is held - never shipped as plaintext - so point-in-time recovery has a
# gap until an operator clears it. Critical: the alternative this replaced was a readable
# backup on the share and, with offsite on, in the immutable Object-Lock bucket.
function Get-SebHeldPlaintextCondition {
  param([int]$Count)
  if ($Count -le 0) { return @() }
  return @(New-SebAlertCondition -Key 'held-plaintext' -Severity 'critical' -Owner 'encryption' -Message (
      '{0} transaction-log backup(s) could not be encrypted and are held in staging - they will NOT be shipped as plaintext. Point-in-time recovery has a gap until this is resolved: check the encryption key and the staging disk.' -f $Count))
}

# The dead-man checks, pure. Schedule: { ServicePresent; MainTaskState; LogTaskState } where
# a task state is 'absent', 'Disabled' or anything else (Ready/Running/Queued). CreatedUtc is
# the baseline for a host that has not completed a pass yet, so a fresh install is not stale.
function Get-SebWatchdogConditions {
  param($AlertConfig, $Config, $State, $Schedule, [datetime]$NowUtc)
  $out = New-Object System.Collections.ArrayList
  $created = $null
  if ($null -ne $Config -and $Config.PSObject.Properties['CreatedUtc']) { $created = ConvertFrom-SebUtc $Config.CreatedUtc }
  $isFull = ($null -ne $Config -and [string]$Config.RecoveryMode -eq 'Full')

  $lastData = $null
  if ($null -ne $State -and $State.PSObject.Properties['LastSuccessUtc']) { $lastData = ConvertFrom-SebUtc $State.LastSuccessUtc }
  $anchor = $lastData
  if ($null -eq $anchor -or ($null -ne $created -and $created -gt $anchor)) { $anchor = $created }
  if ($null -ne $anchor) {
    $hours = ($NowUtc - $anchor).TotalHours
    if ($hours -ge $AlertConfig.StaleHours) {
      $when = 'never'
      if ($null -ne $lastData) { $when = $lastData.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture) + ' UTC' }
      [void]$out.Add((New-SebAlertCondition -Key 'backup-stale' -Severity 'critical' -Owner 'watchdog' -Message (
            'No successful backup pass for {0} hours (last success: {1}). Expected one every {2} hour(s).' -f [int][math]::Floor($hours), $when, [int]$Config.IntervalHours)))
    }
  }

  if ($isFull) {
    $lastLog = $null
    if ($null -ne $State -and $State.PSObject.Properties['LastLogSuccessUtc']) { $lastLog = ConvertFrom-SebUtc $State.LastLogSuccessUtc }
    $logAnchor = $lastLog
    if ($null -eq $logAnchor -or ($null -ne $created -and $created -gt $logAnchor)) { $logAnchor = $created }
    if ($null -ne $logAnchor) {
      $minutes = ($NowUtc - $logAnchor).TotalMinutes
      if ($minutes -ge $AlertConfig.LogStaleMinutes) {
        [void]$out.Add((New-SebAlertCondition -Key 'log-stale' -Severity 'critical' -Owner 'watchdog' -Message (
              'No successful transaction-log backup pass for {0} minutes - the point-in-time recovery window is not advancing.' -f [int][math]::Floor($minutes))))
      }
    }
  }

  if ($null -ne $Schedule) {
    $dead = @('absent', 'Disabled')
    if (-not $Schedule.ServicePresent -and $dead -contains [string]$Schedule.MainTaskState) {
      [void]$out.Add((New-SebAlertCondition -Key 'task-missing' -Severity 'critical' -Owner 'watchdog' -Message (
            'The backup task is {0} - no backups will run until it is restored (re-run -Reschedule, or Change schedule in the app).' -f ([string]$Schedule.MainTaskState).ToLowerInvariant())))
    }
    $offsiteOn = ($null -ne $Config -and $Config.PSObject.Properties['OffsiteEnabled'] -and [bool]$Config.OffsiteEnabled)
    if ($offsiteOn -and $Schedule.PSObject.Properties['OffsiteTaskState'] -and $dead -contains [string]$Schedule.OffsiteTaskState) {
      [void]$out.Add((New-SebAlertCondition -Key 'offsite-task-missing' -Severity 'warning' -Owner 'watchdog' -Message (
            'The offsite copy is on but its task is {0} - new backups are not reaching the immutable store (re-run -Reschedule).' -f ([string]$Schedule.OffsiteTaskState).ToLowerInvariant())))
    }
    $testing = ($null -ne $Config -and $Config.PSObject.Properties['RestoreTesting'] -and [bool]$Config.RestoreTesting)
    if ($testing -and $Schedule.PSObject.Properties['RestoreTestTaskState'] -and $dead -contains [string]$Schedule.RestoreTestTaskState) {
      [void]$out.Add((New-SebAlertCondition -Key 'restore-test-task-missing' -Severity 'warning' -Owner 'watchdog' -Message (
            'Restore testing is on but its task is {0} - backups are no longer being proven restorable (re-run -Reschedule).' -f ([string]$Schedule.RestoreTestTaskState).ToLowerInvariant())))
    }
    if ($isFull -and $dead -contains [string]$Schedule.LogTaskState) {
      [void]$out.Add((New-SebAlertCondition -Key 'log-task-missing' -Severity 'critical' -Owner 'watchdog' -Message (
            'The transaction-log backup task is {0} - point-in-time recovery has stopped (re-run -Reschedule).' -f ([string]$Schedule.LogTaskState).ToLowerInvariant())))
    }
  }
  return @($out.ToArray())
}

# ---- rendering ------------------------------------------------------------------

function Get-SebAlertSubject {
  param([object[]]$Notifications, [string]$Label)
  $open = @($Notifications | Where-Object { $_.Event -ne 'resolved' -and $_.Event -ne 'test' })
  if (@($Notifications | Where-Object { $_.Event -eq 'test' }).Count -gt 0) { return ('[SQL Express Backup] {0}: test alert' -f $Label) }
  if ($open.Count -eq 0) { return ('[SQL Express Backup] {0}: resolved' -f $Label) }
  $worst = 'WARNING'
  if (@($open | Where-Object { $_.Severity -eq 'critical' }).Count -gt 0) { $worst = 'CRITICAL' }
  return ('[SQL Express Backup] {0}: {1} - {2} problem(s)' -f $Label, $worst, $open.Count)
}

function Get-SebAlertLine {
  param($Note)
  $tag = switch ($Note.Event) { 'resolved' { 'RESOLVED' } 'reminder' { 'STILL ' + ([string]$Note.Severity).ToUpperInvariant() } 'test' { 'TEST' } default { ([string]$Note.Severity).ToUpperInvariant() } }
  return ('[{0}] {1}: {2}' -f $tag, $Note.Key, $Note.Message)
}

function Get-SebAlertBody {
  param([object[]]$Notifications, [string]$Label, [datetime]$NowUtc)
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add(('SQL Express Backup on {0}, {1} UTC' -f $Label, $NowUtc.ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)))
  [void]$lines.Add('')
  foreach ($n in @($Notifications)) { [void]$lines.Add((Get-SebAlertLine $n)) }
  [void]$lines.Add('')
  [void]$lines.Add('Details: run Invoke-SqlExpressBackup.ps1 -Status on the server, or open the app.')
  return ($lines -join "`r`n")
}

function Get-SebWebhookPayload {
  param([string]$Kind, [object[]]$Notifications, [string]$Label, [datetime]$NowUtc)
  $subject = Get-SebAlertSubject -Notifications $Notifications -Label $Label
  switch ($Kind) {
    'slack' {
      $text = $subject + "`n" + ((@($Notifications) | ForEach-Object { Get-SebAlertLine $_ }) -join "`n")
      return (ConvertTo-Json @{ text = $text } -Compress)
    }
    'teams' {
      # A Power Automate "Workflows" webhook (Office 365 connectors are retired) posting an
      # Adaptive Card, which is the shape those workflows' "post card" step accepts.
      $body = New-Object System.Collections.ArrayList
      [void]$body.Add(@{ type = 'TextBlock'; size = 'Medium'; weight = 'Bolder'; wrap = $true; text = $subject })
      foreach ($n in @($Notifications)) {
        $color = 'Warning'
        if ($n.Event -eq 'resolved') { $color = 'Good' } elseif ($n.Severity -eq 'critical') { $color = 'Attention' }
        [void]$body.Add(@{ type = 'TextBlock'; wrap = $true; color = $color; text = (Get-SebAlertLine $n) })
      }
      $card = @{ '$schema' = 'http://adaptivecards.io/schemas/adaptive-card.json'; type = 'AdaptiveCard'; version = '1.4'; body = @($body.ToArray()) }
      return (ConvertTo-Json @{ type = 'message'; attachments = @(@{ contentType = 'application/vnd.microsoft.card.adaptive'; contentUrl = $null; content = $card }) } -Depth 10 -Compress)
    }
    default {
      $items = @(@($Notifications) | ForEach-Object {
          @{ event = $_.Event; severity = $_.Severity; key = $_.Key; message = $_.Message; sinceUtc = [string]$_.SinceUtc }
        })
      $parts = $Label -split '\\', 2
      $instance = ''
      if ($parts.Count -gt 1) { $instance = $parts[1] }
      return (ConvertTo-Json @{ source = 'SqlExpressBackup'; host = $parts[0]; instance = $instance; timeUtc = $NowUtc.ToString('o'); notifications = $items } -Depth 6 -Compress)
    }
  }
}

# ---- transports -----------------------------------------------------------------

function Set-SebTls12 {
  # Windows PowerShell 5.1 can still default to TLS 1.0 on older hosts; every endpoint
  # worth sending to refuses it.
  try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12 } catch { }
}

# https only - the URL is a credential and so is whatever the payload says - except for
# loopback, which never leaves the machine (and is how this is tested).
function Test-SebWebhookUrl {
  param([string]$Url)
  $u = $null
  if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref]$u)) { return $false }
  if ($u.Scheme -eq 'https') { return $true }
  return ($u.Scheme -eq 'http' -and $u.IsLoopback)
}

function Send-SebWebhook {
  param([string]$Url, [string]$Json)
  if (-not (Test-SebWebhookUrl $Url)) { throw 'the webhook URL must be https://' }
  Set-SebTls12
  Import-SebShippedModule -Command 'Invoke-RestMethod' -Module 'Microsoft.PowerShell.Utility'
  [void](Invoke-RestMethod -Method Post -Uri $Url -Body ([System.Text.Encoding]::UTF8.GetBytes($Json)) -ContentType 'application/json; charset=utf-8' -TimeoutSec 30 -UseBasicParsing)
}

function Send-SebHeartbeat {
  param([string]$Url)
  Set-SebTls12
  Import-SebShippedModule -Command 'Invoke-WebRequest' -Module 'Microsoft.PowerShell.Utility'
  [void](Invoke-WebRequest -Method Get -Uri $Url -TimeoutSec 15 -UseBasicParsing)
}

function Send-SebAlertEmail {
  param($AlertConfig, [string]$Password, [string]$Subject, [string]$Body)
  Set-SebTls12
  $msg = New-Object System.Net.Mail.MailMessage
  $client = New-Object System.Net.Mail.SmtpClient($AlertConfig.SmtpHost, $AlertConfig.SmtpPort)
  try {
    $msg.From = New-Object System.Net.Mail.MailAddress($AlertConfig.EmailFrom)
    foreach ($to in @($AlertConfig.EmailTo)) { $msg.To.Add($to) }
    $msg.Subject = $Subject
    $msg.Body = $Body
    $msg.BodyEncoding = [System.Text.Encoding]::UTF8
    $client.EnableSsl = [bool]$AlertConfig.SmtpTls
    $client.Timeout = 30000
    if ($AlertConfig.SmtpUser -ne '') { $client.Credentials = New-Object System.Net.NetworkCredential($AlertConfig.SmtpUser, $Password) }
    $client.Send($msg)
  }
  finally { $msg.Dispose(); $client.Dispose() }
}

function Write-SebAlertEvent {
  param($Note, [string]$Label)
  $id = 9100; $type = 'Warning'
  switch ($Note.Event) {
    'reminder' { $id = 9101 }
    'resolved' { $id = 9102; $type = 'Information' }
    'test'     { $id = 9103; $type = 'Information' }
  }
  if ($Note.Event -ne 'resolved' -and $Note.Event -ne 'test' -and $Note.Severity -eq 'critical') { $type = 'Error' }
  try {
    if (-not [System.Diagnostics.EventLog]::SourceExists($script:SebEventSource)) {
      New-EventLog -LogName Application -Source $script:SebEventSource -ErrorAction Stop
    }
    Write-EventLog -LogName Application -Source $script:SebEventSource -EntryType $type -EventId $id -Message ('{0}: {1}' -f $Label, (Get-SebAlertLine $Note)) -ErrorAction Stop
    return $true
  }
  catch { return $false }
}

# Every channel gets the batch; each failure is logged (sanitized) and does not stop the
# others. Delivered = at least one external channel took it, or - with none configured -
# the event log did. That verdict decides whether LastSentUtc advances.
function Send-SebAlertNotifications {
  param([object[]]$Notifications, $AlertConfig, [hashtable]$Secrets, [string]$Label, [datetime]$NowUtc)
  $eventOk = $false
  foreach ($n in @($Notifications)) { if (Write-SebAlertEvent -Note $n -Label $Label) { $eventOk = $true } }
  $external = 0; $delivered = 0
  $subject = Get-SebAlertSubject -Notifications $Notifications -Label $Label
  if ($AlertConfig.EmailConfigured) {
    $external++
    try {
      $pw = ''
      if ($Secrets.ContainsKey('SmtpPassword')) { $pw = $Secrets['SmtpPassword'] }
      Send-SebAlertEmail -AlertConfig $AlertConfig -Password $pw -Subject $subject -Body (Get-SebAlertBody -Notifications $Notifications -Label $Label -NowUtc $NowUtc)
      $delivered++
    }
    catch { Write-SebLog ('alert email failed: {0}' -f (Protect-SebAlertText $_.Exception.Message)) 'WARN' }
  }
  if ($AlertConfig.WebhookKind -ne '' -and $Secrets.ContainsKey('WebhookUrl')) {
    $external++
    try {
      Send-SebWebhook -Url $Secrets['WebhookUrl'] -Json (Get-SebWebhookPayload -Kind $AlertConfig.WebhookKind -Notifications $Notifications -Label $Label -NowUtc $NowUtc)
      $delivered++
    }
    catch { Write-SebLog ('alert webhook failed: {0}' -f (Protect-SebAlertText $_.Exception.Message)) 'WARN' }
  }
  if ($external -gt 0) { return ($delivered -gt 0) }
  return $eventOk
}

function Get-SebAlertLabel {
  param($Config)
  $instance = ''
  if ($null -ne $Config -and $Config.PSObject.Properties['InstanceName']) { $instance = [string]$Config.InstanceName }
  if ($instance -eq '') { return $env:COMPUTERNAME }
  return ('{0}\{1}' -f $env:COMPUTERNAME, $instance)
}

# The one entry point a pass calls. Never throws.
function Invoke-SebAlertEvaluation {
  param($Config, [string[]]$Owners, [object[]]$Conditions = @())
  try {
    $ac = Get-SebAlertConfig $Config
    $secrets = @{}
    try { $secrets = Read-SebAlertSecrets }
    catch { Write-SebLog ('could not read the alert secrets: {0}' -f (Protect-SebAlertText $_.Exception.Message)) 'WARN' }
    $state = Read-SebState
    $now = (Get-Date).ToUniversalTime()
    $previous = $null
    if ($state.PSObject.Properties['Alerts']) { $previous = $state.Alerts }
    $update = Update-SebAlertState -Previous $previous -Current $Conditions -Owners $Owners -NowUtc $now -RemindHours $ac.RemindHours
    if ($update.Notifications.Count -gt 0) {
      # INFO, not WARN: WARN would also write a 9001 event, doubling the 9100/9101/9102 one.
      foreach ($n in $update.Notifications) { Write-SebLog ('alert {0}: {1}' -f $n.Event, (Get-SebAlertLine $n)) }
      $label = Get-SebAlertLabel $Config
      if (Send-SebAlertNotifications -Notifications $update.Notifications -AlertConfig $ac -Secrets $secrets -Label $label -NowUtc $now) {
        Complete-SebAlertDelivery -Alerts $update.Alerts -Notifications $update.Notifications -NowUtc $now
      }
    }
    Write-SebState ([pscustomobject]@{ Alerts = $update.Alerts })
  }
  catch { Write-SebLog ('alerting failed: {0}' -f (Protect-SebAlertText $_.Exception.Message)) 'WARN' }
}

function Invoke-SebHeartbeat {
  try {
    $secrets = Read-SebAlertSecrets
    if (-not $secrets.ContainsKey('HeartbeatUrl')) { return }
    Send-SebHeartbeat -Url $secrets['HeartbeatUrl']
  }
  catch { Write-SebLog ('heartbeat ping failed: {0}' -f (Protect-SebAlertText $_.Exception.Message)) 'WARN' }
}

# Apply an update to the sealed secrets: a key present with a value sets it, present and
# empty removes it, absent leaves it. Only the three known secrets are accepted, and a
# webhook URL that is not https is refused rather than stored.
function Merge-SebAlertSecrets {
  param([hashtable]$Existing = @{}, [hashtable]$Incoming = @{})
  $out = @{}
  foreach ($k in @($Existing.Keys)) { $out[$k] = $Existing[$k] }
  foreach ($k in @('SmtpPassword', 'WebhookUrl', 'HeartbeatUrl')) {
    if (-not $Incoming.ContainsKey($k)) { continue }
    $v = [string]$Incoming[$k]
    if ($v -eq '') { [void]$out.Remove($k); continue }
    if ($k -eq 'WebhookUrl' -and -not (Test-SebWebhookUrl $v)) { throw 'the webhook URL must be https://' }
    if ($k -eq 'HeartbeatUrl') {
      $u = $null
      if (-not [System.Uri]::TryCreate($v, [System.UriKind]::Absolute, [ref]$u) -or ($u.Scheme -ne 'https' -and $u.Scheme -ne 'http')) { throw 'the heartbeat URL must be an http(s) URL' }
    }
    $out[$k] = $v
  }
  return $out
}

# The app hands secrets over in a file it protected with DPAPI CurrentUser - readable by
# this elevated run because elevation is the same user, by nobody else - and the file is
# deleted as soon as it is read, whether or not it could be.
function Read-SebAlertSecretsFile {
  param([string]$Path)
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $bytes = $null
  try {
    $raw = (Get-Content -LiteralPath $Path -Raw).Trim()
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($raw), $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    $obj = [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    $out = @{}
    foreach ($p in @($obj.PSObject.Properties)) { $out[$p.Name] = [string]$p.Value }
    return $out
  }
  finally {
    if ($null -ne $bytes) { [System.Array]::Clear($bytes, 0, $bytes.Length) }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
  }
}

# Writes $Data to $Path as base64( DPAPI-Protect( UTF8( JSON ), no entropy, CurrentUser ) ).
# CurrentUser on purpose: the elevated setup job writes it and the user's own app reads it
# back across the UAC boundary under the same SID. No entropy, for the same reason.
function Protect-SebCurrentUserJson {
  param([hashtable]$Data, [string]$Path)
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $plain = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json $Data -Compress))
  try {
    $sealed = [System.Security.Cryptography.ProtectedData]::Protect($plain, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    [System.IO.File]::WriteAllText($Path, [Convert]::ToBase64String($sealed), (New-Object System.Text.UTF8Encoding($false)))
  }
  finally { [System.Array]::Clear($plain, 0, $plain.Length) }
}

# Writes the recovery key to the out-file and reads it back through DPAPI to prove the app
# will be able to. Called BEFORE anything is persisted, so a failure leaves nothing behind.
function Write-SebRecoveryKeyFile {
  param([string]$RecoveryText, [string]$OutFile)
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  try {
    $dir = Split-Path -Parent $OutFile
    if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) { throw ('the folder {0} does not exist' -f $dir) }
    Protect-SebCurrentUserJson -Data @{ RecoveryKey = $RecoveryText } -Path $OutFile
    $raw = ([System.IO.File]::ReadAllText($OutFile)).Trim()
    $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($raw), $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    $back = ([System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json).RecoveryKey
    if ([string]$back -cne $RecoveryText) { throw 'the file read back does not hold the key that was written' }
  }
  catch { throw ('could not write/verify the recovery-key out-file {0}: {1}' -f $OutFile, $_.Exception.Message) }
}
# The one-time recovery key output of -SetupEncryption / -RotateKey. With an out-file the
# key goes only to the file (already written by Write-SebRecoveryKeyFile) - never to stdout, which the elevated job's log captures.
function Write-SebRecoveryKeyOutput {
  param([string]$RecoveryText, [string]$KeyId, [bool]$OnShare, [string]$OutFile = '')
  if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
    Write-Host ''
    Write-Host '== The recovery key was handed to the app (protected for this Windows user). =='
    if (-not $OnShare) { Write-Host '   (the key escrow will be copied to the share by the next backup pass)' }
    Write-Host (ConvertTo-Json @{ Ok = $true; KeyId = $KeyId; EscrowOnShare = $OnShare } -Compress)
    return
  }
  Write-Host ''
  Write-Host '== RECOVERY KEY - write it down or store it in a password manager NOW ===='
  Write-Host ''
  Write-Host ('   ' + $RecoveryText)
  Write-Host ''
  Write-Host '   It is shown once and stored nowhere. With it, or the passphrase, a rebuilt server'
  Write-Host '   can restore these backups (-ImportEncryptionKey). Without either, nobody can.'
  Write-Host '========================================================================='
  if (-not $OnShare) { Write-Host '   (the key escrow will be copied to the share by the next backup pass)' }
  Write-Host (ConvertTo-Json @{ Ok = $true; KeyId = $KeyId; RecoveryKey = $RecoveryText; EscrowOnShare = $OnShare } -Compress)
}

function Show-SebOffsiteStatus {
  $config = Read-SebConfig
  $os = Get-SebOffsiteConfig $config
  Write-Host ''
  Write-Host '== Offsite (immutable) ================================================'
  if (-not $os.Enabled) { Write-Host '   off - set up with -ConfigureOffsite (S3-compatible storage with Object Lock)'; return }
  Write-Host ('   {0}  bucket {1}  prefix {2}' -f $os.Endpoint, $os.Bucket, $os.Prefix)
  Write-Host ('   each copy locked {0} for {1} day(s); the tool never deletes offsite' -f $os.LockMode, $os.LockDays)
  $st = Read-SebOffsiteState
  $count = @($st.Objects.PSObject.Properties).Count
  Write-Host ('   last sync {0}: {1}{2}' -f $(if ($st.LastRunUtc) { $st.LastRunUtc } else { 'never' }), $st.LastResult, $(if ($st.LastError) { ' - ' + $st.LastError } else { '' }))
  Write-Host ('   {0} object(s) offsite; {1} file(s) waiting{2}' -f $count, $st.Backlog, $(if ($st.OldestPendingUtc) { ' (oldest from ' + $st.OldestPendingUtc + ')' } else { '' }))
}

function Show-SebEncryptionStatus {
  $config = Read-SebConfig
  Write-Host ''
  Write-Host '== Encryption ========================================================='
  $on = ($config.PSObject.Properties['EncryptBackups'] -and [bool]$config.EncryptBackups)
  $active = ''
  if ($config.PSObject.Properties['ActiveKeyId']) { $active = [string]$config.ActiveKeyId }
  if (-not $on) {
    if ($active -eq '') { Write-Host '   off - set up with -SetupEncryption (a passphrase and a one-time recovery key)' }
    else { Write-Host ('   off for new backups (key {0} kept) - -Reschedule -EncryptBackups On to resume' -f $active) }
  }
  else { Write-Host ('   on - new backups are encrypted with key {0}' -f $active) }
  $ids = @()
  try { $ids = @((Read-SebKeyring).Keys) } catch { Write-Host '   (the keyring could not be read)' }
  if ($ids.Count -gt 0) { Write-Host ('   keys this server holds: {0}' -f ($ids -join ', ')) }
  if ($active -ne '') {
    $escrow = Join-Path (Get-SebEscrowShareDir -Config $config) (Get-SebEscrowName $active)
    $there = $false
    try { $there = Test-Path -LiteralPath $escrow } catch { }
    Write-Host ('   key escrow on the share: {0}' -f $(if ($there) { 'yes' } else { 'NO - the next backup pass copies it; until then only the recovery key can restore on another server' }))
  }
}

function Show-SebRestoreTestStatus {
  $config = Read-SebConfig
  Write-Host ''
  Write-Host '== Restore testing ===================================================='
  $on = ($config.PSObject.Properties['RestoreTesting'] -and [bool]$config.RestoreTesting)
  $at = '03:30'
  if ($config.PSObject.Properties['RestoreTestTime']) { $at = [string]$config.RestoreTestTime }
  if ($on) { Write-Host ('   daily at {0}, one database per run (the one tested longest ago)' -f $at) }
  else { Write-Host '   off - turn on with -Reschedule -RestoreTesting On, or run one now with -TestRestore' }
  $state = Read-SebState
  if (-not $state.PSObject.Properties['RestoreTests'] -or $null -eq $state.RestoreTests -or @($state.RestoreTests.PSObject.Properties).Count -eq 0) {
    Write-Host '   no restore test has run yet'
    return
  }
  foreach ($p in @($state.RestoreTests.PSObject.Properties | Sort-Object Name)) {
    $t = $p.Value
    Write-Host ('   {0,-30} {1,-8} {2}  {3}' -f $p.Name, ([string]$t.Result).ToUpperInvariant(), $t.LastUtc, $t.Message)
  }
}

function Show-SebAlertStatus {
  $config = Read-SebConfig
  $ac = Get-SebAlertConfig $config
  $secrets = @{}
  try { $secrets = Read-SebAlertSecrets } catch { }
  Write-Host ''
  Write-Host '== Alerting ==========================================================='
  $email = 'not configured'
  if ($ac.EmailConfigured) { $email = ('{0} via {1}:{2} (TLS {3})' -f ($ac.EmailTo -join ', '), $ac.SmtpHost, $ac.SmtpPort, $(if ($ac.SmtpTls) { 'on' } else { 'OFF' })) }
  $hook = 'not configured'
  if ($ac.WebhookKind -ne '' -and $secrets.ContainsKey('WebhookUrl')) { $hook = $ac.WebhookKind + ' (URL sealed)' }
  $beat = 'not configured'
  if ($secrets.ContainsKey('HeartbeatUrl')) { $beat = 'on every successful pass (URL sealed)' }
  Write-Host ('   email      : {0}' -f $email)
  Write-Host ('   webhook    : {0}' -f $hook)
  Write-Host ('   heartbeat  : {0}' -f $beat)
  Write-Host ('   event log  : always (source SqlExpressBackup, events 9100 raised / 9101 reminder / 9102 resolved)')
  Write-Host ('   watchdog   : {0}' -f $(if (Get-ScheduledTask -TaskName (Get-SebWatchdogTaskName -Base $script:SebTaskName) -ErrorAction SilentlyContinue) { 'task registered (hourly)' } else { 'no task' }))
  Write-Host ('   thresholds : stale after {0}h, copies pending {1}min, remind every {2}h' -f $ac.StaleHours, $ac.PendingMinutes, $ac.RemindHours)
  $state = Read-SebState
  $open = @()
  if ($state.PSObject.Properties['Alerts'] -and $null -ne $state.Alerts) { $open = @($state.Alerts.PSObject.Properties) }
  if ($open.Count -eq 0) { Write-Host '   open alerts: none' }
  else {
    Write-Host ('   open alerts: {0}' -f $open.Count)
    foreach ($p in $open) { Write-Host ('     [{0}] {1} since {2}: {3}' -f ([string]$p.Value.Severity).ToUpperInvariant(), $p.Name, $p.Value.SinceUtc, $p.Value.Message) }
  }
}

# =====================================================================
# SQL
# =====================================================================

function New-SebSqlConnection {
  param(
    [string]$DataSource,
    [string]$User,
    [System.Security.SecureString]$Password,
    [switch]$WindowsAuth,
    [int]$TimeoutSec = 15
  )
  $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
  $builder['Data Source'] = $DataSource
  $builder['Initial Catalog'] = 'master'
  $builder['Connect Timeout'] = $TimeoutSec
  $builder['Application Name'] = 'SqlExpressBackup'

  if ($WindowsAuth) {
    $builder['Integrated Security'] = $true
    $connection = New-Object System.Data.SqlClient.SqlConnection $builder.ConnectionString
    $connection.Open()
    return $connection
  }

  # SqlCredential, not "User ID=...;Password=..." in the connection string. The
  # password stays a SecureString the whole way in, so it never lands in a managed
  # string that a crash dump or a transcript could pick up.
  if (-not $Password.IsReadOnly()) { $Password.MakeReadOnly() }
  $credential = New-Object System.Data.SqlClient.SqlCredential($User, $Password)
  $connection = New-Object System.Data.SqlClient.SqlConnection($builder.ConnectionString, $credential)
  $connection.Open()
  return $connection
}

function Invoke-SebSqlTable {
  param($Connection, [string]$Sql, [int]$TimeoutSec = 60)
  $command = $Connection.CreateCommand()
  try {
    $command.CommandText = $Sql
    $command.CommandTimeout = $TimeoutSec
    $adapter = New-Object System.Data.SqlClient.SqlDataAdapter $command
    $table = New-Object System.Data.DataTable
    [void]$adapter.Fill($table)
    return , @($table.Rows)
  }
  finally { $command.Dispose() }
}

function Invoke-SebSqlNonQuery {
  param($Connection, [string]$Sql, [int]$TimeoutSec = 0)
  $command = $Connection.CreateCommand()
  try {
    $command.CommandText = $Sql
    $command.CommandTimeout = $TimeoutSec   # 0 = no limit; a BACKUP can take hours
    [void]$command.ExecuteNonQuery()
  }
  finally { $command.Dispose() }
}

# Pull every SQL error number out of a failed call. PowerShell wraps the
# SqlException in a MethodInvocationException, so the real one is down the
# InnerException chain.
# ---------------------------------------------------------------------------
# Progress, emitted as machine-readable lines on stdout.
#
# The console parses these to drive a real progress bar; a human reading the log
# sees them too and they are meant to be legible either way. Deliberately a plain
# text protocol rather than anything structured: the engine has to keep working when
# it is run by hand in a console with nothing parsing it at all.
#
# SQL Server reports backup percentage through informational messages when the
# statement carries WITH STATS. Those arrive on the connection's InfoMessage event,
# not in any result set, so the handler below is the only way to see them.
function Write-SebProgress {
  param([string]$Database, [int]$Percent, [string]$Stage)
  Write-Host ('[PROGRESS] db=' + $Database + ' pct=' + $Percent + ' stage=' + $Stage)
}

function Write-SebStage {
  param([string]$Database, [string]$Stage)
  Write-Host ('[STAGE] db=' + $Database + ' stage=' + $Stage)
}

function Write-SebJob {
  param([int]$Index, [int]$Total, [string]$Database)
  Write-Host ('[JOB] index=' + $Index + ' total=' + $Total + ' db=' + $Database)
}

# Percent messages look like "10 percent processed." in English and are localized
# elsewhere, so the digits are taken and the words ignored.
function Get-SebPercentFromMessage {
  param([string]$Message)
  if ([string]::IsNullOrWhiteSpace($Message)) { return -1 }
  $m = [regex]::Match($Message, '(\d{1,3})\s*(?:percent|%)')
  if (-not $m.Success) { return -1 }
  $v = [int]$m.Groups[1].Value
  if ($v -lt 0 -or $v -gt 100) { return -1 }
  return $v
}

function Get-SebSqlErrorNumbers {
  param($ErrorRecord)
  $ex = $ErrorRecord.Exception
  while ($null -ne $ex -and -not ($ex -is [System.Data.SqlClient.SqlException])) { $ex = $ex.InnerException }
  if ($null -eq $ex) { return , @() }
  $numbers = New-Object System.Collections.ArrayList
  foreach ($e in $ex.Errors) { [void]$numbers.Add([int]$e.Number) }
  return , @($numbers.ToArray())
}

# Decide "this edition cannot compress backups" from the ERROR NUMBER, not the
# text. 1844 is stable across versions; the wording is not - SQL Server 2025 says
# "is not supported on Express Edition (64-bit)" where older servers said "is not
# supported in this edition of SQL Server" - and it is localized besides, so a text
# match fails in two independent ways. Matching text was exactly this bug: every
# backup on Express rethrew instead of falling back, so nothing was ever backed up
# on the one edition this script exists for. The text check survives only as a
# fallback for a driver that hands back no error collection.
function Test-SebCompressionUnsupported {
  param([int[]]$Numbers = @(), [string]$Message = '')
  if ($Numbers -contains 1844) { return $true }
  if ($Message -match '(?i)compression.*not supported') { return $true }
  return $false
}

# 4214 = no current full backup: the log chain has no base yet. A pure predicate,
# mirroring Test-SebCompressionUnsupported, so the decision is testable without SQL.
function Test-SebLogNeedsBase {
  param([int[]]$Numbers = @())
  return ($Numbers -contains 4214)
}

# Probe the edition up front so the first backup of a pass is not a guaranteed
# failure. EngineEdition 4 is Express, which has no backup compression at all.
function Get-SebEngineEdition {
  param($Connection)
  $rows = Invoke-SebSqlTable -Connection $Connection -Sql "SELECT CAST(SERVERPROPERTY('EngineEdition') AS int) AS e"
  if (@($rows).Count -eq 0) { return 0 }
  $value = Get-SebValue $rows[0].e
  if ($null -eq $value) { return 0 }
  return [int]$value
}

# The BACKUP statement as a pure string, so the exact WITH clause is unit-testable.
# Kind: full | diff | log. Compress adds COMPRESSION (callers turn it off and retry
# on editions - like Express - that reject it).
function Get-SebBackupSql {
  param(
    [ValidateSet('full', 'diff', 'log')]
    [string]$Kind,
    [string]$Database,
    [string]$TargetFile,
    [bool]$Compress = $false
  )
  $quoted = Get-SebQuotedName $Database
  $literal = Get-SebSqlLiteral $TargetFile
  $label = Get-SebSqlLiteral ($Database + ' ' + $Kind + ' backup')
  # STATS makes SQL emit a percentage as it goes; without it the connection stays
  # silent until the backup finishes and there is nothing to show.
  $with = @('INIT', 'FORMAT', 'CHECKSUM', 'STATS = 5', ('NAME = ' + $label))
  if ($Kind -eq 'diff') { $with = @('DIFFERENTIAL') + $with }
  if ($Compress) { $with = $with + @('COMPRESSION') }
  $verb = 'BACKUP DATABASE'
  if ($Kind -eq 'log') { $verb = 'BACKUP LOG' }
  return ('{0} {1} TO DISK = {2} WITH {3}' -f $verb, $quoted, $literal, ($with -join ', '))
}

# Subscribe to InfoMessage, run a body, and ALWAYS unsubscribe. Forgetting the remove
# leaks a delegate on the connection, and the connection is reused for every database in
# a pass: a leaked handler fires again on the next database's BACKUP and, because it
# reads the script-scoped current database, duplicates that database's [PROGRESS] lines -
# once more for every stale handler, so the noise grows across the pass. Pairing add and
# remove in one try/finally makes the removal run on every exit - a value, an early
# return, or a throw. Kept as its own function so the pairing is testable with a fake
# connection that counts add_InfoMessage/remove_InfoMessage, without a live SQL Server.
function Invoke-SebWithInfoHandler {
  param($Connection, $Handler, [scriptblock]$Body)
  $Connection.add_InfoMessage($Handler)
  try { & $Body }
  finally { $Connection.remove_InfoMessage($Handler) }
}

function Invoke-SebBackupDatabase {
  param($Connection, [string]$Database, [string]$TargetFile, [ValidateSet('full','diff')][string]$Kind = 'full')
  $compress = ($script:SebCompression -ne 'off')
  $sql = Get-SebBackupSql -Kind $Kind -Database $Database -TargetFile $TargetFile -Compress $compress
  $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] {
    param($eventSender, $eventArgs)
    $pct = Get-SebPercentFromMessage $eventArgs.Message
    if ($pct -ge 0) { Write-SebProgress -Database $script:SebProgressDb -Percent $pct -Stage ('backup-' + $script:SebProgressKind) }
  }
  $script:SebProgressDb = $Database
  $script:SebProgressKind = $Kind
  # The whole attempt - first try, error classification, and the uncompressed retry -
  # runs inside the handler wrapper so the delegate is removed on every one of those
  # exit paths, not only after the fallback retry the way it once was.
  Invoke-SebWithInfoHandler -Connection $Connection -Handler $handler -Body {
    try {
      Invoke-SebSqlNonQuery -Connection $Connection -Sql $sql
      if ($script:SebCompression -eq 'unknown') { $script:SebCompression = 'on' }
      return
    }
    catch {
      $numbers = Get-SebSqlErrorNumbers $_
      $message = $_.Exception.Message
      # 3201 is "Cannot open backup device". On this script that is almost always the
      # SQL service account lacking rights on the staging folder, which is worth
      # saying outright rather than leaving as "Operating system error 5".
      if ($numbers -contains 3201) {
        throw ("SQL Server cannot write '$TargetFile'. The .bak is created by the SQL Server service " +
          "account, not by whoever runs this script, so that account needs Modify on the staging " +
          "folder. Re-run -Setup, which grants it and then proves it. Original error: " + $message)
      }
      if ($script:SebCompression -eq 'off') { throw }
      if (-not (Test-SebCompressionUnsupported -Numbers $numbers -Message $message)) { throw }
      $script:SebCompression = 'off'
      Write-SebLog 'this edition has no backup compression - continuing uncompressed' 'INFO'
    }
    $sql = Get-SebBackupSql -Kind $Kind -Database $Database -TargetFile $TargetFile -Compress $false
    Invoke-SebSqlNonQuery -Connection $Connection -Sql $sql
  }
}

# BACKUP LOG. Error 4214 ("no current database backup") means the log chain has no
# base yet - the caller anchors with a full and retries. Everything else propagates.
function Invoke-SebBackupLog {
  param($Connection, [string]$Database, [string]$TargetFile)
  $sql = Get-SebBackupSql -Kind 'log' -Database $Database -TargetFile $TargetFile -Compress $false
  try { Invoke-SebSqlNonQuery -Connection $Connection -Sql $sql }
  catch {
    $numbers = Get-SebSqlErrorNumbers $_
    if (Test-SebLogNeedsBase -Numbers $numbers) {
      # 4214 = no current full backup: the log chain has no base yet. Signal the caller
      # (by string - one internal signal needs no custom exception type) to anchor + retry.
      Write-SebLog ('a log backup found no base backup - the caller will anchor with a full') 'INFO'
      throw 'SEB_LOG_NO_BASE'
    }
    throw
  }
}

function Get-SebRecoveryFullSql {
  param([string]$Database)
  return ('ALTER DATABASE {0} SET RECOVERY FULL' -f (Get-SebQuotedName $Database))
}

function Test-SebNeedsRecoveryFull {
  param([string]$Model)
  return ($Model -ne 'FULL')
}

function Get-SebRecoveryModelSql {
  param([string]$Database)
  return ('SELECT recovery_model_desc AS m FROM sys.databases WHERE name = {0}' -f (Get-SebSqlLiteral $Database))
}

# No rows, or a row whose model is NULL (offline/inaccessible), both mean "we cannot see
# it," which must read the same as already-FULL: do nothing to it. Get-SebValue turns
# DBNull into $null so the [string] cast below never sees DBNull (which stringifies to '').
function Get-SebRecoveryModelFromRows {
  param([object[]]$Rows = @())
  $raw = if (@($Rows).Count -gt 0) { Get-SebValue $Rows[0].m } else { $null }
  if ($null -eq $raw) { return 'FULL' }
  return [string]$raw
}

# Idempotent. Reads the model, changes it only if needed, and returns $true when it
# changed (so the caller knows a fresh anchoring full is now required).
function Set-SebRecoveryFull {
  param($Connection, [string]$Database)
  $rows = Invoke-SebSqlTable -Connection $Connection -Sql (Get-SebRecoveryModelSql -Database $Database)
  $model = Get-SebRecoveryModelFromRows -Rows $rows
  if (-not (Test-SebNeedsRecoveryFull -Model $model)) { return $false }
  Invoke-SebSqlNonQuery -Connection $Connection -Sql (Get-SebRecoveryFullSql -Database $Database)
  Write-SebLog ('recovery model of {0} set to FULL' -f $Database) 'INFO'
  return $true
}

function Test-SebBackupFile {
  param($Connection, [string]$TargetFile)
  $sql = 'RESTORE VERIFYONLY FROM DISK = {0} WITH CHECKSUM' -f (Get-SebSqlLiteral $TargetFile)
  Invoke-SebSqlNonQuery -Connection $Connection -Sql $sql
}

# =====================================================================
# Copy and retention
# =====================================================================

function Copy-SebVerified {
  param([string]$Source, [string]$Destination, [switch]$NoHash)
  Import-SebShippedModule -Command 'Get-FileHash' -Module 'Microsoft.PowerShell.Utility'
  $dir = Split-Path -Parent $Destination
  if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
  Copy-Item -LiteralPath $Source -Destination $Destination -Force

  $sourceLength = (Get-Item -LiteralPath $Source).Length
  $destLength = (Get-Item -LiteralPath $Destination).Length
  if ($sourceLength -ne $destLength) {
    throw ('copy of {0} is {1} bytes, source is {2}' -f $Destination, $destLength, $sourceLength)
  }
  if ($NoHash) { return }

  $sourceHash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
  $destHash = (Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash
  if ($sourceHash -ne $destHash) { throw ('copy of {0} does not match the source hash' -f $Destination) }
}

# Zip a single file (entry named after the source leaf). In-box System.IO.Compression,
# NOT Compress-Archive (its ~2GB limit fails large .bak). CreateEntryFromFile streams;
# .NET selects Zip64 automatically for entries over 4GB.
function Compress-SebFile {
  param([string]$Source, [string]$Destination)
  # ZipArchiveMode/CompressionLevel live in System.IO.Compression, NOT in
  # System.IO.Compression.FileSystem (that one only adds the ZipFile/ZipFileExtensions
  # static helpers). PowerShell's type resolution does not walk assembly references, so
  # loading only the FileSystem assembly leaves ZipArchiveMode unresolved - both are
  # needed, and Add-Type is idempotent so loading either twice in a process is harmless.
  Add-Type -AssemblyName System.IO.Compression
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
  $entry = Split-Path -Leaf $Source
  $zip = [System.IO.Compression.ZipFile]::Open($Destination, [System.IO.Compression.ZipArchiveMode]::Create)
  try { [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $Source, $entry, [System.IO.Compression.CompressionLevel]::Optimal) }
  finally { $zip.Dispose() }
}

# Extract the single entry of a .zip to a plain file.
function Expand-SebFile {
  param([string]$Source, [string]$Destination)
  # Same split-assembly reason as Compress-SebFile: load both.
  Add-Type -AssemblyName System.IO.Compression
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $zip = [System.IO.Compression.ZipFile]::OpenRead($Source)
  try {
    $entries = @($zip.Entries)
    if ($entries.Count -eq 0) { throw ('the archive is empty: {0}' -f $Source) }
    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], $Destination, $true)
  }
  finally { $zip.Dispose() }
}

# The slot an encrypted restore source must sit in, from where it is under the share ($null for a lone file
# outside the share). Three cases: a valid slot (checked), under the share but in no valid slot (refused once
# established - it was moved), wholly outside the share (name + sidecar only).
function Get-SebEncRestoreExpected {
  param([string]$File, [string]$SharePath)
  $expected = Resolve-SebExpectedFromPath -Path $File -SharePath $SharePath
  # Unconditional, and deliberately NOT gated on the EncryptBackups toggle or "established" state: this runs only
  # for a .enc file being restored, and a .enc that sits UNDER the share but in no valid slot was relocated there -
  # a relocation attack whether or not encryption is currently switched on. A file wholly OUTSIDE the share is a
  # lone file ($expected stays $null, no throw) and is still checked by its name and sidecar.
  if ($null -eq $expected -and (Test-SebPathUnderShare -Path $File -SharePath $SharePath)) {
    throw ('{0} is under the backup share but not in a recognized <host>\<instance>\<database>\<kind> slot - it was moved, and was not restored' -f (Split-Path -Leaf $File))
  }
  return $expected
}

# Ensure a local PLAIN backup file to restore from: a .zip source is expanded into StagingDir
# and the plain path returned; a plain source is returned unchanged (no copy, no decompress).
# The expanded file lands in StagingDir so it is readable by the SQL service account (the same
# account RESTORE runs as) and is cleaned up by the caller after the restore.
function Resolve-SebRestoreSource {
  param([string]$File, [string]$StagingDir, [hashtable]$Keyring, [string]$SharePath = '', [bool]$Established = $false, [bool]$AllowUnencryptedSource = $false, [hashtable]$ExpectedSlot = $null)
  # While encryption is on a plain or .zip source has no authentication at all: it could be
  # a substituted file. Refuse it unless the operator says so (-AllowUnencryptedSource).
  if ($Established -and -not $AllowUnencryptedSource -and $File -notlike '*.enc') {
    throw ('{0} is not encrypted, and encryption is on (or a key was imported) for this instance - refusing an unauthenticated restore source. Pass -AllowUnencryptedSource to restore it anyway.' -f (Split-Path -Leaf $File))
  }
  if ($File -notlike '*.zip' -and $File -notlike '*.enc') { return $File }
  if (-not (Test-Path -LiteralPath $StagingDir)) { [void](New-Item -ItemType Directory -Path $StagingDir -Force) }
  $current = $File
  if ($current -like '*.enc') {
    # Decrypt (verify first) into the SQL-readable folder, then carry on with what was inside.
    # Ask the platform first: below .NET 4.7.2 the decrypt dies with a constructor-not-found error, and
    # the operator of the host being rebuilt should hear why before any key is read.
    Assert-SebDotNet
    if ($null -eq $Keyring) {
      try { $Keyring = Read-SebKeyring }
      catch { throw ('{0} is encrypted, and the keys are readable only by administrators - run this from an elevated console' -f (Split-Path -Leaf $File)) }
    }
    $decrypted = Join-Path $StagingDir ([System.IO.Path]::GetFileNameWithoutExtension($current))   # strips .enc
    # A caller that knows which database it asked for says so ($ExpectedSlot). Otherwise the slot comes from
    # where the file sits under the share; a file outside the share layout has none.
    $expected = $ExpectedSlot
    if ($null -eq $expected) { $expected = Get-SebEncRestoreExpected -File $current -SharePath $SharePath }
    Unprotect-SebFile -Source $current -Destination $decrypted -Keyring $Keyring -Expected $expected
    $current = $decrypted
  }
  if ($current -like '*.zip') {
    $plain = Join-Path $StagingDir ([System.IO.Path]::GetFileNameWithoutExtension($current))  # strips the trailing .zip
    Expand-SebFile -Source $current -Destination $plain
    if ($current -ne $File) { Remove-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue }   # the decrypted zip was a step on the way
    $current = $plain
  }
  return $current
}

# A restore-side source SQL can read: a .zip is expanded into a fresh temp folder the SQL
# service account is granted read on (a temp folder grants it nothing by default); a plain
# file is used where it is. Shared by -RestoreInspect, -RestoreVerify and -RestoreRun -
# inspect and verify used to hand the .zip straight to RESTORE FILELISTONLY/VERIFYONLY,
# so every compressed set in the restore window read as "SQL cannot read this file".
# The caller removes .TempDir (Remove-SebRestoreSource) when done.
function Get-SebRestoreSource {
  param($Connection, [string]$File, [string]$SharePath = '', [bool]$Established = $false, [bool]$AllowUnencryptedSource = $false)
  if ($Established -and -not $AllowUnencryptedSource -and $File -notlike '*.enc') {
    throw ('{0} is not encrypted, and encryption is on (or a key was imported) for this instance - refusing an unauthenticated restore source. Pass -AllowUnencryptedSource to restore it anyway.' -f (Split-Path -Leaf $File))
  }
  $dir = Join-Path $env:TEMP ('seb-restore-' + [Guid]::NewGuid().ToString('N'))
  if ($File -like '*.zip' -or $File -like '*.enc') {
    [void](New-Item -ItemType Directory -Path $dir -Force)
    $svcAcct = Get-SebSqlServiceAccount -Connection $Connection
    if (-not [string]::IsNullOrWhiteSpace($svcAcct)) {
      try { Set-SebStagingAcl -Path $dir -SqlAccount $svcAcct -AlsoGrant @([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) }
      catch { Write-SebLog ('could not grant the SQL service account read on the restore temp folder: {0}' -f $_.Exception.Message) 'WARN' }
    }
  }
  try { $source = Resolve-SebRestoreSource -File $File -StagingDir $dir -SharePath $SharePath -Established $Established -AllowUnencryptedSource $AllowUnencryptedSource }
  catch {
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    throw
  }
  return [pscustomobject]@{ Source = $source; TempDir = $dir }
}

function Remove-SebRestoreSource {
  param($Prepared)
  if ($null -ne $Prepared -and (Test-Path -LiteralPath $Prepared.TempDir)) {
    Remove-Item -LiteralPath $Prepared.TempDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Get-SebFolderFacts {
  param([string]$Directory)
  if (-not (Test-Path -LiteralPath $Directory)) { return @() }
  $items = Get-ChildItem -LiteralPath $Directory -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -cmatch '\.(bak|dif|trn)(\.zip)?(\.enc)?$' }
  $facts = foreach ($item in $items) {
    [pscustomobject]@{
      Name      = $item.Name
      FullName  = $item.FullName
      Timestamp = (Get-SebStampFromName -Name $item.Name -Fallback $item.LastWriteTime)
    }
  }
  # NO unary comma here. Every caller wraps this in @(...), and @( ,@(x) ) yields an
  # array whose single element is the array - so Count is 1 however many files there
  # are, nothing ever exceeds HourlyKeep, and retention silently never runs. Plain
  # @($facts) is correct for zero, one and many under a caller that wraps.
  return @($facts)
}

# A staged .bak must not be deleted while a pending copy still points at it - that
# is the only source for a copy the share has not accepted yet. This can bite when
# two passes land in the same second (a manual -Run right after a scheduled one):
# the stamp has one-second resolution, so the second pass reuses the staged name,
# and deleting after its own copy succeeds takes the first pass's source with it.
# The pass reads Pending back out of state.json and copies staged files to the
# destinations it names. Trusting that turns a writable state file into a "copy this
# anywhere, as SYSTEM" primitive - so the paths are checked against the configured
# folders instead, and anything outside them is refused and reported rather than
# quietly honoured. Validating what is read beats locking who can write it: it holds
# even if the file is tampered with by something that CAN write it.
function Test-SebPendingEntry {
  param([string]$Staged, [string]$Dest, [string]$StagingPath, [string]$SharePath)
  if ([string]::IsNullOrWhiteSpace($Staged) -or [string]::IsNullOrWhiteSpace($Dest)) { return $false }
  if ([string]::IsNullOrWhiteSpace($StagingPath) -or [string]::IsNullOrWhiteSpace($SharePath)) { return $false }
  # '..' as a path SEGMENT is traversal; inside a name ('my..db') it is a legal database
  # name whose pending copies must not be refused and swept.
  foreach ($p in @($Staged, $Dest)) { if (@($p -split '[\\/]') -contains '..') { return $false } }
  # The trailing separator is the whole point: without it 'C:\StagingEvil\x.bak'
  # starts with 'C:\Staging' as a plain string and walks straight through.
  $stagedRoot = $StagingPath.TrimEnd('\') + '\'
  $destRoot = $SharePath.TrimEnd('\') + '\'
  if (-not $Staged.StartsWith($stagedRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
  if (-not $Dest.StartsWith($destRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
  return $true
}

function Test-SebStagedStillNeeded {
  param([string]$Staged, [object[]]$Pending = @())
  foreach ($item in $Pending) {
    if ($null -eq $item) { continue }
    if ([string]$item.Staged -eq $Staged) { return $true }
  }
  return $false
}

function Remove-SebNamed {
  param([string]$Directory, [string[]]$Names)
  foreach ($name in @($Names)) {
    $path = Join-Path $Directory $name
    try {
      Remove-Item -LiteralPath $path -Force -ErrorAction Stop
      Write-SebLog ('pruned {0}' -f $path)
    }
    catch {
      Write-SebLog ('could not prune {0}: {1}' -f $path, $_.Exception.Message) 'WARN'
    }
    # A compressed backup carries a .meta.json sidecar; prune it with its backup so the
    # share does not accumulate orphaned sidecars. No-op for a plain backup (no sidecar).
    # Only once the backup itself is gone: a .zip that could not be deleted keeps its
    # sidecar, or the catalogue can no longer read it and it is never pruned again.
    $meta = Get-SebSidecarName $path
    if (-not (Test-Path -LiteralPath $path) -and (Test-Path -LiteralPath $meta)) { Remove-Item -LiteralPath $meta -Force -ErrorAction SilentlyContinue }
  }
}

# Drain a Pending list once: for each {Staged,Dest} whose paths both stay inside the
# configured staging and share folders (Test-SebPendingEntry - a writable state file is
# otherwise a "copy anywhere as SYSTEM" primitive), copy the staged file to its destination.
# Returns the entries that still could not be copied, to be written back to state and retried
# next run. File I/O only - no SQL, no state access - so the -BackupLog pass and the data pass
# can share it and it is unit testable. Mirrors the drain Invoke-SebPass runs inline up top.
function Sync-SebPending {
  param([object[]]$Pending = @(), [string]$StagingPath, [string]$SharePath, [switch]$NoHash)
  $still = New-Object System.Collections.ArrayList
  foreach ($item in $Pending) {
    if ($null -eq $item) { continue }
    $staged = [string]$item.Staged
    $dest = [string]$item.Dest
    if (-not (Test-SebPendingEntry -Staged $staged -Dest $dest -StagingPath $StagingPath -SharePath $SharePath)) {
      Write-SebLog ('refusing a pending entry that points outside the configured folders: {0} -> {1}' -f $staged, $dest) 'WARN'
      continue
    }
    if (-not (Test-Path -LiteralPath $staged)) { continue }
    try {
      Copy-SebVerified -Source $staged -Destination $dest -NoHash:$NoHash
      Write-SebLog ('recovered {0}' -f $dest)
    }
    catch {
      Write-SebLog ('still cannot copy {0}: {1}' -f $dest, $_.Exception.Message) 'WARN'
      [void]$still.Add($item)
    }
  }
  return @($still.ToArray())
}

# Copy one freshly-staged backup to the share, or record it for the next run's drain. On
# success the staged file is removed (unless a still-pending entry names it too); on failure
# it is kept in staging and added to $PendingList as {Staged,Dest,Database,Kind}. The
# -BackupLog pass calls this for its log copy and its anchoring-full copy, so a share that
# refuses either leaves it recorded and retryable instead of orphaning a .trn whose BACKUP
# LOG already truncated the chain. Mirrors the copy-or-pend block in Invoke-SebPass.
function Save-SebCopyOrPend {
  param([string]$Staged, [string]$Dest, [string]$Database, [string]$Kind, $PendingList, [switch]$NoHash)
  try {
    Copy-SebVerified -Source $Staged -Destination $Dest -NoHash:$NoHash
    Write-SebLog ('copied to {0}' -f $Dest)
    if (Test-SebStagedStillNeeded -Staged $Staged -Pending @($PendingList.ToArray())) {
      Write-SebLog ('keeping {0} in staging - an earlier copy of it is still waiting for the share' -f $Staged)
    }
    else {
      Remove-Item -LiteralPath $Staged -Force -ErrorAction SilentlyContinue
    }
  }
  catch {
    Write-SebLog ('share copy failed for {0}: {1} - kept in staging for the next run' -f $Dest, $_.Exception.Message) 'WARN'
    [void]$PendingList.Add([pscustomobject]@{ Staged = $Staged; Dest = $Dest; Database = $Database; Kind = $Kind })
  }
}

# Artifacts to publish to the share for one verified plain staged backup. Off -> just the
# plain file. On -> the .zip plus its .meta.json sidecar (LSN facts read from the plain file
# BEFORE zipping, so the catalogue can read them without decompressing). Returns @({Src;Name})
# in copy order; the plain staged file is left for the caller's own staged cleanup. HeaderReader
# is injectable for testing; it defaults to a real RESTORE HEADERONLY of the plain file.
function Get-SebPublishSet {
  param($Connection, [string]$StagedPlain, [string]$PlainName, [string]$Kind, [bool]$Compress, [scriptblock]$HeaderReader,
        [bool]$Encrypt = $false, [byte[]]$EncryptKey,
        [string]$HostName = '', [string]$InstanceLabel = '', [string]$Database = '', [string]$PlainBackupName = '')
  if (-not $Compress -and -not $Encrypt) {
    return @([pscustomobject]@{ Src = $StagedPlain; Name = $PlainName })
  }
  if (-not $HeaderReader) { $HeaderReader = { param($c, $f, $k) Get-SebRestoreHeaderFacts -Connection $c -File $f -Kind $k } }
  if ([string]::IsNullOrEmpty($PlainBackupName)) { $PlainBackupName = $PlainName }
  # Facts from the PLAIN file: neither a .zip nor ciphertext can be read by RESTORE
  # HEADERONLY, so the sidecar is the catalogue's only view of what is inside.
  $facts = & $HeaderReader $Connection $StagedPlain $Kind
  # The sidecar bytes are built ONCE, before anything is encrypted: their hash is bound into the
  # encrypted file's context, and the very same bytes are what is written to disk below.
  $sidecarBytes = [System.Text.Encoding]::ASCII.GetBytes([string](Get-SebSidecarJson -Facts $facts))
  $src = $StagedPlain
  $name = $PlainName
  if ($Compress) {
    $stagedZip = $StagedPlain + '.zip'
    Compress-SebFile -Source $StagedPlain -Destination $stagedZip
    $src = $stagedZip
    $name = Get-SebCompressedName $PlainName
  }
  if ($Encrypt) {
    # Compress first, then encrypt: ciphertext does not compress. The zip was only ever a
    # step on the way - it is not published, so it goes as soon as its .enc exists.
    $stagedEnc = $src + '.enc'
    # Host/instance/db are the same safe names that form the share folders, so the restore side's
    # path-derived slot equals what is bound here.
    $ctxLine = Get-SebEncContextLine -Ctx @{
      Host = (Get-SebSafeName $HostName); Instance = (Get-SebSafeName $InstanceLabel); Db = (Get-SebSafeName $Database)
      PlainName = $PlainBackupName; SidecarHash = (Get-SebSha256Hex $sidecarBytes)
    }
    $ctxBytes = [System.Text.Encoding]::UTF8.GetBytes($ctxLine)
    # Guard: a context that does not survive the byte round trip would make this backup unrestorable.
    $ctxBack = [System.Text.Encoding]::UTF8.GetString($ctxBytes)
    if ($ctxBack -cne $ctxLine) {
      $badField = 'context'
      foreach ($fk in @(@('Host', $HostName), @('Instance', $InstanceLabel), @('Database', $Database), @('PlainName', $PlainBackupName))) {
        $fv = [string]$fk[1]
        if ([System.Text.Encoding]::UTF8.GetString([System.Text.Encoding]::UTF8.GetBytes($fv)) -cne $fv) { $badField = $fk[0]; break }
      }
      throw ('the encryption context field {0} does not survive UTF-8 encoding - the backup would not be restorable' -f $badField)
    }
    Protect-SebFile -Source $src -Destination $stagedEnc -Key $EncryptKey -Context $ctxBytes
    if ($Compress) { Remove-Item -LiteralPath $src -Force -ErrorAction SilentlyContinue }
    $src = $stagedEnc
    $name = $name + '.enc'
  }
  $stagedMeta = Get-SebSidecarName $src
  [System.IO.File]::WriteAllBytes($stagedMeta, $sidecarBytes)   # byte-exact: what was hashed is what lands
  return @(
    [pscustomobject]@{ Src = $src;        Name = $name }
    [pscustomobject]@{ Src = $stagedMeta; Name = (Get-SebSidecarName $name) }
  )
}

# Staged log backups no pending entry accounts for. BACKUP LOG has already truncated the
# chain for each of these, so sweeping one away leaves a permanent point-in-time gap on the
# share. They appear when a pass dies between BACKUP LOG and recording its copy - an
# exception while compressing (staging disk full) or the task killed at its time limit,
# since Pending is only written at the end of a pass. Each is returned as a pending entry
# for its database's log folder, so the drain ships it instead of the sweep deleting it.
# A plain .trn wins over a .trn.zip of the same backup (the zip may be half-written); a
# lone .trn.zip is complete (the plain file is only removed after zipping) and travels
# with its sidecar.
function Get-SebOrphanLogEntries {
  param([string]$StagingPath, [string[]]$KeepPaths = @(), [string]$Root, [string]$HostName, [string]$InstanceLabel,
        [bool]$Encrypt = $false)
  $out = New-Object System.Collections.ArrayList
  $files = @(Get-ChildItem -LiteralPath $StagingPath -File -ErrorAction SilentlyContinue)
  $plainNames = @($files | Where-Object { $_.Name -match '\.trn$' } | ForEach-Object { $_.Name })
  foreach ($f in $files) {
    # A processed copy is .trn.zip, .trn.enc or .trn.zip.enc; a plain .trn has no suffix.
    if ($f.Name -notmatch '^(.+)_\d{8}-\d{6}\.trn((?:\.zip)?(?:\.enc)?)$') { continue }
    $safeDb = $Matches[1]
    $suffix = $Matches[2]
    $isProcessed = ($suffix -ne '')
    # Encryption on: only ciphertext may leave staging. A non-.enc orphan (a plain .trn, or a
    # .trn.zip - a zip is not encryption) is tagged Hold so the pass keeps it and alerts, never
    # letting the drain Copy-SebVerified it to the share (and on to the immutable offsite copy).
    $hold = ($Encrypt -and ($suffix -notlike '*.enc'))
    if (@($KeepPaths) -contains $f.FullName) { continue }
    # a processed copy of it is already pending: shipping the plain file too would put the backup on the share twice
    if (-not $isProcessed -and @(@('.zip', '.enc', '.zip.enc') | Where-Object { @($KeepPaths) -contains ($f.FullName + $_) }).Count -gt 0) { continue }
    # the plain file wins over any processed copy of it - that copy may be half-written
    if ($isProcessed -and ($plainNames -contains $f.Name.Substring(0, $f.Name.Length - $suffix.Length))) { continue }
    # an intermediate .zip whose .zip.enc exists was only a step on the way
    if ($suffix -eq '.zip' -and (Test-Path -LiteralPath ($f.FullName + '.enc'))) { continue }
    $logDir = Get-SebBackupPath -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Database $safeDb -Kind 'log'
    [void]$out.Add([pscustomobject]@{ Staged = $f.FullName; Dest = (Join-Path $logDir $f.Name); Database = $safeDb; Kind = 'log'; Hold = $hold })
    if ($isProcessed) {
      $meta = Get-SebSidecarName $f.FullName
      if ((Test-Path -LiteralPath $meta) -and @($KeepPaths) -notcontains $meta) {
        [void]$out.Add([pscustomobject]@{ Staged = $meta; Dest = (Join-Path $logDir (Get-SebSidecarName $f.Name)); Database = $safeDb; Kind = 'log'; Hold = $hold })
      }
    }
  }
  return @($out.ToArray())
}

# Remove staged backup artifacts (.bak/.dif/.trn, their .zip variants, and .meta.json
# sidecars) that no pending copy still points at - a backstop for the copy path's own
# cleanup, run before a pass stages new files. Never removes a path in KeepPaths (a staged
# source a still-pending entry needs). Case-insensitive on the extension so a differently-
# cased staged name is not missed by a destructive sweep.
function Clear-SebStagedExcept {
  param([string]$StagingPath, [string[]]$KeepPaths = @())
  Get-ChildItem -LiteralPath $StagingPath -File -ErrorAction SilentlyContinue |
    Where-Object { ($_.Name -match '\.(bak|dif|trn)(\.zip)?(\.enc)?$' -or $_.Name -match '\.meta\.json$') -and $KeepPaths -notcontains $_.FullName } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}

# =====================================================================
# The pass
# =====================================================================

function Get-SebMutex {
  # Global\ needs SeCreateGlobalPrivilege, which SYSTEM has and an unelevated
  # operator does not. Fall back rather than refuse to run by hand.
  # -WaitSeconds: the data pass waits out a short log pass instead of losing its whole
  # interval (at boot the two tasks fire together); the 15-minute log pass keeps 0.
  # -Shared: for a lock held across accounts (SYSTEM's scheduled run and an administrator's own). It is created
  # open to both, and one this account may not open counts as held - never side-stepped through Local\.
  param([int]$WaitSeconds = 0, [string]$Name = 'SqlExpressBackup', [switch]$Shared)
  $security = $null
  if ($Shared) {
    $security = New-Object System.Security.AccessControl.MutexSecurity
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544', [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) {
      $security.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule((New-Object System.Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'Allow')))
    }
  }
  foreach ($prefix in @('Global\', 'Local\')) {
    $mutex = $null
    try {
      $created = $false
      # .NET Core (PowerShell 7) has no constructor that takes the security; MutexAcl is its way to do the same.
      if ($null -ne $security -and $PSVersionTable.PSEdition -eq 'Core') { $mutex = [System.Threading.MutexAcl]::Create($true, ($prefix + $Name), [ref]$created, $security) }
      elseif ($null -ne $security) { $mutex = New-Object System.Threading.Mutex($true, ($prefix + $Name), [ref]$created, $security) }
      else { $mutex = New-Object System.Threading.Mutex($true, ($prefix + $Name), [ref]$created) }
      if (-not $created) {
        $held = $mutex.WaitOne([TimeSpan]::FromSeconds($WaitSeconds))
        if (-not $held) { $mutex.Dispose(); return $null }
      }
      return $mutex
    }
    catch [System.Threading.AbandonedMutexException] {
      # The last holder died without releasing (a task killed at its time limit). The
      # wait still granted ownership - take it, rather than falling through to a Local\
      # mutex no other session shares, which would be no exclusion at all.
      Write-SebLog 'the previous backup pass ended without releasing its lock - taking it over' 'WARN'
      return $mutex
    }
    catch {
      $denied = ($_.Exception -is [System.UnauthorizedAccessException]) -or ($_.Exception.InnerException -is [System.UnauthorizedAccessException])
      if ($Shared -and $denied) { return $null }
      continue
    }
  }
  return $null
}

# How many hours old the newest full backup in a folder's facts is, as of Now. Infinity
# when there is no full yet, so Get-SebBackupKindDue always reads that as "a full is due."
# Only .bak entries count, plain or the .bak.zip a compressed pass writes - a .dif or
# .trn sitting in the same folder facts is not a base, zipped or not.
function Get-SebHoursSinceNewestFull {
  param([object[]]$Facts = @(), [datetime]$Now)
  $fulls = @($Facts | Where-Object { $_.Name -match '\.bak(\.zip)?(\.enc)?$' })
  if ($fulls.Count -eq 0) { return [double]::PositiveInfinity }
  $newest = @($fulls | Sort-Object Timestamp)[-1]
  return ($Now - $newest.Timestamp).TotalHours
}

# Which kind of backup a data pass should take: a full when the newest full is at least
# FullEveryHours old (or none exists), otherwise a differential off that full.
function Get-SebBackupKindDue {
  param([double]$HoursSinceFull, [int]$FullEveryHours = 24)
  if ($HoursSinceFull -ge $FullEveryHours) { return 'full' }
  return 'diff'
}

# Map a -BackupLog tally to a process exit code, exactly as Invoke-SebPass maps a data pass:
# nothing succeeded although something was attempted is a total failure (2); a copy still
# pending or a database that failed alongside a success is partial (1); a clean run - including
# "nothing was FULL recovery this cycle" (0 succeeded, 0 failed) - is ok (0). A pending copy is
# NOT success: the log was taken but the offsite copy, the whole point, has not happened yet.
function Get-SebLogPassExitCode {
  param([int]$Succeeded, [int]$Failed, [int]$Pending)
  if ($Succeeded -eq 0 -and $Failed -gt 0) { return 2 }
  if ($Failed -gt 0 -or $Pending -gt 0) { return 1 }
  return 0
}

# A database waiting on LOG_BACKUP with its log file most of the way full is the
# transaction log growing because nothing has truncated it yet - exactly what Full
# recovery without a running log-backup task looks like. Any OTHER wait (or the same
# wait below threshold) is a different problem and not this warning's job to catch.
# Pure so the threshold boundary is provable without a real database anywhere near full.
function Get-SebLogGrowthWarning {
  param([string]$Wait, [double]$UsedPct, [double]$ThresholdPct = 70)
  return ($Wait -eq 'LOG_BACKUP' -and $UsedPct -ge $ThresholdPct)
}

# Pull one database's "Log Space Used (%)" out of a DBCC SQLPERF(LOGSPACE) row set.
# Returns 0 when the database isn't found or the value is null (no false warning).
function Get-SebLogSpaceUsedPct {
  param([object[]]$Rows = @(), [string]$Database)
  foreach ($r in $Rows) {
    if ([string](Get-SebValue $r.'Database Name') -eq $Database) {
      return [double](Get-SebValue $r.'Log Space Used (%)')
    }
  }
  return 0
}

# Summarize one database's backup chain from its share folder facts (each an object
# with a .Timestamp, as Get-SebFolderFacts returns). RPO is whole minutes since the
# newest log - or since the newest full when there is no log yet, since that full IS
# the most recent recovery point in that case. Health names the shapes that matter
# operationally: nothing on the share at all, a log with no full underneath it to
# restore onto first (the base full was deleted or never taken), a full sitting alone
# waiting on its first log, or an ordinary chain. Pure so the RPO and health boundaries
# are provable without a share, a database, or a clock anywhere near real.
function Get-SebChainSummary {
  param([object[]]$Fulls = @(), [object[]]$Diffs = @(), [object[]]$Logs = @(), [datetime]$Now)
  $lastFull = $null; $lastDiff = $null; $lastLog = $null
  if (@($Fulls).Count -gt 0) { $lastFull = (@($Fulls | Sort-Object Timestamp)[-1]).Timestamp }
  if (@($Diffs).Count -gt 0) { $lastDiff = (@($Diffs | Sort-Object Timestamp)[-1]).Timestamp }
  if (@($Logs).Count  -gt 0) { $lastLog  = (@($Logs  | Sort-Object Timestamp)[-1]).Timestamp }
  $rpoAnchor = $lastLog
  if ($null -eq $rpoAnchor) { $rpoAnchor = $lastFull }
  $rpoMin = -1
  if ($null -ne $rpoAnchor) { $rpoMin = [int][math]::Round(($Now - $rpoAnchor).TotalMinutes) }
  $health = 'ok'
  if ($null -eq $lastFull) {
    if ($null -ne $lastLog -or $null -ne $lastDiff) { $health = 'no base full' } else { $health = 'no backups' }
  }
  elseif ($null -eq $lastLog) { $health = 'no logs yet' }
  return [pscustomobject]@{ LastFull = $lastFull; LastDiff = $lastDiff; LastLog = $lastLog; RpoMinutes = $rpoMin; Health = $health }
}

# The -BackupLog task: one transaction-log backup of every FULL-recovery user database,
# staged locally then copied to the share's log/ folder. If a database has no base yet
# (SEB_LOG_NO_BASE), anchor it with a full first, then retry the log.
#
# One database's failure does not abort the rest of the pass (mirrors Invoke-SebPass's
# per-database isolation via $succeeded/$failed), and a failed database's staged file is
# left in place rather than deleted - this pass gets no drain-and-retry of its own (that
# is tracked separately), so removing it on failure would make the loss silent instead
# of just loud. Only the success path cleans up the files it already copied and verified.
function Invoke-SebBackupLogPass {
  param(
    $Connection,
    [string]$Root,
    [string]$HostName,
    [string]$InstanceLabel,
    [string]$StagingPath,
    [string]$OnlyDatabase = '',
    [switch]$NoHash,
    [bool]$Compress = $false,
    [bool]$Encrypt = $false,
    [byte[]]$EncryptKey
  )
  # Drain first, exactly as Invoke-SebPass does: a share that came back catches up before
  # this pass stages anything new, so a long outage cannot let staging grow unbounded. The
  # Pending list lives in the same state.json the data pass uses, and both passes run under
  # the same Get-SebMutex, so this read-drain-write is race-free against the data pass.
  $state = Read-SebState
  $pending = @($state.Pending)
  $orphans = @(Get-SebOrphanLogEntries -StagingPath $StagingPath -KeepPaths @($pending | ForEach-Object { if ($null -ne $_) { [string]$_.Staged } }) `
      -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Encrypt $Encrypt)
  # Encryption on: an orphan that is not already .enc (a plain .trn, or a .trn.zip - a zip is
  # not encryption) must never be drained as plaintext. Hold it in staging (keepPaths below
  # spares it from the sweep) and alert; only ciphertext orphans are adopted for the drain.
  $heldOrphans = @($orphans | Where-Object { $_.Hold })
  $orphans = @($orphans | Where-Object { -not $_.Hold })
  if ($orphans.Count -gt 0) {
    Write-SebLog ('{0} staged log backup file(s) were never recorded for copy - adopting them so the chain reaches the share' -f $orphans.Count) 'WARN'
    $pending = @($pending) + $orphans
  }
  if ($heldOrphans.Count -gt 0) {
    Write-SebLog ('{0} staged plaintext log backup file(s) cannot be shipped encrypted and are held in staging, NOT copied to the share' -f $heldOrphans.Count) 'ERROR'
  }
  $pendingList = New-Object System.Collections.ArrayList
  if ($pending.Count -gt 0) {
    Write-SebLog ('{0} copy(s) pending from earlier runs - draining first' -f $pending.Count)
    foreach ($item in @(Sync-SebPending -Pending $pending -StagingPath $StagingPath -SharePath $Root -NoHash:$NoHash)) {
      [void]$pendingList.Add($item)
    }
    # A staged file no surviving pending entry points at has reached the share and is done
    # with. This sweep runs BEFORE anything is staged this pass, so a database that fails
    # below still leaves its own staged file in place - the loud evidence D1a keeps.
    $keepPaths = @($pendingList.ToArray() | ForEach-Object { [string]$_.Staged }) + @($heldOrphans | ForEach-Object { [string]$_.Staged })
    Clear-SebStagedExcept -StagingPath $StagingPath -KeepPaths $keepPaths
  }

  $rows = Invoke-SebSqlTable -Connection $Connection -Sql @'
SELECT d.name, d.state, d.source_database_id, d.is_in_standby, d.is_read_only
FROM sys.databases AS d
'@
  $databases = Select-SebDatabase -Rows $rows
  $readOnly = Get-SebReadOnlyMap -Rows $rows
  if (-not [string]::IsNullOrWhiteSpace($OnlyDatabase)) {
    $databases = @($databases | Where-Object { $_ -eq $OnlyDatabase })
    if ($databases.Count -eq 0) { throw ("database '$OnlyDatabase' is not on this instance, or is not eligible for backup") }
  }

  $succeeded = 0
  $failed = 0
  $failedNames = New-Object System.Collections.ArrayList
  foreach ($db in $databases) {
    if (-not (Test-SebPitrEligible -Name $db -ReadOnly $readOnly[$db])) { continue }
    try {
      $modelRows = Invoke-SebSqlTable -Connection $Connection -Sql (Get-SebRecoveryModelSql -Database $db)
      # Get-SebRecoveryModelFromRows defaults an unreadable/offline database to 'FULL' -
      # correct for Set-SebRecoveryFull (nothing to change if we cannot see it), wrong
      # here: it would send an unreadable database into a doomed backup attempt instead
      # of just skipping it. Read the raw value and require a confirmed FULL.
      $raw = if (@($modelRows).Count -gt 0) { Get-SebValue $modelRows[0].m } else { $null }
      if ($null -eq $raw -or [string]$raw -ne 'FULL') { continue }

      $stamp = Get-Date
      $logName = Get-SebFileName -Database $db -Stamp $stamp -Extension 'trn'
      $logStaged = Join-Path $StagingPath $logName
      try { Invoke-SebBackupLog -Connection $Connection -Database $db -TargetFile $logStaged }
      catch {
        if ("$_" -notmatch 'SEB_LOG_NO_BASE') { throw }
        Write-SebLog ('anchoring {0} with a full before its first log backup' -f $db) 'INFO'
        $anchorName = Get-SebFileName -Database $db -Stamp $stamp
        $anchorStaged = Join-Path $StagingPath $anchorName
        Invoke-SebBackupDatabase -Connection $Connection -Database $db -TargetFile $anchorStaged -Kind 'full'
        Test-SebBackupFile -Connection $Connection -TargetFile $anchorStaged
        $anchorDir = Get-SebBackupPath -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Database $db -Kind 'hourly'
        # The anchor is the log chain's base. If the share refuses it, record and keep it
        # (do not orphan it) and still take the log: the base is safe locally, and the anchor
        # and the log then drain to the share together on the next run.
        foreach ($art in @(Get-SebPublishSet -Connection $Connection -StagedPlain $anchorStaged -PlainName $anchorName -Kind 'full' -Compress $Compress -Encrypt $Encrypt -EncryptKey $EncryptKey -HostName $HostName -InstanceLabel $InstanceLabel -Database $db -PlainBackupName $anchorName)) {
          Save-SebCopyOrPend -Staged $art.Src -Dest (Join-Path $anchorDir $art.Name) -Database $db -Kind 'hourly' -PendingList $pendingList -NoHash:$NoHash
        }
        if ($Compress -or $Encrypt) { Remove-Item -LiteralPath $anchorStaged -Force -ErrorAction SilentlyContinue }
        Invoke-SebBackupLog -Connection $Connection -Database $db -TargetFile $logStaged
      }
      $logDir = Get-SebBackupPath -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Database $db -Kind 'log'
      # BACKUP LOG has already truncated the chain, so a refused copy must not throw the .trn
      # away: record it and keep it staged for the next run's drain instead of losing the
      # interval. A pending copy is not a per-database failure - the log itself was taken.
      foreach ($art in @(Get-SebPublishSet -Connection $Connection -StagedPlain $logStaged -PlainName $logName -Kind 'log' -Compress $Compress -Encrypt $Encrypt -EncryptKey $EncryptKey -HostName $HostName -InstanceLabel $InstanceLabel -Database $db -PlainBackupName $logName)) {
        Save-SebCopyOrPend -Staged $art.Src -Dest (Join-Path $logDir $art.Name) -Database $db -Kind 'log' -PendingList $pendingList -NoHash:$NoHash
      }
      if ($Compress -or $Encrypt) { Remove-Item -LiteralPath $logStaged -Force -ErrorAction SilentlyContinue }
      Write-SebLog ('log backup of {0} taken' -f $db) 'INFO'
      $succeeded++
    }
    catch {
      $failed++
      [void]$failedNames.Add($db)
      Write-SebLog ('{0} FAILED: {1}' -f $db, $_.Exception.Message) 'ERROR'
    }
  }

  # Persist the merged Pending so the next run drains it. Pending is all this pass owns of
  # state.json - preserve the data pass's LastRunUtc/LastResult, which drive the status view.
  $nowUtc = (Get-Date).ToUniversalTime()
  $newState = [pscustomobject]@{
    LastRunUtc      = $state.LastRunUtc
    LastResult      = $state.LastResult
    Pending         = @($pendingList.ToArray())
    PendingSinceUtc = (Get-SebPendingSince -Previous ([string]$state.PendingSinceUtc) -Count $pendingList.Count -NowUtc $nowUtc)
  }
  # A log pass with no database failure is a live log chain for the watchdog - including
  # "nothing was in FULL recovery this cycle", which is the pass doing its job.
  if ($failed -eq 0) { Add-Member -InputObject $newState -MemberType NoteProperty -Name 'LastLogSuccessUtc' -Value $nowUtc.ToString('o') }
  Write-SebState $newState
  return [pscustomobject]@{ Succeeded = $succeeded; Failed = $failed; Pending = $pendingList.Count; FailedDatabases = @($failedNames.ToArray()); HeldPlaintext = $heldOrphans.Count }
}

function Invoke-SebPass {
  param($Config)

  $isFullMode = ([string]$Config.RecoveryMode -eq 'Full')
  $fullEveryHours = 24
  if ($Config.PSObject.Properties['FullEveryHours']) { $fullEveryHours = [int]$Config.FullEveryHours }

  $staging = $Config.StagingPath
  if (-not (Test-Path -LiteralPath $staging)) {
    [void](New-Item -ItemType Directory -Path $staging -Force)
    # Recreated because someone deleted it. A bare new folder grants the SQL service
    # account nothing, and every BACKUP then fails with OS error 5.
    try { Set-SebStagingAcl -Path $staging -SqlAccount ([string]$Config.SqlServiceAccount) }
    catch { Write-SebLog ('could not re-grant staging permissions: {0}' -f $_.Exception.Message) 'WARN' }
  }

  $state = Read-SebState
  $pending = @($state.Pending)
  # Encryption on means every new backup is encrypted or the pass fails - never a quiet
  # fallback to plaintext on the share because the key went missing. The same bar applies to
  # the orphan adoption below: a non-.enc .trn left stranded by a failed encrypted publish is
  # held in staging and alerted on, never drained to the share as readable plaintext.
  $encrypt = ($Config.PSObject.Properties['EncryptBackups'] -and [bool]$Config.EncryptBackups)
  $orphans = @(Get-SebOrphanLogEntries -StagingPath $staging -KeepPaths @($pending | ForEach-Object { if ($null -ne $_) { [string]$_.Staged } }) `
      -Root ([string]$Config.SharePath) -HostName $env:COMPUTERNAME -InstanceLabel ([string]$Config.InstanceName) -Encrypt $encrypt)
  $heldOrphans = @($orphans | Where-Object { $_.Hold })
  $orphans = @($orphans | Where-Object { -not $_.Hold })
  if ($orphans.Count -gt 0) {
    Write-SebLog ('{0} staged log backup file(s) were never recorded for copy - adopting them so the chain reaches the share' -f $orphans.Count) 'WARN'
    $pending = @($pending) + $orphans
  }
  if ($heldOrphans.Count -gt 0) {
    Write-SebLog ('{0} staged plaintext log backup file(s) cannot be shipped encrypted and are held in staging, NOT copied to the share' -f $heldOrphans.Count) 'ERROR'
  }
  $noHash = [bool]$Config.NoHashVerify
  $compress = $false
  if ($Config.PSObject.Properties['CompressBackups']) { $compress = [bool]$Config.CompressBackups }
  $encryptKey = $null
  $escrowOnShare = $true
  if ($encrypt) {
    Assert-SebDotNet
    $encryptKey = Get-SebActiveEncryptionKey -Config $Config
    # The escrow is how a rebuilt server gets these backups back; keep it beside them.
    $escrowOnShare = Sync-SebEscrowToShare -Config $Config
  }

  # Drain first. A share that came back should catch up before this pass adds to
  # the pile, otherwise a long outage means staging grows until the disk fills.
  if ($pending.Count -gt 0) {
    Write-SebLog ('{0} copy(s) pending from earlier runs - draining first' -f $pending.Count)
    $stillPending = New-Object System.Collections.ArrayList
    foreach ($item in $pending) {
      if (-not (Test-SebPendingEntry -Staged ([string]$item.Staged) -Dest ([string]$item.Dest) `
            -StagingPath $staging -SharePath ([string]$Config.SharePath))) {
        Write-SebLog ('refusing a pending entry that points outside the configured folders: {0} -> {1}' -f $item.Staged, $item.Dest) 'WARN'
        continue
      }
      if (-not (Test-Path -LiteralPath $item.Staged)) { continue }
      try {
        Copy-SebVerified -Source $item.Staged -Destination $item.Dest -NoHash:$noHash
        Write-SebLog ('recovered {0}' -f $item.Dest)
      }
      catch {
        Write-SebLog ('still cannot copy {0}: {1}' -f $item.Dest, $_.Exception.Message) 'WARN'
        [void]$stillPending.Add($item)
      }
    }
    $pending = @($stillPending.ToArray())
    # Staged files with no pending entry left are done with - except a held plaintext orphan,
    # which is kept so it is never swept away (it must not be shipped, but its bytes are evidence).
    $keepPaths = @($pending | ForEach-Object { $_.Staged }) + @($heldOrphans | ForEach-Object { [string]$_.Staged })
    Clear-SebStagedExcept -StagingPath $staging -KeepPaths $keepPaths
  }

  $password = $null
  $connection = $null
  $succeeded = 0
  $failed = 0
  try {
    if ($Config.UseWindowsAuth) {
      $connection = New-SebSqlConnection -DataSource $Config.DataSource -WindowsAuth
    }
    else {
      $master = Get-SebMasterKey
      try {
        $blob = Get-Content -LiteralPath (Get-SebCredPath) -Raw
        $password = Unprotect-SebSecureString -Blob $blob.Trim() -Master $master
      }
      finally { [System.Array]::Clear($master, 0, $master.Length) }
      $connection = New-SebSqlConnection -DataSource $Config.DataSource -User $Config.SqlUser -Password $password
    }
    Write-SebLog ('connected to {0}' -f $Config.DataSource)

    if ($script:SebCompression -eq 'unknown') {
      $engine = Get-SebEngineEdition -Connection $connection
      if ($engine -eq 4) {
        $script:SebCompression = 'off'
        Write-SebLog 'Express Edition - backup compression is not available, so it is not attempted'
      }
    }

    $rows = Invoke-SebSqlTable -Connection $connection -Sql @'
SELECT d.name, d.state, d.source_database_id, d.is_in_standby, d.is_read_only
FROM sys.databases AS d
'@
    $databases = Select-SebDatabase -Rows $rows
    $readOnly = Get-SebReadOnlyMap -Rows $rows
    $only = ''
    if ($Config.PSObject.Properties['OnlyDatabase']) { $only = [string]$Config.OnlyDatabase }
    if (-not [string]::IsNullOrWhiteSpace($only)) {
      $databases = @($databases | Where-Object { $_ -eq $only })
      if ($databases.Count -eq 0) { throw ("database '$only' is not on this instance, or is not eligible for backup") }
    }
    if ($databases.Count -eq 0) { throw 'no eligible databases found on this instance' }
    Write-SebLog ('{0} database(s) to back up: {1}' -f $databases.Count, ($databases -join ', '))

    # Space check before SQL is asked to do anything, so a shortfall is a sentence
    # rather than a half-written .bak and a cryptic engine error.
    $sizeRows = Invoke-SebSqlTable -Connection $connection -Sql @'
SELECT DB_NAME(database_id) AS name, SUM(CAST(size AS bigint)) * 8 / 1024 AS mb
FROM sys.master_files
GROUP BY database_id
'@
    $sizes = @{}
    foreach ($row in $sizeRows) {
      $dbName = [string](Get-SebValue $row.name)
      if ($dbName) { $sizes[$dbName] = [long](Get-SebValue $row.mb) }
    }
    $totalMb = 0
    $largestMb = 0
    foreach ($db in $databases) {
      if ($sizes.ContainsKey($db)) {
        $totalMb += $sizes[$db]
        if ($sizes[$db] -gt $largestMb) { $largestMb = $sizes[$db] }
      }
    }
    $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $staging).Path))
    $freeMb = [long]($drive.AvailableFreeSpace / 1MB)
    if ($freeMb -lt ($largestMb * 1.2)) {
      throw ('staging drive has {0} MB free; the largest database alone needs about {1} MB' -f $freeMb, [long]($largestMb * 1.2))
    }
    if ($freeMb -lt ($totalMb * 1.1)) {
      Write-SebLog ('staging drive has {0} MB free against {1} MB of databases - fine while the share is up, tight if it goes down' -f $freeMb, $totalMb) 'WARN'
    }

    $stamp = Get-Date
    $hostName = $env:COMPUTERNAME
    $instanceLabel = $Config.InstanceName
    $pendingList = New-Object System.Collections.ArrayList
    foreach ($item in $pending) { [void]$pendingList.Add($item) }
    # What this pass will report to alerting at the end (owner 'data-health').
    $failedNames = New-Object System.Collections.ArrayList
    $healthConditions = New-Object System.Collections.ArrayList

    # Log-growth WARN inputs, read ONCE per pass rather than once per database: both
    # queries already return every database's row in a single result set, so the
    # per-database work below is a local lookup, not a second SQL round trip. Full
    # mode only - Simple mode never runs a log-backup task, so warning that one is
    # overdue would be noise about a task that was never supposed to be running.
    $logWaitByDb = @{}
    $logSpaceRows = @()
    if ($isFullMode) {
      $logWaitRows = Invoke-SebSqlTable -Connection $connection -Sql 'SELECT name, log_reuse_wait_desc FROM sys.databases'
      foreach ($row in $logWaitRows) {
        $dbName = [string](Get-SebValue $row.name)
        if ($dbName) { $logWaitByDb[$dbName] = [string](Get-SebValue $row.log_reuse_wait_desc) }
      }
      $logSpaceRows = Invoke-SebSqlTable -Connection $connection -Sql 'DBCC SQLPERF(LOGSPACE)'
    }
    try {
      $modelRows = Invoke-SebSqlTable -Connection $connection -Sql 'SELECT name, recovery_model_desc FROM sys.databases'
      foreach ($w in @(Get-SebUnmanagedFullLogWarnings -Rows $modelRows -Databases $databases -FullMode $isFullMode -ReadOnlyMap $readOnly)) {
        Write-SebLog $w 'WARN'
        $wDb = ($w -split ' is in FULL recovery', 2)[0]
        [void]$healthConditions.Add((New-SebAlertCondition -Key ('log-unmanaged:' + $wDb) -Severity 'warning' -Owner 'data-health' -Message $w))
      }
    }
    catch { Write-SebLog ('could not check recovery models: {0}' -f $_.Exception.Message) 'WARN' }

    $dbIndex = 0
    foreach ($database in $databases) {
      $dbIndex++
      $staged = $null
      try {
        $kind = 'full'
        if ($isFullMode -and (Test-SebPitrEligible -Name $database -ReadOnly $readOnly[$database])) {
          $justSwitched = Set-SebRecoveryFull -Connection $connection -Database $database
          $fullDir = Get-SebBackupPath -Root $Config.SharePath -HostName $hostName -InstanceLabel $instanceLabel -Database $database -Kind 'hourly'
          $hoursSinceFull = Get-SebHoursSinceNewestFull -Facts @(Get-SebFolderFacts -Directory $fullDir) -Now $stamp
          $kind = Get-SebBackupKindDue -HoursSinceFull $hoursSinceFull -FullEveryHours $fullEveryHours
          # A database only just switched to FULL has no base for a differential yet - anchor with a full.
          if ($justSwitched) { $kind = 'full' }
        }
        $ext = 'bak'
        if ($kind -eq 'diff') { $ext = 'dif' }
        $fileName = Get-SebFileName -Database $database -Stamp $stamp -Extension $ext
        $staged = Join-Path $staging $fileName
        Write-SebJob -Index $dbIndex -Total $databases.Count -Database $database
        Write-SebLog ('backing up {0}' -f $database)
        Write-SebStage -Database $database -Stage 'backup'
        Invoke-SebBackupDatabase -Connection $connection -Database $database -TargetFile $staged -Kind $kind
        Write-SebStage -Database $database -Stage 'verify'
        Test-SebBackupFile -Connection $connection -TargetFile $staged
        $sizeMb = [long]((Get-Item -LiteralPath $staged).Length / 1MB)
        Write-SebLog ('{0} backed up and verified ({1} MB)' -f $database, $sizeMb)

        if ($isFullMode) {
          # Full mode: route a full to hourly/, a diff to diff/. NO count-based pruning here -
          # chain-safe retention over full+diff+log is a separate task (D1c); until then these
          # accumulate rather than risk a prune that strands a log the chain still needs.
          $destKind = 'hourly'
          if ($kind -eq 'diff') { $destKind = 'diff' }
          $destDir = Get-SebBackupPath -Root $Config.SharePath -HostName $hostName -InstanceLabel $instanceLabel -Database $database -Kind $destKind
          Write-SebStage -Database $database -Stage ('copy-' + $kind)
          $copyOk = $true
          foreach ($art in @(Get-SebPublishSet -Connection $connection -StagedPlain $staged -PlainName $fileName -Kind $kind -Compress $compress -Encrypt $encrypt -EncryptKey $encryptKey -HostName $hostName -InstanceLabel $instanceLabel -Database $database -PlainBackupName $fileName)) {
            $dest = Join-Path $destDir $art.Name
            try {
              Copy-SebVerified -Source $art.Src -Destination $dest -NoHash:$noHash
              Write-SebLog ('copied to {0}' -f $dest)
              if (Test-SebStagedStillNeeded -Staged $art.Src -Pending @($pendingList.ToArray())) {
                Write-SebLog ('keeping {0} in staging - an earlier copy of it is still waiting for the share' -f $art.Src)
              }
              else {
                Remove-Item -LiteralPath $art.Src -Force -ErrorAction SilentlyContinue
              }
            }
            catch {
              $copyOk = $false
              Write-SebLog ('share copy failed for {0}: {1} - kept in staging for the next run' -f $dest, $_.Exception.Message) 'WARN'
              [void]$pendingList.Add([pscustomobject]@{ Staged = $art.Src; Dest = $dest; Database = $database; Kind = $destKind })
            }
          }
          # When compressing, the plain staged file is now redundant (the .zip carries its
          # bytes and was published/pended in its place); nothing pending references the plain.
          if ($compress -or $encrypt) { Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue }

          # Chain-safe pruning: never delete a full/diff/log a retained recovery point still
          # needs (Get-SebChainRetentionPlan guarantees this). Runs only in Full mode; Simple
          # keeps its hourly/daily count-based retention untouched. Gated to full+copied passes:
          # chain-retention eligibility only changes when a full lands or ages out (~daily), so
          # re-reading every backup header on a diff-only pass is wasted work, and when the share
          # copy above just failed the catalogue read would only hammer a share that is already
          # down - skip it here and let the next successful full pass prune instead.
          if ($kind -eq 'full' -and $copyOk) {
            Write-SebStage -Database $database -Stage 'retention'
            $catFull = @(Get-SebPointCatalogue -Connection $connection -Root $Config.SharePath -HostName $hostName -InstanceLabel $instanceLabel -Database $database)
            $chainFacts = Get-SebChainFactsFromCatalogue -Catalogue $catFull
            $rplan = Get-SebChainRetentionPlan -Fulls $chainFacts.Fulls -Diffs $chainFacts.Diffs -Logs $chainFacts.Logs -Now $stamp -DailyKeepDays ([int]$Config.DailyKeepDays)
            foreach ($entry in $catFull) {
              $leaf = Split-Path -Leaf $entry.File
              $prune = ($entry.Kind -eq 'full' -and $rplan.FullDelete -contains $leaf) -or `
                       ($entry.Kind -eq 'diff' -and $rplan.DiffDelete -contains $leaf) -or `
                       ($entry.Kind -eq 'log'  -and $rplan.LogDelete  -contains $leaf)
              if ($prune) {
                Remove-Item -LiteralPath $entry.File -Force -ErrorAction SilentlyContinue
                $entryMeta = Get-SebSidecarName $entry.File
                if (Test-Path -LiteralPath $entryMeta) { Remove-Item -LiteralPath $entryMeta -Force -ErrorAction SilentlyContinue }
                Write-SebLog ('pruned {0}' -f $leaf) 'INFO'
              }
            }
          }

          # Log-growth WARN: this database is FULL recovery (isFullMode forced it above)
          # and waiting on LOG_BACKUP with its log mostly full means the -BackupLog task
          # has stalled. WARN only - auto-taking a catch-up log here would hide a stopped
          # or misconfigured task instead of surfacing it; this pass's job is the data
          # backup, not the log. Probed from the once-per-pass caches read before the
          # loop; kept inside this per-database try so a probe failure cannot abort the
          # rest of the pass.
          $logWait = ''
          if ($logWaitByDb.ContainsKey($database)) { $logWait = $logWaitByDb[$database] }
          $usedPct = Get-SebLogSpaceUsedPct -Rows $logSpaceRows -Database $database
          if (Get-SebLogGrowthWarning -Wait $logWait -UsedPct $usedPct) {
            $growth = ('{0} log is {1}% full and waiting on a log backup - is the -BackupLog task running?' -f $database, $usedPct)
            Write-SebLog ('WARNING: ' + $growth) 'WARN'
            [void]$healthConditions.Add((New-SebAlertCondition -Key ('log-growth:' + $database) -Severity 'warning' -Owner 'data-health' -Message $growth))
          }
        }
        else {
          $hourlyDir = Get-SebBackupPath -Root $Config.SharePath -HostName $hostName -InstanceLabel $instanceLabel -Database $database -Kind 'hourly'
          $dailyDir = Get-SebBackupPath -Root $Config.SharePath -HostName $hostName -InstanceLabel $instanceLabel -Database $database -Kind 'daily'

          $currentName = $fileName
          if ($compress) { $currentName = Get-SebCompressedName $fileName }
          $hourlyFacts = @(Get-SebFolderFacts -Directory $hourlyDir)
          $hourlyFacts += [pscustomobject]@{ Name = $currentName; FullName = (Join-Path $hourlyDir $currentName); Timestamp = $stamp }
          $dailyFacts = @(Get-SebFolderFacts -Directory $dailyDir)
          $plan = Get-SebRetentionPlan -HourlyFiles $hourlyFacts -DailyFiles $dailyFacts -Now $stamp `
            -HourlyKeep ([int]$Config.HourlyKeep) -DailyKeepDays ([int]$Config.DailyKeepDays)

          Write-SebStage -Database $database -Stage 'copy'
          $publishSet = @(Get-SebPublishSet -Connection $connection -StagedPlain $staged -PlainName $fileName -Kind $kind -Compress $compress -Encrypt $encrypt -EncryptKey $encryptKey -HostName $hostName -InstanceLabel $instanceLabel -Database $database -PlainBackupName $fileName)
          $targets = @(@{ Dir = $hourlyDir; Kind = 'hourly' })
          if ($plan.PromoteToDaily) { $targets += @{ Dir = $dailyDir; Kind = 'daily' } }

          $copiedAll = $true
          foreach ($target in $targets) {
            foreach ($art in $publishSet) {
              $dest = Join-Path $target.Dir $art.Name
              try {
                Copy-SebVerified -Source $art.Src -Destination $dest -NoHash:$noHash
                Write-SebLog ('copied to {0}' -f $dest)
              }
              catch {
                $copiedAll = $false
                Write-SebLog ('share copy failed for {0}: {1} - kept in staging for the next run' -f $dest, $_.Exception.Message) 'WARN'
                [void]$pendingList.Add([pscustomobject]@{
                    Staged = $art.Src; Dest = $dest; Database = $database; Kind = $target.Kind
                  })
              }
            }
          }

          if ($copiedAll) {
            Remove-SebNamed -Directory $hourlyDir -Names $plan.HourlyDelete
            Remove-SebNamed -Directory $dailyDir -Names $plan.DailyDelete
            foreach ($art in $publishSet) {
              if (Test-SebStagedStillNeeded -Staged $art.Src -Pending @($pendingList.ToArray())) {
                Write-SebLog ('keeping {0} in staging - an earlier copy of it is still waiting for the share' -f $art.Src)
              }
              else {
                Remove-Item -LiteralPath $art.Src -Force -ErrorAction SilentlyContinue
              }
            }
            if ($compress -or $encrypt) { Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue }
          }
        }
        $succeeded++
      }
      catch {
        $failed++
        [void]$failedNames.Add($database)
        Write-SebLog ('{0} FAILED: {1}' -f $database, $_.Exception.Message) 'ERROR'
        if ($staged) { Remove-Item -LiteralPath $staged -Force -ErrorAction SilentlyContinue }
      }
    }

    # A pending copy is NOT success. The database was backed up and verified, but the
    # offsite copy - the entire point - has not happened. Reporting 0 here means a
    # share that has been down for a week reports success every six hours.
    $result = 'ok'
    if ($pendingList.Count -gt 0 -or ($failed -gt 0 -and $succeeded -gt 0)) { $result = 'partial' }
    if ($succeeded -eq 0) { $result = 'failed' }
    $nowUtc = (Get-Date).ToUniversalTime()
    $newState = [pscustomobject]@{
      LastRunUtc      = $nowUtc.ToString('o')
      LastResult      = $result
      Pending         = @($pendingList.ToArray())
      PendingSinceUtc = (Get-SebPendingSince -Previous ([string]$state.PendingSinceUtc) -Count $pendingList.Count -NowUtc $nowUtc)
    }
    # "Backups are being taken" for the watchdog's staleness check: any database done.
    if ($succeeded -gt 0) { Add-Member -InputObject $newState -MemberType NoteProperty -Name 'LastSuccessUtc' -Value $nowUtc.ToString('o') }
    Write-SebState $newState

    Write-SebLog ('pass finished: {0} succeeded, {1} failed, {2} copy(s) pending' -f $succeeded, $failed, $pendingList.Count)
    if (-not $escrowOnShare) {
      [void]$healthConditions.Add((New-SebAlertCondition -Key 'encryption-escrow-missing' -Severity 'warning' -Owner 'data-health' -Message (
            'Backups are encrypted but the key escrow could not be put on the share. If this server is lost, they can only be restored with the recovery key.')))
    }
    $ac = Get-SebAlertConfig $Config
    $conditions = @(Get-SebDataPassConditions -Succeeded $succeeded -Failed $failed -FailedDatabases @($failedNames.ToArray())) +
      @($healthConditions.ToArray()) +
      @(Get-SebHeldPlaintextCondition -Count $heldOrphans.Count) +
      @(Get-SebPendingCondition -Count $pendingList.Count -SinceUtc $newState.PendingSinceUtc -NowUtc $nowUtc -PendingMinutes $ac.PendingMinutes)
    Invoke-SebAlertEvaluation -Config $Config -Owners @('data', 'data-health', 'pending', 'encryption') -Conditions $conditions
    # "Backups are being taken" for an external dead-man monitor. Not on a pass where a
    # database failed - that is exactly the run the monitor should not hear from.
    if ($succeeded -gt 0 -and $failed -eq 0) { Invoke-SebHeartbeat }
    Remove-SebOldLog
    if ($succeeded -eq 0) { return 2 }
    if ($failed -gt 0 -or $pendingList.Count -gt 0) { return 1 }
    return 0
  }
  finally {
    if ($null -ne $connection) { $connection.Dispose() }
    if ($null -ne $password) { $password.Dispose() }
  }
}

# =====================================================================
# Scheduling
# =====================================================================

function Get-SebScriptPath {
  if ($PSCommandPath) { return $PSCommandPath }
  return (Join-Path $PSScriptRoot 'Invoke-SqlExpressBackup.ps1')
}

function Get-SebRunArguments {
  param([string]$ScriptPath, [string]$ConfigDirectory, [switch]$Looping)
  $tail = '-Run'
  if ($Looping) { $tail = '-Run -Loop' }
  return ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" {1} -ConfigDir "{2}"' -f $ScriptPath, $tail, $ConfigDirectory)
}

function Get-SebScheduleState {
  $task = Get-ScheduledTask -TaskName $script:SebTaskName -ErrorAction SilentlyContinue
  $service = Get-Service -Name $script:SebServiceName -ErrorAction SilentlyContinue
  return [pscustomobject]@{
    TaskPresent    = ($null -ne $task)
    TaskState      = $(if ($null -ne $task) { [string]$task.State } else { 'absent' })
    ServicePresent = ($null -ne $service)
    ServiceState   = $(if ($null -ne $service) { [string]$service.Status } else { 'absent' })
  }
}

# A task that runs as SYSTEM must not execute a script a non-admin can rewrite.
# The console extracts its engine copy under the user's own profile, which is right
# for something run as that user - and completely wrong as the target of a SYSTEM
# task. So the install, which is already elevated, places its own copy somewhere only
# SYSTEM and Administrators can write, and registers THAT path.
function Copy-SebEngineForService {
  param([string]$ScriptPath)
  # Before anything else: a parent a non-admin controls makes the lock on engine\ moot.
  # Runs on every -Install/-Reschedule, so an existing install is hardened on its next one.
  Protect-SebConfigDir $script:SebConfigDir
  $dir = Join-Path $script:SebConfigDir 'engine'
  if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
  Set-SebSecretAcl $dir
  $target = Join-Path $dir 'Invoke-SqlExpressBackup.ps1'
  if ((Resolve-Path -LiteralPath $ScriptPath).Path -ine $target) {
    Copy-Item -LiteralPath $ScriptPath -Destination $target -Force
  }
  Set-SebSecretAcl $target
  return $target
}

# The log-backup task is named off the main task's name, so anything that already
# knows $script:SebTaskName (Reschedule, Uninstall) can derive the second task's
# name without a second script variable to keep in sync with the first.
function Get-SebLogTaskName {
  param([string]$Base)
  return ($Base + '-Log')
}

function Get-SebWatchdogTaskName {
  param([string]$Base)
  return ($Base + '-Watchdog')
}

# The dead-man check's own task: hourly, and 10 minutes after boot, as SYSTEM. It exists
# only while an alert channel or heartbeat is configured - a watchdog with nowhere to bark
# would only fill the event log - so every install path reconciles it through here.
function Sync-SebWatchdogTask {
  param([string]$ScriptPath, [string]$ConfigDirectory)
  $name = Get-SebWatchdogTaskName -Base $script:SebTaskName
  $config = Read-SebConfig
  $secrets = @{}
  try { $secrets = Read-SebAlertSecrets } catch { }
  if (-not (Test-SebAlertsConfigured -AlertConfig (Get-SebAlertConfig $config) -Secrets $secrets)) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
      Write-SebLog ('scheduled task "{0}" removed - no alert channel is configured' -f $name)
    }
    return $false
  }
  $arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -Watchdog -ConfigDir "{1}"' -f $ScriptPath, $ConfigDirectory)
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
  $hourly = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(7) -RepetitionInterval (New-TimeSpan -Hours 1)
  $atStartup = New-ScheduledTaskTrigger -AtStartup
  $atStartup.Delay = 'PT10M'
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
  [void](Register-ScheduledTask -TaskName $name -Action $action -Trigger @($hourly, $atStartup) -Principal $principal -Settings $settings -Force)
  Write-SebLog ('scheduled task "{0}" registered - hourly dead-man check' -f $name)
  return $true
}

function Get-SebRestoreTestTaskName {
  param([string]$Base)
  return ($Base + '-RestoreTest')
}

# The daily restore test's task, present only while RestoreTesting is on. Daily at
# RestoreTestTime, as SYSTEM, and allowed the time a real restore plus CHECKDB takes.
function Sync-SebRestoreTestTask {
  param([string]$ScriptPath, [string]$ConfigDirectory)
  $name = Get-SebRestoreTestTaskName -Base $script:SebTaskName
  $config = Read-SebConfig
  $on = ($config.PSObject.Properties['RestoreTesting'] -and [bool]$config.RestoreTesting)
  if (-not $on) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
      Write-SebLog ('scheduled task "{0}" removed - restore testing is off' -f $name)
    }
    return $false
  }
  $at = '03:30'
  if ($config.PSObject.Properties['RestoreTestTime'] -and [string]$config.RestoreTestTime -match '^([01]\d|2[0-3]):[0-5]\d$') { $at = [string]$config.RestoreTestTime }
  $arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -TestRestore -ConfigDir "{1}"' -f $ScriptPath, $ConfigDirectory)
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
  $trigger = New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($at, 'HH:mm', [System.Globalization.CultureInfo]::InvariantCulture))
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 6)
  [void](Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force)
  Write-SebLog ('scheduled task "{0}" registered - a restore test daily at {1}' -f $name, $at)
  return $true
}

function Get-SebOffsiteTaskName {
  param([string]$Base)
  return ($Base + '-Offsite')
}

# The offsite sync's task: every 30 minutes and 15 minutes after boot, as SYSTEM, present
# only while offsite is enabled. Six hours allowed - a first sync of a large share takes time.
function Sync-SebOffsiteTask {
  param([string]$ScriptPath, [string]$ConfigDirectory)
  $name = Get-SebOffsiteTaskName -Base $script:SebTaskName
  $os = Get-SebOffsiteConfig (Read-SebConfig)
  if (-not $os.Enabled) {
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
      Write-SebLog ('scheduled task "{0}" removed - the offsite copy is off' -f $name)
    }
    return $false
  }
  $arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -SyncOffsite -ConfigDir "{1}"' -f $ScriptPath, $ConfigDirectory)
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
  $every = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(11) -RepetitionInterval (New-TimeSpan -Minutes 30)
  $boot = New-ScheduledTaskTrigger -AtStartup
  $boot.Delay = 'PT15M'
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 6)
  [void](Register-ScheduledTask -TaskName $name -Action $action -Trigger @($every, $boot) -Principal $principal -Settings $settings -Force)
  Write-SebLog ('scheduled task "{0}" registered - offsite copy every 30 minutes' -f $name)
  return $true
}

# What the watchdog needs to know about the schedule, as plain values for the pure check.
function Get-SebWatchdogSchedule {
  $taskState = {
    param([string]$Name)
    $t = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if ($null -eq $t) { return 'absent' }
    return [string]$t.State
  }
  return [pscustomobject]@{
    ServicePresent = ($null -ne (Get-Service -Name $script:SebServiceName -ErrorAction SilentlyContinue))
    MainTaskState  = (& $taskState $script:SebTaskName)
    LogTaskState   = (& $taskState (Get-SebLogTaskName -Base $script:SebTaskName))
    RestoreTestTaskState = (& $taskState (Get-SebRestoreTestTaskName -Base $script:SebTaskName))
    OffsiteTaskState = (& $taskState (Get-SebOffsiteTaskName -Base $script:SebTaskName))
  }
}

function Install-SebTask {
  param([string]$ScriptPath, [string]$ConfigDirectory, [int]$Hours)
  $ScriptPath = Copy-SebEngineForService -ScriptPath $ScriptPath
  Write-SebLog ('the scheduled task will run {0} - writable only by SYSTEM and Administrators' -f $ScriptPath)
  $arguments = Get-SebRunArguments -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments

  # Two triggers on purpose. The repeating one carries the 6-hour cadence; the
  # at-startup one means a host that was off through a scheduled slot backs up when
  # it returns instead of waiting for the next slot. Omitting RepetitionDuration is
  # what makes the repetition indefinite.
  $repeating = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Hours $Hours)
  $atStartup = New-ScheduledTaskTrigger -AtStartup

  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours $Hours) `
    -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 15)

  [void](Register-ScheduledTask -TaskName $script:SebTaskName -Action $action `
      -Trigger @($repeating, $atStartup) -Principal $principal -Settings $settings -Force)
  Write-SebLog ('scheduled task "{0}" registered - every {1} hour(s) as SYSTEM, and at every boot' -f $script:SebTaskName, $Hours)

  # A second SYSTEM task, registered ONLY for a Full-recovery install: -BackupLog
  # takes a transaction-log backup every few minutes, so the recovery point never
  # drifts far behind "now". RecoveryMode and LogIntervalMinutes are config keys a
  # LATER feature (D3) adds - an install made before that, or a Simple-recovery
  # install, has neither key, and that must read as Simple (no log task) rather
  # than throw. Same guard style as Invoke-SebPass uses for this same key.
  $config = Read-SebConfig
  $isFullMode = ([string]$config.RecoveryMode -eq 'Full')
  if ($isFullMode) {
    $logMinutes = 15
    if ($config.PSObject.Properties['LogIntervalMinutes']) { $logMinutes = [int]$config.LogIntervalMinutes }

    $logTaskName = Get-SebLogTaskName -Base $script:SebTaskName
    # Same script path, same "-NoProfile ... -File" shape, same -ConfigDir as the
    # main task's action above - only the mode flag changes.
    $logArguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -BackupLog -ConfigDir "{1}"' -f $ScriptPath, $ConfigDirectory)
    $logAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $logArguments
    # Stagger the log task's start off the main task's so their firings do not stay
    # harmonically locked (a 6h interval is a multiple of 15min); otherwise the coincident
    # tick would lose the shared mutex to the main pass every interval and skip a log backup.
    $logOffset = 2 + [math]::Ceiling($logMinutes / 2)
    $logTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes($logOffset) -RepetitionInterval (New-TimeSpan -Minutes $logMinutes)
    $logSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
      -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
      -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    [void](Register-ScheduledTask -TaskName $logTaskName -Action $logAction `
        -Trigger $logTrigger -Principal $principal -Settings $logSettings -Force)
    Write-SebLog ('scheduled task "{0}" registered - every {1} minute(s), transaction-log backups for Full-recovery databases' -f $logTaskName, $logMinutes)
  }
  # The dead-man check follows the alert config: present only while something can receive it.
  [void](Sync-SebWatchdogTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
  [void](Sync-SebRestoreTestTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
  [void](Sync-SebOffsiteTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
}

function Resolve-SebNssm {
  param([string]$Explicit)
  if ($Explicit) {
    if (-not (Test-Path -LiteralPath $Explicit)) { throw "no nssm.exe at $Explicit" }
    return (Resolve-Path -LiteralPath $Explicit).Path
  }
  $onPath = Get-Command 'nssm.exe' -ErrorAction SilentlyContinue
  if ($onPath) { return $onPath.Source }
  throw 'nssm.exe was not found on PATH. Pass -NssmPath, or use -As Task, which needs no extra binary.'
}

function Install-SebService {
  param([string]$ScriptPath, [string]$ConfigDirectory, [int]$Hours, [string]$Nssm)
  $ScriptPath = Copy-SebEngineForService -ScriptPath $ScriptPath
  $arguments = Get-SebRunArguments -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory -Looping
  $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $logDir = Get-SebLogDir
  if (-not (Test-Path -LiteralPath $logDir)) { [void](New-Item -ItemType Directory -Path $logDir -Force) }

  & $Nssm install $script:SebServiceName $powershell | Out-Null
  & $Nssm set $script:SebServiceName AppParameters $arguments | Out-Null
  & $Nssm set $script:SebServiceName AppDirectory (Split-Path -Parent $ScriptPath) | Out-Null
  & $Nssm set $script:SebServiceName ObjectName 'LocalSystem' | Out-Null
  & $Nssm set $script:SebServiceName Start 'SERVICE_AUTO_START' | Out-Null
  & $Nssm set $script:SebServiceName AppStdout (Join-Path $logDir 'service.out.log') | Out-Null
  & $Nssm set $script:SebServiceName AppStderr (Join-Path $logDir 'service.err.log') | Out-Null
  & $Nssm set $script:SebServiceName AppRotateFiles 1 | Out-Null
  & $Nssm set $script:SebServiceName Description "Backs up every SQL Server database on this host to a file share every $Hours hour(s)." | Out-Null
  Start-Service -Name $script:SebServiceName
  Write-SebLog ('service "{0}" installed and started - one pass every {1} hour(s)' -f $script:SebServiceName, $Hours)

  # A second SYSTEM task, registered ONLY for a Full-recovery install: -BackupLog
  # takes a transaction-log backup every few minutes, so the recovery point never
  # drifts far behind "now". RecoveryMode and LogIntervalMinutes are config keys a
  # LATER feature (D3) adds - an install made before that, or a Simple-recovery
  # install, has neither key, and that must read as Simple (no log task) rather
  # than throw. Same guard style as Invoke-SebPass uses for this same key. The log
  # backup is always a scheduled task, even for a Service install - the main loop
  # runs as the NSSM service, but -BackupLog is a separate short-lived invocation,
  # same as the Task install registers below.
  $config = Read-SebConfig
  $isFullMode = ([string]$config.RecoveryMode -eq 'Full')
  if ($isFullMode) {
    $logMinutes = 15
    if ($config.PSObject.Properties['LogIntervalMinutes']) { $logMinutes = [int]$config.LogIntervalMinutes }

    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $logTaskName = Get-SebLogTaskName -Base $script:SebTaskName
    # Same script path, same "-NoProfile ... -File" shape, same -ConfigDir as the
    # Task install's log action - only the mode flag changes.
    $logArguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "{0}" -BackupLog -ConfigDir "{1}"' -f $ScriptPath, $ConfigDirectory)
    $logAction = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $logArguments
    # Stagger the log task's start off the main pass's so their firings do not stay
    # harmonically locked (a 6h interval is a multiple of 15min); otherwise the coincident
    # tick would lose the shared mutex to the main pass every interval and skip a log backup.
    $logOffset = 2 + [math]::Ceiling($logMinutes / 2)
    $logTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes($logOffset) -RepetitionInterval (New-TimeSpan -Minutes $logMinutes)
    $logSettings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
      -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
      -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    [void](Register-ScheduledTask -TaskName $logTaskName -Action $logAction `
        -Trigger $logTrigger -Principal $principal -Settings $logSettings -Force)
    Write-SebLog ('scheduled task "{0}" registered - every {1} minute(s), transaction-log backups for Full-recovery databases' -f $logTaskName, $logMinutes)
  }
  # The dead-man check follows the alert config: present only while something can receive it.
  [void](Sync-SebWatchdogTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
  [void](Sync-SebRestoreTestTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
  [void](Sync-SebOffsiteTask -ScriptPath $ScriptPath -ConfigDirectory $ConfigDirectory)
}

function Uninstall-SebSchedule {
  param([string]$Nssm)
  $state = Get-SebScheduleState
  if ($state.TaskPresent) {
    Unregister-ScheduledTask -TaskName $script:SebTaskName -Confirm:$false
    Write-SebLog ('scheduled task "{0}" removed' -f $script:SebTaskName)
  }
  # A Simple-recovery install never created this second task, so finding it absent
  # here is the ordinary case, not an error worth surfacing.
  $logTaskName = Get-SebLogTaskName -Base $script:SebTaskName
  if (Get-ScheduledTask -TaskName $logTaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $logTaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-SebLog ('scheduled task "{0}" removed' -f $logTaskName)
  }
  # Removed with the backups they watch and test, or the watchdog would alert "backup task
  # missing" forever and the restore test would test a share nobody writes to any more.
  foreach ($extraTask in @((Get-SebWatchdogTaskName -Base $script:SebTaskName), (Get-SebRestoreTestTaskName -Base $script:SebTaskName), (Get-SebOffsiteTaskName -Base $script:SebTaskName))) {
    if (Get-ScheduledTask -TaskName $extraTask -ErrorAction SilentlyContinue) {
      Unregister-ScheduledTask -TaskName $extraTask -Confirm:$false -ErrorAction SilentlyContinue
      Write-SebLog ('scheduled task "{0}" removed' -f $extraTask)
    }
  }
  if ($state.ServicePresent) {
    try { Stop-Service -Name $script:SebServiceName -Force -ErrorAction SilentlyContinue } catch { }
    $resolved = $Nssm
    if (-not $resolved) {
      $found = Get-Command 'nssm.exe' -ErrorAction SilentlyContinue
      if ($found) { $resolved = $found.Source }
    }
    if ($resolved) { & $resolved remove $script:SebServiceName confirm | Out-Null }
    else { & sc.exe delete $script:SebServiceName | Out-Null }
    Write-SebLog ('service "{0}" removed' -f $script:SebServiceName)
  }
  if (-not $state.TaskPresent -and -not $state.ServicePresent) {
    Write-SebLog 'nothing scheduled - nothing to remove'
  }
}

# =====================================================================
# Modes
# =====================================================================

function Invoke-SebSetup {
  param([string]$PinnedInstance, [string]$Share, [string]$Staging, [int]$Hours, [int]$Hourly, [int]$DailyDays, [switch]$WindowsAuth, [switch]$SkipHash, [string]$RecoveryMode = 'Simple', [int]$LogIntervalMinutes = 15, [int]$FullEveryHours = 24, [switch]$CompressBackups, [bool]$RestoreTesting = $false, [string]$RestoreTestTime = '03:30')

  if (-not (Test-Path -LiteralPath $script:SebConfigDir)) {
    [void](New-Item -ItemType Directory -Path $script:SebConfigDir -Force)
  }
  # Locked for WRITE, not for read. Every secret in here is also locked individually -
  # key.bin, key.entropy, cred.dat, config.json, state.json and engine\. Locking the
  # directory against reading took public.json down with it (the one file an unelevated
  # dashboard is supposed to read) and stopped the console starting at all; leaving it
  # writable let a non-admin swap engine\ out from under the SYSTEM task. Users keep read.
  Protect-SebConfigDir $script:SebConfigDir

  Write-Host ''
  Write-Host '== Instances on this host ============================================='
  $instances = Get-SebInstanceList
  if ($instances.Count -eq 0) {
    throw 'no SQL Server instance found in the registry on this host'
  }
  for ($i = 0; $i -lt $instances.Count; $i++) {
    Write-Host ('  [{0}] {1}  edition={2} version={3} service={4}' -f `
        $i, $instances[$i].DataSource, $instances[$i].Edition, $instances[$i].Version, $instances[$i].ServiceStatus)
  }

  $chosen = $null
  if ($PinnedInstance) {
    $chosen = $instances | Where-Object { $_.InstanceName -eq $PinnedInstance -or $_.DataSource -eq $PinnedInstance } | Select-Object -First 1
    if (-not $chosen) { throw "instance '$PinnedInstance' is not one of the instances found above" }
  }
  elseif ($instances.Count -eq 1) {
    $chosen = $instances[0]
    Write-Host ('  -> only one instance; using {0}' -f $chosen.DataSource)
  }
  else {
    $answer = Read-Host 'Which instance number'
    $index = 0
    if (-not [int]::TryParse($answer, [ref]$index) -or $index -lt 0 -or $index -ge $instances.Count) {
      throw "that is not one of the numbers offered"
    }
    $chosen = $instances[$index]
  }

  if (-not $Share) { $Share = Read-Host 'UNC path of the backup share (e.g. \\fileserver\sqlbackups)' }
  if ([string]::IsNullOrWhiteSpace($Share)) { throw 'a share path is required' }
  if (-not $Staging) { $Staging = 'C:\SqlBackupStaging' }

  Write-Host ''
  Write-Host '== Credential ========================================================='
  $sqlUser = ''
  if (-not $WindowsAuth) {
    Write-Host '  A dedicated login with dbcreator + db_backupoperator is enough for this,'
    Write-Host '  and is a much smaller loss than sa if the sealed file is ever recovered.'
    $sqlUser = Read-Host 'SQL login name'
    if ([string]::IsNullOrWhiteSpace($sqlUser)) { throw 'a login name is required' }
    $secret = Read-Host 'Password' -AsSecureString
    if ($secret.Length -eq 0) { throw 'an empty password is not accepted' }
  }

  Write-Host ''
  Write-Host '== Proving it works before anything is written ========================'
  $connection = $null
  $sqlAccount = Get-SebAclIdentity (Get-SebServiceAccount -ServiceName $chosen.ServiceName)
  try {
    if ($WindowsAuth) {
      $connection = New-SebSqlConnection -DataSource $chosen.DataSource -WindowsAuth
    }
    else {
      $connection = New-SebSqlConnection -DataSource $chosen.DataSource -User $sqlUser -Password $secret
    }
    $version = Invoke-SebSqlTable -Connection $connection -Sql 'SELECT @@VERSION AS v'
    Write-Host ('  connected: {0}' -f ([string]$version[0].v).Split("`n")[0].Trim())

    if ($WindowsAuth) {
      $identity = Test-SebScheduledIdentity -Connection $connection
      if (-not $identity.Ok) { throw $identity.Reason }
      Write-Host ('  scheduled identity checked: ' + $identity.Reason)
    }

    if (-not (Test-Path -LiteralPath $Staging)) { [void](New-Item -ItemType Directory -Path $Staging -Force) }
    if ([string]::IsNullOrWhiteSpace($sqlAccount)) {
      Write-Host ('  WARNING: could not read the service account of {0}; staging permissions NOT granted' -f $chosen.ServiceName)
    }
    else {
      Set-SebStagingAcl -Path $Staging -SqlAccount $sqlAccount
      Write-Host ('  staging folder ready: {0}   (Modify granted to {1})' -f $Staging, $sqlAccount)
    }
    Test-SebStagingWritable -Connection $connection -Staging $Staging -SqlAccount $sqlAccount
    Write-Host '  SQL Server proved it can write there - a real COPY_ONLY backup of model succeeded'
  }
  finally {
    if ($null -ne $connection) { $connection.Dispose() }
  }

  # Two probes, because the difference between them is the whole diagnosis. The
  # caller's access is only ever informational: the backups do not run as the caller.
  $callerOk = $true
  $callerWhy = ''
  $probe = Join-Path $Share ('.seb-write-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp')
  try {
    Set-Content -LiteralPath $probe -Value 'probe' -Encoding ASCII -ErrorAction Stop
    Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
  }
  catch { $callerOk = $false; $callerWhy = $_.Exception.Message }

  $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
  Write-Host ('  share as you ({0}): {1}' -f $me, $(if ($callerOk) { 'writable' } else { 'NOT writable - ' + $callerWhy }))

  Write-Host '  checking the share as SYSTEM, which is what the scheduled backup uses...'
  $sysProbe = Test-SebShareWritableAsSystem -Share $Share
  if ($sysProbe.Ok) {
    Write-Host ('  share is writable by SYSTEM: {0}' -f $Share)
  }
  elseif ($sysProbe.Inconclusive) {
    Write-Host ('  WARNING: could not confirm SYSTEM can write to the share ({0}).' -f $sysProbe.Detail)
    Write-Host '           Setup continues; the first scheduled run will show the truth.'
  }
  else {
    $extra = ''
    if ($callerOk) {
      $extra = " You CAN write to it yourself, which is exactly why this check exists: " +
      "the backup does not run as you. Grant the machine account (or Domain Computers) " +
      "write access on the share and on the folder behind it, then run setup again."
    }
    throw ((Get-SebShareDenialMessage -Share $Share -Account (Get-SebMachineAccount) `
          -MachineAccount (Get-SebMachineAccount) -Original $sysProbe.Detail) + $extra)
  }

  if (-not $WindowsAuth) {
    $master = Get-SebMasterKey -Create
    try {
      $blob = Protect-SebSecureString -Secret $secret -Master $master
      Set-Content -LiteralPath (Get-SebCredPath) -Value $blob -Encoding ASCII
      Set-SebSecretAcl (Get-SebCredPath)
    }
    finally {
      [System.Array]::Clear($master, 0, $master.Length)
      $secret.Dispose()
    }
    Write-Host '  credential sealed (DPAPI LocalMachine key, AES-256-CBC + HMAC-SHA256 payload)'
  }

  $newConfig = [pscustomobject]@{
      Version       = 1
      DataSource    = $chosen.DataSource
      InstanceName  = $chosen.InstanceName
      Edition       = $chosen.Edition
      SharePath     = $Share
      StagingPath   = $Staging
      IntervalHours = $Hours
      HourlyKeep    = $Hourly
      DailyKeepDays = $DailyDays
      RecoveryMode       = $RecoveryMode
      LogIntervalMinutes = $LogIntervalMinutes
      FullEveryHours     = $FullEveryHours
      CompressBackups    = [bool]$CompressBackups
      RestoreTesting     = [bool]$RestoreTesting
      RestoreTestTime    = $RestoreTestTime
      SqlUser       = $sqlUser
      SqlServiceAccount = $sqlAccount
      UseWindowsAuth = [bool]$WindowsAuth
      NoHashVerify  = [bool]$SkipHash
      CreatedUtc    = (Get-Date).ToUniversalTime().ToString('o')
    }
  # A reconfigure keeps every setting setup does not itself own - alerting, the active
  # encryption key, OnlyDatabase. Writing only the object above used to drop them all, so
  # re-running setup from the app silently turned alerting off and left an encrypting
  # host without its key id (every pass then failed). Setup's own values still win.
  $previousConfig = $null
  if (Test-Path -LiteralPath (Get-SebConfigPath)) { try { $previousConfig = Read-SebConfig } catch { } }
  $finalConfig = Merge-SebPreservedConfig -New $newConfig -Previous $previousConfig
  # A key imported before this server had a config is still its key: recording it keeps plaintext refused.
  if (Set-SebActiveKeyIfNone -Config $finalConfig -Escrows @(Get-SebLocalKeyEscrows)) {
    Write-SebLog ('recorded the encryption key {0} this server already holds' -f $finalConfig.ActiveKeyId)
  }
  Write-SebConfig $finalConfig
  Write-SebImportedKeyGateWarning -Config $finalConfig

  Write-Host ''
  Write-Host ('Setup complete. Config in {0}' -f $script:SebConfigDir)
  Write-Host 'Next:  -Install -As Task     (or -As Service, which needs nssm.exe)'
}

# "Access is denied" on its own is the least useful thing a backup tool can say.
# It does not name the path, the account, or which of the several things setup
# touches was refused - and this is the tool whose entire premise is being
# debuggable during a change window. Built as a pure function so the wording is
# tested rather than only seen when it is already 2am.
# Quote a string for a PowerShell single-quoted literal.
function Get-SebPsLiteral {
  param([string]$Text)
  return "'" + ($Text -replace "'", "''") + "'"
}

# Can the account that will ACTUALLY run the backups write to the share?
#
# This used to probe as whoever ran -Setup, which is nobody in the real picture: the
# scheduled task runs as SYSTEM and reaches a network share as the MACHINE account.
# Testing the elevated operator is wrong in both directions - it fails when the
# machine account is fine, and passes when it is not, which is the worse half. Seen
# on a share granting BUILTIN\Users: the operator could write, the machine account
# could not, and a caller-side probe would have greenlit an install whose every
# backup then failed to copy.
#
# So run the probe where the work happens. Setup is already elevated, so it can
# register a short-lived task as SYSTEM, have that try the write, and read back what
# happened. Slower than a local file write, and the only version that answers the
# question that matters.
# The script the SYSTEM probe task runs, as lines. Pulled out as its own function
# because it is generated code, and generated code that is never parsed is a guess.
#
# EVERY concatenation is parenthesised, and that is not style. In PowerShell the
# comma binds TIGHTER than +, so inside @( ... ) an unparenthesised
# 'text ' + $x + ' more' splits into three array elements instead of one string. The
# file then has "Set-Content -LiteralPath" on one line and the path on the next,
# which still parses - it just runs Set-Content with no path and then tries to run
# "-Value" as a command. The probe would have reported that SYSTEM cannot write no
# matter what the permissions actually were, and blocked every setup.
function Get-SebShareProbeBody {
  param([string]$ProbeFile, [string]$ResultFile)
  $p = Get-SebPsLiteral $ProbeFile
  $r = Get-SebPsLiteral $ResultFile
  return @(
    '$ErrorActionPreference = ''Stop''',
    'try {',
    ('  Set-Content -LiteralPath ' + $p + ' -Value ''probe'' -Encoding ASCII'),
    ('  Remove-Item -LiteralPath ' + $p + ' -Force -ErrorAction SilentlyContinue'),
    ('  Set-Content -LiteralPath ' + $r + ' -Value ''OK'' -Encoding ASCII'),
    '}',
    'catch {',
    ('  Set-Content -LiteralPath ' + $r + ' -Value ("FAIL " + $_.Exception.Message) -Encoding ASCII'),
    '}'
  )
}

function Test-SebShareWritableAsSystem {
  param([string]$Share, [int]$TimeoutSec = 120)

  $taskName = 'SqlExpressBackup-ShareProbe'
  $id = [Guid]::NewGuid().ToString('N')
  $resultFile = Join-Path $script:SebConfigDir ('shareprobe-' + $id + '.txt')
  $scriptFile = Join-Path $script:SebConfigDir ('shareprobe-' + $id + '.ps1')
  $probeFile = Join-Path $Share ('.seb-systemprobe-' + $id + '.tmp')

  $body = Get-SebShareProbeBody -ProbeFile $probeFile -ResultFile $resultFile
  Set-Content -LiteralPath $scriptFile -Value $body -Encoding ASCII

  try {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
      -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptFile + '"')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -StartWhenAvailable
    [void](Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force)
    Start-ScheduledTask -TaskName $taskName
    $probeRun = Wait-SebScheduledRun -TaskName $taskName -TimeoutSec $TimeoutSec

    if (-not $probeRun.Completed) {
      return [pscustomobject]@{ Ok = $false; Inconclusive = $true; Detail = 'the probe task did not finish in time' }
    }
    if (-not (Test-Path -LiteralPath $resultFile)) {
      return [pscustomobject]@{ Ok = $false; Inconclusive = $true; Detail = 'the probe task ran but wrote no result' }
    }
    $text = (Get-Content -LiteralPath $resultFile -Raw).Trim()
    if ($text -eq 'OK') { return [pscustomobject]@{ Ok = $true; Inconclusive = $false; Detail = 'SYSTEM wrote to the share' } }
    return [pscustomobject]@{ Ok = $false; Inconclusive = $false; Detail = ($text -replace '^FAIL\s*', '') }
  }
  finally {
    try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
    Remove-Item -LiteralPath $scriptFile -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
  }
}

function Get-SebShareDenialMessage {
  param([string]$Share, [string]$Account, [string]$MachineAccount, [string]$Original)
  $msg = "cannot write to the share '$Share' as $Account"
  if (-not [string]::IsNullOrWhiteSpace($Original)) { $msg += " - $Original" }
  $msg += ". Nothing has been changed."
  $msg += " Check that this account has write access to the share AND to the folder behind it;"
  $msg += " a share can grant Full while NTFS underneath refuses."
  if (-not [string]::IsNullOrWhiteSpace($MachineAccount)) {
    $msg += " The scheduled backup will reach it as $MachineAccount, not as you, so that account needs the same access."
  }
  return $msg
}

function Get-SebMachineAccount {
  param([string]$Domain = $env:USERDOMAIN, [string]$Computer = $env:COMPUTERNAME)
  if ([string]::IsNullOrWhiteSpace($Computer)) { return '' }
  if ([string]::IsNullOrWhiteSpace($Domain) -or ($Domain -ieq $Computer)) { return ($Computer + '$') }
  return ($Domain + '\' + $Computer + '$')
}

function Get-SebUncPath {
  param([string]$HostName, [string]$ShareName)
  return ('\\' + $HostName + '\' + $ShareName)
}

# The identity that will actually run every backup is NOT the operator running
# -Setup. Under Windows authentication the scheduled task connects as the account
# it runs as - SYSTEM - so proving the operator can log in proves nothing about
# the thing that does the work. Without this check, setup passes cleanly and every
# run afterwards fails at six-hour intervals with a login error nobody is watching.
function Get-SebLoginProbeSql {
  param([string]$LoginName)
  $literal = Get-SebSqlLiteral $LoginName
  return @"
SELECT sp.name AS name,
       sp.is_disabled AS is_disabled,
       IS_SRVROLEMEMBER('sysadmin', sp.name) AS is_sysadmin,
       IS_SRVROLEMEMBER('dbcreator', sp.name) AS is_dbcreator
FROM sys.server_principals AS sp
WHERE sp.name = $literal AND sp.type IN ('U', 'G')
"@
}

function Test-SebLoginUsable {
  param([object[]]$Rows = @(), [string]$LoginName)
  if (@($Rows).Count -eq 0) {
    return [pscustomobject]@{
      Ok     = $false
      Reason = ("SQL Server has no login for $LoginName, so the scheduled backup would fail every time it ran. " +
        "Create it on the instance: CREATE LOGIN [$LoginName] FROM WINDOWS; " +
        "ALTER SERVER ROLE [dbcreator] ADD MEMBER [$LoginName];  (or use a SQL login instead of -UseWindowsAuth)")
    }
  }
  $row = $Rows[0]
  $disabled = Get-SebValue $row.is_disabled
  if ($null -ne $disabled -and [bool]$disabled) {
    return [pscustomobject]@{ Ok = $false; Reason = "the login $LoginName exists but is DISABLED: ALTER LOGIN [$LoginName] ENABLE;" }
  }
  $sysadmin = [int](Get-SebValue $row.is_sysadmin)
  $dbcreator = [int](Get-SebValue $row.is_dbcreator)
  if ($sysadmin -ne 1 -and $dbcreator -ne 1) {
    return [pscustomobject]@{
      Ok     = $false
      Reason = ("the login $LoginName exists but holds neither sysadmin nor dbcreator, so it cannot back up every " +
        "database: ALTER SERVER ROLE [dbcreator] ADD MEMBER [$LoginName];")
    }
  }
  return [pscustomobject]@{ Ok = $true; Reason = "$LoginName can log in and has the rights to back up" }
}

function Test-SebScheduledIdentity {
  param($Connection, [string]$LoginName = 'NT AUTHORITY\SYSTEM')
  $rows = Invoke-SebSqlTable -Connection $Connection -Sql (Get-SebLoginProbeSql -LoginName $LoginName)
  return (Test-SebLoginUsable -Rows $rows -LoginName $LoginName)
}

# Create a folder on this host and share it over SMB.
#
# Be clear about what this is worth: a share on the SAME machine is not an offsite
# copy. If this disk or this host dies, the backup dies with it. It is useful for
# proving the whole UNC path end to end and as a staging point to mirror elsewhere;
# it is not disaster recovery. Point -SharePath at a different server when you can.
#
# SYSTEM reaching \\thishost\share over the loopback authenticates as the COMPUTER
# account, not as SYSTEM, so the machine account is what has to be granted on both
# the share and the file system.
# The folder ACL, built and returned rather than applied. Separated because applying
# it needs a real folder and elevation, and a rule that can only be checked by an
# administrator on a live host is a rule nobody checks. This way the composition is
# asserted directly - see deploy of the SQL service read grant in the test suite.
function New-SebShareAcl {
  param([string]$MachineAccount, [string]$SqlAccount)
  $acl = New-Object System.Security.AccessControl.DirectorySecurity
  $acl.SetAccessRuleProtection($true, $false)
  $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
  $none = [System.Security.AccessControl.PropagationFlags]::None
  foreach ($sid in @(
      (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::LocalSystemSid, $null)),
      (New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)))) {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, $none, 'Allow')))
  }
  if (-not [string]::IsNullOrWhiteSpace($MachineAccount)) {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.NTAccount($MachineAccount)), 'Modify', $inherit, $none, 'Allow')))
  }
  # Read, not Modify: SQL must be able to RESTORE from here and nothing more. It
  # writes through staging, so it has no business altering what is already archived.
  if (-not [string]::IsNullOrWhiteSpace($SqlAccount)) {
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
        (New-Object System.Security.Principal.NTAccount($SqlAccount)), 'ReadAndExecute', $inherit, $none, 'Allow')))
  }
  return $acl
}

# The SQL service account has to be granted READ here too, and that is not symmetry
# for its own sake. Backups are written by SQL into staging and copied here by the
# engine, so the copies land owned by the engine and SQL cannot open them - which
# nothing notices, because BACKUP never reads them back. It surfaces the first time
# somebody tries to RESTORE, which is the worst possible moment to find out. Found
# by an actual restore drill, not by review: every backup verified, every pass
# green, and RESTORE FILELISTONLY still failed with operating system error 5.
#
# It needs granting in TWO places, and the identities are not interchangeable. Over
# a LOCAL loopback UNC the service presents as its own virtual account, so that
# account needs both the share and the file system. Reaching a REMOTE share it
# presents as the computer account instead. Grant only one and exactly one of those
# two paths is broken.
# Share-level permissions the backups need, applied idempotently. Separated so the
# reuse path and the create path grant exactly the same thing - the bug this fixes
# was the two drifting apart, with only the create path granting the SQL service.
function Grant-SebShareAccess {
  param([string]$ShareName, [string]$MachineAccount, [string]$SqlAccount)
  Import-SebShippedModule -Command 'Grant-SmbShareAccess' -Module 'SmbShare'
  if (-not [string]::IsNullOrWhiteSpace($MachineAccount)) {
    [void](Grant-SmbShareAccess -Name $ShareName -AccountName $MachineAccount -AccessRight Full -Force -ErrorAction SilentlyContinue)
  }
  if (-not [string]::IsNullOrWhiteSpace($SqlAccount)) {
    [void](Grant-SmbShareAccess -Name $ShareName -AccountName $SqlAccount -AccessRight Read -Force -ErrorAction SilentlyContinue)
  }
}

function New-SebLocalShare {
  param(
    [string]$FolderPath,
    [string]$ShareName,
    [string]$MachineAccount = (Get-SebMachineAccount),
    [string]$SqlAccount
  )
  Import-SebShippedModule -Command 'Set-Acl' -Module 'Microsoft.PowerShell.Security'
  Import-SebShippedModule -Command 'Get-SmbShare' -Module 'SmbShare'

  if (-not (Test-Path -LiteralPath $FolderPath)) {
    [void](New-Item -ItemType Directory -Path $FolderPath -Force)
    Write-SebLog ('created backup folder {0}' -f $FolderPath)
  }

  Set-Acl -Path $FolderPath -AclObject (New-SebShareAcl -MachineAccount $MachineAccount -SqlAccount $SqlAccount)

  $existing = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
  if ($null -ne $existing) {
    $existingPath = [string]$existing.Path
    if ($existingPath.TrimEnd('\') -ine $FolderPath.TrimEnd('\')) {
      throw ("a share named '$ShareName' already exists on this host and points at '$existingPath', not '$FolderPath'. " +
        'Remove it or choose another -ShareName rather than repointing something that may be in use.')
    }
    Write-SebLog ("share '{0}' already exists at {1} - reusing it" -f $ShareName, $FolderPath)
    # Reusing a share must NOT mean reusing its permissions unquestioned. The rule
    # that the SQL service needs read to RESTORE was added after some shares already
    # existed, so a re-setup over an old share left restore-from-UNC broken while the
    # NTFS ACL (re-applied above) looked fine - the exact split that made a backup
    # readable locally and unreadable over its own share. Grant-SmbShareAccess is
    # idempotent, so the grants are re-applied every time rather than only at
    # creation. This is what the else branch does for a NEW share; the two must match.
    Grant-SebShareAccess -ShareName $ShareName -MachineAccount $MachineAccount -SqlAccount $SqlAccount
  }
  else {
    $full = @('BUILTIN\Administrators')
    if (-not [string]::IsNullOrWhiteSpace($MachineAccount)) { $full += $MachineAccount }
    $params = @{ Name = $ShareName; Path = $FolderPath; FullAccess = $full; Description = 'SQL Express backups' }
    if (-not [string]::IsNullOrWhiteSpace($SqlAccount)) { $params['ReadAccess'] = @($SqlAccount) }
    [void](New-SmbShare @params)
    Write-SebLog ("shared {0} as '{1}', full access to {2}{3}" -f $FolderPath, $ShareName, ($full -join ' and '),
      $(if (-not [string]::IsNullOrWhiteSpace($SqlAccount)) { ", read to $SqlAccount" } else { '' }))
  }

  return (Get-SebUncPath -HostName $env:COMPUTERNAME -ShareName $ShareName)
}

# Wait for a scheduled task to finish and hand back what it returned.
#
# This exists so the full install can prove the backup works AS SYSTEM. Running a
# pass in-process proves only that the elevated administrator could do it, and the
# administrator is not the account that will run it every six hours: SYSTEM
# reaching \\thishost\share over the loopback authenticates as the COMPUTER
# account, and its SQL login is a different principal too. Proving the wrong
# identity is how a scheduled job passes its install and then fails forever.
#
# The state reader and the sleeper are injected so the polling is testable without
# a real task and without actually waiting.
function Wait-SebScheduledRun {
  param(
    [string]$TaskName,
    [int]$TimeoutSec = 900,
    [scriptblock]$StateReader,
    [scriptblock]$ResultReader,
    [scriptblock]$Sleeper
  )
  if (-not $StateReader) { $StateReader = { param($n) [string](Get-ScheduledTask -TaskName $n -ErrorAction Stop).State } }
  if (-not $ResultReader) { $ResultReader = { param($n) [int](Get-ScheduledTaskInfo -TaskName $n -ErrorAction Stop).LastTaskResult } }
  if (-not $Sleeper) { $Sleeper = { param($sec) Start-Sleep -Seconds $sec } }

  $waited = 0
  $step = 3
  while ($waited -lt $TimeoutSec) {
    $state = & $StateReader $TaskName
    if ($state -ne 'Running') {
      return [pscustomobject]@{ Completed = $true; Result = (& $ResultReader $TaskName); WaitedSec = $waited }
    }
    & $Sleeper $step
    $waited += $step
  }
  return [pscustomobject]@{ Completed = $false; Result = $null; WaitedSec = $waited }
}

# Turn a task result code into something an operator can act on. The codes are the
# script's own exit codes, because that is what Task Scheduler records.
function Get-SebRunVerdict {
  param($Completed, $Result)
  if (-not $Completed) {
    return 'still running after the wait - it is not stuck, large databases simply take a while. Check -Status later.'
  }
  if ($null -eq $Result) { return 'finished, but Task Scheduler recorded no result code.' }
  switch ([int]$Result) {
    0 { return 'every database was backed up and landed on the share.' }
    1 { return 'PARTIAL - a database failed, or a copy is still waiting for the share. Run -Status and read the log.' }
    2 { return 'FAILED - nothing was backed up. Run -Status and read the log.' }
    default { return ('the task exited with code ' + $Result + ' - it did not get as far as reporting a backup result. Read the log.') }
  }
}

function Write-SebCheck {
  param([bool]$Ok, [string]$What)
  if ($Ok) { $script:SebStPass++; Write-Host ('  [ OK ] ' + $What) }
  else { $script:SebStFail++; Write-Host ('  [FAIL] ' + $What) -ForegroundColor Red }
  # Also report the step as a stage. The self test spends minutes on preparation -
  # resolving the service account, proving staging is writable with a real backup -
  # all of it before any [JOB] marker exists. Without this the console sat at
  # '(preparing) 0%' for over five minutes while working perfectly, which is the same
  # fault as a finished job drawing an empty bar: the readout cannot tell the
  # operator apart from a hang.
  $short = $What
  if ($short.Length -gt 58) { $short = $short.Substring(0, 55) + '...' }
  Write-SebStage -Database '' -Stage $short
}

# A complete live proof against the real engine, in a throwaway location, on a
# database this creates and drops. It exists because the unit suite cannot see the
# things that actually break an install: whether the SQL service account can write
# to staging, whether this edition rejects COMPRESSION, whether retention prunes
# real files, and whether the file on the share genuinely restores.
#
# It never touches an existing database - the pass is scoped by OnlyDatabase - and
# it needs no elevation, because it works in a folder it creates and owns and
# connects with the caller's own Windows credentials.
# ---------------------------------------------------------------------------
# RESTORE
#
# The console drives these. They deliberately live here rather than in the window,
# because the engine already performs HEADERONLY, FILELISTONLY and RESTORE ... WITH
# MOVE inside the self test, and that code is exercised on every run. A second
# implementation in C# would be two things that must agree forever about relocation
# and recovery state, and they would diverge at the worst possible time.
#
# Output is JSON on one line, because the caller is a program. Everything a human
# needs is already in the log.

# What a restore needs to know, readable WITHOUT elevation.
#
# Restoring requires sysadmin on the instance, which is a SQL right - it does not
# require local administrator, and demanding one to get the other would be a lie
# about what the operation needs. config.json is deliberately locked to SYSTEM and
# Administrators because it holds sealed credentials; public.json carries the same
# instance and share paths for exactly this kind of reader.
# The two encryption fields from config.json or public.json (both carry them), defaulting to
# off / none when absent so a never-encrypted instance reads cleanly. Set says whether EncryptBackups was
# ever written: "never set" (a rebuilt server after -ImportEncryptionKey) is not "switched off".
function Get-SebEncryptionMarker {
  param($Source)
  $enc = $false; $id = ''; $set = $false
  if ($null -ne $Source) {
    if ($Source.PSObject.Properties['EncryptBackups'] -and $null -ne $Source.EncryptBackups) { $enc = [bool]$Source.EncryptBackups; $set = $true }
    if ($Source.PSObject.Properties['ActiveKeyId'] -and $null -ne $Source.ActiveKeyId) { $id = [string]$Source.ActiveKeyId }
  }
  return [pscustomobject]@{ Encrypt = $enc; KeyId = $id; Set = $set }
}

# Encryption is "established" once it was switched on or a key was ever made. Restore (T8)
# reads this to refuse plaintext/unauthenticated sets - from public.json, without elevation.
function Test-SebEncryptionEstablished {
  param($Context)
  if ($null -eq $Context) { return $false }
  $m = Get-SebEncryptionMarker $Context
  return ($m.Encrypt -or $m.KeyId -ne '')
}

# The refuse-unencrypted GATE, from the local public.json/config, which a share-writer cannot change. On while
# encryption is switched on, and on a server that holds a key but has never had the setting written (rebuilt,
# key imported). Not merely "a key exists": -EncryptBackups Off keeps the key, and an operator who deliberately
# went back to plaintext must be able to restore those new backups.
function Test-SebRefuseUnencrypted {
  param($Context)
  if ($null -eq $Context) { return $false }
  $m = Get-SebEncryptionMarker $Context
  if ($m.Encrypt) { return $true }
  return (-not $m.Set -and $m.KeyId -ne '')
}

# A key and no EncryptBackups setting turns the refusal on while backups stay plaintext. Nothing else would
# say so, so the key import and -Setup do, with the way out for both kinds of server. $null = no config yet.
function Write-SebImportedKeyGateWarning {
  param($Config)
  if ($null -ne $Config) {
    $m = Get-SebEncryptionMarker $Config
    if ($m.Set -or $m.KeyId -eq '') { return }
  }
  Write-SebLog ('this server holds an imported backup key and encryption has not been switched on or off here: new backups are NOT encrypted, yet restore refuses unencrypted backups, its own included. Rebuilding after a disaster: run -Reschedule -EncryptBackups On. To keep backing up unencrypted and restore those as before: run -Reschedule -EncryptBackups Off.') 'WARN'
}

# The restore context carries EncryptBackups as $null when it was never written, so the gate can tell.
function New-SebRestoreContextObject {
  param($Source)
  $m = Get-SebEncryptionMarker $Source
  $enc = $null
  if ($m.Set) { $enc = $m.Encrypt }
  return [pscustomobject]@{ DataSource = [string]$Source.DataSource; SharePath = [string]$Source.SharePath; EncryptBackups = $enc; ActiveKeyId = $m.KeyId }
}

function Read-SebRestoreContext {
  $ctx = $null
  try {
    $cfg = Read-SebConfig
    $ctx = New-SebRestoreContextObject $cfg
  }
  catch {
    $p = Get-SebPublicPath
    if (-not (Test-Path -LiteralPath $p)) {
      throw 'no configuration found. Run -Setup first, or start the console as an administrator if the settings exist but cannot be read.'
    }
    $j = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
    $ctx = New-SebRestoreContextObject $j
  }
  # -SharePath on a restore mode reads backups from another folder with the share's layout -
  # the one -FetchOffsite fills from the immutable copy when the real share is gone.
  if (-not [string]::IsNullOrWhiteSpace($script:SebRestoreShareOverride)) { $ctx.SharePath = $script:SebRestoreShareOverride }
  return $ctx
}

# A UNC pointing at THIS host, resolved to the folder behind it.
#
# The local-share setup grants the SMB share to Administrators and the machine
# account, which is what the SYSTEM scheduled task needs - and means an ordinary
# operator is refused at the share even though they can read the folder perfectly
# well. Restoring is not an administrative act, so being blocked by a share ACL that
# exists for the scheduler would be an accident, not a policy.
function Resolve-SebLocalShare {
  param([string]$Root)
  if ([string]::IsNullOrWhiteSpace($Root) -or $Root.Length -lt 3 -or $Root[0] -ne [char]92 -or $Root[1] -ne [char]92) { return $Root }
  $sep = [char]92
  $parts = @($Root.TrimStart($sep).Split($sep))
  if ($parts.Count -lt 2) { return $Root }
  $host_ = $parts[0]
  if ($host_ -ne $env:COMPUTERNAME -and $host_ -ne 'localhost' -and $host_ -ne '.') { return $Root }
  try {
    Import-SebShippedModule -Command 'Get-SmbShare' -Module 'SmbShare'
    $share = Get-SmbShare -Name $parts[1] -ErrorAction SilentlyContinue
    if ($null -eq $share) { return $Root }
    $local = [string]$share.Path
    if ($parts.Count -gt 2) {
      $rest = ($parts[2..($parts.Count - 1)]) -join $sep
      if (-not [string]::IsNullOrWhiteSpace($rest)) { $local = [System.IO.Path]::Combine($local, $rest) }
    }
    if (Test-Path -LiteralPath $local) { return $local }
  }
  catch { }
  return $Root
}

function Get-SebRestoreCatalogue {
  param([string]$Root, [bool]$Established = $false, [bool]$AllowUnencrypted = $true)
  $sets = @()
  if ([string]::IsNullOrWhiteSpace($Root)) { return $sets }
  # Prefer the UNC, because that is what the scheduler writes and what the operator
  # sees in the settings - but fall back to the folder behind it rather than
  # reporting no backups exist when the truth is this account cannot open the share.
  try { if (-not (Test-Path -LiteralPath $Root)) { $Root = Resolve-SebLocalShare -Root $Root } }
  catch { $Root = Resolve-SebLocalShare -Root $Root }
  try { if (-not (Test-Path -LiteralPath $Root)) { return $sets } }
  catch { return $sets }
  # <root>\<host>\<instance>\<database>\<kind>\<db>_<stamp>.bak (or .bak.zip, compressed)
  foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.bak(\.zip)?(\.enc)?$' })) {
    if ($Established -and -not $AllowUnencrypted -and $f.Name -notlike '*.enc') {
      Write-SebLog ('excluding {0} from the restore set: not encrypted, and encryption is on (or a key was imported) - use -AllowUnencryptedSource to include it' -f $f.Name) 'WARN'
      continue
    }
    $kind = Split-Path -Leaf (Split-Path -Parent $f.FullName)
    $db = Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $f.FullName))
    $stamp = Get-SebStampFromName -Name $f.Name -Fallback $f.LastWriteTime
    $sets += [pscustomobject]@{
      Database = $db
      Kind     = $kind
      Path     = $f.FullName
      Bytes    = $f.Length
      TakenUtc = $stamp.ToUniversalTime().ToString('o')
    }
  }
  return @($sets | Sort-Object Database, @{ Expression = 'TakenUtc'; Descending = $true })
}

# Can the SQL SERVICE read this file? Not can the operator - those are different
# accounts, and the difference is the fault a restore drill found: every backup
# verified, every pass green, and RESTORE FILELISTONLY refused with operating system
# error 5 because the copies were written by the engine and never granted to SQL.
#
# Asked BEFORE the operator commits to anything, because the symptom reads as a
# corrupt backup and is not.
function Test-SebRestoreReadable {
  param($Connection, [string]$Path)
  try {
    [void](Invoke-SebSqlTable -Connection $Connection -Sql ('RESTORE FILELISTONLY FROM DISK = {0}' -f (Get-SebSqlLiteral $Path)))
    return @{ Ok = $true; Reason = '' }
  }
  catch {
    $m = [string]$_.Exception.Message
    if ($m -match 'operating system error 5' -or $m -match 'Access is denied') {
      return @{ Ok = $false; Reason = 'denied' }
    }
    return @{ Ok = $false; Reason = $m }
  }
}

function Get-SebRestoreInspect {
  param($Connection, [string]$Path)
  $readable = Test-SebRestoreReadable -Connection $Connection -Path $Path
  $result = [ordered]@{
    Path = $Path; Readable = $readable.Ok; ReadReason = $readable.Reason
    Database = ''; TakenUtc = ''; Compressed = $false; Files = @(); Verified = $null; Error = ''
  }
  if (-not $readable.Ok) { return $result }
  try {
    $h = Invoke-SebSqlTable -Connection $Connection -Sql ('RESTORE HEADERONLY FROM DISK = {0}' -f (Get-SebSqlLiteral $Path))
    if ($h.Count -gt 0) {
      $result.Database = [string](Get-SebValue $h[0].DatabaseName)
      $finish = Get-SebValue $h[0].BackupFinishDate
      if ($finish) { $result.TakenUtc = ([datetime]$finish).ToUniversalTime().ToString('o') }
      $result.Compressed = ([long](Get-SebValue $h[0].CompressedBackupSize) -lt [long](Get-SebValue $h[0].BackupSize))
    }
    $fl = Invoke-SebSqlTable -Connection $Connection -Sql ('RESTORE FILELISTONLY FROM DISK = {0}' -f (Get-SebSqlLiteral $Path))
    $files = @()
    foreach ($row in $fl) {
      $files += [pscustomobject]@{
        LogicalName = [string](Get-SebValue $row.LogicalName)
        Type        = [string](Get-SebValue $row.Type)
        SizeBytes   = [long](Get-SebValue $row.Size)
      }
    }
    $result.Files = $files
  }
  catch { $result.Error = [string]$_.Exception.Message }
  return $result
}

# The physical target paths a restore would write, one per file in Files order: the
# .mdf / .ndf / .ldf leaves under the chosen data and log directories. Both the MOVE
# clauses and the pre-restore clobber check derive from THIS single source, so the
# clobber check tests the exact paths the restore will write. It used to re-parse the
# path back out of the generated 'MOVE x TO ''path''' T-SQL, which mangled any path
# containing a quote (the doubled '' survived) or the literal ' TO ' (split wrongly) -
# so the check could look at the wrong file and let RESTORE overwrite a real database.
function Get-SebRestoreTargets {
  param($Files, [string]$TargetName, [string]$DataDir, [string]$LogDir)
  $targets = @()
  $dataIndex = 0
  foreach ($f in @($Files)) {
    $isLog = ([string]$f.Type -eq 'L')
    $dir = if ($isLog) { $LogDir } else { $DataDir }
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = $DataDir }
    # The first data file is <name>.mdf; further ones must not collide with it.
    if ($isLog) { $leaf = $TargetName + '_log.ldf' }
    elseif ($dataIndex -eq 0) { $leaf = $TargetName + '.mdf'; $dataIndex++ }
    else { $leaf = ($TargetName + '_' + $dataIndex + '.ndf'); $dataIndex++ }
    # [IO.Path]::Combine, not Join-Path. Join-Path RESOLVES the path and throws
    # "a drive with the name 'D' does not exist" for any drive this machine lacks -
    # and the machine building the statement is not necessarily the one that will run
    # it. Restoring to another instance is a first-class case; failing because the
    # console cannot see the target's drive letters would be absurd.
    $targets += [System.IO.Path]::Combine($dir, $leaf)
  }
  return $targets
}

# The MOVE clauses. Two folders is the common case - all data files to one, the log
# to another - which is how NetWorker frames it and is markedly better than editing
# one row per file. Per-file override sits on top of that, not instead of it.
function Get-SebRestoreMoveClauses {
  param($Files, [string]$TargetName, [string]$DataDir, [string]$LogDir)
  $targets = @(Get-SebRestoreTargets -Files $Files -TargetName $TargetName -DataDir $DataDir -LogDir $LogDir)
  $moves = @()
  $i = 0
  foreach ($f in @($Files)) {
    $moves += ('MOVE {0} TO {1}' -f (Get-SebSqlLiteral ([string]$f.LogicalName)), (Get-SebSqlLiteral ([string]$targets[$i])))
    $i++
  }
  return $moves
}

function Get-SebRestoreSql {
  param(
    [string]$Path, [string]$TargetName, $Files,
    [string]$DataDir, [string]$LogDir,
    [string]$RecoveryState = 'RECOVERY',
    [bool]$Replace = $false, [bool]$RestrictedUser = $false
  )
  $with = @()
  $with += Get-SebRestoreMoveClauses -Files $Files -TargetName $TargetName -DataDir $DataDir -LogDir $LogDir
  $state = $RecoveryState.ToUpperInvariant()
  if ($state -ne 'RECOVERY' -and $state -ne 'NORECOVERY' -and $state -ne 'STANDBY') { $state = 'RECOVERY' }
  $with += $state
  if ($Replace) { $with += 'REPLACE' }
  if ($RestrictedUser) { $with += 'RESTRICTED_USER' }
  $with += 'STATS = 5'
  return ('RESTORE DATABASE {0} FROM DISK = {1} WITH {2}' -f
    (Get-SebQuotedName $TargetName), (Get-SebSqlLiteral $Path), ($with -join ', '))
}

# Pure. Map one RESTORE HEADERONLY row to a catalogue fact. Every field goes through
# Get-SebValue so a NULL column arrives as $null (not DBNull, which [decimal] throws on).
# CheckpointLSN is what a differential's DatabaseBackupLSN points at, so the restore
# planner needs it to match a diff to its base full.
function Get-SebHeaderFactsFromRow {
  param($Row, [string]$File, [string]$Kind)
  if ($null -eq $Row) { return $null }
  $finish = Get-SebValue $Row.BackupFinishDate
  # A header with no finish time cannot be placed on the restore timeline - treat it as
  # unusable (corrupt/truncated header) and skip it, rather than crash the [datetime] cast.
  if ($null -eq $finish) { return $null }
  return [pscustomobject]@{
    Kind = $Kind
    File = $File
    FirstLSN = [decimal](Get-SebValue $Row.FirstLSN)
    LastLSN = [decimal](Get-SebValue $Row.LastLSN)
    DatabaseBackupLSN = [decimal](Get-SebValue $Row.DatabaseBackupLSN)
    CheckpointLSN = [decimal](Get-SebValue $Row.CheckpointLSN)
    Finish = [datetime]$finish
  }
}

# Serialize a catalogue fact to sidecar JSON. LSNs are strings so numeric(25,0) precision
# survives ConvertFrom-Json (which would coerce a big JSON number to a lossy double).
function Get-SebSidecarJson {
  param($Facts)
  $o = [ordered]@{
    Kind              = [string]$Facts.Kind
    FirstLSN          = [string]$Facts.FirstLSN
    LastLSN           = [string]$Facts.LastLSN
    DatabaseBackupLSN = [string]$Facts.DatabaseBackupLSN
    CheckpointLSN     = [string]$Facts.CheckpointLSN
    Finish            = $Facts.Finish.ToString('o')
  }
  return (ConvertTo-Json $o -Compress)
}

# Parse sidecar JSON back into the same fact shape Get-SebHeaderFactsFromRow produces.
# File and Kind come from the caller (folder-derived), matching the HEADERONLY path.
#
# Finish is parsed with an EXPLICIT invariant-culture, round-trip-kind parse rather than
# a plain [datetime] cast. ToString('o') above is always invariant/Gregorian, but the
# implicit [datetime] cast on the way back uses the CURRENT culture's calendar - on a
# host set to a non-Gregorian calendar (Thai Buddhist, UmAlQura, etc.) that silently
# reads the same digits as a different year. This script runs unattended on whatever
# locale the server has, so the parse must not depend on it.
function Get-SebHeaderFactsFromSidecar {
  param([string]$Json, [string]$File, [string]$Kind)
  $o = ConvertFrom-Json $Json
  $finish = [datetime]::Parse(
    [string]$o.Finish,
    [System.Globalization.CultureInfo]::InvariantCulture,
    [System.Globalization.DateTimeStyles]::RoundtripKind)
  return [pscustomobject]@{
    Kind              = $Kind
    File              = $File
    FirstLSN          = [decimal]$o.FirstLSN
    LastLSN           = [decimal]$o.LastLSN
    DatabaseBackupLSN = [decimal]$o.DatabaseBackupLSN
    CheckpointLSN     = [decimal]$o.CheckpointLSN
    Finish            = $finish
  }
}

# Impure. Read one backup file's header and map it. RESTORE HEADERONLY returns a
# FirstLSN/LastLSN/DatabaseBackupLSN/CheckpointLSN/BackupFinishDate row per backup set.
function Get-SebRestoreHeaderFacts {
  param($Connection, [string]$File, [string]$Kind)
  $rows = Invoke-SebSqlTable -Connection $Connection -Sql ('RESTORE HEADERONLY FROM DISK = {0}' -f (Get-SebSqlLiteral $File))
  if ($rows.Count -eq 0) { return $null }
  return Get-SebHeaderFactsFromRow -Row $rows[0] -File $File -Kind $Kind
}

# Facts for one share file: if a .meta.json sidecar sits beside it (a compressed backup),
# read the facts from the sidecar (no decompress); otherwise RESTORE HEADERONLY the plain
# file. SidecarReader is injectable for testing (defaults to reading the sidecar file).
function Get-SebFactsForFile {
  param($Connection, [string]$File, [string]$Kind, [scriptblock]$SidecarReader)
  $sidecar = Get-SebSidecarName $File
  if (-not $SidecarReader) {
    $SidecarReader = { param([string]$p) if (Test-Path -LiteralPath $p) { return (Get-Content -LiteralPath $p -Raw) } else { return $null } }
  }
  $json = & $SidecarReader $sidecar
  if ($null -ne $json) { return (Get-SebHeaderFactsFromSidecar -Json $json -File $File -Kind $Kind) }
  return (Get-SebRestoreHeaderFacts -Connection $Connection -File $File -Kind $Kind)
}

# Impure. Enumerate a database's backup folders on the share and read each file's header
# into a catalogue for Get-SebRestorePlan. Fulls live in hourly/ and daily/, diffs in
# diff/, logs in log/.
function Get-SebPointCatalogue {
  param($Connection, [string]$Root, [string]$HostName, [string]$InstanceLabel, [string]$Database, [bool]$Established = $false, [bool]$AllowUnencrypted = $true, $ExcludedCount = $null)  # optional [ref] counter
  $cat = New-Object System.Collections.ArrayList
  $map = @{ hourly = 'full'; daily = 'full'; diff = 'diff'; log = 'log' }
  foreach ($folderKind in $map.Keys) {
    $dir = Get-SebBackupPath -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Database $Database -Kind $folderKind
    foreach ($fact in @(Get-SebFolderFacts -Directory $dir)) {
      # Only the restore set is narrowed: a non-.enc file here is a downgrade/substitution risk once
      # encryption is on. (.enc v1 and v2 both stay - a mixed chain is legitimate.)
      if ($Established -and -not $AllowUnencrypted -and $fact.FullName -notlike '*.enc') {
        Write-SebLog ('excluding {0} from the restore set: not encrypted, and encryption is on (or a key was imported) - use -AllowUnencryptedSource to include it' -f (Split-Path -Leaf $fact.FullName)) 'WARN'
        if ($null -ne $ExcludedCount) { $ExcludedCount.Value = [int]$ExcludedCount.Value + 1 }
        continue
      }
      try {
        $h = Get-SebFactsForFile -Connection $Connection -File $fact.FullName -Kind $map[$folderKind]
        if ($null -ne $h) { [void]$cat.Add($h) }
      }
      catch {
        Write-SebLog ('skipping an unreadable backup header in the ' + $folderKind + ' folder') 'WARN'
      }
    }
  }
  return @($cat.ToArray())
}

# Pure. Turn a Get-SebPointCatalogue result into the {Name;Timestamp;FirstLSN;LastLSN}
# facts Get-SebChainRetentionPlan expects, split by kind. Name is the file leaf so the
# retention plan's delete lists can be matched back to files by leaf name.
function Get-SebChainFactsFromCatalogue {
  param([object[]]$Catalogue = @())
  $mk = {
    param($e)
    [pscustomobject]@{ Name = (Split-Path -Leaf $e.File); Timestamp = $e.Finish; FirstLSN = $e.FirstLSN; LastLSN = $e.LastLSN }
  }
  return [pscustomobject]@{
    Fulls = @($Catalogue | Where-Object { $_.Kind -eq 'full' } | ForEach-Object { & $mk $_ })
    Diffs = @($Catalogue | Where-Object { $_.Kind -eq 'diff' } | ForEach-Object { & $mk $_ })
    Logs  = @($Catalogue | Where-Object { $_.Kind -eq 'log' }  | ForEach-Object { & $mk $_ })
  }
}

# Pure. Given a catalogue for ONE database and a target time, return the ordered
# restore steps (full -> optional diff -> contiguous logs, last one STOPAT+RECOVERY),
# or an { Error } describing why the target is not recoverable. LSNs are decimals.
function Get-SebRestorePlan {
  param([object[]]$Catalogue = @(), [datetime]$StopAt)
  $fulls = @($Catalogue | Where-Object { $_.Kind -eq 'full' } | Sort-Object Finish, FirstLSN)
  $eligible = @($fulls | Where-Object { $_.Finish -le $StopAt })
  if ($eligible.Count -eq 0) {
    return [pscustomobject]@{ Error = ('target is before the earliest full backup (earliest recoverable: {0:yyyy-MM-dd HH:mm:ss})' -f $fulls[0].Finish) }
  }
  $base = $eligible[$eligible.Count - 1]
  $steps = New-Object System.Collections.ArrayList
  [void]$steps.Add([pscustomobject]@{ Kind = 'full'; File = $base.File; Recovery = $false; StopAt = $null })

  $chainLsn = [decimal]$base.LastLSN
  # A differential's database_backup_lsn records its base full's CHECKPOINT LSN, not
  # the full's first LSN - those two only coincide when the database was idle for the
  # whole full backup. Matching on FirstLSN silently drops every diff for a database
  # that took writes during its full.
  $diffs = @($Catalogue | Where-Object {
      $_.Kind -eq 'diff' -and [decimal]$_.DatabaseBackupLSN -eq [decimal]$base.CheckpointLSN -and $_.Finish -le $StopAt
    } | Sort-Object Finish, FirstLSN)
  if ($diffs.Count -gt 0) {
    $diff = $diffs[$diffs.Count - 1]
    [void]$steps.Add([pscustomobject]@{ Kind = 'diff'; File = $diff.File; Recovery = $false; StopAt = $null })
    $chainLsn = [decimal]$diff.LastLSN
  }

  # Keyed on LastLSN, not FirstLSN: a log that STARTS before the chain point but ENDS
  # past it (e.g. bracketing a differential's LSN, the L1 case) is still the next log
  # that must be applied - filtering on FirstLSN would wrongly exclude it.
  $logs = @($Catalogue | Where-Object { $_.Kind -eq 'log' -and [decimal]$_.LastLSN -gt $chainLsn } | Sort-Object { [decimal]$_.FirstLSN })
  $spanning = $null
  $prevLast = $chainLsn
  foreach ($log in $logs) {
    if ([decimal]$log.FirstLSN -gt $prevLast) {
      return [pscustomobject]@{ Error = ('gap in the log chain: no backup bridges LSN {0} to {1} ({2}) - the chain is broken and this point cannot be restored' -f $prevLast, $log.FirstLSN, $log.File) }
    }
    if ($log.Finish -ge $StopAt) { $spanning = $log; break }
    [void]$steps.Add([pscustomobject]@{ Kind = 'log'; File = $log.File; Recovery = $false; StopAt = $null })
    $prevLast = [decimal]$log.LastLSN
  }
  if ($null -eq $spanning) {
    $latest = if ($logs.Count -gt 0) { $logs[$logs.Count - 1].Finish } elseif ($diffs.Count -gt 0) { $diffs[$diffs.Count - 1].Finish } else { $base.Finish }
    return [pscustomobject]@{ Error = ('target is after the newest log backup (latest recoverable: {0:yyyy-MM-dd HH:mm:ss})' -f $latest) }
  }
  [void]$steps.Add([pscustomobject]@{ Kind = 'log'; File = $spanning.File; Recovery = $true; StopAt = $StopAt })
  return [pscustomobject]@{ Steps = @($steps.ToArray()) }
}

# Pure. The RESTORE T-SQL for one plan step. Full carries WITH NORECOVERY, plus REPLACE
# only when the caller asks for it - a fresh restore-as-new-name has no files of its own
# to overwrite, but a re-run (e.g. after a corrected -StopAt) does, and must not
# silently replace them without -Replace - plus the MOVE clauses that relocate the files
# to the new name; diff/log continue the chain; the final (Recovery) log recovers WITH
# STOPAT at the target instant. ISO 8601 STOPAT so SQL parses it unambiguously
# regardless of server locale.
function Get-SebRestoreStepSql {
  param($Step, [string]$RestoreAs, [bool]$Replace = $false, [string[]]$MoveClauses = @(), [string]$SourceFile = '')
  $target = Get-SebQuotedName $RestoreAs
  $file = $Step.File
  if (-not [string]::IsNullOrWhiteSpace($SourceFile)) { $file = $SourceFile }
  $literal = Get-SebSqlLiteral $file
  # A step marked Recovery ends the sequence. With a StopAt that is a point-in-time log;
  # without one (a restore test's "latest recoverable point") the last step - full, diff
  # or log - simply recovers.
  $state = 'NORECOVERY'
  if ($Step.Recovery) { $state = 'RECOVERY' }
  if ($Step.Kind -eq 'full') {
    $with = @($state)
    if ($Replace) { $with += 'REPLACE' }
    $with += $MoveClauses
    return ('RESTORE DATABASE {0} FROM DISK = {1} WITH {2}' -f $target, $literal, ($with -join ', '))
  }
  if ($Step.Kind -eq 'diff') {
    return ('RESTORE DATABASE {0} FROM DISK = {1} WITH {2}' -f $target, $literal, $state)
  }
  if ($Step.Recovery -and $null -ne $Step.StopAt) {
    $stop = Get-SebSqlLiteral (([datetime]$Step.StopAt).ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture))
    return ('RESTORE LOG {0} FROM DISK = {1} WITH STOPAT = {2}, RECOVERY' -f $target, $literal, $stop)
  }
  return ('RESTORE LOG {0} FROM DISK = {1} WITH {2}' -f $target, $literal, $state)
}

# Impure. Build the catalogue, plan the point-in-time restore, and run each step. The
# catalogue call is @()-wrapped so a single-fact catalogue is not collapsed to a scalar.
#
# The file list for the full step comes from Get-SebRestoreInspect (RESTORE
# FILELISTONLY) against that step's OWN backup file - the same call the -RestoreRun
# dispatch makes against -RestoreFrom - fetched ONCE and reused both for the
# pre-existence guard below and for the full step's MOVE clauses, so the guard checks
# the exact files the restore is about to write. An unreadable file or an empty file
# list must stop the restore here rather than issue a REPLACE with no MOVE clauses,
# which would restore data/log files back onto their ORIGINAL paths - silently
# overwriting whatever already lives there.
#
# Before any step runs: refuse to clobber a file already on disk unless -Replace says
# to - the same guard -RestoreRun runs, over the same Get-SebRestoreTargets paths. This
# is what makes a re-run with a corrected -StopAt fail loudly instead of silently
# overwriting the first attempt's files. -CloseConnections runs the same SINGLE_USER
# WITH ROLLBACK IMMEDIATE -RestoreRun runs, for the same reason: an open connection to
# the target name blocks the restore outright.
function Invoke-SebRestoreToPoint {
  param($Connection, [string]$Root, [string]$HostName, [string]$InstanceLabel,
        [string]$Database, [string]$RestoreAs, [datetime]$StopAt,
        [string]$DataDir, [string]$LogDir, [string]$WorkDir = '',
        [bool]$Replace = $false, [bool]$CloseConnections = $false,
        [bool]$Established = $false, [bool]$AllowUnencryptedSource = $false)
  # The slot that was asked for, in the share's own folder names: every file of the chain must be bound to it,
  # whatever its path says.
  $slot = @{ Host = (Get-SebSafeName $HostName); Instance = (Get-SebSafeName $InstanceLabel); Db = (Get-SebSafeName $Database) }
  $cat = @(Get-SebPointCatalogue -Connection $Connection -Root $Root -HostName $HostName -InstanceLabel $InstanceLabel -Database $Database -Established $Established -AllowUnencrypted $AllowUnencryptedSource)
  $plan = Get-SebRestorePlan -Catalogue $cat -StopAt $StopAt
  if ($plan.Error) { throw ('cannot restore to that point in time: ' + $plan.Error) }
  [void](Invoke-SebRestoreSteps -Connection $Connection -Steps $plan.Steps -RestoreAs $RestoreAs -DataDir $DataDir -LogDir $LogDir `
    -WorkDir $WorkDir -Replace $Replace -CloseConnections $CloseConnections -SharePath $Root -Established $Established -AllowUnencryptedSource $AllowUnencryptedSource -ExpectedSlot $slot)
}

# Impure. Run an ordered restore plan (Get-SebRestorePlan or Get-SebLatestRestorePlan) into
# RestoreAs - the one executor both the point-in-time restore and the restore test use.
# Returns the full step's file list (sizes included) for callers that need it afterwards.
function Invoke-SebRestoreSteps {
  param($Connection, [object[]]$Steps, [string]$RestoreAs, [string]$DataDir, [string]$LogDir,
        [string]$WorkDir = '', [bool]$Replace = $false, [bool]$CloseConnections = $false, [scriptblock]$BeforeRestore, [string]$SharePath = '', [bool]$Established = $false, [bool]$AllowUnencryptedSource = $false, [hashtable]$ExpectedSlot = $null)
  $decompRoot = $WorkDir
  if ([string]::IsNullOrWhiteSpace($decompRoot)) { $decompRoot = $env:TEMP }
  $decompDir = Join-Path $decompRoot ('seb-restore-' + [Guid]::NewGuid().ToString('N'))
  $plan = [pscustomobject]@{ Steps = @($Steps) }
  try {

    # Verify EVERY file of the chain (MAC + bound context) before the first RESTORE: a refusal on a later step
    # (a relocated log, a pre-4.7.2 host, any tamper) must not arrive after the full step already ran - with
    # -Replace that would leave the target database in RESTORING. The real resolve below re-verifies as it
    # decrypts, which is cheap beside RESTORE.
    $preRing = $null
    foreach ($pre in @($plan.Steps)) {
      $preFile = [string]$pre.File
      if ($Established -and -not $AllowUnencryptedSource -and $preFile -notlike '*.enc') {
        throw ('{0} is not encrypted, and encryption is on (or a key was imported) for this instance - refusing an unauthenticated restore source. Pass -AllowUnencryptedSource to restore it anyway.' -f (Split-Path -Leaf $preFile))
      }
      if ($preFile -notlike '*.enc') { continue }
      if ($null -eq $preRing) {
        Assert-SebDotNet
        try { $preRing = Read-SebKeyring }
        catch { throw ('{0} is encrypted, and the keys are readable only by administrators - run this from an elevated console' -f (Split-Path -Leaf $preFile)) }
      }
      $preExpected = $ExpectedSlot
      if ($null -eq $preExpected) { $preExpected = Get-SebEncRestoreExpected -File $preFile -SharePath $SharePath }
      Unprotect-SebFile -Source $preFile -Destination '' -Keyring $preRing -Expected $preExpected -VerifyOnly
    }

    # A compressed source is expanded into $decompDir and RESTORE reads the plain file AS THE
    # SQL SERVICE ACCOUNT, which cannot read an operator temp folder. Grant that account read
    # here (discovered from the instance), exactly as staging is granted for backup - but only
    # when the plan really has a .zip, so a plain restore creates and grants nothing. The
    # operator owns this fresh dir, so can set its DACL without local admin; a grant that still
    # fails leaves the existing "SQL cannot read" fault rather than a silent one.
    $anyZip = @($plan.Steps | Where-Object { $_.File -like '*.zip' -or $_.File -like '*.enc' }).Count -gt 0
    if ($anyZip) {
      [void](New-Item -ItemType Directory -Path $decompDir -Force)
      $svcAcct = Get-SebSqlServiceAccount -Connection $Connection
      if (-not [string]::IsNullOrWhiteSpace($svcAcct)) {
        try { Set-SebStagingAcl -Path $decompDir -SqlAccount $svcAcct -AlsoGrant @([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) }
        catch { Write-SebLog ('could not grant the SQL service account read on the restore temp folder: {0}' -f $_.Exception.Message) 'WARN' }
      }
    }

    $fullStep = $plan.Steps | Where-Object { $_.Kind -eq 'full' } | Select-Object -First 1
    $fullFile = Resolve-SebRestoreSource -File $fullStep.File -StagingDir $decompDir -SharePath $SharePath -Established $Established -AllowUnencryptedSource $AllowUnencryptedSource -ExpectedSlot $ExpectedSlot
    $fullInfo = Get-SebRestoreInspect -Connection $Connection -Path $fullFile
    if (-not $fullInfo.Readable -or @($fullInfo.Files).Count -eq 0) {
      throw ('cannot read the file list for {0}: {1}' -f $fullStep.File, $fullInfo.ReadReason)
    }

    foreach ($target in @(Get-SebRestoreTargets -Files $fullInfo.Files -TargetName $RestoreAs -DataDir $DataDir -LogDir $LogDir)) {
      if ((Test-Path -LiteralPath $target) -and -not $Replace) {
        throw ('{0} already exists. Restoring would overwrite a file that may belong to another database. Choose a different name, or move that file first.' -f $target)
      }
    }
    # A caller's last word before anything is written (the restore test's space check),
    # with the real file list in hand. Throwing here stops the restore cleanly.
    if ($null -ne $BeforeRestore) { & $BeforeRestore $fullInfo }

    if ($CloseConnections) {
      try { Invoke-SebSqlNonQuery -Connection $Connection -Sql ('ALTER DATABASE {0} SET SINGLE_USER WITH ROLLBACK IMMEDIATE' -f (Get-SebQuotedName $RestoreAs)) }
      catch { }
    }

    $total = $plan.Steps.Count
    $i = 0
    foreach ($step in $plan.Steps) {
      $i++
      Write-SebStage -Database $RestoreAs -Stage ('restore ' + $step.Kind + ' ' + $i + '/' + $total)
      $moves = @()
      if ($step.Kind -eq 'full') { $moves = @(Get-SebRestoreMoveClauses -Files $fullInfo.Files -TargetName $RestoreAs -DataDir $DataDir -LogDir $LogDir) }
      $stepSource = $step.File
      if ($step.Kind -eq 'full') { $stepSource = $fullFile } else { $stepSource = Resolve-SebRestoreSource -File $step.File -StagingDir $decompDir -SharePath $SharePath -Established $Established -AllowUnencryptedSource $AllowUnencryptedSource -ExpectedSlot $ExpectedSlot }
      $sql = Get-SebRestoreStepSql -Step $step -RestoreAs $RestoreAs -Replace $Replace -MoveClauses $moves -SourceFile $stepSource
      Invoke-SebSqlNonQuery -Connection $Connection -Sql $sql
    }
    Write-SebStage -Database $RestoreAs -Stage 'restore complete'
    return $fullInfo
  }
  finally {
    if (Test-Path -LiteralPath $decompDir) { Remove-Item -LiteralPath $decompDir -Recurse -Force -ErrorAction SilentlyContinue }
  }
}

# =====================================================================
# Restore testing
# =====================================================================
#
# A backup nobody has restored is a hope. Once a day (or on demand) the newest backup
# chain of one database - the one tested longest ago - is restored to a scratch database,
# checked with DBCC CHECKDB, recorded, and dropped. A failure is an alert.

# Pure. The newest chain, to the latest point it reaches: the newest full, the newest
# differential taken on THAT full (matched by CheckpointLSN, as Get-SebRestorePlan does),
# then every log after it in LSN order. A gap is an error - a restore test that quietly
# stopped early would prove less than it claims. The final step recovers.
function Get-SebLatestRestorePlan {
  param([object[]]$Catalogue = @())
  $fulls = @($Catalogue | Where-Object { $_.Kind -eq 'full' } | Sort-Object Finish, FirstLSN)
  if ($fulls.Count -eq 0) { return [pscustomobject]@{ Error = 'there is no full backup on the share to restore from' } }
  $base = $fulls[$fulls.Count - 1]
  $steps = New-Object System.Collections.ArrayList
  [void]$steps.Add([pscustomobject]@{ Kind = 'full'; File = $base.File; Recovery = $false; StopAt = $null })
  $chainLsn = [decimal]$base.LastLSN
  $recoveredTo = $base.Finish
  $diffs = @($Catalogue | Where-Object { $_.Kind -eq 'diff' -and [decimal]$_.DatabaseBackupLSN -eq [decimal]$base.CheckpointLSN } | Sort-Object Finish, FirstLSN)
  if ($diffs.Count -gt 0) {
    $diff = $diffs[$diffs.Count - 1]
    [void]$steps.Add([pscustomobject]@{ Kind = 'diff'; File = $diff.File; Recovery = $false; StopAt = $null })
    $chainLsn = [decimal]$diff.LastLSN
    $recoveredTo = $diff.Finish
  }
  $prevLast = $chainLsn
  # File as the tie-break so two copies of one log (plain and .zip) resolve the same way every run.
  foreach ($log in @($Catalogue | Where-Object { $_.Kind -eq 'log' -and [decimal]$_.LastLSN -gt $chainLsn } | Sort-Object { [decimal]$_.FirstLSN }, File)) {
    if ([decimal]$log.LastLSN -le $prevLast) { continue }   # already covered (a duplicate of an applied range)
    if ([decimal]$log.FirstLSN -gt $prevLast) {
      return [pscustomobject]@{ Error = ('the log chain is broken: nothing bridges LSN {0} to {1} ({2}) - a restore past that point is impossible' -f $prevLast, $log.FirstLSN, (Split-Path -Leaf ([string]$log.File))) }
    }
    [void]$steps.Add([pscustomobject]@{ Kind = 'log'; File = $log.File; Recovery = $false; StopAt = $null })
    $prevLast = [decimal]$log.LastLSN
    $recoveredTo = $log.Finish
  }
  $steps[$steps.Count - 1].Recovery = $true
  return [pscustomobject]@{ Steps = @($steps.ToArray()); RecoveredTo = $recoveredTo }
}

# Pure. The restore test's plan, with the reason when the encrypted-only catalogue left nothing usable:
# $Excluded is how many plaintext sets the gate dropped. A plan that does exist but was built with sets
# excluded carries a Note, so the operator knows the newest chain may be a stale encrypted one.
function Resolve-SebRestoreTestPlan {
  param([object[]]$Catalogue = @(), [int]$Excluded = 0)
  $plan = Get-SebLatestRestorePlan -Catalogue $Catalogue
  if ($Excluded -le 0) { return $plan }
  $why = ('{0} plaintext backup set(s) were excluded because encryption is on (or a key was imported)' -f $Excluded)
  if ($plan.Error) {
    return [pscustomobject]@{ Error = ('{0}, and no usable encrypted chain is available yet ({1}) - take an encrypted full backup, or pass -AllowUnencryptedSource' -f $why, $plan.Error) }
  }
  $plan | Add-Member -NotePropertyName Note -NotePropertyValue ($why + '; this test covers the newest encrypted chain only (pass -AllowUnencryptedSource to include them)') -Force
  return $plan
}

# Pure. Which database to test: never tested first, then the longest ago, ties by name.
function Select-SebRestoreTestDatabase {
  param([string[]]$Databases = @(), $History)
  $ranked = foreach ($db in @($Databases | Where-Object { $_ })) {
    $last = $null
    if ($null -ne $History) {
      $entry = $null
      if ($History -is [System.Collections.IDictionary]) { if ($History.Contains($db)) { $entry = $History[$db] } }
      elseif ($History.PSObject.Properties[$db]) { $entry = $History.$db }
      if ($null -ne $entry) { $last = ConvertFrom-SebUtc $entry.LastUtc }
    }
    if ($null -eq $last) { $last = [datetime]::MinValue }
    [pscustomobject]@{ Name = $db; Last = $last }
  }
  $pick = @($ranked | Sort-Object Last, Name) | Select-Object -First 1
  if ($null -eq $pick) { return $null }
  return $pick.Name
}

# The scratch name. The prefix is reserved: leftovers carrying it are ours to drop.
$script:SebRestoreTestPrefix = 'SebRestoreTest_'
function Get-SebRestoreTestName {
  param([string]$Database)
  return ($script:SebRestoreTestPrefix + ($Database -replace '[^A-Za-z0-9_]', '_'))
}

function Test-SebRestoreTestSpace {
  param([long]$RequiredBytes, [long]$FreeBytes)
  return ($FreeBytes -ge [long]([math]::Ceiling($RequiredBytes * 1.1)))
}

function Get-SebRestoreTestConditions {
  param($Result)
  $owner = 'restore-test:' + $Result.Database
  if ($Result.Result -eq 'failed') {
    return @(New-SebAlertCondition -Key ('restore-test-failed:' + $Result.Database) -Severity 'critical' -Owner $owner -Message (
        'The restore test of {0} FAILED - its newest backup could not be proven restorable: {1}' -f $Result.Database, $Result.Message))
  }
  if ($Result.Result -eq 'skipped') {
    return @(New-SebAlertCondition -Key ('restore-test-skipped:' + $Result.Database) -Severity 'warning' -Owner $owner -Message (
        'The restore test of {0} was skipped: {1}' -f $Result.Database, $Result.Message))
  }
  return @()
}

# Drop a scratch database, whatever state it is in (a failed RESTORE leaves it RESTORING,
# where SET SINGLE_USER is refused, so that is attempted and allowed to fail).
function Remove-SebRestoreTestDatabase {
  param($Connection, [string]$Name)
  if (-not $Name.StartsWith($script:SebRestoreTestPrefix, [System.StringComparison]::Ordinal)) { throw "refusing to drop $Name - not a restore-test database" }
  $q = Get-SebQuotedName $Name
  $lit = Get-SebSqlLiteral $Name
  try { Invoke-SebSqlNonQuery -Connection $Connection -Sql ("IF DB_ID({0}) IS NOT NULL AND DATABASEPROPERTYEX({0}, 'Status') = 'ONLINE' ALTER DATABASE {1} SET SINGLE_USER WITH ROLLBACK IMMEDIATE" -f $lit, $q) } catch { }
  Invoke-SebSqlNonQuery -Connection $Connection -Sql ("IF DB_ID({0}) IS NOT NULL DROP DATABASE {1}" -f $lit, $q)
}

# Impure. Test one database, one test at a time: the scratch database name and work folder are fixed, so two
# runs would destroy each other's and report a restore failure that is not one. A second run waits, then stands
# down with Result 'busy', which is neither recorded nor alerted.
function Invoke-SebRestoreTest {
  param($Connection, $Config, [string]$Database, [int]$LockWaitSeconds = 300)
  $lock = Get-SebMutex -Name 'SqlExpressBackup-RestoreTest' -WaitSeconds $LockWaitSeconds -Shared
  if ($null -eq $lock) {
    Write-SebLog ('restore test of {0}: another restore test is already running - this one is standing down' -f $Database) 'WARN'
    return [pscustomobject]@{ Database = $Database; Result = 'busy'; Message = 'another restore test is already running'; LastUtc = (Get-Date).ToUniversalTime().ToString('o'); DurationSeconds = 0; Steps = 0; RecoveredToUtc = '' }
  }
  try { return (Invoke-SebRestoreTestLocked -Connection $Connection -Config $Config -Database $Database) }
  finally {
    try { $lock.ReleaseMutex() } catch { }
    $lock.Dispose()
  }
}

# The test itself. Only Invoke-SebRestoreTest calls this. Never throws.
function Invoke-SebRestoreTestLocked {
  param($Connection, $Config, [string]$Database)
  $started = (Get-Date).ToUniversalTime()
  $watch = [System.Diagnostics.Stopwatch]::StartNew()
  $name = Get-SebRestoreTestName -Database $Database
  $workDir = Join-Path ([string]$Config.StagingPath) 'restore-test'
  $result = [pscustomobject]@{ Database = $Database; Result = 'failed'; Message = ''; LastUtc = $started.ToString('o'); DurationSeconds = 0; Steps = 0; RecoveredToUtc = '' }
  try {
    # Anything left by an interrupted earlier test goes first - only ever our own prefix.
    $leftovers = Invoke-SebSqlTable -Connection $Connection -Sql ("SELECT name FROM sys.databases WHERE name LIKE {0}" -f (Get-SebSqlLiteral ($script:SebRestoreTestPrefix.Replace('_', '[_]') + '%')))
    foreach ($row in @($leftovers)) {
      if ($null -eq $row) { continue }
      $leftover = [string](Get-SebValue $row.name)
      if ([string]::IsNullOrWhiteSpace($leftover)) { continue }   # an empty result set, not a database
      Write-SebLog ('dropping {0}, left by an interrupted restore test' -f $leftover) 'WARN'
      Remove-SebRestoreTestDatabase -Connection $Connection -Name $leftover
    }
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    [void](New-Item -ItemType Directory -Path $workDir -Force)
    # Staging is granted to the SQL service account; say so again for the subfolder in case
    # inheritance was broken, because RESTORE writes these files as that account.
    # Whoever runs the test keeps the right to clean the folder up afterwards.
    if (-not [string]::IsNullOrWhiteSpace([string]$Config.SqlServiceAccount)) {
      try { Set-SebStagingAcl -Path $workDir -SqlAccount ([string]$Config.SqlServiceAccount) -AlsoGrant @([System.Security.Principal.WindowsIdentity]::GetCurrent().Name) } catch { }
    }

    Write-SebLog ('restore test: {0} -> {1}' -f $Database, $name)
    $established = Test-SebRefuseUnencrypted $Config
    $excluded = 0
    $cat = @(Get-SebPointCatalogue -Connection $Connection -Root ([string]$Config.SharePath) -HostName $env:COMPUTERNAME -InstanceLabel ([string]$Config.InstanceName) -Database $Database -Established $established -AllowUnencrypted $AllowUnencryptedSource -ExcludedCount ([ref]$excluded))
    $plan = Resolve-SebRestoreTestPlan -Catalogue $cat -Excluded $excluded
    if ($plan.Error) { throw $plan.Error }
    if ($plan.PSObject.Properties['Note']) { Write-SebLog ('restore test of {0}: {1}' -f $Database, $plan.Note) 'WARN' }
    $result.Steps = @($plan.Steps).Count

    # Invoked from inside Invoke-SebRestoreSteps; $workDir resolves to the same folder
    # there (its -WorkDir) and here.
    $spaceCheck = {
      param($info)
      $need = [long]0
      foreach ($f in @($info.Files)) { $need += [long]$f.SizeBytes }
      $drive = New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $workDir).Path))
      if (-not (Test-SebRestoreTestSpace -RequiredBytes $need -FreeBytes $drive.AvailableFreeSpace)) {
        throw ('SEB_RESTORE_TEST_SPACE the restored copy needs about {0} MB and the staging drive has {1} MB free' -f [long]($need * 1.1 / 1MB), [long]($drive.AvailableFreeSpace / 1MB))
      }
    }
    $slot = @{ Host = (Get-SebSafeName $env:COMPUTERNAME); Instance = (Get-SebSafeName ([string]$Config.InstanceName)); Db = (Get-SebSafeName $Database) }
    [void](Invoke-SebRestoreSteps -Connection $Connection -Steps $plan.Steps -RestoreAs $name -DataDir $workDir -LogDir $workDir -WorkDir $workDir -BeforeRestore $spaceCheck -SharePath ([string]$Config.SharePath) -Established $established -AllowUnencryptedSource $AllowUnencryptedSource -ExpectedSlot $slot)

    Write-SebStage -Database $name -Stage 'checkdb'
    Invoke-SebSqlNonQuery -Connection $Connection -Sql ('DBCC CHECKDB ({0}) WITH NO_INFOMSGS, ALL_ERRORMSGS' -f (Get-SebQuotedName $name))
    $result.Result = 'ok'
    $result.RecoveredToUtc = ([datetime]$plan.RecoveredTo).ToUniversalTime().ToString('o')
    $result.Message = ('{0} step(s) restored to {1:yyyy-MM-dd HH:mm}; DBCC CHECKDB clean' -f $result.Steps, [datetime]$plan.RecoveredTo)
    if ($plan.PSObject.Properties['Note']) { $result.Message += ('; NOTE: ' + $plan.Note) }
  }
  catch {
    $msg = [string]$_.Exception.Message
    if ($msg -match '^SEB_RESTORE_TEST_SPACE (.*)$') { $result.Result = 'skipped'; $result.Message = $Matches[1] }
    else { $result.Result = 'failed'; $result.Message = $msg }
  }
  finally {
    try { Remove-SebRestoreTestDatabase -Connection $Connection -Name $name }
    catch { Write-SebLog ('could not drop the restore-test database {0}: {1}' -f $name, $_.Exception.Message) 'WARN' }
    if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue }
    $watch.Stop()
    $result.DurationSeconds = [int]$watch.Elapsed.TotalSeconds
  }
  $level = 'INFO'
  if ($result.Result -ne 'ok') { $level = 'WARN' }
  Write-SebLog ('restore test of {0}: {1} - {2} ({3}s)' -f $Database, $result.Result, $result.Message, $result.DurationSeconds) $level
  return $result
}

# The databases a restore test can choose from: those with a folder of backups for this
# host and instance on the share.
function Get-SebRestoreTestCandidates {
  param($Config)
  $root = Join-Path (Join-Path ([string]$Config.SharePath) (Get-SebSafeName $env:COMPUTERNAME)) (Get-SebSafeName ([string]$Config.InstanceName))
  if (-not (Test-Path -LiteralPath $root)) { return @() }
  return @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object {
      @(Get-SebFolderFacts -Directory (Join-Path $_.FullName 'hourly')).Count -gt 0 -or @(Get-SebFolderFacts -Directory (Join-Path $_.FullName 'daily')).Count -gt 0
    } | ForEach-Object { $_.Name })
}

# Record a result in state (next to the others) and hand it to alerting.
function Save-SebRestoreTestResult {
  param($Config, $Result)
  if ($Result.Result -eq 'busy') { return }   # nothing was tested: keep the last real result and its alert
  $state = Read-SebState
  $tests = [ordered]@{}
  if ($state.PSObject.Properties['RestoreTests'] -and $null -ne $state.RestoreTests) {
    foreach ($p in @($state.RestoreTests.PSObject.Properties)) { $tests[$p.Name] = $p.Value }
  }
  $tests[$Result.Database] = $Result
  Write-SebState ([pscustomobject]@{ RestoreTests = $tests })
  Invoke-SebAlertEvaluation -Config $Config -Owners @('restore-test:' + $Result.Database) -Conditions @(Get-SebRestoreTestConditions -Result $Result)
}

function Invoke-SebSelfTest {
  param([string]$PinnedInstance, [string]$WorkRoot)

  $script:SebStPass = 0
  $script:SebStFail = 0
  $script:SebCompression = 'unknown'
  $testDb = 'SqlExpressBackup_SelfTest'
  $restoredDb = $testDb + '_Restored'

  if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    $WorkRoot = Join-Path $env:TEMP ('seb-selftest-' + [Guid]::NewGuid().ToString('N'))
  }
  $share = Join-Path $WorkRoot 'share'
  $staging = Join-Path $WorkRoot 'staging'
  $cfgDir = Join-Path $WorkRoot 'cfg'
  $savedConfigDir = $script:SebConfigDir
  $connection = $null

  Write-Host ''
  Write-Host '== SELF TEST =========================================================='
  Write-Host ('   working folder: ' + $WorkRoot)
  Write-Host ''

  try {
    foreach ($d in @($WorkRoot, $share, $staging, $cfgDir)) { [void](New-Item -ItemType Directory -Path $d -Force) }
    $script:SebConfigDir = $cfgDir

    # 1. discovery
    $instances = @(Get-SebInstanceList)
    Write-SebCheck ($instances.Count -gt 0) ('found {0} SQL instance(s) on this host' -f $instances.Count)
    if ($instances.Count -eq 0) { throw 'no SQL Server instance on this host - nothing to test' }
    $chosen = $instances[0]
    if ($PinnedInstance) {
      $chosen = $instances | Where-Object { $_.InstanceName -eq $PinnedInstance -or $_.DataSource -eq $PinnedInstance } | Select-Object -First 1
      if (-not $chosen) { throw "instance '$PinnedInstance' was not found on this host" }
    }
    Write-Host ('         using {0}  ({1}, {2})' -f $chosen.DataSource, $chosen.Edition, $chosen.Version)

    # 2. connect as the caller
    $connection = New-SebSqlConnection -DataSource $chosen.DataSource -WindowsAuth
    Write-SebCheck $true ('connected to {0} with Windows authentication' -f $chosen.DataSource)

    $roles = Invoke-SebSqlTable -Connection $connection -Sql "SELECT IS_SRVROLEMEMBER('dbcreator') AS dbc, IS_SRVROLEMEMBER('sysadmin') AS sa"
    $mayCreate = (([int](Get-SebValue $roles[0].dbc) -eq 1) -or ([int](Get-SebValue $roles[0].sa) -eq 1))
    Write-SebCheck $mayCreate 'this login may create a database (needed to make a throwaway one)'
    if (-not $mayCreate) { throw 'self-test needs dbcreator or sysadmin to create its own scratch database' }

    # 3. staging permissions - the defect that breaks every untested install
    $sqlAccount = Get-SebAclIdentity (Get-SebServiceAccount -ServiceName $chosen.ServiceName)
    Write-SebCheck (-not [string]::IsNullOrWhiteSpace($sqlAccount)) ('SQL service account resolved: {0}' -f $sqlAccount)
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    Set-SebStagingAcl -Path $staging -SqlAccount $sqlAccount -AlsoGrant @($me)
    Set-SebStagingAcl -Path $share -SqlAccount $sqlAccount -AlsoGrant @($me)
    Test-SebStagingWritable -Connection $connection -Staging $staging -SqlAccount $sqlAccount
    Write-SebCheck $true 'SQL Server can write to the staging folder (proved with a real backup)'

    # 4. a scratch database with known contents
    Invoke-SebSqlNonQuery -Connection $connection -Sql "USE master; IF DB_ID('$testDb') IS NOT NULL BEGIN ALTER DATABASE [$testDb] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$testDb]; END"
    Invoke-SebSqlNonQuery -Connection $connection -Sql "CREATE DATABASE [$testDb]"
    Invoke-SebSqlNonQuery -Connection $connection -Sql "USE [$testDb]; CREATE TABLE dbo.Probe(id int identity primary key, payload char(400) not null); INSERT dbo.Probe(payload) SELECT TOP 5000 'x' FROM sys.all_columns a CROSS JOIN sys.all_columns b"
    Invoke-SebSqlNonQuery -Connection $connection -Sql 'USE master'
    $seeded = [int](Get-SebValue (Invoke-SebSqlTable -Connection $connection -Sql "SELECT COUNT(*) AS n FROM [$testDb].dbo.Probe")[0].n)
    Write-SebCheck ($seeded -eq 5000) ('scratch database [{0}] created with {1} rows' -f $testDb, $seeded)

    $cfg = [pscustomobject]@{
      DataSource        = $chosen.DataSource
      InstanceName      = $chosen.InstanceName
      SharePath         = $share
      StagingPath       = $staging
      IntervalHours     = 6
      HourlyKeep        = 3
      DailyKeepDays     = 7
      SqlUser           = ''
      UseWindowsAuth    = $true
      NoHashVerify      = $false
      SqlServiceAccount = $sqlAccount
      OnlyDatabase      = $testDb
    }
    $hourlyDir = Get-SebBackupPath -Root $share -HostName $env:COMPUTERNAME -InstanceLabel $chosen.InstanceName -Database $testDb -Kind 'hourly'
    $dailyDir = Get-SebBackupPath -Root $share -HostName $env:COMPUTERNAME -InstanceLabel $chosen.InstanceName -Database $testDb -Kind 'daily'

    # 5. one real pass
    Write-Host ''
    Write-Host '   -- pass 1: a real backup -------------------------------------------'
    $rc = Invoke-SebPass -Config $cfg
    Write-SebCheck ($rc -eq 0) ('pass returned {0} (0 = everything backed up and copied)' -f $rc)
    Write-SebCheck ((@(Get-SebFolderFacts -Directory $hourlyDir)).Count -eq 1) 'one backup landed in hourly'
    Write-SebCheck ((@(Get-SebFolderFacts -Directory $dailyDir)).Count -eq 1) "and today's daily archive was promoted"
    Write-SebCheck ((@(Get-ChildItem -LiteralPath $staging -Filter '*.bak' -File)).Count -eq 0) 'staging was drained after the copy was verified'

    # 6. retention, against real files
    Write-Host ''
    Write-Host '   -- pass 2: retention under pressure ---------------------------------'
    $seedFile = (Get-ChildItem -LiteralPath $hourlyDir -Filter '*.bak' -File | Select-Object -First 1).FullName
    foreach ($h in @(6, 12, 18, 24)) {
      Copy-Item -LiteralPath $seedFile -Destination (Join-Path $hourlyDir (Get-SebFileName -Database $testDb -Stamp (Get-Date).AddHours(-$h)))
    }
    foreach ($d in 1..8) {
      Copy-Item -LiteralPath $seedFile -Destination (Join-Path $dailyDir (Get-SebFileName -Database $testDb -Stamp (Get-Date).AddDays(-$d)))
    }
    $oldest = Get-SebFileName -Database $testDb -Stamp (Get-Date).AddHours(-24)
    Write-Host ('         seeded hourly={0} daily={1}' -f (@(Get-SebFolderFacts -Directory $hourlyDir)).Count, (@(Get-SebFolderFacts -Directory $dailyDir)).Count)
    Start-Sleep -Seconds 1
    [void](Invoke-SebPass -Config $cfg)
    $hourlyNow = @(Get-SebFolderFacts -Directory $hourlyDir)
    $dailyNow = @(Get-SebFolderFacts -Directory $dailyDir)
    Write-SebCheck ($hourlyNow.Count -eq 3) ('hourly pruned to HourlyKeep=3 (now {0})' -f $hourlyNow.Count)
    Write-SebCheck ($dailyNow.Count -eq 7) ('daily pruned to DailyKeepDays=7 (now {0})' -f $dailyNow.Count)
    Write-SebCheck (@($hourlyNow | ForEach-Object { $_.Name }) -notcontains $oldest) 'the oldest hourly backup is the one that went'

    # 7. a share it cannot reach
    Write-Host ''
    Write-Host '   -- pass 3: the share is unreachable ---------------------------------'
    $blocker = Join-Path $WorkRoot 'not-a-directory.txt'
    Set-Content -LiteralPath $blocker -Value 'stands in for an unreachable share' -Encoding ASCII
    $cfgBad = $cfg.PSObject.Copy()
    $cfgBad.SharePath = Join-Path $blocker 'share'
    Start-Sleep -Seconds 1
    $rcBad = Invoke-SebPass -Config $cfgBad
    $stBad = Read-SebState
    Write-SebCheck ($rcBad -eq 1) ('pass returned {0} (1 = backed up, but not yet on the share)' -f $rcBad)
    Write-SebCheck (@($stBad.Pending).Count -gt 0) ('{0} copy(s) recorded as pending' -f @($stBad.Pending).Count)
    Write-SebCheck ((@(Get-ChildItem -LiteralPath $staging -Filter '*.bak' -File)).Count -gt 0) 'the verified backup is held in staging, not thrown away'

    # 8. the only question that finally matters
    Write-Host ''
    Write-Host '   -- does the file on the share actually restore? ----------------------'
    $newest = Get-ChildItem -LiteralPath $hourlyDir -Filter '*.bak' -File | Sort-Object Name -Descending | Select-Object -First 1
    $header = Invoke-SebSqlTable -Connection $connection -Sql ('RESTORE HEADERONLY FROM DISK = ' + (Get-SebSqlLiteral $newest.FullName))
    Write-SebCheck ([int](Get-SebValue $header[0].BackupType) -eq 1) 'the file on the share is a FULL backup'
    Write-SebCheck ([bool](Get-SebValue $header[0].HasBackupChecksums)) 'it carries backup checksums'
    $fileList = Invoke-SebSqlTable -Connection $connection -Sql ('RESTORE FILELISTONLY FROM DISK = ' + (Get-SebSqlLiteral $newest.FullName))
    $moves = @()
    foreach ($f in $fileList) {
      $ext = '.mdf'
      if ([string](Get-SebValue $f.Type) -eq 'L') { $ext = '.ldf' }
      $logical = [string](Get-SebValue $f.LogicalName)
      $moves += ('MOVE ' + (Get-SebSqlLiteral $logical) + ' TO ' + (Get-SebSqlLiteral (Join-Path $staging ($restoredDb + '_' + (Get-SebSafeName $logical) + $ext))))
    }
    Invoke-SebSqlNonQuery -Connection $connection -Sql ("RESTORE DATABASE [$restoredDb] FROM DISK = " + (Get-SebSqlLiteral $newest.FullName) + ' WITH ' + ($moves -join ', ') + ', RECOVERY')
    $back = [int](Get-SebValue (Invoke-SebSqlTable -Connection $connection -Sql "SELECT COUNT(*) AS n FROM [$restoredDb].dbo.Probe")[0].n)
    Write-SebCheck ($back -eq 5000) ('restored from the share copy and read back {0} of 5000 rows' -f $back)
  }
  finally {
    if ($null -ne $connection) {
      foreach ($d in @($restoredDb, $testDb)) {
        try { Invoke-SebSqlNonQuery -Connection $connection -Sql "USE master; IF DB_ID('$d') IS NOT NULL BEGIN ALTER DATABASE [$d] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$d]; END" }
        catch { Write-Host ('  note: could not drop ' + $d + ' - ' + $_.Exception.Message) }
      }
      $connection.Dispose()
    }
    try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    $script:SebConfigDir = $savedConfigDir
  }

  Write-Host ''
  Write-Host '== RESULT ============================================================='
  Write-Host ('   {0} checks passed, {1} failed' -f $script:SebStPass, $script:SebStFail)
  Write-Host ('   scratch database dropped, working folder removed')
  if ($script:SebStFail -gt 0) {
    Write-Host '   SELF TEST FAILED' -ForegroundColor Red
    return 1
  }
  Write-Host '   SELF TEST PASSED - this host can back up, retain, and restore.' -ForegroundColor Green
  return 0
}

function Show-SebStatus {
  Write-Host ''
  Write-Host '== Config ============================================================='
  $config = $null
  try { $config = Read-SebConfig } catch { Write-Host ('   ' + $_.Exception.Message) }
  if ($null -ne $config) {
    $factLines = Format-SebConfigFacts -Config $config
    foreach ($line in $factLines) { Write-Host $line }
  }

  Write-Host ''
  Write-Host '== Schedule ==========================================================='
  $schedule = Get-SebScheduleState
  Write-Host ('   scheduled task : {0}' -f $schedule.TaskState)
  Write-Host ('   service        : {0}' -f $schedule.ServiceState)

  Write-Host ''
  Write-Host '== Last run ==========================================================='
  $state = Read-SebState
  Write-Host ('   at      : {0}' -f $state.LastRunUtc)
  Write-Host ('   result  : {0}' -f $state.LastResult)
  Write-Host ('   pending : {0} copy(s) waiting for the share' -f @($state.Pending).Count)

  if ($null -eq $config) { return }

  # Same warning the data pass raises mid-run, surfaced here too so a WARN nobody was
  # watching the console for is still one -Status call away. Full mode only, mirroring
  # Invoke-SebPass: Simple mode never runs a log-backup task, so nothing here would be
  # anything but noise about a task that was never supposed to be running. A SQL probe
  # failure (server unreachable, stale credential) must not take the rest of -Status
  # down with it, so it is caught and reported as a line rather than thrown.
  $recoveryMode = 'Simple'
  if ($config.PSObject.Properties['RecoveryMode']) { $recoveryMode = [string]$config.RecoveryMode }
  if ($recoveryMode -eq 'Full') {
    Write-Host ''
    Write-Host '== Log growth =========================================================='
    $statusConnection = $null
    try {
      if ($config.UseWindowsAuth) {
        $statusConnection = New-SebSqlConnection -DataSource $config.DataSource -WindowsAuth
      }
      else {
        $master = Get-SebMasterKey
        try {
          $blob = Get-Content -LiteralPath (Get-SebCredPath) -Raw
          $statusPassword = Unprotect-SebSecureString -Blob $blob.Trim() -Master $master
        }
        finally { [System.Array]::Clear($master, 0, $master.Length) }
        $statusConnection = New-SebSqlConnection -DataSource $config.DataSource -User $config.SqlUser -Password $statusPassword
      }

      # The same two SQL inputs the data pass reads, read once here too: recovery_model_desc
      # (which databases are FULL) rides along with log_reuse_wait_desc on one sys.databases
      # round trip, and DBCC SQLPERF(LOGSPACE) is the second and last query.
      $dbRows = Invoke-SebSqlTable -Connection $statusConnection -Sql @'
SELECT name, state, source_database_id, is_in_standby, recovery_model_desc, log_reuse_wait_desc
FROM sys.databases
'@
      $eligible = Select-SebDatabase -Rows $dbRows
      $waitByDb = @{}
      $modelByDb = @{}
      foreach ($row in $dbRows) {
        $dbName = [string](Get-SebValue $row.name)
        if (-not $dbName) { continue }
        $modelByDb[$dbName] = [string](Get-SebValue $row.recovery_model_desc)
        $waitByDb[$dbName] = [string](Get-SebValue $row.log_reuse_wait_desc)
      }
      $logSpaceRows = Invoke-SebSqlTable -Connection $statusConnection -Sql 'DBCC SQLPERF(LOGSPACE)'
      $fullDatabases = @($eligible | Where-Object { $modelByDb.ContainsKey($_) -and $modelByDb[$_] -eq 'FULL' })

      if ($fullDatabases.Count -eq 0) {
        Write-Host '   no FULL-recovery databases found'
      }
      else {
        foreach ($db in $fullDatabases) {
          $wait = ''
          if ($waitByDb.ContainsKey($db)) { $wait = $waitByDb[$db] }
          $usedPct = Get-SebLogSpaceUsedPct -Rows $logSpaceRows -Database $db
          if (Get-SebLogGrowthWarning -Wait $wait -UsedPct $usedPct) {
            Write-Host ('   [WARN] {0,-30} {1}% full, waiting on a log backup - is the -BackupLog task running?' -f $db, $usedPct)
          }
          else {
            Write-Host ('   {0,-30} log healthy ({1}% used)' -f $db, $usedPct)
          }

          # Same share layout the data pass writes to and "On the share" below reads back -
          # Get-SebBackupPath applies the same Get-SebSafeName folding to host/instance/db
          # that the pass used when it wrote these files, so this resolves to the same
          # folder even when a name needed sanitizing. Read-only: three folder listings,
          # reduced by the pure Get-SebChainSummary. Inside the same try this whole section
          # is already wrapped in, so a share that has gone unreachable mid-loop reports on
          # the single 'could not probe' line below rather than aborting the rest of -Status.
          $fullFacts = @(Get-SebFolderFacts -Directory (Get-SebBackupPath -Root $config.SharePath -HostName $env:COMPUTERNAME -InstanceLabel $config.InstanceName -Database $db -Kind 'hourly'))
          $diffFacts = @(Get-SebFolderFacts -Directory (Get-SebBackupPath -Root $config.SharePath -HostName $env:COMPUTERNAME -InstanceLabel $config.InstanceName -Database $db -Kind 'diff'))
          $logFacts  = @(Get-SebFolderFacts -Directory (Get-SebBackupPath -Root $config.SharePath -HostName $env:COMPUTERNAME -InstanceLabel $config.InstanceName -Database $db -Kind 'log'))
          $chain = Get-SebChainSummary -Fulls $fullFacts -Diffs $diffFacts -Logs $logFacts -Now (Get-Date)

          $lastFullText = 'none'
          if ($null -ne $chain.LastFull) { $lastFullText = $chain.LastFull.ToString('yyyy-MM-dd HH:mm') }
          $lastLogText = 'none'
          if ($null -ne $chain.LastLog) { $lastLogText = $chain.LastLog.ToString('yyyy-MM-dd HH:mm') }
          $rpoText = 'n/a'
          if ($chain.RpoMinutes -ge 0) { $rpoText = ('{0} min' -f $chain.RpoMinutes) }
          Write-Host ('     {0}: model=FULL  last full={1}  last log={2}  RPO={3}  health={4}' -f $db, $lastFullText, $lastLogText, $rpoText, $chain.Health)
        }
      }
    }
    catch {
      Write-Host ('   could not probe log growth: {0}' -f $_.Exception.Message)
    }
    finally {
      if ($null -ne $statusConnection) { $statusConnection.Close() }
    }
  }

  Write-Host ''
  Write-Host '== On the share ======================================================='
  $root = Join-Path (Join-Path $config.SharePath (Get-SebSafeName $env:COMPUTERNAME)) (Get-SebSafeName $config.InstanceName)
  if (-not (Test-Path -LiteralPath $root)) {
    Write-Host ('   {0} is not reachable or has nothing in it yet' -f $root)
    return
  }
  foreach ($dbDir in (Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
    $hourly = @(Get-SebFolderFacts -Directory (Join-Path $dbDir.FullName 'hourly'))
    $daily = @(Get-SebFolderFacts -Directory (Join-Path $dbDir.FullName 'daily'))
    $newest = 'none'
    if ($hourly.Count -gt 0) {
      $newest = ($hourly | Sort-Object Timestamp -Descending | Select-Object -First 1).Timestamp.ToString('yyyy-MM-dd HH:mm')
    }
    Write-Host ('   {0,-30} hourly={1} daily={2} newest={3}' -f $dbDir.Name, $hourly.Count, $daily.Count, $newest)
  }
}

# =====================================================================

if ($DotSourceOnly) { return }

# When the app reads this output through a pipe, write UTF-8 - the console default (OEM
# 437) turned a database named Cafe-with-an-accent into a name that does not exist, and
# every restore/inspect aimed at it missed. An interactive console is left as it is.
try { if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } } catch { }

# -SharePath means "the share" to -Setup, and "read the backups from here instead" to the
# restore modes - e.g. a folder -FetchOffsite filled from the immutable copy.
$script:SebRestoreShareOverride = ''
if (-not [string]::IsNullOrWhiteSpace($SharePath) -and ($RestoreList -or $RestoreRun -or $RestoreToPoint -or
    -not [string]::IsNullOrWhiteSpace($RestoreInspect) -or -not [string]::IsNullOrWhiteSpace($RestoreVerify))) {
  $script:SebRestoreShareOverride = $SharePath
}

$exitCode = 0
$mutex = $null
try {
  if ($Setup) {
    Assert-SebElevated -Mode 'Setup'
    $existingConfig = $null
    if (Test-Path -LiteralPath (Get-SebConfigPath)) { try { $existingConfig = Read-SebConfig } catch { } }
    $carry = Get-SebSetupCarryOver -Existing $existingConfig -Bound @($PSBoundParameters.Keys) -Values @{
      RecoveryMode = $RecoveryMode; LogIntervalMinutes = $LogIntervalMinutes; FullEveryHours = $FullEveryHours
      CompressBackups = $CompressBackups.IsPresent; NoHashVerify = $NoHashVerify.IsPresent
      RestoreTesting = ($RestoreTesting -eq 'On'); RestoreTestTime = $RestoreTestTime
    }
    Invoke-SebSetup -PinnedInstance $Instance -Share $SharePath -Staging $StagingPath `
      -Hours $IntervalHours -Hourly $HourlyKeep -DailyDays $DailyKeepDays `
      -WindowsAuth:$UseWindowsAuth -SkipHash:([bool]$carry.NoHashVerify) `
      -RecoveryMode ([string]$carry.RecoveryMode) -LogIntervalMinutes ([int]$carry.LogIntervalMinutes) `
      -FullEveryHours ([int]$carry.FullEveryHours) -CompressBackups:([bool]$carry.CompressBackups) `
      -RestoreTesting ([bool]$carry.RestoreTesting) -RestoreTestTime ([string]$carry.RestoreTestTime)
  }
  elseif ($Install) {
    Assert-SebElevated -Mode 'Install'
    $config = Read-SebConfig
    $schedule = Get-SebScheduleState
    if ($schedule.TaskPresent -or $schedule.ServicePresent) {
      throw ('already scheduled (task={0}, service={1}). Run -Uninstall first; a host must not carry both.' -f $schedule.TaskState, $schedule.ServiceState)
    }
    $scriptPath = Get-SebScriptPath
    if ($As -eq 'Task') {
      Install-SebTask -ScriptPath $scriptPath -ConfigDirectory $script:SebConfigDir -Hours ([int]$config.IntervalHours)
    }
    else {
      Install-SebService -ScriptPath $scriptPath -ConfigDirectory $script:SebConfigDir -Hours ([int]$config.IntervalHours) -Nssm (Resolve-SebNssm -Explicit $NssmPath)
    }
  }
  elseif ($Reschedule) {
    # Change the interval and/or retention already configured, then re-register the
    # schedule so a new interval takes effect. Only the values actually passed are
    # changed; everything else in config is left as it is. Elevated: it rewrites the
    # locked config and re-registers a SYSTEM task.
    Assert-SebElevated -Mode 'Reschedule'
    $config = Read-SebConfig
    if ($PSBoundParameters.ContainsKey('IntervalHours')) { $config.IntervalHours = [int]$IntervalHours }
    if ($PSBoundParameters.ContainsKey('HourlyKeep'))    { $config.HourlyKeep    = [int]$HourlyKeep }
    if ($PSBoundParameters.ContainsKey('DailyKeepDays')) { $config.DailyKeepDays = [int]$DailyKeepDays }
    # Add-Member -Force, not plain assignment: every config.json written before this
    # feature existed has none of these three properties, and PowerShell throws
    # "property ... cannot be found" assigning a property that is not already there -
    # unlike IntervalHours/HourlyKeep/DailyKeepDays above, which Setup has always
    # written. Force makes this the same call whether the property is new or already
    # present, so a second -Reschedule behaves exactly like the first.
    if ($PSBoundParameters.ContainsKey('RecoveryMode')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'RecoveryMode' -Value $RecoveryMode -Force }
    if ($PSBoundParameters.ContainsKey('LogIntervalMinutes')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'LogIntervalMinutes' -Value ([int]$LogIntervalMinutes) -Force }
    if ($PSBoundParameters.ContainsKey('FullEveryHours')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'FullEveryHours' -Value ([int]$FullEveryHours) -Force }
    # Add-Member -Force, same reason as RecoveryMode/LogIntervalMinutes/FullEveryHours above:
    # a pre-D3 (or pre-this-feature) config.json has no CompressBackups property, and plain
    # assignment throws on a ConvertFrom-Json object for a property that is not already there.
    # $CompressBackups is a [switch]; persist its .IsPresent (a real bool), not the switch
    # object itself - ConvertTo-Json would not serialize a SwitchParameter as a plain true/false.
    if ($PSBoundParameters.ContainsKey('CompressBackups')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'CompressBackups' -Value $CompressBackups.IsPresent -Force }
    if ($PSBoundParameters.ContainsKey('EncryptBackups')) {
      if ($EncryptBackups -eq 'On') {
        # Refuse up front rather than let every later pass fail on a missing key.
        [void](Get-SebActiveEncryptionKey -Config $config)
      }
      Add-Member -InputObject $config -MemberType NoteProperty -Name 'EncryptBackups' -Value ($EncryptBackups -eq 'On') -Force
    }
    if ($PSBoundParameters.ContainsKey('RestoreTesting')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'RestoreTesting' -Value ($RestoreTesting -eq 'On') -Force }
    if ($PSBoundParameters.ContainsKey('RestoreTestTime')) { Add-Member -InputObject $config -MemberType NoteProperty -Name 'RestoreTestTime' -Value $RestoreTestTime -Force }
    Write-SebConfig -Config $config
    $schedule = Get-SebScheduleState
    $scriptPath = Get-SebScriptPath
    if ($schedule.ServicePresent) {
      Install-SebService -ScriptPath $scriptPath -ConfigDirectory $script:SebConfigDir -Hours ([int]$config.IntervalHours) -Nssm (Resolve-SebNssm -Explicit $NssmPath)
    }
    else {
      if ($schedule.TaskPresent) {
        try { Unregister-ScheduledTask -TaskName $script:SebTaskName -Confirm:$false -ErrorAction SilentlyContinue } catch { }
      }
      Install-SebTask -ScriptPath $scriptPath -ConfigDirectory $script:SebConfigDir -Hours ([int]$config.IntervalHours)
    }
    # Reconcile the log task after either install path: switching away from Full removes it.
    # Install-SebService/Install-SebTask (above) read the config just written and stand the
    # log task up when RecoveryMode is now Full, but each only ever ADDS that task - this
    # depends only on $config.RecoveryMode, not on which branch just ran, so it runs once
    # here for both. Same existence-guarded Unregister-ScheduledTask idiom Uninstall-SebSchedule
    # uses; a Simple config that never had the task is the ordinary case, not an error.
    if ([string]$config.RecoveryMode -ne 'Full') {
      $logTaskName = Get-SebLogTaskName -Base $script:SebTaskName
      if (Get-ScheduledTask -TaskName $logTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $logTaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-SebLog ('scheduled task "{0}" removed' -f $logTaskName)
      }
    }
    # RecoveryMode/LogIntervalMinutes/FullEveryHours are read back off $config rather than
    # off the -Reschedule parameters themselves: a call that did not pass one of them must
    # echo the value already on disk, not that parameter's own default. Same PSObject.Properties
    # guard (and the same defaults) Invoke-SebPass and Install-SebTask use for these same keys,
    # since a pre-D3 config on disk may still have none of them.
    $echoRecoveryMode = 'Simple'
    if ($config.PSObject.Properties['RecoveryMode']) { $echoRecoveryMode = [string]$config.RecoveryMode }
    $echoLogIntervalMinutes = 15
    if ($config.PSObject.Properties['LogIntervalMinutes']) { $echoLogIntervalMinutes = [int]$config.LogIntervalMinutes }
    $echoFullEveryHours = 24
    if ($config.PSObject.Properties['FullEveryHours']) { $echoFullEveryHours = [int]$config.FullEveryHours }
    $echoCompressBackups = $false
    if ($config.PSObject.Properties['CompressBackups']) { $echoCompressBackups = [bool]$config.CompressBackups }
    Write-Host (ConvertTo-Json @{
        Ok                 = $true
        IntervalHours      = [int]$config.IntervalHours
        HourlyKeep         = [int]$config.HourlyKeep
        DailyKeepDays      = [int]$config.DailyKeepDays
        RecoveryMode       = $echoRecoveryMode
        LogIntervalMinutes = $echoLogIntervalMinutes
        FullEveryHours     = $echoFullEveryHours
        CompressBackups    = $echoCompressBackups
        RestoreTesting     = ($config.PSObject.Properties['RestoreTesting'] -and [bool]$config.RestoreTesting)
        RestoreTestTime    = $(if ($config.PSObject.Properties['RestoreTestTime']) { [string]$config.RestoreTestTime } else { '03:30' })
      } -Compress)
  }
  elseif ($RestoreList) {
    $config = Read-SebRestoreContext
    $root = [string]$config.SharePath
    $reason = ''
    $sets = @()
    try { $sets = @(Get-SebRestoreCatalogue -Root $root -Established (Test-SebRefuseUnencrypted $config) -AllowUnencrypted ([bool]$AllowUnencryptedSource)) }
    catch { $reason = [string]$_.Exception.Message }
    if ($sets.Count -eq 0 -and $reason -eq '') {
      $resolved = Resolve-SebLocalShare -Root $root
      $readable = $false
      try { $readable = Test-Path -LiteralPath $resolved } catch { }
      if (-not $readable) { $reason = ('this account cannot read {0}' -f $root) }
    }
    Write-Host (ConvertTo-Json @{ Root = $root; Sets = @($sets); Reason = $reason } -Depth 4 -Compress)
  }
  elseif (-not [string]::IsNullOrWhiteSpace($RestoreInspect)) {
    $config = Read-SebRestoreContext
    $connection = New-SebSqlConnection -DataSource ([string]$config.DataSource) -WindowsAuth
    $prepared = $null
    try {
      $prepared = Get-SebRestoreSource -Connection $connection -File $RestoreInspect -SharePath ([string]$config.SharePath) -Established (Test-SebRefuseUnencrypted $config) -AllowUnencryptedSource ([bool]$AllowUnencryptedSource)
      $inspect = Get-SebRestoreInspect -Connection $connection -Path $prepared.Source
      # Report the file the operator picked, not the temp copy it was read through.
      $inspect['Path'] = $RestoreInspect
      Write-Host (ConvertTo-Json $inspect -Depth 4 -Compress)
    }
    finally { Remove-SebRestoreSource $prepared; $connection.Close() }
  }
  elseif (-not [string]::IsNullOrWhiteSpace($RestoreVerify)) {
    $config = Read-SebRestoreContext
    $connection = New-SebSqlConnection -DataSource ([string]$config.DataSource) -WindowsAuth
    $prepared = $null
    try {
      $prepared = Get-SebRestoreSource -Connection $connection -File $RestoreVerify -SharePath ([string]$config.SharePath) -Established (Test-SebRefuseUnencrypted $config) -AllowUnencryptedSource ([bool]$AllowUnencryptedSource)
      Write-SebStage -Database '' -Stage 'verifying backup media'
      Invoke-SebSqlNonQuery -Connection $connection -Sql ('RESTORE VERIFYONLY FROM DISK = {0} WITH CHECKSUM' -f (Get-SebSqlLiteral $prepared.Source))
      Write-Host (ConvertTo-Json @{ Ok = $true; Error = '' } -Compress)
    }
    catch { Write-Host (ConvertTo-Json @{ Ok = $false; Error = [string]$_.Exception.Message } -Compress); $exitCode = 1 }
    finally { Remove-SebRestoreSource $prepared; $connection.Close() }
  }
  elseif ($RestoreRun) {
    if ([string]::IsNullOrWhiteSpace($RestoreFrom)) { throw '-RestoreRun needs -RestoreFrom <path to .bak>' }
    if ([string]::IsNullOrWhiteSpace($RestoreAs)) { throw '-RestoreRun needs -RestoreAs <database name>' }
    $config = Read-SebRestoreContext
    $connection = New-SebSqlConnection -DataSource ([string]$config.DataSource) -WindowsAuth
    # $env:TEMP is fine as the expansion root because the SQL service account is granted read
    # on the per-restore subfolder (Read-SebRestoreContext deliberately does not carry
    # StagingPath, and a temp folder is not readable by that account by default).
    $prepared = $null
    try {
      $prepared = Get-SebRestoreSource -Connection $connection -File $RestoreFrom -SharePath ([string]$config.SharePath) -Established (Test-SebRefuseUnencrypted $config) -AllowUnencryptedSource ([bool]$AllowUnencryptedSource)
      $restoreSource = $prepared.Source
      $info = Get-SebRestoreInspect -Connection $connection -Path $restoreSource
      if (-not $info.Readable) {
        throw ('SQL Server cannot read {0}. This is a PERMISSION fault, not a corrupt backup: the file is read by the SQL service account, not by you. Grant that account read on the folder. The symptom is identical to a damaged file, which is why it is checked before anything is committed.' -f $RestoreFrom)
      }
      if (@($info.Files).Count -eq 0) { throw ('no files listed in {0} - it is not a usable backup set' -f $RestoreFrom) }

      $dataDir = $RestoreDataDir
      if ([string]::IsNullOrWhiteSpace($dataDir)) {
        $rows = Invoke-SebSqlTable -Connection $connection -Sql "SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(400)) AS p"
        if (@($rows).Count -eq 0 -or [string]::IsNullOrWhiteSpace([string](Get-SebValue $rows[0].p))) {
          throw 'could not determine the instance default data path; pass -RestoreDataDir <folder> explicitly'
        }
        $dataDir = [string](Get-SebValue $rows[0].p)
      }
      $logDir = $RestoreLogDir
      if ([string]::IsNullOrWhiteSpace($logDir)) { $logDir = $dataDir }

      # Refuse to clobber a file already on disk. RESTORE overwrites without asking,
      # and the file it overwrites may belong to a database nobody mentioned here. The
      # paths come straight from Get-SebRestoreTargets - the same source the MOVE clauses
      # use - so the check tests the exact files the restore will write.
      foreach ($target in @(Get-SebRestoreTargets -Files $info.Files -TargetName $RestoreAs -DataDir $dataDir -LogDir $logDir)) {
        if ((Test-Path -LiteralPath $target) -and -not $RestoreReplace) {
          throw ('{0} already exists. Restoring would overwrite a file that may belong to another database. Choose a different name, or move that file first.' -f $target)
        }
      }

      if ($RestoreCloseConnections) {
        try { Invoke-SebSqlNonQuery -Connection $connection -Sql ('ALTER DATABASE {0} SET SINGLE_USER WITH ROLLBACK IMMEDIATE' -f (Get-SebQuotedName $RestoreAs)) }
        catch { }
      }

      Write-SebJob -Index 1 -Total 1 -Database $RestoreAs
      Write-SebStage -Database $RestoreAs -Stage 'backup'
      $sql = Get-SebRestoreSql -Path $restoreSource -TargetName $RestoreAs -Files $info.Files -DataDir $dataDir -LogDir $logDir -RecoveryState $RestoreRecoveryState -Replace:([bool]$RestoreReplace) -RestrictedUser:([bool]$RestoreRestrictedUser)
      Write-SebLog ('restoring {0} from {1}' -f $RestoreAs, $RestoreFrom)

      # Percent comes from SQL itself, exactly as it does for BACKUP.
      $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] {
        param($eventSender, $eventArgs)
        $pct = Get-SebPercentFromMessage $eventArgs.Message
        if ($pct -ge 0) { Write-SebProgress -Database $script:SebProgressDb -Percent $pct -Stage 'backup' }
      }
      $script:SebProgressDb = $RestoreAs
      $connection.add_InfoMessage($handler)
      try { Invoke-SebSqlNonQuery -Connection $connection -Sql $sql }
      finally { $connection.remove_InfoMessage($handler) }

      Write-SebStage -Database $RestoreAs -Stage 'verify'
      $ok = $true
      $checkMessage = ''
      if ($RestoreRecoveryState.ToUpperInvariant() -eq 'RECOVERY') {
        try { Invoke-SebSqlNonQuery -Connection $connection -Sql ('DBCC CHECKDB({0}) WITH NO_INFOMSGS' -f (Get-SebQuotedName $RestoreAs)) }
        catch { $ok = $false; $checkMessage = [string]$_.Exception.Message }
      }
      else { $checkMessage = 'left in ' + $RestoreRecoveryState.ToUpperInvariant() + ' - CHECKDB cannot run until the database is recovered' }

      Write-SebStage -Database $RestoreAs -Stage 'finished'
      Write-SebLog ('restore finished: {0}' -f $RestoreAs)
      Write-Host (ConvertTo-Json @{ Ok = $ok; Database = $RestoreAs; Check = $checkMessage } -Compress)
      if (-not $ok) { $exitCode = 1 }
    }
    finally {
      $connection.Close()
      Remove-SebRestoreSource $prepared
    }
  }
  elseif ($RestoreToPoint) {
    if ([string]::IsNullOrWhiteSpace($Database)) { throw '-RestoreToPoint needs -Database <name>' }
    if ([string]::IsNullOrWhiteSpace($RestoreAs)) { throw '-RestoreToPoint needs -RestoreAs <database name>' }
    if ($StopAt -eq [datetime]::MinValue) { throw '-RestoreToPoint requires -StopAt <datetime>' }
    $config = Read-SebRestoreContext
    $connection = New-SebSqlConnection -DataSource ([string]$config.DataSource) -WindowsAuth
    try {
      # Read-SebRestoreContext is unelevated and exposes only DataSource/SharePath - it
      # does not carry the instance's folder label (the InstanceName the backup cycle
      # used to build the share path via Get-SebBackupPath). Get-SebInstanceList maps
      # DataSource back to that InstanceName; it is the same registry-backed lookup
      # -Setup and -SelfTest already use to choose an instance, and it needs no
      # elevation, so this stays consistent with every other -Restore* mode.
      $instances = @(Get-SebInstanceList)
      $chosen = $instances | Where-Object { $_.DataSource -eq $config.DataSource } | Select-Object -First 1
      if (-not $chosen) { throw ('could not resolve the SQL instance for {0} - is it registered on this host?' -f $config.DataSource) }

      $dataDir = $RestoreDataDir
      if ([string]::IsNullOrWhiteSpace($dataDir)) {
        $rows = Invoke-SebSqlTable -Connection $connection -Sql "SELECT CAST(SERVERPROPERTY('InstanceDefaultDataPath') AS nvarchar(400)) AS p"
        if (@($rows).Count -eq 0 -or [string]::IsNullOrWhiteSpace([string](Get-SebValue $rows[0].p))) {
          throw 'could not determine the instance default data path; pass -RestoreDataDir <folder> explicitly'
        }
        $dataDir = [string](Get-SebValue $rows[0].p)
      }
      $logDir = $RestoreLogDir
      if ([string]::IsNullOrWhiteSpace($logDir)) { $logDir = $dataDir }

      Write-SebJob -Index 1 -Total 1 -Database $RestoreAs
      Invoke-SebRestoreToPoint -Connection $connection -Root $config.SharePath -HostName $env:COMPUTERNAME -InstanceLabel $chosen.InstanceName `
        -Database $Database -RestoreAs $RestoreAs -StopAt $StopAt -DataDir $dataDir -LogDir $logDir `
        -Replace:([bool]$RestoreReplace) -CloseConnections:([bool]$RestoreCloseConnections) `
        -Established (Test-SebRefuseUnencrypted $config) -AllowUnencryptedSource ([bool]$AllowUnencryptedSource)

      Write-SebLog ('point-in-time restore finished: {0} -> {1} @ {2}' -f $Database, $RestoreAs, $StopAt)
      Write-Host (ConvertTo-Json @{ Ok = $true; Database = $RestoreAs; Check = 'not verified by the engine - run DBCC CHECKDB separately' } -Compress)
    }
    finally { $connection.Close() }
  }
  elseif ($Uninstall) {
    Assert-SebElevated -Mode 'Uninstall'
    Uninstall-SebSchedule -Nssm $NssmPath
    if ($Purge) {
      foreach ($path in @((Get-SebCredPath), (Get-SebKeyPath), (Get-SebEntropyPath), (Get-SebConfigPath), (Get-SebStatePath))) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
      }
      Write-SebLog 'config and key material purged - backups on the share were not touched'
    }
  }
  elseif ($FullInstall) {
    Assert-SebElevated -Mode 'FullInstall'
    Write-Host ''
    Write-Host '== 1/5  local share ==================================================='
    Write-Host '   NOTE: a share on THIS host is not an offsite copy. If this disk dies'
    Write-Host '   the backups die with it. Re-run -Setup against a real file server'
    Write-Host '   when you have one; everything else stays as it is.'
    $unc = New-SebLocalShare -FolderPath $ShareFolder -ShareName $ShareName -SqlAccount $sqlAccount
    Write-Host ('   share ready: ' + $unc)

    Write-Host ''
    Write-Host '== 2/5  setup ========================================================='
    Invoke-SebSetup -PinnedInstance $Instance -Share $unc -Staging $StagingPath `
      -Hours $IntervalHours -Hourly $HourlyKeep -DailyDays $DailyKeepDays `
      -WindowsAuth -SkipHash:$NoHashVerify `
      -RecoveryMode $RecoveryMode -LogIntervalMinutes $LogIntervalMinutes -FullEveryHours $FullEveryHours `
      -CompressBackups:$CompressBackups -RestoreTesting ($RestoreTesting -eq 'On') -RestoreTestTime $RestoreTestTime

    Write-Host ''
    Write-Host '== 3/5  schedule ======================================================'
    $cfg = Read-SebConfig
    $already = Get-SebScheduleState
    if ($already.TaskPresent -or $already.ServicePresent) {
      Write-Host ('   already scheduled (task={0}, service={1}) - leaving it alone' -f $already.TaskState, $already.ServiceState)
    }
    else {
      Install-SebTask -ScriptPath (Get-SebScriptPath) -ConfigDirectory $script:SebConfigDir -Hours ([int]$cfg.IntervalHours)
    }

    Write-Host ''
    Write-Host '== 4/5  first backup, run BY THE SCHEDULER AS SYSTEM =================='
    Write-Host '   Not an in-process run on purpose: that would prove only that this'
    Write-Host '   administrator can do it. SYSTEM is the account that will run it every'
    Write-Host '   six hours, and it reaches the share as the machine account.'
    Start-ScheduledTask -TaskName $script:SebTaskName
    # NOT $run. This script has a [switch]$Run parameter, so $run is already a typed
    # variable in this scope and assigning an object to it fails with a MetadataError
    # that names SwitchParameter and points at the assignment, not at anything that
    # looks like the cause. It made -FullInstall report failure after it had actually
    # succeeded, and it is the same collision that broke the test suite - where it
    # arrives via the dot-source, which brings this param block into the caller's scope.
    $taskRun = Wait-SebScheduledRun -TaskName $script:SebTaskName -TimeoutSec 900
    $verdict = Get-SebRunVerdict -Completed $taskRun.Completed -Result $taskRun.Result
    Write-Host ('   after {0}s: {1}' -f $taskRun.WaitedSec, $verdict)
    if ($taskRun.Completed -and $null -ne $taskRun.Result) { $exitCode = [int]$taskRun.Result }

    Write-Host ''
    Write-Host '== 5/5  status ========================================================'
    Show-SebStatus
  }
  elseif ($SelfTest) {
    $exitCode = Invoke-SebSelfTest -PinnedInstance $Instance -WorkRoot $StagingPath
  }
  elseif ($Status) {
    Assert-SebElevated -Mode 'Status'
    Show-SebStatus
    Show-SebEncryptionStatus
    Show-SebOffsiteStatus
    Show-SebRestoreTestStatus
    Show-SebAlertStatus
  }
  elseif ($ConfigureOffsite) {
    Assert-SebElevated -Mode 'ConfigureOffsite'
    $config = Read-SebConfig
    foreach ($name in @('OffsiteEndpoint', 'OffsiteRegion', 'OffsiteBucket', 'OffsitePrefix', 'OffsiteLockDays', 'OffsiteLockMode')) {
      if ($PSBoundParameters.ContainsKey($name)) { Add-Member -InputObject $config -MemberType NoteProperty -Name $name -Value (Get-Variable -Name $name -ValueOnly) -Force }
    }
    $os = Get-SebOffsiteConfig $config
    if (-not (Test-SebOffsiteEndpoint $os.Endpoint)) { throw 'give -OffsiteEndpoint as an https:// URL (e.g. https://s3.eu-west-1.amazonaws.com, https://s3.wasabisys.com)' }
    if ($os.Bucket -eq '') { throw 'give -OffsiteBucket - a bucket created WITH Object Lock enabled' }
    if ($os.LockDays -lt 1 -or $os.LockDays -gt 3650) { throw '-OffsiteLockDays must be between 1 and 3650' }
    $secrets = @{}
    try { $secrets = Read-SebOffsiteSecrets } catch { }
    if (-not [string]::IsNullOrWhiteSpace($OffsiteSecretsFile)) {
      $given = Read-SebAlertSecretsFile -Path $OffsiteSecretsFile
      foreach ($k in @('AccessKeyId', 'SecretAccessKey')) { if ($given.ContainsKey($k) -and [string]$given[$k] -ne '') { $secrets[$k] = [string]$given[$k] } }
    }
    elseif (-not $secrets.ContainsKey('SecretAccessKey')) {
      $secrets['AccessKeyId'] = Read-Host 'Access key id (a key that can put objects and set retention - no delete)'
      $s = Read-Host -AsSecureString 'Secret access key'
      $secrets['SecretAccessKey'] = ConvertFrom-SebSecureToPlain -Secret $s
    }
    if ([string]$secrets['AccessKeyId'] -eq '' -or [string]$secrets['SecretAccessKey'] -eq '') { throw 'the access key id and secret access key are both needed' }
    # Prove it before switching it on: a small object, locked for a day, read back locked. A
    # bucket without Object Lock, a wrong key or a key without retention rights fails HERE,
    # with the store's own reason, not silently on the first real backup.
    $probeFile = Join-Path $env:TEMP ('seb-offsite-probe-' + [Guid]::NewGuid().ToString('N') + '.txt')
    Set-Content -LiteralPath $probeFile -Value ('SQL Express Backup offsite probe from {0} at {1:o}' -f $env:COMPUTERNAME, (Get-Date).ToUniversalTime()) -Encoding ASCII
    $probeKey = (@($os.Prefix, (Get-SebSafeName $env:COMPUTERNAME), (Get-SebSafeName ([string]$config.InstanceName)), '.seb-probe', ([Guid]::NewGuid().ToString('N') + '.txt')) | Where-Object { $_ -ne '' }) -join '/'
    try { [void](Send-SebOffsiteObject -Offsite $os -Secrets $secrets -Key $probeKey -Path $probeFile -RetainUntilUtc ((Get-Date).ToUniversalTime().AddDays(1))) }
    catch { throw ('the offsite store failed the locked test upload, so nothing was switched on: ' + (Protect-SebAlertText ([string]$_.Exception.Message) -replace '^SEB_OFFSITE_UNLOCKED ', '')) }
    finally { Remove-Item -LiteralPath $probeFile -Force -ErrorAction SilentlyContinue }
    Write-SebOffsiteSecrets -Secrets $secrets
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'OffsiteEnabled' -Value $true -Force
    # Yes/no only, for the app, which cannot read offsite.dat (by design).
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'OffsiteHasCredentials' -Value $true -Force
    Write-SebConfig -Config $config
    $taskOn = $false
    $schedule = Get-SebScheduleState
    if ($schedule.TaskPresent -or $schedule.ServicePresent) { $taskOn = Sync-SebOffsiteTask -ScriptPath (Copy-SebEngineForService -ScriptPath (Get-SebScriptPath)) -ConfigDirectory $script:SebConfigDir }
    Write-SebLog ('offsite copy on: {0} bucket {1}, {2} lock for {3} days' -f $os.Endpoint, $os.Bucket, $os.LockMode, $os.LockDays)
    Write-Host (ConvertTo-Json @{ Ok = $true; Endpoint = $os.Endpoint; Bucket = $os.Bucket; LockMode = $os.LockMode; LockDays = $os.LockDays; ProbeKey = $probeKey; Task = $taskOn } -Compress)
  }
  elseif ($DisableOffsite) {
    Assert-SebElevated -Mode 'DisableOffsite'
    $config = Read-SebConfig
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'OffsiteEnabled' -Value $false -Force
    Write-SebConfig -Config $config
    $name = Get-SebOffsiteTaskName -Base $script:SebTaskName
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue }
    Write-SebLog 'offsite copy off - nothing more is uploaded; what is already offsite stays locked until its date'
    Write-Host (ConvertTo-Json @{ Ok = $true } -Compress)
  }
  elseif ($SyncOffsite) {
    Assert-SebElevated -Mode 'SyncOffsite'
    $config = Read-SebConfig
    if (-not (Get-SebOffsiteConfig $config).Enabled) {
      Write-SebLog 'offsite copy is off - nothing to sync'
      Write-Host (ConvertTo-Json @{ Ok = $true; Result = 'off' } -Compress)
    }
    else {
      # Its own lock: two syncs never overlap, and the backup lock stays free for log backups.
      $mutex = Get-SebMutex -Name 'SqlExpressBackup-Offsite'
      if ($null -eq $mutex) { Write-SebLog 'offsite: another sync is still running'; exit 0 }
      $r = Invoke-SebOffsiteSync -Config $config
      Write-Host (ConvertTo-Json @{ Ok = ($r.Error -eq '' -and $r.Failed -eq 0); Uploaded = $r.Uploaded; Failed = $r.Failed; Backlog = $r.Backlog; Error = $r.Error } -Compress)
      if ($r.Error -ne '' -or $r.Failed -gt 0) { $exitCode = 1 }
    }
  }
  elseif ($FetchOffsite) {
    Assert-SebElevated -Mode 'FetchOffsite'
    if ([string]::IsNullOrWhiteSpace($Destination)) { throw '-FetchOffsite needs -Destination <folder>' }
    $config = Read-SebConfig
    $os = Get-SebOffsiteConfig $config
    $secrets = Read-SebOffsiteSecrets
    $base = (@($os.Prefix, (Get-SebSafeName $env:COMPUTERNAME), (Get-SebSafeName ([string]$config.InstanceName))) | Where-Object { $_ -ne '' }) -join '/'
    $listPrefix = $base + '/'
    if (-not [string]::IsNullOrWhiteSpace($Database)) { $listPrefix += (Get-SebSafeName $Database) + '/' }
    $objects = @(Get-SebOffsiteList -Offsite $os -Secrets $secrets -Prefix $listPrefix | Where-Object { $_.Key -notlike '*/.seb-probe/*' })
    # Laid out exactly like the share: <Destination>\<HOST>\<INSTANCE>\<db>\<kind>\<file>, so
    # every restore mode reads it with -SharePath <Destination>.
    $hostDir = Join-Path (Join-Path $Destination (Get-SebSafeName $env:COMPUTERNAME)) (Get-SebSafeName ([string]$config.InstanceName))
    $n = 0
    foreach ($o in $objects) {
      $rel = $o.Key.Substring($base.Length + 1)
      $local = Join-Path $hostDir ($rel.Replace('/', '\'))
      $dir = Split-Path -Parent $local
      if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
      [void](Invoke-SebS3Request -Offsite $os -Secrets $secrets -Method 'GET' -Key $o.Key -OutFile $local)
      if ((Get-Item -LiteralPath $local).Length -ne $o.Size) { throw ('{0} arrived at the wrong size' -f $o.Key) }
      $n++
    }
    Write-SebLog ('offsite: fetched {0} object(s) into {1}' -f $n, $Destination)
    Write-Host ('Restore from it with -SharePath "{0}" on any restore mode (e.g. -RestoreToPoint, -RestoreList).' -f $Destination)
    Write-Host (ConvertTo-Json @{ Ok = $true; Fetched = $n; Destination = $Destination } -Compress)
  }
  elseif ($SetupEncryption) {
    Assert-SebDotNet   # -RotateKey is a modifier of this mode; either way a key is made, so ask first
    Assert-SebElevated -Mode 'SetupEncryption'
    $config = Read-SebConfig
    $existingId = ''
    if ($config.PSObject.Properties['ActiveKeyId']) { $existingId = [string]$config.ActiveKeyId }
    if ($existingId -ne '' -and -not $RotateKey) {
      throw ('encryption is already set up (key {0}). Pass -RotateKey to make a new key for new backups; the old one is kept for the backups it wrote.' -f $existingId)
    }
    $passphrase = ''
    if (-not [string]::IsNullOrWhiteSpace($EncryptionSecretsFile)) {
      $given = Read-SebAlertSecretsFile -Path $EncryptionSecretsFile
      if ($given.ContainsKey('Passphrase')) { $passphrase = [string]$given['Passphrase'] }
    }
    else {
      Write-Host 'Choose a passphrase (12+ characters). With it - or the recovery key shown next - a rebuilt'
      Write-Host 'server can read these backups. Without either, nobody can. It is not stored anywhere.'
      $p1 = Read-Host -AsSecureString 'Passphrase'
      $p2 = Read-Host -AsSecureString 'Passphrase again'
      $passphrase = ConvertFrom-SebSecureToPlain -Secret $p1
      $again = ConvertFrom-SebSecureToPlain -Secret $p2
      if ($passphrase -cne $again) { throw 'the two passphrases differ - nothing was changed' }
    }
    Test-SebPassphrase $passphrase -HostName $env:COMPUTERNAME -InstanceLabel ([string]$config.InstanceName)
    $dataKey = New-SebRandomBytes 32
    $recovery = New-SebRandomBytes 32
    $recoveryText = Format-SebRecoveryKey $recovery
    if (-not [string]::IsNullOrWhiteSpace($RecoveryKeyOutFile)) { Write-SebRecoveryKeyFile -RecoveryText $recoveryText -OutFile $RecoveryKeyOutFile }   # before anything is persisted: a failure leaves nothing behind
    $escrow = New-SebEscrow -DataKey $dataKey -Passphrase $passphrase -RecoveryKey $recovery -InstanceLabel ([string]$config.InstanceName)
    $keyId = [string]$escrow.KeyId
    $ring = @{}
    try { $ring = Read-SebKeyring } catch { throw ('the existing keyring cannot be read, so a new key would orphan the old ones: {0}' -f $_.Exception.Message) }
    $ring[$keyId] = $dataKey
    Write-SebKeyring -Keyring $ring
    Write-SebEscrowFile -Escrow $escrow -Path (Join-Path $script:SebConfigDir (Get-SebEscrowName $keyId))
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'ActiveKeyId' -Value $keyId -Force
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'EncryptBackups' -Value $true -Force
    Write-SebConfig -Config $config
    $onShare = Sync-SebEscrowToShare -Config $config
    Write-SebLog ('encryption set up: key {0}; new backups are encrypted{1}' -f $keyId, $(if ($existingId -ne '') { ' (rotated from ' + $existingId + ', kept for older backups)' } else { '' }))
    Write-SebRecoveryKeyOutput -RecoveryText $recoveryText -KeyId $keyId -OnShare ([bool]$onShare) -OutFile $RecoveryKeyOutFile
    Write-SebPublicSummary -Config $config -State (Read-SebState)   # refresh the unelevated 'established' marker now (covers -RotateKey)
    [System.Array]::Clear($dataKey, 0, $dataKey.Length); [System.Array]::Clear($recovery, 0, $recovery.Length)
  }
  elseif ($ImportEncryptionKey) {
    Assert-SebDotNet
    Assert-SebElevated -Mode 'ImportEncryptionKey'
    $files = @()
    if (-not [string]::IsNullOrWhiteSpace($EncryptionKeyFile)) { $files = @(Get-Item -LiteralPath $EncryptionKeyFile) }
    else {
      $config = Read-SebConfig
      $dir = Get-SebEscrowShareDir -Config $config
      $files = @(Get-ChildItem -LiteralPath $dir -Filter 'encryption-key-*.json' -File -ErrorAction SilentlyContinue)
      if ($files.Count -eq 0) { throw ('no key escrow (encryption-key-*.json) in {0} - pass -EncryptionKeyFile to point at one' -f $dir) }
    }
    $passphrase = ''; $recoveryText = ''
    if (-not [string]::IsNullOrWhiteSpace($EncryptionSecretsFile)) {
      $given = Read-SebAlertSecretsFile -Path $EncryptionSecretsFile
      if ($given.ContainsKey('RecoveryKey')) { $recoveryText = [string]$given['RecoveryKey'] }
      if ($given.ContainsKey('Passphrase')) { $passphrase = [string]$given['Passphrase'] }
    }
    else {
      $s = Read-Host -AsSecureString 'Passphrase or recovery key'
      $typed = ConvertFrom-SebSecureToPlain -Secret $s
      # A recovery key has a shape a passphrase almost never has; anything else is a passphrase.
      if (($typed -replace '[\s-]', '') -match '^[0-9A-Fa-f]{64}$') { $recoveryText = $typed } else { $passphrase = $typed }
    }
    # A rebuilt server may import its key before -Setup has made the folder the keyring goes in.
    if (-not (Test-Path -LiteralPath $script:SebConfigDir)) {
      [void](New-Item -ItemType Directory -Path $script:SebConfigDir -Force)
      Protect-SebConfigDir $script:SebConfigDir
    }
    $ring = @{}
    try { $ring = Read-SebKeyring } catch { }
    $imported = @(); $failed = @(); $opened = @()
    foreach ($f in $files) {
      try {
        # Parsed inside the try: the share is writable by others, and one junk file must not abort the import.
        $escrow = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json
        $key = Open-SebEscrowEither -Escrow $escrow -Passphrase $passphrase -RecoveryKey $recoveryText
        $ring[[string]$escrow.KeyId] = $key
        $imported += [string]$escrow.KeyId
        $opened += $escrow
        # Keep the escrow locally too, so this server re-publishes it like one it made - and locked down
        # like the one -SetupEncryption writes. It is the copy that is locked, never the one it came from.
        $localEscrow = Join-Path $script:SebConfigDir (Get-SebEscrowName ([string]$escrow.KeyId))
        Copy-Item -LiteralPath $f.FullName -Destination $localEscrow -Force
        Set-SebSecretAcl $localEscrow
      }
      catch { $failed += ('{0}: {1}' -f $f.Name, $_.Exception.Message) }
    }
    if ($imported.Count -eq 0) { throw ('no key could be opened - ' + ($failed -join '; ')) }
    Write-SebKeyring -Keyring $ring
    $cfgNow = $null
    try { $cfgNow = Read-SebConfig } catch { }
    # A rebuilt server: carry on with the newest imported key.
    if ($null -ne $cfgNow -and (Set-SebActiveKeyIfNone -Config $cfgNow -Escrows $opened)) { Write-SebConfig -Config $cfgNow }
    $cfgFinal = $null
    try { $cfgFinal = Read-SebConfig } catch { }
    if ($null -ne $cfgFinal) { Write-SebPublicSummary -Config $cfgFinal -State (Read-SebState) }
    Write-SebLog ('imported encryption key(s): {0}' -f ($imported -join ', '))
    foreach ($x in $failed) { Write-SebLog ('not imported - {0}' -f $x) 'WARN' }
    Write-SebImportedKeyGateWarning -Config $cfgFinal
    Write-Host (ConvertTo-Json @{ Ok = $true; Imported = @($imported); NotImported = @($failed) } -Compress)
  }
  elseif ($TestRestore) {
    Assert-SebElevated -Mode 'TestRestore'
    $config = Read-SebConfig
    $candidates = @(Get-SebRestoreTestCandidates -Config $config)
    $pick = $null
    if (-not [string]::IsNullOrWhiteSpace($Database)) {
      $pick = Get-SebSafeName $Database
      if ($candidates -notcontains $pick) { throw ("no backups of '{0}' on the share for this instance - nothing to test" -f $Database) }
    }
    else {
      $st = Read-SebState
      $history = $null
      if ($st.PSObject.Properties['RestoreTests']) { $history = $st.RestoreTests }
      $pick = Select-SebRestoreTestDatabase -Databases $candidates -History $history
    }
    if ($null -eq $pick) {
      Write-SebLog 'restore test: there are no backups on the share yet - nothing to test'
      Write-Host (ConvertTo-Json @{ Ok = $true; Result = 'nothing to test' } -Compress)
    }
    else {
      $password = $null
      $connection = $null
      try {
        if ($config.UseWindowsAuth) { $connection = New-SebSqlConnection -DataSource $config.DataSource -WindowsAuth }
        else {
          $master = Get-SebMasterKey
          try { $password = Unprotect-SebSecureString -Blob ((Get-Content -LiteralPath (Get-SebCredPath) -Raw).Trim()) -Master $master }
          finally { [System.Array]::Clear($master, 0, $master.Length) }
          $connection = New-SebSqlConnection -DataSource $config.DataSource -User $config.SqlUser -Password $password
        }
        $testResult = Invoke-SebRestoreTest -Connection $connection -Config $config -Database $pick
        Save-SebRestoreTestResult -Config $config -Result $testResult
        Write-Host (ConvertTo-Json @{
            Ok = ($testResult.Result -eq 'ok'); Database = $testResult.Database; Result = $testResult.Result; Message = $testResult.Message
            Steps = $testResult.Steps; RecoveredToUtc = $testResult.RecoveredToUtc; DurationSeconds = $testResult.DurationSeconds
          } -Compress)
        if ($testResult.Result -eq 'skipped' -or $testResult.Result -eq 'busy') { $exitCode = 1 } elseif ($testResult.Result -ne 'ok') { $exitCode = 2 }
      }
      finally {
        if ($null -ne $connection) { $connection.Dispose() }
        if ($null -ne $password) { $password.Dispose() }
      }
    }
  }
  elseif ($ConfigureAlerts) {
    Assert-SebElevated -Mode 'ConfigureAlerts'
    $config = Read-SebConfig
    # Bound parameters only, exactly like -Reschedule: an unbound one means "leave it".
    foreach ($name in @('AlertEmailTo', 'AlertEmailFrom', 'AlertSmtpHost', 'AlertSmtpPort', 'AlertSmtpTls', 'AlertSmtpUser',
        'AlertWebhookKind', 'AlertRemindHours', 'AlertStaleHours', 'AlertPendingMinutes')) {
      if (-not $PSBoundParameters.ContainsKey($name)) { continue }
      $value = Get-Variable -Name $name -ValueOnly
      if ($name -eq 'AlertSmtpTls') { $value = ($value -eq 'On') }
      if ($name -eq 'AlertWebhookKind') { $value = $(if ($value -eq 'None') { '' } else { $value.ToLowerInvariant() }) }
      Add-Member -InputObject $config -MemberType NoteProperty -Name $name -Value $value -Force
    }
    $secrets = @{}
    try { $secrets = Read-SebAlertSecrets } catch { Write-SebLog ('the existing alert secrets could not be read and will be replaced: {0}' -f $_.Exception.Message) 'WARN' }
    $incoming = @{}
    if (-not [string]::IsNullOrWhiteSpace($AlertSecretsFile)) { $incoming = Read-SebAlertSecretsFile -Path $AlertSecretsFile }
    if ($AlertPromptSecrets) {
      foreach ($k in @('SmtpPassword', 'WebhookUrl', 'HeartbeatUrl')) {
        $secure = Read-Host -AsSecureString ('{0} (blank = keep, a single - = remove)' -f $k)
        $plain = ConvertFrom-SebSecureToPlain -Secret $secure
        if ($plain -eq '-') { $incoming[$k] = '' } elseif ($plain -ne '') { $incoming[$k] = $plain }
      }
    }
    if ($incoming.Count -gt 0) { $secrets = Merge-SebAlertSecrets -Existing $secrets -Incoming $incoming; Write-SebAlertSecrets -Secrets $secrets }
    # Whether each secret is stored - yes/no only, never the value - so the app can say
    # "stored" without being able to read alert.dat (which it deliberately cannot).
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'AlertHasSmtpPassword' -Value ($secrets.ContainsKey('SmtpPassword')) -Force
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'AlertHasWebhook' -Value ($secrets.ContainsKey('WebhookUrl')) -Force
    Add-Member -InputObject $config -MemberType NoteProperty -Name 'AlertHasHeartbeat' -Value ($secrets.ContainsKey('HeartbeatUrl')) -Force
    Write-SebConfig -Config $config
    $ac = Get-SebAlertConfig $config
    $watchdogOn = $false
    $schedule = Get-SebScheduleState
    if ($schedule.TaskPresent -or $schedule.ServicePresent) {
      $watchdogOn = Sync-SebWatchdogTask -ScriptPath (Copy-SebEngineForService -ScriptPath (Get-SebScriptPath)) -ConfigDirectory $script:SebConfigDir
    }
    Write-SebLog ('alerting configured: email={0} webhook={1} heartbeat={2} watchdog={3}' -f $ac.EmailConfigured, ($ac.WebhookKind -ne '' -and $secrets.ContainsKey('WebhookUrl')), $secrets.ContainsKey('HeartbeatUrl'), $watchdogOn)
    Write-Host (ConvertTo-Json @{
        Ok = $true; Email = $ac.EmailConfigured; Webhook = ($ac.WebhookKind -ne '' -and $secrets.ContainsKey('WebhookUrl'))
        WebhookKind = $ac.WebhookKind; Heartbeat = $secrets.ContainsKey('HeartbeatUrl'); Watchdog = $watchdogOn
      } -Compress)
  }
  elseif ($ClearAlerts) {
    Assert-SebElevated -Mode 'ClearAlerts'
    $config = Read-SebConfig
    foreach ($p in @($config.PSObject.Properties | Where-Object { $_.Name -like 'Alert*' })) { $config.PSObject.Properties.Remove($p.Name) }
    Write-SebConfig -Config $config
    Write-SebAlertSecrets -Secrets @{}
    $watchdogTaskName = Get-SebWatchdogTaskName -Base $script:SebTaskName
    if (Get-ScheduledTask -TaskName $watchdogTaskName -ErrorAction SilentlyContinue) {
      Unregister-ScheduledTask -TaskName $watchdogTaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Write-SebState ([pscustomobject]@{ Alerts = @{} })
    Write-SebLog 'alerting cleared - settings, sealed secrets and the watchdog task removed'
    Write-Host (ConvertTo-Json @{ Ok = $true } -Compress)
  }
  elseif ($TestAlert) {
    Assert-SebElevated -Mode 'TestAlert'
    $config = Read-SebConfig
    $ac = Get-SebAlertConfig $config
    $secrets = Read-SebAlertSecrets
    $now = (Get-Date).ToUniversalTime()
    $label = Get-SebAlertLabel $config
    $note = [pscustomobject]@{ Event = 'test'; Key = 'test'; Severity = 'warning'; Message = 'A test of alert delivery - no action needed.'; SinceUtc = $now.ToString('o') }
    $results = [ordered]@{}
    $allOk = $true
    $results['EventLog'] = $(if (Write-SebAlertEvent -Note $note -Label $label) { 'ok' } else { 'failed (the event source needs an elevated first run)' })
    $try = {
      param([string]$Name, [bool]$Configured, [scriptblock]$Send)
      if (-not $Configured) { $results[$Name] = 'not configured'; return }
      try { & $Send; $results[$Name] = 'ok' }
      catch { $results[$Name] = 'FAILED: ' + (Protect-SebAlertText $_.Exception.Message); $script:testAlertFailed = $true }
    }
    $script:testAlertFailed = $false
    & $try 'Email' $ac.EmailConfigured {
      $pw = ''; if ($secrets.ContainsKey('SmtpPassword')) { $pw = $secrets['SmtpPassword'] }
      Send-SebAlertEmail -AlertConfig $ac -Password $pw -Subject (Get-SebAlertSubject -Notifications @($note) -Label $label) -Body (Get-SebAlertBody -Notifications @($note) -Label $label -NowUtc $now)
    }
    & $try 'Webhook' ($ac.WebhookKind -ne '' -and $secrets.ContainsKey('WebhookUrl')) {
      Send-SebWebhook -Url $secrets['WebhookUrl'] -Json (Get-SebWebhookPayload -Kind $ac.WebhookKind -Notifications @($note) -Label $label -NowUtc $now)
    }
    & $try 'Heartbeat' ($secrets.ContainsKey('HeartbeatUrl')) { Send-SebHeartbeat -Url $secrets['HeartbeatUrl'] }
    foreach ($k in $results.Keys) { Write-Host ('   {0,-10} {1}' -f $k, $results[$k]) }
    if ($script:testAlertFailed) { $allOk = $false; $exitCode = 1 }
    $json = [ordered]@{ Ok = $allOk }
    foreach ($k in $results.Keys) { $json[$k] = $results[$k] }
    Write-Host (ConvertTo-Json $json -Compress)
  }
  elseif ($Watchdog) {
    Assert-SebElevated -Mode 'Watchdog'
    $config = Read-SebConfig
    # A pass running right now is the opposite of a dead one; do not contend with it.
    $mutex = Get-SebMutex
    if ($null -eq $mutex) {
      Write-SebLog 'watchdog: a backup pass is running - nothing to check this hour'
      exit 0
    }
    $conditions = @(Get-SebWatchdogConditions -AlertConfig (Get-SebAlertConfig $config) -Config $config -State (Read-SebState) `
        -Schedule (Get-SebWatchdogSchedule) -NowUtc ((Get-Date).ToUniversalTime()))
    Invoke-SebAlertEvaluation -Config $config -Owners @('watchdog') -Conditions $conditions
    Write-Host (ConvertTo-Json @{ Ok = $true; Mode = 'Watchdog'; Problems = $conditions.Count } -Compress)
  }
  elseif ($BackupLog) {
    # Mirrors -Run/Invoke-SebPass's own setup/teardown: same elevation gate (this reads
    # the same locked config, and the SQL-auth branch reads the sealed credential too),
    # same shared mutex (the anchor path writes a .bak into the same hourly/ folder
    # -Run uses, so the two passes must not run at once - one stands down instead), same
    # Windows-vs-SQL-auth connection pattern, same dispose-in-finally shape.
    Assert-SebElevated -Mode 'BackupLog'
    $config = Read-SebConfig
    $mutex = Get-SebMutex
    if ($null -eq $mutex) {
      Write-SebLog 'another backup pass is already running - this one is standing down' 'WARN'
      exit 0
    }
    $only = ''
    if ($config.PSObject.Properties['OnlyDatabase']) { $only = [string]$config.OnlyDatabase }
    $noHash = [bool]$config.NoHashVerify
    $compress = $false
    if ($config.PSObject.Properties['CompressBackups']) { $compress = [bool]$config.CompressBackups }
    $encrypt = ($config.PSObject.Properties['EncryptBackups'] -and [bool]$config.EncryptBackups)
    $encryptKey = $null
    if ($encrypt) { Assert-SebDotNet; $encryptKey = Get-SebActiveEncryptionKey -Config $config }

    $password = $null
    $connection = $null
    try {
      if ($config.UseWindowsAuth) {
        $connection = New-SebSqlConnection -DataSource $config.DataSource -WindowsAuth
      }
      else {
        $master = Get-SebMasterKey
        try {
          $blob = Get-Content -LiteralPath (Get-SebCredPath) -Raw
          $password = Unprotect-SebSecureString -Blob $blob.Trim() -Master $master
        }
        finally { [System.Array]::Clear($master, 0, $master.Length) }
        $connection = New-SebSqlConnection -DataSource $config.DataSource -User $config.SqlUser -Password $password
      }
      Write-SebLog ('connected to {0}' -f $config.DataSource)

      $result = Invoke-SebBackupLogPass -Connection $connection -Root $config.SharePath -HostName $env:COMPUTERNAME `
        -InstanceLabel $config.InstanceName -StagingPath $config.StagingPath -OnlyDatabase $only -NoHash:$noHash -Compress $compress `
        -Encrypt $encrypt -EncryptKey $encryptKey
      Write-SebLog ('log pass finished: {0} succeeded, {1} failed, {2} copy(s) pending' -f $result.Succeeded, $result.Failed, $result.Pending)
      $logState = Read-SebState
      $conditions = @(Get-SebLogPassConditions -Failed $result.Failed -FailedDatabases $result.FailedDatabases) +
        @(Get-SebHeldPlaintextCondition -Count $result.HeldPlaintext) +
        @(Get-SebPendingCondition -Count $result.Pending -SinceUtc $logState.PendingSinceUtc -NowUtc ((Get-Date).ToUniversalTime()) -PendingMinutes (Get-SebAlertConfig $config).PendingMinutes)
      Invoke-SebAlertEvaluation -Config $config -Owners @('log', 'pending', 'encryption') -Conditions $conditions

      # Mirror -Run/Invoke-SebPass's ok/partial/failed -> exit-code mapping (Get-SebLogPassExitCode):
      # nothing succeeded although something was attempted is a total failure (2); a database that
      # failed OR a copy still pending alongside a success is partial (1); zero of both - including
      # "nothing was FULL recovery this cycle" - is ok (0). A pending copy is NOT success: the log
      # was taken but has not reached the share, so a week-long outage must not keep reporting 0.
      $ok = ($result.Failed -eq 0 -and $result.Pending -eq 0)
      Write-Host (ConvertTo-Json @{ Ok = $ok; Mode = 'BackupLog'; Succeeded = $result.Succeeded; Failed = $result.Failed; Pending = $result.Pending } -Compress)
      $exitCode = Get-SebLogPassExitCode -Succeeded $result.Succeeded -Failed $result.Failed -Pending $result.Pending
    }
    finally {
      if ($null -ne $connection) { $connection.Dispose() }
      if ($null -ne $password) { $password.Dispose() }
    }
  }
  else {
    Assert-SebElevated -Mode 'Run'
    $config = Read-SebConfig
    if ($Loop) {
      # The lock is taken per pass, never held across the sleep: holding it for the life of
      # the service made every -BackupLog run stand down, so a service install in Full mode
      # took no log backups at all. The config is re-read every cycle so a -Reschedule or a
      # reconfigure (interval, compression, recovery mode, share) lands without a restart.
      Write-SebLog ('service loop starting - one pass every {0} hour(s)' -f $config.IntervalHours)
      while ($true) {
        try { $config = Read-SebConfig }
        catch { Write-SebLog ('could not re-read the config, keeping the last one: {0}' -f $_.Exception.Message) 'WARN' }
        $mutex = Get-SebMutex -WaitSeconds 300
        if ($null -eq $mutex) {
          Write-SebLog 'another backup pass is still running - skipping this cycle' 'WARN'
        }
        else {
          try { [void](Invoke-SebPass -Config $config) }
          catch {
            Write-SebLog ('pass threw: {0}' -f $_.Exception.Message) 'ERROR'
            Invoke-SebAlertEvaluation -Config $config -Owners @('data') -Conditions @(Get-SebDataPassConditions -Succeeded 0 -Failed 0 -FailureMessage ([string]$_.Exception.Message))
          }
          finally {
            try { $mutex.ReleaseMutex() } catch { }
            $mutex.Dispose()
            $mutex = $null
          }
        }
        Start-Sleep -Seconds ([int]$config.IntervalHours * 3600)
      }
    }
    else {
      $mutex = Get-SebMutex -WaitSeconds 300
      if ($null -eq $mutex) {
        Write-SebLog 'another backup pass is already running - this one is standing down' 'WARN'
        exit 0
      }
      $exitCode = Invoke-SebPass -Config $config
    }
  }
}
catch {
  # Name the mode and any path the error carried. A bare message leaves the operator
  # guessing which of staging, the share, the config folder or the key file was
  # refused - they are four different problems with four different fixes.
  $failedMode = 'Run'
  foreach ($m in @('Setup', 'FullInstall', 'Install', 'Uninstall', 'Status', 'SelfTest', 'BackupLog', 'Reschedule',
      'RestoreList', 'RestoreInspect', 'RestoreVerify', 'RestoreRun', 'RestoreToPoint',
      'ConfigureAlerts', 'ClearAlerts', 'TestAlert', 'Watchdog', 'TestRestore', 'SetupEncryption', 'ImportEncryptionKey',
      'ConfigureOffsite', 'DisableOffsite', 'SyncOffsite', 'FetchOffsite')) {
    $v = Get-Variable -Name $m -ValueOnly -ErrorAction SilentlyContinue
    if ($v) { $failedMode = $m; break }
  }
  $detail = "$($_.Exception.Message)"
  $target = "$($_.CategoryInfo.TargetName)"
  if (-not [string]::IsNullOrWhiteSpace($target) -and ($detail -notlike ("*" + $target + "*"))) {
    $detail += "  [while touching: $target]"
  }
  Write-SebLog ("-$failedMode failed: $detail") 'ERROR'
  $exitCode = 2
  # A pass that died outright - SQL unreachable, staging full, no databases - is the
  # failure an operator most needs to hear about, and it never reaches the pass's own
  # end-of-run alerting. Only the pass modes alert; a failed -Setup has a human watching.
  if ($failedMode -eq 'Run' -or $failedMode -eq 'BackupLog') {
    $alertConfig = $null
    try { $alertConfig = Read-SebConfig } catch { }
    if ($null -ne $alertConfig) {
      if ($failedMode -eq 'Run') {
        Invoke-SebAlertEvaluation -Config $alertConfig -Owners @('data') -Conditions @(Get-SebDataPassConditions -Succeeded 0 -Failed 0 -FailureMessage $detail)
      }
      else {
        Invoke-SebAlertEvaluation -Config $alertConfig -Owners @('log') -Conditions @(Get-SebLogPassConditions -Failed 0 -FailureMessage $detail)
      }
    }
  }
}
finally {
  if ($null -ne $mutex) {
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
  }
}

exit $exitCode
