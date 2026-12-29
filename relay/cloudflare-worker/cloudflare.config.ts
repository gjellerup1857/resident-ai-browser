import { bindings, defineConfig, exports } from "cf/config";
import * as entrypoint from "./src/index.ts" with { type: "cf-worker" };

export default defineConfig({
  worker: {
    name: "prism-mcp-relay",
    compatibilityDate: "2026-12-29",
    entrypoint,
    workersDev: true,
    observability: {
      enabled: true,
      redactQueryString: true,
      logs: {
        enabled: true,
        headSamplingRate: 1,
        invocationLogs: true,
      },
      traces: {
        enabled: true,
        headSamplingRate: 0.25,
      },
    },
    env: {
      DEVICE_RELAY: bindings.durableObject({
        worker: "prism-mcp-relay",
        exportName: "DeviceRelayDO",
      }),
    },
    exports: {
      DeviceRelayDO: exports.durableObject({
        storage: "sqlite",
      }),
    },
  },
});
