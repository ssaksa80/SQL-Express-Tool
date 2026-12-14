# Run: powershell -NoProfile -ExecutionPolicy Bypass -File "test\wpf-gate.test.ps1"
#
# Builds the WPF shell and calls its real code: the "Restore anyway?" prompt for an
# unencrypted source must follow the same gate as the engine (encryption currently ON),
# not "a key was ever made".
$ErrorActionPreference = 'Stop'
function Assert($cond, $msg) { if (-not $cond) { throw "FAIL: $msg" } else { Write-Host "  PASS $msg" } }

$root = Split-Path -Parent $PSScriptRoot
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'build-wpf.ps1') | Out-Null
Assert ($LASTEXITCODE -eq 0) 'the WPF shell builds'

# Loaded from bytes so the built exe is not locked afterwards.
$asm = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $root 'dist\SqlExpressBackup.exe')))
$status = @($asm.GetTypes() | Where-Object { $_.Name -eq 'BackupStatus' })[0]
$window = @($asm.GetTypes() | Where-Object { $_.Name -eq 'RestoreWindow' })[0]
$all = [Reflection.BindingFlags]'Public,NonPublic,Static,Instance'
$gate = $window.GetMethod('RefusesUnencrypted', $all)
Assert ($null -ne $gate -and $gate.IsStatic) 'RestoreWindow has the testable gate'

function Invoke-Gate([bool]$Encrypt, [string]$KeyId) {
  $s = [Activator]::CreateInstance($status, $true)
  $status.GetField('EncryptBackups', $all).SetValue($s, $Encrypt)
  $status.GetField('ActiveKeyId', $all).SetValue($s, $KeyId)
  return [bool]$gate.Invoke($null, [object[]]@($s))
}
Assert (Invoke-Gate $true 'abcd0000abcd0000') 'encryption on: an unencrypted source prompts'
Assert (-not (Invoke-Gate $false 'abcd0000abcd0000')) 'turned off with the key kept: no prompt, as the engine refuses nothing'
Assert (-not (Invoke-Gate $false '')) 'never encrypted: no prompt'
Write-Host 'ALL PASS'
