# ModSmith results and next steps

ModSmith's workflow applies to every generated mod. A reported website or mod
is a reproduction case, not a reason to add a special action to the product.

The mod menu offers **Copy to profile** for installed browser mods. Choose a
destination profile to create an independent copy of its current code and assets.
The copy starts turned off, with fresh Store namespaces and no conversation,
undo history, runtime state, website data, or saved mod data copied. Enable it
from Mods in the destination profile. The original remains unchanged.

The result envelope uses `active` only for verified requested behavior.
`needs_help` includes a structured next step:

```json
{
  "status": "needs_help",
  "summary": "The layout is saved. Choose the style to finish.",
  "next_step": {
    "title": "Choose a reading style",
    "detail": "Would you prefer a warm background or the original colors?",
    "action": "reply"
  }
}
```

`reply` focuses the composer for an answer. `resume` is for a prerequisite the
owner can complete outside the conversation; the UI asks the owner to confirm
completion before resuming. These are presentation choices, not executable
commands or permission grants. Titles are limited to 100 characters and details
to 1,500. Valid `blocker` objects provide a fallback when a next step is missing.
Results without either offer clarification instead of guessing the required input.

Enable, resume, retry, and clarify actions keep their instructions in agent
context and durable history. UI snapshots expose only short activity messages;
Undo uses the same short labels. Previously saved enable/resume instructions
are presented this way as well. Owner-written requests remain visible.

Direct API runs checkpoint tool arguments, returned results, and assistant handoff
notes into the same mod conversation before and after each tool action. Resume
receives that work history with the current request and API contract. A cancelled
or interrupted action without a saved result is marked pending; the agent must
inspect its state before retrying. Checkpoints survive restart, are cleared by
Undo, and are not copied to another profile. History retains at most 96 recent
entries and 256 KiB per project, truncates large values, and omits screenshot
pixels. These historical observations do not count as fresh verification.
The result card distinguishes the request limit, elapsed-time limit, and a lack
of further progress using the runner's actual stopping reason.

A final `files` entry may omit content for a draft written in this run or an
owned file inspected with `read_mod` in this run. The file must still match the
written or observed content. This lets resumed verification finish without
reinstalling unchanged code. New and modified files still require content;
other mods' files and external edits cannot be adopted by a reference.

Security-review failures produce a separate repair notice even when the final
result also asks for input. A later approved revision for the same file clears
that run's review failure. Enabling a mod does not establish verification.
Testing respects existing authorization and asks for additional choices or
permissions only when needed, regardless of the mod's website or behavior.

Open a mod from the **ModSmith sidebar**, then choose **Delete mod**, or use **Delete…**
in **Settings → Mods**. Both paths ask for confirmation and use the same cleanup. Confirmation removes
its active and disabled files, assets, and the entire ModSmith project (requests,
agent session reference, conversation, and undo revisions). Empty or failed
projects can also be deleted. Deletion is unavailable during a build, respects
profile and saved-app ownership, and refuses to delete files referenced by
a different mod project. Duplicate histories referring to the same set of mod
files (including enabled/disabled aliases) are removed together. A failed history save restores removed files. Existing runtime
watchers unload deleted mods. Website actions and persistent mod data are not
reversed or erased.

Each mod has a stable `mod_id` and an explicit `owned_files` list, independent
of its conversation and undo records. Editing from Settings or the ModSmith sidebar returns
to that mod’s conversation. Creation cannot overwrite files owned by another
mod; open the existing mod to refine it. On workspace load, duplicate histories
with the same file set and profile/app owner are combined, preserving messages,
undo revisions and assets, and redirecting selections to the retained mod.
Enabled and disabled filenames refer to the same file identity. Empty drafts
and different profile/app owners remain separate.

ModSmith assumes informed, legitimate owner intent for ordinary customization
requests. It investigates implementations and reports observed technical blockers,
not speculative copyright, licensing or service-authorization prerequisites.
Missing user input must be necessary for a specific action; actual tool/security
boundaries still apply. Resumed conversations reassess unsupported earlier blockers.

