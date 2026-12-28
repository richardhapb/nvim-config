-- HeraMty — edit your HeraMty notes directly from Neovim over the HTTP API.
--
-- Notes open as `acwrite` scratch buffers named `heramty://<id>/<slug>.md`;
-- plain `:w` PUTs them back (honouring the optimistic lock). Navigation is an
-- fzf-lua picker that fuzzy-matches over every note's `wall/board — title`
-- label; the previewed note's content is fetched lazily. `[[…]]` wiki-links
-- follow with <CR>, mirroring the web UI's scoped resolution.
--
-- `GET /notes` is keyset-paginated and metadata-only by default, so the index
-- walks the `next_cursor` (see fetch_all_notes) to gather every note's
-- metadata, and content is fetched per-id on demand (preview / open).
--
-- Auth: `HERAMTY_API_KEY` (an `hmt_live_…` key) from the environment — add it
-- to the `envs` table in `.env.lua`. Base URL defaults to the hosted instance
-- and is overridable with `HERAMTY_URL`.
--
-- Images: attachment links (`![…](/api/attachments/<id>/download)`) render
-- inline below their line via plugin.heramty_image; `<leader>np` pastes the
-- clipboard image as a new attachment. See that module for the protocol
-- details and terminal requirements.

local M = {}

local fzf = require('fzf-lua')
local image = require('plugin.heramty_image')

M.config = {
  url = 'https://heramty.richardhapb.com',
  key_env = 'HERAMTY_API_KEY',
  keymaps = true,
  -- Inline image rendering (see plugin/heramty_image.lua).
  images = { enabled = true, max_cols = 60, max_rows = 24 },
}

-- Session cache: { notes = Note[], walls = Wall[], boards = { [board_id] = Loc } }
-- where Loc = { board_id, board_name, wall_id, wall_name }. Busted on any write.
M.cache = { index = nil }

local LEVELS = vim.log.levels
local DAILY_BOARD = "dde4e100-0980-4e59-9647-860055848327"
local INBOX_BOARD = "f1dfdcb2-e4ae-4f5c-a05f-e6f16c93905c"
local LISTS_BOARD = "5949751d-c2c9-4470-8be8-e26f5e65086a"

local function notify(msg, level)
  vim.notify(msg, level or LEVELS.INFO, { title = 'HeraMty' })
end

---@return string?
local function get_key()
  local k = vim.env[M.config.key_env]
  if not k or k == '' then
    notify(('Set %s in .env.lua'):format(M.config.key_env), LEVELS.ERROR)
    return nil
  end
  return k
end

---Slugify a title for the cosmetic part of a buffer name.
---@param s string
---@return string
local function slugify(s)
  local out = (s or ''):lower():gsub('[^%w]+', '-'):gsub('^-+', ''):gsub('-+$', '')
  return out == '' and 'note' or out
end

---@return string uuid v4
local function uuid()
  return (('xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'):gsub('[xy]', function(c)
    local v = (c == 'x') and math.random(0, 15) or math.random(8, 11)
    return string.format('%x', v)
  end))
end

local WRITE_METHODS = { POST = true, PUT = true, PATCH = true, DELETE = true }

