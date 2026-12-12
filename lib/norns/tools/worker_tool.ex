defmodule Norns.Tools.WorkerTool do
  @moduledoc """
  A tool a connected worker advertised, as it last advertised it.

  The registry only knows the workers connected now. This row outlives the
  connection, so the tools page can still list a tool whose worker is away
  (`last_seen_at` says since when). One row per account, worker and tool name;
  `definition_hash` lets the page tell copies of one tool (several workers
  serving it) from different tools that share a name.
  """

  use Ecto.Schema

  schema "worker_tools" do
    field :worker_id, :string
    field :name, :string
    field :pack, :string
    field :description, :string, default: ""
    field :input_schema, :map, default: %{}
    field :side_effect, :boolean, default: false
    field :definition_hash, :string
    field :gard_id, :integer
    # NULL: every agent, as in the gards and serverless_workers columns.
    field :agent_ids, {:array, :integer}
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec

    belongs_to :account, Norns.Accounts.Account
  end
end
