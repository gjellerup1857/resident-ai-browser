import Darwin
import Foundation
import PrismCoreService

// MARK: - Shields Policy Value Types

/// Navigation action computed by `ShieldsPolicyApplier.evaluateHttpsUpgrade(for:)`.
public enum HttpsUpgradeAction: String, Sendable, Equatable, Hashable {
    /// Proceed with the original URL without upgrading.
    case allow
    /// Automatically upgrade the `http://` request to the returned `https://` URL.
    case upgrade
    /// Strict HTTPS mode encountered an upgrade failure and requires user confirmation
    /// before downgrading back to cleartext `http://`.
    case promptBeforeDowngrade
}

/// Strongly typed Cookie blocking policy normalized from `SettingsViewModel.cookieBlockingLevel`.
public enum CookieBlockingPolicy: String, CaseIterable, Sendable, Equatable, Hashable {
    case allowAll = "允許全部"
    case blockThirdParty = "僅封鎖跨網站"
    case blockAll = "封鎖全部"

    /// Parses localized, legacy, or canonical English storage strings into a normalized policy.
    public init(storageValue: String) {
        let trimmed = storageValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.lowercased() {
        case "允許全部", "允許所有 cookie", "allow", "allowall", "allow_all":
            self = .allowAll
        case "封鎖全部", "封鎖所有 cookie", "blockall", "block_all":
            self = .blockAll
        case "僅封鎖跨網站", "封鎖第三方 cookie", "blockthirdparty", "block_third_party":
            self = .blockThirdParty
        default:
            self = .blockThirdParty
        }
    }

    /// Chromium `profile.cookie_controls_mode` integer mapping:
    /// - `allowAll` -> `0` (`kOff`)
    /// - `blockThirdParty` -> `1` (`kBlockThirdParty`)
    /// - `blockAll` -> `1` (`kBlockThirdParty`, paired with `defaultCookiesSetting = 2`)
    public var cookieControlsMode: Int {
        switch self {
        case .allowAll:
            return 0
        case .blockThirdParty, .blockAll:
            return 1
        }
    }

    /// Chromium `profile.default_content_setting_values.cookies` integer mapping:
    /// - `allowAll` / `blockThirdParty` -> `1` (`CONTENT_SETTING_ALLOW`)
    /// - `blockAll` -> `2` (`CONTENT_SETTING_BLOCK`)
    public var defaultCookiesSetting: Int {
        switch self {
        case .allowAll, .blockThirdParty:
            return 1
        case .blockAll:
            return 2
        }
    }
}

/// Immutable Chromium/CEF preference payload generated from the active Shields settings.
public struct CefShieldsPreferences: Sendable, Equatable {
    public static let cookieControlsModePrefKey = "profile.cookie_controls_mode"
    public static let defaultCookiesSettingPrefKey = "profile.default_content_setting_values.cookies"
    public static let defaultJavascriptSettingPrefKey = "profile.default_content_setting_values.javascript"

    public let cookieControlsMode: Int
    public let defaultCookiesSetting: Int
    public let defaultJavascriptSetting: Int

    public init(
        cookieControlsMode: Int,
        defaultCookiesSetting: Int,
        defaultJavascriptSetting: Int
    ) {
        self.cookieControlsMode = cookieControlsMode
        self.defaultCookiesSetting = defaultCookiesSetting
        self.defaultJavascriptSetting = defaultJavascriptSetting
    }

    public var asTuple: (cookieControlsMode: Int, defaultCookiesSetting: Int, defaultJavascriptSetting: Int) {
        (
            cookieControlsMode: cookieControlsMode,
            defaultCookiesSetting: defaultCookiesSetting,
            defaultJavascriptSetting: defaultJavascriptSetting
        )
    }

    public var asPreferenceDictionary: [String: Int] {
        [
            Self.cookieControlsModePrefKey: cookieControlsMode,
            Self.defaultCookiesSettingPrefKey: defaultCookiesSetting,
            Self.defaultJavascriptSettingPrefKey: defaultJavascriptSetting,
        ]
    }
}

/// Immutable snapshot of all global Shields policies managed by `ShieldsPolicyApplier`.
public struct ShieldsPolicySnapshot: Sendable, Equatable {
    public let defaultShieldLevel: ShieldMode
    public let httpsUpgradeLevel: HttpsUpgradeLevel
    public let fingerprintingBlockingLevel: FingerprintingBlockingLevel
    public let cookieBlockingLevel: String
    public let cookieBlockingPolicy: CookieBlockingPolicy
    public let blockScriptsByDefault: Bool
    public let blockSocialEmbeds: Bool
    public let cefPreferences: CefShieldsPreferences

    public var blockSocialWidgets: Bool {
        blockSocialEmbeds
    }

