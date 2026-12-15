defmodule Backplane.Skills.AgentMcpServerHost do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "agent_mcp_server_hosts" do
    field(:server_id, :binary_id, primary_key: true)
    field(:host_id, :binary_id, primary_key: true)
    field(:prefix, :string)
  end

  def assignment(server, host_id) do
    %__MODULE__{server_id: server.id, host_id: host_id, prefix: server.prefix}
    |> change()
    |> foreign_key_constraint(:host_id, message: "contains an unknown host")
    |> unique_constraint([:host_id, :prefix], message: "prefix already in use on a selected host")
  end
end
