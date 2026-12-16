defmodule Norns.Tools.Tool do
  @moduledoc """
  A tool an agent can be offered, as the orchestrator knows it.

  Name, description, and schema — what the model needs to decide to call it,
  and what a client needs to display it. Deliberately no handler: the
  orchestrator never executes a tool, so it has nothing to hold. Execution
  lives in the worker that advertised the tool, and how it happens is that
  worker's business.
  """

  @enforce_keys [:name, :description, :input_schema]
  defstruct [:name, :description, :input_schema, source: :local, side_effect?: false, gard: nil, pack: nil, credentials: []]

  @typedoc """
  `gard` is where a worker tool is dispatched: the gard whose worker serves
  it, or nil for a tool served by a no-gard worker. A gard-bound run is
  offered both kinds, and the tag is what keeps each call on the worker that
  advertised it.

  `pack` is the group the worker that serves the tool put it in, or nil. A
  label, not a namespace: the name alone still routes the call. A subagent's
  tool policy can allow a whole pack by name (`Norns.Subagents.ToolPolicy`).

  `credentials` names the personal sign-ins the tool acts with (`["google"]`,
  `Norns.OAuth`): core hands it the access token of the person the run acts
  for, and asks that person to sign in when they have not.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          source: :local | :builtin | {:remote, term()},
          side_effect?: boolean(),
          gard: term() | nil,
          pack: String.t() | nil,
          credentials: [String.t()]
        }

  @doc """
  Convert to the provider-neutral tool format for LLM dispatch.

  Matched on shape rather than on this struct: a worker handing an agent its
  own richer tool representation is fine, and core only reads the three
  fields a model needs.
  """
  def to_api_format(%{name: _, description: _, input_schema: _} = tool) do
    %{
      name: tool.name,
      description: tool.description,
      parameters: tool.input_schema
    }
  end
end
