%% Records other parts own. The gossip core signs, checks, keeps and forwards
%% every record, but what a stream, a calibration or a Response time report
%% means belongs to the part that uses it. Such a part's module names its
%% topics with one of the kinds below, and gets what arrives.
%%
%% The owners are listed in the application environment (gossip_owners), so
%% the core never names a part above it.
-module(ba_gossip_owners).
-export([definition/1,owner/1,deliver/1,event/1,text/2]).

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

-type kind() :: promise | neighbour_promise | neighbour_once | report | command | result | addressed | conversation.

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
    case owner(Topic) of undefined -> ok;Owner -> Owner:gossip_event({delivered,Record}) end.

%% {stored, Record} goes to the owner of the promise it is about;
%% {path_closed, Peer} to every owner.
event({path_closed,_}=Event) -> [Owner:gossip_event(Event) || Owner <- owners()],ok;
event({Stage,#{topic := <<"kept:",Promise/binary>>}=Record}) ->
    case owner(Promise) of undefined -> ok;Owner -> Owner:gossip_event({Stage,Record}) end.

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

owners() -> ba_settings:component(gossip_owners).
