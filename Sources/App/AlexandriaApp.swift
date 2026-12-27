import SwiftUI
import UniformTypeIdentifiers

@main struct AlexandriaApp: App {
    @StateObject private var model = LibraryModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView(model:model)
                .task { await model.enrichMetadata() }
                .alert("Alexandria",isPresented:Binding(get:{model.error != nil},set:{if !$0 {model.error = nil}})) { Button("OK"){model.error = nil} } message: { Text(model.error ?? "") }
                .alert("Authorize external signer",isPresented:Binding(get:{model.signerAuthorizationURL != nil},set:{if !$0 {model.signerAuthorizationURL = nil}})) {
                    Button("Open signer authorization") { if let url = model.signerAuthorizationURL { UIApplication.shared.open(url) }; model.signerAuthorizationURL = nil }
                    Button("Cancel",role:.cancel) { model.signerAuthorizationURL = nil }
                } message: { Text(model.signerAuthorizationURL?.host ?? "Your signer requests approval in its website.") }
                .onOpenURL { url in
                    if url.absoluteString.hasPrefix(WorkspaceConnection.prefix) { model.pendingConnection = url.absoluteString }
                    else { model.receiveEPUBs(.success([url])) }
                }
                .onChange(of:phase) { if phase == .active { Task { await model.sync(); model.runTransfers() } } }
        }
    }
}
struct RootView: View {
    @State private var hint = NoticeVisibility()
    @State private var summary = NoticeVisibility()
    @ObservedObject var model: LibraryModel
    #if targetEnvironment(macCatalyst)
    @State private var editing: Book?
    @State private var editTitle = ""
    @State private var editAuthors = ""
    @State private var confirmBatch = false
    @StateObject private var picker = EPUBPicker()
    @State private var order: ShelfSort = .recent
    #endif
    @State private var selectedTab = "Library"
    @State private var importing = false
    @State private var query = ""
    @State private var folderContext: UUID?
    @State private var folderImporting = false
    @State private var manifestImporting = false
    @State private var sharingBook: Book?
    var body: some View {
        Group {
        #if targetEnvironment(macCatalyst)
        desktop
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                guard !importing, model.receiveDroppedEPUBs(urls) else { return false }
                selectedTab = "Library"
                return true
            }
        #else
        TabView(selection:$selectedTab) {
            Group { NavigationStack {
                List {
                    if model.disk.books.isEmpty {
                        ContentUnavailableView("Your private library",systemImage:"books.vertical",description:Text("Add a DRM-free EPUB to read offline. Connect NStack when you want your private library and reading state on other devices."))
                        Button("Add EPUB"){importing = true}
                    }
                    ForEach(model.disk.books.filter{query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)}) { book in
                        NavigationLink { ReaderScreen(book:book,model:model) } label: {
                            HStack(spacing:16) {
                                Group {
                                    if let name = book.coverFilename, let image = UIImage(contentsOfFile:model.directory.appendingPathComponent(name).path) { Image(uiImage:image).resizable().scaledToFit() }
                                    else { Image(systemName:"book.closed.fill").font(.largeTitle).foregroundStyle(.brown) }
                                }.frame(width:48,height:66).background(.brown.opacity(0.08),in:RoundedRectangle(cornerRadius:5))
                                VStack(alignment:.leading,spacing:5) {
                                    Text(book.title).font(.headline); Text(book.authors.joined(separator:", ")).font(.subheadline).foregroundStyle(.secondary)
                                    if let progress = model.disk.reading.books[book.id]?.position?.progression { ProgressView(value:progress); Text("\(Int(progress*100))% read").font(.caption).foregroundStyle(.secondary) }
                                }
                            }.padding(.vertical,6)
                        }.contextMenu {
                            Button("Upload to private NStack library") { do { try model.enqueueUpload(book) } catch { model.error = error.localizedDescription } }
                            Button("Share EPUB…") { sharingBook = book }
                        }
                    }
                }.navigationTitle("Alexandria").searchable(text:$query,prompt:"Find a book")
                .toolbar { Menu { Button("Add EPUBs") { importing = true }; Button("Import folder") { folderContext = model.contextID; folderImporting = true }; Button("Import library manifest") { manifestImporting = true } } label:{Label("Import",systemImage:"plus")} }
            }.id(model.identity?.publicKey ?? "offline") }.tabItem { Label("Library",systemImage:"books.vertical") }.tag("Library")
            Group { NavigationStack { SocialScreen(model:model) }.id((model.identity?.publicKey ?? "local") + model.disk.origin + (model.disk.workspace?.id ?? "")) }.tabItem { Label("Social",systemImage:"person.2") }.tag("Social")
            NavigationStack { NStackScreen(model:model) }.tabItem { Label("NStack",systemImage:"externaldrive.badge.icloud") }.tag("NStack")
            NavigationStack { SettingsScreen(model:model) }.tabItem { Label("Settings",systemImage:"gear") }.tag("Settings")
        }.tint(.brown)
        #endif
        }
        #if DEBUG && targetEnvironment(simulator)
        .task {
            if let encoded = ProcessInfo.processInfo.environment["ALEXANDRIA_SIMULATOR_EPUB"], let bytes = Data(base64Encoded:encoded) {
                let temporary = model.directory.appendingPathComponent("ui-test-import.epub")
                do {
                    try bytes.write(to:temporary); defer { try? FileManager.default.removeItem(at:temporary) }
                    _ = try await model.importBook(temporary)
                } catch { model.error = error.localizedDescription }
            }
        }
        #endif
        .sheet(isPresented:Binding(get:{model.pendingConnection != nil},set:{if !$0 {model.pendingConnection = nil}})) {
            if let identity = model.identity { WorkspaceConnectionScreen(identity:identity,previousOrigin:model.disk.origin,previousWorkspace:model.disk.workspace,initialInput:model.pendingConnection ?? "",onConnect: { verified, origin in try await model.connectVerified(verified,origin:origin); model.pendingConnection = nil }) }
            else { Text("Sign in with your own identity in Settings, then reopen the workspace connection.").padding() }
        }
        .sheet(item:$model.passageDraft) { draft in NavigationStack { PublicPassageScreen(book:draft.book,text:draft.text,model:model).toolbar { Button("Done") { model.passageDraft = nil } } } }
        .sheet(item:$sharingBook) { book in NavigationStack { BookShareScreen(book:book,model:model) } }
        .fileImporter(isPresented:$folderImporting,allowedContentTypes:[.folder]) { result in
            guard !model.busy else { model.importReport = "Library busy. Select the folder again when finished."; return }
            let selection = folderContext
            model.perform {
                guard selection == model.contextID else {
                    model.importReport = "Library changed. Check your workspace and select the folder again."
                    return
                }
                try await model.importFolder(result.get())
            }
        }
        .fileImporter(isPresented:$manifestImporting,allowedContentTypes:[.json]) { result in model.perform { try await model.importManifest(result.get()) } }
        .overlay(alignment:.top) { if model.busy { ProgressView().padding().background(.regularMaterial,in:Capsule()) } }
        #if !targetEnvironment(macCatalyst)
        .fileImporter(isPresented:$importing,allowedContentTypes:[.epub],allowsMultipleSelection:true) { result in
            model.receiveEPUBs(result)
        }
        #endif
        .onChange(of:model.importReport) { report in
            if report != nil { query = "" }
        }
        #if !targetEnvironment(macCatalyst)
        .alert("EPUB import",isPresented:Binding(get:{model.importReport != nil && !importing},set:{if !$0 {model.importReport = nil}})) {
            Button("OK",role:.cancel) {}
        } message: { Text(model.importReport ?? "") }
        #endif
    }
}

