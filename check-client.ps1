$ErrorActionPreference = 'SilentlyContinue'
Write-Output ('HOST ' + $env:COMPUTERNAME + ' user=' + $env:USERNAME)
$p = Get-Printer | Where-Object { $_.Name -like '*<TAILSCALE_IP>*' -or $_.PortName -like '*<TAILSCALE_IP>*' }
if (-not $p) {
    Write-Output 'PRINTER MISSING'
    Get-Printer | Select-Object Name,DriverName,PortName,PrinterStatus | Format-Table -AutoSize | Out-String | Write-Output
} else {
    foreach ($x in $p) {
        Write-Output ('PRINTER name=[' + $x.Name + '] driver=[' + $x.DriverName + '] port=[' + $x.PortName + '] status=' + $x.PrinterStatus + ' keepPrintedJobs=' + $x.KeepPrintedJobs)
        if ($x.KeepPrintedJobs) {
            Set-Printer -Name $x.Name -KeepPrintedJobs $false
            Write-Output 'FIXED KeepPrintedJobs -> False'
        }
        $jobs = Get-PrintJob -PrinterName $x.Name
        Write-Output ('JOBS count=' + @($jobs).Count)
        foreach ($j in $jobs) { Write-Output ('  job id=' + $j.Id + ' doc=[' + $j.DocumentName + '] status=' + $j.JobStatus + ' pages=' + $j.TotalPages + ' submitted=' + $j.SubmittedTime) }
    }
}
$port = Get-PrinterPort -Name 'IP_<TAILSCALE_IP>'
if ($port) { Write-Output ('PORT IP_<TAILSCALE_IP> host=' + $port.PrinterHostAddress + ' portNumber=' + $port.PortNumber + ' protocol=' + $port.Protocol) }
else { Write-Output 'PORT IP_<TAILSCALE_IP> MISSING' }
$svc = Get-Service Spooler
Write-Output ('SPOOLER status=' + $svc.Status + ' startType=' + $svc.StartType)
if ($svc.StartType -ne 'Automatic') { Set-Service Spooler -StartupType Automatic; Write-Output 'FIXED Spooler -> Automatic' }
if ($svc.Status -ne 'Running') { Start-Service Spooler; Write-Output 'FIXED Spooler started' }
# failure actions: restart on 1st/2nd/subsequent failure after 60s, reset count after 1 day
sc.exe failure Spooler reset= 86400 actions= restart/60000/restart/60000/restart/60000 | Out-Null
Write-Output 'SPOOLER failure actions set: restart/60s x3'
sc.exe qfailure Spooler
# reachability of print host forward
try {
    $c = New-Object System.Net.Sockets.TcpClient
    $iar = $c.BeginConnect('<TAILSCALE_IP>', 9100, $null, $null)
    $ok = $iar.AsyncWaitHandle.WaitOne(4000)
    if ($ok) { $c.EndConnect($iar) }
    $c.Close()
    Write-Output ('REACH <TAILSCALE_IP>:9100 = ' + [bool]$ok)
} catch { Write-Output 'REACH <TAILSCALE_IP>:9100 = False' }
