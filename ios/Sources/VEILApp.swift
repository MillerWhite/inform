import SwiftUI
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
    var body: some View {
        VStack(spacing: 0) {
            header
            if chat.connectedName == nil { discovery } else { conversation }
        }
        .background(Color(red: 0.035, green: 0.04, blue: 0.055).ignoresSafeArea())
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
        .sheet(isPresented: $showIdentityCard) { IdentityCardView() }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { chat.sendFile(url) }
            case .failure(let error):
                chat.status = "Не удалось выбрать файл: " + error.localizedDescription
            }
        }
        .quickLookPreview($previewURL)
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
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("VEIL").font(.system(size: 26, weight: .black, design: .rounded)).tracking(5)
                Text("PRIVATE BY DESIGN").font(.system(size: 9, weight: .semibold)).tracking(2.4).foregroundStyle(.gray)
            }
            Button { showIdentityCard = true } label: {
                Image(systemName: "qrcode").font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white).padding(10).background(Color.white.opacity(0.08), in: Circle())
            }
            Spacer()
            Text(chat.identity).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Color.white.opacity(0.65))
                .padding(.horizontal, 11).padding(.vertical, 8).background(Color.white.opacity(0.06), in: Capsule())
        }
        .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 18)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.white.opacity(0.09)).frame(height: 1) }
    }

    private var discovery: some View {
        VStack(spacing: 22) {
            Spacer()
            ZStack {
                Circle().stroke(Color.white.opacity(0.08), lineWidth: 1).frame(width: 174, height: 174)
                Circle().stroke(Color.white.opacity(0.13), lineWidth: 1).frame(width: 132, height: 132)
                Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 43, weight: .light)).foregroundStyle(Color(red: 0.82, green: 0.86, blue: 0.93))
            }
            VStack(spacing: 8) {
                Text("Рядом с вами").font(.system(size: 25, weight: .semibold))
                Text(chat.status).font(.system(size: 13)).foregroundStyle(.gray).multilineTextAlignment(.center)
            }
            Button { showQRScanner = true } label: {
                Label("Добавить контакт по QR", systemImage: "qrcode.viewfinder")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(.white)
            }.padding(.horizontal, 30)
            Button { chat.isScanning ? chat.stop() : chat.start() } label: {
                Text(chat.isScanning ? "Остановить поиск" : "Искать устройства").font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 15)
                    .background(Color(red: 0.84, green: 0.87, blue: 0.92), in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(Color.black)
            }.padding(.horizontal, 30)
            if !contacts.contacts.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text("ВАШИ КОНТАКТЫ").font(.system(size: 10, weight: .bold)).tracking(1.7).foregroundStyle(.gray)
                    ForEach(contacts.contacts) { contact in
                        HStack {
                            Image(systemName: "checkmark.shield.fill").foregroundStyle(.green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(contact.alias).font(.system(size: 13, weight: .medium))
                                Text(String(contact.fingerprint.prefix(16)) + "…")
                                    .font(.system(size: 9, design: .monospaced)).foregroundStyle(.gray)
                            }
                            Spacer()
                            Button(role: .destructive) { contacts.remove(contact) } label: {
                                Image(systemName: "trash").foregroundStyle(.gray)
                            }
                        }.padding(12).background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                    }
                }.padding(.horizontal, 22)
            }
            if !chat.peers.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("НАЙДЕННЫЕ УСТРОЙСТВА").font(.system(size: 10, weight: .bold)).tracking(1.7).foregroundStyle(.gray)
                    ForEach(chat.peers, id: \.self) { peer in
                        Button { chat.connect(peer) } label: {
                            HStack {
                                Image(systemName: "iphone.gen3").foregroundStyle(.white.opacity(0.7))
                                Text(peer.displayName).font(.system(size: 14, weight: .medium))
                                Spacer()
                                Text("ПОДКЛЮЧИТЬ").font(.system(size: 9, weight: .bold)).tracking(1).foregroundStyle(.white.opacity(0.65))
                            }.padding(15).background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 13))
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 22)
            }
            Spacer()
            Text("Связь поблизости · без интернета · без аккаунта")
                .font(.system(size: 10)).foregroundStyle(.gray).padding(.bottom, 16)
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(chat.connectedName ?? "VEIL").font(.system(size: 15, weight: .semibold))
                    Text(chat.status).font(.system(size: 11)).foregroundStyle(chat.status.contains("подтверждена") ? .green.opacity(0.85) : .orange.opacity(0.85))
                }
                Spacer()
                Button("Отключить") { chat.disconnect() }.font(.system(size: 11)).foregroundStyle(.gray)
            }.padding(18)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(chat.messages) { message in
                            HStack {
                                if message.isLocal { Spacer(minLength: 48) }
                                VStack(alignment: message.isLocal ? .trailing : .leading, spacing: 5) {
                                    if let path = message.attachmentLocalURL, FileManager.default.fileExists(atPath: path) {
                                        Button {
                                            previewURL = URL(fileURLWithPath: path)
                                        } label: {
                                            Label(message.attachmentName ?? "Вложение", systemImage: "doc.fill")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(message.isLocal ? Color.black : Color.white)
                                        }.buttonStyle(.plain)
                                    } else {
                                        Text(message.text).font(.system(size: 14)).foregroundStyle(message.isLocal ? Color.black : Color.white)
                                    }
                                    Text(message.date.formatted(date: .omitted, time: .shortened)).font(.system(size: 9)).foregroundStyle(message.isLocal ? Color.black.opacity(0.5) : Color.gray)
                                }.padding(.horizontal, 14).padding(.vertical, 10)
                                    .background(message.isLocal ? Color(red: 0.84, green: 0.87, blue: 0.92) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
                                if !message.isLocal { Spacer(minLength: 48) }
                            }.id(message.id)
                        }
                    }.padding(16)
                }.onChange(of: chat.messages.count) { _, _ in
                    if let last = chat.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            HStack(spacing: 10) {
                PhotosPicker(selection: $selectedMedia, matching: .any(of: [.images, .videos]), photoLibrary: .shared()) {
                    Image(systemName: "photo").font(.system(size: 16, weight: .semibold))
                        .frame(width: 42, height: 42).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.white)
                }
                Button { showFilePicker = true } label: {
                    Image(systemName: "paperclip").font(.system(size: 16, weight: .semibold))
                        .frame(width: 42, height: 42).background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.white)
                }
                TextField("Сообщение…", text: $draft, axis: .vertical).lineLimit(1...4)
                    .padding(12).background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 13))
                Button {
                    chat.send(draft); draft = ""
                } label: {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        .frame(width: 42, height: 42).background(Color.white, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.black)
                }
            }.padding(13)
        }
    }
}
