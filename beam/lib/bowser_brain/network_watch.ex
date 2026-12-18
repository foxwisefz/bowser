defmodule BowserBrain.NetworkWatch do
  @moduledoc false
  alias BowserBrain.{ModScope, ScriptPolicy, UserContent}

  def replace(rules) when is_list(rules) and length(rules) <= 16 do
    owner = ModScope.owner()
    host = ScriptPolicy.owner_host(owner)
    profile = ModScope.current()

    unless is_binary(host) and is_binary(profile) and
             Regex.match?(~r/\A[a-z0-9][a-z0-9.-]*\z/i, host),
           do: raise(ArgumentError, "network watches require a profile and declared mod host")

    scripts = Enum.map(rules, &descriptor(&1, owner, host))

    if Enum.uniq_by(scripts, & &1.network.id) != scripts,
      do: raise(ArgumentError, "duplicate network watch id")

    GenServer.call(UserContent, {:put, :scripts, {{:network, owner}, profile}, scripts, false})
  end

  def replace(_), do: raise(ArgumentError, "expected at most 16 network watches")

  defp descriptor(%{id: id, transport: kind, endpoint: endpoint} = rule, owner, host)
       when kind in [:websocket, :sse, :fetch, :xhr] and is_binary(endpoint) and
              byte_size(endpoint) <= 1024 do
    uri = URI.parse(endpoint)
    scheme = if kind == :websocket, do: "wss", else: "https"
    event = Map.get(rule, :event, "message")

    unless valid_name?(id) and valid_name?(event) and
             (kind == :sse or not Map.has_key?(rule, :event)) and
             Map.drop(rule, [:id, :transport, :endpoint, :event]) == %{} and
             uri.scheme == scheme and is_binary(uri.host) and uri.host != "" and
             is_nil(uri.userinfo) and is_nil(uri.query) and is_nil(uri.fragment) and
             not String.contains?(endpoint, ["\\", " ", "\r", "\n", "\t"]),
           do: raise(ArgumentError, "invalid network watch or endpoint")

    %{
      source: "",
      world: "page",
      host: String.downcase(host),
      owner: Atom.to_string(owner) |> String.replace_prefix("Elixir.", ""),
      network: %{id: id, transport: Atom.to_string(kind), endpoint: endpoint, event: event}
    }
  end

  defp descriptor(_, _, _), do: raise(ArgumentError, "invalid network watch")
  defp valid_name?(s), do: is_binary(s) and Regex.match?(~r/\A[A-Za-z0-9_.:-]{1,64}\z/, s)

  # Resolve against current registrations, never convert a page string into an atom.
  def deliver(
        scripts,
        %{"profile" => profile, "owner" => name, "id" => id, "webview" => wv, "host" => host} =
          message
      ) do
    for {{{:network, owner}, ^profile}, rules} <- scripts,
        %{owner: ^name, host: ^host, network: %{id: ^id} = rule} <- rules,
        [{pid, _}] <- [Registry.lookup(BowserBrain.ModRegistry, owner)] do
      event = %{
        "event" => "network",
        "profile" => profile,
        "webview" => wv,
        "id" => id,
        "transport" => rule.transport
      }

      status = message["status"]

      event =
        if rule.transport in ["fetch", "xhr"] and is_integer(status) and status in 0..599,
          do: Map.put(event, "status", status),
          else: event

      send(pid, {:browser_event, event})
    end
  end

  def deliver(_, _), do: :ok
end
