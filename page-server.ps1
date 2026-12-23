# Makes the download page available to the devices on the home network (see page_server.py).
#
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1 -Setup     once; Windows asks for permission
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1 -Remove    undo it
#   powershell -ExecutionPolicy Bypass -File .\page-server.ps1            show the addresses and whether it runs
#
# The setup adds a scheduled task that starts the server when you sign in to Windows, and a
# firewall rule that opens its port to the local network only.
[CmdletBinding()]
param([switch]$Setup, [switch]$Remove, [int]$Port = 8787, [string]$User = '')
$ErrorActionPreference = 'Stop'
$name = 'PlexBalancerPage'

if ($Setup -or $Remove) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not ([Security.Principal.WindowsPrincipal]$identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        # The task must run as this user, even when another account gives the permission.
        $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Port $Port -User `"$($identity.Name)`" " + $(if ($Remove) { '-Remove' } else { '-Setup' })
        $child = Start-Process powershell -Verb RunAs -WindowStyle Hidden -ArgumentList $arguments -Wait -PassThru
        if ($child.ExitCode -ne 0) { Write-Host 'It did not finish.'; exit 1 }
        if ($Remove) { Write-Host 'Removed: other devices can no longer open the page.'; exit 0 }
    }
    else {
        if (-not $User) { $User = $identity.Name }
        Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue | ForEach-Object { $_ | Stop-ScheduledTask; $_ | Unregister-ScheduledTask -Confirm:$false }
        Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        if ($Remove) { exit 0 }
        $python = Join-Path (& python -c 'import sys; print(sys.base_prefix)') 'pythonw.exe'
        if (-not (Test-Path -LiteralPath $python)) { throw 'pythonw.exe was not found.' }
        # Before the first start, or Windows would ask and could block Python by itself.
        [void](New-NetFirewallRule -Name $name -DisplayName 'Plex balancer page (local network)' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port -RemoteAddress LocalSubnet -Profile Any)
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 10 -RestartInterval (New-TimeSpan -Minutes 1)
        [void](Register-ScheduledTask -TaskName $name -Settings $settings -Trigger (New-ScheduledTaskTrigger -AtLogOn -User $User) `
                -Principal (New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited) `
                -Action (New-ScheduledTaskAction -Execute $python -Argument "-I -B `"$(Join-Path $PSScriptRoot 'page_server.py')`" --port $Port" -WorkingDirectory $PSScriptRoot))
        Start-ScheduledTask -TaskName $name
        if ($PSBoundParameters.ContainsKey('User')) { exit 0 }
    }
    Start-Sleep -Seconds 2
}

$running = $false
try { $running = (Invoke-WebRequest "http://127.0.0.1:$Port/changes" -UseBasicParsing -TimeoutSec 5).StatusCode -eq 200 } catch { }
if (-not $running) { Write-Host 'The page server is not running. Set it up with -Setup.'; exit 1 }
Write-Host 'The page server is running. On this network, open:'
$route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
if ($route) { Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex | ForEach-Object { Write-Host "  http://$($_.IPAddress):$Port" } }
Write-Host "  http://$($env:COMPUTERNAME.ToLower()).local:$Port"
