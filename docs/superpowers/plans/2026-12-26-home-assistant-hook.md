# Home Assistant Notification Hook Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ship a plugin hook that sends a Home Assistant notification (message
of at most 100 characters) whenever the main Copilot agent finishes a turn or
asks a question, without delaying VS Code.

**Architecture:** `hooks.json` runs a small PowerShell launcher on `agentStop`
and on `preToolUse` for `ask_user`. The launcher classifies the event, writes
a payload file, starts a worker through `Win32_Process.Create` (outside VS
Code's process tree), and exits silently. The worker picks the text,
summarizes text longer than 100 characters through Home Assistant's
`ai_task.generate_data`, and calls the notify and logbook services.

**Tech Stack:** Windows PowerShell 5.1 scripts, Win32 Credential Manager via
`Add-Type` P/Invoke, Home Assistant REST API, Pester 5 tests.

**Spec:** [2026-12-26-home-assistant-hook-design.md](../specs/2026-12-26-home-assistant-hook-design.md)

## Global Constraints

- Scripts run under Windows PowerShell 5.1 (`powershell.exe`): no `??`, no
  ternary operator, no PowerShell 7-only cmdlets or parameters.
- Script and test files contain ASCII only. Write the em dash in titles as
  `[char]0x2014`.
- Notification `message` is at most 100 characters.
- Summaries use `ai_task.generate_data` with entity `HA_SUMMARY_ENTITY`,
  default `ai_task.google_ai_task`, with a 5 s timeout. Text of up to
  100 characters is never sent to the summarizer.
- Every Home Assistant call uses a 5 s timeout.
- Notify only for main-agent turn ends and main-agent `ask_user` calls; never
  for subagents.
- The launcher writes nothing to stdout and always exits 0.
- Never log or print the token or reply text. The log is
  `%LOCALAPPDATA%\copilot-customizations\ha-notify.log`.
- Credential Manager entry: generic, `target=HomeAssistant`,
  `user=agent-hook`, Unicode blob.
- Environment variables: `HA_URL` (default `http://homeassistant.local:8123`),
  `HA_NOTIFY_SERVICE` (default `notify/notify`), `HA_SUMMARY_ENTITY`. The
  worker is started by WMI, so it sees only user-level environment variables
  (set with `setx` or System Properties), not variables set in VS Code.

## File Structure

```text
com.github.copilot/hooks/
  hooks.json                         # registers agentStop + preToolUse(ask_user)
  scripts/
    ha-credential.ps1                # Get-HaToken / Set-HaToken (Credential Manager)
    notify-home-assistant.ps1        # launcher: classify, write payload, spawn worker
    notify-home-assistant-worker.ps1 # select text, fit message, call HA
    set-ha-token.ps1                 # interactive token setup
tests/
  notify-home-assistant.Tests.ps1    # Pester 5 tests for launcher + worker logic
README.md                            # add Hooks section
plugin.json                          # description mentions hooks
```

`ha-credential.ps1` is an addition to the spec layout so that the worker and
`set-ha-token.ps1` share one P/Invoke definition instead of duplicating it.

---

### Task 1: Credential helper and token setup script

**Files:**
- Create: `com.github.copilot/hooks/scripts/ha-credential.ps1`
- Create: `com.github.copilot/hooks/scripts/set-ha-token.ps1`

**Interfaces:**
- Produces: `Get-HaToken [-Target <string>] -> string or $null` and
  `Set-HaToken -Token <securestring> [-Target <string>] -> void` (throws on
  failure). Default `-Target` is `HomeAssistant`. Load with
  `. (Join-Path $PSScriptRoot 'ha-credential.ps1')`.

These functions only wrap Win32 APIs, so they are verified with a round trip
against a throwaway Credential Manager entry instead of unit tests.

- [x] **Step 1: Create `ha-credential.ps1`**

```powershell
# Reads and writes the Home Assistant token in Windows Credential Manager
# (generic credential, user agent-hook, Unicode blob).

function Initialize-HaCredentialApi {
    if (([System.Management.Automation.PSTypeName]'HaCredApi').Type) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HaCredApi {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CREDENTIAL {
        public uint Flags; public uint Type; public string TargetName; public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize; public IntPtr CredentialBlob;
        public uint Persist; public uint AttributeCount; public IntPtr Attributes;
        public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CredRead(string target, uint type, uint flags, out IntPtr credentialPtr);
    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CredWrite(ref CREDENTIAL credential, uint flags);
    [DllImport("advapi32.dll", EntryPoint = "CredFree")]
    public static extern void CredFree(IntPtr cred);
}
'@
}

function Get-HaToken {
    param([string]$Target = 'HomeAssistant')
    try {
        Initialize-HaCredentialApi
        $ptr = [IntPtr]::Zero
        if (-not [HaCredApi]::CredRead($Target, 1, 0, [ref]$ptr)) { return $null }
        try {
            $cred = [System.Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type][HaCredApi+CREDENTIAL])
            if ($cred.CredentialBlobSize -eq 0) { return $null }
            $bytes = New-Object byte[] $cred.CredentialBlobSize
            [System.Runtime.InteropServices.Marshal]::Copy($cred.CredentialBlob, $bytes, 0, $cred.CredentialBlobSize)
            return [System.Text.Encoding]::Unicode.GetString($bytes)
        } finally { [HaCredApi]::CredFree($ptr) }
    } catch { return $null }
}

function Set-HaToken {
    param(
        [Parameter(Mandatory = $true)][securestring]$Token,
        [string]$Target = 'HomeAssistant'
    )
    Initialize-HaCredentialApi
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Token)
    $blob = [IntPtr]::Zero
    $bytes = $null
    try {
        $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        $bytes = [System.Text.Encoding]::Unicode.GetBytes($plain)
        $blob = [System.Runtime.InteropServices.Marshal]::AllocHGlobal($bytes.Length)
        [System.Runtime.InteropServices.Marshal]::Copy($bytes, 0, $blob, $bytes.Length)
        $cred = New-Object HaCredApi+CREDENTIAL
        $cred.Type = 1                 # CRED_TYPE_GENERIC
        $cred.TargetName = $Target
        $cred.UserName = 'agent-hook'
        $cred.CredentialBlobSize = [uint32]$bytes.Length
        $cred.CredentialBlob = $blob
        $cred.Persist = 2              # CRED_PERSIST_LOCAL_MACHINE
        if (-not [HaCredApi]::CredWrite([ref]$cred, 0)) {
            throw "CredWrite failed with Win32 error $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())."
        }
    } finally {
        if ($blob -ne [IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::Copy((New-Object byte[] $bytes.Length), 0, $blob, $bytes.Length)
            [System.Runtime.InteropServices.Marshal]::FreeHGlobal($blob)
        }
        if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}
```

- [x] **Step 2: Create `set-ha-token.ps1`**

```powershell
# Stores a Home Assistant long-lived access token in Windows Credential
# Manager (target HomeAssistant) for the notification hook.
. (Join-Path $PSScriptRoot 'ha-credential.ps1')

$token = Read-Host -AsSecureString -Prompt 'Home Assistant long-lived access token'
if ($token.Length -eq 0) {
    Write-Error 'No token entered; nothing stored.'
    exit 1
}
Set-HaToken -Token $token
Write-Host 'Stored the Home Assistant token in Credential Manager (target HomeAssistant).'
```

- [x] **Step 3: Verify a round trip against a throwaway entry**

Run from the repository root:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command ". .\com.github.copilot\hooks\scripts\ha-credential.ps1; Set-HaToken -Token (ConvertTo-SecureString 'plan-test-value' -AsPlainText -Force) -Target 'HomeAssistant-plan-test'; (Get-HaToken -Target 'HomeAssistant-plan-test') -eq 'plan-test-value'; cmdkey /delete:HomeAssistant-plan-test | Out-Null; [bool](Get-HaToken)"
```

Expected output: `True` then `True`. The second line confirms that the
existing `HomeAssistant` entry is readable; it does not print the token.

- [x] **Step 4: Commit**

```powershell
git add com.github.copilot/hooks/scripts/ha-credential.ps1 com.github.copilot/hooks/scripts/set-ha-token.ps1
git commit -m "Add Home Assistant token helpers" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

---

### Task 2: Launcher event classification and hand-off

**Files:**
- Create: `tests/notify-home-assistant.Tests.ps1`
- Create: `com.github.copilot/hooks/scripts/notify-home-assistant.ps1`

**Interfaces:**
- Produces: `Get-NotificationRequest -HookInput <object> -NowMs <long>` that
  returns `$null` or a `[pscustomobject]` with `kind` (`turn_end` or
  `question`), `sessionId`, `cwd`, `transcriptPath` (`$null` for questions),
  `hookTimestamp` (Unix ms, `[long]`), and `question` (`$null` for turn ends).
  The payload file written by the launcher is this object as JSON.
- Produces: the launcher starts
  `notify-home-assistant-worker.ps1 -PayloadPath <file>` from the same folder
  (created in Task 3).

- [x] **Step 1: Install Pester 5 for Windows PowerShell if missing**

Run:

```powershell
powershell -NoProfile -Command "if (-not (Get-Module -ListAvailable Pester | Where-Object { $_.Version -ge [version]'5.5.0' })) { Install-PackageProvider NuGet -MinimumVersion 2.8.5.201 -Scope CurrentUser -Force | Out-Null; Install-Module Pester -MinimumVersion 5.5.0 -Scope CurrentUser -Force -SkipPublisherCheck }; (Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1).Version.ToString()"
```

Expected: a version of `5.5.0` or later.

- [x] **Step 2: Write the failing classification tests**

Create `tests/notify-home-assistant.Tests.ps1`:

```powershell
BeforeAll {
    $scripts = Join-Path $PSScriptRoot '..\com.github.copilot\hooks\scripts'
    . (Join-Path $scripts 'notify-home-assistant.ps1')
}

Describe 'Get-NotificationRequest' {
    BeforeAll {
        $transcript = 'C:\Users\u\.copilot\session-state\abc\events.jsonl'
    }

    It 'turns a main-agent agentStop into turn_end' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; transcriptPath = $transcript; stopReason = 'end_turn'
            stop_hook_active = $false; timestamp = 1000; cwd = 'C:\p\repo'
        }
        $r = Get-NotificationRequest -HookInput $hookInput -NowMs 5
        $r.kind | Should -Be 'turn_end'
        $r.hookTimestamp | Should -Be 1000
        $r.transcriptPath | Should -Be $transcript
        $r.cwd | Should -Be 'C:\p\repo'
    }

    It 'skips subagent agentStop' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; transcriptPath = $transcript; stopReason = 'end_turn'
            stop_hook_active = $false; timestamp = 1000; cwd = 'C:\p\repo'
            agentId = 'sub1'; agentType = 'explore'; parentAgentId = 'abc'
        }
        Get-NotificationRequest -HookInput $hookInput -NowMs 5 | Should -BeNullOrEmpty
    }

    It 'skips agentStop whose transcript belongs to another session' {
        $hookInput = [pscustomobject]@{
            sessionId = 'other'; transcriptPath = $transcript; stopReason = 'end_turn'
            stop_hook_active = $false; timestamp = 1000; cwd = 'C:\p\repo'
        }
        Get-NotificationRequest -HookInput $hookInput -NowMs 5 | Should -BeNullOrEmpty
    }

    It 'skips continuation stops' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; transcriptPath = $transcript; stopReason = 'end_turn'
            stop_hook_active = $true; timestamp = 1000; cwd = 'C:\p\repo'
        }
        Get-NotificationRequest -HookInput $hookInput -NowMs 5 | Should -BeNullOrEmpty
    }

    It 'skips preToolUse without ask_user' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; cwd = 'C:\p\repo'
            toolCalls = @([pscustomobject]@{ id = '1'; name = 'view'; args = [pscustomobject]@{ path = 'x' } })
        }
        Get-NotificationRequest -HookInput $hookInput -NowMs 5 | Should -BeNullOrEmpty
    }

    It 'turns a main-agent ask_user into question stamped with the current time' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; cwd = 'C:\p\repo'
            toolCalls = @(
                [pscustomobject]@{ id = '1'; name = 'sql'; args = [pscustomobject]@{ query = 'x' } },
                [pscustomobject]@{ id = '2'; name = 'ask_user'; args = [pscustomobject]@{ message = 'Pick one?' } }
            )
        }
        $r = Get-NotificationRequest -HookInput $hookInput -NowMs 5
        $r.kind | Should -Be 'question'
        $r.question | Should -Be 'Pick one?'
        $r.hookTimestamp | Should -Be 5
    }
}
```

- [x] **Step 3: Run the tests to verify they fail**

Run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.5.0; Invoke-Pester -Path tests -Output Detailed"
```

Expected: FAIL. The script file does not exist yet, so `BeforeAll` fails.

- [x] **Step 4: Implement the launcher**

Create `com.github.copilot/hooks/scripts/notify-home-assistant.ps1`:

```powershell
# Copilot hook launcher for Home Assistant notifications.
# Runs on agentStop and on preToolUse for ask_user. Classifies the event,
# hands the work to a detached worker, and exits without writing to stdout so
# it never influences tool approval or forces a turn to continue.

function Get-HookField {
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $property = $Object.PSObject.Properties[$name]
        if ($property -and $null -ne $property.Value -and "$($property.Value)" -ne '') { return $property.Value }
    }
    return $null
}

