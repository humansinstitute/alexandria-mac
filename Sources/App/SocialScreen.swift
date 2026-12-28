import SwiftUI

struct SocialScreen: View {
    @StateObject private var social: SocialModel
    @ObservedObject var model: LibraryModel
    @State private var tab = "Activity"
    @State private var followSearch = ""
    @State private var followKey = ""
    @State private var groupName = ""
    @State private var groupMembers = ""
    @State private var relayText = ""
    @State private var discoveryName = ""
    @State private var discoverable = false
    @State private var readerSearch = ""
    init(model: LibraryModel) { self.model = model; _social = StateObject(wrappedValue:SocialModel.shared(library:model)) }
    var body: some View {
        ScrollViewReader { proxy in
            List {
                if model.identity == nil { ContentUnavailableView("Your own identity",systemImage:"person.crop.circle",description:Text("Create or import your own identity in Settings. Family members must never share a secret key.")) }
                else {
                    if social.outbox == nil { Section("Sharing recovery required") { Text("Saved sharing data has been preserved. Outgoing publication is disabled."); NavigationLink("Recover sharing safely") { SocialRecoveryScreen(social:social) } } }
                    Section {
                        Picker("Social",selection:$tab) { ForEach(["Activity","Inbox","My shares","People","Sharing"],id:\.self) { Text($0) } }.pickerStyle(.menu).accessibilityIdentifier("socialSection")
                        Text(social.status).font(.caption).foregroundStyle(.secondary)
                        Button("Refresh and retry deliveries") { social.run { try await social.refresh(); if tab == "People" { await social.loadPeople() } } }.disabled(social.busy)
                    }
                    if tab == "Activity" || tab == "Inbox" {
                        NavigationLink("Send a private collection") { CollectionComposer(social:social) }
                        NavigationLink("Shared with me") { ReceivedCollections(social:social) }
                        feed
                    }
                    if tab == "My shares" { shares }
                    if tab == "People" {
                        people(proxy)
                    }
                    if tab == "Sharing" { settings }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .navigationTitle("Social")
        .navigationBarTitleDisplayMode(tab == "People" ? .inline : .automatic)
        .task(id:tab) { if tab == "People" { await social.loadPeople() } }
        .overlay { if social.busy { ProgressView().padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)) } }
        .alert("Sharing",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK") { social.error = nil } } message: { Text(social.error ?? "") }
        .onAppear { relayText = social.local.relays.joined(separator:"\n"); discoverable = social.config.fields["settings"]?.object["value"]?.object["discoverable"] == .bool(true); discoveryName = social.config.fields["settings"]?.object["value"]?.object["discoveryName"]?.string ?? "" }
        .task { social.outboxItems = (try? await social.queue().items()) ?? [] }
    }
    @ViewBuilder var feed: some View {
        Section(tab == "Inbox" ? "Private items addressed to you" : "Book activity and discussion") {
            let entries = social.visibleFeed().filter { tab != "Inbox" || $0.encrypted }
            if entries.isEmpty { Text("No items fetched yet. Refresh after setting up an inbox. Sharing a workspace does not grant access to another person's private library.").foregroundStyle(.secondary) }
            ForEach(entries) { item in
                NavigationLink { SocialItemScreen(item:item,social:social) } label: {
                    VStack(alignment:.leading,spacing:6) {
                        Text(item.title).font(.headline)
                        if item.kind != 15 { Text(item.content).lineLimit(4) }
                        Text((item.encrypted ? "Encrypted · " : "Public · ") + (item.author == model.identity?.publicKey ? "You" : String(item.author.prefix(12)))).font(.caption).foregroundStyle(.secondary)
                        if let status = social.deliveryLabel(item) { Text(status).font(.caption).foregroundStyle(.secondary) }
                    }.padding(.vertical,4)
                }
            }
        }
        Section("Share metadata") {
            NavigationLink("Create and share a shelf") { SocialComposeScreen(social:social,kind:"Shelf") }
            NavigationLink("Share reading activity") { SocialComposeScreen(social:social,kind:"Activity") }
            NavigationLink("Write a review") { SocialComposeScreen(social:social,kind:"Review") }
        }
    }
    @ViewBuilder var shares: some View {
        Section("EPUB copies and links") {
            Text("Revocation stops this publication's URL. Copies already received or downloaded cannot be recalled. Identical bytes published by someone else may remain available.").font(.caption)
            ForEach(social.local.copies) { copy in
                VStack(alignment:.leading,spacing:6) {
                    Text(copy.title).font(.headline); Text(copy.mode + " · " + copy.status).font(.caption)
                    SocialUploadControls(copy:copy,social:social)
                    if let url = copy.url, !copy.revoked {
                        ShareLink(item:url) { Label("Copy or send link",systemImage:"square.and.arrow.up") }
                        Text(copy.mode == "encrypted" ? "Ciphertext link; recipients also need their encrypted file message." : "Anyone with this URL can download the EPUB.").font(.caption)
                    }
                    if copy.objectID != nil && !copy.revoked { Button("Revoke publication",role:.destructive) { social.run { try await social.revoke(copy) } } }
                }
            }
            if social.local.copies.isEmpty { Text("Open a book's share action to create a separate EPUB copy.").foregroundStyle(.secondary) }
        }
        Section("Private drafts and shelves") {
            ForEach(social.config.map(collection:"shelves").keys.sorted(),id:\.self) { id in
                if let value = social.config.map(collection:"shelves")[id], value.object["deleted"] != .bool(true) { NavigationLink(value.object["name"]?.string ?? "Shelf") { SocialComposeScreen(social:social,kind:"Shelf",draftID:id) } }
            }
            ForEach(social.config.map(collection:"reviews").keys.sorted(),id:\.self) { id in
                if let value = social.config.map(collection:"reviews")[id], value.object["deleted"] != .bool(true) { NavigationLink("Review: " + (value.object["bookTitle"]?.string ?? "Book")) { SocialComposeScreen(social:social,kind:"Review",draftID:id) } }
            }
        }
        Section("Shared metadata and public passages") {
            ForEach(social.config.map(collection:"publications").keys.sorted().filter{ !["inbox","follows"].contains($0) && !$0.hasPrefix("retract:") && (social.config.map(collection:"publications")[$0]?.object["withdrawn"] != .bool(true) || social.config.map(collection:"publications")[$0]?.object["retractPending"] == .bool(true)) },id:\.self) { key in
                VStack(alignment:.leading) { Text(social.publicationLabel(key)).font(.caption); Button("Stop sharing / remove public post",role:.destructive) { social.run { try await social.withdraw(key:key); try await social.syncConfig() } } }
            }
        }
        Section("Outbox · actual relay results") {
            Button("Remove completed local queue history") { social.run { try await social.pruneOutbox() } }
            Text("Keeps pending and retryable deliveries. This does not revoke posts or files.").font(.caption)
            ForEach(social.outboxItems) { item in
                VStack(alignment:.leading) {
                    Text(item.label)
                    Text(item.cancelled ? "Cancelled" : "Accepted for \(item.delivered) of \(item.deliveries.count) deliveries · \(item.attempts) attempts").font(.caption).foregroundStyle(.secondary)
                    if let reason = item.holdReason ?? item.lastError { Text(reason).font(.caption) }
                    Button("Retry same signed events") { social.run { try await social.queue().retry(id:item.id); try await social.flush() } }
                }
            }
            if social.outboxItems.isEmpty { Text("No queued delivery on this device") }
        }
    }
    @ViewBuilder func people(_ proxy: ScrollViewProxy) -> some View {
        Section {
            DisclosureGroup("Follow by public key") {
                TextField("Reader npub",text:$followKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Follow") {
                    social.run {
                        try await social.follow(followKey,enabled:true)
                        followKey = ""
                        await social.loadPeople()
                    }
                }.disabled(followKey.isEmpty || social.busy || !social.followsLoaded)
            }
            DisclosureGroup("Create a private group") {
                Text("Only you can see group membership. Adding someone sends nothing.").font(.caption)
                TextField("Group name",text:$groupName)
                GroupSearch(social:social,members:$groupMembers,proxy:proxy)
                DisclosureGroup("Enter public keys manually") {
                    TextField("Members’ npubs, separated by spaces",text:$groupMembers,axis:.vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Button("Create encrypted group") { social.run { try await social.saveGroup(name:groupName,members:groupMembers) } }
            }
            ForEach(social.local.groups) { group in NavigationLink { SocialGroupEditScreen(group:group,social:social) } label: { VStack(alignment:.leading) { Text(group.name); Text("\(group.members.count) members").font(.caption) } } }
        }
        Section("People I follow · \(social.follows.count)") {
            TextField("Search follows by name or public key",text:$followSearch)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if !social.followsLoaded {
                Text("Refresh Social to verify follows before editing or sending.").font(.caption)
            }
            let matches = social.matchingFollows(followSearch)
            if matches.isEmpty {
                Text(followSearch.isEmpty ? "No follows available yet" : "No matching follows").foregroundStyle(.secondary)
            }
            ForEach(matches,id:\.self) { key in
                NavigationLink {
                    CollectionComposer(social:social,recipient:key)
                } label: {
                    FollowLabel(social:social,key:key,action:"Share library privately…")
                }
                .accessibilityIdentifier("shareWithReader")
                .swipeActions(allowsFullSwipe:false) {
                    Button("Unfollow",role:.destructive) { social.run { try await social.follow(key,enabled:false) } }
                }
                .contextMenu {
                    Button("Unfollow",role:.destructive) { social.run { try await social.follow(key,enabled:false) } }
                }
            }
        }
        Section("Find opted-in readers") {
            TextField("Filter discovered readers by name or public identity",text:$readerSearch).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Find opted-in readers on my relays") { social.run { try await social.discoverReaders() } }
            Text("Only people who published an Alexandria reader announcement are listed. This query does not publish or follow anyone.").font(.caption)
            ForEach(social.discoveredReaders.filter{readerSearch.isEmpty || $0.name.localizedCaseInsensitiveContains(readerSearch) || (NostrKeys.npub(publicKeyHex:$0.id) ?? $0.id).localizedCaseInsensitiveContains(readerSearch)}) { reader in
                VStack(alignment:.leading) { Text(reader.name).font(.headline); Text(NostrKeys.npub(publicKeyHex:reader.id) ?? reader.id).font(.caption).textSelection(.enabled); Button("Follow reader") { social.run { if !social.followsLoaded { try await social.refresh() }; try await social.follow(reader.id,enabled:true) } } }
            }
        }
    }
    @ViewBuilder var settings: some View {
        Section("Relays and inbox") {
            TextField("wss://relay.example",text:$relayText,axis:.vertical).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Save relays") {
                do { try social.saveRelays(relayText.split(whereSeparator:{$0.isWhitespace || $0 == ","}).map(String.init)) } catch { social.error = error.localizedDescription }
            }
            Button("Publish my inbox relay list") { social.run { try await social.setInbox() } }
            Text("NIP-17 private messages are sent only to each recipient's advertised inbox. Ask your family member to publish their own inbox list too. Public relay metadata is visible to anyone.").font(.caption)
        }
        Section("Sharing defaults") { NavigationLink("Choose defaults for shelves, activity, reviews and EPUBs") { SocialDefaultsScreen(social:social) }; Text("Every default starts at Only me. A default never publishes an item by itself.").font(.caption) }
        Section("Reader discovery · opt in") {
            Toggle("Find me as an Alexandria reader",isOn:$discoverable)
            TextField("Public display name (optional)",text:$discoveryName)
            Text("Enabling this announces your identity publicly. Turning it off withdraws the announcement and requests deletion; cached copies may remain.").font(.caption)
            Button(discoverable ? "Publish reader discovery" : "Withdraw reader discovery") { social.run { try await social.discover(enabled:discoverable,name:discoveryName) } }
        }
        Section("Privacy") {
            Text("Your reading position, notes, bookmarks and private highlights stay encrypted to your own identity. Publishing a shelf shares book metadata only. Publishing an EPUB always requires a separate confirmation.")
            Text("Recipients are resolved when you share; later group or follow changes do not grant older items to new people or recall existing copies.")
        }
    }
}

struct SocialAudiencePicker: View {
    @Binding var audience: String
    var groups: [SocialGroupRecord]
    var allowPrivate = true
    var body: some View {
        Picker("Audience",selection:$audience) {
            if allowPrivate { Text("Only me · nothing published").tag("private") }
            Text("Public · anyone").tag("public")
            Text("People I follow · encrypted").tag("follows")
            ForEach(groups) { Text("Group: " + $0.name + " · encrypted").tag($0.id) }
        }
    }
}

struct SocialComposeScreen: View {
    @ObservedObject var social: SocialModel
    let kind: String
    var draftID: String? = nil
    @State private var selectedBooks = Set<String>()
    @State private var initialized = false
    @State private var selected = ""
    @State private var name = ""
    @State private var text = ""
    @State private var audience = "private"
    @State private var rating = 0
    @State private var spoiler = false
    @State private var percent = 0
    var body: some View {
        Form {
            Section {
                if kind == "Shelf" { TextField("Shelf name",text:$name); Text("Select books for this shelf. Only metadata is shared; no EPUB is uploaded.").font(.caption); ForEach(social.library.disk.books) { book in Toggle(book.title,isOn:Binding(get:{selectedBooks.contains(book.id)},set:{if $0 {selectedBooks.insert(book.id)} else {selectedBooks.remove(book.id)}})) } }
                else {
                    Picker("Book",selection:$selected) { Text("Choose a book").tag(""); ForEach(social.library.disk.books) { Text($0.title).tag($0.id) } }
                }
                if kind == "Review" {
                    TextField("Your review",text:$text,axis:.vertical).lineLimit(4...12)
                    Picker("Rating",selection:$rating) { Text("No rating").tag(0); ForEach(1...5,id:\.self) { Text("\($0) / 5").tag($0) } }
                    Toggle("Contains spoilers",isOn:$spoiler)
                }
                if kind == "Activity" { Picker("Coarse progress",selection:$percent) { ForEach([0,25,50,75,100],id:\.self) { Text("\($0)%").tag($0) } }; Text("Your exact position and locator are never included.").font(.caption) }
                SocialAudiencePicker(audience:$audience,groups:social.local.groups)
                Text(audience == "public" ? "Anyone can read this metadata, including outside your workspace." : audience == "private" ? "Only me does not publish anything." : "Each selected recipient receives a separate encrypted gift wrap.").font(.caption)
                Button(audience == "public" ? "Publish publicly" : "Share with selected audience") { social.run { try await publish() } }.disabled(social.busy)
            }
        }.navigationTitle(kind).onAppear { loadDraft() }
    }
    func loadDraft() {
        guard !initialized else { return }; initialized = true
        audience = social.defaultAudience(kind == "Shelf" ? "shelf" : kind == "Activity" ? "activity" : "review")
        guard let draftID else { return }
        let collection = kind == "Shelf" ? "shelves" : "reviews"
        guard let o = social.config.map(collection:collection)[draftID]?.object else { return }
        name = o["name"]?.string ?? ""; text = o["text"]?.string ?? ""; rating = Int(o["rating"]?.integer ?? 0); spoiler = o["spoiler"] == .bool(true)
        selectedBooks = Set(o["books"]?.array.compactMap(\.string) ?? [])
        selected = o["book"]?.object["sha256"]?.string ?? social.library.disk.books.first(where:{$0.isbn == o["book"]?.object["isbn"]?.string})?.id ?? ""
        let a = o["audience"]?.object ?? [:]; audience = a["kind"]?.string == "group" ? (a["groupId"]?.string ?? "private") : (a["kind"]?.string ?? audience)
    }
    func publish() async throws {
        if kind == "Shelf" { try await social.saveShelf(name:name,audience:audience,id:draftID,bookIDs:selectedBooks) }
        else {
            guard let book = social.library.disk.books.first(where:{$0.id == selected}) else { throw AlexandriaError.invalid("Choose a book") }
            if kind == "Activity" { try await social.shareActivity(book:book,progress:percent,audience:audience) }
            else { try await social.saveReview(book:book,text:text,rating:rating == 0 ? nil : rating,spoiler:spoiler,audience:audience) }
        }
    }

}

struct SocialItemScreen: View {
    var item: SocialFeedItem
    @ObservedObject var social: SocialModel
    @State private var reply = ""
    var body: some View {
        List {
            Section(item.title) {
                Text(item.encrypted ? "Private encrypted delivery to your identity" : "Public · anyone can read").font(.caption)
                Text(NostrKeys.npub(publicKeyHex:item.author) ?? item.author).font(.caption).textSelection(.enabled)
                if item.kind != 15 { Text(item.content).textSelection(.enabled) }
                if let rating = item.tag("rating") { Text("Rating: " + rating + " / 5") }
                if (item.kind == 15 || item.kind == 1063) && item.author != social.library.identity?.publicKey { Button("Download verified EPUB to my private library") { social.run { try await social.receive(item) } } }
            }
            if item.kind == 1111 {
                Section("Discussion") {
                    ForEach(social.replies(to:item)) { child in
                        NavigationLink { SocialItemScreen(item:child,social:social) } label: { VStack(alignment:.leading) { Text(child.content); Text(String(child.author.prefix(12))).font(.caption) } }
                    }
                    TextField("Reply",text:$reply,axis:.vertical)
                    Text(item.encrypted ? "This reply is encrypted to the author only." : "This reply will be public.").font(.caption)
                    Button(item.encrypted ? "Send private reply" : "Publish reply") { social.run { try await sendReply() } }
                }
            }
        }.navigationTitle("Book discussion")
        .alert("Sharing",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK"){ social.error = nil } } message:{ Text(social.error ?? "") }
    }
    func sendReply() async throws {
        guard let root = item.tag("I"), let ref = SocialBookReference.parse(root) else { throw AlexandriaError.invalid("Missing review book reference") }
        let template = try SocialEvents.reply(ref:ref,parentId:item.id,parentAuthor:item.author,text:reply)
        try await social.enqueue(template,audience:item.encrypted ? "direct" : "public",key:"reply:"+UUID().uuidString,label:"Book reply",directRecipients:item.encrypted ? [item.author] : nil)
        reply = ""
    }
}

struct BookShareScreen: View {
    let book: Book
    @StateObject private var social: SocialModel
    @State private var mode = "encrypted"
    @State private var audience = "private"
    @State private var confirmed = false
    init(book: Book, model: LibraryModel) { self.book = book; _social = StateObject(wrappedValue:SocialModel.shared(library:model)) }
    var body: some View {
        Form {
            Section(book.title) {
                Picker("Share EPUB",selection:$mode) {
                    Text("Private recipients · encrypted EPUB").tag("encrypted")
                    Text("Public · announce to relays").tag("public")
                    Text("Share a link · no relay announcement").tag("link")
                }.accessibilityIdentifier("epubShareMode")
                if mode == "encrypted" {
                    Picker("Recipients",selection:$audience) { Text("Choose recipients").tag("private"); Text("People I follow").tag("follows"); ForEach(social.local.groups) { Text($0.name).tag($0.id) } }.accessibilityIdentifier("epubRecipients")
                    Button("Refresh follows and groups") { social.run { try await social.refresh() } }
                    Text("Only the selected identities can decrypt the EPUB. Each person needs an advertised NIP-17 inbox.").font(.caption)
                } else { Text("Anyone with the URL can download the plaintext EPUB. The URL is not secret access control.").font(.caption) }
                Toggle("I have the right to redistribute this EPUB",isOn:$confirmed).accessibilityIdentifier("redistributionConsent")
                Text("This uploads a separate copy. Your private-library object and personal reading data are not published. Downloaded copies cannot be recalled.").font(.caption)
                Text("Keep Alexandria open for uploads. iOS may suspend work in the background. Saved attempts resume after a refresh; an interrupted PUT restarts the same object upload from the beginning because this storage contract has no byte-range resume. Expired upload authorization requires revoking the old attempt and explicitly starting a new one.").font(.caption)
                Button(mode == "link" ? "Upload and create link" : "Upload and share EPUB") { social.run { try await social.shareBook(book,mode:mode,audience:audience,confirmed:confirmed) } }.disabled(!confirmed || social.busy || (mode == "encrypted" && audience == "private")).accessibilityIdentifier("shareEPUBAction")
            }
            ForEach(social.local.copies.filter{$0.bookHash == book.id}) { copy in
                Section("Share attempt") {
                    Text(copy.status)
                    SocialUploadControls(copy:copy,social:social)
                    if let url = copy.url, !copy.revoked { ShareLink(item:url) { Label("Copy or send link",systemImage:"square.and.arrow.up") }; Text(url).font(.caption).textSelection(.enabled) }
                    if copy.objectID != nil && !copy.revoked { Button("Revoke this publication",role:.destructive) { social.run { try await social.revoke(copy) } } }
                }
            }
        }.navigationTitle("Share EPUB").onAppear { let suggested = social.defaultAudience("file"); if suggested == "public" { mode = "public" } else { audience = suggested } }
        .overlay { if social.busy { ProgressView().padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)) } }
        .alert("Share EPUB",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK"){ social.error = nil } } message:{ Text(social.error ?? "") }
    }
}

struct PublicPassageScreen: View {
    let book: Book
    let text: String
    @StateObject private var social: SocialModel
    @State private var comment = ""
    @State private var published = false
    @State private var includeCover = false
    init(book: Book, text: String, model: LibraryModel) { self.book = book; self.text = text; _social = StateObject(wrappedValue:SocialModel.shared(library:model)) }
    var body: some View {
        Form {
            Section("Exact public quote") { Text(text).textSelection(.enabled); Text(book.title); Text(book.authors.joined(separator:", ")) }
            Section("Optional public comment") { TextField("Comment",text:$comment,axis:.vertical) }
            if book.coverFilename != nil && social.library.disk.workspace != nil { Section { Toggle("Include the book’s cover",isOn:$includeCover); Text("A fresh metadata-free JPEG is uploaded for this post. If upload fails, you can explicitly turn this off and publish without a cover.").font(.caption) } }
            Section("Audience: public · anyone") {
                Text("This publishes this passage as a NIP-84 highlight. Your EPUB, locator, reading position, notes and other highlights are not included.")
                Text("Relays: " + social.local.relays.joined(separator:", ")).font(.caption)
                Button(published ? "Queued · see Social → My shares" : "Publish publicly") {
                    social.run {
                        try await social.publishPassage(book:book,text:text,comment:comment,includeCover:includeCover); published = true
                    }
                }.disabled(social.busy || published)
            }
        }.navigationTitle("Share passage")
        .alert("Public passage",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK"){ social.error = nil } } message:{ Text(social.error ?? "") }
    }
}

struct SocialGroupEditScreen: View {
    let group: SocialGroupRecord
    @ObservedObject var social: SocialModel
    @State private var name = ""
    @State private var members = ""
    var body: some View {
        ScrollViewReader { proxy in
            Form {
                TextField("Group name",text:$name)
                GroupSearch(social:social,members:$members,proxy:proxy)
                DisclosureGroup("Edit public keys manually") {
                    TextField("Public member identities",text:$members,axis:.vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Text("Removing a member prevents queued content and future deliveries to them. It cannot recall anything they already received.").font(.caption)
                Button("Save group changes") { social.run { try await social.saveGroup(name:name,members:members,existing:group) } }
                Button("Delete group",role:.destructive) { social.run { try await social.deleteGroup(group) } }
            }.scrollDismissesKeyboard(.interactively)
        }.navigationTitle("Edit group")
        .onAppear { name = group.name; members = group.members.map{NostrKeys.npub(publicKeyHex:$0) ?? $0}.joined(separator:"\n") }
        .alert("Group",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK"){social.error = nil} } message:{Text(social.error ?? "")}
    }
}

struct SocialDefaultsScreen: View {
    @ObservedObject var social: SocialModel
    @State private var shelf = "private"
    @State private var activity = "private"
    @State private var review = "private"
    @State private var file = "private"
    var body: some View {
        Form {
            Section("Shelves") { SocialAudiencePicker(audience:$shelf,groups:social.local.groups) }
            Section("Reading activity") { SocialAudiencePicker(audience:$activity,groups:social.local.groups) }
            Section("Reviews") { SocialAudiencePicker(audience:$review,groups:social.local.groups) }
            Section("Suggested EPUB audience") { SocialAudiencePicker(audience:$file,groups:social.local.groups); Text("EPUB redistribution always needs its own explicit confirmation.").font(.caption) }
            Button("Save defaults privately") { social.run { try await social.setDefaults(["shelf":shelf,"activity":activity,"review":review,"file":file]) } }
        }.navigationTitle("Sharing defaults")
        .onAppear { shelf = social.defaultAudience("shelf"); activity = social.defaultAudience("activity"); review = social.defaultAudience("review"); file = social.defaultAudience("file") }
        .alert("Sharing defaults",isPresented:Binding(get:{social.error != nil},set:{if !$0 { social.error = nil }})) { Button("OK"){social.error = nil} } message:{Text(social.error ?? "")}
    }
}

struct SocialUploadControls: View {
    let copy: ShareCopy
    @ObservedObject var social: SocialModel
    var body: some View {
        if let attempt = social.local.uploads[copy.id], !attempt.completed, !copy.revoked {
            if social.activeUpload == copy.id {
                if let value = social.uploadProgress { ProgressView(value:value); Text("Upload \(Int(value*100))% · verifying before publication").font(.caption) }
                Button("Cancel upload",role:.destructive) { social.cancelUpload(copy.id) }
            } else {
                Text(attempt.phase).font(.caption)
                Button("Retry saved upload") { social.run { if attempt.mode == "encrypted" && !social.followsLoaded { try await social.refresh() }; if social.local.uploads[copy.id]?.completed != true { try await social.continueShare(copy.id) } } }.disabled(social.busy)
                if !attempt.cancelled { Button("Cancel queued upload",role:.destructive) { social.cancelUpload(copy.id) } }
            }
        }
    }
}

struct SocialRecoveryScreen: View {
    @ObservedObject var social: SocialModel
    @State private var confirm = false
    var body: some View {
        Form {
            Text("Recovery archives and verifies all existing sharing state before starting an empty local sharing queue. Archived queued content will never be sent automatically. Your EPUB library, reading positions, notes and bookmarks are preserved.")
            Text("Already public posts and file copies may still exist. Refresh after recovery to recover storage bookkeeping for revocation; archived records may be needed for older posts.")
            Button("Archive originals and recover sharing",role:.destructive) { confirm = true }.disabled(social.outbox != nil)
            if !social.recoveryFiles.isEmpty {
                Text("Original sharing files were archived on this device. They may contain private sharing history and file decryption material. Export only to a trusted protected location.").font(.caption)
                ForEach(social.recoveryFiles,id:\.self) { file in ShareLink(item:file) { Label("Export archived " + file.lastPathComponent,systemImage:"square.and.arrow.up") } }
                Text(social.status).font(.caption)
            }
        }.navigationTitle("Recover sharing")
        .confirmationDialog("Archive and replace local sharing state?",isPresented:$confirm,titleVisibility:.visible) {
            Button("Archive, then start empty sharing queue",role:.destructive) { do { try social.recoverSharing() } catch { social.error = error.localizedDescription } }
        } message: { Text("All three original files are copied and verified first. Existing queued publications will not be replayed. Library and personal reading data are preserved.") }
        .alert("Sharing recovery",isPresented:Binding(get:{social.error != nil},set:{if !$0 {social.error = nil}})) {Button("OK"){social.error = nil}} message:{Text(social.error ?? "")}
    }
}

private struct CollectionComposer: View {
    @ObservedObject var social: SocialModel
    @State private var scope = "book"
    @State private var source = ""
    @State private var selected = Set<String>()
    @State private var search = ""
    @State private var loadPictures = false
    @State private var profiles = [String:Profile]()
    @State private var review = false
    @State private var pendingPlan: CollectionPlan?

    struct Profile: Decodable {
        var display_name: String?
        var name: String?
        var picture: String?
    }

    var shelves: [(id:String,name:String,books:Set<String>)] {
        social.config.map(collection:"shelves").compactMap { id,value in
            guard value.object["deleted"] != .bool(true), let name = value.object["name"]?.string else { return nil }
            return (id,name,Set(value.object["books"]?.array.compactMap(\.string) ?? []))
        }.sorted { $0.1 < $1.1 }
    }
    var books: [Book] {
        let shelf = shelves.first { $0.id == source }
        var seen = Set<String>()
        return social.library.disk.books.filter {
            seen.insert($0.id).inserted && (scope == "library" || (scope == "book" ? $0.id == source : shelf?.books.contains($0.id) == true))
        }
    }
    let recipient: String?
    init(social: SocialModel, recipient: String? = nil) {
        self.social = social
        self.recipient = recipient
        _scope = State(initialValue:recipient == nil ? "book" : "library")
        _selected = State(initialValue:recipient.map { Set([$0]) } ?? [])
    }
    func name(_ key: String) -> String { social.readerName(key) }
    var people: [String] { social.matchingFollows(search) }

    var body: some View {
        Form {
            if recipient != nil && social.local.unfinishedCollection != nil {
                Text("Finish or forget the interrupted share in Send a private collection first.")
            } else if let plan = social.local.unfinishedCollection {
                Section("Interrupted collection") {
                    Text("\(plan.files.count) EPUBs · Original recipients")
                    ForEach(plan.recipients.sorted(),id:\.self) { Text($0).font(.caption.monospaced()) }
                    Button("Resume unprepared files") { social.run { try await social.sendCollection(plan) } }
                    Button("Forget unprepared files",role:.destructive) {
                        social.run { social.local.unfinishedCollection = nil; try social.save() }
                    }
                    Text("Already prepared files remain in My shares.")
                }.disabled(social.busy)
            }
            Section("One-time private share") {
                Picker("Send",selection:$scope) {
                    Text("Book").tag("book")
                    Text("Shelf").tag("shelf")
                    Text("Whole library").tag("library")
                }.onChange(of:scope) { source = "" }
                if scope != "library" {
                    Picker("Choose",selection:$source) {
                        Text("Select…").tag("")
                        if scope == "book" {
                            ForEach(social.library.disk.books) { Text($0.title).tag($0.id) }
                        } else {
                            ForEach(shelves,id:\.id) { Text($0.name).tag($0.id) }
                        }
                    }
                }
                Text("Includes EPUB files" + (scope == "book" ? "" : " and shelf names") + ". Notes, reading progress and future changes stay private.")
            }
            if let recipient {
                Section("Only this reader") {
                    FollowLabel(social:social,key:recipient,action:"")
                    Text(NostrKeys.npub(publicKeyHex:recipient) ?? recipient).font(.caption.monospaced()).textSelection(.enabled)
                    if !social.followsLoaded { Text("Refresh Social before sending.") }
                    if social.library.disk.workspace == nil { Text("Connect NStack before sending.") }
                }
            } else {
                Section("Follows · \(selected.count) selected") {
                    TextField("Search name or public key",text:$search)
                    Toggle("Load profile photos",isOn:$loadPictures)
                    Text("Photo hosts can see your IP address when pictures load.").font(.caption)
                    if !social.followsLoaded { Text("Refresh Social to verify your follows before sending.") }
                    ForEach(people,id:\.self) { key in
                        Button {
                            if !selected.insert(key).inserted { selected.remove(key) }
                        } label: {
                            HStack {
                                let url = profiles[key]?.picture.flatMap(URL.init(string:))
                                AsyncImage(url:loadPictures && url?.scheme == "https" && url?.user == nil && url?.password == nil ? url : nil) { phase in
                                    if let image = phase.image { image.resizable().scaledToFill() }
                                    else { Image(systemName:"person.circle.fill").font(.title) }
                                }.frame(width:36,height:36).clipShape(Circle())
                                VStack(alignment:.leading) {
                                    Text(name(key))
                                    Text(key).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Image(systemName:selected.contains(key) ? "checkmark.circle.fill" : "circle")
                            }
                        }
                    }
                }
            }
            Text(social.status)
            Button(books.count == 1 ? "Review 1 EPUB" : "Review \(books.count) EPUBs") { pendingPlan = makePlan(); review = true }
                .disabled(social.local.unfinishedCollection != nil || books.isEmpty || selected.isEmpty || !selected.isSubset(of:social.follows) || social.library.disk.workspace == nil || social.busy || !social.followsLoaded)
        }
        .navigationTitle("Private share")
        .confirmationDialog("Confirm redistribution",isPresented:$review,titleVisibility:.visible) {
            if let plan = pendingPlan {
                Button("I have permission · Send \(plan.files.count) EPUBs") {
                    social.run { try await social.sendCollection(plan) }
                }
            }
        } message: {
            Text("Recipients can keep permanent copies. Send to " + recipientSummary)
        }
        .task { if recipient == nil { await social.loadPeople() } }
        .task(id:loadPictures) {
            guard loadPictures, !social.follows.isEmpty,
                  let events = try? await social.query(["kinds":[0],"authors":social.follows,"limit":500]),
                  (try? social.checkContext()) != nil else { return }
            for event in events.sorted(by:{$0.created_at < $1.created_at}) where event.kind == 0 && social.follows.contains(event.pubkey) && event.content.utf8.count <= 16384 && Identity.verify(event) {
                profiles[event.pubkey] = try? JSONDecoder().decode(Profile.self,from:Data(event.content.utf8))
            }
        }
    }

    var recipientSummary: String {
        selected.sorted().map { key in
            let address = NostrKeys.npub(publicKeyHex:key) ?? key
            return "\(name(key)) (\(address))"
        }.joined(separator:", ")
    }

    func makePlan() -> CollectionPlan {
        let memberships = shelves.filter { scope == "library" || (scope == "shelf" && $0.id == source) }
        var files = [String:[String]]()
        for book in books {
            files[book.id] = Array(Set(memberships.filter { $0.books.contains(book.id) }.map(\.name))).sorted()
        }
        return CollectionPlan(id:UUID().uuidString.lowercased(),scope:scope,recipients:selected,files:files)
    }
}

private struct ReceivedCollections: View {
    @ObservedObject var social: SocialModel
    var body: some View {
        List {
            Text(social.status)
            if social.local.inboxTruncated == true {
                Text("Inbox limit reached. Older shares may be missing. Ask the sender to resend missing files in smaller batches.").foregroundStyle(.orange)
            }
            if social.receivedCollections.isEmpty { Text("Set up your inbox and refresh Social to receive private EPUBs.") }
            ForEach(social.receivedCollections,id:\.[0].collectionID) { items in
                let first = items[0]
                Section(first.batch?.scope.capitalized ?? "Book") {
                    Text("From " + first.author).font(.caption).textSelection(.enabled)
                    Text("\(items.count) of \(first.batch?.count ?? 1) received")
                    if let count = first.batch?.count, count != items.count {
                        Text("Incomplete collection. Refresh to check for missing files.").foregroundStyle(.orange)
                    }
                    ForEach(items) { item in
                        VStack(alignment:.leading) {
                            Text(item.title)
                            Text(item.batch?.shelves.joined(separator:", ") ?? "").font(.caption)
                        }
                    }
                    Button("Save to device") { social.run { try await social.acceptFiles(items,cloud:false) } }
                    Button("Copy to my NStack") { social.run { try await social.acceptFiles(items,cloud:true) } }
                    Text("Copy saves the available books locally and uploads independent private copies with their shelves. Retry when more arrive.").font(.caption)
                }.disabled(social.busy)
            }
        }.navigationTitle("Shared with me")
    }
}

private struct FollowLabel: View {
    @ObservedObject var social: SocialModel
    let key: String
    let action: String

    var body: some View {
        let address = NostrKeys.npub(publicKeyHex:key) ?? key
        let identity = VStack(alignment:.leading,spacing:4) {
            Text(social.readerName(key)).font(.headline).lineLimit(2)
            Text("\(address.prefix(13))…\(address.suffix(8))")
                .font(.caption.monospaced()).foregroundStyle(.secondary).accessibilityLabel(address)
        }
        HStack(spacing:12) {
            Image(systemName:"person.crop.circle").font(.title).foregroundStyle(.tint)
            if action.isEmpty {
                identity
            } else {
                let prompt = Text(action).font(.subheadline).foregroundStyle(.tint)
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:16) { identity; Spacer(); prompt }
                    VStack(alignment:.leading,spacing:4) { identity; prompt }
                }
            }
        }.padding(.vertical,4)
    }
}

private struct GroupSearch: View {
    @ObservedObject var social: SocialModel
    @Binding var members: String
    let proxy: ScrollViewProxy
    @State private var search = ""

    var body: some View {
        let tokens = members.split { $0.isWhitespace || $0 == "," }.map(String.init)
        let chosen = Set(tokens.compactMap { try? social.publicKey($0) })
        TextField("Add a follow by name or public key",text:$search)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .id("groupSearch")
            .onChange(of:search.isEmpty) {
                if !search.isEmpty {
                    withAnimation { proxy.scrollTo("groupSearch",anchor:.top) }
                }
            }
        if !search.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let matches = social.matchingFollows(search).filter { !chosen.contains($0) }
            if matches.isEmpty { Text("No more matching follows").foregroundStyle(.secondary) }
            ForEach(matches.prefix(8),id:\.self) { key in
                Button {
                    members = (tokens + [NostrKeys.npub(publicKeyHex:key) ?? key]).joined(separator:" ")
                    search = ""
                } label: { FollowLabel(social:social,key:key,action:"Add to group") }
                .accessibilityIdentifier("addGroupReader")
                .disabled(tokens.count >= 200)
            }
        }
        ForEach(chosen.sorted(),id:\.self) { key in
            Button {
                members = tokens.filter { (try? social.publicKey($0)) != key }.joined(separator:" ")
            } label: { FollowLabel(social:social,key:key,action:"Remove from group") }
            .accessibilityIdentifier("removeGroupReader")
        }
    }
}
