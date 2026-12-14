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

    def test_no_replay_after_write(self):
        client = source('HostClient')
        self.assertEqual(client.count('throw TransportFailure.notConnected'), 1)
        self.assertLess(client.index('throw TransportFailure.notConnected'), client.index('PluginHostServer.writeFrame'))
        for function in ['invokeUIMessage', 'invokeUISlot', 'runPetAction', 'reloadAll', 'reload']:
            body = client.split('func ' + function + '(', 1)[1].split('\n    }', 1)[0]
            self.assertIn('catch TransportFailure.notConnected', body)
            self.assertNotIn('await pingSocket()', body)
            self.assertNotIn('try? await callSocket', body.split('catch TransportFailure.notConnected')[0])

    def test_every_host_connection_requires_both_roles(self):
        client = source('HostClient').split('private func callSocketRaw(', 1)[1]
        server = source('HostServer').split('private func handleConnection(', 1)[1].split('private static func dispatch(', 1)[0]
        self.assertNotIn('PluginAgentHostRPC.contains(', client + server)
        self.assertLess(client.index('PluginAgentHostPeer.host(on: fd)'), client.index('PluginHostServer.writeFrame'))
        self.assertLess(client.index('PluginHostServer.readFrame'), client.rindex('hostPeer?.stillOwnsPeer'))
        self.assertLess(client.rindex('hostPeer?.stillOwnsPeer'), client.index('decode(PluginRPCResponse.self'))
        self.assertLess(server.index('guard applicationPeer != nil'), server.index('Self.readFrame'))
        self.assertLess(server.index('applicationPeer?.stillOwnsPeer'), server.index('decode(PluginRPCRequest.self'))
        self.assertLess(server.index('Self.writeFrame'), server.index('poll(&end'))

    def test_saved_switch_is_authoritative_and_sync_is_not_replayed(self):
        client = source('HostClient')
        toggle = client.split('func setEnabled(', 1)[1].split('func updateConfig(', 1)[0]
        self.assertEqual(toggle.count('PluginStore.shared.setEnabled('), 1)
        self.assertLess(toggle.index('try PluginStore.shared.setEnabled'), toggle.index('retireDisabledFallback'))
        self.assertLess(toggle.index('retireDisabledFallback'), toggle.index('"syncState"'))
        self.assertEqual(toggle.count('"syncState"'), 1)
        self.assertIn('let mode = await resolveMode(forceStart: enabled)', toggle)
        self.assertLess(toggle.index('switch mode'), toggle.index('"syncState"'))
        self.assertNotIn('catch TransportFailure.notConnected', toggle)
        self.assertIn('case .standaloneDaemon:', toggle.split('"syncState"')[0])
        unconfirmed = toggle.split('case .unconfirmed:')[1].split('guard let saved')[0]
        self.assertIn('throw ApelinError', unconfirmed)
        self.assertNotIn('PluginRuntimeEngine', unconfirmed)
        self.assertNotIn('callSocket', unconfirmed)
        self.assertIn('summary.enabled == enabled, enabled || summary.state == .disabled', toggle)
        self.assertIn('guard initial == .idle else { return initial }', client)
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

    def test_slow_handoff_never_starts_a_second_instance(self):
        client = source('HostClient')
        resolve = client.split('private func resolveMode(', 1)[1].split('func listSummaries(', 1)[0]
        self.assertLess(resolve.index('guard initial == .idle'), resolve.index('pluginHostEnsure('))
        self.assertLess(resolve.index('if now >= deadline'), resolve.index('if status?.running == true, now >= nextCheck'))
        self.assertLess(resolve.index('now >= nextCheck'), resolve.rindex('pluginHostEnsure('))
        self.assertLess(resolve.index('guard !Task.isCancelled, status?.running != true'), resolve.index('startIfNeeded()'))
        self.assertNotIn('pluginHostRestart(', resolve)
        self.assertNotIn('callSocket(', resolve)

    def test_only_ping_retries_during_handoff(self):
        client = source('HostClient')
        probe = client.split('private func probeHost()', 1)[1].split('private func pingHost()', 1)[0]
        self.assertEqual(probe.count('await pingHost()'), 2)
        self.assertIn('guard first == .unconfirmed', probe)
        self.assertNotIn('callSocket', probe)
        self.assertNotIn('PluginRuntimeEngine', probe)
        self.assertIn('guard mode == .idle else { return mode }', client)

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
