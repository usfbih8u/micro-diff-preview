VERSION = "0.1.0"

local micro = import("micro")
local config = import("micro/config")
local shell = import("micro/shell")
local go_filepath = import("path/filepath")

---@type string
local plugName = "diff_preview" -- NOTE: same name as in repo.json
---@module 'tooltip'
local TooltipModule = nil
---@type Tooltip?
local diffPreview = nil

local function log(...)
    -- micro.Log("["..plugName.."]", unpack(arg))
end

function init()
    local plugDirPath = config.ConfigDir .. "/plug/?.lua;"
    if package.path:find(plugDirPath, 1, true) == nil then
        package.path = plugDirPath .. package.path
    end

    local ok, module = pcall(require, 'micro-diff-preview.tooltip')
    if ok then -- Cloned as micro-diff-preview
        TooltipModule = module
    else -- Downloaded from Micro as diff_preview
        TooltipModule = require(plugName .. ".tooltip")
    end

    config.MakeCommand("diff-preview", DiffPreview, config.NoComplete)
end

---If the tooltip exists and is not closing, close it.
---@param from string The name of the caller function.
local function IfTooltipCloseIt(from)
    log("IfTooltipCloseIt from: ", from)
    if diffPreview and not diffPreview:IsClosing() then
        diffPreview = diffPreview:Close()
    end
end

--Needed if we are reloaded from another plugin.
function deinit()
    IfTooltipCloseIt("deinit")
end

local function Error(msg, ...)
    micro.InfoBar():Error(plugName .. ": " .. msg:format(unpack(arg)))
end

local function Message(msg, ...)
    micro.InfoBar():Message(plugName .. ": " .. msg:format(unpack(arg)))
end

---@class DiffStatus
---@field string         fun(): string  # String value of DiffStatus.
---@field value          fun(): integer # Integer value of DiffStatus.
---@field isUnchanged    fun(): boolean # Whether is DSUnchanged or not.
---@field isAdded        fun(): boolean # Whether is DSAdded or not.
---@field isModified     fun(): boolean # Whether is DSModified or not.
---@field isDeletedAbove fun(): boolean # Whether is DSDeletedAbove or not.

---DiffStatus class constructor
---@param status_value integer # A valid value for DiffStatus.
---@return DiffStatus
function newDiffStatus(status_value)
    -- Possible values of DiffStatus (micro/internal/buffer/buffer.go):
    local DiffStatus = { Unchanged = 0, Added = 1, Modified = 2, DeletedAbove = 3 }
    local DiffStatusStr = {
        [DiffStatus.Unchanged] = "DSUnchanged",
        [DiffStatus.Added]     = "DSAdded",
        [DiffStatus.Modified]  = "DSModified",
        [DiffStatus.DeletedAbove] = "DSDeletedAbove",
    }

    assert(DiffStatus.Unchanged <= status_value and status_value <= DiffStatus.DeletedAbove,
           "Invalid value for DiffStatus")
    local self = { value = status_value }

    local string         = function () return DiffStatusStr[self.value] end
    local value          = function () return self.value end
    local isUnchanged    = function () return self.value == DiffStatus.Unchanged    end
    local isAdded        = function () return self.value == DiffStatus.Added        end
    local isModified     = function () return self.value == DiffStatus.Modified     end
    local isDeletedAbove = function () return self.value == DiffStatus.DeletedAbove end

    ---@type DiffStatus
    return {
        isUnchanged = isUnchanged,
        isAdded = isAdded,
        isModified = isModified,
        isDeletedAbove = isDeletedAbove,
        value = value,
        string = string,
    }
end

---Counts the number of times that `substr` appears in `str`.
---@param str string
---@param substr string
function string.count(str, substr)
    return select(2, str:gsub(substr, ""))
end

