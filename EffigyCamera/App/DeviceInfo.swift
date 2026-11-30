import ARKit
import UIKit

/// Facts about this phone or iPad that the Mac shows and uses.
enum DeviceInfo {
    static var deviceID: String {
        let key = "effigy.deviceID"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    /// Hardware model identifier, e.g. "iPhone17,1" or "iPad16,3".
    static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    static var name: String { isPad ? "iPad" : "iPhone" }

    /// LiDAR-equipped devices support scene reconstruction.
    static var hasLiDAR: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) }

    static var bodyTrackingSupported: Bool { ARBodyTrackingConfiguration.isSupported }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}