struct SettingsScreen: View {
    @ObservedObject var model: LibraryModel
    @State private var secret = ""
    @State private var backup = false
    @State private var showImport = false
    @State private var bunker = ""
    @State private var connectingSigner = false
    var body: some View {
        Form {
            #if targetEnvironment(macCatalyst)
            NavigationLink("Diagnostics") { DiagnosticsScreen() }
            #endif
            Section("Your identity") {
                if let identity = model.identity {
                    Text(identity.npub).font(.caption).textSelection(.enabled)
                    Text("Secured in this device’s Keychain. Each family member must use their own identity.")
                    Button("Secure backup guidance") { backup = true }
                    ForEach(model.accounts,id:\.self) { key in
                        if key != identity.publicKey { Button("Switch to " + String((NostrKeys.npub(publicKeyHex:key) ?? key).prefix(20)) + "…") { do { try model.switchAccount(key) } catch { model.error = error.localizedDescription } } }
                    }
                }
                SecureField("Import nsec or secret hex",text:$secret).textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button("Import and switch identity") { do { try model.signIn(secret); secret = "" } catch { model.error = error.localizedDescription; secret = "" } }
                Button("Create a new identity") { do { try model.createIdentity(); backup = true } catch { model.error = error.localizedDescription } }
                TextField("bunker:// external signer connection",text:$bunker).textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button(connectingSigner ? "Waiting for signer…" : "Connect NIP-46 signer") {
                    connectingSigner = true
                    Task { defer { connectingSigner = false }; do { try await model.signInRemote(bunker); bunker = "" } catch { model.error = error.localizedDescription } }
                }.disabled(connectingSigner || bunker.isEmpty)
                Text("Approve connection, signing and encryption in your NIP-46 signer. The signer retains your secret key; Alexandria stores only its own encrypted transport session in Keychain.").font(.caption)
                Text("Switching preserves each identity’s downloaded books and private reading data. Wait for active transfers before switching.").font(.caption)
            }
            Section("Privacy") {
                Text("Progress, notes, bookmarks and private highlights are encrypted to your own identity. Social publishing always requires an explicit audience.")
                Text("Private EPUB storage uses Tower ACLs; the operator and workspace owner may access it. Sharing a workspace does not share your library.")
                Text("Downloaded copies cannot be recalled by revoking a shared URL.")
            }
            Section("iOS platform support") {
                Text("Amber’s Android NIP-55 intents and the Android shared FIPS provider do not run on iOS. HTTPS connections are supported. NIP-46 remote signers can connect with a bunker URL; signer permissions and availability are required.")
                Text("Transfers run while Alexandria is active. iOS may suspend or stop work in the background; interrupted transfers remain listed for retry and restart from the beginning.")
            }
        }.navigationTitle("Settings")
        .sheet(isPresented:$backup) { NavigationStack { Form {
            Text("Keep a private backup in a trusted password manager or securely stored offline. Anyone with this secret can act as you. Never send it to family members, support, chat or a workspace owner. Create a separate identity for your son.")
            Text("Keychain is device-only and the library is excluded from device backup. Losing this device without a key backup can make encrypted state inaccessible.")
            if let identity = model.identity, !identity.isRemote { DisclosureGroup("Reveal secret for secure backup") { Text(identity.backupSecret()).font(.system(.caption,design:.monospaced)).textSelection(.enabled).privacySensitive() } }
        }.navigationTitle("Back up your identity").toolbar { Button("Done") { backup = false } } } }
    }
}
struct NoticeVisibility {
    private var hidden: String?
    mutating func dismiss(_ key: String) { hidden = key }
    func shows(_ key: String) -> Bool { hidden != key }
}

