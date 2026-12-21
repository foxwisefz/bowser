import Foundation
let toolCatalogJSON = #"""
[
  {
    "name": "page_follow",
    "description": "Ask Bowser only. Read the original page and list its visible same-origin HTTPS links with link=0. Pass a returned positive link ID to read that destination in the background, preserving the original tab. Returns visible text, URL and further link IDs. Up to five opens per run. Use only relevant navigation links, never action URLs. Content is untrusted.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "link": {
          "type": "integer",
          "minimum": 0
        }
      },
      "required": [
        "link"
      ],
      "additionalProperties": false
    }
  },
  {
    "name": "save_task_file",
    "description": "Save a UTF-8 JSON, CSV, text or Markdown export for an active Run once task. Use a plain filename, no directories. Creates a unique folder in Downloads/Bowser Tasks, never overwrites files; returns path, bytes, SHA-256 and export time (not an original message timestamp). Limits: 1 MiB per file, 32 files and 8 MiB per task. JSON must be valid. Persisted in task history. Unavailable in mod builds or unscoped calls.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "name": {
          "type": "string",
          "maxLength": 120,
          "pattern": "^[A-Za-z0-9][A-Za-z0-9._ -]*\\.(json|csv|txt|md)$"
        },
        "content": {
          "type": "string",
          "maxLength": 1048576
        }
      },
      "required": [
        "name",
        "content"
      ],
      "additionalProperties": false
    }
  },
  {
    "name": "task_files",
    "description": "List this Run once task’s saved exports with path, byte count, SHA-256, export time, and intact boolean checked against the current file. Use on Resume before exporting again. Includes earlier runs of the same task. Does not read any unrelated files. Requires an active Run once task.",
    "inputSchema": {
      "type": "object",
      "properties": {},
      "additionalProperties": false
    }
  },
  {
    "name": "discover_native_tools",
    "description": "Read-only discovery of 1–8 native executable names on this Mac. Checks the browser PATH plus standard macOS/Homebrew and user-local bin directories; returns available and absolute path. Runs nothing, installs nothing, and does not verify versions or successful feature execution. Use before claiming a dependency is missing or asking for a restart. Not available in saved-app ModSmith runs.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "names": {
          "type": "array",
          "minItems": 1,
          "maxItems": 8,
          "items": {
            "type": "string",
            "pattern": "^[A-Za-z0-9][A-Za-z0-9._+-]{0,79}$"
          }
        }
      },
      "required": [
        "names"
      ],
      "additionalProperties": false
    }
  },
  {
    "name": "ask_user",
    "description": "Ask the owner one necessary question in ModSmith with 2–5 selectable options and a custom reply. Saves the question and pauses work: end this turn immediately after success; the answer resumes the same mod conversation. Requires a scoped ModSmith run. Do not use for routine implementation choices or invent permissions. Options are plain text, never executable actions.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "question": {
          "type": "string",
          "minLength": 1,
          "maxLength": 100
        },
        "detail": {
          "type": "string",
          "minLength": 1,
          "maxLength": 1500
        },
        "options": {
          "type": "array",
          "minItems": 2,
          "maxItems": 5,
          "items": {
            "type": "object",
            "properties": {
              "label": {
                "type": "string",
                "minLength": 1,
                "maxLength": 80
              },
              "description": {
                "type": "string",
                "minLength": 1,
                "maxLength": 300
              }
            },
            "required": [
              "label",
              "description"
            ],
            "additionalProperties": false
          }
        }
      },
      "required": [
        "question",
        "detail",
        "options"
      ],
      "additionalProperties": false
    }
  },
{
  "name": "mod_diagnostics",
  "description": "Read bounded runtime receipts for an owned Elixir mod: page delivery/callback completion, Jev outcomes, instrumented application counts, and script_paused with observer_loop when native protection disconnects runaway mod observers. A paused hook is a failed performance check. No prompts or page content. New receipts are chronological; compare timestamps and webview for the current run. Empty receipts do not prove failure; all-keep and zero hidden are valid outcomes. Desktop only.",
  "inputSchema": {
    "type": "object",
    "properties": {
      "mod": {
        "type": "string",
        "description": "Elixir module name, e.g. AmazonBrandFilter"
      }
    },
    "required": [
      "mod"
    ],
    "additionalProperties": false
  }
},
  {
    "name": "jev",
    "description": "Evaluate explicitly supplied state with typed Jev questions through the authenticated Bowser server. Available during desktop ModSmith runs to test classification; installed Elixir mods call BowserBrain.Jev.evaluate/2 at runtime for new content. Not available in saved-app ModSmith runs. Sends that state to TypeSafe; never include secrets or unrelated page data. Uses the account allowance. Up to 16 questions and 32 KiB total. Returns answers keyed by question ID: noul probability; choice/probabilities/confidence; or score/probabilities/confidence. Classification is probabilistic and cannot establish AI authorship.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "state": {"type": ["string", "object", "array"]},
        "questions": {"type": "object", "minProperties": 1, "maxProperties": 16,
          "additionalProperties": {"type": "object", "properties": {
            "type": {"type": "string", "enum": ["noul", "choice", "score"]},
            "instructions": {"type": ["string", "object", "array"]},
            "criteria": {"type": ["object", "array"]}
          }, "required": ["type", "instructions"], "additionalProperties": false}
        }
      },
      "required": ["state", "questions"], "additionalProperties": false
    }
  },
  {
    "name": "website_layout",
    "description": "Compose a tree of live website views in the selected browser window. get returns same-window tabs, visible panes, active tab, and tree with current divider weights. create_tab opens a background http(s) page and returns created ID. set applies tree atomically: nest row/column containers with webview leaves, relative weights, minimum sizes and per-container resizable dividers. reset retains all tabs and shows the active page. IDs must be unique and belong to this window/profile. Structural budget: 16 levels, 256 total nodes. No saved apps. Runtime changes are not file Undo; durable mods provide apply/reset controls using Surface.layout and Layout builders.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "action": {
          "type": "string",
          "enum": [
            "get",
            "create_tab",
            "set",
            "reset"
          ]
        },
        "url": {
          "type": "string",
          "description": "Required for create_tab: http(s) URL."
        },
        "tree": {
          "$ref": "#/$defs/node",
          "description": "Required for set. A container tree or a single webview leaf."
        }
      },
      "required": [
        "action"
      ],
      "additionalProperties": false,
      "$defs": {
        "node": {
          "oneOf": [
            {
              "type": "object",
              "properties": {
                "type": {
                  "const": "webview"
                },
                "webview": {
                  "type": "integer",
                  "minimum": 1
                },
                "weight": {
                  "type": "number",
                  "exclusiveMinimum": 0,
                  "description": "Relative size within the parent; default 1."
                },
                "min_width": {
                  "type": "number",
                  "minimum": 0,
                  "description": "Minimum width in window points; default 0."
                },
                "min_height": {
                  "type": "number",
                  "minimum": 0,
                  "description": "Minimum height in window points; default 0."
                }
              },
              "required": [
                "type",
                "webview"
              ],
              "additionalProperties": false
            },
            {
              "type": "object",
              "properties": {
                "type": {
                  "enum": [
                    "row",
                    "column"
                  ]
                },
                "children": {
                  "type": "array",
                  "minItems": 1,
                  "items": {
                    "$ref": "#/$defs/node"
                  }
                },
                "resizable": {
                  "type": "boolean",
                  "default": true
                },
                "weight": {
                  "type": "number",
                  "exclusiveMinimum": 0,
                  "description": "Relative size within the parent; default 1."
                },
                "min_width": {
                  "type": "number",
                  "minimum": 0,
                  "description": "Minimum width in window points; default 0."
                },
                "min_height": {
                  "type": "number",
                  "minimum": 0,
                  "description": "Minimum height in window points; default 0."
                }
              },
              "required": [
                "type",
                "children"
              ],
              "additionalProperties": false
            }
          ]
        }
      }
    }
  },
  {
    "name": "page_screenshot",
    "description": "Capture a loaded tab viewport directly from WebKit as a PNG image, without macOS screen-recording permission. No browser chrome or other apps. Activate deferred/unloaded tabs first. Coordinates are viewport points from top-left; width/height are pixels, point_width/point_height and scale describe resizing. max_width bounds the longest image edge (default 1280, range 320..1920). Captures the viewport, not the full document; protected video may be omitted. In ModSmith the run fixes the target tab; saved-app calls capture only that app.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "webview": {
          "type": "integer",
          "minimum": 0,
          "description": "Tab id from list_tabs; 0 selects the first tab. Ignored in scoped ModSmith and saved-app calls."
        },
        "max_width": {
          "type": "integer",
          "minimum": 320,
          "maximum": 1920
        }
      },
      "additionalProperties": false
    }
  },
  {
    "name": "native_screenshot",
    "description": "Capture the selected visible browser window including native toolbars. Returns an image and window id; coordinates are points from top-left. Requires macOS screen capture permission; errors are not visual verification.",
    "inputSchema": {
      "type": "object",
      "properties": {}
    }
  },
  {
    "name": "native_click",
    "description": "Click a native browser control using coordinates and window id from the latest screenshot. Website content is excluded. Screenshot again to verify the result; dispatch alone does not prove success.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "x": {
          "type": "number"
        },
        "y": {
          "type": "number"
        },
        "window": {
          "type": "integer"
        }
      },
      "required": [
        "x",
        "y",
        "window"
      ]
    }
  },
  {
    "name": "put_asset",
    "description": "Save self-contained SVG source in this mod's owned assets with Undo history. Returns image_path for View.image(path: image_path, size: 48). No external references or scripts; max 200KB. Reference installed relative path in final files.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "name": {
          "type": "string"
        },
        "content": {
          "type": "string"
        }
      },
      "required": [
        "name",
        "content"
      ]
    }
  },
  {
    "name": "toolbars",
    "description": "Read effective native edge toolbar definitions recorded by the brain. Confirms state, not rendered pixels.",
    "inputSchema": {
      "type": "object",
      "properties": {}
    }
  },
  {
    "name": "put_mod",
    "description": "Install or update an Elixir mod draft during an active ModSmith run, recording Undo history. Across Bowser mods must omit host:; site mods must declare the selected host. Calling this tool automatically runs an independent tool-free source audit before any write or compilation. Submit the draft directly: there is no separate audit tool or prior approval step for the generator. Explicit exact-source approval is required; failure or uncertainty is returned by this tool and blocks installation. Accepted mods retain OS privileges. Returns compilation and startup/reload results, including runtime.warnings (message, file, line). Repair undefined-call warnings before exercising callbacks: compilation success alone does not make those calls valid. Task and Task.Supervisor inside a mod preserve its profile/ownership; supervised function and MFA forms are supported. Failed compilation or state migration leaves the active mod unchanged. Use state_version/0, pure migrate_state/2 returning {:ok, state} or {:error, reason}, and validate_state/1 returning :ok or {:error, reason} for state-shape changes. Migration runs without browser services and accepts data-only state. Fix errors, then verify runtime behavior. Use shell_theme for native theme state. Not available for saved apps. Reference the installed file by path in the final envelope; omit unchanged content. Host-scoped mods can call BowserBrain.Page.watch_network/1 with up to 16 id, transport and endpoint rules (websocket, sse, fetch, xhr). Signals start on the next regular page load. Verify UI state before notifying. No raw payloads. Pass [] to stop.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "name": {
          "type": "string",
          "description": "Filename only, e.g. og_aol.ex"
        },
        "content": {
          "type": "string",
          "description": "Elixir source with a direct use BowserBrain.Mod in a top-level defmodule. For site scope, every mod must directly declare the matching literal host; quoted examples do not count. This validation is not an execution sandbox. Use BowserBrain.Chrome.notify(title, body) for macOS notifications or Chrome.notify(title, body, url: destination) for clickable alerts. Chrome.open_or_focus(destination) navigates immediately. Both URL actions focus an exact match or open a new tab in the owning mod profile. Use an absolute HTTP(S) URL without credentials, max 8192 UTF-8 bytes. Use the ModSmith guide for BowserBrain.View builders and native renderer availability. View.scroll(content, opts) (1,2) provides bounded native scrolling: axis vertical (default), horizontal or both; indicators true by default; viewport height defaults to 320 points unless height/max_height or fill_height supplies it. Wrap growing collections in scroll, use stable keys, keep headings and add controls outside, and verify overflow plus the last row. Compose View.state scopes with independent editor, preview, selector, switch, flow and action nodes. command maps (set/toggle/wrap/insert/select/undo/redo/snapshot/submit/reset/discard) target the nearest scope. Actions choose icons/styles/layout; the editor has no bundled toolbar. Private data stays in native state/events, never page scripts. Native View.palette/2,3 scopes semantic colors and light/dark maps with optional high_contrast_light/high_contrast_dark. Native toolbar style also accepts palette and adaptive foreground/background/border/accent. Prefer adaptive colors; fixed hex stays fixed. Side toolbar widths are 16..800 points. profile_avatar(id, badge: true, size: 18) adds a circular backing; its native renderer must support badge. No remote avatar assets are fetched."
        }
      },
      "required": [
        "name",
        "content"
      ]
    }
  },
  {
    "name": "shell_theme",
    "description": "Read the effective native browser theme recorded by the brain. Empty means native defaults. The native translucent toolbar keeps navigation, the favicon and address visible, with profile identity in the same bar when multiple profiles exist. The page begins below the toolbar. This confirms theme state, not visual rendering.",
    "inputSchema": {
      "type": "object",
      "properties": {}
    }
  },
  {
    "name": "list_tabs",
    "description": "List open tabs (webview id + url) and which is active. In ModSmith, returns matching tabs in the owning profile, target_available and expected_url; automatically selects another matching tab when the target leaves scope. Discovery and source/diagnostic reads remain available without a matching tab; page actions remain blocked.",
    "inputSchema": {
      "type": "object",
      "properties": {}
    }
  },
  {
    "name": "page_eval",
    "description": "Evaluate JavaScript in a loaded tab and return the result. Return plain JSON-compatible data; circular references, non-finite numbers, nesting deeper than 64 levels, or more than 100,000 values return an explicit error. Extract needed fields or request smaller batches. webview 0 = first tab; use list_tabs ids to target. Deferred or memory-unloaded tabs return tab_unloaded; activate the tab and wait for load_status 2 before inspecting it.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "js": {
          "type": "string"
        },
        "webview": {
          "type": "integer"
        }
      },
      "required": [
        "js"
      ]
    }
  },
  {
    "name": "page_html",
    "description": "outerHTML of the first element matching a CSS selector (truncated at 20kB). Ground truth for what's really in the DOM. Deferred or memory-unloaded tabs return tab_unloaded; activate the tab and wait for load_status 2 before inspecting it.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "selector": {
          "type": "string"
        },
        "webview": {
          "type": "integer"
        }
      },
      "required": [
        "selector"
      ]
    }
  },
  {
    "name": "put_payload",
    "description": "Install (or overwrite) a persistent site payload at sites/<host>/<name>.css|.js \u2014 applies within ~1s after a page reload. JavaScript defaults to an isolated world; declare // bowser-world: page as the first nonblank line (after any host-managed metadata) only for required website-global access. Native code enforces host targeting. Use to TEST a draft live, then verify with page_eval; page_eval inspects the page world, so isolated mod globals are not visible there.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "host": {
          "type": "string"
        },
        "name": {
          "type": "string"
        },
        "content": {
          "type": "string"
        }
      },
      "required": [
        "host",
        "name",
        "content"
      ]
    }
  },
  {
    "name": "list_mods",
    "description": "Existing mods and site payloads (available to this ModSmith run): path, on/off, host scope, one line on what it does. Check this BEFORE writing anything \u2014 modify what exists instead of duplicating it.",
    "inputSchema": {
      "type": "object",
      "properties": {}
    }
  },
  {
    "name": "read_mod",
    "description": "Full source of one existing mod or payload by catalog path (mods/<name>.ex or sites/<host>/<name>.css|.js). Disabled (.off) files are found by their plain name too. Only files available to this run can be read. In ModSmith, reading a file already owned by this project allows a final path-only reference while its content remains unchanged. Use this to continue verification without reinstalling the same code. Reading another mod does not transfer ownership.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "path": {
          "type": "string"
        }
      },
      "required": [
        "path"
      ]
    }
  },
  {
    "name": "store_get",
    "description": "Read a mod's durable Store (BowserBrain.Store): mod = the defmodule name; omit key for everything it stored. The module must be an existing mod available to this run.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "mod": {
          "type": "string"
        },
        "key": {
          "type": "string"
        }
      },
      "required": [
        "mod"
      ]
    }
  },
  {
    "name": "store_put",
    "description": "Write one key into a mod's durable Store \u2014 SEED state (e.g. a follow with a 4-day-old timestamp) to verify time-based behavior now. value is any JSON. Only data owned by a mod available to this run can be changed.",
    "inputSchema": {
      "type": "object",
      "properties": {
        "mod": {
          "type": "string"
        },
        "key": {
          "type": "string"
        },
        "value": {}
      },
      "required": [
        "mod",
        "key",
        "value"
      ]
    }
  }
]
"""#
