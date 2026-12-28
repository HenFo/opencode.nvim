local context = require('opencode.context')
local base_context = require('opencode.context.base_context')
local comment_input = require('opencode.ui.session_diff.comment_input')
local icons = require('opencode.ui.icons')
local render = require('opencode.ui.session_diff.render')
local review_anchor = require('opencode.review_anchor')
local state = require('opencode.state')

local M = {}

-- Invisible ranges that follow the code. They use the comment ID as extmark ID.
local range_ns = vim.api.nvim_create_namespace('OpencodeCodeCommentRanges')
-- Signs and labels, redrawn from the ranges. Every line has its own sign because
-- custom status columns only show the sign of a range on its first line.
local display_ns = vim.api.nvim_create_namespace('OpencodeCodeComments')
local context_lines = 3

---@param buf integer
---@return OpencodeContextReviewComment[]
local function buffer_comments(buf)
  return vim.tbl_filter(function(comment)
    return not comment.session_id
  end, context.get_review_comments(vim.api.nvim_buf_get_name(buf)))
end

---@param buf integer
---@param id integer
---@return integer? first
---@return integer? last
local function marked_lines(buf, id)
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, range_ns, id, { details = true })
  local row, details = mark[1], mark[3]
  if not row or not details then
    return nil
  end
  -- The range ends at the start of the next line, unless that line was joined to it.
  local last = assert(details.end_row)
  if assert(details.end_col) > 0 then
    last = last + 1
  end
  return row + 1, last > row and last or row + 1
end

---@param buf integer
---@param comment OpencodeContextReviewComment
local function draw(buf, comment)
  local line_count = vim.api.nvim_buf_line_count(buf)
  local first, last = marked_lines(buf, comment.id)
  if not first then
    local resolution = review_anchor.resolve(comment, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    local start_line, end_line = resolution.start_line, resolution.end_line
    if not start_line or not end_line then
      return
    end
    -- Deleted code resolves to an empty range that ends before it starts.
    first = math.min(start_line, line_count)
    last = end_line < first and first or end_line
    vim.api.nvim_buf_set_extmark(buf, range_ns, first - 1, 0, { id = comment.id, end_row = last, end_col = 0 })
  end
  ---@cast last integer
  -- Deleting the end of the buffer leaves the range just past its last line.
  first, last = math.min(first, line_count), math.min(last, line_count)
  for row = first - 1, last - 1 do
    vim.api.nvim_buf_set_extmark(buf, display_ns, row, 0, {
      sign_text = icons.get('review_comment'),
      sign_hl_group = 'OpencodeReviewCommentSign',
    })
  end
  vim.api.nvim_buf_set_extmark(buf, display_ns, last - 1, 0, {
    virt_lines = { { { '  ' .. render.comment_label(comment), 'OpencodeReviewComment' } } },
  })
end

---@param buf integer
local function render_buffer(buf)
  local comments = buffer_comments(buf)
  local pending = {}
  for _, comment in ipairs(comments) do
    pending[comment.id] = true
  end
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, range_ns, 0, -1, {})) do
    if not pending[mark[1]] then
      vim.api.nvim_buf_del_extmark(buf, range_ns, mark[1])
    end
  end
  vim.api.nvim_buf_clear_namespace(buf, display_ns, 0, -1)
  for _, comment in ipairs(comments) do
    draw(buf, comment)
  end
end

local function render_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      render_buffer(buf)
    end
  end
end

---A cursor line edits the innermost comment around it; a selection only edits a comment on exactly those lines.
---@param buf integer
---@param first integer
---@param last integer
---@param exact boolean
---@return OpencodeContextReviewComment?
local function find_comment(buf, first, last, exact)
  local innermost, innermost_size
  for _, comment in ipairs(buffer_comments(buf)) do
    local start_line, end_line = marked_lines(buf, comment.id)
    if start_line and end_line then
      local matches = start_line <= first and last <= end_line
      if exact then
        matches = start_line == first and last == end_line
      end
      local size = end_line - start_line
      if matches and (not innermost_size or size < innermost_size) then
        innermost, innermost_size = comment, size
      end
    end
  end
  return innermost
end

---@param range? OpencodeSelectionRange
function M.add(range)
  local buf = vim.api.nvim_get_current_buf()
  local file = base_context.get_current_file_for_selection(buf)
  if not file then
    vim.notify('Comments need a file on disk.', vim.log.levels.WARN)
    return
  end
  local first, last = vim.fn.line('.'), vim.fn.line('.')
  local visual = vim.fn.mode():match('^[vV\22]') ~= nil
  if range then
    first, last = math.floor(range.start), math.floor(range.stop)
  elseif visual then
    first, last = math.min(vim.fn.line('v'), first), math.max(vim.fn.line('v'), last)
  end
  if visual then
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)
  end

  local existing = find_comment(buf, first, last, range ~= nil or visual)
  local function lines(from, to)
    return vim.api.nvim_buf_get_lines(buf, math.max(0, from - 1), to, false)
  end
  local code = table.concat(lines(first, last), '\n')
  local before = lines(first - context_lines, first - 1)
  local after = lines(last + 1, last + context_lines)
  comment_input.open({
    title = ('%s:%d-%d'):format(file.name, first, last),
    text = existing and existing.comment,
    on_submit = function(text)
      if existing then
        if text == '' then
          context.remove_review_comment(existing.id)
        else
          context.update_review_comment(existing.id, text)
        end
      elseif text ~= '' then
        local comment = context.add_review_comment({
          id = 0,
          file = file.path,
          side = 'after',
          start_line = first,
          end_line = last,
          code = code,
          comment = text,
          context_before = before,
          context_after = after,
          anchor_side_line = first,
        })
        require('opencode.ui.input_window').append_mention(context.review_comment_reference(comment.id))
      end
      -- The context timestamp has millisecond resolution, so quick changes may not notify subscribers.
      if vim.api.nvim_buf_is_loaded(buf) then
        render_buffer(buf)
      end
    end,
  })
end

function M.setup()
  state.store.subscribe('context_updated_at', render_all)
  local group = vim.api.nvim_create_augroup('OpencodeCodeComments', { clear = true })
  -- Reloading a file replaces its text, so the old ranges no longer point at the code.
  vim.api.nvim_create_autocmd('BufReadPost', {
    group = group,
    callback = function(args)
      vim.api.nvim_buf_clear_namespace(args.buf, range_ns, 0, -1)
      render_buffer(args.buf)
    end,
  })
  -- Edits inside a range add or remove lines that need a sign.
  vim.api.nvim_create_autocmd({ 'TextChanged', 'InsertLeave' }, {
    group = group,
    callback = function(args)
      render_buffer(args.buf)
    end,
  })
end

return M
