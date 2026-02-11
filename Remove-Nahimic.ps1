[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string]$LogPath = ".\nahimic-uninstall.log",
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

function Get-PnpUtilDrivers {
    $output = & pnputil /enum-drivers 2>&1
    $drivers = @()
    $current = [ordered]@{
        PublishedName = $null
        ProviderName  = $null
        ClassName     = $null
        OriginalName  = $null
    }

    foreach ($line in $output) {
        if ($line -match '^\s*Published Name\s*:\s*(\S+)$') {
            if ($current.PublishedName) {
                $drivers += [pscustomobject]$current
                $current = [ordered]@{
                    PublishedName = $null
                    ProviderName  = $null
                    ClassName     = $null
                    OriginalName  = $null
                }
            }
            $current.PublishedName = $Matches[1]
            continue
        }
        if ($line -match '^\s*Provider Name\s*:\s*(.+)$') {
            $current.ProviderName = $Matches[1].Trim()
            continue
        }
        if ($line -match '^\s*Class Name\s*:\s*(.+)$') {
            $current.ClassName = $Matches[1].Trim()
            continue
        }
        if ($line -match '^\s*Original Name\s*:\s*(.+)$') {
            $current.OriginalName = $Matches[1].Trim()
            continue
        }
    }

    if ($current.PublishedName) {
        $drivers += [pscustomobject]$current
    }

    return $drivers
}

function Get-UninstallEntries {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )

    $entries = foreach ($path in $paths) {
        Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
    }
    return $entries
}

function Invoke-UninstallEntry {
    param(
        [object]$Entry
    )

    $display = $Entry.DisplayName
    $quiet = $Entry.QuietUninstallString
    $uninstall = $Entry.UninstallString

    if ($quiet) {
        Write-Info "Uninstalling (quiet): $display"
        Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $quiet -Wait -NoNewWindow
        return
    }

    $guid = $null
    if ($uninstall -and ($uninstall -match '\{[0-9A-Fa-f\-]+\}')) {
        $guid = $Matches[0]
    }

    if ($guid) {
        Write-Info "Uninstalling via msiexec: $display"
        Start-Process -FilePath 'msiexec.exe' -ArgumentList "/x $guid /qn /norestart" -Wait -NoNewWindow
        return
    }

    if ($uninstall) {
        Write-Info "Uninstalling: $display"
        Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $uninstall -Wait -NoNewWindow
        return
    }

    Write-Info "Uninstall string not found for: $display"
}

