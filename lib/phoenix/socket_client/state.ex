defmodule Phoenix.SocketClient.State do
  @moduledoc """
  Represents the state of a Phoenix Socket Client connection.
  """

  @typedoc """
  The state struct for the socket client.
  """
  @type t :: %__MODULE__{
          url: String.t(),
          json_library: module(),
          codec: module(),
          codec_opts: keyword(),
          params: map(),
          vsn: String.t(),
          auto_connect: boolean(),
          reconnect: boolean(),
          reconnect_interval: non_neg_integer(),
          reconnect_timer: reference() | nil,
          status: :disconnected | :connecting | :connected,
          serializer: module(),
          transport: module(),
          transport_opts: keyword(),
          transport_pid: pid() | nil,
          to_send_r: list(Phoenix.SocketClient.Message.t()),
          ref: integer(),
          sup_pid: pid() | nil,
          headers: list({String.t(), String.t()}),
          custom: map(),
          joined_channels: %{
            String.t() => %{
              params: map(),
              caller: pid(),
              status: :joining | :joined | :rejoining | :leaving | :left | :errored
            }
          },
          reconnecting: boolean(),
          registry_name: atom(),
          join_channels: list(String.t()),
          default_channel_module: module() | nil,
          default_channel_params: map() | nil,
          connect_time: integer() | nil,
          heartbeat_interval: non_neg_integer()
        }

  @derive {JSON.Encoder,
           only: [
             :url,
             :params,
             :vsn,
             :auto_connect,
             :reconnect,
             :reconnect_interval,
             :status,
             :custom,
             :joined_channels,
             :reconnecting,
             :registry_name
           ]}
  defstruct [
    :url,
    :json_library,
    :codec,
    :codec_opts,
    :params,
    :vsn,
    :auto_connect,
    :reconnect,
    :reconnect_interval,
    :reconnect_timer,
    :status,
    :serializer,
    :transport,
    :transport_opts,
    :transport_pid,
    :to_send_r,
    :ref,
    :sup_pid,
    :headers,
    custom: %{},
    joined_channels: %{},
    reconnecting: false,
    registry_name: nil,
    join_channels: [],
    default_channel_module: nil,
    default_channel_params: nil,
    connect_time: nil,
    heartbeat_interval: 30_000
  ]
end
