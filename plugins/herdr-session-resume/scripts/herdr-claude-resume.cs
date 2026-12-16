// Windows SessionStart/UserPromptSubmit hook for Claude Code.
// Reads the UTF-8 hook JSON, finds the claude.exe above it, and writes a signed
// OSC 7577 report to claude.exe's console (CONOUT$). Every failure exits 0.
//
// Build with the .NET Framework 4.x compiler (Windows 10/11):
//   %WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /optimize+ /platform:anycpu \
//     /out:herdr-claude-resume.exe herdr-claude-resume.cs

using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

static class Program
{
    static readonly Dictionary<string, int> Spec = new Dictionary<string, int>
    {
        { "--dangerously-skip-permissions", 0 },
        { "--allow-dangerously-skip-permissions", 0 },
        { "--permission-mode", 1 },
        { "--model", 1 },
        { "--effort", 1 },
        { "--fallback-model", 1 },
        { "--agent", 1 },
        { "--add-dir", 1 },
        { "--chrome", 0 },
        { "--no-chrome", 0 },
        { "--ide", 0 },
        { "--settings", 1 },
        { "--mcp-config", 1 },
        { "--strict-mcp-config", 0 },
        { "--verbose", 0 }
    };

    static int Main()
    {
        try { Run(); } catch { }
        return 0;
    }

    static void Run()
    {
        string token = Environment.GetEnvironmentVariable("OSC7577_TOKEN");
        if (string.IsNullOrEmpty(token)) return;

        string raw = ReadStdinUtf8();
        if (raw.Length == 0) return;

        var root = Json.Parse(raw) as Dictionary<string, object>;
        if (root == null || root.ContainsKey("agent_id")) return;

        string sid = GetString(root, "session_id");
        if (string.IsNullOrEmpty(sid) || !ValidSessionId(sid)) return;

        string ev = GetString(root, "hook_event_name") ?? "";
        string cwd = GetString(root, "cwd") ?? "";
        if (cwd.Length == 0 || !Path.IsPathRooted(cwd) || !Directory.Exists(cwd))
            cwd = Environment.CurrentDirectory;
        string transcript = GetString(root, "transcript_path") ?? "";

        uint owner = FindOwner(GetCurrentProcessId());
        if (owner == 0) return;

        string bin = GetProcessPath(owner);
        if (string.IsNullOrEmpty(bin)) bin = "claude";

        var outArgs = new List<string>();
        outArgs.Add(bin);

        string cmdline = GetProcessCommandLine(owner);
        if (!string.IsNullOrEmpty(cmdline)) AddKeptFlags(cmdline, outArgs);

        // A brand-new session has no transcript until its first prompt, and
        // claude --resume cannot open it; report plain claude until then.
        bool resume = true;
        if (ev == "SessionStart")
        {
            if (transcript.Length == 0 || !File.Exists(transcript)) resume = false;
            else if (new FileInfo(transcript).Length == 0) resume = false;
        }
        if (resume)
        {
            outArgs.Add("--resume");
            outArgs.Add(sid);
        }

        var argvEncoded = new StringBuilder();
        for (int i = 0; i < outArgs.Count; i++)
        {
            if (i > 0) argvEncoded.Append(',');
            argvEncoded.Append(B64(outArgs[i]));
        }
        long time = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
        string body = "pid=" + owner + ":time=" + time + ":argv=" + argvEncoded + ":cwd=" + B64(cwd);
        string mac = Sha256Hex(Encoding.UTF8.GetBytes(body + ":" + token));
        string msg = "\u001b]7577;" + body + ":mac=" + mac + "\u001b\\";
        if (!WriteToConsoleOf(owner, msg)) return;

        Label(sid);
    }

