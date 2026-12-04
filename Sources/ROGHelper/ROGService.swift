protocol ROGService {
    func devices() -> [HIDDeviceInfo]
    func keyboardState() throws -> KeyboardState
    func keyboardBacklightStatus() throws -> String
    func keyboardReportDump() throws -> String
    func setKeyboardBacklight(level: Int, write: Bool) throws
    func setKeyboardEffect(_ effect: AuraEffect, colors: [RGBColor], speed: Int, write: Bool) throws -> [[UInt8]]
}

/// Values decoded from the keyboard's Aura status reports.
struct KeyboardState: Sendable {
    let device: HIDDeviceInfo
    let lastWrittenBrightness: Int?
    let reportByteCount: Int?
    let hasAuraHeader: Bool
    let reportedBrightness: Int?
    let reportedEffect: AuraEffect?
    let reportedEffectSpeed: Int?
    let lastConfirmedEffect: AuraEffect?
    let lastConfirmedEffectSpeed: Int?
    let auraCapability: AuraCapability?

    init(
        device: HIDDeviceInfo,
        lastWrittenBrightness: Int?,
        reportByteCount: Int?,
        hasAuraHeader: Bool,
        reportedBrightness: Int? = nil,
        reportedEffect: AuraEffect? = nil,
        reportedEffectSpeed: Int? = nil,
        lastConfirmedEffect: AuraEffect? = nil,
        lastConfirmedEffectSpeed: Int? = nil,
        auraCapability: AuraCapability? = nil
    ) {
        self.device = device
        self.lastWrittenBrightness = lastWrittenBrightness
        self.reportByteCount = reportByteCount
        self.hasAuraHeader = hasAuraHeader
        self.reportedBrightness = reportedBrightness
        self.reportedEffect = reportedEffect
        self.reportedEffectSpeed = reportedEffectSpeed
        self.lastConfirmedEffect = lastConfirmedEffect
        self.lastConfirmedEffectSpeed = lastConfirmedEffectSpeed
        self.auraCapability = auraCapability
    }
}
