import React from "react";

export interface RankingRow {
  rank: string;
  label: string;
  valueLabel: string;
  pct: number;
  color: string;
  highlight?: boolean;
  tooltip?: string;
}

export interface RankingCardProps {
  title: string;
  href?: string;
  pill?: string;
  tooltip?: string;
  compact?: boolean;
  rows: RankingRow[];
}

export function RankingCard({ title, href, pill, tooltip, compact, rows }: RankingCardProps) {
  return (
    <div className="ui-rk-card" tabIndex={0} title={tooltip} data-tip={tooltip}>
      <div className="ui-rk-head">
        {href ? (
          <a href={href} className="ui-rk-title">{title}</a>
        ) : (
          <span className="ui-rk-title">{title}</span>
        )}
        {pill && <span className="ui-rk-pill">{pill}</span>}
      </div>
      <div className={compact ? "ui-rk-rows ui-rk-rows-compact" : "ui-rk-rows"}>
        {rows.map((r) => (
          <div key={`${r.rank}-${r.label}`} className={r.highlight ? "ui-rk-row ui-rk-top" : "ui-rk-row"} title={r.tooltip} data-tip={r.tooltip}>
            <span className="ui-rk-num">{r.rank}</span>
            <span className="ui-rk-eng">{r.label}</span>
            <div className="ui-hbar-track">
              <div className="ui-hbar-fill" style={{ width: `${Math.max(2, Math.min(100, r.pct))}%`, background: r.color }} />
            </div>
            <span className="ui-rk-val">{r.valueLabel}</span>
          </div>
        ))}
      </div>
    </div>
  );
}
