import { BASE_PATH } from "./basePath.mjs";

// Production: /server-monitor, and Nginx sends /server-monitor/api/* to the backend.
// Development: set NEXT_PUBLIC_API_BASE=http://<server-ip>:8010 in .env.local.
export const API = process.env.NEXT_PUBLIC_API_BASE || BASE_PATH;

// "in 3 days", "in 25 min": for the early warning lines.
export function eta(seconds) {
  if (seconds == null) return null;
  if (seconds <= 0) return "now";
  if (seconds < 3600) return `in ${Math.max(1, Math.round(seconds / 60))} min`;
  if (seconds < 2 * 86400) return `in ${Math.round(seconds / 3600)} h`;
  return `in ${Math.round(seconds / 86400)} days`;
}

export function dateTime(ts) {
  return new Date(ts * 1000).toLocaleString([], {
    day: "2-digit",
    month: "short",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  });
}

export function bytes(n, digits = 1) {
  if (!n) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  const i = Math.min(Math.floor(Math.log(n) / Math.log(1024)), units.length - 1);
  return `${(n / 1024 ** i).toFixed(i === 0 ? 0 : digits)} ${units[i]}`;
}

export function duration(seconds) {
  if (!seconds) return "-";
  const d = Math.floor(seconds / 86400);
  const h = Math.floor((seconds % 86400) / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  if (d) return `${d}d ${h}h`;
  if (h) return `${h}h ${m}m`;
  return `${m}m`;
}

export function clock(ts, withSeconds = true) {
  return new Date(ts * 1000).toLocaleTimeString([], {
    hour: "2-digit",
    minute: "2-digit",
    second: withSeconds ? "2-digit" : undefined,
    hour12: false,
  });
}

// Which colour a usage percentage deserves.
export function severity(percent) {
  if (percent >= 90) return "danger";
  if (percent >= 75) return "warn";
  return "normal";
}
