using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text.Json;
using Microsoft.Win32;

namespace EvIncoPanel;

/// <summary>Un compte local candidat au role de bac a sable.</summary>
public sealed class SandboxAccount
{
    public string Name { get; init; } = "";
    public string Sid { get; init; } = "";
    public string ProfilePath { get; init; } = "";
    public bool IsAdministrator { get; init; }
    public override string ToString() => Name;
}

/// <summary>Un dossier, et l'etat de son acces pour le compte bac a sable.</summary>
public sealed class FolderEntry : INotifyPropertyChanged
{
    bool _blocked;

    public string Path { get; init; } = "";
    public string Note { get; init; } = "";
    public bool WasBlocked { get; set; }

    /// <summary>Etat voulu par l'utilisateur. La difference avec WasBlocked est ce qu'il reste a appliquer.</summary>
    public bool IsBlocked
    {
        get => _blocked;
        set { if (_blocked == value) return; _blocked = value; Raise(nameof(IsBlocked)); Raise(nameof(IsDirty)); }
    }

    public bool IsDirty => _blocked != WasBlocked;
    public bool IsRecommended => Note.Length > 0;

    public event PropertyChangedEventHandler? PropertyChanged;
    void Raise(string n) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(n));
    public void Commit() { WasBlocked = _blocked; Raise(nameof(IsDirty)); }
}

public sealed class HealthCheck
{
    public string Title { get; init; } = "";
    public bool Ok { get; init; }
    public string Detail { get; init; } = "";
}

