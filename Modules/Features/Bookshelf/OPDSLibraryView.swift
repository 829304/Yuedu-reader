import SwiftUI

/// Display preference for saved OPDS/Calibre libraries (`...` menu): list or cover grid.
enum RemoteLibraryLayoutSettings {
    static let showsGridKey = "remote_library_shows_grid"
}

/// The page a saved OPDS/Calibre library opens on: its newest-arrivals feed directly, with
/// sorting and display choices in the top-right ••• menu.
struct OPDSLibraryView: View {
    let route: OPDSFeedRoute
    @ObservedObject private var catalogStore = RemoteLibraryConnectionStore.shared
    @EnvironmentObject private var store: BookStore
    @StateObject private var model: OPDSBrowseModel
    @AppStorage(RemoteLibraryLayoutSettings.showsGridKey) private var showsGrid = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var minimumCoverWidth = DSLayout.homeCompactCoverWidth
    @State private var searchText = ""
    @State private var requestTask: Task<Void, Never>?
    /// Selecting a sort clears an active search; its empty-text change is part of that switch.
    @State private var skipsNextSearchClear = false

    init(route: OPDSFeedRoute) {
        self.route = route
        _model = StateObject(wrappedValue: OPDSBrowseModel(route: route))
    }

    private var entries: [OPDSEntry] { model.entries }
    private var connection: RemoteLibraryConnection? {
        catalogStore.connection(id: route.catalogID)
    }

