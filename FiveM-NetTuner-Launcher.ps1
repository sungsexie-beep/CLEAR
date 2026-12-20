# ============================================================
#  FiveM NetTuner Launcher
#  - ตรวจสอบเวอร์ชันใหม่จาก version.json บนอินเทอร์เน็ต
#  - ดาวน์โหลด + ตรวจความถูกต้อง (SHA-256 + ตรวจไวยากรณ์สคริปต์) ก่อนแทนที่ไฟล์เดิม
#  - สำรองเวอร์ชันเก่าไว้ในโฟลเดอร์ backup และย้อนกลับได้
#  - เปิดโปรแกรมหลัก (FiveM-NetTuner.ps1)
#  รันด้วย Windows PowerShell 5.1 (ไม่ต้องใช้สิทธิ์ Administrator)
# ============================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$ErrorActionPreference = 'Stop'
trap {
    $m = ($_ | Out-String)
    try { Set-Content -Path (Join-Path $env:TEMP 'FiveM-NetTuner-launcher-error.txt') -Value $m -Encoding UTF8 } catch {}
    [void][System.Windows.Forms.MessageBox]::Show($m, 'FiveM NetTuner Launcher - เกิดข้อผิดพลาด')
    exit 1
}

try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
$ProgressPreference = 'SilentlyContinue'

# เวอร์ชันของ Launcher (ใช้เทียบตอนอัปเดตตัวเอง ห้ามลบ/เปลี่ยนรูปแบบบรรทัดนี้)
$LauncherVersion = '1.1.0'
# ที่อยู่ version.json เริ่มต้น (ผู้ใช้ไม่ต้องตั้งเอง ไม่ต้องมี launcher.config.json ก็ใช้งานได้)
$DefaultUpdateUrl = 'https://raw.githubusercontent.com/sungsexie-beep/CLEAR/main/version.json'
$SelfPath = $PSCommandPath
$script:relaunching = $false