public static class SandboxService
{
    public static readonly string BaseDir =
        System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "EvInco");

    public static string StateFile => System.IO.Path.Combine(BaseDir, "installation.json");

    // Dossiers que l'on ne propose jamais de fermer : Windows s'en sert pour
    // demarrer les programmes.
    static readonly HashSet<string> Locked = new(StringComparer.OrdinalIgnoreCase)
    {
        "Windows", "Program Files", "Program Files (x86)", "ProgramData", "Users", "Utilisateurs",
        "PerfLogs", "Recovery", "Documents and Settings", "$Recycle.Bin", "$WinREAgent", "$SysReset",
        "$GetCurrent", "OneDriveTemp", "System Volume Information", "MSOCache", "Config.Msi",
        "System", "System64", "Echange"
    };

    // Groupes assez larges pour inclure le compte bac a sable. Par SID :
    // leurs noms changent avec la langue de Windows.
    static readonly string[] BroadGroups = { "S-1-5-32-545", "S-1-5-11", "S-1-1-0" };

    // ---------------------------------------------------------------- comptes

    /// <summary>Comptes locaux ayant un profil, hors comptes systeme et hors utilisateur courant.</summary>
    public static List<SandboxAccount> FindAccounts()
    {
        var res = new List<SandboxAccount>();
        var me = WindowsIdentity.GetCurrent().User?.Value;
        var admins = AdministratorSids();

        using var key = Registry.LocalMachine.OpenSubKey(
            @"SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList");
        if (key is null) return res;

        foreach (var sidText in key.GetSubKeyNames())
        {
            if (!sidText.StartsWith("S-1-5-21-", StringComparison.Ordinal)) continue;
            var rid = sidText[(sidText.LastIndexOf('-') + 1)..];
            if (!int.TryParse(rid, out var r) || r < 1000) continue;
            if (sidText == me) continue;

            string name;
            try { name = new SecurityIdentifier(sidText).Translate(typeof(NTAccount)).Value; }
            catch { continue; }                                  // compte supprime
            var shortName = name.Contains('\\') ? name[(name.IndexOf('\\') + 1)..] : name;

            using var sub = key.OpenSubKey(sidText);
            res.Add(new SandboxAccount
            {
                Name = shortName,
                Sid = sidText,
                ProfilePath = sub?.GetValue("ProfileImagePath") as string ?? "",
                IsAdministrator = admins.Contains(sidText)
            });
        }
        return res.OrderBy(a => a.Name).ToList();
    }

    /// <summary>Nom du compte suivi par l'installeur, s'il y en a un.</summary>
    public static string TrackedAccount()
    {
        try
        {
            if (!File.Exists(StateFile)) return "";
            using var doc = JsonDocument.Parse(File.ReadAllText(StateFile));
            return doc.RootElement.TryGetProperty("UserName", out var v) ? v.GetString() ?? "" : "";
        }
        catch { return ""; }
    }

    static HashSet<string> AdministratorSids()
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        try
        {
            var group = new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid, null)
                        .Translate(typeof(NTAccount)).Value;
            var shortGroup = group.Contains('\\') ? group[(group.IndexOf('\\') + 1)..] : group;
            foreach (var sid in Native.LocalGroupMemberSids(shortGroup)) set.Add(sid);
        }
        catch { /* on preferera afficher "inconnu" plutot que de planter */ }
        return set;
    }

    // ------------------------------------------------------------ permissions

    public static bool IsBlocked(string path, string sid)
    {
        try
        {
            var rules = new DirectoryInfo(path).GetAccessControl()
                        .GetAccessRules(true, true, typeof(SecurityIdentifier));
            foreach (FileSystemAccessRule r in rules)
                if (r.AccessControlType == AccessControlType.Deny &&
                    r.IdentityReference.Value == sid) return true;
        }
        catch { }
        return false;
    }

    public static void Block(string path, string sid)
    {
        var di = new DirectoryInfo(path);
        var acl = di.GetAccessControl();
        acl.AddAccessRule(new FileSystemAccessRule(
            new SecurityIdentifier(sid), FileSystemRights.FullControl,
            InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
            PropagationFlags.None, AccessControlType.Deny));
        di.SetAccessControl(acl);
    }

    public static void Unblock(string path, string sid)
    {
        var di = new DirectoryInfo(path);
        var acl = di.GetAccessControl();
        var rules = acl.GetAccessRules(true, false, typeof(SecurityIdentifier));
        var removed = false;
        foreach (FileSystemAccessRule r in rules)
            if (r.AccessControlType == AccessControlType.Deny && r.IdentityReference.Value == sid)
            { acl.RemoveAccessRuleSpecific(r); removed = true; }
        if (removed) di.SetAccessControl(acl);
    }

    /// <summary>Vrai si un groupe large peut ecrire dans ce dossier : c'est la ou un
    /// programme du bac a sable pourrait remplacer un executable.</summary>
    static bool WritableByBroadGroup(string path)
    {
        try
        {
            var rules = new DirectoryInfo(path).GetAccessControl()
                        .GetAccessRules(true, true, typeof(SecurityIdentifier));
            foreach (FileSystemAccessRule r in rules)
            {
                if (r.AccessControlType != AccessControlType.Allow) continue;
                if (!BroadGroups.Contains(r.IdentityReference.Value)) continue;
                var w = FileSystemRights.WriteData | FileSystemRights.CreateFiles |
                        FileSystemRights.AppendData | FileSystemRights.Modify | FileSystemRights.FullControl;
                if ((r.FileSystemRights & w) != 0) return true;
            }
        }
        catch { }
        return false;
    }

    // ------------------------------------------------------------- inventaire

    public static List<FolderEntry> Scan(string sid)
    {
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var list = new List<FolderEntry>();

        void Add(string path, string note)
        {
            if (!seen.Add(path)) return;
            var blocked = IsBlocked(path, sid);
            list.Add(new FolderEntry { Path = path, Note = note, WasBlocked = blocked, IsBlocked = blocked });
        }

        foreach (var d in SafeDirs(@"C:\")) if (!Locked.Contains(new DirectoryInfo(d).Name)) Add(d, "");

        foreach (var drive in DriveInfo.GetDrives())
        {
            if (drive.DriveType != DriveType.Fixed) continue;
            if (string.Equals(drive.Name, @"C:\", StringComparison.OrdinalIgnoreCase)) continue;
            try { if (!drive.IsReady) continue; } catch { continue; }
            Add(drive.Name, "disque entier");
        }

        foreach (var root in new[]
                 {
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86)
                 })
        {
            if (string.IsNullOrEmpty(root)) continue;
            foreach (var d in SafeDirs(root))
                if (WritableByBroadGroup(d)) Add(d, "modifiable par tout utilisateur — recommandé");
        }

        // tout ce qui est deja ferme doit rester visible, meme hors des regles ci-dessus
        foreach (var p in TrackedPaths()) if (Directory.Exists(p)) Add(p, "");

        return list.OrderByDescending(e => e.IsRecommended).ThenBy(e => e.Path, StringComparer.OrdinalIgnoreCase).ToList();
    }

    static IEnumerable<string> SafeDirs(string root)
    {
        try { return Directory.GetDirectories(root); } catch { return Array.Empty<string>(); }
    }

    static IEnumerable<string> TrackedPaths()
    {
        var res = new List<string>();
        try
        {
            if (!File.Exists(StateFile)) return res;
            using var doc = JsonDocument.Parse(File.ReadAllText(StateFile));
            if (doc.RootElement.TryGetProperty("Paths", out var arr) && arr.ValueKind == JsonValueKind.Array)
                foreach (var e in arr.EnumerateArray()) { var s = e.GetString(); if (!string.IsNullOrEmpty(s)) res.Add(s); }
        }
        catch { }
        return res;
    }

    // ----------------------------------------------------------------- sante

    public static List<HealthCheck> Health(SandboxAccount acc)
    {
        var res = new List<HealthCheck>();

        var meName = Environment.UserName;
        var pwd = HasPassword(meName);
        res.Add(new HealthCheck
        {
            Title = "Votre compte a un mot de passe",
            Ok = pwd != false,
            Detail = pwd switch
            {
                true  => $"« {meName} » est protégé.",
                false => $"« {meName} » n'en a aucun : depuis le bac à sable, une demande d'élévation se valide avec la touche Entrée.",
                _     => "Compte Microsoft ou de domaine : protégé par son propre mot de passe."
            }
        });

        if (acc is null)
        {
            res.Add(new HealthCheck { Title = "Compte bac à sable", Ok = false, Detail = "Aucun compte sélectionné." });
            return res;
        }

        res.Add(new HealthCheck
        {
            Title = $"« {acc.Name} » n'est pas administrateur",
            Ok = !acc.IsAdministrator,
            Detail = acc.IsAdministrator
                ? "Ce compte est administrateur : le cloisonnement ne sert à rien en l'état."
                : "Compte standard, comme il se doit."
        });

        var profile = string.IsNullOrEmpty(acc.ProfilePath) ? "" : acc.ProfilePath;
        var mine = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        res.Add(new HealthCheck
        {
            Title = "Votre profil lui est fermé",
            Ok = !CanRead(mine, acc.Sid),
            Detail = CanRead(mine, acc.Sid)
                ? $"{mine} est lisible par {acc.Name}."
                : $"{mine} est hors de sa portée."
        });

        var echange = @"C:\Echange\Vers-Jeux";
        if (Directory.Exists(echange))
        {
            var writable = WritableBy(echange, acc.Sid);
            res.Add(new HealthCheck
            {
                Title = "Le dossier d'échange est en lecture seule pour lui",
                Ok = !writable,
                Detail = writable
                    ? "Il peut y écrire : il pourrait y déposer un exécutable que vous lanceriez avec vos droits."
                    : "Il peut seulement y lire, comme prévu."
            });
        }

        var exposed = new List<string>();
        foreach (var root in new[]
                 {
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                     Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86)
                 })
        {
            if (string.IsNullOrEmpty(root)) continue;
            foreach (var d in SafeDirs(root))
                if (WritableByBroadGroup(d) && !IsBlocked(d, acc.Sid)) exposed.Add(new DirectoryInfo(d).Name);
        }
        res.Add(new HealthCheck
        {
            Title = "Aucun dossier de Program Files modifiable n'est laissé ouvert",
            Ok = exposed.Count == 0,
            Detail = exposed.Count == 0
                ? "Rien d'exploitable de ce côté."
                : "Encore ouverts : " + string.Join(", ", exposed.Take(6)) + (exposed.Count > 6 ? "…" : "")
        });

        return res;
    }

    static bool CanRead(string path, string sid)
    {
        try
        {
            var rules = new DirectoryInfo(path).GetAccessControl()
                        .GetAccessRules(true, true, typeof(SecurityIdentifier));
            foreach (FileSystemAccessRule r in rules)
            {
                if (r.IdentityReference.Value != sid && !BroadGroups.Contains(r.IdentityReference.Value)) continue;
                if (r.AccessControlType == AccessControlType.Deny) return false;
                if ((r.FileSystemRights & FileSystemRights.ReadData) != 0) return true;
            }
        }
        catch { }
        return false;
    }

    static bool WritableBy(string path, string sid)
    {
        try
        {
            var rules = new DirectoryInfo(path).GetAccessControl()
                        .GetAccessRules(true, true, typeof(SecurityIdentifier));
            foreach (FileSystemAccessRule r in rules)
            {
                if (r.AccessControlType != AccessControlType.Allow) continue;
                if (r.IdentityReference.Value != sid && !BroadGroups.Contains(r.IdentityReference.Value)) continue;
                var w = FileSystemRights.WriteData | FileSystemRights.CreateFiles |
                        FileSystemRights.Modify | FileSystemRights.FullControl;
                if ((r.FileSystemRights & w) != 0) return true;
            }
        }
        catch { }
        return false;
    }

    /// <summary>null = indeterminable (compte non local).</summary>
    public static bool? HasPassword(string userName)
    {
        try
        {
            var info = Native.UserPasswordAge(userName);
            return info is null ? null : info.Value > 0;
        }
        catch { return null; }
    }
}

/// <summary>Appels Windows dont .NET ne donne pas d'equivalent sans paquet supplementaire.
/// La suite de cette classe est dans Monitor.cs (sessions et connexions).</summary>
internal static partial class Native
{
    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    static extern int NetLocalGroupGetMembers(string server, string group, int level,
        out IntPtr buf, int prefmaxlen, out int entriesRead, out int totalEntries, IntPtr resume);

    [DllImport("netapi32.dll", CharSet = CharSet.Unicode)]
    static extern int NetUserGetInfo(string server, string user, int level, out IntPtr buf);

    [DllImport("netapi32.dll")]
    static extern int NetApiBufferFree(IntPtr buf);

    [StructLayout(LayoutKind.Sequential)]
    struct LocalGroupMembersInfo0 { public IntPtr Sid; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct UserInfo1
    {
        public string Name, Password;
        public uint PasswordAge, Priv;
        public string HomeDir, Comment;
        public uint Flags;
        public string ScriptPath;
    }

    public static List<string> LocalGroupMemberSids(string group)
    {
        var res = new List<string>();
        if (NetLocalGroupGetMembers(null, group, 0, out var buf, -1, out var read, out _, IntPtr.Zero) != 0)
            return res;
        try
        {
            var size = Marshal.SizeOf<LocalGroupMembersInfo0>();
            for (var i = 0; i < read; i++)
            {
                var e = Marshal.PtrToStructure<LocalGroupMembersInfo0>(buf + i * size);
                if (e.Sid != IntPtr.Zero) res.Add(new SecurityIdentifier(e.Sid).Value);
            }
        }
        finally { NetApiBufferFree(buf); }
        return res;
    }

    /// <summary>Anciennete du mot de passe en secondes. 0 = jamais defini. null = compte non local.</summary>
    public static uint? UserPasswordAge(string user)
    {
        if (NetUserGetInfo(null, user, 1, out var buf) != 0) return null;
        try { return Marshal.PtrToStructure<UserInfo1>(buf).PasswordAge; }
        finally { NetApiBufferFree(buf); }
    }
}
