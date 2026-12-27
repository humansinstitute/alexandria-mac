import SwiftUI
import UIKit
import ReadiumShared
import ReadiumNavigator

func locatorFrom(_ json: String?) -> Locator? {
    guard let json else { return nil }; return try? Locator(legacyJSONString:json)
}
@MainActor final class ReaderController: UIViewController, EPUBNavigatorDelegate {
    let navigator: EPUBNavigatorViewController
    let publication: Publication
    let book: Book
    let model: LibraryModel
    let contextID: UUID
    var navigating = false
    init(publication: Publication, book: Book, model: LibraryModel) throws {
        self.publication = publication; self.book = book; self.model = model; self.contextID = model.contextID
        navigator = try EPUBNavigatorViewController(publication:publication,initialLocation:locatorFrom(model.disk.reading.books[book.id]?.positions[model.disk.device]?.locator),config:.init(editingActions:EditingAction.defaultActions+[EditingAction(title:"Highlight",action:#selector(highlight)),EditingAction(title:"Share highlight…",action:#selector(shareHighlight))]))
        super.init(nibName:nil,bundle:nil); navigator.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidLoad() {
        super.viewDidLoad(); addChild(navigator); navigator.view.frame = view.bounds
        navigator.view.autoresizingMask = [.flexibleWidth,.flexibleHeight]; view.addSubview(navigator.view); navigator.didMove(toParent:self)
        decorate(); applyPreferences()
    }
    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) { guard navigating, model.contextID == contextID else { return }; model.position(book,locator:locator) }
    func navigator(_ navigator: Navigator, presentError error: NavigatorError) { model.error = error.localizedDescription }
    func navigator(_ navigator: Navigator, presentExternalURL url: URL) {
        let alert = UIAlertController(title:"Open external link?",message:url.absoluteString,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:"Cancel",style:.cancel))
        alert.addAction(UIAlertAction(title:"Open",style:.default) { _ in UIApplication.shared.open(url) }); present(alert,animated:true)
    }
    @objc func highlight() {
        guard model.contextID == contextID else { return }
        guard let selection = navigator.currentSelection, let quote = selection.locator.text.highlight else { return }
        let text = quote.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !text.isEmpty, text.count <= 2000, selection.locator.description.utf8.count <= 8000, !text.unicodeScalars.contains(where:{ ($0.value < 32 && ![9,10,13].contains($0.value)) || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value) }) else { model.error = "Select up to 2,000 characters without control or directional override characters."; return }
        model.annotate(book,kind:"highlights",locator:selection.locator,text:text); navigator.clearSelection(); decorate()
    }
    @objc func shareHighlight() {
        guard model.contextID == contextID else { return }
        guard let quote = navigator.currentSelection?.locator.text.highlight else { return }
        let text = quote.trimmingCharacters(in:.whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !text.isEmpty, text.count <= 2000, !text.unicodeScalars.contains(where:{ ($0.value < 32 && ![9,10,13].contains($0.value)) || (0x202A...0x202E).contains($0.value) || (0x2066...0x2069).contains($0.value) }) else { model.error = "Select up to 2,000 characters without control characters"; return }
        model.passageDraft = PassageDraft(book:book,text:text); navigator.clearSelection()
    }
    func decorate() {
        let items = model.disk.reading.books[book.id]?.highlights.values.filter{!$0.deleted} ?? []
        navigator.apply(decorations:items.compactMap { h in locatorFrom(h.locator).map{ Decoration(id:h.id,locator:$0,style:.highlight(tint:.systemYellow)) } },in:"highlights")
    }
    func applyPreferences() {
        let defaults = UserDefaults.standard
        navigator.submitPreferences(ReaderAppearance.preferences(defaults))
    }
}
struct NavigatorHost: UIViewControllerRepresentable {
    let controller: ReaderController
    func makeUIViewController(context:Context) -> ReaderController { controller }
    func updateUIViewController(_ uiViewController:ReaderController,context:Context) { controller.decorate() }
}
struct ReaderScreen: View {
    let book: Book
    @ObservedObject var model: LibraryModel
    @State private var controller: ReaderController?
    @State private var contents: [ReadiumShared.Link] = []
    @State private var sheet: String?
    @State private var note = ""
    @State private var editing: Annotation?
    @AppStorage("fontSize") private var fontSize = 100.0
    @State private var resetTarget: Locator?
    @State private var previous: Locator?
    @State private var dismissed: Stamp?
    private var reading: BookState { model.disk.reading.books[book.id] ?? BookState() }

    private func jump(_ target: Locator?) {
        guard let target, let controller, let old = controller.navigator.currentLocation else { return }
        controller.navigating = true
        Task {
            if await controller.navigator.go(to: target) {
                previous = old
                dismissed = reading.position?.stamp
                sheet = nil
            }
        }
    }

    @State private var progress = 0.0
    @AppStorage("readerFont") private var readerFont = "Georgia"
    @AppStorage("readerLineHeight") private var lineHeight = 1.5
    @AppStorage("readerMargins") private var margins = 1.0
    @AppStorage("readerJustified") private var justified = false
    @AppStorage("readerPublisherStyles") private var publisherStyles = false
    @AppStorage("scroll") private var scroll = false
    @AppStorage("theme") private var theme = "paper"
    var body: some View {
        Group {
            if let controller { NavigatorHost(controller:controller)
                .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in controller.navigating = true })
            }
            else { ProgressView("Opening EPUB…") }
        }
        .safeAreaInset(edge: .top) {
            if let remote = reading.offer(for: model.disk.device), dismissed != remote.stamp,
               let target = locatorFrom(remote.locator), controller != nil {
                HStack {
                    Text("Another device · " + (remote.progression?.formatted(.percent.precision(.fractionLength(0))) ?? "—"))
                    Spacer()
                    Button("Jump") { jump(target) }
                    Button("Stay") { dismissed = remote.stamp }
                }.padding().background(.regularMaterial)
            }
        }
        .navigationTitle(book.title).navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden,for:.tabBar)
        .toolbar {
            ToolbarItem(placement:.topBarTrailing) {
                Button { progress = model.disk.reading.books[book.id]?.positions[model.disk.device]?.progression ?? 0; sheet = "Progress" } label: { Image(systemName:"slider.horizontal.3") }.accessibilityLabel("Reading progress")
            }
            ToolbarItemGroup(placement:.bottomBar) {
                Button { sheet = "Contents" } label: { Label("Contents",systemImage:"list.bullet") }
                Spacer()
                Button { if let l = controller?.navigator.currentLocation { model.annotate(book,kind:"bookmarks",locator:l) } } label: { Label("Bookmark",systemImage:"bookmark") }.accessibilityIdentifier("addBookmark")
                Button { editing = nil; note = ""; sheet = "Note" } label: { Label("Note",systemImage:"square.and.pencil") }
                Button { sheet = "Annotations" } label: { Label("Annotations",systemImage:"highlighter") }
                Spacer()
                Button { sheet = "Appearance" } label: { Label("Appearance",systemImage:"textformat.size") }
            }
        }
        .task {
            do { let p = try await model.open(model.file(book)); controller = try ReaderController(publication:p,book:book,model:model); contents = (try? await p.tableOfContents().get()) ?? [] }
            catch { model.error = error.localizedDescription }
        }
        .onDisappear { Task { await model.sync() } }
        .sheet(item:Binding(get:{sheet.map{SheetName(id:$0)}},set:{sheet = $0?.id})) { name in
            NavigationStack {
                sheetContents(name.id).navigationTitle(name.id).toolbar { ToolbarItem(placement:.confirmationAction) { Button("Done"){sheet = nil} } }
            }.presentationDetents([.medium,.large])
        }
    }
    private func positionButton(_ row: Position, name: String) -> some View {
        let target = locatorFrom(row.locator)
        let date = Date(timeIntervalSince1970: Double(row.stamp.wall) / 1000)
        return Button { jump(target) } label: {
            VStack(alignment: .leading) {
                Text(name + " · " + (row.progression?.formatted(.percent.precision(.fractionLength(0))) ?? "—"))
                Text(target?.title ?? target?.href.string ?? "Location unavailable")
                Text("Last read " + date.formatted()).font(.caption)
            }
        }.disabled(target == nil)
    }