$Root = $PSScriptRoot
if (-not $Root -and $MyInvocation.MyCommand.Path) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $Root) { $Root = [AppDomain]::CurrentDomain.BaseDirectory.TrimEnd('\') }
if (-not $Root) { $Root = (Get-Location).Path }
$AppFile    = Join-Path $Root 'FiveM-NetTuner.ps1'
$ConfigFile = Join-Path $Root 'launcher.config.json'
$BackupDir  = Join-Path $Root 'backup'
$KeepBackups = 5

# ============================================================
#  ฟังก์ชันหลัก
# ============================================================
function Get-LocalVersion {
    if (-not (Test-Path $AppFile)) { return $null }
    $txt = [IO.File]::ReadAllText($AppFile, [Text.Encoding]::UTF8)
    $m = [regex]::Match($txt, '(?m)^\s*\$AppVersion\s*=\s*''(\d+(\.\d+){1,3})''')
    if ($m.Success) { return [version]$m.Groups[1].Value }
    return [version]'0.0.0'
}

function Get-VersionFromFile([string]$path) {
    $txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $m = [regex]::Match($txt, '(?m)^\s*\$AppVersion\s*=\s*''(\d+(\.\d+){1,3})''')
    if ($m.Success) { return [version]$m.Groups[1].Value }
    return $null
}

# แฮช SHA-256 ของ "เนื้อหา" (ตัด BOM + แปลง CRLF เป็น LF) กันค่าเพี้ยนจากการขึ้นบรรทัดต่างกัน
function Get-ContentHash([string]$path) {
    $t = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $t = $t.TrimStart([char]0xFEFF) -replace "`r`n", "`n"
    $sha = [Security.Cryptography.SHA256]::Create()
    $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($t))
    return ([BitConverter]::ToString($bytes)).Replace('-', '').ToLower()
}

function Load-Config {
    $cfg = [pscustomobject]@{ UpdateUrl = $DefaultUpdateUrl; AutoCheck = $true; AutoUpdate = $false; AutoLaunch = $false }
    if (Test-Path $ConfigFile) {
        try {
            $j = ([IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8)).TrimStart([char]0xFEFF) | ConvertFrom-Json
            foreach ($k in 'UpdateUrl', 'AutoCheck', 'AutoUpdate', 'AutoLaunch') {
                if ($null -ne $j.$k) {
                    if (($k -eq 'UpdateUrl') -and (-not [string]$j.$k)) { continue }
                    $cfg.$k = $j.$k
                }
            }
        } catch {}
    }
    return $cfg
}

function Save-Config {
    $script:cfg | ConvertTo-Json | Set-Content -Path $ConfigFile -Encoding UTF8
}

function Test-HttpsUrl([string]$u) { return ($u -match '^https://[^\s]+$') }

function Get-RemoteInfo {
    $u = $script:cfg.UpdateUrl.Trim()
    if (-not (Test-HttpsUrl $u)) { throw 'ที่อยู่ version.json ต้องขึ้นต้นด้วย https://' }
    $sep = '?'; if ($u.Contains('?')) { $sep = '&' }
    $resp = Invoke-WebRequest -Uri ($u + $sep + 't=' + [DateTime]::UtcNow.Ticks) -UseBasicParsing -TimeoutSec 12
    $txt = [string]$resp.Content
    $info = $txt.TrimStart([char]0xFEFF) | ConvertFrom-Json
    if (-not $info.version -or -not $info.url -or -not $info.sha256) { throw 'version.json ไม่ครบ (ต้องมี version, url, sha256)' }
    $null = [version]$info.version
    if (-not (Test-HttpsUrl ([string]$info.url))) { throw 'url ของไฟล์โปรแกรมต้องขึ้นต้นด้วย https://' }
    return $info
}

function Install-Update($info) {
    $tmp = Join-Path $env:TEMP ('FiveM-NetTuner-update-' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        Set-Progress 25 'กำลังดาวน์โหลดไฟล์อัปเดต...'
        Invoke-WebRequest -Uri ([string]$info.url) -OutFile $tmp -UseBasicParsing -TimeoutSec 60

        Set-Progress 50 'กำลังตรวจสอบความถูกต้องของไฟล์ (SHA-256)...'
        $got = Get-ContentHash $tmp
        if ($got -ne ([string]$info.sha256).Trim().ToLower()) { throw 'ค่า SHA-256 ไม่ตรงกับ version.json (ไฟล์เสียหรือถูกเปลี่ยน) ยกเลิกการอัปเดต' }

        # บังคับเป็น UTF-8 with BOM เพื่อให้ Windows PowerShell 5.1 อ่านภาษาไทยถูกต้อง
        $txt = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
        [IO.File]::WriteAllText($tmp, $txt, (New-Object Text.UTF8Encoding($true)))

        Set-Progress 65 'กำลังตรวจไวยากรณ์สคริปต์ใหม่...'
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { throw ('ไฟล์ใหม่มีข้อผิดพลาดไวยากรณ์ จึงไม่ติดตั้ง: ' + $errs[0].Message) }
        $v = Get-VersionFromFile $tmp
        if ((-not $v) -or ($v -ne [version]$info.version)) { throw 'เวอร์ชันในไฟล์ไม่ตรงกับ version.json ยกเลิกการอัปเดต' }

        Set-Progress 80 'กำลังสำรองเวอร์ชันเดิมแล้วติดตั้งเวอร์ชันใหม่...'
        if (Test-Path $AppFile) {
            if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
            $old = Get-LocalVersion
            $name = 'FiveM-NetTuner-v{0}-{1}.ps1' -f $old, (Get-Date).ToString('yyyyMMdd-HHmmss')
            Copy-Item -Path $AppFile -Destination (Join-Path $BackupDir $name) -Force
            Get-ChildItem -Path $BackupDir -Filter 'FiveM-NetTuner-v*.ps1' | Sort-Object LastWriteTime -Descending |
                Select-Object -Skip $KeepBackups | Remove-Item -Force -ErrorAction SilentlyContinue
        }
        Copy-Item -Path $tmp -Destination $AppFile -Force
        Set-Progress 100 ('อัปเดตเป็นเวอร์ชัน ' + $info.version + ' เรียบร้อยแล้ว')
    }
    finally {
        if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Start-App {
    if (-not (Test-Path $AppFile)) {
        [void][System.Windows.Forms.MessageBox]::Show('ไม่พบไฟล์ FiveM-NetTuner.ps1 ในโฟลเดอร์เดียวกับ Launcher', 'ไม่พบโปรแกรม')
        return
    }
    Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -STA -File "{0}"' -f $AppFile) -WorkingDirectory $Root
    $form.Close()
}

# ============================================================
#  หน้าต่าง Launcher (ธีมม่วงเข้ม)
# ============================================================
function RGB([int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($r, $g, $b) }
$cBg    = RGB 20 14 36
$cCard  = RGB 36 27 64
$cInput = RGB 48 38 84
$cText  = RGB 237 233 254
$cMuted = RGB 167 160 196
$cAccent = RGB 139 92 246
$cLine  = RGB 62 50 100

$installed = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name })
$fontName = 'Segoe UI'
foreach ($cand in @('Sarabun', 'Noto Sans Thai', 'Prompt', 'Leelawadee UI')) {
    if ($installed -contains $cand) { $fontName = $cand; break }
}
$fBase  = New-Object System.Drawing.Font($fontName, 9)
$fBold  = New-Object System.Drawing.Font($fontName, 9, [System.Drawing.FontStyle]::Bold)
$fTitle = New-Object System.Drawing.Font($fontName, 18, [System.Drawing.FontStyle]::Bold)
$fSmall = New-Object System.Drawing.Font($fontName, 8.5)

function Ctl($type, $x, $y, $w, $h, $text) {
    $c = New-Object ("System.Windows.Forms.$type")
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    if ($text) { $c.Text = $text }
    $c
}

function Btn($text, $x, $y, $w, $h, [bool]$primary = $false) {
    $b = Ctl 'Button' $x $y $w $h $text
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderSize = 1
    $b.Font = $fBase
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($primary) {
        $b.BackColor = (RGB 124 58 237); $b.ForeColor = [System.Drawing.Color]::White
        $b.FlatAppearance.BorderColor = (RGB 124 58 237)
        $b.FlatAppearance.MouseOverBackColor = (RGB 139 92 246)
        $b.Font = $fBold
    } else {
        $b.BackColor = $cInput; $b.ForeColor = $cText
        $b.FlatAppearance.BorderColor = $cLine
        $b.FlatAppearance.MouseOverBackColor = (RGB 66 53 110)
    }
    $b
}

$script:cfg = Load-Config
$script:remote = $null
$script:updateAvailable = $false

$form = New-Object System.Windows.Forms.Form
$form.Text = 'FiveM NetTuner Launcher'
$form.ClientSize = New-Object System.Drawing.Size(560, 490)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = $cBg
$form.ForeColor = $cText
$form.Font = $fBase

$lblTitle = Ctl 'Label' 24 16 400 36 'FiveM NetTuner'
$lblTitle.Font = $fTitle
$form.Controls.Add($lblTitle)
$lblSub = Ctl 'Label' 27 54 400 20 'Launcher - ตรวจสอบและติดตั้งอัปเดตให้อัตโนมัติ'
$lblSub.ForeColor = $cMuted
$form.Controls.Add($lblSub)

# การ์ดสถานะ
$card = Ctl 'Panel' 24 84 512 118
$card.BackColor = $cCard
$form.Controls.Add($card)
$l1 = Ctl 'Label' 16 14 150 20 'เวอร์ชันที่ติดตั้ง:'; $l1.ForeColor = $cMuted; $card.Controls.Add($l1)
$lblLocal = Ctl 'Label' 180 14 300 20 '-'; $lblLocal.Font = $fBold; $card.Controls.Add($lblLocal)
$l2 = Ctl 'Label' 16 40 150 20 'เวอร์ชันล่าสุด:'; $l2.ForeColor = $cMuted; $card.Controls.Add($l2)
$lblRemote = Ctl 'Label' 180 40 300 20 '-'; $lblRemote.Font = $fBold; $card.Controls.Add($lblRemote)
$lblStatus = Ctl 'Label' 16 70 480 40 'พร้อม'
$lblStatus.AutoSize = $false
$lblStatus.Size = New-Object System.Drawing.Size(480, 40)
$card.Controls.Add($lblStatus)

# แถบความคืบหน้า
$track = Ctl 'Panel' 24 212 512 6
$track.BackColor = $cInput
$form.Controls.Add($track)
$fill = Ctl 'Panel' 0 0 0 6
$fill.BackColor = $cAccent
$track.Controls.Add($fill)

# รายละเอียดอัปเดต
$lblNotes = Ctl 'Label' 24 230 400 20 'รายละเอียดเวอร์ชันใหม่:'
$lblNotes.ForeColor = $cMuted
$form.Controls.Add($lblNotes)
$txtNotes = Ctl 'TextBox' 24 252 512 64
$txtNotes.Multiline = $true; $txtNotes.ReadOnly = $true; $txtNotes.ScrollBars = 'Vertical'
$txtNotes.BorderStyle = 'FixedSingle'; $txtNotes.BackColor = $cInput; $txtNotes.ForeColor = $cText
$form.Controls.Add($txtNotes)

# ตั้งค่า
$lblUrl = Ctl 'Label' 24 328 400 20 'ที่อยู่ไฟล์ version.json (ต้องขึ้นต้นด้วย https://):'
$lblUrl.ForeColor = $cMuted
$form.Controls.Add($lblUrl)
$txtUrl = Ctl 'TextBox' 24 350 396 26 $script:cfg.UpdateUrl
$txtUrl.BorderStyle = 'FixedSingle'; $txtUrl.BackColor = $cInput; $txtUrl.ForeColor = $cText
$form.Controls.Add($txtUrl)
$btnSaveUrl = Btn 'บันทึก' 428 348 108 30
$form.Controls.Add($btnSaveUrl)

$chkAuto = Ctl 'CheckBox' 24 388 190 24 'ตรวจอัปเดตตอนเปิด'
$chkAuto.Checked = [bool]$script:cfg.AutoCheck
$chkAutoUpd = Ctl 'CheckBox' 214 388 150 24 'อัปเดตอัตโนมัติ'
$chkAutoUpd.Checked = [bool]$script:cfg.AutoUpdate
$chkAutoRun = Ctl 'CheckBox' 364 388 180 24 'เปิดโปรแกรมต่ออัตโนมัติ'
$chkAutoRun.Checked = [bool]$script:cfg.AutoLaunch
foreach ($c in $chkAuto, $chkAutoUpd, $chkAutoRun) { $form.Controls.Add($c) }

# ปุ่มหลัก
$btnCheck    = Btn 'ตรวจอัปเดต'        24  430 116 40
$btnUpdate   = Btn 'อัปเดตเดี๋ยวนี้'    148 430 116 40
$btnRollback = Btn 'ย้อนกลับเวอร์ชัน'   272 430 116 40
$btnLaunch   = Btn 'เปิดโปรแกรม'        396 430 140 40 $true
foreach ($b in $btnCheck, $btnUpdate, $btnRollback, $btnLaunch) { $form.Controls.Add($b) }
$btnUpdate.Enabled = $false

# ---------- ตัวช่วย UI ----------
function Set-Progress([int]$pct, [string]$text) {
    $fill.Width = [int]($track.Width * $pct / 100)
    if ($text) { $lblStatus.Text = $text }
    [System.Windows.Forms.Application]::DoEvents()
}

function Set-Busy([bool]$busy) {
    foreach ($b in $btnCheck, $btnUpdate, $btnRollback, $btnLaunch, $btnSaveUrl) { $b.Enabled = (-not $busy) }
    if ($busy) { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor } else { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
    if (-not $busy) { $btnUpdate.Enabled = $script:updateAvailable }
    [System.Windows.Forms.Application]::DoEvents()
}

function Show-LocalVersion {
    $v = Get-LocalVersion
    if ($v) { $lblLocal.Text = $v.ToString() } else { $lblLocal.Text = 'ไม่พบไฟล์โปรแกรม' }
}

function Invoke-Check {
    $script:updateAvailable = $false
    $lblRemote.Text = '-'
    $txtNotes.Text = ''
    Show-LocalVersion
    if (-not (Test-HttpsUrl $script:cfg.UpdateUrl.Trim())) {
        Set-Progress 0 'ยังไม่ได้ตั้งที่อยู่ version.json - ใส่ที่อยู่ด้านล่างแล้วกด "บันทึก" (ถ้าไม่ต้องการอัปเดตก็กด "เปิดโปรแกรม" ได้เลย)'
        return
    }
    Set-Busy $true
    try {
        Set-Progress 10 'กำลังตรวจสอบเวอร์ชันล่าสุด...'
        $info = Get-RemoteInfo
        if (Update-LauncherSelf $info) {
            $script:relaunching = $true
            Start-Process -FilePath 'powershell.exe' -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{0}"' -f $SelfPath)
            $form.Close()
            return
        }
        $script:remote = $info
        $lblRemote.Text = [string]$info.version
        if ($info.notes) { $txtNotes.Text = (([string]$info.notes) -replace "`r?`n", "`r`n") }
        $local = Get-LocalVersion
        if ((-not $local) -or ([version]$info.version -gt $local)) {
            $script:updateAvailable = $true
            Set-Progress 0 'มีเวอร์ชันใหม่! กด "อัปเดตเดี๋ยวนี้" เพื่อติดตั้ง'
        } else {
            Set-Progress 100 'คุณใช้เวอร์ชันล่าสุดอยู่แล้ว'
        }
    } catch {
        Set-Progress 0 ('ตรวจสอบอัปเดตไม่ได้: ' + $_.Exception.Message + ' (ยังเปิดโปรแกรมเวอร์ชันเดิมได้ตามปกติ)')
    }
    Set-Busy $false
}

function Invoke-Update {
    if (-not $script:remote) { return $false }
    Set-Busy $true
    $ok = $false
    try {
        Install-Update $script:remote
        $script:updateAvailable = $false
        $ok = $true
    } catch {
        Set-Progress 0 ('อัปเดตไม่สำเร็จ: ' + $_.Exception.Message + ' (ไฟล์เดิมยังไม่ถูกแก้ไข)')
    }
    Show-LocalVersion
    Set-Busy $false
    return $ok
}

# ---------- อัปเดตตัว Launcher เอง (ถ้า version.json มี launcher_version ใหม่กว่า) ----------
function Update-LauncherSelf($info) {
    if (-not ($info.launcher_url -and $info.launcher_sha256 -and $info.launcher_version)) { return $false }
    if ((-not $SelfPath) -or (-not $SelfPath.ToLower().EndsWith('.ps1'))) { return $false }
    try { if ([version][string]$info.launcher_version -le [version]$LauncherVersion) { return $false } } catch { return $false }
    if (-not (Test-HttpsUrl ([string]$info.launcher_url))) { return $false }
    $tmp = Join-Path $env:TEMP ('FiveM-NetTuner-launcher-' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        Set-Progress 15 'กำลังอัปเดตตัว Launcher...'
        Invoke-WebRequest -Uri ([string]$info.launcher_url) -OutFile $tmp -UseBasicParsing -TimeoutSec 60
        if ((Get-ContentHash $tmp) -ne ([string]$info.launcher_sha256).Trim().ToLower()) { return $false }
        $txt = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
        [IO.File]::WriteAllText($tmp, $txt, (New-Object Text.UTF8Encoding($true)))
        $tokens = $null; $errs = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count -gt 0) { return $false }
        $m = [regex]::Match($txt, '(?m)^\s*\$LauncherVersion\s*=\s*''(\d+(\.\d+){1,3})''')
        if ((-not $m.Success) -or ([version]$m.Groups[1].Value -ne [version][string]$info.launcher_version)) { return $false }
        Copy-Item -Path $SelfPath -Destination ($SelfPath + '.bak') -Force
        Copy-Item -Path $tmp -Destination $SelfPath -Force
        return $true
    } catch { return $false }
    finally { if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue } }
}

# ---------- ทางลัดบนเดสก์ท็อป ----------
function New-DesktopShortcut {
    if ((-not $SelfPath) -or (-not $SelfPath.ToLower().EndsWith('.ps1'))) { return $false }
    try {
        $lnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'FiveM NetTuner.lnk'
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($lnk)
        $sc.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $sc.Arguments = ('-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "{0}"' -f $SelfPath)
        $sc.WorkingDirectory = $Root
        $sc.Description = 'FiveM NetTuner'
        $sc.Save()
        return $true
    } catch { return $false }
}

function Offer-Shortcut {
    $ans = [System.Windows.Forms.MessageBox]::Show('สร้างทางลัด "FiveM NetTuner" บนเดสก์ท็อปไหม? (ดับเบิลคลิกครั้งต่อไปจะตรวจอัปเดตแล้วเปิดโปรแกรมให้)', 'ติดตั้งเสร็จแล้ว', 'YesNo', 'Question')
    if ($ans -eq 'Yes') {
        if (-not (New-DesktopShortcut)) { [void][System.Windows.Forms.MessageBox]::Show('สร้างทางลัดไม่สำเร็จ', 'ทางลัด') }
    }
}

# ---------- เหตุการณ์ปุ่ม ----------
$btnCheck.Add_Click({ Invoke-Check })

$btnUpdate.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show("ติดตั้งเวอร์ชัน $($script:remote.version) ?`r`n(สำรองเวอร์ชันเดิมไว้ในโฟลเดอร์ backup ให้อัตโนมัติ)", 'ยืนยันการอัปเดต', 'YesNo', 'Question')
    if ($ans -eq 'Yes') { [void](Invoke-Update) }
})

