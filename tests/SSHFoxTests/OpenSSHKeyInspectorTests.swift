import XCTest
import CryptoKit
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// `OpenSSHKeyInspector` 的解析测试。
///
/// 这里的密钥都是**一次性生成的测试密钥**,没有部署到任何地方,泄漏了也没有影响。
///
/// 断言的写法值得说一句:除了类型识别,其余断言都不写死期望的字节,而是拿私钥解出来的
/// 参数去反推公钥,再和 `ssh-keygen` 自己生成的 `.pub` 比对。这样做的好处是,
/// 字段顺序读错(OpenSSH 的 RSA 是 n,e,d,iqmp,p,q,很容易记成 n,e,d,p,q,iqmp)
/// 这类最容易犯的错一定会被抓住,而硬编码 hex 只能证明"和我上次跑出来的一样"。
final class OpenSSHKeyInspectorTests: XCTestCase {

    // MARK: - 类型识别

    func testDetectsEd25519() throws {
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.ed25519), .openSSH(.ed25519))
    }

    func testDetectsRSA() throws {
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.rsa2048), .openSSH(.rsa))
    }

    func testDetectsECDSACurves() throws {
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.ec256), .openSSH(.ecdsa(.nistp256)))
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.ec384), .openSSH(.ecdsa(.nistp384)))
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.ec521), .openSSH(.ecdsa(.nistp521)))
    }

    func testDetectsLegacyPEM() throws {
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: Keys.rsaPEM), .pkcs1RSA)
    }

    /// 前后有空行/缩进是从聊天或邮件里复制粘贴的常态,不能因此认不出来。
    func testToleratesSurroundingWhitespace() throws {
        let padded = "\n\n  " + Keys.ed25519 + "  \n\n"
        XCTAssertEqual(try OpenSSHKeyInspector.format(of: padded), .openSSH(.ed25519))
    }

    // MARK: - 报错要能指导下一步

    /// 最常见的手滑:复制了 .pub。报错必须点破这件事,不能只说"解析失败"。
    func testPublicKeyIsReportedAsSuch() {
        XCTAssertThrowsError(try OpenSSHKeyInspector.format(of: Keys.ed25519Public)) { error in
            XCTAssertEqual(error as? OpenSSHKeyInspector.InspectError, .looksLikePublicKey)
        }
    }

    func testEncryptedKeyIsReportedAsSuch() {
        XCTAssertThrowsError(try OpenSSHKeyInspector.format(of: Keys.ed25519Encrypted)) { error in
            XCTAssertEqual(error as? OpenSSHKeyInspector.InspectError, .passphraseProtected)
        }
    }

    func testGarbageIsRejected() {
        XCTAssertThrowsError(try OpenSSHKeyInspector.format(of: "hello world")) { error in
            XCTAssertEqual(error as? OpenSSHKeyInspector.InspectError, .notAPrivateKey)
        }
    }

    // MARK: - RSA 参数

    /// 解出来的 e / n 必须和 ssh-keygen 生成的公钥一致。
    /// 字段顺序如果读错,这里就会挂。
    func testRSAParametersMatchPublicKey() throws {
        let params = try OpenSSHKeyInspector.rsaParameters(fromOpenSSH: Keys.rsa2048)
        var blob = try SSHBlob(base64: Keys.rsa2048Public)

        XCTAssertEqual(try blob.readString(), "ssh-rsa")
        XCTAssertEqual(try blob.readMPInt(), params.publicExponent)
        XCTAssertEqual(try blob.readMPInt(), params.modulus)
    }

    /// 2048 位密钥的 modulus 是 256 字节,两个素数各 128 字节。
    /// 这条挡的是"把某个字段读成了另一个字段"——长度对不上会立刻暴露。
    func testRSAParameterSizes() throws {
        let params = try OpenSSHKeyInspector.rsaParameters(fromOpenSSH: Keys.rsa2048)
        XCTAssertEqual(params.modulus.count, 256)
        XCTAssertEqual(params.prime1.count, 128)
        XCTAssertEqual(params.prime2.count, 128)
        XCTAssertEqual(params.publicExponent, Data([0x01, 0x00, 0x01]))
    }

    // MARK: - ECDSA 参数

    func testECDSAScalarsDerivePublicKeys() throws {
        try assertECDSARoundTrip(private: Keys.ec256, public: Keys.ec256Public, curve: .nistp256) {
            try P256.Signing.PrivateKey(rawRepresentation: $0).publicKey.x963Representation
        }
        try assertECDSARoundTrip(private: Keys.ec384, public: Keys.ec384Public, curve: .nistp384) {
            try P384.Signing.PrivateKey(rawRepresentation: $0).publicKey.x963Representation
        }
        try assertECDSARoundTrip(private: Keys.ec521, public: Keys.ec521Public, curve: .nistp521) {
            try P521.Signing.PrivateKey(rawRepresentation: $0).publicKey.x963Representation
        }
    }

    /// 标量必须是曲线的固定宽度。变长会让 CryptoKit 直接拒绝,
    /// 而这种情况只在 d 的高位字节恰好为 0 时出现(约 1/256),不测就会漏。
    func testECDSAScalarIsPaddedToCurveWidth() throws {
        XCTAssertEqual(try OpenSSHKeyInspector.ecdsaParameters(fromOpenSSH: Keys.ec256).scalar.count, 32)
        XCTAssertEqual(try OpenSSHKeyInspector.ecdsaParameters(fromOpenSSH: Keys.ec384).scalar.count, 48)
        XCTAssertEqual(try OpenSSHKeyInspector.ecdsaParameters(fromOpenSSH: Keys.ec521).scalar.count, 66)
    }

    // MARK: - Ed25519 参数

    func testEd25519SeedDerivesPublicKey() throws {
        let seed = try OpenSSHKeyInspector.ed25519Seed(fromOpenSSH: Keys.ed25519)
        XCTAssertEqual(seed.count, 32)

        let derived = try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation

        var blob = try SSHBlob(base64: Keys.ed25519PublicBase64)
        XCTAssertEqual(try blob.readString(), "ssh-ed25519")
        XCTAssertEqual(try blob.readBytes(), derived)
    }

    // MARK: - 辅助

    private func assertECDSARoundTrip(
        private privateKey: String,
        public publicKey: String,
        curve: OpenSSHKeyInspector.ECDSAParameters.Curve,
        derive: (Data) throws -> Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let params = try OpenSSHKeyInspector.ecdsaParameters(fromOpenSSH: privateKey)
        XCTAssertEqual(params.curve, curve, file: file, line: line)

        var blob = try SSHBlob(base64: publicKey)
        XCTAssertEqual(try blob.readString(), "ecdsa-sha2-\(curve.rawValue)", file: file, line: line)
        XCTAssertEqual(try blob.readString(), curve.rawValue, file: file, line: line)
        XCTAssertEqual(try blob.readBytes(), try derive(params.scalar), file: file, line: line)
    }

    /// `.pub` 文件里那段 base64 的最小读取器。只在测试里用。
    private struct SSHBlob {
        private let data: Data
        private var offset = 0

        init(base64: String) throws {
            guard let decoded = Data(base64Encoded: base64) else {
                throw NSError(domain: "SSHBlob", code: 1)
            }
            self.data = decoded
        }

        mutating func readBytes() throws -> Data {
            guard offset + 4 <= data.count else { throw NSError(domain: "SSHBlob", code: 2) }
            let length = data[offset..<offset + 4].reduce(Int(0)) { ($0 << 8) | Int($1) }
            offset += 4
            guard offset + length <= data.count else { throw NSError(domain: "SSHBlob", code: 3) }
            defer { offset += length }
            return Data(data[offset..<offset + length])
        }

        mutating func readString() throws -> String {
            String(decoding: try readBytes(), as: UTF8.self)
        }

        /// 和解析器一样剥掉 mpint 的符号位前导零,才能和它的输出直接比。
        mutating func readMPInt() throws -> Data {
            var bytes = try readBytes()
            while bytes.first == 0x00, bytes.count > 1 { bytes = bytes.dropFirst() }
            return Data(bytes)
        }
    }
}

