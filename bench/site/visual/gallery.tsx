/** Every @bench/ui component with neutral sample data, for local rendering only. */
import React, { useState } from "react";
import { createRoot } from "react-dom/client";
import {
  CalloutBanner, ChangelogDrawer, DataTable, HorizontalBarChart, JargonTooltip, KpiStrip, Panel, PillFilter, RankingCard, SectionShell,
  SegmentedControl,
} from "../packages/ui/src";

const TONES = ["default", "gold", "orange", "emerald"] as const;
const COLORS = ["#f97316", "#a855f7", "#38bdf8", "#14b8a6"];
const LABELS = ["Sample alpha", "Sample beta with a much longer descriptive label", "Sample_gamma_unbroken_identifier_0123456789", "Sample delta"];
const OPTIONS = ["First", "Second", "A longer third option", "Fourth"].map((label) => ({ value: label, label }));
const bars = LABELS.map((label, i) => ({
  id: label, label, rank: i + 1, pct: 100 - i * 22, color: COLORS[i], highlight: i === 0, tooltip: `Tooltip for ${label}`,
  primaryValue: `${111 * (4 - i)} units`, secondaryValue: "1.11x sample", tag: i < 2 ? { text: "TAG", tone: i ? "purple" as const : "gold" as const } : undefined,
}));
const ranks = bars.map((b) => ({ rank: String(b.rank), label: b.label, valueLabel: b.primaryValue, pct: b.pct, color: b.color, highlight: b.highlight }));
const release = {
  id: "sample-2", date: "2000-01-02", title: "Sample release title", banner_summary: "Sample banner summary long enough to wrap on a narrow phone screen.",
  summary: "Sample release summary.", rows: LABELS.map((name) => ({ name, before: "111 units", now: "222 units", delta: "Sample note" })),
};

function Gallery() {
  const [option, setOption] = useState("First");
  return (
    <main>
      <ChangelogDrawer storageKey="gallery_seen" entries={[release]} />
      <SectionShell id="sample" number="01" kicker="Sample kicker" title="Sample section title" badges={["Sample badge", "Another sample badge"]} lead="Sample lead copy that is long enough to wrap onto more than one line at every tested width, so that measure and rhythm are visible.">
        <KpiStrip items={TONES.map((tone) => ({ label: `Tone ${tone}`, value: "111.1 units", sub: "sample subtitle", tone, tooltip: tone === "gold" ? "Sample tooltip" : undefined }))} />
        <Panel title="Controls" subtitle="Sample subtitle" badge={<span className="ui-pill">Badge</span>}>
          <SegmentedControl label="Segmented" options={OPTIONS} value={option} onChange={setOption} />
          <PillFilter label="Pills" options={OPTIONS} value={option} onChange={setOption} />
        </Panel>
        <Panel title="Chart" subtitle="Sample subtitle"><HorizontalBarChart rows={bars} baselinePct={50} /></Panel>
        <Panel title="Empty chart"><HorizontalBarChart rows={[]} /></Panel>
        <div className="gallery-grid">
          <RankingCard title="Linked card" href="#sample" pill="Pill" tooltip="Sample tooltip" rows={ranks} />
          <RankingCard title="Compact card" compact rows={ranks} />
        </div>
        <Panel title="Table">
          <DataTable
            stickyFirstCol maxHeight={190} rows={[...bars, ...bars.map((b) => ({ ...b, id: `${b.id} (2)` }))]} rowKey={(r) => r.id} rowHighlight={(_, i) => i === 1}
            columns={[
              { key: "name", header: "Name", render: (r) => r.id },
              ...["One", "Two", "Three", "Four", "Five"].map((h) => ({ key: h, header: `Column ${h}`, align: "right" as const, render: () => "111.1" })),
            ]}
          />
        </Panel>
        {(["orange", "emerald"] as const).map((tone) => <CalloutBanner key={tone} tone={tone} title={`Callout ${tone}`}>Sample body with <JargonTooltip term="a term" definition="Sample definition" />.</CalloutBanner>)}
        <CalloutBanner tone="neutral" title="Callout neutral">Sample body.</CalloutBanner>
      </SectionShell>
    </main>
  );
}

createRoot(document.getElementById("root")!).render(<Gallery />);