---Show the preview for the current hunk.
---@param bp BufPane
---@param _ userdata?
function DiffPreview(bp, _)
    local buf = bp.Buf
    local absPath = buf.AbsPath

    -- NOTE: if is not saved on disk is not a file from a git repo
    if buf.Path == "" then
        Error("'%s' is not saved on the disk", absPath)
        return
    end

    -- check the line consulted has changes
    local line = bp.Cursor.Loc.Y
    local lineEditor = line + 1 -- lines start at 0
    local lineStatus = newDiffStatus(buf:DiffStatus(line))
    if lineStatus:isUnchanged() then
        Message("no change in line %d", lineEditor)
        return
    end
    Message("line %d: %s", lineEditor, lineStatus:string())

    -- calculate the begin of the hunk
    local hunkBegin = 0
    for i = line - 1, 0, -1 do
        if buf:DiffStatus(i) ~= lineStatus:value() then
            hunkBegin = i + 1 -- previous line was the beginning of the hunk
            break
        end
    end
    -- NOTE: 'DSDeletedAbove' needs the line above!
    if lineStatus:isDeletedAbove() then hunkBegin = hunkBegin - 1 end
    log("hunk_begin", hunkBegin)

    -- NOTE: `absPath` is always a regular file AND needs to be resolved always
    local resolvedPath, err = go_filepath.EvalSymlinks(absPath)
    if err then
        Error("could not evaluate symlinks for '%s': %s", absPath, err.Error())
        return
    end
    assert(go_filepath.IsAbs(resolvedPath),
        "`resolvedPath` should be absolute because it comes from an absolute path")

    -- Get the diff for the file (HEAD)
    local gitDir = go_filepath.Dir(resolvedPath)
    local diff
    -- NOTE: `RunCommand` splits its string with shellquote, so pass each
    -- argument separately.
    diff, err = shell.ExecCommand(
        "git", "-C", gitDir, "diff", "--unified=0", "HEAD", "--", resolvedPath
    )
    if err then
        Error("could not get the diff for '%s': %s", resolvedPath, err:Error())
        return
    end
    if diff == "" then Error("diff is empty"); return end
    log("diff", diff)

    --
    -- Get the hunk from the diff
    --
    -- find hunk (NOTE: you have to check the last number, the current state)
    local regex = "@@ %-%d+,?%d* %+" .. tostring(hunkBegin + 1) -- +1 translate to editor lines
    local idx = diff:find(regex)
    if not idx then
        Error("hunk not found at line %d, for %s", hunkBegin + 1, lineStatus:string())
        return
    end

    -- find end of line for the hunk label
    idx = diff:find("\n", idx, true)
    local begin = idx + 1 --skip newline
    -- find begin next hunk (end of our hunk)
    idx = diff:find("@@ -", idx, true)
    local isLastHunk = idx == nil
    local ending = not isLastHunk
                 and idx - 2 --step back first char of the label and the last newline
                 or nil -- end of diff

    local hunk = diff:sub(begin, ending)
    log(("hunk '%s'"):format(hunk))

    --
    -- Display the hunk in the tooltip
    --
    local maxHeight = hunk:count("\n")
    log("maxHeight", maxHeight)
    local padding = 6 --use an even number
    local x, y, w, h = TooltipModule.FitAroundLocation(
        bp, -bp.Cursor.Loc,
        TooltipModule.Screen().Width() - padding,
        maxHeight + 2, --space for statusline, and the last newline removed in hunk
        false--[[respectBufferBounds]]
    )

    diffPreview = TooltipModule.Tooltip.new(plugName, hunk, x, y, w, h, {
        ["ruler"] = false,
        ["filetype"] = "patch",
        ["softwrap"] = false,
        ["eofnewline"] = false,
        ["diffgutter"] = false,
        ["statusline"] = true,
        ["colorcolumn"] = 0,
        ["hltrailingws"] = false,
        ["diff"] = false,
    })
end

-------------------------------------------------------------------------------
--      MICRO EVENT CALLBACKS
-- NOTE: This has been copied from `gutter_message` with some changes.
-------------------------------------------------------------------------------

---In case DiffPrevious is executed inside the tooltip we manually close the
---tooltip, go to the previous diff and execute the plugin again.
---@param bp BufPane
---@return boolean `false` to cancel the action, `true` to continue
function preDiffPrevious(bp)
    if diffPreview and diffPreview:IsTooltip(bp) then
        local origin = diffPreview.origin
        IfTooltipCloseIt("preDiffPrevious")
        if not origin:DiffPrevious() then
            Message("No previous diff")
            origin:CursorStart()
        else
            DiffPreview(origin)
        end
        return false
    end
    return true
