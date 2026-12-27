%% Session policy and recipients for the network transports. Calls run
%% in the existing scoped caller, with no extra process on the packet path.
-module(swarm_network_events).
-export([blocked/1,reception/2,delivery/4,path/3,path_closed/1,datagram/2,notify_session/1,greet/1]).

blocked(Peer) -> ba_exclusions:blocked(Peer).
path(Peer,Offer,Via) -> ba_gossip:path(Peer,Offer,Via).
path_closed(Peer) -> ba_gossip:path_closed(Peer).

datagram(Peer,Sealed) -> send(ba_gossip,{datagram,Peer,Sealed}).
notify_session(Message) -> send(ba_session,Message).
greet(Peer) -> [send(Name,{path_connected,Peer}) || Name <- [ba_gossip,swarm_reads]],ok.

send(Name,Message) ->
    case ba_session_scope:whereis(Name) of
        undefined -> ok;
        Pid -> Pid ! Message,ok
    end.

reception(URL,Event) ->
    [notify(ba_gossip,{reception_event,URL,connected}) || Event=:=connected],
    notify(ba_session,{reception_event,URL,Event}).

delivery(<<"session_gossip">>,URL,From,Packet) ->
    notify(ba_gossip,{reception_delivery,URL,From,Packet});
delivery(_,_,_,_) -> {error,invalid_reception_payload}.

%% Drop Reception's event when its recipient is overloaded; Reception counts the refused deliveries.
notify(Name,Event) ->
    case ba_session_scope:whereis(Name) of
        undefined -> ok;
        Pid -> case process_info(Pid,message_queue_len) of
            {message_queue_len,N} when N < 64 -> Pid ! Event;
            _ -> {error,reception_recipient_overloaded}
        end
    end.
