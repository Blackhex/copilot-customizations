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

function Read-TranscriptTail {
    param([string]$Path, [long]$MaxBytes = 4MB)
    # Get-Content -Tail takes seconds on multi-MB logs; read a bounded byte tail
    # with sharing so the host can keep appending.
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $start = [Math]::Max([long]0, $stream.Length - $MaxBytes)
        [void]$stream.Seek($start, [System.IO.SeekOrigin]::Begin)
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $lines = $reader.ReadToEnd() -split "`r?`n"
    } finally { $stream.Dispose() }
    # A mid-file start lands inside a line; drop that fragment.
    if ($start -gt 0) {
        if ($lines.Count -gt 1) { $lines = $lines[1..($lines.Count - 1)] } else { $lines = @() }
    }
    return $lines
}

function Get-LastAssistantReply {
    param([string]$TranscriptPath, [long]$BeforeMs)
    if (-not $TranscriptPath -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) { return $null }
    $lines = @(Read-TranscriptTail -Path $TranscriptPath)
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
