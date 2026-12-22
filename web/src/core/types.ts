
import type { GameClock } from '@/stores/gameClockStore';
import type { BirdyMessage, BirdyPollCounts } from '@/apps/birdy/data';
import type { CrashBust, CrashSettled, CrashSnapshot, CrashTick } from '@/apps/casino/crash/data';
import type { HoldemHandEnd, HoldemStatePush } from '@/apps/casino/holdem/data';
import type { DocFile } from '@/apps/documents/data';
import type { MedicalId } from '@/apps/health/medicalApi';
import type { BodycamRecording, Bulletin, Call, ChatMsg, LiveEvent, Unit } from '@/apps/mdt/data';
import type { DMsg as PhotogramDM, User as PhotogramUser } from '@/apps/photogram/data';
import type {
    HudMarker, HudPosition, HudState, HudStyle, LineupState, RaceResult, StartBoard, Standing,
} from '@/apps/racing/data';
import type { VUser as VibezUser } from '@/apps/vibez/data';
import type { Reaction } from '@/shared/chat/data';
import type { StoreState } from '@/casestore/casesApi';
import type { PhoneStoreState } from '@/phonestore/PhoneStoreUI';
import type { PhoneDesign } from '@/shell/shells';

export interface OpenPayload {
    locale?: string;
    locales?: string[];
    forceLtr?: boolean;
    locked: boolean;
    battery: number;
    frameColor?: string;
    /** The design of the phone in hand (sd-phone-props, picked at a case store). Default classic. */
    phoneLook?: PhoneDesign;
    /** configs/shells.lua FollowPhone: false keeps the shell to what the player picked. Default true. */
    shellFollowsPhone?: boolean;
    carrier: string;
    signal: number;
    showWifi: boolean;
    wifiConfigured?: boolean;
    bluetoothConfigured?: boolean;
    use24h: boolean;
    showDate: boolean;
    dock: string[];
    apps: AppDef[];
    firstPageApps?: number;
    installedApps?: string[];
    homeLayout?: string;
    mailDomain?: string;
    number?: {
        formats?: Record<string, string>;
        length?: number;
        custom?: { min: number; max: number };
    };
    bootScreen?: boolean;
    casino?: {
        games?: string[];
    };
    music?: {
        youtube?: boolean;
        anyAudio?: boolean;
        hosts?: string[];
        videos?: string[];
        tracks?: { url: string; title?: string; artist?: string }[];
    };
    wallpaper: {
        lock: string;
        home: string;
    };
    sim?: SimStatePush;
}

export interface SimStatePush {
    enabled: boolean;
    hasSim?: boolean;
    number?: string;
    device?: boolean;
    profile?: string;
}

export interface WifiNetwork {
    id: string;
    ssid: string;
    known?: boolean;
    secured: boolean;
    strength: number;
    bars: number;
}

export interface WifiState {
    enabled: boolean;
    configured?: boolean;
    connected: WifiNetwork | null;
    networks: WifiNetwork[];
    providesData?: boolean;
}

export type IdCardKind = 'state' | 'licence' | 'job';

export interface IdCardField { key: string; value: string }

export interface IdCardData {
    key:       string;
    kind:      IdCardKind;
    title:     string;
    subtitle?: string;
    color:     string;
    name:      string;
    portrait:  string | null;
    issuer:    string;
    fields:    IdCardField[];
}

export interface ReceivedIdCard {
    id:        string;
    card:      IdCardData;
    fromName:  string;
    expiresAt: number;
}

export interface AppDef {
    id: string;
    label: string;
    icon: string;
    route: string;
    accent: string;
    base?: boolean;
    wifi?: string;
}

export interface CustomWidgetDef {
    id:    string;
    name:  string;
    ui:    string;
    sizes: ('sm' | 'md' | 'lg')[];
    interactive?: boolean;
}

export interface CustomLockscreenWidgetDef {
    id: string;
    name: string;
    ui: string;
    height: number;
    interactive?: boolean;
}

