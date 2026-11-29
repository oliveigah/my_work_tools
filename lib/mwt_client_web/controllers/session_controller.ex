defmodule MWTClientWeb.SessionController do
  @moduledoc """
  Signs an identity in and out.

  Unlocking happens here rather than in the LiveView because only a plain
  request can write the session cookie.
  """

  use MWTClientWeb, :controller

  require Logger

  alias MWTClient.Accounts
  alias MWTClient.Preferences
  alias MWTClient.LogFile.Redact
  alias MWTClient.Vault.Store
  alias MWTClientWeb.Session
  alias MWTClientWeb.UserAuth

  def create(conn, %{"user" => %{"username" => username, "password" => password}}) do
    started = System.monotonic_time(:millisecond)

    case Accounts.sign_in(username, password) do
      {:ok, profile, key} ->
        derived = System.monotonic_time(:millisecond)

        case Store.open(profile.username, key) do
          :ok ->
            :ok = Preferences.put("last_username", profile.username)
            opened = System.monotonic_time(:millisecond)

            Logger.info(
              "vault unlocked: key derived in #{derived - started} ms, stores opened in #{opened - derived} ms",
              user: profile.username,
              system: :auth
            )

            conn
            |> renew()
            |> put_session(UserAuth.session_key(), Session.create(profile.username))
            |> redirect(to: ~p"/tools")

          {:error, reason} ->
            # The reason may hold what a store was started with: its key.
            Logger.error("unlocking failed: #{Redact.words(reason)}",
              user: profile.username,
              system: :auth
            )

            redirect(conn, to: ~p"/?#{[username: username, error: "storage_unavailable"]}")
        end

      {:error, reason} ->
        Logger.warning("sign in failed reason=#{reason}",
          user: Accounts.normalize(username),
          system: :auth
        )

        # Reported inline on the form rather than as a toast: it belongs next
        # to the field that caused it, and it should not fade away.
        redirect(conn, to: ~p"/?#{[username: username, error: reason]}")
    end
  end

  def delete(conn, _params) do
    token = get_session(conn, UserAuth.session_key())

    with {:ok, %{username: username}} <- Session.fetch(token) do
      :ok = Store.close(username)
      :ok = Session.delete(token)
      Logger.info("vault locked", user: username, system: :auth)
    end

    conn |> renew() |> redirect(to: ~p"/")
  end

  # A fresh session id on every sign in and out, so a token cannot be fixed
  # in advance.
  defp renew(conn), do: conn |> configure_session(renew: true) |> clear_session()
end
