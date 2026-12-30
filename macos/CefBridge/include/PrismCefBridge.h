#ifndef PRISM_CEF_BRIDGE_H
#define PRISM_CEF_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#endif

#if defined(__clang__) && defined(__has_feature)
#if __has_feature(nullability)
#define PRISM_NULLABILITY_BEGIN _Pragma("clang assume_nonnull begin")
#define PRISM_NULLABILITY_END _Pragma("clang assume_nonnull end")
#else
#define PRISM_NULLABILITY_BEGIN
#define PRISM_NULLABILITY_END
#endif
#else
#define PRISM_NULLABILITY_BEGIN
#define PRISM_NULLABILITY_END
#endif

#ifdef __cplusplus
extern "C" {
#endif

PRISM_NULLABILITY_BEGIN

// ============================================================================
// Project Prism for macOS — Thin Objective-C++ CEF Bridge Public C/ObjC ABI
// Aligns with docs/PRD-macOS.md §4.1 (4 minimal hooks, zero WebView spoofing)
// ============================================================================

enum {
    PRISM_CEF_MAX_URL_LEN = 2048,
    PRISM_CEF_MAX_REDIRECT_URL_LEN = 2048,
    PRISM_CEF_MAX_MATCHED_RULE_LEN = 256,
    PRISM_CEF_MAX_TITLE_LEN = 512,
    PRISM_CEF_MAX_FORM_JSON_LEN = 8192,
};

/// Opaque handle representing a single isolated browser host (MainTab or SidePanel).
typedef struct PrismCefHost PrismCefHostHandle;

/// Reports honestly whether live prebuilt CEF is linked into CefBridge.
#ifdef __OBJC__
typedef NS_ENUM(int32_t, PrismCefBackendKind) {
    /// Prebuilt CEF is not linked; native AppKit NSView host + real C/ObjC++ hook pipeline.
    PrismCefBackendBridgeHostOnly = 0,
    /// Prebuilt Chromium Embedded Framework.framework is compiled and linked (PRISM_HAS_CEF=1).
    PrismCefBackendLiveCef = 1,
};

/// Dual-target identity for CDP isolation between main tabs and `@sidepanel`.
typedef NS_ENUM(int32_t, PrismCefTargetKind) {
    PrismCefTargetMainTab = 0,
    PrismCefTargetSidePanel = 1,
};
#else
typedef enum PrismCefBackendKind : int32_t {
    PrismCefBackendBridgeHostOnly = 0,
    PrismCefBackendLiveCef = 1,
} PrismCefBackendKind;

typedef enum PrismCefTargetKind : int32_t {
    PrismCefTargetMainTab = 0,
    PrismCefTargetSidePanel = 1,
} PrismCefTargetKind;
#endif

/// Configuration for creating an isolated PrismCefHostHandle.
typedef struct PrismCefHostConfig {
    PrismCefTargetKind target_kind;
    const char * _Nullable target_id;
    const char * _Nullable initial_url;
    double width;
    double height;
} PrismCefHostConfig;

// ============================================================================
// Hook 1: Synchronous `OnBeforeResourceLoad` Network Interception
// ============================================================================

/// Fixed-buffer decision returned synchronously from `OnBeforeResourceLoad`.
/// Zero heap allocations on the hot path (< 0.1ms target to Rust Prism Shields).
typedef struct PrismNetworkInterceptDecision {
    bool block;
    char redirect_url[2048];
    char matched_rule[256];
} PrismNetworkInterceptDecision;

/// Synchronous C callback invoked for every network resource request.
typedef PrismNetworkInterceptDecision (*PrismRequestInterceptorCallback)(
    const char *request_url,
    const char *source_url,
    const char *resource_type,
    void * _Nullable context
);

// ============================================================================
// Hook 2: `OnLoadEnd` Cosmetic CSS & YouTube Scriptlets Injection
// ============================================================================

typedef void (*PrismLoadEndCallback)(
    PrismCefHostHandle *handle,
    const char *page_url,
    int32_t http_status_code,
    void * _Nullable context
);

typedef struct PrismCefInjectionStats {
    uint64_t cosmetic_injection_count;
    uint64_t scriptlet_injection_count;
    bool youtube_live_guard_active;
} PrismCefInjectionStats;

// ============================================================================
// Display & Popup Callbacks (Live UI Synchronization)
// ============================================================================

typedef void (*PrismAddressChangeCallback)(
    PrismCefHostHandle *handle,
    const char *url,
    void * _Nullable context
);

typedef void (*PrismTitleChangeCallback)(
    PrismCefHostHandle *handle,
    const char *title,
    void * _Nullable context
);

typedef void (*PrismLoadingStateChangeCallback)(
    PrismCefHostHandle *handle,
    bool is_loading,
    bool can_go_back,
    bool can_go_forward,
    void * _Nullable context
);

typedef void (*PrismFaviconURLChangeCallback)(
    PrismCefHostHandle *handle,
    const char *favicon_url,
    void * _Nullable context
);

typedef void (*PrismBeforePopupCallback)(
    PrismCefHostHandle *handle,
    const char *target_url,
    void * _Nullable context
);

typedef struct PrismCefDisplayCallbacks {
    PrismAddressChangeCallback _Nullable on_address_change;
    PrismTitleChangeCallback _Nullable on_title_change;
    PrismLoadingStateChangeCallback _Nullable on_loading_state_change;
    PrismFaviconURLChangeCallback _Nullable on_favicon_url_change;
    PrismBeforePopupCallback _Nullable on_before_popup;
} PrismCefDisplayCallbacks;

// ============================================================================
// Hook 3: Dual-Target CDP Bridge (`MainTab` / `SidePanel`)
// ============================================================================

typedef struct PrismCefCdpResponse {
    bool ok;
    int32_t message_id;
    const char * _Nullable payload_json;
    const char * _Nullable error_message;
} PrismCefCdpResponse;

typedef void (*PrismCdpResponseCallback)(
    PrismCefTargetKind target_kind,
    const char *method,
    PrismCefCdpResponse response,
    void * _Nullable context
);

typedef bool (*PrismCdpTransportCallback)(
    PrismCefHostHandle *handle,
    PrismCefTargetKind target_kind,
    int32_t message_id,
    const char *method,
    const char * _Nullable params_json,
    void * _Nullable context
);

// ============================================================================
// Hook 4: Tab Hibernation Snapshot & Physical Teardown
// ============================================================================

typedef struct PrismCefTabSnapshot {
    bool valid;
    char url[2048];
    char title[512];
    double scroll_x;
    double scroll_y;
    char non_sensitive_form_json[8192];
} PrismCefTabSnapshot;

// ============================================================================
// Runtime Metadata, Subprocess Entry, CefAppProtocol & Message Pump
// ============================================================================

uint32_t prism_cef_bridge_abi_version(void);
PrismCefBackendKind prism_cef_runtime_backend_kind(void);
const char *prism_cef_runtime_backend_name(void);
bool prism_cef_has_live_cef(void);

/// Checks whether `argv` contains a CEF subprocess marker (`--type=`).
/// Returns `-1` for the main browser process; otherwise loads CEF via
/// `CefScopedLibraryLoader::LoadInHelper()`, executes `CefExecuteProcess`,
/// and returns a non-negative exit code (`>= 0`).
int32_t prism_cef_execute_subprocess_if_needed(
    int32_t argc,
    char * _Nullable * _Nullable argv
);

/// Installs `PrismCefApplication` (conforming to `CefAppProtocol`) as the
/// shared `NSApplication` instance before `CefInitialize` runs.
void prism_cef_install_nsapplication(void);

/// Runs a single iteration of CEF's external message pump on the main thread.
void prism_cef_do_message_loop_work(void);

/// Returns `true` if `prism_cef_runtime_initialize` has succeeded and not yet shut down.
bool prism_cef_runtime_is_initialized(void);

/// Callback invoked on the main thread when a second Prism instance sharing the same
/// CEF root cache path notifies this already-running instance.
typedef void (*PrismCefAppRelaunchCallback)(
    const char * _Nullable requested_url,
    void * _Nullable context
);

/// Registers (or clears when callback is NULL) the handler invoked on the main thread
/// when a second Prism instance with the same CEF cache path notifies this running instance.
void prism_cef_runtime_set_relaunch_callback(
    PrismCefAppRelaunchCallback _Nullable callback,
    void * _Nullable context
);

/// Returns true if the most recent `prism_cef_runtime_initialize` returned false specifically
/// because CEF forwarded launch arguments to an already-running instance
/// (`CEF_RESULT_CODE_NORMAL_EXIT_PROCESS_NOTIFIED`).
bool prism_cef_runtime_was_relaunch_notified(void);

/// Returns the raw exit code recorded from the most recent `CefInitialize` failure (0 when ok).
int32_t prism_cef_runtime_last_init_exit_code(void);

/// Initializes the global CEF runtime (when PRISM_HAS_CEF=1) or bridge host runtime.
bool prism_cef_runtime_initialize(const char * _Nullable cache_path);
/// Shuts down the global CEF runtime cleanly.
void prism_cef_runtime_shutdown(void);

// ============================================================================
// Host Lifecycle, Navigation & Browser Controls
// ============================================================================

PrismCefHostHandle * _Nullable prism_cef_host_create(PrismCefHostConfig config);
void prism_cef_host_destroy(PrismCefHostHandle * _Nullable handle);

/// Total number of currently live (not torn down) host instances.
uint64_t prism_cef_host_active_instance_count(void);
bool prism_cef_host_is_torn_down(const PrismCefHostHandle * _Nullable handle);
PrismCefTargetKind prism_cef_host_target_kind(const PrismCefHostHandle * _Nullable handle);
size_t prism_cef_host_copy_target_id(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

/// Navigates the host to `url`, running Hook 1 (`OnBeforeResourceLoad`) synchronously first.
/// Returns `false` if the navigation was blocked by Shields or the host is torn down.
bool prism_cef_host_navigate(PrismCefHostHandle * _Nullable handle, const char *url);
bool prism_cef_host_go_back(PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_go_forward(PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_reload(PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_stop_loading(PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_can_go_back(const PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_can_go_forward(const PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_is_loading(const PrismCefHostHandle * _Nullable handle);

void prism_cef_host_set_zoom_level(PrismCefHostHandle * _Nullable handle, double zoom_level);
double prism_cef_host_get_zoom_level(const PrismCefHostHandle * _Nullable handle);

/// Mutes or unmutes tab audio via `CefBrowserHost::SetAudioMuted` (works both before and after live creation).
void prism_cef_host_set_audio_muted(PrismCefHostHandle * _Nullable handle, bool muted);
/// Returns whether tab audio is currently muted on this host.
bool prism_cef_host_is_audio_muted(const PrismCefHostHandle * _Nullable handle);

void prism_cef_host_find(
    PrismCefHostHandle * _Nullable handle,
    const char *search_text,
    bool forward,
    bool match_case,
    bool find_next
);
void prism_cef_host_stop_finding(
    PrismCefHostHandle * _Nullable handle,
    bool clear_selection
);

void prism_cef_host_resize_view(
    PrismCefHostHandle * _Nullable handle,
    double width,
    double height
);
void prism_cef_host_set_focus(PrismCefHostHandle * _Nullable handle, bool focused);
void prism_cef_host_focus_view(PrismCefHostHandle * _Nullable handle);

size_t prism_cef_host_copy_current_url(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);
size_t prism_cef_host_copy_current_title(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);
size_t prism_cef_host_copy_favicon_url(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);
void prism_cef_host_set_title(PrismCefHostHandle * _Nullable handle, const char *title);
void prism_cef_host_set_scroll_offset(
    PrismCefHostHandle * _Nullable handle,
    double scroll_x,
    double scroll_y
);
void prism_cef_host_set_form_state_json(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable non_sensitive_form_json
);

/// Refreshes the AppKit host view's displayed URL, title, and blocked request counter.
/// Safe to call on any thread (no-op if not on the main thread or view not materialized).
void prism_cef_host_refresh_view_display(PrismCefHostHandle * _Nullable handle);

// ============================================================================
// Display & Popup Callback Registration & Dispatch Helpers
// ============================================================================

void prism_cef_host_register_display_callbacks(
    PrismCefHostHandle * _Nullable handle,
    PrismCefDisplayCallbacks callbacks,
    void * _Nullable context
);

bool prism_cef_host_notify_address_change(
    PrismCefHostHandle * _Nullable handle,
    const char *url
);
bool prism_cef_host_notify_title_change(
    PrismCefHostHandle * _Nullable handle,
    const char *title
);
bool prism_cef_host_notify_loading_state_change(
    PrismCefHostHandle * _Nullable handle,
    bool is_loading,
    bool can_go_back,
    bool can_go_forward
);
bool prism_cef_host_notify_favicon_url_change(
    PrismCefHostHandle * _Nullable handle,
    const char *favicon_url
);
bool prism_cef_host_notify_before_popup(
    PrismCefHostHandle * _Nullable handle,
    const char *target_url
);

// ============================================================================
// Hook 1 APIs: Synchronous Network Interception
// ============================================================================

/// Fast stack-allocated decision builder avoiding full-buffer zeroing on the hot path.
PrismNetworkInterceptDecision prism_cef_make_network_decision(
    bool block,
    const char * _Nullable redirect_url,
    const char * _Nullable matched_rule
);

/// Zero-copy C-string accessors for Swift consumers reading fixed-size struct fields.
const char *prism_cef_decision_redirect_url(const PrismNetworkInterceptDecision *decision);
const char *prism_cef_decision_matched_rule(const PrismNetworkInterceptDecision *decision);

void prism_cef_host_register_request_interceptor(
    PrismCefHostHandle * _Nullable handle,
    PrismRequestInterceptorCallback _Nullable callback,
    void * _Nullable context
);

/// Evaluates a resource request synchronously via the registered interceptor callback.
/// Uses lock-free atomic dispatch and zero heap allocations on the hot path.
PrismNetworkInterceptDecision prism_cef_host_evaluate_resource_request(
    PrismCefHostHandle * _Nullable handle,
    const char *request_url,
    const char *source_url,
    const char *resource_type
);

uint64_t prism_cef_host_get_blocked_request_count(const PrismCefHostHandle * _Nullable handle);
uint64_t prism_cef_host_get_total_request_count(const PrismCefHostHandle * _Nullable handle);
void prism_cef_host_reset_request_counters(PrismCefHostHandle * _Nullable handle);

// ============================================================================
// Hook 2 APIs: `OnLoadEnd` Cosmetic CSS & YouTube Scriptlet Injection
// ============================================================================

void prism_cef_host_register_load_end_callback(
    PrismCefHostHandle * _Nullable handle,
    PrismLoadEndCallback _Nullable callback,
    void * _Nullable context
);

bool prism_cef_host_notify_load_end(
    PrismCefHostHandle * _Nullable handle,
    const char *page_url,
    int32_t http_status_code
);

bool prism_cef_host_inject_cosmetic_and_script(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable cosmetic_css,
    const char * _Nullable scriptlet_js,
    bool youtube_live_guard_active
);

PrismCefInjectionStats prism_cef_host_get_injection_stats(
    const PrismCefHostHandle * _Nullable handle
);

size_t prism_cef_host_copy_last_cosmetic_css(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

size_t prism_cef_host_copy_last_scriptlet_js(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

// ============================================================================
// Hook 3 APIs: Dual-Target CDP Bridge
// ============================================================================

void prism_cef_host_register_cdp_response_callback(
    PrismCefHostHandle * _Nullable handle,
    PrismCdpResponseCallback _Nullable callback,
    void * _Nullable context
);

void prism_cef_host_register_cdp_transport_callback(
    PrismCefHostHandle * _Nullable handle,
    PrismCdpTransportCallback _Nullable callback,
    void * _Nullable context
);

/// Dispatches a CDP method (`Accessibility.getFullAXTree`, `DOMSnapshot.captureSnapshot`, etc.)
/// to the specified target kind. Returns a positive message_id on dispatch, or -1 on error.
int32_t prism_cef_host_dispatch_cdp(
    PrismCefHostHandle * _Nullable handle,
    PrismCefTargetKind target_kind,
    const char *method,
    const char * _Nullable params_json
);

/// Delivers an asynchronous or synchronous CDP response back to the registered observer.
bool prism_cef_host_deliver_cdp_response(
    PrismCefHostHandle * _Nullable handle,
    const char *method,
    int32_t message_id,
    bool ok,
    const char * _Nullable payload_json,
    const char * _Nullable error_message
);

// ============================================================================
// Hook 4 APIs: Tab Hibernation Snapshot & Physical Teardown
// ============================================================================

PrismCefTabSnapshot prism_cef_host_capture_snapshot(
    PrismCefHostHandle * _Nullable handle
);

bool prism_cef_host_teardown_webcontents(
    PrismCefHostHandle * _Nullable handle,
    PrismCefTabSnapshot * _Nullable out_snapshot
);

/// Zero-copy C-string accessors for Swift consumers reading snapshot fields.
const char *prism_cef_snapshot_url(const PrismCefTabSnapshot *snapshot);
const char *prism_cef_snapshot_title(const PrismCefTabSnapshot *snapshot);
const char *prism_cef_snapshot_form_json(const PrismCefTabSnapshot *snapshot);

// ============================================================================
// Incognito Isolation, Browser Actions, Browsing Data & Real CEF Downloads
// ============================================================================

/// Creates a host backed by an in-memory incognito `CefRequestContext` (zero disk cache/cookies).
PrismCefHostHandle * _Nullable prism_cef_host_create_incognito(
    const PrismCefHostConfig * _Nullable config
);

/// Returns `true` if `handle` was created via `prism_cef_host_create_incognito`.
bool prism_cef_host_is_incognito(const PrismCefHostHandle * _Nullable handle);

/// Triggers native Chromium printing for the host's active browser.
void prism_cef_host_print(PrismCefHostHandle * _Nullable handle);

/// Opens an independent native DevTools window attached to the host's active browser.
void prism_cef_host_show_devtools(PrismCefHostHandle * _Nullable handle);

/// Opens the main frame's HTML source via CEF `ViewSource()`.
void prism_cef_host_view_source(PrismCefHostHandle * _Nullable handle);

typedef void (*PrismCefPageSourceCallback)(
    const char * _Nullable html_source,
    void * _Nullable context
);

/// Asynchronously fetches the main frame's HTML source and invokes `callback` on the main thread.
/// Invokes `callback(NULL, context)` on the main thread if no live browser is available.
void prism_cef_host_get_source(
    PrismCefHostHandle * _Nullable handle,
    PrismCefPageSourceCallback _Nullable callback,
    void * _Nullable context
);

/// Clears global (and active incognito) CEF cookies and/or HTTP cache when live CEF is initialized.
void prism_cef_runtime_clear_browsing_data(bool clear_cookies, bool clear_cache);

/// Sets the comma-delimited Accept-Language list applied to CEF settings, `--lang`, HTTP
/// `Accept-Language` headers, and active Chromium request contexts (`intl.accept_languages`
/// and `intl.selected_languages`). Any `;q=...` quality weights are stripped automatically for CEF.
void prism_cef_runtime_set_accept_languages(const char * _Nullable languages_csv);

/// Copies the sanitized comma-delimited Accept-Language code list currently configured on CEF.
size_t prism_cef_runtime_copy_accept_languages(char * _Nullable out_buffer, size_t buffer_len);

/// Copies the resolved primary Chromium locale (e.g. `zh-TW`, `zh-CN`, `ja`, `en-US`) derived
/// from the active Accept-Language list for `CefSettings.locale` and `--lang`.
size_t prism_cef_runtime_copy_primary_locale(char * _Nullable out_buffer, size_t buffer_len);

/// Sets the default and minimum webpage font sizes (in CSS px/pt) applied to new and active CEF contexts.
void prism_cef_runtime_set_font_sizes(int32_t default_font_size_pt, int32_t minimum_font_size_pt);

typedef struct PrismCefDownloadSnapshot {
    uint32_t id;
    char url[2048];
    char suggested_name[512];
    char full_path[2048];
    int64_t received_bytes;
    int64_t total_bytes;
    int32_t percent_complete;
    bool is_in_progress;
    bool is_complete;
    bool is_canceled;
} PrismCefDownloadSnapshot;

typedef bool (*PrismCefBeforeDownloadCallback)(
    const PrismCefDownloadSnapshot *snapshot,
    char *out_target_path,
    size_t out_target_path_cap,
    bool *out_show_dialog,
    void * _Nullable context
);

typedef void (*PrismCefDownloadUpdatedCallback)(
    const PrismCefDownloadSnapshot *snapshot,
    void * _Nullable context
);

void prism_cef_runtime_set_download_callbacks(
    PrismCefBeforeDownloadCallback _Nullable on_before_download,
    PrismCefDownloadUpdatedCallback _Nullable on_download_updated,
    void * _Nullable context
);

void prism_cef_download_cancel(uint32_t download_id);

// ============================================================================
// Chrome Extensions Support: Registration, Immediate User Script/CSS Injection,
// Content Script Auto-Injector, CRX3/CRX2 Parser, Zip Slip Guard & Match Pattern
// ============================================================================

/// Returns the Chromium version string compiled into CefBridge (e.g. "156.0.8078.149").
const char *prism_cef_chromium_version(void);

/// Registers the ordered list of enabled unpacked extension directories.
/// Directories registered before `prism_cef_runtime_initialize()` are appended to
/// CEF 156's `--load-extension=<dir1,dir2,...>` switch in the browser process.
/// Returns the number of valid non-empty directories stored.
size_t prism_cef_register_extension_paths(
    const char * const _Nullable * _Nullable paths,
    size_t count
);

/// Returns the number of currently registered extension directories.
size_t prism_cef_registered_extension_path_count(void);

/// Copies the comma-joined registered extension paths into `buffer`.
/// Returns the number of bytes written (excluding the NUL terminator).
size_t prism_cef_copy_registered_extension_paths(
    char *buffer,
    size_t buffer_size
);

/// Immediately injects and executes a user/extension JavaScript payload in the host's main frame.
/// Safe on non-live CEF hosts (records telemetry and last script for deterministic testing).
bool prism_cef_host_inject_user_script(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable script_utf8,
    const char * _Nullable origin_url
);

/// Immediately injects a user/extension stylesheet in the host's main frame without overwriting
/// Prism Shields cosmetic styles (`style[data-prism-cosmetic="1"]`).
bool prism_cef_host_inject_user_css(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable css_utf8
);

typedef struct PrismCefUserInjectionStats {
    uint64_t user_script_injection_count;
    uint64_t user_css_injection_count;
} PrismCefUserInjectionStats;

PrismCefUserInjectionStats prism_cef_host_get_user_injection_stats(
    const PrismCefHostHandle * _Nullable handle
);

size_t prism_cef_host_copy_last_user_script(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

size_t prism_cef_host_copy_last_user_script_origin(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

size_t prism_cef_host_copy_last_user_css(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

/// Execution timing for automatic extension content script injection.
#ifdef __OBJC__
typedef NS_ENUM(int32_t, PrismCefContentScriptRunAt) {
    PrismCefContentScriptRunAtDocumentStart = 0,
    PrismCefContentScriptRunAtDocumentEnd = 1,
    PrismCefContentScriptRunAtDocumentIdle = 2,
};
#else
typedef enum PrismCefContentScriptRunAt : int32_t {
    PrismCefContentScriptRunAtDocumentStart = 0,
    PrismCefContentScriptRunAtDocumentEnd = 1,
    PrismCefContentScriptRunAtDocumentIdle = 2,
} PrismCefContentScriptRunAt;
#endif

/// Descriptor for an active extension content script rule evaluated on `OnLoadStart` / `OnLoadEnd`.
typedef struct PrismCefExtensionContentScriptRule {
    const char *extension_id;
    const char *extension_name;
    const char *extension_version;
    const char *matches_newline_separated;
    const char * _Nullable exclude_matches_newline_separated;
    const char * _Nullable css_utf8;
    const char * _Nullable js_utf8;
    PrismCefContentScriptRunAt run_at;
    bool enabled;
} PrismCefExtensionContentScriptRule;

/// Replaces the global set of automatic extension content script rules evaluated on page load.
/// Returns the number of enabled rules installed.
size_t prism_cef_set_extension_content_scripts(
    const PrismCefExtensionContentScriptRule * _Nullable rules,
    size_t count
);

/// Clears all registered automatic extension content script rules.
void prism_cef_clear_extension_content_scripts(void);

/// Evaluates registered content script rules for `page_url` and `run_at` and injects matches
/// immediately into `handle`. Returns the number of matching rules injected.
size_t prism_cef_host_apply_extension_content_scripts(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable page_url,
    PrismCefContentScriptRunAt run_at
);

/// Callback fired on the main thread when a browser host navigates to or finishes loading
/// a Chrome Web Store extension detail page (`chromewebstore.google.com/detail/.../<id>`).
typedef void (*PrismChromeWebStoreInstallCallback)(
    PrismCefHostHandle * _Nullable handle,
    const char *extension_id,
    const char *page_url,
    const char * _Nullable page_title,
    void * _Nullable context
);

/// Registers (or clears when NULL) the global observer for Chrome Web Store extension detail pages.
void prism_cef_set_chrome_web_store_install_callback(
    PrismChromeWebStoreInstallCallback _Nullable callback,
    void * _Nullable context
);

/// Checks `page_url` against Chrome Web Store extension detail URL patterns and dispatches the
/// registered callback if matched. Returns true when `page_url` is a valid CWS extension detail URL.
bool prism_cef_notify_chrome_web_store_page(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable page_url,
    const char * _Nullable page_title
);

/// Parses a Chrome Web Store extension detail URL and extracts its validated 32-char extension ID.
bool prism_cef_parse_chrome_web_store_url(
    const char * _Nullable url,
    char *out_ext_id,
    size_t out_ext_id_cap
);

/// Validates a 32-character Chrome extension ID (`[a-p]{32}`).
bool prism_cef_is_valid_chrome_extension_id(const char * _Nullable ext_id);

/// Matches `url` against a Chrome Extension match pattern (`<all_urls>`, `https://*.example.com/*`, etc.).
bool prism_cef_extension_url_matches_pattern(
    const char * _Nullable url,
    const char * _Nullable pattern
);

/// Parsed header information for a CRX2 or CRX3 package.
typedef struct PrismCefCrxHeaderInfo {
    bool valid;
    uint32_t format_version;
    uint32_t header_length;
    size_t zip_offset;
    size_t zip_length;
    char crx_id[33];
    char error_message[256];
} PrismCefCrxHeaderInfo;

/// Parses and validates a CRX2/CRX3 binary buffer (`Cr24` magic, version, header length, ZIP start).
bool prism_cef_crx_parse_header(
    const uint8_t * _Nullable data,
    size_t data_len,
    PrismCefCrxHeaderInfo * _Nullable out_info
);

/// Checks whether a single ZIP entry path is safe against Zip Slip path traversal.
bool prism_cef_zip_entry_path_is_safe(const char * _Nullable entry_path);

/// Inspects a ZIP archive's Central Directory to reject Zip Slip traversal, symlink entries,
/// excessive file counts, or zip-bomb uncompressed sizes before extraction.
bool prism_cef_zip_validate_archive_no_zip_slip(
    const char * _Nullable zip_path,
    char * _Nullable error_buf,
    size_t error_buf_size
);

/// Resolves Chrome extension `__MSG_<key>__` placeholders using `<extension_dir>/_locales/<locale>/messages.json`.
size_t prism_cef_extension_resolve_localized_string(
    const char * _Nullable raw_text,
    const char * _Nullable extension_dir,
    const char * _Nullable default_locale,
    const char * _Nullable preferred_locale,
    char *out_buf,
    size_t out_buf_size
);

// ============================================================================
// Live Debug, Screenshot, Page Remodeling & Native Page Event Bridge (BP-04)
// ============================================================================

/// Maximum bounded ring-buffer capacity per browser host for Console and Network logs.
enum {
    PRISM_CEF_DEBUG_RING_BUFFER_CAPACITY = 200,
};

/// Normalized severity level for captured browser console messages.
#ifdef __OBJC__
typedef NS_ENUM(int32_t, PrismCefConsoleLogLevel) {
    PrismCefConsoleLogLevelVerbose = 0,
    PrismCefConsoleLogLevelInfo = 1,
    PrismCefConsoleLogLevelWarning = 2,
    PrismCefConsoleLogLevelError = 3,
};

/// Categories for privileged internal page events dispatched over `__PRISM_BRIDGE_EVENT__:`.
typedef NS_ENUM(int32_t, PrismCefPageEventKind) {
    PrismCefPageEventKindSelection = 0,
    PrismCefPageEventKindRecorderAction = 1,
    PrismCefPageEventKindDomMutation = 2,
    PrismCefPageEventKindVideoState = 3,
    PrismCefPageEventKindCustom = 4,
};
#else
typedef enum PrismCefConsoleLogLevel : int32_t {
    PrismCefConsoleLogLevelVerbose = 0,
    PrismCefConsoleLogLevelInfo = 1,
    PrismCefConsoleLogLevelWarning = 2,
    PrismCefConsoleLogLevelError = 3,
} PrismCefConsoleLogLevel;

typedef enum PrismCefPageEventKind : int32_t {
    PrismCefPageEventKindSelection = 0,
    PrismCefPageEventKindRecorderAction = 1,
    PrismCefPageEventKindDomMutation = 2,
    PrismCefPageEventKindVideoState = 3,
    PrismCefPageEventKindCustom = 4,
} PrismCefPageEventKind;
#endif

/// Callback receiving structured JSON payloads emitted through the isolated internal
/// `__PRISM_BRIDGE_EVENT__:<json>` console channel (never stored in console log ring buffer).
typedef void (*PrismCefPageEventCallback)(
    PrismCefHostHandle *handle,
    PrismCefPageEventKind kind,
    const char *payload_json,
    void * _Nullable context
);

/// Registers (or clears when NULL) the per-host privileged page event callback.
void prism_cef_host_register_page_event_callback(
    PrismCefHostHandle * _Nullable handle,
    PrismCefPageEventCallback _Nullable callback,
    void * _Nullable context
);

/// Records a console message for `handle` (also invoked internally by CEF `OnConsoleMessage`).
/// Messages prefixed with `__PRISM_BRIDGE_EVENT__:` are routed directly to the registered
/// `PrismCefPageEventCallback`, NEVER written into the console ring buffer, and return `true`
/// so CEF suppresses system console output. Regular console messages are appended to the
/// bounded 200-entry ring buffer and return `false`.
bool prism_cef_host_record_console_message(
    PrismCefHostHandle * _Nullable handle,
    PrismCefConsoleLogLevel level,
    const char * _Nullable message,
    const char * _Nullable source,
    int32_t line
);

/// Copies up to `limit` captured console entries whose severity is `>= min_level` as a UTF-8
/// JSON array (`[{"level":...,"message":...,"source":...,"line":...,"timestamp":...}]`).
/// Passing `limit == 0` returns all matching entries (up to 200).
/// Passing `buffer == NULL && buffer_size == 0` probes and returns the exact required byte length
/// (excluding NUL). Always emits valid JSON (dropping oldest entries if `buffer_size` is tight).
size_t prism_cef_host_copy_console_logs_json(
    const PrismCefHostHandle * _Nullable handle,
    PrismCefConsoleLogLevel min_level,
    size_t limit,
    char * _Nullable buffer,
    size_t buffer_size
);

/// Clears the bounded console log ring buffer for `handle`.
void prism_cef_host_clear_console_logs(PrismCefHostHandle * _Nullable handle);

/// Records a failed or HTTP >= 400 network request into the host's bounded 200-entry ring buffer.
/// Automatically strips URL userinfo, URL fragments, and sensitive query parameters
/// (token/key/password/secret/code/auth/session/etc.). Never accepts or stores Cookie/Auth headers.
bool prism_cef_host_record_failed_network_request(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable method,
    const char * _Nullable url,
    const char * _Nullable resource_type,
    int32_t status_code,
    const char * _Nullable error_text
);

/// Copies up to `limit` captured failed network requests (`status >= 400` or transport failure)
/// as a UTF-8 JSON array (`[{"method":...,"url":...,"resource_type":...,"status_code":...,"error_text":...,"timestamp":...}]`).
/// Passing `limit == 0` returns all stored entries (up to 200).
/// Passing `buffer == NULL && buffer_size == 0` probes and returns the exact required byte length
/// (excluding NUL). Always emits valid JSON (dropping oldest entries if `buffer_size` is tight).
size_t prism_cef_host_copy_failed_network_requests_json(
    const PrismCefHostHandle * _Nullable handle,
    size_t limit,
    char * _Nullable buffer,
    size_t buffer_size
);

/// Clears the bounded failed network request ring buffer for `handle`.
void prism_cef_host_clear_failed_network_requests(PrismCefHostHandle * _Nullable handle);

/// Captures a real PNG screenshot of the host's native viewport (or a cropped sub-rect in
/// top-left viewport CSS coordinates when `width > 0 && height > 0`) encoded as standard Base64.
/// Passing `width <= 0 || height <= 0` captures the full viewport.
/// Returns bytes written (excluding NUL). Returns 0 honestly if the host is torn down,
/// has no materialized view, has zero bounds, or if `buffer_size` is insufficient for the
/// complete PNG Base64 payload (never writes truncated/corrupt Base64).
/// Passing `buffer == NULL && buffer_size == 0` probes and returns the exact required byte length
/// (excluding NUL) without writing.
size_t prism_cef_host_capture_png_base64(
    PrismCefHostHandle * _Nullable handle,
    double x,
    double y,
    double width,
    double height,
    char * _Nullable buffer,
    size_t buffer_size
);

/// Injects page remodeling CSS (`style[data-prism-remodel="1"]`) and/or cleanup-aware JS
/// (`window.__prismRemodelCleanup`) into the host without touching Prism Shields cosmetic CSS
/// (`style[data-prism-cosmetic="1"]`) or Chrome Extension user CSS (`style[data-prism-ext-css]`).
bool prism_cef_host_apply_remodel_css_and_script(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable css_utf8,
    const char * _Nullable script_utf8
);

/// Restores the page by invoking `window.__prismRemodelCleanup?.()` and removing all
/// `style[data-prism-remodel="1"]` and `[data-prism-remodel-node="1"]` nodes without touching
/// Prism Shields or Chrome Extensions.
bool prism_cef_host_clear_remodel(PrismCefHostHandle * _Nullable handle);

/// Returns true if an active page remodel payload is currently applied to `handle`.
bool prism_cef_host_is_remodel_active(const PrismCefHostHandle * _Nullable handle);

/// Copies the currently active remodel CSS into `buffer` (empty string after clear/teardown).
size_t prism_cef_host_copy_last_remodel_css(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

/// Copies the currently active remodel script into `buffer` (empty string after clear/teardown).
size_t prism_cef_host_copy_last_remodel_script(
    const PrismCefHostHandle * _Nullable handle,
    char *buffer,
    size_t buffer_size
);

// ============================================================================
// EXT-01: Unmanaged Chrome Window Suppression, CRX Public Key Extraction,
// Runtime Extension Load Tracking & Direct Page Event Channel
// ============================================================================

/// Callback invoked on the main thread when CEF attempts to create an unmanaged top-level
/// Chrome-style browser window (e.g. extension `chrome.tabs.create` / `chrome.windows.create` /
/// `onInstalled` / Chrome Web Store `webstorePrivate`). The rogue window is immediately hidden
/// and closed; any valid `http://` or `https://` target URL is forwarded here so Prism opens it
/// inside its native AppKit window as a regular tab.
typedef void (*PrismSuppressedChromeWindowURLCallback)(
    const char *target_url,
    void * _Nullable context
);

/// Registers (or clears when NULL) the global callback receiving `http(s)` URLs salvaged from
/// suppressed unmanaged Chrome-style top-level windows.
void prism_cef_set_suppressed_chrome_window_url_callback(
    PrismSuppressedChromeWindowURLCallback _Nullable callback,
    void * _Nullable context
);

/// Extracts the DER-encoded public key from a CRX3 (matching `crx_id` via SHA-256 prefix) or
/// CRX2 package and writes its standard Base64 encoding into `out_buf` (for Chromium's
/// `manifest.json` `"key"` field so `--load-extension` preserves the exact official extension ID).
/// Passing `out_buf == NULL && out_buf_size == 0` probes the required byte length (excluding NUL).
/// Returns bytes written (excluding NUL), or 0 if invalid or buffer too small.
size_t prism_cef_crx_extract_public_key_base64(
    const uint8_t * _Nullable data,
    size_t data_len,
    char * _Nullable out_buf,
    size_t out_buf_size
);

/// Returns `true` if `install_path` was actually passed to CEF 156's `--load-extension` switch
/// during the current browser process startup.
bool prism_cef_is_extension_loaded_in_runtime(const char * _Nullable install_path);

/// Extracts the canonical 32-character Chrome extension ID (`[a-p]{32}`) from an extension
/// installation directory path (supporting both `.../<ext_id>` and managed `.../<ext_id>/<version>`
/// layouts; falls back to the directory basename for unpacked folders).
size_t prism_cef_extract_extension_id_from_path(
    const char * _Nullable install_path,
    char * _Nullable out_buf,
    size_t out_buf_size
);

/// Updates the serialized JSON map of Prism-installed / installing Chrome extensions synchronized
/// into Chrome Web Store detail pages so the store UI reflects live installation status instead
/// of stale "Add to Chrome" / "Switch to Chrome" prompts.
/// Expected shape: `{"<ext_id>":{"installed":true,"enabled":true,"requires_restart":false,"installing":false}}`.
void prism_cef_set_chrome_web_store_installed_extensions_json(const char * _Nullable json_utf8);

/// Synchronizes the latest Prism extension install state into a Chrome Web Store host immediately
/// (without reloading the page). Returns `true` when the host is on a Chrome Web Store URL and
/// synchronization was dispatched.
bool prism_cef_host_sync_chrome_web_store_ui(PrismCefHostHandle * _Nullable handle);

/// Posts a JSON object payload directly through the host's isolated `__PRISM_BRIDGE_EVENT__:`
/// channel (invoking the registered `PrismCefPageEventCallback` without writing to console logs).
bool prism_cef_host_post_page_event(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable payload_json
);

// ============================================================================
// CEF-BITWARDEN-DEVTOOLS-PREFS: Focus Control, Whitelisted CEF Preferences,
// Font Families, Hardware Acceleration, Time-Ranged Browsing Data Clearing,
// Native Context Menu Handler & Embedded Chromium DevTools
// ============================================================================

/// Extended focus control distinguishing explicit native-chrome focus transfers
/// (e.g. clicking Omnibox/popovers -> `release_to_native_chrome = true`) from
/// in-page subframe/overlay interactions (e.g. Bitwarden inline overlay iframe -> `false`).
void prism_cef_host_set_focus_ex(
    PrismCefHostHandle * _Nullable handle,
    bool focused,
    bool release_to_native_chrome
);

/// Returns `true` if `key` is on the strict browser-preference whitelist accepted by
/// `prism_cef_runtime_set_pref_{bool,int,string}`.
bool prism_cef_runtime_is_allowed_pref_key(const char * _Nullable key);

/// Returns `true` if `url` is a legitimate `chrome-extension://<32-char-id>/...` extension
/// popout URL (such as Bitwarden Passkey / FIDO2 confirmation `vault_Fido2Popout`, vault unlock,
/// or wallet signature popups created via `chrome.windows.create`) that MUST be preserved as a
/// managed native popup window instead of being suppressed by `PrismChromeWindowSuppressorClient`.
bool prism_cef_is_allowed_extension_popout_url(const char * _Nullable url);

/// Applies a whitelisted boolean preference to both Global and Incognito CEF RequestContexts
/// (and stages it before `prism_cef_runtime_initialize()` if not yet initialized).
bool prism_cef_runtime_set_pref_bool(const char * _Nullable key, bool value);

/// Applies a whitelisted boolean preference specifically to the Incognito CEF RequestContext
/// (and stages it for future incognito sessions) without mutating the standard Global profile.
bool prism_cef_runtime_set_incognito_pref_bool(const char * _Nullable key, bool value);

/// Applies a whitelisted integer preference to both Global and Incognito CEF RequestContexts.
/// Changes under `webkit.webprefs.*` immediately notify live tabs to re-layout.
bool prism_cef_runtime_set_pref_int(const char * _Nullable key, int32_t value);

/// Applies a whitelisted UTF-8 string preference to both Global and Incognito CEF RequestContexts.
bool prism_cef_runtime_set_pref_string(
    const char * _Nullable key,
    const char * _Nullable value
);

/// Sets Chromium standard/serif/sans-serif/fixed font family preferences across Common (`Zyyy`),
/// Traditional Chinese (`Hant`), and Simplified Chinese (`Hans`) scripts, immediately updating
/// live tabs and staging defaults for newly created browsers.
bool prism_cef_runtime_set_font_families(
    const char * _Nullable standard_family,
    const char * _Nullable serif_family,
    const char * _Nullable sans_serif_family,
    const char * _Nullable fixed_family
);

/// Clears Global and Incognito CEF cookies (optionally restricted to cookies created at or after
/// `since_unix_ms` when `since_unix_ms > 0`, or all cookies when `since_unix_ms <= 0`) and/or HTTP cache.
/// Note: `prism_cef_runtime_clear_browsing_data(bool, bool)` remains ABI-compatible (equivalent to `since_unix_ms = 0`).
void prism_cef_runtime_clear_browsing_data_since(
    bool clear_cookies,
    bool clear_cache,
    int64_t since_unix_ms
);

/// Enables or disables GPU hardware acceleration for CEF (`--disable-gpu` + `--disable-gpu-compositing`
/// appended in `OnBeforeCommandLineProcessing` when disabled). Takes effect on next browser launch.
void prism_cef_runtime_set_hardware_acceleration_enabled(bool enabled);

/// Returns the currently configured hardware acceleration preference (default `true`).
bool prism_cef_runtime_is_hardware_acceleration_enabled(void);

/// Callback invoked on the main thread when a browser host intercepts a webpage context menu
/// (`CefContextMenuHandler::RunContextMenu`). `payload_json` encodes coordinates, page/link/media/
/// selection/editable state, navigation flags, and Chromium extension context menu items/submenus.
/// The receiver MUST eventually invoke either `prism_cef_context_menu_execute_command(menu_token, cmd_id)`
/// or `prism_cef_context_menu_cancel(menu_token)`.
typedef void (*PrismContextMenuCallback)(
    PrismCefHostHandle *handle,
    uint64_t menu_token,
    const char *payload_json,
    void * _Nullable context
);

/// Registers (or clears when NULL) the per-host native context menu callback.
void prism_cef_host_set_context_menu_callback(
    PrismCefHostHandle * _Nullable handle,
    PrismContextMenuCallback _Nullable callback,
    void * _Nullable context
);

/// Executes a Chromium/extension context menu `command_id` for a pending `menu_token`
/// (`CefRunContextMenuCallback::Continue`) and releases the token.
bool prism_cef_context_menu_execute_command(
    uint64_t menu_token,
    int32_t command_id
);

/// Cancels a pending context menu token (`CefRunContextMenuCallback::Cancel`) and releases it.
void prism_cef_context_menu_cancel(uint64_t menu_token);

/// Dispatches a synthetic context menu callback through `handle` for deterministic unit testing
/// (recording a live token that can be executed or canceled cleanly).
bool prism_cef_host_simulate_context_menu_for_testing(
    PrismCefHostHandle * _Nullable handle,
    const char * _Nullable payload_json,
    uint64_t * _Nullable out_token
);

/// Opens (or re-targets element inspection inside) real Chromium DevTools embedded directly inside
/// `container_nsview` (`SetAsChild` + `CEF_RUNTIME_STYLE_ALLOY`, zero standalone Chrome window).
/// Pass `inspect_x >= 0 && inspect_y >= 0` to inspect the element at that viewport coordinate.
bool prism_cef_host_open_embedded_devtools(
    PrismCefHostHandle * _Nullable handle,
    void * _Nullable container_nsview,
    int32_t width,
    int32_t height,
    int32_t inspect_x,
    int32_t inspect_y
);

/// Resizes the embedded Chromium DevTools view attached to `handle`.
void prism_cef_host_resize_embedded_devtools(
    PrismCefHostHandle * _Nullable handle,
    int32_t width,
    int32_t height
);

/// Closes the embedded Chromium DevTools attached to `handle` (`CloseDevTools()`).
void prism_cef_host_close_embedded_devtools(
    PrismCefHostHandle * _Nullable handle
);

/// Returns `true` if `handle` currently has embedded Chromium DevTools open.
bool prism_cef_host_is_devtools_open(
    const PrismCefHostHandle * _Nullable handle
);

/// Escapes `input` (of exact byte length `input_len`, permitting embedded NUL bytes) for safe
/// embedding inside a JavaScript single- or double-quoted string literal (`ExecuteJavaScript`).
/// Escapes `\`, `"`, `'`, `\b`, `\f`, `\n`, `\r`, `\t`, `<`, `>`, `</` (`\/` after `<`),
/// all remaining ASCII control bytes (`0x00..0x1F`, `0x7F`) as `\u00xx`, and UTF-8 `U+2028` /
/// `U+2029` line/paragraph separators as `\u2028` / `\u2029`, while preserving other valid UTF-8
/// byte sequences unmodified.
/// Passing `out_buf == NULL && out_buf_size == 0` probes and returns the exact required byte
/// length (excluding the NUL terminator) without writing.
/// When `out_buf != NULL && out_buf_size > 0`, writes at most `out_buf_size - 1` bytes, always
/// NUL-terminates `out_buf`, and returns the number of bytes written (excluding NUL).
size_t prism_cef_js_escape_string_literal(
    const char * _Nullable input,
    size_t input_len,
    char * _Nullable out_buf,
    size_t out_buf_size
);

/// Maximum external message pump timer interval in milliseconds (33ms, per CEF `cef_app.h`).
int64_t prism_cef_external_pump_max_timer_delay_ms(void);

/// Computes the effective next pump delay in milliseconds given a requested CEF `delay_ms`
/// and any currently armed timer remaining time (`current_remaining_ms < 0` if unarmed).
/// Guarantees:
/// - `requested_delay_ms <= 0` always returns `0` (immediate wakeup).
/// - Positive delays are clamped to `[1, prism_cef_external_pump_max_timer_delay_ms()]`.
/// - A later delay NEVER cancels or postpones an earlier already-armed timer.
int64_t prism_cef_compute_next_pump_delay_ms(
    int64_t requested_delay_ms,
    int64_t current_remaining_ms
);

/// Returns `true` for `NSEventType` values that require an immediate non-blocking CEF
/// message-pump wakeup after AppKit finishes dispatching (`FlagsChanged`, `KeyDown`, `KeyUp`)
/// so macOS Caps Lock / IME input source switching and Bopomofo composition stay lock-step.
bool prism_cef_should_wake_pump_for_nsevent_type(int64_t event_type);

PRISM_NULLABILITY_END

#ifdef __cplusplus
}
#endif

// ============================================================================
// Native AppKit Interfaces (Objective-C / Swift 6 Direct Import)
// ============================================================================

#ifdef __OBJC__

NS_ASSUME_NONNULL_BEGIN

/// `NSApplication` subclass implementing Chromium/CEF's `CefAppProtocol`
/// (`CrAppProtocol` / `CrAppControlProtocol`) for macOS event loop integration.
@interface PrismCefApplication : NSApplication

- (BOOL)isHandlingSendEvent;
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent;

@end

/// Native AppKit container NSView hosting either live CEF WebContents (PRISM_HAS_CEF=1)
/// or an honest native bridge host surface when prebuilt CEF is not yet installed.
/// Never uses WKWebView or Electron.
@interface PrismCefHostView : NSView

@property (nonatomic, copy, readonly) NSString *targetId;
@property (nonatomic, assign, readonly) PrismCefTargetKind targetKind;
@property (nonatomic, copy, readonly) NSString *displayedURL;
@property (nonatomic, copy, readonly) NSString *displayedTitle;
@property (nonatomic, assign, readonly) uint64_t blockedRequestCount;
@property (nonatomic, assign, readonly) PrismCefBackendKind backendKind;

@end

#ifdef __cplusplus
extern "C" {
#endif

/// Returns the native AppKit NSView owned by `handle` for embedding in an NSWindow.
/// Returns nil if `handle` is NULL or has already been torn down.
NSView * _Nullable prism_cef_host_get_view(PrismCefHostHandle * _Nullable handle);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

#endif // __OBJC__

#endif // PRISM_CEF_BRIDGE_H
