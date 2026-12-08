#!/usr/bin/env bash
# A dashboard's layout and the smallest width of each tile type (ANT-210).
# Creates one dashboard with three tiles: the cards tile (whole width), a
# table (at least half) and a pie (at least a quarter). Then PATCHes layouts
# that break the widths (400, nothing stored) and one that keeps them (200).
# Sending the stored layout back changes nothing and keeps the version.
# Last, adds tiles: each is 6 wide, or its type's smallest width when wider,
# and takes the empty last column of the last section when it fits there,
# else a section of its own at the end beside space (analytics.backend#320).
#
#   ./dashboard-layout-widths.sh
#   BASE=https://corpo-dev.local/analytics/server TOKEN=<raw JWT> ./dashboard-layout-widths.sh
# TOKEN is the raw auth-service JWT, without "Bearer "; unset, the node
# scripts' built-in dev token is used. The create checks each tile's request
# against Bedrock's source registry, so BMP must be reachable from the service.
set -euo pipefail

TESTS="$(dirname "$0")/analytics-api-tests/src"
DEV_TOKEN="$(sed -n '/^const DEV_TOKEN =/{n;s/^ *"\(.*\)";$/\1/p;}' "$TESTS/analytics-client.js")"
DEFAULT_KPI="$(sed -n 's/^export const DEFAULT_KPI = "\(.*\)";$/\1/p' "$TESTS/dashboard/specs.js")"

BASE="${BASE:-http://localhost:4360/analytics/server}"
TOKEN="${TOKEN:-$DEV_TOKEN}"
KPI="${KPI:-$DEFAULT_KPI}"

setting() {
  printf '  %-12s %s\n' "$1" "$2"
}

echo "Settings (env wins over default)"
setting BASE "$BASE"
setting TOKEN "$([[ -n "${TOKEN:-}" ]] && echo "set (${#TOKEN} chars, ends ${TOKEN: -6})" || echo "SET THIS: auth-service JWT of a BMP user, without Bearer")"
setting KPI "$KPI"
[[ -n "$TOKEN" ]] || { echo "Nothing answers without TOKEN; set it and run again." >&2; exit 1; }

AUTH="Authorization: Bearer $TOKEN"
DASHBOARDS="$BASE/public/api/v1/dashboards"

step() {
  printf '\n== %s ==\n' "$1"
}

tile() {
  printf '{ "type": "%s", "title": "%s", "data": { "source": "kpiPerOrganisation", "kpi": "%s" } }' "$1" "$2" "$KPI"
}

# One line per section, its columns left to right: "| 6: table | 6: pie |".
# Tiles in one row are joined with "+", rows down a column with "/"; a width
# after a tile's name is the one sent or stored, none means left out.
sketch() {
  jq -r --argjson names "$NAMES" '
    def name: $names[.] // .;
    def placed: (.tile | name) + (if .width == null then "" else " \(.width)" end);
    def column: "\(.width): " + (if (.rows | length) == 0 then "(empty)" else [.rows[] | map(placed) | join(" + ")] | join(" / ") end);
    .[] | "    | " + ([.columns[] | column] | join(" | ")) + " |"'
}

# Remembers a tile id under a short name, for the sketch.
name_tile() {
  NAMES="$(jq -c --arg id "$1" --arg name "$2" '. + { ($id): $name }' <<<"$NAMES")"
}

# Sends one layout from the version the dashboard is at. Prints the layout
# sent, then the status, the ETag and the problem's detail or the stored layout.
patch_layout() {
  local version="$1" layout="$2" body answer
  body="$(jq -c -n --argjson layout "$layout" '{ layout: $layout }')"
  echo "  sent, If-Match: \"$version\""
  sketch <<<"$layout"
  jq . <<<"$body" | sed 's/^/    /'
  answer="$(http --print=hb --pretty=none PATCH "$DASHBOARDS/$ID" "$AUTH" \
    "Content-Type: application/merge-patch+json" "If-Match: \"$version\"" <<<"$body" || true)"
  echo "  answered"
  sed -n '1s/^/    /p; s/^ETag/    ETag/p' <<<"$answer"
  body="$(sed '1,/^\r\{0,1\}$/d' <<<"$answer")"
  if jq -e '.layout' <<<"$body" >/dev/null 2>&1; then
    LAST="$body"
    echo "    stored layout:"
    jq '.layout' <<<"$body" | sketch
  else
    jq -r '"    detail: \(.detail // "(none)")"' <<<"$body" 2>/dev/null || echo "    $body"
  fi
}

# Adds one tile from the version the dashboard is at. Prints the layout before,
# then the status, the ETag and the stored layout with the new tile.
add_tile() {
  local version="$1" type="$2" title="$3" short="$4" answer body
  echo "  layout before"
  jq '.layout' <<<"$LAST" | sketch
  echo "  sent, If-Match: \"$version\""
  tile "$type" "$title" | jq . | sed 's/^/    /'
  answer="$(tile "$type" "$title" | http --print=hb --pretty=none POST "$DASHBOARDS/$ID/tiles" "$AUTH" \
    "If-Match: \"$version\"" || true)"
  echo "  answered"
  sed -n '1s/^/    /p; s/^ETag/    ETag/p' <<<"$answer"
  body="$(sed '1,/^\r\{0,1\}$/d' <<<"$answer")"
  if jq -e '.layout' <<<"$body" >/dev/null 2>&1; then
    LAST="$body"
    name_tile "$(jq -r '.tiles[-1].id' <<<"$body")" "$short"
    echo "    stored layout:"
    jq '.layout' <<<"$body" | sketch
  else
    jq -r '"    detail: \(.detail // "(none)")"' <<<"$body" 2>/dev/null || echo "    $body"
  fi
}

