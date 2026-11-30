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
    @State private var showIdentityCard = false
    @State private var showQRScanner = false
    @State private var pendingContact: VEILContact?
    @State private var scanMessage: String?
    @State private var showFilePicker = false
    @State private var selectedMedia: PhotosPickerItem?
    @State private var previewURL: URL?
    @State private var selectedTab: MainTab = .nearby
    @Namespace private var tabAnimation

    private enum MainTab: String, CaseIterable {
        case nearby = "Рядом"
        case contacts = "Контакты"
        case settings = "Профиль"
        var symbol: String {
            switch self {
            case .nearby: return "dot.radiowaves.left.and.right"
            case .contacts: return "person.2"
            case .settings: return "person.crop.circle"
            }
        }
    }

    private let ink = Color(red: 0.035, green: 0.045, blue: 0.065)
    private let accent = Color(red: 0.40, green: 0.72, blue: 1.0)

    var body: some View {
        ZStack {
            background
            if chat.connectedName != nil {
                conversation
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .move(edge: .leading).combined(with: .opacity)))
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
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ink.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { chat.start() }
        .onChange(of: selectedMedia) { _, item in
            guard let item else { return }
            Task {
                do {
                    guard let imported = try await item.loadTransferable(type: PickedMediaFile.self) else {
                        await MainActor.run { chat.status = "Не удалось импортировать медиа из галереи" }
                        return
                    }
                    chat.sendFile(imported.url)
                    try? FileManager.default.removeItem(at: imported.url)
                    await MainActor.run { selectedMedia = nil }
                } catch {
                    await MainActor.run {
                        chat.status = "Ошибка импорта медиа: " + error.localizedDescription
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
        .sheet(isPresented: $showIdentityCard) { IdentityCardView().presentationDetents([.large]).presentationDragIndicator(.visible) }
        .sheet(isPresented: $showQRScanner) {
            NavigationStack {
                QRScannerView { code in
                    showQRScanner = false
                    do { pendingContact = try contacts.validatePayload(code) }
                    catch { scanMessage = error.localizedDescription }
                } onError: { message in
                    scanMessage = message
                    showQRScanner = false
                }
                .navigationTitle("Сканировать QR")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Закрыть") { showQRScanner = false }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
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
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: chat.connectedName)
        .animation(.spring(response: 0.36, dampingFraction: 0.82), value: selectedTab)
    }

    private var background: some View {
        ZStack {
            ink.ignoresSafeArea()
            RadialGradient(colors: [accent.opacity(0.13), .clear], center: .topTrailing, startRadius: 8, endRadius: 420)
                .ignoresSafeArea()
            LinearGradient(colors: [.white.opacity(0.025), .clear, .black.opacity(0.18)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .fill(LinearGradient(colors: [accent, Color(red: 0.20, green: 0.42, blue: 0.78)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "eye").font(.system(size: 19, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 42, height: 42)
            VStack(alignment: .leading, spacing: 2) {
                Text("VEIL").font(.system(size: 19, weight: .bold, design: .rounded)).tracking(2.8)
                HStack(spacing: 6) {
                    Circle().fill(chat.isScanning ? Color.green : Color.white.opacity(0.35)).frame(width: 6, height: 6)
                    Text(chat.isScanning ? "НА СВЯЗИ · ПОИСК" : "ЛИЧНОЕ ПРОСТРАНСТВО")
                        .font(.system(size: 9, weight: .semibold)).tracking(1.0).foregroundStyle(.white.opacity(0.48))
                }
            }
            Spacer()
            Button { showIdentityCard = true } label: {
                Image(systemName: "qrcode").font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white).frame(width: 42, height: 42)
                    .background(Color.white.opacity(0.075), in: Circle())
            }.buttonStyle(GlassPressStyle())
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var nearbyScreen: some View {
        GeometryReader { geometry in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Общение\nбез границ.")
                            .font(.system(size: min(geometry.size.width * 0.105, 42), weight: .bold, design: .rounded))
                            .tracking(-1.5)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Находите друг друга рядом. Приватно. Напрямую.")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(.white.opacity(0.53))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 20)

                    discoveryCard
                        .padding(.top, 28)

                    HStack(spacing: 0) {
                        Button { showQRScanner = true } label: {
                            HStack(spacing: 9) {
                                Image(systemName: "qrcode.viewfinder").font(.system(size: 18, weight: .medium))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Сканировать").font(.system(size: 12, weight: .semibold))
                                    Text("Добавить контакт").font(.system(size: 10)).foregroundStyle(.white.opacity(0.48))
                                }
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.white)
                            .padding(.vertical, 15).padding(.horizontal, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(GlassPressStyle())
                        Rectangle().fill(.white.opacity(0.10)).frame(width: 1, height: 34)
                        Button { showIdentityCard = true } label: {
                            HStack(spacing: 9) {
                                Image(systemName: "person.crop.rectangle").font(.system(size: 18, weight: .medium))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Мой QR").font(.system(size: 12, weight: .semibold))
                                    Text("Поделиться ID").font(.system(size: 10)).foregroundStyle(.white.opacity(0.48))
                                }
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.white)
                            .padding(.vertical, 15).padding(.horizontal, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(GlassPressStyle())
                    }
                    .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .padding(.top, 18)

                    if !chat.peers.isEmpty {
                        sectionHeader("ЛЮДИ РЯДОМ", trailing: "\(chat.peers.count)")
                            .padding(.top, 28)
                        VStack(spacing: 2) {
                            ForEach(chat.peers, id: \\.self) { peer in
                                Button { chat.connect(peer) } label: {
                                    HStack(spacing: 12) {
                                        peerAvatar(peer.displayName)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(peer.displayName).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                                            Text("Доверенный контакт").font(.system(size: 11)).foregroundStyle(.white.opacity(0.45))
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .medium)).foregroundStyle(accent)
                                    }.padding(.vertical, 12).contentShape(Rectangle())
                                }.buttonStyle(GlassPressStyle())
                                if peer != chat.peers.last { Divider().overlay(.white.opacity(0.08)).padding(.leading, 54) }
                            }
                        }.padding(.horizontal, 4)
                    }

                    if !contacts.contacts.isEmpty {
                        sectionHeader("ВАШИ КОНТАКТЫ", trailing: "\(contacts.contacts.count)")
                            .padding(.top, 25)
                        VStack(spacing: 2) {
                            ForEach(contacts.contacts) { contact in
                                HStack(spacing: 12) {
                                    peerAvatar(contact.alias)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(contact.alias).font(.system(size: 14, weight: .semibold))
                                        Text(String(contact.fingerprint.prefix(18)) + "…")
                                            .font(.system(size: 9, design: .monospaced)).foregroundStyle(.white.opacity(0.42))
                                    }
                                    Spacer()
                                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green.opacity(0.8))
                                }.padding(.vertical, 11)
                            }
                        }.padding(.horizontal, 4)
                    }

                    Text("Поиск работает между устройствами поблизости и зависит от разрешений iOS.")
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.32))
                        .padding(.top, 26).padding(.bottom, 18)
                }
                .padding(.horizontal, 24)
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
        }
    }

    private var discoveryCard: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().stroke(accent.opacity(0.10), lineWidth: 1).frame(width: 214, height: 214)
                    .scaleEffect(chat.isScanning ? 1.0 : 0.88)
                    .opacity(chat.isScanning ? 0.95 : 0.55)
                    .animation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true), value: chat.isScanning)
                Circle().stroke(accent.opacity(0.17), lineWidth: 1).frame(width: 158, height: 158)
                Circle().fill(RadialGradient(colors: [accent.opacity(0.24), accent.opacity(0.035), .clear], center: .center, startRadius: 4, endRadius: 82))
                    .frame(width: 142, height: 142)
                Circle().fill(LinearGradient(colors: [Color(red: 0.20, green: 0.34, blue: 0.52), Color(red: 0.08, green: 0.13, blue: 0.21)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 82, height: 82)
                    .overlay(Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 29, weight: .light)).foregroundStyle(accent))
                    .shadow(color: accent.opacity(0.20), radius: 26, y: 8)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .padding(.top, 6)

            Text(chat.isScanning ? "Ищем поблизости" : "Ваш круг общения")
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .tracking(-0.4)
                .padding(.top, 12)
            Text(chat.isScanning ? "VEIL обнаруживает подтверждённые устройства" : "Включите поиск, чтобы увидеть доступные устройства")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.48))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.horizontal, 18)

            Button {
                withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                    chat.isScanning ? chat.stop() : chat.start()
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: chat.isScanning ? "pause.fill" : "dot.radiowaves.left.and.right")
                        .font(.system(size: 13, weight: .semibold))
                    Text(chat.isScanning ? "Остановить поиск" : "Начать поиск")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(LinearGradient(colors: [.white, Color(red: 0.78, green: 0.87, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule())
            }
            .buttonStyle(GlassPressStyle())
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [Color(red: 0.075, green: 0.105, blue: 0.15), Color(red: 0.045, green: 0.06, blue: 0.085)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 27, style: .continuous)
        )
        .overlay(alignment: .top) {
            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .strokeBorder(.white.opacity(0.065), lineWidth: 1)
        }
    }

    private var contactsScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Контакты").font(.system(size: 34, weight: .bold, design: .rounded)).tracking(-1)
                    Text("Ваш список доверенных людей").font(.system(size: 14)).foregroundStyle(.white.opacity(0.48))
                }.padding(.bottom, 8)
                Button { showQRScanner = true } label: {
                    Label("Добавить контакт", systemImage: "qrcode.viewfinder")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.black)
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(.white, in: Capsule())
                }.buttonStyle(GlassPressStyle())
                if contacts.contacts.isEmpty {
                    emptyState(symbol: "person.2", title: "Здесь пока пусто", detail: "Добавьте человека по QR-коду. Его ключ сохранится на этом iPhone.")
                        .frame(maxWidth: .infinity).padding(.top, 36)
                } else {
                    VStack(spacing: 0) {
                        ForEach(contacts.contacts) { contact in
                            HStack(spacing: 12) {
                                peerAvatar(contact.alias)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(contact.alias).font(.system(size: 14, weight: .semibold))
                                    Text(contact.fingerprint).font(.system(size: 9, design: .monospaced)).foregroundStyle(.white.opacity(0.42)).lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Menu {
                                    Button("Удалить контакт", role: .destructive) { contacts.remove(contact) }
                                } label: {
                                    Image(systemName: "ellipsis").foregroundStyle(.white.opacity(0.7)).frame(width: 36, height: 36)
                                }
                            }.padding(.vertical, 13)
                            if contact.id != contacts.contacts.last?.id { Divider().overlay(.white.opacity(0.08)).padding(.leading, 54) }
                        }
                    }
                }
            }.padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 30)
        }
    }

    private var profileScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                Text("Профиль").font(.system(size: 34, weight: .bold, design: .rounded)).tracking(-1)
                HStack(spacing: 15) {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [accent, Color(red: 0.18, green: 0.35, blue: 0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        Image(systemName: "eye").font(.system(size: 29, weight: .medium)).foregroundStyle(.white)
                    }.frame(width: 68, height: 68)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(chat.identity).font(.system(size: 14, weight: .semibold, design: .monospaced))
                        Text("Личность этого устройства").font(.system(size: 11)).foregroundStyle(.white.opacity(0.48))
                    }
                    Spacer()
                    Button { showIdentityCard = true } label: {
                        Image(systemName: "qrcode").font(.system(size: 18)).foregroundStyle(.white).frame(width: 44, height: 44).background(.white.opacity(0.08), in: Circle())
                    }.buttonStyle(GlassPressStyle())
                }.padding(.vertical, 8)
                VStack(spacing: 0) {
                    settingsRow("Моя QR-карточка", detail: "Открытый ключ и отпечаток", symbol: "qrcode") { showIdentityCard = true }
                    Divider().overlay(.white.opacity(0.08))
                    settingsRow("Добавить контакт", detail: "Сканировать QR-код", symbol: "person.badge.plus") { showQRScanner = true }
                    Divider().overlay(.white.opacity(0.08))
                    settingsRow("Поиск поблизости", detail: chat.isScanning ? "Включён" : "Остановлен", symbol: "dot.radiowaves.left.and.right") {
                        chat.isScanning ? chat.stop() : chat.start()
                    }
                }.padding(.horizontal, 14).background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                VStack(alignment: .leading, spacing: 8) {
                    Text("КОНФИДЕНЦИАЛЬНОСТЬ").font(.system(size: 10, weight: .bold)).tracking(1.3).foregroundStyle(.white.opacity(0.42))
                    Text("VEIL не требует номера телефона или электронной почты. Nearby-связь работает на близком расстоянии. История и вложения хранятся локально.")
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.52)).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 30)
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            ForEach(MainTab.allCases, id: \\.self) { tab in
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { selectedTab = tab }
                } label: {
                    VStack(spacing: 5) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 18, weight: selectedTab == tab ? .semibold : .regular))
                            .symbolEffect(.bounce, value: selectedTab == tab)
                        Text(tab.rawValue).font(.system(size: 10, weight: selectedTab == tab ? .semibold : .medium))
                    }
                    .foregroundStyle(selectedTab == tab ? .white : .white.opacity(0.42))
                    .frame(maxWidth: .infinity).frame(height: 54)
                    .background {
                        if selectedTab == tab {
                            Capsule().fill(.white.opacity(0.12))
                                .matchedGeometryEffect(id: "selectedTab", in: tabAnimation)
                        }
                    }
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.09), lineWidth: 1))
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 5)
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { chat.disconnect() }
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white).frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.1), lineWidth: 1))
                }.buttonStyle(GlassPressStyle())
                peerAvatar(chat.connectedName ?? "VEIL")
                    .frame(width: 39, height: 39)
                VStack(alignment: .leading, spacing: 3) {
                    Text(chat.connectedName ?? "VEIL").font(.system(size: 14, weight: .semibold))
                    HStack(spacing: 5) {
                        Circle().fill(chat.status.contains("подтверждена") ? Color.green : Color.orange).frame(width: 5, height: 5)
                        Text(chat.status).font(.system(size: 9)).foregroundStyle(.white.opacity(0.52)).lineLimit(1)
                    }
                }
                Spacer()
                Menu {
                    Button("Отключиться", role: .destructive) { chat.disconnect() }
                    Button("Моя QR-карточка") { showIdentityCard = true }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white).frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.1), lineWidth: 1))
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.ultraThinMaterial)
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 11) {
                        Text("СООБЩЕНИЯ ЗАЩИЩЕНЫ КАНАЛОМ NEARBY")
                            .font(.system(size: 8, weight: .bold)).tracking(1.1)
                            .foregroundStyle(.white.opacity(0.3)).padding(.vertical, 14)
                        ForEach(chat.messages) { message in
                            HStack(alignment: .bottom, spacing: 7) {
                                if message.isLocal { Spacer(minLength: 46) }
                                VStack(alignment: .leading, spacing: 6) {
                                    if let path = message.attachmentLocalURL, FileManager.default.fileExists(atPath: path) {
                                        attachmentContent(path: path, name: message.attachmentName ?? "Вложение", isLocal: message.isLocal)
                                    } else {
                                        Text(message.text).font(.system(size: 14)).foregroundStyle(message.isLocal ? ink : .white)
                                    }
                                    HStack(spacing: 4) {
                                        Text(message.date.formatted(date: .omitted, time: .shortened))
                                        if message.isLocal {
                                            Image(systemName: "checkmark").font(.system(size: 8, weight: .bold))
                                        }
                                    }
                                    .font(.system(size: 9)).foregroundStyle(message.isLocal ? ink.opacity(0.48) : .white.opacity(0.38))
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                                .padding(11)
                                .background {
                                    if message.isLocal {
                                        RoundedRectangle(cornerRadius: 19, style: .continuous)
                                            .fill(LinearGradient(colors: [Color(red: 0.82, green: 0.9, blue: 1), Color(red: 0.68, green: 0.81, blue: 0.98)], startPoint: .topLeading, endPoint: .bottomTrailing))
                                    } else {
                                        RoundedRectangle(cornerRadius: 19, style: .continuous).fill(.ultraThinMaterial)
                                    }
                                }
                                .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(message.isLocal ? .white.opacity(0.32) : .white.opacity(0.1), lineWidth: 1))
                                if !message.isLocal { Spacer(minLength: 46) }
                            }
                            .transition(.asymmetric(insertion: .scale(scale: 0.92, anchor: message.isLocal ? .bottomTrailing : .bottomLeading).combined(with: .opacity), removal: .opacity))
                            .id(message.id)
                        }
                    }.padding(.horizontal, 13).padding(.bottom, 18)
                }
                .onChange(of: chat.messages.count) { _, _ in
                    if let last = chat.messages.last { withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) { proxy.scrollTo(last.id, anchor: .bottom) } }
                }
            }
            HStack(spacing: 8) {
                PhotosPicker(selection: $selectedMedia, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                    Image(systemName: "photo").font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.white).frame(width: 42, height: 44)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
                }.buttonStyle(GlassPressStyle())
                Button { showFilePicker = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82)).frame(width: 39, height: 44)
                }.buttonStyle(GlassPressStyle())
                TextField("Сообщение", text: $draft, axis: .vertical)
                    .lineLimit(1...4).font(.system(size: 14))
                    .padding(.horizontal, 15).padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.1), lineWidth: 1))
                Button {
                    let outgoing = draft
                    draft = ""
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) { chat.send(outgoing) }
                } label: {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.black).frame(width: 43, height: 43)
                        .background(LinearGradient(colors: [.white, Color(red: 0.72, green: 0.84, blue: 1)], startPoint: .top, endPoint: .bottom), in: Circle())
                        .shadow(color: accent.opacity(0.2), radius: 12, y: 4)
                }.buttonStyle(GlassPressStyle())
            }
            .padding(.horizontal, 11).padding(.top, 9).padding(.bottom, 7)
            .background(.ultraThinMaterial)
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
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(maxWidth: 235, maxHeight: 260)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            }.buttonStyle(.plain)
            Text(name).font(.system(size: 10, weight: .medium)).foregroundStyle(ink.opacity(0.65)).lineLimit(1)
        } else if videoTypes.contains(ext) {
            Button { previewURL = url } label: {
                HStack(spacing: 11) {
                    Image(systemName: "play.fill").font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white).frame(width: 42, height: 42)
                        .background(Color.black.opacity(0.22), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Видеозапись").font(.system(size: 12, weight: .semibold))
                        Text(name).font(.system(size: 10)).opacity(0.65).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }.foregroundStyle(isLocal ? ink : .white)
                    .frame(maxWidth: 225, alignment: .leading).padding(9)
                    .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain)
        } else {
            Button { previewURL = url } label: {
                Label(name, systemImage: "doc.fill").font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isLocal ? ink : .white).lineLimit(2)
            }.buttonStyle(.plain)
        }
    }


    private func actionTile(title: String, subtitle: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(accent)
                    .frame(width: 38, height: 38).background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                    Text(subtitle).font(.system(size: 9)).foregroundStyle(.white.opacity(0.45))
                }
                Spacer(minLength: 0)
            }.padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).strokeBorder(.white.opacity(0.09), lineWidth: 1))
        }.buttonStyle(GlassPressStyle())
    }

    private func settingsRow(_ title: String, detail: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(accent).frame(width: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                    Text(detail).font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                }
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.3))
            }.padding(.vertical, 14)
        }.buttonStyle(GlassPressStyle())
    }

    private func sectionHeader(_ title: String, trailing: String) -> some View {
        HStack {
            Text(title).font(.system(size: 9, weight: .bold)).tracking(1.4).foregroundStyle(.white.opacity(0.48))
            Spacer()
            Text(trailing).font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(.white.opacity(0.42))
        }
    }

    private func peerAvatar(_ value: String) -> some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [accent.opacity(0.42), Color.white.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Circle().strokeBorder(.white.opacity(0.15), lineWidth: 1)
            Text(String(value.replacingOccurrences(of: "VEIL-", with: "").prefix(1)))
                .font(.system(size: 15, weight: .bold, design: .rounded)).foregroundStyle(.white)
        }.frame(width: 39, height: 39)
    }

    private func emptyState(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 32, weight: .light)).foregroundStyle(accent.opacity(0.8)).padding(.bottom, 4)
            Text(title).font(.system(size: 16, weight: .semibold))
            Text(detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.48)).multilineTextAlignment(.center)
                .frame(maxWidth: 260)
        }.frame(maxWidth: .infinity).padding(.vertical, 50)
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
