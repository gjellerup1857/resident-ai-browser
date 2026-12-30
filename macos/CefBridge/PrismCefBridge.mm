#import "PrismCefBridge.h"

#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#include <crt_externs.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-parameter"
#pragma clang diagnostic ignored "-Wmissing-field-initializers"
#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_cookie.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_download_item.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_menu_model.h"
#include "include/cef_parser.h"
#include "include/cef_request_context.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_string_visitor.h"
#include "include/cef_task.h"
#include "include/cef_values.h"
#include "include/cef_version.h"
#include "include/views/cef_browser_view.h"
#include "include/views/cef_browser_view_delegate.h"
#include "include/views/cef_window.h"
#include "include/views/cef_window_delegate.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"
#pragma clang diagnostic pop
#else
@protocol CrAppProtocol
- (BOOL)isHandlingSendEvent;
@end

@protocol CrAppControlProtocol <CrAppProtocol>
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent;
@end

@protocol CefAppProtocol <CrAppControlProtocol>
@end
#endif

// ============================================================================
// PrismCefApplication (`NSApplication <CefAppProtocol>`)
// ============================================================================

@interface PrismCefApplication () <CefAppProtocol>
@end

// Forward declarations for immediate non-blocking CEF external message pump wakeups
// triggered after AppKit dispatches keyboard / Caps Lock (`flagsChanged`) events.
static void prism_cef_request_immediate_pump_work_if_running(void);

@implementation PrismCefApplication {
    BOOL _handlingSendEvent;
}

- (BOOL)isHandlingSendEvent {
    return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
    _handlingSendEvent = handlingSendEvent;
}

- (void)sendEvent:(NSEvent *)event {
    const BOOL previous = _handlingSendEvent;
    _handlingSendEvent = YES;
    @try {
        [super sendEvent:event];
    } @finally {
        _handlingSendEvent = previous;
    }
    // Never swallow or alter `flagsChanged` / `keyDown` / `keyUp`; simply wake the
    // `kCFRunLoopCommonModes` external pump immediately afterward so Chromium's
    // `RenderWidgetHostViewCocoa` / `NSTextInputContext` synchronizes Caps Lock
    // input-source switches and CJK IME composition on the very next run-loop pass.
    if (event != nil && prism_cef_should_wake_pump_for_nsevent_type(static_cast<int64_t>(event.type))) {
        prism_cef_request_immediate_pump_work_if_running();
    }
}

@end

// ============================================================================
// CEF 158 External Message Pump (`CFRunLoopSource` + `CFRunLoopTimer` in CommonModes)
// ============================================================================
// Strictly follows `include/cef_app.h` (`CefDoMessageLoopWork`) and CEF's
// `MainMessageLoopExternalPumpMac`:
// - Both immediate wakeup source and delayed safety-ceiling timer are registered in
//   `kCFRunLoopCommonModes` so CJK IME candidate windows, Caps Lock switches, menu
//   tracking, and scrolling NEVER freeze CEF work.
// - Maximum interval is bounded to 33ms (30Hz ceiling) so Chromium/IME IPC never starves.
// - A later `OnScheduleMessagePumpWork(delay_ms)` NEVER cancels or postpones an earlier
//   already-armed timer deadline.

namespace {

constexpr int64_t kMaxExternalPumpTimerDelayMs = 33;
constexpr double kExternalPumpDistantFutureSec = 1.0e10;

std::atomic<uint64_t> g_active_host_count{0};
std::atomic<bool> g_runtime_initialized{false};
std::atomic<bool> g_shutting_down{false};
std::atomic<bool> g_in_message_loop_work{false};
std::atomic<bool> g_reentrant_pump_requested{false};

std::mutex g_pump_runloop_mutex;
CFRunLoopRef g_pump_main_runloop = nullptr;
CFRunLoopSourceRef g_pump_immediate_source = nullptr;
CFRunLoopTimerRef g_pump_timer = nullptr;
double g_pump_scheduled_fire_time = 0.0;

void prism_cef_pump_immediate_source_callback(void * /*info*/) {
    prism_cef_do_message_loop_work();
}

void prism_cef_pump_timer_callback(CFRunLoopTimerRef /*timer*/, void * /*info*/) {
    {
        std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
        g_pump_scheduled_fire_time = 0.0;
    }
    prism_cef_do_message_loop_work();
}

void arm_pump_timer_locked(double now_sec, int64_t delay_ms) {
    if (g_pump_timer == nullptr) {
        return;
    }
    int64_t current_remaining_ms = -1;
    if (g_pump_scheduled_fire_time > 0.0) {
        const double remaining_sec = g_pump_scheduled_fire_time - now_sec;
        current_remaining_ms = (remaining_sec <= 0.0)
            ? 0
            : static_cast<int64_t>(std::ceil(remaining_sec * 1000.0));
    }
    const int64_t effective_ms =
        prism_cef_compute_next_pump_delay_ms(delay_ms, current_remaining_ms);
    if (effective_ms <= 0) {
        if (g_pump_immediate_source != nullptr && g_pump_main_runloop != nullptr) {
            CFRunLoopSourceSignal(g_pump_immediate_source);
            CFRunLoopWakeUp(g_pump_main_runloop);
        }
        return;
    }
    const double target_sec = now_sec + (static_cast<double>(effective_ms) / 1000.0);
    // Avoid redundant `CFRunLoopTimerSetNextFireDate` syscalls when an equally early or earlier
    // deadline is already armed (within 0.5ms tolerance).
    if (g_pump_scheduled_fire_time <= 0.0 || (target_sec + 0.0005) < g_pump_scheduled_fire_time) {
        g_pump_scheduled_fire_time = target_sec;
        CFRunLoopTimerSetNextFireDate(g_pump_timer, target_sec);
    }
}

void install_external_pump_on_main_runloop() {
    auto installBlock = ^{
        std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
        if (g_pump_immediate_source != nullptr && g_pump_timer != nullptr) {
            return;
        }
        CFRunLoopRef mainLoop = CFRunLoopGetMain();
        if (mainLoop == nullptr) {
            return;
        }
        CFRetain(mainLoop);
        g_pump_main_runloop = mainLoop;

        CFRunLoopSourceContext sourceCtx = {};
        sourceCtx.version = 0;
        sourceCtx.perform = prism_cef_pump_immediate_source_callback;
        CFRunLoopSourceRef source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceCtx);
        if (source != nullptr) {
            CFRunLoopAddSource(mainLoop, source, kCFRunLoopCommonModes);
            g_pump_immediate_source = source;
        }

        const CFAbsoluteTime distantFuture =
            CFAbsoluteTimeGetCurrent() + kExternalPumpDistantFutureSec;
        CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
            kCFAllocatorDefault,
            distantFuture,
            kExternalPumpDistantFutureSec,
            0,
            0,
            prism_cef_pump_timer_callback,
            nullptr
        );
        if (timer != nullptr) {
            CFRunLoopAddTimer(mainLoop, timer, kCFRunLoopCommonModes);
            g_pump_timer = timer;
        }
        g_pump_scheduled_fire_time = 0.0;
    };

    if ([NSThread isMainThread]) {
        installBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), installBlock);
    }
}

void teardown_external_pump_on_main_runloop() {
    CFRunLoopRef loopToRelease = nullptr;
    CFRunLoopSourceRef sourceToRelease = nullptr;
    CFRunLoopTimerRef timerToRelease = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
        loopToRelease = g_pump_main_runloop;
        sourceToRelease = g_pump_immediate_source;
        timerToRelease = g_pump_timer;
        g_pump_main_runloop = nullptr;
        g_pump_immediate_source = nullptr;
        g_pump_timer = nullptr;
        g_pump_scheduled_fire_time = 0.0;
    }

    auto cleanupBlock = ^{
        if (sourceToRelease != nullptr) {
            if (loopToRelease != nullptr) {
                CFRunLoopRemoveSource(loopToRelease, sourceToRelease, kCFRunLoopCommonModes);
            }
            CFRunLoopSourceInvalidate(sourceToRelease);
            CFRelease(sourceToRelease);
        }
        if (timerToRelease != nullptr) {
            if (loopToRelease != nullptr) {
                CFRunLoopRemoveTimer(loopToRelease, timerToRelease, kCFRunLoopCommonModes);
            }
            CFRunLoopTimerInvalidate(timerToRelease);
            CFRelease(timerToRelease);
        }
        if (loopToRelease != nullptr) {
            CFRelease(loopToRelease);
        }
    };

    if ([NSThread isMainThread]) {
        cleanupBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), cleanupBlock);
    }
}

void schedule_external_message_pump_work(int64_t delay_ms) {
    if (g_shutting_down.load(std::memory_order_acquire)
        || !g_runtime_initialized.load(std::memory_order_acquire)) {
        return;
    }

    std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
    if (g_pump_main_runloop == nullptr) {
        return;
    }

    if (delay_ms <= 0) {
        if (g_pump_immediate_source != nullptr) {
            CFRunLoopSourceSignal(g_pump_immediate_source);
            CFRunLoopWakeUp(g_pump_main_runloop);
        }
        return;
    }

    arm_pump_timer_locked(CFAbsoluteTimeGetCurrent(), delay_ms);
}

}  // namespace

static void prism_cef_request_immediate_pump_work_if_running(void) {
    schedule_external_message_pump_work(0);
}

namespace {

std::mutex g_runtime_lifecycle_mutex;

std::mutex g_relaunch_callback_mutex;
PrismCefAppRelaunchCallback g_relaunch_callback = nullptr;
void *g_relaunch_callback_context = nullptr;

std::mutex g_accept_languages_mutex;
std::string g_accept_languages;
std::string g_accept_language_header;
std::string g_primary_locale;
std::atomic<int32_t> g_default_font_size_pt{16};
std::atomic<int32_t> g_minimum_font_size_pt{0};
std::atomic<bool> g_hardware_acceleration_enabled{true};

struct StagedPrefValue {
    enum class Kind {
        Bool,
        Int,
        String,
    };
    Kind kind{Kind::Bool};
    bool bool_val{false};
    int32_t int_val{0};
    std::string str_val;
};

struct FontFamiliesConfig {
    std::string standard;
    std::string serif;
    std::string sans_serif;
    std::string fixed;
};

std::mutex g_staged_prefs_mutex;
std::unordered_map<std::string, StagedPrefValue> g_staged_prefs;
std::unordered_map<std::string, StagedPrefValue> g_staged_incognito_prefs;

std::mutex g_font_families_mutex;
FontFamiliesConfig g_font_families;

bool has_ascii_prefix_ci(const char *str, const char *prefix) noexcept {
    if (str == nullptr || prefix == nullptr) {
        return false;
    }
    while (*prefix != '\0') {
        if (*str == '\0') {
            return false;
        }
        if (std::tolower(static_cast<unsigned char>(*str))
            != std::tolower(static_cast<unsigned char>(*prefix))) {
            return false;
        }
        ++str;
        ++prefix;
    }
    return true;
}

/// Returns true for internal browser/extension/DevTools URL schemes that MUST NEVER be passed
/// to Rust Prism Shields adblock interception (e.g. Bitwarden `use_dynamic_url` overlays and
/// Chromium DevTools frontend resources).
bool url_is_extension_or_devtools_scheme(const char *url) noexcept {
    if (url == nullptr || url[0] == '\0') {
        return false;
    }
    return has_ascii_prefix_ci(url, "chrome-extension://")
        || has_ascii_prefix_ci(url, "devtools://")
        || has_ascii_prefix_ci(url, "chrome-devtools://")
        || has_ascii_prefix_ci(url, "chrome-untrusted://")
        || has_ascii_prefix_ci(url, "chrome://");
}

/// Returns true strictly for well-formed `chrome-extension://<32-char-a-p-id>/<path>` URLs
/// created by installed MV3 extensions via `chrome.windows.create` (e.g. Bitwarden Passkey/FIDO2
/// confirmation popouts `popup/index.html?...#/fido2`, vault unlock popouts, view-item popouts,
/// or Web3 wallet approval popups). Rejects non-extension schemes, invalid IDs, control chars,
/// and path traversal segments so rogue `http(s)`/`chrome://` frames remain strictly suppressed.
bool is_allowed_extension_popout_url(const char *url) noexcept {
    if (url == nullptr || !has_ascii_prefix_ci(url, "chrome-extension://")) {
        return false;
    }
    static constexpr size_t kSchemeLen = 19; // strlen("chrome-extension://")
    const char *host = url + kSchemeLen;
    for (size_t i = 0; i < 32; ++i) {
        const unsigned char c = static_cast<unsigned char>(host[i]);
        const unsigned char lower = static_cast<unsigned char>(std::tolower(c));
        if (lower < 'a' || lower > 'p') {
            return false;
        }
    }
    if (host[32] != '/') {
        return false;
    }
    const char *rest = host + 33;
    if (*rest == '\0') {
        return false;
    }
    for (const char *p = rest; *p != '\0'; ++p) {
        const unsigned char c = static_cast<unsigned char>(*p);
        if (c < 0x20U || c == 0x7FU) {
            return false;
        }
        if (p[0] == '.' && p[1] == '.' && (p[2] == '/' || p[2] == '\\' || p[2] == '\0')) {
            return false;
        }
    }
    return true;
}

bool is_safe_pref_suffix(const char *suffix) noexcept {
    if (suffix == nullptr || suffix[0] == '\0') {
        return false;
    }
    size_t len = 0;
    char prev = '\0';
    for (const char *p = suffix; *p != '\0'; ++p) {
        const unsigned char c = static_cast<unsigned char>(*p);
        const bool ok = (c >= 'a' && c <= 'z')
            || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9')
            || c == '.' || c == '_' || c == '-';
        if (!ok) {
            return false;
        }
        if (c == '.' && prev == '.') {
            return false;
        }
        prev = static_cast<char>(c);
        ++len;
        if (len > 128) {
            return false;
        }
    }
    return prev != '.';
}

bool is_allowed_browser_pref_key(const char *key) noexcept {
    if (key == nullptr || key[0] == '\0') {
        return false;
    }
    static constexpr const char kWebPrefsPrefix[] = "webkit.webprefs.";
    static constexpr size_t kWebPrefsPrefixLen = sizeof(kWebPrefsPrefix) - 1;
    if (std::strncmp(key, kWebPrefsPrefix, kWebPrefsPrefixLen) == 0) {
        return is_safe_pref_suffix(key + kWebPrefsPrefixLen);
    }

    static constexpr const char kContentSettingPrefix[] = "profile.default_content_setting_values.";
    static constexpr size_t kContentSettingPrefixLen = sizeof(kContentSettingPrefix) - 1;
    if (std::strncmp(key, kContentSettingPrefix, kContentSettingPrefixLen) == 0) {
        return is_safe_pref_suffix(key + kContentSettingPrefixLen);
    }

    static constexpr const char *kExactAllowedKeys[] = {
        "profile.cookie_controls_mode",
        "profile.block_third_party_cookies",
        "plugins.always_open_pdf_externally",
        "safebrowsing.enabled",
        "safebrowsing.enhanced",
        "dns_over_https.mode",
        "dns_over_https.templates",
        "enable_do_not_track",
        "credentials_enable_service",
        "credentials_enable_autosignin",
        "autofill.profile_enabled",
        "autofill.credit_card_enabled",
        "autofill.credit_card_cvc_storage_enabled",
        "autofill.payment_methods_mandatory_reauth",
        "payments.can_make_payment_enabled",
        "intl.accept_languages",
        "intl.selected_languages",
    };
    for (const char *allowed : kExactAllowedKeys) {
        if (std::strcmp(key, allowed) == 0) {
            return true;
        }
    }
    return false;
}

std::string sanitize_font_family_name(const char *raw) {
    if (raw == nullptr) {
        return {};
    }
    std::string out;
    out.reserve(64);
    for (const char *p = raw; *p != '\0' && out.size() < 128; ++p) {
        const unsigned char c = static_cast<unsigned char>(*p);
        if (c < 0x20U || c == 0x7FU) {
            continue;
        }
        out.push_back(static_cast<char>(c));
    }
    while (!out.empty() && std::isspace(static_cast<unsigned char>(out.front())) != 0) {
        out.erase(out.begin());
    }
    while (!out.empty() && std::isspace(static_cast<unsigned char>(out.back())) != 0) {
        out.pop_back();
    }
    return out;
}

std::mutex g_download_callback_mutex;
PrismCefBeforeDownloadCallback g_before_download_callback = nullptr;
PrismCefDownloadUpdatedCallback g_download_updated_callback = nullptr;
void *g_download_callback_context = nullptr;

std::mutex g_pending_cancel_downloads_mutex;
std::unordered_set<uint32_t> g_pending_cancel_download_ids;

std::atomic<int32_t> g_last_init_exit_code{0};
std::atomic<bool> g_last_init_was_relaunch_notified{false};

struct ExtensionContentScriptRuleOwned {
    std::string extension_id;
    std::string extension_name;
    std::string extension_version;
    std::vector<std::string> matches;
    std::vector<std::string> exclude_matches;
    std::string css_utf8;
    std::string js_utf8;
    PrismCefContentScriptRunAt run_at{PrismCefContentScriptRunAtDocumentIdle};
    bool enabled{true};
};

std::mutex g_extension_paths_mutex;
std::vector<std::string> g_registered_extension_paths;

std::mutex g_content_scripts_mutex;
std::vector<ExtensionContentScriptRuleOwned> g_extension_content_scripts;

std::mutex g_cws_callback_mutex;
PrismChromeWebStoreInstallCallback g_cws_install_callback = nullptr;
void *g_cws_install_callback_context = nullptr;

std::mutex g_cws_installed_extensions_mutex;
std::string g_cws_installed_extensions_json = "{}";

std::mutex g_suppressed_chrome_window_mutex;
PrismSuppressedChromeWindowURLCallback g_suppressed_chrome_window_url_callback = nullptr;
void *g_suppressed_chrome_window_url_context = nullptr;

std::mutex g_runtime_loaded_extensions_mutex;
std::unordered_set<std::string> g_runtime_loaded_extension_paths;
std::unordered_set<std::string> g_runtime_loaded_extension_ids;

bool is_chrome_ext_id_segment(const std::string &segment, std::string &out_lower) {
    if (segment.size() != 32) {
        return false;
    }
    out_lower.resize(32);
    for (size_t i = 0; i < 32; ++i) {
        const unsigned char c = static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(segment[i])));
        if (c < 'a' || c > 'p') {
            return false;
        }
        out_lower[i] = static_cast<char>(c);
    }
    return true;
}

/// Extracts the canonical 32-character `[a-p]{32}` extension ID from either `<root>/<ext_id>`
/// or managed versioned paths `<root>/<ext_id>/<version>`. Falls back to the leaf basename for
/// unpacked developer folders whose directory name is not a 32-char ID.
std::string extract_extension_id_from_dir_path(const std::string &normalized_path) {
    if (normalized_path.empty()) {
        return {};
    }
    std::string trimmed = normalized_path;
    while (trimmed.size() > 1 && trimmed.back() == '/') {
        trimmed.pop_back();
    }
    const size_t last_slash = trimmed.find_last_of('/');
    const std::string leaf =
        (last_slash == std::string::npos) ? trimmed : trimmed.substr(last_slash + 1);
    std::string ext_id_lower;
    if (is_chrome_ext_id_segment(leaf, ext_id_lower)) {
        return ext_id_lower;
    }
    if (last_slash != std::string::npos && last_slash > 0) {
        const std::string parent_path = trimmed.substr(0, last_slash);
        const size_t parent_slash = parent_path.find_last_of('/');
        const std::string parent_seg =
            (parent_slash == std::string::npos) ? parent_path : parent_path.substr(parent_slash + 1);
        if (is_chrome_ext_id_segment(parent_seg, ext_id_lower)) {
            return ext_id_lower;
        }
    }
    return leaf;
}

bool is_extension_id_loaded_in_cef_runtime(const std::string &extension_id) {
    if (extension_id.empty()) {
        return false;
    }
    std::string lowered = extension_id;
    for (char &ch : lowered) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    std::lock_guard<std::mutex> lock(g_runtime_loaded_extensions_mutex);
    return g_runtime_loaded_extension_ids.find(lowered) != g_runtime_loaded_extension_ids.end();
}

std::string normalize_extension_dir_key(const std::string &raw_path) {
    if (raw_path.empty()) {
        return {};
    }
    std::string trimmed = raw_path;
    while (trimmed.size() > 1 && trimmed.back() == '/') {
        trimmed.pop_back();
    }
    char resolved[PATH_MAX];
    if (realpath(trimmed.c_str(), resolved) != nullptr) {
        std::string canonical(resolved);
        while (canonical.size() > 1 && canonical.back() == '/') {
            canonical.pop_back();
        }
        return canonical;
    }
    return trimmed;
}

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
bool url_has_http_or_https_scheme(const std::string &value) noexcept {
    auto matches_ci = [&value](const char *prefix, size_t len) noexcept {
        if (value.size() < len) {
            return false;
        }
        for (size_t i = 0; i < len; ++i) {
            const int lhs = std::tolower(static_cast<unsigned char>(value[i]));
            const int rhs = std::tolower(static_cast<unsigned char>(prefix[i]));
            if (lhs != rhs) {
                return false;
            }
        }
        return true;
    };
    return matches_ci("https://", 8) || matches_ci("http://", 7);
}
#endif

// Sanitizes an Accept-Language CSV into pure comma-delimited BCP-47 language codes
// suitable for Chromium `CefSettings.accept_language_list`, `intl.accept_languages`,
// and `intl.selected_languages` (strips whitespace and `;q=...` HTTP quality weights).
std::string sanitize_accept_languages_csv(const char *languages_csv) {
    if (languages_csv == nullptr) {
        return {};
    }
    std::vector<std::string> tags;
    std::unordered_set<std::string> seen_lower;
    const char *p = languages_csv;
    while (*p != '\0') {
        while (*p == ',' || std::isspace(static_cast<unsigned char>(*p)) != 0) {
            ++p;
        }
        if (*p == '\0') {
            break;
        }
        const char *start = p;
        while (*p != '\0' && *p != ',') {
            ++p;
        }
        std::string token(start, static_cast<size_t>(p - start));
        // Strip `;q=...` parameter suffix if caller passed an RFC 9110 header value.
        const size_t semi = token.find(';');
        if (semi != std::string::npos) {
            token.erase(semi);
        }
        // Normalize underscores (`zh_TW`) to hyphens (`zh-TW`) and drop whitespace/invalid chars.
        std::string cleaned;
        cleaned.reserve(token.size());
        for (char ch : token) {
            const unsigned char uc = static_cast<unsigned char>(ch);
            if (std::isspace(uc) != 0) {
                continue;
            }
            if (ch == '_') {
                cleaned.push_back('-');
            } else if (std::isalnum(uc) != 0 || ch == '-') {
                cleaned.push_back(ch);
            }
        }
        if (cleaned.size() < 2 || cleaned.size() > 35
            || std::isalpha(static_cast<unsigned char>(cleaned.front())) == 0) {
            continue;
        }
        std::string lowered = cleaned;
        for (char &ch : lowered) {
            ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        }
        if (seen_lower.insert(lowered).second) {
            tags.push_back(std::move(cleaned));
            if (tags.size() >= 12) {
                break;
            }
        }
    }

    std::string out;
    for (size_t i = 0; i < tags.size(); ++i) {
        if (i > 0) {
            out.push_back(',');
        }
        out += tags[i];
    }
    return out;
}

std::string resolve_primary_cef_locale(const std::string &clean_codes_csv) {
    if (clean_codes_csv.empty()) {
        return {};
    }
    const size_t comma = clean_codes_csv.find(',');
    const std::string first =
        (comma == std::string::npos) ? clean_codes_csv : clean_codes_csv.substr(0, comma);
    if (first.empty()) {
        return {};
    }
    std::string lowered = first;
    for (char &ch : lowered) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    if (lowered == "zh-tw" || lowered == "zh-hant" || lowered == "zh-hant-tw"
        || lowered == "zh-hk" || lowered == "zh-mo") {
        return "zh-TW";
    }
    if (lowered == "zh-cn" || lowered == "zh-hans" || lowered == "zh-hans-cn"
        || lowered == "zh-sg" || lowered == "zh") {
        return "zh-CN";
    }
    if (lowered == "ja" || lowered == "ja-jp") {
        return "ja";
    }
    if (lowered == "ko" || lowered == "ko-kr") {
        return "ko";
    }
    if (lowered == "en-gb") {
        return "en-GB";
    }
    if (lowered == "en" || lowered == "en-us") {
        return "en-US";
    }
    return first;
}

std::string format_http_accept_language_header(const std::string &clean_codes_csv) {
    if (clean_codes_csv.empty()) {
        return {};
    }
    std::string out;
    size_t start = 0;
    size_t index = 0;
    while (start < clean_codes_csv.size()) {
        const size_t comma = clean_codes_csv.find(',', start);
        const std::string tag = (comma == std::string::npos)
            ? clean_codes_csv.substr(start)
            : clean_codes_csv.substr(start, comma - start);
        if (!tag.empty()) {
            if (!out.empty()) {
                out.push_back(',');
            }
            out += tag;
            if (index > 0) {
                const int tenths = (index < 9) ? static_cast<int>(10 - index) : 1;
                out += ";q=0.";
                out.push_back(static_cast<char>('0' + tenths));
            }
            ++index;
        }
        if (comma == std::string::npos) {
            break;
        }
        start = comma + 1;
    }
    return out;
}

void store_accept_languages_globals(const std::string &clean_codes_csv) {
    const std::string primary = resolve_primary_cef_locale(clean_codes_csv);
    const std::string header = format_http_accept_language_header(clean_codes_csv);
    std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
    g_accept_languages = clean_codes_csv;
    g_accept_language_header = header;
    g_primary_locale = primary;
}

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
std::unique_ptr<CefScopedLibraryLoader> g_cef_library_loader;
bool g_cef_loaded_via_direct_path = false;
#endif

constexpr NSUInteger kMaxFormJsonSanitizeDepth = 32;

// Fallback associated-object key & IMPs when standard NSApplication was instantiated
// before `prism_cef_install_nsapplication()` ran.
static char kPrismFallbackHandlingSendEventKey = 0;
static void (*g_original_nsapp_send_event)(id, SEL, NSEvent *) = nullptr;

static BOOL prism_fallback_is_handling_send_event(id self, SEL _cmd) {
    (void)_cmd;
    NSNumber *flag = objc_getAssociatedObject(self, &kPrismFallbackHandlingSendEventKey);
    return flag.boolValue;
}

static void prism_fallback_set_handling_send_event(id self, SEL _cmd, BOOL handling) {
    (void)_cmd;
    objc_setAssociatedObject(
        self,
        &kPrismFallbackHandlingSendEventKey,
        @(handling),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC
    );
}

static void prism_fallback_send_event(id self, SEL _cmd, NSEvent *event) {
    const BOOL previous = prism_fallback_is_handling_send_event(self, _cmd);
    prism_fallback_set_handling_send_event(self, _cmd, YES);
    @try {
        if (g_original_nsapp_send_event != nullptr) {
            g_original_nsapp_send_event(self, _cmd, event);
        }
    } @finally {
        prism_fallback_set_handling_send_event(self, _cmd, previous);
    }
    if (event != nil && prism_cef_should_wake_pump_for_nsevent_type(static_cast<int64_t>(event.type))) {
        prism_cef_request_immediate_pump_work_if_running();
    }
}

void install_cef_app_protocol_safeguard_on_existing_nsapp(NSApplication *app) {
    if (app == nil || [app conformsToProtocol:@protocol(CefAppProtocol)]) {
        return;
    }
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class appClass = [app class];
        if (!class_respondsToSelector(appClass, @selector(isHandlingSendEvent))) {
            class_addMethod(
                appClass,
                @selector(isHandlingSendEvent),
                reinterpret_cast<IMP>(prism_fallback_is_handling_send_event),
                "B@:"
            );
        }
        if (!class_respondsToSelector(appClass, @selector(setHandlingSendEvent:))) {
            class_addMethod(
                appClass,
                @selector(setHandlingSendEvent:),
                reinterpret_cast<IMP>(prism_fallback_set_handling_send_event),
                "v@:B"
            );
        }
        Method sendEventMethod = class_getInstanceMethod(appClass, @selector(sendEvent:));
        if (sendEventMethod != nullptr && g_original_nsapp_send_event == nullptr) {
            g_original_nsapp_send_event = reinterpret_cast<void (*)(id, SEL, NSEvent *)>(
                method_getImplementation(sendEventMethod)
            );
            method_setImplementation(
                sendEventMethod,
                reinterpret_cast<IMP>(prism_fallback_send_event)
            );
        }
        class_addProtocol(appClass, @protocol(CrAppProtocol));
        class_addProtocol(appClass, @protocol(CrAppControlProtocol));
        class_addProtocol(appClass, @protocol(CefAppProtocol));
    });
}

inline void copy_cstr_bounded(char *dst, size_t dst_size, const char *src) noexcept {
    if (dst == nullptr || dst_size == 0) {
        return;
    }
    if (src == nullptr || src[0] == '\0') {
        dst[0] = '\0';
        return;
    }
    const size_t max_copy = dst_size - 1;
    const size_t len = strnlen(src, max_copy);
    std::memcpy(dst, src, len);
    dst[len] = '\0';
}

inline size_t copy_std_string(const std::string &src, char *dst, size_t dst_size) noexcept {
    if (dst == nullptr || dst_size == 0) {
        return 0;
    }
    const size_t max_copy = dst_size - 1;
    const size_t copy_len = std::min(src.size(), max_copy);
    if (copy_len > 0) {
        std::memcpy(dst, src.data(), copy_len);
    }
    dst[copy_len] = '\0';
    return copy_len;
}

inline std::string derive_title_from_url(const std::string &url) {
    if (url.empty() || url == "about:blank") {
        return "New Tab";
    }
    const size_t scheme_pos = url.find("://");
    const size_t host_start = (scheme_pos == std::string::npos) ? 0 : scheme_pos + 3;
    size_t host_end = url.find('/', host_start);
    if (host_end == std::string::npos) {
        host_end = url.find('?', host_start);
    }
    const std::string host = url.substr(
        host_start,
        host_end == std::string::npos ? std::string::npos : (host_end - host_start)
    );
    return host.empty() ? url : host;
}

inline std::string extract_url_origin_key(const std::string &raw_url) {
    size_t start = 0;
    size_t end = raw_url.size();
    while (start < end && std::isspace(static_cast<unsigned char>(raw_url[start])) != 0) {
        ++start;
    }
    while (end > start && std::isspace(static_cast<unsigned char>(raw_url[end - 1])) != 0) {
        --end;
    }
    if (start >= end) {
        return {};
    }
    const std::string trimmed = raw_url.substr(start, end - start);
    const size_t scheme_pos = trimmed.find("://");
    if (scheme_pos == std::string::npos) {
        std::string lower = trimmed;
        for (char &ch : lower) {
            ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        }
        return lower;
    }

    std::string scheme = trimmed.substr(0, scheme_pos);
    for (char &ch : scheme) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }

    const size_t authority_start = scheme_pos + 3;
    size_t authority_end = trimmed.find_first_of("/?#", authority_start);
    if (authority_end == std::string::npos) {
        authority_end = trimmed.size();
    }
    std::string authority = trimmed.substr(authority_start, authority_end - authority_start);
    const size_t at_pos = authority.rfind('@');
    if (at_pos != std::string::npos) {
        authority = authority.substr(at_pos + 1);
    }
    if (authority.empty()) {
        return scheme + "://";
    }

    std::string host;
    std::string port;
    if (authority.front() == '[') {
        const size_t close_bracket = authority.find(']');
        if (close_bracket != std::string::npos) {
            host = authority.substr(0, close_bracket + 1);
            if (close_bracket + 1 < authority.size() && authority[close_bracket + 1] == ':') {
                port = authority.substr(close_bracket + 2);
            }
        } else {
            host = authority;
        }
    } else {
        const size_t colon_pos = authority.rfind(':');
        if (colon_pos != std::string::npos && authority.find(':') == colon_pos) {
            host = authority.substr(0, colon_pos);
            port = authority.substr(colon_pos + 1);
        } else {
            host = authority;
        }
    }

    for (char &ch : host) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    if ((scheme == "http" && port == "80") || (scheme == "https" && port == "443")) {
        port.clear();
    }

    std::string origin = scheme + "://" + host;
    if (!port.empty()) {
        origin.push_back(':');
        origin += port;
    }
    return origin;
}

inline bool urls_have_different_origin(const std::string &lhs, const std::string &rhs) {
    return extract_url_origin_key(lhs) != extract_url_origin_key(rhs);
}

bool has_cef_subprocess_arg(int32_t argc, char * const *argv) noexcept {
    if (argc <= 1 || argv == nullptr) {
        return false;
    }
    for (int32_t i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        if (arg != nullptr && std::strncmp(arg, "--type=", 7) == 0) {
            return true;
        }
    }
    return false;
}

bool is_sensitive_form_key(NSString *key) {
    NSString *lower = [key lowercaseString];
    static NSArray<NSString *> *const kSensitiveKeywords = @[
        @"password", @"passwd", @"pwd", @"passcode", @"pin",
        @"card", @"credit", @"cvv", @"cvc", @"cc_number", @"pan",
        @"ssn", @"secret", @"token", @"apikey", @"api_key", @"auth",
        @"bearer", @"cookie", @"session", @"iban", @"routing"
    ];
    for (NSString *kw in kSensitiveKeywords) {
        if ([lower containsString:kw]) {
            return true;
        }
    }
    return false;
}

/// Checks if a string value consists purely of 13-19 digits (allowing spaces/hyphens)
/// that satisfy the Luhn checksum, catching payment card numbers even under generic field names.
bool looks_like_luhn_card_number(NSString *value) {
    const char *utf8 = [value UTF8String];
    if (utf8 == nullptr) {
        return false;
    }
    uint8_t digits[24];
    size_t digit_count = 0;
    for (const char *p = utf8; *p != '\0'; ++p) {
        const unsigned char c = static_cast<unsigned char>(*p);
        if (c >= '0' && c <= '9') {
            if (digit_count >= 20) {
                return false;
            }
            digits[digit_count++] = static_cast<uint8_t>(c - '0');
        } else if (c == ' ' || c == '-') {
            continue;
        } else {
            return false;
        }
    }
    if (digit_count < 13 || digit_count > 19) {
        return false;
    }
    int sum = 0;
    bool double_digit = false;
    for (size_t i = digit_count; i > 0; --i) {
        int d = digits[i - 1];
        if (double_digit) {
            d *= 2;
            if (d > 9) {
                d -= 9;
            }
        }
        sum += d;
        double_digit = !double_digit;
    }
    return (sum % 10) == 0;
}

/// Recursively sanitizes JSON dictionaries and arrays with bounded depth (fail-closed if exceeded).
id _Nullable sanitize_json_value(id value, NSUInteger depth, bool &depth_exceeded) {
    if (depth > kMaxFormJsonSanitizeDepth) {
        depth_exceeded = true;
        return nil;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)value;
        NSMutableDictionary *filtered = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        for (id keyObj in dict) {
            if (![keyObj isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *key = (NSString *)keyObj;
            if (is_sensitive_form_key(key)) {
                continue;
            }
            id cleaned = sanitize_json_value(dict[key], depth + 1, depth_exceeded);
            if (depth_exceeded) {
                return nil;
            }
            if (cleaned != nil) {
                filtered[key] = cleaned;
            }
        }
        return filtered;
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *arr = (NSArray *)value;
        NSMutableArray *filtered = [NSMutableArray arrayWithCapacity:arr.count];
        for (id elem in arr) {
            id cleaned = sanitize_json_value(elem, depth + 1, depth_exceeded);
            if (depth_exceeded) {
                return nil;
            }
            if (cleaned != nil) {
                [filtered addObject:cleaned];
            }
        }
        return filtered;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *str = (NSString *)value;
        if (looks_like_luhn_card_number(str)) {
            return nil;
        }
        return str;
    }
    if ([value isKindOfClass:[NSNumber class]] || value == [NSNull null]) {
        return value;
    }
    return nil;
}

/// Defense-in-depth recursive sensitive field scrub before storing/returning Tab Hibernation snapshots.
/// Fails closed to `"{}"` on malformed input, non-object root, or nesting deeper than 32 levels.
std::string sanitize_non_sensitive_form_json(const std::string &raw_json) {
    if (raw_json.empty()) {
        return "{}";
    }
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:raw_json.data() length:raw_json.size()];
        NSError *error = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        if (error != nil || ![parsed isKindOfClass:[NSDictionary class]]) {
            return "{}";
        }
        bool depth_exceeded = false;
        id cleaned = sanitize_json_value(parsed, 0, depth_exceeded);
        if (depth_exceeded || ![cleaned isKindOfClass:[NSDictionary class]]) {
            return "{}";
        }
        NSData *outData = [NSJSONSerialization dataWithJSONObject:cleaned options:0 error:&error];
        if (error != nil || outData == nil) {
            return "{}";
        }
        return std::string(static_cast<const char *>(outData.bytes), outData.length);
    }
}

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF

std::string resolve_realpath_if_exists(const std::string &candidate) {
    if (candidate.empty()) {
        return {};
    }
    char resolved[PATH_MAX];
    if (realpath(candidate.c_str(), resolved) != nullptr) {
        return std::string(resolved);
    }
    return {};
}

std::string normalize_cef_binary_candidate(const std::string &raw_path) {
    if (raw_path.empty()) {
        return {};
    }
    NSString *nsPath = [NSString stringWithUTF8String:raw_path.c_str()];
    if (nsPath == nil) {
        return {};
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:nsPath isDirectory:&isDir]) {
        if (isDir) {
            NSString *inner = [nsPath stringByAppendingPathComponent:@"Chromium Embedded Framework"];
            if ([fm fileExistsAtPath:inner isDirectory:&isDir] && !isDir) {
                return resolve_realpath_if_exists(inner.UTF8String);
            }
            return {};
        }
        return resolve_realpath_if_exists(nsPath.UTF8String);
    }
    return {};
}

std::string get_executable_dir() {
    uint32_t size = 0;
    (void)_NSGetExecutablePath(nullptr, &size);
    if (size == 0) {
        return {};
    }
    std::string exec_buf(size, '\0');
    if (_NSGetExecutablePath(exec_buf.data(), &size) != 0) {
        return {};
    }
    const std::string resolved = resolve_realpath_if_exists(exec_buf.c_str());
    const std::string &effective = resolved.empty() ? std::string(exec_buf.c_str()) : resolved;
    const size_t slash = effective.find_last_of('/');
    return (slash == std::string::npos) ? std::string() : effective.substr(0, slash);
}

std::string parent_directory_of(const std::string &path) {
    const size_t slash = path.find_last_of('/');
    if (slash == std::string::npos || slash == 0) {
        return {};
    }
    return path.substr(0, slash);
}

bool load_cef_library_for_main_process(std::string &out_framework_dir) {
    out_framework_dir.clear();

    // 1. Primary path: standard macOS .app bundle layout via official CefScopedLibraryLoader::LoadInMain().
    auto loader = std::make_unique<CefScopedLibraryLoader>();
    if (loader->LoadInMain()) {
        g_cef_library_loader = std::move(loader);
        g_cef_loaded_via_direct_path = false;

        @autoreleasepool {
            NSString *frameworksPath = [[NSBundle mainBundle] privateFrameworksPath];
            if (frameworksPath != nil) {
                NSString *cefFramework =
                    [frameworksPath stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
                const std::string resolved = resolve_realpath_if_exists(cefFramework.UTF8String);
                if (!resolved.empty()) {
                    out_framework_dir = resolved;
                }
            }
            if (out_framework_dir.empty()) {
                const std::string exec_dir = get_executable_dir();
                if (!exec_dir.empty()) {
                    out_framework_dir = resolve_realpath_if_exists(
                        exec_dir + "/../Frameworks/Chromium Embedded Framework.framework"
                    );
                }
            }
        }
        return true;
    }

    // 2. Development / standalone harness fallback: PRISM_CEF_FRAMEWORK_PATH env var or
    //    repo-relative `ThirdParty/CEF/Release/Chromium Embedded Framework.framework/...`.
    std::vector<std::string> candidates;
    if (const char *env_path = std::getenv("PRISM_CEF_FRAMEWORK_PATH");
        env_path != nullptr && env_path[0] != '\0') {
        candidates.emplace_back(env_path);
    }

    const std::string kRelRelease =
        "ThirdParty/CEF/Release/Chromium Embedded Framework.framework/Chromium Embedded Framework";
    const std::string kRelSymlink =
        "ThirdParty/CEF/Chromium Embedded Framework.framework/Chromium Embedded Framework";

    candidates.emplace_back(kRelRelease);
    candidates.emplace_back("macos/" + kRelRelease);
    candidates.emplace_back(kRelSymlink);
    candidates.emplace_back("macos/" + kRelSymlink);

    const std::string exec_dir = get_executable_dir();
    if (!exec_dir.empty()) {
        candidates.emplace_back(exec_dir + "/../Frameworks/Chromium Embedded Framework.framework/Chromium Embedded Framework");
        candidates.emplace_back(exec_dir + "/../../" + kRelRelease);
        candidates.emplace_back(exec_dir + "/../../../" + kRelRelease);
        candidates.emplace_back(exec_dir + "/../../../../macos/" + kRelRelease);
    }

    for (const std::string &candidate : candidates) {
        const std::string binary_path = normalize_cef_binary_candidate(candidate);
        if (binary_path.empty()) {
            continue;
        }
        if (cef_load_library(binary_path.c_str()) != 0) {
            g_cef_loaded_via_direct_path = true;
            out_framework_dir = parent_directory_of(binary_path);
            return true;
        }
    }

    std::fprintf(
        stderr,
        "[PrismCefBridge] Failed to load Chromium Embedded Framework via LoadInMain() or fallback paths.\n"
    );
    return false;
}

std::string ensure_writable_root_cache_path(const char *requested_cache_path) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *targetPath = nil;

        if (requested_cache_path != nullptr && requested_cache_path[0] != '\0') {
            NSString *raw = [NSString stringWithUTF8String:requested_cache_path];
            if (raw != nil && raw.length > 0) {
                targetPath = [[raw stringByExpandingTildeInPath] stringByStandardizingPath];
                if (![targetPath isAbsolutePath]) {
                    targetPath = [[fm.currentDirectoryPath stringByAppendingPathComponent:targetPath]
                        stringByStandardizingPath];
                }
            }
        }

        if (targetPath == nil) {
            NSArray<NSString *> *appSupportDirs = NSSearchPathForDirectoriesInDomains(
                NSApplicationSupportDirectory,
                NSUserDomainMask,
                YES
            );
            if (appSupportDirs.count > 0) {
                targetPath = [[appSupportDirs.firstObject
                    stringByAppendingPathComponent:@"com.projectprism.browser.macos"]
                    stringByAppendingPathComponent:@"cef-cache"];
            }
        }

        NSError *error = nil;
        if (targetPath != nil) {
            if ([fm createDirectoryAtPath:targetPath
              withIntermediateDirectories:YES
                               attributes:nil
                                    error:&error]) {
                return std::string(targetPath.UTF8String);
            }
        }

        NSString *fallback = [NSTemporaryDirectory()
            stringByAppendingPathComponent:
                [NSString stringWithFormat:@"prism-cef-cache-%d", getpid()]];
        (void)[fm createDirectoryAtPath:fallback
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:nil];
        return std::string(fallback.UTF8String);
    }
}

void schedule_message_pump_work_on_main(int64_t delay_ms) {
    schedule_external_message_pump_work(delay_ms);
}

const char *cef_resource_type_to_cstr(CefRequest::ResourceType type) noexcept {
    switch (type) {
        case RT_MAIN_FRAME: return "main_frame";
        case RT_SUB_FRAME: return "sub_frame";
        case RT_STYLESHEET: return "stylesheet";
        case RT_SCRIPT: return "script";
        case RT_IMAGE: return "image";
        case RT_FONT_RESOURCE: return "font";
        case RT_SUB_RESOURCE: return "sub_resource";
        case RT_OBJECT: return "object";
        case RT_MEDIA: return "media";
        case RT_WORKER: return "worker";
        case RT_SHARED_WORKER: return "shared_worker";
        case RT_PREFETCH: return "prefetch";
        case RT_FAVICON: return "favicon";
        case RT_XHR: return "xhr";
        case RT_PING: return "ping";
        case RT_SERVICE_WORKER: return "service_worker";
        case RT_CSP_REPORT: return "csp_report";
        case RT_PLUGIN_RESOURCE: return "plugin_resource";
        default: return "other";
    }
}

std::string trim_ascii_whitespace(const std::string &input) {
    size_t start = 0;
    while (start < input.size() && std::isspace(static_cast<unsigned char>(input[start])) != 0) {
        ++start;
    }
    size_t end = input.size();
    while (end > start && std::isspace(static_cast<unsigned char>(input[end - 1])) != 0) {
        --end;
    }
    return input.substr(start, end - start);
}

bool has_http_or_https_scheme_prefix(const std::string &value) noexcept {
    auto matches_prefix_ci = [&value](const char *prefix, size_t len) noexcept {
        if (value.size() < len) {
            return false;
        }
        for (size_t i = 0; i < len; ++i) {
            const int lhs = std::tolower(static_cast<unsigned char>(value[i]));
            const int rhs = std::tolower(static_cast<unsigned char>(prefix[i]));
            if (lhs != rhs) {
                return false;
            }
        }
        return true;
    };
    return matches_prefix_ci("https://", 8) || matches_prefix_ci("http://", 7);
}
#endif

std::string js_escape_string_literal(const std::string &input) {
    static constexpr char kHexDigits[] = "0123456789abcdef";
    std::string out;
    out.reserve(input.size() + 16);
    const size_t len = input.size();
    for (size_t i = 0; i < len; ++i) {
        const unsigned char c = static_cast<unsigned char>(input[i]);

        // Escape UTF-8 U+2028 (Line Separator: E2 80 A8) and U+2029 (Paragraph Separator: E2 80 A9),
        // which act as line terminators in JavaScript string literals (CWE-116 / SEC-09).
        if (c == 0xE2U && (len - i) >= 3) {
            const unsigned char c1 = static_cast<unsigned char>(input[i + 1]);
            const unsigned char c2 = static_cast<unsigned char>(input[i + 2]);
            if (c1 == 0x80U && c2 == 0xA8U) {
                out += "\\u2028";
                i += 2;
                continue;
            }
            if (c1 == 0x80U && c2 == 0xA9U) {
                out += "\\u2029";
                i += 2;
                continue;
            }
        }

        switch (c) {
            case '\\': out += "\\\\"; break;
            case '"': out += "\\\""; break;
            case '\'': out += "\\'"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            case '<': out += "\\u003c"; break;
            case '>': out += "\\u003e"; break;
            case '/':
                // Defense-in-depth against inline HTML `</script>` closing tags.
                if (i > 0 && input[i - 1] == '<') {
                    out += "\\/";
                } else {
                    out.push_back('/');
                }
                break;
            default:
                if (c < 0x20U || c == 0x7FU) {
                    const char esc[6] = {
                        '\\',
                        'u',
                        '0',
                        '0',
                        kHexDigits[(c >> 4U) & 0x0FU],
                        kHexDigits[c & 0x0FU],
                    };
                    out.append(esc, sizeof(esc));
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

std::string to_ascii_lower(const std::string &input) {
    std::string out = input;
    for (char &ch : out) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return out;
}

bool is_valid_chrome_extension_id_str(const std::string &ext_id) noexcept {
    if (ext_id.size() != 32) {
        return false;
    }
    for (unsigned char c : ext_id) {
        if (c < 'a' || c > 'p') {
            return false;
        }
    }
    return true;
}

bool parse_chrome_web_store_url_str(const std::string &raw_url, std::string &out_ext_id) {
    out_ext_id.clear();
    if (raw_url.empty()) {
        return false;
    }

    const size_t scheme_sep = raw_url.find("://");
    if (scheme_sep == std::string::npos) {
        return false;
    }
    const std::string scheme = to_ascii_lower(raw_url.substr(0, scheme_sep));
    if (scheme != "https" && scheme != "http") {
        return false;
    }

    const size_t host_start = scheme_sep + 3;
    size_t path_start = raw_url.find('/', host_start);
    if (path_start == std::string::npos) {
        return false;
    }

    std::string authority = raw_url.substr(host_start, path_start - host_start);
    if (const size_t at_pos = authority.rfind('@'); at_pos != std::string::npos) {
        authority = authority.substr(at_pos + 1);
    }
    if (const size_t colon_pos = authority.find(':'); colon_pos != std::string::npos) {
        authority = authority.substr(0, colon_pos);
    }
    const std::string host = to_ascii_lower(authority);

    size_t path_end = raw_url.find_first_of("?#", path_start);
    std::string path = (path_end == std::string::npos)
        ? raw_url.substr(path_start)
        : raw_url.substr(path_start, path_end - path_start);

    // Split path into non-empty segments.
    std::vector<std::string> segments;
    size_t cursor = 0;
    while (cursor < path.size()) {
        while (cursor < path.size() && path[cursor] == '/') {
            ++cursor;
        }
        if (cursor >= path.size()) {
            break;
        }
        size_t next = path.find('/', cursor);
        if (next == std::string::npos) {
            segments.push_back(path.substr(cursor));
            break;
        }
        segments.push_back(path.substr(cursor, next - cursor));
        cursor = next + 1;
    }

    std::string candidate;
    if (host == "chromewebstore.google.com") {
        // /detail/<id> or /detail/<slug>/<id> (also tolerates optional locale prefix e.g. /hl/detail/...)
        for (size_t i = 0; i < segments.size(); ++i) {
            if (to_ascii_lower(segments[i]) == "detail") {
                if (i + 2 < segments.size()) {
                    const std::string id2 = to_ascii_lower(segments[i + 2]);
                    if (is_valid_chrome_extension_id_str(id2)) {
                        candidate = id2;
                        break;
                    }
                }
                if (i + 1 < segments.size()) {
                    const std::string id1 = to_ascii_lower(segments[i + 1]);
                    if (is_valid_chrome_extension_id_str(id1)) {
                        candidate = id1;
                        break;
                    }
                }
            }
        }
    } else if (host == "chrome.google.com") {
        // /webstore/detail/<id> or /webstore/detail/<slug>/<id>
        for (size_t i = 0; i + 1 < segments.size(); ++i) {
            if (to_ascii_lower(segments[i]) == "webstore"
                && to_ascii_lower(segments[i + 1]) == "detail") {
                if (i + 3 < segments.size()) {
                    const std::string id2 = to_ascii_lower(segments[i + 3]);
                    if (is_valid_chrome_extension_id_str(id2)) {
                        candidate = id2;
                        break;
                    }
                }
                if (i + 2 < segments.size()) {
                    const std::string id1 = to_ascii_lower(segments[i + 2]);
                    if (is_valid_chrome_extension_id_str(id1)) {
                        candidate = id1;
                        break;
                    }
                }
            }
        }
    } else {
        return false;
    }

    if (!is_valid_chrome_extension_id_str(candidate)) {
        return false;
    }
    out_ext_id = candidate;
    return true;
}

bool wildcard_match_linear(const std::string &pattern, const std::string &text) noexcept {
    size_t p = 0;
    size_t t = 0;
    size_t star_p = std::string::npos;
    size_t star_t = 0;

    while (t < text.size()) {
        if (p < pattern.size() && pattern[p] == text[t]) {
            ++p;
            ++t;
        } else if (p < pattern.size() && pattern[p] == '*') {
            star_p = p++;
            star_t = t;
        } else if (star_p != std::string::npos) {
            p = star_p + 1;
            t = ++star_t;
        } else {
            return false;
        }
    }
    while (p < pattern.size() && pattern[p] == '*') {
        ++p;
    }
    return p == pattern.size();
}

bool extension_url_matches_pattern_str(const std::string &raw_url, const std::string &raw_pattern) {
    if (raw_url.empty() || raw_pattern.empty()) {
        return false;
    }

    // Parse URL into scheme, host (without port), and path+query (without fragment).
    const size_t url_scheme_sep = raw_url.find("://");
    if (url_scheme_sep == std::string::npos || url_scheme_sep == 0) {
        return false;
    }
    const std::string url_scheme = to_ascii_lower(raw_url.substr(0, url_scheme_sep));
    const size_t url_after_scheme = url_scheme_sep + 3;
    const size_t url_hash = raw_url.find('#', url_after_scheme);
    const std::string url_no_hash = (url_hash == std::string::npos)
        ? raw_url.substr(url_after_scheme)
        : raw_url.substr(url_after_scheme, url_hash - url_after_scheme);

    std::string url_host;
    std::string url_path;
    if (url_scheme == "file") {
        // file:///path/to/file -> host is empty, path starts at '/'
        const size_t slash = url_no_hash.find('/');
        if (slash == std::string::npos) {
            return false;
        }
        url_host = to_ascii_lower(url_no_hash.substr(0, slash));
        url_path = url_no_hash.substr(slash);
    } else {
        const size_t slash_or_query = url_no_hash.find_first_of("/?");
        std::string authority;
        if (slash_or_query == std::string::npos) {
            authority = url_no_hash;
            url_path = "/";
        } else if (url_no_hash[slash_or_query] == '?') {
            authority = url_no_hash.substr(0, slash_or_query);
            url_path = "/" + url_no_hash.substr(slash_or_query);
        } else {
            authority = url_no_hash.substr(0, slash_or_query);
            url_path = url_no_hash.substr(slash_or_query);
        }
        if (const size_t at_pos = authority.rfind('@'); at_pos != std::string::npos) {
            authority = authority.substr(at_pos + 1);
        }
        if (!authority.empty() && authority.front() == '[') {
            const size_t close_bracket = authority.find(']');
            if (close_bracket == std::string::npos) {
                return false;
            }
            url_host = to_ascii_lower(authority.substr(0, close_bracket + 1));
        } else {
            const size_t colon = authority.find(':');
            url_host = to_ascii_lower(
                colon == std::string::npos ? authority : authority.substr(0, colon)
            );
        }
        if (url_host.empty()) {
            return false;
        }
    }

    if (raw_pattern == "<all_urls>") {
        return url_scheme == "http"
            || url_scheme == "https"
            || url_scheme == "file"
            || url_scheme == "ftp";
    }

    // Parse Chrome match pattern: <scheme>://<host><path>
    const size_t pat_scheme_sep = raw_pattern.find("://");
    if (pat_scheme_sep == std::string::npos || pat_scheme_sep == 0) {
        return false;
    }
    const std::string pat_scheme = to_ascii_lower(raw_pattern.substr(0, pat_scheme_sep));
    if (pat_scheme == "*") {
        if (url_scheme != "http" && url_scheme != "https") {
            return false;
        }
    } else if (pat_scheme == "http" || pat_scheme == "https"
               || pat_scheme == "file" || pat_scheme == "ftp") {
        if (url_scheme != pat_scheme) {
            return false;
        }
    } else {
        return false;
    }

    const size_t pat_after_scheme = pat_scheme_sep + 3;
    const size_t pat_path_start = raw_pattern.find('/', pat_after_scheme);
    if (pat_path_start == std::string::npos) {
        return false;
    }
    const std::string pat_host = to_ascii_lower(
        raw_pattern.substr(pat_after_scheme, pat_path_start - pat_after_scheme)
    );
    const std::string pat_path = raw_pattern.substr(pat_path_start);

    if (pat_scheme == "file") {
        if (!pat_host.empty()) {
            return false;
        }
    } else {
        if (pat_host.empty()) {
            return false;
        }
        // Chrome match patterns forbid explicit ports in the host component.
        if (pat_host.find(':') != std::string::npos && pat_host.front() != '[') {
            return false;
        }
        if (pat_host == "*") {
            // Matches any non-empty host.
        } else if (pat_host.size() > 2 && pat_host[0] == '*' && pat_host[1] == '.') {
            const std::string suffix = pat_host.substr(2);
            if (suffix.empty() || suffix.find('*') != std::string::npos) {
                return false;
            }
            if (url_host != suffix) {
                if (url_host.size() <= suffix.size() + 1) {
                    return false;
                }
                const size_t dot_pos = url_host.size() - suffix.size() - 1;
                if (url_host[dot_pos] != '.'
                    || url_host.compare(dot_pos + 1, suffix.size(), suffix) != 0) {
                    return false;
                }
            }
        } else {
            if (pat_host.find('*') != std::string::npos) {
                return false;
            }
            if (url_host != pat_host) {
                return false;
            }
        }
    }

    return wildcard_match_linear(pat_path, url_path);
}

std::vector<std::string> split_newline_patterns(const char *raw_newline_list) {
    std::vector<std::string> result;
    if (raw_newline_list == nullptr || raw_newline_list[0] == '\0') {
        return result;
    }
    const std::string input(raw_newline_list);
    size_t start = 0;
    while (start <= input.size()) {
        size_t end = input.find('\n', start);
        std::string line = (end == std::string::npos)
            ? input.substr(start)
            : input.substr(start, end - start);
        while (!line.empty() && (line.back() == '\r' || line.back() == ' ' || line.back() == '\t')) {
            line.pop_back();
        }
        size_t lead = 0;
        while (lead < line.size() && (line[lead] == ' ' || line[lead] == '\t')) {
            ++lead;
        }
        if (lead > 0) {
            line.erase(0, lead);
        }
        if (!line.empty()) {
            result.push_back(std::move(line));
        }
        if (end == std::string::npos) {
            break;
        }
        start = end + 1;
    }
    return result;
}

uint16_t read_u16_le(const uint8_t *buf, size_t offset) noexcept {
    return static_cast<uint16_t>(buf[offset])
        | (static_cast<uint16_t>(buf[offset + 1]) << 8U);
}

uint32_t read_u32_le(const uint8_t *buf, size_t offset) noexcept {
    return static_cast<uint32_t>(buf[offset])
        | (static_cast<uint32_t>(buf[offset + 1]) << 8U)
        | (static_cast<uint32_t>(buf[offset + 2]) << 16U)
        | (static_cast<uint32_t>(buf[offset + 3]) << 24U);
}

bool read_protobuf_varint(
    const uint8_t *buf,
    size_t len,
    size_t &pos,
    uint64_t &out_val
) noexcept {
    out_val = 0;
    unsigned shift = 0;
    for (int i = 0; i < 10; ++i) {
        if (pos >= len) {
            return false;
        }
        const uint8_t byte = buf[pos++];
        out_val |= static_cast<uint64_t>(byte & 0x7FU) << shift;
        if ((byte & 0x80U) == 0) {
            return true;
        }
        shift += 7;
    }
    return false;
}

std::string encode_crx_id_bytes(const uint8_t *bytes16) {
    std::string id;
    id.reserve(32);
    for (size_t i = 0; i < 16; ++i) {
        id.push_back(static_cast<char>('a' + ((bytes16[i] >> 4U) & 0x0FU)));
        id.push_back(static_cast<char>('a' + (bytes16[i] & 0x0FU)));
    }
    return id;
}

std::string extract_crx3_id_from_header_protobuf(const uint8_t *header, size_t header_len) {
    size_t pos = 0;
    while (pos < header_len) {
        uint64_t tag = 0;
        if (!read_protobuf_varint(header, header_len, pos, tag)) {
            return {};
        }
        const uint64_t field_num = tag >> 3U;
        const uint64_t wire_type = tag & 0x07U;
        if (wire_type == 0) {
            uint64_t ignored = 0;
            if (!read_protobuf_varint(header, header_len, pos, ignored)) {
                return {};
            }
        } else if (wire_type == 1) {
            if (header_len - pos < 8) {
                return {};
            }
            pos += 8;
        } else if (wire_type == 2) {
            uint64_t sub_len = 0;
            if (!read_protobuf_varint(header, header_len, pos, sub_len)
                || sub_len > static_cast<uint64_t>(header_len - pos)) {
                return {};
            }
            if (field_num == 10000) {
                // CrxFileHeader.signed_header_data (SignedData message)
                const uint8_t *sub = header + pos;
                const size_t sub_size = static_cast<size_t>(sub_len);
                size_t spos = 0;
                while (spos < sub_size) {
                    uint64_t stag = 0;
                    if (!read_protobuf_varint(sub, sub_size, spos, stag)) {
                        break;
                    }
                    const uint64_t sfield = stag >> 3U;
                    const uint64_t swire = stag & 0x07U;
                    if (swire == 0) {
                        uint64_t ignored = 0;
                        if (!read_protobuf_varint(sub, sub_size, spos, ignored)) {
                            break;
                        }
                    } else if (swire == 1) {
                        if (sub_size - spos < 8) {
                            break;
                        }
                        spos += 8;
                    } else if (swire == 2) {
                        uint64_t slen = 0;
                        if (!read_protobuf_varint(sub, sub_size, spos, slen)
                            || slen > static_cast<uint64_t>(sub_size - spos)) {
                            break;
                        }
                        if (sfield == 1 && slen == 16) {
                            return encode_crx_id_bytes(sub + spos);
                        }
                        spos += static_cast<size_t>(slen);
                    } else if (swire == 5) {
                        if (sub_size - spos < 4) {
                            break;
                        }
                        spos += 4;
                    } else {
                        break;
                    }
                }
            }
            pos += static_cast<size_t>(sub_len);
        } else if (wire_type == 5) {
            if (header_len - pos < 4) {
                return {};
            }
            pos += 4;
        } else {
            return {};
        }
    }
    return {};
}

std::string extract_crx3_public_key_der_from_header_protobuf(
    const uint8_t *header,
    size_t header_len,
    const std::string &expected_crx_id
) {
    std::vector<std::string> candidate_keys;
    size_t pos = 0;
    while (pos < header_len) {
        uint64_t tag = 0;
        if (!read_protobuf_varint(header, header_len, pos, tag)) {
            break;
        }
        const uint64_t field_num = tag >> 3U;
        const uint64_t wire_type = tag & 0x07U;
        if (wire_type == 0) {
            uint64_t ignored = 0;
            if (!read_protobuf_varint(header, header_len, pos, ignored)) {
                break;
            }
        } else if (wire_type == 1) {
            if (header_len - pos < 8) {
                break;
            }
            pos += 8;
        } else if (wire_type == 2) {
            uint64_t sub_len = 0;
            if (!read_protobuf_varint(header, header_len, pos, sub_len)
                || sub_len > static_cast<uint64_t>(header_len - pos)) {
                break;
            }
            // CrxFileHeader.sha256_with_rsa (field 2) or sha256_with_ecdsa (field 3) -> AsymmetricKeyProof
            if (field_num == 2 || field_num == 3) {
                const uint8_t *sub = header + pos;
                const size_t sub_size = static_cast<size_t>(sub_len);
                size_t spos = 0;
                while (spos < sub_size) {
                    uint64_t stag = 0;
                    if (!read_protobuf_varint(sub, sub_size, spos, stag)) {
                        break;
                    }
                    const uint64_t sfield = stag >> 3U;
                    const uint64_t swire = stag & 0x07U;
                    if (swire == 0) {
                        uint64_t ignored = 0;
                        if (!read_protobuf_varint(sub, sub_size, spos, ignored)) {
                            break;
                        }
                    } else if (swire == 1) {
                        if (sub_size - spos < 8) {
                            break;
                        }
                        spos += 8;
                    } else if (swire == 2) {
                        uint64_t slen = 0;
                        if (!read_protobuf_varint(sub, sub_size, spos, slen)
                            || slen > static_cast<uint64_t>(sub_size - spos)) {
                            break;
                        }
                        // AsymmetricKeyProof.public_key (field 1)
                        if (sfield == 1 && slen > 0 && slen <= 65536) {
                            std::string der(
                                reinterpret_cast<const char *>(sub + spos),
                                static_cast<size_t>(slen)
                            );
                            if (!expected_crx_id.empty()) {
                                unsigned char digest[CC_SHA256_DIGEST_LENGTH];
                                CC_SHA256(der.data(), static_cast<CC_LONG>(der.size()), digest);
                                if (encode_crx_id_bytes(digest) == expected_crx_id) {
                                    return der;
                                }
                            }
                            candidate_keys.push_back(std::move(der));
                        }
                        spos += static_cast<size_t>(slen);
                    } else if (swire == 5) {
                        if (sub_size - spos < 4) {
                            break;
                        }
                        spos += 4;
                    } else {
                        break;
                    }
                }
            }
            pos += static_cast<size_t>(sub_len);
        } else if (wire_type == 5) {
            if (header_len - pos < 4) {
                break;
            }
            pos += 4;
        } else {
            break;
        }
    }
    // Only fall back to the first candidate proof key when `SignedData.crx_id` was absent.
    // When `expected_crx_id` is non-empty but matched no proof key, return empty so malformed
    // CRX3 packages never inject a mismatched `"key"` into `manifest.json`.
    if (!expected_crx_id.empty()) {
        return {};
    }
    return candidate_keys.empty() ? std::string() : candidate_keys.front();
}

std::string base64_encode_bytes(const void *bytes, size_t len) {
    if (bytes == nullptr || len == 0) {
        return {};
    }
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:bytes length:len];
        NSString *b64 = [data base64EncodedStringWithOptions:0];
        const char *utf8 = [b64 UTF8String];
        return (utf8 != nullptr) ? std::string(utf8) : std::string();
    }
}

bool zip_entry_path_is_safe_str(const std::string &path) noexcept {
    if (path.empty() || path.size() > 1024) {
        return false;
    }
    // Reject absolute paths, backslashes (Windows traversal), colons (drive/resource fork),
    // NUL bytes, and ASCII control characters.
    if (path.front() == '/' || path.front() == '\\') {
        return false;
    }
    for (unsigned char c : path) {
        if (c == '\\' || c == ':' || c < 0x20U || c == 0x7FU) {
            return false;
        }
    }
    // Check each `/`-delimited segment for `..` traversal or empty inner segments (`//`).
    size_t start = 0;
    while (start < path.size()) {
        const size_t slash = path.find('/', start);
        const bool is_trailing_slash = (slash != std::string::npos && slash + 1 == path.size());
        const std::string segment = (slash == std::string::npos)
            ? path.substr(start)
            : path.substr(start, slash - start);
        if (segment == "..") {
            return false;
        }
        if (segment.empty()) {
            // Disallow `//` or leading `/`; trailing `/` on directory entries already has non-empty segment before it.
            return false;
        }
        if (slash == std::string::npos || is_trailing_slash) {
            break;
        }
        start = slash + 1;
    }
    return true;
}

bool zip_validate_archive_file(const std::string &zip_path, std::string &out_error) {
    out_error.clear();
    if (zip_path.empty()) {
        out_error = "Empty ZIP path";
        return false;
    }

    std::ifstream file(zip_path, std::ios::binary | std::ios::ate);
    if (!file.is_open()) {
        out_error = "Unable to open ZIP archive";
        return false;
    }
    const std::streamoff size_off = file.tellg();
    if (size_off < 22) {
        out_error = "ZIP archive is truncated or too small";
        return false;
    }
    constexpr uint64_t kMaxArchiveBytes = 128ULL * 1024ULL * 1024ULL;
    if (static_cast<uint64_t>(size_off) > kMaxArchiveBytes) {
        out_error = "ZIP archive exceeds maximum allowed size (128 MB)";
        return false;
    }
    const size_t file_size = static_cast<size_t>(size_off);
    std::vector<uint8_t> bytes(file_size);
    file.seekg(0, std::ios::beg);
    if (!file.read(reinterpret_cast<char *>(bytes.data()), static_cast<std::streamsize>(file_size))) {
        out_error = "Failed to read ZIP archive bytes";
        return false;
    }

    // Locate End of Central Directory (EOCD: PK\x05\x06) from tail (up to 65535-byte comment).
    const size_t max_backtrack = std::min<size_t>(file_size, 22U + 65535U);
    const size_t search_start = file_size - max_backtrack;
    size_t eocd_pos = std::string::npos;
    for (size_t pos = file_size - 22;; --pos) {
        if (read_u32_le(bytes.data(), pos) == 0x06054b50U) {
            const uint16_t comment_len = read_u16_le(bytes.data(), pos + 20);
            if (pos + 22 + comment_len == file_size) {
                eocd_pos = pos;
                break;
            }
        }
        if (pos == search_start) {
            break;
        }
    }
    if (eocd_pos == std::string::npos) {
        out_error = "Missing or invalid ZIP End of Central Directory record";
        return false;
    }

    const uint16_t disk_number = read_u16_le(bytes.data(), eocd_pos + 4);
    const uint16_t cd_disk = read_u16_le(bytes.data(), eocd_pos + 6);
    const uint16_t total_entries = read_u16_le(bytes.data(), eocd_pos + 10);
    const uint32_t cd_size = read_u32_le(bytes.data(), eocd_pos + 12);
    const uint32_t cd_offset = read_u32_le(bytes.data(), eocd_pos + 16);

    if (disk_number != 0 || cd_disk != 0) {
        out_error = "Multi-disk ZIP archives are not supported";
        return false;
    }
    constexpr uint16_t kMaxEntries = 4096;
    if (total_entries > kMaxEntries) {
        out_error = "ZIP archive contains too many entries (limit: 4096)";
        return false;
    }
    if (cd_offset > eocd_pos || cd_size > eocd_pos - cd_offset) {
        out_error = "ZIP Central Directory bounds are invalid";
        return false;
    }

    const size_t cd_end = static_cast<size_t>(cd_offset) + static_cast<size_t>(cd_size);
    size_t cursor = static_cast<size_t>(cd_offset);
    uint64_t total_uncompressed_bytes = 0;
    constexpr uint64_t kMaxUncompressedBytes = 256ULL * 1024ULL * 1024ULL;

    for (uint16_t i = 0; i < total_entries; ++i) {
        if (cd_end - cursor < 46) {
            out_error = "Truncated ZIP Central Directory entry header";
            return false;
        }
        if (read_u32_le(bytes.data(), cursor) != 0x02014b50U) {
            out_error = "Corrupt ZIP Central Directory entry signature";
            return false;
        }

        const uint16_t version_made_by = read_u16_le(bytes.data(), cursor + 4);
        const uint32_t uncompressed_size = read_u32_le(bytes.data(), cursor + 24);
        const uint16_t name_len = read_u16_le(bytes.data(), cursor + 28);
        const uint16_t extra_len = read_u16_le(bytes.data(), cursor + 30);
        const uint16_t comment_len = read_u16_le(bytes.data(), cursor + 32);
        const uint32_t external_attr = read_u32_le(bytes.data(), cursor + 38);
        const uint32_t local_header_offset = read_u32_le(bytes.data(), cursor + 42);

        const size_t var_len = static_cast<size_t>(name_len)
            + static_cast<size_t>(extra_len)
            + static_cast<size_t>(comment_len);
        if (var_len > cd_end - (cursor + 46)) {
            out_error = "ZIP Central Directory entry extends past directory end";
            return false;
        }

        total_uncompressed_bytes += static_cast<uint64_t>(uncompressed_size);
        if (total_uncompressed_bytes > kMaxUncompressedBytes) {
            out_error = "ZIP uncompressed size exceeds safety limit (256 MB)";
            return false;
        }

        // Reject Unix symbolic links inside the archive to prevent symlink escape attacks.
        if ((version_made_by >> 8U) == 3U) {
            const uint32_t unix_mode = (external_attr >> 16U) & 0xFFFFU;
            if ((unix_mode & 0170000U) == 0120000U) {
                out_error = "ZIP archive contains forbidden symbolic link entry";
                return false;
            }
        }

        const char *name_ptr = reinterpret_cast<const char *>(bytes.data() + cursor + 46);
        for (uint16_t k = 0; k < name_len; ++k) {
            if (name_ptr[k] == '\0') {
                out_error = "ZIP entry path contains embedded NUL byte";
                return false;
            }
        }
        const std::string entry_name(name_ptr, name_len);
        if (!zip_entry_path_is_safe_str(entry_name)) {
            out_error = "Zip Slip path traversal blocked: " + entry_name;
            return false;
        }

        // Cross-check corresponding Local File Header filename to block Central/Local header spoofing.
        if (local_header_offset <= cd_offset && (cd_offset - local_header_offset) >= 30) {
            if (read_u32_le(bytes.data(), local_header_offset) == 0x04034b50U) {
                const uint16_t local_name_len = read_u16_le(bytes.data(), local_header_offset + 26);
                if (static_cast<size_t>(local_name_len) <= (cd_offset - local_header_offset - 30)) {
                    const std::string local_name(
                        reinterpret_cast<const char *>(bytes.data() + local_header_offset + 30),
                        local_name_len
                    );
                    if (!zip_entry_path_is_safe_str(local_name) || local_name != entry_name) {
                        out_error = "ZIP Local/Central filename mismatch blocked: " + entry_name;
                        return false;
                    }
                }
            }
        }

        cursor += 46 + var_len;
    }

    return true;
}

std::unordered_map<std::string, std::string> load_locale_messages_map(
    const std::string &extension_dir,
    const std::string &locale_folder
) {
    std::unordered_map<std::string, std::string> map;
    if (extension_dir.empty() || locale_folder.empty()) {
        return map;
    }
    if (!zip_entry_path_is_safe_str(locale_folder)
        || locale_folder.find('/') != std::string::npos) {
        return map;
    }
    @autoreleasepool {
        NSString *dir = [NSString stringWithUTF8String:extension_dir.c_str()];
        NSString *loc = [NSString stringWithUTF8String:locale_folder.c_str()];
        if (dir == nil || loc == nil) {
            return map;
        }
        NSString *messagesPath = [[[dir stringByAppendingPathComponent:@"_locales"]
            stringByAppendingPathComponent:loc]
            stringByAppendingPathComponent:@"messages.json"];
        NSData *data = [NSData dataWithContentsOfFile:messagesPath];
        if (data == nil || data.length == 0) {
            return map;
        }
        NSError *error = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        if (error != nil || ![parsed isKindOfClass:[NSDictionary class]]) {
            return map;
        }
        NSDictionary *dict = (NSDictionary *)parsed;
        for (id keyObj in dict) {
            if (![keyObj isKindOfClass:[NSString class]]) {
                continue;
            }
            id entryObj = dict[keyObj];
            if (![entryObj isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            id messageObj = ((NSDictionary *)entryObj)[@"message"];
            if (![messageObj isKindOfClass:[NSString class]]) {
                continue;
            }
            const char *kUtf8 = [(NSString *)keyObj UTF8String];
            const char *mUtf8 = [(NSString *)messageObj UTF8String];
            if (kUtf8 != nullptr && mUtf8 != nullptr) {
                map[to_ascii_lower(std::string(kUtf8))] = std::string(mUtf8);
            }
        }
    }
    return map;
}

std::string resolve_localized_extension_string_str(
    const std::string &raw_text,
    const std::string &extension_dir,
    const std::string &default_locale,
    const std::string &preferred_locale
) {
    if (raw_text.find("__MSG_") == std::string::npos || extension_dir.empty()) {
        return raw_text;
    }

    auto normalize_locale = [](const std::string &loc) {
        std::string out = loc;
        for (char &c : out) {
            if (c == '-') {
                c = '_';
            }
        }
        return out;
    };

    std::vector<std::string> candidate_locales;
    auto add_candidate = [&candidate_locales](const std::string &loc) {
        if (loc.empty()) {
            return;
        }
        if (std::find(candidate_locales.begin(), candidate_locales.end(), loc)
            == candidate_locales.end()) {
            candidate_locales.push_back(loc);
        }
    };

    if (!preferred_locale.empty()) {
        const std::string norm = normalize_locale(preferred_locale);
        add_candidate(norm);
        add_candidate(preferred_locale);
        if (const size_t sep = norm.find('_'); sep != std::string::npos && sep > 0) {
            add_candidate(norm.substr(0, sep));
        }
    }
    if (!default_locale.empty()) {
        const std::string norm = normalize_locale(default_locale);
        add_candidate(norm);
        add_candidate(default_locale);
        if (const size_t sep = norm.find('_'); sep != std::string::npos && sep > 0) {
            add_candidate(norm.substr(0, sep));
        }
    }
    add_candidate("en");
    add_candidate("en_US");

    std::vector<std::unordered_map<std::string, std::string>> catalogs;
    for (const std::string &loc : candidate_locales) {
        auto catalog = load_locale_messages_map(extension_dir, loc);
        if (!catalog.empty()) {
            catalogs.push_back(std::move(catalog));
        }
    }
    if (catalogs.empty()) {
        return raw_text;
    }

    std::string out;
    out.reserve(raw_text.size());
    size_t pos = 0;
    while (pos < raw_text.size()) {
        const size_t marker = raw_text.find("__MSG_", pos);
        if (marker == std::string::npos) {
            out.append(raw_text, pos, std::string::npos);
            break;
        }
        out.append(raw_text, pos, marker - pos);
        const size_t key_start = marker + 6;
        const size_t marker_end = raw_text.find("__", key_start);
        if (marker_end == std::string::npos || marker_end == key_start) {
            out.append(raw_text, marker, 6);
            pos = key_start;
            continue;
        }
        const std::string key_lower = to_ascii_lower(raw_text.substr(key_start, marker_end - key_start));
        bool found = false;
        for (const auto &catalog : catalogs) {
            auto it = catalog.find(key_lower);
            if (it != catalog.end()) {
                out.append(it->second);
                found = true;
                break;
            }
        }
        if (!found) {
            out.append(raw_text, marker, (marker_end + 2) - marker);
        }
        pos = marker_end + 2;
    }
    return out;
}

std::string wrap_extension_content_script_js(
    const std::string &ext_id,
    const std::string &ext_name,
    const std::string &ext_version,
    const std::string &js_payload
) {
    const std::string esc_id = js_escape_string_literal(ext_id);
    const std::string esc_name = js_escape_string_literal(ext_name);
    const std::string esc_ver = js_escape_string_literal(ext_version);
    std::string wrapped;
    wrapped.reserve(js_payload.size() + 1400);
    wrapped += "(function(){\n";
    wrapped += "const __prismExtId=\"" + esc_id + "\";\n";
    wrapped += "const __prismRunKey=__prismExtId+':'+" + std::to_string(js_payload.size()) + ";\n";
    wrapped += "window.__prismInjectedExtScripts=window.__prismInjectedExtScripts||{};\n";
    wrapped += "if(window.__prismInjectedExtScripts[__prismRunKey]){return;}\n";
    wrapped += "window.__prismInjectedExtScripts[__prismRunKey]=true;\n";
    wrapped += "const __prismManifest={name:\"" + esc_name + "\",version:\"" + esc_ver + "\"};\n";
    wrapped += "const __prismStoreKey=function(area,k){return 'prism_ext:'+__prismExtId+':'+area+':'+k;};\n";
    wrapped += "const __prismMakeArea=function(area){return {";
    wrapped += "get:function(keys,cb){var res={};try{var list=[];";
    wrapped += "if(typeof keys==='string'){list=[keys];}";
    wrapped += "else if(Array.isArray(keys)){list=keys;}";
    wrapped += "else if(keys&&typeof keys==='object'){list=Object.keys(keys);Object.assign(res,keys);}";
    wrapped += "for(var i=0;i<list.length;i++){var raw=window.localStorage.getItem(__prismStoreKey(area,list[i]));";
    wrapped += "if(raw!==null){try{res[list[i]]=JSON.parse(raw);}catch(_e){res[list[i]]=raw;}}}}catch(_err){}";
    wrapped += "if(typeof cb==='function'){cb(res);}return Promise.resolve(res);},";
    wrapped += "set:function(items,cb){try{if(items&&typeof items==='object'){";
    wrapped += "Object.keys(items).forEach(function(k){window.localStorage.setItem(__prismStoreKey(area,k),JSON.stringify(items[k]));});}}catch(_err){}";
    wrapped += "if(typeof cb==='function'){cb();}return Promise.resolve();},";
    wrapped += "remove:function(keys,cb){try{var list=Array.isArray(keys)?keys:[keys];";
    wrapped += "list.forEach(function(k){window.localStorage.removeItem(__prismStoreKey(area,k));});}catch(_err){}";
    wrapped += "if(typeof cb==='function'){cb();}return Promise.resolve();}";
    wrapped += "};};\n";
    wrapped += "const __prismNoopPort=function(info){return {name:(info&&info.name)||'',disconnect:function(){},postMessage:function(){},";
    wrapped += "onMessage:{addListener:function(){},removeListener:function(){},hasListener:function(){return false;}},";
    wrapped += "onDisconnect:{addListener:function(){},removeListener:function(){},hasListener:function(){return false;}}};};\n";
    wrapped += "const chrome=(window.chrome&&window.chrome.runtime&&window.chrome.runtime.id)?window.chrome:Object.assign({},window.chrome||{},{";
    wrapped += "runtime:{id:__prismExtId,getManifest:function(){return __prismManifest;},";
    wrapped += "getURL:function(p){return 'chrome-extension://'+__prismExtId+'/'+(String(p||'').replace(/^\\/+/,''));},";
    wrapped += "connect:function(info){return __prismNoopPort(info);},";
    wrapped += "onConnect:{addListener:function(){},removeListener:function(){}},";
    wrapped += "onMessage:{addListener:function(){},removeListener:function(){}},";
    wrapped += "sendMessage:function(_m,cb){if(typeof cb==='function'){cb(undefined);}return Promise.resolve(undefined);}},";
    wrapped += "storage:{local:__prismMakeArea('local'),sync:__prismMakeArea('sync'),onChanged:{addListener:function(){}}},";
    wrapped += "i18n:{getMessage:function(k){return String(k||'');},getUILanguage:function(){return navigator.language||'en-US';}}";
    wrapped += "});\n";
    wrapped += "try{\n";
    wrapped += js_payload;
    wrapped += "\n}catch(e){console.warn('[PrismExtension:'+__prismExtId+']',e);}\n";
    wrapped += "})();";
    return wrapped;
}

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
std::string get_joined_load_extension_paths_for_cef(std::vector<std::string> &out_loaded_dirs) {
    out_loaded_dirs.clear();
    std::vector<std::string> paths;
    {
        std::lock_guard<std::mutex> lock(g_extension_paths_mutex);
        paths = g_registered_extension_paths;
    }
    std::string joined;
    for (const std::string &dir : paths) {
        if (dir.empty() || dir.find(',') != std::string::npos) {
            continue;
        }
        struct stat st{};
        const std::string manifest_path = dir + "/manifest.json";
        if (stat(manifest_path.c_str(), &st) != 0 || !S_ISREG(st.st_mode)) {
            continue;
        }
        out_loaded_dirs.push_back(dir);
        if (!joined.empty()) {
            joined.push_back(',');
        }
        joined.append(dir);
    }
    return joined;
}

bool is_svg_favicon_url(const std::string &raw_url) {
    const size_t cut = raw_url.find_first_of("?#");
    const std::string base = to_ascii_lower(
        cut == std::string::npos ? raw_url : raw_url.substr(0, cut)
    );
    return base.size() >= 4 && base.compare(base.size() - 4, 4, ".svg") == 0;
}

bool is_preferred_raster_favicon_url(const std::string &raw_url) {
    const size_t cut = raw_url.find_first_of("?#");
    const std::string base = to_ascii_lower(
        cut == std::string::npos ? raw_url : raw_url.substr(0, cut)
    );
    static const char *const kRasterExts[] = {
        ".png", ".ico", ".webp", ".jpg", ".jpeg", ".gif", ".bmp"
    };
    for (const char *ext : kRasterExts) {
        const size_t ext_len = std::strlen(ext);
        if (base.size() >= ext_len
            && base.compare(base.size() - ext_len, ext_len, ext) == 0) {
            return true;
        }
    }
    return false;
}
#endif

/// Immutable slot for lock-free hot-path reading in `OnBeforeResourceLoad`.
struct InterceptorSlot {
    PrismRequestInterceptorCallback callback;
    void *context;
};

struct LoadEndSlot {
    PrismLoadEndCallback callback;
    void *context;
};

struct DisplayCallbacksSlot {
    PrismCefDisplayCallbacks callbacks;
    void *context;
};

struct CdpResponseSlot {
    PrismCdpResponseCallback callback;
    void *context;
};

struct CdpTransportSlot {
    PrismCdpTransportCallback callback;
    void *context;
};

struct PageEventSlot {
    PrismCefPageEventCallback callback;
    void *context;
};

struct ContextMenuSlot {
    PrismContextMenuCallback callback;
    void *context;
};

struct ConsoleLogEntryOwned {
    PrismCefConsoleLogLevel level{PrismCefConsoleLogLevelInfo};
    std::string message;
    std::string source;
    int32_t line{0};
    int64_t timestamp_ms{0};
};

struct FailedNetworkRequestOwned {
    std::string method;
    std::string url;
    std::string resource_type;
    int32_t status_code{0};
    std::string error_text;
    int64_t timestamp_ms{0};
};

constexpr size_t kMaxDebugRingBufferEntries = PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY;
constexpr size_t kMaxConsoleMessageBytes = 8192;
constexpr size_t kMaxBridgeEventPayloadBytes = 65536;
constexpr char kPrismBridgeEventPrefix[] = "__PRISM_BRIDGE_EVENT__:";
constexpr size_t kPrismBridgeEventPrefixLen = sizeof(kPrismBridgeEventPrefix) - 1;

int64_t current_unix_epoch_ms() noexcept {
    using namespace std::chrono;
    return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

const char *console_level_to_cstr(PrismCefConsoleLogLevel level) noexcept {
    switch (level) {
        case PrismCefConsoleLogLevelVerbose: return "verbose";
        case PrismCefConsoleLogLevelInfo: return "info";
        case PrismCefConsoleLogLevelWarning: return "warning";
        case PrismCefConsoleLogLevelError: return "error";
    }
    return "info";
}

std::string json_escape_string(const std::string &input) {
    std::string out;
    out.reserve(input.size() + 8);
    for (unsigned char c : input) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20U) {
                    char hex[7];
                    std::snprintf(hex, sizeof(hex), "\\u%04x", static_cast<unsigned int>(c));
                    out += hex;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    return out;
}

int hex_digit_value(char c) noexcept {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return 10 + (c - 'a');
    if (c >= 'A' && c <= 'F') return 10 + (c - 'A');
    return -1;
}

std::string percent_decode_ascii_lower(const std::string &raw) {
    std::string out;
    out.reserve(raw.size());
    for (size_t i = 0; i < raw.size(); ++i) {
        if (raw[i] == '%' && i + 2 < raw.size()) {
            const int hi = hex_digit_value(raw[i + 1]);
            const int lo = hex_digit_value(raw[i + 2]);
            if (hi >= 0 && lo >= 0) {
                const unsigned char decoded = static_cast<unsigned char>((hi << 4) | lo);
                if (decoded >= 0x20U && decoded <= 0x7EU) {
                    out.push_back(static_cast<char>(std::tolower(decoded)));
                    i += 2;
                    continue;
                }
            }
        }
        out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(raw[i]))));
    }
    return out;
}

bool is_sensitive_network_query_key(const std::string &raw_key) {
    const std::string lower = percent_decode_ascii_lower(raw_key);
    if (lower.empty()) {
        return false;
    }
    // Exact or token-fragment matches for sensitive credentials, tokens, keys, codes, and sessions.
    static const char *const kExactKeys[] = {
        "key", "code", "sig", "jwt", "otp", "pin", "pwd", "sid", "ssn", "auth",
        "token", "secret", "pass", "passwd", "password", "cookie", "session",
        "sessid", "phpsessid", "jsessionid", "apikey", "api_key", "api-key",
        "access_token", "refresh_token", "id_token", "client_secret", "bearer",
        "authorization", "credential", "credentials", "signature", "private_key",
    };
    for (const char *exact : kExactKeys) {
        if (lower == exact) {
            return true;
        }
    }
    static const char *const kSensitiveSubstrings[] = {
        "token", "secret", "password", "passwd", "apikey", "api_key", "api-key",
        "auth", "session", "cookie", "bearer", "signature", "credential",
        "private_key", "private-key", "access_key", "access-key", "client_key",
        "x-amz-security", "x-amz-credential", "x-amz-signature", "x-goog-signature",
        "sessid", "oauth", "passcode", "pwd",
    };
    for (const char *sub : kSensitiveSubstrings) {
        if (lower.find(sub) != std::string::npos) {
            return true;
        }
    }
    return false;
}

/// Strips userinfo (`user:pass@`), URL fragments (`#...`), and all sensitive query parameters
/// before persisting failed network telemetry. Caps output length to `PRISM_CEF_MAX_URL_LEN - 1`.
std::string sanitize_url_for_network_debug(const std::string &raw_url) {
    if (raw_url.empty()) {
        return {};
    }
    if (raw_url.size() >= 5 && to_ascii_lower(raw_url.substr(0, 5)) == "data:") {
        const size_t comma = raw_url.find(',');
        const std::string header = (comma == std::string::npos)
            ? raw_url.substr(0, std::min<size_t>(raw_url.size(), 64))
            : raw_url.substr(0, std::min<size_t>(comma, 64));
        return header + ",[omitted]";
    }

    // 1. Strip fragment (`#...`), which is never sent over HTTP and frequently holds OAuth tokens.
    const size_t hash_pos = raw_url.find('#');
    std::string working = (hash_pos == std::string::npos) ? raw_url : raw_url.substr(0, hash_pos);

    // 2. Strip authority userinfo (`scheme://user:pass@host` -> `scheme://host`).
    const size_t scheme_sep = working.find("://");
    if (scheme_sep != std::string::npos) {
        const size_t auth_start = scheme_sep + 3;
        const size_t auth_end = working.find_first_of("/?", auth_start);
        const size_t slice_end = (auth_end == std::string::npos) ? working.size() : auth_end;
        const size_t at_pos = working.find('@', auth_start);
        if (at_pos != std::string::npos && at_pos < slice_end) {
            working.erase(auth_start, (at_pos + 1) - auth_start);
        }
    }

    // 3. Filter sensitive query parameters while preserving non-sensitive debugging params.
    const size_t query_pos = working.find('?');
    if (query_pos != std::string::npos) {
        const std::string base = working.substr(0, query_pos);
        const std::string query = working.substr(query_pos + 1);
        std::string safe_query;
        size_t cursor = 0;
        while (cursor <= query.size()) {
            const size_t amp = query.find('&', cursor);
            const std::string pair = (amp == std::string::npos)
                ? query.substr(cursor)
                : query.substr(cursor, amp - cursor);
            if (!pair.empty()) {
                const size_t eq = pair.find('=');
                const std::string key = (eq == std::string::npos) ? pair : pair.substr(0, eq);
                if (!is_sensitive_network_query_key(key)) {
                    if (!safe_query.empty()) {
                        safe_query.push_back('&');
                    }
                    safe_query.append(pair);
                }
            }
            if (amp == std::string::npos) {
                break;
            }
            cursor = amp + 1;
        }
        working = safe_query.empty() ? base : (base + "?" + safe_query);
    }

    constexpr size_t kMaxSanitizedUrlLen = PRISM_CEF_MAX_URL_LEN - 1;
    if (working.size() > kMaxSanitizedUrlLen) {
        working.resize(kMaxSanitizedUrlLen);
    }
    return working;
}

bool parse_bridge_event_json_kind(
    const std::string &payload_json,
    PrismCefPageEventKind &out_kind
) {
    out_kind = PrismCefPageEventKindCustom;
    if (payload_json.empty() || payload_json.size() > kMaxBridgeEventPayloadBytes) {
        return false;
    }
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:payload_json.data() length:payload_json.size()];
        NSError *error = nil;
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        if (error != nil || ![parsed isKindOfClass:[NSDictionary class]]) {
            return false;
        }
        NSDictionary *dict = (NSDictionary *)parsed;
        id kindObj = dict[@"kind"];
        if (![kindObj isKindOfClass:[NSString class]]) {
            kindObj = dict[@"type"];
        }
        if ([kindObj isKindOfClass:[NSString class]]) {
            NSString *kindLower = [(NSString *)kindObj lowercaseString];
            if ([kindLower isEqualToString:@"selection"]) {
                out_kind = PrismCefPageEventKindSelection;
            } else if ([kindLower isEqualToString:@"recorder_action"]
                       || [kindLower isEqualToString:@"recorderaction"]) {
                out_kind = PrismCefPageEventKindRecorderAction;
            } else if ([kindLower isEqualToString:@"dom_mutation"]
                       || [kindLower isEqualToString:@"dommutation"]) {
                out_kind = PrismCefPageEventKindDomMutation;
            } else if ([kindLower isEqualToString:@"video_state"]
                       || [kindLower isEqualToString:@"videostate"]) {
                out_kind = PrismCefPageEventKindVideoState;
            } else {
                out_kind = PrismCefPageEventKindCustom;
            }
        }
        return true;
    }
}

} // namespace

// ============================================================================
// Native AppKit Host View (`PrismCefHostView : NSView`)
// ============================================================================

@interface PrismCefHostView ()
@property (nonatomic, copy, readwrite) NSString *targetId;
@property (nonatomic, assign, readwrite) PrismCefTargetKind targetKind;
@property (nonatomic, copy, readwrite) NSString *displayedURL;
@property (nonatomic, copy, readwrite) NSString *displayedTitle;
@property (nonatomic, assign, readwrite) uint64_t blockedRequestCount;
@property (nonatomic, assign, readwrite) PrismCefBackendKind backendKind;
@property (nonatomic, strong, nullable) NSTextField *statusLabel;
@property (nonatomic, weak, nullable) NSView *cefBrowserView;
@property (nonatomic, weak, nullable) NSWindow *chromeChildWindow;
@property (nonatomic, weak, nullable) NSWindow *observedParentWindow;
@property (nonatomic, weak, nullable) NSWindow *observedChromeChildWindow;
@property (nonatomic, assign) BOOL chromeChildWindowShown;
@property (nonatomic, copy, nullable) void (^onChromeChildVisibilityChanged)(BOOL visible, BOOL shouldActivate);
@property (nonatomic, copy, nullable) void (^onChromeChildDidBecomeKey)(void);
- (instancetype)initWithFrame:(NSRect)frameRect
                     targetId:(NSString *)targetId
                   targetKind:(PrismCefTargetKind)targetKind
                  backendKind:(PrismCefBackendKind)backendKind;
- (void)updateDisplayURL:(NSString *)url
                   title:(NSString *)title
            blockedCount:(uint64_t)blockedCount;
- (void)attachCefBrowserView:(nullable NSView *)cefView;
- (void)attachChromeChildWindow:(nullable NSWindow *)chromeWindow;
- (void)detachChromeChildWindow;
- (void)syncChromeChildWindowFrame;
- (void)syncEmbeddedChildViewFrames;
- (void)applyOpaqueSurfaceBackground;
@end

@implementation PrismCefHostView

- (instancetype)initWithFrame:(NSRect)frameRect
                     targetId:(NSString *)targetId
                   targetKind:(PrismCefTargetKind)targetKind
                  backendKind:(PrismCefBackendKind)backendKind {
    self = [super initWithFrame:frameRect];
    if (self != nil) {
        _targetId = [targetId copy];
        _targetKind = targetKind;
        _displayedURL = @"about:blank";
        _displayedTitle = @"New Tab";
        _blockedRequestCount = 0;
        _backendKind = backendKind;
        self.wantsLayer = YES;
        [self applyOpaqueSurfaceBackground];
        self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        if (backendKind == PrismCefBackendBridgeHostOnly) {
            NSTextField *label = [NSTextField wrappingLabelWithString:@""];
            label.editable = NO;
            label.selectable = YES;
            label.drawsBackground = NO;
            label.bezeled = NO;
            label.alignment = NSTextAlignmentCenter;
            label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
            label.textColor = [NSColor secondaryLabelColor];
            label.translatesAutoresizingMaskIntoConstraints = NO;
            [self addSubview:label];
            [NSLayoutConstraint activateConstraints:@[
                [label.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
                [label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
                [label.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor constant:-48.0],
            ]];
            _statusLabel = label;
            [self refreshStatusText];
        }
    }
    return self;
}

- (BOOL)isOpaque {
    return YES;
}

- (BOOL)allowsVibrancy {
    return NO;
}

- (BOOL)wantsUpdateLayer {
    return YES;
}

- (void)updateLayer {
    [self applyOpaqueSurfaceBackground];
}

- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self applyOpaqueSurfaceBackground];
    self.needsDisplay = YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self unregisterChromeChildWindowObserver];
    [self detachChromeChildWindow];
}

- (void)unregisterChromeChildWindowObserver {
    NSWindow *prev = self.observedChromeChildWindow;
    if (prev != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:self name:nil object:prev];
        self.observedChromeChildWindow = nil;
    }
}

- (void)registerChromeChildWindowObserverForWindow:(nullable NSWindow *)chromeWin {
    [self unregisterChromeChildWindowObserver];
    if (chromeWin == nil) {
        return;
    }
    self.observedChromeChildWindow = chromeWin;
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleChromeChildDidBecomeKey:)
                                                 name:NSWindowDidBecomeKeyNotification
                                               object:chromeWin];
}

- (void)handleChromeChildDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    if (self.onChromeChildDidBecomeKey != nil) {
        self.onChromeChildDidBecomeKey();
    }
}

- (void)unregisterParentWindowObservers {
    NSWindow *prev = self.observedParentWindow;
    if (prev != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:self name:nil object:prev];
        self.observedParentWindow = nil;
    }
}

- (void)registerParentWindowObserversForWindow:(nullable NSWindow *)parentWindow {
    [self unregisterParentWindowObservers];
    if (parentWindow == nil) {
        return;
    }
    self.observedParentWindow = parentWindow;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    NSArray<NSNotificationName> *names = @[
        NSWindowDidResizeNotification,
        NSWindowDidMoveNotification,
        NSWindowDidBecomeKeyNotification,
        NSWindowDidChangeOcclusionStateNotification,
        NSWindowDidMiniaturizeNotification,
        NSWindowDidDeminiaturizeNotification,
        NSWindowWillCloseNotification,
        NSWindowDidEnterFullScreenNotification,
        NSWindowDidExitFullScreenNotification,
    ];
    for (NSNotificationName name in names) {
        [nc addObserver:self
               selector:@selector(handleParentWindowGeometryNotification:)
                   name:name
                 object:parentWindow];
    }
}

- (void)handleParentWindowGeometryNotification:(NSNotification *)notification {
    if ([notification.name isEqualToString:NSWindowWillCloseNotification]) {
        [self detachChromeChildWindow];
        return;
    }
    // Only allow activation when the parent host window itself explicitly became key;
    // passive geometry/occlusion notifications (e.g. an OAuth popup or Autofill dropdown
    // opening/closing above the parent window) MUST NEVER steal activation or corrupt
    // Chromium's `BrowserList::GetLastActive()`.
    const BOOL allowActivation = [notification.name isEqualToString:NSWindowDidBecomeKeyNotification];
    [self syncChromeChildWindowFrameAllowingActivation:allowActivation];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self applyOpaqueSurfaceBackground];
    [self registerParentWindowObserversForWindow:self.window];
    [self syncChromeChildWindowFrameAllowingActivation:NO];
    self.needsDisplay = YES;
}

- (void)viewDidMoveToSuperview {
    [super viewDidMoveToSuperview];
    [self syncChromeChildWindowFrameAllowingActivation:NO];
}

- (void)viewDidHide {
    [super viewDidHide];
    [self syncChromeChildWindowFrameAllowingActivation:NO];
}

- (void)viewDidUnhide {
    [super viewDidUnhide];
    [self syncChromeChildWindowFrameAllowingActivation:YES];
}

- (void)setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    [self syncChromeChildWindowFrameAllowingActivation:!hidden];
}

- (void)applyOpaqueSurfaceBackground {
    CALayer *backingLayer = self.layer;
    if (backingLayer == nil) {
        return;
    }
    NSAppearance *appearance = self.effectiveAppearance ?: NSApp.effectiveAppearance;
    NSAppearanceName matchedAppearance = [appearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua,
        NSAppearanceNameAqua,
    ]];
    const BOOL isDark = [matchedAppearance isEqualToString:NSAppearanceNameDarkAqua];
    NSColor *surfaceColor = isDark
        ? [NSColor colorWithSRGBRed:(0x20 / 255.0)
                              green:(0x21 / 255.0)
                               blue:(0x24 / 255.0)
                              alpha:1.0]
        : [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:1.0];
    backingLayer.opaque = YES;
    backingLayer.backgroundColor = surfaceColor.CGColor;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (void)layout {
    [super layout];
    [self syncEmbeddedChildViewFrames];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self syncEmbeddedChildViewFrames];
}

- (void)setFrameOrigin:(NSPoint)newOrigin {
    [super setFrameOrigin:newOrigin];
    [self syncChromeChildWindowFrame];
}

- (void)attachCefBrowserView:(nullable NSView *)cefView {
    self.cefBrowserView = cefView;
    [self syncEmbeddedChildViewFrames];
}

- (BOOL)parentWindowHasVisibleFloatingOverlay:(NSWindow *)parentWin
                                    excluding:(nullable NSWindow *)chromeWin {
    if (parentWin == nil) {
        return NO;
    }
    for (NSWindow *child in parentWin.childWindows) {
        if (child == chromeWin || !child.isVisible) {
            continue;
        }
        if (child.level > parentWin.level || [child isKindOfClass:[NSPanel class]]) {
            return YES;
        }
    }
    return NO;
}

- (void)attachChromeChildWindow:(nullable NSWindow *)chromeWindow {
    if (self.chromeChildWindow != nil && self.chromeChildWindow != chromeWindow) {
        [self detachChromeChildWindow];
    }
    self.chromeChildWindow = chromeWindow;
    [self registerChromeChildWindowObserverForWindow:chromeWindow];
    if (chromeWindow != nil) {
        chromeWindow.hasShadow = NO;
        chromeWindow.opaque = YES;
        chromeWindow.releasedWhenClosed = NO;
        if (self.window != nil) {
            chromeWindow.level = self.window.level;
        }
        chromeWindow.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace
            | NSWindowCollectionBehaviorFullScreenAuxiliary;
    }
    [self registerParentWindowObserversForWindow:self.window];
    [self syncChromeChildWindowFrameAllowingActivation:YES];
}

- (void)detachChromeChildWindow {
    const BOOL wasShown = self.chromeChildWindowShown;
    self.chromeChildWindowShown = NO;
    [self unregisterChromeChildWindowObserver];
    NSWindow *chromeWin = self.chromeChildWindow;
    if (chromeWin == nil) {
        return;
    }
    NSWindow *parentWin = chromeWin.parentWindow;
    if (parentWin != nil) {
        [parentWin removeChildWindow:chromeWin];
    }
    [chromeWin orderOut:nil];
    if (wasShown && self.onChromeChildVisibilityChanged != nil) {
        self.onChromeChildVisibilityChanged(NO, NO);
    }
}

- (void)syncChromeChildWindowFrame {
    [self syncChromeChildWindowFrameAllowingActivation:NO];
}

- (void)syncChromeChildWindowFrameAllowingActivation:(BOOL)allowActivation {
    if (self.backendKind != PrismCefBackendLiveCef) {
        return;
    }
    NSWindow *chromeWin = self.chromeChildWindow;
    if (chromeWin == nil) {
        return;
    }
    NSWindow *parentWin = self.window;
    const NSRect bounds = self.bounds;
    const BOOL shouldShow = (parentWin != nil
        && parentWin.isVisible
        && !parentWin.isMiniaturized
        && !self.isHiddenOrHasHiddenAncestor
        && bounds.size.width > 1.0
        && bounds.size.height > 1.0);

    if (!shouldShow) {
        const BOOL wasShown = self.chromeChildWindowShown;
        self.chromeChildWindowShown = NO;
        if (chromeWin.parentWindow != nil) {
            [chromeWin.parentWindow removeChildWindow:chromeWin];
        }
        if (chromeWin.isVisible) {
            [chromeWin orderOut:nil];
        }
        if (wasShown && self.onChromeChildVisibilityChanged != nil) {
            self.onChromeChildVisibilityChanged(NO, NO);
        }
        return;
    }

    const NSRect rectInWindow = [self convertRect:bounds toView:nil];
    const NSRect screenRect = [parentWin convertRectToScreen:rectInWindow];
    if (screenRect.size.width <= 1.0 || screenRect.size.height <= 1.0) {
        return;
    }
    if (chromeWin.level != parentWin.level) {
        chromeWin.level = parentWin.level;
    }
    if (!NSEqualRects(chromeWin.frame, screenRect)) {
        [chromeWin setFrame:screenRect display:YES];
    }
    const BOOL hasFloatingOverlay =
        [self parentWindowHasVisibleFloatingOverlay:parentWin excluding:chromeWin];
    if (chromeWin.parentWindow != parentWin) {
        if (chromeWin.parentWindow != nil) {
            [chromeWin.parentWindow removeChildWindow:chromeWin];
        }
        [parentWin addChildWindow:chromeWin ordered:NSWindowAbove];
    } else if (!chromeWin.isVisible) {
        [parentWin addChildWindow:chromeWin ordered:NSWindowAbove];
    }
    if (chromeWin.level != parentWin.level) {
        chromeWin.level = parentWin.level;
    }

    const BOOL becameVisible = !self.chromeChildWindowShown;
    self.chromeChildWindowShown = YES;

    // Strict activation guard: NEVER rely on `parentWin.isMainWindow` when `NSApp.keyWindow`
    // is `nil` or belongs to another window (such as an OAuth popup `managed-oauth-popup`,
    // Autofill dropdown, or floating panel). Otherwise a background tab can silently steal
    // Chromium's `BrowserList::GetLastActive()`, breaking Bitwarden's `chrome.tabs.query`
    // and dismissing active dropdowns.
    NSWindow *keyWin = NSApp.keyWindow;
    const BOOL parentOrChildIsKey = (keyWin == parentWin || keyWin == chromeWin);
    const BOOL nativeTextFieldHasFocus =
        (keyWin == parentWin && [parentWin.firstResponder isKindOfClass:[NSTextView class]]);
    NSEvent *currentEvent = [NSApp currentEvent];
    const BOOL clickingParentNativeChrome =
        (currentEvent != nil
         && (currentEvent.type == NSEventTypeLeftMouseDown
             || currentEvent.type == NSEventTypeLeftMouseUp
             || currentEvent.type == NSEventTypeRightMouseDown)
         && currentEvent.window == parentWin);
    const BOOL shouldActivate =
        allowActivation
        && parentOrChildIsKey
        && !hasFloatingOverlay
        && !nativeTextFieldHasFocus
        && !clickingParentNativeChrome;
    if ((becameVisible || shouldActivate) && self.onChromeChildVisibilityChanged != nil) {
        self.onChromeChildVisibilityChanged(YES, shouldActivate);
    }
}

- (void)syncEmbeddedChildViewFrames {
    if (self.backendKind != PrismCefBackendLiveCef) {
        return;
    }
    if (self.chromeChildWindow != nil) {
        [self syncChromeChildWindowFrame];
    }
    const NSRect targetBounds = self.bounds;
    if (targetBounds.size.width <= 0.0 || targetBounds.size.height <= 0.0) {
        return;
    }

    NSView *trackedCefView = self.cefBrowserView;
    if (trackedCefView != nil && trackedCefView.superview == self) {
        trackedCefView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        if (!NSEqualRects(trackedCefView.frame, targetBounds)) {
            trackedCefView.frame = targetBounds;
        }
    }

    for (NSView *subview in self.subviews) {
        if (subview == self.statusLabel) {
            continue;
        }
        subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        if (!NSEqualRects(subview.frame, targetBounds)) {
            subview.frame = targetBounds;
        }
    }
}

- (void)updateDisplayURL:(NSString *)url
                   title:(NSString *)title
            blockedCount:(uint64_t)blockedCount {
    self.displayedURL = url;
    self.displayedTitle = title;
    self.blockedRequestCount = blockedCount;
    [self refreshStatusText];
}

- (void)refreshStatusText {
    if (self.statusLabel == nil) {
        return;
    }
    NSString *kindLabel = (self.targetKind == PrismCefTargetSidePanel) ? @"SidePanel" : @"MainTab";
    self.statusLabel.stringValue = [NSString stringWithFormat:
        @"Prism Native CefBridge Host (%@ · %@)\n%@\nBlocked requests: %llu\n"
        @"[BridgeHostOnly — install prebuilt CEF via macos/scripts/download-cef.sh for live Chromium rendering]",
        kindLabel,
        self.displayedTitle,
        self.displayedURL,
        self.blockedRequestCount
    ];
}

@end

/// Tracks and synchronizes a frameless, borderless Chromium DevTools `NSWindow` as a child window
/// flush inside `DevToolsPanelController.devToolsHostContainerView`, automatically following
/// divider drags, window resizes/moves, and dock-mode reparenting (`.right` / `.bottom` / `.undocked`).
@interface PrismEmbeddedDevToolsWindowTracker : NSObject
@property (nonatomic, weak, nullable) NSView *containerView;
@property (nonatomic, weak, nullable) NSWindow *devtoolsWindow;
@property (nonatomic, weak, nullable) NSWindow *observedParentWindow;
@property (nonatomic, strong, nullable) NSHashTable<NSView *> *observedAncestorViews;
@property (nonatomic, assign) BOOL devtoolsWindowShown;
@property (nonatomic, copy, nullable) void (^onVisibilityChanged)(BOOL visible);
- (void)attachDevToolsWindow:(NSWindow *)dtWindow toContainerView:(NSView *)containerView;
- (void)rebindToContainerView:(NSView *)newContainerView;
- (void)syncFrame;
- (void)detach;
@end

@implementation PrismEmbeddedDevToolsWindowTracker

- (void)dealloc {
    [self detach];
}

- (void)unregisterParentWindowObservers {
    NSWindow *prev = self.observedParentWindow;
    if (prev != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:self name:nil object:prev];
        self.observedParentWindow = nil;
    }
}

- (void)registerParentWindowObserversForWindow:(nullable NSWindow *)parentWindow {
    if (self.observedParentWindow == parentWindow) {
        return;
    }
    [self unregisterParentWindowObservers];
    if (parentWindow == nil) {
        return;
    }
    self.observedParentWindow = parentWindow;
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    NSArray<NSNotificationName> *names = @[
        NSWindowDidResizeNotification,
        NSWindowDidMoveNotification,
        NSWindowDidChangeOcclusionStateNotification,
        NSWindowDidMiniaturizeNotification,
        NSWindowDidDeminiaturizeNotification,
        NSWindowWillCloseNotification,
        NSWindowDidEnterFullScreenNotification,
        NSWindowDidExitFullScreenNotification,
    ];
    for (NSNotificationName name in names) {
        [nc addObserver:self
               selector:@selector(handleObservedGeometryNotification:)
                   name:name
                 object:parentWindow];
    }
}

- (void)unregisterContainerObservers {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (self.observedAncestorViews != nil) {
        for (NSView *view in self.observedAncestorViews) {
            [nc removeObserver:self name:NSViewFrameDidChangeNotification object:view];
            [nc removeObserver:self name:NSViewBoundsDidChangeNotification object:view];
        }
        [self.observedAncestorViews removeAllObjects];
    }
    NSView *prev = self.containerView;
    if (prev != nil) {
        [nc removeObserver:self name:nil object:prev];
    }
}

- (void)registerContainerObserversForView:(nullable NSView *)containerView {
    [self unregisterContainerObservers];
    self.containerView = containerView;
    if (containerView == nil) {
        return;
    }
    NSHashTable<NSView *> *ancestors = [NSHashTable weakObjectsHashTable];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    // Observe the container AND every ancestor up to `window.contentView` so Side Panel
    // toggles, Device Toolbar reveals, or split divider drags that move an ancestor's origin
    // without changing `containerView.bounds.size` immediately resynchronize the child window.
    for (NSView *cursor = containerView; cursor != nil; cursor = cursor.superview) {
        cursor.postsFrameChangedNotifications = YES;
        cursor.postsBoundsChangedNotifications = YES;
        [nc addObserver:self
               selector:@selector(handleObservedGeometryNotification:)
                   name:NSViewFrameDidChangeNotification
                 object:cursor];
        [nc addObserver:self
               selector:@selector(handleObservedGeometryNotification:)
                   name:NSViewBoundsDidChangeNotification
                 object:cursor];
        [ancestors addObject:cursor];
    }
    self.observedAncestorViews = ancestors;
}

- (void)handleObservedGeometryNotification:(NSNotification *)notification {
    if ([notification.name isEqualToString:NSWindowWillCloseNotification]) {
        [self detach];
        return;
    }
    [self syncFrame];
}

- (void)attachDevToolsWindow:(NSWindow *)dtWindow toContainerView:(NSView *)containerView {
    if (dtWindow == nil || containerView == nil) {
        return;
    }
    dtWindow.identifier = @"com.projectprism.cef.managed-devtools";
    dtWindow.hasShadow = NO;
    dtWindow.opaque = YES;
    dtWindow.releasedWhenClosed = NO;
    dtWindow.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace
        | NSWindowCollectionBehaviorFullScreenAuxiliary;

    self.devtoolsWindow = dtWindow;
    [self registerContainerObserversForView:containerView];
    [self registerParentWindowObserversForWindow:containerView.window];
    [self syncFrame];
}

- (void)rebindToContainerView:(NSView *)newContainerView {
    if (newContainerView == nil) {
        return;
    }
    // Always re-walk the ancestor chain in case `.right`/`.bottom`/`.undocked` reparented
    // `panelContentView` under a different superview or standalone `NSWindow`.
    [self registerContainerObserversForView:newContainerView];
    [self registerParentWindowObserversForWindow:newContainerView.window];
    [self syncFrame];
}

- (void)syncFrame {
    NSView *container = self.containerView;
    NSWindow *dtWin = self.devtoolsWindow;
    if (container == nil || dtWin == nil) {
        return;
    }
    NSWindow *parentWin = container.window;
    if (self.observedParentWindow != parentWin) {
        [self registerContainerObserversForView:container];
        [self registerParentWindowObserversForWindow:parentWin];
    }

    const NSRect bounds = container.bounds;
    const BOOL shouldShow = (parentWin != nil
        && parentWin.isVisible
        && !parentWin.isMiniaturized
        && !container.isHiddenOrHasHiddenAncestor
        && bounds.size.width > 1.0
        && bounds.size.height > 1.0);

    if (!shouldShow) {
        const BOOL wasShown = self.devtoolsWindowShown;
        self.devtoolsWindowShown = NO;
        if (dtWin.parentWindow != nil) {
            [dtWin.parentWindow removeChildWindow:dtWin];
        }
        if (dtWin.isVisible) {
            [dtWin orderOut:nil];
        }
        if (wasShown && self.onVisibilityChanged != nil) {
            self.onVisibilityChanged(NO);
        }
        return;
    }

    const NSRect rectInWindow = [container convertRect:bounds toView:nil];
    const NSRect screenRect = [parentWin convertRectToScreen:rectInWindow];
    if (screenRect.size.width <= 1.0 || screenRect.size.height <= 1.0) {
        return;
    }

    if (!NSEqualRects(dtWin.frame, screenRect)) {
        [dtWin setFrame:screenRect display:YES];
    }
    if (dtWin.parentWindow != parentWin) {
        if (dtWin.parentWindow != nil) {
            [dtWin.parentWindow removeChildWindow:dtWin];
        }
        [parentWin addChildWindow:dtWin ordered:NSWindowAbove];
    } else if (!dtWin.isVisible) {
        [parentWin addChildWindow:dtWin ordered:NSWindowAbove];
    }

    const BOOL becameVisible = !self.devtoolsWindowShown;
    self.devtoolsWindowShown = YES;
    if (becameVisible && self.onVisibilityChanged != nil) {
        self.onVisibilityChanged(YES);
        // Re-assert exact container geometry & child-window attachment in case
        // Chromium `CefWindow::Show()` nudged the native frame or window ordering.
        if (!NSEqualRects(dtWin.frame, screenRect)) {
            [dtWin setFrame:screenRect display:YES];
        }
        if (dtWin.parentWindow != parentWin) {
            if (dtWin.parentWindow != nil) {
                [dtWin.parentWindow removeChildWindow:dtWin];
            }
            [parentWin addChildWindow:dtWin ordered:NSWindowAbove];
        }
    }
}

- (void)detach {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.observedAncestorViews removeAllObjects];
    self.observedAncestorViews = nil;
    self.observedParentWindow = nil;
    self.containerView = nil;
    self.devtoolsWindowShown = NO;
    self.onVisibilityChanged = nil;

    NSWindow *dtWin = self.devtoolsWindow;
    self.devtoolsWindow = nil;
    if (dtWin != nil) {
        if (dtWin.parentWindow != nil) {
            [dtWin.parentWindow removeChildWindow:dtWin];
        }
        [dtWin orderOut:nil];
    }
}

@end

// ============================================================================
// Live CEF Forward Declarations (`#if PRISM_HAS_CEF`)
// ============================================================================

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
namespace prism_cef_live {
class PrismCefClient;
class PrismCefApp;
} // namespace prism_cef_live
#endif

// ============================================================================
// Thread-Safe Ref-Counted Host State (`PrismCefHostState`) & Public Handle
// ============================================================================

struct PrismCefHostState : public std::enable_shared_from_this<PrismCefHostState> {
    PrismCefTargetKind target_kind;
    std::string target_id;
    double initial_width;
    double initial_height;
    bool is_incognito{false};

    std::atomic<bool> torn_down{false};
    std::atomic<bool> counted_active{true};

    // Back-pointer to the public handle; cleared under `load_end_dispatch_mutex` and
    // `display_dispatch_mutex` before `delete handle` so concurrent CEF callbacks never
    // observe a dangling `PrismCefHostHandle *`.
    std::atomic<PrismCefHost *> public_handle{nullptr};
    std::mutex load_end_dispatch_mutex;
    std::mutex display_dispatch_mutex;
    std::mutex page_event_dispatch_mutex;
    std::mutex context_menu_dispatch_mutex;

    // Active callback slots protected by `state_mutex` (single recyclable `shared_ptr` per slot).
    // Readers copy a local `std::shared_ptr<const ...Slot>` under `state_mutex` and invoke the
    // callback outside `state_mutex` (zero UAF even across concurrent re-registration or teardown).
    // Writers and teardown swap the slot under `state_mutex` and destroy the retired `shared_ptr`
    // outside the lock so old slots are immediately reclaimed instead of growing unboundedly.
    std::shared_ptr<const InterceptorSlot> active_interceptor_slot;
    std::shared_ptr<const LoadEndSlot> active_load_end_slot;
    std::shared_ptr<const DisplayCallbacksSlot> active_display_callbacks_slot;
    std::shared_ptr<const CdpResponseSlot> active_cdp_response_slot;
    std::shared_ptr<const CdpTransportSlot> active_cdp_transport_slot;
    std::shared_ptr<const PageEventSlot> active_page_event_slot;
    std::shared_ptr<const ContextMenuSlot> active_context_menu_slot;

    // Lock-free embedded DevTools status flag.
    std::atomic<bool> embedded_devtools_open{false};

    // Monotonic navigation generation & activity flag for Chrome-runtime cold-start watchdog.
    std::atomic<uint64_t> navigation_generation{0};
    std::atomic<bool> navigation_received_activity{false};

    // Lock-free atomic network telemetry counters.
    std::atomic<uint64_t> total_requests{0};
    std::atomic<uint64_t> blocked_requests{0};
    std::atomic<uint64_t> redirected_requests{0};

    // Monotonic CDP message ID generator.
    std::atomic<int32_t> next_cdp_message_id{1};

    // Protected mutable host state (navigation, display, zoom, find, injections, hibernation snapshot).
    mutable std::mutex state_mutex;
    std::vector<std::string> history;
    int64_t history_index{-1};
    std::string current_url{"about:blank"};
    std::string current_title{"New Tab"};
    std::string current_favicon_url;
    bool is_loading{false};
    bool live_can_go_back{false};
    bool live_can_go_forward{false};
    bool has_live_browser{false};
    double zoom_level{0.0};
    bool audio_muted{false};
    std::string last_find_query;
    bool find_active{false};
    double scroll_x{0.0};
    double scroll_y{0.0};
    std::string non_sensitive_form_json{"{}"};

    uint64_t cosmetic_injection_count{0};
    uint64_t scriptlet_injection_count{0};
    bool youtube_live_guard_active{false};
    std::string last_cosmetic_css;
    std::string last_scriptlet_js;

    // Extension / user-script immediate injection telemetry (strictly separate from Shields).
    uint64_t user_script_injection_count{0};
    uint64_t user_css_injection_count{0};
    std::string last_user_script_js;
    std::string last_user_script_origin;
    std::string last_user_css;

    // Live Debug ring buffers & Page Remodeling state (strictly isolated from Shields & Extensions).
    std::deque<ConsoleLogEntryOwned> console_logs;
    std::deque<FailedNetworkRequestOwned> failed_network_requests;
    bool remodel_active{false};
    uint64_t remodel_apply_count{0};
    std::string last_remodel_css;
    std::string last_remodel_script;

    // Native AppKit NSView container (materialized only on the main thread).
    PrismCefHostView * __strong host_view{nil};
    __weak NSView *embedded_devtools_container_view{nil};
    PrismEmbeddedDevToolsWindowTracker * __strong embedded_devtools_window_tracker{nil};
    int32_t embedded_devtools_width{0};
    int32_t embedded_devtools_height{0};
    int32_t embedded_devtools_inspect_x{-1};
    int32_t embedded_devtools_inspect_y{-1};

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<prism_cef_live::PrismCefClient> cef_client;
    CefRefPtr<CefBrowser> cef_browser;
    CefRefPtr<CefBrowserView> cef_browser_view;
    CefRefPtr<CefWindow> cef_window;
    CefRefPtr<CefRegistration> devtools_registration;
    CefRefPtr<CefBrowser> embedded_devtools_browser;
    CefRefPtr<CefClient> embedded_devtools_client;
    CefRefPtr<CefWindow> embedded_devtools_cef_window;
    bool live_browser_create_requested{false};
    bool uses_chrome_runtime{false};
    bool is_extension_popup_host{false};
    std::string created_initial_url;
    std::string pending_live_url;
    bool pending_live_reload{false};
#endif

    PrismCefHostState(
        PrismCefTargetKind kind,
        std::string id,
        double width,
        double height,
        bool incognito = false
    );
    ~PrismCefHostState();

    void release_active_count_once() noexcept {
        bool expected = true;
        if (counted_active.compare_exchange_strong(expected, false, std::memory_order_acq_rel)) {
            g_active_host_count.fetch_sub(1, std::memory_order_relaxed);
        }
    }

    /// Materializes `PrismCefHostView` ONLY on the AppKit main thread.
    /// Returns the existing view if already created, or `nil` when invoked off-main before creation.
    PrismCefHostView * _Nullable ensure_view_main_thread_locked() {
        if (torn_down.load(std::memory_order_acquire)) {
            return nil;
        }
        if (host_view != nil) {
            return host_view;
        }
        if (![NSThread isMainThread]) {
            return nil;
        }
        NSString *tid = [NSString stringWithUTF8String:target_id.c_str()] ?: @"";
        NSRect frame = NSMakeRect(0.0, 0.0, initial_width, initial_height);
        host_view = [[PrismCefHostView alloc] initWithFrame:frame
                                                   targetId:tid
                                                 targetKind:target_kind
                                                backendKind:prism_cef_runtime_backend_kind()];
        NSString *nsUrl = [NSString stringWithUTF8String:current_url.c_str()] ?: @"about:blank";
        NSString *nsTitle = [NSString stringWithUTF8String:current_title.c_str()] ?: @"New Tab";
        [host_view updateDisplayURL:nsUrl
                              title:nsTitle
                       blockedCount:blocked_requests.load(std::memory_order_relaxed)];
        return host_view;
    }

    void sync_view_display_if_on_main_thread(const std::string &url, const std::string &title) {
        if (![NSThread isMainThread]) {
            return;
        }
        PrismCefHostView *view = host_view;
        if (view == nil) {
            return;
        }
        NSString *nsUrl = [NSString stringWithUTF8String:url.c_str()] ?: @"";
        NSString *nsTitle = [NSString stringWithUTF8String:title.c_str()] ?: @"";
        [view updateDisplayURL:nsUrl
                         title:nsTitle
                  blockedCount:blocked_requests.load(std::memory_order_relaxed)];
    }

    bool local_can_go_back_locked() const noexcept {
        return history_index > 0;
    }

    bool local_can_go_forward_locked() const noexcept {
        return history_index >= 0
            && static_cast<size_t>(history_index + 1) < history.size();
    }
};

/// Opaque C handle owning a `std::shared_ptr<PrismCefHostState>`.
/// Background CEF threads hold `std::weak_ptr<PrismCefHostState>` so `prism_cef_host_destroy`
/// can never trigger a Use-After-Free or data race while a CEF IO/UI callback is in flight.
struct PrismCefHost {
    std::shared_ptr<PrismCefHostState> state;
};

namespace {

std::mutex g_live_host_states_mutex;
std::vector<std::weak_ptr<PrismCefHostState>> g_live_host_states;

void register_live_host_state(const std::shared_ptr<PrismCefHostState> &state) {
    if (!state) {
        return;
    }
    std::lock_guard<std::mutex> lock(g_live_host_states_mutex);
    g_live_host_states.erase(
        std::remove_if(
            g_live_host_states.begin(),
            g_live_host_states.end(),
            [](const std::weak_ptr<PrismCefHostState> &weak_item) {
                return weak_item.expired();
            }
        ),
        g_live_host_states.end()
    );
    g_live_host_states.push_back(state);
}

struct PendingContextMenuEntry {
    const PrismCefHostState *owner_state{nullptr};
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefRunContextMenuCallback> cef_callback;
#endif
};

std::mutex g_context_menu_mutex;
std::atomic<uint64_t> g_next_context_menu_token{1};
std::unordered_map<uint64_t, PendingContextMenuEntry> g_pending_context_menus;

void cancel_pending_context_menus_for_state(const PrismCefHostState *owner_state) {
    if (owner_state == nullptr) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    std::vector<CefRefPtr<CefRunContextMenuCallback>> to_cancel;
#endif
    {
        std::lock_guard<std::mutex> lock(g_context_menu_mutex);
        for (auto it = g_pending_context_menus.begin(); it != g_pending_context_menus.end();) {
            if (it->second.owner_state == owner_state) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
                if (it->second.cef_callback != nullptr) {
                    to_cancel.push_back(it->second.cef_callback);
                }
#endif
                it = g_pending_context_menus.erase(it);
            } else {
                ++it;
            }
        }
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!to_cancel.empty() && !g_shutting_down.load(std::memory_order_acquire)) {
        if (CefCurrentlyOn(TID_UI)) {
            for (const auto &cb : to_cancel) {
                cb->Cancel();
            }
        } else {
            class CancelContextMenuBatchTask final : public CefTask {
            public:
                explicit CancelContextMenuBatchTask(
                    std::vector<CefRefPtr<CefRunContextMenuCallback>> items
                ) : items_(std::move(items)) {}

                void Execute() override {
                    if (g_shutting_down.load(std::memory_order_acquire)) {
                        return;
                    }
                    for (const auto &cb : items_) {
                        if (cb != nullptr) {
                            cb->Cancel();
                        }
                    }
                }

            private:
                std::vector<CefRefPtr<CefRunContextMenuCallback>> items_;
                IMPLEMENT_REFCOUNTING(CancelContextMenuBatchTask);
            };
            CefPostTask(TID_UI, new CancelContextMenuBatchTask(std::move(to_cancel)));
        }
    }
#endif
}

void clear_all_pending_context_menus() {
    std::lock_guard<std::mutex> lock(g_context_menu_mutex);
    g_pending_context_menus.clear();
}

/// Hot-path evaluation operating directly on `PrismCefHostState`.
/// Copies the active `shared_ptr` slot under `state_mutex`, then invokes the callback lock-free.
PrismNetworkInterceptDecision evaluate_resource_request_state(
    PrismCefHostState *state,
    const char *request_url,
    const char *source_url,
    const char *resource_type
) {
    PrismNetworkInterceptDecision decision;
    decision.block = false;
    decision.redirect_url[0] = '\0';
    decision.matched_rule[0] = '\0';

    if (state == nullptr || request_url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return decision;
    }

    // Never block internal Chrome extension (e.g. Bitwarden dynamic-URL overlay/fido2 scripts)
    // or DevTools frontend resources through Prism Shields adblock rules.
    if (url_is_extension_or_devtools_scheme(request_url)) {
        return decision;
    }

    state->total_requests.fetch_add(1, std::memory_order_relaxed);

    std::shared_ptr<const InterceptorSlot> slot;
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return decision;
        }
        slot = state->active_interceptor_slot;
    }
    if (!slot || slot->callback == nullptr) {
        return decision;
    }

    const char *effective_source = (source_url != nullptr) ? source_url : "";
    const char *effective_type = (resource_type != nullptr) ? resource_type : "other";
    decision = slot->callback(request_url, effective_source, effective_type, slot->context);

    // Guarantee NUL-termination regardless of callback behavior.
    decision.redirect_url[sizeof(decision.redirect_url) - 1] = '\0';
    decision.matched_rule[sizeof(decision.matched_rule) - 1] = '\0';

    if (decision.block) {
        state->blocked_requests.fetch_add(1, std::memory_order_relaxed);
    } else if (decision.redirect_url[0] != '\0') {
        state->redirected_requests.fetch_add(1, std::memory_order_relaxed);
    }

    return decision;
}

bool deliver_cdp_response_state(
    PrismCefHostState *state,
    const char *method,
    int32_t message_id,
    bool ok,
    const char *payload_json,
    const char *error_message
) {
    if (state == nullptr || method == nullptr) {
        return false;
    }
    std::shared_ptr<const CdpResponseSlot> slot;
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        slot = state->active_cdp_response_slot;
    }
    if (!slot || slot->callback == nullptr) {
        return false;
    }
    PrismCefCdpResponse response;
    response.ok = ok;
    response.message_id = message_id;
    response.payload_json = payload_json;
    response.error_message = error_message;
    slot->callback(state->target_kind, method, response, slot->context);
    return true;
}

bool inject_user_script_state(
    PrismCefHostState *state,
    const char *script_utf8,
    const char *origin_url
) {
    if (state == nullptr || script_utf8 == nullptr || script_utf8[0] == '\0'
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    const std::string js_copy(script_utf8);
    const std::string origin_copy =
        (origin_url != nullptr && origin_url[0] != '\0')
            ? std::string(origin_url)
            : std::string("prism://user-script.js");

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->last_user_script_js = js_copy;
        state->last_user_script_origin = origin_copy;
        state->user_script_injection_count += 1;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state->cef_browser;
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr) {
        if (CefRefPtr<CefFrame> main_frame = live_browser->GetMainFrame(); main_frame != nullptr) {
            main_frame->ExecuteJavaScript(js_copy, origin_copy, 1);
        }
    }
#endif
    return true;
}

bool inject_user_css_state(
    PrismCefHostState *state,
    const char *css_utf8,
    const char *optional_extension_id
) {
    if (state == nullptr || css_utf8 == nullptr || css_utf8[0] == '\0'
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    const std::string css_copy(css_utf8);
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->last_user_css = css_copy;
        state->user_css_injection_count += 1;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state->cef_browser;
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr) {
        if (CefRefPtr<CefFrame> main_frame = live_browser->GetMainFrame(); main_frame != nullptr) {
            const std::string escaped_css = js_escape_string_literal(css_copy);
            std::string css_injector;
            if (optional_extension_id != nullptr && optional_extension_id[0] != '\0') {
                const std::string escaped_id = js_escape_string_literal(std::string(optional_extension_id));
                css_injector =
                    "(function(){var sel='style[data-prism-ext-css=\"" + escaped_id + "\"]';"
                    "var s=document.querySelector(sel);"
                    "if(!s){s=document.createElement('style');s.setAttribute('data-prism-ext-css','" + escaped_id + "');"
                    "(document.head||document.documentElement).appendChild(s);}"
                    "s.textContent=\"" + escaped_css + "\";})();";
            } else {
                css_injector =
                    "(function(){var s=document.createElement('style');"
                    "s.setAttribute('data-prism-user-css','1');"
                    "(document.head||document.documentElement).appendChild(s);"
                    "s.textContent=\"" + escaped_css + "\";})();";
            }
            main_frame->ExecuteJavaScript(css_injector, "prism://user-css.js", 1);
        }
    }
#else
    (void)optional_extension_id;
#endif
    return true;
}

size_t apply_extension_content_scripts_state(
    PrismCefHostState *state,
    const char *page_url,
    PrismCefContentScriptRunAt run_at
) {
    if (state == nullptr || page_url == nullptr || page_url[0] == '\0'
        || state->torn_down.load(std::memory_order_acquire)) {
        return 0;
    }
    bool is_chrome_runtime = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    {
        std::lock_guard<std::mutex> state_lock(state->state_mutex);
        is_chrome_runtime = state->uses_chrome_runtime;
    }
#endif
    const std::string url_str(page_url);
    std::vector<ExtensionContentScriptRuleOwned> matched_rules;
    {
        std::lock_guard<std::mutex> lock(g_content_scripts_mutex);
        for (const auto &rule : g_extension_content_scripts) {
            if (!rule.enabled || rule.run_at != run_at) {
                continue;
            }
            // On CEF_RUNTIME_STYLE_CHROME tabs, extensions loaded natively via `--load-extension`
            // already execute their real MV3 content scripts in Chromium's isolated extension
            // world with genuine `chrome.runtime` / `chrome.storage` / `chrome.tabs` IPC.
            // Skipping the Alloy main-world shim avoids duplicate UI and broken stub IPC.
            if (is_chrome_runtime && is_extension_id_loaded_in_cef_runtime(rule.extension_id)) {
                continue;
            }
            bool matched = false;
            for (const std::string &pat : rule.matches) {
                if (extension_url_matches_pattern_str(url_str, pat)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) {
                continue;
            }
            bool excluded = false;
            for (const std::string &excl : rule.exclude_matches) {
                if (extension_url_matches_pattern_str(url_str, excl)) {
                    excluded = true;
                    break;
                }
            }
            if (!excluded) {
                matched_rules.push_back(rule);
            }
        }
    }

    size_t applied_count = 0;
    for (const auto &rule : matched_rules) {
        if (state->torn_down.load(std::memory_order_acquire)) {
            break;
        }
        bool injected_any = false;
        if (!rule.css_utf8.empty()) {
            if (inject_user_css_state(state, rule.css_utf8.c_str(), rule.extension_id.c_str())) {
                injected_any = true;
            }
        }
        if (!rule.js_utf8.empty()) {
            const std::string wrapped = wrap_extension_content_script_js(
                rule.extension_id,
                rule.extension_name,
                rule.extension_version,
                rule.js_utf8
            );
            const std::string origin =
                "chrome-extension://" + rule.extension_id + "/content_script.js";
            if (inject_user_script_state(state, wrapped.c_str(), origin.c_str())) {
                injected_any = true;
            }
        }
        if (injected_any) {
            ++applied_count;
        }
    }
    return applied_count;
}

std::string get_cws_installed_extensions_json_snapshot() {
    std::lock_guard<std::mutex> lock(g_cws_installed_extensions_mutex);
    return g_cws_installed_extensions_json.empty() ? std::string("{}") : g_cws_installed_extensions_json;
}

bool inject_cws_install_button_interceptor_state(
    PrismCefHostState *state,
    const std::string &fallback_ext_id
) {
    if (state == nullptr || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    const std::string esc_fallback = js_escape_string_literal(fallback_ext_id);
    const std::string esc_installed_json =
        js_escape_string_literal(get_cws_installed_extensions_json_snapshot());
    const std::string script =
        "(function(){\n"
        "  window.__prismCwsFallbackExtId=\"" + esc_fallback + "\";\n"
        "  try{window.__prismInstalledExtensions=JSON.parse(\"" + esc_installed_json + "\");}catch(_e){window.__prismInstalledExtensions={};}\n"
        "  var extractId=function(urlStr){\n"
        "    try{\n"
        "      var u=new URL(urlStr);\n"
        "      var h=u.hostname.toLowerCase();\n"
        "      if(h!=='chromewebstore.google.com'&&h!=='chrome.google.com'){return '';}\n"
        "      var segs=u.pathname.split('/').filter(Boolean);\n"
        "      for(var i=0;i<segs.length;i++){\n"
        "        var s=segs[i].toLowerCase();\n"
        "        if(/^[a-p]{32}$/.test(s)){return s;}\n"
        "      }\n"
        "    }catch(_e){}\n"
        "    return window.__prismCwsFallbackExtId||'';\n"
        "  };\n"
        "  var isAddButtonText=function(raw){\n"
        "    var t=String(raw||'').replace(/\\s+/g,' ').trim().toLowerCase();\n"
        "    if(!t||t.length>56){return false;}\n"
        "    if(/remove|uninstall|移除|解除安裝|卸载|削除|삭제/.test(t)){return false;}\n"
        "    return /add to (chrome|brave|chromium)|add extension|加到\\s*(chrome|brave)|新增至\\s*(chrome|brave)|新增擴充|添加至\\s*(chrome|brave)|添加到\\s*(chrome|brave)|chrome\\s*に追加|brave\\s*に追加|chrome에\\s*추가/.test(t);\n"
        "  };\n"
        "  var isSwitchBannerText=function(raw){\n"
        "    var t=String(raw||'').replace(/\\s+/g,' ').trim().toLowerCase();\n"
        "    if(!t||t.length>220){return false;}\n"
        "    return /切換至\\s*chrome\\s*即可安裝|切换到\\s*chrome\\s*即可安装|switch to chrome to install|chrome\\s*に切り替えて.*インストール|chrome으로\\s*전환/.test(t);\n"
        "  };\n"
        "  var setButtonLabel=function(btn,nextText){\n"
        "    var spans=btn.querySelectorAll('span');\n"
        "    var updated=false;\n"
        "    for(var i=0;i<spans.length;i++){\n"
        "      var sp=spans[i];\n"
        "      if(sp.children.length===0&&String(sp.textContent||'').trim().length>0){\n"
        "        if(sp.textContent!==nextText){sp.textContent=nextText;}\n"
        "        updated=true;\n"
        "        break;\n"
        "      }\n"
        "    }\n"
        "    if(!updated&&btn.textContent!==nextText){btn.textContent=nextText;}\n"
        "  };\n"
        "  var hideSwitchBanner=function(){\n"
        "    if(window.__prismCwsHiddenBannerEl&&window.__prismCwsHiddenBannerEl.isConnected){return;}\n"
        "    var candidates=document.querySelectorAll('aside,section,[role=\"region\"],[role=\"status\"],[role=\"banner\"],a[href*=\"google.com/chrome\"],a[href*=\"chrome.com\"]');\n"
        "    for(var b=0;b<candidates.length;b++){\n"
        "      var el=candidates[b];\n"
        "      if(!el){continue;}\n"
        "      var host=el;\n"
        "      if(el.tagName==='A'){\n"
        "        var cur=el.parentElement;\n"
        "        for(var d=0;d<4&&cur;d++){\n"
        "          if(isSwitchBannerText(cur.textContent||'')){host=cur;break;}\n"
        "          cur=cur.parentElement;\n"
        "        }\n"
        "      }\n"
        "      if(!host||host.dataset.prismBannerHidden==='1'||host.childElementCount>10){continue;}\n"
        "      if(isSwitchBannerText(host.textContent||'')){\n"
        "        host.style.setProperty('display','none','important');\n"
        "        host.dataset.prismBannerHidden='1';\n"
        "        window.__prismCwsHiddenBannerEl=host;\n"
        "        return;\n"
        "      }\n"
        "    }\n"
        "  };\n"
        "  var syncStoreUI=function(){\n"
        "    try{\n"
        "      hideSwitchBanner();\n"
        "      var extId=extractId(window.location.href);\n"
        "      if(!/^[a-p]{32}$/.test(extId)){return;}\n"
        "      var map=window.__prismInstalledExtensions||{};\n"
        "      var st=map[extId]||null;\n"
        "      var btns=document.querySelectorAll('button,[role=\"button\"]');\n"
        "      for(var i=0;i<btns.length;i++){\n"
        "        var btn=btns[i];\n"
        "        var managed=btn.dataset.prismCwsManaged==='1';\n"
        "        var rawLabel=String(btn.textContent||btn.getAttribute('aria-label')||'').replace(/\\s+/g,' ').trim();\n"
        "        if(!managed){\n"
        "          if(!isAddButtonText(rawLabel)){continue;}\n"
        "          btn.dataset.prismCwsManaged='1';\n"
        "          btn.dataset.prismCwsOrigLabel=rawLabel;\n"
        "          btn.dataset.prismCwsOrigBg=btn.style.backgroundColor||'';\n"
        "          btn.dataset.prismCwsOrigColor=btn.style.color||'';\n"
        "          btn.dataset.prismCwsOrigBorder=btn.style.border||'';\n"
        "        }\n"
        "        btn.dataset.prismCwsExtId=extId;\n"
        "        if(st&&st.installing){\n"
        "          btn.dataset.prismCwsState='installing';\n"
        "          setButtonLabel(btn,'正在安裝至 Prism…');\n"
        "          btn.setAttribute('aria-label','正在安裝至 Prism…');\n"
        "          btn.style.setProperty('background-color','#5E60E6','important');\n"
        "          btn.style.setProperty('color','#FFFFFF','important');\n"
        "          btn.style.setProperty('border','none','important');\n"
        "        }else if(st&&st.installed&&st.requires_restart){\n"
        "          btn.dataset.prismCwsState='pending_restart';\n"
        "          setButtonLabel(btn,'已安裝 · 重新啟動以啟用');\n"
        "          btn.setAttribute('aria-label','已安裝 · 重新啟動以啟用');\n"
        "          btn.style.setProperty('background-color','#4F46E5','important');\n"
        "          btn.style.setProperty('color','#FFFFFF','important');\n"
        "          btn.style.setProperty('border','none','important');\n"
        "        }else if(st&&st.installed){\n"
        "          btn.dataset.prismCwsState='installed';\n"
        "          setButtonLabel(btn,'從 Prism 移除');\n"
        "          btn.setAttribute('aria-label','從 Prism 移除');\n"
        "          btn.style.setProperty('background-color','transparent','important');\n"
        "          btn.style.setProperty('color','#1A73E8','important');\n"
        "          btn.style.setProperty('border','1px solid #DADCE0','important');\n"
        "        }else{\n"
        "          btn.dataset.prismCwsState='available';\n"
        "          var orig=btn.dataset.prismCwsOrigLabel||'加到 Chrome';\n"
        "          setButtonLabel(btn,orig);\n"
        "          btn.setAttribute('aria-label',orig);\n"
        "          if(btn.dataset.prismCwsOrigBg){btn.style.backgroundColor=btn.dataset.prismCwsOrigBg;}else{btn.style.removeProperty('background-color');}\n"
        "          if(btn.dataset.prismCwsOrigColor){btn.style.color=btn.dataset.prismCwsOrigColor;}else{btn.style.removeProperty('color');}\n"
        "          if(btn.dataset.prismCwsOrigBorder){btn.style.border=btn.dataset.prismCwsOrigBorder;}else{btn.style.removeProperty('border');}\n"
        "        }\n"
        "      }\n"
        "    }catch(_err){}\n"
        "  };\n"
        "  window.__prismCwsSyncUI=syncStoreUI;\n"
        "  if(!window.__prismCwsInstallInterceptorInstalled){\n"
        "    window.__prismCwsInstallInterceptorInstalled=true;\n"
        "    window.__prismCwsLastClickAt=0;\n"
        "    var findActionBtn=function(target){\n"
        "      if(!target||!target.closest){return null;}\n"
        "      var btn=target.closest('button,[role=\"button\"]');\n"
        "      if(!btn){return null;}\n"
        "      if(btn.dataset.prismCwsManaged==='1'){return btn;}\n"
        "      var label=(btn.innerText||btn.textContent||btn.getAttribute('aria-label')||'');\n"
        "      return isAddButtonText(label)?btn:null;\n"
        "    };\n"
        "    var blockNativeDown=function(e){\n"
        "      var btn=findActionBtn(e.target);\n"
        "      if(!btn){return;}\n"
        "      var extId=btn.dataset.prismCwsExtId||extractId(window.location.href);\n"
        "      if(!/^[a-p]{32}$/.test(extId)){return;}\n"
        "      e.preventDefault();\n"
        "      e.stopPropagation();\n"
        "      e.stopImmediatePropagation();\n"
        "    };\n"
        "    document.addEventListener('pointerdown',blockNativeDown,true);\n"
        "    document.addEventListener('mousedown',blockNativeDown,true);\n"
        "    document.addEventListener('click',function(e){\n"
        "      var btn=findActionBtn(e.target);\n"
        "      if(!btn){return;}\n"
        "      var extId=btn.dataset.prismCwsExtId||extractId(window.location.href);\n"
        "      if(!/^[a-p]{32}$/.test(extId)){return;}\n"
        "      e.preventDefault();\n"
        "      e.stopPropagation();\n"
        "      e.stopImmediatePropagation();\n"
        "      var now=Date.now();\n"
        "      if(now-(window.__prismCwsLastClickAt||0)<450){return;}\n"
        "      window.__prismCwsLastClickAt=now;\n"
        "      var stateTag=btn.dataset.prismCwsState||'available';\n"
        "      if(stateTag==='installing'){return;}\n"
        "      var kind='cws_install_request';\n"
        "      if(stateTag==='installed'){kind='cws_remove_request';}\n"
        "      else if(stateTag==='pending_restart'){kind='cws_relaunch_request';}\n"
        "      var payload={\n"
        "        kind:kind,\n"
        "        extension_id:extId,\n"
        "        page_url:String(window.location.href||''),\n"
        "        page_title:String(document.title||''),\n"
        "        timestamp_ms:now\n"
        "      };\n"
        "      console.debug('__PRISM_BRIDGE_EVENT__:'+JSON.stringify(payload));\n"
        "    },true);\n"
        "    var syncTimer=null;\n"
        "    var scheduleSync=function(){\n"
        "      if(syncTimer){return;}\n"
        "      syncTimer=setTimeout(function(){syncTimer=null;if(window.__prismCwsSyncUI){window.__prismCwsSyncUI();}},120);\n"
        "    };\n"
        "    if(typeof MutationObserver==='function'){\n"
        "      var obs=new MutationObserver(scheduleSync);\n"
        "      if(document.documentElement){obs.observe(document.documentElement,{childList:true,subtree:true});}\n"
        "    }\n"
        "    window.addEventListener('popstate',scheduleSync);\n"
        "    var origPush=history.pushState;\n"
        "    if(typeof origPush==='function'){\n"
        "      history.pushState=function(){var r=origPush.apply(this,arguments);scheduleSync();return r;};\n"
        "    }\n"
        "    var origReplace=history.replaceState;\n"
        "    if(typeof origReplace==='function'){\n"
        "      history.replaceState=function(){var r=origReplace.apply(this,arguments);scheduleSync();return r;};\n"
        "    }\n"
        "  }\n"
        "  syncStoreUI();\n"
        "})();";

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->last_user_script_js = script;
        state->last_user_script_origin = "prism://cws-install-guard.js";
        live_browser = state->cef_browser;
    }
    CefRefPtr<CefFrame> main_frame = (live_browser != nullptr) ? live_browser->GetMainFrame() : nullptr;
    if (main_frame != nullptr) {
        main_frame->ExecuteJavaScript(script, "prism://cws-install-guard.js", 1);
    }
    return true;
#else
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->last_user_script_js = script;
        state->last_user_script_origin = "prism://cws-install-guard.js";
    }
    return true;
#endif
}

bool notify_chrome_web_store_page_state(
    PrismCefHostState *state,
    const char *page_url,
    const char *page_title
) {
    if (page_url == nullptr || page_url[0] == '\0') {
        return false;
    }
    std::string ext_id;
    if (!parse_chrome_web_store_url_str(std::string(page_url), ext_id)) {
        return false;
    }

    // Intercept native "Add to Chrome / 加到 Chrome" clicks on Chrome Web Store detail pages
    // so Chromium's built-in `webstorePrivate` never spawns an unmanaged second Chrome UI window.
    if (state != nullptr) {
        (void)inject_cws_install_button_interceptor_state(state, ext_id);
    }

    PrismChromeWebStoreInstallCallback cb = nullptr;
    void *ctx = nullptr;
    {
        std::lock_guard<std::mutex> lock(g_cws_callback_mutex);
        cb = g_cws_install_callback;
        ctx = g_cws_install_callback_context;
    }
    if (cb == nullptr) {
        return true;
    }

    if (state != nullptr) {
        std::string resolved_title = (page_title != nullptr) ? std::string(page_title) : std::string();
        if (resolved_title.empty()) {
            std::lock_guard<std::mutex> state_lock(state->state_mutex);
            resolved_title = state->current_title;
        }
        std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return true;
        }
        PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
        if (handle != nullptr) {
            cb(handle, ext_id.c_str(), page_url, resolved_title.c_str(), ctx);
        }
        return true;
    }

    cb(nullptr, ext_id.c_str(), page_url, page_title, ctx);
    return true;
}

bool notify_load_end_state(
    PrismCefHostState *state,
    const char *page_url,
    int32_t http_status_code
) {
    if (state == nullptr || page_url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    {
        std::lock_guard<std::mutex> dispatch_lock(state->load_end_dispatch_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
        if (handle == nullptr) {
            return false;
        }
        std::shared_ptr<const LoadEndSlot> slot;
        {
            std::lock_guard<std::mutex> state_lock(state->state_mutex);
            if (state->torn_down.load(std::memory_order_acquire)) {
                return false;
            }
            slot = state->active_load_end_slot;
        }
        if (slot && slot->callback != nullptr) {
            slot->callback(handle, page_url, http_status_code, slot->context);
        }
    }

    // Automatically inject matching extension content scripts (document_end & document_idle)
    // without requiring a CEF restart.
    (void)apply_extension_content_scripts_state(
        state,
        page_url,
        PrismCefContentScriptRunAtDocumentEnd
    );
    (void)apply_extension_content_scripts_state(
        state,
        page_url,
        PrismCefContentScriptRunAtDocumentIdle
    );
    (void)notify_chrome_web_store_page_state(state, page_url, nullptr);
    return true;
}

bool notify_address_change_state(
    PrismCefHostState *state,
    const char *url,
    bool update_host_state
) {
    if (state == nullptr || url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    if (update_host_state) {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        const std::string next_url(url);
        if (urls_have_different_origin(state->current_url, next_url)) {
            state->current_favicon_url.clear();
        }
        state->current_url = next_url;
        state->sync_view_display_if_on_main_thread(state->current_url, state->current_title);
    }
    {
        std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
        if (handle == nullptr) {
            return false;
        }
        std::shared_ptr<const DisplayCallbacksSlot> slot;
        {
            std::lock_guard<std::mutex> state_lock(state->state_mutex);
            if (state->torn_down.load(std::memory_order_acquire)) {
                return false;
            }
            slot = state->active_display_callbacks_slot;
        }
        if (slot && slot->callbacks.on_address_change != nullptr) {
            slot->callbacks.on_address_change(handle, url, slot->context);
        }
    }
    // Chrome Web Store uses SPA History navigation; notify immediately on detail URL changes.
    (void)notify_chrome_web_store_page_state(state, url, nullptr);
    return true;
}

bool notify_title_change_state(
    PrismCefHostState *state,
    const char *title,
    bool update_host_state
) {
    if (state == nullptr || title == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    if (update_host_state) {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->current_title = title;
        state->sync_view_display_if_on_main_thread(state->current_url, state->current_title);
    }
    std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
    if (handle == nullptr) {
        return false;
    }
    std::shared_ptr<const DisplayCallbacksSlot> slot;
    {
        std::lock_guard<std::mutex> state_lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        slot = state->active_display_callbacks_slot;
    }
    if (!slot || slot->callbacks.on_title_change == nullptr) {
        return true;
    }
    slot->callbacks.on_title_change(handle, title, slot->context);
    return true;
}

bool notify_loading_state_change_state(
    PrismCefHostState *state,
    bool is_loading,
    bool can_go_back,
    bool can_go_forward,
    bool update_host_state
) {
    if (state == nullptr || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    if (update_host_state) {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->is_loading = is_loading;
        state->live_can_go_back = can_go_back;
        state->live_can_go_forward = can_go_forward;
    }
    std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
    if (handle == nullptr) {
        return false;
    }
    std::shared_ptr<const DisplayCallbacksSlot> slot;
    {
        std::lock_guard<std::mutex> state_lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        slot = state->active_display_callbacks_slot;
    }
    if (!slot || slot->callbacks.on_loading_state_change == nullptr) {
        return true;
    }
    slot->callbacks.on_loading_state_change(
        handle,
        is_loading,
        can_go_back,
        can_go_forward,
        slot->context
    );
    return true;
}

bool notify_favicon_url_change_state(
    PrismCefHostState *state,
    const char *favicon_url,
    bool update_host_state
) {
    if (state == nullptr || favicon_url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    if (update_host_state) {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->current_favicon_url = favicon_url;
    }
    std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
    if (handle == nullptr) {
        return false;
    }
    std::shared_ptr<const DisplayCallbacksSlot> slot;
    {
        std::lock_guard<std::mutex> state_lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        slot = state->active_display_callbacks_slot;
    }
    if (!slot || slot->callbacks.on_favicon_url_change == nullptr) {
        return true;
    }
    slot->callbacks.on_favicon_url_change(handle, favicon_url, slot->context);
    return true;
}

bool notify_before_popup_state(
    PrismCefHostState *state,
    const char *target_url
) {
    if (state == nullptr || target_url == nullptr || target_url[0] == '\0'
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> dispatch_lock(state->display_dispatch_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
    if (handle == nullptr) {
        return false;
    }
    std::shared_ptr<const DisplayCallbacksSlot> slot;
    {
        std::lock_guard<std::mutex> state_lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        slot = state->active_display_callbacks_slot;
    }
    if (!slot || slot->callbacks.on_before_popup == nullptr) {
        return true;
    }
    slot->callbacks.on_before_popup(handle, target_url, slot->context);
    return true;
}

/// Handles both regular browser console messages and isolated `__PRISM_BRIDGE_EVENT__:<json>`
/// internal bridge events. Returns `true` when the message was an internal bridge event (so CEF
/// suppresses it from the system console and never writes it to the console ring buffer).
bool record_console_message_state(
    PrismCefHostState *state,
    PrismCefConsoleLogLevel level,
    const char *message,
    const char *source,
    int32_t line
) {
    if (state == nullptr || message == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }

    if (std::strncmp(message, kPrismBridgeEventPrefix, kPrismBridgeEventPrefixLen) == 0) {
        const char *raw_payload = message + kPrismBridgeEventPrefixLen;
        const size_t payload_len = strnlen(raw_payload, kMaxBridgeEventPayloadBytes + 1);
        if (payload_len > 0 && payload_len <= kMaxBridgeEventPayloadBytes) {
            const std::string payload_json(raw_payload, payload_len);
            PrismCefPageEventKind kind = PrismCefPageEventKindCustom;
            if (parse_bridge_event_json_kind(payload_json, kind)) {
                std::lock_guard<std::mutex> dispatch_lock(state->page_event_dispatch_mutex);
                if (!state->torn_down.load(std::memory_order_acquire)) {
                    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
                    std::shared_ptr<const PageEventSlot> slot;
                    {
                        std::lock_guard<std::mutex> state_lock(state->state_mutex);
                        if (!state->torn_down.load(std::memory_order_acquire)) {
                            slot = state->active_page_event_slot;
                        }
                    }
                    if (handle != nullptr && slot && slot->callback != nullptr) {
                        slot->callback(handle, kind, payload_json.c_str(), slot->context);
                    }
                }
            }
        }
        // Always suppress internal bridge channel messages from system console & console buffer.
        return true;
    }

    ConsoleLogEntryOwned entry;
    entry.level = level;
    const size_t msg_len = strnlen(message, kMaxConsoleMessageBytes);
    entry.message.assign(message, msg_len);
    if (source != nullptr && source[0] != '\0') {
        entry.source = sanitize_url_for_network_debug(std::string(source));
    }
    entry.line = line;
    entry.timestamp_ms = current_unix_epoch_ms();

    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        if (state->console_logs.size() >= kMaxDebugRingBufferEntries) {
            state->console_logs.pop_front();
        }
        state->console_logs.push_back(std::move(entry));
    }
    return false;
}

bool record_failed_network_request_state(
    PrismCefHostState *state,
    const char *method,
    const char *url,
    const char *resource_type,
    int32_t status_code,
    const char *error_text
) {
    if (state == nullptr || url == nullptr || url[0] == '\0'
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }

    FailedNetworkRequestOwned entry;
    entry.method = (method != nullptr && method[0] != '\0') ? std::string(method) : std::string("GET");
    entry.url = sanitize_url_for_network_debug(std::string(url));
    entry.resource_type =
        (resource_type != nullptr && resource_type[0] != '\0')
            ? std::string(resource_type)
            : std::string("other");
    entry.status_code = status_code;
    if (error_text != nullptr && error_text[0] != '\0') {
        const size_t err_len = strnlen(error_text, 512);
        entry.error_text.assign(error_text, err_len);
    }
    entry.timestamp_ms = current_unix_epoch_ms();

    std::lock_guard<std::mutex> lock(state->state_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    // Deduplicate immediate twin notifications from OnResourceLoadComplete + OnLoadError.
    if (!state->failed_network_requests.empty()) {
        const auto &last = state->failed_network_requests.back();
        if (last.url == entry.url
            && last.status_code == entry.status_code
            && (entry.timestamp_ms - last.timestamp_ms) <= 250) {
            return true;
        }
    }
    if (state->failed_network_requests.size() >= kMaxDebugRingBufferEntries) {
        state->failed_network_requests.pop_front();
    }
    state->failed_network_requests.push_back(std::move(entry));
    return true;
}

bool apply_remodel_css_and_script_state(
    PrismCefHostState *state,
    const char *css_utf8,
    const char *script_utf8
) {
    if (state == nullptr || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    const bool has_css = (css_utf8 != nullptr && css_utf8[0] != '\0');
    const bool has_script = (script_utf8 != nullptr && script_utf8[0] != '\0');
    if (!has_css && !has_script) {
        return false;
    }

    const std::string css_copy = has_css ? std::string(css_utf8) : std::string();
    const std::string script_copy = has_script ? std::string(script_utf8) : std::string();

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->remodel_active = true;
        state->remodel_apply_count += 1;
        state->last_remodel_css = css_copy;
        state->last_remodel_script = script_copy;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state->cef_browser;
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefFrame> main_frame = (live_browser != nullptr) ? live_browser->GetMainFrame() : nullptr;
    if (main_frame != nullptr) {
        // Clean up any previous remodel hook without touching Shields (`data-prism-cosmetic`)
        // or Chrome Extension styles (`data-prism-ext-css` / `data-prism-user-css`).
        std::string payload =
            "(function(){try{if(typeof window.__prismRemodelCleanup==='function'){"
            "window.__prismRemodelCleanup();}}catch(_e){}"
            "try{delete window.__prismRemodelCleanup;}catch(_e){}"
            "document.querySelectorAll('[data-prism-remodel-node=\"1\"]').forEach(function(n){n.remove();});";
        if (has_css) {
            const std::string esc_css = js_escape_string_literal(css_copy);
            payload +=
                "var s=document.querySelector('style[data-prism-remodel=\"1\"]');"
                "if(!s){s=document.createElement('style');s.setAttribute('data-prism-remodel','1');"
                "(document.head||document.documentElement).appendChild(s);}"
                "s.textContent=\"" + esc_css + "\";";
        } else {
            payload +=
                "document.querySelectorAll('style[data-prism-remodel=\"1\"]').forEach(function(n){n.remove();});";
        }
        payload += "})();";
        main_frame->ExecuteJavaScript(payload, "prism://page-remodel-css.js", 1);

        if (has_script) {
            const std::string wrapped_script =
                "(function(){try{\n" + script_copy
                + "\n}catch(e){console.warn('[PrismRemodel]',e);}})();";
            main_frame->ExecuteJavaScript(wrapped_script, "prism://page-remodel.js", 1);
        }
    }
#endif
    return true;
}

bool clear_remodel_state(PrismCefHostState *state) {
    if (state == nullptr || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state->remodel_active = false;
        state->last_remodel_css.clear();
        state->last_remodel_script.clear();
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state->cef_browser;
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr) {
        if (CefRefPtr<CefFrame> main_frame = live_browser->GetMainFrame(); main_frame != nullptr) {
            const std::string cleanup_js =
                "(function(){"
                "try{if(typeof window.__prismRemodelCleanup==='function'){window.__prismRemodelCleanup();}}catch(_e){}"
                "try{delete window.__prismRemodelCleanup;}catch(_e){}"
                "document.querySelectorAll('style[data-prism-remodel=\"1\"],[data-prism-remodel-node=\"1\"]').forEach(function(n){n.remove();});"
                "})();";
            main_frame->ExecuteJavaScript(cleanup_js, "prism://page-remodel-clear.js", 1);
        }
    }
#endif
    return true;
}

std::string capture_view_png_base64_on_main(
    PrismCefHostView *view,
    double x,
    double y,
    double width,
    double height
) {
    if (view == nil) {
        return {};
    }
    const NSRect bounds = view.bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) {
        return {};
    }

    NSRect captureRect = bounds;
    if (std::isfinite(width) && std::isfinite(height) && width > 0.0 && height > 0.0) {
        const double reqX = std::isfinite(x) ? x : 0.0;
        const double reqY = std::isfinite(y) ? y : 0.0;
        // Convert top-left CSS viewport coordinates into AppKit NSView coordinates.
        const double appKitY = [view isFlipped]
            ? reqY
            : (bounds.size.height - reqY - height);
        const NSRect requested = NSMakeRect(reqX, appKitY, width, height);
        captureRect = NSIntersectionRect(bounds, requested);
        if (NSIsEmptyRect(captureRect)
            || captureRect.size.width <= 0.0
            || captureRect.size.height <= 0.0) {
            return {};
        }
    }

    @autoreleasepool {
        NSBitmapImageRep *bitmapRep = [view bitmapImageRepForCachingDisplayInRect:captureRect];
        if (bitmapRep == nil) {
            const CGFloat scale =
                (view.window != nil && view.window.backingScaleFactor > 0.0)
                    ? view.window.backingScaleFactor
                    : 1.0;
            const NSInteger pixelW = std::clamp<NSInteger>(
                static_cast<NSInteger>(std::ceil(captureRect.size.width * scale)),
                1,
                8192
            );
            const NSInteger pixelH = std::clamp<NSInteger>(
                static_cast<NSInteger>(std::ceil(captureRect.size.height * scale)),
                1,
                8192
            );
            bitmapRep = [[NSBitmapImageRep alloc]
                initWithBitmapDataPlanes:NULL
                              pixelsWide:pixelW
                              pixelsHigh:pixelH
                           bitsPerSample:8
                         samplesPerPixel:4
                                hasAlpha:YES
                                isPlanar:NO
                          colorSpaceName:NSCalibratedRGBColorSpace
                             bytesPerRow:0
                            bitsPerPixel:0];
            if (bitmapRep != nil) {
                bitmapRep.size = captureRect.size;
            }
        }
        if (bitmapRep == nil) {
            return {};
        }

        [view cacheDisplayInRect:captureRect toBitmapImageRep:bitmapRep];

        // Offscreen layer-backed NSViews with `wantsUpdateLayer = YES` may not populate
        // pixels via `cacheDisplayInRect:` before attaching to a window; render the CALayer
        // hierarchy into the same bitmap when the captured center pixel is still completely empty.
        if (view.window == nil && view.layer != nil) {
            NSColor *sample = [bitmapRep colorAtX:(bitmapRep.pixelsWide / 2)
                                                y:(bitmapRep.pixelsHigh / 2)];
            if (sample == nil || sample.alphaComponent < 0.01) {
                [view updateLayer];
                NSGraphicsContext *gfx = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmapRep];
                if (gfx != nil) {
                    [NSGraphicsContext saveGraphicsState];
                    [NSGraphicsContext setCurrentContext:gfx];
                    CGContextRef cgCtx = gfx.CGContext;
                    if (cgCtx != nullptr) {
                        const CGFloat scaleX =
                            static_cast<CGFloat>(bitmapRep.pixelsWide) / captureRect.size.width;
                        const CGFloat scaleY =
                            static_cast<CGFloat>(bitmapRep.pixelsHigh) / captureRect.size.height;
                        CGContextSaveGState(cgCtx);
                        CGContextScaleCTM(cgCtx, scaleX, scaleY);
                        CGContextTranslateCTM(cgCtx, -captureRect.origin.x, -captureRect.origin.y);
                        [view.layer renderInContext:cgCtx];
                        CGContextRestoreGState(cgCtx);
                    }
                    [NSGraphicsContext restoreGraphicsState];
                }
            }
        }

        NSData *pngData = [bitmapRep representationUsingType:NSBitmapImageFileTypePNG
                                                  properties:@{}];
        if (pngData == nil || pngData.length < 8) {
            return {};
        }
        NSString *b64 = [pngData base64EncodedStringWithOptions:0];
        if (b64 == nil || b64.length == 0) {
            return {};
        }
        const char *utf8 = [b64 UTF8String];
        return (utf8 != nullptr) ? std::string(utf8) : std::string();
    }
}

} // namespace

// ============================================================================
// Live CEF C++ Classes (`#if PRISM_HAS_CEF`, Weak-Pointer Safe Across Threads)
// ============================================================================

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF

namespace prism_cef_live {

void dispatch_suppressed_chrome_window_url_to_main(std::string url) {
    if (!url_has_http_or_https_scheme(url)) {
        return;
    }
    // Materialize an ARC-owned NSString BEFORE `dispatch_async` so the Objective-C++ block NEVER
    // captures a C++ `const std::string &` reference (which dangles once the caller returns and
    // causes EXC_BAD_ACCESS / UAF inside `_platform_strlen` on main-queue drain).
    NSString *owned_url = [[NSString alloc] initWithBytes:url.data()
                                                   length:url.size()
                                                 encoding:NSUTF8StringEncoding];
    if (owned_url == nil || owned_url.length == 0) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }
        PrismSuppressedChromeWindowURLCallback cb = nullptr;
        void *ctx = nullptr;
        {
            std::lock_guard<std::mutex> lock(g_suppressed_chrome_window_mutex);
            cb = g_suppressed_chrome_window_url_callback;
            ctx = g_suppressed_chrome_window_url_context;
        }
        if (cb != nullptr) {
            @autoreleasepool {
                const char *utf8 = [owned_url UTF8String];
                if (utf8 != nullptr && utf8[0] != '\0') {
                    cb(utf8, ctx);
                }
            }
        }
    });
}

/// Suppresses unmanaged top-level Chrome-style browser windows created internally by CEF
/// (e.g. `webstorePrivate` install dialogs, extension `onInstalled` / `chrome.tabs.create`
/// `http(s)` tabs), forwarding valid `http(s)` URLs to Prism's native AppKit main window —
/// while explicitly PRESERVING legitimate `chrome-extension://<id>/...` popout windows created
/// via `chrome.windows.create` (such as Bitwarden FIDO2 Passkey confirmation `vault_Fido2Popout`,
/// vault unlock, view/edit cipher, and wallet signature prompts) with managed window tagging and
/// neutral 100% zoom.
class PrismChromeWindowSuppressorClient final : public CefClient,
                                                public CefLifeSpanHandler,
                                                public CefRequestHandler,
                                                public CefDisplayHandler,
                                                public CefLoadHandler {
public:
    PrismChromeWindowSuppressorClient() = default;

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        if (browser == nullptr) {
            return;
        }
        const int browser_id = browser->GetIdentifier();
        std::string initial_url;
        if (CefRefPtr<CefFrame> main_frame = browser->GetMainFrame(); main_frame != nullptr) {
            initial_url = main_frame->GetURL().ToString();
        }

        if (is_allowed_extension_popout_url(initial_url.c_str())) {
            promote_to_allowed_extension_popout(browser);
            return;
        }

        if (is_transient_blank_url(initial_url)) {
            // `chrome.windows.create({ type: "popup", url: "chrome-extension://..." })` often
            // delivers `OnAfterCreated` with an empty or `about:blank` main-frame URL right before
            // `OnBeforeBrowse` navigates to `chrome-extension://...`. Park the window invisibly
            // under a temporary managed tag for up to 500ms so legitimate extension Passkey/unlock
            // popouts are promoted smoothly without flicker, while genuine orphan blank Chrome
            // frames are deterministically closed on timeout.
            {
                std::lock_guard<std::mutex> lock(forwarded_mutex_);
                pending_classification_ids_.insert(browser_id);
            }
            tag_window_as_pending_on_main(browser);

            CefRefPtr<PrismChromeWindowSuppressorClient> self_ref(this);
            CefRefPtr<CefBrowser> captured = browser;
            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(500 * NSEC_PER_MSEC)),
                dispatch_get_main_queue(),
                ^{
                    if (g_shutting_down.load(std::memory_order_acquire) || captured == nullptr) {
                        return;
                    }
                    bool still_pending = false;
                    {
                        std::lock_guard<std::mutex> lock(self_ref->forwarded_mutex_);
                        if (self_ref->allowed_extension_popout_ids_.count(browser_id) > 0) {
                            return;
                        }
                        still_pending = (self_ref->pending_classification_ids_.erase(browser_id) > 0);
                    }
                    if (!still_pending) {
                        return;
                    }
                    std::string latest_url;
                    if (CefRefPtr<CefFrame> mf = captured->GetMainFrame(); mf != nullptr) {
                        latest_url = mf->GetURL().ToString();
                    }
                    if (is_allowed_extension_popout_url(latest_url.c_str())) {
                        self_ref->promote_to_allowed_extension_popout(captured);
                        return;
                    }
                    self_ref->forward_url_once(browser_id, latest_url);
                    hide_and_close_browser_on_main(captured);
                }
            );
            return;
        }

        forward_url_once(browser_id, initial_url);
        hide_and_close_browser_on_main(browser);
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
        if (browser == nullptr) {
            return;
        }
        const int browser_id = browser->GetIdentifier();
        std::lock_guard<std::mutex> lock(forwarded_mutex_);
        forwarded_browser_ids_.erase(browser_id);
        allowed_extension_popout_ids_.erase(browser_id);
        pending_classification_ids_.erase(browser_id);
    }

    bool OnBeforePopup(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        int /*popup_id*/,
        const CefString &target_url,
        const CefString & /*target_frame_name*/,
        WindowOpenDisposition /*target_disposition*/,
        bool /*user_gesture*/,
        const CefPopupFeatures & /*popupFeatures*/,
        CefWindowInfo & /*windowInfo*/,
        CefRefPtr<CefClient> & /*client*/,
        CefBrowserSettings & /*settings*/,
        CefRefPtr<CefDictionaryValue> & /*extra_info*/,
        bool * /*no_javascript_access*/
    ) override {
        const std::string url = target_url.ToString();
        if (url_has_http_or_https_scheme(url)) {
            dispatch_suppressed_chrome_window_url_to_main(url);
        }
        return true;
    }

    bool OnBeforeBrowse(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        bool /*user_gesture*/,
        bool /*is_redirect*/
    ) override {
        if (browser == nullptr || frame == nullptr || request == nullptr) {
            return true;
        }
        const int browser_id = browser->GetIdentifier();
        const std::string url = request->GetURL().ToString();

        if (!frame->IsMain()) {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            const bool keep_alive =
                allowed_extension_popout_ids_.count(browser_id) > 0
                || pending_classification_ids_.count(browser_id) > 0;
            return !keep_alive;
        }

        if (is_allowed_extension_popout_url(url.c_str())) {
            promote_to_allowed_extension_popout(browser);
            return false;
        }

        bool is_allowed_popout = false;
        {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            is_allowed_popout = (allowed_extension_popout_ids_.count(browser_id) > 0);
            if (!is_allowed_popout) {
                pending_classification_ids_.erase(browser_id);
            }
        }
        if (is_allowed_popout) {
            // Keep the extension popout open if the user clicks an external help/account link,
            // routing the external http(s) URL to a managed tab in the main Prism window.
            if (url_has_http_or_https_scheme(url)) {
                dispatch_suppressed_chrome_window_url_to_main(url);
            }
            return true;
        }

        forward_url_once(browser_id, url);
        hide_and_close_browser_on_main(browser);
        return true;
    }

    void OnAddressChange(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString &url
    ) override {
        if (browser == nullptr || frame == nullptr || !frame->IsMain()) {
            return;
        }
        const int browser_id = browser->GetIdentifier();
        const std::string url_str = url.ToString();

        if (is_allowed_extension_popout_url(url_str.c_str())) {
            promote_to_allowed_extension_popout(browser);
            return;
        }
        if (is_transient_blank_url(url_str)) {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            if (pending_classification_ids_.count(browser_id) > 0
                || allowed_extension_popout_ids_.count(browser_id) > 0) {
                return;
            }
        }
        {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            if (allowed_extension_popout_ids_.count(browser_id) > 0) {
                return;
            }
            pending_classification_ids_.erase(browser_id);
        }
        forward_url_once(browser_id, url_str);
        hide_and_close_browser_on_main(browser);
    }

    void OnLoadStart(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        TransitionType /*transition_type*/
    ) override {
        if (browser == nullptr || frame == nullptr || !frame->IsMain()) {
            return;
        }
        if (is_allowed_popout_id(browser->GetIdentifier())) {
            if (CefRefPtr<CefBrowserHost> host = browser->GetHost(); host != nullptr) {
                host->SetZoomLevel(0.0);
            }
        }
    }

    void OnLoadEnd(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        int /*httpStatusCode*/
    ) override {
        if (browser == nullptr || frame == nullptr || !frame->IsMain()) {
            return;
        }
        if (is_allowed_popout_id(browser->GetIdentifier())) {
            if (CefRefPtr<CefBrowserHost> host = browser->GetHost(); host != nullptr) {
                host->SetZoomLevel(0.0);
            }
            reveal_allowed_extension_popout_on_main(browser, false);
        }
    }

private:
    static bool is_transient_blank_url(const std::string &url) noexcept {
        return url.empty() || url == "about:blank";
    }

    bool is_allowed_popout_id(int browser_id) {
        std::lock_guard<std::mutex> lock(forwarded_mutex_);
        return allowed_extension_popout_ids_.count(browser_id) > 0;
    }

    static NSWindow *resolve_top_nswindow_for_browser(CefRefPtr<CefBrowser> browser) {
        if (browser == nullptr) {
            return nil;
        }
        if (CefRefPtr<CefBrowserView> bv = CefBrowserView::GetForBrowser(browser); bv != nullptr) {
            if (CefRefPtr<CefWindow> cef_win = bv->GetWindow(); cef_win != nullptr) {
                CefWindowHandle wh = cef_win->GetWindowHandle();
                id rawObj = (wh != nullptr) ? (__bridge id)wh : nil;
                if ([rawObj isKindOfClass:[NSWindow class]]) {
                    return (NSWindow *)rawObj;
                }
                if ([rawObj isKindOfClass:[NSView class]]) {
                    return ((NSView *)rawObj).window;
                }
            }
        }
        if (CefRefPtr<CefBrowserHost> host = browser->GetHost(); host != nullptr) {
            CefWindowHandle wh = host->GetWindowHandle();
            id rawObj = (wh != nullptr) ? (__bridge id)wh : nil;
            if ([rawObj isKindOfClass:[NSWindow class]]) {
                return (NSWindow *)rawObj;
            }
            if ([rawObj isKindOfClass:[NSView class]]) {
                return ((NSView *)rawObj).window;
            }
        }
        return nil;
    }

    static void tag_window_as_pending_on_main(CefRefPtr<CefBrowser> browser) {
        if (browser == nullptr) {
            return;
        }
        CefRefPtr<CefBrowser> captured = browser;
        auto applyPending = ^{
            if (g_shutting_down.load(std::memory_order_acquire) || captured == nullptr) {
                return;
            }
            NSWindow *topWin = resolve_top_nswindow_for_browser(captured);
            if (topWin != nil) {
                if (![topWin.identifier isEqualToString:@"com.projectprism.cef.managed-extension-popout"]) {
                    topWin.identifier = @"com.projectprism.cef.managed-pending-popout";
                    topWin.alphaValue = 0.0;
                }
            }
        };
        if ([NSThread isMainThread]) {
            applyPending();
        } else {
            dispatch_async(dispatch_get_main_queue(), applyPending);
        }
    }

    static void reveal_allowed_extension_popout_on_main(
        CefRefPtr<CefBrowser> browser,
        bool bring_to_front
    ) {
        if (browser == nullptr) {
            return;
        }
        CefRefPtr<CefBrowser> captured = browser;
        auto applyReveal = ^{
            if (g_shutting_down.load(std::memory_order_acquire) || captured == nullptr) {
                return;
            }
            if (CefRefPtr<CefBrowserHost> host = captured->GetHost(); host != nullptr) {
                host->SetZoomLevel(0.0);
                if (bring_to_front) {
                    host->SetFocus(true);
                }
            }
            NSWindow *topWin = resolve_top_nswindow_for_browser(captured);
            if (topWin != nil) {
                // Tag BEFORE revealing so PrismAppDelegate's unexpected-window guard always
                // whitelists this legitimate extension popout (e.g. Bitwarden Passkey / FIDO2).
                topWin.identifier = @"com.projectprism.cef.managed-extension-popout";
                topWin.releasedWhenClosed = NO;
                topWin.alphaValue = 1.0;
                if (bring_to_front) {
                    [topWin makeKeyAndOrderFront:nil];
                }
            }
            if (bring_to_front) {
                if (CefRefPtr<CefBrowserView> bv = CefBrowserView::GetForBrowser(captured);
                    bv != nullptr) {
                    if (CefRefPtr<CefWindow> cef_win = bv->GetWindow();
                        cef_win != nullptr && !cef_win->IsClosed()) {
                        if (!cef_win->IsVisible()) {
                            cef_win->Show();
                        }
                        if (!cef_win->IsActive()) {
                            cef_win->Activate();
                        }
                    }
                    bv->RequestFocus();
                }
            }
        };
        if ([NSThread isMainThread]) {
            applyReveal();
        }
        // Re-apply once on the next main run-loop turn in case the native NSWindow was still
        // attaching during `OnAfterCreated` / early `OnBeforeBrowse`.
        dispatch_async(dispatch_get_main_queue(), applyReveal);
    }

    void promote_to_allowed_extension_popout(CefRefPtr<CefBrowser> browser) {
        if (browser == nullptr) {
            return;
        }
        const int browser_id = browser->GetIdentifier();
        bool newly_promoted = false;
        {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            pending_classification_ids_.erase(browser_id);
            newly_promoted = allowed_extension_popout_ids_.insert(browser_id).second;
        }
        reveal_allowed_extension_popout_on_main(browser, newly_promoted);
    }

    void forward_url_once(int browser_id, const std::string &raw_url) {
        if (!url_has_http_or_https_scheme(raw_url)) {
            return;
        }
        {
            std::lock_guard<std::mutex> lock(forwarded_mutex_);
            if (!forwarded_browser_ids_.insert(browser_id).second) {
                return;
            }
        }
        dispatch_suppressed_chrome_window_url_to_main(raw_url);
    }

    static void hide_and_close_browser_on_main(CefRefPtr<CefBrowser> browser) {
        if (browser == nullptr) {
            return;
        }
        CefRefPtr<CefBrowser> captured = browser;
        auto hideImmediately = ^{
            if (captured == nullptr) {
                return;
            }
            NSWindow *topWin = resolve_top_nswindow_for_browser(captured);
            if (topWin != nil) {
                topWin.alphaValue = 0.0;
                [topWin orderOut:nil];
            }
        };
        if ([NSThread isMainThread]) {
            hideImmediately();
        }
        // Always defer `CloseBrowser(true)` to the next main run-loop turn so Chromium never
        // destroys a `NativeWidgetMac` synchronously inside `NativeWidgetMac::Show()` or
        // `OnAfterCreated` (preventing `CHECK(weak_ptr)` SIGTRAP).
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_shutting_down.load(std::memory_order_acquire) || captured == nullptr) {
                return;
            }
            hideImmediately();
            CefRefPtr<CefBrowserHost> host = captured->GetHost();
            if (host != nullptr) {
                host->CloseBrowser(true);
            }
        });
    }

    std::mutex forwarded_mutex_;
    std::unordered_set<int> forwarded_browser_ids_;
    std::unordered_set<int> allowed_extension_popout_ids_;
    std::unordered_set<int> pending_classification_ids_;
    IMPLEMENT_REFCOUNTING(PrismChromeWindowSuppressorClient);
};

class PrismCefApp final : public CefApp, public CefBrowserProcessHandler {
public:
    PrismCefApp() : suppressor_client_(new PrismChromeWindowSuppressorClient()) {}

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    CefRefPtr<CefClient> GetDefaultClient() override {
        return suppressor_client_;
    }

    void OnBeforeCommandLineProcessing(
        const CefString &process_type,
        CefRefPtr<CefCommandLine> command_line
    ) override {
        if (command_line == nullptr) {
            return;
        }
        command_line->AppendSwitch("use-mock-keychain");
        {
            std::string primary_locale;
            {
                std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
                primary_locale = g_primary_locale;
            }
            if (!primary_locale.empty() && !command_line->HasSwitch("lang")) {
                command_line->AppendSwitchWithValue("lang", primary_locale);
            }
        }
        if (!g_hardware_acceleration_enabled.load(std::memory_order_acquire)) {
            command_line->AppendSwitch("disable-gpu");
            command_line->AppendSwitch("disable-gpu-compositing");
        }

        // In CEF 156 (Chrome bootstrap), Chromium's browser-process ExtensionService loads
        // unpacked extensions passed via `--load-extension=<dir1,dir2,...>`.
        // Main tabs run in `CEF_RUNTIME_STYLE_CHROME` via CEF Views (`CefBrowserView` +
        // frameless `CefWindow` synced to `PrismCefHostView`) so native MV3 content scripts
        // and `chrome.runtime` / `chrome.tabs` IPC (e.g. Bitwarden autofill) work 1:1.
        if (process_type.empty()) {
            std::vector<std::string> loaded_dirs;
            const std::string joined_paths = get_joined_load_extension_paths_for_cef(loaded_dirs);
            {
                std::lock_guard<std::mutex> lock(g_runtime_loaded_extensions_mutex);
                g_runtime_loaded_extension_paths.clear();
                g_runtime_loaded_extension_ids.clear();
                for (const std::string &dir : loaded_dirs) {
                    const std::string normalized = normalize_extension_dir_key(dir);
                    g_runtime_loaded_extension_paths.insert(normalized);
                    const std::string ext_id = extract_extension_id_from_dir_path(normalized);
                    if (!ext_id.empty()) {
                        g_runtime_loaded_extension_ids.insert(ext_id);
                    }
                }
            }
            if (!joined_paths.empty()) {
                std::string merged = joined_paths;
                if (command_line->HasSwitch("load-extension")) {
                    const std::string existing =
                        command_line->GetSwitchValue("load-extension").ToString();
                    if (!existing.empty()) {
                        merged = existing + "," + joined_paths;
                    }
                }
                command_line->AppendSwitchWithValue("load-extension", merged);
            }
        }
    }

    void OnScheduleMessagePumpWork(int64_t delay_ms) override {
        schedule_message_pump_work_on_main(delay_ms);
    }

    bool OnAlreadyRunningAppRelaunch(
        CefRefPtr<CefCommandLine> command_line,
        const CefString & /*current_directory*/
    ) override {
        // Extract all command-line data synchronously; never retain `command_line` outside this method.
        std::string requested_url;
        if (command_line != nullptr) {
            const std::string switch_url =
                trim_ascii_whitespace(command_line->GetSwitchValue("prism-url").ToString());
            if (!switch_url.empty()) {
                requested_url = switch_url;
            } else {
                CefCommandLine::ArgumentList args;
                command_line->GetArguments(args);
                for (const CefString &arg : args) {
                    const std::string candidate = trim_ascii_whitespace(arg.ToString());
                    if (has_http_or_https_scheme_prefix(candidate)) {
                        requested_url = candidate;
                        break;
                    }
                }
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_shutting_down.load(std::memory_order_acquire)) {
                return;
            }
            PrismCefAppRelaunchCallback callback = nullptr;
            void *context = nullptr;
            {
                std::lock_guard<std::mutex> lock(g_relaunch_callback_mutex);
                callback = g_relaunch_callback;
                context = g_relaunch_callback_context;
            }
            if (callback != nullptr) {
                callback(requested_url.c_str(), context);
            }
        });

        // Always return true to permanently prevent CEF from spawning a default
        // Chromium Chrome-styled window when another instance relaunches.
        return true;
    }

private:
    CefRefPtr<PrismChromeWindowSuppressorClient> suppressor_client_;
    IMPLEMENT_REFCOUNTING(PrismCefApp);
};

class PrismCefDevToolsObserver final : public CefDevToolsMessageObserver {
public:
    explicit PrismCefDevToolsObserver(std::weak_ptr<PrismCefHostState> host_state)
        : host_state_(std::move(host_state)) {}

    void OnDevToolsMethodResult(
        CefRefPtr<CefBrowser> /*browser*/,
        int message_id,
        bool success,
        const void *result,
        size_t result_size
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        std::string payload;
        if (result != nullptr && result_size > 0) {
            payload.assign(static_cast<const char *>(result), result_size);
        }
        deliver_cdp_response_state(
            state.get(),
            "DevTools.MethodResult",
            message_id,
            success,
            success ? payload.c_str() : nullptr,
            success ? nullptr : payload.c_str()
        );
    }

private:
    const std::weak_ptr<PrismCefHostState> host_state_;
    IMPLEMENT_REFCOUNTING(PrismCefDevToolsObserver);
};

class PrismCefResourceRequestHandler final : public CefResourceRequestHandler {
public:
    explicit PrismCefResourceRequestHandler(std::weak_ptr<PrismCefHostState> host_state)
        : host_state_(std::move(host_state)) {}

    ReturnValue OnBeforeResourceLoad(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> frame,
        CefRefPtr<CefRequest> request,
        CefRefPtr<CefCallback> /*callback*/
    ) override {
        if (request == nullptr) {
            return RV_CONTINUE;
        }
        // Safe on CEF IO Thread: upgrades weak_ptr to strong ref for callback duration.
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return RV_CONTINUE;
        }
        const std::string request_url = request->GetURL().ToString();
        state->navigation_received_activity.store(true, std::memory_order_release);
        // Exempt Chrome extensions (including MV3 `use_dynamic_url` overlays/passkey scripts such as
        // Bitwarden `overlay/menu-list.html`, `overlay/menu-button.html`, `fido2-page-script.js`)
        // and DevTools frontend resources from adblock/Shields interception unconditionally.
        if (url_is_extension_or_devtools_scheme(request_url.c_str())) {
            return RV_CONTINUE;
        }
        std::string source_url;
        if (frame != nullptr) {
            source_url = frame->GetURL().ToString();
        }
        if (source_url.empty()) {
            source_url = request->GetReferrerURL().ToString();
        }
        if (source_url.empty()) {
            source_url = request_url;
        }
        const char *resource_type = cef_resource_type_to_cstr(request->GetResourceType());
        const PrismNetworkInterceptDecision decision = evaluate_resource_request_state(
            state.get(),
            request_url.c_str(),
            source_url.c_str(),
            resource_type
        );
        if (decision.block) {
            return RV_CANCEL;
        }
        if (decision.redirect_url[0] != '\0') {
            request->SetURL(decision.redirect_url);
        }
        if (url_has_http_or_https_scheme(request_url)) {
            std::string accept_header;
            {
                std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
                accept_header = g_accept_language_header;
            }
            if (!accept_header.empty()) {
                request->SetHeaderByName("Accept-Language", accept_header, true);
            }
        }
        return RV_CONTINUE;
    }

    void OnResourceLoadComplete(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefRequest> request,
        CefRefPtr<CefResponse> response,
        URLRequestStatus status,
        int64_t /*received_content_length*/
    ) override {
        if (request == nullptr) {
            return;
        }
        const int status_code = (response != nullptr) ? response->GetStatus() : 0;
        const cef_errorcode_t resp_err = (response != nullptr) ? response->GetError() : ERR_NONE;
        if (status == UR_CANCELED || resp_err == ERR_ABORTED) {
            return;
        }
        const bool is_failure =
            (status == UR_FAILED)
            || (status_code >= 400)
            || (resp_err != ERR_NONE && resp_err != ERR_ABORTED);
        if (!is_failure) {
            return;
        }

        // Safe on CEF IO Thread: upgrades weak_ptr to strong ref for callback duration.
        // Never reads request/response header maps (0 Cookie / 0 Authorization leakage).
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }

        const std::string method = request->GetMethod().ToString();
        const std::string raw_url = request->GetURL().ToString();
        const char *resource_type = cef_resource_type_to_cstr(request->GetResourceType());
        std::string error_text;
        if (response != nullptr) {
            error_text = response->GetStatusText().ToString();
        }
        if (error_text.empty()) {
            if (resp_err != ERR_NONE) {
                error_text = "CEF_ERR_" + std::to_string(static_cast<int>(resp_err));
            } else if (status == UR_FAILED) {
                error_text = "URLRequestFailed";
            } else if (status_code >= 400) {
                error_text = "HTTP_" + std::to_string(status_code);
            }
        }
        (void)record_failed_network_request_state(
            state.get(),
            method.c_str(),
            raw_url.c_str(),
            resource_type,
            static_cast<int32_t>(status_code),
            error_text.c_str()
        );
    }

private:
    const std::weak_ptr<PrismCefHostState> host_state_;
    IMPLEMENT_REFCOUNTING(PrismCefResourceRequestHandler);
};

std::mutex g_active_download_callbacks_mutex;
std::unordered_map<uint32_t, CefRefPtr<CefDownloadItemCallback>> g_active_download_callbacks;

std::mutex g_incognito_context_mutex;
CefRefPtr<CefRequestContext> g_incognito_request_context;

class PrismClosureCefTask final : public CefTask {
public:
    explicit PrismClosureCefTask(std::function<void()> fn) : fn_(std::move(fn)) {}

    void Execute() override {
        if (fn_) {
            fn_();
        }
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(PrismClosureCefTask);
};

void run_on_cef_ui_thread(std::function<void()> task) {
    if (!task) {
        return;
    }
    if (CefCurrentlyOn(TID_UI)) {
        task();
    } else {
        CefPostTask(TID_UI, new PrismClosureCefTask(std::move(task)));
    }
}

std::string build_default_download_path(const char *suggested_name) {
    @autoreleasepool {
        NSString *downloadsDir = nil;
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(
            NSDownloadsDirectory,
            NSUserDomainMask,
            YES
        );
        if (dirs.count > 0) {
            downloadsDir = dirs.firstObject;
        } else {
            downloadsDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Downloads"];
        }

        NSString *rawName = (suggested_name != nullptr && suggested_name[0] != '\0')
            ? [NSString stringWithUTF8String:suggested_name]
            : nil;
        NSString *safeName = (rawName != nil) ? [rawName lastPathComponent] : nil;
        if (safeName == nil
            || safeName.length == 0
            || [safeName isEqualToString:@"."]
            || [safeName isEqualToString:@".."]
            || [safeName isEqualToString:@"/"]) {
            safeName = @"download";
        }

        NSString *fullPath = [downloadsDir stringByAppendingPathComponent:safeName];
        return (fullPath != nil && fullPath.UTF8String != nullptr)
            ? std::string(fullPath.UTF8String)
            : std::string();
    }
}

PrismCefDownloadSnapshot fill_download_snapshot(
    CefRefPtr<CefDownloadItem> item,
    const CefString *override_suggested_name
) {
    PrismCefDownloadSnapshot snapshot{};
    if (item == nullptr || !item->IsValid()) {
        if (override_suggested_name != nullptr && !override_suggested_name->empty()) {
            copy_std_string(
                override_suggested_name->ToString(),
                snapshot.suggested_name,
                sizeof(snapshot.suggested_name)
            );
        }
        return snapshot;
    }

    snapshot.id = item->GetId();
    copy_std_string(item->GetURL().ToString(), snapshot.url, sizeof(snapshot.url));

    std::string suggested;
    if (override_suggested_name != nullptr && !override_suggested_name->empty()) {
        suggested = override_suggested_name->ToString();
    } else {
        suggested = item->GetSuggestedFileName().ToString();
    }
    copy_std_string(suggested, snapshot.suggested_name, sizeof(snapshot.suggested_name));
    copy_std_string(item->GetFullPath().ToString(), snapshot.full_path, sizeof(snapshot.full_path));

    snapshot.received_bytes = item->GetReceivedBytes();
    snapshot.total_bytes = item->GetTotalBytes();
    snapshot.percent_complete = static_cast<int32_t>(item->GetPercentComplete());
    snapshot.is_in_progress = item->IsInProgress();
    snapshot.is_complete = item->IsComplete();
    snapshot.is_canceled = item->IsCanceled();
    return snapshot;
}

class PrismCefSourceStringVisitor final : public CefStringVisitor {
public:
    PrismCefSourceStringVisitor(PrismCefPageSourceCallback callback, void *context)
        : callback_(callback), context_(context) {}

    ~PrismCefSourceStringVisitor() override {
        if (callback_ != nullptr && !invoked_.exchange(true, std::memory_order_acq_rel)) {
            PrismCefPageSourceCallback cb = callback_;
            void *ctx = context_;
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(nullptr, ctx);
            });
        }
    }

    void Visit(const CefString &string) override {
        if (callback_ == nullptr || invoked_.exchange(true, std::memory_order_acq_rel)) {
            return;
        }
        const std::string html = string.ToString();
        PrismCefPageSourceCallback cb = callback_;
        void *ctx = context_;
        dispatch_async(dispatch_get_main_queue(), ^{
            cb(html.c_str(), ctx);
        });
    }

private:
    PrismCefPageSourceCallback callback_;
    void *context_;
    std::atomic<bool> invoked_{false};
    IMPLEMENT_REFCOUNTING(PrismCefSourceStringVisitor);
};

CefRefPtr<CefRequestContext> get_or_create_incognito_request_context() {
    std::string accept_languages;
    {
        std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
        accept_languages = g_accept_languages;
    }

    {
        std::lock_guard<std::mutex> lock(g_incognito_context_mutex);
        if (g_incognito_request_context != nullptr) {
            return g_incognito_request_context;
        }
    }

    CefRequestContextSettings rc_settings;
    CefString(&rc_settings.cache_path).FromString("");
    rc_settings.persist_session_cookies = false;
    if (!accept_languages.empty()) {
        CefString(&rc_settings.accept_language_list).FromString(accept_languages);
    }

    CefRefPtr<CefRequestContext> created = CefRequestContext::CreateContext(rc_settings, nullptr);
    std::lock_guard<std::mutex> lock(g_incognito_context_mutex);
    if (g_incognito_request_context == nullptr) {
        g_incognito_request_context = created;
    }
    return g_incognito_request_context;
}

void apply_single_pref_to_context_on_ui(
    CefRefPtr<CefRequestContext> context,
    const std::string &key,
    const StagedPrefValue &pref_val
) {
    if (key.empty()) {
        return;
    }
    CefRefPtr<CefValue> value = CefValue::Create();
    switch (pref_val.kind) {
        case StagedPrefValue::Kind::Bool:
            value->SetBool(pref_val.bool_val);
            break;
        case StagedPrefValue::Kind::Int:
            value->SetInt(pref_val.int_val);
            break;
        case StagedPrefValue::Kind::String:
            value->SetString(pref_val.str_val);
            break;
    }

    CefString error;
    if (context != nullptr && context->CanSetPreference(key)) {
        (void)context->SetPreference(key, value, error);
        return;
    }
    // Fallback to Chromium Local State preference manager for browser-wide preferences
    // such as `dns_over_https.mode` / `dns_over_https.templates`.
    if (CefRefPtr<CefPreferenceManager> global_mgr =
            CefPreferenceManager::GetGlobalPreferenceManager();
        global_mgr != nullptr && global_mgr->CanSetPreference(key)) {
        (void)global_mgr->SetPreference(key, value, error);
    }
}

void apply_all_staged_prefs_to_context_on_ui(CefRefPtr<CefRequestContext> context) {
    if (context == nullptr) {
        return;
    }
    std::vector<std::pair<std::string, StagedPrefValue>> snapshot;
    {
        std::lock_guard<std::mutex> lock(g_staged_prefs_mutex);
        snapshot.reserve(g_staged_prefs.size());
        for (const auto &entry : g_staged_prefs) {
            snapshot.emplace_back(entry.first, entry.second);
        }
    }
    for (const auto &entry : snapshot) {
        apply_single_pref_to_context_on_ui(context, entry.first, entry.second);
    }
}

void apply_all_staged_incognito_prefs_to_context_on_ui(CefRefPtr<CefRequestContext> context) {
    if (context == nullptr) {
        return;
    }
    std::vector<std::pair<std::string, StagedPrefValue>> snapshot;
    {
        std::lock_guard<std::mutex> lock(g_staged_prefs_mutex);
        snapshot.reserve(g_staged_incognito_prefs.size());
        for (const auto &entry : g_staged_incognito_prefs) {
            snapshot.emplace_back(entry.first, entry.second);
        }
    }
    for (const auto &entry : snapshot) {
        apply_single_pref_to_context_on_ui(context, entry.first, entry.second);
    }
}

void notify_live_hosts_webprefs_changed_on_ui() {
    // Chromium's `CefPreferenceManager` automatically broadcasts `webkit.webprefs.*` changes
    // to all live `WebContents` sharing the RequestContext. Prune expired weak host handles here
    // without calling OSR-only `NotifyScreenInfoChanged()` on windowed browsers.
    std::lock_guard<std::mutex> lock(g_live_host_states_mutex);
    g_live_host_states.erase(
        std::remove_if(
            g_live_host_states.begin(),
            g_live_host_states.end(),
            [](const std::weak_ptr<PrismCefHostState> &weak_item) {
                const auto state = weak_item.lock();
                return !state || state->torn_down.load(std::memory_order_acquire);
            }
        ),
        g_live_host_states.end()
    );
}

/// Guards against a CEF 156 + Chromium Chrome-runtime cold-start race where an initial `http(s)`
/// navigation issued while a `--load-extension` MV3 `webRequest` extension (e.g. Bitwarden) is
/// still initializing its Service Worker stalls before entering `OnBeforeResourceLoad`.
/// Fires at most once per navigation generation; strictly no-op if any navigation/resource activity
/// already occurred or the user navigated elsewhere / stopped loading.
void schedule_chrome_runtime_cold_navigation_watchdog(
    std::weak_ptr<PrismCefHostState> weak_state,
    std::string target_url,
    uint64_t expected_generation
) {
    if (!url_has_http_or_https_scheme(target_url)) {
        return;
    }
    bool has_loaded_extensions = false;
    {
        std::lock_guard<std::mutex> lock(g_runtime_loaded_extensions_mutex);
        has_loaded_extensions = !g_runtime_loaded_extension_paths.empty();
    }
    if (!has_loaded_extensions) {
        return;
    }

    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, static_cast<int64_t>(2.5 * NSEC_PER_SEC)),
        dispatch_get_main_queue(),
        ^{
            if (g_shutting_down.load(std::memory_order_acquire)
                || !g_runtime_initialized.load(std::memory_order_acquire)) {
                return;
            }
            const auto state = weak_state.lock();
            if (!state || state->torn_down.load(std::memory_order_acquire)) {
                return;
            }
            if (state->navigation_generation.load(std::memory_order_acquire) != expected_generation) {
                return;
            }
            if (state->navigation_received_activity.load(std::memory_order_acquire)) {
                return;
            }
            CefRefPtr<CefBrowser> live_browser;
            bool is_chrome_runtime = false;
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                live_browser = state->cef_browser;
                is_chrome_runtime = state->uses_chrome_runtime;
            }
            if (!is_chrome_runtime || live_browser == nullptr) {
                return;
            }
            // Never interrupt a slow-but-active navigation or speculative frame negotiation;
            // only kick a genuinely idle cold-start tab still stuck on about:blank.
            if (live_browser->IsLoading()) {
                return;
            }
            CefRefPtr<CefFrame> main_frame = live_browser->GetMainFrame();
            if (main_frame == nullptr) {
                return;
            }
            const std::string committed_url = main_frame->GetURL().ToString();
            if (committed_url.empty() || committed_url == "about:blank") {
                main_frame->LoadURL(target_url);
            }
        }
    );
}

class PrismSinceTimeCookieDeleteVisitor final : public CefCookieVisitor {
public:
    explicit PrismSinceTimeCookieDeleteVisitor(int64_t since_unix_ms)
        : since_unix_ms_(since_unix_ms) {}

    bool Visit(
        const CefCookie &cookie,
        int /*count*/,
        int /*total*/,
        bool &deleteCookie
    ) override {
        deleteCookie = false;
        if (since_unix_ms_ <= 0) {
            deleteCookie = true;
            return true;
        }
        cef_basetime_t ref_time = cookie.creation;
        if (ref_time.val <= 0) {
            ref_time = cookie.last_access;
        }
        cef_time_t expanded{};
        double unix_seconds = 0.0;
        if (ref_time.val > 0
            && cef_time_from_basetime(ref_time, &expanded) != 0
            && cef_time_to_doublet(&expanded, &unix_seconds) != 0) {
            const int64_t cookie_ms = static_cast<int64_t>(unix_seconds * 1000.0);
            if (cookie_ms >= since_unix_ms_) {
                deleteCookie = true;
            }
        } else {
            // If creation timestamp is unavailable, delete conservatively when clearing recent cookies.
            deleteCookie = true;
        }
        return true;
    }

private:
    int64_t since_unix_ms_;
    IMPLEMENT_REFCOUNTING(PrismSinceTimeCookieDeleteVisitor);
};

class PrismEmbeddedDevToolsClient final : public CefClient,
                                          public CefLifeSpanHandler {
public:
    PrismEmbeddedDevToolsClient(
        std::weak_ptr<PrismCefHostState> host_state,
        NSView *container_view
    ) : host_state_(std::move(host_state)),
        container_view_(container_view) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

    void OnAfterCreated(CefRefPtr<CefBrowser> devtools_browser) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            if (devtools_browser != nullptr && devtools_browser->GetHost() != nullptr) {
                CefRefPtr<CefBrowser> captured = devtools_browser;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (captured != nullptr && captured->GetHost() != nullptr) {
                        captured->GetHost()->CloseBrowser(true);
                    }
                });
            }
            return;
        }
        bool is_chrome_runtime = false;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            state->embedded_devtools_browser = devtools_browser;
            is_chrome_runtime = state->uses_chrome_runtime;
        }
        state->embedded_devtools_open.store(true, std::memory_order_release);

        if (is_chrome_runtime) {
            const std::weak_ptr<PrismCefHostState> weak_state = state;
            dispatch_async(dispatch_get_main_queue(), ^{
                const auto locked = weak_state.lock();
                if (!locked || locked->torn_down.load(std::memory_order_acquire)) {
                    return;
                }
                PrismEmbeddedDevToolsWindowTracker *tracker = nil;
                {
                    std::lock_guard<std::mutex> lock(locked->state_mutex);
                    tracker = locked->embedded_devtools_window_tracker;
                }
                if (tracker != nil) {
                    [tracker syncFrame];
                }
            });
            return;
        }

        __weak NSView *weakContainer = container_view_;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSView *container = weakContainer;
            if (container == nil || devtools_browser == nullptr
                || devtools_browser->GetHost() == nullptr) {
                return;
            }
            CefWindowHandle handle = devtools_browser->GetHost()->GetWindowHandle();
            NSView *dtView = (handle != nullptr) ? CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(handle) : nil;
            if (dtView != nil) {
                dtView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                if (container.bounds.size.width > 0.0 && container.bounds.size.height > 0.0) {
                    dtView.frame = container.bounds;
                }
            }
        });
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> devtools_browser) override {
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        CefRefPtr<CefBrowser> current_dt_browser;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            current_dt_browser = state->embedded_devtools_browser;
        }
        const bool should_clear =
            (current_dt_browser == nullptr)
            || (devtools_browser == nullptr)
            || current_dt_browser->IsSame(devtools_browser);
        if (!should_clear) {
            return;
        }
        CefRefPtr<CefBrowser> dt_browser_to_release;
        CefRefPtr<CefClient> dt_client_to_release;
        CefRefPtr<CefWindow> dt_window_to_release;
        PrismEmbeddedDevToolsWindowTracker *tracker_to_detach = nil;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            if (state->embedded_devtools_browser.get() == current_dt_browser.get()) {
                dt_browser_to_release = std::move(state->embedded_devtools_browser);
                dt_client_to_release = std::move(state->embedded_devtools_client);
                dt_window_to_release = std::move(state->embedded_devtools_cef_window);
                state->embedded_devtools_container_view = nil;
                tracker_to_detach = state->embedded_devtools_window_tracker;
                state->embedded_devtools_window_tracker = nil;
                state->embedded_devtools_open.store(false, std::memory_order_release);
            }
        }
        dt_browser_to_release = nullptr;
        dt_client_to_release = nullptr;
        dt_window_to_release = nullptr;
        if (tracker_to_detach != nil) {
            if ([NSThread isMainThread]) {
                [tracker_to_detach detach];
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [tracker_to_detach detach];
                });
            }
        }
    }

private:
    std::weak_ptr<PrismCefHostState> host_state_;
    __weak NSView *container_view_;
    IMPLEMENT_REFCOUNTING(PrismEmbeddedDevToolsClient);
};

std::string strip_menu_mnemonic(const std::string &raw) {
    std::string out;
    out.reserve(raw.size());
    for (size_t i = 0; i < raw.size(); ++i) {
        if (raw[i] == '&') {
            if (i + 1 < raw.size() && raw[i + 1] == '&') {
                out.push_back('&');
                ++i;
            }
            continue;
        }
        out.push_back(raw[i]);
    }
    return out;
}

bool is_extension_menu_command_id(int command_id) noexcept {
    // Chromium `IDC_EXTENSIONS_CONTEXT_CUSTOM_FIRST..LAST` (49000..49999) plus CEF custom/user ranges.
    if (command_id >= 49000 && command_id <= 49999) {
        return true;
    }
    if (command_id >= MENU_ID_USER_FIRST && command_id <= MENU_ID_USER_LAST) {
        return true;
    }
    if (command_id >= MENU_ID_CUSTOM_FIRST && command_id <= MENU_ID_CUSTOM_LAST) {
        return true;
    }
    return false;
}

bool submenu_contains_extension_items(CefRefPtr<CefMenuModel> model, int depth) {
    if (model == nullptr || depth > 6) {
        return false;
    }
    const size_t count = model->GetCount();
    for (size_t i = 0; i < count; ++i) {
        const cef_menu_item_type_t item_type = model->GetTypeAt(i);
        if (item_type == MENUITEMTYPE_SEPARATOR || item_type == MENUITEMTYPE_NONE) {
            continue;
        }
        const int cmd_id = model->GetCommandIdAt(i);
        if (is_extension_menu_command_id(cmd_id)) {
            return true;
        }
        if (item_type == MENUITEMTYPE_SUBMENU) {
            if (submenu_contains_extension_items(model->GetSubMenuAt(i), depth + 1)) {
                return true;
            }
        }
    }
    return false;
}

std::string serialize_extension_menu_model_json(
    CefRefPtr<CefMenuModel> model,
    bool inside_extension_subtree,
    int depth
) {
    if (model == nullptr || depth > 6) {
        return "[]";
    }
    std::string out = "[";
    bool first = true;
    const size_t count = model->GetCount();
    for (size_t i = 0; i < count; ++i) {
        if (!model->IsVisibleAt(i)) {
            continue;
        }
        const cef_menu_item_type_t item_type = model->GetTypeAt(i);
        if (item_type == MENUITEMTYPE_NONE) {
            continue;
        }
        if (item_type == MENUITEMTYPE_SEPARATOR) {
            if (!inside_extension_subtree) {
                continue;
            }
            if (!first) {
                out.push_back(',');
            }
            first = false;
            out += "{\"command_id\":-1,\"title\":\"\",\"type\":\"separator\",\"enabled\":false,\"checked\":false,\"children\":[]}";
            continue;
        }

        const int cmd_id = model->GetCommandIdAt(i);
        CefRefPtr<CefMenuModel> submenu =
            (item_type == MENUITEMTYPE_SUBMENU) ? model->GetSubMenuAt(i) : nullptr;
        const bool is_ext_item = inside_extension_subtree
            || is_extension_menu_command_id(cmd_id)
            || (submenu != nullptr && submenu_contains_extension_items(submenu, depth + 1));
        if (!is_ext_item) {
            continue;
        }

        const std::string title = strip_menu_mnemonic(model->GetLabelAt(i).ToString());
        const bool enabled = model->IsEnabledAt(i);
        const bool checked =
            (item_type == MENUITEMTYPE_CHECK || item_type == MENUITEMTYPE_RADIO)
                ? model->IsCheckedAt(i)
                : false;
        const char *type_str = "command";
        if (item_type == MENUITEMTYPE_SUBMENU) {
            type_str = "submenu";
        } else if (item_type == MENUITEMTYPE_CHECK) {
            type_str = "check";
        } else if (item_type == MENUITEMTYPE_RADIO) {
            type_str = "radio";
        }

        if (!first) {
            out.push_back(',');
        }
        first = false;
        out += "{\"command_id\":";
        out += std::to_string(cmd_id);
        out += ",\"title\":\"";
        out += json_escape_string(title);
        out += "\",\"type\":\"";
        out += type_str;
        out += "\",\"enabled\":";
        out += enabled ? "true" : "false";
        out += ",\"checked\":";
        out += checked ? "true" : "false";
        out += ",\"children\":";
        if (submenu != nullptr) {
            out += serialize_extension_menu_model_json(submenu, true, depth + 1);
        } else {
            out += "[]";
        }
        out.push_back('}');
    }
    out.push_back(']');
    return out;
}

void apply_font_sizes_to_context_on_ui(
    CefRefPtr<CefRequestContext> context,
    int32_t /*default_pt*/,
    int32_t /*minimum_pt*/
) {
    if (context == nullptr) {
        return;
    }
    // Keep Chromium's profile-wide `webkit.webprefs.*` at clean standard defaults (16 / 13 / 0)
    // so `chrome-extension://` popup panels (Bitwarden, Muse) and in-page extension overlay
    // iframes (`overlay/menu-list.html`) are NEVER blown up by a Blink-level `minimum_font_size`
    // or custom font override. User webpage typography & minimum font size preferences are
    // applied safely and reversibly to `http(s)` documents by `TypographyAndZoomApplier`.
    CefString error;
    if (context->CanSetPreference("webkit.webprefs.default_font_size")) {
        CefRefPtr<CefValue> val = CefValue::Create();
        val->SetInt(16);
        (void)context->SetPreference("webkit.webprefs.default_font_size", val, error);
    }
    if (context->CanSetPreference("webkit.webprefs.default_fixed_font_size")) {
        CefRefPtr<CefValue> val = CefValue::Create();
        val->SetInt(13);
        (void)context->SetPreference("webkit.webprefs.default_fixed_font_size", val, error);
    }
    if (context->CanSetPreference("webkit.webprefs.minimum_font_size")) {
        CefRefPtr<CefValue> val = CefValue::Create();
        val->SetInt(0);
        (void)context->SetPreference("webkit.webprefs.minimum_font_size", val, error);
    }
    if (context->CanSetPreference("webkit.webprefs.minimum_logical_font_size")) {
        CefRefPtr<CefValue> val = CefValue::Create();
        val->SetInt(0);
        (void)context->SetPreference("webkit.webprefs.minimum_logical_font_size", val, error);
    }
}

void apply_accept_languages_to_context_on_ui(
    CefRefPtr<CefRequestContext> context,
    const std::string &languages_csv
) {
    if (context == nullptr) {
        return;
    }
    const std::string effective = languages_csv.empty() ? "en-US,en" : languages_csv;
    // Update both Chromium Chrome-runtime `intl.selected_languages` and `intl.accept_languages`
    // so persisted `Default/Preferences`, `navigator.languages`, and HTTP requests stay in sync.
    if (context->CanSetPreference("intl.selected_languages")) {
        CefRefPtr<CefValue> selected = CefValue::Create();
        selected->SetString(effective);
        CefString selected_error;
        (void)context->SetPreference("intl.selected_languages", selected, selected_error);
    }
    if (context->CanSetPreference("intl.accept_languages")) {
        CefRefPtr<CefValue> value = CefValue::Create();
        value->SetString(effective);
        CefString error;
        (void)context->SetPreference("intl.accept_languages", value, error);
    }
}

/// Dedicated lightweight CEF client for genuine `window.open` / OAuth popups (such as Google Sign-In
/// `/gsi/transform`) so popup lifecycle callbacks never overwrite the parent tab's `PrismCefHostState`.
class PrismPopupCefClient final : public CefClient,
                                  public CefLifeSpanHandler,
                                  public CefDisplayHandler {
public:
    PrismPopupCefClient() = default;

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }

    bool OnBeforePopup(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        int /*popup_id*/,
        const CefString & /*target_url*/,
        const CefString & /*target_frame_name*/,
        WindowOpenDisposition /*target_disposition*/,
        bool /*user_gesture*/,
        const CefPopupFeatures & /*popupFeatures*/,
        CefWindowInfo & /*windowInfo*/,
        CefRefPtr<CefClient> &client,
        CefBrowserSettings &settings,
        CefRefPtr<CefDictionaryValue> & /*extra_info*/,
        bool * /*no_javascript_access*/
    ) override {
        settings.default_font_size = 16;
        settings.default_fixed_font_size = 13;
        settings.minimum_font_size = 0;
        settings.minimum_logical_font_size = 0;
        client = new PrismPopupCefClient();
        return false;
    }

    void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) override {
        if (browser == nullptr) {
            return;
        }
        CefRefPtr<CefBrowserView> browser_view = CefBrowserView::GetForBrowser(browser);
        if (browser_view != nullptr) {
            if (CefRefPtr<CefWindow> window = browser_view->GetWindow(); window != nullptr) {
                window->SetTitle(title);
            }
        }
    }

private:
    IMPLEMENT_REFCOUNTING(PrismPopupCefClient);
};

CefRefPtr<CefClient> make_prism_popup_cef_client() {
    return new PrismPopupCefClient();
}

class PrismCefClient final : public CefClient,
                             public CefContextMenuHandler,
                             public CefDisplayHandler,
                             public CefDownloadHandler,
                             public CefLifeSpanHandler,
                             public CefRequestHandler,
                             public CefLoadHandler {
public:
    explicit PrismCefClient(std::weak_ptr<PrismCefHostState> host_state)
        : host_state_(host_state),
          resource_handler_(new PrismCefResourceRequestHandler(host_state)),
          devtools_observer_(new PrismCefDevToolsObserver(host_state)) {}

    CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
    CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
    CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

    // MARK: CefContextMenuHandler

    void OnBeforeContextMenu(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefContextMenuParams> /*params*/,
        CefRefPtr<CefMenuModel> /*model*/
    ) override {
        // Preserve Chromium's populated menu model so MV3 extensions (e.g. Bitwarden) keep their
        // `chrome.contextMenus` entries and submenus intact for `RunContextMenu`.
    }

    bool RunContextMenu(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefContextMenuParams> params,
        CefRefPtr<CefMenuModel> model,
        CefRefPtr<CefRunContextMenuCallback> callback
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)
            || params == nullptr || callback == nullptr) {
            return false;
        }

        std::shared_ptr<const ContextMenuSlot> slot;
        {
            std::lock_guard<std::mutex> slock(state->state_mutex);
            slot = state->active_context_menu_slot;
        }
        if (!slot || slot->callback == nullptr) {
            return false;
        }

        const int x = params->GetXCoord();
        const int y = params->GetYCoord();
        const std::string page_url = params->GetPageUrl().ToString();
        const std::string frame_url = params->GetFrameUrl().ToString();
        const std::string link_url = params->GetLinkUrl().ToString();
        const std::string unfiltered_link_url = params->GetUnfilteredLinkUrl().ToString();
        const std::string source_url = params->GetSourceUrl().ToString();
        const bool has_image = params->HasImageContents()
            || params->GetMediaType() == CM_MEDIATYPE_IMAGE;
        const std::string selection_text = params->GetSelectionText().ToString();
        const bool is_editable = params->IsEditable();
        const bool can_go_back = (browser != nullptr) ? browser->CanGoBack() : false;
        const bool can_go_forward = (browser != nullptr) ? browser->CanGoForward() : false;
        const std::string ext_items_json =
            serialize_extension_menu_model_json(model, false, 0);

        std::string page_title;
        {
            std::lock_guard<std::mutex> slock(state->state_mutex);
            page_title = state->current_title;
        }

        std::string payload;
        payload.reserve(512 + page_url.size() + link_url.size() + source_url.size()
                        + selection_text.size() + ext_items_json.size());
        payload += "{\"x\":";
        payload += std::to_string(x);
        payload += ",\"y\":";
        payload += std::to_string(y);
        payload += ",\"page_url\":\"";
        payload += json_escape_string(page_url);
        payload += "\",\"page_title\":\"";
        payload += json_escape_string(page_title);
        payload += "\",\"frame_url\":\"";
        payload += json_escape_string(frame_url);
        payload += "\",\"link_url\":\"";
        payload += json_escape_string(!link_url.empty() ? link_url : unfiltered_link_url);
        payload += "\",\"media_source_url\":\"";
        payload += json_escape_string(source_url);
        payload += "\",\"has_image_contents\":";
        payload += has_image ? "true" : "false";
        payload += ",\"selection_text\":\"";
        payload += json_escape_string(selection_text);
        payload += "\",\"is_editable\":";
        payload += is_editable ? "true" : "false";
        payload += ",\"can_go_back\":";
        payload += can_go_back ? "true" : "false";
        payload += ",\"can_go_forward\":";
        payload += can_go_forward ? "true" : "false";
        payload += ",\"extension_items\":";
        payload += ext_items_json;
        payload.push_back('}');

        // Cancel any superseded pending menu for this host before issuing a new token.
        cancel_pending_context_menus_for_state(state.get());

        const uint64_t token = g_next_context_menu_token.fetch_add(1, std::memory_order_acq_rel);
        {
            std::lock_guard<std::mutex> mlock(g_context_menu_mutex);
            PendingContextMenuEntry entry;
            entry.owner_state = state.get();
            entry.cef_callback = callback;
            g_pending_context_menus[token] = std::move(entry);
        }

        const std::weak_ptr<PrismCefHostState> weak_state = state;
        std::string payload_copy = std::move(payload);
        dispatch_async(dispatch_get_main_queue(), ^{
            const auto locked_state = weak_state.lock();
            if (!locked_state || locked_state->torn_down.load(std::memory_order_acquire)) {
                prism_cef_context_menu_cancel(token);
                return;
            }
            std::lock_guard<std::mutex> dispatch_lock(locked_state->context_menu_dispatch_mutex);
            PrismCefHostHandle *public_handle =
                locked_state->public_handle.load(std::memory_order_acquire);
            std::shared_ptr<const ContextMenuSlot> active_slot;
            {
                std::lock_guard<std::mutex> slock(locked_state->state_mutex);
                if (!locked_state->torn_down.load(std::memory_order_acquire)) {
                    active_slot = locked_state->active_context_menu_slot;
                }
            }
            if (public_handle == nullptr || !active_slot || active_slot->callback == nullptr) {
                prism_cef_context_menu_cancel(token);
                return;
            }
            active_slot->callback(
                public_handle,
                token,
                payload_copy.c_str(),
                active_slot->context
            );
        });
        return true;
    }

    bool OnContextMenuCommand(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefContextMenuParams> /*params*/,
        int /*command_id*/,
        EventFlags /*event_flags*/
    ) override {
        // Return false so Chromium executes extension & built-in command IDs natively.
        return false;
    }

    void OnContextMenuDismissed(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/
    ) override {
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        std::lock_guard<std::mutex> lock(g_context_menu_mutex);
        for (auto it = g_pending_context_menus.begin(); it != g_pending_context_menus.end();) {
            if (it->second.owner_state == state.get()) {
                it = g_pending_context_menus.erase(it);
            } else {
                ++it;
            }
        }
    }

    // MARK: CefDownloadHandler

    bool OnBeforeDownload(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefDownloadItem> download_item,
        const CefString &suggested_name,
        CefRefPtr<CefBeforeDownloadCallback> callback
    ) override {
        if (callback == nullptr) {
            return false;
        }

        const PrismCefDownloadSnapshot snapshot = fill_download_snapshot(download_item, &suggested_name);

        PrismCefBeforeDownloadCallback before_cb = nullptr;
        void *cb_ctx = nullptr;
        {
            std::lock_guard<std::mutex> lock(g_download_callback_mutex);
            before_cb = g_before_download_callback;
            cb_ctx = g_download_callback_context;
        }

        std::string target_path;
        bool show_dialog = false;
        if (before_cb != nullptr) {
            char path_buf[2048];
            path_buf[0] = '\0';
            bool requested_dialog = false;
            const bool handled = before_cb(
                &snapshot,
                path_buf,
                sizeof(path_buf),
                &requested_dialog,
                cb_ctx
            );
            path_buf[sizeof(path_buf) - 1] = '\0';
            if (handled) {
                target_path = path_buf;
                show_dialog = requested_dialog;
            }
        }

        if (target_path.empty()) {
            target_path = build_default_download_path(snapshot.suggested_name);
        }

        callback->Continue(target_path, show_dialog);
        return true;
    }

    void OnDownloadUpdated(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefDownloadItem> download_item,
        CefRefPtr<CefDownloadItemCallback> callback
    ) override {
        if (download_item == nullptr || !download_item->IsValid()) {
            return;
        }

        const uint32_t download_id = download_item->GetId();
        bool should_cancel = false;
        {
            std::lock_guard<std::mutex> lock(g_pending_cancel_downloads_mutex);
            auto it = g_pending_cancel_download_ids.find(download_id);
            if (it != g_pending_cancel_download_ids.end()) {
                should_cancel = true;
                g_pending_cancel_download_ids.erase(it);
            }
        }

        const bool is_terminal = download_item->IsComplete() || download_item->IsCanceled();
        if (should_cancel && callback != nullptr) {
            callback->Cancel();
            std::lock_guard<std::mutex> lock(g_active_download_callbacks_mutex);
            g_active_download_callbacks.erase(download_id);
        } else {
            std::lock_guard<std::mutex> lock(g_active_download_callbacks_mutex);
            if (is_terminal) {
                g_active_download_callbacks.erase(download_id);
            } else if (callback != nullptr) {
                g_active_download_callbacks[download_id] = callback;
            }
        }

        PrismCefDownloadSnapshot snapshot = fill_download_snapshot(download_item, nullptr);
        if (should_cancel && !snapshot.is_complete) {
            snapshot.is_in_progress = false;
            snapshot.is_canceled = true;
        }

        bool has_observer = false;
        {
            std::lock_guard<std::mutex> lock(g_download_callback_mutex);
            has_observer = (g_download_updated_callback != nullptr);
        }
        if (!has_observer) {
            return;
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_shutting_down.load(std::memory_order_acquire)) {
                return;
            }
            PrismCefDownloadUpdatedCallback updated_cb = nullptr;
            void *cb_ctx = nullptr;
            {
                std::lock_guard<std::mutex> lock(g_download_callback_mutex);
                updated_cb = g_download_updated_callback;
                cb_ctx = g_download_callback_context;
            }
            if (updated_cb != nullptr) {
                updated_cb(&snapshot, cb_ctx);
            }
        });
    }

    CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        CefRefPtr<CefRequest> /*request*/,
        bool /*is_navigation*/,
        bool /*is_download*/,
        const CefString & /*request_initiator*/,
        bool & /*disable_default_handling*/
    ) override {
        return resource_handler_;
    }

    // MARK: CefLifeSpanHandler

    static bool should_preserve_native_opener_popup(
        const std::string &url,
        WindowOpenDisposition target_disposition,
        const CefPopupFeatures &popupFeatures
    ) {
        if (target_disposition == CEF_WOD_NEW_POPUP) {
            return true;
        }
        if (popupFeatures.widthSet != 0 || popupFeatures.heightSet != 0) {
            return true;
        }
        std::string lower = url;
        std::transform(lower.begin(), lower.end(), lower.begin(), [](unsigned char c) {
            return static_cast<char>(std::tolower(c));
        });
        static const char *kOAuthPopupMarkers[] = {
            "accounts.google.com/",
            "appleid.apple.com/",
            "login.microsoftonline.com/",
            "login.live.com/",
            "access.line.me/",
            "facebook.com/dialog/oauth",
            "github.com/login/oauth",
            "/gsi/",
            "/oauth",
            "/authorize",
        };
        for (const char *marker : kOAuthPopupMarkers) {
            if (lower.find(marker) != std::string::npos) {
                return true;
            }
        }
        return false;
    }

    bool OnBeforePopup(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> /*frame*/,
        int /*popup_id*/,
        const CefString &target_url,
        const CefString & /*target_frame_name*/,
        WindowOpenDisposition target_disposition,
        bool /*user_gesture*/,
        const CefPopupFeatures &popupFeatures,
        CefWindowInfo &windowInfo,
        CefRefPtr<CefClient> &client,
        CefBrowserSettings &settings,
        CefRefPtr<CefDictionaryValue> & /*extra_info*/,
        bool * /*no_javascript_access*/
    ) override {
        const std::string url = target_url.ToString();
        if (should_preserve_native_opener_popup(url, target_disposition, popupFeatures)) {
            // Preserve genuine CEF Chrome-runtime popup browser so `window.opener.postMessage`,
            // `window.close()`, and MV3 extensions (`chrome.tabs` / Bitwarden autofill) all work
            // for Google Sign-In (/gsi/transform), OAuth popups, and payment 3DS dialogs.
            // Keep clean Blink font baselines so in-page extension overlays never overflow.
            settings.default_font_size = 16;
            settings.default_fixed_font_size = 13;
            settings.minimum_font_size = 0;
            settings.minimum_logical_font_size = 0;
            windowInfo.runtime_style = CEF_RUNTIME_STYLE_CHROME;
            client = make_prism_popup_cef_client();
            return false;
        }
        if (!url.empty()) {
            const std::weak_ptr<PrismCefHostState> weak_state = host_state_;
            dispatch_async(dispatch_get_main_queue(), ^{
                const auto state = weak_state.lock();
                if (!state || state->torn_down.load(std::memory_order_acquire)) {
                    return;
                }
                notify_before_popup_state(state.get(), url.c_str());
            });
        }
        // Normal target=_blank links open in a managed Swift tab.
        return true;
    }

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        const auto state = host_state_.lock();
        if (!state || browser == nullptr) {
            return;
        }
        bool should_close = false;
        double pending_zoom = 0.0;
        bool pending_audio_muted = false;
        std::string pending_url;
        std::string created_url;
        bool pending_reload = false;
        bool is_chrome_runtime = false;
        CefRefPtr<CefBrowser> previous_browser;
        bool is_extension_popup = false;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            if (state->torn_down.load(std::memory_order_acquire)) {
                should_close = true;
            } else {
                previous_browser = std::move(state->cef_browser);
                state->cef_browser = browser;
                state->has_live_browser = true;
                is_chrome_runtime = state->uses_chrome_runtime;
                is_extension_popup = state->is_extension_popup_host;
                pending_zoom = is_extension_popup ? 0.0 : state->zoom_level;
                pending_audio_muted = state->audio_muted;
                pending_url = std::move(state->pending_live_url);
                state->pending_live_url.clear();
                created_url = state->created_initial_url;
                pending_reload = state->pending_live_reload;
                state->pending_live_reload = false;
            }
        }
        previous_browser = nullptr;
        if (should_close) {
            if (browser->GetHost() != nullptr) {
                browser->GetHost()->CloseBrowser(true);
            }
            return;
        }
        if (browser->GetHost() != nullptr && devtools_observer_ != nullptr) {
            CefRefPtr<CefRegistration> registration =
                browser->GetHost()->AddDevToolsMessageObserver(devtools_observer_);
            CefRefPtr<CefRegistration> stale_registration;
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                if (!state->torn_down.load(std::memory_order_acquire)
                    && state->cef_browser.get() == browser.get()) {
                    stale_registration = std::move(state->devtools_registration);
                    state->devtools_registration = std::move(registration);
                } else {
                    stale_registration = std::move(registration);
                }
            }
            stale_registration = nullptr;
        }
        if (browser->GetHost() != nullptr) {
            if (is_extension_popup) {
                browser->GetHost()->SetZoomLevel(0.0);
            } else if (pending_zoom != 0.0) {
                browser->GetHost()->SetZoomLevel(pending_zoom);
            }
        }
        if (browser->GetHost() != nullptr && pending_audio_muted) {
            browser->GetHost()->SetAudioMuted(true);
        }
        if (!pending_url.empty() && (pending_url != created_url || pending_reload)) {
            if (is_chrome_runtime) {
                // Defer initial Chrome-runtime navigation out of synchronous `AddChildView` /
                // `OnWindowCreated` so Chromium's Browser/TabStrip/WebRequest proxy finishes
                // wiring before the first `http(s)` navigation is dispatched.
                const std::weak_ptr<PrismCefHostState> weak_nav_state = host_state_;
                const uint64_t nav_gen =
                    state->navigation_generation.fetch_add(1, std::memory_order_acq_rel) + 1;
                state->navigation_received_activity.store(false, std::memory_order_release);
                std::string deferred_url = pending_url;
                CefRefPtr<CefBrowser> nav_browser = browser;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (g_shutting_down.load(std::memory_order_acquire)) {
                        return;
                    }
                    const auto live_state = weak_nav_state.lock();
                    if (!live_state || live_state->torn_down.load(std::memory_order_acquire)) {
                        return;
                    }
                    if (live_state->navigation_generation.load(std::memory_order_acquire) != nav_gen) {
                        return;
                    }
                    if (nav_browser != nullptr && nav_browser->GetMainFrame() != nullptr) {
                        nav_browser->GetMainFrame()->LoadURL(deferred_url);
                        schedule_chrome_runtime_cold_navigation_watchdog(
                            weak_nav_state,
                            deferred_url,
                            nav_gen
                        );
                    }
                });
            } else if (CefRefPtr<CefFrame> main_frame = browser->GetMainFrame(); main_frame != nullptr) {
                main_frame->LoadURL(pending_url);
            }
        } else if (pending_reload) {
            browser->Reload();
        }

        const std::weak_ptr<PrismCefHostState> weak_state = host_state_;
        CefRefPtr<CefBrowser> captured_browser = browser;
        dispatch_async(dispatch_get_main_queue(), ^{
            const auto live_state = weak_state.lock();
            if (!live_state || live_state->torn_down.load(std::memory_order_acquire)) {
                return;
            }
            PrismCefHostView *view = nil;
            bool is_chrome_runtime = false;
            {
                std::lock_guard<std::mutex> lock(live_state->state_mutex);
                view = live_state->host_view;
                is_chrome_runtime = live_state->uses_chrome_runtime;
            }
            if (view != nil && captured_browser->GetHost() != nullptr) {
                CefWindowHandle win_handle = captured_browser->GetHost()->GetWindowHandle();
                if (is_chrome_runtime) {
                    id rawObj = (win_handle != nullptr) ? (__bridge id)win_handle : nil;
                    NSWindow *chromeWin = nil;
                    if ([rawObj isKindOfClass:[NSWindow class]]) {
                        chromeWin = (NSWindow *)rawObj;
                    } else if ([rawObj isKindOfClass:[NSView class]]) {
                        chromeWin = ((NSView *)rawObj).window;
                    }
                    if (chromeWin != nil) {
                        [view attachChromeChildWindow:chromeWin];
                    }
                } else {
                    NSView *cefView =
                        (win_handle != nullptr) ? CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(win_handle) : nil;
                    [view attachCefBrowserView:cefView];
                }
            }
        });
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> /*browser*/) override {
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        CefRefPtr<CefRegistration> reg_to_release;
        CefRefPtr<CefBrowser> browser_to_release;
        CefRefPtr<CefBrowserView> browser_view_to_release;
        CefRefPtr<CefWindow> window_to_release;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            reg_to_release = std::move(state->devtools_registration);
            browser_to_release = std::move(state->cef_browser);
            browser_view_to_release = std::move(state->cef_browser_view);
            window_to_release = std::move(state->cef_window);
            state->has_live_browser = false;
        }
        reg_to_release = nullptr;
        browser_to_release = nullptr;
        browser_view_to_release = nullptr;
        window_to_release = nullptr;
    }

    // MARK: CefDisplayHandler

    void OnAddressChange(
        CefRefPtr<CefBrowser> /*browser*/,
        CefRefPtr<CefFrame> frame,
        const CefString &url
    ) override {
        if (frame == nullptr || !frame->IsMain()) {
            return;
        }
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        const std::string url_str = url.ToString();
        notify_address_change_state(state.get(), url_str.c_str(), true);
    }

    void OnTitleChange(
        CefRefPtr<CefBrowser> /*browser*/,
        const CefString &title
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        const std::string title_str = title.ToString();
        notify_title_change_state(state.get(), title_str.c_str(), true);
    }

    void OnFaviconURLChange(
        CefRefPtr<CefBrowser> browser,
        const std::vector<CefString> &icon_urls
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        std::string committed_frame_url;
        if (browser != nullptr) {
            CefRefPtr<CefFrame> main_frame = browser->GetMainFrame();
            if (main_frame != nullptr) {
                committed_frame_url = main_frame->GetURL().ToString();
            }
        }
        if (!committed_frame_url.empty()) {
            std::string expected_url;
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                expected_url = state->current_url;
            }
            if (!expected_url.empty()
                && urls_have_different_origin(committed_frame_url, expected_url)) {
                // Drop late favicon callback emitted by the previous origin before navigation commits.
                return;
            }
        }
        std::string raster_url;
        std::string non_svg_url;
        std::string first_url;
        for (const CefString &candidate : icon_urls) {
            const std::string s = candidate.ToString();
            if (s.empty()) {
                continue;
            }
            if (first_url.empty()) {
                first_url = s;
            }
            if (raster_url.empty() && is_preferred_raster_favicon_url(s)) {
                raster_url = s;
                break;
            }
            if (non_svg_url.empty() && !is_svg_favicon_url(s)) {
                non_svg_url = s;
            }
        }
        const std::string &chosen =
            !raster_url.empty() ? raster_url : (!non_svg_url.empty() ? non_svg_url : first_url);
        notify_favicon_url_change_state(state.get(), chosen.c_str(), true);
    }

    bool OnConsoleMessage(
        CefRefPtr<CefBrowser> /*browser*/,
        cef_log_severity_t level,
        const CefString &message,
        const CefString &source,
        int line
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        PrismCefConsoleLogLevel prism_level = PrismCefConsoleLogLevelInfo;
        switch (level) {
            case LOGSEVERITY_VERBOSE:
                prism_level = PrismCefConsoleLogLevelVerbose;
                break;
            case LOGSEVERITY_WARNING:
                prism_level = PrismCefConsoleLogLevelWarning;
                break;
            case LOGSEVERITY_ERROR:
            case LOGSEVERITY_FATAL:
                prism_level = PrismCefConsoleLogLevelError;
                break;
            case LOGSEVERITY_DEFAULT:
            case LOGSEVERITY_INFO:
            case LOGSEVERITY_DISABLE:
            default:
                prism_level = PrismCefConsoleLogLevelInfo;
                break;
        }
        const std::string msg_str = message.ToString();
        const std::string src_str = source.ToString();
        return record_console_message_state(
            state.get(),
            prism_level,
            msg_str.c_str(),
            src_str.c_str(),
            static_cast<int32_t>(line)
        );
    }

    // MARK: CefLoadHandler

    void OnLoadingStateChange(
        CefRefPtr<CefBrowser> browser,
        bool isLoading,
        bool canGoBack,
        bool canGoForward
    ) override {
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        if (isLoading && browser != nullptr) {
            if (CefRefPtr<CefFrame> main_frame = browser->GetMainFrame(); main_frame != nullptr) {
                const std::string active_url = main_frame->GetURL().ToString();
                if (url_has_http_or_https_scheme(active_url)) {
                    state->navigation_received_activity.store(true, std::memory_order_release);
                }
            }
        }
        notify_loading_state_change_state(
            state.get(),
            isLoading,
            canGoBack,
            canGoForward,
            true
        );
    }

    void OnLoadStart(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        TransitionType /*transition_type*/
    ) override {
        if (frame == nullptr || !frame->IsMain()) {
            return;
        }
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        const std::string page_url = frame->GetURL().ToString();
        if (url_has_http_or_https_scheme(page_url)) {
            state->navigation_received_activity.store(true, std::memory_order_release);
        } else if (url_is_extension_or_devtools_scheme(page_url.c_str())
                   && browser != nullptr && browser->GetHost() != nullptr) {
            // Keep `chrome-extension://` and DevTools surfaces strictly at neutral 100% zoom
            // so user webpage zoom / font settings never distort extension panels or tabs.
            browser->GetHost()->SetZoomLevel(0.0);
        }
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            state->remodel_active = false;
            state->last_remodel_css.clear();
            state->last_remodel_script.clear();
        }
        (void)apply_extension_content_scripts_state(
            state.get(),
            page_url.c_str(),
            PrismCefContentScriptRunAtDocumentStart
        );
        std::string cws_ext_id;
        if (parse_chrome_web_store_url_str(page_url, cws_ext_id)) {
            (void)inject_cws_install_button_interceptor_state(state.get(), cws_ext_id);
        }
    }

    void OnLoadEnd(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        int httpStatusCode
    ) override {
        if (frame == nullptr || !frame->IsMain()) {
            return;
        }
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        const std::string page_url = frame->GetURL().ToString();
        if (url_has_http_or_https_scheme(page_url)) {
            state->navigation_received_activity.store(true, std::memory_order_release);
        } else if (url_is_extension_or_devtools_scheme(page_url.c_str())
                   && browser != nullptr && browser->GetHost() != nullptr) {
            // Keep `chrome-extension://` and DevTools surfaces strictly at neutral 100% zoom
            // so user webpage zoom / font settings never distort extension panels or tabs.
            browser->GetHost()->SetZoomLevel(0.0);
        }
        notify_load_end_state(state.get(), page_url.c_str(), httpStatusCode);
        if (browser != nullptr && !browser->IsLoading()) {
            bool still_marked_loading = false;
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                still_marked_loading = state->is_loading;
            }
            if (still_marked_loading) {
                notify_loading_state_change_state(
                    state.get(),
                    false,
                    browser->CanGoBack(),
                    browser->CanGoForward(),
                    true
                );
            }
        }
    }

    void OnLoadError(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        ErrorCode errorCode,
        const CefString &errorText,
        const CefString &failedUrl
    ) override {
        if (errorCode == ERR_ABORTED) {
            return;
        }
        const std::string error_text = errorText.ToString();
        const std::string failed_url = failedUrl.ToString();
        const std::string sanitized_failed_url = sanitize_url_for_network_debug(failed_url);
        std::fprintf(
            stderr,
            "[PrismCefBridge] OnLoadError errorCode=%d errorText=%s url=%s\n",
            static_cast<int>(errorCode),
            error_text.c_str(),
            sanitized_failed_url.c_str()
        );
        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        state->navigation_received_activity.store(true, std::memory_order_release);
        const char *res_type = (frame == nullptr || frame->IsMain()) ? "main_frame" : "sub_frame";
        const std::string combined_err = error_text.empty()
            ? ("CEF_ERR_" + std::to_string(static_cast<int>(errorCode)))
            : error_text;
        (void)record_failed_network_request_state(
            state.get(),
            "GET",
            failed_url.c_str(),
            res_type,
            0,
            combined_err.c_str()
        );
        if (frame != nullptr && !frame->IsMain()) {
            return;
        }
        bool can_back = false;
        bool can_forward = false;
        if (browser != nullptr) {
            can_back = browser->CanGoBack();
            can_forward = browser->CanGoForward();
        } else {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            can_back = state->has_live_browser ? state->live_can_go_back : state->local_can_go_back_locked();
            can_forward = state->has_live_browser ? state->live_can_go_forward : state->local_can_go_forward_locked();
        }
        notify_loading_state_change_state(state.get(), false, can_back, can_forward, true);
    }

private:
    const std::weak_ptr<PrismCefHostState> host_state_;
    CefRefPtr<PrismCefResourceRequestHandler> resource_handler_;
    CefRefPtr<PrismCefDevToolsObserver> devtools_observer_;
    IMPLEMENT_REFCOUNTING(PrismCefClient);
};

CefRefPtr<PrismCefApp> g_cef_app;

class PrismPopupWindowDelegate final : public CefWindowDelegate {
public:
    explicit PrismPopupWindowDelegate(CefRefPtr<CefBrowserView> browser_view)
        : browser_view_(std::move(browser_view)) {}

    ~PrismPopupWindowDelegate() override {
        unregister_key_observer();
    }

    cef_runtime_style_t GetWindowRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

    void OnWindowCreated(CefRefPtr<CefWindow> window) override {
        if (window == nullptr || browser_view_ == nullptr) {
            return;
        }
        window->AddChildView(browser_view_);
        // Tag the native NSWindow BEFORE `window->Show()` so Prism's AppKit rogue-window
        // guard recognizes this legitimate OAuth/window.open popup and never suppresses it.
        CefWindowHandle win_handle = window->GetWindowHandle();
        id rawObj = (win_handle != nullptr) ? (__bridge id)win_handle : nil;
        NSWindow *popupNSWindow = nil;
        if ([rawObj isKindOfClass:[NSWindow class]]) {
            popupNSWindow = (NSWindow *)rawObj;
        } else if ([rawObj isKindOfClass:[NSView class]]) {
            popupNSWindow = ((NSView *)rawObj).window;
        }
        if (popupNSWindow != nil) {
            popupNSWindow.identifier = @"com.projectprism.cef.managed-oauth-popup";
            auto observer_state = std::make_shared<PopupKeyObserverState>();
            observer_state->window = window;
            observer_state->browser_view = browser_view_;
            observer_state_ = observer_state;
            std::weak_ptr<PopupKeyObserverState> weak_obs = observer_state;
            // Whenever the user clicks back into this OAuth popup window, ensure Chromium's
            // `CefWindow::Activate()` and `BrowserList::GetLastActive()` stay synchronized
            // so MV3 extensions (`chrome.tabs.query({active:true, currentWindow:true})`, e.g.
            // Bitwarden inline autofill) always resolve this popup tab as the live target tab.
            key_observer_token_ = [[NSNotificationCenter defaultCenter]
                addObserverForName:NSWindowDidBecomeKeyNotification
                            object:popupNSWindow
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification * _Nonnull note) {
                            (void)note;
                            if (g_shutting_down.load(std::memory_order_acquire)) {
                                return;
                            }
                            const auto locked = weak_obs.lock();
                            if (!locked || locked->destroyed.load(std::memory_order_acquire)) {
                                return;
                            }
                            CefRefPtr<CefWindow> live_win = locked->window;
                            CefRefPtr<CefBrowserView> live_bv = locked->browser_view;
                            if (live_win != nullptr && !live_win->IsClosed()) {
                                if (!live_win->IsActive()) {
                                    live_win->Activate();
                                }
                                if (live_bv != nullptr) {
                                    if (CefRefPtr<CefBrowser> b = live_bv->GetBrowser();
                                        b != nullptr && b->GetHost() != nullptr) {
                                        b->GetHost()->SetFocus(true);
                                    }
                                }
                            }
                        }];
        }
        window->CenterWindow(CefSize(520, 660));
        window->Show();
        window->Activate();
        browser_view_->RequestFocus();
    }

    void OnWindowDestroyed(CefRefPtr<CefWindow> /*window*/) override {
        unregister_key_observer();
        browser_view_ = nullptr;
    }

    bool CanClose(CefRefPtr<CefWindow> /*window*/) override {
        CefRefPtr<CefBrowser> browser =
            (browser_view_ != nullptr) ? browser_view_->GetBrowser() : nullptr;
        if (browser != nullptr) {
            return browser->GetHost()->TryCloseBrowser();
        }
        return true;
    }

    CefSize GetPreferredSize(CefRefPtr<CefView> /*view*/) override {
        return CefSize(520, 660);
    }

private:
    struct PopupKeyObserverState {
        std::atomic<bool> destroyed{false};
        CefRefPtr<CefWindow> window;
        CefRefPtr<CefBrowserView> browser_view;
    };

    void unregister_key_observer() {
        if (observer_state_) {
            observer_state_->destroyed.store(true, std::memory_order_release);
            observer_state_->window = nullptr;
            observer_state_->browser_view = nullptr;
            observer_state_.reset();
        }
        if (key_observer_token_ != nil) {
            [[NSNotificationCenter defaultCenter] removeObserver:key_observer_token_];
            key_observer_token_ = nil;
        }
    }

    CefRefPtr<CefBrowserView> browser_view_;
    std::shared_ptr<PopupKeyObserverState> observer_state_;
    id<NSObject> __strong key_observer_token_{nil};
    IMPLEMENT_REFCOUNTING(PrismPopupWindowDelegate);
};

class PrismPopupBrowserViewDelegate final : public CefBrowserViewDelegate {
public:
    PrismPopupBrowserViewDelegate() = default;

    cef_runtime_style_t GetBrowserRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

    ChromeToolbarType GetChromeToolbarType(CefRefPtr<CefBrowserView> /*browser_view*/) override {
        return CEF_CTT_LOCATION;
    }

    CefRefPtr<CefBrowserViewDelegate> GetDelegateForPopupBrowserView(
        CefRefPtr<CefBrowserView> /*browser_view*/,
        const CefBrowserSettings & /*settings*/,
        CefRefPtr<CefClient> /*client*/,
        bool /*is_devtools*/
    ) override {
        return this;
    }

    bool OnPopupBrowserViewCreated(
        CefRefPtr<CefBrowserView> /*browser_view*/,
        CefRefPtr<CefBrowserView> popup_browser_view,
        bool /*is_devtools*/
    ) override {
        if (popup_browser_view == nullptr) {
            return false;
        }
        CefWindow::CreateTopLevelWindow(new PrismPopupWindowDelegate(popup_browser_view));
        return true;
    }

private:
    IMPLEMENT_REFCOUNTING(PrismPopupBrowserViewDelegate);
};

class PrismEmbeddedDevToolsBrowserViewDelegate final : public CefBrowserViewDelegate {
public:
    PrismEmbeddedDevToolsBrowserViewDelegate() = default;

    cef_runtime_style_t GetBrowserRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

    ChromeToolbarType GetChromeToolbarType(CefRefPtr<CefBrowserView> /*browser_view*/) override {
        // Pure DevTools UI with zero Chrome location/toolbar chrome.
        return CEF_CTT_NONE;
    }

private:
    IMPLEMENT_REFCOUNTING(PrismEmbeddedDevToolsBrowserViewDelegate);
};

class PrismEmbeddedDevToolsWindowDelegate final : public CefWindowDelegate {
public:
    PrismEmbeddedDevToolsWindowDelegate(
        std::weak_ptr<PrismCefHostState> host_state,
        CefRefPtr<CefBrowserView> browser_view,
        CefRect initial_bounds
    )
        : host_state_(std::move(host_state)),
          browser_view_(std::move(browser_view)),
          initial_bounds_(initial_bounds) {}

    void OnWindowCreated(CefRefPtr<CefWindow> window) override {
        if (window == nullptr || browser_view_ == nullptr) {
            return;
        }
        window->AddChildView(browser_view_);

        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            window->Close();
            return;
        }

        NSView *containerView = nil;
        PrismEmbeddedDevToolsWindowTracker *oldTracker = nil;
        CefRefPtr<CefBrowser> dt_browser = browser_view_->GetBrowser();
        CefRefPtr<CefWindow> old_dt_window;
        CefRefPtr<CefBrowser> old_dt_browser;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            containerView = state->embedded_devtools_container_view;
            old_dt_window = std::move(state->embedded_devtools_cef_window);
            state->embedded_devtools_cef_window = window;
            if (dt_browser != nullptr) {
                old_dt_browser = std::move(state->embedded_devtools_browser);
                state->embedded_devtools_browser = dt_browser;
            }
            oldTracker = state->embedded_devtools_window_tracker;
            state->embedded_devtools_window_tracker = nil;
        }
        old_dt_window = nullptr;
        old_dt_browser = nullptr;
        state->embedded_devtools_open.store(true, std::memory_order_release);

        if (oldTracker != nil) {
            [oldTracker detach];
        }

        CefWindowHandle win_handle = window->GetWindowHandle();
        id rawObj = (win_handle != nullptr) ? (__bridge id)win_handle : nil;
        NSWindow *dtNSWindow = nil;
        if ([rawObj isKindOfClass:[NSWindow class]]) {
            dtNSWindow = (NSWindow *)rawObj;
        } else if ([rawObj isKindOfClass:[NSView class]]) {
            dtNSWindow = ((NSView *)rawObj).window;
        }

        if (dtNSWindow != nil) {
            // Tag BEFORE `window->Show()` so PrismAppDelegate's AppKit rogue-window guard
            // whitelists this managed embedded DevTools child window and never suppresses it.
            dtNSWindow.identifier = @"com.projectprism.cef.managed-devtools";
            dtNSWindow.hasShadow = NO;
            dtNSWindow.opaque = YES;
            dtNSWindow.releasedWhenClosed = NO;

            // Pre-position to container's screen rect before first Show() to eliminate top-left flash.
            if (containerView != nil && containerView.window != nil
                && containerView.bounds.size.width > 1.0 && containerView.bounds.size.height > 1.0) {
                const NSRect rectInWin = [containerView convertRect:containerView.bounds toView:nil];
                const NSRect screenRect = [containerView.window convertRectToScreen:rectInWin];
                if (screenRect.size.width > 1.0 && screenRect.size.height > 1.0) {
                    [dtNSWindow setFrame:screenRect display:NO];
                }
            }
        }

        window->Show();

        if (dtNSWindow != nil && containerView != nil) {
            PrismEmbeddedDevToolsWindowTracker *tracker =
                [[PrismEmbeddedDevToolsWindowTracker alloc] init];
            const std::weak_ptr<PrismCefHostState> weak_state = state;
            tracker.onVisibilityChanged = ^(BOOL visible) {
                const auto locked = weak_state.lock();
                if (!locked || locked->torn_down.load(std::memory_order_acquire)) {
                    return;
                }
                CefRefPtr<CefWindow> dt_cef_win;
                {
                    std::lock_guard<std::mutex> lock(locked->state_mutex);
                    dt_cef_win = locked->embedded_devtools_cef_window;
                }
                if (dt_cef_win == nullptr) {
                    return;
                }
                if (visible) {
                    dt_cef_win->Show();
                } else {
                    dt_cef_win->Hide();
                }
            };
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                state->embedded_devtools_window_tracker = tracker;
            }
            [tracker attachDevToolsWindow:dtNSWindow toContainerView:containerView];
            // Re-sync on the next main run-loop turn after `DevToolsPanelController.onLayoutDidChange`
            // finishes resizing the parent split layout so DevTools locks flush into its final rect.
            __weak PrismEmbeddedDevToolsWindowTracker *weakTracker = tracker;
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakTracker syncFrame];
            });
        }
    }

    void OnWindowDestroyed(CefRefPtr<CefWindow> /*window*/) override {
        browser_view_ = nullptr;
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        CefRefPtr<CefWindow> dt_window_to_release;
        CefRefPtr<CefBrowser> dt_browser_to_release;
        CefRefPtr<CefClient> dt_client_to_release;
        PrismEmbeddedDevToolsWindowTracker *tracker_to_detach = nil;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            dt_window_to_release = std::move(state->embedded_devtools_cef_window);
            dt_browser_to_release = std::move(state->embedded_devtools_browser);
            dt_client_to_release = std::move(state->embedded_devtools_client);
            tracker_to_detach = state->embedded_devtools_window_tracker;
            state->embedded_devtools_window_tracker = nil;
        }
        dt_window_to_release = nullptr;
        dt_browser_to_release = nullptr;
        dt_client_to_release = nullptr;
        state->embedded_devtools_open.store(false, std::memory_order_release);
        if (tracker_to_detach != nil) {
            if ([NSThread isMainThread]) {
                [tracker_to_detach detach];
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [tracker_to_detach detach];
                });
            }
        }
    }

    bool CanClose(CefRefPtr<CefWindow> /*window*/) override {
        CefRefPtr<CefBrowser> browser =
            (browser_view_ != nullptr) ? browser_view_->GetBrowser() : nullptr;
        if (browser != nullptr) {
            return browser->GetHost()->TryCloseBrowser();
        }
        return true;
    }

    CefRect GetInitialBounds(CefRefPtr<CefWindow> /*window*/) override {
        return initial_bounds_;
    }

    bool IsFrameless(CefRefPtr<CefWindow> /*window*/) override {
        return true;
    }

    bool WithStandardWindowButtons(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanResize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanMaximize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanMinimize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    cef_runtime_style_t GetWindowRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

private:
    std::weak_ptr<PrismCefHostState> host_state_;
    CefRefPtr<CefBrowserView> browser_view_;
    CefRect initial_bounds_;
    IMPLEMENT_REFCOUNTING(PrismEmbeddedDevToolsWindowDelegate);
};

class PrismChromeBrowserViewDelegate final : public CefBrowserViewDelegate {
public:
    explicit PrismChromeBrowserViewDelegate(std::weak_ptr<PrismCefHostState> host_state)
        : host_state_(std::move(host_state)) {}

    cef_runtime_style_t GetBrowserRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

    ChromeToolbarType GetChromeToolbarType(CefRefPtr<CefBrowserView> /*browser_view*/) override {
        return CEF_CTT_NONE;
    }

    CefRefPtr<CefBrowserViewDelegate> GetDelegateForPopupBrowserView(
        CefRefPtr<CefBrowserView> /*browser_view*/,
        const CefBrowserSettings & /*settings*/,
        CefRefPtr<CefClient> /*client*/,
        bool is_devtools
    ) override {
        if (is_devtools) {
            const auto state = host_state_.lock();
            if (state && !state->torn_down.load(std::memory_order_acquire)) {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                if (state->embedded_devtools_container_view != nil) {
                    return new PrismEmbeddedDevToolsBrowserViewDelegate();
                }
            }
        }
        return new PrismPopupBrowserViewDelegate();
    }

    bool OnPopupBrowserViewCreated(
        CefRefPtr<CefBrowserView> /*browser_view*/,
        CefRefPtr<CefBrowserView> popup_browser_view,
        bool is_devtools
    ) override {
        if (popup_browser_view == nullptr) {
            return false;
        }
        if (is_devtools) {
            const auto state = host_state_.lock();
            if (state && !state->torn_down.load(std::memory_order_acquire)) {
                NSView *containerView = nil;
                int32_t w = 480;
                int32_t h = 680;
                {
                    std::lock_guard<std::mutex> lock(state->state_mutex);
                    containerView = state->embedded_devtools_container_view;
                    if (state->embedded_devtools_width > 0) {
                        w = state->embedded_devtools_width;
                    }
                    if (state->embedded_devtools_height > 0) {
                        h = state->embedded_devtools_height;
                    }
                }
                if (containerView != nil) {
                    CefRect initial_bounds(0, 0, std::max(w, 200), std::max(h, 120));
                    CefWindow::CreateTopLevelWindow(
                        new PrismEmbeddedDevToolsWindowDelegate(
                            host_state_,
                            popup_browser_view,
                            initial_bounds
                        )
                    );
                    return true;
                }
            }
        }
        CefWindow::CreateTopLevelWindow(new PrismPopupWindowDelegate(popup_browser_view));
        return true;
    }

private:
    std::weak_ptr<PrismCefHostState> host_state_;
    IMPLEMENT_REFCOUNTING(PrismChromeBrowserViewDelegate);
};

class PrismChromeWindowDelegate final : public CefWindowDelegate {
public:
    PrismChromeWindowDelegate(
        std::weak_ptr<PrismCefHostState> host_state,
        CefRefPtr<CefBrowserView> browser_view,
        CefRect initial_bounds
    )
        : host_state_(std::move(host_state)),
          browser_view_(std::move(browser_view)),
          initial_bounds_(initial_bounds) {}

    void OnWindowCreated(CefRefPtr<CefWindow> window) override {
        if (window == nullptr || browser_view_ == nullptr) {
            return;
        }
        window->AddChildView(browser_view_);

        const auto state = host_state_.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            window->Close();
            return;
        }

        PrismCefHostView *view = nil;
        bool is_extension_popup = false;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            state->cef_window = window;
            view = state->host_view;
            is_extension_popup = state->is_extension_popup_host;
        }

        CefWindowHandle win_handle = window->GetWindowHandle();
        id rawObj = (win_handle != nullptr) ? (__bridge id)win_handle : nil;
        NSWindow *chromeNSWindow = nil;
        if ([rawObj isKindOfClass:[NSWindow class]]) {
            chromeNSWindow = (NSWindow *)rawObj;
        } else if ([rawObj isKindOfClass:[NSView class]]) {
            chromeNSWindow = ((NSView *)rawObj).window;
        }
        if (chromeNSWindow != nil) {
            // Tag BEFORE `window->Show()` so PrismAppDelegate's AppKit unexpected-window guard
            // never misclassifies this legitimate embedded Chrome-runtime tab/extension-popup
            // window and closes it synchronously inside `NativeWidgetMac::Show()` (SIGTRAP).
            chromeNSWindow.identifier = is_extension_popup
                ? @"com.projectprism.cef.managed-extension-popup"
                : @"com.projectprism.cef.managed-chrome-tab";
            chromeNSWindow.hasShadow = NO;
            chromeNSWindow.opaque = YES;
            chromeNSWindow.releasedWhenClosed = NO;
            if (view != nil && view.window != nil) {
                chromeNSWindow.level = view.window.level;
            }
        }
        window->Show();
        if (view != nil && chromeNSWindow != nil) {
            const std::weak_ptr<PrismCefHostState> weak_state = state;
            view.onChromeChildVisibilityChanged = ^(BOOL visible, BOOL shouldActivate) {
                const auto locked = weak_state.lock();
                if (!locked || locked->torn_down.load(std::memory_order_acquire)) {
                    return;
                }
                CefRefPtr<CefWindow> cef_win;
                {
                    std::lock_guard<std::mutex> lock(locked->state_mutex);
                    cef_win = locked->cef_window;
                }
                if (cef_win == nullptr) {
                    return;
                }
                if (!visible) {
                    cef_win->Hide();
                    return;
                }
                // On macOS, `CefWindow::Show()` maps to `Widget::Show()` -> `[NSWindow makeKeyAndOrderFront:]`,
                // which steals focus and overwrites Chromium's `BrowserList::GetLastActive()`.
                // Only invoke `Show()` when currently hidden, and preserve any other active top-level
                // key window (e.g. an OAuth popup or native panel) when `shouldActivate` is NO.
                NSWindow *previousKeyWin = NSApp.keyWindow;
                if (!cef_win->IsVisible()) {
                    cef_win->Show();
                    if (!shouldActivate
                        && previousKeyWin != nil
                        && previousKeyWin != chromeNSWindow
                        && previousKeyWin.isVisible
                        && previousKeyWin.canBecomeKeyWindow) {
                        [previousKeyWin makeKeyWindow];
                    }
                }
                if (shouldActivate && !cef_win->IsActive()) {
                    cef_win->Activate();
                }
            };
            view.onChromeChildDidBecomeKey = ^{
                const auto locked = weak_state.lock();
                if (!locked || locked->torn_down.load(std::memory_order_acquire)) {
                    return;
                }
                CefRefPtr<CefWindow> cef_win;
                {
                    std::lock_guard<std::mutex> lock(locked->state_mutex);
                    cef_win = locked->cef_window;
                }
                // Keep Chromium's `BrowserList::GetLastActive()` locked onto this tab whenever
                // the user clicks into its borderless `chromeChildWindow`, so MV3 extensions
                // (`chrome.tabs.query({active: true, currentWindow: true})`) always match this tab.
                if (cef_win != nullptr && !cef_win->IsClosed() && !cef_win->IsActive()) {
                    cef_win->Activate();
                }
            };
            [view attachChromeChildWindow:chromeNSWindow];
            if (view.chromeChildWindowShown && !window->IsActive()) {
                NSWindow *parentWin = view.window;
                NSWindow *keyWin = NSApp.keyWindow;
                BOOL hasFloatingOverlay = NO;
                if (!is_extension_popup && parentWin != nil) {
                    for (NSWindow *child in parentWin.childWindows) {
                        if (child == chromeNSWindow || !child.isVisible) {
                            continue;
                        }
                        if (child.level > parentWin.level || [child isKindOfClass:[NSPanel class]]) {
                            hasFloatingOverlay = YES;
                            break;
                        }
                    }
                }
                const BOOL parentOrChildIsKey = (keyWin == parentWin || keyWin == chromeNSWindow);
                const BOOL nativeTextFieldHasFocus =
                    (keyWin == parentWin && [parentWin.firstResponder isKindOfClass:[NSTextView class]]);
                if (parentOrChildIsKey && !hasFloatingOverlay && !nativeTextFieldHasFocus) {
                    window->Activate();
                }
            }
        }
    }

    void OnWindowDestroyed(CefRefPtr<CefWindow> /*window*/) override {
        browser_view_ = nullptr;
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        CefRefPtr<CefWindow> window_to_release;
        CefRefPtr<CefBrowserView> browser_view_to_release;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            window_to_release = std::move(state->cef_window);
            browser_view_to_release = std::move(state->cef_browser_view);
        }
        window_to_release = nullptr;
        browser_view_to_release = nullptr;
    }

    bool CanClose(CefRefPtr<CefWindow> /*window*/) override {
        CefRefPtr<CefBrowser> browser =
            (browser_view_ != nullptr) ? browser_view_->GetBrowser() : nullptr;
        if (browser != nullptr) {
            return browser->GetHost()->TryCloseBrowser();
        }
        return true;
    }

    CefRect GetInitialBounds(CefRefPtr<CefWindow> /*window*/) override {
        return initial_bounds_;
    }

    bool IsFrameless(CefRefPtr<CefWindow> /*window*/) override {
        return true;
    }

    bool WithStandardWindowButtons(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanResize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanMaximize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    bool CanMinimize(CefRefPtr<CefWindow> /*window*/) override {
        return false;
    }

    cef_runtime_style_t GetWindowRuntimeStyle() override {
        return CEF_RUNTIME_STYLE_CHROME;
    }

private:
    std::weak_ptr<PrismCefHostState> host_state_;
    CefRefPtr<CefBrowserView> browser_view_;
    CefRect initial_bounds_;
    IMPLEMENT_REFCOUNTING(PrismChromeWindowDelegate);
};

void create_live_browser_if_ready(const std::shared_ptr<PrismCefHostState> &state) {
    if (!state || state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }
    if (![NSThread isMainThread]) {
        return;
    }

    PrismCefHostView *host_view = nil;
    CefRefPtr<PrismCefClient> client;
    std::string initial_url;
    int width = 1024;
    int height = 768;
    bool use_chrome_views = false;
    bool is_extension_popup_host = false;

    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)
            || state->live_browser_create_requested) {
            return;
        }
        host_view = state->ensure_view_main_thread_locked();
        if (host_view == nil) {
            return;
        }
        state->live_browser_create_requested = true;
        const char *chrome_views_env = std::getenv("PRISM_ENABLE_CHROME_VIEWS");
        // In CEF 156, `CEF_RUNTIME_STYLE_ALLOY` omits the Chrome Extension layer.
        // Both main tabs and `chrome-extension://` popup / side-panel hosts MUST run in
        // `CEF_RUNTIME_STYLE_CHROME` via CEF Views (`CefBrowserView` + frameless `CefWindow`)
        // so MV3 `chrome.runtime` / `chrome.storage` / `chrome.tabs` / `chrome.sidePanel` APIs
        // work 1:1 (e.g. Bitwarden & Muse from Meta). Allow explicit opt-out with =0.
        is_extension_popup_host = (state->target_kind == PrismCefTargetSidePanel)
            && has_ascii_prefix_ci(state->current_url.c_str(), "chrome-extension://");
        use_chrome_views = (state->target_kind == PrismCefTargetMainTab || is_extension_popup_host)
            && (chrome_views_env == nullptr || std::strcmp(chrome_views_env, "0") != 0);
        state->uses_chrome_runtime = use_chrome_views;
        state->is_extension_popup_host = is_extension_popup_host;
        client = new PrismCefClient(state);
        state->cef_client = client;
        initial_url = state->current_url;
        state->created_initial_url = initial_url;
        state->pending_live_url.clear();
        state->pending_live_reload = false;
        const NSRect bounds = host_view.bounds;
        width = static_cast<int>(bounds.size.width > 0.0 ? bounds.size.width : state->initial_width);
        height = static_cast<int>(bounds.size.height > 0.0 ? bounds.size.height : state->initial_height);
    }

    CefBrowserSettings browser_settings;
    browser_settings.background_color = CefColorSetARGB(0xFF, 0xFF, 0xFF, 0xFF);
    // Keep Blink's engine-level font settings at Chromium's clean baseline (16 / 13 / 0) for
    // every host so neither `chrome-extension://` popup panels (Bitwarden, Muse) nor cross-origin
    // extension overlay iframes embedded in webpages (`overlay/menu-list.html`) are ever blown up
    // by a Blink `minimum_font_size` floor. User webpage font size, minimum font size, and font
    // family settings are applied exclusively to `http(s)` documents via `TypographyAndZoomApplier`.
    browser_settings.default_font_size = 16;
    browser_settings.default_fixed_font_size = 13;
    browser_settings.minimum_font_size = 0;
    browser_settings.minimum_logical_font_size = 0;
    CefRefPtr<CefRequestContext> request_context = nullptr;
    if (state->is_incognito) {
        request_context = get_or_create_incognito_request_context();
        apply_all_staged_prefs_to_context_on_ui(request_context);
        apply_all_staged_incognito_prefs_to_context_on_ui(request_context);
    }

    if (use_chrome_views) {
        // Main tabs and `chrome-extension://` popup hosts use CEF Views with
        // `CEF_RUNTIME_STYLE_CHROME` + `CEF_CTT_NONE` hosted in a frameless borderless
        // `CefWindow` synchronized as a child `NSWindow` of `PrismCefHostView`.
        // Main http(s) tabs bootstrap with `"about:blank"` and dispatch the real `initial_url`
        // after `OnAfterCreated` so Chromium's `webRequest` extension proxy never stalls initial
        // cold-start navigation. Extension popup pages (`chrome-extension://`) load directly for
        // instant first paint without an `about:blank` flash.
        const bool defer_initial_url =
            !is_extension_popup_host && !initial_url.empty() && initial_url != "about:blank";
        const std::string bootstrap_url = defer_initial_url ? std::string("about:blank") : initial_url;
        if (defer_initial_url) {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            state->created_initial_url = "about:blank";
            state->pending_live_url = initial_url;
        }
        CefRefPtr<PrismChromeBrowserViewDelegate> bv_delegate =
            new PrismChromeBrowserViewDelegate(state);
        CefRefPtr<CefBrowserView> browser_view = CefBrowserView::CreateBrowserView(
            client,
            bootstrap_url,
            browser_settings,
            nullptr,
            request_context,
            bv_delegate
        );
        if (browser_view != nullptr) {
            {
                std::lock_guard<std::mutex> lock(state->state_mutex);
                state->cef_browser_view = browser_view;
            }
            CefRect initial_bounds(0, 0, std::max(width, 280), std::max(height, 200));
            CefRefPtr<PrismChromeWindowDelegate> win_delegate =
                new PrismChromeWindowDelegate(state, browser_view, initial_bounds);
            CefWindow::CreateTopLevelWindow(win_delegate);
            return;
        }
        // Fallback to Alloy if Views creation unexpectedly returned null.
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            state->uses_chrome_runtime = false;
            state->is_extension_popup_host = false;
            state->created_initial_url = initial_url;
            state->pending_live_url.clear();
        }
    }

    // Side panels, extension popups, and fallback hosts embed directly via `SetAsChild` (Alloy).
    CefWindowInfo window_info;
    window_info.SetAsChild(
        CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(host_view),
        CefRect(0, 0, width, height)
    );
    window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    CefBrowserHost::CreateBrowser(
        window_info,
        client,
        initial_url,
        browser_settings,
        nullptr,
        request_context
    );
}

} // namespace prism_cef_live

#endif // PRISM_HAS_CEF

PrismCefHostState::PrismCefHostState(
    PrismCefTargetKind kind,
    std::string id,
    double width,
    double height,
    bool incognito
)
    : target_kind(kind),
      target_id(std::move(id)),
      initial_width(width > 0.0 ? width : 1024.0),
      initial_height(height > 0.0 ? height : 768.0),
      is_incognito(incognito) {
    g_active_host_count.fetch_add(1, std::memory_order_relaxed);
}

PrismCefHostState::~PrismCefHostState() {
    release_active_count_once();
    host_view = nil;
}

// ============================================================================
// Public C / Objective-C ABI Implementation
// ============================================================================

extern "C" {

uint32_t prism_cef_bridge_abi_version(void) {
    return 1;
}

PrismCefBackendKind prism_cef_runtime_backend_kind(void) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    return PrismCefBackendLiveCef;
#else
    return PrismCefBackendBridgeHostOnly;
#endif
}

const char *prism_cef_runtime_backend_name(void) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    return "live-cef";
#else
    return "bridge-host-only";
#endif
}

bool prism_cef_has_live_cef(void) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    return true;
#else
    return false;
#endif
}

int32_t prism_cef_execute_subprocess_if_needed(
    int32_t argc,
    char * _Nullable * _Nullable argv
) {
    if (!has_cef_subprocess_arg(argc, argv)) {
        return -1;
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefScopedLibraryLoader library_loader;
    bool loaded_direct = false;
    if (!library_loader.LoadInHelper()) {
        const char *env_path = std::getenv("PRISM_CEF_FRAMEWORK_PATH");
        const std::string resolved =
            (env_path != nullptr && env_path[0] != '\0')
                ? normalize_cef_binary_candidate(env_path)
                : std::string();
        if (resolved.empty() || cef_load_library(resolved.c_str()) == 0) {
            std::fprintf(
                stderr,
                "[PrismCefBridge] Helper process failed to load Chromium Embedded Framework.\n"
            );
            return 1;
        }
        loaded_direct = true;
    }

    int exit_code = 0;
    {
        CefMainArgs main_args(static_cast<int>(argc), const_cast<char **>(argv));
        CefRefPtr<prism_cef_live::PrismCefApp> app = new prism_cef_live::PrismCefApp();
        exit_code = CefExecuteProcess(main_args, app, nullptr);
        app = nullptr;
    }

    if (loaded_direct) {
        (void)cef_unload_library();
    }
    return exit_code >= 0 ? static_cast<int32_t>(exit_code) : 1;
#else
    std::fprintf(
        stderr,
        "[PrismCefBridge] Received CEF subprocess arguments without live CEF linked.\n"
    );
    return 1;
#endif
}

void prism_cef_install_nsapplication(void) {
    auto installBlock = ^{
        if (NSApp == nil) {
            (void)[PrismCefApplication sharedApplication];
        } else {
            install_cef_app_protocol_safeguard_on_existing_nsapp(NSApp);
        }
    };
    if ([NSThread isMainThread]) {
        installBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), installBlock);
    }
}

int64_t prism_cef_external_pump_max_timer_delay_ms(void) {
    return kMaxExternalPumpTimerDelayMs;
}

int64_t prism_cef_compute_next_pump_delay_ms(
    int64_t requested_delay_ms,
    int64_t current_remaining_ms
) {
    if (requested_delay_ms <= 0) {
        return 0;
    }
    const int64_t clamped = std::clamp<int64_t>(requested_delay_ms, 1, kMaxExternalPumpTimerDelayMs);
    if (current_remaining_ms < 0) {
        return clamped;
    }
    return std::min<int64_t>(clamped, current_remaining_ms);
}

bool prism_cef_should_wake_pump_for_nsevent_type(int64_t event_type) {
    return event_type == static_cast<int64_t>(NSEventTypeFlagsChanged)
        || event_type == static_cast<int64_t>(NSEventTypeKeyDown)
        || event_type == static_cast<int64_t>(NSEventTypeKeyUp);
}

void prism_cef_do_message_loop_work(void) {
    if (![NSThread isMainThread]) {
        return;
    }
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }

    bool expected = false;
    if (!g_in_message_loop_work.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        g_reentrant_pump_requested.store(true, std::memory_order_release);
        return;
    }

    // Clear the currently armed timer before executing `CefDoMessageLoopWork()` so any fresh
    // `OnScheduleMessagePumpWork(delay_ms)` emitted during this tick takes effect cleanly.
    {
        std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
        g_pump_scheduled_fire_time = 0.0;
        if (g_pump_timer != nullptr) {
            CFRunLoopTimerSetNextFireDate(
                g_pump_timer,
                CFAbsoluteTimeGetCurrent() + kExternalPumpDistantFutureSec
            );
        }
    }

    const uint64_t work_start_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefDoMessageLoopWork();
#endif

    const uint64_t work_end_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint64_t elapsed_ms = (work_end_ns >= work_start_ns)
        ? ((work_end_ns - work_start_ns) / NSEC_PER_MSEC)
        : 0;

    g_in_message_loop_work.store(false, std::memory_order_release);

    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }

    if (g_reentrant_pump_requested.exchange(false, std::memory_order_acq_rel)) {
        // Yield back to AppKit's current run-loop turn so input/IME events drain first, then
        // resume immediately (0ms via `CFRunLoopSource` for fast turns, or 2ms breather if heavy).
        schedule_external_message_pump_work(elapsed_ms < 8 ? 0 : 2);
        return;
    }

    // Enforce CEF's documented 33ms maximum interval ceiling (`cef_app.h`) in `kCFRunLoopCommonModes`
    // without overwriting any earlier deadline already scheduled during `CefDoMessageLoopWork()`.
    {
        std::lock_guard<std::mutex> lock(g_pump_runloop_mutex);
        arm_pump_timer_locked(CFAbsoluteTimeGetCurrent(), kMaxExternalPumpTimerDelayMs);
    }
}

bool prism_cef_runtime_is_initialized(void) {
    return g_runtime_initialized.load(std::memory_order_acquire)
        && !g_shutting_down.load(std::memory_order_acquire);
}

void prism_cef_runtime_set_relaunch_callback(
    PrismCefAppRelaunchCallback callback,
    void *context
) {
    std::lock_guard<std::mutex> lock(g_relaunch_callback_mutex);
    g_relaunch_callback = callback;
    g_relaunch_callback_context = (callback != nullptr) ? context : nullptr;
}

bool prism_cef_runtime_was_relaunch_notified(void) {
    return g_last_init_was_relaunch_notified.load(std::memory_order_acquire);
}

int32_t prism_cef_runtime_last_init_exit_code(void) {
    return g_last_init_exit_code.load(std::memory_order_acquire);
}

bool prism_cef_runtime_initialize(const char *cache_path) {
    std::lock_guard<std::mutex> lifecycle_lock(g_runtime_lifecycle_mutex);
    if (g_runtime_initialized.load(std::memory_order_acquire)) {
        return true;
    }
    g_last_init_exit_code.store(0, std::memory_order_release);
    g_last_init_was_relaunch_notified.store(false, std::memory_order_release);
    g_shutting_down.store(false, std::memory_order_release);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if ([NSThread isMainThread]) {
        prism_cef_install_nsapplication();
    }

    std::string framework_dir;
    if (!load_cef_library_for_main_process(framework_dir)) {
        return false;
    }

    int main_argc = 0;
    char **main_argv = nullptr;
    if (int *argc_ptr = _NSGetArgc(); argc_ptr != nullptr) {
        main_argc = *argc_ptr;
    }
    if (char ***argv_ptr = _NSGetArgv(); argv_ptr != nullptr) {
        main_argv = *argv_ptr;
    }
    CefMainArgs main_args(main_argc, main_argv);
    prism_cef_live::g_cef_app = new prism_cef_live::PrismCefApp();

    CefSettings settings;
    settings.no_sandbox = true;
    settings.external_message_pump = true;

    {
        std::lock_guard<std::mutex> lang_lock(g_accept_languages_mutex);
        if (!g_accept_languages.empty()) {
            CefString(&settings.accept_language_list).FromString(g_accept_languages);
        }
        if (!g_primary_locale.empty()) {
            CefString(&settings.locale).FromString(g_primary_locale);
        }
    }

    const std::string resolved_cache = ensure_writable_root_cache_path(cache_path);
    if (!resolved_cache.empty()) {
        CefString(&settings.root_cache_path).FromString(resolved_cache);
        CefString(&settings.cache_path).FromString(resolved_cache);
    }

    if (!framework_dir.empty()) {
        CefString(&settings.framework_dir_path).FromString(framework_dir);
    }

    @autoreleasepool {
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSString *bundlePath = mainBundle.bundlePath;
        if (bundlePath != nil && [bundlePath hasSuffix:@".app"]) {
            CefString(&settings.main_bundle_path).FromString(bundlePath.UTF8String);
        }

        NSString *frameworksPath = mainBundle.privateFrameworksPath;
        if (frameworksPath != nil) {
            NSString *rendererHelper = [frameworksPath
                stringByAppendingPathComponent:
                    @"Prism Helper (Renderer).app/Contents/MacOS/Prism Helper (Renderer)"];
            NSFileManager *fm = [NSFileManager defaultManager];
            if ([fm isExecutableFileAtPath:rendererHelper]) {
                CefString(&settings.browser_subprocess_path).FromString(rendererHelper.UTF8String);
            }
        }
    }

    if (!CefInitialize(main_args, settings, prism_cef_live::g_cef_app, nullptr)) {
        // Must query `CefGetExitCode()` before resetting/unloading the CEF framework library.
        const int exit_code = CefGetExitCode();
        g_last_init_exit_code.store(static_cast<int32_t>(exit_code), std::memory_order_release);
        g_last_init_was_relaunch_notified.store(
            exit_code == CEF_RESULT_CODE_NORMAL_EXIT_PROCESS_NOTIFIED,
            std::memory_order_release
        );
        prism_cef_live::g_cef_app = nullptr;
        if (g_cef_library_loader != nullptr) {
            g_cef_library_loader.reset();
        } else if (g_cef_loaded_via_direct_path) {
            (void)cef_unload_library();
            g_cef_loaded_via_direct_path = false;
        }
        return false;
    }

    g_runtime_initialized.store(true, std::memory_order_release);

    prism_cef_live::run_on_cef_ui_thread([]() {
        if (!g_runtime_initialized.load(std::memory_order_acquire)
            || g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }
        prism_cef_live::apply_font_sizes_to_context_on_ui(
            CefRequestContext::GetGlobalContext(),
            g_default_font_size_pt.load(std::memory_order_acquire),
            g_minimum_font_size_pt.load(std::memory_order_acquire)
        );
        prism_cef_live::apply_all_staged_prefs_to_context_on_ui(
            CefRequestContext::GetGlobalContext()
        );
    });

    install_external_pump_on_main_runloop();
    schedule_message_pump_work_on_main(0);
    return true;
#else
    (void)cache_path;
    g_runtime_initialized.store(true, std::memory_order_release);
    return true;
#endif
}

void prism_cef_runtime_shutdown(void) {
    std::lock_guard<std::mutex> lifecycle_lock(g_runtime_lifecycle_mutex);
    if (!g_runtime_initialized.load(std::memory_order_acquire)) {
        return;
    }

    g_shutting_down.store(true, std::memory_order_release);
    g_reentrant_pump_requested.store(false, std::memory_order_release);
    teardown_external_pump_on_main_runloop();

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    {
        std::lock_guard<std::mutex> lock(prism_cef_live::g_active_download_callbacks_mutex);
        prism_cef_live::g_active_download_callbacks.clear();
    }
    {
        std::lock_guard<std::mutex> lock(g_pending_cancel_downloads_mutex);
        g_pending_cancel_download_ids.clear();
    }
    {
        std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
        prism_cef_live::g_incognito_request_context = nullptr;
    }
    CefShutdown();
    prism_cef_live::g_cef_app = nullptr;
    if (g_cef_library_loader != nullptr) {
        g_cef_library_loader.reset();
    } else if (g_cef_loaded_via_direct_path) {
        (void)cef_unload_library();
        g_cef_loaded_via_direct_path = false;
    }
#else
    {
        std::lock_guard<std::mutex> lock(g_pending_cancel_downloads_mutex);
        g_pending_cancel_download_ids.clear();
    }
#endif

    g_runtime_initialized.store(false, std::memory_order_release);
    g_shutting_down.store(false, std::memory_order_release);
    clear_all_pending_context_menus();
    {
        std::lock_guard<std::mutex> lock(g_live_host_states_mutex);
        g_live_host_states.clear();
    }
    {
        std::lock_guard<std::mutex> lock(g_runtime_loaded_extensions_mutex);
        g_runtime_loaded_extension_paths.clear();
        g_runtime_loaded_extension_ids.clear();
    }
}

static PrismCefHostHandle *create_host_internal(PrismCefHostConfig config, bool is_incognito) {
    std::string target_id = (config.target_id != nullptr && config.target_id[0] != '\0')
        ? std::string(config.target_id)
        : std::string("tab-unnamed");

    auto state = std::make_shared<PrismCefHostState>(
        config.target_kind,
        std::move(target_id),
        config.width,
        config.height,
        is_incognito
    );
    auto *handle = new (std::nothrow) PrismCefHost{state};
    if (handle == nullptr) {
        return nullptr;
    }
    state->public_handle.store(handle, std::memory_order_release);
    register_live_host_state(state);

    std::string initial_url = (config.initial_url != nullptr && config.initial_url[0] != '\0')
        ? std::string(config.initial_url)
        : std::string("about:blank");
    {
        std::lock_guard<std::mutex> lock(state->state_mutex);
        state->current_url = initial_url;
        state->current_title = derive_title_from_url(initial_url);
        state->history.push_back(initial_url);
        state->history_index = 0;
        if ([NSThread isMainThread]) {
            (void)state->ensure_view_main_thread_locked();
        }
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    // Only spin up a real Chromium CefBrowser when `prism_cef_runtime_initialize()` has succeeded.
    // Pure unit tests keep `g_runtime_initialized == false` and exercise the full state machine safely.
    prism_cef_live::create_live_browser_if_ready(state);
#endif

    return handle;
}

PrismCefHostHandle *prism_cef_host_create(PrismCefHostConfig config) {
    return create_host_internal(config, false);
}

PrismCefHostHandle *prism_cef_host_create_incognito(const PrismCefHostConfig *config) {
    if (config == nullptr) {
        return nullptr;
    }
    return create_host_internal(*config, true);
}

bool prism_cef_host_is_incognito(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return handle->state->is_incognito;
}

void prism_cef_host_destroy(PrismCefHostHandle *handle) {
    if (handle == nullptr) {
        return;
    }
    prism_cef_host_teardown_webcontents(handle, nullptr);
    if (handle->state) {
        // Drain any in-flight `OnLoadEnd`, Display/Popup, Page Event, or Context Menu dispatches
        // and detach the public handle before freeing it, preventing UAF across concurrent threads.
        std::scoped_lock<std::mutex, std::mutex, std::mutex, std::mutex> drain_lock(
            handle->state->load_end_dispatch_mutex,
            handle->state->display_dispatch_mutex,
            handle->state->page_event_dispatch_mutex,
            handle->state->context_menu_dispatch_mutex
        );
        handle->state->public_handle.store(nullptr, std::memory_order_release);
    }
    delete handle;
}

uint64_t prism_cef_host_active_instance_count(void) {
    return g_active_host_count.load(std::memory_order_acquire);
}

bool prism_cef_host_is_torn_down(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return true;
    }
    return handle->state->torn_down.load(std::memory_order_acquire);
}

PrismCefTargetKind prism_cef_host_target_kind(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return PrismCefTargetMainTab;
    }
    return handle->state->target_kind;
}

size_t prism_cef_host_copy_target_id(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    return copy_std_string(handle->state->target_id, buffer, buffer_size);
}

NSView *prism_cef_host_get_view(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return nil;
    }
    PrismCefHostView *view = nil;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        view = handle->state->ensure_view_main_thread_locked();
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (view != nil) {
        prism_cef_live::create_live_browser_if_ready(handle->state);
    }
#endif
    return view;
}

bool prism_cef_host_navigate(PrismCefHostHandle *handle, const char *url) {
    if (handle == nullptr || !handle->state || url == nullptr || url[0] == '\0'
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;

    // Run synchronous Hook 1 (`OnBeforeResourceLoad`) for the main frame navigation.
    const PrismNetworkInterceptDecision decision = evaluate_resource_request_state(
        &state,
        url,
        url,
        "main_frame"
    );
    if (decision.block) {
        prism_cef_host_refresh_view_display(handle);
        return false;
    }

    const std::string effective_url = (decision.redirect_url[0] != '\0')
        ? std::string(decision.redirect_url)
        : std::string(url);
    const std::string derived_title = derive_title_from_url(effective_url);

    bool can_back = false;
    bool can_forward = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    bool live_browser_pending = false;
    bool is_chrome_runtime = false;
#endif

    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        if (state.history_index >= 0
            && static_cast<size_t>(state.history_index + 1) < state.history.size()) {
            state.history.resize(static_cast<size_t>(state.history_index + 1));
        }
        if (state.history.empty() || state.history.back() != effective_url) {
            state.history.push_back(effective_url);
            state.history_index = static_cast<int64_t>(state.history.size()) - 1;
        }
        state.current_url = effective_url;
        state.current_title = derived_title;
        state.current_favicon_url.clear();
        state.is_loading = true;
        state.scroll_x = 0.0;
        state.scroll_y = 0.0;
        state.remodel_active = false;
        state.last_remodel_css.clear();
        state.last_remodel_script.clear();
        can_back = state.local_can_go_back_locked();
        can_forward = state.local_can_go_forward_locked();
        state.sync_view_display_if_on_main_thread(effective_url, derived_title);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
        is_chrome_runtime = state.uses_chrome_runtime;
        if (live_browser == nullptr && state.live_browser_create_requested) {
            state.pending_live_url = effective_url;
            state.pending_live_reload = false;
            live_browser_pending = true;
        }
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetMainFrame() != nullptr) {
        const uint64_t nav_gen =
            state.navigation_generation.fetch_add(1, std::memory_order_acq_rel) + 1;
        state.navigation_received_activity.store(false, std::memory_order_release);
        live_browser->GetMainFrame()->LoadURL(effective_url);
        if (is_chrome_runtime) {
            prism_cef_live::schedule_chrome_runtime_cold_navigation_watchdog(
                handle->state,
                effective_url,
                nav_gen
            );
        }
        return true;
    }
    if (live_browser_pending) {
        // Defer LoadURL until `OnAfterCreated`; do not fabricate bridge-mode LoadEnd(200).
        notify_loading_state_change_state(&state, true, can_back, can_forward, false);
        notify_address_change_state(&state, effective_url.c_str(), false);
        return true;
    }
#endif

    // In bridge-host-only mode (or unit tests before live CEF runtime init), drive the
    // full display + Hook 2 + document_start/end/idle content-script sequence synchronously.
    notify_loading_state_change_state(&state, true, can_back, can_forward, false);
    notify_address_change_state(&state, effective_url.c_str(), false);
    notify_title_change_state(&state, derived_title.c_str(), false);
    (void)apply_extension_content_scripts_state(
        &state,
        effective_url.c_str(),
        PrismCefContentScriptRunAtDocumentStart
    );
    notify_load_end_state(&state, effective_url.c_str(), 200);
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            state.is_loading = false;
            can_back = state.local_can_go_back_locked();
            can_forward = state.local_can_go_forward_locked();
        }
    }
    notify_loading_state_change_state(&state, false, can_back, can_forward, false);
    return true;
}

bool prism_cef_host_go_back(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        live_browser = state.cef_browser;
    }
    if (live_browser != nullptr) {
        if (live_browser->CanGoBack()) {
            {
                std::lock_guard<std::mutex> lock(state.state_mutex);
                state.current_favicon_url.clear();
            }
            live_browser->GoBack();
            return true;
        }
        return false;
    }
#endif

    std::string target_url;
    std::string target_title;
    bool can_back = false;
    bool can_forward = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    bool live_browser_pending = false;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.history_index <= 0) {
            return false;
        }
        state.history_index -= 1;
        target_url = state.history[static_cast<size_t>(state.history_index)];
        target_title = derive_title_from_url(target_url);
        state.current_url = target_url;
        state.current_title = target_title;
        state.current_favicon_url.clear();
        state.is_loading = true;
        can_back = state.local_can_go_back_locked();
        can_forward = state.local_can_go_forward_locked();
        state.sync_view_display_if_on_main_thread(target_url, target_title);
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser == nullptr && state.live_browser_create_requested) {
            state.pending_live_url = target_url;
            state.pending_live_reload = false;
            live_browser_pending = true;
        }
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser_pending) {
        notify_loading_state_change_state(&state, true, can_back, can_forward, false);
        notify_address_change_state(&state, target_url.c_str(), false);
        return true;
    }
#endif

    notify_loading_state_change_state(&state, true, can_back, can_forward, false);
    notify_address_change_state(&state, target_url.c_str(), false);
    notify_title_change_state(&state, target_title.c_str(), false);
    notify_load_end_state(&state, target_url.c_str(), 200);
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            state.is_loading = false;
        }
    }
    notify_loading_state_change_state(&state, false, can_back, can_forward, false);
    return true;
}

bool prism_cef_host_go_forward(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        live_browser = state.cef_browser;
    }
    if (live_browser != nullptr) {
        if (live_browser->CanGoForward()) {
            {
                std::lock_guard<std::mutex> lock(state.state_mutex);
                state.current_favicon_url.clear();
            }
            live_browser->GoForward();
            return true;
        }
        return false;
    }
#endif

    std::string target_url;
    std::string target_title;
    bool can_back = false;
    bool can_forward = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    bool live_browser_pending = false;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.history_index < 0
            || static_cast<size_t>(state.history_index + 1) >= state.history.size()) {
            return false;
        }
        state.history_index += 1;
        target_url = state.history[static_cast<size_t>(state.history_index)];
        target_title = derive_title_from_url(target_url);
        state.current_url = target_url;
        state.current_title = target_title;
        state.current_favicon_url.clear();
        state.is_loading = true;
        can_back = state.local_can_go_back_locked();
        can_forward = state.local_can_go_forward_locked();
        state.sync_view_display_if_on_main_thread(target_url, target_title);
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser == nullptr && state.live_browser_create_requested) {
            state.pending_live_url = target_url;
            state.pending_live_reload = false;
            live_browser_pending = true;
        }
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser_pending) {
        notify_loading_state_change_state(&state, true, can_back, can_forward, false);
        notify_address_change_state(&state, target_url.c_str(), false);
        return true;
    }
#endif

    notify_loading_state_change_state(&state, true, can_back, can_forward, false);
    notify_address_change_state(&state, target_url.c_str(), false);
    notify_title_change_state(&state, target_title.c_str(), false);
    notify_load_end_state(&state, target_url.c_str(), 200);
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            state.is_loading = false;
        }
    }
    notify_loading_state_change_state(&state, false, can_back, can_forward, false);
    return true;
}

bool prism_cef_host_reload(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    bool live_browser_pending = false;
    bool pending_has_url = false;
    bool pending_can_back = false;
    bool pending_can_forward = false;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        live_browser = state.cef_browser;
        if (live_browser == nullptr && state.live_browser_create_requested) {
            live_browser_pending = true;
            pending_has_url = !state.current_url.empty();
            if (pending_has_url) {
                state.pending_live_url = state.current_url;
                state.pending_live_reload = true;
                state.is_loading = true;
                pending_can_back = state.local_can_go_back_locked();
                pending_can_forward = state.local_can_go_forward_locked();
            }
        }
    }
    if (live_browser != nullptr) {
        live_browser->Reload();
        return true;
    }
    if (live_browser_pending) {
        if (!pending_has_url) {
            return false;
        }
        notify_loading_state_change_state(&state, true, pending_can_back, pending_can_forward, false);
        return true;
    }
#endif

    std::string url;
    bool can_back = false;
    bool can_forward = false;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        url = state.current_url;
        can_back = state.local_can_go_back_locked();
        can_forward = state.local_can_go_forward_locked();
    }
    if (url.empty()) {
        return false;
    }
    const PrismNetworkInterceptDecision decision = evaluate_resource_request_state(
        &state,
        url.c_str(),
        url.c_str(),
        "main_frame"
    );
    if (decision.block) {
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            state.is_loading = true;
        }
    }
    notify_loading_state_change_state(&state, true, can_back, can_forward, false);
    notify_load_end_state(&state, url.c_str(), 200);
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            state.is_loading = false;
        }
    }
    notify_loading_state_change_state(&state, false, can_back, can_forward, false);
    return true;
}

bool prism_cef_host_stop_loading(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;
    bool can_back = false;
    bool can_forward = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif

    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state.is_loading = false;
        state.navigation_generation.fetch_add(1, std::memory_order_acq_rel);
        can_back = state.has_live_browser ? state.live_can_go_back : state.local_can_go_back_locked();
        can_forward = state.has_live_browser ? state.live_can_go_forward : state.local_can_go_forward_locked();
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
        if (live_browser == nullptr && state.live_browser_create_requested) {
            state.pending_live_url.clear();
            state.pending_live_reload = false;
        }
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr) {
        live_browser->StopLoad();
        return true;
    }
#endif

    notify_loading_state_change_state(&state, false, can_back, can_forward, false);
    return true;
}

bool prism_cef_host_can_go_back(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    if (handle->state->has_live_browser) {
        return handle->state->live_can_go_back;
    }
    return handle->state->local_can_go_back_locked();
}

bool prism_cef_host_can_go_forward(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    if (handle->state->has_live_browser) {
        return handle->state->live_can_go_forward;
    }
    return handle->state->local_can_go_forward_locked();
}

bool prism_cef_host_is_loading(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return handle->state->is_loading;
}

void prism_cef_host_set_zoom_level(PrismCefHostHandle *handle, double zoom_level) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)
        || !std::isfinite(zoom_level)) {
        return;
    }
    auto &state = *handle->state;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return;
        }
        state.zoom_level = zoom_level;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        live_browser->GetHost()->SetZoomLevel(zoom_level);
    }
#endif
}

double prism_cef_host_get_zoom_level(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return 0.0;
    }
    double cached_zoom = 0.0;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        cached_zoom = handle->state->zoom_level;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = handle->state->cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr && CefCurrentlyOn(TID_UI)) {
        return live_browser->GetHost()->GetZoomLevel();
    }
#endif
    return cached_zoom;
}

void prism_cef_host_set_audio_muted(PrismCefHostHandle *handle, bool muted) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    auto &state = *handle->state;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return;
        }
        state.audio_muted = muted;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        if (CefCurrentlyOn(TID_UI)) {
            live_browser->GetHost()->SetAudioMuted(muted);
        } else {
            CefRefPtr<CefBrowser> browser_copy = live_browser;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (browser_copy != nullptr && browser_copy->GetHost() != nullptr) {
                    browser_copy->GetHost()->SetAudioMuted(muted);
                }
            });
        }
    }
#endif
}

bool prism_cef_host_is_audio_muted(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    bool cached_muted = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        cached_muted = handle->state->audio_muted;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = handle->state->cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr && CefCurrentlyOn(TID_UI)) {
        return live_browser->GetHost()->IsAudioMuted();
    }
#endif
    return cached_muted;
}

void prism_cef_host_find(
    PrismCefHostHandle *handle,
    const char *search_text,
    bool forward,
    bool match_case,
    bool find_next
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    if (search_text == nullptr || search_text[0] == '\0') {
        prism_cef_host_stop_finding(handle, true);
        return;
    }
    auto &state = *handle->state;
    const std::string query(search_text);
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return;
        }
        state.last_find_query = query;
        state.find_active = true;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        live_browser->GetHost()->Find(query, forward, match_case, find_next);
    }
#else
    (void)forward;
    (void)match_case;
    (void)find_next;
#endif
}

void prism_cef_host_stop_finding(PrismCefHostHandle *handle, bool clear_selection) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    auto &state = *handle->state;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return;
        }
        state.find_active = false;
        if (clear_selection) {
            state.last_find_query.clear();
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
#endif
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        live_browser->GetHost()->StopFinding(clear_selection);
    }
#endif
}

void prism_cef_host_resize_view(
    PrismCefHostHandle *handle,
    double width,
    double height
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)
        || !std::isfinite(width) || !std::isfinite(height)
        || width <= 0.0 || height <= 0.0) {
        return;
    }

    const std::weak_ptr<PrismCefHostState> weak_state = handle->state;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        if (handle->state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        handle->state->initial_width = width;
        handle->state->initial_height = height;
    }

    auto applyResize = ^{
        const auto state = weak_state.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        PrismCefHostView *view = nil;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        CefRefPtr<CefBrowser> live_browser;
        bool is_chrome_runtime = false;
#endif
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            view = state->host_view;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            live_browser = state->cef_browser;
            is_chrome_runtime = state->uses_chrome_runtime;
#endif
        }

        if (view != nil) {
            const NSSize targetSize = NSMakeSize(width, height);
            if (!NSEqualSizes(view.frame.size, targetSize)) {
                [view setFrameSize:targetSize];
            } else {
                [view syncEmbeddedChildViewFrames];
            }
        }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
            if (!is_chrome_runtime) {
                CefWindowHandle win_handle = live_browser->GetHost()->GetWindowHandle();
                if (win_handle != nullptr) {
                    NSView *cefView = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(win_handle);
                    const NSRect childFrame = (view != nil)
                        ? view.bounds
                        : NSMakeRect(0.0, 0.0, width, height);
                    if (cefView != nil && !NSEqualRects(cefView.frame, childFrame)) {
                        cefView.frame = childFrame;
                    }
                }
            }
        }
#endif
    };

    if ([NSThread isMainThread]) {
        applyResize();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyResize);
    }
}

void prism_cef_host_set_focus_ex(
    PrismCefHostHandle *handle,
    bool focused,
    bool release_to_native_chrome
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }

    const std::weak_ptr<PrismCefHostState> weak_state = handle->state;
    auto applyFocus = ^{
        const auto state = weak_state.lock();
        if (!state || state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        PrismCefHostView *view = nil;
        bool is_chrome_runtime = false;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        CefRefPtr<CefBrowser> live_browser;
        CefRefPtr<CefWindow> live_window;
#endif
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            view = state->host_view;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            live_browser = state->cef_browser;
            live_window = state->cef_window;
            is_chrome_runtime = state->uses_chrome_runtime;
#endif
        }

        if (!focused) {
            if (!release_to_native_chrome) {
                return;
            }
            // Guard against focus suicide when the user is actively clicking inside the
            // webpage, an extension overlay iframe (e.g. Bitwarden `overlay/menu-list.html`),
            // or any child popup/dropdown owned by `chromeChildWindow`.
            if (is_chrome_runtime && view != nil && view.chromeChildWindow != nil) {
                NSEvent *currentEvent = [NSApp currentEvent];
                if (currentEvent != nil
                    && (currentEvent.type == NSEventTypeLeftMouseDown
                        || currentEvent.type == NSEventTypeLeftMouseUp
                        || currentEvent.type == NSEventTypeRightMouseDown
                        || currentEvent.type == NSEventTypeOtherMouseDown)
                    && (currentEvent.window == view.chromeChildWindow
                        || currentEvent.window.parentWindow == view.chromeChildWindow)) {
                    return;
                }
            }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
                live_browser->GetHost()->SetFocus(false);
            }
#endif
            // Return AppKit keyWindow to the native chrome host window WITHOUT calling
            // `CefWindow::Deactivate()` or `Hide()` so the active tab remains Chromium's
            // `BrowserList::GetLastActive()` when an extension popup queries `currentWindow`.
            // Never steal keyWindow back if another top-level window (e.g. an OAuth popup)
            // already holds keyWindow.
            NSWindow *activeKeyWin = NSApp.keyWindow;
            if (is_chrome_runtime && view != nil && view.chromeChildWindow != nil
                && activeKeyWin == view.chromeChildWindow
                && view.window != nil && view.window.isVisible) {
                [view.window makeKeyWindow];
            }
            if (view != nil && view.window != nil) {
                NSResponder *fr = view.window.firstResponder;
                if ([fr isKindOfClass:[NSView class]]
                    && (fr == view || [(NSView *)fr isDescendantOf:view])) {
                    [view.window makeFirstResponder:nil];
                }
            }
            return;
        }

        if (is_chrome_runtime && view != nil && view.chromeChildWindow != nil
            && view.chromeChildWindow.isVisible) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            if (live_window != nullptr) {
                if (!live_window->IsVisible()) {
                    live_window->Show();
                }
                if (!live_window->IsActive()) {
                    live_window->Activate();
                }
            }
#endif
            [view.chromeChildWindow makeKeyWindow];
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
                live_browser->GetHost()->SetFocus(true);
            }
#endif
            return;
        }

        NSView *targetResponder = view;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
            live_browser->GetHost()->SetFocus(true);
            CefWindowHandle win_handle = live_browser->GetHost()->GetWindowHandle();
            if (win_handle != nullptr) {
                NSView *cefView = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(win_handle);
                if (cefView != nil && view != nil && cefView.window == view.window) {
                    targetResponder = cefView;
                }
            }
        }
#endif
        if (targetResponder != nil && targetResponder.window != nil) {
            [targetResponder.window makeFirstResponder:targetResponder];
        }
    };

    if ([NSThread isMainThread]) {
        applyFocus();
    } else {
        dispatch_async(dispatch_get_main_queue(), applyFocus);
    }
}

void prism_cef_host_set_focus(PrismCefHostHandle *handle, bool focused) {
    prism_cef_host_set_focus_ex(handle, focused, true);
}

void prism_cef_host_focus_view(PrismCefHostHandle *handle) {
    prism_cef_host_set_focus(handle, true);
}

size_t prism_cef_host_copy_current_url(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->current_url, buffer, buffer_size);
}

size_t prism_cef_host_copy_current_title(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->current_title, buffer, buffer_size);
}

size_t prism_cef_host_copy_favicon_url(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->current_favicon_url, buffer, buffer_size);
}

void prism_cef_host_set_title(PrismCefHostHandle *handle, const char *title) {
    if (handle == nullptr || !handle->state || title == nullptr
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    auto &state = *handle->state;
    std::lock_guard<std::mutex> lock(state.state_mutex);
    state.current_title = title;
    state.sync_view_display_if_on_main_thread(state.current_url, state.current_title);
}

void prism_cef_host_set_scroll_offset(
    PrismCefHostHandle *handle,
    double scroll_x,
    double scroll_y
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    handle->state->scroll_x = scroll_x;
    handle->state->scroll_y = scroll_y;
}

void prism_cef_host_set_form_state_json(
    PrismCefHostHandle *handle,
    const char *non_sensitive_form_json
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    const std::string sanitized = sanitize_non_sensitive_form_json(
        non_sensitive_form_json != nullptr ? std::string(non_sensitive_form_json) : std::string("{}")
    );
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    handle->state->non_sensitive_form_json = sanitized;
}

void prism_cef_host_refresh_view_display(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    if (![NSThread isMainThread]) {
        return;
    }
    auto &state = *handle->state;
    std::lock_guard<std::mutex> lock(state.state_mutex);
    if (state.torn_down.load(std::memory_order_acquire)) {
        return;
    }
    state.sync_view_display_if_on_main_thread(state.current_url, state.current_title);
}

// ============================================================================
// Display & Popup Callbacks Registration & Dispatch Helpers
// ============================================================================

void prism_cef_host_register_display_callbacks(
    PrismCefHostHandle *handle,
    PrismCefDisplayCallbacks callbacks,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    const bool all_null =
        callbacks.on_address_change == nullptr
        && callbacks.on_title_change == nullptr
        && callbacks.on_loading_state_change == nullptr
        && callbacks.on_favicon_url_change == nullptr
        && callbacks.on_before_popup == nullptr;
    std::shared_ptr<const DisplayCallbacksSlot> next_slot;
    if (!all_null) {
        next_slot = std::make_shared<const DisplayCallbacksSlot>(
            DisplayCallbacksSlot{callbacks, context}
        );
    }
    std::shared_ptr<const DisplayCallbacksSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_display_callbacks_slot);
            state.active_display_callbacks_slot = std::move(next_slot);
        }
    }
}

bool prism_cef_host_notify_address_change(PrismCefHostHandle *handle, const char *url) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_address_change_state(handle->state.get(), url, true);
}

bool prism_cef_host_notify_title_change(PrismCefHostHandle *handle, const char *title) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_title_change_state(handle->state.get(), title, true);
}

bool prism_cef_host_notify_loading_state_change(
    PrismCefHostHandle *handle,
    bool is_loading,
    bool can_go_back,
    bool can_go_forward
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_loading_state_change_state(
        handle->state.get(),
        is_loading,
        can_go_back,
        can_go_forward,
        true
    );
}

bool prism_cef_host_notify_favicon_url_change(PrismCefHostHandle *handle, const char *favicon_url) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_favicon_url_change_state(handle->state.get(), favicon_url, true);
}

bool prism_cef_host_notify_before_popup(PrismCefHostHandle *handle, const char *target_url) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_before_popup_state(handle->state.get(), target_url);
}

// ============================================================================
// Hook 1: Synchronous `OnBeforeResourceLoad` (Lock-Free, Zero-Alloc Hot Path)
// ============================================================================

PrismNetworkInterceptDecision prism_cef_make_network_decision(
    bool block,
    const char *redirect_url,
    const char *matched_rule
) {
    PrismNetworkInterceptDecision decision;
    decision.block = block;
    copy_cstr_bounded(decision.redirect_url, sizeof(decision.redirect_url), redirect_url);
    copy_cstr_bounded(decision.matched_rule, sizeof(decision.matched_rule), matched_rule);
    return decision;
}

const char *prism_cef_decision_redirect_url(const PrismNetworkInterceptDecision *decision) {
    return (decision != nullptr) ? decision->redirect_url : "";
}

const char *prism_cef_decision_matched_rule(const PrismNetworkInterceptDecision *decision) {
    return (decision != nullptr) ? decision->matched_rule : "";
}

void prism_cef_host_register_request_interceptor(
    PrismCefHostHandle *handle,
    PrismRequestInterceptorCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const InterceptorSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const InterceptorSlot>(InterceptorSlot{callback, context});
    }
    std::shared_ptr<const InterceptorSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_interceptor_slot);
            state.active_interceptor_slot = std::move(next_slot);
        }
    }
}

PrismNetworkInterceptDecision prism_cef_host_evaluate_resource_request(
    PrismCefHostHandle *handle,
    const char *request_url,
    const char *source_url,
    const char *resource_type
) {
    return evaluate_resource_request_state(
        (handle != nullptr) ? handle->state.get() : nullptr,
        request_url,
        source_url,
        resource_type
    );
}

uint64_t prism_cef_host_get_blocked_request_count(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return 0;
    }
    return handle->state->blocked_requests.load(std::memory_order_relaxed);
}

uint64_t prism_cef_host_get_total_request_count(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return 0;
    }
    return handle->state->total_requests.load(std::memory_order_relaxed);
}

void prism_cef_host_reset_request_counters(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    handle->state->total_requests.store(0, std::memory_order_relaxed);
    handle->state->blocked_requests.store(0, std::memory_order_relaxed);
    handle->state->redirected_requests.store(0, std::memory_order_relaxed);
}

// ============================================================================
// Hook 2: `OnLoadEnd` Cosmetic CSS & YouTube Scriptlet Injection
// ============================================================================

void prism_cef_host_register_load_end_callback(
    PrismCefHostHandle *handle,
    PrismLoadEndCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const LoadEndSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const LoadEndSlot>(LoadEndSlot{callback, context});
    }
    std::shared_ptr<const LoadEndSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_load_end_slot);
            state.active_load_end_slot = std::move(next_slot);
        }
    }
}

bool prism_cef_host_notify_load_end(
    PrismCefHostHandle *handle,
    const char *page_url,
    int32_t http_status_code
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return notify_load_end_state(handle->state.get(), page_url, http_status_code);
}

bool prism_cef_host_inject_cosmetic_and_script(
    PrismCefHostHandle *handle,
    const char *cosmetic_css,
    const char *scriptlet_js,
    bool youtube_live_guard_active
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }

    const bool has_css = (cosmetic_css != nullptr && cosmetic_css[0] != '\0');
    const bool has_js = (scriptlet_js != nullptr && scriptlet_js[0] != '\0');
    if (!has_css && !has_js) {
        return false;
    }

    auto &state = *handle->state;
    std::string css_copy;
    std::string js_copy;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return false;
        }

        if (has_css) {
            state.last_cosmetic_css = cosmetic_css;
            css_copy = state.last_cosmetic_css;
            state.cosmetic_injection_count += 1;
        }
        if (has_js) {
            state.last_scriptlet_js = scriptlet_js;
            js_copy = state.last_scriptlet_js;
            state.scriptlet_injection_count += 1;
        }
        state.youtube_live_guard_active = youtube_live_guard_active;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        live_browser = state.cef_browser;
#endif
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefFrame> main_frame = (live_browser != nullptr) ? live_browser->GetMainFrame() : nullptr;
    if (main_frame != nullptr) {
        if (has_css) {
            const std::string escaped = js_escape_string_literal(css_copy);
            const std::string css_injector =
                "(function(){var s=document.querySelector('style[data-prism-cosmetic=\"1\"]');"
                "if(!s){s=document.createElement('style');s.setAttribute('data-prism-cosmetic','1');"
                "(document.head||document.documentElement).appendChild(s);}"
                "s.textContent=\"" + escaped + "\";})();";
            main_frame->ExecuteJavaScript(css_injector, "prism://cosmetic.js", 1);
        }
        if (has_js) {
            main_frame->ExecuteJavaScript(js_copy, "prism://scriptlet.js", 1);
        }
    }
#endif

    return true;
}

PrismCefInjectionStats prism_cef_host_get_injection_stats(const PrismCefHostHandle *handle) {
    PrismCefInjectionStats stats{0, 0, false};
    if (handle == nullptr || !handle->state) {
        return stats;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    stats.cosmetic_injection_count = handle->state->cosmetic_injection_count;
    stats.scriptlet_injection_count = handle->state->scriptlet_injection_count;
    stats.youtube_live_guard_active = handle->state->youtube_live_guard_active;
    return stats;
}

size_t prism_cef_host_copy_last_cosmetic_css(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_cosmetic_css, buffer, buffer_size);
}

size_t prism_cef_host_copy_last_scriptlet_js(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_scriptlet_js, buffer, buffer_size);
}

// ============================================================================
// Hook 3: Dual-Target CDP Bridge (`MainTab` / `SidePanel`)
// ============================================================================

void prism_cef_host_register_cdp_response_callback(
    PrismCefHostHandle *handle,
    PrismCdpResponseCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const CdpResponseSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const CdpResponseSlot>(CdpResponseSlot{callback, context});
    }
    std::shared_ptr<const CdpResponseSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_cdp_response_slot);
            state.active_cdp_response_slot = std::move(next_slot);
        }
    }
}

void prism_cef_host_register_cdp_transport_callback(
    PrismCefHostHandle *handle,
    PrismCdpTransportCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const CdpTransportSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const CdpTransportSlot>(CdpTransportSlot{callback, context});
    }
    std::shared_ptr<const CdpTransportSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_cdp_transport_slot);
            state.active_cdp_transport_slot = std::move(next_slot);
        }
    }
}

int32_t prism_cef_host_dispatch_cdp(
    PrismCefHostHandle *handle,
    PrismCefTargetKind target_kind,
    const char *method,
    const char *params_json
) {
    if (handle == nullptr || !handle->state || method == nullptr || method[0] == '\0'
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return -1;
    }
    auto &state = *handle->state;

    // Enforce strict dual-target isolation between MainTab and SidePanel hosts.
    if (state.target_kind != target_kind) {
        deliver_cdp_response_state(
            &state,
            method,
            -1,
            false,
            nullptr,
            "Dual-target CDP mismatch: requested target_kind does not match host target_kind"
        );
        return -1;
    }

    const int32_t message_id = state.next_cdp_message_id.fetch_add(1, std::memory_order_relaxed);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        live_browser = state.cef_browser;
    }
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        CefRefPtr<CefDictionaryValue> params_dict = nullptr;
        if (params_json != nullptr && params_json[0] != '\0') {
            CefRefPtr<CefValue> parsed = CefParseJSON(params_json, JSON_PARSER_RFC);
            if (parsed != nullptr && parsed->GetType() == VTYPE_DICTIONARY) {
                params_dict = parsed->GetDictionary();
            }
        }
        const int dispatched = live_browser->GetHost()->ExecuteDevToolsMethod(
            message_id,
            method,
            params_dict
        );
        return dispatched > 0 ? dispatched : -1;
    }
#endif

    std::shared_ptr<const CdpTransportSlot> transport;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        transport = state.active_cdp_transport_slot;
    }
    if (transport && transport->callback != nullptr) {
        const bool accepted = transport->callback(
            handle,
            target_kind,
            message_id,
            method,
            params_json,
            transport->context
        );
        return accepted ? message_id : -1;
    }

    // Honest reporting: do not fabricate DOM/AXTree payloads when live CEF browser
    // is absent/uninitialized and no external CDP transport has been registered.
    deliver_cdp_response_state(
        &state,
        method,
        message_id,
        false,
        nullptr,
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        "Live CEF browser not initialized (bridge-host-only fallback); call prism_cef_runtime_initialize or register CDP transport"
#else
        "Live CEF runtime not linked (bridge-host-only); register CDP transport or install prebuilt CEF"
#endif
    );
    return message_id;
}

bool prism_cef_host_deliver_cdp_response(
    PrismCefHostHandle *handle,
    const char *method,
    int32_t message_id,
    bool ok,
    const char *payload_json,
    const char *error_message
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return deliver_cdp_response_state(
        handle->state.get(),
        method,
        message_id,
        ok,
        payload_json,
        error_message
    );
}

// ============================================================================
// Hook 4: Tab Hibernation Snapshot & Physical Teardown
// ============================================================================

PrismCefTabSnapshot prism_cef_host_capture_snapshot(PrismCefHostHandle *handle) {
    PrismCefTabSnapshot snapshot;
    snapshot.valid = false;
    snapshot.url[0] = '\0';
    snapshot.title[0] = '\0';
    snapshot.scroll_x = 0.0;
    snapshot.scroll_y = 0.0;
    snapshot.non_sensitive_form_json[0] = '\0';

    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return snapshot;
    }

    auto &state = *handle->state;
    std::lock_guard<std::mutex> lock(state.state_mutex);
    if (state.torn_down.load(std::memory_order_acquire)) {
        return snapshot;
    }

    snapshot.valid = true;
    copy_std_string(state.current_url, snapshot.url, sizeof(snapshot.url));
    copy_std_string(state.current_title, snapshot.title, sizeof(snapshot.title));
    snapshot.scroll_x = state.scroll_x;
    snapshot.scroll_y = state.scroll_y;
    copy_std_string(
        state.non_sensitive_form_json,
        snapshot.non_sensitive_form_json,
        sizeof(snapshot.non_sensitive_form_json)
    );
    return snapshot;
}

bool prism_cef_host_teardown_webcontents(
    PrismCefHostHandle *handle,
    PrismCefTabSnapshot *out_snapshot
) {
    if (handle == nullptr || !handle->state) {
        if (out_snapshot != nullptr) {
            out_snapshot->valid = false;
            out_snapshot->url[0] = '\0';
            out_snapshot->title[0] = '\0';
            out_snapshot->scroll_x = 0.0;
            out_snapshot->scroll_y = 0.0;
            out_snapshot->non_sensitive_form_json[0] = '\0';
        }
        return false;
    }

    auto &state = *handle->state;
    PrismCefHostView *view_to_detach = nil;
    PrismEmbeddedDevToolsWindowTracker *devtools_tracker_to_detach = nil;
    std::shared_ptr<const InterceptorSlot> retired_interceptor;
    std::shared_ptr<const LoadEndSlot> retired_load_end;
    std::shared_ptr<const DisplayCallbacksSlot> retired_display_callbacks;
    std::shared_ptr<const CdpResponseSlot> retired_cdp_response;
    std::shared_ptr<const CdpTransportSlot> retired_cdp_transport;
    std::shared_ptr<const PageEventSlot> retired_page_event;
    std::shared_ptr<const ContextMenuSlot> retired_context_menu;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> browser_to_close;
    CefRefPtr<CefWindow> window_to_close;
    CefRefPtr<CefWindow> devtools_window_to_close;
    CefRefPtr<CefRegistration> devtools_registration_to_release;
    CefRefPtr<CefBrowser> embedded_devtools_browser_to_release;
    CefRefPtr<CefClient> embedded_devtools_client_to_release;
    CefRefPtr<CefBrowserView> browser_view_to_release;
    CefRefPtr<prism_cef_live::PrismCefClient> client_to_release;
#endif
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            if (out_snapshot != nullptr) {
                out_snapshot->valid = false;
                out_snapshot->url[0] = '\0';
                out_snapshot->title[0] = '\0';
                out_snapshot->scroll_x = 0.0;
                out_snapshot->scroll_y = 0.0;
                out_snapshot->non_sensitive_form_json[0] = '\0';
            }
            return false;
        }

        // Capture hibernation snapshot atomically under `state_mutex` before tearing down.
        if (out_snapshot != nullptr) {
            out_snapshot->valid = true;
            copy_std_string(state.current_url, out_snapshot->url, sizeof(out_snapshot->url));
            copy_std_string(state.current_title, out_snapshot->title, sizeof(out_snapshot->title));
            out_snapshot->scroll_x = state.scroll_x;
            out_snapshot->scroll_y = state.scroll_y;
            copy_std_string(
                state.non_sensitive_form_json,
                out_snapshot->non_sensitive_form_json,
                sizeof(out_snapshot->non_sensitive_form_json)
            );
        }

        state.torn_down.store(true, std::memory_order_release);
        state.navigation_generation.fetch_add(1, std::memory_order_acq_rel);

        // Detach all 7 active callback slots under `state_mutex` and reclaim them outside the lock.
        retired_interceptor = std::move(state.active_interceptor_slot);
        retired_load_end = std::move(state.active_load_end_slot);
        retired_display_callbacks = std::move(state.active_display_callbacks_slot);
        retired_cdp_response = std::move(state.active_cdp_response_slot);
        retired_cdp_transport = std::move(state.active_cdp_transport_slot);
        retired_page_event = std::move(state.active_page_event_slot);
        retired_context_menu = std::move(state.active_context_menu_slot);
        state.embedded_devtools_open.store(false, std::memory_order_release);
        state.embedded_devtools_container_view = nil;
        devtools_tracker_to_detach = state.embedded_devtools_window_tracker;
        state.embedded_devtools_window_tracker = nil;
        state.embedded_devtools_width = 0;
        state.embedded_devtools_height = 0;
        state.embedded_devtools_inspect_x = -1;
        state.embedded_devtools_inspect_y = -1;

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        browser_to_close = std::move(state.cef_browser);
        window_to_close = std::move(state.cef_window);
        devtools_window_to_close = std::move(state.embedded_devtools_cef_window);
        devtools_registration_to_release = std::move(state.devtools_registration);
        embedded_devtools_browser_to_release = std::move(state.embedded_devtools_browser);
        embedded_devtools_client_to_release = std::move(state.embedded_devtools_client);
        browser_view_to_release = std::move(state.cef_browser_view);
        client_to_release = std::move(state.cef_client);
        state.live_browser_create_requested = false;
        state.uses_chrome_runtime = false;
        state.created_initial_url.clear();
        state.pending_live_url.clear();
        state.pending_live_reload = false;
#endif
        state.has_live_browser = false;
        state.is_loading = false;
        state.live_can_go_back = false;
        state.live_can_go_forward = false;
        state.history.clear();
        state.history.shrink_to_fit();
        state.history_index = -1;
        state.current_url.clear();
        state.current_title.clear();
        state.current_favicon_url.clear();
        state.last_find_query.clear();
        state.find_active = false;
        state.non_sensitive_form_json.clear();
        state.last_cosmetic_css.clear();
        state.last_scriptlet_js.clear();
        state.last_user_script_js.clear();
        state.last_user_script_origin.clear();
        state.last_user_css.clear();
        state.console_logs.clear();
        state.failed_network_requests.clear();
        state.remodel_active = false;
        state.last_remodel_css.clear();
        state.last_remodel_script.clear();
        view_to_detach = state.host_view;
        state.host_view = nil;
    }

    // Release retired callback slots and detached CEF handles outside `state_mutex`.
    retired_interceptor.reset();
    retired_load_end.reset();
    retired_display_callbacks.reset();
    retired_cdp_response.reset();
    retired_cdp_transport.reset();
    retired_page_event.reset();
    retired_context_menu.reset();
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    devtools_registration_to_release = nullptr;
    embedded_devtools_browser_to_release = nullptr;
    embedded_devtools_client_to_release = nullptr;
    browser_view_to_release = nullptr;
    client_to_release = nullptr;
#endif

    cancel_pending_context_menus_for_state(&state);

    if (devtools_tracker_to_detach != nil) {
        auto detachTracker = ^{
            [devtools_tracker_to_detach detach];
        };
        if ([NSThread isMainThread]) {
            detachTracker();
        } else {
            dispatch_async(dispatch_get_main_queue(), detachTracker);
        }
    }

    if (view_to_detach != nil) {
        auto detachView = ^{
            view_to_detach.onChromeChildVisibilityChanged = nil;
            [view_to_detach detachChromeChildWindow];
            if (view_to_detach.superview != nil) {
                [view_to_detach removeFromSuperview];
            }
        };
        if ([NSThread isMainThread]) {
            detachView();
        } else {
            dispatch_async(dispatch_get_main_queue(), detachView);
        }
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (browser_to_close != nullptr && browser_to_close->GetHost() != nullptr) {
        if (browser_to_close->GetHost()->HasDevTools()) {
            browser_to_close->GetHost()->CloseDevTools();
        }
        browser_to_close->GetHost()->CloseBrowser(true);
    } else if (window_to_close != nullptr) {
        window_to_close->Close();
    }
    if (devtools_window_to_close != nullptr) {
        CefRefPtr<CefWindow> dt_win = devtools_window_to_close;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_shutting_down.load(std::memory_order_acquire) && dt_win != nullptr) {
                dt_win->Close();
            }
        });
    }
#endif

    state.release_active_count_once();
    return true;
}

const char *prism_cef_snapshot_url(const PrismCefTabSnapshot *snapshot) {
    return (snapshot != nullptr) ? snapshot->url : "";
}

const char *prism_cef_snapshot_title(const PrismCefTabSnapshot *snapshot) {
    return (snapshot != nullptr) ? snapshot->title : "";
}

const char *prism_cef_snapshot_form_json(const PrismCefTabSnapshot *snapshot) {
    return (snapshot != nullptr) ? snapshot->non_sensitive_form_json : "";
}

// ============================================================================
// Browser Actions, Browsing Data Clearing, Accept-Language & Real Downloads
// ============================================================================

void prism_cef_host_print(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        live_browser = handle->state->cef_browser;
    }
    if (live_browser != nullptr && live_browser->GetHost() != nullptr) {
        prism_cef_live::run_on_cef_ui_thread([live_browser]() {
            if (!g_shutting_down.load(std::memory_order_acquire)
                && live_browser != nullptr && live_browser->GetHost() != nullptr) {
                live_browser->GetHost()->Print();
            }
        });
    }
#endif
}

void prism_cef_host_show_devtools(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        live_browser = handle->state->cef_browser;
    }
    if (live_browser == nullptr || live_browser->GetHost() == nullptr) {
        return;
    }
    auto showBlock = ^{
        if (g_shutting_down.load(std::memory_order_acquire)
            || !g_runtime_initialized.load(std::memory_order_acquire)) {
            return;
        }
        CefRefPtr<CefBrowserHost> host = live_browser->GetHost();
        if (host == nullptr) {
            return;
        }
        CefWindowInfo devtools_info;
        CefString(&devtools_info.window_name).FromString("Prism DevTools");
        devtools_info.bounds = CefRect(80, 80, 1080, 720);
        CefBrowserSettings devtools_settings;
        host->ShowDevTools(devtools_info, nullptr, devtools_settings, CefPoint());
    };
    if ([NSThread isMainThread]) {
        showBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), showBlock);
    }
#endif
}

void prism_cef_host_view_source(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        live_browser = handle->state->cef_browser;
    }
    if (live_browser != nullptr && live_browser->GetMainFrame() != nullptr) {
        live_browser->GetMainFrame()->ViewSource();
    }
#endif
}

void prism_cef_host_get_source(
    PrismCefHostHandle *handle,
    PrismCefPageSourceCallback callback,
    void *context
) {
    if (callback == nullptr) {
        return;
    }
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            callback(nullptr, context);
        });
        return;
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<CefBrowser> live_browser;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        live_browser = handle->state->cef_browser;
    }
    if (live_browser != nullptr && live_browser->GetMainFrame() != nullptr) {
        CefRefPtr<CefStringVisitor> visitor =
            new prism_cef_live::PrismCefSourceStringVisitor(callback, context);
        live_browser->GetMainFrame()->GetSource(visitor);
        return;
    }
#endif

    dispatch_async(dispatch_get_main_queue(), ^{
        callback(nullptr, context);
    });
}

void prism_cef_runtime_clear_browsing_data(bool clear_cookies, bool clear_cache) {
    prism_cef_runtime_clear_browsing_data_since(clear_cookies, clear_cache, 0);
}

void prism_cef_runtime_clear_browsing_data_since(
    bool clear_cookies,
    bool clear_cache,
    int64_t since_unix_ms
) {
    if (!clear_cookies && !clear_cache) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }

    prism_cef_live::run_on_cef_ui_thread([clear_cookies, clear_cache, since_unix_ms]() {
        if (!g_runtime_initialized.load(std::memory_order_acquire)
            || g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }

        CefRefPtr<CefRequestContext> incognito_ctx;
        {
            std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
            incognito_ctx = prism_cef_live::g_incognito_request_context;
        }

        if (clear_cookies) {
            if (CefRefPtr<CefCookieManager> global_cm = CefCookieManager::GetGlobalManager(nullptr);
                global_cm != nullptr) {
                if (since_unix_ms > 0) {
                    (void)global_cm->VisitAllCookies(
                        new prism_cef_live::PrismSinceTimeCookieDeleteVisitor(since_unix_ms)
                    );
                } else {
                    (void)global_cm->DeleteCookies("", "", nullptr);
                }
            }
            if (incognito_ctx != nullptr) {
                if (CefRefPtr<CefCookieManager> inc_cm = incognito_ctx->GetCookieManager(nullptr);
                    inc_cm != nullptr) {
                    if (since_unix_ms > 0) {
                        (void)inc_cm->VisitAllCookies(
                            new prism_cef_live::PrismSinceTimeCookieDeleteVisitor(since_unix_ms)
                        );
                    } else {
                        (void)inc_cm->DeleteCookies("", "", nullptr);
                    }
                }
            }
        }

        if (clear_cache) {
            if (CefRefPtr<CefRequestContext> global_ctx = CefRequestContext::GetGlobalContext();
                global_ctx != nullptr) {
#if CEF_API_ADDED(14400)
                global_ctx->ClearHttpCache(nullptr);
#endif
                global_ctx->ClearHttpAuthCredentials(nullptr);
            }
            if (incognito_ctx != nullptr) {
#if CEF_API_ADDED(14400)
                incognito_ctx->ClearHttpCache(nullptr);
#endif
                incognito_ctx->ClearHttpAuthCredentials(nullptr);
            }
        }
    });
#else
    (void)since_unix_ms;
#endif
}

void prism_cef_runtime_set_accept_languages(const char *languages_csv) {
    const std::string sanitized = sanitize_accept_languages_csv(languages_csv);
    store_accept_languages_globals(sanitized);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }

    prism_cef_live::run_on_cef_ui_thread([sanitized]() {
        if (!g_runtime_initialized.load(std::memory_order_acquire)
            || g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }
        prism_cef_live::apply_accept_languages_to_context_on_ui(
            CefRequestContext::GetGlobalContext(),
            sanitized
        );
        CefRefPtr<CefRequestContext> incognito_ctx;
        {
            std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
            incognito_ctx = prism_cef_live::g_incognito_request_context;
        }
        prism_cef_live::apply_accept_languages_to_context_on_ui(incognito_ctx, sanitized);
    });
#endif
}

size_t prism_cef_runtime_copy_accept_languages(char *out_buffer, size_t buffer_len) {
    std::string copy;
    {
        std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
        copy = g_accept_languages;
    }
    if (out_buffer != nullptr && buffer_len > 0) {
        const size_t n = std::min(copy.size(), buffer_len - 1);
        std::memcpy(out_buffer, copy.data(), n);
        out_buffer[n] = '\0';
    }
    return copy.size();
}

size_t prism_cef_runtime_copy_primary_locale(char *out_buffer, size_t buffer_len) {
    std::string copy;
    {
        std::lock_guard<std::mutex> lock(g_accept_languages_mutex);
        copy = g_primary_locale;
    }
    if (out_buffer != nullptr && buffer_len > 0) {
        const size_t n = std::min(copy.size(), buffer_len - 1);
        std::memcpy(out_buffer, copy.data(), n);
        out_buffer[n] = '\0';
    }
    return copy.size();
}

void prism_cef_runtime_set_font_sizes(int32_t default_font_size_pt, int32_t minimum_font_size_pt) {
    const int32_t clamped_default = std::clamp<int32_t>(default_font_size_pt, 9, 72);
    const int32_t clamped_min = std::clamp<int32_t>(minimum_font_size_pt, 0, 36);
    g_default_font_size_pt.store(clamped_default, std::memory_order_release);
    g_minimum_font_size_pt.store(clamped_min, std::memory_order_release);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }

    prism_cef_live::run_on_cef_ui_thread([clamped_default, clamped_min]() {
        if (!g_runtime_initialized.load(std::memory_order_acquire)
            || g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }
        prism_cef_live::apply_font_sizes_to_context_on_ui(
            CefRequestContext::GetGlobalContext(),
            clamped_default,
            clamped_min
        );
        CefRefPtr<CefRequestContext> incognito_ctx;
        {
            std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
            incognito_ctx = prism_cef_live::g_incognito_request_context;
        }
        prism_cef_live::apply_font_sizes_to_context_on_ui(incognito_ctx, clamped_default, clamped_min);
        prism_cef_live::notify_live_hosts_webprefs_changed_on_ui();
    });
#endif
}

void prism_cef_runtime_set_download_callbacks(
    PrismCefBeforeDownloadCallback on_before_download,
    PrismCefDownloadUpdatedCallback on_download_updated,
    void *context
) {
    std::lock_guard<std::mutex> lock(g_download_callback_mutex);
    g_before_download_callback = on_before_download;
    g_download_updated_callback = on_download_updated;
    g_download_callback_context =
        (on_before_download != nullptr || on_download_updated != nullptr) ? context : nullptr;
}

void prism_cef_download_cancel(uint32_t download_id) {
    {
        std::lock_guard<std::mutex> lock(g_pending_cancel_downloads_mutex);
        g_pending_cancel_download_ids.insert(download_id);
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        return;
    }
    CefRefPtr<CefDownloadItemCallback> active_cb;
    {
        std::lock_guard<std::mutex> lock(prism_cef_live::g_active_download_callbacks_mutex);
        auto it = prism_cef_live::g_active_download_callbacks.find(download_id);
        if (it != prism_cef_live::g_active_download_callbacks.end()) {
            active_cb = it->second;
            prism_cef_live::g_active_download_callbacks.erase(it);
        }
    }
    if (active_cb != nullptr) {
        prism_cef_live::run_on_cef_ui_thread([active_cb]() {
            if (!g_shutting_down.load(std::memory_order_acquire)) {
                active_cb->Cancel();
            }
        });
    }
#endif
}

// ============================================================================
// Chrome Extensions Support C ABI Implementation
// ============================================================================

const char *prism_cef_chromium_version(void) {
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    return MAKE_STRING(CHROME_VERSION_MAJOR) "."
           MAKE_STRING(CHROME_VERSION_MINOR) "."
           MAKE_STRING(CHROME_VERSION_BUILD) "."
           MAKE_STRING(CHROME_VERSION_PATCH);
#else
    return "156.0.8078.149";
#endif
}

size_t prism_cef_register_extension_paths(
    const char * const *paths,
    size_t count
) {
    std::vector<std::string> next_paths;
    if (paths != nullptr && count > 0) {
        next_paths.reserve(count);
        std::unordered_set<std::string> seen;
        for (size_t i = 0; i < count; ++i) {
            const char *raw = paths[i];
            if (raw == nullptr || raw[0] == '\0') {
                continue;
            }
            std::string normalized(raw);
            while (normalized.size() > 1 && normalized.back() == '/') {
                normalized.pop_back();
            }
            if (!normalized.empty() && seen.insert(normalized).second) {
                next_paths.push_back(std::move(normalized));
            }
        }
    }
    std::lock_guard<std::mutex> lock(g_extension_paths_mutex);
    g_registered_extension_paths = std::move(next_paths);
    return g_registered_extension_paths.size();
}

size_t prism_cef_registered_extension_path_count(void) {
    std::lock_guard<std::mutex> lock(g_extension_paths_mutex);
    return g_registered_extension_paths.size();
}

size_t prism_cef_copy_registered_extension_paths(
    char *buffer,
    size_t buffer_size
) {
    std::string joined;
    {
        std::lock_guard<std::mutex> lock(g_extension_paths_mutex);
        for (const std::string &dir : g_registered_extension_paths) {
            if (!joined.empty()) {
                joined.push_back(',');
            }
            joined.append(dir);
        }
    }
    return copy_std_string(joined, buffer, buffer_size);
}

bool prism_cef_host_inject_user_script(
    PrismCefHostHandle *handle,
    const char *script_utf8,
    const char *origin_url
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return inject_user_script_state(handle->state.get(), script_utf8, origin_url);
}

bool prism_cef_host_inject_user_css(
    PrismCefHostHandle *handle,
    const char *css_utf8
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return inject_user_css_state(handle->state.get(), css_utf8, nullptr);
}

PrismCefUserInjectionStats prism_cef_host_get_user_injection_stats(
    const PrismCefHostHandle *handle
) {
    PrismCefUserInjectionStats stats{0, 0};
    if (handle == nullptr || !handle->state) {
        return stats;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    stats.user_script_injection_count = handle->state->user_script_injection_count;
    stats.user_css_injection_count = handle->state->user_css_injection_count;
    return stats;
}

size_t prism_cef_host_copy_last_user_script(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_user_script_js, buffer, buffer_size);
}

size_t prism_cef_host_copy_last_user_script_origin(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_user_script_origin, buffer, buffer_size);
}

size_t prism_cef_host_copy_last_user_css(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_user_css, buffer, buffer_size);
}

size_t prism_cef_set_extension_content_scripts(
    const PrismCefExtensionContentScriptRule *rules,
    size_t count
) {
    std::vector<ExtensionContentScriptRuleOwned> next_rules;
    size_t enabled_count = 0;
    if (rules != nullptr && count > 0) {
        next_rules.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            const auto &src = rules[i];
            if (src.extension_id == nullptr || src.extension_id[0] == '\0'
                || src.matches_newline_separated == nullptr) {
                continue;
            }
            ExtensionContentScriptRuleOwned owned;
            owned.extension_id = src.extension_id;
            owned.extension_name =
                (src.extension_name != nullptr) ? src.extension_name : src.extension_id;
            owned.extension_version =
                (src.extension_version != nullptr) ? src.extension_version : "0.0.0";
            owned.matches = split_newline_patterns(src.matches_newline_separated);
            if (owned.matches.empty()) {
                continue;
            }
            owned.exclude_matches = split_newline_patterns(src.exclude_matches_newline_separated);
            if (src.css_utf8 != nullptr) {
                owned.css_utf8 = src.css_utf8;
            }
            if (src.js_utf8 != nullptr) {
                owned.js_utf8 = src.js_utf8;
            }
            owned.run_at = src.run_at;
            owned.enabled = src.enabled;
            if (owned.enabled) {
                ++enabled_count;
            }
            next_rules.push_back(std::move(owned));
        }
    }
    std::lock_guard<std::mutex> lock(g_content_scripts_mutex);
    g_extension_content_scripts = std::move(next_rules);
    return enabled_count;
}

void prism_cef_clear_extension_content_scripts(void) {
    std::lock_guard<std::mutex> lock(g_content_scripts_mutex);
    g_extension_content_scripts.clear();
}

size_t prism_cef_host_apply_extension_content_scripts(
    PrismCefHostHandle *handle,
    const char *page_url,
    PrismCefContentScriptRunAt run_at
) {
    if (handle == nullptr || !handle->state) {
        return 0;
    }
    return apply_extension_content_scripts_state(handle->state.get(), page_url, run_at);
}

void prism_cef_set_chrome_web_store_install_callback(
    PrismChromeWebStoreInstallCallback callback,
    void *context
) {
    std::lock_guard<std::mutex> lock(g_cws_callback_mutex);
    g_cws_install_callback = callback;
    g_cws_install_callback_context = (callback != nullptr) ? context : nullptr;
}

bool prism_cef_notify_chrome_web_store_page(
    PrismCefHostHandle *handle,
    const char *page_url,
    const char *page_title
) {
    PrismCefHostState *state = (handle != nullptr && handle->state) ? handle->state.get() : nullptr;
    return notify_chrome_web_store_page_state(state, page_url, page_title);
}

bool prism_cef_parse_chrome_web_store_url(
    const char *url,
    char *out_ext_id,
    size_t out_ext_id_cap
) {
    if (out_ext_id != nullptr && out_ext_id_cap > 0) {
        out_ext_id[0] = '\0';
    }
    if (url == nullptr || url[0] == '\0') {
        return false;
    }
    std::string ext_id;
    if (!parse_chrome_web_store_url_str(std::string(url), ext_id)) {
        return false;
    }
    if (out_ext_id != nullptr && out_ext_id_cap > 0) {
        (void)copy_std_string(ext_id, out_ext_id, out_ext_id_cap);
    }
    return true;
}

bool prism_cef_is_valid_chrome_extension_id(const char *ext_id) {
    if (ext_id == nullptr) {
        return false;
    }
    return is_valid_chrome_extension_id_str(std::string(ext_id));
}

bool prism_cef_extension_url_matches_pattern(
    const char *url,
    const char *pattern
) {
    if (url == nullptr || pattern == nullptr) {
        return false;
    }
    return extension_url_matches_pattern_str(std::string(url), std::string(pattern));
}

bool prism_cef_crx_parse_header(
    const uint8_t *data,
    size_t data_len,
    PrismCefCrxHeaderInfo *out_info
) {
    PrismCefCrxHeaderInfo info{};
    info.valid = false;

    auto finish = [&](const char *err) -> bool {
        if (err != nullptr) {
            copy_cstr_bounded(info.error_message, sizeof(info.error_message), err);
        }
        if (out_info != nullptr) {
            *out_info = info;
        }
        return info.valid;
    };

    if (data == nullptr || data_len < 12) {
        return finish("CRX buffer is empty or shorter than minimum 12-byte header");
    }

    // Verify magic "Cr24" (0x43, 0x72, 0x32, 0x34).
    if (data[0] != 'C' || data[1] != 'r' || data[2] != '2' || data[3] != '4') {
        return finish("Invalid CRX magic header (expected 'Cr24')");
    }

    const uint32_t version = read_u32_le(data, 4);
    info.format_version = version;

    size_t zip_offset = 0;
    if (version == 3) {
        const uint32_t header_len = read_u32_le(data, 8);
        info.header_length = header_len;
        if (static_cast<uint64_t>(header_len) > static_cast<uint64_t>(data_len - 12)) {
            return finish("CRX3 header_length exceeds buffer bounds");
        }
        zip_offset = 12U + static_cast<size_t>(header_len);
        if (header_len > 0) {
            const std::string crx_id =
                extract_crx3_id_from_header_protobuf(data + 12, static_cast<size_t>(header_len));
            if (is_valid_chrome_extension_id_str(crx_id)) {
                copy_std_string(crx_id, info.crx_id, sizeof(info.crx_id));
            }
        }
    } else if (version == 2) {
        if (data_len < 16) {
            return finish("CRX2 buffer shorter than 16-byte header");
        }
        const uint32_t pubkey_len = read_u32_le(data, 8);
        const uint32_t sig_len = read_u32_le(data, 12);
        const uint64_t combined =
            static_cast<uint64_t>(pubkey_len) + static_cast<uint64_t>(sig_len);
        if (combined > static_cast<uint64_t>(data_len - 16)) {
            return finish("CRX2 public key / signature length exceeds buffer bounds");
        }
        info.header_length = static_cast<uint32_t>(
            std::min<uint64_t>(combined, UINT32_MAX)
        );
        zip_offset = 16U + static_cast<size_t>(combined);
    } else {
        return finish("Unsupported CRX format version (only CRX2 and CRX3 are supported)");
    }

    if (data_len - zip_offset < 4) {
        return finish("CRX package contains no ZIP payload after header");
    }
    // Validate ZIP Local File Header (PK\x03\x04) or Empty Archive EOCD (PK\x05\x06).
    const uint32_t zip_sig = read_u32_le(data, zip_offset);
    if (zip_sig != 0x04034b50U && zip_sig != 0x06054b50U) {
        return finish("CRX payload does not begin with a valid ZIP signature");
    }

    info.valid = true;
    info.zip_offset = zip_offset;
    info.zip_length = data_len - zip_offset;
    return finish(nullptr);
}

bool prism_cef_zip_entry_path_is_safe(const char *entry_path) {
    if (entry_path == nullptr) {
        return false;
    }
    return zip_entry_path_is_safe_str(std::string(entry_path));
}

bool prism_cef_zip_validate_archive_no_zip_slip(
    const char *zip_path,
    char *error_buf,
    size_t error_buf_size
) {
    if (error_buf != nullptr && error_buf_size > 0) {
        error_buf[0] = '\0';
    }
    if (zip_path == nullptr) {
        copy_cstr_bounded(error_buf, error_buf_size, "ZIP path is NULL");
        return false;
    }
    std::string err;
    const bool ok = zip_validate_archive_file(std::string(zip_path), err);
    if (!ok) {
        copy_cstr_bounded(error_buf, error_buf_size, err.c_str());
    }
    return ok;
}

size_t prism_cef_extension_resolve_localized_string(
    const char *raw_text,
    const char *extension_dir,
    const char *default_locale,
    const char *preferred_locale,
    char *out_buf,
    size_t out_buf_size
) {
    if (raw_text == nullptr) {
        copy_cstr_bounded(out_buf, out_buf_size, "");
        return 0;
    }
    const std::string resolved = resolve_localized_extension_string_str(
        std::string(raw_text),
        extension_dir != nullptr ? std::string(extension_dir) : std::string(),
        default_locale != nullptr ? std::string(default_locale) : std::string(),
        preferred_locale != nullptr ? std::string(preferred_locale) : std::string()
    );
    return copy_std_string(resolved, out_buf, out_buf_size);
}

// ============================================================================
// Live Debug, Screenshot, Page Remodeling & Native Page Event Bridge (BP-04)
// ============================================================================

void prism_cef_host_register_page_event_callback(
    PrismCefHostHandle *handle,
    PrismCefPageEventCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const PageEventSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const PageEventSlot>(PageEventSlot{callback, context});
    }
    std::shared_ptr<const PageEventSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_page_event_slot);
            state.active_page_event_slot = std::move(next_slot);
        }
    }
    retired_slot.reset();
    if (callback == nullptr) {
        // Wait for any in-flight page event callback on another thread to complete so the
        // caller can safely release `context` immediately upon return.
        std::lock_guard<std::mutex> drain_lock(state.page_event_dispatch_mutex);
    }
}

bool prism_cef_host_record_console_message(
    PrismCefHostHandle *handle,
    PrismCefConsoleLogLevel level,
    const char *message,
    const char *source,
    int32_t line
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return record_console_message_state(handle->state.get(), level, message, source, line);
}

size_t prism_cef_host_copy_console_logs_json(
    const PrismCefHostHandle *handle,
    PrismCefConsoleLogLevel min_level,
    size_t limit,
    char *buffer,
    size_t buffer_size
) {
    const bool probe_only = (buffer == nullptr && buffer_size == 0);
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        if (probe_only) {
            return 2;
        }
        copy_cstr_bounded(buffer, buffer_size, "[]");
        return (buffer != nullptr && buffer_size >= 3) ? 2 : 0;
    }

    std::vector<ConsoleLogEntryOwned> filtered;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        if (handle->state->torn_down.load(std::memory_order_acquire)) {
            if (probe_only) {
                return 2;
            }
            copy_cstr_bounded(buffer, buffer_size, "[]");
            return (buffer != nullptr && buffer_size >= 3) ? 2 : 0;
        }
        filtered.reserve(handle->state->console_logs.size());
        for (const auto &entry : handle->state->console_logs) {
            if (static_cast<int32_t>(entry.level) >= static_cast<int32_t>(min_level)) {
                filtered.push_back(entry);
            }
        }
    }

    const size_t effective_limit =
        (limit == 0 || limit > kMaxDebugRingBufferEntries) ? kMaxDebugRingBufferEntries : limit;
    const size_t start_index =
        (filtered.size() > effective_limit) ? (filtered.size() - effective_limit) : 0;

    std::vector<std::string> items;
    items.reserve(filtered.size() - start_index);
    size_t total_len = 2; // "[]"
    for (size_t i = start_index; i < filtered.size(); ++i) {
        const auto &e = filtered[i];
        std::string item;
        item.reserve(96 + e.message.size() + e.source.size());
        item += "{\"level\":\"";
        item += console_level_to_cstr(e.level);
        item += "\",\"message\":\"";
        item += json_escape_string(e.message);
        item += "\",\"source\":\"";
        item += json_escape_string(e.source);
        item += "\",\"line\":";
        item += std::to_string(e.line);
        item += ",\"timestamp\":";
        item += std::to_string(e.timestamp_ms);
        item.push_back('}');
        if (!items.empty()) {
            total_len += 1; // ','
        }
        total_len += item.size();
        items.push_back(std::move(item));
    }

    if (probe_only) {
        return total_len;
    }
    if (buffer == nullptr || buffer_size == 0) {
        return 0;
    }
    if (buffer_size < 3) {
        buffer[0] = '\0';
        return 0;
    }

    const size_t max_payload = buffer_size - 1;
    size_t first_kept = 0;
    if (total_len > max_payload) {
        // Drop oldest entries so the caller always receives a valid JSON array of newest logs.
        size_t kept_len = 2;
        first_kept = items.size();
        for (size_t idx = items.size(); idx > 0; --idx) {
            const size_t add = items[idx - 1].size() + (first_kept < items.size() ? 1 : 0);
            if (kept_len + add > max_payload) {
                break;
            }
            kept_len += add;
            first_kept = idx - 1;
        }
    }

    std::string json;
    json.reserve(std::min(total_len, max_payload));
    json.push_back('[');
    for (size_t i = first_kept; i < items.size(); ++i) {
        if (i > first_kept) {
            json.push_back(',');
        }
        json.append(items[i]);
    }
    json.push_back(']');
    return copy_std_string(json, buffer, buffer_size);
}

void prism_cef_host_clear_console_logs(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    handle->state->console_logs.clear();
}

bool prism_cef_host_record_failed_network_request(
    PrismCefHostHandle *handle,
    const char *method,
    const char *url,
    const char *resource_type,
    int32_t status_code,
    const char *error_text
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return record_failed_network_request_state(
        handle->state.get(),
        method,
        url,
        resource_type,
        status_code,
        error_text
    );
}

size_t prism_cef_host_copy_failed_network_requests_json(
    const PrismCefHostHandle *handle,
    size_t limit,
    char *buffer,
    size_t buffer_size
) {
    const bool probe_only = (buffer == nullptr && buffer_size == 0);
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        if (probe_only) {
            return 2;
        }
        copy_cstr_bounded(buffer, buffer_size, "[]");
        return (buffer != nullptr && buffer_size >= 3) ? 2 : 0;
    }

    std::vector<FailedNetworkRequestOwned> snapshot;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        if (handle->state->torn_down.load(std::memory_order_acquire)) {
            if (probe_only) {
                return 2;
            }
            copy_cstr_bounded(buffer, buffer_size, "[]");
            return (buffer != nullptr && buffer_size >= 3) ? 2 : 0;
        }
        snapshot.assign(
            handle->state->failed_network_requests.begin(),
            handle->state->failed_network_requests.end()
        );
    }

    const size_t effective_limit =
        (limit == 0 || limit > kMaxDebugRingBufferEntries) ? kMaxDebugRingBufferEntries : limit;
    const size_t start_index =
        (snapshot.size() > effective_limit) ? (snapshot.size() - effective_limit) : 0;

    std::vector<std::string> items;
    items.reserve(snapshot.size() - start_index);
    size_t total_len = 2; // "[]"
    for (size_t i = start_index; i < snapshot.size(); ++i) {
        const auto &e = snapshot[i];
        std::string item;
        item.reserve(128 + e.url.size() + e.error_text.size());
        item += "{\"method\":\"";
        item += json_escape_string(e.method);
        item += "\",\"url\":\"";
        item += json_escape_string(e.url);
        item += "\",\"resource_type\":\"";
        item += json_escape_string(e.resource_type);
        item += "\",\"status_code\":";
        item += std::to_string(e.status_code);
        item += ",\"error_text\":\"";
        item += json_escape_string(e.error_text);
        item += "\",\"timestamp\":";
        item += std::to_string(e.timestamp_ms);
        item.push_back('}');
        if (!items.empty()) {
            total_len += 1; // ','
        }
        total_len += item.size();
        items.push_back(std::move(item));
    }

    if (probe_only) {
        return total_len;
    }
    if (buffer == nullptr || buffer_size == 0) {
        return 0;
    }
    if (buffer_size < 3) {
        buffer[0] = '\0';
        return 0;
    }

    const size_t max_payload = buffer_size - 1;
    size_t first_kept = 0;
    if (total_len > max_payload) {
        size_t kept_len = 2;
        first_kept = items.size();
        for (size_t idx = items.size(); idx > 0; --idx) {
            const size_t add = items[idx - 1].size() + (first_kept < items.size() ? 1 : 0);
            if (kept_len + add > max_payload) {
                break;
            }
            kept_len += add;
            first_kept = idx - 1;
        }
    }

    std::string json;
    json.reserve(std::min(total_len, max_payload));
    json.push_back('[');
    for (size_t i = first_kept; i < items.size(); ++i) {
        if (i > first_kept) {
            json.push_back(',');
        }
        json.append(items[i]);
    }
    json.push_back(']');
    return copy_std_string(json, buffer, buffer_size);
}

void prism_cef_host_clear_failed_network_requests(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    handle->state->failed_network_requests.clear();
}

size_t prism_cef_host_capture_png_base64(
    PrismCefHostHandle *handle,
    double x,
    double y,
    double width,
    double height,
    char *buffer,
    size_t buffer_size
) {
    if (buffer != nullptr && buffer_size > 0) {
        buffer[0] = '\0';
    }
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return 0;
    }

    const std::shared_ptr<PrismCefHostState> state = handle->state;
    __block std::string encoded_b64;
    auto performCapture = ^{
        if (state->torn_down.load(std::memory_order_acquire)) {
            return;
        }
        PrismCefHostView *view = nil;
        {
            std::lock_guard<std::mutex> lock(state->state_mutex);
            if (!state->torn_down.load(std::memory_order_acquire)) {
                view = state->host_view;
            }
        }
        if (view != nil) {
            encoded_b64 = capture_view_png_base64_on_main(view, x, y, width, height);
        }
    };

    if ([NSThread isMainThread]) {
        performCapture();
    } else {
        dispatch_sync(dispatch_get_main_queue(), performCapture);
    }

    if (encoded_b64.empty()) {
        return 0;
    }
    // Probe mode: caller passes (NULL, 0) to query the exact Base64 payload byte length.
    if (buffer == nullptr && buffer_size == 0) {
        return encoded_b64.size();
    }
    if (buffer == nullptr || buffer_size < encoded_b64.size() + 1) {
        if (buffer != nullptr && buffer_size > 0) {
            buffer[0] = '\0';
        }
        return 0;
    }
    std::memcpy(buffer, encoded_b64.data(), encoded_b64.size());
    buffer[encoded_b64.size()] = '\0';
    return encoded_b64.size();
}

bool prism_cef_host_apply_remodel_css_and_script(
    PrismCefHostHandle *handle,
    const char *css_utf8,
    const char *script_utf8
) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return apply_remodel_css_and_script_state(handle->state.get(), css_utf8, script_utf8);
}

bool prism_cef_host_clear_remodel(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return false;
    }
    return clear_remodel_state(handle->state.get());
}

bool prism_cef_host_is_remodel_active(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return handle->state->remodel_active;
}

size_t prism_cef_host_copy_last_remodel_css(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_remodel_css, buffer, buffer_size);
}

size_t prism_cef_host_copy_last_remodel_script(
    const PrismCefHostHandle *handle,
    char *buffer,
    size_t buffer_size
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        copy_cstr_bounded(buffer, buffer_size, "");
        return 0;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return copy_std_string(handle->state->last_remodel_script, buffer, buffer_size);
}

// ============================================================================
// EXT-01: Unmanaged Chrome Window Suppression, CRX Public Key Extraction,
// Runtime Extension Load Tracking & Direct Page Event Channel
// ============================================================================

void prism_cef_set_suppressed_chrome_window_url_callback(
    PrismSuppressedChromeWindowURLCallback callback,
    void *context
) {
    std::lock_guard<std::mutex> lock(g_suppressed_chrome_window_mutex);
    g_suppressed_chrome_window_url_callback = callback;
    g_suppressed_chrome_window_url_context = (callback != nullptr) ? context : nullptr;
}

size_t prism_cef_crx_extract_public_key_base64(
    const uint8_t *data,
    size_t data_len,
    char *out_buf,
    size_t out_buf_size
) {
    const bool probe_only = (out_buf == nullptr && out_buf_size == 0);
    if (!probe_only && out_buf != nullptr && out_buf_size > 0) {
        out_buf[0] = '\0';
    }
    if (data == nullptr || data_len < 12) {
        return 0;
    }
    if (data[0] != 'C' || data[1] != 'r' || data[2] != '2' || data[3] != '4') {
        return 0;
    }

    const uint32_t version = read_u32_le(data, 4);
    std::string public_key_der;
    if (version == 3) {
        const uint32_t header_len = read_u32_le(data, 8);
        if (header_len == 0
            || static_cast<uint64_t>(header_len) > static_cast<uint64_t>(data_len - 12)) {
            return 0;
        }
        const uint8_t *header_ptr = data + 12;
        const size_t header_size = static_cast<size_t>(header_len);
        const std::string crx_id = extract_crx3_id_from_header_protobuf(header_ptr, header_size);
        public_key_der =
            extract_crx3_public_key_der_from_header_protobuf(header_ptr, header_size, crx_id);
    } else if (version == 2) {
        if (data_len < 16) {
            return 0;
        }
        const uint32_t pubkey_len = read_u32_le(data, 8);
        const uint32_t sig_len = read_u32_le(data, 12);
        const uint64_t combined =
            static_cast<uint64_t>(pubkey_len) + static_cast<uint64_t>(sig_len);
        if (pubkey_len == 0
            || pubkey_len > 65536
            || combined > static_cast<uint64_t>(data_len - 16)) {
            return 0;
        }
        public_key_der.assign(
            reinterpret_cast<const char *>(data + 16),
            static_cast<size_t>(pubkey_len)
        );
    } else {
        return 0;
    }

    if (public_key_der.empty()) {
        return 0;
    }

    const std::string b64 = base64_encode_bytes(public_key_der.data(), public_key_der.size());
    if (b64.empty()) {
        return 0;
    }
    if (probe_only) {
        return b64.size();
    }
    if (out_buf == nullptr || out_buf_size < b64.size() + 1) {
        if (out_buf != nullptr && out_buf_size > 0) {
            out_buf[0] = '\0';
        }
        return 0;
    }
    std::memcpy(out_buf, b64.data(), b64.size());
    out_buf[b64.size()] = '\0';
    return b64.size();
}

bool prism_cef_is_extension_loaded_in_runtime(const char *install_path) {
    if (install_path == nullptr || install_path[0] == '\0') {
        return false;
    }
    const std::string normalized = normalize_extension_dir_key(std::string(install_path));
    if (normalized.empty()) {
        return false;
    }
    std::lock_guard<std::mutex> lock(g_runtime_loaded_extensions_mutex);
    return g_runtime_loaded_extension_paths.find(normalized)
        != g_runtime_loaded_extension_paths.end();
}

size_t prism_cef_extract_extension_id_from_path(
    const char *install_path,
    char *out_buf,
    size_t out_buf_size
) {
    if (install_path == nullptr || install_path[0] == '\0') {
        copy_cstr_bounded(out_buf, out_buf_size, "");
        return 0;
    }
    const std::string normalized = normalize_extension_dir_key(std::string(install_path));
    const std::string ext_id = extract_extension_id_from_dir_path(normalized);
    return copy_std_string(ext_id, out_buf, out_buf_size);
}

void prism_cef_set_chrome_web_store_installed_extensions_json(const char *json_utf8) {
    std::lock_guard<std::mutex> lock(g_cws_installed_extensions_mutex);
    if (json_utf8 == nullptr || json_utf8[0] == '\0') {
        g_cws_installed_extensions_json = "{}";
    } else {
        g_cws_installed_extensions_json.assign(json_utf8);
    }
}

bool prism_cef_host_sync_chrome_web_store_ui(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::string current_url;
    {
        std::lock_guard<std::mutex> lock(handle->state->state_mutex);
        current_url = handle->state->current_url;
    }
    std::string ext_id;
    const bool is_detail = parse_chrome_web_store_url_str(current_url, ext_id);
    const std::string lower_url = to_ascii_lower(current_url);
    const bool is_store_origin =
        lower_url.find("https://chromewebstore.google.com") == 0
        || lower_url.find("https://chrome.google.com/webstore") == 0;
    if (!is_detail && !is_store_origin) {
        return false;
    }
    return inject_cws_install_button_interceptor_state(handle->state.get(), ext_id);
}

bool prism_cef_host_post_page_event(
    PrismCefHostHandle *handle,
    const char *payload_json
) {
    if (handle == nullptr || !handle->state || payload_json == nullptr || payload_json[0] == '\0') {
        return false;
    }
    std::string tagged;
    tagged.reserve(kPrismBridgeEventPrefixLen + std::strlen(payload_json));
    tagged.append(kPrismBridgeEventPrefix, kPrismBridgeEventPrefixLen);
    tagged.append(payload_json);
    return record_console_message_state(
        handle->state.get(),
        PrismCefConsoleLogLevelVerbose,
        tagged.c_str(),
        "prism://bridge-event",
        0
    );
}

// ============================================================================
// CEF-BITWARDEN-DEVTOOLS-PREFS C ABI Implementations
// ============================================================================

static bool set_staged_pref_and_dispatch(const char *key, StagedPrefValue val) {
    if (!is_allowed_browser_pref_key(key)) {
        return false;
    }
    const std::string key_str(key);
    {
        std::lock_guard<std::mutex> lock(g_staged_prefs_mutex);
        g_staged_prefs[key_str] = val;
    }

    if ((key_str == "intl.accept_languages" || key_str == "intl.selected_languages")
        && val.kind == StagedPrefValue::Kind::String) {
        const std::string sanitized = sanitize_accept_languages_csv(val.str_val.c_str());
        store_accept_languages_globals(sanitized);
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (g_runtime_initialized.load(std::memory_order_acquire)
        && !g_shutting_down.load(std::memory_order_acquire)) {
        const bool is_webpref = has_ascii_prefix_ci(key_str.c_str(), "webkit.webprefs.");
        prism_cef_live::run_on_cef_ui_thread([key_str, val, is_webpref]() {
            if (!g_runtime_initialized.load(std::memory_order_acquire)
                || g_shutting_down.load(std::memory_order_acquire)) {
                return;
            }
            prism_cef_live::apply_single_pref_to_context_on_ui(
                CefRequestContext::GetGlobalContext(),
                key_str,
                val
            );
            CefRefPtr<CefRequestContext> incognito_ctx;
            {
                std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
                incognito_ctx = prism_cef_live::g_incognito_request_context;
            }
            if (incognito_ctx != nullptr) {
                StagedPrefValue incognito_val = val;
                {
                    std::lock_guard<std::mutex> lock(g_staged_prefs_mutex);
                    const auto it = g_staged_incognito_prefs.find(key_str);
                    if (it != g_staged_incognito_prefs.end()) {
                        incognito_val = it->second;
                    }
                }
                prism_cef_live::apply_single_pref_to_context_on_ui(incognito_ctx, key_str, incognito_val);
            }
            if (is_webpref) {
                prism_cef_live::notify_live_hosts_webprefs_changed_on_ui();
            }
        });
    }
#endif
    return true;
}

bool prism_cef_runtime_is_allowed_pref_key(const char *key) {
    return is_allowed_browser_pref_key(key);
}

bool prism_cef_is_allowed_extension_popout_url(const char *url) {
    return is_allowed_extension_popout_url(url);
}

bool prism_cef_runtime_set_pref_bool(const char *key, bool value) {
    StagedPrefValue staged;
    staged.kind = StagedPrefValue::Kind::Bool;
    staged.bool_val = value;
    return set_staged_pref_and_dispatch(key, std::move(staged));
}

bool prism_cef_runtime_set_incognito_pref_bool(const char *key, bool value) {
    if (!is_allowed_browser_pref_key(key)) {
        return false;
    }
    const std::string key_str(key);
    StagedPrefValue staged;
    staged.kind = StagedPrefValue::Kind::Bool;
    staged.bool_val = value;
    {
        std::lock_guard<std::mutex> lock(g_staged_prefs_mutex);
        g_staged_incognito_prefs[key_str] = staged;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (g_runtime_initialized.load(std::memory_order_acquire)
        && !g_shutting_down.load(std::memory_order_acquire)) {
        prism_cef_live::run_on_cef_ui_thread([key_str, staged]() {
            if (!g_runtime_initialized.load(std::memory_order_acquire)
                || g_shutting_down.load(std::memory_order_acquire)) {
                return;
            }
            CefRefPtr<CefRequestContext> incognito_ctx;
            {
                std::lock_guard<std::mutex> lock(prism_cef_live::g_incognito_context_mutex);
                incognito_ctx = prism_cef_live::g_incognito_request_context;
            }
            if (incognito_ctx != nullptr) {
                prism_cef_live::apply_single_pref_to_context_on_ui(incognito_ctx, key_str, staged);
            }
        });
    }
#endif
    return true;
}

bool prism_cef_runtime_set_pref_int(const char *key, int32_t value) {
    StagedPrefValue staged;
    staged.kind = StagedPrefValue::Kind::Int;
    staged.int_val = value;
    return set_staged_pref_and_dispatch(key, std::move(staged));
}

bool prism_cef_runtime_set_pref_string(const char *key, const char *value) {
    if (value == nullptr) {
        return false;
    }
    StagedPrefValue staged;
    staged.kind = StagedPrefValue::Kind::String;
    staged.str_val.assign(value);
    return set_staged_pref_and_dispatch(key, std::move(staged));
}

bool prism_cef_runtime_set_font_families(
    const char *standard_family,
    const char *serif_family,
    const char *sans_serif_family,
    const char *fixed_family
) {
    const std::string std_font = sanitize_font_family_name(standard_family);
    const std::string serif_font = sanitize_font_family_name(serif_family);
    const std::string sans_font = sanitize_font_family_name(sans_serif_family);
    const std::string fixed_font = sanitize_font_family_name(fixed_family);

    if (std_font.empty() && serif_font.empty() && sans_font.empty() && fixed_font.empty()) {
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(g_font_families_mutex);
        if (!std_font.empty()) {
            g_font_families.standard = std_font;
        }
        if (!serif_font.empty()) {
            g_font_families.serif = serif_font;
        }
        if (!sans_font.empty()) {
            g_font_families.sans_serif = sans_font;
        }
        if (!fixed_font.empty()) {
            g_font_families.fixed = fixed_font;
        }
    }

    // Store sanitized families without mutating global `CefRequestContext` `webkit.webprefs.fonts.*`
    // so `chrome-extension://` popup panels retain their native extension typography; webpage font
    // families are applied exclusively to `http(s)` tabs by `TypographyAndZoomApplier`.
    return true;
}

void prism_cef_runtime_set_hardware_acceleration_enabled(bool enabled) {
    g_hardware_acceleration_enabled.store(enabled, std::memory_order_release);
}

bool prism_cef_runtime_is_hardware_acceleration_enabled(void) {
    return g_hardware_acceleration_enabled.load(std::memory_order_acquire);
}

void prism_cef_host_set_context_menu_callback(
    PrismCefHostHandle *handle,
    PrismContextMenuCallback callback,
    void *context
) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    auto &state = *handle->state;
    std::shared_ptr<const ContextMenuSlot> next_slot;
    if (callback != nullptr) {
        next_slot = std::make_shared<const ContextMenuSlot>(ContextMenuSlot{callback, context});
    }
    std::shared_ptr<const ContextMenuSlot> retired_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire) || !next_slot) {
            retired_slot = std::move(state.active_context_menu_slot);
            state.active_context_menu_slot = std::move(next_slot);
        }
    }
}

bool prism_cef_context_menu_execute_command(
    uint64_t menu_token,
    int32_t command_id
) {
    if (menu_token == 0) {
        return false;
    }
    PendingContextMenuEntry entry;
    {
        std::lock_guard<std::mutex> lock(g_context_menu_mutex);
        auto it = g_pending_context_menus.find(menu_token);
        if (it == g_pending_context_menus.end()) {
            return false;
        }
        entry = std::move(it->second);
        g_pending_context_menus.erase(it);
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (entry.cef_callback != nullptr) {
        CefRefPtr<CefRunContextMenuCallback> cb = entry.cef_callback;
        prism_cef_live::run_on_cef_ui_thread([cb, command_id]() {
            if (!g_shutting_down.load(std::memory_order_acquire) && cb != nullptr) {
                cb->Continue(static_cast<int>(command_id), EVENTFLAG_NONE);
            }
        });
    }
#else
    (void)command_id;
#endif
    return true;
}

void prism_cef_context_menu_cancel(uint64_t menu_token) {
    if (menu_token == 0) {
        return;
    }
    PendingContextMenuEntry entry;
    {
        std::lock_guard<std::mutex> lock(g_context_menu_mutex);
        auto it = g_pending_context_menus.find(menu_token);
        if (it == g_pending_context_menus.end()) {
            return;
        }
        entry = std::move(it->second);
        g_pending_context_menus.erase(it);
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (entry.cef_callback != nullptr) {
        CefRefPtr<CefRunContextMenuCallback> cb = entry.cef_callback;
        prism_cef_live::run_on_cef_ui_thread([cb]() {
            if (!g_shutting_down.load(std::memory_order_acquire) && cb != nullptr) {
                cb->Cancel();
            }
        });
    }
#endif
}

bool prism_cef_host_simulate_context_menu_for_testing(
    PrismCefHostHandle *handle,
    const char *payload_json,
    uint64_t *out_token
) {
    if (out_token != nullptr) {
        *out_token = 0;
    }
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;
    std::shared_ptr<const ContextMenuSlot> slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        slot = state.active_context_menu_slot;
    }
    if (!slot || slot->callback == nullptr) {
        return false;
    }

    const uint64_t token = g_next_context_menu_token.fetch_add(1, std::memory_order_acq_rel);
    {
        std::lock_guard<std::mutex> lock(g_context_menu_mutex);
        PendingContextMenuEntry entry;
        entry.owner_state = &state;
        g_pending_context_menus[token] = std::move(entry);
    }
    if (out_token != nullptr) {
        *out_token = token;
    }

    const char *effective_payload =
        (payload_json != nullptr && payload_json[0] != '\0') ? payload_json : "{}";
    std::lock_guard<std::mutex> dispatch_lock(state.context_menu_dispatch_mutex);
    PrismCefHostHandle *public_handle = state.public_handle.load(std::memory_order_acquire);
    std::shared_ptr<const ContextMenuSlot> active_slot;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (!state.torn_down.load(std::memory_order_acquire)) {
            active_slot = state.active_context_menu_slot;
        }
    }
    if (public_handle == nullptr || !active_slot || active_slot->callback == nullptr) {
        prism_cef_context_menu_cancel(token);
        return false;
    }
    active_slot->callback(public_handle, token, effective_payload, active_slot->context);
    return true;
}

bool prism_cef_host_open_embedded_devtools(
    PrismCefHostHandle *handle,
    void *container_nsview,
    int32_t width,
    int32_t height,
    int32_t inspect_x,
    int32_t inspect_y
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)
        || container_nsview == nullptr) {
        return false;
    }
    NSView *containerView = (__bridge NSView *)container_nsview;
    if (![containerView isKindOfClass:[NSView class]]) {
        return false;
    }

    const int32_t safe_w = std::max<int32_t>(width, 200);
    const int32_t safe_h = std::max<int32_t>(height, 120);

    auto &state = *handle->state;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.torn_down.load(std::memory_order_acquire)) {
            return false;
        }
        state.embedded_devtools_width = safe_w;
        state.embedded_devtools_height = safe_h;
        state.embedded_devtools_inspect_x = inspect_x;
        state.embedded_devtools_inspect_y = inspect_y;
    }

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (!g_runtime_initialized.load(std::memory_order_acquire)
        || g_shutting_down.load(std::memory_order_acquire)) {
        // Non-live unit test mode (runtime not initialized): track embedded DevTools state cleanly.
        {
            std::lock_guard<std::mutex> lock(state.state_mutex);
            state.embedded_devtools_container_view = containerView;
        }
        state.embedded_devtools_open.store(true, std::memory_order_release);
        return true;
    }

    const std::weak_ptr<PrismCefHostState> weak_state = handle->state;
    auto openBlock = ^{
        const auto locked = weak_state.lock();
        if (!locked || locked->torn_down.load(std::memory_order_acquire)
            || g_shutting_down.load(std::memory_order_acquire)) {
            return;
        }
        CefRefPtr<CefBrowser> live_browser;
        CefRefPtr<CefClient> existing_client;
        PrismEmbeddedDevToolsWindowTracker *existing_tracker = nil;
        NSView *previous_container = nil;
        bool was_open = false;
        bool is_chrome_runtime = false;
        {
            std::lock_guard<std::mutex> lock(locked->state_mutex);
            live_browser = locked->cef_browser;
            existing_client = locked->embedded_devtools_client;
            existing_tracker = locked->embedded_devtools_window_tracker;
            previous_container = locked->embedded_devtools_container_view;
            was_open = locked->embedded_devtools_open.load(std::memory_order_acquire);
            is_chrome_runtime = locked->uses_chrome_runtime;
        }
        if (live_browser == nullptr || live_browser->GetHost() == nullptr) {
            return;
        }
        CefRefPtr<CefBrowserHost> host = live_browser->GetHost();

        if (is_chrome_runtime) {
            // For CEF 156 `CEF_RUNTIME_STYLE_CHROME` tabs, `ShowDevTools` routes through
            // `PrismChromeBrowserViewDelegate::OnPopupBrowserViewCreated(..., is_devtools=true)`
            // into `PrismEmbeddedDevToolsWindowDelegate`, which attaches a frameless borderless
            // child window flush inside `containerView` with zero standalone Chrome frame.
            {
                std::lock_guard<std::mutex> lock(locked->state_mutex);
                locked->embedded_devtools_container_view = containerView;
            }
            locked->embedded_devtools_open.store(true, std::memory_order_release);

            if (was_open && existing_tracker != nil) {
                [existing_tracker rebindToContainerView:containerView];
                if (inspect_x >= 0 && inspect_y >= 0) {
                    CefWindowInfo devtools_info;
                    devtools_info.runtime_style = CEF_RUNTIME_STYLE_CHROME;
                    CefBrowserSettings devtools_settings;
                    devtools_settings.background_color = CefColorSetARGB(0xFF, 0xFF, 0xFF, 0xFF);
                    host->ShowDevTools(
                        devtools_info,
                        existing_client,
                        devtools_settings,
                        CefPoint(inspect_x, inspect_y)
                    );
                }
                return;
            }

            CefRefPtr<CefClient> dt_client = existing_client;
            if (dt_client == nullptr) {
                dt_client = new prism_cef_live::PrismEmbeddedDevToolsClient(weak_state, containerView);
                std::lock_guard<std::mutex> lock(locked->state_mutex);
                locked->embedded_devtools_client = dt_client;
            }

            CefWindowInfo devtools_info;
            devtools_info.runtime_style = CEF_RUNTIME_STYLE_CHROME;
            CefBrowserSettings devtools_settings;
            devtools_settings.background_color = CefColorSetARGB(0xFF, 0xFF, 0xFF, 0xFF);

            CefPoint inspect_point;
            if (inspect_x >= 0 && inspect_y >= 0) {
                inspect_point = CefPoint(inspect_x, inspect_y);
            }
            host->ShowDevTools(devtools_info, dt_client, devtools_settings, inspect_point);
            return;
        }

        // Alloy runtime fallback: direct `SetAsChild(containerView)` embedding.
        if (was_open && previous_container != nil && previous_container != containerView) {
            host->CloseDevTools();
            CefRefPtr<CefBrowser> old_dt_browser;
            CefRefPtr<CefClient> old_dt_client;
            {
                std::lock_guard<std::mutex> lock(locked->state_mutex);
                old_dt_browser = std::move(locked->embedded_devtools_browser);
                old_dt_client = std::move(locked->embedded_devtools_client);
            }
            old_dt_browser = nullptr;
            old_dt_client = nullptr;
            existing_client = nullptr;
            was_open = false;
        }

        CefRefPtr<CefClient> dt_client = existing_client;
        if (dt_client == nullptr) {
            dt_client = new prism_cef_live::PrismEmbeddedDevToolsClient(weak_state, containerView);
        }
        {
            std::lock_guard<std::mutex> lock(locked->state_mutex);
            locked->embedded_devtools_container_view = containerView;
            locked->embedded_devtools_client = dt_client;
        }
        locked->embedded_devtools_open.store(true, std::memory_order_release);

        CefWindowInfo devtools_info;
        devtools_info.SetAsChild(
            CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(containerView),
            CefRect(0, 0, safe_w, safe_h)
        );
        devtools_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;

        CefBrowserSettings devtools_settings;
        devtools_settings.background_color = CefColorSetARGB(0xFF, 0xFF, 0xFF, 0xFF);

        CefPoint inspect_point;
        if (inspect_x >= 0 && inspect_y >= 0) {
            inspect_point = CefPoint(inspect_x, inspect_y);
        }

        host->ShowDevTools(devtools_info, dt_client, devtools_settings, inspect_point);

        // If already open in the same container, keep its NSView bounds synchronized immediately.
        if (was_open) {
            CefRefPtr<CefBrowser> dt_browser;
            {
                std::lock_guard<std::mutex> lock(locked->state_mutex);
                dt_browser = locked->embedded_devtools_browser;
            }
            if (dt_browser != nullptr && dt_browser->GetHost() != nullptr) {
                CefWindowHandle dt_handle = dt_browser->GetHost()->GetWindowHandle();
                NSView *dtView = (dt_handle != nullptr) ? CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(dt_handle) : nil;
                if (dtView != nil) {
                    dtView.frame = NSMakeRect(0.0, 0.0, safe_w, safe_h);
                }
            }
        }
    };

    if ([NSThread isMainThread]) {
        openBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), openBlock);
    }
    return true;
#else
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        state.embedded_devtools_container_view = containerView;
    }
    state.embedded_devtools_open.store(true, std::memory_order_release);
    return true;
#endif
}

void prism_cef_host_resize_embedded_devtools(
    PrismCefHostHandle *handle,
    int32_t width,
    int32_t height
) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return;
    }
    const int32_t safe_w = std::max<int32_t>(width, 200);
    const int32_t safe_h = std::max<int32_t>(height, 120);
    const std::weak_ptr<PrismCefHostState> weak_state = handle->state;

    auto resizeBlock = ^{
        const auto locked = weak_state.lock();
        if (!locked || locked->torn_down.load(std::memory_order_acquire)) {
            return;
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        CefRefPtr<CefBrowser> dt_browser;
        bool is_chrome_runtime = false;
#endif
        NSView *container = nil;
        PrismEmbeddedDevToolsWindowTracker *tracker = nil;
        {
            std::lock_guard<std::mutex> lock(locked->state_mutex);
            locked->embedded_devtools_width = safe_w;
            locked->embedded_devtools_height = safe_h;
            container = locked->embedded_devtools_container_view;
            tracker = locked->embedded_devtools_window_tracker;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            dt_browser = locked->embedded_devtools_browser;
            is_chrome_runtime = locked->uses_chrome_runtime;
#endif
        }
        if (tracker != nil) {
            [tracker syncFrame];
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (!is_chrome_runtime && dt_browser != nullptr && dt_browser->GetHost() != nullptr) {
            CefWindowHandle dt_handle = dt_browser->GetHost()->GetWindowHandle();
            NSView *dtView = (dt_handle != nullptr) ? CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(dt_handle) : nil;
            if (dtView != nil) {
                dtView.frame = (container != nil && container.bounds.size.width > 0.0
                                && container.bounds.size.height > 0.0)
                    ? container.bounds
                    : NSMakeRect(0.0, 0.0, safe_w, safe_h);
            }
            dt_browser->GetHost()->NotifyMoveOrResizeStarted();
        }
#else
        (void)container;
#endif
    };

    if ([NSThread isMainThread]) {
        resizeBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), resizeBlock);
    }
}

void prism_cef_host_close_embedded_devtools(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state) {
        return;
    }
    const std::weak_ptr<PrismCefHostState> weak_state = handle->state;
    handle->state->embedded_devtools_open.store(false, std::memory_order_release);

    auto closeBlock = ^{
        const auto locked = weak_state.lock();
        if (!locked) {
            return;
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        CefRefPtr<CefBrowser> live_browser;
        CefRefPtr<CefWindow> dt_cef_window;
        CefRefPtr<CefBrowser> dt_browser_to_release;
        CefRefPtr<CefClient> dt_client_to_release;
#endif
        PrismEmbeddedDevToolsWindowTracker *tracker = nil;
        {
            std::lock_guard<std::mutex> lock(locked->state_mutex);
            locked->embedded_devtools_container_view = nil;
            tracker = locked->embedded_devtools_window_tracker;
            locked->embedded_devtools_window_tracker = nil;
            locked->embedded_devtools_inspect_x = -1;
            locked->embedded_devtools_inspect_y = -1;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
            live_browser = locked->cef_browser;
            dt_cef_window = std::move(locked->embedded_devtools_cef_window);
            dt_browser_to_release = std::move(locked->embedded_devtools_browser);
            dt_client_to_release = std::move(locked->embedded_devtools_client);
#endif
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        dt_browser_to_release = nullptr;
        dt_client_to_release = nullptr;
#endif
        if (tracker != nil) {
            [tracker detach];
        }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (live_browser != nullptr && live_browser->GetHost() != nullptr
            && !g_shutting_down.load(std::memory_order_acquire)) {
            live_browser->GetHost()->CloseDevTools();
        }
        if (dt_cef_window != nullptr && !g_shutting_down.load(std::memory_order_acquire)) {
            CefRefPtr<CefWindow> captured_dt_win = dt_cef_window;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!g_shutting_down.load(std::memory_order_acquire) && captured_dt_win != nullptr) {
                    captured_dt_win->Close();
                }
            });
        }
#endif
    };

    if ([NSThread isMainThread]) {
        closeBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), closeBlock);
    }
}

bool prism_cef_host_is_devtools_open(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    return handle->state->embedded_devtools_open.load(std::memory_order_acquire);
}

size_t prism_cef_js_escape_string_literal(
    const char *input,
    size_t input_len,
    char *out_buf,
    size_t out_buf_size
) {
    const bool probe_only = (out_buf == nullptr && out_buf_size == 0);
    if (input == nullptr) {
        if (!probe_only && out_buf != nullptr && out_buf_size > 0) {
            out_buf[0] = '\0';
        }
        return 0;
    }

    const std::string raw(input, input_len);
    const std::string escaped = js_escape_string_literal(raw);
    if (probe_only) {
        return escaped.size();
    }
    return copy_std_string(escaped, out_buf, out_buf_size);
}

} // extern "C"
