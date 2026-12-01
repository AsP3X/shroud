#if DEBUG
import SwiftUI

// MARK: - Rows (pure)

/// One model row of Settings › Developer.
///
/// - `title`: the model's name, as the test panel names it.
/// - `size`: its download size (`0.99 GB`, `DeveloperCopy.size`); nil for Whisper, whose
///   WhisperKit download has no pinned size on iOS.
/// - `note`: a line shown under the row, or nil.
struct DeveloperModelRow: Equatable {
    enum Status: Equatable { case installed, download, downloading }

    let model: TranscriptionModelID
    let title: String
    let size: String?
    let status: Status
    let note: String?
}

/// The model rows under `Off`: the Qwen3-ASR models, then this phone's Whisper models. A model is
/// Installed when it is in `installed`, Downloading while it is `downloading`; a Whisper model's
/// download stays in Settings › Transcription.
func developerRows(installed: Set<TranscriptionModelID>, downloading: TranscriptionModelID?) -> [DeveloperModelRow] {
    func status(_ model: TranscriptionModelID) -> DeveloperModelRow.Status {
        if model == downloading { return .downloading }
        return installed.contains(model) ? .installed : .download
    }
    let qwen = QwenModelCatalog.models.compactMap { spec -> DeveloperModelRow? in
        guard let id = spec.id else { return nil }
        return DeveloperModelRow(
            model: id,
            title: TestTranscription.modelName(id),
            size: DeveloperCopy.size(spec.totalBytes),
            status: status(id),
            note: id == .qwen3_1_7b ? DeveloperCopy.unofficialNote : nil
        )
    }
    let whisper = TranscriptionModelID.whisperModels.map { id in
        DeveloperModelRow(model: id, title: TestTranscription.modelName(id), size: nil, status: status(id), note: nil)
    }
    return qwen + whisper
}

/// The line under a model row: `text`, in the danger colour when `isFailure`.
struct DeveloperNote: Equatable {
    let text: String
    let isFailure: Bool
}

/// What `row` says under its detail line: the failure of its own last download, else "Another
/// download is running." if it was tapped meanwhile, else its own note (the 1.7B warning).
func developerNote(_ row: DeveloperModelRow, download: QwenDownloadState) -> DeveloperNote? {
    if download.failedModel == row.model, let failure = download.failure {
        return DeveloperNote(text: failure, isFailure: true)
    }
    if download.busyHintFor == row.model {
        return DeveloperNote(text: DeveloperCopy.busyHint, isFailure: false)
    }
    return row.note.map { DeveloperNote(text: $0, isFailure: false) }
}

/// The line under the model rows while a Qwen download runs: the download stops if the phone
/// locks or Shroud leaves the screen (the screen is kept awake meanwhile). Nil otherwise.
func developerDownloadFooter(_ download: QwenDownloadState) -> String? {
    download.downloading == nil ? nil : DeveloperCopy.keepOpen
}

/// What a tap on a model row does.
enum DeveloperPick: Equatable {
    /// The model is on this phone: it becomes the test model.
    case select
    /// A Qwen model that is not here: download it, select it when the download succeeds.
    case startDownload
    /// A Whisper model that is not here: only Settings › Transcription downloads it.
    case whisperDownloadInSettings
    /// Nothing: a running download is stopped by its Cancel button.
    case nothing
}

/// The tap rule of `row`.
func developerPick(_ row: DeveloperModelRow) -> DeveloperPick {
    switch row.status {
    case .installed: .select
    case .downloading: .nothing
    case .download: row.model.family == .qwen3 ? .startDownload : .whisperDownloadInSettings
    }
}

/// Settings › Developer's copy and number formatting.
enum DeveloperCopy {
    static let title = "Developer"
    static let section = "Test transcription model"
    static let off = "Off"
    static let unofficialNote = "Unofficial build. May not load on this phone."
    static let delete = "Delete downloaded test models"
    static let deleteTitle = "Delete downloaded test models?"
    static let deleteMessage = "Removes the Qwen3-ASR 1.7B files from this phone and turns the test model off. The app's own model and Whisper models stay."
    static let deleteConfirm = "Delete"
    static let whisperDownloadHint = "Not on this phone. Whisper models are no longer downloaded."
    static let busyHint = "Another download is running."
    static let keepOpen = "Keep Shroud open until the download finishes."
    static let cancel = "Cancel"
    static let cancelDescription = "Cancel download"
    static let languageHint = "Tell the model the language"
    static let languageHintSubtitle = "Uses the pinned language, else the chat's usual language, else the phone's. Off: the model detects it."

