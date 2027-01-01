# Using RexWeb

## Keyboard, sessions and clipboard

Press `Alt+Shift+M` to move focus from the terminal to the toolbar. `Tab` and `Shift+Tab` navigate the controls. `Esc` closes the active panel, drawer, or prompt and returns focus. In a normal focused terminal, `Esc` and `Tab` are sent to Rex.

Drag a session by its handle to reorder the sidebar, or focus the handle and press Up or Down. Rex stores the order for the selected host.

Drag to select and copy terminal text. Right-click with a selection to copy it again, or right-click with no selection to open the browser's Paste menu.

| Shortcut | Action |
| --- | --- |
| `Ctrl+Shift+P` | Command Palette |
| `Ctrl+Shift+X` | Prefix mode |
| `Ctrl+Shift+U` | Undo Close, for panes, tabs and sessions |
| `Alt+Shift+C` | Web Copy Mode |
| `Alt+Shift+M` | Move focus from the terminal to the toolbar |

These are the defaults. Change them in the Shortcut Editor.

## Custom scripts

Open **Custom scripts → Add harness** to save a name, an executable command on the Rex host, and optional CLI flags. There are no preconfigured harnesses. Quote flag values containing spaces. RexWeb appends the first message after `--` by default. For a CLI that expects a prompt flag, put a single `{prompt}` in **CLI flags**, for example `--prompt-interactive={prompt}` for AGY. A saved harness can be selected as the default in any script or chosen at run time.

Add any run-specific messages under the saved prompt, then choose a harness and Rex session. RexWeb sends the saved prompt and additional messages together as the harness's first message in a new tab. An existing session uses the focused pane's working directory when Rex can report it. You can also specify an absolute path on the host. Scripts and harnesses persist across RexWeb restarts when `REXWEB_DATA_DIR` is configured, as it is in Docker.

## Token Usage

RexWeb can show how many tokens the coding harnesses on your hosts use. The numbers come from token_flow, a separate small service that reads the counts that Claude, Codex, AGY and Pi write to disk. RexWeb works without it.

1. Run your token_flow on each host whose usage you want to see, as the user who runs the harnesses there. Its README explains this and where its access token is.
2. In **Hosts & Activity**, add or edit the host and fill in **Token usage (optional)** with the token_flow URL and the access token.
3. Press **Test**, then **Save Host**. Saving these two fields leaves terminals and tunnels connected.

The top bar then shows the tokens per second over the last 30 seconds, for all hosts together: ↑ new input (including cache writes) and ↓ output. Click it, or run **Open Token Usage** in the Command Palette, for the drawer with a timeframe, one host or all of them, a chart and table by harness, and a chart and table by model (including cache reads). Where the top bar has no room for the button, use the palette. A dash means that a number isn't known, and the drawer usually says why.

The RexWeb server asks token_flow, not your browser, so the address has to work from there. In Docker, `127.0.0.1` is RexWeb's own container: see [reaching token_flow from the container](container-deployment.md#token-usage). Over plain `http://` the token crosses the network unencrypted.
