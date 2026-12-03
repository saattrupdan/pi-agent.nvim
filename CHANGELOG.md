# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- Running background jobs keep the enclosing iTerm2 tab marked as working.

- Active `/loop` runs stay working between iterations, including checking,
  waiting and compaction. Only terminal completion marks the loop finished.

### Added

- Unseen completions have a `●` marker beside the Pi pane's conversation title.

### Changed

- The focused Pi pane keeps its original high-contrast background and has a
  heavy default border. Only inactive panes get a lower-contrast, opaque
  background. Text colours and conversation titles stay unchanged.
- Pi panes stay opaque when inactive, keeping background files from showing
  through. The active pane remains marked by its coloured border and title.
- Multi-session iTerm2 tabs show status counts such as `1 finished · 2 working`,
  omitting idle sessions unless all are idle. Single-session labels stay simple.
- Focusing a visible Pi pane in the active terminal tab acknowledges only that
  pane's result. Hidden and background panes keep their unseen completions.
- Needs input and errors take priority over unseen completions, which take
  priority over ongoing work for iTerm2 tab colour and ordering.

## [0.3.0] - 2026-11-18

### Added

- Click any Pi pane to activate terminal input; press-and-drag selects text
  for copying with `y`, including directly from terminal mode.
- Mouse-wheel scrolling in Pi panes enters normal-mode scrollback from terminal
  mode, so wheel events browse history instead of reaching Pi.
- Publish a Pi-only, expiring iTerm2 session variable for optional automatic
  tab ordering, cleared when the last pane closes. Plain Neovim is unaffected.
- Direct iTerm2 vertical tabs now show one colored aggregate Pi status across all
  panes (Need input, Working, Error, Finished, or Idle), and show the Pi splash
  logo instead of Neovim's app icon while Pi panes run. Both reset on exit.
- Ordinary buffers from the original checkout now follow the focused validated
  Pi worktree when a matching file exists, and return to the base checkout when
  the final pane exits. Modified, special, unrelated, and missing-counterpart
  buffers are left untouched; optional nvim-tree rooting has no dependency.
- Pi panes now synchronize focus and Neovim's global cwd with validated Git
  worktrees discovered from session headers or unique OSC-title basenames.
  Splits continue to launch from the original checkout, and hiding/reopening
  restores the exact focused terminal buffer.
- Added a self-contained headless worktree/focus smoke script under `scripts`.

### Changed

- Pi now fills the editor above the command line by default, keeping the full
  border and session title visible. Explicit width and height settings still apply.
- Mouse-wheel scrolling back to the latest Pi output now returns to terminal
  mode automatically, so the prompt is ready for input.
- New Pi panes start Idle without a dot. Only a response completed while its
  iTerm2 tab is inactive shows Finished with a green dot; selecting the tab
  acknowledges Finished back to Idle. All Pi panes share this tab status.

### Fixed

- Mouse-wheel scrolling focuses the Pi pane under the pointer and uses the same
  scrollback handler from terminal and normal mode, returning to input at the bottom.
- Mouse selection keeps text under the pointer with large `scrolloff` settings;
  releasing the mouse restores the pane's original scroll margin.
- Ctrl+L now starts a new conversation when footer usage bars contain twelve or
  more filled blocks, instead of mistaking those bars for the fresh splash logo
  and only reloading extensions.
- Prevent Neovim from crashing when Pi exits during the Ctrl+X close
  confirmation by leaving terminal mode before opening the prompt.
- Ignore wheel-down at the Pi prompt before leaving terminal mode or attempting
  to scroll, preventing a visible mode-switch flicker.
- Pi scrollback now honors Neovim's `scrolloff`, so cursor navigation starts
  scrolling at the configured distance from either edge of the pane.
- Keep iTerm2 tabs Working while Pi resumes after isolated-branch creation or
  cleanup, and recognise completion after the replacement process resets its counter.
- Wheel-down in Pi scrollback stops at the latest output instead of showing
  blank space past the end when Neovim's global `scrolloff` is large.
- Keep iTerm2 tabs Working through Pi retries, recovery, and queued
  continuations; mark a response Finished only after the whole run settles.
- iTerm2 status and icon now use Neovim's terminal stdout; full-screen
  Neovim has no controlling `/dev/tty`, so neither update arrived before.
- iTerm2 status now appears before the Pi icon's first-use permission prompt
  can pause further terminal control sequences.
