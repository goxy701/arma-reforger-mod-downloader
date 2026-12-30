**🚨 Before submitting a report, use the app’s Report issue button to include the diagnostic details. 🚨**

# Arma Reforger Mod Downloader

Browse Reforger servers and Workshop mods, then download the mods you need before joining.

[Windows x64](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest/download/ReforgerModDownloader.exe) · [Linux x64](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest/download/ReforgerModDownloader-linux-x64.tar.gz) · [Screenshot gallery](https://goxy701.github.io/arma-reforger-mod-downloader/) · [Release notes](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest)

## Features

- Server search, filters, favorites, and player history
- Workshop search, mod details, and version history
- Server mod queues, pause and resume, and file verification
- Custom download folders, mod presets, and launch support for Steam and local PC installations
- App updates and GitHub issue reporting with privacy-safe diagnostics

## Requirements

- **Windows** uses [WebView2](https://developer.microsoft.com/microsoft-edge/webview2/). Run the EXE.
- **Linux** requires PowerShell 7, GTK 3, and WebKitGTK 4.1. Extract the archive and run `./ReforgerModDownloader`.
- **Linux engine setup** uses your distribution's SteamCMD package. Ubuntu provides it in multiverse, and Debian provides it in non-free. On 64-bit Debian or Ubuntu, enable i386 packages if the SteamCMD package requires them. Launching a local Windows copy of Reforger uses Wine.
- **Mod downloads** use the free Arma Reforger dedicated server. Reuse an existing installation or select **Install engine**. Setup uses SteamCMD with anonymous login and requires about 20 GB.

## From a server to a playable preset

1. In **Servers**, choose **Track & queue mods**. The button changes to **In Library**, which opens that server’s saved list. Select a mod name to see its Workshop page and dependencies.
2. The **Downloads** tab shows how many mods are waiting. Select **Queued** or **Downloading** on a mod to find it in the queue. Adding mods to a paused queue keeps it paused until you select **Start / Resume**.
3. In **Library**, choose **Copy to preset** on a tracked server or **Add to preset** beside an installed mod. In **Presets**, the counts show which mods are installed, queued or missing. Choose **Queue missing mods** for the rest.
4. Once the mods are installed, choose **Play preset** or **Save to game**. For multiplayer, use **Join** on the server.

## Use an existing game outside Steam

1. Open **App settings → Choose local game folder** and select the folder with your Arma Reforger executable. On Linux, this opens the Windows game with `wine` using the launcher's Wine environment.
2. In **Presets**, choose **Add Workshop mods** to browse the full catalog. Select **Add to preset** on a Workshop card or in its details, then choose the destination. Use **Add installed mods** for local addons. Select **Play preset** when the mods and dependencies are ready. For a separate launcher, select **More → Get local launch options** and copy the arguments.
3. To play a map or mission, open **Scenarios** in the game. The downloader checks Workshop scenario entries against the installed mod version and its local mission files when saving or preparing a preset.
4. To join a server, select **Join** in the downloader. Enter the code or the IP address and port in the game's **Multiplayer → Direct Join** screen. The game and server handle authentication, passwords, and client compatibility.

The downloader counts complete installed mods by Workshop ID. Use **Check version** beside an installed mod or **Check preset versions** to compare all mods in the selected local preset with Workshop. Arma Reforger handles mod updates and version compatibility.

**Save to game** replaces a game preset with the same name. The downloader keeps a backup of the prior game settings.

**Uninstall app and engine** shows the exact folder before removing a selected standalone dedicated server. Use the Steam Library for a Steam-managed server.

### Protect mods from cleanup

In **Library**, use **Manage list → Lock mod list** on a tracked server or **Lock mod** beside an installed mod. You can also lock a mod from its Workshop details. In **Presets**, use **More → Lock preset** to protect the preset, its mods, and their dependencies. Unlock the preset to edit its mod list or delete it.

In **Library → Installed mods**, choose **Delete unprotected mods** to review the folders and queue entries that would be removed, including items outside the current filter. The same preview appears under **Manage list → Delete mod list**. If the targets change before confirmation, the app asks you to review them again. Any remaining lock keeps a shared mod protected.

## Screenshots

![Unfiltered Arma Reforger server list with artwork, player counts, and regional latency](docs/screenshots/all-servers-v1.6.12.png)

![Server details with map art, player history, and required mods](docs/screenshots/server-details-v1.6.12.png)

![Workshop search results with mod cover art](docs/screenshots/discover-v1.6.12.png)

![Workshop mod details and artwork](docs/screenshots/mod-details-v1.6.12.png)

![Downloads with a server mod queue](docs/screenshots/downloads-v1.6.12.png)

![Library with a tracked server and its mods](docs/screenshots/library-v1.6.12.png)

[Build and tests](docs/TESTING.md) · [Architecture](docs/ARCHITECTURE.md) · [Security](docs/SECURITY.md) · [License](LICENSE)
