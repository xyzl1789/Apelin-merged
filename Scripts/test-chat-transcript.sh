#!/bin/bash
# Compile the app's event-to-transcript reducer, how it reads past a reopened
# session's replay and takes from it the approvals its stopped task left,
# how it adopts the conversations agents open, how far it
# follows a turn, how the trace sheet lists a summary's steps, how dropped
# messages go back to the composer, which conversations a deleted project
# takes with it, what a rootless app's data container gives back, which
# tool results are builds the star prompt counts and
# how often it asks, the order the sidebar lists conversations in, which
# projects the project menu lists at its top, which conversations offer
# Delete and when it asks first, which replies leave a conversation
# unread, what a forced push's and a squash's approval cards show, how
# a sign-in page says it is finished from another device, which typed
# text the Web capture takes for an address, which version of a linked
# package the app shows, which retired-provider preferences and composer
# selections are removed without affecting active providers, against the
# harness modules.
# Usage: test-chat-transcript.sh <ApelinKit modules directory>
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
modules="$1"
work="$(mktemp -d "${TMPDIR:-/tmp}/apelin-chat-transcript.XXXXXX")"
trap 'rm -rf -- "${work:?}"' EXIT

sources=(
    "$root/Apelin/Interface/Chats/ChatSummary.swift"
    "$root/Apelin/Interface/Chats/ChatUnread.swift"
    "$root/Apelin/Interface/Chats/Composer/ComposerDraft.swift"
    "$root/Apelin/Interface/Chats/Composer/ComposerVideo.swift"
    "$root/Apelin/Interface/Chats/Composer/BranchMenuTree.swift"
    "$root/Tests/ChatTranscript/BranchPickerTests.swift"
    "$root/Apelin/Interface/Chats/Composer/ComposerMode.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatMessage.swift"
    "$root/Apelin/Interface/Chats/Messages/ApprovalCardText.swift"
    "$root/Apelin/Interface/Chats/Messages/ToolCallBanner.swift"
    "$root/Apelin/Interface/Chats/Messages/ToolCallDetail.swift"
    "$root/Apelin/Interface/Chats/Messages/TraceStep.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatFailure.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatStreamPacing.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatRowHeights.swift"
    "$root/Apelin/Interface/Chats/ChatTranscript.swift"
    "$root/Apelin/Interface/Chats/ChatTaskProgress.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatInlineFiles.swift"
    "$root/Apelin/Interface/Chats/ChatHistory.swift"
    "$root/Apelin/Interface/Chats/ChatEventsFile.swift"
    "$root/Apelin/Interface/Chats/ChatProcessPresentation.swift"
    "$root/Apelin/Interface/Chats/Composer/WebAddress.swift"
    "$root/Apelin/Interface/Settings/LinkedPackage.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatHeaderLayout.swift"
    "$root/Apelin/Interface/Chats/Messages/ChatActivityLayout.swift"
    "$root/Apelin/Interface/Chats/Messages/ToolCallSections.swift"
    "$root/Apelin/Interface/Git/GitUntrackedGroup.swift"
    "$root/Apelin/Interface/Chats/ChatTranscriptCache.swift"
    "$root/Apelin/Interface/Chats/ChatSearchResults.swift"
    "$root/Apelin/Interface/Chats/ModelSwitchFit.swift"
    "$root/Apelin/Interface/Chats/ChatStore.swift"
    "$root/Shared/Protocol/PetHUDMirrorDocument.swift"
    "$root/Apelin/Service/PetHUDMirrorProjection.swift"
    "$root/Tests/ChatTranscript/PetHUDMirrorCheck.swift"
    "$root/Apelin/Interface/Chats/Messages/ToolSymbol.swift"
    "$root/Apelin/Widgets/ChatWidgetState.swift"
    "$root/Widgets/Shared/ChatWidgetSnapshot.swift"
    "$root/Widgets/Shared/ApelinLink.swift"
    "$root/Apelin/Application/ShareInbox.swift"
    "$root/Shares/Shared/ShareTransfer.swift"
    "$root/Tests/ChatTranscript/ShareTransferCheck.swift"
    "$root/Apelin/Interface/Chats/ChatFork.swift"
    "$root/Apelin/Interface/Chats/ChatAdoption.swift"
    "$root/Apelin/Interface/Chats/DroppedMessages.swift"
    "$root/Apelin/Interface/Chats/DeletedProjects.swift"
    "$root/Apelin/Application/ContainerDataFolder.swift"
    "$root/Apelin/Interface/Chats/ChatDeletion.swift"
    "$root/Apelin/Interface/Chats/TurnFollowing.swift"
    "$root/Apelin/Interface/Root/SidebarOrder.swift"
    "$root/Apelin/Interface/Root/WorkspaceChatSelection.swift"
    "$root/Apelin/Interface/Root/SidebarTree.swift"
    "$root/Apelin/Interface/Root/ProjectMenuOrder.swift"
    "$root/Apelin/Interface/Root/ChatRowAction.swift"
    "$root/Apelin/Interface/Feedback/CompletedBuilds.swift"
    "$root/Apelin/Interface/Feedback/StarPromptState.swift"
    "$root/Apelin/Interface/Settings/Accounts/SignInProgress.swift"
    "$root/Apelin/Interface/Settings/Accounts/ModelLimitsStore.swift"
    "$root/Apelin/Interface/Settings/Accounts/ModelParameters.swift"
    "$root/Apelin/Interface/Settings/Accounts/AccountNames.swift"
    "$root/Apelin/Interface/Settings/Accounts/EnabledModels.swift"
    "$root/Apelin/Interface/Chats/Composer/ComposerModelSelection.swift"
    "$root/Tests/ChatTranscript/TranscriptFold.swift"
    "$root/Tests/ChatTranscript/ToolCallDetailCheck.swift"
    "$root/Tests/ChatTranscript/TraceStepCheck.swift"
    "$root/Tests/ChatTranscript/ProcessPresentationCheck.swift"
    "$root/Tests/ChatTranscript/StreamPresentationCheck.swift"
    "$root/Tests/ChatTranscript/PendingQueueCheck.swift"
    "$root/Tests/ChatTranscript/ToolCallSectionsCheck.swift"
    "$root/Tests/ChatTranscript/GitUntrackedGroupCheck.swift"
    "$root/Tests/ChatTranscript/ReplayEndCheck.swift"
    "$root/Tests/ChatTranscript/AbandonedApprovalCheck.swift"
    "$root/Tests/ChatTranscript/DuplicateApprovalCheck.swift"
    "$root/Tests/ChatTranscript/DroppedMessagesCheck.swift"
    "$root/Tests/ChatTranscript/DeletedProjectsCheck.swift"
    "$root/Tests/ChatTranscript/ContainerDataFolderCheck.swift"
    "$root/Tests/ChatTranscript/CompletedBuildsCheck.swift"
    "$root/Tests/ChatTranscript/StarPromptStateCheck.swift"
    "$root/Tests/ChatTranscript/SidebarOrderCheck.swift"
    "$root/Tests/ChatTranscript/WorkspaceChatSelectionCheck.swift"
    "$root/Tests/ChatTranscript/SidebarTreeCheck.swift"
    "$root/Tests/ChatTranscript/ChatLineageCheck.swift"
    "$root/Tests/ChatTranscript/ProjectMenuOrderCheck.swift"
    "$root/Tests/ChatTranscript/ChatDeletionCheck.swift"
    "$root/Tests/ChatTranscript/ChatUnreadCheck.swift"
    "$root/Tests/ChatTranscript/ChatForkCheck.swift"
    "$root/Tests/ChatTranscript/ConversationSourceCheck.swift"
    "$root/Tests/ChatTranscript/StreamPacingCheck.swift"
    "$root/Tests/ChatTranscript/StepHeightsCheck.swift"
    "$root/Tests/ChatTranscript/WidgetIncrementalCheck.swift"
    "$root/Tests/ChatTranscript/ForcePushCardCheck.swift"
    "$root/Tests/ChatTranscript/SquashCardCheck.swift"
    "$root/Tests/ChatTranscript/QuestionCardCheck.swift"
    "$root/Tests/ChatTranscript/SignInElsewhereCheck.swift"
    "$root/Tests/ChatTranscript/WebAddressCheck.swift"
    "$root/Tests/ChatTranscript/LinkedPackageCheck.swift"
    "$root/Tests/ChatTranscript/RetiredProviderCleanupCheck.swift"
    "$root/Tests/ChatTranscript/AccountPreferencesCheck.swift"
    "$root/Tests/ChatTranscript/ModelSwitchFitCheck.swift"
    "$root/Tests/ChatTranscript/main.swift"
)