/// 一次性测试密钥。生成方式:`ssh-keygen -t <type> -N "" -f <name>`。
private enum Keys {
    static let ed25519 = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
            QyNTUxOQAAACBM6U5flIP9TySM+jxrZxe3fvQ4IVnI9cCXMZqv/7yvDgAAAIg5Jz6ZOSc+
            mQAAAAtzc2gtZWQyNTUxOQAAACBM6U5flIP9TySM+jxrZxe3fvQ4IVnI9cCXMZqv/7yvDg
            AAAEBkrt1QUtJf1bZ/CzGjl2B+5LJUy49sAqDpZ+8QMZC59UzpTl+Ug/1PJIz6PGtnF7d+
            9DghWcj1wJcxmq//vK8OAAAABHRlc3QB
            -----END OPENSSH PRIVATE KEY-----
            """

    static let rsa2048 = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAABFwAAAAdzc2gtcn
            NhAAAAAwEAAQAAAQEAunbweQhfjlMzJDCDGgUNdxovPWm0ZlZgq1S7F6VY+y3+2lWN7VQS
            jo1jsdTkTUnrndsgYR9T/7q8/32l/gVds3/PIJ8hGeFSRqlmm21GHj/84mFgVel3ooL4db
            ufqt3UYd5So5fDqpRzy6mQJ96gzblilXK6upzp+D6l7y4ZECjuPifWk7Sr4VlQOisBeKTd
            eMPuqlCThhl8HWAnVnU62EnGPWa+sxcM9VfJB9EzP5Pal2X/ShDykscVoO/dNEJ8nLn2jt
            dI1F+McKPxYFsz9FvSDUNNz7T/jCUyoFzjb2tmbSDFK/y6v52B3imgubO3wsvHHi+ydhKb
            hne26n3sXQAAA8AVVLTSFVS00gAAAAdzc2gtcnNhAAABAQC6dvB5CF+OUzMkMIMaBQ13Gi
            89abRmVmCrVLsXpVj7Lf7aVY3tVBKOjWOx1ORNSeud2yBhH1P/urz/faX+BV2zf88gnyEZ
            4VJGqWabbUYeP/ziYWBV6Xeigvh1u5+q3dRh3lKjl8OqlHPLqZAn3qDNuWKVcrq6nOn4Pq
            XvLhkQKO4+J9aTtKvhWVA6KwF4pN14w+6qUJOGGXwdYCdWdTrYScY9Zr6zFwz1V8kH0TM/
            k9qXZf9KEPKSxxWg7900QnycufaO10jUX4xwo/FgWzP0W9INQ03PtP+MJTKgXONva2ZtIM
            Ur/Lq/nYHeKaC5s7fCy8ceL7J2EpuGd7bqfexdAAAAAwEAAQAAAQEAjReuwoaZd6JxEjM7
            IJcuJy9DC59OiBlYMIx+vVe6SuX079TI/goduIw4IbnLvsfuZ5YFnDgOYXU1ycWTsvDwhA
            B0BGUksOaUUS+hmn5HDmCww8OXF6r/gZLE2qFMIgiUyjFmKq+NuSd3r2Xw1Jpa5xAeDqOv
            s8FEMTmGacNh550mZ/atGuMBMli8yn0tKDZsC+jCqVnyWlYcoK6BB9QWlX49fRcy+RqkRl
            oA2mp7Zr/OkX6SSrW2I4wB5IWPpXpPi86Fshoyh9b4zsC1Qr7P7JFlRhP7BNRT5v4HXXT8
            CacmbbVwsKZj099Miqr1MyPzTAZmpE4wHz/F4NzT7fgTaQAAAIAr1B3ztG6LWylOb6i1kD
            tFiB2ZsqgMuSJbuHEBX+PFXxQHKzJKqy0fPn+a4k3CBA3sE9vgmaAKfG3FXw8mrZPVe0oo
            iwH1F8FSXXvOhqgj5hNAIg0HT5Y+6QBf8q6yEfbnqCrWBHEE6KP8XlWlvDXLg8ngg7Zc8u
            GX/NqKTh2+bgAAAIEA3i5tzwCnx3ub/V/rqCNlkC9XYeYS8sPspaMV2Od7pB75alU1pDAF
            05AyowIHAcerEm0blNhAkCt+f/h3q85/0o24Hlo5sx8eZ5Nw0M+dWVKuozh7QVp5nyXJQi
            sB7BgRrWsgSEahCG828/WS7ucpqgxuL7w4lax/uPWvtsauomcAAACBANbYw05SPexu8GzC
            13QmOHnYqgplf51JtwSimitMBSvAkWDwRcCnpkjYkspL0KrxJ+kQLHmypH1oAWjGJ93Ahl
            T+PVZ7tjSygru1c8e5eNctDXi3mPPEeiLrhEP80sv8EweAdYQPj1FAJM4DuXVcVit9IzZW
            aF8tiaYhzD1poqibAAAABHRlc3QBAgMEBQY=
            -----END OPENSSH PRIVATE KEY-----
            """

