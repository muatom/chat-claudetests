---
name: csv-analysis
description: Analyse CSV and TSV files with run_javascript — summarise columns, filter rows, join files, compute statistics. Use whenever the user asks a question about tabular data in the workspace.
---

# Analysing tabular data

Do the work in **one `run_javascript` call**. Reading a CSV row by row through
`read_file` and reasoning about it in prose is slow, expensive, and gets
arithmetic wrong; JavaScript gets it right and costs one tool call.

## Shape of a run

```javascript
const raw = readFile("data/sales.csv");
const rows = parseCSV(raw);          // define this yourself, see below
const total = rows.reduce((sum, r) => sum + Number(r.amount || 0), 0);
log(`${rows.length} rows, total ${total.toFixed(2)}`);
rows.slice(0, 5);                    // the final expression is returned
```

## Parsing

Write the parser inline. A naive `split(",")` breaks on quoted fields containing
commas, which real exports have, so handle quotes:

```javascript
function parseCSV(text, delimiter = ",") {
  const rows = [];
  let row = [], field = "", quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (quoted) {
      if (c === '"' && text[i + 1] === '"') { field += '"'; i++; }
      else if (c === '"') quoted = false;
      else field += c;
    } else if (c === '"') quoted = true;
    else if (c === delimiter) { row.push(field); field = ""; }
    else if (c === "\n") { row.push(field); rows.push(row); row = []; field = ""; }
    else if (c !== "\r") field += c;
  }
  if (field.length || row.length) { row.push(field); rows.push(row); }
  const header = rows.shift().map(h => h.trim());
  return rows
    .filter(r => r.some(v => v !== ""))
    .map(r => Object.fromEntries(header.map((h, i) => [h, r[i] ?? ""])));
}
```

Use `\t` as the delimiter for TSV.

## Reporting

Check the data before trusting it: how many rows parsed, how many have a blank
or non-numeric value in the column being summed, whether dates are all in one
format. Say what you found — "412 rows, 7 with an empty amount, excluded from
the total" is a much more useful answer than a bare number.

Round money to 2 decimal places. Don't round intermediate values.

For a result the user will want to keep, `writeFile` it as a new CSV or Markdown
table rather than only printing it — the transcript is easy to lose, a file
isn't.

## Watch out for

Large files: the script is cut off after the JavaScript timeout in Settings. If
a file has hundreds of thousands of rows, process it in chunks across several
calls, or aggregate in one pass instead of building large intermediate arrays.