function Get-NotificationRequest {
    param($HookInput, [long]$NowMs)
    if ($null -eq $HookInput) { return $null }
    if (Get-HookField $HookInput @('agentId', 'agent_id', 'parentAgentId', 'parent_agent_id', 'agentType', 'agent_type')) { return $null }

    $sessionId = [string](Get-HookField $HookInput @('sessionId', 'session_id'))
    if (-not $sessionId) { return $null }
    $cwd = [string](Get-HookField $HookInput @('cwd'))
    $timestamp = Get-HookField $HookInput @('timestamp')
    $hookTimestamp = $NowMs
    if ($timestamp -is [int] -or $timestamp -is [long] -or $timestamp -is [double] -or $timestamp -is [decimal]) {
        $hookTimestamp = [long]$timestamp
    }

    if (Get-HookField $HookInput @('stopReason', 'stop_reason')) {
        if ((Get-HookField $HookInput @('stop_hook_active', 'stopHookActive')) -eq $true) { return $null }
        $transcriptPath = [string](Get-HookField $HookInput @('transcriptPath', 'transcript_path'))
        if (-not $transcriptPath) { return $null }
        # Only the main session's transcript lives in a folder named after its id.
        if ((Split-Path -Leaf (Split-Path -Parent $transcriptPath)) -ne $sessionId) { return $null }
        return [pscustomobject]@{
            kind = 'turn_end'; sessionId = $sessionId; cwd = $cwd
            transcriptPath = $transcriptPath; hookTimestamp = $hookTimestamp; question = $null
        }
    }

    foreach ($call in @(Get-HookField $HookInput @('toolCalls'))) {
        if ($null -eq $call -or $call.name -ne 'ask_user') { continue }
        return [pscustomobject]@{
            kind = 'question'; sessionId = $sessionId; cwd = $cwd
            transcriptPath = $null; hookTimestamp = $hookTimestamp; question = [string]$call.args.message
        }
    }
    return $null
}

