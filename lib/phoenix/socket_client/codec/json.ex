defmodule Phoenix.SocketClient.Codec.JSON do
  @moduledoc """
  Default Phoenix V2 JSON codec, using the configured `:json_library`.
  """
  @behaviour Phoenix.SocketClient.Codec

  alias Phoenix.SocketClient.Message

  @impl true
  def encode(message, opts) do
    {:ok, {:text, Message.encode!(opts[:serializer], message, opts[:json_library])}}
  end

  @impl true
  def decode({:text, payload}, opts) do
    {:ok, Message.decode!(opts[:serializer], payload, opts[:json_library])}
  end

  def decode(_frame, _opts), do: {:error, :unsupported_opcode}
end
