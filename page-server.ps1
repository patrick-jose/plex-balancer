# Makes LIBRARY-MANAGER.html available to the home network, changes included (see page_server.py).
#
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1            show the address and whether it runs
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1 -Setup     start it now and at every sign-in
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1 -Remove    undo the setup
#
# Setup and Remove ask for administrator rights: they change a scheduled task and a firewall
# rule. The rule only lets in devices on the same local network.
[CmdletBinding()]
param([switch]$Setup, [switch]$Remove, [ValidateRange(1024, 65535)][int]$Port = 8090, [string]$User = "$env:USERDOMAIN\$env:USERNAME", [string]$Python = '')
$ErrorActionPreference = 'Stop'
$name = 'PlexLibraryPage'

if ($Setup -or $Remove) {
    if ($Setup -and -not $Python) {
        $Python = & python -c "import sys, pathlib; print(pathlib.Path(sys.base_prefix) / 'pythonw.exe')"
        if (-not $Python -or -not (Test-Path -LiteralPath $Python)) { throw 'Python was not found.' }
    }
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) {
        $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Port $Port -User `"$User`""
        if ($Setup) { $arguments += " -Setup -Python `"$Python`"" } else { $arguments += ' -Remove' }
        $elevated = Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList $arguments
        if ($elevated.ExitCode -ne 0) { throw "The administrator step failed with exit code $($elevated.ExitCode)." }
    }
    else {
        if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) {
            Stop-ScheduledTask -TaskName $name
            Unregister-ScheduledTask -TaskName $name -Confirm:$false
        }
        Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        if ($Setup) {
            # Every profile, because Windows may class the home network as Public.
            [void](New-NetFirewallRule -Name $name -DisplayName 'Plex library page (local network)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress LocalSubnet -Program $Python -Profile Any)
            $action = New-ScheduledTaskAction -Execute $Python -Argument "-B `"$(Join-Path $PSScriptRoot 'page_server.py')`" --port $Port" -WorkingDirectory $PSScriptRoot
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew
            $principal = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
            [void](Register-ScheduledTask -TaskName $name -Action $action -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $User) -Settings $settings -Principal $principal)
            Start-ScheduledTask -TaskName $name
        }
        exit 0
    }
    if ($Remove) { Write-Host 'Removed: the page is no longer on the network.'; exit 0 }
    Start-Sleep -Seconds 2
}

$task = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
if (-not $task) { Write-Host 'Not set up: run page-server.ps1 -Setup once.'; exit 0 }
if ($task.Actions[0].Arguments -match '--port (\d+)') { $Port = [int]$Matches[1] }
Write-Host "Task: $($task.State)"
# The address the router gave this computer, not that of a VPN.
$addresses = @(Get-NetIPAddress -AddressFamily IPv4 -PrefixOrigin Dhcp, Manual -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -ne 'Tailscale' -and $_.IPAddress -notlike '127.*' })
foreach ($address in $addresses) { Write-Host "http://$($address.IPAddress):$Port/" }
if ($task.State -ne 'Running') { exit 1 }
exit 0