step "create a dashboard with the cards tile, a table and a pie (expect 201)"
CREATED="$(printf '{ "schemaVersion": 2, "title": "Layout widths %s", "tiles": [ %s, %s, %s ] }' \
  "$(date +%s)" \
  "$(tile kpiPerOrganisationCards "Operating cost across organisations")" \
  "$(tile kpiPerOrganisationTable "Operating cost by organisation")" \
  "$(tile kpiPerOrganisationPieChart "Share of operating cost")" \
  | http --print=b POST "$DASHBOARDS" "$AUTH")"
ID="$(jq -r '.id' <<<"$CREATED")"
CARDS="$(jq -r '.tiles[0].id' <<<"$CREATED")"
TABLE="$(jq -r '.tiles[1].id' <<<"$CREATED")"
PIE="$(jq -r '.tiles[2].id' <<<"$CREATED")"
NAMES='{}'
name_tile "$CARDS" cards
name_tile "$TABLE" table
name_tile "$PIE" pie
setting dashboard "$ID"
setting cards "$CARDS"
setting table "$TABLE"
setting pie "$PIE"

step "the table at a quarter (expect 400, detail: Tile $TABLE is 3 wide; a kpiPerOrganisationTable tile is at least 6 wide)"
patch_layout 1 "[
  { \"columns\": [ { \"width\": 12, \"rows\": [ [ { \"tile\": \"$CARDS\" } ] ] } ] },
  { \"columns\": [
    { \"width\": 3, \"rows\": [ [ { \"tile\": \"$TABLE\" } ] ] },
    { \"width\": 9, \"rows\": [ [ { \"tile\": \"$PIE\" } ] ] } ] } ]"

step "the cards tile at a half, beside the table (expect 400, detail: Tile $CARDS is 6 wide; a kpiPerOrganisationCards tile is at least 12 wide)"
patch_layout 1 "[
  { \"columns\": [
    { \"width\": 6, \"rows\": [ [ { \"tile\": \"$CARDS\" } ] ] },
    { \"width\": 6, \"rows\": [ [ { \"tile\": \"$TABLE\" } ] ] } ] },
  { \"columns\": [ { \"width\": 12, \"rows\": [ [ { \"tile\": \"$PIE\" } ] ] } ] } ]"

step "widths left out: the service splits one row of three into 4, 4 and 4 (expect 400, detail: Tile $CARDS is 4 wide; a kpiPerOrganisationCards tile is at least 12 wide)"
patch_layout 1 "[
  { \"columns\": [ { \"width\": 12, \"rows\": [ [
    { \"tile\": \"$CARDS\" }, { \"tile\": \"$TABLE\" }, { \"tile\": \"$PIE\" } ] ] } ] } ]"

step "the cards tile whole, the table at exactly half beside the pie (expect 200, ETag \"2\", the layout stored)"
GOOD="[
  { \"columns\": [ { \"width\": 12, \"rows\": [ [ { \"tile\": \"$CARDS\" } ] ] } ] },
  { \"columns\": [
    { \"width\": 6, \"rows\": [ [ { \"tile\": \"$TABLE\" } ] ] },
    { \"width\": 6, \"rows\": [ [ { \"tile\": \"$PIE\" } ] ] } ] } ]"
patch_layout 1 "$GOOD"

step "the same layout again (expect 200, ETag still \"2\": nothing changed, nothing recorded)"
patch_layout 2 "$GOOD"

step "the pie at a quarter, the rest of its section empty (expect 200, ETag \"3\")"
patch_layout 2 "[
  { \"columns\": [ { \"width\": 12, \"rows\": [ [ { \"tile\": \"$CARDS\" } ] ] } ] },
  { \"columns\": [ { \"width\": 12, \"rows\": [ [ { \"tile\": \"$TABLE\" } ] ] } ] },
  { \"columns\": [
    { \"width\": 3, \"rows\": [ [ { \"tile\": \"$PIE\" } ] ] },
    { \"width\": 9, \"rows\": [] } ] } ]"

step "add a bar chart: the last column is empty and 9 wide, it takes 6 of it and 3 stay empty (expect 201, ETag \"4\")"
add_tile 3 kpiPerOrganisationBarChart "Operating cost against target" bar

step "add a second pie: the empty 3 is too narrow for 6, a section of its own beside an empty 6 (expect 201, ETag \"5\")"
add_tile 4 kpiPerOrganisationPieChart "Share of operating cost, again" pie2

step "add a second table: it takes the empty 6 beside the second pie (expect 201, ETag \"6\")"
add_tile 5 kpiPerOrganisationTable "Operating cost by organisation, again" table2

step "add a second cards tile: it takes 12, a section of its own (expect 201, ETag \"7\")"
add_tile 6 kpiPerOrganisationCards "Operating cost across organisations, again" cards2

echo
echo "Dashboard left in place: $DASHBOARDS/$ID"