# 独立偏好接线回归，不代替后面的 Swift 行为检查。
python3 -I -B "$root/Tests/ChatTranscript/test_workspace_selection_contract.py"
python3 -I -B "$root/Tests/ChatTranscript/test_model_routing_contract.py"
python3 -I -B "$root/Tests/ModelPicker/test_provider_account_snapshot_contract.py"

# The objects: one per module (the new build system) or one per source file.
objects=()
for module in ApelinCore ApelinProtocol; do
    if [[ -f "$modules/$module.o" ]]; then
        objects+=("$modules/$module.o")
    else
        while IFS= read -r object; do objects+=("$object"); done < <(find "$modules/.." "$modules" -maxdepth 2 -path "*/$module.build/*.o" | sort -u)
    fi
done
[[ ${#objects[@]} -ge 2 ]] || { echo "error: no ApelinCore/ApelinProtocol objects near $modules" >&2; exit 1; }

xcrun --sdk macosx swiftc -swift-version 5 -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" \
    "${objects[@]}" "${sources[@]}" -o "$work/chat-transcript"
"$work/chat-transcript"

# 实时刷新只合并绘制请求；待办读取使用隔离的临时数据，不访问真实会话。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    "$root/Apelin/Interface/Root/CoalescedChatRefresh.swift" \
    "$root/Tests/ChatRefresh/CoalescedChatRefreshCheck.swift" -o "$work/chat-refresh"
"$work/chat-refresh"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Apelin/Interface/Chats/ChatTodoReader.swift" \
    "$root/Tests/ChatRefresh/ChatTodoReaderCheck.swift" -o "$work/chat-todo-reader"
APELIN_CHAT_REFRESH_TEST_ROOT="$root/build/chat-refresh-tests" "$work/chat-todo-reader"

# 统一命令解析只依赖 Foundation，不引入 UIKit 或插件宿主。
xcrun --sdk macosx swiftc -swift-version 5 \
    "$root/Apelin/Interface/Chats/Composer/Commands/ComposerCommandParser.swift" \
    "$root/Tests/ComposerCommandParser/main.swift" -o "$work/composer-command-parser"
"$work/composer-command-parser"

# The model picker shares its first read with the automatic selection check.
# This harness needs Foundation alone and also runs on-device with swiftc.
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    "$root/Apelin/Service/SharedModelLoad.swift" \
    "$root/Tests/ModelPicker/SharedModelLoadCheck.swift" -o "$work/model-picker"
"$work/model-picker"

# The provider account snapshot is shared by settings, cold start and the composer.
# Build it independently against synthetic accounts and a paused/failing transport.
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" \
    "${objects[@]}" "$root/Apelin/Service/ProviderAccountSnapshotStore.swift" \
    "$root/Tests/ModelPicker/ProviderAccountSnapshotStoreCheck.swift" -o "$work/provider-account-snapshot"
"$work/provider-account-snapshot"

# 原余额入口与新额度页共用的生产存储：使用假传输和独立临时目录。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" \
    "${objects[@]}" "$root/Apelin/Service/ProviderBalanceStore.swift" \
    "$root/Tests/QuotaDisplay/ProviderBalanceStoreCheck.swift" -o "$work/quota-display"
"$work/quota-display"

# 多账号签到状态：只用合成响应，不能读取真实凭据、余额或领取奖励。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" \
    "${objects[@]}" "$root/Apelin/Service/CheckInStore.swift" \
    "$root/Tests/QuotaDisplay/CheckInStoreCheck.swift" -o "$work/checkin-store"
"$work/checkin-store"

# 无限套餐的详情仍展示实际已用数字；工作区积分不变成货币。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" \
    "${objects[@]}" "$root/Apelin/Interface/Settings/Accounts/QuotaFormatting.swift" \
    "$root/Tests/QuotaDisplay/QuotaFormattingCheck.swift" -o "$work/quota-formatting"
"$work/quota-formatting"

# 玻璃帧资源只测试生产占用模型；Metal 渲染与外观仍需设备验收。
python3 "$root/Tests/GlassSurface/test_contract.py"
python3 -I -B "$root/Tests/CodeProtection/test_contract.py"
# 从生产源码抽取 IR 模板，交由 iOS 后端检查；不执行生成程序。
python3 -I -B "$root/Tests/CodeProtection/verify_ir_templates.py"
python3 -I -B "$root/Tests/CodeProtection/verify_string_templates.py"
python3 -I -B "$root/Tests/PetHUDLifecycle/test_contract.py"
python3 -I -B "$root/Tests/PetHUDLifecycle/test_task_semantics_contract.py"
python3 -I -B "$root/Tests/PetHUDLifecycle/test_status_presentation.py"
python3 -I -B "$root/Tests/PetHUDLifecycle/test_upstream_settings_ui.py"
python3 -I -B "$root/Tests/LurosParity/test_settings_catalog.py"
python3 -I -B "$root/Tests/PetStore/test_settings_contract.py"
python3 -I -B "$root/Tests/PetStore/test_cell_update_contract.py"
python3 -I -B "$root/Tests/PetStore/test_upstream_root_ui.py"
xcrun --sdk macosx swiftc -swift-version 5 \
    "$root/Shared/Protocol/AppProcessRole.swift" \
    "$root/Shared/Protocol/PetHUDLifecycle.swift" \
    "$root/Shared/Protocol/PetHUDRetryBudget.swift" \
    "$root/Shared/Protocol/PetHUDIntentOrder.swift" \
    "$root/Tests/PetHUDLifecycle/main.swift" -o "$work/pet-hud-lifecycle"
"$work/pet-hud-lifecycle"
# 直接编译主应用桌宠客户端，服务由内存夹具提供，首次配置回执晚于离开应用的事件。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Shared/Protocol/AppProcessRole.swift" \
    "$root/Shared/Protocol/PetHUDLifecycle.swift" \
    "$root/Apelin/Service/PetHUDSupervisor.swift" \
    "$root/Tests/PetHUDLifecycle/PetVisibilityCheck.swift" -o "$work/pet-visibility"
"$work/pet-visibility"
"$work/pet-visibility" --show-in-app
"$work/pet-visibility" --disabled
"$work/pet-visibility" --toggle-in-flight
"$work/pet-visibility" --toggle-in-flight --show-in-app
# 后台投影只输入合成新事件；直接编译生产模型，不借 UI 或历史加载器。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Shared/Protocol/PetHUDMirrorDocument.swift" \
    "$root/Shared/Protocol/AppProcessRole.swift" \
    "$root/Shared/Protocol/PetHUDApproval.swift" \
    "$root/Shared/Protocol/PetHUDTaskProjection.swift" \
    "$root/Tests/PetHUDLifecycle/TaskProjectionCheck.swift" -o "$work/pet-hud-task-projection"
"$work/pet-hud-task-projection"
# 审批模型只处理合成事件及内存票据；不会连接生产会话或授予 root 权限。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Shared/Protocol/AppProcessRole.swift" \
    "$root/Shared/Protocol/PetHUDMirrorDocument.swift" \
    "$root/Shared/Protocol/PetHUDApproval.swift" \
    "$root/Tests/PetHUDLifecycle/ApprovalCheck.swift" -o "$work/pet-hud-approval"
"$work/pet-hud-approval"
bash "$root/Scripts/test-pet-task-projection.sh" "$modules"
# 原生探针只控制项目临时测试子进程；Swift 桥直接链接相同的生产 C 对象。
bash "$root/Scripts/test-pet-process-identity.sh"
bash "$root/Scripts/test-pet-control.sh"
bash "$root/Scripts/test-pet-approval-wire.sh"
# 无窗口的 iOS ObjC 编译链接；设备上的纯绘制/读取回归显式传 --device。
bash "$root/Scripts/test-pet-render-assets.sh"
bash "$root/Scripts/test-pet-state-mirror.sh"
bash "$root/Scripts/test-pet-control-server.sh"
# root/mobile 交叉测试先只编译；设备上显式批准 root 后才能运行夹具。
bash "$root/Scripts/test-pet-daemon-control.sh"
bash "$root/Scripts/test-pet-settings.sh"
bash "$root/Scripts/test-pet-settings-geometry.sh"
bash "$root/Scripts/test-pet-pack-core.sh"
bash "$root/Scripts/test-pet-pack-store.sh"
bash "$root/Scripts/test-pet-store.sh"
bash "$root/Scripts/test-pet-official-pack.sh"
bash "$root/Scripts/test-pet-task-semantics.sh"
# 旧插件系统已移除；只运行新版宿主实例合同。
python3 -I -B "$root/Scripts/check-control-directory.py"
python3 -I -B "$root/Tests/PluginRuntime/test_reconnect_contract.py"
python3 -I -B "$root/Tests/PluginRuntime/test_ui_coexistence_contract.py"
python3 -I -B "$root/Tests/PluginRuntime/test_selected_112_contract.py"
python3 -I -B "$root/Tests/PluginRuntime/test_agent_host_contract.py"
# 反向执行器：源码合同不冒充运行；下面两项直接编译生产连接与桥接对象。
python3 -I -B "$root/Tests/PluginRuntime/test_executor_connection_contract.py"
bash "$root/Scripts/test-plugin-executor-connection.sh"
bash "$root/Scripts/test-plugin-native-invocation.sh"
bash "$root/Scripts/test-plugin-reverse-bridge.sh" "$modules"
# 直接编译生产JS目录映射器与新版Agent宿主桥。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Apelin/Service/PluginAgentHostOffer.swift" \
    "$root/Tests/PluginRuntime/AgentHostOfferCheck.swift" -o "$work/plugin-agent-host-offer"
"$work/plugin-agent-host-offer"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" \
    "$root/Tests/PluginRuntime/SelectedModelsCheck.swift" -o "$work/plugin-selected-models"
"$work/plugin-selected-models"
# 独立临时目录，注入提交错误，不连接宿主或发送通知。超时视为锁没有释放。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" -lz \
    "$root/Apelin/Plugins/Runtime/PluginZipArchive.swift" \
    "$root/Apelin/Plugins/Runtime/PluginStore.swift" \
    "$root/Tests/PluginRuntime/GrantPersistenceCheck.swift" -o "$work/plugin-grant-persistence"
codesign --force --sign - "$work/plugin-grant-persistence"
python3 -I -B "$root/Tests/PluginRuntime/run_probe.py" "$work/plugin-grant-persistence"
bash "$root/Scripts/test-plugin-table-footer.sh"
xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=13.0 -std=c11 -O2 -Wall -Wextra -Werror \
    -c "$root/Shared/ProcessIdentity/ProcessIdentity.c" -o "$work/pet-process-identity.o"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    -I "$root/Shared/ProcessIdentity" "$work/pet-process-identity.o" \
    "$root/Shared/Protocol/AppProcessRole.swift" \
    "$root/Shared/Protocol/AppProcessKernelSnapshot.swift" \
    "$root/Tests/PetHUDLifecycle/KernelSnapshotCheck.swift" -o "$work/pet-process-kernel-bridge"
"$work/pet-process-kernel-bridge"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    "$root/Apelin/Interface/Root/GlassFrameSlots.swift" \
    "$root/Tests/GlassSurface/GlassFrameSlotsCheck.swift" -o "$work/glass-frame-slots"
"$work/glass-frame-slots"

# 只验证本地协调读取和取消；真实云文件下载需设备另行验收。
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 \
    "$root/Apelin/Application/SecurityScopedFileReader.swift" \
    "$root/Tests/CloudFileImport/SecurityScopedFileReaderCheck.swift" -o "$work/cloud-file-import"
"$work/cloud-file-import"
