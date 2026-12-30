from base64 import urlsafe_b64encode
import importlib.machinery
import importlib.util
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from threading import Thread
import time
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit
from unittest.mock import Mock, patch


SERVER_ID = "11111111-1111-1111-1111-111111111111"
MOD_ID = "BBBBBBBBBBBBBBBB"
INVITE = urlsafe_b64encode(json.dumps({"id": SERVER_ID, "inviteToken": ""}).encode()).decode().rstrip("=")
SERVER = {
    "id": SERVER_ID, "name": "North Coast | Conflict", "scenarioName": "Conflict - Everon",
    "players": 128, "maxPlayers": 128, "queue": 7, "region": "london", "platforms": ["pc", "xbox", "psn"],
    "modCount": 1, "online": True, "battlEye": True, "joinable": True,
    "joinUrl": f"steam://run/1874880//{INVITE}/",
    "mods": [{"id": MOD_ID, "name": "Field Radio", "version": "1.4.0", "size": 1048576}],
}
MOD = {
    "id": MOD_ID, "name": "Field Radio", "author": "Équipe Everon", "version": "1.5.0",
    "size": 1048576, "summary": "Voice and text channels for squads.", "tags": ["SYSTEMS"],
    "subscriberCount": 1500, "description": 'Field radio <em data-rfmm-fixture>markup</em> & “quotes”.',
    "dependencies": [], "screenshots": ["https://example.invalid/image/foreign.jpg"],
}
SERVERS = [SERVER] + [
    {**SERVER, "id": f"11111111-1111-1111-1111-{index:012d}", "name": name, "scenarioName": scenario,
     "region": region, "players": players, "queue": queue, "modCount": count}
    for index, (name, scenario, region, players, queue, count) in enumerate([
        ("Everon Public Conflict", "Conflict - Everon", "frankfurt", 128, 0, 0),
        ("Coastal Rangers", "Combat Ops - Arland", "new_york", 128, None, 12),
        ("Midsummer Operations", "Game Master - Everon", "miami", 36, 0, 24),
        ("Northern Sectors", "Conflict - Arland", "london", 0, None, 8),
    ], start=2)
]
MODS = [MOD,
    {"id": "5965550F24A0C152", "name": "Where Am I", "author": "ValterB", "version": "1.2.0",
     "size": 201671, "tags": ["GPS", "SYSTEMS"], "summary": "Adds a location marker to the map.",
     "imageUrl": "https://ar-gcp-cdn.bistudio.com/image/b1dc/dc34a0ebdede5c38b9875012cce0e2a16edda7c3772b1ad6f37073e4ecaa/73057.jpg"},
    {"id": "595F2BF2F44836FB", "name": "RHS - Status Quo", "author": "Red Hammer Studios", "version": "0.17.5281",
     "size": 204512992, "tags": ["VEHICLES", "WEAPONS"], "summary": "Equipment, vehicles, and weapons.",
     "imageUrl": "https://ar-gcp-cdn.bistudio.com/image/7c58/a2ea07905fad8abb0e6eb56ab4bb01b003b81ea1b14b86024bd16a6323a1/14490.jpg"},
]


class SlowWorkshop(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        query = parse_qs(url.query)
        status = 200
        if query.get("search") == ["latency-test"]:
            time.sleep(2)
        routes = {
            "/v2/servers": {"data": SERVERS, "meta": {"totalServers": len(SERVERS), "totalPages": 1}},
            f"/v2/servers/{SERVER_ID}": {"server": SERVER},
            f"/v2/servers/{SERVERS[2]['id']}": {"server": {
                **SERVERS[2], "mods": [{**SERVER["mods"][0], "version": "1.0.0"}]}},
            f"/v2/servers/{SERVER_ID}/history": {"points": [{"t": 1700000000, "avg": 54, "max": 104}]},
            "/v2/mods": {"data": MODS, "meta": {"totalMods": len(MODS), "totalPages": 1}},
            f"/v2/mods/{MOD_ID}": {"mod": MOD},
            f"/v2/mods/{MOD_ID}/versions": {"data": {"versions": [{"version": "1.5.0", "published": True}]}},
            f"/v2/mods/{MOD_ID}/versions/1.5.0": {"data": {"version": "1.5.0", "changelog": "Improved radios.\nUpdated UI."}},
        }
        if url.path == "/v2/mods" and query.get("search"):
            search = query["search"][0].casefold()
            found = [mod for mod in MODS if search in mod["name"].casefold() or search in mod["author"].casefold()]
            routes[url.path] = {"data": found, "meta": {"totalMods": len(found), "totalPages": 1}}
            if not found:
                status = 503 if search == "directory outage" else 404
                routes[url.path] = {"error": {"code": "UNAVAILABLE" if status == 503 else "NOT_FOUND"}}
        reply = json.dumps(routes.get(url.path, {}), ensure_ascii=False).encode("utf-8")
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(reply)))
            self.end_headers()
            self.wfile.write(reply)
        except (BrokenPipeError, ConnectionResetError):
            # The smoke test closes the app while this request is still pending.
            pass

    def log_message(self, *_args):
        pass


