import React from "react";

export function SectionShell({
  id,
  number,
  kicker,
  title,
  badges,
  lead,
  children,
}: {
  id: string;
  number: string;
  kicker: string;
  title: string;
  badges?: string[];
  lead?: string;
  children: React.ReactNode;
}) {
  return (
    <section id={id} className="ui-chapter">
      <header className="ui-chapter-header">
        <div className="ui-chapter-kicker">
          <span className="ui-chapter-num">{number}</span>
          <span>{kicker}</span>
        </div>
        <h2>{title}</h2>
        {badges && badges.length > 0 && (
          <div className="ui-badge-row">
            {badges.map((b) => (
              <span key={b} className="ui-pill">{b}</span>
            ))}
          </div>
        )}
        {lead && <p className="ui-chapter-lead">{lead}</p>}
      </header>
      {children}
    </section>
  );
}

export function Panel({
  title,
  subtitle,
  badge,
  children,
}: {
  title: React.ReactNode;
  subtitle?: string;
  badge?: React.ReactNode;
  children: React.ReactNode;
}) {
  return (
    <div className="ui-panel">
      <div className="ui-panel-head">
        <div>
          <h3>{title}</h3>
          {subtitle && <p className="ui-panel-sub">{subtitle}</p>}
        </div>
        {badge && <div className="ui-panel-badges">{badge}</div>}
      </div>
      {children}
    </div>
  );
}
