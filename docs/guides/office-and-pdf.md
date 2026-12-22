# Spreadsheets, PDF, and CSV

`Saci::Office` provides dependency-free CSV generation and parsing, XLSX spreadsheet creation, PDF 1.4 document generation, and controller download helpers (`send_csv`, `send_xlsx`, and `send_pdf`). It uses only the Crystal standard library (including `Compress::Deflate` for XLSX ZIP packages) and requires no external shards or system binaries.

`Saci::Office` is part of the core framework and is loaded automatically when you `require "saci"`.

## CSV generation and parsing

`Saci::Office::CSV` implements RFC 4180 CSV generation and parsing.

### Generating CSV

```crystal
require "saci"

csv = Saci::Office::CSV.generate([
  ["Name", "Note", "Age"],
  ["Ada", "a, b", 36],
  ["Grace", %(said "hello"), 85],
  ["Empty", nil, 0],
])
# => "Name,Note,Age\r\nAda,\"a, b\",36\r\nGrace,\"said \"\"hello\"\"\",85\r\nEmpty,,0\r\n"
```

Fields containing the delimiter, double quotes, `\r`, `\n`, or leading/trailing spaces are quoted automatically, and embedded double quotes are doubled. `nil` values serialize as empty fields; other values call `to_s`.

| Option | Default | Description |
| --- | --- | --- |
| `delimiter` | `','` | Column separator character (`Char`, for example `';'` or `'\t'`). |
| `line_ending` | `"\r\n"` | Row terminator (`"\r\n"` per RFC 4180, or `"\n"`). |
| `always_quote` | `false` | Quotes every field unconditionally when `true`. |

These options apply to `CSV.generate`, `CSV.write`, `CSV.write_rows`, `CSV.write_row`, and `CSV::Writer`.

### Streaming CSV to disk or an IO

Use `Saci::Office::CSV.write` or `Saci::Office::CSV::Writer.open` to stream rows without buffering the entire file in memory:

```crystal
Saci::Office::CSV.write("tmp/users.csv", rows, delimiter: ';')

Saci::Office::CSV::Writer.open("tmp/export.csv") do |csv|
  csv << ["ID", "Email"]
  User.order(id: :asc).find_each do |user|
    csv << [user.id, user.email]
  end
end
```

`Saci::Office::CSV` outputs UTF-8 without a byte-order mark (BOM). If spreadsheet software such as Excel needs a UTF-8 BOM to detect non-ASCII characters, write `"\uFEFF"` to the `IO` (or prepend it to the string) before writing rows.

### Parsing CSV

`Saci::Office::CSV.parse` accepts a `String` or `IO` and returns `Array(Array(String))`, handling quoted fields, escaped quotes, embedded newlines, and both `\r\n` and `\n` line endings:

```crystal
rows = Saci::Office::CSV.parse(File.read("import.csv"), delimiter: ',')
header = rows.first
data_rows = rows[1..]
```

Malformed input with an unclosed quote raises `Saci::Office::CSV::Error`.

## XLSX spreadsheets

`Saci::Office::XLSX` writes standard Office Open XML (`.xlsx`) workbooks packaged with `Saci::Office::ZIP::Writer`. It is a writer only (reading `.xlsx` files and Excel formula cells are not included).

### Building workbooks manually

```crystal
xlsx = Saci::Office::XLSX.new
sheet = xlsx.add_sheet("Sales")
sheet.header(["Region", "Revenue", "Closed", "Date"])
sheet.add_row(
  ["North", 12_500.50, true, Time.utc(2026, 5, 6)],
  formats: [
    Saci::Office::XLSX::CellFormat::Text,
    Saci::Office::XLSX::CellFormat::Currency,
    Saci::Office::XLSX::CellFormat::General,
    Saci::Office::XLSX::CellFormat::Date,
  ],
)
sheet.add_row(["South", 8_400.00, false, Time.utc(2026, 5, 6, 14, 30)])

sheet.column_widths(20, 14, 10, 18)
sheet.freeze_panes(rows: 1, columns: 0)
sheet.auto_filter = true

xlsx.write("tmp/sales.xlsx")
```

Workbook and worksheet behavior:

