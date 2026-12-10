<#
  GO-control.ps1 - configure and start/stop recording on AJA Ki Pro GO units.

  Units come from GOs.txt next to this script (one IP per line, "#" = comment).
  If there is no GOs.txt it uses 192.168.185.125 - 192.168.185.128.

  Usage:  powershell -ExecutionPolicy Bypass -File .\GO-control.ps1

  What it can do on the CHECKED units
    - turn each of the 4 channels on / off
    - set the encode quality (all 4 channels)
    - set the SMB server and the SMB record path (path picked from the share, can differ per unit)
    - set the clip name of each channel (per unit)
    - start / stop recording
  Units that are recording are skipped when pushing settings.
#>
param([string]$ConfigPath)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Net.Http
[System.Windows.Forms.Application]::EnableVisualStyles()

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $baseDir 'GOs.txt' }
$defaultIps = 125..128 | ForEach-Object { "192.168.185.$_" }
$defaultServer = '192.168.185.100/Vulcan'      # how the GO writes the SMB server ("server/share", no backslashes)
$pCommand = 'eParamID_TransportCommand'
$pState   = 'eParamID_TransportState'
$pMount   = 'eParamID_SMBMedia_1_Mount'
$pPath    = 'eParamID_SMBMedia_1_Path'
$maxPath  = 20                                  # the unit limits the record path to 20 characters

$h = New-Object System.Net.Http.HttpClientHandler
$h.UseProxy = $false
$client = New-Object System.Net.Http.HttpClient($h)
$client.Timeout = [TimeSpan]::FromSeconds(4)
$client.DefaultRequestHeaders.ConnectionClose = $true

