import Foundation
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Markable 作者信息（明显水印层）。
///
/// 本文件有意以明文形式存在：拆包后可直接看到作者、仓库与版权声明，
/// 与分散在核心代码中的隐蔽标识互为冗余。未经版权人书面许可，
/// 禁止商用、复制、分发与修改，详见仓库根目录 LICENSE。
enum AuthorInfo {
    static let appName = "Markable"
    static let author = "Lou (real-reb)"
    static let repository = "https://github.com/real-reb/inkpage-ipad"
    static let copyright = "© 2026 Lou (real-reb). All rights reserved."
    static let fingerprint = "MARKABLE-LOU-REALREB-2026-7F3A9C2E-inkpage-ipad"

    /// 写入本地文件 / 同步数据 / 归档清单的作者戳。
    static var fileStamp: String {
        "\(appName) by \(author) · \(copyright) · \(repository) · \(fingerprint)"
    }

    /// AUTHOR.txt 内容（本地库目录、每篇笔记目录、.mark 归档、iCloud 容器各一份）。
    static var authorFileContents: String {
        """
        Markable — iPad 手写 PDF 应用
        作者 / Author: Lou (real-reb)
        仓库 / Repository: https://github.com/real-reb/inkpage-ipad
        版权 / Copyright: © 2026 Lou (real-reb). All rights reserved.
        标识 / ID: MARKABLE-LOU-REALREB-2026-7F3A9C2E-inkpage-ipad

        专有软件，保留所有权利：未经版权人书面许可，禁止商用、复制、分发与修改。
        Proprietary software. No commercial use, copying, distribution, or
        modification without prior written permission from the copyright holder.
        """
    }

    /// 启动时调用，确保作者字符串编译进二进制并写入偏好设置。
    static func touch() {
        let defaults = UserDefaults.standard
        defaults.set(author, forKey: "markableAuthor")
        defaults.set(repository, forKey: "markableRepository")
        defaults.set(copyright, forKey: "markableCopyright")
        defaults.set(fingerprint, forKey: "markableAuthorFingerprint")
    }

    /// 导出 PDF 的文档属性（Author / Creator / Title / Subject / Keywords）。
    static func pdfFormat(title: String) -> UIGraphicsPDFRendererFormat {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextAuthor as String: author,
            kCGPDFContextCreator as String: "\(appName) by \(author) · \(repository)",
            kCGPDFContextTitle as String: title,
            kCGPDFContextSubject as String: copyright,
            kCGPDFContextKeywords as String: "Markable, Lou, real-reb, 7F3A9C2E, \(repository)"
        ]
        return format
    }

    private static func pngProperties(title: String) -> CFDictionary {
        [
            kCGImagePropertyPNGDictionary: [
                kCGImagePropertyPNGAuthor: author,
                kCGImagePropertyPNGCopyright: copyright,
                kCGImagePropertyPNGDescription: fileStamp,
                kCGImagePropertyPNGSoftware: "\(appName) by \(author)",
                kCGImagePropertyPNGTitle: title
            ]
        ] as CFDictionary
    }

    /// 带作者元数据（PNG tEXt：Author / Copyright / Description / Software / Title）的 PNG 数据。
    static func pngData(_ image: UIImage, title: String) -> Data? {
        guard let cgImage = image.cgImage else { return image.pngData() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil) else {
            return image.pngData()
        }
        CGImageDestinationAddImage(destination, cgImage, pngProperties(title: title))
        guard CGImageDestinationFinalize(destination) else { return image.pngData() }
        return data as Data
    }

    /// 直接流式写入 PNG 文件至目标 URL，避免为超大尺寸白板在内存中再分配一份完整的 PNG Data 副本。
    @discardableResult
    static func writePNG(_ image: UIImage, to url: URL, title: String) -> Bool {
        guard let cgImage = image.cgImage else {
            guard let fallback = image.pngData() else { return false }
            return (try? fallback.write(to: url, options: .atomic)) != nil
        }
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-\(url.lastPathComponent)")
        guard let destination = CGImageDestinationCreateWithURL(
            tempURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            guard let fallback = pngData(image, title: title) else { return false }
            return (try? fallback.write(to: url, options: .atomic)) != nil
        }
        CGImageDestinationAddImage(destination, cgImage, pngProperties(title: title))
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            try fm.moveItem(at: tempURL, to: url)
            return true
        } catch {
            try? fm.removeItem(at: tempURL)
            return false
        }
    }
}
