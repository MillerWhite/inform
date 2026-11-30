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

import AVFoundation

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onCode = onCode
        controller.onError = onError
        return controller
    }

    func updateUIViewController(_ controller: QRScannerController, context: Context) {
        controller.onCode = onCode
        controller.onError = onError
    }

    static func dismantleUIViewController(_ controller: QRScannerController, coordinator: ()) {
        controller.stopCamera()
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

            VStack(spacing: 0) {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.42), in: Circle())
                    }
                    Spacer()
                    Text("СКАНИРОВАНИЕ")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1.4)
                        .foregroundStyle(.white)
                    Spacer()
                    Color.clear.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)

                Spacer()

                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(.white.opacity(0.88), lineWidth: 1.5)
                    .frame(width: 258, height: 258)
                    .overlay(alignment: .bottom) {
                        Text("Наведите камеру на QR-код VEIL")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.black.opacity(0.72), in: Capsule())
                            .offset(y: 46)
                    }

                Spacer()

                Text("Сканирование происходит только на этом iPhone")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.bottom, 28)
            }
        }
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "app.veil.qr.capture-session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var isVisible = false
    private var didFinish = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        view.layer.insertSublayer(layer, at: 0)
        previewLayer = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        requestPermissionAndConfigure()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isVisible = false
        stopCamera()
    }

    func stopCamera() {
        isVisible = false
        sessionQueue.async { [weak self] in
            guard let self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
        }
    }

    private func requestPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                DispatchQueue.main.async {
                    guard self.isVisible, !self.didFinish else { return }
                    if granted {
                        self.configureAndStart()
                    } else {
                        self.onError?("Разрешите VEIL доступ к камере в настройках iPhone.")
                    }
                }
            }
        case .denied, .restricted:
            onError?("Разрешите VEIL доступ к камере в настройках iPhone.")
        @unknown default:
            onError?("Не удалось проверить разрешение камеры.")
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                self.captureSession.beginConfiguration()
                self.captureSession.sessionPreset = .high

                guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                    self.captureSession.commitConfiguration()
                    DispatchQueue.main.async { self.onError?("Камера iPhone недоступна.") }
                    return
                }

                do {
                    let input = try AVCaptureDeviceInput(device: camera)
                    guard self.captureSession.canAddInput(input) else {
                        self.captureSession.commitConfiguration()
                        DispatchQueue.main.async { self.onError?("Не удалось подключить камеру.") }
                        return
                    }
                    self.captureSession.addInput(input)

                    let output = AVCaptureMetadataOutput()
                    guard self.captureSession.canAddOutput(output) else {
                        self.captureSession.commitConfiguration()
                        DispatchQueue.main.async { self.onError?("Не удалось запустить распознавание QR.") }
                        return
                    }
                    self.captureSession.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    guard output.availableMetadataObjectTypes.contains(.qr) else {
                        self.captureSession.commitConfiguration()
                        DispatchQueue.main.async { self.onError?("Камера не поддерживает распознавание QR.") }
                        return
                    }
                    output.metadataObjectTypes = [.qr]
                    self.captureSession.commitConfiguration()
                    self.isConfigured = true
                } catch {
                    self.captureSession.commitConfiguration()
                    DispatchQueue.main.async { self.onError?("Ошибка настройки камеры: " + error.localizedDescription) }
                    return
                }
            }

            guard self.isVisible, !self.didFinish, !self.captureSession.isRunning else { return }
            self.captureSession.startRunning()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !didFinish,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              object.type == .qr,
              let value = object.stringValue else { return }

        didFinish = true
        stopCamera()
        onCode?(value)
    }
}
