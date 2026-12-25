# Sanser exam internet block for Windows, firewall layer. Runs elevated: Sanser
# starts it once per exam through a UAC prompt, with $SanserFirewall set to
# { hosts, sanserPid, dir, deadline } in front of this script.
#
# One outbound block rule covers every internet address except the Sanser
# server, the DNS servers and the local network, for every program. The rule
# goes away when the exam ends (Sanser writes firewall-stop), when Sanser
# exits or is killed, or at the deadline, so a computer is never left offline.
# firewall-alive is touched every 2 s so Sanser can tell the student computer
# is really behind the firewall ("ok"), or that Windows Firewall is switched
# off ("disabled").
$ErrorActionPreference = 'Stop'
$RuleName = 'Sanser exam - block internet'
$One = [System.Numerics.BigInteger]::One

function ConvertTo-SanserNumber([System.Net.IPAddress]$address) {
  $bytes = $address.GetAddressBytes()
  [Array]::Reverse($bytes)
  [System.Numerics.BigInteger]::new([byte[]]($bytes + [byte]0))
}

function Format-SanserAddress([System.Numerics.BigInteger]$value, [int]$length) {
  $little = $value.ToByteArray()
  $out = New-Object byte[] $length
  for ($i = 0; $i -lt [Math]::Min($length, $little.Length); $i++) { $out[$length - 1 - $i] = $little[$i] }
  ([System.Net.IPAddress]::new($out)).ToString()
}

function Get-SanserInterval([string]$cidr) {
  $parts = $cidr.Split('/')
  $address = [System.Net.IPAddress]::Parse($parts[0])
  $length = $address.GetAddressBytes().Length
  $prefix = if ($parts.Length -gt 1) { [int]$parts[1] } else { $length * 8 }
  $size = [System.Numerics.BigInteger]::Pow(2, $length * 8 - $prefix)
  $number = ConvertTo-SanserNumber $address
  $low = $number - ($number % $size)
  [pscustomobject]@{ Low = $low; High = $low + $size - $One; Length = $length }
}

function Format-SanserRange([System.Numerics.BigInteger]$low, [System.Numerics.BigInteger]$high, [int]$length) {
  if ($low -eq $high) { return Format-SanserAddress $low $length }
  (Format-SanserAddress $low $length) + '-' + (Format-SanserAddress $high $length)
}

# Every internet range minus the kept ones, as firewall RemoteAddress entries.
function Get-SanserBlockRanges([string[]]$allowed) {
  $ranges = New-Object System.Collections.Generic.List[string]
  $spaces = @(
    @{ Space = '0.0.0.0/0'; Keep = @('0.0.0.0/8', '10.0.0.0/8', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/3') },
    # Only global unicast IPv6 reaches the internet.
    @{ Space = '2000::/3'; Keep = @() }
  )
  foreach ($space in $spaces) {
    $outer = Get-SanserInterval $space.Space
    $keep = New-Object System.Collections.Generic.List[object]
    foreach ($cidr in $space.Keep) { $keep.Add((Get-SanserInterval $cidr)) }
    foreach ($ip in $allowed) {
      $parsed = $null
      if (-not [System.Net.IPAddress]::TryParse([string]$ip, [ref]$parsed)) { continue }
      $bytes = $parsed.GetAddressBytes()
      if ($bytes.Length -ne $outer.Length) { continue }
      $keep.Add((Get-SanserInterval ([System.Net.IPAddress]::new($bytes)).ToString()))
    }
    $cursor = $outer.Low
    foreach ($item in ($keep | Sort-Object -Property Low)) {
      if ($item.High -lt $cursor) { continue }
      if ($item.Low -gt $outer.High) { break }
      if ($item.Low -gt $cursor) { $ranges.Add((Format-SanserRange $cursor ($item.Low - $One) $outer.Length)) }
      $cursor = $item.High + $One
    }
    if ($cursor -le $outer.High) { $ranges.Add((Format-SanserRange $cursor $outer.High $outer.Length)) }
  }
  , $ranges.ToArray()
}

function Get-SanserAllowedAddresses([string[]]$hosts) {
  $list = New-Object System.Collections.Generic.List[string]
  foreach ($name in $hosts) {
    try { foreach ($address in [System.Net.Dns]::GetHostAddresses($name)) { $list.Add($address.ToString()) } } catch { }
  }
  if ($list.Count -eq 0) { return , @() }
  # The resolvers stay reachable, or nothing could find the Sanser server.
  try {
    foreach ($server in Get-DnsClientServerAddress -ErrorAction Stop) {
      foreach ($address in $server.ServerAddresses) { $list.Add([string]$address) }
    }
  } catch { }
  , @($list | Sort-Object -Unique)
}

if ($null -eq $SanserFirewall) { return }
$dir = [string]$SanserFirewall.dir
$alive = Join-Path $dir 'firewall-alive'
$on = Join-Path $dir 'firewall-on'
$stop = Join-Path $dir 'firewall-stop'
$hosts = @($SanserFirewall.hosts | ForEach-Object { [string]$_ })
$current = ''
$state = 'ok'
$tick = 0
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
try {
  while ($true) {
    if (-not (Get-Process -Id ([int]$SanserFirewall.sanserPid) -ErrorAction SilentlyContinue)) { break }
    if (Test-Path $stop) { break }
    if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge [long]$SanserFirewall.deadline) { break }
    if (($tick % 30) -eq 0) {
      $addresses = Get-SanserAllowedAddresses $hosts
      # Never cut the computer off before the Sanser server is known.
      if ($addresses.Count -gt 0) {
        $ranges = Get-SanserBlockRanges $addresses
        $key = $ranges -join ','
        $exists = [bool](Get-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue)
        if ($key -ne $current -or -not $exists) {
          Remove-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
          New-NetFirewallRule -DisplayName $RuleName -Group 'Sanser exam' -Direction Outbound -Action Block -Profile Any `
            -RemoteAddress $ranges -Description 'Added by Sanser during an exam; removed when the exam ends.' | Out-Null
          Set-Content -Path $on -Value $key
          $current = $key
        }
      }
      $disabled = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Where-Object { "$($_.Enabled)" -eq 'False' })
      $state = if ($current -and $disabled.Count -eq 0) { 'ok' } elseif ($current) { 'disabled' } else { 'waiting' }
    }
    Set-Content -Path $alive -Value $state
    $tick += 1
    Start-Sleep -Seconds 2
  }
} finally {
  Remove-NetFirewallRule -DisplayName $RuleName -ErrorAction SilentlyContinue
  Remove-Item -Path $alive, $on, $stop -Force -ErrorAction SilentlyContinue
}
