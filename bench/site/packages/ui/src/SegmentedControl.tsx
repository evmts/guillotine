import React from "react";

export interface ControlOption {
  value: string;
  label: string;
  tooltip?: string;
}

export function SegmentedControl({
  label,
  options,
  value,
  onChange,
}: {
  label: string;
  options: ControlOption[];
  value: string;
  onChange: (value: string) => void;
}) {
  return (
    <div className="ui-control-group">
      <span className="ui-control-label">{label}</span>
      <div className="ui-seg-control" role="group" aria-label={label}>
        {options.map((opt) => (
          <button
            key={opt.value}
            type="button"
            className={opt.value === value ? "ui-seg-btn active" : "ui-seg-btn"}
            aria-pressed={opt.value === value}
            title={opt.tooltip}
            data-tip={opt.tooltip}
            onClick={() => onChange(opt.value)}
          >
            {opt.label}
          </button>
        ))}
      </div>
    </div>
  );
}

export function PillFilter({
  label,
  options,
  value,
  onChange,
}: {
  label?: string;
  options: ControlOption[];
  value: string;
  onChange: (value: string) => void;
}) {
  return (
    <div className="ui-control-group">
      {label && <span className="ui-control-label">{label}</span>}
      <div className="ui-pill-filter" role="group" aria-label={label ?? "Filter"}>
        {options.map((opt) => (
          <button
            key={opt.value}
            type="button"
            className={opt.value === value ? "ui-filter-pill active" : "ui-filter-pill"}
            aria-pressed={opt.value === value}
            title={opt.tooltip}
            data-tip={opt.tooltip}
            onClick={() => onChange(opt.value)}
          >
            {opt.label}
          </button>
        ))}
      </div>
    </div>
  );
}
