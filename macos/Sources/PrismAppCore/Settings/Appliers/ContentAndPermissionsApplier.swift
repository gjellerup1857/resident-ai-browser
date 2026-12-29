import Foundation
import PrismCoreBindings
import PrismCoreService

// MARK: - Site Permission Kind & Chromium Content Setting Mapping

/// Supported website permission categories managed in Settings -> 內容 -> 網站權限預設行為.
public enum PrismSitePermissionKind: String, CaseIterable, Identifiable, Sendable, Codable, Hashable {
    case location
    case camera
    case microphone
    case notifications
    case clipboard

    public var id: String { rawValue }

    /// Canonical Chromium / CEF preference key under `CefRequestContext::SetPreference`.
    public var cefPreferenceKey: String {
        switch self {
        case .location:
            return CefContentPreferenceBatch.geolocationPrefKey
        case .camera:
            return CefContentPreferenceBatch.cameraPrefKey
        case .microphone:
            return CefContentPreferenceBatch.microphonePrefKey
        case .notifications:
            return CefContentPreferenceBatch.notificationsPrefKey
        case .clipboard:
            return CefContentPreferenceBatch.clipboardPrefKey
        }
    }

    /// Corresponding `BrowserPreferencesStore.Keys` persistence key.
    public var preferencesStoreKey: String {
        switch self {
        case .location:
            return BrowserPreferencesStore.Keys.sitePermissionLocation
        case .camera:
            return BrowserPreferencesStore.Keys.sitePermissionCamera
        case .microphone:
            return BrowserPreferencesStore.Keys.sitePermissionMicrophone
        case .notifications:
            return BrowserPreferencesStore.Keys.sitePermissionNotifications
        case .clipboard:
            return BrowserPreferencesStore.Keys.sitePermissionClipboard
        }
    }

    public var displayName: String {
        switch self {
        case .location:
            return "定位"
        case .camera:
            return "相機"
        case .microphone:
            return "麥克風"
        case .notifications:
            return "通知"
        case .clipboard:
            return "剪貼簿"
        }
    }
}

/// Chromium `ContentSetting` numeric values used by `profile.default_content_setting_values.*`.
/// Matches Chromium's `CONTENT_SETTING_ALLOW = 1`, `CONTENT_SETTING_BLOCK = 2`, `CONTENT_SETTING_ASK = 3`.
public enum CefContentSettingValue: Int, CaseIterable, Sendable, Codable, Hashable {
    case allow = 1
    case block = 2
    case ask = 3

    public init(policy: SitePermissionPolicy) {
        switch policy {
        case .ask:
            self = .ask
        case .block:
            self = .block
        }
    }
}

/// Immutable snapshot of Chromium/CEF preference key-value pairs derived from Content & Site Permissions settings.
public struct CefContentPreferenceBatch: Sendable, Equatable {
    public static let geolocationPrefKey = "profile.default_content_setting_values.geolocation"
    public static let cameraPrefKey = "profile.default_content_setting_values.media_stream_camera"
    public static let microphonePrefKey = "profile.default_content_setting_values.media_stream_mic"
    public static let notificationsPrefKey = "profile.default_content_setting_values.notifications"
    public static let clipboardPrefKey = "profile.default_content_setting_values.clipboard"
    public static let alwaysOpenPdfExternallyPrefKey = "plugins.always_open_pdf_externally"

    public let geolocationSetting: Int
    public let cameraSetting: Int
    public let microphoneSetting: Int
    public let notificationsSetting: Int
    public let clipboardSetting: Int
    public let alwaysOpenPdfExternally: Bool

    public init(
        geolocationSetting: Int,
        cameraSetting: Int,
        microphoneSetting: Int,
        notificationsSetting: Int,
        clipboardSetting: Int,
        alwaysOpenPdfExternally: Bool
    ) {
        self.geolocationSetting = geolocationSetting
        self.cameraSetting = cameraSetting
        self.microphoneSetting = microphoneSetting
        self.notificationsSetting = notificationsSetting
        self.clipboardSetting = clipboardSetting
        self.alwaysOpenPdfExternally = alwaysOpenPdfExternally
    }

