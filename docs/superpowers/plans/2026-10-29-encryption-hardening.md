# Backup Encryption Hardening Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make a restored backup provably the file written for this database/backup/instance (no downgrade, no substitution, no sidecar tamper), and close six key-handling weaknesses, without breaking any existing encrypted backup or escrow.

**Architecture:** A new `SEBENC02` file format carries an authenticated context block (host/instance/db/plain-name/sidecar-hash) inside the existing encrypt-then-MAC; restore verifies the MAC then cross-checks that context against the slot the file sits in and the sidecar beside it. A refuse-unencrypted-source policy, enforced only in restore-planning, reads "encryption is established" unelevated from the local (non-share) `public.json`. The remaining items are self-contained engine/WPF fixes. `SEBENC01` files and `Version 1` escrows keep restoring unchanged.

**Tech Stack:** Windows PowerShell 5.1 (engine, `Invoke-SqlExpressBackup.ps1`, pure ASCII, in-box .NET crypto only); C# 5 WPF (`wpf/`, built by `csc.exe`). Custom `Assert`-based test suite.

**Spec:** `docs/superpowers/specs/2026-10-29-encryption-hardening-design.md` (read it; this plan argues from it).

## Global Constraints

- Engine: `#requires -version 5.1`; pure ASCII (the suite asserts this); **no `Add-Type` for a crypto primitive** — in-box `[System.Security.Cryptography.*]` only.
- WPF: C# 5, `csc.exe`, no SDK / no package restore.
- Encryption requires **.NET Framework 4.7.2+** (`Release >= 461808`); the base tool stays 4.x.
- **Backward compatibility is mandatory:** `SEBENC01` files and escrow `Version 1` must still open with no operator action. Never re-encrypt or migrate existing artifacts.
- Context block delimiter is `|`, which `Get-SebSafeName` (`:264`) strips from host/instance/db — never change that without re-checking the delimiter.
- Every commit ends with: `Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>`.
- `git status --short` before editing (shared checkout). Work on branch `feat/seb-encryption-hardening`.
- Line numbers below are from HEAD (`cc346cc`) and will drift as tasks edit the file; locate by function name.
- **Run the unit suite:** `powershell -NoProfile -ExecutionPolicy Bypass -File "test\sqlexpress-backup.test.ps1"` — expected: every line `PASS`, no `FAIL`/throw. New engine assertions go in the encryption block (~`:2105`).
- **Build the WPF app:** `powershell -NoProfile -ExecutionPolicy Bypass -File "build-wpf.ps1"`. **WPF app test:** `powershell -NoProfile -ExecutionPolicy Bypass -File "test\backup-app.test.ps1"`.

## Review Focus

Inputs the spec implies but a task's own happy-path tests may miss; each is pinned to the owning task, most-likely-to-bite first:

1. **A multi-chunk (>1 MB) and an empty file through the v2 path** — the header grew by `2 + ctxLen`, so the chunked decrypt offset must use the v2 header length, not the v1 constant 40; a regression silently corrupts real (large) restores. → Task 4.
2. **A v2 `.enc` whose sidecar was deleted** (not just tampered) on an established instance — `ctx.sidecar != '-'` but no file present must refuse, not restore unverified. → Task 5.
3. **A point-in-time chain mixing `SEBENC01`, `SEBENC02`, and a legacy plain full** on an established instance — the catalogue must keep both encrypted versions and exclude only the bare file, still building a correct chain. → Task 8.
4. **A legacy pre-encryption plain backup restored through the WPF** on an established instance — the confirmation must actually pass `-AllowUnencryptedSource`, or the operator is hard-blocked from a legitimate DR restore. → Task 11 (engine admission tested in Task 8).
5. **A long, high-entropy passphrase that contains a common word as a substring** (e.g. `my-nightly-backup-vault-7xQ`) — must be accepted; the blocklist screens weak/dominant matches, never substrings. → Task 3.

---

