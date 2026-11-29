<#
    Xbox One HDD Tool  -  a Windows 11 GUI for the XFiX / Juvenal Xbox One drive scripts
    -----------------------------------------------------------------------------------
    Re-implements every mode of create_xbox_drive.bat (v8.0) natively in PowerShell + WPF:

      Upgrade & copy  (b)  build a new drive and copy everything from the original
      New drive       (a)  build a standard 500GB / 1TB / 2TB drive without an original
      Fix GUIDs       (c)  write the real Xbox GUIDs without formatting
      Back up         (d)  copy "System Update" (or all partitions) to a folder
      Restore         (e)  copy a backup folder back onto a drive
      Check           (f)  chkdsk /f every Xbox partition
      Wipe            (g)  remove all partitions and GUIDs

    gdisk64.exe (GPT fdisk, GPL - see bin\COPYING) is used for partitioning and GUIDs, as in
    the original script. Credits: Juvenal (Team Xecuter), Ludvik Jerabek, XFiX, A1DR1K.

    USE AT YOUR OWN RISK. Destructive operations erase the selected disk.
#>

#region --- Bootstrap: STA + elevation ---------------------------------------------------
$ErrorActionPreference = 'Stop'
$ScriptPath = $MyInvocation.MyCommand.Path
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
$isSta = [Threading.Thread]::CurrentThread.ApartmentState -eq 'STA'

if (-not $isAdmin -or -not $isSta) {
    $exe = (Get-Process -Id $PID).Path
    $argList = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$ScriptPath`""
    try {
        if ($isAdmin) { Start-Process -FilePath $exe -ArgumentList $argList }
        else { Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs }
    } catch {
        Add-Type -AssemblyName PresentationFramework
        [Windows.MessageBox]::Show('Administrator rights are needed to partition drives. Run the tool again and choose Yes on the Windows prompt.',
            'Xbox One HDD Tool', 'OK', 'Warning') | Out-Null
    }
    exit
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
[System.Windows.Forms.Application]::EnableVisualStyles()

# ---- Startup diagnostics: every launch writes a short trace, and any fatal error is shown, never silent
$AppDataDir = Join-Path $env:LOCALAPPDATA 'XboxHddTool'
$StartupLog = Join-Path $AppDataDir 'logs\startup.log'
try { [void][IO.Directory]::CreateDirectory((Split-Path $StartupLog)); Set-Content -LiteralPath $StartupLog -Value '' -Encoding UTF8 } catch { }
function Trace-Startup([string]$m) { try { Add-Content -LiteralPath $StartupLog -Value ('{0:HH:mm:ss.fff}  {1}' -f (Get-Date), $m) -Encoding UTF8 } catch { } }
Trace-Startup "Starting. PowerShell $($PSVersionTable.PSVersion), admin=$isAdmin, STA=$isSta, script=$ScriptPath"
trap {
    Trace-Startup ("FATAL at line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, $_.Exception.ToString())
    try {
        [Windows.MessageBox]::Show("Xbox One HDD Tool couldn't start.`n`n$($_.Exception.Message)`n`nDetails were saved to:`n$StartupLog", 'Xbox One HDD Tool', 'OK', 'Error') | Out-Null
    } catch { }
    exit 2
}
try { Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File | Unblock-File -ErrorAction SilentlyContinue } catch { }

# Native GPT reader/writer (Windows partition manager IOCTLs). Shared with the worker runspace
# because both run in the same process.
$GptSource = @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;

namespace XboxHdd
{
    public class GptPartition
    {
        public int Number;
        public long Start;
        public long Length;
        public Guid Type;
        public Guid Id;
        public ulong Attributes;
        public string Name;
    }

    public class GptLayout
    {
        public int Style;            // 0 = MBR, 1 = GPT, 2 = RAW
        public Guid DiskId;
        public long FirstUsable;
        public long UsableLength;
        public int MaxCount;
        public GptPartition[] Partitions = new GptPartition[0];
    }

    // Reads and writes GPT layouts through Windows' own partition manager
    // (IOCTL_DISK_CREATE_DISK / GET_DRIVE_LAYOUT_EX / SET_DRIVE_LAYOUT_EX).
    // Struct offsets verified against winioctl.h (x64).
    // ---- Sector-by-sector imaging (Xbox Series X|S drives) ---------------------------------
    // Everything goes through IBlockIO so disks, image files and test doubles behave the same.

    public interface IBlockIO : IDisposable
    {
        long Length { get; }
        int Read(long position, byte[] buffer, int count);
        void Write(long position, byte[] buffer, int count);
        void Flush();
    }

    public sealed class DeviceIO : IBlockIO
    {
        const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000, FILE_SHARE_READ_WRITE = 3, OPEN_EXISTING = 3;
        const uint IOCTL_DISK_GET_LENGTH_INFO = 0x7405C;

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool ReadFile(SafeFileHandle h, byte[] buffer, int count, out int read, IntPtr overlapped);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool WriteFile(SafeFileHandle h, byte[] buffer, int count, out int written, IntPtr overlapped);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetFilePointerEx(SafeFileHandle h, long distance, out long newPosition, uint method);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool FlushFileBuffers(SafeFileHandle h);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr inBuf, int inSize, out long outValue, int outSize, out int returned, IntPtr overlapped);

        readonly SafeFileHandle handle;
        readonly int disk;
        public long Length { get; private set; }

        public DeviceIO(int disk, bool write)
        {
            this.disk = disk;
            handle = CreateFile(@"\\.\PhysicalDrive" + disk, GENERIC_READ | (write ? GENERIC_WRITE : 0), FILE_SHARE_READ_WRITE,
                                IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "Couldn't open disk " + disk);
            long len; int ret;
            if (!DeviceIoControl(handle, IOCTL_DISK_GET_LENGTH_INFO, IntPtr.Zero, 0, out len, 8, out ret, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Couldn't read the size of disk " + disk);
            Length = len;
        }

        void Seek(long position)
        {
            long np;
            if (!SetFilePointerEx(handle, position, out np, 0))
                throw new IOException("Seek to byte " + position + " on disk " + disk + " failed", Marshal.GetHRForLastWin32Error());
        }

        public int Read(long position, byte[] buffer, int count)
        {
            Seek(position);
            int read;
            if (!ReadFile(handle, buffer, count, out read, IntPtr.Zero))
            {
                int err = Marshal.GetLastWin32Error();
                throw new IOException("Read error at byte " + position + " on disk " + disk + ": " + new Win32Exception(err).Message, err);
            }
            return read;
        }

        public void Write(long position, byte[] buffer, int count)
        {
            Seek(position);
            int written;
            if (!WriteFile(handle, buffer, count, out written, IntPtr.Zero) || written != count)
            {
                int err = Marshal.GetLastWin32Error();
                throw new IOException("Write error at byte " + position + " on disk " + disk + ": " + new Win32Exception(err).Message, err);
            }
        }

        public void Flush() { FlushFileBuffers(handle); }
        public void Dispose() { handle.Dispose(); }
    }

    public sealed class FileIO : IBlockIO
    {
        readonly FileStream fs;
        public FileIO(string path, bool write)
        {
            fs = write ? new FileStream(path, FileMode.Create, FileAccess.ReadWrite, FileShare.Read, 1 << 20)
                       : new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20);
        }
        public long Length { get { return fs.Length; } }
        public int Read(long position, byte[] buffer, int count)
        {
            fs.Position = position;
            int total = 0;
            while (total < count) { int n = fs.Read(buffer, total, count - total); if (n <= 0) break; total += n; }
            return total;
        }
        public void Write(long position, byte[] buffer, int count) { fs.Position = position; fs.Write(buffer, 0, count); }
        public void Flush() { fs.Flush(true); }
        public void Dispose() { fs.Dispose(); }
    }

    // Copies Length bytes from Source to every Destination, hashing as it goes.
    // Unreadable areas are retried sector by sector; sectors that still fail are written as zeros and recorded.
    public sealed class RawCopy : IDisposable
    {
        readonly IBlockIO source;
        readonly IBlockIO[] destinations;
        readonly int sector;
        readonly byte[] buffer, one;
        readonly SHA256 sha = SHA256.Create();
        public readonly long Length;
        public long Position { get; private set; }
        public long BadSectorCount { get; private set; }
        public readonly System.Collections.Generic.List<long> BadSectors = new System.Collections.Generic.List<long>();
        public string Hash { get; private set; }
        public bool Done { get { return Position >= Length; } }

        public RawCopy(IBlockIO source, IBlockIO[] destinations, long length, int sectorSize, int bufferBytes)
        {
            if (sectorSize <= 0 || bufferBytes % sectorSize != 0) throw new ArgumentException("Buffer must be a whole number of sectors");
            if (length % sectorSize != 0) throw new ArgumentException("Length must be a whole number of sectors");
            this.source = source; this.destinations = destinations; this.sector = sectorSize; this.Length = length;
            buffer = new byte[bufferBytes];
            one = new byte[sectorSize];
        }

        int ReadFully(long position, byte[] target, int count)
        {
            int total = 0;
            while (total < count)
            {
                int n;
                if (total == 0) n = source.Read(position, target, count);
                else
                {
                    byte[] rest = new byte[count - total];
                    n = source.Read(position + total, rest, rest.Length);
                    Buffer.BlockCopy(rest, 0, target, total, n);
                }
                if (n <= 0) break;
                total += n;
            }
            return total;
        }

        void ReadChunk(long position, int count)
        {
            try
            {
                if (ReadFully(position, buffer, count) == count) return;
            }
            catch (IOException) { }
            // Salvage: go sector by sector so one bad spot only costs one sector
            for (int off = 0; off < count; off += sector)
            {
                bool ok = false;
                try { ok = source.Read(position + off, one, sector) == sector; } catch (IOException) { }
                if (ok) Buffer.BlockCopy(one, 0, buffer, off, sector);
                else
                {
                    Array.Clear(buffer, off, sector);
                    BadSectorCount++;
                    if (BadSectors.Count < 100000) BadSectors.Add((position + off) / sector);
                }
            }
        }

        // Processes up to 'budget' bytes; call repeatedly until Done, then call Finish.
        public void Step(long budget)
        {
            long end = Math.Min(Length, Position + Math.Max(budget, buffer.Length));
            while (Position < end)
            {
                int count = (int)Math.Min(buffer.Length, end - Position);
                ReadChunk(Position, count);
                foreach (var d in destinations) d.Write(Position, buffer, count);
                sha.TransformBlock(buffer, 0, count, null, 0);
                Position += count;
            }
        }

        public void Finish()
        {
            sha.TransformFinalBlock(new byte[0], 0, 0);
            Hash = BitConverter.ToString(sha.Hash).Replace("-", "");
            foreach (var d in destinations) d.Flush();
        }

        public void Dispose() { sha.Dispose(); }
    }

    // Hashes the first Length bytes of a disk or file, for verification after a copy.
    public sealed class RawHash : IDisposable
    {
        readonly IBlockIO io;
        readonly byte[] buffer;
        readonly SHA256 sha = SHA256.Create();
        public readonly long Length;
        public long Position { get; private set; }
        public string Hash { get; private set; }
        public bool Done { get { return Position >= Length; } }

        public RawHash(IBlockIO io, long length, int bufferBytes) { this.io = io; Length = length; buffer = new byte[bufferBytes]; }

        public void Step(long budget)
        {
            long end = Math.Min(Length, Position + Math.Max(budget, buffer.Length));
            while (Position < end)
            {
                int count = (int)Math.Min(buffer.Length, end - Position);
                int total = 0;
                while (total < count)
                {
                    byte[] tmp = total == 0 ? buffer : new byte[count - total];
                    int n = io.Read(Position + total, tmp, count - total);
                    if (n <= 0) throw new IOException("Unexpected end of data at byte " + (Position + total));
                    if (total > 0) Buffer.BlockCopy(tmp, 0, buffer, total, n);
                    total += n;
                }
                sha.TransformBlock(buffer, 0, count, null, 0);
                Position += count;
            }
        }

        public string Finish()
        {
            sha.TransformFinalBlock(new byte[0], 0, 0);
            Hash = BitConverter.ToString(sha.Hash).Replace("-", "");
            return Hash;
        }

        public void Dispose() { sha.Dispose(); }
    }

    public static class Raw
    {
        // True when the first bytes of a disk contain anything but zeros (used to spot drives Windows can't read)
        public static bool HasData(int disk, int bytes)
        {
            try
            {
                using (var d = new DeviceIO(disk, false))
                {
                    var b = new byte[bytes];
                    int n = d.Read(0, b, bytes);
                    for (int i = 0; i < n; i++) if (b[i] != 0) return true;
                    return false;
                }
            }
            catch { return false; }
        }
    }

    public static class Native
    {
        [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
        public static bool Activate(string title)
        {
            IntPtr h = FindWindow(null, title);
            if (h == IntPtr.Zero) return false;
            ShowWindow(h, 9);   // SW_RESTORE
            return SetForegroundWindow(h);
        }
    }

    public static class Gpt
    {
        const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000;
        const uint FILE_SHARE_READ_WRITE = 3, OPEN_EXISTING = 3;
        const uint IOCTL_DISK_GET_DRIVE_LAYOUT_EX = 0x70050;
        const uint IOCTL_DISK_SET_DRIVE_LAYOUT_EX = 0x7C054;
        const uint IOCTL_DISK_CREATE_DISK = 0x7C058;
        const uint IOCTL_DISK_UPDATE_PROPERTIES = 0x70140;
        const int HEADER = 48, ENTRY = 144, NAME_CHARS = 36;

        public static readonly Guid BasicData = new Guid("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7");

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool DeviceIoControl(SafeFileHandle h, uint code, IntPtr inBuf, int inSize, IntPtr outBuf, int outSize, out int returned, IntPtr overlapped);

        static SafeFileHandle Open(int disk, bool write)
        {
            var h = CreateFile(@"\\.\PhysicalDrive" + disk, GENERIC_READ | (write ? GENERIC_WRITE : 0),
                               FILE_SHARE_READ_WRITE, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
            if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "Couldn't open disk " + disk);
            return h;
        }

        static void Ioctl(SafeFileHandle h, uint code, IntPtr inBuf, int inSize, IntPtr outBuf, int outSize, string what)
        {
            int ret;
            if (!DeviceIoControl(h, code, inBuf, inSize, outBuf, outSize, out ret, IntPtr.Zero))
                throw new Win32Exception(Marshal.GetLastWin32Error(), what + " failed");
        }

        static void PutGuid(IntPtr p, int off, Guid g) { Marshal.Copy(g.ToByteArray(), 0, p + off, 16); }
        static Guid GetGuid(IntPtr p, int off) { var b = new byte[16]; Marshal.Copy(p + off, b, 0, 16); return new Guid(b); }

        public static GptLayout Parse(IntPtr buf)
        {
            var l = new GptLayout();
            l.Style = Marshal.ReadInt32(buf, 0);
            int count = Marshal.ReadInt32(buf, 4);
            if (l.Style != 1) return l;
            l.DiskId = GetGuid(buf, 8);
            l.FirstUsable = Marshal.ReadInt64(buf, 24);
            l.UsableLength = Marshal.ReadInt64(buf, 32);
            l.MaxCount = Marshal.ReadInt32(buf, 40);
            var list = new System.Collections.Generic.List<GptPartition>();
            for (int i = 0; i < count; i++)
            {
                int o = HEADER + i * ENTRY;
                var p = new GptPartition();
                p.Start = Marshal.ReadInt64(buf, o + 8);
                p.Length = Marshal.ReadInt64(buf, o + 16);
                p.Number = Marshal.ReadInt32(buf, o + 24);
                p.Type = GetGuid(buf, o + 32);
                p.Id = GetGuid(buf, o + 48);
                p.Attributes = (ulong)Marshal.ReadInt64(buf, o + 64);
                string nm = Marshal.PtrToStringUni(buf + o + 72, NAME_CHARS);
                int z = nm.IndexOf('\0');
                p.Name = z >= 0 ? nm.Substring(0, z) : nm;
                if (p.Type != Guid.Empty && p.Length > 0) list.Add(p);
            }
            list.Sort((a, b) => a.Start.CompareTo(b.Start));
            l.Partitions = list.ToArray();
            return l;
        }

        public static int BufferSize(GptLayout l) { return HEADER + ENTRY * Math.Max(1, l.Partitions.Length); }

        public static void Build(GptLayout l, IntPtr buf, int size)
        {
            int count = l.Partitions.Length;
            for (int i = 0; i < size; i++) Marshal.WriteByte(buf, i, 0);
            Marshal.WriteInt32(buf, 0, 1);
            Marshal.WriteInt32(buf, 4, count);
            PutGuid(buf, 8, l.DiskId);
            Marshal.WriteInt64(buf, 24, l.FirstUsable);
            Marshal.WriteInt64(buf, 32, l.UsableLength);
            Marshal.WriteInt32(buf, 40, l.MaxCount > 0 ? l.MaxCount : 128);
            for (int i = 0; i < count; i++)
            {
                var p = l.Partitions[i];
                int o = HEADER + i * ENTRY;
                if (p.Name != null && p.Name.Length > NAME_CHARS) throw new ArgumentException("Partition name too long: " + p.Name);
                Marshal.WriteInt32(buf, o + 0, 1);              // PARTITION_STYLE_GPT
                Marshal.WriteInt64(buf, o + 8, p.Start);
                Marshal.WriteInt64(buf, o + 16, p.Length);
                Marshal.WriteInt32(buf, o + 24, i + 1);
                Marshal.WriteByte(buf, o + 28, 1);              // RewritePartition = TRUE
                PutGuid(buf, o + 32, p.Type);
                PutGuid(buf, o + 48, p.Id);
                Marshal.WriteInt64(buf, o + 64, (long)p.Attributes);
                char[] name = (p.Name ?? "").ToCharArray();
                Marshal.Copy(name, 0, buf + o + 72, name.Length);
            }
        }

        public static GptLayout Read(int disk)
        {
            using (var h = Open(disk, false))
            {
                int size = HEADER + ENTRY * 128;
                for (int attempt = 0; attempt < 4; attempt++)
                {
                    IntPtr buf = Marshal.AllocHGlobal(size);
                    try
                    {
                        int ret;
                        if (!DeviceIoControl(h, IOCTL_DISK_GET_DRIVE_LAYOUT_EX, IntPtr.Zero, 0, buf, size, out ret, IntPtr.Zero))
                        {
                            int err = Marshal.GetLastWin32Error();
                            if (err == 122 || err == 234) { size *= 2; continue; }   // buffer too small
                            throw new Win32Exception(err, "Reading the partition table of disk " + disk + " failed");
                        }
                        return Parse(buf);
                    }
                    finally { Marshal.FreeHGlobal(buf); }
                }
                throw new InvalidOperationException("The partition table of disk " + disk + " is too large to read.");
            }
        }

        // Writes a new, empty GPT with the given disk GUID (like gdisk 'o').
        public static void CreateEmpty(int disk, Guid diskId)
        {
            using (var h = Open(disk, true))
            {
                IntPtr buf = Marshal.AllocHGlobal(24);
                try
                {
                    for (int i = 0; i < 24; i++) Marshal.WriteByte(buf, i, 0);
                    Marshal.WriteInt32(buf, 0, 1);          // PARTITION_STYLE_GPT
                    PutGuid(buf, 4, diskId);
                    Marshal.WriteInt32(buf, 20, 128);       // MaxPartitionCount
                    Ioctl(h, IOCTL_DISK_CREATE_DISK, buf, 24, IntPtr.Zero, 0, "Creating a GPT on disk " + disk);
                }
                finally { Marshal.FreeHGlobal(buf); }
                Ioctl(h, IOCTL_DISK_UPDATE_PROPERTIES, IntPtr.Zero, 0, IntPtr.Zero, 0, "Refreshing disk " + disk);
            }
        }

        // Writes the whole GPT (disk GUID, every partition's offset, size, type, GUID and name) in one call.
        public static void Write(int disk, GptLayout l)
        {
            int size = BufferSize(l);
            using (var h = Open(disk, true))
            {
                IntPtr buf = Marshal.AllocHGlobal(size);
                try
                {
                    Build(l, buf, size);
                    Ioctl(h, IOCTL_DISK_SET_DRIVE_LAYOUT_EX, buf, size, IntPtr.Zero, 0, "Writing the partition table of disk " + disk);
                }
                finally { Marshal.FreeHGlobal(buf); }
                Ioctl(h, IOCTL_DISK_UPDATE_PROPERTIES, IntPtr.Zero, 0, IntPtr.Zero, 0, "Refreshing disk " + disk);
            }
        }
    }
}
'@
# Compiling C# takes a few seconds, so it's done once and cached by content hash
if (-not ('XboxHdd.Gpt' -as [type])) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $hash = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($GptSource))) -replace '-', '').Substring(0, 16)
    $cacheDll = Join-Path $AppDataDir "cache\xboxhdd-$hash.dll"
    if (Test-Path -LiteralPath $cacheDll) {
        try { Add-Type -LiteralPath $cacheDll -ErrorAction Stop; Trace-Startup 'Loaded cached disk component' }
        catch { Trace-Startup "Cached component unusable: $($_.Exception.Message)"; Remove-Item -LiteralPath $cacheDll -Force -ErrorAction SilentlyContinue }
    }
    if (-not ('XboxHdd.Gpt' -as [type])) {
        try {
            [void][IO.Directory]::CreateDirectory((Split-Path $cacheDll))
            Add-Type -TypeDefinition $GptSource -Language CSharp -OutputAssembly $cacheDll -OutputType Library -ErrorAction Stop
            if (-not ('XboxHdd.Gpt' -as [type])) { Add-Type -LiteralPath $cacheDll -ErrorAction Stop }
            Trace-Startup 'Compiled and cached disk component'
        } catch {
            Trace-Startup "Caching failed ($($_.Exception.Message)); compiling in memory"
            Remove-Item -LiteralPath $cacheDll -Force -ErrorAction SilentlyContinue
            if (-not ('XboxHdd.Gpt' -as [type])) { Add-Type -TypeDefinition $GptSource -Language CSharp -ErrorAction Stop }
        }
    }
}

