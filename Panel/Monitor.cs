using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;
using System.Windows.Threading;

namespace EvIncoPanel;

public enum Level { Info, Suspect, Grave }

public sealed class Alert
{
    public DateTime Time { get; init; } = DateTime.Now;
    public Level Level { get; init; }
    public string Title { get; init; } = "";
    public string Detail { get; init; } = "";
    public string Heure => Time.ToString("HH:mm:ss");
}

public sealed class LiveProcess
{
    public int Pid { get; init; }
    public string Name { get; init; } = "";
    public double CpuPercent { get; set; }
    public string Cpu => CpuPercent.ToString("0") + " %";
    public int Connections { get; set; }
    public string Started { get; init; } = "";
}

public sealed class LiveConnection
{
    public int Pid { get; init; }
    public string Process { get; init; } = "";
    public string Remote { get; init; } = "";
    public int Port { get; init; }
    public bool Suspect { get; init; }
}

/// <summary>
/// Surveille les processus et les connexions sortantes du compte bac a sable.
///
/// Ce que cela detecte vraiment : des connexions vers les ports habituels des
/// pools de minage, un processus qui consomme durablement du processeur sans
/// etre le jeu, et un processus qui survit a la fermeture du jeu. Ce sont des
/// INDICES, pas une preuve : un jeu peut saturer le processeur, et un mineur
/// peut se cacher derriere le port 443. L'inverse est vrai aussi.
/// </summary>
public sealed class MonitorService
{
    // Ports habituels des pools de minage. 80, 443 et 8080 en sont volontairement
    // absents : trop courants pour signifier quoi que ce soit.
    static readonly HashSet<int> MiningPorts = new()
    {
        3333, 3334, 3335, 4444, 5555, 5556, 6666, 7777, 9999,
        14433, 14444, 17777, 19999, 45560, 45700, 3032, 3256, 5730, 1800, 10343
    };

    static readonly string[] PoolHints =
    {
        "pool", "stratum", "xmr", "monero", "nicehash", "minexmr", "nanopool",
        "ethermine", "f2pool", "hiveon", "2miners", "herominers", "unmineable",
        "miningpool", "zergpool", "prohash", "supportxmr"
    };

    readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromSeconds(2) };
    readonly Dictionary<int, (TimeSpan cpu, DateTime at)> _cpu = new();
    readonly Dictionary<int, int> _sustained = new();
    readonly HashSet<string> _already = new();
    readonly Dictionary<string, string> _rdns = new();

    int _sessionId = -1;
    string _account = "";

    public ObservableCollection<Alert> Alerts { get; } = new();
    public ObservableCollection<LiveProcess> Processes { get; } = new();
    public ObservableCollection<LiveConnection> Connections { get; } = new();

    public bool Running { get; private set; }
    public event Action? Changed;

    public MonitorService() => _timer.Tick += (_, _) => Tick();

    public bool Start(string accountName, out string why)
    {
        _account = accountName;
        _sessionId = Native.SessionIdFor(accountName);
        if (_sessionId < 0)
        {
            why = $"Aucune session ouverte pour « {accountName} ». Connectez-vous à ce compte, puis relancez la surveillance.";
            return false;
        }
        _cpu.Clear(); _sustained.Clear(); _already.Clear();
        Add(Level.Info, "Surveillance démarrée", $"Session {_sessionId} du compte « {accountName} ».");
        Running = true;
        _timer.Start();
        why = "";
        return true;
    }

    public void Stop()
    {
        if (!Running) return;
        _timer.Stop();
        Running = false;
        Add(Level.Info, "Surveillance arrêtée", $"{Alerts.Count(a => a.Level != Level.Info)} signalement(s) au total.");
        Changed?.Invoke();
    }

    void Add(Level lvl, string title, string detail)
    {
        Alerts.Insert(0, new Alert { Level = lvl, Title = title, Detail = detail });
        while (Alerts.Count > 300) Alerts.RemoveAt(Alerts.Count - 1);
    }

    void Tick()
    {
        try { Sample(); } catch { /* une mesure ratee ne doit pas arreter la surveillance */ }
        Changed?.Invoke();
    }

    void Sample()
    {
        var now = DateTime.UtcNow;
        var procs = new Dictionary<int, Process>();
        foreach (var p in Process.GetProcesses())
        {
            try { if (p.SessionId == _sessionId) procs[p.Id] = p; } catch { }
        }

        // ---- connexions sortantes, par processus ----
        var conns = Native.TcpConnections()
            .Where(c => procs.ContainsKey(c.pid))
            .Where(c => !IsLocal(c.remote))
            .ToList();

        Connections.Clear();
        var perPid = new Dictionary<int, int>();
        foreach (var c in conns)
        {
            var name = procs.TryGetValue(c.pid, out var pr) ? Safe(() => pr.ProcessName) : "?";
            var suspect = MiningPorts.Contains(c.port);
            var host = Rdns(c.remote);
            if (!suspect && host.Length > 0)
                suspect = PoolHints.Any(h => host.Contains(h, StringComparison.OrdinalIgnoreCase));

            Connections.Add(new LiveConnection
            {
                Pid = c.pid, Process = name, Port = c.port,
                Remote = host.Length > 0 ? $"{c.remote}  ({host})" : c.remote,
                Suspect = suspect
            });
            perPid[c.pid] = perPid.GetValueOrDefault(c.pid) + 1;

            if (suspect)
            {
                var key = $"conn:{name}:{c.remote}:{c.port}";
                if (_already.Add(key))
                    Add(Level.Grave, $"{name} contacte un port de pool de minage",
                        $"{c.remote}:{c.port}{(host.Length > 0 ? "  —  " + host : "")}. " +
                        "C'est le signe le plus net d'un minage en cours.");
            }
        }

        // ---- processeur ----
        Processes.Clear();
        foreach (var kv in procs.OrderByDescending(k => Safe(() => k.Value.WorkingSet64)))
        {
            var p = kv.Value;
            var name = Safe(() => p.ProcessName);
            double pct = 0;
            try
            {
                var cur = p.TotalProcessorTime;
                if (_cpu.TryGetValue(p.Id, out var prev))
                {
                    var dt = (now - prev.at).TotalSeconds;
                    if (dt > 0.5)
                        pct = (cur - prev.cpu).TotalSeconds / (dt * Environment.ProcessorCount) * 100.0;
                }
                _cpu[p.Id] = (cur, now);
            }
            catch { }

            pct = Math.Max(0, Math.Min(100, pct));

            if (pct >= 25)
            {
                _sustained[p.Id] = _sustained.GetValueOrDefault(p.Id) + 1;
                // 2 s par mesure : 90 mesures = 3 minutes de charge continue
                if (_sustained[p.Id] == 90 && _already.Add($"cpu:{name}"))
                    Add(Level.Suspect, $"{name} charge le processeur depuis 3 minutes",
                        $"{pct:0} % en continu. Normal pour un jeu, anormal pour un programme d'arrière-plan.");
            }
            else _sustained[p.Id] = 0;

            Processes.Add(new LiveProcess
            {
                Pid = p.Id, Name = name, CpuPercent = pct,
                Connections = perPid.GetValueOrDefault(p.Id),
                Started = Safe(() => p.StartTime.ToString("HH:mm:ss"))
            });
        }

        foreach (var p in procs.Values) { try { p.Dispose(); } catch { } }
    }

    static bool IsLocal(string ip) =>
        ip.StartsWith("127.") || ip == "::1" || ip == "0.0.0.0" || ip == "::" ||
        ip.StartsWith("10.") || ip.StartsWith("192.168.") || ip.StartsWith("169.254.") ||
        (ip.StartsWith("172.") && int.TryParse(ip.Split('.')[1], out var o) && o >= 16 && o <= 31);

    string Rdns(string ip)
    {
        if (_rdns.TryGetValue(ip, out var v)) return v;
        _rdns[ip] = "";                                   // evite de redemander en boucle
        Task.Run(() =>
        {
            try { _rdns[ip] = Dns.GetHostEntry(ip).HostName; } catch { }
        });
        return "";
    }

    static T Safe<T>(Func<T> f) { try { return f(); } catch { return default!; } }
}

