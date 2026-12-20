# ============================================================
#  FiveM Network Tuner  -  ปรับแต่งเครือข่ายสำหรับ FiveM / FiveM_GTAProcess.exe
#  รันด้วย Windows PowerShell 5.1 (มีใน Windows 10/11 อยู่แล้ว) สิทธิ์ Administrator
# ============================================================
# เวอร์ชันของโปรแกรม (Launcher อ่านค่านี้เพื่อเทียบกับ version.json ห้ามลบ/เปลี่ยนรูปแบบบรรทัดนี้)
$AppVersion = '1.0.0'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# แสดงข้อความ error เป็นหน้าต่าง (กันหน้าต่างปิดหายไปเฉยๆ ตอนเริ่มโปรแกรมไม่ขึ้น)
$ErrorActionPreference = 'Stop'
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
$script:uiErrShown = $false
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $e)
    $msg = $e.Exception.ToString()
    try { Add-Content -Path (Join-Path $env:TEMP 'FiveM-NetTuner-error.txt') -Value ("[" + (Get-Date).ToString('s') + "] " + $msg) -Encoding UTF8 } catch {}
    if (-not $script:uiErrShown) {
        $script:uiErrShown = $true
        [void][System.Windows.Forms.MessageBox]::Show($msg, 'FiveM NetTuner - เกิดข้อผิดพลาด (แสดงครั้งแรกครั้งเดียว)')
    }
})
trap {
    $m = ($_ | Out-String)
    try { Set-Content -Path (Join-Path $env:TEMP 'FiveM-NetTuner-error.txt') -Value $m -Encoding UTF8 } catch {}
    [void][System.Windows.Forms.MessageBox]::Show($m, 'FiveM NetTuner - เกิดข้อผิดพลาด')
    exit 1
}

# ---------- ต้องรันแบบ Administrator + STA ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ((-not $isAdmin) -or ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA')) {
    Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -STA -File `"$PSCommandPath`""
    exit
}

$ScriptDir  = Split-Path -Parent $PSCommandPath
$BackupFile = Join-Path $ScriptDir 'FiveM-NetTuner-backup.json'
$PolicyPrefix = 'FiveM-NetTuner-'

# ============================================================
#  นิยามค่าที่ปรับได้ (แก้ค่าแนะนำได้ที่นี่)
# ============================================================
function O($t, $v) { @{ T = $t; V = $v } }
$onOff = @((O 'เปิด (Enabled)' 'enabled'), (O 'ปิด (Disabled)' 'disabled'))

# --- TCP/IP (netsh) ---  Rec = index ของค่าแนะนำใน Opts
$tcpDefs = @(
    @{ Key='autotuning'; Label='TCP Auto-Tuning Level'; Show='Receive Window Auto-Tuning Level'; Cmd='int tcp set global autotuninglevel={0}'; On=$true; Rec=0
       Opts=@((O 'normal (แนะนำ)' 'normal'), (O 'disabled' 'disabled'), (O 'highlyrestricted' 'highlyrestricted'), (O 'restricted' 'restricted'), (O 'experimental' 'experimental'))
       Hint='normal เหมาะกับเน็ตบ้านเกือบทุกแบบ ส่วน disabled จะจำกัดความเร็วดาวน์โหลด (เช่นตอนโหลด resource จากเซิร์ฟ)' },
    @{ Key='rss'; Label='Receive Side Scaling (RSS)'; Show='Receive-Side Scaling State'; Cmd='int tcp set global rss={0}'; On=$true; Rec=0
       Opts=$onOff; Hint='กระจายงานรับแพ็กเก็ตไปหลายคอร์ CPU แนะนำให้เปิด' },
    @{ Key='ecn'; Label='ECN Capability'; Show='ECN Capability'; Cmd='int tcp set global ecncapability={0}'; On=$true; Rec=1
       Opts=$onOff; Hint='ถ้าเราเตอร์/ISP ไม่รองรับ ECN จะไม่มีประโยชน์ แนะนำปิดไว้' },
    @{ Key='timestamps'; Label='TCP Timestamps (RFC 1323)'; Show='RFC 1323 Timestamps'; Cmd='int tcp set global timestamps={0}'; On=$true; Rec=1
       Opts=$onOff; Hint='ปิดแล้วลด overhead ต่อแพ็กเก็ต TCP เล็กน้อย' },
    @{ Key='rsc'; Label='Receive Segment Coalescing (RSC)'; Show='Receive Segment Coalescing State'; Cmd='int tcp set global rsc={0}'; On=$true; Rec=1
       Opts=$onOff; Hint='ปิดช่วยลด latency เล็กน้อย (แลกกับ CPU ที่ใช้มากขึ้นนิดหน่อย)' },
    @{ Key='heuristics'; Label='Windows Scaling Heuristics'; Show='Windows Scaling heuristics'; Cmd='int tcp set heuristics {0}'; On=$true; Rec=1
       Opts=$onOff; Hint='ปิดเพื่อไม่ให้ Windows ลดค่า Auto-Tuning เองโดยอัตโนมัติ' }
)

# --- ตั้งค่าการ์ดเครือข่าย (Advanced Properties) ---
#  Keys = ชื่อ RegistryKeyword (ไดรเวอร์แต่ละยี่ห้อมีไม่ครบ ตัวที่ไม่มีจะถูกข้ามอัตโนมัติ)
$adapterDefs = @(
    @{ Label='Speed & Duplex'; Keys=@('*SpeedDuplex'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'Auto Negotiation (แนะนำ)' '0')); Hint='ใช้ Auto เสมอ การบังคับ 1Gbps Full Duplex มักทำให้ปัญหามากกว่าได้ผล' },
    @{ Label='Receive Side Scaling (การ์ด)'; Keys=@('*RSS'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'เปิด (แนะนำ)' '1'), (O 'ปิด' '0')); Hint='เปิดคู่กับ RSS ใน TCP' },
    @{ Label='Energy Efficient Ethernet (EEE)'; Keys=@('*EEE','EEE','AdvancedEEE'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'ปิด (แนะนำ)' '0'), (O 'เปิด' '1')); Hint='ปิดเพื่อไม่ให้การ์ดหลับ/ตื่นกลางคัน ซึ่งทำให้ ping สะดุด' },
    @{ Label='Green Ethernet'; Keys=@('EnableGreenEthernet','GreenEthernet'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'ปิด (แนะนำ)' '0'), (O 'เปิด' '1')); Hint='ปิดฟีเจอร์ประหยัดไฟของการ์ด (Realtek ฯลฯ)' },
    @{ Label='Interrupt Moderation'; Keys=@('*InterruptModeration'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'ปิด (latency ต่ำสุด)' '0'), (O 'เปิด (ประหยัด CPU)' '1')); Hint='ปิด = ตอบสนองไวขึ้น แต่ CPU ทำงานเพิ่มเล็กน้อย' },
    @{ Label='Large Send Offload (LSO)'; Keys=@('*LsoV2IPv4','*LsoV2IPv6','*LsoV1IPv4'); Type='combo'; Rec=0; On=$true
       Opts=@((O 'ปิด (แนะนำสำหรับเกม)' '0'), (O 'เปิด' '1')); Hint='ปิดช่วยให้แพ็กเก็ตเล็กถูกส่งทันที แลกกับ throughput ขาออกสูงสุดที่ลดลงนิดหน่อย' },
    @{ Label='Checksum Offload (ทั้งหมด)'; Keys=@('*IPChksumOffloadIPv4','*TCPChksumOffloadIPv4','*TCPChksumOffloadIPv6','*UDPChksumOffloadIPv4','*UDPChksumOffloadIPv6'); Type='combo'; Rec=0; On=$false
       Opts=@((O 'เปิดทั้ง Rx/Tx (แนะนำ)' '3'), (O 'ปิด' '0')); Hint='ปล่อยให้การ์ดคำนวณ checksum แทน CPU ควรเปิดไว้ (ค่าปกติ)' },
    @{ Label='Receive Buffers'; Keys=@('*ReceiveBuffers'); Type='num'; Min=32; Max=8192; Rec=512; On=$false
       Hint='ค่ามากช่วยกันแพ็กเก็ตหลุดตอนเน็ตกระชาก แต่เกินไปอาจเพิ่ม latency ค่า default ของไดรเวอร์มักใช้ได้ดีอยู่แล้ว' },
    @{ Label='Transmit Buffers'; Keys=@('*TransmitBuffers'); Type='num'; Min=32; Max=8192; Rec=512; On=$false
       Hint='เช่นเดียวกับ Receive Buffers' },
    @{ Label='Jumbo Frame / Jumbo Packet'; Keys=@('*JumboPacket'); Type='combo'; Rec=0; On=$false
       Opts=@((O 'ปิด (1514 - แนะนำ)' '1514'), (O '4088' '4088'), (O '9014' '9014')); Hint='อินเทอร์เน็ตไม่รองรับ Jumbo Frame ต้องปิดไว้ (ใช้ได้เฉพาะ LAN ภายในที่ทุกอุปกรณ์รองรับ)' },
    @{ Label='Flow Control'; Keys=@('*FlowControl'); Type='combo'; Rec=0; On=$false
       Opts=@((O 'ปิด' '0'), (O 'เปิด Rx & Tx' '3')); Hint='ปิดเพื่อไม่ให้สวิตช์สั่ง pause การส่งข้อมูล' }
)