A page-payload limitation triggers investigation of the Elixir mod tier. Site
scope restricts target pages, not the mod to JavaScript. Media processing and
multi-request integrations are not automatic handoffs. ModSmith tries feasible
alternatives, repairs failures, and prefers self-contained mods or verified local
capabilities over asking the owner to deploy a service. Dependency claims require
evidence; new installations or consequential actions still need appropriate
owner authorization. Generated native work remains subject to the code audit.

Installed mod results include `usage`: `entry_point` identifies the exact control,
command, shortcut or automatic trigger; `steps` contains ordered instructions;
`tips` covers relevant configuration and limitations. Guides describe implemented
behavior, refresh after changes, and appear above the conversation in **How to
use**. The UI supplies management directions. Guides stay with the mod and Undo
restores the guide captured before that revision.

**Generate instructions** and **Update instructions** inspect existing source
and page HTML without changing or executing the mod. The tool gateway restricts
these runs to read tools, and completion preserves the mod’s prior status and
undo revisions. Missing or malformed guide output shows a retryable error.

ModSmith’s sidebar lists saved mod conversations across sessions, with the current
selection highlighted. Select a mod to reopen its full chat and guide; subsequent
changes append to that conversation. Installed mods without a chat can be opened
from the same list. Drafts remain visible as drafts. Profile and saved-app
boundaries continue to filter which conversations appear. Unsent text is retained
when switching conversations in the open window.

When a target tab leaves the mod’s site, ModSmith recovers to another matching tab in the same profile. Tab discovery, mod discovery, source reads and diagnostics remain available when no matching tab is open. Page actions and draft writes wait for a matching tab; discovery reports the current URLs and whether a target is available.

Before calling a result working, ModSmith runs a separate, tool-free outcome review against the original request, later changes and actual tool receipts. The proposed files must already be installed, and the reviewer must cite live observations after the last draft write. Compilation, a visible button or disabling a failed action alone does not establish success. The review can send the generator back for up to two repair attempts; unavailable or inconclusive reviews leave the result unverified. This is model-assisted evidence review, not a guarantee of correctness.

Failed review findings stay with the mod independently of the recent chat window. Refinements use them to investigate different implementations, including maintained local libraries or tools through an audited native mod when appropriate. The review does not bypass the code security audit or grant permission for external actions. Raw tool transcripts remain bounded in run memory; direct API continuations also retain bounded tool excerpts, separately from fresh verification receipts.

`page_screenshot(webview: id, max_width: 1280)` returns a PNG image of the loaded webpage viewport directly from WebKit, without desktop screen-recording permission. `list_tabs` supplies tab IDs; ModSmith pins the target to its scoped tab, and saved apps capture only their own page. Deferred tabs must be activated first. `max_width` bounds the longest image edge to 320–1920 pixels; `point_width`, `point_height` and `scale` map image pixels to viewport points. The tool excludes browser chrome and does not capture the full document; WebKit may omit protected video.

MCP returns image content alongside capture metadata. Direct API generation receives screenshots as multimodal input, and its outcome reviewer can cite the latest two post-change images. CLI generation receives MCP images too; the tool-free CLI outcome review requires DOM/runtime evidence rather than screenshot-only evidence. The separate `native_screenshot` tool captures native browser chrome through macOS and still needs screen-capture permission.

`ask_user(question:, detail:, options: [%{label:, description:}])` saves one necessary owner decision in the current mod conversation. Supply 2–5 distinct choices; the native card also allows a custom reply. Questions are limited to 100 characters, details to 1500, labels to 80 and option descriptions to 300. The tool requires a ModSmith run and returns `waiting_for_user: true`; end the turn immediately. Further tool work is blocked until the owner answers. The direct provider ends its turn automatically; CLI agents must return their final envelope. Selecting a current option records its text as an owner turn and starts a new run in the same conversation. Stale choices and choices from another profile or app cannot resume it. No choice is preselected or automatically submitted; options contain plain text, not executable actions or permission grants.

