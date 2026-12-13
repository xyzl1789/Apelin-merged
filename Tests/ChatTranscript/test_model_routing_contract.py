"""模型管理的跨模块接线检查。实际注册和缓存行为由 Swift 测试覆盖。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
ACCOUNTS = ROOT / 'Apelin/Interface/Settings/Accounts'
CHATS = ROOT / 'Apelin/Interface/Chats'
SOURCES = ROOT / 'Packages/ApelinAgent/Sources'
SESSION = SOURCES / 'ApelinAgent/Session'
WORKER = SOURCES / 'ApelinAgentWorker'


class ModelRoutingContract(unittest.TestCase):
    def test_account_format_and_both_retry_paths_remain(self):
        form = (ACCOUNTS / 'ProviderKeyFormController.swift').read_text()
        desk = (WORKER / 'SignIn/AccountDesk.swift').read_text()
        self.assertIn('field == .apiFormat', form)
        self.assertEqual(desk.count('catch ProviderEndpointRequirement.responsesOnly'), 2)
        self.assertIn('Self.canSwitchFormat(run.provider, accepted)', desk)
        self.assertIn('Self.canSwitchFormat(request.provider, verified)', desk)
        self.assertIn('Self.switching(accepted, to: .responses)', desk)
        self.assertIn('Self.switching(verified, to: .responses)', desk)
        self.assertNotIn('wireAPI', desk)

    def test_override_does_not_come_from_catalog_for_compatible_accounts(self):
        registration = (SESSION / 'ProviderRegistration.swift').read_text()
        self.assertIn('credentials.extras[AgentSignInField.apiFormat.rawValue]', registration)
        self.assertIn('Self.wireOverride(parameters?.wireAPI', registration)
        self.assertIn('let copilot = baseStoreID == CredentialProviderID.githubCopilot', registration)
        self.assertEqual(registration.count('allowWireAPIOverride: copilot'), 2)
        self.assertNotIn('allowWireAPIOverride: true', registration)
        generic = (SESSION / 'ProviderConfiguration.swift').read_text().split('public static func applying(', 1)[1]
        self.assertNotIn('model.api = parameters.', generic)

    def test_parameter_sheet_and_storage_are_scoped_to_account(self):
        controller = (ACCOUNTS / 'ModelParametersController.swift').read_text()
        prefs = (ACCOUNTS / 'ModelParameters.swift').read_text()
        self.assertIn('provider == .githubCopilot || provider.kind == .openAICompatible', controller)
        self.assertIn('if provider == .openAICodex { rows.append(.serviceTiers) }', controller)
        self.assertIn('if !isAzureEndpoint', controller)
        self.assertIn('跟随账号', controller)
        self.assertIn('AccountPreferences.storageKey(provider: provider, storeID: storeID)', prefs)
        self.assertNotIn('AgentSignInField.apiFormat', prefs)

    def test_new_and_existing_chats_invalidate_old_resolution_on_change(self):
        session = (SESSION / 'AgentSession.swift').read_text()
        self.assertIn('modelParameters == recordParameters', session)
        self.assertIn('choice.parameters == recordParameters', session)
        for value in ('configuration.modelParameters', 'modelParameters', 'choice.parameters'):
            self.assertIn('recordParameters = ' + value, session)
        runtime = (CHATS / 'ChatRuntime.swift').read_text()
        self.assertGreaterEqual(runtime.count('modelParameters: ModelParameters.values('), 3)

    def test_manual_and_automatic_connectivity_share_model_parameters(self):
        for path in (CHATS / 'ChatController.swift', ACCOUNTS / 'DefaultModelsController.swift',
                     ROOT / 'Apelin/Service/ModelSpeedPicker.swift'):
            with self.subTest(file=path.name):
                self.assertIn('ModelParameters.testRequest(for: account, model: model)', path.read_text())
        tester = (WORKER / 'AgentModelTester.swift').read_text()
        self.assertIn('modelParameters: request.modelParameters', tester)
        self.assertIn('context(for: resolved.model)', tester)
        self.assertIn('options(for: resolved.model', tester)

    def test_manual_refresh_does_not_replace_stale_check(self):
        service = (ROOT / 'Apelin/Service/ModelDataRefresh.swift').read_text()
        auto, manual = service.split('static func forceRefresh(', 1)
        self.assertIn('isStale(now: now)', auto)
        self.assertIn('timeIntervalSince(last) < retryInterval', auto)
        self.assertNotIn('isStale(now:', manual)
        self.assertIn('guard fresh.count > 0', manual)
        self.assertIn('fresh.write(to: folder.modelDataFile', manual)
        self.assertTrue((ROOT / '.github/workflows/model-catalog.yml').is_file())

    def test_only_copilot_enable_accepts_missing_policy_endpoint(self):
        signin = (WORKER / 'SignIn/SignInProviders.swift').read_text()
        enable = signin.split('func enableCopilotModels(', 1)[1].split('throw ApelinError(.unavailable, "Copilot 账户不允许', 1)[0]
        self.assertIn('(200 ..< 300).contains(response.statusCode) || response.statusCode == 404', enable)
        discovery = (SESSION / 'ProviderLiveDiscovery.swift').read_text()
        self.assertIn('http.statusCode == 401 || http.statusCode == 403', discovery)
        self.assertIn('guard http.statusCode == 200 else', discovery)


if __name__ == '__main__':
    unittest.main()