    // Small managed SHA-256; System.Security.Cryptography adds ~350 ms to startup/exit.
    static string Sha256Hex(byte[] data)
    {
        uint[] k = {
            0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
            0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
            0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
            0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
            0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
            0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
            0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
            0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
        };
        uint h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
        uint h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
        int padLen = ((data.Length + 9 + 63) / 64) * 64;
        byte[] buf = new byte[padLen];
        Array.Copy(data, buf, data.Length);
        buf[data.Length] = 0x80;
        long bits = (long)data.Length * 8;
        for (int i = 0; i < 8; i++) buf[padLen - 1 - i] = (byte)(bits >> (8 * i));
        uint[] w = new uint[64];
        for (int off = 0; off < padLen; off += 64)
        {
            for (int i = 0; i < 16; i++)
                w[i] = ((uint)buf[off + i * 4] << 24) | ((uint)buf[off + i * 4 + 1] << 16) |
                       ((uint)buf[off + i * 4 + 2] << 8) | buf[off + i * 4 + 3];
            for (int i = 16; i < 64; i++)
            {
                uint s0 = Rotr(w[i - 15], 7) ^ Rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
                uint s1 = Rotr(w[i - 2], 17) ^ Rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
                w[i] = w[i - 16] + s0 + w[i - 7] + s1;
            }
            uint a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
            for (int i = 0; i < 64; i++)
            {
                uint S1 = Rotr(e, 6) ^ Rotr(e, 11) ^ Rotr(e, 25);
                uint ch = (e & f) ^ (~e & g);
                uint t1 = h + S1 + ch + k[i] + w[i];
                uint S0 = Rotr(a, 2) ^ Rotr(a, 13) ^ Rotr(a, 22);
                uint maj = (a & b) ^ (a & c) ^ (b & c);
                uint t2 = S0 + maj;
                h = g; g = f; f = e; e = d + t1;
                d = c; c = b; b = a; a = t1 + t2;
            }
            h0 += a; h1 += b; h2 += c; h3 += d; h4 += e; h5 += f; h6 += g; h7 += h;
        }
        var sb = new StringBuilder(64);
        foreach (uint v in new uint[] { h0, h1, h2, h3, h4, h5, h6, h7 })
            sb.Append(v.ToString("x8"));
        return sb.ToString();
    }

    static uint Rotr(uint x, int n)
    {
        return (x >> n) | (x << (32 - n));
    }

    static string ReadStdinUtf8()
    {
        if (Console.IsInputRedirected == false) return "";
        using (var stdin = Console.OpenStandardInput())
        using (var buf = new MemoryStream())
        {
            stdin.CopyTo(buf);
            string text = Encoding.UTF8.GetString(buf.ToArray());
            if (text.Length > 0 && text[0] == '\uFEFF') text = text.Substring(1);
            return text;
        }
    }

    static string GetString(Dictionary<string, object> obj, string key)
    {
        object v;
        if (!obj.TryGetValue(key, out v)) return null;
        return v as string;
    }

    static bool ValidSessionId(string sid)
    {
        foreach (char c in sid)
        {
            bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') ||
                      (c >= 'A' && c <= 'F') || c == '-';
            if (!ok) return false;
        }
        return sid.Length > 0;
    }

    static string B64(string s)
    {
        return Convert.ToBase64String(Encoding.UTF8.GetBytes(s));
    }

    static void AddKeptFlags(string commandLine, List<string> outArgs)
    {
        string[] parts = SplitCommandLine(commandLine);
        for (int i = 1; i < parts.Length; i++)
        {
            string arg = parts[i];
            string name = arg;
            bool inlineForm = false;
            int eq = arg.IndexOf('=');
            if (eq > 0)
            {
                name = arg.Substring(0, eq);
                inlineForm = true;
            }
            int arity;
            if (!Spec.TryGetValue(name, out arity)) continue;
            if (arity == 0)
            {
                outArgs.Add(arg);
            }
            else if (inlineForm)
            {
                outArgs.Add(arg);
            }
            else if (i + 1 < parts.Length)
            {
                outArgs.Add(arg);
                i++;
                outArgs.Add(parts[i]);
            }
        }
    }

