import { expect, test } from "bun:test";
import React from "react";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { DataTable, HorizontalBarChart } from "./src";

const SRC = join(import.meta.dir, "src");

test("tokens.css styles every ui-* class the components render", () => {
  const css = readFileSync(join(SRC, "tokens.css"), "utf8");
  const styled = new Set(css.match(/\.ui-[\w-]+/g)?.map((name) => name.slice(1)));
  // The label text span and the panel badge slot carry no styles of their own.
  const unstyled = new Set(["ui-hbar-label-text", "ui-panel-badges"]);
  const missing = new Set<string>();
  for (const file of readdirSync(SRC).filter((name) => name.endsWith(".tsx"))) {
    for (const name of readFileSync(join(SRC, file), "utf8").match(/\bui-[\w-]+/g) ?? []) {
      if (!styled.has(name) && !unstyled.has(name)) missing.add(name);
    }
  }
  expect([...missing]).toEqual([]);
});

test("the table scroll container is reachable from the keyboard", () => {
  const markup = renderToStaticMarkup(
    <DataTable columns={[{ key: "a", header: "A", render: (r: string) => r }]} rows={["x"]} rowKey={(r) => r} maxHeight={100} />,
  );
  expect(markup).toMatch(/class="ui-table-wrap" tabindex="0"/);
});

test("only the highlighted bar row is marked", () => {
  const row = { rank: 1, label: "Sample", primaryValue: "1", pct: 50, color: "#fff" };
  const markup = renderToStaticMarkup(<HorizontalBarChart rows={[{ ...row, id: "a", highlight: true }, { ...row, id: "b" }]} />);
  expect(markup.match(/ui-row-highlight/g)).toHaveLength(1);
});
