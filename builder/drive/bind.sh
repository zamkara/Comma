#!/bin/sh
# Binds every active Comma Workspace to its own Drive space, every minute.
# Runs in the comma image next to the server and talks to it over RPC.
set -eu
st=/state
export RELEASE_COOKIE="$(cat /config/release-cookie)"
rpc() { /opt/comma/bin/comma rpc "$1" 2>/dev/null | grep -v -e '^=' -e 'sctp' -e '^$' || true; }
mkdir -p "$st/spaces"
until [ -s "$st/member.key" ]; do sleep 5; done
rpc 'Salix.Control.DriveSettings.put_default(%{"base_url" => "http://127.0.0.1:8090", "enabled" => true})' >/dev/null
while :; do
  # One line per Workspace: "<group id> <space>". The space name is derived
  # from the Workspace id, so it is stable across restarts.
  rpc 'import Ecto.Query
    Comma.Repo.all(from w in Comma.Data.Workspace, where: w.status == "active" and not is_nil(w.salix_group_id), select: {w.id, w.salix_group_id})
    |> Enum.each(fn {id, g} -> IO.puts("WS " <> g <> " ws-" <> String.slice(Base.encode16(:crypto.hash(:sha256, id), case: :lower), 0, 16)) end)' \
  | awk '$1 == "WS" {print $2, $3}' > "$st/workspaces.tmp" || true
  while read -r group space; do
    touch "$st/spaces/$space"
    [ -f "$st/published/$space" ] || continue
    [ -f "$st/bound-$group" ] && continue
    key=$(cat "$st/member.key")
    out=$(rpc "IO.puts(elem(Salix.Control.DriveBindings.put(\"$group\", %{\"org_slug\" => \"comma\", \"network\" => \"default\", \"space\" => \"$space\", \"api_key\" => \"$key\", \"source\" => \"manual\", \"enabled\" => true}), 0))")
    [ "$out" = ok ] && touch "$st/bound-$group" && echo "Drive bound: $group -> $space"
  done < "$st/workspaces.tmp"
  sleep 60
done
