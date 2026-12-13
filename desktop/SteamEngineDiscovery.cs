using System;
using System.Collections.Generic;
using System.IO;
using System.Text.RegularExpressions;
using System.Threading;
using Microsoft.Win32;

internal static class SteamEngineDiscovery
{
    private static readonly Regex TestDirectory = new Regex(
        @"^(?:rfmm-(?:desktop|app-update)-test|rfmm-stress)-[0-9a-f-]{36}$", RegexOptions.IgnoreCase);

    internal static bool IsInstalled(string executable)
    {
        if (!File.Exists(executable)) return false;
        string folder = Path.GetDirectoryName(executable);
        try
        {
            return IsWindowsExecutable(executable) &&
                new FileInfo(Path.Combine(folder, "addons", "core", "core.gproj")).Length > 0 &&
                new FileInfo(Path.Combine(folder, "addons", "data", "ArmaReforger.gproj")).Length > 0 &&
                new FileInfo(Path.Combine(folder, "addons", "data", "data.pak")).Length > 0;
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
        catch (System.Security.SecurityException) { return false; }
    }

    private static bool IsWindowsExecutable(string path)
    {
        using (var reader = new BinaryReader(File.OpenRead(path)))
        {
            var file = reader.BaseStream;
            if (file.Length < 64 || reader.ReadUInt16() != 0x5a4d) return false;
            file.Position = 60;
            long pe = reader.ReadUInt32();
            if (pe < 64 || pe > file.Length - 26) return false;
            file.Position = pe;
            if (reader.ReadUInt32() != 0x4550 || reader.ReadUInt16() != 0x8664) return false;
            int sections = reader.ReadUInt16();
            file.Position = pe + 20;
            int optionalSize = reader.ReadUInt16();
            int flags = reader.ReadUInt16();
            return sections > 0 && optionalSize >= 112 && (flags & 0x2002) == 2 &&
                pe + 24 + optionalSize + 40 * sections <= file.Length && reader.ReadUInt16() == 0x20b;
        }
    }

    internal static bool HasDownloaderInstall(string folder)
    {
        return FindInFolder(folder) != null || File.Exists(Path.Combine(folder, "data", "batch1-serverconfig.json"));
    }

    internal static string FindInFolder(string folder)
    {
        string managed = Path.Combine(folder, "armar-server", "ArmaReforgerServer.exe");
        if (IsInstalled(managed)) return managed;
        string direct = Path.Combine(folder, "ArmaReforgerServer.exe");
        return IsInstalled(direct) ? direct : null;
    }

    internal static string Find()
    {
        var roots = new[]
        {
            ReadRegistry(@"HKEY_CURRENT_USER\Software\Valve\Steam", "SteamPath"),
            ReadRegistry(@"HKEY_LOCAL_MACHINE\SOFTWARE\WOW6432Node\Valve\Steam", "InstallPath"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "Steam")
        };
        return FindInLibraries(roots);
    }

    internal static string FindInLibraries(IEnumerable<string> roots)
    {
        var libraries = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (string root in roots)
        {
            if (String.IsNullOrEmpty(root) || !Path.IsPathRooted(root)) continue;
            libraries.Add(root);
            string folders = ReadFile(Path.Combine(root, "steamapps", "libraryfolders.vdf"));
            foreach (Match match in Regex.Matches(folders, @"""path""\s+""([^""]+)""", RegexOptions.IgnoreCase))
            {
                string library = match.Groups[1].Value.Replace(@"\\", @"\");
                if (Path.IsPathRooted(library)) libraries.Add(library);
            }
        }
        foreach (string library in libraries)
        {
            string steamapps = Path.Combine(library, "steamapps");
            string manifest = ReadFile(Path.Combine(steamapps, "appmanifest_1874900.acf"));
            Match install = Regex.Match(manifest, @"""installdir""\s+""([^""]+)""", RegexOptions.IgnoreCase);
            string folder = install.Groups[1].Value;
            if (install.Success && Regex.IsMatch(manifest, @"""appid""\s+""1874900""", RegexOptions.IgnoreCase) &&
                folder != "." && folder != ".." && folder.IndexOfAny(Path.GetInvalidFileNameChars()) < 0)
            {
                string executable = Path.Combine(steamapps, "common", folder, "ArmaReforgerServer.exe");
                if (IsInstalled(executable)) return executable;
            }
            foreach (string name in new[] { "Arma Reforger Server", "Arma Reforger Dedicated Server" })
            {
                string executable = Path.Combine(steamapps, "common", name, "ArmaReforgerServer.exe");
                if (IsInstalled(executable)) return executable;
            }
        }
        return null;
    }

    internal static string FindCustom(CancellationToken cancellation)
    {
        var roots = new List<string>();
        foreach (DriveInfo drive in DriveInfo.GetDrives())
        {
            if ((drive.DriveType == DriveType.Fixed || drive.DriveType == DriveType.Removable) && drive.IsReady)
                roots.Add(drive.RootDirectory.FullName);
        }
        return FindInFolders(roots, cancellation);
    }

    internal static string FindInFolders(IEnumerable<string> roots, CancellationToken cancellation)
    {
        var pending = new Stack<string>(roots);
        var excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            Environment.GetFolderPath(Environment.SpecialFolder.Windows),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Temp"),
            Path.GetTempPath().TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
        };
        while (pending.Count > 0 && !cancellation.IsCancellationRequested)
        {
            string folder = pending.Pop();
            try
            {
                var attributes = File.GetAttributes(folder);
                if ((attributes & FileAttributes.ReparsePoint) != 0 || excluded.Contains(folder) ||
                    TestDirectory.IsMatch(Path.GetFileName(folder)))
                    continue;
                string engine = FindInFolder(folder);
                if (engine != null) return engine;
                foreach (string child in Directory.GetDirectories(folder)) pending.Push(child);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            catch (System.Security.SecurityException) { }
        }
        return null;
    }

    private static string ReadRegistry(string key, string value)
    {
        try { return Registry.GetValue(key, value, null) as string; }
        catch (UnauthorizedAccessException) { return null; }
        catch (System.Security.SecurityException) { return null; }
    }

    private static string ReadFile(string path)
    {
        try { return File.ReadAllText(path); }
        catch (IOException) { return ""; }
        catch (UnauthorizedAccessException) { return ""; }
    }
}