# --- DNS ---
$dnsPresets = @(
    @{ T='ไม่เปลี่ยน';                          P1=$null;           P2=$null;              Reset=$false },
    @{ T='Cloudflare  1.1.1.1 / 1.0.0.1';       P1='1.1.1.1';       P2='1.0.0.1';          Reset=$false },
    @{ T='Google  8.8.8.8 / 8.8.4.4';           P1='8.8.8.8';       P2='8.8.4.4';          Reset=$false },
    @{ T='Quad9  9.9.9.9 / 149.112.112.112';    P1='9.9.9.9';       P2='149.112.112.112';  Reset=$false },
    @{ T='กำหนดเอง (กรอกด้านล่าง)';             P1='custom';        P2='custom';           Reset=$false },
    @{ T='คืนเป็นอัตโนมัติ (DHCP / ของ ISP)';   P1=$null;           P2=$null;              Reset=$true  }
)

# ============================================================
#  ฟังก์ชันช่วยเหลือ
# ============================================================
function Log([string]$m) {
    $script:txtLog.AppendText(("[{0}] {1}`r`n" -f (Get-Date -Format 'HH:mm:ss'), $m))
}

function Set-Reg($path, $name, $value, $type = 'DWord') {
    if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    New-ItemProperty -Path $path -Name $name -Value $value -PropertyType $type -Force | Out-Null
    Log "Registry: $name = $value"
}

function Get-TcpGlobal {
    $map = @{}
    $out = & netsh int tcp show global 2>$null
    foreach ($l in $out) {
        if ($l -match '^\s*(.+?)\s*:\s*(.+?)\s*$') { $map[$matches[1].Trim()] = $matches[2].Trim() }
    }
    $map
}

function Get-RegTargets {
    $t = @(
        @{ P='HKCU:\System\GameConfigStore';                                  N='GameDVR_Enabled';         T='DWord' },
        @{ P='HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR';       N='AppCaptureEnabled';       T='DWord' },
        @{ P='HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR';       N='HistoricalCaptureEnabled';T='DWord' },
        @{ P='HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR';             N='AllowGameDVR';            T='DWord' },
        @{ P='HKCU:\Software\Microsoft\GameBar';                              N='AutoGameModeEnabled';     T='DWord' },
        @{ P='HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'; N='NetworkThrottlingIndex'; T='DWord' },
        @{ P='HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched';              N='NonBestEffortLimit';      T='DWord' },
        @{ P='HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\QoS';             N='Do not use NLA';          T='String' }
    )
    foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        $p = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $a.InterfaceGuid
        $t += @{ P=$p; N='TcpAckFrequency'; T='DWord' }
        $t += @{ P=$p; N='TCPNoDelay';      T='DWord' }
    }
    $t
}

function Get-ManagedKeywords {
    @($adapterDefs | ForEach-Object { $_.Keys } | Select-Object -Unique)
}

# ---------- สำรอง / คืนค่า ----------
function New-Backup([bool]$Force) {
    if ((Test-Path $BackupFile) -and (-not $Force)) { return }
    $kw = Get-ManagedKeywords
    $b = @{ Created = (Get-Date).ToString('s'); Tcp = (Get-TcpGlobal); Adapters = @(); Dns = @(); Reg = @() }
    foreach ($a in @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)) {
        $props = @()
        foreach ($p in @(Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue)) {
            if (($kw -contains $p.RegistryKeyword) -and $p.RegistryValue) {
                $props += @{ K = $p.RegistryKeyword; V = [string]$p.RegistryValue[0] }
            }
        }
        $b.Adapters += @{ Name = $a.Name; Props = $props }
        $srv = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ })
        $b.Dns += @{ Name = $a.Name; Index = $a.ifIndex; Servers = $srv }
    }
    foreach ($t in @(Get-RegTargets)) {
        $v = $null; $ex = $false
        try { $v = (Get-ItemProperty -Path $t.P -Name $t.N -ErrorAction Stop).($t.N); $ex = $true } catch {}
        $b.Reg += @{ P = $t.P; N = $t.N; T = $t.T; Exists = $ex; V = $v }
    }
    $b | ConvertTo-Json -Depth 8 | Set-Content -Path $BackupFile -Encoding UTF8
    Log "สำรองค่าเดิมไว้ที่: $BackupFile"
}

function Remove-OurQos {
    Get-NetQosPolicy -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$PolicyPrefix*" } | Remove-NetQosPolicy -Confirm:$false -ErrorAction SilentlyContinue
}

function Restore-Backup {
    if (-not (Test-Path $BackupFile)) { Log 'ไม่พบไฟล์สำรอง'; return }
    $b = Get-Content $BackupFile -Raw -Encoding UTF8 | ConvertFrom-Json
    Log "กำลังคืนค่าจากไฟล์สำรอง (สร้างเมื่อ $($b.Created))"

    $map = @(
        @('Receive Window Auto-Tuning Level', 'int tcp set global autotuninglevel={0}'),
        @('Receive-Side Scaling State',       'int tcp set global rss={0}'),
        @('ECN Capability',                   'int tcp set global ecncapability={0}'),
        @('RFC 1323 Timestamps',              'int tcp set global timestamps={0}'),
        @('Receive Segment Coalescing State', 'int tcp set global rsc={0}'),
        @('Windows Scaling heuristics',       'int tcp set heuristics {0}')
    )
    foreach ($m in $map) {
        $prop = $b.Tcp.PSObject.Properties[$m[0]]
        if ($prop -and $prop.Value) {
            $v  = ($prop.Value -replace '\s', '').ToLower()
            $na = ($m[1] -f $v) -split ' '
            $o  = (& netsh @na 2>&1) -join ' '
            Log ("netsh {0} => {1}" -f ($na -join ' '), $o.Trim())
        }
    }
    foreach ($a in @($b.Adapters)) {
        foreach ($p in @($a.Props)) {
            try { Set-NetAdapterAdvancedProperty -Name $a.Name -RegistryKeyword $p.K -RegistryValue $p.V -NoRestart -ErrorAction Stop } catch { Log "คืนค่า $($p.K) ไม่ได้: $($_.Exception.Message)" }
        }
        Restart-NetAdapter -Name $a.Name -Confirm:$false -ErrorAction SilentlyContinue
        Log "คืนค่าการ์ด $($a.Name) แล้ว"
    }
    foreach ($d in @($b.Dns)) {
        $srv = @($d.Servers | Where-Object { $_ })
        try {
            if ($srv.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $d.Index -ServerAddresses $srv -ErrorAction Stop }
            else { Set-DnsClientServerAddress -InterfaceIndex $d.Index -ResetServerAddresses -ErrorAction Stop }
        } catch { Log "คืน DNS ของ $($d.Name) ไม่ได้: $($_.Exception.Message)" }
    }
    foreach ($r in @($b.Reg)) {
        try {
            if ($r.Exists) { Set-Reg $r.P $r.N $r.V $r.T }
            else { Remove-ItemProperty -Path $r.P -Name $r.N -ErrorAction SilentlyContinue }
        } catch {}
    }
    Remove-OurQos
    Clear-DnsClientCache
    Log 'คืนค่าเสร็จแล้ว แนะนำให้รีสตาร์ทเครื่อง'
}

# ============================================================
#  สร้างหน้าจอ  (สไตล์ Dashboard: Sidebar + การ์ดโค้งมน)
# ============================================================
$uiCode = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class RoundPanel : Panel
{
    public int Radius = 16;
    public bool ShowBorder = true;
    public Color BorderColor = Color.FromArgb(229, 231, 235);
    public Color GradFrom = Color.Empty;
    public Color GradTo = Color.Empty;

    public RoundPanel()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw |
                 ControlStyles.SupportsTransparentBackColor, true);
    }

    public static GraphicsPath Round(Rectangle r, int d)
    {
        GraphicsPath p = new GraphicsPath();
        int dd = d * 2;
        if (dd <= 0) { p.AddRectangle(r); return p; }
        p.AddArc(r.X, r.Y, dd, dd, 180, 90);
        p.AddArc(r.Right - dd, r.Y, dd, dd, 270, 90);
        p.AddArc(r.Right - dd, r.Bottom - dd, dd, dd, 0, 90);
        p.AddArc(r.X, r.Bottom - dd, dd, dd, 90, 90);
        p.CloseFigure();
        return p;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : SystemColors.Control);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle rect = new Rectangle(0, 0, Width - 1, Height - 1);
        using (GraphicsPath p = Round(rect, Radius))
        {
            if (GradFrom != Color.Empty)
            {
                using (LinearGradientBrush b = new LinearGradientBrush(ClientRectangle, GradFrom, GradTo, 45f))
                    g.FillPath(b, p);
            }
            else
            {
                using (SolidBrush b = new SolidBrush(BackColor)) g.FillPath(b, p);
            }
            if (ShowBorder)
            {
                using (Pen pen = new Pen(BorderColor)) g.DrawPath(pen, p);
            }
        }
    }
}

public class Pill : Label
{
    public Color Fill = Color.FromArgb(238, 242, 255);

    public Pill()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        AutoSize = false;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.Clear(Parent != null ? Parent.BackColor : SystemColors.Control);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (GraphicsPath p = RoundPanel.Round(new Rectangle(0, 0, Width - 1, Height - 1), (Height - 1) / 2))
        using (SolidBrush b = new SolidBrush(Fill))
            g.FillPath(b, p);
        TextRenderer.DrawText(g, Text, Font, new Rectangle(0, 0, Width, Height), ForeColor,
            TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter |
            TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
    }
}

