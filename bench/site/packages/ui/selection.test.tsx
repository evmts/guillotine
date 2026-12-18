import { expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { PillFilter, SegmentedControl } from "./src";

// Exercise every selected index, plus a missing selection, in each generated group.
// With distinct values, exactly the matching button is pressed and visually active.
for (const [name, Control] of Object.entries({ PillFilter, SegmentedControl })) {
  test(name + " keeps the visual and accessible selection in sync", () => {
    let seed = 0x73bdf51;
    for (let size = 0; size <= 16; size++) {
      const options = Array.from({ length: size }, (_, i) => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return { value: i + ":" + seed, label: "Sample " + i };
      });
      for (let selected = -1; selected < size; selected++) {
        const markup = renderToStaticMarkup(
          <Control label="Statistic" options={options} value={options[selected]?.value ?? ""} onChange={() => {}} />,
        );
        const buttons = markup.match(/<button [^>]+>/g) ?? [];
        expect(buttons).toHaveLength(size);
        buttons.forEach((tag, i) => {
          expect(tag).toContain('aria-pressed="' + (i === selected) + '"');
          expect(/class="[^"]*\bactive\b/.test(tag)).toBe(i === selected);
        });
      }
    }
  });
}
