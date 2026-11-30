import SwiftUI
import UIKit
import QuickLook
import PhotosUI
import CoreTransferable
import CryptoKit
import MultipeerConnectivity
import UniformTypeIdentifiers

@main
struct VeilApp: App {
    @StateObject private var chat = NearbyChat()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(chat).preferredColorScheme(.dark) }
    }
}

struct PickedMediaFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let source = received.file
            let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, (values.fileSize ?? 0) <= 100 * 1024 * 1024 else {
                throw NSError(domain: "VEIL.MediaImport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Файл должен быть обычным и не больше 100 МБ"])
            }
            let ext = source.pathExtension
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(ext)
            try FileManager.default.copyItem(at: source, to: destination)
            return PickedMediaFile(url: destination)
        }
    }
}

struct VeilMessage: Identifiable, Codable {
    let id: UUID
    let sender: String
    let text: String
    let date: Date
    let isLocal: Bool
    var attachmentName: String? = nil
    var attachmentLocalURL: String? = nil
}

final class NearbyChat: NSObject, ObservableObject {
    private let service = "veil-chat"
    private let peerID: MCPeerID
    private var session: MCSession!
    private var advertiser: MCNearbyServiceAdvertiser!
    private var browser: MCNearbyServiceBrowser!
    @Published var peers: [MCPeerID] = []
    @Published var messages: [VeilMessage] = []
    @Published var connectedName: String?
    @Published var isScanning = false
    @Published var status = "Готов к поиску устройств поблизости"
    @Published var identity: String
    @Published var incomingName: String?
    private var pendingInvitation: ((Bool, MCSession?) -> Void)?
    private var peerFingerprints: [MCPeerID: String] = [:]
    private var pendingChallenges: [MCPeerID: Data] = [:]
    private var authenticatedPeers = Set<MCPeerID>()

    override init() {
        let defaults = UserDefaults.standard
        let savedIdentity = "VEIL-" + String(IdentityVault.shared.fingerprint.prefix(10))
        defaults.set(savedIdentity, forKey: "veil.identity")
        peerID = MCPeerID(displayName: savedIdentity)
        identity = savedIdentity
        if let saved = defaults.data(forKey: "veil.messages"),
           let decoded = try? JSONDecoder().decode([VeilMessage].self, from: saved) {
            messages = decoded
        }
        super.init()
        session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        let publicKey = IdentityVault.shared.publicKeyData.base64EncodedString()
        advertiser = MCNearbyServiceAdvertiser(peer: peerID, discoveryInfo: ["pk": publicKey], serviceType: service)
        browser = MCNearbyServiceBrowser(peer: peerID, serviceType: service)
        advertiser.delegate = self
        browser.delegate = self
    }

    func start() {
        guard !isScanning else { return }
        isScanning = true
        status = "Ищем VEIL поблизости…"
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
    }

    func stop() {
        isScanning = false
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        status = "Поиск остановлен"
    }