    @ViewBuilder func sheetContents(_ name: String) -> some View {
                    switch name {
                    case "Share passage": PublicPassageScreen(book:book,text:note,model:model)
                    case "Contents": List { ForEach(Array(contents.enumerated()),id:\.offset) { _,link in toc(link) } }
                    case "Appearance": Form {
                        Picker("Theme",selection:$theme) { Text("Paper").tag("paper"); Text("Sepia").tag("sepia"); Text("Night").tag("night") }
                        Slider(value:$fontSize,in:75...200,step:5) { Text("Text size") }; Text("Text size: \(Int(fontSize))%")
                        Picker("Font",selection:$readerFont) {
                            Text("Georgia").tag("Georgia"); Text("Palatino").tag("Palatino")
                            Text("Helvetica Neue").tag("Helvetica Neue"); Text("OpenDyslexic").tag("OpenDyslexic")
                        }
                        Slider(value:$lineHeight,in:1...2.5,step:0.1) { Text("Line height") }
                        Text("Line height: \(lineHeight,specifier:"%.1f")")
                        Slider(value:$margins,in:0.25...2,step:0.25) { Text("Margins") }
                        Text("Margins: \(margins,specifier:"%.2f")")
                        Toggle("Justify text",isOn:$justified)
                        Toggle("Use publisher styles",isOn:$publisherStyles)
                        Text("Publisher styles can override your font and spacing choices.").font(.caption).foregroundStyle(.secondary)
                        Toggle("Scroll",isOn:$scroll)
                    }.onChange(of:fontSize){controller?.applyPreferences()}.onChange(of:theme){controller?.applyPreferences()}.onChange(of:scroll){controller?.applyPreferences()}
                    .onChange(of:readerFont){controller?.applyPreferences()}.onChange(of:lineHeight){controller?.applyPreferences()}
                    .onChange(of:margins){controller?.applyPreferences()}.onChange(of:justified){controller?.applyPreferences()}
                    .onChange(of:publisherStyles){controller?.applyPreferences()}
                    case "Reading positions": List {
                        if let previous { Button("Return to previous location") { jump(previous) } }
                        if reading.positions[model.disk.device] == nil { Text("This device · No saved position") }
                        ForEach(reading.positions.values.sorted { $0.stamp > $1.stamp }, id: \.stamp.device) { row in
                            let label = row.deviceLabel ?? "Device"
                            positionButton(row, name: label + " · " + (row.stamp.device == model.disk.device ? "This device" : String(row.stamp.device.prefix(6))))
                        }
                        Button("Reset furthest to current location") { resetTarget = controller?.navigator.currentLocation }
                            .disabled(controller?.navigator.currentLocation?.locations.totalProgression == nil)
                        if let peak = reading.furthest { positionButton(peak, name: "Furthest reached") }
                    }
                    .alert("Reset furthest reached?", isPresented: Binding(
                        get: { resetTarget != nil }, set: { if !$0 { resetTarget = nil } }
                    ), presenting: resetTarget) { target in
                        Button("Reset", role: .destructive) { model.resetFurthest(book, locator: target) }
                        Button("Cancel", role: .cancel) {}
                    } message: { target in
                        let percent = target.locations.totalProgression?.formatted(.percent) ?? "this location"
                        Text("Set furthest reached to \(percent) across devices? Saved reading positions will stay where they are.")
                    }
                    case "Progress": Form {
                        Button("Reading positions") { sheet = "Reading positions" }
                        Text("\(Int(progress * 100))% through the book").monospacedDigit()
                        Slider(value:$progress,in:0...1) { Text("Reading progress") }.accessibilityIdentifier("readingProgress")
                        Button("Go to position") {
                            Task {
                                guard let controller, let location = await controller.publication.locate(progression:progress) else { return }
                                controller.navigating = true; _ = await controller.navigator.go(to:location); sheet = nil
                            }
                        }
                        HStack {
                            Button("Previous page") { Task { controller?.navigating = true; _ = await controller?.navigator.goBackward() } }
                            Spacer()
                            Button("Next page") { Task { controller?.navigating = true; _ = await controller?.navigator.goForward() } }
                        }
                    }
                    case "Note": Form {
                        TextEditor(text:$note).frame(minHeight:180).accessibilityIdentifier("noteText")
                        Button("Save note") {
                            guard let l = locatorFrom(editing?.locator) ?? controller?.navigator.currentLocation, !note.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
                            model.annotate(book,kind:"notes",locator:l,text:note,existing:editing); sheet = nil
                        }.accessibilityIdentifier("saveNote")
                    }
                    default: List {
                        annotationSection("Bookmarks",kind:"bookmarks",items:model.disk.reading.books[book.id]?.bookmarks ?? [:])
                        annotationSection("Notes",kind:"notes",items:model.disk.reading.books[book.id]?.notes ?? [:])
                        annotationSection("Highlights",kind:"highlights",items:model.disk.reading.books[book.id]?.highlights ?? [:])
                    }
                    }
    }
    func toc(_ link: ReadiumShared.Link) -> AnyView {
        AnyView(VStack(alignment:.leading) {
            Button(link.title ?? link.href) { sheet = nil; Task { controller?.navigating = true; _ = await controller?.navigator.go(to:link) } }.padding(.vertical,4)
            ForEach(Array(link.children.enumerated()),id:\.offset) { _,child in toc(child).padding(.leading,16) }
        })
    }
    func annotationSection(_ title:String,kind:String,items:[String:Annotation]) -> some View {
        Section(title) {
            ForEach(items.values.filter{!$0.deleted}.sorted{$0.createdAt < $1.createdAt}) { item in
                VStack(alignment:.leading) {
                    Button(item.text ?? item.label) { if let l = locatorFrom(item.locator) { sheet = nil; Task { controller?.navigating = true; _ = await controller?.navigator.go(to:l) } } }
                    if kind == "highlights" { Button("Share passage publicly…") { sheet = "Share passage"; note = item.text ?? "" }.font(.caption) }
                    if kind == "notes" { Button("Edit") { editing = item; note = item.text ?? ""; sheet = "Note" }.font(.caption) }
                }.swipeActions { Button("Delete",role:.destructive) { if let l = locatorFrom(item.locator) { model.annotate(book,kind:kind,locator:l,existing:item,deleted:true); controller?.decorate() } } }
            }
        }
    }
}
struct SheetName: Identifiable { let id: String }

/// Readium fontSize is a multiplier. Persist UI percentages, convert only here.
enum ReaderAppearance {
    static func preferences(_ defaults: UserDefaults) -> EPUBPreferences {
        let size = defaults.double(forKey:"fontSize")
        let line = defaults.double(forKey:"readerLineHeight")
        let margin = defaults.double(forKey:"readerMargins")
        return EPUBPreferences(
            fontFamily:FontFamily(rawValue:defaults.string(forKey:"readerFont") ?? "Georgia"),
            fontSize:min(2,max(0.75,size == 0 ? 1 : size / 100)),
            lineHeight:min(2.5,max(1,line == 0 ? 1.5 : line)),
            pageMargins:min(2,max(0.25,margin == 0 ? 1 : margin)),
            publisherStyles:defaults.bool(forKey:"readerPublisherStyles"),
            scroll:defaults.bool(forKey:"scroll"),
            textAlign:defaults.bool(forKey:"readerJustified") ? .justify : .left,
            theme:defaults.string(forKey:"theme") == "night" ? .dark : defaults.string(forKey:"theme") == "sepia" ? .sepia : .light
        )
    }
}
