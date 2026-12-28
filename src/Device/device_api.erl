%% The Device API: every command this Device's own user can give it, from an
%% app window, the app's native host or the CLI. Never network RPC: requests
%% to other Devices go through swarm_requests and swarm_reads.
%%
%% commands/0 lists each command once. What the table says is used for:
%%   - who may send it: the app bridge and the web bridge send window (and
%%     host) commands, the CLI any (methods/1);
%%   - read or action, description and parameters for API clients.
%% Each provider declares its commands and handles only its own names.
-module(device_api).
-export([request/1,tables/0,validate/1,commands/0,methods/1]).

-type caller() :: window | host | owner.
-type kind() :: read | action.
-type param() :: {binary(),binary(),required | optional,binary()}.
-type command() :: {atom(),caller(),kind(),binary(),[param()]}.
-export_type([caller/0,command/0]).

-callback commands() -> [command()].
-callback command(atom(),map()) -> ok | null | {ok,term()} | {error,term()} | {ack,map()}.

-callback children() -> [supervisor:child_spec()].
-optional_callbacks([children/0]).

%% The CLI uses one method namespace across all providers.
validate(Providers) ->
    try
        Commands=lists:append([Rows || {_,Rows} <- tables(Providers)]),
        Names=[N || {N,_,_,_,_} <- Commands,is_atom(N)],
        true=length(lists:usort(Names))=:=length(Commands),
        true=length(lists:usort(Providers))=:=length(Providers),
        true=lists:all(fun(M) -> erlang:function_exported(M,command,2) end,Providers),
        ok
    catch error:_ -> {error,invalid_components} end.

%% Every command also takes request_id, which the reply echoes, and session,
%% which Session tab it is for (swarm_sessions). Settings changes take
%% expected_revision, refused if the settings changed meanwhile.
-spec commands() -> [command()].
commands() -> lists:append([Table || {_,Table} <- tables()]).

tables() -> tables(swarm_settings:component(device_apis)).
tables(Providers) ->
    [{swarm_device_api,swarm_device_api:commands()} | [{Module,Module:commands()} || Module <- Providers]].

%% The commands a caller may send, as their wire names: the app window its
%% own; the native host those and its own; the CLI every one.
-spec methods(caller()) -> [binary()].
methods(Caller) -> [atom_to_binary(Name) || {Name,For,_,_,_} <- commands(),open(For,Caller)].
open(window,_) -> true;
open(host,Caller) -> Caller=/=window;
open(owner,Caller) -> Caller=:=owner.

%% Resolve only declared methods. The Session owner selects the Device
%% and tab before calling us. Read the tables anew for late extensions.
request(Request) ->
    swarm_device_api:reply(Request,fun dispatch/2).

dispatch(Wire,Request) ->
    case [{M,N} || {M,Table} <- tables(),{N,_,_,_,_} <- Table,atom_to_binary(N)=:=Wire] of
        [{Module,Name}] -> Module:command(Name,Request);
        _ -> {error,<<"Unsupported request.">>}
    end.
