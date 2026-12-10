defmodule Norns.Tools.CallStat do
  @moduledoc """
  One tool result's health numbers: outcome, latency and what the result
  costs the run. `result_bytes` is the result as stored, which is what it adds
  to the event log and to every checkpoint until compaction folds it away;
  `result_tokens` estimates what it adds to the context window; and
  `context_tokens` is the run's context size (input tokens of the last LLM
  response) when it arrived, so the result's share can be read off.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(ok error timeout duplicate)

  schema "tool_call_stats" do
    field :tool_call_id, :string
    field :name, :string
    field :status, :string
    field :duration_ms, :integer
    field :result_bytes, :integer, default: 0
    field :result_tokens, :integer, default: 0
    field :context_tokens, :integer

    belongs_to :account, Norns.Accounts.Account
    belongs_to :agent, Norns.Agents.Agent
    belongs_to :subagent, Norns.Subagents.Subagent
    belongs_to :run, Norns.Runs.Run

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def statuses, do: @statuses

  def changeset(stat, attrs) do
    stat
    |> cast(attrs, [
      :account_id,
      :agent_id,
      :subagent_id,
      :run_id,
      :tool_call_id,
      :name,
      :status,
      :duration_ms,
      :result_bytes,
      :result_tokens,
      :context_tokens
    ])
    |> validate_required([:account_id, :name, :status])
    |> validate_inclusion(:status, @statuses)
  end
end
