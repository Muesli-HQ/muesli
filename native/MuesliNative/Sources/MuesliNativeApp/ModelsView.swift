import FluidAudio
import MuesliCore
import SwiftUI

struct ModelDownloadGenerationState: Equatable {
    private(set) var current: UUID?

    mutating func begin() -> UUID {
        let generation = UUID()
        current = generation
        return generation
    }

    func contains(_ generation: UUID) -> Bool {
        current == generation
    }

    @discardableResult
    mutating func clear(_ generation: UUID) -> Bool {
        guard current == generation else { return false }
        current = nil
        return true
    }
}

struct ModelsView: View {
    let appState: AppState
    let controller: MuesliController

    private var nemotron35UpdateAvailable: Bool {
        get { appState.modelLibrary.nemotron35UpdateAvailable }
        nonmutating set { appState.modelLibrary.nemotron35UpdateAvailable = newValue }
    }
    private var downloadingModels: Set<String> {
        get { appState.modelLibrary.downloadingModels }
        nonmutating set { appState.modelLibrary.downloadingModels = newValue }
    }
    private var downloadProgress: [String: Double] {
        get { appState.modelLibrary.downloadProgress }
        nonmutating set { appState.modelLibrary.downloadProgress = newValue }
    }
    private var downloadMessages: [String: String] {
        get { appState.modelLibrary.downloadMessages }
        nonmutating set { appState.modelLibrary.downloadMessages = newValue }
    }
    private var downloadSnapshots: [String: ModelDownloadProgress] {
        get { appState.modelLibrary.downloadSnapshots }
        nonmutating set { appState.modelLibrary.downloadSnapshots = newValue }
    }
    private var downloadGenerations: [String: UUID] {
        get { appState.modelLibrary.downloadGenerations }
        nonmutating set { appState.modelLibrary.downloadGenerations = newValue }
    }
    private var downloadedModels: Set<String> {
        get { appState.modelLibrary.downloadedModels }
        nonmutating set { appState.modelLibrary.downloadedModels = newValue }
    }
    private var downloadTasks: [String: Task<Void, Never>] {
        get { appState.modelLibrary.downloadTasks }
        nonmutating set { appState.modelLibrary.downloadTasks = newValue }
    }
    @State private var modelSearch = ""
    @State private var modelLanguageIndex = ModelLanguageSearchIndex.current
    @State private var matchingModels: [ModelLanguageSearchResult] = []
    @State private var supportedAppleSpeechLanguages: [AppleSpeechLanguageOption] = []
    @State private var modelToDelete: BackendOption?
    @State private var tinyASRPackToDelete: TinyASRPack?
    @State private var selectedNemotronModel: String
    @State private var selectedParakeetModel: String
    @State private var shownTinyASRPackID: String
    @State private var isTinyASRPackPickerPresented = false
    @State private var selectedWhisperModel: String
    @State private var selectedBodhanCoreModel: String
    @State private var selectedBodhanFlexModel: String
    @State private var selectedMuesliProASRModel: String
    @State private var selectedCohereModel: String
    @State private var showExperimental: Bool
    @State private var showLegacyCleanupModels = false
    @State private var showUnavailableDownloads = false
    @State private var appleSpeechLanguageOptions: [AppleSpeechLanguageOption] = [.system]
    private var isLiveCaptionModelDownloaded: Bool {
        get { appState.modelLibrary.isLiveCaptionModelDownloaded }
        nonmutating set { appState.modelLibrary.isLiveCaptionModelDownloaded = newValue }
    }
    private var isDownloadingLiveCaptionModel: Bool {
        get { appState.modelLibrary.isDownloadingLiveCaptionModel }
        nonmutating set { appState.modelLibrary.isDownloadingLiveCaptionModel = newValue }
    }
    private var isCancellingLiveCaptionModelDownload: Bool {
        get { appState.modelLibrary.isCancellingLiveCaptionModelDownload }
        nonmutating set { appState.modelLibrary.isCancellingLiveCaptionModelDownload = newValue }
    }
    private var liveCaptionDownloadProgress: Double {
        get { appState.modelLibrary.liveCaptionDownloadProgress }
        nonmutating set { appState.modelLibrary.liveCaptionDownloadProgress = newValue }
    }
    private var liveCaptionDownloadTask: Task<Void, Never>? {
        get { appState.modelLibrary.liveCaptionDownloadTask }
        nonmutating set { appState.modelLibrary.liveCaptionDownloadTask = newValue }
    }
    private var liveCaptionDownloadGeneration: ModelDownloadGenerationState {
        get { appState.modelLibrary.liveCaptionDownloadGeneration }
        nonmutating set { appState.modelLibrary.liveCaptionDownloadGeneration = newValue }
    }
    @State private var showDeleteLiveCaptionModelConfirmation = false

    // Post-processor state
    private var downloadingPostProcModels: Set<String> {
        get { appState.modelLibrary.downloadingPostProcModels }
        nonmutating set { appState.modelLibrary.downloadingPostProcModels = newValue }
    }
    private var downloadProgressPostProc: [String: Double] {
        get { appState.modelLibrary.downloadProgressPostProc }
        nonmutating set { appState.modelLibrary.downloadProgressPostProc = newValue }
    }
    private var downloadedPostProcModels: Set<String> {
        get { appState.modelLibrary.downloadedPostProcModels }
        nonmutating set { appState.modelLibrary.downloadedPostProcModels = newValue }
    }
    private var downloadTasksPostProc: [String: Task<Void, Never>] {
        get { appState.modelLibrary.downloadTasksPostProc }
        nonmutating set { appState.modelLibrary.downloadTasksPostProc = newValue }
    }
    @State private var postProcModelToDelete: PostProcessorOption?
    @State private var postProcModelToUpdate: PostProcessorOption?
    @State private var dictationModelToUpdate: BackendOption?

    // AutoType
    @ObservedObject private var autoType = AutoTypeSetup.shared
    @State private var autoTypeModelToDelete: AutoTypeModel?

    init(appState: AppState, controller: MuesliController) {
        self.appState = appState
        self.controller = controller

        let active = appState.selectedBackend
        let meeting = appState.selectedMeetingTranscriptionBackend
        _selectedNemotronModel = State(initialValue: BackendOption.nemotronFamily.contains(meeting) ? meeting.model : FluidCatalogModel.lite.rawValue)
        _selectedParakeetModel = State(initialValue: BackendOption.parakeetFamily.contains(active) ? active.model : BackendOption.parakeetUnified.model)
        _shownTinyASRPackID = State(initialValue: appState.config.resolvedTinyASRPack.id)
        _selectedWhisperModel = State(initialValue: BackendOption.whisperFamily.contains(active) ? active.model : BackendOption.whisperSmall.model)
        let bodhan = BodhanModel(rawValue: active.model)
        _selectedBodhanCoreModel = State(initialValue: bodhan?.isCore == true ? active.model : BodhanModel.coreInt8.rawValue)
        _selectedBodhanFlexModel = State(initialValue: bodhan?.isCore == false ? active.model : BodhanModel.flexInt8.rawValue)
        let dictationUpdates = appState.modelLibrary.dictationModelUpdates
        let defaultMuesliPro = BackendOption.muesliProASRFamily.contains(active)
            ? active.model
            : (BackendOption.muesliProASRFamily.first { dictationUpdates[$0.model] != nil }?.model ?? BackendOption.muesliProASR.model)
        let defaultCohere = BackendOption.cohereFamily.contains(active)
            ? active.model
            : (BackendOption.cohereFamily.first { dictationUpdates[$0.model] != nil }?.model ?? BackendOption.cohereTranscribe.model)
        _selectedMuesliProASRModel = State(initialValue: defaultMuesliPro)
        _selectedCohereModel = State(initialValue: defaultCohere)
        _showExperimental = State(initialValue: appState.activeFeatureTourTarget == .experimentalModels)
    }

    @State private var presentationCatalog = SettingsPresentationCatalog()

    var body: some View {
        settingsContent.environment(\.muesliSettingDefinitions, presentationCatalog.definitions(for: controller))
    }