    // ---- Process tree and command line ----

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32W
    {
        public uint dwSize, cntUsage, th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID, cntThreads, th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern bool Process32FirstW(IntPtr snap, ref PROCESSENTRY32W e);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern bool Process32NextW(IntPtr snap, ref PROCESSENTRY32W e);

    static uint FindOwner(uint self)
    {
        var parent = new Dictionary<uint, uint>();
        var name = new Dictionary<uint, string>();
        IntPtr snap = CreateToolhelp32Snapshot(2 /* TH32CS_SNAPPROCESS */, 0);
        if (snap == new IntPtr(-1)) return 0;
        try
        {
            var e = new PROCESSENTRY32W();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
            for (bool ok = Process32FirstW(snap, ref e); ok; ok = Process32NextW(snap, ref e))
            {
                parent[e.th32ProcessID] = e.th32ParentProcessID;
                name[e.th32ProcessID] = e.szExeFile;
            }
        }
        finally { CloseHandle(snap); }

        uint pid = self;
        for (int i = 0; i < 16; i++)
        {
            uint pp;
            if (!parent.TryGetValue(pid, out pp) || pp == 0) return 0;
            pid = pp;
            string n;
            if (!name.TryGetValue(pid, out n)) return 0;
            if (string.Equals(n, "claude.exe", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(n, "claude", StringComparison.OrdinalIgnoreCase))
                return pid;
            if (string.Equals(n, "node.exe", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(n, "node", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(n, "bun.exe", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(n, "bun", StringComparison.OrdinalIgnoreCase))
            {
                string cmd = GetProcessCommandLine(pid);
                if (!string.IsNullOrEmpty(cmd) &&
                    cmd.IndexOf("claude", StringComparison.OrdinalIgnoreCase) >= 0)
                    return pid;
            }
        }
        return 0;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_BASIC_INFORMATION
    {
        public IntPtr ExitStatus;
        public IntPtr PebBaseAddress;
        public IntPtr AffinityMask;
        public IntPtr BasePriority;
        public UIntPtr UniqueProcessId;
        public IntPtr InheritedFromUniqueProcessId;
    }

    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr h, int cls,
        out PROCESS_BASIC_INFORMATION info, int len, out int retLen);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
    [DllImport("kernel32.dll")]
    static extern bool IsWow64Process(IntPtr h, out bool wow);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);

    // Read the target's command line from its PEB; WMI costs hundreds of ms.
    static string GetProcessCommandLine(uint pid)
    {
        IntPtr h = OpenProcess(0x0410 /* QUERY_INFORMATION|VM_READ */, false, pid);
        if (h == IntPtr.Zero)
            h = OpenProcess(0x1000 /* QUERY_LIMITED_INFORMATION */, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            PROCESS_BASIC_INFORMATION pbi;
            int retLen;
            if (NtQueryInformationProcess(h, 0, out pbi, Marshal.SizeOf(typeof(PROCESS_BASIC_INFORMATION)), out retLen) != 0)
                return null;
            if (pbi.PebBaseAddress == IntPtr.Zero) return null;

            bool target32 = IntPtr.Size == 4;
            if (IntPtr.Size == 8)
            {
                bool wow;
                if (IsWow64Process(h, out wow) && wow) target32 = true;
            }
            ulong peb = (ulong)pbi.PebBaseAddress.ToInt64();
            ulong parms;
            if (!ReadPointer(h, peb + (target32 ? 0x10UL : 0x20UL), target32, out parms)) return null;
            if (parms == 0) return null;

            byte[] us = new byte[target32 ? 8 : 16];
            if (!ReadBytes(h, parms + (target32 ? 0x40UL : 0x70UL), us)) return null;
            int len = BitConverter.ToUInt16(us, 0);
            ulong buffer = target32 ? (ulong)BitConverter.ToUInt32(us, 4) : BitConverter.ToUInt64(us, 8);
            if (len == 0 || buffer == 0) return null;
            byte[] chars = new byte[len];
            if (!ReadBytes(h, buffer, chars)) return null;
            return Encoding.Unicode.GetString(chars);
        }
        finally { CloseHandle(h); }
    }

    static bool ReadPointer(IntPtr h, ulong addr, bool target32, out ulong value)
    {
        byte[] buf = new byte[target32 ? 4 : 8];
        value = 0;
        if (!ReadBytes(h, addr, buf)) return false;
        value = target32 ? (ulong)BitConverter.ToUInt32(buf, 0) : BitConverter.ToUInt64(buf, 0);
        return true;
    }

    static bool ReadBytes(IntPtr h, ulong addr, byte[] buf)
    {
        IntPtr read;
        if (!ReadProcessMemory(h, new IntPtr((long)addr), buf, (IntPtr)buf.Length, out read))
            return false;
        return read.ToInt64() == buf.Length;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool QueryFullProcessImageNameW(IntPtr h, uint flags, StringBuilder name, ref uint size);

    static string GetProcessPath(uint pid)
    {
        IntPtr h = OpenProcess(0x1000 /* QUERY_LIMITED_INFORMATION */, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            var sb = new StringBuilder(32768);
            uint size = (uint)sb.Capacity;
            if (QueryFullProcessImageNameW(h, 0, sb, ref size)) return sb.ToString();
            return null;
        }
        finally { CloseHandle(h); }
    }

    [DllImport("shell32.dll", SetLastError = true)]
    static extern IntPtr CommandLineToArgvW([MarshalAs(UnmanagedType.LPWStr)] string commandLine, out int argc);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr h);

    static string[] SplitCommandLine(string commandLine)
    {
        int argc;
        IntPtr ptr = CommandLineToArgvW(commandLine, out argc);
        if (ptr == IntPtr.Zero) return new string[0];
        try
        {
            var args = new string[argc];
            for (int i = 0; i < argc; i++)
            {
                IntPtr p = Marshal.ReadIntPtr(ptr, i * IntPtr.Size);
                args[i] = Marshal.PtrToStringUni(p);
            }
            return args;
        }
        finally { LocalFree(ptr); }
    }

    // ---- Console output ----

    [DllImport("kernel32.dll")]
    static extern bool FreeConsole();
    [DllImport("kernel32.dll")]
    static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll")]
    static extern bool GetConsoleMode(IntPtr h, out uint mode);
    [DllImport("kernel32.dll")]
    static extern bool SetConsoleMode(IntPtr h, uint mode);
    [DllImport("kernel32.dll")]
    static extern bool WriteFile(IntPtr h, byte[] buf, uint len, out uint written, IntPtr overlapped);

    static bool WriteToConsoleOf(uint pid, string text)
    {
        FreeConsole();
        if (!AttachConsole(pid)) return false;
        IntPtr h = CreateFileW("CONOUT$", 0xC0000000 /* read|write */, 3 /* share read|write */,
            IntPtr.Zero, 3 /* OPEN_EXISTING */, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) { FreeConsole(); return false; }
        try
        {
            uint mode;
            bool haveMode = GetConsoleMode(h, out mode);
            // ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING lets ConPTY pass the OSC through.
            if (haveMode) SetConsoleMode(h, mode | 0x1 | 0x4);
            byte[] bytes = Encoding.ASCII.GetBytes(text);
            uint written;
            bool ok = WriteFile(h, bytes, (uint)bytes.Length, out written, IntPtr.Zero) && written == bytes.Length;
            if (haveMode) SetConsoleMode(h, mode);
            return ok;
        }
        finally
        {
            CloseHandle(h);
            FreeConsole();
        }
    }

    [DllImport("kernel32.dll")]
    static extern uint GetCurrentProcessId();

    [StructLayout(LayoutKind.Sequential)]
    struct SECURITY_ATTRIBUTES
    {
        public int nLength;
        public IntPtr lpSecurityDescriptor;
        public bool bInheritHandle;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFO
    {
        public int cb;
        public IntPtr lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION
    {
        public IntPtr hProcess, hThread;
        public uint dwProcessId, dwThreadId;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string app, StringBuilder cmdLine, IntPtr procAttr, IntPtr threadAttr,
        bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true, EntryPoint = "CreateFileW")]
    static extern IntPtr CreateFileInheritW(string name, uint access, uint share, ref SECURITY_ATTRIBUTES sa,
        uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint SearchPathW(string path, string fileName, string extension, uint bufLen,
        StringBuilder buffer, out IntPtr filePart);
    [DllImport("kernel32.dll")]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll")]
    static extern bool TerminateProcess(IntPtr h, uint code);

    // Spawn hc label without System.Diagnostics (loading System.dll costs ~350 ms).
    static void Label(string sid)
    {
        string term = Environment.GetEnvironmentVariable("HC_TERMINAL_ID");
        if (string.IsNullOrEmpty(term) || term.IndexOf('"') >= 0) return;
        string hc = FindHc();
        if (hc == null) return;
        IntPtr nul = IntPtr.Zero;
        try
        {
            var sa = new SECURITY_ATTRIBUTES();
            sa.nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES));
            sa.bInheritHandle = true;
            nul = CreateFileInheritW("NUL", 0xC0000000, 3, ref sa, 3, 0, IntPtr.Zero);
            if (nul == new IntPtr(-1)) return;
            var si = new STARTUPINFO();
            si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            si.dwFlags = 0x100 /* STARTF_USESTDHANDLES */;
            si.hStdInput = nul;
            si.hStdOutput = nul;
            si.hStdError = nul;
            string cmd = "\"" + hc + "\" label \"" + term + "\" \"claude.session=" + sid + "\"";
            var cmdBuf = new StringBuilder(cmd, cmd.Length + 1);
            PROCESS_INFORMATION pi;
            if (!CreateProcessW(hc, cmdBuf, IntPtr.Zero, IntPtr.Zero, true, 0x08000000 /* CREATE_NO_WINDOW */,
                IntPtr.Zero, null, ref si, out pi)) return;
            try
            {
                if (WaitForSingleObject(pi.hProcess, 2000) == 0x102 /* WAIT_TIMEOUT */)
                    TerminateProcess(pi.hProcess, 1);
            }
            finally
            {
                CloseHandle(pi.hThread);
                CloseHandle(pi.hProcess);
            }
        }
        catch { }
        finally
        {
            if (nul != IntPtr.Zero && nul != new IntPtr(-1)) CloseHandle(nul);
        }
    }

    static string FindHc()
    {
        var sb = new StringBuilder(1024);
        IntPtr part;
        uint n = SearchPathW(null, "hc", ".exe", (uint)sb.Capacity, sb, out part);
        return n > 0 && n < sb.Capacity ? sb.ToString() : null;
    }

    // ---- Minimal JSON parser ----

    sealed class Json
    {
        readonly string s;
        int i;

        Json(string text) { s = text; }

        public static object Parse(string text)
        {
            var p = new Json(text);
            p.SkipWs();
            object v = p.Value();
            p.SkipWs();
            if (p.i != p.s.Length) throw new FormatException("trailing data");
            return v;
        }

        void SkipWs()
        {
            while (i < s.Length && (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || s[i] == '\n')) i++;
        }

        object Value()
        {
            SkipWs();
            if (i >= s.Length) throw new FormatException("eof");
            char c = s[i];
            if (c == '{') return Object();
            if (c == '[') return Array();
            if (c == '"') return String();
            if (c == 't') { Expect("true"); return true; }
            if (c == 'f') { Expect("false"); return false; }
            if (c == 'n') { Expect("null"); return null; }
            return Number();
        }

        Dictionary<string, object> Object()
        {
            var obj = new Dictionary<string, object>();
            i++; // {
            SkipWs();
            if (i < s.Length && s[i] == '}') { i++; return obj; }
            while (true)
            {
                SkipWs();
                string key = String();
                SkipWs();
                if (i >= s.Length || s[i] != ':') throw new FormatException("colon");
                i++;
                obj[key] = Value();
                SkipWs();
                if (i >= s.Length) throw new FormatException("object");
                if (s[i] == ',') { i++; continue; }
                if (s[i] == '}') { i++; return obj; }
                throw new FormatException("object");
            }
        }

        List<object> Array()
        {
            var list = new List<object>();
            i++; // [
            SkipWs();
            if (i < s.Length && s[i] == ']') { i++; return list; }
            while (true)
            {
                list.Add(Value());
                SkipWs();
                if (i >= s.Length) throw new FormatException("array");
                if (s[i] == ',') { i++; continue; }
                if (s[i] == ']') { i++; return list; }
                throw new FormatException("array");
            }
        }

        string String()
        {
            if (i >= s.Length || s[i] != '"') throw new FormatException("quote");
            i++;
            var sb = new StringBuilder();
            while (true)
            {
                if (i >= s.Length) throw new FormatException("string");
                char c = s[i++];
                if (c == '"') return sb.ToString();
                if (c != '\\') { sb.Append(c); continue; }
                if (i >= s.Length) throw new FormatException("escape");
                char e = s[i++];
                switch (e)
                {
                    case '"': sb.Append('"'); break;
                    case '\\': sb.Append('\\'); break;
                    case '/': sb.Append('/'); break;
                    case 'b': sb.Append('\b'); break;
                    case 'f': sb.Append('\f'); break;
                    case 'n': sb.Append('\n'); break;
                    case 'r': sb.Append('\r'); break;
                    case 't': sb.Append('\t'); break;
                    case 'u':
                        if (i + 4 > s.Length) throw new FormatException("unicode");
                        sb.Append((char)ushort.Parse(s.Substring(i, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture));
                        i += 4;
                        break;
                    default: throw new FormatException("escape");
                }
            }
        }

        void Expect(string lit)
        {
            if (i + lit.Length > s.Length || s.Substring(i, lit.Length) != lit) throw new FormatException(lit);
            i += lit.Length;
        }

        object Number()
        {
            int start = i;
            while (i < s.Length && "+-0123456789.eE".IndexOf(s[i]) >= 0) i++;
            if (i == start) throw new FormatException("value");
            return double.Parse(s.Substring(start, i - start), CultureInfo.InvariantCulture);
        }
    }
}
