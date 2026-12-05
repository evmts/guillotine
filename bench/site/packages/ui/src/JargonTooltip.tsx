import React from "react";

export function JargonTooltip({ term, definition }: { term: string; definition: string }) {
  return (
    <span className="ui-jargon" tabIndex={0} title={definition} data-tip={definition}>
      {term}
    </span>
  );
}
