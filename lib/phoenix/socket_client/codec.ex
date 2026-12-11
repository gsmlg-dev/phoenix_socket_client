defmodule Phoenix.SocketClient.Codec do
  @moduledoc """
  Connection-wide message encoding with an explicit WebSocket opcode.

  Configure `codec: MyCodec` and optional `codec_opts: [...]` when starting a
  client. The default `Codec.JSON` retains `:serializer` and `:json_library`.
  Callbacks return errors without exposing message contents in diagnostics.
  """

  alias Phoenix.SocketClient.Message

  @type frame :: {:text | :binary, binary()}
  @callback encode(Message.t(), keyword()) :: {:ok, frame()} | {:error, term()}
  @callback decode(frame(), keyword()) :: {:ok, Message.t()} | {:error, term()}

  @doc false
  def configuration(opts) do
    codec = Keyword.get(opts, :codec, __MODULE__.JSON)

    options =
      [
        serializer: Keyword.get(opts, :serializer, Message.V2),
        json_library: Keyword.get(opts, :json_library, JSON)
      ]
      |> Keyword.merge(Keyword.get(opts, :codec_opts, []))

    {codec, options}
  end

  @doc false
  def encode(codec, message, opts) do
    case invoke(codec, :encode, message, opts) do
      {:ok, {opcode, payload}} = result when opcode in [:text, :binary] and is_binary(payload) ->
        result

      {:error, _reason} = error ->
        error

      _other ->
        {:error, :invalid_codec_result}
    end
  end

  @doc false
  def decode(codec, frame, opts) do
    case invoke(codec, :decode, frame, opts) do
      {:ok, %Message{}} = result -> result
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_codec_result}
    end
  end

  defp invoke(codec, operation, value, opts) do
    apply(codec, operation, [value, opts])
  rescue
    exception -> {:error, {:codec_exception, exception.__struct__}}
  catch
    kind, _reason -> {:error, {:codec_failure, kind}}
  end
end
