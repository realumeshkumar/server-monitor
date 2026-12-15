import { BASE_PATH } from "./lib/basePath.mjs";

/** @type {import('next').NextConfig} */
const nextConfig = {
  // "/server-monitor" by default, "" (domain root) with NEXT_PUBLIC_BASE_PATH=/. See lib/basePath.mjs.
  basePath: BASE_PATH,
  // The dashboard is a private tool: keep it out of search engines.
  async headers() {
    return [{ source: "/:path*", headers: [{ key: "X-Robots-Tag", value: "noindex, nofollow" }] }];
  },
};
export default nextConfig;
