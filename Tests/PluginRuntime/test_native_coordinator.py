#!/usr/bin/env python3
"""协调器源码契约与独立预算模型；不是 Swift 类型检查、运行期或 UI 验收。"""
from pathlib import Path
import ast
import json
import math
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "Apelin/Service/PluginNativeCoordinator.swift"
BRIDGE = ROOT / "Tests/PluginRuntime/NativeCoordinatorBridgeCheck.swift"
TEXT = SOURCE.read_text(encoding="utf-8")


def section(start, end, text=TEXT):
    return text[text.index(start):text.index(end, text.index(start))]


def constant(name):
    expression = re.search(r"static let " + re.escape(name) + r" = ([\d *]+)\n", TEXT).group(1)
    def number(node):
        if isinstance(node, ast.Constant) and type(node.value) is int:
            return node.value
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Mult):
            return number(node.left) * number(node.right)
        raise AssertionError("预算常量必须是字面整数乘积")
    return number(ast.parse(expression, mode="eval").body)


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")).encode()


def nodes(value, depth=0):
    if depth > constant("maximumDepth"):
        raise ValueError("过深")
    if isinstance(value, dict):
        if not all(isinstance(key, str) for key in value):
            raise ValueError("非文本键")
        count = 1 + sum(nodes(item, depth + 1) for item in value.values())
    elif isinstance(value, list):
        count = 1 + sum(nodes(item, depth + 1) for item in value)
    elif value is None or isinstance(value, (str, bool, int)):
        count = 1
    elif isinstance(value, float) and math.isfinite(value):
        count = 1
    else:
        raise ValueError("非 JSON")
    if count > constant("maximumNodes"):
        raise ValueError("节点过多")
    return count


def native_strings(value):
    # 对齐 Policy 的 NSString／键长上限；不是对原生实现的执行。
    if isinstance(value, str):
        return len(value.encode("utf-16-le")) // 2 <= 16384
    if isinstance(value, list):
        return all(native_strings(item) for item in value)
    if isinstance(value, dict):
        return all(isinstance(key, str) and len(key.encode("utf-16-le")) // 2 <= 256 and native_strings(item)
                   for key, item in value.items())
    return True


class BufferModel:
    """只验证有界 FIFO 算法规格；不冒充生产 Swift 已执行。"""
    def __init__(self):
        self.pending = []
        self.byte_count = 0
        self.frame = -1
        self.frame_count = 0

    def append(self, events):
        for event in events[:constant("maximumQueueCount")]:
            if len(self.pending) >= constant("maximumQueueCount"):
                break
            if not isinstance(event, dict) or set(event) != {"id", "payload"}:
                continue
            identifier = event["id"]
            if not isinstance(identifier, str) or not identifier or "\0" in identifier or len(identifier.encode()) > 96:
                continue
            try:
                if not native_strings(event):
                    continue
                count = nodes(event, depth=3)
                data = encode(event)
            except (ValueError, TypeError):
                continue
            if count > constant("maximumNodes") - 3:
                continue
            if len(data) + len(encode({"value": {"events": []}})) > constant("maximumResponseBytes"):
                continue
            if len(data) > constant("maximumQueueBytes") - self.byte_count:
                continue
            self.pending.append((data, count))
            self.byte_count += len(data)

    def take(self, uptime):
        if not math.isfinite(uptime) or uptime < 0 or uptime >= (2**63 - 1) / 60:
            return []
        frame = math.floor(uptime * 60)
        if frame != self.frame:
            self.frame = frame
            self.frame_count = 0
        result = []
        response_bytes = len(encode({"value": {"events": []}}))
        response_nodes = 3
        for data, count in self.pending:
            if self.frame_count + len(result) >= constant("maximumFrameCount"):
                break
            addition = len(data) + bool(result)
            if addition > constant("maximumResponseBytes") - response_bytes or count > constant("maximumNodes") - response_nodes:
                break
            result.append(json.loads(data))
            response_bytes += addition
            response_nodes += count
        consumed = len(result)
        self.byte_count -= sum(len(item[0]) for item in self.pending[:consumed])
        del self.pending[:consumed]
        self.frame_count += consumed
        return result


def event(index, payload=None):
    return {"id": "fixture_" + str(index), "payload": index if payload is None else payload}