$btnRollback.Add_Click({
    $last = $null
    if (Test-Path $BackupDir) {
        $last = Get-ChildItem -Path $BackupDir -Filter 'FiveM-NetTuner-v*.ps1' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    if (-not $last) { [void][System.Windows.Forms.MessageBox]::Show('ยังไม่มีไฟล์สำรองในโฟลเดอร์ backup', 'ย้อนกลับเวอร์ชัน'); return }
    $ans = [System.Windows.Forms.MessageBox]::Show("ย้อนกลับไปใช้ไฟล์นี้ใช่หรือไม่?`r`n$($last.Name)", 'ย้อนกลับเวอร์ชัน', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    try {
        $keep = 'FiveM-NetTuner-v{0}-{1}-before-rollback.ps1' -f (Get-LocalVersion), (Get-Date).ToString('yyyyMMdd-HHmmss')
        if (Test-Path $AppFile) { Copy-Item -Path $AppFile -Destination (Join-Path $BackupDir $keep) -Force }
        Copy-Item -Path $last.FullName -Destination $AppFile -Force
        Show-LocalVersion
        Set-Progress 100 ('ย้อนกลับเป็นเวอร์ชัน ' + $lblLocal.Text + ' แล้ว')
    } catch { Set-Progress 0 ('ย้อนกลับไม่สำเร็จ: ' + $_.Exception.Message) }
})

$btnLaunch.Add_Click({ Start-App })

$btnSaveUrl.Add_Click({
    $u = $txtUrl.Text.Trim()
    if ($u -and -not (Test-HttpsUrl $u)) {
        [void][System.Windows.Forms.MessageBox]::Show('ที่อยู่ต้องขึ้นต้นด้วย https://', 'ที่อยู่ไม่ถูกต้อง'); return
    }
    $script:cfg.UpdateUrl = $u
    Save-Config
    Set-Progress 0 'บันทึกที่อยู่แล้ว - กด "ตรวจอัปเดต" เพื่อทดสอบ'
})

$chkAuto.Add_CheckedChanged({ $script:cfg.AutoCheck = $chkAuto.Checked; Save-Config })
$chkAutoUpd.Add_CheckedChanged({ $script:cfg.AutoUpdate = $chkAutoUpd.Checked; Save-Config })
$chkAutoRun.Add_CheckedChanged({ $script:cfg.AutoLaunch = $chkAutoRun.Checked; Save-Config })

# ---------- เริ่มทำงานหลังหน้าต่างแสดง ----------
$form.Add_Shown({
    Show-LocalVersion
    $firstRun = (-not (Test-Path $AppFile))
    if ($firstRun) { Set-Progress 0 'ยังไม่ได้ติดตั้งโปรแกรมหลัก กำลังดาวน์โหลดและติดตั้งให้ (ต้องต่ออินเทอร์เน็ต)...' }
    if ($script:cfg.AutoCheck -or $firstRun) { Invoke-Check } else { Set-Progress 0 'พร้อม - กด "ตรวจอัปเดต" หรือ "เปิดโปรแกรม"' }
    if ($script:relaunching) { return }
    if ($script:updateAvailable -and ($script:cfg.AutoUpdate -or $firstRun)) {
        $ok = Invoke-Update
        if ($ok -and $firstRun) { Offer-Shortcut; Start-App; return }
    }
    if ($script:cfg.AutoLaunch -and (-not $script:updateAvailable) -and (Test-Path $AppFile)) { Start-App }
})

[void]$form.ShowDialog()
