using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.Text.RegularExpressions;
using System.IO;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using System.Web.Script.Serialization;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

internal sealed class DownloadWindow : Form
{
    private static readonly Uri Dashboard = new Uri("https://reforger.local/");
    private const string ProjectPage = "https://github.com/" + AppUpdates.Repo;
    private const string DonationPage = "https://ko-fi.com/goranbalsic";
    private readonly string runtime;
    private readonly string locationFile = Path.Combine(Program.LocalFolder, "download-location.txt");
    private readonly Label location = new Label { AutoSize = true, MaximumSize = new Size(720, 0) };
    private readonly Button install = new Button { AutoSize = true, Text = "Install engine" };
    private readonly Button continueWithoutEngine = new Button { AutoSize = true, Text = "Continue without engine" };
    private readonly Button browse = new Button { AutoSize = true, Text = "Choose folder…" };
    private readonly Button cancelSetup = new Button { AutoSize = true, Text = "Cancel download", Visible = false };
    private readonly ProgressBar setupProgress = new ProgressBar { Dock = DockStyle.Top, Height = 16, Visible = false, Style = ProgressBarStyle.Marquee };
    private readonly Label setupStatus = new Label { AutoSize = true, Visible = false, MaximumSize = new Size(720, 0) };
    private readonly LinkLabel setupDetails = new LinkLabel { Text = "Open setup log", AutoSize = true, Visible = false };
    private DateTime setupStarted;
    private Process setupProcess;
    private Task setupStop;
    private string setupStage;
    private TableLayoutPanel setup;
    private WebView2 view;
    private PowerShellHost backend;
    private PowerShellHost backendRead;
    private string root;
    private string steamEngine;
    private string detectedEngine;
    private System.Threading.CancellationTokenSource engineSearch;
    private bool installing;
    private bool stoppingDownloads;
    private bool downloadsStopped;
    private readonly Panel content = new Panel { Dock = DockStyle.Fill, Margin = Padding.Empty };
    private bool checkingAppUpdate;
    private AppUpdates.Pending pendingAppUpdate;
    private bool restartForUpdate;
    private bool uninstallRequested;
    private bool uninstallEngine;
    private string uninstallStandaloneEngine;

    internal DownloadWindow(string runtimePath)
    {
        runtime = runtimePath;
        root = FindDownloadFolder();
        steamEngine = SteamEngineDiscovery.Find();
        bool openDashboard = EngineInstalled() || File.Exists(Path.Combine(DownloadData(), "skip-engine-setup.flag"));
        Text = Program.Title;
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        Font = new Font("Segoe UI", 10);
        StartPosition = FormStartPosition.CenterScreen;
        MinimumSize = new Size(610, 460);
        ClientSize = new Size(1024, 740);
        Controls.Add(content);
        ShowSetup();
        if (openDashboard) setup.Hide();
        Shown += async (sender, args) =>
        {
            CheckForAppUpdates(false);
            if (openDashboard)
                await OpenDashboardAsync();
            else
                SearchForEngine();
        };
    }

    private async void CheckForAppUpdates(bool manual)
    {
        if (checkingAppUpdate || uninstallRequested) return;
        if (pendingAppUpdate != null)
        {
            if (manual)
            {
                restartForUpdate = true;
                Close();
            }
            return;
        }
        checkingAppUpdate = true;
        try
        {
            var update = await AppUpdates.CheckAsync();
            if (IsDisposed) return;
            if (update == null)
            {
                if (manual) ShowUpdateMessage("You are up to date.");
                return;
            }
            if (!manual && AppUpdates.WasSkipped(Program.LocalFolder, update.Version)) return;
            if (!AskToUpdate(update.Version))
            {
                AppUpdates.RememberSkip(Program.LocalFolder, update.Version);
                return;
            }
            manual = true;
            var pending = await AppUpdates.PrepareAsync(update);
            if (IsDisposed || uninstallRequested) return;
            pendingAppUpdate = pending;
            restartForUpdate = true;
            Close();
        }
        catch (Exception error)
        {
            PowerShellHost.Log("App update check: " + error);
            if (manual && !IsDisposed)
            {
                string message = "Couldn’t reach GitHub. Try again later.";
                if (error is InvalidDataException) message = "Couldn’t verify the update from GitHub.";
                else if (error is IOException || error is UnauthorizedAccessException)
                    message = "Couldn’t save the update beside the EXE. Check the folder’s permissions and free space.";
                ShowUpdateMessage(message);
            }
        }
        finally
        {
            checkingAppUpdate = false;
        }
    }

