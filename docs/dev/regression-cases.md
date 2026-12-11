# 回归用例目录

这里登记踩过的坑：每一行写清是什么坑、正确行为是什么、由哪个测试或守卫脚本兜住。改动碰到相关代码时，PR 里写明重跑了哪几号；修一个新坑时，把它的测试补进来并新增一行。

规则：

- 「测试方式」一列用反引号写出测试函数名（Swift 的 `func` 或 Ruby 的 `def`；重名时写 `Suite.函数`）或守卫脚本的仓库相对路径。`ruby ci/check_regression_cases.rb` 在 CI 的 Repository checks 里逐个核对它们是否存在，测试改名或删除时同步改这里，否则 CI 失败。
- 编号只增不复用。删除某一行（例如对应代码整块移除）时在 PR 里说明原因，编号空着，不挪给新坑。
- 只登记已有自动化覆盖的坑；只能手测的不进这张表，写在 PR 的「未验证」里。
- 崩溃类规则的完整说明在 [开发规范 §2](../DEVELOPMENT_GUIDELINES.md)，这里只列可执行的检查。

| # | 坑 | 正确行为 | 测试方式 |
|---|---|---|---|
| 1 | 服务端返回重复 ID 时 `Dictionary(uniqueKeysWithValues:)` 直接 trap（消息、运行中任务、跟进同步） | 重复键按规则合并，不崩溃 | `duplicateKeysNeverTrap`、`duplicateKeysInSnapshotMessagesAndFollowUpsNeverTrap`、`ci/check_engineering_guards.sh`、`ci/check_crash_guards.sh` |
| 2 | 下标越界、`try!` / `as!` 在异常输入上崩溃（Markdown 编号列表解析等） | 先判边界，失败走降级分支 | `markdownNumberedListParserEdgeCases`、`ci/check_engineering_guards.sh` |
| 3 | 用到相册、麦克风、Face ID 等权限却缺 Info.plist 用途说明，调用时 SIGABRT | 每个用到的权限都有用途说明键 | `ci/check_engineering_guards.sh`、`ci/check_crash_guards.sh` |
| 4 | 未签 iCloud KVS / 共享 Keychain 权限时直接访问导致崩溃或静默失败 | 只经 `CloudSyncStore` 访问，按签名前缀和构建开关判定，缺权限时关闭功能 | `kvsEntitlementGateHonorsSignedPrefixAndStringFlags`、`developmentTeamExpandedEntitlementGates`、`ci/check_engineering_guards.sh` |
| 5 | Release（`-O`）下 TaskGroup 返回元组被错误编译，多工作区刷新数据错乱 | TaskGroup 不返回元组，多轮并发刷新结果完整 | `multiWorkspaceUnbundledRefreshWorkspacesStressRegression`、`multiWorkspaceUnbundledLoopbackE2E`、`ci/check_engineering_guards.sh` |
| 6 | continuation 重复 resume 或永不 resume（鉴权单飞、WebSocket pong、通行密钥回调） | 每个请求恰好 resume 一次，取消、超时、迟到回调都安全 | `singleFlightAuthGateStaleTokenSafety`、`pongCompletionRacesAndTimeouts`、`passkeyWebAuthConcurrentAndLateCallbackSafety` |
| 7 | 语音听写在采样率为 0 或声道为 0 时调用 `installTap` 崩溃 | 先校验音频格式，无效时不装 tap 并提示 | `voiceDictationAudioFormatValidationGuard`、`ci/check_crash_guards.sh` |
| 8 | 退出登录后，在途的同步请求返回并改写已清空的状态 | 退出登录取消所有在途同步任务和恢复后的补拉 | `signOutCancelsPendingSocketSyncTasks`、`resumeResyncIsCancellable` |
| 9 | 网络抖动时恢复会话把 Keychain 里的凭据清掉，用户被迫重新登录 | 只有 401 清凭据，临时错误保留 | `restoreSessionKeychainBehavior` |
| 10 | 切后台再回来、WebSocket 重连后当前会话消息被清空（白屏） | 消息保留，刷新按并集合并，空白视口才重建；从消息页返回列表后切后台、再回前台重开会话，仍有消息可见 | `backgroundResumeKeepsActiveMessages`、`unionMergePreservesOlderHistoryAndNewerWSMessages`、`foregroundViewportCheck`、`HappyClawLiveResumeUITests.testBackToListAndReopenAfterLiveResumeKeepsContentVisible` |
| 11 | 离线冷启动卡在未登录或 WebSocket 不再连接 | 有凭据时同步进入认证中，联网后恢复用户和 WebSocket | `offlineColdStartRecoversUserAndWebSocket`、`restoreSavedSessionSetsAuthenticatingSynchronously` |
| 12 | 服务端重启后客户端仍用旧游标续传，丢事件 | 服务端回执低于本地游标时回退游标，从新序列续传 | `reconnectAfterServerRestartUsesNewSequence`、`resumeAckRewindsCursor` |
| 13 | 重连后收到过期的 stream_snapshot，已结束的会话又显示运行中 | 过期快照不复活已结束的运行 | `staleStreamSnapshotDoesNotReviveFinishedRun` |
| 14 | 流式合批把结束事件前的最后一段文字丢掉，或 run_finished 先到时回复变空 | 终态、快照、错误事件前先冲刷缓冲；回复不丢不空 | `streamCoalescingFlushesBeforeTerminalAndSnapshotEvents`、`runFinishedAndIntermediateProgressNeverDropMessages` |
| 15 | 服务端新增枚举值或字段后解码失败，整条消息或整帧被丢 | 未知值走兜底，缺字段按默认值，异常帧忽略 | `workspaceMemoryUnknownKindFallsBackToFact`、`newMessageDecodesSparseAndUnknownMetadataWithoutDropping`、`ignoresUnknownAndInvalidFrames` |
| 16 | 打开会话总跳到底部，丢掉上次读到的位置 | 按会话记住阅读锚点并恢复，锚点失效时回到最新消息 | `initialPlacementRestoresRememberedAnchor`、`selectingSessionRequestsPlacementNotBottom`、`readAnchorsPersistPerSession`、`anchorRestoreCheck` |
| 17 | 列表视口停在内容末尾之外（空白），或贴底重定位互相触发来回抖动 | 识别越界视口并复位，贴底重定位有预算、会收敛 | `strandedPastEnd`、`canonicalIsStranded`、`bottomRepinBudgetPreventsFeedbackLoops` |
| 18 | 旧 iCloud 置顶覆盖服务端，失败的置顶请求又被显示 | 置顶只按服务端返回更新；本地回滚不上传，旧 KVS 字段忽略且不再写回 | `serverPinsAuthoritativeOverStaleKVSAndFailedToggleRollbackNeverResurrects`、`sessionPinSyncAcrossDevicesAndCrossWorkspaceList`、`legacySessionPinsAreDiscardedByCloudSync` |
| 19 | 冷启动时 iCloud 里过期的浅色设置覆盖本地，深色模式闪白 | 外观设置带持久化时间戳，旧快照不覆盖新设置 | `appearanceTimestampPersistsAcrossRestartPreventingWhiteFlashOverwrite` |
| 20 | 发送失败后输入内容丢失，或引用被恢复到切换后的另一个会话 | 失败消息可见可编辑，草稿和引用只回到原会话 | `failedSendRestoresComposerDraft`、`failedQuotedSendMidFlightSessionSwitchNeverLeaksToSessionB` |
| 21 | 大量客户端同时断线，按固定延迟同时重连 | 每次按基准退避的 50%～100% 随机等待，最长 16 秒；恢复网络时可立刻重连 | `retryBackoffJitterStaysWithinBounds`、`resumeCutsBackoffAndResetsIt` |
| 22 | 服务端重启或用户缓冲被淘汰后，新序号超过旧游标，按旧流继续回放 | 检测到 `streamId` 变更时报告缺口，使用新流的游标；同流仍可正常回放 | `streamIdHealthyResumeAndRestartAhead`、`streamIdUserEvictionTriggersGap`、`streamChangeSurfacesAsGap` |
| 23 | 演示轮次结束后仍标为运行中，后续消息无法开始新轮次 | 先登记轮次再运行；完成或中断后，发送终态前释放会话 | `zeroDelayDemoTurnsDoNotLeaveSessionBusy`、`interruptedDemoTurnReleasesSession` |
| 24 | 语音上传收到非 HTTP 响应时，直接向界面抛传输层错误 | 保留可读的「语音转写返回无效响应」提示 | `audioTranscriptionPreservesNonHTTPResponseMessage` |
| 25 | 演示 WebSocket 关闭后仍交付旧帧 | 关闭时丢弃缓冲帧，后续读取抛出取消错误 | `closedDemoConnectionDiscardsFrames` |
| 26 | 删除工作区后复用写入前发出的刷新，已删除的工作区仍显示 | DELETE 成功后等待在途刷新完成，再取新快照 | `refreshAfterCurrentRunsNewOperation`、`deleteWorkspaceRefreshesPastStaleInFlightSnapshot` |
| 27 | 演示服务持续保存每个 HTTP 请求及请求体，长期运行内存增长 | 默认不记录；测试开启时仅保留最近 256 条 | `demoRequestHistoryIsOptInAndBounded` |
| 28 | 临时会话的锁定、解锁或扩展同步修改了真实账号的凭据 | 以传输的持久化能力判断，临时会话不触碰扩展和主钥匙串 | `appLockLeavesCredentialStoresUntouchedInEphemeralSession` |
| 29 | 强制刷新工作项会合并到已取消但尚未返回的旧 GET | 强制刷新发独立请求；已取消的旧结果不覆盖新结果 | `forcedWorkItemsReadBypassesOlderInFlightRequest`、`loadWorkspaceWorkItemsErrorHandlingAndOutOfOrderGuard` |
| 30 | 仅为 HTTP 注入 URLSession 却意外替换 WebSocket 会话或打开响应缓存 | 自定义 HTTP 会话保留旧缓存默认值，WebSocket 只由事件传输注入控制 | `customHTTPSessionDoesNotChangeEventTransport` |
| 31 | 测试的回环监听未就绪，启动等待无法结束 | 没有端口时在截止时间内失败并取消监听 | `stalledLoopbackListenerReportsTimeout` |
| 32 | 麦克风未经授权或录音会话无法激活，仍尝试启动 Tap | 拒绝授权后复位；启动失败或取消只释放已经获取的资源 | `deniedVoicePermissionDoesNotActivateCapture`、`activationFailureDoesNotCreateAudioEngine` |
| 33 | 切换账号后旧转写结果或转写能力写到新账号 | 查询与上传绑定发起账号，丢弃旧会话的迟到结果，独立试音同步取消，设备语音偏好保持不变 | `lateASRStatus`、`voiceUploadStaysBoundToRequestingAccount`、`trialDictationCancelsWhenAccountClosesDuringPermission`、`sharedPreferencesPropagateBetweenEnvironmentAndSceneSessions` |
| 34 | 平台入口预拉未打开页面的用量或监控数据、切账号显示旧账号用量 | 仅在打开用量页时加载，服务器监控留在 Web，取消或过期响应不覆盖当前页面 | `platformInitialLoadTracksSuccessfulCounts`、`usageLoadsLazilyAndKeepsSnapshotOnFailure`、`missingUsageEndpointFallsBackSilently`、`lateUsageResponseCannotOverwriteNewAccount` |
| 35 | 诊断页面离开后仍保留快照，或把未脱敏的长摘要同步到 iCloud | 本机诊断按需读取，页面结束清空临时状态；云摘要脱敏后按 UTF-8 字节限长 | `localDiagnosticsAreLazyAndClearedOnExit`、`iCloudCrashSummaryWriteAndReadRoundTrip` |
| 36 | 已跳 Web 的管理模块仍在平台首页或收到渠道事件时拉取 REST；删除管理页时误删聊天技能入口 | 不请求 Web 专用端点，聊天独立加载启用的技能快捷命令 | `platformInitialLoadTracksSuccessfulCounts`、`channelStatusDoesNotRequestWebOnlyDomains`、`chatSkillsAutocompleteWorksWithoutPlatformOverview` |
| 37 | 智能体页面重复加载，或账号关闭后迟到的目录污染旧界面 | 同一账号共享在途请求；手动刷新只跳过目录缓存时限；失败保留快照，关闭账号后丢弃结果；解锁后只恢复当前账号的磁盘快照 | `agentDirectoryLoadsLazilyAndCoalescesWindows`、`closedAccountDiscardsLateAgentProfiles`、`capabilityPermissionFollowsRole`、`deferredRestoreHydratesOnlySavedAccountAgentDirectory` |
| 38 | iOS 测试使用默认录音宿主时，链接到未直接依赖的语音模块符号 | 默认麦克风权限实现在 Features 内解析，App Target 无须新增 Voice 直接依赖；宿主仍可注入策略 | `appStoreDemoBootstrap`、`voiceHostSupportsDefaultAndInjectedPolicy` |
| 39 | 管理页读取被取消时误报失败；离开诊断页时主动操作被静默丢弃 | 用量与智能体读取静默取消；发起账号和目标仍有效时，诊断上传与同步离页后继续并反馈结果 | `cancelledUsageRequestIsSilent`、`cancelledAgentDirectoryReadIsSilent`、`diagnosticsWriteSurvivesScreenExit` |
| 40 | 平台首页预拉未打开的记忆页，多窗口或切工作区显示旧快照 | 记忆只在页面打开时按账号与工作区加载，失败保留当前快照，迟到结果不跨范围，旧端点静默降级 | `platformInitialLoadTracksSuccessfulCounts`、`workspaceMemoryLoadsOnDemandAndKeepsSnapshotOnFailure`、`workspaceMemoryDoesNotCrossScope`、`workspaceMemoryMissingRouteAndRetry`、`workspaceMemorySearchDoesNotReplaceFutureUnfilteredReads` |
| 41 | 聊天切会话时把两个会话的消息数量差当作变化，重复拉取同一工作区的工作项 | 初始读取按工作区触发；只有同一会话的消息数量变化触发后续读取，不因切换会话强制刷新 | `workItemMessageRefreshIgnoresSessionSwitches` |
| 42 | 多窗口重复加载工作项，或账号切换后迟到的审批与记忆版本覆盖当前状态 | 工作项快照与请求按账号共享，旧审批、旧历史在关闭时失效；历史分页失败保留快照并可重试 | `workspaceWorkItemReadsCoalesceAcrossScenes`、`lateWorkItemApprovalStaysWithIssuingAccount`、`memoryHistoryDiscardsResultsAfterAccountCloses`、`memoryDetailHistoryRetainsSnapshotOnFailure` |
| 43 | 切换账号时重新读取旧设备偏好，或用旧云快照覆盖刚修改的外观 | 各窗口与账号切换共用设备偏好；沿用原存储键，外观更新顺序不受设备时钟回拨影响 | `sharedPreferencesPropagateBetweenEnvironmentAndSceneSessions`、`preferencesStoreKeepsAppearanceUpdateOrder`、`preferencesStorePreservesLegacyVoicePreferences` |
| 44 | 同步不可用仍触发云请求，钥匙串更新失败却显示成功，或书签删除被旧云数据覆盖 | 检查 KVS 能力与会话的持久化状态；钥匙串成功后才保存开关；旧书签不复活且可主动重新添加 | `preferencesStoreDoesNotRequestUnavailableCloud`、`preferencesStoreRollsBackFailedKeychainChange`、`ephemeralPreferencesNeverTouchCloudOrKeychain`、`deviceBookmarksKeepTombstonesAndAllowExplicitReAdd` |
| 45 | 自动化运行结束或标记已读后，被迟到的 REST 账本覆盖；删除后旧事件又重建记录 | 账号内以在途期间的实时状态和已读确认优先，重复 ID 去重；已删除的自动化不接受迟到的列表和账本 | `automationRunLedgerKeepsLiveStatusAndReadMarker`、`deletedAutomationCannotReappearThroughStaleSnapshots`、`liveRunStatusWinsOverInFlightLedgerFetch` |
| 46 | 多窗口重复拉取自动化，启停失败回滚整份旧列表，或旧动作结束时释放新的忙碌状态 | 账号内共享在途读取；失败只回滚当前任务；写入成功后保留启停状态；只有发起当前动作的令牌才能更新或结束该动作 | `automationOverviewCoalescesAcrossWindows`、`automationToggleDoesNotOverwriteUnrelatedUpdates`、`retiredAutomationActionDoesNotClearCurrentLease`、`cancelledBusyOperation` |
| 47 | iOS 暗色模式或弹起软键盘时切后台重进黑屏，前台刷新覆盖 `SceneSession` 持久化的 `UserDefaults` 选择导致强退冷启动/场景重建回退到旧会话，或冷启动 `/api/auth/me` 返回前 `currentUser == nil` 导致磁盘消息 SWR 缓存键失配与 `LocalStore` 跨用户纪元竞态 | 场景激活前经统一纯函数决策表同步恢复 `UserDefaults` 会话选择，工作区刷新按 `SceneSession` 多窗口同步收敛并去重并发拉取最新消息/模型选项，按账号作用域持久化 `userId` 确保首帧 SWR 命中磁盘消息，同账号名重建新 `userId` 时全路径纪元围栏 + Fail-Closed 内存库隔离并将期间写入原子迁移至重开的磁盘 `LocalStore`（中途销毁或切换失败及时关闭句柄不空转） | `rebuiltSceneRestoresLastActiveUserDefaultsSelectionBeforeForegroundResync`、`foregroundWorkspaceRefreshPreservesSceneSelectionDefaultsAcrossColdRelaunch`、`provisionalSWRCacheSeedPreservesPageTwoSavedSessionAndReconcilesOnLiveBootstrap`、`zeroSessionWorkspaceAndPendingRouteSeedingGuards`、`multiWindowWorkspaceRefreshPreservesSiblingSelectionAndClearsEmptySessionComposerState`、`seedSelectionDecisionTableCoversAllBranchesAndOrphanedSavedSession`、`repeatedSynchronousSeedCallsAreIdempotentAndMidRefreshUserSwitchWins`、`userIdRecreationResetMigratesInFlightOutboxWritesToReopenedDiskLocalStore`、`consecutiveUserIdRecreationResetsSettleOnLatestEpochWithoutClobber`、`midOpenAsyncUserIdRecreationFencesStaleDiskStoreAndMigratesInFlightWrites`、`diskWipeFailureFailsClosedToInMemoryAndRecoversOnNextColdMount`、`midMountTeardownStoppedRouterAndCutoverThrowExitWithoutBusyLoopOrSQLiteDescriptorLeak`、`inMemoryFallbackOpenFailureEmitsDiagnosticAndRecoversOnNextMount`、`refreshWorkspacesReloadsActiveSessionMetadataAndZeroSessionWorkspaceModelOptions`、`unbundledMultiWorkspaceRefreshHydratesSelectedSessionAtMostOnce`、`multiWindowDeleteSessionReconcilesAffectedWindowWithoutDisturbingSibling`、`spawnKeyedOnFinishRunsOnSynchronousPreStartCancelNormalCompletionAndClosedScope`、`resetForAccountUserChangeAndAtomicCutoverMigrateAllTablesAndGuardClosedOrStoppedStores`、`testRealLoginATSGuardProbeAndLiveStreamingChatE2E`、`testDarkModeSignedInExitAndReentryKeepsChatRendered` |
| 48 | 关闭触觉开关仍触发反馈，会话中切换减弱动态效果未实时禁用滚动动画，多窗口或快速连击下交互耗时打点串采样/误取消新区间，或重试/取消/远端消息回显污染发送打点 | 触觉统一走 `HCHaptics` 单一入口受偏好门控；`ChatFeatureView` 将减弱动态效果实时同步到滚动与视口适配器；`HCInteractionTiming` 按 `(interaction, scope)` 多窗口隔离并随窗口断开清理、按代数令牌防过期异步误取消且按本窗口 `clientMessageId` 关联发送完成 | `hapticsPreferenceGating`、`liveReduceMotionSyncSwitchesViewportExecutionBranchWithoutSurfaceRebuild`、`multiWindowScopeIsolation`、`sceneSessionLifecycleCancelsOwnTimingScope`、`supersedingTokenProtectsNewIntervalFromStaleCancelAndEndAfterFirstFrame`、`staleIntervalExpiresWithoutPollutingSamples`、`foregroundResumePolicyStateMachine`、`messageSendPolicyBranches`、`localOutgoingTailCorrelationIsolatesWindowsAndRemoteEchoes`、`sessionOpenPolicyBranches`、`ci/check_engineering_guards.sh` |
| 49 | 回复分享同步高亮超长代码时，正则匹配和生成样式会占用主线程 | 超过 16 KiB UTF-8 的代码以完整纯文本展示，不跑正则也不写入高亮缓存；达到上限的代码仍正常高亮 | `lightweightSyntaxHighlightsAtUTF8Limit`、`lightweightSyntaxFallsBackOneByteOverLimit`、`oversizedLightweightSyntaxKeepsSourceWithoutCaching` |
| 50 | LaTeX 缓存只限制条数，超长公式格式化拖住主线程，旧账号的公式文本也可能滞留内存 | 超过 4 KiB 的公式以完整源码展示，不做离线格式化或缓存；预算内保留渲染，切账号或登出时清空公式缓存 | `formulaAtUTF8LimitIsFormattedAndCached`、`oversizedFormulaKeepsSourceWithoutFormattingOrCaching`、`testSignOutClearsHighlightedCodeAndFormulas` |
| 51 | LiveResume 侧滑前检查了长会话全部消息的可点性，滚动变化后可能过早滑动；恢复后按标题遍历会话行可触发 UI 查询超时 | 可点消息最多抽样六条，位置稳定半秒后才侧滑；按完整 ID 断言演示主会话行可点，保留每次回前台只恢复一次的断言 | `HappyClawLiveResumeUITests.testBackToListAndReopenAfterLiveResumeKeepsContentVisible` |
