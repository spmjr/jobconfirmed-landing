<#
  GO-control.ps1 - start / stop recording on AJA Ki Pro GO units.

  Units come from GOs.txt next to this script (one IP per line, "#" = comment).
  If there is no GOs.txt it uses 192.168.185.125 - 192.168.185.128.

  Usage:  powershell -ExecutionPolicy Bypass -File .\GO-control.ps1

  Uses the documented command parameter eParamID_TransportCommand (3 = Record, 4 = Stop).
  The state read-back (eParamID_TransportState) is NOT documented by AJA, so the "State" column shows
  whatever the unit reports; use "Refresh state" on an idle unit first to see what it says.
#>
param([string]$ConfigPath)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
[System.Windows.Forms.Application]::EnableVisualStyles()

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $baseDir 'GOs.txt' }
$defaultIps = 125..128 | ForEach-Object { "192.168.185.$_" }
$pCommand = 'eParamID_TransportCommand'
$pState   = 'eParamID_TransportState'

$h = New-Object System.Net.Http.HttpClientHandler
$h.UseProxy = $false
$client = New-Object System.Net.Http.HttpClient($h)
$client.Timeout = [TimeSpan]::FromSeconds(4)
$client.DefaultRequestHeaders.ConnectionClose = $true

function Get-GoIps {
    $ips = @()
    if (Test-Path -LiteralPath $ConfigPath) {
        foreach ($line in Get-Content -LiteralPath $ConfigPath) {
            $t = ($line -split '#')[0].Trim()
            if ($t -eq '') { continue }
            $ip = ($t -split ',')[0].Trim()
            if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$') { $ips += $ip }
        }
    }
    if ($ips.Count -eq 0) { $ips = @($defaultIps) }
    return $ips
}

function Invoke-GoGet($ip, $paramId) {
    try   { $raw = $client.GetStringAsync("http://$ip/config?action=get&paramid=$paramId").GetAwaiter().GetResult() }
    catch { return @{ Ok = $false; Raw = $null; Value = $null; Name = $null } }
    $val = $null; $vn = $null
    try { $j = $raw | ConvertFrom-Json; $val = "$($j.value)"; $vn = "$($j.value_name)" } catch { }
    return @{ Ok = $true; Raw = $raw; Value = $val; Name = $vn }
}
function Invoke-GoSet($ip, $paramId, $value) {
    $enc = [System.Uri]::EscapeDataString("$value")
    try   { [void]$client.GetStringAsync("http://$ip/config?action=set&paramid=$paramId&value=$enc&configid=0").GetAwaiter().GetResult(); return @{ Ok = $true; Error = $null } }
    catch { return @{ Ok = $false; Error = $_.Exception.GetBaseException().Message } }
}
# Text for the State column
function Get-GoStateText($ip) {
    $r = Invoke-GoGet $ip $pState
    if (-not $r.Ok) {
        # unit may still be up even if the (undocumented) state parameter is not readable
        $ping = Invoke-GoGet $ip $pCommand
        if ($ping.Ok) { return @{ Ok = $true; Text = '(state not readable)'; Kind = 'unknown' } }
        return @{ Ok = $false; Text = 'NO CONNECTION'; Kind = 'none' }
    }
    $txt = "$($r.Name)"; if ($txt -eq '') { $txt = "$($r.Value)" }
    $kind = 'unknown'
    if ($r.Raw -match '(?i)record') { $kind = 'recording' }
    elseif ($r.Raw -match '(?i)paus') { $kind = 'paused' }
    elseif ($r.Raw -match '(?i)idle|stop') { $kind = 'idle' }
    elseif ($r.Raw -match '(?i)play') { $kind = 'playing' }
    return @{ Ok = $true; Text = $txt; Kind = $kind }
}

# ---------------- GUI ----------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Ki Pro GO - start / stop recording'
$form.Size = New-Object System.Drawing.Size(860, 440)
$form.StartPosition = 'CenterScreen'

