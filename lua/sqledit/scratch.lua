-- Scratch buffers of the plugin windows (grid, header, tree).
local M = {}

---@return boolean false when wiped, or when `:bd` stripped options and keymaps
function M.usable(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buftype == "nofile"
end

---@return boolean win still shows buf (false once `:e`/`:b` reused the window)
function M.shows(win, buf)
  return win ~= nil and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
end

---@return integer buf, created or set up again after `:bd`
function M.ensure(buf, name, filetype)
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, name)
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  vim.fn.bufload(buf)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false
  if filetype then
    vim.bo[buf].filetype = filetype
  end
  return buf
end

return M