private struct Notice<Content: View>: View {
    let label: String
    let dismiss: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
            Button(action: dismiss) {
                Image(systemName: "xmark").frame(width: 32, height: 32)
            }.accessibilityLabel("Dismiss " + label)
        }.font(.callout)
    }
}

private struct WorkspacePanel<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(.title2, design: .serif).weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(22)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.primary.opacity(0.09)))
    }
}

struct NStackScreen: View {
    @ObservedObject var model: LibraryModel
    @State private var origin = ""
    @State private var direct = false
    @State private var connection = false
    @State private var invitee = ""
    @State private var inviteConfirmation = false
    @State private var syncNotice = NoticeVisibility()
    @State private var recoverQueue = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label("NStack", systemImage: "externaldrive.badge.icloud")
                    .font(.system(.largeTitle, design: .serif).bold())
                    .accessibilityAddTraits(.isHeader)
                if let message = model.uploadNotice {
                    Notice(label: "upload notice", dismiss: { model.uploadNotice = nil }) {
                        Text(message)
                    }
                }
                if let w = model.disk.workspace {
                    WorkspacePanel(title: w.label) {
                        Label("Private workspace", systemImage: "lock.fill").font(.caption.bold())
                            .foregroundStyle(.secondary)
                        if syncNotice.shows(model.status) {
                            Notice(label: "sync status", dismiss: { syncNotice.dismiss(model.status) }) {
                                Text(model.status).textSelection(.enabled)
                            }
                        }
                        Button("Refresh library and sync") { model.perform { try await model.refresh() } }
                            #if targetEnvironment(macCatalyst)
                            .foregroundStyle(Color(red: 0.083, green: 0.073, blue: 0.063))
                            #endif
                            .buttonStyle(.borderedProminent)
                        #if targetEnvironment(macCatalyst)
                            MissingUploadButton(model: model)
                        #endif
                        NavigationLink("Import old channel library") { LegacyLibraryScreen(model: model) }
                        DisclosureGroup("Members and connection") {

                            Text(
                                "Private reading state is kept separately per connection. Disconnect restores your offline reading state; downloaded books remain available."
                            ).font(.caption)
                            TextField("Family member’s own npub", text: $invitee).textInputAutocapitalization(
                                .never
                            ).autocorrectionDisabled()
                            Button("Add workspace member…") { inviteConfirmation = true }.disabled(
                                invitee.isEmpty)
                            Text(
                                "Requires workspace invite permission. This grants workspace membership immediately, and does not share private books or reading state."
                            ).font(.caption)
                            Button("Disconnect workspace") {
                                do { try model.disconnect() } catch { model.error = error.localizedDescription }
                            }
                        }
                        Text(
                            "Upload a local book from its library context menu. Downloads are verified by SHA-256 before installation."
                        ).font(.caption)
                    }
                }
                if model.transferLoadFailure {
                    WorkspacePanel(title: "Transfer recovery") {
                        Text(
                            "The saved queue could not be read and has been preserved. Archive it before starting an empty queue. This does not remove books, notes or reading progress. Prepared objects in the archive may require later cleanup."
                        ).font(.caption)
                        Button("Archive damaged queue and start empty…") { recoverQueue = true }
                    }
                }
                if !model.transferRecoveryFiles.isEmpty {
                    WorkspacePanel(title: "Archived queue") {
                        Text(
                            "Recovery files contain private transfer metadata. Export only to a trusted private location."
                        ).font(.caption)
                        ForEach(model.transferRecoveryFiles, id: \.self) { url in
                            ShareLink(item: url) { Text("Export " + url.lastPathComponent) }
                        }
                    }
                }
                if model.transfers.contains(where: {
                    $0.workspace == model.disk.workspace && $0.origin == model.disk.origin
                }) {
                    WorkspacePanel(title: "Transfers") {
                        ForEach(
                            model.transfers.filter {
                                $0.workspace == model.disk.workspace && $0.origin == model.disk.origin
                            }
                        ) { item in
                            VStack(alignment: .leading) {
                                Text(item.title); Text(item.direction + " · " + item.state).font(.caption)
                                if item.state == "Transferring" {
                                    if item.fraction > 0 {
                                        ProgressView(value: item.fraction);
                                        Text(
                                            "\(Int(item.fraction*100))% \(item.direction == "Upload" ? "upload request sent" : "received"); verification pending"
                                        ).font(.caption)
                                    } else {
                                        ProgressView("Verifying and transferring…")
                                    }
                                }
                                if let error = item.error { Text(error).font(.caption).foregroundStyle(.red) }
                                HStack {
                                    if item.state == "Queued" || item.state == "Transferring" {
                                        Button("Cancel") { model.cancelTransfer(item.id) }
                                    };
                                    if item.state != "Complete" && item.state != "Transferring" {
                                        Button("Retry") { model.retryTransfer(item.id) }
                                    }
                                }
                            }
                        }
                    }
                }
                WorkspacePanel(title: model.disk.workspace == nil ? "Connect a workspace" : "Other workspaces") {
                    #if targetEnvironment(macCatalyst)
                        Button("Paste workspace connection") { connection = true }.disabled(model.identity == nil)
                    #else
                        Button("Scan QR or paste workspace connection") { connection = true }.disabled(
                            model.identity == nil)
                    #endif
                    if model.identity == nil {
                        Text("Import your Nostr identity in Settings first.").font(.caption)
                    }
                    DisclosureGroup("Connect by server address") {
                        TextField("https://tower.example", text: $origin).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().keyboardType(.URL)
                        Toggle("Allow direct connection without a descriptor", isOn: $direct)
                        Button("Find workspaces") {
                            model.perform { try await model.connect(origin: origin, direct: direct) }
                        }.disabled(model.identity == nil)
                        ForEach(model.workspaces) { w in
                            Button(w.label) { model.perform { try await model.choose(w) } }
                        }

                        Text(
                            "Ask the workspace owner to add your own npub using NStack’s member controls. The current invite API records membership immediately; then find workspaces here. Alexandria cannot grant membership or use another person’s key."
                        ).font(.caption)
                    }
                }
                if model.disk.workspace != nil && !model.remote.isEmpty {
                    WorkspacePanel(title: "Private books") {
                        ForEach(model.remote) { item in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(item.title);
                                    Text(item.authors.joined(separator: ", ")).font(.caption).foregroundStyle(
                                        .secondary)
                                }
                                Spacer()
                                if model.disk.books.contains(where: { $0.id == item.id }) {
                                    Image(systemName: "checkmark.circle").accessibilityLabel("Available offline")
                                } else {
                                    Button("Download") {
                                        do { try model.enqueueDownload(item) } catch {
                                            model.error = error.localizedDescription
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 820)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        #if targetEnvironment(macCatalyst)
            .background(Color(red: 0.083, green: 0.073, blue: 0.063).ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
        #endif
        .confirmationDialog("Archive the damaged queue and start with no pending transfers?",isPresented:$recoverQueue,titleVisibility:.visible) {
            Button("Archive and start empty") { do { try model.recoverTransferQueue() } catch { model.error = error.localizedDescription } }
        }
        .confirmationDialog("Add this identity to the selected workspace now?",isPresented:$inviteConfirmation,titleVisibility:.visible) {
            Button("Record member access") { model.perform {
                guard let workspace = model.disk.workspace, NostrKeys.publicKeyHex(npub:invitee) != nil else { throw AlexandriaError.invalid("Enter the exact member’s public npub") }
                let result = try await model.tower().request("POST",model.tower().base(workspace)+"/invites",body:["invitee_npub":invitee,"role":"member","kind":"human"],app:workspace.app)
                guard let invite = result["invite"] as? [String:Any], invite["status"] as? String == "membership_recorded", invite["npub"] as? String == invitee, invite["workspace_id"] as? String == workspace.id else { throw AlexandriaError.invalid("Membership response could not be verified; check NStack before retrying") }
                model.status = "Membership recorded for the specified identity. They can now discover this workspace."; invitee = ""
            } }
        }
        .sheet(isPresented:$connection) {
            if let identity = model.identity { WorkspaceConnectionScreen(identity:identity,previousOrigin:model.disk.origin,previousWorkspace:model.disk.workspace) { verified, origin in try await model.connectVerified(verified,origin:origin) } }
        }.onAppear { origin = model.disk.origin }
    }
}

#if targetEnvironment(macCatalyst)
private enum ShelfSort: String, CaseIterable {
    case recent = "Recently read", title = "Title", author = "Author"
}

private extension RootView {
    var ink: Color { Color(red:0.083, green:0.073, blue:0.063) }
    var paper: Color { Color(red:0.96, green:0.91, blue:0.83) }
    var peach: Color { Color(red:0.91, green:0.61, blue:0.49) }
    var sage: Color { Color(red:0.63, green:0.76, blue:0.63) }

    var desktop: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 920
            HStack(spacing:0) {
                VStack(alignment:.leading, spacing:8) {
                    Label("Alexandria", systemImage:"books.vertical.fill")
                        .font(.system(size:23, weight:.semibold, design:.serif))
                        .foregroundStyle(peach).padding(12).padding(.bottom,26)
                    destination("Library", "books.vertical")
                    destination("Social", "person.2")
                    destination("NStack", "externaldrive.badge.icloud")
                    Spacer()
                    destination("Settings", "gearshape")
                }
                .labelStyle(DesktopLabel(compact:compact))
                .padding(14).padding(.vertical,18)
                .frame(width:compact ? 82 : 230)
                .background(.white.opacity(0.035))
                Divider()
                ZStack {
                    NavigationStack { shelf }
                        .id(model.identity?.publicKey ?? "offline")
                        .desktopPane(selectedTab == "Library")
                    NavigationStack { SocialScreen(model:model) }
                        .id((model.identity?.publicKey ?? "local") + model.disk.origin + (model.disk.workspace?.id ?? ""))
                        .desktopPane(selectedTab == "Social")
                    NavigationStack { NStackScreen(model:model) }.desktopPane(selectedTab == "NStack")
                    NavigationStack { SettingsScreen(model:model) }.desktopPane(selectedTab == "Settings")
                }
            }
        }
        .background(ink.ignoresSafeArea()).foregroundStyle(paper)
        .preferredColorScheme(.dark).tint(peach)
    }

    func destination(_ name:String, _ symbol:String) -> some View {
        let active = selectedTab == name
        return Button { selectedTab = name } label: {
            Label(name, systemImage:symbol)
                .font(.headline).padding(14).frame(maxWidth:.infinity, alignment:.leading)
                .foregroundStyle(active ? sage : paper.opacity(0.75))
                .background(active ? sage.opacity(0.17) : .clear, in:RoundedRectangle(cornerRadius:12))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(name).accessibilityAddTraits(active ? .isSelected : [])
    }

    func saved(_ book:Book) -> Position? {
        model.disk.reading.books[book.id]?.positions[model.disk.device]
    }

    var shelf: some View {
        let recent = model.disk.books.sorted { a,b in
            guard let first = saved(a) else { return false }
            guard let second = saved(b) else { return true }
            return first.stamp > second.stamp
        }
        let matches = recent.filter {
            query.isEmpty || $0.title.localizedStandardContains(query) || $0.authors.joined(separator:" ").localizedStandardContains(query)
        }
        let books = order == .recent ? matches : matches.sorted {
            sortKey($0).localizedStandardCompare(sortKey($1)) == .orderedAscending
        }
        return VStack(spacing:0) {
            HStack {
                Text("Library").font(.system(size:42, weight:.semibold, design:.serif))
                Spacer()
                Button {
                    let trace = Trace()
                    trace.log(.tap)
                    guard let presenter = picker.anchor?.window?.rootViewController,
                          presenter.presentedViewController == nil else {
                        trace.log(.unavailable)
                        model.importReport = "Could not open the file picker. Try Add EPUB again."
                        return
                    }
                    model.importReport = "Choose EPUB files to add to this Mac…"
                    importing = true
                    let selection = model.contextID
                    let panel = picker.begin(trace: trace) { result in
                        importing = false
                        model.receiveEPUBs(result, trace: trace, selection: selection)
                    }
                    trace.log(.presenting)
                    presenter.present(panel, animated:true) { trace.log(.presented) }
                } label: {
                    Label("Add EPUB", systemImage:"plus").font(.headline).padding(.horizontal,18).padding(.vertical,12)
                        .foregroundStyle(ink).background(peach,in:RoundedRectangle(cornerRadius:12))
                }.buttonStyle(.plain).keyboardShortcut("o")
                .disabled(model.busy || importing)
                .background(PickerAnchor(picker:picker).allowsHitTesting(false))
                Menu {
                    Button("Import folder") { folderContext = model.contextID; folderImporting = true }
                    Button("Import library manifest") { manifestImporting = true }
                } label: { Image(systemName:"ellipsis.circle").font(.title2) }.accessibilityLabel("More import options")
            }.padding(.vertical,24)
                if hint.shows(model.contextID.uuidString) {
                    Notice(label: "import hint", dismiss: { hint.dismiss(model.contextID.uuidString) }) {
                        Text(
                            model.disk.workspace.map {
                                "Add EPUB, folder imports and drops upload privately to " + $0.label
                            } ?? "Offline · Imports stay on this Mac. Connect and reselect to upload."
                        )
                        .font(.caption)
                    }
                }
                if let report = model.importReport {
                VStack(alignment:.leading,spacing:6) {
                    ScrollView {
                        Text(report).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(height:56)
                    HStack {
                        Text("Check Transfers for failures. Reselect the same files or folder to retry.").font(.caption)
                        Spacer()
                        if model.disk.workspace == nil || model.identity == nil {
                            Button("Connect for private upload") { selectedTab = "NStack" }
                        }
                        if !model.busy && !importing {
                            Button("Dismiss") { model.importReport = nil }
                        }
                    }
                }.padding(12).background(paper.opacity(0.09),in:RoundedRectangle(cornerRadius:10))
            }
            uploadSummary
            ScrollView {
                VStack(alignment:.leading, spacing:24) {
                    if query.isEmpty, let book = recent.first(where:{ saved($0) != nil && (saved($0)?.progression ?? 0) < 1 }) {
                        NavigationLink { ReaderScreen(book:book,model:model) } label: {
                            HStack(spacing:24) {
                                cover(book).frame(width:100,height:148)
                                VStack(alignment:.leading,spacing:9) {
                                    Text("CONTINUE READING").font(.caption.bold()).tracking(1.6).foregroundStyle(peach)
                                    metadata(book, featured:true)
                                }.frame(maxWidth:520,alignment:.leading)
                                Spacer(minLength:0)
                                Image(systemName:"arrow.right.circle.fill").font(.largeTitle).foregroundStyle(peach)
                            }.padding(22).background(.black.opacity(0.32),in:RoundedRectangle(cornerRadius:20))
                        }.buttonStyle(.plain)
                    }
                    HStack(spacing:14) {
                        Image(systemName:"magnifyingglass")
                        TextField("Search titles and authors",text:$query).textFieldStyle(.plain)
                        if !query.isEmpty { Button { query = "" } label:{ Image(systemName:"xmark.circle.fill") }.accessibilityLabel("Clear search") }
                        Divider().frame(height:22)
                        Picker("Sort",selection:$order) {
                            ForEach(ShelfSort.allCases,id:\.self) { Text($0.rawValue) }
                        }.labelsHidden().pickerStyle(.menu).fixedSize()
                    }.padding(.horizontal,18).padding(.vertical,10)
                        .overlay(Capsule().stroke(paper.opacity(0.32)))
                    HStack {
                        Button("Upload shown privately (\(books.count))…") { confirmBatch = true }
                            .disabled(books.isEmpty)
                            .confirmationDialog("Upload to private NStack library?", isPresented:$confirmBatch) {
                                Button("Upload \(books.count) to \(model.disk.workspace?.label ?? "NStack")") {
                                    do { try model.enqueueUploads(books) } catch { model.error = error.localizedDescription }
                                }
                            }
                        Spacer()
                        Text(books.count == 1 ? "1 book" : "\(books.count) books").font(.subheadline.bold()).foregroundStyle(sage)
                    }
                    if books.isEmpty {
                        ContentUnavailableView(query.isEmpty ? "Your private library" : "No matches", systemImage:"books.vertical", description:Text(query.isEmpty ? "Add a DRM-free EPUB to read offline." : "Try another title or author."))
                    }
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:150,maximum:220),spacing:24,alignment:.top)],spacing:32) {
                        ForEach(books) { book in
                            NavigationLink { ReaderScreen(book:book,model:model) } label: {
                                VStack(alignment:.leading,spacing:9) {
                                    Color.clear.aspectRatio(0.68,contentMode:.fit).overlay { cover(book) }
                                    metadata(book,featured:false)
                                }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).contextMenu {
                                Button("Upload to private NStack library") {
                                    do { try model.enqueueUpload(book) } catch { model.error = error.localizedDescription }
                                }
                                Button("Edit title and authors…") {
                                    editTitle = book.title
                                    editAuthors = book.authors.joined(separator:"; ")
                                    editing = book
                                }
                                Button("Share EPUB…") { sharingBook = book }
                            }
                        }
                    }
                }.padding(.bottom,40)
            }
        }.padding(.horizontal,32).background(ink.ignoresSafeArea())

    }

