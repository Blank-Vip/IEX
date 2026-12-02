import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import OpenGlass
import Metal
import ObjectiveC
import UIKit
import UniformTypeIdentifiers
import WebKit

private let zeLogger = AppLogger(category: "ZeURL")

/// Uses UIKit's document-picker delegate directly. The chat view is embedded
/// in a deep NavigationStack/sheet hierarchy where SwiftUI's `fileImporter`
/// completion can be dropped while the source view is temporarily removed.
/// The picker asks Files to copy the selection before invoking the delegate.
/// This prevents a re-signed build from losing access to an external provider
/// URL while the picker sheet is being dismissed.
private struct ChatAttachmentDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.image, .pdf, .plainText, .json, .sourceCode, .presentation, .spreadsheet, .data]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = true
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: ([URL]) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// Wrapper that resolves an AIChatViewModel from the cache.
/// Used as @StateObject so SwiftUI creates it once per AIChatView lifetime,
/// but the underlying `vm` is the cached (possibly still-running) instance.
@MainActor
private final class CachedViewModel: ObservableObject {
    let vm: AIChatViewModel
    /// True if this ViewModel was freshly created (not found in cache).
    let isNew: Bool
    /// Forwards the VM's objectWillChange to this wrapper so SwiftUI
    /// observes all @Published changes through the @StateObject.
    private var cancellable: AnyCancellable?

    init(sessionId: String?, draftId: String? = nil) {
        if let sessionId {
            let (cached, isNew) = ViewModelCache.shared.getOrCreate(for: sessionId)
            self.vm = cached
            self.isNew = isNew
            // If the cached VM is stale (iCloud merged new MessageV2 rows
            // for this session while we were on a DIFFERENT session and
            // the foreground reload signal never reached us), trigger a
            // fresh loadSession so the bubble list matches SQLite
            // (T-inbound-message-cached-vm-stale). Cache HIT only —
            // `isNew` already loads from scratch.
            if !isNew, ViewModelCache.shared.consumeStaleFlag(sessionId: sessionId) {
                zeLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) — STALE flag consumed, scheduling reload")
                Task { @MainActor [weak vm = cached] in
                    await vm?.loadSession()
                }
            }
            zeLogger.info("🔑DRAFT CachedViewModel.init sessionId=\(sessionId) vm=\(cached.vmInstanceId) isNew=\(isNew)")
        } else if let draftId {
            // [T-foldable-draft] Reuse the draft's ViewModel across a pane
            // layout change so the composer text and attachments survive the
            // rebuild. Falls back to a fresh draft when no ID was supplied.
            let draft = ViewModelCache.shared.getOrCreateDraft(id: draftId)
            self.vm = draft
            self.isNew = true
            zeLogger.info("🔑DRAFT CachedViewModel.init DRAFT id=\(draftId) vm=\(draft.vmInstanceId)")
        } else {
            let draft = ViewModelCache.shared.createDraft()
            self.vm = draft
            self.isNew = true
            zeLogger.info("🔑DRAFT CachedViewModel.init DRAFT vm=\(draft.vmInstanceId)")
        }
        // Forward VM's objectWillChange → this wrapper's objectWillChange
        // so that SwiftUI re-renders when any @Published property on `vm` changes.
        cancellable = vm.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        // iOS 16 fix: When NavigationStack recreates the @StateObject, the new
        // CachedViewModel may wrap a VM that already has messages loaded. Force
        // a re-render so SwiftUI picks up the current state, since objectWillChange
        // events between the old and new subscription may have been lost.
        if !isNew {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }
}

// MARK: - Color Palette (clean light theme)

enum ChatColors {
    static let background = Color(UIColor.systemBackground)
    static let secondaryBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBg = Color(UIColor.secondarySystemBackground)
    static let inputIconBorder = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.35, alpha: 1) : UIColor(white: 0, alpha: 0) })
    static let inputBg = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.12, alpha: 1) : .white })
    static let inputBorder = Color(UIColor.separator)
    static let primaryText = Color(UIColor.label)
    static let secondaryText = Color(UIColor.secondaryLabel)
    static let tertiaryText = Color(UIColor.tertiaryLabel)
    static let userBubble = Color(UIColor.tertiarySystemFill)
    /// Dedicated ChatGPT-style colors for sent message bubbles. Keep these
    /// separate from `userBubble`, which is also used by neutral usage capsules.
    static let userMessageBubble = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.08, green: 0.24, blue: 0.38, alpha: 1)
            : UIColor(red: 0.88, green: 0.95, blue: 0.99, alpha: 1)
    })
    static let userMessageText = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white
            : UIColor(red: 0.03, green: 0.38, blue: 0.68, alpha: 1)
    })
    static let toolBg = Color(UIColor.tertiarySystemGroupedBackground)
    static let toolBorder = Color(UIColor.separator).opacity(0.5)
    static let accent = Color(UIColor.label)
    static let sendButton = Color(UIColor.label)
    static let composerAction = Color(red: 0.12, green: 0.48, blue: 0.93)
    static let sendButtonDisabled = Color(UIColor.quaternaryLabel)
}

// MARK: - System Resource Monitor

class SystemResourceMonitor: ObservableObject {
    @Published var cpuUsage: Double = 0     // 0-100
    @Published var memUsed: UInt64 = 0      // bytes
    @Published var memTotal: UInt64 = 0     // bytes
    private var timer: Timer?
    private var prevCPUTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    func start() {
        sampleCPU() // prime the previous ticks
        updateMemory()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                self?.sampleCPU()
                self?.updateMemory()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func sampleCPU() {
        var loadInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &loadInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return }

        let cur = (user: loadInfo.cpu_ticks.0, system: loadInfo.cpu_ticks.1, idle: loadInfo.cpu_ticks.2, nice: loadInfo.cpu_ticks.3)
        if let prev = prevCPUTicks {
            let userD = Double(cur.user &- prev.user)
            let sysD = Double(cur.system &- prev.system)
            let idleD = Double(cur.idle &- prev.idle)
            let niceD = Double(cur.nice &- prev.nice)
            let total = userD + sysD + idleD + niceD
            if total > 0 {
                cpuUsage = ((userD + sysD + niceD) / total) * 100
            }
        }
        prevCPUTicks = cur
    }

    private func updateMemory() {
        // App memory: internal + compressed (excludes external mappings like mmap/IOKit)
        // This matches Xcode's Memory Gauge more closely than phys_footprint
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if result == KERN_SUCCESS {
            memUsed = UInt64(info.internal) + UInt64(info.compressed)
        }
        memTotal = ProcessInfo.processInfo.physicalMemory
    }

    var formattedCPU: String {
        String(format: "CPU %2.0f%%", cpuUsage)
    }

    func formattedMem(compact: Bool = false) -> String {
        let usedGB = Double(memUsed) / 1_073_741_824
        if compact {
            return String(format: "MEM %.1fG", usedGB)
        }
        let totalGB = Double(memTotal) / 1_073_741_824
        return String(format: "MEM %.1f/%.1f GB", usedGB, totalGB)
    }
}

// MARK: - Main View

/// [T-keyboard-hang] Reference-typed gate for the composer morph. It is
/// deliberately NOT @State/@Published: flipping it must not invalidate body.
/// The geometry observer reads `.active` synchronously; only the final
/// height/width commits touch @State.
///
/// [T-keyboard-hang-1253] `latestFrameHeight` lives here too. It used to be a
/// `@State` written from every `onGeometryChange` callback *before* the
/// transition gate, which made every keyboard frame rebuild the whole chat
/// body even when the height was never committed.
private final class ComposerChromeTransitionGate {
    var active = false
    var waitsForKeyboard = false
    var task: Task<Void, Never>?
    var latestFrameHeight: CGFloat = 0
    /// Freshest composer-row width reported by onGeometryChange. Like
    /// `latestFrameHeight`, this is a plain reference property: recording a
    /// width never invalidates body. The transition end commits it once.
    var latestRowWidth: CGFloat = 0
}

struct AIChatView: View {
    var sessionId: String? = nil
    /// The draft ID from the parent (e.g. "__new__<UUID>") for notification correlation.
    var draftId: String? = nil
    /// If non-nil, this is a read-only view of a remote device's session.
    var remoteDeviceId: String? = nil
    /// Model group to bind when creating a new session (from long-press FAB).
    var initialGroupId: String? = nil
    let receivesIncomingShares: Bool
    @EnvironmentObject var shareCoordinator: ShareCoordinator
    @StateObject private var cached: CachedViewModel

    /// The actual ViewModel — always derived from the @StateObject to avoid
    /// the @ObservedObject re-init-on-body-recompute problem.
    /// CachedViewModel is ObservableObject and forwards objectWillChange from its vm,
    /// so SwiftUI observes changes through `cached`.
    private var vm: AIChatViewModel { cached.vm }

    /// Whether this view is in read-only mode (remote session).
    private var isReadOnly: Bool { remoteDeviceId != nil }

    /// Binding to vm.inputText, routed through the stable @StateObject.
    private var inputTextBinding: Binding<String> {
        Binding(
            get: { cached.vm.inputText },
            set: { cached.vm.inputText = $0 }
        )
    }

