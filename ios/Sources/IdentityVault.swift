import SwiftUI
import CryptoKit
import Security
import CoreImage
import CoreImage.CIFilterBuiltins

struct VEILIdentityPayload: Codable {
    let version: Int
    let identity: String
    let publicKey: String
    let fingerprint: String
}

final class IdentityVault {
    static let shared = IdentityVault()
    private let keyTag = "app.veil.ios.identity.signing-key"
    private let signingKey: Curve25519.Signing.PrivateKey

    private init() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keyTag,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let restored = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) {
            signingKey = restored
            return
        }

        let created = Curve25519.Signing.PrivateKey()
        signingKey = created
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keyTag,
            kSecValueData as String: created.rawRepresentation,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    var publicKeyData: Data { signingKey.publicKey.rawRepresentation }
    func sign(_ data: Data) -> Data? { try? signingKey.signature(for: data) }

    var fingerprint: String {
        let digest = SHA256.hash(data: publicKeyData)
        return digest.map { String(format: "%02X", $0) }.joined()
    }

    var payload: String {
        let value = VEILIdentityPayload(
            version: 1,
            identity: "VEIL-" + String(fingerprint.prefix(10)),
            publicKey: publicKeyData.base64EncodedString(),
            fingerprint: fingerprint
        )
        guard let data = try? JSONEncoder().encode(value) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

private enum VEILQRCode {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    static func image(for value: String) -> UIImage? {
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "Q"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage, scale: UIScreen.main.scale, orientation: .up)
    }
}

struct IdentityCardView: View {
    let onClose: () -> Void
    @State private var qrImage: UIImage?
    private let vault = IdentityVault.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 7) {
                    Text("ВАША ЛИЧНОСТЬ").font(.system(size: 10, weight: .bold)).tracking(2.2).foregroundStyle(.secondary)
                    Text("VEIL").font(.system(size: 28, weight: .black, design: .rounded)).tracking(5)
                    Text("Покажите этот код собеседнику для обмена публичными ключами")
                        .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if let image = qrImage {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 250)
                        .padding(18)
                        .background(.white, in: RoundedRectangle(cornerRadius: 22))
                } else {
                    ProgressView("Создаём QR-код").tint(.white)
                }
                VStack(spacing: 8) {
                    Text("ОТПЕЧАТОК КЛЮЧА").font(.system(size: 9, weight: .bold)).tracking(1.7).foregroundStyle(.secondary)
                    Text(vault.fingerprint).font(.system(size: 10, weight: .medium, design: .monospaced))
                        .multilineTextAlignment(.center).textSelection(.enabled)
                }
                ShareLink(item: vault.payload) {
                    Label("Поделиться кодом личности", systemImage: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 15)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.black)
                }
                Text("Приватный ключ остаётся на этом iPhone. В QR-коде находится только открытый ключ.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.035, green: 0.04, blue: 0.055).ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово", action: onClose).foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            if qrImage == nil { qrImage = VEILQRCode.image(for: vault.payload) }
        }
    }
}
