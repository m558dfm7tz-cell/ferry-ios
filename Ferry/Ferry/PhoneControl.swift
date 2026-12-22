import Foundation
import CryptoKit
import Network

struct ControlError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct PhoneTaskSpec: Codable {
    var Name = "", Program = "", Arguments = "", Folder = ""
    var Display = false, AtLogin = false, Retry = false
    var Mode = 0
}

struct PhoneJob: Decodable, Identifiable {
    let Id: String
    let Spec: PhoneTaskSpec
    let State: String
    let Pid: Int
    let Seconds: Int
    var id: String { Id }
}

struct PhoneDeskResult: Decodable {
    let Message: String
    let Jobs: [PhoneJob]?
    let Log: String?
}

private struct PhoneRequest: Encodable {
    let Op: String
    let Id: String
    let Spec: PhoneTaskSpec?
}

private extension Data {
    var hexString: String { map { String(format: "%02X", $0) }.joined() }
}

// One newline-framed request/response session per operation, as in LanPeerService.
private final class DeskSocket {
    let connection: NWConnection
    let timer: DispatchWorkItem
    init(_ host: String, seconds: Int) throws {
        let ip = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard ip.count == 4, ip.map({ String($0) }).joined(separator: ".") == host,
              ip[0] == 10 || (ip[0] == 192 && ip[1] == 168) ||
                (ip[0] == 172 && (16...31).contains(ip[1])) else {
            throw ControlError("请使用电脑的局域网 IPv4 地址。")
        }
        let socket = NWConnection(host: NWEndpoint.Host(host), port: 44183, using: .tcp)
        connection = socket
        timer = DispatchWorkItem { socket.cancel() }
        let queue = DispatchQueue(label: "Ferry.PhoneControl")
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: timer)
        socket.stateUpdateHandler = { [weak socket] state in
            switch state {
            case .waiting(_), .failed(_): socket?.cancel()
            default: break
            }
        }
        socket.start(queue: queue)
    }
    func close() { timer.cancel(); connection.cancel() }

    func exchange(_ fields: [String:String]) async throws -> [String:String] {
        try Task.checkCancellation()
        var data = try JSONEncoder().encode(fields)
        data.append(10)
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { reply.resume(throwing: error) } else { reply.resume() }
            })
        }
        var line = Data()
        while line.count < 220000 {
            let part: Data = try await withCheckedThrowingContinuation { reply in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, error in
                    if let data, !data.isEmpty { reply.resume(returning: data) }
                    else if let error { reply.resume(throwing: error) }
                    else { reply.resume(throwing: ControlError("电脑未应答，请检查配对、授权和 Ferry 版本。")) }
                }
            }
            line.append(part)
            if line.last == 10 {
                guard line.count <= 220001, let json = try JSONSerialization.jsonObject(with: line) as? [String:Any]
                else { throw ControlError("电脑回复格式错误。") }
                let packet = json.compactMapValues { $0 as? String }
                if packet["Kind"] == "error" { throw ControlError(packet["Text"] ?? "请求被拒绝") }
                return packet
            }
        }
        throw ControlError("电脑回复过长。")
    }
}

struct PhoneControl: Codable {
    var local = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var peer = "", power = "", jobs = ""
    var pairingSecret = ""