#region Core logic (no GUI)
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
function Invoke-GoSet($ip, $paramId, $value, $withConfigId = $false) {
    $enc = [System.Uri]::EscapeDataString("$value")
    $url = "http://$ip/config?action=set&paramid=$paramId&value=$enc"
    if ($withConfigId) { $url += '&configid=0' }
    try   { [void]$client.GetStringAsync($url).GetAwaiter().GetResult(); return @{ Ok = $true; Error = $null } }
    catch { return @{ Ok = $false; Error = $_.Exception.GetBaseException().Message } }
}
# Sets a parameter and reads it back. Mode: exact | path (ignores leading/trailing slashes). Returns @{ State = OK|Differs|Failed; Text }
function Set-GoVerify($ip, $paramId, $value, $mode = 'exact') {
    $last = $null
    foreach ($cfg in @($false, $true)) {
        $s = Invoke-GoSet $ip $paramId $value $cfg
        if (-not $s.Ok) { $last = @{ State = 'Failed'; Text = "set failed ($($s.Error))" }; continue }
        Start-Sleep -Milliseconds 400
        $g = Invoke-GoGet $ip $paramId
        if (-not $g.Ok) { return @{ State = 'Differs'; Text = 'sent, but could not read it back' } }
        $a = "$($g.Value)".Trim(); $b = "$value".Trim()
        if ($mode -eq 'path') { $a = $a.Trim('/', '\'); $b = $b.Trim('/', '\') }
        if ($a -ceq $b) { return @{ State = 'OK'; Text = "ok ('$($g.Value)')" } }
        $last = @{ State = 'Differs'; Text = "reads back as '$($g.Value)'" }
    }
    return $last
}

function Get-GoDescriptorEnum($ip, $paramId) {
    foreach ($u in @("/descriptors?paramid=$paramId", "/config?action=getdescriptor&paramid=$paramId")) {
        try {
            $raw = $client.GetStringAsync("http://$ip$u").GetAwaiter().GetResult()
            $j = $raw | ConvertFrom-Json
            $vals = @($j[0].enum_values)
            if ($vals.Count -gt 0) { return @($vals | ForEach-Object { @{ Value = "$($_.value)"; Text = "$($_.text)" } }) }
        } catch { }
    }
    return @()
}

# "\\192.168.185.100\Vulcan" or "192.168.185.100/Vulcan" -> "192.168.185.100/Vulcan"
function Format-GoServer($t) {
    $x = ("$t").Trim() -replace '\\', '/'
    return $x.Trim('/')
}
# "VIFA\Spacecraft" -> "/VIFA/Spacecraft/"   (the unit wants /dir/dir/ ); blank stays blank
function Format-GoPath($t) {
    $x = ("$t").Trim() -replace '\\', '/'
    $x = $x.Trim('/')
    if ($x -eq '') { return '' }
    return '/' + $x + '/'
}

# Read-only look at one unit.
function Get-GoSnapshot($ip) {
    $snap = @{ Ok = $false; State = 'NO CONNECTION'; Kind = 'none'; Enabled = @('', '', '', ''); Quality = @('', '', '', ''); Clips = @('', '', '', ''); Path = ''; Mount = '' }
    $st = Invoke-GoGet $ip $pState
    if (-not $st.Ok) {
        $ping = Invoke-GoGet $ip $pMount
        if (-not $ping.Ok) { return $snap }
        $snap.Ok = $true; $snap.State = '(state not readable)'; $snap.Kind = 'unknown'
    }
    else {
        $snap.Ok = $true
        $txt = "$($st.Name)"; if ($txt -eq '') { $txt = "$($st.Value)" }
        $snap.State = $txt
        $snap.Kind = 'unknown'
        if ($st.Raw -match '(?i)record') { $snap.Kind = 'recording' }
        elseif ($st.Raw -match '(?i)paus') { $snap.Kind = 'paused' }
        elseif ($st.Raw -match '(?i)idle|stop') { $snap.Kind = 'idle' }
        elseif ($st.Raw -match '(?i)play') { $snap.Kind = 'playing' }
    }
    for ($c = 1; $c -le 4; $c++) {
        $e = Invoke-GoGet $ip "eParamID_Ch${c}Enable";               if ($e.Ok) { $snap.Enabled[$c - 1] = "$($e.Value)" }
        $q = Invoke-GoGet $ip "eParamID_Channel_${c}_Encode_Profile"; if ($q.Ok) { $snap.Quality[$c - 1] = "$($q.Name)" }
        $n = Invoke-GoGet $ip "eParamID_Channel_${c}_Clipname";       if ($n.Ok) { $snap.Clips[$c - 1] = "$($n.Value)" }
    }
    $p = Invoke-GoGet $ip $pPath;  if ($p.Ok) { $snap.Path = "$($p.Value)" }
    $m = Invoke-GoGet $ip $pMount; if ($m.Ok) { $snap.Mount = "$($m.Value)" }
    return $snap
}

# Applies the plan to one unit. Returns @{ Status = OK|Warn|Skipped|NoConn|Failed ; Text }
#   $plan = @{ Channels = @($null|'0'|'1' x4) ; Quality = $null|'3' ; Server = $null|'ip/share' ; Path = $null|'/a/b/' ; Clips = @('' x4) }
function Invoke-GoPush($ip, $plan) {
    $snap = Get-GoSnapshot $ip
    if (-not $snap.Ok) { return @{ Status = 'NoConn'; Text = 'no answer' } }
    if ($snap.Kind -eq 'recording') { return @{ Status = 'Skipped'; Text = 'recording - nothing changed' } }
    $notes = New-Object System.Collections.ArrayList
    $worst = 'OK'
    $rank = @{ OK = 0; Warn = 1; Failed = 2 }
    $rec = {
        param($label, $r)
        $s = 'OK'; if ($r.State -eq 'Differs') { $s = 'Warn' } elseif ($r.State -eq 'Failed') { $s = 'Failed' }
        [void]$notes.Add("${label}: $($r.Text)")
        if ($rank[$s] -gt $rank[$worst]) { $script:goWorst = $s } 
    }
    $script:goWorst = 'OK'
    for ($c = 1; $c -le 4; $c++) {
        $v = $plan.Channels[$c - 1]
        if ($null -ne $v -and "$v" -ne '') { & $rec "ch$c" (Set-GoVerify $ip "eParamID_Ch${c}Enable" $v) ; $worst = $script:goWorst }
    }
    if ($null -ne $plan.Quality -and "$($plan.Quality)" -ne '') {
        for ($c = 1; $c -le 4; $c++) { & $rec "ch$c quality" (Set-GoVerify $ip "eParamID_Channel_${c}_Encode_Profile" $plan.Quality); $worst = $script:goWorst }
    }
    if ($plan.Server) { & $rec 'server' (Set-GoVerify $ip $pMount $plan.Server); $worst = $script:goWorst; Start-Sleep -Milliseconds 800 }
    if ($plan.Path)   {
        if ($plan.Path.Length -gt $maxPath) { [void]$notes.Add("path: '$($plan.Path)' is longer than $maxPath characters, not set"); $script:goWorst = 'Failed'; $worst = 'Failed' }
        else { & $rec 'path' (Set-GoVerify $ip $pPath $plan.Path 'path'); $worst = $script:goWorst }
    }
    for ($c = 1; $c -le 4; $c++) {
        $n = "$($plan.Clips[$c - 1])"
        if ($n -ne '') { & $rec "ch$c clip" (Set-GoVerify $ip "eParamID_Channel_${c}_Clipname" $n); $worst = $script:goWorst }
    }
    if ($notes.Count -eq 0) { return @{ Status = 'Skipped'; Text = 'nothing to change' } }
    return @{ Status = $script:goWorst; Text = ($notes -join '; ') }
}

# Start / stop one unit's recording. Returns @{ Status ; Text ; State }
function Invoke-GoRecord($ip, $start) {
    $s0 = Get-GoSnapshot $ip
    if (-not $s0.Ok) { return @{ Status = 'NoConn'; Text = 'no answer'; State = $null } }
    if ($start -and $s0.Kind -eq 'recording') { return @{ Status = 'Skipped'; Text = 'already recording'; State = $s0.State } }
    if ((-not $start) -and $s0.Kind -eq 'idle') { return @{ Status = 'Skipped'; Text = 'already stopped'; State = $s0.State } }
    $cmd = '4'; if ($start) { $cmd = '3' }
    $set = Invoke-GoSet $ip $pCommand $cmd $false
    if (-not $set.Ok) { return @{ Status = 'Failed'; Text = "command failed ($($set.Error))"; State = $null } }
    $kind = 'unknown'; $txt = ''
    for ($t = 0; $t -lt 10; $t++) {
        Wait-Ui 700
        $s1 = Get-GoSnapshot $ip
        $txt = $s1.State; $kind = $s1.Kind
        if ($start -and $kind -eq 'recording') { break }
        if ((-not $start) -and $kind -eq 'idle') { break }
        if ((-not $start) -and $kind -eq 'paused' -and $t -ge 1) { [void](Invoke-GoSet $ip $pCommand '4' $false) }   # AJA: first Stop pauses, second goes idle
        if ($txt -eq '(state not readable)') { break }
    }
    if ($start) {
        if ($kind -eq 'recording') { return @{ Status = 'OK'; Text = 'recording started'; State = $txt } }
    }
    elseif ($kind -eq 'idle') { return @{ Status = 'OK'; Text = 'recording stopped'; State = $txt } }
    return @{ Status = 'Warn'; Text = "command sent; state reads '$txt' - check the unit"; State = $txt }
}
function Wait-Ui($ms) {
    $end = [DateTime]::Now.AddMilliseconds($ms)
    while ([DateTime]::Now -lt $end) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 50 }
}
#endregion Core logic

# ---------------- GUI ----------------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Ki Pro GO - configure and record'
$form.Size = New-Object System.Drawing.Size(1300, 800)
$form.MinimumSize = New-Object System.Drawing.Size(1100, 700)
$form.StartPosition = 'CenterScreen'

function New-Label($text, $x, $y, $w) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($x, $y); $l.Size = New-Object System.Drawing.Size($w, 20)
    return $l
}
function New-Btn($text, $x, $y, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y); $b.Size = New-Object System.Drawing.Size($w, 28)
    return $b
}


