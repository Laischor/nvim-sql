-- Aligned result grid; editable (parameterized UPDATE … WHERE <pk>) for single-table SELECTs with the pk present.
local rpc = require("sqledit.rpc")
local scratch = require("sqledit.scratch")
local to_text = require("sqledit.transfer").to_text
local shows = scratch.shows

local M = {}

local state = {
  buf = nil, -- data rows
  win = nil,
  header_buf = nil, -- sticky column names, 1-line window above the data
  header_win = nil,
  status_text = nil, -- shown in the data window's winbar
  result = nil,
  meta = nil, -- {conn, adapter, prod, sql, source = {schema, table_}|nil, summary|nil, rerun}
  ranges = nil, -- per data row: per column {byte_start, byte_stop}
  table_columns = nil, -- columns meta of meta.source, once fetched
}

local MAX_CELL_WIDTH = 60

-- Cell block from visual `y`; survives re-renders and connection switches.
local cell_clip = nil -- {columns = {names}, rows = {{v, ...}}, from = "label"}

local function notify_err(msg)
  vim.notify("sqledit: " .. msg, vim.log.levels.ERROR)
end

local function cell_text(v)
  if v == nil or v == vim.NIL then
    return "NULL"
  end
  local s = to_text(v):gsub("[\n\r\t]", { ["\n"] = "␤", ["\r"] = "", ["\t"] = " " })
  return s
end

local function truncate(s, width)
  if vim.fn.strdisplaywidth(s) <= width then
    return s
  end
  local out = ""
  for _, ch in vim.iter(vim.fn.split(s, "\\zs")):enumerate() do
    if vim.fn.strdisplaywidth(out .. ch) > width - 1 then
      break
    end
    out = out .. ch
  end
  return out .. "…"
end

local function pad(s, width, right_align)
  local gap = width - vim.fn.strdisplaywidth(s)
  if gap <= 0 then
    return s
  end
  local fill = string.rep(" ", gap)
  if right_align then
    return fill .. s
  end
  return s .. fill
end

local function quote_ident(name)
  return '"' .. name:gsub('"', '""') .. '"'
end

