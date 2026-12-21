"""Black-box tests of the compiled helper with disposable real BEAM releases.
Python is a developer test runner only; none of it is installed with Bowser.
"""
import asyncio
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import struct
import tempfile
import termios
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / 'shell/.build/debug/BowserBackendHost'
TOOL = ROOT / 'shell/.build/debug/BowserRuntimeTool'

async def receive(reader):
    size, = struct.unpack('>I', await reader.readexactly(4))
    return json.loads(await reader.readexactly(size))

def send(writer, message):
    data = json.dumps(message).encode()
    writer.write(struct.pack('>I', len(data)) + data)

async def request(path, message):
    reader, writer = await asyncio.open_unix_connection(str(path))
    try:
        send(writer, message)
        return await asyncio.wait_for(receive(reader), 30)
    finally:
        writer.close()
        await writer.wait_closed()

async def until(predicate, timeout=20):
    async def check():
        while not predicate(): await asyncio.sleep(.01)
    await asyncio.wait_for(check(), timeout)

class StartupTests(unittest.TestCase):
    def test_mobile_state_schema_is_rejected_before_starting_backend(self):
        with tempfile.TemporaryDirectory(prefix='bs.', dir='/tmp') as directory:
            root = Path(directory)
            runtime = root / 'app'
            runtime.mkdir()
            (runtime / 'HANDOFF.json').write_text('{"protocol":1,"state_schema":3}')
            result = subprocess.run([str(HOST), str(root), str(runtime)],
                                    capture_output=True, text=True, timeout=3)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('incompatible', result.stderr)
            self.assertFalse((root / 'backend/host.sock').exists())

    def test_invalid_release_exits_and_releases_socket(self):
        with tempfile.TemporaryDirectory(prefix='bs.',dir='/tmp') as directory:
            root=Path(directory); runtime=root/'app'; runtime.mkdir()
            (runtime/'HANDOFF.json').write_text('{"protocol":999,"state_schema":5}')
            result=subprocess.run([str(HOST),str(root),str(runtime)],capture_output=True,text=True,timeout=3,env={**os.environ,'PATH':'/nonexistent'})
            self.assertNotEqual(result.returncode,0)
            self.assertIn('incompatible',result.stderr)
            self.assertFalse((root/'backend/host.sock').exists())

