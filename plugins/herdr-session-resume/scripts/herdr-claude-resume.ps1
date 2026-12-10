# SessionStart/UserPromptSubmit hook for native Windows Claude Code.
# The sh hook hands control here under Git Bash. A hook has no console, so the
# report goes to claude.exe's own console (CONOUT$) after AttachConsole.
#
# Protocol: ESC ] 7577 ; pid=P:time=T:argv=B64,...:cwd=B64:mac=HEX ESC \
# mac = SHA-256(body + ":" + token); time is within 60 s.

$ErrorActionPreference = 'Stop'
try {
  $token = $env:OSC7577_TOKEN
  if (-not $token) { exit 0 }

  $raw = [Console]::In.ReadToEnd()
  $hook = $raw | ConvertFrom-Json
  if ($hook.PSObject.Properties['agent_id']) { exit 0 }

  $sid = [string]$hook.session_id
  if ($sid -notmatch '^[0-9A-Fa-f-]+$') { exit 0 }

  $event = [string]$hook.hook_event_name
  $transcript = [string]$hook.transcript_path
  $cwd = [string]$hook.cwd
  if (-not $cwd -or -not [IO.Path]::IsPathRooted($cwd) -or -not (Test-Path -LiteralPath $cwd -PathType Container)) {
    $cwd = (Get-Location).ProviderPath
  }

  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class HerdrClaudeResume {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32W {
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
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);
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
    [DllImport("shell32.dll", SetLastError = true)]
    static extern IntPtr CommandLineToArgvW([MarshalAs(UnmanagedType.LPWStr)] string commandLine, out int argc);
    [DllImport("kernel32.dll")]
    static extern IntPtr LocalFree(IntPtr h);

    // The nearest claude.exe above this process, or 0.
    public static uint FindOwner(uint self) {
        var parent = new Dictionary<uint, uint>();
        var name = new Dictionary<uint, string>();
        IntPtr snap = CreateToolhelp32Snapshot(2 /* TH32CS_SNAPPROCESS */, 0);
        if (snap == new IntPtr(-1)) return 0;
        try {
            var e = new PROCESSENTRY32W();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32W));
            for (bool ok = Process32FirstW(snap, ref e); ok; ok = Process32NextW(snap, ref e)) {
                parent[e.th32ProcessID] = e.th32ParentProcessID;
                name[e.th32ProcessID] = e.szExeFile;
            }
        } finally { CloseHandle(snap); }
        uint pid = self;
        for (int i = 0; i < 16 && parent.ContainsKey(pid); i++) {
            pid = parent[pid];
            string n;
            if (pid == 0 || !name.TryGetValue(pid, out n)) return 0;
            if (string.Equals(n, "claude.exe", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(n, "claude", StringComparison.OrdinalIgnoreCase)) return pid;
        }
        return 0;
    }

    // The exact argv Windows gave the process; quote and backslash rules differ
    // from a shell split, so use the same parser Windows uses.
    public static string[] SplitCommandLine(string commandLine) {
        int argc;
        IntPtr ptr = CommandLineToArgvW(commandLine, out argc);
        if (ptr == IntPtr.Zero) return new string[0];
        try {
            var args = new string[argc];
            for (int i = 0; i < argc; i++) {
                IntPtr p = Marshal.ReadIntPtr(ptr, i * IntPtr.Size);
                args[i] = Marshal.PtrToStringUni(p);
            }
            return args;
        } finally { LocalFree(ptr); }
    }

    // Writes text to the console of process pid as output. ENABLE_VIRTUAL_TERMINAL
    // _PROCESSING lets ConPTY pass the OSC through instead of printing it.
    public static bool WriteToConsoleOf(uint pid, string text) {
        FreeConsole();
        if (!AttachConsole(pid)) return false;
        IntPtr h = CreateFileW("CONOUT$", 0xC0000000 /* read|write */, 3 /* share */, IntPtr.Zero, 3 /* OPEN_EXISTING */, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) { FreeConsole(); return false; }
        try {
            uint mode;
            bool haveMode = GetConsoleMode(h, out mode);
            if (haveMode) SetConsoleMode(h, mode | 0x1 /* PROCESSED_OUTPUT */ | 0x4 /* VIRTUAL_TERMINAL_PROCESSING */);
            byte[] bytes = Encoding.ASCII.GetBytes(text);
            uint written;
            bool ok = WriteFile(h, bytes, (uint)bytes.Length, out written, IntPtr.Zero) && written == bytes.Length;
            if (haveMode) SetConsoleMode(h, mode);
            return ok;
        } finally { CloseHandle(h); FreeConsole(); }
    }
}
'@

  $owner = [HerdrClaudeResume]::FindOwner([uint32]$PID)
  if ($owner -eq 0) { exit 0 }

  $bin = (Get-Process -Id $owner -ErrorAction SilentlyContinue).Path
  if (-not $bin) { $bin = 'claude' }

  $outArgs = New-Object System.Collections.Generic.List[string]
  $outArgs.Add($bin)

  # Keep only launch flags that matter on resume. A prompt, an old session id,
  # and -r/--resume/--continue are dropped.
  $spec = @{
    '--dangerously-skip-permissions' = 0
    '--allow-dangerously-skip-permissions' = 0
    '--permission-mode' = 1
    '--model' = 1
    '--effort' = 1
    '--fallback-model' = 1
    '--agent' = 1
    '--add-dir' = 1
    '--chrome' = 0
    '--no-chrome' = 0
    '--ide' = 0
    '--settings' = 1
    '--mcp-config' = 1
    '--strict-mcp-config' = 0
    '--verbose' = 0
  }
  $cmdline = $null
  try {
    $cmdline = (Get-CimInstance Win32_Process -Filter "ProcessId=$owner" -ErrorAction Stop).CommandLine
  } catch {}
  if ($cmdline) {
    $parts = [HerdrClaudeResume]::SplitCommandLine($cmdline)
    for ($i = 1; $i -lt $parts.Length; $i++) {
      $arg = $parts[$i]
      $name = $arg
      $inlineForm = $false
      $eq = $arg.IndexOf('=')
      if ($eq -gt 0) { $name = $arg.Substring(0, $eq); $inlineForm = $true }
      if (-not $spec.ContainsKey($name)) { continue }
      if ($spec[$name] -eq 0) {
        $outArgs.Add($arg)
      } elseif ($inlineForm) {
        $outArgs.Add($arg)
      } elseif ($i + 1 -lt $parts.Length) {
        $outArgs.Add($arg)
        $i++
        $outArgs.Add($parts[$i])
      }
    }
  }

  # A brand-new session has no transcript until its first prompt, and
  # claude --resume cannot open it. Report plain claude now; the next prompt
  # updates the record to --resume <id>.
  $resume = $true
  if ($event -eq 'SessionStart') {
    if (-not $transcript -or -not (Test-Path -LiteralPath $transcript -PathType Leaf) -or (Get-Item -LiteralPath $transcript).Length -eq 0) {
      $resume = $false
    }
  }
  if ($resume) {
    $outArgs.Add('--resume')
    $outArgs.Add($sid)
  }

  function B64([string]$s) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
  $encoded = ($outArgs | ForEach-Object { B64 $_ }) -join ','
  $time = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $body = "pid=${owner}:time=${time}:argv=${encoded}:cwd=$(B64 $cwd)"
  $sha = [Security.Cryptography.SHA256]::Create()
  $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("${body}:$token"))
  $mac = -join ($hash | ForEach-Object { $_.ToString('x2') })

  $esc = [char]27
  [void][HerdrClaudeResume]::WriteToConsoleOf($owner, "$esc]7577;${body}:mac=$mac$esc\")

  if ($env:HC_TERMINAL_ID -and (Get-Command hc -ErrorAction SilentlyContinue)) {
    & hc label $env:HC_TERMINAL_ID "claude.session=$sid" *> $null
  }
} catch {}
exit 0
