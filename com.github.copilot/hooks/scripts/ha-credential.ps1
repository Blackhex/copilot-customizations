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
