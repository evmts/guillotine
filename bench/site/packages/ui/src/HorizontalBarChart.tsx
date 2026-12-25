import React from "react";

export type TagTone = "default" | "gold" | "orange" | "purple" | "teal" | "emerald";

export interface BarRow {
  id: string;
  rank: number;
  label: string;
  primaryValue: string;
  secondaryValue?: string;
  pct: number;
  color: string;
  tag?: { text: string; tone?: TagTone; tooltip?: string };
  tooltip?: string;
  highlight?: boolean;
}

export function HorizontalBarChart({
  rows,
  baselinePct,
  emptyText = "No matching entries.",
}: {
  rows: BarRow[];
  baselinePct?: number;
  emptyText?: string;
}) {
  if (!rows.length) return <div className="ui-empty">{emptyText}</div>;
  return (
    <div className="ui-hbar-chart">
      {rows.map((r) => (
        <div key={r.id} className={r.highlight ? "ui-hbar-row ui-row-highlight" : "ui-hbar-row"} title={r.tooltip} data-tip={r.tooltip}>
          <div className="ui-hbar-label">
            <span className="ui-hbar-rank">#{r.rank}</span>
            <span className="ui-eng-dot" style={{ background: r.color }} />
            <span className="ui-hbar-label-text">{r.label}</span>
          </div>
          <div className="ui-hbar-track">
            <div className="ui-hbar-fill" style={{ width: `${Math.max(2, Math.min(100, r.pct))}%`, background: r.color }} />
            {baselinePct != null && <div className="ui-hbar-baseline" style={{ left: `${baselinePct}%` }} />}
          </div>
          <div className="ui-hbar-val">
            <span className={r.highlight ? "ui-win" : undefined}>
              {r.primaryValue}
              {r.tag && (
                <span className="ui-tag" data-tone={r.tag.tone ?? "default"} title={r.tag.tooltip} data-tip={r.tag.tooltip}>
                  {r.tag.text}
                </span>
              )}
            </span>
            {r.secondaryValue && <span className="ui-hbar-sub">{r.secondaryValue}</span>}
          </div>
        </div>
      ))}
    </div>
  );
}
