# Allow inbound LAN & Tailscale traffic to Anime Aggregator Gateway (TCP 8000)
$ErrorActionPreference = "Continue"
netsh advfirewall firewall delete rule name="AnimeAggregator Gateway 8000" 2>$null | Out-Null
netsh advfirewall firewall add rule name="AnimeAggregator Gateway 8000" dir=in action=allow protocol=TCP localport=8000 profile=any
