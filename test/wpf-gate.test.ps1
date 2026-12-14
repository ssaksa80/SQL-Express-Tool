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

# The gate is driven from public.json text, through the real parser: absent and false must stay distinct.
$engineType = @($asm.GetTypes() | Where-Object { $_.Name -eq 'Engine' })[0]
$parse = $engineType.GetMethod('ParseStatus', $all)
Assert ($null -ne $parse -and $parse.IsStatic) 'Engine has the testable status parser'
function Invoke-Gate([string]$Json) {
  $s = $parse.Invoke($null, [object[]]@($Json))
  return [bool]$gate.Invoke($null, [object[]]@($s))
}
Assert (Invoke-Gate '{"EncryptBackups":true,"ActiveKeyId":"abcd0000abcd0000"}') 'encryption on: an unencrypted source prompts'
Assert (Invoke-Gate '{"EncryptBackups":true}') 'encryption on before any key: prompts'
Assert (-not (Invoke-Gate '{"EncryptBackups":false,"ActiveKeyId":"abcd0000abcd0000"}')) 'turned off with the key kept: no prompt, as the engine refuses nothing'
Assert (Invoke-Gate '{"ActiveKeyId":"abcd0000abcd0000"}') 'a key imported and encryption never set: prompts, as the engine refuses'
Assert (-not (Invoke-Gate '{"SharePath":"x"}')) 'never encrypted: no prompt'
Assert (-not (Invoke-Gate 'not json')) 'an unreadable summary: no prompt (the engine still refuses on its own)'
Write-Host 'ALL PASS'