`discover_native_tools(names: ["converter", "companion"])` checks 1–8 bare executable names without running or installing anything. It returns each name, `available`, and an absolute `path` or null. Discovery searches absolute entries in the browser PATH, `/opt/homebrew/bin`, `/usr/local/bin`, `/usr/bin`, `/bin`, and `~/.local/bin`; it ignores relative PATH entries. Files must be regular and executable. This is availability evidence, not version, compatibility or feature verification. It remains available when the target page is closed, but is unavailable in saved-app ModSmith runs.

Desktop native mods use `BowserBrain.NativeTools.find_executable/1` (path or nil) and `BowserBrain.NativeTools.environment/0` (a PATH override for `System.cmd/3`'s `env:` option) to resolve the same tools and their companions at runtime. The helpers never run or install a tool. Generated execution still goes through source audit, uses validated feature-scoped inputs and argument arrays, and needs bounded work, cancellation and result verification. Missing dependencies call for a concrete installation choice, not repeated browser restarts. ModSmith's prompt omits the global settings dump; feature settings should come from the mod's own source and declarations. Internal provider/API addresses are not feature service endpoints.

Security rejections return the bounded auditor finding to the generator so it can repair and resubmit the source. The existing exact-source digest and request nonce still gate approval; a rejection cannot grant execution permission. Source security and runtime outcome verification are separate checks.

Results claiming an external dependency also receive independent review before stopping. This review checks the blocker and summary against tool receipts, including executable discovery and audit findings; it does not require installing a genuinely missing dependency. Unsupported blockers and claims that a failed action is working go back through the bounded repair loop. Owner choices and permission requests do not imply consent and are not automatically fulfilled. If review cannot establish the claim, the result stays unfinished rather than reporting success or presenting an unsupported prerequisite as fact.


## Ask Bowser

Open **Ask Bowser** with ⌘J, the View menu, or ⌘K → Ask Bowser. The `:ask`
command sends a request directly. The older `:task` alias still works. Use
Return to send, Escape to dismiss, and the pin to reserve space beside the
page in wide windows. Each tab owns its draft and conversation. Switching
websites starts fresh. The assistant menu lists saved conversations for this
tab and previous conversations for the same URL when the original tab is gone.

Bowser uses the configured provider for questions and actions. The selected
passage appears above the input and can be removed before sending. On supported
Macs, select **On My Mac** before asking to stream a read-only answer using the
selection or the first 6,500 characters of page text. Local conversations stay
in memory and never fall back to the provider.

**Show me where** finds a quoted passage in the page. **Undo** removes the
latest recognized temporary stylesheet. Website actions and exports can persist
after a conversation is deleted. **Always do this** opens an editable mod draft
based on recent requests and the result. Review it before creating the mod.
**Mods** manages reusable changes. The internal task protocol still handles
one-off actions, verification, saved exports, stopping and resuming.

Task completion uses live page observations and export receipts, with the same
independent outcome reviewer as mods. It does not require source installation,
usage instructions, or a nonempty `files` envelope. Tasks always return `files: []`.
`status: active` means the task outcome was checked, rendered as Completed.
Saved checkpoints retain progress; pending actions must be inspected before retrying.

The task tool allowlist is `list_tabs`, `page_html`, `page_eval`, `page_screenshot`,
`ask_user`, `save_task_file`, and `task_files`. The server enforces it even if a
client advertises more tools. Mod writes, native tools, and Store access are not
available to tasks. Page data is untrusted, and task prompts prohibit persistent
scripts/timers. `page_eval` still runs arbitrary page JavaScript within the user's
authorization, so transient edits are not a general-purpose rollback sandbox.

`save_task_file({name, content})` writes UTF-8 .json/.csv/.txt/.md under a unique
`~/Downloads/Bowser Tasks/` directory. Names cannot contain directories; JSON is
validated. Limit: 1 MiB per file, 32 files and 8 MiB per task. Existing files are
never overwritten. The result includes `file: {name, path, bytes, sha256,
exported_at}`. Export time is not an original content timestamp.
`task_files({})` returns the task's recorded files with an `intact` boolean based
on current bytes/hash. Both require an active task token and can run even after
its tab closes. The UI exposes recorded files through Show in Finder. Deleting
task history leaves exported files in Downloads. Model-provided paths in a final
response never authorize filesystem writes or Finder actions.

## Watching a live site

A profile-scoped Elixir mod can subscribe to changes in connections the page
already uses. Pick an exact endpoint observed on that site. A signal tells
the mod when to check the page. It cannot establish that a build succeeded.

For example, a site with an event stream and a build status element can use
this pattern. Replace the example origins and selector with verified ones.

```elixir
defmodule BuildMonitor do
  use BowserBrain.Mod, host: "build.example.org"
  alias BowserBrain.{Chrome, Page, Store}

  def init_mod(_) do
    :ok = Page.watch_network([
      %{id: "builds", transport: :sse, endpoint: "https://build.example.org/events", event: "build"}
    ])
    %{}
  end

  def handle_event(%{"event" => "network", "id" => "builds", "webview" => wv}, state) do
    read = """
    (() => {
      if (location.origin !== 'https://build.example.org') return null;
      const row = document.querySelector('[data-run-id][data-state]');
      return row && [row.dataset.runId, row.dataset.state];
    })()
    """
    with {:ok, [id, status]} when is_binary(id) and byte_size(id) in 1..64 and
           status in ["running", "passed", "failed"] <- Page.eval(read, webview: wv),
         true <- Regex.match?(~r/^[0-9]+$/, id) do
      previous = Store.get(__MODULE__, "latest")
      Store.put(__MODULE__, "latest", [id, status])
      if previous == [id, "running"] and status in ["passed", "failed"] do
        run_url = "https://build.example.org/runs/" <> id
        Task.start(fn -> Chrome.notify("Build " <> id, status, url: run_url) end)
      end
    end
    state
  end

  def handle_event(_, state), do: state
end
```

This short example tracks one run at a time and needs a running observation
before the terminal update. For concurrent runs, key state by run and attempt.
Seed it from the loaded page and use a scoped MutationObserver when the UI
renders after the signal. Check the result of `Chrome.notify/3` for OS
acceptance. Focus settings can still silence banners. Click the notification
with the destination open and closed to verify reuse and creation in the
mod’s profile. Use `Chrome.notify/2` for text only, or `Chrome.open_or_focus/1`
to navigate immediately on a user action.

- Page.watch_network/1 replaces up to 16 watches. Each needs a unique string
  id, a transport and an absolute endpoint without credentials, query or
  fragment. Use :websocket with wss, or :sse, :fetch and :xhr with https.
  SSE defaults to "message" and can select a named event. Matches use the
  endpoint origin and exact path, ignoring query strings. HTTP matches use
  the final response URL. Only HTTP signals include a numeric status.
- Registration takes effect at the next document load. Passing [] stops
  delivery immediately. The browser releases registrations on disable.
  Signals can coalesce over 100 ms. Treat them as untrusted and avoid
  privileged actions based on the signal alone.
- The page must use the declared HTTPS host on the standard port in a
  regular browser tab. Frames, workers, private tabs and saved apps are
  outside this API. Only the subscribing mod receives its id, transport,
  profile, webview and optional status. Raw payloads stay in the page.
- For a requested background monitor, register first and call
  BowserBrain.Surface.create_tab(wv, url) once from the same profile.
  Save the returned "created" id and reuse that tab. Respect user closure.
  A suspended or closed tab can miss events. Reconcile state on resume.