export interface CustomAppDef {
    id:          string;
    name:        string;
    description?: string;
    developer?:  string;
    icon?:       string;
    images?:     string[];
    size?:       number;
    price?:      number;
    defaultApp?: boolean;
    game?:       boolean;
    ui?:         string;
    fixBlur?:    boolean;
    keepOpen?:   boolean;
    landscape?:  boolean;
    wifi?:       string;
    devices?:    string[];
    widgets?:    CustomWidgetDef[];
    lockscreenWidgets?: CustomLockscreenWidgetDef[];
    resource:    string;
}

export interface WeatherPayload {
    current: string;
    next:    string;
    time?:   { hour: number; minute: number };
}

interface SessionPayload {
    startMs: number;
}

export interface HealthPayload {
    steps:     number;
    distanceM: number;
    heartRate: number;
    state:     'idle' | 'walking' | 'running' | 'sprinting' | 'vehicle' | 'dead';
    pending?:  { steps: number; distanceM: number; activeMs: number };
}

interface GroupInvitePush {
    id:          string;
    groupId:     string;
    groupName:   string;
    invitedBy:   string;
    memberCount: number;
    color:       string;
}

interface GroupRosterPush {
    groupId: string;
}

interface GroupDisbandPush {
    groupId: string;
    name?:   string;
}

interface CallPush {
    channel: number;
    name?:   string;
    number:  string;
    video?:  boolean;
}

interface CallEndedPush {
    channel: number;
    reason:  string;
    voicemail?: { number: string; name?: string };
}

interface FriendsUpdatePush {
    friends: {
        id:         string;
        name:       string;
        phone:      string;
        color:      string;
        youShare:   boolean;
        theyShare:  boolean;
        x?:         number;
        y?:         number;
        updatedAt?: number;
        unavailable?: boolean;
    }[];
}

export interface MessagesIncomingPush {
    id:           string;
    groupName?:   string;
    participants: { id: string; name: string; initials: string; color: string; avatar?: string; phone?: string }[];
    messages:     { id: string; from: string; body: string; kind: string; ts: number; read: boolean; reactions?: { emoji: string; count: number; mine: boolean }[]; gifUrl?: string; amount?: number; duration?: number; wpCode?: string; wpSub?: string }[];
    pinned:       boolean;
    muted:        boolean;
}

export interface RydeLatLng { label: string; x: number; y: number }
export interface RydeRequestPush { id: string; riderName: string; pickup: RydeLatLng; dropoff: RydeLatLng; distance: number; createdAt: number }
interface RydeTripPush {
    id: string; status: string; role: 'rider' | 'driver';
    requestId?: string;
    riderName?: string; driverName?: string;
    vehicle?: string; plate?: string; color?: string; rating?: number; number?: string;
    fare?: number; payment?: string; distance?: number;
    pickup?: RydeLatLng; dropoff?: RydeLatLng;
    rideId?: string; paid?: boolean; earn?: number; by?: string;
    waypoint?: { x: number; y: number };
}

interface ClassifiedFeedItem {
    id: string;
    title: string;
    body: string;
    price?: number;
    image?: string;
    images?: string[];
    number: string;
    email?: string;
    date?: string;
    mine?: boolean;
}
interface ClassifiedFeedPush {
    type: 'added' | 'updated' | 'removed';
    item?: ClassifiedFeedItem;
    id?: string;
}

interface MusicSharedTrack {
    id?: string;
    title?: string;
    artist?: string;
    album?: string;
    url: string;
    addedAt?: number;
}
interface MusicSharePush {
    kind: 'track' | 'playlist';
    track?: MusicSharedTrack;
    name?: string;
    tracks?: MusicSharedTrack[];
}

export interface ExternalNowPlayingTrack {
    title:    string;
    artist?:  string;
    thumb?:   string;
    playing:  boolean;
    position: number;
    duration: number;
    canNext?: boolean;
    canPrev?: boolean;
}

