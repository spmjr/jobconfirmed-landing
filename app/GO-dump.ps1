<#
  GO-dump.ps1 - READ ONLY. Finds the REST parameter names behind the Ki Pro GO's Config / Media pages
  (channel enable, encode quality, clip names, SMB server / path, record destination) and shows their current values.
  Nothing on the unit is changed (only "get" requests are sent).

  Usage:  powershell -ExecutionPolicy Bypass -File .\GO-dump.ps1 -Ip 192.168.185.127
  Output: go-dump.txt next to the script (also printed on screen). Send me go-dump.txt.
#>
param([string]$Ip = '192.168.185.127')

trap { Write-Host ('CRASH: ' + $_ + "`n" + $_.ScriptStackTrace) -ForegroundColor Red; [void](Read-Host 'Press Enter to close'); break }

$outDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
Add-Type -AssemblyName System.Net.Http
$h = New-Object System.Net.Http.HttpClientHandler
$h.UseProxy = $false
$client = New-Object System.Net.Http.HttpClient($h)
$client.Timeout = [TimeSpan]::FromSeconds(6)
$client.DefaultRequestHeaders.ConnectionClose = $true

function Get-Text($path) {
    try { return $client.GetStringAsync("http://$Ip$path").GetAwaiter().GetResult() } catch { return $null }
}

# 1) every page / script of the unit's web UI
$files = @{}
$queue = New-Object System.Collections.Queue
$queue.Enqueue('/')
while ($queue.Count -gt 0 -and $files.Count -lt 80) {
    $p = [string]$queue.Dequeue()
    if ($files.ContainsKey($p)) { continue }
    $body = Get-Text $p
    $files[$p] = $body
    if (-not $body) { continue }
    foreach ($m in [regex]::Matches($body, '(?:src|href)\s*=\s*["'']([^"'']+\.(?:js|html?))["'']')) {
        $u = $m.Groups[1].Value
        if ($u -match '^https?://') { continue }
        if (-not $u.StartsWith('/')) { $u = '/' + $u }
        if (-not $files.ContainsKey($u)) { $queue.Enqueue($u) }
    }
}

# 2) parameter names found in them
$names = @{}
foreach ($k in $files.Keys) {
    if (-not $files[$k]) { continue }
    foreach ($m in [regex]::Matches($files[$k], 'eParamID_[A-Za-z0-9_]+')) { $names[$m.Value] = $true }
}
$dump = Get-Text '/config?action=get&configid=0'
if ($dump) { foreach ($m in [regex]::Matches($dump, 'eParamID_[A-Za-z0-9_]+')) { $names[$m.Value] = $true } }

$out = New-Object System.Collections.ArrayList
[void]$out.Add("Ki Pro GO at $Ip - web files read: $($files.Count), parameter names found: $($names.Count)")
[void]$out.Add('')
[void]$out.Add('name = value (value_name)')
$list = @($names.Keys | Where-Object { $_ -notmatch 'Command$' } | Sort-Object)
$i = 0
foreach ($n in $list) {
    $i++
    if ($i % 20 -eq 0) { Write-Host -NoNewline '.' }
    $raw = Get-Text "/config?action=get&paramid=$n"
    if (-not $raw) { [void]$out.Add("$n = (no answer)"); continue }
    try {
        $j = $raw | ConvertFrom-Json
        $v = "$($j.value)"; if ($j.value_name) { $v += " ($($j.value_name))" }
        [void]$out.Add("$n = $v")
    } catch { [void]$out.Add("$n = $($raw.Trim())") }
}
Write-Host ''
# enum descriptions for the interesting ones (read-only descriptor request, if the unit supports it)
[void]$out.Add('')
[void]$out.Add('=== descriptors (enum choices) ===')
foreach ($n in ($list | Where-Object { $_ -match '(?i)quality|enable|dest|encoder|clipname|bframe|smb' })) {
    $d = Get-Text "/descriptors?paramid=$n"
    if (-not $d) { $d = Get-Text "/config?action=getdescriptor&paramid=$n" }
    if ($d) { [void]$out.Add("$n :: " + (($d -replace '\s+', ' ').Trim())) }
}

$text = ($out -join "`r`n")
Write-Host $text
[System.IO.File]::WriteAllText((Join-Path $outDir 'go-dump.txt'), $text, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "`nSaved go-dump.txt in $outDir - send it to me."
[void](Read-Host 'Press Enter to close')
