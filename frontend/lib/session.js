"use client";
import { API } from "./format";

// Fired when the backend says the login is gone (expired, password changed).
// The page listens for it and shows the login form again.
export const LOGGED_OUT = "sm:logged-out";

// Every POST carries this header; the backend refuses POSTs without it, which
// stops other sites from sending forms with the user's cookie.
export const POST_HEADERS = { "Content-Type": "application/json", "X-Requested-With": "server-monitor" };

export function signalLoggedOut() {
  window.dispatchEvent(new Event(LOGGED_OUT));
}

/** The current session, or null when not logged in. Throws when the backend is unreachable. */
export async function getSession() {
  const r = await fetch(`${API}/api/session`, { cache: "no-store" });
  if (r.status === 401) return null;
  if (!r.ok) throw new Error(`Server said ${r.status}`);
  return r.json();
}

/** After a failed request: if the reason is a lost login, tell the page. */
export async function checkStillLoggedIn() {
  try {
    if ((await getSession()) === null) signalLoggedOut();
  } catch {
    /* backend down: the connection status already shows it */
  }
}

export async function login(username, password) {
  const r = await fetch(`${API}/api/login`, {
    method: "POST",
    headers: POST_HEADERS,
    body: JSON.stringify({ username, password }),
  });
  const body = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(body.detail || `Server said ${r.status}`);
  return body;
}

export async function logout() {
  await fetch(`${API}/api/logout`, { method: "POST", headers: POST_HEADERS }).catch(() => {});
}