    init(sessionId: String? = nil, draftId: String? = nil, remoteDeviceId: String? = nil, initialGroupId: String? = nil,
         receivesIncomingShares: Bool = false) {
        self.sessionId = sessionId
        self.draftId = draftId
        self.remoteDeviceId = remoteDeviceId
        self.initialGroupId = initialGroupId
        self.receivesIncomingShares = receivesIncomingShares
        // [T-ios-aichatview-eager-cachedvm] Build the CachedViewModel INSIDE the
        // StateObject autoclosure so SwiftUI only constructs it the first time
        // this view's StateObject is created — NOT on every struct re-init.
        // ContentView re-evaluates its body (and thus re-inits AIChatView)
        // whenever ANYTHING it observes changes — a sync recentFetchTimer fire,
        // a scenePhase.active transition, an unrelated @Published — none of
        // which should rebuild the view model. The previous `let c =
        // CachedViewModel(...)` ran eagerly before the autoclosure, so every
        // such re-init did a ViewModelCache lookup + Combine sink + an
        // objectWillChange.send (which itself re-triggered updateUIViewController
        // / applySubViewportCompensation). The MLTRACE idle-window capture showed
        // AIChatView.init firing 8× with no user navigation, each tracking a
        // recentFetchTimer / scenePhase event. Deferring construction makes the
        // re-init a no-op when the StateObject already exists. CachedViewModel.init
        // logs its own creation (🔑DRAFT), so the redundant per-init [SessionLoad]
        // line is dropped.
        _cached = StateObject(wrappedValue: CachedViewModel(sessionId: sessionId, draftId: draftId))
        AIChatViewModel.onAppearTimestamp = CFAbsoluteTimeGetCurrent()
    }
    @StateObject private var oauth = ClaudeOAuthManager.shared
    @StateObject private var geminiOAuth = GeminiOAuthManager.shared
    // Face ID lock state moved into `SessionLockGateOverlay` (separate
    // struct) — keeping the @State / @ObservedObject here pushed the
    // body's generic-type depth past iOS 26's runtime metadata budget
    // and triggered an EXC_BAD_ACCESS stack-overflow during
    // `__swift_instantiateConcreteTypeFromMangledNameV2`.
    @StateObject private var speechManager = SpeechRecognitionManager.shared
    @ObservedObject private var mentionIndex = FileMentionIndex.shared
    @ObservedObject private var configStore = ProviderConfigStore.shared
    @ObservedObject private var fontSettings = FontSettings.shared
    @ObservedObject private var deepLink = DeepLinkCoordinator.shared
    @Environment(\.dismiss) private var dismiss
    @State private var inputFocused: Bool = false
    /// The composer should follow the software keyboard's actual visibility,
    /// rather than focus alone: a hardware keyboard can keep focus while the
    /// compact, resting composer remains on screen.
    @State private var softwareKeyboardVisible = false
    @State private var inputHasSelection: Bool = false
    @State private var inputIsScrollable: Bool = false
    /// [T-composer-multiline-row] One-line vs multi-line composer layout,
    /// published by PastableTextView from its existing cached TextKit
    /// measurement. Only a threshold crossing writes this state; layout
    /// frames themselves never do.
    @State private var composerTextIsMultiline: Bool = false
    /// Inner width of the composer row (inside its 10pt horizontal padding).
    /// The multiline decision is always measured against this width's
    /// one-line text column, never the expanded text width, so growing the
    /// row cannot flip the decision back and oscillate.
    @State private var composerRowWidth: CGFloat = 0
    @State private var inputBarHeight: CGFloat = 0
    @State private var listGeometryContext = ChatListGeometryContext()
    @State private var inputBarHeightDebounce: Task<Void, Never>?
    /// [T-keyboard-hang] Non-zero while the composer is morphing between its
    /// compact and expanded chrome (keyboard show/hide or first content).
    /// onGeometryChange records the freshest height but does not publish it
    /// on every animation frame; the transition end commits it once.
    @State private var composerChromeTransition = ComposerChromeTransitionGate()
    /// [T-voice-inputbar-anim-tail] The most recent ON-SCREEN composer height
    /// reported by onGeometryChange lives in
    /// `composerChromeTransition.latestFrameHeight` (a plain reference-type
    /// property, not @State). The debounced commit reads IT instead of the
    /// height captured when its timer was armed: the panel's expand/collapse +
    /// transcript-band animations are 280ms, so the value that arms the timer
    /// is routinely a mid-animation sample, and committing it froze the bottom
    /// inset at a transitional height (log 07-14 15:34: settled=312.67 / 363
    /// while the panel was really 232 → 210). [T-keyboard-hang-1253] Keeping
    /// the per-frame sample off SwiftUI state makes the freshness free.
    /// [T-voice-inputbar-stale-height] False until the FIRST non-zero
    /// inputBarHeight lands. The first write (session open / initial composer
    /// layout) is applied IMMEDIATELY (leading edge) so the message list computes
    /// the correct bottom inset on its very first pass and snaps straight to the
    /// bottom — no visible "scroll, pause, scroll" from a late debounced correction
    /// (regression from pure trailing-edge debounce). Only SUBSEQUENT height
    /// changes (voice compact↔expanded transitions that sample mid-animation
    /// frames) go through the 300ms trailing debounce that fixes the stuck
    /// stale-height voice-panel-blank bug.
    @State private var didSeedInputBarHeight = false
    /// Swipe-up-to-send drag progress in 0...1. Drives the floating send-arrow
    /// hint opacity / scale and acts as the threshold check on gesture end.
    /// Only updated while the input field has non-empty text.
    @State private var sendSwipeProgress: CGFloat = 0
    /// Live finger location within the input-bar coordinate space while a
    /// swipe-up-to-send drag is in progress. Drives the floating send-arrow
    /// hint position so it visually follows the user's finger.
    @State private var sendSwipeLocation: CGPoint = .zero
    /// Vertical drag distance (points) above which a swipe-up release fires
    /// `performSend()`. Below this, the hint animates away with no action.
    private static let kSendSwipeThreshold: CGFloat = 120
    /// Progress fraction (0...1) at which the release-to-send threshold
    /// engages: haptic tick fires, capsule is fully opaque, and lifting the
    /// finger sends. Set below 1.0 so users get earlier confirmation that
    /// they've reached the trigger zone.
    private static let kSendSwipeArmFraction: CGFloat = 0.8
    @State private var floatingBarHeight: CGFloat = 0
    @AppStorage("toolStatusBarEnabled") private var toolStatusBarEnabled: Bool = true
    @AppStorage(ChatTranscriptDisplayMode.preferenceKey) private var transcriptDisplayMode = ChatTranscriptDisplayMode.standard
    @AppStorage("toolPreviewEnabled") private var toolPreviewEnabled: Bool = true
    @AppStorage(ZeSubAgentPreferences.dockEnabledKey) private var subAgentDockEnabled: Bool = true
    @AppStorage(ZeSubAgentPreferences.enabledKey) private var subAgentsEnabled: Bool = true
    @State private var showFileBrowser = false
    // [T-browser-download-ux-v2] Downloads panel + "Show in Files" locate target.
    @State private var showDownloadsPanel = false
    @State private var locateDownloadTarget: DownloadLocateTarget?
    /// Total session count snapshot (persisted in DB) — used to decide
    /// whether to show the New-Chat onboarding directory grid. Only the
    /// "first-time, no sessions yet" case shows it; returning users with
    /// any prior chat skip the grid even when starting a new draft.
    /// Populated lazily on first appearance.
    @State private var totalSessionCount: Int? = nil
    @State private var showBrowserSheet = false
    @State private var showTerminal = false
    @State private var terminalInitCommand: String?
    @State private var showAttachmentMenu = false
    @State private var pendingTextPaste: ComposerTextPasteChoice?
    @State private var isDropTargeted = false
    @State private var showCamera = false
    @State private var showPhotoPicker = false
    @State private var showDocumentPicker = false
    @State private var showRemoteDiskPicker = false
    @State private var showMoveToSheet = false
    @State private var showClearChatConfirm = false
    /// [T-new-chat-menu-entry] Confirmation gate for "New Chat" from the "…"
    /// menu while the current session is still streaming: stopping the task is
    /// destructive enough to warrant an explicit confirm.
    @State private var showNewChatStopConfirm = false
    @State private var showForcePullConfirm = false
    // [inline-voice] Inline voice input mode: the composer's text area becomes a
    // VAD waveform + live transcript when active. Backed by a shared in-memory
    // preference so the voice/text choice carries across sessions (reset on cold
    // start), like an input method's current state.
    @ObservedObject private var voiceMode = VoiceModePreference.shared
    private var voiceInputActive: Bool {
        get { voiceMode.isVoiceActive }
        nonmutating set { voiceMode.isVoiceActive = newValue }
    }
    @StateObject private var voiceVM = VoiceInputViewModel()
    @StateObject private var voiceCallPresentation = ChatVoiceCallPresentation()
    @State private var voiceCallExpanded = false
    @State private var chatViewportWidth: CGFloat = 0
    #if DEBUG
    @State private var verificationVoiceProvider: ProviderInstance?
    #endif
    /// Global read-replies state — observed so the voice-mode "Read replies" toggle
    /// reflects enabled/muted in lockstep with the global voice-output capsule.
    @ObservedObject private var voiceOutput = VoiceOutputState.shared
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    /// [T-codex-fast-mode] Codex Fast Mode toggle ("..." menu, OpenAI OAuth
    /// only). Same key OpenAIProvider reads at request-build time; @AppStorage
    /// so the toolbar (menu checkmark + nav bolt badge) re-renders on flip.
    @AppStorage(OpenAIProvider.fastModeDefaultsKey) private var codexFastModeEnabled: Bool = false
    // Observe the in-app language so the view's body re-runs the moment
    // the user switches it. Without this, parts of the chat surface that
    // hold UIKit-bridged strings (PastableTextView placeholder, etc.)
    // keep their captured-at-makeUIView text until the next unrelated
    // state change forces a re-evaluate. The body re-eval propagates the
    // new `String(localized:)` result through to `updateUIView`, which
    // already syncs the placeholder UILabel via its viewWithTag(999) path.
    @AppStorage("appLanguage") private var observedAppLanguage: String = ""
    @State private var isForcePulling = false
    @State private var forcePullToast: String?
    @State private var compactConfirmMessageId: UUID?
    /// True while unsent share-extension content is in the input bar.
    @State private var hasInjectedShareContent = false
    @State private var showModelPicker = false
    @State private var showSoulSettings = false
    @State private var headerActivityText: String? = nil
    @State private var avatarCelebration: Date? = nil
    @AppStorage(SoulAppearancePreferences.headerAvatarSizeKey)
    private var headerAvatarSize = SoulAppearancePreferences.defaultHeaderAvatarSize
    @State private var headerOverflowInset: CGFloat = {
        let stored = UserDefaults.standard.object(forKey: SoulAppearancePreferences.headerAvatarSizeKey) as? Double
            ?? SoulAppearancePreferences.defaultHeaderAvatarSize
        return SoulAppearancePreferences.headerAvatarSize(stored) - 8
    }()
    @State private var showSessionSkills = false
    @State private var showSessionMCPs = false
    @State private var showSessionMemory = false
    @State private var showEnhancedCacheAlert = false
    @State private var showTokenUsage = false
    // [T-ios-json-open-provider-import-prompt] A shared/opened JSON file that
    // looks like a Provider export (providerType + credentialType + models)
    // prompts the user to choose: import as a provider, or add as a chat
    // attachment. Captured here while the confirmationDialog is up — the JSON
    // string for import + a temp-copied file URL for the attachment path
    // (the original shared file is cleaned up right after ingestion).
    @State private var pendingProviderImport: PendingProviderImport?
    @State private var promptedShareIDs: Set<UUID> = []
    @State private var providerImportResult: String?
    @State private var screenshotPreview: ChatScreenshotPreview?
    /// [T-chat-search] In-conversation search panel. The model owns the query
    /// and hits; the overlay owns presentation only.
    private var chatSearchModel: ChatSearchModel { vm.chatSearch }
    @State private var showChatSearch = false
    @State private var searchHeaderBounds: ChatSearchHeaderBounds?
    @State private var searchBarHeight: CGFloat = 0
    @State private var searchContentBounds: ChatListGeometryContext.SearchContentBounds?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// [T-session-share] Presents the session export / share configuration.
    @State private var showSessionShare = false
    @State private var selectedShareMessageId: UUID?
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var attachmentGridHeight: CGFloat = 0
    @State private var transcriptHeight: CGFloat = 0
    /// Tracks how much of recognizedText has already been appended to inputText.
    @State private var lastRecognizedLength: Int = 0
    /// Intent-based auto-scroll: stays true until the user actively scrolls up
    @State private var topSafeAreaInset: CGFloat = 59
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.scenePhase) private var scenePhase
    /// [T-keyboard-hang-1253] Render-key input: the keyboard viewport
    /// hosts are re-rooted only when what they display (including the
    /// effective color scheme) actually changes.
    @Environment(\.colorScheme) private var chatRenderColorScheme
    /// Face ID lock state — observed so the navbar title can blur in
    /// lockstep with the chat-body SessionLockGateOverlay (both read
    /// `lockStore.isVisuallyLocked(sid)` rather than recomputing the
    /// 4-guard expression independently).
    @ObservedObject private var lockStore = SessionLockStore.shared
    /// Server commands and mutations proposed by a model pause here until the
    /// user explicitly allows or denies the individual remote operation.
    /// A model may only prepare non-secret server metadata. This store drives
    /// the native review form where the user controls every persisted field.
    @ObservedObject private var remoteServerAIDraftStore = RemoteServerAIDraftStore.shared
    @ObservedObject private var remoteDiskAIDraftStore = RemoteDiskAIDraftStore.shared
    /// Opacity for the fallback capsule highlight (animated 3× pulse on model switch).
    @State private var fallbackPulseOpacity: Double = 0
    /// [T-chat-auto-compact-warning] Opacity for the composer's red mist.
    /// Reuses the same 3× red breathing visual as the provider fallback.
    @State private var compactWarningPulseOpacity: Double = 0
    /// Human-readable warning shown above the composer while the context is
    /// inside the pre-compaction band (and auto-compact is on).
    @State private var showAutoCompactWarning = false

    /// Snapshot of the current session's title + category, refreshed when the
    /// session updates (e.g. auto-generated title arrives). Nil until first load.
    @State private var titlePillSession: ChatSession?
    /// Session being edited via the title-pill tap. Drives the SessionEditSheet.
    @State private var titlePillEditSession: ChatSession?
    /// Default chat title for sessions without a generated title. Sourced
    /// from SOUL.md (`name`), falls back to "Ze". Refreshed on .soulMdChanged.
    @State private var soulName: String = SoulStore.cachedMetadata.displayName

    /// True when any sheet or fullScreenCover is presented (suppress auto-focus to avoid keyboard bugs).
    private var hasOverlayPresented: Bool {
        showFileBrowser || showBrowserSheet || showTerminal || showCamera
            || showPhotoPicker || showDocumentPicker || showRemoteDiskPicker || showModelPicker || showSoulSettings
            || remoteServerAIDraftStore.pending != nil || remoteDiskAIDraftStore.pending != nil
    }

    /// Tracks whether this ChatView is the currently visible screen.
    /// Set to false in onDisappear (e.g. when another page is pushed),
    /// used to suppress auto-focus so the keyboard doesn't pop up behind other pages.
    @State private var isChatViewVisible: Bool = false

    // ze:// link preview sheet state — hoisted from ZeOpenURLHandler so
    // sheet presentation originates from a stable window-hierarchy root and
    // plays its slide-up transition correctly. See ZeOpenURLHandler for rationale.
    @State private var previewImageFile: URL?
    @State private var imageGallery: GalleryPresentation?
    @State private var previewVideoFile: URL?
    @State private var previewAudioFile: URL?
    @State private var previewTextFile: URL?
    @State private var previewMarkdownFile: URL?
    @State private var previewHTMLFile: URL?
    @State private var previewDocumentFile: URL?
    @State private var shareFile: URL?
    @State private var safariURL: URL?
    @State private var fullBrowserURL: URL?
    @State private var fullBrowserIsLocal = false
    /// Filename to show in the "file missing" alert. Set by `handleZeURLTap`
    /// when `resolveZeFileURL` returns nil for a tapped `ze://` link
    /// (file was deleted, the session was pruned, or iCloud hasn't synced yet).
    @State private var missingZeFileName: String?

    /// Kept outside the very large chat `body` expression so the lightweight
    /// navigation bridge does not make Swift's view-type inference explode.
    @ViewBuilder
    private var compactNavigationGestureSupport: some View {
        if showsCompactToolbarNavigation {
            CompactChatInteractivePopEnabler(onDismiss: { dismiss() })
                .frame(width: 0, height: 0)
        }
    }

    // Keep real type-erasure boundaries between layout and modifier groups.
    // The iOS 18.1 device report (2026-11-06) exhausts the main-thread stack
    // decoding composer metadata while this entire body is being constructed.
    // Erasing only the finished tree leaves that construction just as deep.
    var body: some View { chatLifecycle }

    private var canPresentChatSearch: Bool {
        guard isChatViewVisible, !titleIsVisuallyLocked else { return false }
        switch vm.kernelStatus {
        case .booting, .failed: return false
        default: return true
        }
    }

    private var searchBarTop: CGFloat? {
        guard showChatSearch, canPresentChatSearch else { return nil }
        return searchHeaderBounds.map { max(0, $0.bottom + 4) }
    }

    private var searchBarBottomInWindow: CGFloat? {
        guard let searchBarTop, let searchHeaderBounds, searchBarHeight > 0 else { return nil }
        return searchHeaderBounds.windowOriginY + searchBarTop + searchBarHeight
    }

    private var chatListTopOverlayInset: CGFloat {
        let ordinary = max(0, headerOverflowInset - 10)
        guard let bottom = searchBarBottomInWindow, let searchContentBounds else { return ordinary }
        return max(ordinary, bottom - searchContentBounds.listTop)
    }

    private var chatSearchBannerPadding: CGFloat? {
        guard let bottom = searchBarBottomInWindow else { return nil }
        return max(0, bottom - (searchContentBounds?.bannerTop ?? (searchHeaderBounds?.barBottomInWindow ?? bottom)))
    }

    private var chatLayout: AnyView {
        AnyView(
            ChatKeyboardViewport(
                content: chatViewportContent,
                composer: chatComposerContent,
                contentRenderKey: AnyHashable(chatViewportContentRenderKey),
                composerRenderKey: AnyHashable(chatComposerRenderKey),
                avoidsKeyboard: !voiceInputActive || voiceVM.isEditingTranscript,
                // Header fading is rendered by the scoped navigation overlay,
                // above scrolling content and below the header controls.
                // Do not also mask the nested content host.
                fadeCompleteY: 0,
                usesWindowHeaderFade: false,
                geometryContext: listGeometryContext,
                geometryConfiguration: .init(
                    fallbackInputHeight: inputBarHeight,
                    attachmentHeight: standaloneAttachmentTrayHeight,
                    floatingHeight: hasFloatingPreview ? max(floatingBarHeight, 80) : 0,
                    topOverlayInset: chatListTopOverlayInset,
                    usesLiveTextGeometry: !voiceInputActive,
                    searchTopIsMeasured: searchBarBottomInWindow != nil && searchContentBounds != nil),
                onSearchContentBounds: showChatSearch ? { searchContentBounds = $0 } : nil
            )
            // UIKit owns the keyboard edge. A second SwiftUI avoidance pass
            // would animate the entire host before its constraints can follow.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .overlay { SessionLockGateOverlay(sessionId: vm.sessionId) }
            .overlay { kernelBootOverlay }
        )
    }

    // [T-keyboard-hang-1253] Render keys for the two keyboard-hosted
    // SwiftUI roots. They deliberately contain DISPLAY inputs only:
    // per-frame geometry such as latestInputBarFrameH never appears here.
    // `inputBarHeight` is the settled / committed height (at most once per
    // keyboard transition), not the interrupted per-frame sample.
    private var chatViewportContentRenderKey: ChatViewportContentRenderKey {
        ChatViewportContentRenderKey(
            viewModelID: ObjectIdentifier(vm),
            transcriptDisplayMode: transcriptDisplayMode,
            messageCount: vm.messages.count,
            firstMessageID: vm.messages.first?.id,
            lastMessageID: vm.messages.last?.id,
            sessionID: vm.sessionId,
            isLoadingSession: vm.isLoadingSession,
            hasCompletedInitialLoad: vm.hasCompletedInitialLoad,
            isProcessing: vm.isProcessing,
            errorMessage: vm.errorMessage,
            transientNotice: vm.transientNotice,
            isNearBottom: vm.isNearBottom,
            inputBarHeight: inputBarHeight,
            standaloneAttachmentTrayHeight: standaloneAttachmentTrayHeight,
            floatingBarHeight: floatingBarHeight,
            hasFloatingPreview: hasFloatingPreview,
            toolStatusBarEnabled: toolStatusBarEnabled,
            toolPreviewEnabled: toolPreviewEnabled,
            maxContentWidth: maxContentWidth,
            headerOverflowInset: headerOverflowInset,
            listTopOverlayInset: chatListTopOverlayInset,
            searchBannerPadding: chatSearchBannerPadding,
            showChatSearch: showChatSearch,
            voiceCallActive: voiceCallPresentation.isActive,
            voiceCallExpanded: voiceCallExpanded,
            subAgentsEnabled: subAgentsEnabled,
            subAgentDockEnabled: subAgentDockEnabled,
            isReadOnly: isReadOnly,
            totalSessionCount: totalSessionCount,
            speakEnabled: vm.speakEnabled,
            speechPlayerExpanded: vm.speechPlayerExpanded,
            isDark: chatRenderColorScheme == .dark)
    }

    private var chatComposerRenderKey: ChatComposerRenderKey {
        ChatComposerRenderKey(
            messageCount: vm.messages.count,
            isNearBottom: vm.isNearBottom,
            floatingBarHeight: floatingBarHeight,
            standaloneAttachmentTrayHeight: standaloneAttachmentTrayHeight,
            inputText: vm.inputText,
            pendingQuote: vm.pendingQuote,
            pendingCaret: vm.pendingCaret,
            attachmentSignature: vm.attachments.map { "$\($0.id.uuidString)|$\($0.fileName)|$\($0.loadState)" },
            loadingVideoCount: vm.loadingVideoCount,
            isSuspended: vm.isSuspended,
            isProcessing: vm.isProcessing,
            isReady: vm.isReady,
            editingMessageIndex: vm.editingMessageIndex,
            showSlashMenu: vm.showSlashMenu,
            showMentionMenu: vm.showMentionMenu,
            slashFilter: vm.slashFilter,
            slashMenuSelectedIndex: vm.slashMenuSelectedIndex,
            mentionFilter: vm.mentionFilter,
            mentionSelectedIndex: vm.mentionSelectedIndex,
            thinkingLevel: String(describing: vm.currentThinkingLevel),
            memoryEnabled: vm.memoryEnabled,
            autoCompactEnabled: vm.autoCompactEnabled,
            voiceUsedInComposition: vm.voiceUsedInComposition,
            inputFocused: inputFocused,
            inputHasSelection: inputHasSelection,
            inputIsScrollable: inputIsScrollable,
            composerRowWidth: composerRowWidth,
            composerTextIsMultiline: composerTextIsMultiline,
            voiceInputActive: voiceInputActive,
            speechRecording: speechManager.state == .recording,
            recognizedTextCount: speechManager.recognizedText.count,
            softwareKeyboardVisible: softwareKeyboardVisible,
            hasComposerContent: hasComposerContent,
            showAutoCompactWarning: showAutoCompactWarning,
            compactWarningPulseOpacity: compactWarningPulseOpacity,
            hasInjectedShareContent: hasInjectedShareContent,
            hasMovableShareContent: hasMovableShareContent,
            showMoveToSheet: showMoveToSheet,
            showChatSearch: showChatSearch,
            voiceCallActive: voiceCallPresentation.isActive,
            inputBarHeight: inputBarHeight,
            maxContentWidth: maxContentWidth,
            attachmentGridHeight: attachmentGridHeight,
            hasFloatingPreview: hasFloatingPreview,
            toolStatusBarEnabled: toolStatusBarEnabled,
            toolPreviewEnabled: toolPreviewEnabled,
            inputFontSize: FontSettings.shared.scaledChatInput(16.5),
            isDark: chatRenderColorScheme == .dark)
    }

    private var chatComposerContent: AnyView {
        AnyView(
        ZStack(alignment: .bottom) {
            // Tap-outside catcher placed UNDER the popup (declared
            // first → lower z-order). When the popup is visible,
            // the catcher fills the ZStack and absorbs taps that
            // land outside the popup card. Taps on the popup
            // itself naturally fall through to the popup view
            // because it sits on top in z-order.
            if !showChatSearch && (vm.showSlashMenu || vm.showMentionMenu) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if vm.showSlashMenu { vm.dismissSlashMenu() }
                        else { vm.dismissMentionMenu() }
                    }
            }
            // Structural anchoring follows even the first accessory layout,
            // before its geometry callback has published a measured height.
            VStack(spacing: 0) {
                // Own the button's hit bounds; its overlay anchors to the visible
                // status bar, or the input bar when no status bar is mounted.
                if !vm.messages.isEmpty && !vm.isNearBottom {
                    Color.clear.frame(height: 36 + 12).allowsHitTesting(false)
                }
                VStack(spacing: 0) {
                    // With tools visible, the tray shares their accessory layout.
                    // Counting it as a preceding row lifts it by the preview height.
                    if !hasFloatingPreview { attachmentPreviewTray }
                    floatingToolPreview
                        .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0.25) : UIColor(white: 0, alpha: 0) }), radius: 6, x: 0, y: 4)
                    #if DEBUG
                    if isReadOnly {
                        forkBanner.chatScrollArrowAnchor(.inputBar)
                    } else {
                        inputBar
                    }
                    #else
                    inputBar
                    #endif
                }
                // Register the composer (tool preview + input bar) as a
                // region the global speech capsule must not cover.
                .capsuleProtectedFrame("inputBar")
                .disabled(voiceCallPresentation.isActive || showChatSearch)
                .opacity(showChatSearch ? 0 : 1)
                .allowsHitTesting(!showChatSearch)
                .accessibilityHidden(showChatSearch)
            }
            .overlayPreferenceValue(ChatScrollArrowAnchorKey.self) { regions in
                GeometryReader { geometry in
                    let visibleRegions = regions.filter { region in
                        let bounds = geometry[region.bounds]
                        return !bounds.isNull && !bounds.isEmpty
                    }
                    if !showChatSearch, let anchor = visibleRegions.first(where: { $0.target == .toolStatusBar })
                        ?? visibleRegions.first(where: { $0.target == .inputBar }) {
                        let visibleTop = geometry[anchor.bounds].minY
                        scrollToBottomControl
                            .position(x: geometry.size.width / 2, y: visibleTop - (36 + 12) / 2)
                    }
                }
            }
            // [T-keyboard-hang P0-1.3] Deliberately retained: the current
            // ZStack(alignment: .bottom) implementation puts the popup's
            // bottom edge at the composer's bottom minus this padding. The
            // `popupOverlayContainer` comment describes an older catcher-
            // overlay layout that no longer exists; removing this padding
            // would drop the slash/@ menu over the input bar. It now reads a
            // value that is committed at most once per keyboard transition.
            inputPopupOverlay
                .padding(.bottom, inputBarHeight)
                .opacity(showChatSearch ? 0 : 1)
                .allowsHitTesting(!showChatSearch)
                .accessibilityHidden(showChatSearch)
        }
        .environmentObject(vm)
        .environmentObject(shareCoordinator)
        .environment(\.chatSessionId, vm.sessionId)
        )
    }

    private var chatViewportContent: AnyView {
        AnyView(
        ZStack {
            // Messages — floating tool preview overlaid at bottom
            messagesArea
                // This is a NEW hosting root inside ChatKeyboardViewport.
                // The outer page's ignoresSafeArea does not cross that boundary.
                // Extend only the transcript behind the navigation controls;
                // the input/voice overlays retain their existing safe areas.
                .ignoresSafeArea(.container, edges: .top)
                .safeAreaInset(edge: .top, spacing: 0) { chatTopBanners }
                // Collapse the expanded speech player on a tap anywhere in the chat
                // area. Attached as a SIMULTANEOUS TapGesture directly on the content
                // (no full-screen hit-test overlay, which blocked scrolling) so a tap
                // collapses the player while scroll/drag still work normally. The tap
                // only acts when the player is expanded; otherwise it's a no-op.
                .simultaneousGesture(
                    TapGesture().onEnded {
                        if vm.speakEnabled && vm.speechPlayerExpanded {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                vm.speechPlayerExpanded = false
                            }
                        }
                    }
                )
                .overlay(alignment: .bottomTrailing) {
                    floatingSpeechButton
                }
                .overlay {
                    // Session-loading indicator, two flavors by scenario:
                    //  • ENTERING the session (first load, nothing rendered yet)
                    //    → centered soft loading card with a gentle fade+scale
                    //    exit, replacing the abrupt bare system spinner.
                    //  • Any LATER reload (iCloud sync, compaction, stale-cache
                    //    refresh) while content is on screen → keep the small
                    //    unobtrusive spinner; the big card must never cover
                    //    content the user is already reading.
                    ZStack {
                        // Pre-load window: isLoadingSession only flips once
                        // loadSession() actually begins (onAppear → Task →
                        // repairSessionIfNeeded → loadSession), so gating the
                        // card on it alone left a blank screen for that gap.
                        // Treat "real session, nothing loaded yet" as loading
                        // from the very first frame of the push.
                        let enteringUnloaded = sessionId != nil
                            && vm.messages.isEmpty
                            && !vm.hasCompletedInitialLoad
                        if (vm.isLoadingSession || enteringUnloaded) && vm.messages.isEmpty {
                            // Entering: nothing rendered yet — show the dots.
                            // In-place reloads with content on screen (iCloud
                            // sync fetch → reloadMessagesFromDB → loadSession
                            // right after entry is the common case) show NO
                            // overlay at all: the content stays visible and
                            // interactive, and a centered gray "…" right after
                            // the blue entry dots read as a glitch, not
                            // feedback (user report 2026-07-06).
                            SessionLoadingCard()
                                .transition(.opacity.combined(with: .scale(scale: 0.92)))
                                .accessibilityIdentifier("sessionLoadingCard")
                        }
                    }
                    .animation(.easeOut(duration: 0.28), value: vm.isLoadingSession)
                    .allowsHitTesting(false)
                }
                .overlay {
                    if !showChatSearch && (vm.showSlashMenu || vm.showMentionMenu) {
                        Color.clear.contentShape(Rectangle()).onTapGesture {
                            if vm.showSlashMenu { vm.dismissSlashMenu() }
                            else { vm.dismissMentionMenu() }
                        }
                    }
                }
                .onChange(of: vm.isLoadingSession) { newValue in
                    // [SpinnerTrace] Every transition of the
                    // session-loading overlay logged, so we can confirm
                    // whether a center-spinner report corresponds to
                    // this overlay or some other ProgressView in the
                    // chat.
                    zeLogger.warning("[SpinnerTrace] isLoadingSession → \(newValue) sid=\(vm.sessionId?.prefix(8) ?? "nil") msgs=\(vm.messages.count)")
                }

        }
        .environmentObject(vm)
        .environmentObject(shareCoordinator)
        .environment(\.chatSessionId, vm.sessionId)
        )
    }

    @ViewBuilder
    private var chatTopBanners: some View {
        let callProvider = voiceCallPresentation.isActive ? activeCallProvider : nil
        let showsDock = subAgentsEnabled && subAgentDockEnabled && !isReadOnly && vm.sessionId != nil
        if callProvider != nil || showsDock || vm.errorMessage != nil || vm.transientNotice != nil {
            VStack(spacing: 0) {
                if let callProvider {
                    ChatVoiceCallPanelHost(coordinator: voiceCallPresentation.coordinator,
                                           provider: callProvider, isExpanded: $voiceCallExpanded)
                        .background(ChatCallLayoutMarker(identifier: "chat.verify.voicePanel"))
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
                }
                if showsDock, let rootSessionId = vm.sessionId {
                    ZeSubAgentDockView(rootSessionId: rootSessionId, parent: vm)
                }
                if let error = vm.errorMessage { errorBanner(error) }
                if let notice = vm.transientNotice {
                    Text(notice)
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.black.opacity(0.75))
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                if vm.transientNotice == notice { vm.transientNotice = nil }
                            }
                        }
                }
            }
            .padding(.top, chatSearchBannerPadding ?? (callProvider == nil ? 0 : max(headerOverflowInset, 28)))
            .background(alignment: .top) {
                ChatSearchBannerAnchor(geometry: listGeometryContext)
                    .frame(height: 0)
            }
        }
    }

    private var chatSearchRow: some View {
        ZStack(alignment: .top) {
            if let top = searchBarTop {
                ChatSearchOverlay(model: chatSearchModel, onClose: closeChatSearch,
                                  allowsInitialFocus: !hasOverlayPresented && !voiceInputActive,
                                  focusHeader: searchHeaderBounds?.focusHeader,
                                  isCurrentFocusRequest: { request in
                                      chatSearchModel.isActive && chatSearchModel.focusRequest == request
                                  })
                    .background(ChatCallLayoutMarker(identifier: "chat.verify.searchBar"))
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                        if abs(searchBarHeight - height) > 0.5 { searchBarHeight = height }
                    }
                    .padding(.top, top)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: searchBarTop != nil)
        .allowsHitTesting(searchBarTop != nil)
        .accessibilityHidden(searchBarTop == nil)
    }

    private var chatNavigation: AnyView {
        AnyView(
        chatLayout
        .background(ChatColors.background)
        .background(alignment: .topLeading) {
            compactNavigationGestureSupport
        }
        .onDrop(of: [.image, .movie, .fileURL, .data], isTargeted: $isDropTargeted) { providers in
            handleDropProviders(providers)
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8]))
                    .background(Color.accentColor.opacity(0.08).clipShape(RoundedRectangle(cornerRadius: 16)))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        // [T-chat-search] One modifier instead of an inline overlay + onChange:
        // inlining them pushed `body` past the type-checker's expression
        // budget ("unable to type-check this expression in reasonable time").
        .modifier(ChatSearchPresentation(
            model: chatSearchModel,
            viewModel: vm,
            isPresented: $showChatSearch,
            isLocked: titleIsVisuallyLocked,
            onOpen: prepareInputForChatSearch,
            onClose: {
                searchBarHeight = 0
                searchContentBounds = nil
            }
        ))
        .environment(\.chatSessionId, vm.sessionId)
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { chatViewportWidth = geometry.size.width }
                .onChange(of: geometry.size.width) { chatViewportWidth = $0 }
        })
        .modifier(NavBarStyleModifier(
            topSafeAreaInset: $topSafeAreaInset,
            providerBadge: AnyView(chatNavPrincipalContent),
            headerSize: chatHeaderSize,
            headerKey: chatNavigationHeaderKey,
            onHeaderOverflow: { value in
                if abs(headerOverflowInset - value) > 0.5 { headerOverflowInset = value }
            },
            onSearchHeaderBounds: { searchHeaderBounds = $0 },
            searchOverlay: AnyView(chatSearchRow)))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(showsCompactToolbarNavigation)
        // [T-ios-navbar-toolbar-host] The ENTIRE toolbar now lives inside an
        // equatable-gated host child. Root cause of the mid-streaming "..."
        // menu refresh (4th attempt, this one from instrumentation): with
        // .toolbar attached on this (per-token re-evaluated) chain, the
        // ToolbarContent builder itself re-ran on EVERY streaming tick
        // (NavbarEval toolbarPass=34/stream) and handed the bridge a brand-new
        // ToolbarContent value each time — which it re-pushed to the
        // UINavigationItem, refreshing the OPEN UIMenu, even while both inner
        // Equatable gates provably held (titleEval=3, menuEval=2). Hosting the
        // toolbar in a child whose body is gated on the displayed inputs means
        // the builder simply never re-runs during a stream: no new
        // ToolbarContent, nothing to re-push, and the native SwiftUI Menu
        // (with the system's round Liquid-Glass chrome) can stay.
        // .equatable() is MANDATORY here, not an optimization hint: device
        // instrumentation (2026-07-17 23:53, == FALSE count 0 while
        // hostEval == toolbarPass) proved SwiftUI does NOT consult a plain
        // Equatable conformance for this generic closure-holding view in the
        // .background position — the gate silently never engaged. EquatableView
        // wrapping is the only guaranteed path to ==.
        .background(
            ChatToolbarHost(key: chatToolbarKey, leading: {
                Button {
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Capsule().frame(width: 20, height: 2)
                        Capsule().frame(width: 12, height: 2)
                    }
                    .frame(width: 24, height: 24, alignment: .leading)
                    .foregroundStyle(ChatColors.primaryText)
                }
                .buttonStyle(ChatHeaderButtonStyle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .modifier(ChatToolbarSideGlass(isCircle: true))
                .accessibilityLabel("会话列表")
            }, title: {
                // The centered avatar stack is hosted above the transparent bar.
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            }, trailing: {
                HStack(spacing: 0) {
                    voiceCallButton
                    trailingMenu.frame(width: 44, height: 44)
                }
                .padding(.horizontal, 2)
                .frame(height: 44)
                .modifier(ChatToolbarSideGlass(isCircle: false))
            })
            .equatable()
        )
        )
    }

    private var chatPresentations: AnyView {
        AnyView(
        chatNavigation
        .sheet(item: $titlePillEditSession) { session in
            SessionEditSheet(session: session) { newTitle, newCategory in
                Task {
                    await ChatStore.shared.updateSessionTitle(session.id, title: newTitle, category: newCategory)
                    refreshTitlePillSession()
                }
                titlePillEditSession = nil
            }
        }
        .alert(String(localized: "Force Pull Messages"), isPresented: $showForcePullConfirm) {
            Button(String(localized: "Pull from iCloud"), role: .destructive) {
                runForcePull()
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "This will delete all local messages for this chat and re-download them from iCloud. Local changes that haven't synced yet will be lost. Continue?"))
        }
        .alert("粘贴为文件", isPresented: Binding(
            get: { pendingTextPaste != nil },
            set: { if !$0 { pendingTextPaste = nil } }
        ), presenting: pendingTextPaste) { choice in
            Button("粘贴为文本", action: choice.pasteAsText)
            Button("附加为文件", action: choice.attachAsFile)
            Button(String(localized: "Cancel"), role: .cancel) {}
        }
        .modifier(AIApprovalDialogModifier(sessionID: vm.sessionId,
                                           hostReady: isChatViewVisible && !vm.isLoadingSession && !titleIsVisuallyLocked))
        .modifier(RemoteServerAIDraftPresentationModifier())
        .modifier(RemoteDiskAIDraftPresentationModifier())
        // [T-ios-json-open-provider-import-prompt] Shared/opened Provider-export
        // JSON: let the user choose import-as-provider vs add-as-attachment.
        // Extracted into a single modifier so the body's type-check stays cheap.
        .modifier(ProviderImportPromptModifier(
            pending: $pendingProviderImport,
            result: $providerImportResult,
            onImport: importSharedProvider,
            onAttach: { item in _ = attachPendingShare(item.receipt) },
            onCancel: { item in
                if canReceiveIncomingShares { shareCoordinator.acknowledge(item.receipt) }
            },
            onDismiss: injectPendingShareIfNeeded
        ))
        .overlay(alignment: .top) {
            if let msg = forcePullToast {
                Text(msg)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.accentColor, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3), value: forcePullToast)
        // [T-browser-download-ux-v2] Downloads panel opened from the floating
        // download button (mounted next to the scroll buttons, see
        // downloadFloatingButton). Completed rows preview/share the file;
        // "Show in Files" locates it in the session workspace.
        .sheet(isPresented: $showDownloadsPanel) {
            BrowserDownloadPanelSheet(sessionId: vm.sessionId ?? "", onLocate: { filename in
                showDownloadsPanel = false
                locateDownloadTarget = DownloadLocateTarget(filename: filename)
            })
        }
        .sheet(item: $locateDownloadTarget) { target in
            if let sid = vm.sessionId {
                NavigationStack {
                    FileBrowserView(
                        rootPath: AIChatViewModel.zeWorkspacePersistentDir(for: sid),
                        rootLabel: "/var/ze/workspace",
                        highlightFileName: target.filename
                    )
                }
            }
        }
        .alert("Enhanced Cache", isPresented: $showEnhancedCacheAlert) {
            Button("Enable") {
                UserDefaults.standard.set(true, forKey: "enhancedCacheConfirmed")
                cached.vm.enhancedCacheEnabled = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enhanced cache extends the cache TTL from 5 minutes to 1 hour. Cache writes cost more (2x vs 1.25x base price), but cache reads remain cheap (0.1x). Recommended for long coding sessions where request gaps may exceed 5 minutes.")
        }
        .alert(String(localized: "Context Near Capacity"), isPresented: Binding(get: { vm.showCompactBeforeSendPrompt }, set: { vm.showCompactBeforeSendPrompt = $0 })) {
            Button(String(localized: "Compact & Send")) {
                vm.compactAndSend()
            }
            // [T-chat-auto-compact-opt-in] One-tap opt-in: compact now AND
            // remember (globally, UserDefaults "autoCompactOnThreshold") to
            // auto-compact without prompting whenever the threshold fires in
            // future conversations.
            Button(String(localized: "Compact & Enable Auto-Compact")) {
                vm.autoCompactEnabled = true
                vm.compactAndSend()
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(String(localized: "Conversation context is nearly full. Compact the history to free up space before sending. Enabling auto-compact will do this automatically from now on."))
        }
        .alert(String(localized: "Context Full"), isPresented: Binding(get: { vm.showContextExhaustedPrompt }, set: { vm.showContextExhaustedPrompt = $0 })) {
            Button(String(localized: "New Session")) {
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(String(localized: "Clear Chat"), role: .destructive) {
                vm.showContextExhaustedPrompt = false
                vm.cancelCompactBeforeSend()
                vm.clearChat()
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                vm.cancelCompactBeforeSend()
            }
        } message: {
            Text(String(localized: "The conversation context has reached its limit. Start a new session or clear the chat to continue."))
        }
        // [T-new-chat-menu-entry] Streaming guard for the "…" menu's New Chat:
        // confirm → stop the running task, then create; cancel → stay put.
        .alert(String(localized: "Task Running"), isPresented: $showNewChatStopConfirm) {
            Button(String(localized: "Stop & New Chat"), role: .destructive) {
                vm.cancel()
                NotificationCenter.default.post(name: .newChatRequested, object: nil)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "A task is running in this chat. Starting a new chat will stop it."))
        }
        .alert(String(localized: "Clear Chat"), isPresented: $showClearChatConfirm) {
            Button(String(localized: "Clear"), role: .destructive) { vm.clearChat() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "All messages in this session will be permanently deleted."))
        }
        // Bridge VM's slash-command "/clear" request into the local @State that
        // drives the confirmation alert above, so the menu and slash-command
        // entry points share one alert instance.
        .onChange(of: vm.clearChatConfirmRequested) { requested in
            if requested {
                showClearChatConfirm = true
                vm.clearChatConfirmRequested = false
            }
        }
        .alert(String(localized: "Compact Above"), isPresented: Binding(
            get: { compactConfirmMessageId != nil },
            set: { if !$0 { compactConfirmMessageId = nil } }
        )) {
            Button(String(localized: "Compact"), role: .destructive) {
                if let id = compactConfirmMessageId {
                    Task { await vm.compactBefore(id) }
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Messages above this point will be compacted into a summary. This cannot be undone."))
        }
        .offloadPermissionDialog()
        .environment(\.openZeURL, ZeURLAction { url in
            handleZeURLTap(url)
        })
        .environment(\.openImageGallery, OpenImageGalleryAction { presentation in
            imageGallery = presentation
        })
        .fullScreenCover(item: $previewImageFile) { fileURL in
            ZeImageFilePreviewView(fileURL: fileURL)
        }
        .alert(
            String(localized: "File Not Found"),
            isPresented: Binding(
                get: { missingZeFileName != nil },
                set: { if !$0 { missingZeFileName = nil } }
            ),
            presenting: missingZeFileName
        ) { _ in
            Button(String(localized: "OK"), role: .cancel) { missingZeFileName = nil }
        } message: { name in
            Text(String(localized: "\(name) is unavailable. It may have been deleted or not yet synced from iCloud."))
        }
        )
    }

    private var chatImagePresentation: AnyView {
        AnyView(
        chatPresentations
        .fullScreenCover(item: $imageGallery) { presentation in
            MessageImageGallery(items: presentation.items, startIndex: presentation.startIndex)
        }
        .onReceive(NotificationCenter.default.publisher(for: MarkdownImageTapRouter.tappedNotification)) { note in
            handleMarkdownImageTap(note)
        }
        .onReceive(NotificationCenter.default.publisher(for: SimpleTranscriptMediaRouter.notification)) { note in
            guard transcriptDisplayMode == .simple, let message = note.object as? ChatMessage,
                  vm.messages.contains(where: { $0 === message }),
                  let payload = note.userInfo?["payload"] as? SimpleTranscriptMediaRouter.Payload else { return }
            switch payload {
            case .gallery(let presentation): imageGallery = presentation
            case .file(let url):
                if url.isFileURL { presentChatFile(url, resolved: FileManager.default.isReadableFile(atPath: url.path) ? url : nil) }
                else { _ = handleZeURLTap(url) }
            case .link(let url):
                if ["ze", "http", "https"].contains(url.scheme ?? "") { _ = handleZeURLTap(url) }
                else { UIApplication.shared.open(url) }
            }
        }
        .modifier(DismissImmersiveCoversListener(onDismiss: dismissAllOwnedImmersiveCovers))
        .onReceive(vm.requestComposerFocusSignal) {
            // VM fires this after filling the composer programmatically
            // (e.g. /skill tap) so the keyboard pops up immediately and
            // the user can keep typing without an extra tap on the field.
            guard !vm.chatSearch.isActive else { return }
            inputFocused = true
        }
        .modifier(ChatInputAppendListener(vm: vm, inputFocused: $inputFocused))
        .modifier(RerunFromToolBlockListener(vm: vm))
        .fullScreenCover(item: $previewVideoFile) { fileURL in
            ZeVideoFullscreenPlayer(fileURL: fileURL)
        }
        )
    }

    private var chatFilePresentation: AnyView {
        AnyView(
        chatImagePresentation
        .sheet(item: $previewAudioFile) { fileURL in
            ZeAudioPreviewView(fileURL: fileURL)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        }
        .sheet(item: $previewTextFile) { fileURL in
            ZeTextPreviewView(fileURL: fileURL)
        }
        .sheet(item: $previewMarkdownFile) { fileURL in
            ZeMarkdownPreviewView(fileURL: fileURL)
        }
        .sheet(item: $previewDocumentFile) { fileURL in
            ZeDocumentPreviewView(fileURL: fileURL)
        }
        .sheet(item: $shareFile) { fileURL in
            ZeShareSheet(url: fileURL)
        }
        )
    }

    private var chatBrowserPresentation: AnyView {
        AnyView(
        chatFilePresentation
        .sheet(item: $safariURL) { url in
            ZeLinkPreviewView(url: url, browserPool: vm.browserTabPool, onExpand: { _ in
                fullBrowserIsLocal = false
                let targetURL = url
                safariURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        // Auto-present the in-app preview when a shell tool's stdout emits
        // an OSC ZeOpenURL marker (via /usr/local/bin/ze-open).
        //
        // Dispatch by scheme:
        //  - http/https/about: in-chat WKWebView preview. ToolLiveSheet
        //    observes the same broker and takes priority for web URLs when
        //    it is on top (broker.toolSheetVisible).
        //  - ze://...: chat-resource file preview (image/markdown/html/
        //    pdf/...). Routed through handleZeURLTap which already
        //    picks the right sheet by extension. Always dispatched here
        //    because ToolLiveSheet cannot host fullscreen file previews.
        //
        // `.dropFirst()` skips the current value that `@Published` delivers
        // to new subscribers on first attach — without it, a chat view
        // created after a previous OSC capture would re-present a stale URL.
        .onReceive(ZeOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            if ZeOpenURLBroker.isWebScheme(url.scheme) {
                // Skip when a topmost host wants to present the web preview
                // itself: ToolLiveSheet (`toolSheetVisible`) or the
                // full-screen iSH terminal (`terminalVisible`). Otherwise
                // our sheet fights their presentation and the terminal's
                // fullScreenCover gets dismissed mid-animation.
                guard !ZeOpenURLBroker.shared.toolSheetVisible,
                      !ZeOpenURLBroker.shared.terminalVisible else { return }
                withAnimation { safariURL = url }
            } else {
                _ = handleZeURLTap(url)
            }
            ZeOpenURLBroker.shared.consume()
        }
        .sheet(item: $previewHTMLFile) { fileURL in
            ZeHTMLPreviewView(fileURL: fileURL, onExpand: { _ in
                fullBrowserIsLocal = true
                let targetURL = fileURL
                previewHTMLFile = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    fullBrowserURL = targetURL
                }
            })
        }
        .fullScreenCover(item: $fullBrowserURL) { url in
            let wasLocal = fullBrowserIsLocal
            ZeSafariView(url: url, localFile: wasLocal, onCollapse: {
                fullBrowserURL = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if wasLocal {
                        previewHTMLFile = url
                    } else {
                        safariURL = url
                    }
                }
            })
        }
        .sheet(isPresented: $showFileBrowser) {
            NavigationStack {
                let base = RootfsManager.shared.dataPath
                FileBrowserView(rootPath: base, initialPath: base.appendingPathComponent("var/ze"), rootLabel: "/")
            }
        }
        .onReceive(vm.browserTabPool.$pendingTakeoverRequest) { request in
            // An agent-initiated handover must come to the foreground even if
            // the user was not looking at the browser. Reuse the same
            // showBrowserSheet state that the "…" menu's browser entry uses.
            // When ToolLiveSheet is on top it owns the secondary-sheet slot and
            // presents the browser itself.
            if request != nil, !ZeOpenURLBroker.shared.toolSheetVisible {
                showBrowserSheet = true
            }
        }
        .sheet(isPresented: $showBrowserSheet) {
            // Control is owned by the pool's BrowserControlState; the sheet
            // observes it directly (takeover no longer pauses the whole loop).
            BrowserSheetView(pool: vm.browserTabPool)
        }
        )
    }

    private var chatSessionPresentation: AnyView {
        AnyView(
        chatBrowserPresentation
        .modifier(ChatSoulSettingsPresentation(isPresented: $showSoulSettings))
        .sheet(isPresented: $showModelPicker) {
            NavigationStack {
                SessionModelPicker(sessionId: vm.sessionId) {
                    await vm.ensureSessionReturningId()
                }
            }
            .presentationDetents([.large])
        }
        .sheet(isPresented: $showTokenUsage) {
            TokenUsageSheet(vm: cached.vm)
                .presentationDetents([.fraction(0.8), .large])
        }
        .sheet(item: $screenshotPreview) { preview in
            ChatScreenshotPreviewSheet(image: preview.image)
        }
        .sheet(isPresented: $showSessionShare) {
            SessionShareSheet(
                messages: vm.messages,
                header: sessionExportHeader,
                adaptiveWidth: maxContentWidth ?? 393,
                vm: vm,
                initialMessageId: selectedShareMessageId
            )
        }
        .sheet(isPresented: $showSessionSkills) {
            // Pass the real id (nil for a draft) plus an ensure-session closure
            // so a pre-first-message toggle binds its override to the session
            // the chat will actually persist under, instead of the "" phantom
            // key (T-ios-session-skill-override-init-timing).
            SessionSkillsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        .sheet(isPresented: $showSessionMCPs) {
            SessionMCPsView(sessionId: vm.sessionId) {
                await vm.ensureSessionReturningId()
            }
        }
        .sheet(isPresented: $showSessionMemory) {
            SessionMemoryView(vm: cached.vm)
        }
        )
    }

    private var chatCapturePresentation: AnyView {
        AnyView(
        chatSessionPresentation
        .sheet(isPresented: $showMoveToSheet) {
            MoveToSessionSheet(currentSessionId: vm.sessionId) { targetId in
                // Stash current input into ViewModelCache
                ViewModelCache.pendingTransfer = .init(
                    inputText: vm.inputText,
                    attachments: vm.attachments
                )
                // Clear current VM input
                vm.inputText = ""
                vm.attachments.removeAll()
                // Dismiss keyboard first so it doesn't linger during transition
                inputFocused = false
                // Post navigation after sheet dismiss animation completes
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    NotificationCenter.default.post(
                        name: .moveInputToSession,
                        object: nil,
                        userInfo: ["targetId": targetId]
                    )
                }
            }
        }
        .fullScreenCover(isPresented: $showTerminal) {
            terminalInitCommand = nil
        } content: {
            NavigationStack {
                ISHTerminalView(sessionId: vm.sessionId, showCloseButton: true, initCommand: terminalInitCommand)
                    .onAppear {
                        if let sid = vm.sessionId {
                            zeLogger.info("🔍MOUNT Terminal onAppear — re-mounting ze for session \(sid)")
                            vm.mountZe(for: sid)
                        } else {
                            zeLogger.info("🔍MOUNT Terminal onAppear — no sessionId, skipping mount")
                        }
                    }
            }
        }
        .fullScreenCover(isPresented: $showCamera, onDismiss: {
            zeLogger.info("[QuickAction] fullScreenCover(camera) onDismiss showCamera=\(showCamera)")
        }) {
            // AnyView erases the camera sheet's view tree from the
            // outer body's generic chain. Without it, AIChatView.body's
            // mangled type pushes Swift's runtime type decoder past its
            // recursion limit on cold launch via the share/quick-action
            // path — SIGSEGV in __swift_instantiateConcreteTypeFromMangledNameV2
            // with `attachmentMenuButton.getter` at the stack top (a
            // bystander; whichever leaf the decoder reached when the
            // stack ran out gets named). Same class of crash as the
            // 2026-04-17 `inputBar.getter` blow-up — the
            // `.observingQuickActions(modifier:)` modifier added by
            // T-quick-action-workflow tipped a chain that was already
            // sitting at the threshold. AnyView here is the minimal,
            // surgical cut: it sinks the largest closure in this
            // modifier (CameraPicker + .ignoresSafeArea + .onAppear)
            // into an erased subtree so the outer body type stays
            // demangle-able. Keep until the body is structurally split
            // into separate View structs (v1.10 follow-up).
            AnyView(
                CameraPicker { image in
                    zeLogger.info("[QuickAction] CameraPicker onCapture size=\(Int(image.size.width))x\(Int(image.size.height))")
                    vm.addImageAttachment(image)
                }
                .ignoresSafeArea()
                .onAppear {
                    zeLogger.info("[QuickAction] fullScreenCover(camera) content onAppear — notifying workflow")
                    QuickActionWorkflow.shared.markCoverPresented()
                }
            )
        }
        )
    }

    private var chatMediaPresentation: AnyView {
        AnyView(
        chatCapturePresentation
        .photosPicker(isPresented: $showPhotoPicker, selection: $selectedPhotoItems,
                      maxSelectionCount: 50, matching: .any(of: [.images, .videos]))
        .onChange(of: selectedPhotoItems) { items in
            guard !items.isEmpty else { return }
            // [T-ios-photo-pick-placeholder] 1) Insert a loading placeholder chip
            // for every picked item RIGHT NOW (one main-actor batch update), so the
            // user immediately sees how many they picked instead of watching photos
            // trickle in one-by-one. 2) Load all of them CONCURRENTLY via a
            // TaskGroup. 3) Resolve each placeholder in place as its bytes arrive
            // (success → real thumbnail, failure → error chip). The send button is
            // gated on `hasLoadingAttachments` until every item settles.
            let kinds = items.map { item -> InputAttachment.Kind in
                item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) ? .video : .image
            }
            let placeholderIDs = vm.addLoadingPlaceholders(kinds: kinds)

            // Snapshot per-item metadata synchronously (PHAsset fetch + UTI) so the
            // concurrent loaders don't touch SwiftUI state or PhotosUI mid-flight.
            struct PickJob { let id: UUID; let item: PhotosPickerItem; let isVideo: Bool; let ext: String?; let date: Date? }
            let jobs: [PickJob] = zip(placeholderIDs, items).map { pid, item in
                let isVideo = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) })
                var assetDate: Date?
                if let aid = item.itemIdentifier,
                   let asset = PHAsset.fetchAssets(withLocalIdentifiers: [aid], options: nil).firstObject {
                    assetDate = asset.creationDate
                }
                let ext = item.supportedContentTypes
                    .first(where: { $0.conforms(to: .image) })?
                    .preferredFilenameExtension
                return PickJob(id: pid, item: item, isVideo: isVideo, ext: ext, date: assetDate)
            }
            selectedPhotoItems = []

            Task {
                await withTaskGroup(of: Void.self) { group in
                    for job in jobs {
                        group.addTask {
                            if job.isVideo {
                                if let videoURL = try? await job.item.loadTransferable(type: VideoFileTransferable.self) {
                                    await MainActor.run {
                                        vm.finalizeVideoPlaceholder(id: job.id, from: videoURL.url, originalDate: job.date)
                                    }
                                } else {
                                    await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                                }
                            } else if let data = try? await job.item.loadTransferable(type: Data.self) {
                                // Preserve original encoded bytes (PNG transparency,
                                // HEIC, animated GIFs, EXIF) — written verbatim.
                                await MainActor.run {
                                    vm.finalizeImagePlaceholder(id: job.id, data: data, fileExtension: job.ext, originalDate: job.date)
                                }
                            } else {
                                await MainActor.run { vm.markPlaceholderFailed(id: job.id) }
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showRemoteDiskPicker) {
            RemoteDiskPickerView { url in
                try vm.addRemoteDiskAttachment(from: url)
                showRemoteDiskPicker = false
            }
        }
        .sheet(isPresented: $showDocumentPicker) {
            ChatAttachmentDocumentPicker { urls in
                zeLogger.info("[DocumentPicker] chat selected count=\(urls.count)")
                for url in urls {
                    vm.addFileAttachment(from: url)
                }
                // Keep the security-scoped URL alive until the file copy has
                // completed, then remove the SwiftUI sheet.
                showDocumentPicker = false
            } onCancel: {
                showDocumentPicker = false
            }
        }
        )
    }

    private var chatLifecycle: AnyView {
        AnyView(
        chatMediaPresentation
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            soulName = SoulStore.cachedMetadata.displayName
        }
        .onAppear {
            // Refresh after returning from Soul Settings, including changes
            // made while this page was not observing notifications.
            soulName = SoulStore.cachedMetadata.displayName
            let sinceInit = (CFAbsoluteTimeGetCurrent() - AIChatViewModel.onAppearTimestamp) * 1000
            zeLogger.info("[SessionLoad] onAppear T+\(String(format: "%.0f", sinceInit))ms isNew=\(cached.isNew) msgs=\(vm.messages.count)")
            // [T-inputbar-stale-across-reentry] Re-arm the leading-edge seed on
            // EVERY appear. AIChatView is keyed `.id(sessionId)` in ContentView,
            // so re-entering the SAME session reuses the same SwiftUI identity
            // and its @State survives — `inputBarHeight` keeps whatever (possibly
            // wrong) value it last held, and because `didSeedInputBarHeight` is
            // still true the synchronous seed never re-fires. If the composer's
            // geometry doesn't change on re-entry, onGeometryChange emits no new
            // callback either, so nothing ever reconciles it: a too-tall height
            // survives indefinitely across re-renders. Clearing the flag makes
            // the next (guaranteed) geometry callback re-seed authoritatively.
            didSeedInputBarHeight = false
            inputBarHeightDebounce?.cancel()
            inputBarHeightDebounce = nil
            AppLogger(category: "InputBarLayout").info("inputBarHeight re-arm seed on appear (was \(inputBarHeight))")
            vm.sessionId = sessionId
            vm.draftId = draftId
            vm.remoteDeviceId = remoteDeviceId
            vm.initialGroupId = initialGroupId
            refreshAutoCompactWarning()
            // Snapshot total session count once so the New-Chat onboarding
            // grid only appears for first-time users (no prior sessions).
            // [T-ios-session-coldload-listsessions-block] Use the bare
            // COUNT(*) query, NOT listSessions().count — the latter ran 4
            // un-indexable parts_json LIKE subqueries per session (~0.5s cold
            // on a 100k-message DB) and, on the serialized ChatStore actor,
            // head-of-line-blocked the loadSession() dispatched below, which
            // was the reported ~3s cold-open stall. The comment used to claim
            // "single SQLite COUNT" — now the code actually does one.
            if totalSessionCount == nil {
                Task.detached(priority: .utility) {
                    let count = await ChatStore.shared.sessionCount()
                    await MainActor.run { totalSessionCount = count }
                }
            }
            if let sessionId { AIChatViewModel.activeSessionId = sessionId }
            vm.ensureKernelBooted()
            if let sessionId {
                if cached.isNew || (vm.messages.isEmpty && !vm.isLoadingSession) {
                    // Load session if: (a) VM is freshly created, or (b) cache hit but messages
                    // are empty — this can happen on iOS 16 where NavigationStack may recreate
                    // @StateObject unexpectedly, causing isNew=false but an empty VM.
                    zeLogger.info("🔄SESSION AIChatView.onAppear loading session \(sessionId) isNew=\(cached.isNew) msgs=\(vm.messages.count)")
                    // [T-ios-session-coldload-listsessions-block] .userInitiated
                    // so the actual session-open work wins the serialized
                    // ChatStore actor queue over background sidebar-refresh
                    // listSessions() scans that would otherwise starve it.
                    Task(priority: .userInitiated) {
                        // Phase A: auto-repair any sortOrder / legacy marker anomalies
                        // before loading. Cheap no-op if the session is healthy.
                        _ = await ChatStore.shared.repairSessionIfNeeded(sessionId: sessionId)
                        await vm.loadSession()
                    }
                } else if vm.messages.isEmpty && vm.isLoadingSession {
                    // iOS 16 edge case: a previous view instance started loadSession()
                    // but this view appeared before it completed. Wait for it to finish,
                    // then reload if messages are still empty (objectWillChange may have
                    // fired between old and new CachedViewModel subscriptions).
                    zeLogger.info("🔄SESSION AIChatView.onAppear WAITING for in-flight load session=\(sessionId)")
                    Task {
                        // Wait for the in-flight load to complete (poll at short intervals)
                        for _ in 0..<20 {
                            try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
                            if !vm.isLoadingSession { break }
                        }
                        // If messages are still empty after the load completed, retry
                        if vm.messages.isEmpty && !vm.isLoadingSession {
                            zeLogger.warning("🔄SESSION AIChatView.onAppear RETRY load — messages still empty after in-flight load for \(sessionId)")
                            await vm.loadSession()
                        }
                    }
                } else {
                    let reuseStart = CFAbsoluteTimeGetCurrent()
                    zeLogger.info("🔄SESSION AIChatView.onAppear REUSING cached vm for \(sessionId) isProcessing=\(vm.isProcessing) msgs=\(vm.messages.count)")
                    // Remount ze for this session (in case another session took over)
                    vm.mountZe(for: sessionId)
                    // While the user was off this view, an iCloud / LAN
                    // sync may have landed new messages (or applied a
                    // tombstone). reloadMessagesFromDB internally compares
                    // SQLite count + max(sort_order) + (id, sort_order)
                    // hash against the VM's last-known baseline and only
                    // re-renders on diff. Skip when isProcessing — the
                    // active stream owns messages right now and a reload
                    // would clobber the in-flight assistant turn.
                    if !vm.isProcessing && !vm.isCompacting {
                        Task { @MainActor in await vm.reloadMessagesFromDB(reason: "AIChatView.onAppear-reuse") }
                    }
                    vm.consumeDeferredSnapshotIfNeeded()
                    let mountElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    // Cached VM already has messages — trigger scroll-to-bottom
                    // since isLoadingSession won't transition and its onChange won't fire.
                    if !vm.messages.isEmpty {
                        vm.forceScrollToBottom.send()
                    }
                    let totalElapsed = (CFAbsoluteTimeGetCurrent() - reuseStart) * 1000
                    zeLogger.info("[SessionLoad] \(sessionId) — REUSE: \(String(format: "%.1f", totalElapsed))ms [mount: \(String(format: "%.1f", mountElapsed)) | msgs: \(vm.messages.count)]")
                }
            } else {
                zeLogger.info("🔄SESSION AIChatView.onAppear nil sessionId — draft mode")
                // Draft session — auto-focus input for immediate typing
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    // Keep the first keyboard show inside the cold-start measurement.
                    guard !ProcessInfo.processInfo.arguments.contains("--keyboard-hang-cold-start") else { return }
                    guard !hasOverlayPresented, isChatViewVisible, !vm.chatSearch.isActive else { return }
                    inputFocused = true
                }
            }
            injectPendingTransferIfNeeded()
            isChatViewVisible = true
            injectPendingShareIfNeeded()
            refreshTitlePillSession()
            // Notify workflow that THIS view is mounted + visible. If
            // the workflow is waiting for our session id, it will
            // transition to chatReady — our state observer below picks
            // that up and flips `showCamera`. Transient draft views
            // (sessionId=nil) won't match the workflow's target and
            // are correctly skipped.
            tryMarkWorkflowChatReady(reason: "onAppear")
        }
        .observingQuickActions(modifier: quickActionObserver)
        .onChange(of: vm.sessionId) { _ in
            pendingTextPaste = nil
            refreshTitlePillSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ZeChatVoiceLayoutVerification"))) { note in
            #if DEBUG
            guard ProcessInfo.processInfo.arguments.contains("--verify-conversation-chat"),
                  note.userInfo?["sessionId"] as? String == vm.sessionId else { return }
            switch note.userInfo?["action"] as? String {
            case "start":
                verificationVoiceProvider = ProviderInstance(label: "WorkBuddy", providerType: .workBuddy, credentialType: .apiKey)
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                voiceCallPresentation.coordinator.start()
            case "stop": endVoiceCall()
            case "expand", "collapse":
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                    voiceCallExpanded = note.userInfo?["action"] as? String == "expand"
                }
            default: break
            }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionDidUpdate)) { note in
            guard let sid = vm.sessionId,
                  let updatedId = note.object as? String,
                  updatedId == sid else { return }
            refreshTitlePillSession()
        }
        .onChange(of: shareCoordinator.pending.map(\.id)) { _ in
            injectPendingShareIfNeeded()
        }
        .onChange(of: canReceiveIncomingShares) { canReceive in
            if canReceive {
                promptedShareIDs.removeAll()
                injectPendingShareIfNeeded()
            } else {
                pendingProviderImport = nil
            }
        }
        .onChange(of: providerImportResult) { result in
            if result == nil { injectPendingShareIfNeeded() }
        }
        .onDisappear {
            pendingTextPaste = nil
            endVoiceCall()
            composerChromeTransition.task?.cancel()
            composerChromeTransition.task = nil
            composerChromeTransition.active = false
            composerChromeTransition.waitsForKeyboard = false
            composerChromeTransition.latestFrameHeight = 0
            isChatViewVisible = false
            if speechManager.state == .recording {
                speechManager.stopRecording()
            }
            // [T-inputbar-keyboard-leaks-to-home] Cut the ONLY channel by which
            // chat composer geometry can reach the HOME screen.
            //
            // `inputBarHeight` is per-view @State and only feeds the message
            // list's bottom inset — it cannot touch home. What CAN is a stranded
            // first responder: leaving the chat while the composer (or the voice
            // transcript editor) still holds focus leaves the keyboard's inset
            // reserved on the WINDOW, and SwiftUI's automatic keyboard avoidance
            // applies that window-wide. The home screen's 新建/搜索 FAB row is a
            // `.safeAreaInset(edge: .bottom)` (ContentView 1213/1326) with no
            // `.ignoresSafeArea(.keyboard)` opt-out, so it reads that inflated
            // bottom safe area and floats upward — the reported symptom. Same
            // failure class as the offscreen-WebView phantom keyboard (8232308a)
            // and the voice-editor stranded responder (4c530bf4); this closes the
            // remaining door, the chat→home transition itself.
            //
            // Blanket-disabling keyboard avoidance on the home FAB row would be
            // the wrong fix — its inline search field legitimately needs to rise
            // with the keyboard. Releasing the responder at the source is correct
            // and is a no-op when nothing is focused.
            inputFocused = false
            let keyWindow = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: \.isKeyWindow)
            if let keyWindow, keyWindow.endEditing(true) {
                AppLogger(category: "InputBarLayout").info("chat onDisappear — released a lingering first responder (would have left a phantom keyboard inset on the window)")
            }
            // Capsule auto-shows whenever audio is loaded — no manual activation needed.
            zeLogger.info("🔑DRAFT AIChatView.onDisappear vm=\(vm.vmInstanceId) sessionId=\(sessionId ?? "nil") draftId=\(draftId ?? "nil") vm.sessionId=\(vm.sessionId ?? "nil") vm.isProcessing=\(vm.isProcessing)")
        }
        // [T-voice-bg-fg-gap] Structural immunity: while the voice panel is up
        // and the transcript editor is NOT open, there is no legitimate keyboard
        // in this subtree — so ignore the keyboard safe-area entirely in that
        // state. Device log 2026-07-17 12:12 showed the panel shifting from
        // y=686…778 to y=638…730 (exactly 48pt, the keyboard-accessory height)
        // during the didEnterBackground layout pass: iOS re-asserted a keyboard
        // inset while snapshotting, the app suspended before the matching hide
        // was processed, and no keyboard event fires on foreground return — the
        // zombie inset persisted and the panel floated (the reported bottom
        // gap). Ignoring the keyboard edge in this state makes ANY such stale
        // inset harmless; edit mode (edges: []) keeps normal avoidance so the
        // panel still lifts above the keyboard while editing, and text mode is
        // untouched.
        .ignoresSafeArea(
            .keyboard,
            edges: (voiceInputActive && !voiceVM.isEditingTranscript) ? .bottom : []
        )
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                // [T-voice-inputbar-fg-stale-debounce] iOS changes safe area
                // insets while backgrounded, causing onGeometryChange to fire
                // with shifted geometry. That measurement spawns a debounce
                // Task carrying stale height. Cancel it so the stale value
                // never lands. The post-foreground onGeometryChange re-fires
                // with the correct geometry and enters a fresh debounce.
                // NOTE: do NOT reset didSeedInputBarHeight here. The seed path
                // is synchronous (no debounce) so it would capture a mid-
                // animation frame if the panel is expanding/collapsing when the
                // app returns to foreground — the debounce path is the correct
                // one for an already-visible view.
                inputBarHeightDebounce?.cancel()
                inputBarHeightDebounce = nil
                // [T-voice-bg-fg-gap] Foreground reseal: if we return to a
                // voice-mode-not-editing state, no responder should be armed.
                // Releasing here is a no-op when nothing is focused and clears
                // any responder UIKit resurrected during the background pass.
                if voiceInputActive && !voiceVM.isEditingTranscript {
                    let keyWindow = UIApplication.shared.connectedScenes
                        .compactMap { $0 as? UIWindowScene }
                        .flatMap(\.windows)
                        .first(where: \.isKeyWindow)
                    if let keyWindow, keyWindow.endEditing(true) {
                        AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene active — released a resurrected responder (voice mode, not editing)")
                    }
                }
            }
            if phase != .active, voiceInputActive, !voiceVM.isEditingTranscript {
                // [T-voice-bg-fg-gap] Complete any in-flight keyboard dismissal
                // BEFORE the snapshot/suspend layout pass — but ONLY in the
                // voice-mode-not-editing state, where no responder is ever
                // legitimate (text mode keeps its focused composer across app
                // switches; edit mode keeps its editor keyboard — resigning
                // those would be a visible regression). If the edit→send
                // teardown's dismiss animation is still running when the app
                // backgrounds, iOS can freeze the window mid-dismissal with a
                // partial keyboard inset that survives into the next foreground.
                // Synchronous resign + no-animation layout guarantees the window
                // geometry is final before UIKit snapshots it.
                let keyWindow = UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .flatMap(\.windows)
                    .first(where: \.isKeyWindow)
                if let keyWindow {
                    let hadResponder = keyWindow.endEditing(true)
                    UIView.performWithoutAnimation { keyWindow.layoutIfNeeded() }
                    AppLogger(category: "InputBarLayout").info("[voice-bgfg] scene \(phase == .inactive ? "inactive" : "background") — forced keyboard-dismiss completion (hadResponder=\(hadResponder)) voice=\(voiceInputActive) editing=\(voiceVM.isEditingTranscript)")
                }
            }
            if phase != .active, speechManager.state == .recording {
                speechManager.stopRecording()
            }
        }
        .onChange(of: vm.messages.count) { _ in
            refreshAutoCompactWarning()
        }
        .onChange(of: vm.isProcessing) { _ in
            refreshAutoCompactWarning()
        }
        .onChange(of: vm.isCompacting) { _ in
            refreshAutoCompactWarning()
        }
        .onChange(of: vm.autoCompactEnabled) { _ in
            refreshAutoCompactWarning()
        }
        .onChange(of: deepLink.showTerminal) { show in
            if show {
                terminalInitCommand = deepLink.terminalInitCommand
                showTerminal = true
                deepLink.showTerminal = false
                deepLink.terminalInitCommand = nil
            }
        }
        .onChange(of: vm.isProcessing) { processing in
            if !processing {
                // Reply reading is handled INCREMENTALLY during streaming (the
                // SSE loop splits into sentences/titles + tool announcements and
                // queues them as they arrive — see speakQueued/extractNewSentences).
                // No whole-reply speak here; that would double-read everything.
                // [T-keyboard-auto-pop default flip] Gate behind a Settings
                // toggle. Default ON — most users want the composer ready
                // for a follow-up immediately. `object(forKey:)` lets us
                // distinguish "never toggled" (nil → use new ON default)
                // from "explicitly set OFF" (NSNumber(false) → respect).
                // Existing length-based skip is still applied so very long
                // replies still don't trigger the auto-focus.
                let autoFocusEnabled = (UserDefaults.standard.object(forKey: "chat.autoFocusAfterReply") as? Bool) ?? true
                guard autoFocusEnabled, !vm.chatSearch.isActive else { return }
                if GCKeyboard.coalesced != nil {
                    inputFocused = true
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        guard !hasOverlayPresented, isChatViewVisible, !vm.chatSearch.isActive else { return }
                        guard !vm.isProcessing, vm.promptQueue.isEmpty else { return }
                        let lastAssistantLength = vm.messages.last.flatMap {
                            $0.role == .assistant ? $0.blocks.reduce(0) { $0 + $1.content.count } : nil
                        } ?? 0
                        if lastAssistantLength < 600 {
                            inputFocused = true
                        }
                    }
                }
            }
        }
        // [T-ios-retry-hide-when-processing] Inject the view model so deep
        // descendants (e.g. ToolCapsuleView's long-press menu) can react to
        // `vm.isProcessing` without threading the vm through every level.
        .environmentObject(vm)
        )
    }

    // MARK: - Home Screen Quick Actions

    /// Stable id this view represents in the navigation stack. For
    /// draft sessions (`__new__…`) this is the draftId; for opened
    /// sessions it's the real sessionId. `vm.sessionId` cannot be used
    /// because it stays nil for drafts until the first message is sent,
    /// which is too late for the workflow handoff.
    private var quickActionMatchId: String? { sessionId ?? draftId }

    private var quickActionObserver: QuickActionObserverModifier {
        QuickActionObserverModifier(
            sessionId: quickActionMatchId,
            isVisible: isChatViewVisible,
            onWaitingMatch: { tryMarkWorkflowChatReady(reason: "modifier-waiting") },
            onChatReady: { action in applyQuickAction(action) }
        )
    }

    /// Tell the workflow this view is alive + showing the right
    /// session, so it can promote `waitingForChatMount → chatReady`.
    /// Idempotent: workflow ignores the call unless its target id
    /// matches and the state is `waitingForChatMount`.
    private func tryMarkWorkflowChatReady(reason: String) {
        guard let sid = quickActionMatchId, isChatViewVisible else { return }
        if case .waitingForChatMount(_, let target) = QuickActionWorkflow.shared.state, target == sid {
            zeLogger.info("[QuickAction] tryMarkWorkflowChatReady reason=\(reason) sid=\(sid)")
            QuickActionWorkflow.shared.markChatReady(sessionId: sid)
        }
    }

    /// Apply a one-shot launch action delivered by the workflow's
    /// `chatReady` state. Flips the relevant @State so SwiftUI mounts
    /// the camera sheet / starts speech recognition.
    private func applyQuickAction(_ action: ChatLaunchAction) {
        zeLogger.info("[QuickAction] applyQuickAction action=\(String(describing: action)) showCamera=\(showCamera) hasOverlay=\(hasOverlayPresented) chatVisible=\(isChatViewVisible)")
        // Guard against late deliveries to a view that already
        // disappeared — workflow re-publishes chatReady on retry and
        // the modifier's onReceive can fire after our onDisappear set
        // isChatViewVisible=false. In that case let the workflow's
        // retry timer re-publish so the next live view picks it up.
        guard isChatViewVisible else {
            zeLogger.info("[QuickAction] applyQuickAction skipped — view not visible")
            return
        }
        switch action {
        case .startVoice:
            // Mirror the mic button's action: ask for speech +
            // microphone permission, then start recording. Drop
            // input-focus so the keyboard doesn't fight the speech
            // session for focus.
            Task { @MainActor in
                guard speechManager.state == .idle else { return }
                let granted = await speechManager.requestPermissions()
                guard granted else { return }
                inputFocused = false
                lastRecognizedLength = 0
                try? speechManager.startRecording()
                // [T-voice-input-mode-preference-ios] Mark the composition as
                // voice-assisted so the send doesn't flip the preference to
                // "text". (No preference write here — the quick action is its
                // own explicit intent, not a mic tap.)
                vm.voiceUsedInComposition = true
            }
            // No cover for voice — close the workflow loop immediately
            // so the retry timer doesn't fire and re-trigger the mic.
            QuickActionWorkflow.shared.markCoverPresented()
        case .openCamera:
            // Drop the keyboard so the system camera UI animates in
            // without fighting the input bar for the screen. The
            // workflow guarantees we're only invoked when the view is
            // visible + the cover binding is attached, so no runloop
            // hop is needed.
            inputFocused = false
            showCamera = true
            zeLogger.info("[QuickAction] openCamera — showCamera=true")
        }
    }

    // MARK: - Share Injection

    /// A shared/opened JSON file detected as a Provider export, pending the
    /// user's import-vs-attach choice. [T-ios-json-open-provider-import-prompt]
    struct PendingProviderImport: Identifiable {
        let receipt: PendingShareInbox.Receipt
        let json: String
        var id: UUID { receipt.id }
    }

    /// Checks the export header before reading and validating the full JSON.
    static func providerExportJSON(at url: URL) -> String? {
        guard url.pathExtension.lowercased() == "json",
              hasProviderExportHeader(at: url),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providerTypeRaw = dict["providerType"] as? String,
              ProviderType(rawValue: providerTypeRaw) != nil,
              dict["credentialType"] is String,
              dict["models"] is [Any] else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func hasProviderExportHeader(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var header = ProviderExportPrefix(handle: handle)
        do {
            try header.readThroughModels()
            return true
        } catch ProviderExportPrefix.ScanError.limitReached {
            return true
        } catch {
            return false
        }
    }

    private struct ProviderExportPrefix {
        enum ScanError: Error { case endOfFile, mismatch, limitReached }
        enum Field { case base64, flag, credential, string, arrayStart }

        private static let chunkSize = 4 * 1024
        private static let scanLimit = 256 * 1024
        private let handle: FileHandle
        private var bytes: [UInt8] = []
        private var offset = 0
        private var bytesRead = 0

        init(handle: FileHandle) { self.handle = handle }

        mutating func readThroughModels() throws {
            let fields: [(key: String, kind: Field, optional: Bool)] = [
                ("apiKey", .base64, true),
                ("appendV1Suffix", .flag, true),
                ("credentialType", .credential, false),
                ("customBaseURL", .string, true),
                ("customUserAgent", .string, true),
                ("label", .string, false),
                ("manualOAuthToken", .base64, true),
                ("models", .arrayStart, false),
            ]
            try take("{")
            for field in fields {
                guard try take("\"\(field.key)\"", optional: field.optional) else { continue }
                try take(":")
                switch field.kind {
                case .base64: try readString(base64: true)
                case .flag: try take("false")
                case .credential:
                    if try take(#""apiKey""#, optional: true) { break }
                    if try take(#""oauth""#, optional: true) { break }
                    try take(#""chatGPTWeb""#)
                case .string: try readString(base64: false)
                case .arrayStart: try take("["); return
                }
                try take(",")
            }
        }

        @discardableResult
        private mutating func take(_ token: String, optional: Bool = false) throws -> Bool {
            var whitespaceCount = 0
            while [0x20, 0x09, 0x0A, 0x0D].contains(try peekByte()) {
                offset += 1
                whitespaceCount += 1
                guard whitespaceCount <= 8 else { throw ScanError.mismatch }
            }
            for (ahead, byte) in token.utf8.enumerated() {
                if try peekByte(ahead: ahead) != byte {
                    if optional { return false }
                    throw ScanError.mismatch
                }
            }
            offset += token.utf8.count
            return true
        }

        private mutating func readString(base64: Bool) throws {
            try take("\"")
            while true {
                let byte = try nextByte()
                if byte == 0x22 { return }
                if byte == 0x5C {
                    let escape = try nextByte()
                    if base64 {
                        guard escape == 0x2F else { throw ScanError.mismatch }
                    } else if escape == 0x75 {
                        for _ in 0..<4 {
                            switch try nextByte() {
                            case 0x30...0x39, 0x41...0x46, 0x61...0x66: break
                            default: throw ScanError.mismatch
                            }
                        }
                    } else if !#""\/bfnrt"#.utf8.contains(escape) {
                        throw ScanError.mismatch
                    }
                } else if base64 {
                    switch byte {
                    case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F, 0x3D: break
                    default: throw ScanError.mismatch
                    }
                } else if byte < 0x20 {
                    throw ScanError.mismatch
                }
            }
        }

        private mutating func nextByte() throws -> UInt8 {
            let byte = try peekByte()
            offset += 1
            return byte
        }

        private mutating func peekByte(ahead: Int = 0) throws -> UInt8 {
            while offset + ahead >= bytes.count {
                guard bytesRead < Self.scanLimit else { throw ScanError.limitReached }
                let count = min(Self.chunkSize, Self.scanLimit - bytesRead)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { throw ScanError.endOfFile }
                bytesRead += chunk.count
                bytes.removeFirst(offset)
                offset = 0
                bytes.append(contentsOf: chunk)
            }
            return bytes[offset + ahead]
        }
    }

    private var canReceiveIncomingShares: Bool {
        receivesIncomingShares && isChatViewVisible && scenePhase == .active && !isReadOnly
            && !lockStore.appIsLocked && !lockStore.showPrivacyScreen && !titleIsVisuallyLocked
            && !hasOverlayPresented && !vm.isLoadingSession && isShareSessionReady
            && vm.editingMessageIndex == nil
    }

    private var isShareSessionReady: Bool {
        sessionId == nil || vm.hasCompletedInitialLoad
            || (!cached.isNew && vm.sessionId == sessionId && !vm.messages.isEmpty)
    }

    private func injectPendingShareIfNeeded() {
        guard canReceiveIncomingShares, pendingProviderImport == nil, providerImportResult == nil else { return }
        var appendedText = false
        receipts: for receipt in shareCoordinator.pending where !promptedShareIDs.contains(receipt.id) {
            switch receipt.share.kind {
            case .inlineText:
                if !vm.inputText.isEmpty { vm.inputText += "\n" }
                let text = receipt.share.value
                vm.inputText += text.hasPrefix("http://") || text.hasPrefix("https://") ? text + " " : text
                shareCoordinator.acknowledge(receipt)
                appendedText = true
                hasInjectedShareContent = true
            case .attachment:
                if let fileURL = receipt.fileURL, let json = Self.providerExportJSON(at: fileURL) {
                    promptedShareIDs.insert(receipt.id)
                    pendingProviderImport = PendingProviderImport(receipt: receipt, json: json)
                    break receipts
                }
                if !attachPendingShare(receipt) { promptedShareIDs.insert(receipt.id) }
            }
        }
        if appendedText, pendingProviderImport == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard canReceiveIncomingShares, !vm.chatSearch.isActive else { return }
                inputFocused = true
            }
        }
    }

    private func attachPendingShare(_ receipt: PendingShareInbox.Receipt) -> Bool {
        guard canReceiveIncomingShares, shareCoordinator.pending.contains(receipt), let fileURL = receipt.fileURL else { return false }
        guard vm.addFileAttachment(from: fileURL, isInboxFile: true) else {
            ShareFeedbackToast.show(String(localized: "Could not add the shared file. It is still in the inbox."))
            return false
        }
        shareCoordinator.acknowledge(receipt)
        hasInjectedShareContent = true
        return true
    }

    private func importSharedProvider(_ item: PendingProviderImport) {
        guard canReceiveIncomingShares, shareCoordinator.pending.contains(item.receipt) else { return }
        if let label = configStore.importInstanceJSON(item.json) {
            shareCoordinator.acknowledge(item.receipt)
            providerImportResult = String(localized: "Imported provider \"\(label)\".")
        } else {
            providerImportResult = String(localized: "Could not import this provider configuration.")
        }
    }

    // MARK: - Pending Transfer Injection

    private func injectPendingTransferIfNeeded() {
        guard let transfer = ViewModelCache.pendingTransfer else { return }
        ViewModelCache.pendingTransfer = nil
        zeLogger.info("[MoveTo] Injecting transfer: text='\(String(transfer.inputText.prefix(50)))' attachments=\(transfer.attachments.count) existing=\(vm.attachments.count)")
        // Clean up any stale unsent attachments on the target VM before injecting
        if !vm.attachments.isEmpty {
            zeLogger.info("[MoveTo] Clearing \(vm.attachments.count) stale attachments from target session")
            for a in vm.attachments { try? FileManager.default.removeItem(at: a.cacheURL) }
            vm.attachments.removeAll()
        }
        if !transfer.inputText.isEmpty {
            if !vm.inputText.isEmpty { vm.inputText += "\n" }
            vm.inputText += transfer.inputText
        }
        vm.attachments = transfer.attachments
        // Focus input after the view is fully settled and keyboard from
        // the source session has dismissed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard self.isChatViewVisible, !vm.chatSearch.isActive else { return }
            inputFocused = true
        }
    }

    // MARK: - Session Export

    /// Snapshot of the metadata the export header shows. Resolved here (not
    /// in the sheet) so the sheet itself only handles value types.
    @MainActor
    private var sessionExportHeader: SessionExportHeader {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        let resolved = display.resolvedDetail(for: vm.sessionId)
        let title = (titlePillSession?.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? soulName
        let date = vm.messages.first(where: { $0.role == .user })?.timestamp ?? Date()
        return SessionExportHeader(
            title: title,
            modelName: resolved?.modelName ?? display.displayName(for: vm.sessionId),
            providerName: resolved?.providerLabel,
            date: date,
            avatar: SoulAvatarStore.load(),
            avatarEmoji: SoulStore.cachedMetadata.emoji
        )
    }

    // MARK: - Continuous voice call

    private var activeCallProvider: ProviderInstance? {
        #if DEBUG
        if let verificationVoiceProvider { return verificationVoiceProvider }
        #endif
        return navigationProvider
    }

    private var canStartVoiceCall: Bool {
        !isReadOnly && !titleIsVisuallyLocked && vm.isReady && !vm.isProcessing && !vm.isLoadingSession
            && vm.editingMessageIndex == nil && navigationProvider != nil
    }

    private var voiceCallButton: some View {
        Button {
            if voiceCallPresentation.isActive {
                endVoiceCall()
            } else {
                startVoiceCall()
            }
        } label: {
            Image(systemName: voiceCallPresentation.isActive ? "phone.fill" : "phone")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(voiceCallPresentation.isActive ? Color.green : ChatColors.primaryText)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(ChatHeaderButtonStyle())
        .disabled(!voiceCallPresentation.isActive && !canStartVoiceCall)
        .accessibilityLabel(voiceCallPresentation.isActive ? "结束语音通话" : "开始语音通话")
        .accessibilityIdentifier("chat.voiceCall")
    }

    private func startVoiceCall() {
        guard canStartVoiceCall else { return }
        voiceVM.stopListening()
        if speechManager.state == .recording { speechManager.stopRecording() }
        voiceInputActive = false
        inputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                        to: nil, from: nil, for: nil)
        voiceCallExpanded = false
        let call = voiceCallPresentation.coordinator
        vm.bindVoiceCall(call)
        call.start()
    }

    private func endVoiceCall() {
        let call = voiceCallPresentation.coordinator
        call.end()
        vm.unbindVoiceCall(call)
    }

    // MARK: - Toolbar Trailing Menu

    private var trailingMenuTitle: String {
        guard !titleIsVisuallyLocked, !lockStore.appIsLocked, !lockStore.showPrivacyScreen else { return "" }
        guard let session = titlePillSession, session.id == vm.sessionId,
              let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return String(localized: "New Chat")
        }
        return title.components(separatedBy: .newlines).joined(separator: " ")
    }

    @ViewBuilder
    private var trailingMenu: some View {
        // [T-ios-navbar-uikit-menu] FINAL: UIKit-owned button+menu. The
        // SwiftUI route is exhausted — with .equatable() the toolbar host
        // provably stopped ALL ToolbarContent rebuilds (device log
        // 2026-07-18 01:33: toolbarHostEval=1 across an entire session)
        // and the open menu STILL refreshed on tool-render/streaming
        // passes: SwiftUI's toolbar bridge re-pushes bar items on host
        // updates unconditionally, independent of content diffing. Only a
        // persistent UIKit anchor (the UIButton instance survives SwiftUI
        // updates; the presented UIMenu hangs off it) is immune — user-
        // verified to stop the refresh on 2026-07-17. sizeThatFits reports
        // the intrinsic icon size so the system wraps it in the same round
        // glass as a plain toolbar icon (fixes the earlier capsule).
        ChatTrailingMenuButton(
            menuTitle: trailingMenuTitle,
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            isForcePulling: isForcePulling,
            iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: vm.memoryEnabled,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            fastModeEnabled: codexFastModeEnabled,
            autoCompactEnabled: cached.vm.autoCompactEnabled,
            onNewChat: { requestNewChatFromMenu() },
            // [T-chat-menu-compact-entry] Same effect as the /compact slash
            // command (AIChatViewModel+SlashCommands case "compact").
            onCompact: { vm.compactAll() },
            onClearChat: { showClearChatConfirm = true },
            onForceSync: { runForceSync() },
            onForcePull: { showForcePullConfirm = true },
            onOpenTerminal: { showTerminal = true },
            onOpenBrowser: { showBrowserSheet = true },
            onBrowseFiles: { showFileBrowser = true },
            onSkills: { showSessionSkills = true },
            onMCPs: { showSessionMCPs = true },
            onMemories: { showSessionMemory = true },
            setSpeakEnabled: { enabled in
                cached.vm.speakEnabled = enabled
                // Keep the persisted "Read replies" preference in lockstep.
                VoiceOutputPreferences.isEnabled = enabled
                if enabled {
                    // Explicit enable from the "…" menu → open expanded.
                    cached.vm.speechPlayerExpanded = true
                } else {
                    cached.vm.stopSpeech()
                }
            },
            setEnhancedCache: { newValue in
                if newValue && !UserDefaults.standard.bool(forKey: "enhancedCacheConfirmed") {
                    showEnhancedCacheAlert = true
                } else {
                    cached.vm.enhancedCacheEnabled = newValue
                }
            },
            // [T-codex-fast-mode] Persisted via @AppStorage; OpenAIProvider
            // reads the same key at request-build time, so the flip applies
            // to the very next Codex request.
            setFastMode: { enabled in codexFastModeEnabled = enabled },
            setAutoCompact: { enabled in cached.vm.autoCompactEnabled = enabled },
            onTokenUsage: { showTokenUsage = true },
            // [T-chat-search] Sits above Share Session in the menu.
            onSearchChat: { openChatSearch() },
            // [T-session-share] Opens the export / share configuration sheet.
            onShareSession: {
                selectedShareMessageId = nil
                showSessionShare = true
            }
        )
    }

    // MARK: - Chat search

    /// [T-chat-search] Bind the current transcript, then reveal the panel.
    /// Re-binding on every open keeps a long-running session searchable
    /// without subscribing the model to `$messages`.
    private func openChatSearch() {
        guard canPresentChatSearch, !vm.messages.isEmpty else { return }
        chatSearchModel.bind(viewModel: vm)
        chatSearchModel.activate(prefill: nil)
    }

    private func prepareInputForChatSearch() {
        inputFocused = false
        if vm.showSlashMenu { vm.dismissSlashMenu() }
        if vm.showMentionMenu { vm.dismissMentionMenu() }
        if speechManager.state == .recording { speechManager.stopRecording() }
        if voiceInputActive {
            voiceVM.reset(clearTranscript: false)
            voiceInputActive = false
        }
    }

    private func closeChatSearch() {
        if chatSearchModel.isActive { chatSearchModel.deactivate() }
    }

    // MARK: - New Chat (menu entry)

    /// [T-new-chat-menu-entry] "New Chat" from the "…" menu. Streaming sessions
    /// get a confirm first (stopping the task is destructive); idle sessions go
    /// straight to the shared `.newChatRequested` path, which replaces the
    /// current chat with a fresh draft. Drafts aren't persisted until the first
    /// message, so leaving an empty/draft session this way leaves no residue,
    /// and a double-tap just re-mints the draft instead of creating two rows.
    private func requestNewChatFromMenu() {
        if vm.isProcessing {
            showNewChatStopConfirm = true
        } else {
            NotificationCenter.default.post(name: .newChatRequested, object: nil)
        }
    }

    // MARK: - Force Sync / Pull

    private func runForceSync() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = String(localized: "Marking for upload…")
        Task {
            let n = await ChatStore.shared.forceSyncSession(sid)
            if #available(iOS 17.0, *) {
                await MainActor.run { SyncCore.shared.scheduleSend(delay: 0.5) }
            }
            await MainActor.run {
                isForcePulling = false
                forcePullToast = String(localized: "Marked \(n) records for sync. iCloud is uploading now.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }

    private func runForcePull() {
        guard let sid = vm.sessionId, !isForcePulling else { return }
        isForcePulling = true
        forcePullToast = String(localized: "Pulling from iCloud…")
        Task {
            let outcome = await ChatStore.shared.forcePullSession(sessionId: sid)
            // Inbound hydration runs asynchronously after applyPortables
            // hands batches off to MainActor.processInbound, so wait a
            // beat before reloading. Two reloads cover the case where
            // the first one lands mid-batch.
            try? await Task.sleep(nanoseconds: 800_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick1")
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await vm.reloadMessagesFromDB(reason: "forcePull-tick2")
            await MainActor.run {
                isForcePulling = false
                switch outcome {
                case .applied(let pulled, let deleted):
                    forcePullToast = String(localized: "Pulled \(pulled) records · removed \(deleted) local")
                case .cloudEmpty:
                    forcePullToast = String(localized: "iCloud has no records for this chat — local messages preserved")
                case .failed(let msg):
                    forcePullToast = String(localized: "Force Pull failed: \(msg) — local messages preserved")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    forcePullToast = nil
                }
            }
        }
    }

    // MARK: - Navigation Title + Model Selector

    private var chatHeaderSize: CGSize {
        let width = chatViewportWidth > 0 ? chatViewportWidth : UIScreen.main.bounds.width
        // The name sits BELOW the side controls, so it can use its own width.
        return CGSize(width: max(140, min(200, width - 120)),
                      height: SoulAppearancePreferences.headerAvatarSize(headerAvatarSize) + 28 + (headerActivityText == nil ? 0 : 18))
    }

    /// [T-keyboard-hang] Everything the root-hosted header badge displays.
    /// Unrelated chat-body state (composer height, keyboard visibility) must
    /// not re-root the badge or re-run its safe-area layout.
    private var chatNavigationHeaderKey: ChatNavigationHeaderKey {
        ChatNavigationHeaderKey(
            avatarSize: SoulAppearancePreferences.headerAvatarSize(headerAvatarSize),
            activityText: headerActivityText,
            soulName: soulName,
            providerIdentity: navigationProviderIconIdentity,
            titleLocked: titleIsVisuallyLocked,
            viewportWidth: chatViewportWidth,
            celebration: avatarCelebration,
            fallbackPulse: fallbackPulseOpacity,
            colorScheme: chatRenderColorScheme,
            scenePhase: scenePhase)
    }

    private var chatNavPrincipalContent: some View {
        titleView
            .frame(width: chatHeaderSize.width, height: chatHeaderSize.height, alignment: .top)
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            .background(ChatCallLayoutMarker(identifier: "chat.verify.title"))
    }

    /// [T-ios-navbar-toolbar-host] Everything the toolbar DISPLAYS (principal
    /// title + trailing menu), snapshotted as one Equatable key gating the
    /// whole ToolbarContent rebuild.
    private var chatToolbarKey: ChatToolbarKey {
        ChatToolbarKey(
            navTitle: navTitleKey,
            showsCompactNavigation: showsCompactToolbarNavigation,
            viewportWidth: chatViewportWidth,
            voiceCallActive: voiceCallPresentation.isActive,
            voiceCallAvailable: canStartVoiceCall,
            menuTitle: trailingMenuTitle,
            messagesEmpty: vm.messages.isEmpty,
            hasSession: vm.sessionId != nil,
            isForcePulling: isForcePulling,
            iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: vm.memoryEnabled,
            speakEnabled: cached.vm.speakEnabled,
            showEnhancedCacheToggle: cached.vm.showEnhancedCacheToggle,
            enhancedCacheEnabled: cached.vm.enhancedCacheEnabled,
            showFastModeToggle: activeModelSupportsFastMode,
            fastModeEnabled: codexFastModeEnabled,
            autoCompactEnabled: cached.vm.autoCompactEnabled
        )
    }

    /// On iPhone, replace the default back chevron with the Android-style
    /// session-list button. The split-view layout keeps its native sidebar.
    private var showsCompactToolbarNavigation: Bool {
        hSizeClass == .compact
    }

    /// [T-codex-fast-mode] True when the session's active model can use Fast
    /// Mode. Broadened per user request from Codex-OAuth-only to: ANY
    /// Responses-API provider + a gpt-family model. Concretely the request
    /// must travel the Responses API path — providerType .openAIResponses
    /// (any credential/base, e.g. sub2api relays, which pass service_tier
    /// through), or the genuine Codex OAuth route (.openAI + OAuth + no
    /// custom base) — and the model id must contain "gpt" (mirrors the
    /// official fast catalog: gpt-5.6-sol/terra/luna, gpt-5.5, gpt-5.4).
    private var activeModelSupportsFastMode: Bool {
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        guard let (instance, modelId) = display.resolvedInstanceAndModel(for: vm.sessionId) else { return false }
        guard modelId.lowercased().contains("gpt") else { return false }
        if instance.providerType == .openAIResponses { return true }
        return instance.providerType == .openAI
            && instance.credentialType == .oauth
            && (instance.customBaseURL?.isEmpty ?? true)
    }

    /// [T-ios-navbar-principal-streaming-stability] Snapshot of everything
    /// titleView displays — must stay in lockstep with titleView's reads
    /// (see NavTitleKey doc). Cheap to compute per body pass.
    private var navTitleKey: NavTitleKey {
        #if DEBUG
        NavbarEvalStats.toolbarPass += 1
        #endif
        let display = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
        let resolved = display.resolvedDetail(for: vm.sessionId)
        let sessionTitle: String? = (titlePillSession?.title?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 }
        return NavTitleKey(
            sessionTitle: sessionTitle,
            canEditTitle: titlePillSession != nil,
            soulName: soulName,
            modelName: display.displayName(for: vm.sessionId),
            isGroupBound: display.isGroupBound(for: vm.sessionId),
            showFastBolt: codexFastModeEnabled && activeModelSupportsFastMode,
            resolvedText: resolved.map { "\($0.providerLabel) · \($0.modelName)" },
            providerIconIdentity: navigationProviderIconIdentity,
            isModelStatusAuthenticated: vm.sessionId != nil && configStore.binding(for: vm.sessionId!) != nil
                || !configStore.instances.isEmpty,
            fallbackTrigger: vm.fallbackTrigger,
            fallbackPulse: fallbackPulseOpacity,
            titleLocked: titleIsVisuallyLocked,
            isStatusCollapsed: false
        )
    }

    private var titleView: some View {
        let providerName = navigationProvider?.label ?? "选择服务商"
        let modelName = SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
            .displayName(for: vm.sessionId)
        let avatarDiscSize = SoulAppearancePreferences.headerAvatarSize(headerAvatarSize)
        let providerIconSpacing: CGFloat = 6
        return VStack(spacing: 0) {
            HStack(spacing: providerIconSpacing) {
                Button {
                    #if DEBUG
                    ChatSoulTapEvidence.record("avatar.action", details: ["wasPresented": showSoulSettings])
                    #endif
                    inputFocused = false
                    avatarCelebration = Date().addingTimeInterval(5)
                    showSoulSettings = true
                    #if DEBUG
                    ChatSoulTapEvidence.record("settings.requested", details: ["isPresented": showSoulSettings])
                    #endif
                } label: {
                    ZStack {
                        // The representable's SwiftUI host is interactive even when
                        // its UIView is not. Only the Button owns this tap target.
                        SoulHeaderAvatar(vm: vm, size: avatarDiscSize, celebration: avatarCelebration)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Circle())
                        #if DEBUG
                        .background {
                            if ProcessInfo.processInfo.arguments.contains("--verify-soul-avatar") {
                                ChatSoulTapTargetMarker()
                                    .allowsHitTesting(false)
                            }
                        }
                        #endif
                }
                .buttonStyle(ChatHeaderButtonStyle())
                .contentShape(Circle())
                .modifier(ChatNavigationGlassSurface(isCircle: true, isInteractive: false))
                .accessibilityLabel("编辑灵魂：\(soulName)")
                .accessibilityIdentifier("chat.soulAvatar")
                .contextMenu {
                    if let session = titlePillSession {
                        Button { titlePillEditSession = session } label: {
                            Label("编辑会话", systemImage: "pencil")
                        }
                    }
                }

                navigationStatusCapsule
            }
            .padding(.leading, NavigationStatusCapsule.diameter + providerIconSpacing)
            .zIndex(1)

            Button { showModelPicker = true } label: {
                SoulHeaderActivityText(vm: vm, assistantName: soulName, providerName: providerName, modelName: modelName,
                                       maxPillWidth: chatHeaderSize.width, headerActivityText: headerActivityText) { text in
                    headerActivityText = text
                }
                    .padding(.horizontal, 12)
                    .frame(height: headerActivityText == nil ? 36 : 54)
            }
            .buttonStyle(ChatHeaderButtonStyle())
            .modifier(ChatNavigationGlassSurface())
            .background(Capsule().fill(Color.red.opacity(0.35 * fallbackPulseOpacity)))
            .onChange(of: vm.fallbackTrigger) { _ in
                // 3× pulse: fade in then out, repeated 3 times
                fallbackPulseOpacity = 0
                withAnimation(.easeInOut(duration: 0.35)) {
                    fallbackPulseOpacity = 1
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) {
                    withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 1 }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.75) {
                    withAnimation(.easeInOut(duration: 0.35)) { fallbackPulseOpacity = 0 }
                }
            }
            .accessibilityLabel("当前服务商：\(providerName)，选择模型")
            .accessibilityIdentifier("chat.providerName")
            // Seat the pill under the avatar Muse-style, but keep the
            // provider name fully readable: at -17 the avatar disc covered
            // the name's top on device (Dalu, 2026-11-14). -10 keeps a
            // visible overlap without eating into the glyphs.
            .padding(.top, -10)
        }
        .dynamicTypeSize(.large)
        .blur(radius: titleIsVisuallyLocked ? 8 : 0)
        .allowsHitTesting(!titleIsVisuallyLocked)
        .accessibilityHidden(titleIsVisuallyLocked)
        .animation(.easeInOut(duration: 0.15), value: titleIsVisuallyLocked)
    }

    /// Resolve both the name pill and the icon from the active session binding,
    /// including the group's current fallback entry.
    private var navigationProvider: ProviderInstance? {
        SessionModelDisplay(store: configStore, draftGroupId: vm.initialGroupId)
            .resolvedInstanceAndModel(for: vm.sessionId)?.instance
    }

    private var navigationProviderIconIdentity: String {
        guard let provider = navigationProvider else { return "unselected" }
        return [provider.id, provider.providerType.rawValue, provider.customBaseURL ?? "", provider.label]
            .joined(separator: "\u{001F}")
    }

    private var navigationStatusCapsule: some View {
        NavigationStatusCapsule(provider: navigationProvider, isCollapsed: false,
                                accessibilityHintText: "双击选择模型") {
            showModelPicker = true
        }
    }

    /// True when the current session's navbar title must render blurred —
    /// observed via `@ObservedObject lockStore` so toggles to the lock
    /// state push a re-render of the toolbar synchronously with the gate.
    private var titleIsVisuallyLocked: Bool {
        guard let sid = vm.sessionId, !sid.isEmpty else { return false }
        return lockStore.isVisuallyLocked(sid)
    }

    // MARK: - Session Title Snapshot

    private func refreshTitlePillSession() {
        guard let sid = vm.sessionId else {
            titlePillSession = nil
            return
        }
        // ChatStore is an actor — must await off the main actor. Bouncing
        // back to the main actor before mutating @State avoids the strlen /
        // SQLite data race that crashed when called synchronously from the
        // view body (concurrent with sync engine writes).
        Task {
            let next = await ChatStore.shared.getSession(sid)
            await MainActor.run {
                guard sid == vm.sessionId else { return }
                if next?.id != titlePillSession?.id
                    || next?.title != titlePillSession?.title
                    || next?.category != titlePillSession?.category {
                    // Direct replace — animating the toolbar title makes the
                    // old "Ze" string slide before the real title swaps
                    // in, which looks broken. SwiftUI's default crossfade
                    // for non-animated text changes is what we want.
                    titlePillSession = next
                }
            }
        }
    }

    // MARK: - Kernel Boot Overlay

    @ViewBuilder
    private var kernelBootOverlay: some View {
        switch vm.kernelStatus {
        case .booting:
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 16) {
                    // Same three-dot language as SessionLoadingCard — this
                    // overlay can appear right after the loading card on a
                    // cold entry, so a system spinner here read as "the old
                    // 菊花 came back".
                    LoadingDotsView(dotSize: 9, color: ChatColors.secondaryText)
                        .frame(height: 20)
                    Text("正在启动内核")
                        .font(.subheadline)
                        .foregroundStyle(ChatColors.secondaryText)
                }
            }
            .transition(.opacity)
        case .failed(let msg):
            ZStack {
                ChatColors.background
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                    Text(msg)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
            }
            .transition(.opacity)
        default:
            EmptyView()
        }
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
            Text(error)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
            Spacer()
            Button { vm.errorMessage = nil } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(ChatColors.secondaryText)
            }
        }
        .contentShape(Rectangle())
        .onLongPressGesture {
            UIPasteboard.general.string = error
            AppFeedback.haptic()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.12))
    }

    // MARK: - Messages

    private var messagesArea: some View {
        ZStack {
            CollectionViewMessageListV3(
                vm: vm,
                inputFocused: inputFocused,
                transcriptDisplayMode: transcriptDisplayMode,
                onRetryMessage: { vm.retryFromMessage($0); vm.forceScrollToBottom.send() },
                onRetryLast: { vm.retry(); vm.forceScrollToBottom.send() },
                onReplyMessage: { [self] msgId in
                    vm.beginReply(to: msgId)
                    if !vm.chatSearch.isActive { inputFocused = true }
                },
                onEdit: { [self] msgId in
                    vm.editMessage(msgId)
                    if !vm.chatSearch.isActive { inputFocused = true }
                },
                onDelete: { msgId in vm.deleteMessageAndFollowing(msgId) },
                onDismissSystemInfo: { msgId in vm.dismissSystemInfoMessage(msgId) },
                onWithdraw: { vm.withdrawQueuedMessage($0) },
                onResume: { vm.resume(); vm.forceScrollToBottom.send() },
                onStop: { vm.stopCurrentCommand() },
                onCompact: { msgId in compactConfirmMessageId = msgId },
                onRevertCompact: { Task { await vm.revertCompact() } },
                onForceSync: { [self] in
                    guard let sid = vm.sessionId else { return }
                    Task {
                        let count = await ChatStore.shared.forceSyncSession(sid)
                        if #available(iOS 17.0, *), count > 0 {
                            SyncCore.shared.scheduleSend(delay: 1)
                        }
                    }
                },
                onScreenshotImage: { image in
                    screenshotPreview = ChatScreenshotPreview(image: image)
                },
                onShareMessage: { messageId in
                    selectedShareMessageId = messageId
                    showSessionShare = true
                },
                maxContentWidth: maxContentWidth ?? 0,
                // The status bar's measured height is deliberately smaller
                // than an overlaid preview thumbnail. Reserve the larger
                // safety band for message content without using it to place
                // attachment previews.
                floatingBarHeight: hasFloatingPreview ? max(floatingBarHeight, 80) : 0,
                inputBarHeight: inputBarHeight + standaloneAttachmentTrayHeight,
                // [T-foldable-scroll] Same key the draft VM uses, so a rebuilt
                // list (fold/unfold) resumes at the message the reader was on.
                scrollMemoryKey: sessionId ?? draftId,
                // Dalu's spec (2026-11-14): the first message rests
                // directly under the provider capsule, not under the
                // whole header stack. The reported overflow measures to
                // the badge frame's bottom (status row included). A -40
                // trim overshot on device (avatar size 50, tuck -10): the
                // first bubble slid UNDER the capsule and the status icon
                // landed on its first line (Dalu, 2026-11-15). His drawn
                // line sits just below the status row, ~30pt lower than
                // the -40 landing, so the trim is -10. The voice panel
                // keeps the untrimmed value (it must clear the status row).
                topOverlayInset: chatListTopOverlayInset,
                geometryContext: listGeometryContext,
                allowsCompletionGlow: isChatViewVisible && !titleIsVisuallyLocked
            )
            // Empty/loading overlay for tap-to-dismiss-keyboard.
            // Placed BEFORE the directory timeline in the ZStack so the
            // timeline can sit on top and receive its own taps (folder-card
            // arrow buttons). Taps that miss the timeline content fall
            // through to this background overlay.
            if vm.messages.isEmpty || vm.isLoadingSession {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { inputFocused = false }
            }
            // Empty-chat onboarding tip: a single card explaining the
            // per-session vs cross-session /var/ze/ layout. Only shown
            // on a true draft (vm.sessionId == nil) — opening an existing
            // session would otherwise flash the card during the brief
            // window before its messages load. Returning users with any
            // prior chat skip the tip even on a fresh draft (so it's a
            // genuine first-launch hint).
            if vm.sessionId == nil
                && vm.messages.isEmpty
                && !vm.isLoadingSession
                && (totalSessionCount ?? Int.max) == 0 {
                EmptyChatWelcomeView()
                    .padding(.horizontal, 24)
            }
        }
        // [T-browser-download-ux-v2] Keep the download control in its existing
        // trailing lane; the scroll-to-bottom control now occupies the center.
        .overlay(alignment: .bottom) {
            BrowserDownloadFloatingButton(sessionId: vm.sessionId ?? "") {
                showDownloadsPanel = true
            }
            .padding(.trailing, 4)
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            .padding(.bottom, inputBarHeight + standaloneAttachmentTrayHeight + (hasFloatingPreview ? max(floatingBarHeight, 80) : 12) + 92)
            .animation(.easeInOut(duration: 0.2), value: hasFloatingPreview)
            .capsuleProtectedFrame("downloadButton")
        }
    }

    /// The composer stack owns the control's hit bounds. Same-pass anchors on
    /// the visible status bar place its bottom edge 12pt above that bar, falling
    /// back to the input bar when absent, without cached geometry.
    @ViewBuilder
    private var scrollToBottomControl: some View {
        if !vm.messages.isEmpty && !vm.isNearBottom {
            Button {
                vm.forceScrollToBottom.send()
            } label: {
                scrollToBottomButtonLabel
            }
            .transition(.opacity.combined(with: .scale(scale: 0.8)))
            .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .center)
            .padding(.bottom, 12)
            .animation(.easeInOut(duration: 0.2), value: vm.isNearBottom)
            .capsuleProtectedFrame("scrollButtons")
        }
    }

    private var scrollToBottomButtonLabel: some View {
        Image(systemName: "arrow.down")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 36, height: 36)
            .background { ScrollToBottomBackground().clipShape(Circle()) }
            .overlay(Circle().stroke(Color.gray.opacity(0.35), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
    }

    /// Background color for the scroll-to-bottom button.
    /// [T-ios-scrollbtn-invisible-lightmode] Light mode was
    /// systemBackground.opacity(0.5) — a half-transparent WHITE disc over the
    /// white reply background, leaving only the hairline border + secondary
    /// glyph: effectively invisible whenever the content behind the button is
    /// plain text (the top of a conversation especially). Device screenshots
    /// confirmed the buttons were mounted and tappable while unreadable.
    /// Use a near-opaque disc in light mode (dark was already fine at 0.8).
    private struct ScrollToBottomBackground: View {
        @Environment(\.colorScheme) private var colorScheme
        var body: some View {
            Color(.systemBackground).opacity(colorScheme == .dark ? 0.8 : 0.92)
        }
    }

    // MARK: - Floating Tool Preview

    @ViewBuilder
    private var floatingToolPreview: some View {
        if toolStatusBarEnabled || toolPreviewEnabled {
            LiveFloatingToolBar(
                viewModel: vm,
                attachmentTray: hasPendingAttachmentPreviews ? AnyView(attachmentPreviewTray) : nil,
                onBrowserTakeover: {
                    vm.browserTakeoverActive = true
                }, onTakeoverDone: {
                    vm.resumeFromBrowserTakeover()
                }
            )
                    .frame(maxWidth: maxContentWidth)
                    // Keep the floating status bar aligned with the composer
                    // edges in both compact resting and expanded keyboard states.
                    .padding(.horizontal, composerHorizontalPadding)
                // [T-ios-geometry-observer-crash] onGeometryChange replaces the
                // GeometryReader+onAppear+onChange scaffold: writing state from
                // onChange(of: geo.*) inside the geometry-observer path re-drives
                // layout and trips a precondition on the iOS 18 async renderer
                // (ViewGraphGeometryObservers.needsUpdate SIGTRAP). The action
                // also fires with the initial value, covering the old onAppear.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newH in
                    floatingBarHeight = newH
                }
                .onDisappear {
                    floatingBarHeight = 0
                }
        }
    }

    /// Whether the floating tool preview is visible.
    private var hasAnyToolBlocks: Bool {
        vm.messages.contains(where: {
            $0.role == .assistant && !$0.isCompactedHistory && $0.blocks.contains { $0.toolStatus != nil }
        })
    }

    // MARK: - Floating Speech Button

    /// Floating read-replies player control (compact ↔ expanded capsule), shown
    /// only when read-replies is enabled.
    @ViewBuilder
    // The read-replies speech capsule is now a SINGLE app-root instance (mounted
    // in ZeApp beside AudioPiPCapsule) so it persists across chat → home. No
    // per-session copy is rendered here anymore.
    private var floatingSpeechButton: some View { EmptyView() }

    // MARK: - Fork Banner (Read-Only Mode)

    #if DEBUG
    private var forkBanner: some View {
        VStack(spacing: 0) {
            Divider()
            HStack {
                Image(systemName: "eye")
                    .foregroundStyle(.secondary)
                Text("Read-only session from another device")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    guard let sid = sessionId, let devId = remoteDeviceId else { return }
                    Task {
                        if let forked = await SessionForkManager.shared.forkSession(
                            remoteSessionId: sid, remoteDeviceId: devId
                        ) {
                            // Navigate to the forked session
                            NotificationCenter.default.post(
                                name: .sessionDidCreate,
                                object: forked.id,
                                userInfo: ["navigate": true]
                            )
                        }
                    }
                } label: {
                    Label("Fork to Continue", systemImage: "arrow.branch")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
    }
    #endif

    // MARK: - Input Bar

    // MARK: - Drag & Drop Import

    /// Handle items dropped onto the chat from outside the app (Files, Photos, Safari, etc.).
    /// Handle a ze:// or http(s):// URL tap forwarded from a cell-level
    /// view. Routes deep links and opens the appropriate file preview sheet
    /// (state lives on AIChatView so sheet animations play correctly).
    /// Route a tap on a markdown-embedded image into a paged gallery covering
    /// **every** inline image in every assistant message in the current
    /// session, in chronological order. The tapped image determines only
    /// the starting page — the user can swipe freely across the whole
    /// conversation's image history. The `messageId` carried by the tap
    /// notification narrows the starting-index lookup so that duplicate
    /// `src` values in different messages still resolve to the right page.
    /// Clears every fullScreenCover state this view owns. Called when
    /// a more important presentation (incoming share, WebApp deep link)
    /// is about to take over the screen — iOS only allows one
    /// fullScreenCover per host at a time, so without this the
    /// new content would silently fail to present.
    private func dismissAllOwnedImmersiveCovers() {
        if previewImageFile != nil { previewImageFile = nil }
        if imageGallery != nil { imageGallery = nil }
        if previewVideoFile != nil { previewVideoFile = nil }
        if fullBrowserURL != nil { fullBrowserURL = nil }
        if showTerminal { showTerminal = false }
        if showCamera { showCamera = false }
    }

    private func handleMarkdownImageTap(_ note: Notification) {
        guard let info = note.userInfo,
              let tappedMessageId = info[MarkdownImageTapRouter.messageIdKey] as? UUID,
              let tappedSource = info[MarkdownImageTapRouter.sourceURLKey] as? String
        else { return }

        // Collect every `![alt](src)` occurrence from every assistant
        // message's text blocks, in chronological order. Tool-call blocks
        // are skipped. Video/audio extensions are filtered out so the
        // gallery only contains still images.
        let imagePattern = try? NSRegularExpression(pattern: #"!\[([^\]]*)\]\(([^)\s]+)\)"#)
        struct MarkdownImageRef {
            let messageId: UUID
            let source: String
            let title: String
        }
        var refs: [MarkdownImageRef] = []
        for message in vm.messages {
            guard message.role == .assistant else { continue }
            for block in message.blocks {
                guard case .text = block.kind else { continue }
                let content = block.content as NSString
                let range = NSRange(location: 0, length: content.length)
                imagePattern?.enumerateMatches(in: block.content, options: [], range: range) { match, _, _ in
                    guard let match, match.numberOfRanges >= 3 else { return }
                    let src = content.substring(with: match.range(at: 2))
                    let alt = content.substring(with: match.range(at: 1))
                    let ext = (URL(string: src)?.pathExtension ?? (src as NSString).pathExtension).lowercased()
                    if zeVideoExtensions.contains(ext) || zeAudioExtensions.contains(ext) { return }
                    let title = alt.isEmpty ? ((src as NSString).lastPathComponent) : alt
                    refs.append(MarkdownImageRef(messageId: message.id, source: src, title: title))
                }
            }
        }
        guard !refs.isEmpty else { return }

        // Prefer an exact `(messageId, source)` match so duplicate src values
        // across different messages resolve correctly. Fall back to the first
        // source match, then to 0.
        let startIndex: Int = {
            if let i = refs.firstIndex(where: { $0.messageId == tappedMessageId && $0.source == tappedSource }) {
                return i
            }
            if let i = refs.firstIndex(where: { $0.source == tappedSource }) {
                return i
            }
            return 0
        }()

        let items: [GalleryItem] = refs.enumerated().map { (index, ref) in
            // Include index + messageId + fingerprinted canonical source
            // in the id so:
            //   - duplicate sources across messages stay distinct pages in
            //     TabView's ForEach identity, and
            //   - a rewrite of the underlying file (size/mtime change)
            //     produces a new id and invalidates the cached TabView page.
            // Canonicalize here so relative-path `src` values from the
            // regex scan are resolved the same way the inline markdown
            // renderer resolves them.
            let canonical = ImageAttachment.canonicalizeMarkdownImageSource(ref.source)
            let fpKey = zeMediaCacheKey(for: canonical)
            return GalleryItem(
                id: "\(index)|\(ref.messageId)|\(fpKey)",
                title: ref.title,
                sourceURL: URL(string: canonical),
                onFavorite: {
                    guard let url = URL(string: canonical),
                          let fileURL = resolveZeFileURLCached(url: url) else { throw MediaFavoriteActionError.missingFile }
                    _ = try MediaFavoritesStore.shared.addChecked(fileURL: fileURL, kind: .image, fileName: ref.title)
                },
                load: { await Self.loadMarkdownImage(source: canonical, fingerprintKey: fpKey) }
            )
        }
        imageGallery = GalleryPresentation(items: items, startIndex: startIndex)
    }

    /// Load a markdown image source (already canonicalized to ze:// or
    /// http(s)://) off the main thread. Caches in the shared
    /// `NativeMediaImageCache` using a fingerprint-derived key so
    /// in-place rewrites of local files are picked up on the next render.
    private static func loadMarkdownImage(source: String, fingerprintKey: String) async -> UIImage? {
        let cacheKey = "gallery:\(fingerprintKey)"
        if let cached = NativeMediaImageCache.shared.image(for: cacheKey) {
            return cached
        }
        guard let url = URL(string: source) else { return nil }
        let img: UIImage?
        if url.scheme == "ze" {
            guard let fileURL = resolveZeFileURLCached(url: url),
                  let data = try? Data(contentsOf: fileURL) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        } else {
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
            img = downsampleImageData(data, maxPixelSize: 2048)
        }
        if let img { NativeMediaImageCache.shared.set(img, for: cacheKey) }
        return img
    }

    private func handleZeURLTap(_ url: URL) -> OpenURLAction.Result {
        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            withAnimation { safariURL = url }
            return .handled
        }
        guard url.scheme == "ze" else { return .systemAction }

        // Terminal deep link: ze://open_terminal?init_command=...
        if url.host == "open_terminal" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let initCmd = comps?.queryItems?.first(where: { $0.name == "init_command" })?.value
            let dl = DeepLinkCoordinator.shared
            dl.terminalInitCommand = initCmd
            dl.showTerminal = true
            return .handled
        }
        // View deep links: ze://views/alarm
        if url.host == "views" && url.path == "/alarm" {
            DeepLinkCoordinator.shared.showAlarmList = true
            return .handled
        }
        // Any ze://settings/<path> goes through DeepLinkRouter so all
        // supported settings sub-paths (logs, providers, model-groups,
        // usage, skills, memory, storage, mounts, shared-folders,
        // appearance, background, about, permissions, environments,
        // rootfs, …) reach Settings instead of falling through to the
        // file-resource resolver below — which would treat e.g. `logs`
        // as a missing chat file and surface the "file not found" alert.
        if url.host == "settings" {
            DeepLinkRouter.handle(url: url, shareCoordinator: shareCoordinator)
            return .handled
        }
        presentChatFile(url, resolved: resolveZeFileURL(url: url))
        return .handled
    }

    private func presentChatFile(_ url: URL, resolved fileURL: URL?) {
        if let fileURL {
            let ext = url.pathExtension.lowercased()
            withAnimation {
                if zeImageExtensions.contains(ext) {
                    previewImageFile = fileURL
                } else if zeVideoExtensions.contains(ext) {
                    previewVideoFile = fileURL
                } else if zeAudioExtensions.contains(ext) {
                    previewAudioFile = fileURL
                } else if zeMarkdownExtensions.contains(ext) {
                    previewMarkdownFile = fileURL
                } else if zeTextExtensions.contains(ext) {
                    previewTextFile = fileURL
                } else if zeHTMLExtensions.contains(ext) {
                    previewHTMLFile = fileURL
                } else if zeDocumentExtensions.contains(ext) {
                    previewDocumentFile = fileURL
                } else {
                    shareFile = fileURL
                }
            }
        } else {
            // File doesn't exist on disk — likely deleted, from a pruned
            // session, or iCloud sync hasn't brought it down yet. Surface
            // a dismissable alert so the tap isn't silently ignored.
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            missingZeFileName = name.isEmpty ? url.absoluteString : name
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) {
        zeLogger.info("[Drop] handleDropProviders called with \(providers.count) provider(s)")
        for (index, provider) in providers.enumerated() {
            let types = provider.registeredTypeIdentifiers
            zeLogger.info("[Drop] provider[\(index)] types=\(types) suggestedName=\(provider.suggestedName ?? "nil")")

            // Determine if this provider represents a file (vs. inline text).
            let hasFileType = types.contains { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .fileURL) || ut.conforms(to: .image)
                    || ut.conforms(to: .movie) || ut.conforms(to: .pdf)
                    || (ut.conforms(to: .data) && !ut.conforms(to: .plainText))
            }
            let hasFileName = provider.suggestedName.map {
                !($0 as NSString).pathExtension.isEmpty
            } ?? false

            zeLogger.info("[Drop] provider[\(index)] hasFileType=\(hasFileType) hasFileName=\(hasFileName)")

            guard hasFileType || hasFileName else {
                zeLogger.info("[Drop] provider[\(index)] SKIPPED — no file type or filename")
                continue
            }

            // 1. File URL (most common on iPad — files, images, videos, documents)
            let hasFileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let canLoadImage = provider.canLoadObject(ofClass: UIImage.self)
            zeLogger.info("[Drop] provider[\(index)] hasFileURL=\(hasFileURL) canLoadImage=\(canLoadImage)")

            if hasFileURL {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) { item, error in
                    if let error {
                        zeLogger.error("[Drop] provider[\(index)] loadItem fileURL error: \(error.localizedDescription)")
                        return
                    }
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else {
                        zeLogger.error("[Drop] provider[\(index)] loadItem fileURL failed to parse — item type: \(type(of: item))")
                        return
                    }
                    guard let stagedURL = stageDroppedFile(url, index: index) else { return }
                    DispatchQueue.main.async { vm.addFileAttachment(from: stagedURL) }
                }
                continue
            }
            // 2. Image not delivered as file URL (e.g. dragged from Photos)
            if canLoadImage {
                provider.loadObject(ofClass: UIImage.self) { item, error in
                    if let error {
                        zeLogger.error("[Drop] provider[\(index)] loadObject UIImage error: \(error.localizedDescription)")
                        return
                    }
                    guard let image = item as? UIImage else {
                        zeLogger.error("[Drop] provider[\(index)] loadObject UIImage returned nil")
                        return
                    }
                    zeLogger.info("[Drop] provider[\(index)] UIImage loaded: \(image.size)")
                    DispatchQueue.main.async { vm.addImageAttachment(image) }
                }
                continue
            }
            // 3. Any other file content — load via file representation
            if let contentType = types.first(where: { id in
                guard let ut = UTType(id) else { return false }
                return ut.conforms(to: .data)
            }) {
                zeLogger.info("[Drop] provider[\(index)] fallback loadFileRepresentation contentType=\(contentType)")
                provider.loadFileRepresentation(forTypeIdentifier: contentType) { url, error in
                    if let error {
                        zeLogger.error("[Drop] provider[\(index)] loadFileRepresentation error: \(error.localizedDescription)")
                        return
                    }
                    guard let url else {
                        zeLogger.error("[Drop] provider[\(index)] loadFileRepresentation returned nil URL")
                        return
                    }
                    guard let stagedURL = stageDroppedFile(url, index: index) else { return }
                    DispatchQueue.main.async { vm.addFileAttachment(from: stagedURL) }
                }
                continue
            }
            zeLogger.info("[Drop] provider[\(index)] NO handler matched — dropped")
        }
    }

    /// `NSItemProvider` owns these URLs and may revoke them as soon as its
    /// completion handler returns. Copy while that handler is still active.
    private func stageDroppedFile(_ sourceURL: URL, index: Int) -> URL? {
        let fileManager = FileManager.default
        let name = sourceURL.lastPathComponent.isEmpty ? "attachment" : sourceURL.lastPathComponent
        let destination = fileManager.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString.prefix(8))_\(name)")

        do {
            try SecurityScopedDocumentAccess.read(from: sourceURL) { readableURL in
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.copyItem(at: readableURL, to: destination)
            }
            zeLogger.info("[Drop] provider[\(index)] file staged: \(destination.path)")
            return destination
        } catch {
            zeLogger.error("[Drop] provider[\(index)] failed to stage \(sourceURL.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    /// Attachment "+" button.
    /// iOS 16's Menu has a vertical alignment bug inside HStack that causes it
    /// to sit higher than sibling buttons when the keyboard is up.
    /// Use confirmationDialog on iOS 16, Menu on iOS 17+.
    @ViewBuilder
    private var attachmentMenuButton: some View {
        let icon = Image(systemName: "plus")
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(ChatColors.primaryText)
            .frame(width: 34, height: 34)

        if #available(iOS 17, *) {
            Menu {
                Button { showCamera = true } label: { Label("拍摄照片", systemImage: "camera") }
                Button { showPhotoPicker = true } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle") }
                Button { showDocumentPicker = true } label: { Label("添加文件", systemImage: "doc") }
                Button { showRemoteDiskPicker = true } label: { Label("网络磁盘", systemImage: "externaldrive") }
            } label: {
                icon
            }
        } else {
            Button { showAttachmentMenu = true } label: {
                icon
            }
            .confirmationDialog("添加附件", isPresented: $showAttachmentMenu) {
                Button { showCamera = true } label: { Label("拍摄照片", systemImage: "camera") }
                Button { showPhotoPicker = true } label: { Label("选择照片或视频", systemImage: "photo.on.rectangle") }
                Button { showDocumentPicker = true } label: { Label("添加文件", systemImage: "doc") }
                Button { showRemoteDiskPicker = true } label: { Label("网络磁盘", systemImage: "externaldrive") }
            }
        }
    }

    /// ChatGPT-style composer controls. The resting / one-line state keeps
    /// the original single-row capsule; once the draft measures more than one
    /// line at the one-line column width, the text moves to its own full-width
    /// row and the unchanged button row sits underneath.
    /// Returns AnyView to keep `inputBar`'s generic type compact; SwiftUI
    /// runtime demangle chokes on deep nested types otherwise.
    private var inputBottomRow: AnyView {
        // Erase each opaque leaf BEFORE the stack builders run.
        let attachment = AnyView(attachmentMenuButton)
        let commands = AnyView(slashMenuButton)
        let send = AnyView(sendButton)

        // One button row, used unchanged in both layouts. Keeping the text
        // field as the first child of the VStack in BOTH states preserves its
        // UIView identity when the composer expands: only the buttons move
        // from the bottom overlay into the VStack's second row.
        let controls = AnyView(
            HStack(alignment: .bottom, spacing: 6) {
                HStack(spacing: 0) {
                    attachment
                    commands
                }
                if vm.editingMessageIndex != nil { AnyView(editExitButton) }
                Spacer(minLength: 0)
                // Mutually exclusive with editExitButton: while editing a past
                // message the exit capsule owns this row — showing both capsules
                // overflows the row and they render overlapped.
                if voiceInputActive, vm.editingMessageIndex == nil {
                    AnyView(readAloudToolbarToggle)
                }
                send
            }
            .frame(maxWidth: .infinity)
        )

        let field = inputFieldOrWaveform(horizontalPadding: composerUsesTwoRowLayout ? 0 : 4)
            .padding(.leading, composerUsesTwoRowLayout ? 0 : composerLeadingControlWidth + 6)
            .padding(.trailing, composerUsesTwoRowLayout ? 0 : composerTrailingControlWidth + 6)
            .frame(maxWidth: .infinity, alignment: .leading)

        let row = ZStack(alignment: .bottom) {
            VStack(spacing: composerUsesTwoRowLayout ? 6 : 0) {
                field
                if composerUsesTwoRowLayout { controls }
            }
            if !composerUsesTwoRowLayout { controls }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width.isFinite, width > 0 else { return }
            // Record per-frame widths without touching @State; like the
            // composer height, only the transition end publishes them.
            composerChromeTransition.latestRowWidth = width
            guard !composerChromeTransition.active else { return }
            if abs(composerRowWidth - width) > 0.5 {
                composerRowWidth = width
            }
        }
        return AnyView(row)
    }

    /// Width of the 34pt controls flanking the one-line text column.
    private var composerLeadingControlWidth: CGFloat {
        var width: CGFloat = 34 * 2 // attachment + command
        if vm.editingMessageIndex != nil { width += 6 + 34 }
        return width
    }

    private var composerTrailingControlWidth: CGFloat {
        var width: CGFloat = 34 // send
        if voiceInputActive, vm.editingMessageIndex == nil { width += 6 + 34 }
        return width
    }

    /// Text width in the ONE-LINE row. Two 6pt stack gaps plus the text
    /// field's own 4pt horizontal padding on each side are outside the column.
    private var composerSingleLineTextWidth: CGFloat {
        guard composerRowWidth > 0 else { return 0 }
        return max(0, composerRowWidth
            - composerLeadingControlWidth
            - composerTrailingControlWidth
            - 12
            - 8)
    }

    /// Voice / live-waveform states keep their existing single-row layout.
    /// Their panel is not the text composer, so the text measurement cannot
    /// classify them; never let a stale multiline flag rearrange them.
    private var composerUsesTwoRowLayout: Bool {
        composerTextIsMultiline && hasComposerContent
            && !voiceInputActive && speechManager.state != .recording
    }

    /// "Read replies aloud" toggle shown centered in the toolbar during voice
    /// input (TTS on/off). Styled like the other secondary toolbar controls.
    private var readAloudToolbarToggle: some View {
        // Source of truth = vm.speakEnabled (also driven by the floating speaker's
        // tap-cycle / long-press-off), so this toggle reflects those changes too.
        // Three states, in lockstep with the global voice-output capsule:
        //  • disabled  (!isEnabled)        → gray, slashed speaker
        //  • muted     (isEnabled & muted) → accent, slashed speaker
        //  • active    (isEnabled & !muted)→ accent, wave speaker
        let on = voiceOutput.isEnabled
        let muted = voiceOutput.isMuted
        return Button {
            if on && !muted {
                // Active → mute (temporary silence, capsule stays visible).
                voiceOutput.isMuted = true
            } else if on && muted {
                // Muted → fully off (capsule hides).
                vm.speakEnabled = false
                VoiceOutputPreferences.isEnabled = false
            } else {
                // Off → turn on (resume last speed, un-muted).
                voiceOutput.isMuted = false
                vm.speakEnabled = true
                VoiceOutputPreferences.isEnabled = true
            }
        } label: {
            Image(systemName: (on && !muted) ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .font(.system(size: 17))
                .frame(width: 34, height: 34)
            .foregroundStyle(on ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
    }

    /// The secondary composer icon opens the command picker without injecting a slash into the
    /// visible text field. Typed slash commands retain their existing parser.
    private var slashMenuButton: some View {
        Button {
            if vm.showSlashMenu {
                vm.dismissSlashMenu()
            } else {
                vm.showSlashMenuOverInput()
                inputFocused = true
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(ChatColors.primaryText)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("命令")
    }

    /// Exit edit control, kept icon-only to match the composer controls.
    private var editExitButton: some View {
        Button {
            vm.cancelEdit()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
        }
        .accessibilityLabel("退出编辑")
    }

    /// Speech language badge shown only while recording.
    private var languageBadgeButton: some View {
        Button {
            speechManager.showLanguagePicker = true
        } label: {
            Text(speechManager.languageLabel)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText)
                .frame(width: 34, height: 34)
        }
    }

    private func toggleVoiceInput() {
        if voiceInputActive {
            // Keep the transcript when returning to text so dictated content
            // is not lost on the mode switch.
            voiceVM.reset(clearTranscript: false)
            withAnimation(.easeInOut(duration: 0.2)) { voiceInputActive = false }
        } else {
            vm.voiceUsedInComposition = true
            VoiceModePreference.shared.enteredFromText = true
            withAnimation(.easeInOut(duration: 0.2)) { voiceInputActive = true }
        }
    }

    /// Blue composer action: voice when empty, send/queue/stop otherwise.
    @ViewBuilder
    private var sendButton: some View {
        if vm.isProcessing && canEnqueue {
            Button { performEnqueue() } label: {
                composerActionIcon("arrow.up")
            }
            .keyboardShortcut(.return, modifiers: .command)
        } else if vm.isProcessing {
            Button { vm.cancel() } label: {
                composerActionIcon("stop.fill")
            }
        } else {
            if hasComposerContent {
                Button { performSend() } label: {
                    composerActionIcon("arrow.up", isEnabled: canSend)
                }
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
            } else {
                Button { toggleVoiceInput() } label: {
                    composerActionIcon("waveform")
                }
                .accessibilityLabel(voiceInputActive ? "退出语音输入" : "语音输入")
            }
        }
    }

    private func composerActionIcon(_ systemName: String, isEnabled: Bool = true) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(ChatColors.composerAction.opacity(isEnabled ? 1 : 0.45), in: Circle())
    }

    /// Either the multi-line text field or the audio waveform, depending on
    /// whether speech recording is active. Returning `AnyView` erases the
    /// nested `PastableTextView` generic so SwiftUI's runtime type metadata
    /// decoder doesn't recurse past its stack limit (see crash 2026-04-17
    /// where `AIChatView.inputBar.getter` blew the stack via
    /// `__swift_instantiateConcreteTypeFromMangledNameV2`).
    private func inputFieldOrWaveform(horizontalPadding: CGFloat) -> AnyView {
        if voiceInputActive {
            return AnyView(
                // [voice-correction §6] Recent conversation turns, straight from the
                // already-loaded in-memory list (§12.1 forbids a DB query on this path),
                // budgeted by CorrectionContextBuilder.
                InlineVoiceInputView(
                    viewModel: voiceVM,
                    inputText: inputTextBinding,
                    onPasteImage: { image in vm.addImageAttachment(image) },
                    onPasteFile: { url in vm.addFileAttachment(from: url) },
                    onPasteTextChoice: presentTextPasteChoice,
                    conversationContext: { voiceCorrectionContext(from: vm.messages) }
                )
            )
        }
        if speechManager.state == .recording {
            // Transcript area grows with content up to a cap (~5 lines),
            // then scrolls internally. ScrollView is greedy in its scroll
            // axis, so we measure the Text's intrinsic height via a
            // GeometryReader preference and clamp the ScrollView frame to
            // min(measured, cap).
            let transcriptMaxHeight: CGFloat = 100
            let waveform = VStack(spacing: 6) {
                AudioWaveformView(levels: speechManager.audioLevels)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                if !speechManager.recognizedText.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            Text(speechManager.recognizedText)
                                .font(.subheadline)
                                .foregroundStyle(ChatColors.secondaryText)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .background(GeometryReader { geo in
                                    Color.clear.preference(key: TranscriptHeightKey.self, value: geo.size.height)
                                })
                                .id("transcriptTail")
                        }
                        .frame(height: min(max(transcriptHeight, 22), transcriptMaxHeight))
                        .onPreferenceChange(TranscriptHeightKey.self) { transcriptHeight = $0 }
                        .onReceive(speechManager.$recognizedText) { _ in
                            withAnimation(.linear(duration: 0.1)) {
                                proxy.scrollTo("transcriptTail", anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 6)
            return AnyView(waveform)
        }
        let field = PastableTextView(
            text: inputTextBinding,
            isFocused: $inputFocused,
            hasSelection: $inputHasSelection,
            isScrollable: $inputIsScrollable,
            singleLineTextWidth: composerSingleLineTextWidth,
            isMultiline: $composerTextIsMultiline,
            placeholder: "询问\(soulName)助手",
            onPasteImage: { image in vm.addImageAttachment(image) },
            onPasteFile: { url in vm.addFileAttachment(from: url) },
            onPasteTextChoice: presentTextPasteChoice,
            onReturnKey: handleReturnKey,
            onArrowUp: handleArrowUp,
            onArrowDown: handleArrowDown,
            onTab: handleTabKey,
            onCaretChange: handleCaretChange,
            onSelectionReplace: { before, after in
                // [T-text-input-correction-source] Feed composer select-and-
                // replace edits into the SAME correction learner as voice
                // transcript fixes, tagged source=text_input. Fire-and-forget
                // off the keystroke path (design §12.2). The recorder applies
                // the phonetic-admission + consent gate, so a plain reword is
                // dropped and nothing is stored without opt-in. locale "zh" is
                // the only phonetic normalizer currently active; the composer
                // has no ASR language context, and a non-normalizable locale
                // would just be discarded downstream.
                Task.detached(priority: .utility) {
                    await VoiceCorrectionRecorder.shared.recordEdit(
                        before: before, after: after,
                        locale: "zh", source: "text_input")
                }
            },
            desiredCaret: vm.pendingCaret,
            mayTakeFocus: { !vm.chatSearch.isActive }
        )
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, 6)
        return AnyView(field)
    }

    private func presentTextPasteChoice(_ choice: ComposerTextPasteChoice) {
        guard pendingTextPaste == nil else { return }
        let cache = cached
        let owner = cache.vm
        let session = owner.sessionId
        let editingIndex = owner.editingMessageIndex
        let voicePreference = voiceMode
        let wasVoiceActive = voicePreference.isVoiceActive
        func isCurrentComposer() -> Bool {
            cache.vm === owner && owner.sessionId == session
                && owner.editingMessageIndex == editingIndex && voicePreference.isVoiceActive == wasVoiceActive
        }
        pendingTextPaste = ComposerTextPasteChoice(
            pasteAsText: { if isCurrentComposer() { choice.pasteAsText() } },
            attachAsFile: { if isCurrentComposer() { choice.attachAsFile() } }
        )
    }

    // MARK: - Input keyboard handlers (extracted to avoid inflating the
    // generic type of `inputBar` past what Swift can demangle at runtime).

    private func handleReturnKey() {
        if vm.showMentionMenu && vm.executeSelectedMention() { return }
        if vm.showSlashMenu && vm.executeSelectedSlashCommand() { return }
        if canEnqueue { performEnqueue() }
        else if canSend { performSend() }
    }

    private func handleArrowUp() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuUp(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuUp()
        return true
    }

    private func handleArrowDown() -> Bool {
        if vm.showMentionMenu { vm.mentionMenuDown(); return true }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuDown()
        return true
    }

    private func handleTabKey() -> Bool {
        if vm.showMentionMenu { return vm.executeSelectedMention() }
        guard vm.showSlashMenu else { return false }
        vm.slashMenuAutocomplete()
        return true
    }

    private func handleCaretChange(_ caret: Int) {
        vm.inputCaret = caret
    }

    /// Preserve the full composer whenever it needs room for real content.
    /// Only the empty, resting text composer uses the compact ChatGPT-style
    /// height when the software keyboard is dismissed.
    private var usesExpandedComposerChrome: Bool {
        softwareKeyboardVisible || hasComposerContent || voiceInputActive
            || speechManager.state == .recording
    }

    private var composerVerticalPadding: CGFloat {
        usesExpandedComposerChrome ? 8 : 4
    }

    /// ChatGPT keeps an empty, resting composer narrower than the screen and
    /// expands it to the normal edge-to-edge width as the keyboard appears.
    /// Keep content-bearing states wide so attachments and drafts never lose
    /// usable editing space.
    private var composerHorizontalPadding: CGFloat {
        usesExpandedComposerChrome ? 12 : 34
    }

    /// Notifications update only the composer's chrome. UIKit's keyboard
    /// layout guide owns vertical motion; do not start a root SwiftUI animation
    /// that competes with that system transaction.
    private func updateSoftwareKeyboardVisibility(from notification: Notification) {
        let endFrame = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
        let visible: Bool

        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) {
            let frameInWindow = window.convert(endFrame, from: nil)
            visible = frameInWindow.height > 1
                && frameInWindow.intersects(window.bounds)
                && frameInWindow.minY < window.bounds.maxY - 1
        } else {
            visible = endFrame.height > 1 && endFrame.minY < UIScreen.main.bounds.height - 1
        }

        guard softwareKeyboardVisible != visible else { return }
        if !voiceInputActive { beginComposerChromeTransition(waitsForKeyboard: true) }
        softwareKeyboardVisible = visible
    }

    /// Freeze width/height writes until the viewport's did-show/did-hide
    /// settle signal. Frame-only and interrupted transitions share its fallback.
    private func beginComposerChromeTransition(waitsForKeyboard: Bool = false) {
        let gate = composerChromeTransition
        gate.task?.cancel()
        gate.task = nil
        gate.active = true
        gate.waitsForKeyboard = gate.waitsForKeyboard || waitsForKeyboard
        // The viewport owns BOTH keyboard completion and the 600ms fallback.
        // A separate timer could expire before did-show + 120ms has settled.
        guard !gate.waitsForKeyboard else { return }
        gate.task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(ChatKeyboardViewportController.keyboardTransitionFallbackDelay))
            guard !Task.isCancelled else { return }
            endComposerChromeTransition()
        }
    }

    private func endComposerChromeTransition() {
        let gate = composerChromeTransition
        guard gate.active else { return }
        gate.task?.cancel()
        gate.task = nil
        gate.active = false
        gate.waitsForKeyboard = false
        let settledWidth = gate.latestRowWidth
        if settledWidth > 0, abs(composerRowWidth - settledWidth) > 0.5 {
            composerRowWidth = settledWidth
        }
        // Voice mode owns its own 380ms expand/collapse commit path.
        guard !voiceInputActive else { return }
        let settled = composerChromeTransition.latestFrameHeight
        if settled > 0, abs(inputBarHeight - settled) > 0.5 {
            #if DEBUG
            KeyboardHangProbe.recordInputBarHeightWrite()
            #endif
            inputBarHeight = settled
            AppLogger(category: "InputBarLayout")
                .info("inputBarHeight final commit=\(settled) after composer transition")
        }
    }

    /// [T-chat-quote-reply] Composer strip shown while a reply target is
    /// selected. Mirrors the attachment tray's card chrome; ✕ cancels.
    private func replyQuoteStrip(_ quote: MessageQuote) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ChatColors.secondaryText)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text("正在回复 \(replyTargetLabel(for: quote))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(ChatColors.primaryText)
                Text(quote.text)
                    .font(.system(size: 12))
                    .foregroundStyle(ChatColors.secondaryText)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Button {
                vm.cancelReply()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(ChatColors.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "取消回复"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ChatColors.secondaryText.opacity(0.12), lineWidth: 0.5)
        )
    }

    private func replyTargetLabel(for quote: MessageQuote) -> String {
        guard let target = vm.messages.first(where: { $0.id.uuidString == quote.targetMessageId }) else {
            return String(localized: "这条消息")
        }
        return target.role == .assistant ? soulName : String(localized: "你的消息")
    }

    /// Fixed corner radius for the composer chrome. A Capsule always uses
    /// half its height as the radius, so a multi-line composer turns into an
    /// ellipse as it grows. This keeps only the corner radius fixed while the
    /// height still follows the text. 25pt matches the focused single-line
    /// composer (34pt controls + 8pt vertical padding); the shorter resting
    /// chrome clamps to its own half-height, exactly like the Capsule it
    /// replaces.
    private static let inputComposerCornerRadius: CGFloat = 25

    private var inputComposerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Self.inputComposerCornerRadius, style: .continuous)
    }

    private var inputComposerChrome: AnyView {
        AnyView(
            VStack(spacing: 8) {
                if showAutoCompactWarning && vm.autoCompactEnabled {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text(String(localized: "上下文快满，将自动压缩"))
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(Color.red.opacity(0.9))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.red.opacity(0.10), in: Capsule(style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let quote = vm.pendingQuote {
                    replyQuoteStrip(quote)
                }

                VStack(spacing: 0) {
                    inputBottomRow
                        .padding(.horizontal, 10)
                        .padding(.vertical, composerVerticalPadding)
                }
                .contentShape(inputComposerShape)
                .onTapGesture { inputFocused = true }
                .onReceive(speechManager.$recognizedText) { text in
                    guard speechManager.state == .recording || !text.isEmpty else { return }
                    // Append only the new delta to preserve existing input text
                    let newLength = text.count
                    if newLength > lastRecognizedLength {
                        let delta = String(text.dropFirst(lastRecognizedLength))
                        vm.inputText += delta
                    }
                    lastRecognizedLength = newLength
                }
                .overlay(alignment: .topTrailing) {
                    // Only offer "Move to…" when there is actually something to
                    // move. hasInjectedShareContent is flipped true after EVERY
                    // share ingestion, even when the share produced no text and no
                    // attachments (e.g. an unrecognized item, or all items diverted
                    // to Provider-import). Gate on real movable content so the pill
                    // doesn't linger over an empty composer. [T-ios-moveto-empty-content]
                    if hasInjectedShareContent && hasMovableShareContent {
                        Button { showMoveToSheet = true } label: {
                            Label("Move to…", systemImage: "arrow.right.circle")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(ChatColors.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                        }
                        .padding(.top, 6)
                        .padding(.trailing, 10)
                    }
                }
                // [T-popup-white-patch 7a0e3d62] Paint the composer fill INSIDE
                // a rounded shape rather than as a rectangular background +
                // clipShape. With the previous `.background(.white).clipShape(...)`
                // pair, the host CALayer carried a rectangular white backing
                // color that the system text-selection / edit-menu pop
                // animation snapshotted before the SwiftUI mask applied —
                // exposing a white rectangle around the rounded corners during
                // the animation. Filling the rounded shape directly leaves the
                // host layer's backgroundColor at .clear, so the snapshot is
                // already-rounded and the corners stay clean. clipShape is
                // kept so the text view still gets clipped to the rounded rect.
                .background(
                    inputComposerShape
                        .fill(ChatColors.inputBg)
                )
                .clipShape(inputComposerShape)
                .overlay {
                    inputComposerShape
                        .strokeBorder(ChatColors.inputBorder.opacity(0.35), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
        )
    }

    /// [T-chat-auto-compact-warning] Re-evaluate the pre-compaction band.
    /// Called only on coarse lifecycle events (message count / turn / compact
    /// / toggle), never from a timer or render pass. The first approach in a
    /// session starts the finite 3-pulse red mist; later passes only keep the
    /// inline sentence in sync.
    private func refreshAutoCompactWarning() {
        let active = vm.autoCompactEnabled && vm.isContextInAutoCompactWarningBand()
        if showAutoCompactWarning != active {
            showAutoCompactWarning = active
        }
        guard active else { return }
        guard !vm.autoCompactWarningShown else { return }
        vm.autoCompactWarningShown = true
        pulseCompactWarning()
    }

    /// Exactly three red breathing pulses (the provider-switch visual), then
    /// the opacity settles at 0 and the overlay branch is removed.
    private func pulseCompactWarning() {
        compactWarningPulseOpacity = 0
        let fade = 0.35
        for (index, target) in [1.0, 0.0, 1.0, 0.0, 1.0, 0.0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + fade * Double(index)) {
                withAnimation(.easeInOut(duration: fade)) {
                    compactWarningPulseOpacity = target
                }
            }
        }
    }

    private var inputBar: AnyView {
        AnyView(
        VStack(spacing: 0) {
            if vm.isSuspended {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.yellow)
                    Text("正在等待其他任务完成…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(Color.yellow.opacity(0.08))
            }

            inputComposerChrome
            .chatScrollArrowAnchor(.inputBar)
            .background(ChatCallLayoutMarker(identifier: "chat.verify.input"))
            // [T-chat-auto-compact-warning] Red mist around the composer,
            // matching the provider-switch breathing highlight. The opacity
            // is driven by the finite 3-pulse sequence; at rest this branch
            // is absent, so no render work continues after the animation.
            .overlay {
                if compactWarningPulseOpacity > 0 {
                    inputComposerShape
                        .stroke(Color.red.opacity(0.55 * compactWarningPulseOpacity), lineWidth: 2)
                        .blur(radius: 4)
                        .allowsHitTesting(false)
                }
            }
            .background {
                if compactWarningPulseOpacity > 0 {
                    inputComposerShape
                        .fill(Color.red.opacity(0.22 * compactWarningPulseOpacity))
                        .blur(radius: 12)
                        .scaleEffect(1.03)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: maxContentWidth)
            .padding(.horizontal, composerHorizontalPadding)
            // [T-keyboard-hang] Do NOT animate the chrome's layout padding.
            // The old .animation(.easeOut(duration: 0.2), value:
            // usesExpandedComposerChrome) changed composerVerticalPadding
            // (4↔8) and composerHorizontalPadding (34↔12) over 20+ frames;
            // onGeometryChange then wrote inputBarHeight from every frame,
            // rebuilding the full page and both hosting roots. The chrome
            // still changes shape, just without a per-frame layout clock.
            .animation(nil, value: usesExpandedComposerChrome)
            .onChange(of: hasComposerContent) { _ in
                if !voiceInputActive { beginComposerChromeTransition() }
            }
            // The attachment tray is the preceding sibling in the bottom
            // stack. Do not leave the composer's normal top gutter between a
            // pending attachment and this capsule; with no floating bar that
            // gutter was the visible blank band above the input.
            .padding(.top, hasPendingAttachmentPreviews ? 0 : 8)
            .padding(.bottom, 8)
            .background(ChatInputGeometryMarker(geometry: listGeometryContext))
            // [T-ios-geometry-observer-crash] onGeometryChange replaces the
            // GeometryReader scaffold (async-renderer SIGTRAP — see the
            // floating-bar site). Fires with the initial value too, so the
            // old onAppear seeding AND its diagnostic log are preserved as
            // a single unified line.
            .onGeometryChange(for: CGRect.self) { proxy in
                let frame = proxy.frame(in: .global)
                // Retain X for the outgoing-session guard, but ignore Y:
                // keyboard translation is not a composer height change.
                return CGRect(x: frame.minX, y: 0, width: frame.width, height: frame.height)
            } action: { frame in
                let newH = frame.size.height
                // [voice-inputbar-padding-zero] Guard against transient 0.
                guard newH > 0 else { return }

                // [T-voice-inputbar-cross-session-bleed] During session
                // transition animations, SwiftUI fires onGeometryChange for
                // BOTH the outgoing and incoming AIChatView. The outgoing
                // view's frame slides offscreen. Discard measurements from
                // offscreen views to prevent a stale cross-session height from
                // overwriting the correct one.
                //
                // [T-ipad-inputbar-height-zero] The test is "is this frame
                // horizontally inside the WINDOW", not "is its minX near zero".
                // The original form compared minX against ±25% of
                // UIScreen.main.bounds.width, which silently assumed the chat
                // pane starts at global x≈0 — true only on iPhone. In a split
                // view (iPad / Mac Catalyst with the sidebar open) the pane is
                // inset by the sidebar width, so minX is legitimately large,
                // EVERY measurement failed the guard, the leading-edge seed
                // never fired, and inputBarHeight stayed 0 forever. Since it is
                // the message list's bottom inset, the list reserved no space
                // and the last message was permanently stuck under the composer
                // — unable to scroll into view. Compare against the host
                // window's bounds (falling back to the screen) and accept any
                // frame that overlaps it horizontally: an outgoing view mid-
                // slide is pushed a full pane-width out and still fails, which
                // is the behaviour the guard was actually written for.
                // Measure the slide RELATIVE TO THE PANE, not to the screen. The
                // outgoing view is pushed by ~a full pane width, so its offset
                // from the settled x is huge; a genuine mid-animation frame of
                // the incoming view is only tens of points off. Keeping the same
                // ±25% ratio the original used reproduces the iPhone behaviour
                // exactly (there, pane == screen), while a sidebar-inset pane on
                // iPad / Mac now compares against its OWN left edge instead of
                // global x≈0 — which is what made every frame look "offscreen".
                let hostWindow = inputBarWindowBounds()
                let paneW = frame.width > 1 ? frame.width : hostWindow.width
                let tolerance = paneW * 0.25
                let onscreen = frame.minX >= hostWindow.minX - tolerance
                    && frame.maxX <= hostWindow.maxX + tolerance

                // [T-voice-inputbar-stale-height] Leading-edge first write,
                // trailing-edge thereafter. The FIRST non-zero height (session
                // open / initial composer layout) is applied synchronously so the
                // message list's bottom inset is correct on its first pass and it
                // snaps straight to the bottom — the pure-trailing debounce made
                // the list scroll once to a "fake bottom" (small/old height), then
                // again 300ms later when the real height landed ("scroll, pause,
                // scroll" on session open).
                // [T-voice-inputbar-anim-tail] Record the freshest ON-SCREEN
                // height BEFORE either commit path runs — both the seed's and the
                // debounce's settle-confirm read this, so it must already reflect
                // the current callback (writing it after the seed's `return`
                // would leave the confirm reading a stale/zero value).
                if onscreen {
                    composerChromeTransition.latestFrameHeight = newH
                    #if DEBUG
                    KeyboardHangProbe.recordLatestInputBarFrameHWrite()
                    #endif
                }

                // Text layout is already driven by the keyboard host. Publish
                // its real height immediately; the voice panel retains its
                // independent expand/collapse settling safeguards below.
                if !voiceInputActive, onscreen {
                    inputBarHeightDebounce?.cancel()
                    inputBarHeightDebounce = nil
                    didSeedInputBarHeight = true
                    // [T-keyboard-hang] The transition task commits the final
                    // height once. Writing here during the morph would rebuild
                    // body/chatLifecycle and both hosting roots every frame.
                    guard !composerChromeTransition.active else { return }
                    if abs(inputBarHeight - newH) > 0.5 {
                        #if DEBUG
                        KeyboardHangProbe.recordInputBarHeightWrite()
                        #endif
                        inputBarHeight = newH
                    }
                    return
                }

                if !didSeedInputBarHeight, onscreen {
                    didSeedInputBarHeight = true
                    inputBarHeightDebounce?.cancel()
                    #if DEBUG
                    KeyboardHangProbe.recordInputBarHeightWrite()
                    #endif
                    inputBarHeight = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight seeded=\(newH) x=\(Int(frame.minX))")
                    // [T-inputbar-stale-across-reentry] The seed is applied
                    // SYNCHRONOUSLY (the message list needs a bottom inset on its
                    // very first pass, else it scrolls to a fake bottom). That
                    // means it can capture a mid-animation frame — the exact
                    // hazard the old code avoided by never re-arming the seed,
                    // at the cost of letting a stale height live forever. Keep
                    // the synchronous seed AND make it self-correcting: confirm
                    // against the freshest reported geometry once the panel's
                    // 280ms animation has provably finished. No new measurement
                    // is taken; we only re-read what onGeometryChange reported.
                    let voiceAtSeed = voiceInputActive
                    inputBarHeightDebounce = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(380))
                        guard !Task.isCancelled, voiceAtSeed == voiceInputActive else { return }
                        let settled = composerChromeTransition.latestFrameHeight
                        if settled > 0, abs(settled - newH) > 0.5 {
                            #if DEBUG
                            KeyboardHangProbe.recordInputBarHeightWrite()
                            #endif
                            inputBarHeight = settled
                            AppLogger(category: "InputBarLayout").info("inputBarHeight SEED-CORRECTED \(newH)→\(settled) — seed had caught an animation frame")
                        }
                    }
                    return
                }
                // Subsequent changes debounce: onGeometryChange fires during
                // SwiftUI layout animation frames, sampling mid-transition
                // heights. If the height then stabilizes (e.g. compact voice
                // mode = fixed size), no further callback fires to correct it —
                // inputBarHeight gets stuck at the animation mid-frame value.
                // Wait 300ms (> animation duration 200ms) to capture the settled
                // post-animation value.
                guard onscreen else {
                    AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) offscreen x=\(Int(frame.minX))…\(Int(frame.maxX)) win=\(Int(hostWindow.minX))…\(Int(hostWindow.maxX))")
                    return
                }
                inputBarHeightDebounce?.cancel()
                let voiceAtCapture = voiceInputActive
                inputBarHeightDebounce = Task { @MainActor in
                    // [T-voice-inputbar-anim-tail] 380ms, not 300ms. The panel's
                    // expand/collapse and transcript-band animations are
                    // .easeInOut(duration: 0.28) — the old 300ms window left only
                    // 20ms of margin (its comment claimed the animation was
                    // 200ms, which is stale), so the timer routinely expired
                    // while the panel was still moving and SwiftUI's final
                    // geometry callback had not landed yet.
                    try? await Task.sleep(for: .milliseconds(380))
                    guard !Task.isCancelled else { return }
                    // [T-voice-inputbar-branch-swap] During rapid streaming
                    // re-renders, voiceInputActive can glitch for one frame,
                    // swapping the AnyView branch from InlineVoiceInputView
                    // to PastableTextView. The text view's height (~115pt)
                    // is wrong for the voice panel (~161pt compact). Discard
                    // if the branch flipped back by the time debounce fires.
                    if voiceAtCapture != voiceInputActive {
                        AppLogger(category: "InputBarLayout").info("inputBarHeight discarded=\(newH) branchSwap voice=\(voiceAtCapture)→\(voiceInputActive)")
                        return
                    }
                    // Commit the LATEST height, not the one that armed the timer.
                    let committed = composerChromeTransition.latestFrameHeight > 0 ? composerChromeTransition.latestFrameHeight : newH
                    #if DEBUG
                    KeyboardHangProbe.recordInputBarHeightWrite()
                    #endif
                    inputBarHeight = committed
                    let armed = newH
                    AppLogger(category: "InputBarLayout").info("inputBarHeight settled=\(committed) x=\(Int(frame.minX))\(abs(committed - armed) > 0.5 ? " (armedWith=\(armed), used latest)" : "")")

                    // [T-voice-inputbar-anim-tail] Settle-confirm. Even the
                    // latest recorded frame can be a tail sample if the final
                    // callback lands after this task wakes. Re-check once more
                    // after another animation-length beat and correct if the
                    // panel moved — this is the backstop that guarantees the
                    // bottom inset can never stay frozen on a transitional
                    // height, which is the bottom-gap symptom. No new
                    // measurement is taken: we only re-read what
                    // onGeometryChange already reported.
                    try? await Task.sleep(for: .milliseconds(320))
                    guard !Task.isCancelled else { return }
                    guard voiceAtCapture == voiceInputActive else { return }
                    let settled = composerChromeTransition.latestFrameHeight
                    if settled > 0, abs(settled - committed) > 0.5 {
                        #if DEBUG
                        KeyboardHangProbe.recordInputBarHeightWrite()
                        #endif
                        inputBarHeight = settled
                        AppLogger(category: "InputBarLayout").info("inputBarHeight CORRECTED \(committed)→\(settled) — commit had caught an animation-tail frame")
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                // Extracted into a named struct + AnyView-erased so the
                // overlay does not deepen `inputBar`'s already-fragile
                // generic chain. See crash 2026-04-17 (line ~1981): SwiftUI's
                // runtime type-metadata decoder recurses into every nested
                // modifier, and an inline `.overlay { HStack { Image...; Text
                // .padding.frame.background(Capsule).shadow.opacity } ...}`
                // blew the stack on `inputBottomRow.getter` during a swipe.
                SwipeToSendHint(progress: sendSwipeProgress,
                                armFraction: Self.kSendSwipeArmFraction,
                                location: sendSwipeLocation,
                                // While the agent is mid-stream the gesture
                                // queues the prompt instead of sending it,
                                // so the capsule advertises that — matches
                                // the send-button's send/enqueue toggle.
                                isEnqueue: vm.isProcessing && !canSend)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20, coordinateSpace: .local)
                    .onChanged { value in
                        guard !inputHasSelection, !inputIsScrollable else { return }
                        // Priority in voice mode: component gestures > collapse/
                        // expand > swipe-to-send. The panel's own drags (collapse/
                        // expand, delete control) are handled inside the panel; the
                        // swipe-to-send only engages once the finger has been
                        // dragged ABOVE the input container (location.y < 0), i.e.
                        // out toward the message area — making it the lowest
                        // priority and never colliding with in-panel drags.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        guard isVertical, value.translation.height < 0 else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        // Empty input: no swipe-to-send hint. Keyboard
                        // activation (if collapsed) is handled in onEnded so
                        // we don't pop the keyboard during scroll-like drags.
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        guard hasText else {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let dragUp = -value.translation.height
                        let newProgress = max(0, min(1, dragUp / Self.kSendSwipeThreshold))
                        // Haptic tick the first time we cross the arming
                        // fraction (0.8) — matches the capsule's full-opacity
                        // point so the cue and the release zone agree.
                        let arm = Self.kSendSwipeArmFraction
                        if newProgress >= arm && sendSwipeProgress < arm {
                            AppFeedback.haptic()
                        }
                        sendSwipeProgress = newProgress
                        sendSwipeLocation = value.location
                    }
                    .onEnded { value in
                        guard !inputHasSelection, !inputIsScrollable else {
                            sendSwipeProgress = 0
                            return
                        }
                        // Voice mode: only a release dragged OUT of the input
                        // container (toward the message area) sends — in-panel
                        // drags belong to collapse/expand and the delete control.
                        //
                        // [T-voice-scroll-gesture-priority] This location test is
                        // also what already satisfies "scroll must win over
                        // swipe-to-send" inside the voice panel's transcript, in
                        // BOTH the editing and read-only modes: any drag whose
                        // release lands inside the input container (y >= 0) —
                        // which is every drag that stays within the transcript
                        // ScrollView — is rejected here before it can send. So a
                        // scroll gesture can never be reinterpreted as a send,
                        // and no separate isScrollable/at-bottom channel needs to
                        // be plumbed from the panel to this gesture. Send only
                        // engages once the finger has genuinely left the panel and
                        // moved up toward the message list, which is exactly the
                        // required behaviour.
                        if voiceInputActive && value.location.y >= 0 {
                            if sendSwipeProgress != 0 { sendSwipeProgress = 0 }
                            return
                        }
                        let isVertical = abs(value.translation.height) > abs(value.translation.width)
                        let endY = value.location.y
                        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let swipedUp = isVertical && value.translation.height < 0
                        if swipedUp && hasText {
                            // Swipe-up release with text: send if past
                            // arming fraction (0.8). When the agent is
                            // mid-stream the request is queued instead —
                            // mirrors the send-button which falls back to
                            // performEnqueue while `vm.isProcessing` makes
                            // `canSend` false. Without this branch a long
                            // run blocked the swipe gesture entirely.
                            if sendSwipeProgress >= Self.kSendSwipeArmFraction {
                                // Match the tap/return-key precedence:
                                // when the agent is busy AND a queue slot
                                // is available, ENQUEUE first. Previously
                                // this branch checked `canSend` first —
                                // and `canSend = vm.isReady && hasText`
                                // doesn't consult `isProcessing`, so a
                                // busy run with text in the composer
                                // bypassed enqueue and started a fresh
                                // send that got dropped (T-drag-send-queue).
                                if canEnqueue {
                                    performEnqueue()
                                } else if canSend {
                                    performSend()
                                }
                            }
                            withAnimation(.easeOut(duration: 0.18)) {
                                sendSwipeProgress = 0
                            }
                        } else if swipedUp && !hasText && !inputFocused {
                            // Swipe-up release with empty input + collapsed
                            // keyboard -> activate the keyboard (enter input
                            // mode). If the keyboard is already up, do
                            // nothing so the gesture isn't misinterpreted.
                            inputFocused = true
                            sendSwipeProgress = 0
                        } else if isVertical && inputFocused && (endY > inputBarHeight || endY < 0) {
                            // Swipe-down (or out of bounds) while focused
                            // still dismisses the keyboard — unchanged.
                            inputFocused = false
                            sendSwipeProgress = 0
                        } else {
                            sendSwipeProgress = 0
                        }
                    }
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) {
            // [T-keyboard-hang-1253] Every keyboard frame — including a
            // keyplane-only change where visibility does not flip — opens the
            // same composer transition window. The old code only armed the
            // gate when `softwareKeyboardVisible` changed, so an input-method
            // plane swap bypassed it entirely.
            if !voiceInputActive { beginComposerChromeTransition(waitsForKeyboard: true) }
            updateSoftwareKeyboardVisibility(from: $0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) {
            if !voiceInputActive { beginComposerChromeTransition(waitsForKeyboard: true) }
            updateSoftwareKeyboardVisibility(from: $0)
        }
        .onReceive(NotificationCenter.default.publisher(for: ChatKeyboardViewportController.keyboardTransitionDidEndNotification)) { _ in
            endComposerChromeTransition()
        }
        .onReceive(NotificationCenter.default.publisher(for: UITextInputMode.currentInputModeDidChangeNotification)) { _ in
            // Keyplane/input-method proxy path: `reloadInputViews()` and
            // keyboard-extension switches land here even when the keyboard
            // frame and visibility are unchanged.
            if !voiceInputActive { beginComposerChromeTransition(waitsForKeyboard: true) }
        }
        .background(
            // Fade from transparent (top) to solid background (bottom half)
            // so scrolling content doesn't bleed through below the input bar,
            // while keeping the gap between tool status bar and input bar clear.
            LinearGradient(
                stops: [
                    .init(color: ChatColors.background.opacity(0), location: 0),
                    .init(color: ChatColors.background, location: 0.8),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
        )
    }

    /// Single overlay containing whichever input popup is active (slash or
    /// `@`-mention). Kept in one overlay slot to avoid compounding SwiftUI
    /// generic types on the body, which previously caused a runtime
    /// type-metadata recursion crash.
    /// [T-slash-picker-constant-band] Fixed top reserve for the slash /
    /// mention popup. Dynamic Island + navbar + a comfortable visual
    /// gap below the title block. Using a constant beats reading
    /// `topSafeAreaInset` because that value reports the bare safe-area
    /// inset (status bar + Dynamic Island, ~59pt) and skips the
    /// principal-toolbar title — so any computation off it leaves the
    /// popup overlapping the title row. 260pt covers the worst case
    /// (iOS 18, 3-line custom titleView).
    private static let slashPickerTopReserve: CGFloat = 260
    private static let slashPickerBottomMargin: CGFloat = 16
    /// [T-slash-picker-fixed-height] Locked popup height: shows up to
    /// 4 rows, then scrolls. Row visual height ≈ 46pt (13pt title +
    /// 11pt subtitle + per-row vertical padding); +8pt accounts for
    /// the inner VStack's first/last cap. The popup is now strictly
    /// `slashPickerRowHeight * 4 + 8 = 192pt` regardless of how many
    /// commands match, so the band is predictable and rows beyond the
    /// 4th are reachable via the visible scrollbar.
    // 54pt covers the tallest standard slash row including the `/thinking`
    // entry — its inline ThinkingLevel picker pushes the row above the
    // 44pt minHeight baseline. Earlier 46pt + visible=4 → 192pt clipped
    // the 4th row's tail. ×4 + 8pt bottom breathing = 224pt.
    private static let slashPickerRowHeight: CGFloat = 54
    private static let slashPickerVisibleRows: Int = 4
    private static let slashPickerFixedHeight: CGFloat =
        slashPickerRowHeight * CGFloat(slashPickerVisibleRows) + 8

    @ViewBuilder
    private var inputPopupOverlay: some View {
        ZStack {
            if vm.showSlashMenu && !vm.filteredSlashCommands.isEmpty {
                popupOverlayContainer(onDismiss: { vm.dismissSlashMenu() }) {
                    slashCommandMenu
                }
            } else if vm.showMentionMenu {
                popupOverlayContainer(onDismiss: { vm.dismissMentionMenu() }) {
                    mentionMenu
                }
            }
        }
        // Single spring drives both popups' show/hide transitions. Short
        // snappy curve (~0.22s) — instant on `/` / `@` keypress with a
        // touch of overshoot to read as iOS 26-native.
        .animation(.spring(response: 0.18, dampingFraction: 0.82), value: vm.showSlashMenu)
        .animation(.spring(response: 0.18, dampingFraction: 0.82), value: vm.showMentionMenu)
    }

    /// [T-ipad-inputbar-height-zero] Bounds of the window hosting the chat, in
    /// the same GLOBAL space `onGeometryChange(.global)` reports.
    ///
    /// `UIScreen.main.bounds` is NOT a valid stand-in: under Mac Catalyst and in
    /// iPad multitasking the app's window is a sub-rect of the screen, and the
    /// chat pane is further inset by the sidebar — so screen-relative math
    /// misjudges a perfectly on-screen composer as offscreen. Falls back to the
    /// screen when no key window is available (early layout / previews).
    private func inputBarWindowBounds() -> CGRect {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let window else { return UIScreen.main.bounds }
        // SwiftUI's .global space is the window's own coordinate space, so the
        // window's bounds (origin .zero) — not its frame — is the right rect.
        return window.bounds
    }

    /// Shared transition modifier for the `/` and `@` popups. Layout (popup
    /// position relative to input bar top) is now driven by SwiftUI itself
    /// — popup sits as `.overlay(alignment: .bottom)` on a catcher view
    /// directly above the input bar, so the bottom edge of the popup is
    /// pinned to the input bar's top edge. No more `inputBarHeight` @State
    /// math, no more screen-bottom relative padding.
    ///
    /// What this container does:
    /// - Wraps `content()` with the slide-from-bottom + fade transition
    ///   so the popup shows / hides smoothly.
    /// - Sets `.frame(maxHeight: .infinity, alignment: .bottom)` so when
    ///   the catcher's frame is larger than the popup card, the card
    ///   stays bottom-aligned (matches input bar top).
    @ViewBuilder
    private func popupOverlayContainer<Content: View>(
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            // .compositingGroup() flattens the popup card (chrome + ScrollView
            // + rows) into a single rendering layer BEFORE the transition
            // applies. Without this, SwiftUI animates each child view
            // independently — the text rows often appear instantly at their
            // final position while the chrome background slides up behind
            // them ("text shows first, card catches up"). Forcing a single
            // compositing pass makes the whole card move/fade as one unit.
            .compositingGroup()
            .transition(.asymmetric(
                insertion: .move(edge: .bottom).combined(with: .opacity),
                removal: .opacity
            ))
    }

    /// Slash command popup — matches FloatingToolBar width/radius/shadow, overlays on top of it.
    /// [T-slash-picker-scroll] Wrapped in ScrollView with a half-screen height
    /// cap so long command lists (skills + builtin actions) stay reachable
    /// even when their natural height would push the bottom rows behind the
    /// input bar / keyboard. Tap-outside dismiss lives in `inputPopupOverlay`.
    private var slashCommandMenu: some View {
        InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            ScrollView {
                VStack(spacing: 0) {
                    let commands = vm.filteredSlashCommands
                    let liveContextTokens = vm.sessionTokenStats.context
                    let contextWindow = vm.currentModelContextWindow
                    ForEach(Array(commands.enumerated()), id: \.element.id) { index, cmd in
                        let isSelected = index == vm.slashMenuSelectedIndex
                        // [T-slash-picker-section-divider] Hairline between
                        // builtin commands and user-installed Skills so the
                        // two groups are visually distinct. Fires when this
                        // row is the first skill row in the list.
                        if cmd.isSkill && index > 0 && !commands[index - 1].isSkill {
                            Divider()
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                        }
                        if cmd.id == "thinking" {
                            let automatic = vm.resolveCurrentEntry()?.model.usesProviderManagedThinking == true
                            let supported = vm.currentModelSupportsReasoning
                            SlashCommandRow(
                                cmd: cmd,
                                isSelected: isSelected,
                                memoryEnabled: vm.memoryEnabled,
                                thinkingLevel: vm.currentThinkingLevel,
                                thinkingSupported: supported,
                                thinkingAutomatic: automatic,
                                thinkingCanTurnOff: vm.currentModelSupportsThinkingOff,
                                availableLevels: vm.availableThinkingLevels,
                                contextTokens: liveContextTokens,
                                contextWindow: contextWindow,
                                onSetThinkingLevel: supported && !automatic ? { level in
                                    vm.setThinkingLevel(level)
                                } : nil,
                                onToggleThinking: supported && !automatic && vm.currentModelSupportsThinkingOff ? {
                                    let newLevel: ThinkingLevel = vm.currentThinkingLevel.isEnabled ? .off : .medium
                                    vm.setThinkingLevel(newLevel)
                                    vm.dismissSlashMenu()
                                } : nil
                            )
                        } else {
                            Button {
                                vm.executeSlashCommand(cmd)
                            } label: {
                                SlashCommandRow(
                                    cmd: cmd,
                                    isSelected: isSelected,
                                    memoryEnabled: vm.memoryEnabled,
                                    contextTokens: liveContextTokens,
                                    contextWindow: contextWindow
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                        }
                    }
                }
            }
            .scrollIndicators(.visible)
            .frame(height: Self.slashPickerFixedHeight)
        }
    }

    /// `@` file-mention popup — mirrors slashCommandMenu styling.
    private var mentionMenu: some View {
        let rows = vm.filteredMentionEntries
        #if DEBUG
        let preview = rows.prefix(6).map { $0.basename }.joined(separator: ",")
        print("[MentionRender] mentionMenu body filter=\"\(vm.mentionFilter)\" rows.count=\(rows.count) first6=[\(preview)]")
        #endif
        return InputBarPopupChrome(maxContentWidth: maxContentWidth) {
            VStack(spacing: 0) {
                if rows.isEmpty {
                    // Lock empty-state height to slashPickerFixedHeight so
                    // the popup card stays the same size whether matches
                    // are present or not — otherwise it collapses to a
                    // single-line height and the visual top edge jumps
                    // toward the input bar, breaking position parity with
                    // the slash popup (which is always 4-rows tall).
                    VStack {
                        HStack(spacing: 8) {
                            if FileMentionIndex.shared.isScanning {
                                ProgressView().scaleEffect(0.7)
                            }
                            Text(FileMentionIndex.shared.isScanning
                                 ? String(localized: "Scanning files…")
                                 : String(localized: "No matching files"))
                                .font(.system(size: 13))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        Spacer(minLength: 0)
                    }
                    .frame(height: Self.slashPickerFixedHeight)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                // The LazyVStack outer `.id(vm.mentionFilter)`
                                // forces a full re-create on every query change,
                                // which dodges any stale-row reuse pathology;
                                // inside, the per-row id can stay simple
                                // (positional index).
                                ForEach(Array(rows.enumerated()), id: \.offset) { index, entry in
                                    let isSelected = index == vm.mentionSelectedIndex
                                    Button {
                                        vm.selectMention(entry)
                                    } label: {
                                        MentionRow(entry: entry, isSelected: isSelected, query: vm.mentionFilter)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(SlashMenuButtonStyle(isSelected: isSelected))
                                    .id(index)
                                }
                            }
                            // Tag the LazyVStack with the current filter so
                            // SwiftUI throws away its layout state when the
                            // search query changes. Without this, the lazy
                            // stack sometimes reused stale body content keyed
                            // off the previous query (the `@codex showing
                            // mteam-hub` symptom).
                            .id(vm.mentionFilter)
                        }
                        // [T-slash-picker-fixed-height] Match slash popup:
                        // exactly 4 rows tall, scrolls on overflow with the
                        // visible indicator above.
                        .scrollIndicators(.visible)
                        .frame(height: Self.slashPickerFixedHeight)
                        .onChange(of: vm.mentionSelectedIndex) { newIndex in
                            guard newIndex >= 0, newIndex < rows.count else { return }
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(newIndex, anchor: .center)
                            }
                        }
                    }
                    if FileMentionIndex.shared.isScanning {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.6)
                            Text("Scanning more locations…")
                                .font(.system(size: 11))
                                .foregroundStyle(ChatColors.secondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    /// Shared chrome wrapper for the `/` and `@` input-bar popups — locks
    /// the visual styling (dark/light background, 10pt rounded corners,
    /// 0.5pt border, soft shadow, width clamp via `maxWidth`, 12pt
    /// horizontal inset) so the two pickers stay pixel-identical. The
    /// caller supplies the content (ScrollView, LazyVStack, etc.) and
    /// owns its own height. We deliberately do NOT wrap the content in
    /// a ScrollView here because the two pickers want different scroll
    /// reader / lazy semantics — chrome only.
    ///
    /// Putting both popups behind the same chrome means matchedGeometryEffect
    /// in `inputPopupOverlay` interpolates the same outer frame regardless
    /// of which popup is firing, so the pop-from-`/`-button animation
    /// reads identically across the two.
    private struct InputBarPopupChrome<Content: View>: View {
        let maxContentWidth: CGFloat?
        @ViewBuilder let content: () -> Content

        var body: some View {
            content()
                .frame(maxWidth: .infinity)
                .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : UIColor.systemBackground }))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color(UIColor.separator).opacity(0.3), lineWidth: 0.5)
                )
                .shadow(color: Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.08, alpha: 0.75) : UIColor(white: 0, alpha: 0.12) }), radius: 8, x: 0, y: 4)
                .frame(maxWidth: maxContentWidth)
                .padding(.horizontal, 12)
        }
    }

    /// A single row in the file-mention menu.
    private struct MentionRow: View {
        let entry: FileMentionEntry
        let isSelected: Bool
        let query: String

        var body: some View {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white : ChatColors.secondaryText)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.basename)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isSelected ? Color.white : ChatColors.primaryText)
                        .lineLimit(1)
                    Text(entry.displayPath)
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? Color.white.opacity(0.75) : ChatColors.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Text(entry.mountName ?? entry.scope.displayLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isSelected ? Color.white.opacity(0.9) : ChatColors.secondaryText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule().fill(
                            isSelected
                            ? Color.white.opacity(0.2)
                            : Color(UIColor.systemGray5)
                        )
                    )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }

        private var iconName: String {
            if entry.isDirectory { return "folder" }
            switch entry.scope {
            case .workspace:   return "doc.text"
            case .attachments: return "paperclip"
            case .shared:      return "folder.badge.person.crop"
            case .skills:      return "sparkles"
            case .memory:      return "archivebox.fill"
            case .mount:       return "externaldrive"
            }
        }
    }

    /// Attachment previews sit above the composer capsule so files and photos
    /// never cover the text field or its placeholder in the long input layout.
    private var hasPendingAttachmentPreviews: Bool {
        !vm.attachments.isEmpty || vm.loadingVideoCount > 0
    }

    @ViewBuilder
    private var attachmentPreviewTray: some View {
        if hasPendingAttachmentPreviews {
            ScrollView(.vertical, showsIndicators: attachmentGridHeight > Self.attachmentTrayMaxHeight) {
                inputAttachmentGrid
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: AttachmentGridHeightKey.self, value: geo.size.height)
                    })
            }
            .scrollDisabled(attachmentGridHeight <= Self.attachmentTrayMaxHeight)
            // Before the first preference update, reserve exactly one chip row.
            // Afterwards use the grid's natural height, clipping only after two
            // rows so a single photo or file stays flush with the bar below.
            .frame(height: attachmentTrayHeight)
            .onPreferenceChange(AttachmentGridHeightKey.self) { attachmentGridHeight = $0 }
            .padding(.horizontal, hasFloatingPreview ? 0 : 12)
            .background(ChatCallLayoutMarker(identifier: "chat.verify.attachments"))
        }
    }

    /// When tools own the tray, floatingBarHeight already includes its height.
    private var standaloneAttachmentTrayHeight: CGFloat {
        hasFloatingPreview ? 0 : attachmentTrayHeight
    }

    private var attachmentTrayHeight: CGFloat {
        guard hasPendingAttachmentPreviews else { return 0 }
        let measuredHeight = attachmentGridHeight > 0
            ? attachmentGridHeight
            : Self.attachmentTrayOneRowHeight
        return min(measuredHeight, Self.attachmentTrayMaxHeight)
    }

    /// Matches `InputAttachmentGridView`: a 64pt chip, 6pt top clearance for
    /// its remove affordance, and 8pt between rows. Two complete rows are
    /// visible; further rows are reachable by scrolling the tray.
    private static let attachmentTrayOneRowHeight: CGFloat = 70
    private static let attachmentTrayMaxHeight: CGFloat = 142

    /// Attachment grid extracted to help the Swift type-checker.
    @ViewBuilder
    private var inputAttachmentGrid: some View {
        InputAttachmentGridView(
            attachments: vm.attachments,
            loadingVideoCount: vm.loadingVideoCount,
            onRemove: { attachment in vm.removeAttachment(attachment) },
            onMove: { fromID, toID in
                withAnimation(.easeInOut(duration: 0.2)) {
                    vm.moveAttachment(fromID: fromID, toID: toID)
                }
            }
        )
    }

    /// Button style for slash menu items — shows highlight on press.
    private struct SlashMenuButtonStyle: ButtonStyle {
        let isSelected: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background((isSelected || configuration.isPressed) ? Color.accentColor : Color.clear)
        }
    }

    /// Single row in the slash command menu.
    private struct SlashCommandRow: View {
        let cmd: AIChatViewModel.SlashCommand
        let isSelected: Bool
        let memoryEnabled: Bool
        var thinkingLevel: ThinkingLevel = .off
        var thinkingSupported: Bool = true
        var thinkingAutomatic: Bool = false
        var thinkingCanTurnOff: Bool = true
        var availableLevels: [ThinkingLevel] = ThinkingLevel.allCases
        /// Latest server-reported context size for the active session. This is
        /// deliberately sourced from `sessionTokenStats`, the same value used
        /// by the Token Usage sheet, rather than a character estimate.
        var contextTokens: Int = 0
        var contextWindow: Int?
        var onSetThinkingLevel: ((ThinkingLevel) -> Void)?
        var onToggleThinking: (() -> Void)?

        var body: some View {
            HStack(spacing: 8) {
                // Label area — tap to toggle thinking on/off and dismiss
                HStack(spacing: 8) {
                    Group {
                        if cmd.id == "thinking" {
                            Image(systemName: "brain.head.profile")
                                .font(.system(size: 16, weight: .semibold))
                        } else {
                            Image(systemName: cmd.icon)
                                .font(.system(size: 14, weight: .medium))
                        }
                    }
                    .foregroundStyle(thinkingIconColor)
                    .frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        let isThinkingActive = cmd.id == "thinking" && (thinkingLevel.isEnabled || thinkingAutomatic) && thinkingSupported
                        let titleColor: Color = isThinkingActive
                            ? .purple : (isSelected ? .white : ChatColors.primaryText)
                        let subtitleText = cmd.id == "thinking" && thinkingAutomatic
                            ? "由模型自动控制思考"
                            : ((cmd.id == "thinking" && !thinkingSupported) ? "当前模型不支持"
                               : ((cmd.id == "thinking" && !thinkingCanTurnOff) ? "思考始终开启，可调节强度" : cmd.subtitle))
                        let subtitleColor: Color = (cmd.id == "thinking" && !thinkingSupported)
                            ? .secondary
                            : (isThinkingActive ? .purple.opacity(0.7) : (isSelected ? .white.opacity(0.7) : ChatColors.secondaryText))
                        // [T-slash-picker-product-rules] Title + subtitle
                        // each clamped to a single line. Long skill names
                        // and descriptions used to wrap and pump the row
                        // height past 60pt, which then snowballed into a
                        // multi-screen picker.
                        Text((cmd.isSkill || cmd.isMCP) ? "/\(cmd.title)" : cmd.displayTitle)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(titleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .allowsHitTesting(cmd.id == "thinking")
                .onTapGesture { onToggleThinking?() }
                if cmd.id == "compact", let contextWindow, contextWindow > 0 {
                    ContextUsageIndicator(
                        usedTokens: contextTokens,
                        contextWindow: contextWindow,
                        isSelected: isSelected
                    )
                }
                if cmd.id == "memory" {
                    Image(systemName: memoryEnabled ? "checkmark.circle.fill" : "slash.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(memoryEnabled ? (isSelected ? .white : .green) : (isSelected ? .white.opacity(0.6) : .secondary))
                }
                if cmd.id == "thinking" && thinkingAutomatic {
                    Text("自动")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.purple)
                } else if cmd.id == "thinking" && thinkingSupported {
                    thinkingLevelPicker
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
        }

        private var thinkingIconColor: Color {
            guard cmd.id == "thinking" else {
                return isSelected ? .white.opacity(0.8) : ChatColors.secondaryText
            }
            if !thinkingSupported { return .secondary }
            return (thinkingLevel.isEnabled || thinkingAutomatic) ? .purple : (isSelected ? .white.opacity(0.8) : ChatColors.secondaryText)
        }

        /// Small, low-overhead context gauge shown on the Compact row. The
        /// trimmed circle uses a single shape layer and a one-shot spring, so
        /// updates remain cheap even while a response is streaming. A round
        /// line cap gives the progress head the requested soft "worm" feel.
        private struct ContextUsageIndicator: View {
            let usedTokens: Int
            let contextWindow: Int
            let isSelected: Bool
            @State private var animatedProgress = 0.0

            private var progress: Double {
                guard contextWindow > 0 else { return 0 }
                return min(max(Double(usedTokens) / Double(contextWindow), 0), 1)
            }

            var body: some View {
                HStack(spacing: 6) {
                    ZStack {
                        Circle()
                            .stroke((isSelected ? Color.white : ChatColors.secondaryText).opacity(0.18), lineWidth: 4)
                        Circle()
                            .trim(from: 0, to: animatedProgress)
                            .stroke(
                                AngularGradient(
                                    gradient: Gradient(colors: [
                                        .blue, .cyan, .purple, .pink, .orange, .blue
                                    ]),
                                    center: .center
                                ),
                                style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
                            )
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 29, height: 29)
                    .accessibilityHidden(true)

                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(formatted(usedTokens)) / \(formatted(contextWindow))")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(isSelected ? .white : ChatColors.primaryText)
                            .monospacedDigit()
                        Text(String(format: "%.1f%% 已用", progress * 100))
                            .font(.system(size: 9))
                            .foregroundStyle(isSelected ? .white.opacity(0.72) : ChatColors.secondaryText)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("上下文使用量")
                .accessibilityValue("\(formatted(usedTokens)) / \(formatted(contextWindow))，\(String(format: "%.1f%%", progress * 100))")
                .onAppear {
                    withAnimation(.spring(response: 0.72, dampingFraction: 0.88)) {
                        animatedProgress = progress
                    }
                }
                .onChange(of: progress) { newValue in
                    withAnimation(.spring(response: 0.72, dampingFraction: 0.88)) {
                        animatedProgress = newValue
                    }
                }
            }

            private func formatted(_ value: Int) -> String {
                if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
                if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
                return "\(value)"
            }
        }

        private var thinkingLevelPicker: some View {
            ThinkingIntensitySlider(
                levels: availableLevels,
                selectedLevel: thinkingLevel,
                onSelect: { onSetThinkingLevel?($0) }
            )
        }
    }

    /// Drag-selectable thinking control. The model only receives a new level
    /// when the gesture ends, which keeps provider configuration writes out of
    /// the drag's frame-by-frame update path.
    private struct ThinkingIntensitySlider: View {
        let levels: [ThinkingLevel]
        let selectedLevel: ThinkingLevel
        let onSelect: (ThinkingLevel) -> Void

        @State private var dragProgress: CGFloat?
        @State private var particlesVisible = false
        @State private var particlePhase: CGFloat = -0.2
        @State private var particleRun = 0

        private var selectedIndex: Int? {
            levels.firstIndex(of: selectedLevel)
        }

        private var restingProgress: CGFloat {
            guard let selectedIndex, levels.count > 1 else {
                return selectedLevel.isEnabled ? 1 : 0
            }
            return CGFloat(selectedIndex) / CGFloat(levels.count - 1)
        }

        private var displayProgress: CGFloat {
            min(max(dragProgress ?? restingProgress, 0), 1)
        }

        private var visibleLabel: String {
            selectedLevel.isEnabled ? selectedLevel.displayName : "关闭"
        }

        var body: some View {
            HStack(spacing: 6) {
                Text(visibleLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(selectedLevel.isEnabled ? .purple : .secondary)
                    .frame(width: 28, alignment: .trailing)

                GeometryReader { proxy in
                    let width = proxy.size.width
                    let trackHeight: CGFloat = 18
                    let thumbDiameter: CGFloat = 22
                    let thumbX = thumbDiameter / 2 + displayProgress * (width - thumbDiameter)
                    let trackY = (thumbDiameter - trackHeight) / 2
                    let fillWidth = (selectedLevel.isEnabled || dragProgress != nil)
                        ? max(trackHeight, thumbX)
                        : 0

                    ZStack(alignment: .topLeading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.14))
                            .frame(width: width, height: trackHeight)
                            .offset(y: trackY)

                        Capsule()
                            .fill(Color.purple)
                            .frame(width: fillWidth, height: trackHeight)
                            .offset(y: trackY)

                        if particlesVisible, fillWidth > thumbDiameter {
                            ThinkingSliderParticles(
                                phase: particlePhase,
                                width: max(fillWidth - thumbDiameter, 0),
                                height: trackHeight
                            )
                            .frame(width: max(fillWidth - thumbDiameter, 0), height: trackHeight)
                            .clipShape(Capsule())
                            .offset(x: thumbDiameter / 2, y: trackY)
                            .allowsHitTesting(false)
                        }

                        Circle()
                            .fill(.white)
                            .frame(width: thumbDiameter, height: thumbDiameter)
                            .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                            .position(x: thumbX, y: thumbDiameter / 2)
                    }
                    .frame(width: width, height: thumbDiameter, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                dragProgress = normalizedProgress(value.location.x, width: width)
                            }
                            .onEnded { value in
                                let progress = normalizedProgress(value.location.x, width: width)
                                let level = level(for: progress)
                                dragProgress = nil
                                onSelect(level)
                                if let maxLevel = levels.last, level == maxLevel {
                                    triggerMaxParticles()
                                }
                            }
                    )
                }
                .frame(width: 136, height: 26)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("思考过程强度")
            .accessibilityValue(visibleLabel)
            .accessibilityAdjustableAction { direction in
                guard !levels.isEmpty else { return }
                let current = selectedIndex ?? 0
                let next: Int
                switch direction {
                case .increment: next = min(current + 1, levels.count - 1)
                case .decrement: next = max(current - 1, 0)
                @unknown default: return
                }
                let level = levels[next]
                onSelect(level)
                if let maxLevel = levels.last, level == maxLevel {
                    triggerMaxParticles()
                }
            }
            .task(id: particleRun) {
                guard particlesVisible else { return }
                try? await Task.sleep(nanoseconds: 3_200_000_000)
                guard !Task.isCancelled else { return }
                particlesVisible = false
            }
        }

        private func normalizedProgress(_ x: CGFloat, width: CGFloat) -> CGFloat {
            guard width > 26 else { return 0 }
            return min(max((x - 13) / (width - 26), 0), 1)
        }

        private func level(for progress: CGFloat) -> ThinkingLevel {
            guard levels.count > 1 else { return levels.first ?? .medium }
            let index = Int((progress * CGFloat(levels.count - 1)).rounded())
            return levels[min(max(index, 0), levels.count - 1)]
        }

        private func triggerMaxParticles() {
            particlesVisible = true
            particlePhase = -0.2
            particleRun += 1
            withAnimation(.linear(duration: 1.05).repeatForever(autoreverses: false)) {
                particlePhase = 1.2
            }
        }
    }

    /// Small white dots that drift and bounce only while the maximum-intensity
    /// effect is active. Keeping this as a separate View avoids re-evaluating
    /// the whole slash-command row for every animation frame.
    private struct ThinkingSliderParticles: View {
        let phase: CGFloat
        let width: CGFloat
        let height: CGFloat

        var body: some View {
            ZStack(alignment: .leading) {
                ForEach(0..<7, id: \.self) { index in
                    let travel = wrappedPhase(phase + CGFloat(index) * 0.17)
                    Circle()
                        .fill(.white.opacity(0.82 - Double(index % 3) * 0.12))
                        .frame(width: index.isMultiple(of: 3) ? 4 : 3,
                               height: index.isMultiple(of: 3) ? 4 : 3)
                        .offset(x: travel * width, y: bounce(for: travel, index: index))
                }
            }
            .frame(width: width, height: height, alignment: .leading)
        }

        private func wrappedPhase(_ value: CGFloat) -> CGFloat {
            let remainder = value.truncatingRemainder(dividingBy: 1)
            return remainder < 0 ? remainder + 1 : remainder
        }

        private func bounce(for travel: CGFloat, index: Int) -> CGFloat {
            let direction: CGFloat = index.isMultiple(of: 2) ? 1 : -1
            return CGFloat(sin(Double(travel * .pi))) * 4 * direction
        }
    }

    private var canSend: Bool {
        let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ready = vm.isReady
        // [T-ios-photo-pick-placeholder] Block sending while any picked photo is
        // still loading. Only count `.ready` attachments as sendable content, so
        // a composer holding ONLY failed/loading chips (and no text) can't send.
        let hasReadyAttachment = vm.attachments.contains { $0.loadState == .ready }
        return ready && !vm.hasLoadingAttachments && (hasText || hasReadyAttachment)
    }

    private var canEnqueue: Bool {
        vm.isProcessing && !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Determines the send glyph independently of readiness: a draft always
    /// remains an upward-arrow action, while the waveform appears only when
    /// the composer is genuinely empty.
    private var hasComposerContent: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.attachments.isEmpty
    }

    /// Whether the composer actually holds something worth moving to another
    /// session — non-blank text or at least one attachment. Gates the
    /// "Move to…" pill so it never appears over an empty composer.
    private var hasMovableShareContent: Bool {
        !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !vm.attachments.isEmpty
    }


    private func performEnqueue() {
        vm.composerWillSend.send()
        // Dismiss the software keyboard on enqueue. With a hardware keyboard,
        // keep focus so the user can continue typing the next candidate.
        if GCKeyboard.coalesced == nil {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        resolveComposerSendAttempt { vm.enqueuePrompt(onAccepted: $0) }
        // [inline-voice] Enqueue consumed the text — clear the voice transcript
        // too, otherwise it lingers in the panel (the "residual after swipe-send"
        // bug). performSend already does this; the enqueue path (taken while the
        // agent is processing) was missing it.
        if voiceInputActive {
            voiceVM.clearAndRearm()
        }
    }

    /// Dismiss keyboard (commit dictation/marked text) before sending.
    private func performSend() {
        // Intercept slash commands — execute instead of sending to LLM
        if vm.tryExecuteInputAsSlashCommand() { return }

        zeLogger.info("🔑DRAFT performSend vm=\(vm.vmInstanceId) vm.sessionId=\(vm.sessionId ?? "nil") draftId=\(draftId ?? "nil") inputText='\(String(vm.inputText.prefix(50)))' isProcessing=\(vm.isProcessing)")
        // Keep SwiftUI focus when a hardware keyboard is connected — dropping
        // it would force the user to tap the field again before typing the
        // next message. With only the software keyboard, clear focus and
        // dismiss it so the @FocusState binding stays in sync.
        let hasHardwareKeyboard = GCKeyboard.coalesced != nil
        vm.composerWillSend.send()
        if !hasHardwareKeyboard {
            inputFocused = false
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        // Stop recording and clear recognized text so it doesn't linger after send
        if speechManager.state == .recording {
            speechManager.stopRecording()
        }
        speechManager.recognizedText = ""
        lastRecognizedLength = 0
        hasInjectedShareContent = false
        // Send FIRST while inputText still holds the recognized text. Clearing the
        // voice transcript here (clearAndRearm) mirrors "" into inputText via the
        // onChange binding, so doing it before send() left send() with empty text
        // → "send() GUARD FAILED" and nothing was sent. send() consumes and clears
        // inputText itself; we re-arm voice listening only AFTER it has run.
        resolveComposerSendAttempt { vm.send(onAccepted: $0) }
        // [inline-voice] Stay in voice mode after sending — clear the recognized
        // text and re-arm listening for the next utterance (close with ✕).
        if voiceInputActive {
            voiceVM.clearAndRearm()
        }
    }

    private func resolveComposerSendAttempt(_ submit: (@escaping (UUID) -> Void) -> Void) {
        var accepted = false
        submit { id in
            accepted = true
            vm.composerDidResolveSend.send(id)
        }
        if !accepted { vm.composerDidResolveSend.send(nil) }
    }

    /// Whether the floating tool preview is visible.
    private var hasFloatingPreview: Bool {
        hasAnyToolBlocks && (toolStatusBarEnabled || toolPreviewEnabled)
    }

    /// Max content width — unconstrained in compact (portrait iPhone),
    /// capped in regular (landscape / iPad) for readability.
    private var maxContentWidth: CGFloat? {
        hSizeClass == .regular ? 900 : nil
    }

}

// MARK: - Provider Import Prompt

/// Presents the import-vs-attach choice for a shared/opened Provider-export
/// JSON, plus a result alert. Extracted from AIChatView.body so the (already
/// large) body's type-checker stays cheap. [T-ios-json-open-provider-import-prompt]
private struct ProviderImportPromptModifier: ViewModifier {
    @Binding var pending: AIChatView.PendingProviderImport?
    @Binding var result: String?
    let onImport: (AIChatView.PendingProviderImport) -> Void
    let onAttach: (AIChatView.PendingProviderImport) -> Void
    let onCancel: (AIChatView.PendingProviderImport) -> Void
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content
            // [T-ios-provider-import-prompt-bottom-sheet] Use a real bottom
            // sheet, not .confirmationDialog. On iPad / regular width SwiftUI
            // renders .confirmationDialog (and a UIAlertController .actionSheet)
            // as a SOURCE-ANCHORED POPOVER; with no anchor it floats a centered
            // rounded card over the messages — the "not a system dialog" look
            // the user reported. A `.sheet` with detents is a genuine
            // bottom-pinned sheet on BOTH iPhone and iPad.
            .sheet(item: $pending, onDismiss: onDismiss) { item in
                ProviderImportSheet(
                    onImport: {
                        pending = nil
                        onImport(item)
                    },
                    onAttach: {
                        pending = nil
                        onAttach(item)
                    },
                    onCancel: {
                        pending = nil
                        onCancel(item)
                    }
                )
            }
            .alert(
                String(localized: "Provider Import"),
                isPresented: Binding(
                    get: { result != nil },
                    set: { if !$0 { result = nil } }
                )
            ) {
                Button(String(localized: "OK"), role: .cancel) { result = nil }
            } message: {
                Text(result ?? "")
            }
    }
}

// MARK: - Provider Import Bottom Sheet

/// Bottom sheet offering "Import as Provider" vs "Add as Chat Attachment" for a
/// shared/opened Provider-export JSON. A real sheet (not .confirmationDialog)
/// so it pins to the bottom on iPad too, instead of floating a centered popover
/// card. [T-ios-provider-import-prompt-bottom-sheet]
private struct ProviderImportSheet: View {
    let onImport: () -> Void
    let onAttach: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: "doc.badge.gearshape")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                    .padding(.top, 8)
                Text(String(localized: "Provider Configuration Detected"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text(String(localized: "This JSON file looks like an exported provider configuration. Import it as a new provider, or add it to the chat as a file attachment?"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 10) {
                Button(action: onImport) {
                    Text(String(localized: "Import as Provider"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(action: onAttach) {
                    Text(String(localized: "Add as Chat Attachment"))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button(role: .cancel, action: onCancel) {
                    Text(String(localized: "Cancel"))
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }
        }
        .padding(24)
        .presentationDetents([.height(360), .medium])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Swipe-to-Send Hint

/// Floating "send arrow + Release to send" hint shown while the user is
/// dragging the input bar upward. Extracted out of `inputBar` because
/// inlining `.overlay { HStack { … } .offset(…).animation(…) }` deepens
/// SwiftUI's already-fragile generic chain on `inputBar.body` and crashes
/// the runtime type-metadata decoder via deep recursion
/// (`swift_getTypeByMangledName...`). Keeping the overlay as a single named
/// struct lets the parent's generic signature collapse to one slot.
///
/// - `progress` 0...1: drag distance as a fraction of the send threshold.
///   Arrow opacity = `min(1, progress * 1.4)`. Capsule opacity ramps in
///   over `[0.4, 0.8]` so it reaches full opacity exactly at the arming
///   fraction (`kSendSwipeArmFraction = 0.8`), where the haptic tick
///   fires and lifting the finger sends.
/// - `armFraction`: the threshold at which release fires send. Drives the
///   spring "pop" animation so the visual confirmation matches behavior.
/// - `location`: live fingertip position in the input bar's coordinate
///   space. The hint sits ~60pt above the finger (about one thumb-tip).

// MARK: - Nav Bar Modifiers

// BEGIN ProviderChatChrome
private struct ChatToolbarSideGlass: ViewModifier {
    let isCircle: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        // Reserve room inside the toolbar item for the drop shadow, then clip
        // the glass to the control shape so the legacy Metal lens cannot paint
        // its spill (a horizontal band) beside the control.
        let inset: CGFloat = 3
        let shape = isCircle ? AnyShape(Circle()) : AnyShape(Capsule())
        return content
            .padding(-inset)
            .modifier(ChatNavigationGlassSurface(isCircle: isCircle, usesLegacyRefraction: true))
            .clipShape(shape)
            .compositingGroup()
            // Same drop shadow as ChatLegacyGlassSurface, scaled for a 44pt
            // control: only the larger centered surfaces carry the full
            // radius-10 shadow without it reading as a halo.
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.18 : 0.10),
                    radius: 5, x: 0, y: 2)
            .padding(inset)
    }
}

/// One native glass surface per control/group. Equal width and height make
/// the leading surface circular; the two trailing controls share one capsule.
private struct ChatNavigationGlassSurface: ViewModifier {
    var isCircle = false
    // Avatar presses use the Button; native glass interaction is optional.
    var isInteractive = true
    var usesLegacyRefraction = false

    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            if isCircle {
                content.glassEffect(.regular.interactive(isInteractive), in: Circle())
                    .background(ChatNativeGlassMarker(shape: "circle").allowsHitTesting(false))
            } else {
                content.glassEffect(.regular.interactive(isInteractive), in: Capsule())
                    .background(ChatNativeGlassMarker(shape: "capsule").allowsHitTesting(false))
            }
        } else {
            materialFallback(content)
        }
        #else
        materialFallback(content)
        #endif
    }

    @ViewBuilder
    private func materialFallback(_ content: Content) -> some View {
        if isCircle {
            content.background(ChatLegacyGlassSurface(shape: Circle(), usesRefraction: usesLegacyRefraction))
                .background(ChatNativeGlassMarker(shape: "circle", native: false).allowsHitTesting(false))
        } else {
            content.background(ChatLegacyGlassSurface(shape: Capsule(), usesRefraction: usesLegacyRefraction))
                .background(ChatNativeGlassMarker(shape: "capsule", native: false).allowsHitTesting(false))
        }
    }
}

private struct ChatLegacyGlassSurface<S: InsettableShape>: View {
    let shape: S
    let usesRefraction: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let dark = colorScheme == .dark
        ZStack {
            if reduceTransparency {
                shape.fill(Color(uiColor: .secondarySystemBackground))
            } else if !usesRefraction {
                ChatLegacySystemMaterial()
            } else if scenePhase == .active, MTLCreateSystemDefaultDevice() != nil {
                ChatLegacyRefractiveGlass().clipShape(shape)
                shape.strokeBorder(LinearGradient(stops: [
                    .init(color: .white.opacity(dark ? 0.62 : 0.78), location: 0),
                    .init(color: .clear, location: 0.32)
                ], startPoint: .top, endPoint: .bottom), lineWidth: 0.5)
            } else {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.white.opacity(dark ? 0.06 : 0.10))
                shape.fill(LinearGradient(stops: [
                    .init(color: .white.opacity(dark ? 0.14 : 0.18), location: 0),
                    .init(color: .clear, location: 0.45),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom))
            }
            shape.strokeBorder(LinearGradient(colors: [
                .white.opacity(dark ? 0.35 : 0.55),
                .white.opacity(dark ? 0.08 : 0.12)
            ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1)
        }
        .shadow(color: .black.opacity(dark ? 0.18 : 0.10), radius: 10, x: 0, y: 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

final class ChatLegacyMaterialEffectView: UIVisualEffectView {
    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }
}

private struct ChatLegacySystemMaterial: UIViewRepresentable {
    func makeUIView(context: Context) -> ChatLegacyMaterialEffectView {
        let view = ChatLegacyMaterialEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        view.clipsToBounds = true
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: ChatLegacyMaterialEffectView, context: Context) {
        view.overrideUserInterfaceStyle = context.environment.colorScheme == .dark ? .dark : .light
    }
}

private struct ChatLegacyRefractiveGlass: UIViewRepresentable {
    func makeUIView(context: Context) -> OpenGlassView {
        let view = OpenGlassView(configuration: .clear)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }
    func updateUIView(_ view: OpenGlassView, context: Context) {
        var configuration = GlassConfiguration.clear
        configuration.cornerRadius = 10_000 // engine clamps to half the short side
        configuration.refractionStrength = 0.95
        configuration.blurRadius = 4
        configuration.chromeStrength = 0.12
        configuration.glassTintStrength = context.environment.colorScheme == .dark ? 0.22 : 0.16
        configuration.physicsMode = .none
        view.configuration = configuration
    }
}

private struct ChatHeaderButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            configuration.label
                .overlay(Capsule().fill(.white.opacity(configuration.isPressed ? 0.12 : 0))
                    .allowsHitTesting(false))
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.8),
                           value: configuration.isPressed)
        }
    }
}

private struct ChatNativeGlassMarker: UIViewRepresentable {
    let shape: String
    var native = true
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--verify-soul-avatar") {
            view.accessibilityIdentifier = (native ? "chat.nativeGlass." : "chat.fallbackGlass.") + shape
        }
        #endif
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

/// A theme-colored opacity gradient fades the conversation without blurring
/// its glyphs. Native glass is applied only to the individual controls.
private final class ChatProgressiveFrostView: UIView {
    private let fade = CAGradientLayer()
    private var lastBottom: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        accessibilityIdentifier = "chat-progressive-frost"
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        layout(barBottom: lastBottom, reduceTransparency: UIAccessibility.isReduceTransparencyEnabled)
    }

    func layout(barBottom: CGFloat, reduceTransparency: Bool) {
        lastBottom = barBottom
        guard window != nil, superview != nil else { return }
        // The frame starts at the window top and ends at the native
        // navigation controls' centerline in window coordinates.
        // Only scrolling content ABOVE that line fades. The controls and
        // avatar are separate siblings, so their own opacity is unchanged.
        let height = max(1, bounds.height)
        let color = UIColor.systemBackground.resolvedColor(with: traitCollection)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        fade.startPoint = CGPoint(x: 0.5, y: 0)
        fade.endPoint = CGPoint(x: 0.5, y: 1)
        fade.colors = [1.0, 0.98, 0.75, 0.0].map { color.withAlphaComponent(CGFloat($0)).cgColor }
        fade.locations = [0, 0.4, 0.72, 1]
        if fade.superlayer == nil { layer.addSublayer(fade) }
        CATransaction.commit()
    }
}

#if DEBUG
/// Observes the real touch sequence without recognizing, cancelling, delaying,
/// invoking an action, changing hit testing, or repairing presentation.
@MainActor
private enum ChatSoulTapEvidence {
    private static var enabled: Bool {
        ProcessInfo.processInfo.arguments.contains("--verify-soul-avatar")
    }
    private static weak var badge: UIView?
    private static weak var observedWindow: UIWindow?
    static weak var target: UIView?
    private static var events: [[String: Any]] = []
    private static var sequence = 0
    private static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("chat-verification/avatar-tap-events.json")

    static func install(on view: UIView) {
        guard enabled else { return }
        badge = view
        _ = installEventHook
        let observer = ChatSoulTouchObserver(target: nil, action: nil)
        observer.cancelsTouchesInView = false
        observer.delaysTouchesBegan = false
        observer.delaysTouchesEnded = false
        view.addGestureRecognizer(observer)
        record("observer.installed")
    }

    private static let installEventHook: Void = {
        let originalSelector = #selector(UIWindow.sendEvent(_:))
        let observedSelector = #selector(UIWindow.chatSoulObservedEvent(_:))
        guard let original = class_getInstanceMethod(UIWindow.self, originalSelector),
              let observed = class_getInstanceMethod(UIWindow.self, observedSelector) else { return }
        if class_addMethod(UIWindow.self, originalSelector, method_getImplementation(observed),
                           method_getTypeEncoding(observed)) {
            class_replaceMethod(UIWindow.self, observedSelector, method_getImplementation(original),
                                method_getTypeEncoding(original))
        } else {
            method_exchangeImplementations(original, observed)
        }
    }()

    static func windowEvent(_ event: UIEvent, in window: UIWindow) {
        guard enabled, badge?.window === window, event.type == .touches,
              let touches = event.allTouches else { return }
        observedWindow = window
        for touch in touches where touch.phase == .began || touch.phase == .ended || touch.phase == .cancelled {
            self.touch("window.\(touch.phase.rawValue)", touches: [touch], event: event)
        }
    }

    static func path(_ start: UIView?) -> [String] {
        var result: [String] = []
        var current = start
        while let view = current {
            result.append("\(type(of: view)) \(view.accessibilityIdentifier ?? "")")
            current = view.superview
        }
        return result
    }

    private static func rect(_ view: UIView, in window: UIWindow) -> [CGFloat] {
        let r = view.convert(view.bounds, to: window)
        return [r.minX, r.minY, r.width, r.height]
    }

    static func record(_ name: String, details: [String: Any] = [:]) {
        guard enabled else { return }
        sequence += 1
        var row = details
        row["event"] = name
        row["sequence"] = sequence
        row["uptime"] = ProcessInfo.processInfo.systemUptime
        if let window = badge?.window ?? observedWindow {
            if let badge { row["badgeFrame"] = rect(badge, in: window) }
            if let target, target.window === window {
                row["avatarLabelFrame"] = rect(target, in: window)
            }
            var controllers: [[String: Any]] = []
            func walk(_ controller: UIViewController) {
                controllers.append(["type": String(describing: type(of: controller)),
                                    "presented": controller.presentedViewController.map { String(describing: type(of: $0)) } ?? "nil",
                                    "viewInWindow": controller.viewIfLoaded?.window === window])
                for child in controller.children { walk(child) }
                if let presented = controller.presentedViewController { walk(presented) }
            }
            if let root = window.rootViewController { walk(root) }
            row["controllers"] = controllers
        }
        events.append(row)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: events, options: [.prettyPrinted, .sortedKeys])
                .write(to: url, options: .atomic)
        } catch {
            print("[ChatSoulTapEvidence] write failed: \(error)")
        }
    }

    static func touch(_ phase: String, touches: Set<UITouch>, event: UIEvent) {
        guard enabled, let badge, let window = badge.window else { return }
        for touch in touches {
            let point = touch.location(in: window)
            var details: [String: Any] = [
                "touchID": String(describing: ObjectIdentifier(touch)),
                "touchTimestamp": touch.timestamp, "point": [point.x, point.y],
                "deliveredIntoBadge": touch.view?.isDescendant(of: badge) == true,
                "deliveredHitPath": path(touch.view), "eventType": event.type.rawValue
            ]
            if let target, target.window === window {
                let local = target.convert(point, from: window)
                let center = CGPoint(x: target.bounds.midX, y: target.bounds.midY)
                let radius = min(target.bounds.width, target.bounds.height) / 2
                details["insideAvatarLabelCircle"] = hypot(local.x - center.x, local.y - center.y) <= radius
            }
            var gestures: [[String: Any]] = []
            var current = touch.view
            while let view = current {
                for gesture in view.gestureRecognizers ?? [] {
                    gestures.append(["type": String(describing: type(of: gesture)),
                                     "state": gesture.state.rawValue, "enabled": gesture.isEnabled,
                                     "view": String(describing: type(of: view))])
                }
                current = view.superview
            }
            details["gestures"] = gestures
            // Include the actual target-area views, not just badge ancestry.
            func targets(_ view: UIView) -> [[String: Any]] {
                let local = view.convert(point, from: window)
                var result: [[String: Any]] = []
                if view.bounds.contains(local) {
                    result.append(["type": String(describing: type(of: view)),
                                   "frame": rect(view, in: window),
                                   "interactive": view.isUserInteractionEnabled,
                                   "hidden": view.isHidden, "alpha": view.alpha])
                }
                return result + view.subviews.flatMap(targets)
            }
            details["viewsAtTouchInBadge"] = targets(badge)
            record("touch." + phase, details: details)
        }
    }
}

@MainActor
private final class ChatSoulTouchObserver: UIGestureRecognizer {
    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        ChatSoulTapEvidence.touch("began", touches: touches, event: event)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        ChatSoulTapEvidence.touch("ended", touches: touches, event: event)
        state = .failed
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            ChatSoulTapEvidence.record("touch.afterDispatch")
        }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        ChatSoulTapEvidence.touch("cancelled", touches: touches, event: event)
        state = .failed
    }
}

