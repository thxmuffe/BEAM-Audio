%% Records other parts own. The gossip core signs, checks, keeps and forwards
%% every record, but what a stream, a calibration or a Response time report
%% means belongs to the part that uses it. Such a part's module names its
%% topics with one of the kinds below, and gets what arrives.
%%
%% The owners are listed by lane in the application environment (gossip_lanes:
%% {Lane, Worker, Owners}), so the core never names a part above it. A lane is
%% a process of its own (ba_gossip_lane), which calls gossip_event/1.
-module(ba_gossip_owners).
-export([definition/1,owner/1,deliver/1,event/1,text/2,lanes/0,lane/1]).
-export_type([kind/0]).

%% The owner's topic: {Name, Kind, Lifetime, Check}, or undefined when the
%% topic is not its own. Name labels the topic in measurements.
-callback gossip_topic(binary()) ->
    {atom(),kind(),pos_integer() | infinity,fun((term()) -> ok)} | undefined.
%% {delivered, Record}: a newer record arrived. {stored, Record}: one of the
%% owner's promises was observed (kept). {path_closed, Peer}: a neighbour went.
-callback gossip_event({delivered | stored,map()} | {path_closed,binary()}) -> ok.
%% How a record reads in the Monitor's trace; without it, its topic.
-callback gossip_text(binary(),term()) -> binary().
-optional_callbacks([gossip_text/2]).

-type kind() :: promise | neighbour_promise | neighbour_once | report | command | result | addressed | conversation
              | setting | alarm | watch | question | {reply,[binary()]}.

%% The kinds a part may choose; each fixes subject, delivery and retention.
%% promise: what a Device says about itself, to the whole Session.
kind(promise) -> #{subject => self};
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
%% A choice for the whole Session: the newest from any author stands.
kind(setting) -> #{subject => session};
%% Everyone acts on it at once, or never.
kind(alarm) -> #{subject => self,news => true,now_only => true};
%% A standing request, renewed while it is wanted, and a question asked once.
%% Both remember the neighbour they first came through, for the answers.
kind(watch) -> #{subject => self,news => true,route => true,deadline => true};
kind(question) -> #{subject => session,now_only => true,route => true,deadline => true};
%% An answer to one of these requests: back the way it came, never kept.
kind({reply,Requests}) -> #{subject => device,delivery => path,retain => false,now_only => true,deadline => true,back => Requests};
%% Sent straight to one Device, never kept.
kind(addressed) -> #{subject => device,delivery => path,retain => false}.

-spec definition(binary()) -> ba_gossip_record:definition().
definition(Topic) ->
    case find(Topic) of
        {_,{Name,Kind,Lifetime,Check}} -> (kind(Kind))#{kind => Name,lifetime => Lifetime,check => Check};
        undefined -> error({unknown_topic,Topic})
    end.

owner(Topic) ->
    case find(Topic) of {Owner,_} -> Owner;undefined -> undefined end.

%% A newer record on an owned topic.
deliver(#{topic := Topic}=Record) ->
    to_lane(owner(Topic),{delivered,Record}).

%% {stored, Record} goes to the owner of the promise it is about;
%% {path_closed, Peer} to every owner.
event({path_closed,_}=Event) -> [to_lane(Owner,Event) || Owner <- owners()],ok;
event({Stage,#{topic := <<"kept:",Promise/binary>>}=Record}) ->
    to_lane(owner(Promise),{Stage,Record}).

to_lane(undefined,_) -> ok;
to_lane(Owner,Event) -> ba_gossip_lane:send(lane_of(Owner),Owner,Event).

%% The lane a topic is on; undefined for the road's own.
lane(Topic) -> case owner(Topic) of undefined -> undefined;Owner -> lane_of(Owner) end.
lane_of(Owner) -> hd([Lane || {Lane,_,Owners} <- lanes(),lists:member(Owner,Owners)]).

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

owners() -> lists:append([Owners || {_,_,Owners} <- lanes()]).
-spec lanes() -> [{atom(),atom(),[module()]}].
lanes() -> ba_settings:component(gossip_lanes).
