-- Decides whether a SELECT is editable and which result columns are untouched table columns.
local M = {}

local NOT_EDITABLE = {
  join = true, group = true, union = true, intersect = true, except = true,
  distinct = true, having = true, into = true,
}

-- words that may follow the table reference (anything else is an alias or unsupported)
local CLAUSES = { where = true, order = true, limit = true, offset = true, fetch = true, ["for"] = true }

---@return {kind: string, text: string}[]|nil tokens without comments, nil when unsure
local function tokenize(sql)
  local toks = {}
  local i, n = 1, #sql
  local function add(kind, text, stop)
    table.insert(toks, { kind = kind, text = text, stop = stop })
    i = stop + 1
  end
  while i <= n do
    local ch = sql:sub(i, i)
    if ch:match("%s") then
      i = i + 1
    elseif sql:sub(i, i + 1) == "--" then
      i = (sql:find("\n", i, true) or n) + 1
    elseif sql:sub(i, i + 1) == "/*" then
      local _, stop = sql:find("*/", i + 2, true)
      -- postgres nests comments, sqlite does not
      if not stop or sql:sub(i + 2, stop):find("/*", 1, true) then
        return nil
      end
      i = stop + 1
    elseif ch == "'" or ch == '"' or ch == "`" then
      local prev = toks[#toks]
      local escapes = ch == "'" and prev and prev.kind == "word" and prev.text:lower() == "e" and prev.stop == i - 1
      local j = i + 1
      while true do
        local c = sql:sub(j, j)
        if c == "" then
          return nil
        elseif escapes and c == "\\" then
          j = j + 2
        elseif c ~= ch then
          j = j + 1
        elseif sql:sub(j + 1, j + 1) == ch then
          j = j + 2
        else
          break
        end
      end
      local text = sql:sub(i + 1, j - 1):gsub(ch .. ch, ch)
      add(ch == "'" and "string" or "quoted", text, j)
    elseif sql:match("^%$[%w_\128-\255]*%$", i) then
      return nil
    else
      local word = sql:match("^[%a_\128-\255][%w_$\128-\255]*", i)
      local number = sql:match("^%d[%w_%.]*", i)
      local text = word or number or ch
      add(word and "word" or number and "number" or "punct", text, i + #text - 1)
    end
  end
  return toks
end

local function is_punct(tok, text)
  return tok ~= nil and tok.kind == "punct" and tok.text == text
end

local function is_ident(tok)
  return tok ~= nil and (tok.kind == "word" or tok.kind == "quoted")
end

local function keyword(tok)
  return tok and tok.kind == "word" and tok.text:lower() or nil
end

---@return string[], integer parts of a dotted name at `i` and the index after it
local function read_path(toks, i)
  local parts = {}
  while is_ident(toks[i]) do
    table.insert(parts, toks[i].text)
    if not is_punct(toks[i + 1], ".") then
      return parts, i + 1
    end
    i = i + 2
  end
  return parts, i
end

---@return "star"|"plain"|"computed" plain = table column under its own name
local function classify(item)
  local parts, i = read_path(item, 1)
  if is_punct(item[i], "*") and i == #item and (i == 1 or is_punct(item[i - 1], ".")) then
    return "star"
  end
  if #parts == 0 or is_punct(item[i - 1], ".") then
    return "computed"
  end
  if i > #item then
    return "plain"
  end
  if keyword(item[i]) == "as" then
    i = i + 1
  end
  local same = i == #item and is_ident(item[i]) and item[i].text:lower() == parts[#parts]:lower()
  return same and "plain" or "computed"
end

---@return {schema: string|nil, table_: string, is_plain: fun(i: integer, total: integer): boolean}|nil
function M.detect(sql)
  local toks = tokenize(sql)
  if not toks or keyword(toks[1]) ~= "select" then
    return nil
  end

  local items, item = {}, {}
  local depth, from = 0, nil
  for i = 2, #toks do
    local tok = toks[i]
    local kw = keyword(tok)
    if kw and NOT_EDITABLE[kw] and not is_punct(toks[i - 1], ".") then
      return nil
    end
    if tok.kind == "punct" then
      if tok.text:match("[%(%[]") then
        depth = depth + 1
      elseif tok.text:match("[%)%]]") then
        depth = depth - 1
      end
    end
    if kw == "from" then
      if from or depth ~= 0 then
        return nil
      end
      from = i
      table.insert(items, item)
    elseif not from then
      if depth == 0 and is_punct(tok, ",") then
        table.insert(items, item)
        item = {}
      else
        table.insert(item, tok)
      end
    end
  end
  if not from then
    return nil
  end

  local path, i = read_path(toks, from + 1)
  if #path == 0 or #path > 2 or is_punct(toks[i - 1], ".") then
    return nil
  end
  if keyword(toks[i]) == "as" then
    i = i + 1
  end
  if is_ident(toks[i]) and not CLAUSES[keyword(toks[i])] then
    i = i + 1
  end
  -- a comma, function call, TABLESAMPLE, … means more than one plain table
  if toks[i] and not CLAUSES[keyword(toks[i])] and not is_punct(toks[i], ";") then
    return nil
  end

  local kinds, stars, computed = {}, 0, 0
  local star_at
  for k, it in ipairs(items) do
    kinds[k] = classify(it)
    if kinds[k] == "star" then
      stars, star_at = stars + 1, k
    elseif kinds[k] == "computed" then
      computed = computed + 1
    end
  end
  if stars > 1 and computed > 0 then
    return nil
  end

  return {
    schema = path[2] and path[1] or nil,
    table_ = path[2] or path[1],
    is_plain = function(col, total)
      if stars == 0 then
        return total == #kinds and kinds[col] == "plain"
      end
      if stars > 1 or col < star_at then
        return stars > 1 or kinds[col] == "plain"
      end
      local from_end = total - col -- 0 = last column
      if from_end < #kinds - star_at then
        return kinds[#kinds - from_end] == "plain"
      end
      return true
    end,
  }
end

return M
