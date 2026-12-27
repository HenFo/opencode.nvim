local context = require('opencode.context')
local base_context = require('opencode.context.base_context')
local comment_input = require('opencode.ui.session_diff.comment_input')
local icons = require('opencode.ui.icons')
local render = require('opencode.ui.session_diff.render')
local review_anchor = require('opencode.review_anchor')
local state = require('opencode.state')

local M = {}

-- Marks use the comment ID as their extmark ID. The label needs its own mark
-- because virtual lines are drawn at the start of a range, not at its end.
local range_ns = vim.api.nvim_create_namespace('OpencodeCodeComments')
local label_ns = vim.api.nvim_create_namespace('OpencodeCodeCommentLabels')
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
  return row + 1, assert(details.end_row) + 1
end

---@param buf integer
---@param comment OpencodeContextReviewComment
local function draw(buf, comment)
  local first, last = marked_lines(buf, comment.id)
  if not first then
    local resolution = review_anchor.resolve(comment, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    local start_line, end_line = resolution.start_line, resolution.end_line
    if not start_line or not end_line then
      return
    end
    -- Deleted code resolves to an empty range that ends before it starts.
    first = math.min(start_line, vim.api.nvim_buf_line_count(buf))
    last = end_line < first and first or end_line
  end
  ---@cast last integer
  local last_line = assert(vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1])
  vim.api.nvim_buf_set_extmark(buf, range_ns, first - 1, 0, {
    id = comment.id,
    end_row = last - 1,
    end_col = #last_line,
    sign_text = icons.get('review_comment'),
    sign_hl_group = 'OpencodeReviewCommentSign',
  })
  vim.api.nvim_buf_set_extmark(buf, label_ns, last - 1, 0, {
    id = comment.id,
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
      vim.api.nvim_buf_del_extmark(buf, label_ns, mark[1])
    end
  end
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

---A cursor line edits the comment around it; a selection only edits a comment on exactly those lines.
---@param buf integer
---@param first integer
---@param last integer
---@param exact boolean
---@return OpencodeContextReviewComment?
local function find_comment(buf, first, last, exact)
  for _, comment in ipairs(buffer_comments(buf)) do
    local start_line, end_line = marked_lines(buf, comment.id)
    if start_line then
      local matches = start_line <= first and last <= end_line
      if exact then
        matches = start_line == first and last == end_line
      end
      if matches then
        return comment
      end
    end
  end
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
  -- Reloading a file replaces its text, so the old marks no longer point at the code.
  vim.api.nvim_create_autocmd('BufReadPost', {
    group = vim.api.nvim_create_augroup('OpencodeCodeComments', { clear = true }),
    callback = function(args)
      vim.api.nvim_buf_clear_namespace(args.buf, range_ns, 0, -1)
      vim.api.nvim_buf_clear_namespace(args.buf, label_ns, 0, -1)
      render_buffer(args.buf)
    end,
  })
end

return M