export interface ActiveLockscreenWidget {
    key: string;
    appId: string;
    widgetId: string;
    payload: Record<string, unknown>;
}

export type NuiMessage =
    | { action: 'sd-phone:open';    data: OpenPayload }
    | { action: 'sd-phone:apps';    data: { profile?: string; installedApps?: string[]; homeLayout?: string | null } }
    | { action: 'sd-phone:simState'; data: SimStatePush }
    | { action: 'sd-phone:frameColor'; data: { color: string } }
    | { action: 'sd-phone:phoneLook'; data: { look: PhoneDesign } }
    | { action: 'sd-phone:fold'; data: { open?: boolean; foldable?: boolean; openW?: number; restore?: boolean } }
    | { action: 'sd-phone:music:receive'; data: MusicSharePush }
    | { action: 'sd-phone:nowPlaying:set';   data: { appId: string; track: ExternalNowPlayingTrack } }
    | { action: 'sd-phone:nowPlaying:clear'; data: { appId: string } }
    | { action: 'sd-phone:cctv:enter'; data: { cameraId: string; label: string; category: string } }
    | { action: 'sd-phone:cctv:exit';  data: Record<string, never> }
    | { action: 'sd-phone:lockscreenWidget:show'; data: ActiveLockscreenWidget }
    | { action: 'sd-phone:lockscreenWidget:hide'; data: { key: string } }
    | { action: 'sd-phone:pages:feed';       data: ClassifiedFeedPush }
    | { action: 'sd-phone:weazelnews:feed';  data: { type: 'changed' | 'job' } }
    | { action: 'sd-phone:marketplace:feed'; data: ClassifiedFeedPush }
    | { action: 'sd-phone:ryde:requestAdded';   data: RydeRequestPush }
    | { action: 'sd-phone:ryde:requestRemoved'; data: { id: string } }
    | { action: 'sd-phone:ryde:waitingCount';   data: { count: number } }
    | { action: 'sd-phone:ryde:offer';          data: RydeTripPush }
    | { action: 'sd-phone:ryde:offerRemoved';   data: { id: string; requestId?: string } }
    | { action: 'sd-phone:ryde:tripUpdate';     data: RydeTripPush }
    | { action: 'sd-phone:ryde:ratingReceived'; data: { id: string; stars: number; tip?: number } }
    | { action: 'sd-phone:ryde:peerLocation';   data: { tripId: string; role: 'rider' | 'driver'; x: number; y: number; h: number } }
    | { action: 'sd-phone:close' }
    | { action: 'sd-phone:profileReset' }
    | { action: 'sd-phone:client:characterLoaded' }
    | { action: 'sd-phone:client:characterUnloaded' }
    | { action: 'sd-phone:launchApp'; data: { id: string; link?: Record<string, unknown> } }
    | { action: 'sd-phone:escape' }
    | { action: 'sd-phone:battery'; data: number }
    | { action: 'sd-phone:service'; data: { bars: number; level: number; data: boolean } }
    | { action: 'sd-phone:wifi'; data: WifiState }
    | { action: 'sd-phone:weather'; data: WeatherPayload }
    | { action: 'sd-phone:session'; data: SessionPayload }
    | { action: 'sd-phone:gameClock'; data: GameClock }
    | { action: 'sd-phone:health';  data: HealthPayload }
    | { action: 'sd-phone:bank:received'; data: { amount: number; from: string } }
    | { action: 'sd-phone:bank:txAdded' }
    | { action: 'sd-phone:stocks:prices'; data: { assets: { symbol: string; price: number; changePct: number }[] } }
    | { action: 'sd-phone:crash:tick';     data: CrashTick }
    | { action: 'sd-phone:crash:bust';     data: CrashBust }
    | { action: 'sd-phone:crash:settled';  data: CrashSettled }
    | { action: 'sd-phone:crash:snapshot'; data: CrashSnapshot }
    | { action: 'sd-phone:holdem:state';   data: HoldemStatePush }
    | { action: 'sd-phone:holdem:hand';    data: HoldemHandEnd }
    | { action: 'sd-phone:mail:received';         data: unknown }
    | { action: 'sd-phone:calendar:invited';      data: { event?: unknown } }
    | { action: 'sd-phone:calendar:refresh';      data: { eventId?: string } }
    | { action: 'sd-phone:camera:key';            data: { key: string } }
    | { action: 'sd-phone:camera:lock';           data: { on: boolean } }
    | { action: 'sd-phone:camera:faceCam';        data: { on: boolean } }
    | { action: 'sd-phone:camera:useMessage';     data: { id: number; payload: unknown } }
    | { action: 'sd-phone:photos:added';          data: { id: string; url: string; createdAt: string } }
    | { action: 'sd-phone:id:received';           data: ReceivedIdCard }
    | { action: 'sd-phone:medical:scanned';       data: { record?: MedicalId } }
    | { action: 'sd-phone:photos:uploadFailed';   data: { code?: string } }
    | { action: 'sd-phone:groups:inviteReceived'; data: GroupInvitePush }
    | { action: 'sd-phone:groups:memberJoined';   data: GroupRosterPush }
    | { action: 'sd-phone:groups:memberLeft';     data: GroupRosterPush }
    | { action: 'sd-phone:groups:disbanded';      data: GroupDisbandPush }
    | { action: 'sd-phone:groups:kicked';         data: GroupDisbandPush }
    | { action: 'sd-phone:groups:updated';        data: GroupRosterPush }
    | { action: 'sd-phone:maps:pinAdded';         data: { id: string; label: string; x: number; y: number; icon: string; color: string } }
    | { action: 'sd-phone:birdy:dmReceived';      data: {
        conversationId: string;
        user:    { name: string; handle: string; verified: boolean };
        message: BirdyMessage;
      } }
    | { action: 'sd-phone:birdy:dmReaction';      data: {
        conversationId: string;
        id:        string;
        reactions: Reaction[];
      } }
    | { action: 'sd-phone:birdy:notification' }
    | { action: 'sd-phone:birdy:feedChanged'; data: { postId?: string; poll?: BirdyPollCounts } }
    | { action: 'sd-phone:darkchat:message'; data: {
        roomId:  string;
        message: {
          id: string; author: string; body: string; at: string;
          kind?: string; mediaUrl?: string; audioUrl?: string; duration?: number; waveform?: number[];
          wpCode?: string; wpSub?: string; replyTo?: { name: string; body: string };
          reactions?: { emoji: string; count: number; mine: boolean }[];
        };
      } }
    | { action: 'sd-phone:darkchat:active'; data: { roomId: string; active: number } }
    | { action: 'sd-phone:darkchat:reaction'; data: { roomId: string; messageId: string; reactions: { emoji: string; count: number; mine: boolean }[] } }
    | { action: 'sd-phone:darkchat:kicked'; data: { roomId: string } }
    | { action: 'sd-phone:darkchat:code'; data: { roomId: string; code: string } }
    | { action: 'sd-phone:darkchat:members'; data: { roomId: string; members: number } }
    | { action: 'sd-phone:call:incoming';  data: CallPush }
    | { action: 'sd-phone:call:outgoing';  data: CallPush }
    | { action: 'sd-phone:call:connected'; data: { channel: number } }
    | { action: 'sd-phone:call:ended';     data: CallEndedPush }
    | { action: 'sd-phone:call:dropped';   data: { lost: boolean } }
    | { action: 'sd-phone:ring:nearby';    data: { rings: { id: number; tone: string; volume: number }[] } }
    | { action: 'sd-phone:call:roster';    data: { channel?: number; others?: { name?: string; number: string }[]; pending?: { name?: string; number: string } | null } }
    | { action: 'sd-phone:payphone:open';     data: { number: string; anonymous: boolean; myNumber?: string | null; favorites: { name: string; phone: string }[]; connected?: boolean; callerName?: string; coin?: { enabled: boolean; cost: number }; credited?: boolean } }
    | { action: 'sd-phone:payphone:outgoing'; data: { channel: number; number: string } }
    | { action: 'sd-phone:payphone:ended';    data: { channel: number; reason: string } }
    | { action: 'sd-phone:payphone:incoming';      data: { channel: number } }
    | { action: 'sd-phone:payphone:incomingEnded'; data: { channel: number } }
    | { action: 'sd-phone:casestore:open';  data: Partial<StoreState> }
    | { action: 'sd-phone:casestore:close' }
    | { action: 'sd-phone:phonestore:open'; data: Partial<PhoneStoreState> }
    | { action: 'sd-phone:phonestore:close' }
    | { action: 'sd-phone:radio:status';   data: { on: boolean; freq: number; standby?: boolean } }
    | { action: 'sd-phone:radio:onair';    data: { active: boolean } }
    | { action: 'sd-phone:radio:count';    data: { count: number } }
    | { action: 'sd-phone:radio:forceoff'; data: { message?: string } }
    | { action: 'sd-phone:video:request' }
    | { action: 'sd-phone:video:accept' }
    | { action: 'sd-phone:video:stop' }
    | { action: 'sd-phone:video:signal';   data: { kind: 'offer' | 'answer' | 'ice'; slot?: 'video' | 'record'; sdp?: string; candidate?: unknown } }
    | { action: 'sd-phone:video:key';      data: { key: string } }
    | { action: 'sd-phone:video:lock';     data: { on: boolean } }
    | { action: 'sd-phone:video:faceCam';  data: { on: boolean } }
    | { action: 'sd-phone:video:cursorState'; data: { on: boolean } }
    | { action: 'sd-phone:video:begin';    data: { initiator?: boolean } }
    | { action: 'sd-phone:record:peerStart';  data: undefined }
    | { action: 'sd-phone:record:peerStop';   data: undefined }
    | { action: 'sd-phone:callrec:added';     data: { id: string; peerNumber: string; peerName?: string | null; direction: 'incoming' | 'outgoing'; oneSided: boolean; url: string; duration: number; date: string } }
    | { action: 'sd-phone:callrec:failed';    data: { message: string } }
    | { action: 'sd-phone:voice:added';        data: { id: string; name: string; url: string; duration: number; date: string } }
    | { action: 'sd-phone:voicemail:new';      data: { id: string; number: string; name?: string | null; url: string; duration: number; listened: boolean; date: string } }
    | { action: 'sd-phone:notes:added';        data: { id: string; body: string; sketches: string[]; images: string[]; createdAt: string; updatedAt: string } }
    | { action: 'sd-phone:documents:added';    data: { doc: DocFile } }
    | { action: 'sd-phone:documents:receive';  data: { doc: DocFile; fromName?: string } }
    | { action: 'sd-phone:documents:signRequest'; data: { requestId: string; fromName: string; doc: DocFile } }
    | { action: 'sd-phone:voice:uploadFailed'; data: { message?: string; messageKey?: string } }
    | { action: 'sd-phone:contacts:shared';    data: { id: string; name: string; phone: string; color: string; initials: string; avatar?: string } }
    | { action: 'sd-phone:contacts:removed';   data: { phone: string } }
    | { action: 'sd-phone:messages:incoming';  data: MessagesIncomingPush }
    | { action: 'sd-phone:messages:reaction';  data: { conversation: string; id: string; reactions: { emoji: string; count: number; mine: boolean }[] } }
    | { action: 'sd-phone:messages:removed';   data: { conversation: string } }
    | { action: 'sd-phone:messages:meta';      data: { conversation: string; id: string; requestStatus?: 'pending' | 'paid' | 'declined' | 'accepted' } }
    | { action: 'sd-phone:messages:typing';    data: { conversation: string; from: string; on: boolean } }
    | { action: 'sd-phone:messages:seen';      data: { conversation: string; seenAt: number } }
    | { action: 'sd-phone:cherry:message';     data: { matchId: string; message: unknown } }
    | { action: 'sd-phone:cherry:match';       data: unknown }
    | { action: 'sd-phone:cherry:reaction';    data: { matchId: string; id: string; reactions: { emoji: string; count: number; mine: boolean }[] } }
    | { action: 'sd-phone:cherry:unmatch';     data: { matchId: string } }
    | { action: 'sd-phone:cherry:partner';     data: { username: string; partner: unknown } }
    | { action: 'sd-phone:photogram:notification' }
    | { action: 'sd-phone:photogram:dmReceived'; data: { peer: string; user: PhotogramUser; message: PhotogramDM } }
    | { action: 'sd-phone:photogram:openProfile'; data: { handle: string } }
    | { action: 'sd-phone:photogram:dmReaction'; data: { peer: string; id: string; reactions: Reaction[] } }
    | { action: 'sd-phone:photogram:postChanged'; data: { postId: string; likes?: number; comments?: number; comment?: unknown } }
    | { action: 'sd-phone:photogram:feedChanged' }
    | { action: 'sd-phone:photogram:postRemoved'; data: { postId: string } }
    | { action: 'sd-phone:photogram:followChanged'; data: { target: string; status: 'none' | 'pending' | 'accepted' | 'self' } }
    | { action: 'sd-phone:photogram:liveFrame';   data: { liveId: string; frame: string } }
    | { action: 'sd-phone:photogram:liveChunk';   data: { liveId: string; chunk: string; init?: boolean; mime?: string; gen?: number } }
    | { action: 'sd-phone:photogram:liveTransport'; data: { liveId: string; transport: 'relay' | 'event' } }
    | { action: 'sd-phone:photogram:liveComment'; data: { liveId: string; comment: { id: string; user: PhotogramUser; text: string } } }
    | { action: 'sd-phone:photogram:liveHeart';   data: { liveId: string } }
    | { action: 'sd-phone:photogram:liveViewers'; data: { liveId: string; viewers: number } }
    | { action: 'sd-phone:photogram:liveEnded';   data: { liveId: string } }
    | { action: 'sd-phone:photogram:liveChanged' }
    | { action: 'sd-phone:vibez:notification' }
    | { action: 'sd-phone:vibez:feedChanged' }
    | { action: 'sd-phone:vibez:postChanged';   data: { postId: string; likes?: number; comments?: number } }
    | { action: 'sd-phone:vibez:postRemoved';   data: { postId: string } }
    | { action: 'sd-phone:vibez:followChanged'; data: { target: string; following: boolean } }
    | { action: 'sd-phone:vibez:liveFrame';     data: { liveId: string; frame: string } }
    | { action: 'sd-phone:vibez:liveChunk';     data: { liveId: string; chunk: string; init?: boolean; mime?: string; gen?: number } }
    | { action: 'sd-phone:vibez:liveTransport'; data: { liveId: string; transport: 'relay' | 'event' } }
    | { action: 'sd-phone:vibez:liveComment';   data: { liveId: string; comment: { id: string; user: VibezUser; text: string } } }
    | { action: 'sd-phone:vibez:liveHeart';     data: { liveId: string } }
    | { action: 'sd-phone:vibez:liveViewers';   data: { liveId: string; viewers: number } }
    | { action: 'sd-phone:vibez:liveEnded';     data: { liveId: string } }
    | { action: 'sd-phone:vibez:liveChanged' }
    | { action: 'sd-phone:voice:signalIn';        data: { from?: number; sid: string; kind: 'offer' | 'answer' | 'ice'; data: unknown } }
    | { action: 'sd-phone:voice:talkingState';    data: { on: boolean } }
    | { action: 'sd-phone:streaks:newPost';     data: { id: number; author: string; imageUrl: string; caption?: string; dayStreak: number; postDate: string; createdAt: number; likeCount: number; citizenid: string } }
    | { action: 'sd-phone:streaks:postChanged'; data: { postId: number; likeCount: number } }
    | { action: 'sd-phone:streaks:refresh' }
    | { action: 'sd-phone:mdt:dispatch'; data: { units: Unit[]; calls: Call[] } }
    | { action: 'sd-phone:mdt:call';     data: { call: Call } }
    | { action: 'sd-phone:mdt:chat';     data: { message: ChatMsg } }
    | { action: 'sd-phone:mdt:bulletin'; data: { bulletins: Bulletin[] } }
    | { action: 'sd-phone:mdt:warrant';  data: { citizenid: string; wanted: boolean } }
    | { action: 'sd-phone:mdt:live';     data: LiveEvent }
    | { action: 'sd-phone:mdt:offences'; data: Record<string, never> }
    | { action: 'sd-phone:mdt:sops';     data: Record<string, never> }
    | { action: 'sd-phone:mdt:shares';   data: { type: 'report' | 'case' | 'warrant'; ref: string; access?: 'view' | 'edit' } }
    | { action: 'sd-phone:mdt:bodycam:enter'; data: { cameraId: string; kind: string; officer: string; callsign: string | null; plate: string | null; model: string | null; unit: string | null; rank: string | null; canRecord: boolean; auto: boolean; profile: { fps: number; width: number; bitrate: number; maxSeconds: number; minSeconds: number } } }
    | { action: 'sd-phone:mdt:bodycam:exit';   data: Record<string, never> }
    | { action: 'sd-phone:mdt:bodycam:record'; data: Record<string, never> }
    | { action: 'sd-phone:mdt:recSaved';       data: BodycamRecording }
    | { action: 'sd-phone:mdt:recFailed';      data: { message?: string } }
    | { action: 'sd-phone:mdt:recShared';      data: { by?: string } }
    | { action: 'sd-phone:racing:racesChanged' }
    | { action: 'sd-phone:racing:standings';  data: { raceId: string; entries: Standing[] } }
    | { action: 'sd-phone:racing:raceResult'; data: RaceResult }
    | { action: 'sd-phone:racing:hud:show';   data: { style: HudStyle; position: HudPosition; scale: number } }
    | { action: 'sd-phone:racing:hud:hide' }
    | { action: 'sd-phone:racing:hud:state';  data: Partial<HudState> }
    | { action: 'sd-phone:racing:hud:countdown'; data: { from: number } }
    | { action: 'sd-phone:racing:hud:clock' }
    | { action: 'sd-phone:racing:hud:dnf';    data: { seconds: number } }
    | { action: 'sd-phone:racing:markers';    data: { markers: HudMarker[]; color: string; colorClosest: string } }
    | { action: 'sd-phone:racing:board:show'; data: StartBoard }
    | { action: 'sd-phone:racing:board:pos';  data: { on: boolean; x: number; y: number; joined: boolean } }
    | { action: 'sd-phone:racing:board:hide' }
    | { action: 'sd-phone:racing:board:lineup'; data: { state: LineupState | null } }
    | { action: 'sd-phone:wipe' }
    | { action: 'sd-phone:admin:open'; data: { adminName?: string; sim?: boolean; racing?: boolean } }
    | { action: 'sd-phone:admin:migrate'; data: import('@/admin/types').MigrationPush }
    | { action: 'chess:invited';  data: { fromSrc: string; fromName: string; lobbyId: string } }
    | { action: 'chess:lobby';    data: { id: string; host: string; public: boolean; wager: number; isHost: boolean; canStart: boolean; members: { name: string; you: boolean; host: boolean; color: 'w' | 'b' | 'random'; canAfford: boolean; ready: boolean; returned: boolean }[] } }
    | { action: 'chess:lobbyClosed'; data: Record<string, never> }
    | { action: 'chess:start';    data: { gameId: string; color: 'w' | 'b'; opponent: string; pot: number } }
    | { action: 'chess:move';     data: { gameId: string; move: { from: number; to: number; promo?: string; flag?: string } } }
    | { action: 'chess:ended';    data: { reason: string } }
    | { action: 'connectfour:invited';  data: { fromSrc: string; fromName: string; lobbyId: string } }
    | { action: 'connectfour:lobby';    data: { id: string; host: string; public: boolean; wager: number; isHost: boolean; canStart: boolean; members: { name: string; you: boolean; host: boolean; color: string; canAfford: boolean; ready: boolean; returned: boolean }[] } }
    | { action: 'connectfour:lobbyClosed'; data: Record<string, never> }
    | { action: 'connectfour:start';    data: { gameId: string; color: string; opponent: string; pot: number } }
    | { action: 'connectfour:move';     data: { gameId: string; move: { col: number } } }
    | { action: 'connectfour:ended';    data: { reason: string } }
    | { action: 'battleship:invited';  data: { fromSrc: string; fromName: string; lobbyId: string } }
    | { action: 'battleship:lobby';    data: { id: string; host: string; public: boolean; wager: number; isHost: boolean; canStart: boolean; members: { name: string; you: boolean; host: boolean; color: string; canAfford: boolean; ready: boolean; returned: boolean }[] } }
    | { action: 'battleship:lobbyClosed'; data: Record<string, never> }
    | { action: 'battleship:start';    data: { gameId: string; color: string; opponent: string; pot: number } }
    | { action: 'battleship:move';     data: { gameId: string; move: { by: string; cell: number; hit: boolean; sunk?: string } } }
    | { action: 'battleship:ended';    data: { reason: string } }
    | { action: 'wordle:invited';      data: { fromSrc: string; fromName: string; lobbyId: string } }
    | { action: 'wordle:lobby';        data: { id: string; host: string; public: boolean; wager: number; isHost: boolean; canStart: boolean; members: { name: string; you: boolean; host: boolean; color: string; canAfford: boolean; ready: boolean; returned: boolean }[] } }
    | { action: 'wordle:lobbyClosed';  data: Record<string, never> }
    | { action: 'wordle:start';        data: { gameId: string; color: string; opponent: string; pot: number } }
    | { action: 'wordle:move';         data: { gameId: string; move: { side: string; guess?: string; row: ('correct' | 'present' | 'absent')[]; solved: boolean; failed: boolean; tries: number } } }
    | { action: 'wordle:ended';        data: { reason: string } }
    | { action: 'sd-phone:notification';       data: { id?: string; app?: string; image?: string; titleKey?: string; title: string; titleVars?: Record<string, string | number>; bodyKey?: string; body?: string; bodyVars?: Record<string, string | number>; time?: string; appId?: string; quietInApp?: boolean; emergency?: boolean; requireInstalledApp?: boolean; otherPhone?: boolean; phoneColor?: string; profileKey?: string; link?: Record<string, unknown> } }
    | { action: 'sd-phone:badges';             data: Record<string, number> }
    | { action: 'sd-phone:badges:patch';       data: Record<string, number> }
    | { action: 'sd-phone:airshare';           data: { id: string; kind: string; fromName: string; detail?: string; title?: string; app?: string; preview?: string; count?: number } }
    | { action: 'sd-phone:airshare:closed';    data: { id: string } }
    | { action: 'sd-phone:maps:friends:update'; data: FriendsUpdatePush }
    | { action: 'sd-phone:maps:location';       data: { x: number; y: number; h: number } }
    | { action: 'sd-phone:maps:calibrate';      data: { on: boolean } }
    | { action: 'sd-phone:maps:tilecheck' }
    | { action: 'sd-phone:services:inbox' }
    | { action: 'sd-phone:services:jobsChanged' }
    | { action: 'sd-phone:services:rosterChanged' }
    | { action: 'sd-phone:services:invoices' }
    | { action: 'sd-phone:homes:refresh' }
    | { action: 'customApps:set';     data: CustomAppDef[] }
    | { action: 'customApps:uninstall'; data: { id: string } }
    | { action: 'customApps:message'; data: { id: string; message: unknown } }
    | { action: 'customApps:camera';  data: { id: string; use: unknown } };
