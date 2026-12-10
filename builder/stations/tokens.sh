#!/bin/sh
# Mints a station enrollment token for every active Workspace that has no
# station yet. Runs in the comma image next to the server, over RPC. The
# manager service picks the tokens up and starts the stations.
set -eu
st=/state
export RELEASE_COOKIE="$(cat /config/release-cookie)"
rpc() { /opt/comma/bin/comma rpc "$1" 2>/dev/null | grep -v -e '^=' -e 'sctp' -e '^$' || true; }
until [ -w "$st" ]; do sleep 5; done
while :; do
  # "<station name> <workspace id>"; the name is derived from the Workspace id.
  rpc 'import Ecto.Query
    Comma.Repo.all(from w in Comma.Data.Workspace, where: w.status == "active" and w.kind == "standard" and not is_nil(w.salix_group_id), select: w.id)
    |> Enum.each(fn id -> IO.puts("WS u-" <> String.slice(Base.encode16(:crypto.hash(:sha256, id), case: :lower), 0, 10) <> " " <> id) end)' \
  | awk '$1 == "WS" {print $2, $3}' > "$st/workspaces.tmp" || true
  while read -r name wsid; do
    [ -f "$st/$name.enrolled" ] && continue
    # Tokens live one hour; mint a fresh one after 50 minutes.
    if [ -f "$st/$name.token" ] && [ -z "$(find "$st/$name.token" -mmin +50 2>/dev/null)" ]; then continue; fi
    token=$(rpc "w = Comma.Repo.get!(Comma.Data.Workspace, \"$wsid\")
      with :ok <- SalixStore.Stations.room_for(w.salix_tenant_id, w.salix_group_id),
           {:ok, g} <- Comma.Auth.OneTimeCredentials.issue(\"station_enroll\", %{\"tenant_id\" => w.salix_tenant_id, \"group_id\" => w.salix_group_id, \"user_id\" => w.owner_user_id, \"name\" => \"Cloud station\"}, 3600, w.owner_user_id) do
        IO.puts(\"TOKEN \" <> Enum.join([w.salix_tenant_id, w.salix_group_id, w.owner_user_id, g.id, g.secret], \".\"))
      else e -> IO.puts(\"SKIP \" <> inspect(e))
      end" | sed -n 's/^TOKEN //p')
    if [ -n "$token" ]; then
      umask 077; printf '%s' "$token" > "$st/$name.token.tmp" && mv "$st/$name.token.tmp" "$st/$name.token"
      echo "Enrollment token ready for station $name"
    fi
  done < "$st/workspaces.tmp"
  sleep 30
done
