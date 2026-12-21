defmodule Norns.Workers.RetentionJob do
  @moduledoc """
  Hourly Oban job that prunes finished runs past their account's retention
  period (`Norns.Retention`; a no-op unless an operator sets one), and
  events older than 30 days (`Norns.Events.prune/1`).
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Norns.Retention.prune()
    Norns.Events.prune()
    :ok
  end
end