# ---- Single instance: a second launch brings the running window forward instead of starting twice
$PidFile = Join-Path $AppDataDir 'running.pid'
$created = $false
$script:AppMutex = New-Object Threading.Mutex($true, 'Local\XboxHddTool.SingleInstance', [ref]$created)
if (-not $created) {
    Trace-Startup 'Another copy is already running'
    if ([XboxHdd.Native]::Activate('Xbox One HDD Tool')) { exit 0 }
    $other = $null
    try { $other = Get-Process -Id ([int](Get-Content -LiteralPath $PidFile -ErrorAction Stop)) -ErrorAction Stop } catch { }
    $answer = [Windows.MessageBox]::Show("Another copy of Xbox One HDD Tool is running but its window can't be found. It may be stuck.`n`nClose it and start a new one?", 'Xbox One HDD Tool', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { exit 0 }
    if ($other) { try { Stop-Process -Id $other.Id -Force -ErrorAction Stop; $other.WaitForExit(5000) | Out-Null } catch { } }
    try { if (-not $script:AppMutex.WaitOne(5000)) { throw 'still held' } }
    catch [Threading.AbandonedMutexException] { }   # the old copy died holding it: we own it now
    catch { [Windows.MessageBox]::Show("The other copy couldn't be closed. Restart Windows and try again.", 'Xbox One HDD Tool', 'OK', 'Error') | Out-Null; exit 2 }
}
try { Set-Content -LiteralPath $PidFile -Value $PID -Encoding ASCII } catch { }
Trace-Startup 'Disk component ready'
#endregion

#region --- Shared constants & helpers (also injected into the worker runspace) -----------
$SharedCode = @'
$G = @{
    Disk500   = 'A2344BDB-D6DE-4766-9EB5-4109A12228E5'
    Disk1TB   = '25E8A1B2-0B2A-4474-93FA-35B847D97EE5'
    Disk2TB   = '5B114955-4A1C-45C4-86DC-D95070008139'
    DiskDupe  = 'C2D8931D-F53C-4057-B8C0-945B128D7866'
}
# Roles in their canonical order. Real = console GUIDs, Dupe = temporary GUIDs used while
# the original drive is still connected (avoids Windows "signature collision").
$Roles = [ordered]@{
    Temp    = @{ Label='Temp Content';    Folder='Temp_Content';    MB=41984; Real='B3727DA5-A3AC-4B3D-9FD6-2EA54441011B'; Dupe='81002B01-E45E-4B55-A87B-6E3FC679856D'; Color='#7A8088' }
    User    = @{ Label='User Content';    Folder='User_Content';    MB=0;     Real='869BB5E0-3356-4BE6-85F7-29323A675CC7'; Dupe='3AF0ED71-7DAE-4105-9ABB-46D6A4F35751'; Color='#107C10' }
    Support = @{ Label='System Support';  Folder='System_Support';  MB=40960; Real='C90D7A47-CCB9-4CBA-8C66-0459F6B85724'; Dupe='F9C3D4AF-0F6A-4878-A702-6AB67E599979'; Color='#2D7DD2' }
    Update  = @{ Label='System Update';   Folder='System_Update';   MB=12288; Real='9A056AD7-32ED-4141-AEB1-AFB9BD5565DC'; Dupe='E3833609-D4FC-4CF1-BCB6-7B8CDC46A44F'; Color='#D9A21B' }
    Update2 = @{ Label='System Update 2'; Folder='System_Update_2'; MB=7168;  Real='24B2197C-9D01-45F9-A8E1-DBBCFA161EB2'; Dupe='7FCF2B0F-B6A0-42DA-9BF9-F3B26E70F2FC'; Color='#C8642A' }
}
$FixedMB   = 41984 + 40960 + 12288 + 7168          # everything except User Content
$MaxUserMB = 1993728                                # 1947 GB cap used by the original script

function Clean-Guid([string]$guid) { if ($guid) { $guid.Trim('{', '}', ' ').ToUpperInvariant() } else { '' } }

function Get-DiskGuidClass([string]$guid) {
    switch (Clean-Guid $guid) {
        $G.Disk500  { return '500GB' }
        $G.Disk1TB  { return '1TB' }
        $G.Disk2TB  { return '2TB' }
        $G.DiskDupe { return 'Temporary' }
        default     { return $null }
    }
}

# Work out which Xbox partition a Windows partition is: GUID first, then label, then size.
function Get-PartRole($part, [string]$label) {
    $pg = Clean-Guid $part.Guid
    foreach ($k in $Roles.Keys) { if ($pg -eq $Roles[$k].Real -or $pg -eq $Roles[$k].Dupe) { return $k } }
    if ($label) {
        $l = $label -replace '^D(?=(Temp|User|System))', ''
        foreach ($k in $Roles.Keys) { if ($l -eq $Roles[$k].Label) { return $k } }
    }
    $mb = [math]::Round($part.Size / 1MB)
    foreach ($k in 'Temp', 'Support', 'Update', 'Update2') { if ($mb -eq $Roles[$k].MB) { return $k } }
    return $null
}

function Format-Size([double]$bytes) {
    if ($bytes -ge 1TB) { return ('{0:N2} TB' -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ('{0:N0} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N0} MB' -f ($bytes / 1MB)) }
    return ('{0:N0} KB' -f ($bytes / 1KB))
}
'@
. ([scriptblock]::Create($SharedCode))

$Layouts = @(
    [pscustomobject]@{ Id='std500';  Title='500 GB standard'; Detail='365 GB for games and apps'; Class='500GB'; DiskGuid=$G.Disk500; UserMB=373760;  Auto=$false }
    [pscustomobject]@{ Id='std1tb';  Title='1 TB standard';   Detail='781 GB for games and apps'; Class='1TB';   DiskGuid=$G.Disk1TB; UserMB=799744;  Auto=$false }
    [pscustomobject]@{ Id='std2tb';  Title='2 TB standard';   Detail='1,662 GB for games and apps'; Class='2TB'; DiskGuid=$G.Disk2TB; UserMB=1701888; Auto=$false }
    [pscustomobject]@{ Id='auto500'; Title='Use the whole drive'; Detail='Identifies as 500 GB'; Class='500GB'; DiskGuid=$G.Disk500; UserMB=0; Auto=$true }
    [pscustomobject]@{ Id='auto1tb'; Title='Use the whole drive'; Detail='Identifies as 1 TB';   Class='1TB';   DiskGuid=$G.Disk1TB; UserMB=0; Auto=$true }
    [pscustomobject]@{ Id='auto2tb'; Title='Use the whole drive'; Detail='Identifies as 2 TB';   Class='2TB';   DiskGuid=$G.Disk2TB; UserMB=0; Auto=$true }
)

function Get-UserMB($layout, [uint64]$diskBytes) {
    if (-not $layout.Auto) { return $layout.UserMB }
    $free = [double]$diskBytes - ($FixedMB * 1MB) - 4MB     # GPT headers + alignment
    $mb = [math]::Floor($free / 1GB) * 1024
    if ($mb -gt $MaxUserMB) { $mb = $MaxUserMB }
    return [int64]$mb
}
function Test-LayoutFits($layout, [uint64]$diskBytes) {
    $need = ((Get-UserMB $layout $diskBytes) + $FixedMB) * 1MB + 4MB
    return ($diskBytes -ge $need) -and ((Get-UserMB $layout $diskBytes) -gt 0)
}

$AppVersion = '1.6.0'
$GdiskPath = Join-Path $PSScriptRoot 'bin\gdisk64.exe'
$LogDir    = Join-Path $env:LOCALAPPDATA 'XboxHddTool\logs'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
#endregion

#region --- Worker (runs in a background runspace) ----------------------------------------
$WorkerCode = @'
$ErrorActionPreference = 'Stop'
$script:cur = -1
$script:warnings = 0
$script:restartShell = $false
$script:reOnline = @()

function Log([string]$m, [string]$lvl = 'info') {
    $prefix = switch ($lvl) { 'ok' { '  OK  ' } 'warn' { ' WARN ' } 'error' { ' FAIL ' } 'cmd' { '   >  ' } default { '      ' } }
    $line = '{0:HH:mm:ss} {1}{2}' -f (Get-Date), $prefix, $m
    $sync.Log.Enqueue($line)
    try { Add-Content -LiteralPath $sync.LogPath -Value $line -Encoding UTF8 } catch { }
}
function Warn([string]$m) { $script:warnings++; Log $m 'warn' }
function Set-Status([string]$t) { $sync.Status = $t }
function Set-Pct([double]$inner) {
    # Overall progress = completed steps + fraction of the current step
    $n = $sync.Steps.Count
    if ($n -gt 0) { $sync.Percent = [math]::Min([double]100, (($script:cur + [math]::Max([double]0, [math]::Min([double]1, [double]$inner))) / $n) * 100) }
}
function Check-Cancel { if ($sync.Cancel) { throw [System.OperationCanceledException]::new('Cancelled') } }

function Define-Steps([string[]]$names) {
    $sync.Steps = $names
    $sync.StepState = [string[]](@('pending') * $names.Count)
    $sync.StepsVersion++
}
function Next-Step {
    Check-Cancel
    if ($script:cur -ge 0) { $sync.StepState[$script:cur] = 'done' }
    $script:cur++
    $sync.StepState[$script:cur] = 'running'
    $sync.StepsVersion++
    Set-Pct 0
    Set-Status $sync.Steps[$script:cur]
    if ($script:stepWatch) { Log ("Step took {0:N1} s" -f $script:stepWatch.Elapsed.TotalSeconds) }
    $script:stepWatch = [Diagnostics.Stopwatch]::StartNew()
    Log ''
    Log ("Step {0} of {1}: {2}" -f ($script:cur + 1), $sync.Steps.Count, $sync.Steps[$script:cur]) 'info'
}

function Run-Proc([string]$file, [string]$arguments, [string[]]$stdin, [switch]$Killable, [scriptblock]$OnLine) {
    Log "$([IO.Path]::GetFileName($file)) $arguments" 'cmd'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $file; $psi.Arguments = $arguments
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = [bool]$stdin
    $oem = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
    $psi.StandardOutputEncoding = $oem; $psi.StandardErrorEncoding = $oem
    $p = [System.Diagnostics.Process]::Start($psi)
    if ($Killable) { $sync.Proc = $p }
    if ($stdin) { foreach ($l in $stdin) { $p.StandardInput.WriteLine($l) }; $p.StandardInput.Close() }
    $errTask = $p.StandardError.ReadToEndAsync()
    $all = New-Object System.Text.StringBuilder
    while ($null -ne ($line = $p.StandardOutput.ReadLine())) {
        [void]$all.AppendLine($line)
        if ($OnLine) { & $OnLine $line } elseif ($line.Trim()) { Log ('        ' + $line.TrimEnd()) }
    }
    $p.WaitForExit()
    $sync.Proc = $null
    $err = $errTask.Result
    if ($err -and $err.Trim()) { Log ('        ' + $err.Trim()) }
    return [pscustomobject]@{ Code = $p.ExitCode; Output = $all.ToString() + $err }
}

# ---- Drive identity: make sure every write goes to the drive the user picked
function Resolve-Disk($ident, [string]$role) {
    if (-not $ident) { throw "No $role drive was passed to the task." }
    $all = @(Get-Disk)
    $m = @($all | Where-Object { $ident.Path -and $_.Path -eq $ident.Path })
    if ($m.Count -eq 0 -and $ident.UniqueId) { $m = @($all | Where-Object { $_.UniqueId -eq $ident.UniqueId }) }
    if ($m.Count -eq 0) { throw "The $role drive ($($ident.Name)) is no longer connected. Reconnect it, select Refresh drives and pick it again." }
    if ($m.Count -gt 1) { throw "The $role drive ($($ident.Name)) can't be told apart from another connected drive. Disconnect drives you aren't using and try again." }
    $d = $m[0]
    if ([int]$d.Number -ne [int]$ident.Number) { throw "The $role drive is now Disk $($d.Number) instead of Disk $($ident.Number). The drive list changed after you picked it. Select Refresh drives and pick it again." }
    if ([uint64]$d.Size -ne [uint64]$ident.Size) { throw "Disk $($ident.Number) reports a different size than when you picked it. Select Refresh drives and pick it again." }
    return [int]$d.Number
}
function Assert-Disk($ident, [string]$role) { $null = Resolve-Disk $ident $role }

# ---- Native GPT writing through Windows' partition manager, with read-back verification
function Write-XboxGpt([int]$n, [string]$diskGuid, [string]$gkey, [int64]$userMB) {
    [XboxHdd.Gpt]::CreateEmpty($n, [guid]$diskGuid)
    Log 'Created a new, empty GPT' 'ok'
    $lay = [XboxHdd.Gpt]::Read($n)
    if ($lay.Style -ne 1) { throw "Windows didn't create a GPT on disk $n." }
    $start = [int64]1MB
    $list = New-Object System.Collections.Generic.List[XboxHdd.GptPartition]
    foreach ($k in 'Temp', 'User', 'Support', 'Update', 'Update2') {
        $mb = if ($k -eq 'User') { [int64]$userMB } else { [int64]$Roles[$k].MB }
        $p = New-Object XboxHdd.GptPartition
        $p.Start = $start
        $p.Length = $mb * 1MB
        $p.Type = [XboxHdd.Gpt]::BasicData
        $p.Id = [guid]$Roles[$k].$gkey
        $p.Name = $Roles[$k].Label
        $list.Add($p)
        $start += $p.Length
    }
    $end = $lay.FirstUsable + $lay.UsableLength
    if ($start -gt $end) { throw ("The layout needs {0}, but disk {1} only has {2} of usable space. Choose a smaller layout." -f (Format-Size $start), $n, (Format-Size $end)) }
    $lay.DiskId = [guid]$diskGuid
    $lay.Partitions = $list.ToArray()
    [XboxHdd.Gpt]::Write($n, $lay)
    Log 'Wrote the disk GUID and all five partitions in one operation' 'ok'
    return , $lay.Partitions
}

function Assert-Gpt([int]$n, [string]$diskGuid, $expected) {
    Update-HostStorageCache -ErrorAction SilentlyContinue
    $a = [XboxHdd.Gpt]::Read($n)
    if ($a.Style -ne 1) { throw "Disk $n has no GPT after writing it." }
    $bad = @()
    if ($a.DiskId -ne [guid]$diskGuid) { $bad += "the disk GUID is $($a.DiskId), expected $diskGuid" }
    if ($a.Partitions.Count -ne $expected.Count) { $bad += "found $($a.Partitions.Count) partitions, expected $($expected.Count)" }
    else {
        for ($i = 0; $i -lt $expected.Count; $i++) {
            $e = $expected[$i]; $got = $a.Partitions[$i]; $nm = $e.Name
            if ($got.Start -ne $e.Start) { $bad += "$nm starts at byte $($got.Start), expected $($e.Start)" }
            if ($got.Length -ne $e.Length) { $bad += "$nm is $($got.Length) bytes, expected $($e.Length)" }
            if ($got.Id -ne $e.Id) { $bad += "$nm has GUID $($got.Id), expected $($e.Id)" }
            if ($got.Type -ne $e.Type) { $bad += "$nm has partition type $($got.Type), expected $($e.Type)" }
            if ($got.Name -ne $e.Name) { $bad += "partition $($i + 1) is named '$($got.Name)', expected '$nm'" }
        }
    }
    if ($bad.Count) {
        foreach ($b in $bad) { Log $b 'error' }
        throw "The partition table on disk $n doesn't match what was written: $($bad[0])."
    }
    Log ("Read back and verified: disk GUID and all {0} partitions match exactly" -f $expected.Count) 'ok'
    foreach ($got in $a.Partitions) {
        Log ("        {0,-16} offset {1,16:N0}  {2,10}  {3}" -f $got.Name, $got.Start, (Format-Size $got.Length), $got.Id.ToString().ToUpperInvariant())
    }
}

function Log-GdiskListing([int]$n) {
    # Independent, read-only second opinion from GPT fdisk, if it's present
    if (-not $sync.Gdisk -or -not (Test-Path -LiteralPath $sync.Gdisk)) { return }
    Log 'Second opinion from gdisk (read-only):'
    try { $null = Run-Proc $sync.Gdisk "-l \\.\physicaldrive$n" @('q', 'q', 'q') } catch { Log "gdisk listing skipped: $($_.Exception.Message)" }
}

function Stop-Autoplay {
    # Stops Windows' "You need to format the disk" pop-ups while partitions appear
    $svc = Get-Service ShellHWDetection -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq 'Running') {
        Stop-Service ShellHWDetection -Force -ErrorAction SilentlyContinue
        $script:restartShell = $true
    }
}

function Prepare-Disk([int]$n, [switch]$Write) {
    $d = Get-Disk -Number $n
    if ($d.IsBoot -or $d.IsSystem) { throw "Disk $n is a Windows boot or system disk. It can't be used." }
    $hasC = Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -eq 'C' }
    if ($hasC) { throw "Disk $n contains drive C:. It can't be used." }
    if ($d.IsOffline) { Set-Disk -Number $n -IsOffline $false; Log "Disk $n brought online" 'ok' }
    if ($Write -and $d.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false; Log "Disk $n made writable" 'ok' }
    if ($Write -and $d.LogicalSectorSize -and $d.LogicalSectorSize -ne 512) {
        Warn "Disk $n uses $($d.LogicalSectorSize)-byte sectors. Xbox One consoles expect 512-byte sectors, so it may not work in the console."
    }
    Log ("Disk {0}: {1}, {2}, {3}" -f $n, $d.FriendlyName, (Format-Size $d.Size), $d.BusType)
    return $d
}

function Wait-Partitions([int]$n, [int]$expect, [int]$timeout = 120) {
    Set-Status 'Waiting for Windows to detect the partitions'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Seconds 3
    while ($sw.Elapsed.TotalSeconds -lt $timeout) {
        Check-Cancel
        Update-HostStorageCache -ErrorAction SilentlyContinue
        try { Update-Disk -Number $n -ErrorAction SilentlyContinue | Out-Null } catch { }
        $d = Get-Disk -Number $n
        if ($d.IsOffline) { try { Set-Disk -Number $n -IsOffline $false | Out-Null } catch { } }
        $parts = @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { $_.PartitionNumber -ge 1 } | Sort-Object PartitionNumber)
        $ready = @($parts | Where-Object { ($_.AccessPaths -join ' ') -match 'Volume\{' })
        Set-Pct ([math]::Min([double]0.95, [double]($sw.Elapsed.TotalSeconds / 30)))
        if ($parts.Count -eq $expect -and $ready.Count -eq $expect) {
            Start-Sleep -Seconds 2
            Log "Windows sees $expect partition(s) on disk $n" 'ok'
            return $parts
        }
        Start-Sleep -Seconds 2
    }
    throw "Windows didn't detect $expect partitions on disk $n within $timeout seconds. Unplug and reconnect the drive, then run Fix GUIDs."
}

function Get-Letter([int]$n, [int]$pn) {
    $p = Get-Partition -DiskNumber $n -PartitionNumber $pn
    if ([char]::IsLetter($p.DriveLetter)) { return "$($p.DriveLetter):" }
    Add-PartitionAccessPath -DiskNumber $n -PartitionNumber $pn -AssignDriveLetter -ErrorAction Stop | Out-Null
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 700
        $p = Get-Partition -DiskNumber $n -PartitionNumber $pn
        if ([char]::IsLetter($p.DriveLetter)) { return "$($p.DriveLetter):" }
    }
    throw "Couldn't assign a drive letter to partition $pn on disk $n. Free up some drive letters and try again."
}

function Get-XboxMap([int]$n) {
    $map = [ordered]@{}
    $parts = @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { $_.PartitionNumber -ge 1 } | Sort-Object PartitionNumber)
    $unknown = @()
    foreach ($p in $parts) {
        $label = $null
        try { $label = ($p | Get-Volume -ErrorAction SilentlyContinue).FileSystemLabel } catch { }
        $role = Get-PartRole $p $label
        if ($role -and -not $map.Contains($role)) { $map[$role] = $p } else { $unknown += $p }
    }
    if (-not $map.Contains('User') -and $unknown.Count -ge 1) {
        $map['User'] = $unknown | Sort-Object Size -Descending | Select-Object -First 1
    }
    return $map
}

function Log-DiskContents([int]$n) {
    $d = Get-Disk -Number $n
    $parts = @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { $_.PartitionNumber -ge 1 } | Sort-Object PartitionNumber)
    Log ("Disk {0} is {1} with {2} partition(s), disk GUID {3}" -f $n, $d.PartitionStyle, $parts.Count, $(if ($d.Guid) { Clean-Guid $d.Guid } else { 'none' }))
    foreach ($p in $parts) {
        $label = ''
        try { $label = ($p | Get-Volume -ErrorAction SilentlyContinue).FileSystemLabel } catch { }
        Log ("        #{0}  {1,10}  {2}  '{3}'" -f $p.PartitionNumber, (Format-Size $p.Size), (Clean-Guid $p.Guid), $label)
    }
}

function Show-Layout([int]$n) {
    Update-HostStorageCache -ErrorAction SilentlyContinue
    $d = Get-Disk -Number $n
    $cls = Get-DiskGuidClass $d.Guid
    Log ("Disk GUID   {0}  ({1})" -f (Clean-Guid $d.Guid), $(if ($cls) { $cls } else { 'not an Xbox GUID' }))
    $map = Get-XboxMap $n
    foreach ($k in $map.Keys) {
        $p = $map[$k]; $pg = Clean-Guid $p.Guid
        $state = if ($pg -eq $Roles[$k].Real) { 'Xbox GUID' } elseif ($pg -eq $Roles[$k].Dupe) { 'temporary GUID' } else { 'other GUID' }
        $letter = if ([char]::IsLetter($p.DriveLetter)) { "$($p.DriveLetter):" } else { '  ' }
        Log ("#{0}  {1}  {2,-16} {3,10}  {4}  {5}" -f $p.PartitionNumber, $letter, $Roles[$k].Label, (Format-Size $p.Size), $pg, $state)
    }
}

function Assert-NoCollision([string]$diskGuid, [int]$except, [string[]]$partGuids) {
    # Windows takes a disk offline if another connected disk has the same disk GUID, and
    # partition GUIDs must be unique too. Every Xbox drive shares the same GUIDs.
    $want = Clean-Guid $diskGuid
    foreach ($d in Get-Disk) {
        if ($d.Number -ne $except -and (Clean-Guid $d.Guid) -eq $want) {
            throw "Disk $($d.Number) ($($d.FriendlyName)) already uses the disk GUID this task would write. Disconnect that drive first. Nothing was changed."
        }
    }
    $wantParts = @($partGuids | ForEach-Object { Clean-Guid $_ })
    foreach ($p in (Get-Partition -ErrorAction SilentlyContinue | Where-Object { $_.DiskNumber -ne $except })) {
        $pg = Clean-Guid $p.Guid
        if ($pg -and $wantParts -contains $pg) {
            $dn = (Get-Disk -Number $p.DiskNumber).FriendlyName
            throw "Disk $($p.DiskNumber) ($dn) already has a partition with a GUID this task would write. Disconnect that drive first. Nothing was changed."
        }
    }
    Log 'No GUID conflicts with other connected drives' 'ok'
}

function Invoke-Robo([string]$src, [string]$dst, [double]$expectBytes) {
    $copied = [double]0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $roboArgs = "`"$src`" `"$dst`" /ZB /MIR /XJ /R:3 /W:3 /FP /NP /NDL /BYTES /XD `"System Volume Information`" `"`$RECYCLE.BIN`""
    $onLine = {
        param($line)
        if ($line -match '(New File|Newer|Older|Changed|Tweaked)\s+(\d+)\s+(.+)$') {
            $script:roboCopied += [double]$matches[2]
            $file = Split-Path $matches[3].Trim() -Leaf
            Log ("        {0,10}  {1}" -f (Format-Size ([double]$matches[2])), $matches[3].Trim())
            if ($expectBytes -gt 0) { Set-Pct ($script:roboCopied / $expectBytes) }
            $secs = [math]::Max([double]1, [double]$sw.Elapsed.TotalSeconds)
            $sync.Detail = '{0} of {1}  ({2}/s)  {3}' -f (Format-Size $script:roboCopied), (Format-Size $expectBytes), (Format-Size ($script:roboCopied / $secs)), $file
        } elseif ($line -match '^\s*(Files|Bytes|Dirs|Times|Speed)\s*:' -or $line -match 'ERROR') {
            Log ('        ' + $line.Trim())
        }
    }
    $script:roboCopied = 0
    $script:roboDiff = 0
    $r = Run-Proc "$env:SystemRoot\System32\robocopy.exe" $roboArgs -Killable -OnLine $onLine
    $sync.Detail = ''
    Check-Cancel
    if ($r.Code -ge 8) { Warn "robocopy reported errors (exit code $($r.Code)). Some files may not have copied." }
    else { Log "Copied $(Format-Size $script:roboCopied) in $([int]$sw.Elapsed.TotalMinutes) min" 'ok' }
    $script:roboDiff = 0
    Test-RoboCopy $src $dst
}

function Test-RoboCopy([string]$src, [string]$dst) {
    # List-only comparison: exit code 0 means source and destination match
    Set-Status 'Verifying the copy'
    $sync.Detail = 'Comparing files'
    $vArgs = "`"$src`" `"$dst`" /MIR /XJ /L /NJH /NJS /NDL /NP /FP /BYTES /R:0 /W:0 /XD `"System Volume Information`" `"`$RECYCLE.BIN`""
    $diff = 0
    $r = Run-Proc "$env:SystemRoot\System32\robocopy.exe" $vArgs -Killable -OnLine { param($line) if ($line.Trim()) { $script:roboDiff++; if ($script:roboDiff -le 20) { Log ('        differs: ' + $line.Trim()) } } }
    $sync.Detail = ''
    Check-Cancel
    if ($r.Code -eq 0) { Log 'Verified: source and destination match' 'ok' }
    elseif ($r.Code -lt 8) { Warn "Verification found $script:roboDiff difference(s) between $src and $dst. See the log." }
    else { Warn "Verification couldn't finish (robocopy code $($r.Code))." }
}

function Get-StreamHash($stream) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($stream)) } finally { $sha.Dispose(); $stream.Dispose() }
}

function Used-Bytes($partition) {
    try { $v = $partition | Get-Volume; return [double]($v.Size - $v.SizeRemaining) } catch { return 0 }
}

