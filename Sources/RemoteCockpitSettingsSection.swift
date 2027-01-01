import SwiftUI
import AppKit
import CoreImage

let remoteCockpitTitle = "Remote Cockpit"

let remoteCockpitFootnote = "A web page for checking on this Mac, starting a session, or letting it sleep. Anyone with the link or the QR code can use it, so treat them like a password. It can't wake a Mac that is already asleep."

func remoteCockpitBindTitle(_ mode: RemoteCockpitConfig.BindMode) -> String {
    switch mode {
    case .loopback: return "This Mac only"
    case .tailscale: return "Tailscale"
    }
}

/// Nil when the text is a port the agent can use.
func remoteCockpitPortProblem(_ text: String) -> String? {
    let range = RemoteCockpitConfig.allowedPorts
    guard let port = UInt16(text), range.contains(port) else {
        return "Enter a port from \(range.lowerBound) to \(range.upperBound)."
    }
    return nil
}

/// Sharp at any size, because it is scaled up in whole modules before it is an
/// image at all.
func qrCodeImage(for text: String) -> NSImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let code = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
          let image = CIContext().createCGImage(code, from: code.extent) else { return nil }
    return NSImage(cgImage: image, size: code.extent.size)
}

/// Settings → CLI & Advanced → Remote Cockpit. Writes the configuration and the
/// token; the agent does the listening, and notices within seconds.
struct RemoteCockpitSettingsSection: View {
    @State private var config = RemoteCockpitStore.load()
    @State private var portText = String(RemoteCockpitStore.load().port)
    @State private var token: String?
    @State private var interfaces: [InterfaceAddress] = []
    @State private var problem: String?
    @State private var showsCode = false
    @State private var copied = false
    @State private var confirmsRegenerating = false

    private let tokens: RemoteCockpitTokenStoring = KeychainSecretStore()

    private var address: String? { config.bindAddress(among: interfaces) }

    private var url: String? {
        guard let address, let token else { return nil }
        return RemoteCockpitConfig.url(address: address, port: config.port, token: token)
    }

    var body: some View {
        Section {
            Toggle("Enable remote cockpit", isOn: Binding(get: { config.enabled }, set: setEnabled))
            Picker("Reachable from", selection: $config.bindMode) {
                ForEach(RemoteCockpitConfig.BindMode.allCases) { Text(remoteCockpitBindTitle($0)).tag($0) }
            }
            LabeledContent("Port") {
                TextField("Port", text: $portText)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
            }
            if let problem = remoteCockpitPortProblem(portText) ?? problem {
                Text(problem).settingsFootnote()
            }

            if config.enabled {
                if let address {
                    // Without the token, so that it isn't on screen all the time.
                    LabeledContent("Address", value: "http://\(address):\(String(config.port))")
                } else {
                    Text("Tailscale isn't connected on this Mac. The page will be available once it is.")
                        .settingsFootnote()
                }
                HStack {
                    Button(copied ? "Copied" : "Copy URL", action: copy)
                        .disabled(url == nil)
                    // A phone can't reach a page that only this Mac can.
                    if config.bindMode == .tailscale {
                        Button(showsCode ? "Hide QR Code" : "Show QR Code") { showsCode.toggle() }
                            .disabled(url == nil)
                    }
                    Button("Regenerate Token…") { confirmsRegenerating = true }
                }
                if showsCode, config.bindMode == .tailscale, let url, let code = qrCodeImage(for: url) {
                    Image(nsImage: code)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("QR code that opens the remote cockpit")
                }
            }
        } header: {
            Text(remoteCockpitTitle)
        } footer: {
            Text(remoteCockpitFootnote).settingsFootnote()
        }
        .onAppear {
            interfaces = currentInterfaceAddresses()
            if config.enabled { loadToken() }
        }
        .onDisappear { showsCode = false }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
                interfaces = currentInterfaceAddresses()
            }
        .onChange(of: config) {
            RemoteCockpitStore.save($0)
            copied = false
        }
        .onChange(of: portText) { text in
            if remoteCockpitPortProblem(text) == nil, let port = UInt16(text) { config.port = port }
        }
        .confirmationDialog("Replace the token?", isPresented: $confirmsRegenerating) {
            Button("Replace", role: .destructive, action: regenerate)
        } message: {
            Text("Every phone and browser already connected will need the new link.")
        }
    }

    /// Off the main thread, since macOS may put up a dialog first.
    private func loadToken() {
        let tokens = tokens
        Task {
            let result = await Task.detached { Result { try tokens.cockpitToken() } }.value
            switch result {
            case .success(let found?): token = found
            case .success(nil): problem = "The token is missing. Regenerate it."
            case .failure(let error): problem = Self.message(error)
            }
        }
    }

    private func setEnabled(_ isOn: Bool) {
        problem = nil
        guard isOn else {
            config.enabled = false
            showsCode = false
            return
        }
        // Nothing is switched on until there is a token to ask for.
        let tokens = tokens
        Task {
            let result = await Task.detached {
                Result { () -> String in
                    if let existing = try tokens.cockpitToken() { return existing }
                    let new = RemoteCockpitToken.generate()
                    try tokens.saveCockpitToken(new)
                    return new
                }
            }.value
            switch result {
            case .success(let ready):
                token = ready
                config.enabled = true
            case .failure(let error):
                problem = Self.message(error)
            }
        }
    }

    private func regenerate() {
        let new = RemoteCockpitToken.generate()
        do {
            try tokens.saveCockpitToken(new)
            token = new
            problem = nil
            config.tokenVersion += 1
        } catch {
            problem = Self.message(error)
        }
    }

    private func copy() {
        guard let url else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url, forType: .string)
        // Asks clipboard managers not to keep it.
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        copied = true
    }

    private static func message(_ error: Error) -> String {
        (error as? KeychainSecretStore.Failure)?.message ?? error.localizedDescription
    }
}
