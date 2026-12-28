$ErrorActionPreference = 'Stop'
# SYSTEM context: netsh portproxy add returns 0 but rule does not land (verified 2026-12-24).
# Run heal tasks as local administrator via S4U (no password stored).
$principal = New-ScheduledTaskPrincipal -UserId 'administrator' -LogonType S4U -RunLevel Highest
foreach ($n in 'PangPandaPrinterHeal','PangPandaPortproxyFix') {
    Set-ScheduledTask -TaskName $n -Principal $principal | Out-Null
    $t = Get-ScheduledTask -TaskName $n
    Write-Output ($n + ' principal=' + $t.Principal.UserId + ' logon=' + $t.Principal.LogonType + ' runLevel=' + $t.Principal.RunLevel + ' state=' + $t.State)
}
