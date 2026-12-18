-- Native PZ timed action: the vanilla progress bar is driven by real elapsed
-- time, and walking/running/ESC cancels the pending server-side transfer.
require "TimedActions/ISBaseTimedAction"

local TransferAction = ISBaseTimedAction:derive("KavalashStorageTransferAction")

function TransferAction:new(character, seconds, token, isCurrent, onStart, onFinish, onCancel)
    local o=ISBaseTimedAction.new(self, character)
    o.seconds=math.max(1,tonumber(seconds) or 10)
    o.token=token
    o.isCurrent=isCurrent
    o.onStart=onStart
    o.onFinish=onFinish
    o.onCancel=onCancel
    o.stopOnWalk=true
    o.stopOnRun=true
    o.stopOnAim=true
    o.forceProgressBar=true
    o.ignoreHandsWounds=true
    -- Do not allow the game's accelerated timed-action clock to finish
    -- before the server-authoritative real-time duration.
    o.maxTime=100000
    return o
end

function TransferAction:isValid()
    return self.isCurrent(self.token) == true
end

function TransferAction:start()
    self.startedMs=getTimestampMs()
    self.onStart(self.token)
end

function TransferAction:update()
    if not self.startedMs then return end
    local ratio=math.min(1,math.max(0,
        (getTimestampMs()-self.startedMs)/(self.seconds*1000)))
    if ratio>=1 then
        self:forceComplete()
    else
        -- B42 exposes setCurrentTime and setJobDelta on ISBaseTimedAction.
        -- Keep the visible vanilla bar aligned with the server timer.
        self:setCurrentTime(self.maxTime*ratio)
        self:setJobDelta(ratio)
    end
end

function TransferAction:stop()
    self.onCancel(self.token)
    ISBaseTimedAction.stop(self)
end

function TransferAction:forceCancel()
    self.onCancel(self.token)
end

function TransferAction:perform()
    self.onFinish(self.token)
    ISBaseTimedAction.perform(self)
end

return TransferAction