$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.GridLines = $true
$lv.Dock = 'Fill'
foreach ($c in @(@('Unit', 110), @('IP', 130), @('State', 200), @('Result', 380))) { [void]$lv.Columns.Add($c[0], $c[1]) }

$pnl = New-Object System.Windows.Forms.Panel
$pnl.Dock = 'Bottom'; $pnl.Height = 118

function New-Btn($text, $x, $y, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, $y); $b.Size = New-Object System.Drawing.Size($w, 30)
    return $b
}
$btnAll = New-Btn 'Select all' 12 8 90
$btnNone = New-Btn 'Select none' 108 8 90
$btnRefresh = New-Btn 'Refresh state (read only)' 214 8 190
$btnStart = New-Btn 'START recording on checked' 12 48 230
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(200, 240, 200)
$btnStop = New-Btn 'STOP recording on checked' 252 48 230
$btnStop.BackColor = [System.Drawing.Color]::FromArgb(255, 190, 190)
$btnHalt = New-Btn 'Halt run' 492 48 90
$btnHalt.Enabled = $false
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Object System.Drawing.Point(12, 90); $lblStatus.Size = New-Object System.Drawing.Size(820, 22)
$lblStatus.Text = 'Check the units, then Start or Stop. You are asked to confirm first.'
$pnl.Controls.AddRange(@($btnAll, $btnNone, $btnRefresh, $btnStart, $btnStop, $btnHalt, $lblStatus))
$form.Controls.Add($lv)
$form.Controls.Add($pnl)

$script:halt = $false
function Set-Busy($on) {
    foreach ($b in @($btnAll, $btnNone, $btnRefresh, $btnStart, $btnStop)) { $b.Enabled = -not $on }
    $btnHalt.Enabled = $on
    if ($on) { $script:halt = $false }
}
function Set-RowResult($item, $status, $text) {
    $item.SubItems[3].Text = $text
    switch ($status) {
        'OK'      { $item.BackColor = [System.Drawing.Color]::FromArgb(200, 240, 200) }
        'Warn'    { $item.BackColor = [System.Drawing.Color]::FromArgb(255, 225, 150) }
        'Failed'  { $item.BackColor = [System.Drawing.Color]::FromArgb(255, 190, 190) }
        'NoConn'  { $item.BackColor = [System.Drawing.Color]::FromArgb(255, 245, 150) }
        'Skipped' { $item.BackColor = [System.Drawing.Color]::FromArgb(225, 225, 225) }
        default   { }
    }
}
function Wait-Ui($ms) {
    $end = [DateTime]::Now.AddMilliseconds($ms)
    while ([DateTime]::Now -lt $end) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
}

function Build-Rows {
    $lv.Items.Clear()
    $n = 0
    foreach ($ip in (Get-GoIps)) {
        $n++
        $it = New-Object System.Windows.Forms.ListViewItem("GO $n")
        [void]$it.SubItems.Add($ip); [void]$it.SubItems.Add(''); [void]$it.SubItems.Add('')
        $it.Tag = @{ IP = $ip; Name = "GO $n" }
        [void]$lv.Items.Add($it)
    }
}

function Invoke-Refresh {
    Set-Busy $true
    foreach ($it in $lv.Items) {
        if ($script:halt) { break }
        $lblStatus.Text = "Reading $($it.Tag.IP) ..."
        [System.Windows.Forms.Application]::DoEvents()
        $s = Get-GoStateText $it.Tag.IP
        $it.SubItems[2].Text = $s.Text
        if ($s.Ok) { Set-RowResult $it 'OK' 'read' } else { Set-RowResult $it 'NoConn' 'no answer' }
    }
    $lblStatus.Text = 'State refreshed. Nothing was changed.'
    Set-Busy $false
}