extension UIWindow {
    @objc fileprivate func chatSoulObservedEvent(_ event: UIEvent) {
        ChatSoulTapEvidence.windowEvent(event, in: self)
        chatSoulObservedEvent(event)
    }
}

private struct ChatSoulTapTargetMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        if ProcessInfo.processInfo.arguments.contains("--verify-soul-avatar") {
            ChatSoulTapEvidence.target = view
        }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}
#endif

/// Root-hosted headers can draw above NavigationStack while SwiftUI's hit test
/// still selects its transparent bar. Redirect only that bar's otherwise empty
/// header region, after UIKit has chosen a target, without moving either host.
@MainActor
final class ChatHeaderHitRouting {
    private static var windowKey: UInt8 = 0
    private weak var window: UIWindow?
    private weak var badge: UIView?
    private weak var navigation: UINavigationController?
    private weak var item: UINavigationItem?

    private static let installWindowHook: Void = {
        let originalSelector = #selector(UIWindow.hitTest(_:with:))
        let routedSelector = #selector(UIWindow.chatHeaderHitTest(_:with:))
        guard let original = class_getInstanceMethod(UIWindow.self, originalSelector),
              let routed = class_getInstanceMethod(UIWindow.self, routedSelector) else { return }
        // Do not exchange an inherited UIView implementation: only UIWindow
        // should be hooked, and every unregistered window keeps UIKit's result.
        if class_addMethod(UIWindow.self, originalSelector, method_getImplementation(routed),
                           method_getTypeEncoding(routed)) {
            class_replaceMethod(UIWindow.self, routedSelector, method_getImplementation(original),
                                method_getTypeEncoding(original))
        } else {
            method_exchangeImplementations(original, routed)
        }
    }()

