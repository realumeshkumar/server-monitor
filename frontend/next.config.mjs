import { BASE_PATH } from "./lib/basePath.mjs";

/** @type {import('next').NextConfig} */
const nextConfig = {
  // Served at https://<server-ip>/server-monitor/ and, later, at the same path on a domain.
  basePath: BASE_PATH,
  // The dashboard is a private tool: keep it out of search engines.
  async headers() {
    return [{ source: "/:path*", headers: [{ key: "X-Robots-Tag", value: "noindex, nofollow" }] }];
  },
};
export default nextConfig;
