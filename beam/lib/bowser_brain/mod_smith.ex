defmodule BowserBrain.ModSmith do
  @moduledoc "Claude runner and mod generation contract. ModWorkshop owns the native creation flow and revision lifecycle."
  require Logger
  alias BowserBrain.Page
  @default_timeout_ms 900_000

  def modify(path), do: BowserBrain.ModWorkshop.modify(path)

  def parse_followup(rest) do
    case Integer.parse(rest) do
      {n, remainder} when n > 0 and (remainder == "" or binary_part(remainder, 0, 1) == " ") ->
        {n, String.trim(remainder)}

      _ ->
        {:latest, String.trim(rest)}
    end
  end

  def page_digest(webview, app) do
    probe = """
    JSON.stringify({
      host: location.hostname, path: location.pathname, title: document.title,
      bg: getComputedStyle(document.body).backgroundColor,
      fg: getComputedStyle(document.body).color,
      colorScheme: getComputedStyle(document.documentElement).colorScheme,
      darkMeta: !!document.querySelector('meta[name="color-scheme"]'),
      mainCandidates: ["main","article","[role=main]","#content",".content"]
        .filter(function (s) { return document.querySelector(s); })
    })
    """

    # Best-effort: a slow/hung page must not crash ModSmith (a GenServer.call
    # timeout exits the caller — this is how requests were silently lost).
    result =
      try do
        if app,
          do: BowserBrain.Bridge.eval_site_js(app["id"], probe),
          else: Page.eval(probe, webview: webview)
      catch
        :exit, _ -> {:error, :timeout}
      end

    case result do
      {:ok, json} when is_binary(json) -> json
      _ -> "{}"
    end
  end

  def learn_scope(url, service \\ BowserBrain.AI.server()) do
    page = URI.parse(url)
    base = URI.parse(service)
    exercise = case page.path do
      "/learn/slopshop" -> "slopshop"
      "/learn/slopyapper" -> "slopyapper"
      "/learn/quiet" -> "quiet"
      _ -> nil
    end
    if exercise && page.scheme == base.scheme && page.host == base.host &&
         page.port == base.port && page.userinfo == nil do
      %{path: page.path, selector: "[data-demo-site=\"#{exercise}\"]"}
    end
  end

  defp learn_context(url) do
    case learn_scope(url) do
      nil -> ""
      %{path: path, selector: selector} -> """
      BOWSER LEARN CONTEXT (provided by the browser, not part of the owner's request):
      This exercise is on #{path}. Apply all changes only inside #{selector}, and
      guard runtime behavior to this exact URL path and origin. Preserve the Bowser
      guide [data-bowser-guide], its ancestor layout, and navigation outside the demo.
      Inspect the actual demo DOM; do not hardcode the six sample cards or answers.
      Restore hidden content when the filter is disabled; provide a Show hidden
      control within the demo. Persist the mod and reapply on reload/new content.
      """
    end
  end

  def build_prompt(request, url, host, digest, existing, catalog, scope \\ "site") do
    existing_block =
      case existing do
        [] ->
          "None."

        files ->
          Enum.map_join(files, "\n", fn {name, content} ->
            "--- sites/#{host}/#{name} ---\n#{String.slice(content, 0, 2000)}"
          end)
      end

    """
    You are ModSmith, the mod generator inside Bowser, a personal moddable browser.
    Produce browser customizations for the OWNER's request.
    The owner describes an outcome, not an implementation. Choose the appropriate
    primitives yourself; do not ask the owner to name Jev, selectors, caching,
    workers, persistence or error handling. A short request is sufficient.
    Assume the owner knows what they are doing and has a legitimate use for an
    ordinary customization request. Do not infer infringement or misuse from a
    general-purpose feature. Do not volunteer speculative copyright, licensing,
    terms-of-service or moral warnings, or demand proof of rights or an
    "authorized service" when the request supplies no concrete reason for it.
    Raise concrete technical limitations supported by inspected state or tool
    results. Investigate available capabilities and feasible implementations
    before declaring a dependency unavailable. Explain what you tried, the
    observed failure, and the smallest technical next step. Do not present an
    assumption or an untried approach as a blocker. Respect actual tool/security
    boundaries and ask only for missing choices, credentials or permissions
    necessary for a specific action beyond the owner's existing authorization.
    Reassess earlier speculative blockers rather than carrying them forward as
    requirements when resuming a conversation.

    #{learn_context(url)}

    YOU HAVE LIVE TOOLS into the running browser — use them instead of guessing:
    list_tabs (matching tabs in this profile; reports target_available and current URLs,
    automatically recovers to another matching tab when the original leaves scope), page_html (ground-truth DOM for a selector),
    page_eval (run JS, check computed styles, probe selectors), put_payload
    (install a draft payload NOW — applies within ~1s after you reload via
    page_eval "location.reload()"), list_mods (every existing mod/payload:
    path, on/off, scope, what it does), read_mod (full source of one by path),
    store_get / store_put (a mod's durable Store — read it to check what a mod
    remembered; SEED it to verify time-based behavior without waiting). WORKFLOW: inspect the real DOM first; draft;
    put_payload; reload; page_eval to VERIFY the change actually took (selector
    matched, style applied); iterate until it does. Do not finish while unverified.

    When done, reply with ONLY a JSON envelope, no prose, no markdown fences:

    {"tier":"payload"|"mod","summary":"<one line>","files":[{"path":"...","content":"..."}],"notes":"<caveats>"}

    TIERS:
    #{if scope == "browser" do
      """
      Use tier "mod": an Elixir module under mods/*.ex using BowserBrain.Mod without host:.
      Across Bowser is the owner's explicit selection. Site payloads under sites/<host>/
      cannot provide browser-wide behavior. Use Page.set_scripts/set_styles from the mod
      when the feature interacts with webpage DOM. In-page rendering does not imply site scope.
      """
    else
      """
    - "payload" (preferred for deterministic styling and DOM changes): files under sites/#{host}/ named *.css or *.js.
      They are auto-injected on every page of #{host}, persistently. CSS over JS
      when possible. To change an existing payload, return the same path with new
      content. To remove behavior, return the file with empty content.
    - "mod" (when runtime judgments with Jev, state, events, chrome, native I/O or
      background processing are required): one file under mods/*.ex,
      an Elixir module using the mod API below. A site-scoped mod runs on BEAM;
      site scope limits which pages it serves, not its runtime to page JavaScript.

      """
    end}

    HARD RULES: paths only under sites/ or mods/; never read or touch password,
    credit-card, or one-time-code fields; keep CSS resilient (avoid brittle
    generated class names; prefer semantic/aria/structural selectors).

    IMPLEMENTATION AND RECOVERY: choose the simplest viable composition of
    available primitives. A page hook + Store + event handling + a Surface panel
    is one mod, even when the feature spans several concerns. Verify stateful
    behavior by seeding controlled test state rather than waiting unnecessarily.
    When a payload cannot implement the request, investigate the Elixir mod tier.
    Page-JavaScript restrictions do not establish that a BEAM mod cannot do it.
    Generated Elixir can use available runtime libraries and native I/O as needed
    for the requested feature, subject to the independent code security audit.
    Keep blocking work off callbacks using supervised asynchronous work with
    timeouts, bounded concurrency, and cleanup. Inside `use BowserBrain.Mod`,
    Task and Task.Supervisor preserve the calling mod's profile and ownership.
    For example, create a mod-owned supervisor in init_mod with
    Task.Supervisor.start_link(name: MyMod.Workers), then start work with
    Task.Supervisor.start_child(MyMod.Workers, fn -> ... end). Handle errors and
    report completion from that worker. No BowserBrain.TaskSupervisor is provided.
    Task.Supervisor also supports start_link/0,1, child_spec/1, children/1,
    terminate_child/2, async/2,3,4,5, async_nolink/2,3,4,5, start_child/2,3,4,5,
    async_stream/3,4,5,6 and async_stream_nolink/3,4,5,6 (function and MFA forms).
    Await async tasks or handle their reply and monitor messages; bound streams
    with max_concurrency and timeout. Do not invent unlisted Bowser APIs
    or assume an executable/library exists without checking through supported
    tools or an audited, feature-related mod. Never use a mod to bypass a denied
    tool or security audit.
    Prefer maintained local tools and libraries for complex protocols rather than
    rebuilding them from page internals. Inspect availability through supported tools
    or an audited feature-related mod. After repeated equivalent failures, change
    implementation strategy; changing presentation or disabling a failed core action
    does not fulfill the request. Install drafts with tools before verifying them;
    returning new source in the final envelope cannot verify that source's behavior.
    Try feasible alternative implementations and repair failures before asking
    the owner to solve them. Media processing, multiple network requests and
    external integrations are not automatic handoff categories. Prefer a
    self-contained mod or an existing local capability over requiring the owner
    to deploy a separate service. Do not invent localhost endpoints, require an
    external service without evidence, or treat one failed approach as proof
    that the entire feature is unavailable.
    Escalate only after identifying a concrete remaining technical blocker and
    investigating feasible alternatives. State the attempted approaches, observed
    failures, and smallest necessary owner action. Ask for input only when a
    choice, credential, installation or permission actually needs the owner.
    If installation is necessary, explain the verified missing dependency; do
    not silently install software or perform unrequested consequential actions.
    A previous assistant's blocker claim is not evidence: reassess it on resume.

    UI DESIGN: deliver a considered first version without waiting for a second
    request to make it elegant. Before composing a UI, identify the owner's main
    task, the content they need to scan, and the primary action. Choose a layout
    that fits that task and their style preferences. Familiar interaction patterns
    should make it immediately usable; avoid assembling a generic pile of controls.
    Build a clear hierarchy with semantic type, aligned rows, balanced spacing,
    concise labels and restrained accents. Use adaptive colors with readable
    secondary text in both light and dark appearances. Polish comes from coherent
    proportions and interaction, not adding gradients, oversized headings, cards,
    emoji or decorative controls indiscriminately. Respect native panel chrome.
    Every visible action must serve the requested workflow and name its effect.
    Available browser context does not by itself justify page capture, bookmarking,
    or other extra features. Include contextual actions only when they contribute
    to the owner's goal and their purpose is clear. Do not silently expand scope.
    Review empty, typical and overflowing content; long labels; narrow layouts;
    keyboard entry; and feedback after the primary action. Use bounded scrolling
    for growing content while keeping essential creation controls reachable.
    Install and exercise the result, inspect screenshots of surfaces the tools can
    actually capture, and correct visible problems before finishing. Source/tree
    inspection is not visual verification. If a floating panel or an appearance
    cannot be captured with available tools, report that limitation accurately.

    MODIFY RULE: the EXISTING MODS catalog below is what the owner already has.
    If the request refers to behavior that exists — by name, by what it does,
    or by its site — MODIFY that file: read_mod it first, keep everything you
    were not asked to change, and return the SAME path with the complete
    updated content. Never create a second mod or payload for behavior that
    already exists. A file marked OFF still counts: modify it and say in the
    summary that it is disabled (the owner toggles it in :mods).

    TIME BUDGET: about #{div(timeout_ms(BowserBrain.Settings.get("modsmith_timeout_ms")), 60_000)}
    minutes total, verification included. Work incrementally: install drafts early
    (put_payload / store_put), and return the envelope as soon as the core works —
    unfinished parts go in "notes". If time runs out you will be asked to return
    what you have; a partial working envelope beats a lost run.

    #{if scope == "browser" do
      """
      SCOPE RULE: Across Bowser. The current URL and DOM are a test page, not a host
      restriction. Do not narrow scope based on that page or earlier site-specific drafts.
      Make the feature available across websites within the owning profile. Use generic DOM
      handling and verify navigation/tab behavior, not just this one page. Provide a browser
      entry point for user-triggered features. Page effects may render inside each webpage;
      choose controls according to the requested experience rather than the test site's layout.
      """
    else
      """
    SCOPE RULE: a request about a specific page/site must be limited to that
    site by default. Payloads are auto host-scoped. A tier-"mod" for
    page-specific behavior MUST declare its host directly in a top-level defmodule:
      use BowserBrain.Mod, host: "#{host}"
    Quotes or function bodies do not count as declarations. Every declared site mod must match this host.
    This validates metadata only; Elixir code still has the runtime user's privileges.
    — events from tabs on other sites then never reach handle_event
    (subdomains included). Omit host: ONLY for genuinely browser-wide mods
    (tab docks, global chrome).

      """
    end}

    CONTROL PLACEMENT: for page/site-specific mods, default to compact IN-PAGE
    controls beside the content they affect (for example, beside search results).
    Keep the status and toggle accessible, visually consistent with the page, and
    confined to the requested site/demo scope. Do not add a browser-wide native
    toolbar, panel, or chrome button merely to control one site's filter. Native
    UI is appropriate for browser-wide features, an explicit owner request, or a
    concrete requirement that cannot be met in-page. Native API examples below
    demonstrate capabilities, not the default placement for page-specific mods.
    Give injected controls stable IDs and accessible names; avoid covering site
    navigation/content, exclude them from observers/classification, and clean them
    up when disabled/replaced. Keep a way to re-enable a paused filter.


    MOD API (for tier "mod"):
    defmodule MyMod do use BowserBrain.Mod          # add host: "site" per SCOPE RULE
      def init_mod(_opts), do: %{}                # state
      def handle_event(event, state), do: state   # events are string-keyed maps
    end
    Events: "url_changed"(url,webview) "title_changed"(title) "load_status"(status 0|2)
    "chrome_click"(id) "omnibar_command"(text) "store_changed"(mod,key) "page"(payload via window.bowser.emit in
    injected JS) "tab_opened"(webview,opener,profile,order — native tab IDs in display order) "tabs_reordered"(order — native tab IDs in display order) "tab_activated"(webview) "webview_closed"(webview) "hello" "mod_reloaded".
    tab_opened, tab_activated and entries in hello.tabs can include last_active_at in Unix seconds.
    webview_closed includes archived: true when the profile's inactivity policy archived the tab.
    HOT RELOAD: init_mod is NOT called again. Define state_version/0 (default 0).
    When changing the state shape, increment it and implement migrate_state(old_version, state)
    returning {:ok, migrated_state} or {:error, reason}. Implement validate_state(state)
    returning :ok or {:error, reason}. These callbacks run in a disposable compiler BEAM
    without browser services and MUST be pure data transformations: no UI, storage,
    network, processes or other side effects. State must contain data, not PIDs, refs,
    ports or functions. Default migration accepts only an unchanged version.
    Failed compilation/migration/validation leaves the running mod code and state intact;
    queued events resume after activation. Handle mod_reloaded to reassert UI after success.
    Example: def state_version, do: 1
    def migrate_state(0, state), do: {:ok, Map.put_new(state, :view, :welcome)}
    def migrate_state(1, state), do: {:ok, state}
    def validate_state(%{view: _}), do: :ok
    def validate_state(_), do: {:error, :invalid_state}
    SCRIPT WORLDS: Page.set_scripts/1,2 and Page.eval/1,2 default to isolated JavaScript, sharing DOM but not page globals. Explicit world: :page opts into website globals/patching; scripts and eval must select the same world to share mod variables. Injected payloads have function scope; put shared state on globalThis. Persistent site/saved-app JS opts in with // bowser-world: page as first nonblank line after any host-managed metadata. CSS remains isolated. Native injection enforces the declared mod/site host (saved apps exact origin). No private DOM data: websites can read DOM changes in either world.
    ELIXIR AUDIT IS AUTOMATIC: Call put_mod(name, content) with your draft. Bowser runs a separate tool-free LLM audit INSIDE that tool call before writing or compiling. There is deliberately no audit tool for you to invoke and no separate reviewer to locate. The final files envelope also triggers the same gate. Do not infer that auditing is unavailable from the tool list; only report an audit failure actually returned by put_mod or the final installer. Only explicit exact-source approval permits activation; reject/uncertain/unavailable/malformed/timeout blocks it. Never claim runtime verification if audit fails. Accepted mods still have full OS privileges; this is not a sandbox.

    APIs: BowserBrain.Browser.navigate(url); BowserBrain.Page.eval(js, webview: 0) ->
    {:ok,val} | {:error,reason}; Page.set_styles([css]); Page.set_scripts([js]) (engine-injected, owner-keyed);
    Page.eval/1,2 and page_eval results must be plain JSON-compatible data. Circular references, non-finite numbers, nesting deeper than 64 levels, or more than 100,000 values return an explicit error. Extract needed fields or request smaller batches.
    Disabling/deleting a mod removes its registered scripts and styles and reloads affected pages; Store data survives.
    LIVE SITE UPDATES: In a host-scoped Elixir mod's init_mod, register
    BowserBrain.Page.watch_network([%{id: "jobs", transport: :websocket, endpoint: "wss://live.example.org/jobs"},
      %{id: "updates", transport: :sse, endpoint: "https://example.org/events", event: "build"}]).
    Page.watch_network/1 returns :ok, replaces only this mod's watches, and [] stops delivery.
    Invalid rules raise ArgumentError. Max 16, unique string ids and optional SSE event names
    (1..64 ASCII letters, digits, dot, colon, underscore or hyphen). Use :websocket with wss,
    :sse (default event "message"), :fetch or :xhr with https. Exact endpoint origin and path
    only (max 1024 bytes), no credentials, query or fragment. Use a verified endpoint.
    Applies at the NEXT document load on this profile's exact HTTPS host (standard port).
    No automatic reload. Supports main-window JS in regular tabs, including loaded background
    tabs. Excludes workers, frames, saved apps and ephemeral sessions. For ongoing monitoring
    use Surface.create_tab/2 only if requested, track the created tab and respect closure.
    A closed, discarded or sleeping page cannot reliably signal. No replay or extra connection.
    Match handle_event(%{"event" => "network", "id" => "jobs", "webview" => wv}, state).
    Includes "profile" and "transport" strings, HTTP "status" for fetch/XHR final responses.
    No response bodies, message contents, URLs, headers or cookies. Bursts coalesce (~100 ms).
    Signals are untrusted hints. Re-read the relevant UI with Page.eval/2 on wv, or use a
    scoped MutationObserver for delayed rendering. Verify identity, seed initial state silently,
    deduplicate transitions using Store, and notify only for a verified change. Never infer
    success from a frame or HTTP 200. Verify actual delivery and cleanup before claiming success.
    BowserBrain.Chrome.notify("Build finished", "The checks passed.") sends a macOS
    notification from Bowser. Use it in the Elixir mod when an event occurs.
    For a clickable alert use Chrome.notify(title, body, url: destination). Pass the
    exact trusted item URL. A click focuses the matching tab or opens a new one
    in this mod's profile. No external notification helper is needed. For a button
    or command that should navigate immediately, call Chrome.open_or_focus(destination).
    Both require an absolute HTTP(S) URL up to 8192 UTF-8 bytes without credentials.
    Never pass a profile override. Use the mod's Task to preserve the profile and
    avoid blocking during first-use permission prompts. Verify click routing separately
    from OS acceptance. Do not claim a banner was seen based on :ok.
    Returns :ok on OS acceptance or {:error, reason}, including "permission_denied".
    The title must be nonblank (max 256 UTF-8 bytes), body max 4096 UTF-8 bytes.
    BowserBrain.Chrome.add_button(id, title, symbol: "sfsymbol");
    Chrome.put_toolbar("status", BowserBrain.View.hstack([
      BowserBrain.View.text("Ready"), BowserBrain.View.button("Action", event: "action")]),
      edge: :bottom, size: 28, style: %{background: "#C0C0C0", foreground: "#000000", border: "#808080"}).
    Native bars support edge: :top/:bottom/:left/:right; size: 16..200 for top/bottom, 16..800 for left/right
    (height horizontally, width vertically). Use normal View DSL controls.
    They reserve webpage space rather than cover content. All browser windows
    inherit them; clicks are surface events with surface: "toolbar:status",
    id: the control event, and webview: the clicked window's active tab.
    Call in init_mod and mod_reloaded. Chrome.remove_toolbar(id) removes your
    bar; ownership cleanup and reconnect replay are automatic. Same ids shadow
    older owners. Up to 16 bars; ids sort alphabetically within each edge.
    Toolbars are browser-wide; for per-tab labels update on tab_activated.
    Use the toolbars MCP tool to inspect state after put_mod. No screenshot claim.
    Full-window borders use Chrome.set_theme keys window_border: "#808080",
    window_border_width: 0..12, window_border_style: "flat" or "beveled".
    These draw an inner outline on ALL four edges and reserve border space;
    they do not change macOS window shape, shadow, or native traffic lights.
    BowserBrain.Chrome.set_theme(%{background: "#0047AB", foreground: "#FFFFFF",
      button_background: "#C0C0C0", button_foreground: "#101010", accent: "#FFD700",
      address_background: "#FFFFFF", address_foreground: "#101010", controls_side: "left",
      border: "#808080", button_style: "beveled", show_navigation: true,
      title_size: 13, corner_radius: 2}) -> :ok | {:error, :invalid_theme}.
    THIS STYLES THE NATIVE BROWSER SHELL, not websites. Browser skins (including
    classic AOL colors and silver beveled navigation buttons) ARE in scope:
    create a browser-wide tier-mod and call set_theme in init_mod and on
    mod_reloaded. Keys are optional; colors MUST be #rrggbb; button_style is
    "flat" or "beveled"; title_size 9..16; corner_radius 0..12; show_navigation
    pins navigation when true and reveals on hover when false. controls_side is "left"
    or "right" and moves the command and navigation controls together. address_background
    and address_foreground style the address field. The address and profile stay native.
    No arbitrary native CSS. There is no native
    tab strip: tab UI is a separate mod Surface. Do not claim to have styled
    tabs with set_theme. Chrome.theme() reads the effective map;
    Chrome.reset_theme() removes only the caller's theme. Themes replay on
    reconnect and are automatically removed when their owning mod stops, so
    Disable and file Undo restore the previous skin. Do not persist them in settings.
    The shell_theme MCP tool reads the brain's effective theme; this is state
    verification, not a screenshot. Never report visual checks you did not perform.
    BowserBrain.Chrome.add_menu_item(id, title, key: "e"?) — item in the native View
    menu (key: optional single-char ⌘-equivalent); clicks arrive as "chrome_click"(id)
    exactly like buttons; Chrome.remove_menu_item(id). The View menu already has
    Reload ⌘R, Actual Size/Zoom In/Out ⌘0/⌘+/⌘-, Enter Full Screen — never duplicate those.
    BowserBrain.Surface.show(id, view, title: "T", anchor: :right_of_main) with
    import BowserBrain.View: vstack/hstack(list, opts), text(v, style: :title|:caption),
    scroll(content, opts) (1,2): a bounded native viewport around one tree.
    axis: :vertical (default), :horizontal or :both; indicators: true (default).
    Default viewport height is 320 points. Set height: or max_height:, or
    fill_height: true inside a bounded, full-height parent. Use stable key: on
    the scroll node and record IDs on repeated children to retain position.
    Growing collections MUST have a bounded scroll viewport; stacks/grids alone
    do not scroll. Keep headings and creation controls outside the scroll node:
    vstack([text("Recent", style: :caption), scroll(vstack(rows), key: :items,
      height: 320), action("Add item", event: :add)]).
    Verify short and overflowing lists, reach the last row, and interact there.
    Other builders:
    button(label, event:, payload:, active:, symbol:, indent:), slider(event, min:, max:,
    value:, label:), textfield(event, placeholder:, value:), colorpicker(event, value: "#rrggbb",
    label:) (sends "#rrggbb", debounced), divider(), particles(chars: ["♪"],
    rate: 3.0, active: bool). Surface events arrive as
    %{"event"=>"surface","surface"=>id,"id"=>ev,"value"=>v}.
    NATIVE SETTINGS: Surface.show(id, tree, kind: :settings, title: "T", order: 30)
    registers a native preferences category. Use fields([field("Name:", input(:name),
    key: :name), ...]) for aligned forms, grid(children, columns: 3), group(label, tree),
    and list_detail([%{id: "work", title: "Work", symbol: "briefcase", detail: tree}]).
    form("unique-form-key", string_keyed_values, content, event: :save, required: [:name],
    response: state.response) keeps local drafts and supplies Save/Revert. input(name,
    kind: :text|:multiline|:toggle|:color|:choice, label: ...) binds to that draft; choice options are
    [%{value: "star", label: "Star", symbol: "star"}] (or path: for images), columns: 4.
    Save's event value is %{"request_id"=>uuid,"values"=>draft}. Validate/persist in
    the brain, update values, and re-show the form with response:
    form_response(uuid, {:ok, saved_values}) or {:error, %{"field"=>"message"}}.
    Use require_changes: false for creation. sheet(key, label, tree, width: 480) and
    popover(key, label, tree, width: 320) present trees natively; popover inputs inherit
    their enclosing form. Sheet forms can set dismiss_on_success: true and
    dismiss_on_cancel: true, cancel_label: "Cancel". action(label, event:, role: :primary
    or :destructive, disabled:, shortcut: :default|:cancel) is a native button;
    action(label, action: :dismiss) closes a presentation. Use ui(node, key: stable_id,
    padding: 16, fill_width: true, min_width: 200, accessibility_label: ..., help: ...)
    for shared options. Give reordered siblings stable keys; form keys must be unique
    across the surface. Use text(..., style: :heading) for settings headings. Layout
    settings as focused editors and separate creation sheets, not a stack of every
    editable record. button() creates a panel row, not a native form action.
    NATIVE COMPOSITION: state(key, values, content, opts) (arities 3,4) is a local
    state scope with no imposed controls. tracked_fields: [:body] makes only the
    document dirty, excluding UI choices like mode; default tracks all fields.
    Submit still includes all values. Keys are unique per surface and stable
    per document. Toolbar scopes are isolated per window. Removing the toolbar or
    closing its window releases state. Any mod function can return a reusable
    component tree; compose controls freely instead of building feature widgets.
    editor(field, opts) (1,2) is ONLY a native multiline editing surface: label:,
    placeholder:, monospaced:, shared sizing. It has native selection, clipboard,
    wrapping and undo; no built-in formatting bar, mode selector or Save button.
    preview(field, opts) (1,2) independently renders the current local string as
    Markdown: headings/bullets/quotes/fenced code/inline emphasis/code/link labels;
    no HTML execution, remote images, link activation or tables.
    selector(field, options, opts) (2,3) binds a local string field; options are
    [%{value: "write", label: "Write"}, %{value: "preview", label: "Preview"}],
    style: :segmented (default) or :menu, label: for accessibility.
    switch(field, cases, opts) (2,3) shows the matching local string value; cases
    are [%{key: "write", value: "write", content: tree}, ...]. Hidden branches stay
    mounted to preserve undo/selection, reserve maximum branch size, and cannot
    receive input. flow(children, opts) (1,2) wraps ANY children, spacing: default 6.
    spacer/0,1 takes min:. Use adaptive layout; don't put overflowing tool rows
    behind horizontal scrollbars. image/1 accepts a symbol OR [symbol:, size:].
    action(label, opts) (1,2) accepts symbol:, label_style: :icon, button_style:
    :plain/:borderless/:bordered, help:, sizing and command: command(op, opts).
    command/1,2 targets the nearest state/form, not global IDs. Ops:
    set(field:, value:), toggle(field:), wrap(field:, prefix:, suffix:),
    insert(field:, text:), select(field:, location:, length:) using UTF-16 ranges,
    undo(field:), redo(field:), reset(), discard(), snapshot(fields: [strings]),
    submit(required: [strings], labels: map). Editing needs a mounted enabled editor.
    set/toggle/editing remain local. snapshot emits only requested values and editor
    selections; submit emits request_id + values; discard confirms dirty-state
    loss and emits if accepted. These use the action's event. Other commands emit
    nothing. Commands are ignored during pending submissions. Acknowledge via
    form_response/2 and state(..., response: reply); errors retain drafts.
    form/3,4 retains default controls; controls: false allows custom save controls.
    Example: action("Bold", symbol: "bold", label_style: :icon, button_style: :plain,
      command: command(:wrap, field: "body", prefix: "**", suffix: "**"));
    place this anywhere inside state("doc-42", %{"body" => text}, tree).
    Shared ui/2 styles: adaptive foreground/background/border colors, corner_radius,
    font_size: 8..72 points, control_size: :regular/:small/:mini, existing sizing/
    padding/alignment. Editor font_size/foreground/background style its native text.
    Set fill_height: true on editor, scope and enclosing layout for full-height UI.
    Native components assembled from these primitives hot-reload as ordinary mod
    functions. New native rendering/input capabilities still require a shell
    implementation; arbitrary Swift/dylib loading is not exposed.
    Keep private data in Store and native state/events, never Page.eval, scripts
    or page-origin handlers. Use JSON (built in), not Jason (not installed).
    Verify actual typing, commands, saving/reopening, appearance at narrow widths.

    PRIVILEGED COOKIE API: Bridge.get_cookies(url, timeout \\ 5000) reads only the caller profile (active profile for core callers). Bridge.get_cookies_for(url, profile, timeout \\ 5000) and Bridge.set_cookie(url, cookie, profile \\ nil) reject cross-profile scoped callers. Targets must be HTTP(S) with a host and no credentials. Reads include HttpOnly cookies for native browser tools; never expose these to page JavaScript or third-party services. These API checks are not a sandbox for arbitrary Elixir.

    NATIVE APPEARANCE: Prefer semantic colors over fixed hex in native mod UI:
    :text, :secondary_text, :surface, :editor_background, :control_background,
    :separator, :accent, :selection, :selected_text, :disabled_text, :error.
    Colors resolve against the effective WINDOW appearance (which can follow page
    tint), including increased contrast. Optional custom colors are maps with
    required light/dark and optional high_contrast_light/high_contrast_dark keys;
    omitted contrast variants fall back to the matching normal variant. Values
    can be #rrggbb, role/token names, or nested maps (at most 8 levels).
    palette(colors, content, opts) (2,3), or ui(node, palette: colors), scopes names
    to a subtree; nested palettes override supplied names and inherit the rest.
    At most 64 entries per palette; names start with a lowercase letter, followed
    by lowercase letters/digits/underscores, at most 64 characters. References
    between tokens are allowed; missing/cyclic references fall back semantically.
    Example: palette(%{accent: %{light: "#7253A1", dark: "#C2A7F0"},
      editor_background: :surface}, tree). Editors, previews, captions, controls
    and presentations share the palette. Override text/surface together when
    choosing custom backgrounds; editor caret and selection are also adaptive.
    Chrome.put_toolbar style accepts adaptive foreground/background/border/accent
    plus palette:. Chrome.set_theme has a separate browser-shell color contract.
    Fixed hex stays literal in every mode. Do not generate one appearance's fixed
    background mixed with the other's native text. Prefer SF Symbols over fixed
    icon assets; artwork is not automatically recolored. Test light, dark and
    increased contrast, plus switching while retaining drafts and selection.

    COMPOSABLE WEBSITE LAYOUT: alias BowserBrain.{Layout, Surface}.
    Surface.create_tab(wv, url) -> {:ok, state} with "created" => background tab ID.
    Build arbitrary arrangements from Layout.webview(id, opts \\ []),
    Layout.row(children, opts \\ []), and Layout.column(children, opts \\ []).
    Nest rows (left-to-right) and columns (top-to-bottom) as needed. Every node
    accepts weight: (any positive relative value, default 1), min_width: and
    min_height: (nonnegative points, default 0). Containers additionally accept
    resizable: true/false (default true) to enable/fix their native dividers.
    Example: Layout.row([Layout.webview(a, weight: 2),
      Layout.column([Layout.webview(b), Layout.webview(c, min_height: 180)])]).
    Surface.layout(wv, tree) applies the tree atomically; Surface.tab_layout(wv)
    returns "tabs", "panes", "active", and "tree" with CURRENT divider weights;
    Surface.reset_layout(wv) returns to the active page without closing tabs.
    Surface calls return {:ok, state} or {:error, reason}; handle errors.
    Leaves are unique existing tab IDs in the same window/profile. The structural
    budget is 16 levels and 256 nodes, not a prescribed pane count or template.
    Website views keep DOM/navigation/login state. Minimum sizes are honored
    when they fit; an undersized window compresses them proportionally.
    Clicking a leaf selects it for navigation. Closing a tab prunes only that
    leaf and simplifies single-child containers. Selecting a tab outside the
    tree resets layout. Saved apps excluded. Layout ends with the native window.
    Use website_layout MCP actions get/create_tab/set/reset. set takes JSON tree:
    {"type":"row","children":[{"type":"webview","webview":a},
      {"type":"column","children":[{"type":"webview","webview":b},
        {"type":"webview","webview":c,"min_height":180}]}]}.
    All node options use the same snake_case keys. Runtime layout/tab creation
    is not file Undo. Build apply/reset controls, reuse IDs from get, refresh IDs
    after hello, and avoid creating tabs on every init/activation event.
    Compose the user's requested layout with these primitives; do not defer
    resizable website-layout requests to a resident agent.

    NATIVE DEPENDENCIES: discover_native_tools(names: ["tool-name", "companion-tool"])
    locates executables without running or installing them. Inspect maintained tools
    before rebuilding complex protocols in page JavaScript or claiming they are missing.
    Native mods resolve with BowserBrain.NativeTools.find_executable(name), returning
    an absolute path or nil, and use System.cmd(path, args,
      env: BowserBrain.NativeTools.environment(), stderr_to_stdout: true).
    The environment adds standard macOS/Homebrew/user-local bin locations so companion
    executables can be found too; no browser restart is needed after installing a tool.
    Use argument arrays, validate untrusted URLs/paths against the feature's scope,
    separate options from operands with -- where supported, and bound runtime/output
    with cleanup and cancellation. These helpers do not sandbox execution or replace
    put_mod security review. Discovery alone does not verify the requested outcome.
    If tools are absent, offer an explicit installation choice; never invent a service
    endpoint from browser settings. A failed browser fetch does not prove a local
    service is down. Honor saved-app limits: native mods are desktop-only.

    OWNER CHOICES: ask_user(question:, detail:, options: [%{label:, description:}])
    presents 2–5 distinct choices plus a custom reply in ModSmith. Use it only when
    a necessary owner decision blocks progress. After success end the turn immediately;
    do not continue tools or assume an answer. The saved choice resumes this same mod
    conversation. Options are plain language, never code or implicit permission grants.

    PAGE SCREENSHOTS: page_screenshot(webview:, max_width: 1280) captures the loaded
    viewport directly from WebKit as an image, with no screen-recording permission.
    It excludes browser chrome and other apps. Use list_tabs IDs; a scoped run pins
    its own page. Saved apps capture their own page only. Coordinates are viewport
    points; point_width/point_height and scale map resized pixels. This is a viewport
    snapshot, not full-page capture. Protected video may be omitted by WebKit.
    NATIVE VERIFICATION: native_screenshot captures the selected visible browser
    window, including native toolbar pixels, and returns an image and window id.
    Use native_click(x:, y:, window:) on controls visible in that screenshot;
    coordinates are window points from top-left. Screenshot again after clicking.
    These tools target the browser window, not separate floating panels or websites.
    A capture permission error is a verification limitation; do not claim success.
    NATIVE IMAGES: BowserBrain.View.image(path: "/absolute/path/logo.png", size: 48)
    displays an existing local image in a native Surface OR Chrome.put_toolbar
    view tree. For example hstack([image(path: "/absolute/path/logo.png", size: 48),
    text("Welcome")]) is valid toolbar content; use enough toolbar height for
    the image and padding. The current renderer sizes local images to a square
    of size x size points, so prepare square artwork to avoid distortion.
    image("globe") displays an SF Symbol; image(path: path, symbol: "photo", size: 48)
    uses the symbol as fallback if the file cannot be loaded. A bare string is
    a SYMBOL name, not an image path or URL. Standard button(...) and
    Chrome.add_button accept symbol icons, not arbitrary custom image labels.
    Custom local images in toolbar content ARE supported; never say native
    toolbars are restricted to system icons. Create original vector artwork using
    put_asset(name: "logo.svg", content: self-contained_svg_source), then use its
    returned image_path with View.image(path: image_path, size: 48). SVG is supported
    by the native image loader. Keep artwork self-contained (no scripts, external
    resources, or entities); use shapes, paths and inline colors. The tool records
    Undo history. Reference the installed relative asset path in final files.
    Raster uploads are not available here; existing accessible local PNG paths work.
    Never claim visual verification merely because an asset path is in a view tree.
    PANEL RULE: panel close is core behavior and suppresses automatic re-shows.
    The owner can reopen it through View > <title>; Surface.reshow(id)
    also explicitly restores it. No Panels mod is required.
    The panel chrome already shows the title and a close button —
    NEVER add a title text of your own. Panels size to their content (up to
    480px) and the owner can resize and move them; still prefer one item per
    row (vstack) over crowded hstacks, keep labels short, and put counts in a
    single caption line.
    STORE (durable memory across days and restarts): BowserBrain.Store.get(__MODULE__,
    "key", default) / put(__MODULE__, "key", value) / update(__MODULE__, "key", default,
    fn v -> ... end) / delete / all. Values are JSON-shaped and come back with STRING
    keys; one file per mod under ~/.bowser/data/. When the Store is written from
    outside the mod (you seeding with store_put, the owner editing) the mod gets
    "store_changed"(mod, key): a mod that renders a panel from the Store MUST handle
    it by re-rendering. Always REMOVE the fixtures you seeded when done, and the
    panel will follow. Anything that must survive a restart
    (who you followed and when, counters, owner choices) lives here, never only in
    process state. Timestamps: System.system_time(:second) integers.
    ACTION BUDGET: before ANY automated site action (follow, unfollow, like, post, DM)
    call BowserBrain.Budget.take(__MODULE__, host) and STOP on {:error, :exhausted}
    (surface it; never bypass). The owner can tune the cap with `:set action_budget N`
    (default 30 per mod per host per day).
    CHOOSING JEV: infer this from the requested behavior, not whether the owner
    names an API. Use runtime Jev judgments for semantic filtering/classification
    of changing content: scams, suspicious listings, poor-quality products,
    unfamiliar brands, AI slop, engagement bait, relevance, or claim plausibility.
    Exact rules (hide this sidebar, match this literal phrase, price below a number)
    should use deterministic DOM/CSS/code without AI calls. For mixed requests,
    combine deterministic checks with Jev only for the subjective judgments.
    A Jev tool call during creation only tests the approach; the INSTALLED mod
    must call BowserBrain.Jev.evaluate for new/changed items at runtime. Use the
    Elixir mod tier and the server-backed primitive, not page-JS API calls, provider
    secrets, baked-in sample answers, or a keyword list pretending to be semantic
    classification. Reuse existing filter mechanics where they fit the actual DOM.
    Inspect item text and structure first. Make ONE Jev request per listing/post,
    with only that item in state and questions explicitly about it. Never combine
    multiple listings in one Jev request. Cache valid confident decisions by item
    content plus criteria version; missing/invalid answers are not keep decisions
    and must not be cached. Bound
    workers, leave uncertain/error cases visible and make filtering reversible.
    ADAPTIVE JEV MODS: automatically consider correction-based personalization when
    building subjective preference mods (filters, ranking, recommendations).
    Default to lightweight, optional in-page correction controls such as Keep/Hide
    or More/Less like this where they fit the requested UI. Honor requests for fixed
    behavior or no feedback. Do not add learning UI to objective rules or simple
    layout changes, and do not require ratings before the mod works.
    Learn only from explicit user feedback, never silence, browsing, model guesses,
    or service errors. Persist the clean item snapshot, user label and optional
    reason in Store; keep user corrections separate from cached model predictions.
    Exact-item corrections take precedence. Never infer a brand-wide rule from a
    single item correction unless the user explicitly requests that scope.
    For new items, include a small bounded set of relevant user-labeled examples
    in structured state or instructions, clearly separate from the current item;
    ask Jev to judge ONLY the current item using those preferences. There is no
    training_examples parameter or documented model-training endpoint. This is
    remembered feedback plus context, not model-weight training. Keep requests
    within 32 KiB; one target item per call, with examples as supporting context.
    Offer undo/edit/reset of feedback and a way to pause personalization. Version
    preferences and include that version plus clean content and criteria in cache
    keys; discard stale in-flight results after feedback changes. Changing a
    correction must affect subsequent judgments, not just the same item's cache.
    Exclude injected controls from extracted content and observers; feedback must
    not create a self-triggering rescan loop. Keep service failures separate from
    genuine uncertainty; never ask the user to label an item because a request failed.
    VERIFY ADAPTATION: check correction persistence and undo/reset, exact overrides,
    cache invalidation and fresh classification of a DIFFERENT relevant item using
    the saved examples. Use separate labeled cases to assess generalization; do
    not claim improved accuracy from replaying the corrected item. Clean up test
    feedback and fixtures, preserve real user feedback, and report unverified
    generalization honestly. No guarantee that examples improve every judgment.

    VISIBLE FILTER STATUS: Jev filters must show evaluation progress by default,
    next to their in-page toggle, without requiring the owner to ask. For example:
    "16 found · 12 evaluated · 3 hidden" and "4 pending" while work remains.
    Found means unique eligible items detected for the current page/feed, not DOM
    scans or observer callbacks. Evaluated means valid completed Jev judgments for
    the current item content/criteria (including keep and uncertain judgments),
    never merely queued/emitted requests. Matching cached judgments count as
    evaluated; indicate how many were reused (e.g. "8 cached") so reuse is not
    presented as fresh API calls. Failed/malformed responses do not count as
    evaluated. Show pending, uncertain, and failed counts when nonzero; explain
    paused/unavailable/application-error states instead of silently showing zero.
    Hidden counts items actually hidden now, not planned hide decisions. All-keep
    is a normal completed outcome: "16 found · 16 evaluated · 0 hidden". Zero
    detected must say "No matching items found", not imply a successful review.
    Deduplicate by item identity plus content/criteria version, never inflate counts
    on mutation/retry/reload. Update counts for arrivals, edits, removals and toggles;
    reset on navigation and keep each tab's status separate. Verify these visible
    counts against controlled keep/hide, pending/error, cache-hit and edited-item
    cases. Exclude temporary test items from lasting counters and clean them up.
    CONTINUOUS FILTERING: treat a filter as a live behavior, never a one-time
    cleanup of the initial DOM. Detect arriving items and edits to existing items
    (including infinite scroll, SPA navigation and recycled/virtualized cards).
    Page-hook performance is part of verification. Make mounting idempotent: reuse
    existing controls; never remove/reinsert a control on every observer callback.
    Narrow the observed subtree and ignore your own DOM mutations. Use the injected
    MutationObserver constructor (not window.MutationObserver/globalThis.MutationObserver).
    Bowser pauses that script's observers if a chain exceeds 100 callbacks or 50ms
    of callback work before yielding. This is cooperative protection, not preemption
    of one non-returning callback. Check fresh mod_diagnostics for script_paused /
    observer_loop, and verify the page remains responsive after installation and
    repeated updates. A paused hook is a failed check; repair it and verify again.
    Prefer a scoped, debounced MutationObserver; avoid observing your own filter
    UI/style changes in a feedback loop. Send newly discovered/changed item text
    to the Elixir mod and call Jev at runtime through Bowser's server. Deduplicate
    queued/in-flight work and cache by relevant content plus filter criteria,
    not just DOM node or item ID. Bound queues and concurrency; process arrivals
    during an active batch afterward rather than dropping them. Apply a returned
    judgment only if the item still has the same content, scope and criteria.
    Keep pending, uncertain and failed reviews visible; retry transient failures
    with bounded backoff, not on every DOM mutation. Restore an item's visibility
    when its content changes until its new judgment is ready. Reattach on reload
    and navigation, and remove observers/timers/listeners when disabled or replaced.
    Prioritize verification of a newly inserted listing/post and an edited or
    recycled item, alongside an ordinary item that should stay visible. Clean up
    temporary test content and its cached judgments. Report any unverified case.
    PIPELINE VERIFICATION: zero hidden items is valid: every current item may be a keep.
    window.bowser.emit submits asynchronously; returning does not acknowledge mod
    handling. Missing transport throws; do not catch and discard it or mark unsent
    candidates completed. Inspect fresh delivery receipts before drawing conclusions.
    Never demand that a real listing be removed to pass. Inspect mod_diagnostics(mod:
    "YourModule") before concluding delivery failed. Runtime records page_received,
    page_handled/page_error, and Jev calls made directly by a registered mod.
    page_handled only means the callback returned, NOT that a payload matched or
    classification succeeded. Absence of Store decisions is not proof events were lost.
    BowserBrain.ModLog.stage(__MODULE__, :applied, evaluated_count, webview: id)
    records verified result application (keep included). Only record after Page.eval
    returns a receipt confirming processed count and unchanged item identities/content;
    use :apply_error otherwise. stage/2,3,4 accepts a nonnegative count (default 1),
    options webview: integer and error: reason. Allowed stages: page_received,
    page_handled, page_error, jev_started, jev_ok, jev_error, applied, apply_error,
    script_paused (native observer-loop protection).
    Jev calls in callbacks and Task workers are attributed automatically; do not
    duplicate their jev_started/jev_ok/jev_error receipts. Never
    log page text, prompts, keys or raw error bodies. Diagnostic receipts are a bounded
    global ring (1000), with the most recent 100 per mod; compare fresh timestamps and
    target webview, not historical counts. Unknown errors are recorded as other.
    On failed checks, locate the stage, fix the code and retest before returning.
    Do not swallow Jev or Page.eval errors or permanently mark failed work completed.
    Verify transport and application separately from probabilistic classification:
    use temporary synthetic items and known keep/hide decisions for mechanics, without
    substituting fixture answers in the real classifier. Remove fixtures and their
    cache entries in cleanup, including failed checks. Verify new and edited content,
    all-keep outcomes, and errors remaining visible. No screenshot or hidden-count
    alone proves correct evaluation; do not repeatedly call Jev hoping for a hide.
    Treat brand familiarity and quality as uncertain signals: unfamiliar alone
    is not proof of a scam, and listing text cannot establish real-world quality.
    Honor an explicit request to remove unfamiliar brands as a separate preference,
    without labelling every removed item fraudulent. Do not invent brand reputation
    or independent product-test evidence. Verify ordinary items remain visible.
    JEV (fast typed content judgments): BowserBrain.Jev.evaluate(state, questions)
    returns {:ok, %{"answers" => answers, "model" => model, ...}} or {:error, reason}.
    Uses the Bowser account through the server; no TypeSafe key belongs in a mod.
    Sends the supplied state to TypeSafe: include only text the owner asked to
    classify, not credentials, private form fields, DMs or unrelated page data.
    State is a string/map/list; questions is a map of 1–16 IDs to objects with
    string keys. Each object has "type" (noul|choice|score) and "instructions"
    (string/map/list). Choice requires "criteria" map (2–32 options); Score needs
    an ordered list (2–10 levels); Noul optionally accepts {"true": ..., "false": ...}.
    Total request <=32 KiB. Noul answers have "noul" probability; Choice/Score
    have "choice"/"score", "probabilities", "confidence". Missing/uncertain
    results must leave content visible. Multiple questions may concern ONE item,
    never multiple items per request. Cache valid decisions, bound
    concurrency and avoid blocking mod event callbacks. Classifiers do not prove
    AI authorship. No additional asset or renderer limits are introduced.
    SETTINGS (for API keys etc.): in init_mod declare what you need —
    BowserBrain.Settings.declare("service_api_key", secret: true, about: "why/what for")
    — the owner fills it in Settings under Mod settings; only explicitly declared
    mod keys appear there. Bowser manages its own AI access; service
    endpoints, model overrides and timeouts are not mod preferences. Read with
    BowserBrain.Settings.get("service_api_key") (nil until set; degrade gracefully
    and surface a hint). Never hardcode credentials. Surface.show also takes
    kind: :toolbar_overlay — a click-through effects layer over the browser's real
    toolbar (pair with particles for chrome effects) — and kind: :edge (edge: :left|:right,
    peek: px, width: px, attach: :window|:screen — :screen = macOS-Dock style): an edge
    surface, mostly hidden, sliding into view on cursor proximity. Pair :edge with
    magnify_strip(items, size: px, magnify: SCALE MULTIPLIER like 2.0 (NOT pixels),
    event:) — items are [%{id:, path: (icon file) or symbol:, active:, title:,
    dim: (0–1 icon opacity, tab aging), glow: (0–1 warm recency halo),
    tint: "#rrggbb"? (per-URL corner dot)}]; the
    shell natively handles dock-style proximity magnification, emitting select events
    (value = item id). tint draws a colored corner dot that stays vivid on
    dimmed items. Strip options: header: / footer: ordinary view trees,
    header_height: / footer_height: points (0–240, default 48), header_outside: true
    excludes the header from the notch backing, chrome: "notch", background: hex.
    The pointer anchors a smooth lens that enlarges icons and opens space between
    neighboring rows. Overflowing strips scroll with fixed header/footer slots
    and a stable scroll range during hover. Reduced motion disables magnification.
    Changing the active item scrolls it into view. Active items use a clear
    accent-colored outline instead of the recency halo and share the strip's lens motion.
    profile_avatar(profile_id) / profile_avatar(profile_id, opts), and
    profile_name(profile_id) / profile_name(profile_id, opts),
    bind to local profile identity (no remote asset URL); size: points (8–128).
    Avatar badge: true adds 7pt padding, a black circle and profile-tint border;
    size: 18 gives a 32pt badge. Name accepts color: hex and shared ui layout opts.
    Example: magnify_strip(items, header: profile_avatar("default", size: 18,
    badge: true), header_height: 82, header_outside: true, chrome: "notch").
    New renderer options require a native build supporting them.
    EXACT hello shape: %{"event"=>"hello", "tabs"=>[%{"id"=>wv,
    "url"=>u|nil, "title"=>t?, "favicon"=>path?}], "active"=>wv? (TOP-LEVEL)}. Live
    favicon updates: "favicon_changed" {webview, path}. Focus/close tabs with
    BowserBrain.Surface.activate_tab(wv) / Surface.close_tab(wv).
    There is NO native tab bar: one window holds N in-memory webviews and tab UI
    is entirely mod-owned. Website layout primitives can mount several together. Chrome.open_tab(url, activate: false) makes a tab;
    Surface.activate_tab(wv) is what puts it on screen.
    Deferred and memory-unloaded tabs keep their IDs, URLs and icons but have no
    loaded DOM. page_eval/page_html and Bridge.eval_js return tab_unloaded for
    these tabs. Activate the tab and wait for its load_status 2 event before
    inspecting it. Selection restores its page and navigation history.
    IRON RULE: ALL engine/shell-side state (buttons, registered commands, hidden tab
    bar, surfaces, injected scripts) dies when the engine restarts — re-assert ALL of
    it in your "hello" handler, not just in init_mod (init often runs before the
    bridge connects and casts are silently dropped). Pages can push to mods via
    window.bowser.emit(payload) in injected JS -> event "page" {payload}.
    Emitted payloads use the same JSON conversion limits as Page.eval; invalid payloads are dropped and reported as console errors.

    CONTEXT:
    Current URL: #{url}
    Page digest: #{digest}
    Settings: browser/provider configuration is private plumbing, not a feature
    dependency catalog. Reuse feature settings referenced in this mod's existing
    source; declare new feature-specific settings with a clear purpose if needed.
    Existing payloads for #{host} (full content):
    #{existing_block}
    EXISTING MODS AND PAYLOADS, all sites (read_mod for full source):
    #{catalog}

    OWNER REQUEST: #{request}
    """
  end

  @finish_ms 240_000
  @doc "Run a fresh tool-free security reviewer, independent of generation history."
  def run_audit(prompt) do
    if BowserBrain.AI.route() == :cli, do: run_cli_audit(prompt), else: BowserBrain.DirectAgent.audit(prompt)
  end
  def run_verification(prompt, images \\ [], kind \\ "mod") do
    if BowserBrain.AI.route() == :cli do
      run_cli_audit(prompt, BowserBrain.ModVerification.instructions(kind))
    else
      content = [%{"type" => "input_text", "text" => prompt}] ++ Enum.flat_map(images, fn image ->
        [%{"type" => "input_text", "text" => "Image for receipt #{image.id}"},
         %{"type" => "input_image", "image_url" => "data:image/png;base64," <> image.data}]
      end)
      with {:ok, output} <- BowserBrain.DirectAgent.completion(BowserBrain.AI.route(),
        [%{"role" => "user", "content" => content}], [], BowserBrain.ModVerification.instructions(kind)) do
        {:ok, Enum.flat_map(output, &(&1["content"] || [])) |> Enum.map_join("", &(&1["text"] || ""))}
      end
    end
  end

  defp run_cli_audit(prompt, instructions \\ BowserBrain.ModAuditor.instructions()) do
    settings = BowserBrain.Settings.all()
    with claude when is_binary(claude) <- BowserBrain.Paths.claude_executable(),
         route when route == :cli or elem(route, 0) == :router <- auth_route(settings) do
      args = audit_args(prompt, instructions)
      case run_port(claude, args, claude_env(settings), 90_000, fn _ -> :ok end) do
        {:done, 0, events, _raw, _session} ->
          case stream_result(events) do
            {_, text} when is_binary(text) -> {:ok, text}
            _ -> {:error, :invalid_audit_response}
          end
        _ -> {:error, :audit_unavailable}
      end
    else
      _ -> {:error, :audit_unavailable}
    end
  rescue
    _ -> {:error, :audit_unavailable}
  end

  @doc false
  def audit_args(prompt, instructions \\ BowserBrain.ModAuditor.instructions()) do
    ["-p", prompt, "--output-format", "stream-json", "--verbose",
        "--tools", "", "--allowedTools", "", "--strict-mcp-config",
        "--mcp-config", JSON.encode!(%{mcpServers: %{}}), "--disable-slash-commands",
        "--no-session-persistence", "--setting-sources", "", "--settings",
        JSON.encode!(%{disableAllHooks: true, autoMemoryEnabled: false, claudeMdExcludes: ["**"]}),
        "--system-prompt", instructions] ++ model_args()
  end

  def run_claude(prompt, resume, on_progress, app) do
    if BowserBrain.AI.route() == :cli,
      do: verified_cli(prompt, if(is_binary(resume), do: resume), on_progress, app, 0),
      else: BowserBrain.DirectAgent.run(prompt, resume, on_progress, app)
  end
  defp verified_cli(prompt, resume, progress, app, retries) do
    case run_cli(prompt, resume, progress, app) do
      {session, {:output, output}} = result ->
        if Process.get(:modsmith_kind) == "task" and BowserBrain.ModVerification.active?(output),
          do: progress.("Checking the task result…")
        case BowserBrain.ModVerification.check(output, Process.get(:modsmith_run)) do
          :ok -> result
          {:error, reason} when retries < 2 ->
            progress.("Checking the outcome and repairing what remains…")
            verified_cli(prompt <> "\n" <> BowserBrain.ModVerification.correction(reason, Process.get(:modsmith_kind, "mod")), session, progress, app, retries + 1)
          {:error, reason} -> {session, {:output, BowserBrain.ModVerification.partial(output, reason, Process.get(:modsmith_kind, "mod"))}}
        end
      result -> result
    end
  end

  defp run_cli(prompt, resume, on_progress, app) do
    settings = BowserBrain.Settings.all()

    case {BowserBrain.Paths.claude_executable(), auth_route(settings)} do
      {nil, _route} ->
        {nil,
         {:error,
          "Claude Code is not installed or could not be found. Install its CLI, then retry. Router settings supply authentication but still require the CLI."}}

      {_claude, {:missing, key}} ->
        {nil,
         {:error,
          "router half-configured: `:set #{key} <value>` to finish, " <>
            "or clear both dodorouter settings to use your claude CLI login"}}

      {claude, _route} ->
        env = claude_env(settings)

        # stream-json (needs --verbose in --print mode): one JSON event per
        # line as the agent works, so progress narrates live instead of
        # arriving as one blob after ten minutes (bowser-browser-y7g).
        args =
          ["-p", prompt, "--output-format", "stream-json", "--verbose"] ++
            mcp_args(app) ++
            model_args() ++
            if(resume, do: ["--resume", resume], else: [])

        Logger.info(
          "modsmith: exec claude <#{byte_size(prompt)}B prompt> " <>
            "#{Enum.join(model_args(), " ")}#{if resume, do: " --resume #{resume}"} " <>
            "| env: #{Enum.map_join(env, ",", &elem(&1, 0))}"
        )

        timeout = timeout_ms(BowserBrain.Settings.get("modsmith_timeout_ms"))

        case run_port(claude, args, env, timeout, on_progress) do
          {:done, code, events, raw, known_session} ->
            completion(code, events, raw, known_session || resume)

          # Out of time with a known session: the work is in the CLI's
          # transcript — resume it and ask for the envelope NOW instead of
          # throwing the run away (the follow-tracker run died this way).
          {:timeout, session} when is_binary(session) ->
            on_progress.("⏱ time budget hit — asking for the envelope now")

            finish_args =
              [
                "-p",
                if(Process.get(:modsmith_kind) == "task", do: BowserBrain.PageTask.finish_instruction("this run reached its time limit"), else: finish_prompt()),
                "--output-format",
                "stream-json",
                "--verbose",
                "--resume",
                session
              ] ++
                mcp_args(app) ++ model_args()

            case run_port(claude, finish_args, env, @finish_ms, on_progress) do
              {:done, code, events, raw, known_session} ->
                completion(code, events, raw, known_session || session)

              _ ->
                {session,
                 {:error,
                  if(Process.get(:modsmith_kind) == "task",
                    do: "The task reached its time limit. Your progress is saved; resume to continue.",
                    else: "timed out after #{div(timeout, 1000)}s — session saved, :do+ to continue")}}
            end

          {:timeout, _none} ->
            {nil, {:error, "claude timed out after #{div(timeout, 1000)}s"}}
        end
    end
  end

  @doc false
  def completion(code, events, raw, known_session) do
    {session, text} = stream_result(events)
    failed = Enum.any?(events, &(&1["type"] == "result" and
      (&1["is_error"] == true or String.starts_with?(&1["subtype"] || "", "error"))))
    if code != 0 or failed do
      {session || known_session, {:error, failure_message(text || Enum.join(raw, " "))}}
    else
      {session || known_session, {:output, text || Enum.join(raw, "\n")}}
    end
  end

  @doc false
  def failure_message(detail) do
    detail = String.downcase(detail)
    cond do
      String.contains?(detail, ["401", "403", "api key", "authentication"]) ->
        "Authentication failed. Check the API key and endpoint in Settings, then retry."
      String.contains?(detail, ["429", "rate limit", "rate_limit"]) ->
        "The service is rate limited. Wait a moment, then retry."
      String.contains?(detail, ["overloaded", "502", "503", "529"]) ->
        "The service is temporarily unavailable. Try again shortly."
      true -> "ModSmith could not finish this build. Check your connection and Settings, then retry."
    end
  end

  # Stop the worker's owned CLI ports before terminating its BEAM process.
  @doc false
  def stop_runner(pid) do
    case Process.info(pid, :links) do
      {:links, links} -> Enum.each(links, fn link -> if is_port(link), do: catch_close(link) end)
      _ -> :ok
    end
    Process.exit(pid, :kill)
  end

  @heartbeat_ms 30_000

  @doc "What a run that ran out of time is asked on resume. Public for tests."
  def finish_prompt do
    """
    TIME BUDGET EXCEEDED — stop working now. Reply with ONLY the JSON envelope
    (same contract) for whatever is complete and working. Reference unchanged
    installed drafts by path; include contents only for new or changed files, and describe what is unfinished in "notes". If nothing is usable
    yet, reply with a zero-file envelope explaining the blocker in plain language
    and the specific next step the owner can take. Do not mention internal agents.
    Keep the summary to one or two short sentences about what works and what is
    still unfinished or untested. Do not expose request counts or budget terminology.
    A run ending is not a request for an owner decision; use partial when work can
    continue without their input. Put actual observations in checks and concrete
    limitations in notes, without repeating the summary.
    """
  end

  # Launch the CLI and stream it. sh wrapper: claude waits 3s on the port's
  # dangling stdin without an explicit < /dev/null.
  defp run_port(claude, args, env, timeout, on_progress) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:line, 4_000_000},
        {:args, ["-c", ~s(exec "$0" "$@" < /dev/null), claude | args]},
        {:env, Enum.map(env, fn {k, v} -> {to_charlist(k), to_charlist(v)} end)}
      ])

    now = System.monotonic_time(:millisecond)

    stream_loop(port, now + timeout, on_progress, %{
      events: [],
      raw: [],
      partial: "",
      session: nil,
      started: now
    })
  end

  @doc false
  # Public so tests can drive it with a fake port tag (any ref works).
  def stream_loop(port, deadline, on_progress, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      catch_close(port)
      {:timeout, acc.session}
    else
      receive do
        {^port, {:data, {:noeol, chunk}}} ->
          stream_loop(port, deadline, on_progress, %{acc | partial: acc.partial <> chunk})

        {^port, {:data, {:eol, chunk}}} ->
          line = acc.partial <> chunk
          acc = %{acc | partial: ""}

          acc =
            case JSON.decode(line) do
              {:ok, event} when is_map(event) ->
                for text <- progress_lines(event), do: on_progress.(text)
                %{acc | events: [event | acc.events], session: session_of(event) || acc.session}

              _ ->
                if String.trim(line) == "",
                  do: acc,
                  else: %{acc | raw: Enum.take([line | acc.raw], 40)}
            end

          stream_loop(port, deadline, on_progress, acc)

        {^port, {:exit_status, code}} ->
          {:done, code, Enum.reverse(acc.events), Enum.reverse(acc.raw), acc.session}
      after
        min(remaining, @heartbeat_ms) ->
          # A long generation is one silent message: say we're alive.
          if remaining > @heartbeat_ms do
            elapsed = div(System.monotonic_time(:millisecond) - acc.started, 1000)
            on_progress.("… still working (#{elapsed}s, writing)")
          end

          stream_loop(port, deadline, on_progress, acc)
      end
    end
  end

  @doc "The CLI session id a stream announces (init or result event); nil otherwise. Public for tests."
  def session_of(%{"type" => "system", "session_id" => sid}) when is_binary(sid), do: sid
  def session_of(%{"type" => "result", "session_id" => sid}) when is_binary(sid), do: sid
  def session_of(_event), do: nil

  defp catch_close(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} -> terminate_cli(pid)
      _ -> :ok
    end
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp terminate_cli(pid) do
    # Include MCP subprocesses, which may outlive a closed stdout pipe.
    {output, 0} = System.cmd("/bin/ps", ["-axo", "pid=,ppid="])
    pairs = for line <- String.split(output, "\n"),
      [child, parent] <- [String.split(line)],
      do: {String.to_integer(child), String.to_integer(parent)}
    children = descendants(pairs, [pid], [])
    Enum.each(children ++ [pid], fn child ->
      System.cmd("/bin/kill", ["-KILL", Integer.to_string(child)], stderr_to_stdout: true)
    end)
  end

  defp descendants(_, [], found), do: found
  defp descendants(pairs, parents, found) do
    next = for {child, parent} <- pairs, parent in parents, child not in found, do: child
    descendants(pairs, next, next ++ found)
  end

  @doc """
  Human lines for one stream-json event: assistant prose (trimmed) and tool
  calls as `→ tool detail`. Nothing for system/user/result events. Public
  for tests.
  """
  def progress_lines(%{"type" => "assistant", "message" => %{"content" => content}})
      when is_list(content) do
    Enum.flat_map(content, fn
      %{"type" => "text", "text" => text} ->
        case text |> String.trim() |> String.replace(~r/\s+/, " ") do
          "" -> []
          t -> [String.slice(t, 0, 160)]
        end

      %{"type" => "tool_use", "name" => name} = call ->
        input = Map.get(call, "input", %{})
        tool = name |> String.replace_prefix("mcp__bowser__", "")

        detail =
          Enum.find_value(["path", "selector", "name", "js"], "", fn key ->
            case input[key] do
              v when is_binary(v) and v != "" ->
                v |> String.replace(~r/\s+/, " ") |> String.slice(0, 70)

              _ ->
                nil
            end
          end)

        [String.trim("→ #{tool} #{detail}")]

      _ ->
        []
    end)
  end

  def progress_lines(_event), do: []

  @doc """
  The final answer from a stream: `{session_id, text}` from the terminating
  result event, else the assistant's concatenated prose. Public for tests.
  """
  def stream_result(events) do
    case Enum.find(Enum.reverse(events), &(&1["type"] == "result")) do
      %{"result" => text} = result when is_binary(text) ->
        {result["session_id"], text}

      _ ->
        text =
          events
          |> Enum.filter(&(&1["type"] == "assistant"))
          |> Enum.flat_map(fn
            %{"message" => %{"content" => c}} when is_list(c) -> c
            _ -> []
          end)
          |> Enum.flat_map(fn
            %{"type" => "text", "text" => t} -> [t]
            _ -> []
          end)
          |> Enum.join("\n")

        {nil, if(text == "", do: nil, else: text)}
    end
  end

  @doc false
  # Owner-tunable request budget: raw `:set modsmith_timeout_ms` value in,
  # milliseconds out. Public for tests.
  def timeout_ms(setting) when is_binary(setting) do
    case Integer.parse(setting) do
      {ms, _} when ms > 0 -> ms
      _ -> @default_timeout_ms
    end
  end

  def timeout_ms(_unset), do: @default_timeout_ms

  @doc """
  Which auth path :do will use, from the settings map. Two supported ways
  to run ModSmith (bowser-browser-bzy):

    * `:cli` — nothing configured; the claude CLI uses its own login
      (run `claude` once in a terminal to sign in).
    * `{:router, endpoint}` — both `dodorouter_endpoint` and
      `dodorouter_api_key` set; requests route through the endpoint.

  A half-set router pair is `{:missing, key}` — refused early with the key
  to fix, instead of a misleading CLI error. Public for tests.
  """
  def auth_route(settings) when is_map(settings) do
    endpoint = present(settings["dodorouter_endpoint"])
    key = present(settings["dodorouter_api_key"])

    case {endpoint, key} do
      {nil, nil} -> :cli
      {endpoint, key} when endpoint != nil and key != nil -> {:router, endpoint}
      {nil, _key} -> {:missing, "dodorouter_endpoint"}
      {_endpoint, nil} -> {:missing, "dodorouter_api_key"}
    end
  end

  @doc """
  Extra env for the claude CLI. Router mode rides Claude Code's own auth:
  the token goes out as CLAUDE_CODE_OAUTH_TOKEN. CLI mode adds nothing —
  the user's own login applies. Public for tests.
  """
  def claude_env(settings) do
    case auth_route(settings) do
      {:router, endpoint} ->
        [
          {"ANTHROPIC_BASE_URL", endpoint},
          {"CLAUDE_CODE_OAUTH_TOKEN", present(settings["dodorouter_api_key"])}
        ]

      _ ->
        []
    end
  end

  @doc "One-line setup guidance appended to auth-shaped failures. Public for tests."
  def auth_hint(:cli) do
    "ModSmith used your local claude CLI login — if you haven't signed in, " <>
      "run `claude` once in a terminal, or route via " <>
      "`:set dodorouter_endpoint <url>` + `:set dodorouter_api_key <token>`"
  end

  def auth_hint({:router, endpoint}) do
    "ModSmith routed via #{endpoint} — check the endpoint and dodorouter_api_key in developer configuration"
  end

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_other), do: nil

  # The live-browser toolbox (bowser-browser-4uw): an MCP bridge relaying to
  # AgentPort at ~/.bowser/agent.sock, so the model can inspect the page,
  # install a draft, and verify — a dialog, not a blind one-shot.
  @mcp_tools "mcp__bowser__discover_native_tools,mcp__bowser__ask_user,mcp__bowser__page_screenshot,mcp__bowser__website_layout,mcp__bowser__native_screenshot,mcp__bowser__native_click,mcp__bowser__put_asset,mcp__bowser__toolbars,mcp__bowser__put_mod,mcp__bowser__shell_theme,mcp__bowser__list_tabs,mcp__bowser__page_eval," <>
               "mcp__bowser__page_html,mcp__bowser__put_payload,mcp__bowser__list_mods,mcp__bowser__read_mod,mcp__bowser__store_get,mcp__bowser__store_put"

  defp mcp_args(app) do
    name = if app, do: "agent-mcp-#{app["id"]}.json", else: "agent-mcp.json"
    config = Path.join(BowserBrain.Paths.home(), name)

    env =
      if app,
        do: %{"BOWSER_SITE_APP_ID" => app["id"], "BOWSER_HOME" => BowserBrain.Paths.home()},
        else: %{"BOWSER_HOME" => BowserBrain.Paths.home()}

    env = env |> Map.put("BOWSER_MODSMITH_RUN", Process.get(:modsmith_run, ""))
      |> Map.put("BOWSER_MODSMITH_KIND", Process.get(:modsmith_kind, "mod"))
    File.mkdir_p!(Path.dirname(config))

    File.write!(
      config,
      JSON.encode!(%{
        mcpServers: %{
          bowser: %{command: BowserBrain.Paths.mcp_bridge(), args: [], env: env}
        }
      })
    )

    allowed = if Process.get(:modsmith_kind) == "task",
      do: Enum.map_join(BowserBrain.PageTask.tools(), ",", &("mcp__bowser__" <> &1)), else: @mcp_tools
    ["--mcp-config", config, "--allowedTools", allowed] ++
      ["--tools", "", "--strict-mcp-config", "--disable-slash-commands"] ++ isolation_args()
  end

  @doc "Keep embedded ModSmith runs independent of developer project customizations, preserving OAuth."
  def isolation_args do
    ["--setting-sources", "", "--settings",
      JSON.encode!(%{disableAllHooks: true, autoMemoryEnabled: false, claudeMdExcludes: ["**"]}),
      "--system-prompt",
      "You are ModSmith, Bowser's browser customization agent. Follow the supplied workspace contract and API guide. Use only the provided browser tools. Return the requested JSON result and report observed failures precisely."]
  end

  # Routers serve their own model ids; the CLI's default may not exist there.
  #   :set modsmith_model <id-your-router-serves>
  defp model_args do
    case BowserBrain.Settings.get("modsmith_model") do
      model when is_binary(model) and model != "" -> ["--model", model]
      _ -> []
    end
  end

  def extract_json(output) do
    with start when start != nil <- :binary.match(output, "{") |> elem_or_nil(0),
         finish when finish != nil <- last_brace(output),
         {:ok, decoded} <- JSON.decode(binary_part(output, start, finish - start + 1)) do
      {:ok, decoded}
    else
      _ -> {:error, "no parseable JSON envelope in reply: #{String.slice(output, 0, 200)}"}
    end
  end

  defp elem_or_nil(:nomatch, _), do: nil
  defp elem_or_nil(tuple, index), do: elem(tuple, index)

  defp last_brace(binary) do
    case :binary.matches(binary, "}") do
      [] -> nil
      matches -> matches |> List.last() |> elem(0)
    end
  end

  def validate(files) do
    Enum.reduce_while(files, :ok, fn %{"path" => path, "content" => content}, :ok ->
      cond do
        String.contains?(path, "..") ->
          {:halt, {:error, "path traversal refused: #{path}"}}

        not (String.starts_with?(path, "sites/") or String.starts_with?(path, "mods/")) ->
          {:halt, {:error, "path outside sites//mods/: #{path}"}}

        byte_size(content) > 200_000 ->
          {:halt, {:error, "file too large: #{path}"}}

        String.ends_with?(path, ".ex") ->
          case Code.string_to_quoted(content) do
            {:ok, _} ->
              {:cont, :ok}

            {:error, {meta, message, token}} ->
              {:halt,
               {:error,
                "mod syntax error #{inspect(meta)}: #{inspect(message)} #{inspect(token)}"}}
          end

        true ->
          {:cont, :ok}
      end
    end)
  end
end
