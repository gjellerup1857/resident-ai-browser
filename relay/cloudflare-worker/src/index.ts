import { DurableObject } from "cloudflare:workers";
import { PRISM_FAVICON_ICO, PRISM_ICON_128_PNG } from "./iconAssets";

// ============================================================================
// Project Prism — $0 Free-Tier Cloudflare Workers + SQLite Durable Objects Relay
// ============================================================================
// Architecture:
// - One SQLite-backed Durable Object per Prism device (`DEVICE_RELAY.getByName(deviceId)`).
// - Uses WebSocket Hibernation (`ctx.acceptWebSocket` + `setWebSocketAutoResponse("ping", "pong")`)
//   so idle browser connections consume ZERO Durable Object compute duration on the Free plan.
// - Each device receives a permanent, isolated fixed URL:
//     https://<worker>.workers.dev/d/<device_id>/mcp
// - Device ownership is permanently bound on first connect via SHA-256(X-Prism-Device-Secret)
//   stored in DO SQLite and verified with Web Crypto constant-time comparison.
// - All OAuth 2.1 validation, Zero-AI protection, and macOS native NSPanel Red-tier approvals
//   execute locally inside the user's Prism.app; this relay never stores page content or tokens.

export interface Env {
  DEVICE_RELAY: DurableObjectNamespace<DeviceRelayDO>;
}

const DEVICE_ID_REGEX = /^d_[a-f0-9]{16,32}$/;
const DEVICE_SECRET_REGEX = /^[a-fA-F0-9]{32,128}$/;
const MAX_REQUEST_BODY_BYTES = 4 * 1024 * 1024; // 4 MiB bounded buffer
const MAX_RESPONSE_BODY_BYTES = 16 * 1024 * 1024; // 16 MiB bounded response
const RELAY_REQUEST_TIMEOUT_MS = 30_000;

const ALLOWED_REQUEST_HEADERS = new Set([
  "accept",
  "authorization",
  "content-type",
  "host",
  "mcp-protocol-version",
  "mcp-session-id",
  "origin",
  "user-agent",
]);

const ALLOWED_RESPONSE_HEADERS = new Set([
  "access-control-allow-headers",
  "access-control-allow-methods",
  "access-control-allow-origin",
  "access-control-expose-headers",
  "allow",
  "cache-control",
  "content-type",
  "location",
  "mcp-session-id",
  "retry-after",
  "vary",
  "www-authenticate",
  "x-content-type-options",
  "x-robots-tag",
]);

interface RelayHttpRequestFrame {
  type: "http_request";
  id: string;
  method: string;
  path: string;
  headers: Record<string, string>;
  body_b64: string;
}

interface RelayHttpResponseFrame {
  type: "http_response";
  id: string;
  status: number;
  headers?: Record<string, string>;
  body_b64?: string;
}

interface PendingRequestEntry {
  resolve: (response: Response) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface ResolvedRoute {
  deviceId: string;
  kind: "connect" | "proxy";
  localPath: string;
}

function jsonResponse(
  status: number,
  payload: Record<string, unknown>,
  extraHeaders?: Record<string, string>,
): Response {
  const headers = new Headers({
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    "X-Robots-Tag": "none",
    "Access-Control-Allow-Origin": "*",
    ...extraHeaders,
  });
  return new Response(JSON.stringify(payload), { status, headers });
}

function bytesToBase64(bytes: Uint8Array): string {
  if (bytes.length === 0) return "";
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const chunk = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
    binary += String.fromCharCode(...chunk);
  }
  return btoa(binary);
}

function base64ToBytes(b64: string): Uint8Array {
  if (!b64) return new Uint8Array(0);
  const binary = atob(b64);
  if (binary.length > MAX_RESPONSE_BODY_BYTES) {
    throw new Error("relay_response_too_large");
  }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

async function readBoundedBody(
  request: Request,
  maxBytes: number,
): Promise<Uint8Array | null> {
  const declaredLength = request.headers.get("content-length");
  if (declaredLength !== null) {
    const parsed = Number.parseInt(declaredLength, 10);
    if (Number.isFinite(parsed) && parsed > maxBytes) {
      return null;
    }
  }
  if (!request.body) {
    return new Uint8Array(0);
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        total += value.byteLength;
        if (total > maxBytes) {
          await reader.cancel();
          return null;
        }
        chunks.push(value);
      }
    }
  } finally {
    reader.releaseLock();
  }
  const out = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}

