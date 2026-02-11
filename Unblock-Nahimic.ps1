[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$LogPath = ".\nahimic-unblock.log",
    [switch]$NoRebootPrompt
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Info {
    param([string]$Message)
    Write-Host $Message
}

function Test-IsAdmin {
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($currentUser)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-IfShouldProcess {
    param(
        [string]$Target,
        [string]$Action,
        [scriptblock]$Script
    )
    if ($PSCmdlet.ShouldProcess($Target, $Action)) {
        & $Script
        return $true
    }
    return $false
}

function Remove-DenyDeviceInstallIds {
    $baseKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions'
    $denyKey = Join-Path $baseKey 'DenyDeviceIDs'

    if (Test-Path $denyKey) {
        Remove-Item -Path $denyKey -Recurse -Force -ErrorAction SilentlyContinue
        Write-Info 'Removed DenyDeviceIDs list.'
    } else {
        Write-Info 'DenyDeviceIDs list not present.'
    }

    if (Test-Path $baseKey) {
        Remove-ItemProperty -Path $baseKey -Name 'DenyDeviceIDs','DenyDeviceIDsRetroactive' -ErrorAction SilentlyContinue
        Write-Info 'Cleared device installation restriction flags.'
    } else {
        Write-Info 'Restrictions key not present.'
    }
}

if (-not (Test-IsAdmin)) {
    Write-Error 'This script must be run as Administrator.'
    exit 1
}

try {
    Start-Transcript -Path $LogPath -Append | Out-Null
} catch {
    Write-Warning "Failed to start transcript at $LogPath. Continuing without transcript."
}

try {
    $changesMade = $false

    $did = Invoke-IfShouldProcess -Target 'Device installation restrictions' -Action 'Remove block for device hardware IDs' -Script {
        Remove-DenyDeviceInstallIds
    }
    if ($did) { $changesMade = $true }

    Write-Info 'Done.'

    if (-not $NoRebootPrompt) {
        if ($changesMade) {
            $response = Read-Host 'Changes were made. Reboot now? (Y/N)'
            if ($response -match '^[Yy]') {
                Restart-Computer -Force
            }
        } else {
            Write-Info 'No changes were made; reboot not required.'
        }
    }
} finally {
    try { Stop-Transcript | Out-Null } catch { }
}
