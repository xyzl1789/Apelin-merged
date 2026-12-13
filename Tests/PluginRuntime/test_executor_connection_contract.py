#!/usr/bin/env python3
"""反向执行器的源码接线契约；不是 Swift 类型检查、并发执行或生产验收。"""
from pathlib import Path
import json
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


class ExecutorConnectionContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.connection = read("Apelin/Plugins/Runtime/PluginExecutorConnection.swift")
        cls.framing = read("Apelin/Plugins/Runtime/PluginRPCFraming.swift")
        cls.bridge = read("Apelin/Plugins/Runtime/PluginNativeBridge.swift")
        cls.client = read("Apelin/Plugins/Runtime/PluginAppExecutorClient.swift")

    def test_descriptor_lives_until_all_old_work_releases_connection(self):
        self.assertEqual(self.connection.count("close(fd)"), 1)
        destructor = self.connection.split("deinit {", 1)[1].split("    }", 1)[0]
        self.assertLess(destructor.index("invalidate()"), destructor.index("close(fd)"))
        invalidation = self.connection.split("func invalidate() {", 1)[1].split("\n    }", 1)[0]
        self.assertIn("shutdown(fd, SHUT_RDWR)", invalidation)
        self.assertNotIn("close(", invalidation)
        self.assertLess(invalidation.index("invalid = true"), invalidation.index("shutdown(fd"))
        self.assertLess(invalidation.index("stateLock.unlock()\n        for job"), invalidation.index("job.cancel()"))

    def test_frame_writes_are_serialized_and_revalidate_kernel_identity(self):
        write = self.connection.split("func writeFrame(", 1)[1].split("func enqueueFrame(", 1)[0]
        self.assertIn("writeLock.lock()", write)
        self.assertIn("defer { writeLock.unlock() }", write)
        self.assertEqual(write.count("peer.stillOwnsPeer(on: fd)"), 2)
        read_frame = self.connection.split("func readFrame()", 1)[1].split("func writeFrame(", 1)[0]
        self.assertEqual(read_frame.count("peer.stillOwnsPeer(on: fd)"), 2)
        for option in ("FD_CLOEXEC", "SO_NOSIGPIPE", "SO_SNDTIMEO", "tv_sec: 5"):
            self.assertIn(option, self.connection)

    def test_ui_writes_are_bounded_and_only_keep_the_original_connection(self):
        queue = self.connection.split("func enqueueFrame(", 1)[1].split("func addJob(", 1)[0]
        for marker in ("!invalid, ready", "queuedWrites < 64", "maximumPayload - payload.count",
                       "outgoing.async { [self]", "writeFrame(payload)", "queuedWrites -= 1", "queuedBytes -= payload.count"):
            self.assertIn(marker, queue)
        for marker in ("target.enqueueFrame(data)", "private func reply(_ target: PluginExecutorConnection"):
            self.assertIn(marker, self.client)
        self.assertNotIn("PluginRPCFraming.writeFrame", self.client)
        self.assertNotIn("func reply(_ fd:", self.client)

    def test_frame_length_rejected_before_allocation_and_integer_conversion(self):
        self.assertLess(self.framing.index("length <= maximumPayload"), self.framing.index("count: length"))
        write = self.framing.split("static func writeFrame(", 1)[1]
        self.assertLess(write.index("payload.count <= maximumPayload"), write.index("UInt32(payload.count)"))
        self.assertIn("if errno == EINTR { continue }", self.framing)

    def test_stop_cannot_revive_old_start_loop(self):
        start = self.client.split("func start()", 1)[1].split("func pushEvent(", 1)[0]
        self.assertIn("guard runID == nil", start)
        self.assertIn("runID = run", start)
        self.assertIn("runID = nil", start)
        self.assertIn("old?.invalidate()", start)
        loop = self.client.split("private func loop(", 1)[1].split("private func openSocket(", 1)[0]
        self.assertIn("while isRunning(run)", loop)
        self.assertLess(loop.index("guard runID == run"), loop.index("connection = target"))
        retire = self.client.split("private func retire(", 1)[1].split("private func loop(", 1)[0]
        self.assertIn("if runID == run, connection === target", retire)

    def test_registration_ack_matches_request_and_is_checked_before_dispatch(self):
        loop = self.client.split("private func loop(", 1)[1].split("private func openSocket(", 1)[0]
        for marker in ("target.setReceiveTimeout(seconds: 5)", "response.id == register.id",
                       "response.error == nil", 'response.result?.objectValue?["ok"]?.boolValue == true',
                       "target.setReceiveTimeout(seconds: 0)", "target.markReady()", "isCurrent(target)"):
            self.assertIn(marker, loop)
        self.assertLess(loop.index("response.id == register.id"), loop.index("target.markReady()"))
        self.assertLess(loop.index("target.markReady()"), loop.index("readLoop(target)"))

    def test_late_handshake_cannot_replace_a_new_connection_or_undo_stop(self):
        attach = self.bridge.split("func attach(", 1)[1].split("@objc dynamic func detach()", 1)[0]
        self.assertLess(attach.index("attachmentID = ticket"), attach.index("next.prepare()"))
        self.assertLess(attach.index("next.writeFrame(acknowledgement"), attach.index("next.markReady()"))
        self.assertLess(attach.index("guard attachmentID == ticket"), attach.index("connection = next"))
        self.assertIn("old?.invalidate()", attach)
        stop = self.bridge.split("func detach()", 1)[1].split("private func detach(", 1)[0]
        self.assertIn("attachmentID = nil", stop)
        self.assertIn("pending.removeAll()", stop)

    def test_pending_reply_and_detach_belong_to_exact_channel(self):
        for marker in ("let connection: PluginExecutorConnection", "PendingReply(connection: target",
                       "reply.connection === expected", "connection === expected && expected.isReady"):
            self.assertIn(marker, self.bridge)
        detach = self.bridge.split("private func detach(", 1)[1].split("private func takePendingLocked", 1)[0]
        self.assertIn("if connection === expected { connection = nil }", detach)
        self.assertIn("takePendingLocked(on: expected)", detach)
        self.assertNotIn("pending.removeAll()", detach)

    def test_cancel_and_timeout_withdraw_all_unknown_outcomes_without_retry(self):
        withdrawal = self.bridge.split("private func withdraw(", 1)[1].split("func call(", 1)[0]
        for marker in ("pending.removeValue(forKey: id)", "reply.connection", "takePendingLocked(on: target)",
                       "target.invalidate()", "reply.continuation.resume(throwing: error)", "for other in retired"):
            self.assertIn(marker, withdrawal)
        call = self.bridge.split("func call(", 1)[1].split("private func isCurrent(", 1)[0]
        for marker in ("withTaskCancellationHandler", "!Task.isCancelled", "pending.count < 64",
                       "self?.withdraw(id, error: CancellationError())", "self?.withdraw(id, error: ApelinError"):
            self.assertIn(marker, call)
        self.assertEqual(call.count("target.enqueueFrame(data)"), 1)
        self.assertNotIn("while ", call)
        self.assertNotIn("for _", call)

    def test_main_actor_jobs_register_before_binding_and_recheck_after_await(self):
        enqueue = self.client.split("private func enqueue(", 1)[1].split("private func readLoop(", 1)[0]
        self.assertLess(enqueue.index("target.addJob(job"), enqueue.index("let task = Task"))
        self.assertLess(enqueue.index("let task = Task"), enqueue.index("job.bind(task)"))
        self.assertIn("defer { target.finishJob(id) }", enqueue)
        self.assertIn("let response = await operation()\n            guard !Task.isCancelled, self.isCurrent(target)", enqueue)
        jobs = self.connection.split("final class PluginExecutorJob", 1)[1]
        self.assertIn("if finished", jobs)
        self.assertIn("task.cancel()", jobs)
        self.assertIn("old?.cancel()", jobs)
        self.assertIn("jobs.count < 64", self.connection)

    def test_cancelled_grant_prompt_cannot_persist_an_answer(self):
        prompt = self.client.split("enum PluginNativeGrantPrompt", 1)[1]
        self.assertIn("withTaskCancellationHandler", prompt)
        self.assertIn("pending.finish(false, dismiss: true)", prompt)
        self.assertIn("guard !pending.finished, isCurrent() else", prompt)
        allow = prompt.split('String(localized: "Allow")', 1)[1].split('String(localized: "Deny")', 1)[0]
        self.assertLess(allow.index("guard !pending.finished, isCurrent()"), allow.index("try PluginStore.shared.setNativeGranted(true"))
        self.assertNotIn("try? PluginStore.shared.setNativeGranted(true", allow)
        self.assertIn("pending.finish(isCurrent() && PluginStore.shared.nativeGranted(pluginID: pluginID))", allow)
        self.assertIn("} catch {\n                        pending.finish(false)", allow)
        self.assertIn("guard !finished else { return }", prompt)

    def test_delayed_js_event_keeps_its_source_connection(self):
        server = read("Apelin/Plugins/Runtime/PluginHostServer.swift")
        engine = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift")
        context = read("Apelin/Plugins/Runtime/PluginJSContext.swift")
        self.assertIn("payload: payload, source: source)", server)
        self.assertIn("payload: payload, source: source)", engine)
        event = context.split("func notifyNativeEvent(", 1)[1].split("func activate()", 1)[0]
        self.assertLess(event.index("queue.async"), event.index("source?.isReady != false"))
        self.assertLess(event.index("source?.isReady != false"), event.index("handler.call("))

    def test_agent_trigger_is_consumed_before_the_first_send_not_replayed_on_error(self):
        flush = read("Apelin/Plugins/Runtime/PluginRuntimeEngine.swift").split("func flushPendingAgentTriggers()", 1)[1].split("private func postNotification(", 1)[0]
        self.assertLess(flush.index("pendingAgentTriggers.removeFirst()"), flush.index("bridge.call("))
        self.assertNotIn("pendingAgentTriggers.removeFirst()", flush.split("} catch {", 1)[1])
        self.assertNotIn("pendingAgentTriggers.append", flush)

    def test_helpers_are_compiled_by_application_sync_group_not_excluded(self):
        project = read("Apelin.xcodeproj/project.pbxproj")
        app_group = project.split('/* Apelin */ = {', 1)[1].split("\n\t\t};", 1)[0]
        self.assertIn("PBXFileSystemSynchronizedRootGroup", app_group)
        self.assertIn("path = Apelin", app_group)
        for helper in ("PluginExecutorConnection.swift", "PluginRPCFraming.swift"):
            self.assertNotIn("Plugins/Runtime/" + helper, project)
        harness = read("Scripts/test-chat-transcript.sh")
        self.assertIn("test_executor_connection_contract.py", harness)
        self.assertIn("Scripts/test-plugin-executor-connection.sh", harness)
        self.assertIn("Scripts/test-plugin-reverse-bridge.sh", harness)

    def test_exact_executor_patches_are_separate_and_reproducible(self):
        patches = json.loads(read("Scripts/plugin-executor-connection-patches.json"))
        expected = {
            "Apelin/Plugins/Runtime/" + name + ".swift"
            for name in ("PluginHostServer", "PluginJSContext", "PluginRuntimeEngine", "PluginAppExecutorClient", "PluginNativeBridge")
        } | {"Apelin/Plugins/Native/PluginNativeExecutor.swift"}
        self.assertEqual(set(patches), expected)
        for path, changes in patches.items():
            self.assertTrue(changes, path)
            for patch in changes:
                self.assertEqual(set(patch), {"before", "after"})
                self.assertNotEqual(patch["before"], patch["after"])
        importer = read("Scripts/import-pinned-plugin-source.py")
        self.assertIn('include_executor_patches=False', importer)
        self.assertIn("记录范围外的同源文件存在变化，停止", importer)
        self.assertIn('replace_once(text, patch["before"], patch["after"]', importer)


if __name__ == "__main__":
    unittest.main()
