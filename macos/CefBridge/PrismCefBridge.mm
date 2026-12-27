#import "PrismCefBridge.h"

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_parser.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/wrapper/cef_helpers.h"
#endif

// ============================================================================
// Internal Helpers
// ============================================================================

namespace {

std::atomic<uint64_t> g_active_host_count{0};
std::atomic<bool> g_runtime_initialized{false};

constexpr NSUInteger kMaxFormJsonSanitizeDepth = 32;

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

std::string js_escape_string_literal(const std::string &input) {
    std::string out;
    out.reserve(input.size() + 16);
    for (unsigned char c : input) {
        switch (c) {
            case '\\': out += "\\\\"; break;
            case '"': out += "\\\""; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            case '<': out += "\\u003c"; break;
            case '>': out += "\\u003e"; break;
            default:
                out.push_back(static_cast<char>(c));
                break;
        }
    }
    return out;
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

struct CdpResponseSlot {
    PrismCdpResponseCallback callback;
    void *context;
};

struct CdpTransportSlot {
    PrismCdpTransportCallback callback;
    void *context;
};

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
- (instancetype)initWithFrame:(NSRect)frameRect
                     targetId:(NSString *)targetId
                   targetKind:(PrismCefTargetKind)targetKind
                  backendKind:(PrismCefBackendKind)backendKind;
- (void)updateDisplayURL:(NSString *)url
                   title:(NSString *)title
            blockedCount:(uint64_t)blockedCount;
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

    std::atomic<bool> torn_down{false};
    std::atomic<bool> counted_active{true};

    // Back-pointer to the public handle; cleared under `load_end_dispatch_mutex` before `delete handle`
    // so concurrent CEF callbacks never observe a dangling `PrismCefHostHandle *`.
    std::atomic<PrismCefHost *> public_handle{nullptr};
    std::mutex load_end_dispatch_mutex;

    // Lock-free hot-path slots for Hook 1 (`OnBeforeResourceLoad`).
    // Retired slots remain alive until `PrismCefHostState` destruction (after all weak_ptr locks drop).
    std::atomic<const InterceptorSlot *> active_interceptor{nullptr};
    std::mutex slot_write_mutex;
    std::vector<std::unique_ptr<InterceptorSlot>> interceptor_slots;

    std::atomic<const LoadEndSlot *> active_load_end{nullptr};
    std::vector<std::unique_ptr<LoadEndSlot>> load_end_slots;

    std::atomic<const CdpResponseSlot *> active_cdp_response{nullptr};
    std::vector<std::unique_ptr<CdpResponseSlot>> cdp_response_slots;

    std::atomic<const CdpTransportSlot *> active_cdp_transport{nullptr};
    std::vector<std::unique_ptr<CdpTransportSlot>> cdp_transport_slots;

    // Lock-free atomic network telemetry counters.
    std::atomic<uint64_t> total_requests{0};
    std::atomic<uint64_t> blocked_requests{0};
    std::atomic<uint64_t> redirected_requests{0};

    // Monotonic CDP message ID generator.
    std::atomic<int32_t> next_cdp_message_id{1};

    // Protected mutable host state (navigation, injections, hibernation snapshot).
    mutable std::mutex state_mutex;
    std::vector<std::string> history;
    int64_t history_index{-1};
    std::string current_url{"about:blank"};
    std::string current_title{"New Tab"};
    double scroll_x{0.0};
    double scroll_y{0.0};
    std::string non_sensitive_form_json{"{}"};

    uint64_t cosmetic_injection_count{0};
    uint64_t scriptlet_injection_count{0};
    bool youtube_live_guard_active{false};
    std::string last_cosmetic_css;
    std::string last_scriptlet_js;

    // Native AppKit NSView container (materialized only on the main thread).
    PrismCefHostView * __strong host_view{nil};

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefRefPtr<prism_cef_live::PrismCefClient> cef_client;
    CefRefPtr<CefBrowser> cef_browser;
    CefRefPtr<CefRegistration> devtools_registration;
#endif

    PrismCefHostState(PrismCefTargetKind kind, std::string id, double width, double height);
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
};

/// Opaque C handle owning a `std::shared_ptr<PrismCefHostState>`.
/// Background CEF threads hold `std::weak_ptr<PrismCefHostState>` so `prism_cef_host_destroy`
/// can never trigger a Use-After-Free or data race while a CEF IO/UI callback is in flight.
struct PrismCefHost {
    std::shared_ptr<PrismCefHostState> state;
};

namespace {

/// Lock-free, zero-allocation hot-path evaluation operating directly on `PrismCefHostState`.
PrismNetworkInterceptDecision evaluate_resource_request_state(
    PrismCefHostState *state,
    const char *request_url,
    const char *source_url,
    const char *resource_type
) noexcept {
    PrismNetworkInterceptDecision decision;
    decision.block = false;
    decision.redirect_url[0] = '\0';
    decision.matched_rule[0] = '\0';

    if (state == nullptr || request_url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return decision;
    }

    state->total_requests.fetch_add(1, std::memory_order_relaxed);

    const InterceptorSlot *slot = state->active_interceptor.load(std::memory_order_acquire);
    if (slot == nullptr || slot->callback == nullptr) {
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
    const CdpResponseSlot *slot = state->active_cdp_response.load(std::memory_order_acquire);
    if (slot == nullptr || slot->callback == nullptr) {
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

bool notify_load_end_state(
    PrismCefHostState *state,
    const char *page_url,
    int32_t http_status_code
) {
    if (state == nullptr || page_url == nullptr
        || state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> dispatch_lock(state->load_end_dispatch_mutex);
    if (state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    PrismCefHost *handle = state->public_handle.load(std::memory_order_acquire);
    if (handle == nullptr) {
        return false;
    }
    const LoadEndSlot *slot = state->active_load_end.load(std::memory_order_acquire);
    if (slot == nullptr || slot->callback == nullptr) {
        return true;
    }
    slot->callback(handle, page_url, http_status_code, slot->context);
    return true;
}

} // namespace

// ============================================================================
// Live CEF C++ Classes (`#if PRISM_HAS_CEF`, Weak-Pointer Safe Across Threads)
// ============================================================================

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF

namespace prism_cef_live {

class PrismCefApp final : public CefApp, public CefBrowserProcessHandler {
public:
    PrismCefApp() = default;

    CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
        return this;
    }

    void OnBeforeCommandLineProcessing(
        const CefString & /*process_type*/,
        CefRefPtr<CefCommandLine> command_line
    ) override {
        if (command_line != nullptr) {
            command_line->AppendSwitch("use-mock-keychain");
        }
    }

private:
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
        return RV_CONTINUE;
    }

private:
    const std::weak_ptr<PrismCefHostState> host_state_;
    IMPLEMENT_REFCOUNTING(PrismCefResourceRequestHandler);
};

class PrismCefClient final : public CefClient,
                             public CefLifeSpanHandler,
                             public CefRequestHandler,
                             public CefLoadHandler {
public:
    explicit PrismCefClient(std::weak_ptr<PrismCefHostState> host_state)
        : host_state_(host_state),
          resource_handler_(new PrismCefResourceRequestHandler(host_state)),
          devtools_observer_(new PrismCefDevToolsObserver(host_state)) {}

    CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
    CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
    CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }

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

    void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
        const auto state = host_state_.lock();
        if (!state || browser == nullptr) {
            return;
        }
        std::lock_guard<std::mutex> lock(state->state_mutex);
        if (state->torn_down.load(std::memory_order_acquire)) {
            if (browser->GetHost() != nullptr) {
                browser->GetHost()->CloseBrowser(true);
            }
            return;
        }
        state->cef_browser = browser;
        if (browser->GetHost() != nullptr && devtools_observer_ != nullptr) {
            state->devtools_registration =
                browser->GetHost()->AddDevToolsMessageObserver(devtools_observer_);
        }
    }

    void OnBeforeClose(CefRefPtr<CefBrowser> /*browser*/) override {
        const auto state = host_state_.lock();
        if (!state) {
            return;
        }
        std::lock_guard<std::mutex> lock(state->state_mutex);
        state->devtools_registration = nullptr;
        state->cef_browser = nullptr;
    }

    void OnLoadEnd(
        CefRefPtr<CefBrowser> /*browser*/,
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
        notify_load_end_state(state.get(), page_url.c_str(), httpStatusCode);
    }

private:
    const std::weak_ptr<PrismCefHostState> host_state_;
    CefRefPtr<PrismCefResourceRequestHandler> resource_handler_;
    CefRefPtr<PrismCefDevToolsObserver> devtools_observer_;
    IMPLEMENT_REFCOUNTING(PrismCefClient);
};

CefRefPtr<PrismCefApp> g_cef_app;

} // namespace prism_cef_live

#endif // PRISM_HAS_CEF

PrismCefHostState::PrismCefHostState(PrismCefTargetKind kind, std::string id, double width, double height)
    : target_kind(kind),
      target_id(std::move(id)),
      initial_width(width > 0.0 ? width : 1024.0),
      initial_height(height > 0.0 ? height : 768.0) {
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

bool prism_cef_runtime_initialize(const char *cache_path) {
    bool expected = false;
    if (!g_runtime_initialized.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) {
        return true;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefMainArgs main_args(0, nullptr);
    prism_cef_live::g_cef_app = new prism_cef_live::PrismCefApp();
    CefSettings settings;
    settings.no_sandbox = false;
    settings.external_message_pump = true;
    if (cache_path != nullptr && cache_path[0] != '\0') {
        CefString(&settings.root_cache_path).FromString(cache_path);
    }
    if (!CefInitialize(main_args, settings, prism_cef_live::g_cef_app, nullptr)) {
        prism_cef_live::g_cef_app = nullptr;
        g_runtime_initialized.store(false, std::memory_order_release);
        return false;
    }
    return true;
#else
    (void)cache_path;
    return true;
#endif
}

void prism_cef_runtime_shutdown(void) {
    bool expected = true;
    if (!g_runtime_initialized.compare_exchange_strong(expected, false, std::memory_order_acq_rel)) {
        return;
    }
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    CefShutdown();
    prism_cef_live::g_cef_app = nullptr;
#endif
}

PrismCefHostHandle *prism_cef_host_create(PrismCefHostConfig config) {
    std::string target_id = (config.target_id != nullptr && config.target_id[0] != '\0')
        ? std::string(config.target_id)
        : std::string("tab-unnamed");

    auto state = std::make_shared<PrismCefHostState>(
        config.target_kind,
        std::move(target_id),
        config.width,
        config.height
    );
    auto *handle = new (std::nothrow) PrismCefHost{state};
    if (handle == nullptr) {
        return nullptr;
    }
    state->public_handle.store(handle, std::memory_order_release);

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

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (g_runtime_initialized.load(std::memory_order_acquire) && state->host_view != nil) {
            state->cef_client = new prism_cef_live::PrismCefClient(state);
            CefWindowInfo window_info;
            window_info.SetAsChild(
                (__bridge void *)state->host_view,
                CefRect(0, 0, static_cast<int>(state->initial_width), static_cast<int>(state->initial_height))
            );
            CefBrowserSettings browser_settings;
            CefBrowserHost::CreateBrowser(
                window_info,
                state->cef_client,
                initial_url,
                browser_settings,
                nullptr,
                nullptr
            );
        }
#endif
    }

    return handle;
}

void prism_cef_host_destroy(PrismCefHostHandle *handle) {
    if (handle == nullptr) {
        return;
    }
    prism_cef_host_teardown_webcontents(handle, nullptr);
    if (handle->state) {
        // Drain any in-flight `OnLoadEnd` dispatch and detach the public handle before freeing it.
        std::lock_guard<std::mutex> drain_lock(handle->state->load_end_dispatch_mutex);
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
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return handle->state->ensure_view_main_thread_locked();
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
        state.scroll_x = 0.0;
        state.scroll_y = 0.0;
        state.sync_view_display_if_on_main_thread(effective_url, derived_title);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser != nullptr && state.cef_browser->GetMainFrame() != nullptr) {
            state.cef_browser->GetMainFrame()->LoadURL(effective_url);
            return true;
        }
#endif
    }

    // In bridge-host-only mode (or before live browser attaches), dispatch Hook 2 immediately.
    notify_load_end_state(&state, effective_url.c_str(), 200);
    return true;
}

bool prism_cef_host_go_back(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;
    std::string target_url;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.history_index <= 0) {
            return false;
        }
        state.history_index -= 1;
        target_url = state.history[static_cast<size_t>(state.history_index)];
        state.current_url = target_url;
        state.current_title = derive_title_from_url(target_url);
        state.sync_view_display_if_on_main_thread(target_url, state.current_title);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser != nullptr && state.cef_browser->CanGoBack()) {
            state.cef_browser->GoBack();
            return true;
        }
#endif
    }
    notify_load_end_state(&state, target_url.c_str(), 200);
    return true;
}