# --- list of units ---
$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'; $lv.CheckBoxes = $true; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.HideSelection = $false
$lv.Dock = 'Fill'
foreach ($c in @(@('Unit', 70), @('IP', 110), @('State', 90), @('Channels now', 130), @('Quality now', 190), @('Path now', 150), @('Path to set', 150), @('Clip names to set', 190), @('Result', 520))) { [void]$lv.Columns.Add($c[0], $c[1]) }

$pnl = New-Object System.Windows.Forms.Panel
$pnl.Dock = 'Bottom'; $pnl.Height = 292

# channels
$grpCh = New-Object System.Windows.Forms.GroupBox
$grpCh.Text = 'Channels (leave "no change" to keep a channel as it is)'
$grpCh.Location = New-Object System.Drawing.Point(8, 4); $grpCh.Size = New-Object System.Drawing.Size(1020, 52)
$cmbCh = @()
for ($c = 1; $c -le 4; $c++) {
    $x = 12 + ($c - 1) * 250
    $grpCh.Controls.Add((New-Label "Channel ${c}:" $x 22 70))
    $cb = New-Object System.Windows.Forms.ComboBox
    $cb.DropDownStyle = 'DropDownList'
    $cb.Location = New-Object System.Drawing.Point(($x + 72), 19); $cb.Size = New-Object System.Drawing.Size(150, 24)
    [void]$cb.Items.Add('no change'); [void]$cb.Items.Add('Enable (on)'); [void]$cb.Items.Add('Disable (off)')
    $cb.SelectedIndex = 0
    $grpCh.Controls.Add($cb)
    $cmbCh += $cb
}

$chkQuality = New-Object System.Windows.Forms.CheckBox
$chkQuality.Text = 'Encode quality (all 4 channels):'
$chkQuality.Location = New-Object System.Drawing.Point(14, 66); $chkQuality.Size = New-Object System.Drawing.Size(210, 22)
$cmbQuality = New-Object System.Windows.Forms.ComboBox
$cmbQuality.DropDownStyle = 'DropDownList'
$cmbQuality.Location = New-Object System.Drawing.Point(230, 64); $cmbQuality.Size = New-Object System.Drawing.Size(200, 24)
foreach ($q in @('0 - ?', '1 - ?', '2 - ?', '3 - Med-High', '4 - High')) { [void]$cmbQuality.Items.Add($q) }
$cmbQuality.SelectedIndex = 3
$lblQ = New-Label '(the list is read from a unit when the window opens)' 440 67 420

$chkServer = New-Object System.Windows.Forms.CheckBox
$chkServer.Text = 'SMB server and share:'
$chkServer.Location = New-Object System.Drawing.Point(14, 98); $chkServer.Size = New-Object System.Drawing.Size(210, 22)
$txtServer = New-Object System.Windows.Forms.TextBox
$txtServer.Location = New-Object System.Drawing.Point(230, 96); $txtServer.Size = New-Object System.Drawing.Size(300, 22)
$txtServer.Text = $defaultServer
$lblS = New-Label '(written the way the GO shows it: server/share)' 540 99 420

