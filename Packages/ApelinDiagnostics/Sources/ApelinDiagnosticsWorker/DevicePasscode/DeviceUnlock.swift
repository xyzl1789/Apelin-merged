import ApelinCore
import ApelinDiagnostics
import ApelinProtocol
import Foundation

/// The device passcode's keeper and its one user (owner, 2026-11-21): Test
/// and Save from Settings, and the unlock an agent presses.
///
/// 设备计数低于 `DevicePasscode.failureCeiling`（四次），且没有延迟、阻断时才尝试。
/// icli 在自身账本锁下再次检查“当前计数加一、最多四次”的阈值，一次调用只尝试一次。
/// 部分设备手动解锁后仍保留旧计数，不能把一条历史失败当成永久禁用条件。
/// 密码只在真实测试成功后保存；使用前先写 attempting，拒绝或结果不明即删除，
/// 进程中断留下的标记也不能再次使用。所有调用在本工作进程中串行执行。
struct DeviceUnlock: Sendable {
    let diagnostics: Diagnostics
    let keybag: any PasscodeKeybag
    let store: any DevicePasscodeStore
    /// Shared by every copy: the worker makes one and hands it to each request.
    let serial: PthreadLock
    /// How long the test waits for the keybag to lock after the side button.
    var lockWait: TimeInterval = 15
    var pollInterval: TimeInterval = 0.5
    /// How long passing the Lock Screen waits after each step.
    var settle: TimeInterval = 1.5

    init(
        diagnostics: Diagnostics,
        keybag: any PasscodeKeybag,
        store: any DevicePasscodeStore,
        serial: PthreadLock = PthreadLock(),
    ) {
        self.diagnostics = diagnostics
        self.keybag = keybag
        self.store = store
        self.serial = serial
    }

    // MARK: Settings

    /// Whether a usable passcode is saved, and what the device is. A saved
    /// passcode whose last attempt nobody saw end is dropped here.
    func state() throws -> DevicePasscodeState {
        try serial.withLock {
            try DevicePasscodeState(saved: usablePasscode() != nil, device: device())
        }
    }

    func remove() throws {
        try serial.withLock { try store.remove() }
    }

    /// Saves and tests `passcode`: the device locks, and icli unlocks it with
    /// the passcode, once. It is saved only when that attempt unlocked the
    /// device. A passcode already saved stays unless this one replaces it.
    func saveAndTest(_ passcode: String) throws -> DevicePasscodeSaveResponse {
        if let problem = DevicePasscode.problem(passcode) {
            throw ApelinError(.badRequest, "The passcode cannot be tested: \(problem).")
        }
        return try serial.withLock {
            let outcome = test(passcode)
            let failures = outcome.outcome == .rejected ? (try? keybag.status())?.failedAttempts : nil
            return try DevicePasscodeSaveResponse(
                outcome: outcome.outcome,
                failedAttempts: failures,
                detail: outcome.detail,
                state: DevicePasscodeState(saved: usablePasscode() != nil, device: device()),
            )
        }
    }

    private func test(_ passcode: String) -> (outcome: DevicePasscodeTestOutcome, detail: String) {
        let before: KeybagStatus
        do {
            before = try keybag.status()
        } catch let failure as KeybagFailure {
            return failure == .outdated ? (.icliOutdated, failure.detail) : (.failed, failure.detail)
        } catch {
            return (.failed, "\(error)")
        }
        if before.hasNoPasscode {
            return (.noPasscode, "the device has no passcode")
        }
        guard before.lockState == 0 else {
            return (.failed, "the device's keybag is locked; the test starts from an unlocked device")
        }
        if let refusal = before.refusal {
            return (.refused, refusal)
        }
        // 用户刚在已解锁、低于失败上限的设备上输入密码；本次最多再失败一次。
        // 只有这个显式测试可以清理 icli 保存的旧拒绝记录，自动解锁不能清理。
        if before.ledgerFailures > 0 {
            do {
                try keybag.forgetRejected()
            } catch {
                return (.failed, "\(error)")
            }
        }

        do {
            try diagnostics.pressLock()
        } catch {
            return (.failed, "the device could not be locked: \(error)")
        }
        guard let locked = waitForKeybagLock() else {
            // Still unlocked, so nothing asks for the passcode: back to Apelin.
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.didNotLock, "the device's keybag did not lock within \(Int(lockWait)) s of the side button")
        }
        if let refusal = locked.refusal {
            _ = try? diagnostics.wake()
            return (.refused, refusal)
        }