function Invoke-Launcher {
    if (-not [Console]::IsInputRedirected) { return }
    [Console]::InputEncoding = [System.Text.Encoding]::UTF8
    $raw = [Console]::In.ReadToEnd()
    if (-not $raw) { return }
    try { $hookInput = $raw | ConvertFrom-Json -ErrorAction Stop } catch { return }

    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $request = Get-NotificationRequest -HookInput $hookInput -NowMs $nowMs
    if (-not $request) { return }

    $payloadDir = Join-Path $env:LOCALAPPDATA 'copilot-customizations\ha-notify'
    New-Item -ItemType Directory -Force -Path $payloadDir | Out-Null
    $payloadPath = Join-Path $payloadDir ('{0}.json' -f [guid]::NewGuid())
    [System.IO.File]::WriteAllText($payloadPath, ($request | ConvertTo-Json -Compress), [System.Text.Encoding]::UTF8)

    $worker = Join-Path $PSScriptRoot 'notify-home-assistant-worker.ps1'
    $commandLine = 'powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -PayloadPath "{1}"' -f $worker, $payloadPath
    # WMI creates the worker outside the hook host's process tree, so closing
    # VS Code does not terminate it. ShowWindow 0 keeps it from flashing.
    $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
        CommandLine = $commandLine; ProcessStartupInformation = $startup
    }
    if ($result.ReturnValue -ne 0) { Remove-Item -LiteralPath $payloadPath -Force -ErrorAction SilentlyContinue }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-Launcher } catch {}
    exit 0
}
```

- [x] **Step 5: Run the tests to verify they pass**

Run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.5.0; Invoke-Pester -Path tests -Output Detailed"
```

