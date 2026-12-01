-- Phone store - the same clerks that sell cases (Stores in configs/cases.lua) also sell the phones
-- themselves: a second option on the clerk opens a catalogue of every phone item in configs/phone.lua
-- Items, by kind, each with its inventory picture and a price. Buying one puts the item in the
-- player's pockets. With cases switched off (Cases.Enabled = false) there are no stores, so there
-- is no phone store either.

return {
    Enabled = true,     -- false: the clerks only sell cases
    -- What a phone can be paid from, in the order the store offers them: 'bank', 'cash', or both.
    -- The first is the one picked when the store opens.
    Accounts = { 'bank', 'cash' },

    -- What a phone costs, by kind. A kind left out is not sold.
    --   classic    a regular phone             slate      the Slate design
    --   fold       a foldable                  slatefold  a foldable Slate
    Prices = {
        classic   = 750,
        slate     = 900,
        fold      = 1500,
        slatefold = 1700,
    },

    -- A price of its own for single items, by item name: phone_blackgold = 2500. false: not sold.
    Items = {
        phone_blackgold = 1500,
        phone_whitegold = 1500,
    },
}