$chkPath = New-Object System.Windows.Forms.CheckBox
$chkPath.Text = 'SMB record path:'
$chkPath.Location = New-Object System.Drawing.Point(14, 130); $chkPath.Size = New-Object System.Drawing.Size(210, 22)
$txtPath = New-Object System.Windows.Forms.TextBox
$txtPath.Location = New-Object System.Drawing.Point(230, 128); $txtPath.Size = New-Object System.Drawing.Size(300, 22)
$btnBrowsePath = New-Btn 'Browse share...' 540 125 120
$btnApplyPath = New-Btn 'Set path on checked rows' 668 125 190
$lblP = New-Label 'Only the checked rows get the path you set. Max 20 characters including slashes.' 868 129 420

$chkClips = New-Object System.Windows.Forms.CheckBox
$chkClips.Text = 'Clip names (set per unit: double-click the "Clip names to set" cell)'
$chkClips.Location = New-Object System.Drawing.Point(14, 162); $chkClips.Size = New-Object System.Drawing.Size(520, 22)

$btnAll = New-Btn 'Select all' 14 196 90
$btnNone = New-Btn 'Select none' 110 196 90
$btnRefresh = New-Btn 'Refresh (read only)' 206 196 150
$btnPush = New-Btn 'Push settings to checked units' 364 196 220
$btnPush.Font = New-Object System.Drawing.Font($btnPush.Font, [System.Drawing.FontStyle]::Bold)
$btnHalt = New-Btn 'Halt run' 592 196 90
$btnHalt.Enabled = $false

$btnStart = New-Btn 'START recording on checked units' 14 236 250
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(200, 240, 200)
$btnStop = New-Btn 'STOP recording on checked units' 272 236 250
$btnStop.BackColor = [System.Drawing.Color]::FromArgb(255, 190, 190)

$lblStatus = New-Label 'Check the units, choose what to change, then Push. Start / Stop ask you to confirm first.' 14 270 1250

$pnl.Controls.AddRange(@($grpCh, $chkQuality, $cmbQuality, $lblQ, $chkServer, $txtServer, $lblS, $chkPath, $txtPath, $btnBrowsePath, $btnApplyPath, $lblP, $chkClips, $btnAll, $btnNone, $btnRefresh, $btnPush, $btnHalt, $btnStart, $btnStop, $lblStatus))
$form.Controls.Add($lv)
$form.Controls.Add($pnl)

$script:rows = New-Object System.Collections.ArrayList
$script:halt = $false

function Show-InputBox($title, $prompt, $default = '') {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $title; $dlg.ClientSize = New-Object System.Drawing.Size(340, 104)
    $dlg.FormBorderStyle = 'FixedDialog'; $dlg.StartPosition = 'CenterParent'; $dlg.MaximizeBox = $false; $dlg.MinimizeBox = $false
    $l = New-Label $prompt 12 10 316
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Location = New-Object System.Drawing.Point(12, 34); $tb.Size = New-Object System.Drawing.Size(316, 22)
    $tb.Text = $default
    $okBtn = New-Btn 'OK' 172 66 75; $okBtn.DialogResult = 'OK'
    $noBtn = New-Btn 'Cancel' 253 66 75; $noBtn.DialogResult = 'Cancel'
    $dlg.AcceptButton = $okBtn; $dlg.CancelButton = $noBtn
    $dlg.Controls.AddRange(@($l, $tb, $okBtn, $noBtn))
    $answer = $null
    if ($dlg.ShowDialog($form) -eq 'OK') { $answer = $tb.Text.Trim() }
    $dlg.Dispose()
    return $answer
}


#region Share browser
# Where the PC sees the recording share (the HELOs reach the same share by their own address).
$script:browseRoot = '\\192.168.185.100\Vulcan'

