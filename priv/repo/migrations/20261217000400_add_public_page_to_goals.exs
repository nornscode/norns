defmodule Norns.Repo.Migrations.AddPublicPageToGoals do
  @moduledoc """
  A goal's public page (`/g/:token`): read-only, for anyone with the link.
  `public_token` is set while the page is on. `public_tools` names the
  tools whose arguments and results the page shows; every other tool shows
  its name only.
  """
  use Ecto.Migration

  def change do
    alter table(:goals) do
      add :public_token, :string
      add :public_tools, {:array, :string}, null: false, default: []
    end

    create unique_index(:goals, [:public_token], where: "public_token IS NOT NULL")
  end
end