### Task 1: .NET 4.7.2 preflight

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (new `Assert-SebDotNet`; call sites in the encryption CLI/restore/pass; README)
- Modify: `README.md:310`
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces: `Assert-SebDotNet([scriptblock]$ReleaseReader)` — `$ReleaseReader` returns the `NDP\v4\Full` `Release` DWORD (or `$null`); defaults to the real registry read. Throws a clear message naming the found value when `< 461808`.

- [ ] **Step 1: Write failing tests** (encryption block)
```powershell
$threw=$false; try { Assert-SebDotNet -ReleaseReader { 400000 } } catch { $threw=$true }
Assert $threw 'preflight rejects .NET below 4.7.2 (Release 400000)'
$threw=$false; try { Assert-SebDotNet -ReleaseReader { $null } } catch { $threw=$true }
Assert $threw 'preflight rejects a missing .NET Release key'
$ok=$true; try { Assert-SebDotNet -ReleaseReader { 461808 } } catch { $ok=$false }
Assert $ok 'preflight passes at exactly 4.7.2 (Release 461808)'
```
- [ ] **Step 2:** Run the suite; expect the three new lines FAIL (function not defined).
- [ ] **Step 3:** Implement `Assert-SebDotNet` reading `HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full` `Release` by default; throw `"encryption needs .NET Framework 4.7.2 or later (found Release=<n|none>); install it before setting up or restoring encrypted backups"`.
- [ ] **Step 4:** Call it at the top of the `-SetupEncryption`, `-RotateKey`, `-ImportEncryptionKey` handlers; before the first decrypt in `Resolve-SebRestoreSource`'s `.enc` branch (`:2969`); and in the pass when `EncryptBackups` is on. Update `README.md:310`: base tool 4.x, **encryption requires .NET Framework 4.7.2+**.
- [ ] **Step 5:** Run the suite; expect all PASS.
- [ ] **Step 6: Commit** `feat(engine): .NET 4.7.2 preflight before any encryption work`.

---