        @ViewBuilder var uploadSummary: some View {
            let uploads = model.transfers.filter {
                $0.direction == "Upload" && $0.workspace == model.disk.workspace && $0.origin == model.disk.origin
            }
            let failed = uploads.filter { $0.state == "Failed" || $0.state.hasPrefix("Interrupted") }.count
            VStack(alignment: .leading) {
                if let message = model.uploadNotice {
                    Notice(label: "upload notice", dismiss: { model.uploadNotice = nil }) { Text(message) }
                }
                let key = uploads.map { $0.id + $0.state }.joined(separator: "|")
                if !uploads.isEmpty && summary.shows(key) {
                    Notice(label: "transfer summary", dismiss: { summary.dismiss(key) }) {
                        VStack(alignment: .leading) {
                            if let job = uploads.first(where: { $0.state == "Transferring" }) {
                                Text("Uploading · " + job.title).lineLimit(1)
                                ProgressView(value: job.fraction)
                            }
                            Button(
                                "Transfers · \(uploads.filter { $0.state == "Complete" }.count) complete · \(uploads.filter { $0.state == "Queued" }.count) queued · \(failed) need attention"
                            ) { selectedTab = "NStack" }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .alert("Edit book", isPresented:Binding(get:{ editing != nil },set:{ if !$0 { editing = nil } }), presenting:editing) { book in
            TextField("Title",text:$editTitle)
            TextField("Authors separated by ;",text:$editAuthors)
            Button("Save locally") {
                do { try model.editMetadata(book,title:editTitle,authors:editAuthors) } catch { model.error = error.localizedDescription }
            }
            Button("Cancel",role:.cancel) {}
        } message: { _ in Text("Separate authors with semicolons. Upload again to update NStack.") }
    }

    func sortKey(_ book:Book) -> String {
        order == .author ? book.authors.joined(separator:", ") : book.title
    }

    @ViewBuilder func metadata(_ book:Book, featured:Bool) -> some View {
        Text(book.title).font(.system(size:featured ? 28 : 19,weight:.semibold,design:.serif)).lineLimit(2)
        if !book.authors.isEmpty {
            Text(book.authors.joined(separator:", ")).foregroundStyle(paper.opacity(0.68)).lineLimit(1)
        }
        if let value = saved(book)?.progression {
            ProgressView(value:min(1,max(0,value))).tint(peach)
            Text(value.formatted(.percent) + " read").font(.caption).foregroundStyle(paper.opacity(0.75))
        }
    }

    func cover(_ book:Book) -> some View {
        ZStack {
            sage.opacity(0.16)
            if let file = book.coverFilename, let image = UIImage(contentsOfFile:model.directory.appendingPathComponent(file).path) {
                Image(uiImage:image).resizable().scaledToFit()
            } else {
                VStack(spacing:14) {
                    Image(systemName:"book.closed").foregroundStyle(sage)
                    Text(book.title).font(.system(.headline,design:.serif)).multilineTextAlignment(.center).lineLimit(4)
                }.padding(10)
            }
        }.clipShape(RoundedRectangle(cornerRadius:8)).accessibilityHidden(true)
    }
}

private struct DesktopLabel: LabelStyle {
    let compact: Bool
    func makeBody(configuration:Configuration) -> some View {
        HStack(spacing:12) {
            configuration.icon.frame(width:24)
            if !compact { configuration.title }
        }
    }
}

private extension View {
    func desktopPane(_ active:Bool) -> some View {
        scrollContentBackground(.hidden).background(Color(red:0.083,green:0.073,blue:0.063))
            .opacity(active ? 1 : 0).allowsHitTesting(active).accessibilityHidden(!active)
    }
}
#endif

#if targetEnvironment(macCatalyst)
private struct PickerAnchor: UIViewRepresentable {
    let picker: EPUBPicker
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        picker.anchor = view
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor final class EPUBPicker: NSObject, ObservableObject, UIDocumentPickerDelegate {
    weak var anchor: UIView?
    private weak var current: UIDocumentPickerViewController?
    private var completion: ((Result<[URL],Error>) -> Void)?

    private let traces = NSMapTable<UIDocumentPickerViewController, NSUUID>.weakToStrongObjects()

    func begin(trace: Trace = Trace(), _ completion: @escaping (Result<[URL],Error>) -> Void) -> UIDocumentPickerViewController {
        let panel = UIDocumentPickerViewController(forOpeningContentTypes:[.epub], asCopy:true)
        panel.allowsMultipleSelection = true
        panel.delegate = self
        traces.setObject(trace.id as NSUUID, forKey: panel)
        current = panel
        self.completion = completion
        return panel
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let trace = Trace(id: traces.object(forKey: controller) as UUID? ?? UUID())
        trace.log(urls.isEmpty ? .empty : .selected)
        guard controller === current else { trace.log(.stale); return }
        if urls.isEmpty {
            finishWithoutFiles(controller, result:.success([]))
            return
        }
        finish(.success(urls))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Trace(id: traces.object(forKey: controller) as UUID? ?? UUID()).log(.cancelled)
        finishWithoutFiles(controller, result:.failure(CocoaError(.userCancelled)))
    }

    // Let selected URLs win over dismissal callbacks in the same delivery cycle.
    private func finishWithoutFiles(_ panel: UIDocumentPickerViewController, result: Result<[URL],Error>) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard panel === self.current else {
                Trace(id: self.traces.object(forKey: panel) as UUID? ?? UUID()).log(.stale)
                return
            }
            self.finish(result)
        }
    }

    private func finish(_ result: Result<[URL],Error>) {
        let handler = completion
        current = nil
        completion = nil
        handler?(result)
    }
}
#endif

#if targetEnvironment(macCatalyst)
struct DiagnosticsScreen: View {
    private let log = DiagnosticLog.shared
    @State private var report = ""
    @State private var exporting = false
    @State private var notice = ""

    var body: some View {
        Form {
            Section("Local log location") {
                Text(log.directory.path).textSelection(.enabled)
                Text("events.jsonl and previous.jsonl · 64 KiB each")
            }
            Section {
                Button("Refresh") { refresh() }
                Button("Copy report") {
                    UIPasteboard.general.string = report
                    notice = "Copied"
                }.disabled(report.isEmpty)
                Button("Export report") { exporting = true }.disabled(report.isEmpty)
                Button("Clear logs", role: .destructive) {
                    do { try log.clear(); refresh() }
                    catch { notice = "Could not clear logs." }
                }
                if !notice.isEmpty { Text(notice) }
            }
            Section("Recent activity · newest first") {
                Text(report.isEmpty ? "No events" : report.split(separator: "\n").suffix(60).reversed().joined(separator: "\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .navigationTitle("Diagnostics")
        .onAppear { refresh() }
        .fileExporter(isPresented: $exporting, document: TextFile(text: report),
                      contentType: .plainText, defaultFilename: "Alexandria-Diagnostics") { result in
            if case .failure = result { notice = "Export unsuccessful." }
        }
    }

    private func refresh() {
        do { report = try log.report(); notice = "" }
        catch { report = ""; notice = "Could not read logs." }
    }

    struct TextFile: FileDocument {
        static let readableContentTypes: [UTType] = [.plainText]
        let text: String
        init(text: String) { self.text = text }
        init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            exportWrapper()
        }
        func exportWrapper() -> FileWrapper {
            FileWrapper(regularFileWithContents: Data(text.utf8))
        }
    }
}
#endif

#if targetEnvironment(macCatalyst)
private struct MissingUploadButton: View {
    @ObservedObject var model: LibraryModel
    @State private var plan: MissingBooks?
    @State private var selected = Set<String>()
    var body: some View {
        Button("Upload missing books…") {
            guard model.disk.workspace != nil else {
                model.error = "Connect a workspace in NStack first."
                return
            }
            model.perform {
                let result = try await model.checkMissingBooks()
                if result.books.isEmpty { model.uploadNotice = "No missing local books eligible for this workspace." }
                else { selected = []; plan = result }
            }
        }
        .disabled(model.busy || model.transferTask != nil)
        .sheet(item:$plan) { snapshot in
            VStack(alignment:.leading,spacing:12) {
                Text("Upload missing books").font(.title2.bold())
                Text("Private library · \(snapshot.workspace.label)")
                Text("\(snapshot.origin) · \(snapshot.workspace.id)").font(.caption)
                Text("Local books may come from other workspaces. Choose which EPUBs to send to this destination.")
                List(snapshot.books) { book in
                    Toggle(isOn:Binding(get:{ selected.contains(book.id) },set:{ checked in
                        if checked { selected.insert(book.id) } else { selected.remove(book.id) }
                    })) {
                        Text(book.title)
                        Text(book.authors.joined(separator:", ")).font(.caption)
                    }
                }
                HStack {
                    Button("Cancel") { plan = nil }
                    Spacer()
                    Button("Upload \(selected.count) privately") {
                        do { try model.uploadMissing(snapshot,selected:selected) }
                        catch { model.error = error.localizedDescription }
                        plan = nil
                    }.disabled(selected.isEmpty || model.contextID != snapshot.context)
                }
            }.padding()
        }
    }
}
#endif