    /// From this size up a download is quoted in GB. 900 MB, not 1 GB, so the 987 MB Qwen 0.6B
    /// reads `0.99 GB`, as the design sketch has it.
    private static let gigabytesFrom: Int64 = 900_000_000

    /// `bytes` in decimal units: two significant digits in GB from 900 MB up (`0.99 GB`, `2.4 GB`,
    /// rounded half up as Android's `BigDecimal` does), whole MB below (`148 MB`). Integer
    /// arithmetic, so no locale or binary rounding can change a digit.
    static func size(_ bytes: Int64) -> String {
        guard bytes >= gigabytesFrom else {
            return "\((bytes + 500_000) / 1_000_000) MB"
        }
        // Keep the two leading digits, rounded half up.
        var digits = String(bytes).count
        var divisor: Int64 = 1
        for _ in 0 ..< digits - 2 { divisor *= 10 }
        var leading = bytes / divisor
        if (bytes % divisor) * 2 >= divisor { leading += 1 }
        if leading == 100 {
            leading = 10
            digits += 1
        }
        // `leading` × 10^exponent is the size in GB.
        let exponent = digits - 2 - 9
        let text: String
        switch exponent {
        case ...(-2): text = "0." + String(format: "%02lld", leading)
        case -1: text = "\(leading / 10).\(leading % 10)"
        default:
            var whole = leading
            for _ in 0 ..< exponent { whole *= 10 }
            text = "\(whole)"
        }
        return text + " GB"
    }

    /// The status word of a row: `Installed`, `Download`, or `Downloading 42%` while `fraction`
    /// of it is on disk (truncated, as Android does).
    static func status(_ status: DeveloperModelRow.Status, fraction: Double) -> String {
        switch status {
        case .installed: return "Installed"
        case .download: return "Download"
        case .downloading:
            let percent = fraction.isFinite ? Int(min(1, max(0, fraction)) * 100) : 0
            return "Downloading \(percent)%"
        }
    }

    /// The grey line under a row's title: size and status, or the Whisper hint while its model is
    /// missing. A Whisper row has no size.
    static func detail(_ row: DeveloperModelRow, fraction: Double) -> String {
        let state = developerPick(row) == .whisperDownloadInSettings
            ? whisperDownloadHint
            : status(row.status, fraction: fraction)
        guard let size = row.size else { return state }
        return "\(size) · \(state)"
    }
}

// MARK: - Screen

/// Settings › Developer (debug builds only): the test transcription model. Off, a Qwen3-ASR model,
/// or one of this phone's Whisper models; a Qwen model that is not here downloads when picked, with
/// a progress bar and Cancel, and is selected once the download succeeded. With a model picked,
/// voice notes gain "Transcribe with test model" in their long-press menu. Under the models, a
/// switch decides whether a Qwen3-ASR run is told the language (on by default) or detects it.
///
/// Human: The download lives in `QwenDownloads.shared`, not in this view, so it keeps going when
/// the screen is left and a second one cannot start. Which models are on disk is read again
/// whenever a download ends, the selection changes or a delete finished.
/// Agent: READS/WRITES `TestTranscription.shared.selectedModel` and `.languageHintEnabled`; CALLS `QwenDownloads.shared`
/// (start, cancel, deleteTestModels); READS `QwenModelStore.shared.isInstalled` and the Whisper ready
/// markers through `TestTranscription.whisperModelIsDownloaded`. Never starts a Whisper download.
struct DeveloperSettingsView: View {
    @State private var test = TestTranscription.shared
    @State private var downloads = QwenDownloads.shared
    @State private var installed: Set<TranscriptionModelID> = []
    @State private var confirmingDelete = false

    /// What the on-disk check depends on: it runs again when any of these change.
    private struct DiskCheck: Hashable {
        let downloading: TranscriptionModelID?
        let failure: String?
        let selected: TranscriptionModelID?
        let diskVersion: Int
    }

    private var rows: [DeveloperModelRow] {
        developerRows(installed: installed, downloading: downloads.state.downloading)
    }

    var body: some View {
        GroupedScreen {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(DeveloperCopy.section)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.leading, 14)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)

                    modelCard
                    if let footer = developerDownloadFooter(downloads.state) {
                        Text(footer)
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.leading, 14)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    languageHintCard
                    deleteCard

