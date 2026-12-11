defmodule Phoenix.SocketClient.CodecTest do
  use ExUnit.Case, async: false

  alias Phoenix.SocketClient, as: Client
  alias Phoenix.SocketClient.{Channel, Codec, Message, MessageProcessor, Socket}
  alias Phoenix.SocketClientTest.BinaryCodec

  setup do
    Process.register(self(), :binary_codec_observer)
    :ok
  end

  for sync_mode <- [true, false] do
    @sync_mode sync_mode

    test "binary opcode carries joins, pushes, broadcast, heartbeat and leave with sync_mode=#{sync_mode}" do
      root = start_client(sync_mode: @sync_mode, heartbeat_interval: 50)
      assert :ok = Client.connect(root)
      assert eventually(fn -> Client.connected?(root) end)
      bytes = <<0, 255, 131, 80, "YWJj">>

      assert {:ok, %{"bytes" => ^bytes}, channel} =
               Channel.join(root, "rooms:reply", %{"bytes" => bytes})

      assert_receive {:server_decoded, :binary, join_wire, %{event: "phx_join", ref: join_ref}}

      assert [^join_ref, ^join_ref, "rooms:reply", "phx_join", %{"bytes" => ^bytes}] =
               :erlang.binary_to_term(join_wire, [:safe])

      assert_receive {:server_encoded, :binary, _wire, [^join_ref, ^join_ref, _, "phx_reply", _]}
      assert {:ok, %{"bytes" => ^bytes}} = Channel.push(channel, "new:msg", %{"bytes" => bytes})
      assert_receive %{"bytes" => ^bytes}
      assert_receive {:client_decoded, %Message{event: "new:msg", ref: nil, join_ref: nil}}
      assert :ok = Channel.push_async(channel, "new:msg", %{"async" => bytes})
      assert_receive %{"async" => ^bytes}

      assert_receive {:server_decoded, :binary, _,
                      %{event: "heartbeat", topic: "phoenix", ref: ref}}

      assert_receive {:client_decoded, %Message{event: "phx_reply", topic: "phoenix", ref: ^ref}}
      assert :ok = Channel.leave(channel)
      assert_receive {:server_decoded, :binary, _, %{event: "phx_leave"}}
      assert Client.get_state(root, :codec) == BinaryCodec
    end
  end

  test "sync and async push report encoding errors and leave the channel usable" do
    root = connected_client([])
    assert {:ok, %{}, channel} = Channel.join(root, "rooms:reply")
    assert {:error, :message_too_large} = Channel.push(channel, "encode_error", %{})
    assert {:error, {:codec_exception, RuntimeError}} = Channel.push(channel, "encode_raise", %{})
    assert :ok = Channel.push_async(channel, "encode_error", %{})
    assert_receive {:socket_client_push_error, ^channel, "encode_error", :message_too_large}
    assert {:ok, %{ping: "pong"}} = Channel.push(channel, "ping", %{})
    socket = Client.get_process_pid(root, :socket)
    assert %{to_send_count: 0, pending_pushes: pending} = :sys.get_state(socket)
    assert pending == %{}
  end

  test "processor timeouts reach sync and async callers and expired pushes are never sent" do
    root = connected_client([])
    assert {:ok, %{}, channel} = Channel.join(root, "rooms:reply")
    processor = Client.get_process_pid(root, :message_processor)
    :sys.suspend(processor)

    try do
      assert {:error, :processor_timeout} = Channel.push(channel, "new:msg", %{})
      assert :ok = Channel.push_async(channel, "new:msg", %{})
      assert_receive {:socket_client_push_error, ^channel, "new:msg", :processor_timeout}, 2_000
    after
      :sys.resume(processor)
    end

    # A round trip also waits for the two earlier codec callbacks to complete.
    assert {:ok, %{ping: "pong"}} = Channel.push(channel, "ping", %{})
    refute_received {:server_decoded, :binary, _, %{event: "new:msg"}}
    assert Process.alive?(Client.get_process_pid(root, :socket))
  end

  test "legacy helper and cast forms report failures to the join owner" do
    root = connected_client([])
    assert {:ok, %{}, channel} = Channel.join(root, "rooms:reply")
    state = :sys.get_state(channel)

    assert {:noreply, ^state} =
             Phoenix.SocketClient.Channel.Helpers.handle_push_cast({"encode_error", %{}}, state)

    caller = self()
    assert_receive {:socket_client_push_error, ^caller, "encode_error", :message_too_large}
    assert :ok = GenServer.cast(channel, {:push, "encode_error", %{}})
    assert_receive {:socket_client_push_error, ^channel, "encode_error", :message_too_large}
  end

  test "join errors are returned before waiting for a server reply" do
    root = connected_client(codec_opts: [observer: self()])

    assert {:error, :message_too_large} = Channel.join(root, "rooms:reply", %{"reject" => true})

    assert Process.alive?(Client.get_process_pid(root, :socket))
  end

  test "server channel error and close use the same binary codec" do
    root = connected_client([])
    assert {:ok, %{}, channel} = Channel.join(root, "rooms:reply")
    assert :ok = Channel.push_async(channel, "stop", %{})
    assert_receive {:client_decoded, %Message{event: "phx_close"}}
    assert :ok = Channel.leave(channel)
    assert {:ok, %{}, next} = Channel.join(root, "rooms:reply")
    assert :ok = Channel.push_async(next, "boom", %{})
    assert_receive {:client_decoded, %Message{event: "phx_error"}}
  end

  test "socket propagates processor admission errors for sync and async calls" do
    root = connected_client([])
    assert {:ok, %{}, channel} = Channel.join(root, "rooms:reply")
    processor = Client.get_process_pid(root, :message_processor)
    :sys.replace_state(processor, &%{&1 | sync_mode: false, max_queue_size: 0})
    assert {:error, :queue_full} = Channel.push(channel, "new:msg", %{})
    assert :ok = Channel.push_async(channel, "new:msg", %{})
    assert_receive {:socket_client_push_error, ^channel, "new:msg", :queue_full}
  end

  test "disconnect discards pending encodes and ignores their late completion" do
    root = connected_client(sync_mode: false, batch_interval: 100)
    socket = Client.get_process_pid(root, :socket)
    task = Task.async(fn -> Client.push(root, Message.push("rooms:reply", "new:msg", %{})) end)
    assert eventually(fn -> :sys.get_state(socket).to_send_count == 1 end)
    assert :ok = Client.disconnect(root)
    assert {:error, :disconnected} = Task.await(task)
    Process.sleep(120)
    assert %{to_send_count: 0, pending_pushes: pending} = :sys.get_state(socket)
    assert pending == %{}
    refute_receive {:server_decoded, :binary, _, %{event: "new:msg"}}, 50
  end

  test "default JSON codec honors json_library and rejects binary opcodes" do
    message = Message.push("test:default", "event", %{"key" => "value"})
    {codec, opts} = Codec.configuration(json_library: Jason)
    assert codec == Codec.JSON
    assert {:ok, {:text, wire}} = Codec.encode(codec, message, opts)
    assert {:ok, ^message} = Codec.decode(codec, {:text, wire}, opts)
    assert {:error, :unsupported_opcode} = Codec.decode(codec, {:binary, wire}, opts)
  end

  test "default MessageProcessor.encode keeps its public JSON binary result" do
    processor = start_supervised!({MessageProcessor, [json_library: Jason]})
    ref = make_ref()
    message = Message.push("room", "ping", %{})
    assert :ok = MessageProcessor.encode(processor, message, self(), ref)
    assert_receive {:encode_result, ^ref, {:ok, json}}
    assert is_binary(json)
    assert [_, _, "room", "ping", %{}] = Jason.decode!(json)
  end

  test "fallback send and receive use the configured codec" do
    root = start_client([])
    state = %Socket{sup_pid: root, status: :connected, transport_pid: self()}
    assert {:noreply, next} = Socket.handle_info(:heartbeat, state)
    Process.cancel_timer(next.heartbeat_timer)
    assert_receive {:send, {:binary, wire}}
    assert [nil, _, "phoenix", "heartbeat", %{}] = :erlang.binary_to_term(wire, [:safe])

    registry = Client.get_state(root, :registry_name)
    {:ok, _} = Registry.register(registry, "test:fallback", nil)
    processor = Client.get_process_pid(root, :message_processor)
    :ok = Supervisor.terminate_child(root, :message_processor)
    refute Process.alive?(processor)
    inbound = :erlang.term_to_binary(["j", "r", "test:fallback", "event", %{"data" => <<255>>}])
    assert {:noreply, _} = Socket.handle_info({:receive_binary, inbound, self()}, state)
    assert_receive %Message{topic: "test:fallback", payload: %{"data" => <<255>>}}
  end

  test "stale transport and encoding completions cannot affect a later connection" do
    root = connected_client([])
    socket = Client.get_process_pid(root, :socket)
    original = :sys.get_state(socket)
    stale = spawn(fn -> :ok end)
    send(socket, {:receive_binary, <<"invalid">>, stale})
    send(socket, {:encode_result, make_ref(), {:error, :message_too_large}})
    assert %{status: :connected, to_send_count: 0} = :sys.get_state(socket)
    assert :sys.get_state(socket).attempt_ref == original.attempt_ref
  end

  test "decoding failure closes only the current connection with a bounded error" do
    root = connected_client([])
    socket = Client.get_process_pid(root, :socket)
    transport = :sys.get_state(socket).transport_pid
    send(socket, {:receive, "unexpected text", transport})
    assert eventually(fn -> not Client.connected?(root) end)
    assert %{last_error: :protocol_error, status: :disconnected} = Client.connection_info(root)
    assert Process.alive?(socket)
  end

  test "processor rejects queue admission without pretending it encoded a message" do
    processor =
      start_supervised!(
        {MessageProcessor, [codec: BinaryCodec, sync_mode: false, max_queue_size: 0]}
      )

    assert {:error, :queue_full} = MessageProcessor.encode(processor, Message.push("t", "e", %{}))
    refute_receive {:encode_result, _, _}, 50
  end

  defp connected_client(opts) do
    root = start_client(opts)
    assert :ok = Client.connect(root)
    assert eventually(fn -> Client.connected?(root) end)
    root
  end

  defp start_client(opts) do
    port = Application.fetch_env!(:phoenix_socket_client_test, :port)

    start_supervised!(
      {Client,
       Keyword.merge(
         [
           name: :"binary_codec_#{System.unique_integer([:positive])}",
           url: "ws://127.0.0.1:#{port}/ws/binary/websocket",
           vsn: "3.0.0",
           codec: BinaryCodec,
           codec_opts: [observer: self()],
           auto_connect: false,
           reconnect: false,
           heartbeat_interval: 30_000
         ],
         opts
       )}
    )
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(fun, 0), do: fun.()

  defp eventually(fun, attempts) do
    if fun.() do
      true
    else
      Process.sleep(10)
      eventually(fun, attempts - 1)
    end
  end
end
