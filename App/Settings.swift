import AVFoundation
@preconcurrency import ApplicationServices
import CryptoKit
import Security
import SkydiveCore
import Speech
import SwiftUI

struct Endpoint: Codable {
  var kind = "chat", url = "", model = ""
  func connection(decision: Bool) throws -> Connection {
    guard let k = Kind(rawValue: kind), decision == (k == .decisions) else { throw Failure.invalid }
    return try Connection(k, url, model)
  }
}
struct Configuration: Codable {
  var model = Endpoint(), decision = Endpoint(kind: "decisions")
  var online = false, dual = false, textOnly = false, mcp = false
  var language = "en-US", instructions = ""
  static func load() -> Self {
    guard let data = UserDefaults.standard.data(forKey: "configuration"),
      let c = try? JSONDecoder().decode(Self.self, from: data)
    else { return Self() }
    return c
  }
  func save() {
    UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "configuration")
  }
}
enum Keys {
  // A single login Keychain item also works for ad hoc builds without an
  // application identifier entitlement. Only this Mac can unwrap the key.
  private struct Sealed: Codable {
    let enclave, peer, box: Data
    static func derive(
      _ key: SecureEnclave.P256.KeyAgreement.PrivateKey, _ peer: Data, _ c: Connection
    ) throws -> SymmetricKey {
      let shared = try key.sharedSecretFromKeyAgreement(
        with: P256.KeyAgreement.PublicKey(rawRepresentation: peer))
      return shared.hkdfDerivedSymmetricKey(
        using: SHA256.self, salt: Data("local.skydive.mac".utf8), sharedInfo: Data(c.account.utf8),
        outputByteCount: 32)
    }
    init(_ value: String, _ c: Connection) throws {
      var error: Unmanaged<CFError>?
      guard
        let access = SecAccessControlCreateWithFlags(
          nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &error)
      else { throw Failure.unavailable }
      let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
      enclave = key.dataRepresentation
      peer = P256.KeyAgreement.PrivateKey().publicKey.rawRepresentation
      guard
        let sealed = try AES.GCM.seal(Data(value.utf8), using: Self.derive(key, peer, c)).combined
      else { throw Failure.unavailable }
      box = sealed
    }
    func open(_ c: Connection) throws -> String {
      let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: enclave)
      let data = try AES.GCM.open(
        AES.GCM.SealedBox(combined: box), using: Self.derive(key, peer, c))
      return String(decoding: data, as: UTF8.self)
    }
  }
  static func query(_ c: Connection) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "local.skydive.mac",
      kSecAttrAccount as String: c.account, kSecAttrSynchronizable as String: false,
    ]
  }
  static func read(_ c: Connection) throws -> String {
    var q = query(c)
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return "" }
    guard status == errSecSuccess, let data = result as? Data else { throw Failure.unavailable }
    return try JSONDecoder().decode(Sealed.self, from: data).open(c)
  }
  static func forgetAll() throws {
    let query =
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.skydive.mac",
        kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        kSecMatchLimit as String: kSecMatchLimitAll,
      ] as [String: Any]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound,
      SecItemCopyMatching(query as CFDictionary, nil) == errSecItemNotFound
    else { throw ForgetError() }
  }
  private struct ForgetError: LocalizedError {
    var errorDescription: String? {
      String(localized: "Could not verify removal of all saved keys.")
    }
  }
  static func save(_ key: String, _ c: Connection) throws {
    var q = query(c)
    let attributes = [kSecValueData as String: try JSONEncoder().encode(Sealed(key, c))]
    let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
    if status == errSecItemNotFound {
      q[kSecValueData as String] = attributes[kSecValueData as String]
      guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Failure.unavailable }
    } else if status != errSecSuccess {
      throw Failure.unavailable
    }
  }
}
struct EndpointForm: View {
  @Binding var endpoint: Endpoint
  @Binding var key: String
  var decision = false
  var body: some View {
    if !decision {
      Menu("Preset") {
        ForEach(Connection.presets.keys.sorted(), id: \.self) { name in
          Button(name) {
            if let (kind, url, model) = Connection.presets[name] {
              endpoint = Endpoint(kind: kind.rawValue, url: url, model: model)
              key = ""
            }
          }
        }
      }
      Picker("API", selection: $endpoint.kind) {
        ForEach(Kind.allCases.filter { $0 != .decisions }, id: \.rawValue) {
          Text($0.rawValue).tag($0.rawValue)
        }
      }
    }
    TextField("Base URL", text: $endpoint.url)
    TextField("Model", text: $endpoint.model)
    SecureField("New key (blank keeps saved key)", text: $key)
      .onChange(of: endpoint.url) { key = "" }
  }
}
struct SettingsView: View {
  @ObservedObject var ui: Controller
  @State var draft: Configuration
  @State var modelKey = ""
  @State var decisionKey = ""
  @State var status = ""
  var body: some View {
    TabView(selection: $ui.settingsTab) {
      Form {
        Toggle("Model planning", isOn: $draft.online)
        EndpointForm(endpoint: $draft.model, key: $modelKey)
        Toggle("Text only · no images to services", isOn: $draft.textOnly)
        Toggle("Dual check", isOn: $draft.dual)
        EndpointForm(endpoint: $draft.decision, key: $decisionKey, decision: true)
        TextField("Custom instructions", text: $draft.instructions, axis: .vertical).lineLimit(
          2...4
        ).onChange(of: draft.instructions) {
          draft.instructions = String(draft.instructions.prefix(1200))
        }
        Toggle("MCP · allow same-user clients to observe", isOn: $draft.mcp)
        HStack {
          Button("Save") {
            do {
              if draft.online {
                let c = try draft.model.connection(decision: false)
                if !modelKey.isEmpty { try Keys.save(modelKey, c) }
              }
              if draft.dual {
                let c = try draft.decision.connection(decision: true)
                if !decisionKey.isEmpty { try Keys.save(decisionKey, c) }
              }
              ui.stop()
              try ui.bridge.set(draft.mcp)
              ui.config = draft
              draft.save()
              modelKey = ""
              decisionKey = ""
              status = String(localized: "Saved")
            } catch { status = error.localizedDescription }
          }
          Button("Forget keys") {
            do {
              try Keys.forgetAll()
              modelKey = ""
              decisionKey = ""
              status = String(localized: "Removed")
            } catch { status = error.localizedDescription }
          }
        }
        Text(status)
      }.formStyle(.grouped).tabItem { Text("Connections") }.tag(Controller.SettingsTab.connections)
      VStack(alignment: .leading, spacing: 16) {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
          VStack(spacing: 14) {
            permission("Screen Recording", CGPreflightScreenCaptureAccess(), "ScreenCapture") {
              CGRequestScreenCaptureAccess()
            }
            permission("Accessibility", AXIsProcessTrusted(), "Accessibility") {
              _ = AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            }
            permission("Input Monitoring", CGPreflightListenEventAccess(), "ListenEvent") {
              CGRequestListenEventAccess()
            }
            GroupBox("Voice (optional)") {
              VStack(spacing: 14) {
                permission(
                  "Microphone", AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                  "Microphone"
                ) { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                permission(
                  "Speech", SFSpeechRecognizer.authorizationStatus() == .authorized,
                  "SpeechRecognition"
                ) { SFSpeechRecognizer.requestAuthorization { _ in } }
              }.padding(8)
            }
          }
        }
        Button("Retry input monitor") { ui.monitor.start() }
        Picker("Speech", selection: $draft.language) {
          Text("中文").tag("zh-CN")
          Text("English").tag("en-US")
        }.onChange(of: draft.language) {
          ui.config.language = draft.language
          ui.config.save()
        }
        Button("Install on-device speech") {
          Task {
            do {
              try await Voice.install(draft.language)
              status = String(localized: "Installed")
            } catch { status = error.localizedDescription }
          }
        }
        Text(status)
      }.padding().tabItem { Text("Permissions") }.tag(Controller.SettingsTab.permissions)
      List(Array(ui.log.enumerated()), id: \.offset) { Text($0.element) }.tabItem {
        Text("Activity")
      }.tag(Controller.SettingsTab.activity)
    }.padding().frame(width: 530, height: 650)
  }
  func permission(
    _ title: LocalizedStringKey, _ granted: Bool, _ path: String, _ request: @escaping () -> Void
  ) -> some View {
    HStack {
      Image(systemName: granted ? "checkmark.circle.fill" : "circle").foregroundStyle(
        granted ? .green : .secondary)
      Text(title)
      Spacer()
      Button("Open") {
        if !granted { request() }
        if let url = URL(
          string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + path)
        {
          NSWorkspace.shared.open(url)
        }
      }
    }
  }
}
