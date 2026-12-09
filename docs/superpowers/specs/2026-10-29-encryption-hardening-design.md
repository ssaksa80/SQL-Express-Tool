# Backup Encryption Hardening — Design Spec

- **Date:** 2026-10-29
- **Status:** Design proposed, builder-checked (resolutions folded in, see §3.1), awaiting approval. **Nothing implemented yet.**
- **Component:** `Invoke-SqlExpressBackup.ps1` (engine, Windows PowerShell 5.1, pure ASCII); `wpf/` (C# 5, csc.exe build)
- **Feature:** Hardening of the shipped backup encryption (roadmap feature 2, increment 2). Builds on `docs/superpowers/specs/2026-09-25-backup-encryption-design.md`, which this spec assumes in full.
- **Branch:** `feat/seb-encryption-hardening` off `main`.

## 1. Why — the threat this closes

The shipped encryption protects the **confidentiality** of a backup read off the share. It does **not** protect the **integrity of a restore** against an attacker who can *write* the share. Three concrete gaps, all confirmed in code:

1. **Unauthenticated downgrade.** `Resolve-SebRestoreSource` returns a non-`.enc` file as-is (`:2966`); `Get-SebFolderFacts` admits `(bak|dif|trn)(.zip)?(.enc)?` (`:3024`). On an encrypted instance, an attacker can drop a plaintext or substituted `.bak`/`.zip` into a db folder and it will be catalogued and restored with no check at all.
2. **Substitution / relocation within a key.** The file MAC covers `magic | keyId | IV | ciphertext` (`:801`, `:805`) — it binds the **key**, not the **place or time**. A valid `.enc` written under key K for `payroll/.../full/T` verifies and restores if copied into `customers/.../full/T2`, as long as the same K wrote it.
3. **Unauthenticated sidecar.** `Get-SebPublishSet` writes the point-in-time `*.meta.json` as plaintext JSON even for encrypted sets (`:3181`). Tampering the LSNs/kind/finish corrupts restore *planning*. The sidecar is deliberately plaintext because the catalogue/planner read it **unelevated, without the keyring** (`Get-SebFactsForFile` `:5013`) — so the fix must keep it readable without the key.

**Threat model:** an adversary who can write to the backup share (or the offsite mirror after fetch), but who does **not** hold the data key (DEK) or the keyring. Everything below fails **closed** against that adversary while leaving every legitimate restore — including disaster recovery on a rebuilt host — working.

Non-threat (unchanged, stated honestly): an administrator/SYSTEM **on the origin host** can read the keyring, as with the SQL credential. Encryption protects the share, not a compromised host.

## 2. Goals / non-goals / anti-goals

**Goals**
- A restored `.enc` is provably the file that was written for *this database, this backup, this instance* — not relocated, not substituted, not a stripped/replaced sidecar.
- Once encryption is established for an instance, a non-`.enc` restore source is refused by default.
- Six key-handling weaknesses (below) fixed.
- **Every existing encrypted backup and every existing escrow keeps working** with no operator action.

**Non-goals**
- Protecting a compromised origin host from itself.
- Authenticating sidecars of **compress-only** (non-encrypted) backups — there is no portable secret to key a MAC with on a DR host, so this stays out of scope and documented.
- Re-encrypting or migrating existing `.enc` files or escrows. Old formats are read forever; new writes use the new formats.

**Anti-goals (would make this a failure even if it "works")**
- Any change that makes an existing encrypted backup or escrow unrestorable.
- Any check that blocks a legitimate DR restore on a rebuilt host.
- Requiring `Add-Type` for a crypto primitive (application-control policies block it; the whole engine crypto is deliberately in-box .NET).
- Breaking unelevated catalogue/planning (it must keep reading sidecars without the keyring).

## 3. Decisions (settled in brainstorm, 2026-10-29)

| Question | Decision |
|---|---|
| Downgrade policy | **Refuse + flag.** Once encryption is established for the instance, a non-`.enc` restore source is refused. An explicit `-AllowUnencryptedSource` (engine) + a WPF confirmation restores a known legacy plain backup deliberately. |
| Context binding | **Format version bump `SEBENC01 -> SEBENC02`** with an authenticated context block bound into the MAC and cross-checked at restore. v1 files still restore unchanged. |
| Sidecar authentication | **Hash the sidecar into the v2 context** (for encrypted sets). Sidecar stays plaintext for unelevated planning; tampering is caught at restore when the key is present. |
| Passphrase strength | **Moderate / NIST-flavored**: length floor + low-diversity/run rejection + a small common/contextual blocklist; no rigid composition mandate. |
| Scope / branch | **One branch** carrying the main item + all encryption-adjacent fixes (shared escrow-v2 / version story and test surface). The two non-encryption `SecureString` leaks land as an isolated commit on the same branch. |
| Execution | Design doc -> `superpowers:writing-plans` -> `superpowers:subagent-driven-development` (per repo CLAUDE.md), task-by-task with the two-stage review. |

### 3.1 Builder-check resolutions (2026-10-29)

A fresh builder-check reviewer raised three load-bearing questions. All three are resolved in-spec (no new decision required of the owner); the sections below reflect them:

1. **The downgrade exclusion lives in the restore-planning callers, not the shared `Get-SebFolderFacts`.** Putting it in the shared primitive would hide legacy plain backups from retention/scheduling/`-Status`, so they would never prune — breaking the age-out promise (§8). See §5.4.
2. **"Established" is read unelevated from `public.json`.** The attack runs unelevated, where the admin-locked `config.json` is unreadable — but `EncryptBackups`/`ActiveKeyId` are already written to the local, non-share `public.json` via `$script:SebShowKeys` (`:200`). `Read-SebRestoreContext` must surface them; the encryption-mutating modes must refresh `public.json`. A share-write attacker cannot forge it, so the unelevated single-file downgrade is genuinely closed. See §5.4.
3. **The v2 positional cross-check anchors under the effective `SharePath` with a valid `<KIND>` segment** (expected context computed by the caller from the slot), not a bare parent-walk — so `-FetchOffsite`'s re-rooted layout is checked while a genuinely hand-carried lone file is not false-refused. See §5.2.

The reviewer also confirmed the .NET/DPAPI/PS-5.1 mechanisms behave as described (the 4.7.2 floor is already imposed by the crypto ctors; `ProtectedData` CurrentUser is already used elevated-write / unelevated-read, in reverse, by the inbound secrets path), and that the v2 `plainBackupName` reconstruction and the `safeHost/instance/db`-vs-path equality are sound.

## 4. Constraints

- Engine: `#requires -version 5.1`, pure ASCII, no `Add-Type` for crypto. In-box primitives only (`[System.Security.Cryptography.Aes]`, `HMACSHA256`, `SHA256`, `Rfc2898DeriveBytes`, `CryptoStream`, `RandomNumberGenerator`).
- WPF: C# 5, built by `csc.exe`, no SDK / no package restore.
- **.NET Framework 4.7.2+** is already *required de facto* by the crypto (4-arg `CryptoStream` leaveOpen ctor `:803`/`:870`; `Rfc2898DeriveBytes(string, byte[], int, HashAlgorithmName)` `:918`). README currently promises "4.x" (`README.md:310`) — this spec makes the real floor explicit and enforced.
- Backward compatibility is mandatory for existing `.enc` files (format v1) and existing escrows (`Version = 1`). See the compat matrix (§5.4).
- Commit trailer on every commit: `Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>`. `git status --short` before editing (shared checkout).

## 5. Main item — downgrade / substitution protection

### 5.1 v2 encrypted file format (`SEBENC02`)

**v1 (unchanged, still written? NO — read-only after this ships):**
```
magic "SEBENC01" (8) | keyId (16 ASCII hex) | IV (16) | AES-256-CBC ciphertext | HMAC-SHA256 (32)
```

**v2 (new writes):**
```
magic "SEBENC02" (8) | keyId (16 ASCII hex) | IV (16) | ctxLen (2 bytes, big-endian uint16) | ctx (ctxLen bytes, ASCII) | AES-256-CBC ciphertext (PKCS7) | HMAC-SHA256 (32)
```
- HMAC-SHA256 (key `seb-file-mac-v1` derived from the DEK, as today) covers **everything before the 32-byte tag**: `magic | keyId | IV | ctxLen | ctx | ciphertext`. Same encrypt-then-MAC rule as v1, only the header is longer and now carries authenticated context.
- Encryption key derivation (`seb-file-enc-v1`), IV generation, PKCS7, 1 MB streaming, and verify-before-decrypt are all **unchanged**.
- `ctxLen` ceiling is 65535; ctx is a few dozen bytes in practice. Encryption throws if ctx somehow exceeds the ceiling (cannot happen with real names).

**Context block (`ctx`)** — a single ASCII line, `|`-delimited. `|` and the other path-illegal characters are stripped by `Get-SebSafeName`, so no variable field can contain the delimiter:
```
seb-ctx-v1|<safeHost>|<safeInstance>|<safeDb>|<plainBackupName>|<sidecarSha256HexOrDash>
```
- `safeHost` / `safeInstance` / `safeDb`: `Get-SebSafeName` of host, instance, database — **the exact strings used as the share path segments** (`Get-SebBackupPath`), so cross-check is a direct equality.
- `plainBackupName`: the backup's base name **before** the `.zip`/`.enc` processing suffixes, e.g. `payroll_20261029-120000.bak`. This single token binds db + stamp + extension (type), all of which the encrypter knows (it is `PlainName` in `Get-SebPublishSet`) and the verifier derives from the on-disk filename by stripping a trailing `.enc` then a trailing `.zip`.
- `sidecarSha256HexOrDash`: lowercase hex SHA-256 of the sidecar bytes written beside this backup, or `-` if the backup has no sidecar.
- A leading schema tag `seb-ctx-v1` lets the context format itself version later without another magic bump.

**Not bound, on purpose:** the schedule folder kind (`hourly`/`daily`/`diff`/`log`). The encrypter (`Get-SebPublishSet`, a pure producer of `{Src,Name}`) does not reliably know the destination folder, and intra-database relocation between e.g. `hourly` and `daily` is the same content for the same db at the same time — negligible impact. Extension (bak/dif/trn, via `plainBackupName`) *is* bound, so a type swap (.bak presented as .dif) is caught.

### 5.2 Verify + cross-check at restore

`Unprotect-SebFile` (and a small helper it calls) does, in order:
1. Read magic. `SEBENC01` -> verify + decrypt exactly as today (no ctx, no cross-check). `SEBENC02` -> continue. Anything else / too short -> "not an encrypted backup".
2. Verify the HMAC over the whole pre-tag region (now includes ctx). Fail -> refuse before decrypting (unchanged behavior).
3. Parse ctx. Schema tag must be `seb-ctx-v1`, field count exact -> else refuse ("unrecognized context").
4. **Positional cross-check.** The *expected* context is computed by the restore-planning caller from the slot the file occupies under the **effective `SharePath`** (`Read-SebRestoreContext`, overridable by `-SharePath` — this is how `-FetchOffsite` restores a re-rooted layout), **not** by re-parsing arbitrary path depth. A file resolves to a slot when it sits at `<SharePath>\<H>\<I>\<DB>\<KIND>\<FILENAME>` with `<KIND>` in `{hourly,daily,diff,log}`; the caller passes `{H, I, DB, plainName}` down to the verify.
   - **Resolves to a slot:** require `ctx.host == H`, `ctx.instance == I`, `ctx.db == DB`, and `ctx.plainBackupName == (FILENAME with a trailing .enc then a trailing .zip stripped)`. Any mismatch -> refuse, naming where the file *claims* to belong vs. where it sits.
   - **Does not resolve** (a lone `-RestoreFrom <path>` not under the effective `SharePath`, or no `SharePath` at all): the caller passes no slot; the verify skips the H/I/DB comparison, still requires `ctx.plainBackupName == stripped filename`, and **logs a WARN** "positional binding not verified — file is not under a share layout". (Hand-carried restores are an operator action outside the share-write threat model.) The discriminator is anchoring under `SharePath` + a valid `<KIND>` segment — deliberately **not** the bare positional parent-walk `Get-SebRestoreList` uses (`:4806`), which would false-refuse a hand-carried file in any deep directory.
5. **Sidecar cross-check:** if `ctx.sidecar != '-'`, read the sidecar beside the source (`Get-SebSidecarName $Source`), SHA-256 its bytes, require equality; a missing or altered sidecar -> refuse. If `ctx.sidecar == '-'`, no sidecar is expected.
6. Decrypt (unchanged).

The expected context is derived from the **file's own path**, which the share-write attacker controls; the ctx it is compared against is **authenticated** (inside the MAC) and the attacker cannot forge it without the DEK. So the attacker can only change the path side of the comparison, which is exactly what relocation/substitution/rename do — all now fail closed.

### 5.3 Encrypt side (binding the context)

`Get-SebPublishSet` is reordered so the sidecar exists before encryption, so its hash can be bound:
1. `facts = HeaderReader(plainStaged)` (unchanged, still read from the plain file before zipping).
2. Build the sidecar **bytes** once: `sidecarBytes = ASCII(Get-SebSidecarJson facts)`.
3. `sidecarHash = SHA256_hex(sidecarBytes)`.
4. If compressing: zip (unchanged).
5. If encrypting: build `ctx` from `{safeHost, safeInstance, safeDb, plainBackupName, sidecarHash}` and call `Protect-SebFile -Source <src> -Destination <enc> -Key <DEK> -Context <ctxBytes>`.
6. Write the sidecar beside the final file **byte-for-byte** (`[IO.File]::WriteAllBytes($metaPath, $sidecarBytes)`, not `Set-Content`, so the hashed bytes and the on-disk bytes are identical — no trailing-newline ambiguity). The planner's `Get-Content -Raw` + `ConvertFrom-Json` reads it unchanged.

`Protect-SebFile` gains `-Context [byte[]]` and always writes `SEBENC02` (with ctx; empty ctx is still a valid v2 — but production always supplies one). Host/instance/db/plainBackupName are threaded in from the caller (the pass already knows them) rather than re-parsed.

`Get-SebEncryptedKeyId` (`:823`) recognizes both magics (`SEBENC01`/`SEBENC02`); the keyId offset is identical in both.

### 5.4 Downgrade refusal policy (refuse + flag)

**"Established"** for an instance == `EncryptBackups` is `On` **or** `ActiveKeyId` is present. (On a rebuilt DR host, `-ImportEncryptionKey` sets `ActiveKeyId`, so the policy is active there too. An instance that never enabled encryption is not established and sees no behavior change.)

**Source of truth, including unelevated.** The downgrade attack (drop a plain `.bak`, restore it) needs no keyring, so it can run **unelevated** — where the admin-locked `config.json` is unreadable. But `EncryptBackups` and `ActiveKeyId` are already in `$script:SebShowKeys` (`:200`), so `Write-SebPublicSummary` already copies them into **`public.json`** — a **local** file, `Users`-read but SYSTEM/Administrators-write (`:1713`), **not** on the attacker-writable share. The established check reads them through `Read-SebRestoreContext` (`:4744`), which today surfaces only `DataSource`/`SharePath` (`:4756`) and must be extended to surface these two. A share-write attacker cannot forge or clear `public.json`; an attacker with local admin already holds the keyring and is outside the threat model. To avoid a stale marker, `-SetupEncryption`/`-RotateKey`/`-ImportEncryptionKey` must call `Write-SebPublicSummary` so `public.json` reflects the new state immediately, not only after the next pass. Before any `-Setup` there is no `public.json`, and restore already refuses with "no configuration found".

**Enforced at both gates (defense in depth):**
- **Restore planning only** — `Get-SebPointCatalogue` (`:5033`) and `Get-SebRestoreCatalogue` (`:4794`): when the instance is established, a non-`.enc` file is **excluded from the restore set** unless the allow-flag is set. Logged. This exclusion lives in the restore-planning callers (an opt-in parameter), **not** in the shared `Get-SebFolderFacts` (`:3020`): that primitive also feeds retention (`:3758`), scheduling (`:3661`) and `-Status` (`:5697`), which must keep seeing every file so legacy plain backups are still counted, still pruned, and still age out as §8 promises.
- `Resolve-SebRestoreSource` (`:2964`): when the instance is established and the source is non-`.enc`, **refuse** with a clear message unless the allow-flag is set.

**Escape hatch:** engine parameter `-AllowUnencryptedSource` (switch) relaxes **both** gates for that invocation, logging a WARN naming each unencrypted file admitted. The flag does **not** disable the v2 ctx cross-check on `.enc` files. WPF restore detects an unencrypted source for an established instance and shows an explicit modal: "This backup is not encrypted and cannot be verified. Restore anyway?" — only on confirm does it pass the flag through.

This is the one **accepted behavior change**: after upgrade, restoring a *pre-encryption* plaintext backup on an established instance requires the flag / confirmation. Those backups age out through retention; see rollout (§8).

**Signatures touched (indicative):** `Resolve-SebRestoreSource` and `Get-SebRestoreSource` gain the established-flag + allow-flag context; the restore modes (`-RestoreRun`, `-RestoreToPoint`, `-RestoreInspect`, `-RestoreVerify`, `-TestRestore`) pass `-AllowUnencryptedSource` through; the catalogue admission learns whether the instance is established.

### 5.5 Backward-compatibility matrix

| Artifact | After this ships |
|---|---|
| Existing `SEBENC01` `.enc` on the share | Restores unchanged (content+keyId verified; no ctx cross-check, no sidecar auth). Still "encrypted", so refuse+flag does not block it. |
| New `SEBENC02` `.enc` | Full ctx + sidecar cross-check. |
| Existing plaintext/`.zip` backups, pre-encryption, on an established instance | **Blocked by default**; restored with `-AllowUnencryptedSource` / WPF confirm. Age out via retention. |
| Backups on a never-encrypted instance | No change. |
| Existing escrow `Version = 1` | Opens with as-typed passphrase (no NFC); `Iterations` now ceiling-checked (600000 is under the max). |
| New escrow `Version = 2` | NFC-normalized passphrase; bounds-checked iterations. |
| Existing keyring / config / credential seal | Unchanged (credential seal uses `Protect-SebBytes`, which does not use the 4.7.2-only ctors). |

## 6. Smaller items

### 6.1 SecureString BSTR frees
`[Marshal]::PtrToStringAuto([Marshal]::SecureStringToBSTR($x))` leaks the BSTR (never `ZeroFreeBSTR`'d) at `:6216`, `:6217`, `:6266` (encryption CLI) and the same pattern at `:6122` (offsite secret) and `:6361`. `Protect-SebSecureString` (`:700`-`:712`) already does it correctly — mirror it.
- Introduce one private helper that captures the BSTR pointer, builds the managed string, and `ZeroFreeBSTR`s in `finally`; use it at all five sites.
- **Honest caveat (documented in code):** PBKDF2's in-box ctor takes a `string`, so the passphrase still materializes as an immutable managed string that cannot be zeroed. Freeing the BSTR removes the unmanaged copy; the managed residue is inherent to using .NET's in-box PBKDF2 and is accepted, not hidden.
- The `:6122`/`:6361` fixes are non-encryption; they land as a separate, clearly-labeled commit on the same branch.

### 6.2 Escrow `Iterations` bounds
`Open-SebEscrow` passes `[int]$Escrow.Iterations` straight into `Rfc2898DeriveBytes`. A tampered `2^31-1` burns ~hours of CPU. **Bounds-check on read and reject-fast, CEILING ONLY:** reject `Iterations > 10000000`, throwing "escrow iteration count N is outside the accepted range (max 10000000) - it may be corrupt or tampered". **No floor** (revised from an earlier `100000 <= Iterations` draft; recorded as a ruling in the SDD ledger): the existing suite mints a 2000-round escrow, and a low count is the operator's own weak choice - an attacker cannot forge a valid low-iteration escrow without the DEK. `New-SebEscrow` default stays 600000. Tampering `Iterations` was only ever a DoS (a wrong KEK fails the HMAC; the `KeyId` check already stops a key-swap), so reject-fast is the whole fix.

### 6.3 Escrow local ACL
The escrow is written to the config dir without `Set-SebSecretAcl` at `:6229` (setup) and copied without it at `:6280` (import) — unlike the keyring/key/cred which all get it. Add `Set-SebSecretAcl` after both writes.
- **Honest caveat:** the escrow is *designed* to sit on the share readable at passphrase strength (that is the recovery model). Tightening the **local** copy is least-privilege / consistency with the keyring, not new secrecy. The share copy (`Sync-SebEscrowToShare`) is intentionally share-readable and is **not** re-ACL'd.

### 6.4 .NET preflight
No `Release`-key check exists; `Initialize-SebModulePath` only checks `PSEdition`. Add `Assert-SebDotNet` reading `HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full` `Release` (DWORD), requiring `>= 461808` (4.7.2). On shortfall, throw a clear message naming the found value (or absence) and the requirement.
- **Call sites (fail before any key work):** top of `-SetupEncryption`, `-RotateKey`, `-ImportEncryptionKey`; and before the first decrypt in the restore path when a `.enc` is encountered; and in the pass when `EncryptBackups` is on. Gated to encryption-touching work so a non-encryption user on an older 4.x is unaffected (the base tool is still 4.x).
- The registry reader is injectable (a scriptblock defaulting to the real read) so the check is unit-testable.
- README (`:310`) updated: base tool 4.x; **encryption requires .NET Framework 4.7.2+**.

### 6.5 Recovery key — out of band, never in the temp log
Today the elevated `-SetupEncryption` prints the recovery key to stdout and into the JSON result (`:6239`, `:6245`); the elevated job's stdout is the `--live` file `%TEMP%\seb-job-<guid>.log` ([`Elevate.cs:28`](../../wpf/Elevate.cs)). The WPF filters the key out of the *displayed* pane ([`EncryptionWindow.cs:232`](../../wpf/EncryptionWindow.cs)) but the plaintext key is on disk until a clean `[EXIT]`/timeout delete — it persists if the UI crashes.
- Engine: new `-RecoveryKeyOutFile <path>`. When given, `-SetupEncryption`/`-RotateKey` writes the recovery key into a **DPAPI-CurrentUser-protected** file at that path and does **not** print it to stdout/JSON. When not given (console operator), behavior is unchanged (printed to the console — which is the operator's terminal, not the temp log).
- WPF: the EncryptionWindow generates a recovery-out path, passes `--recovery-out <path>` alongside `--setup-encryption`; `App.cs` threads it into `-SetupEncryption ... -RecoveryKeyOutFile <path>` (and the rotate path). After the job, the UI reads the DPAPI blob, decrypts (CurrentUser — same user across the UAC boundary), shows it once in the panel, and deletes the file. The live-log key filtering stays as belt-and-braces (the key no longer reaches the log at all).
- Blob format (both sides must agree): `[ProtectedData.Protect(UTF8(JSON {"RecoveryKey":"..."}), null, CurrentUser)]` base64 to the file. PS writes it (new small writer mirroring the inbound `Read-SebAlertSecretsFile` scope); C# reads it (new reader in `AlertsWindow`/`Engine`). DPAPI CurrentUser keys off the user SID, not integrity level, so an elevated writer and a non-elevated reader as the same user interoperate (the inbound secrets path already relies on this, in reverse).

### 6.6 Passphrase strength (moderate)
Rewrite `Test-SebPassphrase` (`:929`). Keep the `>= 12` floor and add, NIST-800-63B-flavored (screen weak, don't mandate composition):
- Reject fewer than **6 distinct characters** (kills `aaaaaaaaaaaa`).
- Reject a single repeated character and straight ascending/descending runs covering the whole string (`123456789012`, `abcdefghijkl`).
- Reject a case-insensitive match (after trimming leading/trailing digits and common symbol substitutions) to a small embedded blocklist of common bases: `password`, `passw0rd`, `qwerty`, `letmein`, `admin`, `welcome`, `iloveyou`, `changeme`, `123456`, `abc123`, and the obvious contextual terms `sqlserver`, `sqlexpress`, `backup`, `database`.
- Reject if the host name or instance name (from env/config) appears as a dominant substring.
- No class-composition mandate (they backfire into `Password1!`). `Password1234` is caught by the blocklist (`password` base) + digit-run screen.
- Actionable error messages per rule. Only new `-SetupEncryption`/`-RotateKey` are affected; existing escrows are untouched. WPF hint text ("12 or more characters", `EncryptionWindow.cs:106`) updated to reflect the stronger guidance; an optional client-side mirror for instant feedback is a builder nicety (engine remains the authority).

### 6.7 Unicode NFC normalization (escrow v2)
`Get-SebPassphraseKek` (`:916`) derives straight from the typed string. NFC vs NFD forms of the same visible passphrase derive different KEKs. Normalize to NFC **before** PBKDF2, **gated on escrow `Version`**:
- `New-SebEscrow` writes `Version = 2` and normalizes the passphrase to `FormC` before deriving.
- `Open-SebEscrow` normalizes to `FormC` when `Version >= 2`; for `Version == 1` it uses the as-typed bytes (so every existing escrow still opens).
- Mechanism: `Get-SebPassphraseKek` gains a `[bool]$NormalizeNfc` parameter; `New-SebEscrow` passes `$true`, `Open-SebEscrow` passes `($Version -ge 2)`. The recovery-key path is bytes, unaffected.

## 7. Testing

**Unit (`test/sqlexpress-backup.test.ps1`)**
- v2 round-trip: encrypt with ctx + sidecar hash -> decrypt verifies ctx and sidecar and returns identical plaintext (incl. multi-chunk and empty file).
- v1 back-compat: a hand-built `SEBENC01` file still decrypts.
- Relocation refused: encrypt for `dbA`, present under `dbB`'s path -> refuse. Same for host/instance mismatch.
- Rename refused: change the stamp/extension in the filename -> `plainBackupName` mismatch -> refuse.
- Sidecar tamper refused: flip a byte in the sidecar -> refuse; remove the sidecar when `ctx.sidecar != '-'` -> refuse.
- Lone-file fallback: v2 `.enc` outside a share layout -> positional check skipped with a WARN, still decrypts when the name + sidecar match.
- Policy: established instance + bare `.bak` -> refused by both gates; with `-AllowUnencryptedSource` -> admitted + WARN. Never-established instance -> admitted, no flag.
- Iterations: escrow with `Iterations` `2^31-1` -> rejected fast (over ceiling); 2000 and 600000 -> open (no floor).
- Passphrase: `aaaaaaaaaaaa`, `Password1234`, host/instance name, a straight run -> rejected; a normal strong passphrase -> accepted.
- NFC: an NFD vs NFC form opens the same `Version = 2` escrow identically; a `Version = 1` escrow opens with as-typed bytes (NFD form that opened before still opens).
- `.NET` preflight: injected low `Release` -> throws naming the shortfall; `>= 461808` -> passes.
- Escrow ACL: `Set-SebSecretAcl` invoked on the local escrow path after setup and import (assert via an injectable/spy or an integration check).

**Live (`test/live-encrypt.ps1`, extend)**
- Full encrypted set writes `SEBENC02` + byte-exact sidecars; no plaintext backup on the share.
- Relocate one `.enc` across db folders -> restore refuses; tamper a sidecar -> refuses.
- A pre-encryption plain backup -> refused without the flag, restored with it.
- Rebuild host -> `-ImportEncryptionKey` by passphrase, and separately by recovery key -> restore works.
- Recovery key is delivered via the DPAPI out-file and never appears in `%TEMP%\seb-job-*.log`.

**WPF (`test/backup-app.test.ps1` + build)**
- App still builds under csc.exe (C# 5).
- Unencrypted-source restore shows the confirmation modal; recovery key flows through the DPAPI out-file and is shown once.

## 8. Rollout / release notes

- **One behavior change to announce:** on an instance with encryption enabled, restoring a *pre-encryption* plaintext/`.zip` backup now requires `-AllowUnencryptedSource` (engine) or the WPF "restore anyway?" confirmation. Encrypted backups, and backups on never-encrypted instances, are unaffected. Rationale: a share-write attacker could otherwise substitute an unencrypted backup. These legacy plain backups age out through retention.
- New encrypted backups are `SEBENC02`; old `SEBENC01` backups keep restoring, so a mixed share is fine during the transition.
- Escrows created from now on are `Version = 2` (NFC); old `Version = 1` escrows keep opening. No re-escrow needed.
- Encryption now explicitly requires .NET Framework 4.7.2+; the preflight states this before any key work.

## 9. Left to the builder

- Final contents of the passphrase blocklist (§6.6 gives a starter set; extend conservatively to avoid false rejects).
- Exact new/changed signatures and parameter threading for: `Protect-SebFile -Context`; the ctx build + canonical encoder/parser helpers; the caller-computed expected-context (from the `SharePath`-anchored slot) passed into the verify, replacing any helper that re-parses arbitrary path depth; `Resolve-SebRestoreSource`/`Get-SebRestoreSource`/restore-mode `-AllowUnencryptedSource` plumbing; the restore-planning-only established gate (opt-in parameter on `Get-SebPointCatalogue`/`Get-SebRestoreCatalogue`, never on `Get-SebFolderFacts`); surfacing `EncryptBackups`/`ActiveKeyId` in `Read-SebRestoreContext` and the `Write-SebPublicSummary` refresh in `-SetupEncryption`/`-RotateKey`/`-ImportEncryptionKey`; `Get-SebPublishSet` host/instance/db/plainBackupName inputs and the sidecar-first reorder; `-RecoveryKeyOutFile` + its DPAPI blob writer/reader; `Assert-SebDotNet` and its call sites; `Get-SebPassphraseKek -NormalizeNfc` + `Open-SebEscrow` version gating.
- Precise WPF wiring of `--recovery-out` and the unencrypted-source confirmation (mirror the existing DPAPI-CurrentUser hand-off and modal patterns).
- Whether to split the smaller items into their own plan tasks or fold each into the main-item task that touches the same function (a `writing-plans` concern).
