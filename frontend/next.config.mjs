import { BASE_PATH } from "./lib/basePath.mjs";

// Same value as PHASE_DEVELOPMENT_SERVER in next/constants: `npm run dev`.
const DEV_SERVER = "phase-development-server";

// Where the backend runs. Only used by `npm run dev`; on a server Nginx does this.
const DEV_API = (process.env.DEV_API_PROXY || "http://127.0.0.1:8010").replace(/\/+$/, "");

/** @type {(phase: string) => import('next').NextConfig} */
export default function config(phase) {
  return {
    // "" (site root) by default. See lib/basePath.mjs.
    basePath: BASE_PATH,
    // Development: pass /api/* to the backend, so the page and the API share one
    // origin and the login cookie works, like behind Nginx. Off in production.
    async rewrites() {
      if (phase !== DEV_SERVER) return [];
      return [{ source: "/api/:path*", destination: `${DEV_API}/api/:path*` }];
    },
    // The dashboard is a private tool: keep it out of search engines.
    async headers() {
      return [{ source: "/:path*", headers: [{ key: "X-Robots-Tag", value: "noindex, nofollow" }] }];
    },
  };
}
