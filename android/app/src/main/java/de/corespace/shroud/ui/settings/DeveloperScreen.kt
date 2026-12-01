package de.corespace.shroud.ui.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import de.corespace.shroud.BuildConfig
import de.corespace.shroud.core.transcription.QwenModelCatalog
import de.corespace.shroud.core.transcription.QwenModelStore
import de.corespace.shroud.core.transcription.TranscriptionModelFamily
import de.corespace.shroud.core.transcription.TranscriptionModelId
import de.corespace.shroud.core.transcription.WhisperModelFile
import de.corespace.shroud.core.transcription.WhisperModelStore
import de.corespace.shroud.core.transcription.family
import de.corespace.shroud.core.transcription.test.QwenDownloadState
import de.corespace.shroud.core.transcription.test.TestTranscription
import de.corespace.shroud.ui.LocalAppContainer
import de.corespace.shroud.ui.components.ActionSheet
import de.corespace.shroud.ui.components.ActionSheetItem
import de.corespace.shroud.ui.components.Haptic
import de.corespace.shroud.ui.components.InsetDivider
import de.corespace.shroud.ui.components.PushedScreen
import de.corespace.shroud.ui.components.SettingsCard
import de.corespace.shroud.ui.components.SettingsRow
import de.corespace.shroud.ui.components.ShroudText
import de.corespace.shroud.ui.components.ToggleRow
import de.corespace.shroud.ui.components.ToggleRowSpacing
import de.corespace.shroud.ui.components.highlightRow
import de.corespace.shroud.ui.components.pressable
import de.corespace.shroud.ui.theme.ShroudIcons
import de.corespace.shroud.ui.theme.ShroudTheme
import de.corespace.shroud.ui.theme.inter
import java.math.BigDecimal
import java.math.MathContext
import kotlin.math.roundToLong

/**
 * One model row of Settings › Developer.
 *
 * @property title the model's name, as the test panel names it.
 * @property size its download size, e.g. `0.99 GB` ([DeveloperCopy.size]).
 * @property note a line shown under the row, or null.
 */
data class DeveloperModelRow(
    val model: TranscriptionModelId,
    val title: String,
    val size: String,
    val status: Status,
    val note: String?,
) {
    enum class Status { Installed, Download, Downloading }
}

/**
 * The model rows under `Off`: the Qwen3-ASR models, then this phone's Whisper models. A Qwen model
 * is Installed when [qwen] has all its files, Downloading while it is [downloading]; Whisper's state
 * is [whisper]'s, and nothing downloads a Whisper model any more.
 */
fun developerRows(qwen: QwenModelStore, whisper: WhisperModelStore, downloading: TranscriptionModelId?): List<DeveloperModelRow> {
    fun status(model: TranscriptionModelId, installed: Boolean) = when {
        model == downloading -> DeveloperModelRow.Status.Downloading
        installed -> DeveloperModelRow.Status.Installed
        else -> DeveloperModelRow.Status.Download
    }
    val qwenRows = QwenModelCatalog.models.map { spec ->
        DeveloperModelRow(
            model = spec.id,
            title = TestTranscription.modelName(spec.id),
            size = DeveloperCopy.size(spec.totalBytes),
            status = status(spec.id, qwen.isInstalled(spec.id)),
            note = if (spec.id == TranscriptionModelId.Qwen3_1_7B) DeveloperCopy.UNOFFICIAL_NOTE else null,
        )
    }
    val whisperRows = TranscriptionModelId.whisperModels.mapNotNull { id ->
        val file = WhisperModelFile.forId(id.raw) ?: return@mapNotNull null
        DeveloperModelRow(
            model = id,
            title = TestTranscription.modelName(id),
            size = DeveloperCopy.size(file.sizeBytes),
            status = status(id, whisper.isInstalled(file)),
            note = null,
        )
    }
    return qwenRows + whisperRows
}

/** The line under a model row: [text], red when [isFailure]. */
data class DeveloperNote(val text: String, val isFailure: Boolean)

/**
 * What [row] says under its detail line: the failure of its own last download, else "Another
 * download is running." if it was tapped meanwhile, else its own note (the 1.7B warning).
 */
fun developerNote(row: DeveloperModelRow, download: QwenDownloadState): DeveloperNote? = when {
    download.failedModel == row.model && download.failure != null -> DeveloperNote(download.failure, isFailure = true)
    download.busyHintFor == row.model -> DeveloperNote(DeveloperCopy.BUSY_HINT, isFailure = false)
    else -> row.note?.let { DeveloperNote(it, isFailure = false) }
}

/** What a tap on a model row does. */
enum class DeveloperPick {
    /** The model is on this phone: it becomes the test model. */
    Select,

    /** A Qwen model that is not here: download it, select it when the download succeeds. */
    StartDownload,

    /** A Whisper model that is not here: nothing downloads Whisper models any more, so the row stays unselectable. */
    WhisperDownloadInSettings,

    /** Nothing: a running download is stopped by its Cancel button. */
    Nothing,
}