function Set-DenyDeviceInstallIds {
    param(
        [string[]]$HardwareIds
    )

    if (-not $HardwareIds -or $HardwareIds.Count -eq 0) {
        Write-Info "No hardware IDs detected; skipping deny list policy updates."
        return
    }

    $baseKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeviceInstall\Restrictions'
    $denyKey = Join-Path $baseKey 'DenyDeviceIDs'

    New-Item -Path $baseKey -Force | Out-Null
    New-Item -Path $denyKey -Force | Out-Null

    Set-ItemProperty -Path $baseKey -Name 'DenyDeviceIDs' -Type DWord -Value 1
    Set-ItemProperty -Path $baseKey -Name 'DenyDeviceIDsRetroactive' -Type DWord -Value 1

    $existingProps = Get-ItemProperty -Path $denyKey -ErrorAction SilentlyContinue
    $existingValues = @()
    $existingNames = @()

    if ($existingProps) {
        foreach ($prop in $existingProps.PSObject.Properties) {
            if ($prop.Name -like 'PS*') { continue }
            $existingValues += [string]$prop.Value
            if ($prop.Name -match '^\d+$') {
                $existingNames += [int]$prop.Name
            }
        }
    }

    $toAdd = $HardwareIds | Where-Object { $existingValues -notcontains $_ }
    if (-not $toAdd) {
        Write-Info "DenyDeviceIDs already contains all detected hardware IDs."
        return
    }

    $next = if ($existingNames.Count -gt 0) { ([int]($existingNames | Measure-Object -Maximum).Maximum) + 1 } else { 1 }

    foreach ($id in $toAdd) {
        New-ItemProperty -Path $denyKey -Name $next -Value $id -PropertyType String -Force | Out-Null
        Write-Info "Added deny hardware ID: $id"
        $next++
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
    $keywordPattern = 'Nahimic|A-Volute|A-Volute Nh3|A-Volute NH3|NahimicSvc|NahimicService'

    Write-Info 'Collecting targets...'

    $drivers = @(Get-PnpUtilDrivers | Where-Object {
        ($_.ProviderName -match $keywordPattern) -or ($_.OriginalName -match $keywordPattern)
    })

    $devices = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        ($_.Manufacturer -match $keywordPattern) -or ($_.FriendlyName -match $keywordPattern)
    })

    $hardwareIds = @()
    foreach ($dev in $devices) {
        $props = Get-PnpDeviceProperty -InstanceId $dev.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction SilentlyContinue
        if ($props -and $props.Data) {
            $hardwareIds += $props.Data
        }
    }
    $hardwareIds = $hardwareIds | Sort-Object -Unique

    $services = @(Get-Service -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -match $keywordPattern) -or ($_.DisplayName -match $keywordPattern)
    })

    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        ($_.TaskName -match $keywordPattern) -or ($_.TaskPath -match $keywordPattern)
    })

    $uninstallEntries = @(Get-UninstallEntries | Where-Object {
        $_ -and $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -and ($_.DisplayName -match $keywordPattern)
    })

    $appxPackages = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -match $keywordPattern) -or ($_.PackageFullName -match $keywordPattern)
    })

    $provPackages = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object {
        ($_.DisplayName -match $keywordPattern) -or ($_.PackageName -match $keywordPattern)
    })

    Write-Info "Found drivers: $($drivers.Count)"
    Write-Info "Found devices: $($devices.Count)"
    Write-Info "Found services: $($services.Count)"
    Write-Info "Found tasks: $($tasks.Count)"
    Write-Info "Found MSI apps: $($uninstallEntries.Count)"
    Write-Info "Found Appx packages: $($appxPackages.Count)"
    Write-Info "Found provisioned packages: $($provPackages.Count)"

    $changesMade = $false

    foreach ($svc in $services) {
        $did = Invoke-IfShouldProcess -Target $svc.Name -Action 'Stop and delete service' -Script {
            if ($svc.Status -eq 'Running') {
                Stop-Service -Name $svc.Name -Force -ErrorAction SilentlyContinue
            }
            & sc.exe delete $svc.Name | Out-Null
        }
        if ($did) { $changesMade = $true }
    }

    foreach ($task in $tasks) {
        $did = Invoke-IfShouldProcess -Target $task.TaskName -Action 'Disable and unregister scheduled task' -Script {
            Disable-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue | Out-Null
            Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
        if ($did) { $changesMade = $true }
    }

    foreach ($driver in $drivers) {
        $inf = $driver.PublishedName
        if (-not $inf) { continue }
        $did = Invoke-IfShouldProcess -Target $inf -Action 'Remove driver package' -Script {
            & pnputil /delete-driver $inf /uninstall /force | Out-Null
        }
        if ($did) { $changesMade = $true }
    }

    foreach ($entry in $uninstallEntries) {
        $name = $entry.DisplayName
        $did = Invoke-IfShouldProcess -Target $name -Action 'Uninstall MSI app' -Script {
            Invoke-UninstallEntry -Entry $entry
        }
        if ($did) { $changesMade = $true }
    }

    foreach ($pkg in $appxPackages) {
        $did = Invoke-IfShouldProcess -Target $pkg.PackageFullName -Action 'Remove Appx package' -Script {
            Remove-AppxPackage -Package $pkg.PackageFullName -AllUsers -ErrorAction SilentlyContinue
        }
        if ($did) { $changesMade = $true }
    }

    foreach ($prov in $provPackages) {
        $did = Invoke-IfShouldProcess -Target $prov.PackageName -Action 'Remove provisioned Appx package' -Script {
            Remove-AppxProvisionedPackage -Online -PackageName $prov.PackageName -ErrorAction SilentlyContinue | Out-Null
        }
        if ($did) { $changesMade = $true }
    }

    if ($hardwareIds.Count -gt 0) {
        $did = Invoke-IfShouldProcess -Target 'Device installation restrictions' -Action 'Block detected hardware IDs' -Script {
            Set-DenyDeviceInstallIds -HardwareIds $hardwareIds
        }
        if ($did) { $changesMade = $true }
    } else {
        Write-Info 'No hardware IDs detected; skipping deny list policy updates.'
    }

    Write-Info 'Done.'

    if (-not $NoRebootPrompt) {
        $needsReboot = $changesMade
        if ($needsReboot) {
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