Expected: PASS, 6 tests.

- [x] **Step 6: Verify that the launcher ignores other tools quickly and silently**

Run from the repository root:

```powershell
$before = @(Get-ChildItem "$env:LOCALAPPDATA\copilot-customizations\ha-notify" -Filter *.json -ErrorAction SilentlyContinue).Count
$sw = [Diagnostics.Stopwatch]::StartNew(); $out = '{"sessionId":"abc","cwd":"C:\\p","toolCalls":[{"id":"1","name":"view","args":{"path":"x"}}]}' | powershell -NoProfile -ExecutionPolicy Bypass -File .\com.github.copilot\hooks\scripts\notify-home-assistant.ps1; "exit=$LASTEXITCODE output=[$out] ms=$($sw.ElapsedMilliseconds)"
$after = @(Get-ChildItem "$env:LOCALAPPDATA\copilot-customizations\ha-notify" -Filter *.json -ErrorAction SilentlyContinue).Count
"new payload files: $($after - $before)"
```

Expected: `exit=0 output=[]`, a time under 500 ms, and
`new payload files: 0`.

- [x] **Step 7: Commit**

```powershell
git add tests/notify-home-assistant.Tests.ps1 com.github.copilot/hooks/scripts/notify-home-assistant.ps1
git commit -m "Add Home Assistant notification hook launcher" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

---

### Task 3: Worker text selection, message fitting, and delivery

**Files:**
- Modify: `tests/notify-home-assistant.Tests.ps1`
- Create: `com.github.copilot/hooks/scripts/notify-home-assistant-worker.ps1`

**Interfaces:**
- Consumes: the payload JSON from Task 2 (`kind`, `sessionId`, `cwd`,
  `transcriptPath`, `hookTimestamp`, `question`); `Get-HaToken` from Task 1.
- Produces: `Format-NotificationBody -Text <string> -Summarize <scriptblock>
  [-Max <int>] -> string` (at most `-Max` characters, default 100; the
  scriptblock takes the text and returns a summary, returns `$null`, or
  throws); `Get-LastAssistantReply -TranscriptPath <string> -BeforeMs <long>
  -> string or $null`; the script entry point `-PayloadPath <string>`.

- [x] **Step 1: Add the failing worker tests**

In `tests/notify-home-assistant.Tests.ps1`, add this line inside the
top-level `BeforeAll`, after the launcher dot-source:

```powershell
    . (Join-Path $scripts 'notify-home-assistant-worker.ps1')
```

Append these blocks to the end of the file:

```powershell
Describe 'Format-NotificationBody' {
    It 'keeps text of up to 100 characters verbatim without summarizing' {
        $calls = New-Object System.Collections.ArrayList
        $r = Format-NotificationBody -Text 'Done.' -Summarize { param($t) [void]$calls.Add($t); 'unused' }
        $r | Should -Be 'Done.'
        $calls.Count | Should -Be 0
    }

    It 'summarizes longer text' {
        $long = ('word ' * 40).Trim()
        $calls = New-Object System.Collections.ArrayList
        $r = Format-NotificationBody -Text $long -Summarize { param($t) [void]$calls.Add($t); 'Short summary.' }
        $r | Should -Be 'Short summary.'
        $calls.Count | Should -Be 1
    }

    It 'cuts an over-long summary to 100 characters' {
        $long = ('word ' * 40).Trim()
        $r = Format-NotificationBody -Text $long -Summarize { param($t) 'b' * 150 }
        $r.Length | Should -Be 100
        $r | Should -BeLike '*...'
    }

    It 'falls back to truncating the text when the summarizer fails' {
        $long = ('word ' * 40).Trim()
        $r = Format-NotificationBody -Text $long -Summarize { param($t) throw 'boom' }
        $r.Length | Should -BeLessOrEqual 100
        $r | Should -BeLike 'word word*...'
    }
}

