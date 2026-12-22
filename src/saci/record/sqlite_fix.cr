require "sqlite3"

# `sqlite3_finalize` frees the statement even when it returns the last step's
# error code (for example a statement that hit `SQLITE_BUSY`). The driver's
# `do_close` raises on that code before `DB::Disposable#close` marks the
# statement closed, so closing the connection again finalizes the freed
# pointer. Finalize once and ignore the stale error code.
class SQLite3::Statement
  protected def do_close
    super
    LibSQLite3.finalize(to_unsafe)
  end
end
