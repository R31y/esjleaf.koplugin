-- All blocking work must enter via this adapter; scheduleIn alone is not async.
local Worker = {busy=false, generation=0}
local function failure(code, message) return nil, {code=code,message=message,retryable=false} end
function Worker.run(label, task, options)
    if Worker.busy then return failure("BUSY", "Another ESJ operation is running") end
    local Trapper = require("ui/trapper")
    if not Trapper:isWrapped() then
        return failure("WORKER_NOT_WRAPPED", "Run this operation inside Worker.start or Trapper.wrap")
    end
    local UIManager = require("ui/uimanager")
    local TrapWidget = require("ui/widget/trapwidget")
    Worker.busy = true
    local generation = Worker.generation
    -- Quiet work yields to the UI and replays the action which cancels it.
    -- Covers must never consume the user's first navigation tap.
    options = options or {}
    local widget = TrapWidget:new{text=not options.quiet and (label or "ESJReader") or nil,
        resend_event=options.quiet==true}
    Worker.widget = widget
    UIManager:show(widget)
    if not options.quiet then UIManager:forceRePaint() end
    local ok, completed, value, e = pcall(function()
        return Trapper:dismissableRunInSubprocess(function()
            local succeeded, result, task_error = pcall(task)
            if not succeeded then return nil, {code="WORKER_FAILED",message="The operation failed",retryable=false} end
            return result, task_error
        end, widget)
    end)
    UIManager:close(widget)
    Worker.widget, Worker.busy = nil, false
    if generation ~= Worker.generation or not completed then return failure("CANCELLED", "Operation cancelled") end
    if not ok then return failure("WORKER_FAILED", "The background worker failed") end
    return value, e
end
function Worker.start(label, task, done)
    if Worker.busy then return failure("BUSY", "Another ESJ operation is running") end
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local value, e = Worker.run(label, task)
        if done then done(value, e) end
    end)
    return true
end
function Worker.cancel()
    Worker.generation = Worker.generation + 1
    local widget = Worker.widget
    if widget and widget.dismiss_callback then widget.dismiss_callback() end
end
return Worker