Describe 'Get-LastAssistantReply' {
    It 'returns the last main-agent reply written before the hook time' {
        $path = Join-Path $TestDrive 'events.jsonl'
        $lines = @(
            @{ type = 'assistant.message'; timestamp = '2026-12-26T10:00:00.000Z'; data = @{ content = 'Older reply.' } },
            @{ type = 'assistant.message'; timestamp = '2026-12-26T10:00:01.000Z'; data = @{ content = '' } },
            @{ type = 'assistant.message'; timestamp = '2026-12-26T10:00:02.000Z'; agentId = 'sub'; data = @{ content = 'Subagent reply.' } },
            @{ type = 'tool.execution_complete'; timestamp = '2026-12-26T10:00:03.000Z'; data = @{ toolCallId = 'x' } },
            @{ type = 'assistant.message'; timestamp = '2026-12-26T10:00:10.000Z'; data = @{ content = 'Newer turn reply.' } }
        ) | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 }
        Set-Content -LiteralPath $path -Value $lines -Encoding UTF8
        $before = [DateTimeOffset]::Parse('2026-12-26T10:00:05.000Z').ToUnixTimeMilliseconds()

        Get-LastAssistantReply -TranscriptPath $path -BeforeMs $before | Should -Be 'Older reply.'
    }
}
```

- [x] **Step 2: Run the tests to verify the new ones fail**

Run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.5.0; Invoke-Pester -Path tests -Output Detailed"
```

Expected: FAIL. The worker script does not exist yet, so `BeforeAll` fails.

- [x] **Step 3: Implement the worker**

Create `com.github.copilot/hooks/scripts/notify-home-assistant-worker.ps1`:

```powershell
# Detached worker for the Home Assistant notification hook. Started by
# notify-home-assistant.ps1 with a payload file; picks the text, fits it to
# 100 characters (summarizing through HA ai_task when longer), and sends the
# notification and logbook entry.
param([string]$PayloadPath)

. (Join-Path $PSScriptRoot 'ha-credential.ps1')

$script:LogPath = Join-Path $env:LOCALAPPDATA 'copilot-customizations\ha-notify.log'

function Write-WorkerLog {
    param([string]$Kind, [string]$Message)
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $script:LogPath) | Out-Null
        Add-Content -LiteralPath $script:LogPath -Value ('{0:o} [{1}] {2}' -f (Get-Date), $Kind, $Message) -Encoding UTF8
    } catch {}
}

function Limit-Text {
    param([string]$Text, [int]$Max = 100)
    $clean = ($Text -replace '\s+', ' ').Trim()
    if ($clean.Length -le $Max) { return $clean }
    return $clean.Substring(0, $Max - 3).TrimEnd() + '...'
}

function Format-NotificationBody {
    param([string]$Text, [scriptblock]$Summarize, [int]$Max = 100)
    $clean = ($Text -replace '\s+', ' ').Trim()
    if ($clean.Length -le $Max) { return $clean }
    $summary = $null
    try { $summary = & $Summarize $clean } catch { $summary = $null }
    $summary = ([string]$summary -replace '\s+', ' ').Trim().Trim([char[]]@('"', "'", '`'))
    if ($summary) { return Limit-Text $summary $Max }
    return Limit-Text $clean $Max
}

function ConvertTo-UnixMs {
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) { return ([DateTimeOffset]$Value.ToUniversalTime()).ToUnixTimeMilliseconds() }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $parsed.ToUnixTimeMilliseconds()
    }
    return $null
}

function Get-LastAssistantReply {
    param([string]$TranscriptPath, [long]$BeforeMs)
    if (-not $TranscriptPath -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) { return $null }
    $lines = @(Get-Content -LiteralPath $TranscriptPath -Tail 2000 -Encoding UTF8)
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = $lines[$i]
        if (-not $line -or $line.IndexOf('"assistant.message"') -lt 0) { continue }
        try { $entry = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($entry.type -ne 'assistant.message' -or $entry.agentId) { continue }
        $entryMs = ConvertTo-UnixMs $entry.timestamp
        if ($null -ne $entryMs -and $entryMs -gt $BeforeMs) { continue }
        $text = [string]$entry.data.content
        if ($text.Trim()) { return ($text -replace '\s+', ' ').Trim() }
    }
    return $null
}