        let answer = keybag.unlock(
            passcode: passcode,
            maximumFailures: DevicePasscode.maximumFailures(failedAttempts: locked.failedAttempts ?? 0),
        )
        switch answer.outcome {
        case .unlocked(attempted: true):
            do {
                try store.write(SavedPasscode(passcode: passcode, stage: .verified))
            } catch {
                _ = try? diagnostics.passLockScreen(settle: settle)
                return (.failed, "the passcode unlocked the device, but it could not be saved: \(error)")
            }
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.saved, answer.detail)
        case .unlocked(attempted: false):
            // Unlocked before icli tried: no test took place.
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.didNotLock, "the device unlocked before the passcode was tried: \(answer.detail)")
        case .refused:
            _ = try? diagnostics.wake()
            return (.refused, answer.detail)
        case .rejected, .rejectedBefore:
            _ = try? diagnostics.wake()
            return (.rejected, answer.detail)
        case .unknown:
            _ = try? diagnostics.wake()
            return (.failed, answer.detail)
        }
    }

    /// icli's status once the keybag reads locked, or nil after `lockWait`.
    private func waitForKeybagLock() -> KeybagStatus? {
        let deadline = Date().addingTimeInterval(lockWait)
        repeat {
            Thread.sleep(forTimeInterval: pollInterval)
            if let status = try? keybag.status(), !status.keybagUnlocked {
                return status
            }
        } while Date() < deadline
        return nil
    }

    // MARK: The agent's unlock

    /// `uiAction` `press` `unlock`: wakes the device, unlocks its keybag
    /// with the saved passcode when it is locked, passes the Lock Screen and
    /// presses Home. A device already unlocked and lit is left as it is; one
    /// unlocked with its screen off is only woken. Answers what it left.
    func unlock() throws -> LockState {
        try unlockReporting().state
    }

    /// What an unlock left, and the way it went.
    struct UnlockAnswer: Sendable, Equatable {
        var state: LockState
        var path: DeviceUnlockPath
    }

    /// `unlock`, with the way it went: the agent says what happened, and a
    /// device without a passcode is never said to have been unlocked with
    /// one.
    func unlockReporting() throws -> UnlockAnswer {
        try serial.withLock {
            let lock = diagnostics.lockState()
            guard lock.locked else {
                if lock.screenOff {
                    return try UnlockAnswer(state: diagnostics.wake(), path: .wake)
                }
                return UnlockAnswer(state: lock, path: .nothing)
            }
            let status: KeybagStatus
            do {
                status = try keybag.status()
            } catch let failure as KeybagFailure {
                throw ApelinError(.unavailable, "The device could not be unlocked: \(failure.detail).")
            }
            let path: DeviceUnlockPath = status.keybagUnlocked ? .lockScreen : .passcode
            if !status.keybagUnlocked {
                try unlockKeybag(status)
            }
            try diagnostics.wake()
            let left = try diagnostics.passLockScreen(settle: settle)
            guard !left.locked else { return UnlockAnswer(state: left, path: path) }
            // The Lock Screen going is an app switch, and a Home press made
            // during it is lost (on the iOS 27 vphone the app beneath stayed
            // in front): Home only once the app in front has settled.
            _ = diagnostics.settledForegroundApp()
            try diagnostics.pressHome()
            return UnlockAnswer(state: diagnostics.lockState(), path: path)
        }
    }

    /// One attempt with the saved passcode, or a refusal with nothing tried.
    private func unlockKeybag(_ status: KeybagStatus) throws {
        guard let saved = try usablePasscode() else {
            throw ApelinError(
                .conflict,
                "The device is locked, and no tested passcode is saved in Apelin's Settings, so nothing was tried. Ask the user to unlock the device.",
                reason: .devicePasscodeNotSaved,
            )
        }
        if let refusal = status.refusal {
            throw ApelinError(
                .conflict,
                "Nothing was tried: \(refusal). Ask the user to unlock the device.",
                reason: .devicePasscodeRefused,
            )
        }
        // 自动解锁不清理 icli 的拒绝账本；只有用户重新输入密码测试才可以清理。
        if status.ledgerFailures > 0 {
            throw ApelinError(
                .conflict,
                "Nothing was tried: icli has a rejected passcode on record. Ask the user to unlock the device, and to save and test the passcode again in Apelin's Settings, which clears that record.",
                reason: .devicePasscodeRefused,
            )
        }
        // Marked first: an attempt whose end nobody sees drops the passcode.
        try store.write(SavedPasscode(passcode: saved.passcode, stage: .attempting))
        let answer = keybag.unlock(
            passcode: saved.passcode,
            maximumFailures: DevicePasscode.maximumFailures(failedAttempts: status.failedAttempts ?? 0),
        )
        switch answer.outcome {
        case .unlocked:
            clearMark(saved)
        case .refused:
            clearMark(saved)
            throw ApelinError(
                .conflict,
                "Nothing was tried: \(Self.clause(answer.detail)). Ask the user to unlock the device.",
                reason: .devicePasscodeRefused,
            )
        case .rejected, .rejectedBefore, .unknown:
            try? store.remove()
            throw ApelinError(
                .denied,
                "The saved passcode did not unlock the device (\(Self.clause(answer.detail))), so Apelin removed it and will not try it again. Ask the user to unlock the device, and to save and test the passcode again in Settings if it changed.",
                reason: .devicePasscodeRejected,
            )
        }
    }

    /// Takes back the mark this use wrote, and only that: a passcode another
    /// use dropped meanwhile (another apelin-diagnostics, whose attempt was
    /// rejected) stays dropped.
    private func clearMark(_ saved: SavedPasscode) {
        let marked = SavedPasscode(passcode: saved.passcode, stage: .attempting)
        guard (try? store.read()) == marked else { return }
        try? store.write(SavedPasscode(passcode: saved.passcode, stage: .verified))
    }

    /// icli's sentence as a clause: no final full stop, never empty.
    private static func clause(_ detail: String) -> String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let clause = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        return clause.isEmpty ? "icli gave no reason" : clause
    }

    // MARK: Reading

    /// The saved passcode when it is usable. One left `attempting` is
    /// dropped: its attempt's end was never seen.
    private func usablePasscode() throws -> SavedPasscode? {
        guard let saved = try store.read() else { return nil }
        guard saved.stage == .verified else {
            try? store.remove()
            return nil
        }
        return saved
    }

    private func device() -> DevicePasscodeDevice {
        do {
            return try keybag.status().hasNoPasscode ? .noPasscode : .passcode
        } catch KeybagFailure.outdated {
            return .icliOutdated
        } catch {
            return .unknown
        }
    }
}