    func install(badge: UIView, navigation: UINavigationController, item: UINavigationItem?) {
        guard let window = badge.window, window === navigation.view.window else {
            remove()
            return
        }
        if self.window !== window { remove() }
        _ = Self.installWindowHook
        self.window = window
        self.badge = badge
        self.navigation = navigation
        self.item = item
        objc_setAssociatedObject(window, &Self.windowKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func remove() {
        if let window, Self.route(in: window) === self {
            objc_setAssociatedObject(window, &Self.windowKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        window = nil
        badge = nil
        navigation = nil
        item = nil
    }

    fileprivate static func route(in window: UIWindow) -> ChatHeaderHitRouting? {
        objc_getAssociatedObject(window, &windowKey) as? ChatHeaderHitRouting
    }

    static func isActive(in window: UIWindow, badge: UIView, bar: UINavigationBar) -> Bool {
        guard let route = route(in: window) else { return false }
        return route.badge === badge && route.navigation?.navigationBar === bar && route.isCurrent
    }

    private var isCurrent: Bool {
        guard let window, let badge, let navigation, let item else { return false }
        guard badge.window === window, navigation.view.window === window,
              badge.superview === window.rootViewController?.view,
              navigation.topViewController?.navigationItem === item,
              navigation.navigationBar.topItem === item else { return false }
        // Presentations may leave part of the chat bar exposed. Do not give
        // that exposed area a new action while a sheet or menu owns the UI.
        var owner: UIViewController? = navigation
        while let controller = owner {
            if controller.presentedViewController != nil { return false }
            owner = controller.parent
        }
        return true
    }

    fileprivate func target(at point: CGPoint, event: UIEvent?, original: UIView?) -> UIView? {
        guard isCurrent, let window, let badge, let bar = navigation?.navigationBar,
              let original, original.isDescendant(of: bar) else { return original }
        // A sheet, menu or another navigation stack already wins above: its
        // target never enters this bar subtree. Within this bar, preserve native
        // controls (including their expanded hit targets) before trying the badge.
        var ancestor: UIView? = original
        while let view = ancestor, view !== bar {
            // The empty principal title also has a UIKit control wrapper. It
            // belongs to the replaced title, not to a leading/trailing action.
            let wrapsTitle = bar.topItem?.titleView?.isDescendant(of: view) == true
            if view is UIControl && !wrapsTitle { return original }
            ancestor = view.superview
        }
        let controls = (bar.topItem?.leftBarButtonItems ?? []) + (bar.topItem?.rightBarButtonItems ?? [])
        for control in controls {
            guard let view = control.customView else { continue }
            if original.isDescendant(of: view) || view.convert(view.bounds, to: window).contains(point) {
                return original
            }
        }
        let local = badge.convert(point, from: window)
        guard badge.point(inside: local, with: event) else { return original }
        return badge.hitTest(local, with: event) ?? original
    }
}

extension UIWindow {
    @objc fileprivate func chatHeaderHitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        // Calls the original implementation after the one-time exchange.
        let original = chatHeaderHitTest(point, with: event)
        guard let route = ChatHeaderHitRouting.route(in: self) else { return original }
        return route.target(at: point, event: event, original: original)
    }
}

private struct ChatNavigationHeaderKey: Equatable {
    let avatarSize: CGFloat
    let activityText: String?
    let soulName: String
    let providerIdentity: String
    let titleLocked: Bool
    let viewportWidth: CGFloat
    /// The avatar's tap celebration deadline is a real badge input; without
    /// it the gated host would ignore a new tap. The fallback pulse likewise
    /// animates a capsule inside the badge.
    let celebration: Date?
    let fallbackPulse: Double
    /// The effective interface style is a real badge input: the avatar's
    /// idle poster and the provider capsule's glass are synthesized from
    /// the current theme. Without it a light/dark switch leaves the gated
    /// host on the previous appearance until the page is rebuilt.
    let colorScheme: ColorScheme
    // The badge host captures EnvironmentValues; active must reach its avatar
    // and activity capsule even when every display field stayed unchanged.
    let scenePhase: ScenePhase
}

private struct ChatSearchHeaderBounds {
    let bottom: CGFloat
    let windowOriginY: CGFloat
    let barBottomInWindow: CGFloat
    let focusHeader: ChatSearchFocusHeader

    func differs(from previous: Self?) -> Bool {
        guard let previous else { return true }
        return abs(bottom - previous.bottom) > 0.5
            || abs(windowOriginY - previous.windowOriginY) > 0.5
            || abs(barBottomInWindow - previous.barBottomInWindow) > 0.5
    }
}

private struct NavBarStyleModifier: ViewModifier {
    @Binding var topSafeAreaInset: CGFloat
    var providerBadge: AnyView? = nil
    var headerSize: CGSize? = nil
    var headerKey: ChatNavigationHeaderKey? = nil
    var onHeaderOverflow: ((CGFloat) -> Void)? = nil
    var onSearchHeaderBounds: ((ChatSearchHeaderBounds?) -> Void)? = nil
    var searchOverlay: AnyView? = nil

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) { searchOverlay }
            .background(ChatNavigationBarAppearance(providerBadge: providerBadge,
                                                    headerSize: headerSize,
                                                    headerKey: headerKey,
                                                    onHeaderOverflow: onHeaderOverflow,
                                                    onSearchHeaderBounds: onSearchHeaderBounds,
                                                    onTopInset: { value in
                if abs(topSafeAreaInset - value) > 0.5 { topSafeAreaInset = value }
            }))
            .ignoresSafeArea(.container, edges: .top)
            .toolbarBackground(.hidden, for: .navigationBar)
    }
}

/// Scope the separator change to this chat's navigation item. Never modify
/// UINavigationBar.appearance(), which would change settings and provider sheets.
private struct ChatNavigationBarAppearance: UIViewControllerRepresentable {
    var providerBadge: AnyView? = nil
    var headerSize: CGSize? = nil
    var headerKey: ChatNavigationHeaderKey? = nil
    var onHeaderOverflow: ((CGFloat) -> Void)? = nil
    var onSearchHeaderBounds: ((ChatSearchHeaderBounds?) -> Void)? = nil
    var onTopInset: ((CGFloat) -> Void)? = nil
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onTopInset = onTopInset
        controller.onHeaderOverflow = onHeaderOverflow
        controller.onSearchHeaderBounds = onSearchHeaderBounds
        controller.updateBadge(providerBadge.map { AnyView($0.environment(\.self, context.environment)) },
                               headerSize: headerSize,
                               headerKey: headerKey)
        controller.applyIfNeeded()
        controller.reportSearchHeaderBounds()
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.restore()
    }

