# HappyClaw Apple Agent UI 验收清单

> 凡改动任何可见 Apple UI、布局、交互、Widget 或 Live Activity，动手前与提 PR 前逐项核对本清单。
> **杜绝空载静态图假绿**：仅截一张空白欢迎页或空闲单条消息不算通过，必须验证满载复合态与多姿态切换。

---

## 1. 动手前（Pre-Edit）

- [ ] 已读 [DESIGN_SYSTEM.md](DESIGN_SYSTEM.md) 与 [ARCHITECTURE.md](../../ARCHITECTURE.md)。
- [ ] 按改动面加载对应规范 Skill：`swiftui-specialist`（通用 SwiftUI）、`swiftui-whats-new-27`（Liquid Glass / iOS 27）、`app-resizability`（iPhone Duo / 多窗缩放）。
- [ ] 确认不动冻结的 `AppStore`，不在输入框加入语音/电话按钮，不新增无高频价值的功能入口。

## 2. 编码硬约束（Code Gate）

- [ ] **零 UIKit SplitView**：iOS/iPadOS/Duo 路径不引入 `NavigationSplitView` / `UISplitViewController`。
- [ ] **真 Liquid Glass**：仅悬浮控制层使用玻璃；绝不 `.buttonStyle(.plain)` 叠 `.hcLiquidGlass`；绝不在 `ButtonStyle` 内递归 `.buttonStyle(.glass)`；玻璃表面均响应 `accessibilityReduceTransparency` + `palette.reduceGlassEffects`。
- [ ] **无全屏模糊与裸阴影**：`Shell/` 不挂 `.blur(radius:)`；`Packages/HappyClawFeatures/Sources/` 不新增 `.shadow(`。
- [ ] **语义色与语义字号**：色彩走 `palette.*`（不新增 `Color.red` / `.foregroundStyle(.orange)` 等硬编码）；字号走 `.hcFont(...)`；Chrome 封顶 `.dynamicTypeSize(...DynamicTypeSize.xxxLarge)`，正文与编辑区放行 AX5。
- [ ] **动效与触觉**：动画经 `HCMotion.resolve(..., reduceMotion:)`，触觉经 `HCHaptics`。

## 3. 满载复合态视觉验收（Full-Load Visual Gate）

运行一键巡检脚本产出 4 张核心验收截图到 `scratch/duo-visual-check/`，并用 `Read` 逐张看图复核（截图后确保临时模拟器已自动清理）：

```bash
bash ci/duo_visual_shots.sh
```

> 仅支持纯非视觉改动跳过实装截图，且 PR 描述必须显式声明：`ui-visual-exempt: <具体原因>`。

### 必查 4 张核心画面

1. **Duo 展开横屏空闲 + 悬浮抽屉**（`01-duo-unfolded-drawer.png`）
   - [ ] 底部输入药丸为 48pt 单行悬浮玻璃态，无语音/电话按钮。
   - [ ] 展开侧栏为圆角悬浮玻璃抽屉，**不压缩**右侧对话宽度，顶部无多余空白导航栏，收起按钮使用原生 `sidebar.leading`（`◧`）。
2. **Duo 折叠外屏滚离底部透底**（`02-duo-folded-scrolled-translucent.png`）
   - [ ] 外屏 `compact` 单栏布局完整，无双栏残留或裁切。
   - [ ] 向上滚离底部后，消息正文清晰透过 48pt 悬浮玻璃药丸可见，无死黑 `HCFooterFog` 断层；底部紧贴 Home Indicator 安全区顶边。
3. **满载复合态：思考中 + 排队条 + 多后台任务**（`03-duo-full-load-compound.png`）
   - [ ] 思考预览为无框 3 行实时文本，不抖动列表。
   - [ ] 排队消息呈现为独立 32pt 悬浮玻璃条，与下方 48pt 主药丸保持清晰 6pt 间距。
   - [ ] 后台任务收敛为单胶囊入口，与思考流、排队条、输入框共存时不重叠、不溢出安全区。
4. **单列原生设置 Sheet**（`04-settings-sheet.png`）
   - [ ] 强制单列 `NavigationStack` + 舒适可读边距，零歪头双栏、零三行说明书文案、单层外观预览、标准关闭按钮。

### 额外高危回归检查（涉及对应改动时必测）

- [ ] **浅色 / 深色 + 降低透明度（Reduce Transparency）**：文字对比度清晰、玻璃正确回退至 `palette.elevated` + 0.5pt hairline。
- [ ] **Dynamic Type**：`.xxxLarge` 下 Chrome 胶囊无换行/裁切；AX3–AX5 下正文与编辑区正常放大且可滚动。
- [ ] **Book / 折叠切换**：展开 ↔ 半折 Book ↔ 外屏折叠往返无崩溃、无输入焦点/草稿丢失、无列表位置跳变。

## 4. 提 PR 前确定性门禁

```bash
bash ci/check_engineering_guards.sh \
  && bash ci/check_crash_guards.sh \
  && bash ci/check_architecture_guards.sh \
  && bash ci/check_architecture_guards.sh --self-test \
  && python3 -I ci/check_perf_guards.py \
  && bash ci/duo_visual_shots.sh --self-test \
  && ruby ci/check_regression_cases.rb
```

- [ ] 所有静态守卫、自测与受影响定向单测全绿。
- [ ] PR 描述附实装看图结论（或显式 `ui-visual-exempt: <原因>`）与本地 Review 印章。