    public init(
        defaultShieldLevel: ShieldMode,
        httpsUpgradeLevel: HttpsUpgradeLevel,
        fingerprintingBlockingLevel: FingerprintingBlockingLevel,
        cookieBlockingLevel: String,
        cookieBlockingPolicy: CookieBlockingPolicy,
        blockScriptsByDefault: Bool,
        blockSocialEmbeds: Bool,
        cefPreferences: CefShieldsPreferences
    ) {
        self.defaultShieldLevel = defaultShieldLevel
        self.httpsUpgradeLevel = httpsUpgradeLevel
        self.fingerprintingBlockingLevel = fingerprintingBlockingLevel
        self.cookieBlockingLevel = cookieBlockingLevel
        self.cookieBlockingPolicy = cookieBlockingPolicy
        self.blockScriptsByDefault = blockScriptsByDefault
        self.blockSocialEmbeds = blockSocialEmbeds
        self.cefPreferences = cefPreferences
    }
}

// MARK: - RAII Notification Observer Box

/// Non-isolated RAII wrapper guaranteeing `NotificationCenter` observers are removed on deallocation
/// without leaking tokens under Swift 6 strict concurrency.
private final class ShieldsNotificationObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        lock.lock()
        tokens.append(token)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let current = tokens
        tokens.removeAll()
        lock.unlock()
        for token in current {
            center.removeObserver(token)
        }
    }

    deinit {
        removeAll()
    }
}

// MARK: - Shields Policy Applier

/// Runtime policy engine translating Settings -> Shields preferences and broadcasts into
/// concrete HTTPS upgrade decisions, CEF Cookie/JavaScript preferences, deterministic
/// anti-fingerprinting injection scripts, and cross-site social tracker blocking rules.
@MainActor
public final class ShieldsPolicyApplier {
    private static let defaultShieldLevelDefaultsKey = "com.projectprism.browser.defaultShieldLevel"
    private static let upgradeHttpsEnabledDefaultsKey = "com.projectprism.browser.upgradeHttpsEnabled"
    private static let blockFingerprintingEnabledDefaultsKey = "com.projectprism.browser.blockFingerprintingEnabled"
    private static let cookieBlockingLevelDefaultsKey = "com.projectprism.browser.cookieBlockingLevel"

    /// Social tracker / widget host rule mapped to its owning platform family for first-party exemption.
    private struct SocialTrackerRule: Sendable {
        let hostSuffix: String
        let platformFamily: String
        let requiredPathPrefixes: [String]

        init(hostSuffix: String, platformFamily: String, requiredPathPrefixes: [String] = []) {
            self.hostSuffix = hostSuffix
            self.platformFamily = platformFamily
            self.requiredPathPrefixes = requiredPathPrefixes
        }
    }

    private static let socialTrackerRules: [SocialTrackerRule] = [
        // Facebook / Meta
        SocialTrackerRule(hostSuffix: "connect.facebook.net", platformFamily: "facebook"),
        SocialTrackerRule(hostSuffix: "connect.facebook.com", platformFamily: "facebook"),
        SocialTrackerRule(
            hostSuffix: "facebook.com",
            platformFamily: "facebook",
            requiredPathPrefixes: ["/plugins/", "/tr", "/v", "/en_us/sdk"]
        ),
        // Twitter / X
        SocialTrackerRule(hostSuffix: "platform.twitter.com", platformFamily: "twitter"),
        SocialTrackerRule(hostSuffix: "syndication.twitter.com", platformFamily: "twitter"),
        SocialTrackerRule(hostSuffix: "cdn.syndication.twimg.com", platformFamily: "twitter"),
        SocialTrackerRule(hostSuffix: "platform.x.com", platformFamily: "twitter"),
        // LinkedIn
        SocialTrackerRule(hostSuffix: "platform.linkedin.com", platformFamily: "linkedin"),
        SocialTrackerRule(hostSuffix: "px.ads.linkedin.com", platformFamily: "linkedin"),
        SocialTrackerRule(hostSuffix: "snap.licdn.com", platformFamily: "linkedin"),
        // Instagram
        SocialTrackerRule(hostSuffix: "platform.instagram.com", platformFamily: "instagram"),
        SocialTrackerRule(
            hostSuffix: "instagram.com",
            platformFamily: "instagram",
            requiredPathPrefixes: ["/embed"]
        ),
        // Pinterest
        SocialTrackerRule(hostSuffix: "assets.pinterest.com", platformFamily: "pinterest"),
        SocialTrackerRule(hostSuffix: "widgets.pinterest.com", platformFamily: "pinterest"),
        // Reddit
        SocialTrackerRule(hostSuffix: "embed.reddit.com", platformFamily: "reddit"),
        // Cross-site social share widgets
        SocialTrackerRule(hostSuffix: "static.addtoany.com", platformFamily: "addtoany"),
        SocialTrackerRule(hostSuffix: "s7.addthis.com", platformFamily: "addthis"),
        SocialTrackerRule(hostSuffix: "platform-api.sharethis.com", platformFamily: "sharethis"),
        SocialTrackerRule(hostSuffix: "buttons.github.io", platformFamily: "github-buttons"),
        SocialTrackerRule(hostSuffix: "platform.tumblr.com", platformFamily: "tumblr"),
    ]