async function sha256Bytes(input: string): Promise<Uint8Array> {
  const encoded = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest("SHA-256", encoded);
  return new Uint8Array(digest);
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function hexToBytes(hex: string): Uint8Array | null {
  if (hex.length % 2 !== 0) return null;
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) {
    const byte = Number.parseInt(hex.slice(i * 2, i * 2 + 2), 16);
    if (Number.isNaN(byte)) return null;
    out[i] = byte;
  }
  return out;
}

function timingSafeEqualBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.byteLength !== b.byteLength) return false;
  // Cloudflare Workers provides `crypto.subtle.timingSafeEqual`.
  const subtle = crypto.subtle as SubtleCrypto & {
    timingSafeEqual?: (a: ArrayBufferView, b: ArrayBufferView) => boolean;
  };
  if (typeof subtle.timingSafeEqual === "function") {
    return subtle.timingSafeEqual(a, b);
  }
  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

/**
 * Resolves incoming Cloudflare Worker URLs into either a device WebSocket control channel
 * or a proxied local `prism-mcp-server` path (supporting RFC 9728 & RFC 8414 path insertion).
 */
export function resolveRelayRoute(url: URL): ResolvedRoute | null {
  const pathname = url.pathname;
  const search = url.search;

  // 1. RFC 9728 path-inserted Protected Resource Metadata:
  //    /.well-known/oauth-protected-resource/d/<device_id>[/mcp]
  const prmMatch = pathname.match(
    /^\/\.well-known\/oauth-protected-resource\/d\/([^/]+)(\/mcp)?\/?$/,
  );
  if (prmMatch && DEVICE_ID_REGEX.test(prmMatch[1])) {
    return {
      deviceId: prmMatch[1],
      kind: "proxy",
      localPath: `/.well-known/oauth-protected-resource/mcp${search}`,
    };
  }

  // 2. RFC 8414 / OIDC path-inserted Authorization Server Metadata:
  //    /.well-known/oauth-authorization-server/d/<device_id>[/mcp]
  //    /.well-known/openid-configuration/d/<device_id>[/mcp]
  const asmMatch = pathname.match(
    /^\/\.well-known\/(oauth-authorization-server|openid-configuration)\/d\/([^/]+)(\/mcp)?\/?$/,
  );
  if (asmMatch && DEVICE_ID_REGEX.test(asmMatch[2])) {
    return {
      deviceId: asmMatch[2],
      kind: "proxy",
      localPath: `/.well-known/${asmMatch[1]}${search}`,
    };
  }

  // 3. Device-scoped paths: /d/<device_id>/...
  const deviceMatch = pathname.match(/^\/d\/([^/]+)(\/.*)?$/);
  if (!deviceMatch || !DEVICE_ID_REGEX.test(deviceMatch[1])) {
    return null;
  }

  const deviceId = deviceMatch[1];
  const rest = deviceMatch[2] ?? "/";

  if (rest === "/connect") {
    return { deviceId, kind: "connect", localPath: "/connect" };
  }

  // Normalize device-scoped well-known & MCP/OAuth routes for the local prism-mcp-server.
  if (
    rest === "/mcp" ||
    rest === "/mcp/" ||
    rest === "/" ||
    rest === "" ||
    rest === "/.well-known/oauth-protected-resource" ||
    rest === "/.well-known/oauth-protected-resource/mcp" ||
    rest === "/.well-known/oauth-authorization-server" ||
    rest === "/.well-known/oauth-authorization-server/mcp" ||
    rest === "/.well-known/openid-configuration" ||
    rest === "/.well-known/openid-configuration/mcp" ||
    rest === "/oauth/register" ||
    rest === "/oauth/authorize" ||
    rest === "/oauth/authorize/decision" ||
    rest === "/oauth/token" ||
    rest === "/oauth/revoke"
  ) {
    const normalizedRest = rest === "/" || rest === "" ? "/mcp" : rest;
    return {
      deviceId,
      kind: "proxy",
      localPath: `${normalizedRest}${search}`,
    };
  }

  return null;
}

