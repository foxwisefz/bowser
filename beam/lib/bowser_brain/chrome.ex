defmodule BowserBrain.Chrome do
  @moduledoc """
  Browser-chrome surface points (Mod API v1). Buttons appear in every
  window's toolbar; clicks come back as events:

      Chrome.add_button("reader", "Reader", symbol: "book")
      # ... then in a mod:
      def handle_event(%{"event" => "chrome_click", "id" => "reader"}, state), do: ...

  Omnibar input starting with `:` arrives as
  `%{"event" => "omnibar_command", "text" => "..."}` — mods own that namespace.
  """

  alias BowserBrain.Bridge

  @doc """
  Add/update a native bar, reserving webpage space on edge: :top/:bottom/:left/:right.
  size: 16..200 points for top/bottom height; 16..800 for left/right width.
  Side bars align content at the top. Bars shrink proportionally in small windows.
  view is a View DSL tree; style accepts background/foreground/border/accent
  semantic colors, #rrggbb, or light/dark maps, and a scoped palette map.
  Events arrive as surface events with surface: "toolbar:<id>" and webview.
  Call in init_mod and mod_reloaded. Bars die with the calling mod, replay on
  reconnect, and appear in new browser windows. Same ids shadow older owners.
  """
  def put_toolbar(id, view, opts \\ []), do: BowserBrain.Toolbars.put(to_string(id), view, opts)
  def remove_toolbar(id), do: BowserBrain.Toolbars.remove(to_string(id))
  def toolbars, do: BowserBrain.Toolbars.list()

  @doc """
  Apply a native browser skin owned by the calling mod process. Accepts a map
  with hex #rrggbb colors: background, foreground, button_background,
  button_foreground, accent, border; button_style: "flat" or "beveled";
  address_background and address_foreground: #rrggbb. controls_side: "left" or "right".
  show_navigation: true pins controls, false uses automatic reveal; title_size: 9..16; corner_radius: 0..12.
  Full-window inner outline: window_border: #rrggbb, window_border_width:
  0..12 points, window_border_style: "flat" or "beveled". Does not alter
  macOS window shape or shadow.
  Atom or string keys are accepted. Omitted properties use native defaults.
  Call in init_mod and on mod_reloaded; reconnects replay automatically.
  Disabling/deleting the mod restores the previous theme, or native defaults.
  Returns :ok or {:error, :invalid_theme}; invalid themes leave state intact.
  """
  def set_theme(theme), do: BowserBrain.ShellTheme.set(theme)

  @doc "Remove only the calling process's theme, restoring the previous skin."
  def reset_theme, do: BowserBrain.ShellTheme.reset()

  @doc "Current effective native shell theme (string-keyed map)."
  def theme, do: BowserBrain.ShellTheme.current()

  @doc "Add (or replace) a toolbar button. `symbol:` is an SF Symbol name."
  def add_button(id, title, opts \\ []) do
    Bridge.cast_msg(%{
      op: "chrome",
      chrome: "add_button",
      id: id,
      title: title,
      symbol: Keyword.get(opts, :symbol)
    })
  end

  @doc """
  Send a macOS notification through Bowser. Returns :ok when accepted or
  {:error, reason}. First use can wait for the user's notification permission.
  Pass url: to focus or open a web page in the mod profile on click.
  Title and body accept up to 256 and 4096 UTF-8 bytes respectively.
  """
  def notify(title, body), do: notify(title, body, [])

  def notify(title, body, options)
      when is_binary(title) and byte_size(title) in 1..256 and
             is_binary(body) and byte_size(body) <= 4096 do
    with true <- String.valid?(title) and String.valid?(body) and String.trim(title) != "",
         {:ok, request} <- notification_request(title, body, options) do
      case GenServer.call(Bridge, request, 120_000) do
        {:ok, true} -> :ok
        {:error, _} = error -> error
      end
    else
      false -> {:error, :invalid_notification}
      error -> error
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
  end

  def notify(_, _, _), do: {:error, :invalid_notification}

  defp notification_request(title, body, []), do: {:ok, {:notify, title, body}}
  defp notification_request(title, body, [url: url]) do
    with {:ok, profile} <- destination_profile(url) do
      {:ok, {:notify, title, body, url, profile}}
    end
  end
  defp notification_request(_, _, _), do: {:error, :invalid_notification}

  @doc "Focus an exact URL in this mod's profile or open a new foreground tab."
  def open_or_focus(url) do
    with {:ok, profile} <- destination_profile(url) do
      Bridge.cast_msg(%{op: "chrome", chrome: "open_or_focus", profile: profile, url: url})
    end
  end

  defp destination_profile(url) when is_binary(url) and byte_size(url) in 1..8192 do
    with true <- String.valid?(url),
         false <- String.contains?(url, "\\"),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil}} when scheme in ["https", "http"] and
           is_binary(host) and host != "" <- URI.new(url) do
      case BowserBrain.ModScope.current() do
        profile when is_binary(profile) and profile != "" -> {:ok, profile}
        _ -> {:error, :missing_profile}
      end
    else
      _ -> {:error, :invalid_url}
    end
  end
  defp destination_profile(_), do: {:error, :invalid_url}

  @doc "Remove a toolbar button by id."
  def remove_button(id) do
    Bridge.cast_msg(%{op: "chrome", chrome: "remove_button", id: id})
  end

  @doc """
  Add (or replace) an item in the native View menu. `key:` is an optional
  ⌘-key equivalent (single character). Clicks arrive as `chrome_click`
  events with this id — same contract as buttons. Shell state: re-assert
  on "hello".
  """
  def add_menu_item(id, title, opts \\ []) do
    Bridge.cast_msg(%{
      op: "chrome",
      chrome: "add_menu_item",
      id: id,
      title: title,
      key: Keyword.get(opts, :key),
      # nil = plain action item; true/false = checkable toggle.
      checked: Keyword.get(opts, :checked)
    })
  end

  @doc "Remove a View-menu item by id."
  def remove_menu_item(id) do
    Bridge.cast_msg(%{op: "chrome", chrome: "remove_menu_item", id: id})
  end

  @doc """
  Register an omnibar command for visual recognition: while the user types
  `:name …`, the omnibar shows `hint`. Re-register on "hello" (shell state
  dies with the engine).
  """
  def register_command(name, hint) do
    Bridge.cast_msg(%{op: "chrome", chrome: "register_command", name: name, hint: hint})
  end

  @doc """
  Open a tab. `activate: true` switches to it; by default the webview is
  created detached — it exists, loads, and shows up in tab UI, but what the
  user is looking at doesn't move. Switch later with `Surface.activate_tab/1`.
  """
  def open_tab(url \\ nil, opts \\ []) do
    msg = %{
      op: "chrome",
      chrome: "open_tab",
      url: url,
      activate: Keyword.get(opts, :activate, false)
    }

    # profile: the tab goes to (or creates) a window of that profile; tabs
    # never cross profiles.
    msg = if p = Keyword.get(opts, :profile), do: Map.put(msg, :profile, p), else: msg
    Bridge.cast_msg(msg)
  end

  @doc "A new browser window bound to a profile (see BowserBrain.Profiles)."
  def open_window(profile_id) do
    Bridge.cast_msg(%{op: "chrome", chrome: "open_window", profile: profile_id})
  end

  @doc """
  Deprecated no-ops (bowser-browser-cdd): there is no native tab bar any
  more. One window holds N in-memory webviews and tab UI is entirely a mod's
  job. Kept so mods written against the old API keep running.
  """
  def hide_tab_bar, do: Bridge.cast_msg(%{op: "chrome", chrome: "hide_tab_bar"})

  @doc false
  def show_tab_bar, do: Bridge.cast_msg(%{op: "chrome", chrome: "show_tab_bar"})
end
