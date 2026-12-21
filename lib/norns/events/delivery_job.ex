defmodule Norns.Events.DeliveryJob do
  @moduledoc """
  Tries a waiting event delivery again (`Norns.Events.retry/1`): snoozes
  while the subscriber is busy or paused, and gives up after a day.
  """

  use Oban.Worker, queue: :default, max_attempts: 5, unique: [keys: [:delivery_id], states: [:available, :scheduled, :retryable]]

  @doc "Enqueue a retry of delivery `id` in `seconds`."
  def enqueue(id, seconds) do
    %{delivery_id: id} |> new(schedule_in: seconds) |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => id}}) do
    case Norns.Events.retry(id) do
      {:snooze, seconds} -> {:snooze, seconds}
      _ -> :ok
    end
  end
end