    func connect(_ peer: MCPeerID) {
        guard peerFingerprints[peer] != nil else {
            status = "Контакт не подтверждён. Сначала добавьте его QR-код."
            return
        }
        status = "Подключаемся к подтверждённому контакту…"
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 20)
    }

    func respondToInvitation(_ accept: Bool) {
        pendingInvitation?(accept, accept ? session : nil)
        pendingInvitation = nil
        incomingName = nil
    }

    func disconnect() {
        session.disconnect()
        connectedName = nil
        status = "Соединение завершено"
    }

    func sendFile(_ url: URL) {
        guard let peer = session.connectedPeers.first,
              authenticatedPeers.contains(peer) else {
            status = "Сначала подключитесь к подтверждённому контакту"
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let originalName = url.lastPathComponent
        let safeName = originalName.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else {
                status = "Можно отправлять только отдельные файлы"
                return
            }
            guard (values.fileSize ?? 0) <= 100 * 1024 * 1024 else {
                status = "Максимальный размер файла — 100 МБ"
                return
            }
            let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VEILAttachments", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let localCopy = directory.appendingPathComponent(UUID().uuidString + "_" + safeName)
            try FileManager.default.copyItem(at: url, to: localCopy)
            let resourceName = UUID().uuidString + "__" + safeName
            status = "Отправляем файл…"
            session.sendResource(at: localCopy, withName: resourceName, toPeer: peer) { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let error {
                        self.status = "Не удалось отправить файл: " + error.localizedDescription
                        try? FileManager.default.removeItem(at: localCopy)
                    } else {
                        self.messages.append(VeilMessage(id: UUID(), sender: "Вы", text: "Файл: " + originalName, date: Date(), isLocal: true, attachmentName: originalName, attachmentLocalURL: localCopy.path))
                        self.persistMessages()
                        self.status = "Файл отправлен"
                    }
                }
            }
        } catch {
            status = "Не удалось подготовить файл: " + error.localizedDescription
        }
    }

    func send(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !session.connectedPeers.isEmpty,
              session.connectedPeers.allSatisfy({ authenticatedPeers.contains($0) }) else {
            status = "Ожидаем подтверждения личности собеседника"
            return
        }
        let packet = WirePacket(type: "message", text: value, date: Date())
        for peer in session.connectedPeers { sendPacket(packet, to: peer) }
        messages.append(VeilMessage(id: UUID(), sender: "Вы", text: value, date: Date(), isLocal: true))
        persistMessages()
    }

    private struct WirePacket: Codable { let type: String; var text: String? = nil; var date: Date? = nil; var challenge: String? = nil; var signature: String? = nil }

    private func sendPacket(_ packet: WirePacket, to peer: MCPeerID) {
        guard let data = try? JSONEncoder().encode(packet) else { return }
        do { try session.send(data, toPeers: [peer], with: .reliable) }
        catch { updateStatus("Ошибка защищённого канала") }
    }

    private func persistMessages() {
        if messages.count > 2000 { messages.removeFirst(messages.count - 2000) }
        guard let data = try? JSONEncoder().encode(messages) else { return }
        UserDefaults.standard.set(data, forKey: "veil.messages")
    }

    private func updateStatus(_ value: String) {
        DispatchQueue.main.async { self.status = value }
    }
}