public class RButton : Button
{
    public int Radius = 10;
    public Color Back = Color.White;
    public Color HoverBack = Color.FromArgb(243, 244, 246);
    public Color Fore = Color.FromArgb(17, 24, 39);
    public Color BorderCol = Color.Empty;
    public Color SelBack = Color.FromArgb(232, 240, 255);
    public Color SelFore = Color.FromArgb(37, 99, 235);
    public bool Selected = false;
    public bool LeftAlign = false;
    public string Icon = "";
    public Font IconFont = new Font("Segoe MDL2 Assets", 12f);
    private bool hov = false;

    public RButton()
    {
        SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
        FlatStyle = FlatStyle.Flat;
        FlatAppearance.BorderSize = 0;
        Cursor = Cursors.Hand;
        TabStop = false;
    }

    protected override void OnMouseEnter(EventArgs e) { hov = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hov = false; Invalidate(); base.OnMouseLeave(e); }

    private void PaintParent(Graphics g)
    {
        if (Parent == null) { g.Clear(SystemColors.Control); return; }
        GraphicsState st = g.Save();
        g.SetClip(new Rectangle(0, 0, Width, Height));
        g.TranslateTransform(-Left, -Top);
        using (PaintEventArgs pe = new PaintEventArgs(g, new Rectangle(Left, Top, Width, Height)))
        {
            InvokePaintBackground(Parent, pe);
            InvokePaint(Parent, pe);
        }
        g.Restore(st);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        PaintParent(g);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        Rectangle r = new Rectangle(0, 0, Width - 1, Height - 1);
        Color bg = Selected ? SelBack : (hov ? HoverBack : Back);
        Color fg = Selected ? SelFore : Fore;
        using (GraphicsPath p = RoundPanel.Round(r, Radius))
        {
            using (SolidBrush b = new SolidBrush(bg)) g.FillPath(b, p);
            if (BorderCol != Color.Empty && !Selected)
            {
                using (Pen pen = new Pen(BorderCol)) g.DrawPath(pen, p);
            }
        }
        if (Text.Length == 0 && Icon.Length > 0)
        {
            TextRenderer.DrawText(g, Icon, IconFont, new Rectangle(0, 0, Width, Height), fg,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
            return;
        }
        TextFormatFlags f = TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding;
        Rectangle tr = new Rectangle(0, 0, Width, Height);
        if (LeftAlign)
        {
            f |= TextFormatFlags.Left;
            int x = 16;
            if (Icon.Length > 0)
            {
                TextRenderer.DrawText(g, Icon, IconFont, new Rectangle(16, 0, 24, Height), fg,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.NoPadding);
                x = 48;
            }
            tr = new Rectangle(x, 0, Width - x - 6, Height);
        }
        else
        {
            f |= TextFormatFlags.HorizontalCenter;
        }
        TextRenderer.DrawText(g, Text, Font, tr, fg, f);
    }
}
'@
if (-not ('RoundPanel' -as [type])) {
    Add-Type -TypeDefinition $uiCode -ReferencedAssemblies System.Windows.Forms, System.Drawing
}

$comboCode = @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class ModernCombo : ComboBox
{
    public Color Accent = Color.FromArgb(139, 92, 246);
    public Color LineColor = Color.FromArgb(62, 50, 100);
    public Color HoverLine = Color.FromArgb(112, 90, 185);
    public Color SelColor = Color.FromArgb(94, 62, 180);
    public int Radius = 8;
    private bool hov = false;
    private bool failed = false;

    private static GraphicsPath RR(Rectangle r, int d)
    {
        GraphicsPath p = new GraphicsPath();
        int dd = d * 2;
        p.AddArc(r.X, r.Y, dd, dd, 180, 90);
        p.AddArc(r.Right - dd, r.Y, dd, dd, 270, 90);
        p.AddArc(r.Right - dd, r.Bottom - dd, dd, dd, 0, 90);
        p.AddArc(r.X, r.Bottom - dd, dd, dd, 90, 90);
        p.CloseFigure();
        return p;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct RECT { public int left, top, right, bottom; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PAINTSTRUCT
    {
        public IntPtr hdc; public int fErase; public RECT rcPaint; public int fRestore; public int fIncUpdate;
        public long r0, r1, r2, r3;
    }

    [DllImport("user32.dll")] private static extern IntPtr BeginPaint(IntPtr hWnd, ref PAINTSTRUCT ps);
    [DllImport("user32.dll")] private static extern bool EndPaint(IntPtr hWnd, ref PAINTSTRUCT ps);

    public ModernCombo()
    {
        DropDownStyle = ComboBoxStyle.DropDownList;
        DrawMode = DrawMode.OwnerDrawFixed;
        ItemHeight = 26;
        FlatStyle = FlatStyle.Flat;
    }

    protected override void OnMouseEnter(EventArgs e) { hov = true; Invalidate(); base.OnMouseEnter(e); }
    protected override void OnMouseLeave(EventArgs e) { hov = false; Invalidate(); base.OnMouseLeave(e); }
    protected override void OnGotFocus(EventArgs e) { Invalidate(); base.OnGotFocus(e); }
    protected override void OnLostFocus(EventArgs e) { Invalidate(); base.OnLostFocus(e); }
    protected override void OnDropDown(EventArgs e) { Invalidate(); base.OnDropDown(e); }
    protected override void OnDropDownClosed(EventArgs e) { Invalidate(); base.OnDropDownClosed(e); }

    protected override void WndProc(ref Message m)
    {
        if (!failed && m.Msg == 0x14) { m.Result = (IntPtr)1; return; }   // WM_ERASEBKGND
        if (!failed && m.Msg == 0xF && m.WParam == IntPtr.Zero)           // WM_PAINT
        {
            PAINTSTRUCT ps = new PAINTSTRUCT();
            IntPtr hdc = BeginPaint(Handle, ref ps);
            if (hdc != IntPtr.Zero)
            {
                try
                {
                    using (Graphics g = Graphics.FromHdc(hdc)) { DrawFace(g); }
                }
                catch { failed = true; }
                finally { EndPaint(Handle, ref ps); }
                if (failed) { Invalidate(); }
                m.Result = IntPtr.Zero;
                return;
            }
        }
        base.WndProc(ref m);
    }

    private void DrawFace(Graphics g)
    {
        g.Clear(Parent != null ? Parent.BackColor : SystemColors.Control);
        g.SmoothingMode = SmoothingMode.AntiAlias;
        bool open = DroppedDown;
        bool active = open || Focused;
        Rectangle r = new Rectangle(0, 0, Width - 1, Height - 1);
        Color line = active ? Accent : (hov ? HoverLine : LineColor);
        Color fill = Enabled ? BackColor : Color.FromArgb(34, 26, 58);
        using (GraphicsPath p = RR(r, Radius))
        {
            using (SolidBrush b = new SolidBrush(fill)) g.FillPath(b, p);
            using (Pen pen = new Pen(line, 1.3f)) g.DrawPath(pen, p);
        }
        string txt = (SelectedIndex >= 0 && SelectedItem != null) ? GetItemText(SelectedItem) : Text;
        Color fg = Enabled ? ForeColor : Color.FromArgb(120, 112, 150);
        TextRenderer.DrawText(g, txt, Font, new Rectangle(12, 0, Width - 38, Height), fg,
            TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
        float cx = Width - 20, cy = Height / 2f;
        Color cc = Enabled ? (active ? Accent : Color.FromArgb(185, 175, 220)) : Color.FromArgb(100, 92, 130);
        using (Pen cp = new Pen(cc, 1.9f))
        {
            cp.StartCap = LineCap.Round; cp.EndCap = LineCap.Round; cp.LineJoin = LineJoin.Round;
            PointF[] pts;
            if (open) pts = new PointF[] { new PointF(cx - 4.5f, cy + 2.3f), new PointF(cx, cy - 2.3f), new PointF(cx + 4.5f, cy + 2.3f) };
            else pts = new PointF[] { new PointF(cx - 4.5f, cy - 2.3f), new PointF(cx, cy + 2.3f), new PointF(cx + 4.5f, cy - 2.3f) };
            g.DrawLines(cp, pts);
        }
    }

    protected override void OnDrawItem(DrawItemEventArgs e)
    {
        if (e.Index < 0) return;
        bool sel = (e.State & DrawItemState.Selected) == DrawItemState.Selected;
        Color bg = sel ? SelColor : (e.Index == SelectedIndex ? Color.FromArgb(60, 47, 104) : BackColor);
        using (SolidBrush b = new SolidBrush(bg)) e.Graphics.FillRectangle(b, e.Bounds);
        TextRenderer.DrawText(e.Graphics, GetItemText(Items[e.Index]), Font,
            new Rectangle(e.Bounds.X + 10, e.Bounds.Y, e.Bounds.Width - 14, e.Bounds.Height), ForeColor,
            TextFormatFlags.VerticalCenter | TextFormatFlags.Left | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPadding);
    }
}
'@
$script:useModernCombo = $true
try {
    if (-not ('ModernCombo' -as [type])) {
        Add-Type -TypeDefinition $comboCode -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
    }
} catch { $script:useModernCombo = $false }

# ---------- สี / ฟอนต์ ----------
function RGB([int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($r, $g, $b) }
# ธีมม่วงเข้ม (Dark Purple)
$cBg    = RGB 20 14 36       # พื้นหลังหน้าต่าง
$cSide  = RGB 28 20 50       # Sidebar
$cCard  = RGB 36 27 64       # การ์ด
$cInput = RGB 48 38 84       # ช่องกรอก / ปุ่มรอง
$cText  = RGB 237 233 254    # ตัวอักษรหลัก
$cMuted = RGB 167 160 196    # ตัวอักษรรอง
$cBlue  = RGB 139 92 246     # สี Accent (ม่วงสว่าง)
$cLine  = RGB 62 50 100      # เส้นขอบ
$cSep   = RGB 50 40 84       # เส้นคั่นแถว
$cWhite = [System.Drawing.Color]::White

# เลือกฟอนต์: ใช้ Sarabun / Noto Sans Thai / Prompt ถ้าติดตั้งไว้ ไม่งั้นใช้ Segoe UI (รองรับภาษาไทยในตัว)
$installedFonts = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name })
$fontName = 'Segoe UI'
foreach ($cand in @('Sarabun', 'Noto Sans Thai', 'Prompt', 'Leelawadee UI')) {
    if ($installedFonts -contains $cand) { $fontName = $cand; break }
}
$fBase  = New-Object System.Drawing.Font($fontName, 9)
$fSmall = New-Object System.Drawing.Font($fontName, 8.5)
$fNav   = New-Object System.Drawing.Font($fontName, 10)
$fBold  = New-Object System.Drawing.Font($fontName, 9, [System.Drawing.FontStyle]::Bold)
$fHead  = New-Object System.Drawing.Font($fontName, 11.5, [System.Drawing.FontStyle]::Bold)
$fStat  = New-Object System.Drawing.Font($fontName, 14, [System.Drawing.FontStyle]::Bold)
$fTitle = New-Object System.Drawing.Font($fontName, 18, [System.Drawing.FontStyle]::Bold)
$fIcon  = New-Object System.Drawing.Font('Segoe MDL2 Assets', 12)

$script:RowH = 40

# ---------- ตัวช่วยสร้างคอนโทรล ----------
function Ctl($type, $x, $y, $w, $h, $text) {
    if ($type -eq 'ComboBox' -and $script:useModernCombo) { $c = New-Object ModernCombo } else { $c = New-Object ("System.Windows.Forms.$type") }
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    if ($text) { $c.Text = $text }
    $c
}

function Card($x, $y, $w, $h) {
    $c = New-Object RoundPanel
    $c.Location = New-Object System.Drawing.Point($x, $y)
    $c.Size = New-Object System.Drawing.Size($w, $h)
    $c.Radius = 16
    $c.BackColor = $cCard
    $c.BorderColor = $cLine
    $c
}

function Btn($text, $x, $y, $w, $h, [string]$style = 'ghost') {
    $b = New-Object RButton
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, $h)
    $b.Font = $fBase
    $b.Radius = 10
    switch ($style) {
        'primary' { $b.Back = (RGB 124 58 237); $b.HoverBack = (RGB 139 92 246); $b.Fore = $cWhite; $b.Font = $fBold }
        'light'   { $b.Back = $cWhite; $b.HoverBack = (RGB 245 243 255); $b.Fore = (RGB 91 33 182); $b.Font = $fBold }
        default   { $b.Back = $cInput; $b.HoverBack = (RGB 66 53 110); $b.Fore = $cText; $b.BorderCol = $cLine }
    }
    $b
}

$tip = New-Object System.Windows.Forms.ToolTip
$tip.AutoPopDelay = 25000

# ---------- หน้าต่างหลัก ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = "FiveM Network Tuner v$AppVersion"
$form.ClientSize = New-Object System.Drawing.Size(1180, 800)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = $cBg
$form.ForeColor = $cText
$form.Font = $fBase

# ---------- Sidebar ----------
$side = Ctl 'Panel' 0 0 220 800
$side.BackColor = $cSide
$form.Controls.Add($side)
$sideLine = Ctl 'Panel' 219 0 1 800
$sideLine.BackColor = $cLine
$side.Controls.Add($sideLine)

$logo = New-Object RoundPanel
$logo.Location = New-Object System.Drawing.Point(16, 18)
$logo.Size = New-Object System.Drawing.Size(34, 34)
$logo.Radius = 10; $logo.ShowBorder = $false; $logo.BackColor = (RGB 124 58 237)
$logoTxt = Ctl 'Label' 0 0 34 34 'F'
$logoTxt.AutoSize = $false
$logoTxt.Size = New-Object System.Drawing.Size(34, 34)
$logoTxt.TextAlign = 'MiddleCenter'
$logoTxt.Font = New-Object System.Drawing.Font($fontName, 13, [System.Drawing.FontStyle]::Bold)
$logoTxt.ForeColor = $cWhite
$logoTxt.BackColor = [System.Drawing.Color]::Transparent
$logo.Controls.Add($logoTxt)
$side.Controls.Add($logo)

$brand = Ctl 'Label' 58 18 150 34 'FiveM NetTuner'
$brand.AutoSize = $false
$brand.Size = New-Object System.Drawing.Size(150, 34)
$brand.TextAlign = 'MiddleLeft'
$brand.Font = New-Object System.Drawing.Font($fontName, 12, [System.Drawing.FontStyle]::Bold)
$side.Controls.Add($brand)
$lblVer = Ctl 'Label' 60 46 140 16 ("v" + $AppVersion)
$lblVer.Font = $fSmall; $lblVer.ForeColor = $cMuted
$side.Controls.Add($lblVer)

$lblMenu = Ctl 'Label' 20 70 120 18 'เมนู'
$lblMenu.Font = $fSmall; $lblMenu.ForeColor = $cMuted
$side.Controls.Add($lblMenu)

$navDefs = @(
    @{ T='TCP/IP';          Icon=0xE968; Head='ค่า TCP ระดับระบบ';          Sub='ปรับค่า TCP ผ่าน netsh' },
    @{ T='QoS';             Icon=0xE945; Head='QoS Policy (DSCP / Throttle)'; Sub='จัดลำดับความสำคัญแพ็กเก็ต FiveM' },
    @{ T='การ์ดเครือข่าย';  Icon=0xE839; Head='Advanced Properties ของการ์ด'; Sub='ตั้งค่าไดรเวอร์การ์ดที่เลือก' },
    @{ T='DNS';             Icon=0xE774; Head='DNS';                          Sub='เลือกและทดสอบความเร็ว DNS' },
    @{ T='Windows';         Icon=0xE7FC; Head='Windows / Background Recording'; Sub='Game DVR / Game Mode / Throttling' }
)
$script:navBtns = @()
$script:pages = @()
$ny = 94
for ($i = 0; $i -lt $navDefs.Count; $i++) {
    $nb = New-Object RButton
    $nb.Location = New-Object System.Drawing.Point(16, $ny)
    $nb.Size = New-Object System.Drawing.Size(188, 42)
    $nb.Text = $navDefs[$i].T
    $ic = [int]$navDefs[$i].Icon
    $nb.Icon = [string][char]$ic
    $nb.LeftAlign = $true
    $nb.Tag = $i
    $nb.Font = $fNav
    $nb.Back = $cSide
    $nb.HoverBack = (RGB 42 31 74)
    $nb.SelBack = (RGB 66 47 120)
    $nb.SelFore = (RGB 233 228 255)
    $nb.Fore = (RGB 190 183 220)
    $side.Controls.Add($nb)
    $script:navBtns += $nb
    $ny += 48
}

# การ์ดไล่สีด้านล่าง Sidebar
$promo = New-Object RoundPanel
$promo.Location = New-Object System.Drawing.Point(16, 566)
$promo.Size = New-Object System.Drawing.Size(188, 218)
$promo.Radius = 16; $promo.ShowBorder = $false
$promo.GradFrom = (RGB 124 58 237); $promo.GradTo = (RGB 46 16 101)
$side.Controls.Add($promo)

$lblAdmin = Ctl 'Label' 16 16 160 22 'สิทธิ์ Administrator: OK'
$lblAdmin.Font = $fBold; $lblAdmin.ForeColor = $cWhite
$lblAdmin.BackColor = [System.Drawing.Color]::Transparent
$promo.Controls.Add($lblAdmin)
$lblPromo = Ctl 'Label' 16 42 160 40 ("ตั้งค่าแนะนำและปรับใช้ทันที" + "`r`n" + "สำรองค่าเดิมให้อัตโนมัติ")
$lblPromo.Font = $fSmall; $lblPromo.ForeColor = (RGB 233 228 255)
$lblPromo.BackColor = [System.Drawing.Color]::Transparent
$promo.Controls.Add($lblPromo)
$btnOptimize = Btn 'Optimize ทันที' 16 92 156 42 'light'
$btnOptimize.Font = New-Object System.Drawing.Font($fontName, 10.5, [System.Drawing.FontStyle]::Bold)
$promo.Controls.Add($btnOptimize)
$tip.SetToolTip($btnOptimize, 'ตั้งทุกอย่างเป็นค่าแนะนำแล้วปรับใช้ทันทีในคลิกเดียว (มีหน้าต่างยืนยัน และสำรองค่าเดิมให้อัตโนมัติ)')
$btnRec = Btn 'ตั้งเป็นค่าแนะนำ' 16 146 156 36 'ghost'
$btnRec.Back = (RGB 88 50 175); $btnRec.HoverBack = (RGB 108 66 204); $btnRec.Fore = $cWhite
$btnRec.BorderCol = (RGB 150 110 240)
$promo.Controls.Add($btnRec)
$tip.SetToolTip($btnRec, 'ตั้งตัวเลือกทั้งหมดเป็นค่าแนะนำ (ยังไม่ปรับใช้จนกว่าจะกด "ปรับใช้ที่เลือกทั้งหมด")')

# ---------- พื้นที่เนื้อหาหลัก ----------
$main = Ctl 'Panel' 236 0 928 800
$main.BackColor = $cBg
$form.Controls.Add($main)

# แถบบน: ชื่อหน้า + เลือกการ์ด + ปุ่มปรับใช้
$lblTitle = Ctl 'Label' 0 12 300 36 'TCP/IP'
$lblTitle.Font = $fTitle
$main.Controls.Add($lblTitle)
$lblSub = Ctl 'Label' 3 50 300 20 ''
$lblSub.Font = $fBase; $lblSub.ForeColor = $cMuted
$main.Controls.Add($lblSub)

$lblAd = Ctl 'Label' 340 26 112 22 'การ์ดเครือข่าย:'
$lblAd.AutoSize = $false
$lblAd.Size = New-Object System.Drawing.Size(112, 22)
$lblAd.TextAlign = 'MiddleRight'; $lblAd.ForeColor = $cMuted
$main.Controls.Add($lblAd)
$cmbAdapter = Ctl 'ComboBox' 458 26 244 26
$cmbAdapter.DropDownStyle = 'DropDownList'
$cmbAdapter.FlatStyle = 'Flat'
$cmbAdapter.BackColor = $cInput
$main.Controls.Add($cmbAdapter)
$btnRefresh = New-Object RButton
$btnRefresh.Location = New-Object System.Drawing.Point(710, 18)
$btnRefresh.Size = New-Object System.Drawing.Size(40, 40)
$btnRefresh.Icon = [string][char]0xE72C
$btnRefresh.BorderCol = $cLine
$btnRefresh.Radius = 10
$main.Controls.Add($btnRefresh)
$tip.SetToolTip($btnRefresh, 'รีเฟรชรายการการ์ดเครือข่าย')
$btnApply = Btn 'ปรับใช้ที่เลือกทั้งหมด' 758 18 170 40 'primary'
$main.Controls.Add($btnApply)

# การ์ดสถิติ 4 ใบ
$statDefs = @(
    @{ T='การ์ดเครือข่าย';        Icon=0xE839 },
    @{ T='TCP Auto-Tuning';       Icon=0xE968 },
    @{ T='DNS ปัจจุบัน';          Icon=0xE774 },
    @{ T='QoS Policy ของโปรแกรม'; Icon=0xE945 }
)
$script:stVal = @()
$script:stPill = @()
$cw = 221
for ($i = 0; $i -lt $statDefs.Count; $i++) {
    $sc = Card ($i * ($cw + 14)) 84 $cw 88
    $t = Ctl 'Label' 16 12 ($cw - 64) 20 $statDefs[$i].T
    $t.ForeColor = $cMuted; $t.Font = $fBase
    $sc.Controls.Add($t)
    $ic = [int]$statDefs[$i].Icon
    $il = Ctl 'Label' ($cw - 44) 10 28 24 ([string][char]$ic)
    $il.AutoSize = $false
    $il.Size = New-Object System.Drawing.Size(28, 24)
    $il.Font = $fIcon; $il.ForeColor = $cBlue; $il.TextAlign = 'MiddleCenter'
    $sc.Controls.Add($il)
    $v = Ctl 'Label' 16 32 ($cw - 32) 28 '-'
    $v.AutoSize = $false
    $v.Size = New-Object System.Drawing.Size(($cw - 32), 28)
    $v.Font = $fStat; $v.AutoEllipsis = $true
    $sc.Controls.Add($v)
    $pl = New-Object Pill
    $pl.Location = New-Object System.Drawing.Point(16, 62)
    $pl.Size = New-Object System.Drawing.Size(($cw - 32), 20)
    $pl.Font = $fSmall
    $pl.Fill = (RGB 58 44 110)
    $pl.ForeColor = (RGB 196 181 253)
    $sc.Controls.Add($pl)
    $main.Controls.Add($sc)
    $script:stVal += $v
    $script:stPill += $pl
}

# ---------- สร้างหน้า (การ์ด + พื้นที่เลื่อน) ----------
function New-Page($head) {
    $card = Card 0 186 928 434
    $card.Visible = $false
    $h = Ctl 'Label' 22 14 600 26 $head
    $h.Font = $fHead
    $card.Controls.Add($h)
    $sc = Ctl 'Panel' 12 50 904 374
    $sc.AutoScroll = $true
    $sc.BackColor = $cCard
    $card.Controls.Add($sc)
    $main.Controls.Add($card)
    $script:pages += $card
    $sc
}

# --- สร้างแถวตั้งค่าแบบ data-driven ---
function Build-Rows($panel, $defs) {
    $y = 10
    $rows = @()
    $n = 0
    foreach ($d in $defs) {
        $chk = Ctl 'CheckBox' 10 $y 270 24 $d.Label
        $chk.Checked = [bool]$d.On
        $panel.Controls.Add($chk)
        if ($d.Type -eq 'num') {
            $ctl = Ctl 'NumericUpDown' 290 ($y - 1) 130 24
            $ctl.Minimum = [decimal]$d.Min; $ctl.Maximum = [decimal]$d.Max; $ctl.Value = [decimal]$d.Rec
        } else {
            $ctl = Ctl 'ComboBox' 290 ($y - 3) 200 24
            $ctl.DropDownStyle = 'DropDownList'
            $ctl.FlatStyle = 'Flat'
            foreach ($o in $d.Opts) { [void]$ctl.Items.Add($o.T) }
            $ctl.SelectedIndex = [int]$d.Rec
        }
        $panel.Controls.Add($ctl)
        $st = Ctl 'Label' 510 ($y + 2) 350 22
        $st.AutoSize = $false
        $st.Size = New-Object System.Drawing.Size(350, 22)
        $st.AutoEllipsis = $true
        $st.Font = $fSmall
        $st.ForeColor = $cMuted
        $panel.Controls.Add($st)
        if ($n -lt ($defs.Count - 1)) {
            $sep = Ctl 'Panel' 10 ($y + 32) 850 1
            $sep.BackColor = $cSep
            $panel.Controls.Add($sep)
        }
        $tip.SetToolTip($chk, $d.Hint); $tip.SetToolTip($ctl, $d.Hint)
        $rows += [pscustomobject]@{ Def = $d; Chk = $chk; Ctl = $ctl; Status = $st }
        $y += $script:RowH
        $n++
    }
    return $rows
}

function Get-RowValue($r) {
    if ($r.Def.Type -eq 'num') { return [string][int]$r.Ctl.Value }
    return $r.Def.Opts[$r.Ctl.SelectedIndex].V
}

# ---------- หน้า TCP/IP ----------
$tabTcp = New-Page $navDefs[0].Head
$script:tcpRows = @(Build-Rows $tabTcp $tcpDefs | ForEach-Object { $_ })
$yy = $tcpDefs.Count * $script:RowH + 22
$chkNoDelay = Ctl 'CheckBox' 10 $yy 850 24 'ตั้ง TcpAckFrequency=1 + TCPNoDelay=1 ให้การ์ดที่เลือก (ปิด Nagle - มีผลเฉพาะ TCP ไม่ใช่ UDP)'
$tabTcp.Controls.Add($chkNoDelay)
$tip.SetToolTip($chkNoDelay, 'เกมส่วนใหญ่ใช้ UDP เป็นหลัก ตัวนี้จึงมีผลน้อย ใช้เมื่อต้องการทดลองเท่านั้น')
$lblTcpNote = Ctl 'Label' 10 ($yy + 34) 850 40 ("หมายเหตุ: ข้อมูลเกมของ FiveM ส่วนใหญ่วิ่งบน UDP ส่วน TCP ใช้ตอนโหลด resource/HTTP`r`n" +
    "ค่าในหน้านี้จึงช่วยเรื่องการโหลดและความเสถียรมากกว่าค่า ping โดยตรง วางเมาส์บนแต่ละรายการเพื่ออ่านคำอธิบาย")
$lblTcpNote.ForeColor = $cMuted; $lblTcpNote.Font = $fSmall
$tabTcp.Controls.Add($lblTcpNote)

# ---------- หน้า QoS ----------
$tabQos = New-Page $navDefs[1].Head
$btnSaveQos = Btn 'บันทึก QoS (ไม่รีเน็ต)' 700 8 210 34 'primary'
$tabQos.Parent.Controls.Add($btnSaveQos)
$tip.SetToolTip($btnSaveQos, 'ใช้เฉพาะค่าในหน้า QoS ทันที โดยไม่แตะ TCP / การ์ดเครือข่าย / DNS และไม่รีสตาร์ทการ์ด จึงไม่หลุดเน็ตระหว่างเล่นเกม')
$chkQos = Ctl 'CheckBox' 10 10 420 24 'สร้าง QoS Policy ให้โปรเซสของ FiveM'
$chkQos.Checked = $true; $tabQos.Controls.Add($chkQos)

$tabQos.Controls.Add((Ctl 'Label' 10 48 180 22 'ชื่อโปรเซส (คั่นด้วย ,):'))
$txtProcs = Ctl 'TextBox' 190 45 500 24 'FiveM.exe, FiveM_GTAProcess.exe'
$txtProcs.BorderStyle = 'FixedSingle'
$tabQos.Controls.Add($txtProcs)
$btnDetect = Btn 'ตรวจจับที่กำลังรัน' 700 42 160 30 'ghost'
$tabQos.Controls.Add($btnDetect)

$tabQos.Controls.Add((Ctl 'Label' 10 87 180 22 'Protocol:'))
$cmbProto = Ctl 'ComboBox' 190 84 150 24
$cmbProto.DropDownStyle = 'DropDownList'; $cmbProto.FlatStyle = 'Flat'
[void]$cmbProto.Items.AddRange(@('Both', 'UDP', 'TCP')); $cmbProto.SelectedIndex = 0
$tabQos.Controls.Add($cmbProto)

$tabQos.Controls.Add((Ctl 'Label' 10 125 180 22 'DSCP value (0-63):'))
$numDscp = Ctl 'NumericUpDown' 190 122 80 24
$numDscp.Minimum = 0; $numDscp.Maximum = 63; $numDscp.Value = 46
$tabQos.Controls.Add($numDscp)
$cmbDscp = Ctl 'ComboBox' 290 122 330 24
$cmbDscp.DropDownStyle = 'DropDownList'; $cmbDscp.FlatStyle = 'Flat'
$dscpList = @('46 - EF (Expedited Forwarding)', '34 - AF41', '26 - AF31', '18 - AF21', '8 - CS1 (Low priority)', '0 - Default / Best effort')
[void]$cmbDscp.Items.AddRange($dscpList); $cmbDscp.SelectedIndex = 0
$tabQos.Controls.Add($cmbDscp)

$chkThrottle = Ctl 'CheckBox' 10 163 280 24 'จำกัดความเร็วขาออก (Throttle rate):'
$tabQos.Controls.Add($chkThrottle)
$numThrottle = Ctl 'NumericUpDown' 290 161 110 24
$numThrottle.Minimum = 1; $numThrottle.Maximum = 1000000; $numThrottle.Value = 50
$tabQos.Controls.Add($numThrottle)
$cmbUnit = Ctl 'ComboBox' 410 161 90 24
$cmbUnit.DropDownStyle = 'DropDownList'; $cmbUnit.FlatStyle = 'Flat'
[void]$cmbUnit.Items.AddRange(@('Mbps', 'Kbps')); $cmbUnit.SelectedIndex = 0
$tabQos.Controls.Add($cmbUnit)

$chkNla = Ctl 'CheckBox' 10 203 850 24 'ตั้ง "Do not use NLA" = 1 (จำเป็นให้ DSCP ทำงานบนเครือข่ายที่ไม่ใช่โดเมน เช่น บ้าน)'
$chkNla.Checked = $true; $tabQos.Controls.Add($chkNla)
$chkPacer = Ctl 'CheckBox' 10 231 850 24 'เปิดใช้ QoS Packet Scheduler (ms_pacer) บนการ์ดที่เลือก'
$chkPacer.Checked = $true; $tabQos.Controls.Add($chkPacer)
$chkReserve = Ctl 'CheckBox' 10 259 850 24 'ตั้ง NonBestEffortLimit = 0 (ไม่กันแบนด์วิดท์ไว้ให้แอปที่ขอ QoS)'
$tabQos.Controls.Add($chkReserve)

$lblQosNote = Ctl 'Label' 10 296 850 80 ("หมายเหตุ:`r`n" +
    " - DSCP ใช้ได้กับแพ็กเก็ตขาออกจากเครื่องคุณ ISP ส่วนใหญ่ล้างค่านี้ทิ้ง ประโยชน์จริงอยู่ที่เราเตอร์/สวิตช์ในบ้านที่เปิด QoS หรือ WMM`r`n" +
    " - ถ้าไม่ต้องการจำกัดแบนด์วิดท์ อย่าติ๊ก Throttle (ไม่ติ๊ก = ไม่จำกัด)`r`n" +
    " - ชื่อโปรเซสของ FiveM เปลี่ยนตาม build เช่น FiveM_bXXXX_GTAProcess.exe ให้เปิดเกมค้างไว้แล้วกด 'ตรวจจับที่กำลังรัน'`r`n" +
    " - Policy ที่โปรแกรมสร้างจะขึ้นต้นด้วย $PolicyPrefix ดูได้ใน PowerShell: Get-NetQosPolicy`r`n" +
    " - ต้องรีสตาร์ทเครื่องหลังตั้ง Do not use NLA เพื่อให้มีผลเต็มที่")
$lblQosNote.ForeColor = $cMuted; $lblQosNote.Font = $fSmall
$tabQos.Controls.Add($lblQosNote)

$cmbDscp.Add_SelectedIndexChanged({ $numDscp.Value = [int](($cmbDscp.SelectedItem -split ' ')[0]) })
$btnDetect.Add_Click({
    $names = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'FiveM*' } | ForEach-Object { $_.Name + '.exe' } | Sort-Object -Unique)
    if ($names.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('ไม่พบโปรเซส FiveM ที่กำลังรัน กรุณาเปิดเกมก่อน'); return }
    $cur = @($txtProcs.Text -split '[,;\s]+' | Where-Object { $_ })
    $all = @($cur + $names | Sort-Object -Unique)
    $txtProcs.Text = $all -join ', '
})

