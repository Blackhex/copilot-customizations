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