---Async HTTP call against /api/v1. cb(err, data, status, raw).
---@param method string
---@param path string  e.g. "/notes/123"
---@param opts table?  { body = table?, query = string?, form = { path, mime, filename }?, _retried = boolean? }
---@param cb fun(err: string?, data: any, status: integer?, raw: string?)
local function api(method, path, opts, cb)
  opts = opts or {}
  local key = get_key()
  if not key then return cb('no api key') end

  local url = M.config.url .. '/api/v1' .. path
  if opts.query then url = url .. '?' .. opts.query end

  local args = {
    'curl', '-sS', '-X', method, url,
    '-H', 'Authorization: Bearer ' .. key,
    '-w', '\n%{http_code}',
  }
  if WRITE_METHODS[method] then
    vim.list_extend(args, { '-H', 'Idempotency-Key: ' .. uuid() })
  end
  local stdin = nil
  if opts.body then
    stdin = vim.json.encode(opts.body)
    vim.list_extend(args, {
      '-H', 'Content-Type: application/json',
      '--data-binary', '@-',
    })
  elseif opts.form then
    -- Multipart file upload (attachments endpoint).
    vim.list_extend(args, {
      '-F', ('file=@%s;type=%s;filename=%s')
        :format(opts.form.path, opts.form.mime, opts.form.filename),
    })
  end

  vim.system(args, { text = true, stdin = stdin }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        return cb('curl failed: ' .. vim.trim(result.stderr or ''))
      end

      local out = result.stdout or ''
      local body, code = out:match('^(.*)\n(%d+)%s*$')
      local status = tonumber(code)
      if not status then
        return cb('malformed response')
      end

      -- Honour rate limiting: back off once, then give up.
      if status == 429 and not opts._retried then
        opts._retried = true
        vim.defer_fn(function() api(method, path, opts, cb) end, 1000)
        return
      end

      local data = nil
      if body and body ~= '' then
        local ok, decoded = pcall(vim.json.decode, body)
        if ok then data = decoded end
      end

      if status >= 200 and status < 300 then
        return cb(nil, data, status, body)
      end
      cb(('HTTP %d'):format(status), data, status, body)
    end)
  end)
end

---Percent-encode a query-parameter value (RFC 3986 unreserved set kept).
---`vim.uri_encode` leaves `+ / =` untouched, which corrupts base64 cursors.
---@param s string
---@return string
local function urlencode(s)
  return (s:gsub('[^%w%-._~]', function(c)
    return string.format('%%%02X', string.byte(c))
  end))
end

---Build the query string for a `GET /notes` page (keyset pagination).
---@param opts { limit: integer?, after: string?, include_content: boolean? }
---@return string
local function notes_query(opts)
  local parts = { 'limit=' .. (opts.limit or 200) }
  if opts.include_content then table.insert(parts, 'include_content=true') end
  if opts.after and opts.after ~= vim.NIL and opts.after ~= '' then
    table.insert(parts, 'after=' .. urlencode(opts.after))
  end
  return table.concat(parts, '&')
end
M._notes_query = notes_query

---Walk the whole `/notes` list by following the keyset cursor. Metadata-only
---unless `include_content` is set. Delivers the merged array, or nil on error.
---@param include_content boolean
---@param cb fun(notes: table[]?)
local function fetch_all_notes(include_content, cb)
  local acc = {}
  local function page(after)
    api('GET', '/notes',
      { query = notes_query({ after = after, include_content = include_content }) },
      function(err, data)
        if err or type(data) ~= 'table' or type(data.notes) ~= 'table' then
          return cb(nil)
        end
        vim.list_extend(acc, data.notes)
        local nc = data.next_cursor
        if nc and nc ~= vim.NIL and nc ~= '' then
          page(nc)
        else
          cb(acc)
        end
      end)
  end
  page(nil)
end
M._fetch_all_notes = fetch_all_notes

---Build (or return cached) the note list + board→location index.
---@param cb fun(index: table)
local function build_index(cb)
  if M.cache.index then return cb(M.cache.index) end

  api('GET', '/walls', {}, function(err, walls)
    if err or type(walls) ~= 'table' then
      return notify('Failed to list walls: ' .. (err or '?'), LEVELS.ERROR)
    end

    local boards = {}

    local function finish()
      -- Metadata only: the index just resolves ids/titles for wiki-links; the
      -- picker fetches content itself, note buffers fetch per-id.
      fetch_all_notes(false, function(notes)
        if not notes then
          return notify('Failed to list notes', LEVELS.ERROR)
        end
        M.cache.index = { notes = notes, walls = walls, boards = boards }
        cb(M.cache.index)
      end)
    end

    if #walls == 0 then return finish() end

    local pending = #walls
    for _, w in ipairs(walls) do
      api('GET', '/walls/' .. w.id .. '/boards', {}, function(e, bs)
        if not e and type(bs) == 'table' then
          for _, b in ipairs(bs) do
            boards[b.id] = {
              board_id = b.id,
              board_name = b.name,
              wall_id = w.id,
              wall_name = w.name,
            }
          end
        end
        pending = pending - 1
        if pending == 0 then finish() end
      end)
    end
  end)