# ---------- หน้าการ์ดเครือข่าย ----------
$tabAd = New-Page $navDefs[2].Head
$script:adRows = @(Build-Rows $tabAd $adapterDefs | ForEach-Object { $_ })

# ---------- หน้า DNS ----------
$tabDns = New-Page $navDefs[3].Head
$tabDns.Controls.Add((Ctl 'Label' 10 18 120 22 'เลือก DNS:'))
$cmbDns = Ctl 'ComboBox' 160 15 360 24
$cmbDns.DropDownStyle = 'DropDownList'; $cmbDns.FlatStyle = 'Flat'
foreach ($p in $dnsPresets) { [void]$cmbDns.Items.Add($p.T) }
$cmbDns.SelectedIndex = 0
$tabDns.Controls.Add($cmbDns)
$tabDns.Controls.Add((Ctl 'Label' 10 58 150 22 'DNS หลัก (กำหนดเอง):'))
$txtDns1 = Ctl 'TextBox' 160 55 200 24; $txtDns1.BorderStyle = 'FixedSingle'; $tabDns.Controls.Add($txtDns1)
$tabDns.Controls.Add((Ctl 'Label' 10 92 150 22 'DNS สำรอง (กำหนดเอง):'))
$txtDns2 = Ctl 'TextBox' 160 89 200 24; $txtDns2.BorderStyle = 'FixedSingle'; $tabDns.Controls.Add($txtDns2)
$btnDnsTest = Btn 'ทดสอบความเร็ว DNS แต่ละเจ้า' 10 135 220 34 'primary'
$btnFlush   = Btn 'ล้าง DNS Cache' 240 135 160 34 'ghost'
$tabDns.Controls.Add($btnDnsTest); $tabDns.Controls.Add($btnFlush)
$lblDnsNote = Ctl 'Label' 10 190 850 50 ("DNS มีผลแค่ตอนค้นหาที่อยู่เซิร์ฟเวอร์ (เช่น ตอนเริ่มเชื่อมต่อ/โหลด resource) ไม่ได้ลด ping ระหว่างเล่น`r`n" +
    "ผลทดสอบขึ้นกับ ISP และตำแหน่งของคุณ ให้เลือกตัวที่เร็วที่สุดจากปุ่มทดสอบ")