class CoordinatorSourceContract(unittest.TestCase):
    def test_required_parent_interfaces_remain(self):
        for marker in ("init(record: InstalledPlugin, client: APPluginHostClient, ticket: UUID)",
                       "let record: InstalledPlugin", "let ticket: UUID", "var isLive: Bool", "var canExecute: Bool",
                       "func revoke()", "@MainActor func restore()", "func registerPetAction(_ data: Data, identifier: String) -> Bool",
                       "func petActionDescriptors() -> [Data]", "func enqueuePetBubble(text: String, duration: Double) -> Bool",
                       "func takePetBubbles() -> [(text: String, duration: Double)]", "static let shared",
                       "let permissions = APPluginNativePermissions", "func registerRoot(_ view: UIView)",
                       "func attach(_ gate: PluginNativeInstanceGate)", "func request(_ gate: PluginNativeInstanceGate, operation: String, payloadJSON: Data) -> Data?",
                       "func retire(_ gate: PluginNativeInstanceGate)", "func revoke(identifier: String)", "func revokeAll()"):
            self.assertIn(marker, TEXT)

    def test_gate_client_is_weak_and_never_enters_host_lock(self):
        self.assertIn("private weak var client: APPluginHostClient?", TEXT)
        for name in ("var isLive: Bool", "var canExecute: Bool"):
            body = TEXT[TEXT.index(name):TEXT.index("\n    }", TEXT.index(name))]
            self.assertIn("let owner = client", body)
            self.assertIn("!$0.isRevoked", body)
        for forbidden in ("validateRunning", "client.start", "client.stop", "client.tick", "semaphore.wait", "DispatchQueue.main.sync"):
            self.assertNotIn(forbidden, TEXT)

    def test_revoke_is_permanent_and_releases_gate_lock_before_session(self):
        revoke = section("    func revoke()", "    @MainActor func restore()")
        self.assertLess(revoke.index("invalidated = true"), revoke.index("lock.unlock()"))
        self.assertLess(revoke.index("allowed = false"), revoke.index("lock.unlock()"))
        self.assertLess(revoke.index("lock.unlock()"), revoke.index("current?.revoke()"))
        self.assertNotIn("invalidated = false", TEXT[TEXT.index("init(record:"):])
        restore = section("    @MainActor func restore()", "    @MainActor func execute(")
        for marker in ("revoke()", "eventBuffer.removeAll()", "session = nil", "current?.restore()"):
            self.assertIn(marker, restore)

    def test_session_authorization_is_only_a_gate_snapshot(self):
        authorization = section("            authorization:", "\n        )")
        self.assertIn("[weak gate]", authorization)
        self.assertIn("gate?.canExecute == true", authorization)
        for forbidden in ("permissions", "defaults", "validate", "store", "await", "Task", "wait", "IPC"):
            self.assertNotIn(forbidden, authorization)

    def test_coordinator_is_main_actor_and_uses_only_registered_weak_roots(self):
        self.assertIn("@MainActor\nfinal class PluginNativeCoordinator", TEXT)
        self.assertIn("NSHashTable<UIView>.weakObjects()", TEXT)
        self.assertIn("roots.count < 64", TEXT)
        self.assertIn("!APNativeProtectedObject(view)", TEXT)
        self.assertIn("roots.allObjects.filter { !APNativeProtectedObject($0) }", TEXT)
        for forbidden in ("UIApplication", ".windows", "keyWindow", "connectedScenes", "UIWindowScene"):
            self.assertNotIn(forbidden, TEXT)

    def test_attach_is_ticket_bound_idempotent_and_never_replaces_session(self):
        self.assertIn("session == nil", TEXT)
        self.assertIn("if let existing = instances[gate.ticket]", TEXT)
        self.assertIn("if existing !== gate { gate.revoke() }", TEXT)
        self.assertIn("guard instances.count < 4 else { gate.revoke(); return }", TEXT)
        self.assertIn("instanceID: gate.ticket.uuidString", TEXT)
        self.assertIn("granted: granted", TEXT)

    def test_ungranted_live_instance_gets_empty_events_without_drain_or_revoke(self):
        body = section('            if !gate.hasNativeGrant {', '            } else {\n                guard granted')
        self.assertIn('["events": [[AnyHashable: Any]]()]', body)
        for forbidden in ("revoke()", "retire(", ".events()", "drainEvents"):
            self.assertNotIn(forbidden, body)
        observer = TEXT[TEXT.index("    private func revokeInvalidGrants()") :]
        self.assertIn("$0.hasNativeGrant && !permissions.hasGrant", observer)

    def test_request_grant_reads_only_manual_status(self):
        body = section('        if operation == "requestGrant" {', '        } else if operation == "events" {')
        self.assertIn("guard payload.isEmpty", body)
        self.assertIn("value = granted && gate.hasNativeGrant", body)
        for forbidden in ("setGranted", "setMasterEnabled", "register(defaults:", "UIAlert", "present("):
            self.assertNotIn(forbidden, TEXT)

    def test_permissions_revoke_synchronously_and_never_upgrade_old_instance(self):
        self.assertIn("object: permissions, queue: .main", TEXT)
        self.assertIn("MainActor.assumeIsolated { self?.revokeInvalidGrants() }", TEXT)
        self.assertNotIn("Task {", TEXT)
        self.assertIn("if gate.hasNativeGrant && !granted { retire(gate); return nil }", TEXT)
        self.assertEqual(TEXT.count("allowed = granted"), 1)

    def test_main_request_does_not_perform_io_and_checks_identity_and_liveness(self):
        body = section("    func request(", "    func retire(")
        for forbidden in ("FileManager", "Data(contentsOf:", "URLSession", "validateRecord", "validateRunning", "synchronize", "wait(", "DispatchQueue"):
            self.assertNotIn(forbidden, body)
        for key in ("pluginID", "reviewDigest", "instanceID"):
            self.assertIn('payload["' + key + '"] == nil', body)
        self.assertGreaterEqual(body.count("gate.isLive"), 3)
        self.assertEqual(body.count("instances[gate.ticket] === gate"), 2)
        self.assertIn("payloadJSON.count <= 64 * 1024", body)
        self.assertIn("bytes.count <= PluginNativeJSONBudget.maximumValueBytes", body)

    def test_event_queue_is_fifo_bounded_and_never_revokes_a_large_batch(self):
        body = section("struct PluginNativeEventBuffer", "final class PluginNativeInstanceGate")
        for marker in ("maximumQueueCount = 256", "maximumQueueBytes = 512 * 1024", "maximumFrameCount = 32",
                       "maximumResponseBytes = 64 * 1024", "pending.removeFirst(consumed)", "frameCount += consumed",
                       "event.count == 2", "event[\"payload\"] != nil", "PluginNativeJSONBudget.nodeCount(event, depth: 3)",
                       "queued.nodes <= PluginNativeJSONBudget.maximumNodes - responseNodes"):
            self.assertIn(marker, body)
        self.assertNotIn("revoke()", body)
        self.assertNotIn("events.count <= 32", TEXT)
        polling = section("    @MainActor func events()", "/// 仅使用主应用显式注册")
        self.assertIn("if eventBuffer.isEmpty {", polling)
        self.assertLess(polling.index("if eventBuffer.isEmpty {"), polling.index("drainEvents()"))
        self.assertGreaterEqual(polling.count("guard canExecute"), 3)

    def test_unsubscribe_discards_matching_backlog_without_resetting_frame_allowance(self):
        body = section("    mutating func remove(identifier:", "\n}\n\n/// 一次真实记录")
        self.assertIn("pending.removeAll { $0.identifier == identifier }", body)
        self.assertIn("pendingBytes = pending.reduce(0)", body)
        self.assertNotIn("frameCount = 0", body)
        self.assertNotIn("frame = -1", body)
        execute = section("    @MainActor func execute(", "    @MainActor func events()")
        self.assertIn('operation == "unsubscribe" || operation == "unhook"', execute)
        self.assertIn("eventBuffer.remove(identifier: identifier)", execute)

    def test_foreground_refresh_rechecks_grants_without_starting_plugins(self):
        coordinator = SOURCE.read_text(encoding="utf-8")
        self.assertIn("func refreshGrants() {\n        revokeInvalidGrants()\n    }", coordinator)
        self.assertIn("private func revokeInvalidGrants()", coordinator)
        supervisor = (ROOT / "Apelin/Service/PluginSupervisor.swift").read_text(encoding="utf-8")
        refresh = supervisor.split("func refreshUI() async {", 1)[1].split("    }", 1)[0]
        self.assertLess(refresh.index("await PluginNativeCoordinator.shared.refreshGrants()"), refresh.index("await sweep()"))
        self.assertLess(refresh.index("await sweep()"), refresh.index("await publishUI()"))
        self.assertNotIn("start(", refresh)

    def test_native_header_names_and_existing_bridge_conventions_match(self):
        session = (ROOT / "Apelin/Plugins/Native/APPluginNativeSession.h").read_text()
        permission = (ROOT / "Apelin/Plugins/Native/APPluginNativePermissions.h").read_text()
        host = (ROOT / "Tests/PluginRuntime/HostBridgeCheck.swift").read_text()
        check = BRIDGE.read_text()
        for marker in ("initWithPluginIdentifier:", "reviewDigest:", "instanceID:", "roots:", "authorization:",
                       "executeOperation:(NSString *)operation payload:(NSDictionary *)payload error:", "drainEvents", "getter=isRevoked"):
            self.assertIn(marker, session)
        self.assertIn("NS_SWIFT_NAME(hasGrant(for:))", permission)
        # 同仓库 NSError 尾参数 -> throws、initWith 前缀和 getter=isRevoked 的既有用法。
        self.assertIn("APPluginHostClient(store: store, record: record)", host)
        self.assertIn("try client.callTool(\"fixture\", argumentsJSON:", host)
        for marker in ("APPluginNativeSession(", "try session.executeOperation(\"tree\", payload: [:])",
                       "session.drainEvents()", "session.isRevoked", "checkPluginNativeEventBufferSemantics"):
            self.assertIn(marker, check)
        self.assertNotIn("@main", check)

    def test_luros_baseline_and_channel_limits_are_not_guessed(self):
        session = (ROOT / "Apelin/Plugins/Native/APPluginNativeSession.h").read_text()
        internal = (ROOT / "Apelin/Plugins/Runtime/APPluginInternal.h").read_text()
        channel = (ROOT / "Apelin/Plugins/Host/APPluginHostClient.m").read_text()
        self.assertIn("Luros v1.0.8", session)
        self.assertIn("APPluginNodeLimit = 4096, APPluginDepthLimit = 16", internal)
        self.assertIn('@{@"value": result}', channel)
        self.assertIn('Data("{\\"value\\":}".utf8).count', TEXT)
        self.assertIn("nodes < PluginNativeJSONBudget.maximumNodes", TEXT)


