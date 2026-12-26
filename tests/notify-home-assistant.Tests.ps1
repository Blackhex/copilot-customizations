BeforeAll {
    $scripts = Join-Path $PSScriptRoot '..\com.github.copilot\hooks\scripts'
    . (Join-Path $scripts 'notify-home-assistant.ps1')
    . (Join-Path $scripts 'notify-home-assistant-worker.ps1')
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

    It 'turns single-tool ask_user input with JSON-string toolArgs into question' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; timestamp = 1000; cwd = 'C:\p\repo'
            toolName = 'ask_user'; toolArgs = '{"message":"Pick one?","requestedSchema":{}}'
        }
        $r = Get-NotificationRequest -HookInput $hookInput -NowMs 5
        $r.kind | Should -Be 'question'
        $r.question | Should -Be 'Pick one?'
        $r.hookTimestamp | Should -Be 1000
    }

    It 'turns single-tool ask_user input with object toolArgs into question' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; timestamp = 1000; cwd = 'C:\p\repo'
            toolName = 'ask_user'; toolArgs = [pscustomobject]@{ message = 'Pick one?' }
        }
        (Get-NotificationRequest -HookInput $hookInput -NowMs 5).question | Should -Be 'Pick one?'
    }

    It 'skips single-tool input for other tools' {
        $hookInput = [pscustomobject]@{
            sessionId = 'abc'; timestamp = 1000; cwd = 'C:\p\repo'
            toolName = 'view'; toolArgs = '{"path":"x"}'
        }
        Get-NotificationRequest -HookInput $hookInput -NowMs 5 | Should -BeNullOrEmpty
    }
}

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