### Task 2: Escrow hardening — iteration ceiling, Version 2, NFC

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Get-SebPassphraseKek :916`, `New-SebEscrow :936`, `Open-SebEscrow :956`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Consumes: nothing.
- Produces: `Get-SebPassphraseKek(-Passphrase,-Salt,-Iterations,[switch]$NormalizeNfc)`; `New-SebEscrow` now writes `Version = 2` and derives with `-NormalizeNfc`; `Open-SebEscrow` rejects `Iterations > 10000000` **before** deriving and derives with `-NormalizeNfc` iff `Version -ge 2`.

- [ ] **Step 1: Write failing tests**
```powershell
$dek=New-SebRandomBytes 32; $rk=New-SebRandomBytes 32
$big=New-SebEscrow -DataKey $dek -Passphrase 'a long enough passphrase' -RecoveryKey $rk
Assert ($big.Version -eq 2) 'a new escrow is Version 2'
$tampered=$big.PSObject.Copy(); $tampered.Iterations=2147483647
$msg=''; try { [void](Open-SebEscrow -Escrow $tampered -Passphrase 'a long enough passphrase') } catch { $msg=$_.Exception.Message }
Assert ($msg -match 'range|iteration') 'an escrow with 2^31-1 iterations is rejected, not derived'
# NFC: same visible passphrase in NFD vs NFC opens a Version 2 escrow
$nfc=[string]([char]0x00E9+'-key-passphrase'); $nfd=$nfc.Normalize([Text.NormalizationForm]::FormD)
$e2=New-SebEscrow -DataKey $dek -Passphrase $nfc -RecoveryKey $rk
Assert ((Get-SebKeyId (Open-SebEscrow -Escrow $e2 -Passphrase $nfd)) -eq (Get-SebKeyId $dek)) 'an NFD-typed passphrase opens an NFC Version 2 escrow'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement: `Get-SebPassphraseKek` normalizes to `FormC` when `-NormalizeNfc`; `New-SebEscrow` sets `Version = 2`, derives with `-NormalizeNfc`; `Open-SebEscrow` throws `"escrow iteration count N is outside the accepted range (max 10000000) - it may be corrupt or tampered"` when `Iterations > 10000000`, and derives with `-NormalizeNfc:($Version -ge 2)`. (Ceiling only — no floor — so the existing `Iterations 2000` escrow test at `:2146` keeps passing; a low count is a user's own weak choice, an attacker cannot forge a valid low-iteration escrow.)
- [ ] **Step 4:** Run; expect all PASS, including the pre-existing escrow tests (`:2146`-`:2158`).
- [ ] **Step 5: Commit** `fix(engine): escrow iteration ceiling, Version 2 escrows, NFC passphrase derivation`.

---

### Task 2b: Escrow local ACL

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (new `Write-SebEscrowFile`; setup write `:6229`; import copy `:6280`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces: `Write-SebEscrowFile([object]$Escrow,[string]$Path,[scriptblock]$AclSetter)` — writes the escrow JSON (ASCII) then applies `$AclSetter` (default `{ param($p) Set-SebSecretAcl $p }`) to the file, so the **local** escrow copy is SYSTEM/Administrators-only (like the keyring). The **share** copy in `Sync-SebEscrowToShare` stays share-readable by design.

- [ ] **Step 1: Write a failing test**
```powershell
$calls=@(); $spy={ param($p) $script:calls+=$p }
$esc=New-SebEscrow -DataKey (New-SebRandomBytes 32) -Passphrase 'a long enough passphrase' -RecoveryKey (New-SebRandomBytes 32)
$path="$encRoot\encryption-key-test.json"
Write-SebEscrowFile -Escrow $esc -Path $path -AclSetter $spy
Assert (Test-Path $path) 'the escrow file is written'
Assert ($calls -contains $path) 'the local escrow file is ACL-restricted on write'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement `Write-SebEscrowFile`; route the setup write at `:6229` through it; after the import `Copy-Item` at `:6280`, add `Set-SebSecretAcl` on the destination. Do **not** ACL the share copy.
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `fix(engine): restrict the local escrow file ACL to SYSTEM/Administrators`.

---

### Task 3: Passphrase strength (moderate)

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Test-SebPassphrase :929`; callers `New-SebEscrow :938`, CLI `:6220`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces: `Test-SebPassphrase([string]$Passphrase,[string]$HostName='',[string]$InstanceLabel='')` — throws on weak; callers pass host/instance for the contextual screen.

- [ ] **Step 1: Write failing tests**
```powershell
foreach ($bad in @('aaaaaaaaaaaa','Password1234','123456789012')) {
  $t=$false; try { Test-SebPassphrase $bad } catch { $t=$true }; Assert $t "weak passphrase '$bad' is rejected"
}
$t=$false; try { Test-SebPassphrase $env:COMPUTERNAME } catch { $t=$true }; Assert $t 'the host name is rejected as a passphrase'
$ok=$true; try { Test-SebPassphrase 'correct-horse-battery-staple-9' } catch { $ok=$false }; Assert $ok 'a strong passphrase is accepted'
$ok=$true; try { Test-SebPassphrase 'my-nightly-backup-vault-7xQ' } catch { $ok=$false }; Assert $ok 'a strong passphrase containing a common word as a substring is accepted'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement the rules from spec §6.6: keep `>= 12`; reject `< 6` distinct chars; reject a single repeated char and a full ascending/descending run; reject a case-insensitive match (after trimming leading/trailing digits) to the embedded blocklist (`password`, `passw0rd`, `qwerty`, `letmein`, `admin`, `welcome`, `iloveyou`, `changeme`, `123456`, `abc123`, `sqlserver`, `sqlexpress`, `backup`, `database`); reject when `HostName`/`InstanceLabel` is a dominant substring. **No** class-composition mandate, **no** substring ban. Actionable messages. Update callers to pass host/instance; update WPF hint text `EncryptionWindow.cs:106`.
- [ ] **Step 4:** Run; expect all PASS, including existing escrow tests that use `'a long enough passphrase'`.
- [ ] **Step 5: Commit** `feat(engine): moderate passphrase strength check`.

---

### Task 4: `SEBENC02` format with authenticated context

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (new `Get-SebEncContextLine`/`ConvertFrom-SebEncContextLine`; `Protect-SebFile :787`; `Unprotect-SebFile :839`; `Get-SebEncryptedKeyId :823`; magic constants `:746`-`:747`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces:
  - `Get-SebEncContextLine([hashtable]$Ctx)` -> ASCII string `seb-ctx-v1|<Host>|<Instance>|<Db>|<PlainName>|<SidecarHashOrDash>` (values already `Get-SebSafeName`'d / fixed-format by the caller). `ConvertFrom-SebEncContextLine([string])` -> `@{Host;Instance;Db;PlainName;Sidecar}` or throws on a bad schema/field count.
  - `Protect-SebFile(-Source,-Destination,-Key,[byte[]]$Context)` — writes `SEBENC02`: `magic|keyId(16)|IV(16)|ctxLen(uint16 BE)|ctx|ciphertext|HMAC`; MAC covers everything before the tag. Empty/absent `$Context` writes a zero-length ctx (still v2).
  - `Unprotect-SebFile(-Source,-Destination,-Keyring)` — reads `SEBENC01` (verify+decrypt as today) or `SEBENC02` (verify MAC over `magic|keyId|IV|ctxLen|ctx|ciphertext`, then decrypt from the v2 ciphertext offset). `Get-SebEncryptedKeyId` recognizes both magics.

- [ ] **Step 1: Write failing tests**
```powershell
$dek=New-SebRandomBytes 32; $ring=@{ (Get-SebKeyId $dek)=$dek }
$ctx=[Text.Encoding]::ASCII.GetBytes((Get-SebEncContextLine @{Host='H';Instance='I';Db='APPDB';PlainName='APPDB_20261029-120000.bak';SidecarHash='-'}))
# multi-chunk (>1MB) + empty, both v2 round-trip
$big="$encRoot\big.bak"; [IO.File]::WriteAllBytes($big,(New-SebRandomBytes 1500000))
Protect-SebFile -Source $big -Destination "$big.enc" -Key $dek -Context $ctx
Assert ((Get-SebEncryptedKeyId "$big.enc") -eq (Get-SebKeyId $dek)) 'v2 header still names its key'
Unprotect-SebFile -Source "$big.enc" -Destination "$big.out" -Keyring $ring
Assert ((Get-FileHash $big).Hash -eq (Get-FileHash "$big.out").Hash) 'a multi-chunk v2 file round-trips byte-identical'
[IO.File]::WriteAllBytes("$encRoot\empty2.bak",(New-Object byte[] 0))
Protect-SebFile -Source "$encRoot\empty2.bak" -Destination "$encRoot\empty2.bak.enc" -Key $dek -Context $ctx
Unprotect-SebFile -Source "$encRoot\empty2.bak.enc" -Destination "$encRoot\empty2.out" -Keyring $ring
Assert ((Get-Item "$encRoot\empty2.out").Length -eq 0) 'an empty v2 file round-trips'
# a flipped ctx byte fails the MAC
$b=[IO.File]::ReadAllBytes("$big.enc"); $b[41]=$b[41] -bxor 0xFF; [IO.File]::WriteAllBytes("$encRoot\ctxflip.enc",$b)
$ref=$false; try { Unprotect-SebFile -Source "$encRoot\ctxflip.enc" -Destination "$encRoot\cf.out" -Keyring $ring } catch { $ref=$true }
Assert $ref 'a tampered context block fails the integrity check'
```
(The existing `SEBENC01` round-trip/tamper tests at `:2111`-`:2134` must keep passing — they prove v1 back-compat.)
- [ ] **Step 2:** Run; expect the new lines FAIL.
- [ ] **Step 3:** Add `$script:SebEncMagicV2='SEBENC02'`; implement the ctx helpers; make `Protect-SebFile` write v2 with the `-Context`; make `Unprotect-SebFile` branch on magic and compute the ciphertext offset as `40 + 2 + ctxLen` for v2 (keep `40` for v1); `Get-SebEncryptedKeyId` accepts either magic (keyId offset identical).
- [ ] **Step 4:** Run; expect all PASS (new + the `:2111`-`:2134` v1 block).
- [ ] **Step 5: Commit** `feat(engine): SEBENC02 encrypted format with authenticated context block`.

---

### Task 5: Restore cross-check (context vs slot + sidecar hash)

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Unprotect-SebFile` gains `-Expected`; new `Resolve-SebExpectedFromPath`; `Resolve-SebRestoreSource :2964` + `Get-SebRestoreSource :2994` gain `-SharePath` and pass the computed `-Expected` down)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Consumes: Task 4 (`SEBENC02`, ctx helpers).
- Produces:
  - `Unprotect-SebFile(...,[hashtable]$Expected=$null)` — for a v2 file: if `$Expected` has `Host/Instance/Db` require they equal the ctx; always require `ctx.PlainName` equals the on-disk filename with a trailing `.enc` then `.zip` stripped; if `ctx.Sidecar != '-'` read `Get-SebSidecarName $Source`, SHA-256 its bytes, require equality (missing or mismatch -> refuse). `$Expected = $null` -> skip Host/Instance/Db, still check PlainName + sidecar, and `Write-SebLog` a WARN "positional binding not verified". v1 files ignore `$Expected`.
  - `Resolve-SebExpectedFromPath(-Path,-SharePath)` -> `@{Host;Instance;Db}` when `$Path` sits at `<SharePath>\<H>\<I>\<DB>\<KIND>\<file>` with `<KIND>` in `hourly,daily,diff,log`; else `$null`.
  - `Resolve-SebRestoreSource`/`Get-SebRestoreSource` gain `-SharePath`, compute `Expected` via `Resolve-SebExpectedFromPath`, and pass it to `Unprotect-SebFile` — so the cross-check actually fires in the real restore path, not only in the unit test. The restore modes pass the effective `SharePath` (`Read-SebRestoreContext`).

- [ ] **Step 1: Write failing tests** — build a v2 `.enc` for `APPDB` with a sidecar, bind `SidecarHash=SHA256(sidecarBytes)`:
```powershell
$exp=@{Host='H';Instance='I';Db='APPDB'}
Unprotect-SebFile -Source $encPath -Destination "$encRoot\ok.out" -Keyring $ring -Expected $exp   # matches
Assert (Test-Path "$encRoot\ok.out") 'a v2 file whose context matches its slot restores'
$ref=$false; try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\bad.out" -Keyring $ring -Expected @{Host='H';Instance='I';Db='OTHERDB'} } catch { $ref=$true }
Assert $ref 'a relocated v2 file (wrong database slot) is refused'
# sidecar deleted -> refuse (Review Focus #2)
Remove-Item (Get-SebSidecarName $encPath) -Force
$ref=$false; try { Unprotect-SebFile -Source $encPath -Destination "$encRoot\ns.out" -Keyring $ring -Expected $exp } catch { $ref=$true }
Assert $ref 'a v2 file whose bound sidecar is missing is refused'
# the slot discriminator (Review Focus: FetchOffsite layout vs lone file)
$slot=Resolve-SebExpectedFromPath -Path "$share\H\I\APPDB\hourly\APPDB_20261029-120000.bak.enc" -SharePath $share
Assert ($slot.Db -eq 'APPDB' -and $slot.Host -eq 'H' -and $slot.Instance -eq 'I') 'a file under the share layout resolves to its slot'
Assert ($null -eq (Resolve-SebExpectedFromPath -Path "$encRoot\loose\x.bak.enc" -SharePath $share)) 'a file outside the share layout resolves to no slot (lone)'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement the `-Expected` cross-check in `Unprotect-SebFile` and `Resolve-SebExpectedFromPath` (anchor under `SharePath` + valid `<KIND>`; never a bare parent-walk). Thread `-SharePath` into `Resolve-SebRestoreSource`/`Get-SebRestoreSource`, compute `Expected`, and pass it to `Unprotect-SebFile`; the restore modes supply the effective `SharePath`.
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `feat(engine): verify the SEBENC02 context against the slot and sidecar on restore`.

---

### Task 6: Encrypt pipeline binds the context (sidecar-first)

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Get-SebPublishSet :3154`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Consumes: Tasks 4, 5.
- Produces: `Get-SebPublishSet(...,-HostName,-InstanceLabel,-Database,-PlainBackupName)` — builds the sidecar bytes first, SHA-256s them, encrypts with the bound context, and writes the sidecar **byte-exact** (`[IO.File]::WriteAllBytes`). The pass passes host/instance/db/plain-name.

- [ ] **Step 1: Write a failing end-to-end test** — call `Get-SebPublishSet -Encrypt $true -EncryptKey $dek -HostName 'H' -InstanceLabel 'I' -Database 'APPDB' -PlainBackupName 'APPDB_20261029-120000.bak' ...` with an injected `HeaderReader`; then:
```powershell
Assert ((Get-SebEncryptedKeyId $encOut) -eq (Get-SebKeyId $dek)) 'the published backup is encrypted v2'
$meta=[IO.File]::ReadAllBytes($metaOut); $h=([BitConverter]::ToString((New-Object Security.Cryptography.SHA256Managed).ComputeHash($meta))).Replace('-','').ToLower()
# decrypt with Expected derived from the intended slot, which also verifies ctx.sidecar == sha256(meta)
Unprotect-SebFile -Source $encOut -Destination "$encRoot\e2e.out" -Keyring $ring -Expected @{Host='H';Instance='I';Db='APPDB'}
Assert (Test-Path "$encRoot\e2e.out") 'a freshly published v2 backup verifies against its own slot and sidecar'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Reorder `Get-SebPublishSet` per spec §5.3; thread host/instance/db/plain-name in from the pass; write the sidecar byte-exact.
- [ ] **Step 4:** Run; expect all PASS, including the existing publish-set tests.
- [ ] **Step 5: Commit** `feat(engine): bind backup context + sidecar hash when encrypting`.

---

### Task 7: "Established" readable unelevated from `public.json`

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Read-SebRestoreContext :4744`; new `Test-SebEncryptionEstablished`; call `Write-SebPublicSummary` in the three encryption modes)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces: `Read-SebRestoreContext` adds `EncryptBackups` (bool) and `ActiveKeyId` (string) to its object (from `config.json`, else `public.json` — both already carry them via `$script:SebShowKeys :200`). `Test-SebEncryptionEstablished($Context)` -> `$true` iff `EncryptBackups` or a non-empty `ActiveKeyId`.