$lblDnsNote.ForeColor = $cMuted; $lblDnsNote.Font = $fSmall
$tabDns.Controls.Add($lblDnsNote)

# ---------- หน้า Windows ----------
$tabWin = New-Page $navDefs[4].Head
$chkDvr = Ctl 'CheckBox' 10 14 850 24 'ปิด Background Recording / Game DVR (Xbox Game Bar capture)'
$chkDvr.Checked = $true; $tabWin.Controls.Add($chkDvr)
$chkGm = Ctl 'CheckBox' 10 50 850 24 'เปิด Game Mode'
$chkGm.Checked = $true; $tabWin.Controls.Add($chkGm)
$chkNtI = Ctl 'CheckBox' 10 86 850 24 'ปิด Network Throttling Index (NetworkThrottlingIndex = 0xFFFFFFFF)'
$tabWin.Controls.Add($chkNtI)
$tip.SetToolTip($chkNtI, 'ผลจริงบน Windows 10/11 ค่อนข้างน้อย จึงไม่ติ๊กไว้ให้เป็นค่าเริ่มต้น')
$lblWinNote = Ctl 'Label' 10 132 850 50 ("Background Recording เป็นตัวกินทั้ง CPU/GPU/ดิสก์ และมักทำให้เฟรมเรตสะดุดในเกม`r`n" +
    "การตั้งค่าในหน้านี้บางส่วนมีผลหลังออกจากระบบ/รีสตาร์ท")