export class DeviceRelayDO extends DurableObject<Env> {
  private readonly pending = new Map<string, PendingRequestEntry>();

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.ctx.blockConcurrencyWhile(async () => {
      this.ctx.storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS device_auth (
          id INTEGER PRIMARY KEY CHECK (id = 1),
          secret_hash TEXT NOT NULL,
          created_at INTEGER NOT NULL
        )
      `);
    });
    // Edge-level ping/pong keeps WebSockets alive without waking the hibernating DO.
    this.ctx.setWebSocketAutoResponse(
      new WebSocketRequestResponsePair("ping", "pong"),
    );
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const relayMode = request.headers.get("X-Prism-Relay-Kind");
    const localPath = request.headers.get("X-Prism-Relay-Local-Path") ?? "/mcp";

    if (relayMode === "connect" || url.pathname.endsWith("/connect")) {
      return this.handleDeviceConnect(request);
    }
    return this.handleProxyRequest(request, localPath);
  }

  private async handleDeviceConnect(request: Request): Promise<Response> {
    if (request.method !== "GET") {
      return jsonResponse(405, { error: "method_not_allowed" });
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return jsonResponse(426, { error: "websocket_upgrade_required" });
    }

    const secret = request.headers.get("X-Prism-Device-Secret")?.trim() ?? "";
    if (!DEVICE_SECRET_REGEX.test(secret)) {
      return jsonResponse(401, { error: "invalid_device_secret" });
    }

    const presentedHashBytes = await sha256Bytes(secret);
    const presentedHashHex = bytesToHex(presentedHashBytes);

    const existingRows = this.ctx.storage.sql
      .exec<{ secret_hash: string }>(
        "SELECT secret_hash FROM device_auth WHERE id = 1",
      )
      .toArray();

    if (existingRows.length === 0) {
      this.ctx.storage.sql.exec(
        "INSERT INTO device_auth (id, secret_hash, created_at) VALUES (1, ?, ?)",
        presentedHashHex,
        Date.now(),
      );
    } else {
      const storedBytes = hexToBytes(existingRows[0].secret_hash);
      if (
        !storedBytes ||
        !timingSafeEqualBytes(storedBytes, presentedHashBytes)
      ) {
        return jsonResponse(403, { error: "device_secret_mismatch" });
      }
    }

    // Replace any stale device sockets cleanly before accepting the fresh tunnel.
    for (const oldSocket of this.ctx.getWebSockets("device")) {
      try {
        oldSocket.close(1000, "replaced_by_new_connection");
      } catch {
        // Ignore already-closed socket errors.
      }
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.ctx.acceptWebSocket(server, ["device"]);

    return new Response(null, {
      status: 101,
      webSocket: client,
    });
  }

  private async handleProxyRequest(
    request: Request,
    localPath: string,
  ): Promise<Response> {
    const startMs = Date.now();
    const deviceSockets = this.ctx.getWebSockets("device");
    const activeSocket = deviceSockets[deviceSockets.length - 1];
    if (!activeSocket) {
      return jsonResponse(503, {
        error: "prism_device_offline",
        message: "Prism browser is offline or Remote MCP Relay is disconnected.",
      });
    }

    const bodyBytes = await readBoundedBody(request, MAX_REQUEST_BODY_BYTES);
    if (bodyBytes === null) {
      return jsonResponse(413, { error: "request_body_too_large" });
    }

    const forwardedHeaders: Record<string, string> = {};
    request.headers.forEach((value, key) => {
      const lower = key.toLowerCase();
      if (ALLOWED_REQUEST_HEADERS.has(lower)) {
        forwardedHeaders[lower] = value;
      }
    });
    const reqUrl = new URL(request.url);
    forwardedHeaders["host"] = reqUrl.host;

    const reqId = crypto.randomUUID();
    const frame: RelayHttpRequestFrame = {
      type: "http_request",
      id: reqId,
      method: request.method,
      path: localPath,
      headers: forwardedHeaders,
      body_b64: bytesToBase64(bodyBytes),
    };

    return new Promise<Response>((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(reqId);
        console.log(
          JSON.stringify({
            event: "relay_timeout",
            method: request.method,
            path: localPath.split("?")[0],
            status: 504,
            duration_ms: Date.now() - startMs,
          }),
        );
        resolve(
          jsonResponse(504, {
            error: "prism_relay_timeout",
            message: "Timed out waiting for local Prism browser response.",
          }),
        );
      }, RELAY_REQUEST_TIMEOUT_MS);

      this.pending.set(reqId, { resolve, timer });

      try {
        activeSocket.send(JSON.stringify(frame));
      } catch {
        clearTimeout(timer);
        this.pending.delete(reqId);
        resolve(
          jsonResponse(503, {
            error: "prism_device_disconnected",
            message: "Failed sending request to connected Prism browser.",
          }),
        );
      }
    });
  }

  async webSocketMessage(
    _ws: WebSocket,
    message: string | ArrayBuffer,
  ): Promise<void> {
    const raw =
      typeof message === "string"
        ? message
        : new TextDecoder().decode(message);
    if (raw === "ping" || raw === "pong") {
      return;
    }

    let parsed: RelayHttpResponseFrame;
    try {
      parsed = JSON.parse(raw) as RelayHttpResponseFrame;
    } catch {
      return;
    }
    if (parsed.type !== "http_response" || typeof parsed.id !== "string") {
      return;
    }

    const entry = this.pending.get(parsed.id);
    if (!entry) {
      return;
    }
    clearTimeout(entry.timer);
    this.pending.delete(parsed.id);

    const status =
      typeof parsed.status === "number" &&
      parsed.status >= 100 &&
      parsed.status <= 599
        ? Math.trunc(parsed.status)
        : 502;

    const responseHeaders = new Headers();
    if (parsed.headers && typeof parsed.headers === "object") {
      for (const [k, v] of Object.entries(parsed.headers)) {
        const lower = k.toLowerCase();
        if (ALLOWED_RESPONSE_HEADERS.has(lower) && typeof v === "string") {
          responseHeaders.set(k, v);
        }
      }
    }
    if (!responseHeaders.has("X-Robots-Tag")) {
      responseHeaders.set("X-Robots-Tag", "none");
    }
    if (!responseHeaders.has("X-Content-Type-Options")) {
      responseHeaders.set("X-Content-Type-Options", "nosniff");
    }

    try {
      const bodyBytes = base64ToBytes(parsed.body_b64 ?? "");
      const bodyBuffer =
        status === 204 || status === 304 ? null : bodyBytes;
      entry.resolve(
        new Response(bodyBuffer, {
          status,
          headers: responseHeaders,
        }),
      );
    } catch {
      entry.resolve(
        jsonResponse(502, {
          error: "invalid_relay_response",
        }),
      );
    }
  }

  async webSocketClose(ws: WebSocket): Promise<void> {
    this.failPendingIfNoActiveSockets(ws);
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this.failPendingIfNoActiveSockets(ws);
  }

  private failPendingIfNoActiveSockets(closedSocket: WebSocket): void {
    const remaining = this.ctx
      .getWebSockets("device")
      .filter((s) => s !== closedSocket);
    if (remaining.length > 0) {
      return;
    }
    for (const [id, entry] of this.pending.entries()) {
      clearTimeout(entry.timer);
      this.pending.delete(id);
      entry.resolve(
        jsonResponse(503, {
          error: "prism_device_disconnected",
          message: "Prism browser disconnected while handling request.",
        }),
      );
    }
  }
}

function escapeHtmlAttr(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function staticAssetResponse(
  method: string,
  contentType: string,
  bytes: Uint8Array,
): Response {
  const headers = new Headers({
    "Content-Type": contentType,
    "Content-Length": String(bytes.byteLength),
    "Cache-Control": "public, max-age=86400",
    "Access-Control-Allow-Origin": "*",
    "X-Content-Type-Options": "nosniff",
  });
  return new Response(method === "HEAD" ? null : bytes, {
    status: 200,
    headers,
  });
}

function resolvePublicIconAsset(pathname: string): "png" | "ico" | null {
  if (
    pathname === "/icon.png" ||
    pathname === "/logo.png" ||
    pathname === "/apple-touch-icon.png"
  ) {
    return "png";
  }
  if (pathname === "/favicon.ico") {
    return "ico";
  }
  const deviceIconMatch = pathname.match(
    /^\/d\/([^/]+)\/(icon\.png|logo\.png|apple-touch-icon\.png|favicon\.ico)$/,
  );
  if (deviceIconMatch && DEVICE_ID_REGEX.test(deviceIconMatch[1])) {
    return deviceIconMatch[2] === "favicon.ico" ? "ico" : "png";
  }
  return null;
}

function renderLandingHtmlResponse(host: string, headOnly: boolean): Response {
  const safeHost = escapeHtmlAttr(host);
  const ogImage = `https://${safeHost}/icon.png`;
  const html = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>Project Prism MCP Relay</title>
  <link rel="icon" type="image/png" sizes="128x128" href="/icon.png" />
  <link rel="apple-touch-icon" sizes="128x128" href="/apple-touch-icon.png" />
  <link rel="shortcut icon" href="/favicon.ico" />
  <meta property="og:title" content="Project Prism MCP Relay" />
  <meta property="og:description" content="Remote MCP OAuth 2.1 WebSocket Relay for Project Prism Browser." />
  <meta property="og:image" content="${ogImage}" />
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; background:#0f1115; color:#f3f4f6; display:flex; align-items:center; justify-content:center; min-height:100vh; margin:0; }
    .card { background:#181b22; border:1px solid #2b303b; border-radius:16px; padding:28px 32px; max-width:420px; width:90%; text-align:center; box-shadow:0 16px 40px rgba(0,0,0,.45); }
    .logo { width:64px; height:64px; border-radius:14px; display:block; margin:0 auto 16px; }
    h1 { font-size:19px; margin:0 0 8px; }
    p { font-size:14px; line-height:1.55; color:#94a3b8; margin:0; }
    code { background:#262b36; color:#e2e8f0; padding:2px 6px; border-radius:5px; font-size:12px; }
  </style>
</head>
<body>
  <main class="card">
    <img class="logo" src="/icon.png" alt="Project Prism" width="64" height="64" />
    <h1>Project Prism MCP Relay</h1>
    <p>Status: <code>ok</code> &middot; Protocol: <code>mcp-oauth2.1-ws-relay-v1</code></p>
  </main>
</body>
</html>`;
  const bytes = new TextEncoder().encode(html);
  const headers = new Headers({
    "Content-Type": "text/html; charset=utf-8",
    "Content-Length": String(bytes.byteLength),
    "Cache-Control": "public, max-age=300",
    "Access-Control-Allow-Origin": "*",
    "X-Content-Type-Options": "nosniff",
  });
  return new Response(headOnly ? null : bytes, { status: 200, headers });
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    // Public zero-auth edge static icons (never wake sleeping Durable Objects).
    if (request.method === "GET" || request.method === "HEAD") {
      const iconKind = resolvePublicIconAsset(url.pathname);
      if (iconKind === "png") {
        return staticAssetResponse(
          request.method,
          "image/png",
          PRISM_ICON_128_PNG,
        );
      }
      if (iconKind === "ico") {
        return staticAssetResponse(
          request.method,
          "image/x-icon",
          PRISM_FAVICON_ICO,
        );
      }
    }

    if (request.method === "GET" && url.pathname === "/health") {
      return jsonResponse(200, {
        service: "prism-mcp-relay",
        status: "ok",
        protocol: "mcp-oauth2.1-ws-relay-v1",
      });
    }

    if (
      (request.method === "GET" || request.method === "HEAD") &&
      url.pathname === "/"
    ) {
      const accept = (request.headers.get("Accept") ?? "").toLowerCase();
      if (accept.includes("text/html")) {
        return renderLandingHtmlResponse(url.host, request.method === "HEAD");
      }
      if (request.method === "HEAD") {
        return new Response(null, {
          status: 200,
          headers: {
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
            "X-Robots-Tag": "none",
            "Access-Control-Allow-Origin": "*",
          },
        });
      }
      return jsonResponse(200, {
        service: "prism-mcp-relay",
        status: "ok",
        protocol: "mcp-oauth2.1-ws-relay-v1",
      });
    }

    // Handle browser CORS preflight cleanly at the edge without waking sleeping devices.
    if (request.method === "OPTIONS") {
      const reqOrigin = request.headers.get("Origin");
      return new Response(null, {
        status: 204,
        headers: {
          "Access-Control-Allow-Origin": reqOrigin || "*",
          "Access-Control-Allow-Methods": "GET, HEAD, POST, DELETE, OPTIONS",
          "Access-Control-Allow-Headers":
            "Authorization, Content-Type, Accept, Mcp-Session-Id, Mcp-Protocol-Version",
          "Access-Control-Expose-Headers": "WWW-Authenticate, Mcp-Session-Id",
          "Access-Control-Max-Age": "600",
          ...(reqOrigin ? { Vary: "Origin" } : {}),
        },
      });
    }

    const route = resolveRelayRoute(url);
    if (!route) {
      return jsonResponse(404, {
        error: "not_found",
        message: "Unknown Prism MCP Relay route.",
      });
    }

    const stub = env.DEVICE_RELAY.getByName(route.deviceId);

    // Clone headers with internal routing hints stripped of external spoofing.
    const forwardHeaders = new Headers(request.headers);
    forwardHeaders.set("X-Prism-Relay-Kind", route.kind);
    forwardHeaders.set("X-Prism-Relay-Local-Path", route.localPath);

    const forwardedReq = new Request(request.url, {
      method: request.method,
      headers: forwardHeaders,
      body:
        request.method === "GET" || request.method === "HEAD"
          ? undefined
          : request.body,
      redirect: "manual",
    });

    return stub.fetch(forwardedReq);
  },
} satisfies ExportedHandler<Env>;