- Terminal-mode scrollback browsing now stays in place while Pi streams output,
  and following resumes when returning to the bottom or prompt. Added a focused
  headless fake-output regression script under `scripts`.
- Closing a Pi pane or exiting Neovim tolerates a job channel that became invalid
  before its scheduled exit callback ran, while retaining process-group cleanup
  when the job PID is available.
- Exiting Neovim or explicitly closing a Pi pane now terminates the Pi job's
  POSIX process group, including nested Pi descendants, while preserving normal
  terminal-job cleanup.
- Nonzero Pi exits now preserve the terminal pane and output with an exit-code
  notification and close/restart guidance; successful exits still clean up.
- Pi panes use regular TUI mode so Neovim can scroll through terminal history
  after Pi changed its default to fullscreen.
- Hidden-session cwd synchronization now corrects a mismatched window-local cwd
  even when the global cwd already matches the focused worktree.
- The focused validated worktree remains the global cwd while switching between
  file-tree and ordinary buffers, even when the Pi float is hidden; synchronization
  avoids introducing window-local cwd state or recursive `DirChanged` loops.
- OSC titles now match the longest unambiguous known worktree basename, including
  basenames containing ` - `, without mistaking a conversation-name field for a
  cwd.
- Global cwd synchronization now updates the tab-independent cwd even when the
  focused window has a local `:lcd`.
- Worktree polling now shares a throttled snapshot across panes and refreshes on
  misses, while avoiding redundant Git-root lookups.
- Worktree discovery now refreshes while Pi is running, so newly created managed
  worktrees can be followed from delayed session metadata or OSC titles.
- Terminal pane buffers retain their plugin identity after `termopen`, keeping
  focus tracking and exact focused-pane restoration reliable.
- Pi terminal children now clear inherited parent session identity and disable
  worktree isolation only for non-Git launches, so Pi starts reliably outside
  Git repositories.
- Split-pane frames now reserve recursive border extents and subtree minimums,
  preventing title overlap in nested layouts while shrinking pane gaps safely
  when constrained and preserving named, custom, and borderless borders.

## [0.2.0] - 2026-09-20

### Fixed

- `<C-l>` now sends `/new` by itself for active conversations, avoiding the race
  where an immediately queued `/reload` could run while Pi was still switching
  sessions and leave the original conversation active.
- `<C-l>` now reliably starts a new session after the splash screen has moved
  into terminal scrollback, instead of misdetecting the pane as fresh and only
  reloading extensions.
- Pane titles now follow Pi when it switches sessions — `/resume`, `/new`, and
  tree forks update the border and buffer title to the session actually in use.
  The name is read from the terminal title Pi sets (`π - <name> - <cwd>`), which
  Pi refreshes on every session switch and rename; the session file the pane
  launched with goes quiet once Pi moves on, so it is now only a fallback for
  when Pi never claims the terminal title. Polling that file alone left the title
  stuck on the pre-resume conversation forever.
- Buffer title now updates reliably within ~500ms of session start: the title
  poll runs every 500ms and reads a buffer variable, so it is cheap enough to
  keep the border title in step with Pi at all times.

### Added

- `keymap`, `abort_keymap`, and `new_session_keymap` now accept a table of
  strings in addition to a single string, allowing multiple keybindings — e.g.
  `{ "<C-,>", "<leader>cc" }` for tmux-compatible local + leader bindings.
- Active Pi pane now has a distinct background colour and inactive panes are
  slightly transparent (Neovim 0.10+), making the focused session more prominent
  in split view.

### Fixed

- Corrected vertical centering of the floating pane: the calculation now accounts
  for border rows and `cmdheight`, so the visual frame (border + content) is truly
  centered within the usable editor area.
- Fixed floating window centering: border extents are now derived from the
  configured `border` value (supporting `"none"`, named borders, and custom
  border tables); frame size is computed from usable area (excluding
  `cmdheight`) then border is subtracted for content size; row/col are clamped
  to valid bounds to avoid negative values for small editors.
- Pi pane titles now poll the session directory captured when each pane starts,
  so moving between buffers or repos cannot make split panes share or lose
  conversation names.
- Split-pane titles now follow their own Pi session files and continue polling
  for `/name` changes, instead of reusing whichever pane wrote most recently.
- Floating window height reduced by 1 line to give the Pi footer breathing room
  at the bottom.
- Buffer name collision error (`E95: Buffer with this name already exists`) when
  toggling with multiple split panes — buffer names now include the session ID
  to guarantee uniqueness.
