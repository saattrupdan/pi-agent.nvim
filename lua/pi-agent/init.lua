local M = {}

local state = {
  sessions = {},
  layout = nil,
  current_id = nil,
  focused_id = nil,
  next_id = 1,
  visible = false,
  suppress_focus_events = false,
  syncing_cwd = false,
  base_cwd = nil,
  base_git_root = nil,
  worktree_paths = nil,
  worktree_basenames = nil,
  worktree_snapshot_at = nil,
  buffer_origins = {},
  buffer_focus_sync = false,
  iterm_status = nil,
  iterm_text = nil,
  iterm_marker_at = nil,
  tab_active = true,
}

local defaults = {
  command = "pi",
  width = 1.0,
  height = 1.0,
  border = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" },
  pane_gap = 1,
  keymap = "<C-,>",
  abort_keymap = "<C-c>",
  new_session_keymap = "<C-l>",
}

M.config = vim.deepcopy(defaults)

local ACTIVE_BORDER = "PiAgentActiveBorder"
local ACTIVE_TITLE = "PiAgentActiveTitle"
local ACTIVE_NORMAL = "PiAgentActiveNormal"
local INACTIVE_NORMAL = "PiAgentInactiveNormal"
local PLUGIN_ROOT = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h")
local STATUS_EXTENSION = PLUGIN_ROOT .. "/lua/pi-agent/status.ts"
local ICON_PATH = PLUGIN_ROOT .. "/media/pi-tab-icon.png"
local ITERM_MARKER = "pi_agent_sort_status"
local ITERM_MARKER_INTERVAL = 5
local ITERM_MARKER_LIFETIME = 20
local ITERM_STATUSES = {
  starting = { text = "Starting", color = "#8e8e93" },
  idle = { text = "Idle", color = "" },
  finished = { text = "Finished", color = "#30d158" },
  working = { text = "Working", color = "#ff9f0a" },
  need_input = { text = "Need input", color = "#ff453a" },
  error = { text = "Error", color = "#ff3b30" },
}
local CELL_ASPECT_RATIO = 2.2

-- Marker-based session claiming to fix race condition when multiple panes launch
local MARKER_DIR = nil

--- Get the marker directory for the current plugin.
local function get_marker_dir()
  if MARKER_DIR then
    return MARKER_DIR
  end
  local agent_dir = vim.env.PI_CODING_AGENT_DIR
  if agent_dir and agent_dir ~= "" then
    agent_dir = vim.fn.expand(agent_dir)
  else
    agent_dir = vim.fn.expand("~/.pi/agent")
  end
  MARKER_DIR = agent_dir .. "/session_markers"
  vim.fn.mkdir(MARKER_DIR, "p")
  return MARKER_DIR
end

--- Compute Pi's session directory for a given cwd.
local function pi_session_dir_with_marker(cwd)
  local session_dir = vim.env.PI_CODING_AGENT_SESSION_DIR
  if session_dir and session_dir ~= "" then
    return vim.fn.expand(session_dir)
  end

  local agent_dir = vim.env.PI_CODING_AGENT_DIR
  if agent_dir and agent_dir ~= "" then
    agent_dir = vim.fn.expand(agent_dir)
  else
    agent_dir = vim.fn.expand("~/.pi/agent")
  end

  local encoded = cwd:gsub("^[/\\]", "")
  encoded = encoded:gsub("[/\\:]", "-")
  return agent_dir .. "/sessions/--" .. encoded .. "--"
end

--- Create a marker file for a session. Returns marker path and creation time.
local function create_marker(cwd, session_id)
  local marker_dir = get_marker_dir()
  local encoded = cwd:gsub("^[/\\]", "")
  encoded = encoded:gsub("[/\\:]", "-")
  local timestamp = os.time()
  local marker_name = string.format("%d_%s_%s.marker", timestamp, encoded, session_id)
  local marker_path = marker_dir .. "/" .. marker_name
  local content = vim.json.encode({
    cwd = cwd,
    session_id = session_id,
    created_at = timestamp,
    pid = vim.fn.getpid(),
  })
  local file = io.open(marker_path, "w")
  if file then
    file:write(content)
    file:close()
  end
  return marker_path, timestamp
end

--- Read all markers for a given cwd.
local function read_markers_for_cwd(cwd)
  local marker_dir = get_marker_dir()
  local encoded = cwd:gsub("^[/\\]", "")
  encoded = encoded:gsub("[/\\:]", "-")
  local pattern = marker_dir .. "/" .. "*_" .. encoded .. "_*.marker"
  local entries = vim.fn.glob(pattern, true, true)
  local markers = {}
  for _, path in ipairs(entries) do
    local file = io.open(path, "r")
    if file then
      local content = file:read("*a")
      file:close()
      local ok, data = pcall(vim.json.decode, content)
      if ok and data then
        table.insert(markers, { path = path, data = data })
      end
    end
  end
  return markers
end

--- Delete a marker file.
local function delete_marker(path)
  if path and vim.fn.filereadable(path) == 1 then
    pcall(vim.fn.delete, path)
  end
end

--- Clean up old markers older than max_age_seconds.
local function cleanup_old_markers(max_age_seconds)
  local marker_dir = get_marker_dir()
  if not vim.fn.isdirectory(marker_dir) then
    return
  end
  local pattern = marker_dir .. "/*.marker"
  local entries = vim.fn.glob(pattern, true, true)
  local now = os.time()
  for _, path in ipairs(entries) do
    local ftime = vim.fn.getftime(path)
    if now - ftime > max_age_seconds then
      pcall(vim.fn.delete, path)
    end
  end
end

--- Find JSONL file for a marker. Returns path, mtime, size or nil.
local function find_jsonl_for_marker(marker, cwd, since, claimed_session_id)
  if not marker or not marker.data then
    return nil, nil, nil
  end
  local session_id = marker.data.session_id
  if not session_id then
    return nil, nil, nil
  end
  -- Try exact session ID match first
  local dir = pi_session_dir_with_marker(cwd)
  local pattern = dir .. "/*_" .. session_id .. ".jsonl"
  local entries = vim.fn.glob(pattern, true, true)
  if vim.tbl_isempty(entries) then
    return nil, nil, nil
  end
  local newest, newest_time = nil, -1
  for _, path in ipairs(entries) do
    local ftime = vim.fn.getftime(path)
    if ftime >= (since or 0) and ftime > newest_time then
      newest, newest_time = path, ftime
    end
  end
  return newest, newest_time, newest and vim.fn.getfsize(newest) or nil
end

local function git_root(start_dir)
  local result = vim.fn.systemlist({ "git", "-C", start_dir, "rev-parse", "--show-toplevel" })
  if vim.v.shell_error ~= 0 or not result[1] or result[1] == "" then
    return nil
  end
  return result[1]
end

local function resolve_cwd()
  local cwd = vim.fn.getcwd()
  local root = git_root(cwd)
  return root or cwd, root
end

local function normalized_path(path)
  if not path or path == "" then
    return nil
  end
  local absolute = vim.fn.fnamemodify(path, ":p")
  absolute = absolute:gsub("[/\\\\]+$", "")
  return absolute == "" and "/" or absolute
end

local function real_path(path)
  if not path then
    return nil
  end
  local resolved = vim.loop and vim.loop.fs_realpath and vim.loop.fs_realpath(path)
  return normalized_path(resolved or path)
end

local WORKTREE_REFRESH_INTERVAL = 0.1

local function discover_worktrees(force)
  local now = vim.loop.hrtime() / 1000000000
  if state.worktree_paths
      and state.worktree_snapshot_at
      and now - state.worktree_snapshot_at < WORKTREE_REFRESH_INTERVAL then
    return state.worktree_paths, state.worktree_basenames
  end

  -- Worktrees can be created while Pi is running. Share one throttled Git
  -- snapshot across panes, and let misses refresh as soon as the throttle
  -- allows instead of waiting for a lifecycle restart.
  state.worktree_paths = {}
  state.worktree_basenames = {}
  state.worktree_snapshot_at = now
  -- A non-Git lifecycle has no worktrees to discover. In particular, do not
  -- run `git worktree list` against an arbitrary cwd: `git_root` already
  -- established that this lifecycle is outside a repository.
  local base = state.base_git_root
  if not base then
    return state.worktree_paths, state.worktree_basenames
  end

  -- base_git_root is already the Git root when this lifecycle started in a
  -- repository, so do not run another rev-parse for every poll.
  local lines = vim.fn.systemlist({ "git", "-C", base, "worktree", "list", "--porcelain" })
  if vim.v.shell_error ~= 0 then
    return state.worktree_paths, state.worktree_basenames
  end

  for _, line in ipairs(lines) do
    local path = line:match("^worktree%s+(.+)$")
    if path then
      local listed = normalized_path(path)
      if listed and vim.fn.isdirectory(listed) == 1 then
        state.worktree_paths[listed] = listed
        local resolved = real_path(listed)
        if resolved then
          state.worktree_paths[resolved] = listed
        end
        local basename = vim.fn.fnamemodify(listed, ":t")
        state.worktree_basenames[basename] = state.worktree_basenames[basename] or {}
        table.insert(state.worktree_basenames[basename], listed)
      end
    end
  end
  return state.worktree_paths, state.worktree_basenames
end