# ---------------------------------------------------------------- Modes
function Do-Build {
    $upgrade = $plan.Mode -eq 'upgrade'
    $gkey = if ($upgrade) { 'Dupe' } else { 'Real' }
    $diskGuid = if ($upgrade) { $G.DiskDupe } else { $plan.DiskGuid }
    $order = 'Temp', 'User', 'Support', 'Update', 'Update2'
    $userMB = [int64]$plan.UserMB

    $steps = @('Check the drives', 'Create the Xbox partition table', 'Verify the partition table', 'Wait for Windows', 'Format and verify partitions', 'Assign drive letters')
    $copyRoles = @()
    if ($upgrade) {
        $copyRoles = @($order | Where-Object { $_ -ne 'User' -or $plan.IncludeUser })
        $steps += $copyRoles | ForEach-Object { "Copy and verify $($Roles[$_].Label)" }
    } elseif ($plan.RestoreFolder) { $steps += 'Restore System Update' }
    $steps += 'Check the result'
    Define-Steps $steps

    # 1. Everything that can fail is checked before anything is erased
    Next-Step
    $t = Resolve-Disk $plan.TargetIdent 'new'
    $null = Prepare-Disk $t -Write
    Assert-NoCollision $diskGuid $t @($Roles.Values | ForEach-Object { $_.$gkey })
    Log ("Layout: {0}, User Content {1:N0} MB" -f $plan.LayoutName, $userMB)
    $tgtBytes = [double]((Get-Disk -Number $t).Size)
    if ((($userMB + $FixedMB) * 1MB + 4MB) -gt $tgtBytes) { throw "This layout doesn't fit on disk $t. Choose a smaller layout." }
    if ($upgrade) {
        $s = Resolve-Disk $plan.SourceIdent 'original'
        if ($s -eq $t) { throw 'The original and the new drive are the same disk.' }
        $null = Prepare-Disk $s
        $srcMap = Get-XboxMap $s
        Log "Original drive partitions found: $(($srcMap.Keys | ForEach-Object { $Roles[$_].Label }) -join ', ')"
        $missing = @($copyRoles | Where-Object { -not $srcMap.Contains($_) })
        if ($missing) {
            Log-DiskContents $s
            throw "Couldn't find $(($missing | ForEach-Object { "'$($Roles[$_].Label)'" }) -join ', ') on the original drive (disk $s). Nothing was changed."
        }
        foreach ($k in $copyRoles) {
            $used = Used-Bytes $srcMap[$k]
            $cap = if ($k -eq 'User') { $userMB * 1MB } else { $Roles[$k].MB * 1MB }
            if ($used -gt ($cap * 0.97)) {
                throw ("{0} on the original drive holds {1}, but it would only have {2} on the new drive. Choose a bigger layout{3}." -f $Roles[$k].Label, (Format-Size $used), (Format-Size $cap), $(if ($k -eq 'User') { ' or turn off copying games and apps' } else { '' }))
            }
            Log ("{0}: {1} to copy, fits in {2}" -f $Roles[$k].Label, (Format-Size $used), (Format-Size $cap)) 'ok'
        }
    }
    Stop-Autoplay

    # 2. Erase and write the whole GPT in one Windows call
    Next-Step
    Assert-Disk $plan.TargetIdent 'new'
    $d = Get-Disk -Number $t
    if ($d.PartitionStyle -ne 'RAW') {
        Clear-Disk -Number $t -RemoveData -RemoveOEM -Confirm:$false
        Log 'Removed the old partitions' 'ok'
        Update-HostStorageCache -ErrorAction SilentlyContinue
    }
    Assert-Disk $plan.TargetIdent 'new'
    $expected = Write-XboxGpt $t $diskGuid $gkey $userMB

    # 3. Read it back
    Next-Step
    Assert-Gpt $t $diskGuid $expected
    Log-GdiskListing $t

    Next-Step
    $parts = Wait-Partitions $t 5

    # 5. Format, checking each partition is the one we expect, then read back the result
    Next-Step
    Assert-Disk $plan.TargetIdent 'new'
    for ($i = 0; $i -lt 5; $i++) {
        Check-Cancel
        $p = $parts[$i]; $label = $Roles[$order[$i]].Label
        if ([int64]$p.Offset -ne $expected[$i].Start -or [int64]$p.Size -ne $expected[$i].Length) {
            throw "Windows reports partition $($p.PartitionNumber) at a different position than was written. Nothing was formatted on it."
        }
        Set-Status "Formatting $label"
        $p | Format-Volume -FileSystem NTFS -NewFileSystemLabel $label -Force -Confirm:$false | Out-Null
        $v = Get-Partition -DiskNumber $t -PartitionNumber $p.PartitionNumber | Get-Volume
        if ($v.FileSystem -ne 'NTFS' -or $v.FileSystemLabel -ne $label) {
            throw "Partition $($p.PartitionNumber) didn't format correctly (found '$($v.FileSystem)', label '$($v.FileSystemLabel)')."
        }
        Log "Formatted and verified #$($p.PartitionNumber) as NTFS '$label'" 'ok'
        Set-Pct (($i + 1) / 5)
    }

    Next-Step
    $dst = @{}
    for ($i = 0; $i -lt 5; $i++) { $dst[$order[$i]] = Get-Letter $t ($i + 1); Log "$($Roles[$order[$i]].Label) is $($dst[$order[$i]])" 'ok' }
    $src = @{}
    if ($upgrade) {
        foreach ($k in $copyRoles) { $src[$k] = Get-Letter $s $srcMap[$k].PartitionNumber; Log "Original $($Roles[$k].Label) is $($src[$k])" 'ok' }
    }

    foreach ($k in $copyRoles) {
        Next-Step
        Invoke-Robo $src[$k] $dst[$k] (Used-Bytes $srcMap[$k])
    }
    if (-not $upgrade -and $plan.RestoreFolder) {
        Next-Step
        $f = Join-Path $plan.RestoreFolder 'System_Update'
        if (-not (Test-Path -LiteralPath $f)) { $f = $plan.RestoreFolder }
        $bytes = (Get-ChildItem -LiteralPath $f -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        Invoke-Robo $f $dst['Update'] $bytes
    }

    Next-Step
    Assert-Gpt $t $diskGuid $expected
    Show-Layout $t
    if ($upgrade) {
        $sync.NextSteps = "Your data is on the new drive, which still has temporary GUIDs. Shut down, disconnect the original drive, then run Fix GUIDs on the new drive before you put it in the console."
    } elseif ($plan.RestoreFolder) {
        $sync.NextSteps = "The drive is ready. Put it in the console and turn it on. The first boot can sit on a black screen for several minutes."
    } else {
        $sync.NextSteps = "The drive is ready but has no system software yet. Next, prepare a USB stick with the Offline System Update (OSU1), put the drive in the console, and run Offline system update from the Startup Troubleshooter."
    }
}

function Do-Fix {
    Define-Steps @('Check the drive', 'Write Xbox GUIDs', 'Verify the partition table', 'Wait for Windows', 'Set volume labels', 'Assign drive letters', 'Check the result')
    Next-Step
    $t = Resolve-Disk $plan.TargetIdent 'selected'
    $null = Prepare-Disk $t -Write
    Assert-NoCollision $plan.DiskGuid $t @($Roles.Values | ForEach-Object { $_.Real })
    $lay = [XboxHdd.Gpt]::Read($t)
    if ($lay.Style -ne 1) { throw "Disk $t doesn't have a GPT partition table. Use New drive or Upgrade instead." }
    if ($lay.Partitions.Count -ne 5) { throw "Disk $t has $($lay.Partitions.Count) partitions. An Xbox drive needs exactly 5. Use New drive or Upgrade instead." }
    # User Content is partition 2 (standard) or 5 (older non-standard builds of the original script)
    $order = if ($lay.Partitions[4].Length -gt $lay.Partitions[1].Length) { @('Temp', 'Support', 'Update', 'Update2', 'User') } else { @('Temp', 'User', 'Support', 'Update', 'Update2') }
    Log "Partition order: $(($order | ForEach-Object { $Roles[$_].Label }) -join ', ')"
    for ($i = 0; $i -lt 5; $i++) {
        $k = $order[$i]
        if ($k -ne 'User' -and $lay.Partitions[$i].Length -ne ($Roles[$k].MB * 1MB)) {
            Warn "Partition $($i + 1) is $(Format-Size $lay.Partitions[$i].Length), not the standard size for $($Roles[$k].Label)."
        }
    }
    Stop-Autoplay

    Next-Step
    Assert-Disk $plan.TargetIdent 'selected'
    for ($i = 0; $i -lt 5; $i++) {
        $lay.Partitions[$i].Id = [guid]$Roles[$order[$i]].Real
        $lay.Partitions[$i].Name = $Roles[$order[$i]].Label
    }
    $lay.DiskId = [guid]$plan.DiskGuid
    [XboxHdd.Gpt]::Write($t, $lay)
    Log 'Wrote the Xbox disk GUID and partition GUIDs' 'ok'

    Next-Step
    Assert-Gpt $t $plan.DiskGuid $lay.Partitions
    Log-GdiskListing $t

    Next-Step
    $parts = Wait-Partitions $t 5

    Next-Step
    for ($i = 0; $i -lt 5; $i++) {
        try {
            $parts[$i] | Get-Volume | Set-Volume -NewFileSystemLabel $Roles[$order[$i]].Label
            Log "#$($i + 1) labelled '$($Roles[$order[$i]].Label)'" 'ok'
        } catch { Warn "Couldn't label partition $($i + 1): $($_.Exception.Message)" }
    }

    Next-Step
    for ($i = 0; $i -lt 5; $i++) { try { $l = Get-Letter $t ($i + 1); Log "$($Roles[$order[$i]].Label) is $l" 'ok' } catch { Warn $_.Exception.Message } }

    Next-Step
    Show-Layout $t
    $sync.NextSteps = "GUIDs are set and verified. Shut down, put the drive in the console and turn it on. The first boot can sit on a black screen for several minutes."
}

function Do-BackupRestore {
    $restore = $plan.Mode -eq 'restore'
    $n = if ($restore) { Resolve-Disk $plan.TargetIdent 'selected' } else { Resolve-Disk $plan.SourceIdent 'selected' }
    $sel = if ($plan.Scope -eq 'all') { @('Temp', 'User', 'Support', 'Update', 'Update2') } else { @('Update') }
    if ($restore) {
        $sel = $sel | Where-Object { Test-Path -LiteralPath (Join-Path $plan.Folder $Roles[$_].Folder) }
        if (-not $sel) { throw "No backup folders (like System_Update) were found in $($plan.Folder)." }
    }
    $verb = if ($restore) { 'Restore' } else { 'Back up' }
    Define-Steps (@('Mount Xbox partitions') + ($sel | ForEach-Object { "$verb $($Roles[$_].Label)" }))

    Next-Step
    $null = Prepare-Disk $n -Write:$restore
    $map = Get-XboxMap $n
    $letters = @{}
    foreach ($k in $sel) {
        if (-not $map.Contains($k)) { Log-DiskContents $n; throw "Couldn't find '$($Roles[$k].Label)' on disk $n. Nothing was changed." }
        $letters[$k] = Get-Letter $n $map[$k].PartitionNumber
        Log "$($Roles[$k].Label) is $($letters[$k])" 'ok'
    }
    if (-not $restore) { [void][IO.Directory]::CreateDirectory($plan.Folder) }

    foreach ($k in $sel) {
        Next-Step
        $folder = Join-Path $plan.Folder $Roles[$k].Folder
        if ($restore) {
            $bytes = (Get-ChildItem -LiteralPath $folder -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
            Invoke-Robo $folder $letters[$k] $bytes
        } else {
            [void][IO.Directory]::CreateDirectory($folder)
            Invoke-Robo $letters[$k] $folder (Used-Bytes $map[$k])
            try { (Get-Item -LiteralPath $folder -Force).Attributes = 'Directory' } catch { }   # = attrib -S -H
        }
    }
    $sync.NextSteps = if ($restore) { "Restore finished. You can now put the drive in the console." } else { "Backup saved to $($plan.Folder)." }
}

function Do-Check {
    $n = Resolve-Disk $plan.TargetIdent 'selected'
    $null = Prepare-Disk $n
    $map = Get-XboxMap $n
    if ($map.Count -eq 0) { Log-DiskContents $n; throw "No Xbox partitions were found on disk $n. Nothing was changed." }
    $keys = @($map.Keys)
    Define-Steps ($keys | ForEach-Object { "Check $($Roles[$_].Label)" })
    $script:fixed = 0
    foreach ($k in $keys) {
        Next-Step
        $vol = ($map[$k].AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1)
        if (-not $vol) { Warn "No volume found for $($Roles[$k].Label). Skipped."; continue }
        $vol = $vol.TrimEnd('\')
        $r = Run-Proc "$env:SystemRoot\System32\chkdsk.exe" "$vol /f /x" -OnLine {
            param($line)
            if ($line -match '(\d+)\s*percent') { Set-Pct ([double]$matches[1] / 100); $sync.Detail = $line.Trim() }
            elseif ($line.Trim()) { Log ('        ' + $line.Trim()) }
        }
        $sync.Detail = ''
        switch ($r.Code) {
            0 { Log "$($Roles[$k].Label): no problems found" 'ok' }
            1 { Log "$($Roles[$k].Label): errors found and fixed" 'ok'; $script:fixed++ }
            2 { Log "$($Roles[$k].Label): clean-up done" 'ok' }
            default { Warn "$($Roles[$k].Label): chkdsk couldn't finish (code $($r.Code))" }
        }
    }
    $sync.NextSteps = if ($script:fixed) { "Errors were found and fixed on $script:fixed partition(s)." } else { "All partitions checked." }
}

function Do-Wipe {
    Define-Steps @('Check the drive', 'Remove partitions and GUIDs', 'Verify')
    Next-Step
    $t = Resolve-Disk $plan.TargetIdent 'selected'
    $null = Prepare-Disk $t -Write
    Stop-Autoplay
    Next-Step
    Assert-Disk $plan.TargetIdent 'selected'
    $d = Get-Disk -Number $t
    if ($d.PartitionStyle -ne 'RAW') { Clear-Disk -Number $t -RemoveData -RemoveOEM -Confirm:$false; Log 'Removed the partitions' 'ok' }
    Assert-Disk $plan.TargetIdent 'selected'
    $newGuid = [guid]::NewGuid()
    [XboxHdd.Gpt]::CreateEmpty($t, $newGuid)
    Log "Wrote an empty GPT with a new random disk GUID ($newGuid)" 'ok'
    Next-Step
    $a = [XboxHdd.Gpt]::Read($t)
    if ($a.Style -ne 1 -or $a.Partitions.Count -ne 0 -or $a.DiskId -ne $newGuid) { throw "Disk $t wasn't wiped as expected. See the log." }
    Update-HostStorageCache -ErrorAction SilentlyContinue
    Log "Verified: disk $t is an empty GPT disk" 'ok'
    $sync.NextSteps = "The drive is empty. Use New drive or Upgrade to build it again, or create a volume in Disk Management for normal use."
}

function Do-Usb {
    Define-Steps @('Check the USB stick and the update', 'Format the stick as NTFS', 'Copy the update', 'Verify every file')

    # 1. Read the update and check the stick before erasing anything
    Next-Step
    $n = Resolve-Disk $plan.TargetIdent 'USB'
    $d = Prepare-Disk $n -Write
    if ((Get-XboxMap $n).Count -ge 4) { throw "Disk $n has Xbox partitions on it. It looks like an Xbox drive, not a USB stick. Nothing was changed." }
    $items = @(); $zip = $null
    try {
        if ($plan.OsuPath -match '\.zip$') {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [IO.Compression.ZipFile]::OpenRead($plan.OsuPath)
            foreach ($e in $zip.Entries) {
                if ($e.FullName -match '(^|[/\\])\$SystemUpdate[/\\](.+)$' -and $e.Name) {
                    $items += [pscustomobject]@{ Rel = ($matches[2] -replace '/', '\'); Length = [double]$e.Length; Entry = $e; Path = $null }
                }
            }
        } else {
            $root = if (Test-Path -LiteralPath (Join-Path $plan.OsuPath 'updater.xvd')) { $plan.OsuPath }
                    elseif (Test-Path -LiteralPath (Join-Path $plan.OsuPath '$SystemUpdate\updater.xvd')) { Join-Path $plan.OsuPath '$SystemUpdate' }
                    else { throw "Couldn't find updater.xvd in $($plan.OsuPath). Choose the OSU1 zip or the folder that contains `$SystemUpdate." }
            foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -File) {
                $items += [pscustomobject]@{ Rel = $f.FullName.Substring($root.TrimEnd('\').Length + 1); Length = [double]$f.Length; Entry = $null; Path = $f.FullName }
            }
        }
        if (-not ($items | Where-Object { $_.Rel -eq 'updater.xvd' })) { throw "The update has no updater.xvd. Download OSU1 again from the Xbox website." }
        $total = [double]0; foreach ($it in $items) { $total += $it.Length }
        Log ("Update: {0} files, {1}" -f $items.Count, (Format-Size $total)) 'ok'
        if ([double]$d.Size -lt ($total + 512MB)) { throw ("This USB stick is too small. The update needs {0}; use a stick of 8 GB or more." -f (Format-Size $total)) }
        Stop-Autoplay

        # 2. Erase and format as a single NTFS partition (MBR suits every stick and the console)
        Next-Step
        Assert-Disk $plan.TargetIdent 'USB'
        if ($d.PartitionStyle -ne 'RAW') {
            try { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }
            catch {
                Log "Clear-Disk didn't work on this stick ($($_.Exception.Message)); using diskpart instead"
                Assert-Disk $plan.TargetIdent 'USB'
                $r = Run-Proc "$env:SystemRoot\System32\diskpart.exe" '' @("select disk $n", 'clean', 'exit')
                if ($r.Code -ne 0) { throw "diskpart couldn't clean disk $n (code $($r.Code))." }
            }
            Update-HostStorageCache -ErrorAction SilentlyContinue
        }
        Assert-Disk $plan.TargetIdent 'USB'
        if ((Get-Disk -Number $n).PartitionStyle -eq 'RAW') { Initialize-Disk -Number $n -PartitionStyle MBR }
        $part = New-Partition -DiskNumber $n -UseMaximumSize -AssignDriveLetter
        Start-Sleep -Seconds 2
        $part | Format-Volume -FileSystem NTFS -NewFileSystemLabel 'XBOX UPDATE' -Force -Confirm:$false | Out-Null
        $letter = Get-Letter $n $part.PartitionNumber
        $v = Get-Volume -DriveLetter $letter[0]
        if ($v.FileSystem -ne 'NTFS') { throw "The stick didn't format as NTFS (found '$($v.FileSystem)')." }
        Log "Formatted as NTFS 'XBOX UPDATE', drive $letter, $(Format-Size $v.Size)" 'ok'

        # 3. Copy $SystemUpdate to the root of the stick
        Next-Step
        $dest = Join-Path "$letter\" '$SystemUpdate'
        [void][IO.Directory]::CreateDirectory($dest)
        $done = [double]0
        $sw = [Diagnostics.Stopwatch]::StartNew()
        foreach ($it in $items) {
            Check-Cancel
            $out = Join-Path $dest $it.Rel
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($out))
            $sync.Detail = "{0} of {1}  ({2}/s)  {3}" -f (Format-Size $done), (Format-Size $total), (Format-Size ($done / [math]::Max([double]1, [double]$sw.Elapsed.TotalSeconds))), $it.Rel
            if ($it.Entry) { [IO.Compression.ZipFileExtensions]::ExtractToFile($it.Entry, $out, $true) }
            else { Copy-Item -LiteralPath $it.Path -Destination $out -Force }
            $done += $it.Length
            Log ("        {0,10}  {1}" -f (Format-Size $it.Length), $out.Substring(2))
            Set-Pct ($done / [math]::Max([double]1, $total))
        }
        try { Write-VolumeCache -DriveLetter $letter[0] -ErrorAction Stop } catch { }
        $sync.Detail = ''
        Log ("Copied {0} in {1:N0} s" -f (Format-Size $total), $sw.Elapsed.TotalSeconds) 'ok'

        # 4. Check every file on the stick against the download
        Next-Step
        $checked = [double]0
        foreach ($it in $items) {
            Check-Cancel
            $out = Join-Path $dest $it.Rel
            $sync.Detail = "Checking $($it.Rel)"
            $a = Get-StreamHash $(if ($it.Entry) { $it.Entry.Open() } else { [IO.File]::OpenRead($it.Path) })
            $b = Get-StreamHash ([IO.File]::OpenRead($out))
            if ($a -ne $b) { throw "$($it.Rel) on the stick doesn't match the download. The stick may be faulty; try another one." }
            $checked += $it.Length
            Set-Pct ($checked / [math]::Max([double]1, $total))
        }
        $sync.Detail = ''
        Log ("Verified all {0} files on the stick (SHA-256)" -f $items.Count) 'ok'
        $sync.NextSteps = "The USB stick is ready (drive $letter). Eject it safely, plug it into the console and open the Startup Troubleshooter: hold Pair and Eject, then press Power (consoles without Eject: hold Pair only) until you hear a second tone. Choose Offline system update."
    } finally { if ($zip) { $zip.Dispose() } }
}

function Assert-NotSystemDisk([int]$n) {
    $d = Get-Disk -Number $n
    if ($d.IsBoot -or $d.IsSystem) { throw "Disk $n is a Windows boot or system disk. It can't be used." }
    if (Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -eq 'C' }) { throw "Disk $n contains drive C:. It can't be used." }
    return $d
}

function Set-DiskOfflineFor([int]$n, [string]$why) {
    $d = Get-Disk -Number $n
    if (-not $d.IsOffline) {
        Set-Disk -Number $n -IsOffline $true
        Log "Disk $n taken offline in Windows ($why)" 'ok'
        return $true
    }
    return $false
}

function Run-RawCopy($copy, [string]$what) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastBad = 0
    while (-not $copy.Done) {
        Check-Cancel
        $copy.Step(128MB)
        $secs = [math]::Max([double]1, [double]$sw.Elapsed.TotalSeconds)
        $rate = [double]$copy.Position / $secs
        $eta = if ($rate -gt 0) { [TimeSpan]::FromSeconds(([double]$copy.Length - [double]$copy.Position) / $rate) } else { [TimeSpan]::Zero }
        Set-Pct ([double]$copy.Position / [math]::Max([double]1, [double]$copy.Length))
        $sync.Detail = "{0} of {1}  ({2}/s, about {3:hh\:mm} left){4}" -f (Format-Size $copy.Position), (Format-Size $copy.Length), (Format-Size $rate), $eta,
            $(if ($copy.BadSectorCount) { "  Unreadable sectors: $($copy.BadSectorCount)" } else { '' })
        if ($copy.BadSectorCount -gt $lastBad) {
            Warn ("Unreadable area near byte {0:N0}; {1} sector(s) so far were filled with zeros" -f $copy.Position, $copy.BadSectorCount)
            $lastBad = $copy.BadSectorCount
        }
    }
    $copy.Finish()
    $sync.Detail = ''
    Log ("{0}: {1} in {2:N0} min, SHA-256 {3}" -f $what, (Format-Size $copy.Length), $sw.Elapsed.TotalMinutes, $copy.Hash) 'ok'
}

function Run-RawVerify($io, [int64]$length, [string]$expected, [string]$what) {
    $h = New-Object XboxHdd.RawHash($io, $length, 4MB)
    try {
        while (-not $h.Done) {
            Check-Cancel
            $h.Step(256MB)
            Set-Pct ([double]$h.Position / [math]::Max([double]1, [double]$length))
            $sync.Detail = "Checked {0} of {1}" -f (Format-Size $h.Position), (Format-Size $length)
        }
        $got = $h.Finish()
        $sync.Detail = ''
        if ($got -ne $expected) { throw "$what doesn't match what was read (SHA-256 $got, expected $expected). Don't rely on it; try another adapter or drive." }
        Log "Verified: $what matches byte for byte (SHA-256)" 'ok'
    } finally { $h.Dispose() }
}

function Do-Series {
    $mode = $plan.SeriesMode
    switch ($mode) {
        'backup'  { Define-Steps @('Check the drive', 'Read every sector into the image', 'Verify the image', 'Save the image details') }
        'clone'   { Define-Steps @('Check the drives', 'Copy every sector', 'Verify the new drive') }
        'restore' { Define-Steps @('Check the image and the drive', 'Write the image to the drive', 'Verify the drive') }
    }
    Next-Step
    $sectorSize = 512
    if ($mode -in 'backup', 'clone') {
        $s = Resolve-Disk $plan.SourceIdent 'source'
        $sd = Assert-NotSystemDisk $s
        $sectorSize = [int]$sd.LogicalSectorSize
        Log ("Source: disk {0}, {1}, serial {2}, {3}, {4}-byte sectors" -f $s, $sd.FriendlyName, ([string]$sd.SerialNumber).Trim(), (Format-Size $sd.Size), $sectorSize)
        # Offline means Windows can't mount or write anything on the source while it's read
        if (Set-DiskOfflineFor $s 'so nothing writes to it while it is read') { $script:reOnline += $s }
        $srcIo = New-Object XboxHdd.DeviceIO($s, $false)
        $length = [int64]$srcIo.Length
    } else {
        if (-not (Test-Path -LiteralPath $plan.ImagePath)) { throw "The image file $($plan.ImagePath) doesn't exist." }
        $meta = $null
        if (Test-Path -LiteralPath "$($plan.ImagePath).json") {
            try { $meta = Get-Content -LiteralPath "$($plan.ImagePath).json" -Raw | ConvertFrom-Json } catch { Warn "The image details file couldn't be read." }
        }
        if ($meta -and $meta.SectorSize) { $sectorSize = [int]$meta.SectorSize }
        $srcIo = New-Object XboxHdd.FileIO($plan.ImagePath, $false)
        $length = [int64]$srcIo.Length
        if ($length % $sectorSize -ne 0) { throw "The image size isn't a whole number of $sectorSize-byte sectors. It may be incomplete." }
        if ($meta) { Log ("Image of {0} (serial {1}), {2}, made {3}" -f $meta.Model, $meta.Serial, (Format-Size $length), $meta.Created) }
        else { Warn 'No image details file (.json) was found next to the image, so it can only be checked against itself.' }
    }

    $dstIo = $null
    try {
        if ($mode -in 'clone', 'restore') {
            $t = Resolve-Disk $plan.TargetIdent 'target'
            $td = Assert-NotSystemDisk $t
            if ($mode -eq 'clone' -and $t -eq $s) { throw 'The source and the target are the same disk.' }
            if ([int64]$td.Size -lt $length) { throw ("Disk {0} is {1}, smaller than the {2} to be written." -f $t, (Format-Size $td.Size), (Format-Size $length)) }
            if ([int]$td.LogicalSectorSize -ne $sectorSize) { throw "Disk $t uses $($td.LogicalSectorSize)-byte sectors but the source uses $sectorSize-byte sectors. A sector-by-sector copy between them wouldn't be valid." }
            if ([int64]$td.Size -gt $length) { Warn ("Disk {0} is larger than the source. The extra {1} stays unused; it isn't known whether the console accepts a larger drive." -f $t, (Format-Size ([double]$td.Size - $length))) }
            Stop-Autoplay
            Assert-Disk $plan.TargetIdent 'target'
            if ($td.IsReadOnly) { Set-Disk -Number $t -IsReadOnly $false }
            $null = Set-DiskOfflineFor $t 'so Windows releases it for writing'
            $dstIo = New-Object XboxHdd.DeviceIO($t, $true)
        } else {
            $dir = Split-Path $plan.ImagePath
            [void][IO.Directory]::CreateDirectory($dir)
            $drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($plan.ImagePath))
            if ($drive.DriveFormat -eq 'FAT32' -and $length -gt 4GB) { throw "The image is bigger than 4 GB, but $($drive.Name) is FAT32. Save it to an NTFS or exFAT drive." }
            if ([double]$drive.AvailableFreeSpace -lt [double]$length + 64MB) { throw ("The image needs {0}, but {1} has {2} free." -f (Format-Size $length), $drive.Name, (Format-Size $drive.AvailableFreeSpace)) }
            $dstIo = New-Object XboxHdd.FileIO($plan.ImagePath, $true)
        }

        Next-Step
        $copy = New-Object XboxHdd.RawCopy($srcIo, [XboxHdd.IBlockIO[]]@($dstIo), $length, $sectorSize, 4MB)
        try { Run-RawCopy $copy $(switch ($mode) { 'backup' { 'Image written' } 'clone' { 'Drive copied' } default { 'Image written to the drive' } }) }
        finally { $copy.Dispose() }
        if ($copy.BadSectorCount) {
            $first = @($copy.BadSectors | Select-Object -First 20) -join ', '
            Warn ("{0} sector(s) couldn't be read and were filled with zeros. First ones (sector numbers): {1}" -f $copy.BadSectorCount, $first)
        }
        if ($mode -eq 'restore' -and $meta -and $meta.SHA256) {
            if ($copy.Hash -eq $meta.SHA256) { Log 'The image matches the checksum recorded when it was made' 'ok' }
            else { throw "The image doesn't match the checksum recorded when it was made. The image file is damaged; the drive was written from it but shouldn't be trusted." }
        }
        $dstIo.Dispose(); $dstIo = $null

        Next-Step
        if ($mode -eq 'backup') { $vio = New-Object XboxHdd.FileIO($plan.ImagePath, $false) } else { $vio = New-Object XboxHdd.DeviceIO($t, $false) }
        try { Run-RawVerify $vio $length $copy.Hash $(if ($mode -eq 'backup') { 'The image file' } else { "Disk $t" }) } finally { $vio.Dispose() }

        if ($mode -eq 'backup') {
            Next-Step
            $info = [ordered]@{
                Tool = "Xbox One HDD Tool $($sync.Version)"; Created = (Get-Date).ToString('s')
                Model = $sd.FriendlyName; Serial = ([string]$sd.SerialNumber).Trim(); Bus = [string]$sd.BusType
                Size = $length; SectorSize = $sectorSize; SHA256 = $copy.Hash
                UnreadableSectors = $copy.BadSectorCount; UnreadableSectorList = @($copy.BadSectors | Select-Object -First 5000)
            }
            $info | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath "$($plan.ImagePath).json" -Encoding UTF8
            "$($copy.Hash.ToLowerInvariant()) *$(Split-Path $plan.ImagePath -Leaf)" | Set-Content -LiteralPath "$($plan.ImagePath).sha256" -Encoding ASCII
            Log "Saved $($plan.ImagePath).json and .sha256 next to the image" 'ok'
        }
    } finally {
        if ($dstIo) { $dstIo.Dispose() }
        $srcIo.Dispose()
    }

    $badNote = if ($copy.BadSectorCount) { " $($copy.BadSectorCount) unreadable sector(s) were filled with zeros; if any were in the system area, the copy may not boot." } else { '' }
    $sync.NextSteps = switch ($mode) {
        'backup'  { "The image is saved and verified. Keep it, with its .json and .sha256 files, somewhere safe: it is the only way to restore this console's drive.$badNote" }
        'clone'   { "Disk $t is an exact copy and was verified. It's left offline in Windows so Windows can't change it; you can unplug it now. It will only work in the console the original came from.$badNote" }
        'restore' { "The image was written to disk $t and verified. It's left offline in Windows so Windows can't change it; you can unplug it now. It will only work in the console the image came from." }
    }
}

# ---------------------------------------------------------------- Entry
try {
    if (-not $plan -or -not $plan.Mode) { throw 'The task started without any instructions. Nothing was changed. Please report this with the log.' }
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    Log "Xbox One HDD Tool $($sync.Version)"
    Log "Windows $($os.Version) ($($os.Caption)), PowerShell $($PSVersionTable.PSVersion)"
    Log "Task: $($plan.Mode)"
    foreach ($k in ($plan.Keys | Where-Object { $_ -notin 'Mode', 'TargetIdent', 'SourceIdent' } | Sort-Object)) { Log ("  {0,-14} {1}" -f $k, $plan[$k]) }
    foreach ($k in 'SourceIdent', 'TargetIdent') {
        if ($plan[$k]) { Log ("  {0,-14} {1}, {2}" -f $(if ($k -eq 'SourceIdent') { 'From' } else { 'Drive' }), $plan[$k].Name, (Format-Size $plan[$k].Size)) }
    }
    switch ($plan.Mode) {
        'create'  { Do-Build }
        'upgrade' { Do-Build }
        'fix'     { Do-Fix }
        'backup'  { Do-BackupRestore }
        'restore' { Do-BackupRestore }
        'check'   { Do-Check }
        'wipe'    { Do-Wipe }
        'usb'     { Do-Usb }
        'series'  { Do-Series }
        default   { throw "Unknown task '$($plan.Mode)'. Nothing was changed." }
    }
    if ($script:cur -lt 0) { throw 'The task finished without running any steps. Nothing was changed. Please report this with the log.' }
    if ($script:cur -ge 0) { $sync.StepState[$script:cur] = 'done' }
    $sync.StepsVersion++
    $sync.Percent = 100
    $sync.Result = if ($script:warnings) { 'warn' } else { 'ok' }
    Log ''
    Log 'Finished.' 'ok'
} catch [System.OperationCanceledException] {
    if ($script:cur -ge 0) { $sync.StepState[$script:cur] = 'failed' }
    $sync.StepsVersion++
    $sync.Result = 'cancel'
    Log 'Stopped by you.' 'warn'
} catch {
    if ($script:cur -ge 0) { $sync.StepState[$script:cur] = 'failed' }
    $sync.StepsVersion++
    $sync.Result = 'error'
    $sync.ResultText = $_.Exception.Message
    Log $_.Exception.Message 'error'
    Log ("        at line {0}: {1}" -f $_.InvocationInfo.ScriptLineNumber, $_.InvocationInfo.Line.Trim())
} finally {
    if ($script:restartShell) { Start-Service ShellHWDetection -ErrorAction SilentlyContinue }
    foreach ($n in $script:reOnline) { try { Set-Disk -Number $n -IsOffline $false -ErrorAction Stop; Log "Disk $n is back online" } catch { } }
    $sync.Finished = $true
}
'@
#endregion

#region --- XAML ---------------------------------------------------------------------------
$Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Xbox One HDD Tool" Width="1280" Height="820" MinWidth="1080" MinHeight="700"
        WindowStartupLocation="CenterScreen" Background="#1B1D1F" Foreground="#F2F2F2"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="14"
        TextOptions.TextFormattingMode="Ideal" UseLayoutRounding="True" SnapsToDevicePixels="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Charcoal" Color="#1B1D1F"/>
    <SolidColorBrush x:Key="Slate" Color="#2A2D31"/>
    <SolidColorBrush x:Key="Raised" Color="#34383D"/>
    <SolidColorBrush x:Key="Line" Color="#3D4248"/>
    <SolidColorBrush x:Key="Green" Color="#107C10"/>
    <SolidColorBrush x:Key="GreenHi" Color="#3FB337"/>
    <SolidColorBrush x:Key="Muted" Color="#9AA0A6"/>
    <SolidColorBrush x:Key="Danger" Color="#8E2A2E"/>
    <FontFamily x:Key="Icons">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>
    <FontFamily x:Key="Display">Segoe UI Variable Display Light, Segoe UI Light</FontFamily>
    <FontFamily x:Key="DisplaySemi">Segoe UI Variable Display Semibold, Segoe UI Semibold</FontFamily>

    <!-- Thin console-style scrollbars -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="6"/>
      <Setter Property="MinWidth" Value="6"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb"><Border Background="#55FFFFFF" Margin="1,0"/></ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="6"/>
          <Setter Property="MinHeight" Value="6"/>
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Track x:Name="PART_Track" IsDirectionReversed="False">
                  <Track.Thumb>
                    <Thumb>
                      <Thumb.Template>
                        <ControlTemplate TargetType="Thumb"><Border Background="#55FFFFFF" Margin="0,1"/></ControlTemplate>
                      </Thumb.Template>
                    </Thumb>
                  </Track.Thumb>
                </Track>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- Pivot (Xbox One dashboard style top navigation) -->
    <Style x:Key="Pivot" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#6F757B"/>
      <Setter Property="FontFamily" Value="{StaticResource Display}"/>
      <Setter Property="FontSize" Value="24"/>
      <Setter Property="Margin" Value="0,0,30,0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <StackPanel Background="Transparent">
              <ContentPresenter Margin="0,0,0,6"/>
              <Border x:Name="Bar" Height="3" Background="{StaticResource GreenHi}" Opacity="0"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#C9CDD1"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter Property="Foreground" Value="#C9CDD1"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter Property="Foreground" Value="#FFFFFF"/>
                <Setter TargetName="Bar" Property="Opacity" Value="1"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Metro tile with the console's focus "pop" -->
    <Style x:Key="Tile" TargetType="Button">
      <Setter Property="Background" Value="{StaticResource Slate}"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid x:Name="Root" RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="Scale"/></Grid.RenderTransform>
              <Border Background="{TemplateBinding Background}"/>
              <Border Background="#FFFFFF" x:Name="Sheen" Opacity="0"/>
              <ContentPresenter Margin="16,14"/>
              <Border x:Name="Focus" BorderBrush="{StaticResource GreenHi}" BorderThickness="3" Opacity="0" Margin="-3"/>
            </Grid>
            <ControlTemplate.Triggers>
              <MultiTrigger>
                <MultiTrigger.Conditions><Condition Property="IsMouseOver" Value="True"/></MultiTrigger.Conditions>
                <MultiTrigger.EnterActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="Focus" Storyboard.TargetProperty="Opacity" To="1" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="Scale" Storyboard.TargetProperty="ScaleX" To="1.035" Duration="0:0:0.16"/>
                      <DoubleAnimation Storyboard.TargetName="Scale" Storyboard.TargetProperty="ScaleY" To="1.035" Duration="0:0:0.16"/>
                    </Storyboard>
                  </BeginStoryboard>
                </MultiTrigger.EnterActions>
                <MultiTrigger.ExitActions>
                  <BeginStoryboard>
                    <Storyboard>
                      <DoubleAnimation Storyboard.TargetName="Focus" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.12"/>
                      <DoubleAnimation Storyboard.TargetName="Scale" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.16"/>
                      <DoubleAnimation Storyboard.TargetName="Scale" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.16"/>
                    </Storyboard>
                  </BeginStoryboard>
                </MultiTrigger.ExitActions>
              </MultiTrigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Focus" Property="Opacity" Value="1"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Sheen" Property="Opacity" Value="0.08"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsMouseOver" Value="True"><Setter Property="Panel.ZIndex" Value="1"/></Trigger>
      </Style.Triggers>
    </Style>

    <!-- Primary action: big green rectangle like the console's A-button actions -->
    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Background" Value="{StaticResource Green}"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="FontFamily" Value="{StaticResource DisplaySemi}"/>
      <Setter Property="FontSize" Value="16"/>
      <Setter Property="Padding" Value="28,14"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid>
              <Border x:Name="Bg" Background="{TemplateBinding Background}"/>
              <Border x:Name="Focus" BorderBrush="#FFFFFF" BorderThickness="2" Opacity="0"/>
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Background" Value="#1A8F1A"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Focus" Property="Opacity" Value="1"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="Bg" Property="Background" Value="#0C640C"/></Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="Bg" Property="Background" Value="#34383D"/>
                <Setter Property="Foreground" Value="#7A8086"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="DangerButton" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#A4262C"/>
    </Style>

    <Style x:Key="Ghost" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#D6D9DC"/>
      <Setter Property="Padding" Value="14,9"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bg" Background="{TemplateBinding Background}" BorderBrush="{StaticResource Line}" BorderThickness="1" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Background" Value="#34383D"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bg" Property="BorderBrush" Value="{StaticResource GreenHi}"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Selectable tile for drives -->
    <Style x:Key="DriveItem" TargetType="ListBoxItem">
      <Setter Property="IsEnabled" Value="{Binding Selectable}"/>
      <Setter Property="Margin" Value="0,0,10,10"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Grid Width="300" Height="168">
              <Border x:Name="Bg" Background="{StaticResource Slate}"/>
              <ContentPresenter Margin="16,14"/>
              <Border x:Name="Ring" BorderBrush="{StaticResource GreenHi}" BorderThickness="3" Opacity="0"/>
              <Border x:Name="Check" Width="28" Height="28" Background="{StaticResource GreenHi}" HorizontalAlignment="Right" VerticalAlignment="Top" Opacity="0">
                <TextBlock Text="&#xE73E;" FontFamily="{StaticResource Icons}" FontSize="14" Foreground="#0B2A0B" HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Background" Value="#33373C"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Ring" Property="Opacity" Value="0.6"/></Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="Ring" Property="Opacity" Value="1"/>
                <Setter TargetName="Check" Property="Opacity" Value="1"/>
                <Setter TargetName="Bg" Property="Background" Value="#24331F"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.42"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Help topic list -->
    <Style x:Key="HelpTopicItem" TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="#9AA0A6"/>
      <Setter Property="FontSize" Value="15.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Grid Background="Transparent" Margin="0,0,0,2">
              <Border x:Name="Bg" Background="Transparent"/>
              <Border x:Name="Bar" Width="3" HorizontalAlignment="Left" Background="{StaticResource GreenHi}" Opacity="0"/>
              <ContentPresenter Margin="16,10,12,10"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#E6E8EA"/><Setter TargetName="Bg" Property="Background" Value="#25282B"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bg" Property="Background" Value="#25282B"/></Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter Property="Foreground" Value="#FFFFFF"/>
                <Setter TargetName="Bg" Property="Background" Value="#2A2D31"/>
                <Setter TargetName="Bar" Property="Opacity" Value="1"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- Option tile (radio) -->
    <Style x:Key="OptionTile" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#F2F2F2"/>
      <Setter Property="Margin" Value="0,0,10,10"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Grid Width="226" MinHeight="92">
              <Border x:Name="Bg" Background="{StaticResource Slate}"/>
              <ContentPresenter Margin="16,13"/>
              <Border x:Name="Ring" BorderBrush="{StaticResource GreenHi}" BorderThickness="3" Opacity="0"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Background" Value="#33373C"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Ring" Property="Opacity" Value="0.6"/></Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Ring" Property="Opacity" Value="1"/>
                <Setter TargetName="Bg" Property="Background" Value="#24331F"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Check" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#E6E8EA"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Grid Width="22" Height="22" VerticalAlignment="Top" Margin="0,1,12,0">
                <Border x:Name="Box" BorderBrush="#8A9096" BorderThickness="2"/>
                <Border x:Name="Fill" Background="{StaticResource GreenHi}" Opacity="0"/>
                <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="{StaticResource Icons}" FontSize="13" Foreground="#0B2A0B" HorizontalAlignment="Center" VerticalAlignment="Center" Opacity="0"/>
              </Grid>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="Fill" Property="Opacity" Value="1"/>
                <Setter TargetName="Tick" Property="Opacity" Value="1"/>
                <Setter TargetName="Box" Property="BorderBrush" Value="{StaticResource GreenHi}"/>
              </Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="#FFFFFF"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#141618"/>
      <Setter Property="Foreground" Value="#F2F2F2"/>
      <Setter Property="BorderBrush" Value="{StaticResource Line}"/>
      <Setter Property="CaretBrush" Value="#FFFFFF"/>
      <Setter Property="SelectionBrush" Value="#3FB337"/>
      <Setter Property="Padding" Value="10,8"/>
      <Setter Property="BorderThickness" Value="1"/>
    </Style>

    <Style x:Key="SectionTitle" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="{StaticResource Display}"/>
      <Setter Property="FontSize" Value="22"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Margin" Value="0,0,0,12"/>
    </Style>

    <!-- Drive tile content -->
    <DataTemplate x:Key="DriveTemplate">
      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <DockPanel>
          <TextBlock Text="{Binding Icon}" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="18" Foreground="#C9CDD1" VerticalAlignment="Center" Margin="0,0,10,0"/>
          <TextBlock Text="{Binding DiskLabel}" FontFamily="Segoe UI Variable Display Semibold, Segoe UI Semibold" FontSize="14" VerticalAlignment="Center"/>
          <Border Background="{Binding BusBg}" Padding="7,1,7,2" Margin="10,0,30,0" VerticalAlignment="Center">
            <TextBlock Text="{Binding Bus}" Foreground="{Binding BusFg}" FontSize="12"/>
          </Border>
        </DockPanel>
        <StackPanel Grid.Row="1" VerticalAlignment="Center">
          <TextBlock Margin="0,-2,0,0"><Run Text="{Binding SizeText, Mode=OneWay}" FontFamily="Segoe UI Variable Display Light, Segoe UI Light" FontSize="30"/><Run Text="  "/><Run Text="{Binding WinSize, Mode=OneWay}" FontSize="12" Foreground="#9AA0A6"/></TextBlock>
          <TextBlock Text="{Binding Model}" Foreground="#B7BCC1" FontSize="12.5" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
        <ItemsControl Grid.Row="2" ItemsSource="{Binding Segments}" Height="6" Margin="0,8,0,6" Background="#1F2124">
          <ItemsControl.ItemsPanel><ItemsPanelTemplate><StackPanel Orientation="Horizontal"/></ItemsPanelTemplate></ItemsControl.ItemsPanel>
          <ItemsControl.ItemTemplate>
            <DataTemplate><Border Width="{Binding W}" Background="{Binding C}" Margin="0,0,2,0" ToolTip="{Binding Tip}"/></DataTemplate>
          </ItemsControl.ItemTemplate>
        </ItemsControl>
        <TextBlock Grid.Row="3" Text="{Binding Status}" Foreground="{Binding StatusColor}" FontSize="12" TextTrimming="CharacterEllipsis"/>
      </Grid>
    </DataTemplate>
  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
    </Grid.RowDefinitions>

    <!-- Header + pivots -->
    <Grid Margin="56,26,56,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <StackPanel>
        <StackPanel Orientation="Horizontal" Margin="0,0,0,18">
          <Grid Width="22" Height="22" Margin="0,0,12,0" VerticalAlignment="Center">
            <Ellipse Stroke="#3FB337" StrokeThickness="2.5"/>
            <Ellipse Width="8" Height="8" Fill="#3FB337"/>
          </Grid>
          <TextBlock Text="Xbox One HDD Tool" FontFamily="{StaticResource DisplaySemi}" FontSize="15" Foreground="#C9CDD1" VerticalAlignment="Center"/>
        </StackPanel>
        <ScrollViewer HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Disabled">
          <StackPanel x:Name="PivotBar" Orientation="Horizontal">
            <RadioButton x:Name="NavHome"    Style="{StaticResource Pivot}" GroupName="nav" Content="home" IsChecked="True"/>
            <RadioButton x:Name="NavUpgrade" Style="{StaticResource Pivot}" GroupName="nav" Content="upgrade"/>
            <RadioButton x:Name="NavCreate"  Style="{StaticResource Pivot}" GroupName="nav" Content="new drive"/>
            <RadioButton x:Name="NavFix"     Style="{StaticResource Pivot}" GroupName="nav" Content="fix GUIDs"/>
            <RadioButton x:Name="NavBackup"  Style="{StaticResource Pivot}" GroupName="nav" Content="back up"/>
            <RadioButton x:Name="NavRestore" Style="{StaticResource Pivot}" GroupName="nav" Content="restore"/>
            <RadioButton x:Name="NavCheck"   Style="{StaticResource Pivot}" GroupName="nav" Content="check"/>
            <RadioButton x:Name="NavWipe"    Style="{StaticResource Pivot}" GroupName="nav" Content="wipe"/>
            <RadioButton x:Name="NavUsb"     Style="{StaticResource Pivot}" GroupName="nav" Content="usb update"/>
            <RadioButton x:Name="NavSeries"  Style="{StaticResource Pivot}" GroupName="nav" Content="series x|s"/>
            <RadioButton x:Name="NavHelp"    Style="{StaticResource Pivot}" GroupName="nav" Content="help"/>
          </StackPanel>
        </ScrollViewer>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Top">
        <TextBlock x:Name="Clock" FontFamily="{StaticResource Display}" FontSize="18" Foreground="#C9CDD1" VerticalAlignment="Center"/>
      </StackPanel>
    </Grid>

    <!-- HOME -->
    <ScrollViewer x:Name="HomeView" Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="44,14,56,40">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <!-- 12 px of room so the hover zoom and focus ring are not clipped by the scroll area -->
        <Grid x:Name="TileGrid" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="12">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="178"/><ColumnDefinition Width="178"/><ColumnDefinition Width="178"/><ColumnDefinition Width="178"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="178"/><RowDefinition Height="178"/><RowDefinition Height="178"/><RowDefinition Height="120"/>
          </Grid.RowDefinitions>

          <Button x:Name="TileUpgrade" Grid.Row="0" Grid.Column="0" Grid.RowSpan="2" Grid.ColumnSpan="2" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Button.Background>
              <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#1E9A1E" Offset="0"/>
                <GradientStop Color="#0E6B0E" Offset="1"/>
              </LinearGradientBrush>
            </Button.Background>
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE8C8;" FontFamily="{StaticResource Icons}" FontSize="64" Opacity="0.9" HorizontalAlignment="Left" VerticalAlignment="Top" Margin="2,4,0,0"/>
              <StackPanel Grid.Row="1">
                <TextBlock Text="Upgrade to a bigger drive" FontFamily="{StaticResource Display}" FontSize="30" TextWrapping="Wrap"/>
                <TextBlock Text="Build a new drive and copy your games, apps and system files from the original one." Opacity="0.85" TextWrapping="Wrap" Margin="0,6,0,4" MaxWidth="300" HorizontalAlignment="Left"/>
              </StackPanel>
            </Grid>
          </Button>

          <Button x:Name="TileCreate" Grid.Row="0" Grid.Column="2" Grid.ColumnSpan="2" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE710;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <StackPanel Grid.Row="1">
                <TextBlock Text="Build a new drive" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
                <TextBlock Text="No original drive needed" Foreground="#9AA0A6" FontSize="12.5"/>
              </StackPanel>
            </Grid>
          </Button>

          <Button x:Name="TileFix" Grid.Row="1" Grid.Column="2" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE90F;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <TextBlock Grid.Row="1" Text="Fix GUIDs" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
            </Grid>
          </Button>

          <Button x:Name="TileBackup" Grid.Row="1" Grid.Column="3" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE74E;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <TextBlock Grid.Row="1" Text="Back up" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
            </Grid>
          </Button>

          <Button x:Name="TileRestore" Grid.Row="2" Grid.Column="0" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE777;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <TextBlock Grid.Row="1" Text="Restore" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
            </Grid>
          </Button>

          <Button x:Name="TileCheck" Grid.Row="2" Grid.Column="1" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE9D9;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <TextBlock Grid.Row="1" Text="Check for errors" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
            </Grid>
          </Button>

          <Button x:Name="TileWipe" Grid.Row="2" Grid.Column="2" Margin="0,0,10,10" Style="{StaticResource Tile}" Background="{StaticResource Danger}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE74D;" FontFamily="{StaticResource Icons}" FontSize="34"/>
              <TextBlock Grid.Row="1" Text="Wipe a drive" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
            </Grid>
          </Button>

          <Button x:Name="TileUsb" Grid.Row="2" Grid.Column="3" Margin="0,0,10,10" Style="{StaticResource Tile}">
            <Grid>
              <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
              <TextBlock Text="&#xE88E;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337"/>
              <StackPanel Grid.Row="1">
                <TextBlock Text="USB update" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
                <TextBlock Text="Prepare OSU1 on a stick" Foreground="#9AA0A6" FontSize="12.5"/>
              </StackPanel>
            </Grid>
          </Button>

          <Button x:Name="TileSeries" Grid.Row="3" Grid.Column="0" Grid.ColumnSpan="4" Margin="0,0,10,10" Style="{StaticResource Tile}" Background="#1F2A1F">
            <DockPanel>
              <TextBlock DockPanel.Dock="Left" Text="&#xEDA2;" FontFamily="{StaticResource Icons}" FontSize="34" Foreground="#3FB337" Margin="0,0,18,0" VerticalAlignment="Center"/>
              <StackPanel VerticalAlignment="Center">
                <TextBlock Text="Xbox Series X|S drive" FontFamily="{StaticResource DisplaySemi}" FontSize="16"/>
                <TextBlock Text="Back up, clone or restore the internal SSD sector by sector, including a failing one. Experimental." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap"/>
              </StackPanel>
            </DockPanel>
          </Button>
        </Grid>

        <!-- Right column: what you need -->
        <StackPanel Grid.Column="1" Margin="28,12,0,0" MaxWidth="380" HorizontalAlignment="Left">
          <TextBlock Text="Before you start" Style="{StaticResource SectionTitle}"/>
          <Button x:Name="BtnHomeHelp" Style="{StaticResource Ghost}" HorizontalAlignment="Left" Margin="0,0,0,16">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE897;" FontFamily="{StaticResource Icons}" Margin="0,2,8,0"/><TextBlock Text="Read the step-by-step guide"/></StackPanel>
          </Button>
          <TextBlock TextWrapping="Wrap" Foreground="#C9CDD1" LineHeight="22" Text="Connect the drives with a SATA-to-USB adapter or an internal SATA port. To upgrade, you need both the original and the new drive connected at the same time."/>
          <TextBlock TextWrapping="Wrap" Foreground="#C9CDD1" LineHeight="22" Margin="0,14,0,0" Text="If your original drive is dead, use Build a new drive, then run an Offline System Update (OSU1) on the console from a USB stick."/>
          <TextBlock TextWrapping="Wrap" Foreground="#C9CDD1" LineHeight="22" Margin="0,14,0,0" Text="Drives up to 2 TB work as standard. Bigger drives work too, but the console only uses about 1.9 TB for games and apps."/>
          <Border Height="1" Background="{StaticResource Line}" Margin="0,24,0,18"/>
          <DockPanel Margin="0,0,0,10">
            <Button x:Name="BtnOpenLogs" DockPanel.Dock="Right" Style="{StaticResource Ghost}" Padding="12,5" Content="Open logs"/>
            <TextBlock Text="Connected drives" FontFamily="{StaticResource DisplaySemi}" FontSize="15" VerticalAlignment="Center"/>
          </DockPanel>
          <ItemsControl x:Name="HomeDrives">
            <ItemsControl.ItemTemplate>
              <DataTemplate>
                <Grid Margin="0,0,0,10">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                  <TextBlock Text="{Binding Icon}" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="16" Foreground="#9AA0A6" Margin="0,2,12,0"/>
                  <StackPanel Grid.Column="1">
                    <TextBlock><Run Text="{Binding DiskLabel, Mode=OneWay}" FontWeight="SemiBold"/><Run Text="   "/><Run Text="{Binding SizeText, Mode=OneWay}" Foreground="#C9CDD1"/></TextBlock>
                    <TextBlock Text="{Binding Status}" Foreground="{Binding StatusColor}" FontSize="12.5" TextTrimming="CharacterEllipsis"/>
                  </StackPanel>
                </Grid>
              </DataTemplate>
            </ItemsControl.ItemTemplate>
          </ItemsControl>
          <Border Height="1" Background="{StaticResource Line}" Margin="0,14,0,18"/>
          <TextBlock Text="Test drives" FontFamily="{StaticResource DisplaySemi}" FontSize="15" Margin="0,0,0,4"/>
          <TextBlock Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,0,0,12"
                     Text="Practise every task on virtual drives stored as files on this PC. They behave like real drives, and they only take up space for the data you put on them."/>
          <ItemsControl x:Name="TestList">
            <ItemsControl.ItemTemplate>
              <DataTemplate>
                <Grid Margin="0,0,0,8">
                  <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                  <StackPanel VerticalAlignment="Center">
                    <TextBlock Text="{Binding Label}"/>
                    <TextBlock Text="{Binding State}" Foreground="#9AA0A6" FontSize="12"/>
                  </StackPanel>
                  <Button Grid.Column="1" Style="{StaticResource Ghost}" Padding="14,6" MinWidth="104" Content="{Binding Action}" Tag="{Binding Key}"/>
                </Grid>
              </DataTemplate>
            </ItemsControl.ItemTemplate>
          </ItemsControl>
          <CheckBox x:Name="ChkTestLock" Style="{StaticResource Check}" IsChecked="True" Margin="0,6,0,10">
            <StackPanel>
              <TextBlock Text="Only change test drives while any are connected"/>
              <TextBlock Text="Stops a rehearsal from erasing a real drive by mistake." Foreground="#9AA0A6" FontSize="12"/>
            </StackPanel>
          </CheckBox>
          <Button x:Name="BtnDeleteTests" Style="{StaticResource Ghost}" HorizontalAlignment="Left" Margin="0,4,0,0" Padding="14,6" Content="Delete test drive files"/>
          <TextBlock Foreground="#6F757B" FontSize="12" TextWrapping="Wrap" Margin="0,22,0,0"
                     Text="Built on the community scripts by Juvenal, Ludvik Jerabek, XFiX and A1DR1K. Uses GPT fdisk (gdisk). Not affiliated with Microsoft. Use at your own risk."/>
        </StackPanel>
      </Grid>
    </ScrollViewer>

    <!-- TASK -->
    <Grid x:Name="TaskView" Grid.Row="1" Visibility="Collapsed">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="400"/>
      </Grid.ColumnDefinitions>
      <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="56,22,36,40">
        <StackPanel>
          <TextBlock x:Name="TaskTitle" FontFamily="{StaticResource Display}" FontSize="44" Margin="0,0,0,4"/>
          <TextBlock x:Name="TaskDesc" Foreground="#B7BCC1" FontSize="15" TextWrapping="Wrap" MaxWidth="720" HorizontalAlignment="Left" Margin="0,0,0,10"/>
          <Button x:Name="BtnTaskHelp" Style="{StaticResource Ghost}" HorizontalAlignment="Left" Margin="0,0,0,28" ToolTip="F1">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE897;" FontFamily="{StaticResource Icons}" Margin="0,2,8,0"/><TextBlock Text="How this works"/></StackPanel>
          </Button>

          <StackPanel x:Name="SecSeries">
            <TextBlock Text="What do you want to do?" Style="{StaticResource SectionTitle}"/>
            <WrapPanel Margin="0,0,0,24">
              <RadioButton x:Name="SerBackup" Style="{StaticResource OptionTile}" GroupName="series" IsChecked="True">
                <StackPanel>
                  <TextBlock Text="Back up to an image" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="Copy every sector of the console's drive to a file on this PC. Do this first." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
              <RadioButton x:Name="SerClone" Style="{StaticResource OptionTile}" GroupName="series">
                <StackPanel>
                  <TextBlock Text="Clone to another drive" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="Copy every sector straight onto a replacement SSD." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
              <RadioButton x:Name="SerRestore" Style="{StaticResource OptionTile}" GroupName="series">
                <StackPanel>
                  <TextBlock Text="Restore an image" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="Write a saved image onto a replacement SSD." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
            </WrapPanel>
          </StackPanel>

          <StackPanel x:Name="SecSource">
            <DockPanel Margin="0,0,0,0">
              <Button x:Name="BtnRefresh1" DockPanel.Dock="Right" Style="{StaticResource Ghost}" VerticalAlignment="Top">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" FontFamily="{StaticResource Icons}" Margin="0,2,8,0"/><TextBlock Text="Refresh drives"/></StackPanel>
              </Button>
              <TextBlock x:Name="SourceTitle" Style="{StaticResource SectionTitle}"/>
            </DockPanel>
            <ListBox x:Name="ListSource" Background="Transparent" BorderThickness="0" ItemContainerStyle="{StaticResource DriveItem}" ItemTemplate="{StaticResource DriveTemplate}"
                     ScrollViewer.HorizontalScrollBarVisibility="Disabled" Margin="0,0,0,24">
              <ListBox.ItemsPanel><ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate></ListBox.ItemsPanel>
            </ListBox>
          </StackPanel>

          <StackPanel x:Name="SecTarget">
            <DockPanel>
              <Button x:Name="BtnRefresh2" DockPanel.Dock="Right" Style="{StaticResource Ghost}" VerticalAlignment="Top">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" FontFamily="{StaticResource Icons}" Margin="0,2,8,0"/><TextBlock Text="Refresh drives"/></StackPanel>
              </Button>
              <TextBlock x:Name="TargetTitle" Style="{StaticResource SectionTitle}"/>
            </DockPanel>
            <ListBox x:Name="ListTarget" Background="Transparent" BorderThickness="0" ItemContainerStyle="{StaticResource DriveItem}" ItemTemplate="{StaticResource DriveTemplate}"
                     ScrollViewer.HorizontalScrollBarVisibility="Disabled" Margin="0,0,0,24">
              <ListBox.ItemsPanel><ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate></ListBox.ItemsPanel>
            </ListBox>
          </StackPanel>

          <StackPanel x:Name="SecLayout">
            <TextBlock x:Name="LayoutTitle" Text="Choose a layout" Style="{StaticResource SectionTitle}"/>
            <TextBlock x:Name="LayoutHint" Foreground="#9AA0A6" TextWrapping="Wrap" MaxWidth="720" HorizontalAlignment="Left" Margin="0,-6,0,12"/>
            <WrapPanel x:Name="LayoutPanel" Margin="0,0,0,24"/>
          </StackPanel>

          <StackPanel x:Name="SecScope">
            <TextBlock Text="What to copy" Style="{StaticResource SectionTitle}"/>
            <WrapPanel Margin="0,0,0,24">
              <RadioButton x:Name="ScopeUpdate" Style="{StaticResource OptionTile}" GroupName="scope" IsChecked="True">
                <StackPanel>
                  <TextBlock Text="System Update only" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="The files the console needs to boot. About 2 to 5 GB." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
              <RadioButton x:Name="ScopeAll" Style="{StaticResource OptionTile}" GroupName="scope">
                <StackPanel>
                  <TextBlock Text="All partitions" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="Includes games and apps. Can be hundreds of GB." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
            </WrapPanel>
          </StackPanel>

          <StackPanel x:Name="SecFolder">
            <TextBlock x:Name="FolderTitle" Text="Backup folder" Style="{StaticResource SectionTitle}"/>
            <WrapPanel x:Name="SysPanel" Margin="0,0,0,8">
              <RadioButton x:Name="SysNone" Style="{StaticResource OptionTile}" GroupName="sys" IsChecked="True">
                <StackPanel>
                  <TextBlock Text="None" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="Run the Offline System Update on the console afterwards." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
              <RadioButton x:Name="SysBackup" Style="{StaticResource OptionTile}" GroupName="sys">
                <StackPanel>
                  <TextBlock Text="From a backup" FontFamily="{StaticResource DisplaySemi}" FontSize="15"/>
                  <TextBlock Text="A System Update backup made with Back up." Foreground="#9AA0A6" FontSize="12.5" TextWrapping="Wrap" Margin="0,4,0,0"/>
                </StackPanel>
              </RadioButton>
            </WrapPanel>
            <TextBlock x:Name="SysHint" Foreground="#9AA0A6" TextWrapping="Wrap" MaxWidth="720" HorizontalAlignment="Left" Margin="0,0,0,10"/>
            <Button x:Name="BtnGetOsu" Style="{StaticResource Ghost}" HorizontalAlignment="Left" Margin="0,0,0,12" Visibility="Collapsed">
              <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE896;" FontFamily="{StaticResource Icons}" Margin="0,2,8,0"/><TextBlock Text="Download OSU1 from Xbox"/></StackPanel>
            </Button>
            <DockPanel x:Name="FolderRow" Margin="0,0,0,24" MaxWidth="720" HorizontalAlignment="Left">
              <Button x:Name="BtnBrowse" DockPanel.Dock="Right" Style="{StaticResource Ghost}" Margin="8,0,0,0" Content="Browse"/>
              <TextBox x:Name="TxtFolder" MinWidth="460"/>
            </DockPanel>
          </StackPanel>

          <StackPanel x:Name="SecCopy">
            <TextBlock Text="Copy options" Style="{StaticResource SectionTitle}"/>
            <CheckBox x:Name="ChkUser" Style="{StaticResource Check}" IsChecked="True" Margin="0,0,0,24">
              <StackPanel>
                <TextBlock Text="Copy games and apps (User Content)"/>
                <TextBlock Text="Turn off to copy only system files. You can redownload games later." Foreground="#9AA0A6" FontSize="12.5"/>
              </StackPanel>
            </CheckBox>
          </StackPanel>
        </StackPanel>
      </ScrollViewer>

      <!-- Review panel -->
      <Grid Grid.Column="1" Background="#222427">
        <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
        <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="30,26,30,10">
          <StackPanel>
            <TextBlock Text="Review" Style="{StaticResource SectionTitle}"/>
            <StackPanel x:Name="ReviewPanel"/>
            <Border x:Name="PreviewBox" Margin="0,18,0,0" Visibility="Collapsed">
              <StackPanel>
                <TextBlock Text="New partition layout" FontFamily="{StaticResource DisplaySemi}" FontSize="14" Margin="0,0,0,10"/>
                <Grid x:Name="PreviewBar" Height="26"/>
                <StackPanel x:Name="PreviewLegend" Margin="0,12,0,0"/>
              </StackPanel>
            </Border>
            <Border x:Name="WarnBox" Background="#3A2A12" Padding="14,12" Margin="0,18,0,0" Visibility="Collapsed">
              <DockPanel>
                <TextBlock Text="&#xE7BA;" FontFamily="{StaticResource Icons}" Foreground="#E8B339" FontSize="16" Margin="0,1,10,0" DockPanel.Dock="Left"/>
                <TextBlock x:Name="WarnText" TextWrapping="Wrap" Foreground="#F1D9A8"/>
              </DockPanel>
            </Border>
          </StackPanel>
        </ScrollViewer>
        <StackPanel Grid.Row="1" Margin="30,10,30,28">
          <TextBlock x:Name="ValidationText" Foreground="#9AA0A6" TextWrapping="Wrap" Margin="0,0,0,12" FontSize="13"/>
          <Button x:Name="BtnRun" Style="{StaticResource Primary}" HorizontalAlignment="Stretch">
            <StackPanel Orientation="Horizontal">
              <TextBlock x:Name="BtnRunIcon" Text="&#xE768;" FontFamily="{StaticResource Icons}" FontSize="15" Margin="0,2,10,0"/>
              <TextBlock x:Name="BtnRunText" Text="Start"/>
            </StackPanel>
          </Button>
        </StackPanel>
      </Grid>
    </Grid>

    <!-- HELP -->
    <Grid x:Name="HelpView" Grid.Row="1" Visibility="Collapsed">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="300"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <ListBox x:Name="HelpTopics" Background="Transparent" BorderThickness="0" Margin="56,26,0,30"
               ItemContainerStyle="{StaticResource HelpTopicItem}" ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
      <ScrollViewer x:Name="HelpScroll" Grid.Column="1" VerticalScrollBarVisibility="Auto" Padding="40,18,56,48">
        <StackPanel x:Name="HelpContent" MaxWidth="760" HorizontalAlignment="Left"/>
      </ScrollViewer>
    </Grid>

    <!-- RUN: modelled on the console's own "updating" screen -->
    <Grid x:Name="RunView" Grid.RowSpan="2" Background="#1B1D1F" Visibility="Collapsed">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="460"/>
      </Grid.ColumnDefinitions>
      <Grid Margin="80,60,40,50">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel>
          <TextBlock x:Name="RunTitle" FontFamily="{StaticResource Display}" FontSize="36"/>
          <TextBlock x:Name="RunSubtitle" Foreground="#9AA0A6" FontSize="15" Margin="0,6,0,0" TextWrapping="Wrap"/>
        </StackPanel>
        <StackPanel Grid.Row="1" VerticalAlignment="Center" Margin="0,0,0,40">
          <TextBlock x:Name="RunPercent" Text="0%" FontFamily="{StaticResource Display}" FontSize="128" Margin="-6,0,0,0"/>
          <Grid Height="4" Margin="0,4,0,18" MaxWidth="760" HorizontalAlignment="Stretch">
            <Border Background="#34383D"/>
            <Border x:Name="RunBar" Background="#3FB337" HorizontalAlignment="Left" Width="0"/>
          </Grid>
          <TextBlock x:Name="RunStatus" FontSize="20" FontFamily="{StaticResource Display}" TextWrapping="Wrap"/>
          <TextBlock x:Name="RunDetail" Foreground="#9AA0A6" FontSize="13" Margin="0,6,0,0" TextTrimming="CharacterEllipsis"/>
          <Border x:Name="ResultBox" Margin="0,26,0,0" Padding="18,16" Visibility="Collapsed" MaxWidth="760" HorizontalAlignment="Left">
            <DockPanel>
              <TextBlock x:Name="ResultIcon" FontFamily="{StaticResource Icons}" FontSize="22" Margin="0,0,14,0" DockPanel.Dock="Left"/>
              <StackPanel>
                <TextBlock x:Name="ResultTitle" FontFamily="{StaticResource DisplaySemi}" FontSize="17"/>
                <TextBlock x:Name="ResultText" TextWrapping="Wrap" Margin="0,4,0,0" Foreground="#DADDE0" LineHeight="21"/>
              </StackPanel>
            </DockPanel>
          </Border>
        </StackPanel>
        <StackPanel Grid.Row="2" Orientation="Horizontal">
          <Button x:Name="BtnDone" Style="{StaticResource Primary}" Content="Done" Visibility="Collapsed" Margin="0,0,10,0"/>
          <Button x:Name="BtnNextUsb" Style="{StaticResource Primary}" Visibility="Collapsed" Margin="0,0,10,0">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE88E;" FontFamily="{StaticResource Icons}" Margin="0,2,10,0"/><TextBlock Text="Prepare a USB update next"/></StackPanel>
          </Button>
          <Button x:Name="BtnCancel" Style="{StaticResource Ghost}" Content="Stop" Margin="0,0,10,0"/>
          <Button x:Name="BtnCopyLog" Style="{StaticResource Ghost}" Content="Copy log" Margin="0,0,10,0"/>
          <Button x:Name="BtnOpenLog" Style="{StaticResource Ghost}" Content="Open log file"/>
          <TextBlock x:Name="RunElapsed" Foreground="#6F757B" VerticalAlignment="Center" Margin="18,0,0,0"/>
        </StackPanel>
      </Grid>
      <Grid Grid.Column="1" Background="#202225">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <ItemsControl x:Name="StepList" Margin="28,60,28,16">
          <ItemsControl.ItemTemplate>
            <DataTemplate>
              <Grid Margin="0,0,0,12">
                <Grid.ColumnDefinitions><ColumnDefinition Width="28"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
                <TextBlock Text="{Binding Glyph}" Foreground="{Binding Color}" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="14" Margin="0,2,0,0"/>
                <TextBlock Grid.Column="1" Text="{Binding Name}" Foreground="{Binding TextColor}" FontSize="14"/>
              </Grid>
            </DataTemplate>
          </ItemsControl.ItemTemplate>
        </ItemsControl>
        <TextBox x:Name="LogBox" Grid.Row="1" Margin="28,0,28,28" IsReadOnly="True" TextWrapping="NoWrap" FontFamily="Cascadia Mono, Consolas" FontSize="11.5"
                 Background="#17181A" Foreground="#AEB3B8" BorderThickness="0" Padding="12,10"
                 VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
      </Grid>
    </Grid>
  </Grid>
</Window>
'@

$ConfirmXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="560" SizeToContent="Height" WindowStyle="None" ResizeMode="NoResize" AllowsTransparency="True"
        Background="Transparent" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="14" Foreground="#F2F2F2">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bg" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bg" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bg" Property="BorderBrush" Value="#FFFFFF"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bg" Property="Opacity" Value="0.35"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Border Background="#2A2D31" BorderBrush="#3D4248" BorderThickness="1">
    <Border.Effect><DropShadowEffect BlurRadius="40" ShadowDepth="0" Opacity="0.6"/></Border.Effect>
    <StackPanel>
      <Border x:Name="Strip" Height="4" Background="#A4262C"/>
      <StackPanel Margin="32,26,32,28">
        <TextBlock x:Name="CTitle" FontFamily="Segoe UI Variable Display Light, Segoe UI Light" FontSize="28" TextWrapping="Wrap"/>
        <TextBlock x:Name="CBody" TextWrapping="Wrap" Foreground="#C9CDD1" Margin="0,12,0,0" LineHeight="21"/>
        <Border x:Name="CWarn" Background="#4A1C1F" Padding="14,12" Margin="0,16,0,0" Visibility="Collapsed">
          <DockPanel>
            <TextBlock Text="&#xE7BA;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" Foreground="#FF8A8F" FontSize="16" Margin="0,1,10,0" DockPanel.Dock="Left"/>
            <TextBlock x:Name="CWarnText" TextWrapping="Wrap" Foreground="#FFD6D8" LineHeight="20"/>
          </DockPanel>
        </Border>
        <StackPanel x:Name="CTypeRow" Margin="0,20,0,0">
          <TextBlock x:Name="CTypeLabel" Foreground="#9AA0A6" Margin="0,0,0,8"/>
          <TextBox x:Name="CInput" Background="#17181A" Foreground="#FFFFFF" BorderBrush="#3D4248" CaretBrush="White" Padding="10,8" FontSize="16"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,26,0,0">
          <Button x:Name="CCancel" Content="Go back" Padding="20,10" Margin="0,0,10,0" Background="Transparent" Foreground="#F2F2F2" BorderBrush="#3D4248" Cursor="Hand"/>
          <Button x:Name="COk" Padding="22,10" Background="#A4262C" Foreground="White" BorderBrush="Transparent" Cursor="Hand" FontWeight="SemiBold"/>
        </StackPanel>
      </StackPanel>
    </StackPanel>
  </Border>
</Window>
'@
#endregion

#region --- Build window -------------------------------------------------------------------
function Load-Xaml([string]$text) {
    [xml]$x = $text
    $win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    $names = @{}
    $x.SelectNodes("//*[@*[local-name()='Name']]") | ForEach-Object {
        $n = $_.Attributes | Where-Object { $_.LocalName -eq 'Name' } | Select-Object -First 1 -ExpandProperty Value
        $names[$n] = $win.FindName($n)
    }
    return @{ Window = $win; UI = $names }
}

$loaded = Load-Xaml $Xaml
$Window = $loaded.Window
$ui = $loaded.UI
$bc = New-Object System.Windows.Media.BrushConverter
function Brush([string]$hex) { return $bc.ConvertFromString($hex) }

Trace-Startup 'Window built'

# A crash inside an event handler would otherwise close the app without a word
$Window.Dispatcher.Add_UnhandledException({
    param($sender, $e)
    Trace-Startup ("UI error: {0}" -f $e.Exception.ToString())
    $e.Handled = $true
    [Windows.MessageBox]::Show("Something went wrong: $($e.Exception.Message)`n`nThe app is still running. Details were saved to $StartupLog", 'Xbox One HDD Tool', 'OK', 'Warning') | Out-Null
})

# Dark title bar that matches the dashboard background (Windows 11)
$Window.Add_SourceInitialized({
    try {
        $h = (New-Object System.Windows.Interop.WindowInteropHelper $Window).Handle
        $one = 1; [void][XboxHdd.Native]::DwmSetWindowAttribute($h, 20, [ref]$one, 4)        # immersive dark mode
        $cap = 0x001F1D1B; [void][XboxHdd.Native]::DwmSetWindowAttribute($h, 35, [ref]$cap, 4)  # caption colour (BGR)
    } catch { }
})

$ui.Clock.Text = (Get-Date).ToString('h:mm tt')
$clockTimer = New-Object System.Windows.Threading.DispatcherTimer
$clockTimer.Interval = [TimeSpan]::FromSeconds(15)
$clockTimer.Add_Tick({ $ui.Clock.Text = (Get-Date).ToString('h:mm tt') })
$clockTimer.Start()
$script:FolderKind = 'backup'
$script:FolderByKind = @{
    backup = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Xbox HDD Backup'
    image  = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Xbox Series backups\series-drive.img'
    osu    = $(if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE 'Downloads\OSU1.zip')) { Join-Path $env:USERPROFILE 'Downloads\OSU1.zip' } else { '' })
}
$ui.TxtFolder.Text = $script:FolderByKind.backup
#endregion

#region --- Drive discovery ----------------------------------------------------------------
$script:Disks = @()

function Get-DriveItems {
    $items = @()
    $protectedNums = @()
    try {
        $protectedNums = @(Get-Partition -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveLetter -eq 'C' -or $_.IsBoot -or $_.IsSystem } | Select-Object -ExpandProperty DiskNumber -Unique)
    } catch { }
    $testNames = @{}
    foreach ($def in $TestDefs) { $st = Get-TestState $def; if ($st.Attached -and $null -ne $st.Number) { $testNames[[int]$st.Number] = "$($def.Label) ($($def.File))" } }
    foreach ($d in (Get-Disk | Sort-Object Number)) {
        $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object { $_.PartitionNumber -ge 1 } | Sort-Object PartitionNumber)
        $isProtected = $d.IsBoot -or $d.IsSystem -or ($protectedNums -contains $d.Number)

        $roleOf = @{}; $found = 0; $realGuids = 0; $dupeGuids = 0
        foreach ($p in $parts) {
            $label = $null
            try { $label = ($p | Get-Volume -ErrorAction SilentlyContinue).FileSystemLabel } catch { }
            $r = Get-PartRole $p $label
            if ($r) {
                $roleOf[$p.PartitionNumber] = $r; $found++
                $pg = Clean-Guid $p.Guid
                if ($pg -eq $Roles[$r].Real) { $realGuids++ } elseif ($pg -eq $Roles[$r].Dupe) { $dupeGuids++ }
            }
        }
        if ($parts.Count -eq 5 -and $found -eq 4) {
            $u = $parts | Where-Object { -not $roleOf.ContainsKey($_.PartitionNumber) } | Select-Object -First 1
            $roleOf[$u.PartitionNumber] = 'User'; $found = 5
        }
        $cls = Get-DiskGuidClass $d.Guid
        $isXbox = $parts.Count -eq 5 -and $found -eq 5
        $isVirtual = [string]$d.BusType -eq 'File Backed Virtual'
        $hasHidden = $false
        if ($d.PartitionStyle -eq 'RAW' -and -not $isProtected) { $hasHidden = [XboxHdd.Raw]::HasData([int]$d.Number, 1MB) }
        $model = ($d.FriendlyName -replace '\s+', ' ').Trim()
        $serial = ([string]$d.SerialNumber).Trim()
        $modelLine = if ($isVirtual) { $(if ($testNames.ContainsKey([int]$d.Number)) { $testNames[[int]$d.Number] } else { 'Virtual disk' }) }
                     elseif ($serial) { "$model, serial $serial" } else { $model }

        if ($isProtected) { $status = 'Windows drive. Protected.'; $sc = '#6F757B' }
        elseif ($isXbox -and $cls -eq 'Temporary') { $status = 'Xbox layout with temporary GUIDs. Needs Fix GUIDs.'; $sc = '#E8B339' }
        elseif ($isXbox -and $cls -and $realGuids -eq 5) { $status = "Xbox One drive, identifies as $cls"; $sc = '#3FB337' }
        elseif ($isXbox) { $status = 'Xbox layout, GUIDs need fixing'; $sc = '#E8B339' }
        elseif ($d.PartitionStyle -eq 'RAW' -and $hasHidden) { $status = 'Has data Windows can''t read. Possibly a Series X|S drive.'; $sc = '#E8B339' }
        elseif ($d.PartitionStyle -eq 'RAW') { $status = $(if ($isVirtual) { 'Empty test drive' } else { 'Empty drive' }); $sc = '#C9CDD1' }
        else { $status = "$($parts.Count) partition(s), not an Xbox drive"; $sc = '#9AA0A6' }

        # Proportional partition bar (248 px wide inside the tile)
        $segments = @()
        $barW = 268.0
        if ($parts.Count -gt 0 -and $d.Size -gt 0) {
            foreach ($p in $parts) {
                $w = [math]::Max([double]3, [double]([math]::Floor($barW * $p.Size / $d.Size) - 2))
                $r = $roleOf[$p.PartitionNumber]
                $col = if ($r) { $Roles[$r].Color } else { '#5B6168' }
                $tip = if ($r) { "$($Roles[$r].Label), $(Format-Size $p.Size)" } else { "Partition $($p.PartitionNumber), $(Format-Size $p.Size)" }
                $segments += [pscustomobject]@{ W = $w; C = (Brush $col); Tip = $tip }
            }
        }

        $items += [pscustomobject]@{
            Number      = [int]$d.Number
            DiskLabel   = "Disk $($d.Number)"
            Model       = $modelLine
            BusBg       = (Brush $(if ($isVirtual) { '#2D7DD2' } else { '#00000000' }))
            BusFg       = (Brush $(if ($isVirtual) { '#FFFFFF' } else { '#9AA0A6' }))
            Bus         = $(if ($isVirtual) { 'Test drive' } else { [string]$d.BusType })
            Icon        = $(if ($isVirtual) { [string][char]0xE7F8 } elseif ([string]$d.BusType -eq 'USB') { [string][char]0xE88E } else { [string][char]0xEDA2 })
            Size        = [uint64]$d.Size
            SizeText    = $(if ($d.Size -ge 1e12) { '{0:N2} TB' -f ($d.Size / 1e12) } else { '{0:N0} GB' -f ($d.Size / 1e9) })
            WinSize     = "$(Format-Size $d.Size) in Windows"
            Status      = $status
            StatusColor = (Brush $sc)
            Segments    = $segments
            Selectable  = -not $isProtected
            Protected   = $isProtected
            IsXbox      = $isXbox
            RealGuids   = $realGuids
            DupeGuids   = $dupeGuids
            GuidClass   = $cls
            PartCount   = $parts.Count
            UserPart5   = ($parts.Count -eq 5 -and $parts[4].Size -gt $parts[1].Size)
            UserSize    = $(if ($isXbox) { ($parts | Where-Object { $roleOf[$_.PartitionNumber] -eq 'User' } | Select-Object -First 1).Size } else { 0 })
            DiskGuid    = Clean-Guid $d.Guid
            Path        = [string]$d.Path
            UniqueId    = [string]$d.UniqueId
            SectorSize  = [int]$d.LogicalSectorSize
            IsVirtual   = $isVirtual
            HasHiddenData = $hasHidden
        }
    }
    return $items
}

