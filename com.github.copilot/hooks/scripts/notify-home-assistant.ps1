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

    # Hook commands receive one tool per call: toolName plus toolArgs, which may
    # arrive as a JSON string or an object.
    if ([string](Get-HookField $HookInput @('toolName', 'tool_name')) -eq 'ask_user') {
        $toolArgs = Get-HookField $HookInput @('toolArgs', 'tool_input')
        if ($toolArgs -is [string]) {
            try { $toolArgs = $toolArgs | ConvertFrom-Json -ErrorAction Stop } catch { $toolArgs = $null }
        }
        $question = $null
        if ($toolArgs) { $question = [string]$toolArgs.message }
        return [pscustomobject]@{
            kind = 'question'; sessionId = $sessionId; cwd = $cwd
            transcriptPath = $null; hookTimestamp = $hookTimestamp; question = $question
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