with tempfile.TemporaryDirectory(prefix="reforger-linux-") as fixture:
    os.environ["RFMM_HOME"] = fixture
    os.environ["RFMM_DATA"] = str(Path(fixture) / "data")
    os.environ.pop("RFMM_GAME_PROFILE", None)
    os.environ.pop("RFMM_DOWNLOAD_ROOT", None)
    workshop = ThreadingHTTPServer(("127.0.0.1", 0), SlowWorkshop)
    Thread(target=workshop.serve_forever, daemon=True).start()
    os.environ["RFMM_API"] = f"http://127.0.0.1:{workshop.server_port}/v2"
    os.environ["RFMM_TEST_ALLOW_HTTP"] = "1"
    launcher = Path(__file__).with_name("ReforgerModDownloader")
    loader = importlib.machinery.SourceFileLoader("reforger", str(launcher))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    app = importlib.util.module_from_spec(spec)
    loader.exec_module(app)

    transport = app.Worker.__new__(app.Worker)
    transport.command = [sys.executable, "-u", "-c", """
import json, sys, time
for line in sys.stdin:
    path = json.loads(line)["path"]
    if path == "/slow":
        time.sleep(0.3)
    print("RFMM " + json.dumps({"body": path}))
"""]
    transport.options = []
    transport.environment = dict(os.environ)
    transport.log = Mock()
    transport.lock = app.Lock()
    transport.closed = False
    transport.last_restart = -float("inf")
    transport.start_process()
    try:
        transport.request_timeout = lambda path: 0.05 if path == "/slow" else 2
        try:
            transport.request("/slow", "POST")
        except RuntimeError as error:
            assert "still working" in str(error) and transport.process.poll() is None
        else:
            raise AssertionError("The slow request did not return a recoverable timeout.")
        time.sleep(0.5)
        assert transport.request("/next")["body"] == "/next"
    finally:
        transport.close()

    steamcmd = Path(fixture) / "fixture-steamcmd"
    steamcmd.write_text("""#!/usr/bin/python3
import os
from pathlib import Path
import sys

args = sys.argv[1:]
target = Path(args[args.index("+force_install_dir") + 1])
attempts = target / "attempts.txt"
attempt = int(attempts.read_text()) + 1 if attempts.exists() else 1
attempts.write_text(str(attempt))
if "+app_info_update" not in args or os.readlink("/proc/self/fd/0") != "/dev/null":
    sys.exit(2)
engine = target / "ArmaReforgerServer"
engine.write_text("fixture")
engine.chmod(0o755)
if attempt == 1:
    print("Missing configuration")
    sys.exit(3)
for relative in ("addons/core/core.gproj", "addons/data/ArmaReforger.gproj", "addons/data/data.pak"):
    asset = target / relative
    asset.parent.mkdir(parents=True, exist_ok=True)
    asset.write_text("fixture")
sys.exit(3)
""", encoding="utf-8")
    steamcmd.chmod(0o755)
    setup = app.Downloader()
    setup.update_progress = Mock(return_value=False)
    with patch.object(app.shutil, "disk_usage", return_value=SimpleNamespace(free=24 * 1024**3)):
        setup.install_engine(str(steamcmd))
    if (app.ENGINE.parent / "attempts.txt").read_text() != "2" or not os.access(app.ENGINE, os.X_OK):
        raise SystemExit("SteamCMD did not retry setup and report the installed engine.")
    app.ENGINE.unlink()

    cancelled_steamcmd = Path(fixture) / "cancel-steamcmd"
    cancelled_steamcmd.write_text("""#!/usr/bin/python3
from pathlib import Path
import sys
import time

target = Path(sys.argv[sys.argv.index("+force_install_dir") + 1])
(target / "partial.pak").write_bytes(b"partial")
time.sleep(60)
""", encoding="utf-8")
    cancelled_steamcmd.chmod(0o755)
    partial = app.HOME / ".rfmm-engine-download/armar-server/partial.pak"
    with patch.object(app.shutil, "disk_usage", return_value=SimpleNamespace(free=24 * 1024**3)):
        cancelling = setup.pool.submit(setup.install_engine, str(cancelled_steamcmd))
        try:
            deadline = time.monotonic() + 5
            while not partial.is_file() and time.monotonic() < deadline:
                time.sleep(0.05)
            assert partial.is_file(), "The cancellable engine fixture did not write any files."
        finally:
            setup.cancel_install()
        assert cancelling.result(timeout=8) is False
    assert not partial.parent.parent.exists()
    assert (app.ENGINE.parent / "addons/data/data.pak").is_file()

    # Discover a native Steam engine in a second library before installing another copy.
    profile = Path(fixture) / "user"
    apps = profile / ".local/share/Steam/steamapps"
    apps.mkdir(parents=True)
    other = Path(fixture) / "Steam Library"
    native = other / "steamapps/common/Reforger Server/ArmaReforgerServer"
    native.parent.mkdir(parents=True)
    native.write_text("fixture")
    native.chmod(0o755)
    (apps / "libraryfolders.vdf").write_text(f'"path" "{other}"')
    (other / "steamapps/appmanifest_1874900.acf").write_text('"installdir" "Reforger Server"')
    def populate_server_assets(folder):
        for relative in ("addons/core/core.gproj", "addons/data/ArmaReforger.gproj", "addons/data/data.pak"):
            asset = folder / relative
            asset.parent.mkdir(parents=True, exist_ok=True)
            asset.write_text("fixture")

    with patch.dict(os.environ, {"HOME": str(profile)}), patch.object(app, "ENGINE", Path(fixture) / "uninstalled"):
        assert app.find_engine() is None
        populate_server_assets(native.parent)
        if app.find_engine() != native:
            raise SystemExit("Could not detect the native engine in a Steam library.")
        (other / "steamapps/appmanifest_1874900.acf").unlink()
        default_folder = native.parent.with_name("Arma Reforger Server")
        native.parent.rename(default_folder)
        native = default_folder / native.name
        if app.find_engine() != native:
            raise SystemExit("Could not detect the native engine without a Steam manifest.")
        native.chmod(0o644)
        if app.find_engine() is not None:
            raise SystemExit("An engine without execute permissions was accepted.")
        standalone = Path(fixture) / "Custom Tools" / "Dedicated Server"
        standalone.mkdir(parents=True)
        binary = standalone / "ArmaReforgerServer"
        binary.write_text("fixture")
        binary.chmod(0o755)
        assert app.find_custom_engine(app.Event(), (standalone.parent,)) is None
        populate_server_assets(standalone)
        with patch.object(app.tempfile, "gettempdir", return_value=str(standalone)):
            assert app.find_custom_engine(app.Event(), (standalone.parent,)) is None
        assert app.find_custom_engine(app.Event(), (standalone.parent,)) == binary
        proton = "steamapps/compatdata/1874880/pfx/drive_c/users/steamuser/Documents/My Games/ArmaReforger"
        assert app.find_game_profile() == app.DATA / "game-profile"
        (other / "steamapps/appmanifest_1874880.acf").touch()
        assert app.find_game_profile() == other / proton and not app.find_game_profile().exists()

    for remove_engine in (False, True):
        uninstall = Path(fixture) / f"uninstall-{remove_engine}"
        launcher = uninstall / "package/ReforgerModDownloader"
        manifest = launcher.parent / "lib/.package-files"
        manifest.parent.mkdir(parents=True)
        manifest.write_text("page.html\n")
        (manifest.parent / "page.html").touch()
        launcher.touch()
        home = uninstall / "home"
        data = home / "data"
        data.mkdir(parents=True)
        (data / "batch1-serverconfig.json").touch()
        blocked_queue = data / "queue-blocked.flag"
        blocked_queue.touch()
        unrelated = data / "keep.txt"
        unrelated.touch()
        engine = home / "armar-server/ArmaReforgerServer"
        engine.parent.mkdir()
        engine.touch()
        game = uninstall / "game"
        game.mkdir()
        (game / "keep.pak").touch()
        private = home / "serverprofile"
        private.mkdir()
        (private / "addons").symlink_to(game, target_is_directory=True)
        server = uninstall / "Selected dedicated server"
        server.mkdir()
        standalone = server / "ArmaReforgerServer"
        standalone.write_text("fixture")
        standalone.chmod(0o755)
        populate_server_assets(server)
        if remove_engine:
            def assert_blocked(reason):
                try:
                    app.uninstall_package(launcher, manifest, home, data, game, remove_engine, standalone)
                except OSError as error:
                    assert reason in str(error) and launcher.is_file() and standalone.is_file()
                else:
                    raise AssertionError(f"Uninstall should have reported: {reason}")

            mixed = server / "ArmaReforger.exe"
            mixed.touch()
            assert_blocked("also contains the playable game")
            mixed.unlink()
            source = uninstall / "standalone-fixture.c"
            source.write_text("#include <unistd.h>\nint main(void) { for (;;) pause(); }\n", encoding="utf-8")
            subprocess.run(["cc", "-o", standalone, source], check=True)
            with subprocess.Popen([standalone]) as process:
                try:
                    assert os.readlink(f"/proc/{process.pid}/exe") == str(standalone)
                    assert_blocked("Close the selected dedicated server")
                finally:
                    process.terminate()
            mount = str(server / "Mounted assets").replace(" ", r"\040")
            read_text = Path.read_text

            def read_with_mount(path, *args, **kwargs):
                if path == Path("/proc/self/mountinfo"):
                    return f"17 1 0:1 / {mount} rw - ext4 /dev/test rw\n"
                return read_text(path, *args, **kwargs)

            with patch.object(Path, "read_text", read_with_mount):
                assert_blocked("Unmount")
        app.uninstall_package(launcher, manifest, home, data, game, remove_engine, standalone)
        assert not launcher.exists() and not private.exists() and not (data / "batch1-serverconfig.json").exists()
        assert not blocked_queue.exists()
        assert engine.exists() != remove_engine and (game / "keep.pak").is_file() and unrelated.is_file()
        assert server.exists() != remove_engine

    game = Path(fixture) / "test-game"
    os.environ["RFMM_GAME_PROFILE"] = str(game)
    addon = game / "addons" / f"FieldRadio_{MOD_ID}"
    addon.mkdir(parents=True)
    (addon / "data.pak").write_bytes(b"x")
    (addon / "meta").write_text(
        '{"meta":{"name":"Field Radio","selectedRev":0,"versions":[{"version":"1.0.0","package":{"files":[{"name":"data.pak","size":1}]}}]}}',
        encoding="utf-8",
    )
    patch_addon = game / "addons" / "Radio Patch"
    patch_addon.mkdir()
    (patch_addon / "data.pak").write_bytes(b"x")
    (patch_addon / "addon.gproj").write_text(
        f'GameProject {{\n GUID "AAAAAAAAAAAAAAAA"\n TITLE "Radio Patch"\n Dependencies {{ "{MOD_ID}" }}\n}}', encoding="utf-8"
    )
    app.DATA.mkdir(exist_ok=True)
    (app.DATA / "batch1-servers.json").write_text(json.dumps({
        "servers": [{"id": SERVER_ID, "name": SERVER["name"], "mods": SERVER["mods"]}],
    }), encoding="utf-8")
    (app.DATA / "batch1-serverconfig.json").write_text(json.dumps({
        "game": {"name": "Test", "scenarioId": "fixture", "mods": [
            {"modId": "ABCDEF0123456789", "name": "Linux fixture", "size": 128}
        ]}
    }), encoding="utf-8")

    class SmokeTest(app.Downloader):
        passed = False
        probe_started = False
        screenshots_started = False
        screenshots_done = False
        manual_app_update_checks = 0
        in_app_setup = 0
        uninstall_prompts = []
        observed = "The WebView has not evaluated a document yet."

        def do_activate(self):
            super().do_activate()
            search = self.engine_search_stop
            self.continue_without_engine.clicked()
            assert search and search.is_set() and self.engine_search_stop is None

        def open_dashboard(self):
            first = self.view is None
            super().open_dashboard()
            if self.window.get_child() is not self.view or not self.view.get_visible():
                self.observed = "The downloader did not replace engine setup."
                self.quit()
                return
            if first:
                app.GLib.timeout_add(500, self.check_queue)

        def show_setup(self):
            super().show_setup()
            if self.view is not None:
                assert self.continue_without_engine.get_label() == "Back to downloader"
                self.in_app_setup += 1
                self.continue_without_engine.clicked()

        def handle_request(self, manager, message):
            request = json.loads(message.get_js_value().to_json(0))
            path = urlsplit(request["path"])
            if path.path == "/measure-ping":
                future = app.concurrent.futures.Future()
                future.set_result({"status": 200, "type": "application/json",
                                   "body": json.dumps({"regions": {"london": 28, "new_york": 42}})})
                self.deliver_reply(request["id"], path, request["method"], future)
                return
            query = parse_qs(path.query)
            if path.path == "/browse" and query.get("sort") == ["ping"]:
                rows = [SERVERS[i] for i in (0, 4, 2, 1, 3)]
                if query.get("maxPing") == ["50"]:
                    rows = rows[:3]
                future = app.concurrent.futures.Future()
                future.set_result({"status": 200, "type": "application/json",
                                   "body": json.dumps({"servers": rows, "total": len(rows), "pages": 1, "page": 1})})
                self.deliver_reply(request["id"], path, request["method"], future)
                return
            super().handle_request(manager, message)

        def confirm_uninstall(self, remove_engine):
            self.uninstall_prompts.append(remove_engine)

        def check_app_update(self, manual=False):
            if manual:
                self.manual_app_update_checks += 1
            else:
                super().check_app_update(manual)

        def check_queue(self):
            self.view.evaluate_javascript(
                "JSON.stringify({uri:location.href, queue:document.getElementById('queue')?.textContent,"
                " notice:document.getElementById('say')?.textContent, title:document.title,"
                " bridge:typeof window.receiveReply, text:document.body?.textContent.slice(0, 100),"
                " probe:window.statusProbe, checking:document.getElementById('gbtxt')?.textContent.startsWith('Checking'),"
                " installed:!!LAST?.D.BBBBBBBBBBBBBBBB})",
                -1, None, app.ORIGIN, None, self.check_result, None,
            )
            return not self.passed

        def check_result(self, view, result, _data):
            try:
                self.observed = view.evaluate_javascript_finish(result).to_string()
            except app.GLib.Error as error:
                self.observed = str(error)
                return
            state = json.loads(self.observed)
            probe = state.get("probe")
            if probe and probe.get("finished") and not probe.get("passed"):
                self.window.close()
            elif probe and probe.get("passed"):
                if self.uninstall_prompts != [False, True]:
                    self.observed += "\nApp settings did not route both uninstall confirmations."
                    self.window.close()
                    return
                if self.manual_app_update_checks != 2:
                    self.observed += "\nThe footer version and App settings must each start a manual app update check."
                    self.window.close()
                    return
                if self.in_app_setup != 1 or not (app.DATA / "skip-engine-setup.flag").is_file():
                    self.observed += "\nEngine setup did not return to the dashboard or remember the initial skip."
                    self.window.close()
                    return
                if self.screenshots_done:
                    self.passed = True
                    self.window.close()
                elif not self.screenshots_started:
                    self.screenshots_started = True
                    self.capture_layouts()
            elif ("Linux fixture" in state.get("queue", "") and not state.get("notice")
                  and not state.get("checking") and state.get("installed") and not self.probe_started):
                self.probe_started = True
                self.view.evaluate_javascript("""
                    (() => {
                      const probe = window.statusProbe = {actionDone:false, finished:false};
                      const transfer = (samples, id='one') => ({queueRevision:'a',running:true,active:[{id,...samples}]});
                      const initial = sampleTransferRate(null,transfer({cachedB:0}),0);
                      const firstRate = sampleTransferRate(initial,transfer({cachedB:524288}),250);
                      const changedMod = sampleTransferRate(firstRate,transfer({cachedB:10485760},'two'),500);
                      const idleRate = sampleTransferRate(firstRate,transfer({cachedB:524288}),3000);
                      const resumedRate = sampleTransferRate(idleRate,transfer({cachedB:1048576}),3250);
                      const assembly = sampleTransferRate(firstRate,transfer({b:10485760,cachedB:524288}),500);
                      const changedSource = sampleTransferRate(firstRate,transfer({reportedB:10485760}),500);
                      const recorded = sampleTransferRate(changedSource,transfer({reportedB:11010048}),750);
                      const quiet = transfer({b:10485760, cachedB:524288, expB:10485760, age:12});
                      const stalled = transfer({b:10485760, age:31});
                      probe.speed = firstRate.speed === 2097152 && changedMod.speed === 0 &&
                                    idleRate.speed === 0 && resumedRate.speed === 2097152 &&
                                    assembly.current.get('one').bytes === 524288 &&
                                    changedSource.speed === 0 && recorded.speed === 2097152 &&
                                    activeTransferLabel(quiet,0) === 'Downloading' &&
                                    activeTransferLabel({...stalled,speedB:1048576,speedAge:12},0) === 'Downloading' &&
                                    activeTransferLabel(stalled,0) === 'Waiting for progress';
                      const name = '<em data-rfmm-fixture>text</em> & "quotes" and ' + String.fromCodePoint(0x2028);
                      const id = 'BBBBBBBBBBBBBBBB';
                      probe.sharedPoll = tick() === tick();
                      const inText = selector => {
                        const target = document.querySelector(selector);
                        return target.textContent.includes(name) && !target.querySelector('[data-rfmm-fixture]');
                      };
                      renderActive([{id, name, b:12}]);
                      const activeBar = document.querySelector('#act [role="progressbar"]');
                      probe.unknownSize = !activeBar.hasAttribute('aria-valuenow') &&
                                          document.getElementById('act').textContent.includes('12 B transferred');
                      renderQueue([{id, name}], {});
                      document.querySelector('#queue button').focus();
                      renderQueue([{id, name}], {});
                      probe.queueFocus = document.activeElement.dataset.id === id;
                      renderRec(Array.from({length:401}, (_,n)=>({id:String(n), name:'Installed '+n, b:1})));
                      probe.allInstalled = document.querySelectorAll('#rec .installed-item').length === 401;
                      renderRec([{id, name, b:1}]);
                      BR = [{id, name, players:0, maxPlayers:1, modCount:1}];
                      renderBrowse();
                      SRV = {servers:[{id, name, haveCount:0, mods:[{id, name}]}]};
                      renderSrv({}, {});
                      probe.liveServerCount = document.querySelector('#srv summary').textContent.includes('0 / 1 installed');
                      renderSrv({}, {[id]:1});
                      probe.liveServerCount &&= document.querySelector('#srv summary').textContent.includes('1 / 1 installed');
                      SRV.servers[0].mods[0].version = '99.0.0';
                      renderSrv({}, {[id]:1});
                      probe.liveServerCount &&= document.querySelector('#srv summary').textContent.includes('1 / 1 installed') &&
                          !!document.querySelector('#srv li [aria-label="Installed"]');
                      renderSrv({}, {});
                      MRES = {mods:[{id, name, author:name, size:1}], page:1, pages:1, total:1};
                      renderMods();
                      probe.mediaOrigins =
                        cdnImage('https://ar-gcp-cdn.bistudio.com/image/test/file.jpg') !== '' &&
                        cdnImage('https://ar-gcp-cdn.bistudio.com.attacker.invalid/image/test/file.jpg') === '' &&
                        cdnImage('https://ar-gcp-cdn.bistudio.com/image/../elsewhere') === '' &&
                        cdnImage('https://user@ar-gcp-cdn.bistudio.com/image/test/file.jpg') === '';
                      const mapCover = document.createElement('div');
                      const ownCover = 'https://ar-gcp-cdn.bistudio.com/image/test/file.jpg';
                      mapCover.hidden = true;
                      mapCover.innerHTML = serverCover({scenarioName:'Conflict - Everon', image:ownCover}) +
                                           serverCover({scenarioName:'Unidentified terrain'});
                      document.body.append(mapCover);
                      const mapImage = mapCover.querySelector('img');
                      const bundledCover = element => getComputedStyle(element).backgroundImage
                        .startsWith('url("data:image/webp;base64,UklGR');
                      const unknownCover = mapCover.lastElementChild;
                      probe.mediaOrigins &&= mapImage?.src === ownCover && mapImage.dataset.fallback === terrainArt.everon &&
                        serverCover({scenarioId:'{ECC61978EDCC2B5A}Missions/23_Campaign.conf'}).includes(terrainArt.everon) &&
                        serverCover({scenarioId:'Missions/BelleauWood.conf'}).includes(terrainArt['belleau wood']) &&
                        terrainImage({scenarioName:'Orlivka-AAS'}) === terrainArt.orlivka &&
                        terrainImage({scenarioId:'{A312AC798E06A5AF}Missions/Orlvika-AAS.conf'}) === terrainArt.orlivka &&
                        terrainImage({scenarioName:'New Everon'}) === terrainArt['new everon'] &&
                        terrainImage({scenarioName:'Everon and Arland'}) === '' &&
                        bundledCover(unknownCover) && !unknownCover.childElementCount;
                      mapImage.dispatchEvent(new Event('error'));
                      probe.mediaOrigins &&= mapImage.src === terrainArt.everon && !mapImage.dataset.fallback && !mapImage.hidden;
                      mapImage.dispatchEvent(new Event('error'));
                      probe.mediaOrigins &&= mapImage.hidden && bundledCover(mapImage.parentElement);
                      mapCover.remove();
                      probe.textOnly = ['#act','#queue','#rec','#bs','#srv','#mres'].every(inText);
                      probe.updateControlsRemoved = !document.querySelector('#checkModUpdates, #availableUpdates, [data-action="update"]');
                      probe.noInlineHandlers = ![...document.querySelectorAll('*')].some(element =>
                        [...element.attributes].some(attr => /^on[a-z]+$/i.test(attr.name)));
                      const dialog = document.getElementById('confirmAction');
                      document.getElementById('bclear').click();
                      probe.confirmed = dialog.open;
                      dialog.querySelector('[value="cancel"]').click();
                      renderAll();
                      fetch('/search-mods?q=latency-test').then(() => { probe.actionDone = true; });
                      setTimeout(async () => {
                        const start = performance.now();
                        const response = await fetch('/status');
                        probe.elapsed = performance.now() - start;
                        const statusPassed = response.ok && !probe.actionDone && probe.elapsed < 1000 &&
                                       probe.textOnly && probe.noInlineHandlers && probe.confirmed && probe.speed &&
                                       probe.sharedPoll && probe.unknownSize && probe.liveServerCount && probe.updateControlsRemoved &&
                                       probe.mediaOrigins && probe.queueFocus && probe.allInstalled;
                        try {
                          await checkDirectory();
                          probe.passed = statusPassed;
                        } catch (error) {
                          probe.discoveryError = String(error);
                        } finally {
                          probe.finished = true;
                        }
                      }, 150);
                      async function waitFor(selector,expectedText,attempts=80) {
                        for (let attempt = 0; attempt < attempts; attempt++) {
                          const element = document.querySelector(selector);
                          if (element && (!expectedText || element.textContent.includes(expectedText))) return element;
                          await new Promise(resolve => setTimeout(resolve, 75));
                        }
                        const status = location.hash === '#presets' ? ' / ' + document.getElementById('presetStatus').textContent : '';
                        throw new Error('Did not render ' + selector + status);
                      }
                      async function checkDirectory() {
                        const [downloading,queue] = [...document.querySelectorAll('.download-lists > details')]
                          .map(panel=>panel.getBoundingClientRect());
                        if (matchMedia('(min-width:752px)').matches &&
                            (Math.abs(downloading.width-queue.width)>1 || Math.abs(downloading.height-queue.height)>1)) {
                          throw new Error('The open download and queue panels must have matching dimensions.');
                        }
                        const setupButton = await waitFor('#installEngine:not([hidden])', 'Install engine');
                        setupButton.click();
                        await waitFor('#installEngine:not([hidden]):not(:disabled)');
                        if (document.getElementById('st').textContent !== 'Engine required') {
                          throw new Error('The queued download must show its missing engine requirement.');
                        }
                        const start = await post('start');
                        if (!start?.error?.includes('Choose Install engine in Downloads') || !LAST.queue.some(mod => mod.id === 'ABCDEF0123456789')) {
                          throw new Error('Starting without an engine must warn and preserve the queue.');
                        }
                        const notice = await waitFor('#sayNotice:not([hidden])', 'Install engine');
                        notice.querySelector('button').click();
                        if (!notice.hidden) throw new Error('Dismiss did not hide the warning.');
                        (await waitFor('#bverify')).click();
                        const verification = await waitFor('#vresNotice:not([hidden]) #verifySummary', 'complete');
                        if (!(verification.compareDocumentPosition(document.getElementById('queue')) & Node.DOCUMENT_POSITION_FOLLOWING) ||
                            verification.getBoundingClientRect().bottom > innerHeight) {
                          throw new Error('Verify results should be visible beside the queue tools.');
                        }
                        document.querySelector('#vresNotice button').click();
                        const support = document.querySelector('.support-link');
                        if (support.href !== 'https://ko-fi.com/goranbalsic' || !support.querySelector('img')?.naturalWidth) throw new Error('Ko-fi icon or link is missing.');
                        const report = await waitFor('.shell-actions [data-action="report-issue"]');
                        if (report.getBoundingClientRect().bottom > document.querySelector('.shell-footer').getBoundingClientRect().top) {
                          throw new Error('Report issue must sit above the footer divider.');
                        }
                        report.click();
                        await waitFor('#reportIssueStatus:not([hidden])', 'GitHub draft opened');
                        const reportShownAt = performance.now();
                        const reportDismissal = waitFor('#reportIssueStatus[hidden]', null, 170)
                          .then(()=>performance.now()-reportShownAt,()=>0);
                        const legal = document.querySelector('.shell-actions .shell-legal');
                        if (!legal.textContent.includes('no affiliation') || !legal.textContent.includes('trademarks') ||
                            legal.getBoundingClientRect().top < document.querySelector('.shell-footer').getBoundingClientRect().bottom) {
                          throw new Error('The affiliation and trademark notice must sit below the footer links.');
                        }
                        (await waitFor('[data-action="app-settings"]:not([hidden])')).click();
                        await waitFor('#appSettings[open] .packaged-only:not([hidden]) [data-action="uninstall-app"]');
                        (await waitFor('#appSettings[open] [data-action="check-app-update"]')).click();
                        const version = await waitFor('.shell-footer .support-link ~ #appVersion:not([hidden])');
                        if (version.textContent !== document.querySelector('#appSettings header + p').textContent.replace('Version ', 'v')) {
                          throw new Error('The footer must show the installed version.');
                        }
                        version.click();
                        for (const action of ['uninstall-app', 'uninstall-app-and-engine']) {
                          document.querySelector('[data-action="app-settings"]').click();
                          (await waitFor('#appSettings[open] [data-action="'+action+'"]')).click();
                        }
                        document.querySelector('nav a[href="#servers"]').click();
                        const serverId = '11111111-1111-1111-1111-111111111111';
                        let server = await waitFor('#bs [data-id="' + serverId + '"]');
                        if (!server.textContent.includes('North Coast')) throw new Error('Server name changed.');
                        if (document.querySelector('#bstatus span').textContent !== '5 servers') throw new Error('Server count label is incorrect.');
                        await waitFor('#bs [data-ping-region="london"]', '28 ms regional');
                        await waitFor('#bs [data-ping-region="frankfurt"]', 'Latency unavailable');
                        const serverFilters = document.getElementById('serverFilters');
                        const setFilter = (control,value) => {
                          control.value=value;
                          control.dispatchEvent(new Event('change',{bubbles:true}));
                        };
                        setFilter(serverFilters.elements.sort,'ping');
                        await waitFor('#bs .server-row:nth-child(3)', 'Northern Sectors');
                        document.getElementById('serverFilterOptions').open = true;
                        setFilter(document.getElementById('maxRegionPing'),'50');
                        await waitFor('#bstatus span','3 servers');
                        if (serverFilters.elements.region.value || !document.querySelector('#bs [data-ping-region="new_york"]')) {
                          throw new Error('Latency filtering must include multiple regions without choosing one.');
                        }
                        serverFilters.reset();
                        await waitFor('#bstatus span','5 servers');
                        await waitFor('#bs .server-actions [data-action="add-server"]', 'Track & queue mods');
                        document.getElementById('serverFilterOptions').open = true;
                        const counts = [...document.querySelectorAll('#bs .server-pop')].map(cell => cell.textContent);
                        if (!counts[0].includes('7 in queue') || !counts[1].includes('0 in queue') ||
                            !counts[2].includes('Queue not reported') || counts[3].includes('queue')) {
                          throw new Error('Server queue counts are incorrect.');
                        }
                        const full = document.querySelector('input[name="population"][value="full"]');
                        full.focus();
                        if (document.activeElement !== full) {
                          throw new Error('Population checkbox did not take focus. Focus is on ' + document.activeElement.tagName);
                        }
                        if (full.matches(':focus') && getComputedStyle(full).outlineStyle !== 'solid') {
                          throw new Error('Population checkbox focus ring is missing.');
                        }
                        full.click();
                        await waitFor('#bstatus span', '3 servers');
                        document.querySelector('input[name="population"][value="none"]').click();
                        await waitFor('#bstatus span', '4 servers');
                        document.getElementById('serverFilters').reset();
                        await waitFor('#bstatus span', '5 servers');
                        document.getElementById('serverFilterOptions').open = false;
                        const trackId = '11111111-1111-1111-1111-000000000003';
                        (await waitFor('#bs [data-action="server-details"][data-id="' + trackId + '"]')).click();
                        const track = await waitFor('#inspection [data-action="add-server"][data-id="' + trackId + '"]', 'Track & queue mod list');
                        track.click();
                        await waitFor('#inspection [data-action-result]', 'is in the list');
                        document.getElementById('inspection').close();
                        await waitFor('#bs [data-tracked-server="' + trackId + '"]:not([hidden])', 'In Library');
                        await post('remove-server?id=' + trackId);
                        SRVAt=0;await loadSrv();refreshTrackedRows();
                        server = await waitFor('#bs [data-id="' + serverId + '"]');
                        const star=document.querySelector('#bs [data-action="favorite-server"][data-id="'+serverId+'"]');
                        star.click();
                        await waitFor('#bs [data-action="favorite-server"][data-id="'+serverId+'"][aria-pressed="true"]');
                        document.querySelector('[data-action="server-scope"][data-scope="favorites"]').click();
                        await waitFor('#serverSaved:not([hidden]) [data-action="server-details"][data-id="'+serverId+'"]');
                        if (!document.getElementById('serverDirectory').hidden) throw new Error('Server scopes show overlapping lists.');
                        document.querySelector('[data-action="server-scope"][data-scope="all"]').click();
                        server.click();
                        const chart = await waitFor('#historyPlot canvas');
                        if (document.querySelector('#inspection [data-action="check-local-version"]')) {
                          throw new Error('Server details expose a mod version check.');
                        }
                        if (!chart.getContext('2d').getImageData(0,0,chart.width,chart.height).data.some(
                            (value,index) => index % 4 === 3 && value > 0)) throw new Error('Server history chart is blank.');
                        await waitFor('#inspection .fact-list', '7 in queue');
                        const filter = await waitFor('#serverModFilter');
                        filter.value = 'nothing matches';
                        filter.dispatchEvent(new Event('input', {bubbles:true}));
                        if (!document.querySelector('[data-mod-row]').hidden) throw new Error('Mod filter did not hide its row.');
                        filter.value = '';
                        filter.dispatchEvent(new Event('input', {bubbles:true}));
                        document.querySelector('[data-action=export-config]').click();
                        const config = JSON.parse(document.querySelector('.export-config').value);
                        if (config.game.mods.some(mod=>'version' in mod)) throw new Error('Export pinned a mod version.');
                        document.querySelector('[data-mod-row] [data-action=mod-details]').click();
                        const description = await waitFor('#inspection .description');
                        if (description.querySelector('[data-rfmm-fixture]') || !description.textContent.includes('<em ') ||
                            !document.getElementById('inspectionBody').textContent.includes('Équipe')) {
                          throw new Error('Workshop details broke text escaping or UTF-8.');
                        }
                        document.getElementById('modVersions').open = true;
                        (await waitFor('[data-action=version-notes]')).click();
                        await waitFor('.changelog[data-loaded]');
                        if (!document.querySelector('.changelog').textContent.includes('Updated UI.')) throw new Error('Release notes did not load.');
                        document.getElementById('inspection').close();
                        document.querySelector('nav a[href="#discover"]').click();
                        await waitFor('#mres .mod-card [data-id="BBBBBBBBBBBBBBBB"]', 'Field Radio');
                        if (!document.getElementById('mres').textContent.includes('Équipe')) throw new Error('Workshop name is unreadable.');
                        if (document.querySelector('#mstatus span').textContent !== '3 mods') throw new Error('Workshop count label is incorrect.');
                        (await waitFor('#mres [data-action="show-installed-mod"][data-id="BBBBBBBBBBBBBBBB"]')).click();
                        await waitFor('#library:not([hidden]) #rec [data-action="mod-details"][data-id="BBBBBBBBBBBBBBBB"]');
                        if (document.getElementById('fr').value!=='BBBBBBBBBBBBBBBB'||!document.getElementById('rec').closest('details').open) {
                          throw new Error('The Workshop installed shortcut did not reveal the matching mod.');
                        }
                        await checkFieldRadioVersion('#rec');
                        (await waitFor('#rec [data-action="lock-mod"][aria-pressed="false"]')).click();
                        await waitFor('#rec [data-action="lock-mod"][aria-pressed="true"]', 'Unlock mod');
                        (await waitFor('[data-action="delete-unprotected-mods"]')).click();
                        await waitFor('#confirmAction[open] #confirmTitle','Delete all unprotected mods?');
                        if (document.activeElement.value !== 'cancel') throw new Error('Bulk deletion did not focus Cancel first.');
                        document.querySelector('#confirmAction [value="cancel"]').click();
                        (await waitFor('#rec [data-action="lock-mod"][aria-pressed="true"]')).click();
                        await waitFor('#rec [data-action="lock-mod"][aria-pressed="false"]', 'Lock mod');
                        const queuedShortcut=document.createElement('div');
                        queuedShortcut.innerHTML=modAction({id:'ABCDEF0123456789'});
                        document.getElementById('library').append(queuedShortcut);
                        queuedShortcut.querySelector('[data-action="show-queued-mod"]').click();
                        queuedShortcut.remove();
                        await waitFor('#downloads:not([hidden]) #queue [data-action="mod-details"][data-id="ABCDEF0123456789"]');
                        if (document.getElementById('fq').value!=='ABCDEF0123456789') throw new Error('Queued shortcut did not filter by mod ID.');
                        SRVAt=0;await loadSrv();
                        document.querySelector('nav a[href="#library"]').click();
                        const favorite = await waitFor('#favorites [data-action="join-server"][data-id="'+serverId+'"]');
                        document.getElementById('favoriteServers').open=true;
                        favorite.click();
                        await waitFor('#recentServerList [data-action="join-server"][data-id="'+serverId+'"]');
                        document.querySelector('nav a[href="#servers"]').click();
                        (await waitFor('#servers:not([hidden]) [data-action="server-scope"][data-scope="recent"]')).click();
                        await waitFor('#serverSavedList [data-action="server-details"][data-id="'+serverId+'"]');
                        document.querySelector('[data-action="server-scope"][data-scope="all"]').click();
                        document.querySelector('nav a[href="#library"]').click();
                        const tracked = await waitFor('#srv [data-server="' + serverId + '"]');
                        tracked.open=true;
                        await waitFor('#srv .library-preview', '128 / 128 players');
                        const preview=document.querySelector('#srv .library-preview');
                        if (!preview.textContent.includes('Conflict - Everon') || !preview.textContent.includes('London') ||
                            !preview.textContent.includes('PlayStation') || !preview.textContent.includes('7 in queue')) {
                          throw new Error('The saved server preview is incomplete.');
                        }
                        document.querySelector('#srv [data-action="server-details"]').click();
                        await waitFor('#historyPlot canvas');
                        document.getElementById('inspection').close();
                        const manage=await waitFor('#srv .library-management');
                        manage.open=true;
                        manage.querySelector('[data-action="lock-server-mod-list"]').click();
                        const unlock=await waitFor('#srv [data-action="lock-server-mod-list"][aria-pressed="true"]', 'Unlock mod list');
                        if(unlock.closest('details').querySelector('[data-action="delete-server-mod-list"]')) throw new Error('Locked server shows delete action.');
                        unlock.click();
                        const deleteList=await waitFor('#srv [data-action="delete-server-mod-list"]');
                        deleteList.click();
                        await waitFor('#confirmAction[open] #confirmTitle','Delete server mod list?');
                        document.querySelector('#confirmAction [value="cancel"]').click();
                        deleteList.closest('[data-server]').querySelector('[data-action="preset-from-server"]').click();
                        await waitFor('#presetNameDialog[open] #presetCreate select[name="server"] option[value="' + serverId + '"]');
                        const create=document.getElementById('presetCreate');
                        for(let attempt=0; attempt<80 && create.querySelector('button').disabled; attempt++){
                          await new Promise(resolve=>setTimeout(resolve,75));
                        }
                        if(create.elements.server.value!==serverId || create.elements.name.value!=='North Coast') {
                          throw new Error('The server preset form did not retain the selected server.');
                        }
                        create.requestSubmit();
                        await waitFor('#presetEditorTitle','North Coast');
                        await waitFor('#presetEditor[aria-busy="false"] #presetMods li','Field Radio');
                        document.querySelector('#presetMore summary').click();
                        (await waitFor('#presetMore[open] [data-action="preset-lock"]')).click();
                        await waitFor('#presetEditor[aria-busy="false"] #presetLockStatus:not([hidden])','Locked preset');
                        if (!document.querySelector('[data-action="preset-delete"]').hidden || document.querySelector('#presetMods [data-action="preset-remove"]')) {
                          throw new Error('A locked preset exposes destructive actions.');
                        }
                        document.querySelector('#presetMore summary').click();
                        (await waitFor('#presetMore[open] [data-action="preset-lock"][aria-pressed="true"]','Unlock preset')).click();
                        await waitFor('#presetEditor[aria-busy="false"] #presetLockStatus[hidden]');
                        if (document.querySelector('#presetMods [data-action="check-local-version"]') ||
                            document.querySelector('[data-action="check-preset-versions"]:not([hidden])')) {
                          throw new Error('A server-linked preset exposes a mod version check.');
                        }
                        const search = (id, value) => {
                          const input = document.getElementById(id);
                          input.value = value;
                          input.dispatchEvent(new Event('input',{bubbles:true}));
                        };
                        search('presetSearch','does not exist');
                        if(document.querySelector('#presetMods li')) throw new Error('Preset search did not filter the mod list.');
                        await waitFor('#presetEmpty:not([hidden])','No mods match');
                        search('presetSearch','bbbbbbbbbbbbbbbb');
                        await waitFor('#presetMods li','Field Radio');
                        search('presetSearch','radio');
                        const addon={id:'BBBBBBBBBBBBBBBB', installed:false, explicit:true, known:true};
                        const pending={queue:[{id:addon.id}],A:{}};
                        if(!presetModDetails(addon,pending).includes('Queued')) throw new Error('Queued preset mod looks idle.');
                        pending.A[addon.id]=1;
                        if(!presetModDetails(addon,pending).includes('Downloading')) throw new Error('Active preset mod looks idle.');
                        addon.installed=true;
                        addon.version='1.0.0';
                        addon.requiredVersion='1.4.0';
                        if(presetNeedsDownload(addon)||presetModDetails(addon,pending).includes('Downloading')) {
                          throw new Error('An installed mod is presented as an update.');
                        }
                        if(document.querySelector('[data-action="preset-export"]').disabled || document.querySelector('[data-action="preset-play"]').disabled) {
                          throw new Error('An installed preset mod should allow Play and Save to game.');
                        }
                        (await waitFor('#presetEditor[aria-busy="false"] #presetMods [data-action="preset-remove"]')).click();
                        await waitFor('#presetStatus','Disabled 1 mod');
                        if(document.getElementById('confirmAction').open) throw new Error('Disabling one mod should apply directly.');
                        await waitFor('#presetEmpty:not([hidden])','Add mods to get started');
                        (await waitFor('#presetEditor[aria-busy="false"] [data-action="preset-add"]')).click();
                        await waitFor('#discover:not([hidden]) #workshopPresetBack:not([hidden])','Back to North Coast');
                        const findWorkshop = value => {
                          search('mq',value);
                          document.getElementById('workshopFilters').requestSubmit();
                        };
                        findWorkshop('grs team aio');
                        if (document.querySelector('#mres .mod-card')) throw new Error('Old Workshop cards were actionable during search.');
                        await waitFor('#mstatus','0 mods');
                        await waitFor('#mres','No mods match');
                        search('mq','');
                        await waitFor('#mstatus','3 mods');
                        findWorkshop('directory outage');
                        const retry = await waitFor('#mres [data-action="retry-list"]');
                        search('mq','ValterB');
                        retry.click();
                        await waitFor('#mres .mod-card','Where Am I');
                        findWorkshop('field radio');
                        const radioCard = await waitFor('#mres [data-action="preset-from-workshop"][data-id="BBBBBBBBBBBBBBBB"]');
                        radioCard.click();
                        const firstTarget = await waitFor('#workshopPresetDialog[open] select option','North Coast');
                        if (!firstTarget.selected) throw new Error('The Workshop picker did not default to the preset it opened from.');
                        document.querySelector('#workshopPresetDialog [data-action="preset-close"]').click();
                        radioCard.click();
                        (await waitFor('#workshopPresetDialog[open] button[type="submit"]:not([hidden]):enabled')).click();
                        await waitFor('#say','North Coast · Mod enabled');
                        if (location.hash!=='#discover' || document.getElementById('mq').value!=='field radio') {
                          throw new Error('Adding from a card disrupted Workshop browsing.');
                        }
                        document.getElementById('workshopPresetBack').click();
                        await waitFor('#presetEditor[aria-busy="false"] #presetMods [data-id="BBBBBBBBBBBBBBBB"]');
                        (await waitFor('#presetEditor[aria-busy="false"] [data-action="preset-add-installed"]:enabled')).click();
                        await waitFor('#presetAddDialog[open] #presetAddList li','Radio Patch');
                        search('presetAddSearch','radio patch');
                        (await waitFor('#presetAddList [data-action="preset-enable"]')).click();
                        await waitFor('#presetMods [data-id="AAAAAAAAAAAAAAAA"]');
                        (await waitFor('#presetAddDialog[open] [data-action="preset-close"]:enabled')).click();
                        (await waitFor('#presetMods [data-action="preset-remove"][data-id="BBBBBBBBBBBBBBBB"]')).click();
                        await waitFor('#confirmAction[open] #confirmCopy','Radio Patch');
                        document.querySelector('#confirmAction [value="cancel"]').click();
                        await waitFor('#presetEditor[aria-busy="false"] #presetMods [data-id="AAAAAAAAAAAAAAAA"]');
                        document.querySelector('#presetMore summary').click();
                        (await waitFor('#presetMore[open] [data-action="preset-rename"]')).click();
                        await waitFor('#presetNameDialog[open] #presetNameTitle','Rename preset');
                        create.elements.name.value='Radio loadout';
                        create.requestSubmit();
                        await waitFor('#presetEditorTitle','Radio loadout');
                        (await waitFor('#presetNew:enabled')).click();
                        await waitFor('#presetNameDialog[open] #presetNameTitle','New preset');
                        create.elements.name.value='Local radio preset';
                        create.requestSubmit();
                        await waitFor('#presetEditor[aria-busy="false"] #presetEditorTitle','Local radio preset');
                        const presetSelect = document.getElementById('presetSelect');
                        const localPresetId = presetSelect.value;
                        const radioPresetId = [...presetSelect.options].find(option=>option.textContent==='Radio loadout').value;
                        presetSelect.value=radioPresetId;
                        presetSelect.dispatchEvent(new Event('change',{bubbles:true}));
                        await waitFor('#presetEditor[aria-busy="false"] #presetEditorTitle','Radio loadout');
                        document.querySelector('nav a[href="#discover"]').click();
                        (await waitFor('#discover:not([hidden]) #mres [data-action="mod-details"][data-id="BBBBBBBBBBBBBBBB"]')).click();
                        (await waitFor('#inspection[open] [data-action="preset-from-workshop"]')).click();
                        await waitFor('#workshopPresetDialog[open] select option[value="'+localPresetId+'"]');
                        const picker = document.querySelector('#workshopPresetDialog select');
                        if (picker.value!==radioPresetId) throw new Error('The picker did not select the current preset.');
                        picker.value=localPresetId;
                        (await waitFor('#workshopPresetDialog[open] button[type="submit"]:not([hidden]):enabled')).click();
                        await waitFor('#inspection[open] [data-action-result]','Local radio preset · Mod enabled');
                        document.getElementById('inspection').close();
                        document.querySelector('nav a[href="#presets"]').click();
                        await waitFor('#presets:not([hidden]) #presetEditor[aria-busy="false"] #presetEditorTitle','Radio loadout');
                        presetSelect.value=localPresetId;
                        presetSelect.dispatchEvent(new Event('change',{bubbles:true}));
                        await waitFor('#presetEditor[aria-busy="false"] #presetMods [data-id="BBBBBBBBBBBBBBBB"]');
                        (await waitFor('#presetEditor[aria-busy="false"] [data-action="preset-add-installed"]:enabled')).click();
                        search('presetAddSearch','radio patch');
                        (await waitFor('#presetAddList [data-action="preset-enable"][data-id="AAAAAAAAAAAAAAAA"]:enabled')).click();
                        (await waitFor('#presetAddDialog[open] [data-action="preset-close"]:enabled')).click();
                        await checkFieldRadioVersion('#presetMods');
                        const beforeVersions = JSON.stringify(LAST.queue);
                        (await waitFor('[data-action="check-preset-versions"]:not([hidden])')).click();
                        await waitFor('#modVersionCheck[open] #modVersionResult','0 matching · 1 different · 1 could not be compared');
                        const versionRows = document.querySelectorAll('#modVersionRows li');
                        if (versionRows.length!==2 || !versionRows[0].textContent.includes('Field Radio') ||
                            !versionRows[1].textContent.includes('Installed version is unavailable.') ||
                            JSON.stringify(LAST.queue)!==beforeVersions) {
                          throw new Error('The comparison must cover only the selected preset and leave the queue intact.');
                        }
                        document.querySelector('#modVersionCheck form button').click();
                        document.querySelector('nav a[href="#library"]').click();
                        document.querySelector('[data-action="app-settings"]').click();
                        (await waitFor('#appSettings[open] [data-action="settings-download-location"]')).click();
                        await waitFor('#downloads:not([hidden]) .transfer #downloadLocation:not([hidden])');
                        await waitFor('#cnt', '0 of 1 mod complete');
                        await waitFor('#currentDownloadFolder','test-game');
                        document.querySelector('[data-action="change-download-location"]').click();
                        await waitFor('#nextDownloadFolder','Other drive');
                        if (!document.getElementById('currentDownloadFolder').textContent.includes('test-game') ||
                            !document.getElementById('steamDownloadArgument').value.includes('Other drive')) {
                          throw new Error('Changing the folder must preserve this session and show the Steam option.');
                        }
                        say('Test notification');
                        const timerStart = performance.now();
                        await waitFor('#sayNotice[hidden]', null, 160);
                        if (performance.now() - timerStart < 10000) throw new Error('Notification dismissed too early.');
                        if ((await reportDismissal) < 9850) throw new Error('The GitHub draft confirmation did not stay visible for ten seconds.');
                      }
                      async function checkFieldRadioVersion(list) {
                        const before = JSON.stringify(LAST.queue);
                        (await waitFor(list+' [data-action="check-local-version"][data-id="BBBBBBBBBBBBBBBB"]:enabled')).click();
                        await waitFor('#modVersionCheck[open] #modVersionResult','Installed 1.0.0 · Workshop 1.5.0. Versions differ.');
                        if (JSON.stringify(LAST.queue)!==before) throw new Error('A version check changed the download queue.');
                        document.querySelector('#modVersionCheck form button').click();
                      }
                    })()
                """, -1, None, app.ORIGIN, None, None, None)

        def capture_layouts(self):
            folder = os.environ.get("RFMM_SCREENSHOTS")
            if not folder:
                self.screenshots_done = True
                return
            directory = Path(folder)
            directory.mkdir(parents=True, exist_ok=True)
            layouts = [
                (view, label, width)
                for label, width in (("wide", 1024), ("narrow", 420))
                for view in ("downloads", "servers", "discover", "library")
            ]
            self.capture_next(directory, iter(layouts))

        def capture_next(self, directory, layouts):
            next_layout = next(layouts, None)
            if not next_layout:
                self.screenshots_done = True
                return False
            view, label, width = next_layout
            self.window.resize(width, 740)
            self.view.evaluate_javascript(
                f'dismissNotice("say"); document.querySelector(\'nav a[href="#{view}"]\').click()',
                -1, None, app.ORIGIN, None, None, None,
            )

            def take_screenshot():
                self.save_layout(directory / f"{view}-{label}.png")
                return self.capture_next(directory, layouts)

            app.GLib.timeout_add(350, take_screenshot)
            return False
        def save_layout(self, path):
            from gi.repository import Gdk
            width, height = self.window.get_size()
            pixbuf = Gdk.pixbuf_get_from_window(self.window.get_window(), 0, 0, width, height)
            pixbuf.savev(str(path), "png", [], [])

    test = SmokeTest()
    app.GLib.timeout_add_seconds(75, lambda: (test.quit(), False)[1])
    destination = Path(fixture) / "Other drive"
    destination.mkdir()
    picker = Mock()
    picker.run.return_value = app.Gtk.ResponseType.ACCEPT
    picker.get_filename.return_value = str(destination)
    with patch.object(app, "find_app_update", return_value=None), \
         patch.object(app, "find_engine", return_value=None), \
         patch.object(app, "find_custom_engine", return_value=None), \
         patch.object(app.Gtk.FileChooserNative, "new", return_value=picker), \
         patch.object(app.Gio.AppInfo, "launch_default_for_uri", return_value=True) as launch:
        test.run([sys.argv[0]])
        if test.passed:
            assert launch.call_count == 2
            draft = urlsplit(launch.call_args_list[0].args[0])
            fields = parse_qs(draft.query)
            assert draft.scheme == "https" and draft.netloc == "github.com"
            assert draft.path == f"/{app.REPOSITORY}/issues/new"
            assert fields["title"] == ["Downloader bug report"]
            assert "### Downloader diagnostics" in fields["body"][0]
            assert SERVER_ID not in fields["body"][0]
            launch.assert_called_with(SERVER["joinUrl"], None)
    workshop.shutdown()
    workshop.server_close()
    if not test.passed:
        log = app.DATA / "desktop.log"
        raise SystemExit(f"Linux dashboard did not load: {test.observed}\n{log.read_text() if log.exists() else ''}")
    if not (app.DATA / "queue-revision.txt").exists():
        raise SystemExit("Closing the Linux desktop did not pause the queue.")
    print("Linux desktop passed render, dialog, concurrent status, and shutdown checks.")
