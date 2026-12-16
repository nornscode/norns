defmodule Norns.TestWorker.Tool do
  @moduledoc """
  A tool as the worker that runs it knows it: the declaration, plus the
  function to call.

  The orchestrator's `Norns.Tools.Tool` has no handler, because it never
  executes anything. This is the other half, and it lives on the worker
  side — here in test support, and in the SDKs for real workers.
  """

  @enforce_keys [:name, :handler]
  defstruct [:name, :handler, description: "", input_schema: %{}, source: :local, side_effect?: false, pack: nil, credentials: []]

  @type t :: %__MODULE__{
          name: String.t(),
          handler: (map() -> {:ok, String.t()} | {:error, String.t()}),
          description: String.t(),
          input_schema: map(),
          source: :local | {:remote, term()},
          side_effect?: boolean(),
          pack: String.t() | nil
        }

  @doc "How this tool is declared to the orchestrator when the worker registers."
  def to_def(%__MODULE__{} = tool) do
    %{
      "name" => tool.name,
      "description" => tool.description,
      "input_schema" => tool.input_schema,
      "side_effect" => tool.side_effect?
    }
    |> then(fn d -> if tool.pack, do: Map.put(d, "pack", tool.pack), else: d end)
    |> then(fn d -> if tool.credentials != [], do: Map.put(d, "credentials", tool.credentials), else: d end)
  end
end