class EventBufferModelContract(unittest.TestCase):
    def test_256_event_burst_arrives_in_order_across_eight_frames(self):
        queue = BufferModel()
        queue.append([event(i) for i in range(256)])
        seen = []
        for frame in range(8):
            batch = queue.take(100 + frame / 30)
            self.assertEqual(len(batch), 32)
            self.assertEqual(queue.take(100 + frame / 30), [])
            seen.extend(item["id"] for item in batch)
        self.assertEqual(seen, [event(i)["id"] for i in range(256)])
        self.assertEqual(queue.pending, [])
        self.assertEqual(queue.byte_count, 0)

    def test_frame_budget_is_cumulative_over_repeated_polls(self):
        queue = BufferModel()
        queue.append([event(i) for i in range(10)])
        self.assertEqual(len(queue.take(200)), 10)
        queue.append([event(i) for i in range(10, 100)])
        self.assertEqual(len(queue.take(200)), 22)
        self.assertEqual(queue.take(200), [])
        self.assertEqual(len(queue.take(200.1)), 32)

    def test_queue_count_and_byte_budgets_keep_oldest_accepted_events(self):
        queue = BufferModel()
        queue.append([event(i) for i in range(256)])
        first_bytes = queue.byte_count
        queue.append([event(i) for i in range(256, 512)])
        self.assertEqual(len(queue.pending), 256)
        self.assertEqual(queue.byte_count, first_bytes)
        self.assertEqual(queue.take(100)[0]["id"], event(0)["id"])
        queue = BufferModel()
        queue.append([event(i, "中" * 1800) for i in range(256)])
        self.assertLessEqual(queue.byte_count, constant("maximumQueueBytes"))
        self.assertGreater(len(queue.pending), 32)
        self.assertLess(len(queue.pending), 256)

    def test_large_events_are_split_with_service_envelope_reserved(self):
        queue = BufferModel()
        queue.append([event(i, "中" * 1800) for i in range(90)])
        seen = []
        while queue.pending:
            batch = queue.take(300 + len(seen) / 30)
            self.assertTrue(batch)
            response = {"value": {"events": batch}}
            self.assertLessEqual(len(encode(response)), constant("maximumResponseBytes"))
            self.assertLessEqual(nodes(response), constant("maximumNodes"))
            self.assertLess(len(batch), 32)
            seen.extend(item["id"] for item in batch)
        self.assertEqual(seen, [event(i)["id"] for i in range(90)])

    def test_node_dense_small_events_do_not_overrun_the_decoder(self):
        queue = BufferModel()
        queue.append([event(i, [0] * 500) for i in range(32)])
        seen = []
        while queue.pending:
            batch = queue.take(1000 + len(seen) / 30)
            self.assertTrue(batch)
            self.assertLess(len(batch), 32)
            self.assertLessEqual(nodes({"value": {"events": batch}}), constant("maximumNodes"))
            seen.extend(item["id"] for item in batch)
        self.assertEqual(len(seen), 32)

    def test_only_exact_id_payload_envelopes_are_accepted(self):
        queue = BufferModel()
        queue.append([{"id": "x", "payload": 1, "pluginID": "outside"}, {"id": "x"},
                      {"id": "x", "payload": 1, "reviewDigest": "outside"}, {"id": "x", "payload": 1, "instanceID": "outside"},
                      {"id": "", "payload": 1}, {"id": "x\0", "payload": 1}, {"id": "字" * 33, "payload": 1}])
        self.assertEqual(queue.pending, [])
        queue.append([{"id": "x", "payload": None}, event(1)])
        self.assertEqual(len(queue.take(100)), 2)

    def test_oversize_or_invalid_single_events_never_poison_the_rest(self):
        queue = BufferModel()
        deep = 0
        for _ in range(16):
            deep = [deep]
        queue.append([event(0, "字" * 30000), event(1, float("nan")), event(2, [0] * 4096), event(3, deep), event(4)])
        self.assertEqual(queue.take(100), [event(4)])
        self.assertEqual(queue.pending, [])

    def test_unusable_time_does_not_consume_events(self):
        queue = BufferModel()
        queue.append([event(0)])
        for uptime in (-1, float("inf"), float("nan"), 1e30):
            self.assertEqual(queue.take(uptime), [])
        self.assertEqual(queue.take(100), [event(0)])

    def test_maximum_deliverable_event_does_not_block_fifo(self):
        payload = ["x" * 16384] * 3 + [""]
        overhead = len(encode({"value": {"events": [event(0, payload)]}}))
        payload[-1] = "x" * (constant("maximumResponseBytes") - overhead)
        self.assertTrue(native_strings(payload))
        queue = BufferModel()
        queue.append([event(0, payload), event(1)])
        batch = queue.take(100)
        self.assertEqual(len(batch), 1)
        self.assertEqual(len(encode({"value": {"events": batch}})), constant("maximumResponseBytes"))
        self.assertEqual(queue.take(100.1), [event(1)])

    def test_pet_bubble_utf16_and_ttl_specification(self):
        def accepts(text, duration):
            return len(text.encode("utf-16-le")) // 2 <= 160 and "\0" not in text and math.isfinite(duration) and 1.5 <= duration <= 8
        self.assertTrue(accepts("😀" * 80, 8))
        self.assertFalse(accepts("😀" * 81, 8))
        self.assertTrue(accepts("气泡", 1.5))
        self.assertFalse(accepts("气泡", 8.001))
        self.assertFalse(accepts("气泡", 1.499))
        self.assertFalse(accepts("气泡", float("nan")))
        self.assertFalse(accepts("气泡\0", 8))
        body = section("    func enqueuePetBubble(", "    func takePetBubbles()")
        self.assertIn("text.utf16.count <= 160", body)
        self.assertIn("(1.5 ... 8).contains(duration)", body)
        for forbidden in ("prefix(", "substring", "min(", "max("):
            self.assertNotIn(forbidden, body)


def main():
    parse = "--parse-swift" in sys.argv
    if parse:
        sys.argv.remove("--parse-swift")
    result = unittest.main(exit=False)
    if not result.result.wasSuccessful():
        return 1
    if parse:
        process = subprocess.run(["swiftc", "-frontend", "-parse", str(SOURCE.relative_to(ROOT)), str(BRIDGE.relative_to(ROOT))],
                                 cwd=ROOT, timeout=45, check=False)
        if process.returncode:
            return process.returncode
        print("协调器及桥接夹具仅 Swift 语法解析通过；未做类型检查、链接或执行。")
    print("源码契约与独立预算模型通过；模型不是生产 Swift、原生撤销或 UI 行为验收。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
