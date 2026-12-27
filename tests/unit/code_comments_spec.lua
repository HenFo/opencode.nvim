local code_comments = require('opencode.ui.code_comments')
local comment_input = require('opencode.ui.session_diff.comment_input')
local context = require('opencode.context')
local messaging = require('opencode.services.messaging')
local state = require('opencode.state')
local stub = require('luassert.stub')
local assert = require('luassert')

describe('code comments', function()
  local saved_context, saved_session, saved_windows, saved_input, saved_cursor
  local path, buf, open_input, editor

  ---@param kind 'sign_text'|'virt_lines'
  local function marks(kind)
    local ns = vim.api.nvim_get_namespaces().OpencodeCodeComments
    return vim.tbl_filter(function(mark)
      return mark[4][kind] ~= nil
    end, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true }))
  end

  ---@param kind 'sign_text'|'virt_lines'
  local function lines_with(kind)
    return vim.tbl_map(function(mark)
      return mark[2] + 1
    end, marks(kind))
  end

  local function signs()
    return lines_with('sign_text')
  end

  local function edit(command)
    vim.cmd('normal! ' .. command)
    vim.api.nvim_exec_autocmds('TextChanged', { buffer = buf })
  end

  local function wait_for_signs(expected)
    vim.wait(1000, function()
      return vim.deep_equal(expected, signs())
    end)
    assert.same(expected, signs())
  end

  local function comment_on(line, text)
    vim.api.nvim_win_set_cursor(0, { line, 0 })
    code_comments.add()
    editor.on_submit(text)
  end

  before_each(function()
    saved_context = context.snapshot()
    saved_session = state.active_session
    saved_windows = state.windows
    saved_input = vim.deepcopy(state.input_content)
    saved_cursor = state.last_input_window_position
    context.clear_review_comments()
    state.session.clear_active()
    state.ui.clear_windows()
    state.ui.set_input_content({ '' })
    path = vim.fn.resolve(vim.fn.tempname()) .. '.lua'
    vim.fn.writefile({ 'one', 'two', 'three', 'four', 'five' }, path)
    vim.cmd.edit(vim.fn.fnameescape(path))
    buf = vim.api.nvim_get_current_buf()
    code_comments.setup()
    open_input = stub(comment_input, 'open').invokes(function(opts)
      editor = opts
    end)
  end)

  after_each(function()
    open_input:revert()
    context.restore(saved_context)
    state.session.set_active(saved_session)
    state.ui.set_windows(saved_windows)
    state.ui.set_input_content(saved_input)
    state.ui.set_cursor_position('input', saved_cursor)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(path)
  end)

  it('comments on the cursor line without a session or an open panel', function()
    comment_on(3, 'Rename this')

    local comment = context.get_review_comments(path)[1]
    assert.is_nil(comment.session_id)
    assert.same({ 3, 3, 'three' }, { comment.start_line, comment.end_line, comment.code })
    assert.same({ 'one', 'two' }, comment.context_before)
    assert.same({ 'four', 'five' }, comment.context_after)
    assert.same({ context.review_comment_reference(comment.id) .. ' ' }, state.input_content)
    assert.is_nil(state.windows)
    wait_for_signs({ 3 })
    assert.same({ { { '  Rename this', 'OpencodeReviewComment' } } }, marks('virt_lines')[1][4].virt_lines)
  end)

  it('comments on a visual selection or an explicit range', function()
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.cmd('normal! Vk')
    code_comments.add()
    editor.on_submit('Selection')
    code_comments.add({ start = 1, stop = 2 })
    editor.on_submit('Range')

    assert.equals('n', vim.fn.mode())
    assert.same(
      { 'three\nfour', 'one\ntwo' },
      vim.tbl_map(function(comment)
        return comment.code
      end, context.get_review_comments(path))
    )
    wait_for_signs({ 1, 2, 3, 4 })
    assert.same({ 2, 4 }, lines_with('virt_lines'))
  end)

  it('keeps a sign on exactly the commented lines while they are edited', function()
    code_comments.add({ start = 2, stop = 4 })
    editor.on_submit('Range')
    wait_for_signs({ 2, 3, 4 })

    edit('3Goinside')
    assert.same({ 2, 3, 4, 5 }, signs())
    edit('5Gobelow')
    assert.same({ 2, 3, 4, 5 }, signs())
    assert.same({ 5 }, lines_with('virt_lines'))
    edit('5Gdd')
    assert.same({ 2, 3, 4 }, signs())
    edit('2GOabove')
    assert.same({ 3, 4, 5 }, signs())
    edit('5GJ')
    assert.same({ 3, 4, 5 }, signs())
    edit('3GdG')
    assert.same({ 2 }, signs())
    assert.same({ 2 }, lines_with('virt_lines'))
    -- All edits above are one undo step.
    edit('u')
    assert.same({ 'one', 'two', 'three', 'four', 'five' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.same({ 2, 3, 4 }, signs())
  end)

  it('marks a comment on the last line of the file', function()
    code_comments.add({ start = 4, stop = 5 })
    editor.on_submit('End')
    wait_for_signs({ 4, 5 })
    edit('Goafter')
    assert.same({ 4, 5 }, signs())
  end)

  it('follows edits and opens the comment at its new line', function()
    comment_on(3, 'First version')
    wait_for_signs({ 3 })
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'inserted' })
    wait_for_signs({ 4 })

    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    code_comments.add()
    assert.equals('First version', editor.text)
    editor.on_submit('Second version')
    assert.equals(1, #context.get_review_comments(path))
    assert.equals('Second version', context.get_review_comments(path)[1].comment)

    code_comments.add()
    editor.on_submit('')
    assert.same({}, context.get_review_comments(path))
    wait_for_signs({})
  end)

  it('edits the innermost comment at the cursor', function()
    code_comments.add({ start = 1, stop = 5 })
    editor.on_submit('Outer')
    code_comments.add({ start = 3, stop = 3 })
    assert.is_nil(editor.text)
    editor.on_submit('Inner')

    local function text_at(line)
      vim.api.nvim_win_set_cursor(0, { line, 0 })
      code_comments.add()
      return editor.text
    end
    assert.equals('Inner', text_at(3))
    assert.equals('Outer', text_at(2))
    code_comments.add({ start = 1, stop = 5 })
    assert.equals('Outer', editor.text)
  end)

  it('keeps comments apart when edits move another line to the same number', function()
    comment_on(3, 'About three')
    wait_for_signs({ 3 })
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { 'inserted' })
    comment_on(3, 'About two')

    assert.same(
      { { 'three', 'About three' }, { 'two', 'About two' } },
      vim.tbl_map(function(comment)
        return { comment.code, comment.comment }
      end, context.get_review_comments(path))
    )
  end)

  it('finds the code again after the file is reloaded', function()
    comment_on(3, 'Rename this')
    wait_for_signs({ 3 })
    vim.fn.writefile({ 'zero', 'one', 'two', 'three', 'four', 'five' }, path)
    vim.cmd('silent edit!')
    wait_for_signs({ 4 })
  end)

  it('warns instead of opening the editor when the buffer has no file', function()
    vim.cmd.enew()
    local notify = stub(vim, 'notify')
    code_comments.add()
    notify:revert()
    assert.stub(open_input).was_not_called()
    assert.stub(notify).was_called()
  end)

  it('sends comments from before the session existed and removes them afterwards', function()
    comment_on(3, 'Rename this')
    wait_for_signs({ 3 })
    assert.equals(1, #messaging.capture_submission().context.review_comments)

    state.session.set_active({ id = 'later' })
    local submission = messaging.capture_submission()
    assert.equals('Rename this', submission.context.review_comments[1].comment)
    assert.is_true(context.has_review_comment_for_file(path))

    -- Context subscribers are notified by a millisecond timestamp.
    vim.wait(5)
    context.consume_attachments(submission.context)
    wait_for_signs({})
  end)

  it('survives starting a new session, unlike comments on a session diff', function()
    comment_on(3, 'Rename this')
    context.add_review_comment({
      id = 0,
      file = path,
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'one',
      comment = 'From the diff',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    })
    context.clear_selections()
    local remaining = context.get_review_comments()
    assert.equals(1, #remaining)
    assert.equals('Rename this', remaining[1].comment)
  end)

  it('keeps the reference in the draft of a hidden panel', function()
    local input_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { 'Please' })
    state.ui.set_windows({ input_buf = input_buf })
    comment_on(3, 'Rename this')
    local expected = { 'Please ' .. context.review_comment_reference(context.get_review_comments(path)[1].id) .. ' ' }
    assert.same(expected, vim.api.nvim_buf_get_lines(input_buf, 0, -1, false))
    assert.same(expected, state.input_content)
    vim.api.nvim_buf_delete(input_buf, { force = true })
  end)
end)
