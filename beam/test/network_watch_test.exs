defmodule BowserBrain.NetworkWatchTest do
  use ExUnit.Case, async: false
  alias BowserBrain.{Page, UserContent, NetworkWatch}

  def __bowser_host__, do: "build.test"

  @rule %{id: "ci", transport: :websocket, endpoint: "wss://live.build.test/jobs"}

  test "profile and declared host required, bounded exact subscriptions only" do
    assert_raise ArgumentError, fn -> Page.watch_network([@rule]) end
    Process.put(:bowser_mod_owner, __MODULE__)
    Process.put(:bowser_profile, "work")

    for rules <- [
          [@rule, @rule],
          List.duplicate(@rule, 17),
          [%{@rule | endpoint: "ws://example.org/"}],
          [%{@rule | endpoint: "wss://user@build.test/"}],
          [%{@rule | endpoint: "wss://build.test/?key=a"}],
          [Map.put(@rule, :event, "change")],
          [Map.put(@rule, :body, true)]
        ] do
      assert_raise ArgumentError, fn -> Page.watch_network(rules) end
    end
  end

  test "registration coexists with scripts, routes only to owner and stops immediately" do
    Process.put(:bowser_mod_owner, __MODULE__)
    Process.put(:bowser_profile, "work")
    {:ok, _} = Registry.register(BowserBrain.ModRegistry, __MODULE__, nil)
    on_exit(fn -> UserContent.release(__MODULE__) end)
    assert :ok = Page.set_scripts(["1"], reload: false)

    assert :ok =
             Page.watch_network([
               @rule,
               %{id: "jobs", transport: :sse, endpoint: "https://build.test/jobs", event: "done"}
             ])

    state = :sys.get_state(UserContent)
    assert [%{source: "1"}] = state.scripts[{__MODULE__, "work"}]
    [%{owner: name} | _] = state.scripts[{{:network, __MODULE__}, "work"}]

    msg = %{
      "profile" => "work",
      "owner" => name,
      "host" => "build.test",
      "webview" => 3,
      "id" => "ci",
      "raw" => "secret"
    }

    for {key, bad} <- [
          {"profile", "home"},
          {"host", "other.test"},
          {"owner", "AnotherMod"},
          {"id", "stale"}
        ] do
      NetworkWatch.deliver(state.scripts, Map.put(msg, key, bad))
    end

    refute_received {:browser_event, %{"event" => "network"}}
    GenServer.cast(UserContent, {:network, msg})
    assert_receive {:browser_event, event}

    assert event == %{
             "event" => "network",
             "webview" => 3,
             "id" => "ci",
             "profile" => "work",
             "transport" => "websocket"
           }

    assert :ok = Page.watch_network([])
    NetworkWatch.deliver(:sys.get_state(UserContent).scripts, msg)
    refute_received {:browser_event, %{"event" => "network"}}
    assert :ok = Page.watch_network([@rule])
    assert :ok = UserContent.release(__MODULE__)
    refute Map.has_key?(:sys.get_state(UserContent).scripts, {{:network, __MODULE__}, "work"})
  end
end
