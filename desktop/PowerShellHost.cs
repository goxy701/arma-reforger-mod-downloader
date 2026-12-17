using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

internal sealed class PowerShellHost : IDisposable
{
    private readonly Process process;
    private readonly SemaphoreSlim requests = new SemaphoreSlim(1);
    private readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = Int32.MaxValue };
    private readonly bool readOnly;
    private Task<Reply> lateReply;

    internal sealed class Reply
    {
        public int status { get; set; }
        public string type { get; set; }
        public string body { get; set; }
        public string nonce { get; set; }
    }

    internal PowerShellHost(string runtime, string root, string engine, string sessionToken, bool readOnly = false)
    {
        this.readOnly = readOnly;
        // A read-only worker serves status while the action worker is busy.
        var info = StartInfo(runtime, root, "download-web.ps1", readOnly ? "-Desktop -ReadOnly" : "-Desktop");
        info.EnvironmentVariables["RFMM_ENGINE_EXE"] = engine ?? String.Empty;
        info.EnvironmentVariables["RFMM_DESKTOP_SESSION_TOKEN"] = sessionToken;
        using (var owner = Process.GetCurrentProcess()) info.EnvironmentVariables["RFMM_DESKTOP_OWNER_PID"] = owner.Id.ToString();
        info.RedirectStandardInput = true;
        process = Process.Start(info);
        process.ErrorDataReceived += (sender, line) => Log(line.Data);
        process.BeginErrorReadLine();
    }

    internal static ProcessStartInfo StartInfo(string runtime, string root, string script, string options)
    {
        var info = new ProcessStartInfo
        {
            FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Path.Combine(runtime, script) + "\" " + options,
            WorkingDirectory = runtime,
            CreateNoWindow = true,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        info.EnvironmentVariables["RFMM_HOME"] = root;
        if (String.IsNullOrEmpty(info.EnvironmentVariables["RFMM_DATA"]))
            info.EnvironmentVariables["RFMM_DATA"] = Path.Combine(root, "data");
        return info;
    }

    internal Task<Reply> SendAsync(string path, string method)
    {
        string route = path.Split('?')[0];
        bool longAction = route == "/cancel-downloads" || route == "/delete-server-mod-list" || route == "/delete-unprotected-mods" ||
            route == "/verify" || route == "/make-preset" || route == "/edit-preset";
        return SendWithTimeoutAsync(path, method, TimeSpan.FromSeconds(readOnly ? 30 : longAction ? 600 : 90));
    }

    private async Task<Reply> SendWithTimeoutAsync(string path, string method, TimeSpan timeout)
    {
        await requests.WaitAsync();
        try
        {
            if (process.HasExited)
                throw new IOException("The downloader stopped. Close and reopen the app.");
            if (lateReply != null)
            {
                if (!lateReply.IsCompleted)
                    throw new IOException("The previous request is still running. Try again when it finishes.");
                try { await lateReply; }
                catch (Exception error) { Log("Discarding late worker reply: " + error.Message); }
                lateReply = null;
            }
            byte[] line = Encoding.UTF8.GetBytes(json.Serialize(new { path = path, method = method }) + "\n");
            Stream input = process.StandardInput.BaseStream;
            await input.WriteAsync(line, 0, line.Length);
            await input.FlushAsync();
            var response = ReadReplyAsync();
            using (var delay = new CancellationTokenSource())
            {
                if (await Task.WhenAny(response, Task.Delay(timeout, delay.Token)) != response)
                {
                    lateReply = response;
                    throw new IOException("The request is taking longer than expected. The downloader is still working.");
                }
                delay.Cancel();
            }
            return await response;
        }
        finally
        {
            requests.Release();
        }
    }

    internal static async Task StopDownloadsAsync(string runtime, string root)
    {
        using (var shutdown = Process.Start(StartInfo(runtime, root, "download-web.ps1", "-DesktopStop")))
        {
            Task<string> output = shutdown.StandardOutput.ReadToEndAsync();
            Task<string> errors = shutdown.StandardError.ReadToEndAsync();
            await Task.Run(() => shutdown.WaitForExit());
            await output;
            string error = await errors;
            if (shutdown.ExitCode != 0)
                throw new IOException(String.IsNullOrWhiteSpace(error) ? "The downloader could not stop." : error.Trim());
        }
    }

    private async Task<Reply> ReadReplyAsync()
    {
        string line;
        while ((line = await process.StandardOutput.ReadLineAsync()) != null)
        {
            if (line.StartsWith("RFMM ", StringComparison.Ordinal))
                return json.Deserialize<Reply>(line.Substring(5));
            Log(line);
        }
        throw new IOException("The downloader stopped. See desktop.log in " + Program.LocalFolder);
    }

    private static readonly object logLock = new object();

    internal static void Log(string line)
    {
        LogFile("desktop.log", line);
    }

    internal static void LogSetup(string line)
    {
        LogFile("engine-setup.log", line);
    }

    private static void LogFile(string name, string line)
    {
        if (String.IsNullOrWhiteSpace(line)) return;
        try
        {
            string path = Path.Combine(Program.LocalFolder, name);
            lock (logLock)
            {
                // Rotate the log at 2 MB and keep one backup.
                var info = new FileInfo(path);
                if (info.Exists && info.Length > 2 * 1024 * 1024)
                {
                    string old = path + ".1";
                    try { File.Delete(old); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                    try { File.Move(path, old); } catch (IOException) { } catch (UnauthorizedAccessException) { }
                }
                File.AppendAllText(path, DateTime.Now.ToString("s") + " " + line + Environment.NewLine);
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public void Dispose()
    {
        try { process.StandardInput.Close(); }
        catch (IOException) { }
        finally { process.Dispose(); }
    }
}
