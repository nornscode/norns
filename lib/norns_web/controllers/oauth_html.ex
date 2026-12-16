defmodule NornsWeb.OAuthHTML do
  @moduledoc "Pages for personal sign-ins (`NornsWeb.OAuthController`)."

  use NornsWeb, :html

  def start(assigns) do
    ~H"""
    <.page title={@page_title}>
      <h1 class="text-xl font-semibold">Connect your <%= @provider %> account</h1>
      <p class="mt-3 text-sm text-gray-600 dark:text-gray-400">
        The <span class="font-medium text-gray-900 dark:text-gray-100"><%= @agent %></span> agent asked
        to use <%= @provider %> for
        <span class="font-medium text-gray-900 dark:text-gray-100"><%= @person %></span>
        <span class="font-mono text-xs">(<%= @person_id %>)</span>.
      </p>
      <p class="mt-3 text-sm text-gray-600 dark:text-gray-400">
        It will act with this account only when it is working for <%= @person %>.
        Only continue if that is you.
      </p>
      <div :if={@scopes != []} class="mt-4 text-xs text-gray-500">
        Access asked for:
        <span :for={s <- @scopes} class="ml-1 inline-block rounded bg-gray-100 dark:bg-gray-800 px-1.5 py-0.5 font-mono"><%= s %></span>
      </div>
      <a href={@go} class="mt-6 inline-block rounded-md bg-gray-900 dark:bg-gray-100 px-4 py-2 text-sm font-medium text-white dark:text-gray-900 hover:opacity-90">
        Continue to <%= @provider %>
      </a>
    </.page>
    """
  end

  def done(assigns) do
    ~H"""
    <.page title={@page_title}>
      <h1 class="text-xl font-semibold"><%= @provider %> connected</h1>
      <p class="mt-3 text-sm text-gray-600 dark:text-gray-400">
        <%= @person %>'s <%= @provider %> account<span :if={@identity}> (<span class="font-medium text-gray-900 dark:text-gray-100"><%= @identity %></span>)</span>
        is connected to the <%= @agent %> agent. You can close this page and go back to the conversation.
      </p>
    </.page>
    """
  end

  def failed(assigns) do
    ~H"""
    <.page title={@page_title}>
      <h1 class="text-xl font-semibold">Couldn't connect</h1>
      <p class="mt-3 text-sm text-gray-600 dark:text-gray-400"><%= @message %></p>
    </.page>
    """
  end

  attr(:title, :string, required: true)
  slot(:inner_block, required: true)

  defp page(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title><%= @title %> · Norns</title>
        <link rel="stylesheet" href="/assets/app.css" />
        <script>
          if (localStorage.getItem("theme") === "dark") document.documentElement.classList.add("dark");
        </script>
      </head>
      <body class="bg-white dark:bg-gray-950 text-gray-900 dark:text-gray-200 min-h-screen">
        <main class="mx-auto max-w-md px-6 py-16">
          <div class="text-xs font-semibold uppercase tracking-wide text-gray-400">Norns</div>
          <div class="mt-4 rounded-lg border border-gray-200 dark:border-gray-800 p-6">
            <%= render_slot(@inner_block) %>
          </div>
        </main>
      </body>
    </html>
    """
  end
end
