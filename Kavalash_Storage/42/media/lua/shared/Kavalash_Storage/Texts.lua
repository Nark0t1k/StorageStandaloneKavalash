-- All user-visible Storage UI text is loaded from B42 JSON translations.
-- Do not store accented display strings directly in Lua source files.
local Texts = {}
local cached = {}
function Texts.get(name)
    local key = "UI_KavalashStorage_" .. tostring(name)
    local text = cached[key]
    if not text then
        text = getText and getText(key) or key
        cached[key] = text or key
    end
    return cached[key]
end
return Texts
