require "./office/support"
require "./office/zip"
require "./office/csv"
require "./office/xlsx"
require "./office/pdf"
require "./office/controller_helpers"

module Saci
  # Spreadsheet/PDF/CSV generation without third-party shards:
  # `Office::XLSX`, `Office::PDF`, `Office::CSV`, and Controller
  # `send_xlsx`/`send_pdf`/`send_csv` helpers.
  #
  # ```
  # require "./saci/office"
  # ```
  module Office
  end
end
