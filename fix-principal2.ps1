$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
foreach ($n in 'PangPandaPrinterHeal','PangPandaPortproxyFix') {
    Set-ScheduledTask -TaskName $n -Principal $principal | Out-Null
    $t = Get-ScheduledTask -TaskName $n
    Write-Output ($n + ' principal=' + $t.Principal.UserId + ' state=' + $t.State)
}
Enable-ScheduledTask -TaskName 'PangPandaPrinterHeal' | Out-Null
Write-Output 'heal enabled'
