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
// Runtime Metadata & Global CEF Process Lifecycle
// ============================================================================

uint32_t prism_cef_bridge_abi_version(void);
PrismCefBackendKind prism_cef_runtime_backend_kind(void);
const char *prism_cef_runtime_backend_name(void);
bool prism_cef_has_live_cef(void);

/// Initializes the global CEF runtime (when PRISM_HAS_CEF=1) or bridge host runtime.
bool prism_cef_runtime_initialize(const char * _Nullable cache_path);
/// Shuts down the global CEF runtime cleanly.
void prism_cef_runtime_shutdown(void);

// ============================================================================
// Host Lifecycle & Navigation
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
bool prism_cef_host_can_go_back(const PrismCefHostHandle * _Nullable handle);
bool prism_cef_host_can_go_forward(const PrismCefHostHandle * _Nullable handle);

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

PRISM_NULLABILITY_END

#ifdef __cplusplus
}
#endif

// ============================================================================
// Native AppKit NSView Host Interface (Objective-C / Swift 6 Direct Import)
// ============================================================================

#ifdef __OBJC__

NS_ASSUME_NONNULL_BEGIN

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
