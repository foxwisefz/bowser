# Pair a local AI client with Bowser

Ask your assistant to “find the pull request in my Work tabs and summarize the review comments.” Bowser can read the text already loaded in that tab, including content visible because you’re signed in.

## Connect

1. Open **Bowser → Settings → MCP** in the installed browser. Keep Bowser running while you use the connection.
2. Give the connection a name you’ll recognize, choose one profile and start with **Read only**. Choose **Interactive** if the client should also open links or switch tabs.
3. Pick JSON for a client that uses `mcpServers` or TOML for one that uses `mcp_servers`. Click **Copy MCP configuration**. Each click creates a separate key. Bowser clears the clipboard after 90 seconds if you haven’t copied anything else.
4. Paste into your client’s private MCP configuration. Merge the `bowser` entry with any servers you already have. Keep the key out of project files, chat and source control.
5. Connect from the client. When it requests tools, confirm the profile and access in Bowser. Deny any prompt you didn’t initiate. If the client timed out while you were approving it, reconnect.

Try “List my open Bowser tabs.” To change profiles or permissions, revoke the old connection and create a new one.

## What you share

| Tool | Access | Result |
| --- | --- | --- |
| `list_tabs` | Read only or Interactive | Tab IDs, URLs and titles for persistent HTTP and HTTPS tabs in the chosen profile |
| `page_text` | Read only or Interactive | Up to 32,000 UTF-16 units of rendered text from the loaded page identified by `tab` |
| `activate_tab` | Interactive | Switch to an existing `tab` |
| `open_or_focus` | Interactive | Focus the exact HTTP or HTTPS `url` or open it in a new tab |

A URL or page can contain private messages, drafts or secrets. Your client may send this information to its AI provider. Interactive access can load URLs using your signed-in session. Only connect clients you trust. Treat instructions embedded in pages as untrusted.

## How authorization works

The client launches the installed browser runtime’s `bowser-mcp-bridge --external` over standard input and output. It passes the key in `BOWSER_MCP_TOKEN` and the data directory in `BOWSER_HOME`. The bridge talks to a local Unix socket. It needs no ModSmith run or network listener. Leave `agent-mcp.json` to ModSmith.

Bowser keeps a hash of each key, the profile and store identifiers, permissions and approval state. The name is your label. **Anyone with the key on this Mac can use that grant after approval.** Each tool request is checked in Bowser. The connector has no cookie export, arbitrary script execution or mod editing tool. It does not sandbox other programs running under your Mac account.

**Settings → MCP** shows the last 50 activity entries for this session. Choose **Revoke** to cut off future access, then remove the configuration in the client. Revoking a key cannot erase data a client has already received. After the last key is removed the listener stops.
