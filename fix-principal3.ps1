$principal = New-ScheduledTaskPrincipal -UserId 'administrator' -LogonType Interactive -RunLevel Highest
foreach ($n in 'PangPandaPrinterHeal','PangPandaPortproxyFix') {
    Set-ScheduledTask -TaskName $n -Principal $principal | Out-Null
    $t = Get-ScheduledTask -TaskName $n
    Write-Output ($n + ' principal=' + $t.Principal.UserId + ' logon=' + $t.Principal.LogonType + ' state=' + $t.State)
}