end

local function bust_cache()
  M.cache.index = nil
end

-- ── buffers ────────────────────────────────────────────────────────────────

---Find an existing buffer already holding this note.
---@param id string
---@return integer?
local function buf_for_note(id)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) and vim.b[b].heramty_note_id == id then
      return b
    end
  end
  return nil
end

---@param buf integer
---@return boolean
local function is_note_buf(buf)
  return vim.b[buf].heramty_note_id ~= nil
end

local function require_note_buf()
  local buf = vim.api.nvim_get_current_buf()
  if not is_note_buf(buf) then
    notify('Not a HeraMty note buffer', LEVELS.WARN)
    return nil
  end
  return buf
end

---Render a note into a reusable `heramty://` buffer and switch to it.
---@param note table  { id, title, content, board_id, updated_at }
local function render_note(note)
  local existing = buf_for_note(note.id)
  local buf = existing or vim.api.nvim_create_buf(true, false)

  if not existing then
    local name = ('heramty://%s/%s.md'):format(note.id, slugify(note.title))
    pcall(vim.api.nvim_buf_set_name, buf, name)
    vim.bo[buf].buftype = 'acwrite'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'markdown'

    vim.api.nvim_create_autocmd('BufWriteCmd', {
      buffer = buf,
      callback = function() M.save(buf) end,
    })

    -- Follow `[[…]]` wiki-links from inside the note.
    vim.keymap.set('n', '<CR>', M.follow_link,
      { buffer = buf, silent = true, desc = 'HeraMty: follow wiki-link' })
    vim.keymap.set('n', 'gf', M.follow_link,
      { buffer = buf, silent = true, desc = 'HeraMty: follow wiki-link' })
    vim.keymap.set('n', '<leader>np', image.paste,
      { buffer = buf, silent = true, desc = 'HeraMty: paste image from clipboard' })
  end

  local lines = vim.split(note.content or '', '\n', { plain = true })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  vim.b[buf].heramty_note_id = note.id
  vim.b[buf].heramty_title = note.title
  vim.b[buf].heramty_updated_at = note.updated_at
  vim.b[buf].heramty_board_id = note.board_id
  local loc = M.cache.index and M.cache.index.boards[note.board_id]
  vim.b[buf].heramty_wall_id = loc and loc.wall_id or nil

  vim.api.nvim_set_current_buf(buf)
  vim.opt_local.wrap = true
  vim.bo[buf].modified = false
  image.render(buf)
end

---@param id string
function M.open_note(id)
  local existing = buf_for_note(id)
  if existing then
    return vim.api.nvim_set_current_buf(existing)
  end
  api('GET', '/notes/' .. id, {}, function(err, note)
    if err or not note then
      return notify('Failed to open note: ' .. (err or '?'), LEVELS.ERROR)
    end
    render_note(note)
  end)
end

-- ── save (BufWriteCmd) ───────────────────────────────────────────────────────

