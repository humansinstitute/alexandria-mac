import SwiftUI
#if !targetEnvironment(macCatalyst)
import VisionKit
import AVFoundation
#endif

struct WorkspaceConnectionScreen: View {
    let identity: Identity
    var previousOrigin = ""
    var previousWorkspace: Workspace?
    let onConnect: (VerifiedWorkspaceConnection, String) async throws -> Void
    init(identity: Identity, previousOrigin: String = "", previousWorkspace: Workspace? = nil, initialInput: String = "", onConnect: @escaping (VerifiedWorkspaceConnection,String) async throws -> Void) {
        self.identity = identity; self.previousOrigin = previousOrigin; self.previousWorkspace = previousWorkspace
        self.onConnect = onConnect; _input = State(initialValue:initialInput)
    }
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var preview: WorkspaceConnection?
    @State private var verified: VerifiedWorkspaceConnection?
    @State private var chooseHTTPS = false
    #if !targetEnvironment(macCatalyst)
    @State private var scanning = false
    #endif
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Form {
            Section("Your identity") {
                Text(identity.npub).font(.caption.monospaced()).textSelection(.enabled)
                Text("Use your own identity. A connection code does not grant workspace membership; ask the owner to invite this identity.").font(.caption)
            }
            Section("Workspace connection v3") {
                TextEditor(text:$input).frame(minHeight:110).font(.caption.monospaced()).accessibilityIdentifier("workspaceConnectionInput")
                Button("Preview connection") {
                    do {
                        preview = try WorkspaceConnection.parse(input); verified = nil; chooseHTTPS = false; error = nil
                    } catch { self.error = error.localizedDescription; preview = nil; verified = nil }
                }.disabled(busy)
                #if !targetEnvironment(macCatalyst)
                Button("Scan QR") { Task { await requestCamera() } }.disabled(busy)
                #endif
                Text("Paste the complete nstack:workspace:v3: code from Tower's workspace connection screen. Preview does not create a workspace, grant access or enable Alexandria.").font(.caption).foregroundStyle(.secondary)
            }
            if let preview {
                Section("Compare with the trusted QR source") {
                    Text(preview.name ?? "Workspace").font(.headline)
                    LabeledContent("Workspace",value:preview.workspaceID).font(.caption)
                    Text("Tower service").font(.caption.bold())
                    Text(preview.service).font(.caption.monospaced()).textSelection(.enabled)
                    Text("Workspace authority").font(.caption.bold())
                    Text(preview.authority).font(.caption.monospaced()).textSelection(.enabled)
                    Text("A valid signature binds this metadata to a key. Compare these identities with a trusted source before connecting.").font(.caption)
                }
                Section("Choose an advertised transport") {
                    if let https = preview.https {
                        Toggle("Use HTTPS",isOn:$chooseHTTPS)
                        Text(https).textSelection(.enabled)
                        if preview.preferred == "fips" { Text("This connection prefers FIPS. HTTPS is a separate explicit choice; it is never selected as a fallback.").font(.caption) }
                        Button("Verify my workspace access") { Task { await verify(preview) } }.disabled(!chooseHTTPS || busy)
                    }
                    if preview.hasFIPS { Text("FIPS is advertised, but the Android shared-provider transport is unavailable on iOS. This app does not route FIPS through HTTPS or a proxy.").font(.caption).foregroundStyle(.secondary) }
                    if preview.https == nil { Text("Ask the workspace owner for an HTTPS connection if one is supported.").font(.caption) }
                }
            }
            if let verified, let origin = preview?.https {
                Section("Access verified — separate app consent") {
                    Text("Allow Alexandria to use its existing app namespace in this workspace. This can register Alexandria if permitted. It does not make your private library or reading notes visible to members.")
                    Text("Workspace: \(verified.workspace.label)").font(.headline)
                    Button("Allow and connect") {
                        Task {
                            busy = true; defer { busy = false }
                            do { try await onConnect(verified,origin); dismiss() }
                            catch { self.error = error.localizedDescription }
                        }
                    }.disabled(busy || !chooseHTTPS)
                }
            }
            if busy { ProgressView("Checking connection…") }
            if let error { Section { Text(error).foregroundStyle(.red).accessibilityIdentifier("workspaceConnectionError") } }
        }
        .navigationTitle("Workspace code")
        .toolbar { ToolbarItem(placement:.cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) } }
        .onChange(of:input) { preview = nil; verified = nil; chooseHTTPS = false }
        .onChange(of:chooseHTTPS) { verified = nil }
        #if !targetEnvironment(macCatalyst)
        .sheet(isPresented:$scanning) {
            NavigationStack {
                WorkspaceQRScanner(onCode: { code in input = code; scanning = false }, onError: { message in scanning = false; error = message })
                    .ignoresSafeArea(edges:.bottom)
                    .navigationTitle("Scan workspace QR")
                    .toolbar { ToolbarItem(placement:.cancellationAction) { Button("Cancel") { scanning = false } } }
            }
        }
        #endif
    }
    private func verify(_ connection: WorkspaceConnection) async {
        busy = true; verified = nil; error = nil; defer { busy = false }
        do {
            guard chooseHTTPS, let origin = connection.https else { return }
            try connection.checkPins(origin:previousOrigin,workspaceID:previousWorkspace?.id,service:previousWorkspace?.service,authority:previousWorkspace?.authority)
            let api = try Tower(origin:origin,identity:identity)
            verified = try await connection.verifyHTTPS(using:api)
        } catch { self.error = error.localizedDescription }
    }
    #if !targetEnvironment(macCatalyst)
    private func requestCamera() async {
        guard DataScannerViewController.isSupported else { error = "QR scanning is unavailable on this device. Use your camera app and paste the code."; return }
        guard Bundle.main.object(forInfoDictionaryKey:"NSCameraUsageDescription") != nil else { error = "Camera scanning is unavailable in this build. Paste the workspace code."; return }
        let allowed = await AVCaptureDevice.requestAccess(for:.video)
        guard allowed, DataScannerViewController.isAvailable else { error = "Camera access is unavailable. Paste the workspace code or enable camera access in Settings."; return }
        scanning = true
    }
    #endif
}

