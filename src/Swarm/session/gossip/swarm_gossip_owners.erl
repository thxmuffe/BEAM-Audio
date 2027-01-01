%% Records other parts own. The gossip core signs, checks, keeps and forwards
%% every record, but what a stream, a calibration or a Response time report
%% means belongs to the part that uses it. Such a part's module names its
%% topics with one of the kinds below, and gets what arrives.
%%
%% The owners are listed by lane in the application environment (gossip_lanes:
%% {Lane, Worker, Owners}), so the core never names a part above it. A lane is
%% a process of its own (swarm_gossip_lane), which calls gossip_event/1.
%%
%% The Device lane is the main one: the gossip process itself (swarm_gossip), with
%% neighbours, paths, presence, bans and whatever no other lane is about. Its
%% owners are listed under swarm_gossip and are called there, so they only hand on.
-module(swarm_gossip_owners).
-export([definition/1,deliver/1,stored/2,offer/2,handled/1,event/1,text/2,lanes/0,lane/1]).
-export([waiting/0,longest_queue/0]).
-export_type([kind/0]).

%% The owner's topic: {Name, Kind, Lifetime, Check}, or undefined when the
%% topic is not its own. Name labels the topic in measurements.
-callback gossip_topic(binary()) ->
    {atom(),kind(),pos_integer() | infinity,fun((term()) -> ok)} | undefined.
%% {delivered, Record}: a newer record arrived. {stored, Record}: one of the
%% owner's promises was observed (kept), or a record of an observed topic was
%% stored, this Device's own included. {path_closed, Peer}: a neighbour went.
%% {offered, Record, From}: an open request; once the owner has dealt with it,
%% swarm_gossip:pass_on/4 sends it on, unless it is handled by then.
-callback gossip_event({delivered | stored,map()} | {offered,map(),binary() | undefined} | {path_closed,binary()}) -> ok.
%% How a record reads in the Monitor's trace; without it, its topic.
-callback gossip_text(binary(),term()) -> binary().
%% Whether an open request needs no forwarding any more. Runs in the gossip
%% process, as the topic's check does: it only reads the records held.
-callback gossip_handled(map()) -> boolean().
%% The lane of a record whose value, not its topic, tells what it is about.
-callback gossip_lane(map()) -> atom().
-optional_callbacks([gossip_text/2,gossip_handled/1,gossip_lane/1]).

-type kind() :: promise | group_promise | neighbour_promise | neighbour_once | report | command | result | addressed | conversation
              | open_request | ruling | read | setting | alarm | watch | question | {reply,[binary()]}.

%% The kinds a part may choose; each fixes subject, delivery and retention.
%% promise: what a Device says about itself, to the whole Session.
kind(promise) -> #{subject => self};
%% ... to the members of the group its value names (swarm_gossip:group/2).
kind(group_promise) -> #{subject => self,delivery => group};
%% ... to its neighbours only.
kind(neighbour_promise) -> #{subject => self,delivery => neighbours};
%% A one-hop announcement that matters only now.
kind(neighbour_once) -> #{subject => self,delivery => neighbours,now_only => true};
%% What a Device sees of the Session; each revision is news.
kind(report) -> #{subject => session,news => true};
%% An instruction to one Device, acted on once and now only.
kind(command) -> #{subject => device,news => true,now_only => true};
%% One Device's answer to another.
kind(result) -> #{subject => device,news => true};
%% Lines for everyone. They wait a moment before a neighbour passes them on, so
%% urgent records go first, and measurements can follow each one by itself.
kind(conversation) -> #{subject => session,priority => staggered,tracked => true};
%% A Device's request to whoever can grant it: passed on only while open.
kind(open_request) -> #{subject => self,news => true,forwarding => until_handled,observed => true};
%% What anyone entitled says about one Device; that Device acts on it.
kind(ruling) -> #{subject => device,news => true,observed => true};
%% A request to one Device, kept so that a copy does not act twice.
kind(read) -> #{subject => device,delivery => path,now_only => true,route => true};
%% A choice for the whole Session: the newest from any author stands. Every
%% Device saves it (copied), so any of them can give it to a joiner after restarts.
kind(setting) -> #{subject => session,copied => true};
%% Everyone acts on it at once, or never.
kind(alarm) -> #{subject => self,news => true,now_only => true};
%% A standing request, renewed while it is wanted, and a question asked once.
%% Both remember the neighbour they first came through, for the answers.
kind(watch) -> #{subject => self,news => true,route => true,deadline => true};
kind(question) -> #{subject => session,priority => staggered,now_only => true,route => true,deadline => true};
%% An answer to one of these requests: back the way it came, never kept.
kind({reply,Requests}) -> #{subject => device,delivery => path,retain => false,now_only => true,deadline => true,back => Requests};
%% Sent straight to one Device, never kept.
kind(addressed) -> #{subject => device,delivery => path,retain => false}.