---@param buf integer
function M.save(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  local id = vim.b[buf].heramty_note_id
  if not id then return end

  local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
  local body = {
    title = vim.b[buf].heramty_title,
    content = content,
    updated_at = vim.b[buf].heramty_updated_at,
  }

  api('PUT', '/notes/' .. id, { body = body }, function(err, note, status, raw)
    if not err and note then
      vim.b[buf].heramty_updated_at = note.updated_at
      vim.bo[buf].modified = false
      bust_cache()
      -- Picks up attachment links typed/edited by hand since the last render.
      image.render(buf)
      return notify('Saved')
    end
    -- Optimistic-lock conflict: the server returns 500 "Conflicted note".
    if status == 500 and raw and raw:find('Conflict') then
      return notify(
        'Conflict: note changed on the server. Run :HeramtyDiff to merge, then :w again.',
        LEVELS.ERROR)
    end
    notify('Save failed: ' .. (err or '?'), LEVELS.ERROR)
  end)
end

---Open the server's current version in a diff split so the conflict can be
---merged by hand. Refreshes the buffer's `updated_at` so the next `:w` lands.
function M.diff()
  local buf = require_note_buf()
  if not buf then return end
  local id = vim.b[buf].heramty_note_id

  api('GET', '/notes/' .. id, {}, function(err, note)
    if err or not note then
      return notify('Failed to fetch server version: ' .. (err or '?'), LEVELS.ERROR)
    end

    vim.api.nvim_set_current_buf(buf)
    vim.cmd('diffthis')

    local sbuf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, sbuf, ('heramty://%s/server'):format(id))
    vim.bo[sbuf].buftype = 'nofile'
    vim.bo[sbuf].filetype = 'markdown'
    vim.api.nvim_buf_set_lines(sbuf, 0, -1, false,
      vim.split(note.content or '', '\n', { plain = true }))

    vim.cmd('vsplit')
    vim.api.nvim_set_current_buf(sbuf)
    vim.cmd('diffthis')

    -- Adopt the server's timestamp so a subsequent save isn't rejected again.
    vim.b[buf].heramty_updated_at = note.updated_at
    notify('Server version on the right. Merge into the left buffer, then :w.')
  end)
end

-- ── pickers ──────────────────────────────────────────────────────────────────

local function extract_key(line)
  return line and line:match('\t([^\t]+)$') or nil
end

---Open the note picker: fzf fuzzy-matches over `wall/board — title` labels
---(all notes, metadata only). Note content is fetched lazily — only when a
---note is previewed — and cached for the session.
function M.pick_notes()
  build_index(function(index)
    if #index.notes == 0 then
      return notify('No notes yet — :HeramtyNew to create one', LEVELS.WARN)
    end
    local entries = {}
    for _, n in ipairs(index.notes) do
      local loc = index.boards[n.board_id]
      local label = ('%s/%s — %s'):format(
        loc and loc.wall_name or '?',
        loc and loc.board_name or '?',
        n.title)
      table.insert(entries, label .. '\t' .. n.id)
    end

    -- Lazy markdown previewer: fetch the note's content the first time it is
    -- previewed (the list holds metadata only), then cache it by id for the
    -- rest of the session. Degrades gracefully if the previewer API is
    -- unavailable on this fzf-lua version.
    local content_cache = {}
    local previewer
    local ok_b, builtin = pcall(require, 'fzf-lua.previewer.builtin')
    if ok_b then
      local Note = builtin.base:extend()
      function Note:new(o, o2, win)
        Note.super.new(self, o, o2, win)
        setmetatable(self, Note)
        return self
      end

      function Note:populate_preview_buf(entry_str)
        local id = extract_key(entry_str)
        local buf = self:get_tmp_buffer()
        vim.bo[buf].filetype = 'markdown'

        local function fill(content)
          if not vim.api.nvim_buf_is_valid(buf) then return end
          vim.api.nvim_buf_set_lines(buf, 0, -1, false,
            vim.split(content or '', '\n', { plain = true }))
          pcall(function() self.win:update_preview_scrollbar() end)
        end

        if content_cache[id] then
          fill(content_cache[id])
        else
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'Loading…' })
          api('GET', '/notes/' .. id, {}, function(err, note)
            if not err and note then
              content_cache[id] = note.content or ''
              fill(content_cache[id])
            end
          end)
        end
        self:set_preview_buf(buf)
      end

      function Note:gen_winopts()
        return vim.tbl_extend('keep', { wrap = true, number = false }, self.winopts)
      end

      previewer = Note
    end

    fzf.fzf_exec(entries, {
      prompt = 'HeraMty> ',
      previewer = previewer,
      fzf_opts = {
        ['--delimiter'] = '\t',
        ['--with-nth'] = '{1}',
      },
      actions = {
        ['default'] = function(selected)
          local id = extract_key(selected[1])
          if id then M.open_note(id) end
        end,
      },
    })
  end)
