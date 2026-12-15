"use client";
import { useCallback, useEffect, useRef, useState } from "react";
import { API, bytes, dateTime } from "../lib/format";
import { POST_HEADERS, signalLoggedOut } from "../lib/session";
import { Card } from "./Tile";

const BUTTON = "rounded-lg border border-border px-3 py-1.5 text-xs font-medium hover:bg-surface-2 disabled:opacity-50";
const TYPE_TONE = { weekly: "text-cpu", daily: "text-muted", manual: "text-mem" };

/** Full-server backups: start one, follow it, download finished ones. */
export default function Backups() {
  const [data, setData] = useState(null);
  const [error, setError] = useState("");
  const [showLog, setShowLog] = useState(false);
  const [email, setEmail] = useState("");
  const dialog = useRef(null);

  // Prefill with the admin's email each time it opens.
  function openDialog() {
    setEmail(data?.default_email ?? "");
    dialog.current?.showModal();
  }

  const load = useCallback(async () => {
    try {
      const r = await fetch(`${API}/api/backups`, { cache: "no-store" });
      if (r.status === 401) return signalLoggedOut();
      if (!r.ok) throw new Error(`Server said ${r.status}`);
      setData(await r.json());
      setError("");
    } catch (e) {
      setError(`Could not load backups: ${e.message}`);
    }
  }, []);

  const running = !!data?.job?.running;

  // Poll fast while a backup runs, slowly otherwise.
  useEffect(() => {
    load();
    const id = setInterval(load, running ? 2000 : 30000);
    return () => clearInterval(id);
  }, [load, running]);

  const job = data?.job;
  const right = (
    <button className={BUTTON} disabled={!data?.configured || running} onClick={openDialog}>
      {running ? "Backup running" : "Create backup"}
    </button>
  );

  return (
    <Card title="Backups" right={right}>
      <div className="space-y-3 px-4 py-3 text-sm">
        {error && <p className="text-danger">{error}</p>}
        {data && !data.configured && (
          <p className="text-muted">
            Backups are not set up on this server yet. Run <code>sudo ./deploy/setup.sh</code>.
          </p>
        )}

        {job && (job.running || job.finished) && <JobStatus job={job} showLog={showLog} setShowLog={setShowLog} />}

        <ArchiveTable archives={data?.archives ?? []} />
      </div>

      <CreateDialog dialogRef={dialog} data={data} email={email} setEmail={setEmail} onStarted={load} />
    </Card>
  );
}

function JobStatus({ job, showLog, setShowLog }) {
  const source = job.source === "dashboard" ? "Manual" : job.source === "weekly" ? "Weekly" : "Daily";
  let headline;
  if (job.running) headline = `${source} backup: step ${job.step || 1} of ${job.total || 7}, ${job.label || "starting"}`;
  else if (job.ok) headline = `Last backup finished${job.email ? `, mail sent to ${job.email}` : ""}`;
  else headline = `Last backup failed: ${job.error ?? "unknown error"}`;

  return (
    <div className="rounded-lg bg-surface-2 p-3">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <p className={`font-medium ${job.running ? "" : job.ok ? "text-ok" : "text-danger"}`} role="status">
          {headline}
        </p>
        <button className="text-xs text-muted underline" onClick={() => setShowLog((v) => !v)}>
          {showLog ? "Hide details" : "Details"}
        </button>
      </div>
      {job.running && (
        <div
          className="mt-2 h-1.5 overflow-hidden rounded-full bg-surface"
          role="progressbar"
          aria-label="Backup progress"
          aria-valuenow={Math.round(job.percent ?? 0)}
          aria-valuemin={0}
          aria-valuemax={100}
        >
          <div className="h-full rounded-full bg-cpu transition-[width] duration-700" style={{ width: `${job.percent ?? 2}%` }} />
        </div>
      )}
      {job.warnings?.length > 0 && (
        <ul className="mt-2 list-disc pl-5 text-xs text-warn">
          {job.warnings.map((w) => (
            <li key={w}>{w}</li>
          ))}
        </ul>
      )}
      {showLog && (
        <pre className="mt-2 max-h-56 overflow-auto whitespace-pre-wrap text-xs text-muted">{job.log.join("\n")}</pre>
      )}
    </div>
  );
}

