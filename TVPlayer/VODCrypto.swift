import Foundation
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// 2.5.0：影视用到的 AES 解密（TVBox「2423」加密配置 / ;pk; ECB 配置 / 离线下载 HLS AES-128 分片）。
// iOS 上走系统 CommonCrypto；Linux 单元测试走下面的纯 Swift 实现（同一套接口，结果逐字节一致）。
// 只用 Foundation。

enum VODCrypto {
    /// AES-CBC 解密 + PKCS7 去填充（key 16/24/32 字节，iv 16 字节）。失败返回 nil
    static func aesCBCDecrypt(_ data: Data, key: Data, iv: Data, padding: Bool = true) -> Data? {
        guard [16, 24, 32].contains(key.count), iv.count == 16, !data.isEmpty, data.count % 16 == 0 else { return nil }
        #if canImport(CommonCrypto)
        return cc(data, key: key, iv: iv, ecb: false, padding: padding)
        #else
        return SoftAES(key: key)?.decryptCBC(data, iv: iv, padding: padding)
        #endif
    }

    /// AES-ECB 解密 + PKCS7 去填充
    static func aesECBDecrypt(_ data: Data, key: Data) -> Data? {
        guard [16, 24, 32].contains(key.count), !data.isEmpty, data.count % 16 == 0 else { return nil }
        #if canImport(CommonCrypto)
        return cc(data, key: key, iv: nil, ecb: true, padding: true)
        #else
        return SoftAES(key: key)?.decryptECB(data)
        #endif
    }