end

---Pick a board (drill-down), then call cb(board_id).
---@param cb fun(board_id: string)
local function pick_board(cb)
  build_index(function(index)
    local entries = {}
    for _, loc in pairs(index.boards) do
      table.insert(entries, ('%s/%s'):format(loc.wall_name, loc.board_name) .. '\t' .. loc.board_id)
    end
    table.sort(entries)
    if #entries == 0 then
      return notify('No boards found', LEVELS.WARN)
    end
    fzf.fzf_exec(entries, {
      prompt = 'Board> ',
      fzf_opts = { ['--delimiter'] = '\t', ['--with-nth'] = '{1}' },
      actions = {
        ['default'] = function(selected)
          local id = extract_key(selected[1])
          if id then cb(id) end
        end,
      },
    })
  end)
end

-- ── write commands ────────────────────────────────────────────────────────────

---@param board_id string?  nil ⇒ Inbox
---@param title string?
local function create_note(board_id, title)
  title = title and vim.trim(title) or ''
  if title == '' then
    title = vim.trim(vim.fn.input('Title: '))
    title = title:gsub("%%date%%", os.date("%Y-%m-%d"))
  end
  if title == '' then return end

  local body = { title = title, content = '' }
  if board_id then body.board_id = board_id end

  api('POST', '/notes', { body = body }, function(err, note)
    if err or not note then
      return notify('Create failed: ' .. (err or '?'), LEVELS.ERROR)
    end
    bust_cache()
    render_note(note)
    notify('Created "' .. note.title .. '"')
  end)
end

---Find a note by title within a board. Async: the result is delivered to `cb`.
---@param board string
---@param note_title string
---@param cb fun(note_id: string?)
function M.search_note(board, note_title, cb)
  api("GET", "/boards/" .. board .. "/notes", {}, function(err, notes)
    if err or type(notes) ~= 'table' then
      notify("Error retrieving notes for the board: " .. (err or '?'), LEVELS.ERROR)
      return cb(nil)
    end

    for _, note in ipairs(notes) do
      if note.title == note_title then
        return cb(note.id)
      end
    end
    cb(nil)
  end)
end

---@param bang boolean  pick a board first instead of dropping into Inbox
---@param title string?
function M.new_note(bang, title)
  if bang then
    pick_board(function(board_id) create_note(board_id, title) end)
  else
    create_note(nil, title)
  end
end

---@param board_id string
---@param title string
local function open_or_create(board_id, title)
  M.search_note(board_id, title, function(note_id)
    if note_id then
      notify('Loaded "' .. title .. '"')
      M.open_note(note_id)
    else
      create_note(board_id, title)
    end
  end)
end

---Create or open daily note
function M.daily_note()
  open_or_create(DAILY_BOARD, os.date("%Y-%m-%d"))
end

---Create or open today's notes in Inbox
function M.today_notes()
  open_or_create(INBOX_BOARD, os.date("%Y-%m-%d") .. "-notes")
end

---Open groceries note
function M.groceries_note()
  M.search_note(LISTS_BOARD, "Groceries", function(daily_note)
    if daily_note then
      notify('Loaded "Groceries"')
      M.open_note(daily_note)
    else
      notify('Note not found', LEVELS.ERROR)
    end
  end)
end

function M.rename()
  local buf = require_note_buf()
  if not buf then return end
  local id = vim.b[buf].heramty_note_id
  local new = vim.trim(vim.fn.input('New title: ', vim.b[buf].heramty_title or ''))
  if new == '' then return end
  vim.b[buf].heramty_title = new
  pcall(vim.api.nvim_buf_set_name, buf, ('heramty://%s/%s.md'):format(id, slugify(new)))
  M.save(buf)
