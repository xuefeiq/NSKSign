import Foundation
import CryptoKit

/// 极简 Cloudflare R2（S3 兼容）上传器：AWS Signature V4 + PutObject。
/// 只实现 OTA 分发需要的单对象上传，不引入第三方 SDK。
struct R2Uploader {
    let accountID: String
    let bucket: String
    let accessKeyID: String
    let secretAccessKey: String

    private let region = "auto"
    private let service = "s3"

    struct UploadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 上传本地文件（IPA），回调发送进度 0...1。
    func uploadFile(
        _ fileURL: URL,
        key: String,
        contentType: String,
        progress: @escaping (Double) -> Void
    ) async throws {
        let request = try makeRequest(method: "PUT", key: key, contentType: contentType)
        let delegate = UploadProgressDelegate(progress)
        let (data, response) = try await URLSession.shared.upload(
            for: request, fromFile: fileURL, delegate: delegate
        )
        try validate(response: response, data: data)
    }

    /// 上传小块数据（manifest.plist）。
    func uploadData(_ data: Data, key: String, contentType: String) async throws {
        let request = try makeRequest(method: "PUT", key: key, contentType: contentType)
        let (respData, response) = try await URLSession.shared.upload(for: request, from: data)
        try validate(response: response, data: respData)
    }

    // MARK: - SigV4

    private func makeRequest(method: String, key: String, contentType: String) throws -> URLRequest {
        let host = "\(accountID).r2.cloudflarestorage.com"
        let canonicalURI = self.canonicalURI(for: key)
        guard let url = URL(string: "https://\(host)\(canonicalURI)") else {
            throw UploadError(message: "无效的 R2 地址或对象键")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")

        let now = Date()
        let amzDate = Self.amzDateFormatter.string(from: now)
        let dateStamp = Self.dateFormatter.string(from: now)
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue("UNSIGNED-PAYLOAD", forHTTPHeaderField: "x-amz-content-sha256")

        // 仅签名 host / x-amz-* 三个头；Content-Type 作为普通请求头发送。
        let signedHeaderNames = ["host", "x-amz-content-sha256", "x-amz-date"]
        let canonicalHeaders =
            "host:\(host)\n" +
            "x-amz-content-sha256:UNSIGNED-PAYLOAD\n" +
            "x-amz-date:\(amzDate)\n"
        let signedHeaders = signedHeaderNames.joined(separator: ";")

        let canonicalRequest = [
            method,
            canonicalURI,
            "", // 无 canonical query string
            canonicalHeaders,
            signedHeaders,
            "UNSIGNED-PAYLOAD"
        ].joined(separator: "\n")

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            sha256Hex(canonicalRequest)
        ].joined(separator: "\n")

        let kDate = hmac(Data("AWS4\(secretAccessKey)".utf8), Data(dateStamp.utf8))
        let kRegion = hmac(kDate, Data(region.utf8))
        let kService = hmac(kRegion, Data(service.utf8))
        let kSigning = hmac(kService, Data("aws4_request".utf8))
        let signature = hmac(kSigning, Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }.joined()

        let authorization =
            "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(scope), " +
            "SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    private func canonicalURI(for key: String) -> String {
        let encodedKey = key.split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return "/\(bucket)/\(encodedKey)"
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UploadError(message: "R2 无有效 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let raw = String(data: data, encoding: .utf8) ?? ""
            var detail = raw
            if let m1 = raw.range(of: "<Message>"),
               let m2 = raw.range(of: "</Message>"),
               m1.upperBound < m2.lowerBound {
                detail = String(raw[m1.upperBound..<m2.lowerBound])
            } else if detail.count > 300 {
                detail = String(detail.prefix(300))
            }
            throw UploadError(message: "HTTP \(http.statusCode) \(detail)")
        }
    }

    private func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func hmac(_ key: Data, _ data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return Data(code)
    }

    private static let amzDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd"
        return f
    }()
}

/// 上传进度回调（URLSession 代理在后台队列，切回主线程）。
private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate {
    private let onProgress: (Double) -> Void

    init(_ onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard totalBytesExpectedToSend > 0 else { return }
        let value = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        DispatchQueue.main.async { self.onProgress(min(max(value, 0), 1)) }
    }
}
