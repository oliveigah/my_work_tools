defmodule MWTClientWeb.RuntimeSettingsHelpers do
  @moduledoc """
  Applying the Settings page's Runtime tab as you do: Apply, which lists
  the changes by when each applies, then Apply in that list.
  """
  import ExUnit.Assertions
  import Phoenix.LiveViewTest

  @doc "Submits the Runtime tab's form with `params`, then confirms its list of changes."
  def apply_runtime(view, params \\ []) do
    view |> form("#runtime-form", params) |> render_submit()
    assert has_element?(view, "#runtime-review")
    view |> element("#runtime-review-apply") |> render_click()
  end
end