$lblWinNote.ForeColor = $cMuted; $lblWinNote.Font = $fSmall
$tabWin.Controls.Add($lblWinNote)

# ---------- การ์ด Log + ปุ่มเครื่องมือ ----------
$logCard = Card 0 634 928 150
$main.Controls.Add($logCard)
$lblLogHead = Ctl 'Label' 22 14 200 24 'บันทึกการทำงาน'
$lblLogHead.Font = $fHead
$logCard.Controls.Add($lblLogHead)
$btnShow    = Btn 'แสดงค่าปัจจุบัน'    388 8 120 30 'ghost'
$btnBackup  = Btn 'สำรองค่าตอนนี้'     516 8 120 30 'ghost'
$btnRestore = Btn 'คืนค่าจากไฟล์สำรอง' 644 8 140 30 'ghost'
$btnDelQos  = Btn 'ลบ QoS Policy'      792 8 120 30 'ghost'
foreach ($b in $btnShow, $btnBackup, $btnRestore, $btnDelQos) { $b.Font = $fSmall; $logCard.Controls.Add($b) }

$script:txtLog = Ctl 'TextBox' 14 46 900 96
$script:txtLog.Multiline = $true; $script:txtLog.ScrollBars = 'Vertical'; $script:txtLog.ReadOnly = $true
$script:txtLog.BorderStyle = 'None'
$script:txtLog.BackColor = $cSide
$script:txtLog.ForeColor = (RGB 221 214 254)
$script:txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$logCard.Controls.Add($script:txtLog)