    final class Controller: UIViewController {
        private weak var item: UINavigationItem?
        private var previousStandard: UINavigationBarAppearance?
        private var previousScroll: UINavigationBarAppearance?
        private var previousCompact: UINavigationBarAppearance?
        private var previousCompactScroll: UINavigationBarAppearance?
        private var installed: UINavigationBarAppearance?
        private var installedScroll: UINavigationBarAppearance?
        private var installedCompact: UINavigationBarAppearance?
        private var installedCompactScroll: UINavigationBarAppearance?
        private let frostedOverlay = ChatProgressiveFrostView(frame: .zero)
        private let headerHitRouting = ChatHeaderHitRouting()
        private var badgeHost: UIHostingController<AnyView>?
        private var badgeView: UIView? { badgeHost?.view }
        private var headerSize: CGSize?
        var onTopInset: ((CGFloat) -> Void)?
        var onHeaderOverflow: ((CGFloat) -> Void)?
        var onSearchHeaderBounds: ((ChatSearchHeaderBounds?) -> Void)?
        private var reportedSearchHeaderBounds: ChatSearchHeaderBounds?
        private let searchFocusHeader = ChatSearchFocusHeader()
        private var reportedHeaderOverflow: CGFloat = -1
        private var reportedTopInset: CGFloat = 0
        private var lastFrostFrame = CGRect.null
        private var lastHeaderKey: ChatNavigationHeaderKey?
        private var lastAppliedHeaderKey: ChatNavigationHeaderKey?
        /// A created/removed badge host or a changed header size must reach
        /// layoutHeader even when the display key is unchanged: the key gate
        /// skips keyboard/composer re-evaluation, not required host mounting.
        private var badgeLayoutNeedsUpdate = false

