# Home Assistant notification hook — design

Date: 2026-12-26

## Problem

The personal hook `~/.copilot/hooks/notify-home-assistant.json` runs on
`sessionEnd`. In the VS Code agent host, the session shuts down about 1.5 s
after that hook starts, and the hook never completes. Its script first asks
the Copilot CLI for a summary (measured 10–17 s; the CLI alone needs about
3.7 s to start) and only then calls Home Assistant (HA), so no notification
is sent. `sessionEnd` also fires only when a chat is closed, not when the
agent needs the user.

## Goals

- Notify for every main-agent turn end and every main-agent question
  (`ask_user`).
- Never notify for subagent work that does not block the main agent.
- Summaries finish in under 5 s.
- Every notification message (body) is at most 100 characters.
- The hook does not visibly delay VS Code and survives VS Code closing.
- Hook and scripts live in this repository and ship with the plugin.

## Non-goals

- Tool-permission prompts: no hook event fires for them in the VS Code host.
- User aborts: the user is present, so no notification is needed.
- Session exits (`sessionEnd`).

## Evidence

Collected from the session logs and measurements on 2026-12-26:

| Finding | Detail |
| --- | --- |
| Events that fire in VS Code | `agentStop`, `preToolUse`, `sessionEnd`, and others. `notification` and `permissionRequest` never fire. |
| Subagent `agentStop` | Input contains `agentId`, `agentType`, and `parentAgentId`; main-agent input has none of them. |
| `preToolUse` input | `{sessionId, cwd, toolCalls: [{id, name, args}]}`; `ask_user` args contain `message`. |
| `preToolUse` volume | About 12k main-agent calls across 25 sessions, so the hook must not start for other tools. |
| Error-ended turns | 8 of 9 were followed by `agentStop`. |
| HA `ai_task.google_ai_task` | 0.4–0.9 s per summary. |
| HA `ai_task.openai_ai_task` | 2.3–2.5 s per summary. |
| GitHub Models | Blocked on this network (returns a plain `OK` stub). |

## Architecture

```text
VS Code agent host
  ├─ agentStop ───────────────┐
  └─ preToolUse (ask_user) ───┤
                              ▼
          notify-home-assistant.ps1  (launcher, < 0.5 s, no output)
                              │ payload file + Win32_Process.Create
                              ▼
          notify-home-assistant-worker.ps1  (outside VS Code's process tree)
                              │ ai_task.generate_data (if text > 100 chars)
                              ▼
                     Home Assistant notify + logbook
```

### Repository layout

```text
com.github.copilot/hooks/
  hooks.json
  scripts/
    notify-home-assistant.ps1
    notify-home-assistant-worker.ps1
    set-ha-token.ps1
tests/
  notify-home-assistant.Tests.ps1
```

`com.github.copilot/hooks/hooks.json` is the Agent Plugins 1.0 hook location,
next to the existing `com.github.copilot/rules/`.

## Components

### `hooks.json`

- `version: 1`.
- `agentStop` runs the launcher with `timeoutSec: 10`.
- `preToolUse` with `matcher: "ask_user"` runs the same launcher with
  `timeoutSec: 10`.
- Script paths use `${PLUGIN_ROOT}`. If the host does not expand it in hook
  commands, use a `cwd` relative to the configuration file instead. The
  implementation must verify which form works in the VS Code host.
- No `sessionEnd` entry.

### Launcher: `notify-home-assistant.ps1`

Reads hook input, decides whether to notify, hands off, and exits 0 without
writing to stdout, so it never influences a `preToolUse` decision or forces
an `agentStop` continuation.

1. Parse stdin as JSON. Invalid or empty input exits.
2. Classify the event:
   - **`turn_end`** when the input has `stopReason`, has none of `agentId`,
     `parentAgentId`, or `agentType`, `stop_hook_active` is not true, and
     the parent folder of `transcriptPath` is named `sessionId`.
   - **`question`** when `toolCalls` contains an entry named `ask_user` and
     the input has no `agentId`. The question text is that entry's
     `args.message`.
   - Anything else exits.
3. Write the payload
   `{kind, sessionId, cwd, transcriptPath, hookTimestamp, question}` as JSON
   to `%LOCALAPPDATA%\copilot-customizations\ha-notify\<guid>.json`.
   `hookTimestamp` is the input's `timestamp` (Unix milliseconds) when
   present; `preToolUse` input has none, so the launcher uses its current
   time.