    /// Integer preferences ready to apply to `CefRequestContext::SetPreference`.
    public var intPreferences: [String: Int] {
        [
            Self.geolocationPrefKey: geolocationSetting,
            Self.cameraPrefKey: cameraSetting,
            Self.microphonePrefKey: microphoneSetting,
            Self.notificationsPrefKey: notificationsSetting,
            Self.clipboardPrefKey: clipboardSetting,
        ]
    }

    /// Boolean preferences ready to apply to `CefRequestContext::SetPreference`.
    public var boolPreferences: [String: Bool] {
        [
            Self.alwaysOpenPdfExternallyPrefKey: alwaysOpenPdfExternally,
        ]
    }
}

// MARK: - Content & Permissions Live Settings Applier

/// Live settings applier bridging Settings -> 內容 & 網站權限 (`BrowserPreferencesBroadcast`)
/// into Chromium/CEF preference batches, media autoplay guard scripts, per-origin permission decisions,
/// YouTube live 4x guard activation, and Zero-AI-safe auto-reader triggering.
@MainActor
public final class ContentAndPermissionsApplier {
    /// Minimum estimated article word count before automatic reader mode may engage.
    public static let defaultMinimumAutoReaderWordCount: Int = 250

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: ContentPermissionsObserverBox
    private let zeroAiEvaluator: ZeroAiPolicyEvaluator
    private let zeroAiPolicyProvider: @MainActor () -> SecurityPolicyConfig

    /// Per-origin permission overrides keyed by normalized origin (`scheme://host[:port]`).
    private var originPermissionOverrides: [String: [PrismSitePermissionKind: SitePermissionPolicy]] = [:]

    public private(set) var mediaAutoplayPolicy: MediaAutoplayPolicy
    public private(set) var pdfViewingMode: PdfViewingMode
    public private(set) var youtubeLive4xGuardEnabled: Bool
    public private(set) var autoReaderModeEnabled: Bool

    public private(set) var locationPermission: SitePermissionPolicy
    public private(set) var cameraPermission: SitePermissionPolicy
    public private(set) var microphonePermission: SitePermissionPolicy
    public private(set) var notificationsPermission: SitePermissionPolicy
    public private(set) var clipboardPermission: SitePermissionPolicy

    public let minimumAutoReaderWordCount: Int

    /// Invoked whenever a Chromium/CEF preference batch should be pushed to active `CefRequestContext` instances.
    public var onApplyCefPreferences: ((CefContentPreferenceBatch) -> Void)?
    /// Invoked when `mediaAutoplayPolicy` changes, supplying both the policy and compiled JS guard script.
    public var onAutoplayPolicyChanged: ((MediaAutoplayPolicy, String) -> Void)?
    /// Invoked when `youtubeLive4xGuardEnabled` changes.
    public var onYoutubeLive4xGuardChanged: ((Bool) -> Void)?
    /// Invoked when `autoReaderModeEnabled` changes.
    public var onAutoReaderModeChanged: ((Bool) -> Void)?
    /// Invoked whenever any global default site permission changes.
    public var onSitePermissionsChanged: (([PrismSitePermissionKind: SitePermissionPolicy]) -> Void)?

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        zeroAiConfigPath: String = "",
        zeroAiPolicyProvider: @escaping @MainActor () -> SecurityPolicyConfig = { .safeDefault },
        minimumAutoReaderWordCount: Int = ContentAndPermissionsApplier.defaultMinimumAutoReaderWordCount
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = ContentPermissionsObserverBox(center: notificationCenter)
        self.zeroAiEvaluator = ZeroAiPolicyEvaluator(zeroAiConfigPath: zeroAiConfigPath)
        self.zeroAiPolicyProvider = zeroAiPolicyProvider
        self.minimumAutoReaderWordCount = max(1, minimumAutoReaderWordCount)