                    Color.clear.frame(height: 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
        }
        // System navigation bar, like the other screens pushed from Settings.
        .navigationTitle(DeveloperCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task(id: DiskCheck(
            downloading: downloads.state.downloading,
            failure: downloads.state.failure,
            selected: test.selectedModel,
            diskVersion: downloads.diskVersion
        )) {
            installed = await Self.installedModels()
        }
        // `.alert`, not `.confirmationDialog`: on iOS 26 the anchored dialog drops its Cancel.
        .alert(DeveloperCopy.deleteTitle, isPresented: $confirmingDelete) {
            Button(DeveloperCopy.deleteConfirm, role: .destructive) {
                // On the holder's own task: leaving this screen does not cut the delete short.
                downloads.deleteTestModels()
            }
            Button(DeveloperCopy.cancel, role: .cancel) {}
        } message: {
            Text(DeveloperCopy.deleteMessage)
        }
    }

    // MARK: Cards

    private var modelCard: some View {
        VStack(spacing: 0) {
            modelRow(
                title: DeveloperCopy.off,
                detail: nil,
                note: nil,
                isSelected: test.selectedModel == nil,
                isEnabled: true
            ) {
                test.select(nil)
            }
            ForEach(rows, id: \.model) { row in
                separator
                let note = developerNote(row, download: downloads.state)
                let fraction = row.model == downloads.state.downloading ? downloads.state.fraction : 0
                modelRow(
                    title: row.title,
                    detail: DeveloperCopy.detail(row, fraction: fraction),
                    note: note,
                    isSelected: test.selectedModel == row.model,
                    isEnabled: developerPick(row) != .whisperDownloadInSettings
                ) {
                    switch developerPick(row) {
                    case .select: test.select(row.model)
                    case .startDownload: downloads.start(row.model)
                    case .whisperDownloadInSettings, .nothing: break
                    }
                }
                if row.status == .downloading {
                    downloadProgress(fraction)
                }
            }
        }
        .background(Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Whether a Qwen3-ASR run is told the language (`TestLanguageHint`) or detects it. The toggle
    /// row of Settings › Transcription. Flipping it keeps runs and results.
    private var languageHintCard: some View {
        Toggle(isOn: $test.languageHintEnabled) {
            VStack(alignment: .leading, spacing: 4) {
                Text(DeveloperCopy.languageHint)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.textPrimary)
                Text(DeveloperCopy.languageHintSubtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(Theme.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Theme.background)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onChange(of: test.languageHintEnabled) { _, _ in
            Haptics.impact(.light)
        }
    }

    private var deleteCard: some View {
        Button {
            confirmingDelete = true
        } label: {
            Text(DeveloperCopy.delete)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.danger)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Theme.background)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .pressable(scale: 0.98, dimming: 0.1, haptic: .medium)
        .accessibilityLabel(DeveloperCopy.delete)
    }

    private var separator: some View {
        Rectangle()
            .fill(Theme.separator)
            .frame(height: 1)
            .padding(.leading, 14)
    }

    /// A model row, as the Transcription screen's language rows: title, a grey detail line, an
    /// optional note (the failure sentence in `dangerText`), the check on the selected one. A row
    /// that cannot be picked is dimmed and disabled.
    private func modelRow(
        title: String,
        detail: String?,
        note: DeveloperNote?,
        isSelected: Bool,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16))
                        .foregroundStyle(isEnabled ? Theme.textPrimary : Theme.textSecondary)
                        .multilineTextAlignment(.leading)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.leading)
                    }
                    if let note {
                        Text(note.text)
                            .font(.system(size: 13))
                            .foregroundStyle(note.isFailure ? Theme.dangerText : Theme.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .transition(Motion.iconSwap)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(HighlightRowButtonStyle())
        .disabled(!isEnabled)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A running download: a linear bar in `accent`, and Cancel (a 44 pt target).
    private func downloadProgress(_ fraction: Double) -> some View {
        HStack(spacing: 8) {
            ProgressView(value: max(fraction, 0.02))
                .progressViewStyle(.linear)
                .tint(Theme.accent)
                .accessibilityLabel(DeveloperCopy.status(.downloading, fraction: fraction))
            Button(action: downloads.cancel) {
                Text(DeveloperCopy.cancel)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(DeveloperCopy.cancelDescription)
            .accessibilityAddTraits(.isButton)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
    }

    // MARK: Disk

    /// The test models on this phone now: Qwen from its store, Whisper from the same ready markers
    /// the test coordinator checks before a run.
    private static func installedModels() async -> Set<TranscriptionModelID> {
        var found: Set<TranscriptionModelID> = []
        for spec in QwenModelCatalog.models {
            if let id = spec.id, await QwenModelStore.shared.isInstalled(id) { found.insert(id) }
        }
        for id in TranscriptionModelID.whisperModels where TestTranscription.whisperModelIsDownloaded(id) {
            found.insert(id)
        }
        return found
    }
}

#Preview {
    NavigationStack {
        DeveloperSettingsView()
    }
}
#endif