function Invoke-HaService {
    param([string]$BaseUrl, [string]$Token, [string]$Path, [hashtable]$Body)
    $json = $Body | ConvertTo-Json -Depth 6 -Compress
    $response = Invoke-WebRequest -UseBasicParsing -Method Post `
        -Uri ('{0}/api/services/{1}' -f $BaseUrl.TrimEnd('/'), $Path) `
        -Headers @{ Authorization = "Bearer $Token" } `
        -ContentType 'application/json; charset=utf-8' `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($json)) `
        -TimeoutSec 5
    # Decode explicitly: Windows PowerShell assumes ISO-8859-1 when HA omits a charset.
    $text = [System.Text.Encoding]::UTF8.GetString($response.RawContentStream.ToArray())
    if ($text) { return $text | ConvertFrom-Json }
    return $null
}

function Invoke-HaSummary {
    param([string]$Text, [string]$BaseUrl, [string]$Token, [string]$EntityId)
    $clipped = $Text
    if ($clipped.Length -gt 4000) { $clipped = $clipped.Substring(0, 4000) }
    $response = Invoke-HaService -BaseUrl $BaseUrl -Token $Token -Path 'ai_task/generate_data?return_response' -Body @{
        task_name    = 'Copilot notification summary'
        entity_id    = $EntityId
        instructions = "Summarize the message below in one plain sentence under 100 characters. Output only that sentence, without quotes or markdown.`n`nMessage: $clipped"
    }
    return [string]$response.service_response.data
}

function New-HaNotification {
    param([string]$Kind, [string]$Cwd, [string]$Body)
    $workspace = 'Copilot'
    if ($Cwd) { $workspace = Split-Path -Leaf $Cwd }
    $dash = [char]0x2014
    $title = "Copilot finished $dash $workspace"
    if ($Kind -eq 'question') { $title = "Copilot asks $dash $workspace" }
    $uri = 'vscode://file/' + ($Cwd -replace '\\', '/')
    return @{
        title   = $title
        message = $Body
        data    = @{
            tag     = "vscode-agent-$workspace"
            group   = 'vscode-agent'
            url     = $uri
            actions = @(@{ action = 'URI'; title = 'Open workspace'; uri = $uri })
        }
    }
}

function Invoke-Worker {
    param([string]$PayloadPath)
    if (-not $PayloadPath -or -not (Test-Path -LiteralPath $PayloadPath -PathType Leaf)) { return }
    try {
        $request = [System.IO.File]::ReadAllText($PayloadPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } finally {
        Remove-Item -LiteralPath $PayloadPath -Force -ErrorAction SilentlyContinue
    }
    $kind = [string]$request.kind

    $token = Get-HaToken
    if (-not $token) {
        Write-WorkerLog $kind 'Home Assistant token not found in Credential Manager (target HomeAssistant). Run set-ha-token.ps1.'
        return
    }
    $baseUrl = 'http://homeassistant.local:8123'
    if ($env:HA_URL) { $baseUrl = $env:HA_URL.TrimEnd('/') }
    $service = 'notify/notify'
    if ($env:HA_NOTIFY_SERVICE) { $service = $env:HA_NOTIFY_SERVICE }
    $entityId = 'ai_task.google_ai_task'
    if ($env:HA_SUMMARY_ENTITY) { $entityId = $env:HA_SUMMARY_ENTITY }

    if ($kind -eq 'question') {
        $source = [string]$request.question
    } else {
        $source = Get-LastAssistantReply -TranscriptPath ([string]$request.transcriptPath) -BeforeMs ([long]$request.hookTimestamp)
    }
    if (-not $source -or -not $source.Trim()) {
        $source = 'Turn finished.'
        if ($kind -eq 'question') { $source = 'Question waiting.' }
    }

    # Invoked from Format-NotificationBody; resolves $baseUrl, $token, $entityId,
    # and $kind from this function's scope.
    $summarize = {
        param($text)
        try { Invoke-HaSummary -Text $text -BaseUrl $baseUrl -Token $token -EntityId $entityId }
        catch { Write-WorkerLog $kind "Summary failed: $($_.Exception.Message)"; $null }
    }
    $body = Format-NotificationBody -Text $source -Summarize $summarize
    $notification = New-HaNotification -Kind $kind -Cwd ([string]$request.cwd) -Body $body

    try { Invoke-HaService -BaseUrl $baseUrl -Token $token -Path $service -Body $notification | Out-Null }
    catch { Write-WorkerLog $kind "Notify via $service failed: $($_.Exception.Message)" }
    try {
        Invoke-HaService -BaseUrl $baseUrl -Token $token -Path 'logbook/log' -Body @{
            name = $notification.title; message = $body
            entity_id = 'input_text.notifications_log'; domain = 'notify'
        } | Out-Null
    } catch { Write-WorkerLog $kind "Logbook entry failed: $($_.Exception.Message)" }
}

if ($MyInvocation.InvocationName -ne '.') {
    try { Invoke-Worker -PayloadPath $PayloadPath } catch { Write-WorkerLog 'worker' $_.Exception.Message }
    exit 0
}
```

> **Deviation (implementation):** `Get-Content -Tail 2000` took 3.4 s on a 2.6 MB
> transcript, so `Get-LastAssistantReply` reads the last 4 MB through a new
> `Read-TranscriptTail` helper (shared `FileStream`, partial first line dropped).
> Measured 0.2-0.3 s, including on a 652 MB transcript. See the Task 3 commit.

- [x] **Step 4: Run the tests to verify they pass**

Run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.5.0; Invoke-Pester -Path tests -Output Detailed"
```

Expected: PASS, 11 tests.

- [x] **Step 5: Commit**

```powershell
git add tests/notify-home-assistant.Tests.ps1 com.github.copilot/hooks/scripts/notify-home-assistant-worker.ps1
git commit -m "Add Home Assistant notification worker" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

---

### Task 4: Register the hook, document it, and check the detached hand-off