function Invoke-GoControl($action) {
    $start = ($action -eq 'start')
    $verb = 'STOP'; if ($start) { $verb = 'START' }
    $targets = @($lv.CheckedItems)
    if ($targets.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'No units are checked.', "$verb recording"); return }
    $nl = [Environment]::NewLine
    $names = ($targets | ForEach-Object { "$($_.Text) ($($_.Tag.IP))" }) -join ', '
    $msg = "$verb RECORDING on $($targets.Count) unit(s)?" + $nl + $nl + $names
    if (-not $start) { $msg += $nl + $nl + 'This ends the recording in progress on those units.' }
    $icon = 'Question'; if (-not $start) { $icon = 'Warning' }
    if ([System.Windows.Forms.MessageBox]::Show($form, $msg, "$verb recording", 'YesNo', $icon, 'Button2') -ne 'Yes') { return }

    Set-Busy $true
    $counts = @{ OK = 0; Warn = 0; Skipped = 0; NoConn = 0; Failed = 0 }
    foreach ($it in $targets) {
        if ($script:halt) { break }
        $ip = $it.Tag.IP
        $lblStatus.Text = "$verb $($it.Text) ($ip) ..."
        [System.Windows.Forms.Application]::DoEvents()
        $status = 'OK'; $text = ''
        $s0 = Get-GoStateText $ip
        if (-not $s0.Ok) { $status = 'NoConn'; $text = 'no answer' }
        elseif ($start -and $s0.Kind -eq 'recording') { $status = 'Skipped'; $text = 'already recording' }
        elseif ((-not $start) -and ($s0.Kind -eq 'idle')) { $status = 'Skipped'; $text = 'already stopped' }
        else {
            $cmd = '4'; if ($start) { $cmd = '3' }
            $set = Invoke-GoSet $ip $pCommand $cmd
            if (-not $set.Ok) { $status = 'Failed'; $text = "command failed ($($set.Error))" }
            else {
                $kind = 'unknown'; $txt = ''
                for ($t = 0; $t -lt 10; $t++) {
                    Wait-Ui 700
                    $s1 = Get-GoStateText $ip
                    $txt = $s1.Text; $kind = $s1.Kind
                    if ($start -and $kind -eq 'recording') { break }
                    if ((-not $start) -and $kind -eq 'idle') { break }
                    if ((-not $start) -and $kind -eq 'paused' -and $t -ge 1) {
                        # AJA: the first Stop pauses, the second Stop goes idle
                        [void](Invoke-GoSet $ip $pCommand '4')
                    }
                    if ($s1.Text -eq '(state not readable)') { break }
                }
                $it.SubItems[2].Text = $txt
                if ($start) {
                    if ($kind -eq 'recording') { $text = 'recording started' }
                    else { $status = 'Warn'; $text = "command sent; state reads '$txt' - check the unit" }
                }
                else {
                    if ($kind -eq 'idle') { $text = 'recording stopped' }
                    else { $status = 'Warn'; $text = "command sent; state reads '$txt' - check the unit" }
                }
            }
        }
        $counts[$status]++
        Set-RowResult $it $status $text
        [System.Windows.Forms.Application]::DoEvents()
    }
    $summary = "{0} done. OK: {1}   check: {2}   skipped: {3}   no answer: {4}   failed: {5}" -f $verb, $counts.OK, $counts.Warn, $counts.Skipped, $counts.NoConn, $counts.Failed
    if ($script:halt) { $summary = 'Halted. ' + $summary }
    $lblStatus.Text = $summary
    Set-Busy $false
    [void][System.Windows.Forms.MessageBox]::Show($form, $summary, "$verb recording")
}

$btnAll.Add_Click({ foreach ($it in $lv.Items) { $it.Checked = $true } })
$btnNone.Add_Click({ foreach ($it in $lv.Items) { $it.Checked = $false } })
$btnRefresh.Add_Click({ Invoke-Refresh })
$btnStart.Add_Click({ Invoke-GoControl 'start' })
$btnStop.Add_Click({ Invoke-GoControl 'stop' })
$btnHalt.Add_Click({ $script:halt = $true; $lblStatus.Text = 'Halting after the current unit...' })
$form.Add_FormClosing({ $client.Dispose() })

Build-Rows
[void]$form.ShowDialog()
$form.Dispose()