- **Compression**: `Saci::Office::XLSX.new(compression: :deflate)` defaults to `:deflate`; pass `:store` to write uncompressed ZIP entries.
- **Multiple sheets**: call `xlsx.add_sheet("Name")` for each tab. Invalid Excel sheet characters (`[]:*?/\`) are replaced with `_`, names are truncated to 31 characters, and duplicate names receive a numeric suffix (`" (2)"`). Look up sheets case-insensitively with `xlsx.sheet("Sales")` or `xlsx["Sales"]`.
- **Sparse cells**: use `sheet.set_cell(row, column, value, format: ...)` with 1-based row and column coordinates.
- **Column widths**: `sheet.column_widths(w1, w2, ...)` sets widths starting at column A, or call `sheet.set_column_width(col_index, width)` for individual 1-based columns.
- **Frozen panes and auto-filter**: `sheet.freeze_panes(rows: 1, columns: 0)` keeps header rows visible while scrolling; `sheet.auto_filter = true` adds an Excel auto-filter across `A1:<last_col><last_row>`.
- **Output**: call `xlsx.write(path)`, `xlsx.write(io)`, or `xlsx.to_bytes`.

### Cell types and formats

`Saci::Office::XLSX.coerce` converts values to `String | Int64 | Float64 | Bool | Time | Nil`:

- `String`: written as XML-escaped inline strings (`t="inlineStr"`), stripping invalid XML 1.0 control bytes and setting `xml:space="preserve"` when leading or trailing whitespace is present.
- `Int` / `Float`: written as numeric cells (non-finite floats fall back to strings).
- `Bool`: written as `t="b"` (`1` or `0`).
- `Time`: converted to an Excel serial date; inferred as `CellFormat::Date` when time-of-day is midnight (`00:00:00.0`) and `CellFormat::DateTime` otherwise.
- `Nil`: omitted as an empty cell.
- Any other type falls back to `to_s`.

Built-in `Saci::Office::XLSX::CellFormat` values:

| Format | Number format / style |
| --- | --- |
| `CellFormat::General` | Default Excel general format (Calibri 11pt). |
| `CellFormat::Text` | Text format (`@`, preserves leading zeros such as `"0042"`). |
| `CellFormat::Integer` | Integer (`0`). |
| `CellFormat::Decimal` | Number with thousands separator and two decimals (`#,##0.00`). |
| `CellFormat::Currency` | Currency (`"$"#,##0.00`). |
| `CellFormat::Percent` | Percentage (`0.00%`). |
| `CellFormat::Date` | ISO date (`yyyy-mm-dd`). |
| `CellFormat::DateTime` | ISO date and time (`yyyy-mm-dd hh:mm:ss`). |
| `CellFormat::Header` | Bold Calibri 11pt with light blue shading (`#D9E1F2`), used by `sheet.header`. |

### Exporting records with `XLSX.from_records`

`Saci::Office::XLSX.from_records` creates a single-sheet workbook with a frozen header row directly from a query, array of models, or array of hashes:

```crystal
# Compile-time literal symbol array (calls record.id, record.email, record.created_at):
xlsx = Saci::Office::XLSX.from_records(
  User.order(id: :asc),
  columns: [:id, :email, :created_at],
  sheet_name: "Users",
)

# Custom header labels:
xlsx = Saci::Office::XLSX.from_records(
  User.order(id: :asc),
  columns: [:id, :email],
  headers: ["User ID", "Email address"],
)

# Runtime column array (calls record[column], works with models and hashes):
cols = ["name", "email"]
xlsx = Saci::Office::XLSX.from_records(rows_of_hashes, columns: cols)
```

When `headers:` is omitted, column names are humanized (for example `:created_at` becomes `"Created At"`).

## PDF generation

`Saci::Office::PDF` emits PDF 1.4 documents directly using the standard Type 1 Helvetica font family (`:helvetica`, `:bold` / `:helvetica_bold`, and `:italic` / `:oblique` / `:helvetica_oblique`) in WinAnsi encoding. No font files need to be embedded.

Image embedding (JPEG/PNG) and HTML-to-PDF conversion are not built into `Saci::Office::PDF`; compose reports using flowing text, tables, and vector primitives (`line`, `rectangle`, `draw_text`).

### Creating a PDF document

```crystal
pdf = Saci::Office::PDF.new(
  page_size: :a4,
  margins: 50.0,
  title: "Quarterly report",
  author: "Finance Team",
  footer: "Page {page} of {total}",
)

pdf.heading("Quarterly report")
pdf.paragraph("Summary of regional activity for Q4.")
pdf.move_down(8)

pdf.table(
  title: "Regional totals",
  headers: ["Region", "Orders", "Revenue"],
  rows: [
    ["North", 142, "$12,500.00"],
    ["South", 98, "$8,400.00"],
  ],
  column_widths: [180, 100, 120],
)

pdf.write("tmp/quarterly-report.pdf")
```

### `PDF.new` options

| Option | Default | Description |
| --- | --- | --- |
| `page_size` | `:a4` | `:a4` (`595.28 x 841.89` pt), `:a5` (`420.94 x 595.28`), `:letter` (`612.0 x 792.0`), `:legal` (`612.0 x 1008.0`), or a custom `Tuple(Float64, Float64)` in points (for example landscape A4 `{841.89, 595.28}`). |
| `margins` | `50.0` | Uniform page margin in points on all four sides. |
| `title` | `nil` | PDF `/Title` metadata field. |
| `author` | `nil` | PDF `/Author` metadata field. |
| `footer` | `nil` | Footer string rendered centered at the bottom of every page in 8pt gray Helvetica. Supports `{page}` and `{total}` placeholders. |

### Text, layout, and vector graphics

Flowing methods start at the top margin and advance `cursor_y` downward, inserting automatic page breaks when remaining vertical space falls below the bottom margin:

- `heading(text, size: 18, color: nil, space_after: 8)`
- `paragraph(text, size: 11, leading: nil, font: :helvetica, color: nil, space_after: 6)`
- `move_down(amount)` / `move_up(amount)`
- `new_page` (alias `page_break`)

Absolute drawing methods use PDF coordinates in points with the origin `(0, 0)` at the bottom-left of the current page and do not move `cursor_y`. Colors are RGB tuples `Tuple(Float64, Float64, Float64)` with components in `0.0..1.0`:

- `draw_text(text, x, y, size: 12, font: :helvetica, color: nil)`
- `line(x1, y1, x2, y2, width: 0.5, color: {0.0, 0.0, 0.0})`
- `rectangle(x, y, width, height, fill: nil, stroke: nil, line_width: 0.5)`

Text is converted from UTF-8 to WinAnsi (covering ASCII, Latin-1 accented characters, and common punctuation such as curly quotes, em-dashes, and `€`); characters outside WinAnsi are replaced with `?`.

### Tables and `PDF.table`

`pdf.table` draws a bordered, auto-wrapping table that automatically breaks across pages and repeats the header row on continuation pages.

| Option | Default | Description |
| --- | --- | --- |
| `headers` | *(required)* | Enumerable of header labels. |
| `rows` | *(required)* | Enumerable of row enumerables. |
| `title` | `nil` | Optional bold caption drawn above the table. |
| `column_widths` | `nil` | Optional array of column widths in points (distributed evenly if omitted; scaled down if their sum exceeds `content_width`). |
| `header_fill` | `{0.90, 0.93, 0.97}` | RGB fill color for the header row. |
| `grid_color` | `{0.72, 0.72, 0.72}` | RGB stroke color for cell borders. |
| `header_color` | `{0.05, 0.05, 0.05}` | RGB text color for header labels and table title. |
| `font_size` | `9` | Body cell font size in points. |
| `header_font_size` | `font_size + 0.5` | Header cell font size in points. |
| `padding` | `4` | Inner cell padding in points. |
| `repeat_headers` | `true` | Repeats the header row at the top of each new page. |
| `border_width` | `0.5` | Border line width in points. |
| `space_after` | `10` | Vertical spacing added below the table in points. |

For a quick single-table report, use the class helper `Saci::Office::PDF.table`:

```crystal
pdf = Saci::Office::PDF.table(
  title: "Users",
  headers: ["Name", "Email"],
  rows: User.order(:name).map { |u| [u.name, u.email] },
  page_size: :letter,
  margins: 40.0,
)
```

Pass `path: "users.pdf"` to write the PDF to disk immediately as well.

## Controller download helpers

`Saci::Controller` includes `send_csv`, `send_xlsx`, and `send_pdf`. Each helper sanitizes `filename:` with `Saci::Office.safe_filename` (stripping path traversal segments, CR/LF, quotes, and control characters) and sets the appropriate `Content-Type` and `Content-Disposition` headers.

```crystal
class ReportsController < ApplicationController
  def users_xlsx
    xlsx = Saci::Office::XLSX.from_records(
      User.order(id: :asc),
      columns: [:id, :name, :email, :created_at],
    )
    send_xlsx xlsx, filename: "users.xlsx"
  end

  def users_pdf
    rows = User.order(:name).map { |u| [u.name, u.email] }
    pdf = Saci::Office::PDF.table(title: "Users", headers: ["Name", "Email"], rows: rows)
    # Use disposition: "inline" to preview in the browser instead of downloading.
    send_pdf pdf, filename: "users.pdf", disposition: "inline"
  end

  def users_csv
    rows = [["Name", "Email"]] + User.order(:name).map { |u| [u.name, u.email] }
    send_csv rows, filename: "users.csv"
  end
end
```

| Helper | Accepted input | Default `filename` | `Content-Type` |
| --- | --- | --- | --- |
| `send_xlsx` | `Saci::Office::XLSX` or `Bytes` | `"export.xlsx"` | `application/vnd.openxmlformats-officedocument.spreadsheetml.sheet` |
| `send_pdf` | `Saci::Office::PDF` or `Bytes` | `"export.pdf"` | `application/pdf` |
| `send_csv` | Any `Enumerable` of rows | `"export.csv"` | `text/csv; charset=utf-8` |

All three helpers default to `disposition: "attachment"`. See [Controllers](controllers.md) for general response and file-sending options.

## Memory considerations for large exports

Keep the buffering model of each format in mind when exporting large datasets:

- **CSV**: `CSV.write` and `CSV::Writer.open` stream rows directly to an `IO` with constant memory. By contrast, `CSV.generate` and `send_csv` build the full CSV string in memory.
- **XLSX**: `Saci::Office::XLSX::Worksheet` stores every cell in memory until `write` or `to_bytes` runs, and `ZIP::Writer` uses classic 32-bit ZIP (no ZIP64, maximum 65,535 entries and `UInt32::MAX` bytes per entry).
- **PDF**: `Saci::Office::PDF` keeps every page's command stream in memory and assembles the full document in `to_bytes`.

For exports with tens of thousands of rows or slow queries, generate the file in a [background job](jobs.md) (streaming CSV via `CSV::Writer.open` and batched queries with `find_each`), store the output in [Storage](storage.md), and provide a signed download link to the user rather than blocking an HTTP request fiber.