bool prism_cef_host_go_forward(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;
    std::string target_url;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.history_index < 0
            || static_cast<size_t>(state.history_index + 1) >= state.history.size()) {
            return false;
        }
        state.history_index += 1;
        target_url = state.history[static_cast<size_t>(state.history_index)];
        state.current_url = target_url;
        state.current_title = derive_title_from_url(target_url);
        state.sync_view_display_if_on_main_thread(target_url, state.current_title);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser != nullptr && state.cef_browser->CanGoForward()) {
            state.cef_browser->GoForward();
            return true;
        }
#endif
    }
    notify_load_end_state(&state, target_url.c_str(), 200);
    return true;
}

bool prism_cef_host_reload(PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    auto &state = *handle->state;
    std::string url;
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        url = state.current_url;
#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser != nullptr) {
            state.cef_browser->Reload();
            return true;
        }
#endif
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
    notify_load_end_state(&state, url.c_str(), 200);
    return true;
}

bool prism_cef_host_can_go_back(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return handle->state->history_index > 0;
}

bool prism_cef_host_can_go_forward(const PrismCefHostHandle *handle) {
    if (handle == nullptr || !handle->state
        || handle->state->torn_down.load(std::memory_order_acquire)) {
        return false;
    }
    std::lock_guard<std::mutex> lock(handle->state->state_mutex);
    return handle->state->history_index >= 0
        && static_cast<size_t>(handle->state->history_index + 1) < handle->state->history.size();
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
    if (callback == nullptr) {
        state.active_interceptor.store(nullptr, std::memory_order_release);
        return;
    }
    auto slot = std::make_unique<InterceptorSlot>(InterceptorSlot{callback, context});
    const InterceptorSlot *raw_ptr = slot.get();
    {
        std::lock_guard<std::mutex> lock(state.slot_write_mutex);
        state.interceptor_slots.push_back(std::move(slot));
        state.active_interceptor.store(raw_ptr, std::memory_order_release);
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
    if (callback == nullptr) {
        state.active_load_end.store(nullptr, std::memory_order_release);
        return;
    }
    auto slot = std::make_unique<LoadEndSlot>(LoadEndSlot{callback, context});
    const LoadEndSlot *raw_ptr = slot.get();
    {
        std::lock_guard<std::mutex> lock(state.slot_write_mutex);
        state.load_end_slots.push_back(std::move(slot));
        state.active_load_end.store(raw_ptr, std::memory_order_release);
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
    std::lock_guard<std::mutex> lock(state.state_mutex);
    if (state.torn_down.load(std::memory_order_acquire)) {
        return false;
    }

    if (has_css) {
        state.last_cosmetic_css = cosmetic_css;
        state.cosmetic_injection_count += 1;
    }
    if (has_js) {
        state.last_scriptlet_js = scriptlet_js;
        state.scriptlet_injection_count += 1;
    }
    state.youtube_live_guard_active = youtube_live_guard_active;

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
    if (state.cef_browser != nullptr && state.cef_browser->GetMainFrame() != nullptr) {
        CefRefPtr<CefFrame> main_frame = state.cef_browser->GetMainFrame();
        if (has_css) {
            const std::string escaped = js_escape_string_literal(state.last_cosmetic_css);
            const std::string css_injector =
                "(function(){var s=document.querySelector('style[data-prism-cosmetic=\"1\"]');"
                "if(!s){s=document.createElement('style');s.setAttribute('data-prism-cosmetic','1');"
                "(document.head||document.documentElement).appendChild(s);}"
                "s.textContent=\"" + escaped + "\";})();";
            main_frame->ExecuteJavaScript(css_injector, "prism://cosmetic.js", 1);
        }
        if (has_js) {
            main_frame->ExecuteJavaScript(state.last_scriptlet_js, "prism://scriptlet.js", 1);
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
    if (callback == nullptr) {
        state.active_cdp_response.store(nullptr, std::memory_order_release);
        return;
    }
    auto slot = std::make_unique<CdpResponseSlot>(CdpResponseSlot{callback, context});
    const CdpResponseSlot *raw_ptr = slot.get();
    {
        std::lock_guard<std::mutex> lock(state.slot_write_mutex);
        state.cdp_response_slots.push_back(std::move(slot));
        state.active_cdp_response.store(raw_ptr, std::memory_order_release);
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
    if (callback == nullptr) {
        state.active_cdp_transport.store(nullptr, std::memory_order_release);
        return;
    }
    auto slot = std::make_unique<CdpTransportSlot>(CdpTransportSlot{callback, context});
    const CdpTransportSlot *raw_ptr = slot.get();
    {
        std::lock_guard<std::mutex> lock(state.slot_write_mutex);
        state.cdp_transport_slots.push_back(std::move(slot));
        state.active_cdp_transport.store(raw_ptr, std::memory_order_release);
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
    {
        std::lock_guard<std::mutex> lock(state.state_mutex);
        if (state.cef_browser != nullptr && state.cef_browser->GetHost() != nullptr) {
            CefRefPtr<CefDictionaryValue> params_dict = nullptr;
            if (params_json != nullptr && params_json[0] != '\0') {
                CefRefPtr<CefValue> parsed = CefParseJSON(params_json, JSON_PARSER_RFC);
                if (parsed != nullptr && parsed->GetType() == VTYPE_DICTIONARY) {
                    params_dict = parsed->GetDictionary();
                }
            }
            const int dispatched = state.cef_browser->GetHost()->ExecuteDevToolsMethod(
                message_id,
                method,
                params_dict
            );
            return dispatched > 0 ? dispatched : -1;
        }
    }
#endif

    const CdpTransportSlot *transport = state.active_cdp_transport.load(std::memory_order_acquire);
    if (transport != nullptr && transport->callback != nullptr) {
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

    // Honest reporting: do not fabricate DOM/AXTree payloads when live CEF is absent
    // and no external CDP transport has been registered.
    deliver_cdp_response_state(
        &state,
        method,
        message_id,
        false,
        nullptr,
        "Live CEF runtime not linked (bridge-host-only); register CDP transport or install prebuilt CEF"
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

        // Disarm lock-free callbacks immediately.
        state.active_interceptor.store(nullptr, std::memory_order_release);
        state.active_load_end.store(nullptr, std::memory_order_release);
        state.active_cdp_response.store(nullptr, std::memory_order_release);
        state.active_cdp_transport.store(nullptr, std::memory_order_release);

#if defined(PRISM_HAS_CEF) && PRISM_HAS_CEF
        if (state.cef_browser != nullptr && state.cef_browser->GetHost() != nullptr) {
            state.cef_browser->GetHost()->CloseBrowser(true);
        }
        state.devtools_registration = nullptr;
        state.cef_browser = nullptr;
        state.cef_client = nullptr;
#endif
        state.history.clear();
        state.history.shrink_to_fit();
        state.history_index = -1;
        state.current_url.clear();
        state.current_title.clear();
        state.non_sensitive_form_json.clear();
        state.last_cosmetic_css.clear();
        state.last_scriptlet_js.clear();
        view_to_detach = state.host_view;
        state.host_view = nil;
    }

    if (view_to_detach != nil && view_to_detach.superview != nil) {
        if ([NSThread isMainThread]) {
            [view_to_detach removeFromSuperview];
        } else {
            PrismCefHostView *captured = view_to_detach;
            dispatch_async(dispatch_get_main_queue(), ^{
                [captured removeFromSuperview];
            });
        }
    }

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

} // extern "C"