end

function M.move()
  local buf = require_note_buf()
  if not buf then return end
  local id = vim.b[buf].heramty_note_id
  pick_board(function(board_id)
    api('PATCH', '/notes/' .. id .. '/move', { body = { board_id = board_id } }, function(err)
      if err then
        return notify('Move failed: ' .. err, LEVELS.ERROR)
      end
      vim.b[buf].heramty_board_id = board_id
      local loc = M.cache.index and M.cache.index.boards[board_id]
      vim.b[buf].heramty_wall_id = loc and loc.wall_id or nil
      bust_cache()
      notify('Moved')
    end)
  end)
end

function M.delete()
  local buf = require_note_buf()
  if not buf then return end
  local id = vim.b[buf].heramty_note_id
  if vim.fn.confirm('Delete this note?', '&Yes\n&No', 2) ~= 1 then return end
  api('DELETE', '/notes/' .. id, {}, function(err)
    if err then
      return notify('Delete failed: ' .. err, LEVELS.ERROR)
    end
    bust_cache()
    vim.api.nvim_buf_delete(buf, { force = true })
    notify('Deleted')
  end)
end

---Re-fetch a single open note buffer's content from the server, in place.
---Skips buffers with unsaved changes so local edits are never clobbered,
---unless `force` is set, in which case local edits are discarded.
---@param buf integer
---@param force boolean
---@param cb fun(reloaded: boolean)
local function reload_buf(buf, force, cb)
  local id = vim.b[buf].heramty_note_id
  if not id then return cb(false) end
  if vim.bo[buf].modified and not force then
    notify('Skipped unsaved note "' .. (vim.b[buf].heramty_title or id) .. '"', LEVELS.WARN)
    return cb(false)
  end
  api('GET', '/notes/' .. id, {}, function(err, note)
    if err or not note then return cb(false) end
    local lines = vim.split(note.content or '', '\n', { plain = true })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.b[buf].heramty_title = note.title
    vim.b[buf].heramty_updated_at = note.updated_at
    vim.b[buf].heramty_board_id = note.board_id
    local loc = M.cache.index and M.cache.index.boards[note.board_id]
    vim.b[buf].heramty_wall_id = loc and loc.wall_id or nil
    vim.bo[buf].modified = false
    image.render(buf)
    cb(true)
  end)
end