# ---------- ทำช่องกรอกทั้งหมดให้เป็นโทนม่วงเข้ม ----------
function Style-Inputs($parent) {
    foreach ($c in $parent.Controls) {
        if ($c -is [System.Windows.Forms.ComboBox] -or $c -is [System.Windows.Forms.NumericUpDown] -or
            ($c -is [System.Windows.Forms.TextBox] -and $c -ne $script:txtLog)) {
            $c.BackColor = $cInput
            $c.ForeColor = $cText
        }
        if ($c.Controls.Count -gt 0) { Style-Inputs $c }
    }
}
Style-Inputs $main

# ---------- เปลี่ยนหน้าด้วยเมนูซ้าย ----------
function Show-Page([int]$i) {
    for ($k = 0; $k -lt $script:pages.Count; $k++) {
        $script:pages[$k].Visible = ($k -eq $i)
        $script:navBtns[$k].Selected = ($k -eq $i)
        $script:navBtns[$k].Invalidate()
    }
    $lblTitle.Text = $navDefs[$i].T
    $lblSub.Text = $navDefs[$i].Sub
}
foreach ($nb in $script:navBtns) {
    $nb.Add_Click({ param($s, $e) Show-Page ([int]$s.Tag) })
}

# ============================================================
#  ลอจิกอัปเดตสถานะ
# ============================================================
function Set-Pill([int]$i, [string]$text, [string]$kind) {
    $p = $script:stPill[$i]
    $p.Text = $text
    switch ($kind) {
        'ok'    { $p.Fill = (RGB 20 70 52);  $p.ForeColor = (RGB 74 222 128) }
        'warn'  { $p.Fill = (RGB 88 62 14);  $p.ForeColor = (RGB 251 191 36) }
        'bad'   { $p.Fill = (RGB 96 32 44);  $p.ForeColor = (RGB 248 113 113) }
        default { $p.Fill = (RGB 58 44 110); $p.ForeColor = (RGB 196 181 253) }
    }
    $p.Invalidate()
}

function Update-Stats {
    try {
        $name = [string]$cmbAdapter.SelectedItem
        $a = $null
        if ($name) { $a = Get-NetAdapter -Name $name -ErrorAction SilentlyContinue }
        if ($a) {
            $script:stVal[0].Text = $a.Name
            $k = 'warn'; if ($a.Status -eq 'Up') { $k = 'ok' }
            Set-Pill 0 ("{0} · {1}" -f $a.Status, $a.LinkSpeed) $k
        } else {
            $script:stVal[0].Text = '-'
            Set-Pill 0 'ไม่พบการ์ด' 'bad'
        }

        $g = Get-TcpGlobal
        $at = $g['Receive Window Auto-Tuning Level']
        if ($at) {
            $script:stVal[1].Text = $at
            $k = 'warn'; if ($at -eq 'normal') { $k = 'ok' }
            $rss = $g['Receive-Side Scaling State']; if (-not $rss) { $rss = '-' }
            Set-Pill 1 ("RSS: $rss") $k
        } else {
            $script:stVal[1].Text = '-'
            Set-Pill 1 'อ่านค่าไม่ได้' 'warn'
        }

        $srv = @()
        if ($a) { $srv = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ }) }
        if ($srv.Count -gt 0) {
            $script:stVal[2].Text = [string]$srv[0]
            Set-Pill 2 ("ทั้งหมด {0} เซิร์ฟเวอร์" -f $srv.Count) 'info'
        } else {
            $script:stVal[2].Text = 'อัตโนมัติ'
            Set-Pill 2 'DHCP / ของ ISP' 'info'
        }

        $n = @(Get-NetQosPolicy -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$PolicyPrefix*" }).Count
        $script:stVal[3].Text = [string]$n
        if ($n -gt 0) { Set-Pill 3 'ใช้งานอยู่' 'ok' } else { Set-Pill 3 'ยังไม่ได้สร้าง' 'info' }
    } catch {}
}

function Refresh-Tcp {
    $g = Get-TcpGlobal
    foreach ($r in $script:tcpRows) {
        if ($g.ContainsKey($r.Def.Show)) { $r.Status.Text = 'ปัจจุบัน: ' + $g[$r.Def.Show] } else { $r.Status.Text = '' }
    }
}

function Refresh-Adapter {
    $name = [string]$cmbAdapter.SelectedItem
    if (-not $name) { return }
    $adv = @(Get-NetAdapterAdvancedProperty -Name $name -ErrorAction SilentlyContinue)
    foreach ($r in $script:adRows) {
        $found = @($adv | Where-Object { $r.Def.Keys -contains $_.RegistryKeyword })
        if ($found.Count -eq 0) {
            $r.Status.Text = 'ไม่รองรับในไดรเวอร์นี้ (จะถูกข้าม)'
            $r.Chk.Checked = $false; $r.Chk.Enabled = $false; $r.Ctl.Enabled = $false
        } else {
            $r.Chk.Enabled = $true; $r.Ctl.Enabled = $true; $r.Chk.Checked = [bool]$r.Def.On
            $r.Status.Text = 'ปัจจุบัน: ' + $found[0].DisplayName + ' = ' + $found[0].DisplayValue
            if ($r.Def.Type -eq 'num') {
                $mn = $found[0].NumericParameterMinValue; $mx = $found[0].NumericParameterMaxValue
                if ($mn -ne $null) { $r.Ctl.Minimum = [decimal]$mn }
                if ($mx -ne $null) { $r.Ctl.Maximum = [decimal]$mx }
                $v = [decimal]$r.Def.Rec
                if ($v -gt $r.Ctl.Maximum) { $v = $r.Ctl.Maximum }
                if ($v -lt $r.Ctl.Minimum) { $v = $r.Ctl.Minimum }
                $r.Ctl.Value = $v
            }
        }
    }
    Update-Stats
}

function Load-Adapters {
    $cmbAdapter.Items.Clear()
    $list = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Sort-Object @{ Expression = { $_.Status -ne 'Up' } }, Name)
    foreach ($a in $list) { [void]$cmbAdapter.Items.Add($a.Name) }
    if ($cmbAdapter.Items.Count -gt 0) { $cmbAdapter.SelectedIndex = 0 }
}

Show-Page 0
$cmbAdapter.Add_SelectedIndexChanged({ Refresh-Adapter })
$btnRefresh.Add_Click({ Load-Adapters; Refresh-Tcp })

# ============================================================
#  ลอจิกปรับใช้
# ============================================================
function Apply-Tcp {
    foreach ($r in $script:tcpRows) {
        if (-not $r.Chk.Checked) { continue }
        $v  = Get-RowValue $r
        $na = ($r.Def.Cmd -f $v) -split ' '
        $o  = (& netsh @na 2>&1) -join ' '
        Log ("netsh {0} => {1}" -f ($na -join ' '), $o.Trim())
    }
    if ($chkNoDelay.Checked) {
        $a = Get-NetAdapter -Name ([string]$cmbAdapter.SelectedItem) -ErrorAction SilentlyContinue
        if ($a) {
            $p = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\' + $a.InterfaceGuid
            Set-Reg $p 'TcpAckFrequency' 1
            Set-Reg $p 'TCPNoDelay' 1
        }
    }
}