    #if canImport(CommonCrypto)
    private static func cc(_ data: Data, key: Data, iv: Data?, ecb: Bool, padding: Bool) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let outCap = out.count
        var moved = 0
        var opts = CCOptions(0)
        if padding { opts |= CCOptions(kCCOptionPKCS7Padding) }
        if ecb { opts |= CCOptions(kCCOptionECBMode) }
        let ivBytes = iv ?? Data(count: 16)
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    ivBytes.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), opts,
                                k.baseAddress, key.count, ecb ? nil : v.baseAddress,
                                d.baseAddress, data.count, o.baseAddress, outCap, &moved)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        out.count = moved
        return out
    }
    #endif

    /// 十六进制文本 → 字节（忽略空白；长度为奇数或含非十六进制字符返回 nil）
    static func hex(_ s: String) -> Data? {
        let chars = Array(s.utf8.filter { $0 != 0x20 && $0 != 0x0A && $0 != 0x0D && $0 != 0x09 })
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func v(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x41...0x46: return c - 0x41 + 10
            case 0x61...0x66: return c - 0x61 + 10
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let a = v(chars[i]), let b = v(chars[i + 1]) else { return nil }
            out.append(a << 4 | b)
            i += 2
        }
        return out
    }

    static func isHex(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func hexString(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// FongMi padEnd：不足 16 位右补 "0"，超过 16 位保持原样（AES 按实际长度 16/24/32 用）
    static func padEnd(_ s: String) -> String {
        s.count >= 16 ? s : s + String(repeating: "0", count: 16 - s.count)
    }

    /// TVBox / FongMi「2423」加密配置（Decoder.cbc）：
    /// 整段是十六进制；开头 hex("$#" + 密钥 + "#$")（所以以 2423 开头、以 2324 结束密钥段），
    /// 中间是 AES/CBC/PKCS5 密文的十六进制，最后 26 位十六进制 = 13 个字符的 IV。
    /// 密钥、IV 都按 FongMi 的做法转小写后右补 "0" 到 16 位。
    static func decrypt2423(_ text: String) -> String? {
        let data = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard data.hasPrefix("2423"), data.count > 4 + 26, let r = data.range(of: "2324") else { return nil }
        let keyEnd = data.index(r.upperBound, offsetBy: 0)
        let ivStart = data.index(data.endIndex, offsetBy: -26)
        guard keyEnd <= ivStart else { return nil }
        guard let head = hex(String(data[data.startIndex..<keyEnd])),
              let headText = String(data: head, encoding: .utf8)?.lowercased(),
              let a = headText.range(of: "$#"), let b = headText.range(of: "#$"), a.upperBound <= b.lowerBound,
              let ivData = hex(String(data[ivStart...])) else { return nil }
        let key = padEnd(String(headText[a.upperBound..<b.lowerBound]))
        let iv = padEnd(String(decoding: ivData, as: UTF8.self).lowercased())
        guard let body = hex(String(data[keyEnd..<ivStart])),
              let k = key.data(using: .utf8), let v = iv.data(using: .utf8), v.count == 16,
              let plain = aesCBCDecrypt(body, key: k, iv: v) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// 「配置地址;pk;密钥」：内容是 AES/ECB/PKCS5 密文的十六进制（FongMi Decoder.ecb）
    static func decryptECBHex(_ text: String, key: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isHex(t), let d = hex(t), let k = padEnd(key).data(using: .utf8),
              let plain = aesECBDecrypt(d, key: k) else { return nil }
        return String(data: plain, encoding: .utf8)
    }
}

// MARK: 纯 Swift AES（只做解密；Linux 测试 / 没有 CommonCrypto 时用）

struct SoftAES {
    private let rounds: Int
    private let w: [UInt32]          // 解密轮密钥（等价逆密码用的扩展密钥）

    private static let sbox: [UInt8] = {
        var s = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1, q: UInt8 = 1
        repeat {
            // p *= 3
            p = p ^ (p << 1) ^ ((p & 0x80) != 0 ? 0x1B : 0)
            // q /= 3
            q ^= q << 1; q ^= q << 2; q ^= q << 4
            if (q & 0x80) != 0 { q ^= 0x09 }
            let x = q ^ rotl8(q, 1) ^ rotl8(q, 2) ^ rotl8(q, 3) ^ rotl8(q, 4)
            s[Int(p)] = x ^ 0x63
        } while p != 1
        s[0] = 0x63
        return s
    }()
    private static let inv: [UInt8] = {
        var i = [UInt8](repeating: 0, count: 256)
        for (k, v) in sbox.enumerated() { i[Int(v)] = UInt8(k) }
        return i
    }()

    private static func rotl8(_ x: UInt8, _ s: UInt8) -> UInt8 { (x << s) | (x >> (8 - s)) }

    private static func xtime(_ x: UInt8) -> UInt8 { (x << 1) ^ ((x & 0x80) != 0 ? 0x1B : 0) }
    private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var a = a, b = b, r: UInt8 = 0
        while b != 0 {
            if (b & 1) != 0 { r ^= a }
            a = xtime(a); b >>= 1
        }
        return r
    }

    init?(key: Data) {
        let k = [UInt8](key)
        guard [16, 24, 32].contains(k.count) else { return nil }
        let nk = k.count / 4
        rounds = nk + 6
        let total = 4 * (rounds + 1)
        var ek = [UInt32](repeating: 0, count: total)
        for i in 0..<nk {
            ek[i] = UInt32(k[4 * i]) << 24 | UInt32(k[4 * i + 1]) << 16 | UInt32(k[4 * i + 2]) << 8 | UInt32(k[4 * i + 3])
        }
        var rcon: UInt8 = 1
        func sub(_ x: UInt32) -> UInt32 {
            UInt32(Self.sbox[Int(x >> 24)]) << 24 | UInt32(Self.sbox[Int((x >> 16) & 0xFF)]) << 16
                | UInt32(Self.sbox[Int((x >> 8) & 0xFF)]) << 8 | UInt32(Self.sbox[Int(x & 0xFF)])
        }
        for i in nk..<total {
            var t = ek[i - 1]
            if i % nk == 0 {
                t = sub((t << 8) | (t >> 24)) ^ (UInt32(rcon) << 24)
                rcon = Self.xtime(rcon)
            } else if nk > 6 && i % nk == 4 {
                t = sub(t)
            }
            ek[i] = ek[i - nk] ^ t
        }
        w = ek
    }

    private func decryptBlock(_ b: [UInt8]) -> [UInt8] {
        var s = b
        func addRound(_ r: Int) {
            for c in 0..<4 {
                let k = w[r * 4 + c]
                s[c * 4] ^= UInt8(k >> 24); s[c * 4 + 1] ^= UInt8((k >> 16) & 0xFF)
                s[c * 4 + 2] ^= UInt8((k >> 8) & 0xFF); s[c * 4 + 3] ^= UInt8(k & 0xFF)
            }
        }
        func invShiftSub() {
            var t = s
            for c in 0..<4 {
                for r in 0..<4 {
                    // 逆行移位：第 r 行右移 r 位
                    t[((c + r) % 4) * 4 + r] = Self.inv[Int(s[c * 4 + r])]
                }
            }
            s = t
        }
        func invMix() {
            for c in 0..<4 {
                let a0 = s[c * 4], a1 = s[c * 4 + 1], a2 = s[c * 4 + 2], a3 = s[c * 4 + 3]
                s[c * 4] = Self.mul(a0, 14) ^ Self.mul(a1, 11) ^ Self.mul(a2, 13) ^ Self.mul(a3, 9)
                s[c * 4 + 1] = Self.mul(a0, 9) ^ Self.mul(a1, 14) ^ Self.mul(a2, 11) ^ Self.mul(a3, 13)
                s[c * 4 + 2] = Self.mul(a0, 13) ^ Self.mul(a1, 9) ^ Self.mul(a2, 14) ^ Self.mul(a3, 11)
                s[c * 4 + 3] = Self.mul(a0, 11) ^ Self.mul(a1, 13) ^ Self.mul(a2, 9) ^ Self.mul(a3, 14)
            }
        }
        addRound(rounds)
        var r = rounds - 1
        while r >= 1 {
            invShiftSub()
            addRound(r)
            invMix()
            r -= 1
        }
        invShiftSub()
        addRound(0)
        return s
    }

    private static func unpad(_ d: [UInt8]) -> [UInt8]? {
        guard let n = d.last, n >= 1, n <= 16, Int(n) <= d.count else { return nil }
        for x in d.suffix(Int(n)) where x != n { return nil }
        return Array(d.dropLast(Int(n)))
    }

    func decryptCBC(_ data: Data, iv: Data, padding: Bool = true) -> Data? {
        let d = [UInt8](data)
        guard d.count % 16 == 0 else { return nil }
        var prev = [UInt8](iv)
        var out = [UInt8]()
        out.reserveCapacity(d.count)
        var i = 0
        while i < d.count {
            let blk = Array(d[i..<i + 16])
            let p = decryptBlock(blk)
            for j in 0..<16 { out.append(p[j] ^ prev[j]) }
            prev = blk
            i += 16
        }
        if padding { guard let u = Self.unpad(out) else { return nil }; return Data(u) }
        return Data(out)
    }

    func decryptECB(_ data: Data) -> Data? {
        let d = [UInt8](data)
        guard d.count % 16 == 0 else { return nil }
        var out = [UInt8]()
        var i = 0
        while i < d.count {
            out += decryptBlock(Array(d[i..<i + 16]))
            i += 16
        }
        guard let u = Self.unpad(out) else { return nil }
        return Data(u)
    }
}