    static let ec256 = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS
            1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQRwpe93GL5ZrgNlWGePy8hb6S+BpyAF
            lIFLn6FjclY74oqOZQosOEGrA8vKub8uQtyE6cRHC5dNNqtP+iliaUMEAAAAoMR74MnEe+
            DJAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBHCl73cYvlmuA2VY
            Z4/LyFvpL4GnIAWUgUufoWNyVjviio5lCiw4QasDy8q5vy5C3ITpxEcLl002q0/6KWJpQw
            QAAAAgciOfHYnH7mu9rBXa6OOX2RAPQHXmbYrOfF7qW6cWg9gAAAAEdGVzdAECAwQ=
            -----END OPENSSH PRIVATE KEY-----
            """

    static let ec384 = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAiAAAABNlY2RzYS
            1zaGEyLW5pc3RwMzg0AAAACG5pc3RwMzg0AAAAYQQC7EafemETyiZr/C7rpao5KumVA7IU
            umcON21sRf7gr+UdPYOKYMosoumTDxYufxiz3tKBZV76//bkC9qMWd7TfSGeleAQ2pPtWl
            CujpUxHI8ljhiAaNyRWA4U+/m9DQ8AAADQGQZ7yhkGe8oAAAATZWNkc2Etc2hhMi1uaXN0
            cDM4NAAAAAhuaXN0cDM4NAAAAGEEAuxGn3phE8oma/wu66WqOSrplQOyFLpnDjdtbEX+4K
            /lHT2DimDKLKLpkw8WLn8Ys97SgWVe+v/25AvajFne030hnpXgENqT7VpQro6VMRyPJY4Y
            gGjckVgOFPv5vQ0PAAAAMGhcRUgcUuqK3pqU/wRJWzIMc/jo5+gNkMBEFFCp+6Erp6Vobj
            xg99YB9nL17OiyTgAAAAR0ZXN0AQIDBA==
            -----END OPENSSH PRIVATE KEY-----
            """