    private static let platformFirstPartyDomains: [String: [String]] = [
        "facebook": ["facebook.com", "fb.com", "facebook.net", "messenger.com"],
        "twitter": ["twitter.com", "x.com", "twimg.com"],
        "linkedin": ["linkedin.com", "licdn.com"],
        "instagram": ["instagram.com"],
        "pinterest": ["pinterest.com", "pinimg.com"],
        "reddit": ["reddit.com", "redditstatic.com"],
        "tumblr": ["tumblr.com"],
    ]

    public private(set) var defaultShieldLevel: ShieldMode
    public private(set) var httpsUpgradeLevel: HttpsUpgradeLevel
    public private(set) var fingerprintingBlockingLevel: FingerprintingBlockingLevel
    public private(set) var cookieBlockingLevel: String
    public private(set) var blockScriptsByDefault: Bool
    public private(set) var blockSocialEmbeds: Bool

    /// Normalized strongly typed view of `cookieBlockingLevel`.
    public var cookieBlockingPolicy: CookieBlockingPolicy {
        CookieBlockingPolicy(storageValue: cookieBlockingLevel)
    }

    /// Convenience alias aligned with social-widget blocking terminology.
    public var blockSocialWidgets: Bool {
        blockSocialEmbeds
    }

    /// Deterministic per-session seed mixed into canvas/WebGL/audio anti-fingerprinting noise.
    public let sessionSeed: UInt64

    /// Invoked immediately when `BraveAppearanceBroadcast.didChangeDefaultShieldLevelNotification` arrives.
    public var onDefaultShieldLevelChanged: ((ShieldMode) -> Void)?
    /// Invoked immediately when Chromium Cookie/JS preferences change via Shields preferences broadcast.
    public var onCefPreferencesChanged: ((CefShieldsPreferences) -> Void)?
    /// Invoked immediately with the regenerated fingerprinting script when Shields preferences change.
    public var onFingerprintingScriptChanged: ((String) -> Void)?
    /// Invoked immediately with the full snapshot whenever any Shields notification updates policy state.
    public var onPolicyChanged: ((ShieldsPolicySnapshot) -> Void)?

    private let preferencesStore: BrowserPreferencesStore
    private let notificationCenter: NotificationCenter
    private let observerBox: ShieldsNotificationObserverBox
    private var failedHttpsUpgradeHosts: Set<String> = []

    /// Current immutable snapshot of all active Shields settings and derived CEF preferences.
    public var snapshot: ShieldsPolicySnapshot {
        ShieldsPolicySnapshot(
            defaultShieldLevel: defaultShieldLevel,
            httpsUpgradeLevel: httpsUpgradeLevel,
            fingerprintingBlockingLevel: fingerprintingBlockingLevel,
            cookieBlockingLevel: cookieBlockingLevel,
            cookieBlockingPolicy: cookieBlockingPolicy,
            blockScriptsByDefault: blockScriptsByDefault,
            blockSocialEmbeds: blockSocialEmbeds,
            cefPreferences: buildCefShieldsPreferencesStruct()
        )
    }

    public init(
        preferencesStore: BrowserPreferencesStore = BrowserPreferencesStore(userDefaults: .standard),
        notificationCenter: NotificationCenter = .default,
        sessionSeed: UInt64? = nil
    ) {
        self.preferencesStore = preferencesStore
        self.notificationCenter = notificationCenter
        self.observerBox = ShieldsNotificationObserverBox(center: notificationCenter)
        let resolvedSeed = sessionSeed ?? UInt64.random(in: 1...UInt64.max)
        self.sessionSeed = resolvedSeed == 0 ? 1 : resolvedSeed

        let initial = Self.loadState(from: preferencesStore)
        self.defaultShieldLevel = initial.defaultShieldLevel
        self.httpsUpgradeLevel = initial.httpsUpgradeLevel
        self.fingerprintingBlockingLevel = initial.fingerprintingBlockingLevel
        self.cookieBlockingLevel = initial.cookieBlockingLevel
        self.blockScriptsByDefault = initial.blockScriptsByDefault
        self.blockSocialEmbeds = initial.blockSocialEmbeds

        installNotificationObservers()
    }

    /// Explicitly removes all registered `NotificationCenter` observers (also performed automatically on `deinit`).
    public func stopObserving() {
        observerBox.removeAll()
    }

    /// Reloads all Shields policy fields from `preferencesStore`.
    public func reloadFromPreferences() {
        let loaded = Self.loadState(from: preferencesStore)
        defaultShieldLevel = loaded.defaultShieldLevel
        httpsUpgradeLevel = loaded.httpsUpgradeLevel
        fingerprintingBlockingLevel = loaded.fingerprintingBlockingLevel
        cookieBlockingLevel = loaded.cookieBlockingLevel
        blockScriptsByDefault = loaded.blockScriptsByDefault
        blockSocialEmbeds = loaded.blockSocialEmbeds
    }

    // MARK: - HTTPS Upgrade Evaluation