function Refresh-Drives {
    $Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        Update-HostStorageCache -ErrorAction SilentlyContinue
        $selS = if ($ui.ListSource.SelectedItem) { $ui.ListSource.SelectedItem.Number } else { -1 }
        $selT = if ($ui.ListTarget.SelectedItem) { $ui.ListTarget.SelectedItem.Number } else { -1 }
        try { $script:Disks = @(Get-DriveItems) }
        catch {
            Trace-Startup "Reading drives failed: $($_.Exception.ToString())"
            $script:Disks = @()
            [Windows.MessageBox]::Show("Windows didn't return the list of drives: $($_.Exception.Message)`n`nSelect Refresh drives to try again.", 'Xbox One HDD Tool', 'OK', 'Warning') | Out-Null
        }
        $script:Suppress = $true
        $ui.ListSource.ItemsSource = $script:Disks
        $ui.ListTarget.ItemsSource = $script:Disks
        $ui.HomeDrives.ItemsSource = $script:Disks
        $ui.ListSource.SelectedItem = $script:Disks | Where-Object { $_.Number -eq $selS -and $_.Selectable } | Select-Object -First 1
        $ui.ListTarget.SelectedItem = $script:Disks | Where-Object { $_.Number -eq $selT -and $_.Selectable } | Select-Object -First 1
        $script:Suppress = $false
    } finally { $Window.Cursor = $null }
    Update-Task
}
#endregion