        func updateBadge(_ badge: AnyView?, headerSize: CGSize? = nil,
                         headerKey: ChatNavigationHeaderKey? = nil) {
            // [T-keyboard-hang] The chat body is re-evaluated for composer
            // state (inputBarHeight/softwareKeyboardVisible). This representable
            // used to re-root the badge hosting controller on every one of
            // those passes, re-laying a view that sits in the status-bar safe
            // area. Only the header's actual display inputs may do that.
            if let headerKey, headerKey == lastHeaderKey,
               headerSize == self.headerSize,
               (badge != nil) == (badgeHost != nil) {
                return
            }
            let badgePresenceChanged = (badge != nil) != (badgeHost != nil)
            let headerSizeChanged = self.headerSize != headerSize
            lastHeaderKey = headerKey
            self.headerSize = headerSize
            if badgePresenceChanged || headerSizeChanged {
                badgeLayoutNeedsUpdate = true
            }
            #if DEBUG
            KeyboardHangProbe.recordBadgeUpdate()
            #endif
            guard let badge else {
                headerHitRouting.remove()
                badgeHost?.willMove(toParent: nil)
                badgeHost?.view.removeFromSuperview()
                badgeHost?.removeFromParent()
                badgeHost = nil
                return
            }
            if let badgeHost {
                badgeHost.rootView = badge
            } else {
                // A controller owns the gesture bridge. Its parent is assigned
                // alongside the overlay view in layoutFrostedOverlay, never to
                // this representable whose own view lives in the chat subtree.
                let hosting = UIHostingController(rootView: badge)
                hosting.view.backgroundColor = .clear
                if #available(iOS 16.4, *) { hosting.safeAreaRegions = [] }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--verify-conversation-chat") {
                    hosting.view.accessibilityIdentifier = "chat.verify.providerBadge"
                    ChatSoulTapEvidence.install(on: hosting.view)
                }
                #endif
                badgeHost = hosting
            }
        }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }
        override func viewDidLoad() {
            super.viewDidLoad()
            NotificationCenter.default.addObserver(self, selector: #selector(refreshSearchHeaderLayout),
                                                   name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        @objc private func refreshSearchHeaderLayout() {
            guard let navigation = navigationController, item != nil else { return }
            layoutHeader(in: navigation)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyIfNeeded()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyIfNeeded()
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            guard let navigation = navigationController, item != nil else { return }
            layoutHeader(in: navigation)
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            restore()
        }

        private func layoutHeader(in navigation: UINavigationController) {
            layoutFrostedOverlay(in: navigation)
            if let badgeView {
                headerHitRouting.install(badge: badgeView, navigation: navigation, item: item)
            }
            reportSearchHeaderBounds()
        }

        func reportSearchHeaderBounds() {
            guard onSearchHeaderBounds != nil, item != nil, let window = viewIfLoaded?.window,
                  let bar = navigationController?.navigationBar, bar.window === window,
                  !bar.bounds.isEmpty, !view.bounds.isEmpty else { return }
            let barFrame = bar.convert(bar.bounds, to: window)
            var occlusion = barFrame
            if let badgeView, badgeView.window === window, !badgeView.isHidden {
                occlusion = occlusion.union(badgeView.convert(badgeView.bounds, to: window))
            }
            searchFocusHeader.bar = bar
            searchFocusHeader.badge = badgeView
            let measurement = ChatSearchHeaderBounds(
                bottom: view.convert(occlusion, from: window).maxY - view.bounds.minY,
                windowOriginY: view.convert(view.bounds.origin, to: window).y,
                barBottomInWindow: barFrame.maxY,
                focusHeader: searchFocusHeader)
            guard measurement.bottom.isFinite, measurement.windowOriginY.isFinite,
                  measurement.differs(from: reportedSearchHeaderBounds) else { return }
            reportedSearchHeaderBounds = measurement
            DispatchQueue.main.async { [weak self] in
                guard let self, self.reportedSearchHeaderBounds != nil else { return }
                self.onSearchHeaderBounds?(self.reportedSearchHeaderBounds)
            }
        }

        private func layoutFrostedOverlay(in navigation: UINavigationController) {
            let bar = navigation.navigationBar
            guard let host = bar.superview else { return }
            if frostedOverlay.superview !== host {
                frostedOverlay.removeFromSuperview()
                frostedOverlay.isUserInteractionEnabled = false
                frostedOverlay.accessibilityElementsHidden = true
                host.insertSubview(frostedOverlay, belowSubview: bar)
            } else if let overlayIndex = host.subviews.firstIndex(of: frostedOverlay),
                      let barIndex = host.subviews.firstIndex(of: bar),
                      overlayIndex + 1 != barIndex {
                // UIKit may reorder content after mounting the overlay.
                // Move only the fade, keeping it immediately below the bar.
                host.insertSubview(frostedOverlay, belowSubview: bar)
            }
            let barFrame = bar.convert(bar.bounds, to: host)
            let barBottom = barFrame.maxY
            let badgeFrame: CGRect
            if let headerSize {
                let width = min(headerSize.width, max(140, barFrame.width - 120))
                badgeFrame = CGRect(x: barFrame.midX - width / 2, y: barFrame.minY,
                                    width: width, height: headerSize.height)
            } else {
                badgeFrame = CGRect(x: barFrame.midX - 12, y: barBottom + 2, width: 24, height: 24)
            }
            // Account for first-cell spacing when anchoring below the badge.
            let overflow = badgeView == nil ? 0 : max(0, badgeFrame.maxY - barBottom - 8)
            if abs(reportedHeaderOverflow - overflow) > 0.5 {
                reportedHeaderOverflow = overflow
                DispatchQueue.main.async { [weak self] in self?.onHeaderOverflow?(overflow) }
            }
            if abs(reportedTopInset - barBottom) > 0.5 {
                reportedTopInset = barBottom
                DispatchQueue.main.async { [weak self] in self?.onTopInset?(barBottom) }
            }
            // The reference red line crosses the toolbar icons' centers;
            // neither avatar size nor the provider capsule moves this boundary.
            // Measure in the window before converting back to the existing
            // host: its origin can shift between iOS versions.
            if let window = bar.window {
                let barFrameInWindow = bar.convert(bar.bounds, to: window)
                let height = max(1, barFrameInWindow.midY - window.bounds.minY)
                let windowFrame = CGRect(x: barFrameInWindow.minX, y: window.bounds.minY,
                                         width: barFrameInWindow.width, height: height)
                let nextFrame = host.convert(windowFrame, from: window)
                if lastFrostFrame != nextFrame {
                    lastFrostFrame = nextFrame
                    frostedOverlay.frame = nextFrame
                }
            }
            let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
            frostedOverlay.layout(barBottom: barBottom,
                                  reduceTransparency: reduceTransparency)
            // The scoped overlay paints only above the header controls.
            // Never install a mask on navigation.topViewController: it may
            // be the model picker rather than the conversation.
            if let badgeHost, let overlayOwner = navigation.view.window?.rootViewController,
               overlayOwner !== navigation {
                // Keep controller and view containment identical: the header is
                // a sibling of the navigation hierarchy in the window root.
                // Parenting it to the chat but putting its view in navigation.view
                // raises UIViewControllerHierarchyInconsistency on iOS 18.
                let overlayView = overlayOwner.view!
                var overlayFrame = host.convert(badgeFrame, to: overlayView)
                if headerSize == nil {
                    // Rect conversion can perturb a fixed size through edge subtraction.
                    // Only the fallback mark's position needs conversion.
                    overlayFrame.size = badgeFrame.size
                }
                if badgeHost.parent !== overlayOwner {
                    badgeHost.willMove(toParent: nil)
                    badgeHost.view.removeFromSuperview()
                    badgeHost.removeFromParent()
                    overlayOwner.addChild(badgeHost)
                    overlayView.addSubview(badgeHost.view)
                    badgeHost.didMove(toParent: overlayOwner)
                } else if badgeHost.view.superview !== overlayView {
                    overlayView.addSubview(badgeHost.view)
                }
                // SwiftUI may reorder the navigation container after adding our
                // overlay. Reassert sibling order so its transparent navbar does
                // not intercept touches intended for the visible avatar.
                // Re-assert sibling order only when SwiftUI actually put
                // another view above the badge. Unconditional
                // bringSubviewToFront on every layout pass invalidates the
                // root view's subview order (and its safe-area layout) for
                // no visual change.
                if overlayView.subviews.last !== badgeHost.view {
                    overlayView.bringSubviewToFront(badgeHost.view)
                }
                if badgeHost.view.frame != overlayFrame { badgeHost.view.frame = overlayFrame }
            }
        }

        func applyIfNeeded() {
            guard let navigation = navigationController else { return }
            var owner: UIViewController = self
            while let parent = owner.parent, !(parent is UINavigationController) {
                owner = parent
            }
            guard navigation.topViewController === owner else { return }
            let target = owner.navigationItem
            if item === target, target.standardAppearance === installed,
               lastHeaderKey == lastAppliedHeaderKey,
               !badgeLayoutNeedsUpdate {
                return
            }
            if item !== target {
                restore()
                item = target
                previousStandard = target.standardAppearance
                previousScroll = target.scrollEdgeAppearance
                previousCompact = target.compactAppearance
                previousCompactScroll = target.compactScrollEdgeAppearance
            }
            let appearance = (previousStandard ?? navigation.navigationBar.standardAppearance).copy()
            appearance.backgroundEffect = nil
            appearance.backgroundImage = nil
            appearance.backgroundColor = UIColor.clear
            appearance.shadowImage = nil
            appearance.shadowColor = UIColor.clear
            target.standardAppearance = appearance
            target.scrollEdgeAppearance = appearance
            target.compactAppearance = appearance
            target.compactScrollEdgeAppearance = appearance
            // UIKit appearance properties copy on assignment. Retain the values
            // actually installed so scoped restoration survives those copies.
            installed = target.standardAppearance
            installedScroll = target.scrollEdgeAppearance
            installedCompact = target.compactAppearance
            installedCompactScroll = target.compactScrollEdgeAppearance
            lastAppliedHeaderKey = lastHeaderKey
            layoutHeader(in: navigation)
            badgeLayoutNeedsUpdate = false
        }
        func restore() {
            searchFocusHeader.bar = nil
            searchFocusHeader.badge = nil
            if reportedSearchHeaderBounds != nil {
                reportedSearchHeaderBounds = nil
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.reportedSearchHeaderBounds == nil else { return }
                    self.onSearchHeaderBounds?(nil)
                }
            }
            headerHitRouting.remove()
            badgeHost?.willMove(toParent: nil)
            badgeHost?.view.removeFromSuperview()
            badgeHost?.removeFromParent()
            frostedOverlay.removeFromSuperview()
            lastHeaderKey = nil
            lastAppliedHeaderKey = nil
            badgeLayoutNeedsUpdate = false
            guard let target = item else { return }
            if target.standardAppearance === installed { target.standardAppearance = previousStandard }
            if target.scrollEdgeAppearance === installedScroll { target.scrollEdgeAppearance = previousScroll }
            if target.compactAppearance === installedCompact { target.compactAppearance = previousCompact }
            if target.compactScrollEdgeAppearance === installedCompactScroll { target.compactScrollEdgeAppearance = previousCompactScroll }
            item = nil
            installed = nil
        }
    }
}

