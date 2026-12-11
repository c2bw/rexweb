defmodule RexWeb.AuthTest do
  use ExUnit.Case, async: false

  alias RexWeb.Auth

  setup do
    password = "test-operator-secret-#{System.unique_integer([:positive])}"
    hash = Auth.hash_password(password)
    prev_hash = Application.get_env(:rex_web, :operator_password_hash)
    prev_user = Application.get_env(:rex_web, :operator_username)

    Application.put_env(:rex_web, :operator_username, "operator")
    Application.put_env(:rex_web, :operator_password_hash, hash)

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, prev_hash)
      Application.put_env(:rex_web, :operator_username, prev_user)
    end)

    %{password: password, hash: hash}
  end

  test "PBKDF2-SHA256 hash and verify", %{password: password, hash: hash} do
    assert String.starts_with?(hash, "pbkdf2_sha256$")
    assert Auth.verify_password(password, hash)
    refute Auth.verify_password("wrong", hash)
    refute Auth.verify_password(password, nil)
    refute Auth.verify_password(password, "")
  end

  test "authenticates valid operator, rejects invalid, and rate limits", %{password: password} do
    rate_key = "ip-#{System.unique_integer([:positive])}"
    assert {:ok, token} = Auth.authenticate("operator", password, rate_key)
    assert Auth.valid_session?(token)

    bad_key = "bad-ip-#{System.unique_integer([:positive])}"

    for _ <- 1..10 do
      assert {:error, :invalid_credentials} = Auth.authenticate("operator", "wrong", bad_key)
    end

    assert {:error, :rate_limited} = Auth.authenticate("operator", password, bad_key)
  end

  test "issues single-use grant, rejects replay, and revokes sockets on logout", %{
    password: password
  } do
    {:ok, token} =
      Auth.authenticate("operator", password, "grant-ip-#{System.unique_integer([:positive])}")

    {:ok, %{grant: grant, generation: gen}} =
      Auth.issue_grant(token, %{rex_session_id: "session:1", block_id: "block:1", writable: true})

    assert is_binary(grant)
    assert is_integer(gen)

    # Wrong session token cannot redeem
    assert {:error, :unauthorized} = Auth.redeem_grant("wrong-token", grant, self())

    # First redemption succeeds
    assert {:ok, redeemed} = Auth.redeem_grant(token, grant, self())
    assert redeemed.rex_session_id == "session:1"
    assert redeemed.block_id == "block:1"

    # Replay fails
    assert {:error, :invalid_grant} = Auth.redeem_grant(token, grant, self())

    # Logout revokes session and sends :session_revoked to active socket pid
    assert :ok = Auth.revoke_session(token)
    refute Auth.valid_session?(token)
    assert_receive :session_revoked
  end

  test "enforces one-writer pane lease and explicit takeover", %{password: password} do
    {:ok, token} =
      Auth.authenticate("operator", password, "lease-ip-#{System.unique_integer([:positive])}")

    parent = self()

    writer1 =
      spawn(fn ->
        receive do
          :writer_lease_revoked -> send(parent, :writer1_demoted)
        end
      end)

    writer2 =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    {:ok, %{grant: g1}} = Auth.issue_grant(token, %{rex_session_id: "s:lease", block_id: "b:1"})
    assert {:ok, %{writable: true}} = Auth.redeem_grant(token, g1, writer1)

    # Second viewer without takeover gets read-only
    {:ok, %{grant: g2}} = Auth.issue_grant(token, %{rex_session_id: "s:lease", block_id: "b:1"})
    assert {:ok, %{writable: false}} = Auth.redeem_grant(token, g2, writer2)

    # Explicit takeover transfers write lease and demotes writer1
    {:ok, %{grant: g3}} =
      Auth.issue_grant(token, %{rex_session_id: "s:lease", block_id: "b:1", takeover: true})

    assert {:ok, %{writable: true}} = Auth.redeem_grant(token, g3, writer2)
    assert_receive :writer1_demoted

    send(writer2, :stop)
  end

  test "operator session expiry revokes sockets and grants", %{password: password} do
    previous_limits = Application.get_env(:rex_web, :limits)
    Application.put_env(:rex_web, :limits, %{operator_session_ttl_ms: 750})

    on_exit(fn ->
      if previous_limits,
        do: Application.put_env(:rex_web, :limits, previous_limits),
        else: Application.delete_env(:rex_web, :limits)
    end)

    assert {:ok, token} = Auth.authenticate("operator", password, "expiry-test")
    attrs = %{rex_session_id: "s:expire", block_id: "b:expire"}
    assert {:ok, %{grant: grant}} = Auth.issue_grant(token, attrs)
    assert {:ok, %{writable: true}} = Auth.redeem_grant(token, grant, self())
    assert Auth.writable_socket?(token, self())
    assert_receive :session_revoked, 2_000
    refute Auth.valid_session?(token)
    refute Auth.writable_socket?(token, self())
    assert {:error, :unauthorized} = Auth.issue_grant(token, attrs)
  end
end