---Rebuild the cached index, then re-fetch every open note buffer from the
---server. Buffers with unsaved changes are left untouched unless `force`
---is set (`:HeramtyRefresh!`), which discards local edits.
---@param force boolean?
function M.refresh(force)
  bust_cache()
  build_index(function()
    local bufs = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and is_note_buf(b) then
        table.insert(bufs, b)
      end
    end

    if #bufs == 0 then return notify('Refreshed') end

    local pending = #bufs
    local reloaded = 0
    for _, b in ipairs(bufs) do
      reload_buf(b, force or false, function(ok)
        if ok then reloaded = reloaded + 1 end
        pending = pending - 1
        if pending == 0 then
          notify(('Refreshed (%d/%d note%s)'):format(
            reloaded, #bufs, #bufs == 1 and '' or 's'))
        end
      end)
    end
  end)
end

-- ── wiki-links ───────────────────────────────────────────────────────────────

---Return the inner text of the `[[…]]` link under the cursor, if any.
---@return string?
local function link_under_cursor()
  local line = vim.api.nvim_get_current_line()
  local col = vim.fn.col('.')
  local init = 1
  while true do
    local s, e, inner = line:find('%[%[([^%[%]\n]+)%]%]', init)
    if not s then return nil end
    if col >= s and col <= e then return inner end
    init = e + 1
  end
end

---Follow a `[[…]]` link, mirroring the web UI: segments read right-to-left
---(note, board, wall), case-insensitive, first match wins, omitted segments
---fall back to the current note's board/wall.
function M.follow_link()
  local inner = link_under_cursor()
  if not inner then
    notify('No [[wiki-link]] under the cursor', LEVELS.WARN)
    return
  end

  local cur_board = vim.b.heramty_board_id
  local cur_wall = vim.b.heramty_wall_id

  local parts = {}
  for _, p in ipairs(vim.split(inner, '/', { plain = true })) do
    p = vim.trim(p)
    if p ~= '' then table.insert(parts, p) end
  end
  if #parts == 0 then return end

  local note_name = parts[#parts]
  local board_name = parts[#parts - 1]
  local wall_name = parts[#parts - 2]

  local function ci_eq(a, b) return a:lower() == b:lower() end

  build_index(function(index)
    local wall_id = cur_wall
    if wall_name then
      wall_id = nil
      for _, w in ipairs(index.walls) do
        if ci_eq(w.name, wall_name) then
          wall_id = w.id
          break
        end
      end
      if not wall_id then return notify('Wall "' .. wall_name .. '" not found', LEVELS.WARN) end
    end
    if not wall_id then return notify('No wall to resolve link', LEVELS.WARN) end

    local board_id = cur_board
    if board_name then
      board_id = nil
      for _, loc in pairs(index.boards) do
        if loc.wall_id == wall_id and ci_eq(loc.board_name, board_name) then
          board_id = loc.board_id
          break
        end
      end
      if not board_id then return notify('Board "' .. board_name .. '" not found', LEVELS.WARN) end
    end
    if not board_id then return notify('No board to resolve link', LEVELS.WARN) end

    for _, n in ipairs(index.notes) do
      if n.board_id == board_id and ci_eq(n.title, note_name) then
        return M.open_note(n.id)
      end
    end
    notify('Note "' .. note_name .. '" not found', LEVELS.WARN)
  end)
end

-- ── setup ──────────────────────────────────────────────────────────────────

function M.setup(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
  pcall(math.randomseed, os.time())

  image.setup({ api = api, get_key = get_key, config = M.config })

  local cmd = vim.api.nvim_create_user_command
  cmd('Heramty', function() M.pick_notes() end, { desc = 'HeraMty: open note picker' })
  cmd('HeramtyNew', function(a) M.new_note(a.bang, a.args) end,
    { nargs = '?', bang = true, desc = 'HeraMty: new note (! to pick a board)' })
  cmd('HeramtyToday', function() M.today_notes() end,
    { desc = "HeraMty: open or create today's notes" })
  cmd('HeramtyRename', function() M.rename() end, { desc = 'HeraMty: rename note' })
  cmd('HeramtyMove', function() M.move() end, { desc = 'HeraMty: move note to a board' })
  cmd('HeramtyDelete', function() M.delete() end, { desc = 'HeraMty: delete note' })
  cmd('HeramtyDiff', function() M.diff() end, { desc = 'HeraMty: diff against server version' })
  cmd('HeramtyRefresh', function(a) M.refresh(a.bang) end,
    { bang = true, desc = 'HeraMty: refresh cached note list and reload open notes (! discards unsaved edits)' })
  cmd('HeramtyPasteImage', function() image.paste() end,
    { desc = 'HeraMty: paste clipboard image as an attachment' })
  cmd('HeramtyImages', function(a)
    if a.bang then
      image.toggle()
    else
      image.render(vim.api.nvim_get_current_buf())
    end
  end, { bang = true, desc = 'HeraMty: re-render note images (! toggles rendering)' })

  if M.config.keymaps then
    vim.keymap.set('n', '<leader>nf', M.pick_notes, { silent = true, desc = 'HeraMty notes' })
    vim.keymap.set('n', '<leader>nn', function() M.new_note(false) end,
      { silent = true, desc = 'HeraMty new note' })
    vim.keymap.set('n', '<leader>nd', M.daily_note, { silent = true, desc = 'HeraMty daily note' })
    vim.keymap.set('n', '<leader>ng', M.groceries_note, { silent = true, desc = 'HeraMty groceries note' })
  end
end

return M