#region --- Task definitions & page logic --------------------------------------------------
$Tasks = @{
    upgrade = @{ Title = 'Upgrade to a bigger drive'; Desc = 'Builds an Xbox layout on the new drive with temporary GUIDs, then copies everything from your original drive. Afterwards, disconnect the original and run Fix GUIDs.'
                 Source = 'Original Xbox drive'; Target = 'New drive (will be erased)'; Layout = 'all'; Copy = $true; Run = 'Erase and copy'; Danger = $true }
    create  = @{ Title = 'Build a new drive'; Desc = 'Creates a standard 500 GB, 1 TB or 2 TB Xbox drive from scratch, for when the original drive is dead or missing.'
                 Target = 'Drive to build (will be erased)'; Layout = 'std'; Folder = 'optional'; Run = 'Erase and build'; Danger = $true }
    fix     = @{ Title = 'Fix GUIDs'; Desc = 'Writes the real Xbox disk and partition GUIDs without formatting. Run this after Upgrade, with the original drive disconnected.'
                 Target = 'Drive to fix'; Layout = 'guid'; Run = 'Write GUIDs'; Danger = $false }
    backup  = @{ Title = 'Back up'; Desc = 'Copies the System Update partition, or every partition, to a folder on this PC. Useful when you only have one SATA adapter.'
                 Source = 'Xbox drive to back up'; Scope = $true; Folder = 'required'; Run = 'Start backup'; Danger = $false }
    restore = @{ Title = 'Restore'; Desc = 'Copies a backup folder made with this tool (or the original script) onto an Xbox drive. Files on those partitions are replaced.'
                 Target = 'Xbox drive to restore to'; Scope = $true; Folder = 'required'; Run = 'Restore files'; Danger = $true }
    check   = @{ Title = 'Check for errors'; Desc = 'Runs chkdsk /f on each Xbox partition to find and repair file system errors.'
                 Target = 'Drive to check'; Run = 'Start check'; Danger = $false }
    series  = @{ Title = 'Xbox Series X|S drive'; Desc = "Copies the Series X or Series S internal SSD sector by sector: to an image file, to another drive, or back again. A full copy of a console's own drive is known to boot that console; drives can't be moved between consoles. Unreadable sectors are retried one by one and logged. Experimental."
                 Source = 'Xbox Series drive to copy from'; Target = 'Replacement drive (will be erased)'; Folder = 'image'; Series = $true; Run = 'Start'; Danger = $true }
    usb     = @{ Title = 'Prepare a USB update'; Desc = "Formats a USB stick as NTFS and puts the Offline System Update (OSU1) on it, ready for the console's Startup Troubleshooter. Use it after building a new drive, or whenever the console shows E100, E101, E102 or E106."
                 Target = 'USB stick (will be erased)'; Folder = 'osu'; Run = 'Erase and prepare stick'; Danger = $true }
    wipe    = @{ Title = 'Wipe a drive'; Desc = 'Removes every partition and GUID, leaving an empty disk. Use this to start over or to reuse an Xbox drive in a PC.'
                 Target = 'Drive to wipe'; Run = 'Wipe drive'; Danger = $true }
}
$script:Mode = 'home'
$script:Suppress = $false

