import SwiftUI
import Testing
@testable import HappyClawDesignSystem

@Suite("UIExtremeGlassAndTokens")
struct UIExtremeGlassAndTokensTests {
    @Test("HCLiquidGlassModifier opaque fallback gate respects Reduce Transparency and palette glass toggle")
    func liquidGlassFallbackGate() {
        #expect(!HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: false,
            reduceGlassEffects: false
        ))
        #expect(HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: true,
            reduceGlassEffects: false
        ))
        #expect(HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: false,
            reduceGlassEffects: true
        ))
        #expect(HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: true,
            reduceGlassEffects: true
        ))
    }

    @Test("HCLiquidGlassModifier preserves default and explicit interactive/tinted configuration")
    @MainActor
    func liquidGlassModifierConfiguration() {
        let defaultModifier = HCLiquidGlassModifier(shape: Capsule())
        #expect(defaultModifier.interactive == true)
        #expect(defaultModifier.tinted == false)

        let staticTinted = HCLiquidGlassModifier(shape: Circle(), interactive: false, tinted: true)
        #expect(staticTinted.interactive == false)
        #expect(staticTinted.tinted == true)
    }

    @Test("HCConcentricRadius fallback radii match design tokens")
    func concentricRadiusFallbacks() {
        #expect(HCConcentricRadius.medium.fallbackCornerRadius == 18)
        #expect(HCConcentricRadius.large.fallbackCornerRadius == 22)
        #expect(HCConcentricRadius.composer.fallbackCornerRadius == 26)
    }

    @Test("HCGlassEffectGroup preserves default and custom optical refraction spacing")
    @MainActor
    func glassEffectGroupSpacing() {
        let defaultGroup = HCGlassEffectGroup { EmptyView() }
        #expect(defaultGroup.spacing == 12)

        let lightboxGroup = HCGlassEffectGroup(spacing: 10) { EmptyView() }
        #expect(lightboxGroup.spacing == 10)
    }

    @Test("HCStatusBadge clamps maxLines and preserves HCStatusTone configurations")
    @MainActor
    func statusBadgeTonesAndLineClamp() {
        let tones: [HCStatusTone] = [.accent, .success, .warning, .danger, .neutral]
        for tone in tones {
            let badge = HCStatusBadge("状态", tone: tone, showDot: true, allowsTruncation: true, maxLines: 2)
            #expect(badge.tone == tone)
            #expect(badge.showDot == true)
            #expect(badge.allowsTruncation == true)
            #expect(badge.maxLines == 2)
        }

        let clampedZero = HCStatusBadge("单行", maxLines: 0)
        let clampedNegative = HCStatusBadge("单行", maxLines: -3)
        #expect(clampedZero.maxLines == 1)
        #expect(clampedNegative.maxLines == 1)
    }

    @Test("Approval choices and task details provide stable Identifiable keys")
    func stableForEachIdentities() {
        let choiceA = HCApprovalQuestion.Choice("继续执行", detail: "运行静态守卫", tag: "推荐")
        let choiceB = HCApprovalQuestion.Choice("取消")
        #expect(choiceA.id == "继续执行")
        #expect(choiceB.id == "取消")
        #expect(choiceA.id != choiceB.id)
        #expect(choiceA.isEnabled == true)

        let detailA = HCTaskItem.Detail("构建检查", meta: "1.2s")
        let detailB = HCTaskItem.Detail("构建检查", meta: "2.4s")
        #expect(detailA.id == "构建检查::1.2s")
        #expect(detailB.id == "构建检查::2.4s")
        #expect(detailA.id != detailB.id)
    }

    @Test("HCToastCapsule and HCGlassTabItem store expected metadata")
    @MainActor
    func toastAndGlassTabModels() {
        let toast = HCToastCapsule(message: "已保存", style: .success, actionTitle: "撤销", onAction: {})
        #expect(toast.message == "已保存")
        #expect(toast.style == .success)
        #expect(toast.actionTitle == "撤销")

        let tab = HCGlassTabItem(id: "chat", title: "对话", systemImage: "bubble.left.and.bubble.right")
        #expect(tab.id == "chat")
        #expect(tab.hasBadgeDot == false)
    }
}
