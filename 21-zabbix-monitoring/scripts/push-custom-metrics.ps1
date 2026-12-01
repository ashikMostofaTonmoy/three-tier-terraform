# Pushes two custom metrics to Zabbix from Windows (README §8.5).
# Host name and proxy address come from the agent config, like the Linux
# script. Run it as a scheduled task every minute (README §8.5).
#
# -Dir: where agent 2 lives. MSI install (default): exe and conf side by
# side. Zip: bin\ and conf\ subfolders - both layouts are handled.
param([string]$Dir = "C:\Program Files\Zabbix Agent 2")

if (Test-Path "$Dir\bin\zabbix_sender.exe") {      # zip layout
    $Sender = "$Dir\bin\zabbix_sender.exe"; $Conf = "$Dir\conf\zabbix_agent2.conf"
} else {                                            # MSI layout
    $Sender = "$Dir\zabbix_sender.exe";     $Conf = "$Dir\zabbix_agent2.conf"
}

# A real number this time: free space on C: in GB.
$freeGB = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
$status = "backup OK at $((Get-Date).ToUniversalTime().ToString('HH:mm')) UTC"

& $Sender -c $Conf -k app.disk.c.free_gb -o $freeGB
& $Sender -c $Conf -k app.backup.status  -o $status
