// One place for the URL prefix, used by next.config.mjs and by API calls.
//
// Default "/server-monitor": https://<server-ip>/server-monitor/, and Nginx
// sends /server-monitor/api/ to the backend.
// NEXT_PUBLIC_BASE_PATH=/ serves the dashboard at the domain root
// (https://monitor.example.com/), and Nginx sends /api/ to the backend.
//
// Next.js bakes this in at build time: give the same value to `npm run build`
// and to `npm start` (PM2), or the pages and their files will not match.
const raw = process.env.NEXT_PUBLIC_BASE_PATH ?? "/server-monitor";
export const BASE_PATH = raw.trim().replace(/\/+$/, "");
