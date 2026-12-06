# Third-Party Notices

HappyClaw iOS is released under the MIT License (see `LICENSE`). The UI patterns and components listed below are adapted from open-source projects and remain under their respective licenses.

## Persona (`nwverse/persona`)

- Source: https://github.com/nwverse/persona
- License: MIT License

Adapted components in `Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/PersonaAdaptedComponents.swift`:

- `HCSheetClose` / `HCSheetConfirm` — adapted from `apple/Persona/DesignSystem/SheetActions.swift` (consistent iOS 26 `Button(role: .close)` high-contrast close action and confirm/busy toolbar control).
- `HCApprovalCard` / `HCApprovalQuestion` / `HCApprovalAnswers` — adapted from `apple/Packages/BeautifulUI/Sources/BeautifulUI/Components/ApprovalCard.swift` (single/multi-choice agent questions with detail subtitles, recommended tags, and free-text fallback).
- `HCTaskRows` / `HCTaskItem` — adapted from `apple/Packages/BeautifulUI/Sources/BeautifulUI/Components/TaskRows.swift` (live subagent/workflow progress capsules with pending/running/completed/failed states and expandable detail rows).
- `HCConfirmationQueue` — adapted from `apple/Persona/App/PhoneConfirmations.swift` (FIFO single-dialog confirmation queue backed by `CheckedContinuation`).
- `HCToastCapsule` — adapted from `apple/Persona/DesignSystem/Toasts.swift` (semantic Liquid Glass toast capsule with action hit-targets).
- `HCStateCache` / `HCCoalescedRefresh` (`Packages/HappyClawCore/Sources/HappyClawCore/StateCache.swift`) — adapted from `apple/Packages/PersonaWire/Sources/PersonaWire/StateCache.swift` and `apple/Persona/App/CoalescedRefresh.swift` (serial atomic SWR disk snapshots and coalesced refresh deduplication).

## Hermex (`uzairansaruzi/hermex`)

- Source: https://github.com/uzairansaruzi/hermex
- License: MIT License

Adapted patterns and components:
- `HCHaptics` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/Haptics.swift`) — modeled after `SessionHaptics.swift` and `ChatHaptics.swift`.
- `HCTactileButtonStyle` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/TactileButtonStyle.swift`) — adapted from `ChatTactileButtonStyle.swift`.
- `HCContextWindowRingView` (`Packages/HappyClawDesignSystem/Sources/HappyClawDesignSystem/ContextWindowRingView.swift`) — adapted from `ContextWindowIndicatorView.swift`.
- `HCChatScrollPolicy` (`Packages/HappyClawCore/Sources/HappyClawCore/ChatScrollPolicy.swift`) — adapted from `ChatScrollPolicy.swift`.
- `HCFontFamily`, `HCMotion.freshRowTransition`, `HCNetworkPathMonitor`, and favorite model pinning — inspired by `AppFont.swift`, `ChatMotion.swift`, `NetworkPathMonitor`, and `DefaultModelPickerView.swift`.

## Scarf (`awizemann/scarf`) & Orca (`stablyai/orca`)

- Sources: https://github.com/awizemann/scarf, https://github.com/stablyai/orca
- License: MIT License

Adapted patterns:
- Per-tab isolated `NavigationStack` architecture, compact list density (`hcListDensity` / `hcCompactListRow`), and tool-category icon tinting — inspired by `ScarfGoTabRoot.swift`, `ListDensity.swift`, and `ToolKind+Tone.swift`.
- Bounded in-memory diagnostic ring buffer (`HCDiagnosticsLog`) and in-app connection log viewer — inspired by `ScarfMonRingBuffer.swift` and Orca `mobile/app/connection-log.tsx`.

## sherpa-onnx (`k2-fsa/sherpa-onnx`)

- Source: https://github.com/k2-fsa/sherpa-onnx
- License: Apache License 2.0

Used as an optional on-device offline speech-to-text runtime (`Packages/HappyClawKit/Sources/HappyClawKit/OnDeviceASRRuntime.swift`) loading user-downloaded open-source ONNX ASR models (SenseVoice-Small / Paraformer-ZH) on demand with zero bundled model weights.

```text
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
