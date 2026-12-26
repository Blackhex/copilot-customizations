# Copilot customizations

Reusable instructions for GitHub Copilot, packaged as a plugin for supported clients.

Rule definitions live in [com.github.copilot/rules](com.github.copilot/rules/). Read the instruction files there for their current behavior and scope.

Rules guide the agent when attached to a request. Availability and behavior depend on client support, settings, and request context; instructions cannot add tool capabilities or guarantee enforcement.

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

## Install

In Copilot CLI:

```text
copilot plugin install Blackhex/copilot-customizations
```

In VS Code, install the plugin from its GitHub repository through the
Copilot plugin interface. The rules can be applied when a client supports
plugin rules and the plugin is installed and enabled; no custom agent
selection or skill invocation is required. File-matched instructions
may not apply to questions without an associated file.

To use an editable local checkout directly in VS Code, add its absolute
path to your **user** `settings.json` instead of installing a cached copy:

```json
"chat.pluginLocations": {
  "C:\\Projects\\copilot-customizations": true
}
```

VS Code watches plugin rule directories and the manifest in this
configuration, so changes in the checkout can be picked up without
reinstalling. Start a new chat to use updated instructions in a
conversation; an existing chat may retain its earlier context. For
Copilot CLI, use `copilot --plugin-dir C:\Projects\copilot-customizations`
to load the working tree for that invocation.

## Verify

```text
copilot plugin list
copilot instruction list
```

Confirm that `copilot-customizations` is installed. In a fresh
interactive Copilot CLI session, use `/env` to inspect the loaded
environment and `/instructions` to inspect available instruction
sources. Plugin installation alone does not prove the rules were attached
to a particular request. `copilot instruction list` may omit
plugin-contributed rules depending on client settings and file context.

To update the cached installation after a repository change, run
`copilot plugin install Blackhex/copilot-customizations` again.
