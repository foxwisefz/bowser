defmodule BowserBrain.Session do
  @moduledoc """
  Session resurrection (bowser-browser-7qq): the brain is the browser's
  memory. Mirrors open tabs from events it already receives; when a FRESH
  engine says hello (blank tabs) and we remember a session, we rebuild it —
  first remembered URL into the existing webview, the rest as new tabs.
  When the engine says hello WITH real tabs (brain restarted, engine didn't),
  we adopt the engine's state instead.

  The active tab is part of the session (bowser-browser-p7l): tab_activated
  events keep it current, it persists to disk as an index into the url list,
  and a restore re-activates it once its webview exists — coming back from a
  crash lands you on the tab you were on, not the leftmost one.
  """
  use GenServer
  require Logger

  alias BowserBrain.{Bridge, Surface}

  @activity_flush_ms 100

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Currently remembered tabs, in native tab order."
  def tabs, do: GenServer.call(__MODULE__, {:tabs, BowserBrain.ModScope.current()})

  @doc "The mirrored URL of one webview (nil when unknown). Cheap call; used by host-scoped mods."
  def url_of(webview) do
    GenServer.call(__MODULE__, {:url_of, webview})
  catch
    :exit, _ -> nil
  end

  @impl true
  def init(nil) do
    {:ok, _} = Registry.register(BowserBrain.Events, :browser_event, nil)
    # disk: %{tabs: [...], active: index} persisted at ~/.bowser/session.json
    # so a FULL-stack restart (brain + engine dying together) still restores
    # tabs. The native shell preserves profile cookies across clean restarts.
    # restore: %{remaining: n} — counts tab_opened events after a restore
    # until the remembered active tab's webview appears, then activates it.
    # profiles: %{webview => profile id} — which window family a tab lives in.
    # activity: native last-visible times (Unix seconds), keyed by live webview ID.
    {:ok, %{tabs: %{}, active: nil, disk: load_disk(), restore: nil, profiles: %{}, activity: %{}}}
  end

  @impl true
  def handle_call({:tabs, profile}, _from, state) do
    tabs = if is_nil(profile), do: state.tabs, else: Map.filter(state.tabs, fn {id, _} -> Map.get(state.profiles, id, "default") == profile end)
    {:reply, ordered_urls(tabs, Map.get(state, :order, [])), state}
  end

  def handle_call(:tabs, _from, state) do
    {:reply, ordered_urls(state.tabs, Map.get(state, :order, [])), state}
  end

  def handle_call({:url_of, webview}, _from, state) do
    {:reply, state.tabs[webview], state}
  end

  # Flush before AppKit tears down any windows, then ignore teardown events.
  def handle_call(:prepare_quit, _from, state) do
    state = persist(state)
    {:reply, :ok, Map.put(state, :quitting, true)}
  end

  def handle_info({:browser_event, _event}, %{quitting: true} = state),
    do: {:noreply, state}

  @impl true
  def handle_info({:browser_event, %{"event" => "url_changed", "webview" => wv, "url" => url}}, state) do
    {:noreply, persist(%{state | tabs: Map.put(state.tabs, wv, url)})}
  end

  def handle_info({:browser_event, %{"event" => "tab_kept", "webview" => id, "kept" => kept} = tab}, state)
      when is_boolean(kept) do
    {:noreply, state |> note_kept(id, keep_id(tab)) |> persist()}
  end

  def handle_info({:browser_event, %{"event" => "webview_closed", "webview" => wv} = ev}, state) do
    active = if state.active == wv, do: nil, else: state.active
    profiles = Map.delete(Map.get(state, :profiles, %{}), wv)
    activity = Map.delete(Map.get(state, :activity, %{}), wv)
    archived = ev["archived"] == true and real_url?(state.tabs[wv])
    state = Map.merge(state, %{tabs: Map.delete(state.tabs, wv), active: active, profiles: profiles, activity: activity})
    {:noreply, persist(note_kept(state, wv, false), archived)}
  end

  def handle_info({:browser_event, %{"event" => "tab_activated", "webview" => wv} = ev}, state) do
    {:noreply, %{state | active: wv} |> note_activity(wv, ev["last_active_at"]) |> persist()}
  end

  def handle_info({:browser_event, %{"event" => "tab_inactive", "webview" => wv} = ev}, state) do
    # The activation which usually follows serializes both changes in one write.
    # A pane can also detach on its own, so arrange a flush in that case.
    updated = note_activity(state, wv, ev["last_active_at"])
    if updated != state and not Map.has_key?(state, :activity_dirty) do
      token = System.unique_integer([:positive])
      Process.send_after(self(), {:flush_tab_activity, token}, @activity_flush_ms)
      {:noreply, Map.put(updated, :activity_dirty, token)}
    else
      {:noreply, updated}
    end
  end

  def handle_info({:flush_tab_activity, token}, %{activity_dirty: token} = state), do: {:noreply, persist(state)}
  # A committed backend generation inherits session data, including a pending
  # timestamp, but its predecessor's timer belongs to a different VM.
  def handle_info(:flush_tab_activity, %{activity_dirty: _} = state), do: {:noreply, persist(state)}

  # A restore is in flight: each tab_opened is one of our open_tab casts
  # Launch URLs remain open; seed restored URLs immediately so an interrupted
  # load or quit cannot replace the saved session with a partial restore.
  def handle_info({:browser_event, %{"event" => "tab_opened", "webview" => wv} = ev},
                  %{pending_restore: [entry | rest]} = state) do
    state = state |> note_profile(wv, entry.profile) |> note_order(ev)
      |> note_kept(wv, entry[:keep_id])
      |> note_activity(wv, Map.get(entry, :last_active_at) || ev["last_active_at"])
    {:noreply, persist(advance_restore(%{state | tabs: Map.put(state.tabs, wv, entry.url), pending_restore: rest}, wv))}
  end

  # coming back with its webview id. When the countdown hits the remembered
  # active tab, put it on screen.
  def handle_info(
        {:browser_event, %{"event" => "tab_opened", "webview" => wv} = ev},
        %{restore: %{remaining: _}} = state
      ) do
    state = state |> note_profile(wv, ev["profile"]) |> note_order(ev) |> note_activity(wv, ev["last_active_at"])

    {:noreply, advance_restore(state, wv)}
  end

  def handle_info({:browser_event, %{"event" => "tab_opened", "webview" => wv} = ev}, state) do
    {:noreply, state |> note_profile(wv, ev["profile"]) |> note_order(ev) |> note_activity(wv, ev["last_active_at"]) |> persist()}
  end

  def handle_info({:browser_event, %{"event" => "tabs_reordered"} = event}, state),
    do: {:noreply, state |> note_order(event) |> persist()}

  def handle_info({:browser_event, %{"event" => "hello"} = hello}, state) do
    # Drop snapshots retained by a previous backend generation during handoff.
    state = Map.delete(state, :cookies)
    engine_tabs = Map.get(hello, "tabs", [])
    engine_urls = for %{"url" => u} <- engine_tabs, real_url?(u), do: u
    remembered = ordered_urls(state.tabs, Map.get(state, :order, []))
    saved_active = active_index(state.tabs, state.active, Map.get(state, :order, []))
    engine_id = hello["engine_session_id"]
    previous_id = Map.get(state, :engine_session_id) || Map.get(state.disk, :engine_session_id)
    fresh_engine = is_binary(engine_id) and engine_id != previous_id
    saved = if remembered == [], do: disk_entries(state.disk), else: entries(state) ++ Map.get(state, :pending_restore, [])
    state = if is_binary(engine_id), do: Map.put(state, :engine_session_id, engine_id), else: state

    activity = for %{"id" => id, "last_active_at" => seconds} <- engine_tabs,
      is_integer(seconds) and seconds > 0, into: %{}, do: {id, seconds}
    kept = for %{"id" => id, "kept" => true} = tab <- engine_tabs, into: %{}, do: {id, keep_id(tab)}
    state = Map.merge(state, %{order: Enum.map(engine_tabs, & &1["id"]), activity: activity, kept: kept})

    cond do
      fresh_engine and engine_urls != [] and saved != [] ->
        missing = missing_entries(saved, engine_tabs)
        Logger.info("session: fresh engine with launch URLs — restoring #{length(missing)} missing tabs")
        adopted = for %{"id" => id, "url" => u} <- engine_tabs, real_url?(u), into: %{}, do: {id, u}
        profiles = for %{"id" => id} = t <- engine_tabs, into: %{}, do: {id, t["profile"] || "default"}
        state = state |> Map.put(:tabs, adopted) |> Map.put(:profiles, profiles)
          |> Map.put(:active, hello["active"]) |> Map.put(:pending_restore, missing)
        # Persist all pending entries before asking WebKit to open any of them.
        state = persist(state)
        BowserBrain.UserContent.push_now()
        for entry <- missing do
          Bridge.cast_msg(restore_message(entry, hello["deferred_restore"] == true))
        end
        Bridge.cast_msg(%{op: "restore_done", webview: hello["active"] || 0})
        {:noreply, state}

      engine_urls != [] ->
        Logger.info("session: adopting engine state (#{length(engine_urls)} tabs)")
        adopted =
          for %{"id" => id, "url" => u} <- engine_tabs, real_url?(u), into: %{}, do: {id, u}

        profiles = for %{"id" => id} = t <- engine_tabs, is_binary(t["profile"]), into: %{}, do: {id, t["profile"]}

        {:noreply,
         persist(%{state | tabs: adopted, active: Map.get(hello, "active", state.active)} |> Map.put(:profiles, profiles))}

      # Full-stack restart: brain memory is empty but disk remembers.
      remembered == [] and engine_urls == [] and state.disk.urls != [] ->
        Logger.info(
          "session: full-stack restart — restoring #{length(state.disk.urls)} tabs from disk"
        )

        # Styles BEFORE navigations, deterministically (bowser-browser-6eu).
        BowserBrain.UserContent.push_now()
        restore = rebuild(disk_entries(state.disk), state.disk.active, engine_tabs, hello["deferred_restore"] == true)
        {:noreply, seed_restore(state, disk_entries(state.disk), state.disk.active, engine_tabs, restore)}

      remembered != [] ->
        Logger.info("session: fresh engine — restoring #{length(remembered)} tabs")
        # The native profile store owns cookies. Replaying load-time snapshots
        # can overwrite tokens rotated by a page after its load event.
        BowserBrain.UserContent.push_now()

        restore = rebuild(saved, saved_active, engine_tabs, hello["deferred_restore"] == true)
        # Seed saved URLs before any navigation or quit can persist a partial list.
        {:noreply, seed_restore(state, saved, saved_active, engine_tabs, restore)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp advance_restore(%{restore: %{remaining: n}} = state, wv) do
    if n == 1 do
      Surface.activate_tab(wv)
      Bridge.cast_msg(%{op: "restore_done", webview: wv})
      %{state | restore: nil, active: wv}
    else
      %{state | restore: %{remaining: n - 1}}
    end
  end
  defp advance_restore(state, _wv), do: state

  defp seed_restore(state, entries, active, engine_tabs, restore) do
    {first, rest, _} = plan_restore(entries, active)
    id = engine_tabs |> Enum.map(& &1["id"]) |> Enum.min(fn -> 0 end)
    tabs = if first, do: %{id => first.url}, else: %{}
    profiles = if first, do: %{id => "default"}, else: %{}
    state
    |> Map.merge(%{tabs: tabs, profiles: profiles, active: if(first, do: id),
                   restore: restore, pending_restore: rest})
    |> note_kept(id, first && first[:keep_id])
    |> note_activity(id, first && Map.get(first, :last_active_at))
    |> persist()
  end

  # Rebuild a remembered session into a fresh engine. The engine starts with
  # ONE window (default profile) holding one blank webview: the first
  # default-profile tab loads there; everything else is opened as a tab —
  # with its profile, so the shell routes it to (or creates) that profile's
  # window. Returns the restore countdown (nil when the visible first tab IS
  # the active one).
  @doc false
  def restore_message(entry, true) do
    with_activity(%{op: "restore_tab", url: entry.url, profile: entry.profile}, entry[:last_active_at])
    |> with_kept(entry[:keep_id])
  end
  def restore_message(entry, _), do: %{op: "chrome", chrome: "open_tab", url: entry.url, profile: entry.profile, append: true}

  defp rebuild(entries, active_idx, engine_tabs, deferred) do
    first_webview = engine_tabs |> Enum.map(& &1["id"]) |> Enum.min(fn -> 0 end)
    {first, rest, remaining} = plan_restore(entries, active_idx)

    if first do
      message = with_activity(%{op: "navigate", url: first.url, webview: first_webview}, first[:last_active_at])
      Bridge.cast_msg(with_kept(message, first[:keep_id]))
    end

    for entry <- rest do
      Bridge.cast_msg(restore_message(entry, deferred))
    end

    case remaining do
      0 ->
        Bridge.cast_msg(%{op: "restore_done", webview: first_webview})
        nil

      n ->
        %{remaining: n}
    end
  end

  @doc """
  Plan a restore: `{first_url | nil, rest_entries, remaining}`. The first
  DEFAULT-profile entry is pulled to the front (it loads into the engine's
  existing default window); `remaining` is how many `tab_opened` events
  precede the remembered active tab (0 = it is the first/visible one).
  Public for tests.
  """
  def restore_plan(entries, active_idx) do
    {first, rest, remaining} = plan_restore(entries, active_idx)
    {first && first.url, rest, remaining}
  end

  defp plan_restore(entries, active_idx) do
    entries = Enum.map(entries, &normalize_entry/1)
    active = min(max(active_idx, 0), max(length(entries) - 1, 0))

    case Enum.find_index(entries, &(&1.profile == "default")) do
      nil ->
        # No default tab: the blank first webview stays; the active one is
        # the nth open_tab (1-based).
        {nil, entries, active + 1}

      i ->
        first = Enum.at(entries, i)
        rest = List.delete_at(entries, i)
        remaining = cond do
          active == i -> 0
          active < i -> active + 1
          true -> active
        end
        {first, rest, remaining}
    end
  end

  defp disk_entries(%{tabs: tabs}) when is_list(tabs), do: tabs
  defp disk_entries(_), do: []

  @doc "Only ordinary tabs can be matched by URL. A kept tab must match its own saved identity."
  def missing_entries(saved, engine_tabs) do
    available = Enum.frequencies_by(engine_tabs, &launch_key/1)

    {missing, _} = Enum.reduce(saved, {[], available}, fn entry, {missing, counts} ->
      key = launch_key(entry)
      case Map.get(counts, key, 0) do
        0 -> {[entry | missing], counts}
        n -> {missing, Map.put(counts, key, n - 1)}
      end
    end)
    Enum.reverse(missing)
  end

  defp launch_key(tab) do
    profile = tab[:profile] || tab["profile"] || "default"
    case keep_id(tab) do
      nil -> {:url, profile, tab[:url] || tab["url"]}
      id -> {:kept, profile, id}
    end
  end

  # Older sessions only stored a boolean. Give each such entry its own identity.
  defp keep_id(tab) do
    if tab[:kept] == true or tab["kept"] == true do
      case tab[:keep_id] || tab["keep_id"] do
        id when is_binary(id) and id != "" -> id
        _ -> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      end
    end
  end

  defp note_kept(state, id, key) when is_binary(key), do: Map.put(state, :kept, Map.put(Map.get(state, :kept, %{}), id, key))
  defp note_kept(state, id, _), do: Map.put(state, :kept, Map.delete(Map.get(state, :kept, %{}), id))

  defp with_kept(entry, key) when is_binary(key), do: Map.merge(entry, %{kept: true, keep_id: key})
  defp with_kept(entry, _), do: entry

  defp normalize_entry(%{url: u, profile: p} = e), do: with_activity(%{url: u, profile: p || "default"}, e[:last_active_at]) |> with_kept(keep_id(e))
  defp normalize_entry(%{"url" => u} = e), do: with_activity(%{url: u, profile: e["profile"] || "default"}, e["last_active_at"]) |> with_kept(keep_id(e))

  defp with_activity(entry, seconds) when is_integer(seconds) and seconds > 0, do: Map.put(entry, :last_active_at, seconds)
  defp with_activity(entry, _), do: entry

  defp note_activity(state, id, seconds) when is_integer(seconds) and seconds > 0,
    do: Map.update(state, :activity, %{id => seconds}, &Map.put(&1, id, seconds))
  defp note_activity(state, _, _), do: state

  defp note_order(state, %{"order" => order}) when is_list(order),
    do: Map.put(state, :order, Enum.uniq(order))
  defp note_order(state, _), do: state

  defp note_profile(state, wv, profile) when is_binary(profile),
    do: Map.put(state, :profiles, Map.put(Map.get(state, :profiles, %{}), wv, profile))

  defp note_profile(state, _wv, _none), do: state

  # Remembered tabs as %{url, profile} entries, in native tab order.
  defp entries(state) do
    profiles = Map.get(state, :profiles, %{})
    activity = Map.get(state, :activity, %{})
    for {id, url} <- real_tabs(state.tabs, Map.get(state, :order, [])),
      do: with_activity(%{url: url, profile: Map.get(profiles, id, "default")}, activity[id]) |> with_kept(get_in(state, [:kept, id]))
  end

  defp ordered_urls(tabs, order) do
    tabs
    |> real_tabs(order)
    |> Enum.map(fn {_id, url} -> url end)
  end

  # Position of the active webview in the remembered ordering — what an
  # `open_tab` countdown and the on-disk index both mean by "active".
  defp active_index(tabs, active, order) do
    tabs
    |> real_tabs(order)
    |> Enum.find_index(fn {id, _url} -> id == active end)
    |> Kernel.||(0)
  end

  defp real_tabs(tabs, order) do
    ids = Enum.uniq(order ++ Enum.sort(Map.keys(tabs)))
    ids
    |> Enum.map(&{&1, tabs[&1]})
    |> Enum.filter(fn {_id, url} -> real_url?(url) end)
  end

  # http(s) and local file:// pages both count as real, restorable tabs.
  defp real_url?(u), do: is_binary(u) and (String.starts_with?(u, "http") or String.starts_with?(u, "file:"))

  defp disk_path do
    Application.get_env(
      :bowser_brain,
      :session_path,
      Path.join(BowserBrain.Paths.home(), "session.json")
    )
  end

  @doc false
  # Public for tests. Reads the tab records and active index written by persist/1.
  def load_disk do
    with {:ok, raw} <- File.read(disk_path()),
         {:ok, decoded} <- JSON.decode(raw) do
      case decoded do
        %{"tabs" => tabs, "active" => active} = stored when is_list(tabs) ->
          tabs = for %{"url" => u} = t <- tabs, real_url?(u), do: normalize_entry(t)
          tabs = recover_kept(tabs, stored)
          Map.put(disk(tabs, active), :engine_session_id, stored["engine_session_id"])

        _ ->
          disk([], 0)
      end
    else
      _ -> disk([], 0)
    end
  end

  # Older builds share session.json and rewrite it with only URL/profile.
  # Never turn a URL match into a lock. Recover missing identities as separate
  # tabs, leaving ordinary duplicates and the selected index untouched.
  defp recover_kept(tabs, %{"keep_version" => _}), do: tabs
  defp recover_kept(tabs, _) do
    with {:ok, raw} <- File.read(disk_path() <> ".kept"),
         {:ok, saved} when is_list(saved) <- JSON.decode(raw) do
      pins = for %{"url" => url, "kept" => true, "keep_id" => id} = tab <- saved,
                 is_binary(id) and id != "", real_url?(url), do: normalize_entry(tab)
      tabs ++ missing_entries(Enum.uniq_by(pins, &launch_key/1), tabs)
    else
      _ -> tabs
    end
  end

  # Keep this independent of the session format. Update it only when the
  # durable identities change, not on every activation or timestamp flush.
  defp sync_kept(state, path, tabs) do
    pins = for %{kept: true} = tab <- tabs, do: Map.take(tab, [:profile, :url, :kept, :keep_id])
    if Map.get(state, :saved_pins) == pins do
      state
    else
      file = path <> ".kept"
      result =
        if pins == [] do
          case File.rm(file) do
            {:error, :enoent} -> :ok
            other -> other
          end
        else
          with :ok <- File.write(file <> ".tmp", JSON.encode!(pins)),
               :ok <- File.chmod(file <> ".tmp", 0o600) do
            File.rename(file <> ".tmp", file)
          end
        end

      case result do
        :ok -> Map.put(state, :saved_pins, pins)
        {:error, reason} ->
          Logger.warning("session: failed to save kept tabs (#{inspect(reason)})")
          state
      end
    end
  end

  # Cache URLs for restore logging and the session query API.
  defp disk(tabs, active) do
    active = if is_integer(active) and active in 0..max(length(tabs) - 1, 0), do: active, else: 0
    %{tabs: tabs, urls: Enum.map(tabs, & &1.url), active: active}
  end

  defp persist(state, allow_empty \\ false) do
    state = Map.delete(state, :activity_dirty)
    opened = entries(state)
    pending = Map.get(state, :pending_restore, [])
    tabs = opened ++ pending
    urls = Enum.map(tabs, & &1.url)

    state = if urls != [] or allow_empty do
      # The selected tab can still be among the deferred restore commands.
      active = case state.restore do
        %{remaining: n} when n > 0 and n <= length(pending) -> length(opened) + n - 1
        _ -> active_index(state.tabs, state.active, Map.get(state, :order, []))
      end
      path = disk_path()
      temporary = path <> ".tmp"
      File.write!(temporary, JSON.encode!(%{tabs: tabs, active: active, keep_version: 1,
                                          engine_session_id: Map.get(state, :engine_session_id)}))
      File.rename!(temporary, path)
      sync_kept(state, path, tabs)
    else
      state
    end

    if allow_empty and urls == [], do: %{state | disk: disk([], 0)}, else: state
  end

end
