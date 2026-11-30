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

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onCode = onCode
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {}
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var didScan = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureCamera()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    private func configureCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.setupSession() }
                    else { self?.onError?("Нет доступа к камере. Разрешите его в настройках iPhone.") }
                }
            }
        default:
            onError?("Нет доступа к камере. Разрешите его в настройках iPhone.")
        }
    }

    private func setupSession() {
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input) else {
            onError?("Не удалось запустить камеру.")
            return
        }
        session.beginConfiguration()
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            onError?("Сканер QR недоступен.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        session.commitConfiguration()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        previewLayer = layer
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !didScan,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = object.stringValue else { return }
        didScan = true
        session.stopRunning()
        onCode?(value)
    }

    deinit {
        if session.isRunning { session.stopRunning() }
    }
}
