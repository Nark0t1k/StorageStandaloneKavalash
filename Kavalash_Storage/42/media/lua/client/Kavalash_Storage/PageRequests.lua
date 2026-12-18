-- Coalesce typing while one request is outstanding. An obsolete response must
-- release its slot, but must never replace a newer filter/search on screen.
local Requests = {}
Requests.__index=Requests
function Requests.new() return setmetatable({version=0},Requests) end
function Requests:queue(now,delay)
    self.version=self.version+1
    self.due=now+(delay or 0)
end
function Requests:ready(now) return not self.flight and self.due and now>=self.due end
function Requests:sent(id,now)
    self.flight={id=id,version=self.version,at=now}
    self.due=nil
end
function Requests:receive(id)
    local f=self.flight
    if not f or f.id~=tonumber(id) then return false end
    self.flight=nil
    return f.version==self.version
end
function Requests:expired(now,timeout)
    if self.flight and now-self.flight.at>timeout then self.flight=nil;return true end
    return false
end
function Requests:pending() return self.flight~=nil or self.due~=nil end
return Requests