    static func load(_ origin: String) throws -> Self {
        guard let value = try KeychainCredentialStore().token(for: "phone-control/" + origin) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(value.utf8))
    }

    func save(_ origin: String) throws {
        let value = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        try KeychainCredentialStore().save(token: value, for: "phone-control/" + origin)
    }

    static func key(_ value: String) throws -> SymmetricKey {
        let chars = Array(value.utf8)
        guard chars.count == 32, value.allSatisfy({ $0.isHexDigit }) else { throw ControlError("请输入 32 位十六进制授权码。") }
        var bytes = Data()
        for i in stride(from: 0, to: 32, by: 2) {
            guard let byte = UInt8(String(decoding: chars[i...i+1], as: UTF8.self), radix: 16)
            else { throw ControlError("授权码格式错误。") }
            bytes.append(byte)
        }
        return SymmetricKey(data: bytes)
    }

    func probe(_ host: String) async throws -> (String,String) {
        let socket = try DeskSocket(host, seconds: 5)
        defer { socket.close() }
        let reply = try await socket.exchange(["Kind":"probe", "FromId":local])
        guard reply["Kind"] == "ok", let id = reply["FromId"], id.count == 32, id.allSatisfy({ $0.isHexDigit }),
              peer.isEmpty || peer == id else { throw ControlError("设备身份不匹配，请核对电脑地址。") }
        return (id, reply["Name"] ?? host)
    }

    func paired(_ host: String, code: String) async throws -> Self {
        guard code.count == 6, code.allSatisfy({ $0.isNumber }) else { throw ControlError("请填写六位配对码。") }
        let id = (try await probe(host)).0
        let socket = try DeskSocket(host, seconds: 8)
        defer { socket.close() }
        var result = self
        result.peer = id
        if result.pairingSecret.isEmpty {
            result.pairingSecret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).hexString }
        }
        let reply = try await socket.exchange(["Kind":"pair","FromId":local,"Name":"Ferry iPhone",
                                               "Code":code,"Token":result.pairingSecret])
        guard reply["Kind"] == "ok" else { throw ControlError("配对失败") }
        return result
    }

    func sendPower(_ host: String, action: String) async throws -> String {
        let key = try Self.key(power)
        let socket = try DeskSocket(host, seconds: 10)
        defer { socket.close() }
        let packet = try await socket.exchange(["Kind":"power-v1","FromId":local,"Text":action])
        guard packet["Kind"] == "power-challenge", packet["FromId"] == peer,
              let nonce = packet["Code"], nonce.count == 64 else { throw ControlError("请检查电脑的电源授权。") }
        let body = "FerryPower1|\(local)|\(peer)|\(action)|\(nonce)"
        let proof = Data(HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key))
        let result = try await socket.exchange(["Kind":"power-proof","Code":proof.hexString])
        guard result["Kind"] == "ok" else { throw ControlError("操作结果未知，请检查电脑状态。") }
        return result["Text"] ?? "电脑已受理"
    }

    func request(_ host: String, _ op: String, id: String = "", spec: PhoneTaskSpec? = nil) async throws -> PhoneDeskResult {
        let key = try Self.key(jobs)
        let socket = try DeskSocket(host, seconds: op == "save" ? 75 : 12)
        defer { socket.close() }
        let challenge = try await socket.exchange(["Kind":"desk-v1","FromId":local,"Code":"jobs"])
        guard challenge["Kind"] == "desk-challenge", let nonce = challenge["Code"], nonce.count == 48
        else { throw ControlError("请检查电脑的任务授权。") }
        let context = "desk-v1/\(local)/\(peer)/jobs/\(nonce)"
        let json = try JSONEncoder().encode(PhoneRequest(Op: op, Id: id, Spec: spec))
        let box = try AES.GCM.seal(json, using: key, authenticating: Data((context + "/in").utf8))
        // DeskWire serializes nonce, tag, ciphertext in that order.
        let wire = box.nonce.withUnsafeBytes { Data($0) } + box.tag + box.ciphertext
        let packet = try await socket.exchange(["Kind":"desk-request","Text":wire.base64EncodedString()])
        guard packet["Kind"] == "desk-result", let payload = Data(base64Encoded: packet["Text"] ?? ""), payload.count >= 28
        else { throw ControlError("任务回复不完整。") }
        let sealed = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: payload.prefix(12)),
                                            ciphertext: payload.dropFirst(28), tag: payload[12..<28])
        let plain = try AES.GCM.open(sealed, using: key, authenticating: Data((context + "/out").utf8))
        let result = try JSONDecoder().decode(PhoneDeskResult.self, from: plain)
        if !result.Message.isEmpty { throw ControlError(result.Message) }
        return result
    }
}
