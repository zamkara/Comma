#!/bin/sh
# Keeps ~/Drive in sync with the Workspace Drive, both ways.
# - Local edits and deletions: `source scan` publishes them as this node's version.
# - Other origins (Comma's writes, other devices): `adopt tree --select newest`
#   copies the newest version of each file into ~/Drive.
# - Deletions elsewhere: a file this node took from another origin, and has not
#   changed since, is deleted here when another origin deletes it. A local edit
#   wins over a remote deletion.
set -u
sd=$HOME/.synch
s() { synch --data-dir "$sd/node" "$@"; }
me="$(hostname)@"
manifest=$sd/adopted   # "<path>\t<root>": files shared with another origin
export SYNCH_DOH="${SYNCH_URL%/}/dns-query" SYNCH_DNSSEC_ANCHOR="$sd/anchor.key" SYNCH_NO_TUF=true

until [ -f "$sd/registered" ]; do sleep 3; done

daemon_pid=""
ensure_daemon() {
  if [ -n "$daemon_pid" ] && kill -0 "$daemon_pid" 2>/dev/null; then
    return 0
  fi
  s --rekor off daemon run &
  daemon_pid=$!
  # Wait for the daemon to answer over its control socket (not just the socket
  # file, which can be stale across container restarts).
  until s daemon status >/dev/null 2>&1; do
    if ! kill -0 "$daemon_pid" 2>/dev/null; then
      sleep 2
      s --rekor off daemon run &
      daemon_pid=$!
    fi
    sleep 2
  done
}

ensure_source() {
  [ -f "$sd/source-added" ] && return 0
  if s source add comma-drive "$HOME/Drive" >/dev/null 2>&1 || s source ls 2>/dev/null | grep -Fq "comma-drive"; then
    touch "$sd/source-added"
    return 0
  fi
  return 1
}

touch "$manifest"

while :; do
  ensure_daemon
  if ! ensure_source; then
    sleep 5
    continue
  fi
  s source scan comma-drive >/dev/null 2>&1 || true
  # Check ls exit status before touching the manifest; a failed call (for
  # example while the daemon is restarting) must never wipe adopted entries.
  if ! s ls --all comma-drive > "$sd/ls.out" 2>/dev/null; then
    sleep 15
    continue
  fi
  # One pass over every version of every path. Output (tab-separated):
  # "keep <path> <root>" for files shared with another origin or unchanged since
  # adoption, "delete <path>" for files another origin deleted.
  awk -v me="$me" -v manifest="$manifest" '
    BEGIN { FS = "\t"; while ((getline l < manifest) > 0) { split(l, a, "\t"); adopted[a[1]] = a[2] } FS = " " }
    function flush() {
      if (path == "") return
      # A deletion elsewhere can also withdraw the version of this node; the file is
      # then still on disk but unpublished. Delete it if it was adopted.
      if (mine == "") {
        if (adopted[path] != "" && gone && !alive) printf "delete\t%s\n", path
        else if (adopted[path] != "") printf "keep\t%s\t%s\n", path, adopted[path]
        return
      }
      if (shared) printf "keep\t%s\t%s\n", path, mine
      else if (adopted[path] == mine && gone && !alive) printf "delete\t%s\n", path
      else if (adopted[path] == mine) printf "keep\t%s\t%s\n", path, mine
    }
    /^    (\(deleted\)|[0-9a-f]+) +[a-z]+ +[0-9]+ +seq [0-9]+ +/ {
      own = index($0, me) > 0; multi = index($0, ", ") > 0
      if ($1 == "(deleted)") { if (!own || multi) gone = 1; next }
      if (own) { mine = $1; if (multi) { shared = 1; alive = 1 } }
      else alive = 1
      next
    }
    /^ *[0-9]+ +[a-z]+ +/ {
      flush(); p = $0
      sub(/^ *[0-9]+ +[a-z]+ +/, "", p); sub(/ +⑂[0-9]+ *$/, "", p); sub(/ +$/, "", p)
      path = p; mine = ""; shared = 0; gone = 0; alive = 0; next
    }
    END { flush() }' "$sd/ls.out" > "$sd/plan" 2>/dev/null || { sleep 15; continue; }
  : > "$manifest.new"
  while IFS="$(printf '\t')" read -r action path root; do
    case "$action" in
      keep) printf '%s\t%s\n' "$path" "$root" >> "$manifest.new" ;;
      delete)
        case "$path" in
          ''|/*|..|../*|*/..|*/../*) ;;
          *) rm -f "$HOME/Drive/$path" ;;
        esac
        ;;
    esac
  done < "$sd/plan"
  mv "$manifest.new" "$manifest"
  # Publish local deletions before adopting, or adopt would restore the files
  # from this node's own older version.
  grep -q "^delete	" "$sd/plan" && s source scan comma-drive >/dev/null 2>&1 || true
  s adopt tree comma-drive --select newest --replace >/dev/null 2>&1 || true
  sleep 15
done
