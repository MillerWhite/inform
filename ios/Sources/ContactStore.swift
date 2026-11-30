import SwiftUI
import AVFoundation
import CryptoKit
import MultipeerConnectivity

struct VEILContact: Codable, Identifiable, Equatable {
    let fingerprint: String
    let publicKey: String
    var alias: String
    var id: String { fingerprint }
    var shortID: String { "VEIL-" + String(fingerprint.prefix(10)) }
}

@MainActor
final class ContactStore: ObservableObject {
    static let shared = ContactStore()
    @Published private(set) var contacts: [VEILContact] = []
    private let storageKey = "veil.trustedContacts"

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([VEILContact].self, from: data) {
            contacts = saved
        }
    }

    func validatePayload(_ raw: String) throws -> VEILContact {
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(VEILIdentityPayload.self, from: data),
              payload.version == 1,
              let key = Data(base64Encoded: payload.publicKey),
              key.count == 32 else {
            throw ContactError.invalidCode
        }
        let calculated = SHA256.hash(data: key).map { String(format: "%02X", $0) }.joined()
        guard calculated == payload.fingerprint,
              payload.identity == "VEIL-" + String(calculated.prefix(10)) else {
            throw ContactError.invalidFingerprint
        }
        if let existing = contacts.first(where: { $0.fingerprint == calculated }) {
            return existing
        }
        let contact = VEILContact(fingerprint: calculated, publicKey: payload.publicKey, alias: payload.identity)
        return contact
    }

    func add(_ contact: VEILContact) {
        guard !contacts.contains(where: { $0.id == contact.id }) else { return }
        contacts.append(contact)
        persist()
    }

    func rename(_ contact: VEILContact, to name: String) {
        guard let index = contacts.firstIndex(where: { $0.id == contact.id }) else { return }
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        contacts[index].alias = cleaned.isEmpty ? contact.shortID : String(cleaned.prefix(40))
        persist()
    }

    func remove(_ contact: VEILContact) {
        contacts.removeAll { $0.id == contact.id }
        persist()
    }

    func publicKeyData(for fingerprint: String) -> Data? { contacts.first(where: { $0.fingerprint == fingerprint }).flatMap { Data(base64Encoded: $0.publicKey) } }

    func trustedFingerprint(for peer: MCPeerID, publicKey: String?) -> String? {
        guard let publicKey, let key = Data(base64Encoded: publicKey), key.count == 32 else { return nil }
        let fingerprint = SHA256.hash(data: key).map { String(format: "%02X", $0) }.joined()
        guard contacts.contains(where: { $0.fingerprint == fingerprint }),
              peer.displayName == "VEIL-" + String(fingerprint.prefix(10)) else { return nil }
        return fingerprint
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(contacts) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    enum ContactError: LocalizedError {
        case invalidCode
        case invalidFingerprint
        var errorDescription: String? {
            switch self {
            case .invalidCode: return "QR-код не распознан как карточка VEIL."
            case .invalidFingerprint: return "Отпечаток ключа не совпадает. Не добавляйте этот контакт."
            }
        }
    }
}

import VisionKit

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRDataScannerController {
        let controller = QRDataScannerController()
        controller.onCode = onCode
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ controller: QRDataScannerController, context: Context) {
        controller.onCode = onCode
        controller.onError = onError
    }

    static func dismantleUIViewController(_ controller: QRDataScannerController, coordinator: ()) {
        controller.stopScanning()
    }
}

struct QRScannerScreen: View {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            QRScannerView(onCode: onCode, onError: onError)
                .ignoresSafeArea()
            VStack {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    Spacer()
                    Text("СКАНИРОВАНИЕ QR")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(1.5)
                        .foregroundStyle(.white.opacity(0.9))
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                Spacer()
                RoundedRectangle(cornerRadius: 28)
                    .stroke(.white.opacity(0.85), lineWidth: 2)
                    .frame(width: 260, height: 260)
                    .overlay(alignment: .bottom) {
                        Text("Наведите камеру на QR-код VEIL")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .fixedSize()
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.black.opacity(0.7), in: Capsule())
                            .offset(y: 48)
                    }
                Spacer()
                Text("Код обрабатывается только на этом устройстве")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.bottom, 30)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }
}

final class QRDataScannerController: UIViewController, DataScannerViewControllerDelegate {
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?
    private var scanner: DataScannerViewController?
    private var didFinish = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        startScanner()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startScanner()
    }

    func stopScanning() {
        guard let scanner, scanner.isScanning else { return }
        scanner.stopScanning()
    }

    private func startScanner() {
        guard scanner == nil, !didFinish else { return }
        guard DataScannerViewController.isSupported,
              DataScannerViewController.isAvailable else {
            onError?("Сканер недоступен на этом устройстве. Проверьте камеру и разрешения.")
            return
        }

        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: false,
            isHighlightingEnabled: false
        )
        scanner.delegate = self
        self.scanner = scanner
        addChild(scanner)
        scanner.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scanner.view)
        NSLayoutConstraint.activate([
            scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scanner.view.topAnchor.constraint(equalTo: view.topAnchor),
            scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        scanner.didMove(toParent: self)

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            beginScanning(scanner)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self, weak scanner] granted in
                DispatchQueue.main.async {
                    guard let self, let scanner, !self.didFinish else { return }
                    if granted { self.beginScanning(scanner) }
                    else { self.onError?("Разрешите VEIL доступ к камере в настройках iPhone.") }
                }
            }
        case .denied, .restricted:
            onError?("Разрешите VEIL доступ к камере в настройках iPhone.")
        @unknown default:
            onError?("Не удалось проверить разрешение камеры.")
        }
    }

    private func beginScanning(_ scanner: DataScannerViewController) {
        guard !didFinish, scanner.isViewLoaded, view.window != nil else { return }
        do { try scanner.startScanning() }
        catch { onError?("Не удалось запустить камеру: " + error.localizedDescription) }
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        guard !didFinish else { return }
        for item in addedItems {
            if case let .barcode(barcode) = item, let payload = barcode.payloadStringValue {
                didFinish = true
                dataScanner.stopScanning()
                onCode?(payload)
                return
            }
        }
    }
}
