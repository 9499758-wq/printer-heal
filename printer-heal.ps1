# PangPanda printer portproxy self-heal v2 (2026-12-24)
# NEVER restart iphlpsvc: Tailscale depends on it, restarting breaks both (verified).
# Listening check = real TCP connect to TailscaleIP:9100 (CIM query gave false negatives).
$ErrorActionPreference = 'SilentlyContinue'
$dir = 'C:\ProgramData\PangPanda'
$log = Join-Path $dir 'printer-heal.log'
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
function Write-Log($msg) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Add-Content -Path $log -Value $line -Encoding UTF8
}
function Test-Tcp($ip, $port, $timeoutMs) {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect($ip, $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($timeoutMs)
        if ($ok) { $c.EndConnect($iar) }
        $c.Close()
        return [bool]$ok
    } catch { return $false }
}
$ts = Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
    $_.InterfaceAlias -like '*Tailscale*' -and $_.IPAddress -match '^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.'
} | Select-Object -First 1
if (-not $ts) {
    Write-Log 'WARN no Tailscale IPv4 found, skip (Tailscale not ready)'
    exit 0
}
$tsIP = $ts.IPAddress
$printerIP = '<PRINTER_IP>'
$listening = Test-Tcp $tsIP 9100 3000
$printerOk = Test-Tcp $printerIP 9100 3000
if ($listening -and $printerOk) {
    Write-Log "OK listen $tsIP`:9100, printer $printerIP`:9100 reachable"
    exit 0
}
if (-not $listening) {
    Write-Log "FAULT not listening on $tsIP`:9100, rebuilding portproxy rule"
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        $show = netsh interface portproxy show v4tov4
        foreach ($l in $show) {
            if ($l -match '^\s*(100\.\d+\.\d+\.\d+)\s+9100\s+') {
                $old = $Matches[1]
                netsh interface portproxy delete v4tov4 listenaddress=$old listenport=9100 | Out-Null
                if ($old -ne $tsIP) { Write-Log "removed stale rule listenaddress=$old (Tailscale IP changed to $tsIP, clients may need port update)" }
            }
        }
        Start-Sleep -Seconds 5
        $addOut = & netsh interface portproxy add v4tov4 "listenaddress=$tsIP" 'listenport=9100' "connectaddress=$printerIP" 'connectport=9100' 2>&1
        Write-Log ('attempt ' + $attempt + ' netsh add exit=' + $LASTEXITCODE + ' out=[' + ($addOut -join ' ') + ']')
        $showAfter = netsh interface portproxy show v4tov4
        Write-Log ('show after add: [' + (($showAfter | Where-Object { $_ -match '9100' }) -join ' | ') + ']')
        Start-Sleep -Seconds 3
        if (Test-Tcp $tsIP 9100 3000) {
            Write-Log "HEALED listening on $tsIP`:9100 -> $printerIP`:9100 (attempt $attempt)"
            break
        }
        if ($attempt -eq 6) { Write-Log "FAIL still not listening on $tsIP`:9100 after 6 attempts" }
        Start-Sleep -Seconds 5
    }
}
if (-not $printerOk) {
    Write-Log "WARN printer $printerIP`:9100 unreachable from print host (printer off/paper/jam/sleep?)"
}
exit 0