# Windows only shows the subfolders of a network share once this PC is logged in to it.
if (-not ('NetShare' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class NetShare {
    [StructLayout(LayoutKind.Sequential)]
    public class NETRESOURCE {
        public int dwScope = 0; public int dwType = 1; public int dwDisplayType = 0; public int dwUsage = 0;
        public string lpLocalName = null; public string lpRemoteName; public string lpComment = null; public string lpProvider = null;
    }
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    static extern int WNetAddConnection2(NETRESOURCE r, string password, string user, int flags);
    [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
    static extern int WNetCancelConnection2(string name, int flags, bool force);
    public static int Connect(string remote, string user, string password) {
        NETRESOURCE r = new NETRESOURCE();
        r.lpRemoteName = remote;
        WNetCancelConnection2(remote, 0, false);
        return WNetAddConnection2(r, password, user, 0);
    }
}
'@
}

# "\\server\share\sub\folder" -> "\\server\share"
function Get-ShareBase($path) {
    if ("$path" -match '^(\\\\[^\\]+\\[^\\]+)') { return $Matches[1] }
    return "$path"
}
$script:shResult = $null

# "\\server\share\VIFA\Spacecraft_Lift" under root "\\server\share"  ->  "/VIFA/Spacecraft_Lift"
function Get-ShareRel($root, $cur) {
    $root = "$root".TrimEnd('\')
    $cur = "$cur".TrimEnd('\')
    if (-not $cur.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $rel = $cur.Substring($root.Length).Replace('\', '/')
    if ($rel -eq '') { return '/' }
    if (-not $rel.StartsWith('/')) { $rel = '/' + $rel }
    return $rel
}

# Refreshes the list for the folder we are "in". All state lives in the $script:sh hashtable.
function Update-ShareList {
    $st = $script:sh
    $st.Lb.Items.Clear()
    $st.Need = $false
    if ($st.Cur.Length -gt $st.Root.Length) { [void]$st.Lb.Items.Add('..') }
    $found = 0
    try {
        foreach ($d in @([System.IO.Directory]::GetDirectories([string]$st.Cur) | Sort-Object)) {
            [void]$st.Lb.Items.Add([System.IO.Path]::GetFileName($d)); $found++
        }
        if ($found -eq 0 -and $st.Cur -eq $st.Root) { $st.Need = $true; [void]$st.Lb.Items.Add('(no folders shown - click "Log in...")') }
    }
    catch { $st.Need = $true; [void]$st.Lb.Items.Add('(cannot read this folder: ' + $_.Exception.Message + ')') }
    $rel = Get-ShareRel $st.Root $st.Cur
    $st.Lbl.Text = "Record path will be:   $rel"
}

function Invoke-ShareLogin {
    $st = $script:sh
    $base = Get-ShareBase $st.Root
    $cred = $null
    try { $cred = $host.UI.PromptForCredential('Log in to the share', "Sign in to $base to see its folders.", '', $base) } catch { }
    if (-not $cred) { return }
    $pw = $cred.GetNetworkCredential().Password
    $rc = [NetShare]::Connect($base, $cred.UserName, $pw)
    $pw = $null
    if ($rc -ne 0) {
        $why = (New-Object System.ComponentModel.Win32Exception([int]$rc)).Message
        [void][System.Windows.Forms.MessageBox]::Show($form, "Could not log in to $base" + [Environment]::NewLine + "Error ${rc}: $why", 'Log in')
    }
    Update-ShareList
}

function Show-ShareBrowser {
    $root = "$($script:browseRoot)".TrimEnd('\')
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = 'Pick the record folder'; $dlg.ClientSize = New-Object System.Drawing.Size(520, 520)
    $dlg.StartPosition = 'CenterParent'; $dlg.MinimizeBox = $false; $dlg.MaximizeBox = $false; $dlg.FormBorderStyle = 'FixedDialog'
    $l = New-Label 'Share to browse (as this PC sees it):' 12 10 400
    $rootBox = New-Object System.Windows.Forms.TextBox
    $rootBox.Location = New-Object System.Drawing.Point(12, 32); $rootBox.Size = New-Object System.Drawing.Size(410, 22)
    $rootBox.Text = $root
    $goBtn = New-Btn 'Go' 430 29 78
    $lbl = New-Label '' 12 62 496
    $lbl.Font = New-Object System.Drawing.Font($lbl.Font, [System.Drawing.FontStyle]::Bold)
    $lb = New-Object System.Windows.Forms.ListBox
    $lb.Location = New-Object System.Drawing.Point(12, 88); $lb.Size = New-Object System.Drawing.Size(496, 360)
    $hint = New-Label 'Double-click a folder to open it, ".." to go back up. Then click "Use this folder" to use the folder you are in.' 12 454 496
    $hint.Height = 34
    $loginBtn = New-Btn 'Log in...' 12 486 100
    $okBtn = New-Btn 'Use this folder' 292 486 130; $okBtn.DialogResult = 'OK'
    $noBtn = New-Btn 'Cancel' 430 486 78; $noBtn.DialogResult = 'Cancel'
    $dlg.AcceptButton = $okBtn; $dlg.CancelButton = $noBtn
    $dlg.Controls.AddRange(@($l, $rootBox, $goBtn, $lbl, $lb, $hint, $loginBtn, $okBtn, $noBtn))

    $script:sh = @{ Root = $root; Cur = $root; Lb = $lb; Lbl = $lbl; RootBox = $rootBox; Need = $false }

    $loginBtn.Add_Click({ Invoke-ShareLogin })
    $dlg.Add_Shown({ if ($script:sh.Need) { Invoke-ShareLogin } })
    $goBtn.Add_Click({
        $st = $script:sh
        $r = $st.RootBox.Text.Trim().TrimEnd('\')
        if ($r -eq '') { return }
        $st.Root = $r; $st.Cur = $r
        $script:browseRoot = $r
        Update-ShareList
    })
    $lb.Add_DoubleClick({
        $st = $script:sh
        $item = "$($st.Lb.SelectedItem)"
        if ($item -eq '' -or $item.StartsWith('(cannot')) { return }
        if ($item -eq '..') {
            $i = $st.Cur.LastIndexOf('\')
            if ($i -gt $st.Root.Length - 1 -and $i -ge 0) { $st.Cur = $st.Cur.Substring(0, $i) }
            if ($st.Cur.Length -lt $st.Root.Length) { $st.Cur = $st.Root }
        }
        else { $st.Cur = $st.Cur + '\' + $item }
        Update-ShareList
    })
    Update-ShareList

    $answer = $dlg.ShowDialog($form)
    $cur = $script:sh.Cur
    $rootNow = $script:sh.Root
    $dlg.Dispose()
    if ($answer -ne [System.Windows.Forms.DialogResult]::OK) { return }

    $rel = Get-ShareRel $rootNow $cur
    return $rel
}
#endregion Share browser


function Set-Busy($on) {
    foreach ($b in @($btnAll, $btnNone, $btnRefresh, $btnPush, $btnStart, $btnStop, $btnBrowsePath, $btnApplyPath)) { $b.Enabled = -not $on }
    $btnHalt.Enabled = $on
    if ($on) { $script:halt = $false }
}
function Set-RowResult($row, $status, $text) {
    $row.Item.SubItems[8].Text = $text
    switch ($status) {
        'OK'      { $row.Item.BackColor = [System.Drawing.Color]::FromArgb(200, 240, 200) }
        'Warn'    { $row.Item.BackColor = [System.Drawing.Color]::FromArgb(255, 225, 150) }
        'Failed'  { $row.Item.BackColor = [System.Drawing.Color]::FromArgb(255, 190, 190) }
        'NoConn'  { $row.Item.BackColor = [System.Drawing.Color]::FromArgb(255, 245, 150) }
        'Skipped' { $row.Item.BackColor = [System.Drawing.Color]::FromArgb(225, 225, 225) }
        default   { }
    }
}
function Update-RowColumns($row) {
    $row.Item.SubItems[6].Text = $row.Path
    $parts = @()
    for ($c = 0; $c -lt 4; $c++) { if ($row.Clips[$c] -ne '') { $parts += ("{0}:{1}" -f ($c + 1), $row.Clips[$c]) } }
    $row.Item.SubItems[7].Text = ($parts -join ' | ')
}
function Build-Rows {
    $lv.Items.Clear()
    $script:rows.Clear()
    $n = 0
    foreach ($ip in (Get-GoIps)) {
        $n++
        $it = New-Object System.Windows.Forms.ListViewItem("GO $n")
        for ($k = 0; $k -lt 8; $k++) { [void]$it.SubItems.Add('') }
        $it.SubItems[1].Text = $ip
        $row = @{ IP = $ip; Name = "GO $n"; Path = ''; Clips = @('', '', '', ''); Item = $it }
        $it.Tag = $row
        [void]$script:rows.Add($row)
        [void]$lv.Items.Add($it)
    }
}

function Show-ClipDialog($row) {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Clip names - $($row.Name)"; $dlg.ClientSize = New-Object System.Drawing.Size(420, 232)
    $dlg.StartPosition = 'CenterParent'; $dlg.FormBorderStyle = 'FixedDialog'; $dlg.MinimizeBox = $false; $dlg.MaximizeBox = $false
    $dlg.Controls.Add((New-Label 'Blank = leave that channel''s clip name unchanged (max 20 characters).' 12 10 396))
    $boxes = @()
    for ($c = 0; $c -lt 4; $c++) {
        $y = 44 + $c * 34
        $dlg.Controls.Add((New-Label "Channel $($c + 1):" 12 ($y + 3) 80))
        $tb = New-Object System.Windows.Forms.TextBox
        $tb.Location = New-Object System.Drawing.Point(96, $y); $tb.Size = New-Object System.Drawing.Size(300, 22)
        $tb.MaxLength = 20; $tb.Text = $row.Clips[$c]
        $dlg.Controls.Add($tb); $boxes += $tb
    }
    $ok = New-Btn 'OK' 236 190 80; $ok.DialogResult = 'OK'
    $no = New-Btn 'Cancel' 324 190 80; $no.DialogResult = 'Cancel'
    $dlg.Controls.AddRange(@($ok, $no)); $dlg.AcceptButton = $ok; $dlg.CancelButton = $no
    $res = $dlg.ShowDialog($form)
    $vals = @($boxes | ForEach-Object { $_.Text.Trim() })
    $dlg.Dispose()
    if ($res -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    foreach ($v in $vals) {
        if ($v -match '[\\/:*?"<>|]') { [void][System.Windows.Forms.MessageBox]::Show($form, 'Those characters are not allowed in a clip name: \ / : * ? " < > |', 'Clip names'); return $null }
    }
    return $vals
}

function Invoke-Refresh {
    Set-Busy $true
    $n = 0
    foreach ($row in $script:rows) {
        if ($script:halt) { break }
        $n++
        $lblStatus.Text = "Reading $($row.IP) ($n of $($script:rows.Count)) ..."
        [System.Windows.Forms.Application]::DoEvents()
        $s = Get-GoSnapshot $row.IP
        if (-not $s.Ok) { $row.Item.SubItems[2].Text = 'NO CONNECTION'; Set-RowResult $row 'NoConn' 'no answer'; continue }
        $row.Item.SubItems[2].Text = $s.State
        $ch = @()
        for ($c = 0; $c -lt 4; $c++) {
            $st = '?'; if ($s.Enabled[$c] -eq '1') { $st = 'on' } elseif ($s.Enabled[$c] -eq '0') { $st = 'off' }
            $ch += ("{0}:{1}" -f ($c + 1), $st)
        }
        $row.Item.SubItems[3].Text = ($ch -join ' ')
        $row.Item.SubItems[4].Text = (($s.Quality | Where-Object { $_ -ne '' } | Group-Object | ForEach-Object { $_.Name }) -join ' / ')
        $row.Item.SubItems[5].Text = $s.Path
        Set-RowResult $row 'OK' ("read. server: $($s.Mount)   clips: " + ($s.Clips -join ' | '))
    }
    $lblStatus.Text = 'Refreshed. Nothing was changed.'
    Set-Busy $false
}

function Invoke-PushUnits {
    $targets = @($lv.CheckedItems | ForEach-Object { $_.Tag })
    if ($targets.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'No units are checked.', 'Push'); return }
    $nl = [Environment]::NewLine
    $lines = @()
    $chanPlan = @($null, $null, $null, $null)
    for ($c = 0; $c -lt 4; $c++) {
        if ($cmbCh[$c].SelectedIndex -eq 1) { $chanPlan[$c] = '1'; $lines += "Channel $($c + 1): ENABLE" }
        elseif ($cmbCh[$c].SelectedIndex -eq 2) { $chanPlan[$c] = '0'; $lines += "Channel $($c + 1): DISABLE" }
    }
    $quality = $null
    if ($chkQuality.Checked) {
        $quality = ("$($cmbQuality.SelectedItem)" -split ' - ')[0].Trim()
        if ($quality -notmatch '^\d+$') { [void][System.Windows.Forms.MessageBox]::Show($form, 'Pick an encode quality.', 'Push'); return }
        $lines += "Encode quality (all channels): $($cmbQuality.SelectedItem)"
    }
    $server = $null
    if ($chkServer.Checked) {
        $server = Format-GoServer $txtServer.Text
        if ($server -eq '') { [void][System.Windows.Forms.MessageBox]::Show($form, 'Enter the SMB server and share.', 'Push'); return }
        $lines += "SMB server and share: $server"
    }
    if ($chkPath.Checked) {
        $withPath = @($targets | Where-Object { $_.Path -ne '' })
        if ($withPath.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, "None of the checked units has a record path. Pick a path, check the units, click 'Set path on checked rows', or untick 'SMB record path'.", 'Push'); return }
        $tooLong = @($withPath | Where-Object { $_.Path.Length -gt $maxPath })
        if ($tooLong.Count -gt 0) { [void][System.Windows.Forms.MessageBox]::Show($form, ("The GO limits the record path to $maxPath characters. Too long on: " + (($tooLong | ForEach-Object { "$($_.Name) $($_.Path)" }) -join ', ')), 'Push'); return }
        foreach ($g in ($withPath | Group-Object { $_.Path } | Sort-Object Name)) {
            $lines += "SMB record path $($g.Name)  ->  " + (($g.Group | ForEach-Object { $_.Name }) -join ', ')
        }
        $noPath = @($targets | Where-Object { $_.Path -eq '' })
        if ($noPath.Count -gt 0) { $lines += 'Record path NOT changed on: ' + (($noPath | ForEach-Object { $_.Name }) -join ', ') }
    }
    if ($chkClips.Checked) {
        $withClips = @($targets | Where-Object { (($_.Clips -join '') -ne '') })
        if ($withClips.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'None of the checked units has clip names set. Double-click a unit''s "Clip names to set" cell, or untick Clip names.', 'Push'); return }
        $lines += "Clip names on $($withClips.Count) unit(s) (shown in the list)"
    }
    if ($lines.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'Nothing selected to push.', 'Push'); return }
    $msg = "Push to $($targets.Count) unit(s):" + $nl + $nl + '  - ' + ($lines -join ($nl + '  - ')) + $nl + $nl + 'Units that are recording are skipped.' + $nl + $nl + 'Continue?'
    if ([System.Windows.Forms.MessageBox]::Show($form, $msg, 'Push settings', 'YesNo', 'Question', 'Button2') -ne 'Yes') { return }

    Set-Busy $true
    $counts = @{ OK = 0; Warn = 0; Skipped = 0; NoConn = 0; Failed = 0 }
    $n = 0
    foreach ($row in $targets) {
        if ($script:halt) { break }
        $n++
        $lblStatus.Text = ("Pushing {0} of {1}: {2} ({3})" -f $n, $targets.Count, $row.Name, $row.IP)
        [System.Windows.Forms.Application]::DoEvents()
        $plan = @{ Channels = $chanPlan; Quality = $quality; Server = $server; Path = $null; Clips = @('', '', '', '') }
        if ($chkPath.Checked -and $row.Path -ne '') { $plan.Path = $row.Path }
        if ($chkClips.Checked) { $plan.Clips = $row.Clips }
        $res = Invoke-GoPush $row.IP $plan
        $counts[$res.Status]++
        Set-RowResult $row $res.Status $res.Text
        [System.Windows.Forms.Application]::DoEvents()
    }
    $summary = "Done. OK: {0}   differs: {1}   skipped: {2}   no answer: {3}   failed: {4}" -f $counts.OK, $counts.Warn, $counts.Skipped, $counts.NoConn, $counts.Failed
    if ($script:halt) { $summary = 'Halted. ' + $summary }
    $lblStatus.Text = $summary
    Set-Busy $false
    [void][System.Windows.Forms.MessageBox]::Show($form, $summary + $nl + $nl + 'Details are in the Result column.', 'Push finished')
}

function Invoke-GoControl($action) {
    $start = ($action -eq 'start')
    $verb = 'STOP'; if ($start) { $verb = 'START' }
    $targets = @($lv.CheckedItems | ForEach-Object { $_.Tag })
    if ($targets.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'No units are checked.', "$verb recording"); return }
    $nl = [Environment]::NewLine
    $names = ($targets | ForEach-Object { "$($_.Name) ($($_.IP))" }) -join ', '
    $msg = "$verb RECORDING on $($targets.Count) unit(s)?" + $nl + $nl + $names
    if (-not $start) { $msg += $nl + $nl + 'This ends the recording in progress on those units.' }
    $icon = 'Question'; if (-not $start) { $icon = 'Warning' }
    if ([System.Windows.Forms.MessageBox]::Show($form, $msg, "$verb recording", 'YesNo', $icon, 'Button2') -ne 'Yes') { return }

    Set-Busy $true
    $counts = @{ OK = 0; Warn = 0; Skipped = 0; NoConn = 0; Failed = 0 }
    foreach ($row in $targets) {
        if ($script:halt) { break }
        $lblStatus.Text = "$verb $($row.Name) ($($row.IP)) ..."
        [System.Windows.Forms.Application]::DoEvents()
        $res = Invoke-GoRecord $row.IP $start
        if ($res.State) { $row.Item.SubItems[2].Text = $res.State }
        $counts[$res.Status]++
        Set-RowResult $row $res.Status $res.Text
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
$btnPush.Add_Click({ Invoke-PushUnits })
$btnStart.Add_Click({ Invoke-GoControl 'start' })
$btnStop.Add_Click({ Invoke-GoControl 'stop' })
$btnHalt.Add_Click({ $script:halt = $true; $lblStatus.Text = 'Halting after the current unit...' })
$btnBrowsePath.Add_Click({
    $r = Show-ShareBrowser
    if ($r) { $txtPath.Text = (Format-GoPath $r); $chkPath.Checked = $true }
})
$btnApplyPath.Add_Click({
    $pp = Format-GoPath $txtPath.Text
    if ($pp -eq '') { [void][System.Windows.Forms.MessageBox]::Show($form, 'Type or browse a record path first.', 'Record path'); return }
    if ($pp.Length -gt $maxPath) { [void][System.Windows.Forms.MessageBox]::Show($form, "'$pp' is $($pp.Length) characters. The GO allows $maxPath at most (including the slashes).", 'Record path'); return }
    if ($lv.CheckedItems.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show($form, 'Check the units that should get this path first.', 'Record path'); return }
    $n = 0
    foreach ($it in $lv.CheckedItems) { $it.Tag.Path = $pp; Update-RowColumns $it.Tag; $n++ }
    $chkPath.Checked = $true
    $lblStatus.Text = "Record path $pp set on $n checked unit(s)."
})
$lv.Add_DoubleClick({
    $hit = $lv.HitTest($lv.PointToClient([System.Windows.Forms.Control]::MousePosition))
    if (-not $hit.Item) { return }
    $row = $hit.Item.Tag
    $col = -1; if ($hit.SubItem) { $col = $hit.Item.SubItems.IndexOf($hit.SubItem) }
    if ($col -eq 6) {
        $new = Show-InputBox 'Record path' ("Record path for $($row.Name)  (blank = leave unchanged):") $row.Path
        if ($null -eq $new) { return }
        $pp = Format-GoPath $new
        if ($pp.Length -gt $maxPath) { [void][System.Windows.Forms.MessageBox]::Show($form, "'$pp' is $($pp.Length) characters. The GO allows $maxPath at most.", 'Record path'); return }
        $row.Path = $pp; Update-RowColumns $row; $hit.Item.Checked = $true
    }
    elseif ($col -eq 7 -or $col -eq 0) {
        $vals = Show-ClipDialog $row
        if ($null -eq $vals) { return }
        $row.Clips = $vals; Update-RowColumns $row; $hit.Item.Checked = $true; $chkClips.Checked = $true
    }
})
$form.Add_FormClosing({ $client.Dispose() })
$form.Add_Shown({
    # learn the encode-quality choices from the first unit that answers
    $lblStatus.Text = 'Reading the encode-quality choices from a unit ...'
    [System.Windows.Forms.Application]::DoEvents()
    foreach ($row in $script:rows) {
        $vals = @(Get-GoDescriptorEnum $row.IP 'eParamID_Channel_1_Encode_Profile')
        if ($vals.Count -gt 0) {
            $cmbQuality.Items.Clear()
            foreach ($v in $vals) { [void]$cmbQuality.Items.Add("$($v.Value) - $($v.Text)") }
            $idx = $cmbQuality.FindString('3 - ')
            if ($idx -ge 0) { $cmbQuality.SelectedIndex = $idx } else { $cmbQuality.SelectedIndex = 0 }
            $lblQ.Text = "(choices read from $($row.IP))"
            break
        }
    }
    $lblStatus.Text = 'Check the units, choose what to change, then Push. Start / Stop ask you to confirm first.'
})

Build-Rows
[void]$form.ShowDialog()
$form.Dispose()
