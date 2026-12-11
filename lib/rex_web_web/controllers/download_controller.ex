defmodule RexWebWeb.DownloadController do
  @moduledoc """
  Authenticated single-use staged file download endpoint (M15).

  Never exposes raw filesystem paths, never serves inline HTML, and removes
  the staged file immediately after streaming.
  """

  use RexWebWeb, :controller

  alias RexWeb.Transfers.Manager

  def show(conn, %{"token" => token}) when is_binary(token) do
    session_token = conn.assigns[:session_token]

    case Manager.redeem_download(token, session_token || "") do
      {:ok, %{staged_path: path, filename: filename, dir: dir}} ->
        try do
          conn
          |> put_resp_content_type("application/octet-stream")
          |> put_resp_header("content-disposition", ~s(attachment; filename="#{filename}"))
          |> put_resp_header("x-content-type-options", "nosniff")
          |> put_resp_header("cache-control", "no-store")
          |> send_file(200, path)
        after
          _ = File.rm(path)
          if is_binary(dir), do: _ = File.rm_rf(dir)
        end

      {:error, :unauthorized} ->
        conn |> put_status(:forbidden) |> text("Forbidden")

      {:error, _reason} ->
        conn |> put_status(:not_found) |> text("Download token invalid or expired")
    end
  end
end
