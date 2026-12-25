import React from "react";

export interface DataColumn<T> {
  key: string;
  header: string;
  align?: "left" | "right";
  tooltip?: string;
  render: (row: T, index: number) => React.ReactNode;
}

export interface DataTableProps<T> {
  columns: DataColumn<T>[];
  rows: T[];
  rowKey: (row: T) => string;
  rowHighlight?: (row: T, index: number) => boolean;
  stickyFirstCol?: boolean;
  maxHeight?: number;
}

export function DataTable<T>({
  columns,
  rows,
  rowKey,
  rowHighlight,
  stickyFirstCol,
  maxHeight,
}: DataTableProps<T>) {
  return (
    <div className="ui-table-wrap" tabIndex={0} style={maxHeight ? { maxHeight, overflow: "auto" } : undefined}>
      <table className={stickyFirstCol ? "ui-table ui-table-sticky" : "ui-table"}>
        <thead>
          <tr>
            {columns.map((col) => (
              <th
                key={col.key}
                className={col.align === "right" ? "ui-num" : undefined}
                title={col.tooltip}
                data-tip={col.tooltip}
              >
                {col.header}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>
          {rows.map((row, idx) => (
            <tr key={rowKey(row)} className={rowHighlight?.(row, idx) ? "ui-row-highlight" : undefined}>
              {columns.map((col) => (
                <td key={col.key} className={col.align === "right" ? "ui-num" : undefined}>
                  {col.render(row, idx)}
                </td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
