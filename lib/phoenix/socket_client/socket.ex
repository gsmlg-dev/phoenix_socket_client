defmodule Phoenix.SocketClient.Socket do
  @moduledoc """
  The socket process for handling the WebSocket connection.
  """
  use GenServer
  use Phoenix.SocketClient.Privacy

  alias Phoenix.SocketClient.ChannelManager
  alias Phoenix.SocketClient.Message
  alias Phoenix.SocketClient.Router
  alias Phoenix.SocketClient.Telemetry

  import Phoenix.SocketClient, only: [get_state: 2, put_state: 3, get_process_pid: 2]

  @type t :: %__MODULE__{
          sup_pid: pid() | atom(),
          status: :disconnected | :connecting | :connected,
          transport_ref: reference() | nil,
          transport_pid: pid() | nil,
          to_send_r: list(),
          to_send_count: non_neg_integer(),
          connect_start_time: integer() | nil,
          attempt_ref: reference() | nil,
          last_error: atom() | {atom(), integer()} | nil,
          connect_timer: {reference(), reference()} | nil,
          message_processor: pid() | nil,
          max_pending_messages: pos_integer(),
          last_activity: integer() | nil,
          hibernation_enabled: boolean(),
          heartbeat_timer: reference() | nil,
          initial_channels_joined: boolean(),
          codec: module() | nil,
          codec_opts: keyword(),
          pending_pushes: %{reference() => GenServer.from()},
          pending_decodes: %{reference() => {pid() | atom(), Phoenix.SocketClient.Codec.frame()}}
        }

  defstruct sup_pid: nil,
            status: :disconnected,
            transport_ref: nil,
            transport_pid: nil,
            to_send_r: [],
            to_send_count: 0,
            connect_start_time: nil,
            attempt_ref: nil,
            last_error: nil,
            connect_timer: nil,
            message_processor: nil,
            max_pending_messages: 500,
            last_activity: nil,
            hibernation_enabled: true,
            heartbeat_timer: nil,
            initial_channels_joined: false,
            codec: nil,
            codec_opts: [],
            pending_pushes: %{},
            pending_decodes: %{}

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = if Keyword.keyword?(opts), do: opts, else: Enum.into(opts, [])
    registry_name = Keyword.get(opts, :registry_name)
    name = if registry_name, do: {:via, Registry, {registry_name, :socket}}, else: nil
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def format_status(status), do: Phoenix.SocketClient.Privacy.format_status(status)

  @impl true
  @spec init(map()) :: {:ok, t(), {:continue, :post_start}}
  def init(opts) do
    opts = if Keyword.keyword?(opts), do: Enum.into(opts, %{}), else: opts

    sup_pid = Map.get(opts, :sup_pid)
    registry_name = Map.get(opts, :registry_name)
    Process.flag(:trap_exit, true)

    # Get message processor PID
    message_processor =
      case registry_name && Registry.lookup(registry_name, :message_processor) do
        [{pid, _}] -> pid
        _ -> get_process_pid(sup_pid, :message_processor)
      end

    # Configure limits
    max_pending = Map.get(opts, :max_pending_messages, 500)
    hibernation_enabled = Map.get(opts, :hibernation_enabled, true)

    # Set up periodic cleanup
    :timer.send_interval(30_000, :cleanup)

    current_time = System.monotonic_time(:millisecond)
    {codec, codec_opts} = Phoenix.SocketClient.Codec.configuration(Map.to_list(opts))

    {:ok,
     %__MODULE__{
       sup_pid: sup_pid,
       codec: codec,
       codec_opts: codec_opts,
       message_processor: message_processor,
       max_pending_messages: max_pending,
       hibernation_enabled: hibernation_enabled,
       last_activity: current_time
     }, {:continue, :post_start}}
  end

  @impl true
  @spec handle_continue(:post_start, t()) :: {:noreply, t()}
  def handle_continue(:post_start, %{sup_pid: sup_pid} = state) do
    if get_state(sup_pid, :auto_connect) do
      {:noreply, schedule_connect(state, 1_000)}
    else
      {:noreply, state}
    end
  end

  @impl true
  @spec handle_info(:disconnect, t()) :: {:noreply, t()}
  def handle_info(:disconnect, state) do
    current_time = System.monotonic_time(:millisecond)
    new_state = %{state | last_activity: current_time}
    {:noreply, close(:cancelled, cancel_connect_timer(new_state), false)}
  end

  def handle_info({:connect, token}, %{connect_timer: {_timer, token}} = state),
    do: handle_info(:connect, state)

  def handle_info({:connect, _token}, state), do: {:noreply, state}

  @spec handle_info(:connect, t()) :: {:noreply, t()}
  def handle_info(:connect, %{status: status} = state) when status in [:connecting, :connected] do
    {:noreply, state}
  end

  def handle_info(:connect, %{sup_pid: sup_pid} = state) do
    socket_state = Phoenix.SocketClient.get_state(sup_pid)

    case socket_state.url do
      nil ->
        {:noreply, state}

      url ->
        state = cancel_connect_timer(%{state | attempt_ref: make_ref(), last_error: nil})
        transport = socket_state.transport
        transport_opts = socket_state.transport_opts |> Keyword.put(:sender, self())

        # Use telemetry span for connection duration tracking
        Phoenix.SocketClient.Telemetry.span(
          [:phoenix, :socket_client, :connection],
          %{
            socket_ref: Phoenix.SocketClient.get_state(sup_pid, :socket_ref),
            url: url,
            transport: transport,
            transport_opts: transport_opts,
            sup_pid: sup_pid
          },
          fn ->
            case transport.open(url, transport_opts) do
              {:ok, transport_pid} ->
                transport_ref = Process.monitor(transport_pid)

                new_state = %{
                  state
                  | transport_pid: transport_pid,
                    status: :connecting,
                    transport_ref: transport_ref,
                    connect_start_time: System.monotonic_time()
                }

                update_socket_state_status(sup_pid, :connecting)
                {:ok, %{state: new_state, transport_pid: transport_pid}}

              {:error, reason} ->
                Phoenix.SocketClient.Telemetry.connection_error(%{
                  socket_ref: Phoenix.SocketClient.get_state(sup_pid, :socket_ref),
                  url: url,
                  error: reason,
                  transport: transport
                })

                {:error, %{reason: reason}}
            end
          end
        )
        |> case do
          {:ok, %{state: new_state}} ->
            {:noreply, new_state}

          {:error, %{reason: reason}} ->
            {:noreply, close(reason, state)}
        end
    end
  end

  @impl true
  @spec handle_info({:connected, pid()}, t()) :: {:noreply, t()}
  def handle_info(
        {:connected, transport_pid},
        %{
          sup_pid: sup_pid,
          status: :connecting,
          transport_pid: transport_pid,
          connect_start_time: start_time
        } = state
      ) do
    socket_state = Phoenix.SocketClient.get_state(sup_pid)
    socket_ref = Phoenix.SocketClient.get_state(sup_pid, :socket_ref)

    # Emit connection established stop event with duration
    if start_time do
      duration = System.monotonic_time() - start_time

      Phoenix.SocketClient.Telemetry.connection_established_stop(%{
        socket_ref: socket_ref,
        url: socket_state.url,
        transport_pid: transport_pid,
        duration: duration,
        status: :connected
      })

      Phoenix.SocketClient.Telemetry.socket_connection_duration(
        self(),
        socket_state.url,
        duration
      )
    else
      Phoenix.SocketClient.Telemetry.connection_established_stop(%{
        socket_ref: socket_ref,
        url: socket_state.url,
        transport_pid: transport_pid,
        status: :connected
      })
    end

    # Publish the connection before channel joins call back into the socket.
    put_state(sup_pid, :reconnecting, false)
    update_socket_state_status(sup_pid, :connected)

    unless state.initial_channels_joined, do: join_initial_channels(sup_pid)
    rejoin_channels(sup_pid)

    # Start heartbeat timer
    heartbeat_interval = get_state(sup_pid, :heartbeat_interval) || 30_000
    heartbeat_timer = Process.send_after(self(), :heartbeat, heartbeat_interval)

    new_state = %{
      state
      | status: :connected,
        last_error: nil,
        transport_pid: transport_pid,
        initial_channels_joined: true,
        heartbeat_timer: heartbeat_timer
    }

    case get_process_pid(sup_pid, :socket_state) do
      nil -> :ok
      state_pid -> Phoenix.SocketClient.Agent.update_connect_time(state_pid)
    end

    # Start tracking connection duration from establishment
    Phoenix.SocketClient.Telemetry.connection_established_start(%{
      socket_ref: socket_ref,
      url: socket_state.url,
      transport_pid: transport_pid,
      established_time: System.monotonic_time()
    })

    {:noreply, new_state}
  end

  def handle_info({:connected, _transport_pid}, state), do: {:noreply, state}

  @impl true
  @spec handle_info({:disconnected, any(), pid()}, t()) :: {:noreply, t()}
  def handle_info(
        {:disconnected, reason, transport_pid},
        %{sup_pid: sup_pid, transport_pid: transport_pid} = state
      ) do
    url = get_state(sup_pid, :url)
    socket_ref = Phoenix.SocketClient.get_state(sup_pid, :socket_ref)

    # Emit connection established stop event when connection ends
    Phoenix.SocketClient.Telemetry.connection_established_stop(%{
      socket_ref: socket_ref,
      url: url,
      reason: reason,
      status: :disconnected
    })

    {:noreply, close(reason, state)}
  end

  def handle_info({:disconnected, _reason, _transport_pid}, state), do: {:noreply, state}

  @impl true
  def handle_info({:receive, message, transport_pid}, %{transport_pid: transport_pid} = state) do
    {:noreply, transport_receive({:text, message}, state)}
  end

  def handle_info(
        {:receive_binary, message, transport_pid},
        %{transport_pid: transport_pid} = state
      ) do
    {:noreply, transport_receive({:binary, message}, state)}
  end

  def handle_info({tag, _message, _transport_pid}, state) when tag in [:receive, :receive_binary],
    do: {:noreply, state}

  # Keep the legacy custom transport message interface.
  def handle_info({:receive, message}, state) do
    {:noreply, transport_receive({:text, message}, state)}
  end

  def handle_info({:receive_binary, message}, state) do
    {:noreply, transport_receive({:binary, message}, state)}
  end

  @impl true
  @spec handle_info(:flush, t()) :: {:noreply, t()}
  def handle_info(:flush, state), do: {:noreply, state}

  @spec handle_info(:heartbeat, t()) :: {:noreply, t()}
  def handle_info(:heartbeat, %{sup_pid: sup_pid, status: :connected} = state) do
    heartbeat_msg = %Message{
      topic: "phoenix",
      event: "heartbeat",
      payload: %{},
      ref: Message.generate_ref()
    }

    state = transport_send(heartbeat_msg, state)

    # Schedule next heartbeat
    heartbeat_interval = get_state(sup_pid, :heartbeat_interval) || 30_000
    heartbeat_timer = Process.send_after(self(), :heartbeat, heartbeat_interval)

    {:noreply, %{state | heartbeat_timer: heartbeat_timer}}
  end

  def handle_info(:heartbeat, state) do
    # Not connected, ignore heartbeat
    {:noreply, %{state | heartbeat_timer: nil}}
  end

  @spec handle_info(Message.t(), t()) :: {:noreply, t()}
  def handle_info(%Message{} = message, %{sup_pid: sup_pid} = state) do
    # Handle message structs that might be sent directly using optimized routing
    socket_state = Phoenix.SocketClient.get_state(sup_pid)
    route_cache_pid = get_process_pid(sup_pid, :route_cache)

    routing_opts = [
      cache_pid: route_cache_pid,
      registry_name: socket_state.registry_name,
      use_cache: true,
      cache_on_hit: true
    ]

    case Router.route_message(message.topic, routing_opts) do
      {:ok, pid} -> send(pid, message)
      :error -> :noop
    end

    current_time = System.monotonic_time(:millisecond)
    new_state = %{state | last_activity: current_time}
    {:noreply, new_state}
  end

  @impl true
  @spec handle_info({:closed, any(), pid()}, t()) :: {:noreply, t()}
  def handle_info({:closed, reason, transport_pid}, %{transport_pid: transport_pid} = state) do
    {:noreply, close(reason, state)}
  end

  def handle_info({:closed, _reason, _transport_pid}, state), do: {:noreply, state}

  def handle_info({:encode_result, ref, result}, state) do
    case List.keytake(state.to_send_r, ref, 0) do
      {{^ref, message}, remaining} ->
        {from, pending_pushes} = Map.pop(state.pending_pushes, ref)

        case result do
          {:ok, frame} ->
            send_frame(state.transport_pid, frame)
            if from, do: GenServer.reply(from, message)

          {:error, reason} ->
            if from, do: GenServer.reply(from, {:error, reason})
            codec_error(:encode, reason)
        end

        {:noreply,
         %{
           state
           | to_send_r: remaining,
             to_send_count: length(remaining),
             pending_pushes: pending_pushes
         }}

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  @spec handle_info({:decode_result, reference(), {:ok, Message.t()}}, t()) :: {:noreply, t()}
  def handle_info({:decode_result, ref, {:ok, decoded_message}}, state) do
    # Get the original decode context
    case Map.fetch(state.pending_decodes, ref) do
      {:ok, {sup_pid, _raw_message}} ->
        # Route the decoded message
        socket_state = Phoenix.SocketClient.get_state(sup_pid)

        case Registry.lookup(socket_state.registry_name, decoded_message.topic) do
          [{pid, _}] -> send(pid, decoded_message)
          [] -> :noop
        end

        new_state = %{state | pending_decodes: Map.delete(state.pending_decodes, ref)}
        {:noreply, new_state}

      :error ->
        # No pending decode found
        {:noreply, state}
    end
  end

  def handle_info({:decode_result, ref, {:error, reason}}, state) do
    if Map.has_key?(state.pending_decodes, ref) do
      codec_error(:decode, reason)
      {:noreply, close({:protocol_error, :decode}, state, false)}
    else
      {:noreply, state}
    end
  end

  @impl true
  @spec handle_info(:cleanup, t()) :: {:noreply, t()}
  def handle_info(:cleanup, state) do
    # Clean up stale pending messages (older than 30 seconds)
    current_time = System.monotonic_time(:millisecond)
    max_age = 30_000

    # Clean up stale pending decodes from state
    cleaned_pending_decodes =
      state.pending_decodes
      |> Enum.reject(fn {_ref, {sup_pid, _raw_message}} ->
        case get_state(sup_pid, :connect_time) do
          nil -> true
          connect_time -> current_time - connect_time > max_age
        end
      end)
      |> Map.new()

    # Limit queue size by dropping oldest messages if needed
    {final_to_send, final_count} =
      if state.to_send_count > state.max_pending_messages do
        {Enum.take(state.to_send_r, state.max_pending_messages), state.max_pending_messages}
      else
        {state.to_send_r, state.to_send_count}
      end

    trimmed_count = state.to_send_count - final_count

    if trimmed_count > 0 do
      Telemetry.execute(
        [:phoenix_socket_client, :socket, :cleanup],
        %{
          trimmed_messages: trimmed_count,
          remaining_messages: final_count
        },
        %{}
      )
    end

    new_state = %{
      state
      | to_send_r: final_to_send,
        to_send_count: final_count,
        pending_decodes: cleaned_pending_decodes
    }

    {:noreply, new_state}
  end

  @impl true
  @spec handle_info({:DOWN, reference(), :process, pid(), any()}, t()) :: {:noreply, t()}
  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{sup_pid: _sup_pid, transport_ref: transport_ref, transport_pid: _transport_pid} = state
      ) do
    if ref == transport_ref do
      {:noreply, close(reason, state)}
    else
      {:noreply, state}
    end
  end

  @impl true
  @spec handle_info({:EXIT, pid(), any()}, t()) :: {:noreply, t()}
  def handle_info(
        {:EXIT, transport_pid, reason},
        %{transport_pid: transport_pid} = state
      ) do
    {:noreply, close(reason, state)}
  end

  def handle_info({:EXIT, _from_pid, _reason}, state), do: {:noreply, state}

  @impl true
  @spec handle_info(:hibernate_request, t()) :: {:noreply, t()}
  def handle_info(:hibernate_request, %{hibernation_enabled: false} = state) do
    # Hibernation disabled, ignore request
    {:noreply, state}
  end

  def handle_info(:hibernate_request, state) do
    # Only hibernate if disconnected and no pending messages
    if state.status == :disconnected and Enum.empty?(state.to_send_r) do
      # Emit hibernation telemetry event
      Phoenix.SocketClient.Telemetry.optimization(:hibernation, %{
        socket_ref: Phoenix.SocketClient.get_state(state.sup_pid, :socket_ref),
        status: state.status,
        pending_messages: state.to_send_count,
        reason: :idle_hibernation
      })

      {:noreply, state, :hibernate}
    else
      # Not safe to hibernate right now
      Phoenix.SocketClient.Telemetry.optimization(:hibernation_skipped, %{
        socket_ref: Phoenix.SocketClient.get_state(state.sup_pid, :socket_ref),
        status: state.status,
        pending_messages: state.to_send_count,
        reason: :not_safe_to_hibernate
      })

      {:noreply, state}
    end
  end

  @impl true
  @spec terminate(any(), t()) :: :ok
  def terminate(_reason, _state) do
    :ok
  end

  @impl true
  @spec handle_call(:get_status, GenServer.from(), t()) ::
          {:reply, :connected | :connecting | :disconnected, t()}
  def handle_call(:get_status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:connection_info, _from, state) do
    {:reply, Map.take(state, [:attempt_ref, :status, :last_error]), state}
  end

  @impl true
  @spec handle_call(:get_state, GenServer.from(), t()) :: {:reply, t(), t()}
  def handle_call(:get_state, _from, state) do
    {:reply, state, state}
  end

  @impl true
  @spec handle_call({:push_message, Message.t()}, GenServer.from(), t()) ::
          {:reply, Message.t() | {:error, term()}, t()} | {:noreply, t()}
  def handle_call({:push_message, message}, from, state) do
    case enqueue_encode(message, state) do
      {:ok, ref, state} ->
        {:noreply, %{state | pending_pushes: Map.put(state.pending_pushes, ref, from)}}

      {:sent, state} ->
        {:reply, message, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp transport_receive(frame, %{sup_pid: sup_pid} = state) do
    message_processor = get_process_pid(sup_pid, :message_processor)

    if message_processor do
      ref = make_ref()

      case Phoenix.SocketClient.MessageProcessor.decode(message_processor, frame, self(), ref) do
        :ok ->
          %{state | pending_decodes: Map.put(state.pending_decodes, ref, {sup_pid, frame})}

        {:error, reason} ->
          codec_error(:decode, reason)
          close({:protocol_error, :decode}, state, false)
      end
    else
      socket_state = Phoenix.SocketClient.get_state(sup_pid)
      {codec, opts} = codec_configuration(state)

      case Phoenix.SocketClient.Codec.decode(codec, frame, opts) do
        {:ok, decoded} ->
          case Registry.lookup(socket_state.registry_name, decoded.topic) do
            [{pid, _}] -> send(pid, decoded)
            [] -> :noop
          end

          state

        {:error, reason} ->
          codec_error(:decode, reason)
          close({:protocol_error, :decode}, state, false)
      end
    end
  end

  defp transport_send(message, state) do
    case enqueue_encode(message, state) do
      {:ok, _ref, state} ->
        state

      {:sent, state} ->
        state

      {:error, reason, state} ->
        codec_error(:encode, reason)
        state
    end
  end

  defp enqueue_encode(_message, %{transport_pid: nil} = state),
    do: {:error, :not_connected, state}

  defp enqueue_encode(_message, %{to_send_count: count, max_pending_messages: max} = state)
       when count >= max,
       do: {:error, :queue_full, state}

  defp enqueue_encode(message, %{message_processor: cached} = state) when is_pid(cached) do
    processor =
      if Process.alive?(cached),
        do: cached,
        else: get_process_pid(state.sup_pid, :message_processor)

    state = %{state | message_processor: processor}

    if processor,
      do: enqueue_processor(message, state),
      else: enqueue_encode(message, state)
  end

  defp enqueue_encode(message, state) do
    {codec, opts} = codec_configuration(state)

    case Phoenix.SocketClient.Codec.encode(codec, message, opts) do
      {:ok, frame} ->
        send_frame(state.transport_pid, frame)
        {:sent, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Refresh only before admission. An enqueue error is returned without replay.
  defp enqueue_processor(message, %{message_processor: processor} = state) do
    ref = make_ref()

    case Phoenix.SocketClient.MessageProcessor.encode(processor, message, self(), ref) do
      :ok ->
        {:ok, ref,
         %{
           state
           | to_send_r: [{ref, message} | state.to_send_r],
             to_send_count: state.to_send_count + 1
         }}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp codec_configuration(%{codec: nil, sup_pid: sup_pid}) do
    socket_state = Phoenix.SocketClient.get_state(sup_pid)

    Phoenix.SocketClient.Codec.configuration(
      codec: socket_state.codec,
      codec_opts: socket_state.codec_opts,
      serializer: socket_state.serializer,
      json_library: socket_state.json_library
    )
  end

  defp codec_configuration(state), do: {state.codec, state.codec_opts}

  # Preserve text transport consumers while carrying explicit binary frames.
  defp send_frame(pid, payload) when is_pid(pid) and is_binary(payload),
    do: send(pid, {:send, payload})

  defp send_frame(pid, {:text, payload}) when is_pid(pid), do: send(pid, {:send, payload})

  defp send_frame(pid, {:binary, _payload} = frame) when is_pid(pid),
    do: send(pid, {:send, frame})

  defp send_frame(_pid, _frame), do: :ok

  defp codec_error(operation, reason) do
    Telemetry.execute([:phoenix_socket_client, :codec, :error], %{count: 1}, %{
      operation: operation,
      error: reason
    })
  end

  defp rejoin_channels(sup_pid) do
    joined_channels = get_state(sup_pid, :joined_channels)

    for {topic, %{status: :rejoining}} <- joined_channels do
      Task.start(__MODULE__, :rejoin_channel, [sup_pid, topic])
    end
  end

  @doc false
  def rejoin_channel(sup_pid, topic) do
    case get_state(sup_pid, :joined_channels)[topic] do
      %{status: :rejoining, params: params} ->
        Phoenix.SocketClient.Channel.join(sup_pid, topic, params)

      _ ->
        :ok
    end
  end

  defp join_initial_channels(sup_pid) do
    join_channels = get_state(sup_pid, :join_channels)

    for topic <- join_channels do
      Task.start(Phoenix.SocketClient.Channel, :join, [sup_pid, topic])
    end
  end

  defp close(reason, %__MODULE__{sup_pid: sup_pid} = state, reconnect? \\ true) do
    # Cancel heartbeat timer if active
    if state.heartbeat_timer do
      Process.cancel_timer(state.heartbeat_timer)
    end

    socket_state = Phoenix.SocketClient.get_state(sup_pid)
    socket_ref = Phoenix.SocketClient.get_state(sup_pid, :socket_ref)

    # Update socket state status
    update_socket_state_status(sup_pid, :disconnected)

    # Keep subscription intent separate from the processes being shut down.
    joined_channels = (socket_state && socket_state.joined_channels) || %{}

    for {topic, %{status: status, pid: pid, params: params}} <- joined_channels,
        status in [:joined, :joining] do
      Phoenix.SocketClient.update_channel_status(sup_pid, pid, topic, :rejoining, params)
    end

    case get_process_pid(sup_pid, :channel_manager) do
      nil -> :ok
      cm_pid -> ChannelManager.terminate(cm_pid)
    end

    close_transport(socket_state, state)

    Enum.each(state.pending_pushes, fn {_ref, from} ->
      GenServer.reply(from, {:error, :disconnected})
    end)

    state = %__MODULE__{
      state
      | to_send_r: [],
        to_send_count: 0,
        pending_pushes: %{},
        pending_decodes: %{},
        status: :disconnected,
        last_error: connection_error(reason),
        heartbeat_timer: nil,
        transport_pid: nil,
        transport_ref: nil,
        connect_start_time: nil
    }

    # Guard against nil socket_state when Agent is already down during shutdown
    if reconnect? && socket_state && socket_state.reconnect do
      put_state(sup_pid, :reconnecting, true)

      # Emit reconnection attempt event
      Phoenix.SocketClient.Telemetry.reconnection_attempt(%{
        socket_ref: socket_ref,
        url: socket_state.url,
        attempt: 1,
        reason: reason
      })

      schedule_connect(state, socket_state.reconnect_interval)
    else
      put_state(sup_pid, :reconnecting, false)
      state
    end
  end

  defp schedule_connect(state, interval) do
    state = cancel_connect_timer(state)
    token = make_ref()
    timer = Process.send_after(self(), {:connect, token}, interval)
    %{state | connect_timer: {timer, token}}
  end

  defp cancel_connect_timer(%{connect_timer: nil} = state), do: state

  defp cancel_connect_timer(%{connect_timer: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    %{state | connect_timer: nil}
  end

  defp connection_error({:unexpected_status, status}) when is_integer(status),
    do: {:unexpected_status, status}

  defp connection_error({:closed, code, _private_reason, _clean?}) when is_integer(code),
    do: {:closed, code}

  defp connection_error({:error, reason}), do: connection_error(reason)
  defp connection_error(reason) when is_atom(reason), do: reason
  defp connection_error({category, _private_detail}) when is_atom(category), do: category
  defp connection_error(_private_reason), do: :transport_error

  defp close_transport(%{transport: transport}, %{
         transport_pid: transport_pid,
         transport_ref: ref
       })
       when is_pid(transport_pid) do
    if ref, do: Process.demonitor(ref, [:flush])
    transport.close(transport_pid)
  end

  defp close_transport(_socket_state, _state), do: :ok

  defp update_socket_state_status(sup_pid, new_status) do
    old_status = get_state(sup_pid, :status)
    url = get_state(sup_pid, :url)
    socket_ref = Phoenix.SocketClient.get_state(sup_pid, :socket_ref)

    # Emit status change event for monitoring
    Phoenix.SocketClient.Telemetry.emit_event(
      [:phoenix, :socket_client, :socket, :status_change],
      %{system_time: System.system_time()},
      %{
        socket_ref: socket_ref,
        url: url,
        old_status: old_status,
        new_status: new_status
      }
    )

    put_state(sup_pid, :status, new_status)
  end
end