    private var settingsContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing24) {
                    Text("Models")
                        .font(MuesliTheme.title1())
                        .foregroundStyle(MuesliTheme.textPrimary)

                    Text(AutoTypeSetup.isAvailable
                         ? "Choose the dictation, live meeting, cleanup, Quill, and AutoType models that fit how you speak and work."
                         : "Choose the dictation, live meeting, cleanup, and Quill models that fit how you speak and work.")
                        .font(MuesliTheme.body())
                        .foregroundStyle(MuesliTheme.textSecondary)

                    Picker("Model category", selection: modelsCategorySelection) {
                        ForEach(ModelsCategory.visible) { category in
                            Text(category.title).tag(category)
                        }
                    }
                    .pickerStyle(.segmented)
                    .tint(MuesliTheme.accent)
                    .labelsHidden()
                    .frame(maxWidth: 600)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .id(FeatureTourTarget.modelLibrary.rawValue)
                    .featureTourTarget(.modelLibrary)

                    selectedCategoryContent
                    unavailableDownloadsSection
                }
                .padding(.horizontal, MuesliTheme.spacing32)
            .padding(.top, MuesliTheme.pageTop)
            .padding(.bottom, MuesliTheme.spacing32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: ModelsTourScrollRequest(target: activeFeatureTourTarget, category: appState.selectedModelsCategory)) {
                let request = ModelsTourScrollRequest(target: activeFeatureTourTarget, category: appState.selectedModelsCategory)
                guard let target = request.scrollTarget else { return }
                modelSearch = ""
                if target == .experimentalModels { showExperimental = true }
                await Task.yield()
                guard !Task.isCancelled else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    proxy.scrollTo(target.rawValue, anchor: .center)
                }
            }
        }
        .background(MuesliTheme.backgroundBase)
        .task { await controller.refreshHealthAIModelTerms() }
        .onAppear {
            controller.refreshSettingsModelAvailability(force: true)
            syncSelectionsFromActiveBackend()
            checkNemotron35Update()
            controller.checkCleanupModelUpdates()
            controller.checkDictationModelUpdates()
            loadAppleSpeechLanguageOptions()
        }
        .onChange(of: modelSearch) { _, query in
            updateModelSearchResults(query)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            refreshModelLanguageIndex()
        }
        .onChange(of: appState.modelLibrary.downloadedModels) { _, _ in
            checkNemotron35Update()
        }
        .onChange(of: appState.selectedMeetingTranscriptionBackend.model) { _, model in
            if BackendOption.nemotronFamily.contains(where: { $0.model == model }) { selectedNemotronModel = model }
        }
        .onChange(of: appState.config.tinyASRPack) { _, packID in
            if shownTinyASRPackID != packID { shownTinyASRPackID = packID }
        }
        .sheet(isPresented: $isTinyASRPackPickerPresented) {
            let shownPack = TinyASRPackCatalog.pack(id: shownTinyASRPackID) ?? appState.config.resolvedTinyASRPack
            TinyASRPackPickerSheet(
                selectedPack: shownPack,
                activePackID: appState.selectedBackend == .tinyASR || appState.selectedMeetingTranscriptionBackend == .tinyASR
                    ? appState.config.resolvedTinyASRPack.id
                    : nil,
                downloadedPackIDs: appState.settingsModelAvailability.downloadedTinyASRPackIDs
            ) { pack in
                if shownTinyASRPackID != pack.id { shownTinyASRPackID = pack.id }
            }
        }
        .onChange(of: appState.selectedBackend.model) { _, _ in
            syncSelectionsFromActiveBackend()
        }
        .alert(
            "Delete \"\(modelToDelete?.label ?? "")\"?",
            isPresented: Binding(
                get: { modelToDelete != nil },
                set: {
                    if !$0 {
                        modelToDelete = nil
                        tinyASRPackToDelete = nil
                    }
                }
            )
        ) {
            Button("Cancel", role: .cancel) {
                modelToDelete = nil
                tinyASRPackToDelete = nil
            }
            Button("Delete", role: .destructive) {
                guard let option = modelToDelete else { return }
                let pack = tinyASRPackToDelete
                modelToDelete = nil
                tinyASRPackToDelete = nil
                deleteModel(option, tinyASRPack: pack)
            }
        } message: {
            Text(modelToDelete == .tinyASR
                 ? "The \"\((tinyASRPackToDelete ?? shownTinyASRPack).title)\" TinyASR pack will be removed from this Mac. If no other TinyASR packs remain, shared helper files are removed too."
                 : "The downloaded model files will be removed from this Mac. You can download the model again later.")
        }
        .alert(
            "Delete \"\(postProcModelToDelete?.label ?? "")\"?",
            isPresented: Binding(
                get: { postProcModelToDelete != nil },
                set: { if !$0 { postProcModelToDelete = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                postProcModelToDelete = nil
            }
            Button("Delete", role: .destructive) {
                guard let option = postProcModelToDelete else { return }
                deletePostProcModel(option)
                postProcModelToDelete = nil
            }
        } message: {
            Text(postProcessorDeleteMessage)
        }
        .alert(
            postProcessorUpdateTitle,
            isPresented: Binding(
                get: { postProcModelToUpdate != nil },
                set: { if !$0 { postProcModelToUpdate = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                postProcModelToUpdate = nil
            }
            Button("Update") {
                guard let option = postProcModelToUpdate else { return }
                startPostProcDownload(option)
                postProcModelToUpdate = nil
            }
        } message: {
            Text(postProcessorUpdateMessage)
        }
        .alert(
            dictationUpdateTitle,
            isPresented: Binding(
                get: { dictationModelToUpdate != nil },
                set: { if !$0 { dictationModelToUpdate = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                dictationModelToUpdate = nil
            }
            Button("Update") {
                guard let option = dictationModelToUpdate else { return }
                startDictationReleaseUpdate(option)
                dictationModelToUpdate = nil
            }
        } message: {
            Text(dictationUpdateMessage)
        }
        .alert(
            "Delete \"\(MeetingLiveCaptionModelStore.label)\"?",
            isPresented: $showDeleteLiveCaptionModelConfirmation
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                deleteLiveCaptionModel()
            }
        } message: {
            Text("Live meetings will fall back to standard chunk-by-chunk captions until this model is downloaded again.")
        }
        .alert(
            "Delete \"\(autoTypeModelToDelete?.label ?? "")\"?",
            isPresented: Binding(
                get: { autoTypeModelToDelete != nil },
                set: { if !$0 { autoTypeModelToDelete = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {
                autoTypeModelToDelete = nil
            }
            Button("Delete", role: .destructive) {
                guard let model = autoTypeModelToDelete else { return }
                deleteAutoTypeModel(model)
                autoTypeModelToDelete = nil
            }
        } message: {
            Text(autoTypeDeleteMessage)
        }

    }

    @ViewBuilder
    private var unavailableDownloadsSection: some View {
        let options = BackendOption.incompatibleDownloadedOptions(downloadedModels)
        if !options.isEmpty {
            DisclosureGroup("Unavailable downloads", isExpanded: $showUnavailableDownloads) {
                VStack(spacing: MuesliTheme.spacing12) {
                    ForEach(options, id: \.model) { option in
                        HStack {
                            Text(option.label)
                            Spacer()
                            Button("Delete", role: .destructive) {
                                modelToDelete = option
                            }
                            .disabled(!controller.canModifyModelFiles || appState.pendingModelFileOperations[option.model] != nil)
                        }
                    }
                }
                .padding(.top, MuesliTheme.spacing12)
            }
            .font(MuesliTheme.caption())
            .foregroundStyle(MuesliTheme.textSecondary)
            .padding(MuesliTheme.spacing16)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        }
    }

    private var modelsCategorySelection: Binding<ModelsCategory> {
        Binding(
            get: { appState.selectedModelsCategory },
            set: { appState.selectedModelsCategory = $0 }
        )
    }

    private var postProcessorUpdateTitle: String {
        guard let option = postProcModelToUpdate else { return "" }
        return "Update \(option.label)?"
    }

    private var postProcessorUpdateMessage: String {
        guard let option = postProcModelToUpdate,
              let update = appState.modelLibrary.cleanupModelUpdates[option.id] else { return "" }
        let installed = appState.modelLibrary.installedCleanupReleases[option.id]
        let size = ByteCountFormatter.string(fromByteCount: update.downloadByteCount(replacing: installed), countStyle: .file)
        return (update.notes.map { $0 + "\n\n" } ?? "")
            + "\(size) download. Cleanup keeps using the current model until the update finishes."
    }

    private var dictationUpdateTitle: String {
        guard let option = dictationModelToUpdate else { return "" }
        return "Update \(option.label)?"
    }

    private var dictationUpdateMessage: String {
        guard let option = dictationModelToUpdate,
              let update = appState.modelLibrary.dictationModelUpdates[option.model] else { return "" }
        let installed = appState.modelLibrary.installedDictationReleases[option.model]
        let size = ByteCountFormatter.string(fromByteCount: update.downloadByteCount(replacing: installed), countStyle: .file)
        return (update.notes.map { $0 + "\n\n" } ?? "")
            + "\(size) download. Dictation keeps using the current model until the update finishes."
    }

    private var postProcessorDeleteMessage: String {
        guard let option = postProcModelToDelete, !option.isDownloadable else {
            return "The downloaded model files will be removed from this Mac. You can download the model again later."
        }
        return "The downloaded model files will be removed from this Mac. This legacy model is no longer available to download, so deleting it is permanent."
    }

    private var autoTypeDeleteMessage: String {
        guard let model = autoTypeModelToDelete else {
            return "The downloaded model files will be removed from this Mac. You can download the model again later."
        }
        let downloaded = eligibleAutoTypeModelsForDeletion
        let plan = AutoTypeModelDeletionPlan.plan(
            deleting: model,
            selectedModel: appState.config.autoTypeModel,
            autoTypeState: autoType.state,
            downloadedModels: downloaded
        )
        if plan.shouldTurnOffAutoType {
            return "The downloaded model files will be removed from this Mac and AutoType will turn off. You can download the model again later."
        }
        if let fallback = plan.fallbackModel {
            return "The downloaded model files will be removed from this Mac. AutoType will switch to \(fallback.label). You can download the model again later."
        }
        return "The downloaded model files will be removed from this Mac. You can download the model again later."
    }

    private var eligibleAutoTypeModelsForDeletion: Set<AutoTypeModel> {
        Set(AutoTypeModel.allCases.filter {
            autoType.state(of: $0) == .ready && appState.pendingModelFileOperations[$0.downloadID] != .deleting
        })
    }

    @ViewBuilder
    private var selectedCategoryContent: some View {
        switch appState.selectedModelsCategory {
        case .dictation:
            modelSearchField
                .id(FeatureTourTarget.modelSearch.rawValue)
                .featureTourTarget(.modelSearch)
            if modelSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                dictationModelCatalog
            } else {
                modelSearchResults
            }
        case .streaming:
            streamingSection
        case .postProcessing:
            postProcessorSection
        case .quill:
            quillSection
        case .autoType:
            autoTypeSection
        }
    }

    @ViewBuilder
    private var dictationModelCatalog: some View {
        if MuesliProASR.isSupportedHardware {
            muesliProASRCard
        }

        if CohereTranscribeModel.isSupportedHardware {
            cohereCard
        }

        familyCard(
            title: "Parakeet Family",
            subtitle: "The most responsive choices for everyday dictation, with multilingual and English-only options.",
            defaultBadge: "Recommended: Unified",
            logo: "nvidia-logo",
            selection: $selectedParakeetModel,
            options: BackendOption.compatibleOptions(BackendOption.parakeetFamily)
        )
        .id(FeatureTourTarget.parakeetFamilyCard.rawValue)
        .featureTourTarget(.parakeetFamilyCard)

        ForEach(BackendOption.compatibleOptions(BackendOption.nemotronFamily).filter(\.supportsDictation), id: \.model) { option in
            modelCard(option: option, logo: logoForBackend(option))
        }
        ForEach(BackendOption.compatibleOptions(BackendOption.standaloneFluidModels), id: \.model) { option in
            modelCard(option: option, logo: logoForBackend(option))
        }

        ForEach(BackendOption.compatibleOptions(BackendOption.systemManaged), id: \.model) { option in
            let featureTourTarget: FeatureTourTarget? = option.backend == BackendOption.appleSpeechAnalyzer.backend
                ? .appleSpeechCard
                : nil
            modelCard(
                option: option,
                logo: logoForBackend(option),
                downloadedLabel: "Available"
            )
            .id(featureTourTarget?.rawValue ?? option.model)
            .featureTourTarget(featureTourTarget)
        }

        familyCard(
            title: "Whisper",
            subtitle: "Dependable alternatives when you prefer Whisper's transcription style or need broader multilingual coverage.",
            defaultBadge: "Default: Small",
            logo: "openai-logo",
            selection: $selectedWhisperModel,
            options: BackendOption.compatibleOptions(BackendOption.whisperFamily)
        )

        if BackendOption.phonon25.isCompatible() {
            modelCard(option: .phonon25, logo: logoForBackend(.phonon25))
        }

        if BackendOption.tinyASR.isCompatible() {
            tinyASRModelCard(forMeetings: false)
                .id(FeatureTourTarget.tinyASRCard.rawValue)
                .featureTourTarget(.tinyASRCard)
        }

        if BackendOption.medASR.isCompatible() {
            modelCard(option: .medASR, logo: "google-logo")
        }

        bodhanCard(selection: $selectedBodhanCoreModel, isCore: true)
        bodhanCard(selection: $selectedBodhanFlexModel, isCore: false)
            .id(FeatureTourTarget.bodhanFlexCard.rawValue)
        experimentalSection
        comingSoonSection
    }

    private var modelSearchField: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(MuesliTheme.textSecondary)
            TextField("Search models or languages", text: $modelSearch)
                .textFieldStyle(.plain)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textPrimary)
                .accessibilityLabel("Search dictation models by name or input language")
            if !modelSearch.isEmpty {
                Button { modelSearch = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(MuesliTheme.textSecondary)
                .accessibilityLabel("Clear model search")
            }
        }
        .padding(MuesliTheme.spacing12)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1).allowsHitTesting(false))
    }

    private var modelSearchResults: some View {
        LazyVStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Text(matchingModels.isEmpty ? "No matching models on this Mac." : "\(matchingModels.count) matching models")
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textSecondary)
            ForEach(matchingModels) { result in
                let option = result.option
                if option == .tinyASR {
                    tinyASRModelCard(forMeetings: false, matchingLanguages: result.matchingLanguages)
                } else {
                    let blocked = !appState.selectedPostProcessorBackend.isCompatible(with: option)
                    modelCard(
                        option: option,
                        logo: logoForBackend(option),
                        downloadedLabel: blocked ? "Used for Cleanup" : (option.backend == "apple-speech" ? "Available" : "Downloaded"),
                        activationDisabledReason: blocked
                            ? "Unavailable while Gemma 4 is selected for cleanup. Choose another cleanup backend first." : nil,
                        matchingLanguages: result.matchingLanguages
                    )
                }
            }
            Text("Matches use documented input languages and dialects. Gemma lists published speech-recognition evaluations.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textSecondary)
        }
    }

    @ViewBuilder
    private func reduxAttribution(for option: BackendOption) -> some View {
        if option == .parakeetRedux {
            Text("[Moondream](https://huggingface.co/moondream/parakeet-redux) · [Core ML by FluidInference](https://huggingface.co/FluidInference/parakeet-redux-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
        }
    }

    @ViewBuilder
    private func inputLanguageCoverage(for option: BackendOption) -> some View {
        let languages = modelLanguageIndex.languages(for: option)
        VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            if languages.count <= 5 && !languages.isEmpty {
                Text("Languages: " + languages.map(\.name).joined(separator: ", "))
            } else if !languages.isEmpty {
                DisclosureGroup(option.backend == "gemma4-litert"
                                ? "Evaluated languages (\(languages.count))"
                                : "Languages (\(languages.count))") {
                    Text(languages.map(\.name).joined(separator: ", "))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            } else {
                Text(option.backend == "apple-speech"
                     ? "Languages are provided by macOS."
                     : "Multilingual speech; language list not yet verified.")
            }
            if !option.inputDialects.isEmpty {
                DisclosureGroup("Dialects and accents (\(option.inputDialects.count))") {
                    Text(option.inputDialects.joined(separator: ", "))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
            if let note = option.inputLanguageCoverageNote {
                Text(note)
            }
        }
        .font(MuesliTheme.caption())
        .foregroundStyle(MuesliTheme.textSecondary)
    }

    @ViewBuilder
    private var comingSoonSection: some View {
        if !BackendOption.comingSoon.isEmpty {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                SettingsSectionHeading(title: "Coming soon")
                    .padding(.top, MuesliTheme.spacing8)

                VStack(spacing: MuesliTheme.spacing12) {
                    ForEach(BackendOption.comingSoon, id: \.model) { option in
                        comingSoonCard(option: option)
                    }
                }
            }
        }
    }

    private var activeFeatureTourTarget: FeatureTourTarget? {
        appState.activeFeatureTourTarget
    }

    private var streamingSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            let options = BackendOption.compatibleOptions(BackendOption.nemotronFamily)
            SettingsSectionHeading(title: "Final meeting transcripts")
            if !options.isEmpty {
                familyCard(
                    title: "Nemotron Family",
                    subtitle: "Choose Transcribe Lite for English speaker labels or Unified for multilingual meetings.",
                    logo: "nvidia-logo", selection: $selectedNemotronModel, options: options,
                    forMeetings: true
                )
            }
            if BackendOption.tinyASR.isCompatible() {
                tinyASRModelCard(forMeetings: true)
            }
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                SettingsSectionHeading(title: "Live meetings")

                Text("Shows words while a meeting is in progress. Apple Speech and Nemotron also create the saved transcript; Parakeet is a preview only.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.leading, 2)
            }
            .padding(.top, MuesliTheme.spacing8)
            .id(FeatureTourTarget.streamingModels.rawValue)
            .featureTourTarget(.streamingModels)

            let meetingModel = appState.selectedMeetingTranscriptionBackend
            if meetingModel == .tinyASR, downloadedModels.contains(meetingModel.model) {
                let activePack = appState.config.resolvedTinyASRPack
                modelCard(
                    option: meetingModel,
                    logo: logoForBackend(meetingModel),
                    isActive: appState.config.enableLiveStreamingPartials
                        && appState.config.resolvedMeetingLiveCaptionBackend == .selectedModelBuffered,
                    onSetActive: {
                        controller.setSettingFromUI("live_transcript", value: MeetingLiveCaptionBackend.selectedModelBuffered.rawValue)
                    },
                    description: "Preview speech with your selected meeting model (\(activePack.title)). The saved transcript is generated from the recording.",
                    tinyASRPackOverride: activePack,
                    showsTinyASRControls: false
                )
            }

            if BackendOption.systemManaged.contains(.appleSpeechAnalyzer) {
                let option = BackendOption.appleSpeechAnalyzer
                modelCard(
                    option: option,
                    logo: logoForBackend(option),
                    isActive: appState.config.enableLiveStreamingPartials
                        && appState.config.resolvedMeetingLiveCaptionBackend == .appleSpeech,
                    onSetActive: {
                        controller.updateConfig {
                            $0.meetingLiveCaptionBackend = MeetingLiveCaptionBackend.appleSpeech.rawValue
                            $0.enableLiveStreamingPartials = true
                        }
                    },
                    description: "Private, on-device streaming transcription on macOS 26. Finalized speech becomes your saved transcript; your meeting model recovers any audio the stream could not finish.",
                    downloadedLabel: "Available"
                )
            }

            ForEach(BackendOption.compatibleOptions(BackendOption.streaming), id: \.model) { option in
                if let liveCaptionBackend = MeetingLiveCaptionBackend(rawValue: option.backend) {
                    modelCard(
                        option: option,
                        logo: logoForBackend(option),
                        isActive: appState.config.enableLiveStreamingPartials
                            && appState.config.resolvedMeetingLiveCaptionBackend == liveCaptionBackend,
                        onSetActive: {
                            controller.updateConfig {
                                $0.meetingLiveCaptionBackend = liveCaptionBackend.rawValue
                                $0.enableLiveStreamingPartials = true
                            }
                        }
                    )
                }
            }

            liveCaptionModelCard
        }
    }

    private var liveCaptionModelCard: some View {
        let isActive = isLiveCaptionModelDownloaded
            && appState.config.enableLiveStreamingPartials
            && appState.config.resolvedMeetingLiveCaptionBackend == .parakeetRealtimeEOU

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                brandLogo("nvidia-logo")
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(MeetingLiveCaptionModelStore.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)

                        Text(MeetingLiveCaptionModelStore.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }

                    Text("Fast English captions during meetings. A preview only; your meeting model creates the transcript you keep.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()

                if isActive {
                    Text("Active")
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.success.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if isLiveCaptionModelDownloaded {
                    Text("Ready")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            if isDownloadingLiveCaptionModel {
                downloadProgressView(
                    for: MeetingLiveCaptionModelStore.modelID,
                    fallbackProgress: liveCaptionDownloadProgress
                )
            }

            HStack(spacing: MuesliTheme.spacing8) {
                if let operation = appState.pendingModelFileOperations[MeetingLiveCaptionModelStore.modelID] {
                    modelOperationStatus(operation)
                } else if isDownloadingLiveCaptionModel {
                    modelCardButton(isCancellingLiveCaptionModelDownload ? "Pausing…" : "Cancel", prominent: false) {
                        guard !isCancellingLiveCaptionModelDownload else { return }
                        let task = liveCaptionDownloadTask
                        task?.cancel()
                        let cancellationGeneration = liveCaptionDownloadGeneration.begin()
                        isCancellingLiveCaptionModelDownload = true
                        Task {
                            let shouldCancel = await MainActor.run {
                                liveCaptionDownloadGeneration.contains(cancellationGeneration)
                            }
                            guard shouldCancel else { return }
                            await ManagedASRModelDownloader.cancelAndWait(
                                modelID: MeetingLiveCaptionModelStore.modelID
                            )
                            _ = await task?.value
                            await MainActor.run {
                                guard liveCaptionDownloadGeneration.clear(cancellationGeneration) else { return }
                                liveCaptionDownloadTask = nil
                                isDownloadingLiveCaptionModel = false
                                isCancellingLiveCaptionModelDownload = false
                                liveCaptionDownloadProgress = 0
                            }
                        }
                        liveCaptionDownloadProgress = 0
                        if let snapshot = downloadSnapshots[MeetingLiveCaptionModelStore.modelID] {
                            downloadSnapshots[MeetingLiveCaptionModelStore.modelID] = snapshot.replacing(
                                phase: .paused,
                                message: "Paused — select Download to resume"
                            )
                        }
                    }
                    .disabled(isCancellingLiveCaptionModelDownload)
                } else if isLiveCaptionModelDownloaded {
                    if !isActive {
                        modelCardButton("Set Active") {
                            controller.updateConfig {
                                $0.meetingLiveCaptionBackend = MeetingLiveCaptionBackend.parakeetRealtimeEOU.rawValue
                                $0.enableLiveStreamingPartials = true
                            }
                        }
                    }

                    modelDeleteButton("Delete live caption model") {
                        showDeleteLiveCaptionModelConfirmation = true
                    }
                    .disabled(!controller.canModifyModelFiles)
                } else {
                    modelCardButton("Download") {
                        startLiveCaptionModelDownload()
                    }
                }
            }
            modelOperationFailure(for: MeetingLiveCaptionModelStore.modelID)
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(isActive ? MuesliTheme.accent.opacity(0.6) : MuesliTheme.surfaceBorder, lineWidth: 1)
        )
    }

    private func startLiveCaptionModelDownload() {
        guard !isDownloadingLiveCaptionModel,
              appState.pendingModelFileOperations[MeetingLiveCaptionModelStore.modelID] == nil else { return }
        isCancellingLiveCaptionModelDownload = false
        isDownloadingLiveCaptionModel = true
        liveCaptionDownloadProgress = 0
        downloadSnapshots.removeValue(forKey: MeetingLiveCaptionModelStore.modelID)
        let generation = liveCaptionDownloadGeneration.begin()
        liveCaptionDownloadTask = Task {
            // Refresh once after files settle, including cancellation/failure races.
            // The controller coalesces requests and scans off the main actor.
            defer { controller.refreshSettingsModelAvailability(force: true) }
            do {
                try await MeetingLiveCaptionModelStore.download { progress in
                    Task { @MainActor in
                        guard liveCaptionDownloadGeneration.contains(generation) else { return }
                        liveCaptionDownloadProgress = progress
                    }
                } progressSnapshot: { snapshot in
                    Task { @MainActor in
                        guard liveCaptionDownloadGeneration.contains(generation) else { return }
                        downloadSnapshots[MeetingLiveCaptionModelStore.modelID] = snapshot
                        if let fraction = snapshot.fractionCompleted {
                            liveCaptionDownloadProgress = fraction
                        }
                    }
                }
                guard !Task.isCancelled,
                      liveCaptionDownloadGeneration.contains(generation)
                else { return }
                isLiveCaptionModelDownloaded = true
            } catch is CancellationError {
                // Cancellation is an expected user action.
            } catch {
                fputs("[muesli-native] live caption model download failed: \(error)\n", stderr)
            }
            guard liveCaptionDownloadGeneration.clear(generation) else { return }
            isDownloadingLiveCaptionModel = false
            isCancellingLiveCaptionModelDownload = false
            liveCaptionDownloadProgress = 0
            liveCaptionDownloadTask = nil
            if isLiveCaptionModelDownloaded {
                downloadSnapshots.removeValue(forKey: MeetingLiveCaptionModelStore.modelID)
            }
        }
    }

    private func deleteLiveCaptionModel() {
        let modelID = MeetingLiveCaptionModelStore.modelID
        guard let mutation = controller.beginModelFileOperation(.deleting, modelID: modelID) else { return }
        Task {
            var failure: String?
            defer { controller.endModelFileOperation(mutation, modelID: modelID, failure: failure) }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try MeetingLiveCaptionModelStore.delete()
                }.value
                isLiveCaptionModelDownloaded = false
                if appState.config.resolvedMeetingLiveCaptionBackend == .parakeetRealtimeEOU {
                    controller.updateConfig { $0.enableLiveStreamingPartials = false }
                }
            } catch {
                fputs("[muesli-native] live caption model delete failed: \(error)\n", stderr)
                failure = "Couldn’t delete \(MeetingLiveCaptionModelStore.label): \(error.localizedDescription)"
                isLiveCaptionModelDownloaded = MeetingLiveCaptionModelStore.isDownloaded()
            }
        }
    }

    private var experimentalSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            Button {
                showExperimental.toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: MuesliTheme.spacing12) {
                    VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                        HStack(spacing: 6) {
                            Image(systemName: showExperimental ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(MuesliTheme.textTertiary)

                            Text("Experimental")
                                .font(MuesliTheme.headline())
                                .foregroundStyle(MuesliTheme.textPrimary)
                        }

                        Text("Early models for specific languages and evaluation. Results vary; try them with your own voice before relying on them.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }

                    Spacer()

                    Text("Early access")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(Capsule())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .featureTourTarget(.experimentalModels)

            if showExperimental {
                VStack(spacing: MuesliTheme.spacing12) {
                    ForEach(BackendOption.compatibleOptions(BackendOption.experimental), id: \.model) { option in
                        if !appState.selectedPostProcessorBackend.isCompatible(with: option) {
                            modelCard(
                                option: option,
                                logo: logoForBackend(option),
                                downloadedLabel: "Used for Cleanup",
                                activationDisabledReason: "Unavailable while Gemma 4 is selected for cleanup. Choose another cleanup backend first."
                            )
                        } else {
                            modelCard(option: option, logo: logoForBackend(option))
                        }
                    }
                }
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
        )
        .id(FeatureTourTarget.experimentalModels.rawValue)
    }



    @ViewBuilder
    private var cohereCard: some View {
        let variants = BackendOption.compatibleOptions(BackendOption.cohereFamily)
        if let selected = variants.first(where: { $0.model == selectedCohereModel }) ?? variants.first {
            modelCard(
                option: selected,
                logo: "cohere-logo",
                title: "Cohere Transcribe 2",
                precisionSelection: $selectedCohereModel
            )
        }
    }

    private var shownTinyASRPack: TinyASRPack {
        TinyASRPackCatalog.pack(id: shownTinyASRPackID) ?? appState.config.resolvedTinyASRPack
    }

    @ViewBuilder
    private func tinyASRModelCard(forMeetings: Bool, matchingLanguages: [String] = []) -> some View {
        let option = BackendOption.tinyASR
        let pack = shownTinyASRPack
        let downloadedIDs = appState.settingsModelAvailability.downloadedTinyASRPackIDs
        let isPackDownloaded = downloadedIDs.contains(pack.id)
        let isActive = forMeetings
            ? (appState.selectedMeetingTranscriptionBackend == option && isPackDownloaded && appState.config.resolvedTinyASRPack.id == pack.id)
            : (appState.selectedBackend == option && isPackDownloaded && appState.config.resolvedTinyASRPack.id == pack.id)
        let extraCount = downloadedIDs.count
        let desc = extraCount > 1
            ? "\(option.description) \(extraCount) packs downloaded."
            : option.description

        modelCard(
            option: option,
            logo: "telegram-logo",
            isActive: isActive,
            onSetActive: {
                Task { @MainActor in
                    await controller.activateTinyASR(pack: pack, forMeetings: forMeetings)
                }
            },
            description: desc,
            actionTitle: forMeetings ? "Use for meetings" : "Set Active",
            matchingLanguages: matchingLanguages
        )
    }

    @ViewBuilder
    private func tinyASRControls(isLocked: Bool) -> some View {
        let pack = shownTinyASRPack
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                Text("Pack")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .frame(width: 64, alignment: .leading)

                Button {
                    isTinyASRPackPickerPresented = true
                } label: {
                    HStack(spacing: MuesliTheme.spacing4) {
                        Text(pack.title)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(MuesliTheme.captionMedium())
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .padding(.horizontal, MuesliTheme.spacing8)
                    .padding(.vertical, 4)
                    .background(MuesliTheme.surfacePrimary)
                    .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                    .overlay(
                        RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                            .allowsHitTesting(false)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isLocked)

                Text(pack.estimatedSizeLabel)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            if pack.languageCodes.count > 1 && appState.config.resolvedTinyASRPack.id == pack.id {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    let allowed = Set([TinyASRPackCatalog.autoLanguageCode] + pack.languageCodes)
                    MuesliSettingControl(controller: controller, id: "tinyasr_language", allowedChoiceIDs: allowed)
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 220, alignment: .leading)
                        .disabled(isLocked)
                }
            }
        }
    }

    @ViewBuilder
    private var muesliProASRCard: some View {
        let variants = BackendOption.compatibleOptions(BackendOption.muesliProASRFamily)
        if let selected = variants.first(where: { $0.model == selectedMuesliProASRModel }) ?? variants.first {
            modelCard(
                option: selected,
                logo: "muesli_app_icon",
                title: "Muesli Pro ASR",
                precisionSelection: $selectedMuesliProASRModel
            )
        }
    }

    @ViewBuilder
    private func bodhanCard(selection: Binding<String>, isCore: Bool) -> some View {
        let variants = BackendOption.compatibleOptions(BackendOption.bodhanFamily).filter { BodhanModel(rawValue: $0.model)?.isCore == isCore }
        if let selected = variants.first(where: { $0.model == selection.wrappedValue }) ?? variants.first {
            modelCard(option: selected, logo: "bodhan-logo",
                         title: isCore ? "Bodhan Core" : "Bodhan Flex",
                         precisionSelection: selection)
        }
    }













    private var postProcessorSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            let gemma = Gemma4LiteRTModel.allCases.filter { BackendOption.gemma4LiteRT($0).isCompatible() }
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                SettingsSectionHeading(title: "Cleanup")

                Text(PostProcessorOption.cleanupSectionIntro(listsGeneralGemma: gemma.contains { !$0.isCleanupOnly }))
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.leading, 2)
            }
            .padding(.top, MuesliTheme.spacing8)
            .id(FeatureTourTarget.cleanupModels.rawValue)
            .featureTourTarget(.cleanupModels)

            let updates = appState.modelLibrary.cleanupModelUpdates
            let managed = PostProcessorOption.all.filter { $0.cleanupSlot != nil }
            VStack(spacing: MuesliTheme.spacing12) {
                let ordered = managed.filter { updates[$0.id] != nil } + managed.filter { updates[$0.id] == nil }
                ForEach(ordered) { option in postProcModelCard(option) }
                ForEach(gemma.filter(\.isCleanupOnly)) { model in
                    gemmaCleanupModelCard(model)
                }

                DisclosureGroup(isExpanded: $showLegacyCleanupModels) {
                    VStack(spacing: MuesliTheme.spacing12) {
                        ForEach(PostProcessorOption.all.filter { $0.cleanupSlot == nil }) { option in
                            postProcModelCard(option)
                        }
                        ForEach(gemma.filter { !$0.isCleanupOnly }) { model in
                            gemmaCleanupModelCard(model)
                        }
                    }
                    .padding(.top, MuesliTheme.spacing12)
                } label: {
                    Text("Legacy and other models")
                        .font(MuesliTheme.headline())
                        .foregroundStyle(MuesliTheme.textPrimary)
                }
                .padding(MuesliTheme.spacing16)
                .background(MuesliTheme.backgroundRaised)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
            }
        }
    }

    // MARK: - AutoType

    private var autoTypeSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                SettingsSectionHeading(title: "AutoType")
                Text("The model that suggests your next words as you type. All run on this Mac; smaller ones answer faster.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.leading, 2)
            }
            .padding(.top, MuesliTheme.spacing8)

            VStack(spacing: MuesliTheme.spacing12) {
                ForEach(AutoTypeModel.allCases) { model in
                    autoTypeModelCard(model)
                }
            }
        }
    }

    private func autoTypeModelCard(_ model: AutoTypeModel) -> some View {
        let state = autoType.state(of: model)
        let isSelected = appState.config.autoTypeModel == model
        let isInUse = isSelected && state == .ready

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                brandLogo(model.logo)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(model.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                        if model.isRecommended {
                            Text("Recommended")
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.onAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(MuesliTheme.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text(model.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    Text(model.summary)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()

                if isInUse {
                    Text("AutoType Active")
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.success.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if state == .ready {
                    Text("Downloaded")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            if case .downloading(let fraction) = state {
                downloadProgressView(for: model.downloadID, fallbackProgress: fraction,
                                     snapshot: autoType.downloadSnapshots[model])
            }
            if case .failed(let message) = state {
                Label("Download failed: \(message)", systemImage: "exclamationmark.triangle")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.destructiveText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                HStack(spacing: MuesliTheme.spacing8) {
                    if let operation = appState.pendingModelFileOperations[model.downloadID] {
                        modelOperationStatus(operation)
                    } else {
                        switch state {
                        case .downloading:
                            modelCardButton("Pause", prominent: false) { autoType.cancelDownload(model) }
                        case .ready:
                            if !isSelected {
                                modelCardButton("Use for AutoType") {
                                    controller.setSettingFromUI("cotypist_model", value: model.rawValue)
                                }
                            }
                            modelDeleteButton("Delete \(model.label)") {
                                autoTypeModelToDelete = model
                            }
                            .disabled(!controller.canModifyModelFiles)
                        case .missing, .failed:
                            modelCardButton("Download") { autoType.download(model) }
                        case .unavailable:
                            Text("Coming soon")
                                .font(MuesliTheme.caption())
                                .foregroundStyle(MuesliTheme.textTertiary)
                        }
                    }
                }
                modelOperationFailure(for: model.downloadID)
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(isInUse ? MuesliTheme.accent.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: isInUse ? 1.5 : 1)
        )
    }

    private func deleteAutoTypeModel(_ model: AutoTypeModel) {
        let modelID = model.downloadID
        guard let mutation = controller.beginModelFileOperation(.deleting, modelID: modelID) else { return }
        let plan = AutoTypeModelDeletionPlan.plan(
            deleting: model,
            selectedModel: appState.config.autoTypeModel,
            autoTypeState: autoType.state,
            downloadedModels: eligibleAutoTypeModelsForDeletion
        )
        if let fallback = plan.fallbackModel {
            controller.updateConfig { $0.autoTypeModel = fallback }
            AutoTypeService.shared.modelChanged()
        } else if plan.shouldTurnOffAutoType {
            autoType.setOn(false)
        }
        AutoTypeService.shared.unloadEngineIfLoaded(model)
        Task {
            var failure: String?
            defer { controller.endModelFileOperation(mutation, modelID: modelID, failure: failure) }
            do {
                try await autoType.deleteFiles(for: model)
            } catch {
                fputs("[muesli-native] AutoType model delete failed for \(model.rawValue): \(error)\n", stderr)
                failure = "Couldn’t delete \(model.label): \(error.localizedDescription)"
            }
        }
    }

    /// Card actions keep their pill inside the label, so the whole pill is clickable.
    private func modelCardButton(_ title: String, prominent: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(MuesliTheme.font(size: 12, weight: .medium))
                .padding(.horizontal, MuesliTheme.spacing12)
                .padding(.vertical, 4)
        }
        .buttonStyle(.muesli(prominent ? .tinted : .secondary, bordered: false))
    }

    private func modelDeleteButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 12))
                .foregroundStyle(MuesliTheme.destructiveText)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.muesli(.quiet))
        .help(title)
        .accessibilityLabel(title)
    }

    private var quillSection: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                SettingsSectionHeading(title: "Quill")
                Text("Local models for rewriting selected text or writing at the cursor. Download one, choose Use for Quill, then turn on Quill in Settings. Downloads are shared with cleanup.")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .padding(.leading, 2)
            }
            ForEach(Gemma4LiteRTModel.generalPurpose.filter { BackendOption.gemma4LiteRT($0).isCompatible() }) { model in
                gemmaCleanupModelCard(model, forQuill: true)
            }
        }
        .padding(.top, MuesliTheme.spacing8)
    }

    private func selectQuillModel(backend: TranscriptCleanupBackendOption, model: String) {
        controller.updateConfig {
            $0.quilBackend = backend.backend
            $0.quilModel = model
        }
        if appState.config.enableQuilMode {
            _ = controller.ensureQuilModelIsAvailable()
        }
    }

    private func gemmaCleanupModelCard(_ model: Gemma4LiteRTModel, forQuill: Bool = false) -> some View {
        let option = BackendOption.gemma4LiteRT(model)
        let isDownloaded = option == .tinyASR
            ? appState.settingsModelAvailability.downloadedTinyASRPackIDs.contains(shownTinyASRPack.id)
            : downloadedModels.contains(option.model)
        let isCompatible = forQuill || TranscriptCleanupBackendOption.gemma4LiteRT
            .isCompatible(with: appState.selectedBackend)

        return modelCard(
            option: option,
            logo: model == .muesliCleanupV2 ? "muesli_app_icon" : "google-logo",
            isActive: isDownloaded
                && (forQuill
                    ? appState.config.quilBackend == TranscriptCleanupBackendOption.gemma4LiteRT.backend && appState.config.quilModel == model.repoID
                    : appState.selectedPostProcessorBackend == .gemma4LiteRT && appState.config.postProcessorGemmaModel == model.repoID),
            onSetActive: {
                if forQuill {
                    selectQuillModel(backend: .gemma4LiteRT, model: model.repoID)
                } else {
                    controller.selectGemma4PostProcessor(model)
                }
            },
            description: model.isCleanupOnly ? option.description : forQuill
                ? "An experimental local model for rewriting and generating text with Quill. Shares its download with dictation and cleanup."
                : "An experimental local option for filler removal, formatting, and obvious transcript errors. It shares the \(model.label) download with dictation and Quill.",
            activeLabel: forQuill ? "Quill Selected" : "Cleanup Active",
            downloadedLabel: isCompatible ? "Downloaded" : "Used for Dictation",
            actionTitle: forQuill ? "Use for Quill" : "Use for Cleanup",
            activationDisabledReason: isCompatible
                ? nil
                : "Unavailable while Gemma 4 is selected for dictation. Choose another dictation model first."
        )
    }

    private func postProcModelCard(_ option: PostProcessorOption, forQuill: Bool = false) -> some View {
        let isDownloaded = downloadedPostProcModels.contains(option.id)
        let isActive = isDownloaded && (forQuill
            ? appState.config.quilBackend == TranscriptCleanupBackendOption.local.backend && appState.config.quilModel == option.id
            : appState.selectedPostProcessorBackend == .local && appState.activePostProcessor.id == option.id)
        let isDownloading = downloadingPostProcModels.contains(option.id)
        let progress = downloadProgressPostProc[option.id] ?? 0
        let showsDownloadStatus = shouldShowDownloadStatus(for: option.id, isDownloading: isDownloading)
        let availableUpdate = forQuill || !isDownloaded ? nil : appState.modelLibrary.cleanupModelUpdates[option.id]

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                brandLogo(option.logoResourceName)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(option.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)

                        Text(option.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }

                    Text(forQuill ? "A local model for rewriting selected text and generating text at the cursor. Shares its download with cleanup." : option.description)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()

                if isActive {
                    Text(forQuill ? "Quill Selected" : "Cleanup Active")
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.success.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if isDownloaded {
                    Text("Downloaded")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            if showsDownloadStatus {
                downloadProgressView(
                    for: option.id,
                    fallbackProgress: progress,
                    fallbackMessage: downloadMessages[option.id],
                    isDownloading: isDownloading
                )
            }

            HStack(spacing: MuesliTheme.spacing8) {
                if let operation = appState.pendingModelFileOperations[option.id] {
                    modelOperationStatus(operation)
                } else if isDownloading {
                    modelCardButton(appState.modelLibrary.cancellingDownloads.contains(option.id) ? "Pausing…" : "Pause", prominent: false) {
                        cancelPostProcDownload(option)
                    }
                    .disabled(appState.modelLibrary.cancellingDownloads.contains(option.id))
                } else if isDownloaded {
                    if let availableUpdate {
                        modelCardButton("Update") {
                            postProcModelToUpdate = option
                        }
                        .disabled(!controller.canModifyModelFiles)
                        .help(availableUpdate.notes ?? "An improved version of this model is available.")
                    }
                    if !isActive {
                        // Until updated, choosing this card runs the older model.
                        modelCardButton(forQuill ? "Use for Quill"
                                        : availableUpdate != nil ? "Use Legacy for Cleanup" : "Use for Cleanup") {
                            if forQuill {
                                selectQuillModel(backend: .local, model: option.id)
                            } else {
                                controller.selectPostProcessor(option)
                            }
                        }
                    }

                    modelDeleteButton("Delete \(option.label)") {
                        postProcModelToDelete = option
                    }
                } else if option.isDownloadable {
                    modelCardButton("Download") {
                        startPostProcDownload(option, forQuill: forQuill)
                    }
                } else {
                    Text("No longer available")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
            }
            modelOperationFailure(for: option.id)
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(isActive ? MuesliTheme.accent.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: isActive ? 1.5 : 1)
        )
    }

    private func familyCard(
        title: String,
        subtitle: String,
        defaultBadge: String? = nil,
        logo: String? = nil,
        selection: Binding<String>,
        options: [BackendOption],
        forMeetings: Bool = false
    ) -> some View {
        let selectedOption = options.first(where: { $0.model == selection.wrappedValue }) ?? options[0]
        let liveFinal = forMeetings && appState.config.enableLiveStreamingPartials && appState.config.resolvedMeetingLiveCaptionBackend.producesFinalTranscript
        let isActive = forMeetings ? (!liveFinal && appState.selectedMeetingTranscriptionBackend == selectedOption) : appState.selectedBackend == selectedOption
        let isDownloaded = downloadedModels.contains(selectedOption.model)
        let isDownloading = downloadingModels.contains(selectedOption.model)
        let progress = downloadProgress[selectedOption.model] ?? 0
        let showsDownloadStatus = shouldShowDownloadStatus(for: selectedOption.model, isDownloading: isDownloading)
        let incompatibilityReason = selectedOption.incompatibilityReason()

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                brandLogo(logo)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(title)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)

                        if let defaultBadge {
                            Text(defaultBadge)
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.accentText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(MuesliTheme.accentSubtle)
                                .clipShape(Capsule())
                        }
                    }

                    Text(subtitle)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }

                Spacer()

                familyStatusBadge(isActive: isActive, isDownloaded: isDownloaded)
            }

            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                Text("Variant")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .frame(width: 52, alignment: .leading)

                Picker("", selection: selection) {
                    ForEach(options, id: \.model) { option in
                        Text(option.label).tag(option.model)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 220, alignment: .leading)
                .disabled(incompatibilityReason != nil)

                Text(selectedOption.sizeLabel)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            Text(selectedOption.description)
                .font(MuesliTheme.caption())
                .foregroundStyle(incompatibilityReason == nil ? MuesliTheme.textSecondary : MuesliTheme.textTertiary)

            inputLanguageCoverage(for: selectedOption)

            reduxAttribution(for: selectedOption)

            if selectedOption.supportsWhisperLanguageSelection {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "whisper_language",
                        allowedChoiceIDs: Set(WhisperKitLanguage.choices(for: selectedOption.model).map(\.rawValue)))
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)
                }
            }

            parakeetLanguageControls(for: selectedOption)

            if showsDownloadStatus, incompatibilityReason == nil {
                downloadProgressView(
                    for: selectedOption.model,
                    fallbackProgress: progress,
                    fallbackMessage: downloadMessages[selectedOption.model],
                    isDownloading: isDownloading
                )
            }

            if let incompatibilityReason {
                Label(incompatibilityReason, systemImage: "exclamationmark.triangle")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            actionButtons(
                for: selectedOption,
                isActive: isActive,
                isDownloaded: isDownloaded,
                isDownloading: isDownloading,
                actionTitle: forMeetings ? "Use for meetings" : "Set Active",
                activationDisabledReason: liveFinal ? "The live meeting model produces the final transcript." : nil,
                incompatibilityReason: incompatibilityReason,
                onSetActive: forMeetings ? {
                    controller.setSettingFromUI("meeting_model", value: selectedOption.backend + ":" + selectedOption.model)
                } : nil
            )
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(isActive ? MuesliTheme.accent.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: isActive ? 1.5 : 1)
        )
    }

    @ViewBuilder
    private func familyStatusBadge(isActive: Bool, isDownloaded: Bool) -> some View {
        if isActive {
            Text("Active")
                .font(MuesliTheme.font(size: 11, weight: .semibold))
                .foregroundStyle(MuesliTheme.successText)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MuesliTheme.success.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else if isDownloaded {
            Text("Downloaded")
                .font(MuesliTheme.metadata())
                .foregroundStyle(MuesliTheme.textTertiary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }

    @ViewBuilder
    private func downloadProgressView(
        for modelID: String,
        fallbackProgress: Double,
        fallbackMessage: String? = nil,
        isDownloading: Bool = true,
        snapshot externalSnapshot: ModelDownloadProgress? = nil
    ) -> some View {
        // Downloads this view doesn't own (AutoType's) pass their snapshot in.
        if let snapshot = externalSnapshot ?? downloadSnapshots[modelID] {
            VStack(alignment: .leading, spacing: 4) {
                if snapshot.phase != .preparing {
                    ProgressView(value: snapshot.fractionCompleted ?? fallbackProgress)
                        .tint(MuesliTheme.accent)
                }

                if let currentFile = snapshot.currentFile?.split(separator: "/").last.map(String.init), !currentFile.isEmpty {
                    Text("\(downloadPhaseLabel(snapshot.phase)): \(currentFile)")
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(MuesliTheme.textSecondary)
                } else {
                    Text(snapshot.message ?? downloadPhaseLabel(snapshot.phase))
                        .font(MuesliTheme.captionMedium())
                        .foregroundStyle(snapshot.phase == .failed ? MuesliTheme.destructiveText : MuesliTheme.textSecondary)
                }

                if let detail = downloadDetailText(snapshot), !detail.isEmpty {
                    Text(detail)
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                // Only show a moving bar while a download is actually in flight — a failure with
                // no snapshot (e.g. an instant OS-compatibility rejection) can leave a stale
                // message behind with nothing in progress to animate.
                if isDownloading {
                    ProgressView(value: fallbackProgress)
                        .tint(MuesliTheme.accent)
                }
                Text(fallbackMessage ?? "\(Int(fallbackProgress * 100))% downloading...")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
        }
    }

    private func downloadPhaseLabel(_ phase: ModelDownloadPhase) -> String {
        switch phase {
        case .downloading: return "Downloading"
        case .preparing: return "Preparing"
        case .ready: return "Ready"
        case .paused: return "Download paused"
        case .failed: return "Failed"
        }
    }

    private func downloadDetailText(_ snapshot: ModelDownloadProgress) -> String? {
        var details: [String] = []
        if snapshot.totalFileCount > 0 {
            let completed = min(max(snapshot.completedFileCount, 0), snapshot.totalFileCount)
            let remaining = snapshot.totalFileCount - completed
            details.append("\(completed) of \(snapshot.totalFileCount) \(downloadFileNoun(snapshot.totalFileCount))")
            if remaining > 0 {
                details.append("\(remaining) \(downloadFileNoun(remaining)) left")
            }
        }
        if let total = snapshot.totalBytes, total > 0 {
            details.append("\(ModelDownloadDisplayFormatting.bytes(snapshot.completedBytes)) / \(ModelDownloadDisplayFormatting.bytes(total))")
            if snapshot.completedBytes < total {
                details.append("\(ModelDownloadDisplayFormatting.bytes(total - snapshot.completedBytes)) left")
            }
        } else if let currentTotal = snapshot.currentFileTotalBytes, currentTotal > 0 {
            details.append("\(ModelDownloadDisplayFormatting.bytes(snapshot.currentFileCompletedBytes)) / \(ModelDownloadDisplayFormatting.bytes(currentTotal))")
            if snapshot.currentFileCompletedBytes < currentTotal {
                details.append("\(ModelDownloadDisplayFormatting.bytes(currentTotal - snapshot.currentFileCompletedBytes)) left in file")
            }
        }
        if snapshot.phase == .downloading {
            if snapshot.bytesPerSecond > 0 {
                details.append("\(ModelDownloadDisplayFormatting.rate(snapshot.bytesPerSecond))")
            }
            if let eta = snapshot.estimatedSecondsRemaining,
               let formattedETA = ModelDownloadDisplayFormatting.eta(eta) {
                details.append("\(formattedETA) left")
            }
            if snapshot.retryCount > 0 {
                details.append("retry \(snapshot.retryCount)/3")
            }
        } else if let message = snapshot.message, !message.isEmpty {
            details.append(message)
        }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    private func downloadFileNoun(_ count: Int) -> String {
        count == 1 ? "file" : "files"
    }

    private func shouldShowDownloadStatus(for modelID: String, isDownloading: Bool) -> Bool {
        guard let phase = downloadSnapshots[modelID]?.phase else {
            return isDownloading || downloadMessages[modelID] != nil
        }
        return isDownloading || phase == .paused || phase == .failed
    }

    @ViewBuilder
    private func brandLogo(_ name: String?) -> some View {
        if let name {
            Group {
                if name == "apple-system-logo" {
                    Image(systemName: "apple.logo")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(MuesliTheme.textPrimary)
                } else if name == "openai-logo" {
                    OpenAILogoShape()
                        .fill(MuesliTheme.textPrimary)
                        .frame(width: 23, height: 23)
                } else if let url = Bundle.main.url(forResource: name, withExtension: "png")
                    ?? Bundle.main.url(forResource: name, withExtension: "svg"),
                    let nsImage = NSImage(contentsOf: url) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 24, height: 24)
                        .frame(width: 32, height: 32)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
        }
    }

    private func logoForBackend(_ option: BackendOption) -> String? {
        if option.isMuesliProASR { return "muesli_app_icon" }
        if let entry = FluidCatalogModel(rawValue: option.model) { return entry.logo }
        if option == .phonon25 { return "fermion-logo" }
        switch option.backend {
        case "fluidaudio": return "nvidia-logo"
        case "parakeet-unified": return "nvidia-logo"
        case "whisper": return "openai-logo"
        case "medasr": return "google-logo"
        case "tinyasr": return "telegram-logo"
        case "cohere": return "cohere-logo"
        case "qwen": return "qwen-logo"
        case "nemotron35": return "nvidia-logo"
        case "bodhan": return "bodhan-logo"
        case "sensevoice": return "qwen-logo"
        case "gemma4-litert": return "google-logo"
        case "apple-speech": return "apple-system-logo"
        default: return nil
        }
    }

    @ViewBuilder
    private func actionButtons(
        for option: BackendOption,
        isActive: Bool,
        isDownloaded: Bool,
        isDownloading: Bool,
        actionTitle: String = "Set Active",
        availableUpdate: DictationModelRelease? = nil,
        activationDisabledReason: String? = nil,
        incompatibilityReason: String? = nil,
        tinyASRPackForCard: TinyASRPack? = nil,
        onSetActive: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: MuesliTheme.spacing8) {
                // A delete/update in flight replaces Set Active and Delete, so neither can
                // select or remove a model while its files are changing.
                if let operation = appState.pendingModelFileOperations[option.model] {
                    modelOperationStatus(operation)
                } else if isDownloading {
                    modelCardButton(appState.modelLibrary.cancellingDownloads.contains(option.model) ? "Pausing…" : "Pause", prominent: false) {
                        cancelDownload(option)
                    }
                    .disabled(appState.modelLibrary.cancellingDownloads.contains(option.model))
                } else if isDownloaded {
                    if let availableUpdate {
                        modelCardButton("Update", prominent: true) {
                            dictationModelToUpdate = option
                        }
                        .disabled(incompatibilityReason != nil || !controller.canModifyModelFiles)
                        .help(incompatibilityReason ?? availableUpdate.notes ?? "Update \(option.label)")
                    }
                    if !isActive {
                        let disabledReason = incompatibilityReason ?? activationDisabledReason
                        let activateTitle = availableUpdate != nil ? "Use Legacy" : actionTitle
                        modelCardButton(activateTitle, prominent: availableUpdate == nil) {
                            if let onSetActive {
                                onSetActive()
                            } else {
                                controller.selectBackend(option)
                            }
                        }
                        .disabled(disabledReason != nil)
                        .help(disabledReason ?? activateTitle)
                    }

                    if !option.isSystemManaged {
                        modelDeleteButton("Delete \(option.label)") {
                            tinyASRPackToDelete = option == .tinyASR ? (tinyASRPackForCard ?? shownTinyASRPack) : nil
                            modelToDelete = option
                        }
                        .disabled(!controller.canModifyModelFiles)
                    }
                } else {
                    modelCardButton("Download") {
                        startDownload(option, tinyASRPackOverride: tinyASRPackForCard)
                    }
                    .disabled(incompatibilityReason != nil)
                    .help(incompatibilityReason ?? "Download")
                }
            }
            modelOperationFailure(for: option.model)
        }
    }

    private func modelOperationStatus(_ operation: ModelFileOperation) -> some View {
        HStack(spacing: MuesliTheme.spacing8) {
            ProgressView().controlSize(.small)
            Text(operation == .deleting ? "Deleting…" : "Updating…")
                .font(MuesliTheme.font(size: 12, weight: .medium))
                .foregroundStyle(MuesliTheme.textSecondary)
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func modelOperationFailure(for modelID: String) -> some View {
        if let failure = appState.modelFileOperationErrors[modelID] {
            Label(failure, systemImage: "exclamationmark.triangle")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.destructiveText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func parakeetLanguageControls(for option: BackendOption) -> some View {
        if option.backend == BackendOption.parakeetMultilingual.backend {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                Text("Language")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .frame(width: 64, alignment: .leading)

                MuesliSettingControl(controller: controller, id: "parakeet_language")
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 220, alignment: .leading)
                .disabled(option.incompatibilityReason() != nil)
            }

            Text(option == .phonon25 ? "Filters writing script." : "Filters writing script; Parakeet v2 ignores this setting.")
                .font(MuesliTheme.caption())
                .foregroundStyle(MuesliTheme.textTertiary)
        }
    }

    private func modelCard(
        option: BackendOption,
        logo: String? = nil,
        title: String? = nil,
        precisionSelection: Binding<String>? = nil,
        isActive activeOverride: Bool? = nil,
        onSetActive: (() -> Void)? = nil,
        description: String? = nil,
        activeLabel: String = "Active",
        downloadedLabel: String = "Downloaded",
        actionTitle: String = "Set Active",
        activationDisabledReason: String? = nil,
        matchingLanguages: [String] = [],
        tinyASRPackOverride: TinyASRPack? = nil,
        showsTinyASRControls: Bool = true
    ) -> some View {
        let isActive = activeOverride ?? (appState.selectedBackend == option)
        let effectiveTinyASRPack = tinyASRPackOverride ?? shownTinyASRPack
        let isDownloaded = option == .tinyASR
            ? appState.settingsModelAvailability.downloadedTinyASRPackIDs.contains(effectiveTinyASRPack.id)
            : downloadedModels.contains(option.model)
        let isDownloading = downloadingModels.contains(option.model)
        let progress = downloadProgress[option.model] ?? 0
        let showsDownloadStatus = shouldShowDownloadStatus(for: option.model, isDownloading: isDownloading)
        let incompatibilityReason = option.incompatibilityReason()

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            if !matchingLanguages.isEmpty {
                Label(matchingLanguages.joined(separator: ", "), systemImage: "globe")
                    .font(MuesliTheme.callout())
                    .foregroundStyle(MuesliTheme.accentText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Matching languages: " + matchingLanguages.joined(separator: ", "))
            }

            HStack(alignment: .top, spacing: MuesliTheme.spacing12) {
                brandLogo(logo)
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(title ?? option.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(incompatibilityReason == nil ? MuesliTheme.textPrimary : MuesliTheme.textTertiary)

                        if option.recommended {
                            Text("Recommended")
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.onAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(MuesliTheme.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }

                        Text(option.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }

                    Text(description ?? option.description)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(incompatibilityReason == nil ? MuesliTheme.textSecondary : MuesliTheme.textTertiary)
                }

                Spacer()

                // Status badge — Incompatible takes priority over Active/Downloaded.
                if let incompatibilityReason {
                    Text("Incompatible")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .help(incompatibilityReason)
                } else if isActive {
                    Text(activeLabel)
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                        .foregroundStyle(MuesliTheme.successText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.success.opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if isDownloaded {
                    Text(downloadedLabel)
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(MuesliTheme.surfacePrimary)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }

            if option.backend != "gemma4-litert" || !Gemma4LiteRTModel.resolved(option.model).isCleanupOnly {
                inputLanguageCoverage(for: option)
            }
            reduxAttribution(for: option)

            if BackendOption.experimental.contains(option) {
                Text("Experimental")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textSecondary)
            }
            if option.model == Gemma4LiteRTModel.medGemma2.repoID {
                Text("[Google MedGemma 2](https://huggingface.co/google/medgemma-2-E4B-it) · [MLX export](https://huggingface.co/nativ-community/medgemma-2-E4B-it-4bit) · [Model terms](https://developers.google.com/health-ai-developer-foundations/terms)")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            if option == .medASR {
                Text("[Google](https://huggingface.co/google/medasr) · English · [Model terms](https://developers.google.com/health-ai-developer-foundations/terms)")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            if isActive, case .terms(let license) = controller.modelSetupPrerequisite(for: option) {
                Button("Review terms") {
                    controller.requestHealthAIModelLicense(license) {
                        if option == .medASR && appState.selectedBackend == option { controller.selectBackend(option) }
                    }
                }
            }

            if option == .phonon25 {
                Text("[Fermion Research](https://huggingface.co/FermionResearch/Phonon-2.5) · [Core ML conversion](https://huggingface.co/Muesli-HQ/phonon-2.5-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            if option == FluidCatalogModel.speechPro.option {
                Text("[Fluid Speech Pro by FluidVoice](https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-mlx), built on NVIDIA Parakeet TDT 0.6B v3 and Moondream Parakeet Ultra · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                    .font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
            }
            if option == FluidCatalogModel.barkClean.option {
                Text("[Conway Research](https://huggingface.co/LoyalAI) · [Core ML by Fluid Inference](https://huggingface.co/FluidInference/bark-3.0-coreml) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }
            if option == FluidCatalogModel.canary.option {
                MuesliSettingControl(controller: controller, id: "canary_language_pair")
            }
            parakeetLanguageControls(for: option)

            if option.backend == BackendOption.cohereTranscribe.backend {
                if let precisionSelection {
                    HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                        Text("Size")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                            .frame(width: 64, alignment: .leading)

                        Picker("Precision", selection: precisionSelection) {
                            ForEach(CohereTranscribeModel.allCases, id: \.rawValue) { variant in
                                let hasUpdate = appState.modelLibrary.dictationModelUpdates[variant.rawValue] != nil
                                Text(hasUpdate ? "\(variant.tierLabel) (Update)" : variant.tierLabel)
                                    .tag(variant.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 170, alignment: .leading)
                        .disabled(isDownloading || incompatibilityReason != nil)
                    }
                }
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "cohere_language")
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)
                }
            }

            if option.isMuesliProASR, let precisionSelection {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Version")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    Picker("Precision", selection: precisionSelection) {
                        ForEach(MuesliProASRModel.allCases, id: \.rawValue) { variant in
                            let hasUpdate = appState.modelLibrary.dictationModelUpdates[variant.rawValue] != nil
                            Text(hasUpdate ? "\(variant.tierLabel) (Update)" : variant.tierLabel)
                                .tag(variant.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 170, alignment: .leading)
                    .disabled(isDownloading || incompatibilityReason != nil)
                }
            }

            if option.backend == BackendOption.bodhanFlex.backend {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "bodhan_language",
                        allowedChoiceIDs: Set(BodhanLanguage.choices(for: option.model).map(\.rawValue)))
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)

                    if let precisionSelection {
                        Text("Precision")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                        Picker("Precision", selection: precisionSelection) {
                            ForEach(BackendOption.bodhanFamily.filter {
                                BodhanModel(rawValue: $0.model)?.isCore == BodhanModel(rawValue: option.model)?.isCore
                            }, id: \.model) { variant in
                                Text(BodhanModel(rawValue: variant.model)?.tierName ?? "Pro")
                                    .tag(variant.model)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 100)
                        .disabled(isDownloading || incompatibilityReason != nil)
                    }
                }
                if BodhanModel(rawValue: option.model)?.isCore == false {
                    HStack(spacing: MuesliTheme.spacing12) {
                        Text("Output").font(MuesliTheme.caption()).foregroundStyle(MuesliTheme.textTertiary)
                            .frame(width: 64, alignment: .leading)
                        MuesliSettingControl(controller: controller, id: "bodhan_output").frame(maxWidth: 220, alignment: .leading)
                        .featureTourTarget(.bodhanFlexCard)
                        .disabled(incompatibilityReason != nil)
                        .help("Native script, mixed Indic and English scripts, or all Latin letters.")
                    }
                }

            }

            if option.backend == BackendOption.qwen3Asr.backend {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "qwen_language")
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)
                }
            }

            if option.backend == BackendOption.appleSpeechAnalyzer.backend {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "apple_speech_language")
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)
                }
            }

            if option.supportsWhisperLanguageSelection {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "whisper_language",
                        allowedChoiceIDs: Set(WhisperKitLanguage.choices(for: option.model).map(\.rawValue)))
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if option == .tinyASR && showsTinyASRControls {
                tinyASRControls(isLocked: isDownloading || appState.pendingModelFileOperations[option.model] != nil || incompatibilityReason != nil)
            }

            if option.backend == BackendOption.nemotron35Multilingual.backend {
                HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                    Text("Language")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                        .frame(width: 64, alignment: .leading)

                    MuesliSettingControl(controller: controller, id: "nemotron_language")
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220, alignment: .leading)
                    .disabled(incompatibilityReason != nil)
                }

                if isDownloaded && nemotron35UpdateAvailable && !isDownloading
                    && appState.pendingModelFileOperations[option.model] == nil {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                            .foregroundStyle(MuesliTheme.accent)
                        Text("A newer model build is available.")
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textSecondary)
                        modelCardButton("Update") { updateNemotron35(option) }
                            .disabled(incompatibilityReason != nil || !controller.canModifyModelFiles)
                            .help(incompatibilityReason ?? "Update")
                    }
                }
            }

            let availableDictationUpdate = isDownloaded && !isDownloading && appState.pendingModelFileOperations[option.model] == nil
                ? appState.modelLibrary.dictationModelUpdates[option.model]
                : nil

            if let availableDictationUpdate {
                HStack(alignment: .top, spacing: MuesliTheme.spacing8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(MuesliTheme.accent)
                        .padding(.top, 2)
                    Text(availableDictationUpdate.notes ?? "A newer model build is available.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Progress bar when downloading.
            if showsDownloadStatus, incompatibilityReason == nil {
                downloadProgressView(
                    for: option.model,
                    fallbackProgress: progress,
                    fallbackMessage: downloadMessages[option.model],
                    isDownloading: isDownloading
                )
            }

            if let incompatibilityReason {
                Label(incompatibilityReason, systemImage: "exclamationmark.triangle")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            } else if let activationDisabledReason, isDownloaded, !isActive {
                Label(activationDisabledReason, systemImage: "exclamationmark.lock")
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.textTertiary)
            }

            actionButtons(
                for: option,
                isActive: isActive,
                isDownloaded: isDownloaded,
                isDownloading: isDownloading,
                actionTitle: actionTitle,
                availableUpdate: availableDictationUpdate,
                activationDisabledReason: activationDisabledReason,
                incompatibilityReason: incompatibilityReason,
                tinyASRPackForCard: option == .tinyASR ? effectiveTinyASRPack : nil,
                onSetActive: onSetActive
            )
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(isActive ? MuesliTheme.accent.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: isActive ? 1.5 : 1)
        )
    }

    private func comingSoonCard(option: BackendOption) -> some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(option.label)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textTertiary)

                        Text("Coming soon")
                            .font(MuesliTheme.metadata())
                            .foregroundStyle(MuesliTheme.textTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(MuesliTheme.surfacePrimary)
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        Text(option.sizeLabel)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary.opacity(0.6))
                    }

                    Text(option.description)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary.opacity(0.7))
                }
                Spacer()
            }
        }
        .padding(MuesliTheme.spacing16)
        .background(MuesliTheme.backgroundRaised.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(MuesliTheme.surfaceBorder.opacity(0.5), lineWidth: 1)
        )
        .opacity(0.6)
    }

    // MARK: - Post-Processor Actions

    private func startPostProcDownload(_ option: PostProcessorOption, forQuill: Bool = false) {
        guard option.isDownloadable, appState.modelLibrary.canStartDownload(option.id, kind: .postProcessor),
              appState.pendingModelFileOperations[option.id] == nil else { return }
        withAnimation { _ = downloadingPostProcModels.insert(option.id) }
        downloadProgressPostProc[option.id] = 0.02
        downloadMessages.removeValue(forKey: option.id)
        downloadSnapshots.removeValue(forKey: option.id)
        let generation = UUID()
        downloadGenerations[option.id] = generation

        let task = Task {
            // Refresh once after files settle, including cancellation/failure races.
            // The controller coalesces requests and scans off the main actor.
            defer { controller.refreshSettingsModelAvailability(force: true) }
            let fm = FileManager.default
            do {
                if option.cleanupSlot == nil {
                    try fm.createDirectory(at: option.cacheDirectory, withIntermediateDirectories: true)
                }

                let replacedInstalledModel = try await downloadPostProcModel(option, generation: generation)
                if replacedInstalledModel {
                    // Loaded engines hold the previous weights; the next request loads the new build.
                    // Unload even if paused meanwhile: the swap has already happened.
                    await controller.transcriptionCoordinator.invalidateLocalPostProcessor(modelDirectory: option.cacheDirectory)
                }
                try Task.checkCancellation()

                await MainActor.run {
                    guard downloadGenerations[option.id] == generation, !Task.isCancelled else { return }
                    withAnimation {
                        downloadingPostProcModels.remove(option.id)
                        downloadedPostProcModels.insert(option.id)
                        controller.refreshCleanupAvailability()
                        downloadProgressPostProc.removeValue(forKey: option.id)
                        downloadMessages.removeValue(forKey: option.id)
                        downloadSnapshots.removeValue(forKey: option.id)
                        if downloadGenerations[option.id] == generation {
                            downloadGenerations.removeValue(forKey: option.id)
                        }
                        downloadTasksPostProc.removeValue(forKey: option.id)
                    }
                    if !forQuill && appState.config.enablePostProcessor && !appState.activePostProcessor.isDownloaded {
                        controller.selectPostProcessor(option)
                        controller.preloadExperimentalTranscriptionFeatures()
                    } else if replacedInstalledModel && appState.config.enablePostProcessor
                                && appState.activePostProcessor.id == option.id {
                        controller.preloadExperimentalTranscriptionFeatures()
                    }
                }
            } catch {
                let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                await MainActor.run {
                    guard downloadGenerations[option.id] == generation else { return }
                    withAnimation {
                        downloadingPostProcModels.remove(option.id)
                        downloadProgressPostProc.removeValue(forKey: option.id)
                        downloadMessages[option.id] = isCancelled
                            ? (option.isDownloaded ? "Paused — select Update to resume" : "Paused — select Download to resume")
                            : error.localizedDescription
                        if let snapshot = downloadSnapshots[option.id] {
                            downloadSnapshots[option.id] = snapshot.replacing(
                                phase: isCancelled ? .paused : .failed,
                                message: downloadMessages[option.id]
                            )
                        }
                        if downloadGenerations[option.id] == generation {
                            downloadGenerations.removeValue(forKey: option.id)
                        }
                        downloadTasksPostProc.removeValue(forKey: option.id)
                    }
                }
                if !isCancelled {
                    fputs("[muesli-native] Post-processor download failed: \(error)\n", stderr)
                }
            }
        }
        downloadTasksPostProc[option.id] = task
    }

    /// Returns true when an installed build was replaced by a newer one.
    private func downloadPostProcModel(_ option: PostProcessorOption, generation: UUID) async throws -> Bool {
        return try await AnalyticsAttempt.measure(.model_setup, fields: [.stage: .download], model: .catalog(provider: "local", model: option.id)) {

        if let slot = option.cleanupSlot {
            return try await installCleanupRelease(option,
                release: appState.modelLibrary.latestCleanupReleases[option.id] ?? slot.bundled, generation: generation)
        }
        let manifest = ModelDownloadManifest(
            id: option.id,
            version: "main",
            files: [ModelDownloadFile(relativePath: option.filename, remoteURL: option.downloadURL)],
            maximumConcurrency: 1
        )
        try await ModelDownloadCoordinator.shared.download(manifest, to: option.cacheDirectory) { snapshot in
            DispatchQueue.main.async {
                guard downloadGenerations[option.id] == generation else { return }
                downloadProgressPostProc[option.id] = max(snapshot.fractionCompleted ?? 0.02, 0.02)
                downloadSnapshots[option.id] = snapshot
            }
        }
        // The coordinator verifies every managed file's size and SHA-256 on its
        // own actor before returning. Do not rehash multi-GB weights on the UI actor.
        // Legacy GGUF downloads additionally need this four-byte format check.
        do {
            if option.modelURL.pathExtension == "gguf" {
                try validateGGUFHeader(at: option.modelURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: option.modelURL)
            throw error
        }
        try Task.checkCancellation()
        return false
        }
    }

    /// Downloads a Muesli cleanup build beside the live folder and swaps it in only
    /// after every file verifies, so the installed model keeps working until then.
    private func installCleanupRelease(_ option: PostProcessorOption, release: CleanupModelRelease,
                                       generation: UUID) async throws -> Bool {
        let live = option.cacheDirectory
        let staging = try await Task.detached(priority: .userInitiated) {
            try CleanupModelInstallation.prepareStaging(for: release, liveDirectory: live, installed: option.installedRelease)
        }.value
        try await ModelDownloadCoordinator.shared.download(release.artifact.manifest(id: option.id), to: staging) { snapshot in
            DispatchQueue.main.async {
                guard downloadGenerations[option.id] == generation else { return }
                downloadProgressPostProc[option.id] = max(snapshot.fractionCompleted ?? 0.02, 0.02)
                downloadSnapshots[option.id] = snapshot
            }
        }
        try Task.checkCancellation()
        // A load of this model still validating its files would fail mid-swap.
        await controller.transcriptionCoordinator.waitForLocalPostProcessorLoads(modelDirectory: live)
        // Pause may have been pressed while waiting; it must still win over the swap.
        try Task.checkCancellation()
        // The coordinator verified every size and SHA-256 before returning.
        return try await Task.detached(priority: .userInitiated) {
            let replaced = option.installedRelease != nil
            try CleanupModelInstallation.commit(release, staging: staging, liveDirectory: live)
            return replaced
        }.value
    }

    private func validateGGUFHeader(at url: URL) throws {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        let header = try fh.read(upToCount: 4) ?? Data()
        guard header == Data([0x47, 0x47, 0x55, 0x46]) else {
            throw NSError(domain: "PostProcDownload", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Downloaded post-processor file is not a GGUF model",
            ])
        }
    }

    private func cancelPostProcDownload(_ option: PostProcessorOption) {
        appState.modelLibrary.pauseDownload(option.id, kind: .postProcessor) {
            await ModelDownloadCoordinator.shared.cancelAndWait(modelID: option.id)
        } completion: {
            controller.refreshSettingsModelAvailability(force: true)
        }
    }

    private func deletePostProcModel(_ option: PostProcessorOption) {
        guard let mutation = controller.beginModelFileOperation(.deleting, modelID: option.id) else { return }
        // Move cleanup off this model before its files start disappearing.
        if appState.activePostProcessor.id == option.id {
            let remainingDownloadedIDs = downloadedPostProcModels.subtracting([option.id])
            if let fallback = PostProcessorOption.firstDownloaded(excluding: option.id, downloadedIDs: remainingDownloadedIDs) {
                controller.selectPostProcessor(fallback)
            } else {
                controller.setPostProcessorEnabled(false)
            }
        }
        let directory = option.cacheDirectory
        let isManaged = option.cleanupSlot != nil
        Task {
            var failure: String?
            defer { controller.endModelFileOperation(mutation, modelID: option.id, failure: failure) }
            do {
                if isManaged { await ModelDownloadCoordinator.shared.cancelAndWait(modelID: option.id) }
                try await Task.detached(priority: .userInitiated) {
                    try Self.removeItemIfPresent(at: directory, fileManager: .default)
                    for auxiliary in CleanupModelInstallation.auxiliaryDirectories(of: directory) {
                        try? FileManager.default.removeItem(at: auxiliary)
                    }
                }.value
            } catch {
                fputs("[muesli-native] cleanup model delete failed for \(option.id): \(error)\n", stderr)
                failure = "Couldn’t delete \(option.label): \(error.localizedDescription)"
            }
            // A partial failure keeps the card only if the model is still complete.
            if failure == nil || !option.isDownloaded {
                downloadedPostProcModels.remove(option.id)
            }
            controller.refreshCleanupAvailability()
            downloadSnapshots.removeValue(forKey: option.id)
            downloadGenerations.removeValue(forKey: option.id)
        }
    }

    // MARK: - Actions

    private func startDownload(_ option: BackendOption, tinyASRPackOverride: TinyASRPack? = nil) {
        guard appState.modelLibrary.canStartDownload(option.model, kind: .backend) else { return }
        if let prerequisite = controller.modelSetupPrerequisite(for: option) {
            guard case .terms(let license) = prerequisite else { return }
            controller.requestHealthAIModelLicense(license) {
                startDownload(option, tinyASRPackOverride: tinyASRPackOverride)
            }
            return
        }
        withAnimation { _ = downloadingModels.insert(option.model) }
        downloadProgress[option.model] = 0.05  // Show initial progress immediately
        downloadMessages.removeValue(forKey: option.model)
        downloadSnapshots.removeValue(forKey: option.model)
        let generation = UUID()
        downloadGenerations[option.model] = generation

        let startTime = Date()
        let tinyASRPackSnapshot = tinyASRPackOverride ?? shownTinyASRPack
        if option == .tinyASR {
            appState.modelLibrary.downloadingTinyASRPackID = tinyASRPackSnapshot.id
        }
        let task = Task {
            // Refresh once after files settle, including cancellation/failure races.
            // The controller coalesces requests and scans off the main actor.
            defer { controller.refreshSettingsModelAvailability(force: true) }
            do {
                try await controller.transcriptionCoordinator.preloadRequired(
                    backend: option,
                    includeMeetingHelpers: false,
                    meetingHelperTrigger: .modelLibrary,
                    appleSpeechLanguage: appState.config.resolvedAppleSpeechLanguage,
                    tinyASRPack: tinyASRPackSnapshot
                ) { progress, message in
                    DispatchQueue.main.async {
                        guard downloadGenerations[option.model] == generation else { return }
                        downloadProgress[option.model] = max(progress, 0.05)
                        if let message { downloadMessages[option.model] = message }
                    }
                } progressSnapshot: { snapshot in
                    DispatchQueue.main.async {
                        guard downloadGenerations[option.model] == generation else { return }
                        downloadSnapshots[option.model] = snapshot
                        if let fraction = snapshot.fractionCompleted {
                            downloadProgress[option.model] = max(fraction, 0.05)
                        }
                    }
                }
                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard downloadGenerations[option.model] == generation else { return }
                        withAnimation {
                            downloadingModels.remove(option.model)
                            if option == .tinyASR { appState.modelLibrary.downloadingTinyASRPackID = nil }
                            downloadProgress.removeValue(forKey: option.model)
                            downloadMessages[option.model] = "Paused — select Download to resume"
                            if let snapshot = downloadSnapshots[option.model] {
                                downloadSnapshots[option.model] = snapshot.replacing(
                                    phase: .paused,
                                    message: "Paused — select Download to resume"
                                )
                            }
                            downloadGenerations.removeValue(forKey: option.model)
                            downloadTasks.removeValue(forKey: option.model)
                        }
                    }
                    return
                }
                let installedAfterDownload = option == .tinyASR
                    ? TinyASRBackend.isPackInstalled(tinyASRPackSnapshot)
                    : isModelDownloaded(option, fm: FileManager.default)
                guard installedAfterDownload else {
                    throw NSError(
                        domain: "MuesliModelDownload",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "\(option.label) was not downloaded successfully."]
                    )
                }
                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard downloadGenerations[option.model] == generation else { return }
                        withAnimation {
                            downloadingModels.remove(option.model)
                            if option == .tinyASR { appState.modelLibrary.downloadingTinyASRPackID = nil }
                            downloadProgress.removeValue(forKey: option.model)
                            downloadMessages[option.model] = "Paused — select Download to resume"
                            if let snapshot = downloadSnapshots[option.model] {
                                downloadSnapshots[option.model] = snapshot.replacing(
                                    phase: .paused,
                                    message: "Paused — select Download to resume"
                                )
                            }
                            downloadGenerations.removeValue(forKey: option.model)
                            downloadTasks.removeValue(forKey: option.model)
                        }
                    }
                    return
                }
                // Ensure the downloading state is visible for at least 1.5s
                let elapsed = Date().timeIntervalSince(startTime)
                if elapsed < 1.5 {
                    try? await Task.sleep(nanoseconds: UInt64((1.5 - elapsed) * 1_000_000_000))
                }
                await MainActor.run {
                    guard downloadGenerations[option.model] == generation, !Task.isCancelled else { return }
                    withAnimation {
                        downloadingModels.remove(option.model)
                        downloadedModels.insert(option.model)
                        if option == .tinyASR {
                            appState.modelLibrary.downloadingTinyASRPackID = nil
                            appState.settingsModelAvailability.downloadedTinyASRPackIDs.insert(tinyASRPackSnapshot.id)
                            appState.settingsModelAvailability.backendIDs.insert(option.backend + ":" + option.model)
                        }
                        downloadProgress.removeValue(forKey: option.model)
                        downloadMessages.removeValue(forKey: option.model)
                        downloadSnapshots.removeValue(forKey: option.model)
                        downloadGenerations.removeValue(forKey: option.model)
                        downloadTasks.removeValue(forKey: option.model)
                    }
                }
            } catch {
                let isCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                await MainActor.run {
                    withAnimation {
                        guard downloadGenerations[option.model] == generation else { return }
                        downloadingModels.remove(option.model)
                        if option == .tinyASR { appState.modelLibrary.downloadingTinyASRPackID = nil }
                        downloadProgress.removeValue(forKey: option.model)
                        if isCancelled {
                            if let snapshot = downloadSnapshots[option.model] {
                                downloadSnapshots[option.model] = snapshot.replacing(
                                    phase: .paused,
                                    message: "Paused — select Download to resume"
                                )
                            }
                        } else {
                            downloadMessages[option.model] = error.localizedDescription
                            if let snapshot = downloadSnapshots[option.model] {
                                downloadSnapshots[option.model] = snapshot.replacing(
                                    phase: .failed,
                                    message: error.localizedDescription
                                )
                            }
                        }
                        downloadGenerations.removeValue(forKey: option.model)
                        downloadTasks.removeValue(forKey: option.model)
                    }
                }
                if !isCancelled {
                    fputs("[muesli-native] model download failed for \(option.backend)/\(option.model): \(error)\n", stderr)
                }
            }
        }
        downloadTasks[option.model] = task
    }

    private func updateModelSearchResults(_ query: String) {
        let results = modelLanguageIndex.search(query).filter { $0.option.supportsDictation }
        if results != matchingModels { matchingModels = results }
    }

    private func refreshModelLanguageIndex() {
        modelLanguageIndex = ModelLanguageSearchIndex(
            options: BackendOption.discoverableOptions, appleLanguages: supportedAppleSpeechLanguages
        )
        updateModelSearchResults(modelSearch)
    }

    private func loadAppleSpeechLanguageOptions() {
        guard #available(macOS 26.0, *), AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem else {
            appleSpeechLanguageOptions = [.system]
            return
        }

        Task {
            var options = await AppleSpeechLanguageOption.supportedOptions()
            supportedAppleSpeechLanguages = options
            refreshModelLanguageIndex()
            let selectedIdentifier = appState.config.resolvedAppleSpeechLanguage
            if selectedIdentifier != AppleSpeechLanguageOption.systemIdentifier,
               !options.contains(where: { $0.id == selectedIdentifier }) {
                options.append(.locale(Locale(identifier: selectedIdentifier)))
            }
            appleSpeechLanguageOptions = options
            controller.appState.settingsAppleSpeechLanguages = options
        }
    }

    private func cancelDownload(_ option: BackendOption) {
        let tinyASRPackID = option == .tinyASR ? (appState.modelLibrary.downloadingTinyASRPackID ?? shownTinyASRPack.id) : nil
        appState.modelLibrary.pauseDownload(option.model, kind: .backend) {
            if let tinyASRPackID, let pack = TinyASRPackCatalog.pack(id: tinyASRPackID) {
                for id in TinyASRBackend.downloadIDs(for: pack) {
                    await ManagedASRModelDownloader.cancelAndWait(modelID: id)
                }
            } else {
                await option.cancelManagedDownloads()
            }
        } completion: {
            controller.refreshSettingsModelAvailability(force: true)
        }
    }

    /// Downloads a signed dictation model release beside the live folder and swaps it in
    /// atomically only after every file verifies, so dictation keeps working until the swap.
    private func startDictationReleaseUpdate(_ option: BackendOption) {
        guard option.isCompatible(),
              let slot = DictationModelSlot.slot(id: option.model),
              slot.isSupportedOnCurrentOS,
              let release = appState.modelLibrary.dictationModelUpdates[option.model],
              appState.modelLibrary.canStartDownload(option.model, kind: .backend),
              appState.pendingModelFileOperations[option.model] == nil else { return }

        withAnimation { _ = downloadingModels.insert(option.model) }
        downloadProgress[option.model] = 0.02
        downloadMessages.removeValue(forKey: option.model)
        downloadSnapshots.removeValue(forKey: option.model)
        let generation = UUID()
        downloadGenerations[option.model] = generation
        let live = slot.liveDirectory()
        let installed = appState.modelLibrary.installedDictationReleases[option.model]

        let task = Task {
            defer { controller.refreshSettingsModelAvailability(force: true) }
            do {
                let staging = try await Task.detached(priority: .userInitiated) {
                    try DictationModelInstallation.prepareStaging(
                        for: release,
                        liveDirectory: live,
                        installed: installed
                    )
                }.value
                try await ModelDownloadCoordinator.shared.download(
                    release.manifest(id: slot.cacheFolderName),
                    to: staging
                ) { snapshot in
                    DispatchQueue.main.async {
                        guard downloadGenerations[option.model] == generation else { return }
                        downloadSnapshots[option.model] = snapshot
                        downloadProgress[option.model] = max(snapshot.fractionCompleted ?? 0.02, 0.02)
                    }
                }
                try Task.checkCancellation()
                try await controller.transcriptionCoordinator.commitDictationModelUpdate(
                    release,
                    staging: staging,
                    liveDirectory: live
                )
                try Task.checkCancellation()
                await MainActor.run {
                    guard downloadGenerations[option.model] == generation, !Task.isCancelled else { return }
                    withAnimation {
                        downloadingModels.remove(option.model)
                        downloadedModels.insert(option.model)
                        downloadProgress.removeValue(forKey: option.model)
                        downloadMessages.removeValue(forKey: option.model)
                        downloadSnapshots.removeValue(forKey: option.model)
                        downloadGenerations.removeValue(forKey: option.model)
                        downloadTasks.removeValue(forKey: option.model)
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard downloadGenerations[option.model] == generation else { return }
                    withAnimation {
                        downloadingModels.remove(option.model)
                        downloadProgress.removeValue(forKey: option.model)
                        downloadMessages[option.model] = "Paused — select Update to resume"
                        if let snapshot = downloadSnapshots[option.model] {
                            downloadSnapshots[option.model] = snapshot.replacing(
                                phase: .paused,
                                message: "Paused — select Update to resume"
                            )
                        }
                        downloadGenerations.removeValue(forKey: option.model)
                        downloadTasks.removeValue(forKey: option.model)
                    }
                }
            } catch {
                fputs("[muesli-native] dictation model update failed for \(option.model): \(error)\n", stderr)
                await MainActor.run {
                    guard downloadGenerations[option.model] == generation else { return }
                    withAnimation {
                        downloadingModels.remove(option.model)
                        downloadProgress.removeValue(forKey: option.model)
                        downloadMessages[option.model] = "Update failed: \(error.localizedDescription)"
                        downloadGenerations.removeValue(forKey: option.model)
                        downloadTasks.removeValue(forKey: option.model)
                    }
                }
            }
        }
        downloadTasks[option.model] = task
    }

    /// Re-download Nemotron 3.5 to pick up a newer upstream build: delete the cached
    /// files (so the download isn't skipped), then start a fresh download.
    private func updateNemotron35(_ option: BackendOption) {
        // Check before unloading or deleting the installed model: startDownload also
        // rejects incompatible backends, so otherwise no replacement would be started.
        guard option.isCompatible() else { return }
        // Reserved synchronously: the card shows "Updating…" and repeat clicks are refused.
        guard let mutation = controller.beginModelFileOperation(.updating, modelID: option.model) else { return }
        Task {
            var failure: String?
            defer { controller.endModelFileOperation(mutation, modelID: option.model, failure: failure) }
            do {
                await controller.transcriptionCoordinator.unloadNemotron35Transcriber()
                try await deleteModelFiles(option)
                await MainActor.run {
                    downloadedModels.remove(option.model)
                    nemotron35UpdateAvailable = false
                    startDownload(option)
                }
            } catch {
                fputs("[muesli-native] model update cleanup failed for \(option.backend)/\(option.model): \(error)\n", stderr)
                failure = "Couldn’t update \(option.label): \(error.localizedDescription)"
            }
        }
    }

    private func deleteModel(_ option: BackendOption, tinyASRPack: TinyASRPack? = nil) {
        guard let mutation = controller.beginModelFileOperation(.deleting, modelID: option.model) else { return }
        if option == .nemotron35Multilingual,
           appState.config.resolvedMeetingLiveCaptionBackend == .nemotron35 {
            controller.updateConfig { $0.enableLiveStreamingPartials = false }
        }
        if appState.selectedPostProcessorBackend == .gemma4LiteRT,
           appState.config.postProcessorGemmaModel == option.model {
            controller.selectPostProcessorBackend(.local)
        }
        let packToDelete = option == .tinyASR ? (tinyASRPack ?? shownTinyASRPack) : nil
        let remainingTinyASRPackIDs: Set<String>
        if let packToDelete {
            remainingTinyASRPackIDs = appState.settingsModelAvailability.downloadedTinyASRPackIDs.subtracting([packToDelete.id])
        } else {
            remainingTinyASRPackIDs = []
        }
        let removingLastTinyASRPack = option == .tinyASR && remainingTinyASRPackIDs.isEmpty
        if option != .tinyASR || removingLastTinyASRPack {
            if appState.selectedBackend == option {
                let fallback = BackendOption.compatibleOptions().first {
                    $0.supportsDictation && $0 != option && downloadedModels.contains($0.model)
                } ?? (option == .parakeetUnified ? .parakeetMultilingual : .parakeetUnified)
                controller.selectBackend(fallback)
            }
        }
        let task = downloadTasks[option.model]
        task?.cancel()
        let deletionGeneration = UUID()
        downloadGenerations[option.model] = deletionGeneration
        downloadTasks.removeValue(forKey: option.model)

        // Stop any transfer before removing files so a late write cannot recreate
        // part of the model after the deletion has completed.
        Task {
            var failure: String?
            defer {
                controller.endModelFileOperation(mutation, modelID: option.model, failure: failure)
                controller.refreshSettingsModelAvailability(force: true)
            }
            var tokens: [ManagedASRModelDeletionToken] = []
            let ids = packToDelete.map { TinyASRBackend.downloadIDs(for: $0) } ?? option.managedDownloadIDs
            for id in ids {
                tokens.append(await ManagedASRModelDownloader.beginDeletion(modelID: id))
            }
            do {
                _ = await task?.value
                let shouldDelete = await MainActor.run {
                    downloadGenerations[option.model] == deletionGeneration
                }
                guard shouldDelete else {
                    for token in tokens { await ManagedASRModelDownloader.endDeletion(token) }
                    return
                }
                if let packToDelete {
                    await controller.transcriptionCoordinator.unloadTinyASR()
                    let remainingAfterDelete = try await Task.detached(priority: .userInitiated) {
                        try TinyASRBackend.deletePack(packToDelete)
                        return TinyASRBackend.installedPackIDs()
                    }.value
                    await MainActor.run {
                        appState.settingsModelAvailability.downloadedTinyASRPackIDs.remove(packToDelete.id)
                        if remainingAfterDelete.isEmpty {
                            downloadedModels.remove(option.model)
                            appState.settingsModelAvailability.backendIDs.remove(option.backend + ":" + option.model)
                            if appState.selectedMeetingTranscriptionBackend == option {
                                controller.refreshMeetingTranscriptionSelectionForAvailability()
                            }
                        } else if appState.config.tinyASRPack == packToDelete.id,
                                  let nextID = remainingAfterDelete.sorted().first,
                                  let nextPack = TinyASRPackCatalog.pack(id: nextID) {
                            if shownTinyASRPackID != nextPack.id { shownTinyASRPackID = nextPack.id }
                            controller.selectTinyASRPack(nextPack)
                        }
                        downloadSnapshots.removeValue(forKey: option.model)
                        downloadMessages.removeValue(forKey: option.model)
                        downloadGenerations.removeValue(forKey: option.model)
                    }
                } else {
                    try await deleteModelFiles(option)
                    await MainActor.run {
                        downloadedModels.remove(option.model)
                        if appState.selectedMeetingTranscriptionBackend == option {
                            controller.refreshMeetingTranscriptionSelectionForAvailability()
                        }
                        downloadSnapshots.removeValue(forKey: option.model)
                        downloadMessages.removeValue(forKey: option.model)
                        downloadGenerations.removeValue(forKey: option.model)
                    }
                }
            } catch {
                fputs("[muesli-native] model delete failed for \(option.backend)/\(option.model): \(error)\n", stderr)
                failure = "Couldn’t delete \(option.label): \(error.localizedDescription)"
            }
            for token in tokens { await ManagedASRModelDownloader.endDeletion(token) }
        }
    }

    /// Transcribers unload on their coordinator first; the file removal itself then runs
    /// off the main actor so deleting multi-GB weights cannot stall rendering.
    private func deleteModelFiles(_ option: BackendOption) async throws {
        if let entry = MuesliProASRModel(rawValue: option.model) {
            await controller.transcriptionCoordinator.unloadMuesliProASR()
            try await Task.detached(priority: .userInitiated) {
                try entry.deleteOwnedArtifacts()
            }.value
            return
        }
        if let entry = FluidCatalogModel(rawValue: option.model) {
            await controller.transcriptionCoordinator.releaseFluidCatalogModel()
            try await Task.detached { for plan in entry.ownedPlans { try plan.delete() } }.value
            return
        }
        switch option.backend {
        case "tinyasr": await controller.transcriptionCoordinator.unloadTinyASR()
        case "medasr":
            await controller.transcriptionCoordinator.unloadMedASRTranscriber()
        case "bodhan":
            if let model = BodhanModel(rawValue: option.model), model.localOverride == nil {
                await controller.transcriptionCoordinator.unloadBodhanTranscriber(ifLoadedModelID: model.rawValue)
            }
        case "gemma4-litert":
            await controller.transcriptionCoordinator.unloadGemma4LiteRTTranscriber()
        case "fluidaudio":
            await controller.transcriptionCoordinator.unloadFluidAudioTranscriber(ifLoadedModelID: option.model)
        case "parakeet-unified":
            await controller.transcriptionCoordinator.unloadParakeetUnifiedTranscriber()
        case "qwen":
            await controller.transcriptionCoordinator.unloadQwen3Transcriber()
        default:
            break
        }
        let backend = option.backend
        let model = option.model
        try await Task.detached(priority: .userInitiated) {
            try Self.removeModelFiles(backend: backend, model: model)
        }.value
    }

    /// Filesystem work only; no view or controller state.
    nonisolated private static func removeModelFiles(backend: String, model: String) throws {
        let fm = FileManager.default
        switch backend {
        case "whisper":
            WhisperKitTranscriber.deleteModel(model)
        case "nemotron35":
            try removeItemIfPresent(at: Nemotron35ModelStore.cacheDirectory(fileManager: fm), fileManager: fm)
        case "tinyasr":
            try TinyASRBackend.deleteAll(fileManager: fm)
        case "medasr":
            try MedASRModel.plan().delete(fileManager: fm)
        case "cohere":
            try CohereTranscribeModelStore.deleteArtifacts(
                for: CohereTranscribeModel.resolved(model),
                fileManager: fm
            )
        case "bodhan":
            if let bodhan = BodhanModel(rawValue: model), bodhan.localOverride == nil {
                try removeItemIfPresent(at: bodhan.cacheDirectory, fileManager: fm)
            }
        case "sensevoice":
            SenseVoiceTranscriber.deleteModelFiles(fileManager: fm)
        case "gemma4-litert":
            try Gemma4LiteRTModelStore.deleteModelFiles(
                model: Gemma4LiteRTModel.resolved(model),
                fileManager: fm
            )
        case "fluidaudio":
            try FluidAudioModel.plan(for: model).delete(fileManager: fm)
        case "parakeet-unified":
            try ManagedASRModelPlans.parakeetUnified().delete(fileManager: fm)
        case "qwen":
            try Qwen3AsrModelStore.deleteModelFiles(fileManager: fm)
        default:
            break
        }
    }

    nonisolated private static func removeItemIfPresent(at url: URL, fileManager: FileManager) throws {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try fileManager.removeItem(at: url)
    }

    // MARK: - Check Downloaded Status

    /// Background check: does FluidInference's repo have a newer commit than what's
    /// installed for Nemotron 3.5? Never auto-downloads — just surfaces a badge.
    private func checkNemotron35Update() {
        guard #available(macOS 15, *),
              downloadedModels.contains(BackendOption.nemotron35Multilingual.model) else { return }
        Task {
            let available = await Nemotron35StreamingTranscriber.updateAvailable()
            await MainActor.run { nemotron35UpdateAvailable = available }
        }
    }

    private func syncSelectionsFromActiveBackend() {
        let active = appState.selectedBackend
        if BackendOption.muesliProASRFamily.contains(active) {
            selectedMuesliProASRModel = active.model
        }
        if BackendOption.cohereFamily.contains(active) {
            selectedCohereModel = active.model
        }
        if BackendOption.parakeetFamily.contains(active) {
            selectedParakeetModel = active.model
        }
        if active == .tinyASR {
            let activePackID = appState.config.resolvedTinyASRPack.id
            if shownTinyASRPackID != activePackID { shownTinyASRPackID = activePackID }
        }
        if BackendOption.whisperFamily.contains(active) {
            selectedWhisperModel = active.model
        }
        if let model = BodhanModel(rawValue: active.model) {
            if model.isCore { selectedBodhanCoreModel = active.model }
            else { selectedBodhanFlexModel = active.model }
        }
        if BackendOption.experimental.contains(active) {
            showExperimental = true
        }
    }

    private func isModelDownloaded(_ option: BackendOption, fm: FileManager) -> Bool {
        if let entry = MuesliProASRModel(rawValue: option.model) { return entry.isAvailableLocally(fileManager: fm) }
        if let entry = FluidCatalogModel(rawValue: option.model) { return entry.plans.allSatisfy { $0.isAvailableLocally() } }
        switch option.backend {
        case "whisper":
            return WhisperKitTranscriber.isModelDownloaded(option.model)
        case "nemotron35":
            return Nemotron35ModelStore.isModelDownloaded(fileManager: fm)
        case "fluidaudio":
            let plan = FluidAudioModel.plan(for: option.model)
            return plan.isAvailableLocally(fileManager: fm)
        case "parakeet-unified":
            return ManagedASRModelPlans.parakeetUnified().isAvailableLocally(fileManager: fm)
        case "qwen":
            return Qwen3AsrModelStore.isModelDownloaded(fileManager: fm)
        case "tinyasr": return TinyASRBackend.hasAnyInstalledPack(fileManager: fm)
        case "medasr":
            return MedASRModel.plan().isAvailableLocally(fileManager: fm)
        case "cohere":
            return CohereTranscribeModelStore.isAvailableLocally(
                model: CohereTranscribeModel.resolved(option.model),
                fileManager: fm
            )
        case "bodhan":
            return BodhanModel(rawValue: option.model)?.isDownloaded ?? false
        case "sensevoice":
            return SenseVoiceTranscriber.isModelDownloaded(fileManager: fm)
        case "gemma4-litert":
            return Gemma4LiteRTModelStore.isAvailableLocally(
                model: Gemma4LiteRTModel.resolved(option.model),
                fileManager: fm
            )
        case "apple-speech":
            if #available(macOS 26.0, *) {
                return AppleSpeechAnalyzerTranscriber.isSupportedOnCurrentSystem
            }
            return false
        default:
            return false
        }
    }
}