/// Circular mark for the selected provider, shared by expanded and collapsed
/// slots. The existing toggle action remains available in both placements.
private struct NavigationStatusCapsule: View {
    static let diameter: CGFloat = 24
    let provider: ProviderInstance?
    let isCollapsed: Bool
    var accessibilityHintText: String? = nil
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Group {
                if let provider {
                    ProviderBrandIcon(type: provider.providerType,
                                      baseURL: provider.customBaseURL, size: 18)
                        .clipShape(Circle())
                } else {
                    Image(systemName: "questionmark")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .background(.ultraThinMaterial, in: Circle())
            .clipShape(Circle())
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(provider.map { "当前服务商：\($0.label)" } ?? "尚未选择服务商")
        .accessibilityHint(accessibilityHintText ?? (isCollapsed ? "双击展开会话信息" : "双击收起会话信息"))
    }
}
// END ProviderChatChrome

/// Keep the additional sheet out of AIChatView's already deep generic chain.
private struct ChatSoulSettingsPresentation: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            NavigationStack {
                SoulSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("完成") { isPresented = false }
                                #if DEBUG
                                .onAppear { ChatSoulTapEvidence.record("settings.doneAppeared") }
                                #endif
                        }
                    }
            }
            .presentationDetents([.large])
            #if DEBUG
            .onAppear { ChatSoulTapEvidence.record("settings.appeared") }
            .onDisappear { ChatSoulTapEvidence.record("settings.disappeared") }
            #endif
        }
        #if DEBUG
        .onChange(of: isPresented) { value in
            ChatSoulTapEvidence.record("settings.bindingChanged", details: ["isPresented": value])
        }
        #endif
    }
}

// MARK: - Remote Server Draft Presentation

/// Keeps the model-proposed server review sheet outside AIChatView.body, whose
/// large modifier chain otherwise exceeds the Swift type-checker budget.
private struct RemoteServerAIDraftPresentationModifier: ViewModifier {
    @ObservedObject private var store = RemoteServerAIDraftStore.shared

    func body(content: Content) -> some View {
        content.sheet(item: Binding<RemoteServerAIDraft?>(
            get: { store.pending },
            set: { if $0 == nil { store.dismiss() } }
        )) { draft in
            RemoteServerEditorSheet(server: nil, draft: draft)
        }
    }
}

// MARK: - Chat Trailing "…" Menu

/// [T-ios-trailing-menu-streaming-stability] The chat page's "…" menu is
/// hosted inside the equatable toolbar gate below so an OPEN menu stays
/// stable during streaming. AIChatView.body re-evaluates on every streaming
/// tick (the whole view observes the view model); with the menu widget
/// inline, each tick pushed rebuilt menu content into the presented UIMenu,
/// which could reshuffle/reset it right as the user tapped — the reported
/// mis-taps on menu items mid-stream.
///
/// The host key compares ONLY the values that change what the toolbar/menu
/// displays — none of which mutate during a stream — so streaming ticks stop
/// invalidating this subtree entirely. Action closures are recreated by every
/// parent body pass but never change behavior, so they're deliberately
/// excluded from `==`.
/// [T-ios-navbar-principal-streaming-stability] Generic value-keyed equatable
/// wrapper. SwiftUI skips re-evaluating `content` while `key` compares equal —
/// the same guard ChatToolbarHost gets from its custom `==`, made reusable
/// for views (like the navbar titleView) that are too entangled with local
/// @State/onChange plumbing to extract wholesale. The content closure is
/// recreated every parent pass but is excluded from equality, exactly like
/// the chat trailing menu's action closures. Internal @State / onReceive updates
/// inside `content` still fire on their own — only parent-driven invalidation
/// is gated. Anything the content READS from the parent/vm must therefore be
/// represented in `key`, or its changes will not render.
#if DEBUG
/// [T-ios-navbar-principal-streaming-stability] Eval counters proving (or
/// disproving) that the toolbar equatable gates actually hold during
/// streaming. toolbarPass ≈ one per streaming tick (counted in navTitleKey,
/// which the toolbar builder computes every pass); titleEval / menuEval
/// should stay ~1 while a stream runs IF the gates work. Grep: [NavbarEval].
enum NavbarEvalStats {
    static var toolbarPass = 0
    static var titleEval = 0
    static var menuEval = 0
    static let logger = AppLogger(category: "NavbarEval")
}
#endif

private struct EquatableByValue<Key: Equatable, Content: View>: View, Equatable {
    let key: Key
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.key == rhs.key }

    @ViewBuilder
    var body: some View {
        #if DEBUG
        let _ = {
            NavbarEvalStats.titleEval += 1
            NavbarEvalStats.logger.info("[NavbarEval] titleEval=\(NavbarEvalStats.titleEval) (toolbarPass=\(NavbarEvalStats.toolbarPass))")
        }()
        #endif
        content()
    }
}

/// [T-ios-navbar-principal-streaming-stability] Every display input the navbar
/// principal titleView renders, snapshotted as an Equatable key. While this is
/// unchanged (the entire streaming case), SwiftUI proves the principal toolbar
/// item unchanged and does NOT re-push the navigation bar's item set — which
/// was what kept rebuilding the OPEN "..." UIMenu each token even after
/// 59b31441 equatable-guarded the trailing menu itself: the guard covered the
/// trailing subtree, but the un-guarded principal item invalidated the whole
/// bar every tick, and UIKit refreshes the presented menu when bar items are
/// re-set (items shifting under the user's finger → mis-taps).
private struct NavTitleKey: Equatable {
    let sessionTitle: String?
    let canEditTitle: Bool
    let soulName: String
    let modelName: String
    let isGroupBound: Bool
    /// [T-codex-fast-mode] Circular ⚡ badge before the model name while
    /// Fast Mode is enabled on a Codex OAuth model.
    let showFastBolt: Bool
    let resolvedText: String?
    let providerIconIdentity: String
    let isModelStatusAuthenticated: Bool
    let fallbackTrigger: Int
    /// The fallback-pulse @State lives on AIChatView but is RENDERED inside
    /// the gated titleView — each discrete set (6 over ~1.75s) must pierce
    /// the gate or the red pulse freezes at its first frame.
    let fallbackPulse: Double
    /// [T-ios-navtitle-blur-stuck-after-unlock] Face ID lock state — the
    /// title's `.blur(radius: titleIsVisuallyLocked ? 8 : 0)` renders inside
    /// the gated toolbar content, so the unlock transition must pierce the
    /// gate too. Without this field the chat body unblurred on unlock while
    /// the navbar title stayed frozen at blur 8 (user report 2026-07-24).
    let titleLocked: Bool
    /// User-controlled compact state for the principal status display.
    let isStatusCollapsed: Bool
}

/// [T-ios-navbar-toolbar-host] Combined display key for the WHOLE toolbar:
/// the principal title's inputs plus every displayed trailing-menu value.
/// values. While this is unchanged, ChatToolbarHost.body — and therefore the
/// ToolbarContent builder — never re-runs.
/// Waveform and per-token transcript changes stay below the large chat body.
/// Only entering/leaving a call invalidates the main toolbar/composer layout.
private struct ChatCallLayoutMarker: UIViewRepresentable {
    let identifier: String
    func makeUIView(context: Context) -> UIView {
        let view = ChatLayoutGeometryUIView()
        view.isUserInteractionEnabled = false
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--verify-conversation-chat") {
            view.layoutRole = identifier
            view.accessibilityIdentifier = identifier
            view.isAccessibilityElement = identifier == "chat.verify.attachments"
        }
        #endif
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}

#if DEBUG
@MainActor private final class ChatCallLayoutAudio: VoiceCallAudio {
    var onInterruption: ((String) -> Void)?
    let inputLabel = "UI verification"
    let outputLabel = "UI verification"
    func prepare() async throws {}
    func startCapture(onSegment: @escaping (Data) -> Void, onLevel: @escaping (Float) -> Void) throws {}
    func stopCapture() {}
    func transcribe(_ data: Data) async throws -> String { "" }
    func speak(_ text: String, onLevel: @escaping (Float) -> Void) async throws {}
    func stopPlayback() {}
    func releaseResources() {}
}
#endif

@MainActor
private final class ChatVoiceCallPresentation: ObservableObject {
    let coordinator: VoiceCallCoordinator = {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--verify-conversation-chat") {
            return VoiceCallCoordinator(audio: ChatCallLayoutAudio())
        }
        #endif
        return VoiceCallCoordinator()
    }()
    @Published private(set) var isActive = false
    private var observation: AnyCancellable?

    init() {
        observation = coordinator.$isActive.removeDuplicates().sink { [weak self] active in
            withAnimation(UIAccessibility.isReduceMotionEnabled ? .easeOut(duration: 0.15)
                          : .spring(response: 0.44, dampingFraction: 0.92)) {
                self?.isActive = active
            }
        }
    }
}

private struct ChatVoiceCallPanelHost: View {
    @ObservedObject var coordinator: VoiceCallCoordinator
    let provider: ProviderInstance
    @Binding var isExpanded: Bool

    var body: some View {
        VoiceCallPanel(
            providerType: provider.providerType,
            providerBaseURL: provider.customBaseURL,
            providerName: provider.label,
            status: coordinator.state.title,
            startDate: coordinator.startDate,
            audioLevel: coordinator.level,
            isMuted: coordinator.isMuted,
            canInterrupt: coordinator.state == .responding || coordinator.state == .speaking,
            recoveryMessage: coordinator.state == .paused ? coordinator.error : nil,
            transcript: coordinator.assistantTranscript.isEmpty
                ? coordinator.transcript : coordinator.assistantTranscript,
            isExpanded: $isExpanded,
            onMute: { coordinator.toggleMute() },
            onHangUp: { coordinator.end() },
            onInterrupt: { coordinator.interruptAndListen() },
            onResume: { coordinator.resume() })
    }
}

/// [T-keyboard-hang-1253] Everything the conversation hosting root
/// displays. Message bodies themselves are observed inside
/// CollectionViewMessageListV3; this key only versions the view-level
/// inputs that require re-rooting the SwiftUI host.
private struct ChatViewportContentRenderKey: Hashable {
    let viewModelID: ObjectIdentifier
    let transcriptDisplayMode: ChatTranscriptDisplayMode
    let messageCount: Int
    let firstMessageID: UUID?
    let lastMessageID: UUID?
    let sessionID: String?
    let isLoadingSession: Bool
    let hasCompletedInitialLoad: Bool
    let isProcessing: Bool
    let errorMessage: String?
    let transientNotice: String?
    let isNearBottom: Bool
    let inputBarHeight: CGFloat
    let standaloneAttachmentTrayHeight: CGFloat
    let floatingBarHeight: CGFloat
    let hasFloatingPreview: Bool
    let toolStatusBarEnabled: Bool
    let toolPreviewEnabled: Bool
    let maxContentWidth: CGFloat?
    let headerOverflowInset: CGFloat
    let listTopOverlayInset: CGFloat
    let searchBannerPadding: CGFloat?
    let showChatSearch: Bool
    let voiceCallActive: Bool
    let voiceCallExpanded: Bool
    let subAgentsEnabled: Bool
    let subAgentDockEnabled: Bool
    let isReadOnly: Bool
    let totalSessionCount: Int?
    let speakEnabled: Bool
    let speechPlayerExpanded: Bool
    let isDark: Bool
}

/// [T-keyboard-hang-1253] Everything the composer hosting root displays.
/// `inputBarHeight` is the committed height because the popup overlay
/// consumes it; interrupted per-frame geometry is deliberately absent.
/// `composerRowWidth` is likewise the settled one-line column basis, published
/// once per composer transition, never the per-frame width sample.
private struct ChatComposerRenderKey: Hashable {
    let messageCount: Int
    let isNearBottom: Bool
    let floatingBarHeight: CGFloat
    let standaloneAttachmentTrayHeight: CGFloat
    let inputText: String
    let pendingQuote: MessageQuote?
    let pendingCaret: Int?
    let attachmentSignature: [String]
    let loadingVideoCount: Int
    let isSuspended: Bool
    let isProcessing: Bool
    let isReady: Bool
    let editingMessageIndex: Int?
    let showSlashMenu: Bool
    let showMentionMenu: Bool
    let slashFilter: String
    let slashMenuSelectedIndex: Int
    let mentionFilter: String
    let mentionSelectedIndex: Int
    let thinkingLevel: String
    let memoryEnabled: Bool
    let autoCompactEnabled: Bool
    let voiceUsedInComposition: Bool
    let inputFocused: Bool
    let inputHasSelection: Bool
    let inputIsScrollable: Bool
    let composerRowWidth: CGFloat
    let composerTextIsMultiline: Bool
    let voiceInputActive: Bool
    let speechRecording: Bool
    let recognizedTextCount: Int
    let softwareKeyboardVisible: Bool
    let hasComposerContent: Bool
    let showAutoCompactWarning: Bool
    let compactWarningPulseOpacity: Double
    let hasInjectedShareContent: Bool
    let hasMovableShareContent: Bool
    let showMoveToSheet: Bool
    let showChatSearch: Bool
    let voiceCallActive: Bool
    let inputBarHeight: CGFloat
    let maxContentWidth: CGFloat?
    let attachmentGridHeight: CGFloat
    let hasFloatingPreview: Bool
    let toolStatusBarEnabled: Bool
    let toolPreviewEnabled: Bool
    let inputFontSize: CGFloat
    let isDark: Bool
}

private struct ChatToolbarKey: Equatable {
    let navTitle: NavTitleKey
    let showsCompactNavigation: Bool
    let viewportWidth: CGFloat
    let voiceCallActive: Bool
    let voiceCallAvailable: Bool
    let menuTitle: String
    let messagesEmpty: Bool
    let hasSession: Bool
    let isForcePulling: Bool
    let iCloudSyncEnabled: Bool
    let memoryEnabled: Bool
    let speakEnabled: Bool
    let showEnhancedCacheToggle: Bool
    let enhancedCacheEnabled: Bool
    /// [T-codex-fast-mode] Menu row shown only for Codex OAuth models.
    let showFastModeToggle: Bool
    let fastModeEnabled: Bool
    /// [T-chat-auto-compact-warning] The trailing menu's switch state. It must
    /// pierce this host gate or the menu row cannot update in place.
    let autoCompactEnabled: Bool
}

/// [T-ios-navbar-toolbar-host] Zero-footprint host that owns the navigation
/// toolbar. Attached via .background on the chat content, so it sits inside
/// the NavigationStack destination (toolbar registers from any descendant),
/// occupies no layout, and — being Equatable on the toolbar's displayed
/// inputs — its body (the ToolbarContent builder) only re-runs when something
/// the toolbar actually shows changes. Streaming ticks leave the key equal,
/// the builder never re-runs, the bridge gets no new ToolbarContent to push,
/// and the OPEN menu stays untouched. Content closures are
/// recreated by every parent pass (excluded from ==, same pattern as
/// EquatableByValue) so a key change always renders through
/// the freshest parent state.
private struct ChatToolbarHost<Leading: View, Title: View, Trailing: View>: View, Equatable {
    let key: ChatToolbarKey
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let title: () -> Title
    @ViewBuilder let trailing: () -> Trailing

    static func == (lhs: Self, rhs: Self) -> Bool {
        let eq = lhs.key == rhs.key
        #if DEBUG
        if !eq {
            // Name the exact field that broke equality so a false-negative
            // key can be pinned from device logs.
            var diffs: [String] = []
            if lhs.key.navTitle != rhs.key.navTitle {
                let l = lhs.key.navTitle, r = rhs.key.navTitle
                if l.sessionTitle != r.sessionTitle { diffs.append("sessionTitle") }
                if l.canEditTitle != r.canEditTitle { diffs.append("canEditTitle") }
                if l.soulName != r.soulName { diffs.append("soulName") }
                if l.modelName != r.modelName { diffs.append("modelName") }
                if l.isGroupBound != r.isGroupBound { diffs.append("isGroupBound") }
                if l.resolvedText != r.resolvedText { diffs.append("resolvedText") }
                if l.isModelStatusAuthenticated != r.isModelStatusAuthenticated { diffs.append("isModelStatusAuthenticated") }
                if l.fallbackTrigger != r.fallbackTrigger { diffs.append("fallbackTrigger") }
                if l.fallbackPulse != r.fallbackPulse { diffs.append("fallbackPulse") }
                if l.titleLocked != r.titleLocked { diffs.append("titleLocked") }
            }
            if lhs.key.showsCompactNavigation != rhs.key.showsCompactNavigation { diffs.append("showsCompactNavigation") }
            if lhs.key.menuTitle != rhs.key.menuTitle { diffs.append("menuTitle") }
            if lhs.key.messagesEmpty != rhs.key.messagesEmpty { diffs.append("messagesEmpty") }
            if lhs.key.hasSession != rhs.key.hasSession { diffs.append("hasSession") }
            if lhs.key.isForcePulling != rhs.key.isForcePulling { diffs.append("isForcePulling") }
            if lhs.key.iCloudSyncEnabled != rhs.key.iCloudSyncEnabled { diffs.append("iCloudSyncEnabled") }
            if lhs.key.memoryEnabled != rhs.key.memoryEnabled { diffs.append("memoryEnabled") }
            if lhs.key.speakEnabled != rhs.key.speakEnabled { diffs.append("speakEnabled") }
            if lhs.key.showEnhancedCacheToggle != rhs.key.showEnhancedCacheToggle { diffs.append("showEnhancedCacheToggle") }
            if lhs.key.enhancedCacheEnabled != rhs.key.enhancedCacheEnabled { diffs.append("enhancedCacheEnabled") }
            if lhs.key.showFastModeToggle != rhs.key.showFastModeToggle { diffs.append("showFastModeToggle") }
            if lhs.key.fastModeEnabled != rhs.key.fastModeEnabled { diffs.append("fastModeEnabled") }
            if lhs.key.autoCompactEnabled != rhs.key.autoCompactEnabled { diffs.append("autoCompactEnabled") }
            NavbarEvalStats.logger.info("[NavbarEval] host == FALSE diffs=[\(diffs.joined(separator: ","))]")
        }
        #endif
        return eq
    }

    var body: some View {
        #if DEBUG
        let _ = {
            NavbarEvalStats.titleEval += 1
            NavbarEvalStats.logger.info("[NavbarEval] toolbarHostEval=\(NavbarEvalStats.titleEval) (toolbarPass=\(NavbarEvalStats.toolbarPass))")
        }()
        #endif
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .toolbar {
                #if compiler(>=6.2)
                if #available(iOS 26.0, *) {
                    if key.showsCompactNavigation {
                        ToolbarItem(placement: .topBarLeading) { leading() }
                            .sharedBackgroundVisibility(.hidden)
                    }
                    ToolbarItem(placement: .principal) { title() }
                        .sharedBackgroundVisibility(.hidden)
                    ToolbarItem(placement: .topBarTrailing) { trailing() }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    if key.showsCompactNavigation {
                        ToolbarItem(placement: .topBarLeading) { leading() }
                    }
                    ToolbarItem(placement: .principal) { title() }
                    ToolbarItem(placement: .topBarTrailing) { trailing() }
                }
                #else
                if key.showsCompactNavigation {
                    ToolbarItem(placement: .topBarLeading) { leading() }
                }
                ToolbarItem(placement: .principal) { title() }
                ToolbarItem(placement: .topBarTrailing) { trailing() }
                #endif
            }
    }
}

/// Restores UIKit's interactive left-edge pop after the standard back button
/// is replaced with the compact session-list control. UIKit owns the progress,
/// completion threshold, and cancellation, so the transition tracks the finger.
private struct CompactChatInteractivePopEnabler: UIViewRepresentable {
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDismiss: onDismiss) }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        view.onAttach = { [weak coordinator = context.coordinator] marker in
            coordinator?.enable(from: marker)
        }
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {
        context.coordinator.onDismiss = onDismiss
        context.coordinator.enable(from: uiView)
    }

    static func dismantleUIView(_ uiView: MarkerView, coordinator: Coordinator) {
        coordinator.cancelPendingEnable()
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var navigationController: UINavigationController?
        private weak var leftSideDismissGesture: UIPanGestureRecognizer?
        private var pendingEnable: DispatchWorkItem?
        var onDismiss: (() -> Void)?

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
            super.init()
        }

        func enable(from marker: UIView) {
            guard let navigationController = nearestNavigationController(from: marker) else { return }
            if self.navigationController !== navigationController {
                removeLeftSideDismissGesture()
            }
            self.navigationController = navigationController
            installLeftSideDismissGesture(on: navigationController)
            pendingEnable?.cancel()

            // SwiftUI applies `navigationBarBackButtonHidden` during the same
            // layout pass. Enabling on the next main-loop turn lets that update
            // settle first, while retaining UIKit's own gesture delegate.
            let work = DispatchWorkItem { [weak self, weak navigationController] in
                guard let self,
                      let navigationController,
                      let currentNavigationController = self.navigationController,
                      currentNavigationController === navigationController else { return }
                navigationController.interactivePopGestureRecognizer?.isEnabled = true
            }
            pendingEnable = work
            DispatchQueue.main.async(execute: work)
        }

        func cancelPendingEnable() {
            pendingEnable?.cancel()
            pendingEnable = nil
            removeLeftSideDismissGesture()
        }

        /// UIKit's native edge-pop owns the true screen-edge interaction. This
        /// recognizer only covers the wider 60pt band immediately beside it,
        /// then calls the exact same `dismiss()` action as the toolbar button.
        private func installLeftSideDismissGesture(on navigationController: UINavigationController) {
            guard leftSideDismissGesture == nil else { return }

            let gesture = UIPanGestureRecognizer(target: self, action: #selector(handleLeftSidePan(_:)))
            gesture.delegate = self
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            if let interactivePop = navigationController.interactivePopGestureRecognizer {
                gesture.require(toFail: interactivePop)
            }
            navigationController.view.addGestureRecognizer(gesture)
            leftSideDismissGesture = gesture
        }

        private func removeLeftSideDismissGesture() {
            if let gesture = leftSideDismissGesture {
                gesture.view?.removeGestureRecognizer(gesture)
            }
            leftSideDismissGesture = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let gesture = gestureRecognizer as? UIPanGestureRecognizer,
                  let navigationController,
                  navigationController.viewControllers.count > 1 else { return false }

            let start = gesture.location(in: navigationController.view)
            let velocity = gesture.velocity(in: navigationController.view)
            // Permit only deliberate rightward drags that began in the left
            // side band. Vertical scrolling and regular message interactions
            // therefore remain with their existing views.
            return start.x <= 72
                && velocity.x > 0
                && velocity.x > abs(velocity.y) * 1.25
        }

        @objc private func handleLeftSidePan(_ gesture: UIPanGestureRecognizer) {
            guard let navigationController else { return }
            guard gesture.state == .ended else { return }

            let translation = gesture.translation(in: navigationController.view)
            let velocity = gesture.velocity(in: navigationController.view)
            if translation.x >= 84 || velocity.x >= 650 {
                onDismiss?()
            }
        }

        private func nearestNavigationController(from view: UIView) -> UINavigationController? {
            var responder: UIResponder? = view
            while let current = responder {
                if let navigationController = current as? UINavigationController {
                    return navigationController
                }
                responder = current.next
            }
            return nil
        }
    }

    final class MarkerView: UIView {
        var onAttach: ((UIView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onAttach?(self)
        }
    }
}

/// [T-ios-navbar-uikit-menu] UIKit-owned button and menu for the chat trailing
/// "…" menu.
///
/// Instrumented device run (NavbarEval, 2026-07-17 19:35): during a streaming
/// reply the toolbar builder ran 34 times while BOTH equatable gates held
/// (titleEval=3, menuEval=2) — yet the presented menu still refreshed. The
/// leak is below SwiftUI: the toolbar bridge re-pushes the navigation item's
/// bar buttons every host pass even when the content views compare equal, and
/// UIKit refreshes/re-anchors a presented UIMenu whenever its bar's items are
/// re-set. No amount of view-level Equatable can stop that.
///
/// Fix: own the button AND the menu in UIKit. The UIViewRepresentable's
/// UIButton instance survives SwiftUI updates, the presented UIMenu is
/// anchored to that stable instance, and updateUIView only touches
/// `button.menu` when the DISPLAYED state actually changed — a no-op SwiftUI
/// pass physically cannot reach the menu. Field names/order mirror the
/// trailingMenu call site so the wiring stays explicit.
///
/// [T-ios-navbar-toolbar-host] ChatToolbarHost supplies the outer gate. Its
/// ChatToolbarKey must carry every displayed menu value (including
/// autoCompactEnabled); otherwise a menu-state flip never reaches the button's
/// own Key and the open menu keeps rendering the stale switch image.

/// [T-ios-navbar-uikit-menu] Persistent UIKit menu anchor. The button instance
/// survives SwiftUI updates, so a presented UIMenu is never re-anchored
/// mid-stream. On pre-iOS 26 it adds a subtle press scale and backdrop because
/// the toolbar's round glass chrome is unavailable there.
/// Use its native highlight state rather than a custom overlay.
private final class ChatLegacyMenuButton: UIButton {
    override var isHighlighted: Bool {
        didSet {
            if #available(iOS 26.0, *) { return }
            let scale: CGFloat = isHighlighted && !UIAccessibility.isReduceMotionEnabled ? 0.96 : 1
            let changes = {
                self.transform = CGAffineTransform(scaleX: scale, y: scale)
                self.backgroundColor = self.isHighlighted ? UIColor.white.withAlphaComponent(0.12) : .clear
                self.layer.cornerRadius = 22
            }
            if UIAccessibility.isReduceMotionEnabled { changes() }
            else { UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: changes) }
        }
    }
}

private struct ChatTrailingMenuButton: UIViewRepresentable {
    let menuTitle: String
    let messagesEmpty: Bool
    let hasSession: Bool
    let isForcePulling: Bool
    let iCloudSyncEnabled: Bool
    let memoryEnabled: Bool
    let speakEnabled: Bool
    let showEnhancedCacheToggle: Bool
    let enhancedCacheEnabled: Bool
    /// [T-codex-fast-mode] Shown only when the active model's provider is a
    /// Codex OAuth instance (OpenAI OAuth, no custom base).
    let showFastModeToggle: Bool
    let fastModeEnabled: Bool
    /// [T-chat-auto-compact-warning] Global auto-compact opt-in.
    let autoCompactEnabled: Bool