#if !targetEnvironment(macCatalyst)
private struct WorkspaceQRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onCode:onCode,onError:onError) }
    func makeUIViewController(context:Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes:[.barcode(symbologies:[.qr])],qualityLevel:.balanced,recognizesMultipleItems:false,isHighFrameRateTrackingEnabled:false,isPinchToZoomEnabled:true,isGuidanceEnabled:true,isHighlightingEnabled:true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { DispatchQueue.main.async { onError("Camera scanning could not start. Paste the workspace code. " + error.localizedDescription) } }
        return scanner
    }
    func updateUIViewController(_ controller:DataScannerViewController,context:Context) {}
    static func dismantleUIViewController(_ controller:DataScannerViewController,coordinator:Coordinator) { controller.stopScanning() }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        let onError: (String) -> Void
        var accepted = false
        init(onCode:@escaping (String)->Void,onError:@escaping (String)->Void) { self.onCode = onCode; self.onError = onError }
        func dataScanner(_ scanner:DataScannerViewController,becameUnavailableWithError error:DataScannerViewController.ScanningUnavailable) {
            scanner.stopScanning(); onError("Camera scanning became unavailable. Paste the workspace code.")
        }
        func dataScanner(_ scanner:DataScannerViewController,didAdd addedItems:[RecognizedItem],allItems:[RecognizedItem]) {
            guard !accepted else { return }
            for item in addedItems {
                if case .barcode(let code) = item, let text = code.payloadStringValue, text.hasPrefix(WorkspaceConnection.prefix) {
                    accepted = true; scanner.stopScanning(); onCode(text); return
                }
            }
        }
    }
}
#endif