end

---Same logic as `preDiffPrevious()`.
---@param bp BufPane
---@return boolean `false` to cancel the action, `true` to continue
function preDiffNext(bp)
    if diffPreview and diffPreview:IsTooltip(bp) then
        local origin = diffPreview.origin
        IfTooltipCloseIt("preDiffNext")
        if not origin:DiffNext() then
            Message("No next diff")
            origin:CursorEnd()
        else
            DiffPreview(origin)
        end
        return false
    end
    return true
end

---If we are quitting the tooltip's BufPane, we intercept Quit() and use Tooltip:Close().
---@param bp BufPane
---@return boolean `true` if the Quit action should proceed, `false` otherwise.
function preQuit(bp)
    if not bp then return true end
    if not diffPreview or diffPreview:IsClosing() then
        return true -- Continue
    end

    if diffPreview:IsTooltip(bp) then
        diffPreview = diffPreview:Close()
        return false -- Cancel
    end
    return true
end

-- NOTE: MouseWheel*() do not have any effect.
-- NOTE: Mouse scroll does not work inside the tooltip. This is likely due to
-- the tree node and being over a BufPane with a higher "priority" index, which
-- is the one that receives the scroll events.

function onScrollUp(_)   IfTooltipCloseIt("onScrollUp") end
function onScrollDown(_) IfTooltipCloseIt("onScrollDown") end

--Close the tooltip when entering Shell/Command mode (inside InfoBar) or ESC.

function onShellMode(_)   IfTooltipCloseIt("onShellMode") end
function onCommandMode(_) IfTooltipCloseIt("onCommandMode") end
function onEscape(_)      IfTooltipCloseIt("onEscape") end

---Close the tooltip before adding a Tab. It seems that I cannot catch the events
---with `onAnyEvent`. Do not reset the plugin; this will occur in other actions.
function preAddTab(_) IfTooltipCloseIt("preAddTab"); return true end

--Reset the plugin when the BufPane is changed (tabs or splits). If the buffer is
--replaced, we need to save it to run the linter, so the plugin will be reset as well.

function prePreviousTab(_)   IfTooltipCloseIt("prePreviousTab") end
function preNextTab(_)       IfTooltipCloseIt("preNextTab") end
function preNextSplit(_)     IfTooltipCloseIt("preNextSplit") end
function prePreviousSplit(_) IfTooltipCloseIt("prePreviousSplit") end
function preUnsplit(_)       IfTooltipCloseIt("preUnsplit") end

---NOTE: This is mandatory to handle; otherwise, the Vsplit will be created
---inside the Tooltip, resulting in an Hsplit. `onAnyEvent()` catches this too late.
---@param bp BufPane
function preVSplit(bp)
    if diffPreview and diffPreview:IsTooltip(bp) then
        IfTooltipCloseIt("preVSplit");
        return false -- NOTE: true here crashes micro
    end
    return true
end

---@param bp BufPane
function preHSplit(bp)
    if diffPreview and diffPreview:IsTooltip(bp) then
        IfTooltipCloseIt("preHSplit");
        return false -- NOTE: true here crashes micro
    end
    return true
end

---Reset the plugin when the buffer is opened and it is not a tooltip or a new one.
---@param buf Buffer
function onBufferOpen(buf)
    local bufName = buf:GetName()
    if bufName ~= plugName and bufName ~= "No name" then
        IfTooltipCloseIt("onBufferOpen")
    end
end

-- I can not detect `RunInteractiveShell` nor Screen termination...
-- but I can detect executed actions for `command:` and `command-edit:` with
-- pre()` because the name asigned to is an empty string ;)
-- NOTE: the redraw of the tooltip has beend remove because this is always
-- triggered when a command is called, so we cannot reuse anymore the BufPane
-- between calls.
function pre(_) IfTooltipCloseIt("pre") end

function preMousePress(_, _)
    if diffPreview and not diffPreview:IsClosing() then
        diffPreview = diffPreview:Close()
        return false
    end
    return true
end

function preMouseMultiCursor(_, _)
    if diffPreview and not diffPreview:IsClosing() then
        diffPreview = diffPreview:Close()
        return false
    end
    return true
end