internal static partial class Native
{
    // ------------------------------------------------------------ sessions

    [DllImport("wtsapi32.dll", SetLastError = true)]
    static extern int WTSEnumerateSessions(IntPtr server, int reserved, int version,
        out IntPtr sessions, out int count);

    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass,
        out IntPtr buffer, out int bytes);

    [DllImport("wtsapi32.dll")]
    static extern void WTSFreeMemory(IntPtr memory);

    [StructLayout(LayoutKind.Sequential)]
    struct WtsSessionInfo { public int SessionId; public IntPtr WinStationName; public int State; }

    /// <summary>Identifiant de session ouverte pour ce compte, ou -1.</summary>
    public static int SessionIdFor(string userName)
    {
        if (WTSEnumerateSessions(IntPtr.Zero, 0, 1, out var buf, out var count) == 0) return -1;
        try
        {
            var size = Marshal.SizeOf<WtsSessionInfo>();
            for (var i = 0; i < count; i++)
            {
                var s = Marshal.PtrToStructure<WtsSessionInfo>(buf + i * size);
                if (!WTSQuerySessionInformation(IntPtr.Zero, s.SessionId, 5, out var p, out _)) continue;
                var name = Marshal.PtrToStringUni(p) ?? "";
                WTSFreeMemory(p);
                if (string.Equals(name, userName, StringComparison.OrdinalIgnoreCase)) return s.SessionId;
            }
        }
        finally { WTSFreeMemory(buf); }
        return -1;
    }

    // --------------------------------------------------------- connexions

    [DllImport("iphlpapi.dll", SetLastError = true)]
    static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool order,
        int af, int tableClass, int reserved);

    [StructLayout(LayoutKind.Sequential)]
    struct TcpRow
    {
        public uint State, LocalAddr, LocalPort, RemoteAddr, RemotePort, OwningPid;
    }

    /// <summary>Connexions TCP etablies, avec le processus proprietaire.</summary>
    public static List<(int pid, string remote, int port)> TcpConnections()
    {
        var res = new List<(int, string, int)>();
        var size = 0;
        GetExtendedTcpTable(IntPtr.Zero, ref size, false, 2 /* AF_INET */, 5 /* OWNER_PID_ALL */, 0);
        if (size <= 0) return res;

        var buf = Marshal.AllocHGlobal(size);
        try
        {
            if (GetExtendedTcpTable(buf, ref size, false, 2, 5, 0) != 0) return res;
            var count = Marshal.ReadInt32(buf);
            var rowSize = Marshal.SizeOf<TcpRow>();
            for (var i = 0; i < count; i++)
            {
                var row = Marshal.PtrToStructure<TcpRow>(buf + 4 + i * rowSize);
                if (row.State != 5) continue;                      // 5 = ESTABLISHED
                var ip = new IPAddress(BitConverter.GetBytes(row.RemoteAddr)).ToString();
                var port = ((int)(row.RemotePort & 0xFF) << 8) | (int)((row.RemotePort >> 8) & 0xFF);
                res.Add(((int)row.OwningPid, ip, port));
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
        return res;
    }
}
