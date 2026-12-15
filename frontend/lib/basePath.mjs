// One place for the URL prefix, used by next.config.mjs and by API calls.
//
// Default "": the dashboard is the whole site (https://monitor.example.com/,
// or http://localhost:3006/ in development) and Nginx sends /api/ to the backend.
// NEXT_PUBLIC_BASE_PATH=/server-monitor serves it under a folder instead
// (https://<server-ip>/server-monitor/, used by deploy/setup.sh).
//
// Next.js bakes this in at build time: give the same value to `npm run build`
// and to `npm start`.
const raw = process.env.NEXT_PUBLIC_BASE_PATH ?? "";
export const BASE_PATH = raw.trim().replace(/\/+$/, "");
