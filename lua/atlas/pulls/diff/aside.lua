-- Local notes in an aside.nvim panel (https://github.com/guill/aside.nvim), an optional dependency.
--
-- The panel sits to the right of the content window and lines each note up with its code. The
-- notes store stays the source of truth: the panel's annotations are rebuilt from `session.notes`
-- on every render, and edits saved in the panel (`:w`) are written back to the store.
--
-- In the side-by-side layout the panel pads the head window to make room for tall notes; the same
-- rows are mirrored into the base window so the two diff sides stay row-aligned.

local notes = require("atlas.pulls.diff.notes")
local position = require("atlas.pulls.diff.position")

local M = {}

local namespace = vim.api.nvim_create_namespace("atlas_diff_aside_padding")

---@class AtlasDiffAsideState
---@field family string
---@field source_win integer
---@field win integer
---@field syncing boolean
---@field unsubscribe fun()[]
---@field group integer

---@return table|nil aside, string|nil err
function M.load()
	local ok, aside = pcall(require, "aside")
	if not ok then
		return nil, "aside.nvim is not installed"
	end
	if type(aside.refresh_aside) ~= "function" or type(aside.is_setup) ~= "function" then
		return nil, "aside.nvim is too old for Atlas; update it"
	end
	if not aside.is_setup() then
		aside.setup()
	end
	return aside, nil
end

---@param session AtlasDiffSession
---@return boolean
function M.active(session)
	local state = session.aside
	return state ~= nil and vim.api.nvim_win_is_valid(state.win) and vim.api.nvim_win_is_valid(state.source_win)
end

---@param note AtlasNote
---@param outdated boolean|nil
---@return string
local function title(note, outdated)
	local label = note.type:sub(1, 1):upper() .. note.type:sub(2)
	return outdated and (label .. " (outdated)") or label
end

---@param session AtlasDiffSession
---@param pads table<integer, integer>
---@param source_buf integer|nil
local function mirror_padding(session, pads, source_buf)
	local current = session.current
	if not current or not vim.api.nvim_buf_is_valid(current.left.buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(current.left.buf, namespace, 0, -1)
	if current.layout ~= "side-by-side" or source_buf ~= current.right.buf then
		return
	end
	local count = vim.api.nvim_buf_line_count(current.left.buf)
	for line, rows in pairs(pads) do
		local target, above = position.opposite_line(current.document, "RIGHT", line, count)
		local padding = {}
		for _ = 1, rows do
			padding[#padding + 1] = { { "", "Normal" } }
		end
		pcall(vim.api.nvim_buf_set_extmark, current.left.buf, namespace, target - 1, 0, {
			virt_lines = padding,
			virt_lines_above = above,
			virt_lines_leftcol = true,
		})
	end
end

-- Rebuild the family from the notes of the current file. Only annotations that differ are touched,
-- so an unchanged render leaves the panel (and any unsaved edits in it) alone.
---@param session AtlasDiffSession
---@param aside table
local function sync(session, aside)
	local state = session.aside --[[@as AtlasDiffAsideState]]
	local current = session.current
	local path = current
			and vim.api.nvim_buf_is_valid(current.right.buf)
			and vim.api.nvim_buf_get_name(current.right.buf)
		or ""

	local wanted = {}
	if path ~= "" then
		local visible, outdated = notes.visible(session)
		for _, note in ipairs(visible) do
			wanted[note.id] = {
				line = notes.anchor_line(note, current.document),
				title = title(note, outdated[note.id]),
				contents = note.body,
			}
		end
	end

	local here = {}
	if path ~= "" then
		for _, ann in ipairs(aside.get_annotations_by_file(path)) do
			if ann.family == state.family then
				here[ann.id] = true
			end
		end
	end

	state.syncing = true
	for _, ann in ipairs(aside.get_annotations_by_family(state.family)) do
		local id = ann.metadata and ann.metadata.note_id
		local want = here[ann.id] and id and wanted[id]
		if want and want.line == ann.start_line then
			if want.title ~= ann.title or want.contents ~= ann.contents then
				aside.update_annotation(ann.id, { title = want.title, contents = want.contents })
			end
			wanted[id] = nil
		else
			aside.delete_annotation(ann.id)
		end
	end
	for id, want in pairs(wanted) do
		aside.add_annotation({
			family = state.family,
			file = path,
			start_line = want.line,
			title = want.title,
			contents = want.contents,
			metadata = { note_id = id },
		})
	end
	state.syncing = false
end

-- Panel saves arrive as annotation events. Store writes happen right away; the re-render that
-- follows is scheduled so it does not rewrite annotations while aside is still committing a save.
---@param session AtlasDiffSession
---@param aside table
---@return fun()[]
local function subscribe(session, aside)
	local state = session.aside --[[@as AtlasDiffAsideState]]
	local function ours(annotation)
		return not state.syncing and annotation.family == state.family
	end
	local function later(fn)
		vim.schedule(function()
			if not session.closed then
				fn()
			end
		end)
	end
	return {
		aside.on("annotation_added", function(data)
			local ann = data.annotation
			if ours(ann) and not (ann.metadata and ann.metadata.note_id) then
				local line, body = ann.start_line, ann.contents
				later(function()
					notes.create(session, line, body)
				end)
			end
		end),
		aside.on("annotation_updated", function(data)
			local ann = data.annotation
			local id = ann.metadata and ann.metadata.note_id
			if ours(ann) and id then
				local body = ann.contents
				later(function()
					if vim.trim(body) == "" then
						return notes.remove(session, id)
					end
					for _, note in ipairs(session.notes) do
						if note.id == id and note.body ~= body then
							return notes.set_body(session, id, body)
						end
					end
					session:render()
				end)
			end
		end),
		aside.on("annotation_deleted", function(data)
			local ann = data.annotation
			local id = ann.metadata and ann.metadata.note_id
			if ours(ann) and id then
				later(function()
					notes.remove(session, id)
				end)
			end
		end),
	}
end

---@param session AtlasDiffSession
---@param source_win integer
---@param partner_win integer|nil Other side of a side-by-side diff; shares the width with `source_win`.
---@return boolean, string|nil
function M.open(session, source_win, partner_win)
	if M.active(session) then
		return true, nil
	end
	M.close(session)
	if not session.note_target then
		return false, "Local notes are not available for this diff"
	end
	local aside, err = M.load()
	if not aside then
		return false, err
	end
	local family = "atlas_notes_" .. tostring(session.id):gsub("[^%w_-]", "_")
	aside.ensure_family(family):configure({ ephemeral = true, display = "aside" })
	---@type AtlasDiffAsideState
	session.aside = {
		family = family,
		source_win = source_win,
		win = -1,
		syncing = false,
		unsubscribe = {},
		group = vim.api.nvim_create_augroup("AtlasDiffAside_" .. family, { clear = true }),
	}
	sync(session, aside)
	local win = aside.open_aside({
		family = family,
		win = source_win,
		on_padding = function(pads, source_buf)
			mirror_padding(session, pads, source_buf)
		end,
	})
	if not win then
		M.close(session)
		return false, "Unable to open the aside panel"
	end
	session.aside.win = win
	if partner_win and vim.api.nvim_win_is_valid(partner_win) then
		local total = vim.api.nvim_win_get_width(partner_win) + vim.api.nvim_win_get_width(source_win)
		vim.api.nvim_win_set_width(partner_win, math.floor(total / 2))
	end
	vim.api.nvim_set_option_value("winbar", "%#Normal# Local notes", { win = win, scope = "local" })
	session.aside.unsubscribe = subscribe(session, aside)
	-- Closing the panel by hand (:q) puts the notes back inline.
	vim.api.nvim_create_autocmd("WinClosed", {
		group = session.aside.group,
		pattern = tostring(win),
		once = true,
		callback = function()
			vim.schedule(function()
				if session.aside and session.aside.win == win then
					M.close(session)
					if not session.closed then
						session:render()
					end
				end
			end)
		end,
	})
	return true, nil
end

---@param session AtlasDiffSession
function M.close(session)
	local state = session.aside
	if not state then
		return
	end
	session.aside = nil
	for _, unsubscribe in ipairs(state.unsubscribe) do
		unsubscribe()
	end
	pcall(vim.api.nvim_del_augroup_by_id, state.group)
	local ok, aside = pcall(require, "aside")
	if ok then
		if vim.api.nvim_win_is_valid(state.win) then
			aside.close_aside(state.source_win)
		end
		for _, ann in ipairs(aside.get_annotations_by_family(state.family)) do
			aside.delete_annotation(ann.id)
		end
		aside.delete_family(state.family)
	end
	if session.current and vim.api.nvim_buf_is_valid(session.current.left.buf) then
		vim.api.nvim_buf_clear_namespace(session.current.left.buf, namespace, 0, -1)
	end
end

---@param session AtlasDiffSession
function M.render(session)
	if not M.active(session) then
		return
	end
	local aside = M.load()
	if not aside then
		return
	end
	sync(session, aside)
	aside.refresh_aside(session.aside.source_win)
end

return M