extension NearbyChat: MCNearbyServiceAdvertiserDelegate, MCNearbyServiceBrowserDelegate, MCSessionDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            guard self.peerFingerprints[peerID] != nil else {
                invitationHandler(false, nil)
                return
            }
            self.pendingInvitation = invitationHandler
            self.incomingName = peerID.displayName
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String : String]?) {
        DispatchQueue.main.async {
            guard let fingerprint = ContactStore.shared.trustedFingerprint(for: peerID, publicKey: info?["pk"]) else {
                self.peers.removeAll { $0 == peerID }
                self.peerFingerprints.removeValue(forKey: peerID)
                return
            }
            self.peerFingerprints[peerID] = fingerprint
            if !self.peers.contains(peerID) && !self.session.connectedPeers.contains(peerID) {
                self.peers.append(peerID)
                self.peers.sort { $0.displayName < $1.displayName }
            }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        DispatchQueue.main.async {
            self.peers.removeAll { $0 == peerID }
            self.peerFingerprints.removeValue(forKey: peerID)
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        updateStatus("Поиск недоступен: \(error.localizedDescription)")
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        updateStatus("Обнаружение недоступно: \(error.localizedDescription)")
    }

    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            switch state {
            case .connected:
                guard self.peerFingerprints[peerID] != nil else {
                    self.session.disconnect()
                    self.status = "Отклонено: контакт не подтверждён"
                    return
                }
                self.connectedName = peerID.displayName
                self.status = "Проверяем криптографическую личность…"
                self.peers.removeAll { $0 == peerID }
                let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
                self.pendingChallenges[peerID] = challenge
                self.sendPacket(WirePacket(type: "challenge", challenge: challenge.base64EncodedString()), to: peerID)
            case .connecting:
                self.status = "Устанавливаем соединение…"
            case .notConnected:
                self.connectedName = nil
                self.authenticatedPeers.remove(peerID)
                self.pendingChallenges.removeValue(forKey: peerID)
                self.status = "Устройство отключено"
            @unknown default: self.status = "Состояние соединения изменилось"
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        guard let packet = try? JSONDecoder().decode(WirePacket.self, from: data) else { return }
        switch packet.type {
        case "challenge":
            guard let encoded = packet.challenge, let challenge = Data(base64Encoded: encoded), challenge.count == 32,
                  let signature = IdentityVault.shared.sign(challenge) else { return }
            sendPacket(WirePacket(type: "proof", signature: signature.base64EncodedString()), to: peerID)
        case "proof":
            guard let encoded = packet.signature, let signature = Data(base64Encoded: encoded) else {
                DispatchQueue.main.async {
                    self.status = "Проверка личности не пройдена"
                    session.disconnect()
                }
                return
            }
            DispatchQueue.main.async {
                guard let fingerprint = self.peerFingerprints[peerID],
                      let challenge = self.pendingChallenges.removeValue(forKey: peerID),
                      let keyData = ContactStore.shared.publicKeyData(for: fingerprint),
                      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
                      publicKey.isValidSignature(signature, for: challenge) else {
                    self.status = "Проверка личности не пройдена"
                    session.disconnect()
                    return
                }
                self.authenticatedPeers.insert(peerID)
                self.status = "Личность собеседника подтверждена · канал зашифрован"
            }
        case "message":
            guard let text = packet.text, let date = packet.date else { return }
            DispatchQueue.main.async {
                guard self.authenticatedPeers.contains(peerID) else { return }
                self.messages.append(VeilMessage(id: UUID(), sender: peerID.displayName, text: text, date: date, isLocal: false))
                self.persistMessages()
            }
        default:
            return
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {
        guard let localURL, error == nil else {
            updateStatus("Ошибка получения файла")
            return
        }
        let parts = resourceName.components(separatedBy: "__")
        let displayName = parts.count > 1 ? parts.dropFirst().joined(separator: "__") : resourceName
        DispatchQueue.main.async {
            guard self.authenticatedPeers.contains(peerID) else {
                self.updateStatus("Файл от неподтверждённого устройства отклонён")
                return
            }
            do {
                let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("VEILAttachments", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let destination = directory.appendingPathComponent(UUID().uuidString + "_" + displayName)
                try FileManager.default.copyItem(at: localURL, to: destination)
                self.messages.append(VeilMessage(id: UUID(), sender: peerID.displayName, text: "Файл: " + displayName, date: Date(), isLocal: false, attachmentName: displayName, attachmentLocalURL: destination.path))
                self.persistMessages()
                self.status = "Файл получен"
            } catch {
                self.status = "Не удалось сохранить файл: " + error.localizedDescription
            }
        }
    }}

struct ContentView: View {
    @EnvironmentObject private var chat: NearbyChat
    @StateObject private var contacts = ContactStore.shared
    @State private var draft = ""
    @State private var activeQRFlow: QRFlow?
    @State private var pendingContact: VEILContact?
    @State private var scanMessage: String?
    @State private var showFilePicker = false
    @State private var selectedMedia: PhotosPickerItem?
    @State private var previewURL: URL?
    @State private var selectedTab: MainTab = .nearby

    private enum QRFlow: String, Identifiable {
        case identity, scanner
        var id: String { rawValue }
    }
    private enum MainTab: String, CaseIterable {
        case nearby = "Рядом", contacts = "Контакты", settings = "Профиль"
        var symbol: String {
            switch self {
            case .nearby: return "dot.radiowaves.left.and.right"
            case .contacts: return "person.2"
            case .settings: return "person.crop.circle"
            }
        }
    }

    private let backgroundColor = Color(red: 0.035, green: 0.043, blue: 0.060)
    private let accent = Color(red: 0.20, green: 0.58, blue: 0.98)

    var body: some View {
        ZStack {
            appBackground.ignoresSafeArea()

            if let flow = activeQRFlow {
                Group {
                    switch flow {
                    case .identity:
                        IdentityCardView(onClose: { activeQRFlow = nil })
                    case .scanner:
                        QRScannerScreen(
                            onCode: { code in
                                activeQRFlow = nil
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    do { pendingContact = try contacts.validatePayload(code) }
                                    catch { scanMessage = error.localizedDescription }
                                }
                            },
                            onError: { message in
                                activeQRFlow = nil
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    scanMessage = message
                                }
                            },
                            onClose: { activeQRFlow = nil }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .transition(.opacity)
            } else if chat.connectedName != nil {
                conversation
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                VStack(spacing: 0) {
                    topBar
                    Group {
                        switch selectedTab {
                        case .nearby: nearbyScreen
                        case .contacts: contactsScreen
                        case .settings: profileScreen
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    bottomBar
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .tint(accent)
        .onAppear { chat.start() }
        .onChange(of: selectedMedia) { _, item in
            guard let item else { return }
            Task {
                do {
                    guard let imported = try await item.loadTransferable(type: PickedMediaFile.self) else {
                        await MainActor.run { chat.status = "Не удалось импортировать медиа" }
                        return
                    }
                    chat.sendFile(imported.url)
                    try? FileManager.default.removeItem(at: imported.url)
                    await MainActor.run { selectedMedia = nil }
                } catch {
                    await MainActor.run {
                        chat.status = "Ошибка импорта: " + error.localizedDescription
                        selectedMedia = nil
                    }
                }
            }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { chat.sendFile(url) }
            case .failure(let error):
                chat.status = "Не удалось выбрать файл: " + error.localizedDescription
            }
        }
        .quickLookPreview($previewURL)
        .alert("VEIL", isPresented: Binding(
            get: { pendingContact != nil || scanMessage != nil || chat.incomingName != nil },
            set: { if !$0 { pendingContact = nil; scanMessage = nil; if chat.incomingName != nil { chat.respondToInvitation(false) } } }
        )) {
            if chat.incomingName != nil {
                Button("Принять") { chat.respondToInvitation(true) }
                Button("Отклонить", role: .cancel) { chat.respondToInvitation(false) }
            } else if pendingContact != nil {
                Button("Добавить контакт") {
                    if let contact = pendingContact { contacts.add(contact) }
                    pendingContact = nil
                }
                Button("Отмена", role: .cancel) { pendingContact = nil }
            } else {
                Button("ОК", role: .cancel) { scanMessage = nil }
            }
        } message: {
            if let name = chat.incomingName {
                Text(name + " хочет подключиться к VEIL.")
            } else if let contact = pendingContact {
                Text("Добавить контакт " + contact.shortID + "? Отпечаток: " + contact.fingerprint)
            } else {
                Text(scanMessage ?? "Неизвестная ошибка.")
            }
        }
        .animation(.easeInOut(duration: 0.22), value: selectedTab)
    }

    private var appBackground: some View {
        ZStack {
            backgroundColor
            LinearGradient(colors: [accent.opacity(0.10), .clear, .black.opacity(0.20)], startPoint: .topTrailing, endPoint: .bottomLeading)
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(accent.opacity(0.16))
                Image(systemName: "eye").font(.system(size: 19, weight: .semibold)).foregroundStyle(accent)
            }
            .frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text("VEIL").font(.system(size: 21, weight: .bold, design: .rounded)).tracking(2.4)
                Text(chat.isScanning ? "ПОИСК УСТРОЙСТВ" : "ПРИВАТНЫЙ МЕССЕНДЖЕР")
                    .font(.system(size: 9, weight: .semibold)).tracking(1.0).foregroundStyle(.white.opacity(0.48))
            }
            Spacer()
            Button { activeQRFlow = .identity } label: {
                Image(systemName: "qrcode").font(.system(size: 19, weight: .medium))
                    .foregroundStyle(accent).frame(width: 42, height: 42)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Мой QR-код")
        }
        .padding(.horizontal, 20)
        .padding(.top, 7)
        .padding(.bottom, 12)
    }

    private var nearbyScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Связь рядом").font(.system(size: 31, weight: .bold, design: .rounded)).tracking(-0.9)
                    Spacer()
                    Circle().fill(chat.isScanning ? Color.green : .white.opacity(0.24)).frame(width: 8, height: 8)
                }
                Text("Находите знакомых и подключайтесь напрямую.")
                    .font(.system(size: 14)).foregroundStyle(.white.opacity(0.56)).padding(.top, 5)

                HStack(spacing: 12) {
                    Button { activeQRFlow = .scanner } label: {
                        Label("Сканировать QR", systemImage: "qrcode.viewfinder")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity).frame(height: 48)
                            .background(accent, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }.buttonStyle(.plain)
                    Button { activeQRFlow = .identity } label: {
                        Image(systemName: "qrcode").font(.system(size: 18, weight: .semibold))
                            .frame(width: 50, height: 48)
                            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }.buttonStyle(.plain)
                }.padding(.top, 24)

                HStack {
                    Text("ПОБЛИЗОСТИ").font(.system(size: 11, weight: .bold)).tracking(1.1).foregroundStyle(.white.opacity(0.46))
                    Spacer()
                    Text("\(chat.peers.count)").font(.system(size: 12, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.45))
                }.padding(.top, 30).padding(.bottom, 8)

                if chat.peers.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 12) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.system(size: 22)).foregroundStyle(accent).frame(width: 42, height: 42)
                                .background(accent.opacity(0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 3) {
                                Text(chat.isScanning ? "Ищем устройства…" : "Пока никого нет")
                                    .font(.system(size: 15, weight: .semibold))
                                Text(chat.status).font(.system(size: 12)).foregroundStyle(.white.opacity(0.48))
                            }
                            Spacer()
                        }
                        Button {
                            chat.isScanning ? chat.stop() : chat.start()
                        } label: {
                            Text(chat.isScanning ? "Остановить поиск" : "Начать поиск")
                                .font(.system(size: 14, weight: .semibold)).foregroundStyle(accent)
                        }.buttonStyle(.plain).padding(.leading, 54)
                    }.padding(.vertical, 16)
                } else {
                    ForEach(chat.peers, id: \.self) { peer in
                        Button { chat.connect(peer) } label: {
                            HStack(spacing: 13) {
                                peerAvatar(peer.displayName)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(peer.displayName).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                                    Text("Доверенный контакт").font(.system(size: 12)).foregroundStyle(.white.opacity(0.46))
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.32))
                            }.padding(.vertical, 12).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Divider().overlay(.white.opacity(0.08))
                    }
                }

                Text("Связь без интернета работает на близком расстоянии и зависит от возможностей iOS.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.34))
                    .padding(.top, 24).padding(.bottom, 25)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
        }
    }

    private var contactsScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Контакты").font(.system(size: 31, weight: .bold, design: .rounded)).tracking(-0.9)
                Text("Люди, чьи ключи сохранены на устройстве")
                    .font(.system(size: 14)).foregroundStyle(.white.opacity(0.54)).padding(.top, 5)
                Button { activeQRFlow = .scanner } label: {
                    Label("Добавить по QR-коду", systemImage: "qrcode.viewfinder")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(accent, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(.white)
                }.buttonStyle(.plain).padding(.top, 22).padding(.bottom, 24)

                if contacts.contacts.isEmpty {
                    emptyState(symbol: "person.2", title: "Контактов пока нет", detail: "Отсканируйте QR-код человека, чтобы добавить его.")
                        .frame(maxWidth: .infinity).padding(.top, 24)
                } else {
                    ForEach(contacts.contacts) { contact in
                        HStack(spacing: 12) {
                            peerAvatar(contact.alias)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(contact.alias).font(.system(size: 15, weight: .semibold))
                                Text(String(contact.fingerprint.prefix(20)) + "…")
                                    .font(.system(size: 10, design: .monospaced)).foregroundStyle(.white.opacity(0.42))
                            }
                            Spacer()
                            Menu {
                                Button("Удалить контакт", role: .destructive) { contacts.remove(contact) }
                            } label: {
                                Image(systemName: "ellipsis").foregroundStyle(.white.opacity(0.65)).frame(width: 36, height: 42)
                            }
                        }.padding(.vertical, 12)
                        Divider().overlay(.white.opacity(0.08))
                    }
                }
            }.padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 30)
        }
    }

    private var profileScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                Text("Профиль").font(.system(size: 31, weight: .bold, design: .rounded)).tracking(-0.9)
                HStack(spacing: 14) {
                    peerAvatar(chat.identity).frame(width: 58, height: 58)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(chat.identity).font(.system(size: 15, weight: .semibold, design: .monospaced))
                        Text("Личность этого устройства").font(.system(size: 12)).foregroundStyle(.white.opacity(0.48))
                    }
                    Spacer()
                    Button { activeQRFlow = .identity } label: {
                        Image(systemName: "qrcode").font(.system(size: 19)).foregroundStyle(accent).frame(width: 44, height: 44)
                    }.buttonStyle(.plain)
                }.padding(.vertical, 10)
                Divider().overlay(.white.opacity(0.1))
                settingsRow("Мой QR-код", detail: "Поделиться публичным ключом", symbol: "qrcode") { activeQRFlow = .identity }
                Divider().overlay(.white.opacity(0.1))
                settingsRow("Добавить контакт", detail: "Сканировать QR другого устройства", symbol: "person.badge.plus") { activeQRFlow = .scanner }
                Divider().overlay(.white.opacity(0.1))
                settingsRow(chat.isScanning ? "Остановить поиск" : "Включить поиск", detail: chat.status, symbol: "dot.radiowaves.left.and.right") {
                    chat.isScanning ? chat.stop() : chat.start()
                }
                Text("VEIL не требует номера телефона или электронной почты. Nearby-связь работает поблизости; история и вложения хранятся на этом iPhone.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.42)).padding(.top, 12)
            }.padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 30)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            ForEach(MainTab.allCases, id: \.self) { tab in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { selectedTab = tab }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: tab.symbol).font(.system(size: 19, weight: selectedTab == tab ? .semibold : .regular))
                        Text(tab.rawValue).font(.system(size: 10, weight: selectedTab == tab ? .semibold : .medium))
                    }
                    .foregroundStyle(selectedTab == tab ? accent : .white.opacity(0.44))
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.top, 7).padding(.bottom, 2)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5) }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button { chat.disconnect() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(accent).frame(width: 34, height: 40)
                }.buttonStyle(.plain)
                peerAvatar(chat.connectedName ?? "VEIL")
                VStack(alignment: .leading, spacing: 3) {
                    Text(chat.connectedName ?? "VEIL").font(.system(size: 15, weight: .semibold))
                    Text(chat.status).font(.system(size: 10)).foregroundStyle(.white.opacity(0.48)).lineLimit(1)
                }
                Spacer()
                Menu {
                    Button("Моя QR-карточка") { activeQRFlow = .identity }
                    Button("Отключиться", role: .destructive) { chat.disconnect() }
                } label: {
                    Image(systemName: "ellipsis").foregroundStyle(.white).frame(width: 36, height: 40)
                }
            }.padding(.horizontal, 14).padding(.vertical, 8)
            Divider().overlay(.white.opacity(0.08))

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 10) {
                        Text("СООБЩЕНИЯ ЗАЩИЩЕНЫ КАНАЛОМ NEARBY")
                            .font(.system(size: 9, weight: .semibold)).tracking(0.7)
                            .foregroundStyle(.white.opacity(0.32)).padding(.vertical, 14)
                        ForEach(chat.messages) { message in
                            HStack(alignment: .bottom, spacing: 7) {
                                if message.isLocal { Spacer(minLength: 48) }
                                VStack(alignment: .leading, spacing: 5) {
                                    if let path = message.attachmentLocalURL, FileManager.default.fileExists(atPath: path) {
                                        attachmentContent(path: path, name: message.attachmentName ?? "Вложение", isLocal: message.isLocal)
                                    } else {
                                        Text(message.text).font(.system(size: 15)).foregroundStyle(message.isLocal ? Color.black : .white)
                                    }
                                    HStack(spacing: 4) {
                                        Text(message.date.formatted(date: .omitted, time: .shortened))
                                        if message.isLocal { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)) }
                                    }.font(.system(size: 9)).foregroundStyle(message.isLocal ? .black.opacity(0.45) : .white.opacity(0.38))
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                                .padding(.horizontal, 13).padding(.vertical, 9)
                                .background(message.isLocal ? accent.opacity(0.95) : Color.white.opacity(0.10),
                                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                if !message.isLocal { Spacer(minLength: 48) }
                            }.id(message.id)
                        }
                    }.padding(.horizontal, 13).padding(.bottom, 16)
                }
                .onChange(of: chat.messages.count) { _, _ in
                    if let last = chat.messages.last { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }

            HStack(spacing: 8) {
                PhotosPicker(selection: $selectedMedia, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                    Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(accent).frame(width: 38, height: 42)
                }.buttonStyle(.plain)
                Button { showFilePicker = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 17)).foregroundStyle(.white.opacity(0.65)).frame(width: 30, height: 42)
                }.buttonStyle(.plain)
                TextField("Сообщение", text: $draft, axis: .vertical)
                    .lineLimit(1...4).font(.system(size: 15))
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 19))
                Button {
                    let value = draft
                    draft = ""
                    chat.send(value)
                } label: {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white).frame(width: 40, height: 40).background(accent, in: Circle())
                }.buttonStyle(.plain)
            }.padding(.horizontal, 10).padding(.vertical, 7).background(.ultraThinMaterial)
        }
    }

    @ViewBuilder
    private func attachmentContent(path: String, name: String, isLocal: Bool) -> some View {
        let url = URL(fileURLWithPath: path)
        let ext = url.pathExtension.lowercased()
        let imageTypes: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp"]
        let videoTypes: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv"]
        if imageTypes.contains(ext), let image = UIImage(contentsOfFile: path) {
            Button { previewURL = url } label: {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 235, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain)
            Text(name).font(.system(size: 10)).foregroundStyle(isLocal ? .black.opacity(0.7) : .white.opacity(0.7))
        } else if videoTypes.contains(ext) {
            Button { previewURL = url } label: {
                Label(name, systemImage: "play.rectangle").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isLocal ? .black : .white).lineLimit(2)
            }.buttonStyle(.plain)
        } else {
            Button { previewURL = url } label: {
                Label(name, systemImage: "doc.fill").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isLocal ? .black : .white).lineLimit(2)
            }.buttonStyle(.plain)
        }
    }

    private func settingsRow(_ title: String, detail: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 13) {
                Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(accent).frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.3))
            }.padding(.vertical, 12).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func peerAvatar(_ value: String) -> some View {
        ZStack {
            Circle().fill(accent.opacity(0.18))
            Text(String(value.replacingOccurrences(of: "VEIL-", with: "").prefix(1)))
                .font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(accent)
        }.frame(width: 42, height: 42)
    }

    private func emptyState(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 32, weight: .light)).foregroundStyle(accent)
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.white.opacity(0.48)).multilineTextAlignment(.center).frame(maxWidth: 260)
        }.frame(maxWidth: .infinity).padding(.vertical, 35)
    }
}

private struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.955 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.62), value: configuration.isPressed)
    }
}