    static let ec521 = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAArAAAABNlY2RzYS
            1zaGEyLW5pc3RwNTIxAAAACG5pc3RwNTIxAAAAhQQBB4+B45daNNl/vrXhfHvFd2hJ0j1M
            j8cpNMVgfCgRahKfvs6sYwIx2FA6xA/JYZqSO2CQHBWoitfi5EysMxgkHYcAx+20rrI48z
            nV033f/LsqdTjXForOqz7ov9YqppQX57rFe92lTAm5Jlf0VA6KHLQNXzOzn6BVYIkzxOKf
            Dur4OTwAAAEIIf8AZiH/AGYAAAATZWNkc2Etc2hhMi1uaXN0cDUyMQAAAAhuaXN0cDUyMQ
            AAAIUEAQePgeOXWjTZf7614Xx7xXdoSdI9TI/HKTTFYHwoEWoSn77OrGMCMdhQOsQPyWGa
            kjtgkBwVqIrX4uRMrDMYJB2HAMfttK6yOPM51dN93/y7KnU41xaKzqs+6L/WKqaUF+e6xX
            vdpUwJuSZX9FQOihy0DV8zs5+gVWCJM8Tinw7q+Dk8AAAAQgHdMU8kvgzow9SyombnKTpk
            NSgOPPqHVNrzwTJ/h54iR1Zk6862ARgUEtHdRjI6tKz7BBXJ9Sp0z6VqFjYaGYIM6AAAAA
            R0ZXN0AQIDBAUG
            -----END OPENSSH PRIVATE KEY-----
            """

    static let ed25519Encrypted = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABAV2mokMi
            uLhDakk6HsWFhKAAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIGmO7sNZsJgsNehE
            +UfF8kPt8SmAUqj5SSNkAVOOyWP+AAAAkFKJa7TopdKfs9OwfjHAmRUtN0XXRgbu3IPhq6
            AawlBZqQlmDJOkimXs7ve1YfAgR1ol6Oy3suhCEoEGPq+juKvQrq2DYqQE9YHw0e+w8XoM
            BrNWKmDqPZF+eb7YQlf17zCRGysH/rTcZ7+0BMwZlTJIYtECU0D6IF1IgHetHpyA66mN8M
            Wk3PKfwIMNOgttTw==
            -----END OPENSSH PRIVATE KEY-----
            """