    var body: some View {
        Group {
            if showsGrid {
                gridContent
            } else {
                listContent
            }
        }
        .softScrollEdges()
        .navigationTitle(route.title)
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .bookshelf)
        .searchable(text: $searchText, prompt: localized("搜尋此目錄"))
        .onSubmit(of: .search, submitSearch)
        .submitScope()
        .onChange(of: searchText) { oldValue, newValue in
            guard !oldValue.isEmpty && newValue.isEmpty else { return }
            if skipsNextSearchClear {
                skipsNextSearchClear = false
            } else {
                submitSearch()
            }
        }
        .toolbar { toolbarContent }
        .onReceive(NotificationCenter.default.publisher(for: .remoteLibraryDidChange)) { note in
            guard note.userInfo?["connectionID"] as? String == route.catalogID else { return }
            reload()
        }
        .refreshable { await model.loadLibrary(query: searchText, reloadRoot: true) }
        .task(id: route.url) {
            guard !model.didLoad else { return }
            await model.loadLibrary(query: searchText)
        }
    }

    // MARK: - Layout

    private var gridColumns: [GridItem] {
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), spacing: DSSpacing.md, alignment: .top)]
        }
        return [GridItem(.adaptive(minimum: minimumCoverWidth), spacing: DSSpacing.md, alignment: .top)]
    }

    private var listContent: some View {
        List {
            if let loadError = model.loadError {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(DSColor.textSecondary)
                    Button(localized("重試")) { retry() }
                        .disabled(model.isLoading || model.isLoadingMore)
                }
                .interfaceSectionSurface()
            }
            Section {
                ForEach(entries) { entry in
                    OPDSFeedEntryRow(entry: entry, catalogID: route.catalogID, connection: connection, store: store)
                }
                if model.nextPageURL != nil {
                    Button {
                        requestTask?.cancel()
                        requestTask = Task { await model.loadMore() }
                    } label: {
                        HStack {
                            Text(localized("載入更多"))
                            Spacer()
                            if model.isLoadingMore { ProgressView() }
                        }
                    }
                    .disabled(model.isLoadingMore || model.isLoading)
                }
            }
            .interfaceSectionSurface()
        }
        .overlay { libraryOverlay }
    }

    private var gridContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DSSpacing.lg) {
                if let loadError = model.loadError {
                    HStack(alignment: .top, spacing: DSSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(DSColor.textSecondary)
                            .accessibilityHidden(true)
                        Text(loadError)
                            .font(DSFont.footnote)
                            .foregroundStyle(DSColor.textSecondary)
                        Spacer(minLength: DSSpacing.sm)
                        Button(localized("重試")) { retry() }
                            .disabled(model.isLoading || model.isLoadingMore)
                    }
                    .padding(DSSpacing.md)
                    .interfaceSectionSurface()
                }
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: DSSpacing.xl) {
                    ForEach(entries) { entry in
                        OPDSLibraryEntryCard(entry: entry, catalogID: route.catalogID,
                                             connection: connection, store: store)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if model.nextPageURL != nil {
                    HStack {
                        Spacer()
                        Button {
                            requestTask?.cancel()
                            requestTask = Task { await model.loadMore() }
                        } label: {
                            if model.isLoadingMore {
                                ProgressView()
                            } else {
                                Text(localized("載入更多"))
                            }
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .disabled(model.isLoadingMore || model.isLoading)
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DSSpacing.lg)
            .padding(.top, DSSpacing.sm)
            .padding(.bottom, DSSpacing.xxl)
        }
        .overlay { libraryOverlay }
    }

    @ViewBuilder
    private var libraryOverlay: some View {
        if model.isLoading && entries.isEmpty && model.loadError == nil {
            ProgressView(localized("正在載入書庫"))
        } else if !model.isLoading && entries.isEmpty && model.loadError == nil {
            ContentUnavailableView {
                if model.query.isEmpty {
                    UnavailableLabel(localized("此目錄沒有內容"), systemImage: "books.vertical")
                } else {
                    UnavailableLabel(
                        String(format: localized("沒有找到「%@」"), model.query),
                        systemImage: "magnifyingglass"
                    )
                }
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker(localized("顯示方式"), selection: $showsGrid) {
                    Label(localized("列表"), systemImage: "list.bullet").tag(false)
                    Label(localized("格狀"), systemImage: "square.grid.2x2").tag(true)
                }
                if !model.sortOptions.isEmpty {
                    Picker(localized("排序"), selection: sortSelection) {
                        ForEach(model.sortOptions) { option in
                            Text(option.title).tag(Optional(option.id))
                        }
                    }
                }
                Divider()
                if let connection, PublicLibrary.connection(id: connection.id) == nil {
                    if let url = URL(string: route.url) {
                        NavigationLink(localized("管理遠端書庫")) {
                            RemoteLibraryManagementView(connectionID: connection.id, directoryURL: url)
                        }
                    }
                    NavigationLink {
                        RemoteLibraryConnectionEditor(kind: connection.kind, connection: connection)
                    } label: {
                        Label(localized("編輯伺服器"), systemImage: "slider.horizontal.3")
                    }
                    Divider()
                    Button { reload() } label: {
                        Label(localized("重新整理"), systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                Label(localized("書庫操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
        }
    }

    private var sortSelection: Binding<String?> {
        Binding(
            get: { model.selectedSortID },
            set: { newValue in
                guard newValue != model.selectedSortID,
                      let option = model.sortOptions.first(where: { $0.id == newValue }) else { return }
                requestTask?.cancel()
                if !searchText.isEmpty {
                    skipsNextSearchClear = true
                    searchText = ""
                }
                requestTask = Task { await model.selectSort(option) }
            }
        )
    }

    // MARK: - Actions

    private func submitSearch() {
        requestTask?.cancel()
        requestTask = Task { await model.loadLibrary(query: searchText) }
    }

    private func retry() {
        requestTask?.cancel()
        requestTask = Task { await model.loadLibrary(query: searchText, reloadRoot: true) }
    }

    private func reload() {
        requestTask?.cancel()
        requestTask = Task { await model.loadLibrary(query: searchText, reloadRoot: true) }
    }
}

/// A feed row, shared by the saved-library list and sub-feed pages.
struct OPDSFeedEntryRow: View {
    let entry: OPDSEntry
    let catalogID: String
    let connection: RemoteLibraryConnection?
    let store: BookStore
    @ObservedObject private var aggregation = AggregationSettingsStore.shared

    private var display: MetadataDisplay {
        MetadataDisplay(language: aggregation.readingLanguages.language)
    }
    private var displayTitle: String { display.text(entry.title) }
    private var displayAuthor: String? { entry.author.map(display.text) }

    var body: some View {
        if entry.isNavigation, let dest = entry.navigationURL {
            NavigationLink(value: OPDSFeedRoute(catalogID: catalogID, url: dest.absoluteString, title: displayTitle)) {
                if let thumbnail = PublicLibrary.listCoverURL(for: entry, connectionID: catalogID) {
                    HStack(spacing: DSSpacing.md) {
                        BookCoverImage(coverURL: thumbnail.absoluteString, title: displayTitle, author: displayAuthor,
                                       session: connection.map { RemoteLibraryConnectionStore.shared.httpClient(for: $0).session })
                            .frame(width: DSLayout.searchResultCoverWidth, height: DSLayout.searchResultCoverHeight)
                            .accessibilityHidden(true)
                        Text(displayTitle).foregroundStyle(DSColor.textPrimary)
                    }
                } else {
                    Label(displayTitle, systemImage: "folder.fill").foregroundStyle(DSColor.textPrimary)
                }
            }
        } else {
            RemoteLibraryWorkLink(route: SourceProviderRegistry.shared.opdsProvider(catalogID: catalogID)
                .flatMap { WorkDetailRoute(entry, provider: $0) }) {
                HStack(spacing: DSSpacing.md) {
                    BookCoverImage(
                        coverURL: PublicLibrary.listCoverURL(for: entry, connectionID: catalogID)?.absoluteString ?? "",
                        title: displayTitle,
                        author: displayAuthor,
                        session: connection.map { RemoteLibraryConnectionStore.shared.httpClient(for: $0).session }
                    )
                    .frame(width: DSLayout.searchResultCoverWidth, height: DSLayout.searchResultCoverHeight)
                    .clipShape(RoundedRectangle(cornerRadius: DSRadius.sm))
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Text(displayTitle).foregroundStyle(DSColor.textPrimary).lineLimit(2)
                        if let author = displayAuthor {
                            Text(author).font(DSFont.caption).foregroundStyle(DSColor.textSecondary).lineLimit(1)
                        }
                        if entry.bestAcquisition == nil {
                            Text(localized("此格式暫不支援閱讀")).font(DSFont.caption).foregroundStyle(DSColor.textSecondary)
                        }
                        if let status = shelfStatus {
                            Text(status.title).font(DSFont.caption).foregroundStyle(DSColor.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private var shelfStatus: CopyLookup.Status? {
        let key = SourceRecord.derived(from: entry, connectionID: catalogID, connectionKind: connection?.kind ?? .opds).key
        return store.copyLookup(connections: RemoteLibraryConnectionStore.shared).status(for: key)
    }
}

/// A book or navigation entry as a cover card in the saved-library grid.
struct OPDSLibraryEntryCard: View {
    let entry: OPDSEntry
    let catalogID: String
    let connection: RemoteLibraryConnection?
    let store: BookStore
    @ObservedObject private var aggregation = AggregationSettingsStore.shared

    private var display: MetadataDisplay {
        MetadataDisplay(language: aggregation.readingLanguages.language)
    }
    private var displayTitle: String { display.text(entry.title) }
    private var displayAuthor: String? { entry.author.map(display.text) }

    var body: some View {
        if entry.isNavigation, let dest = entry.navigationURL {
            NavigationLink(value: OPDSFeedRoute(catalogID: catalogID, url: dest.absoluteString, title: displayTitle)) {
                card
            }
            .buttonStyle(ExploreTileButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(displayTitle)
        } else {
            RemoteLibraryWorkLink(route: SourceProviderRegistry.shared.opdsProvider(catalogID: catalogID)
                .flatMap { WorkDetailRoute(entry, provider: $0) }) {
                card
            }
            .buttonStyle(ExploreTileButtonStyle())
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(displayTitle)
            .accessibilityValue(accessibilityValue)
        }
    }

    private var accessibilityValue: String {
        [displayAuthor, shelfStatus?.title, entry.bestAcquisition == nil ? localized("此格式暫不支援閱讀") : nil]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: DSLayout.bookshelfGridCoverTitleSpacing) {
            // Match the shelf's grid cell: Color.clear takes the column's proposed width
            // before aspectRatio derives the 2:3 height. The title is width-constrained and
            // vertically fixed below so long titles wrap inside the column instead of
            // overflowing neighbouring cards.
            Color.clear
                .aspectRatio(DSLayout.discoverCoverAspectRatio, contentMode: .fit)
                .overlay {
                    if entry.isNavigation {
                        RoundedRectangle(cornerRadius: DSRadius.searchListCover)
                            .fill(DSColor.neutralControlFill)
                            .overlay {
                                Image(systemName: "folder.fill")
                                    .font(DSFont.title2)
                                    .foregroundStyle(DSColor.textSecondary)
                            }
                    } else {
                        BookCoverImage(
                            coverURL: PublicLibrary.listCoverURL(for: entry, connectionID: catalogID)?.absoluteString ?? "",
                            title: displayTitle,
                            author: displayAuthor,
                            session: connection.map { RemoteLibraryConnectionStore.shared.httpClient(for: $0).session }
                        )
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: DSRadius.searchListCover))
                .accessibilityHidden(true)

            Text(displayTitle)
                .font(DSFont.bookshelfGridTitle(compact: false))
                .foregroundStyle(DSColor.textPrimary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let author = displayAuthor, !entry.isNavigation {
                Text(author)
                    .font(DSFont.caption2)
                    .foregroundStyle(DSColor.textSecondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !entry.isNavigation, entry.bestAcquisition == nil {
                Text(localized("此格式暫不支援閱讀"))
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let status = shelfStatus, !entry.isNavigation {
                Text(status.title)
                    .font(DSFont.caption.weight(.semibold))
                    .foregroundStyle(DSColor.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var shelfStatus: CopyLookup.Status? {
        let key = SourceRecord.derived(from: entry, connectionID: catalogID, connectionKind: connection?.kind ?? .opds).key
        return store.copyLookup(connections: RemoteLibraryConnectionStore.shared).status(for: key)
    }
}

#Preview("遠端書庫列表列") {
    let entry = OPDSEntry(id: "urn:preview:1", title: "三體", author: "劉慈欣")
    List {
        OPDSFeedEntryRow(entry: entry, catalogID: "preview", connection: nil, store: BookStore())
    }
}

#Preview("遠端書庫卡片") {
    let entry = OPDSEntry(id: "urn:preview:1", title: "三體", author: "劉慈欣")
    LazyVGrid(columns: [GridItem(.adaptive(minimum: DSLayout.homeCompactCoverWidth), spacing: DSSpacing.md)]) {
        OPDSLibraryEntryCard(entry: entry, catalogID: "preview", connection: nil, store: BookStore())
    }
    .padding()
}