@unittest.skipUnless(os.environ.get('BOWSER_TEST_RELEASE'), 'requires an actual built release')
class ReleaseTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='bh.', dir='/tmp')
        self.home = Path(self.temp.name)
        self.runtime = self.home / 'app'
        self.runtime.mkdir()
        shutil.copytree(os.environ['BOWSER_TEST_RELEASE'], self.runtime / 'brain')
        (self.runtime / 'HANDOFF.json').write_text('{"protocol":1,"state_schema":5}')
        self.engine = self.home / 'engine-fixture'
        self.engine.write_bytes(struct.pack('<8I', 0xFEEDFACF, 0, 0, 0, 1, 24, 0, 0) + struct.pack('<2I', 0x1B, 24) + bytes([1]) * 16)
        (self.home / 'mods').mkdir()
        (self.home / 'mods/Counter.ex').write_text('''
# bowser-profile: personal
        defmodule HandoffCounter do
          use BowserBrain.Mod, handoff: true
          def init_mod(_) do
            File.write!(Path.join(BowserBrain.Paths.home(), "init-count"), "init\\n", [:append])
            BowserBrain.Bridge.cast_msg(%{op: "chrome", chrome: "add_button", id: "fixture_button"})
            BowserBrain.Chrome.set_theme(%{background: "#123456"})
            BowserBrain.Chrome.put_toolbar("handoff-status", %{t: "text", text: "Retained"}, [])
            %{count: 0}
          end
          def handle_event(%{"event" => "counter"}, state) do
            # Created only by live interaction, never by candidate compilation.
            runtime_key = String.to_atom("runtime_" <> Integer.to_string(state.count + 1))
            next = Map.put(%{state | count: state.count + 1}, runtime_key, true)
            BowserBrain.Store.put(__MODULE__, "count", next.count)
            next
          end
          def handle_event(_, state), do: state
        end
        ''')
        if self._testMethodName == 'test_start_compiles_mod_once_before_live_restore':
            with (self.home / 'mods/Counter.ex').open('a') as source:
                source.write('File.write!(Path.join(BowserBrain.Paths.home(), "compiles"), "compiled\\n", [:append])\n')
        self.native_writer = None
        self.hold_rpc_replies = False
        self.commands = []
        self.connections = 0
        self.resources = dict(version=1, session="fixture", next=1, revision="fixture",
                              windows=[], downloads=[])
        self.server = await asyncio.start_unix_server(self.native, path=str(self.home / 'brain.sock'))
        self.log = open(self.home / 'host.log', 'wb')
        pinned = self._testMethodName == 'test_staging_pins_its_runtime_instead_of_production_pointer'
        self.channel = 'staging' if self._testMethodName.startswith('test_staging_live') else 'stable'
        if pinned or self.channel == 'staging':
            (self.home/'backend').mkdir(exist_ok=True)
            (self.home/'backend/active.json').write_text(json.dumps({'runtime': str(self.home/'missing-production-runtime')}))
        started = time.monotonic()
        self.process = await asyncio.create_subprocess_exec(str(HOST), str(self.home), str(self.runtime),
            env={**os.environ, 'BOWSER_TEST_AGENT': '1', 'BOWSER_X_PORT': '0', 'BOWSER_UPDATE_CHANNEL': self.channel, 'BOWSER_RUNTIME_PINNED': '1' if pinned else '0', 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}, stdout=self.log, stderr=self.log)
        await until(lambda: (self.home / 'agent.sock').exists() or self.process.returncode is not None)
        self.assertIsNone(self.process.returncode, (self.home / 'host.log').read_text())
        await until(lambda: (self.home / 'init-count').exists())
        self.launch_seconds = time.monotonic() - started
        await asyncio.sleep(.1)

    async def test_staging_pins_its_runtime_instead_of_production_pointer(self):
        status = await self.control('status')
        self.assertEqual(Path(status['runtime']).resolve(), self.runtime.resolve())
        self.assertFalse(status['live_updates'])
        result = await self.control('update', runtime=str(self.runtime))
        self.assertFalse(result['ok'])
        self.assertIn('pinned', result['error'])

    async def test_staging_live_handoff_preserves_production_pointer(self):
        status = await self.control('status')
        self.assertTrue(status['live_updates'])
        self.assertEqual(status['channel'], 'staging')
        pointer = self.home/'backend/active.json'
        before = pointer.read_bytes()
        stage = self.home/'stage'
        shutil.copytree(self.runtime, stage/'runtime')
        import plistlib
        for bundle in [stage/'bundle', self.home/'Bowser.app']:
            (bundle/'Contents').mkdir(parents=True)
            (bundle/'Contents/Info.plist').write_bytes(plistlib.dumps({'BowserChannel': 'staging'}))
        pending = self.home/'updates/pending.json'
        pending.parent.mkdir()
        proc = await asyncio.create_subprocess_exec(str(TOOL), 'publish', str(pending), str(stage),
            str(self.runtime), str(self.home/'Bowser.app'), '0', '0', '--live')
        self.assertEqual(await proc.wait(), 0)
        self.event()
        await self.count(1)
        proc = await asyncio.create_subprocess_exec(str(TOOL), 'apply-update', str(pending))
        self.assertEqual(await proc.wait(), 0)
        manifest = json.loads(pending.read_text())
        self.assertTrue(manifest['backend_applied'])
        self.assertEqual(pointer.read_bytes(), before)
        self.assertEqual(json.loads((self.home/'backend/active-staging.json').read_text())['runtime'], manifest['live_runtime'])
        self.assertEqual(Path(manifest['live_runtime']).parent, self.home/'releases/staging')
        await self.count(1)
        self.assertEqual(self.connections, 1)
        wrong = self.home/'releases/wrong-channel'
        shutil.copytree(self.runtime, wrong)
        rejected = await self.control('update', runtime=str(wrong))
        self.assertFalse(rejected['ok'])

    async def native(self, reader, writer):
        self.connections += 1
        self.native_writer = writer
        hello = dict(op='hello', v=1, engine_build_id='01' * 16, engine_binary=str(self.engine), resources=self.resources, webviews=[1, 2], active=2,
            tabs=[dict(id=1, url='https://fixture.invalid/work', profile='work'),
                  dict(id=2, url='https://fixture.invalid/personal', profile='personal')])
        if self._testMethodName == 'test_crashed_beam_is_replaced_without_reconnecting_native':
            del hello['webviews']
        send(writer, hello)
        try:
            while True:
                msg = await receive(reader)
                self.commands.append(msg)
                if self.hold_rpc_replies and msg.get('op') in ('eval_js', 'page_screenshot', 'website_layout'):
                    continue
                if msg.get('op') == 'get_cookies':
                    send(writer, dict(op='cookies_result', id=msg['id'], cookies=[]))
                elif msg.get('op') == 'resource_snapshot':
                    send(writer, dict(op='resource_result', snapshot=self.resources))
                elif msg.get('op') in ('eval_js', 'native_screenshot', 'native_click', 'page_screenshot', 'website_layout'):
                    send(writer, dict(op='js_result', id=msg['id'], ok=True,
                        value=None if msg['op'] == 'eval_js' else {}))
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()

    async def tool(self, tool, **args):
        reader, writer = await asyncio.open_unix_connection(str(self.home / 'agent.sock'))
        writer.write(json.dumps(dict(tool=tool, args=args)).encode() + b'\n')
        try:
            return json.loads(await asyncio.wait_for(reader.readline(), 3))
        finally:
            writer.close()
            await writer.wait_closed()

    async def count(self, wanted):
        async def check():
            while True:
                # Commit schedules listener startup after restoring authority.
                # The native relay stays connected during this brief gap.
                try:
                    value = await self.tool('store_get', mod='HandoffCounter', key='count')
                except (ConnectionRefusedError, FileNotFoundError):
                    await asyncio.sleep(.02)
                    continue
                if value.get('value') == wanted:
                    return
                await asyncio.sleep(.02)
        await asyncio.wait_for(check(), 5)
        # Give the closed external connection's serving task time to exit.
        await asyncio.sleep(.03)

    def event(self):
        send(self.native_writer, dict(op='event', event='counter', id='fixture_button', profile='personal'))

    async def asyncTearDown(self):
        if self.process.returncode is None:
            try: await self.control('stop')
            except (OSError, asyncio.IncompleteReadError): self.process.terminate()
            await asyncio.wait_for(self.process.wait(), 10)
        self.server.close(); await self.server.wait_closed()
        self.log.close()
        self.temp.cleanup()

    async def control(self, op, **values):
        return await request(self.home / 'backend/host.sock', dict(op=op, **values))

    async def generation_status(self):
        # Only one active control endpoint after each settled operation.
        endpoints = list((self.home / 'backend').glob('g*/control.sock'))
        self.assertEqual(len(endpoints), 1)
        return await request(endpoints[0], dict(op='status'))

    def candidate(self, name='next'):
        target = self.home / 'releases' / name
        shutil.copytree(self.runtime, target)
        return target

    async def test_start_compiles_mod_once_before_live_restore(self):
        compiles = self.home / 'compiles'
        self.assertEqual(compiles.read_text().splitlines(), ['compiled'])
        self.event(); await self.count(1)
        result = await self.control('update', runtime=str(self.candidate()))
        self.assertTrue(result.get('ok'), result)
        self.event(); await self.count(2)
        self.assertEqual(compiles.read_text().splitlines(), ['compiled', 'compiled'])
        self.assertEqual((self.home / 'init-count').read_text().splitlines(), ['init'])

    async def test_native_verification_replies_survive_relay_id_translation(self):
        for tool, args in [('native_screenshot', {}), ('native_click', {'x': 12, 'y': 20}),
                           ('page_screenshot', {}), ('website_layout', {'action': 'get'})]:
            reply = await self.tool(tool, webview=2, **args)
            self.assertTrue(reply['ok'], reply)
            self.assertIn('id', next(c for c in reversed(self.commands) if c.get('op') == tool))

    async def test_native_disconnect_fails_pending_and_offline_calls_then_recovers(self):
        self.hold_rpc_replies = True
        pending = [asyncio.create_task(self.tool('page_screenshot', webview=2)),
                   asyncio.create_task(self.tool('website_layout', webview=2, action='get'))]
        await until(lambda: {'page_screenshot', 'website_layout'} <= {m.get('op') for m in self.commands})
        self.server.close()
        self.native_writer.close()
        await self.native_writer.wait_closed()
        await self.server.wait_closed()
        failed = {'ok': False, 'error': ':not_connected'}
        self.assertEqual(await asyncio.wait_for(asyncio.gather(*pending), 2), [failed, failed])
        self.assertEqual(await self.tool('native_screenshot', webview=2), failed)

        self.hold_rpc_replies = False
        self.server = await asyncio.start_unix_server(self.native, path=str(self.home / 'brain.sock'))
        await until(lambda: self.connections == 2)
        self.assertTrue((await self.tool('page_screenshot', webview=2))['ok'])

    async def test_installer_handoff_preserves_mod_heap_profiles_and_host_connection(self):
        def ready_count():
            return sum(msg.get('op') == 'resource_ready' for msg in self.commands)
        await until(lambda: ready_count() == 1)
        for _ in range(3): self.event()
        await self.count(3)
        core_before = (await self.generation_status())['core']
        stage = self.home / 'stage'
        shutil.copytree(self.runtime, stage / 'runtime')
        pending = self.home / 'updates/pending.json'
        pending.parent.mkdir()
        process = await asyncio.create_subprocess_exec(str(TOOL), 'publish', str(pending), str(stage), str(self.runtime), str(self.home / 'Bowser.app'), '0', '0', '--live')
        self.assertEqual(await process.wait(), 0)
        self.assertTrue(json.loads(pending.read_text())['backup_required'])
        sent = 3
        stop = asyncio.Event()
        async def traffic():
            nonlocal sent
            while not stop.is_set():
                self.event(); sent += 1
                await asyncio.sleep(.02)
        task = asyncio.create_task(traffic())
        try:
            process = await asyncio.create_subprocess_exec(str(TOOL), 'apply-update', str(pending), stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
            stdout, stderr = await process.communicate()
            self.assertEqual(process.returncode, 0, stderr.decode())
            self.assertTrue(json.loads(pending.read_text()).get('backend_applied'), stdout.decode())
        finally:
            stop.set(); await task
        await self.count(sent)
        self.assertEqual(self.connections, 1)
        # Handoff has no new native hello. The candidate must explicitly
        # recover pending intents once and then leave the idle peer alone.
        await until(lambda: ready_count() == 2)
        send(self.native_writer, dict(op='resource_result', result={'ok': True}, snapshot=self.resources))
        await asyncio.sleep(1.2)
        self.assertEqual(ready_count(), 2)
        self.assertEqual(sum(msg.get('op') == 'resource_snapshot' for msg in self.commands), 1)
        self.assertEqual((self.home / 'init-count').read_text(), 'init\n')
        state = await self.generation_status()
        self.assertEqual(state['profiles'], {'1': 'work', '2': 'personal'})
        self.assertFalse(state['restoring'])
        self.assertEqual(state['engine_build'], {'running': '01' * 16, 'disk': '01' * 16, 'stale': False})
        self.assertEqual(state['core'], core_before)
        profiles = [{'id': 'default', 'name': 'Personal'}, {'id': 'work', 'name': 'Renamed'}]
        (self.home / 'profiles.json').write_text(json.dumps(profiles))
        async def dock_profiles_refreshed():
            while not any(p['name'] == 'Renamed' for p in (await self.generation_status())['core']['tab_deck']['profiles']):
                await asyncio.sleep(.1)
        await asyncio.wait_for(dock_profiles_refreshed(), 7)
        self.assertEqual((await self.tool('shell_theme'))['theme'], {'background': '#123456'})
        (self.home / 'mods/Counter.ex').unlink()
        await until(lambda: any(m.get('chrome') == 'set_theme' and m.get('profile') == 'personal'
                               and m.get('theme') == {} for m in self.commands), 3)
        await until(lambda: any(m.get('chrome') == 'set_toolbars' and m.get('profile') == 'personal'
                               and m.get('toolbars') == [] for m in self.commands), 3)

        result = json.loads((self.home / 'backend/last-update.json').read_text())
        self.assertLess(result['handoff_ms'], 1000)
        forbidden = {'navigate', 'open_tab', 'close_tab', 'activate_tab', 'reload'}
        self.assertFalse([m for m in self.commands if m.get('op') in forbidden])
        print('NATIVE REAL RELEASE HANDOFF:', result, 'counter=', sent)

    async def test_engine_replacement_is_detected_without_restarting_native(self):
        self.engine.write_bytes(struct.pack('<8I', 0xFEEDFACF, 0, 0, 0, 1, 24, 0, 0) + struct.pack('<2I', 0x1B, 24) + bytes([2]) * 16)
        async def stale():
            while not (await self.generation_status())['engine_build']['stale']:
                await asyncio.sleep(.05)
        await asyncio.wait_for(stale(), 5)
        self.assertEqual(self.connections, 1)
        self.event(); await self.count(1)
        self.assertIn('engine is stale', (self.home / 'brain.log').read_text())

    async def test_core_only_session_updates_and_keeps_deck_and_menu_controls(self):
        (self.home / 'mods/Counter.ex').unlink()
        await asyncio.sleep(.7)
        before = (await self.generation_status())['core']
        result = await self.control('update', runtime=str(self.candidate()))
        self.assertTrue(result['ok'], result)
        after = (await self.generation_status())['core']
        self.assertEqual(before, after)
        self.assertEqual(after['tab_deck']['order'], [1, 2])
        self.assertEqual(after['tab_deck']['active'], 2)
        send(self.native_writer, dict(op='event', event='surface', surface='edge_dock', id='select', value='1'))
        await until(lambda: any(m.get('op') == 'activate_tab' and m.get('webview') == 1 for m in self.commands), 2)
        send(self.native_writer, dict(op='event', event='chrome_click', id='panel:edge_dock'))
        await asyncio.sleep(.05)
        self.assertFalse((await self.generation_status())['core']['panel_menu']['menu']['panel:edge_dock']['checked'])

    async def test_legacy_mod_defers_before_warming_candidate(self):
        (self.home / 'mods/Legacy.ex').write_text("defmodule LegacyHandoffFixture do\n use BowserBrain.Mod\nend\n")
        await asyncio.sleep(.7)
        result = await self.control('update', runtime=str(self.candidate()))
        self.assertFalse(result['ok'])
        self.assertIn('safe handoff contract', result['error'])
        self.assertEqual(len(list((self.home / 'backend').glob('g*'))), 1)
        self.event(); await self.count(1)

    async def test_quit_releases_backend_without_closing_native_server(self):
        send(self.native_writer, {'op': 'app_quit'})
        self.assertEqual(await asyncio.wait_for(self.process.wait(), 10), 0)
        self.assertFalse((self.home / 'backend/host.sock').exists())
        self.assertFalse(list((self.home / 'backend').glob('g*')))
        self.assertTrue(self.server.is_serving())

    async def quit_with_parked_reader(self, resume):
        self.hold_rpc_replies = True
        writer = self.native_writer
        fd = writer.get_extra_info('socket').fileno()
        def available_bytes():
            return struct.unpack('i', fcntl.ioctl(fd, termios.FIONREAD, bytes(4)))[0]

        writer.transport.pause_reading()
        before = available_bytes()
        call = asyncio.create_task(self.tool('page_eval', webview=2, js='/*' + 'z' * 2_000_000 + '*/ 1'))
        try:
            await until(lambda: available_bytes() > before + 4096, 3)
            url = 'https://fixture.invalid/quit'
            send(writer, dict(op='event', event='url_changed', webview=2, url=url, profile='personal'))
            send(writer, dict(op='app_quit'))
            if resume:
                await asyncio.sleep(.15)
                writer.transport.resume_reading()
            self.assertEqual(await asyncio.wait_for(self.process.wait(), 8), 0)
            writer.transport.resume_reading()
            await asyncio.wait_for(writer.wait_closed(), 3)
            self.assertIn(url, (self.home / 'session.json').read_text())
            ops = [m.get('op') for m in self.commands]
            if resume:
                self.assertLess(ops.index('eval_js'), ops.index('quit_ready'))
            else:
                self.assertNotIn('quit_ready', ops)
        finally:
            writer.transport.resume_reading()
            await asyncio.gather(call, return_exceptions=True)

    async def test_quit_acknowledges_after_stalled_reader_resumes(self):
        await self.quit_with_parked_reader(resume=True)

    async def test_quit_finishes_when_reader_stays_stalled(self):
        await self.quit_with_parked_reader(resume=False)

    async def test_incompatible_release_never_pauses_active_backend(self):
        candidate = self.candidate()
        (candidate / 'HANDOFF.json').write_text('{"protocol":999,"state_schema":5}')
        result = await self.control('update', runtime=str(candidate))
        self.assertFalse(result['ok']); self.assertIn('incompatible', result['error'])
        self.event(); await self.count(1)

    async def test_duplicate_host_does_not_steal_socket_or_spawn_brain(self):
        other = await asyncio.create_subprocess_exec(str(HOST), str(self.home), str(self.runtime))
        self.assertEqual(await asyncio.wait_for(other.wait(), 3), 0)
        status = await self.control('status')
        self.assertEqual(status['pid'], self.process.pid)
        self.assertEqual(status['implementation'], 'swift')
        self.assertEqual(self.connections, 1)

    async def test_crashed_beam_is_replaced_without_reconnecting_native(self):
        for event in [dict(event='tab_opened', webview=3, profile='work'),
                      dict(event='url_changed', webview=3, url='https://fixture.invalid/replay'),
                      dict(event='title_changed', webview=3, title='Replay'),
                      dict(event='tab_kept', webview=3, kept=True, keep_id='work-pin'),
                      dict(event='tab_kept', webview=2, kept=True, keep_id='old-pin'),
                      dict(event='tab_kept', webview=2, kept=False, keep_id='old-pin'),
                      dict(event='tab_inactive', webview=2, last_active_at=123),
                      dict(event='webview_closed', webview=1), dict(event='tab_activated', webview=3),
                      dict(event='counter', profile='personal')]:
            send(self.native_writer, dict(op='event', **event))
        await self.count(1)
        rows = subprocess.check_output(['/bin/ps', '-axo', 'pid=,ppid=,comm='], text=True).splitlines()
        children = [int(parts[0]) for row in rows if len(parts := row.split(None, 2)) == 3 and int(parts[1]) == self.process.pid]
        self.assertEqual(len(children), 1)
        os.kill(children[0], signal.SIGKILL)
        await until(lambda: (self.home / 'init-count').read_text().count('init') == 2)
        self.assertEqual(self.connections, 1)
        self.assertEqual((await self.control('status'))['pid'], self.process.pid)
        dock = (await self.generation_status())['core']['tab_deck']
        self.assertEqual(dock['order'], [2, 3])
        self.assertEqual(dock['active'], 3)
        self.assertEqual(dock['tabs']['3']['title'], 'Replay')
        self.assertEqual(dock['tabs']['3']['url'], 'https://fixture.invalid/replay')
        await until(lambda: (self.home / 'session.json').exists())
        tabs = json.loads((self.home / 'session.json').read_text())['tabs']
        self.assertEqual(tabs[1]['keep_id'], 'work-pin')
        self.assertTrue(tabs[1]['kept'])
        self.assertNotIn('keep_id', tabs[0])
        self.assertEqual(tabs[0]['last_active_at'], 123)
        self.event(); await self.count(1)

    async def test_beam_exits_when_host_is_killed(self):
        beam_pid = int((await self.generation_status())['pid'])
        self.process.kill()
        await self.process.wait()

        def reaped():
            try:
                os.kill(beam_pid, 0)
                return False
            except ProcessLookupError:
                return True
        try:
            await until(reaped, 3)
        finally:
            if not reaped():
                os.kill(beam_pid, signal.SIGKILL)

    async def test_installed_launcher_starts_and_stops_native_host(self):
        await self.control('stop'); await asyncio.wait_for(self.process.wait(), 10)
        binaries=self.runtime/'bin'; binaries.mkdir()
        shutil.copy2(ROOT/'bin/bowser',binaries/'bowser')
        shutil.copy2(HOST,binaries/'backend-host')
        shutil.copy2(TOOL,binaries/'detach')
        env={**os.environ,'BOWSER_TEST_AGENT':'1','BOWSER_HOME':str(self.home),'BOWSER_APP_DIR':str(self.runtime),'BOWSER_X_PORT':'0','PATH':'/usr/bin:/bin:/usr/sbin:/sbin'}
        try:
            launcher=await asyncio.create_subprocess_exec(str(binaries/'bowser'),'start-brain',env=env,stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.PIPE)
            stdout,stderr=await asyncio.wait_for(launcher.communicate(),15)
            self.assertEqual(launcher.returncode,0,stderr.decode())
            await until(lambda: (self.home/'init-count').read_text().count('init')==2)
            self.assertEqual((await self.control('status'))['implementation'],'swift')
            self.event(); await self.count(1)
        finally:
            stop=await asyncio.create_subprocess_exec(str(binaries/'bowser'),'stop-brain',env=env)
            await asyncio.wait_for(stop.wait(),15)
        self.assertFalse((self.home/'backend/host.sock').exists())
        self.assertFalse(list((self.home/'backend').glob('g*')))

    async def test_signal_shutdown_reaps_owned_children(self):
        self.process.terminate()
        await asyncio.wait_for(self.process.wait(), 10)
        self.assertFalse((self.home / 'backend/host.sock').exists())
        self.assertFalse(list((self.home / 'backend').glob('g*')))
        self.assertTrue(self.server.is_serving())

    def fake_candidate(self, mode):
        target = self.home / 'releases' / mode
        (target / 'brain/bin').mkdir(parents=True)
        (target / 'HANDOFF.json').write_text('{"protocol":1,"state_schema":5}')
        script = ROOT / 'tests/fixtures/handoff_candidate.py'
        executable = target / 'brain/bin/bowser_brain'
        executable.write_text('#!/bin/sh\nexec /usr/bin/python3 "' + str(script) + '" ' + mode + '\n')
        executable.chmod(0o755)
        return target

    async def test_candidate_death_rolls_back_before_authority(self):
        self.event(); await self.count(1)
        result = await self.control('update', runtime=str(self.fake_candidate('die')))
        self.assertFalse(result['ok'])
        self.event(); await self.count(2)
        self.assertEqual((self.home / 'init-count').read_text(), 'init\n')
        self.assertFalse((self.home / 'backend/active.json').exists())
        self.assertTrue((self.home / 'backend/last-rollback.json').exists())

    async def test_journal_failure_resumes_old_backend_without_losing_events(self):
        self.event(); await self.count(1)
        task = asyncio.create_task(self.control('update', runtime=str(self.fake_candidate('slow'))))
        await until(lambda: (self.home / 'restore.marker').exists())
        journal = self.home / 'backend/handoff.journal'
        journal.unlink(); journal.mkdir()  # Real filesystem write failure, no mocked host internals.
        self.event()
        result = await task
        self.assertFalse(result['ok'])
        await self.count(2)
        self.assertFalse((self.home / 'backend/active.json').exists())
        self.assertTrue((self.home / 'backend/last-rollback.json').exists())

if __name__ == '__main__': unittest.main()
