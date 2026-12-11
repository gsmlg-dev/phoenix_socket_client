defmodule Phoenix.SocketClientTest.BinaryCodec do
  @moduledoc false
  @behaviour Phoenix.SocketClient.Codec

  alias Phoenix.SocketClient.Message

  @impl true
  def encode(%Message{event: "phx_join", payload: %{"reject" => true}}, _opts),
    do: {:error, :message_too_large}

  def encode(%Message{event: "encode_error"}, _opts), do: {:error, :message_too_large}
  def encode(%Message{event: "encode_raise"}, _opts), do: raise("private contents")

  def encode(message, opts) do
    notify(opts[:observer], {:client_encoded, message})
    {:ok, {:binary, :erlang.term_to_binary(Message.V2.encode!(message))}}
  end

  @impl true
  def decode({:binary, payload}, opts) do
    message = payload |> :erlang.binary_to_term([:safe]) |> Message.V2.decode!()
    notify(opts[:observer], {:client_decoded, message})
    {:ok, message}
  end

  def decode(_frame, _opts), do: {:error, :unsupported_opcode}

  defp notify(pid, message) when is_pid(pid), do: send(pid, message)
  defp notify(_pid, _message), do: :ok
end

defmodule Phoenix.SocketClientTest.BinarySerializer do
  @moduledoc false
  @behaviour Phoenix.Socket.Serializer

  alias Phoenix.Socket.{Broadcast, Message, Reply}

  @impl true
  def decode!(payload, opts) do
    :binary = opts[:opcode]
    [join_ref, ref, topic, event, body] = :erlang.binary_to_term(payload, [:safe])
    message = %Message{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: body}
    notify({:server_decoded, :binary, payload, message})
    message
  end

  @impl true
  def encode!(%Message{} = message) do
    encode([message.join_ref, message.ref, message.topic, message.event, message.payload])
  end

  def encode!(%Reply{} = reply) do
    encode([
      reply.join_ref,
      reply.ref,
      reply.topic,
      "phx_reply",
      %{"status" => Atom.to_string(reply.status), "response" => reply.payload}
    ])
  end

  @impl true
  def fastlane!(%Broadcast{} = broadcast) do
    encode([nil, nil, broadcast.topic, broadcast.event, broadcast.payload])
  end

  defp encode(envelope) do
    bytes = :erlang.term_to_binary(envelope)
    notify({:server_encoded, :binary, bytes, envelope})
    {:socket_push, :binary, bytes}
  end

  defp notify(message) do
    case Process.whereis(:binary_codec_observer) do
      nil -> :ok
      pid -> send(pid, message)
    end
  end
end
