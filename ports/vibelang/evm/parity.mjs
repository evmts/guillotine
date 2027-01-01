// Checks parity.json against the baseline checkout and prints its coverage.
// usage: node parity.mjs [--files] [baseline root]
// Every Zig file git tracks must be a module of the manifest or in one of its groups,
// the modules' checksums must be the baseline's, and the files and functions the
// manifest names must be in the port. --files lists each Zig file with its status.
import { execFileSync } from "node:child_process"
import { createHash } from "node:crypto"
import { existsSync, readFileSync, readdirSync } from "node:fs"
import { dirname, join } from "node:path"
import { fileURLToPath } from "node:url"

const here = dirname(fileURLToPath(import.meta.url))
const listFiles = process.argv[2] === "--files"
const root = process.argv[listFiles ? 3 : 2] ?? join(here, "../../..")
const { modules, groups, statuses } = JSON.parse(readFileSync(join(here, "parity.json"), "utf8"))
const wrong = []
const count = {}
// The source archive distributed to build hosts has no VCS metadata. Enumerate
// its source tree explicitly in this case, excluding generated build trees.
function archiveFiles(dir = "") {
  return readdirSync(join(root, dir), { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    if (entry.isFile()) return path.endsWith(".zig") ? [path] : []
    if (!entry.isDirectory() || ["ports", "node_modules", ".zig-cache", "zig-out", "target", ".jj"].includes(entry.name)) return []
    return archiveFiles(path)
  })
}
const files = (existsSync(join(root, ".git"))
  ? execFileSync("git", ["-C", root, "ls-files", "-z", "*.zig"], { maxBuffer: 1 << 26 }).toString().split("\0")
  : archiveFiles())
  .filter((f) => f !== "" && !f.startsWith("ports/"))
for (const file of files) {
  const status = modules[file]?.status ?? groups.find((g) => file.startsWith(g.prefix))?.status
  if (status === undefined) { wrong.push(`${file} is not in the manifest`); continue }
  const text = readFileSync(join(root, file))
  const sum = createHash("sha256").update(text).digest("hex")
  const lines = text.reduce((n, b) => n + (b === 10), 0)
  if (listFiles) console.log(`${status}\t${lines}\t${sum}\t${file}`)
  if (modules[file] !== undefined && modules[file].sha256 !== sum) wrong.push(`${file} changed`)
  const area = file.startsWith("src/") || file.startsWith("lib/") ? "engine" : "other"
  const c = ((count[area] ??= {})[status] ??= { files: 0, lines: 0 })
  c.files++
  c.lines += lines
}
for (const [name, m] of Object.entries(modules)) {
  if (!files.includes(name)) wrong.push(`${name} is not in the baseline`)
  if (statuses[m.status] === undefined) wrong.push(`${name}: unknown status ${m.status}`)
  if (m.status === "partial" && !m.gaps) wrong.push(`${name}: partial, but without gaps`)
  const text = m.implementation.map((f) => {
    if (existsSync(join(here, f))) return readFileSync(join(here, f), "utf8")
    wrong.push(`${name}: no file ${f}`)
    return ""
  }).join("\n")
  for (const api of m.api) if (!new RegExp(`(function|const|let) ${api}\\b`).test(text)) wrong.push(`${name}: ${api} is not in ${m.implementation.join(", ")}`)
}
if (!listFiles) {
  for (const [area, by] of Object.entries(count)) {
    console.log(area === "engine" ? "src/ and lib/" : "everything else")
    for (const [status, c] of Object.entries(by)) console.log(`  ${status.padEnd(18)}${String(c.files).padStart(6)} files${String(c.lines).padStart(8)} lines`)
  }
}
for (const w of wrong) console.log("WRONG " + w)
process.exitCode = wrong.length > 0 ? 1 : 0
