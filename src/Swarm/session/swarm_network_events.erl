%% Session policy and recipients for the network transports. Calls run
%% in the existing scoped caller, with no extra process on the packet path.
-module(swarm_network_events).
-export([blocked/1,reception/2,delivery/4,path/3,ice_servers/1,relay_needed/1,path_closed/1,datagram/2,notify_session/1,greet/1]).

blocked(Peer) -> swarm_exclusions:blocked(Peer).
%% A job Session's setups go through its parent (swarm_jobs).
path(Peer,Setup,Search) ->
    case swarm_jobs:setup(Peer,Setup,Search) of
        true -> ok;
        false -> swarm_gossip:path(Peer,Setup,Search)
    end.
path_closed(Peer) -> swarm_gossip:path_closed(Peer).

%% The same STUN and TURN servers the audio engine uses (ba_stream_ice). A
%% relay carries the path when the network allows no direct one; it is offered
%% only when Peer needs it (relay_needed/1 after a failed or lost path).
ice_servers(Peer) ->
    [#{urls => U} || U <- swarm_settings:app(direct_stun_urls,[])]++
    [#{urls => <<"turn:",(unicode:characters_to_binary(H))/binary,":",(integer_to_binary(P))/binary,"?transport=udp">>,
       username => U,credential => W}
     || #{host := H,port := P,username := U,password := W} <- swarm_reception_sup:turn_servers(Peer)].
relay_needed(Peer) -> swarm_reception_sup:relay_needed(Peer).

datagram(Peer,Sealed) -> send(swarm_gossip,{datagram,Peer,Sealed}).
notify_session(Message) -> send(swarm_session,Message).
greet(Peer) -> [send(Name,{path_connected,Peer}) || Name <- [swarm_gossip,swarm_reads]],ok.

send(Name,Message) ->
    case swarm_session_scope:whereis(Name) of
        undefined -> ok;
        Pid -> Pid ! Message,ok
    end.

reception(URL,Event) ->
    [notify(swarm_gossip,{reception_event,URL,connected}) || Event=:=connected],
    notify(swarm_session,{reception_event,URL,Event}).

delivery(<<"session_gossip">>,URL,From,Packet) ->
    notify(swarm_gossip,{reception_delivery,URL,From,Packet});
delivery(_,_,_,_) -> {error,invalid_reception_payload}.

%% Drop Reception's event when its recipient is overloaded; Reception counts the refused deliveries.
notify(Name,Event) ->
    case swarm_session_scope:whereis(Name) of
        undefined -> ok;
        Pid -> case process_info(Pid,message_queue_len) of
            {message_queue_len,N} when N < 64 -> Pid ! Event;
            _ -> {error,reception_recipient_overloaded}
        end
    end.
