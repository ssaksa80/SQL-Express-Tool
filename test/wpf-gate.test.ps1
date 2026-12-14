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
# ---- reading is not restoring: list, inspect and verify admit a plain set; only the confirmed restore does --
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('seb-wpfgate-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tmp)
try {
  # A stand-in engine that records what it was asked for, run by the shell's own Engine.Run.
  $stub = Join-Path $tmp 'stub.ps1'
  Set-Content -LiteralPath $stub -Encoding ASCII -Value @(
    'Add-Content -LiteralPath (Join-Path $PSScriptRoot ''args.txt'') -Value ($args -join '' '')',
    'Write-Output ''{"Ok":true,"Readable":true,"Sets":[{"Database":"d","Kind":"hourly","Path":"C:\\x\\a.bak","Bytes":1,"TakenUtc":"2026-01-01T00:00:00Z"}]}''')
  $engineType.GetMethod('UseEngine', $all).Invoke($null, [object[]]@($stub.PSObject.BaseObject))
  function Get-Asked([string]$Method, [object[]]$Parameters) {
    $argsFile = Join-Path $tmp 'args.txt'
    Remove-Item -LiteralPath $argsFile -ErrorAction SilentlyContinue
    $m = @($engineType.GetMethods($all) | Where-Object { $_.Name -eq $Method -and $_.GetParameters().Count -eq $Parameters.Count })[0]
    if ($null -eq $m) { return "no Engine.$Method with $($Parameters.Count) parameter(s)" }
    [void]$m.Invoke($null, $Parameters)
    return [string](Get-Content -LiteralPath $argsFile -Raw)
  }
  $a = Get-Asked 'RestoreList' @($true)
  Assert ($a -like '*-RestoreList*-AllowUnencryptedSource*') "the restore window's list includes plain sets ($a)"
  $a = Get-Asked 'RestoreList' @()
  Assert ($a -like '*-RestoreList*' -and $a -notlike '*-AllowUnencryptedSource*') "the dashboards' list stays gated ($a)"
  $a = Get-Asked 'RestoreInspect' @('C:\x\a.bak')
  Assert ($a -like '*-RestoreInspect*-AllowUnencryptedSource*') "inspect may read a plain set ($a)"
  $a = Get-Asked 'RestoreVerify' @('C:\x\a.bak', '')
  Assert ($a -like '*-RestoreVerify*-AllowUnencryptedSource*') "verify may read a plain set ($a)"
  $a = Get-Asked 'RestoreToPoint' @('d', 'e', [datetime]'2026-01-01', $false, $null)
  Assert ($a -like '*-RestoreToPoint*' -and $a -notlike '*-AllowUnencryptedSource*') "point-in-time restore never admits plain sets ($a)"

  # The confirm dialog is the only way the flag reaches -RestoreRun.
  $gateArgs = $window.GetMethod('GateRestoreArgs', $all)
  Assert ($null -ne $gateArgs) 'RestoreWindow has the testable confirm gate'
  $on = $parse.Invoke($null, [object[]]@('{"EncryptBackups":true}'))
  $off = $parse.Invoke($null, [object[]]@('{"EncryptBackups":false}'))
  $script:asked = 0
  $yes = [Func[bool]] { $script:asked++; $true }
  $no = [Func[bool]] { $script:asked++; $false }
  Assert ($gateArgs.Invoke($null, [object[]]@('-RestoreRun', 'C:\x\a.bak', $on, $yes)) -ceq '-RestoreRun -AllowUnencryptedSource' -and $script:asked -eq 1) 'a plain source, confirmed: asked once, flag added'
  Assert ($null -eq $gateArgs.Invoke($null, [object[]]@('-RestoreRun', 'C:\x\a.bak', $on, $no))) 'declined: no restore at all'
  $script:asked = 0
  Assert ($gateArgs.Invoke($null, [object[]]@('-RestoreRun', 'C:\x\a.bak.enc', $on, $yes)) -ceq '-RestoreRun' -and $script:asked -eq 0) 'an encrypted source: no prompt, no flag'
  Assert ($gateArgs.Invoke($null, [object[]]@('-RestoreRun', 'C:\x\a.bak', $off, $yes)) -ceq '-RestoreRun' -and $script:asked -eq 0) 'gate off: no prompt, no flag'
  $src = [IO.File]::ReadAllText((Join-Path $root 'wpf\RestoreWindow.cs'))
  Assert (([regex]::Matches($src, '" -AllowUnencryptedSource"')).Count -eq 1) 'the window adds the flag in one place only'

  # Plain sets are marked as unverified, in the list and on the selected set.
  function Get-Texts($node) {
    if ($node -is [System.Windows.Controls.TextBlock]) { $node.Text }
    if ($node -is [System.Windows.DependencyObject]) { foreach ($c in [System.Windows.LogicalTreeHelper]::GetChildren($node)) { Get-Texts $c } }
  }
  $setType = @($asm.GetTypes() | Where-Object { $_.Name -eq 'RestoreSet' })[0]
  function New-Set([string]$Path) {
    $s = [Activator]::CreateInstance($setType, $true)
    foreach ($kv in @{ Database = 'd'; Kind = 'hourly'; Path = $Path; TakenUtc = '2026-01-01T00:00:00Z' }.GetEnumerator()) { $setType.GetField($kv.Key, $all).SetValue($s, $kv.Value) }
    return $s
  }
  @($asm.GetTypes() | Where-Object { $_.Name -eq 'Theme' })[0].GetMethod('Apply', $all).Invoke($null, $null)   # the shell's colours, as at startup
  function Get-Marks($Status, [string]$Path) {
    $w = [Activator]::CreateInstance($window, $true)
    [void]$window.GetMethod('BuildRoot', $all).Invoke($w, $null)
    $window.GetField('gateStatus', $all).SetValue($w, $Status)
    $set = New-Set $Path
    $list = [Activator]::CreateInstance([System.Collections.Generic.List``1].MakeGenericType($setType))
    [void]$list.Add($set)
    [void]$window.GetMethod('ApplySets', $all).Invoke($w, [object[]]@(, $list))
    $inList = @(Get-Texts $window.GetField('setList', $all).GetValue($w) | Where-Object { $_ -like '*unverified*' }).Count
    $window.GetField('current', $all).SetValue($w, $set)
    $info = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    $info['Database'] = 'd'; $info['Readable'] = $true
    [void]$window.GetMethod('ApplyInspect', $all).Invoke($w, [object[]]@($info.PSObject.BaseObject))
    $inDetail = @(Get-Texts $window.GetField('detail', $all).GetValue($w) | Where-Object { $_ -like '*cannot be verified*' }).Count
    return "$inList/$inDetail"
  }
  Assert ((Get-Marks $on 'C:\x\a.bak') -eq '1/1') 'a plain set is marked unverified in the list and on selection'
  Assert ((Get-Marks $on 'C:\x\a.bak.enc') -eq '0/0') 'an encrypted set is not'
  Assert ((Get-Marks $off 'C:\x\a.bak') -eq '0/0') 'and nothing is marked while the gate is off'
}
finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# ---- the encryption window: a gate that is on only because a key was imported can be turned off there ----
@($asm.GetTypes() | Where-Object { $_.Name -eq 'Theme' })[0].GetMethod('Apply', $all).Invoke($null, $null)
$enc = @($asm.GetTypes() | Where-Object { $_.Name -eq 'EncryptionWindow' })[0]
$byKey = $enc.GetMethod('RefusedByImportedKeyOnly', $all)
Assert ($null -ne $byKey -and $byKey.IsStatic) 'EncryptionWindow has the testable predicate'
function Test-ByKey([string]$Json) { return [bool]$byKey.Invoke($null, [object[]]@($parse.Invoke($null, [object[]]@($Json)))) }
Assert (Test-ByKey '{"ActiveKeyId":"abcd0000abcd0000"}') 'a key and no setting: on only because of the key'
Assert (-not (Test-ByKey '{"ActiveKeyId":"abcd0000abcd0000","EncryptBackups":true}')) 'switched on: not'
Assert (-not (Test-ByKey '{"ActiveKeyId":"abcd0000abcd0000","EncryptBackups":false}')) 'switched off: not'
Assert (-not (Test-ByKey '{}')) 'no key: not'
function Get-WindowTexts([string]$Json) {
  $w = [Activator]::CreateInstance($enc, $true)
  $root0 = $enc.GetMethod('BuildRoot', $all).Invoke($w, $null)
  $render = $enc.GetMethod('RenderState', $all)
  if ($null -eq $render) { return 'no RenderState' }
  $render.Invoke($w, [object[]]@($parse.Invoke($null, [object[]]@($Json))))
  return (@(Get-Texts $root0) -join ' | ')
}
$t = Get-WindowTexts '{"ActiveKeyId":"abcd0000abcd0000"}'
Assert ($t -like '*| Encrypt new backups |*' -and $t -like '*| Turn encryption off |*') "imported key only: both turn on and turn off are offered ($t)"
Assert ($t -like '*New backups are NOT encrypted*' -and $t -like '*refuses*unencrypted*' -and $t -notlike '*so encrypted backups still restore*') 'and the status says what is true there'
$t = Get-WindowTexts '{"ActiveKeyId":"abcd0000abcd0000","EncryptBackups":true}'
Assert ($t -like '*| Stop encrypting new backups |*' -and $t -notlike '*| Encrypt new backups |*' -and $t -notlike '*| Turn encryption off |*') "on: only turn off ($t)"
$t = Get-WindowTexts '{"ActiveKeyId":"abcd0000abcd0000","EncryptBackups":false}'
Assert ($t -like '*| Encrypt new backups |*' -and $t -notlike '*| Turn encryption off |*' -and $t -notlike '*| Stop encrypting new backups |*') "off: only turn on ($t)"
$t = Get-WindowTexts '{}'
Assert ($t -notlike '*| Encrypt new backups |*' -and $t -notlike '*| Turn encryption off |*') "no key: no toggle ($t)"

# ---- a restore test that stood down is not a failed restore test ---------------------------------
$modern = @($asm.GetTypes() | Where-Object { $_.Name -eq 'ModernView' })[0]
$finish = $modern.GetMethod('RestoreTestFinish', $all)
Assert ($null -ne $finish -and $finish.IsStatic) 'ModernView has the testable result line'
function Get-Finish([string]$Result, [string]$Db = 'APPDB', [string]$Message = 'why') {
  $p = [object[]]@($Result, $Db, $Message, $null)
  $text = [string]$finish.Invoke($null, $p)
  return [pscustomobject]@{ Ok = [bool]$p[3]; Text = $text }
}
$f = Get-Finish 'busy'
Assert ($f.Ok -and $f.Text -like '*already running*' -and $f.Text -notlike '*FAILED*') "busy is shown as already running ($($f.Text))"
$f = Get-Finish 'ok'
Assert ($f.Ok -and $f.Text -like '*passed*APPDB*') "passed ($($f.Text))"
$f = Get-Finish 'skipped'
Assert (-not $f.Ok -and $f.Text -like '*skipped*why*') "skipped ($($f.Text))"
$f = Get-Finish 'nothing to test' ''
Assert ($f.Ok -and $f.Text -like '*Nothing to test*') "nothing to test ($($f.Text))"
$f = Get-Finish 'failed'
Assert (-not $f.Ok -and $f.Text -like '*FAILED*APPDB*') "failed ($($f.Text))"
$f = Get-Finish '' ''
Assert (-not $f.Ok -and $f.Text -like '*FAILED*') "no result at all is a failure ($($f.Text))"
Write-Host 'ALL PASS'