    static let rsaPEM = """
            -----BEGIN RSA PRIVATE KEY-----
            MIIEpQIBAAKCAQEAunbweQhfjlMzJDCDGgUNdxovPWm0ZlZgq1S7F6VY+y3+2lWN
            7VQSjo1jsdTkTUnrndsgYR9T/7q8/32l/gVds3/PIJ8hGeFSRqlmm21GHj/84mFg
            Vel3ooL4dbufqt3UYd5So5fDqpRzy6mQJ96gzblilXK6upzp+D6l7y4ZECjuPifW
            k7Sr4VlQOisBeKTdeMPuqlCThhl8HWAnVnU62EnGPWa+sxcM9VfJB9EzP5Pal2X/
            ShDykscVoO/dNEJ8nLn2jtdI1F+McKPxYFsz9FvSDUNNz7T/jCUyoFzjb2tmbSDF
            K/y6v52B3imgubO3wsvHHi+ydhKbhne26n3sXQIDAQABAoIBAQCNF67Chpl3onES
            Mzsgly4nL0MLn06IGVgwjH69V7pK5fTv1Mj+Ch24jDghucu+x+5nlgWcOA5hdTXJ
            xZOy8PCEAHQEZSSw5pRRL6GafkcOYLDDw5cXqv+BksTaoUwiCJTKMWYqr425J3ev
            ZfDUmlrnEB4Oo6+zwUQxOYZpw2HnnSZn9q0a4wEyWLzKfS0oNmwL6MKpWfJaVhyg
            roEH1BaVfj19FzL5GqRGWgDaantmv86RfpJKtbYjjAHkhY+lek+LzoWyGjKH1vjO
            wLVCvs/skWVGE/sE1FPm/gdddPwJpyZttXCwpmPT30yKqvUzI/NMBmakTjAfP8Xg
            3NPt+BNpAoGBAN4ubc8Ap8d7m/1f66gjZZAvV2HmEvLD7KWjFdjne6Qe+WpVNaQw
            BdOQMqMCBwHHqxJtG5TYQJArfn/4d6vOf9KNuB5aObMfHmeTcNDPnVlSrqM4e0Fa
            eZ8lyUIrAewYEa1rIEhGoQhvNvP1ku7nKaoMbi+8OJWsf7j1r7bGrqJnAoGBANbY
            w05SPexu8GzC13QmOHnYqgplf51JtwSimitMBSvAkWDwRcCnpkjYkspL0KrxJ+kQ
            LHmypH1oAWjGJ93AhlT+PVZ7tjSygru1c8e5eNctDXi3mPPEeiLrhEP80sv8EweA
            dYQPj1FAJM4DuXVcVit9IzZWaF8tiaYhzD1poqibAoGBAN4X3S5qQkzW1BRQGPoH
            ABRELn4vBUvk656bSlB6/I4PZFSVfrx0QK692tA1S5nM5MXTiRmdndQ/lgEH92An
            WIC5p423tSvHdJYmvUQN9QT/8JA5+oNWlHKwy+C3qwE9AhavGiMFbx1GRtFQ7qKf
            MnfIWzCeXpXHTBkwhogXTSQLAoGBAMySm+2Ay+vMeuvk3wh+uDn1P3wkx026eiVU
            ut3NRgMyGnumbZSTTfeBGMy9QhTzCaCXQPIkUxICLY1ZWW6COqbFaxxlMcqdy3P2
            xCcCCPlCsdgnYeGDTRThExE1tHZ9MJVtEPjNZBbmr+TmkPoaEQbZ4eSEhF9UWgQx
            nGtBoZtPAoGAK9Qd87Rui1spTm+otZA7RYgdmbKoDLkiW7hxAV/jxV8UBysySqst
            Hz5/muJNwgQN7BPb4JmgCnxtxV8PJq2T1XtKKIsB9RfBUl17zoaoI+YTQCINB0+W
            PukAX/KushH256gq1gRxBOij/F5Vpbw1y4PJ4IO2XPLhl/zaik4dvm4=
            -----END RSA PRIVATE KEY-----
            """