    /// Evaluates whether an outgoing navigation URL should be upgraded from `http://` to `https://`.
    ///
    /// - `.disabled`: always returns `(.allow, nil)`.
    /// - `.standard`: upgrades public `http://` URLs to `https://`, strictly exempting
    ///   `localhost`, `127.0.0.0/8`, `[::1]`, RFC 1918 private networks, link-local ranges, and `.local`.
    ///   If the host previously failed HTTPS upgrade (`markHttpsUpgradeFailed(for:)`), falls back to `.allow`.
    /// - `.strict`: upgrades public `http://` URLs to `https://`, and returns `.promptBeforeDowngrade`
    ///   when a previously failed host is retried over cleartext `http://`.
    public func evaluateHttpsUpgrade(for urlString: String) -> (action: HttpsUpgradeAction, upgradedURL: String?) {
        evaluateHttpsUpgrade(for: urlString, isDowngradeRetry: false)
    }

    /// Evaluates HTTPS upgrade behavior with an explicit `isDowngradeRetry` flag for callers
    /// handling an HTTPS navigation failure without relying on internal failure tracking.
    public func evaluateHttpsUpgrade(
        for urlString: String,
        isDowngradeRetry: Bool
    ) -> (action: HttpsUpgradeAction, upgradedURL: String?) {
        guard httpsUpgradeLevel != .disabled else {
            return (.allow, nil)
        }

        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http",
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return (.allow, nil)
        }

        if Self.isPrivateOrLocalHost(rawHost) {
            return (.allow, nil)
        }

        components.scheme = "https"
        if components.port == 80 {
            components.port = nil
        }

        guard let upgraded = components.string else {
            return (.allow, nil)
        }

        let normalizedHost = Self.normalizeHost(rawHost)
        let retryingAfterFailure = isDowngradeRetry || failedHttpsUpgradeHosts.contains(normalizedHost)

