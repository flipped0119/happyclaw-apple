import Testing
@testable import HappyClawKit

@Suite("Cron humanizer")
struct CronHumanizerTests {
    @Test func readsCommonSchedules() {
        #expect(HCCronHumanizer.describe("0 9 * * *") == "每天 09:00")
        #expect(HCCronHumanizer.describe("30 8 * * 1-5") == "工作日 08:30")
        #expect(HCCronHumanizer.describe("0 10 * * 1,3") == "每周一、三 10:00")
        #expect(HCCronHumanizer.describe("0 9,18 * * *") == "每天 09:00、18:00")
        #expect(HCCronHumanizer.describe("0 0 1 * *") == "每月 1 日 00:00")
        #expect(HCCronHumanizer.describe("*/15 * * * *") == "每 15 分钟")
        #expect(HCCronHumanizer.describe("0 */2 * * *") == "每 2 小时")
    }

    @Test func givesUpOnWhatItCannotRead() {
        #expect(HCCronHumanizer.describe("0 9 * 1 *") == nil)
        #expect(HCCronHumanizer.describe("0 9-17 * * *") == nil)
        #expect(HCCronHumanizer.describe("bad") == nil)
    }
}