- Buffer name now syncs with the conversation name, so `:ls` and bufferline
  plugins show the session title instead of a generic name.
- Each split pane now has its conversation name shown in the title — inactive
  panes now display the session title correctly instead of showing a generic
  title.
- Each split pane now has an independent Pi session with its own conversation
  title, instead of all panes sharing the same session name.
- Inactive Pi panes now follow their output: when a non-focused session emits
  new lines it scrolls to the bottom instead of jumping to the top. The focused
  pane keeps its browsing-view behaviour so scrolling back to read is preserved.
- Streaming output no longer auto-scrolls when browsing in normal mode: the
  cursor stays where you are instead of jumping to follow new output.
- `ctrl+l` on a fresh splash screen (no conversation history) no longer shows a
  black screen — it now just reloads extensions to reset the input box without
  sending `/new`, preserving the splash. With history, it still confirms before
  resetting.
- Pressing `V` (shift+v) now uses line-wise visual mode instead of character-wise,
  so extending the selection with `k`/`j` selects whole lines rather than a
  column-bounded range.

### Added

- `<C-l>` now asks for confirmation before sending `/new` to start a fresh
  session, preventing accidental resets. Default is Yes (press `<Enter>` to
  confirm). Configurable via `new_session_keymap`.
- `pane_gap` configures empty cells between tiled Pi panes, defaulting to one
  cell so active borders do not overlap adjacent panes.
- Floating Pi area now supports multiple live terminal sessions in tiled panes:
  `<C-s>` splits the current pane, `<C-x>` closes the current pane/session
  (after a one-key confirmation), and
  `<C-w>h/j/k/l` plus `<C-w><C-w>` navigate among visible Pi panes with
  buffer-local mappings.
- Yanks from the agent buffer are post-processed via `TextYankPost`: each
  line has terminal padding, box-drawing vertical glyphs (`│ ┃ ║ ╽ ╿ ▏ ▕ ╎
  ╏ ┆ ┇ ┊ ┋ |`), and the input-box `>` prompt stripped from its edges;
  border-only lines (`┌─┐`, `└─┘`, etc.) are dropped; leading and trailing
  blank lines are removed. The on-screen visual highlight is unchanged —
  only the register contents are cleaned, so the UI is never touched.

### Changed

- Floating Pi area now defaults to 90% × 90% of the editor (up from 80%) and
  rerenders its pane layout when Neovim is resized.
- Terminal buffer no longer forces insert mode on open — vim commands work
  immediately. Press `<CR>` in terminal mode to return to insert mode.
- Closed pane confirmation (`<C-x>`) now defaults to Yes (press `<Enter>` to
  confirm) instead of No.

### Fixed

- Splitting panes inside an existing left/right split now uses top/bottom splits
  for both first-level halves instead of creating extra side-by-side columns.
- Splitting the original left pane after splitting the right pane now correctly
  creates a top/bottom split instead of falling back to a full-width layout.
- Multi-pane splitting now uses layout-derived pane rectangles and contextual
  parent split orientation, so full-width panes split side-by-side while
  left/right child panes split top/bottom.
- Directional pane navigation now ranks layout edges and overlapping ranges, so
  up/down moves to the spatial pane directly above/below instead of an unrelated
  left-most pane.
- The active Pi pane is highlighted when multiple panes are visible, including
  after focus changes, splits, closes, and layout rerenders.
- Pane navigation from terminal mode now lands in the destination Pi pane and
  returns to terminal mode; navigation from normal mode stays in normal mode.
- Streaming output no longer jumps the floating terminal away from the
  conversation history when browsing scrollback in normal mode.

## [0.1.0] - 2026-05-23

### Added

- Floating terminal window that runs the `pi` CLI, sized at 70% × 70% of the
  editor by default.
- Automatic `cd` into the git root of the current buffer, falling back to `cwd`
  when not in a git worktree.
- `:PiAgent`, `:PiAgentOpen`, and `:PiAgentClose` user commands.
- Default `<C-,>` toggle keymap in normal and terminal modes, configurable via
  `keymap` (set to `false`/`""` to disable).
- `abort_keymap` option (default `<C-c>`) that sends `<Esc>` to Pi to abort the
  current run without leaving terminal mode.
- `<C-o>` is forwarded to Pi inside the agent buffer so a global tmap can't
  swallow Pi's detailed-tool-output toggle.
- `ExitPre` autocmd that stops the agent job on `:wqa` / `:qa` so Neovim doesn't
  raise `E947`.