- [ ] **Step 1: Write failing tests** — point `$script:SebConfigDir` at a temp dir, write a `public.json` with `{DataSource;SharePath;EncryptBackups=$true;ActiveKeyId='abcd...'}`, remove `config.json` to force the fallback:
```powershell
$ctx=Read-SebRestoreContext
Assert ($ctx.ActiveKeyId -eq 'abcd0000abcd0000') 'the restore context surfaces ActiveKeyId from public.json (unelevated)'
Assert (Test-SebEncryptionEstablished $ctx) 'that context reads as established'
$ctx2=Read-SebRestoreContext   # public.json with EncryptBackups=$false, no ActiveKeyId
Assert (-not (Test-SebEncryptionEstablished $ctx2)) 'a never-encrypted instance reads as not established'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Extend `Read-SebRestoreContext` (both the elevated and fallback branches) to surface the two fields; add `Test-SebEncryptionEstablished`; call `Write-SebPublicSummary` at the end of the `-SetupEncryption`/`-RotateKey`/`-ImportEncryptionKey` handlers so the marker is immediate.
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `feat(engine): surface encryption-established in the unelevated restore context`.

---

### Task 8: Refuse-unencrypted policy at the restore-planning gates

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (`Get-SebPointCatalogue :5033`, `Get-SebRestoreCatalogue :4794` gain an opt-in exclusion; `Resolve-SebRestoreSource :2964`/`Get-SebRestoreSource :2994` + restore modes gain `-AllowUnencryptedSource`); README/docs release note
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Consumes: Tasks 4, 7.
- Produces: the catalogue builders take `-Established` + `-AllowUnencrypted` and drop non-`.enc` files (logged) when established and not allowed; `Resolve-SebRestoreSource`/`Get-SebRestoreSource` take `-Established`/`-AllowUnencryptedSource` and refuse a non-`.enc` source when established and not allowed. **`Get-SebFolderFacts` is NOT touched** (retention/scheduling/`-Status` keep seeing every file).

- [ ] **Step 1: Write failing tests** — a temp dir with `APPDB_...bak.enc` (v2), a legacy `APPDB_...bak.enc` (v1), and a bare `APPDB_...bak`:
```powershell
$set=Get-SebPointCatalogue -Directory $d -Established $true -AllowUnencrypted $false
Assert (@($set | ? { $_.Name -notmatch '\.enc$' }).Count -eq 0) 'established: the bare .bak is excluded from the restore set'
Assert (@($set | ? { $_.Name -match '\.enc$' }).Count -eq 2) 'established: both SEBENC01 and SEBENC02 are kept (mixed chain)'
$set2=Get-SebPointCatalogue -Directory $d -Established $true -AllowUnencrypted $true
Assert (@($set2 | ? { $_.Name -notmatch '\.enc$' }).Count -eq 1) 'the allow-flag re-admits the bare .bak'
$msg=''; try { Resolve-SebRestoreSource -File $bareBak -StagingDir $tmp -Keyring $ring -Established $true } catch { $msg=$_.Exception.Message }
Assert ($msg -ne '') 'established: resolving a bare source is refused without the flag'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement the opt-in exclusion in the two catalogue builders and the refusal in `Resolve-SebRestoreSource`; thread `-AllowUnencryptedSource` from `-RestoreRun`/`-RestoreToPoint`/`-RestoreInspect`/`-RestoreVerify`/`-TestRestore`, reading `Established` via Task 7; WARN each admitted bare file. Add the §8 release note to README/docs.
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `feat(engine): refuse an unencrypted restore source once encryption is established`.

