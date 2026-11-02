# OMP / Agent Session 重启后无法自动恢复

## 问题

Kooky 重启后，已保存的 agent tab 没有按原 agent 自动恢复。用户必须在 Terminal、cmux 或其他 shell 中手工执行：

```bash
omp --resume <conversationId>
```

手工执行会新建一个 tab，而不是恢复 Kooky 原来的 tab。多个 OMP session 位于同一目录时，问题更容易出现。

## 复现步骤

1. 在 Kooky 中打开一个或多个 OMP session。
2. 确认 session 已产生 `conversationId`。
3. 退出并重新启动 Kooky。
4. 观察恢复的 tab。

实际结果：

- 原 OMP tab 被恢复成普通 Terminal；
- Kooky 启动的是 shell，而不是 `omp --resume ...`；
- 必须手工执行 resume 才能回到原 session。

预期结果：

```text
Kooky restore
→ 使用原 agent 模板
→ 启动 omp --resume <conversationId>
→ 原 tab 恢复对应 session
```

## 根因

Kooky 原先使用 `Session.agent` 同时表示：

1. 当前运行中的 agent；
2. 下次启动时应该使用的 agent 模板。

当 agent 结束时，Kooky 会在 `WorkspaceStore.applyHookEvent(.ended)` 中执行：

```swift
session.agent = .terminal
```

这对运行态 UI 是正确的：agent 进程已经结束，PTY 中只剩 shell。但随后旧的持久化逻辑保存：

```swift
PersistedTab.agentId = session.agent.id
```

于是 state 中变成：

```json
{
  "agentId": "terminal",
  "conversationId": "01..."
}
```

下次恢复时，Kooky 只能根据 `agentId=terminal` 创建 shell。虽然 `conversationId` 还存在，但没有足够信息判断它原来属于 OMP、Claude、Codex 或其他 agent，因此不会自动生成对应的 resume 命令。
这不是简单的 debounce 保存时序问题。`flushPersistence()` 会取消待执行的 debounce task，并同步保存当前 snapshot；真正的问题是 snapshot 读取了已经被 `.ended` 改成 `terminal` 的运行态字段。即使保存时序完全正确，旧逻辑仍会稳定地保存错误的 agent 类型。修复重点是分离运行态身份和恢复模板身份，而不是把保存操作挪到 `.ended` 之前。

## 修复方案

将“运行态 agent”和“恢复模板 agent”分离。

新增：

```swift
Session.restoreAgentId
```

语义：

```text
session.agent       当前运行态 agent，用于 UI 状态显示
restoreAgentId      下次启动应使用的 agent 模板，用于持久化
```

- 新建支持 resume 的 agent session 时初始化 `restoreAgentId`；
- Hook 收到非 `.ended` 事件并确认 agent 支持 resume 时更新 `restoreAgentId`；
- 正常 `.ended` 仍将 `session.agent` 回退为 `.terminal`，并清除本次 tab 的自动恢复身份；
- Kooky 进入退出流程后先标记 `prepareForTermination()`，此期间收到 `.ended` 时保留 `restoreAgentId`，确保应用退出前仍在运行的 agent 下次可恢复；
- `PersistedTab` 优先保存 `restoreAgentId`，避免应用退出期间因运行态回退丢失 agent 类型。

最终持久化为：

```json
{
  "agentId": "omp",
  "conversationId": "01..."
}
```

下次启动即可生成：

```bash
omp --resume <conversationId>
```

## 启动时序修复

agent 可能在启动阶段立即发送 `session_start` 或 `conversationId` hook。为避免恢复 tab 后 HookServer 才开始监听，启动顺序调整为：

```text
绑定 hookServer.onCLIRequest
→ hookServer.start()
→ restoreWindows()
```

这样首个一次性 hook 不会在 socket 尚未监听时丢失。

## 恢复 tab 延迟启动

恢复 state 时只构造 Session 和待启动配置，不立即调用 `engine.start`。因此非当前可见 workspace 的 tab、当前 workspace 中未选中的 tab 都不会创建 shell 或 `--resume` 进程。

- 当前可见 workspace 的 active tab 在恢复后启动，保证用户打开应用即可使用当前界面；
- 点击其他 tab、切换 workspace 或聚焦 pane 时，才调用该 Session 的 `startIfNeeded()`；
- 普通新建 tab、History resume、Deep Link resume 仍保持立即启动，因为这些都是用户明确发起的操作。

这样重启后不会为所有持久化 tab 同时创建大量 `--resume` 进程，只有用户实际访问的 tab 才会激活。


## 验证

新增回归测试：

```text
WorkspaceStoreTests.testEndedResumableAgentDoesNotRemainPersistedAfterNormalExit
WorkspaceStoreTests.testEndedResumableAgentRemainsPersistedDuringTermination
WorkspaceStoreTests.testRestoreDefersInactiveTabUntilActivation
```

测试覆盖：

1. 正常结束的 resumable agent 清除自动恢复身份；
2. 应用退出期间收到 `.ended` 时保留恢复身份；
3. 多 tab 恢复时只启动当前 active tab，未选中的 OMP tab 在激活前不调用 `engine.start`，激活后生成正确的 `omp --resume` 命令。

验证结果：

```text
swift test --filter WorkspaceStoreTests/testRestore       通过
swift test --filter WorkspaceStoreTests/testAddTabAppendsToActivePaneAndStartsEngine  通过
```

完整测试集未作为本次验证依据；工作区中存在其他未提交改动，且曾有与本修复无关的本地化断言差异。

## 影响范围

修复适用于所有满足以下条件的 agent：

- 支持 conversation resume；
- 通过 Hook 进入 Kooky session；
- 具有对应的持久化 conversationId。

包括 OMP、Claude、Codex、Gemini、Kiro、Pi 等支持恢复的 agent。普通 Terminal 和不支持 resume 的 agent 不受影响。

## 提交信息

```text
fix: preserve resumable agent identity across shutdown
```

该文档仅用于上游 PR 描述，未加入本次 commit。