-spec definition(binary()) -> swarm_gossip_record:definition().
definition(Topic) ->
    case find(Topic) of
        {_,{Name,Kind,Lifetime,Check}} -> (kind(Kind))#{kind => Name,lifetime => Lifetime,check => Check};
        undefined -> error({unknown_topic,Topic})
    end.

owner(Topic) ->
    case find(Topic) of {Owner,_} -> Owner;undefined -> undefined end.

%% A newer record on an owned topic.
deliver(#{topic := Topic}=Record) ->
    Owner=owner(Topic),
    case Owner=/=undefined andalso erlang:function_exported(Owner,gossip_lane,1) of
        true -> send(Owner:gossip_lane(Record),Owner,{delivered,Record});
        false -> to_lane(Owner,{delivered,Record})
    end.

%% Only what its owner observes.
stored(#{topic := Topic}=Record,Definition) ->
    case Definition of #{observed := true} -> to_lane(owner(Topic),{stored,Record});_ -> ok end.

offer(#{topic := Topic}=Record,From) -> to_lane(owner(Topic),{offered,Record,From}).

handled(#{topic := Topic}=Record) ->
    Owner=owner(Topic),
    Owner=/=undefined andalso erlang:function_exported(Owner,gossip_handled,1) andalso Owner:gossip_handled(Record).

%% {stored, Record} goes to the owner of the promise it is about;
%% {path_closed, Peer} to every owner.
event({path_closed,_}=Event) -> [to_lane(Owner,Event) || Owner <- owners()],ok;
event({Stage,#{topic := <<"kept:",Promise/binary>>}=Record}) ->
    to_lane(owner(Promise),{Stage,Record}).

to_lane(undefined,_) -> ok;
to_lane(Owner,Event) -> send(lane_of(Owner),Owner,Event).
send(swarm_gossip,Owner,Event) -> swarm_gossip_lane:tell(Owner,Event);
send(Lane,Owner,Event) -> swarm_gossip_lane:send(Lane,Owner,Event).

%% The lane a topic is on, by its process.
lane(Topic) -> case owner(Topic) of undefined -> swarm_gossip;Owner -> lane_of(Owner) end.
lane_of(Owner) -> hd([Lane || {Lane,_,Owners} <- all(),lists:member(Owner,Owners)]).

text(Topic,Value) ->
    Owner=owner(Topic),
    case Owner=/=undefined andalso erlang:function_exported(Owner,gossip_text,2) of
        true -> Owner:gossip_text(Topic,Value);
        false -> Topic
    end.

find(Topic) -> find(Topic,owners()).
find(_,[]) -> undefined;
find(Topic,[Owner|Rest]) ->
    case Owner:gossip_topic(Topic) of
        undefined -> find(Topic,Rest);
        Definition -> {Owner,Definition}
    end.

owners() -> lists:append([Owners || {_,_,Owners} <- all()]).
all() -> swarm_settings:component(gossip_lanes).
%% Those with a process of their own: all but the Device lane.
-spec lanes() -> [{atom(),atom(),[module()]}].
lanes() -> lists:keydelete(swarm_gossip,1,all()).

%% How many records wait on each lane that runs, as #{<<"stream">> => 3}: in
%% its message queue and held for its worker. Read from outside, so a lane
%% that is stuck is measured too.
-spec waiting() -> #{binary() => non_neg_integer()}.
waiting() ->
    maps:from_list([{name(Lane),Queue+case Held of undefined -> 0;_ -> Held end} || Lane <- lane_processes(),
        Pid <- [swarm_session_scope:whereis(Lane)],is_pid(Pid),
        [{message_queue_len,Queue},{{dictionary,waiting},Held}] <- [process_info(Pid,[message_queue_len,{dictionary,waiting}])]]).
name(swarm_gossip) -> <<"device">>;
name(Lane) ->
    [_Layer,Name|_]=binary:split(atom_to_binary(Lane),<<"_">>,[global]),Name.

%% How far behind this Device is (ba_rating): the longest message queue. What
%% a lane holds for its worker is not counted.
longest_queue() ->
    lists:max([0|[N || Lane <- lane_processes(),Pid <- [swarm_session_scope:whereis(Lane)],is_pid(Pid),
                       {message_queue_len,N} <- [process_info(Pid,message_queue_len)]]]).

lane_processes() -> [swarm_gossip|[Lane || {Lane,_,_} <- lanes()]].