---

### Task 9: SecureString plain helper + encryption-CLI BSTR frees

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (new helper; sites `:6216`, `:6217`, `:6266`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Produces: `ConvertFrom-SebSecureToPlain([SecureString]$Secret)` -> plain string, freeing the BSTR with `ZeroFreeBSTR` in `finally` (mirrors `Protect-SebSecureString :700`-`:712`).

- [ ] **Step 1: Write a failing test**
```powershell
$s=New-Object Security.SecureString; 'Hunter2-passphrase!'.ToCharArray() | % { $s.AppendChar($_) }; $s.MakeReadOnly()
Assert ((ConvertFrom-SebSecureToPlain $s) -eq 'Hunter2-passphrase!') 'the SecureString helper round-trips the exact text'
```
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement the helper; replace the inline `PtrToStringAuto(SecureStringToBSTR(...))` at `:6216`, `:6217`, `:6266` with it. (The managed-string residue is inherent to in-box PBKDF2 — documented in the spec; the fix removes the unmanaged BSTR leak.)
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `fix(engine): free SecureString BSTRs in the encryption CLI`.

---

### Task 10: Recovery key via DPAPI out-file (engine)

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (new `-RecoveryKeyOutFile`; new `Protect-SebCurrentUserJson`; the `-SetupEncryption`/`-RotateKey` output path `:6234`-`:6245`)
- Test: `test\sqlexpress-backup.test.ps1`

**Interfaces:**
- Consumes: Task 9.
- Produces: `Protect-SebCurrentUserJson([hashtable]$Data,[string]$Path)` writes base64 `ProtectedData.Protect(UTF8(JSON),null,CurrentUser)`. When `-RecoveryKeyOutFile` is set, setup writes `{RecoveryKey=...}` there and omits the key from stdout and the JSON result.

- [ ] **Step 1: Write a failing test**
```powershell
$p="$encRoot\rk.bin"; Protect-SebCurrentUserJson @{RecoveryKey='ABCD1234-...'} $p
$raw=[IO.File]::ReadAllText($p); Assert ($raw -notmatch 'ABCD1234') 'the recovery-key out-file is not plaintext'
$back=[Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($raw),$null,'CurrentUser'))
Assert ($back -match 'ABCD1234') 'it round-trips under DPAPI CurrentUser'
```
(Add `Add-Type -AssemblyName System.Security` in the test as the engine does at `:2516` — assembly load, not a blocked crypto-primitive compile.)
- [ ] **Step 2:** Run; expect FAIL.
- [ ] **Step 3:** Implement `Protect-SebCurrentUserJson`; add `-RecoveryKeyOutFile`; branch the setup output so the key goes only to the file when the param is set (console path unchanged).
- [ ] **Step 4:** Run; expect all PASS.
- [ ] **Step 5: Commit** `feat(engine): deliver the recovery key through a DPAPI out-file, not stdout`.

---

### Task 11: WPF — recovery-key out-file + unencrypted-source confirm

**Files:**
- Modify: `wpf\EncryptionWindow.cs`, `wpf\App.cs` (`:133`-`:138` setup plumbing; new recovery-out reader), `wpf\RestoreWindow.cs` (unencrypted-source confirm), `wpf\AlertsWindow.cs` or `wpf\Engine.cs` (DPAPI CurrentUser reader)
- Verify: build + `test\backup-app.test.ps1`

**Interfaces:**
- Consumes: Tasks 8, 10.
- Produces: the UI passes `--recovery-out <path>` -> `-RecoveryKeyOutFile`; reads/decrypts/shows-once/deletes the DPAPI blob; the restore flow shows a modal for an unencrypted source on an established instance and passes `-AllowUnencryptedSource` only on confirm.

- [ ] **Step 1:** Add the recovery-out path to `EncryptionWindow` setup; thread `--recovery-out` through `App.cs` to `-RecoveryKeyOutFile`; add the C# DPAPI-CurrentUser reader (mirror the inbound secrets pattern); on job completion read+show+delete; keep the live-log key filter as belt-and-braces.
- [ ] **Step 2:** In `RestoreWindow`, when the chosen source is non-`.enc` and the instance is established, show "This backup is not encrypted and cannot be verified. Restore anyway?"; pass `-AllowUnencryptedSource` only on confirm.
- [ ] **Step 3:** Run `build-wpf.ps1`; expect a clean C# 5 build.
- [ ] **Step 4:** Run `test\backup-app.test.ps1`; expect PASS. Manual: setup reveals the recovery key once and leaves no key in `%TEMP%\seb-job-*.log`; an unencrypted restore prompts.
- [ ] **Step 5: Commit** `feat(wpf): recovery-key out-file reveal and unencrypted-source confirmation`.

---

### Task 12: Non-encryption SecureString BSTR frees (isolated)

**Files:**
- Modify: `Invoke-SqlExpressBackup.ps1` (sites `:6122` offsite secret, `:6361`)

**Interfaces:**
- Consumes: Task 9 (`ConvertFrom-SebSecureToPlain`).

- [ ] **Step 1:** Replace the inline `PtrToStringAuto(SecureStringToBSTR(...))` at `:6122` and `:6361` with `ConvertFrom-SebSecureToPlain` (same bug class, outside encryption — kept a separate commit per spec §6.1).
- [ ] **Step 2:** Run the suite; expect all PASS (behavior unchanged).
- [ ] **Step 3: Commit** `fix(engine): free SecureString BSTRs in the offsite/credential paths`.

---

## Final (handled by the execution skill)

After Task 12: run the full unit suite and `build-wpf.ps1` + `test\backup-app.test.ps1` green, then a whole-branch review (`superpowers:requesting-code-review`) and `superpowers:finishing-a-development-branch` to decide integration.
