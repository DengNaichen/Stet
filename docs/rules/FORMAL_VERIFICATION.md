# Formal Verification & State Closure

本文件说明 Stet 中哪些模块需要状态机与异步并发约束、如何让状态保持闭合，以及如何通过确定性流程持续守住这些不变量。验证入口见 [../VALIDATION.md](../VALIDATION.md)，分层依赖守卫见 [CODING.md](CODING.md)。

## 适用边界

形式化方法只用于**跨层资源所有权与并发交错协议**，不用于 SwiftUI 视图布局、系统 SDK 胶水代码或大模型改写质量评估。Stet 当前锁定三块核心协议：

1. **采集生命周期与听写/会议互斥**（[capture_mutex.qnt](../../formal/capture_mutex.qnt)）：覆盖 [DictationSession.swift](../../StetMac/Core/Dictation/DictationSession.swift)、[MacMeetingWorkflowController.swift](../../StetMac/App/Workflows/MacMeetingWorkflowController.swift) 与底层录音清理链。核心不变量：听写与会议（含准备期与清理期）绝不同时准入；硬件归属唯一；退出且清理完成后不遗留硬件占用。
2. **系统静音与媒体暂停恢复**（[media_mute.qnt](../../formal/media_mute.qnt)）：覆盖 [MacDictationWorkflowController.swift](../../StetMac/App/Workflows/MacDictationWorkflowController.swift) 与 [MacAppSessionController+Dictation.swift](../../StetMac/App/Workflows/MacAppSessionController+Dictation.swift) 的异步状态绑定。核心不变量：任何同步取得静音或媒体暂停资源的路径，在退出捕获且异步事件队列排空后，必须存在有效的恢复责任人；捕获期间不执行误恢复。
3. **剪贴板所有权与延迟恢复**（[clipboard_delivery.qnt](../../formal/clipboard_delivery.qnt)）：覆盖 [PasteboardRestoreCoordinator.swift](../../StetMac/Core/Clipboard/PasteboardRestoreCoordinator.swift) 与 [MacDictationCaptureCoordinator.swift](../../StetMac/App/Workflows/MacDictationCaptureCoordinator.swift)。核心不变量：临时写入当下即记录版本所有权，外部用户新复制一旦介入就放弃旧快照恢复权，绝不覆写用户较新的剪贴板内容；初写失败不遗留过期快照。

此外，短时异步等待（如 [InteractionSoundPlayer.swift](../../StetMac/Core/AudioBehavior/InteractionSoundPlayer.swift) 的 350 ms 提示音期限）必须显式响应任务取消并保证 continuation 恰好恢复一次，避免 `TaskGroup` 退出被悬挂回调阻塞。

## 让状态更闭合的设计准则

- **所有权与释放同源**：同步取得的外部资源（系统静音、媒体暂停、剪贴板快照、会议准备期预留）不得只依赖异步观察者收到的「状态跳变边」来释放；取消路径和终态兜底必须按持有状态幂等收口。
- **版本锚定在写入当下**：跨进程或异步共享状态（如剪贴板）必须在写入成功的那一刻捕获版本号，后续验证、调度恢复和再次准备都基于该版本校验所有权。
- **准入覆盖准备期与清理期**：互斥门禁不能只看 UI 展示枚举，必须覆盖异步预检期与底层硬件排空期，并在异步等待返回后二次复查。
- **区分产品状态与展示反馈**：会话层只维护采集与处理状态，交付兜底等纯展示状态归属 ViewModel，不要求跨层强行压成同一枚状态值，但必须守住捕获谓词一致与代号隔离。

## 确定性约束流程

为了避免「纸面模型与真实 Swift 代码漂移」，采用三层递进的确定性验证闭环：

1. **单一来源的 Quint 协议规约**：只维护 [formal/](../../formal) 下的三份精简 `.qnt` 文件，不再并行维护第二套手写转移脚本。通过 `make formal-check`（调用 [check-formal.py](../../scripts/check-formal.py)）执行类型检查与固定种子的确定性模拟。
2. **基于模型的 Swift 确定性回归测试**：用真实会话、工作流、生命周期与独立命名剪贴板对象，配合显式挂起点、主队列排空标记和虚拟时钟，直接重放协议反例轨迹与正常对照轨迹（纳入 `make test`）。替身只放在最底层硬件之下，不跳过真实的服务回滚逻辑。
3. **强制门禁接线**：架构分层检查（[arch-check.py](../../scripts/arch-check.py)）已纳入 `make lint` 与 CI 的 `Swift Quality` 任务；Quint 规约检查已纳入 CI 的 `Repository Checks` 任务。无论由哪位开发者或哪个 AI agent 提交改动，都会经过同一道确定性门禁。

## 退出与收缩条件

如果新增某份协议规约后，每次普通界面调整都需要同步重写规约，说明抽象层级画得太浅，应立即把规约收缩回纯资源所有权协议；若某条规约长期无法区分已知缺陷实现与修复后实现，应删除该规约，直接保留对应的 Swift 确定性测试。
