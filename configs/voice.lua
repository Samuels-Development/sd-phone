-- Phone voice capture for camera videos and Photogram Live. The recorder's own mic is always
-- mixed in client-side; the settings below govern capturing NEARBY players' voices, done with a
-- real WebRTC mesh (each nearby player's client streams their mic peer-to-peer, mixed into the
-- recording).
--
-- Provider/Resources pick which voice script carries CALLS and the RADIO. The two supported
-- dialects are not interchangeable: pma-voice takes numeric call channels and Mumble natives,
-- SaltyChat takes string call identifiers and has no mic-mute API at all, so the phone hides its
-- in-call Mute button there rather than offering one that does nothing.
return {
    -- Which voice API the phone speaks. 'auto' takes the first started entry of Resources
    -- below; naming a dialect outright pins it, which is what you want when both scripts are
    -- installed or the resource has been renamed.
    --   'auto' | 'pma-voice' | 'saltychat'
    Provider = 'auto',

    -- Detection order for 'auto', and the map from a resource name to the dialect it speaks.
    -- Add an entry for a renamed fork rather than editing the bridge: a fork of SaltyChat
    -- called something else still speaks 'saltychat'. AI Core's ai-voice speaks pma-voice's.
    Resources = {
        { name = 'ai-voice',  provider = 'pma-voice' },
        { name = 'pma-voice', provider = 'pma-voice' },
        { name = 'saltychat', provider = 'saltychat' },
    },

    -- Master switch. When false, recordings carry only the recorder's own voice. Note:
    -- capturing other players' microphones may have privacy implications on your server.
    RecordNearbyVoices = true,

    -- Metres - how close another player must be to be captured.
    NearbyRange        = 12.0,

    -- Cap on simultaneous nearby voices mixed into one recording (protects
    -- bandwidth/CPU on busy streets).
    MaxNearbyVoices    = 6,

    -- Only capture a nearby player while they're actually transmitting in-game
    -- (pma-voice / Mumble push-to-talk or open mic), so silent/muted players
    -- aren't recorded and you capture what you'd actually hear. Set false to
    -- stream their mic the whole time (or for non-Mumble voice like SaltyChat,
    -- where the talking state can't be read).
    TransmitGated      = true,

    -- OPTIONAL. Video calls and nearby-voice capture connect players directly, using the STUN
    -- servers below to find each other, and that works for most players on different home
    -- connections. TURN is a relay for the pairs that cannot connect directly (carrier-grade
    -- NAT, hotspots, strict uni/work networks); without it those calls show a black picture.
    -- The direct route is always tried first, so calls that can connect directly never use it.
    -- 'cloudflare' adds a Cloudflare Realtime TURN relay once the two convars below are set;
    -- 'none' (or no convars) runs STUN only. This one setting serves every WebRTC feature:
    -- video calls and nearby-voice capture. (MDT bodycams need none of this: the watching
    -- terminal renders the officer's view in-engine, so no video is streamed.)
    -- TURN secrets are read from server convars (NOT committed to the repo):
    --     set sd_cf_turn_token_id   "your-cloudflare-turn-token-id"
    --     set sd_cf_turn_api_token  "your-cloudflare-turn-api-token"
    -- Create them at Cloudflare dash -> Realtime -> TURN. The free monthly allowance on your own
    -- Cloudflare account covers a normal server, and only relayed calls count against it.
    --
    -- Cloudflare gives 1,000 GB of TURN a month free and has no hard cap of its own, so the phone
    -- enforces one: every 5 minutes it reads the account's TURN usage for the last 31 days and,
    -- at MonthlyCapGB, stops relaying and revokes the logins already out (Cloudflare drops calls
    -- on them within about five minutes). Players then connect directly only, until older usage
    -- leaves the 31-day window. With the cap on, logins last at most 2 hours whatever TtlSeconds
    -- says, so a login copied out of the game cannot relay for long after the cap trips.
    -- Reading usage needs a Cloudflare API token with "Account Analytics: Read" and your account ID:
    --     set sd_cf_account_id       "your-cloudflare-account-id"
    --     set sd_cf_analytics_token  "your-account-analytics-read-token"
    -- The cap is on by default: without those two, Cloudflare relaying stays off (players connect
    -- directly only) and the server says so at boot. MonthlyCapGB = 0 relays without a cap, at
    -- your own risk of a bill. Check it any time with `sdphone:turn` in the server console.
    Turn = {
        Provider     = 'cloudflare',   -- 'cloudflare' | 'none'
        TtlSeconds   = 86400,          -- lifetime of provisioned TURN credentials
        MonthlyCapGB = 990,            -- stop relaying at this many GB in 31 days; 0 = no cap
    },

    -- Always-available public STUN (free). TURN is layered on top when configured.
    StunServers = {
        'stun:stun.l.google.com:19302',
        'stun:stun1.l.google.com:19302',
    },
}
