"""缓存优先的服务商和模型列表跨模块接线合同。"""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class ProviderAccountSnapshotContract(unittest.TestCase):
    def test_cold_start_reuses_one_persistent_background_refresh(self):
        app = read("Apelin/Application/AppDelegate.swift")
        self.assertIn("ProviderAccountSnapshotStore.shared.refresh()", app)
        self.assertIn("ProviderBalanceStore.shared.reconcile(accounts: accounts)", app)

        store = read("Apelin/Service/ProviderAccountSnapshotStore.swift")
        self.assertIn('appendingPathComponent("ProviderAccountSnapshot.json")', store)
        self.assertIn("JSONCoding.decode(Snapshot.self", store)
        self.assertIn("JSONCoding.encode(snapshot)", store)
        self.assertIn("UnreadableFile.setAside(file)", store)
        self.assertIn("try Task.checkCancellation()", store)
        self.assertIn("guard generation == token", store)

    def test_provider_list_paints_saved_accounts_before_awaiting_refresh(self):
        page = read("Apelin/Interface/Settings/Accounts/ModelProvidersController.swift")
        load = page.split("private func load(manualQuotas: Bool)", 1)[1].split("/// 额度独立", 1)[0]
        self.assertLess(load.index("ProviderAccountSnapshotStore.shared.accounts"),
                        load.index("ProviderAccountSnapshotStore.shared.refresh()"))
        self.assertIn("accounts = snapshot", load)
        self.assertIn("failure = nil", load)
        self.assertIn("func accountSnapshotChanged()", page)
        self.assertIn("UIActivityIndicatorView(style: .medium)", page)
        self.assertIn("navigationItem.rightBarButtonItem = refreshIndicatorItem", page)
        self.assertIn("manualQuotas: true", page)
        self.assertNotIn("navigationItem.rightBarButtonItem?.isEnabled = false", page)

    def test_composer_uses_persisted_models_without_disabling_cached_choices(self):
        chat = read("Apelin/Interface/Chats/ChatController.swift")
        self.assertIn("ProviderAccountSnapshotStore.shared.accounts", chat)
        self.assertIn("allowsCachedSelection: preview.allowsCachedSelection", chat)
        self.assertIn("ProviderAccountSnapshotStore.shared.accounts,", chat)
        self.assertLess(chat.index("if let cached = ProviderAccountSnapshotStore.shared.accounts"),
                        chat.index("if let cached = modelAccounts.preview(for: models)"))

        picker = read("Apelin/Interface/Chats/Composer/ComposerChoiceSheet.swift")
        self.assertIn("self.allowsCachedSelection = allowsCachedSelection", picker)
        self.assertNotIn("allowsCachedSelection && failure == nil", picker)
        self.assertIn("row.isEnabled = allowsCachedSelection || (!loading && failure == nil)", picker)

    def test_relogin_and_sign_out_cannot_republish_removed_credentials(self):
        login = read("Apelin/Interface/Settings/Accounts/ProviderLoginController.swift")
        self.assertIn("ProviderAccountSnapshotStore.shared.invalidateInFlight()", login)
        for path in (
            "Apelin/Interface/Settings/Accounts/ModelProvidersController.swift",
            "Apelin/Interface/Settings/Accounts/ProviderQuotaDetailController.swift",
        ):
            self.assertIn("ProviderAccountSnapshotStore.shared.removeSignedOutAccount", read(path))


if __name__ == "__main__":
    unittest.main()