    let onNewChat: () -> Void
    let onCompact: () -> Void
    let onClearChat: () -> Void
    let onForceSync: () -> Void
    let onForcePull: () -> Void
    let onOpenTerminal: () -> Void
    let onOpenBrowser: () -> Void
    let onBrowseFiles: () -> Void
    let onSkills: () -> Void
    let onMCPs: () -> Void
    let onMemories: () -> Void
    let setSpeakEnabled: (Bool) -> Void
    let setEnhancedCache: (Bool) -> Void
    let setFastMode: (Bool) -> Void
    let setAutoCompact: (Bool) -> Void
    let onTokenUsage: () -> Void
    let onSearchChat: () -> Void
    let onShareSession: () -> Void

    /// The displayed-state snapshot — the ONLY trigger for a menu rebuild.
    struct Key: Equatable {
        let menuTitle: String
        let messagesEmpty: Bool
        let hasSession: Bool
        let isForcePulling: Bool
        let iCloudSyncEnabled: Bool
        let memoryEnabled: Bool
        let speakEnabled: Bool
        let showEnhancedCacheToggle: Bool
        let enhancedCacheEnabled: Bool
        let showFastModeToggle: Bool
        let fastModeEnabled: Bool
        let autoCompactEnabled: Bool
    }

    private var key: Key {
        Key(menuTitle: menuTitle, messagesEmpty: messagesEmpty, hasSession: hasSession,
            isForcePulling: isForcePulling, iCloudSyncEnabled: iCloudSyncEnabled,
            memoryEnabled: memoryEnabled, speakEnabled: speakEnabled,
            showEnhancedCacheToggle: showEnhancedCacheToggle,
            enhancedCacheEnabled: enhancedCacheEnabled,
            showFastModeToggle: showFastModeToggle,
            fastModeEnabled: fastModeEnabled,
            autoCompactEnabled: autoCompactEnabled)
    }

    final class Coordinator {
        var lastKey: Key?
        var parent: ChatTrailingMenuButton
        init(parent: ChatTrailingMenuButton) { self.parent = parent }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> UIButton {
        let button = ChatLegacyMenuButton(type: .system)
        let cfg = UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        button.setImage(UIImage(systemName: "gearshape", withConfiguration: cfg), for: .normal)
        button.tintColor = UIColor(ChatColors.primaryText)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = String(localized: "More options")
        button.accessibilityIdentifier = "chat.moreOptions"
        button.menu = Self.buildMenu(key: key, coordinator: context.coordinator)
        context.coordinator.lastKey = key
        return button
    }

    /// The gear owns a full 44-point touch target inside the shared capsule;
    /// its glyph and persistent UIKit menu remain unchanged.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: 44, height: 44)
    }

    func updateUIView(_ button: UIButton, context: Context) {
        // Closures capture view state -- refresh them every pass so actions
        // always see the latest values (excluded from the rebuild decision,
        // exactly like the toolbar host's key-based == guard).
        context.coordinator.parent = self
        guard context.coordinator.lastKey != key else { return }
        context.coordinator.lastKey = key
        button.menu = Self.buildMenu(key: key, coordinator: context.coordinator)
        #if DEBUG
        NavbarEvalStats.menuEval += 1
        NavbarEvalStats.logger.info("[NavbarEval] uikitMenuRebuild=\(NavbarEvalStats.menuEval) (toolbarPass=\(NavbarEvalStats.toolbarPass))")
        #endif
    }

    private static func buildMenu(key: Key, coordinator: Coordinator) -> UIMenu {
        var groups: [UIMenuElement] = []

        groups.append(UIMenu(options: .displayInline, children: [
            UIAction(title: String(localized: "New Chat"),
                     image: UIImage(systemName: "square.and.pencil")) { _ in coordinator.parent.onNewChat() },
        ]))

        // [T-chat-menu-compact-entry] Compact sits ABOVE Clear Chat in its own
        // group with the destructive clear; the iCloud actions moved to a
        // separate inline group so a divider lands between Clear Chat and the
        // sync rows (user-requested layout).
        groups.append(UIMenu(options: .displayInline, children: [
            UIAction(title: String(localized: "Compact Messages"),
                     image: UIImage(systemName: "arrow.down.right.and.arrow.up.left"),
                     attributes: key.messagesEmpty ? [.disabled] : []) { _ in coordinator.parent.onCompact() },
            UIAction(title: String(localized: "Clear Chat"),
                     image: UIImage(systemName: "trash"),
                     attributes: key.messagesEmpty ? [.destructive, .disabled] : [.destructive]) { _ in coordinator.parent.onClearChat() },
        ]))

        // Same gate as before: iOS 17+ (v2 sync engine) AND the user's
        // iCloud Sync toggle on.
        if #available(iOS 17.0, *), key.iCloudSyncEnabled {
            let disabled: UIMenuElement.Attributes = (!key.hasSession || key.isForcePulling) ? [.disabled] : []
            groups.append(UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Force iCloud Sync"),
                         image: UIImage(systemName: "icloud.and.arrow.up"),
                         attributes: disabled) { _ in coordinator.parent.onForceSync() },
                UIAction(title: String(localized: "Force Pull Messages"),
                         image: UIImage(systemName: "icloud.and.arrow.down"),
                         attributes: disabled) { _ in coordinator.parent.onForcePull() },
            ]))
        }

        groups.append(UIMenu(options: .displayInline, children: [
            UIAction(title: String(localized: "Open Terminal"),
                     image: UIImage(systemName: "terminal")) { _ in coordinator.parent.onOpenTerminal() },
            UIAction(title: String(localized: "Open Browser"),
                     image: UIImage(systemName: "globe")) { _ in coordinator.parent.onOpenBrowser() },
            UIAction(title: String(localized: "Browse Chat Files"),
                     image: UIImage(systemName: "folder")) { _ in coordinator.parent.onBrowseFiles() },
        ]))

        var sessionGroup: [UIMenuElement] = [
            UIAction(title: String(localized: "Skills in Session"),
                     image: UIImage(systemName: "puzzlepiece.extension")) { _ in coordinator.parent.onSkills() },
            UIAction(title: String(localized: "MCPs in Session"),
                     image: UIImage(systemName: "wrench.and.screwdriver")) { _ in coordinator.parent.onMCPs() },
        ]
        if key.memoryEnabled {
            sessionGroup.append(UIAction(title: String(localized: "Memories in Session"),
                                         image: UIImage(systemName: "archivebox.fill")) { _ in coordinator.parent.onMemories() })
        }
        sessionGroup.append(UIAction(title: String(localized: "Speak Responses"),
                                     image: UIImage(systemName: "speaker.wave.2"),
                                     state: key.speakEnabled ? .on : .off) { _ in
            coordinator.parent.setSpeakEnabled(!key.speakEnabled)
        })
        groups.append(UIMenu(options: .displayInline, children: sessionGroup))

        // [T-codex-fast-mode-menu-group] Model-control toggles (they shape how
        // the MODEL is invoked, unlike the session-scoped rows above) live in
        // their own inline group so dividers separate them on both sides.
        var modelControlGroup: [UIMenuElement] = []
        if key.showEnhancedCacheToggle {
            modelControlGroup.append(UIAction(title: String(localized: "Enhanced Cache"),
                                              image: UIImage(systemName: "clock.arrow.circlepath"),
                                              state: key.enhancedCacheEnabled ? .on : .off) { _ in
                coordinator.parent.setEnhancedCache(!key.enhancedCacheEnabled)
            })
        }
        // [T-codex-fast-mode] Only for Codex OAuth models. Injects
        // service_tier=priority (the wire value codex_cli_rs sends for its
        // Fast mode) into Codex requests while enabled; 2x credit burn.
        if key.showFastModeToggle {
            modelControlGroup.append(UIAction(title: String(localized: "Enable Fast Mode"),
                                              image: UIImage(systemName: "bolt.fill"),
                                              state: key.fastModeEnabled ? .on : .off) { _ in
                coordinator.parent.setFastMode(!key.fastModeEnabled)
            })
        }
        if !modelControlGroup.isEmpty {
            groups.append(UIMenu(options: .displayInline, children: modelControlGroup))
        }

        var tailGroup: [UIMenuElement] = [
            UIAction(title: String(localized: "Token Usage"),
                     image: UIImage(systemName: "chart.bar.fill")) { _ in coordinator.parent.onTokenUsage() },
        ]
        tailGroup.append(UIAction(title: String(localized: "Search in Chat"),
                                  image: UIImage(systemName: "magnifyingglass"),
                                  attributes: key.messagesEmpty ? [.disabled] : []) { _ in
            coordinator.parent.onSearchChat()
        })
        tailGroup.append(UIAction(title: String(localized: "Share Session"),
                                  image: UIImage(systemName: "square.and.arrow.up"),
                                  attributes: key.messagesEmpty ? [.disabled] : []) { _ in
            coordinator.parent.onShareSession()
        })
        // [T-chat-auto-compact-warning] Toggle row below Share Session.
        //
        // UIMenu's public API only accepts UIMenuElement values. A UISwitch is
        // a UIView, so it cannot be embedded in a UIMenu (the only state a
        // UIAction can express is the system checkmark). The closest faithful
        // form is a live UISwitch snapshot as the row image: it uses the same
        // on/off appearance, and tapping the row still flips the same setting
        // through setAutoCompact. It is an image, not a draggable control.
        tailGroup.append(UIAction(title: String(localized: "自动压缩"),
                                  image: Self.autoCompactSwitchImage(isOn: key.autoCompactEnabled),
                                  state: .off) { _ in
            coordinator.parent.setAutoCompact(!key.autoCompactEnabled)
        })
        groups.append(UIMenu(options: .displayInline, children: tailGroup))

        return UIMenu(title: key.menuTitle, children: groups)
    }

    /// Renders the real UISwitch control at its natural size. `state: .off`
    /// above keeps UIMenu from drawing its checkmark on top of the switch.
    private static func autoCompactSwitchImage(isOn: Bool) -> UIImage {
        let size = CGSize(width: 51, height: 31)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = UIScreen.main.scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let control = UISwitch(frame: CGRect(origin: .zero, size: size))
            control.isOn = isOn
            control.overrideUserInterfaceStyle = UITraitCollection.current.userInterfaceStyle
            control.setNeedsLayout()
            control.layoutIfNeeded()
            control.layer.render(in: context.cgContext)
        }
        return image.withRenderingMode(.alwaysOriginal)
    }
}


// MARK: - Chat Search Host

private struct ChatSearchPresentation: ViewModifier {
    let model: ChatSearchModel
    let viewModel: AIChatViewModel
    @Binding var isPresented: Bool
    let isLocked: Bool
    let onOpen: () -> Void
    let onClose: () -> Void
    @State private var ownerId = UUID()
    @State private var ownedModel: ChatSearchModel?

    func body(content: Content) -> some View {
        content
            .onAppear(perform: attach)
            .onChange(of: ObjectIdentifier(model)) { _ in attach() }
            .onChange(of: viewModel.sessionId) { _ in deactivateOwnedSearch() }
            .onChange(of: isLocked) { locked in if locked { deactivateOwnedSearch() } }
            .onReceive(model.$isActive.removeDuplicates()) { active in
                guard ownedModel === model, model.highlights.openSearchOwner == ownerId else { return }
                guard active != isPresented else { return }
                if active { onOpen() } else { onClose() }
                isPresented = active
            }
            .onDisappear(perform: detach)
    }

    private func attach() {
        if ownedModel !== model { detach() }
        ownedModel = model
        model.bind(viewModel: viewModel)
        model.highlights.openSearchOwner = ownerId
        model.highlights.openSearch = { [weak model, weak viewModel] prefill in
            guard let viewModel else { return }
            if let sessionId = viewModel.sessionId, SessionLockStore.shared.isVisuallyLocked(sessionId) { return }
            model?.activate(prefill: prefill)
        }
        if isLocked { deactivateOwnedSearch() }
        if model.isActive && !isPresented {
            onOpen()
            isPresented = true
        }
    }

    private func deactivateOwnedSearch() {
        guard let ownedModel, ownedModel.highlights.openSearchOwner == ownerId,
              ownedModel.isActive else { return }
        ownedModel.deactivate()
    }

    private func detach() {
        if let ownedModel, ownedModel.highlights.openSearchOwner == ownerId {
            deactivateOwnedSearch()
            ownedModel.highlights.openSearch = nil
            ownedModel.highlights.openSearchOwner = nil
        }
        ownedModel = nil
        if isPresented { onClose() }
        isPresented = false
    }
}

// MARK: - Move To Session Sheet

private struct MoveToSessionSheet: View {
    let currentSessionId: String?
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [ChatSession] = []
    @State private var searchText = ""
    @State private var searchMatchedIds: Set<String>?
    @State private var searchTask: Task<Void, Never>?

    /// Prefix used by ContentView for draft session IDs.
    private static let newSessionPrefix = "__new__"

    private var isSearching: Bool { !searchText.isEmpty }

    private var displayedSessions: [ChatSession] {
        let filtered = sessions.filter { $0.id != currentSessionId }
        guard let matchedIds = searchMatchedIds else { return filtered }
        return filtered.filter { matchedIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !isSearching {
                    Button {
                        let newId = "\(Self.newSessionPrefix)\(UUID().uuidString)"
                        dismiss()
                        onSelect(newId)
                    } label: {
                        Label(String(localized: "New Chat"), systemImage: "plus.bubble")
                    }
                }

                Section(isSearching ? String(localized: "Results") : String(localized: "Recent")) {
                    ForEach(displayedSessions) { session in
                        Button {
                            dismiss()
                            onSelect(session.id)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    highlightedText(
                                        session.title ?? String(localized: "New Chat"),
                                        font: .system(size: 16, weight: .semibold),
                                        color: Color(UIColor.label)
                                    )
                                    .lineLimit(1)
                                    highlightedText(
                                        session.lastMessage ?? String(localized: "No messages yet"),
                                        font: .system(size: 14),
                                        color: Color(UIColor.secondaryLabel)
                                    )
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 1)
                                Text(relativeDate(session.updatedAt))
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color(UIColor.tertiaryLabel))
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: String(localized: "Search chats..."))
            .onChange(of: searchText) { _ in scheduleSearch() }
            .navigationTitle(String(localized: "Move to…"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
            }
        }
        .task {
            sessions = ChatStore.shared.listSessions()
        }
    }

    // MARK: - Search

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            searchMatchedIds = nil
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let results = await ChatStore.shared.searchSessions(query: query)
            if !Task.isCancelled {
                searchMatchedIds = Set(results.map(\.session.id))
            }
        }
    }

    // MARK: - Highlight

    @ViewBuilder
    private func highlightedText(_ text: String, font: Font, color: Color) -> some View {
        if isSearching, let query = Optional(searchText.trimmingCharacters(in: .whitespaces)),
           !query.isEmpty, text.range(of: query, options: .caseInsensitive) != nil {
            buildHighlighted(text, query: query, font: font, color: color)
        } else {
            Text(text).font(font).foregroundStyle(color)
        }
    }

    private func buildHighlighted(_ text: String, query: String, font: Font, color: Color) -> Text {
        let lower = text.lowercased()
        let lowerQ = query.lowercased()
        var result = Text("")
        var current = text.startIndex

        while current < text.endIndex,
              let range = lower.range(of: lowerQ, range: current..<lower.endIndex) {
            if current < range.lowerBound {
                result = result + Text(text[current..<range.lowerBound])
                    .font(font).foregroundColor(color)
            }
            result = result + Text(text[range])
                .font(font).foregroundColor(.accentColor).bold()
            current = range.upperBound
        }
        if current < text.endIndex {
            result = result + Text(text[current..<text.endIndex])
                .font(font).foregroundColor(color)
        }
        return result
    }

    // MARK: - Relative Date

    private func relativeDate(_ date: Date) -> String {
        let now = Date()
        let calendar = Calendar.current
        let seconds = Int(now.timeIntervalSince(date))
        if calendar.isDateInToday(date) {
            if seconds < 60 {
                return String(localized: "Just now")
            } else if seconds < 3600 {
                let mins = seconds / 60
                return "\(mins) min ago"
            } else {
                let hrs = seconds / 3600
                return "\(hrs) hr ago"
            }
        } else if calendar.isDateInYesterday(date) {
            return String(localized: "Yesterday")
        } else {
            let diff = calendar.dateComponents([.day], from: date, to: now)
            if let days = diff.day, days < 7 {
                let formatter = DateFormatter()
                formatter.dateFormat = "EEEE"
                return formatter.string(from: date)
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "M/d"
            return formatter.string(from: date)
        }
    }
}

// MARK: - UIView helpers

private extension UIView {
    /// Walk the responder chain to find the nearest UIViewController.
    var nearestViewController: UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }
}

// MARK: - Face ID Session Lock Overlay
//
// Encapsulates the entire Face ID gate (state + overlay UI + lifecycle
// observers) into a self-contained `View` so that AIChatView's body
// only references it as a single opaque type. This keeps the chat
// body's generic-type depth bounded — earlier inlined attempts pushed
// `__swift_instantiateConcreteTypeFromMangledNameV2` into runtime
// metadata recursion and crashed with EXC_BAD_ACCESS at the stack
// guard region on iOS 26.
@MainActor
struct AIApprovalDialogModifier: ViewModifier {
    let sessionID: String?
    let hostReady: Bool

    @ObservedObject private var gate = RemoteServerAIConfirmationGate.shared
    @ObservedObject private var lockStore = SessionLockStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var visibleApprovalID: UUID?
    @State private var endedApprovalID: UUID?

    func body(content: Content) -> some View {
        content.background {
            AIApprovalModalHost(request: presentableRequest, notificationID: gate.notificationPresentationID,
                                onReady: presentationReady, onDecision: resolve)
        }
        .overlay(alignment: .top) {
            if let target = pendingNavigationTarget {
                Button {
                    guard let current = pendingNavigationTarget, current.approvalID == target.approvalID else { return }
                    NotificationNavigationStore.shared.navigate(to: current)
                } label: {
                    SessionNoticeBanner(text: String(localized: "Review pending operation"),
                                        systemImage: "exclamationmark.shield", showsChevron: true)
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            } else if canPresent, let endedApprovalID, gate.pending == nil {
                SessionNoticeBanner(text: String(localized: "This review has ended"), systemImage: "info.circle")
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .task(id: endedApprovalID) {
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        if !Task.isCancelled, self.endedApprovalID == endedApprovalID { self.endedApprovalID = nil }
                    }
            }
        }
        .onReceive(gate.$pending) { pending in
            if let visibleApprovalID, pending?.id != visibleApprovalID {
                if gate.notificationPresentationID != visibleApprovalID { endedApprovalID = visibleApprovalID }
                self.visibleApprovalID = nil
            }
            if pending != nil { endedApprovalID = nil }
        }
    }

    private var presentableRequest: RemoteServerAIConfirmationRequest? {
        guard canPresent, let request = gate.pending,
              request.sessionID == nil || request.sessionID == sessionID,
              gate.notificationPresentationID == nil || gate.notificationPresentationID == request.id else { return nil }
        return request
    }

    private var pendingNavigationTarget: NotificationNavigationStore.Target? {
        guard canPresent, let request = gate.pending, let origin = request.sessionID, origin != sessionID else { return nil }
        return .init(sessionId: origin, approvalID: request.id)
    }

    private var canPresent: Bool {
        hostReady && scenePhase == .active && UIApplication.shared.applicationState == .active
            && !gate.showsExpiredNotice && !lockStore.appIsLocked
            && sessionID.map { !lockStore.isVisuallyLocked($0) } != false
    }

    private func presentationReady(id: UUID) {
        guard presentableRequest?.id == id else { return }
        visibleApprovalID = id
        gate.presentationReady(id: id)
    }

    private func resolve(id: UUID, allowed: Bool) {
        guard presentableRequest?.id == id else { return }
        visibleApprovalID = nil
        gate.presentationReady(id: id)
        gate.resolve(id: id, allowed: allowed)
    }
}

@MainActor
struct AIApprovalExpiredNoticeModifier: ViewModifier {
    @ObservedObject private var gate = RemoteServerAIConfirmationGate.shared
    @ObservedObject private var lockStore = SessionLockStore.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.alert("此审核已失效", isPresented: Binding(
            get: { gate.showsExpiredNotice && scenePhase == .active && !lockStore.appIsLocked },
            set: { if !$0 { gate.dismissExpiredNotice() } }
        )) {
            Button("确定", role: .cancel) { gate.dismissExpiredNotice() }
        }
    }
}

private struct SessionLockGateOverlay: View {
    let sessionId: String?

    @ObservedObject private var store = SessionLockStore.shared
    @Environment(\.scenePhase) private var scenePhase
    /// True while an LAContext prompt is in flight — suppresses repeated
    /// auto-prompts when the system overlay itself transiently resigns
    /// the chat view.
    @State private var promptInFlight = false
    /// Set after a failed / cancelled prompt so the overlay renders a
    /// tap-to-retry affordance instead of immediately re-prompting.
    @State private var attemptFailed = false

    var body: some View {
        Group {
            if shouldShow {
                gateView
            }
        }
        .onAppear { evaluate(reason: "onAppear") }
        .onDisappear {
            // [T-faceid-lock-on-exit 2026-05-21] "Lock on exit" mode
            // (idleTimeoutSeconds < 0): clear this session's unlock as
            // soon as the chat view leaves the screen (user popped back
            // to the sidebar / pushed a settings page / navigated to
            // another session). Without this, the unlock stamp survives
            // until the app backgrounds, which doesn't match the user's
            // intent of "locking the moment I leave this chat".
            //
            // Positive idle windows are NOT cleared here — they keep
            // the stamp so navigating away and back within the window
            // doesn't re-prompt for Face ID.
            if let sid = sessionId, store.isLocked(sid), store.idleTimeoutSeconds < 0 {
                store.clearUnlock(sid)
                attemptFailed = false
            }
        }
        .onChange(of: scenePhase) { newPhase in
            handleScene(newPhase)
        }
        .onChange(of: sessionId) { _ in
            attemptFailed = false
            promptInFlight = false
            evaluate(reason: "sessionIdChanged")
        }
    }

    private var shouldShow: Bool {
        guard let sid = sessionId, !sid.isEmpty else { return false }
        return store.isVisuallyLocked(sid)
    }

    private var gateView: some View {
        ZStack {
            Rectangle()
                .fill(.regularMaterial)
                .ignoresSafeArea()
                .overlay {
                    Color(UIColor.systemBackground).opacity(0.4)
                        .ignoresSafeArea()
                }

            VStack(spacing: 18) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 56, weight: .light))
                    .foregroundStyle(.secondary)

                Text("This session is locked")
                    .font(.system(size: 18, weight: .semibold))

                Text(attemptFailed
                     ? "Authentication failed. Tap to try again."
                     : "Tap to unlock with \(BiometricAuth.biometryDisplayName)")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    promptForBiometricUnlock()
                } label: {
                    Label(attemptFailed
                          ? String(localized: "Try again")
                          : String(localized: "Unlock"),
                          systemImage: "faceid")
                        .font(.system(size: 16, weight: .semibold))
                        .padding(.horizontal, 22).padding(.vertical, 10)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 32)
        }
        .contentShape(Rectangle())
        .onTapGesture { promptForBiometricUnlock() }
        .transition(.opacity)
    }

    private func evaluate(reason: String) {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard store.globalEnabled, BiometricAuth.isAvailable else { return }
        guard store.isLocked(sid) else { return }
        store.relockIfIdleExpired(sid)
        guard !store.isCurrentlyUnlocked(sid) else { return }
        guard !promptInFlight, !attemptFailed else { return }
        promptForBiometricUnlock()
    }

    private func promptForBiometricUnlock() {
        guard let sid = sessionId, !sid.isEmpty else { return }
        guard !promptInFlight else { return }
        promptInFlight = true
        Task { @MainActor in
            let reason = String(localized: "Unlock this chat session")
            let ok = await BiometricAuth.authenticate(reason: reason)
            promptInFlight = false
            if ok {
                store.noteUnlock(sid)
                attemptFailed = false
            } else {
                attemptFailed = true
            }
        }
    }

    private func handleScene(_ phase: ScenePhase) {
        switch phase {
        case .background, .inactive:
            // [T-faceid-lock-background-timeout 2026-05-21] Previously
            // cleared the per-session unlock stamp unconditionally on
            // background/inactive, which made the idle timeout setting
            // (e.g. "10 minutes") behave as if it were "Lock on exit":
            // any backgrounding instantly re-locked the chat. Honor the
            // user's chosen idle window now — only clear the unlock if
            // they explicitly chose "Lock on exit" (idle < 0). For
            // positive idle values the stamp is kept and re-evaluated
            // on .active via evictIdleExpired() + evaluate().
            if let sid = sessionId, store.isLocked(sid) {
                if store.idleTimeoutSeconds < 0 {
                    store.clearUnlock(sid)
                }
                attemptFailed = false
            }
        case .active:
            store.evictIdleExpired()
            evaluate(reason: "scenePhase.active")
        @unknown default:
            break
        }
    }
}

// MARK: - Mic Button (touch-release activation)

/// Mic button that triggers on touch-release (finger lift) to avoid accidental activation.
/// Press highlight is provided via GestureState.
private struct MicButton: View {
    @ObservedObject var speechManager: SpeechRecognitionManager
    @Binding var inputFocused: Bool
    /// Opens the voice-input (VAD) panel. The mic button no longer drives the
    /// in-bar SFSpeech live dictation directly — the panel (with the configured
    /// ASR provider, or the offline System fallback) is the single voice entry
    /// point. The SpeechRecognitionManager path stays in place but is no longer
    /// triggered from here.
    var onTap: () -> Void = {}
    /// True while inline voice mode is active — the button flips to a "T" glyph
    /// that switches back to text input.
    var isVoiceActive: Bool = false
    /// Press feedback for the custom-gesture button.
    @State private var micPressed = false

    private static let diameter: CGFloat = 34

    var body: some View {
        // NOT a Button: SwiftUI's Button has a generous system touch-slop / touch-
        // up tolerance that fires when the finger lifts slightly outside, or moves
        // a little during a scroll/drag — which made this toggle very easy to
        // mis-tap. We use a DragGesture(minimumDistance: 0) and only activate when
        // BOTH the press and release land inside the circle AND movement is tiny.
        // In voice mode: a keyboard glyph = switch back to text input. The keyboard
        // glyph is wider than the mic, so render it ~4pt smaller for parity.
        Image(systemName: isVoiceActive ? "keyboard" : "mic")
            .font(.system(size: isVoiceActive ? 15 : 18, weight: .medium))
            .foregroundStyle(ChatColors.secondaryText)
            .frame(width: Self.diameter, height: Self.diameter)
            .background(ChatColors.inputIconBg)
            .clipShape(Circle())
            .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
            .scaleEffect(micPressed ? 0.9 : 1.0)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        micPressed = Self.isInside(value.location)
                    }
                    .onEnded { value in
                        let started = Self.isInside(value.startLocation)
                        let ended = Self.isInside(value.location)
                        let moved = hypot(value.translation.width, value.translation.height)
                        micPressed = false
                        guard started, ended, moved < 10 else { return }
                        inputFocused = false
                        onTap()
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isVoiceActive
                ? Text("Switch to text input", comment: "Mic button exits voice mode")
                : Text("Voice input", comment: "Mic button opens voice panel"))
    }

    /// Whether a point (in the button's local space) is within the visible circle.
    private static func isInside(_ p: CGPoint) -> Bool {
        let r = diameter / 2
        let dx = p.x - r, dy = p.y - r
        return (dx * dx + dy * dy) <= r * r
    }
}

// MARK: - Speech Language Picker Sheet

private struct SpeechLanguagePickerSheet: View {
    @ObservedObject var speechManager: SpeechRecognitionManager
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var filteredLocales: [Locale] {
        if searchText.isEmpty { return speechManager.availableLocales }
        let query = searchText.lowercased()
        return speechManager.availableLocales.filter { loc in
            let name = speechManager.displayName(for: loc).lowercased()
            let id = loc.identifier.lowercased()
            return name.contains(query) || id.contains(query)
        }
    }

    /// Indices where the preferred/non-preferred boundary lies for section headers.
    private var preferredCodes: Set<String> {
        Set(Locale.preferredLanguages.map { Locale(identifier: $0).language.languageCode?.identifier ?? "" })
    }

    var body: some View {
        NavigationStack {
            List {
                let preferred = filteredLocales.filter { preferredCodes.contains($0.language.languageCode?.identifier ?? "") }
                let others = filteredLocales.filter { !preferredCodes.contains($0.language.languageCode?.identifier ?? "") }

                if !preferred.isEmpty {
                    Section(String(localized: "Preferred", comment: "Section header for preferred speech languages")) {
                        ForEach(preferred, id: \.identifier) { loc in
                            languageRow(loc)
                        }
                    }
                }

                if !others.isEmpty {
                    Section(String(localized: "All Languages", comment: "Section header for all speech languages")) {
                        ForEach(others, id: \.identifier) { loc in
                            languageRow(loc)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: Text("Search Languages", comment: "Search field placeholder for speech language picker"))
            .navigationTitle(Text("Voice Language", comment: "Navigation title for speech language picker"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done", comment: "Dismiss speech language picker")) {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func languageRow(_ loc: Locale) -> some View {
        Button {
            speechManager.setLanguage(loc)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(speechManager.displayName(for: loc))
                        .foregroundStyle(.primary)
                    Text(loc.identifier)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if loc.identifier == speechManager.locale.identifier {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.semibold)
                }
            }
        }
    }
}

// MARK: - Compact Summary Sheet

struct CompactSummarySheet: View {
    let summary: String
    /// Optional revert action. When provided, a "Revert Compact" button is shown
    /// below the summary; tapping it invokes the closure (typically wired to
    /// AIChatViewModel.revertCompact()) and dismisses the sheet.
    var onRevert: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var showRevertConfirm = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SelectableTextView(text: summary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                if onRevert != nil {
                    Divider()
                    Button(role: .destructive) {
                        showRevertConfirm = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward")
                            Text(String(localized: "Revert Compact"))
                        }
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                }
            }
            .navigationTitle(String(localized: "Compact Summary"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = summary
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc.fill")
                            .foregroundStyle(copied ? .green : .secondary)
                    }
                }
            }
            .alert(String(localized: "Revert this compact?"), isPresented: $showRevertConfirm) {
                Button(String(localized: "Cancel"), role: .cancel) {}
                Button(String(localized: "Revert"), role: .destructive) {
                    let action = onRevert
                    dismiss()
                    action?()
                }
            } message: {
                Text(String(localized: "The summary will be discarded and the messages it covered will become active again. This may push the conversation past the model's context window — if that happens, long-press a message to re-compact from that point."))
            }
        }
        .presentationDetents([.large])
    }
}

/// UITextView wrapper for efficient rendering of long selectable text.
private struct SelectableTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.font = .systemFont(ofSize: 14)
        tv.textColor = .label
        tv.backgroundColor = .clear
        tv.textContainerInset = UIEdgeInsets(top: 0, left: 0, bottom: 20, right: 0)
        tv.textContainer.lineFragmentPadding = 0
        tv.showsVerticalScrollIndicator = true
        tv.alwaysBounceVertical = true
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        if tv.text != text {
            tv.text = text
        }
    }
}

// MARK: - Token Usage Sheet

private struct TokenUsageSheet: View {
    @ObservedObject var vm: AIChatViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let s = vm.sessionTokenStats

                Section("上下文") {
                    StatRow(label: "已用上下文", value: formatted(s.context), icon: "text.alignleft")
                    if let window = vm.currentModelContextWindow {
                        StatRow(label: "上下文窗口", value: formatted(window), icon: "arrow.left.and.right")
                    }
                    if let maxOut = vm.currentModelMaxOutputTokens {
                        StatRow(label: "最大输出", value: formatted(maxOut), icon: "arrow.up.to.line")
                    }
                }

                if let thinkingInfo = vm.currentModelThinkingInfo {
                    Section("思考过程") {
                        StatRow(label: "思考过程", value: thinkingInfo.enabled ? "开启" : "关闭", icon: "brain.head.profile", customIcon: Image(systemName: "brain.head.profile"))
                        if thinkingInfo.enabled {
                            StatRow(label: "强度", value: thinkingInfo.level, icon: "slider.horizontal.3")
                        }
                        StatRow(label: "模型支持", value: thinkingInfo.supported ? "支持" : "不支持", icon: "checkmark.circle")
                    }
                }

                Section("Token（本次会话）") {
                    let inputTotal = s.input + s.cacheRead + s.cacheWrite
                    StatRow(label: "输入（含缓存）", value: formatted(inputTotal), icon: "arrow.down.circle")
                    StatRow(label: "输出", value: formatted(s.output), icon: "arrow.up.circle")
                }

                Section("缓存（本次会话）") {
                    StatRow(label: "缓存读取", value: formatted(s.cacheRead), icon: "arrow.triangle.2.circlepath")
                    StatRow(label: "缓存写入", value: formatted(s.cacheWrite), icon: "square.and.arrow.down")
                    // [T-ios-token-usage-cache-hit-rate] Cache hit rate = cache read
                    // over total input (incl. cache) — the same denominator as the
                    // "Input (incl. cache)" row above (input + cacheRead + cacheWrite).
                    // Shows how much of this session's input was served from cache.
                    let totalInput = s.input + s.cacheRead + s.cacheWrite
                    if totalInput > 0 && s.cacheRead > 0 {
                        let hitRate = Double(s.cacheRead) / Double(totalInput) * 100
                        StatRow(label: "缓存命中率", value: String(format: "%.1f%%", hitRate), icon: "percent")
                    }
                }

                Section("速度") {
                    let speed = vm.sessionOutputTokensPerSecond
                    StatRow(label: "输出速度", value: speed > 0 ? String(format: "%.1f token/s", speed) : "—", icon: "speedometer")
                }

                Section("智能体循环") {
                    StatRow(label: "循环次数", value: "\(s.loopCount)", icon: "repeat")
                }
            }
            .navigationTitle("会话 Token 使用情况")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func formatted(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }
}

private struct StatRow: View {
    let label: LocalizedStringKey
    let value: String
    let icon: String
    var customIcon: Image?

    var body: some View {
        HStack {
            if let customIcon {
                Label {
                    Text(label)
                } icon: {
                    customIcon
                        .resizable()
                        .frame(width: 14, height: 14)
                }
            } else {
                Label(label, systemImage: icon)
            }
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }
}

// MARK: - Empty Chat Welcome

/// Android-inspired first-chat welcome state. The input bar remains owned by
/// AIChatView; this view only occupies the empty message area and deliberately
/// avoids putting the workspace explanation in front of a first-time user.
private struct EmptyChatWelcomeView: View {
    var body: some View {
        VStack(spacing: 18) {
            SoulAvatarView(size: 84)

            Text("有什么我可以帮到你的吗？")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(ChatColors.primaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 40)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("有什么我可以帮到你的吗？")
    }
}


// MARK: - Session Loading Card

/// Three-dot carousel indicator: dots pulse in a staggered wave. The single
/// loading language for the session-entry path (loading card, in-place reload,
/// kernel boot) — replaces every system ProgressView spinner there, so the
/// old "菊花" never appears after / alongside the new loading UI.
struct LoadingDotsView: View {
    var dotSize: CGFloat = 10
    var color: Color = .accentColor
    @State private var animating = false

    var body: some View {
        HStack(spacing: dotSize * 0.7) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(color)
                    .frame(width: dotSize, height: dotSize)
                    .scaleEffect(animating ? 1.0 : 0.55)
                    .opacity(animating ? 0.95 : 0.3)
                    .animation(
                        .easeInOut(duration: 0.5)
                            .repeatForever(autoreverses: true)
                            .delay(Double(i) * 0.16),
                        value: animating
                    )
            }
        }
        .onAppear { animating = true }
    }
}

/// Loading placeholder shown while ENTERING a session whose messages haven't
/// loaded yet — replaces the bare system spinner for that first-open moment
/// (black screen → lone spinner → content snap). Just the bare three-dot
/// carousel, centered — no card container or label (visual-simplification
/// feedback: the rounded material box + "Loading conversation…" text read as
/// too heavy). The container's transition fades/scales it out when loading
/// completes. Reload paths with content on screen never show this — see the
/// isLoadingSession overlay in AIChatView.
private struct SessionLoadingCard: View {
    var body: some View {
        LoadingDotsView(dotSize: 8)
            .frame(height: 24)
    }
}

/// [voice-correction §6] Build the conversation context for a correction: the last user
/// message and the agent reply that followed it.
///
/// Reads the in-memory `messages` the chat is already rendering — §12.1 explicitly forbids
/// a DB query here, since this runs on the correction path. Both halves are truncated by
/// `ConversationContextTruncator` (500-char soft cap, extended to the next sentence
/// terminator so a quoted fragment never ends mid-sentence).
///
/// This is what lets correction work on a FRESH INSTALL. With both learned tables empty and
/// no context, the prompt has no evidence at all and the model correctly refuses to change
/// anything — which is exactly why the suggestion icon never appeared on a new device.
func voiceCorrectionContext(from messages: [ChatMessage]) -> ConversationContext {
    // Budgeted builder (2026-07-16): sentence-split + segment + rarity-rank the
    // recent turns, expanding the message count under a 5k-char budget, instead
    // of the original "last user + reply, first 500 chars each". §12.1 still
    // holds — this reads only the in-memory messages the chat is rendering.
    // Only real conversation turns feed the context. compactDivider and
    // systemInfo rows would otherwise be classified as "assistant" and leak
    // UI copy into the rare-terms digest.
    let source = messages
        .filter { $0.role == .user || $0.role == .assistant }
        .map { msg -> CorrectionSourceMessage in
            // Assistant turns keep their prose in `blocks` (text blocks), not
            // in `content` — reading only `content` silently dropped every AI
            // reply from the correction context. `content` can also hold a
            // stale FRAGMENT alongside full blocks (observed: a 34-char title
            // while the reply lived in blocks), so for assistant turns the
            // text blocks are the source of truth and `content` is only the
            // fallback. Tool/thinking/info blocks stay out — their payloads
            // are commands and traces, not conversational vocabulary.
            var text = msg.content
            if msg.role == .assistant, !msg.blocks.isEmpty {
                let blockText = msg.blocks
                    .filter { $0.kind == .text }
                    .map(\.content)
                    .joined(separator: "\n")
                if !blockText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = blockText
                }
            }
            return CorrectionSourceMessage(role: msg.role == .user ? .user : .assistant,
                                           text: TypedVocabularyBuilder.stripAttachmentMarkup(text))
        }
    return CorrectionContextBuilder.build(messages: source)
}

/// [T-browser-download-ux-v2] Sheet item for "Show in Files" from the
/// downloads panel: opens the file browser rooted at the session workspace
/// and highlights this filename.
struct DownloadLocateTarget: Identifiable {
    let filename: String
    var id: String { filename }
}
