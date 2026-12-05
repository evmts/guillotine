import React, { useEffect, useState } from "react";
import { DataTable, type DataColumn } from "./DataTable";

export interface ChangelogRow {
  name: string;
  before: string;
  now: string;
  delta: string;
}

export interface ChangelogEntry {
  id: string;
  date: string;
  title: string;
  banner_summary?: string;
  summary?: string;
  rows?: ChangelogRow[];
}

const COLUMNS: DataColumn<ChangelogRow>[] = [
  { key: "name", header: "Item", render: (r) => <strong>{r.name}</strong> },
  { key: "before", header: "Before", align: "right", render: (r) => r.before },
  { key: "now", header: "Now", align: "right", render: (r) => <span className="ui-win">{r.now}</span> },
  { key: "delta", header: "Delta / Note", render: (r) => r.delta },
];

export function useChangelogNotifications(storageKey: string, latestId?: string) {
  const [seenId, setSeenId] = useState<string | null>(null);
  const [ready, setReady] = useState(false);

  useEffect(() => {
    try {
      setSeenId(localStorage.getItem(storageKey));
    } catch {
      setSeenId(null);
    }
    setReady(true);
  }, [storageKey]);

  const hasUnread = Boolean(ready && latestId && seenId !== latestId);
  const isReturningVisitor = Boolean(ready && seenId && latestId && seenId !== latestId);

  const markSeen = () => {
    if (!latestId) return;
    try {
      localStorage.setItem(storageKey, latestId);
    } catch {}
    setSeenId(latestId);
  };

  return { hasUnread, isReturningVisitor, markSeen };
}

export function ChangelogDrawer({
  id = "changes",
  storageKey,
  entries,
}: {
  id?: string;
  storageKey: string;
  entries: ChangelogEntry[];
}) {
  const latest = entries[0];
  const { hasUnread, isReturningVisitor, markSeen } = useChangelogNotifications(storageKey, latest?.id);
  const [open, setOpen] = useState(false);

  useEffect(() => {
    if (isReturningVisitor) setOpen(true);
  }, [isReturningVisitor]);

  if (!latest) return null;

  return (
    <>
      {hasUnread && (
        <div className="ui-whats-new-banner" role="status" aria-live="polite">
          <div>
            <span className="ui-pill">{isReturningVisitor ? "Updated Since Last Visit" : "What's New"}</span>{" "}
            <span>{latest.banner_summary ?? latest.title}</span>
          </div>
          <div className="ui-whats-new-actions">
            <a href={`#${id}`} onClick={() => { setOpen(true); markSeen(); }}>View Changes &darr;</a>
            <button type="button" onClick={markSeen} aria-label="Dismiss notification">Dismiss &times;</button>
          </div>
        </div>
      )}
      <details
        id={id}
        className="ui-accordion"
        open={open}
        onToggle={(e) => {
          const isOpen = (e.currentTarget as HTMLDetailsElement).open;
          setOpen(isOpen);
          if (isOpen) markSeen();
        }}
      >
        <summary className="ui-accordion-summary">
          <span>What Changed Since Last Update</span>
          <span>{latest.date}</span>
        </summary>
        <div className="ui-accordion-body">
          {entries.map((entry) => (
            <div key={entry.id} className="ui-changelog-entry">
              <div className="ui-changelog-head">
                <strong>{entry.title}</strong>
                <span>{entry.date}</span>
              </div>
              {entry.summary && <p className="ui-panel-sub">{entry.summary}</p>}
              {entry.rows && entry.rows.length > 0 && (
                <DataTable columns={COLUMNS} rows={entry.rows} rowKey={(r) => r.name} />
              )}
            </div>
          ))}
        </div>
      </details>
    </>
  );
}