/** The tap rule of [row]. */
fun developerPick(row: DeveloperModelRow): DeveloperPick = when (row.status) {
    DeveloperModelRow.Status.Installed -> DeveloperPick.Select
    DeveloperModelRow.Status.Downloading -> DeveloperPick.Nothing
    DeveloperModelRow.Status.Download ->
        if (row.model.family == TranscriptionModelFamily.Qwen3) DeveloperPick.StartDownload else DeveloperPick.WhisperDownloadInSettings
}

/** Settings › Developer's copy and number formatting. Debug builds only, so plain constants, as the neighbouring screens hold theirs. */
object DeveloperCopy {
    const val TITLE = "Developer"
    const val SECTION = "Test transcription model"
    const val OFF = "Off"
    const val UNOFFICIAL_NOTE = "Unofficial build. May not load on this phone."
    const val DELETE = "Delete downloaded test models"
    const val DELETE_TITLE = "Delete downloaded test models?"
    const val DELETE_MESSAGE =
        "Removes the Qwen3-ASR 1.7B files from this phone and turns the test model off. The app's own model and Whisper models stay."
    const val WHISPER_DOWNLOAD_HINT = "Not on this phone. Whisper models are no longer downloaded."
    const val BUSY_HINT = "Another download is running."
    const val CANCEL = "Cancel"
    const val CANCEL_DESCRIPTION = "Cancel download"
    const val LANGUAGE_HINT = "Tell the model the language"
    const val LANGUAGE_HINT_SUBTITLE = "Uses the pinned language, else the chat's usual language, else the phone's. Off: the model detects it."

    /** Settings › Developer exists only in a debug build that has the test coordinator; every entry point asks this. */
    fun isAvailable(isDebug: Boolean, hasTestTranscription: Boolean): Boolean = isDebug && hasTestTranscription

    /**
     * From this size up a download is quoted in GB instead of MB. The threshold is 900 MB, not 1 GB,
     * so that the 987 MB Qwen 0.6B reads `0.99 GB`, as the design sketch has it; below it sizes are
     * whole MB (`148 MB`).
     */
    private const val GB_FROM_BYTES = 900_000_000L

    /** [bytes] in decimal units: two significant digits in GB from 900 MB up (`0.99 GB`, `2.4 GB`), whole MB below (`148 MB`). */
    fun size(bytes: Long): String =
        if (bytes >= GB_FROM_BYTES) {
            "${BigDecimal(bytes).movePointLeft(9).round(MathContext(2)).toPlainString()} GB"
        } else {
            "${(bytes / 1_000_000.0).roundToLong()} MB"
        }

    /** The status word of a row: `Installed`, `Download`, or `Downloading 42%` while [fraction] of it is on disk. */
    fun status(status: DeveloperModelRow.Status, fraction: Double): String = when (status) {
        DeveloperModelRow.Status.Installed -> "Installed"
        DeveloperModelRow.Status.Download -> "Download"
        DeveloperModelRow.Status.Downloading -> "Downloading ${(fraction * 100).toInt().coerceIn(0, 100)}%"
    }

    /** The grey line under a row's title: size and status, or the Whisper hint while its file is missing. */
    fun detail(row: DeveloperModelRow, fraction: Double): String {
        val state = if (developerPick(row) == DeveloperPick.WhisperDownloadInSettings) WHISPER_DOWNLOAD_HINT else status(row.status, fraction)
        return "${row.size} · $state"
    }
}

/**
 * Settings › Developer (debug builds only): the test transcription model. Off, a Qwen3-ASR model, or
 * one of this phone's Whisper models; a Qwen model that is not here downloads when picked, with a
 * progress bar and Cancel, and is selected once the download succeeded. With a model picked, voice
 * notes gain "Transcribe with test model" in their long-press menu. Under the models, a switch
 * decides whether a Qwen3-ASR run is told the language (on by default) or detects it.
 *
 * Reads and writes `TranscriptionModule.testTranscription` (null in a release build, where this
 * screen shows nothing) and the module's [de.corespace.shroud.core.transcription.test.QwenDownloads],
 * which keeps a download running when this screen is left.
 */
