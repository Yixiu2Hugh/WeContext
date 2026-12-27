#if WECONTEXT_SPARKLE
import Foundation
import Sparkle

enum UpdatePolicy {
    static let repository = "https://github.com/Yixiu2Hugh/WeContext/releases/"
    static let feed = repository + "latest/download/appcast.xml"
    static let bundleID = "com.wshoto.ai-conversation-sync"

    static func configured(_ info: [String: Any]) -> Bool {
        guard info["CFBundleIdentifier"] as? String == bundleID,
              info["SUFeedURL"] as? String == feed,
              let build = info["CFBundleVersion"] as? String, buildNumber(build) != nil,
              let key = info["SUPublicEDKey"] as? String, let bytes = Data(base64Encoded: key),
              bytes.count == 32, bytes.contains(where: { $0 != 0 }),
              (info["SUSignedFeedFailureExpirationInterval"] as? NSNumber)?.doubleValue == 0 else { return false }
        let required = ["SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction"]
        let forbidden = ["SUAllowsKeyRotationBeforeExtraction", "SUAllowsPackageUpdates",
                         "SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUAllowsAutomaticUpdates"]
        return required.allSatisfy { info[$0] as? Bool == true } &&
            forbidden.allSatisfy { info[$0] as? Bool == false } &&
            info["SUSendProfileInfo"] as? Bool != true && info["SUEnableSystemProfiling"] as? Bool != true
    }

    static func buildNumber(_ value: String) -> UInt64? {
        guard let number = UInt64(value), number > 0, String(number) == value else { return nil }
        return number
    }

    static func allows(_ item: SUAppcastItem, current: String) -> Bool {
        guard item.signingValidationStatus == .succeeded, item.channel == nil,
              !item.isInformationOnlyUpdate, !item.isDeltaUpdate, item.installationType == "application",
              item.minimumOperatingSystemVersionIsOK, item.maximumOperatingSystemVersionIsOK,
              item.minimumUpdateVersionIsOK, item.arm64HardwareRequirementIsOK,
              let build = buildNumber(item.versionString), let installed = buildNumber(current), build > installed,
              item.displayVersionString.range(of: #"^[0-9]{1,10}(\.[0-9]{1,10}){0,2}$"#, options: .regularExpression) != nil,
              let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any],
              let signature = enclosure["sparkle:edSignature"] as? String,
              Data(base64Encoded: signature)?.count == 64,
              let url = item.fileURL, url.absoluteString.hasPrefix(repository + "download/"),
              url.standardized == url, url.query == nil, url.fragment == nil,
              url.pathExtension.lowercased() == "zip", item.contentLength > 0 else { return false }
        return true
    }

    static func notes(_ text: String?) -> String {
        let clean = String((text ?? "").prefix(2048))
            .replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if clean.isEmpty { return "更新完成后，WeContext 会自动重启。" }
        return clean.count > 160 ? String(clean.prefix(159)) + "…" : clean
    }

    // Do not expose raw network errors or URL parameters, paths and underlying diagnostic data.
    static func message(for error: Error) -> UpdateScreen {
        let e = error as NSError
        if e.domain == SUSparkleErrorDomain {
            switch e.code {
            case 1001:
                switch (e.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.intValue {
                case 1: return .message("已是最新版本", "无需更新。", retry: false)
                case 2: return .message("当前版本比发布版更新", "将继续使用当前版本。", retry: false)
                case 3, 4, 5: return .message("暂无兼容的更新", "新版本不支持这台 Mac 或当前的 macOS 版本。", retry: false)
                default: return .message("暂无可用更新", "目前没有适用于这台 Mac 的新版本。", retry: false)
                }
            case 1003, 1005:
                return .message("当前位置无法更新", "请将 WeContext 移到「应用程序」文件夹，从那里打开后重试。", retry: true)
            case 4000, 4001, 4008, 4012:
                return .message("无法写入应用程序", "请检查安装位置的写入权限，或请管理员授权后重试。", retry: true)
            case 1000, 3001, 3002, 4006, 4009:
                return .message("更新未通过安全验证", "已停止更新。请稍后重试，若仍然失败，请联系开发者。", retry: true)
            case 4007:
                return .message("已取消安装", "可以稍后从 WeContext 菜单再次检查更新。", retry: true)
            case 1002, 2001: break
            default: return .message("更新未完成", "请检查可用磁盘空间和安装权限后重试。", retry: true)
            }
        } else if e.domain != NSURLErrorDomain {
            return .message("无法开始更新", "请确认使用的是完整的正式版应用。", retry: true)
        }
        return .message("无法连接更新服务", "请检查网络连接，或稍后重试。", retry: true)
    }
}
#endif
