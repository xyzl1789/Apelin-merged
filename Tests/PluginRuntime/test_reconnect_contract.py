"""断线恢复的源码契约，运行时还需 Swift 与真机回归。"""
from pathlib import Path
import unittest

RUNTIME = Path(__file__).resolve().parents[2] / 'Apelin/Plugins/Runtime'


def source(name):
    return (RUNTIME / f'Plugin{name}.swift').read_text()


class PluginRecovery(unittest.TestCase):
    def test_verified_generation(self):
        bridge = source('NativeBridge')
        self.assertLess(bridge.index('next.markReady()'), bridge.index('onAttach?(next, peer)'))
        server = source('HostServer')
        self.assertIn('changedNotification, &token, stateQueue', server)
        self.assertNotIn('changedNotification, &token, acceptQueue', server)
        self.assertIn('recoverNativePlugins(for: peer.identity, on: connection)', server)
        recovery = source('RuntimeEngine').split('func recoverNativePlugins(', 1)[1].split('func reloadAll()', 1)[0]
        for check in ['connection.isReady', 'restoredProcess != identity', '!restoredPluginIDs.contains(id)',
                      'PluginNativeCapability.native', 'entry.hasCurrentNativeGrant', 'current.nativeMasterOn', 'grant.hasCurrentNativeGrant']:
            self.assertLess(recovery.index(check), recovery.index('fresh.activate()'))
        self.assertNotIn('notify_post(', recovery)

    def test_late_event_requires_current_grant(self):
        event = source('JSContext').split('func notifyNativeEvent(', 1)[1].split('func activate()', 1)[0]
        for check in ['source?.isReady', 'entry.enabled', 'state.nativeMasterOn', 'entry.hasCurrentNativeGrant']:
            self.assertLess(event.index(check), event.index('handler.call('))

    def test_standard_actions_follow_upstream_fallbacks(self):
        client = source('HostClient')
        self.assertEqual(client.count('throw TransportFailure.notConnected'), 1)
        self.assertLess(client.index('throw TransportFailure.notConnected'), client.index('PluginHostServer.writeFrame'))
        for function in ['invokeUIMessage', 'invokeUISlot', 'runPetAction']:
            body = client.split('func ' + function + '(', 1)[1].split('\n    }', 1)[0]
            self.assertIn('catch {', body)
            self.assertIn('PluginRuntimeEngine.shared', body)
        ui_message = client.split('func invokeUIMessage(', 1)[1].split('func runPetAction(', 1)[0]
        self.assertIn('if await probeHost() != .standaloneDaemon', ui_message)
        listing = client.split('func listSummaries(', 1)[1].split('func reloadAll(', 1)[0]
        self.assertEqual(listing.count('try? await callSocket(method: "listPlugins", params: nil)'), 2)
        self.assertIn('PluginRuntimeEngine.shared.startIfNeeded()', listing)
        config = client.split('func updateConfig(', 1)[1].split('func invokeUIMessage(', 1)[0]
        self.assertIn('method: "updateConfig"', config)
        self.assertIn('PluginRuntimeEngine.shared.updateConfig(config, pluginID: pluginID)', config)
        for function in ['reloadAll', 'reload']:
            body = client.split('func ' + function + '(', 1)[1].split('\n    }', 1)[0]
            self.assertIn('try? await callSocket', body)
            self.assertIn('PluginRuntimeEngine.shared', body)

    def test_standard_plugin_rpc_matches_upstream_uid_boundary(self):
        client = source('HostClient').split('private func callSocketRaw(', 1)[1]
        server_source = source('HostServer')
        server = server_source.split('private func handleConnection(', 1)[1].split('private static func dispatch(', 1)[0]
        agent_auth = client.index('if PluginAgentHostRPC.contains(method)')
        self.assertLess(agent_auth, client.index('PluginAgentHostPeer.host(on: fd)'))
        self.assertIn('if let hostPeer, !hostPeer.stillOwnsPeer(on: fd)', client)
        self.assertIn('let requiresPeerAuthentication = PluginAgentHostRPC.contains(req.method)', server)
        self.assertLess(server.index('Self.readFrame(fd: fd)'), server.index('let applicationPeer ='))
        self.assertIn('guard !requiresPeerAuthentication || applicationPeer?.stillOwnsPeer(on: fd) == true', server)
        self.assertIn('getpeereid(clientFD, &peerUID, &peerGID)', server_source)
        self.assertNotIn('poll(&end', server)

    def test_enable_switch_uses_upstream_action_and_local_fallback(self):
        client = source('HostClient')
        toggle = client.split('func setEnabled(', 1)[1].split('func updateConfig(', 1)[0]
        self.assertEqual(toggle.count('PluginStore.shared.setEnabled('), 1)
        self.assertLess(toggle.index('try PluginStore.shared.setEnabled'), toggle.index('retireDisabledFallback'))
        self.assertIn('if enabled {', toggle)
        self.assertIn('method: "setEnabled"', toggle)
        self.assertIn('if let summary: PluginSummary = try? await callSocket(', toggle)
        self.assertIn('return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)', toggle)
        self.assertNotIn('"syncState"', toggle)
        self.assertIn('if initial == .standaloneDaemon { return initial }', client)
        self.assertIn('return PluginStore.shared.reconciledSummaries(summaries)', client)
        controller = (RUNTIME.parents[1] / 'Interface/Settings/Plugins/PluginsController.swift').read_text()
        self.assertIn('if self.refreshGeneration == generation', controller)
        self.assertIn('toggle.isOn = pending ?? summary.enabled', controller)
        self.assertIn('self.summaries[index].enabled = saved', controller)
        self.assertIn('error.readableMessage', controller)

    def test_saved_enable_is_not_activation_success(self):
        controller = (RUNTIME.parents[1] / 'Interface/Settings/Plugins/PluginsController.swift').read_text()
        toggle = controller.split('private func togglePlugin(', 1)[1].split('private func installCatalogItem(', 1)[0]
        reply, failure = toggle.split('} catch {', 1)
        self.assertLess(reply.index('self.summaries[index] = result'), reply.index('if enabled, result.state != .running'))
        self.assertIn('result.lastError', reply)
        self.assertIn('presentNotice(', reply)
        self.assertNotIn('result.lastError', failure)
        self.assertIn('self.summaries[index].enabled = saved', failure)
        self.assertEqual(toggle.count('.setEnabled('), 1)

    def test_replaced_host_waits_for_last_link(self):
        import os
        import tempfile

        server = source('HostServer')
        watch = (RUNTIME.parents[1] / 'Application/ExecutableWatch.swift').read_text()
        self.assertLess(server.index('ExecutableWatch.start {'), server.index('startAcceptLoop()'))
        handoff = server.split('ExecutableWatch.start {', 1)[1].split('engine.isStandaloneHost', 1)[0]
        self.assertIn('CFRunLoopStop(CFRunLoopGetMain())', handoff)
        self.assertLess(server.index('CFRunLoopRun()'), server.index('engine.shutdown()'))
        self.assertIn('eventMask: [.delete, .link]', watch)
        self.assertIn('source.setRegistrationHandler(handler: check)', watch)
        self.assertIn('source.setEventHandler(handler: check)', watch)
        self.assertLess(watch.index('status.st_nlink == 0'), watch.index('replaced()'))
        # 模拟包管理器保留备份、替换文件、释放备份的顺序，只操作测试目录。
        with tempfile.TemporaryDirectory(dir='.') as folder:
            image = Path(folder) / 'image'
            backup = Path(folder) / 'backup'
            update = Path(folder) / 'update'
            image.write_bytes(b'old')
            update.write_bytes(b'new')
            with image.open('rb') as previous:
                os.link(image, backup)
                os.replace(update, image)
                self.assertEqual(os.fstat(previous.fileno()).st_nlink, 1)
                backup.unlink()
                self.assertEqual(os.fstat(previous.fileno()).st_nlink, 0)
                self.assertEqual(image.read_bytes(), b'new')

    def test_upstream_handshake_falls_back_when_standalone_host_is_unavailable(self):
        client = source('HostClient')
        resolve = client.split('private func resolveMode(', 1)[1].split('func listSummaries(', 1)[0]
        first_probe = resolve.index('let initial = await probeHost()')
        ensure = resolve.index('pluginHostEnsure(')
        wait = resolve.index('await waitForStandaloneHost()')
        self.assertLess(first_probe, ensure)
        self.assertLess(ensure, wait)
        self.assertEqual(resolve.count('pluginHostEnsure('), 1)
        self.assertIn('if await waitForStandaloneHost() { return .standaloneDaemon }', resolve)
        self.assertNotIn('initial != .unconfirmed', resolve)
        self.assertLess(resolve.index('if await waitForStandaloneHost()'), resolve.index('PluginRuntimeEngine.shared.startIfNeeded()'))
        current = client.split('func currentMode()', 1)[1].split('func ensureHostStarted(', 1)[0]
        self.assertIn('pluginHostEnsure(forceStart: false)', current)
        self.assertIn('return await resolveMode(forceStart: false)', current)
        self.assertNotIn('Task.sleep', resolve)
        self.assertNotIn('pluginHostRestart(', resolve)
        self.assertNotIn('callSocket(', resolve)
        wait = client.split('private func waitForStandaloneHost()', 1)[1].split('private func probeHost()', 1)[0]
        self.assertIn('for attempt in 0 ..< 8', wait)
        self.assertIn('Task.sleep(nanoseconds: 150_000_000)', wait)
        self.assertIn('probeHost() == .standaloneDaemon', wait)

    def test_upstream_ping_timeout_allows_host_initialization_and_fallback(self):
        client = source('HostClient')
        probe = client.split('private func probeHost()', 1)[1].split('private func pingHost()', 1)[0]
        resolve = client.split('private func resolveMode(', 1)[1].split('func listSummaries(', 1)[0]
        ensure_host = client.split('func ensureHostStarted(', 1)[1].split('private func resolveMode(', 1)[0]
        self.assertEqual(probe.count('await pingHost()'), 1)
        self.assertNotIn('Task.sleep', probe)
        self.assertNotIn('callSocket', probe)
        self.assertNotIn('PluginRuntimeEngine', probe)
        self.assertIn('var timeout = timeval(tv_sec: 15, tv_usec: 0)', client)
        self.assertNotIn('method == "ping"', client)
        self.assertIn('if status?.running == true', resolve)
        self.assertNotIn('initial != .unconfirmed', resolve)
        self.assertIn('PluginRuntimeEngine.shared.startIfNeeded()', resolve)
        self.assertIn('if status?.running == true {', ensure_host)
        self.assertIn('await waitForStandaloneHost()', ensure_host)
        self.assertNotIn('initial != .unconfirmed', ensure_host)

    def test_supervisor_cleans_stale_plugin_host_and_waits_for_runnable_fallback(self):
        supervisor = (RUNTIME.parents[2] / 'Apelind/Session/Plugin/PluginHostSupervisor.swift').read_text()
        for marker in ('cleanupStaleHostOnQueue()', 'APProcessIsPluginHost(pid, executable)',
                       'allProcessIDs()', 'ProcessCredentials(pid: pid)', 'kill(pid, SIGTERM)',
                       'currentStart', 'terminating stale plugin-host', 'hostIsCurrent()',
                       'APProcessIsRunningPluginHost(pid, executable)', 'if isHostRunning(), hostIsCurrent() { return }'):
            self.assertIn(marker, supervisor)
        native = (RUNTIME.parents[2] / 'Shared/ProcessIdentity/ProcessIdentity.c').read_text()
        for marker in ('APProcessArgumentsRead(', 'APProcessIsPluginHost(', 'KERN_PROCARGS2', '--plugin-host',
                       'APProcessArgumentsIsPluginHost(arguments, executable)', 'realpath(arg0, actual)',
                       'APProcessIsRunningPluginHost(', 'snapshot->executableInode'):
            self.assertIn(marker, native)
        engine = source('RuntimeEngine')
        self.assertIn('var hasRunnableEnabledPlugins: Bool', engine)
        self.assertIn('store.installedPlugins().contains', engine)
        client = source('HostClient')
        self.assertIn('hasRunnableEnabledPlugins', client)
        self.assertNotIn('PluginStore.shared.readState().hasEnabledPlugins', client.split('func ensureHostStarted(', 1)[1].split('private func resolveMode(', 1)[0])
        self.assertIn('RoothideRoot.mobileHome(for: Bundle.main.bundlePath)', client)
        server = source('HostServer')
        self.assertIn('RoothideRoot.mobileHome(for: Bundle.main.bundlePath)', server)
        self.assertIn('ApelinControlDirectory.ensureDirectory(home: home, uid: uid)', server)
        executor = (RUNTIME / 'PluginAppExecutorClient.swift').read_text()
        self.assertIn('RoothideRoot.mobileHome(for: Bundle.main.bundlePath)', executor)
        # 旧宿主清理必须只作用于本安装同一可执行文件的 --plugin-host 进程。
        cleanup = supervisor.split('private func cleanupStaleHostOnQueue()', 1)[1].split('private func resolveExecutable()', 1)[0]
        self.assertIn('credentials.matches(.mobile)', cleanup)
        self.assertIn('APProcessIsPluginHost(pid, executable)', cleanup)
        self.assertLess(cleanup.index('APProcessIsPluginHost(pid, executable)'), cleanup.index('kill(pid, SIGTERM)'))

    def test_apps_can_hold_locks_and_exchange_messages_independently(self):
        import contextlib
        import fcntl
        import os
        import re
        import socket
        import tempfile

        root = RUNTIME.parents[2]
        shared = (root / 'Packages/ApelinKit/Sources/ApelinProtocol/ControlDirectory.swift').read_text()
        constants = dict(re.findall(r'public static let (\w+) = "([.\w-]+)"', shared))
        # 只绑定新建的相对临时目录，避免项目路径超过 sun_path，也不访问设备上的真实端点。
        with tempfile.TemporaryDirectory(dir='.') as tmp, contextlib.ExitStack() as stack:
            sockets = {}
            for token in ['.l', constants['token']]:
                directory = Path(tmp) / (token + '.501')
                directory.mkdir(mode=0o700)
                for role in ['pluginHost', 'petHUD']:
                    lock = stack.enter_context((directory / constants[role + 'LockName']).open('xb'))
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    address = os.path.relpath(directory / constants[role + 'SocketName'])
                    listener = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM))
                    listener.settimeout(2)
                    listener.bind(address)
                    listener.listen(1)
                    sockets[token, role] = (listener, address)
            self.assertEqual(len(sockets), 4)
            for key, (listener, address) in sockets.items():
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
                    client.settimeout(2)
                    client.connect(address)
                    with listener.accept()[0] as peer:
                        peer.settimeout(2)
                        message = '/'.join(key).encode()
                        peer.sendall(message)
                        peer.shutdown(socket.SHUT_WR)
                        with client.makefile('rb') as stream:
                            self.assertEqual(stream.read(), message)


if __name__ == '__main__':
    unittest.main()