4. Start the worker with `Invoke-CimMethod -ClassName Win32_Process
   -MethodName Create` and the command line
   `powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden
   -ExecutionPolicy Bypass -File <worker> -PayloadPath <file>`. A process
   created through WMI is not a descendant of the VS Code host, so closing
   VS Code does not stop it.
5. Exit 0. Target run time is under 0.5 s.

### Worker: `notify-home-assistant-worker.ps1`

1. Read the payload, then delete the payload file.
2. Read the token from Credential Manager (`target=HomeAssistant`). If it is
   missing, log and exit.
3. Select the source text:
   - `turn_end`: the last `assistant.message` without `agentId` and with a
     timestamp at or before `hookTimestamp`, read from the tail of
     `transcriptPath`. Use `data.content`; skip messages with empty content.
   - `question`: the payload's `question`.
   - Collapse whitespace. If no text is found, use `Turn finished.` or
     `Question waiting.`.
4. Fit the body to at most 100 characters:
   - Text of 100 characters or fewer is used verbatim.
   - Longer text (first 4000 characters) is sent to
     `POST /api/services/ai_task/generate_data?return_response` with
     `entity_id` from `HA_SUMMARY_ENTITY` (default
     `ai_task.google_ai_task`), asking for one plain sentence under
     100 characters, with a 5 s timeout.
   - Any result over 100 characters is cut to 97 characters plus `...`.
   - If the call fails or returns nothing, the source text is cut the
     same way.
5. Send to `POST /api/services/<HA_NOTIFY_SERVICE>` (default
   `notify/notify`):
   - `title`: `Copilot finished — <workspace>` or
     `Copilot asks — <workspace>`, where `<workspace>` is the leaf folder
     of `cwd`.
   - `message`: the fitted body only.
   - `data`: `tag = vscode-agent-<workspace>`, `group = vscode-agent`,
     `url = vscode://file/<cwd>`, and one `URI` action titled
     `Open workspace`.
6. Write the same title and message to `logbook/log` with
   `entity_id = input_text.notifications_log`, as today.
7. Each HA call has a 5 s timeout. Failures are appended to
   `%LOCALAPPDATA%\copilot-customizations\ha-notify.log` with a timestamp,
   the kind, and the error message only — never the token or reply text.

Configuration environment variables: `HA_URL` (default
`http://homeassistant.local:8123`), `HA_NOTIFY_SERVICE`, and
`HA_SUMMARY_ENTITY`.

### Token helper: `set-ha-token.ps1`

Prompts with `Read-Host -AsSecureString` and stores the token as a generic
Credential Manager entry (`target=HomeAssistant`, `user=agent-hook`) with
`CredWrite`, persisted for the local machine. The token is never passed on a
command line or written to disk.

## Removed behavior

- Copilot CLI summarization and its recursion guard
  (`HA_NOTIFY_COPILOT_SUMMARY_ACTIVE`).
- `sessionEnd` handling and its root-session precheck
  (`HA_NOTIFY_PRECHECK_ONLY`).
- The `Stopped`, `Duration`, `Reason`, and `Session` lines in the
  notification body.

## Migration

After the plugin hook is verified end to end, delete
`~/.copilot/hooks/notify-home-assistant.json` and
`~/.copilot/hooks/scripts/notify-home-assistant.ps1`. Hooks from all sources
run together, so leaving them would send duplicate notifications. Add a Hooks
section to `README.md` that covers token setup, the environment variables,
and the privacy note: the last reply or question goes to HA, and replies
longer than 100 characters go through HA to the configured AI provider.

## Testing

- Both scripts guard their main entry point so tests can dot-source their
  functions without side effects.
- `tests/notify-home-assistant.Tests.ps1` uses Pester 5 (installed for the
  current user if missing) and covers:
  - classification: main `agentStop` gives `turn_end`; subagent `agentStop`
    and `stop_hook_active` are skipped; `preToolUse` without `ask_user` is
    skipped; main `ask_user` gives `question`.
  - body fitting: text of 100 characters or fewer is verbatim and does not
    call the summarizer; longer text is summarized; an over-long summary is
    cut to 100 characters; summarizer failure falls back to truncation.
  - last-reply selection: subagent messages and messages after
    `hookTimestamp` are ignored.
- Manual checks, each sending a real notification only with the user's OK:
  1. The `preToolUse` matcher prevents the launcher from starting for tools
     other than `ask_user`.
  2. The worker keeps running after the launcher's parent process tree is
     killed.
  3. One real turn-end and one real question notification arrive through
     the installed plugin.
  4. After the old user-level hook is removed, each event sends exactly one
     notification.