function ArchiveTable({ archives }) {
  if (!archives.length) return <p className="text-muted">No backups yet.</p>;
  return (
    <div className="overflow-x-auto">
      <table className="w-full text-left text-sm">
        <thead className="text-xs text-muted">
          <tr>
            <th className="py-1.5 font-medium">Created</th>
            <th className="py-1.5 font-medium">Type</th>
            <th className="py-1.5 text-right font-medium">Size</th>
            <th className="py-1.5 text-right font-medium">
              <span className="sr-only">Download</span>
            </th>
          </tr>
        </thead>
        <tbody className="divide-y divide-border">
          {archives.map((a) => (
            <tr key={a.name}>
              <td className="tabular py-2" title={a.name}>
                {dateTime(a.created)}
              </td>
              <td className={`py-2 capitalize ${TYPE_TONE[a.type] ?? ""}`}>{a.type}</td>
              <td className="tabular py-2 text-right">{bytes(a.size)}</td>
              <td className="py-2 text-right">
                <a
                  className="text-xs font-medium underline"
                  href={`${API}/api/backups/${encodeURIComponent(a.name)}`}
                  download
                  title={a.sha256 ? `SHA-256 ${a.sha256}` : a.name}
                >
                  Download
                </a>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <p className="mt-2 text-xs text-muted">
        Keep a copy off this server: a backup that only lives here is lost if the server is.
      </p>
    </div>
  );
}

function CreateDialog({ dialogRef, data, email, setEmail, onStarted }) {
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");

  function close() {
    setMessage("");
    dialogRef.current?.close();
  }

  async function submit(e) {
    e.preventDefault();
    setBusy(true);
    setMessage("");
    try {
      const r = await fetch(`${API}/api/backups`, {
        method: "POST",
        headers: POST_HEADERS,
        body: JSON.stringify({ email }),
      });
      const body = await r.json().catch(() => ({}));
      if (!r.ok) throw new Error(body.detail || `Server said ${r.status}`);
      close();
      onStarted();
    } catch (err) {
      setMessage(err.message);
    } finally {
      setBusy(false);
    }
  }

  const domains = data?.allowed_domains ?? [];
  return (
    <dialog
      ref={dialogRef}
      className="m-auto w-[min(28rem,calc(100%-2rem))] rounded-xl border border-border bg-surface p-0 text-fg backdrop:bg-black/40"
    >
      <form onSubmit={submit} className="space-y-4 p-5">
        <h2 className="text-base font-semibold">Create a full backup</h2>
        <p className="text-sm text-muted">
          Databases, website files, server settings and the package list go into one file. It runs in the
          background; you can close this page.
        </p>
        <label className="block text-sm">
          <span className="font-medium">Email me when it is ready</span>
          <input
            type="email"
            value={email}
            onChange={(e) => setEmail(e.target.value)}
            placeholder={domains.length ? `name@${domains[0]}` : "name@example.com"}
            className="mt-1 w-full rounded-lg border border-border bg-surface px-3 py-2"
          />
          <span className="mt-1 block text-xs text-muted">
            {data?.email_enabled ? "" : "Email is not set up, so only other channels will be notified. "}
            {domains.length ? `Allowed: ${domains.map((d) => `@${d}`).join(", ")}` : ""}
          </span>
        </label>
        {message && (
          <p className="text-sm text-danger" role="alert">
            {message}
          </p>
        )}
        <div className="flex justify-end gap-2">
          <button type="button" className={BUTTON} onClick={close}>
            Cancel
          </button>
          <button type="submit" className={`${BUTTON} bg-fg text-surface hover:bg-fg/90`} disabled={busy}>
            {busy ? "Starting..." : "Start backup"}
          </button>
        </div>
      </form>
    </dialog>
  );
}
