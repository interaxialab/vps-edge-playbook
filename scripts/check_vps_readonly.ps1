# Read-only healthcheck for personal Xray + Hysteria 2 + Nginx VPN servers.
# Changes NOTHING on the servers. Replace placeholder IPs/domains before use.
param(
    [string]$KeyPath = ""
)

$servers = @(
    @{
        Name       = "edge-node-1"
        IP         = "203.0.113.10"
        Domain     = "edge1.example.com"
        CfDomain   = "cf1.example.com"
        ExtraUnits = @("warp-watchdog.timer")
    },
    @{
        Name       = "edge-node-2"
        IP         = "198.51.100.20"
        Domain     = "edge2.example.com"
        CfDomain   = "cf2.example.com"
        ExtraUnits = @("warp-watchdog.timer")
    }
)

function Test-KeyReadable([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    try { $fs = [System.IO.File]::Open($p, 'Open', 'Read', 'ReadWrite'); $fs.Close(); return $true } catch { return $false }
}

Write-Host "=== HTTPS ENDPOINTS CHECK (FROM LOCAL PC) ===" -ForegroundColor Cyan
foreach ($s in $servers) {
    $cMain = & curl.exe -s -o NUL -w "%{http_code}" --max-time 6 "https://$($s.Domain)"
    $c2083 = & curl.exe -s -o NUL -w "%{http_code}" --max-time 6 "https://$($s.Domain):2083"
    $c2053 = & curl.exe -s -o NUL -w "%{http_code}" --max-time 6 "https://$($s.Domain):2053"
    $cCF   = & curl.exe -s -o NUL -w "%{http_code}" --max-time 6 "https://$($s.CfDomain)"
    Write-Host ("{0,-16} | :443 {1} | :2083 {2} | :2053 {3} | CF {4}" -f $s.Name, $cMain, $c2083, $c2053, $cCF)
}

if ($KeyPath) { $candidates = @($KeyPath) }
else { $candidates = @((Join-Path $env:USERPROFILE ".ssh\id_ed25519")) }
$keys = @($candidates | Select-Object -Unique | Where-Object { Test-KeyReadable $_ })
if ($keys.Count -eq 0) {
    Write-Warning "No readable SSH key found. Pass -KeyPath to run SSH diagnostics."
    exit 0
}

$bashTemplate = @'
echo "Host: $(hostname) | kernel $(uname -r) | $(uptime -p)"
free -m | awk '/Mem:/{printf "RAM used %d/%d MB, available %d MB\n",$3,$2,$7; if ($7<300) print "  WARN: low available RAM"} /Swap:/{printf "Swap used %d/%d MB\n",$3,$2}'
df -P / | awk 'NR==2{u=$5; sub("%","",u); printf "Disk / %s used\n",$5; if (u+0>80) print "  WARN: disk over 80%"}'
[ -f /var/run/reboot-required ] && echo "  WARN: reboot required ($(sort -u /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' '))"
for u in xray hysteria-server nginx ssh __EXTRA__; do
  printf "  %-24s %s\n" "$u" "$(systemctl is-active "$u" 2>/dev/null || true)"
done
printf "  %-24s %s\n" "ssh.socket (must be off)" "$(systemctl is-enabled ssh.socket 2>/dev/null || true)"
for c in /etc/letsencrypt/live/*/cert.pem; do
  [ -f "$c" ] || continue
  end=$(openssl x509 -enddate -noout -in "$c" | cut -d= -f2)
  d=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
  echo "  cert $(basename "$(dirname "$c")"): $d days left"; [ "$d" -lt 21 ] && echo "  WARN: certificate expires soon"
done
if ss -tln | grep -q '127.0.0.1:10808'; then
  echo "  WARP: $(curl -s --max-time 8 -x socks5h://127.0.0.1:10808 https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(ip|warp|loc|colo)=' | tr '\n' ' ')"
fi
if [ -f /var/lib/warp-watchdog/state.json ]; then
  echo "  WARP watchdog: $(jq -r '"status=\(.status) terms=\(.terms|tojson) last_check=\(.last_check) rotations=\(.rotation_count_total // 0)"' /var/lib/warp-watchdog/state.json 2>/dev/null)"
fi
'@

Write-Host "`n=== VPS SERVICES & RESOURCES CHECK (SSH :2244) ===" -ForegroundColor Cyan
foreach ($s in $servers) {
    Write-Host "`n--- $($s.Name) [$($s.IP)] ---" -ForegroundColor Yellow
    $bash = $bashTemplate.Replace("__EXTRA__", ($s.ExtraUnits -join " "))
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($bash -replace "`r`n", "`n")))
    $ok = $false
    foreach ($k in $keys) {
        $out = & ssh -i $k -p 2244 -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=8 "root@$($s.IP)" "echo $b64 | base64 -d | bash -s" 2>$null
        if ($LASTEXITCODE -eq 0) { $out | ForEach-Object { Write-Host $_ }; $ok = $true; break }
    }
    if (-not $ok) { Write-Warning "SSH access failed for $($s.Name) ($($s.IP))" }
}