function Show-Home {
    $script:Mode = 'home'
    $ui.HomeView.Visibility = 'Visible'; $ui.TaskView.Visibility = 'Collapsed'; $ui.HelpView.Visibility = 'Collapsed'
}

function Show-Task([string]$mode) {
    $script:Mode = $mode
    $t = $Tasks[$mode]
    $ui.HomeView.Visibility = 'Collapsed'; $ui.TaskView.Visibility = 'Visible'; $ui.HelpView.Visibility = 'Collapsed'
    $ui.TaskTitle.Text = $t.Title
    $ui.TaskDesc.Text = $t.Desc
    $ui.SecSeries.Visibility = if ($t.Series) { 'Visible' } else { 'Collapsed' }
    $ui.SecSource.Visibility = if ($t.Source) { 'Visible' } else { 'Collapsed' }
    $ui.SecTarget.Visibility = if ($t.Target) { 'Visible' } else { 'Collapsed' }
    $ui.SourceTitle.Text = [string]$t.Source
    $ui.TargetTitle.Text = [string]$t.Target
    $ui.BtnRefresh2.Visibility = if ($t.Source) { 'Collapsed' } else { 'Visible' }
    $ui.SecLayout.Visibility = if ($t.Layout) { 'Visible' } else { 'Collapsed' }
    $ui.SecScope.Visibility = if ($t.Scope) { 'Visible' } else { 'Collapsed' }
    $ui.SecCopy.Visibility = if ($t.Copy) { 'Visible' } else { 'Collapsed' }
    $ui.SecFolder.Visibility = if ($t.Folder) { 'Visible' } else { 'Collapsed' }
    $ui.SysPanel.Visibility = if ($t.Folder -eq 'optional') { 'Visible' } else { 'Collapsed' }
    $ui.FolderTitle.Text = switch ($mode) { 'create' { 'System files' } 'restore' { 'Folder to restore from' } 'usb' { 'Update file' } 'series' { 'Image file' } default { 'Save backup to' } }
    # The folder box remembers a backup folder and an OSU1 file separately
    $script:FolderKind = if ($t.Folder -eq 'osu') { 'osu' } elseif ($t.Folder -eq 'image') { 'image' } else { 'backup' }
    $ui.TxtFolder.Text = [string]$script:FolderByKind[$script:FolderKind]
    $ui.BtnRunText.Text = $t.Run
    $ui.BtnRun.Style = $Window.FindResource($(if ($t.Danger) { 'DangerButton' } else { 'Primary' }))
    $ui.BtnRunIcon.Text = if ($t.Danger) { [string][char]0xE7BA } else { [string][char]0xE768 }
    $script:Suppress = $true
    $ui.ListSource.SelectedItem = $null; $ui.ListTarget.SelectedItem = $null
    # Helpful pre-selection: the only Xbox drive as source for upgrade/backup
    $xb = @($script:Disks | Where-Object { $_.IsXbox -and $_.Selectable })
    if ($t.Source -and -not $t.Series -and $xb.Count -eq 1) { $ui.ListSource.SelectedItem = $xb[0] }
    $hidden = @($script:Disks | Where-Object { $_.HasHiddenData -and $_.Selectable })
    if ($t.Series -and $hidden.Count -eq 1) { $ui.ListSource.SelectedItem = $hidden[0] }
    if ($mode -in 'fix', 'check', 'restore' -and $xb.Count -eq 1) { $ui.ListTarget.SelectedItem = $xb[0] }
    $script:Suppress = $false
    Build-Layouts
    Update-Task
}

function New-OptionTile([string]$title, [string]$detail, $tag, [bool]$enabled, [string]$extra) {
    $rb = New-Object System.Windows.Controls.RadioButton
    $rb.Style = $Window.FindResource('OptionTile')
    $rb.GroupName = 'layout'
    $rb.Tag = $tag
    $rb.IsEnabled = $enabled
    $sp = New-Object System.Windows.Controls.StackPanel
    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = $title; $t1.FontSize = 15; $t1.FontFamily = $Window.FindResource('DisplaySemi'); $t1.TextWrapping = 'Wrap'
    $t2 = New-Object System.Windows.Controls.TextBlock
    $t2.Text = $detail; $t2.Foreground = Brush '#9AA0A6'; $t2.FontSize = 12.5; $t2.Margin = '0,4,0,0'; $t2.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($t1); [void]$sp.Children.Add($t2)
    if ($extra) {
        $t3 = New-Object System.Windows.Controls.TextBlock
        $t3.Text = $extra; $t3.Foreground = Brush '#3FB337'; $t3.FontSize = 12.5; $t3.Margin = '0,6,0,0'; $t3.TextWrapping = 'Wrap'
        [void]$sp.Children.Add($t3)
    }
    $rb.Content = $sp
    $rb.Add_Checked({ Update-Task })
    return $rb
}

function Build-Layouts {
    $ui.LayoutPanel.Children.Clear()
    $t = $Tasks[$script:Mode]
    if (-not $t.Layout) { return }
    $disk = $ui.ListTarget.SelectedItem
    $size = if ($disk) { $disk.Size } else { [uint64]0 }

    if ($t.Layout -eq 'guid') {
        $ui.LayoutTitle.Text = 'Identify the drive as'
        $ui.LayoutHint.Text = 'Pick the size your User Content partition was built for. This only changes the disk GUID; nothing is formatted.'
        $best = $null
        if ($disk -and $disk.UserSize) {
            $mb = [math]::Round($disk.UserSize / 1MB)
            $best = switch ($mb) { 373760 { '500GB' } 799744 { '1TB' } 1701888 { '2TB' } default { $null } }
        }
        if (-not $best -and $disk -and $disk.GuidClass -in '500GB', '1TB', '2TB') { $best = $disk.GuidClass }
        # Retail sizes are decimal: a "2 TB" drive is 2.0e12 bytes, which is less than PowerShell's 2TB (2^41)
        if (-not $best) { $best = if ($size -ge 1.8e12) { '2TB' } elseif ($size -ge 9.0e11) { '1TB' } else { '500GB' } }
        foreach ($c in @(@('500GB', '500 GB', $G.Disk500), @('1TB', '1 TB', $G.Disk1TB), @('2TB', '2 TB', $G.Disk2TB))) {
            $tag = [pscustomobject]@{ Class = $c[0]; DiskGuid = $c[2]; Title = "$($c[1]) drive" }
            $rb = New-OptionTile "$($c[1]) drive" 'Xbox disk GUID' $tag $true $(if ($c[0] -eq $best) { 'Matches this drive' } else { '' })
            if ($c[0] -eq $best) { $rb.IsChecked = $true }
            [void]$ui.LayoutPanel.Children.Add($rb)
        }
        return
    }

    $ui.LayoutTitle.Text = 'Choose a layout'
    $list = if ($t.Layout -eq 'std') { $Layouts | Where-Object { -not $_.Auto } } else { $Layouts }
    if (-not $disk) { $hint = 'Select a drive first to see which layouts fit.' }
    elseif ($t.Layout -eq 'std') { $hint = 'Standard layouts match a factory drive exactly. The console can reset or reformat them.' }
    else { $hint = 'Standard layouts match a factory drive. "Use the whole drive" gives games all the remaining space, up to about 1.9 TB.' }
    $ui.LayoutHint.Text = $hint
    $fitting = @()
    foreach ($l in $list) {
        $fits = $disk -and (Test-LayoutFits $l $size)
        $detail = $l.Detail
        if ($l.Auto -and $disk -and $fits) { $detail = "$('{0:N0}' -f ((Get-UserMB $l $size) / 1024)) GB for games, identifies as $($l.Class -replace 'GB', ' GB' -replace 'TB', ' TB')" }
        $rb = New-OptionTile $l.Title $detail $l $fits ''
        [void]$ui.LayoutPanel.Children.Add($rb)
        if ($fits) { $fitting += $rb }
    }
    # Recommend: largest standard that fits; for drives bigger than ~2.1 TB, use the whole drive as 2 TB
    if ($fitting) {
        $pick = $null
        if ($t.Layout -eq 'all' -and $size -gt 2.1e12) { $pick = $fitting | Where-Object { $_.Tag.Id -eq 'auto2tb' } | Select-Object -First 1 }
        if (-not $pick) { $pick = $fitting | Where-Object { -not $_.Tag.Auto } | Select-Object -Last 1 }
        if (-not $pick) { $pick = $fitting[0] }
        $pick.IsChecked = $true
    }
}

$script:OsuCache = @{}
function Test-OsuSource([string]$path) {
    if (-not $path) { return 'Choose the OSU1 zip or folder.' }
    if (-not (Test-Path -LiteralPath $path)) { return "That file or folder doesn't exist." }
    if ($script:OsuCache.ContainsKey($path)) { return $script:OsuCache[$path] }
    $result = $null
    if ((Get-Item -LiteralPath $path).PSIsContainer) {
        if (-not (Test-Path -LiteralPath (Join-Path $path 'updater.xvd')) -and -not (Test-Path -LiteralPath (Join-Path $path '$SystemUpdate\updater.xvd'))) {
            $result = "That folder doesn't contain the OSU1 files. Choose the folder that contains `$SystemUpdate."
        }
    } elseif ($path -match '\.zip$') {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $z = [IO.Compression.ZipFile]::OpenRead($path)
            try { if (-not ($z.Entries | Where-Object { $_.FullName -match '(^|[/\\])\$SystemUpdate[/\\]updater\.xvd$' })) { $result = "That zip doesn't look like OSU1 (no `$SystemUpdate\updater.xvd inside)." } }
            finally { $z.Dispose() }
        } catch { $result = "That zip can't be opened. It may be incomplete; download it again." }
    } else { $result = 'Choose the OSU1 .zip file or the extracted folder.' }
    $script:OsuCache[$path] = $result
    return $result
}

function Test-ImageTarget([string]$path, $src) {
    if (-not $path) { return 'Choose where to save the image.' }
    if (-not [IO.Path]::IsPathRooted($path)) { return 'Enter a full path, such as D:\Xbox\series-x.img.' }
    $root = [IO.Path]::GetPathRoot($path)
    try { $drv = New-Object IO.DriveInfo $root } catch { return "That location isn't a drive." }
    if (-not $drv.IsReady) { return "Drive $root isn't available." }
    if ($src -and [double]$drv.AvailableFreeSpace -lt [double]$src.Size + 64MB) { return ("The image needs {0} free on {1}, which has {2}." -f (Format-Size $src.Size), $root, (Format-Size $drv.AvailableFreeSpace)) }
    if ($src -and $drv.DriveFormat -eq 'FAT32' -and $src.Size -gt 4GB) { return "$root is FAT32, which can't hold files over 4 GB. Use an NTFS or exFAT drive." }
    return $null
}

function Get-SelectedLayout {
    foreach ($c in $ui.LayoutPanel.Children) { if ($c.IsChecked) { return $c.Tag } }
    return $null
}

function Add-ReviewRow([string]$label, [string]$value, [string]$sub) {
    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = '0,0,0,16'
    $a = New-Object System.Windows.Controls.TextBlock; $a.Text = $label; $a.Foreground = Brush '#9AA0A6'; $a.FontSize = 12.5
    $b = New-Object System.Windows.Controls.TextBlock; $b.Text = $value; $b.FontSize = 17; $b.FontFamily = $Window.FindResource('Display'); $b.TextWrapping = 'Wrap'
    [void]$sp.Children.Add($a); [void]$sp.Children.Add($b)
    if ($sub) { $c = New-Object System.Windows.Controls.TextBlock; $c.Text = $sub; $c.Foreground = Brush '#B7BCC1'; $c.FontSize = 12.5; $c.TextWrapping = 'Wrap'; [void]$sp.Children.Add($c) }
    [void]$ui.ReviewPanel.Children.Add($sp)
}

function Show-Preview($layout, [uint64]$size) {
    $ui.PreviewBar.Children.Clear(); $ui.PreviewBar.ColumnDefinitions.Clear(); $ui.PreviewLegend.Children.Clear()
    if (-not $layout -or $layout.PSObject.Properties['Auto'] -eq $null) { $ui.PreviewBox.Visibility = 'Collapsed'; return }
    $ui.PreviewBox.Visibility = 'Visible'
    $userMB = Get-UserMB $layout $size
    $i = 0
    foreach ($k in 'Temp', 'User', 'Support', 'Update', 'Update2') {
        $mb = if ($k -eq 'User') { $userMB } else { $Roles[$k].MB }
        $cd = New-Object System.Windows.Controls.ColumnDefinition
        $cd.Width = New-Object System.Windows.GridLength ([double][math]::Max([double]$mb, [double]14000)), ([System.Windows.GridUnitType]::Star)
        $ui.PreviewBar.ColumnDefinitions.Add($cd)
        $b = New-Object System.Windows.Controls.Border
        $b.Background = Brush $Roles[$k].Color; $b.Margin = '0,0,2,0'
        $b.ToolTip = "$($Roles[$k].Label), $(Format-Size ($mb * 1MB))"
        [System.Windows.Controls.Grid]::SetColumn($b, $i); [void]$ui.PreviewBar.Children.Add($b)
        $row = New-Object System.Windows.Controls.DockPanel; $row.Margin = '0,0,0,6'
        $sw = New-Object System.Windows.Controls.Border; $sw.Width = 10; $sw.Height = 10; $sw.Background = Brush $Roles[$k].Color; $sw.Margin = '0,0,10,0'
        $tx = New-Object System.Windows.Controls.TextBlock; $tx.Text = $Roles[$k].Label; $tx.Foreground = Brush '#C9CDD1'
        $sz = New-Object System.Windows.Controls.TextBlock; $sz.Text = Format-Size ($mb * 1MB); $sz.Foreground = Brush '#9AA0A6'; $sz.HorizontalAlignment = 'Right'
        [System.Windows.Controls.DockPanel]::SetDock($sw, 'Left'); [System.Windows.Controls.DockPanel]::SetDock($sz, 'Right')
        [void]$row.Children.Add($sw); [void]$row.Children.Add($sz); [void]$row.Children.Add($tx)
        [void]$ui.PreviewLegend.Children.Add($row)
        $i++
    }
}

function Get-SeriesMode {
    if ($ui.SerClone.IsChecked) { 'clone' } elseif ($ui.SerRestore.IsChecked) { 'restore' } else { 'backup' }
}

function Update-Task {
    if (-not $Tasks.ContainsKey($script:Mode) -or $script:Suppress) { return }
    $t = $Tasks[$script:Mode]
    if ($t.Series) {
        # One page, three jobs: show only the sections the chosen job needs
        $sm = Get-SeriesMode
        $t = $t.Clone()
        if ($sm -eq 'restore') { $t.Source = $null }
        if ($sm -eq 'backup') { $t.Target = $null; $t.Danger = $false; $t.Run = 'Start backup' }
        if ($sm -eq 'clone') { $t.Folder = $null; $t.Run = 'Erase and clone' }
        if ($sm -eq 'restore') { $t.Run = 'Erase and restore' }
        $ui.SecSource.Visibility = if ($t.Source) { 'Visible' } else { 'Collapsed' }
        $ui.SecTarget.Visibility = if ($t.Target) { 'Visible' } else { 'Collapsed' }
        $ui.SecFolder.Visibility = if ($t.Folder) { 'Visible' } else { 'Collapsed' }
        $ui.BtnRefresh2.Visibility = if ($t.Source) { 'Collapsed' } else { 'Visible' }
        $ui.FolderTitle.Text = if ($sm -eq 'backup') { 'Save the image as' } else { 'Image to restore' }
        $ui.BtnRunText.Text = $t.Run
        $ui.BtnRun.Style = $Window.FindResource($(if ($t.Danger) { 'DangerButton' } else { 'Primary' }))
        $ui.BtnRunIcon.Text = if ($t.Danger) { [string][char]0xE7BA } else { [string][char]0xE768 }
    }
    $src = if ($t.Source) { $ui.ListSource.SelectedItem } else { $null }
    $dst = if ($t.Target) { $ui.ListTarget.SelectedItem } else { $null }
    $layout = Get-SelectedLayout
    $problem = $null; $warn = $null

    $ui.ReviewPanel.Children.Clear()
    if ($t.Source) {
        if ($src) { Add-ReviewRow 'From' "Disk $($src.Number), $($src.SizeText)" $src.Model } else { Add-ReviewRow 'From' 'No drive selected' '' }
    }
    if ($t.Target) {
        $verb = switch ($script:Mode) { 'upgrade' { 'Erase and build' } 'create' { 'Erase and build' } 'wipe' { 'Wipe' } 'fix' { 'Fix' } 'check' { 'Check' } 'restore' { 'Restore to' } 'series' { 'Erase and write to' } default { 'Drive' } }
        if ($dst) { Add-ReviewRow $verb "Disk $($dst.Number), $($dst.SizeText)" $dst.Model } else { Add-ReviewRow $verb 'No drive selected' '' }
    }
    if ($t.Layout -and $layout) {
        if ($t.Layout -eq 'guid') { Add-ReviewRow 'Identify as' $layout.Title '' }
        else { Add-ReviewRow 'Layout' $(if ($layout.Auto) { "Whole drive, as $($layout.Class)" } else { $layout.Title }) '' }
    }
    if ($t.Scope) { Add-ReviewRow 'Partitions' $(if ($ui.ScopeAll.IsChecked) { 'All five' } else { 'System Update only' }) '' }
    if ($t.Copy) { Add-ReviewRow 'Games and apps' $(if ($ui.ChkUser.IsChecked) { 'Copied' } else { 'Not copied' }) '' }
    if ($t.Folder -eq 'required') { Add-ReviewRow 'Folder' $ui.TxtFolder.Text '' }
    if ($t.Folder -eq 'optional') {
        if ($ui.SysBackup.IsChecked) { Add-ReviewRow 'System files' 'From a backup' $ui.TxtFolder.Text }
        else { Add-ReviewRow 'System files' 'None' 'Install them from a USB stick afterwards' }
    }
    if ($t.Folder -eq 'osu') { Add-ReviewRow 'Update' 'Offline System Update (OSU1)' $ui.TxtFolder.Text }
    if ($t.Folder -eq 'image') { Add-ReviewRow $(if ((Get-SeriesMode) -eq 'backup') { 'Save image to' } else { 'Image' }) ([IO.Path]::GetFileName($ui.TxtFolder.Text)) $ui.TxtFolder.Text }
    if ($t.Series) { Add-ReviewRow 'Method' 'Every sector, then a full SHA-256 check' 'Unreadable sectors are retried one by one, zero-filled and logged' }
    $sysOn = $t.Folder -eq 'optional' -and -not $ui.SysNone.IsChecked
    $ui.BtnGetOsu.Visibility = if ($t.Folder -eq 'osu') { 'Visible' } else { 'Collapsed' }
    $ui.SysHint.Visibility = if ($t.Folder -in 'optional', 'osu') { 'Visible' } else { 'Collapsed' }
    $ui.SysHint.Text = if ($t.Folder -eq 'osu') { 'Choose the OSU1 zip you downloaded from Xbox. You do not need to extract it. An already extracted folder that contains $SystemUpdate works too.' }
        elseif ($ui.SysBackup.IsChecked) { 'Choose the folder you backed up to. It contains a System_Update folder.' }
        else { 'The drive will have no system software yet. Afterwards, the tool can prepare a USB stick with the Offline System Update for the console.' }

    $ui.FolderRow.Visibility = if (($t.Folder -in 'required', 'osu', 'image') -or $sysOn) { 'Visible' } else { 'Collapsed' }
    if ($t.Folder -eq 'image') {
        $ui.SysHint.Visibility = 'Visible'
        $ui.SysHint.Text = if ((Get-SeriesMode) -eq 'backup') { 'A full image is as big as the drive (about 1 TB for a Series X), so save it on a drive with that much free space.' }
                           else { 'Choose an .img made with Back up to an image. Its .json details file is used to check it, if it is next to it.' }
    }

    if ($t.Layout -and $t.Layout -ne 'guid' -and $dst) { Show-Preview $layout $dst.Size } else { $ui.PreviewBox.Visibility = 'Collapsed' }

    # Validation
    if ($t.Source -and -not $src) { $problem = 'Select the drive to copy from.' }
    elseif ($t.Target -and -not $dst) { $problem = 'Select a drive.' }
    elseif ($t.Source -and $t.Target -and $src.Number -eq $dst.Number) { $problem = 'Pick two different drives.' }
    elseif ($t.Layout -and -not $layout) { $problem = 'This drive is too small for any layout. It needs at least 500 GB.' }
    elseif ($t.Folder -eq 'required' -and -not $ui.TxtFolder.Text.Trim()) { $problem = 'Choose a folder.' }
    elseif ($script:Mode -eq 'restore' -and -not (Test-Path -LiteralPath $ui.TxtFolder.Text)) { $problem = "That folder doesn't exist." }
    elseif ($script:Mode -eq 'create' -and $ui.SysBackup.IsChecked -and -not (Test-Path -LiteralPath (Join-Path $ui.TxtFolder.Text 'System_Update'))) { $problem = "There's no System_Update folder in that backup folder." }
    elseif ($t.Series -and $t.Folder -and -not $ui.TxtFolder.Text.Trim()) { $problem = 'Choose the image file.' }
    elseif ($t.Series -and (Get-SeriesMode) -eq 'restore' -and -not (Test-Path -LiteralPath $ui.TxtFolder.Text.Trim() -PathType Leaf)) { $problem = "That image file doesn't exist." }
    elseif ($t.Series -and (Get-SeriesMode) -eq 'backup' -and ($imgProblem = Test-ImageTarget $ui.TxtFolder.Text.Trim() $src)) { $problem = $imgProblem }
    elseif ($t.Series -and $dst -and $src -and $dst.Size -lt $src.Size) { $problem = "Disk $($dst.Number) is smaller than disk $($src.Number). A sector-by-sector copy needs a drive at least as big." }
    elseif ($t.Series -and $dst -and (Get-SeriesMode) -eq 'restore' -and (Test-Path -LiteralPath $ui.TxtFolder.Text.Trim() -PathType Leaf) -and $dst.Size -lt (Get-Item -LiteralPath $ui.TxtFolder.Text.Trim()).Length) { $problem = "Disk $($dst.Number) is smaller than the image." }
    elseif ($t.Series -and $src -and $src.IsXbox) { $problem = "Disk $($src.Number) is an Xbox One drive. Use the other tasks for Xbox One drives." }
    elseif ($script:Mode -eq 'usb' -and ($osuProblem = Test-OsuSource $ui.TxtFolder.Text.Trim())) { $problem = $osuProblem }
    elseif ($script:Mode -eq 'usb' -and $dst.IsXbox) { $problem = "Disk $($dst.Number) is an Xbox drive, not a USB stick. Pick your USB stick." }
    elseif ($script:Mode -eq 'usb' -and $dst.Size -lt 6e9) { $problem = "Disk $($dst.Number) is too small. The update needs a USB stick of at least 8 GB." }

    if (-not $problem -and $dst -and -not $dst.IsVirtual -and $ui.ChkTestLock.IsChecked -and ($script:Mode -in 'create', 'upgrade', 'fix', 'restore', 'wipe' -or ($t.Series -and $t.Target)) -and @($script:Disks | Where-Object { $_.IsVirtual }).Count) {
        $problem = "Test drives are connected, so only test drives can be changed. Disk $($dst.Number) is a real drive. To use it, turn off the lock on home under Test drives."
    }
    if (-not $problem) {
        if ($script:Mode -in 'upgrade', 'backup' -and $src.PartCount -eq 0) { $problem = "Disk $($src.Number) is empty, so there's nothing to copy from. Pick your original Xbox drive$(if ($src.IsVirtual) { ', or build this test drive with New drive first' })." }
        elseif ($script:Mode -in 'upgrade', 'backup' -and -not $src.IsXbox) { $problem = "Disk $($src.Number) doesn't have the five Xbox partitions. Pick your original Xbox drive." }
        elseif ($script:Mode -eq 'fix' -and $dst.PartCount -ne 5) { $problem = "Disk $($dst.Number) has $($dst.PartCount) partition(s). Fix GUIDs only works on a drive that already has the five Xbox partitions. Build it with New drive or Upgrade first." }
        elseif ($script:Mode -in 'check', 'restore' -and $dst.PartCount -eq 0) { $problem = "Disk $($dst.Number) is empty. Build it with New drive first." }
        elseif ($script:Mode -in 'fix', 'check', 'restore' -and -not $dst.IsXbox) { $warn = "Disk $($dst.Number) doesn't look like an Xbox drive." }
        if (-not $problem -and $dst -and $script:Mode -in 'create', 'fix', 'upgrade') {
            $others = @($script:Disks | Where-Object { $_.Number -ne $dst.Number -and -not ($script:Mode -eq 'upgrade' -and $src -and $_.Number -eq $src.Number) })
            if ($script:Mode -eq 'upgrade') {
                $c = $others | Where-Object { $_.DupeGuids -gt 0 -or $_.GuidClass -eq 'Temporary' } | Select-Object -First 1
                if ($c) { $problem = "Disk $($c.Number) ($($c.Model)) already has the temporary GUIDs from an earlier upgrade. Disconnect it, or finish it with Fix GUIDs, first." }
            } else {
                $c = $others | Where-Object { $_.RealGuids -gt 0 -or $_.DiskGuid -eq (Clean-Guid $layout.DiskGuid) } | Select-Object -First 1
                if ($c) {
                    $problem = "Disk $($c.Number) ($($c.Model)) is an Xbox drive with the real Xbox GUIDs. Writing the same GUIDs to a second drive while it's connected makes Windows take one of them offline. Disconnect it first."
                    if ($script:Mode -eq 'create') { $problem += ' To copy from it instead, use Upgrade, which uses temporary GUIDs.' }
                }
            }
        }
        if ($dst -and $dst.Size -gt 2.2e12 -and $t.Layout -eq 'all') { $warn = 'This drive is bigger than 2 TB. The console can only use about 1.9 TB of it for games.' }
        if ($script:Mode -eq 'usb' -and $dst -and ($dst.Size -gt 300e9 -or ($dst.Bus -ne 'USB' -and -not $dst.IsVirtual))) { $warn = "Disk $($dst.Number) looks like a hard drive rather than a USB stick. Check it's the right one: everything on it will be erased." }
        if ($t.Series -and $dst -and $src -and $dst.Size -gt $src.Size) { $warn = "Disk $($dst.Number) is bigger than the source. The copy works, but the extra space stays unused and it isn't confirmed that the console accepts a larger or different SSD." }
        if ($t.Series -and $dst -and -not $warn) { $warn = 'Only a copy of a console''s own drive works in that console. Keep the original drive and your image until the new drive has booted.' }
        if ($t.Series -and -not $dst -and $src -and $src.HasHiddenData) { $warn = "Windows can't read this drive's layout, which is normal for a Series drive. If Windows ever offers to initialise it, choose Cancel: initialising destroys data that can't be recreated." }
        if ($script:Mode -in 'create', 'upgrade', 'wipe', 'usb' -and $dst -and $dst.HasHiddenData) { $warn = "Disk $($dst.Number) has data Windows can't read. If it is an Xbox Series X|S drive, back it up with the Series X|S task first: erasing it can't be undone." }
        if ($script:Mode -eq 'create' -and $dst -and $dst.IsXbox) { $warn = "Disk $($dst.Number) is an Xbox drive. Everything on it, including games, will be erased." }
        if ($t.Layout -and $t.Layout -ne 'guid' -and $dst -and $dst.SectorSize -and $dst.SectorSize -ne 512) { $warn = "Disk $($dst.Number) uses $($dst.SectorSize)-byte sectors. Xbox One consoles expect 512-byte sectors, so this drive may not work in the console." }
    }
    $ui.WarnBox.Visibility = if ($warn) { 'Visible' } else { 'Collapsed' }
    $ui.WarnText.Text = [string]$warn
    $ui.ValidationText.Text = if ($problem) { $problem } elseif ($t.Danger) { 'You will be asked to confirm before anything is erased.' } else { '' }
    $ui.BtnRun.IsEnabled = -not $problem
}
#endregion

