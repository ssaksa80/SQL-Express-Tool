# Run: powershell -NoProfile -ExecutionPolicy Bypass -File "test\sqlexpress-backup.test.ps1"
#
# Guards Invoke-SqlExpressBackup.ps1 - the scheduled SQL Express backup.
#
# Every assertion below drives a real function with real data. Asserting that a
# keyword still appears in the source proves nothing here: the keyword survives
# every refactor that breaks the behaviour, so the test passes while the backups
# rot. The two exceptions are the structural guards at the top, which are ABOUT
# the file rather than about its behaviour.
#
# The properties that matter most:
#   1. It stays a single copyable file (no dot-source, not staged into the bundle).
#   2. Retention keeps what it promises and deletes only the rest. A planner that
#      is off by one silently destroys the oldest good backup on every run.
#   3. NULL from SQL is DBNull, not $null, and DBNull is TRUTHY in PowerShell. A
#      snapshot check written the obvious way excludes every database on the box.
#   4. A tampered credential is refused, not decrypted into something else.
$ErrorActionPreference = 'Stop'
function Assert($cond, $msg) { if (-not $cond) { throw "FAIL: $msg" } else { Write-Host "  PASS $msg" } }

$root = Split-Path -Parent $PSScriptRoot
$script = Join-Path $root 'Invoke-SqlExpressBackup.ps1'
Assert (Test-Path $script) 'Invoke-SqlExpressBackup.ps1 exists'

# ---- structural: it has to run where the servers are ----------------------------
$raw = Get-Content -Raw $script
Assert (-not ($raw -match '[^\x00-\x7F]')) 'script is pure ASCII (it runs on a server console under PS 5.1)'

$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$errs)
Assert (@($errs).Count -eq 0) "script parses cleanly (parser reported $(@($errs).Count) error(s))"
Assert ($raw -match '#requires -version 5\.1') 'script declares the PS 5.1 floor it targets'
Assert (-not ($raw -match '=\s*\(\s*try\s*\{')) 'script avoids assigning a try block (invalid on PS 5.1)'

$code = (($raw -split "`n") | Where-Object { -not ($_.TrimStart().StartsWith('#')) }) -join "`n"
Assert (-not ($code -match '(?m)^\s*\.\s+')) 'script dot-sources nothing - one copyable file, not a bundle tool'

# NOTE: this suite was extracted from the application repo where the tool was first
# written. There it also asserted that the packaging script did NOT bundle these two
# files, because being copyable to a bare server by hand was the whole design. That
# assertion has no subject here - this repo IS the tool - so it is gone rather than
# left passing vacuously against a file that does not exist.

# The password must never reach a command line. sqlcmd -P is the classic way this
# leaks into Win32_Process for every local user; this script uses SqlCredential.
Assert (-not ($code -match 'sqlcmd')) 'script never shells out to sqlcmd (a -P argument is world-readable in the process list)'
Assert ($code -match 'SqlCredential') 'script authenticates with SqlCredential, keeping the password a SecureString'

$suiteConfigDir = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-suite-' + [Guid]::NewGuid().ToString('N'))
. $script -DotSourceOnly -ConfigDir $suiteConfigDir

# ---- the suite never logs into the real install ---------------------------------
# Dot-sourcing defaults the config folder to the installed one, and most functions below log. Checked
# before anything can write a line.
$suiteTemp = [System.IO.Path]::GetTempPath()
Assert ((Get-SebLogDir).StartsWith($suiteTemp, [System.StringComparison]::OrdinalIgnoreCase)) "the suite logs under a temp folder, not the installed one ($(Get-SebLogDir))"

# ---- 1. DBNull is truthy: the snapshot filter has to survive it ------------------
$rows = @(
  [pscustomobject]@{ name = 'master'; state = 0; source_database_id = [System.DBNull]::Value; is_in_standby = $false }
  [pscustomobject]@{ name = 'msdb'; state = 0; source_database_id = [System.DBNull]::Value; is_in_standby = $false }
  [pscustomobject]@{ name = 'tempdb'; state = 0; source_database_id = [System.DBNull]::Value; is_in_standby = $false }
  [pscustomobject]@{ name = 'model'; state = 0; source_database_id = [System.DBNull]::Value; is_in_standby = $false }
  [pscustomobject]@{ name = 'APPDB'; state = 0; source_database_id = $null; is_in_standby = $false }
  [pscustomobject]@{ name = 'Offline_App'; state = 6; source_database_id = $null; is_in_standby = $false }
  [pscustomobject]@{ name = 'APPDB_snap'; state = 0; source_database_id = 5; is_in_standby = $false }
  [pscustomobject]@{ name = 'LogShipTarget'; state = 0; source_database_id = $null; is_in_standby = $true }
)
$picked = Select-SebDatabase -Rows $rows
Assert ($picked -contains 'master') 'master is backed up (a rebuilt instance needs its logins back)'
Assert ($picked -contains 'msdb') 'msdb is backed up'
Assert ($picked -contains 'APPDB') 'a plain online user database is backed up'
Assert ($picked -notcontains 'tempdb') 'tempdb is skipped (it cannot be backed up at all)'
Assert ($picked -notcontains 'model') 'model is skipped'
Assert ($picked -notcontains 'Offline_App') 'a database that is not ONLINE is skipped'
Assert ($picked -notcontains 'APPDB_snap') 'a snapshot is skipped'
Assert ($picked -notcontains 'LogShipTarget') 'a standby database is skipped'
Assert ($picked.Count -eq 3) "exactly the 3 eligible databases are chosen (got $($picked.Count))"

# The specific trap: DBNull is not $null and is truthy, so "-not $row.source_database_id"
# reads correctly and excludes EVERYTHING. Prove the DBNull rows survived.
Assert ($picked -contains 'master' -and $picked -contains 'msdb') 'DBNull in source_database_id does not read as "is a snapshot"'

# ---- 2. retention keeps exactly what it promises ---------------------------------
function New-Fact([string]$n, [datetime]$t) { return [pscustomobject]@{ Name = $n; Timestamp = $t } }
$now = [datetime]'2026-08-30 18:00:00'

$plan = Get-SebRetentionPlan -HourlyFiles @(New-Fact 'a' $now) -DailyFiles @() -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.HourlyDelete.Count -eq 0) 'one hourly file and a keep of 3 deletes nothing'

$three = @(
  (New-Fact 'h1' $now.AddHours(-12)),
  (New-Fact 'h2' $now.AddHours(-6)),
  (New-Fact 'h3' $now)
)
$plan = Get-SebRetentionPlan -HourlyFiles $three -DailyFiles @() -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.HourlyDelete.Count -eq 0) 'exactly 3 hourly files and a keep of 3 deletes nothing (the off-by-one that eats a good backup)'

$five = $three + @((New-Fact 'h0' $now.AddHours(-24)), (New-Fact 'hm1' $now.AddHours(-18)))
$plan = Get-SebRetentionPlan -HourlyFiles $five -DailyFiles @() -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.HourlyDelete.Count -eq 2) '5 hourly files and a keep of 3 deletes 2'
Assert ($plan.HourlyDelete -contains 'h0' -and $plan.HourlyDelete -contains 'hm1') 'the 2 OLDEST hourly files are the ones deleted'
Assert ($plan.HourlyDelete -notcontains 'h3') 'the newest hourly file is never deleted'

# Daily promotion is state-based: it asks whether TODAY is covered, not whether the
# clock says midnight. A run at 18:00 on a day whose 00:00 run never happened must
# still produce that day's archive.
$plan = Get-SebRetentionPlan -HourlyFiles @() -DailyFiles @() -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.PromoteToDaily) 'an empty daily folder gets today promoted'

$plan = Get-SebRetentionPlan -HourlyFiles @() -DailyFiles @((New-Fact 'd-today' $now.AddHours(-12))) -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert (-not $plan.PromoteToDaily) 'a daily archive already dated today is not promoted again'

$plan = Get-SebRetentionPlan -HourlyFiles @() -DailyFiles @((New-Fact 'd-yesterday' $now.AddDays(-1))) -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.PromoteToDaily) "yesterday's archive does not satisfy today - a missed midnight run still gets a daily"

# A promotion consumes one slot, so the survivors compete for one fewer. Without
# that the folder sits at DailyKeepDays + 1 for the rest of the day.
$sevenDailies = @(0..6 | ForEach-Object { New-Fact ("d$_") $now.AddDays(-1 - $_) })
$plan = Get-SebRetentionPlan -HourlyFiles @() -DailyFiles $sevenDailies -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert ($plan.PromoteToDaily) '7 older dailies and none for today still promotes today'
Assert ($plan.DailyDelete.Count -eq 1) 'promoting into a full daily folder deletes exactly 1 to make room'
Assert ($plan.DailyDelete -contains 'd6') 'the oldest daily is the one that goes'

$withToday = @((New-Fact 'd-today' $now)) + @(0..5 | ForEach-Object { New-Fact ("d$_") $now.AddDays(-1 - $_) })
$plan = Get-SebRetentionPlan -HourlyFiles @() -DailyFiles $withToday -Now $now -HourlyKeep 3 -DailyKeepDays 7
Assert (-not $plan.PromoteToDaily) '7 dailies including today promotes nothing'
Assert ($plan.DailyDelete.Count -eq 0) 'and with no promotion, a full-but-not-over daily folder loses nothing'

$plan = Get-SebRetentionPlan -HourlyFiles $five -DailyFiles @() -Now $now -HourlyKeep 0 -DailyKeepDays 0
Assert ($plan.HourlyDelete.Count -eq 4) 'a keep of 0 is clamped to 1 rather than deleting every backup'

# ---- 3. the stamp comes from the name, not the mtime -----------------------------
$fallback = [datetime]'2000-01-01'
$parsed = Get-SebStampFromName -Name 'APPDB_20260830-181500.bak' -Fallback $fallback
Assert ($parsed -eq ([datetime]'2026-08-30 18:15:00')) 'the timestamp is read out of the file name'
$parsed = Get-SebStampFromName -Name 'handcopied.bak' -Fallback $fallback
Assert ($parsed -eq $fallback) 'a name with no stamp falls back to the mtime it was given'
# Why it matters: copying to a share can rewrite LastWriteTime, and retention that
# sorted on mtime would then treat the oldest backup as the newest.
$stamped = Get-SebFileName -Database 'APPDB' -Stamp ([datetime]'2026-08-30 18:15:00')
Assert ((Get-SebStampFromName -Name $stamped -Fallback $fallback) -eq ([datetime]'2026-08-30 18:15:00')) 'the name this script writes round-trips through the parser it reads with'

# ---- 4. paths ---------------------------------------------------------------------
$path = Get-SebBackupPath -Root '\\fs\sqlbackups' -HostName 'APPSRV1' -InstanceLabel 'SQLEXPRESS' -Database 'APPDB' -Kind 'hourly'
Assert ($path -eq '\\fs\sqlbackups\APPSRV1\SQLEXPRESS\APPDB\hourly') "share path composes host/instance/database/kind (got '$path')"
$path = Get-SebBackupPath -Root 'C:\b' -HostName 'H' -InstanceLabel 'MSSQLSERVER' -Database 'we:ird/name' -Kind 'daily'
Assert ($path -eq 'C:\b\H\MSSQLSERVER\we_ird_name\daily') "a database name holding path characters is sanitised (got '$path')"
Assert ((Get-SebQuotedName 'we]ird') -eq '[we]]ird]') 'a bracket in a database name is escaped for T-SQL, not left to break the statement'
Assert ((Get-SebSqlLiteral "o'brien") -eq "N'o''brien'") 'a quote in a path is escaped for T-SQL'

# ---- 5. instance discovery, with no SQL Server needed ----------------------------
$fakeRegistry = {
  param([string]$Path)
  if ($Path -eq 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL') {
    return [pscustomobject]@{ MSSQLSERVER = 'MSSQL15.MSSQLSERVER'; SQLEXPRESS = 'MSSQL15.SQLEXPRESS'; PSPath = 'noise' }
  }
  if ($Path -like '*MSSQL15.SQLEXPRESS\Setup') { return [pscustomobject]@{ Edition = 'Express Edition'; Version = '15.0.2000.5' } }
  if ($Path -like '*MSSQL15.MSSQLSERVER\Setup') { return [pscustomobject]@{ Edition = 'Standard Edition'; Version = '15.0.2000.5' } }
  return $null
}
$fakeService = { param([string]$Name) return [pscustomobject]@{ Status = 'Running' } }
$found = Get-SebInstanceList -RegistryReader $fakeRegistry -ServiceReader $fakeService -HostName 'APPSRV1'
Assert ($found.Count -eq 2) "both instances are discovered (got $($found.Count))"
$express = $found | Where-Object { $_.InstanceName -eq 'SQLEXPRESS' }
Assert ($express.DataSource -eq 'APPSRV1\SQLEXPRESS') 'a named instance gets a host\instance data source'
Assert ($express.ServiceName -eq 'MSSQL$SQLEXPRESS') 'a named instance maps to its MSSQL$ service'
Assert ($express.IsExpress) 'Express is recognised from the edition string'
$default = $found | Where-Object { $_.InstanceName -eq 'MSSQLSERVER' }
Assert ($default.DataSource -eq 'APPSRV1') 'the default instance is the bare host name, with no backslash'
Assert ($default.ServiceName -eq 'MSSQLSERVER') 'the default instance maps to the MSSQLSERVER service'
Assert (-not $default.IsExpress) 'a Standard instance is not reported as Express'

$empty = Get-SebInstanceList -RegistryReader { param($p) return $null } -ServiceReader $fakeService
Assert ($empty.Count -eq 0) 'a host with no SQL Server yields no instances instead of throwing'

# ---- 6. sealing: round-trip, and refusal ------------------------------------------
$key = New-Object byte[] 32
for ($i = 0; $i -lt 32; $i++) { $key[$i] = [byte]($i * 7 % 251) }
$other = New-Object byte[] 32
for ($i = 0; $i -lt 32; $i++) { $other[$i] = [byte]($i * 11 % 251) }

$secretText = 'P@ssw0rd with spaces and $ymbols'
$sealed = Protect-SebString -Plain $secretText -Master $key
Assert ($sealed -notmatch 'P@ssw0rd') 'the sealed blob does not contain the plaintext'
Assert ((Unprotect-SebString -Blob $sealed -Master $key) -eq $secretText) 'sealing then opening returns the exact original'

$again = Protect-SebString -Plain $secretText -Master $key
Assert ($again -ne $sealed) 'sealing the same value twice gives different blobs (the IV is fresh each time)'

$threw = $false
try { [void](Unprotect-SebString -Blob $sealed -Master $other) } catch { $threw = $true }
Assert $threw 'the wrong key is refused'

$bytes = [Convert]::FromBase64String($sealed)
$bytes[20] = [byte](($bytes[20] + 1) % 256)
$threw = $false
try { [void](Unprotect-SebString -Blob ([Convert]::ToBase64String($bytes)) -Master $key) } catch { $threw = $true }
Assert $threw 'a flipped ciphertext byte is REFUSED by the MAC, not decrypted into garbage'

$bytes = [Convert]::FromBase64String($sealed)
$bytes[$bytes.Length - 1] = [byte](($bytes[$bytes.Length - 1] + 1) % 256)
$threw = $false
try { [void](Unprotect-SebString -Blob ([Convert]::ToBase64String($bytes)) -Master $key) } catch { $threw = $true }
Assert $threw 'a flipped MAC byte is refused'

$threw = $false
try { [void](Unprotect-SebString -Blob ([Convert]::ToBase64String($bytes[0..40])) -Master $key) } catch { $threw = $true }
Assert $threw 'a truncated blob is refused rather than half-decrypted'

Assert (Test-SebFixedTimeEqual ([byte[]](1, 2, 3)) ([byte[]](1, 2, 3))) 'the constant-time compare accepts equal arrays'
Assert (-not (Test-SebFixedTimeEqual ([byte[]](1, 2, 3)) ([byte[]](1, 2, 4)))) 'and rejects unequal ones'
Assert (-not (Test-SebFixedTimeEqual ([byte[]](1, 2, 3)) ([byte[]](1, 2)))) 'and rejects a length mismatch'

# The live path never turns the password into a managed string, so prove the
# SecureString round-trip works on its own terms.
$secure = New-Object System.Security.SecureString
foreach ($ch in 'hunter2!'.ToCharArray()) { $secure.AppendChar($ch) }
$secure.MakeReadOnly()
$sealedSecure = Protect-SebSecureString -Secret $secure -Master $key
$reopened = Unprotect-SebSecureString -Blob $sealedSecure -Master $key
$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($reopened)
try { $roundTripped = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
Assert ($roundTripped -eq 'hunter2!') 'a SecureString seals and reopens without ever becoming a managed string in the script'

# ConvertFrom-SebSecureToPlain: the encryption CLI's SecureString -> text step (frees its BSTR).
$plainSecure = New-Object System.Security.SecureString
foreach ($ch in 'Hunter2-passphrase!'.ToCharArray()) { $plainSecure.AppendChar($ch) }
$plainSecure.MakeReadOnly()
Assert ((ConvertFrom-SebSecureToPlain $plainSecure) -eq 'Hunter2-passphrase!') 'the SecureString helper round-trips the exact text'
Assert ((ConvertFrom-SebSecureToPlain (New-Object System.Security.SecureString)) -eq '') 'the SecureString helper returns an empty string for an empty secret'
Assert ($reopened.IsReadOnly()) 'the reopened SecureString is read-only, as SqlCredential requires'

# ---- 7. redaction is an allow-list ------------------------------------------------
$config = [pscustomobject]@{
  DataSource   = 'APPSRV1\SQLEXPRESS'
  SqlUser      = 'appdb_backup'
  SharePath    = '\\fs\sqlbackups'
  SealedSecret = 'SUPERSECRETVALUE'
  FutureField  = 'ALSOSECRET'
}
$facts = Format-SebConfigFacts -Config $config
$text = $facts -join "`n"
Assert ($text -match 'APPSRV1\\SQLEXPRESS') 'an allow-listed field is shown'
Assert ($text -match 'appdb_backup') 'the login NAME is shown - it is not the secret'
Assert (-not ($text -match 'SUPERSECRETVALUE')) 'a value outside the allow-list is not printed'
Assert (-not ($text -match 'ALSOSECRET')) 'a field nobody thought about yet is hidden by default, not shown by default'
Assert ($text -match 'SealedSecret') 'hidden fields are still reported BY NAME, so status output stays honest'

# ---- 8. elevation is checked up front, not discovered halfway through -------------
# Set-SebSecretAcl locks key.bin to SYSTEM + Administrators with inheritance off,
# and a filtered token does not carry that group. Without an up-front check, -Setup
# writes the key, locks it, and then dies on "Access to the path is denied" reading
# back the file it just wrote - with the credential already half-committed.
$threw = $false
$message = ''
try { Assert-SebElevated -Mode 'Setup' -ElevationCheck { $false } }
catch { $threw = $true; $message = $_.Exception.Message }
Assert $threw 'a non-elevated run is refused before it touches anything'
Assert ($message -match 'Setup') 'the refusal names the mode that was attempted'
Assert ($message -match '(?i)administrator') 'the refusal tells the operator what to do about it'

$threw = $false
try { Assert-SebElevated -Mode 'Setup' -ElevationCheck { $true } } catch { $threw = $true }
Assert (-not $threw) 'an elevated run passes the check silently'
Assert ((Test-SebElevated) -is [bool]) 'the real elevation probe returns a boolean'

# Structural, and deliberately so: the guard is worthless if a mode forgets to call
# it, and that is a property of the dispatch rather than of any one function.
$dispatch = $code.Substring($code.IndexOf('if ($DotSourceOnly) { return }'))
foreach ($mode in @('Setup', 'Install', 'Uninstall', 'Status', 'Run', 'FullInstall')) {
  Assert ($dispatch -match ("Assert-SebElevated -Mode '" + $mode + "'")) "the $mode mode calls the elevation guard"
}
# -SelfTest deliberately does NOT: it creates and owns every folder it touches and
# connects with the caller's own Windows credentials, so demanding an administrator
# would put a UAC prompt in front of the one action that proves the tool works.
$selfTestBranch = [regex]::Match($dispatch, '(?s)elseif \(\$SelfTest\) \{.*?\n  \}')
Assert ($selfTestBranch.Success) 'the -SelfTest dispatch branch is present'
Assert (-not ($selfTestBranch.Value -match 'Assert-SebElevated')) '-SelfTest does NOT demand elevation'

# ---- 8b. the folder-reading path, in the exact shape the pass calls it -------------
# Three live defects hid behind hand-built test data. This one: Get-SebFolderFacts
# used the "return , @(...)" idiom, every caller wraps it in @(...), and
# @( ,@(x) ) is an array whose single element IS the array. Count was therefore 1
# no matter how many backups existed, nothing ever exceeded HourlyKeep, and
# retention silently never ran - while the planner's own tests stayed green
# because they were handed arrays directly.
$factDir = Join-Path $env:TEMP ('seb-facts-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $factDir)
try {
  Assert ((@(Get-SebFolderFacts -Directory $factDir)).Count -eq 0) 'an empty folder yields no facts'
  Assert ((@(Get-SebFolderFacts -Directory (Join-Path $factDir 'nope'))).Count -eq 0) 'a missing folder yields no facts'

  $one = Get-SebFileName -Database 'D' -Stamp ([datetime]'2026-08-29 12:00:00')
  Set-Content -LiteralPath (Join-Path $factDir $one) -Value 'x'
  Assert ((@(Get-SebFolderFacts -Directory $factDir)).Count -eq 1) 'a single file yields ONE fact, not an array wrapping one'

  foreach ($h in @(0, 6, 12, 18)) {
    $n = Get-SebFileName -Database 'D' -Stamp ([datetime]'2026-08-30 18:00:00').AddHours(-$h)
    Set-Content -LiteralPath (Join-Path $factDir $n) -Value 'x'
  }
  $facts = @(Get-SebFolderFacts -Directory $factDir)
  Assert ($facts.Count -eq 5) "five files yield five facts, not one wrapper (got $($facts.Count))"
  Assert ($facts[0].Timestamp -is [datetime]) 'each fact carries a real DateTime, not a nested array'

  # And now the whole retention decision through that real path, which is what the
  # pass actually does - not through arrays assembled by hand.
  $plan = Get-SebRetentionPlan -HourlyFiles $facts -DailyFiles @() -Now ([datetime]'2026-08-30 18:00:00') -HourlyKeep 3 -DailyKeepDays 7
  Assert (@($plan.HourlyDelete).Count -eq 2) "retention through the real folder path deletes 2 of 5 (got $(@($plan.HourlyDelete).Count))"
  Assert (@($plan.HourlyDelete) -contains (Get-SebFileName -Database 'D' -Stamp ([datetime]'2026-08-29 12:00:00'))) 'and the oldest is among those that go'
  Assert (@($plan.HourlyDelete) -notcontains (Get-SebFileName -Database 'D' -Stamp ([datetime]'2026-08-30 18:00:00'))) 'and the newest is never among them'
}
finally { Remove-Item -LiteralPath $factDir -Recurse -Force -ErrorAction SilentlyContinue }

# Format-SebConfigFacts has the same shape, and piping it emitted ONE object - so
# -Status printed the whole config joined onto a single line.
$piped = @([pscustomobject]@{ A = 1; B = 2; C = 3 } | ForEach-Object { Format-SebConfigFacts -Config $_ } | ForEach-Object { $_ })
Assert ($piped.Count -eq 3) "config facts survive a pipeline as separate lines (got $($piped.Count))"

# ---- 8c. compression support is decided by ERROR NUMBER, not English text ---------
# The live failure: SQL Server 2025 says "is not supported on Express Edition
# (64-bit)" where the code matched "not supported in this edition". Every backup on
# Express rethrew instead of falling back, on the one edition this script exists
# for. Error 1844 is stable across versions and is not localized; the message is
# both. These are the REAL strings from a live server.
Assert (Test-SebCompressionUnsupported -Numbers @(1844, 3013) -Message 'BACKUP DATABASE WITH COMPRESSION is not supported on Express Edition (64-bit).') 'SQL Server 2025 Express wording is recognised by error number'
Assert (Test-SebCompressionUnsupported -Numbers @(1844) -Message 'BACKUP DATABASE WITH COMPRESSION wird auf dieser Edition nicht unterstuetzt.') 'a localized message is still recognised, because the number carries it'
Assert (Test-SebCompressionUnsupported -Numbers @() -Message 'BACKUP DATABASE WITH COMPRESSION is not supported in this edition of SQL Server.') 'the older wording still matches via the text fallback when no number survives'
Assert (-not (Test-SebCompressionUnsupported -Numbers @(3201, 3013) -Message "Cannot open backup device 'x'. Operating system error 5(Access is denied.).")) 'a permissions failure is NOT mistaken for missing compression'
Assert (-not (Test-SebCompressionUnsupported -Numbers @(3202) -Message 'Write on "x" failed: 112(There is not enough space on the disk.)')) 'a full disk is not mistaken for missing compression'
Assert (-not (Test-SebCompressionUnsupported)) 'no error information at all does not claim compression is unsupported'

# ---- 8d. the SQL service account is what actually writes the .bak -----------------
# The other live defect: setup created the staging folder but granted the SQL
# service account nothing, so every BACKUP died with "Operating system error
# 5(Access is denied.)" - on every install, because the .bak is written by the
# engine's account and not by whoever ran the script.
Assert ((Get-SebAclIdentity 'LocalSystem') -eq 'NT AUTHORITY\SYSTEM') 'Win32_Service LocalSystem maps to an identity an ACL will accept'
Assert ((Get-SebAclIdentity 'NetworkService') -eq 'NT AUTHORITY\NETWORK SERVICE') 'NetworkService maps too'
Assert ((Get-SebAclIdentity 'NT Service\MSSQL$SQLEXPRESS') -eq 'NT Service\MSSQL$SQLEXPRESS') 'a virtual account is already in the right form and passes through'
Assert ((Get-SebAclIdentity 'CONTOSO\sqlsvc') -eq 'CONTOSO\sqlsvc') 'a domain account passes through'
Assert ((Get-SebAclIdentity '') -eq '') 'an unknown account yields empty, so callers can warn rather than build a broken rule'
Assert ((Get-SebServiceAccount -ServiceName 'MSSQL$X' -ServiceQuery { param($n) [pscustomobject]@{ StartName = 'NT Service\MSSQL$X' } }) -eq 'NT Service\MSSQL$X') 'the service account is read from the service, not guessed'
Assert ((Get-SebServiceAccount -ServiceName 'nope' -ServiceQuery { param($n) $null }) -eq '') 'an absent service yields empty rather than throwing'

# The account is read from the registry rather than WMI, and that is a performance
# fix with a measured cause: Win32_Service took 12.6 SECONDS on the first call on a
# host running endpoint protection, which instruments WMI heavily. The registry read
# is 15ms. It was found by timing a self test that spent four and a half minutes
# between two adjacent log lines.
#
# Asserted against a service every Windows host has, so this does not depend on SQL
# being installed on the machine running the suite.
$fromReg = Get-SebServiceAccountFromRegistry -ServiceName 'Winmgmt'
Assert (-not [string]::IsNullOrWhiteSpace($fromReg)) "the registry lookup finds a well-known service's account (got '$fromReg')"
Assert ((Get-SebServiceAccountFromRegistry -ServiceName 'NoSuchServiceHere') -eq '') 'an absent service yields empty rather than throwing'
Assert ((Get-SebServiceAccountFromRegistry -ServiceName '') -eq '') 'an empty service name yields empty'
# A service name is a registry KEY name and cannot contain a separator. Asserting the
# RETURN VALUE alone proved nothing - the path does not resolve with or without the
# guard, so the check passed for the wrong reason and a mutation removing the guard
# still went green. What distinguishes them is whether the registry is touched at
# all, so that is what is asserted.
$touched = New-Object System.Collections.ArrayList
$spy = { param($k) [void]$touched.Add($k); return $null }

[void](Get-SebServiceAccountFromRegistry -ServiceName '..\..\..\Winmgmt' -Reader $spy)
Assert ($touched.Count -eq 0) "a name containing a backslash is refused BEFORE the registry is read (reads attempted: $($touched.Count))"
[void](Get-SebServiceAccountFromRegistry -ServiceName 'a/b' -Reader $spy)
Assert ($touched.Count -eq 0) 'a forward slash is refused the same way'

# And the spy really does fire for a legitimate name - otherwise the two assertions
# above would hold no matter what the function did.
[void](Get-SebServiceAccountFromRegistry -ServiceName 'Winmgmt' -Reader $spy)
Assert ($touched.Count -eq 1) "the reader IS called for an ordinary name (reads: $($touched.Count))"
Assert ($touched[0] -eq 'HKLM:\SYSTEM\CurrentControlSet\Services\Winmgmt') "and it is handed the expected key (got '$($touched[0])')" 

# The injected query must still win outright. If the registry fast path ran first the
# two assertions above this block would be testing the real machine, not the seam,
# and would pass whatever the function did.
Assert ((Get-SebServiceAccount -ServiceName 'Winmgmt' -ServiceQuery { param($n) [pscustomobject]@{ StartName = 'INJECTED' } }) -eq 'INJECTED') 'an injected query overrides the registry, so the seam is still real'

$stagingDir = Join-Path $env:TEMP ('seb-staging-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $stagingDir)
try {
  Set-SebStagingAcl -Path $stagingDir -SqlAccount 'NT AUTHORITY\NETWORK SERVICE'
  $sacl = Get-Acl -Path $stagingDir
  $names = @($sacl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } | Sort-Object -Unique)
  Assert ($sacl.AreAccessRulesProtected) 'staging stops inheriting too'
  Assert ($names -contains 'NT AUTHORITY\NETWORK SERVICE') 'the SQL service account is granted on staging - without this every BACKUP fails with OS error 5'
  Assert ($names -contains 'NT AUTHORITY\SYSTEM') 'SYSTEM keeps access - it is what runs the scheduled pass'
  Assert ($names -contains 'BUILTIN\Administrators') 'Administrators keep access'
  $sqlRule = @($sacl.Access | Where-Object { $_.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value -eq 'NT AUTHORITY\NETWORK SERVICE' })
  Assert ($sqlRule[0].FileSystemRights -match 'Modify') 'the SQL account gets Modify - enough to write a .bak, short of FullControl'
  Assert ($sqlRule[0].InheritanceFlags -match 'ObjectInherit') 'the grant reaches the .bak files inside, not just the folder'
}
finally { Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue }

# ---- 8e. a staged .bak is the ONLY source for a copy the share has not taken ------
# Seen live: two passes landing in the same second reuse the staged file name (the
# stamp is one-second resolution), and the second pass deleted the file that the
# first pass's pending copies still pointed at - destroying the only source they had.
$pendingSet = @(
  [pscustomobject]@{ Staged = 'C:\stage\D_20260830-214047.bak'; Dest = '\\fs\s\hourly\D.bak' }
  [pscustomobject]@{ Staged = 'C:\stage\D_20260830-214047.bak'; Dest = '\\fs\s\daily\D.bak' }
)
Assert (Test-SebStagedStillNeeded -Staged 'C:\stage\D_20260830-214047.bak' -Pending $pendingSet) 'a staged file a pending copy still points at is kept'
Assert (-not (Test-SebStagedStillNeeded -Staged 'C:\stage\D_20260830-220000.bak' -Pending $pendingSet)) 'an unreferenced staged file is free to delete'
Assert (-not (Test-SebStagedStillNeeded -Staged 'C:\stage\D_20260830-214047.bak' -Pending @())) 'with nothing pending, nothing is held back'
Assert (-not (Test-SebStagedStillNeeded -Staged 'C:\stage\x.bak' -Pending @($null, $null))) 'null entries in the pending list do not throw'

# ---- 8e2. the pass must not act on paths it merely read back ----------------------
# state.json names, for each pending copy, a staged file and where to put it - and the
# pass then copies as SYSTEM. Trusting that turns a writable state file into a "copy
# this anywhere, as SYSTEM" primitive. Locking the file was tried and was the wrong
# instrument: it also stopped an unelevated self test rewriting its own throwaway
# state. Validating what is read holds even against something that CAN write the file.
$stage = 'C:\SqlBackupStaging'
$share = '\\fs\sqlbackups'
Assert (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\D_20260830-060000.bak' -Dest '\\fs\sqlbackups\H\I\D\hourly\D.bak' -StagingPath $stage -SharePath $share) 'a pending entry inside the configured folders is honoured'
Assert (-not (Test-SebPendingEntry -Staged 'C:\Windows\System32\evil.bak' -Dest '\\fs\sqlbackups\H\I\D\hourly\D.bak' -StagingPath $stage -SharePath $share)) 'a staged path outside the staging folder is refused'
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\D.bak' -Dest 'C:\Windows\System32\evil.dll' -StagingPath $stage -SharePath $share)) 'a destination outside the share is refused - this is the write-anywhere case'
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\..\Windows\x.bak' -Dest '\\fs\sqlbackups\a.bak' -StagingPath $stage -SharePath $share)) 'a staged path walking through .. is refused'
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\a.bak' -Dest '\\fs\sqlbackups\..\other\a.bak' -StagingPath $stage -SharePath $share)) 'a destination walking through .. is refused'
# The sibling-prefix trap: "C:\SqlBackupStagingEvil" starts with "C:\SqlBackupStaging"
# as a plain string, so a prefix test without a separator lets it straight through.
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStagingEvil\a.bak' -Dest '\\fs\sqlbackups\a.bak' -StagingPath $stage -SharePath $share)) 'a sibling folder that merely shares the prefix is refused'
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\a.bak' -Dest '\\fs\sqlbackupsEvil\a.bak' -StagingPath $stage -SharePath $share)) 'and the same trap on the share side'
Assert (Test-SebPendingEntry -Staged 'c:\sqlbackupstaging\a.bak' -Dest '\\FS\SQLBACKUPS\a.bak' -StagingPath $stage -SharePath $share) 'the comparison is case-insensitive, as Windows paths are'
Assert (-not (Test-SebPendingEntry -Staged '' -Dest '\\fs\sqlbackups\a.bak' -StagingPath $stage -SharePath $share)) 'an empty staged path is refused'
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\a.bak' -Dest '\\fs\sqlbackups\a.bak' -StagingPath '' -SharePath $share)) 'with no configured staging folder nothing is honoured'

# A SYSTEM task must not run a script a non-admin can rewrite. The console extracts
# its engine under the user profile - correct for something run AS that user, and
# completely wrong as the target of a SYSTEM task - so the elevated install places
# its own copy somewhere only SYSTEM and Administrators can write. Structural: the
# behaviour needs elevation, but a mode that forgets the call is worth catching.
Assert ($code -match 'function Copy-SebEngineForService') 'the install has a step that puts the engine somewhere non-admins cannot rewrite'
$installBody = [regex]::Match($code, '(?s)function Install-SebTask \{.*?\n\}')
Assert ($installBody.Success -and $installBody.Value -match 'Copy-SebEngineForService') 'Install-SebTask uses it rather than registering whatever path it was handed'
$serviceBody = [regex]::Match($code, '(?s)function Install-SebService \{.*?\n\}')
Assert ($serviceBody.Success -and $serviceBody.Value -match 'Copy-SebEngineForService') 'and so does the service install'

# ---- 8f00. a refusal must say WHAT was refused ------------------------------------
# Seen live: setup got as far as proving staging, then logged "Access is denied" and
# nothing else. No path, no account, no operation - in the one tool whose whole
# premise is being debuggable during a change window. Setup touches staging, the
# share, the config folder and the key file; those are four different problems with
# four different fixes, and a bare message picks none of them.
$denial = Get-SebShareDenialMessage -Share '\\fs\sqlbackups' -Account 'CONTOSO\admin' -MachineAccount 'CONTOSO\HOST$' -Original 'Access is denied'
Assert ($denial -match [regex]::Escape('\\fs\sqlbackups')) 'the refusal names the share it could not write'
Assert ($denial -match 'CONTOSO\\admin') 'and the account it tried as'
Assert ($denial -match 'Access is denied') 'and keeps the original error rather than replacing it'
Assert ($denial -match '(?i)nothing has been changed') 'and says nothing was changed, so the operator is not hunting for damage'
Assert ($denial -match [regex]::Escape('CONTOSO\HOST$')) 'and names the machine account the SCHEDULED run will use'
Assert ($denial -match '(?i)NTFS') 'and points at the share-versus-NTFS trap, which is the usual cause'
$bare = Get-SebShareDenialMessage -Share '\\fs\s' -Account 'me' -MachineAccount '' -Original ''
Assert ($bare -match [regex]::Escape('\\fs\s')) 'it still names the share with no machine account and no inner error'
Assert (-not ($bare -match 'reach it as')) 'and does not dangle a sentence about an account it does not know'

# ---- 8f000. the SYSTEM share probe generates a script - so parse it --------------
# The share check runs as SYSTEM, because that is who the scheduled backup is; the
# operator's own access proves nothing. It does that by writing a small script for a
# short-lived task, and generated code that is never parsed is a guess.
#
# The specific trap: in PowerShell the comma binds TIGHTER than +, so inside @( ... )
# an unparenthesised 'text ' + $x + ' more' becomes THREE array elements rather than
# one string. The file then holds "Set-Content -LiteralPath" on one line and the path
# on the next. That still parses - it just runs Set-Content with no path and then
# tries to run "-Value" as a command, so the probe would report that SYSTEM cannot
# write whatever the permissions actually were, and block every setup.
foreach ($p in @('C:\plain\p.tmp', "\srv\share\o'brien\p.tmp", "two 'quotes' here")) {
  $lit = Get-SebPsLiteral $p
  Assert (((& ([scriptblock]::Create($lit)))) -eq $p) "a path round-trips through its PowerShell literal: $p"
}

$probeBody = @(Get-SebShareProbeBody -ProbeFile "\srv\share\o'brien\p.tmp" -ResultFile 'C:\pd\r.txt')
Assert ($probeBody.Count -eq 9) "the probe body is 9 lines, not split by comma precedence (got $($probeBody.Count))"
Assert (@($probeBody | Where-Object { $_ -match "`n|`r" }).Count -eq 0) 'no line contains an embedded newline'
Assert (@($probeBody | Where-Object { $_ -match '^\s*-' }).Count -eq 0) 'no line begins with a parameter, which is what a split concatenation looks like'

$probeText = $probeBody -join "`r`n"
$probeErrs = $null
$probeAst = [System.Management.Automation.Language.Parser]::ParseInput($probeText, [ref]$null, [ref]$probeErrs)
Assert (@($probeErrs).Count -eq 0) "the generated probe script parses ($(@($probeErrs).Count) error(s))"
$probeCmds = @($probeAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) |
    ForEach-Object { $_.GetCommandName() })
Assert (($probeCmds -join ',') -eq 'Set-Content,Remove-Item,Set-Content,Set-Content') "it runs exactly the four intended commands (got '$($probeCmds -join ',')')"
Assert (@($probeBody | Where-Object { $_ -match "o''brien" }).Count -ge 2) 'the apostrophe in the path is escaped, not left to break the script'

# ---- 8f0. the account that will actually run the backups -------------------------
# Setup proves the OPERATOR can connect. Under Windows authentication the scheduled
# task connects as SYSTEM instead, so the operator's success says nothing about the
# thing that does the work: with no login for SYSTEM, setup passes and every run
# afterwards fails at six-hour intervals with nobody watching.
Assert ((Get-SebMachineAccount -Domain 'CONTOSO' -Computer 'HOST1') -eq 'CONTOSO\HOST1$') 'a domain-joined host has a DOMAIN\HOST$ machine account'
Assert ((Get-SebMachineAccount -Domain 'HOST1' -Computer 'HOST1') -eq 'HOST1$') 'a workgroup host, where domain equals the name, drops the redundant prefix'
Assert ((Get-SebMachineAccount -Domain '' -Computer 'HOST1') -eq 'HOST1$') 'no domain still yields a usable machine account'
Assert ((Get-SebUncPath -HostName 'HOST1' -ShareName 'SqlBackups') -eq '\\HOST1\SqlBackups') 'the UNC path is composed from host and share'

$probeSql = Get-SebLoginProbeSql -LoginName "NT AUTHORITY\SYSTEM"
Assert ($probeSql -match "N'NT AUTHORITY\\SYSTEM'") 'the login probe quotes the login name as a literal'
Assert ((Get-SebLoginProbeSql -LoginName "o'brien") -match "'o''brien'") 'a quote in a login name is escaped, not left to break the query'

$verdict = Test-SebLoginUsable -Rows @() -LoginName 'NT AUTHORITY\SYSTEM'
Assert (-not $verdict.Ok) 'a missing login for the scheduled identity is refused at setup, not discovered six hours later'
Assert ($verdict.Reason -match 'CREATE LOGIN') 'and the refusal carries the T-SQL that fixes it'

$verdict = Test-SebLoginUsable -LoginName 'NT AUTHORITY\SYSTEM' -Rows @([pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; is_disabled = $true; is_sysadmin = 1; is_dbcreator = 1 })
Assert (-not $verdict.Ok) 'a DISABLED login is refused even though it holds the roles'
Assert ($verdict.Reason -match 'ENABLE') 'and says how to enable it'

$verdict = Test-SebLoginUsable -LoginName 'NT AUTHORITY\SYSTEM' -Rows @([pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; is_disabled = $false; is_sysadmin = 0; is_dbcreator = 0 })
Assert (-not $verdict.Ok) 'a login with neither sysadmin nor dbcreator cannot back up every database'
Assert ($verdict.Reason -match 'dbcreator') 'and names the role to add'

$verdict = Test-SebLoginUsable -LoginName 'NT AUTHORITY\SYSTEM' -Rows @([pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; is_disabled = $false; is_sysadmin = 1; is_dbcreator = 0 })
Assert ($verdict.Ok) 'sysadmin alone is enough'
$verdict = Test-SebLoginUsable -LoginName 'NT AUTHORITY\SYSTEM' -Rows @([pscustomobject]@{ name = 'NT AUTHORITY\SYSTEM'; is_disabled = $false; is_sysadmin = 0; is_dbcreator = 1 })
Assert ($verdict.Ok) 'dbcreator alone is enough'
# DBNull again: is_disabled comes back as a bit and a missing value must not read as disabled.
$verdict = Test-SebLoginUsable -LoginName 'X' -Rows @([pscustomobject]@{ name = 'X'; is_disabled = [System.DBNull]::Value; is_sysadmin = 1; is_dbcreator = 0 })
Assert ($verdict.Ok) 'DBNull in is_disabled does not read as disabled'

# ---- 8f1. the first backup must be proved as SYSTEM, not as the installer --------
# An in-process pass during the install proves only that the elevated administrator
# could do it. SYSTEM is what runs it every six hours, and it reaches the share as
# the machine account, so the install starts the task and reads back what it got.
$stateQueue = New-Object System.Collections.Queue
@('Running', 'Running', 'Ready') | ForEach-Object { $stateQueue.Enqueue($_) }
$waited = Wait-SebScheduledRun -TaskName 'X' -TimeoutSec 900 -StateReader { param($n) $stateQueue.Dequeue() } -ResultReader { param($n) 0 } -Sleeper { param($s) $null }
Assert ($waited.Completed) 'a task that finishes is waited out rather than assumed done'
Assert ($waited.Result -eq 0) 'and its result code is read back from the scheduler'
Assert ($waited.WaitedSec -gt 0) 'the wait actually polled rather than returning instantly'

$timedOut = Wait-SebScheduledRun -TaskName 'X' -TimeoutSec 9 -StateReader { param($n) 'Running' } -ResultReader { param($n) 0 } -Sleeper { param($s) $null }
Assert (-not $timedOut.Completed) 'a task still running at the timeout is reported as such, not as a failure'
Assert ($null -eq $timedOut.Result) 'and no result is invented for it'

Assert ((Get-SebRunVerdict -Completed $true -Result 0) -match 'landed on the share') 'result 0 reads as a complete success'
Assert ((Get-SebRunVerdict -Completed $true -Result 1) -match 'PARTIAL') 'result 1 reads as partial, not success'
Assert ((Get-SebRunVerdict -Completed $true -Result 2) -match 'FAILED') 'result 2 reads as failure'
Assert ((Get-SebRunVerdict -Completed $true -Result 267011) -match '267011') 'an unexpected scheduler code is shown verbatim rather than guessed at'
Assert ((Get-SebRunVerdict -Completed $false -Result $null) -match 'still running') 'a timeout is not reported as a failure'

# ---- 8f. PowerShell 7 on the box must not disarm Windows PowerShell ---------------
# Installing PS7 puts its Modules folders on the machine-wide PSModulePath ahead of
# Windows PowerShell's. A 5.1 process finds PS7's manifest for a shipped module
# first, cannot load it (it targets Core), and the cmdlets inside it cease to
# exist. It took out Set-Acl, then Get-FileHash, so every copy verification threw
# and every backup was recorded as pending. It only appears when the process
# inherits that PSModulePath - starting the script from an existing PowerShell
# hides it completely, which is why the one-click launcher found it and nothing else did.
$savedModulePath = $env:PSModulePath
try {
  $ps7 = 'C:\Program Files\PowerShell\7\Modules'
  $ps7shared = 'C:\Program Files\PowerShell\Modules'
  $real = Join-Path $PSHOME 'Modules'
  $env:PSModulePath = ($ps7 + ';' + $ps7shared + ';C:\Users\someone\Documents\WindowsPowerShell\Modules;' + $real)
  Initialize-SebModulePath
  $after = @($env:PSModulePath -split ';' | Where-Object { $_ })
  Assert ($after[0].TrimEnd('\') -ieq $real.TrimEnd('\')) "this host's own module path is searched first (got '$($after[0])')"
  Assert (@($after | Where-Object { $_ -imatch '\\PowerShell\\7' }).Count -eq 0) "PowerShell 7's module path is removed"
  Assert (@($after | Where-Object { $_ -imatch '\\Program Files\\PowerShell\\Modules$' }).Count -eq 0) "PowerShell 7's shared module path is removed"
  Assert (@($after | Where-Object { $_ -imatch 'Documents\\WindowsPowerShell' }).Count -eq 1) 'unrelated module paths are left alone'
  Assert (@($after | Where-Object { $_.TrimEnd('\') -ieq $real.TrimEnd('\') }).Count -eq 1) 'the real path is not duplicated'
}
finally { $env:PSModulePath = $savedModulePath }

Assert ((Get-Command Set-Acl -ErrorAction SilentlyContinue) -ne $null) 'Set-Acl is available after the path repair'
Import-SebShippedModule -Command 'Get-FileHash' -Module 'Microsoft.PowerShell.Utility'
Assert ((Get-Command Get-FileHash -ErrorAction SilentlyContinue) -ne $null) 'Get-FileHash is available - copy verification depends on it'

# The integration form of the same bug, which is the only shape that actually
# reproduced it: a child Windows PowerShell started BY CMD, inheriting the machine
# PSModulePath, dot-sourcing this script and using Set-Acl.
$probeDir = Join-Path $env:TEMP ('seb-modpath-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $probeDir)
$probeScript = Join-Path $probeDir 'probe.ps1'
try {
  $probeTarget = Join-Path $probeDir 'target'
  [void](New-Item -ItemType Directory -Path $probeTarget)
  $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
  Set-Content -LiteralPath $probeScript -Encoding ASCII -Value @(
    '$ErrorActionPreference = ''Stop''',
    ". `"$script`" -DotSourceOnly -ConfigDir `"$suiteConfigDir`"",
    "Set-SebStagingAcl -Path `"$probeTarget`" -SqlAccount '' -AlsoGrant @('$me')",
    "[void](Get-FileHash -LiteralPath `"$probeScript`" -Algorithm SHA256)",
    'Write-Host CHILD-OK'
  )
  $childOut = & cmd /c "powershell -NoProfile -ExecutionPolicy Bypass -File `"$probeScript`" 2>&1"
  Assert (($childOut -join "`n") -match 'CHILD-OK') "a cmd-launched Windows PowerShell can still use Set-Acl and Get-FileHash (child said: $($childOut -join ' '))"
}
finally { Remove-Item -LiteralPath $probeDir -Recurse -Force -ErrorAction SilentlyContinue }

# ---- 8g. the one-click launcher ---------------------------------------------------
$launcher = Join-Path $root 'Backup-SqlExpress.cmd'
Assert (Test-Path $launcher) 'Backup-SqlExpress.cmd exists next to the script it drives'
$cmdRaw = [IO.File]::ReadAllText($launcher)
Assert (-not ($cmdRaw -match '[^\x00-\x7F]')) 'launcher is pure ASCII'
# An LF-only .cmd runs NOTHING under cmd.exe - no output, no error, exit 0 - which
# is why .gitattributes pins it and why this is asserted on the working tree.
Assert ($cmdRaw -match "\r\n") 'launcher has CRLF line endings (an LF-only .cmd silently does nothing)'
Assert (-not ($cmdRaw -match "(?<!\r)\n")) 'launcher has NO bare LF line endings at all'
Assert ($cmdRaw -match 'Invoke-SqlExpressBackup\.ps1') 'launcher points at the backup script'
Assert ($cmdRaw -match '%~dp0') 'launcher finds the script beside itself, not via the working directory'
Assert ($cmdRaw -match 'Verb RunAs') 'launcher can elevate for the actions that need it'
Assert ($cmdRaw -match '(?s):act_install.*?YES') 'installing the permanent schedule demands an explicit YES'
Assert ($cmdRaw -match '(?s):selftest.*?-SelfTest') 'the self-test entry runs -SelfTest'
# The menu dispatch must use parenthesised blocks: without them "&" is not part of
# the IF, "goto :menu" runs unconditionally, and [0] Exit can never be reached.
Assert (-not ($cmdRaw -match 'if "%CHOICE%"=="\d" [^(\r\n]*&')) 'menu branches are parenthesised, so Exit is reachable'
Assert ($cmdRaw -match '(?s):act_fullinstall.*?YES') 'the full install demands an explicit YES before it changes the host'
Assert ($cmdRaw -match '(?s):act_fullinstall.*?-FullInstall') 'the full install entry runs -FullInstall'
Assert ($cmdRaw -match '(?i)not an offsite copy') 'the launcher says plainly that a share on this host is not an offsite copy'
# The property that REPLACES bundling: these two files travel together by hand, so
# the launcher must fail loudly when its script is not beside it. Until now that was
# a hand-read code path in a .cmd - and this repo has been bitten twice by exactly
# that: a .cmd that ran nothing at all (LF line endings), and a .cmd stub that
# silently ended its caller instead of returning. Both were silent-success failures,
# which is the worst kind here: an operator would think the backup was installed.
# So drive it for real rather than reading it.
$sepDir = Join-Path $env:TEMP ('seb-sep-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $sepDir)
try {
  Copy-Item -LiteralPath $launcher -Destination (Join-Path $sepDir 'Backup-SqlExpress.cmd')
  Assert (-not (Test-Path (Join-Path $sepDir 'Invoke-SqlExpressBackup.ps1'))) 'the separated copy really is on its own'
  # Catch, rather than let $ErrorActionPreference='Stop' turn the child's stderr into
  # a terminating error: a broken launcher would then abort this suite instead of
  # failing the assertion that names what is wrong with it.
  $sepOut = ''
  $sepCode = -1
  try { $sepOut = (('' | & cmd /c "`"$sepDir\Backup-SqlExpress.cmd`" selftest" 2>&1) | Out-String) }
  catch { $sepOut = [string]$_ }
  $sepCode = $LASTEXITCODE
  Assert ($sepCode -ne 0) "a launcher with no script beside it exits non-zero (got $sepCode) - silent success is the failure mode that matters"
  Assert ($sepOut -match 'Cannot find Invoke-SqlExpressBackup\.ps1') 'and it says which file is missing'
  Assert ($sepOut -match 'same folder') 'and what to do about it'
  Assert (-not ($sepOut -match 'SELF TEST')) 'and it does NOT get as far as pretending to run anything'
}
finally { Remove-Item -LiteralPath $sepDir -Recurse -Force -ErrorAction SilentlyContinue }

foreach ($verb in @('selftest', 'fullinstall', 'setup', 'install', 'status', 'uninstall')) {
  Assert ($cmdRaw -match ('if /i "%~1"=="' + $verb + '"')) "launcher accepts the '$verb' action when re-launched elevated"
}

# ---- 8h. no top-level variable may shadow a script parameter ----------------------
# $Run is declared [switch] in the param block, so at script scope $run is already a
# TYPED variable. "$run = Wait-SebScheduledRun ..." therefore failed with a
# MetadataError naming SwitchParameter and pointing at the assignment - which looks
# like a parameter-binding problem in the function being called, and is not. It made
# -FullInstall report failure after it had actually created the share, registered the
# task and taken a backup. It also broke this suite, arriving through the dot-source,
# which brings the param block into the caller's scope - and it was dismissed there as
# an oddity of the test file. This checks the whole class rather than that one name.
$scriptAst = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
$paramNames = @($scriptAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert ($paramNames.Count -gt 10) "the param block was read ($($paramNames.Count) parameters)"
Assert ($paramNames -contains 'Run') 'including Run, the one that caused this'

# Only TOP-LEVEL assignments matter: a function parameter of the same name is its own
# scope and is fine.
$funcExtents = @($scriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    ForEach-Object { [pscustomobject]@{ Start = $_.Extent.StartOffset; End = $_.Extent.EndOffset } })
$shadowed = @()
foreach ($assign in @($scriptAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
  if ($assign.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
  $name = $assign.Left.VariablePath.UserPath
  if ($name -like '*:*') { continue }
  if ($paramNames -notcontains $name) { continue }
  $off = $assign.Extent.StartOffset
  $inside = @($funcExtents | Where-Object { $off -ge $_.Start -and $off -lt $_.End })
  if ($inside.Count -eq 0) { $shadowed += ('{0} at line {1}' -f $name, $assign.Extent.StartLineNumber) }
}
Assert ($shadowed.Count -eq 0) "no top-level assignment shadows a script parameter ($($shadowed -join '; '))"

# ---- 9. the ACL is the control the whole credential story rests on ----------------
# If this silently stops narrowing the DACL, the sealed password sits in ProgramData
# readable by whoever ProgramData grants - and every other test here still passes.
$aclDir = Join-Path $env:TEMP ('seb-acl-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $aclDir)
try {
  $aclFile = Join-Path $aclDir 'key.bin'
  Set-Content -LiteralPath $aclFile -Value 'x' -Encoding ASCII
  $before = @((Get-Acl -Path $aclFile).Access).Count
  Set-SebSecretAcl $aclFile
  $after = Get-Acl -Path $aclFile
  Assert ($after.AreAccessRulesProtected) 'the sealed file stops inheriting from its parent'
  $ids = @($after.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } | Sort-Object -Unique)
  Assert ($ids.Count -eq 2) "exactly 2 identities are granted (got $($ids.Count): $($ids -join ', '))"
  Assert ($ids -contains 'NT AUTHORITY\SYSTEM') 'SYSTEM is granted - it is what the scheduled pass runs as'
  Assert ($ids -contains 'BUILTIN\Administrators') 'Administrators is granted - it is what -Setup runs as'
  Assert ($before -gt $after.Access.Count -or $before -eq 2) "the inherited rules were actually dropped (was $before, now $($after.Access.Count))"
  Assert (@($after.Access | Where-Object { $_.FileSystemRights -notmatch 'FullControl' }).Count -eq 0) 'both grants are FullControl and nothing weaker was left behind'
}
finally { Remove-Item -LiteralPath $aclDir -Recurse -Force -ErrorAction SilentlyContinue }

# ---- 10. the -DotSourceOnly guard must actually stop before doing anything ---------
Assert ($raw -match 'if \(\$DotSourceOnly\) \{ return \}') 'the -DotSourceOnly guard returns BEFORE any mode dispatch runs'

# ---- 11. the backup destination must let SQL READ what it will have to restore ----
# Regression for a fault a restore drill found and nothing else could have: backups
# are written by SQL into staging and copied to the destination by the engine, so
# the copies were owned by the engine and SQL could not open them. Every pass was
# green and RESTORE FILELISTONLY failed with operating system error 5 - a backup set
# nobody could restore, reporting success four times a day.
#
# Asserted on the returned ACL rather than by creating a share, which needs
# elevation. A rule only an administrator on a live host can check is a rule nobody
# checks.
# Well-known accounts, because AddAccessRule resolves the name to a SID eagerly and
# a made-up domain principal throws instead of failing the assertion. What is under
# test is the SHAPE of the grant - who gets read, who gets write - not the names.
$MACH = 'NT AUTHORITY\NETWORK SERVICE'   # stands in for the machine account
$SQLA = 'NT AUTHORITY\LOCAL SERVICE'     # stands in for the SQL service account
$acl = New-SebShareAcl -MachineAccount $MACH -SqlAccount $SQLA
$rules = @($acl.GetAccessRules($true, $false, [System.Security.Principal.NTAccount]))

$sqlRule = @($rules | Where-Object { $_.IdentityReference.Value -eq $SQLA })
Assert ($sqlRule.Count -eq 1) "the SQL service account gets exactly one rule on the destination (got $($sqlRule.Count)) - without it RESTORE cannot open the file it just backed up"
Assert ($sqlRule[0].FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Read) 'and that rule grants READ'
Assert (-not ($sqlRule[0].FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write)) 'but NOT write - SQL writes through staging and must not alter what is already archived'
Assert ($sqlRule[0].InheritanceFlags -eq ([System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit')) 'and it is inherited, so the per-database folders and the .bak files carry it too'

# The machine account is a DIFFERENT identity and covers a different path: local
# loopback UNC presents the service's own virtual account, a remote share presents
# the computer account. Granting one is not granting the other.
$machRule = @($rules | Where-Object { $_.IdentityReference.Value -eq $MACH })
Assert ($machRule.Count -eq 1) 'the machine account still gets its own rule'
Assert ($machRule[0].FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write) 'and it keeps WRITE - it is the identity that copies backups in'

Assert ($acl.AreAccessRulesProtected) 'inheritance stays off, so a permissive parent folder cannot widen this'

# Omitting the SQL account must not silently grant something else instead.
$bare = New-SebShareAcl -MachineAccount $MACH -SqlAccount ''
Assert (@($bare.GetAccessRules($true,$false,[System.Security.Principal.NTAccount]) | Where-Object { $_.IdentityReference.Value -eq $SQLA }).Count -eq 0) 'no SQL rule is invented when no SQL account is supplied'

# ---- 12. the restore sequence -----------------------------------------------------
# Pure construction, so it is asserted directly rather than by restoring a database.
# What matters is that the statement says what the operator was shown it says.

$files = @(
  [pscustomobject]@{ LogicalName = 'db';      Type = 'D' },
  [pscustomobject]@{ LogicalName = 'db_log';  Type = 'L' }
)

$mv = @(Get-SebRestoreMoveClauses -Files $files -TargetName 'Target' -DataDir 'D:\data' -LogDir 'L:\logs')
Assert ($mv.Count -eq 2) "one MOVE per file in the backup set (got $($mv.Count))"
Assert ($mv[0] -eq "MOVE N'db' TO N'D:\data\Target.mdf'") "the data file goes to the data folder (got '$($mv[0])')"
Assert ($mv[1] -eq "MOVE N'db_log' TO N'L:\logs\Target_log.ldf'") "and the log file goes to the LOG folder, which is the whole point of two folders (got '$($mv[1])')"

# Secondary data files must not collide with the primary. Naming them all <target>.mdf
# would make RESTORE overwrite the first with the second and lose half the database.
$three = @(
  [pscustomobject]@{ LogicalName = 'a'; Type = 'D' },
  [pscustomobject]@{ LogicalName = 'b'; Type = 'D' },
  [pscustomobject]@{ LogicalName = 'c'; Type = 'L' }
)
$mv3 = @(Get-SebRestoreMoveClauses -Files $three -TargetName 'T' -DataDir 'D:\d' -LogDir 'D:\d')
$targets = @($mv3 | ForEach-Object { ($_ -split ' TO ')[1] })
Assert (@($targets | Sort-Object -Unique).Count -eq 3) "three files land on three DISTINCT paths (got $((@($targets | Sort-Object -Unique)).Count))"
Assert ($mv3[1] -match '_1\.ndf') "the second data file becomes an .ndf rather than overwriting the .mdf (got '$($mv3[1])')"

# One folder supplied means both go there - the common case, and it must not produce
# an empty path for the log.
$one = @(Get-SebRestoreMoveClauses -Files $files -TargetName 'T' -DataDir 'D:\only' -LogDir '')
Assert ($one[1] -eq "MOVE N'db_log' TO N'D:\only\T_log.ldf'") "an empty log folder falls back to the data folder (got '$($one[1])')"

$sql = Get-SebRestoreSql -Path 'C:\b\x.bak' -TargetName 'Target' -Files $files -DataDir 'D:\d' -LogDir 'D:\d'
Assert ($sql -match '^RESTORE DATABASE \[Target\] FROM DISK') "the statement restores to the requested name (got '$($sql.Substring(0, [Math]::Min(60, $sql.Length)))')"
Assert ($sql -match 'RECOVERY') 'and recovers by default'
Assert ($sql -notmatch 'REPLACE') 'and does NOT carry REPLACE unless it was asked for - this is the difference between a new database and destroying a live one'
Assert ($sql -notmatch 'RESTRICTED_USER') 'nor RESTRICTED_USER'

$sqlR = Get-SebRestoreSql -Path 'C:\b\x.bak' -TargetName 'T' -Files $files -DataDir 'D:\d' -LogDir 'D:\d' -Replace $true -RestrictedUser $true
Assert ($sqlR -match 'REPLACE') 'REPLACE appears when it is asked for'
Assert ($sqlR -match 'RESTRICTED_USER') 'and so does RESTRICTED_USER'

# NORECOVERY is what makes a chain possible; silently substituting RECOVERY would
# recover the database after the first backup set and make the rest unrestorable.
$sqlN = Get-SebRestoreSql -Path 'C:\b\x.bak' -TargetName 'T' -Files $files -DataDir 'D:\d' -LogDir 'D:\d' -RecoveryState 'NORECOVERY'
Assert ($sqlN -match 'NORECOVERY') 'NORECOVERY is honoured'
$sqlJunk = Get-SebRestoreSql -Path 'C:\b\x.bak' -TargetName 'T' -Files $files -DataDir 'D:\d' -LogDir 'D:\d' -RecoveryState 'banana'
Assert ($sqlJunk -match ', RECOVERY,') "an unrecognised recovery state falls back to RECOVERY rather than being pasted into the statement (got '$sqlJunk')"

# A UNC pointing anywhere else must be left alone - resolving someone else's server to
# a local path would restore from the wrong file.
Assert ((Resolve-SebLocalShare -Root 'C:\plain\path') -eq 'C:\plain\path') 'a local path is returned unchanged'
Assert ((Resolve-SebLocalShare -Root ('\otherhost\share')) -eq '\otherhost\share') 'a UNC for ANOTHER host is left alone'
Assert ((Resolve-SebLocalShare -Root '') -eq '') 'an empty root is returned unchanged'

# ---- 13. reusing a share must still grant the SQL service read --------------------
# Regression for a fault a live re-setup surfaced: New-SebLocalShare granted the SQL
# service read on the SMB share only when CREATING one. Re-running setup over an
# existing share reused it and skipped the grant, so RESTORE from the UNC path failed
# with operating system error 5 while the local path worked - a backup readable on
# disk and unreadable over its own share. Both code paths now call one helper, so
# they cannot drift.
#
# Asserted on the AST rather than by creating a share (which needs elevation and a
# real SMB stack): the reuse branch must call the shared grant helper, or the create
# path's grant is a promise only kept for brand-new shares.
$engineText = Get-Content -Raw -LiteralPath $script
$reuseIdx = $engineText.IndexOf("already exists at")
Assert ($reuseIdx -ge 0) 'the share-reuse branch is present to test'
$elseIdx = $engineText.IndexOf('New-SmbShare @params')
$reuseBlock = $engineText.Substring($reuseIdx, [Math]::Max(0, $elseIdx - $reuseIdx))
Assert ($reuseBlock -match 'Grant-SebShareAccess') 'the reuse path grants share access rather than silently keeping stale permissions'

# And the helper must grant the SQL account READ specifically - not omit it, and not
# hand it Full. This is what the AST check above cannot see: that the grant is right.
$helperIdx = $engineText.IndexOf('function Grant-SebShareAccess')
Assert ($helperIdx -ge 0) 'the shared grant helper exists'
$helperBlock = $engineText.Substring($helperIdx, 700)
Assert ($helperBlock -match 'SqlAccount' -and $helperBlock -match "AccessRight Read") 'the SQL service is granted READ on the share'
Assert ($helperBlock -match "MachineAccount" -and $helperBlock -match "AccessRight Full") 'the machine account keeps Full - it is what copies backups in'

# ---- A1. filenames and folder facts carry .dif / .trn as well as .bak --------------
$stampA = [datetime]'2026-09-04 09:15:00'
Assert ((Get-SebFileName -Database 'APPDB' -Stamp $stampA) -eq 'APPDB_20260904-091500.bak') 'default extension is .bak (unchanged)'
Assert ((Get-SebFileName -Database 'APPDB' -Stamp $stampA -Extension 'dif') -eq 'APPDB_20260904-091500.dif') 'a differential file is named .dif'
Assert ((Get-SebFileName -Database 'APPDB' -Stamp $stampA -Extension 'trn') -eq 'APPDB_20260904-091500.trn') 'a log file is named .trn'

$fb = [datetime]'2000-01-01'
Assert ((Get-SebStampFromName -Name 'APPDB_20260904-091500.trn' -Fallback $fb) -eq $stampA) 'the stamp is read out of a .trn name'
Assert ((Get-SebStampFromName -Name 'APPDB_20260904-091500.dif' -Fallback $fb) -eq $stampA) 'the stamp is read out of a .dif name'
Assert ((Get-SebStampFromName -Name 'APPDB_20260904-091500.bak' -Fallback $fb) -eq $stampA) 'the stamp is still read out of a .bak name (no regression)'

$tmpA = Join-Path $env:TEMP ('seb-a1-' + [Guid]::NewGuid().ToString('N'))
try {
  [void](New-Item -ItemType Directory -Path $tmpA -Force)
  Set-Content -LiteralPath (Join-Path $tmpA 'APPDB_20260904-090000.bak') -Value 'x'
  Set-Content -LiteralPath (Join-Path $tmpA 'APPDB_20260904-091500.trn') -Value 'x'
  Set-Content -LiteralPath (Join-Path $tmpA 'APPDB_20260904-093000.dif') -Value 'x'
  Set-Content -LiteralPath (Join-Path $tmpA 'notes.txt') -Value 'x'
  $facts = @(Get-SebFolderFacts -Directory $tmpA)
  Assert ($facts.Count -eq 3) "folder facts include .bak, .dif and .trn but not .txt (got $($facts.Count))"
  Assert (@($facts | Where-Object { $_.Name -like '*.trn' }).Count -eq 1) 'the .trn file is enumerated'
}
finally { Remove-Item -LiteralPath $tmpA -Recurse -Force -ErrorAction SilentlyContinue }

# ---- A2. the BACKUP T-SQL builder ---------------------------------------------------
$full = Get-SebBackupSql -Kind 'full' -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak' -Compress $false
Assert ($full -match 'BACKUP DATABASE \[APPDB\] TO DISK') 'full backup is BACKUP DATABASE'
Assert ($full -match 'CHECKSUM') 'full backup asks for CHECKSUM'
Assert ($full -notmatch 'DIFFERENTIAL') 'a full backup is not a differential'
Assert ($full -notmatch 'COMPRESSION') 'compression is omitted when Compress is false'

$fullC = Get-SebBackupSql -Kind 'full' -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak' -Compress $true
Assert ($fullC -match 'COMPRESSION') 'compression is included when Compress is true'

$diff = Get-SebBackupSql -Kind 'diff' -Database 'APPDB' -TargetFile 'D:\stg\APPDB.dif' -Compress $false
Assert ($diff -match 'BACKUP DATABASE \[APPDB\] TO DISK') 'a differential is still BACKUP DATABASE'
Assert ($diff -match 'DIFFERENTIAL') 'a differential says DIFFERENTIAL'

$log = Get-SebBackupSql -Kind 'log' -Database 'APPDB' -TargetFile 'D:\stg\APPDB.trn' -Compress $false
Assert ($log -match 'BACKUP LOG \[APPDB\] TO DISK') 'a log backup is BACKUP LOG'
Assert ($log -notmatch 'DIFFERENTIAL') 'a log backup is not a differential'

$q = Get-SebBackupSql -Kind 'full' -Database "we'ird" -TargetFile "D:\a'b.bak" -Compress $false
Assert ($q -match "\[we'ird\]") 'the database name is bracket-quoted'
Assert ($q -match "D:\\a''b\.bak") 'the target path is SQL-literal-escaped (single quote doubled)'

Assert (Test-SebLogNeedsBase -Numbers @(4214)) 'error 4214 means the log chain has no base yet'
Assert (Test-SebLogNeedsBase -Numbers @(3013,4214)) 'a 4214 among other numbers is still detected'
Assert (-not (Test-SebLogNeedsBase -Numbers @(3201))) 'an unrelated SQL error is not a missing-base signal'
Assert (-not (Test-SebLogNeedsBase -Numbers @())) 'no error numbers is not a missing-base signal'

# ---- A3. switching recovery model ---------------------------------------------------
Assert ((Get-SebRecoveryFullSql -Database 'APPDB') -eq 'ALTER DATABASE [APPDB] SET RECOVERY FULL') 'the recovery-model change is a bracket-quoted ALTER DATABASE'
Assert ((Get-SebRecoveryFullSql -Database "we'ird") -eq "ALTER DATABASE [we'ird] SET RECOVERY FULL") 'an odd database name is still bracket-quoted'
Assert (-not (Test-SebNeedsRecoveryFull -Model 'FULL')) 'a database already in FULL needs no change'
Assert (Test-SebNeedsRecoveryFull -Model 'SIMPLE') 'a SIMPLE database needs the change'
Assert (Test-SebNeedsRecoveryFull -Model 'BULK_LOGGED') 'a BULK_LOGGED database needs the change'
Assert ((Get-SebRecoveryModelFromRows -Rows @()) -eq 'FULL') 'no row reads as already-FULL - nothing to ALTER'
Assert ((Get-SebRecoveryModelFromRows -Rows @([pscustomobject]@{ m = [System.DBNull]::Value })) -eq 'FULL') 'an unreadable model (offline/inaccessible db) reads as already-FULL, not as needing a change'
Assert ((Get-SebRecoveryModelFromRows -Rows @([pscustomobject]@{ m = 'SIMPLE' })) -eq 'SIMPLE') 'a readable model passes through unchanged'
Assert ((Get-SebRecoveryModelSql -Database 'APPDB') -match "WHERE name = N'APPDB'") 'the model query literal-escapes the database name'

# ---- A4. the SQL InfoMessage handler is unsubscribed on every exit path -------------
# Regression for a delegate leak. The progress handler was subscribed once up front but
# unsubscribed only in the finally of the compression-fallback retry at the bottom of
# the function. The common success path returned early and both rethrow paths threw, so
# each left one more handler subscribed on the connection. The SAME connection is reused
# for every database in a pass, and the handler reads the script-scoped current database,
# so by the Nth database its BACKUP emitted N copies of every [PROGRESS] line - noise
# that grew across the pass, plus a delegate leak for the life of the connection. The fix
# routes the whole body through Invoke-SebWithInfoHandler, which pairs add/remove in one
# try/finally so it runs on success, on either throw, and after the fallback retry.
#
# Invoke-SebBackupDatabase needs a live connection, so it is driven with a fake one that
# counts subscribe/unsubscribe and serves one ExecuteNonQuery outcome per call from a
# queue - the same injected-collaborator style as the seams above (a ScriptMethod that
# throws is wrapped in a MethodInvocationException, exactly as a real SqlException is, so
# the error-classification path is exercised for real). This drives the REAL function,
# not a copy of its logic.
function New-SebFakeConn {
  param([System.Collections.Queue]$Behaviours)
  $c = [pscustomobject]@{ Added = 0; Removed = 0; Execs = 0; Behaviours = $Behaviours }
  $c | Add-Member -MemberType ScriptMethod -Name add_InfoMessage -Value { param($h) $this.Added++ }
  $c | Add-Member -MemberType ScriptMethod -Name remove_InfoMessage -Value { param($h) $this.Removed++ }
  $c | Add-Member -MemberType ScriptMethod -Name CreateCommand -Value {
    $cmd = [pscustomobject]@{ CommandText = ''; CommandTimeout = 0; Parent = $this }
    $cmd | Add-Member -MemberType ScriptMethod -Name ExecuteNonQuery -Value {
      $this.Parent.Execs++
      $behaviour = $this.Parent.Behaviours.Dequeue()
      return (& $behaviour)
    }
    $cmd | Add-Member -MemberType ScriptMethod -Name Dispose -Value { }
    return $cmd
  }
  return $c
}

$savedCompression = $script:SebCompression

# Success path: the first BACKUP succeeds and the function returns early. This is the
# path that leaked - the early return jumped over the only remove_InfoMessage.
$script:SebCompression = 'unknown'
$queue = New-Object System.Collections.Queue
$queue.Enqueue({ 0 })
$conn = New-SebFakeConn -Behaviours $queue
Invoke-SebBackupDatabase -Connection $conn -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak' -Kind 'full'
Assert ($conn.Added -eq 1) "success path subscribes to InfoMessage exactly once (added=$($conn.Added))"
Assert ($conn.Removed -eq 1) "success path UNSUBSCRIBES exactly once - the leak this fixes (removed=$($conn.Removed))"
Assert ($script:SebCompression -eq 'on') 'a first success probes compression as on'

# Fallback path: a recognised compression failure retries uncompressed and succeeds.
# This was the one path that already unsubscribed; asserted so the retry and the
# unknown->off transition keep working after the refactor.
$script:SebCompression = 'unknown'
$queue = New-Object System.Collections.Queue
$queue.Enqueue({ throw 'Backup compression is not supported on this edition' })
$queue.Enqueue({ 0 })
$conn = New-SebFakeConn -Behaviours $queue
Invoke-SebBackupDatabase -Connection $conn -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak'
Assert ($conn.Added -eq 1) 'fallback path still subscribes once'
Assert ($conn.Removed -eq 1) "fallback path still unsubscribes once (removed=$($conn.Removed))"
Assert ($conn.Execs -eq 2) "the compressed attempt actually fell back to an uncompressed retry (execs=$($conn.Execs))"
Assert ($script:SebCompression -eq 'off') 'a recognised compression failure flips compression to off'

# Rethrow path 1: compression already off, so an error is not a compression signal and
# propagates. That exception used to skip the remove.
$script:SebCompression = 'off'
$queue = New-Object System.Collections.Queue
$queue.Enqueue({ throw 'Write on backup device failed' })
$conn = New-SebFakeConn -Behaviours $queue
$threw = $false
try { Invoke-SebBackupDatabase -Connection $conn -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak' } catch { $threw = $true }
Assert $threw 'an error with compression already off still propagates to the caller'
Assert ($conn.Added -eq 1) 'the already-off rethrow path subscribes once'
Assert ($conn.Removed -eq 1) "the already-off rethrow path UNSUBSCRIBES once even though it throws (removed=$($conn.Removed))"

# Rethrow path 2: an unrecognised error while compression is on is not a compression
# signal either, so it also propagates - and must not leak the handler.
$script:SebCompression = 'on'
$queue = New-Object System.Collections.Queue
$queue.Enqueue({ throw 'some unrelated backup failure' })
$conn = New-SebFakeConn -Behaviours $queue
$threw = $false
try { Invoke-SebBackupDatabase -Connection $conn -Database 'APPDB' -TargetFile 'D:\stg\APPDB.bak' } catch { $threw = $true }
Assert $threw 'an unrecognised error still propagates'
Assert ($conn.Added -eq 1) 'the unrecognised-error path subscribes once'
Assert ($conn.Removed -eq 1) "the unrecognised-error path UNSUBSCRIBES once (removed=$($conn.Removed))"

# The seam in isolation: add/remove are paired around the body whether it returns a
# value, returns early, or throws. A fake connection counts the calls; the throw case
# also proves the exception is not swallowed.
function New-SebPairCounter {
  $x = [pscustomobject]@{ Added = 0; Removed = 0 }
  $x | Add-Member -MemberType ScriptMethod -Name add_InfoMessage -Value { param($h) $this.Added++ }
  $x | Add-Member -MemberType ScriptMethod -Name remove_InfoMessage -Value { param($h) $this.Removed++ }
  return $x
}
$pc = New-SebPairCounter
Invoke-SebWithInfoHandler -Connection $pc -Handler $null -Body { 'ok' } | Out-Null
Assert ($pc.Added -eq 1 -and $pc.Removed -eq 1) "the seam pairs add/remove around a body that completes normally (added=$($pc.Added) removed=$($pc.Removed))"

$pc = New-SebPairCounter
Invoke-SebWithInfoHandler -Connection $pc -Handler $null -Body { return }
Assert ($pc.Added -eq 1 -and $pc.Removed -eq 1) "the seam pairs add/remove around a body that returns early (added=$($pc.Added) removed=$($pc.Removed))"

$pc = New-SebPairCounter
$threw = $false
try { Invoke-SebWithInfoHandler -Connection $pc -Handler $null -Body { throw 'boom' } } catch { $threw = $true }
Assert ($threw -and $pc.Added -eq 1 -and $pc.Removed -eq 1) "the seam unsubscribes and rethrows when the body throws (threw=$threw added=$($pc.Added) removed=$($pc.Removed))"

$script:SebCompression = $savedCompression

# ---- B1. chain-safe retention never strands a needed segment ------------------------
function New-Seg([string]$n, [datetime]$t, [decimal]$first, [decimal]$last) {
  return [pscustomobject]@{ Name = $n; Timestamp = $t; FirstLSN = $first; LastLSN = $last }
}
$nowB = [datetime]'2026-09-04 12:00:00'
# One full today + three logs after it. Horizon 7 days keeps everything.
$fullsB = @( (New-Seg 'F-today' $nowB 1000 1000) )
$logsB  = @(
  (New-Seg 'L1' $nowB.AddMinutes(15) 1000 1100),
  (New-Seg 'L2' $nowB.AddMinutes(30) 1100 1200),
  (New-Seg 'L3' $nowB.AddMinutes(45) 1200 1300)
)
$planB = Get-SebChainRetentionPlan -Fulls $fullsB -Diffs @() -Logs $logsB -Now $nowB -DailyKeepDays 7
Assert ($planB.FullDelete.Count -eq 0 -and $planB.LogDelete.Count -eq 0) 'a single in-horizon chain prunes nothing'

# Add an OLD full (10 days) with its own two logs, all before the retained full's LSN.
$fullsB2 = $fullsB + @( (New-Seg 'F-old' $nowB.AddDays(-10) 10 10) )
$diffsB2 = @( (New-Seg 'Dold' $nowB.AddDays(-10).AddMinutes(20) 10 25) )
$logsB2  = $logsB + @(
  (New-Seg 'Lold1' $nowB.AddDays(-10).AddMinutes(15) 10 20),
  (New-Seg 'Lold2' $nowB.AddDays(-10).AddMinutes(30) 20 30),
  (New-Seg 'L-boundary' $nowB.AddMinutes(1) 990 1000)
)
$planB2 = Get-SebChainRetentionPlan -Fulls $fullsB2 -Diffs $diffsB2 -Logs $logsB2 -Now $nowB -DailyKeepDays 7
Assert ($planB2.FullDelete -contains 'F-old') 'the out-of-horizon full is pruned (positive control: pruning does happen)'
Assert ($planB2.LogDelete -contains 'Lold1' -and $planB2.LogDelete -contains 'Lold2') 'logs belonging only to the pruned full are pruned'
Assert ($planB2.FullDelete -notcontains 'F-today') 'the retained full is never pruned'
Assert ($planB2.LogDelete -notcontains 'L2') 'a log needed to roll the retained full forward is never pruned'
Assert ($planB2.DiffDelete -contains 'Dold') 'a diff belonging only to the pruned full is pruned'
Assert ($planB2.LogDelete -notcontains 'L-boundary') 'a log ending exactly at the anchor LSN still reaches it and must be kept'

# Safety: if the ONLY full is out of horizon, it is still kept - deleting it would
# leave nothing to restore from.
$planB3 = Get-SebChainRetentionPlan -Fulls @((New-Seg 'F-lonely' $nowB.AddDays(-30) 5 5)) -Diffs @() -Logs @() -Now $nowB -DailyKeepDays 7
Assert ($planB3.FullDelete.Count -eq 0) 'the last surviving full is kept even past the horizon (never leave zero fulls)'

# Empty inputs are safe.
$planB4 = Get-SebChainRetentionPlan -Fulls @() -Diffs @() -Logs @() -Now $nowB -DailyKeepDays 7
Assert ($planB4.FullDelete.Count -eq 0 -and $planB4.DiffDelete.Count -eq 0 -and $planB4.LogDelete.Count -eq 0) 'empty folders prune nothing and do not error'

# ---- C1. the point-in-time restore planner -----------------------------------------
function New-Cat([string]$kind, [string]$file, [decimal]$first, [decimal]$last, [decimal]$dbb, [decimal]$chk, [datetime]$finish) {
  return [pscustomobject]@{ Kind = $kind; File = $file; FirstLSN = $first; LastLSN = $last; DatabaseBackupLSN = $dbb; CheckpointLSN = $chk; Finish = $finish }
}
$b = [datetime]'2026-09-04 08:00:00'
$cat = @(
  # The full's CheckpointLSN (105) deliberately differs from its FirstLSN (100) - a
  # database taking writes during the full ends its checkpoint after the backup
  # started. The diff below records DatabaseBackupLSN = 105, so the match only works
  # if the planner keys off CheckpointLSN rather than FirstLSN.
  (New-Cat 'full' 'F.bak' 100 100 0   105 $b),
  (New-Cat 'diff' 'D.dif' 150 150 105 0   $b.AddHours(2)),
  (New-Cat 'log'  'L1.trn' 100 160 0  0   $b.AddHours(1)),
  (New-Cat 'log'  'L2.trn' 160 220 0  0   $b.AddHours(3)),
  (New-Cat 'log'  'L3.trn' 220 280 0  0   $b.AddHours(5))
)
# Target at 02:30 -> full, then the diff (finished 02:00, based on the full), then the
# log that spans 02:30 (L2) with STOPAT.
$p = Get-SebRestorePlan -Catalogue $cat -StopAt ($b.AddHours(2).AddMinutes(30))
Assert (-not $p.Error) 'a target inside the chain plans without error'
Assert ($p.Steps[0].File -eq 'F.bak' -and $p.Steps[0].Kind -eq 'full') 'the plan starts with the newest full at or before the target'
Assert (@($p.Steps | Where-Object { $_.Kind -eq 'diff' }).Count -eq 1) 'the differential based on that full is included'
$last = $p.Steps[$p.Steps.Count - 1]
Assert ($last.Kind -eq 'log' -and $last.File -eq 'L2.trn') 'the final step is the log that spans the target'
Assert ($last.StopAt -eq ($b.AddHours(2).AddMinutes(30))) 'the final log carries STOPAT = the target'
Assert ($last.Recovery -eq $true) 'the final step recovers the database'
Assert (@($p.Steps | Where-Object { $_.Recovery -eq $true }).Count -eq 1) 'exactly one step recovers (all prior are NORECOVERY)'
Assert (@($p.Steps | Where-Object { $_.File -eq 'L3.trn' }).Count -eq 0) 'a log entirely after the target is not restored'

# Target before the earliest full -> a clear error, not a broken plan.
$pe = Get-SebRestorePlan -Catalogue $cat -StopAt ($b.AddHours(-1))
Assert ($pe.Error -match 'earliest') 'a target before the first full is a bounded-range error'

# Target after the newest log -> bounded error naming the latest recoverable time.
$pl = Get-SebRestorePlan -Catalogue $cat -StopAt ($b.AddHours(9))
Assert ($pl.Error -match 'newest|latest') 'a target after the last log is a bounded-range error'

# When a differential is the newest usable backup and no log extends past it, the
# latest-recoverable time in the error must reflect the DIFF's finish, not the full's -
# reporting the full's time here would understate how much is actually recoverable.
$catNoLog = @(
  (New-Cat 'full' 'F.bak' 100 100 0   105 $b),
  (New-Cat 'diff' 'D.dif' 150 150 105 0   $b.AddHours(2))
)
$pnl = Get-SebRestorePlan -Catalogue $catNoLog -StopAt ($b.AddHours(2).AddMinutes(30))
Assert ($pnl.Error -match 'latest recoverable: 2026-09-04 10:00:00') 'the latest-recoverable time reflects the newest diff when no log extends past it'

# A gap in the log chain (missing 160->220) is detected, not silently skipped.
$catGap = @(
  (New-Cat 'full' 'F.bak' 100 100 0 105 $b),
  (New-Cat 'log'  'L1.trn' 100 160 0 0 $b.AddHours(1)),
  (New-Cat 'log'  'L3.trn' 220 280 0 0 $b.AddHours(5))
)
$pg = Get-SebRestorePlan -Catalogue $catGap -StopAt ($b.AddHours(5))
Assert ($pg.Error -match 'gap|chain') 'a break in the LSN chain is reported as a gap'

# ---- C2. header facts map DBNull-safely and carry CheckpointLSN ----------------------
$fakeRow = [pscustomobject]@{ FirstLSN = [decimal]1000; LastLSN = [decimal]1200; DatabaseBackupLSN = [decimal]0; CheckpointLSN = [decimal]1100; BackupFinishDate = [datetime]'2026-09-04 08:00:00' }
$hf = Get-SebHeaderFactsFromRow -Row $fakeRow -File 'X.bak' -Kind 'full'
Assert ($hf.Kind -eq 'full' -and $hf.File -eq 'X.bak') 'header facts carry the kind and file'
Assert ($hf.FirstLSN -eq 1000 -and $hf.LastLSN -eq 1200) 'first/last LSN are mapped as decimals'
Assert ($hf.CheckpointLSN -eq 1100 -and $hf.CheckpointLSN -ne $hf.FirstLSN) 'CheckpointLSN is mapped and is distinct from FirstLSN (the field a diff matches on)'
Assert ($hf.Finish -eq ([datetime]'2026-09-04 08:00:00')) 'the backup finish time is mapped'

# A NULL header column arrives as DBNull; it must map to 0, not throw a cast error
# (the suite header warns: NULL from SQL is DBNull, and [decimal]DBNull throws).
$nullRow = [pscustomobject]@{ FirstLSN = [System.DBNull]::Value; LastLSN = [decimal]5; DatabaseBackupLSN = [decimal]0; CheckpointLSN = [decimal]0; BackupFinishDate = [datetime]'2026-09-04 09:00:00' }
$hn = Get-SebHeaderFactsFromRow -Row $nullRow -File 'Y.trn' -Kind 'log'
Assert ($hn.FirstLSN -eq 0) 'a DBNull LSN maps to 0, not a thrown cast'
Assert ($null -eq (Get-SebHeaderFactsFromRow -Row $null -File 'Z.bak' -Kind 'full')) 'a null row yields null facts'

# A NULL finish date cannot be placed on the restore timeline - [datetime]$null throws
# (unlike [decimal]$null, which is 0), so this must be skipped, not crash the cast.
$noFinishRow = [pscustomobject]@{ FirstLSN=[decimal]1; LastLSN=[decimal]2; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]3; BackupFinishDate=[System.DBNull]::Value }
Assert ($null -eq (Get-SebHeaderFactsFromRow -Row $noFinishRow -File 'bad.bak' -Kind 'full')) 'a header with no finish time is skipped (unusable), not a thrown datetime cast'

Assert ((Get-Command Get-SebRestoreHeaderFacts -ErrorAction SilentlyContinue) -ne $null) 'Get-SebRestoreHeaderFacts is defined'
Assert ((Get-Command Get-SebPointCatalogue -ErrorAction SilentlyContinue) -ne $null) 'Get-SebPointCatalogue is defined'

# Get-SebRestoreHeaderFacts must honour Invoke-SebSqlTable's unary-comma contract
# (rows returned AS ONE object). A double-@() wrap made 0 rows look like 1 and N rows
# crash the cast; shadow the SQL call to prove 0/1/N are handled. Restore it after.
$realInvoke = ${function:Invoke-SebSqlTable}
try {
  function Invoke-SebSqlTable { param($Connection, [string]$Sql, [int]$TimeoutSec = 60) return , @($script:SebFakeRows) }
  $script:SebFakeRows = @()
  Assert ($null -eq (Get-SebRestoreHeaderFacts -Connection 'x' -File 'e.bak' -Kind 'full')) 'zero header rows yields null (the double-wrap had made it look like one row)'
  $script:SebFakeRows = @([pscustomobject]@{ FirstLSN=[decimal]1; LastLSN=[decimal]2; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]3; BackupFinishDate=[datetime]'2026-09-04 08:00:00' })
  $one = Get-SebRestoreHeaderFacts -Connection 'x' -File 'e.bak' -Kind 'full'
  Assert ($one.CheckpointLSN -eq 3 -and $one.File -eq 'e.bak' -and $one.Kind -eq 'full') 'one header row maps to facts'
  $script:SebFakeRows = @(
    [pscustomobject]@{ FirstLSN=[decimal]1; LastLSN=[decimal]2; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]3; BackupFinishDate=[datetime]'2026-09-04 08:00:00' },
    [pscustomobject]@{ FirstLSN=[decimal]9; LastLSN=[decimal]9; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]9; BackupFinishDate=[datetime]'2026-09-04 09:00:00' }
  )
  $multi = Get-SebRestoreHeaderFacts -Connection 'x' -File 'e.bak' -Kind 'full'
  Assert ($multi.CheckpointLSN -eq 3) 'multiple header rows use the first backup set without a cast crash'
}
finally { ${function:Invoke-SebSqlTable} = $realInvoke; $script:SebFakeRows = $null }

# ---- C3. per-step RESTORE SQL builder ----------------------------------------------
$sFull = [pscustomobject]@{ Kind='full'; File='D:\s\F.bak'; Recovery=$false; StopAt=$null }
$sqlF = Get-SebRestoreStepSql -Step $sFull -RestoreAs 'RestoreDemo' -Replace $true -MoveClauses @("MOVE 'd' TO 'X'", "MOVE 'l' TO 'Y'")
Assert ($sqlF -match 'RESTORE DATABASE \[RestoreDemo\] FROM DISK') 'a full step is RESTORE DATABASE into the target name'
Assert ($sqlF -match 'NORECOVERY') 'a full step restores WITH NORECOVERY'
Assert ($sqlF -match 'REPLACE') 'a full step restores WITH REPLACE only when replace is requested'
Assert ($sqlF -match "MOVE 'd' TO 'X'" -and $sqlF -match "MOVE 'l' TO 'Y'") 'a full step carries the MOVE clauses that relocate its files'
Assert ((Get-SebRestoreStepSql -Step $sFull -RestoreAs 'RestoreDemo') -notmatch 'REPLACE') 'a full step omits REPLACE by default (no silent overwrite)'

$sDiff = [pscustomobject]@{ Kind='diff'; File='D:\s\D.dif'; Recovery=$false; StopAt=$null }
$sqlD = Get-SebRestoreStepSql -Step $sDiff -RestoreAs 'RestoreDemo'
Assert ($sqlD -match 'RESTORE DATABASE \[RestoreDemo\] FROM DISK') 'a diff step is RESTORE DATABASE'
Assert ($sqlD -match 'NORECOVERY') 'a diff step restores WITH NORECOVERY'

$sLog = [pscustomobject]@{ Kind='log'; File='D:\s\L.trn'; Recovery=$false; StopAt=$null }
$sqlL = Get-SebRestoreStepSql -Step $sLog -RestoreAs 'RestoreDemo'
Assert ($sqlL -match 'RESTORE LOG \[RestoreDemo\] FROM DISK') 'a non-final log step is RESTORE LOG'
Assert ($sqlL -match 'NORECOVERY') 'a non-final log step is WITH NORECOVERY'

$sLogR = [pscustomobject]@{ Kind='log'; File='D:\s\L2.trn'; Recovery=$true; StopAt=[datetime]'2026-09-04 10:30:00' }
$sqlLR = Get-SebRestoreStepSql -Step $sLogR -RestoreAs 'RestoreDemo'
Assert ($sqlLR -match "STOPAT = N'2026-09-04T10:30:00'") 'the final log step carries STOPAT = the target time (ISO 8601)'
Assert ($sqlLR -match 'RECOVERY' -and $sqlLR -notmatch 'NORECOVERY') 'the final log step recovers the database'

Assert ((Get-Command Invoke-SebRestoreToPoint -ErrorAction SilentlyContinue) -ne $null) 'Invoke-SebRestoreToPoint is defined'

# ---- D1a. a data pass takes a full when one is due, otherwise a differential --------
Assert ((Get-SebBackupKindDue -HoursSinceFull 30 -FullEveryHours 24) -eq 'full') 'no recent full -> take a full'
Assert ((Get-SebBackupKindDue -HoursSinceFull 3  -FullEveryHours 24) -eq 'diff') 'a recent full -> take a differential'
Assert ((Get-SebBackupKindDue -HoursSinceFull ([double]::PositiveInfinity) -FullEveryHours 24) -eq 'full') 'a database that has never had a full -> take a full'
Assert ((Get-SebBackupKindDue -HoursSinceFull 24 -FullEveryHours 24) -eq 'full') 'exactly at the interval -> a full is due'
Assert ((Get-Command Invoke-SebBackupLogPass -ErrorAction SilentlyContinue) -ne $null) 'Invoke-SebBackupLogPass is defined'

# ---- D1a code-review fixes: -BackupLog honours the same knobs -Run does -------------
# A live SQL seam for this pass is tracked separately, so these stay structural: they
# guard the parameter surface the dispatch now depends on, without driving the pass.
$logPassParams = (Get-Command Invoke-SebBackupLogPass).Parameters
Assert ($logPassParams.ContainsKey('OnlyDatabase')) 'Invoke-SebBackupLogPass accepts -OnlyDatabase, mirroring Invoke-SebPass'
Assert ($logPassParams.ContainsKey('NoHash')) 'Invoke-SebBackupLogPass accepts -NoHash, mirroring Copy-SebVerified callers'

# ---- D1b. RecoveryMode=Full enrolls + takes full/diff; RecoveryMode=Simple is untouched --
# The enrollment/kind wiring inside Invoke-SebPass needs a live SQL connection to drive
# end to end (that is Phase E's job). What a pure assert CAN pin here is the two things
# Simple-mode backward compatibility actually rests on.
Assert ((Get-Command Invoke-SebPass -ErrorAction SilentlyContinue) -ne $null) 'Invoke-SebPass is defined and the file still parses with the D1b changes in it'

# Every existing install's config.json has no RecoveryMode key at all. Read-SebConfig
# hands back a plain PSCustomObject, and PowerShell reads a missing property on one of
# those as $null rather than throwing - so the [string]$Config.RecoveryMode -eq 'Full'
# test Invoke-SebPass uses reads a config with no such key as Simple, not as a crash.
Assert (([string]([pscustomobject]@{}).RecoveryMode -eq 'Full') -eq $false) 'a config with no RecoveryMode property (every existing install) reads as Simple, not Full'
Assert (([string]([pscustomobject]@{ RecoveryMode = 'Full' }).RecoveryMode -eq 'Full') -eq $true) 'a config with RecoveryMode = Full is detected as Full mode'

# The Simple branch now sits behind "if ($isFullMode) {...} else {...}" instead of running
# unconditionally, but it still names its file exactly as before: no -Extension argument
# and -Extension 'bak' must be the same string, since Simple mode never sets $kind to 'diff'.
$d1bStamp = [datetime]'2026-09-04 12:00:00'
Assert ((Get-SebFileName -Database 'APPDB' -Stamp $d1bStamp) -eq (Get-SebFileName -Database 'APPDB' -Stamp $d1bStamp -Extension 'bak')) `
  'RecoveryMode=Simple computes the same file name as today (no-Extension == -Extension bak)'

# Get-SebHoursSinceNewestFull: the age rule the per-database loop now calls instead of
# inlining, so it can be pinned without a SQL connection.
$nowHS = [datetime]'2026-09-05 12:00:00'
Assert ((Get-SebHoursSinceNewestFull -Facts @() -Now $nowHS) -eq [double]::PositiveInfinity) 'no fulls -> infinite age (forces a full)'
$hsFacts = @(
  [pscustomobject]@{ Name='X_20260905-000000.bak'; Timestamp=[datetime]'2026-09-05 00:00:00' },
  [pscustomobject]@{ Name='X_20260905-060000.bak'; Timestamp=[datetime]'2026-09-05 06:00:00' },
  [pscustomobject]@{ Name='X_20260905-030000.trn'; Timestamp=[datetime]'2026-09-05 03:00:00' }
)
Assert ((Get-SebHoursSinceNewestFull -Facts $hsFacts -Now $nowHS) -eq 6) 'age is from the newest .bak (6h), ignoring .trn'
$hsZip = @(
  [pscustomobject]@{ Name='X_20260905-000000.bak'; Timestamp=[datetime]'2026-09-05 00:00:00' },
  [pscustomobject]@{ Name='X_20260905-080000.bak.zip'; Timestamp=[datetime]'2026-09-05 08:00:00' },
  [pscustomobject]@{ Name='X_20260905-030000.trn.zip'; Timestamp=[datetime]'2026-09-05 03:00:00' }
)
Assert ((Get-SebHoursSinceNewestFull -Facts $hsZip -Now ([datetime]'2026-09-05 12:00:00')) -eq 4) 'a compressed full (.bak.zip) counts as a full (4h), and a .trn.zip is not a full'

# ---- D1c. catalogue entries map to chain-retention facts, split by kind --------------
$catD = @(
  [pscustomobject]@{ Kind='full'; File='C:\s\host\INST\db\hourly\db_20260905-000000.bak'; FirstLSN=[decimal]100; LastLSN=[decimal]100; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]100; Finish=[datetime]'2026-09-05 00:00:00' },
  [pscustomobject]@{ Kind='diff'; File='C:\s\host\INST\db\diff\db_20260905-060000.dif'; FirstLSN=[decimal]150; LastLSN=[decimal]150; DatabaseBackupLSN=[decimal]100; CheckpointLSN=[decimal]0; Finish=[datetime]'2026-09-05 06:00:00' },
  [pscustomobject]@{ Kind='log'; File='C:\s\host\INST\db\log\db_20260905-001500.trn'; FirstLSN=[decimal]100; LastLSN=[decimal]160; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]0; Finish=[datetime]'2026-09-05 00:15:00' }
)
$cf = Get-SebChainFactsFromCatalogue -Catalogue $catD
Assert ($cf.Fulls.Count -eq 1 -and $cf.Diffs.Count -eq 1 -and $cf.Logs.Count -eq 1) 'catalogue is split into fulls/diffs/logs by kind'
Assert ($cf.Fulls[0].Name -eq 'db_20260905-000000.bak') 'a fact Name is the file leaf, not the full path'
Assert ($cf.Fulls[0].Timestamp -eq ([datetime]'2026-09-05 00:00:00')) 'a fact Timestamp is the backup Finish time'
Assert ($cf.Logs[0].LastLSN -eq 160 -and $cf.Fulls[0].FirstLSN -eq 100) 'LSNs carry through to the facts'
# The mapped facts drive the real retention planner end to end (positive control below).
$rp = Get-SebChainRetentionPlan -Fulls $cf.Fulls -Diffs $cf.Diffs -Logs $cf.Logs -Now ([datetime]'2026-09-05 12:00:00') -DailyKeepDays 7
Assert ($rp.FullDelete.Count -eq 0 -and $rp.LogDelete.Count -eq 0) 'an in-horizon chain from a catalogue prunes nothing'
$catOld = $catD + @([pscustomobject]@{ Kind='full'; File='C:\s\h\I\db\hourly\db_20260820-000000.bak'; FirstLSN=[decimal]5; LastLSN=[decimal]5; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]5; Finish=[datetime]'2026-08-20 00:00:00' })
$cfOld = Get-SebChainFactsFromCatalogue -Catalogue $catOld
$rpOld = Get-SebChainRetentionPlan -Fulls $cfOld.Fulls -Diffs $cfOld.Diffs -Logs $cfOld.Logs -Now ([datetime]'2026-09-05 12:00:00') -DailyKeepDays 7
Assert ($rpOld.FullDelete -contains 'db_20260820-000000.bak') 'a full older than the horizon is pruned (positive control)'

# ---- D1d. -BackupLog copy-resilience: a share outage drains on the next run ----------
# The transaction-log pass now carries the same Pending/state resilience the data pass has:
# a .trn (or its anchoring full) whose share copy fails is recorded, kept in staging, and
# copied on the next run instead of being orphaned. BACKUP LOG truncates the chain on
# success, so an orphaned .trn is a permanent point-in-time gap - this is what prevents it.
# Mirrors Invoke-SebSelfTest's "share is unreachable" pass, but as a pure unit (no SQL):
# Sync-SebPending is the drain both passes run, exercised here against real files.
$d1dRoot = Join-Path $env:TEMP ('seb-d1d-' + [Guid]::NewGuid().ToString('N'))
try {
  $d1dStage = Join-Path $d1dRoot 'staging'
  $d1dShare = Join-Path $d1dRoot 'share'
  [void](New-Item -ItemType Directory -Force -Path $d1dStage)
  [void](New-Item -ItemType Directory -Force -Path $d1dShare)
  # A blocker FILE where the share root should be: any copy/mkdir under it fails - the same
  # stand-in Invoke-SebSelfTest uses for an unreachable share.
  $d1dBlocker = Join-Path $d1dRoot 'not-a-directory.txt'
  Set-Content -LiteralPath $d1dBlocker -Value 'stands in for an unreachable share' -Encoding ASCII
  $d1dShareDown = Join-Path $d1dBlocker 'share'

  # A taken-and-truncated .trn sitting in staging, waiting to reach the share's log/ folder.
  $trnName = Get-SebFileName -Database 'APPDB' -Stamp ([datetime]'2026-09-05 03:15:00') -Extension 'trn'
  $trnStaged = Join-Path $d1dStage $trnName
  Set-Content -LiteralPath $trnStaged -Value 'transaction-log-backup-bytes' -Encoding ASCII

  $destDown = Join-Path (Get-SebBackupPath -Root $d1dShareDown -HostName 'HOST' -InstanceLabel 'INST' -Database 'APPDB' -Kind 'log') $trnName
  $pendingDown = @([pscustomobject]@{ Staged = $trnStaged; Dest = $destDown; Database = 'APPDB'; Kind = 'log' })

  # Run 1 - the share is down: the copy fails, the entry stays pending, the .trn is kept.
  $still1 = @(Sync-SebPending -Pending $pendingDown -StagingPath $d1dStage -SharePath $d1dShareDown)
  Assert ($still1.Count -eq 1) 'a log copy the share refused stays pending for the next run'
  Assert ([string]$still1[0].Staged -eq $trnStaged) 'the pending entry still names the staged .trn'
  Assert (Test-Path -LiteralPath $trnStaged) 'the truncated .trn is held in staging, not lost, while the share is down'

  # Run 2 - the share is back: re-point the same staged file at the real share; it drains.
  $destUp = Join-Path (Get-SebBackupPath -Root $d1dShare -HostName 'HOST' -InstanceLabel 'INST' -Database 'APPDB' -Kind 'log') $trnName
  $pendingUp = @([pscustomobject]@{ Staged = $trnStaged; Dest = $destUp; Database = 'APPDB'; Kind = 'log' })
  $still2 = @(Sync-SebPending -Pending $pendingUp -StagingPath $d1dStage -SharePath $d1dShare)
  Assert ($still2.Count -eq 0) 'when the share returns the pending log copy drains and nothing stays pending'
  Assert (Test-Path -LiteralPath $destUp) 'the .trn recovered onto the share log/ folder on the next run'
  Assert ((Get-FileHash -LiteralPath $destUp).Hash -eq (Get-FileHash -LiteralPath $trnStaged).Hash) 'the recovered copy is byte-for-byte the staged .trn'

  # The write-anywhere guard: a pending entry aimed outside the share is refused, not
  # honoured and not retried - a writable state file must not become "copy anywhere as SYSTEM".
  $evil = @([pscustomobject]@{ Staged = $trnStaged; Dest = 'C:\Windows\System32\seb-evil.trn'; Database = 'APPDB'; Kind = 'log' })
  $stillEvil = @(Sync-SebPending -Pending $evil -StagingPath $d1dStage -SharePath $d1dShare)
  Assert ($stillEvil.Count -eq 0 -and -not (Test-Path 'C:\Windows\System32\seb-evil.trn')) 'a pending copy aimed outside the share is refused, not written and not retried'

  # Save-SebCopyOrPend is the record-on-failure half the pass uses for each anchor and log
  # copy: a copy the share accepts is verified and its staged file cleaned up; a copy the
  # share refuses is recorded as a Pending entry and the staged file is kept for the drain.
  $cp = New-Object System.Collections.ArrayList
  $okName = Get-SebFileName -Database 'APPDB' -Stamp ([datetime]'2026-09-05 04:00:00') -Extension 'trn'
  $okStaged = Join-Path $d1dStage $okName; Set-Content -LiteralPath $okStaged -Value 'log-bytes' -Encoding ASCII
  $okDest = Join-Path (Get-SebBackupPath -Root $d1dShare -HostName 'HOST' -InstanceLabel 'INST' -Database 'APPDB' -Kind 'log') $okName
  Save-SebCopyOrPend -Staged $okStaged -Dest $okDest -Database 'APPDB' -Kind 'log' -PendingList $cp -NoHash
  Assert ($cp.Count -eq 0) 'a copy the share accepts adds nothing to the pending list'
  Assert ((Test-Path -LiteralPath $okDest) -and -not (Test-Path -LiteralPath $okStaged)) 'an accepted copy lands on the share and its staged file is cleaned up'

  $badName = Get-SebFileName -Database 'APPDB' -Stamp ([datetime]'2026-09-05 05:00:00') -Extension 'trn'
  $badStaged = Join-Path $d1dStage $badName; Set-Content -LiteralPath $badStaged -Value 'log-bytes' -Encoding ASCII
  $badDest = Join-Path (Get-SebBackupPath -Root $d1dShareDown -HostName 'HOST' -InstanceLabel 'INST' -Database 'APPDB' -Kind 'log') $badName
  Save-SebCopyOrPend -Staged $badStaged -Dest $badDest -Database 'APPDB' -Kind 'log' -PendingList $cp -NoHash
  Assert ($cp.Count -eq 1 -and [string]$cp[0].Dest -eq $badDest) 'a copy the share refuses is recorded as a pending entry'
  Assert (Test-Path -LiteralPath $badStaged) 'a refused copy keeps its .trn staged for the next run (BACKUP LOG already truncated the chain)'
}
finally {
  Remove-Item -LiteralPath $d1dRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# The dispatch maps the log pass tally to an exit code exactly as -Run's data pass does:
# a copy still pending is partial (1), not success - a share down for a week must not keep
# reporting 0. Nothing FULL-recovery this cycle is still ok (0); every attempt failing is 2.
Assert ((Get-SebLogPassExitCode -Succeeded 2 -Failed 0 -Pending 0) -eq 0) 'all logs copied, nothing pending -> ok (0)'
Assert ((Get-SebLogPassExitCode -Succeeded 0 -Failed 0 -Pending 0) -eq 0) 'nothing was FULL-recovery this cycle -> still ok (0)'
Assert ((Get-SebLogPassExitCode -Succeeded 2 -Failed 0 -Pending 1) -eq 1) 'a log taken but not yet on the share -> partial (1), not success'
Assert ((Get-SebLogPassExitCode -Succeeded 1 -Failed 1 -Pending 0) -eq 1) 'one database failed alongside a success -> partial (1)'
Assert ((Get-SebLogPassExitCode -Succeeded 0 -Failed 2 -Pending 0) -eq 2) 'every attempted database failed -> hard failure (2)'

# ---- D2. the log task name derives from the base task name --------------------------
Assert ((Get-SebLogTaskName -Base 'SqlExpressBackup') -eq 'SqlExpressBackup-Log') 'the log task is the base task name plus -Log'
Assert ((Get-SebLogTaskName -Base 'X') -eq 'X-Log') 'the -Log suffix is appended to whatever the base name is'

# ---- D3. the log-growth probe warns only on a LOG_BACKUP wait past the threshold ----
Assert (Get-SebLogGrowthWarning -Wait 'LOG_BACKUP' -UsedPct 85 -ThresholdPct 70) 'a LOG_BACKUP wait over threshold warns'
Assert (-not (Get-SebLogGrowthWarning -Wait 'LOG_BACKUP' -UsedPct 40 -ThresholdPct 70)) 'a LOG_BACKUP wait under threshold does not warn'
Assert (-not (Get-SebLogGrowthWarning -Wait 'NOTHING' -UsedPct 95 -ThresholdPct 70)) 'a full log NOT waiting on a backup is a different problem, not our warning'
Assert (Get-SebLogGrowthWarning -Wait 'LOG_BACKUP' -UsedPct 70 -ThresholdPct 70) 'exactly at the threshold warns'

# ---- D3b-2. log-space lookup feeds the growth warning -------------------------------
$lsRows = @(
  [pscustomobject]@{ 'Database Name' = 'APPDB'; 'Log Size (MB)' = 100.0; 'Log Space Used (%)' = 85.0; 'Status' = 0 },
  [pscustomobject]@{ 'Database Name' = 'Other'; 'Log Size (MB)' = 50.0;  'Log Space Used (%)' = 10.0; 'Status' = 0 }
)
Assert ((Get-SebLogSpaceUsedPct -Rows $lsRows -Database 'APPDB') -eq 85.0) 'the log %-used is pulled for the named database'
Assert ((Get-SebLogSpaceUsedPct -Rows $lsRows -Database 'Missing') -eq 0) 'a database absent from the row set reads 0% (no false warning)'
Assert ((Get-SebLogSpaceUsedPct -Rows @([pscustomobject]@{ 'Database Name' = 'X'; 'Log Space Used (%)' = [System.DBNull]::Value }) -Database 'X') -eq 0) 'a DBNull log %-used reads 0, not a thrown cast'
# Compose with the growth predicate: high used% on a LOG_BACKUP wait warns; low used% does not (positive control both ways).
Assert (Get-SebLogGrowthWarning -Wait 'LOG_BACKUP' -UsedPct (Get-SebLogSpaceUsedPct -Rows $lsRows -Database 'APPDB') -ThresholdPct 70) 'APPDB (85% on a LOG_BACKUP wait) warns'
Assert (-not (Get-SebLogGrowthWarning -Wait 'LOG_BACKUP' -UsedPct (Get-SebLogSpaceUsedPct -Rows $lsRows -Database 'Other') -ThresholdPct 70)) 'Other (10%) does not warn'

# ---- D3b-2b. the per-pass log-space lookup must take Invoke-SebSqlTable's result
# DIRECTLY. Invoke-SebSqlTable returns its rows AS ONE object (unary comma, "return , @"),
# so wrapping the call in @() double-wraps it into a 1-element array holding the whole
# row list; Get-SebLogSpaceUsedPct then iterates that single element, cannot match the
# per-database row, and reads 0 - so on any instance with MORE THAN ONE database the
# "log is N% full, waiting on a log backup" WARN went silently dead. Shadow the engine
# with its real comma-return (the same seam the restore-header guard above uses) and
# drive the lookup both ways over a multi-row result. Restore the real function after.
$realInvoke = ${function:Invoke-SebSqlTable}
try {
  function Invoke-SebSqlTable { param($Connection, [string]$Sql, [int]$TimeoutSec = 60) return , @($script:SebFakeRows) }
  $script:SebFakeRows = @(
    [pscustomobject]@{ 'Database Name' = 'APPDB'; 'Log Size (MB)' = 100.0; 'Log Space Used (%)' = 83.0; 'Status' = 0 },
    [pscustomobject]@{ 'Database Name' = 'Other'; 'Log Size (MB)' = 50.0;  'Log Space Used (%)' = 5.0;  'Status' = 0 }
  )
  $directRows = Invoke-SebSqlTable -Connection 'x' -Sql 'DBCC SQLPERF(LOGSPACE)'
  Assert ((Get-SebLogSpaceUsedPct -Rows $directRows -Database 'APPDB') -eq 83.0) 'direct assignment (as the call sites now do) reads the named db true used% (83) on a multi-db result'
  Assert ((Get-SebLogSpaceUsedPct -Rows $directRows -Database 'Nope') -eq 0) 'positive control: a db absent from those same real-engine rows reads 0 - the probe DOES distinguish a found row from a missing one'
  $wrappedRows = @(Invoke-SebSqlTable -Connection 'x' -Sql 'DBCC SQLPERF(LOGSPACE)')
  Assert ((Get-SebLogSpaceUsedPct -Rows $wrappedRows -Database 'APPDB') -eq 0) 'the @()-wrap double-wraps the comma-return so APPDB cannot be found and reads 0 (dead WARN) - this is the regression the direct assignment prevents'
}
finally { ${function:Invoke-SebSqlTable} = $realInvoke; $script:SebFakeRows = $null }

# ---- D3b-3. chain summary from folder facts -----------------------------------------
function New-CS([datetime]$t) { return [pscustomobject]@{ Timestamp = $t } }
$nowCS = [datetime]'2026-09-05 12:00:00'
$sumOk = Get-SebChainSummary -Fulls @((New-CS $nowCS.AddHours(-6)), (New-CS $nowCS.AddHours(-30))) -Diffs @() -Logs @((New-CS $nowCS.AddMinutes(-10)), (New-CS $nowCS.AddMinutes(-40))) -Now $nowCS
Assert ($sumOk.LastFull -eq $nowCS.AddHours(-6)) 'last full is the newest full'
Assert ($sumOk.LastLog -eq $nowCS.AddMinutes(-10)) 'last log is the newest log'
Assert ($sumOk.RpoMinutes -eq 10) 'RPO is minutes since the newest log'
Assert ($sumOk.Health -eq 'ok') 'a chain with a full and logs is ok'
$sumNoLog = Get-SebChainSummary -Fulls @((New-CS $nowCS.AddHours(-2))) -Diffs @() -Logs @() -Now $nowCS
Assert ($sumNoLog.Health -eq 'no logs yet' -and $sumNoLog.RpoMinutes -eq 120) 'a full with no logs reports no-logs-yet and RPO from the full'
$sumNone = Get-SebChainSummary -Fulls @() -Diffs @() -Logs @() -Now $nowCS
Assert ($sumNone.Health -eq 'no backups' -and $sumNone.RpoMinutes -eq -1) 'no backups at all is reported, RPO -1'
$sumOrphan = Get-SebChainSummary -Fulls @() -Diffs @() -Logs @((New-CS $nowCS.AddMinutes(-5))) -Now $nowCS
Assert ($sumOrphan.Health -eq 'no base full') 'logs without a base full is flagged'
$sumDiffOnly = Get-SebChainSummary -Fulls @() -Diffs @((New-CS $nowCS.AddHours(-3))) -Logs @() -Now $nowCS
Assert ($sumDiffOnly.Health -eq 'no base full') 'diffs present but no base full is flagged (not "no backups")'
Assert ($sumDiffOnly.LastDiff -eq $nowCS.AddHours(-3)) 'the last diff time is surfaced'

# ---- COMP-1. compress/expand round-trips a file byte-for-byte ----------------------
$tmpC = Join-Path $env:TEMP ('seb-comp-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpC -Force)
try {
  $plain = Join-Path $tmpC 'APPDB_20260905-090000.bak'
  $bytes = [byte[]](1..5000 | ForEach-Object { $_ % 256 })
  [System.IO.File]::WriteAllBytes($plain, $bytes)
  $zip = Join-Path $tmpC 'APPDB_20260905-090000.bak.zip'
  Compress-SebFile -Source $plain -Destination $zip
  Assert (Test-Path -LiteralPath $zip) 'Compress-SebFile writes the .zip'
  Assert ((Get-Item -LiteralPath $zip).Length -gt 0) 'the .zip is non-empty'
  $out = Join-Path $tmpC 'restored.bak'
  Expand-SebFile -Source $zip -Destination $out
  $a = (Get-FileHash -LiteralPath $plain -Algorithm SHA256).Hash
  $b = (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash
  Assert ($a -eq $b) 'Expand-SebFile restores byte-for-byte identical content'
}
finally { Remove-Item -LiteralPath $tmpC -Recurse -Force -ErrorAction SilentlyContinue }

# ---- COMP-2. .zip naming + stamp + folder facts ------------------------------------
Assert ((Get-SebCompressedName 'APPDB_20260905-090000.bak') -eq 'APPDB_20260905-090000.bak.zip') 'compressed name appends .zip'
Assert ((Get-SebSidecarName 'APPDB_20260905-090000.bak.zip') -eq 'APPDB_20260905-090000.bak.zip.meta.json') 'sidecar name appends .meta.json'
$fbZ = [datetime]'2000-01-01'
$stZ = [datetime]'2026-09-05 09:00:00'
Assert ((Get-SebStampFromName -Name 'APPDB_20260905-090000.bak.zip' -Fallback $fbZ) -eq $stZ) 'the stamp is read out of a .bak.zip name'
Assert ((Get-SebStampFromName -Name 'APPDB_20260905-090000.trn.zip' -Fallback $fbZ) -eq $stZ) 'the stamp is read out of a .trn.zip name'
Assert ((Get-SebStampFromName -Name 'APPDB_20260905-090000.bak' -Fallback $fbZ) -eq $stZ) 'a plain .bak stamp still parses (no regression)'
Assert ((Get-SebStampFromName -Name 'APPDB_20260905-090000.bak.zip.meta.json' -Fallback $fbZ) -eq $fbZ) 'a .meta.json sidecar is NOT a backup (falls back)'
$tmpF = Join-Path $env:TEMP ('seb-ff-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpF -Force)
try {
  Set-Content -LiteralPath (Join-Path $tmpF 'APPDB_20260905-090000.bak.zip') -Value 'x'
  Set-Content -LiteralPath (Join-Path $tmpF 'APPDB_20260905-090000.bak.zip.meta.json') -Value 'x'
  Set-Content -LiteralPath (Join-Path $tmpF 'APPDB_20260905-093000.bak') -Value 'x'
  $facts = @(Get-SebFolderFacts -Directory $tmpF)
  Assert ($facts.Count -eq 2) "folder facts count the .zip and the plain backup but NOT the sidecar (got $($facts.Count))"
  Assert (@($facts | Where-Object { $_.Name -like '*.meta.json' }).Count -eq 0) 'the .meta.json sidecar is excluded from folder facts'
}
finally { Remove-Item -LiteralPath $tmpF -Recurse -Force -ErrorAction SilentlyContinue }

# ---- COMP-3. Get-SebRestoreCatalogue (-RestoreList) recognises .bak.zip -----------
$rcRoot = Join-Path $env:TEMP ('seb-rc-' + [Guid]::NewGuid().ToString('N'))
$rcDir = Join-Path $rcRoot 'HOST1\INST1\APPDB\hourly'
[void](New-Item -ItemType Directory -Force -Path $rcDir)
try {
  Set-Content -LiteralPath (Join-Path $rcDir 'APPDB_20260905-090000.bak') -Value 'x'
  Set-Content -LiteralPath (Join-Path $rcDir 'APPDB2_20260905-100000.bak.zip') -Value 'x'
  $rcCat = @(Get-SebRestoreCatalogue -Root $rcRoot)
  Assert ($rcCat.Count -eq 2) "-RestoreList enumerates both the plain .bak and the .bak.zip (got $($rcCat.Count))"
  $rcZip = @($rcCat | Where-Object { $_.Path -like '*.bak.zip' })
  $rcPlain = @($rcCat | Where-Object { $_.Path -like '*.bak' -and $_.Path -notlike '*.bak.zip' })
  Assert ($rcZip.Count -eq 1) 'the compressed full (.bak.zip) is in the restore catalogue'
  Assert ($rcPlain.Count -eq 1) 'the plain full (.bak) is still in the restore catalogue (no regression)'
  Assert ($rcZip[0].Database -eq 'APPDB' -and $rcZip[0].Kind -eq 'hourly') 'the .bak.zip entry still gets its Database/Kind from the folder path'
}
finally { Remove-Item -LiteralPath $rcRoot -Recurse -Force -ErrorAction SilentlyContinue }

# ---- COMP-3b. sidecar carries LSN facts with full precision -------------------------
# NOTE: numbered "3b" rather than "3" - a prior review-gaps fix (414ed3e) already used
# the "COMP-3" label for Get-SebRestoreCatalogue's .bak.zip recognition, and the plan
# (docs/superpowers/plans/2026-09-05-backup-compression.md) reserves "COMP-4" for the
# next task's Get-SebFactsForFile selector. "3b" avoids colliding with either.
$bigLsn = [decimal]'1234567890123456789012'   # 22 digits - would lose precision as a JSON number
$facts0 = [pscustomobject]@{ Kind='full'; File='ignored'; FirstLSN=$bigLsn; LastLSN=([decimal]$bigLsn + 5); DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]777; Finish=[datetime]'2026-09-05 08:00:00' }
$json = Get-SebSidecarJson -Facts $facts0
Assert ($json -match '"FirstLSN"\s*:\s*"1234567890123456789012"') 'the sidecar stores LSNs as strings'
$back = Get-SebHeaderFactsFromSidecar -Json $json -File 'C:\s\APPDB.bak.zip' -Kind 'full'
Assert ($back.FirstLSN -eq $bigLsn) 'FirstLSN round-trips through the sidecar with full precision'
Assert ($back.LastLSN -eq ([decimal]$bigLsn + 5)) 'LastLSN round-trips'
Assert ($back.CheckpointLSN -eq 777) 'CheckpointLSN round-trips'
Assert ($back.File -eq 'C:\s\APPDB.bak.zip' -and $back.Kind -eq 'full') 'File and Kind come from the parameters (folder-derived), not the JSON'
Assert ($back.Finish -eq ([datetime]'2026-09-05 08:00:00')) 'Finish round-trips'

# ---- COMP-4. the catalogue reads a sidecar when one exists (no decompress) ----------
$factsS = [pscustomobject]@{ Kind='full'; File='x'; FirstLSN=[decimal]900; LastLSN=[decimal]900; DatabaseBackupLSN=[decimal]0; CheckpointLSN=[decimal]905; Finish=[datetime]'2026-09-05 07:00:00' }
$jsonS = Get-SebSidecarJson -Facts $factsS
$reader = { param($p) return $jsonS }   # pretend a sidecar exists with these facts
$f = Get-SebFactsForFile -Connection $null -File 'C:\s\APPDB_20260905-070000.bak.zip' -Kind 'full' -SidecarReader $reader
Assert ($f.CheckpointLSN -eq 905 -and $f.File -eq 'C:\s\APPDB_20260905-070000.bak.zip') 'a present sidecar supplies the facts (Connection never used)'
Assert ((Get-Command Get-SebFactsForFile).Parameters.ContainsKey('SidecarReader')) 'Get-SebFactsForFile exposes an injectable SidecarReader'
$readerNone = { param($p) return $null }  # no sidecar -> would fall through to HEADERONLY (Connection=$null so it would throw if reached)
$threw = $false
try { [void](Get-SebFactsForFile -Connection $null -File 'C:\s\APPDB.bak' -Kind 'full' -SidecarReader $readerNone) } catch { $threw = $true }
Assert $threw 'with no sidecar it falls through to RESTORE HEADERONLY (which needs a real connection)'

# ---- COMP-5. CompressBackups config flag rides the same rails as RecoveryMode -------
# Mirrors RecoveryMode's plumbing (PITR D3): a config predating this feature has no
# CompressBackups key at all, and that must read as off, not throw or default on. There
# is no centralized config-normalizer/coercion function in this engine (Read-SebConfig
# is a bare ConvertFrom-Json) - every caller casts inline with PSObject.Properties guards
# like the one below, so that inline idiom IS the "coercion step" and is what this pins.
$cfgNo = [pscustomobject]@{ RecoveryMode = 'Simple' }   # a config predating this feature
$compNo = $false
if ($cfgNo.PSObject.Properties['CompressBackups']) { $compNo = [bool]$cfgNo.CompressBackups }
Assert (-not $compNo) 'a config without CompressBackups reads as off (existing installs unchanged)'
$cfgYes = [pscustomobject]@{ CompressBackups = $true }
Assert ([bool]$cfgYes.CompressBackups) 'CompressBackups=$true is read as on'

# $SebShowKeys is the one allow-list Format-SebConfigFacts (the -Status display) AND
# Write-SebPublicSummary (public.json, read unelevated by the dashboard) both consult -
# see the comment above Write-SebPublicSummary. One membership check pins both at once.
Assert ($script:SebShowKeys -contains 'CompressBackups') 'CompressBackups is on the SebShowKeys allow-list (shown by -Status AND written to public.json), like RecoveryMode'

# Behavioural proof of the same claim, through the real consuming function rather than
# just reading the array - same idiom as test 7 ("redaction is an allow-list"). An
# allow-listed field's VALUE is printed; a field nobody put on the list is named but
# redacted. RecoveryMode and a non-allow-listed secret ride along as positive controls,
# so a probe that found nothing would be caught rather than trusted.
$compConfig = [pscustomobject]@{
  RecoveryMode    = 'Simple'
  CompressBackups = $true
  SealedSecret    = 'SUPERSECRETVALUE'
}
$compFacts = (Format-SebConfigFacts -Config $compConfig) -join "`n"
Assert ($compFacts -match 'CompressBackups = True') 'CompressBackups is shown by name AND value, like RecoveryMode - not redacted as "(value hidden)"'
Assert ($compFacts -match 'RecoveryMode = Simple') 'positive control: the RecoveryMode allow-list entry this test is modeled on still shows its value too'
Assert (-not ($compFacts -match 'SUPERSECRETVALUE')) 'positive control: a field NOT on the allow-list is still redacted here - the probe can tell the difference'

# ---- COMP-6a. the publish set + the staged sweep ------------------------------------
# compress OFF: exactly the plain file, no zip made
$tmp6 = Join-Path $env:TEMP ('seb-6a-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp6 -Force)
try {
  $plain = Join-Path $tmp6 'APPDB_20260905-080000.bak'
  [System.IO.File]::WriteAllBytes($plain, [byte[]](1..3000 | ForEach-Object { $_ % 256 }))
  $setOff = Get-SebPublishSet -Connection $null -StagedPlain $plain -PlainName 'APPDB_20260905-080000.bak' -Kind 'full' -Compress $false
  Assert (@($setOff).Count -eq 1 -and $setOff[0].Src -eq $plain -and $setOff[0].Name -eq 'APPDB_20260905-080000.bak') 'compress off -> the plain file is the only artifact'
  Assert (-not (Test-Path -LiteralPath ($plain + '.zip'))) 'compress off -> no .zip was created'
  # compress ON: zip + sidecar, facts injected (no SQL). Plain stays for the caller.
  $fakeFacts = { param($c, $f, $k) [pscustomobject]@{ Kind = $k; File = $f; FirstLSN = [decimal]10; LastLSN = [decimal]20; DatabaseBackupLSN = [decimal]0; CheckpointLSN = [decimal]15; Finish = [datetime]'2026-09-05 08:00:00' } }
  $setOn = Get-SebPublishSet -Connection $null -StagedPlain $plain -PlainName 'APPDB_20260905-080000.bak' -Kind 'full' -Compress $true -HeaderReader $fakeFacts
  Assert (@($setOn).Count -eq 2) 'compress on -> two artifacts (zip + sidecar)'
  Assert ($setOn[0].Name -eq 'APPDB_20260905-080000.bak.zip') 'the zip artifact is named <plain>.zip'
  Assert ($setOn[1].Name -eq 'APPDB_20260905-080000.bak.zip.meta.json') 'the sidecar artifact is named <zip>.meta.json'
  Assert (Test-Path -LiteralPath $setOn[0].Src) 'the staged .zip exists on disk'
  Assert (Test-Path -LiteralPath $setOn[1].Src) 'the staged sidecar exists on disk'
  Assert (Test-Path -LiteralPath $plain) 'the plain staged file is left for the caller to clean up'
  # the zip round-trips to the original bytes
  $back = Join-Path $tmp6 'back.bak'; Expand-SebFile -Source $setOn[0].Src -Destination $back
  Assert ((Get-FileHash -LiteralPath $back -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $plain -Algorithm SHA256).Hash) 'the staged .zip decompresses to the original bytes'
  # the sidecar carries the (injected) LSNs, readable via the catalogue's sidecar parser
  $sf = Get-SebHeaderFactsFromSidecar -Json (Get-Content -LiteralPath $setOn[1].Src -Raw) -File $setOn[0].Name -Kind 'full'
  Assert ($sf.CheckpointLSN -eq 15 -and $sf.LastLSN -eq 20) 'the sidecar preserves the LSNs for the catalogue'
}
finally { Remove-Item -LiteralPath $tmp6 -Recurse -Force -ErrorAction SilentlyContinue }
# the staged sweep: keeps pending, removes the rest (zip + sidecar + plain + dif), leaves non-backup files
$tmpS = Join-Path $env:TEMP ('seb-6as-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpS -Force)
try {
  $keepZip = Join-Path $tmpS 'APPDB_20260905-000000.bak.zip'; Set-Content -LiteralPath $keepZip -Value 'x'
  $keepMeta = Join-Path $tmpS 'APPDB_20260905-000000.bak.zip.meta.json'; Set-Content -LiteralPath $keepMeta -Value 'x'
  $goneZip = Join-Path $tmpS 'APPDB_20260904-000000.bak.zip'; Set-Content -LiteralPath $goneZip -Value 'x'
  $goneMeta = Join-Path $tmpS 'APPDB_20260904-000000.bak.zip.meta.json'; Set-Content -LiteralPath $goneMeta -Value 'x'
  $goneTrn = Join-Path $tmpS 'APPDB_20260904-010000.trn'; Set-Content -LiteralPath $goneTrn -Value 'x'
  $goneDif = Join-Path $tmpS 'APPDB_20260904-020000.dif'; Set-Content -LiteralPath $goneDif -Value 'x'
  $notBackup = Join-Path $tmpS 'notes.txt'; Set-Content -LiteralPath $notBackup -Value 'x'
  Clear-SebStagedExcept -StagingPath $tmpS -KeepPaths @($keepZip, $keepMeta)
  Assert (Test-Path -LiteralPath $keepZip) 'a still-pending .zip is kept'
  Assert (Test-Path -LiteralPath $keepMeta) 'a still-pending sidecar is kept'
  Assert (-not (Test-Path -LiteralPath $goneZip)) 'a non-pending .bak.zip is swept'
  Assert (-not (Test-Path -LiteralPath $goneMeta)) 'a non-pending .meta.json is swept (no orphan sidecars)'
  Assert (-not (Test-Path -LiteralPath $goneTrn)) 'a non-pending .trn is swept'
  Assert (-not (Test-Path -LiteralPath $goneDif)) 'a non-pending .dif is swept (the old *.bak filter missed these)'
  Assert (Test-Path -LiteralPath $notBackup) 'positive control: a non-backup file is NOT swept (the filter is scoped)'
}
finally { Remove-Item -LiteralPath $tmpS -Recurse -Force -ErrorAction SilentlyContinue }

# ---- COMP-7. a .zip restore source is expanded; a plain source passes through -------
$tmpR = Join-Path $env:TEMP ('seb-rr-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpR -Force)
try {
  $srcPlain = Join-Path $tmpR 'APPDB_20260905-090000.bak'
  [System.IO.File]::WriteAllBytes($srcPlain, [byte[]](1..2000 | ForEach-Object { $_ % 256 }))
  $srcZip = Join-Path $tmpR 'APPDB_20260905-090000.bak.zip'
  Compress-SebFile -Source $srcPlain -Destination $srcZip
  $stg = Join-Path $tmpR 'stg'
  $resolved = Resolve-SebRestoreSource -File $srcZip -StagingDir $stg
  Assert ($resolved -like '*APPDB_20260905-090000.bak' -and $resolved -notlike '*.zip') 'a .zip source resolves to a plain .bak path'
  Assert ((Get-FileHash -LiteralPath $resolved -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $srcPlain -Algorithm SHA256).Hash) 'the resolved plain file matches the original bytes'
  $plainIn = Join-Path $tmpR 'other.bak'; Set-Content -LiteralPath $plainIn -Value 'x'
  Assert ((Resolve-SebRestoreSource -File $plainIn -StagingDir $stg) -eq $plainIn) 'a plain source is returned unchanged (no decompress)'
  # the SourceFile override drives the FROM DISK path while the step keeps its real .File
  $step = [pscustomobject]@{ Kind = 'full'; File = 'C:\share\APPDB_20260905-090000.bak.zip' }
  $sqlOverride = Get-SebRestoreStepSql -Step $step -RestoreAs 'APPDB_R' -Replace $true -MoveClauses @() -SourceFile 'C:\stg\APPDB_20260905-090000.bak'
  Assert ($sqlOverride -like "*FROM DISK = N'C:\stg\APPDB_20260905-090000.bak'*") '-SourceFile overrides the FROM DISK path'
  Assert ($sqlOverride -notlike '*.zip*') 'the override SQL never references the .zip'
  $sqlPlain = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'log'; File = 'C:\share\APPDB.trn'; Recovery = $false }) -RestoreAs 'APPDB_R'
  Assert ($sqlPlain -like "*FROM DISK = N'C:\share\APPDB.trn'*") 'positive control: with no -SourceFile the step file is used (unchanged)'
}
finally { Remove-Item -LiteralPath $tmpR -Recurse -Force -ErrorAction SilentlyContinue }

# ---- COMP-8. retention removes a compressed backup's sidecar with it ----------------
$tmpP = Join-Path $env:TEMP ('seb-ret-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpP -Force)
try {
  $z = Join-Path $tmpP 'APPDB_20260905-000000.bak.zip'; Set-Content -LiteralPath $z -Value 'x'
  Set-Content -LiteralPath (Get-SebSidecarName $z) -Value 'x'
  Remove-SebNamed -Directory $tmpP -Names @('APPDB_20260905-000000.bak.zip')
  Assert (-not (Test-Path -LiteralPath $z)) 'the pruned .zip is removed'
  Assert (-not (Test-Path -LiteralPath (Get-SebSidecarName $z))) 'its .meta.json sidecar is removed too'
  # positive control: a PLAIN backup with no sidecar prunes cleanly, no error, sidecar-removal a no-op
  $p = Join-Path $tmpP 'APPDB_20260904-000000.bak'; Set-Content -LiteralPath $p -Value 'x'
  Remove-SebNamed -Directory $tmpP -Names @('APPDB_20260904-000000.bak')
  Assert (-not (Test-Path -LiteralPath $p)) 'a plain backup (no sidecar) is still pruned normally'
  Assert (-not (Test-Path -LiteralPath (Get-SebSidecarName $p))) 'no phantom sidecar remains for a plain backup'
}
finally { Remove-Item -LiteralPath $tmpP -Recurse -Force -ErrorAction SilentlyContinue }

# ---- SETUP-1. a reconfigure keeps what it was not told to change --------------------
# The app's reconfigure runs -Setup with only instance/share/cadence/keeps. Before the
# carry-over, that wrote RecoveryMode=Simple over a Full host and -Reschedule then removed
# the log task: point-in-time recovery switched off with nothing said.
$defaults = @{ RecoveryMode = 'Simple'; LogIntervalMinutes = 15; FullEveryHours = 24; CompressBackups = $false; NoHashVerify = $false }
$onDisk = [pscustomobject]@{ RecoveryMode = 'Full'; LogIntervalMinutes = 5; FullEveryHours = 12; CompressBackups = $true; NoHashVerify = $true }
$c = Get-SebSetupCarryOver -Existing $onDisk -Bound @('Setup', 'UseWindowsAuth', 'Instance', 'SharePath', 'IntervalHours') -Values $defaults
Assert ($c.RecoveryMode -eq 'Full') 'an unbound -RecoveryMode keeps Full from the existing config'
Assert ($c.LogIntervalMinutes -eq 5 -and $c.FullEveryHours -eq 12) 'unbound log interval and full cadence keep their existing values'
Assert ($c.CompressBackups -eq $true -and $c.NoHashVerify -eq $true) 'unbound switches keep their existing values'
$c = Get-SebSetupCarryOver -Existing $onDisk -Bound @('Setup', 'RecoveryMode', 'CompressBackups') -Values @{ RecoveryMode = 'Simple'; LogIntervalMinutes = 15; FullEveryHours = 24; CompressBackups = $false; NoHashVerify = $false }
Assert ($c.RecoveryMode -eq 'Simple') 'an explicitly passed -RecoveryMode wins over the existing config'
Assert ($c.CompressBackups -eq $false) 'an explicitly passed -CompressBackups:$false wins over the existing config'
Assert ($c.LogIntervalMinutes -eq 5) 'while the unbound ones in the same call still carry over'
$c = Get-SebSetupCarryOver -Existing $null -Bound @('Setup') -Values $defaults
Assert ($c.RecoveryMode -eq 'Simple' -and $c.LogIntervalMinutes -eq 15 -and $c.CompressBackups -eq $false) 'a first setup (no config yet) takes the parameter defaults'
$c = Get-SebSetupCarryOver -Existing ([pscustomobject]@{ IntervalHours = 6 }) -Bound @('Setup') -Values $defaults
Assert ($c.RecoveryMode -eq 'Simple' -and $c.FullEveryHours -eq 24) 'a pre-PITR config missing the keys falls back to the defaults'

# ---- REVIEW-1. Full mode enrolls user databases only ---------------------------------
# master accepts only a full backup, so enrolling it failed every diff and every log pass.
Assert (-not (Test-SebPitrEligible -Name 'master' -ReadOnly $false)) 'master stays full-only'
Assert (-not (Test-SebPitrEligible -Name 'MSDB' -ReadOnly $false)) 'msdb stays full-only (case-insensitive)'
Assert (-not (Test-SebPitrEligible -Name 'Archive' -ReadOnly $true)) 'a read-only database is not enrolled (it cannot be ALTERed to FULL)'
Assert (Test-SebPitrEligible -Name 'AppDb' -ReadOnly ([System.DBNull]::Value)) 'a user database with a DBNull read-only flag is enrolled (DBNull is not "true")'
Assert (Test-SebPitrEligible -Name 'AppDb' -ReadOnly $false) 'a read-write user database is enrolled'
$roRows = @([pscustomobject]@{ name = 'Archive'; is_read_only = $true }, [pscustomobject]@{ name = 'AppDb'; is_read_only = $false })
$roMap = Get-SebReadOnlyMap -Rows $roRows
Assert ($roMap['Archive'] -eq $true -and $roMap['AppDb'] -eq $false) 'the read-only map is built from sys.databases rows'
Assert ((Get-SebReadOnlyMap -Rows @([pscustomobject]@{ name = 'X' })).Count -eq 0) 'rows without the column (an older query) leave the map empty, not throwing'

# ---- REVIEW-2. a FULL database nobody backs the log up for is warned about ----------
$mRows = @(
  [pscustomobject]@{ name = 'master'; recovery_model_desc = 'FULL' },
  [pscustomobject]@{ name = 'AppDb';  recovery_model_desc = 'FULL' },
  [pscustomobject]@{ name = 'Plain';  recovery_model_desc = 'SIMPLE' },
  [pscustomobject]@{ name = 'NotOurs'; recovery_model_desc = 'FULL' })
$w = @(Get-SebUnmanagedFullLogWarnings -Rows $mRows -Databases @('master', 'AppDb', 'Plain') -FullMode $false -ReadOnlyMap @{})
Assert ($w.Count -eq 2) "Simple mode warns for each FULL database it backs up (got $($w.Count))"
Assert ((@($w) -join ' ') -notmatch 'NotOurs') 'a database outside the backup set is not warned about'
$w = @(Get-SebUnmanagedFullLogWarnings -Rows $mRows -Databases @('master', 'AppDb', 'Plain') -FullMode $true -ReadOnlyMap @{})
Assert ($w.Count -eq 1 -and $w[0] -like 'master *') 'Full mode warns only for the full-only ones (master), not for AppDb whose log it backs up'

# REVIEW-2b. the per-pass model-row lookup that feeds this warning must take
# Invoke-SebSqlTable's result DIRECTLY - the @() wrap double-wraps the unary-comma return
# into a 1-element array, so Get-SebUnmanagedFullLogWarnings iterates that single element,
# matches no database name, and emits nothing: the "FULL recovery, no log backups, log
# will grow" warning went silently dead on any instance with more than one database.
# Shadow the engine with its real comma-return and drive the warning both ways.
$realInvoke = ${function:Invoke-SebSqlTable}
try {
  function Invoke-SebSqlTable { param($Connection, [string]$Sql, [int]$TimeoutSec = 60) return , @($script:SebFakeRows) }
  $script:SebFakeRows = @(
    [pscustomobject]@{ name = 'master';  recovery_model_desc = 'FULL' },
    [pscustomobject]@{ name = 'AppDb';   recovery_model_desc = 'FULL' },
    [pscustomobject]@{ name = 'Plain';   recovery_model_desc = 'SIMPLE' },
    [pscustomobject]@{ name = 'NotOurs'; recovery_model_desc = 'FULL' }
  )
  $directRows = Invoke-SebSqlTable -Connection 'x' -Sql 'SELECT name, recovery_model_desc FROM sys.databases'
  $wd = @(Get-SebUnmanagedFullLogWarnings -Rows $directRows -Databases @('master', 'AppDb', 'Plain') -FullMode $false -ReadOnlyMap @{})
  Assert ($wd.Count -eq 2 -and ($wd -join ' ') -notmatch 'NotOurs') 'direct assignment (as the call site now does) warns for each FULL db in the set (master, AppDb) and not one outside it - positive control: it distinguishes a warned db from a non-warned one'
  $wrappedRows = @(Invoke-SebSqlTable -Connection 'x' -Sql 'SELECT name, recovery_model_desc FROM sys.databases')
  Assert (@(Get-SebUnmanagedFullLogWarnings -Rows $wrappedRows -Databases @('master', 'AppDb', 'Plain') -FullMode $false -ReadOnlyMap @{}).Count -eq 0) 'the @()-wrap double-wraps the comma-return so no database name matches and no warning fires (dead WARN) - the regression the direct assignment prevents'
}
finally { ${function:Invoke-SebSqlTable} = $realInvoke; $script:SebFakeRows = $null }

# ---- REVIEW-3. a staged log backup with no pending entry is adopted, not swept -------
$tmpO = Join-Path $env:TEMP ('seb-orph-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpO -Force)
try {
  foreach ($n in @('App_Db_20260905-031500.trn', 'Other_20260905-031500.trn.zip', 'Other_20260905-031500.trn.zip.meta.json',
                   'Half_20260905-031500.trn', 'Half_20260905-031500.trn.zip', 'Kept_20260905-031500.trn', 'Full_20260905-031500.bak',
                   'Zipped_20260905-031500.trn')) {
    Set-Content -LiteralPath (Join-Path $tmpO $n) -Value 'x'
  }
  $keep = @((Join-Path $tmpO 'Kept_20260905-031500.trn'), (Join-Path $tmpO 'Zipped_20260905-031500.trn.zip'))
  $orph = @(Get-SebOrphanLogEntries -StagingPath $tmpO -KeepPaths $keep -Root '\\fs\share' -HostName 'H' -InstanceLabel 'I')
  $staged = @($orph | ForEach-Object { Split-Path -Leaf $_.Staged })
  Assert ($staged -contains 'App_Db_20260905-031500.trn') 'a loose plain .trn is adopted'
  $appEntry = @($orph | Where-Object { $_.Staged -like '*App_Db_*' })[0]
  Assert ($appEntry.Dest -eq '\\fs\share\H\I\App_Db\log\App_Db_20260905-031500.trn') "it is routed to its database's log folder, even with '_' in the name (got $($appEntry.Dest))"
  Assert ($appEntry.Kind -eq 'log') 'and recorded as a log copy'
  Assert (($staged -contains 'Other_20260905-031500.trn.zip') -and ($staged -contains 'Other_20260905-031500.trn.zip.meta.json')) 'a lone .trn.zip is adopted with its sidecar'
  Assert (($staged -contains 'Half_20260905-031500.trn') -and -not ($staged -contains 'Half_20260905-031500.trn.zip')) 'with both plain and zip present the plain wins (the zip may be half-written)'
  Assert (-not ($staged -contains 'Kept_20260905-031500.trn')) 'a file a pending entry already keeps is not adopted twice'
  Assert (-not ($staged -contains 'Zipped_20260905-031500.trn')) 'a plain .trn whose zip is already pending is not shipped a second time'
  Assert (-not ($staged -contains 'Full_20260905-031500.bak')) 'data backups are not adopted - only log backups break the chain'
  Assert (Test-SebPendingEntry -Staged $appEntry.Staged -Dest $appEntry.Dest -StagingPath $tmpO -SharePath '\\fs\share') 'an adopted entry passes the pending-entry guard'
}
finally { Remove-Item -LiteralPath $tmpO -Recurse -Force -ErrorAction SilentlyContinue }

# ---- REVIEW-4. '..' is traversal only as a whole path segment ------------------------
Assert (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\my..db_20260905-031500.trn' -Dest '\\fs\sqlbackups\H\I\my..db\log\my..db_20260905-031500.trn' -StagingPath 'C:\SqlBackupStaging' -SharePath '\\fs\sqlbackups') "a legal database name containing '..' keeps its pending copies"
Assert (-not (Test-SebPendingEntry -Staged 'C:\SqlBackupStaging\a.bak' -Dest '\\fs\sqlbackups\x/../../evil.bak' -StagingPath 'C:\SqlBackupStaging' -SharePath '\\fs\sqlbackups')) "a '..' segment behind a forward slash is still refused"

# ---- REVIEW-5. names and STOPAT do not depend on the host's culture -----------------
$savedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
try {
  [System.Threading.Thread]::CurrentThread.CurrentCulture = New-Object System.Globalization.CultureInfo 'th-TH'
  $n = Get-SebFileName -Database 'AppDb' -Stamp (Get-Date -Year 2026 -Month 9 -Day 4 -Hour 10 -Minute 30 -Second 0) -Extension 'trn'
  Assert ($n -eq 'AppDb_20260904-103000.trn') "the file-name stamp is Gregorian under th-TH (got $n)"
  [System.Threading.Thread]::CurrentThread.CurrentCulture = New-Object System.Globalization.CultureInfo 'fi-FI'
  $sql = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'log'; File = 'C:\s\a.trn'; Recovery = $true; StopAt = (Get-Date -Year 2026 -Month 9 -Day 4 -Hour 10 -Minute 30 -Second 0) }) -RestoreAs 'A_R'
  Assert ($sql -like "*STOPAT = N'2026-09-04T10:30:00'*") "STOPAT keeps ':' separators under fi-FI (got: $sql)"
}
finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $savedCulture }

# ---- REVIEW-6. a backup that could not be pruned keeps its sidecar -------------------
$tmpS = Join-Path $env:TEMP ('seb-side-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmpS -Force)
$lock = $null
try {
  $z = Join-Path $tmpS 'APPDB_20260905-000000.bak.zip'; Set-Content -LiteralPath $z -Value 'x'
  Set-Content -LiteralPath (Get-SebSidecarName $z) -Value 'x'
  $lock = [System.IO.File]::Open($z, 'Open', 'Read', 'None')
  Remove-SebNamed -Directory $tmpS -Names @('APPDB_20260905-000000.bak.zip')
  Assert (Test-Path -LiteralPath $z) 'precondition: the locked .zip could not be deleted'
  Assert (Test-Path -LiteralPath (Get-SebSidecarName $z)) 'so its sidecar is kept, and the catalogue can still read it next time'
}
finally {
  if ($null -ne $lock) { $lock.Dispose() }
  Remove-Item -LiteralPath $tmpS -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- REVIEW-7. an abandoned lock is taken over, not bypassed -------------------------
# A task killed at its time limit dies holding the mutex. The old code caught the
# AbandonedMutexException as a generic failure and fell through to a Local\ mutex no
# other session shares - the next pass then ran with no exclusion at all.
Add-Type -TypeDefinition 'using System.Threading; public static class SebAbandon { public static void Grab(string n) { var t = new Thread(() => { new Mutex(true, n); }); t.Start(); t.Join(); } }'
[SebAbandon]::Grab('Global\SqlExpressBackup')
[SebAbandon]::Grab('Local\SqlExpressBackup')
$m = Get-SebMutex
try {
  Assert ($null -ne $m) 'an abandoned lock is acquired rather than refused'
  $ownsIt = $true
  try { $m.ReleaseMutex() } catch { $ownsIt = $false }
  Assert $ownsIt 'and it is really owned (ReleaseMutex succeeds)'
}
finally { if ($null -ne $m) { $m.Dispose() } }

# ---- REVIEW-8. the config folder is locked for write, readable by Users -------------
# A folder first created unelevated gave that user CREATOR OWNER full control of it, and
# full control of the PARENT is enough to rename engine\ away and plant a script the
# SYSTEM task runs. The owner has to move too: an owner can always rewrite the rules.
$sec = New-SebConfigDirSecurity
$adminsSid = New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid, $null)
$usersSid = New-Object System.Security.Principal.SecurityIdentifier ([System.Security.Principal.WellKnownSidType]::BuiltinUsersSid, $null)
Assert ($sec.AreAccessRulesProtected) 'the config folder ACL is protected (nothing inherited, no CREATOR OWNER grant)'
Assert ($sec.GetOwner([System.Security.Principal.SecurityIdentifier]) -eq $adminsSid) 'and owned by Administrators, not whoever created it'
$rules = @($sec.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))
$userRules = @($rules | Where-Object { $_.IdentityReference -eq $usersSid })
Assert ($userRules.Count -eq 1) 'Users hold exactly one rule'
$writeBits = [System.Security.AccessControl.FileSystemRights]'WriteData, AppendData, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership, WriteAttributes, WriteExtendedAttributes'
Assert ((([int]$userRules[0].FileSystemRights) -band ([int]$writeBits)) -eq 0) 'and it grants no write, delete or permission change'
Assert ((([int]$userRules[0].FileSystemRights) -band ([int][System.Security.AccessControl.FileSystemRights]::ReadData)) -ne 0) 'but still grants read (public.json is the dashboard view)'
Assert (@($rules | Where-Object { $_.IdentityReference -ne $usersSid -and $_.IdentityReference -ne $adminsSid -and $_.IdentityReference.Value -ne 'S-1-5-18' }).Count -eq 0) 'nobody else - only SYSTEM, Administrators and Users appear'

# ---- REVIEW-9. restore-side sources: a plain file is used where it is --------------
$plainSrc = Get-SebRestoreSource -Connection $null -File 'C:\share\APPDB_20260905-000000.bak'
Assert ($plainSrc.Source -eq 'C:\share\APPDB_20260905-000000.bak') 'a plain backup is restored from where it lies (no copy)'
Assert (-not (Test-Path -LiteralPath $plainSrc.TempDir)) 'and no temp folder is created for it'
Remove-SebRestoreSource $plainSrc
Remove-SebRestoreSource $null

# ======================================================================================
# ALERTING
# ======================================================================================
$savedConfigDir = $script:SebConfigDir
$alertRoot = Join-Path $env:TEMP ('seb-alert-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $alertRoot -Force)
$script:SebConfigDir = $alertRoot

# A throwaway loopback server on a background runspace: accepts up to $Expect connections
# until $TimeoutMs passes and returns what it saw. TcpListener, not HttpListener, so it needs
# no URL reservation and runs unelevated. Mode 'http' answers 200; mode 'smtp' plays a minimal
# SMTP dialogue and records the DATA section.
function Start-TestListener {
  param([ValidateSet('http', 'smtp')][string]$Mode, [int]$Expect = 1, [int]$TimeoutMs = 8000)
  $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $ps = [powershell]::Create()
  [void]$ps.AddScript({
      param($listener, $mode, $expect, $timeoutMs)
      $seen = New-Object System.Collections.ArrayList
      $deadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
      while ($seen.Count -lt $expect -and [DateTime]::UtcNow -lt $deadline) {
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 50; continue }
        $client = $listener.AcceptTcpClient()
        $client.ReceiveTimeout = 5000
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::ASCII)
        $writer = New-Object System.IO.StreamWriter($stream, [System.Text.Encoding]::ASCII)
        $writer.NewLine = "`r`n"; $writer.AutoFlush = $true
        try {
          if ($mode -eq 'http') {
            $first = $reader.ReadLine(); $len = 0
            while (($h = $reader.ReadLine()) -ne '' -and $null -ne $h) { if ($h -match '^Content-Length:\s*(\d+)') { $len = [int]$Matches[1] } }
            $buf = New-Object char[] $len; $got = 0
            while ($got -lt $len) { $n = $reader.Read($buf, $got, $len - $got); if ($n -le 0) { break }; $got += $n }
            $writer.Write("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nok")
            [void]$seen.Add([pscustomobject]@{ Request = $first; Body = (-join $buf) })
          }
          else {
            $writer.WriteLine('220 localhost test')
            $data = New-Object System.Text.StringBuilder; $rcpt = New-Object System.Collections.ArrayList
            while ($true) {
              $line = $reader.ReadLine(); if ($null -eq $line) { break }
              if ($line -match '^(EHLO|HELO)') { $writer.WriteLine('250 localhost') }
              elseif ($line -match '^MAIL FROM') { $writer.WriteLine('250 OK') }
              elseif ($line -match '^RCPT TO:\s*<?([^>]+)>?') { [void]$rcpt.Add($Matches[1]); $writer.WriteLine('250 OK') }
              elseif ($line -eq 'DATA') {
                $writer.WriteLine('354 go ahead')
                while (($d = $reader.ReadLine()) -ne '.') { [void]$data.AppendLine($d) }
                $writer.WriteLine('250 queued')
              }
              elseif ($line -eq 'QUIT') { $writer.WriteLine('221 bye'); break }
              else { $writer.WriteLine('250 OK') }
            }
            [void]$seen.Add([pscustomobject]@{ Rcpt = @($rcpt.ToArray()); Data = $data.ToString() })
          }
        }
        finally { $client.Close() }
      }
      $listener.Stop()
      return , @($seen.ToArray())
    }).AddArgument($listener).AddArgument($Mode).AddArgument($Expect).AddArgument($TimeoutMs)
  $handle = $ps.BeginInvoke()
  return [pscustomobject]@{ Port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port; Ps = $ps; Handle = $handle }
}
function Stop-TestListener {
  param($L)
  $out = $L.Ps.EndInvoke($L.Handle)
  $L.Ps.Dispose()
  return @($out | ForEach-Object { $_ })
}

try {
  # ---- ALERT-1. state writers no longer erase each other's fields -------------------
  Write-SebState ([pscustomobject]@{ LastRunUtc = 'r1'; LastResult = 'ok'; Pending = @(); Alerts = @{ x = [pscustomobject]@{ Owner = 'watchdog' } }; LastLogSuccessUtc = 'L1' })
  Write-SebState ([pscustomobject]@{ LastRunUtc = 'r2'; LastResult = 'partial'; Pending = @() })
  $st = Read-SebState
  Assert ($st.LastRunUtc -eq 'r2' -and $st.LastResult -eq 'partial') 'Write-SebState writes what it is given'
  Assert ($st.LastLogSuccessUtc -eq 'L1' -and $null -ne $st.Alerts.x) 'and keeps fields it was not given (another writer''s alert state and log success)'

  # ---- ALERT-2. the notification decision ------------------------------------------
  $t0 = [datetime]::SpecifyKind([datetime]'2026-09-25 08:00:00', 'Utc')
  $c1 = New-SebAlertCondition -Key 'data-pass-failed' -Severity 'critical' -Owner 'data' -Message 'boom'
  $u = Update-SebAlertState -Previous $null -Current @($c1) -Owners @('data') -NowUtc $t0 -RemindHours 24
  Assert ($u.Notifications.Count -eq 1 -and $u.Notifications[0].Event -eq 'raised') 'a new condition is raised'
  Assert ($u.Alerts['data-pass-failed'].LastSentUtc -eq '') 'but not marked sent until delivery succeeds'
  $u2 = Update-SebAlertState -Previous $u.Alerts -Current @($c1) -Owners @('data') -NowUtc $t0.AddHours(1) -RemindHours 24
  Assert ($u2.Notifications.Count -eq 1 -and $u2.Notifications[0].Event -eq 'raised') 'an undelivered alert is raised again next time (a failed send is retried)'
  Complete-SebAlertDelivery -Alerts $u2.Alerts -Notifications $u2.Notifications -NowUtc $t0.AddHours(1)
  Assert ($u2.Alerts['data-pass-failed'].SinceUtc -eq $t0.ToString('o')) 'the start time survives re-evaluation'
  # Round-trip through JSON, as it really is between runs.
  $prevJson = ($u2.Alerts | ConvertTo-Json -Depth 5) | ConvertFrom-Json
  $u3 = Update-SebAlertState -Previous $prevJson -Current @($c1) -Owners @('data') -NowUtc $t0.AddHours(24.9) -RemindHours 24
  Assert ($u3.Notifications.Count -eq 0) 'a delivered alert is quiet until the reminder is due (23.9h after sending)'
  $u4 = Update-SebAlertState -Previous $prevJson -Current @($c1) -Owners @('data') -NowUtc $t0.AddHours(25) -RemindHours 24
  Assert ($u4.Notifications.Count -eq 1 -and $u4.Notifications[0].Event -eq 'reminder') 'and reminds exactly at the reminder interval'
  $cWarn = New-SebAlertCondition -Key 'data-pass-failed' -Severity 'warning' -Owner 'data' -Message 'less boom'
  $u5 = Update-SebAlertState -Previous $prevJson -Current @($cWarn) -Owners @('data') -NowUtc $t0.AddHours(2) -RemindHours 24
  Assert ($u5.Notifications.Count -eq 1 -and $u5.Notifications[0].Event -eq 'raised') 'a change of severity is announced at once'
  $u6 = Update-SebAlertState -Previous $prevJson -Current @() -Owners @('data') -NowUtc $t0.AddHours(3) -RemindHours 24
  Assert ($u6.Notifications.Count -eq 1 -and $u6.Notifications[0].Event -eq 'resolved' -and -not $u6.Alerts.Contains('data-pass-failed')) 'a cleared condition is resolved once and dropped'
  $u7 = Update-SebAlertState -Previous $prevJson -Current @() -Owners @('log', 'pending') -NowUtc $t0.AddHours(3) -RemindHours 24
  Assert ($u7.Notifications.Count -eq 0 -and $u7.Alerts.Contains('data-pass-failed')) 'another owner''s evaluation neither resolves nor drops it'
  $u8 = Update-SebAlertState -Previous $u.Alerts -Current @() -Owners @('data') -NowUtc $t0.AddHours(1) -RemindHours 24
  Assert ($u8.Notifications.Count -eq 0) 'a condition that was never delivered clears silently (no "resolved" for an alert nobody saw)'

  # ---- ALERT-3. conditions ----------------------------------------------------------
  $now = $t0
  Assert (@(Get-SebPendingCondition -Count 2 -SinceUtc $now.AddMinutes(-59).ToString('o') -NowUtc $now -PendingMinutes 60).Count -eq 0) 'copies pending 59 minutes: not yet'
  $pc = @(Get-SebPendingCondition -Count 2 -SinceUtc $now.AddMinutes(-60).ToString('o') -NowUtc $now -PendingMinutes 60)
  Assert ($pc.Count -eq 1 -and $pc[0].Key -eq 'copy-pending' -and $pc[0].Owner -eq 'pending') 'copies pending 60 minutes: raised, owned by both passes'
  Assert (@(Get-SebPendingCondition -Count 0 -SinceUtc $now.AddDays(-1).ToString('o') -NowUtc $now).Count -eq 0) 'nothing pending: nothing raised'
  Assert ((Get-SebPendingSince -Previous '' -Count 1 -NowUtc $now) -eq $now.ToString('o')) 'the pending clock starts when copies first queue'
  Assert ((Get-SebPendingSince -Previous 'earlier' -Count 3 -NowUtc $now) -eq 'earlier') 'keeps running while they stay queued'
  Assert ((Get-SebPendingSince -Previous 'earlier' -Count 0 -NowUtc $now) -eq '') 'and resets when they drain'
  $dc = @(Get-SebDataPassConditions -Succeeded 0 -Failed 2 -FailedDatabases @('A', 'B'))
  Assert ($dc.Count -eq 1 -and $dc[0].Key -eq 'data-pass-failed' -and $dc[0].Severity -eq 'critical' -and $dc[0].Message -like '*A, B*') 'every database failed: critical, naming them'
  $dc = @(Get-SebDataPassConditions -Succeeded 3 -Failed 1 -FailedDatabases @('B'))
  Assert ($dc.Count -eq 1 -and $dc[0].Key -eq 'data-pass-partial' -and $dc[0].Severity -eq 'warning') 'some failed: a partial warning'
  Assert (@(Get-SebDataPassConditions -Succeeded 3 -Failed 0).Count -eq 0) 'all good: nothing'
  $dc = @(Get-SebDataPassConditions -Succeeded 0 -Failed 0 -FailureMessage 'cannot reach SQL')
  Assert ($dc.Count -eq 1 -and $dc[0].Message -like '*cannot reach SQL*') 'a pass that died outright is critical, with the reason'
  Assert (@(Get-SebLogPassConditions -Failed 1 -FailedDatabases @('A'))[0].Key -eq 'log-pass-failed') 'a failed log backup is its own critical condition'

  $ac = Get-SebAlertConfig ([pscustomobject]@{ IntervalHours = 6; LogIntervalMinutes = 15; AlertEmailTo = 'a@x.test; b@x.test ,'; AlertSmtpHost = 'smtp.x.test'; AlertEmailFrom = 'seb@x.test' })
  Assert ($ac.StaleHours -eq 13) "stale threshold derives from the schedule: 2 x 6h + 1 (got $($ac.StaleHours))"
  Assert ($ac.LogStaleMinutes -eq 60) 'log staleness is four missed log intervals'
  Assert ($ac.EmailTo.Count -eq 2 -and $ac.EmailTo[1] -eq 'b@x.test') 'recipients split on , and ; with blanks dropped'
  Assert ($ac.EmailConfigured -and $ac.SmtpPort -eq 587 -and $ac.SmtpTls) 'email counts as configured with defaults port 587 and TLS on'
  Assert (-not (Get-SebAlertConfig ([pscustomobject]@{ AlertEmailTo = 'a@x.test' })).EmailConfigured) 'recipients alone (no host/from) are not a working email channel'

  $cfg = [pscustomobject]@{ IntervalHours = 6; RecoveryMode = 'Full'; LogIntervalMinutes = 15; CreatedUtc = $now.AddDays(-30).ToString('o') }
  $acW = Get-SebAlertConfig $cfg
  $okSched = [pscustomobject]@{ ServicePresent = $false; MainTaskState = 'Ready'; LogTaskState = 'Ready' }
  $fresh = [pscustomobject]@{ LastSuccessUtc = $now.AddHours(-12.9).ToString('o'); LastLogSuccessUtc = $now.AddMinutes(-59).ToString('o') }
  Assert (@(Get-SebWatchdogConditions -AlertConfig $acW -Config $cfg -State $fresh -Schedule $okSched -NowUtc $now).Count -eq 0) 'a healthy host: the watchdog finds nothing'
  $stale = [pscustomobject]@{ LastSuccessUtc = $now.AddHours(-13).ToString('o'); LastLogSuccessUtc = $now.AddMinutes(-60).ToString('o') }
  $keys = @(Get-SebWatchdogConditions -AlertConfig $acW -Config $cfg -State $stale -Schedule $okSched -NowUtc $now | ForEach-Object { $_.Key })
  Assert (($keys -contains 'backup-stale') -and ($keys -contains 'log-stale')) 'at the thresholds both staleness alerts fire'
  $newCfg = [pscustomobject]@{ IntervalHours = 6; RecoveryMode = 'Simple'; CreatedUtc = $now.AddHours(-2).ToString('o') }
  Assert (@(Get-SebWatchdogConditions -AlertConfig (Get-SebAlertConfig $newCfg) -Config $newCfg -State ([pscustomobject]@{}) -Schedule $okSched -NowUtc $now).Count -eq 0) 'a fresh install that has not run yet is not stale'
  $keys = @(Get-SebWatchdogConditions -AlertConfig $acW -Config $cfg -State $fresh -Schedule ([pscustomobject]@{ ServicePresent = $false; MainTaskState = 'Disabled'; LogTaskState = 'absent' }) -NowUtc $now | ForEach-Object { $_.Key })
  Assert (($keys -contains 'task-missing') -and ($keys -contains 'log-task-missing')) 'a disabled backup task and a missing log task are both critical'
  $keys = @(Get-SebWatchdogConditions -AlertConfig $acW -Config $cfg -State $fresh -Schedule ([pscustomobject]@{ ServicePresent = $true; MainTaskState = 'absent'; LogTaskState = 'Ready' }) -NowUtc $now | ForEach-Object { $_.Key })
  Assert (-not ($keys -contains 'task-missing')) 'a service install has no backup task, and that is fine'
  $simpleCfg = [pscustomobject]@{ IntervalHours = 6; RecoveryMode = 'Simple'; CreatedUtc = $now.AddDays(-30).ToString('o') }
  $keys = @(Get-SebWatchdogConditions -AlertConfig (Get-SebAlertConfig $simpleCfg) -Config $simpleCfg -State $fresh -Schedule ([pscustomobject]@{ ServicePresent = $false; MainTaskState = 'Ready'; LogTaskState = 'absent' }) -NowUtc $now | ForEach-Object { $_.Key })
  Assert ($keys.Count -eq 0) 'Simple mode expects no log task and no log backups'

  # ---- ALERT-4. rendering: every payload is valid JSON of the right shape -------------
  $notes = @(
    [pscustomobject]@{ Event = 'raised'; Key = 'backup-stale'; Severity = 'critical'; Message = 'No successful backup pass for 14 hours'; SinceUtc = $now.ToString('o') },
    [pscustomobject]@{ Event = 'resolved'; Key = 'copy-pending'; Severity = 'warning'; Message = 'copies waiting'; SinceUtc = $now.ToString('o') })
  $slack = Get-SebWebhookPayload -Kind 'slack' -Notifications $notes -Label 'HOST\SQLEXPRESS' -NowUtc $now | ConvertFrom-Json
  Assert ($slack.text -like '*CRITICAL*backup-stale*' -and $slack.text -like '*RESOLVED*copy-pending*') 'Slack gets one text block with every line'
  $teams = Get-SebWebhookPayload -Kind 'teams' -Notifications $notes -Label 'HOST\SQLEXPRESS' -NowUtc $now | ConvertFrom-Json
  Assert ($teams.type -eq 'message' -and $teams.attachments[0].contentType -eq 'application/vnd.microsoft.card.adaptive') 'Teams gets an Adaptive Card message'
  Assert ($teams.attachments[0].content.body.Count -eq 3 -and $teams.attachments[0].content.body[1].color -eq 'Attention' -and $teams.attachments[0].content.body[2].color -eq 'Good') 'with a title line, critical in red and resolved in green'
  $generic = Get-SebWebhookPayload -Kind 'generic' -Notifications $notes -Label 'HOST\SQLEXPRESS' -NowUtc $now | ConvertFrom-Json
  Assert ($generic.host -eq 'HOST' -and $generic.instance -eq 'SQLEXPRESS' -and @($generic.notifications).Count -eq 2 -and $generic.notifications[0].event -eq 'raised') 'generic JSON carries host, instance and each notification'
  Assert ((Get-SebAlertSubject -Notifications $notes -Label 'H\I') -eq '[SQL Express Backup] H\I: CRITICAL - 1 problem(s)') 'the subject leads with the worst severity and counts open problems'
  Assert ((Get-SebAlertSubject -Notifications @($notes[1]) -Label 'H\I') -like '*: resolved') 'an all-clear subject says resolved'

  # ---- ALERT-5. secrets never leak and never travel insecurely ------------------------
  $leak = Protect-SebAlertText 'The remote server returned an error: (404) at https://prod-12.westeurope.logic.azure.com/workflows/abc/triggers/manual/paths/invoke?sig=SECRET'
  Assert ($leak -notlike '*SECRET*' -and $leak -notlike '*logic.azure*' -and $leak -like '*<url>*') 'a URL inside an error message is stripped before it is logged'
  Assert (Test-SebWebhookUrl 'https://hooks.slack.com/services/T/B/X') 'an https webhook is accepted'
  Assert (-not (Test-SebWebhookUrl 'http://hooks.example.com/x')) 'plain http to another host is refused - the URL is the credential'
  Assert (Test-SebWebhookUrl 'http://127.0.0.1:8080/x') 'plain http to loopback is allowed (it never leaves the machine)'
  Assert (-not (Test-SebWebhookUrl 'not a url')) 'garbage is refused'
  $m = Merge-SebAlertSecrets -Existing @{ SmtpPassword = 'p'; WebhookUrl = 'https://a/1' } -Incoming @{ WebhookUrl = ''; HeartbeatUrl = 'https://hc-ping.com/uuid'; Bogus = 'x' }
  Assert ($m['SmtpPassword'] -eq 'p' -and -not $m.ContainsKey('WebhookUrl') -and $m['HeartbeatUrl'] -eq 'https://hc-ping.com/uuid' -and -not $m.ContainsKey('Bogus')) 'secrets merge: absent keeps, empty removes, value sets, unknown keys ignored'
  $threw = $false; try { [void](Merge-SebAlertSecrets -Existing @{} -Incoming @{ WebhookUrl = 'http://evil.example/x' }) } catch { $threw = $true }
  Assert $threw 'an http webhook URL is refused before it is ever stored'
  # The app's hand-off file: DPAPI CurrentUser, read once, gone afterwards.
  Add-Type -AssemblyName System.Security
  $hand = Join-Path $alertRoot 'handoff.bin'
  $protected = [System.Security.Cryptography.ProtectedData]::Protect([System.Text.Encoding]::UTF8.GetBytes('{"SmtpPassword":"s3cret","WebhookUrl":""}'), $null, 'CurrentUser')
  Set-Content -LiteralPath $hand -Value ([Convert]::ToBase64String($protected))
  $got = Read-SebAlertSecretsFile -Path $hand
  Assert ($got['SmtpPassword'] -eq 's3cret' -and $got.ContainsKey('WebhookUrl') -and $got['WebhookUrl'] -eq '') 'the app''s DPAPI hand-off file decrypts (empty value kept, meaning remove)'
  Assert (-not (Test-Path -LiteralPath $hand)) 'and is deleted once read'

  # ---- ALERT-6. transports, against loopback listeners --------------------------------
  $l = Start-TestListener -Mode 'http' -Expect 1
  Send-SebWebhook -Url ('http://127.0.0.1:{0}/hook' -f $l.Port) -Json '{"text":"hello"}'
  $seen = @(Stop-TestListener $l)
  Assert ($seen.Count -eq 1 -and $seen[0].Request -like 'POST /hook *' -and $seen[0].Body -eq '{"text":"hello"}') 'the webhook POSTs the JSON body'
  $l = Start-TestListener -Mode 'http' -Expect 1
  Send-SebHeartbeat -Url ('http://127.0.0.1:{0}/ping/abc' -f $l.Port)
  $seen = @(Stop-TestListener $l)
  Assert ($seen.Count -eq 1 -and $seen[0].Request -like 'GET /ping/abc *') 'the heartbeat is a GET to the ping URL'
  $l = Start-TestListener -Mode 'smtp' -Expect 1
  $mailAc = Get-SebAlertConfig ([pscustomobject]@{ AlertEmailTo = 'ops@x.test,dba@x.test'; AlertEmailFrom = 'seb@x.test'; AlertSmtpHost = '127.0.0.1'; AlertSmtpPort = $l.Port; AlertSmtpTls = $false })
  Send-SebAlertEmail -AlertConfig $mailAc -Password '' -Subject (Get-SebAlertSubject -Notifications $notes -Label 'HOST\SQLEXPRESS') -Body (Get-SebAlertBody -Notifications $notes -Label 'HOST\SQLEXPRESS' -NowUtc $now)
  $seen = @(Stop-TestListener $l)
  Assert ($seen.Count -eq 1 -and @($seen[0].Rcpt).Count -eq 2) 'the email goes to every recipient'
  # UTF-8 bodies go out base64-encoded (database names need not be ASCII); decode to check.
  $parts = $seen[0].Data -split "\r?\n\r?\n", 2
  $mailBody = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($parts[1] -replace '\s', '')))
  Assert ($parts[0] -like '*Subject: `[SQL Express Backup`] HOST\SQLEXPRESS: CRITICAL*') 'with a subject that leads with the severity'
  Assert ($mailBody -like '*[[]CRITICAL[]] backup-stale*' -and $mailBody -like '*[[]RESOLVED[]] copy-pending*') 'and a body naming each problem'

  # ---- ALERT-7. end to end: raise once, stay quiet, resolve once, retry on failure -----
  $realSecrets = ${function:Read-SebAlertSecrets}
  try {
    $hook = Start-TestListener -Mode 'http' -Expect 5 -TimeoutMs 20000
    $script:TestHookUrl = ('http://127.0.0.1:{0}/hook' -f $hook.Port)
    function Read-SebAlertSecrets { return @{ WebhookUrl = $script:TestHookUrl } }
    $e2eCfg = [pscustomobject]@{ InstanceName = 'SQLEXPRESS'; IntervalHours = 6; AlertWebhookKind = 'generic' }
    Write-SebState ([pscustomobject]@{ LastRunUtc = ''; LastResult = 'never'; Pending = @(); Alerts = @{} })
    $cond = New-SebAlertCondition -Key 'data-pass-failed' -Severity 'critical' -Owner 'data' -Message 'e2e'
    Invoke-SebAlertEvaluation -Config $e2eCfg -Owners @('data') -Conditions @($cond)
    Invoke-SebAlertEvaluation -Config $e2eCfg -Owners @('data') -Conditions @($cond)
    Invoke-SebAlertEvaluation -Config $e2eCfg -Owners @('data') -Conditions @()
    $seen = @(Stop-TestListener $hook)
    Assert ($seen.Count -eq 2) "raised once, silent while it persists, resolved once (got $($seen.Count) sends)"
    Assert ((($seen[0].Body | ConvertFrom-Json).notifications[0].event -eq 'raised') -and (($seen[1].Body | ConvertFrom-Json).notifications[0].event -eq 'resolved')) 'in that order'
    Assert (@((Read-SebState).Alerts.PSObject.Properties).Count -eq 0) 'and nothing is left open in state'
    $pub = Get-Content -LiteralPath (Join-Path $alertRoot 'public.json') -Raw | ConvertFrom-Json
    Assert ($null -ne $pub.PSObject.Properties['Alerts']) 'the public summary carries the open-alerts list for the dashboard'

    # Nobody listening: the send fails, the alert stays unsent, and the next run retries.
    $script:TestHookUrl = 'http://127.0.0.1:1/hook'
    Invoke-SebAlertEvaluation -Config $e2eCfg -Owners @('data') -Conditions @($cond)
    Assert ((Read-SebState).Alerts.'data-pass-failed'.LastSentUtc -eq '') 'an undeliverable alert is not marked sent'
    $retry = Start-TestListener -Mode 'http' -Expect 1
    $script:TestHookUrl = ('http://127.0.0.1:{0}/hook' -f $retry.Port)
    Invoke-SebAlertEvaluation -Config $e2eCfg -Owners @('data') -Conditions @($cond)
    $seen = @(Stop-TestListener $retry)
    Assert ($seen.Count -eq 1 -and (($seen[0].Body | ConvertFrom-Json).notifications[0].event -eq 'raised')) 'so the next evaluation delivers it'
    Assert ((Read-SebState).Alerts.'data-pass-failed'.LastSentUtc -ne '') 'and only then is it marked sent'
    $pubOpen = Get-Content -LiteralPath (Join-Path $alertRoot 'public.json') -Raw | ConvertFrom-Json
    Assert (@($pubOpen.Alerts).Count -eq 1 -and $pubOpen.Alerts[0].Key -eq 'data-pass-failed' -and $pubOpen.Alerts[0].Severity -eq 'critical') 'and the dashboard sees it open'
    Assert (((Get-Content -LiteralPath (Join-Path $alertRoot 'public.json') -Raw) -notlike '*127.0.0.1*')) 'the public summary never contains a channel URL'
  }
  finally { Set-Item -Path function:Read-SebAlertSecrets -Value $realSecrets }
}
finally {
  $script:SebConfigDir = $savedConfigDir
  Remove-Item -LiteralPath $alertRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ======================================================================================
# OFFSITE (immutable, S3-compatible)
# ======================================================================================
# ---- OFF-1. SigV4 against AWS's own published examples -------------------------------
$empty = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'
$exSk = 'wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY'
$sigCases = @(
  @('SigV4 test suite: get-vanilla', '5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31', (New-SebSigV4 -Method GET -Path '/' -Headers @{ Host = 'example.amazonaws.com'; 'X-Amz-Date' = '20150830T123600Z' } -PayloadHash $empty -AccessKey 'AKIDEXAMPLE' -SecretKey 'wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY' -Region 'us-east-1' -Service 'service')),
  @('SigV4 test suite: query parameter order', 'b97d918cfa904a5beff61c982a1b6f458b799221646efd99d3219ec94cdf2500', (New-SebSigV4 -Method GET -Path '/' -Query @{ Param2 = 'value2'; Param1 = 'value1' } -Headers @{ Host = 'example.amazonaws.com'; 'X-Amz-Date' = '20150830T123600Z' } -PayloadHash $empty -AccessKey 'AKIDEXAMPLE' -SecretKey 'wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY' -Region 'us-east-1' -Service 'service')),
  @('S3 docs: GET object with Range', 'f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41', (New-SebSigV4 -Method GET -Path '/test.txt' -Headers @{ Host = 'examplebucket.s3.amazonaws.com'; Range = 'bytes=0-9'; 'x-amz-content-sha256' = $empty; 'x-amz-date' = '20130524T000000Z' } -PayloadHash $empty -AccessKey 'AKIAIOSFODNN7EXAMPLE' -SecretKey $exSk -Region 'us-east-1')),
  @('S3 docs: PUT object, $ in the key', '98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd', (New-SebSigV4 -Method PUT -Path '/test$file.text' -Headers @{ Date = 'Fri, 24 May 2013 00:00:00 GMT'; Host = 'examplebucket.s3.amazonaws.com'; 'x-amz-content-sha256' = '44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072'; 'x-amz-date' = '20130524T000000Z'; 'x-amz-storage-class' = 'REDUCED_REDUNDANCY' } -PayloadHash '44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072' -AccessKey 'AKIAIOSFODNN7EXAMPLE' -SecretKey $exSk -Region 'us-east-1')),
  @('S3 docs: GET ?lifecycle (empty query value)', 'fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543', (New-SebSigV4 -Method GET -Path '/' -Query @{ lifecycle = '' } -Headers @{ Host = 'examplebucket.s3.amazonaws.com'; 'x-amz-content-sha256' = $empty; 'x-amz-date' = '20130524T000000Z' } -PayloadHash $empty -AccessKey 'AKIAIOSFODNN7EXAMPLE' -SecretKey $exSk -Region 'us-east-1')),
  @('S3 docs: list objects', '34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7', (New-SebSigV4 -Method GET -Path '/' -Query @{ 'max-keys' = '2'; prefix = 'J' } -Headers @{ Host = 'examplebucket.s3.amazonaws.com'; 'x-amz-content-sha256' = $empty; 'x-amz-date' = '20130524T000000Z' } -PayloadHash $empty -AccessKey 'AKIAIOSFODNN7EXAMPLE' -SecretKey $exSk -Region 'us-east-1')))
foreach ($sc in $sigCases) { Assert ($sc[2].Signature -eq $sc[1]) ("the signature matches AWS's example - " + $sc[0]) }
Assert ((ConvertTo-SebUriEncoded -Text '/a b/c+d/e$f~g.h_i-j' -KeepSlash) -eq '/a%20b/c%2Bd/e%24f~g.h_i-j') 'paths are RFC 3986-encoded, slashes kept'
Assert ((ConvertTo-SebUriEncoded ('caf' + [char]0xE9)) -eq 'caf%C3%A9') 'non-ASCII is percent-encoded as UTF-8'

# ---- OFF-2. pure pieces: plan, lock, addressing, candidates, backlog ----------------
$p = Get-SebUploadPlan -Size 64MB
Assert (-not $p.Multipart) 'up to 64 MB goes in one PUT'
$p = Get-SebUploadPlan -Size (150MB)
Assert ($p.Multipart -and @($p.Parts).Count -eq 3 -and $p.Parts[2].Offset -eq 128MB -and $p.Parts[2].Length -eq 22MB) 'above that: 64 MB parts, the last one the remainder'
$until = [datetime]::SpecifyKind([datetime]'2026-10-25 10:00:00', 'Utc')
Assert (Test-SebOffsiteLock -Headers @{ 'x-amz-object-lock-mode' = 'COMPLIANCE'; 'x-amz-object-lock-retain-until-date' = '2026-10-25T10:00:00.000Z' } -Mode 'COMPLIANCE' -RetainUntilUtc $until) 'a lock read back as asked is accepted'
Assert (-not (Test-SebOffsiteLock -Headers @{ 'x-amz-object-lock-retain-until-date' = '2026-10-25T10:00:00Z' } -Mode 'COMPLIANCE' -RetainUntilUtc $until)) 'no lock mode on the object: refused'
Assert (-not (Test-SebOffsiteLock -Headers @{ 'x-amz-object-lock-mode' = 'GOVERNANCE'; 'x-amz-object-lock-retain-until-date' = '2026-10-25T10:00:00Z' } -Mode 'COMPLIANCE' -RetainUntilUtc $until)) 'a weaker mode than asked: refused'
Assert (-not (Test-SebOffsiteLock -Headers @{ 'x-amz-object-lock-mode' = 'COMPLIANCE'; 'x-amz-object-lock-retain-until-date' = '2026-10-24T10:00:00Z' } -Mode 'COMPLIANCE' -RetainUntilUtc $until)) 'a shorter lock than asked: refused'
Assert (Test-SebOffsiteEndpoint 'https://s3.eu-west-1.amazonaws.com') 'an https endpoint is accepted'
Assert (-not (Test-SebOffsiteEndpoint 'http://s3.example.com')) 'plain http to a remote store is refused'
$aws = Get-SebOffsiteConfig ([pscustomobject]@{ OffsiteEndpoint = 'https://s3.eu-west-1.amazonaws.com'; OffsiteBucket = 'bk' })
$t = Get-SebS3Target -Offsite $aws -Key 'p/H/I/db/hourly/x.bak'
Assert ($t.Host -eq 'bk.s3.eu-west-1.amazonaws.com' -and $t.Path -eq '/p/H/I/db/hourly/x.bak') 'AWS: virtual-hosted addressing'
$minio = Get-SebOffsiteConfig ([pscustomobject]@{ OffsiteEndpoint = 'https://minio.local:9000'; OffsiteBucket = 'bk' })
$t = Get-SebS3Target -Offsite $minio -Key 'k/x.bak'
Assert ($t.Host -eq 'minio.local:9000' -and $t.Path -eq '/bk/k/x.bak') 'others: path-style, port in the Host header'
Assert ($aws.LockMode -eq 'COMPLIANCE' -and $aws.LockDays -eq 30 -and $aws.Prefix -eq 'sqlexpress-backup') 'defaults: COMPLIANCE, 30 days, a fixed prefix'
$cd = Join-Path $env:TEMP ('seb-off-' + [Guid]::NewGuid().ToString('N'))
try {
  $hostDir = Join-Path $cd 'HOST\INST'
  foreach ($rel in @('db\hourly\db_20260925-010000.bak.enc', 'db\hourly\db_20260925-010000.bak.enc.meta.json', 'db\log\db_20260925-011500.trn', 'encryption-key-0123456789abcdef.json', 'db\hourly\notes.txt')) {
    $f = Join-Path $hostDir $rel; [void](New-Item -ItemType Directory -Path (Split-Path -Parent $f) -Force); Set-Content -LiteralPath $f -Value 'x'
  }
  (Get-Item (Join-Path $hostDir 'db\log\db_20260925-011500.trn')).LastWriteTimeUtc = [datetime]'2026-09-25 01:15'
  (Get-Item (Join-Path $hostDir 'db\hourly\db_20260925-010000.bak.enc')).LastWriteTimeUtc = [datetime]'2026-09-25 01:00'
  $cands = @(Get-SebOffsiteCandidates -ShareHostDir $hostDir -Prefix 'pre' -HostLabel 'HOST' -InstanceLabel 'INST')
  $ckeys = @($cands | ForEach-Object { $_.Key })
  Assert ($ckeys -contains 'pre/HOST/INST/db/hourly/db_20260925-010000.bak.enc' -and $ckeys -contains 'pre/HOST/INST/db/hourly/db_20260925-010000.bak.enc.meta.json' -and $ckeys -contains 'pre/HOST/INST/encryption-key-0123456789abcdef.json') 'backups, their sidecars and the key escrow all go offsite, keyed like the share'
  Assert (-not ($ckeys -like '*notes.txt')) 'anything else in the folder does not'
  Assert ($cands[0].Key -like '*db_20260925-010000.bak.enc' -and ([array]::IndexOf($ckeys, 'pre/HOST/INST/db/log/db_20260925-011500.trn') -gt 0)) 'oldest first, so a chain arrives in order'
  $objs = [pscustomobject]@{ 'pre/HOST/INST/db/log/db_20260925-011500.trn' = [pscustomobject]@{ Size = $cands[([array]::IndexOf($ckeys, 'pre/HOST/INST/db/log/db_20260925-011500.trn'))].Size } }
  Assert (@(Get-SebOffsitePending -Candidates $cands -Objects $objs).Count -eq ($cands.Count - 1)) 'what is recorded at the same size is not sent again'
}
finally { Remove-Item -LiteralPath $cd -Recurse -Force -ErrorAction SilentlyContinue }
$now = [datetime]::SpecifyKind([datetime]'2026-09-26 12:00', 'Utc')
$c = @(Get-SebOffsiteConditions -Result ([pscustomobject]@{ Uploaded = 0; Failed = 0; Unlocked = 0; Backlog = 3; OldestPendingUtc = $now.AddHours(-24).ToString('o'); Error = '' }) -BacklogHours 24 -NowUtc $now)
Assert ($c.Count -eq 1 -and $c[0].Key -eq 'offsite-backlog' -and $c[0].Severity -eq 'critical') 'a day-old backlog is critical'
$c = @(Get-SebOffsiteConditions -Result ([pscustomobject]@{ Uploaded = 5; Failed = 0; Unlocked = 0; Backlog = 1; OldestPendingUtc = $now.AddHours(-2).ToString('o'); Error = '' }) -BacklogHours 24 -NowUtc $now)
Assert ($c.Count -eq 0) 'a short backlog after a good run: nothing'
$c = @(Get-SebOffsiteConditions -Result ([pscustomobject]@{ Uploaded = 0; Failed = 1; Unlocked = 1; Backlog = 1; OldestPendingUtc = ''; Error = 'x' }) -BacklogHours 24 -NowUtc $now)
Assert ((@($c | ForEach-Object { $_.Key }) -contains 'offsite-lock-missing') -and (@($c | ForEach-Object { $_.Key }) -contains 'offsite-failed')) 'an unlocked copy is its own critical alert, besides the failure'

# ---- OFF-3. transport, against a loopback fake S3 ------------------------------------
# Checks what matters on the wire: a signature is present, Content-MD5 matches the body,
# every upload asks for a lock, multipart assembles in order. -NoLock makes it behave like a
# bucket without Object Lock (it stores, but HEAD shows no lock).
function Start-FakeS3 {
  param([switch]$NoLock)
  $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $store = [hashtable]::Synchronized(@{})
  $log = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
  $ps = [powershell]::Create()
  [void]$ps.AddScript({
      param($listener, $store, $log, $noLock)
      function ReadLine($s) { $b = New-Object System.Collections.Generic.List[byte]; while ($true) { $x = $s.ReadByte(); if ($x -lt 0) { break }; if ($x -eq 10) { break }; if ($x -ne 13) { $b.Add([byte]$x) } }; return [System.Text.Encoding]::ASCII.GetString($b.ToArray()) }
      function Respond($s, $code, $hdrs, [byte[]]$body) {
        if ($null -eq $body) { $body = New-Object byte[] 0 }
        $t = "HTTP/1.1 $code X`r`nConnection: close`r`nContent-Length: $($body.Length)`r`n"
        foreach ($k in $hdrs.Keys) { $t += "${k}: $($hdrs[$k])`r`n" }
        $h = [System.Text.Encoding]::ASCII.GetBytes($t + "`r`n"); $s.Write($h, 0, $h.Length); $s.Write($body, 0, $body.Length); $s.Flush()
      }
      $md5 = [System.Security.Cryptography.MD5]::Create()
      while ($true) {
        try { $client = $listener.AcceptTcpClient() } catch { break }
        try {
          $s = $client.GetStream()
          $first = ReadLine $s; $hd = @{}
          while (($l = ReadLine $s) -ne '') { $i = $l.IndexOf(':'); $hd[$l.Substring(0, $i).Trim().ToLowerInvariant()] = $l.Substring($i + 1).Trim() }
          if ($hd['expect'] -eq '100-continue') { $c = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n"); $s.Write($c, 0, $c.Length) }
          $len = 0; if ($hd.ContainsKey('content-length')) { $len = [int]$hd['content-length'] }
          $body = New-Object byte[] $len; $got = 0; while ($got -lt $len) { $n = $s.Read($body, $got, $len - $got); if ($n -le 0) { break }; $got += $n }
          $parts = $first.Split(' '); $method = $parts[0]; $url = $parts[1]
          $path = [System.Uri]::UnescapeDataString(($url -split '\?', 2)[0]); $q = @{}
          if ($url.Contains('?')) { foreach ($kv in ($url -split '\?', 2)[1].Split('&')) { $kv2 = $kv.Split('=', 2); $q[$kv2[0]] = $(if ($kv2.Count -gt 1) { [System.Uri]::UnescapeDataString($kv2[1]) } else { '' }) } }
          [void]$log.Add([pscustomobject]@{ Method = $method; Path = $path; Query = $q; Headers = $hd; Size = $len })
          if (-not $hd.ContainsKey('authorization') -or $hd['authorization'] -notlike 'AWS4-HMAC-SHA256 Credential=*') { Respond $s 403 @{} ([System.Text.Encoding]::ASCII.GetBytes('<Error><Code>AccessDenied</Code><Message>unsigned</Message></Error>')); continue }
          if ($hd.ContainsKey('content-md5') -and $hd['content-md5'] -ne [Convert]::ToBase64String($md5.ComputeHash($body))) { Respond $s 400 @{} ([System.Text.Encoding]::ASCII.GetBytes('<Error><Code>BadDigest</Code><Message>md5</Message></Error>')); continue }
          $hex = (($md5.ComputeHash($body) | ForEach-Object { $_.ToString('x2') }) -join '')
          if ($method -eq 'PUT' -and $q.ContainsKey('partNumber')) { $store['part:' + $q['uploadId'] + ':' + $q['partNumber']] = $body; Respond $s 200 @{ ETag = '"' + $hex + '"' } $null }
          elseif ($method -eq 'PUT') {
            if (-not $hd.ContainsKey('x-amz-object-lock-mode') -or -not $hd.ContainsKey('content-md5')) { Respond $s 400 @{} ([System.Text.Encoding]::ASCII.GetBytes('<Error><Code>InvalidRequest</Code><Message>lock and Content-MD5 required</Message></Error>')); continue }
            $store[$path] = @{ Body = $body; Mode = $hd['x-amz-object-lock-mode']; Until = $hd['x-amz-object-lock-retain-until-date'] }; Respond $s 200 @{ ETag = '"' + $hex + '"' } $null
          }
          elseif ($method -eq 'POST' -and $q.ContainsKey('uploads')) { $id = [Guid]::NewGuid().ToString('N'); $store['mp:' + $id] = @{ Path = $path; Mode = $hd['x-amz-object-lock-mode']; Until = $hd['x-amz-object-lock-retain-until-date'] }; Respond $s 200 @{} ([System.Text.Encoding]::ASCII.GetBytes("<InitiateMultipartUploadResult><UploadId>$id</UploadId></InitiateMultipartUploadResult>")) }
          elseif ($method -eq 'POST' -and $q.ContainsKey('uploadId')) {
            $mp = $store['mp:' + $q['uploadId']]; $ms = New-Object System.IO.MemoryStream
            foreach ($m in [regex]::Matches([System.Text.Encoding]::UTF8.GetString($body), '<PartNumber>(\d+)</PartNumber>')) { $pb = $store['part:' + $q['uploadId'] + ':' + $m.Groups[1].Value]; $ms.Write($pb, 0, $pb.Length) }
            $store[$mp.Path] = @{ Body = $ms.ToArray(); Mode = $mp.Mode; Until = $mp.Until }; Respond $s 200 @{} ([System.Text.Encoding]::ASCII.GetBytes('<CompleteMultipartUploadResult><ETag>"x-2"</ETag></CompleteMultipartUploadResult>'))
          }
          elseif ($method -eq 'HEAD') {
            $o = $store[$path]
            if ($null -eq $o) { Respond $s 404 @{} $null; continue }
            $h = @{ ETag = '"x"' }; if (-not $noLock) { $h['x-amz-object-lock-mode'] = $o.Mode; $h['x-amz-object-lock-retain-until-date'] = $o.Until }
            $h2 = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nConnection: close`r`nContent-Length: $($o.Body.Length)`r`n" + (($h.Keys | ForEach-Object { "${_}: $($h[$_])`r`n" }) -join '') + "`r`n"); $s.Write($h2, 0, $h2.Length); $s.Flush()
          }
          elseif ($method -eq 'GET' -and $q['list-type'] -eq '2') {
            $pre = $path.TrimEnd('/') + '/' + $q['prefix']
            $xml = '<ListBucketResult><IsTruncated>false</IsTruncated>'
            foreach ($k in @($store.Keys | Where-Object { $_ -like ($pre + '*') -and $_ -notlike 'part:*' -and $_ -notlike 'mp:*' } | Sort-Object)) { $xml += '<Contents><Key>' + $k.Substring($path.TrimEnd('/').Length + 1) + '</Key><Size>' + $store[$k].Body.Length + '</Size></Contents>' }
            Respond $s 200 @{} ([System.Text.Encoding]::UTF8.GetBytes($xml + '</ListBucketResult>'))
          }
          elseif ($method -eq 'GET') { $o = $store[$path]; if ($null -eq $o) { Respond $s 404 @{} $null } else { Respond $s 200 @{} $o.Body } }
          elseif ($method -eq 'DELETE') { Respond $s 204 @{} $null }
          else { Respond $s 400 @{} $null }
        }
        catch { }
        finally { $client.Close() }
      }
    }).AddArgument($listener).AddArgument($store).AddArgument($log).AddArgument([bool]$NoLock)
  [void]$ps.BeginInvoke()
  return [pscustomobject]@{ Endpoint = ('http://127.0.0.1:{0}' -f ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port); Listener = $listener; Store = $store; Log = $log; Ps = $ps }
}
function Stop-FakeS3($f) { try { $f.Listener.Stop() } catch { }; try { $f.Ps.Stop(); $f.Ps.Dispose() } catch { } }

$offRoot = Join-Path $env:TEMP ('seb-offt-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $offRoot -Force)
$fake = Start-FakeS3
$savedPart = $script:SebS3PartBytes
try {
  $os = Get-SebOffsiteConfig ([pscustomobject]@{ OffsiteEndpoint = $fake.Endpoint; OffsiteBucket = 'bk'; OffsiteLockDays = 30 })
  $cred = @{ AccessKeyId = 'AKIDTEST'; SecretAccessKey = 'secret' }
  $small = Join-Path $offRoot 'small.bak'; $bytes = New-Object byte[] 300000; (New-Object Random 3).NextBytes($bytes); [IO.File]::WriteAllBytes($small, $bytes)
  $until = (Get-Date).ToUniversalTime().AddDays(30)
  $rec = Send-SebOffsiteObject -Offsite $os -Secrets $cred -Key 'pre/H/I/db/hourly/small.bak' -Path $small -RetainUntilUtc $until
  $put = @($fake.Log | Where-Object { $_.Method -eq 'PUT' })[0]
  Assert ($put.Headers['x-amz-object-lock-mode'] -eq 'COMPLIANCE' -and $put.Headers.ContainsKey('x-amz-object-lock-retain-until-date')) 'a single PUT asks for the COMPLIANCE lock and its date'
  Assert ($put.Headers.ContainsKey('content-md5') -and $put.Headers['x-amz-content-sha256'] -match '^[0-9a-f]{64}$') 'with Content-MD5 and the payload hash (the fake checked the MD5 against the body)'
  Assert ($put.Path -eq '/bk/pre/H/I/db/hourly/small.bak') 'path-style to a non-AWS endpoint'
  Assert ([Convert]::ToBase64String($fake.Store['/bk/pre/H/I/db/hourly/small.bak'].Body) -eq [Convert]::ToBase64String($bytes)) 'the stored object is the file, byte for byte'
  Assert (@($fake.Log | Where-Object { $_.Method -eq 'HEAD' }).Count -eq 1) 'and the lock was read back with a HEAD'
  $script:SebS3PartBytes = 100000
  $rec2 = Send-SebOffsiteObject -Offsite $os -Secrets $cred -Key 'pre/H/I/db/hourly/big.bak' -Path $small -RetainUntilUtc $until
  $partPuts = @($fake.Log | Where-Object { $_.Method -eq 'PUT' -and $_.Query.ContainsKey('partNumber') })
  Assert ($partPuts.Count -eq 3) "a larger file goes up in parts ($($partPuts.Count) of 100 KB)"
  $initPost = @($fake.Log | Where-Object { $_.Method -eq 'POST' -and $_.Query.ContainsKey('uploads') })[0]
  Assert ($initPost.Headers['x-amz-object-lock-mode'] -eq 'COMPLIANCE') 'the multipart upload asks for the lock when it starts'
  Assert ([Convert]::ToBase64String($fake.Store['/bk/pre/H/I/db/hourly/big.bak'].Body) -eq [Convert]::ToBase64String($bytes)) 'and reassembles to the identical file'
  $script:SebS3PartBytes = $savedPart
  $listed = @(Get-SebOffsiteList -Offsite $os -Secrets $cred -Prefix 'pre/H/I/')
  Assert ($listed.Count -eq 2 -and @($listed | Where-Object { $_.Size -eq 300000 }).Count -eq 2) 'listing finds both, with their sizes'
  $back = Join-Path $offRoot 'back.bak'
  [void](Invoke-SebS3Request -Offsite $os -Secrets $cred -Method 'GET' -Key 'pre/H/I/db/hourly/big.bak' -OutFile $back)
  Assert ((Get-FileHash $back).Hash -eq (Get-FileHash $small).Hash) 'and a GET brings one back intact'
  $msg = ''; try { [void](Invoke-SebS3Request -Offsite $os -Secrets @{ AccessKeyId = ''; SecretAccessKey = '' } -Method 'PUT' -Key 'x' -BodyBytes ([byte[]](1, 2))) } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*HTTP 400*' -or $msg -like '*HTTP 403*') "a refused request surfaces the store's status and code ($msg)"
}
finally { $script:SebS3PartBytes = $savedPart; Stop-FakeS3 $fake }
# A bucket without Object Lock: the upload "works", but the lock is not there - refused.
$nolock = Start-FakeS3 -NoLock
try {
  $os = Get-SebOffsiteConfig ([pscustomobject]@{ OffsiteEndpoint = $nolock.Endpoint; OffsiteBucket = 'bk' })
  $msg = ''; try { [void](Send-SebOffsiteObject -Offsite $os -Secrets @{ AccessKeyId = 'A'; SecretAccessKey = 'S' } -Key 'k/x.bak' -Path (Join-Path $offRoot 'small.bak') -RetainUntilUtc ((Get-Date).ToUniversalTime().AddDays(30))) } catch { $msg = $_.Exception.Message }
  Assert ($msg -like 'SEB_OFFSITE_UNLOCKED*Object Lock*') 'a copy stored without its lock is an error, never a quiet success'
}
finally { Stop-FakeS3 $nolock; Remove-Item -LiteralPath $offRoot -Recurse -Force -ErrorAction SilentlyContinue }

# ======================================================================================
# ENCRYPTION
# ======================================================================================
$encRoot = Join-Path $env:TEMP ('seb-enc-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $encRoot -Force)
try {
  # ---- ENC-0. the .NET Framework 4.7.2 preflight -------------------------------------------
  # CryptoStream's leaveOpen constructor (the file cipher) and Rfc2898DeriveBytes' HashAlgorithmName
  # constructor (the passphrase KDF) first shipped in .NET Framework 4.7.2, Release 461808, while
  # the rest of the tool needs only 4.x. A recovery host older than that has to hear so before it
  # imports a key - not as a constructor-not-found error halfway through a restore.
  $threw = $false; try { Assert-SebDotNet -ReleaseReader { 400000 } } catch { $threw = $true }
  Assert $threw 'preflight rejects .NET below 4.7.2 (Release 400000)'
  $threw = $false; try { Assert-SebDotNet -ReleaseReader { $null } } catch { $threw = $true }
  Assert $threw 'preflight rejects a missing .NET Release key'
  $ok = $true; try { Assert-SebDotNet -ReleaseReader { 461808 } } catch { $ok = $false }
  Assert $ok 'preflight passes at exactly 4.7.2 (Release 461808)'
  # The two $threw rejections above are weak on their own: any undefined command throws too,
  # so a bare it-threw check cannot tell the real preflight from a typo. These read the message,
  # which only the real preflight produces, and pin the floor from both sides of 461808.
  $msg = ''; try { Assert-SebDotNet -ReleaseReader { 400000 } } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*.NET Framework 4.7.2 or later*' -and $msg -like '*Release=400000*') "a refusal names what is needed and the Release it found ($msg)"
  $msg = ''; try { Assert-SebDotNet -ReleaseReader { $null } } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*.NET Framework 4.7.2 or later*' -and $msg -like '*Release=none*') "and a host with no Release key at all is reported as none ($msg)"
  $msg = ''; try { Assert-SebDotNet -ReleaseReader { 461807 } } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*Release=461807*') 'one Release short of 4.7.2 (461807) is still refused'
  $ok = $true; try { Assert-SebDotNet -ReleaseReader { 533509 } } catch { $ok = $false }
  Assert $ok 'a newer .NET Framework passes too (4.8.1, Release 533509)'
  # The real read must be exactly what the registry holds - a mistyped key would read as "no .NET"
  # and refuse every host - and with no reader given, this host's own value decides.
  $direct = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name 'Release' -ErrorAction SilentlyContinue).Release
  Assert ((Get-SebDotNetRelease) -eq $direct) "the default reader gives the registry's NDP\v4\Full Release ($direct)"
  $msg = ''; try { Assert-SebDotNet } catch { $msg = $_.Exception.Message }
  if ($null -ne $direct -and $direct -ge 461808) { Assert ($msg -eq '') "with no reader given, this host (Release $direct) passes" }
  else { Assert ($msg -like '*4.7.2*') "with no reader given, this host (Release $direct) is refused" }

  # ---- ENC-1. the file format: round trip, and nothing tampered gets through -----------
  $dek = New-SebRandomBytes 32
  $ring = @{ (Get-SebKeyId $dek) = $dek }
  Assert ((Get-SebKeyId $dek) -match '^[0-9a-f]{16}$') 'a key id is 16 hex characters'
  $plainF = Join-Path $encRoot 'db_20260925-010000.bak'
  $data = New-Object byte[] (2621440 + 7)   # 2.5 MB + a few: several chunks and a ragged end
  (New-Object Random 11).NextBytes($data)
  [IO.File]::WriteAllBytes($plainF, $data)
  Protect-SebFile -Source $plainF -Destination "$plainF.enc" -Key $dek
  Assert ((Get-Item "$plainF.enc").Length -eq ($data.Length + 42 + 32 + (16 - $data.Length % 16))) 'the encrypted file is header + empty context + padded ciphertext + tag, nothing more'
  Assert ((Get-SebEncryptedKeyId "$plainF.enc") -eq (Get-SebKeyId $dek)) 'the header names the key it was written with'
  $raw = [IO.File]::ReadAllBytes("$plainF.enc")
  Assert (-not ([System.Text.Encoding]::ASCII.GetString($raw, 74, 64) -eq [System.Text.Encoding]::ASCII.GetString($data, 32, 64))) 'the body is not the plaintext'
  Unprotect-SebFile -Source "$plainF.enc" -Destination "$plainF.back" -Keyring $ring
  Assert ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$plainF.back").Hash) 'decrypting gives back the identical file (multi-chunk)'
  [IO.File]::WriteAllBytes("$encRoot\empty.bak", (New-Object byte[] 0))
  Protect-SebFile -Source "$encRoot\empty.bak" -Destination "$encRoot\empty.bak.enc" -Key $dek
  Unprotect-SebFile -Source "$encRoot\empty.bak.enc" -Destination "$encRoot\empty.back" -Keyring $ring
  Assert ((Get-Item "$encRoot\empty.back").Length -eq 0) 'an empty file round-trips too'
  foreach ($case in @(@('body', 5000), @('header', 12), @('tag', -3))) {
    $t = [IO.File]::ReadAllBytes("$plainF.enc")
    $at = $case[1]; if ($at -lt 0) { $at = $t.Length + $at }
    $t[$at] = $t[$at] -bxor 0x40
    [IO.File]::WriteAllBytes("$encRoot\t.enc", $t)
    $refused = $false
    try { Unprotect-SebFile -Source "$encRoot\t.enc" -Destination "$encRoot\t.out" -Keyring $ring } catch { $refused = $true }
    Assert ($refused -and -not (Test-Path "$encRoot\t.out")) "a flipped bit in the $($case[0]) is refused, and nothing is written"
  }
  $t = [IO.File]::ReadAllBytes("$plainF.enc"); [IO.File]::WriteAllBytes("$encRoot\tr.enc", $t[0..($t.Length - 17)])
  $refused = $false; try { Unprotect-SebFile -Source "$encRoot\tr.enc" -Destination "$encRoot\tr.out" -Keyring $ring } catch { $refused = $true }
  Assert $refused 'a truncated file is refused'
  $msg = ''; try { Unprotect-SebFile -Source "$plainF.enc" -Destination "$encRoot\nk.out" -Keyring @{} } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*key*ImportEncryptionKey*') 'a missing key says which one, and how to get it back'
  $msg = ''; try { Unprotect-SebFile -Source $plainF -Destination "$encRoot\np.out" -Keyring $ring } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*not an encrypted backup*') 'a plain file handed to decryption is named as such'

  # ---- ENC-1b. SEBENC02: the authenticated context block -------------------------------
  $ctxLine = Get-SebEncContextLine @{ Host = 'H'; Instance = 'I'; Db = 'APPDB'; PlainName = 'APPDB_20261029-120000.bak'; SidecarHash = '-' }
  Assert ($ctxLine -ceq 'seb-ctx-v1|H|I|APPDB|APPDB_20261029-120000.bak|-') 'the context line has the exact seb-ctx-v1 shape'
  $cp = ConvertFrom-SebEncContextLine $ctxLine
  Assert ($cp.Host -eq 'H' -and $cp.Instance -eq 'I' -and $cp.Db -eq 'APPDB' -and $cp.PlainName -eq 'APPDB_20261029-120000.bak' -and $cp.Sidecar -eq '-') 'the context line parses back to its five fields'
  foreach ($bad in @('seb-ctx-v1|H|I|APPDB|x', 'seb-ctx-v1|H|I|APPDB|x|-|extra', 'seb-ctx-v2|H|I|APPDB|x|-', '')) {
    $m = ''; try { [void](ConvertFrom-SebEncContextLine $bad) } catch { $m = $_.Exception.Message }
    Assert ($m -like '*seb-ctx-v1*5 fields*') "a malformed context line is refused with a clear message ('$bad')"
  }
  foreach ($k in @('Host', 'Instance', 'Db', 'PlainName', 'SidecarHash')) {
    foreach ($ch in @('|', "`n")) {
      $h = @{ Host = 'H'; Instance = 'I'; Db = 'APPDB'; PlainName = 'x.bak'; SidecarHash = '-' }; $h[$k] = "a${ch}b"
      $m = ''; try { [void](Get-SebEncContextLine $h) } catch { $m = $_.Exception.Message }
      Assert ($m -like "*$k*pipe or a line break*") "a $k containing a separator or line break is refused"
    }
  }
  $ctxB = [System.Text.Encoding]::UTF8.GetBytes($ctxLine)
  Protect-SebFile -Source $plainF -Destination "$plainF.v2" -Key $dek -Context $ctxB
  $v2 = [IO.File]::ReadAllBytes("$plainF.v2")
  Assert ([System.Text.Encoding]::ASCII.GetString($v2, 0, 8) -ceq 'SEBENC02') 'a file written with a context is SEBENC02'
  Assert ((($v2[40] * 256) + $v2[41]) -eq $ctxB.Length) 'ctxLen is a big-endian uint16 at offset 40'
  Assert ([System.Text.Encoding]::UTF8.GetString($v2, 42, $ctxB.Length) -ceq $ctxLine) 'the context follows ctxLen, in the clear'
  Assert ($v2.Length -eq ($data.Length + 42 + $ctxB.Length + 32 + (16 - $data.Length % 16))) 'v2 is header + ctxLen + ctx + padded ciphertext + tag'
  Assert ((Get-SebEncryptedKeyId "$plainF.v2") -eq (Get-SebKeyId $dek)) 'a v2 header names its key'
  Unprotect-SebFile -Source "$plainF.v2" -Destination "$plainF.v2back" -Keyring $ring -SkipContextCheck
  Assert ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$plainF.v2back").Hash) 'a multi-chunk v2 file decrypts to the identical bytes (hash match)'
  # the MAC covers magic | keyId | IV | ctxLen | ctx | ciphertext: an independent recomputation must equal the tag
  $mk = Get-SebSubKey -Master $dek -Label 'seb-file-mac-v1'
  $hm = New-Object System.Security.Cryptography.HMACSHA256(, $mk)
  $recomputed = $hm.ComputeHash($v2, 0, $v2.Length - 32); $hm.Dispose()
  $tagV2 = New-Object byte[] 32; [Array]::Copy($v2, $v2.Length - 32, $tagV2, 0, 32)
  Assert (Test-SebFixedTimeEqual $recomputed $tagV2) 'the tag is HMAC-SHA256 over every byte before it, context included'
  # flip one byte in each authenticated region: all must be refused, and nothing written
  foreach ($case in @(@('ctx first byte', 42), @('ctx last byte', (42 + $ctxB.Length - 1)), @('ctxLen low byte', 41), @('ctxLen high byte', 40), @('magic', 7), @('keyId', 12), @('IV', 30), @('ciphertext', (42 + $ctxB.Length + 100)))) {
    $t = [byte[]]$v2.Clone(); $t[$case[1]] = $t[$case[1]] -bxor 0x01
    [IO.File]::WriteAllBytes("$encRoot\v2t.enc", $t)
    if (Test-Path "$encRoot\v2t.out") { Remove-Item "$encRoot\v2t.out" -Force }
    $refused = $false; $m = ''
    try { Unprotect-SebFile -Source "$encRoot\v2t.enc" -Destination "$encRoot\v2t.out" -Keyring $ring } catch { $refused = $true; $m = $_.Exception.Message }
    Assert ($refused -and -not (Test-Path "$encRoot\v2t.out")) "a flipped byte in the v2 $($case[0]) is refused and nothing is written ($m)"
  }
  $t = [byte[]]$v2.Clone(); $t[41] = $t[41] -bxor 0x01; [IO.File]::WriteAllBytes("$encRoot\v2t.enc", $t)
  $m = ''; try { Unprotect-SebFile -Source "$encRoot\v2t.enc" -Destination "$encRoot\v2t.out" -Keyring $ring } catch { $m = $_.Exception.Message }
  Assert ($m -like '*integrity check*') 'a changed ctxLen is caught by the integrity check, not by a decrypt error'
  # a context swapped for another well-formed one (same length) is the relocation attack: refused
  $other = [System.Text.Encoding]::UTF8.GetBytes((Get-SebEncContextLine @{ Host = 'X'; Instance = 'I'; Db = 'APPDB'; PlainName = 'APPDB_20261029-120000.bak'; SidecarHash = '-' }))
  $t = [byte[]]$v2.Clone(); [Array]::Copy($other, 0, $t, 42, $other.Length); [IO.File]::WriteAllBytes("$encRoot\v2t.enc", $t)
  $m = ''; try { Unprotect-SebFile -Source "$encRoot\v2t.enc" -Destination "$encRoot\v2t.out" -Keyring $ring } catch { $m = $_.Exception.Message }
  Assert ($m -like '*integrity check*') 'swapping in another valid context block is refused'
  # the downgrade attack: relabel this v2 file as SEBENC01 so a reader skips the context block. The magic is
  # inside the MAC, so the stored tag no longer matches and it is refused - the context cannot be stripped by
  # renaming the format. ASCII '2' (0x32) xor 0x03 -> '1' (0x31), so the 8-byte magic becomes SEBENC01.
  $t = [byte[]]$v2.Clone(); $t[7] = $t[7] -bxor 0x03
  Assert ([System.Text.Encoding]::ASCII.GetString($t, 0, 8) -ceq 'SEBENC01') 'the forged magic really reads SEBENC01 (a valid, older magic)'
  [IO.File]::WriteAllBytes("$encRoot\v2t.enc", $t)
  if (Test-Path "$encRoot\v2t.out") { Remove-Item "$encRoot\v2t.out" -Force }
  $m = ''; try { Unprotect-SebFile -Source "$encRoot\v2t.enc" -Destination "$encRoot\v2t.out" -Keyring $ring } catch { $m = $_.Exception.Message }
  Assert (($m -like '*integrity check*') -and -not (Test-Path "$encRoot\v2t.out")) 'a v2 file relabeled as v1 (SEBENC01) is caught by the MAC, not read without its context'
  # empty and absent context both stay SEBENC02 and round-trip
  foreach ($cc in @((New-Object byte[] 0), $null)) {
    Protect-SebFile -Source $plainF -Destination "$encRoot\e2.enc" -Key $dek -Context $cc
    $e2 = [IO.File]::ReadAllBytes("$encRoot\e2.enc")
    Assert ([System.Text.Encoding]::ASCII.GetString($e2, 0, 8) -ceq 'SEBENC02' -and $e2[40] -eq 0 -and $e2[41] -eq 0) 'an empty or absent context is a zero-length SEBENC02 context'
    Unprotect-SebFile -Source "$encRoot\e2.enc" -Destination "$encRoot\e2.out" -Keyring $ring -SkipContextCheck
    Assert ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$encRoot\e2.out").Hash) 'an empty-context v2 file round-trips'
  }
  Protect-SebFile -Source "$encRoot\empty.bak" -Destination "$encRoot\e3.enc" -Key $dek -Context $ctxB
  Unprotect-SebFile -Source "$encRoot\e3.enc" -Destination "$encRoot\e3.out" -Keyring $ring -SkipContextCheck
  Assert ((Get-Item "$encRoot\e3.out").Length -eq 0) 'an empty plaintext with a context round-trips'
  # a context longer than 255 bytes exercises the big-endian HIGH byte of ctxLen at offset 40
  $longCtx = [System.Text.Encoding]::UTF8.GetBytes((Get-SebEncContextLine @{ Host = 'H'; Instance = 'I'; Db = 'APPDB'; PlainName = ('A' * 300 + '.bak'); SidecarHash = '-' }))
  Assert ($longCtx.Length -gt 255) 'the long context really exceeds one length byte'
  Protect-SebFile -Source $plainF -Destination "$encRoot\lc.enc" -Key $dek -Context $longCtx
  $lc = [IO.File]::ReadAllBytes("$encRoot\lc.enc")
  Assert (($lc[40] -ne 0) -and (((($lc[40] * 256) + $lc[41])) -eq $longCtx.Length)) 'ctxLen high byte carries the length past 255'
  Unprotect-SebFile -Source "$encRoot\lc.enc" -Destination "$encRoot\lc.out" -Keyring $ring -SkipContextCheck
  Assert ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$encRoot\lc.out").Hash) 'a v2 file with a >255-byte context round-trips'
  # v1 back-compat: build a SEBENC01 file by hand (the layout older versions wrote) and read it
  $v1Enc = Get-SebSubKey -Master $dek -Label 'seb-file-enc-v1'
  $aes1 = [System.Security.Cryptography.Aes]::Create(); $aes1.KeySize = 256; $aes1.Mode = 'CBC'; $aes1.Padding = 'PKCS7'; $aes1.Key = $v1Enc; $aes1.GenerateIV()
  $ct1 = $aes1.CreateEncryptor().TransformFinalBlock($data, 0, $data.Length)
  $v1Body = [byte[]]([System.Text.Encoding]::ASCII.GetBytes('SEBENC01' + (Get-SebKeyId $dek)) + $aes1.IV + $ct1)
  $hm = New-Object System.Security.Cryptography.HMACSHA256(, $mk); $v1Tag = $hm.ComputeHash($v1Body); $hm.Dispose(); $aes1.Dispose()
  [IO.File]::WriteAllBytes("$encRoot\legacy.enc", [byte[]]($v1Body + $v1Tag))
  Assert ((Get-SebEncryptedKeyId "$encRoot\legacy.enc") -eq (Get-SebKeyId $dek)) 'Get-SebEncryptedKeyId still reads a v1 header'
  Unprotect-SebFile -Source "$encRoot\legacy.enc" -Destination "$encRoot\legacy.out" -Keyring $ring
  Assert ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$encRoot\legacy.out").Hash) 'a SEBENC01 file still decrypts to the identical bytes'
  foreach ($at in @(12, 45, 5000)) {
    $t = [IO.File]::ReadAllBytes("$encRoot\legacy.enc"); $t[$at] = $t[$at] -bxor 0x40; [IO.File]::WriteAllBytes("$encRoot\legacyt.enc", $t)
    $refused = $false; try { Unprotect-SebFile -Source "$encRoot\legacyt.enc" -Destination "$encRoot\legacyt.out" -Keyring $ring } catch { $refused = $true }
    Assert ($refused -and -not (Test-Path "$encRoot\legacyt.out")) "a tampered SEBENC01 file (byte $at) is still refused"
  }

  # ---- ENC-1c. restore cross-check: the context must say where the file really is ----------
  $share = Join-Path $encRoot 'share'
  $slotDir = Join-Path $share 'H\I\APPDB\hourly'
  [void](New-Item -ItemType Directory -Path $slotDir -Force)
  $encPath = Join-Path $slotDir 'APPDB_20261029-120000.bak.enc'
  $metaPath = Get-SebSidecarName $encPath
  [IO.File]::WriteAllBytes($metaPath, [System.Text.Encoding]::ASCII.GetBytes('{"Hash":"abc"}'))
  $metaHash = Get-SebSha256Hex ([IO.File]::ReadAllBytes($metaPath))
  $ctxS = [System.Text.Encoding]::UTF8.GetBytes((Get-SebEncContextLine @{ Host = 'H'; Instance = 'I'; Db = 'APPDB'; PlainName = 'APPDB_20261029-120000.bak'; SidecarHash = $metaHash }))
  Protect-SebFile -Source $plainF -Destination $encPath -Key $dek -Context $ctxS
  $exp = @{ Host = 'H'; Instance = 'I'; Db = 'APPDB' }
  Unprotect-SebFile -Source $encPath -Destination "$encRoot\ok.out" -Keyring $ring -Expected $exp
  Assert ((Test-Path "$encRoot\ok.out") -and ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$encRoot\ok.out").Hash)) 'a v2 file whose context matches its slot restores'
  foreach ($bad in @(@{ Host = 'H'; Instance = 'I'; Db = 'OTHERDB' }, @{ Host = 'H'; Instance = 'OTHERI'; Db = 'APPDB' }, @{ Host = 'OTHERH'; Instance = 'I'; Db = 'APPDB' })) {
    $ref = $false; $m = ''
    try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\bad.out" -Keyring $ring -Expected $bad } catch { $ref = $true; $m = $_.Exception.Message }
    Assert ($ref -and -not (Test-Path "$encRoot\bad.out")) "a relocated v2 file (wrong slot $($bad.Host)/$($bad.Instance)/$($bad.Db)) is refused and nothing is written ($m)"
  }
  # $Expected = $null: slot not checked, but name + sidecar still are
  Unprotect-SebFile -Source $encPath -Destination "$encRoot\nullexp.out" -Keyring $ring
  Assert (Test-Path "$encRoot\nullexp.out") 'with no expected slot a file whose name and sidecar match still restores'
  # renamed file: the plain name in the context no longer matches
  $renamed = Join-Path $slotDir 'APPDB_20261029-130000.bak.enc'
  Copy-Item $encPath $renamed; Copy-Item $metaPath (Get-SebSidecarName $renamed)
  $ref = $false; try { Unprotect-SebFile -Source $renamed -Destination "$encRoot\rn.out" -Keyring $ring -Expected $exp } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path "$encRoot\rn.out")) 'a renamed v2 file is refused (plain name mismatch)'
  $ref = $false; try { Unprotect-SebFile -Source $renamed -Destination "$encRoot\rn2.out" -Keyring $ring } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path "$encRoot\rn2.out")) 'a renamed v2 file is refused even with no expected slot'
  # a .zip.enc strips both suffixes
  $zEnc = Join-Path $slotDir 'APPDB_20261029-120000.bak.zip.enc'
  Protect-SebFile -Source $plainF -Destination $zEnc -Key $dek -Context $ctxS
  [IO.File]::WriteAllBytes((Get-SebSidecarName $zEnc), [IO.File]::ReadAllBytes($metaPath))
  Unprotect-SebFile -Source $zEnc -Destination "$encRoot\z.out" -Keyring $ring -Expected $exp
  Assert (Test-Path "$encRoot\z.out") 'a .bak.zip.enc whose context names the .bak restores (.enc then .zip stripped)'
  # sidecar substituted -> refuse
  [IO.File]::WriteAllBytes($metaPath, [System.Text.Encoding]::ASCII.GetBytes('{"Hash":"EVIL"}'))
  $ref = $false; try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\sw.out" -Keyring $ring -Expected $exp } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path "$encRoot\sw.out")) 'a v2 file whose sidecar was substituted is refused'
  # sidecar deleted -> refuse
  Remove-Item $metaPath -Force
  $ref = $false; try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\ns.out" -Keyring $ring -Expected $exp } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path "$encRoot\ns.out")) 'a v2 file whose bound sidecar is missing is refused'
  $ref = $false; try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\ns2.out" -Keyring $ring } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path "$encRoot\ns2.out")) 'a missing bound sidecar is refused even with no expected slot'
  # a v1 file ignores -Expected entirely
  Unprotect-SebFile -Source "$encRoot\legacy.enc" -Destination "$encRoot\legacy2.out" -Keyring $ring -Expected @{ Host = 'Z'; Instance = 'Z'; Db = 'Z' }
  Assert (Test-Path "$encRoot\legacy2.out") 'a v1 file ignores -Expected (it carries no context)'
  # the slot discriminator
  $slot = Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\hourly\APPDB_20261029-120000.bak.enc" -SharePath $share
  Assert ($slot.Db -eq 'APPDB' -and $slot.Host -eq 'H' -and $slot.Instance -eq 'I') 'a file under the share layout resolves to its slot'
  foreach ($k in @('hourly', 'daily', 'diff', 'log')) {
    Assert ($null -ne (Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\$k\x.bak" -SharePath "$share\")) "kind $k is a valid slot (trailing slash on the share tolerated)"
  }
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$encRoot\loose\x.bak.enc" -SharePath $share)) 'a file outside the share layout resolves to no slot (lone)'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\other\x.bak.enc" -SharePath $share)) 'an unknown KIND folder resolves to no slot'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\deep\H\I\APPDB\hourly\x.bak.enc" -SharePath $share)) 'a deeper path is not mistaken for a slot (no parent-walk)'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\H\I\hourly\x.bak.enc" -SharePath $share)) 'a path one level short is not a slot'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\hourly\..\..\x.bak" -SharePath $share)) 'a dot-dot path is not a slot'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\H\I\..\hourly\x.bak.enc" -SharePath $share)) 'a dot-dot at the database position is caught by the dot-dot guard, not just by the segment count (exactly 5 segments)'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "${share}X\H\I\APPDB\hourly\x.bak" -SharePath $share)) 'a sibling folder sharing the share name prefix is not under the share'
  Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\hourly\x.bak" -SharePath '')) 'no share path resolves to no slot'
  # the REAL restore path: Resolve-SebRestoreSource derives the slot from the path and enforces it
  [IO.File]::WriteAllBytes($metaPath, [System.Text.Encoding]::ASCII.GetBytes('{"Hash":"abc"}'))
  $stage = Join-Path $encRoot 'stage'
  $okSrc = Resolve-SebRestoreSource -File $encPath -StagingDir $stage -Keyring $ring -SharePath $share
  Assert ((Test-Path $okSrc) -and ((Get-FileHash $plainF).Hash -eq (Get-FileHash $okSrc).Hash)) 'Resolve-SebRestoreSource restores a file that sits in its own slot'
  $wrongDir = Join-Path $share 'H\I\OTHERDB\hourly'
  [void](New-Item -ItemType Directory -Path $wrongDir -Force)
  $moved = Join-Path $wrongDir 'APPDB_20261029-120000.bak.enc'
  Copy-Item $encPath $moved; Copy-Item $metaPath (Get-SebSidecarName $moved)
  $stage2 = Join-Path $encRoot 'stage2'
  $ref = $false; try { [void](Resolve-SebRestoreSource -File $moved -StagingDir $stage2 -Keyring $ring -SharePath $share) } catch { $ref = $true }
  Assert ($ref -and -not (Test-Path (Join-Path $stage2 'APPDB_20261029-120000.bak'))) 'Resolve-SebRestoreSource refuses a v2 file moved into another database slot, and writes nothing'
  # an empty-context v2 file (written before context binding was wired in) restores through the ENFORCING
  # path - no -SkipContextCheck - because ctxLen 0 is MAC-covered and there is nothing to verify. It must
  # not be refused: every production backup is empty-context until the encrypt side binds it.
  Protect-SebFile -Source $plainF -Destination "$encRoot\noctx.enc" -Key $dek
  Unprotect-SebFile -Source "$encRoot\noctx.enc" -Destination "$encRoot\noctx.out" -Keyring $ring
  Assert ((Test-Path "$encRoot\noctx.out") -and ((Get-FileHash $plainF).Hash -eq (Get-FileHash "$encRoot\noctx.out").Hash)) 'an empty-context v2 file restores through the enforcing path (interim pre-binding state), not refused'

  # ---- ENC-2. escrow and recovery key -------------------------------------------------
  $rk = New-SebRandomBytes 32
  $rkText = Format-SebRecoveryKey $rk
  Assert ($rkText -match '^([0-9A-F]{8}-){7}[0-9A-F]{8}$') "the recovery key prints as 8 groups of 8 hex ($rkText)"
  Assert ([Convert]::ToBase64String((ConvertFrom-SebRecoveryKey ($rkText.ToLower() -replace '-', ' '))) -eq [Convert]::ToBase64String($rk)) 'and reads back with any case, dashes or spaces'
  $threw = $false; try { [void](ConvertFrom-SebRecoveryKey 'ABCD') } catch { $threw = $true }
  Assert $threw 'a malformed recovery key is refused'
  $esc = New-SebEscrow -DataKey $dek -Passphrase 'a long enough passphrase' -RecoveryKey $rk -Iterations 2000 -InstanceLabel 'SQLEXPRESS'
  $escJson = ($esc | ConvertTo-Json) | ConvertFrom-Json   # as it really travels, via the share
  Assert ($escJson.KeyId -eq (Get-SebKeyId $dek) -and $escJson.Kdf -eq 'PBKDF2-SHA256' -and $escJson.Iterations -eq 2000) 'the escrow records the key id and how its key is derived'
  Assert (((ConvertTo-Json $esc) -notlike ('*' + [Convert]::ToBase64String($dek) + '*'))) 'the escrow never contains the data key itself'
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escJson -Passphrase 'a long enough passphrase')) -eq (Get-SebKeyId $dek)) 'the passphrase opens it'
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escJson -RecoveryKey $rkText)) -eq (Get-SebKeyId $dek)) 'so does the recovery key'
  $msg = ''; try { [void](Open-SebEscrow -Escrow $escJson -Passphrase 'a long enough passphrasE') } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*does not open*') 'a wrong passphrase is refused (never a wrong key)'
  $msg = ''; try { [void](Open-SebEscrow -Escrow $escJson -RecoveryKey (Format-SebRecoveryKey (New-SebRandomBytes 32))) } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*does not open*') 'a wrong recovery key is refused'
  $threw = $false; try { [void](New-SebEscrow -DataKey $dek -Passphrase 'short' -RecoveryKey $rk) } catch { $threw = $true }
  Assert $threw 'a passphrase under 12 characters is refused'
  $big = New-SebEscrow -DataKey $dek -Passphrase 'a long enough passphrase' -RecoveryKey $rk
  Assert ($big.Iterations -eq 600000) 'the default is 600,000 PBKDF2 rounds'

  # ---- ENC-2a. the passphrase KEK is STANDARD PBKDF2, pinned to a known-answer vector ----
  # ENC-2 above only proves the passphrase KEK agrees with itself in one process. A regression
  # that derived a self-consistent but NON-standard key - e.g. the passphrase bound to a
  # byte[]/char[] overload of Rfc2898DeriveBytes by PowerShell coercion instead of the standard
  # string path - would still wrap and unwrap here, pass every test above, and record
  # Kdf='PBKDF2-SHA256' in the escrow, yet be undecryptable on the DR machine. Pin the
  # derivation to a published vector so it cannot silently drift. Vector: RFC 7914 section 11
  # (PBKDF2-HMAC-SHA256, 'passwordPASSWORDpassword', salt ASCII 'saltSALT..salt', 4096, 32 bytes).
  $katSalt = [System.Text.Encoding]::ASCII.GetBytes('saltSALTsaltSALTsaltSALTsaltSALTsalt')
  $katKey = Get-SebPassphraseKek -Passphrase 'passwordPASSWORDpassword' -Salt $katSalt -Iterations 4096
  $katHex = ($katKey | ForEach-Object { $_.ToString('x2') }) -join ''
  Assert ($katKey.Length -eq 32) 'the passphrase KEK is a 32-byte key'
  Assert ($katHex -eq '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1') "the passphrase KEK is standard PBKDF2-HMAC-SHA256 (RFC 7914 section 11 vector), so a set encrypted here opens on any other machine; got $katHex"
  $katOff = Get-SebPassphraseKek -Passphrase 'passwordPASSWORDpassword' -Salt $katSalt -Iterations 4097
  $katOffHex = ($katOff | ForEach-Object { $_.ToString('x2') }) -join ''
  Assert ($katOffHex -ne '348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1') 'a key derived with other parameters does not match the vector (the known-answer check actually distinguishes, so it would fail on a drifted derivation)'

  # ---- ENC-2b. import opens a whitespace-bearing or ambiguous credential ---------------
  # The escrow is wrapped with the passphrase exactly as set - setup never trims it - so
  # import must hand over the raw passphrase, and a credential that is 64 hex characters is
  # indistinguishable from a recovery key. Open-SebEscrowEither tries the recovery key
  # first, then the passphrase, so neither mistake loses the backups on a rebuilt server.
  $wsPass = '  pass with edge spaces  '
  $wsEsc = (New-SebEscrow -DataKey $dek -Passphrase $wsPass -RecoveryKey $rk -Iterations 2000 | ConvertTo-Json) | ConvertFrom-Json
  Assert ((Get-SebKeyId (Open-SebEscrowEither -Escrow $wsEsc -Passphrase $wsPass)) -eq (Get-SebKeyId $dek)) 'an edge-whitespace passphrase opens with the raw value it was set with'
  $msg = ''; try { [void](Open-SebEscrowEither -Escrow $wsEsc -Passphrase $wsPass.Trim()) } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*does not open*') 'and the trimmed form does NOT open it - why import must never .Trim the passphrase'
  $hexPass = '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'   # 64 hex, but it is the PASSPHRASE
  $hexEsc = (New-SebEscrow -DataKey $dek -Passphrase $hexPass -RecoveryKey $rk -Iterations 2000 | ConvertTo-Json) | ConvertFrom-Json
  Assert ((Get-SebKeyId (Open-SebEscrowEither -Escrow $hexEsc -RecoveryKey $hexPass)) -eq (Get-SebKeyId $dek)) 'a 64-hex passphrase, handed over as a recovery key, still opens via the passphrase fallback'
  Assert ((Get-SebKeyId (Open-SebEscrowEither -Escrow $escJson -RecoveryKey $rkText -Passphrase 'the wrong passphrase')) -eq (Get-SebKeyId $dek)) 'the recovery key is tried first, so it opens even beside a wrong passphrase'
  $msg = ''; try { [void](Open-SebEscrowEither -Escrow $escJson -RecoveryKey (Format-SebRecoveryKey (New-SebRandomBytes 32)) -Passphrase 'the wrong passphrase') } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*does not open*') 'a wrong recovery key and a wrong passphrase together are still refused'

  # ---- ENC-2c. escrow hardening: Version 2, the iteration ceiling, NFC passphrases -----------
  Assert ($big.Version -eq 2) 'a new escrow is Version 2'

  # The escrow is read back from the share, so how many PBKDF2 rounds to run is untrusted input: a
  # tampered 2^31-1 would keep the derivation busy for hours (a denial of service, never a way in - a
  # wrong key still fails the HMAC). The refusal has to come BEFORE any derivation, which the real
  # derivation cannot show, so it is stood in for and counted. That also turns a regression into an
  # immediate failure instead of an hours-long hang of this suite.
  $kdfSeen = New-Object System.Collections.ArrayList
  $kdfReal = ${function:Get-SebPassphraseKek}
  try {
    ${function:Get-SebPassphraseKek} = { param([string]$Passphrase, [byte[]]$Salt, [int]$Iterations, [switch]$NormalizeNfc) [void]$kdfSeen.Add($Iterations); , (New-Object byte[] 32) }
    $tampered = $big.PSObject.Copy(); $tampered.Iterations = 2147483647
    $msg = ''; try { [void](Open-SebEscrow -Escrow $tampered -Passphrase 'a long enough passphrase') } catch { $msg = $_.Exception.Message }
    Assert ($msg -match 'range|iteration') 'an escrow with 2^31-1 iterations is rejected, not derived'
    Assert ($msg -ceq 'escrow iteration count 2147483647 is outside the accepted range (max 2500000) - it may be corrupt or tampered') "  with a message that names the count and the limit ($msg)"
    Assert ($kdfSeen.Count -eq 0) '  and nothing was derived first'
    $kdfSeen.Clear(); $tampered.Iterations = 2500001
    $msg = ''; try { [void](Open-SebEscrow -Escrow $tampered -Passphrase 'a long enough passphrase') } catch { $msg = $_.Exception.Message }
    Assert ($msg -like '*iteration count 2500001 is outside the accepted range*' -and $kdfSeen.Count -eq 0) 'one round over the ceiling (2,500,001) is rejected too'
    $kdfSeen.Clear(); $tampered.Iterations = 2500000
    $msg = ''; try { [void](Open-SebEscrow -Escrow $tampered -Passphrase 'a long enough passphrase') } catch { $msg = $_.Exception.Message }
    Assert ($kdfSeen.Count -eq 1 -and $kdfSeen[0] -eq 2500000 -and $msg -like '*does not open*') 'and exactly the ceiling (2,500,000) is let through to the derivation'
  }
  finally { ${function:Get-SebPassphraseKek} = $kdfReal }
  $tampered.Iterations = 2147483647
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $tampered -RecoveryKey $rkText)) -eq (Get-SebKeyId $dek)) 'a damaged iteration count does not lock out the recovery key, which never uses it'

  # The same visible passphrase can reach the escrow as different code points: an accented letter as one
  # character, or as a base letter plus a combining mark (what some keyboards and input methods send).
  # They look alike and derive different keys, so a passphrase that worked when it was set could fail on
  # the rebuilt server. Version 2 normalizes to FormC before deriving; Version 1 never did and must keep
  # opening exactly as it was written.
  $nfc = [string]([char]0x00E9 + '-key-passphrase')
  $nfd = $nfc.Normalize([System.Text.NormalizationForm]::FormD)
  # -eq cannot tell these apart (PowerShell compares strings culture-sensitively and calls the two
  # spellings equal), so the precondition is checked ordinally: without it the tests below could pass
  # on two identical strings.
  Assert (-not [string]::Equals($nfc, $nfd, [System.StringComparison]::Ordinal) -and $nfc.Length -eq 16 -and $nfd.Length -eq 17) 'the two spellings of the test passphrase are different code points'
  $nfSalt = New-SebRandomBytes 16
  $kComposed = Get-SebPassphraseKek -Passphrase $nfc -Salt $nfSalt -Iterations 1000
  $kAsTyped = Get-SebPassphraseKek -Passphrase $nfd -Salt $nfSalt -Iterations 1000
  $kNormalized = Get-SebPassphraseKek -Passphrase $nfd -Salt $nfSalt -Iterations 1000 -NormalizeNfc
  Assert ([Convert]::ToBase64String($kAsTyped) -cne [Convert]::ToBase64String($kComposed)) 'derived as typed, the two spellings give different keys'
  Assert ([Convert]::ToBase64String($kNormalized) -ceq [Convert]::ToBase64String($kComposed)) '-NormalizeNfc makes the decomposed spelling derive the composed one''s key'
  # Canonical composition only (FormC), not compatibility folding (FormKC): the fi ligature stays itself.
  $ligature = [string][char]0xFB01 + '-key-passphrase'
  Assert ([Convert]::ToBase64String((Get-SebPassphraseKek -Passphrase $ligature -Salt $nfSalt -Iterations 1000 -NormalizeNfc)) -ceq [Convert]::ToBase64String((Get-SebPassphraseKek -Passphrase $ligature -Salt $nfSalt -Iterations 1000))) '  and it is composition only: a compatibility character such as the fi ligature is left as it is'
  $escNfc = New-SebEscrow -DataKey $dek -Passphrase $nfc -RecoveryKey $rk
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escNfc -Passphrase $nfd)) -eq (Get-SebKeyId $dek)) 'an NFD-typed passphrase opens an NFC Version 2 escrow'
  $escNfd = New-SebEscrow -DataKey $dek -Passphrase $nfd -RecoveryKey $rk -Iterations 2000
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escNfd -Passphrase $nfc)) -eq (Get-SebKeyId $dek)) 'and an NFC-typed one opens an escrow made from the NFD spelling (new escrows normalize too)'

  # A Version 1 escrow exactly as the shipped code wrote it - frozen here rather than rebuilt with the code
  # under test, so it cannot drift along with it. Its passphrase was typed in the decomposed spelling and
  # derived as typed.
  $escV1 = [pscustomobject]@{
    Version = 1; KeyId = '4fbe554e4e2a931a'; Kdf = 'PBKDF2-SHA256'; Iterations = 2000
    Salt = 'PIRzjK4NHMevIltJwe9GrA=='
    PassphraseWrapped = 'AfmphAPNsxTgGDRtJmF2li+XNO9woC7lPSDIvJv1X/b9AFOhQD9fLPhDDekFn3eG2QxZbQZyvjS8F1VSMYXlPQE+HDcLZTrgZX+ywPj4/rY+ouIBdMrvIm1A5MBdVoZehA=='
    RecoveryWrapped = 'AYQxT0bsxOfbaGbuupbbK0FsaqLIXRNawGrf9bPQbuURcsF6Y7fXKPEvLWejqjr8gl5xDrg4F1USsjKXFnH0Qbxja34geGshx9kSVWBG0Oe8IkAErFbRweUa5NnZO5pwrw=='
    CreatedUtc = '2026-10-31T11:48:00.5949514Z'; Host = 'LEGACYHOST'; Instance = 'SQLEXPRESS'
  }
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escV1 -Passphrase $nfd)) -eq '4fbe554e4e2a931a') 'a Version 1 escrow still opens with its passphrase exactly as it was typed'
  $escNoVersion = $escV1 | Select-Object -Property * -ExcludeProperty Version
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escNoVersion -Passphrase $nfd)) -eq '4fbe554e4e2a931a') '  and so does one with no Version at all: only Version 2 and later is normalized'
  $msg = ''; try { [void](Open-SebEscrow -Escrow $escV1 -Passphrase $nfc) } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*does not open*') '  and is not normalized: the composed spelling of that passphrase does not open it'

  # ---- ENC-2b. the escrow kept on this server is locked down like the keyring beside it --------
  # Only the LOCAL copy. The copy on the share is meant to be readable there - that is how a rebuilt
  # server finds it - so it is never routed through here.
  $aclSeen = New-Object System.Collections.ArrayList
  $aclSpy = { param($p) [void]$aclSeen.Add([pscustomobject]@{ Path = $p; Existed = (Test-Path -LiteralPath $p) }) }
  $dekLocal = New-SebRandomBytes 32
  $escLocal = New-SebEscrow -DataKey $dekLocal -Passphrase 'a long enough passphrase' -RecoveryKey (New-SebRandomBytes 32) -Iterations 2000
  $escPath = "$encRoot\encryption-key-test.json"
  Write-SebEscrowFile -Escrow $escLocal -Path $escPath -AclSetter $aclSpy
  Assert (Test-Path $escPath) 'the escrow file is written'
  Assert (@($aclSeen | Where-Object { $_.Path -eq $escPath }).Count -eq 1) 'the local escrow file is ACL-restricted on write'
  Assert ($aclSeen.Count -eq 1 -and $aclSeen[0].Existed) '  exactly once, and only after the file exists'
  $escRead = Get-Content -LiteralPath $escPath -Raw | ConvertFrom-Json
  Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $escRead -Passphrase 'a long enough passphrase')) -eq (Get-SebKeyId $dekLocal)) 'what was written is the whole escrow: read back, it opens'
  $escBytes = [IO.File]::ReadAllBytes($escPath)
  Assert ($escBytes[0] -eq 0x7B -and @($escBytes | Where-Object { $_ -gt 127 }).Count -eq 0) '  as plain ASCII JSON with no byte-order mark'

  # With no setter - which is how the handlers call it - the real ACL goes on. Checked as the sealed-key
  # ACL is in section 9: on a file this user made, which needs no elevation.
  $escRealPath = "$encRoot\encryption-key-real.json"
  Write-SebEscrowFile -Escrow $escLocal -Path $escRealPath
  $escAcl = Get-Acl -LiteralPath $escRealPath
  $escIds = @($escAcl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } | Sort-Object -Unique)
  & icacls.exe $escRealPath /reset | Out-Null   # drop the SYSTEM/Administrators DACL so the non-elevated cleanup below can delete it
  Assert ($escAcl.AreAccessRulesProtected -and $escIds.Count -eq 2 -and ($escIds -contains 'NT AUTHORITY\SYSTEM') -and ($escIds -contains 'BUILTIN\Administrators')) "by default the escrow file is left to SYSTEM and Administrators only, nothing inherited ($($escIds -join ', '))"

  # The handlers run only as a whole elevated script, which a unit suite cannot do, so the wiring is pinned
  # structurally (as ENC-6 does for the preflight): the lock is worth nothing if a handler writes or copies
  # the escrow some other way. Commands are read from the syntax tree, so a comment cannot satisfy or break it.
  $wiAst = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
  $wiIsCommand = { param($n) $n -is [System.Management.Automation.Language.CommandAst] }
  $wiClauses = @($wiAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | ForEach-Object { $_.Clauses })
  $wiHandler = {
    param($flag)
    $clause = $wiClauses | Where-Object { $_.Item1.Extent.Text -eq ('$' + $flag) } | Select-Object -First 1
    if ($null -eq $clause) { return @() }
    return @($clause.Item2.FindAll($wiIsCommand, $true))
  }
  $wiSetup = @(& $wiHandler 'SetupEncryption')
  Assert (@($wiSetup | Where-Object { $_.GetCommandName() -eq 'Write-SebEscrowFile' }).Count -eq 1) '-SetupEncryption writes the escrow through Write-SebEscrowFile'
  $wiImport = @(& $wiHandler 'ImportEncryptionKey')
  $wiCopy = @($wiImport | Where-Object { $_.GetCommandName() -eq 'Copy-Item' })
  $wiLock = @($wiImport | Where-Object { $_.GetCommandName() -eq 'Set-SebSecretAcl' })
  Assert ($wiCopy.Count -eq 1 -and $wiLock.Count -eq 1 -and $wiLock[0].Extent.StartOffset -gt $wiCopy[0].Extent.StartOffset) '-ImportEncryptionKey locks the escrow down after it copies it in'
  # What it locks must be the copy it made, not the file it read from (that one is on the share).
  $wiDest = ''
  if ($wiCopy.Count -eq 1) {
    $wiEls = @($wiCopy[0].CommandElements)
    for ($wiI = 0; $wiI -lt $wiEls.Count - 1; $wiI++) {
      if ($wiEls[$wiI] -is [System.Management.Automation.Language.CommandParameterAst] -and $wiEls[$wiI].ParameterName -eq 'Destination') { $wiDest = $wiEls[$wiI + 1].Extent.Text }
    }
  }
  Assert ($wiDest -ne '' -and $wiLock.Count -eq 1 -and $wiLock[0].CommandElements.Count -eq 2 -and $wiLock[0].CommandElements[1].Extent.Text -ceq $wiDest) '  and what it locks is the destination of that copy, not its source'
  $wiSync = $wiAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Sync-SebEscrowToShare' }, $true)
  $wiSyncCmds = @()
  if ($null -ne $wiSync) { $wiSyncCmds = @($wiSync.FindAll($wiIsCommand, $true) | ForEach-Object { $_.GetCommandName() }) }
  Assert (($wiSyncCmds -contains 'Copy-Item') -and -not ($wiSyncCmds -contains 'Set-SebSecretAcl') -and -not ($wiSyncCmds -contains 'Write-SebEscrowFile')) 'the copy put on the share is not locked down: a rebuilt server has to be able to read it there'

  # ---- ENC-2c. passphrase strength: refuse what is guessed first, mandate no composition ------------
  # NIST-800-63B flavoured: screen out the passphrases attackers try first and require nothing about
  # character classes (a mandate only breeds 'Password1!'). Each refusal below is built to trip ONE rule:
  # every input is 12 or more characters, so the length floor is never what refuses it. The message names
  # the rule that did, so a rule that stops firing cannot hide behind another that still does. A bare
  # "it threw" would prove nothing here: any other rule, or any unrelated error, satisfies it.
  $pwVerdict = {
    param([string]$p, [hashtable]$ctx = @{})
    $m = ''
    try { Test-SebPassphrase $p @ctx } catch { $m = $_.Exception.Message }
    $m
  }
  $pwDistinct = { param([string]$s) $h = New-Object 'System.Collections.Generic.HashSet[char]'; foreach ($c in $s.ToCharArray()) { [void]$h.Add($c) }; $h.Count }
  $pwEchoed = @()
  foreach ($pwCase in @(
      @('aaaaaaaaaaaa', '*different characters*'),     # one character, repeated
      @('abababababab', '*different characters*'),     # two
      @('abcdeabcdeab', '*different characters*'),     # five: one short of the six that are needed
      @('abcdefghijkl', '*consecutive characters*'),   # a straight ascending run
      @('lkjihgfedcba', '*consecutive characters*'),   # descending
      @('ABCDEFGHIJKL', '*consecutive characters*'),   # case makes no difference
      @('123456789012', '*consecutive characters*'),   # digits run on past 9: ... 8 9 0 1 2
      @('345678901234', '*consecutive characters*'),   # the same wrap from the middle (no 123456 in it for the blocklist to catch)
      @('987654321098', '*consecutive characters*'),   # descending through 0 and on to 9
      @('Password1234', '*very common password*'),     # a blocklisted base with digits after it
      @('2024PassWord', '*very common password*'),     # digits before it, any case
      @('99Backup2024', '*very common password*')      # digits on both sides
    )) {
    $m = & $pwVerdict $pwCase[0]
    Assert ($m -like $pwCase[1]) "the weak passphrase '$($pwCase[0])' is refused, by the right rule ($m)"
    if ($m.IndexOf($pwCase[0], [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $pwEchoed += $pwCase[0] }
  }
  # The starter blocklist, word by word: each is refused on its own with digits after it.
  foreach ($pwWord in @('password', 'passw0rd', 'qwerty', 'letmein', 'admin', 'welcome', 'iloveyou', 'changeme', '123456', 'abc123', 'sqlserver', 'sqlexpress', 'backup', 'database')) {
    $pwTyped = $pwWord + '7391028465'
    $m = & $pwVerdict $pwTyped
    Assert ($m -like '*very common password*') "the common base '$pwWord', with digits after it, is refused ($m)"
    if ($m.IndexOf($pwTyped, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $pwEchoed += $pwTyped }
  }
  # The same bases in their usual disguise: a symbol standing in for a letter (@ for a, $ for s, ! for i) is
  # the same password. Each input is 12 or more characters and clears every other rule, and the plain
  # blocklist accepts it, so only the symbol fold (or, for the last three, the separators) can refuse it.
  foreach ($pwLeet in @(
      @('P@ssw0rd1234',    '@ for a, the digit form passw0rd, digits behind it'),
      @('Pa$$word2026',    '$ for s'),
      @('Adm!n20262027',   '! for i'),
      @('Ch@ngeMe12345',   '@ again, in mixed case'),
      @('P@$$w0rd2026',    'two of the symbols at once'),
      @('!loveyou-2026',   'a symbol as the very first character'),
      @('$ql$erver2026',   'the contextual words disguise too'),
      @('Pa$$word-2026',   'a hyphen between the base and the year'),
      @('Password-2026',   'separators help nobody, disguise or none'),
      @('database_2026.07', 'an underscore and a dot'),
      @('Welcome 2026 08', 'spaces'),
      @('Password123!',    'a trailing bang after the base'),
      @('Welcome2024!!',   'two trailing bangs'),
      @('Changeme123!',    'a trailing bang after change-me'),
      @('Qwerty123456!',   'a keyboard run with a trailing bang')
    )) {
    $m = & $pwVerdict $pwLeet[0]
    Assert ($m -like '*very common password*') "the common base '$($pwLeet[0])' ($($pwLeet[1])) is refused ($m)"
    if ($m.IndexOf($pwLeet[0], [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $pwEchoed += $pwLeet[0] }
  }
  # Digit look-alikes (0 for o, 3 for e, ...) are deliberately NOT folded: the blocklist carries the digit
  # forms that matter (passw0rd, 123456, abc123) and a digit at either end is ignored already, so folding every
  # digit as well would refuse far more than it should. A stated limit of the screen, not an endorsement.
  Assert ((& $pwVerdict 'w3lc0me-2026') -ceq '') 'digit look-alikes are not folded: w3lc0me-2026 is not the blocklisted welcome'
  Assert ($pwEchoed.Count -eq 0) 'a refusal never repeats the passphrase it refused'

  # What must NOT be refused matters as much. A blocklisted word is a match only when it is the whole
  # passphrase (digits and separators aside, symbols folded) - never because it is a part of a longer
  # one, disguised or not - and no mix of character classes is demanded.
  foreach ($pwGood in @(
      'correct-horse-battery-staple-9',
      'my-nightly-backup-vault-7xQ',            # holds a blocklisted word, only as a part of it
      'staple-password-giraffe-lantern',
      'a long enough passphrase',               # the one the escrow tests above rely on
      'abcdefabcdef',                           # exactly 6 different characters is enough
      'quietmuddyfoxes',                        # lower-case letters and nothing else
      '730581946205',                           # digits and nothing else
      'vault@nightly-7xQ',                      # an incidental symbol that folds to no blocklisted base
      'staple-p@ssword-giraffe',                # a disguised blocklisted word, but only as a part of the passphrase
      'v@ult$nightly!-7xQ'                      # all three symbols, none of them making a blocklisted base
    )) {
    $m = & $pwVerdict $pwGood
    Assert ($m -ceq '') "the passphrase '$pwGood' is accepted ($m)"
  }
  Assert ((& $pwVerdict 'correct-hor') -like '*at least 12 characters*') 'the 12-character floor is kept: 11 is refused'
  Assert ((& $pwVerdict 'correct-hors') -ceq '') '  and 12 is accepted'
  Assert ((& $pwVerdict '') -like '*at least 12 characters*') '  and an empty passphrase is refused as too short, not thrown out of the normalizer'

  # The contextual screen. 'prod-sqlhost-vm' is 15 characters and unremarkable, so on its own it is
  # accepted: only the host-name rule can be what refuses it below. "Dominant" means the name makes up
  # MORE THAN HALF of the passphrase (all its occurrences counted); the pair at 17 and 18 characters pins
  # that from both sides.
  $pwHost = 'prod-sqlhost-vm'
  Assert ((& $pwVerdict $pwHost) -ceq '') 'a host-like passphrase is fine when it is nobody''s host name'
  $m = & $pwVerdict $pwHost @{ HostName = $pwHost }
  Assert ($m -like '*host name*') "the host name itself is refused as a passphrase ($m)"
  Assert ((& $pwVerdict 'PROD-SQLHOST-VM' @{ HostName = $pwHost }) -like '*host name*') '  whatever the case'
  Assert ((& $pwVerdict ($pwHost + '-2026') @{ HostName = $pwHost }) -like '*host name*') '  and with a little added, it is still mostly the host name'
  Assert ((& $pwVerdict ($pwHost + $pwHost) @{ HostName = $pwHost }) -like '*host name*') '  and so is the name written twice over'
  $pwName = 'xqzvjwkpy'
  Assert ((& $pwVerdict ($pwName + 'mbrtnfal') @{ HostName = $pwName }) -like '*host name*') '17 characters of which 9 are the host name (more than half): refused'
  Assert ((& $pwVerdict ($pwName + 'mbrtnfalz') @{ HostName = $pwName }) -ceq '') '18 characters of which 9 are the host name (exactly half): not dominant, accepted'
  Assert ((& $pwVerdict ('giraffes-' + $pwHost + '-sunrise-lantern') @{ HostName = $pwHost }) -ceq '') 'a host name inside a long passphrase is no reason to refuse it'
  $pwInst = 'warehouse-inst-04'
  Assert ((& $pwVerdict $pwInst) -ceq '') 'an instance-like passphrase is fine when it is nobody''s instance name'
  $m = & $pwVerdict $pwInst @{ InstanceLabel = $pwInst }
  Assert ($m -like '*instance name*') "the instance name is refused as a passphrase too ($m)"
  Assert ((& $pwVerdict 'correct-horse-battery-staple-9' @{ HostName = $pwHost; InstanceLabel = $pwInst }) -ceq '') 'with both names given, a passphrase that is neither is accepted'
  # An empty needle is an error to String.Replace, so blank names have to be skipped, not screened.
  Assert ((& $pwVerdict 'correct-horse-battery-staple-9' @{ HostName = ''; InstanceLabel = '   ' }) -ceq '') 'blank host and instance names are no screen at all, and no error'

  # The same screen when it is reached through New-SebEscrow, which is how setup uses it.
  $m = ''; try { [void](New-SebEscrow -DataKey $dek -Passphrase $pwHost -RecoveryKey $rk -Iterations 1000 -HostName $pwHost) } catch { $m = $_.Exception.Message }
  Assert ($m -like '*host name*') 'New-SebEscrow screens the passphrase against the host name it is given'
  $m = ''; try { [void](New-SebEscrow -DataKey $dek -Passphrase $pwInst -RecoveryKey $rk -Iterations 1000 -InstanceLabel $pwInst) } catch { $m = $_.Exception.Message }
  Assert ($m -like '*instance name*') 'and against the instance name it is given'
  $pwEsc = New-SebEscrow -DataKey $dek -Passphrase $pwHost -RecoveryKey $rk -Iterations 1000 -HostName 'some-other-box' -InstanceLabel 'OTHERINST'
  Assert ($pwEsc.Version -eq 2 -and (Get-SebKeyId (Open-SebEscrow -Escrow $pwEsc -Passphrase $pwHost)) -eq (Get-SebKeyId $dek)) 'a passphrase that is neither name still makes an escrow, and it opens'

  # The handler runs only as a whole elevated script, which a unit suite cannot do, so its wiring is pinned
  # the way ENC-2b pins the ACL: the contextual screen is worth nothing if setup never says whose names.
  $pwCall = @($wiSetup | Where-Object { $_.GetCommandName() -eq 'Test-SebPassphrase' })
  $pwArgs = @{}
  if ($pwCall.Count -eq 1) {
    $pwEls = @($pwCall[0].CommandElements)
    for ($pwI = 0; $pwI -lt $pwEls.Count - 1; $pwI++) {
      if ($pwEls[$pwI] -is [System.Management.Automation.Language.CommandParameterAst]) { $pwArgs[$pwEls[$pwI].ParameterName] = $pwEls[$pwI + 1].Extent.Text }
    }
  }
  Assert ($pwCall.Count -eq 1 -and $pwArgs['HostName'] -match 'COMPUTERNAME' -and $pwArgs['InstanceLabel'] -match 'InstanceName') '-SetupEncryption screens the passphrase against this host''s name and the config''s instance name'

  # The gate has to judge what the key derivation will hash, and that is the NFC form (a Version 2 escrow
  # normalizes before deriving). A letter typed as a base plus a combining mark is two UTF-16 units but one
  # character once composed, so counting the typed form lets through a passphrase the derivation sees as
  # shorter and plainer. These two are built so that counting as typed would ACCEPT them.
  $pwAccents = (@(0x00E9, 0x00E0, 0x00F9, 0x00F2, 0x00EA, 0x00E2) | ForEach-Object { [string][char]$_ }) -join ''
  $pwAccentsNfd = $pwAccents.Normalize([System.Text.NormalizationForm]::FormD)
  Assert ($pwAccents.Length -eq 6 -and $pwAccentsNfd.Length -eq 12 -and (& $pwDistinct $pwAccentsNfd) -ge 6) 'six accented letters: 6 characters composed, but typed decomposed 12 code units of 7 different ones (it would clear the length and variety floors if counted as typed)'
  Assert ((& $pwVerdict $pwAccentsNfd) -like '*at least 12 characters*') 'typed decomposed they are still 6 characters: refused as too short'
  Assert ((& $pwVerdict $pwAccents) -like '*at least 12 characters*') '  the same verdict as typed composed'
  $pwFive = ((@(0x00E9, 0x00E0, 0x00F9, 0x00F2, 0x00EA) * 3) | Select-Object -First 12 | ForEach-Object { [string][char]$_ }) -join ''
  $pwFiveNfd = $pwFive.Normalize([System.Text.NormalizationForm]::FormD)
  Assert ($pwFive.Length -eq 12 -and (& $pwDistinct $pwFive) -eq 5 -and $pwFiveNfd.Length -eq 24 -and (& $pwDistinct $pwFiveNfd) -ge 6) 'five accented letters repeated: 12 characters of 5 different ones composed, but 24 code units of 7 different ones typed decomposed'
  Assert ((& $pwVerdict $pwFiveNfd) -like '*different characters*') 'typed decomposed they are still 5 different characters: refused for variety'
  Assert ((& $pwVerdict $pwFive) -like '*different characters*') '  the same verdict as typed composed'
  $pwStrongNfc = 'correct-horse-caf' + [string][char]0x00E9 + '-battery-9'
  $pwStrongNfd = $pwStrongNfc.Normalize([System.Text.NormalizationForm]::FormD)
  Assert (-not [string]::Equals($pwStrongNfc, $pwStrongNfd, [System.StringComparison]::Ordinal) -and (& $pwVerdict $pwStrongNfc) -ceq '' -and (& $pwVerdict $pwStrongNfd) -ceq '') 'a strong passphrase with an accent is accepted typed either way'
  # String.Normalize throws on half a surrogate pair; the gate must say so in words rather than let that escape.
  $m = & $pwVerdict (([string][char]0xD800) + 'correct-horse-battery')
  Assert ($m -like '*not valid text*') "half of a surrogate pair is refused with a message, not thrown out of the normalizer ($m)"

  # ---- ENC-3. the pipeline: publish names, and back through restore ------------------
  $facts = [pscustomobject]@{ Kind = 'full'; FirstLSN = [decimal]1; LastLSN = [decimal]2; DatabaseBackupLSN = [decimal]0; CheckpointLSN = [decimal]1; Finish = [datetime]'2026-09-25 01:00' }
  $reader = { param($c, $f, $k) $facts }
  foreach ($combo in @(@($false, $false, 'db_20260925-010000.bak'), @($true, $false, 'db_20260925-010000.bak.zip'), @($false, $true, 'db_20260925-010000.bak.enc'), @($true, $true, 'db_20260925-010000.bak.zip.enc'))) {
    $stage = Join-Path $encRoot ('stage-' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $stage)
    $sp = Join-Path $stage 'db_20260925-010000.bak'; Copy-Item $plainF $sp
    $set = @(Get-SebPublishSet -Connection $null -StagedPlain $sp -PlainName 'db_20260925-010000.bak' -Kind 'full' -Compress $combo[0] -Encrypt $combo[1] -EncryptKey $dek -HeaderReader $reader)
    Assert ($set[0].Name -eq $combo[2]) "compress=$($combo[0]) encrypt=$($combo[1]): publishes $($set[0].Name)"
    if ($combo[0] -or $combo[1]) {
      Assert ($set.Count -eq 2 -and $set[1].Name -eq ($combo[2] + '.meta.json')) '  with a sidecar named after it'
      Assert ((Get-SebHeaderFactsFromSidecar -Json (Get-Content -LiteralPath $set[1].Src -Raw) -File $set[0].Src -Kind 'full').LastLSN -eq [decimal]2) '  whose facts the catalogue can read without the key'
    }
    if ($combo[0] -and $combo[1]) { Assert (-not (Test-Path -LiteralPath ($sp + '.zip'))) '  and the intermediate zip is gone' }
    $back = Resolve-SebRestoreSource -File $set[0].Src -StagingDir (Join-Path $stage 'restore') -Keyring $ring
    Assert ((Get-FileHash -LiteralPath $back).Hash -eq (Get-FileHash $plainF).Hash) '  and restore resolves it back to the identical .bak'
    Remove-Item -LiteralPath $stage -Recurse -Force
  }

  # ---- ENC-3b. a published backup carries a bound context (host/instance/db/name + sidecar hash) ----
  foreach ($zip in @($false, $true)) {
    $bind = Join-Path $encRoot ('bind-' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $bind)
    $bStage = Join-Path $bind 'stage'; [void](New-Item -ItemType Directory -Path $bStage)
    $bPlainName = 'APPDB_20261029-120000.bak'
    $bsp = Join-Path $bStage $bPlainName; Copy-Item $plainF $bsp
    $bset = @(Get-SebPublishSet -Connection $null -StagedPlain $bsp -PlainName $bPlainName -Kind 'full' -Compress $zip -Encrypt $true -EncryptKey $dek -HeaderReader $reader -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -PlainBackupName $bPlainName)
    $bShare = Join-Path $bind 'share'; $bDir = Join-Path $bShare 'H\I\APPDB\hourly'; [void](New-Item -ItemType Directory -Path $bDir -Force)
    foreach ($a in $bset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $bDir $a.Name) }
    $bEnc = Join-Path $bDir $bset[0].Name; $bMeta = Join-Path $bDir $bset[1].Name
    $bOut = Join-Path $bind 'out.bin'
    $wrong = $false; try { Unprotect-SebFile -Source $bEnc -Destination $bOut -Keyring $ring -Expected @{ Host = 'H'; Instance = 'I'; Db = 'OTHERDB' } } catch { $wrong = $true }
    Assert $wrong "zip=$zip a published backup is REFUSED when restored as another database's slot"
    $wrongH = $false; try { Unprotect-SebFile -Source $bEnc -Destination $bOut -Keyring $ring -Expected @{ Host = 'X'; Instance = 'I'; Db = 'APPDB' } } catch { $wrongH = $true }
    Assert $wrongH '  and as another host'
    Unprotect-SebFile -Source $bEnc -Destination $bOut -Keyring $ring -Expected @{ Host = 'H'; Instance = 'I'; Db = 'APPDB' }
    Assert (Test-Path -LiteralPath $bOut) '  and restores through its own slot'
    Remove-Item -LiteralPath $bOut -Force
    $viaShare = Resolve-SebRestoreSource -File $bEnc -StagingDir (Join-Path $bind 'rs') -Keyring $ring -SharePath $bShare
    Assert (Test-Path -LiteralPath $viaShare) '  and resolves through the real share layout (names match what the restore side derives)'
    $sideBytes = [IO.File]::ReadAllBytes($bMeta)
    $rawEnc = [IO.File]::ReadAllBytes($bEnc)
    $ctxLen = ([int]$rawEnc[40] * 256) + [int]$rawEnc[41]
    Assert ($ctxLen -gt 0) '  and the context is not empty'
    $ctxText = [System.Text.Encoding]::UTF8.GetString($rawEnc, 42, $ctxLen)
    Assert ($ctxText -ceq ('seb-ctx-v1|H|I|APPDB|' + $bPlainName + '|' + (Get-SebSha256Hex $sideBytes))) '  and binds host, instance, db, plain name and the hash of the exact sidecar bytes on disk'
    [IO.File]::WriteAllBytes($bMeta, [byte[]]($sideBytes + [byte[]]@(32)))
    $subst = $false; try { [void](Resolve-SebRestoreSource -File $bEnc -StagingDir (Join-Path $bind 'rs2') -Keyring $ring -SharePath $bShare) } catch { $subst = $true }
    Assert $subst '  and a substituted sidecar is refused'
    Remove-Item -LiteralPath $bind -Recurse -Force
  }

  # ---- ENC-3c. (whole-branch review C1) a non-ASCII database name round-trips end to end ----
  $uDb = 'Caf' + [string][char]0x00E9
  $uHost = 'H' + [string][char]0x0645
  $uShare = Join-Path $encRoot ('uni-' + [Guid]::NewGuid().ToString('N'))
  $uStage = Join-Path $uShare '_stage'; [void](New-Item -ItemType Directory -Path $uStage -Force)
  $uPlainName = $uDb + '_20261029-120000.bak'
  $usp = Join-Path $uStage $uPlainName; Copy-Item $plainF $usp
  $uset = @(Get-SebPublishSet -Connection $null -StagedPlain $usp -PlainName $uPlainName -Kind 'full' -Compress $false -Encrypt $true -EncryptKey $dek -HeaderReader $reader -HostName $uHost -InstanceLabel 'I' -Database $uDb -PlainBackupName $uPlainName)
  $uDir = Join-Path $uShare ((Get-SebSafeName $uHost) + '\I\' + (Get-SebSafeName $uDb) + '\hourly'); [void](New-Item -ItemType Directory -Path $uDir -Force)
  foreach ($a in $uset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $uDir $a.Name) }
  $uEnc = Join-Path $uDir $uset[0].Name
  $uRaw = [IO.File]::ReadAllBytes($uEnc)
  $uCtx = [System.Text.Encoding]::UTF8.GetString($uRaw, 42, (([int]$uRaw[40] * 256) + [int]$uRaw[41]))
  Assert ($uCtx.Contains($uDb) -and $uCtx.Contains($uHost)) 'the bound context carries the non-ASCII names intact (UTF-8, not ASCII question marks)'
  $uBack = Resolve-SebRestoreSource -File $uEnc -StagingDir (Join-Path $uShare 'rs') -Keyring $ring -SharePath $uShare -Established $true
  Assert ((Get-FileHash -LiteralPath $uBack).Hash -eq (Get-FileHash $plainF).Hash) 'an encrypted backup of a non-ASCII-named database restores to the identical bytes through its real slot'
  $uMsg = ''; try { Unprotect-SebFile -Source $uEnc -Destination (Join-Path $uShare 'o2.bin') -Keyring $ring -Expected @{ Host = (Get-SebSafeName $uHost); Instance = 'I'; Db = 'Cafe' } } catch { $uMsg = $_.Exception.Message }
  Assert ($uMsg -like '*moved or substituted*') 'and a plain-ASCII look-alike database slot is still refused'

  # ---- ENC-3d. (whole-branch review I1) under the share but outside the 5-segment slot is refused ----
  $iShare = Join-Path $encRoot ('i1-' + [Guid]::NewGuid().ToString('N'))
  $iStage = Join-Path $iShare '_stage'; [void](New-Item -ItemType Directory -Path $iStage -Force)
  $iName = 'APPDB_20261029-120000.bak'
  $isp = Join-Path $iStage $iName; Copy-Item $plainF $isp
  $iset = @(Get-SebPublishSet -Connection $null -StagedPlain $isp -PlainName $iName -Kind 'full' -Compress $false -Encrypt $true -EncryptKey $dek -HeaderReader $reader -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -PlainBackupName $iName)
  $iGood = Join-Path $iShare 'H\I\APPDB\hourly'; [void](New-Item -ItemType Directory -Path $iGood -Force)
  foreach ($a in $iset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $iGood $a.Name) }
  $iOk = Resolve-SebRestoreSource -File (Join-Path $iGood $iset[0].Name) -StagingDir (Join-Path $iShare 'rs-ok') -Keyring $ring -SharePath $iShare -Established $true
  Assert ((Get-FileHash -LiteralPath $iOk).Hash -eq (Get-FileHash $plainF).Hash) 'a valid 5-segment slot still restores when established'
  foreach ($bad in @('B\I\x', 'B\I\APPDB\hourly\extra', 'B\I\APPDB\other')) {
    $badDir = Join-Path $iShare $bad; [void](New-Item -ItemType Directory -Path $badDir -Force)
    foreach ($a in $iset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $badDir $a.Name) }
    $badStage = Join-Path $iShare ('rs-' + [Guid]::NewGuid().ToString('N'))
    $badMsg = ''; try { [void](Resolve-SebRestoreSource -File (Join-Path $badDir $iset[0].Name) -StagingDir $badStage -Keyring $ring -SharePath $iShare -Established $true) } catch { $badMsg = $_.Exception.Message }
    Assert ($badMsg -like '*under the backup share but not in a recognized*slot*') "a bound file at '$bad' (under the share, outside the slot layout) is refused when established"
    Assert (-not (Test-Path -LiteralPath (Join-Path $badStage $iName))) '  and nothing was staged'
  }
  $lone = Join-Path $encRoot ('lone-' + [Guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $lone -Force)
  foreach ($a in $iset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $lone $a.Name) }
  $loneOut = Resolve-SebRestoreSource -File (Join-Path $lone $iset[0].Name) -StagingDir (Join-Path $lone 'rs') -Keyring $ring -SharePath $iShare -Established $true
  Assert ((Get-FileHash -LiteralPath $loneOut).Hash -eq (Get-FileHash $plainF).Hash) 'a genuinely lone file outside the share still restores (name + sidecar only)'
  # (re-review minor) the out-of-layout refusal must NOT be coupled to the refuse-unencrypted toggle: a relocated
  # .enc under the share is still a relocation when EncryptBackups is Off-with-key-kept (-Established $false). The
  # name+sidecar fallback would otherwise pass (both are copied), so only the out-of-layout check can refuse it.
  $iTog = Join-Path $iShare 'scratch'; [void](New-Item -ItemType Directory -Path $iTog -Force)
  foreach ($a in $iset) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $iTog $a.Name) }
  $iTogStage = Join-Path $iShare ('rs-tog-' + [Guid]::NewGuid().ToString('N'))
  $togMsg = ''; try { [void](Resolve-SebRestoreSource -File (Join-Path $iTog $iset[0].Name) -StagingDir $iTogStage -Keyring $ring -SharePath $iShare -Established $false) } catch { $togMsg = $_.Exception.Message }
  Assert ($togMsg -like '*under the backup share but not in a recognized*slot*') 'a relocated .enc under the share is refused even with -Established $false (out-of-layout check is not coupled to the toggle)'
  Assert (-not (Test-Path -LiteralPath (Join-Path $iTogStage $iName))) '  and nothing was staged'

  # ---- ENC-3e. (whole-branch review I3) the whole chain is verified BEFORE the first RESTORE ----
  $vShare = Join-Path $encRoot ('i3-' + [Guid]::NewGuid().ToString('N'))
  $vStage = Join-Path $vShare '_stage'; [void](New-Item -ItemType Directory -Path $vStage -Force)
  $vFullName = 'APPDB_20261029-120000.bak'; $vLogName = 'APPDB_20261029-130000.trn'
  $vfp = Join-Path $vStage $vFullName; Copy-Item $plainF $vfp
  $vlp = Join-Path $vStage $vLogName; Copy-Item $plainF $vlp
  $vFullSet = @(Get-SebPublishSet -Connection $null -StagedPlain $vfp -PlainName $vFullName -Kind 'full' -Compress $false -Encrypt $true -EncryptKey $dek -HeaderReader $reader -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -PlainBackupName $vFullName)
  $vLogSet = @(Get-SebPublishSet -Connection $null -StagedPlain $vlp -PlainName $vLogName -Kind 'log' -Compress $false -Encrypt $true -EncryptKey $dek -HeaderReader $reader -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -PlainBackupName $vLogName)
  $vGoodFull = Join-Path $vShare 'H\I\APPDB\hourly'; [void](New-Item -ItemType Directory -Path $vGoodFull -Force)
  foreach ($a in $vFullSet) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $vGoodFull $a.Name) }
  $vGoodLog = Join-Path $vShare 'H\I\APPDB\log'; [void](New-Item -ItemType Directory -Path $vGoodLog -Force)
  foreach ($a in $vLogSet) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $vGoodLog $a.Name) }
  $vMoved = Join-Path $vShare 'H\I\OTHERDB\log'; [void](New-Item -ItemType Directory -Path $vMoved -Force)
  foreach ($a in $vLogSet) { Copy-Item -LiteralPath $a.Src -Destination (Join-Path $vMoved $a.Name) }
  $vFullEnc = Join-Path $vGoodFull $vFullSet[0].Name
  $vLogEnc = Join-Path $vGoodLog $vLogSet[0].Name
  $vMovedEnc = Join-Path $vMoved $vLogSet[0].Name
  $vExp = @{ Host = 'H'; Instance = 'I'; Db = 'APPDB' }

  # -VerifyOnly: MAC + context, no output file.
  $vOut = Join-Path $vShare 'verifyonly.out'
  Unprotect-SebFile -Source $vFullEnc -Destination $vOut -Keyring $ring -Expected $vExp -VerifyOnly
  Assert (-not (Test-Path -LiteralPath $vOut)) '-VerifyOnly on a valid file succeeds and writes no output file'
  Unprotect-SebFile -Source $vFullEnc -Destination '' -Keyring $ring -Expected $vExp -VerifyOnly
  Assert $true '-VerifyOnly needs no destination'
  $vm = ''; try { Unprotect-SebFile -Source $vMovedEnc -Destination $vOut -Keyring $ring -Expected @{ Host = 'H'; Instance = 'I'; Db = 'OTHERDB' } -VerifyOnly } catch { $vm = $_.Exception.Message }
  Assert ($vm -like '*moved or substituted*' -and -not (Test-Path -LiteralPath $vOut)) '-VerifyOnly refuses a relocated file (context check), with no output'
  $vTam = Join-Path $vShare 'tampered.bak.enc'
  $vb = [IO.File]::ReadAllBytes($vFullEnc); $vb[$vb.Length - 40] = [byte]($vb[$vb.Length - 40] -bxor 1); [IO.File]::WriteAllBytes($vTam, $vb)
  $vm = ''; try { Unprotect-SebFile -Source $vTam -Destination $vOut -Keyring $ring -VerifyOnly } catch { $vm = $_.Exception.Message }
  Assert ($vm -like '*integrity check*' -and -not (Test-Path -LiteralPath $vOut)) '-VerifyOnly refuses a MAC-tampered file, with no output'

  # Invoke-SebRestoreSteps against a spy: record every SQL statement, restore nothing.
  $vSaved = @{}
  foreach ($n in @('Read-SebKeyring', 'Get-SebSqlServiceAccount', 'Get-SebRestoreInspect', 'Invoke-SebSqlNonQuery')) { $vSaved[$n] = (Get-Item "function:$n").ScriptBlock }
  $script:vSql = New-Object System.Collections.ArrayList
  try {
    function Read-SebKeyring { return $ring }
    function Get-SebSqlServiceAccount { param($Connection) return '' }
    function Get-SebRestoreInspect { param($Connection, [string]$Path) return [pscustomobject]@{ Readable = $true; ReadReason = ''; Files = @([pscustomobject]@{ LogicalName = 'a'; Type = 'D'; SizeBytes = 1; PhysicalName = 'x' }) } }
    function Invoke-SebSqlNonQuery { param($Connection, [string]$Sql) [void]$script:vSql.Add($Sql) }
    $stepsOf = { param($l) @([pscustomobject]@{ Kind = 'full'; File = $vFullEnc; Recovery = $false; StopAt = $null }, [pscustomobject]@{ Kind = 'log'; File = $l; Recovery = $true; StopAt = $null }) }
    $vwork = Join-Path $vShare 'work'; [void](New-Item -ItemType Directory -Path $vwork -Force)
    $runSteps = { param($l) Invoke-SebRestoreSteps -Connection $null -Steps (& $stepsOf $l) -RestoreAs 'Scratch' -DataDir $vwork -LogDir $vwork -WorkDir $vwork -SharePath $vShare -Established $true }

    $script:vSql.Clear()
    [void](& $runSteps $vLogEnc)
    $okRestores = @($script:vSql | Where-Object { $_ -like 'RESTORE *' }).Count
    Assert ($okRestores -eq 2) "an all-valid chain still restores both steps (got $okRestores RESTORE statement(s))"

    $script:vSql.Clear()
    $vm = ''; try { [void](& $runSteps $vMovedEnc) } catch { $vm = $_.Exception.Message }
    Assert ($vm -like '*moved or substituted*') 'a chain whose LATER step is a relocated log is refused'
    $badRestores = @($script:vSql | Where-Object { $_ -like 'RESTORE *' }).Count
    Assert ($badRestores -eq 0) "and NO RESTORE was issued before the refusal (got $badRestores) - the full step did not run first"

    $vTamLog = Join-Path $vGoodLog 'APPDB_20261029-140000.trn.enc'
    $lb = [IO.File]::ReadAllBytes($vLogEnc); $lb[$lb.Length - 40] = [byte]($lb[$lb.Length - 40] -bxor 1); [IO.File]::WriteAllBytes($vTamLog, $lb)
    $script:vSql.Clear()
    $vm = ''; try { [void](& $runSteps $vTamLog) } catch { $vm = $_.Exception.Message }
    Assert ($vm -like '*integrity check*' -and @($script:vSql | Where-Object { $_ -like 'RESTORE *' }).Count -eq 0) 'a MAC-tampered later step is refused with zero RESTORE issued'
  }
  finally {
    foreach ($n in $vSaved.Keys) { Set-Item -Path "function:script:$n" -Value $vSaved[$n] }
  }
  # ---- ENC-4. names with .enc are backups everywhere ----------------------------------
  Assert ((Get-SebStampFromName -Name 'db_20260925-013000.trn.zip.enc' -Fallback ([datetime]'2000-01-01')) -eq [datetime]'2026-09-25 01:30:00') 'the stamp is read through .zip.enc'
  $fd = Join-Path $encRoot 'facts'; [void](New-Item -ItemType Directory -Path $fd)
  foreach ($n in @('a_20260925-010000.bak.enc', 'a_20260925-020000.bak.zip.enc', 'a_20260925-010000.bak.enc.meta.json', 'a_20260925-030000.trn.enc')) { Set-Content -LiteralPath (Join-Path $fd $n) -Value 'x' }
  $ff = @(Get-SebFolderFacts -Directory $fd)
  Assert ($ff.Count -eq 3) "folder facts count the three encrypted backups and not the sidecar (got $($ff.Count))"
  Assert (-not [double]::IsInfinity((Get-SebHoursSinceNewestFull -Facts $ff -Now ([datetime]'2026-09-25 04:00')))) 'an encrypted .bak counts as a full for the full-every cadence'
  $os = Join-Path $encRoot 'orph'; [void](New-Item -ItemType Directory -Path $os)
  foreach ($n in @('L_20260925-010000.trn.enc', 'L_20260925-010000.trn.enc.meta.json', 'M_20260925-010000.trn', 'M_20260925-010000.trn.zip.enc', 'N_20260925-010000.trn.zip', 'N_20260925-010000.trn.zip.enc')) { Set-Content -LiteralPath (Join-Path $os $n) -Value 'x' }
  $adopted = @(Get-SebOrphanLogEntries -StagingPath $os -Root '\\fs\s' -HostName 'H' -InstanceLabel 'I' | ForEach-Object { Split-Path -Leaf $_.Staged })
  Assert (($adopted -contains 'L_20260925-010000.trn.enc') -and ($adopted -contains 'L_20260925-010000.trn.enc.meta.json')) 'a lone encrypted log is adopted with its sidecar'
  Assert (($adopted -contains 'M_20260925-010000.trn') -and -not ($adopted -contains 'M_20260925-010000.trn.zip.enc')) 'the plain log wins over a possibly half-written encrypted copy'
  Assert (($adopted -contains 'N_20260925-010000.trn.zip.enc') -and -not ($adopted -contains 'N_20260925-010000.trn.zip')) 'an intermediate zip beside its .zip.enc is not shipped'

  # ---- ENC-5. a reconfigure keeps what setup does not own ------------------------------
  $prev = [pscustomobject]@{ SharePath = '\\old'; AlertEmailTo = 'ops@x.test'; ActiveKeyId = 'abc'; EncryptBackups = $true; CreatedUtc = 'first' }
  $merged = Merge-SebPreservedConfig -New ([pscustomobject]@{ SharePath = '\\new'; CreatedUtc = 'now' }) -Previous $prev
  Assert ($merged.SharePath -eq '\\new') 'setup''s own values win'
  Assert ($merged.AlertEmailTo -eq 'ops@x.test' -and $merged.ActiveKeyId -eq 'abc' -and $merged.EncryptBackups -eq $true) 'alerting and the encryption key survive a reconfigure'
  Assert ($merged.CreatedUtc -eq 'first') 'and the host keeps its original creation time (the watchdog''s baseline)'

  # ---- ENC-6. every path that touches encryption asks the preflight first ------------------
  # An old host is faked by shadowing the registry read (the preflight itself runs for real); the
  # real read is always put back.
  $pfKey = New-SebRandomBytes 32
  $pfRing = @{ (Get-SebKeyId $pfKey) = $pfKey }
  $pfBak = Join-Path $encRoot 'pf.bak'
  [IO.File]::WriteAllBytes($pfBak, [byte[]](1..200))
  Protect-SebFile -Source $pfBak -Destination "$pfBak.enc" -Key $pfKey
  Compress-SebFile -Source $pfBak -Destination "$pfBak.zip"
  $pfRead = ${function:Get-SebDotNetRelease}
  $pfConfigDir = $script:SebConfigDir
  try {
    ${function:Get-SebDotNetRelease} = { 400000 }   # a host below 4.7.2 (between 4.6.2 and 4.7)
    $msg = ''; try { [void](Resolve-SebRestoreSource -File "$pfBak.enc" -StagingDir (Join-Path $encRoot 'pf-enc') -Keyring $pfRing) } catch { $msg = $_.Exception.Message }
    Assert ($msg -like '*4.7.2*Release=400000*') "restoring an encrypted set on an old host says why ($msg)"
    Assert (-not (Test-Path -LiteralPath (Join-Path $encRoot 'pf-enc\pf.bak'))) '  and decrypts nothing first'
    $pfGot = Resolve-SebRestoreSource -File "$pfBak.zip" -StagingDir (Join-Path $encRoot 'pf-zip')
    Assert ((Get-FileHash -LiteralPath $pfGot).Hash -eq (Get-FileHash -LiteralPath $pfBak).Hash) 'a zipped, unencrypted set still restores on an old host - the floor is only for encryption'
    # The data pass needs SQL, but with encryption on it must refuse before a key is read or a
    # connection is opened. The config folder is pointed at a scratch one so no real state is read.
    $script:SebConfigDir = Join-Path $encRoot 'pf-config'
    $pfStage = Join-Path $encRoot 'pf-stage'; [void](New-Item -ItemType Directory -Path $pfStage -Force)
    $pfCfg = [pscustomobject]@{ RecoveryMode = 'Simple'; StagingPath = $pfStage; SharePath = (Join-Path $encRoot 'pf-share'); InstanceName = 'I'; NoHashVerify = $false; EncryptBackups = $true }
    $msg = ''; try { [void](Invoke-SebPass -Config $pfCfg) } catch { $msg = $_.Exception.Message }
    Assert ($msg -like '*4.7.2*Release=400000*') "the data pass with encryption on refuses an old host before it reads a key or opens SQL ($msg)"
  }
  finally { ${function:Get-SebDotNetRelease} = $pfRead; $script:SebConfigDir = $pfConfigDir }
  # The CLI handlers run only as a whole script (elevated, against the real config), which a unit
  # suite cannot do. What it can pin is the order that matters: the preflight before any key work.
  $pfAst = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
  $pfClauses = @($pfAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | ForEach-Object { $_.Clauses })
  foreach ($pfCase in @(@('SetupEncryption', 'New-SebEscrow'), @('ImportEncryptionKey', 'Open-SebEscrow'), @('BackupLog', 'Get-SebActiveEncryptionKey'))) {
    $pfBody = ($pfClauses | Where-Object { $_.Item1.Extent.Text -eq ('$' + $pfCase[0]) } | Select-Object -First 1).Item2.Extent.Text
    $pfAt = $pfBody.IndexOf('Assert-SebDotNet'); $pfKeyAt = $pfBody.IndexOf($pfCase[1])
    Assert ($pfAt -ge 0 -and $pfAt -lt $pfKeyAt) "-$($pfCase[0]) runs the preflight before it touches a key"
  }

  # --- hardening Task 10: the recovery key leaves via a DPAPI CurrentUser out-file, not stdout ---
  Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue
  $rkFake = 'ABCD1234-FAKE-KEY0-TEST-0000-1111'
  $rkPath = "$encRoot\rk.bin"
  Protect-SebCurrentUserJson @{ RecoveryKey = $rkFake } $rkPath
  $rkRaw = [IO.File]::ReadAllText($rkPath)
  Assert ($rkRaw -notmatch 'ABCD1234') 'hardening T10: the recovery-key out-file is not plaintext'
  $rkBack = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($rkRaw.Trim()), $null, 'CurrentUser'))
  Assert ($rkBack -match 'ABCD1234') 'hardening T10: it round-trips under DPAPI CurrentUser with no entropy'
  Assert ((($rkBack | ConvertFrom-Json).RecoveryKey) -ceq $rkFake) 'hardening T10: the blob is a flat JSON object with a RecoveryKey field'
  Remove-Item -LiteralPath $rkPath -Force
  Write-SebRecoveryKeyFile -RecoveryText $rkFake -OutFile $rkPath
  $rkOut = Write-SebRecoveryKeyOutput -RecoveryText $rkFake -KeyId 'k1' -OnShare $true -OutFile $rkPath 6>&1 | Out-String
  Assert ($rkOut -notmatch 'ABCD1234') 'hardening T10: with -RecoveryKeyOutFile the key is on neither stdout nor the JSON result'
  Assert ($rkOut -match '"Ok":true' -and $rkOut -match '"KeyId":"k1"' -and $rkOut -notmatch 'RecoveryKey') 'hardening T10: the JSON result is still emitted, without a RecoveryKey field'
  $rkBack2 = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String(([IO.File]::ReadAllText($rkPath)).Trim()), $null, 'CurrentUser'))
  Assert ($rkBack2 -match 'ABCD1234') 'hardening T10: the out-file written by the setup output holds the key'
  $rkOut = Write-SebRecoveryKeyOutput -RecoveryText $rkFake -KeyId 'k1' -OnShare $true -OutFile '' 6>&1 | Out-String
  Assert ($rkOut -match 'ABCD1234-FAKE' -and $rkOut -match '"RecoveryKey"') 'hardening T10: without the parameter the console path is unchanged (key printed and in the JSON)'
  $rkBody = (($pfClauses | Where-Object { $_.Item1.Extent.Text -eq '$SetupEncryption' } | Select-Object -First 1).Item2.Extent.Text)
  Assert ($rkBody -match 'Write-SebRecoveryKeyOutput' -and $rkBody -match '-OutFile \$RecoveryKeyOutFile') 'hardening T10: the -SetupEncryption handler (and so -RotateKey) routes through the out-file branch'
  $rkThrew = ''
  try { Write-SebRecoveryKeyFile -RecoveryText $rkFake -OutFile "$encRoot\no-such-dir\rk.bin" } catch { $rkThrew = $_.Exception.Message }
  Assert ($rkThrew -like 'could not write/verify the recovery-key out-file*') 'hardening T10 fix: a missing parent folder fails early with a clear error'
  $rkClause = ($pfClauses | Where-Object { $_.Item1.Extent.Text -eq '$SetupEncryption' } | Select-Object -First 1).Item2
  $rkNames = @($rkClause.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { @{ N = $_.GetCommandName(); O = $_.Extent.StartOffset } })
  $rkWriteAt = ($rkNames | Where-Object { $_.N -eq 'Write-SebRecoveryKeyFile' } | Select-Object -First 1).O
  $rkRingAt = ($rkNames | Where-Object { $_.N -eq 'Write-SebKeyring' } | Select-Object -First 1).O
  $rkEscAt = ($rkNames | Where-Object { $_.N -eq 'Write-SebEscrowFile' } | Select-Object -First 1).O
  $rkCfgAt = ($rkNames | Where-Object { $_.N -eq 'Write-SebConfig' } | Select-Object -First 1).O
  Assert ($null -ne $rkWriteAt -and $rkWriteAt -lt $rkRingAt -and $rkWriteAt -lt $rkEscAt -and $rkWriteAt -lt $rkCfgAt) 'hardening T10 fix: in -SetupEncryption the out-file is written and verified BEFORE keyring, escrow and config are persisted'
}
finally { Remove-Item -LiteralPath $encRoot -Recurse -Force -ErrorAction SilentlyContinue }

# ======================================================================================
# CONFIDENTIALITY: a plaintext log orphan is never shipped when encryption is on
# ======================================================================================
# The leak this guards: if the encrypted publish throws AFTER BACKUP LOG has run, the plain
# .trn is deliberately left staged as loud evidence. A later pass's Get-SebOrphanLogEntries
# used to adopt it and the drain copied it STRAIGHT to the share with Copy-SebVerified (and
# from there to the Object-Lock offsite bucket, undeletable for the lock period) - a readable
# plaintext backup, the exact opposite of the invariant the pass states: "encryption on means
# every new backup is encrypted or the pass fails - never a quiet fallback to plaintext." With
# encryption on, a non-.enc orphan is now HELD (kept in staging, never drained) and raises a
# critical alert; an already-encrypted orphan still drains so the ciphertext chain is intact.
$confRoot = Join-Path $env:TEMP ('seb-conf-' + [Guid]::NewGuid().ToString('N'))
try {
  $confStage = Join-Path $confRoot 'staging'
  $confShare = Join-Path $confRoot 'share'
  [void](New-Item -ItemType Directory -Force -Path $confStage)
  [void](New-Item -ItemType Directory -Force -Path $confShare)
  foreach ($n in @(
      'App_20260925-031500.trn',                  # plain log stranded by a failed encrypted publish
      'Zip_20260925-031500.trn.zip',              # compressed but NOT encrypted: a zip is not encryption
      'Enc_20260925-031500.trn.enc',              # a properly encrypted orphan
      'Enc_20260925-031500.trn.enc.meta.json')) { # ...with its catalogue sidecar
    Set-Content -LiteralPath (Join-Path $confStage $n) -Value 'x' -Encoding ASCII
  }

  $orph = @(Get-SebOrphanLogEntries -StagingPath $confStage -Encrypt $true -Root $confShare -HostName 'H' -InstanceLabel 'I')
  $byLeaf = @{}; foreach ($e in $orph) { $byLeaf[(Split-Path -Leaf $e.Staged)] = $e }

  Assert ($byLeaf['App_20260925-031500.trn'].Hold -eq $true) 'encryption on: a plain .trn orphan is marked Hold, never handed to the drain'
  Assert ($byLeaf['Zip_20260925-031500.trn.zip'].Hold -eq $true) 'a compressed-but-unencrypted .trn.zip orphan is held too (a zip is not encryption)'
  Assert ($byLeaf['Enc_20260925-031500.trn.enc'].Hold -eq $false) 'an already-encrypted .trn.enc orphan is still drainable'
  Assert ($byLeaf['Enc_20260925-031500.trn.enc.meta.json'].Hold -eq $false) 'and its sidecar drains with it'

  $drain = @($orph | Where-Object { -not $_.Hold })
  $held = @($orph | Where-Object { $_.Hold })
  Assert ($held.Count -ge 2) 'the plaintext orphans are held, not dropped - the pass keeps their bytes in staging as evidence'
  foreach ($h in $held) { Assert (Test-Path -LiteralPath $h.Staged) 'a held orphan still exists in staging (retained locally, just not shipped)' }

  # Drain only the drainable set, exactly as a pass does, and prove the share stays clean.
  $stillConf = @(Sync-SebPending -Pending $drain -StagingPath $confStage -SharePath $confShare)
  Assert ($stillConf.Count -eq 0) 'the encrypted orphan drains with nothing left pending'
  $onShare = @(Get-ChildItem -LiteralPath $confShare -Recurse -File -ErrorAction SilentlyContinue)
  $leak = @($onShare | Where-Object { $_.Name -match '\.(bak|dif|trn)(\.zip)?$' })
  Assert ($leak.Count -eq 0) 'NO plaintext (non-.enc) backup ever reaches the share when encryption is on'
  Assert (@($onShare | Where-Object { $_.Name -eq 'Enc_20260925-031500.trn.enc' }).Count -eq 1) 'the encrypted orphan itself did reach the share - the ciphertext chain is not broken'
  Assert (Test-Path -LiteralPath (Join-Path $confStage 'App_20260925-031500.trn')) 'the stranded plaintext .trn is still in staging, never copied out'

  # Encryption OFF (the default) is unchanged: the plain .trn is adopted for the drain as before.
  $orphOff = @(Get-SebOrphanLogEntries -StagingPath $confStage -Root $confShare -HostName 'H' -InstanceLabel 'I')
  $offPlain = @($orphOff | Where-Object { (Split-Path -Leaf $_.Staged) -eq 'App_20260925-031500.trn' })[0]
  Assert ($offPlain -and -not $offPlain.Hold) 'encryption off: a plain .trn orphan is still adopted for the drain (unchanged behaviour)'

  # The held plaintext raises a critical alert operators actually see.
  $hc = @(Get-SebHeldPlaintextCondition -Count $held.Count)
  Assert ($hc.Count -eq 1 -and $hc[0].Severity -eq 'critical' -and $hc[0].Key -eq 'held-plaintext') 'held plaintext is its own critical alert condition'
  Assert ((@(Get-SebHeldPlaintextCondition -Count 0)).Count -eq 0) 'and no held plaintext means no alert'
}
finally { Remove-Item -LiteralPath $confRoot -Recurse -Force -ErrorAction SilentlyContinue }

# ======================================================================================
# RESTORE TESTING
# ======================================================================================
function New-CatEntry($kind, $file, $first, $last, $dbLsn, $ckpt, $finish) {
  [pscustomobject]@{ Kind = $kind; File = $file; FirstLSN = [decimal]$first; LastLSN = [decimal]$last; DatabaseBackupLSN = [decimal]$dbLsn; CheckpointLSN = [decimal]$ckpt; Finish = [datetime]$finish }
}
# ---- RT-1. the latest-recoverable plan ------------------------------------------------
$oldFull = New-CatEntry 'full' 'F1.bak' 100 200 0 150 '2026-09-24 00:00'
$newFull = New-CatEntry 'full' 'F2.bak' 1000 1100 0 1050 '2026-09-25 00:00'
$p = Get-SebLatestRestorePlan -Catalogue @($oldFull, $newFull)
Assert ($null -eq $p.Error -and @($p.Steps).Count -eq 1 -and $p.Steps[0].File -eq 'F2.bak') 'full only: the NEWEST full is restored'
Assert ($p.Steps[0].Recovery -and $null -eq $p.Steps[0].StopAt) 'and it is the recovering step, with no STOPAT'
Assert ($p.RecoveredTo -eq [datetime]'2026-09-25 00:00') 'recovered to the full''s finish'
$diffOld = New-CatEntry 'diff' 'D1.dif' 300 400 100 0 '2026-09-24 12:00'      # based on the old full's checkpoint? no: 100 != 150
$diffOld2 = New-CatEntry 'diff' 'D0.dif' 300 400 150 0 '2026-09-24 12:00'     # based on the OLD full
$diffNew = New-CatEntry 'diff' 'D2.dif' 1200 1300 1050 0 '2026-09-25 06:00'   # based on the new full
$p = Get-SebLatestRestorePlan -Catalogue @($oldFull, $newFull, $diffOld, $diffOld2, $diffNew)
Assert (@($p.Steps).Count -eq 2 -and $p.Steps[1].File -eq 'D2.dif' -and $p.Steps[1].Recovery) 'full + the differential taken on THAT full (CheckpointLSN), which recovers'
Assert (-not $p.Steps[0].Recovery) 'the full before it does not recover'
$l1 = New-CatEntry 'log' 'L1.trn' 1250 1350 0 0 '2026-09-25 06:15'   # starts before the diff's end, ends past it
$l2 = New-CatEntry 'log' 'L2.trn' 1350 1400 0 0 '2026-09-25 06:30'
$l2dup = New-CatEntry 'log' 'L2.trn.zip' 1350 1400 0 0 '2026-09-25 06:30'
$lOld = New-CatEntry 'log' 'L0.trn' 900 1000 0 0 '2026-09-24 23:45'   # ends before the chain point
$p = Get-SebLatestRestorePlan -Catalogue @($newFull, $diffNew, $lOld, $l2, $l1, $l2dup)
Assert ((@($p.Steps) | ForEach-Object { $_.File }) -join ',' -eq 'F2.bak,D2.dif,L1.trn,L2.trn') "full, diff, then every later log in LSN order, older and duplicate logs skipped (got $((@($p.Steps) | ForEach-Object { $_.File }) -join ','))"
Assert ($p.Steps[3].Recovery -and -not $p.Steps[2].Recovery -and -not $p.Steps[1].Recovery) 'only the last log recovers'
Assert ($p.RecoveredTo -eq [datetime]'2026-09-25 06:30') 'recovered to the newest log - the whole chain is proven'
$l3gap = New-CatEntry 'log' 'L3.trn' 1500 1600 0 0 '2026-09-25 07:00'
$p = Get-SebLatestRestorePlan -Catalogue @($newFull, $diffNew, $l1, $l2, $l3gap)
Assert ($p.Error -like '*chain is broken*L3.trn*') 'a gap in the log chain fails the test, naming the file after it'
Assert ((Get-SebLatestRestorePlan -Catalogue @($l1)).Error -like '*no full backup*') 'no full at all: an error, not an empty plan'

# ---- RT-2. the SQL for a final step without STOPAT ----------------------------------
$sqlFull = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'full'; File = 'C:\s\F.bak'; Recovery = $true; StopAt = $null }) -RestoreAs 'T' -MoveClauses @("MOVE 'a' TO 'b'")
Assert ($sqlFull -like "*WITH RECOVERY, MOVE 'a' TO 'b'") "a recovering full: WITH RECOVERY plus its MOVEs (got $sqlFull)"
$sqlDiff = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'diff'; File = 'C:\s\D.dif'; Recovery = $true; StopAt = $null }) -RestoreAs 'T'
Assert ($sqlDiff -like '*WITH RECOVERY') 'a recovering differential: WITH RECOVERY'
$sqlLog = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'log'; File = 'C:\s\L.trn'; Recovery = $true; StopAt = $null }) -RestoreAs 'T'
Assert ($sqlLog -like 'RESTORE LOG * WITH RECOVERY' -and $sqlLog -notlike '*STOPAT*') 'a recovering log with no target: WITH RECOVERY, no STOPAT'
$sqlPit = Get-SebRestoreStepSql -Step ([pscustomobject]@{ Kind = 'full'; File = 'C:\s\F.bak'; Recovery = $false; StopAt = $null }) -RestoreAs 'T'
Assert ($sqlPit -like '*WITH NORECOVERY*') 'a non-final full is unchanged: NORECOVERY'

# ---- RT-3. rotation, naming, space, conditions ----------------------------------------
$hist = ('{"B":{"LastUtc":"2026-09-20T03:30:00.0000000Z"},"A":{"LastUtc":"2026-09-24T03:30:00.0000000Z"}}' | ConvertFrom-Json)
Assert ((Select-SebRestoreTestDatabase -Databases @('A', 'B', 'C') -History $hist) -eq 'C') 'a database never tested goes first'
Assert ((Select-SebRestoreTestDatabase -Databases @('A', 'B') -History $hist) -eq 'B') 'then the one tested longest ago'
Assert ((Select-SebRestoreTestDatabase -Databases @('Zed', 'Alpha') -History $null) -eq 'Alpha') 'ties go alphabetically'
Assert ($null -eq (Select-SebRestoreTestDatabase -Databases @() -History $null)) 'nothing on the share: nothing to test'
Assert ((Get-SebRestoreTestName -Database 'Sales-2026 (EU)') -eq 'SebRestoreTest_Sales_2026__EU_') 'the scratch name is the reserved prefix plus a sanitised name'
Assert (Test-SebRestoreTestSpace -RequiredBytes 1000 -FreeBytes 1100) 'exactly 10% headroom is enough'
Assert (-not (Test-SebRestoreTestSpace -RequiredBytes 1000 -FreeBytes 1099)) 'one byte less is not'
$c = @(Get-SebRestoreTestConditions -Result ([pscustomobject]@{ Database = 'AppDb'; Result = 'failed'; Message = 'OS error 5' }))
Assert ($c.Count -eq 1 -and $c[0].Key -eq 'restore-test-failed:AppDb' -and $c[0].Severity -eq 'critical' -and $c[0].Owner -eq 'restore-test:AppDb') 'a failed test: critical, keyed and owned per database'
$c = @(Get-SebRestoreTestConditions -Result ([pscustomobject]@{ Database = 'AppDb'; Result = 'skipped'; Message = 'no space' }))
Assert ($c.Count -eq 1 -and $c[0].Severity -eq 'warning') 'a skipped test: a warning'
Assert (@(Get-SebRestoreTestConditions -Result ([pscustomobject]@{ Database = 'AppDb'; Result = 'ok'; Message = '' })).Count -eq 0) 'a passed test: nothing (and it resolves an earlier failure)'
$threw = $false; try { Remove-SebRestoreTestDatabase -Connection $null -Name 'AppDb' } catch { $threw = ($_.Exception.Message -like '*not a restore-test database*') }
Assert $threw 'the scratch-database drop refuses any name without the reserved prefix - before touching SQL'
$c = Get-SebSetupCarryOver -Existing ([pscustomobject]@{ RestoreTesting = $true; RestoreTestTime = '02:15' }) -Bound @('Setup') -Values @{ RestoreTesting = $false; RestoreTestTime = '03:30' }
Assert ($c.RestoreTesting -eq $true -and $c.RestoreTestTime -eq '02:15') 'a reconfigure keeps restore testing as it was'
$wdCfg = [pscustomobject]@{ IntervalHours = 6; RecoveryMode = 'Simple'; RestoreTesting = $true; CreatedUtc = (Get-Date).ToUniversalTime().ToString('o') }
$keys = @(Get-SebWatchdogConditions -AlertConfig (Get-SebAlertConfig $wdCfg) -Config $wdCfg -State ([pscustomobject]@{}) -Schedule ([pscustomobject]@{ ServicePresent = $false; MainTaskState = 'Ready'; LogTaskState = 'absent'; RestoreTestTaskState = 'Disabled' }) -NowUtc (Get-Date).ToUniversalTime() | ForEach-Object { $_.Key })
Assert ($keys -contains 'restore-test-task-missing') 'the watchdog notices a disabled restore-test task'
$wdCfg.RestoreTesting = $false
$keys = @(Get-SebWatchdogConditions -AlertConfig (Get-SebAlertConfig $wdCfg) -Config $wdCfg -State ([pscustomobject]@{}) -Schedule ([pscustomobject]@{ ServicePresent = $false; MainTaskState = 'Ready'; LogTaskState = 'absent'; RestoreTestTaskState = 'absent' }) -NowUtc (Get-Date).ToUniversalTime() | ForEach-Object { $_.Key })
Assert (-not ($keys -contains 'restore-test-task-missing')) 'but not when restore testing is off'

# ---- ALERT-8. the app and the engine agree on the alert flags -----------------------
# The app builds -ConfigureAlerts from its own string table; a renamed or misspelled flag
# would fail only at the moment an operator saves, elevated, with a binding error. So every
# flag the app can emit must be a real engine parameter, and every value it offers for a
# ValidateSet parameter must be one the engine accepts.
$appSrc = [IO.File]::ReadAllText((Join-Path $root 'wpf\App.cs'))
$engineAst = [System.Management.Automation.Language.Parser]::ParseFile($script, [ref]$null, [ref]$null)
$engineParams = @{}
foreach ($p in $engineAst.ParamBlock.Parameters) { $engineParams[$p.Name.VariablePath.UserPath] = $p }
$m = [regex]::Match($appSrc, '(?s)static string BuildAlertArgs.*?\n    \}')
Assert $m.Success 'App.cs has BuildAlertArgs'
$flags = @([regex]::Matches($m.Value, '"(Alert\w+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Assert ($flags.Count -ge 10) "the app emits the alert settings ($($flags.Count) flags)"
foreach ($f in $flags) { Assert ($engineParams.ContainsKey($f)) "the engine has -$f" }
Assert ($m.Value -match '-AlertSecretsFile' -and $engineParams.ContainsKey('AlertSecretsFile')) 'secrets are handed over by file (-AlertSecretsFile), never as a value'
foreach ($pair in @(@('AlertWebhookKind', @('None', 'Teams', 'Slack', 'Generic')), @('AlertSmtpTls', @('On', 'Off')))) {
  $vs = @($engineParams[$pair[0]].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })
  $allowed = @($vs[0].PositionalArguments | ForEach-Object { $_.Value })
  foreach ($v in $pair[1]) { Assert ($allowed -contains $v) "the engine accepts -$($pair[0]) $v" }
}
# The setup/reschedule flags the app emits (ProtectionArgs) - same rule.
$pm = [regex]::Match($appSrc, '(?s)static string ProtectionArgs.*?\n    \}')
Assert $pm.Success 'App.cs has ProtectionArgs'
foreach ($f in @([regex]::Matches($pm.Value, '" -(\w+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)) {
  Assert ($engineParams.ContainsKey($f)) "the engine has -$f (sent by setup and reschedule)"
}
$rtSet = @(@($engineParams['RestoreTesting'].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })[0].PositionalArguments | ForEach-Object { $_.Value })
Assert (($rtSet -contains 'On') -and ($rtSet -contains 'Off')) 'the engine accepts -RestoreTesting On and Off, which is what the app sends'
# Encryption jobs: every engine flag the app puts on their command lines must exist, and
# the passphrase / recovery key only ever travel as a secrets FILE.
foreach ($f in @('SetupEncryption', 'RotateKey', 'ImportEncryptionKey', 'EncryptionSecretsFile', 'EncryptBackups')) {
  Assert ($appSrc -match ('-' + $f + '\b')) "App.cs emits -$f"
  Assert ($engineParams.ContainsKey($f)) "the engine has -$f"
}
$ebSet = @(@($engineParams['EncryptBackups'].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })[0].PositionalArguments | ForEach-Object { $_.Value })
Assert (($ebSet -contains 'On') -and ($ebSet -contains 'Off')) 'the engine accepts -EncryptBackups On and Off, which is what the app sends'
Assert ($appSrc -notmatch '-Passphrase\b' -and $appSrc -notmatch '-RecoveryKey\b') 'the app never passes a passphrase or recovery key as a command-line value'
# Offsite: the flags BuildOffsiteArgs emits exist; the lock mode it offers is accepted; the
# access keys only ever travel as a secrets FILE.
$om = [regex]::Match($appSrc, '(?s)static string BuildOffsiteArgs.*?\n    \}')
Assert $om.Success 'App.cs has BuildOffsiteArgs'
foreach ($f in @(@([regex]::Matches($om.Value, '"(Offsite\w+)"') | ForEach-Object { $_.Groups[1].Value }) + @('ConfigureOffsite', 'SyncOffsite', 'DisableOffsite') | Sort-Object -Unique)) {
  Assert ($engineParams.ContainsKey($f)) "the engine has -$f"
}
$lmSet = @(@($engineParams['OffsiteLockMode'].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })[0].PositionalArguments | ForEach-Object { $_.Value })
Assert (($lmSet -contains 'Compliance') -and ($lmSet -contains 'Governance')) 'the engine accepts both lock modes the app offers'
Assert ($appSrc -notmatch '-SecretAccessKey\b' -and $appSrc -notmatch '-AccessKeyId\b') 'the app never passes an access key as a command-line value'
foreach ($job in @('--configure-alerts', '--test-alert', '--clear-alerts', '--test-restore', '--setup-encryption', '--import-encryption-key', '--configure-offsite', '--sync-offsite', '--disable-offsite')) {
  Assert ($appSrc -match [regex]::Escape('"' + $job + '"')) "App.cs handles the $job job"
}

# --- T7: encryption-established is readable unelevated from public.json ---
$t7Dir = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-t7-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $t7Dir -Force | Out-Null
$t7Saved = $script:SebConfigDir
try {
  $script:SebConfigDir = $t7Dir
  $pub = Get-SebPublicPath
  (@{ DataSource = 'fake-inst'; SharePath = 'C:\fake\share'; EncryptBackups = $true; ActiveKeyId = 'abcd0000abcd0000' } | ConvertTo-Json) | Set-Content -LiteralPath $pub -Encoding ASCII
  $cfgP = Get-SebConfigPath
  if (Test-Path -LiteralPath $cfgP) { Remove-Item -LiteralPath $cfgP -Force }
  $ctx7 = Read-SebRestoreContext
  Assert ($ctx7.ActiveKeyId -eq 'abcd0000abcd0000') 'the restore context surfaces ActiveKeyId from public.json (unelevated)'
  Assert ($ctx7.EncryptBackups -eq $true) 'the restore context surfaces EncryptBackups from public.json'
  Assert (Test-SebEncryptionEstablished $ctx7) 'that context reads as established'
  (@{ DataSource = 'fake-inst'; SharePath = 'C:\fake\share'; EncryptBackups = $false } | ConvertTo-Json) | Set-Content -LiteralPath $pub -Encoding ASCII
  $ctx8 = Read-SebRestoreContext
  Assert ($ctx8.EncryptBackups -eq $false -and $ctx8.ActiveKeyId -eq '') 'absent key / false flag default to off and empty'
  Assert (-not (Test-SebEncryptionEstablished $ctx8)) 'a never-encrypted instance reads as not established'
  Assert (Test-SebEncryptionEstablished ([pscustomobject]@{ EncryptBackups = $false; ActiveKeyId = 'k1' })) 'a key id alone counts as established'
  Assert (Test-SebEncryptionEstablished ([pscustomobject]@{ EncryptBackups = $true; ActiveKeyId = '' })) 'the flag alone counts as established'
  Assert (-not (Test-SebEncryptionEstablished $null)) 'a null context is not established'
}
finally { $script:SebConfigDir = $t7Saved; Remove-Item -LiteralPath $t7Dir -Recurse -Force -ErrorAction SilentlyContinue }

# --- T8: once encryption is established, a non-.enc restore source is dropped / refused ---
$t8Root = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-t8-' + [guid]::NewGuid().ToString('N'))
try {
  $t8Dir = Join-Path $t8Root 'host/inst/APPDB/hourly'
  New-Item -ItemType Directory -Path $t8Dir -Force | Out-Null
  $t8Side = '{"FirstLSN":1,"LastLSN":2,"DatabaseBackupLSN":1,"CheckpointLSN":1,"Finish":"2026-09-05T07:00:00.0000000Z"}'
  $t8v2 = Join-Path $t8Dir 'APPDB_20260905-070000.bak.enc'
  $t8v1 = Join-Path $t8Dir 'APPDB_20260905-080000.bak.enc'
  $t8bare = Join-Path $t8Dir 'APPDB_20260905-090000.bak'
  foreach ($f in @($t8v2, $t8v1, $t8bare)) {
    Set-Content -LiteralPath $f -Value 'x' -Encoding ASCII
    Set-Content -LiteralPath ($f + '.meta.json') -Value $t8Side -Encoding ASCII
  }
  $n8 = { param($set) @($set | Where-Object { $_.File -notlike '*.enc' }).Count }
  $e8 = { param($set) @($set | Where-Object { $_.File -like '*.enc' }).Count }
  $cArgs = @{ Connection = $null; Root = $t8Root; HostName = 'host'; InstanceLabel = 'inst'; Database = 'APPDB' }

  $all = @(Get-SebPointCatalogue @cArgs)
  Assert ($all.Count -eq 3) 'default (not established): all three files are in the point catalogue'
  $set = @(Get-SebPointCatalogue @cArgs -Established $true -AllowUnencrypted $false)
  Assert ((& $n8 $set) -eq 0) 'established: the bare .bak is excluded from the point catalogue'
  Assert ((& $e8 $set) -eq 2) 'established: both .enc files (v1 and v2 era) are kept'
  $set2 = @(Get-SebPointCatalogue @cArgs -Established $true -AllowUnencrypted $true)
  Assert ((& $n8 $set2) -eq 1 -and $set2.Count -eq 3) 'the allow-flag re-admits the bare .bak'
  $set3 = @(Get-SebPointCatalogue @cArgs -Established $false -AllowUnencrypted $false)
  Assert ($set3.Count -eq 3) 'not established: nothing is excluded even without the allow-flag'

  $rc = @(Get-SebRestoreCatalogue -Root $t8Root)
  Assert ($rc.Count -eq 3) 'default: the restore list shows all three files'
  $rc1 = @(Get-SebRestoreCatalogue -Root $t8Root -Established $true -AllowUnencrypted $false)
  Assert ($rc1.Count -eq 2 -and @($rc1 | Where-Object { $_.Path -notlike '*.enc' }).Count -eq 0) 'established: the restore list drops the bare .bak, keeps both .enc'
  $rc2 = @(Get-SebRestoreCatalogue -Root $t8Root -Established $true -AllowUnencrypted $true)
  Assert ($rc2.Count -eq 3) 'established + allow-flag: the restore list keeps the bare .bak'

  # Retention/status see everything regardless.
  Assert (@(Get-SebFolderFacts -Directory $t8Dir | Where-Object { $_.FullName -notlike '*.meta.json' }).Count -ge 3) 'Get-SebFolderFacts still sees every file'

  $stage = Join-Path $t8Root 'stage'
  $msg = ''; $out = $null
  try { $out = Resolve-SebRestoreSource -File $t8bare -StagingDir $stage -Established $true } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*-AllowUnencryptedSource*' -and $null -eq $out) 'established: resolving a bare source is refused, with no output'
  $msg = ''; $out = $null
  try { $out = Resolve-SebRestoreSource -File ($t8bare + '.zip') -StagingDir $stage -Established $true } catch { $msg = $_.Exception.Message }
  Assert ($msg -ne '' -and $null -eq $out) 'established: a .zip source is refused too'
  $ok8 = Resolve-SebRestoreSource -File $t8bare -StagingDir $stage -Established $true -AllowUnencryptedSource $true
  Assert ($ok8 -eq $t8bare) 'the allow-flag lets a bare source through'
  $ok9 = Resolve-SebRestoreSource -File $t8bare -StagingDir $stage
  Assert ($ok9 -eq $t8bare) 'not established: a bare source resolves as before'
  $msg = ''; $out = $null
  try { $out = Get-SebRestoreSource -Connection $null -File $t8bare -Established $true } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*-AllowUnencryptedSource*' -and $null -eq $out) 'established: Get-SebRestoreSource refuses a bare source with no output'
  $gp = Get-SebRestoreSource -Connection $null -File $t8bare -Established $true -AllowUnencryptedSource $true
  Assert ($gp.Source -eq $t8bare) 'Get-SebRestoreSource honours the allow-flag'
  Remove-SebRestoreSource $gp
}
finally { Remove-Item -LiteralPath $t8Root -Recurse -Force -ErrorAction SilentlyContinue }

# --- WBR I2: the refuse-unencrypted gate follows the CURRENT EncryptBackups toggle ---
$g1 = [pscustomobject]@{ EncryptBackups = $false; ActiveKeyId = 'k1' }
$g2 = [pscustomobject]@{ EncryptBackups = $true; ActiveKeyId = '' }
$g3 = [pscustomobject]@{ EncryptBackups = $true; ActiveKeyId = 'k1' }
Assert (-not (Test-SebRefuseUnencrypted $g1)) 'EncryptBackups off with a key kept: the gate is OFF (plaintext admitted)'
Assert (Test-SebEncryptionEstablished $g1) '  while the instance still reads as established for its other uses'
Assert (Test-SebRefuseUnencrypted $g2) 'EncryptBackups on (no key yet): the gate is ON'
Assert (Test-SebRefuseUnencrypted $g3) 'EncryptBackups on with a key: the gate is ON'
Assert (-not (Test-SebRefuseUnencrypted $null)) 'a null context never refuses'
Assert (-not (Test-SebRefuseUnencrypted ([pscustomobject]@{ DataSource = 'x' }))) 'a context without the flag never refuses'
$i2Root = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-i2-' + [guid]::NewGuid().ToString('N'))
try {
  $i2Dir = Join-Path $i2Root 'host/inst/APPDB/hourly'
  New-Item -ItemType Directory -Path $i2Dir -Force | Out-Null
  $i2Side = '{"FirstLSN":1,"LastLSN":2,"DatabaseBackupLSN":1,"CheckpointLSN":1,"Finish":"2026-09-05T07:00:00.0000000Z"}'
  $i2a = Join-Path $i2Dir 'APPDB_20260905-070000.bak'
  $i2b = Join-Path $i2Dir 'APPDB_20260905-080000.bak'
  foreach ($f in @($i2a, $i2b)) { Set-Content -LiteralPath $f -Value 'x' -Encoding ASCII; Set-Content -LiteralPath ($f + '.meta.json') -Value $i2Side -Encoding ASCII }
  $i2Args = @{ Connection = $null; Root = $i2Root; HostName = 'host'; InstanceLabel = 'inst'; Database = 'APPDB' }
  $cOff = @(Get-SebPointCatalogue @i2Args -Established (Test-SebRefuseUnencrypted $g1) -AllowUnencrypted $false)
  Assert ($cOff.Count -eq 2) 'gate off (EncryptBackups Off, key kept): both plaintext sets are in the point catalogue'
  $cnt = 0
  $cOn = @(Get-SebPointCatalogue @i2Args -Established (Test-SebRefuseUnencrypted $g3) -AllowUnencrypted $false -ExcludedCount ([ref]$cnt))
  Assert ($cOn.Count -eq 0 -and $cnt -eq 2) "gate on: both plaintext sets are excluded and counted (excluded=$cnt)"
  $rOff = @(Get-SebRestoreCatalogue -Root $i2Root -Established (Test-SebRefuseUnencrypted $g1) -AllowUnencrypted $false)
  Assert ($rOff.Count -eq 2) 'gate off: the restore list shows the plaintext sets'
  $rOn = @(Get-SebRestoreCatalogue -Root $i2Root -Established (Test-SebRefuseUnencrypted $g3) -AllowUnencrypted $false)
  Assert ($rOn.Count -eq 0) 'gate on: the restore list hides the plaintext sets'

  # -TestRestore: say WHY there is no plan, with the count
  $plainOnly = Resolve-SebRestoreTestPlan -Catalogue $cOn -Excluded $cnt
  Assert ($plainOnly.Error -like '*2 plaintext backup set(s) were excluded*' -and $plainOnly.Error -like '*encrypted full*' -and $plainOnly.Error -like '*-AllowUnencryptedSource*') 'restore test: a plaintext-only catalogue names the exclusion and its count, not a bare "no full"'
  $bare = Resolve-SebRestoreTestPlan -Catalogue @() -Excluded 0
  Assert ($bare.Error -like '*no full backup*' -and $bare.Error -notlike '*excluded*') 'restore test: with nothing excluded the plain no-full error is unchanged'
  $okPlan = Resolve-SebRestoreTestPlan -Catalogue $cOff -Excluded 0
  Assert (-not $okPlan.Error -and @($okPlan.Steps).Count -ge 1) 'restore test: an admitted plaintext catalogue yields a plan'
  $stale = Resolve-SebRestoreTestPlan -Catalogue $cOff -Excluded 3
  Assert (-not $stale.Error -and $stale.Note -like '*3 plaintext backup set(s) were excluded*') 'restore test: a usable plan with exclusions carries a note naming the count'
}
finally { Remove-Item -LiteralPath $i2Root -Recurse -Force -ErrorAction SilentlyContinue }

# --- polish: the refusal says what the gate actually is, and a pre-verified chain warns once ---
$plRoot = Join-Path $env:TEMP ('seb-polish-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $plRoot -Force)
$realLog = ${function:Write-SebLog}
try {
  $script:polishLog = @()
  ${function:Write-SebLog} = { param([string]$Message, [string]$Level = 'INFO') $script:polishLog += ('{0}|{1}' -f $Level, $Message) }
  $plBare = Join-Path $plRoot 'APPDB_20261029-120000.bak'
  [IO.File]::WriteAllBytes($plBare, [byte[]](1..64))

  foreach ($resolver in @(
      { Resolve-SebRestoreSource -File $plBare -StagingDir (Join-Path $plRoot 'st') -Established $true },
      { Get-SebRestoreSource -Connection $null -File $plBare -Established $true })) {
    $msg = ''; try { [void](& $resolver) } catch { $msg = $_.Exception.Message }
    Assert ($msg -like '*encryption is on (or a key was imported) for this instance*' -and $msg -notlike '*established*') "the plaintext refusal names both reasons the gate can be on ($msg)"
  }
  $msg = ''; try { Invoke-SebRestoreSteps -Connection $null -Steps @([pscustomobject]@{ Kind = 'full'; File = $plBare }) -RestoreAs 'Scratch' -DataDir $plRoot -LogDir $plRoot -WorkDir $plRoot -Established $true } catch { $msg = $_.Exception.Message }
  Assert ($msg -like '*encryption is on (or a key was imported) for this instance*' -and $msg -notlike '*established*') "the chain pre-check refusal says the same ($msg)"

  $script:polishLog = @()
  [void](Get-SebRestoreCatalogue -Root $plRoot -Established $true -AllowUnencrypted $false)
  $excl = @($script:polishLog | Where-Object { $_ -like 'WARN|excluding*' })
  Assert ($excl.Count -eq 1 -and $excl[0] -like '*encryption is on (or a key was imported)*' -and $excl[0] -notlike '*established*') "the restore-list exclusion warning names both reasons ($($excl -join ';'))"

  $script:polishLog = @()
  $plShare = Join-Path $plRoot 'share'
  $plDir = Get-SebBackupPath -Root $plShare -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -Kind 'hourly'
  [void](New-Item -ItemType Directory -Path $plDir -Force); Copy-Item -LiteralPath $plBare -Destination $plDir
  [void](Get-SebPointCatalogue -Connection $null -Root $plShare -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -Established $true -AllowUnencrypted $false)
  $excl = @($script:polishLog | Where-Object { $_ -like 'WARN|excluding*' })
  Assert ($excl.Count -eq 1 -and $excl[0] -like '*encryption is on (or a key was imported)*') "so does the point-in-time exclusion warning ($($excl -join ';'))"
  $plWhy = (Resolve-SebRestoreTestPlan -Catalogue @() -Excluded 2).Error
  Assert ($plWhy -like '*2 plaintext backup set(s) were excluded because encryption is on (or a key was imported)*') "and the restore test's reason ($plWhy)"

  $plKey = New-SebRandomBytes 32
  $plRing = @{ (Get-SebKeyId $plKey) = $plKey }
  $noCtx = Join-Path $plRoot 'noctx.bak.enc'
  Protect-SebFile -Source $plBare -Destination $noCtx -Key $plKey
  $loneCtx = Join-Path $plRoot 'lone.bak.enc'
  $line = Get-SebEncContextLine @{ Host = 'H'; Instance = 'I'; Db = 'APPDB'; PlainName = 'lone.bak'; SidecarHash = '-' }
  Protect-SebFile -Source $plBare -Destination $loneCtx -Key $plKey -Context ([Text.Encoding]::UTF8.GetBytes($line))
  foreach ($case in @(@($noCtx, 'an empty-context file'), @($loneCtx, 'a lone file'))) {
    $script:polishLog = @()
    Unprotect-SebFile -Source $case[0] -Destination '' -Keyring $plRing -VerifyOnly
    Assert (@($script:polishLog | Where-Object { $_ -like 'WARN|*' }).Count -eq 0) "$($case[1]): the pre-verify pass stays quiet"
    Unprotect-SebFile -Source $case[0] -Destination ($case[0] + '.out') -Keyring $plRing
    Assert (@($script:polishLog | Where-Object { $_ -like 'WARN|*' }).Count -eq 1) "$($case[1]): the restore itself warns exactly once"
  }
}
finally {
  ${function:Write-SebLog} = $realLog
  Remove-Item -LiteralPath $plRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- I1: the slot check must not switch itself off for a share path that is merely spelled oddly ----
$i1 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-i1-' + [Guid]::NewGuid().ToString('N'))
$i1Share = Join-Path $i1 'A Long Share Folder Name'
$i1Key = New-SebRandomBytes 32
$i1Ring = @{ (Get-SebKeyId $i1Key) = $i1Key }
$i1Keyring = ${function:Read-SebKeyring}
$i1Cat = ${function:Get-SebPointCatalogue}
$i1Plan = ${function:Get-SebRestorePlan}
$i1TestPlan = ${function:Resolve-SebRestoreTestPlan}
$i1Table = ${function:Invoke-SebSqlTable}
$i1Non = ${function:Invoke-SebSqlNonQuery}
try {
  # A backup taken from database OTHERDB, copied into APPDB's folder - what a share writer can do.
  $i1Dir = Get-SebBackupPath -Root $i1Share -HostName $env:COMPUTERNAME -InstanceLabel 'I' -Database 'APPDB' -Kind 'hourly'
  [void](New-Item -ItemType Directory -Path $i1Dir -Force)
  $i1Plain = Join-Path $i1 'plain.bin'; Set-Content -LiteralPath $i1Plain -Value 'data' -Encoding ASCII
  $i1Name = 'APPDB_20261029-120000.bak'
  $i1Line = Get-SebEncContextLine @{ Host = (Get-SebSafeName $env:COMPUTERNAME); Instance = 'I'; Db = 'OTHERDB'; PlainName = $i1Name; SidecarHash = '-' }
  $i1File = Join-Path $i1Dir ($i1Name + '.enc')
  Protect-SebFile -Source $i1Plain -Destination $i1File -Key $i1Key -Context ([Text.Encoding]::UTF8.GetBytes($i1Line))

  function Get-I1Refusal([string]$SharePath, [string]$File = $i1File) {
    try {
      $exp = Get-SebEncRestoreExpected -File $File -SharePath $SharePath
      Unprotect-SebFile -Source $File -Destination '' -Keyring $i1Ring -Expected $exp -VerifyOnly
    }
    catch { return [string]$_.Exception.Message }
    return 'ADMITTED'
  }

  $leafDir = Split-Path -Leaf $i1Share
  $forms = [ordered]@{
    'canonical'             = $i1Share
    'a \.\ segment'         = "$i1\.\$leafDir"
    'a x\.. segment'        = "$i1\x\..\$leafDir"
    'a doubled separator'   = "$i1\\$leafDir"
    'a trailing dot'        = "$i1Share."
    'a trailing space'      = "$i1Share "
    'forward slashes'       = $i1Share.Replace('\', '/')
    'the \\?\ prefix'       = "\\?\$i1Share"
  }
  $fso = New-Object -ComObject Scripting.FileSystemObject
  $i1Short = [string]$fso.GetFolder($i1Share).ShortPath
  if ($i1Short -ne $i1Share) { $forms['an 8.3 short name'] = $i1Short }
  else { Write-Host '  NOTE: this volume has no 8.3 names - the short-name form was not tested' }
  foreach ($k in @($forms.Keys)) {
    $m = Get-I1Refusal $forms[$k]
    Assert ($m -like '*moved or substituted*') "share path with $k still checks the slot ($m)"
  }
  Push-Location -LiteralPath $i1
  try {
    foreach ($rel in @(".\$leafDir", $leafDir, ".\x\..\$leafDir")) {
      $m = Get-I1Refusal $rel
      Assert ($m -like '*moved or substituted*') "a relative share path '$rel' still checks the slot ($m)"
    }
  }
  finally { Pop-Location }
  # ... and the same for an oddly spelled file under a canonical share.
  foreach ($odd in @("$i1Share\.\$($i1File.Substring($i1Share.Length + 1))", "$i1Share.\$($i1File.Substring($i1Share.Length + 1))", "\\?\$i1File")) {
    $m = Get-I1Refusal $i1Share $odd
    Assert ($m -like '*moved or substituted*') "an oddly spelled file path is checked too ($odd -> $m)"
  }

  # -RestoreToPoint and -TestRestore know which slot was asked for: they pass it, and never trust the path.
  ${function:Read-SebKeyring} = { return $i1Ring }
  $i1Steps = @([pscustomobject]@{ Kind = 'full'; File = $i1File; Recovery = $true; StopAt = $null })
  $i1Elsewhere = Join-Path $i1 'elsewhere'   # a share path that says nothing about the file
  $i1Slot = @{ Host = (Get-SebSafeName $env:COMPUTERNAME); Instance = 'I'; Db = 'APPDB' }
  $m = ''; try { Invoke-SebRestoreSteps -Connection $null -Steps $i1Steps -RestoreAs 'Scratch' -DataDir $i1 -LogDir $i1 -WorkDir $i1 -SharePath $i1Elsewhere -ExpectedSlot $i1Slot } catch { $m = $_.Exception.Message }
  Assert ($m -like '*moved or substituted*') "the step runner checks a chain against the slot it is given ($m)"

  ${function:Get-SebPointCatalogue} = { param($Connection, $Root, $HostName, $InstanceLabel, $Database, $Established, $AllowUnencrypted, $ExcludedCount) return @() }
  ${function:Get-SebRestorePlan} = { param($Catalogue, $StopAt) return [pscustomobject]@{ Error = $null; Steps = $i1Steps } }
  $m = ''; try { Invoke-SebRestoreToPoint -Connection $null -Root $i1Elsewhere -HostName $env:COMPUTERNAME -InstanceLabel 'I' -Database 'APPDB' -RestoreAs 'Scratch' -StopAt (Get-Date) -DataDir $i1 -LogDir $i1 -WorkDir $i1 } catch { $m = $_.Exception.Message }
  Assert ($m -like '*moved or substituted*') "point-in-time restore verifies against the database that was asked for ($m)"

  ${function:Resolve-SebRestoreTestPlan} = { param($Catalogue, $Excluded) return [pscustomobject]@{ Error = $null; Steps = $i1Steps; RecoveredTo = (Get-Date) } }
  ${function:Invoke-SebSqlTable} = { param($Connection, $Sql) return @() }
  ${function:Invoke-SebSqlNonQuery} = { param($Connection, $Sql) }
  $i1Cfg = [pscustomobject]@{ StagingPath = (Join-Path $i1 'stage'); SharePath = $i1Elsewhere; InstanceName = 'I'; SqlServiceAccount = ''; EncryptBackups = $true }
  $rt = Invoke-SebRestoreTest -Connection $null -Config $i1Cfg -Database 'APPDB'
  Assert ($rt.Result -eq 'failed' -and $rt.Message -like '*moved or substituted*') "the restore test verifies against the database under test ($($rt.Result): $($rt.Message))"

  # The -FetchOffsite layout, given as a relative -SharePath: a backup that is where it belongs passes.
  $i1Good = Join-Path $i1Dir 'APPDB_20261029-130000.bak.enc'
  $goodLine = Get-SebEncContextLine @{ Host = (Get-SebSafeName $env:COMPUTERNAME); Instance = 'I'; Db = 'APPDB'; PlainName = 'APPDB_20261029-130000.bak'; SidecarHash = '-' }
  Protect-SebFile -Source $i1Plain -Destination $i1Good -Key $i1Key -Context ([Text.Encoding]::UTF8.GetBytes($goodLine))
  Push-Location -LiteralPath $i1
  try {
    $m = Get-I1Refusal ".\$leafDir" $i1Good
    Assert ($m -eq 'ADMITTED') "a re-rooted copy restores through a relative -SharePath ($m)"
  }
  finally { Pop-Location }
  Unprotect-SebFile -Source $i1Good -Destination (Join-Path $i1 'good.out') -Keyring $i1Ring -Expected $i1Slot
  Assert (Test-Path -LiteralPath (Join-Path $i1 'good.out')) 'and through an explicit slot'
}
finally {
  ${function:Read-SebKeyring} = $i1Keyring
  ${function:Get-SebPointCatalogue} = $i1Cat
  ${function:Get-SebRestorePlan} = $i1Plan
  ${function:Resolve-SebRestoreTestPlan} = $i1TestPlan
  ${function:Invoke-SebSqlTable} = $i1Table
  ${function:Invoke-SebSqlNonQuery} = $i1Non
  Remove-Item -LiteralPath $i1 -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- I3: a rebuilt server that imported its key refuses plaintext until encryption is explicitly off ----
# -ImportEncryptionKey writes ActiveKeyId and no EncryptBackups. "Never set" is not "switched off".
$i3 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-i3-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $i3 -Force)
$i3Saved = $script:SebConfigDir
try {
  $script:SebConfigDir = $i3
  Assert (Test-SebRefuseUnencrypted ([pscustomobject]@{ ActiveKeyId = 'k1' })) 'a key and no EncryptBackups setting at all: the gate is ON'
  Assert (-not (Test-SebRefuseUnencrypted ([pscustomobject]@{ ActiveKeyId = 'k1'; EncryptBackups = $false }))) 'explicitly off with a key: the gate is OFF'
  Assert (-not (Test-SebRefuseUnencrypted ([pscustomobject]@{ ActiveKeyId = '' }))) 'no key and no setting: the gate is OFF'

  $i3Base = @{ DataSource = 'fake-inst'; SharePath = 'C:\fake\share'; ActiveKeyId = 'abcd0000abcd0000' }
  $i3Off = $i3Base.Clone(); $i3Off['EncryptBackups'] = $false
  $i3Never = @{ DataSource = 'fake-inst'; SharePath = 'C:\fake\share' }
  # unelevated: public.json is all there is
  ($i3Base | ConvertTo-Json) | Set-Content -LiteralPath (Get-SebPublicPath) -Encoding ASCII
  Assert (Test-SebRefuseUnencrypted (Read-SebRestoreContext)) 'unelevated, after a key import: public.json keeps "never set", and the gate is ON'
  ($i3Off | ConvertTo-Json) | Set-Content -LiteralPath (Get-SebPublicPath) -Encoding ASCII
  Assert (-not (Test-SebRefuseUnencrypted (Read-SebRestoreContext))) 'unelevated, explicitly off: the gate is OFF'
  ($i3Never | ConvertTo-Json) | Set-Content -LiteralPath (Get-SebPublicPath) -Encoding ASCII
  Assert (-not (Test-SebRefuseUnencrypted (Read-SebRestoreContext))) 'unelevated, never encrypted: the gate is OFF'
  # elevated: config.json
  ($i3Base | ConvertTo-Json) | Set-Content -LiteralPath (Get-SebConfigPath) -Encoding ASCII
  $i3Ctx = Read-SebRestoreContext
  Assert (Test-SebRefuseUnencrypted $i3Ctx) 'elevated, after a key import: the gate is ON'
  $i3Bak = Join-Path $i3 'planted.bak'; Set-Content -LiteralPath $i3Bak -Value 'x'
  $m = ''; try { [void](Get-SebRestoreSource -Connection $null -File $i3Bak -Established (Test-SebRefuseUnencrypted $i3Ctx)) } catch { $m = $_.Exception.Message }
  Assert ($m -like '*is not encrypted*') "and a planted plaintext backup is refused ($m)"
  ($i3Off | ConvertTo-Json) | Set-Content -LiteralPath (Get-SebConfigPath) -Encoding ASCII
  Assert (-not (Test-SebRefuseUnencrypted (Read-SebRestoreContext))) 'elevated, explicitly off: the gate is OFF'

  # Nothing on the way from a key import to public.json may invent EncryptBackups = false.
  $i3Imported = [pscustomobject]@{ DataSource = 'fake-inst'; SharePath = 'C:\fake\share'; ActiveKeyId = 'abcd0000abcd0000' }
  Write-SebPublicSummary -Config $i3Imported -State (Read-SebState)
  $i3Pub = Get-Content -LiteralPath (Get-SebPublicPath) -Raw | ConvertFrom-Json
  Assert (-not $i3Pub.PSObject.Properties['EncryptBackups'] -and $i3Pub.ActiveKeyId -eq 'abcd0000abcd0000') 'the public summary leaves an unset EncryptBackups unset'
  $i3Merged = Merge-SebPreservedConfig -New ([pscustomobject]@{ SharePath = '\\new'; CreatedUtc = 'now' }) -Previous $i3Imported
  Assert (-not $i3Merged.PSObject.Properties['EncryptBackups']) 'and so does a -Setup reconfigure'
}
finally { $script:SebConfigDir = $i3Saved; Remove-Item -LiteralPath $i3 -Recurse -Force -ErrorAction SilentlyContinue }

# ---- P1: a name outside the server's code page must survive the trip into T-SQL ----
# Without N'' the text is converted to the instance code page, the name matches no row, and Full mode took
# no log backups for that database while reporting success.
$p1Name = 'db_' + [char]0x00DC + 'n' + [char]0x00EF + '_' + [char]0x65E5 + [char]0x672C   # no single code page holds all of these
Assert ((Get-SebSqlLiteral $p1Name) -ceq ("N'" + $p1Name + "'")) 'a SQL literal is a Unicode (N) literal'
Assert ((Get-SebSqlLiteral "o'brien") -ceq "N'o''brien'") 'and still escapes quotes'
Assert ((Get-SebRecoveryModelSql -Database $p1Name).Contains("name = N'" + $p1Name + "'")) 'the recovery-model query asks for the Unicode name'

# ---- M1: the context is compared by code point, not by the culture's idea of equal ----
# -ine treats sharp-s as ss and ignores a soft hyphen, so two different databases could pass for each other.
$m1Sharp = 'Stra' + [char]0x00DF + 'e'
$m1Soft = 'pay' + [char]0x00AD + 'roll'
function Get-M1Refusal([string]$CtxDb, [string]$SlotDb, [string]$CtxName = 'x.bak', [string]$File = 'C:\none\x.bak.enc') {
  $bytes = [Text.Encoding]::UTF8.GetBytes((Get-SebEncContextLine @{ Host = 'H'; Instance = 'I'; Db = $CtxDb; PlainName = $CtxName; SidecarHash = '-' }))
  try { Assert-SebEncContext -Source $File -ContextBytes $bytes -Expected @{ Host = 'H'; Instance = 'I'; Db = $SlotDb } } catch { return [string]$_.Exception.Message }
  return 'ADMITTED'
}
Assert ((Get-M1Refusal 'Strasse' $m1Sharp) -like '*moved or substituted*') 'sharp-s and ss are different databases'
Assert ((Get-M1Refusal 'payroll' $m1Soft) -like '*moved or substituted*') 'a soft hyphen makes a different database'
Assert ((Get-M1Refusal 'APPDB' 'appdb') -eq 'ADMITTED') 'case still does not matter'
Assert ((Get-M1Refusal 'd' 'd' 'Strasse.bak' ('C:\none\' + $m1Sharp + '.bak.enc')) -like '*renamed*') 'the file name is compared the same way'
Assert ((Get-M1Refusal 'd' 'd' 'X.BAK') -eq 'ADMITTED') 'and is still case-insensitive'

# ---- M2: a safe name is what Windows actually stores, and two databases do not share it -----------------
$m2 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-m2-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $m2 -Force)
try {
  function Get-M2Suffix([string]$Name) { return '-' + (Get-SebSha256Hex ([System.Text.Encoding]::UTF8.GetBytes($Name))).Substring(0, 8) }
  # Names that already reached the share keep the folder they have: no history moves.
  $nbsp = 'x' + [char]0x00A0
  foreach ($case in @(@('sales', 'sales'), @('sales.', 'sales'), @('sales ', 'sales'), @('sales. ', 'sales'), @(' sales', 'sales'), @('c...', 'c'), @('keep.me here', 'keep.me here'), @(($nbsp + '.'), $nbsp), @('. .', '_'), @('..', '_'), @('   ', '_'))) {
    $safe = Get-SebSafeName $case[0]
    Assert ($safe -ceq $case[1]) "safe name of '$($case[0])' stays '$($case[1])' (got '$safe')"
  }
  # Names that never reached it (they came out ending in a space or a control character) get their own folder.
  $never = @(@('sales .', 'sales'), @('sales . .', 'sales'), @('a. .', 'a'), @('b . . ', 'b'), @(('t' + [char]9 + '.'), 't'))
  foreach ($case in $never) {
    $safe = Get-SebSafeName $case[0]
    Assert ($safe -ceq ($case[1] + (Get-M2Suffix $case[0]))) "safe name of '$($case[0])' is '$($case[1])' plus a hash of the real name (got '$safe')"
    Assert ((Get-SebSafeName $safe) -ceq $safe) "  and is stable ('$safe')"
  }
  Assert ((Get-SebSafeName 'sales .') -cne (Get-SebSafeName 'sales . .')) 'two such names differ from each other too'
  # The real symptom, and the collision: each database's folder and file, under the names the pass builds.
  $m2Stamp = Get-Date
  $m2Paths = @{}
  foreach ($db in @('sales', 'sales .')) {
    $dir = Get-SebBackupPath -Root $m2 -HostName 'H' -InstanceLabel 'I' -Database $db -Kind 'hourly'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    $m2Paths[$db] = Join-Path $dir (Get-SebFileName -Database $db -Stamp $m2Stamp -Extension 'bak')
    Set-Content -LiteralPath $m2Paths[$db] -Value $db
  }
  $onDisk = @(Get-ChildItem -LiteralPath (Join-Path $m2 'H\I') -Directory | ForEach-Object { $_.Name })
  Assert ($onDisk.Count -eq 2 -and ($onDisk -ccontains 'sales') -and ($onDisk -ccontains (Get-SebSafeName 'sales .'))) "'sales .' and 'sales' get separate folders, named exactly ($($onDisk -join ', '))"
  Assert ((Split-Path -Leaf $m2Paths['sales']) -cne (Split-Path -Leaf $m2Paths['sales .'])) 'and separate file names'
  Assert ((Get-Content -LiteralPath $m2Paths['sales']) -eq 'sales') 'so neither overwrites the other'
  Assert ((Resolve-SebExpectedFromPath -Path $m2Paths['sales .'] -SharePath $m2).Db -ceq (Get-SebSafeName 'sales .')) 'and a file resolves to the slot the context is bound to'
}
finally { Remove-Item -LiteralPath $m2 -Recurse -Force -ErrorAction SilentlyContinue }

# ---- M3: one junk file on the share must not abort a disaster-recovery key import ---------------
# Drives the real -ImportEncryptionKey handler in a child process, from a copy of the engine whose only
# changes are the two things an unelevated suite cannot do (elevation check, SYSTEM-only ACL).
$m3 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-m3-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $m3 -Force)
$m3Saved = $script:SebConfigDir
try {
  $m3Stubs = "function Assert-SebElevated { param(`$Mode) }`r`nfunction Set-SebSecretAcl { param(`$Path) }`r`n`$script:SebEventSource = 'seb-suite-no-source'`r`n"
  $m3Marker = 'if ($DotSourceOnly) { return }'
  $m3Text = [System.IO.File]::ReadAllText($script)
  Assert ($m3Text.Contains($m3Marker)) 'the engine copy has its injection point'
  $m3Engine = Join-Path $m3 'engine.ps1'
  [System.IO.File]::WriteAllText($m3Engine, $m3Text.Replace($m3Marker, $m3Stubs + $m3Marker), [System.Text.Encoding]::ASCII)

  $m3Cfg = Join-Path $m3 'cfg'; [void](New-Item -ItemType Directory -Path $m3Cfg)
  $m3Share = Join-Path $m3 'share'
  $m3Escrows = Join-Path (Join-Path $m3Share (Get-SebSafeName $env:COMPUTERNAME)) 'I'
  [void](New-Item -ItemType Directory -Path $m3Escrows -Force)
  @{ SharePath = $m3Share; InstanceName = 'I' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $m3Cfg 'config.json') -Encoding ASCII
  $m3Pass = 'a long enough passphrase'
  $m3Ids = @()
  foreach ($created in @('2026-01-01T00:00:00.0000000Z', '2026-02-01T00:00:00.0000000Z')) {
    $dek = New-SebRandomBytes 32
    $esc = New-SebEscrow -DataKey $dek -Passphrase $m3Pass -RecoveryKey (New-SebRandomBytes 32) -Iterations 2000 -InstanceLabel 'I'
    $esc.CreatedUtc = $created
    $m3Ids += [string]$esc.KeyId
    $esc | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $m3Escrows (Get-SebEscrowName $esc.KeyId)) -Encoding ASCII
  }
  Set-Content -LiteralPath (Join-Path $m3Escrows 'encryption-key-0000000000000000.json') -Value 'garbage{' -Encoding ASCII
  Add-Type -AssemblyName System.Security
  $m3Secrets = Join-Path $m3 'secrets.bin'
  [System.IO.File]::WriteAllText($m3Secrets, [Convert]::ToBase64String([System.Security.Cryptography.ProtectedData]::Protect([System.Text.Encoding]::UTF8.GetBytes((@{ Passphrase = $m3Pass } | ConvertTo-Json -Compress)), $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)))
  $m3Out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $m3Engine -ConfigDir $m3Cfg -ImportEncryptionKey -EncryptionSecretsFile $m3Secrets 2>&1 | Out-String)
  $m3Json = @($m3Out -split "`r?`n" | Where-Object { $_.StartsWith('{') }) | Select-Object -Last 1
  Assert ($null -ne $m3Json) "the import finishes despite a junk escrow file ($($m3Out.Trim()))"
  $m3Result = $m3Json | ConvertFrom-Json
  Assert (@($m3Result.Imported).Count -eq 2) 'both good keys are imported'
  Assert ((@($m3Result.NotImported) -join ';') -like '*encryption-key-0000000000000000.json*') 'and the junk file is named as not imported'
  $script:SebConfigDir = $m3Cfg
  $m3After = Read-SebConfig
  Assert ($m3After.ActiveKeyId -eq $m3Ids[1]) 'the newest imported key becomes the active one'
  Assert (-not $m3After.PSObject.Properties['EncryptBackups']) 'and EncryptBackups is left unset, so plaintext stays refused'
}
finally { $script:SebConfigDir = $m3Saved; Remove-Item -LiteralPath $m3 -Recurse -Force -ErrorAction SilentlyContinue }

# ---- M4: two restore tests at once must not collide on the scratch database and folder -----------
$m4 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-m4-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $m4 -Force)
$m4Table = ${function:Invoke-SebSqlTable}; $m4Non = ${function:Invoke-SebSqlNonQuery}; $m4Cat = ${function:Get-SebPointCatalogue}
$m4Saved = $script:SebConfigDir
$m4Runspace = [runspacefactory]::CreateRunspace(); $m4Runspace.ThreadOptions = 'ReuseThread'; $m4Runspace.Open()
function Invoke-M4Holder([string]$Code) { $p = [powershell]::Create(); $p.Runspace = $m4Runspace; try { return $p.AddScript($Code).Invoke() } finally { $p.Dispose() } }
try {
  $script:SebConfigDir = $m4
  $script:m4Sql = 0
  ${function:Invoke-SebSqlTable} = { param($Connection, $Sql) $script:m4Sql++; return @() }
  ${function:Invoke-SebSqlNonQuery} = { param($Connection, $Sql) $script:m4Sql++ }
  ${function:Get-SebPointCatalogue} = { param($Connection, $Root, $HostName, $InstanceLabel, $Database, $Established, $AllowUnencrypted, $ExcludedCount) return @() }
  $m4Cfg = [pscustomobject]@{ StagingPath = (Join-Path $m4 'stage'); SharePath = $m4; InstanceName = 'I'; SqlServiceAccount = '' }
  $m4Work = Join-Path $m4 'stage\restore-test'; [void](New-Item -ItemType Directory -Path $m4Work -Force)
  Set-Content -LiteralPath (Join-Path $m4Work 'in-use.mdf') -Value 'x'

  Assert ([bool](Invoke-M4Holder '$script:m = New-Object System.Threading.Mutex($false, "Global\SqlExpressBackup-RestoreTest"); $script:m.WaitOne(0)')[0]) 'another run holds the restore-test lock'
  $r = Invoke-SebRestoreTest -Connection $null -Config $m4Cfg -Database 'APPDB' -LockWaitSeconds 0
  Assert ($r.Result -eq 'busy') "a second run stands down ($($r.Result): $($r.Message))"
  Assert (Select-String -Path (Join-Path $m4 'logs\backup-*.log') -Pattern '\[WARN\] restore test of APPDB: another restore test is already running' -Quiet) 'and says so with a WARN in the log'
  Assert ($script:m4Sql -eq 0 -and (Test-Path -LiteralPath (Join-Path $m4Work 'in-use.mdf'))) 'without touching the running test''s database or files'
  Save-SebRestoreTestResult -Config $m4Cfg -Result $r
  Assert (-not (Test-Path -LiteralPath (Get-SebStatePath))) 'and records nothing, so no alert is raised or cleared'
  Assert (@(Get-SebRestoreTestConditions -Result $r).Count -eq 0) 'a stood-down run is not a condition'
  Invoke-M4Holder '$script:m.ReleaseMutex(); $script:m.Dispose()' | Out-Null

  $r = Invoke-SebRestoreTest -Connection $null -Config $m4Cfg -Database 'APPDB' -LockWaitSeconds 0
  Assert ($r.Result -eq 'failed' -and $script:m4Sql -gt 0) "once it is free the test runs ($($r.Result))"
  Assert ([bool](Invoke-M4Holder '$n = New-Object System.Threading.Mutex($false, "Global\SqlExpressBackup-RestoreTest"); $got = $n.WaitOne(0); if ($got) { $n.ReleaseMutex() }; $n.Dispose(); $got')[0]) 'and releases the lock afterwards'

  # The scheduled test runs as SYSTEM: a lock this account may not open is a lock somebody holds.
  $m4Sec = New-Object System.Security.AccessControl.MutexSecurity
  $m4Sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')), 'FullControl', 'Allow')))
  $m4New = $false
  $m4Foreign = New-Object System.Threading.Mutex($false, 'Global\SqlExpressBackup-RestoreTest', [ref]$m4New, $m4Sec)
  try {
    $r = Invoke-SebRestoreTest -Connection $null -Config $m4Cfg -Database 'APPDB' -LockWaitSeconds 0
    Assert ($r.Result -eq 'busy') "another account's lock is not side-stepped through a session-local one ($($r.Result))"
  }
  finally { $m4Foreign.Dispose() }
}
finally {
  $m4Runspace.Dispose()
  $script:SebConfigDir = $m4Saved
  ${function:Invoke-SebSqlTable} = $m4Table; ${function:Invoke-SebSqlNonQuery} = $m4Non; ${function:Get-SebPointCatalogue} = $m4Cat
  Remove-Item -LiteralPath $m4 -Recurse -Force -ErrorAction SilentlyContinue
}

# ---- import before setup: the key a rebuilt server imported is still its key after -Setup ------------
# The real -ImportEncryptionKey and -Setup handlers in child processes, from a copy of the engine whose only
# changes are what a unit suite cannot do: elevation, SYSTEM-only ACLs, and a SQL instance with its service.
$f2 = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-f2-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $f2 -Force)
$f2Saved = $script:SebConfigDir
try {
  $f2Stubs = @'
function Assert-SebElevated { param($Mode) }
function Set-SebSecretAcl { param($Path) }
function Protect-SebConfigDir { param($Path) }
function Get-SebInstanceList { return @([pscustomobject]@{ DataSource = 'fake\I'; InstanceName = 'I'; Edition = 'Express'; Version = '16'; ServiceStatus = 'Running'; ServiceName = 'fake' }) }
function Get-SebServiceAccount { param($ServiceName) return '' }
function Get-SebAclIdentity { param($Account) return '' }
function New-SebSqlConnection { param($DataSource, [switch]$WindowsAuth, $User, $Password) return (New-Object psobject | Add-Member -MemberType ScriptMethod -Name Dispose -Value { } -PassThru) }
function Invoke-SebSqlTable { param($Connection, $Sql) return @([pscustomobject]@{ v = 'fake server' }) }
function Test-SebScheduledIdentity { param($Connection) return [pscustomobject]@{ Ok = $true; Reason = 'stub' } }
function Test-SebStagingWritable { param($Connection, $Staging, $SqlAccount) }
function Test-SebShareWritableAsSystem { param($Share) return [pscustomobject]@{ Ok = $true; Inconclusive = $false; Detail = '' } }
$script:SebEventSource = 'seb-suite-no-source'

'@
  $f2Marker = 'if ($DotSourceOnly) { return }'
  $f2Engine = Join-Path $f2 'engine.ps1'
  [System.IO.File]::WriteAllText($f2Engine, [System.IO.File]::ReadAllText($script).Replace($f2Marker, $f2Stubs + "`r`n" + $f2Marker), [System.Text.Encoding]::ASCII)
  $f2Share = Join-Path $f2 'share'; [void](New-Item -ItemType Directory -Path $f2Share)

  Add-Type -AssemblyName System.Security
  $f2Pass = 'a long enough passphrase'
  function New-F2Escrow([string]$Created) {
    $esc = New-SebEscrow -DataKey (New-SebRandomBytes 32) -Passphrase $f2Pass -RecoveryKey (New-SebRandomBytes 32) -Iterations 2000 -InstanceLabel 'I'
    $esc.CreatedUtc = $Created
    $path = Join-Path $f2 (Get-SebEscrowName $esc.KeyId)
    $esc | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding ASCII
    return [pscustomobject]@{ Id = [string]$esc.KeyId; Path = $path }
  }
  function Invoke-F2([string]$Cfg, [string[]]$Arguments) { return (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $f2Engine -ConfigDir $Cfg @Arguments 2>&1 | Out-String) }
  function Import-F2([string]$Cfg, [string]$EscrowPath) {
    $secrets = Join-Path $f2 ('s-' + [Guid]::NewGuid().ToString('N') + '.bin')
    [System.IO.File]::WriteAllText($secrets, [Convert]::ToBase64String([System.Security.Cryptography.ProtectedData]::Protect([System.Text.Encoding]::UTF8.GetBytes((@{ Passphrase = $f2Pass } | ConvertTo-Json -Compress)), $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)))
    return (Invoke-F2 $Cfg @('-ImportEncryptionKey', '-EncryptionKeyFile', $EscrowPath, '-EncryptionSecretsFile', $secrets))
  }
  function Setup-F2([string]$Cfg) { return (Invoke-F2 $Cfg @('-Setup', '-Instance', 'I', '-SharePath', $f2Share, '-StagingPath', (Join-Path $f2 'staging'), '-UseWindowsAuth')) }
  function Read-F2([string]$Cfg, [string]$Name) { return (Get-Content -LiteralPath (Join-Path $Cfg $Name) -Raw | ConvertFrom-Json) }

  $newer = New-F2Escrow '2026-02-01T00:00:00.0000000Z'
  $older = New-F2Escrow '2026-01-01T00:00:00.0000000Z'
  $f2Cfg = Join-Path $f2 'cfg'   # does not exist yet: a rebuilt server, key first
  # A key alone turns the plaintext refusal on: the import and -Setup must say so, and say how to undo it.
  function Test-F2Warned([string]$Output) {
    $flat = $Output -replace '\s+', ' '
    return ($flat -like '*`[WARN`]*not encrypted*' -and $flat -like '*-Reschedule -EncryptBackups Off*' -and $flat -like '*-Reschedule -EncryptBackups On*')
  }
  foreach ($e in @($newer, $older)) { $o = Import-F2 $f2Cfg $e.Path; Assert ($o -like '*"Ok":true*') "a key imports before -Setup ($($o.Trim()))" }
  Assert (Test-F2Warned $o) "an import with no config yet warns what the key will do ($($o.Trim()))"
  Assert (Test-Path -LiteralPath (Join-Path $f2Cfg (Get-SebEscrowName $newer.Id))) 'and its escrow is kept locally'
  $o = Setup-F2 $f2Cfg
  Assert ($o -like '*Setup complete*') "setup runs ($($o.Trim()))"
  Assert (Test-F2Warned $o) "and so does the -Setup that adopts the key ($($o.Trim()))"
  $c = Read-F2 $f2Cfg 'config.json'
  Assert ($c.ActiveKeyId -eq $newer.Id) "setup adopts the newest imported key (got '$($c.ActiveKeyId)')"
  Assert (-not $c.PSObject.Properties['EncryptBackups']) 'and leaves EncryptBackups unset'
  $p = Read-F2 $f2Cfg 'public.json'
  Assert ($p.ActiveKeyId -eq $newer.Id -and -not $p.PSObject.Properties['EncryptBackups']) 'public.json says the same'
  $script:SebConfigDir = $f2Cfg
  Assert (Test-SebRefuseUnencrypted (Read-SebRestoreContext)) 'so plaintext is refused'

  # never encrypted: nothing changes
  $f2Plain = Join-Path $f2 'cfg-plain'
  $o = Setup-F2 $f2Plain
  Assert ($o -like '*Setup complete*' -and -not (Read-F2 $f2Plain 'config.json').PSObject.Properties['ActiveKeyId'] -and -not (Read-F2 $f2Plain 'public.json').PSObject.Properties['ActiveKeyId']) "a never-encrypted server gets no key id ($($o.Trim()))"

  Assert (-not (Test-F2Warned $o)) 'and no warning'

  # a server that backs up in plaintext imports a key: the gate comes on, and it is told
  $o = Import-F2 $f2Plain $older.Path
  Assert (Test-F2Warned $o) "importing on a plaintext server warns that its own backups are now refused ($($o.Trim()))"
  $o = Import-F2 $f2Plain $older.Path
  Assert (Test-F2Warned $o) 'and again while the gate stays on only because of the key'
  foreach ($setting in @($true, $false)) {
    $j = Read-F2 $f2Plain 'config.json'
    Add-Member -InputObject $j -NotePropertyName EncryptBackups -NotePropertyValue $setting -Force
    $j | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $f2Plain 'config.json') -Encoding ASCII
    $o = Import-F2 $f2Plain $older.Path
    Assert ($o -like '*"Ok":true*' -and -not (Test-F2Warned $o)) "with EncryptBackups $setting there is nothing to warn about"
  }
  Remove-Item -LiteralPath $f2Plain -Recurse -Force
  [void](Setup-F2 $f2Plain)

  # an escrow file that was never imported (its key is not in the keyring) is not a key this server holds
  Copy-Item -LiteralPath (New-F2Escrow '2026-03-01T00:00:00.0000000Z').Path -Destination $f2Plain
  [void](Setup-F2 $f2Plain)
  Assert (-not (Read-F2 $f2Plain 'config.json').PSObject.Properties['ActiveKeyId']) 'a stray escrow file is not adopted'

  # a config that already names a key keeps it
  $third = New-F2Escrow '2026-04-01T00:00:00.0000000Z'
  [void](Import-F2 $f2Cfg $third.Path)
  [void](Setup-F2 $f2Cfg)
  Assert ((Read-F2 $f2Cfg 'config.json').ActiveKeyId -eq $newer.Id) 'a reconfigure does not switch the active key'
}
finally { $script:SebConfigDir = $f2Saved; Remove-Item -LiteralPath $f2 -Recurse -Force -ErrorAction SilentlyContinue }

# ---- the shared lock must work under PowerShell 7 too --------------------------------------------
# .NET Core has no Mutex constructor that takes a MutexSecurity, so under pwsh every -TestRestore reported
# "already running". Each shell present takes the lock in a child process.
$sh = Join-Path ([System.IO.Path]::GetTempPath()) ('seb-sh-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $sh -Force)
try {
  $shProbe = Join-Path $sh 'probe.ps1'
  Set-Content -LiteralPath $shProbe -Encoding ASCII -Value @(
    'param([string]$Name)',
    '$ErrorActionPreference = ''Stop''',
    ". `"$script`" -DotSourceOnly -ConfigDir `"$sh\cfg`"",
    '$m = Get-SebMutex -Name $Name -Shared -WaitSeconds 0',
    'if ($null -eq $m) { Write-Output ''got=False''; return }',
    'if ($PSVersionTable.PSEdition -eq ''Core'') { $acl = [System.Threading.ThreadingAclExtensions]::GetAccessControl($m) } else { $acl = $m.GetAccessControl() }',
    '$sids = @($acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value })',
    'Write-Output (''got=True sids='' + ($sids -join '',''))',
    '$m.ReleaseMutex(); $m.Dispose()')
  $shells = @('powershell.exe')
  if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { $shells += 'pwsh.exe' }
  else { Write-Host '  NOTE: pwsh is not installed - the lock was not tested under PowerShell 7' }
  foreach ($shell in $shells) {
    $name = 'SqlExpressBackup-suite-' + [Guid]::NewGuid().ToString('N')
    $o = (& $shell -NoProfile -ExecutionPolicy Bypass -File $shProbe -Name $name | Out-String).Trim()
    Assert ($o -like 'got=True*' -and $o -like '*S-1-5-18*' -and $o -like '*S-1-5-32-544*') "$shell takes a free shared lock, open to SYSTEM and Administrators ($o)"
    $new = $false
    $held = New-Object System.Threading.Mutex($true, ('Global\' + $name), [ref]$new)
    try {
      $o = (& $shell -NoProfile -ExecutionPolicy Bypass -File $shProbe -Name $name | Out-String).Trim()
      Assert ($o -eq 'got=False') "$shell sees a held lock as held ($o)"
    }
    finally { $held.ReleaseMutex(); $held.Dispose() }
    $sec = New-Object System.Security.AccessControl.MutexSecurity
    $sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')), 'FullControl', 'Allow')))
    $foreign = New-Object System.Threading.Mutex($false, ('Global\' + $name), [ref]$new, $sec)
    try {
      $o = (& $shell -NoProfile -ExecutionPolicy Bypass -File $shProbe -Name $name | Out-String).Trim()
      Assert ($o -eq 'got=False') "$shell treats a lock it may not open as held ($o)"
    }
    finally { $foreign.Dispose() }
  }
}
finally { Remove-Item -LiteralPath $sh -Recurse -Force -ErrorAction SilentlyContinue }

# ---- after everything: a real log line still lands in the suite's folder, not the install's --------
# A marker unique to this run, so lines another process writes to the real log cannot confuse it.
$sentinel = 'seb-suite-sentinel-' + [Guid]::NewGuid().ToString('N')
Write-SebLog $sentinel
$sentinelName = 'backup-{0}.log' -f (Get-Date -Format 'yyyyMM')
Assert (Select-String -LiteralPath (Join-Path $suiteConfigDir (Join-Path 'logs' $sentinelName)) -SimpleMatch $sentinel -Quiet) 'the suite log received the line'
$realLog = Join-Path $env:ProgramData (Join-Path 'SqlExpressBackup\logs' $sentinelName)
Assert (-not (Test-Path -LiteralPath $realLog) -or -not (Select-String -LiteralPath $realLog -SimpleMatch $sentinel -Quiet)) 'and the installed log did not'
Remove-Item -LiteralPath $suiteConfigDir -Recurse -Force -ErrorAction SilentlyContinue
Write-Host 'ALL PASS'
