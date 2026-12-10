"""Comma server access over the release RPC, run inside the comma container."""

import json
import os

CONTAINER = os.environ.get("COMMA_CONTAINER", "comma-comma-1")

# The expression arrives as an environment variable, so it needs no shell
# quoting and secrets in it never show in a process list.
_RPC = 'RELEASE_COOKIE="$(cat /config/release-cookie)" exec /opt/comma/bin/comma rpc "$EXPR"'


class Comma:
    def __init__(self, podman):
        self.podman = podman

    def rpc_json(self, expr):
        """Evaluates expr (an Elixir expression returning a JSON-encodable term)."""
        wrapped = f'IO.puts("JSON:" <> Jason.encode!(({expr})))'
        code, out, err = self.podman.exec(CONTAINER, ["sh", "-c", _RPC], env={"EXPR": wrapped})
        if code == 0:
            for line in out.splitlines():
                if line.startswith("JSON:"):
                    return json.loads(line[5:])
        raise RuntimeError(f"comma rpc failed ({code}): {(err or out).strip()[-300:]}")

    def workspaces(self):
        """Every standard Workspace with its status, Group and owner."""
        return self.rpc_json('''
          import Ecto.Query
          Comma.Repo.all(from w in Comma.Data.Workspace,
            where: w.kind == "standard" and not is_nil(w.salix_group_id),
            select: %{id: w.id, status: w.status, tenant: w.salix_tenant_id,
                      group: w.salix_group_id, owner: w.owner_user_id})''')

    def enrollment_token(self, ws):
        """A single-use, one-hour station enrollment token, or None when the Group is full."""
        res = self.rpc_json(f'''
          with :ok <- SalixStore.Stations.room_for({_s(ws["tenant"])}, {_s(ws["group"])}),
               {{:ok, g}} <- Comma.Auth.OneTimeCredentials.issue("station_enroll",
                 %{{"tenant_id" => {_s(ws["tenant"])}, "group_id" => {_s(ws["group"])},
                   "user_id" => {_s(ws["owner"])}, "name" => "Cloud station"}}, 3600, {_s(ws["owner"])}) do
            Enum.join([{_s(ws["tenant"])}, {_s(ws["group"])}, {_s(ws["owner"])}, g.id, g.secret], ".")
          else
            _ -> nil
          end''')
        return res

    def set_drive_default(self, base_url):
        return self.rpc_json(f'''
          case Salix.Control.DriveSettings.put_default(%{{"base_url" => {_s(base_url)}, "enabled" => true}}) do
            {{:ok, _}} -> true
            _ -> false
          end''')

    def bind_drive(self, group, org, space, key):
        return self.rpc_json(f'''
          case Salix.Control.DriveBindings.put({_s(group)}, %{{"org_slug" => {_s(org)}, "network" => "default",
                 "space" => {_s(space)}, "api_key" => {_s(key)}, "source" => "manual", "enabled" => true}}) do
            {{:ok, _}} -> true
            _ -> false
          end''')

    def unbind_drive(self, group):
        return self.rpc_json(f'''
          case Salix.Control.DriveBindings.delete({_s(group)}) do
            {{:error, _}} -> false
            _ -> true
          end''')


def _s(value):
    """An Elixir string literal (escapes interpolation)."""
    return json.dumps(str(value)).replace("#{", "\\#{")
