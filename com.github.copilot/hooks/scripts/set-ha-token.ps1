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