#region --- Help -----------------------------------------------------------------------------
# Each topic: Id, Title, Intro, Sections. A section can have H (heading), P (paragraphs),
# Steps (numbered, in order), Bullets, Tip, Warn.
$HelpTopics = @(
    @{ Id = 'start'; Title = 'Getting started'; Intro = 'This tool prepares a hard drive so an Xbox One, One S or One X can use it as its internal drive. Use it to move to a bigger drive, replace a failed one, or repair one that will not boot.'
       Sections = @(
        @{ H = 'What you need'; Bullets = @(
            'A Windows 10 or 11 PC and an administrator account.',
            'A way to connect drives: a SATA-to-USB adapter or dock, or a spare SATA port inside a desktop PC. Use an adapter with its own power supply for 3.5-inch drives.',
            'For an upgrade, both drives connected at the same time. That usually means two adapters, or one adapter plus an internal port.',
            'A new drive of at least 500 GB. A 2.5-inch drive must fit the console bay; check the height for your model.',
            'Torx screwdrivers and a plastic opening tool. Follow a teardown guide for your exact console model.',
            'If the original drive is dead: a USB stick of 8 GB or more for an Offline System Update (OSU1).') }
        @{ H = 'Pick the right task'; Bullets = @(
            'Original drive still works and you want more space: Upgrade.',
            'Original drive is dead or missing: Build a new drive, then Prepare a USB update and run it on the console.',
            'Console shows E100, E101, E102 or E106: Prepare a USB update and run Offline system update.',
            'A drive built by this tool or the original script will not boot: Fix GUIDs, then Check for errors.',
            'Only one adapter: Back up System Update to the PC, swap drives, Build a new drive, then Restore.',
            'Xbox Series X or Series S: use series x|s to back up, clone or restore the internal SSD. The other tasks are for Xbox One drives only.') }
        @{ Tip = 'New to this? Rehearse first with test drives (see Practise with test drives). Press F1 on any task page to jump to its instructions, and Esc to go back to home.' }
        @{ Warn = 'Tasks that build or wipe a drive erase it completely. Double-check the disk number before you confirm.' }
       ) }

    @{ Id = 'test'; Title = 'Practise with test drives'; Intro = 'Test drives are virtual hard disks stored as files on this PC. Windows treats them exactly like real drives, so you can try every task, and check the tool works on your PC, without touching real hardware.'
       Sections = @(
        @{ H = 'Rehearse a full upgrade'; Steps = @(
            'On home, under Test drives, select Create next to 500 GB test drive. It appears as a new disk marked Test drive.',
            'Go to new drive, select the 500 GB test drive and build it with the 500 GB standard layout. This plays the part of your original drive.',
            'Optional: copy a few files onto its System Update partition in File Explorer, so the copy has something to move.',
            'Create the 2 TB test drive.',
            'Go to upgrade. Pick the 500 GB test drive as the original and the 2 TB test drive as the new drive, then start.',
            'When it finishes, go back to home and select Disconnect next to the 500 GB test drive. This is like unplugging the original.',
            'Go to fix GUIDs, pick the 2 TB test drive and write the GUIDs.',
            'Try check and wipe on the test drives too.') }
        @{ H = 'If your real Xbox drive is connected'; P = @('Building a test drive with the real Xbox GUIDs is blocked while a real Xbox drive is connected, because Windows would take one of them offline. You have two options:') ; Bullets = @(
            'Disconnect the real drive and follow the steps above.',
            'Or use the real drive as the original: skip building the 500 GB test drive and run Upgrade from your real drive to the 2 TB test drive. Upgrade only reads from the original. Turn off "Copy games and apps" unless this PC has room for them. Disconnect the real drive before Fix GUIDs.') }
        @{ H = 'Good to know'; Bullets = @(
            'While any test drive is connected, the lock on home only lets tasks change test drives. Turn it off when you are ready to work on a real drive.',
            'Test drive files are kept in %LOCALAPPDATA%\XboxHddTool\test-drives. They start tiny and grow only as data is written.',
            'The 4 TB test drive lets you see how the tool handles drives over 2 TB.',
            'Test drives are disconnected when Windows restarts. Select Connect to bring them back.',
            'When you are done, select Delete test drive files.') }
        @{ Tip = 'If every task works on test drives, the tool works on your PC. What test drives cannot show is how a real console reacts, so still keep your original drive untouched until the new one boots.' }
       ) }

    @{ Id = 'upgrade'; Title = 'Upgrade to a bigger drive'; Intro = 'Copies your games, apps, saves on the drive and system files from the original drive to a new, larger one. It takes two passes: Upgrade, then Fix GUIDs once the original is disconnected.'
       Sections = @(
        @{ H = 'Before you start'; Steps = @(
            'Turn off the console fully: hold the power button for 10 seconds, then unplug it.',
            'Open the console and remove the original drive from its caddy.',
            'Connect the original drive and the new drive to the PC.',
            'Open this tool. Both drives should appear on the upgrade page. Select Refresh drives if one is missing.') }
        @{ H = 'Run the upgrade'; Steps = @(
            'Go to upgrade.',
            'Under Original Xbox drive, select the drive marked "Xbox One drive". The tool picks it for you if it is the only one.',
            'Under New drive, select the drive you want to build. It will be erased.',
            'Choose a layout. For drives up to 2 TB, pick the largest standard layout that fits. For bigger drives, pick "Use the whole drive" identified as 2 TB.',
            'Leave "Copy games and apps" on to keep everything installed, or turn it off to copy only system files and redownload games later.',
            'Select Erase and copy, type the disk number and confirm.',
            'Wait. Copying a full 1 TB drive over USB 3 typically takes a few hours. Keep the PC awake.') }
        @{ H = 'Finish with Fix GUIDs'; Steps = @(
            'When the run screen says All done, close the tool and safely disconnect the original drive.',
            'Open the tool again and go to fix GUIDs.',
            'Select the new drive. It is marked "temporary GUIDs. Needs Fix GUIDs."',
            'Keep the suggested identity and select Write GUIDs.',
            'Install the new drive in the console and turn it on.') }
        @{ H = 'Why two passes?'; P = @('The console recognises its drive by fixed GUIDs. If two connected drives share those GUIDs, Windows takes one offline. So the new drive gets temporary GUIDs while both are connected, and the real ones after the original is gone.') }
        @{ Tip = 'On the first boot the console may turn off after a few seconds. Turn it on again. It can then sit on a black screen for several minutes while it sets up. This is normal.' }
       ) }

    @{ Id = 'create'; Title = 'Build a new drive'; Intro = 'Creates a factory-style 500 GB, 1 TB or 2 TB Xbox drive with no files on it. Use this when the original drive has failed or you do not have it.'
       Sections = @(
        @{ H = 'Build the drive'; Steps = @(
            'Connect the new drive to the PC.',
            'Go to new drive and select the drive. It will be erased.',
            'Choose the largest standard layout that fits. The console can reset and reformat standard layouts by itself.',
            'If you have a System Update backup of your own console (made with Back up, or by the original script), set System files to From a backup and choose that folder. Otherwise leave it on None.',
            'Select Erase and build, type the disk number and confirm.') }
        @{ H = 'Install the system files'; P = @('A freshly built drive has no system software. The console installs it from a USB stick. When the build finishes, select Prepare a USB update next and the tool makes the stick for you (see Prepare a USB update). Then:') ; Steps = @(
            'Install the new drive in the console and plug in the USB stick.',
            'Open the Startup Troubleshooter: hold Pair and Eject, then press Power. On consoles without an Eject button, hold only Pair. Keep holding for 10 to 15 seconds until you hear a second power-up tone.',
            'Choose Offline system update and follow the prompts. The console restarts and can show a black screen for several minutes.') }
        @{ H = 'Making the USB stick by hand'; P = @('If you prefer to do it yourself:') ; Steps = @(
            'On a PC, download the Offline System Update file OSU1 from the Xbox support website.',
            'Format a USB stick of 8 GB or more as NTFS.',
            'Unzip the download and copy the $SystemUpdate folder itself (not just its contents) to the root of the USB stick.',
            'Then continue with the console steps above.') }
        @{ Tip = 'On first boot the console may stop at the Troubleshoot screen with an E100, E101, E102 or E106 error. That is normal for a new drive: choose Offline system update there with the USB stick plugged in.' }
       ) }

    @{ Id = 'usb'; Title = 'Prepare a USB update'; Intro = 'Makes a USB stick with the official Offline System Update (OSU1), which the console uses to install its system software on a new drive or to repair one.'
       Sections = @(
        @{ H = 'Steps'; Steps = @(
            'Plug in a USB stick of 8 GB or more. Everything on it will be erased.',
            'Go to usb update and select the stick.',
            'Select Download OSU1 from Xbox, download the update, then select Browse and choose the zip. You do not need to extract it.',
            'Select Erase and prepare stick and confirm.',
            'The tool formats the stick as NTFS, copies $SystemUpdate to its root and checks every file against the download.',
            'Eject the stick safely and plug it into the console.',
            'Open the Startup Troubleshooter (hold Pair and Eject, then press Power; consoles without Eject: hold Pair only) and choose Offline system update.') }
        @{ Tip = 'If the Offline system update option is greyed out, the console cannot read the stick. Prepare it again, or try another stick.' }
        @{ P = @('Original Xbox One consoles on a very old system version may need OSU2 or OSU3 before OSU1. The Xbox download page explains which file you need.') }
       ) }

    @{ Id = 'series'; Title = 'Xbox Series X|S drives'; Intro = 'Series X and Series S consoles keep their internal SSD tied to the console, and start up from a hidden area on it. A full copy of a console''s own drive boots that console. A blank SSD, or a drive from another console, does not. This task makes and restores those full copies.'
       Sections = @(
        @{ H = 'What is known'; Bullets = @(
            'A sector-by-sector clone of a console''s own SSD has booted that console in public tests.',
            'A drive from another Series X does not boot, and a Series X drive does not work as a Series S internal drive.',
            'Standard M.2 2230 SSDs may not be accepted (error E109). The original drives are a WD SN530 variant. A drive of the same model is the safest replacement.',
            'Whether a larger drive is accepted is not confirmed. If it is, the extra space stays unused.',
            'There is no public way to recreate a dead drive''s console-specific data. A backup made while the drive still works is what makes a repair possible later.') }
        @{ H = 'Back up first'; Steps = @(
            'Open the console following a teardown guide for your model, and remove the internal SSD.',
            'Connect it to the PC with an M.2 NVMe USB enclosure that accepts 2230 drives, or an M.2 slot with a 2230 adapter.',
            'If Windows offers to initialise the disk, choose Cancel. Initialising destroys data that cannot be recreated.',
            'Go to series x|s, choose Back up to an image, select the drive, and choose where to save the image. It needs as much free space as the drive''s size.',
            'Start. The tool takes the drive offline in Windows so nothing can write to it, reads every sector, then checks the whole image with SHA-256.',
            'Keep the .img file together with its .json and .sha256 files. Copy them to a second place too.') }
        @{ H = 'Clone or restore to a replacement'; Steps = @(
            'Connect the replacement SSD, ideally the same model and size as the original.',
            'To copy directly, choose Clone to another drive and pick the original and the replacement. To use a saved image, choose Restore an image.',
            'Confirm. The replacement is erased, written sector by sector and checked against the source.',
            'The replacement is left offline in Windows, so Windows cannot change it. Unplug it and install it in the same console.') }
        @{ H = 'Rehearse first with test drives'; Steps = @(
            'On home, under Test drives, create the 8 GB test drive and the 500 GB test drive.',
            'In Windows Disk Management, initialise the 8 GB test drive, create a volume on it and copy a few files to it, so it has data like a real drive.',
            'Back up the 8 GB test drive to an image. Check the log ends with the SHA-256 verification.',
            'Clone the 8 GB test drive to the 500 GB test drive, then restore the image to it as well. Both must finish with a verified match.',
            'When you are done, delete the image file and select Delete test drive files on home.') }
        @{ H = 'Salvaging a failing drive'; P = @('If parts of the drive cannot be read, the tool retries that area one sector at a time, fills only the sectors that still fail with zeros, and lists them in the log and the .json file. Everything readable is kept. If the unreadable sectors fall in the system area the copy may not boot, but it is the best copy that can be made. Make it before the drive gets worse.') }
        @{ Warn = 'This is experimental and has not yet been tried with a real Series X|S SSD. Rehearse on test drives first, and never erase or reuse the original drive until a copy has booted in the console.' }
       ) }

    @{ Id = 'fix'; Title = 'Fix GUIDs'; Intro = 'Writes the real Xbox disk and partition GUIDs onto a drive without touching its files. Run it after Upgrade, or on any Xbox drive that the console does not recognise.'
       Sections = @(
        @{ H = 'Steps'; Steps = @(
            'Disconnect your original Xbox drive if it is still connected.',
            'Go to fix GUIDs and select the drive.',
            'Check the identity. The tool suggests the one matching the drive''s User Content size. Keep it unless you know otherwise.',
            'Select Write GUIDs and confirm.') }
        @{ H = 'Which identity should I choose?'; P = @('Pick the identity the drive was built with: 500 GB, 1 TB or 2 TB. Drives built with "Use the whole drive" can use any of the three, but keep the one you chose when you built it. The tile marked "Matches this drive" is the safe choice.') }
        @{ Warn = 'The tool refuses to run while another connected drive already has the same Xbox GUID. Disconnect that drive and select Refresh drives.' }
       ) }

    @{ Id = 'backup'; Title = 'Back up and restore'; Intro = 'Copies Xbox partitions to a folder on the PC and back. This is how you upgrade with only one adapter, or keep a spare copy of the system files.'
       Sections = @(
        @{ H = 'Back up'; Steps = @(
            'Connect the Xbox drive and go to back up.',
            'Select the drive.',
            'Choose System Update only (a few GB, all the console needs to boot) or All partitions (includes games, can be hundreds of GB).',
            'Choose a folder with enough free space and select Start backup.') }
        @{ H = 'Restore'; Steps = @(
            'Connect the drive you want to restore to. It must already have an Xbox layout, so build it first if needed.',
            'Go to restore and select the drive.',
            'Choose the folder you backed up to. It contains folders like System_Update.',
            'Choose what to restore, select Restore files, type the disk number and confirm.') }
        @{ H = 'Upgrading with one adapter'; Steps = @(
            'Back up System Update (or All partitions) from the original drive.',
            'Disconnect the original drive and connect the new one.',
            'Build a new drive on it. You can turn on the backup-folder option to restore System Update in the same run.',
            'If you backed up all partitions, run Restore with All partitions selected.') }
        @{ Tip = 'Backups use the same folder names as the original create_xbox_drive.bat, so backups made with either tool work in both.' }
       ) }

    @{ Id = 'check'; Title = 'Check for errors'; Intro = 'Runs chkdsk on each Xbox partition and repairs file system errors. Try this when games will not launch, installs fail, or the console asks to reset the drive.'
       Sections = @(
        @{ H = 'Steps'; Steps = @(
            'Connect the drive and go to check.',
            'Select the drive and select Start check.',
            'Wait for every partition to finish. The log shows what chkdsk found.') }
        @{ P = @('Checking a large User Content partition can take a long time. Stop waits for the current partition to finish before it stops.') }
       ) }

    @{ Id = 'wipe'; Title = 'Wipe a drive'; Intro = 'Removes every partition and GUID and leaves an empty disk.'
       Sections = @(
        @{ H = 'When to use it'; Bullets = @(
            'To start over after a failed or interrupted build.',
            'To reuse an old Xbox drive in a PC. After wiping, open Disk Management and create a new volume.') }
        @{ H = 'Steps'; Steps = @(
            'Go to wipe and select the drive.',
            'Select Wipe drive, type the disk number and confirm.') }
        @{ Warn = 'Wiping cannot be undone. Everything on the drive, including games and saves stored on it, is lost.' }
       ) }

    @{ Id = 'trouble'; Title = 'Troubleshooting'; Intro = 'Common problems and how to fix them.'
       Sections = @(
        @{ H = 'A drive does not appear'; Bullets = @(
            'Select Refresh drives after connecting it.',
            '3.5-inch drives need an adapter with its own power supply.',
            'Try a different USB port or cable. Some cheap adapters do not report the full drive size.',
            'Check Disk Management. If the drive shows as Offline, right-click it and choose Online.') }
        @{ H = 'Windows did not detect the partitions'; P = @('Windows sometimes takes a while to notice new partitions. Unplug the drive, plug it back in, then run Fix GUIDs. If it still fails, Wipe the drive and build it again.') }
        @{ H = 'A drive shows as protected'; P = @('Drives that hold Windows, or drive C:, cannot be selected. This keeps you from erasing your PC by mistake.') }
        @{ H = 'Could not assign a drive letter'; P = @('The tool needs up to ten free drive letters during an upgrade. Disconnect other USB drives or card readers and try again.') }
        @{ H = 'Copy finished with warnings'; P = @('Robocopy could not copy some files, usually because of bad sectors on the original drive. Open the log to see which files. Games can be redownloaded. If System Update files are listed, use OSU1 on the console.') }
        @{ H = 'Console turns off or shows a black screen'; P = @('On the first boot with a new drive the console may turn off by itself. Turn it on again. A black screen for up to 10 minutes is normal while it builds temporary files. If it never reaches the dashboard, run Fix GUIDs and then OSU1.') }
        @{ H = 'Drives over 2 TB'; P = @('The console uses at most about 1.9 TB of an internal drive for games and apps, however big the drive is. The extra space is left unused. External USB drives for games do not have this limit.') }
        @{ H = 'The drive list changed'; P = @('Before every write the tool checks that it is still talking to the drive you picked. If a drive was unplugged or Windows renumbered the disks, the task stops before writing anything. Select Refresh drives and pick the drive again.') }
        @{ H = 'The partition table does not match'; P = @('After writing, the tool reads the partition table back and compares every offset, size, GUID and name. If anything differs it stops before formatting. Unplug and reconnect the drive and run the task again. If it keeps happening, try another adapter or port, because some USB adapters handle large drives badly.') }
        @{ H = 'Where are the logs?'; P = @('Every run writes a log to %LOCALAPPDATA%\XboxHddTool\logs. Use the Open logs tile on home, or Open log file on the run screen. Include the log when asking for help on a forum.') }
       ) }
)
$HelpForMode = @{ usb = 'usb'; series = 'series'; upgrade = 'upgrade'; create = 'create'; fix = 'fix'; backup = 'backup'; restore = 'backup'; check = 'check'; wipe = 'wipe' }

function New-Text([string]$text, [double]$size = 15, [string]$color = '#D6D9DC', [string]$font = $null) {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = $text; $t.FontSize = $size; $t.Foreground = Brush $color; $t.TextWrapping = 'Wrap'; $t.LineHeight = $size * 1.5
    if ($font) { $t.FontFamily = $Window.FindResource($font) }
    return $t
}

function New-Callout([string]$text, [string]$glyph, [string]$bg, [string]$fg, [string]$iconColor) {
    $b = New-Object System.Windows.Controls.Border
    $b.Background = Brush $bg; $b.Padding = '16,14'; $b.Margin = '0,6,0,22'
    $dp = New-Object System.Windows.Controls.DockPanel
    $i = New-Text $glyph 16 $iconColor 'Icons'; $i.Margin = '0,3,12,0'
    [System.Windows.Controls.DockPanel]::SetDock($i, 'Left')
    [void]$dp.Children.Add($i); [void]$dp.Children.Add((New-Text $text 14.5 $fg))
    $b.Child = $dp
    return $b
}

function Show-HelpTopic([string]$id) {
    $topic = $HelpTopics | Where-Object { $_.Id -eq $id } | Select-Object -First 1
    if (-not $topic) { return }
    $c = $ui.HelpContent
    $c.Children.Clear()
    $title = New-Text $topic.Title 44 '#FFFFFF' 'Display'; $title.LineHeight = [double]::NaN; $title.Margin = '0,0,0,8'
    [void]$c.Children.Add($title)
    $intro = New-Text $topic.Intro 16.5 '#B7BCC1'; $intro.Margin = '0,0,0,30'
    [void]$c.Children.Add($intro)

    foreach ($sec in $topic.Sections) {
        if ($sec.H) {
            $h = New-Text $sec.H 22 '#FFFFFF' 'Display'; $h.LineHeight = [double]::NaN; $h.Margin = '0,4,0,12'
            [void]$c.Children.Add($h)
        }
        foreach ($para in @($sec.P)) {
            if ($para) { $t = New-Text $para; $t.Margin = '0,0,0,16'; [void]$c.Children.Add($t) }
        }
        if ($sec.Steps) {
            $n = 1
            $list = New-Object System.Windows.Controls.StackPanel; $list.Margin = '0,0,0,22'
            foreach ($step in $sec.Steps) {
                $row = New-Object System.Windows.Controls.DockPanel; $row.Margin = '0,0,0,12'
                $num = New-Object System.Windows.Controls.Border
                $num.Width = 28; $num.Height = 28; $num.Background = Brush '#107C10'; $num.Margin = '0,0,14,0'; $num.VerticalAlignment = 'Top'
                $nt = New-Text "$n" 13.5 '#FFFFFF' 'DisplaySemi'; $nt.HorizontalAlignment = 'Center'; $nt.VerticalAlignment = 'Center'; $nt.LineHeight = [double]::NaN
                $num.Child = $nt
                [System.Windows.Controls.DockPanel]::SetDock($num, 'Left')
                $st = New-Text $step; $st.Margin = '0,3,0,0'
                [void]$row.Children.Add($num); [void]$row.Children.Add($st)
                [void]$list.Children.Add($row)
                $n++
            }
            [void]$c.Children.Add($list)
        }
        if ($sec.Bullets) {
            $list = New-Object System.Windows.Controls.StackPanel; $list.Margin = '0,0,0,22'
            foreach ($bl in $sec.Bullets) {
                $row = New-Object System.Windows.Controls.DockPanel; $row.Margin = '0,0,0,10'
                $dot = New-Object System.Windows.Controls.Border
                $dot.Width = 6; $dot.Height = 6; $dot.Background = Brush '#3FB337'; $dot.Margin = '4,10,16,0'; $dot.VerticalAlignment = 'Top'
                [System.Windows.Controls.DockPanel]::SetDock($dot, 'Left')
                [void]$row.Children.Add($dot); [void]$row.Children.Add((New-Text $bl))
                [void]$list.Children.Add($row)
            }
            [void]$c.Children.Add($list)
        }
        if ($sec.Tip) { [void]$c.Children.Add((New-Callout $sec.Tip ([string][char]0xE82F) '#1E3320' '#D3EBD1' '#3FB337')) }
        if ($sec.Warn) { [void]$c.Children.Add((New-Callout $sec.Warn ([string][char]0xE7BA) '#3A2A12' '#F1D9A8' '#E8B339')) }
    }
    $ui.HelpScroll.ScrollToTop()
}

function Show-Help([string]$id = 'start') {
    $script:Mode = 'help'
    $ui.HomeView.Visibility = 'Collapsed'; $ui.TaskView.Visibility = 'Collapsed'; $ui.HelpView.Visibility = 'Visible'
    $item = $ui.HelpTopics.Items | Where-Object { $_.Tag -eq $id } | Select-Object -First 1
    if ($ui.HelpTopics.SelectedItem -eq $item) { Show-HelpTopic $id } else { $ui.HelpTopics.SelectedItem = $item }
}

function Open-HelpFor([string]$id) {
    $script:PendingHelp = $id
    if ($ui.NavHelp.IsChecked) { Show-Help $id } else { $ui.NavHelp.IsChecked = $true }
}

foreach ($topic in $HelpTopics) {
    $li = New-Object System.Windows.Controls.ListBoxItem
    $li.Content = $topic.Title; $li.Tag = $topic.Id; $li.Style = $Window.FindResource('HelpTopicItem')
    [void]$ui.HelpTopics.Items.Add($li)
}
$ui.HelpTopics.Add_SelectionChanged({ if ($ui.HelpTopics.SelectedItem) { Show-HelpTopic $ui.HelpTopics.SelectedItem.Tag } })
$script:PendingHelp = 'start'
#endregion

#region --- Confirm dialog -----------------------------------------------------------------
function Show-Confirm([string]$title, [string]$body, [string]$okText, [string]$typeWord, [bool]$danger, [string]$warnText) {
    $d = Load-Xaml $ConfirmXaml
    $w = $d.Window; $c = $d.UI
    $w.Owner = $Window
    $c.CTitle.Text = $title; $c.CBody.Text = $body; $c.COk.Content = $okText
    if (-not $danger) { $c.Strip.Background = Brush '#107C10'; $c.COk.Background = Brush '#107C10' }
    if ($warnText) { $c.CWarnText.Text = $warnText; $c.CWarn.Visibility = 'Visible' }
    if ($typeWord) {
        $c.CTypeLabel.Text = "Type  $typeWord  to confirm"
        $c.COk.IsEnabled = $false
        $c.CInput.Add_TextChanged({ $c.COk.IsEnabled = ($c.CInput.Text.Trim() -eq $typeWord) }.GetNewClosure())
    } else { $c.CTypeRow.Visibility = 'Collapsed' }
    $state = @{ OK = $false }
    $c.COk.Add_Click({ $state.OK = $true; $w.Close() }.GetNewClosure())
    $c.CCancel.Add_Click({ $w.Close() }.GetNewClosure())
    $w.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $w.Close() } }.GetNewClosure())
    $w.Add_ContentRendered({ if ($typeWord) { [void]$c.CInput.Focus() } else { [void]$c.CCancel.Focus() } }.GetNewClosure())
    [void]$w.ShowDialog()
    return $state.OK
}