@Composable
fun DeveloperScreen(onBack: () -> Unit) {
    val module = LocalAppContainer.current.transcription
    val test = module.testTranscription
    if (test == null || !DeveloperCopy.isAvailable(BuildConfig.DEBUG, hasTestTranscription = true)) {
        PushedScreen(DeveloperCopy.TITLE, onBack) {}
        return
    }
    val colors = ShroudTheme.colors
    val selected by test.selectedModel.collectAsState()
    val tellsLanguage by test.languageHintEnabled.collectAsState()
    val downloads = module.qwenDownloads
    val download by downloads.state.collectAsState()
    // Bumped after a delete so the rows read the disk again even when the download state did not change.
    var diskVersion by remember { mutableIntStateOf(0) }
    val rows = remember(download.downloading, download.failure, download.busyHintFor, selected, diskVersion) {
        developerRows(module.qwenModels, module.whisperModels, download.downloading)
    }
    var confirmDelete by remember { mutableStateOf(false) }

    PushedScreen(DeveloperCopy.TITLE, onBack) {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(start = 16.dp, end = 16.dp, top = 8.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            ShroudText(
                DeveloperCopy.SECTION,
                inter(13f, FontWeight.SemiBold),
                colors.textSecondary,
                Modifier.padding(start = 14.dp, top = 4.dp),
            )
            SettingsCard {
                ModelRow(DeveloperCopy.OFF, detail = null, note = null, selected = selected == null, enabled = true) { test.select(null) }
                rows.forEach { row ->
                    InsetDivider(14.dp)
                    val note = developerNote(row, download)
                    ModelRow(
                        title = row.title,
                        detail = DeveloperCopy.detail(row, if (row.model == download.downloading) download.fraction else 0.0),
                        note = note?.text,
                        selected = selected == row.model,
                        enabled = developerPick(row) != DeveloperPick.WhisperDownloadInSettings,
                        noteIsFailure = note?.isFailure == true,
                    ) {
                        when (developerPick(row)) {
                            DeveloperPick.Select -> test.select(row.model)
                            DeveloperPick.StartDownload -> downloads.start(row.model) { test.select(it) }
                            DeveloperPick.WhisperDownloadInSettings, DeveloperPick.Nothing -> Unit
                        }
                    }
                    if (row.status == DeveloperModelRow.Status.Downloading) {
                        DownloadProgress(download.fraction, onCancel = downloads::cancel)
                    }
                }
            }
            SettingsCard {
                ToggleRow(
                    title = DeveloperCopy.LANGUAGE_HINT,
                    subtitle = DeveloperCopy.LANGUAGE_HINT_SUBTITLE,
                    checked = tellsLanguage,
                    spacing = ToggleRowSpacing.Privacy,
                    onCheckedChange = test::setLanguageHintEnabled,
                )
            }
            SettingsCard {
                SettingsRow(
                    DeveloperCopy.DELETE,
                    ShroudIcons.Trash,
                    colors.danger,
                    destructive = true,
                    onClick = { confirmDelete = true },
                )
            }
            Spacer(Modifier.height(24.dp))
        }
    }
    ActionSheet(
        visible = confirmDelete,
        title = DeveloperCopy.DELETE_TITLE,
        message = DeveloperCopy.DELETE_MESSAGE,
        items = listOf(
            ActionSheetItem(DeveloperCopy.DELETE, destructive = true) {
                // Off first, so no run starts on files that are about to go; the download stops and
                // ends before the files are removed.
                test.select(null)
                // On the holder's scope: leaving this screen must not cut the delete short.
                downloads.deleteTestModelsInBackground(onStopped = { test.select(null) }, onDone = { diskVersion++ })
            },
        ),
        onDismiss = { confirmDelete = false },
    )
}

/**
 * A model row: the title, a grey [detail] line, an optional [note] under it (the failure sentence
 * in `danger` when [noteIsFailure]), the check on the selected one. Padding as the Transcription
 * screen's language rows; a row that cannot be picked is dimmed and not pressable.
 */
@Composable
private fun ModelRow(
    title: String,
    detail: String?,
    note: String?,
    selected: Boolean,
    enabled: Boolean,
    noteIsFailure: Boolean = false,
    onClick: () -> Unit,
) {
    val colors = ShroudTheme.colors
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = TranscriptionPicker.ROW_MIN_HEIGHT)
            .highlightRow(onClick = onClick, enabled = enabled)
            .semantics { this.selected = selected }
            .padding(horizontal = 14.dp, vertical = 11.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            ShroudText(title, inter(16f), if (enabled) colors.textPrimary else colors.textSecondary)
            if (detail != null) ShroudText(detail, inter(13f), colors.textSecondary)
            if (note != null) ShroudText(note, inter(13f), if (noteIsFailure) colors.danger else colors.textSecondary)
        }
        SelectionCheck(selected)
    }
}

/** A running download: a 4 dp `accent` bar on a `separator` track, and Cancel. */
@Composable
private fun DownloadProgress(fraction: Double, onCancel: () -> Unit) {
    val colors = ShroudTheme.colors
    Row(
        Modifier
            .fillMaxWidth()
            .padding(start = 14.dp, end = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            Modifier
                .weight(1f)
                .height(4.dp)
                .clip(RoundedCornerShape(2.dp))
                .background(colors.separator),
        ) {
            Box(
                Modifier
                    .fillMaxWidth(fraction.coerceIn(0.02, 1.0).toFloat())
                    .fillMaxHeight()
                    .clip(RoundedCornerShape(2.dp))
                    .background(colors.accent),
            )
        }
        Box(
            Modifier
                .defaultMinSize(minWidth = TranscriptionPicker.ROW_MIN_HEIGHT, minHeight = TranscriptionPicker.ROW_MIN_HEIGHT)
                .pressable(haptic = Haptic.Light, role = Role.Button, onClick = onCancel)
                .clearAndSetSemantics {
                    contentDescription = DeveloperCopy.CANCEL_DESCRIPTION
                    role = Role.Button
                }
                .padding(horizontal = 10.dp),
            contentAlignment = Alignment.Center,
        ) {
            ShroudText(DeveloperCopy.CANCEL, inter(15f, FontWeight.Medium), colors.accent)
        }
    }
}
