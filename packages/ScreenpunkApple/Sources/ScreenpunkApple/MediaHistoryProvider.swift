import Foundation
import Security
import ScreenpunkCore

enum MediaHistoryError: String, Error {
    case invalidRequest = "validation_failed"
    case permissionRequired = "permission_required"
    case unsupported
    case expired
    case gap
    case offline = "device_offline"
    case tooLarge = "size_limit"
    case superseded
}

struct MediaRecording: Sendable {
    let providerID: String
    let interval: MediaUTCInterval
}

struct MediaRecordingPage: Sendable {
    let recordings: [MediaRecording]
    let nextOffset: Int?
    let complete: Bool
}

protocol MediaHistoryProvider: Sendable {
    func recordings(in window: MediaUTCInterval, offset: Int) async throws -> MediaRecordingPage
    func playbackRequest(for recording: MediaRecording) async throws -> MediaPlaybackRequest
}

struct MediaProviderHTTP: Sendable {
    let origin: CloudOriginScope
    private let transport: URLSession

    init(origin: CloudOriginScope, pin: ReviewedCertificatePin? = nil) {
        self.origin = origin
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        transport = URLSession(configuration: configuration, delegate: MediaTransportDelegate(pin: pin), delegateQueue: nil)
    }

    func url(path: String, query: [URLQueryItem] = []) throws -> URL {
        guard path.hasPrefix("/"), !path.hasPrefix("//") else { throw MediaHistoryError.invalidRequest }
        var components = URLComponents(url: origin.url, resolvingAgainstBaseURL: false)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { throw MediaHistoryError.invalidRequest }
        return url
    }

    func fetch(_ request: URLRequest, maximumBytes: Int = 512 * 1024) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, url.scheme == "https", url.host == origin.url.host,
              url.port == origin.url.port, url.user == nil, url.password == nil else {
            throw MediaHistoryError.invalidRequest
        }
        let (bytes, response) = try await transport.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw MediaHistoryError.offline }
        switch response.statusCode {
        case 200, 206: break
        case 401, 403: throw MediaHistoryError.permissionRequired
        case 404, 410: throw MediaHistoryError.expired
        default: throw MediaHistoryError.offline
        }
        guard response.expectedContentLength <= maximumBytes else { throw MediaHistoryError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw MediaHistoryError.tooLarge }
            data.append(byte)
        }
        return (data, response)
    }
}

private final class MediaTransportDelegate: NSObject, URLSessionTaskDelegate {
    let pin: ReviewedCertificatePin?
    init(pin: ReviewedCertificatePin?) { self.pin = pin }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let pin else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard pin.matches(scheme: space.protocol, host: space.host, port: space.port),
              let trust = space.serverTrust, pin.accepts(trust, host: space.host) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct MediaPlaybackRequest: Sendable {
    let transport: MediaProviderHTTP
    let request: URLRequest
}
