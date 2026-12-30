%% BEAM Audio gossip API. The scoped process and its tables belong to swarm_gossip_server.
-module(swarm_gossip).
%% Records this Device makes.
-export([reroute/1]).
-export([groups/2]).
-export_type([groups/0]).
-type groups() :: #{binary() => [binary()]}.
-export([promise/2,observe/3,observe/4,observe_now/3,direct/3,direct/4,fold/2]).
%% Kept promises (swarm_gossip_promises).
-export([kept/3,renew/2,lapsed/2,lapsed/3,lapse_delay/3]).
%% Reads of the records held (swarm_gossip_table).
-export([values/1,records/1,newest/2,about/2,banned/0,banned/1]).
%% From membership: the Session, neighbours, searches and paths.
-export([replay/1,replay_lane/1,view/1,introduce/2,pass_on/4,spares/2,neighbour/3,path/3,path_closed/1]).
-export([start_link/0]).
start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),swarm_gossip_server,[],[]).

-type target() :: self | session | binary().
-type session_view() :: #{session := binary(),invitation := binary(),join := binary(),
                          neighbours := [binary()],envelope := binary()}.

%% This Device's promise about itself, for the whole Session.
-spec promise(binary(),term()) -> ok.
promise(Topic,Value) -> cast({make,self,Topic,Value}).
%% The groups Owner is in now, each ID with its members; it replaces what Owner
%% declared before. Records of group delivery go to those members that are
%% neighbours, which pass them on; from anyone else they are refused.
-spec groups(atom(),groups()) -> ok.
groups(Owner,Groups) -> cast({groups,Owner,Groups}).
%% A delay summary for the neighbour this Device answers a Watch through.
fold(Peer,Summary) -> cast({fold,Peer,Summary}).
%% This Device's observation of a Device (its ID) or of the Session (session).
-spec observe(target(),binary(),term()) -> ok.
observe(Subject,Topic,Value) -> cast({make,Subject,Topic,Value}).
%% The same, with the revision chosen by the caller: a Session setting whose
%% writer must know the revision it wrote (swarm_session_records).
-spec observe(target(),binary(),term(),integer()) -> ok.
observe(Subject,Topic,Value,Rev) -> cast({make,Subject,Topic,Value,Rev}).

%% A read is about to be tried for the last time: send it toward Device through
%% another neighbour (swarm_gossip_send).
-spec reroute(binary()) -> ok.
reroute(Device) -> cast({reroute,Device}).

%% ---- Kept promises (swarm_gossip_promises) ------------------------------------------------
-spec kept(binary(),binary(),boolean()) -> ok.
kept(Author,Topic,Kept) -> swarm_gossip_promises:kept(Author,Topic,Kept).
%% This Device's promise on Topic made again with a new revision, unless it is
%% already newer than Seen: "still keeping it".
renew(Topic,Seen) -> cast({renew,Topic,Seen}).
lapsed(Author,Topic) -> swarm_gossip_promises:lapsed(Author,Topic).
lapsed(Rev,Observations,Now) -> swarm_gossip_promises:lapsed(Rev,Observations,Now).
-spec lapse_delay(binary(),binary(),integer()) -> non_neg_integer() | undefined.
lapse_delay(Author,Topic,Rev) -> swarm_gossip_promises:lapse_delay(Author,Topic,Rev).

%% ---- Reads of the records held (swarm_gossip_table) ---------------------------------------
values(Topic) -> swarm_gossip_table:values(Topic).
records(Topic) -> swarm_gossip_table:records(Topic).
-spec newest(binary(),binary()) -> swarm_gossip_table:observation() | undefined.
newest(Subject,Topic) -> swarm_gossip_table:newest(Subject,Topic).
-spec about(binary(),binary()) -> [swarm_gossip_table:observation()].
about(Subject,Topic) -> swarm_gossip_table:about(Subject,Topic).
banned(Device) -> swarm_gossip_table:banned(Device).
banned() -> swarm_gossip_table:banned().

%% ---- Records this Device makes, continued ------------------------------------------------

%% An observation signed and sent before returning: for a Device about to stop.
-spec observe_now(target(),binary(),term()) -> ok | {error,no_session}.
observe_now(Subject,Topic,Value) -> gen_server:call(swarm_session_scope:ref(?MODULE),{make,Subject,Topic,Value},5000).
%% Stream setup and read answers use path delivery. Their topic
%% definitions make them transient so a sender can repeat the same value.
-spec direct(binary(),binary(),term()) -> ok.
direct(Device,Topic,Value) -> cast({direct,Device,Topic,Value}).
-spec direct(binary(),binary(),term(),term()) -> ok.
direct(Device,Topic,Value,Tag) -> cast({direct,Device,Topic,Value,{self(),Tag}}).
%% Leave the Session-wide privilege and contact maps with membership.
-spec view(session_view()) -> ok.
view(View) -> cast({view,maps:with([session,invitation,join,neighbours,envelope],View)}).

cast(Message) -> gen_server:cast(swarm_session_scope:ref(?MODULE),Message).

%% For an owner that starts: the records held under a topic prefix, once more.
-spec replay(binary()) -> ok.
replay(Prefix) -> cast({replay,Prefix}).
%% For a lane that starts: what other Devices' records on it still say.
-spec replay_lane(atom()) -> ok.
replay_lane(Lane) -> cast({replay_lane,Lane}).

introduce(Peer,Search) -> cast({introduce,Peer,Search}).
%% An open request its owner has dealt with goes on, unless it is handled now.
pass_on(From,Device,Topic,Rev) -> cast({pass_on,From,Device,Topic,Rev}).
spares(Peer,Ids) -> cast({spares,Peer,Ids}).

-spec neighbour(binary(),binary(),swarm_gossip_record:decision()) -> ok.
neighbour(Peer,Join,Decision) -> cast({neighbour,Peer,Join,Decision}).
path(Peer,Value,Search) -> cast({path,Peer,Value,Search}).
path_closed(Peer) -> cast({path_closed,Peer}).