    private bool AskToUpdate(Version version)
    {
        using (var dialog = new Form { Text = "Update available", ClientSize = new Size(390, 112),
            StartPosition = FormStartPosition.CenterParent, FormBorderStyle = FormBorderStyle.FixedDialog,
            MinimizeBox = false, MaximizeBox = false, ShowInTaskbar = false, Font = Font })
        {
            var message = new Label { Text = "Version " + version.ToString(3) + " is available. Update and restart now?",
                Location = new Point(16, 15), Size = new Size(358, 50) };
            var skip = new Button { Text = "Skip this version", DialogResult = DialogResult.Cancel, Location = new Point(156, 69), AutoSize = true };
            var update = new Button { Text = "Update", DialogResult = DialogResult.OK, Location = new Point(280, 69), AutoSize = true };
            dialog.Controls.AddRange(new Control[] { message, skip, update });
            dialog.CancelButton = skip;
            dialog.AcceptButton = update;
            dialog.ActiveControl = skip;
            return dialog.ShowDialog(this) == DialogResult.OK;
        }
    }

    private void ShowUpdateMessage(string message)
    {
        MessageBox.Show(this, message, "App updates", MessageBoxButtons.OK, MessageBoxIcon.Information);
    }

    private void ConfirmUninstall(bool removeEngine)
    {
        if (stoppingDownloads) return;
        if (installing)
        {
            MessageBox.Show(this, "Wait for the engine setup to finish before uninstalling.", "Uninstall");
            return;
        }
        string engine = removeEngine ? ExistingEngine() : null;
        string standalone = null;
        string detail = removeEngine
            ? "\n\nRemoves the dedicated server and SteamCMD installed by the downloader."
            : "\n\nThe dedicated server and SteamCMD are kept.";
        if (engine != null && !String.Equals(Path.GetDirectoryName(engine), Path.Combine(root, "armar-server"), StringComparison.OrdinalIgnoreCase))
        {
            if (Regex.IsMatch(engine, @"[\\/]steamapps[\\/]common[\\/]", RegexOptions.IgnoreCase))
                detail += "\n\nUse the Steam Library to uninstall the selected Steam-managed server.";
            else
            {
                standalone = engine;
                detail += "\n\nPermanently deletes the selected dedicated server folder and all files in it:\n" +
                    Path.GetDirectoryName(engine);
            }
        }
        string message = "Remove this downloader, its queue, settings, logs and private files?" +
            "\n\nDownloader folder: " + root +
            detail + "\n\nThe game’s addons and presets are kept.";
        if (MessageBox.Show(this, message, removeEngine ? "Uninstall downloader and engine" : "Uninstall downloader",
            MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes) return;
        uninstallEngine = removeEngine;
        uninstallStandaloneEngine = standalone;
        uninstallRequested = true;
        Close();
    }

    private string FindDownloadFolder()
    {
        string configured = Environment.GetEnvironmentVariable("RFMM_HOME");
        if (!String.IsNullOrWhiteSpace(configured))
            return Path.GetFullPath(configured);
        string sameFolder = AppDomain.CurrentDomain.BaseDirectory;
        if (SteamEngineDiscovery.HasDownloaderInstall(sameFolder))
            return sameFolder;
        DirectoryInfo parent = Directory.GetParent(sameFolder.TrimEnd(Path.DirectorySeparatorChar));
        if (parent != null && File.Exists(Path.Combine(parent.FullName, "download-web.ps1")) &&
            SteamEngineDiscovery.FindInFolder(parent.FullName) != null)
            return parent.FullName;
        if (File.Exists(locationFile))
        {
            string saved = File.ReadAllText(locationFile).Trim();
            if (Path.IsPathRooted(saved)) return Path.GetFullPath(saved);
        }
        return Path.Combine(Program.LocalFolder, "downloads");
    }

    private string ExistingEngine()
    {
        string engine = SteamEngineDiscovery.FindInFolder(root);
        if (engine != null) return engine;
        try
        {
            string saved = File.ReadAllText(Path.Combine(DownloadData(), "engine-location.txt")).Trim();
            if (Path.IsPathRooted(saved) && String.Equals(Path.GetFileName(saved), "ArmaReforgerServer.exe", StringComparison.OrdinalIgnoreCase) &&
                SteamEngineDiscovery.IsInstalled(saved)) return saved;
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        catch (ArgumentException) { }
        return SteamEngineDiscovery.IsInstalled(steamEngine) ? steamEngine : null;
    }

    private bool EngineInstalled() { return ExistingEngine() != null; }

    private string DownloadData()
    {
        string configured = Environment.GetEnvironmentVariable("RFMM_DATA");
        return String.IsNullOrWhiteSpace(configured) ? Path.Combine(root, "data") : configured;
    }

    private void RememberEngine(string engine)
    {
        string data = DownloadData();
        Directory.CreateDirectory(data);
        File.WriteAllText(Path.Combine(data, "engine-location.txt"), engine);
    }

    private async void SearchForEngine()
    {
        if (engineSearch != null || EngineInstalled() || SteamEngineDiscovery.IsInstalled(detectedEngine)) return;
        var scan = new System.Threading.CancellationTokenSource();
        engineSearch = scan;
        RefreshSetupLocation();
        try
        {
            string engine = await Task.Run(() => SteamEngineDiscovery.FindCustom(scan.Token));
            if (!scan.IsCancellationRequested) detectedEngine = engine;
        }
        catch (Exception error) { PowerShellHost.Log("Engine discovery: " + error.Message); }
        finally
        {
            if (engineSearch == scan)
            {
                engineSearch = null;
                if (!IsDisposed) RefreshSetupLocation();
            }
            scan.Dispose();
        }
    }

    private void StopEngineSearch()
    {
        if (engineSearch == null) return;
        engineSearch.Cancel();
        engineSearch = null;
    }

    private void OpenEngineSetup()
    {
        if (installing || stoppingDownloads || view == null || IsDisposed) return;
        if (!EngineInstalled()) steamEngine = SteamEngineDiscovery.Find();
        install.Enabled = browse.Enabled = continueWithoutEngine.Enabled = true;
        view.Hide();
        setup.Show();
        setup.BringToFront();
        RefreshSetupLocation();
        SearchForEngine();
    }

    private void ShowSetup()
    {
        setup = new TableLayoutPanel
        {
            Dock = DockStyle.Fill,
            Padding = new Padding(30),
            ColumnCount = 1,
            BackColor = Color.FromArgb(28, 32, 30),
            ForeColor = Color.FromArgb(240, 239, 233)
        };
        setup.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        setup.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        setup.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        setup.RowStyles.Add(new RowStyle(SizeType.AutoSize));
        setup.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        setup.Controls.Add(new Label { AutoSize = true, Font = new Font(Font.FontFamily, 19), Text = "Set up the download engine" });
        setup.Controls.Add(new Label
        {
            AutoSize = true,
            Margin = new Padding(3, 10, 3, 8),
            MaximumSize = new Size(520, 0),
            Text = "Install the free dedicated server to download mods. Allow about 20 GB."
        });
        location.Margin = new Padding(3, 4, 3, 12);
        setup.Controls.Add(location);
        var buttons = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = new Padding(0, 0, 0, 10) };
        foreach (Button button in new[] { install, browse, continueWithoutEngine, cancelSetup })
        {
            button.FlatStyle = FlatStyle.Flat;
            button.BackColor = Color.FromArgb(36, 41, 37);
            button.ForeColor = setup.ForeColor;
            button.FlatAppearance.BorderColor = Color.FromArgb(100, 113, 104);
            button.Padding = new Padding(8, 4, 8, 4);
        }
        install.BackColor = Color.FromArgb(237, 174, 107);
        install.ForeColor = Color.FromArgb(37, 26, 18);
        buttons.Controls.Add(cancelSetup);
        buttons.Controls.Add(install);
        buttons.Controls.Add(browse);
        buttons.Controls.Add(continueWithoutEngine);
        cancelSetup.Click += (sender, args) => CancelEngineSetup();
        continueWithoutEngine.Click += async (sender, args) =>
        {
            try
            {
                if (view == null)
                {
                    string data = DownloadData();
                    Directory.CreateDirectory(data);
                    File.WriteAllText(Path.Combine(data, "skip-engine-setup.flag"), "");
                }
                await OpenDashboardAsync();
            }
            catch (Exception error) { ShowSetupError(error.Message); }
        };
        setup.Controls.Add(buttons);
        var progressPanel = new FlowLayoutPanel { AutoSize = true, Dock = DockStyle.Top, FlowDirection = FlowDirection.TopDown, WrapContents = false };
        progressPanel.Controls.Add(setupStatus);
        setupDetails.LinkColor = Color.FromArgb(237, 174, 107);
        setupDetails.LinkClicked += (sender, args) =>
        {
            string log = Path.Combine(Program.LocalFolder, "engine-setup.log");
            if (File.Exists(log)) Process.Start(new ProcessStartInfo(log) { UseShellExecute = true });
        };
        progressPanel.Controls.Add(setupDetails);
        var progressArea = new Panel { Dock = DockStyle.Top, Height = 85 };
        progressArea.Controls.Add(progressPanel);
        progressArea.Controls.Add(setupProgress);
        setup.Controls.Add(progressArea);
        content.Controls.Add(setup);
        RefreshSetupLocation();
        browse.Click += async (sender, args) =>
        {
            using (var dialog = new FolderBrowserDialog { Description = "Choose an existing server folder or where to install one" })
            {
                if (Directory.Exists(root)) dialog.SelectedPath = root;
                if (dialog.ShowDialog(this) != DialogResult.OK) return;
                if (view != null)
                {
                    string selectedEngine = SteamEngineDiscovery.FindInFolder(dialog.SelectedPath);
                    if (selectedEngine == null)
                    {
                        ShowSetupError("Choose the installed Arma Reforger Server folder. It must contain the server executable and its addons.");
                        return;
                    }
                    try { RememberEngine(selectedEngine); await OpenDashboardAsync(); }
                    catch (Exception error) { ShowSetupError(error.Message); }
                    return;
                }
                root = dialog.SelectedPath;
                var selected = new DirectoryInfo(root);
                if (selected.Parent != null && String.Equals(selected.Name, "armar-server", StringComparison.OrdinalIgnoreCase))
                    root = selected.Parent.FullName;
            }
            RefreshSetupLocation();
            if (EngineInstalled()) await OpenDashboardAsync();
        };
        install.Click += async (sender, args) =>
        {
            try
            {
                if (!EngineInstalled()) steamEngine = SteamEngineDiscovery.Find();
                string engine = ExistingEngine() ?? (SteamEngineDiscovery.IsInstalled(detectedEngine) ? detectedEngine : null);
                if (engine != null)
                {
                    RememberEngine(engine);
                    await OpenDashboardAsync();
                }
                else await InstallEngineAsync();
            }
            catch (Exception error) { ShowSetupError(error.Message); }
        };
    }

    private void RefreshSetupLocation()
    {
        string engine = ExistingEngine();
        location.Text = engine != null && engine == steamEngine
            ? "Downloader data: " + root + Environment.NewLine + "Steam dedicated server found: " + Path.GetDirectoryName(engine)
            : root;
        bool found = engine == null && SteamEngineDiscovery.IsInstalled(detectedEngine);
        if (found) location.Text += Environment.NewLine + "Dedicated server found: " + Path.GetDirectoryName(detectedEngine);
        else if (engine == null && engineSearch != null) location.Text += Environment.NewLine + "Looking for an existing engine…";
        bool engineInstalled = engine != null;
        if (!installing) install.Text = engineInstalled ? "Open downloader" : found ? "Use detected engine" : "Install engine";
        continueWithoutEngine.Text = view == null ? "Continue without engine" : "Back to downloader";
        continueWithoutEngine.Visible = view != null || !engineInstalled;
    }

    private async Task InstallEngineAsync()
    {
        StopEngineSearch();
        installing = true;
        install.Enabled = browse.Enabled = continueWithoutEngine.Enabled = false;
        install.Text = "Installing…";
        setupDetails.Hide();
        setupProgress.Value = 0;
        setupProgress.Style = ProgressBarStyle.Marquee;
        setupProgress.Show();
        setupStatus.Text = "Preparing the download…";
        setupStatus.Show();
        setupStarted = DateTime.UtcNow;
        setupStop = null;
        cancelSetup.Enabled = true;
        setupStage = Path.Combine(Path.GetFullPath(root), ".rfmm-engine-download");
        using (var timer = new Timer { Interval = 1000 })
        {
            timer.Tick += (sender, args) => RefreshSetupProgress();
            try
            {
                Directory.CreateDirectory(root);
                RememberLocation();
                using (var setupLock = File.Open(setupStage + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                {
                    CheckSetupStage();
                    if (!Directory.Exists(setupStage))
                    {
                        Directory.CreateDirectory(setupStage);
                        File.WriteAllText(setupStage + ".owned", "");
                    }
                    using (var engineSetup = new Process { StartInfo = PowerShellHost.StartInfo(runtime, root, "Setup.ps1", "") })
                    {
                        engineSetup.StartInfo.EnvironmentVariables["RFMM_SETUP_STAGE"] = setupStage;
                        engineSetup.OutputDataReceived += (sender, args) => PowerShellHost.LogSetup(args.Data);
                        engineSetup.ErrorDataReceived += (sender, args) => PowerShellHost.LogSetup(args.Data);
                        engineSetup.Start();
                        setupProcess = engineSetup;
                        cancelSetup.Show();
                        engineSetup.BeginOutputReadLine();
                        engineSetup.BeginErrorReadLine();
                        timer.Start();
                        await Task.Run(() => engineSetup.WaitForExit());
                        timer.Stop();
                        cancelSetup.Hide();
                        if (setupStop != null)
                        {
                            await setupStop;
                            CheckSetupStage();
                            await Task.Run(() => Directory.Delete(setupStage, true));
                            File.Delete(setupStage + ".owned");
                            setupProgress.Hide();
                            setupStatus.Text = "Engine download cancelled. Partial files removed.";
                            return;
                        }
                        if (engineSetup.ExitCode != 0 || SteamEngineDiscovery.FindInFolder(setupStage) == null)
                            throw new IOException("Engine installation failed. Try again or open the setup log.");
                    }
                    CheckSetupStage();
                    PublishEngineSetupFolder("steamcmd");
                    PublishEngineSetupFolder("armar-server");
                    Directory.Delete(setupStage, true);
                    File.Delete(setupStage + ".owned");
                }
                if (!EngineInstalled()) throw new IOException("The download engine could not be installed.");
                await OpenDashboardAsync();
            }
            catch (Exception error)
            {
                PowerShellHost.LogSetup(error.Message);
                ShowSetupError(error.Message);
            }
            finally
            {
                installing = false;
                setupProcess = null;
                cancelSetup.Hide();
                install.Enabled = browse.Enabled = continueWithoutEngine.Enabled = true;
                RefreshSetupLocation();
            }
        }
    }

    private void CheckSetupStage()
    {
        for (var folder = new DirectoryInfo(setupStage); folder != null; folder = folder.Parent)
            if (folder.Exists && (folder.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("Engine setup needs an ordinary folder with no linked parents.");
        string marker = setupStage + ".owned";
        if (File.Exists(marker) && (File.GetAttributes(marker) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("Engine setup cannot use a linked download marker.");
        if (Directory.Exists(setupStage) && !File.Exists(marker))
            throw new IOException("The engine download folder is already in use. Choose a different setup folder.");
    }

    private void PublishEngineSetupFolder(string name)
    {
        var source = new DirectoryInfo(Path.Combine(setupStage, name));
        if (!source.Exists) return;
        var target = new DirectoryInfo(Path.Combine(root, name));
        if ((source.Attributes & FileAttributes.ReparsePoint) != 0 ||
            (target.Exists && (target.Attributes & FileAttributes.ReparsePoint) != 0))
            throw new IOException("Engine setup cannot replace a linked folder.");
        string previous = target.Exists ? target.FullName + ".incomplete-" + Guid.NewGuid().ToString("N") : null;
        if (previous != null) Directory.Move(target.FullName, previous);
        try { Directory.Move(source.FullName, target.FullName); }
        catch
        {
            if (previous != null) Directory.Move(previous, target.FullName);
            throw;
        }
    }

    private void CancelEngineSetup()
    {
        var active = setupProcess;
        if (active == null || setupStop != null) return;
        cancelSetup.Enabled = false;
        setupStatus.Text = "Cancelling engine download…";
        setupStop = Task.Run(() =>
        {
            if (active.HasExited) return;
            using (var kill = Process.Start(new ProcessStartInfo
            {
                FileName = Path.Combine(Environment.SystemDirectory, "taskkill.exe"),
                Arguments = "/PID " + active.Id.ToString(CultureInfo.InvariantCulture) + " /T /F",
                UseShellExecute = false,
                CreateNoWindow = true
            }))
            {
                kill.WaitForExit();
                if (kill.ExitCode != 0 && !active.HasExited) throw new IOException("Could not cancel engine setup.");
            }
        });
    }

    private void RefreshSetupProgress()
    {
        if (setupStop != null) return;
        string path = Path.Combine(root, "steamcmd", "logs", "console_log.txt");
        string stagedLog = Path.Combine(setupStage, "steamcmd", "logs", "console_log.txt");
        if (File.Exists(stagedLog)) path = stagedLog;
        try
        {
            if (File.GetLastWriteTimeUtc(path) < setupStarted) return;
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                stream.Seek(Math.Max(0, stream.Length - 16384), SeekOrigin.Begin);
                using (var reader = new StreamReader(stream))
                {
                    var progress = Regex.Matches(reader.ReadToEnd(), @"Update state \([^)]+\)\s+([^,\r\n]+),\s*progress:\s*([0-9.]+)");
                    if (progress.Count == 0) return;
                    Match latest = progress[progress.Count - 1];
                    double percentage;
                    if (latest.Groups[1].Value.IndexOf("downloading", StringComparison.OrdinalIgnoreCase) >= 0 &&
                        Double.TryParse(latest.Groups[2].Value, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out percentage))
                    {
                        setupProgress.Style = ProgressBarStyle.Continuous;
                        setupProgress.Value = Math.Max(setupProgress.Value, (int)Math.Min(99, percentage));
                        setupStatus.Text = "Downloading engine… " + setupProgress.Value + "%";
                    }
                    else if (setupProgress.Style == ProgressBarStyle.Continuous)
                    {
                        setupProgress.Style = ProgressBarStyle.Marquee;
                        setupStatus.Text = "Finishing installation…";
                    }
                }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private void ShowSetupError(string message)
    {
        PowerShellHost.Log(message);
        setupProgress.Hide();
        setupStatus.Text = message;
        setupStatus.Show();
        setupDetails.Show();
    }
    private async Task OpenDashboardAsync()
    {
        StopEngineSearch();
        if (view != null)
        {
            setup.Hide();
            view.Show();
            view.BringToFront();
            return;
        }
        install.Enabled = browse.Enabled = continueWithoutEngine.Enabled = false;
        setup.Hide();
        view = new WebView2 { Dock = DockStyle.Fill };
        content.Controls.Add(view);
        try
        {
            Directory.CreateDirectory(root);
            var environment = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Program.LocalFolder, "webview"));
            if (IsDisposed) return;
            await view.EnsureCoreWebView2Async(environment);
            CoreWebView2 core = view.CoreWebView2;
            core.Settings.AreDevToolsEnabled = false;
            core.Settings.AreDefaultContextMenusEnabled = false;
            core.Settings.AreBrowserAcceleratorKeysEnabled = false;
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsWebMessageEnabled = false;
            core.Settings.IsStatusBarEnabled = false;
            core.NavigationStarting += (sender, args) => args.Cancel = !IsDashboardPage(args.Uri);
            core.NewWindowRequested += (sender, args) =>
            {
                args.Handled = true;
                if (args.IsUserInitiated && (args.Uri == ProjectPage || args.Uri == ProjectPage + "/issues/new" || args.Uri == DonationPage))
                    Process.Start(new ProcessStartInfo(args.Uri) { UseShellExecute = true });
            };
            core.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All);
            core.WebResourceRequested += ServeDashboard;
            string engine = ExistingEngine();
            string sessionToken = Guid.NewGuid().ToString("N");
            backend = new PowerShellHost(runtime, root, engine, sessionToken);
            try { backendRead = new PowerShellHost(runtime, root, engine, sessionToken, true); }
            catch (Exception error) { PowerShellHost.Log("Read-only status worker did not start: " + error.Message); backendRead = null; }
            RememberLocation();
            core.Navigate(Dashboard.AbsoluteUri);
        }
        catch (Exception error)
        {
            if (IsDisposed) return;
            PowerShellHost.Log(error.ToString());
            view.Dispose();
            view = null;
            setup.Show();
            install.Enabled = browse.Enabled = continueWithoutEngine.Enabled = true;
            string guidance = error is WebView2RuntimeNotFoundException
                ? "Install Microsoft Edge WebView2 Runtime, then reopen the downloader."
                : "The downloader could not open. " + error.Message;
            ShowSetupError(guidance);
        }
    }

    private void RememberLocation()
    {
        if (String.IsNullOrWhiteSpace(Environment.GetEnvironmentVariable("RFMM_HOME")))
            File.WriteAllText(locationFile, root);
    }

    private static bool IsDashboardPage(string address)
    {
        Uri uri;
        return Uri.TryCreate(address, UriKind.Absolute, out uri) && Dashboard.IsBaseOf(uri)
            && uri.AbsolutePath == "/" && String.IsNullOrEmpty(uri.Query);
    }

    private async void ServeDashboard(object sender, CoreWebView2WebResourceRequestedEventArgs args)
    {
        CoreWebView2 core = (CoreWebView2)sender;
        Uri uri = new Uri(args.Request.Uri);
        if (args.ResourceContext == CoreWebView2WebResourceContext.Image && args.Request.Method == "GET"
            && uri.Scheme == "https" && uri.IsDefaultPort && String.IsNullOrEmpty(uri.UserInfo)
            && (uri.IdnHost == "ar-gcp-cdn.bistudio.com" && uri.AbsolutePath.StartsWith("/image/", StringComparison.Ordinal)
                || uri.IdnHost == "reforger.armaplatform.com" && uri.AbsolutePath.StartsWith("/_next/static/media/", StringComparison.Ordinal)))
            return;
        using (CoreWebView2Deferral deferral = args.GetDeferral())
        {
            PowerShellHost.Reply reply;
            try
            {
                if (!Dashboard.IsBaseOf(uri))
                    reply = new PowerShellHost.Reply { status = 403, type = "text/plain", body = "Blocked" };
                else
                {
                    // Read status from the worker reserved for polling.
                    bool isStatus = args.Request.Method == "GET" && (uri.AbsolutePath == "/status" || uri.AbsolutePath == "/completed");
                    PowerShellHost host = isStatus && backendRead != null ? backendRead : backend;
                    reply = await host.SendAsync(uri.PathAndQuery, args.Request.Method);
                    if (reply.status == 200 && args.Request.Method == "POST")
                    {
                        if (uri.AbsolutePath == "/check-app-update") CheckForAppUpdates(true);
                        if (uri.AbsolutePath == "/install-engine") BeginInvoke((Action)OpenEngineSetup);
                        if (uri.AbsolutePath == "/report-issue")
                        {
                            var json = new JavaScriptSerializer();
                            var payload = json.Deserialize<Dictionary<string, string>>(reply.body);
                            string issue = ProjectPage + "/issues/new";
                            string draft = payload["draftUrl"];
                            bool prefilled = draft.StartsWith(issue + "?", StringComparison.Ordinal);
                            bool copied = false;
                            bool opened = false;
                            try
                            {
                                Clipboard.SetDataObject(payload["report"], true, 4, 75);
                                copied = true;
                            }
                            catch (System.Runtime.InteropServices.ExternalException)
                            {
                                PowerShellHost.Log("Could not copy issue diagnostics.");
                            }
                            try
                            {
                                Process.Start(new ProcessStartInfo(prefilled ? draft : issue) { UseShellExecute = true });
                                opened = true;
                            }
                            catch (Exception)
                            {
                                PowerShellHost.Log("Could not open GitHub Issues.");
                            }
                            reply.body = json.Serialize(new { ok = true, opened, prefilled, copied });
                        }
                        if (uri.AbsolutePath == "/uninstall-app" || uri.AbsolutePath == "/uninstall-app-and-engine")
                            BeginInvoke((Action)(() => ConfirmUninstall(uri.AbsolutePath == "/uninstall-app-and-engine")));
                    }
                    if (reply.status == 200 && args.Request.Method == "POST" &&
                        (uri.AbsolutePath == "/choose-download-folder" || uri.AbsolutePath == "/choose-preset-folder" ||
                         uri.AbsolutePath == "/choose-game-client"))
                    {
                        var location = new JavaScriptSerializer().Deserialize<DesktopAction>(reply.body);
                        bool preset = uri.AbsolutePath == "/choose-preset-folder";
                        bool game = uri.AbsolutePath == "/choose-game-client";
                        string description = game ? "Choose the installed Arma Reforger game folder."
                            : preset ? "Choose a packed mod folder or a folder containing several."
                            : "Choose where to store the addons folder. Applies after reopening the downloader.";
                        using (var picker = new FolderBrowserDialog { Description = description, ShowNewFolderButton = !preset && !game })
                        {
                            string folder = preset || game ? location.folder : Path.GetDirectoryName(location.next);
                            if (Directory.Exists(folder)) picker.SelectedPath = folder;
                            if (picker.ShowDialog(this) == DialogResult.OK)
                            {
                                string route = game ? "/save-game-client" : preset ? "/edit-preset" : "/save-download-folder";
                                string action = preset ? "&action=folder" : "";
                                reply = await host.SendAsync(route + uri.Query + action + "&folder=" + Uri.EscapeDataString(picker.SelectedPath), "POST");
                            }
                        }
                    }
                    if (reply.status == 200 && args.Request.Method == "POST" &&
                        (uri.AbsolutePath == "/join-server" || uri.AbsolutePath == "/open-addons-folder"))
                    {
                        var action = new JavaScriptSerializer().Deserialize<DesktopAction>(reply.body);
                        if (uri.AbsolutePath == "/join-server" && action.directJoin == null)
                        {
                            string destination = action.url ?? "";
                            if (!Regex.IsMatch(destination, @"\Asteam://run/1874880//[A-Za-z0-9_-]{16,2048}={0,2}/\z"))
                                throw new InvalidDataException("The Steam invite was invalid.");
                            Process.Start(new ProcessStartInfo(destination) { UseShellExecute = true });
                        }
                        else if (uri.AbsolutePath == "/open-addons-folder")
                        {
                            string destination = action.folder;
                            if (String.IsNullOrEmpty(destination) || !Path.IsPathRooted(destination) || !Directory.Exists(destination))
                                throw new DirectoryNotFoundException("The addons folder is unavailable.");
                            Process.Start(new ProcessStartInfo(destination) { UseShellExecute = true });
                        }
                        if (uri.AbsolutePath == "/join-server" && Regex.IsMatch(action.receipt ?? "", @"\A[0-9a-f]{32}\z"))
                        {
                            try { await host.SendAsync("/record-server-join" + uri.Query + "&receipt=" + action.receipt, "POST"); }
                            catch (Exception error) { PowerShellHost.Log("Recent server: " + error.Message); }
                        }
                        reply.body = new JavaScriptSerializer().Serialize(new { msg = action.msg, directJoin = action.directJoin });
                    }
                }
            }
            catch (Exception error)
            {
                PowerShellHost.Log(error.Message);
                reply = new PowerShellHost.Reply
                {
                    status = 503, type = "application/json; charset=utf-8",
                    body = new JavaScriptSerializer().Serialize(new { error = error.Message })
                };
            }
            if (IsDisposed) return;
            string scriptPolicy = Regex.IsMatch(reply.nonce ?? "", "^[0-9a-f]{32}$")
                ? "'nonce-" + reply.nonce + "'" : "'none'";
            string headers = "Content-Type: " + reply.type + "\r\n"
                + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n"
                + "Content-Security-Policy: default-src 'self'; script-src " + scriptPolicy + "; "
                + "style-src 'self' 'unsafe-inline'; img-src data: https://ar-gcp-cdn.bistudio.com/image/ https://reforger.armaplatform.com/_next/static/media/; frame-ancestors 'none'; base-uri 'none'\r\n";
            var body = new MemoryStream(Encoding.UTF8.GetBytes(reply.body));
            args.Response = core.Environment.CreateWebResourceResponse(body, reply.status,
                reply.status < 400 ? "OK" : "Request failed", headers);
        }
    }

    private sealed class DesktopAction
    {
        public string url { get; set; }
        public string folder { get; set; }
        public string msg { get; set; }
        public string next { get; set; }
        public string receipt { get; set; }
        public Dictionary<string, string> directJoin { get; set; }
    }

    protected override void OnFormClosing(FormClosingEventArgs args)
    {
        if (installing && args.CloseReason == CloseReason.UserClosing)
        {
            args.Cancel = true;
            MessageBox.Show(this, "Use Cancel download or wait for engine setup to finish before closing.",
                Program.Title, MessageBoxButtons.OK, MessageBoxIcon.Information);
        }
        if (!args.Cancel && args.CloseReason == CloseReason.UserClosing && backend != null && !downloadsStopped)
        {
            args.Cancel = true;
            StopDownloadsAndClose();
        }
        if (args.Cancel && installing) restartForUpdate = false;
        base.OnFormClosing(args);
        if (!args.Cancel && args.CloseReason == CloseReason.UserClosing && uninstallRequested)
        {
            try { AppUninstall.WhenClosed(runtime, root, uninstallEngine, uninstallStandaloneEngine); }
            catch (Exception error)
            {
                args.Cancel = true;
                uninstallRequested = false;
                downloadsStopped = false;
                Enabled = true;
                PowerShellHost.Log("Uninstall preparation failed: " + error);
                MessageBox.Show(this, error.Message, "Uninstall", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }
        else if (!args.Cancel && args.CloseReason == CloseReason.UserClosing && pendingAppUpdate != null)
        {
            try { AppUpdates.ApplyWhenClosed(runtime, pendingAppUpdate, restartForUpdate); }
            catch (Exception error)
            {
                PowerShellHost.Log("Could not start app updater: " + error);
                if (restartForUpdate)
                {
                    args.Cancel = true;
                    restartForUpdate = false;
                    downloadsStopped = false;
                    Enabled = true;
                    ShowUpdateMessage("Couldn’t start the updater. Try again or download the latest EXE from GitHub.");
                }
            }
        }
    }

    private async void StopDownloadsAndClose()
    {
        if (stoppingDownloads) return;
        stoppingDownloads = true;
        Enabled = false;
        try
        {
            await PowerShellHost.StopDownloadsAsync(runtime, root);
            downloadsStopped = true;
            Close();
        }
        catch (Exception error)
        {
            restartForUpdate = false;
            uninstallRequested = false;
            PowerShellHost.Log("Closing downloader: " + error);
            Enabled = true;
            MessageBox.Show(this, "Couldn’t stop the download engine. Try closing the app again.",
                Program.Title, MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        finally { stoppingDownloads = false; }
    }

    protected override void OnFormClosed(FormClosedEventArgs args)
    {
        StopEngineSearch();
        if (backendRead != null) backendRead.Dispose();
        if (backend != null) backend.Dispose();
        base.OnFormClosed(args);
    }
}