local function ensure_buffers()
  if scratch.usable(state.buf) and scratch.usable(state.header_buf) then
    return
  end
  state.buf = scratch.ensure(state.buf, "sqledit://results", "sqledit_grid")
  state.header_buf = scratch.ensure(state.header_buf, "sqledit://header")

  for _, buf in ipairs({ state.buf, state.header_buf }) do
    vim.keymap.set("n", "q", function()
      M.close()
    end, { buffer = buf, nowait = true, desc = "sqledit: close grid" })
  end
  vim.keymap.set("n", "c", function()
    M.edit_cell()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: edit cell" })
  vim.keymap.set("x", "c", function()
    M.edit_cells()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: edit column for selected rows" })
  vim.keymap.set("n", "r", function()
    if state.meta and state.meta.rerun then
      state.meta.rerun()
    end
  end, { buffer = state.buf, desc = "sqledit: re-run query" })
  vim.keymap.set("n", "gd", function()
    M.fk_jump()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: follow foreign key" })
  vim.keymap.set("n", "w", function()
    M.next_column()
  end, { buffer = state.buf, desc = "sqledit: next column" })
  vim.keymap.set("n", "b", function()
    M.prev_column()
  end, { buffer = state.buf, desc = "sqledit: previous column" })
  vim.keymap.set("n", "gc", function()
    M.pick_column()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: jump to column" })
  vim.keymap.set("n", "F", function()
    require("sqledit").refilter()
  end, { buffer = state.buf, desc = "sqledit: edit filter clauses" })
  for key, fmt in pairs({ yc = "csv", yj = "json", yi = "insert" }) do
    vim.keymap.set({ "n", "x" }, key, function()
      M.yank(fmt)
    end, { buffer = state.buf, nowait = true, desc = "sqledit: yank rows as " .. fmt })
  end
  vim.keymap.set("n", "p", function()
    M.paste()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: insert rows from register" })
  vim.keymap.set("x", "y", function()
    M.yank_cells()
  end, { buffer = state.buf, desc = "sqledit: yank cell block" })
  vim.keymap.set("n", "gy", function()
    M.yank_cell()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: yank full cell content" })
  vim.keymap.set("x", "p", function()
    M.paste_cells()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: paste cell block as UPDATEs" })
  vim.keymap.set("n", "o", function()
    M.insert_row()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: insert new row (form)" })
  vim.keymap.set("n", "dd", function()
    M.delete_rows()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: delete row" })
  vim.keymap.set("x", "d", function()
    M.delete_rows()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: delete selected rows" })
  vim.keymap.set("n", "x", function()
    M.null_cells()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: set cell to NULL" })
  vim.keymap.set("x", "x", function()
    M.null_cells()
  end, { buffer = state.buf, nowait = true, desc = "sqledit: set selected cells to NULL" })
  local group = vim.api.nvim_create_augroup("sqledit_grid_cursor", { clear = true })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    buffer = state.buf,
    callback = function()
      M.update_winbar()
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "SqleditTx",
    callback = function()
      M.update_winbar()
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = state.buf,
    callback = vim.schedule_wrap(function()
      M.reattach()
    end),
  })
end

local function pair_intact()
  return shows(state.win, state.buf) and shows(state.header_win, state.header_buf)
end

---Mirror the data window's horizontal scroll into the header window.
local function sync_header_scroll()
  if not pair_intact() then
    return
  end
  local leftcol = vim.api.nvim_win_call(state.win, function()
    return vim.fn.winsaveview().leftcol
  end)
  vim.api.nvim_win_call(state.header_win, function()
    if vim.fn.winsaveview().leftcol ~= leftcol then
      vim.fn.winrestview({ topline = 1, lnum = 1, leftcol = leftcol })
    end
  end)
end

function M.close()
  pcall(vim.api.nvim_del_augroup_by_name, "sqledit_grid_win")
  -- header first; E444 on the last window becomes "show an empty buffer"
  for _, pair in ipairs({ { state.header_win, state.header_buf }, { state.win, state.buf } }) do
    local win, buf = pair[1], pair[2]
    if shows(win, buf) and not pcall(vim.api.nvim_win_close, win, false) then
      vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(true, false))
      vim.wo[win].winfixheight = false -- survives the buffer switch
    end
  end
  state.win, state.header_win = nil, nil
end

local function ensure_windows()
  ensure_buffers()
  if pair_intact() then
    return
  end
  M.close() -- drop a half-broken pair before rebuilding

  local prev = vim.api.nvim_get_current_win()
  local shown = vim.fn.bufwinid(state.buf)
  if shown ~= -1 then
    vim.api.nvim_set_current_win(shown)
  else
    vim.cmd("botright split")
  end
  state.win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(state.win, state.buf)
  vim.cmd("aboveleft 1split")
  state.header_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(state.header_win, state.header_buf)

  -- [0] = :setlocal; plain vim.wo[win] leaks into every buffer/split opened from here
  for _, win in ipairs({ state.win, state.header_win }) do
    vim.wo[win][0].wrap = false
    vim.wo[win][0].number = false
    vim.wo[win][0].relativenumber = false
    vim.wo[win][0].signcolumn = "no"
  end
  vim.wo[state.win][0].cursorline = true
  vim.wo[state.header_win][0].winfixheight = true
  vim.wo[state.header_win][0].winbar = ""

  local group = vim.api.nvim_create_augroup("sqledit_grid_win", { clear = true })
  -- no window pattern: it would only match the first window scrolled in a batch (e.g. after a resize)
  vim.api.nvim_create_autocmd("WinScrolled", { group = group, callback = sync_header_scroll })
  -- one window of the pair closes or gets another buffer -> take the other with it
  vim.api.nvim_create_autocmd({ "WinClosed", "BufEnter" }, {
    group = group,
    callback = vim.schedule_wrap(function()
      if not pair_intact() then
        M.close()
      end
    end),
  })
  -- header is display-only: window movement passes through it
  vim.api.nvim_create_autocmd("WinEnter", {
    group = group,
    buffer = state.header_buf,
    callback = function()
      if vim.api.nvim_get_current_win() ~= state.header_win or not shows(state.win, state.buf) then
        return
      end
      local from = vim.fn.win_getid(vim.fn.winnr("#"))
      if from == state.win then
        vim.cmd("wincmd k")
        if vim.api.nvim_get_current_win() == state.header_win then
          vim.api.nvim_set_current_win(state.win) -- nothing above
        end
      else
        vim.api.nvim_set_current_win(state.win)
      end
    end,
  })
  vim.api.nvim_set_current_win(prev)
end

local NON_FINITE = { NaN = true, Infinity = true, ["-Infinity"] = true }

---@return boolean number, or one sent as text (integer beyond a float64, NaN, ±Infinity)
local function is_numeric(v, col_type)
  if type(v) ~= "string" then
    return type(v) == "number"
  end
  local t = col_type or ""
  if t:match("int") then
    return v:match("^%-?%d+$") ~= nil
  end
  return NON_FINITE[v] ~= nil and (t:match("float") or t:match("real")) ~= nil
end

local function redraw()
  local result, meta = state.result, state.meta
  local cols = result.columns or {}
  local rows = result.rows or {}

  local widths, numeric = {}, {}
  for i, col in ipairs(cols) do
    widths[i] = vim.fn.strdisplaywidth(cell_text(col.name))
    numeric[i] = true
  end
  local cells = {}
  for r, row in ipairs(rows) do
    cells[r] = {}
    for i = 1, #cols do
      local v = row[i]
      if v ~= nil and v ~= vim.NIL and not is_numeric(v, cols[i].type) then
        numeric[i] = false
      end
      local s = truncate(cell_text(v), MAX_CELL_WIDTH)
      cells[r][i] = s
      local w = vim.fn.strdisplaywidth(s)
      if w > widths[i] then
        widths[i] = w
      end
    end
  end

  local header = {}
  for i, col in ipairs(cols) do
    header[i] = pad(cell_text(col.name), widths[i], false)
  end
  state.status_text = ("%s%s  •  %d row(s)%s  •  %dms%s%s"):format(
    meta.conn,
    meta.prod and "  [PROD]" or "",
    result.row_count or #rows,
    result.more and " (truncated, raise max_rows)" or "",
    result.duration_ms or 0,
    meta.summary and ("  •  " .. meta.summary) or "",
    meta.source and "  •  c:edit gd:fk r:rerun" or ""
  )

  local lines = {}
  state.ranges = {}
  for r = 1, #rows do
    local line, ranges = "", {}
    for i = 1, #cols do
      if i > 1 then
        line = line .. " │ "
      end
      local start = #line + 1
      line = line .. pad(cells[r][i], widths[i], numeric[i])
      ranges[i] = { start, #line }
    end
    state.ranges[r] = ranges
    table.insert(lines, line)
  end

  ensure_windows()
  vim.bo[state.header_buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.header_buf, 0, -1, false, { table.concat(header, " │ ") })
  vim.bo[state.header_buf].modifiable = false
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false

  local ns = vim.api.nvim_create_namespace("sqledit_grid")
  vim.api.nvim_buf_clear_namespace(state.header_buf, ns, 0, -1)
  vim.hl.range(state.header_buf, ns, "Title", { 0, 0 }, { 0, -1 })

  local height = math.min(#lines + 1, math.max(10, math.floor(vim.o.lines * 0.4)))
  vim.api.nvim_win_set_height(state.win, height)
  vim.api.nvim_win_set_height(state.header_win, 1)
  sync_header_scroll()
  M.update_winbar()
end

local function redraw_at(cursor)
  redraw()
  local last = vim.api.nvim_buf_line_count(state.buf)
  vim.api.nvim_win_set_cursor(state.win, { math.min(cursor[1], last), cursor[2] })
end

---Show local changes to `result`, unless the grid was closed or shows another one by now.
local function refresh(result)
  if state.result == result and pair_intact() then
    redraw_at(vim.api.nvim_win_get_cursor(state.win))
  end
end

---Rebuild the pair when the grid buffer comes back into a window (`<C-^>`, `:b`).
function M.reattach()
  local win = vim.fn.bufwinid(state.buf)
  if state.result and win ~= -1 and not pair_intact() then
    redraw_at(vim.api.nvim_win_get_cursor(win))
  end
end

---@param meta {conn: string, adapter: string, prod: boolean, sql: string, source: table|nil, summary: string|nil, rerun: function|nil}
function M.render(result, meta)
  state.result = result
  state.meta = meta
  state.table_columns = nil
  if pair_intact() and vim.api.nvim_win_get_tabpage(state.win) ~= vim.api.nvim_get_current_tabpage() then
    M.close() -- the grid follows into the tab the query runs in
  end
  redraw()
  if #(result.rows or {}) > 0 then
    vim.api.nvim_win_set_cursor(state.win, { 1, 0 })
  end
end

---@return integer|nil column index for a 1-based byte position (nil without rows).
local function column_at(byte_col)
  local ranges = state.ranges and state.ranges[1]
  if not ranges then
    return nil
  end
  for i, range in ipairs(ranges) do
    if byte_col <= range[2] or i == #ranges then
      return i
    end
  end
end

local function goto_column(i)
  local ranges = state.ranges and state.ranges[1]
  if not ranges or not ranges[i] then
    return
  end
  local pos = vim.api.nvim_win_get_cursor(state.win)
  vim.api.nvim_win_set_cursor(state.win, { pos[1], ranges[i][1] - 1 })
  M.update_winbar()
end

---Current column index under the cursor (also for the header lines).
function M.current_column()
  if not shows(state.win, state.buf) then
    return nil
  end
  return column_at(vim.api.nvim_win_get_cursor(state.win)[2] + 1)
end

function M.next_column()
  local i = M.current_column()
  if i then
    goto_column(math.min(i + 1, #state.result.columns))
  end
end

function M.prev_column()
  local i = M.current_column()
  if i then
    goto_column(math.max(i - 1, 1))
  end
end

---Fuzzy-pick a column and jump to it — for wide tables.
function M.pick_column()
  if not state.result then
    return
  end
  local cols = state.result.columns
  vim.ui.select(cols, {
    prompt = "Column",
    format_item = function(c)
      return cell_text(c.name) .. "  (" .. (c.type or "") .. ")"
    end,
  }, function(_, idx)
    if idx then
      goto_column(idx)
    end
  end)
end

---Winbar: status line plus current column n/total, name, type.
function M.update_winbar()
  if not (shows(state.win, state.buf) and state.result) then
    return
  end
  local text = (rpc.tx[state.meta.conn] and "[TX]  •  " or "") .. (state.status_text or "")
  local i = M.current_column()
  if i then
    local col = state.result.columns[i]
    text = ("col %d/%d: %s (%s)  •  %s"):format(i, #state.result.columns, cell_text(col.name), col.type or "?", text)
  end
  vim.wo[state.win][0].winbar = text:gsub("%%", "%%%%")
end

---Cell under the cursor in the grid window, or nil.
local function cell_at_cursor()
  if not shows(state.win, state.buf) then
    return nil
  end
  local pos = vim.api.nvim_win_get_cursor(state.win)
  local row = pos[1]
  if row < 1 or row > #state.result.rows then
    return nil
  end
  local byte_col = pos[2] + 1
  for i, range in ipairs(state.ranges[row]) do
    if byte_col <= range[2] or i == #state.ranges[row] then
      return row, i
    end
  end
end

---@return boolean true (and complains) when another result replaced the one an action started on
local function superseded(meta)
  if state.meta == meta then
    return false
  end
  notify_err("the grid shows another result by now — nothing changed")
  return true
end

---@return boolean result column i is the table column of that name (no alias, no expression)
local function is_table_column(i)
  local src = state.meta.source
  return src.is_plain == nil or src.is_plain(i, #state.result.columns)
end

---@return boolean the grid still (or again, after a re-run) shows meta's query
local function same_query(meta)
  return state.meta.conn == meta.conn and state.meta.sql == meta.sql
end

---cb(columns, meta); `rowless` actions stay pinned to meta, row-bound ones stop once the grid moved on.
local function get_table_columns(cb, rowless, meta)
  meta = meta or state.meta
  if state.table_columns and state.meta == meta then
    cb(state.table_columns, meta)
    return
  end
  local src = meta.source
  if not src.schema then
    -- unqualified table in the query: resolve its schema first
    rpc.request("objects", { id = meta.conn }, function(err, res)
      if err then
        notify_err(err)
        return
      end
      if not rowless and superseded(meta) then
        return
      end
      -- the oid is exact; a name alone may exist in several schemas
      local lname = src.table_:lower()
      local matches = vim.tbl_filter(function(o)
        if src.oid then
          return o.oid == src.oid
        end
        return o.name:lower() == lname
      end, res.objects or {})
      if #matches == 0 then
        notify_err(("table %q not found in schema — not editable"):format(src.table_))
      elseif #matches > 1 then
        notify_err(("table %q exists in several schemas — write schema.%s in the query"):format(src.table_, src.table_))
      else
        src.schema, src.table_ = matches[1].schema, matches[1].name
        get_table_columns(cb, rowless, meta)
      end
    end)
    return
  end
  rpc.request("columns", { id = meta.conn, schema = src.schema, table = src.table_ }, function(err, res)
    if err then
      notify_err(err)
      return
    end
    if not rowless and superseded(meta) then
      return
    end
    local cols = res.columns or {}
    if state.meta == meta then
      state.table_columns = cols
    end
    cb(cols, meta)
  end)
end

---@return string cell as input text; NULL for SQL NULL.
local function to_input(v)
  if v == nil or v == vim.NIL then
    return "NULL"
  end
  return to_text(v)
end

local function placeholder(n, meta)
  return (meta or state.meta).adapter == "postgres" and ("$" .. n) or "?"
end

---@return string[]|nil pk condition groups (one per row, appends params), or nil + error.
local function build_pk_where(table_cols, rows, params)
  local src = state.meta.source
  local result = state.result
  local pks = vim.tbl_filter(function(c)
    return c.pk
  end, table_cols)
  if #pks == 0 then
    return nil, ("%s.%s has no primary key — read-only"):format(src.schema, src.table_)
  end
  local col_index = {}
  for i, c in ipairs(result.columns) do
    if is_table_column(i) then
      col_index[c.name] = i
    end
  end
  local groups = {}
  for _, row in ipairs(rows) do
    local conds = {}
    for _, pk in ipairs(pks) do
      local i = col_index[pk.name]
      if not i then
        return nil, ("primary key column %q not in result — select it to edit"):format(pk.name)
      end
      local v = result.rows[row][i]
      if v == nil or v == vim.NIL then
        table.insert(conds, quote_ident(pk.name) .. " IS NULL")
      else
        table.insert(params, to_text(v))
        table.insert(conds, quote_ident(pk.name) .. " = " .. placeholder(#params))
      end
    end
    table.insert(groups, "(" .. table.concat(conds, " AND ") .. ")")
  end
  return groups
end

---One UPDATE of `col` for the rows; "NULL" = SQL NULL, '' = empty, "" = no change, "=other" = SET col = other.
local function apply_update(rows, col, input)
  local src = state.meta.source
  local result = state.result
  local table_cols = state.table_columns

  if input == "" then
    vim.notify("sqledit: no change (NULL for null, '' for empty string, =column to copy a column)")
    return
  end

  local col_name = result.columns[col].name
  local params = {}
  local set_expr, new_value, copy_col

  local copy_src = input:match("^=%s*(.-)%s*$")
  if copy_src and copy_src ~= "" then
    for _, tc in ipairs(table_cols) do
      if tc.name:lower() == copy_src:lower() then
        copy_col = tc.name
        break
      end
    end
    if not copy_col then
      notify_err(("no column %q in %s.%s (=column copies another column)"):format(copy_src, src.schema, src.table_))
      return
    end
    if copy_col == col_name then
      notify_err("source and target column are the same")
      return
    end
    set_expr = quote_ident(copy_col)
  else
    if input == "NULL" then
      new_value = vim.NIL
    elseif input == "''" then
      new_value = ""
    else
      new_value = input
    end
    table.insert(params, new_value)
    set_expr = placeholder(1)
  end

  local src_idx
  for i, c in ipairs(result.columns) do
    if c.name == copy_col and is_table_column(i) then
      src_idx = i
      break
    end
  end

  local groups, gerr = build_pk_where(table_cols, rows, params)
  if not groups then
    notify_err(gerr)
    return
  end

  local sql = ("UPDATE %s.%s SET %s = %s WHERE %s"):format(
    quote_ident(src.schema),
    quote_ident(src.table_),
    quote_ident(col_name),
    set_expr,
    table.concat(groups, " OR ")
  )

  -- multi-row edits always confirm; single-row only on prod
  if #rows > 1 or state.meta.prod then
    local preview = sql
    if #preview > 200 then
      preview = preview:sub(1, 197) .. "..."
    end
    local what = copy_col and ("%s.%s = %s (column copy, per row)"):format(src.table_, col_name, copy_col)
      or ("%s.%s = %s"):format(src.table_, col_name, input)
    local prompt = ("Update %d row(s) on %s%s?\n\n  %s\n\n  %s"):format(
      #rows,
      state.meta.conn,
      state.meta.prod and " [PROD]" or "",
      what,
      preview
    )
    if vim.fn.confirm(prompt, "&Yes\n&No", 2, state.meta.prod and "Warning" or "Question") ~= 1 then
      return
    end
  end

  rpc.request("query", { id = state.meta.conn, sql = sql, params = params }, function(err, res)
    if err then
      notify_err(err)
      return
    end
    local affected = res.rows_affected or 0
    if affected ~= #rows then
      notify_err(("expected %d row(s), %d affected — press r to reload"):format(#rows, affected))
      return
    end
    if copy_col then
      if not src_idx then
        -- source column not in the result: can't mirror locally, refetch
        if state.result == result and pair_intact() and state.meta.rerun then
          state.meta.rerun()
        end
        vim.notify(("sqledit: copied %s into %s for %d row(s) in %s.%s"):format(
          copy_col, col_name, #rows, src.schema, src.table_))
        return
      end
      for _, row in ipairs(rows) do
        result.rows[row][col] = result.rows[row][src_idx]
      end
    else
      for _, row in ipairs(rows) do
        -- keep numbers numeric so alignment survives the local update
        local stored = new_value
        local digits = stored ~= vim.NIL and #stored:gsub("%D", "") or 0
        local fits = digits > 0 and digits <= 15 and tonumber(stored) ~= nil
        if fits and type(result.rows[row][col]) == "number" then
          stored = tonumber(stored)
        end
        result.rows[row][col] = stored
      end
    end
    refresh(result)
    vim.notify(("sqledit: updated %d row(s) in %s.%s.%s"):format(#rows, src.schema, src.table_, col_name))
  end)
end

---@return string SQL literal for a cell value ('' doubling for strings).
local function sql_literal(v)
  if type(v) == "number" then
    return to_text(v)
  end
  return "'" .. tostring(v):gsub("'", "''") .. "'"
end

---Follow the cell's foreign key: SELECT the referenced row into the grid.
function M.fk_jump()
  if not (state.result and state.meta) then
    return
  end
  if not state.meta.source then
    notify_err("result not editable (needs a plain single-table SELECT)")
    return
  end
  local row, col = cell_at_cursor()
  if not row then
    notify_err("no cell under cursor")
    return
  end
  get_table_columns(function(table_cols)
    local col_name = state.result.columns[col].name
    local fk
    for _, c in ipairs(table_cols) do
      if c.name == col_name and is_table_column(col) then
        fk = c.fk
        break
      end
    end
    if not fk or fk == vim.NIL then
      notify_err(("no foreign key on %q"):format(col_name))
      return
    end
    local value = state.result.rows[row][col]
    if value == nil or value == vim.NIL then
      notify_err(col_name .. " is NULL — nothing to follow")
      return
    end
    if type(value) == "table" then
      notify_err("cannot follow a structured value")
      return
    end
    local sql = ("SELECT * FROM %s.%s WHERE %s = %s"):format(
      quote_ident(fk.schema),
      quote_ident(fk.table),
      quote_ident(fk.column),
      sql_literal(value)
    )
    local meta = state.meta
    require("sqledit").run(sql, { id = meta.conn, adapter = meta.adapter, prod = meta.prod })
  end)
end

---Single/multi-row edit entry: validates the column, prefills the common value.
local function start_edit(rows, col)
  get_table_columns(function(table_cols)
    local col_name = state.result.columns[col].name
    local known = false
    for _, c in ipairs(table_cols) do
      if c.name == col_name and is_table_column(col) then
        known = true
        break
      end
    end
    if not known then
      notify_err(("%q is not a column of %s.%s (computed/aliased?)"):format(
        col_name, state.meta.source.schema, state.meta.source.table_))
      return
    end
    -- NULL prefills empty; typing NULL sets NULL
    local function prefill_text(v)
      if v == nil or v == vim.NIL then
        return ""
      end
      return to_input(v)
    end
    local prefill = prefill_text(state.result.rows[rows[1]][col])
    for _, row in ipairs(rows) do
      if prefill_text(state.result.rows[row][col]) ~= prefill then
        prefill = ""
        break
      end
    end
    local prompt = #rows > 1 and ("%s.%s (%d rows) = "):format(state.meta.source.table_, col_name, #rows)
      or ("%s.%s = "):format(state.meta.source.table_, col_name)
    local meta = state.meta
    vim.ui.input({ prompt = prompt, default = prefill }, function(input)
      if input == nil or superseded(meta) then -- nil: cancelled
        return
      end
      apply_update(rows, col, input)
    end)
  end)
end

local function editable_or_complain()
  if not (state.result and state.meta) then
    return false
  end
  if not state.meta.source then
    notify_err("result not editable (needs a plain single-table SELECT)")
    return false
  end
  return true
end

---@return integer[] row indices: visual selection (leaves visual mode) or cursor row.
local function selected_rows()
  local total = #state.result.rows
  if total == 0 then
    return nil
  end
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    vim.cmd([[execute "normal! \<esc>"]])
    local first = vim.api.nvim_buf_get_mark(state.buf, "<")[1]
    local last = vim.api.nvim_buf_get_mark(state.buf, ">")[1]
    first, last = math.max(1, math.min(first, last)), math.min(total, math.max(first, last))
    local rows = {}
    for r = first, last do
      table.insert(rows, r)
    end
    return rows
  end
  local pos = vim.api.nvim_win_get_cursor(state.win)
  if pos[1] > total then
    return nil
  end
  return { pos[1] }
end

---@return integer[], integer, integer rows, first/last column of the visual block (leaves visual mode).
local function selected_block()
  local rows = selected_rows()
  if not rows then
    return nil
  end
  local c1 = column_at(vim.api.nvim_buf_get_mark(state.buf, "<")[2] + 1)
  local c2 = column_at(vim.api.nvim_buf_get_mark(state.buf, ">")[2] + 1)
  if not c1 or not c2 then
    return nil
  end
  if c1 > c2 then
    c1, c2 = c2, c1
  end
  return rows, c1, c2
end

---Yank rows as csv/json/insert into the unnamed register + system clipboard.
function M.yank(fmt)
  if not state.result then
    return
  end
  local rows_idx = selected_rows()
  if not rows_idx then
    notify_err("no rows to yank")
    return
  end
  local transfer = require("sqledit.transfer")
  local cols = {}
  for i, c in ipairs(state.result.columns) do
    cols[i] = c.name
  end
  local rows = {}
  for _, r in ipairs(rows_idx) do
    table.insert(rows, state.result.rows[r])
  end
  local function finish(text)
    vim.fn.setreg('"', text)
    pcall(vim.fn.setreg, "+", text)
    vim.notify(("sqledit: yanked %d row(s) as %s"):format(#rows, fmt))
  end
  if fmt == "csv" then
    finish(transfer.to_csv(cols, rows))
  elseif fmt == "json" then
    finish(transfer.to_json(cols, rows))
  else
    local src = state.meta.source
    if not src then
      notify_err("INSERT yank needs a single-table SELECT (source table unknown)")
      return
    end
    -- resolves the schema of an unqualified table as a side effect
    get_table_columns(function()
      finish(transfer.to_insert(src.schema, src.table_, cols, rows))
    end, true)
  end
end

---Insert register rows (CSV/JSON) into the grid's table on the current connection, then re-run.
function M.paste()
  if not editable_or_complain() then
    return
  end
  local text = ""
  local ok, clip = pcall(vim.fn.getreg, "+")
  if ok and clip ~= "" then
    text = clip
  else
    text = vim.fn.getreg('"')
  end
  local transfer = require("sqledit.transfer")
  local cols, rows = transfer.parse(text)
  if not cols then
    notify_err("paste: " .. rows)
    return
  end
  get_table_columns(function(table_cols, meta)
    -- exact name first, then case-insensitive
    local known, known_ci = {}, {}
    for _, c in ipairs(table_cols) do
      known[c.name] = c.name
      known_ci[c.name:lower()] = c.name
    end
    local keep, dropped = {}, {}
    for i, name in ipairs(cols) do
      local target = known[name] or known_ci[name:lower()]
      if target then
        table.insert(keep, { idx = i, name = target })
      else
        table.insert(dropped, name)
      end
    end
    if #keep == 0 then
      local table_names = vim.tbl_map(function(c)
        return c.name
      end, table_cols)
      notify_err(("paste: no matching columns on %s\n  payload: %s\n  table:   %s"):format(
        meta.source.table_,
        table.concat(cols, ", "),
        table.concat(table_names, ", ")
      ))
      return
    end

    local src = meta.source
    local pk_names = {}
    for _, c in ipairs(table_cols) do
      if c.pk then
        for _, k in ipairs(keep) do
          if k.name == c.name then
            table.insert(pk_names, c.name)
          end
        end
      end
    end

    local col_names = vim.tbl_map(function(k)
      return k.name
    end, keep)
    local prompt = ("Insert %d row(s) into %s.%s on %s%s?\n\n  columns: %s%s"):format(
      #rows,
      src.schema,
      src.table_,
      meta.conn,
      meta.prod and " [PROD]" or "",
      table.concat(col_names, ", "),
      #dropped > 0 and ("\n  ignored (not on table): " .. table.concat(dropped, ", ")) or ""
    )
    local style = meta.prod and "Warning" or "Question"
    if #pk_names > 0 then
      -- pasted pk values usually collide — offer to let the db assign them
      prompt = prompt .. "\n  primary key in payload: " .. table.concat(pk_names, ", ")
      local choice = vim.fn.confirm(prompt, "&Insert as-is\n&Without pk\n&Cancel", 2, style)
      if choice ~= 1 and choice ~= 2 then
        return
      end
      if choice == 2 then
        keep = vim.tbl_filter(function(k)
          return not vim.tbl_contains(pk_names, k.name)
        end, keep)
        if #keep == 0 then
          notify_err("paste: payload only contains primary key columns")
          return
        end
      end
    elseif vim.fn.confirm(prompt, "&Yes\n&No", 2, style) ~= 1 then
      return
    end

    local params, tuples, names = {}, {}, {}
    for i, k in ipairs(keep) do
      names[i] = quote_ident(k.name)
    end
    for _, row in ipairs(rows) do
      local vals = {}
      for i, k in ipairs(keep) do
        local v = row[k.idx]
        if v == nil or v == vim.NIL then
          table.insert(params, vim.NIL)
        else
          table.insert(params, to_text(v))
        end
        vals[i] = placeholder(#params, meta)
      end
      table.insert(tuples, "(" .. table.concat(vals, ", ") .. ")")
    end
    local sql = ("INSERT INTO %s.%s (%s) VALUES %s"):format(
      quote_ident(src.schema),
      quote_ident(src.table_),
      table.concat(names, ", "),
      table.concat(tuples, ", ")
    )

    rpc.request("query", { id = meta.conn, sql = sql, params = params }, function(err, res)
      if err then
        notify_err(err)
        return
      end
      vim.notify(("sqledit: inserted %d row(s) into %s.%s"):format(res.rows_affected or 0, src.schema, src.table_))
      if meta.rerun and same_query(meta) then
        meta.rerun()
      end
    end)
  end, true)
end

---Yank the visual cell block for visual `p` in another grid; TSV copy to register + clipboard.
function M.yank_cells()
  if not (state.result and #(state.result.rows or {}) > 0) then
    return
  end
  local rows, c1, c2 = selected_block()
  if not rows then
    return
  end
  local cols = {}
  for c = c1, c2 do
    table.insert(cols, state.result.columns[c].name)
  end
  local values, text = {}, {}
  for _, r in ipairs(rows) do
    local vrow, trow = {}, {}
    for c = c1, c2 do
      local v = state.result.rows[r][c]
      table.insert(vrow, v == nil and vim.NIL or v)
      table.insert(trow, cell_text(v))
    end
    table.insert(values, vrow)
    table.insert(text, table.concat(trow, "\t"))
  end
  local src = state.meta.source
  cell_clip = {
    columns = cols,
    rows = values,
    from = ("%s on %s"):format(src and (src.schema and src.schema .. "." .. src.table_ or src.table_) or "a query", state.meta.conn),
  }
  local tsv = table.concat(text, "\n")
  vim.fn.setreg('"', tsv)
  pcall(vim.fn.setreg, "+", tsv)
  vim.notify(("sqledit: yanked %d×%d cell block (visual p in a grid pastes it as UPDATEs)"):format(#rows, #cols))
end

---Yank the untruncated cell content into register + clipboard (NULL as literal NULL).
function M.yank_cell()
  if not (state.result and #(state.result.rows or {}) > 0) then
    return
  end
  local row, col = cell_at_cursor()
  if not row then
    notify_err("no cell under cursor")
    return
  end
  local v = state.result.rows[row][col]
  local text = to_input(v)
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  vim.notify(("sqledit: yanked %s (%d chars)"):format(state.result.columns[col].name, #text))
end

---Paste the yanked block onto a same-shaped visual block: one UPDATE per row, one transaction.
function M.paste_cells()
  if not editable_or_complain() then
    return
  end
  if not cell_clip then
    notify_err("no yanked cell block — select cells in a grid and press y first")
    return
  end
  local rows, c1, c2 = selected_block()
  if not rows then
    notify_err("no rows selected")
    return
  end
  local ncols = c2 - c1 + 1
  if #rows ~= #cell_clip.rows then
    notify_err(("row count mismatch: yanked %d, selected %d"):format(#cell_clip.rows, #rows))
    return
  end
  if ncols ~= #cell_clip.columns then
    notify_err(("column count mismatch: yanked %d, selected %d"):format(#cell_clip.columns, ncols))
    return
  end
  local clip = cell_clip
  get_table_columns(function(table_cols)
    local src = state.meta.source
    local result = state.result
    local known = {}
    for _, tc in ipairs(table_cols) do
      known[tc.name] = true
    end
    for c = c1, c2 do
      local name = result.columns[c].name
      if not known[name] or not is_table_column(c) then
        notify_err(("%q is not a column of %s.%s (computed/aliased?)"):format(name, src.schema, src.table_))
        return
      end
    end

    local statements = {}
    for i, r in ipairs(rows) do
      local params, sets = {}, {}
      for j = 0, ncols - 1 do
        local v = clip.rows[i][j + 1]
        if v == nil or v == vim.NIL then
          table.insert(params, vim.NIL)
        else
          table.insert(params, to_text(v))
        end
        table.insert(sets, quote_ident(result.columns[c1 + j].name) .. " = " .. placeholder(#params))
      end
      local groups, gerr = build_pk_where(table_cols, { r }, params)
      if not groups then
        notify_err(gerr)
        return
      end
      table.insert(statements, {
        sql = ("UPDATE %s.%s SET %s WHERE %s"):format(
          quote_ident(src.schema),
          quote_ident(src.table_),
          table.concat(sets, ", "),
          groups[1]
        ),
        params = params,
      })
    end

    local preview = statements[1].sql
    if #preview > 200 then
      preview = preview:sub(1, 197) .. "..."
    end
    local prompt = ("Update %d row(s) × %d column(s) in %s.%s on %s%s\nwith the block yanked off %s?\n\n  %s"):format(
      #rows,
      ncols,
      src.schema,
      src.table_,
      state.meta.conn,
      state.meta.prod and " [PROD]" or "",
      clip.from,
      preview
    )
    if vim.fn.confirm(prompt, "&Yes\n&No", 2, state.meta.prod and "Warning" or "Question") ~= 1 then
      return
    end

    rpc.request("batch", { id = state.meta.conn, statements = statements }, function(err, res)
      if err then
        notify_err(err)
        return
      end
      for _, n in ipairs(res.rows_affected or {}) do
        if n ~= 1 then
          notify_err(("expected 1 row per statement, got %d — press r to reload"):format(n))
          return
        end
      end
      for i, r in ipairs(rows) do
        for j = 0, ncols - 1 do
          result.rows[r][c1 + j] = clip.rows[i][j + 1]
        end
      end
      refresh(result)
      vim.notify(("sqledit: updated %d row(s) in %s.%s"):format(#rows, src.schema, src.table_))
    end)
  end)
end

---Delete the selected rows (or the cursor row) — always confirmed.
function M.delete_rows()
  if not editable_or_complain() then
    return
  end
  local rows = selected_rows()
  if not rows then
    notify_err("no rows selected")
    return
  end
  get_table_columns(function(table_cols)
    local src = state.meta.source
    local result = state.result
    local params = {}
    local groups, gerr = build_pk_where(table_cols, rows, params)
    if not groups then
      notify_err(gerr)
      return
    end
    local sql = ("DELETE FROM %s.%s WHERE %s"):format(
      quote_ident(src.schema),
      quote_ident(src.table_),
      table.concat(groups, " OR ")
    )
    local preview = sql
    if #preview > 200 then
      preview = preview:sub(1, 197) .. "..."
    end
    local prompt = ("Delete %d row(s) from %s.%s on %s%s?\n\n  %s"):format(
      #rows,
      src.schema,
      src.table_,
      state.meta.conn,
      state.meta.prod and " [PROD]" or "",
      preview
    )
    if vim.fn.confirm(prompt, "&Delete\n&Cancel", 2, "Warning") ~= 1 then
      return
    end
    rpc.request("query", { id = state.meta.conn, sql = sql, params = params }, function(err, res)
      if err then
        notify_err(err)
        return
      end
      local affected = res.rows_affected or 0
      if affected ~= #rows then
        notify_err(("expected %d row(s), %d affected — press r to reload"):format(#rows, affected))
        return
      end
      table.sort(rows, function(a, b)
        return a > b
      end)
      for _, r in ipairs(rows) do
        table.remove(result.rows, r)
      end
      result.row_count = #result.rows
      refresh(result)
      vim.notify(("sqledit: deleted %d row(s) from %s.%s"):format(#rows, src.schema, src.table_))
    end)
  end)
end

---Insert form float, one line per column; :w/<CR> runs it. Empty = omitted, NULL = SQL NULL, '' = empty.
function M.insert_row()
  if not editable_or_complain() then
    return
  end
  get_table_columns(function(table_cols, meta)
    local src = meta.source
    local buf = vim.api.nvim_create_buf(false, false)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "sqledit_insert"
    vim.api.nvim_buf_set_name(buf, ("sqledit://insert/%s.%s"):format(src.schema, src.table_))

    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.fn["repeat"]({ "" }, #table_cols))
    vim.bo[buf].modified = false

    local label_w = 0
    for _, c in ipairs(table_cols) do
      label_w = math.max(label_w, vim.fn.strdisplaywidth(c.name))
    end

    -- static part: right-aligned label, type hints pinned right
    local ns = vim.api.nvim_create_namespace("sqledit_insert_form")
    for i, c in ipairs(table_cols) do
      local hints = { c.type }
      if c.pk then
        table.insert(hints, "pk")
      end
      if c.not_null then
        table.insert(hints, "not null")
      end
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
        virt_text = {
          { pad(c.name, label_w, true), c.pk and "Special" or "Identifier" },
          { " │ ", "FloatBorder" },
        },
        virt_text_pos = "inline",
        right_gravity = false,
      })
      vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
        virt_text = { { table.concat(hints, " · ") .. " ", "Comment" } },
        virt_text_pos = "right_align",
      })
    end

    -- ghost "default" on empty fields, refreshed while typing
    local ns_ghost = vim.api.nvim_create_namespace("sqledit_insert_ghost")
    local function refresh_ghosts()
      vim.api.nvim_buf_clear_namespace(buf, ns_ghost, 0, -1)
      for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
        if line == "" then
          vim.api.nvim_buf_set_extmark(buf, ns_ghost, i - 1, 0, {
            virt_text = { { "default", "NonText" } },
            virt_text_pos = "inline",
          })
        end
      end
    end
    refresh_ghosts()
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      buffer = buf,
      callback = refresh_ghosts,
    })

    local width = math.min(vim.o.columns - 4, math.max(56, label_w + 44))
    local height = math.min(#table_cols, vim.o.lines - 6)
    local win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      row = math.floor((vim.o.lines - height) / 2) - 1,
      col = math.floor((vim.o.columns - width) / 2),
      width = width,
      height = height,
      border = "rounded",
      title = (" INSERT INTO %s.%s%s "):format(src.schema, src.table_, meta.prod and "  [PROD]" or ""),
      title_pos = "center",
      footer = " <CR>/:w insert · <Tab> field · NULL = null · '' = empty · q close ",
      footer_pos = "center",
    })
    vim.wo[win].number = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].cursorline = true
    vim.wo[win].wrap = false

    -- field hopping: wraps around, lands at the end of the value
    local function goto_field(delta)
      local l = vim.api.nvim_win_get_cursor(win)[1]
      local target = ((l - 1 + delta) % #table_cols) + 1
      local text = vim.api.nvim_buf_get_lines(buf, target - 1, target, false)[1] or ""
      vim.api.nvim_win_set_cursor(win, { target, #text })
    end
    vim.keymap.set({ "n", "i" }, "<Tab>", function()
      goto_field(1)
    end, { buffer = buf, nowait = true, desc = "sqledit: next field" })
    vim.keymap.set({ "n", "i" }, "<S-Tab>", function()
      goto_field(-1)
    end, { buffer = buf, nowait = true, desc = "sqledit: previous field" })
    -- one line per column: <CR> in insert mode hops instead of splitting
    vim.keymap.set("i", "<CR>", function()
      goto_field(1)
    end, { buffer = buf, nowait = true, desc = "sqledit: next field" })
    vim.keymap.set("n", "<CR>", "<cmd>write<cr>", { buffer = buf, nowait = true, desc = "sqledit: run insert" })
    vim.keymap.set("n", "q", "<cmd>bwipeout!<cr>", { buffer = buf, nowait = true })

    -- start on the first non-pk field (serial pks are usually left empty)
    for i, c in ipairs(table_cols) do
      if not c.pk then
        vim.api.nvim_win_set_cursor(win, { i, 0 })
        break
      end
    end

    vim.api.nvim_create_autocmd("BufWriteCmd", {
      buffer = buf,
      callback = function()
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        if #lines ~= #table_cols then
          notify_err("insert: one line per column — don't add or remove lines")
          return
        end
        local names, vals, params = {}, {}, {}
        for i, line in ipairs(lines) do
          local value = vim.trim(line)
          if value ~= "" then
            table.insert(names, quote_ident(table_cols[i].name))
            if value == "NULL" then
              table.insert(params, vim.NIL)
            elseif value == "''" then
              table.insert(params, "")
            else
              table.insert(params, value)
            end
            table.insert(vals, placeholder(#params, meta))
          end
        end
        if #names == 0 then
          notify_err("insert: all fields empty")
          return
        end
        local sql = ("INSERT INTO %s.%s (%s) VALUES (%s)"):format(
          quote_ident(src.schema),
          quote_ident(src.table_),
          table.concat(names, ", "),
          table.concat(vals, ", ")
        )
        if meta.prod then
          local prompt = ("Insert into %s.%s on PROD (%s)?\n\n  %s"):format(
            src.schema, src.table_, meta.conn, sql)
          if vim.fn.confirm(prompt, "&Yes\n&No", 2, "Warning") ~= 1 then
            return
          end
        end
        rpc.request("query", { id = meta.conn, sql = sql, params = params }, function(qerr)
          if qerr then
            notify_err(qerr)
            return
          end
          vim.bo[buf].modified = false
          if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
          end
          vim.notify(("sqledit: inserted 1 row into %s.%s on %s"):format(src.schema, src.table_, meta.conn))
          if meta.rerun and same_query(meta) then
            meta.rerun()
          end
        end)
      end,
    })
  end, true)
end

---Edit the cell under the cursor.
function M.edit_cell()
  if not editable_or_complain() then
    return
  end
  local row, col = cell_at_cursor()
  if not row then
    notify_err("no cell under cursor")
    return
  end
  start_edit({ row }, col)
end

---Edit one column across the visually selected rows (one UPDATE).
function M.edit_cells()
  if not editable_or_complain() then
    return
  end
  local rows = selected_rows()
  local col = M.current_column()
  if not rows or not col then
    notify_err("no rows selected")
    return
  end
  start_edit(rows, col)
end

---NULL the cursor cell or the visual block in one UPDATE; confirmed for >1 cell or on prod.
function M.null_cells()
  if not editable_or_complain() then
    return
  end
  local rows, c1, c2
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    rows, c1, c2 = selected_block()
    if not rows then
      notify_err("no cells selected")
      return
    end
  else
    local row, col = cell_at_cursor()
    if not row then
      notify_err("no cell under cursor")
      return
    end
    rows, c1, c2 = { row }, col, col
  end

  get_table_columns(function(table_cols)
    local src = state.meta.source
    local result = state.result
    local known = {}
    for _, tc in ipairs(table_cols) do
      known[tc.name] = true
    end
    local sets, names = {}, {}
    for c = c1, c2 do
      local name = result.columns[c].name
      if not known[name] or not is_table_column(c) then
        notify_err(("%q is not a column of %s.%s (computed/aliased?)"):format(name, src.schema, src.table_))
        return
      end
      table.insert(sets, quote_ident(name) .. " = NULL")
      table.insert(names, name)
    end

    local params = {}
    local groups, gerr = build_pk_where(table_cols, rows, params)
    if not groups then
      notify_err(gerr)
      return
    end
    local sql = ("UPDATE %s.%s SET %s WHERE %s"):format(
      quote_ident(src.schema),
      quote_ident(src.table_),
      table.concat(sets, ", "),
      table.concat(groups, " OR ")
    )

    local ncols = c2 - c1 + 1
    if #rows * ncols > 1 or state.meta.prod then
      local preview = sql
      if #preview > 200 then
        preview = preview:sub(1, 197) .. "..."
      end
      local prompt = ("Set %d row(s) × %d column(s) to NULL in %s.%s on %s%s?\n\n  %s\n\n  %s"):format(
        #rows,
        ncols,
        src.schema,
        src.table_,
        state.meta.conn,
        state.meta.prod and " [PROD]" or "",
        table.concat(names, ", "),
        preview
      )
      if vim.fn.confirm(prompt, "&Yes\n&No", 2, state.meta.prod and "Warning" or "Question") ~= 1 then
        return
      end
    end

    rpc.request("query", { id = state.meta.conn, sql = sql, params = params }, function(err, res)
      if err then
        notify_err(err)
        return
      end
      local affected = res.rows_affected or 0
      if affected ~= #rows then
        notify_err(("expected %d row(s), %d affected — press r to reload"):format(#rows, affected))
        return
      end
      for _, r in ipairs(rows) do
        for c = c1, c2 do
          result.rows[r][c] = vim.NIL
        end
      end
      refresh(result)
      vim.notify(("sqledit: set %d cell(s) to NULL in %s.%s"):format(#rows * ncols, src.schema, src.table_))
    end)
  end)
end

return M
