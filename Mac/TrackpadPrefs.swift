import Foundation
import IOKit

/// 读这台 Mac 的触控板手势设置（和「系统设置 → 触控板」一致），连上时发给手机
enum TrackpadPrefsReader {
    private static let builtInDomain = "com.apple.AppleMultitouchTrackpad"
    private static let magicDomain = "com.apple.driver.AppleBluetoothMultitouch.trackpad"

    static func read() -> MacTrackpadPrefs {
        let builtIn = hasMultitouchDevice()
        // 自带触控板用它自己的设置；台式机（Mac mini 等）看有没有设置过妙控板
        let magicConfigured = value("Clicking", magicDomain) != nil
        let domain = builtIn ? builtInDomain : magicDomain
        func int(_ key: String, _ fallback: Int) -> Int { (value(key, domain) as? NSNumber)?.intValue ?? fallback }
        func bool(_ key: String, _ fallback: Bool) -> Bool { int(key, fallback ? 1 : 0) != 0 }

        let threeDrag = bool("TrackpadThreeFingerDrag", false)
        // 系统默认：三指左右滑切全屏应用、三指上滑调度中心；开了三指拖移后这些改成四指
        let threeH = threeDrag ? 0 : int("TrackpadThreeFingerHorizSwipeGesture", 2)
        let threeV = threeDrag ? 0 : int("TrackpadThreeFingerVertSwipeGesture", 2)
        let fourH = int("TrackpadFourFingerHorizSwipeGesture", 2)
        let fourV = int("TrackpadFourFingerVertSwipeGesture", 2)
        let natural = (CFPreferencesCopyAppValue("com.apple.swipescrolldirection" as CFString,
                                                 kCFPreferencesAnyApplication) as? NSNumber)?.boolValue ?? true
        return MacTrackpadPrefs(
            hasTrackpad: builtIn || magicConfigured,
            secondaryClick: bool("TrackpadRightClick", true),
            naturalScroll: natural,
            threeFingerDrag: threeDrag,
            spacesFingers: threeH == 2 ? 3 : (fourH == 2 ? 4 : 0),
            missionFingers: threeV == 2 ? 3 : (fourV == 2 ? 4 : 0),
            pinchZoom: bool("TrackpadPinch", true))
    }

    private static func value(_ key: String, _ domain: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }

    /// 自带触控板（以及连着的妙控板）在 IOKit 里是 AppleMultitouchDevice
    private static func hasMultitouchDevice() -> Bool {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("AppleMultitouchDevice"), &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        let first = IOIteratorNext(it)
        if first != 0 { IOObjectRelease(first); return true }
        return false
    }
}