function Apply-Qos {
    $script:qosSaved = $false
    $name = [string]$cmbAdapter.SelectedItem
    if ($chkNla.Checked) { Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\QoS' 'Do not use NLA' '1' 'String' }
    if ($chkReserve.Checked) { Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched' 'NonBestEffortLimit' 0 }
    if ($chkPacer.Checked -and $name) {
        try {
            $bind = Get-NetAdapterBinding -Name $name -ComponentID ms_pacer -ErrorAction Stop
            if (-not $bind.Enabled) { Enable-NetAdapterBinding -Name $name -ComponentID ms_pacer -ErrorAction Stop; Log "เปิด QoS Packet Scheduler บน $name" }
        }
        catch { Log "ตรวจ/เปิด ms_pacer ไม่ได้: $($_.Exception.Message)" }
    }
    if ($chkQos.Checked) {
        Remove-OurQos
        $procs = @($txtProcs.Text -split '[,;\s]+' | Where-Object { $_ })
        if ($procs.Count -eq 0) { Log 'ไม่ได้ระบุชื่อโปรเซส'; return }
        foreach ($p in $procs) {
            $qp = @{
                Name = "$PolicyPrefix$p"
                AppPathNameMatchCondition = $p
                IPProtocolMatchCondition = [string]$cmbProto.SelectedItem
                DSCPAction = [int]$numDscp.Value
                NetworkProfile = 'All'
            }
            $msg = "QoS: $p | DSCP=$($numDscp.Value) | $($cmbProto.SelectedItem)"
            if ($chkThrottle.Checked) {
                $mult = 1000000; if ($cmbUnit.SelectedItem -eq 'Kbps') { $mult = 1000 }
                $bits = [uint64]($numThrottle.Value * $mult)
                $qp.ThrottleRateActionBitsPerSecond = $bits
                $msg += " | Throttle=$($numThrottle.Value) $($cmbUnit.SelectedItem)"
            }
            try { New-NetQosPolicy @qp -ErrorAction Stop | Out-Null; Log $msg }
            catch { Log "สร้าง QoS Policy ของ $p ไม่สำเร็จ: $($_.Exception.Message)" }
        }
    }
    $script:qosSaved = $true
}

function Apply-Adapter {
    $name = [string]$cmbAdapter.SelectedItem
    if (-not $name) { return }
    $adv = @(Get-NetAdapterAdvancedProperty -Name $name -ErrorAction SilentlyContinue)
    $changed = $false
    foreach ($r in $script:adRows) {
        if ((-not $r.Chk.Checked) -or (-not $r.Chk.Enabled)) { continue }
        $v = Get-RowValue $r
        foreach ($k in $r.Def.Keys) {
            if (-not ($adv | Where-Object { $_.RegistryKeyword -eq $k })) { continue }
            try {
                Set-NetAdapterAdvancedProperty -Name $name -RegistryKeyword $k -RegistryValue $v -NoRestart -ErrorAction Stop
                Log "การ์ด ${name}: $k = $v"; $changed = $true
            } catch { Log "ตั้ง $k ไม่สำเร็จ: $($_.Exception.Message)" }
        }
    }
    if ($changed) {
        Log "กำลังรีสตาร์ทการ์ด $name (เน็ตจะหลุดชั่วครู่)..."
        Restart-NetAdapter -Name $name -Confirm:$false -ErrorAction SilentlyContinue
    }
}

function Apply-Dns {
    $p = $dnsPresets[$cmbDns.SelectedIndex]
    $a = Get-NetAdapter -Name ([string]$cmbAdapter.SelectedItem) -ErrorAction SilentlyContinue
    if ((-not $a) -or ((-not $p.Reset) -and (-not $p.P1))) { return }
    try {
        if ($p.Reset) {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses -ErrorAction Stop
            Log 'คืน DNS เป็นอัตโนมัติ'
        } else {
            $s1 = $p.P1; $s2 = $p.P2
            if ($s1 -eq 'custom') { $s1 = $txtDns1.Text.Trim(); $s2 = $txtDns2.Text.Trim() }
            $ip = $null
            $list = @()
            if ([System.Net.IPAddress]::TryParse($s1, [ref]$ip)) { $list += $s1 } else { Log 'DNS หลักไม่ถูกต้อง'; return }
            if ($s2) { if ([System.Net.IPAddress]::TryParse($s2, [ref]$ip)) { $list += $s2 } else { Log 'DNS สำรองไม่ถูกต้อง (ข้าม)' } }
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $list -ErrorAction Stop
            Log ("ตั้ง DNS = " + ($list -join ', '))
        }
        Clear-DnsClientCache
    } catch { Log "ตั้ง DNS ไม่สำเร็จ: $($_.Exception.Message)" }
}

function Apply-Windows {
    if ($chkDvr.Checked) {
        Set-Reg 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'HistoricalCaptureEnabled' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0
    }
    if ($chkGm.Checked)  { Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1 }
    if ($chkNtI.Checked) { Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'NetworkThrottlingIndex' -1 }
}

function Reset-Recommended([switch]$Quiet) {
    foreach ($r in @($script:tcpRows) + @($script:adRows)) {
        if ($r.Def.Type -eq 'num') { $r.Ctl.Value = [Math]::Min([Math]::Max([decimal]$r.Def.Rec, $r.Ctl.Minimum), $r.Ctl.Maximum) }
        else { $r.Ctl.SelectedIndex = [int]$r.Def.Rec }
        if ($r.Chk.Enabled) { $r.Chk.Checked = [bool]$r.Def.On }
    }
    $chkQos.Checked = $true; $cmbProto.SelectedIndex = 0; $cmbDscp.SelectedIndex = 0; $numDscp.Value = 46
    $chkThrottle.Checked = $false; $chkNla.Checked = $true; $chkPacer.Checked = $true; $chkReserve.Checked = $false
    $chkNoDelay.Checked = $false; $chkDvr.Checked = $true; $chkGm.Checked = $true; $chkNtI.Checked = $false
    $cmbDns.SelectedIndex = 0
    if (-not $Quiet) { Log 'รีเซ็ตตัวเลือกเป็นค่าแนะนำแล้ว (ยังไม่ได้ปรับใช้ - กด "ปรับใช้ที่เลือกทั้งหมด")' }
}

# ---------- ปุ่ม ----------
function Invoke-ApplyAll {
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        New-Backup $false
        Apply-Tcp; Apply-Qos; Apply-Windows; Apply-Dns; Apply-Adapter
        Refresh-Tcp; Refresh-Adapter
        Log '--- เสร็จสิ้น --- แนะนำให้รีสตาร์ทเครื่องเพื่อให้ทุกค่ามีผลเต็มที่'
    } catch { Log "เกิดข้อผิดพลาด: $($_.Exception.Message)" }
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
}

$btnApply.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show("ต้องการปรับใช้ค่าที่เลือกไว้ทั้งหมดหรือไม่?`r`n(โปรแกรมจะสำรองค่าเดิมไว้ก่อนอัตโนมัติ และการ์ดเครือข่ายอาจหลุดชั่วครู่)", 'ยืนยัน', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    Invoke-ApplyAll
})

$btnOptimize.Add_Click({
    $ans = [System.Windows.Forms.MessageBox]::Show("Optimize ทันที: ตั้งทุกอย่างเป็นค่าแนะนำแล้วปรับใช้เลย`r`n(สำรองค่าเดิมไว้ให้อัตโนมัติ, การ์ดเครือข่ายอาจหลุดชั่วครู่)`r`n`r`nดำเนินการต่อหรือไม่?", 'Optimize ทันที', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    Reset-Recommended -Quiet
    Log '--- Optimize ทันที: ใช้ค่าแนะนำ ---'
    Invoke-ApplyAll
})

$btnSaveQos.Add_Click({
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    try {
        New-Backup $false
        Apply-Qos
        Update-Stats
        if ($script:qosSaved) { Log 'บันทึก QoS แล้ว (ไม่ได้รีสตาร์ทการ์ดเครือข่าย - ไม่หลุดเน็ต) หากยังไม่เห็นผลในเกม ลองเชื่อมต่อเซิร์ฟเวอร์ใหม่' }
    } catch { Log "เกิดข้อผิดพลาด: $($_.Exception.Message)" }
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
})

$btnRec.Add_Click({ Reset-Recommended })
$btnShow.Add_Click({
    Log '--- ค่า TCP ปัจจุบัน ---'
    foreach ($l in (& netsh int tcp show global)) { if ($l.Trim()) { Log $l.Trim() } }
    Log '--- QoS Policy ปัจจุบัน ---'
    $q = @(Get-NetQosPolicy -ErrorAction SilentlyContinue)
    if ($q.Count -eq 0) { Log '(ไม่มี)' }
    foreach ($p in $q) { Log ("{0} | app={1} | dscp={2} | throttle={3}" -f $p.Name, $p.AppPathName, $p.DSCPAction, $p.ThrottleRateAction) }
    Refresh-Tcp; Refresh-Adapter
})
$btnBackup.Add_Click({
    if ((Test-Path $BackupFile) -and ([System.Windows.Forms.MessageBox]::Show('มีไฟล์สำรองอยู่แล้ว ต้องการเขียนทับด้วยค่าปัจจุบันหรือไม่?', 'ยืนยัน', 'YesNo', 'Warning') -ne 'Yes')) { return }
    New-Backup $true
})
$btnRestore.Add_Click({
    if ([System.Windows.Forms.MessageBox]::Show('คืนค่าทั้งหมดตามไฟล์สำรอง?', 'ยืนยัน', 'YesNo', 'Question') -ne 'Yes') { return }
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    Restore-Backup
    Refresh-Tcp; Refresh-Adapter
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
})
$btnDelQos.Add_Click({ Remove-OurQos; Log 'ลบ QoS Policy ของโปรแกรมแล้ว' })
$btnFlush.Add_Click({ Clear-DnsClientCache; Log 'ล้าง DNS Cache แล้ว' })

$btnDnsTest.Add_Click({
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    Log '--- ทดสอบ DNS (ค่าเฉลี่ย ms ยิ่งต่ำยิ่งดี) ---'
    $domains = 'servers-frontend.fivem.net', 'runtime.fivem.net', 'cfx.re', 'google.com', 'cloudflare.com'
    foreach ($p in $dnsPresets) {
        if ((-not $p.P1) -or ($p.P1 -eq 'custom')) { continue }
        $times = @()
        foreach ($d in $domains) {
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $t = Measure-Command { Resolve-DnsName -Name $d -Server $p.P1 -Type A -DnsOnly -NoHostsFile -ErrorAction Stop | Out-Null }
                $times += $t.TotalMilliseconds
            } catch {}
        }
        if ($times.Count -gt 0) { Log ("{0}: {1:N0} ms (สำเร็จ {2}/{3})" -f $p.T, ($times | Measure-Object -Average).Average, $times.Count, $domains.Count) }
        else { Log "$($p.T): ทดสอบไม่ได้" }
    }
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
})

# ============================================================
#  เริ่มโปรแกรม
# ============================================================
$ErrorActionPreference = 'Continue'
Load-Adapters
if ($cmbAdapter.Items.Count -eq 0) {
    [void][System.Windows.Forms.MessageBox]::Show('ไม่พบการ์ดเครือข่ายจริงในเครื่อง')
}
Refresh-Tcp
Log 'พร้อมใช้งาน - ติ๊กรายการที่ต้องการ ปรับค่าได้อิสระ แล้วกด "ปรับใช้ที่เลือกทั้งหมด"'
Log "ไฟล์สำรองค่าเดิม: $BackupFile"
[void]$form.ShowDialog()
