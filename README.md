# Arma Reforger Mod Downloader

Browse Arma Reforger servers and Workshop mods, then queue downloads before you join. The desktop app runs on Windows and Linux.

You can download mods without installing the game. The downloader uses the free Arma Reforger dedicated server.

On Windows, mods download by default to **Documents → My Games → ArmaReforger → addons**. To use another drive or folder, open **Downloads → Download location → Choose folder**, then close and reopen the app. The picker accepts an existing **addons** folder or a folder that will contain one. Your existing files stay where they are.

To use a custom folder in the game, copy the Steam launch option shown under **Download location**. Paste it into Arma Reforger’s **Properties → General → Launch Options**. Remove that option if you return to the default folder.

[Download for Windows x64](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest/download/ReforgerModDownloader.exe) · [Download for Linux x64](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest/download/ReforgerModDownloader-linux-x64.tar.gz) · [Project website](https://goxy701.github.io/arma-reforger-mod-downloader/) · [Releases](https://github.com/goxy701/arma-reforger-mod-downloader/releases/latest)

## Install on Windows or Linux

**Windows.** Run the EXE. To install the server, select **Install engine**. You'll need about 20 GB, plus room for mods. [WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/)

**Linux.** Extract the archive and run `./ReforgerModDownloader`. Install PowerShell 7, SteamCMD, and the GTK 3 and WebKitGTK 4.1 Python bindings. On Ubuntu or Debian, install `python3-gi`, `gir1.2-gtk-3.0`, and `gir1.2-webkit2-4.1`. The app reuses a native dedicated server if it finds one.

The app checks Steam libraries, including libraries on other drives. Engine setup also searches accessible local folders for a standalone install and offers to use it. You can select the engine's folder yourself.

Select **Continue without engine** to open the dashboard. The app remembers that choice. When you're ready to download mods, select **Install engine** in **Downloads** or **App settings**.

## Download a server's mod list

Open **Servers** to search by name or scenario and filter by region, platform, and mod support. Select **Track & queue mod list** beside a server to save it and queue its missing mods. Select the server name for its player history and mod details. Use **Favorites** and **Recently joined** to revisit servers from the browser.

Open **Presets** to build a mod list or copy one from a server. In **Add mods**, search by name, author, or Workshop ID. **Download & add** enables the mod in your preset and queues any missing Workshop dependencies. You can also choose a folder with packed local mods. Disabling a mod asks for confirmation when other mods would also be disabled. **Save to game** adds the preset to Reforger’s Workshop, even before downloads finish. **Play preset** launches through Steam once the mods are ready and Reforger is closed. Open **More** to review server changes.

If two servers ask for different versions of the same mod, use **Track & queue** or **Queue first** for the server you plan to join.

Select one or more **Population** options to filter online servers. **None** means empty and **Full** means at capacity. **Low**, **Medium**, and **High** divide the space between into thirds.

Select **Join** in Servers or Library to open the server's Steam invite. Arma Reforger must be installed to play. The browser automatically measures latency to the directory's regional ping sites. The number beside a server is its regional measurement. Sort by lowest regional latency or set a maximum under **More filters**.

Use the star in **Servers** to save a favorite. **Library** shows favorites and recent Steam joins started from the app.

**Workshop** searches by name, author, tag, or mod ID. Open an item for screenshots, dependencies, version history, and release notes. You can copy mod-list JSON from Workshop and server details. Select **Queued** or **Installed** on a Workshop item to find it in Downloads or Library.

The small menu button in the dashboard opens **App settings** for updates, the download location, and uninstall options. At startup, the app offers **Update** or **Skip** when a new release is available. On Linux, **Update** opens the release page for the new package.

In **App settings**, select **Report an issue** to open GitHub's new issue form with the diagnostics filled in. Review the draft, describe what happened, and add steps to reproduce it before submitting. The app also copies a backup to the clipboard. The report uses app and platform versions, aggregate queue and inventory state, and counts of known errors.

If a download gets stuck, pause it and run **Verify mods**. Results appear under **Queue tools**. For a confirmed truncated package, **Back up & requeue** moves the incomplete files into `incomplete-addons` beside the active `addons` folder. Select **Start** to try a fresh download. Close the game before repairing a package.

In **Library**, expand a saved server to see its current scenario, region, platforms, and player count. **Lock mod list** freezes that saved list and protects its addon files from deletion by the app. **Delete mod list** removes the tracked server and its unprotected mods from the current download location. Close the game and pause downloads first. Use **Remove** to untrack a server and keep its files. The on-disk count includes complete local mods, with version differences called out separately. Open **Player history & live mods** for the full report.

On Linux, the desktop app finds the game's Steam Proton profile. Its default is `steamapps/compatdata/1874880/pfx/drive_c/users/steamuser/Documents/My Games/ArmaReforger` inside the Steam library. Set `RFMM_GAME_PROFILE` for a custom profile, `RFMM_HOME` for the engine folder, or `RFMM_DATA` for the queue and log folder.

[Build and tests](docs/TESTING.md) · [License](LICENSE)

## Screenshots

The downloader with public servers and Workshop mods. Player counts and mod versions reflect the listings at the time of capture.

![Downloads dashboard showing batch progress and the mod queue](docs/screenshots/downloads.png)

![Server browser with regional latency, player counts, and favorites](docs/screenshots/servers.png)

![Public server artwork, player history, and its mod list](docs/screenshots/server-details.png)

![Workshop search with category and tag filters](docs/screenshots/discover.png)

![Workshop mod artwork and details](docs/screenshots/mod-details.png)

![Library showing live details for a saved server](docs/screenshots/library.png)