        switch httpsUpgradeLevel {
        case .disabled:
            return (.allow, nil)
        case .standard:
            if retryingAfterFailure {
                return (.allow, nil)
            }
            return (.upgrade, upgraded)
        case .strict:
            if retryingAfterFailure {
                return (.promptBeforeDowngrade, upgraded)
            }
            return (.upgrade, upgraded)
        }
    }

    /// Records that an HTTPS upgrade attempt failed for `urlString`'s host so subsequent
    /// retries observe `.standard` fallback or `.strict` downgrade confirmation.
    public func markHttpsUpgradeFailed(for urlString: String) {
        guard let host = Self.extractNormalizedHost(from: urlString) else { return }
        failedHttpsUpgradeHosts.insert(host)
    }

    /// Clears a recorded HTTPS upgrade failure for `urlString`'s host.
    public func clearHttpsUpgradeFailure(for urlString: String) {
        guard let host = Self.extractNormalizedHost(from: urlString) else { return }
        failedHttpsUpgradeHosts.remove(host)
    }

    /// Clears all recorded HTTPS upgrade failures for this session.
    public func resetHttpsUpgradeFailures() {
        failedHttpsUpgradeHosts.removeAll()
    }

    // MARK: - Chromium / CEF Preferences Mapping

    /// Maps the active `cookieBlockingLevel` and `blockScriptsByDefault` settings into
    /// Chromium/CEF `CefRequestContext` preference values:
    /// - `profile.cookie_controls_mode`: allow = `0`, blockThirdParty = `1`, blockAll = `1`
    /// - `profile.default_content_setting_values.cookies`: allow / blockThirdParty = `1`, blockAll = `2`
    /// - `profile.default_content_setting_values.javascript`: blockScripts `true` = `2`, `false` = `1`
    public func buildCefShieldsPreferences() -> (
        cookieControlsMode: Int,
        defaultCookiesSetting: Int,
        defaultJavascriptSetting: Int
    ) {
        buildCefShieldsPreferencesStruct().asTuple
    }

    /// Returns the same Chromium/CEF preference mapping wrapped in a `Sendable` struct
    /// with canonical preference key constants.
    public func buildCefShieldsPreferencesStruct() -> CefShieldsPreferences {
        let cookiePolicy = cookieBlockingPolicy
        return CefShieldsPreferences(
            cookieControlsMode: cookiePolicy.cookieControlsMode,
            defaultCookiesSetting: cookiePolicy.defaultCookiesSetting,
            defaultJavascriptSetting: blockScriptsByDefault ? 2 : 1
        )
    }

    // MARK: - Fingerprinting Protection Script Generation

    /// Builds a self-contained anti-fingerprinting JavaScript payload for the specified protection level.
    ///
    /// - `.disabled`: returns `""` (empty string).
    /// - `.standard`: adds deterministic session-seeded micro-noise to `HTMLCanvasElement.prototype.toDataURL`
    ///   and `CanvasRenderingContext2D.prototype.getImageData`, plus standardized
    ///   `navigator.hardwareConcurrency` and `navigator.deviceMemory`.
    /// - `.strict`: includes all `.standard` protections and further perturbs
    ///   `WebGLRenderingContext.prototype.getParameter` (including WebGL2) and
    ///   `AudioBuffer.prototype.getChannelData`.
    ///
    /// Safety invariant: The injected script immediately exits on `chrome-extension://`, `prism://`,
    /// `chrome://`, and `devtools://` origins so extensions and native internal pages are never broken.
    public func buildFingerprintingProtectionScript(level: FingerprintingBlockingLevel) -> String {
        guard level != .disabled else {
            return ""
        }

        let seed32 = UInt32(truncatingIfNeeded: sessionSeed ^ (sessionSeed >> 32))
        let nonZeroSeed = seed32 == 0 ? UInt32(0x9E37_79B9) : seed32
        let strictFlag = level == .strict ? "true" : "false"

        var script = """
        (function() {
          'use strict';
          var proto = (typeof location !== 'undefined' && location && typeof location.protocol === 'string')
            ? location.protocol.toLowerCase()
            : '';
          if (proto === 'chrome-extension:' || proto === 'prism:' || proto === 'chrome:' || proto === 'devtools:') {
            return;
          }
          var GUARD_KEY = '__prismFingerprintingGuardLevel';
          var TARGET_LEVEL = '\(level.rawValue)';
          if (typeof window !== 'undefined' && window[GUARD_KEY] === TARGET_LEVEL) {
            return;
          }
          try {
            if (typeof window !== 'undefined') {
              Object.defineProperty(window, GUARD_KEY, {
                value: TARGET_LEVEL,
                configurable: true,
                enumerable: false,
                writable: false
              });
            }
          } catch (_) {}

          var SESSION_SEED = \(nonZeroSeed) >>> 0;
          var originStr = (typeof location !== 'undefined' && location && typeof location.origin === 'string')
            ? location.origin
            : 'opaque';

          function hashOriginSeed(baseSeed, input) {
            var h = baseSeed >>> 0;
            for (var i = 0; i < input.length; i++) {
              h ^= input.charCodeAt(i);
              h = Math.imul(h, 16777619) >>> 0;
            }
            return (h || 1) >>> 0;
          }

          var ORIGIN_SEED = hashOriginSeed(SESSION_SEED, originStr);

          function nextPrng(state) {
            var x = (state + 0x6D2B79F5) >>> 0;
            x = Math.imul(x ^ (x >>> 15), x | 1) >>> 0;
            x ^= x + Math.imul(x ^ (x >>> 7), x | 61);
            return ((x ^ (x >>> 14)) >>> 0);
          }

          function clampByte(value) {
            return value < 0 ? 0 : (value > 255 ? 255 : value);
          }

          function applyDeterministicPixelNoise(data, width, height) {
            if (!data || !data.length || width <= 0 || height <= 0) {
              return;
            }
            var pixelCount = Math.floor(data.length / 4);
            if (pixelCount <= 0) {
              return;
            }
            var state = (ORIGIN_SEED ^ Math.imul(width >>> 0, 2654435761) ^ (height >>> 0)) >>> 0;
            var samples = Math.min(16, pixelCount);
            for (var s = 0; s < samples; s++) {
              state = nextPrng(state);
              var px = state % pixelCount;
              var idx = px * 4;
              var channel = (state >>> 8) % 3;
              var delta = ((state >>> 10) & 1) === 0 ? 1 : -1;
              data[idx + channel] = clampByte(data[idx + channel] + delta);
            }
          }

          // Standard tier 1: CanvasRenderingContext2D.prototype.getImageData
          var origGetImageData = null;
          try {
            if (typeof CanvasRenderingContext2D !== 'undefined' &&
                CanvasRenderingContext2D.prototype &&
                typeof CanvasRenderingContext2D.prototype.getImageData === 'function') {
              origGetImageData = CanvasRenderingContext2D.prototype.getImageData;
              CanvasRenderingContext2D.prototype.getImageData = function(sx, sy, sw, sh) {
                var imageData = origGetImageData.apply(this, arguments);
                try {
                  if (imageData && imageData.data) {
                    applyDeterministicPixelNoise(imageData.data, imageData.width, imageData.height);
                  }
                } catch (_) {}
                return imageData;
              };
            }
          } catch (_) {}

          // Standard tier 2: HTMLCanvasElement.prototype.toDataURL
          try {
            if (typeof HTMLCanvasElement !== 'undefined' &&
                HTMLCanvasElement.prototype &&
                typeof HTMLCanvasElement.prototype.toDataURL === 'function') {
              var origToDataURL = HTMLCanvasElement.prototype.toDataURL;
              HTMLCanvasElement.prototype.toDataURL = function() {
                try {
                  var width = this.width | 0;
                  var height = this.height | 0;
                  if (width > 0 && height > 0 && typeof document !== 'undefined' && document.createElement) {
                    var clone = document.createElement('canvas');
                    clone.width = width;
                    clone.height = height;
                    var ctx = clone.getContext && clone.getContext('2d');
                    if (ctx) {
                      ctx.drawImage(this, 0, 0);
                      var img = origGetImageData
                        ? origGetImageData.call(ctx, 0, 0, width, height)
                        : ctx.getImageData(0, 0, width, height);
                      applyDeterministicPixelNoise(img.data, width, height);
                      ctx.putImageData(img, 0, 0);
                      return origToDataURL.apply(clone, arguments);
                    }
                  }
                } catch (_) {}
                return origToDataURL.apply(this, arguments);
              };
            }
          } catch (_) {}

          // Standard tier 3: Normalize navigator.hardwareConcurrency & navigator.deviceMemory
          try {
            if (typeof Navigator !== 'undefined' && Navigator.prototype) {
              Object.defineProperty(Navigator.prototype, 'hardwareConcurrency', {
                get: function() { return 4; },
                configurable: true
              });
              Object.defineProperty(Navigator.prototype, 'deviceMemory', {
                get: function() { return 8; },
                configurable: true
              });
            }
          } catch (_) {}

          var STRICT_MODE = \(strictFlag);
        """

        if level == .strict {
            script += """

              // Strict tier 4: WebGLRenderingContext.prototype.getParameter (+ WebGL2 if available)
              if (STRICT_MODE) {
                var patchWebGL = function(Ctor) {
                  try {
                    if (!Ctor || !Ctor.prototype || typeof Ctor.prototype.getParameter !== 'function') {
                      return;
                    }
                    var origGetParameter = Ctor.prototype.getParameter;
                    Ctor.prototype.getParameter = function(parameter) {
                      if (parameter === 0x9245 || parameter === 0x1F00) {
                        return 'Prism WebGL Vendor';
                      }
                      if (parameter === 0x9246 || parameter === 0x1F01) {
                        return 'Prism WebGL Renderer';
                      }
                      return origGetParameter.apply(this, arguments);
                    };
                  } catch (_) {}
                };
                if (typeof WebGLRenderingContext !== 'undefined') {
                  patchWebGL(WebGLRenderingContext);
                }
                if (typeof WebGL2RenderingContext !== 'undefined') {
                  patchWebGL(WebGL2RenderingContext);
                }

                // Strict tier 5: AudioBuffer.prototype.getChannelData deterministic micro-noise
                try {
                  if (typeof AudioBuffer !== 'undefined' &&
                      AudioBuffer.prototype &&
                      typeof AudioBuffer.prototype.getChannelData === 'function') {
                    var origGetChannelData = AudioBuffer.prototype.getChannelData;
                    var perturbedChannels = typeof WeakSet !== 'undefined' ? new WeakSet() : null;
                    AudioBuffer.prototype.getChannelData = function(channel) {
                      var data = origGetChannelData.apply(this, arguments);
                      try {
                        if (data && data.length > 0 && (!perturbedChannels || !perturbedChannels.has(data))) {
                          if (perturbedChannels) {
                            perturbedChannels.add(data);
                          }
                          var state = (ORIGIN_SEED ^ ((channel | 0) * 7919)) >>> 0;
                          var stride = Math.max(1, Math.floor(data.length / 32));
                          for (var i = 0; i < data.length; i += stride) {
                            state = nextPrng(state);
                            var sign = (state & 1) === 0 ? 1 : -1;
                            var magnitude = (((state >>> 1) % 7) + 1) * 1e-7;
                            data[i] = data[i] + sign * magnitude;
                          }
                        }
                      } catch (_) {}
                      return data;
                    };
                  }
                } catch (_) {}
              }
            """
        }

        script += "\n})();\n"
        return script
    }

    /// Convenience helper building the fingerprinting script for the currently active `fingerprintingBlockingLevel`.
    public func buildCurrentFingerprintingProtectionScript() -> String {
        buildFingerprintingProtectionScript(level: fingerprintingBlockingLevel)
    }

    // MARK: - Cross-Site Social Tracker Blocking

    /// Returns `true` when `blockSocialEmbeds` is enabled and `requestURL` is a cross-site
    /// social widget/tracker script loaded from an unrelated `sourceURL`.
    ///
    /// First-party requests on the social network's own domain family, internal `prism://` pages,
    /// and `chrome-extension://` contexts are never blocked.
    public func shouldBlockSocialTracker(requestURL: String, sourceURL: String) -> Bool {
        guard blockSocialEmbeds else {
            return false
        }

        guard let requestComponents = URLComponents(string: requestURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let reqScheme = requestComponents.scheme?.lowercased(),
              reqScheme == "http" || reqScheme == "https",
              let rawRequestHost = requestComponents.host,
              !rawRequestHost.isEmpty
        else {
            return false
        }

        let trimmedSource = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sourceComponents = URLComponents(string: trimmedSource),
              let srcScheme = sourceComponents.scheme?.lowercased(),
              srcScheme == "http" || srcScheme == "https",
              let rawSourceHost = sourceComponents.host,
              !rawSourceHost.isEmpty
        else {
            return false
        }

        let requestHost = Self.normalizeHost(rawRequestHost)
        let sourceHost = Self.normalizeHost(rawSourceHost)
        let requestPath = requestComponents.path.lowercased()

        guard let matchedRule = Self.matchSocialTrackerRule(host: requestHost, lowercasedPath: requestPath) else {
            return false
        }

        if Self.isSameSiteOrPlatformFirstParty(
            sourceHost: sourceHost,
            requestHost: requestHost,
            platformFamily: matchedRule.platformFamily
        ) {
            return false
        }

        return true
    }

    // MARK: - Host & Network Classification Helpers

    /// Returns `true` if `host` is `localhost`, `*.localhost`, `*.local`, IPv4/IPv6 loopback,
    /// RFC 1918 private network, IPv4/IPv6 link-local, or IPv6 Unique Local Address (ULA).
    nonisolated public static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty else { return true }

        if normalized == "localhost"
            || normalized.hasSuffix(".localhost")
            || normalized.hasSuffix(".local")
        {
            return true
        }

        if let ipv4 = parseIPv4Octets(normalized) {
            return isPrivateOrReservedIPv4(ipv4)
        }

        if let ipv6 = parseIPv6Bytes(normalized) {
            return isPrivateOrReservedIPv6(ipv6)
        }

        return false
    }

    nonisolated private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    nonisolated private static func extractNormalizedHost(from urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: trimmed)?.host, !host.isEmpty else {
            return nil
        }
        return normalizeHost(host)
    }

    nonisolated private static func parseIPv4Octets(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        var addr = in_addr()
        let result = host.withCString { cStr in
            inet_pton(AF_INET, cStr, &addr)
        }
        guard result == 1 else { return nil }
        let value = UInt32(bigEndian: addr.s_addr)
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    nonisolated private static func isPrivateOrReservedIPv4(_ octets: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        let (b0, b1, _, _) = octets
        // 0.0.0.0/8 (unspecified / "this" network)
        if b0 == 0 { return true }
        // 10.0.0.0/8 (RFC 1918)
        if b0 == 10 { return true }
        // 127.0.0.0/8 (loopback)
        if b0 == 127 { return true }
        // 169.254.0.0/16 (link-local)
        if b0 == 169 && b1 == 254 { return true }
        // 172.16.0.0/12 (RFC 1918: 172.16.0.0 - 172.31.255.255)
        if b0 == 172 && (16...31).contains(b1) { return true }
        // 192.168.0.0/16 (RFC 1918)
        if b0 == 192 && b1 == 168 { return true }
        return false
    }

    nonisolated private static func parseIPv6Bytes(_ host: String) -> [UInt8]? {
        guard host.contains(":") else { return nil }
        var addr = in6_addr()
        let result = host.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr)
        }
        guard result == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    nonisolated private static func isPrivateOrReservedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }

        // :: (unspecified) and ::1 (loopback)
        let prefix15AllZero = bytes[0..<15].allSatisfy { $0 == 0 }
        if prefix15AllZero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }

        // fc00::/7 (Unique Local Address)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }

        // fe80::/10 (Link-Local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }

        // ::ffff:0:0/96 (IPv4-mapped IPv6 address)
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF
            && bytes[11] == 0xFF
        if isIPv4Mapped {
            return isPrivateOrReservedIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
        }

        return false
    }

    private static func matchSocialTrackerRule(
        host: String,
        lowercasedPath: String
    ) -> SocialTrackerRule? {
        for rule in socialTrackerRules {
            guard hostMatchesDomain(host, domain: rule.hostSuffix) else {
                continue
            }
            if rule.requiredPathPrefixes.isEmpty {
                return rule
            }
            if rule.requiredPathPrefixes.contains(where: { lowercasedPath.hasPrefix($0) }) {
                return rule
            }
        }
        return nil
    }

    private static func isSameSiteOrPlatformFirstParty(
        sourceHost: String,
        requestHost: String,
        platformFamily: String
    ) -> Bool {
        if sourceHost == requestHost {
            return true
        }

        if let firstPartyDomains = platformFirstPartyDomains[platformFamily] {
            for domain in firstPartyDomains {
                if hostMatchesDomain(sourceHost, domain: domain) {
                    return true
                }
            }
        }

        if let sourceSite = registrableSiteKey(for: sourceHost),
           let requestSite = registrableSiteKey(for: requestHost),
           sourceSite == requestSite
        {
            return true
        }

        return false
    }

    private static func hostMatchesDomain(_ host: String, domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }

    private static func registrableSiteKey(for host: String) -> String? {
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2 else { return labels.first }
        return "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
    }

    // MARK: - Persistence & Broadcast Observation

    private struct LoadedState {
        let defaultShieldLevel: ShieldMode
        let httpsUpgradeLevel: HttpsUpgradeLevel
        let fingerprintingBlockingLevel: FingerprintingBlockingLevel
        let cookieBlockingLevel: String
        let blockScriptsByDefault: Bool
        let blockSocialEmbeds: Bool
    }

    private static func loadState(from store: BrowserPreferencesStore) -> LoadedState {
        let defaults = store.userDefaults

        let defaultShieldLevel: ShieldMode
        if let rawShield = defaults?.string(forKey: defaultShieldLevelDefaultsKey),
           let parsedShield = BraveAppearanceBroadcast.shieldMode(from: rawShield)
        {
            defaultShieldLevel = parsedShield
        } else {
            defaultShieldLevel = .standard
        }

        let legacyHttps: Bool
        if let defaults, defaults.object(forKey: upgradeHttpsEnabledDefaultsKey) != nil {
            legacyHttps = defaults.bool(forKey: upgradeHttpsEnabledDefaultsKey)
        } else {
            legacyHttps = true
        }
        let httpsUpgradeLevel = store.loadHttpsUpgradeLevel(fallbackEnabled: legacyHttps)

        let legacyFingerprint: Bool
        if let defaults, defaults.object(forKey: blockFingerprintingEnabledDefaultsKey) != nil {
            legacyFingerprint = defaults.bool(forKey: blockFingerprintingEnabledDefaultsKey)
        } else {
            legacyFingerprint = true
        }
        let fingerprintingBlockingLevel = store.loadFingerprintingBlockingLevel(
            fallbackEnabled: legacyFingerprint
        )

        let rawCookie = defaults?.string(forKey: cookieBlockingLevelDefaultsKey)
            ?? CookieBlockingPolicy.blockThirdParty.rawValue
        let cookieBlockingLevel = CookieBlockingPolicy(storageValue: rawCookie).rawValue

        let blockScriptsByDefault = store.loadBool(
            forKey: BrowserPreferencesStore.Keys.blockScriptsByDefault,
            default: false
        )
        let blockSocialEmbeds = store.loadBool(
            forKey: BrowserPreferencesStore.Keys.blockSocialEmbeds,
            default: true
        )

        return LoadedState(
            defaultShieldLevel: defaultShieldLevel,
            httpsUpgradeLevel: httpsUpgradeLevel,
            fingerprintingBlockingLevel: fingerprintingBlockingLevel,
            cookieBlockingLevel: cookieBlockingLevel,
            blockScriptsByDefault: blockScriptsByDefault,
            blockSocialEmbeds: blockSocialEmbeds
        )
    }

    private func installNotificationObservers() {
        let shieldLevelToken = notificationCenter.addObserver(
            forName: BraveAppearanceBroadcast.didChangeDefaultShieldLevelNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let rawLevel = notification.userInfo?[BraveAppearanceBroadcast.shieldLevelRawValueUserInfoKey] as? String
            Self.runOnMainActor {
                guard let self else { return }
                self.handleDefaultShieldLevelNotification(rawLevel: rawLevel)
            }
        }
        observerBox.add(shieldLevelToken)

        let shieldsPrefsToken = notificationCenter.addObserver(
            forName: BrowserPreferencesBroadcast.didChangeShieldsPreferencesNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let rawHttps = userInfo?[BrowserPreferencesBroadcast.httpsUpgradeLevelUserInfoKey] as? String
            let rawFingerprint = userInfo?[BrowserPreferencesBroadcast.fingerprintingBlockingLevelUserInfoKey] as? String
            let rawCookie = userInfo?[BrowserPreferencesBroadcast.cookieBlockingLevelUserInfoKey] as? String
            let blockScripts = userInfo?[BrowserPreferencesBroadcast.blockScriptsByDefaultUserInfoKey] as? Bool
            let blockSocial = userInfo?[BrowserPreferencesBroadcast.blockSocialEmbedsUserInfoKey] as? Bool

            Self.runOnMainActor {
                guard let self else { return }
                self.handleShieldsPreferencesNotification(
                    rawHttps: rawHttps,
                    rawFingerprint: rawFingerprint,
                    rawCookie: rawCookie,
                    blockScripts: blockScripts,
                    blockSocial: blockSocial
                )
            }
        }
        observerBox.add(shieldsPrefsToken)
    }

    nonisolated private static func runOnMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    work()
                }
            }
        }
    }

    private func handleDefaultShieldLevelNotification(rawLevel: String?) {
        let resolved: ShieldMode
        if let rawLevel, let parsed = BraveAppearanceBroadcast.shieldMode(from: rawLevel) {
            resolved = parsed
        } else if let stored = preferencesStore.userDefaults?.string(forKey: Self.defaultShieldLevelDefaultsKey),
                  let parsed = BraveAppearanceBroadcast.shieldMode(from: stored)
        {
            resolved = parsed
        } else {
            return
        }

        defaultShieldLevel = resolved
        onDefaultShieldLevelChanged?(resolved)
        onPolicyChanged?(snapshot)
    }

    private func handleShieldsPreferencesNotification(
        rawHttps: String?,
        rawFingerprint: String?,
        rawCookie: String?,
        blockScripts: Bool?,
        blockSocial: Bool?
    ) {
        if let rawHttps, let parsed = HttpsUpgradeLevel(rawValue: rawHttps) {
            httpsUpgradeLevel = parsed
        }
        if let rawFingerprint, let parsed = FingerprintingBlockingLevel(rawValue: rawFingerprint) {
            fingerprintingBlockingLevel = parsed
        }
        if let rawCookie {
            cookieBlockingLevel = CookieBlockingPolicy(storageValue: rawCookie).rawValue
        }
        if let blockScripts {
            blockScriptsByDefault = blockScripts
        }
        if let blockSocial {
            blockSocialEmbeds = blockSocial
        }

        let currentPrefs = buildCefShieldsPreferencesStruct()
        let currentScript = buildCurrentFingerprintingProtectionScript()
        onCefPreferencesChanged?(currentPrefs)
        onFingerprintingScriptChanged?(currentScript)
        onPolicyChanged?(snapshot)
    }
}
