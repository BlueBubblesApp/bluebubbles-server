#!/bin/sh
#  dump-schema.sh
#  Writes the table definitions of this Mac's Messages database, and nothing else, in the
#  layout `generate.py` reads from `docs/database/samples/<release>/`.
#
#  A fixture for a release can only be built from that release's own schema, and a schema
#  can only be read on that release: the host's chat.db carries whichever layout its macOS
#  migrated it to. So this runs on the Mac (or VM) whose release is wanted, and its output
#  is copied back into the repository.
#
#  What it reads: `sqlite_master`, through `.schema`, for the tables every committed fixture
#  is built from. The output is table, index and trigger definitions. No row is read, so no
#  address, name or message can be in it; the script still refuses to finish if anything but
#  a CREATE statement appears, rather than leave that to whoever commits the result.
#
#  The database is opened read-only (`mode=ro`), as the server opens it, and the script runs
#  only what a stock macOS has (`/bin/sh`, `/usr/bin/sqlite3`, `sw_vers`): no developer
#  tools, no Python. The shell it runs in needs Full Disk Access to read chat.db.
#
#  Usage:
#      sh dump-schema.sh [output-directory]
#  Writes `<output-directory>/chatdb-schema-macos-<version>/` (default: beside this script)
#  holding one `.sql` file per table and an `environment.txt` naming the release.

set -eu

DATABASE="$HOME/Library/Messages/chat.db"
TABLES="attachment chat chat_handle_join chat_message_join deleted_messages handle message message_attachment_join message_processing_task recoverable_message_part"

VERSION=$(/usr/bin/sw_vers -productVersion)
BUILD=$(/usr/bin/sw_vers -buildVersion)
ROOT=${1:-$(cd "$(dirname "$0")" && pwd)}
OUT="$ROOT/chatdb-schema-macos-$VERSION"

if [ ! -r "$DATABASE" ]; then
  echo "Cannot read $DATABASE." >&2
  echo "Give the app running this shell Full Disk Access (System Settings > Privacy & Security), then run it again." >&2
  exit 1
fi

query() {
  /usr/bin/sqlite3 -readonly "file:$DATABASE?mode=ro" "$@"
}

if ! query "SELECT count(*) FROM sqlite_master" >/dev/null 2>&1; then
  echo "SQLite refused to open $DATABASE. The shell most likely lacks Full Disk Access." >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"

missing=""
for table in $TABLES; do
  present=$(query "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '$table'")
  if [ "$present" = "0" ]; then
    missing="$missing $table"
    continue
  fi
  query ".schema $table" > "$OUT/$table.sql"
done

# `.schema` prints definitions only. Trigger bodies hold INSERT statements of their own, so
# the text cannot be searched for data; instead each file is replayed into an empty
# in-memory database, and every table it creates must still be empty afterwards. A file
# that wrote a row, or that is not valid SQL, is refused and nothing is kept.
for file in "$OUT"/*.sql; do
  tables=$(/usr/bin/sqlite3 :memory: ".read $file" \
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") || {
    echo "$file is not valid SQL. Nothing was kept." >&2
    rm -rf "$OUT"
    exit 1
  }
  for created in $tables; do
    rows=$(/usr/bin/sqlite3 :memory: ".read $file" "SELECT count(*) FROM \"$created\"")
    if [ "$rows" != "0" ]; then
      echo "$file put rows in $created; a schema dump must not. Nothing was kept." >&2
      rm -rf "$OUT"
      exit 1
    fi
  done
done

{
  echo "release: macOS $VERSION ($BUILD)"
  echo "source: ~/Library/Messages/chat.db, sqlite_master only, opened read-only"
  echo "dumped: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ -n "$missing" ]; then
    echo "absent on this release:$missing"
  fi
} > "$OUT/environment.txt"

echo "Wrote $(find "$OUT" -name '*.sql' | wc -l | tr -d ' ') table definitions to $OUT"
if [ -n "$missing" ]; then
  echo "Not on this release:$missing"
fi