local function validated_worktree(path)
  local candidate = normalized_path(path)
  if not candidate then
    return nil
  end
  local paths = discover_worktrees()
  local listed = paths[candidate] or paths[real_path(candidate)]
  if not listed then
    paths = discover_worktrees(true)
    listed = paths[candidate] or paths[real_path(candidate)]
  end
  if listed then
    return listed
  end
  -- Non-git directories retain the plugin's original cwd behavior.
  if next(paths) == nil and normalized_path(state.base_cwd) == candidate then
    return candidate
  end
  return nil
end

local function worktree_for_basename(basename)
  if not basename or basename == "" then
    return nil
  end
  local _, names = discover_worktrees()
  local candidates = names[basename]
  if not (candidates and #candidates == 1) then
    _, names = discover_worktrees(true)
    candidates = names[basename]
  end
  if candidates and #candidates == 1 then
    return candidates[1]
  end
  return nil
end

local function follow_session_cwd(session)
  local cwd = validated_worktree(session and session.cwd) or state.base_cwd
  if not cwd or state.syncing_cwd
    or (vim.fn.getcwd(-1, -1) == cwd and vim.fn.getcwd() == cwd) then
    return
  end

  state.syncing_cwd = true
  pcall(vim.api.nvim_set_current_dir, cwd)
  state.syncing_cwd = false
end

local function sync_focused_file(session)
  if state.buffer_focus_sync or not session or not state.base_cwd or not state.base_git_root then
    return
  end
  local target_root = validated_worktree(session.cwd) or state.base_cwd
  local tree = package.loaded["nvim-tree.api"]
  if tree and tree.tree and tree.tree.change_root then
    state.buffer_focus_sync = true
    pcall(tree.tree.change_root, target_root)
    state.buffer_focus_sync = false
  end
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" or vim.bo[buf].modified then
    return
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return
  end
  local path = real_path(name)
  local base = real_path(state.base_cwd)
  local rel
  if path == base then
    rel = ""
  elseif path and base and path:sub(1, #base + 1) == base .. "/" then
    rel = path:sub(#base + 2)
  end
  local tracked = state.buffer_origins[buf]
  if tracked and tracked.path ~= path then
    state.buffer_origins[buf] = nil
    tracked = nil
  end
  local origin = tracked and tracked.origin
  if rel ~= nil then
    origin = rel
    state.buffer_origins[buf] = { origin = rel, path = path }
  end
  if origin == nil then
    return
  end
  local target = origin == "" and target_root or (target_root .. "/" .. origin)
  if vim.fn.filereadable(target) ~= 1 then
    return
  end
  local target_real = real_path(target)
  if path == target_real then
    return
  end
  local target_buf
  for _, candidate in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(candidate) and real_path(vim.api.nvim_buf_get_name(candidate)) == target_real then
      target_buf = candidate
      break
    end
  end
  if not target_buf then
    target_buf = vim.fn.bufadd(target)
    vim.fn.bufload(target_buf)
  end
  if vim.bo[target_buf].modified then
    return
  end
  state.buffer_origins[target_buf] = { origin = origin, path = target_real }
  state.buffer_focus_sync = true
  pcall(vim.api.nvim_win_set_buf, win, target_buf)
  state.buffer_focus_sync = false
end

local function follow_focused_session_cwd()
  local session = state.sessions[state.focused_id or state.current_id]
  if state.layout and session then
    follow_session_cwd(session)
    sync_focused_file(session)
  end
end

local function in_terminal_mode()
  return vim.api.nvim_get_mode().mode:sub(1, 1) == "t"
end

local function begin_lifecycle()
  if state.base_cwd then
    return
  end
  local cwd, root = resolve_cwd()
  state.base_cwd = cwd
  state.base_git_root = root
  state.worktree_paths = nil
  state.worktree_basenames = nil
  state.worktree_snapshot_at = nil
end

local function restore_base_cwd()
  if state.base_cwd and vim.fn.isdirectory(state.base_cwd) == 1 then
    state.syncing_cwd = true
    pcall(vim.api.nvim_set_current_dir, state.base_cwd)
    state.syncing_cwd = false
  end
end

local function clear_lifecycle()
  if state.base_cwd and state.base_git_root then
    sync_focused_file({ cwd = state.base_cwd })
  end
  restore_base_cwd()
  state.buffer_origins = {}
  state.base_cwd = nil
  state.base_git_root = nil
  state.worktree_paths = nil
  state.worktree_basenames = nil
  state.worktree_snapshot_at = nil
  state.current_id = nil
  state.focused_id = nil
  state.layout = nil
  state.visible = false
end

local function terminal_env(status_path)
  return {
    PI_AGENT_STATUS_FILE = status_path,
    -- Never let a pane inherit the managed Pi session that launched Neovim.
    PI_WORKTREE_SESSION_MANIFEST = "",
    PI_SESSION_FILE = "",
    PI_SESSION_ID = "",
    -- Worktree isolation is meaningful only when the lifecycle started in Git.
    PI_WORKTREE_ISOLATION_DISABLE = state.base_git_root and "" or "1",
  }
end

local function is_valid_win(win)
  return win and vim.api.nvim_win_is_valid(win)
end

local function is_valid_buf(buf)
  return buf and vim.api.nvim_buf_is_valid(buf)
end

--- Compute border extents from a Neovim border value.
-- Returns top, bottom, left, and right in cells.
-- @param border A named border or custom border table.
-- @return number top, number bottom, number left, number right
local function border_extents_for(border)
  -- Neovim treats an empty border string like "none". Unlike the other named
  -- borders, "shadow" occupies only the right and bottom cells.
  if border == "none" or border == "" then
    return 0, 0, 0, 0
  end
  if type(border) == "string" then
    if border == "shadow" then
      return 0, 1, 0, 1
    end
    -- The remaining named borders are one cell thick on every side.
    return 1, 1, 1, 1
  end
  if type(border) == "table" then
    -- Normalize border to 8 entries per Neovim's repeat semantics:
    -- Any length that divides 8 (1, 2, or 4) is repeated modulo-style to 8 entries.
    -- 8 entries -> use as-is
    local normalized = {}
    local len = #border
    if len == 8 then
      for i = 1, 8 do
        normalized[i] = border[i]
      end
    elseif len > 0 and (8 % len == 0) then
      -- Modulo repetition: normalized[i] = border[((i - 1) % len) + 1]
      for i = 1, 8 do
        normalized[i] = border[((i - 1) % len) + 1]
      end
    else
      -- Pass through as-is (unknown length)
      for i = 1, 8 do
        normalized[i] = border[i]
      end
    end

    -- Any non-empty border char counts as 1 cell (ignore byte length for UTF-8)
    local function is_border_char(val)
      if not val then return false end
      if type(val) == "string" then return val ~= "" end
      if type(val) == "table" then return (val[1] or "") ~= "" end
      return false
    end

    -- 8-side format: [top_left, top, top_right, right, bottom_right, bottom, bottom_left, left]
    local top = is_border_char(normalized[2]) and 1 or 0
    local bottom = is_border_char(normalized[6]) and 1 or 0
    local left = is_border_char(normalized[8]) and 1 or 0
    local right = is_border_char(normalized[4]) and 1 or 0
    return top, bottom, left, right
  end
  -- Fallback: assume 1 cell on all sides
  return 1, 1, 1, 1
end

local function border_extents()
  return border_extents_for(M.config.border)
end

local function inactive_border()
  -- Keep inactive frames the same size as active custom frames. A blank border
  -- with different extents would either overlap its neighbour or add an
  -- unexpected gap when focus changes.
  local top, bottom, left, right = border_extents()
  if top + bottom + left + right == 0 then
    return "none"
  end

  local blank = { " ", "NormalNC" }
  local empty = ""
  return {
    top > 0 and blank or empty,
    top > 0 and blank or empty,
    top > 0 and blank or empty,
    right > 0 and blank or empty,
    bottom > 0 and blank or empty,
    bottom > 0 and blank or empty,
    bottom > 0 and blank or empty,
    left > 0 and blank or empty,
  }
end

local function pane_gap()
  local gap = M.config.pane_gap
  if type(gap) ~= "number" and type(gap) ~= "string" then
    return 0
  end
  return math.max(0, math.floor(tonumber(gap) or 0))
end

-- Return the smallest complete frame that can contain a subtree. A frame
-- includes its border, unlike the width/height passed to nvim_open_win.
local function subtree_minimum(node)
  local top, bottom, left, right = border_extents()
  if not node or node.id then
    return left + right + 1, top + bottom + 1
  end

  local first_width, first_height = subtree_minimum(node.first)
  local second_width, second_height = subtree_minimum(node.second)
  if node.split == "vertical" then
    return first_width + pane_gap() + second_width, math.max(first_height, second_height)
  end
  return math.max(first_width, second_width), first_height + pane_gap() + second_height
end

local function pane_area()
  -- Usable area excludes the command line at the bottom.
  local usable_lines = math.max(0, vim.o.lines - vim.o.cmdheight)
  local editor_width = math.max(0, vim.o.columns)

  -- Compute the total frame size (content + border) as percentage of usable area.
  -- Round to nearest integer for better approximation of the configured percentage.
  local frame_height = math.max(1, math.floor(usable_lines * M.config.height + 0.5))
  local frame_width = math.max(1, math.floor(editor_width * M.config.width + 0.5))
  local minimum_width, minimum_height = subtree_minimum(state.layout)

  -- A split may need more room than the configured percentage. Expand within
  -- the editor when possible; if the editor itself is smaller, stay bounded by
  -- it rather than inventing a frame outside the screen.
  frame_height = math.min(usable_lines, math.max(frame_height, minimum_height))
  frame_width = math.min(editor_width, math.max(frame_width, minimum_width))

  -- Center the frame within the usable area and keep its origin in bounds.
  local row = math.max(0, math.floor((usable_lines - frame_height) / 2))
  local col = math.max(0, math.floor((editor_width - frame_width) / 2))

  return {
    row = row,
    col = col,
    width = frame_width,
    height = frame_height,
  }
end

-- Split a parent dimension without ever allocating more than it contains.
-- When both subtree minima fit, they are hard lower bounds and the requested
-- gap is reduced only as much as necessary. If the editor is physically too
-- small, return bounded allocations and let the child windows be clipped by
-- Neovim rather than producing out-of-bounds coordinates.
local function split_size(size, gap, first_minimum, second_minimum)
  size = math.max(0, math.floor(size or 0))
  gap = math.max(0, math.floor(gap or 0))
  first_minimum = math.max(1, math.floor(first_minimum or 1))
  second_minimum = math.max(1, math.floor(second_minimum or 1))

  local minimum_total = first_minimum + second_minimum
  local actual_gap = math.min(gap, math.max(0, size - minimum_total))
  if size >= minimum_total + actual_gap then
    local extra = size - actual_gap - minimum_total
    local first = first_minimum + math.floor(extra / 2)
    return first, size - actual_gap - first, actual_gap
  end

  -- No two positive allocations can satisfy the subtree minima here. Drop the
  -- gap and divide the available cells without allowing either child past the
  -- parent's end. This branch is only for impossible editor dimensions.
  actual_gap = 0
  if size <= 1 then
    return size, 0, actual_gap
  end
  local first = math.floor(size / 2)
  return first, size - first, actual_gap
end

local function first_leaf(node)
  if not node then
    return nil
  end
  if node.id then
    return node.id
  end
  return first_leaf(node.first) or first_leaf(node.second)
end

local function collect_leaves(node, leaves)
  if not node then
    return leaves
  end
  if node.id then
    table.insert(leaves, node.id)
    return leaves
  end
  collect_leaves(node.first, leaves)
  collect_leaves(node.second, leaves)
  return leaves
end

local function each_session(callback)
  for id, session in pairs(state.sessions) do
    callback(session, id)
  end
end

local function id_in_layout(id)
  if not id then
    return false
  end
  for _, leaf_id in ipairs(collect_leaves(state.layout, {})) do
    if leaf_id == id then
      return true
    end
  end
  return false
end

local function valid_layout_session(id)
  return id_in_layout(id) and state.sessions[id] ~= nil
end

local function current_session_id()
  local current_win = vim.api.nvim_get_current_win()
  for id, session in pairs(state.sessions) do
    if session.win == current_win and is_valid_win(session.win) and valid_layout_session(id) then
      return id
    end
  end

  local current_buf = vim.api.nvim_get_current_buf()
  for id, session in pairs(state.sessions) do
    if session.buf == current_buf and valid_layout_session(id) then
      return id
    end
  end

  if valid_layout_session(state.current_id) then
    return state.current_id
  end

  local first_id = first_leaf(state.layout)
  if valid_layout_session(first_id) then
    return first_id
  end
  return nil
end

local function remember_view_if_browsing(session)
  if not session or not is_valid_win(session.win) or vim.api.nvim_get_current_win() ~= session.win then
    if session then
      session.view = nil
    end
    return
  end
  vim.api.nvim_win_call(session.win, function()
    if vim.fn.line("w$") >= vim.fn.line("$") then
      session.view = nil
    else
      session.view = vim.fn.winsaveview()
    end
  end)
end

local function restore_browsing_view(session)
  if not session or not session.view or not is_valid_win(session.win) then
    return
  end

  local view = vim.deepcopy(session.view)
  vim.api.nvim_win_call(session.win, function()
    vim.fn.winrestview(view)
  end)
end

local function follow_output(session)
  if not session or not is_valid_win(session.win) then
    return
  end
  vim.api.nvim_win_call(session.win, function()
    pcall(vim.api.nvim_win_set_cursor, session.win, { vim.fn.line("$"), 0 })
  end)
end

local function rects_for_layout(node, rect, rects)
  if not node then
    return rects
  end
  if node.id then
    local top, bottom, left, right = border_extents()
    rects[node.id] = {
      row = rect.row,
      col = rect.col,
      width = math.max(1, rect.width - left - right),
      height = math.max(1, rect.height - top - bottom),
    }
    return rects
  end

  local gap = pane_gap()
  if node.split == "vertical" then
    local first_minimum_width = subtree_minimum(node.first)
    local second_minimum_width = subtree_minimum(node.second)
    local first_width, second_width, actual_gap = split_size(
      rect.width,
      gap,
      first_minimum_width,
      second_minimum_width
    )
    rects_for_layout(node.first, {
      row = rect.row,
      col = rect.col,
      width = first_width,
      height = rect.height,
    }, rects)
    rects_for_layout(node.second, {
      row = rect.row,
      col = rect.col + first_width + actual_gap,
      width = second_width,
      height = rect.height,
    }, rects)
  else
    local _, first_minimum_height = subtree_minimum(node.first)
    local _, second_minimum_height = subtree_minimum(node.second)
    local first_height, second_height, actual_gap = split_size(
      rect.height,
      gap,
      first_minimum_height,
      second_minimum_height
    )
    rects_for_layout(node.first, {
      row = rect.row,
      col = rect.col,
      width = rect.width,
      height = first_height,
    }, rects)
    rects_for_layout(node.second, {
      row = rect.row + first_height + actual_gap,
      col = rect.col,
      width = rect.width,
      height = second_height,
    }, rects)
  end
  return rects
end

--- Compute Pi's session directory for a given cwd.
-- Mirrors getDefaultSessionDirPath() in pi. When $PI_CODING_AGENT_SESSION_DIR is
-- set, Pi writes sessions directly there. Otherwise it uses
-- <agent_dir>/sessions/--<cwd>--, where <agent_dir> is $PI_CODING_AGENT_DIR or
-- ~/.pi/agent and <cwd> has its leading separator stripped and every / \ :
-- replaced with a dash. Pi resolves the path with path.resolve (no symlink
-- resolution), so we leave cwd as-is.
-- @param cwd The session working directory (absolute)
-- @return string The absolute path to Pi's session directory for this cwd
local function pi_session_dir(cwd)
  local session_dir = vim.env.PI_CODING_AGENT_SESSION_DIR
  if session_dir and session_dir ~= "" then
    return vim.fn.expand(session_dir)
  end

  local agent_dir = vim.env.PI_CODING_AGENT_DIR
  if agent_dir and agent_dir ~= "" then
    agent_dir = vim.fn.expand(agent_dir)
  else
    agent_dir = vim.fn.expand("~/.pi/agent")
  end

  local encoded = cwd:gsub("^[/\\]", "")
  encoded = encoded:gsub("[/\\:]", "-")
  return agent_dir .. "/sessions/--" .. encoded .. "--"
end

--- Read the cwd from the first (header) entry in a Pi session file.
-- @param path Absolute path to the session file
-- @return string|nil The session cwd, or nil when unavailable
local function read_session_header_cwd(path)
  local file = io.open(path, "r")
  if not file then
    return nil
  end
  local line = file:read("*l")
  file:close()
  if not line then
    return nil
  end
  local ok, entry = pcall(vim.json.decode, line)
  if ok and type(entry) == "table" and type(entry.cwd) == "string" then
    return entry.cwd
  end
  return nil
end

local function read_session_name_from_file(path)
  local file = io.open(path, "r")
  if not file then
    return nil
  end

  -- Walk lines and keep the name from the last session_info entry; an empty
  -- name explicitly clears the title (matching pi's getSessionName()).
  local name = nil
  for line in file:lines() do
    if line:find('"session_info"', 1, true) then
      local ok, entry = pcall(vim.json.decode, line)
      if ok and type(entry) == "table" and entry.type == "session_info" then
        local trimmed = entry.name and vim.trim(entry.name) or ""
        name = trimmed ~= "" and trimmed or nil
      end
    end
  end

  file:close()
  return name
end

local function new_session_id(id)
  local hrtime = vim.loop and vim.loop.hrtime and tostring(vim.loop.hrtime()) or ""
  local raw = string.format(
    "nvim-%d-%s-%d-%06d",
    os.time(),
    hrtime,
    id,
    math.random(0, 999999)
  )
  return raw:gsub("[^A-Za-z0-9._-]", "-")
end

-- Keep the old pi_session_dir for backward compatibility (used in create_marker, etc.)
-- but rename the new one that's used for session lookup
local function pi_session_dir(cwd)
  return pi_session_dir_with_marker(cwd)
end

local function find_session_file(cwd, since, session_id, known_path)
  if not cwd then
    return nil, nil, nil
  end

  if known_path and vim.fn.filereadable(known_path) == 1 then
    local ftime = vim.fn.getftime(known_path)
    if ftime >= (since or 0) then
      return known_path, ftime, vim.fn.getfsize(known_path)
    end
  end

  -- Marker-based session claiming: if a session_id is provided, try to find
  -- the session via marker files first to avoid race conditions when multiple
  -- panes launch simultaneously in the same cwd.
  if session_id then
    local markers = read_markers_for_cwd(cwd)
    for _, marker in ipairs(markers) do
      if marker.data and marker.data.session_id == session_id then
        local path, mtime, size = find_jsonl_for_marker(marker, cwd, since, session_id)
        if path then
          return path, mtime, size
        end
      end
    end
  end

  -- Fallback: scan session directory for newest matching JSONL
  local dir = pi_session_dir(cwd)
  local pattern = session_id and ("/*_" .. session_id .. ".jsonl") or "/*.jsonl"
  local entries = vim.fn.glob(dir .. pattern, true, true)
  if vim.tbl_isempty(entries) then
    return nil, nil, nil
  end

  local newest, newest_time = nil, -1
  for _, path in ipairs(entries) do
    local ftime = vim.fn.getftime(path)
    if ftime >= (since or 0) and ftime > newest_time then
      newest, newest_time = path, ftime
    end
  end

  return newest, newest_time, newest and vim.fn.getfsize(newest) or nil
end

--- Read the conversation name from the OSC title Pi writes to the terminal.
-- Pi titles the terminal "<app> - <name> - <cwd>", or "<app> - <cwd>" when the
-- session is unnamed, and refreshes it on `/name`, `/resume`, `/new` and tree
-- forks. That makes it the only source that follows a pane across session
-- switches — the session file the pane launched with goes stale.
-- @param buf The pane's terminal buffer
-- @param cwd Directory the pane launched Pi in, used to locate the trailing field
-- @return string|nil The session name, nil when the session is unnamed
-- @return boolean True when Pi has set a title (nil name is then authoritative)
-- @return string|nil The cwd basename from the title
local function session_name_from_term_title(buf, cwd)
  if not is_valid_buf(buf) then
    return nil, false
  end
  local ok, title = pcall(vim.api.nvim_buf_get_var, buf, "term_title")
  -- Neovim pre-fills the variable with the term:// URL until a program claims it.
  if not ok or type(title) ~= "string" or title == "" or title:find("^term://", 1, true) == 1 then
    return nil, false
  end

  -- Match only complete, unique worktree basenames. A basename may itself
  -- contain " - ", so choose the longest matching suffix rather than treating
  -- the last delimited field as the cwd.
  local function matching_suffixes(names)
    local matches = {}
    for basename, candidates in pairs(names) do
      if #candidates == 1 then
        local suffix = " - " .. basename
        if title:sub(-#suffix) == suffix then
          table.insert(matches, { basename = basename, suffix = suffix })
        end
      end
    end
    table.sort(matches, function(left, right)
      return #left.basename > #right.basename
    end)
    return matches
  end

  local _, names = discover_worktrees()
  local matches = matching_suffixes(names)
  if #matches == 0 then
    _, names = discover_worktrees(true)
    matches = matching_suffixes(names)
  end

  -- A non-Git launch still has a known cwd, even though there is no worktree
  -- listing to match. Keep that original launch-cwd behavior without guessing
  -- from an arbitrary final title field.
  if #matches == 0 then
    local launch_base = cwd and cwd ~= "" and vim.fn.fnamemodify(cwd, ":t") or nil
    if launch_base then
      local suffix = " - " .. launch_base
      if title:sub(-#suffix) == suffix then
        table.insert(matches, { basename = launch_base, suffix = suffix })
      end
    end
  end

  if #matches == 0 then
    return nil, true, nil
  end

  local match = matches[1]
  local body = title:sub(1, #title - #match.suffix)
  local first = body:find(" - ", 1, true)
  local name = first and vim.trim(body:sub(first + 3)) or ""
  return name ~= "" and name or nil, true, match.basename
end

local function session_title(session)
  if session and session.conversation_name then
    return string.format("%s · %d", session.conversation_name, session.id)
  end
  return string.format("pi-agent %d", session.id)
end

local function rename_session_buffer(session)
  if is_valid_buf(session.buf) then
    vim.api.nvim_buf_set_name(session.buf, "pi-agent: " .. session_title(session))
  end
end

--- Try to update the conversation name for a session from Pi's session file.
-- @param session The session object
-- @param cwd The current working directory of the session
-- @return boolean True when the visible title changed.
local function discover_session_cwd(session, title_cwd)
  local lookup_cwd = session.launch_cwd or state.base_cwd or session.cwd
  local path = find_session_file(
    lookup_cwd,
    session.started_at,
    session.session_id,
    session.session_file
  )
  if path then
    local header_cwd = read_session_header_cwd(path)
    local validated = validated_worktree(header_cwd)
    if validated then
      session.cwd = validated
    end
  end

  -- Pi's OSC title follows /resume and session switches, while its cwd field is
  -- only a basename. Do not trust it unless exactly one original-repo worktree
  -- has that basename.
  local title_worktree = worktree_for_basename(title_cwd)
  if title_worktree then
    session.cwd = title_worktree
  end
end

local function update_conversation_name(session, cwd)
  local path, mtime, size = find_session_file(
    cwd,
    session.started_at,
    session.session_id,
    session.session_file
  )
  if not path then
    return false
  end

  if path == session.session_file
      and mtime == session.session_mtime
      and size == session.session_size then
    return false
  end

  local name = read_session_name_from_file(path)
  session.session_file = path
  session.session_mtime = mtime
  session.session_size = size

  if name ~= session.conversation_name then
    session.conversation_name = name
    rename_session_buffer(session)
    return true
  end

  return false
end

local function window_config(rect, id, active)
  local session = state.sessions[id]
  local config = {
    relative = "editor",
    width = rect.width,
    height = rect.height,
    row = rect.row,
    col = rect.col,
    style = "minimal",
    border = active and M.config.border or inactive_border(),
    title_pos = "center",
  }

  -- Set title for all panes, not just the active one
  config.title = session and ((session.status == "finished" and "● " or "") .. session_title(session))
    or string.format("pi-agent %d", id)

  return config
end

local function split_direction(rect)
  local visual_width = rect.width
  local visual_height = rect.height * CELL_ASPECT_RATIO
  return visual_width > visual_height and "vertical" or "horizontal"
end

local function leaf_parent_split(node, target_id, parent_split)
  if not node then
    return nil
  end
  if node.id == target_id then
    return parent_split
  end
  return leaf_parent_split(node.first, target_id, node.split)
    or leaf_parent_split(node.second, target_id, node.split)
end

local function contextual_split_direction(id, rect)
  if leaf_parent_split(state.layout, id) == "vertical" then
    return "horizontal"
  end
  return split_direction(rect)
end

local function layout_rects()
  return rects_for_layout(state.layout, pane_area(), {})
end

local function setup_focus_highlights()
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local float = vim.api.nvim_get_hl(0, { name = "NormalFloat", link = false })
  local background = float.bg or normal.bg or (vim.o.background == "light" and 0xffffff or 0x1c1c1c)
  local target = vim.o.background == "light" and 0 or 255
  local inactive_background = 0
  for _, shift in ipairs({ 16, 8, 0 }) do
    local base = math.floor(background / 2 ^ shift) % 256
    inactive_background = inactive_background + math.floor(base * 0.86 + target * 0.14 + 0.5) * 2 ^ shift
  end

  -- Recompute generated colours on theme changes without replacing user overrides.
  vim.api.nvim_set_hl(0, "PiAgentActiveNormalDefault", { bg = background, fg = normal.fg or float.fg })
  vim.api.nvim_set_hl(0, "PiAgentInactiveNormalDefault", {
    bg = inactive_background,
    fg = normal.fg or float.fg,
  })
  vim.api.nvim_set_hl(0, ACTIVE_NORMAL, { default = true, link = "PiAgentActiveNormalDefault" })
  vim.api.nvim_set_hl(0, INACTIVE_NORMAL, { default = true, link = "PiAgentInactiveNormalDefault" })
  vim.api.nvim_set_hl(0, ACTIVE_BORDER, { default = true, link = "DiagnosticInfo" })
  vim.api.nvim_set_hl(0, ACTIVE_TITLE, { default = true, link = "DiagnosticInfo" })
end

local function update_active_marker()
  local rects = layout_rects()
  each_session(function(session, id)
    if not is_valid_win(session.win) then
      return
    end

    local active = id == state.current_id
    local rect = rects[id] or pane_area()
    vim.api.nvim_win_set_config(session.win, window_config(rect, id, active))
    vim.wo[session.win].winhighlight = active
        and "Normal:" .. ACTIVE_NORMAL .. ",NormalNC:" .. ACTIVE_NORMAL
          .. ",NormalFloat:" .. ACTIVE_NORMAL
          .. ",FloatBorder:" .. ACTIVE_BORDER .. ",FloatTitle:" .. ACTIVE_TITLE
      or "Normal:" .. INACTIVE_NORMAL .. ",NormalNC:" .. INACTIVE_NORMAL
        .. ",NormalFloat:" .. INACTIVE_NORMAL
    vim.wo[session.win].winblend = 0
  end)
end

local render_layout
local remove_session
local refresh_session_status

local function replace_leaf(node, target_id, replacement)
  if not node then
    return false
  end
  if node.id == target_id then
    for key in pairs(node) do
      node[key] = nil
    end
    for key, value in pairs(replacement) do
      node[key] = value
    end
    return true
  end
  return replace_leaf(node.first, target_id, replacement) or replace_leaf(node.second, target_id, replacement)
end

local function collapse_leaf(node, target_id)
  if not node then
    return nil, false
  end
  if node.id then
    if node.id == target_id then
      return nil, true
    end
    return node, false
  end

  local first, removed_first = collapse_leaf(node.first, target_id)
  local second, removed_second = collapse_leaf(node.second, target_id)
  if not removed_first and not removed_second then
    return node, false
  end
  if first and second then
    node.first = first
    node.second = second
    return node, true
  end
  return first or second, true
end

local function find_layout_rect(id)
  return layout_rects()[id]
end

local function range_overlap(start_a, end_a, start_b, end_b)
  return math.max(0, math.min(end_a, end_b) - math.max(start_a, start_b))
end

local function range_gap(start_a, end_a, start_b, end_b)
  if end_a < start_b then
    return start_b - end_a
  end
  if end_b < start_a then
    return start_a - end_b
  end
  return 0
end

local function better_pane_score(score, best_score)
  if not best_score then
    return true
  end
  for index, value in ipairs(score) do
    if value ~= best_score[index] then
      return value < best_score[index]
    end
  end
  return false
end

local function directional_score(direction, source, rect, candidate_id)
  local source_right = source.col + source.width
  local source_bottom = source.row + source.height
  local rect_right = rect.col + rect.width
  local rect_bottom = rect.row + rect.height
  local primary
  local overlap
  local gap
  local center_delta

  if direction == "h" then
    if rect_right > source.col then
      return nil
    end
    primary = source.col - rect_right
    overlap = range_overlap(source.row, source_bottom, rect.row, rect_bottom)
    gap = range_gap(source.row, source_bottom, rect.row, rect_bottom)
    center_delta = math.abs(source.row + source.height / 2 - (rect.row + rect.height / 2))
  elseif direction == "l" then
    if rect.col < source_right then
      return nil
    end
    primary = rect.col - source_right
    overlap = range_overlap(source.row, source_bottom, rect.row, rect_bottom)
    gap = range_gap(source.row, source_bottom, rect.row, rect_bottom)
    center_delta = math.abs(source.row + source.height / 2 - (rect.row + rect.height / 2))
  elseif direction == "k" then
    if rect_bottom > source.row then
      return nil
    end
    primary = source.row - rect_bottom
    overlap = range_overlap(source.col, source_right, rect.col, rect_right)
    gap = range_gap(source.col, source_right, rect.col, rect_right)
    center_delta = math.abs(source.col + source.width / 2 - (rect.col + rect.width / 2))
  else
    if rect.row < source_bottom then
      return nil
    end
    primary = rect.row - source_bottom
    overlap = range_overlap(source.col, source_right, rect.col, rect_right)
    gap = range_gap(source.col, source_right, rect.col, rect_right)
    center_delta = math.abs(source.col + source.width / 2 - (rect.col + rect.width / 2))
  end

  return {
    overlap > 0 and 0 or 1,
    primary,
    -overlap,
    gap,
    center_delta,
    candidate_id,
  }
end

local function nearest_pane(direction)
  local id = current_session_id()
  local session = id and state.sessions[id]
  if not session or not is_valid_win(session.win) then
    return nil
  end

  local rects = layout_rects()
  local source = rects[id]
  if not source then
    return nil
  end
  local best_id = nil
  local best_score = nil

  each_session(function(candidate, candidate_id)
    if candidate_id == id or not is_valid_win(candidate.win) then
      return
    end
    local rect = rects[candidate_id]
    if not rect then
      return
    end
    local score = directional_score(direction, source, rect, candidate_id)
    if score and better_pane_score(score, best_score) then
      best_score = score
      best_id = candidate_id
    end
  end)

  return best_id
end

local function focus_session(id, start_insert)
  local session = id and state.sessions[id]
  if not session or not is_valid_win(session.win) then
    return false
  end
  state.current_id = id
  state.focused_id = id
  vim.api.nvim_set_current_win(session.win)
  refresh_session_status(session)
  follow_session_cwd(session)
  update_active_marker()
  if start_insert then
    vim.schedule(function()
      if is_valid_win(session.win) and vim.api.nvim_get_current_win() == session.win then
        vim.cmd("startinsert")
      end
    end)
  end
  return true
end

local function cycle_pane()
  local leaves = collect_leaves(state.layout, {})
  if #leaves == 0 then
    return nil
  end

  local id = current_session_id()
  for index, leaf_id in ipairs(leaves) do
    if leaf_id == id then
      return leaves[index % #leaves + 1]
    end
  end
  return leaves[1]
end

local function navigate_pane(direction)
  local was_terminal = in_terminal_mode()
  if was_terminal then
    vim.cmd("stopinsert")
  end

  local target_id = direction == "w" and cycle_pane() or nearest_pane(direction)
  if not focus_session(target_id, was_terminal) and was_terminal then
    vim.schedule(function()
      vim.cmd("startinsert")
    end)
  end
end

local function mouse_session(fallback)
  local mouse = vim.fn.getmousepos()
  for _, session in pairs(state.sessions) do
    if session.win == mouse.winid and is_valid_win(session.win) then
      return session
    end
  end
  if mouse.winid == 0 then
    return fallback
  end
end

local function scroll_session(session, direction)
  session = mouse_session(session)
  if not session or not is_valid_win(session.win) then
    return
  end
  if vim.api.nvim_get_current_win() ~= session.win then
    focus_session(session.id, false)
  end
  if direction == "up" or vim.fn.line("w$") < vim.fn.line("$") then
    session.wheel_restore = nil
    if session.wheel_scrolloff == nil then
      session.wheel_scrolloff = vim.api.nvim_win_get_option(session.win, "scrolloff")
    end
    vim.api.nvim_win_set_option(session.win, "scrolloff", 0)
    local count = tonumber(vim.o.mousescroll:match("ver:(%d+)")) or 3
    if count > 0 then
      vim.cmd("normal! " .. count .. (direction == "up" and "\025" or "\005"))
    end
    local view = vim.fn.winsaveview()
    local line_count = vim.api.nvim_buf_line_count(session.buf)
    local height = vim.api.nvim_win_get_height(session.win)
    local last_top = math.max(1, line_count - height + 1)
    local first_top = vim.fn.nextnonblank(1)
    first_top = first_top == 0 and last_top or math.min(first_top, last_top)
    if view.topline < first_top then
      view.topline = first_top
      view.lnum = math.max(first_top, view.lnum)
      vim.fn.winrestview(view)
    elseif view.topline > last_top then
      view.topline = last_top
      view.lnum = math.min(line_count, last_top + height - 1)
      vim.fn.winrestview(view)
    end
    remember_view_if_browsing(session)
  end
  if direction == "down" and vim.fn.line("w$") >= vim.fn.line("$") and session.job then
    vim.schedule(function()
      if is_valid_win(session.win) and vim.api.nvim_get_current_win() == session.win
        and vim.api.nvim_get_mode().mode:match("^n")
        and vim.fn.line("w$") >= vim.fn.line("$") then
        vim.cmd("startinsert")
      end
    end)
  end
end

local function mouse_normal_prefix()
  local mode = vim.api.nvim_get_mode().mode
  if mode == "t" or mode:match("^i") then
    return "<C-\\><C-n>"
  end
  if mode == "v" or mode == "V" or mode == "\022" then
    return "<Esc>"
  end
  return ""
end

local function mouse_press()
  local target = mouse_session()
  if target then
    target.mouse_view = vim.api.nvim_win_call(target.win, vim.fn.winsaveview)
    return mouse_normal_prefix() .. "<Plug>(PiAgentMousePress)<LeftMouse>"
  end
end

local function begin_mouse_selection()
  local target = mouse_session()
  if not target then return end
  if target.wheel_scrolloff ~= nil then
    target.mouse_scrolloff = target.wheel_scrolloff
    target.wheel_scrolloff = nil
  elseif target.mouse_scrolloff == nil then
    target.mouse_scrolloff = vim.api.nvim_win_get_option(target.win, "scrolloff")
  end
  -- Terminal-mode exit restores scrolloff, so suspend it after leaving Terminal mode.
  vim.api.nvim_win_set_option(target.win, "scrolloff", 0)
  if target.mouse_view then
    vim.api.nvim_win_call(target.win, function() vim.fn.winrestview(target.mouse_view) end)
    target.mouse_view = nil
  end
end

local function route_mouse_key(mode, key, name, route)
  local previous = key
  for _, mapping in ipairs(vim.api.nvim_get_keymap(mode)) do
    if mapping.lhs == key then
      previous = "<Plug>(PiAgentPrevious" .. mode .. name .. ")"
      vim.api.nvim_set_keymap(mode, previous, mapping.rhs or "", {
        callback = mapping.callback,
        expr = mapping.expr == 1,
        noremap = mapping.noremap == 1,
        nowait = mapping.nowait == 1,
        script = mapping.script == 1,
        silent = mapping.silent == 1,
      })
      break
    end
  end
  vim.keymap.set(mode, key, function() return route() or previous end, { expr = true, silent = true })
end

local function setup_mouse_routes()
  if state.mouse_routes_installed then return end
  state.mouse_routes_installed = true
  vim.keymap.set("n", "<Plug>(PiAgentMousePress)", begin_mouse_selection)
  for _, mode in ipairs({ "n", "i", "x" }) do
    route_mouse_key(mode, "<LeftMouse>", "Click", mouse_press)
    for _, direction in ipairs({ "Up", "Down" }) do
      local plug = "<Plug>(PiAgentScroll" .. direction .. ")"
      vim.keymap.set("n", plug, function() scroll_session(nil, direction:lower()) end)
      route_mouse_key(mode, "<ScrollWheel" .. direction .. ">", "Scroll" .. direction, function()
        if mouse_session() then return mouse_normal_prefix() .. plug end
      end)
    end
  end
end

local function setup_session_mouse(session)
  local opts = { buffer = session.buf, nowait = true }

  for _, direction in ipairs({ "Up", "Down" }) do
    local wheel = "<ScrollWheel" .. direction .. ">"
    local plug = "<Plug>(PiAgentScroll" .. direction .. ")"
    local scroll = function() scroll_session(session, direction:lower()) end
    vim.keymap.set("n", wheel, function()
      return mouse_session(session) and plug or wheel
    end, vim.tbl_extend("force", opts, { expr = true }))
    vim.keymap.set("n", plug, scroll, opts)
    vim.keymap.set("t", wheel, function()
      local target = mouse_session(session)
      if not target then
        return wheel
      end
      if direction == "Down" and target == session and vim.fn.line("w$") >= vim.fn.line("$") then
        return ""
      end
      return "<C-\\><C-n>" .. plug
    end, vim.tbl_extend("force", opts, { expr = true, desc = "Pi: browse scrollback" }))
  end

  -- Stay in Normal mode until release so a press can become a native drag selection.
  vim.keymap.set({ "n", "t", "x" }, "<LeftMouse>", function()
    return mouse_press() or "<LeftMouse>"
  end, vim.tbl_extend("force", opts, { expr = true, desc = "Pi: click or select text" }))
  vim.keymap.set({ "n", "x" }, "<Plug>(PiAgentMousePress)", begin_mouse_selection, opts)
  vim.keymap.set({ "n", "x" }, "<LeftRelease>", "<LeftRelease><Plug>(PiAgentMouseRelease)", opts)
  vim.keymap.set({ "n", "x" }, "<Plug>(PiAgentMouseRelease)", function()
    if session.mouse_scrolloff ~= nil and is_valid_win(session.win) then
      vim.api.nvim_win_set_option(session.win, "scrolloff", session.mouse_scrolloff)
      session.mouse_scrolloff = nil
    end
    if vim.api.nvim_get_mode().mode:match("^n") and vim.fn.getmousepos().winid == session.win and session.job then
      vim.cmd("startinsert")
    end
  end, vim.tbl_extend("force", opts, { desc = "Pi: activate input after click" }))
end

local function setup_session_keymaps(session)
  local opts = { buffer = session.buf, nowait = true }
  setup_session_mouse(session)

  -- Forward control keys Pi relies on (e.g. <C-o> toggles detailed tool
  -- output) so a global tmap can't swallow them in the agent buffer.
  for _, key in ipairs({ "<C-o>" }) do
    vim.keymap.set("t", key, key, opts)
  end

  -- Terminal lines are padded with trailing spaces to the window width, so
  -- linewise visual would highlight all that padding. Remap V to select from
  -- column 0 to the last non-blank in line-wise mode (so extending with k/j
  -- keeps whole-line selection), and remap $ in visual mode to g_ so extending
  -- a selection also stops at text.
  vim.keymap.set("n", "V", "0Vg_", opts)
  vim.keymap.set("x", "$", "g_", opts)

  vim.keymap.set({ "n", "t" }, "<C-s>", function()
    M.split()
  end, vim.tbl_extend("force", opts, { desc = "Pi: split pane" }))

  vim.keymap.set({ "n", "t" }, "<C-x>", function()
    M.close_pane()
  end, vim.tbl_extend("force", opts, { desc = "Pi: close pane" }))

  for _, direction in ipairs({ "h", "j", "k", "l" }) do
    vim.keymap.set({ "n", "t" }, "<C-w>" .. direction, function()
      navigate_pane(direction)
    end, vim.tbl_extend("force", opts, { desc = "Pi: move pane " .. direction }))
  end

  vim.keymap.set({ "n", "t" }, "<C-w><C-w>", function()
    navigate_pane("w")
  end, vim.tbl_extend("force", opts, { desc = "Pi: cycle panes" }))

  -- Map configurable key(s) to <Esc> so it aborts the current Pi run (Pi's
  -- normal cancel key) without colliding with <Esc> usage elsewhere in Neovim.
  local abort_keymaps = M.config.abort_keymap
  if type(abort_keymaps) == "string" then
    abort_keymaps = { abort_keymaps }
  elseif type(abort_keymaps) ~= "table" then
    abort_keymaps = {}
  end

  for _, km in ipairs(abort_keymaps) do
    if km and km ~= "" then
      vim.keymap.set("t", km, function()
        if session.job then
          vim.api.nvim_chan_send(session.job, "\27")
        end
      end, vim.tbl_extend("force", opts, { desc = "Pi: abort current run" }))
    end
  end

  -- Map configurable key(s) to reset the current Pi session.
  -- On a fresh session (splash screen with no history): reloads to reset the input.
  -- With conversation history: confirms before resetting with /new, which also
  -- creates a fresh runtime and reloads extensions.
  local new_session_keymaps = M.config.new_session_keymap
  if type(new_session_keymaps) == "string" then
    new_session_keymaps = { new_session_keymaps }
  elseif type(new_session_keymaps) ~= "table" then
    new_session_keymaps = {}
  end

  for _, km in ipairs(new_session_keymaps) do
    if km and km ~= "" then
      vim.keymap.set("t", km, function()
      if not session.job then
        return
      end
      -- Decide whether this session has real conversation history (needs /new to
      -- clear it) or is just the fresh splash screen (where /new is wasteful — its
      -- extra session_start races the splash's screen-clear + redraw, causing the
      -- flicker / black screen).
      --
      -- Logo rows contain only whitespace and ≥12 full-block glyphs (█).
      -- Footer context and quota bars can exceed that count together, but also
      -- contain labels and brackets. Only inspect the live terminal screen:
      -- the initial splash remains in scrollback after a conversation starts and
      -- would otherwise make every later reset look like a fresh session.
      local is_splash = false
      local has_content = false
      local line_count = vim.api.nvim_buf_line_count(session.buf)
      local screen_height = is_valid_win(session.win) and vim.api.nvim_win_get_height(session.win) or vim.o.lines
      local first_screen_line = math.max(0, line_count - screen_height)
      local lines = vim.api.nvim_buf_get_lines(session.buf, first_screen_line, -1, false)
      for _, line in ipairs(lines) do
        local without_blocks, block_count = line:gsub("█", "")
        if block_count >= 12 and without_blocks:match("^%s*$") then
          is_splash = true
          break
        end
        if line:match("%S") and not line:match("^[%s│┃║─═]+$") then
          has_content = true
        end
      end
      local has_history = has_content and not is_splash
      -- Only ask for confirmation if there's actual conversation history to lose
      if has_history and vim.fn.confirm("Reset this Pi session?", "&Yes\n&No", 1) ~= 1 then
        return
      end
      if has_history then
        -- /new creates a fresh runtime and reloads extensions itself. Sending
        -- /reload immediately afterwards races that asynchronous session swap.
        vim.api.nvim_chan_send(session.job, "/new\r")
      else
        -- On fresh splash screen: just reload to reset input, no /new needed.
        vim.api.nvim_chan_send(session.job, "/reload\r")
      end
    end, vim.tbl_extend("force", opts, { desc = "Pi: reset session" }))
    end
  end
end

local function setup_session_autocmds(session)
  local group = vim.api.nvim_create_augroup("PiAgentBuffer" .. session.id, { clear = true })
  session.augroup = group

  vim.api.nvim_buf_attach(session.buf, false, {
    on_lines = function()
      session.output_pending = (session.output_pending or 0) + 1
      vim.schedule(function()
        if session.closing or not is_valid_buf(session.buf) or not is_valid_win(session.win) then
          session.output_pending = math.max(0, session.output_pending - 1)
          return
        end
        if session.view then
          restore_browsing_view(session)
        elseif vim.api.nvim_get_current_win() ~= session.win or in_terminal_mode() then
          follow_output(session)
        end
        session.output_pending = math.max(0, session.output_pending - 1)
      end)
    end,
    on_detach = function()
      session.view = nil
    end,
  })

  vim.api.nvim_create_autocmd({ "TermLeave", "CursorMoved" }, {
    group = group,
    buffer = session.buf,
    callback = function(event)
      if event.event == "TermLeave" and session.wheel_scrolloff ~= nil then
        local win, restore = session.win, {}
        session.wheel_restore = restore
        -- Older Neovim restores terminal options after TermLeave handlers finish.
        vim.schedule(function()
          if session.wheel_restore == restore and session.wheel_scrolloff ~= nil
            and session.win == win and is_valid_win(win) then
            vim.api.nvim_win_set_option(win, "scrolloff", session.wheel_scrolloff)
            session.wheel_scrolloff = nil
            session.wheel_restore = nil
          end
        end)
      end
      remember_view_if_browsing(session)
    end,
  })
  vim.api.nvim_create_autocmd("TermEnter", {
    group = group,
    buffer = session.buf,
    callback = function()
      -- Returning to the prompt means the user is ready to follow/type again.
      session.view = nil
      session.wheel_restore = nil
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function(event)
      if tonumber(event.match) == session.win and (session.output_pending or 0) == 0 then
        remember_view_if_browsing(session)
      end
    end,
  })

  -- Post-process yanks from the agent buffer so the register holds just the
  -- message text — no terminal padding, no box-drawing borders, no surrounding
  -- blank lines. The UI is never modified; only register contents change.
  local edge_pattern = [[\v^[ 	|│┃║╽╿▏▕╎╏┆┇┊┋>]+|[ 	|│┃║╽╿▏▕╎╏┆┇┊┋]+$]]
  local border_pattern = [[\v^[ 	|│┃║╽╿▏▕╎╏┆┇┊┋─━═┄┅┈┉┌┐└┘├┤┬┴┼╔╗╚╝╠╣╦╩╬>+=\-]*$]]
  vim.api.nvim_create_autocmd("TextYankPost", {
    group = group,
    buffer = session.buf,
    callback = function()
      local event = vim.v.event
      if event.operator ~= "y" then
        return
      end
      local lines = vim.deepcopy(event.regcontents or {})
      if #lines == 0 then
        return
      end

      local cleaned = {}
      for _, line in ipairs(lines) do
        local stripped = vim.fn.substitute(line, edge_pattern, "", "g")
        if vim.fn.match(stripped, border_pattern) < 0 then
          table.insert(cleaned, stripped)
        end
      end

      while #cleaned > 0 and cleaned[1] == "" do
        table.remove(cleaned, 1)
      end
      while #cleaned > 0 and cleaned[#cleaned] == "" do
        table.remove(cleaned)
      end

      local regname = event.regname
      if regname == nil or regname == "" then
        regname = '"'
      end
      vim.fn.setreg(regname, cleaned, event.regtype)
      if regname == '"' then
        vim.fn.setreg("0", cleaned, event.regtype)
      end
    end,
  })
end

--- Refresh the pane's title, preferring Pi's OSC terminal title.
-- The OSC title tracks whichever session the pane is on now, so `/resume`,
-- `/new` and tree forks are picked up; polling the session file alone cannot,
-- because Pi switches files on those commands and the pane's original file goes
-- quiet. Only fall back to the session file when Pi never claimed the title.
-- @param session The session object
-- @return boolean True when the visible title changed.
local function refresh_conversation_title(session)
  local name, has_title, title_cwd = session_name_from_term_title(session.buf, session.cwd)
  local old_cwd = session.cwd
  discover_session_cwd(session, title_cwd)
  local cwd_changed = old_cwd ~= session.cwd

  if has_title then
    if name ~= session.conversation_name then
      session.conversation_name = name
      rename_session_buffer(session)
      cwd_changed = true
    end
  else
    if update_conversation_name(session, session.launch_cwd or session.cwd) then
      cwd_changed = true
    end
  end

  if cwd_changed and state.current_id == session.id then
    follow_session_cwd(session)
  end
  return cwd_changed
end

--- Poll Pi for conversation-name changes and refresh titles.
-- Pi generates the initial name asynchronously, `/name` can change it later, and
-- `/resume` swaps the underlying session file — none of which raise a Neovim
-- layout event. Keep polling until the pane is closed.
-- @param session The session object
local function aggregate_status()
  local counts, total = {}, 0
  for _, session in pairs(state.sessions) do
    counts[session.status] = (counts[session.status] or 0) + 1
    total = total + 1
  end
  local priority, labels = nil, {}
  for _, status in ipairs({ "need_input", "error", "finished", "working", "starting", "idle" }) do
    local count = counts[status]
    if count then
      priority = priority or status
      if total == 1 then
        return status, ITERM_STATUSES[status].text
      end
      if status ~= "idle" or count == total then
        local label = status == "need_input" and "needs input" or ITERM_STATUSES[status].text:lower()
        if status == "error" and count > 1 then
          label = "errors"
        end
        table.insert(labels, string.format("%d %s", count, label))
      end
    end
  end
  return priority, total > 0 and table.concat(labels, " · ") or nil
end

local function publish_iterm_status()
  if vim.env.TERM_PROGRAM ~= "iTerm.app" or not vim.env.ITERM_SESSION_ID
    or vim.env.ITERM_SESSION_ID == "" or (vim.env.TMUX and vim.env.TMUX ~= "")
    or #vim.api.nvim_list_uis() == 0 then
    return
  end
  local status, text = aggregate_status()
  local now = os.time()
  local changed = status ~= state.iterm_status or text ~= state.iterm_text
  local refresh_marker = status and (
    not state.iterm_marker_at or now - state.iterm_marker_at >= ITERM_MARKER_INTERVAL
  )
  if not changed and not refresh_marker then
    return
  end
  local value = ITERM_STATUSES[status]
  local payload = changed and (value and string.format(
    "status=%s;indicator=%s;status-color=%s", text, value.color, value.color
  ) or "status=;indicator=;status-color=") or nil
  local marker_value = status and string.format("%s:%d", status, now + ITERM_MARKER_LIFETIME) or ""
  local encoded_marker = status and vim.fn.system({ "base64" }, marker_value):gsub("%s+", "") or ""
  local marker = "\27]1337;SetUserVar=" .. ITERM_MARKER .. "=" .. encoded_marker .. "\7"
  local icon = ""
  if status and not state.iterm_status then
    local encoded = vim.fn.system({ "base64" }, vim.json.encode(ICON_PATH)):gsub("%s+", "")
    if vim.v.shell_error == 0 then
      icon = "\27]1337;SetProfileProperty=Icon=Mg==;Custom Icon Path=" .. encoded .. "\7"
    end
  elseif not status then
    icon = "\27]1337;SetProfileProperty=Icon=MQ==\7"
  end
  -- iTerm2 may pause profile changes for approval; publish status first.
  local sequence = (payload and "\27]21337;" .. payload .. "\7" or "") .. marker .. icon
  local ok = io.stdout:write(sequence)
  if ok then
    ok = io.stdout:flush()
  end
  if ok then
    state.iterm_status = status
    state.iterm_text = text
    state.iterm_marker_at = status and now or nil
  end
end

local function session_is_focused(session)
  return state.tab_active and state.visible and not state.suppress_focus_events
    and is_valid_win(session.win) and vim.api.nvim_get_current_win() == session.win
    and vim.api.nvim_win_get_buf(session.win) == session.buf
end

refresh_session_status = function(session)
  if not session.job then
    return
  end
  local file = io.open(session.status_path, "r")
  if not file then
    return
  end
  local raw = file:read("*a")
  file:close()
  local status, completion
  if raw then
    status, completion = raw:match("^([a-z_]+):?(%d*)%s*$")
  end
  if status == "finished" then
    if completion == "" or (completion == session.last_completion
      and session.status ~= "working" and session.status ~= "finished") then
      return
    end
    session.last_completion = completion
    status = session_is_focused(session) and "idle" or "finished"
  end
  if ITERM_STATUSES[status] and session.status ~= status then
    session.status = status
    if state.visible then
      update_active_marker()
    end
    publish_iterm_status()
  end
end

local function start_name_poll(session)
  if session.name_timer then
    pcall(vim.fn.timer_stop, session.name_timer)
  end

  local function poll()
    if state.sessions[session.id] ~= session or session.closing then
      if session.name_timer then
        pcall(vim.fn.timer_stop, session.name_timer)
        session.name_timer = nil
      end
      return
    end

    if refresh_conversation_title(session) and state.visible then
      update_active_marker()
    end
    refresh_session_status(session)
    publish_iterm_status()
  end

  -- 500ms keeps the border title in step with `/name` and `/resume` without
  -- being noticeable; the OSC check is a buffer lookup, no file I/O.
  session.name_timer = vim.fn.timer_start(500, poll, { ["repeat"] = -1 })
end

local function create_session()
  local id = state.next_id
  state.next_id = state.next_id + 1
  local session_id = new_session_id(id)
  local status_path = vim.fn.tempname()
  local cwd = state.base_cwd or resolve_cwd()

  -- Create marker before launching pi for session claiming
  local marker_path, marker_time = create_marker(cwd, session_id)

  local session = {
    id = id,
    buf = vim.api.nvim_create_buf(false, true),
    win = nil,
    job = nil,
    view = nil,
    closing = false,
    conversation_name = nil,
    cwd = cwd,
    launch_cwd = cwd,
    session_id = session_id,
    status_path = status_path,
    status = "idle",
    last_completion = nil,
    session_file = nil,
    session_mtime = nil,
    session_size = nil,
    name_timer = nil,
    augroup = nil,
    marker_path = marker_path,
    -- Only consider Pi session files touched at or after this; avoids picking up
    -- a stale name from an earlier session in the same cwd.
    started_at = marker_time or os.time(),
  }
  state.sessions[id] = session
  vim.api.nvim_buf_set_var(session.buf, "pi_agent_session", true)

  rename_session_buffer(session)
  vim.bo[session.buf].bufhidden = "hide"

  setup_session_keymaps(session)
  setup_session_autocmds(session)

  -- Build the command with a per-pane session ID so title polling reads the
  -- exact JSONL file for this pane instead of whichever session was newest.
  -- Pi's fullscreen viewport redraws in place, leaving Neovim no terminal
  -- scrollback for normal-mode browsing inside the pane.
  local cmd = M.config.command .. " --tui-mode regular --session-id " .. session_id
    .. " --extension " .. vim.fn.shellescape(STATUS_EXTENSION)
  vim.api.nvim_buf_call(session.buf, function()
    session.job = vim.fn.termopen(cmd, {
      cwd = cwd,
      env = terminal_env(status_path),
      on_exit = function(_, exit_code)
        vim.schedule(function()
          if session.closing or state.sessions[id] ~= session then
            return
          end
          session.job = nil
          if exit_code == 0 then
            remove_session(id, false)
            return
          end

          session.status = "error"
          pcall(vim.fn.delete, session.status_path)
          publish_iterm_status()
          if session.name_timer then
            pcall(vim.fn.timer_stop, session.name_timer)
            session.name_timer = nil
          end
          vim.notify(
            string.format(
              "Pi exited with code %s. Output is preserved; close with <C-x>, then reopen with :PiAgentOpen to restart.",
              tostring(exit_code)
            ),
            vim.log.levels.ERROR
          )
        end)
      end,
    })
  end)

  -- termopen replaces the buffer name with its term:// URI. Restore the
  -- plugin name afterwards so lifecycle helpers can identify this pane.
  rename_session_buffer(session)

  -- The name lands asynchronously and can later change via `/name`.
  start_name_poll(session)
  publish_iterm_status()

  return session
end

render_layout = function(focus_id)
  if not state.layout then
    state.visible = false
    return
  end

  state.visible = true
  local previous_suppress = state.suppress_focus_events
  state.suppress_focus_events = true
  local rects = layout_rects()

  each_session(function(session, id)
    local rect = rects[id]
    if not rect or not is_valid_buf(session.buf) then
      if is_valid_win(session.win) then
        pcall(vim.api.nvim_win_close, session.win, true)
      end
      session.win = nil
      return
    end

    -- Try to update the conversation name (from Pi's title, else its session file)
    refresh_conversation_title(session)

    local config = window_config(rect, id, false)
    if is_valid_win(session.win) then
      vim.api.nvim_win_set_config(session.win, config)
    else
      session.win = vim.api.nvim_open_win(session.buf, false, config)
    end
  end)

  state.suppress_focus_events = previous_suppress
  focus_session(focus_id or state.focused_id or state.current_id or first_leaf(state.layout), in_terminal_mode())
end

local function process_group(pid)
  if not pid or pid <= 0 then
    return nil
  end
  local output = vim.fn.system({ "ps", "-o", "pgid=", "-p", tostring(pid) })
  return tonumber(output:match("%d+"))
end

local function stop_session_job(session)
  local job = session.job
  if not job then
    return
  end

  local ok, pid = pcall(vim.fn.jobpid, job)
  if ok then
    local group = process_group(pid)
    local uv = vim.loop or vim.uv
    local own_group = process_group(uv.os_getpid())
    if group and group == pid and group ~= own_group then
      pcall(uv.kill, -group, 15)
    end
  end
  pcall(vim.fn.jobstop, job)
end

remove_session = function(id, stop_job)
  local session = state.sessions[id]
  if not session then
    return
  end

  local was_focused = state.focused_id == id or state.current_id == id
  session.closing = true
  if session.name_timer then
    pcall(vim.fn.timer_stop, session.name_timer)
    session.name_timer = nil
  end

  local previous_suppress = state.suppress_focus_events
  state.suppress_focus_events = true
  if is_valid_win(session.win) then
    pcall(vim.api.nvim_win_close, session.win, true)
  end
  if session.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
    session.augroup = nil
  end
  if stop_job and session.job then
    stop_session_job(session)
  end
  if is_valid_buf(session.buf) then
    pcall(vim.api.nvim_buf_delete, session.buf, { force = true })
  end
  state.suppress_focus_events = previous_suppress

  -- Delete marker for this session
  delete_marker(session.marker_path)
  pcall(vim.fn.delete, session.status_path)

  state.sessions[id] = nil
  publish_iterm_status()
  state.layout = collapse_leaf(state.layout, id)
  if was_focused or not valid_layout_session(state.current_id) then
    state.current_id = first_leaf(state.layout)
  end
  if state.focused_id == id then
    state.focused_id = state.current_id
  end

  if not next(state.sessions) or not state.layout then
    clear_lifecycle()
    return
  end

  if state.visible then
    render_layout(state.current_id)
  else
    local surviving = state.sessions[state.focused_id or state.current_id or first_leaf(state.layout)]
    if surviving then
      follow_session_cwd(surviving)
    end
  end
end

function M.is_open()
  if not state.visible then
    return false
  end
  for _, session in pairs(state.sessions) do
    if is_valid_win(session.win) then
      return true
    end
  end
  return false
end

function M.open()
  if not state.layout then
    begin_lifecycle()
    local session = create_session()
    state.layout = { id = session.id }
    state.current_id = session.id
    state.focused_id = session.id
  end

  render_layout(state.focused_id or state.current_id or first_leaf(state.layout))
  vim.cmd("startinsert")
end

function M.close()
  -- Remember the pane before closing any float. Window teardown emits WinEnter;
  -- those transient events must not replace the pane restored by the next open.
  local focused = current_session_id() or state.focused_id or state.current_id
  if focused and state.sessions[focused] then
    state.current_id = focused
    state.focused_id = focused
  end

  local previous_suppress = state.suppress_focus_events
  state.suppress_focus_events = true
  each_session(function(session)
    if is_valid_win(session.win) then
      pcall(vim.api.nvim_win_close, session.win, true)
    end
    session.win = nil
  end)
  state.suppress_focus_events = previous_suppress
  state.visible = false

  -- Float teardown suppresses transient WinEnter events. Once all floats are
  -- gone, explicitly sync the ordinary window Neovim revealed.
  follow_focused_session_cwd()
end

function M.toggle()
  if M.is_open() then
    M.close()
  else
    M.open()
  end
end

function M.split()
  local was_terminal = in_terminal_mode()
  if was_terminal then
    vim.cmd("stopinsert")
  end
  if not M.is_open() then
    M.open()
    return
  end

  local id = current_session_id()
  local rect = id and find_layout_rect(id)
  if not id or not rect or not state.sessions[id] then
    return
  end

  local split = contextual_split_direction(id, rect)
  local session = create_session()
  local replacement = {
    split = split,
    first = { id = id },
    second = { id = session.id },
  }

  if not replace_leaf(state.layout, id, replacement) then
    remove_session(session.id, true)
    return
  end
  state.current_id = session.id
  render_layout(session.id)
  vim.cmd("startinsert")
end

function M.close_pane()
  local was_terminal = in_terminal_mode()
  local id = current_session_id()
  if not id then
    return
  end

  local function close()
    if not state.sessions[id] then
      return
    end

    -- One-keystroke confirmation: <y> closes (default), anything else cancels.
    if vim.fn.confirm("Close this Pi pane?", "&Yes\n&No", 1) ~= 1 then
      if was_terminal and state.sessions[id] then
        focus_session(id, true)
      end
      return
    end

    remove_session(id, true)

    if state.layout then
      focus_session(state.current_id or first_leaf(state.layout), was_terminal)
    else
      state.visible = false
    end
  end

  if was_terminal then
    -- stopinsert takes effect after the mapping returns. A nested confirm loop
    -- can otherwise free a terminal still referenced by Neovim's input loop.
    vim.cmd("stopinsert")
    vim.schedule(close)
  else
    close()
  end
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", defaults, opts or {})
  setup_mouse_routes()

  -- Clean up old markers at startup
  cleanup_old_markers(300)

  setup_focus_highlights()

  vim.api.nvim_create_user_command("PiAgent", M.toggle, {})
  vim.api.nvim_create_user_command("PiAgentOpen", M.open, {})
  vim.api.nvim_create_user_command("PiAgentClose", M.close, {})

  local group = vim.api.nvim_create_augroup("PiAgent", { clear = true })

  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = setup_focus_highlights,
  })

  vim.api.nvim_create_autocmd("FocusLost", {
    group = group,
    callback = function()
      each_session(refresh_session_status)
      state.tab_active = false
    end,
  })

  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      state.tab_active = true
      each_session(refresh_session_status)
      publish_iterm_status()
    end,
  })

  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if state.visible then
        render_layout(state.current_id or first_leaf(state.layout))
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    group = group,
    callback = function()
      if state.suppress_focus_events then
        return
      end
      if state.visible then
        local id = current_session_id()
        local session = id and state.sessions[id]
        if session and is_valid_win(session.win) and vim.api.nvim_get_current_win() == session.win then
          state.current_id = id
          state.focused_id = id
          refresh_session_status(session)
          update_active_marker()
        end
      end
      follow_focused_session_cwd()
    end,
  })

  vim.api.nvim_create_autocmd("DirChanged", {
    group = group,
    callback = function()
      if not state.syncing_cwd and not state.suppress_focus_events then
        follow_focused_session_cwd()
      end
    end,
  })

  -- Let `:wqa` / `:qa` exit cleanly even when agent buffers are still alive —
  -- otherwise Neovim raises E947 for running terminal jobs.
  vim.api.nvim_create_autocmd("ExitPre", {
    group = group,
    callback = function()
      state.suppress_focus_events = true
      each_session(function(session)
        session.closing = true
        if session.name_timer then
          pcall(vim.fn.timer_stop, session.name_timer)
          session.name_timer = nil
        end
        if session.job then
          stop_session_job(session)
          session.job = nil
        end
        if session.augroup then
          pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
          session.augroup = nil
        end
        if is_valid_buf(session.buf) then
          pcall(vim.api.nvim_buf_delete, session.buf, { force = true })
        end
        -- Delete marker for this session
        delete_marker(session.marker_path)
        pcall(vim.fn.delete, session.status_path)
      end)
      state.sessions = {}
      publish_iterm_status()
      clear_lifecycle()
      state.suppress_focus_events = false
    end,
  })

  -- Support single keymap or table of keymaps
  local keymaps = M.config.keymap
  if type(keymaps) == "string" then
    keymaps = { keymaps }
  elseif type(keymaps) ~= "table" then
    keymaps = {}
  end

  for _, km in ipairs(keymaps) do
    if km and km ~= "" then
      vim.keymap.set("n", km, M.toggle, { desc = "Toggle Pi agent" })
      vim.keymap.set("t", km, function()
        vim.cmd("stopinsert")
        M.toggle()
      end, { desc = "Toggle Pi agent" })
    end
  end
end

return M
