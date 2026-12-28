$ErrorActionPreference = 'Stop'
$script = 'C:\ProgramData\PangPanda\printer-heal.ps1'
$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -MultipleInstances IgnoreNew

# periodic heal every 5 minutes, indefinitely
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
Register-ScheduledTask -TaskName 'PangPandaPrinterHeal' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
Write-Output 'PangPandaPrinterHeal registered (every 5 min)'

# boot task: keep existing 2-min delay trigger, point action at heal script (dynamic IP)
$boot = Get-ScheduledTask -TaskName 'PangPandaPortproxyFix' -ErrorAction SilentlyContinue
if ($boot) {
    Set-ScheduledTask -TaskName 'PangPandaPortproxyFix' -Action $action -Principal $principal -Settings $settings | Out-Null
    Write-Output 'PangPandaPortproxyFix action updated to heal script (boot delay trigger kept)'
} else {
    $bootTrigger = New-ScheduledTaskTrigger -AtStartup
    $bootTrigger.Delay = 'PT2M'
    Register-ScheduledTask -TaskName 'PangPandaPortproxyFix' -Action $action -Trigger $bootTrigger -Principal $principal -Settings $settings -Force | Out-Null
    Write-Output 'PangPandaPortproxyFix created (startup + 2min delay)'
}

# iphlpsvc auto
Set-Service iphlpsvc -StartupType Automatic
Write-Output ('iphlpsvc: ' + (Get-Service iphlpsvc).Status + ' / ' + (Get-Service iphlpsvc).StartType)

foreach ($n in 'PangPandaPrinterHeal','PangPandaPortproxyFix','PangPandaAutoShutdown0200') {
    $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
    if ($t) { Write-Output ($n + ' state=' + $t.State) } else { Write-Output ($n + ' MISSING') }
}
