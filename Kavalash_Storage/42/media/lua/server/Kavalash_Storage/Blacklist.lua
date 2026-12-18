-- Exact, case-sensitive FullType blacklist for NEW Storage deposits.
-- Change this server-side file and restart the server to apply new rules.
-- Previously stored items remain withdrawable; existing refusal rules in
-- V2Policy.lua continue to apply independently.
return {
    ["Base.Battery"] = true,
    ["Base.Disc_Retail"] = true,
    ["Base.ScratchTicket"] = true,
    ["Base.ScratchTicket_Winner"] = true,
    ["Base.ScratchTicket_Loser"] = true,
    -- ["OtherMod.Example"] = true,
}