    static let ed25519Public = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEzpTl+Ug/1PJIz6PGtnF7d+9DghWcj1wJcxmq//vK8O test"
    static let ed25519PublicBase64 = "AAAAC3NzaC1lZDI1NTE5AAAAIEzpTl+Ug/1PJIz6PGtnF7d+9DghWcj1wJcxmq//vK8O"
    static let rsa2048Public = "AAAAB3NzaC1yc2EAAAADAQABAAABAQC6dvB5CF+OUzMkMIMaBQ13Gi89abRmVmCrVLsXpVj7Lf7aVY3tVBKOjWOx1ORNSeud2yBhH1P/urz/faX+BV2zf88gnyEZ4VJGqWabbUYeP/ziYWBV6Xeigvh1u5+q3dRh3lKjl8OqlHPLqZAn3qDNuWKVcrq6nOn4PqXvLhkQKO4+J9aTtKvhWVA6KwF4pN14w+6qUJOGGXwdYCdWdTrYScY9Zr6zFwz1V8kH0TM/k9qXZf9KEPKSxxWg7900QnycufaO10jUX4xwo/FgWzP0W9INQ03PtP+MJTKgXONva2ZtIMUr/Lq/nYHeKaC5s7fCy8ceL7J2EpuGd7bqfexd"
    static let ec256Public = "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBHCl73cYvlmuA2VYZ4/LyFvpL4GnIAWUgUufoWNyVjviio5lCiw4QasDy8q5vy5C3ITpxEcLl002q0/6KWJpQwQ="
    static let ec384Public = "AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBALsRp96YRPKJmv8Luulqjkq6ZUDshS6Zw43bWxF/uCv5R09g4pgyiyi6ZMPFi5/GLPe0oFlXvr/9uQL2oxZ3tN9IZ6V4BDak+1aUK6OlTEcjyWOGIBo3JFYDhT7+b0NDw=="
    static let ec521Public = "AAAAE2VjZHNhLXNoYTItbmlzdHA1MjEAAAAIbmlzdHA1MjEAAACFBAEHj4Hjl1o02X++teF8e8V3aEnSPUyPxyk0xWB8KBFqEp++zqxjAjHYUDrED8lhmpI7YJAcFaiK1+LkTKwzGCQdhwDH7bSusjjzOdXTfd/8uyp1ONcWis6rPui/1iqmlBfnusV73aVMCbkmV/RUDooctA1fM7OfoFVgiTPE4p8O6vg5PA=="
}
