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
