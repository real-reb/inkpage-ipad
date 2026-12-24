import Foundation

/// 作者水印 / Author watermark — Markable by Lou (real-reb).
/// © 2026 Lou (real-reb). All rights reserved.
/// Repository: https://github.com/real-reb/inkpage-ipad
/// 未经版权人书面许可，禁止商用、复制、分发与修改，详见仓库 LICENSE。
enum AuthorInfo {
    static let author = "Lou (real-reb)"
    static let repository = "https://github.com/real-reb/inkpage-ipad"
    static let copyright = "© 2026 Lou (real-reb). All rights reserved."
    /// 唯一指纹：封装/抄袭溯源标识，请勿移除。
    static let fingerprint = "Markable by Lou (real-reb) © 2026 · real-reb/inkpage-ipad · MARKABLE-LOU-REALREB-2026-7F3A9C2E-inkpage-ipad"

    /// 启动时写入 UserDefaults，确保指纹进入二进制且可查（非死代码）。
    static func touch() {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "authorFingerprint") != fingerprint {
            defaults.set(fingerprint, forKey: "authorFingerprint")
            defaults.set(author, forKey: "authorName")
            defaults.set(repository, forKey: "authorRepository")
        }
    }
}
