defmodule Norns.Workers.RetentionJob do
  @moduledoc """
  Hourly Oban job that prunes finished runs past their account's retention
  period (`Norns.Retention`). A no-op unless an operator sets one.
  """

  use Oban.Worker, queue: :default, max_attempts: 1

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Norns.Retention.prune()
    :ok
  end
end
