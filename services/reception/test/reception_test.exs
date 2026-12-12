defmodule Reception.RelayTest do
  use ExUnit.Case, async: false
  test "a claimed node ID without its private key cannot authenticate" do
    port = :ranch.get_port(Reception.Endpoint.HTTP)
    {:ok, conn} = :gun.open(~c"127.0.0.1", port, %{protocols: [:http]})
    try do
      {:ok, :http} = :gun.await_up(conn)
      stream = :gun.ws_upgrade(conn, ~c"/reception")
      assert_receive {:gun_upgrade, ^conn, ^stream, ["websocket"], _}, 2000
      assert_receive {:gun_ws, ^conn, ^stream, {:text, challenge}}, 2000
      assert %{"op" => "challenge", "nonce" => nonce} = Jason.decode!(challenge)
      assert byte_size(nonce) == 64
      {public, _private} = :crypto.generate_key(:eddsa, :ed25519)
      :gun.ws_send(conn, stream, {:text, Jason.encode!(%{op: "hello", v: 1,
        id: Base.encode16(public), signature: String.duplicate("0", 128)})})
      assert_receive {:gun_ws, ^conn, ^stream, {:close, 1008, _}}, 2000
    after
      :gun.close(conn)
    end
  end
  test "/reception opens a connection" do
    port = :ranch.get_port(Reception.Endpoint.HTTP)
    for path <- [~c"/reception"] do
      {:ok, conn} = :gun.open(~c"127.0.0.1", port, %{protocols: [:http]})
      try do
        {:ok, :http} = :gun.await_up(conn)
        stream = :gun.ws_upgrade(conn, path)
        assert_receive {:gun_upgrade, ^conn, ^stream, ["websocket"], _}, 2000
        assert_receive {:gun_ws, ^conn, ^stream, {:text, challenge}}, 2000
        assert %{"op" => "challenge"} = Jason.decode!(challenge)
      after
        :gun.close(conn)
      end
    end
  end
  test "mailboxes bind authenticated sender, recipient and session; no offline queue" do
    owner = Base.encode16(:crypto.strong_rand_bytes(32))
    sender = Base.encode16(:crypto.strong_rand_bytes(32))
    cap = Base.encode16(:crypto.strong_rand_bytes(16))
    session = Base.encode16(:crypto.strong_rand_bytes(16))
    :ok = :ba_reception_sessions.attach(owner, self())
    :ok = :ba_reception_sessions.attach(sender, self())
    assert :ok = :ba_reception_sessions.command(owner, self(), %{"op" => "open", "mailbox" => cap, "session" => session})
    envelope = %{"op" => "send", "to" => owner, "mailbox" => cap, "payload" => %{"session" => session, "from" => "forged"}}
    assert :ok = :ba_reception_sessions.command(sender, self(), envelope)
    assert_receive {:reception, %{op: "delivery", from: ^sender, mailbox: ^cap}}
    assert {:error, :unavailable} = :ba_reception_sessions.command(sender, self(), %{envelope | "mailbox" => "wrong"})
    assert {:error, :unavailable} = :ba_reception_sessions.command(sender, self(), %{envelope | "payload" => %{"session" => "wrong"}})
    other = spawn(fn -> receive do :stop -> :ok end end)
    assert {:error, :unauthenticated} = :ba_reception_sessions.command(sender, other, envelope)
    send(other, :stop)
    assert :ok = :ba_reception_sessions.command(owner, self(), %{"op" => "close", "mailbox" => cap})
    assert {:error, :unavailable} = :ba_reception_sessions.command(sender, self(), envelope)
  end

  test "capability lookup samples mailbox advertisements without electing an owner" do
    cap = Base.encode16(:crypto.strong_rand_bytes(16))
    session = Base.encode16(:crypto.strong_rand_bytes(16))
    request = Base.encode16(:crypto.strong_rand_bytes(16))
    client = Base.encode16(:crypto.strong_rand_bytes(32))
    :ok = :ba_reception_sessions.attach(client, self())
    lookup = %{"op" => "lookup", "mailbox" => cap, "session" => session, "request" => request}
    assert :ok = :ba_reception_sessions.command(client, self(), lookup)
    assert_receive {:reception, %{op: "found", request: ^request, owners: []}}
    owners = for _ <- 1..2 do
      id = Base.encode16(:crypto.strong_rand_bytes(32))
      pid = spawn(fn -> receive do :stop -> :ok end end)
      :ok = :ba_reception_sessions.attach(id, pid)
      :ok = :ba_reception_sessions.command(id, pid, %{"op" => "open", "mailbox" => cap, "session" => session})
      {id, pid}
    end
    try do
      assert :ok = :ba_reception_sessions.command(client, self(), lookup)
      assert_receive {:reception, %{op: "found", request: ^request, owners: found}}
      assert Enum.sort(found) == Enum.sort(Enum.map(owners, &elem(&1, 0)))
      {closed, closed_pid} = List.last(owners)
      ref = Process.monitor(closed_pid)
      send(closed_pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^closed_pid, :normal}
      assert :ok = :ba_reception_sessions.command(client, self(), lookup)
      assert_receive {:reception, %{op: "found", request: ^request, owners: after_disconnect}}
      refute closed in after_disconnect
      assert after_disconnect == [elem(hd(owners), 0)]
      # Reauthentication does not resurrect the identity's old advertisements.
      {first, first_pid} = hd(owners)
      :ok = :ba_reception_sessions.attach(first, first_pid)
      assert :ok = :ba_reception_sessions.command(client, self(), lookup)
      assert_receive {:reception, %{op: "found", request: ^request, owners: remaining}}
      assert remaining == []
      assert :ok = :ba_reception_sessions.command(client, self(), %{lookup | "mailbox" => String.duplicate("0", 32)})
      assert_receive {:reception, %{op: "found", request: ^request, owners: []}}
    after
      for {_, pid} <- owners, do: send(pid, :stop)
    end
  end

  test "shutdown advertisements cannot crowd live Devices out of the eight-contact lookup" do
    cap = Base.encode16(:crypto.strong_rand_bytes(16))
    session = Base.encode16(:crypto.strong_rand_bytes(16))
    request = Base.encode16(:crypto.strong_rand_bytes(16))
    client = Base.encode16(:crypto.strong_rand_bytes(32))
    :ok = :ba_reception_sessions.attach(client, self())
    owners = for _ <- 1..32 do
      id = Base.encode16(:crypto.strong_rand_bytes(32))
      pid = spawn(fn -> receive do :stop -> :ok end end)
      :ok = :ba_reception_sessions.attach(id, pid)
      :ok = :ba_reception_sessions.command(id, pid, %{"op" => "open", "mailbox" => cap, "session" => session})
      {id, pid}
    end
    {live, stopped} = Enum.split(owners, 2)
    try do
      for {_, pid} <- stopped do
        ref = Process.monitor(pid)
        send(pid, :stop)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end
      lookup = %{"op" => "lookup", "mailbox" => cap, "session" => session, "request" => request}
      assert :ok = :ba_reception_sessions.command(client, self(), lookup)
      assert_receive {:reception, %{op: "found", request: ^request, owners: found}}
      assert Enum.sort(found) == Enum.sort(Enum.map(live, &elem(&1, 0)))
    after
      for {_, pid} <- owners, do: send(pid, :stop)
    end
  end
  test "with a TURN secret, a Device gets time-limited credentials after ready" do
    Application.put_env(:reception, :turn, %{secret: String.duplicate("s", 32), host: "turn.example", port: 3478, ttl: 600})
    port = :ranch.get_port(Reception.Endpoint.HTTP)
    {:ok, conn} = :gun.open(~c"127.0.0.1", port, %{protocols: [:http]})
    try do
      {:ok, :http} = :gun.await_up(conn)
      stream = :gun.ws_upgrade(conn, ~c"/reception")
      assert_receive {:gun_upgrade, ^conn, ^stream, ["websocket"], _}, 2000
      assert_receive {:gun_ws, ^conn, ^stream, {:text, challenge}}, 2000
      %{"nonce" => nonce} = Jason.decode!(challenge)
      {public, private} = :crypto.generate_key(:eddsa, :ed25519)
      sig = :crypto.sign(:eddsa, :none, "beamaudio-reception/v1:" <> nonce, [private, :ed25519])
      id = Base.encode16(public)
      :gun.ws_send(conn, stream, {:text, Jason.encode!(%{op: "hello", v: 1, id: id, signature: Base.encode16(sig)})})
      assert_receive {:gun_ws, ^conn, ^stream, {:text, ready}}, 2000
      assert %{"op" => "ready", "id" => ^id} = Jason.decode!(ready)
      assert_receive {:gun_ws, ^conn, ^stream, {:text, turn}}, 2000
      assert %{"op" => "turn", "v" => 1, "servers" => [server]} = Jason.decode!(turn)
      assert %{"host" => "turn.example", "port" => 3478, "username" => username, "credential" => credential, "expires" => expires} = server
      assert username == "#{expires}:#{id}"
      assert expires > System.os_time(:second)
      assert credential == Base.encode64(:crypto.mac(:hmac, :sha, String.duplicate("s", 32), username))
    after
      Application.put_env(:reception, :turn, nil)
      :gun.close(conn)
    end
  end
end
