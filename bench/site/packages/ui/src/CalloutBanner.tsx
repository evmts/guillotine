import React from "react";

export function CalloutBanner({
  tone = "emerald",
  title,
  children,
}: {
  tone?: "emerald" | "orange" | "neutral";
  title: string;
  children: React.ReactNode;
}) {
  return (
    <div className="ui-callout-banner" data-tone={tone}>
      <strong>{title}:</strong> {children}
    </div>
  );
}
