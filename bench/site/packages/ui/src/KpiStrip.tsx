import React from "react";

export interface KpiItem {
  label: string;
  value: string;
  sub?: string;
  tone?: "default" | "gold" | "orange" | "emerald";
  tooltip?: string;
}

export function KpiStrip({ items }: { items: KpiItem[] }) {
  return (
    <div className="ui-kpi-strip">
      {items.map((item) => (
        <div key={item.label} className="ui-kpi-tile" title={item.tooltip} data-tip={item.tooltip}>
          <div className="ui-kpi-label">
            {item.tooltip ? <span className="ui-jargon">{item.label}</span> : item.label}
          </div>
          <div className="ui-kpi-val" data-tone={item.tone ?? "default"}>
            {item.value}
          </div>
          {item.sub && <div className="ui-kpi-sub">{item.sub}</div>}
        </div>
      ))}
    </div>
  );
}