**Files:**
- Create: `com.github.copilot/hooks/hooks.json`
- Modify: `README.md` (add a Hooks section before `## Install`)
- Modify: `plugin.json` (`description`)

**Interfaces:**
- Consumes: `com.github.copilot/hooks/scripts/notify-home-assistant.ps1`
  from Task 2 and the worker from Task 3.

- [x] **Step 1: Create `hooks.json`**

`${PLUGIN_ROOT}` is the plugin root (this repository's root).

```json
{
  "version": 1,
  "hooks": {
    "agentStop": [
      {
        "type": "command",
        "command": "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"${PLUGIN_ROOT}/com.github.copilot/hooks/scripts/notify-home-assistant.ps1\"",
        "timeoutSec": 10
      }
    ],
    "preToolUse": [
      {
        "type": "command",
        "matcher": "ask_user",
        "command": "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"${PLUGIN_ROOT}/com.github.copilot/hooks/scripts/notify-home-assistant.ps1\"",
        "timeoutSec": 10
      }
    ]
  }
}
```

- [x] **Step 2: Update `plugin.json`**

Change `description` to:

```json
  "description": "Reusable instructions and hooks for GitHub Copilot coding workflows."
```

- [x] **Step 3: Add the README Hooks section**

Insert after the paragraph that starts with "Rules guide the agent", before
`## Install`:

````markdown
## Hooks

[com.github.copilot/hooks/hooks.json](com.github.copilot/hooks/hooks.json)
sends a Home Assistant notification when the main agent finishes a turn
(`agentStop`) or asks a question (`preToolUse` for `ask_user`). Subagent work
does not notify. The hook needs Windows and Windows PowerShell 5.1.

The hook starts a detached worker and returns immediately. The worker sends
the last reply or the question as a message of at most 100 characters. Longer
text is summarized by Home Assistant's `ai_task.generate_data`.

Store a Home Assistant long-lived access token in Windows Credential Manager:

```powershell
.\com.github.copilot\hooks\scripts\set-ha-token.ps1
```

Optional user-level environment variables (the worker does not see variables
set only in VS Code; use `setx` and restart VS Code):

| Variable | Default | Purpose |
| --- | --- | --- |
| `HA_URL` | `http://homeassistant.local:8123` | Home Assistant base URL |
| `HA_NOTIFY_SERVICE` | `notify/notify` | Notify service path, for example `notify/mobile_app_phone` |
| `HA_SUMMARY_ENTITY` | `ai_task.google_ai_task` | `ai_task` entity used for summaries |

Failures are logged to
`%LOCALAPPDATA%\copilot-customizations\ha-notify.log`.

Privacy: the last reply or question is sent to Home Assistant and stored in
its logbook. Text longer than 100 characters is also sent through Home
Assistant to the AI provider behind `HA_SUMMARY_ENTITY`.
````

- [x] **Step 4: Check that the worker runs outside the launcher's process tree**

Ask the user for permission before this step, because it sends one real
notification titled `Copilot asks — copilot-customizations`.

Run from the repository root:

```powershell
$json = '{"sessionId":"plan-check","cwd":"C:\\Projekty\\copilot-customizations","toolCalls":[{"id":"1","name":"ask_user","args":{"message":"Plan check: detached worker test."}}]}'
$json | powershell -NoProfile -ExecutionPolicy Bypass -File .\com.github.copilot\hooks\scripts\notify-home-assistant.ps1
"launcher exit=$LASTEXITCODE"
$worker = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*notify-home-assistant-worker.ps1*' } | Select-Object -First 1
if ($worker) { 'worker parent: ' + (Get-CimInstance Win32_Process -Filter "ProcessId=$($worker.ParentProcessId)").Name } else { 'worker already finished' }
Start-Sleep -Seconds 5
Get-Content "$env:LOCALAPPDATA\copilot-customizations\ha-notify.log" -Tail 5 -ErrorAction SilentlyContinue
```

Expected: `launcher exit=0`; `worker parent: WmiPrvSE.exe` (or
`worker already finished`); no new log lines; the notification arrives with
the message `Plan check: detached worker test.` Ask the user to confirm it
arrived.

- [x] **Step 5: Commit**

```powershell
git add com.github.copilot/hooks/hooks.json README.md plugin.json
git commit -m "Register Home Assistant notification hook" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

---

### Task 5: Verify in VS Code, then retire the old personal hook

**Files:**
- Delete (outside the repo): `C:\Users\Blackhex\.copilot\hooks\notify-home-assistant.json`
- Delete (outside the repo): `C:\Users\Blackhex\.copilot\hooks\scripts\notify-home-assistant.ps1`
- Possibly modify: `com.github.copilot/hooks/hooks.json` (fallback in Step 3)

**Interfaces:**
- Consumes: the registered hook from Task 4. This repository is already
  loaded as a local plugin in VS Code (its rules apply to sessions), so a new
  chat session picks up `hooks.json`.

> **Findings during verification (Task 5):**
> - Sessions load this plugin from the Copilot CLI cache installed from the local path
>   (`~\.copilot\installed-plugins\_direct\copilot-customizations-*`), so
>   `copilot plugin update copilot-customizations` is required after changes. The VS Code
>   `chat.pluginLocations` snapshot is refreshed only when the plugin root folder's
>   modification time changes.
> - The runtime honors `matcher` (non-`ask_user` tools: about 3 ms).
> - Hook commands receive `toolName` + `toolArgs` (JSON string or object), not the batched
>   `toolCalls` shown in session logs. The launcher now handles both forms (3 new tests,
>   14 total).

- [x] **Step 1: Ask the user to run a verification chat**

Ask the user to start a **new** chat in VS Code in this workspace and send:
`Use ask_user to ask me to pick red or blue, then view README.md and reply with one sentence.`
They answer the question and wait for the reply. Two notifications should
arrive: `Copilot asks — copilot-customizations`, then
`Copilot finished — copilot-customizations`. The old personal hook handles
only `sessionEnd`, so it does not interfere. Ask the user which notifications
arrived and for the new chat's session id if they can find it; otherwise use
the newest session log.

- [x] **Step 2: Inspect that session's hook runs**

Save this script as `%TEMP%\hook-runs.js` (delete it at the end of the task):

```javascript
const fs = require('fs'), rl = require('readline');
(async () => {
  const runs = {}, rows = [];
  for await (const l of rl.createInterface({ input: fs.createReadStream(process.argv[2]) })) {
    if (!l.includes('"hook.')) continue;
    let x; try { x = JSON.parse(l); } catch { continue; }
    const d = x.data;
    if (x.type === 'hook.start') {
      runs[d.hookInvocationId] = { t: Date.parse(x.timestamp), type: d.hookType,
        tool: d.input && d.input.toolCalls ? d.input.toolCalls.map(c => c.name).join('+') : '', sub: !!x.agentId };
    } else if (x.type === 'hook.end' && runs[d.hookInvocationId]) {
      const h = runs[d.hookInvocationId];
      if (h.type === 'agentStop' || h.type === 'preToolUse')
        rows.push(`${h.type} ${h.tool} ${h.sub ? '[sub]' : ''} ms=${Date.parse(x.timestamp) - h.t} success=${d.success} ${JSON.stringify(d.error || '').slice(0, 200)}`);
    }
  }
  console.log(rows.slice(-40).join('\n'));
})();
```

Run it on the verification session and, for a baseline, on an older session
from before this change:

```powershell
$logs = Get-ChildItem "$env:USERPROFILE\.copilot\session-state\*\events.jsonl" | Sort-Object LastWriteTime -Descending
node "$env:TEMP\hook-runs.js" $logs[0].FullName
'--- baseline ---'
node "$env:TEMP\hook-runs.js" (Get-ChildItem "$env:USERPROFILE\.copilot\session-state\e5abed6f-*\events.jsonl").FullName | Select-Object -Last 10
```

Expected:
- Main-agent `agentStop` and `preToolUse ask_user` rows have `success=true`
  and take about 0.5 s or less.
- `preToolUse` rows for other tools (for example `view`) take about as long
  as in the baseline. Other plugins also register `preToolUse` hooks, so
  compare with the baseline rather than expecting 0 ms. If they are about
  150 ms or more slower than the baseline, the matcher is not honored for
  batched calls: **stop and ask the user** whether to accept about 0.2 s per
  tool call or drop question notifications.

- [ ] **Step 3: If the hook failed because `${PLUGIN_ROOT}` was not expanded** _(not needed: `${PLUGIN_ROOT}` expanded and both hooks ran successfully; see the findings note above and commit d56e49f)_

If Step 2 shows `success=false` with an error mentioning `${PLUGIN_ROOT}` or
a missing file, change both `command` values in `hooks.json` to read the
environment variable instead:

```json
"command": "powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \"& (Join-Path $env:PLUGIN_ROOT 'com.github.copilot/hooks/scripts/notify-home-assistant.ps1')\""
```

Commit it:

```powershell
git commit -am "Resolve hook script through PLUGIN_ROOT environment variable" -m "Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>"
```

Repeat Steps 1 and 2. If neither form works, **stop and ask the user** and
report the hook error from Step 2.

- [x] **Step 4: Remove the old personal hook**

Only after Steps 1 and 2 pass:

```powershell
Remove-Item -LiteralPath "$env:USERPROFILE\.copilot\hooks\notify-home-assistant.json", "$env:USERPROFILE\.copilot\hooks\scripts\notify-home-assistant.ps1"
Get-ChildItem "$env:USERPROFILE\.copilot\hooks" -Recurse | Select-Object FullName
```

Expected: neither file is listed. Leave `herdr-agent-state.ps1` and the
`scripts` folder alone.

- [ ] **Step 5: Confirm one notification per event** _(superseded: the HA logbook showed exactly one entry per event for chat 7f3b1a7c, and the removed hook only handled `sessionEnd`)_

Ask the user to start another new chat and send `Reply with the word ok.`
Exactly one `Copilot finished — copilot-customizations` notification should
arrive. Ask the user to confirm.

- [x] **Step 6: Run the full test suite one last time and clean up**

Run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "Import-Module Pester -MinimumVersion 5.5.0; Invoke-Pester -Path tests -Output Detailed"
Remove-Item "$env:TEMP\hook-runs.js" -ErrorAction SilentlyContinue
git status --short
```

Expected: PASS, 14 tests, and a clean working tree.