function Get-DiskUsage([int]$n) {
    $used = [double]0
    foreach ($p in @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue)) {
        try { $v = $p | Get-Volume -ErrorAction Stop; if ($v.Size) { $used += [double]($v.Size - $v.SizeRemaining) } } catch { }
    }
    return $used
}

# Asks harder the more there is to lose: real Xbox drives need a typed phrase, not just a number
function Confirm-Erase($item, [string]$title, [string]$body, [string]$okText) {
    $phrase = "$($item.Number)"; $warn = $null
    if (-not $item.IsVirtual) {
        $used = Get-DiskUsage $item.Number
        if ($item.IsXbox) {
            $phrase = 'ERASE MY XBOX DRIVE'
            $warn = if ($used -gt 2GB) { "This is a real Xbox drive with $(Format-Size $used) on it: the console's system files and any games, apps and saves stored on it. This can't be undone." }
                    else { "This is a real Xbox drive. It looks nearly empty ($(Format-Size $used) used), but check it isn't your console's drive." }
        } elseif ($item.HasHiddenData) {
            $phrase = "ERASE DISK $($item.Number)"
            $warn = "Windows can't read this drive's layout, but it contains data. If it is an Xbox Series X|S drive, its data can't be recreated once erased."
        } elseif ($used -gt 1GB) {
            $phrase = "ERASE DISK $($item.Number)"
            $warn = "This drive holds $(Format-Size $used) of files."
        }
    }
    return Show-Confirm $title $body $okText $phrase $true $warn
}
#endregion

#region --- Running jobs -------------------------------------------------------------------
$script:Job = $null
$script:Sync = $null
$script:RunTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:RunTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:Stopwatch = $null
$script:LastStepsVersion = -1

function Start-Job2([hashtable]$plan, [string]$title, [string]$subtitle) {
    $logPath = Join-Path $LogDir ('xbox-hdd-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
    $sync = [hashtable]::Synchronized(@{
        Log = New-Object System.Collections.Concurrent.ConcurrentQueue[string]
        LogPath = $logPath; Gdisk = $GdiskPath; Version = $AppVersion
        Status = 'Starting'; Detail = ''; Percent = 0.0
        Steps = @(); StepState = @(); StepsVersion = 0
        Cancel = $false; Finished = $false; Result = $null; ResultText = ''; NextSteps = ''
        Proc = $null
    })
    $script:Sync = $sync
    $script:RunPlan = $plan
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    # param() has to be the very first statement, so it goes before the shared code
    [void]$ps.AddScript("param(`$plan)`n`$ErrorActionPreference = 'Stop'`n" + $SharedCode + "`n" + $WorkerCode).AddArgument($plan)
    $script:Job = @{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }

    $ui.RunTitle.Text = $title
    $ui.RunSubtitle.Text = $subtitle
    $ui.RunPercent.Text = '0%'; $ui.RunBar.Width = 0
    $ui.RunStatus.Text = 'Starting'; $ui.RunDetail.Text = ''
    $ui.LogBox.Clear(); $ui.StepList.ItemsSource = $null
    $ui.ResultBox.Visibility = 'Collapsed'
    $ui.BtnDone.Visibility = 'Collapsed'; $ui.BtnNextUsb.Visibility = 'Collapsed'; $ui.BtnCancel.Visibility = 'Visible'; $ui.BtnCancel.IsEnabled = $true; $ui.BtnCancel.Content = 'Stop'
    $ui.RunView.Visibility = 'Visible'
    $script:Stopwatch = [Diagnostics.Stopwatch]::StartNew()
    $script:LastStepsVersion = -1
    $script:RunTimer.Start()
}

$script:RunTimer.Add_Tick({
    $s = $script:Sync
    if (-not $s) { return }
    $sb = New-Object System.Text.StringBuilder
    $line = $null
    while ($s.Log.TryDequeue([ref]$line)) { [void]$sb.AppendLine($line) }
    if ($sb.Length) { $ui.LogBox.AppendText($sb.ToString()); $ui.LogBox.ScrollToEnd() }

    $pct = [math]::Floor([double]$s.Percent)
    $ui.RunPercent.Text = "$pct%"
    $track = $ui.RunBar.Parent.ActualWidth
    $ui.RunBar.Width = [math]::Max([double]0, [double]($track * $pct / 100))
    $ui.RunStatus.Text = $s.Status
    $ui.RunDetail.Text = $s.Detail
    $e = $script:Stopwatch.Elapsed
    $ui.RunElapsed.Text = 'Elapsed {0}:{1:00}:{2:00}' -f [int]$e.TotalHours, $e.Minutes, $e.Seconds

    if ($s.StepsVersion -ne $script:LastStepsVersion) {
        $script:LastStepsVersion = $s.StepsVersion
        $rows = @()
        for ($i = 0; $i -lt $s.Steps.Count; $i++) {
            $st = $s.StepState[$i]
            $glyph, $col, $tcol = switch ($st) {
                'done'    { [string][char]0xE73E, '#3FB337', '#C9CDD1' }
                'running' { [string][char]0xE768, '#FFFFFF', '#FFFFFF' }
                'failed'  { [string][char]0xE711, '#E5484D', '#F2B8BA' }
                default   { [string][char]0xEA3A, '#55595E', '#6F757B' }
            }
            $rows += [pscustomobject]@{ Name = $s.Steps[$i]; Glyph = $glyph; Color = (Brush $col); TextColor = (Brush $tcol) }
        }
        $ui.StepList.ItemsSource = $rows
    }

    if ($s.Finished) {
        $script:RunTimer.Stop()
        $script:Stopwatch.Stop()
        try { $script:Job.PS.EndInvoke($script:Job.Handle) } catch { $ui.LogBox.AppendText("Worker stopped: $($_.Exception.Message)`r`n") }
        $streamErrors = @($script:Job.PS.Streams.Error)
        if ($streamErrors.Count) {
            $extra = ($streamErrors | ForEach-Object { "         FAIL  $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))" }) -join "`r`n"
            $ui.LogBox.AppendText("`r`nErrors reported by PowerShell:`r`n$extra`r`n")
            try { Add-Content -LiteralPath $s.LogPath -Value "Errors reported by PowerShell:`r`n$extra" } catch { }
            if ($s.Result -eq 'ok') { $s.Result = 'warn' }
        }
        if (-not $s.Result) { $s.Result = 'error'; $s.ResultText = 'The task stopped unexpectedly. See the log for details.' }
        try { $script:Job.PS.Dispose(); $script:Job.RS.Close() } catch { }
        $script:Job = $null
        $ui.BtnCancel.Visibility = 'Collapsed'; $ui.BtnDone.Visibility = 'Visible'
        $offerUsb = $script:RunPlan.Mode -eq 'create' -and -not $script:RunPlan.RestoreFolder -and $s.Result -in 'ok', 'warn'
        $ui.BtnNextUsb.Visibility = if ($offerUsb) { 'Visible' } else { 'Collapsed' }
        if ($offerUsb) { $ui.BtnDone.Style = $Window.FindResource('Ghost') } else { $ui.BtnDone.Style = $Window.FindResource('Primary') }
        $ui.ResultBox.Visibility = 'Visible'
        switch ($s.Result) {
            'ok'     { $ui.ResultBox.Background = Brush '#1E3320'; $ui.ResultIcon.Text = [string][char]0xE73E; $ui.ResultIcon.Foreground = Brush '#3FB337'; $ui.ResultTitle.Text = 'All done'; $ui.ResultText.Text = $s.NextSteps; $ui.RunStatus.Text = 'Finished' }
            'warn'   { $ui.ResultBox.Background = Brush '#3A2A12'; $ui.ResultIcon.Text = [string][char]0xE7BA; $ui.ResultIcon.Foreground = Brush '#E8B339'; $ui.ResultTitle.Text = 'Finished with warnings'; $ui.ResultText.Text = "Check the log for details. $($s.NextSteps)"; $ui.RunStatus.Text = 'Finished' }
            'cancel' { $ui.ResultBox.Background = Brush '#2A2D31'; $ui.ResultIcon.Text = [string][char]0xE711; $ui.ResultIcon.Foreground = Brush '#C9CDD1'; $ui.ResultTitle.Text = 'Stopped'; $ui.ResultText.Text = 'The drive may be partly built. Run the task again from the start before using it.'; $ui.RunStatus.Text = 'Stopped' }
            default  { $ui.ResultBox.Background = Brush '#3A1F21'; $ui.ResultIcon.Text = [string][char]0xEA39; $ui.ResultIcon.Foreground = Brush '#E5484D'; $ui.ResultTitle.Text = "That didn't work"; $ui.ResultText.Text = $s.ResultText; $ui.RunStatus.Text = 'Stopped with an error' }
        }
        $ui.RunDetail.Text = ''
        [System.Media.SystemSounds]::Asterisk.Play()
    }
})

$ui.BtnCancel.Add_Click({
    if (-not $script:Sync) { return }
    $script:Sync.Cancel = $true
    $ui.BtnCancel.IsEnabled = $false
    $ui.BtnCancel.Content = 'Stopping after this step'
    $p = $script:Sync.Proc
    if ($p) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }   # only copy jobs are killable
})
$ui.BtnDone.Add_Click({ $ui.RunView.Visibility = 'Collapsed'; $script:Sync = $null; Refresh-Drives })
$ui.BtnNextUsb.Add_Click({
    $ui.RunView.Visibility = 'Collapsed'; $script:Sync = $null
    Refresh-Drives
    if ($ui.NavUsb.IsChecked) { Show-Task 'usb' } else { $ui.NavUsb.IsChecked = $true }
})
$ui.BtnCopyLog.Add_Click({ if ($ui.LogBox.Text) { [System.Windows.Clipboard]::SetText($ui.LogBox.Text) } })
$ui.BtnOpenLog.Add_Click({ if ($script:Sync -and (Test-Path -LiteralPath $script:Sync.LogPath)) { Start-Process notepad.exe $script:Sync.LogPath } else { Start-Process explorer.exe $LogDir } })

function Get-Ident($item) {
    return @{ Path = $item.Path; UniqueId = $item.UniqueId; Number = [int]$item.Number; Size = [uint64]$item.Size; Name = "Disk $($item.Number), $($item.Model)" }
}

$ui.BtnRun.Add_Click({
    $mode = $script:Mode; $t = $Tasks[$mode]
    $src = $ui.ListSource.SelectedItem; $dst = $ui.ListTarget.SelectedItem
    $layout = Get-SelectedLayout
    $plan = @{ Mode = $mode }
    if ($src) { $plan.Source = $src.Number; $plan.SourceIdent = Get-Ident $src }
    if ($dst) { $plan.Target = $dst.Number; $plan.TargetIdent = Get-Ident $dst }
    $dName = if ($dst) { "Disk $($dst.Number) ($($dst.Model), $($dst.SizeText))" } else { '' }
    if ($dst -and -not $dst.IsVirtual -and $mode -in 'create', 'upgrade', 'wipe', 'restore', 'fix') { $plan.TargetIsReal = $true }

    switch ($mode) {
        { $_ -in 'upgrade', 'create' } {
            $plan.DiskGuid = $layout.DiskGuid
            $plan.UserMB = Get-UserMB $layout $dst.Size
            $plan.LayoutName = if ($layout.Auto) { "Whole drive as $($layout.Class)" } else { $layout.Title }
            $plan.IncludeUser = [bool]$ui.ChkUser.IsChecked
            if ($mode -eq 'create' -and $ui.SysBackup.IsChecked) { $plan.RestoreFolder = $ui.TxtFolder.Text.Trim() }
            $body = "Everything on $dName will be permanently erased and replaced with an Xbox One layout."
            if ($mode -eq 'upgrade') { $body += " Disk $($src.Number) ($($src.Model)) is only read from." }
            if (-not (Confirm-Erase $dst "Erase disk $($dst.Number)?" $body 'Erase and continue')) { return }
            $title = if ($mode -eq 'upgrade') { 'Upgrading your drive' } else { 'Building your drive' }
            Start-Job2 $plan $title "Disk $($dst.Number), $($dst.Model). Keep both drives connected and don't put the PC to sleep."
        }
        'fix' {
            $plan.DiskGuid = $layout.DiskGuid
            if (-not (Show-Confirm 'Write Xbox GUIDs?' "The disk and partition GUIDs on $dName will be changed to the real Xbox values ($($layout.Title)). Files are kept. Make sure your original Xbox drive is disconnected." 'Write GUIDs' $null $false)) { return }
            Start-Job2 $plan 'Fixing GUIDs' $dName
        }
        'backup' {
            $plan.Scope = if ($ui.ScopeAll.IsChecked) { 'all' } else { 'update' }
            $plan.Folder = $ui.TxtFolder.Text.Trim()
            Start-Job2 $plan 'Backing up' "Disk $($src.Number) to $($plan.Folder)"
        }
        'restore' {
            $plan.Scope = if ($ui.ScopeAll.IsChecked) { 'all' } else { 'update' }
            $plan.Folder = $ui.TxtFolder.Text.Trim()
            if (-not (Confirm-Erase $dst 'Replace files on this drive?' "Files on the selected partitions of $dName will be replaced with the contents of $($plan.Folder)." 'Restore files')) { return }
            Start-Job2 $plan 'Restoring' $dName
        }
        'check' {
            if (-not (Show-Confirm 'Check and repair?' "chkdsk will scan each Xbox partition on $dName and fix any errors it finds. The partitions are briefly dismounted." 'Start check' $null $false)) { return }
            Start-Job2 $plan 'Checking for errors' $dName
        }
        'series' {
            $plan.SeriesMode = Get-SeriesMode
            if ($plan.SeriesMode -eq 'restore') { $plan.Remove('Source'); $plan.Remove('SourceIdent') }
            if ($plan.SeriesMode -eq 'backup') { $plan.Remove('Target'); $plan.Remove('TargetIdent') }
            if ($plan.SeriesMode -ne 'clone') { $plan.ImagePath = $ui.TxtFolder.Text.Trim() }
            switch ($plan.SeriesMode) {
                'backup' {
                    Start-Job2 $plan 'Backing up the Series drive' "Disk $($src.Number), $($src.Model), to $($plan.ImagePath)"
                }
                'clone' {
                    if (-not (Confirm-Erase $dst "Erase disk $($dst.Number)?" "Everything on $dName will be replaced with an exact copy of disk $($src.Number) ($($src.Model))." 'Erase and clone')) { return }
                    Start-Job2 $plan 'Cloning the Series drive' "Disk $($src.Number) to disk $($dst.Number)"
                }
                'restore' {
                    if (-not (Confirm-Erase $dst "Erase disk $($dst.Number)?" "Everything on $dName will be replaced with the contents of $([IO.Path]::GetFileName($plan.ImagePath))." 'Erase and restore')) { return }
                    Start-Job2 $plan 'Restoring the Series drive' "$([IO.Path]::GetFileName($plan.ImagePath)) to disk $($dst.Number)"
                }
            }
        }
        'usb' {
            $plan.OsuPath = $ui.TxtFolder.Text.Trim()
            if (-not (Confirm-Erase $dst "Erase disk $($dst.Number)?" "Everything on $dName will be erased, and the stick will be formatted as NTFS with the Xbox offline update on it." 'Erase and prepare')) { return }
            Start-Job2 $plan 'Preparing a USB update' $dName
        }
        'wipe' {
            if (-not (Confirm-Erase $dst "Wipe disk $($dst.Number)?" "Every partition on $dName will be removed. This can't be undone." 'Wipe drive')) { return }
            Start-Job2 $plan 'Wiping drive' $dName
        }
    }
})

$Window.Add_Closing({
    param($s, $e)
    if ($script:Job) {
        $r = [Windows.MessageBox]::Show('A task is still running. Closing now can leave the drive half-built. Close anyway?', 'Xbox One HDD Tool', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true; return }
        $script:Sync.Cancel = $true
        try { if ($script:Sync.Proc) { $script:Sync.Proc.Kill() } } catch { }
    }
})
#endregion

#region --- Test drives (virtual disks) -----------------------------------------------------
$TestDir = Join-Path $env:LOCALAPPDATA 'XboxHddTool\test-drives'
# Sizes match typical retail drives so layouts fit exactly as they would on real hardware
$TestDefs = @(
    [pscustomobject]@{ Key = 't500'; File = 'xbox-test-500gb.vhdx'; Label = '500 GB test drive'; MB = 476940 }
    [pscustomobject]@{ Key = 't2tb'; File = 'xbox-test-2tb.vhdx';   Label = '2 TB test drive';   MB = 1907729 }
    [pscustomobject]@{ Key = 't4tb'; File = 'xbox-test-4tb.vhdx';   Label = '4 TB test drive';   MB = 3815447 }
    [pscustomobject]@{ Key = 't8gb'; File = 'xbox-test-8gb.vhdx';   Label = '8 GB test drive (Series practice)'; MB = 8192 }
)

function Get-TestState($def) {
    $path = Join-Path $TestDir $def.File
    $st = [pscustomobject]@{ Path = $path; Exists = (Test-Path -LiteralPath $path); Attached = $false; Number = $null }
    if ($st.Exists) {
        try {
            $img = Get-DiskImage -ImagePath $path -ErrorAction Stop
            $st.Attached = [bool]$img.Attached
            if ($st.Attached) { $st.Number = ($img | Get-Disk -ErrorAction SilentlyContinue).Number }
        } catch { }
    }
    return $st
}

function Refresh-TestList {
    $rows = foreach ($def in $TestDefs) {
        $st = Get-TestState $def
        if (-not $st.Exists) { $state = 'Not created'; $action = 'Create' }
        elseif ($st.Attached) { $state = "Connected as Disk $($st.Number)"; $action = 'Disconnect' }
        else { $state = 'Disconnected'; $action = 'Connect' }
        [pscustomobject]@{ Key = $def.Key; Label = $def.Label; State = $state; Action = $action }
    }
    $ui.TestList.ItemsSource = @($rows)
}

function Invoke-TestAction([string]$key) {
    if ($script:Job) { return }
    $def = $TestDefs | Where-Object { $_.Key -eq $key } | Select-Object -First 1
    $st = Get-TestState $def
    $Window.Cursor = [System.Windows.Input.Cursors]::Wait
    try {
        if (-not $st.Exists) {
            New-Item -ItemType Directory -Path $TestDir -Force | Out-Null
            $dp = Join-Path $env:TEMP 'xbox-hdd-vdisk.txt'
            Set-Content -LiteralPath $dp -Encoding ASCII -Value @("create vdisk file=`"$($st.Path)`" maximum=$($def.MB) type=expandable", 'attach vdisk')
            $out = & "$env:SystemRoot\System32\diskpart.exe" /s $dp 2>&1 | Out-String
            Remove-Item -LiteralPath $dp -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $st.Path)) { throw "diskpart couldn't create the test drive.`n`n$out" }
            Start-Sleep -Seconds 1
            if (-not (Get-TestState $def).Attached) { Mount-DiskImage -ImagePath $st.Path | Out-Null }
        } elseif ($st.Attached) {
            Dismount-DiskImage -ImagePath $st.Path | Out-Null
        } else {
            Mount-DiskImage -ImagePath $st.Path | Out-Null
        }
        Start-Sleep -Milliseconds 800
    } catch {
        [Windows.MessageBox]::Show($_.Exception.Message, 'Test drives', 'OK', 'Warning') | Out-Null
    } finally { $Window.Cursor = $null }
    Refresh-TestList
    Refresh-Drives
}

$ui.TestList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, [System.Windows.RoutedEventHandler]{
    param($sender, $e)
    $b = $e.OriginalSource
    if ($b -is [System.Windows.Controls.Button] -and $b.Tag) { Invoke-TestAction ([string]$b.Tag) }
})

$ui.ChkTestLock.Add_Click({ Update-Task })
$ui.BtnDeleteTests.Add_Click({
    if ($script:Job) { return }
    $existing = @($TestDefs | Where-Object { Test-Path -LiteralPath (Join-Path $TestDir $_.File) })
    if (-not $existing) { return }
    if (-not (Show-Confirm 'Delete test drives?' "The test drive files in $TestDir will be disconnected and deleted. Real drives aren't affected." 'Delete files' $null $true)) { return }
    foreach ($def in $existing) {
        $st = Get-TestState $def
        try { if ($st.Attached) { Dismount-DiskImage -ImagePath $st.Path | Out-Null }; Remove-Item -LiteralPath $st.Path -Force } catch { }
    }
    Refresh-TestList
    Refresh-Drives
})
#endregion

#region --- Wiring -------------------------------------------------------------------------
$navMap = @{ NavHome = 'home'; NavUpgrade = 'upgrade'; NavCreate = 'create'; NavFix = 'fix'; NavBackup = 'backup'; NavRestore = 'restore'; NavCheck = 'check'; NavWipe = 'wipe'; NavUsb = 'usb'; NavSeries = 'series' }
foreach ($k in $navMap.Keys) {
    $ui[$k].Add_Checked({ $m = $navMap[$this.Name]; if ($m -eq 'home') { Show-Home } else { Show-Task $m } })
}
$ui.NavHelp.Add_Checked({ $id = $script:PendingHelp; $script:PendingHelp = 'start'; Show-Help $id })
$ui.BtnHomeHelp.Add_Click({ Open-HelpFor 'start' })
$ui.BtnTaskHelp.Add_Click({ Open-HelpFor $HelpForMode[$script:Mode] })
$tileMap = @{ TileSeries = 'NavSeries'; TileUsb = 'NavUsb'; TileUpgrade = 'NavUpgrade'; TileCreate = 'NavCreate'; TileFix = 'NavFix'; TileBackup = 'NavBackup'; TileRestore = 'NavRestore'; TileCheck = 'NavCheck'; TileWipe = 'NavWipe' }
foreach ($k in $tileMap.Keys) {
    $ui[$k].Add_Click({ $ui[$tileMap[$this.Name]].IsChecked = $true })
}
$ui.BtnOpenLogs.Add_Click({ Start-Process explorer.exe $LogDir })

# Let the page scroll when the mouse wheel is over a drive list
$wheel = {
    param($sender, $e)
    if ($e.Handled) { return }
    $e.Handled = $true
    $a = New-Object System.Windows.Input.MouseWheelEventArgs $e.MouseDevice, $e.Timestamp, $e.Delta
    $a.RoutedEvent = [System.Windows.UIElement]::MouseWheelEvent
    $a.Source = $sender
    $sender.Parent.RaiseEvent($a)
}
$ui.ListSource.Add_PreviewMouseWheel($wheel)
$ui.ListTarget.Add_PreviewMouseWheel($wheel)

$ui.ListSource.Add_SelectionChanged({ if (-not $script:Suppress) { Update-Task } })
$ui.ListTarget.Add_SelectionChanged({ if (-not $script:Suppress) { Build-Layouts; Update-Task } })
$ui.BtnRefresh1.Add_Click({ Refresh-Drives; Build-Layouts; Update-Task })
$ui.BtnRefresh2.Add_Click({ Refresh-Drives; Build-Layouts; Update-Task })
$ui.ScopeUpdate.Add_Checked({ Update-Task })
$ui.ScopeAll.Add_Checked({ Update-Task })
$ui.ChkUser.Add_Click({ Update-Task })
$ui.SysNone.Add_Checked({ Update-Task })
foreach ($rb in 'SerBackup', 'SerClone', 'SerRestore') { $ui[$rb].Add_Checked({ Update-Task }) }
$ui.SysBackup.Add_Checked({ Update-Task })
$ui.BtnGetOsu.Add_Click({ Start-Process 'https://www.xbox.com/xboxone/osu1' })
$ui.TxtFolder.Add_TextChanged({ $script:FolderByKind[$script:FolderKind] = $ui.TxtFolder.Text; Update-Task })
$ui.BtnBrowse.Add_Click({
    if ($script:Mode -eq 'series') {
        if ((Get-SeriesMode) -eq 'backup') {
            $fd = New-Object System.Windows.Forms.SaveFileDialog
            $fd.Title = 'Save the drive image as'
            $fd.OverwritePrompt = $true
        } else {
            $fd = New-Object System.Windows.Forms.OpenFileDialog
            $fd.Title = 'Choose a drive image'
        }
        $fd.Filter = 'Disk image (*.img)|*.img|All files (*.*)|*.*'
        if ($ui.TxtFolder.Text) { try { $fd.InitialDirectory = Split-Path $ui.TxtFolder.Text; $fd.FileName = Split-Path $ui.TxtFolder.Text -Leaf } catch { } }
        if ($fd.ShowDialog() -eq 'OK') { $ui.TxtFolder.Text = $fd.FileName }
        return
    }
    if ($script:Mode -eq 'usb') {
        $fd = New-Object System.Windows.Forms.OpenFileDialog
        $fd.Title = 'Choose the OSU1 zip, or any file inside the extracted $SystemUpdate folder'
        $fd.Filter = 'OSU1 download (*.zip)|*.zip|All files (*.*)|*.*'
        $fd.InitialDirectory = Join-Path $env:USERPROFILE 'Downloads'
        if ($fd.ShowDialog() -eq 'OK') {
            $ui.TxtFolder.Text = if ($fd.FileName -match '\.zip$') { $fd.FileName } else { Split-Path $fd.FileName }
        }
        return
    }
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Choose a folder'
    $dlg.ShowNewFolderButton = $true
    if (Test-Path -LiteralPath $ui.TxtFolder.Text) { $dlg.SelectedPath = $ui.TxtFolder.Text }
    if ($dlg.ShowDialog() -eq 'OK') { $ui.TxtFolder.Text = $dlg.SelectedPath }
})

# Keyboard: F1 opens help for the current page
$Window.Add_KeyDown({
    param($s, $e)
    if ($ui.RunView.Visibility -eq 'Visible') { return }
    if ($e.Key -eq 'Escape') { $ui.NavHome.IsChecked = $true }
    elseif ($e.Key -eq 'F1') {
        $id = if ($HelpForMode.ContainsKey($script:Mode)) { $HelpForMode[$script:Mode] } else { 'start' }
        Open-HelpFor $id
    }
})

$Window.Add_ContentRendered({
    Trace-Startup 'Window shown'
    try { Refresh-TestList } catch { Trace-Startup "Test drive list failed: $($_.Exception.Message)" }
    Refresh-Drives
    Trace-Startup "Ready, $(@($script:Disks).Count) drive(s) listed"
})
$Window.Add_Closed({ try { Remove-Item -LiteralPath $PidFile -ErrorAction SilentlyContinue; $script:AppMutex.ReleaseMutex() } catch { } })
[void]$Window.ShowDialog()
#endregion