        let builtInPdfFallback = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.builtInPdfViewerEnabled,
            default: true
        )
        self.mediaAutoplayPolicy = preferencesStore.loadMediaAutoplayPolicy()
        self.pdfViewingMode = preferencesStore.loadPdfViewingMode(fallbackBuiltInEnabled: builtInPdfFallback)
        self.youtubeLive4xGuardEnabled = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.youtubeLive4xGuardEnabled,
            default: true
        )
        self.autoReaderModeEnabled = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.autoReaderModeEnabled,
            default: false
        )

        self.locationPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionLocation,
            default: .ask
        )
        self.cameraPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionCamera,
            default: .ask
        )
        self.microphonePermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionMicrophone,
            default: .ask
        )
        self.notificationsPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionNotifications,
            default: .ask
        )
        self.clipboardPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionClipboard,
            default: .ask
        )

        registerNotificationObservers()
    }

    public convenience init(
        coreService: PrismCoreService,
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        minimumAutoReaderWordCount: Int = ContentAndPermissionsApplier.defaultMinimumAutoReaderWordCount
    ) {
        self.init(
            preferencesStore: preferencesStore,
            notificationCenter: notificationCenter,
            zeroAiConfigPath: coreService.zeroAiConfigPath,
            zeroAiPolicyProvider: { coreService.getSecurityPolicy() },
            minimumAutoReaderWordCount: minimumAutoReaderWordCount
        )
    }

    /// Snapshot of all five global default site permissions.
    public var currentSitePermissions: [PrismSitePermissionKind: SitePermissionPolicy] {
        [
            .location: locationPermission,
            .camera: cameraPermission,
            .microphone: microphonePermission,
            .notifications: notificationsPermission,
            .clipboard: clipboardPermission,
        ]
    }

    /// Reloads all content and site permission preferences directly from `BrowserPreferencesStore`.
    public func reloadFromStore() {
        let builtInPdfFallback = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.builtInPdfViewerEnabled,
            default: true
        )
        mediaAutoplayPolicy = preferencesStore.loadMediaAutoplayPolicy()
        pdfViewingMode = preferencesStore.loadPdfViewingMode(fallbackBuiltInEnabled: builtInPdfFallback)
        youtubeLive4xGuardEnabled = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.youtubeLive4xGuardEnabled,
            default: true
        )
        autoReaderModeEnabled = preferencesStore.loadBool(
            forKey: BrowserPreferencesStore.Keys.autoReaderModeEnabled,
            default: false
        )

        locationPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionLocation,
            default: .ask
        )
        cameraPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionCamera,
            default: .ask
        )
        microphonePermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionMicrophone,
            default: .ask
        )
        notificationsPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionNotifications,
            default: .ask
        )
        clipboardPermission = preferencesStore.loadSitePermission(
            forKey: BrowserPreferencesStore.Keys.sitePermissionClipboard,
            default: .ask
        )
    }

    /// Synchronously pushes all current preferences through registered callbacks (e.g., on browser startup).
    public func applyCurrentPreferences() {
        onApplyCefPreferences?(buildCefPreferenceBatch())
        onAutoplayPolicyChanged?(
            mediaAutoplayPolicy,
            buildAutoplayGuardScript(policy: mediaAutoplayPolicy)
        )
        onYoutubeLive4xGuardChanged?(youtubeLive4xGuardEnabled)
        onAutoReaderModeChanged?(autoReaderModeEnabled)
        onSitePermissionsChanged?(currentSitePermissions)
    }

    // MARK: - Chromium / CEF Preference Batch

    /// Maps a `SitePermissionPolicy` to its Chromium `ContentSetting` integer code (`allow=1`, `block=2`, `ask=3`).
    public static func cefContentSettingValue(for policy: SitePermissionPolicy) -> Int {
        CefContentSettingValue(policy: policy).rawValue
    }

    /// Builds the full Chromium preference batch covering the 5 default site permissions and PDF viewing mode.
    public func buildCefPreferenceBatch() -> CefContentPreferenceBatch {
        CefContentPreferenceBatch(
            geolocationSetting: Self.cefContentSettingValue(for: locationPermission),
            cameraSetting: Self.cefContentSettingValue(for: cameraPermission),
            microphoneSetting: Self.cefContentSettingValue(for: microphonePermission),
            notificationsSetting: Self.cefContentSettingValue(for: notificationsPermission),
            clipboardSetting: Self.cefContentSettingValue(for: clipboardPermission),
            alwaysOpenPdfExternally: pdfViewingMode == .download
        )
    }

    // MARK: - Media Autoplay Guard Script

    /// Returns the injected autoplay guard JavaScript for the given `MediaAutoplayPolicy`.
    /// - `.allow`: returns an empty string (`""`).
    /// - `.blockAudio`: mutes/pauses unmuted media playback before a trusted user gesture.
    /// - `.blockAll`: blocks all ungestured audio and video playback (including muted autoplay).
    public func buildAutoplayGuardScript(policy: MediaAutoplayPolicy) -> String {
        switch policy {
        case .allow:
            return ""
        case .blockAudio:
            return Self.makeAutoplayGuardScript(policyIdentifier: "blockAudio")
        case .blockAll:
            return Self.makeAutoplayGuardScript(policyIdentifier: "blockAll")
        }
    }

    /// Convenience helper building the guard script for the currently active `mediaAutoplayPolicy`.
    public func buildActiveAutoplayGuardScript() -> String {
        buildAutoplayGuardScript(policy: mediaAutoplayPolicy)
    }

    private static func makeAutoplayGuardScript(policyIdentifier: String) -> String {
        """
        (function() {
          'use strict';
          try {
            var protocol = (window.location && window.location.protocol) || '';
            if (protocol === 'prism:' || protocol === 'chrome-extension:' || protocol === 'about:' || protocol === 'devtools:') {
              return;
            }
            window.__prismAutoplayPolicy = '\(policyIdentifier)';
            if (window.__prismAutoplayGuardInstalled) {
              return;
            }
            window.__prismAutoplayGuardInstalled = true;
            window.__prismAutoplayHasUserGesture = false;

            var markGesture = function(event) {
              if (!event || event.isTrusted !== false) {
                window.__prismAutoplayHasUserGesture = true;
              }
            };
            ['pointerdown', 'mousedown', 'keydown', 'touchstart', 'click'].forEach(function(evt) {
              window.addEventListener(evt, markGesture, { capture: true, passive: true });
            });

            var hasUserActivation = function() {
              if (window.__prismAutoplayHasUserGesture) {
                return true;
              }
              var ua = navigator && navigator.userActivation;
              return Boolean(ua && (ua.hasBeenActive || ua.isActive));
            };

            var proto = window.HTMLMediaElement && window.HTMLMediaElement.prototype;
            if (!proto || typeof proto.play !== 'function') {
              return;
            }

            var nativePlay = proto.play;
            Object.defineProperty(proto, 'play', {
              configurable: true,
              writable: true,
              value: function prismGuardedPlay() {
                var activePolicy = window.__prismAutoplayPolicy || 'allow';
                if (activePolicy === 'allow' || hasUserActivation()) {
                  return nativePlay.apply(this, arguments);
                }

                if (activePolicy === 'blockAll') {
                  try { this.pause(); } catch (_) {}
                  return Promise.reject(
                    new DOMException('Autoplay blocked by Prism policy', 'NotAllowedError')
                  );
                }

                if (activePolicy === 'blockAudio') {
                  var hasAudibleOutput = !this.muted && this.volume !== 0;
                  if (hasAudibleOutput) {
                    var isAudioOnly = (this.tagName || '').toUpperCase() === 'AUDIO';
                    this.muted = true;
                    try { this.setAttribute('data-prism-autoplay-muted', '1'); } catch (_) {}
                    if (isAudioOnly) {
                      try { this.pause(); } catch (_) {}
                      return Promise.reject(
                        new DOMException('Autoplay with audio blocked by Prism policy', 'NotAllowedError')
                      );
                    }
                  }
                  return nativePlay.apply(this, arguments);
                }

                return nativePlay.apply(this, arguments);
              }
            });

            document.addEventListener('play', function(event) {
              var activePolicy = window.__prismAutoplayPolicy || 'allow';
              if (activePolicy === 'allow' || hasUserActivation()) {
                return;
              }
              var target = event && event.target;
              if (!target || !(target instanceof window.HTMLMediaElement)) {
                return;
              }
              if (activePolicy === 'blockAll') {
                try { target.pause(); } catch (_) {}
                return;
              }
              if (activePolicy === 'blockAudio' && !target.muted && target.volume !== 0) {
                target.muted = true;
                try { target.setAttribute('data-prism-autoplay-muted', '1'); } catch (_) {}
                if ((target.tagName || '').toUpperCase() === 'AUDIO') {
                  try { target.pause(); } catch (_) {}
                }
              }
            }, true);
          } catch (_) {}
        })();
        """
    }

    // MARK: - Site Permission Evaluation (Origin Override + Global Default)

    /// Returns the active global default `SitePermissionPolicy` for a given permission kind.
    public func defaultSitePermission(for kind: PrismSitePermissionKind) -> SitePermissionPolicy {
        switch kind {
        case .location:
            return locationPermission
        case .camera:
            return cameraPermission
        case .microphone:
            return microphonePermission
        case .notifications:
            return notificationsPermission
        case .clipboard:
            return clipboardPermission
        }
    }

    /// Evaluates the effective `SitePermissionPolicy` for a CEF `OnShowPermissionPrompt` or
    /// `OnRequestMediaAccessPermission` callback, checking per-origin overrides first and falling back
    /// to the global default policy.
    public func evaluateSitePermission(
        _ kind: PrismSitePermissionKind,
        forOrigin origin: String
    ) -> SitePermissionPolicy {
        if let normalized = Self.normalizedOrigin(from: origin),
           let overridePolicy = originPermissionOverrides[normalized]?[kind]
        {
            return overridePolicy
        }
        return defaultSitePermission(for: kind)
    }

    /// Evaluates the effective Chromium `CefContentSettingValue` for a permission kind and origin.
    public func evaluateCefContentSetting(
        _ kind: PrismSitePermissionKind,
        forOrigin origin: String
    ) -> CefContentSettingValue {
        CefContentSettingValue(policy: evaluateSitePermission(kind, forOrigin: origin))
    }

    /// Sets or removes a per-origin permission override. Passing `nil` removes the override for `(origin, kind)`.
    public func setSitePermissionOverride(
        _ policy: SitePermissionPolicy?,
        for kind: PrismSitePermissionKind,
        origin: String
    ) {
        guard let normalized = Self.normalizedOrigin(from: origin) else { return }
        if let policy {
            var perOrigin = originPermissionOverrides[normalized] ?? [:]
            perOrigin[kind] = policy
            originPermissionOverrides[normalized] = perOrigin
        } else {
            originPermissionOverrides[normalized]?.removeValue(forKey: kind)
            if originPermissionOverrides[normalized]?.isEmpty == true {
                originPermissionOverrides.removeValue(forKey: normalized)
            }
        }
    }

    /// Returns the explicit per-origin override for `(origin, kind)`, if configured.
    public func sitePermissionOverride(
        for kind: PrismSitePermissionKind,
        origin: String
    ) -> SitePermissionPolicy? {
        guard let normalized = Self.normalizedOrigin(from: origin) else { return nil }
        return originPermissionOverrides[normalized]?[kind]
    }

    /// Clears all per-origin overrides for a single origin.
    public func clearSitePermissionOverrides(forOrigin origin: String) {
        guard let normalized = Self.normalizedOrigin(from: origin) else { return }
        originPermissionOverrides.removeValue(forKey: normalized)
    }

    /// Clears all per-origin permission overrides across all origins.
    public func clearAllSitePermissionOverrides() {
        originPermissionOverrides.removeAll()
    }

    /// Normalizes a URL or origin string into canonical `scheme://host[:nonDefaultPort]` form.
    /// Returns `nil` for empty, schemeless, or hostless strings.
    public static func normalizedOrigin(from rawOrigin: String) -> String? {
        let trimmed = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              !rawScheme.isEmpty,
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        let cleanHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleanHost.isEmpty else { return nil }

        let bareHost: String
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") {
            bareHost = String(cleanHost.dropFirst().dropLast())
        } else {
            bareHost = cleanHost
        }
        guard !bareHost.isEmpty else { return nil }

        let formattedHost = bareHost.contains(":") ? "[\(bareHost)]" : bareHost
        if let port = components.port {
            let isDefaultPort = (rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(rawScheme)://\(formattedHost):\(port)"
            }
        }
        return "\(rawScheme)://\(formattedHost)"
    }

    // MARK: - Auto Reader Mode & YouTube Live 4x Guard Decisions

    /// Determines whether automatic Reader Mode should engage for a loaded page.
    /// Strictly enforces:
    /// 1. `autoReaderModeEnabled == true`
    /// 2. `isInternalPage == false`
    /// 3. Valid `http` or `https` URL with a non-empty host
    /// 4. Not blocked by Zero-AI sensitive domain protection (fail-closed)
    /// 5. `estimatedArticleWords >= minimumAutoReaderWordCount`
    public func shouldTriggerAutoReader(
        forURL url: String,
        isInternalPage: Bool,
        estimatedArticleWords: Int
    ) -> Bool {
        guard autoReaderModeEnabled else { return false }
        guard !isInternalPage else { return false }
        guard estimatedArticleWords >= minimumAutoReaderWordCount else { return false }

        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty
        else {
            return false
        }

        let livePolicy = zeroAiPolicyProvider()
        if zeroAiEvaluator.isBlocked(url: trimmed, policy: livePolicy) {
            return false
        }

        return true
    }

    /// Determines whether the YouTube 4x live-stream guard should be active for a given URL.
    public func shouldActivateYoutubeLive4xGuard(forURL url: String) -> Bool {
        guard youtubeLive4xGuardEnabled else { return false }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased()
        else {
            return false
        }
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "youtube.com"
            || host.hasSuffix(".youtube.com")
            || host == "youtu.be"
            || host.hasSuffix(".youtu.be")
            || host == "youtube-nocookie.com"
            || host.hasSuffix(".youtube-nocookie.com")
    }

    // MARK: - Notification Observers (RAII Zero-Leak)

    private func registerNotificationObservers() {
        let contentToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeContentPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let hasPayload = userInfo != nil
            let autoplayRaw = userInfo?[BrowserPreferencesBroadcast.mediaAutoplayPolicyUserInfoKey] as? String
            let pdfRaw = userInfo?[BrowserPreferencesBroadcast.pdfViewingModeUserInfoKey] as? String
            let youtubeGuard = userInfo?[BrowserPreferencesBroadcast.youtubeLive4xGuardEnabledUserInfoKey] as? Bool
            let autoReader = userInfo?[BrowserPreferencesBroadcast.autoReaderModeEnabledUserInfoKey] as? Bool

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleContentPreferencesUpdate(
                        hasPayload: hasPayload,
                        autoplayRaw: autoplayRaw,
                        pdfRaw: pdfRaw,
                        youtubeLive4xGuardEnabled: youtubeGuard,
                        autoReaderModeEnabled: autoReader
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleContentPreferencesUpdate(
                        hasPayload: hasPayload,
                        autoplayRaw: autoplayRaw,
                        pdfRaw: pdfRaw,
                        youtubeLive4xGuardEnabled: youtubeGuard,
                        autoReaderModeEnabled: autoReader
                    )
                }
            }
        }
        observerBox.add(contentToken)

        let permissionsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeSitePermissionsNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let hasPayload = userInfo != nil
            let locationRaw = userInfo?[BrowserPreferencesBroadcast.locationPermissionUserInfoKey] as? String
            let cameraRaw = userInfo?[BrowserPreferencesBroadcast.cameraPermissionUserInfoKey] as? String
            let microphoneRaw = userInfo?[BrowserPreferencesBroadcast.microphonePermissionUserInfoKey] as? String
            let notificationsRaw = userInfo?[BrowserPreferencesBroadcast.notificationsPermissionUserInfoKey] as? String
            let clipboardRaw = userInfo?[BrowserPreferencesBroadcast.clipboardPermissionUserInfoKey] as? String

            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleSitePermissionsUpdate(
                        hasPayload: hasPayload,
                        locationRaw: locationRaw,
                        cameraRaw: cameraRaw,
                        microphoneRaw: microphoneRaw,
                        notificationsRaw: notificationsRaw,
                        clipboardRaw: clipboardRaw
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleSitePermissionsUpdate(
                        hasPayload: hasPayload,
                        locationRaw: locationRaw,
                        cameraRaw: cameraRaw,
                        microphoneRaw: microphoneRaw,
                        notificationsRaw: notificationsRaw,
                        clipboardRaw: clipboardRaw
                    )
                }
            }
        }
        observerBox.add(permissionsToken)
    }

    private func handleContentPreferencesUpdate(
        hasPayload: Bool,
        autoplayRaw: String?,
        pdfRaw: String?,
        youtubeLive4xGuardEnabled: Bool?,
        autoReaderModeEnabled: Bool?
    ) {
        let previousAutoplay = self.mediaAutoplayPolicy
        let previousPdfMode = self.pdfViewingMode
        let previousYoutubeGuard = self.youtubeLive4xGuardEnabled
        let previousAutoReader = self.autoReaderModeEnabled

        if !hasPayload {
            reloadFromStore()
        } else {
            if let autoplayRaw, let parsed = MediaAutoplayPolicy(rawValue: autoplayRaw) {
                self.mediaAutoplayPolicy = parsed
            }
            if let pdfRaw, let parsed = PdfViewingMode(rawValue: pdfRaw) {
                self.pdfViewingMode = parsed
            }
            if let youtubeLive4xGuardEnabled {
                self.youtubeLive4xGuardEnabled = youtubeLive4xGuardEnabled
            }
            if let autoReaderModeEnabled {
                self.autoReaderModeEnabled = autoReaderModeEnabled
            }
        }

        if self.pdfViewingMode != previousPdfMode || !hasPayload {
            onApplyCefPreferences?(buildCefPreferenceBatch())
        }
        if self.mediaAutoplayPolicy != previousAutoplay || !hasPayload {
            onAutoplayPolicyChanged?(
                self.mediaAutoplayPolicy,
                buildAutoplayGuardScript(policy: self.mediaAutoplayPolicy)
            )
        }
        if self.youtubeLive4xGuardEnabled != previousYoutubeGuard || !hasPayload {
            onYoutubeLive4xGuardChanged?(self.youtubeLive4xGuardEnabled)
        }
        if self.autoReaderModeEnabled != previousAutoReader || !hasPayload {
            onAutoReaderModeChanged?(self.autoReaderModeEnabled)
        }
    }

    private func handleSitePermissionsUpdate(
        hasPayload: Bool,
        locationRaw: String?,
        cameraRaw: String?,
        microphoneRaw: String?,
        notificationsRaw: String?,
        clipboardRaw: String?
    ) {
        if !hasPayload {
            reloadFromStore()
        } else {
            if let locationRaw, let parsed = SitePermissionPolicy(rawValue: locationRaw) {
                self.locationPermission = parsed
            }
            if let cameraRaw, let parsed = SitePermissionPolicy(rawValue: cameraRaw) {
                self.cameraPermission = parsed
            }
            if let microphoneRaw, let parsed = SitePermissionPolicy(rawValue: microphoneRaw) {
                self.microphonePermission = parsed
            }
            if let notificationsRaw, let parsed = SitePermissionPolicy(rawValue: notificationsRaw) {
                self.notificationsPermission = parsed
            }
            if let clipboardRaw, let parsed = SitePermissionPolicy(rawValue: clipboardRaw) {
                self.clipboardPermission = parsed
            }
        }

        onSitePermissionsChanged?(currentSitePermissions)
        onApplyCefPreferences?(buildCefPreferenceBatch())
    }
}

// MARK: - RAII Notification Observer Box (Zero-Leak)

/// Non-isolated RAII wrapper automatically unregistering all `NotificationCenter` observers on `deinit`.
private final class ContentPermissionsObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    deinit {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }
}
