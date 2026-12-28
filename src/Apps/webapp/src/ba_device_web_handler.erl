%% HTTP is only an adapter. Device policy and snapshots stay in device_api.
-module(ba_device_web_handler).
-export([init/2]).
-define(MAX_REQUEST,16384).
-define(MAX_REPLY,2000000).
-define(MAX_AI_REQUEST,524288).

%% With device, this listener's Device is one the VM hosts: the whole request
%% runs as that Device.
init(Req,#{device := Device}=State) ->
    swarm_device:run(Device,fun() -> handle(Req,State) end);
init(Req,State) -> handle(Req,State).

handle(Req,State) ->
    Reply=case local_request(Req,State) of
        true -> route(cowboy_req:method(Req),cowboy_req:path(Req),Req,State);
        false -> reply(403,#{error => <<"Same-origin local requests only.">>},Req)
    end,
    {ok,Reply,State}.

%% Open (a lab's Devices, reached by their public address): any Host is served,
%% but a request must still come from the page itself (Origin = this Host) and
%% not from another site.
local_request(Req,#{open := true}) ->
    Host=cowboy_req:header(<<"host">>,Req,<<>>),
    Same= <<"http://",Host/binary>>,
    Host=/=<<>> andalso cowboy_req:header(<<"origin">>,Req,Same)=:=Same andalso
    lists:member(cowboy_req:header(<<"sec-fetch-site">>,Req,<<"same-origin">>),
                 [<<"same-origin">>,<<"none">>]);
local_request(Req,_) ->
    Origin=ba_device_web_sup:origin(),
    Host=binary:part(Origin,7,byte_size(Origin)-7),
    cowboy_req:header(<<"host">>,Req)=:=Host andalso
    cowboy_req:header(<<"origin">>,Req,Origin)=:=Origin andalso
    lists:member(cowboy_req:header(<<"sec-fetch-site">>,Req,<<"same-origin">>),
                 [<<"same-origin">>,<<"none">>]).

route(<<"GET">>,<<"/api/session">>,Req,#{mode := Mode}=State) ->
    reply(200,#{mode => Mode,device_name => swarm_device_label:display(swarm_device_label:name()),token => ba_device_web_sup:token(),
                ai => ai_handler(State)=/=none},Req);
route(<<"POST">>,<<"/api/command">>,Req,State) ->
    case token(Req) of
        true -> command_body(Req,State,?MAX_REQUEST,fun command/3);
        false -> reply(403,#{error => <<"Invalid local session.">>},Req)
    end;
%% The private assistant, when the host app supplies one (ai_handler). Never on
%% an open listener: the provider login belongs to the person at this computer.
route(<<"POST">>,<<"/api/ai">>,Req,State) ->
    case {token(Req),ai_handler(State)} of
        {false,_} -> reply(403,#{error => <<"Invalid local session.">>},Req);
        {true,none} -> reply(404,#{error => <<"No assistant on this Device.">>},Req);
        {true,Module} ->
            %% Sign-in and answers take minutes; keep the connection open.
            cowboy_req:cast({set_options,#{idle_timeout => 240000}},Req),
            command_body(Req,State,?MAX_AI_REQUEST,fun(Body,Next,_) ->
                Reply=try Module:request(Body) catch _:_ -> #{ok => false,text => <<"The private assistant is unavailable.">>} end,
                reply(200,Reply,Next) end)
    end;
%% Push: each open Session's state, sent only when it changed.
route(<<"GET">>,<<"/api/events">>,Req,#{mode := preview}) -> reply(409,#{error => <<"Preview has no live Device.">>},Req);
route(<<"GET">>,<<"/api/events">>,Req,State) ->
    case token(Req) of
        true -> events(Req,State);
        false -> reply(403,#{error => <<"Invalid local session.">>},Req)
    end;
route(<<"GET">>,Path,Req,State) -> asset(Path,Req,State);
route(_,_,Req,_) -> reply(404,#{error => <<"Unknown endpoint.">>},Req).

token(Req) ->
    Token=ba_device_web_sup:token(),
    Given=cowboy_req:header(<<"x-beam-audio-token">>,Req,<<>>),
    byte_size(Given)=:=byte_size(Token) andalso crypto:hash_equals(Token,Given).

ai_handler(#{open := true}) -> none;
ai_handler(#{mode := preview}) -> none;
ai_handler(_) ->
    case application:get_env(ba_device_web,ai_handler) of
        {ok,Module} when is_atom(Module) -> Module;
        _ -> none
    end.

%% Body: a bounded JSON object, read within five seconds, then Handle(Body,Req,State).
command_body(Req,State,Limit,Handle) ->
    case cowboy_req:body_length(Req) of
        N when is_integer(N),N > Limit -> reply(413,#{error => <<"Invalid request size.">>},Req);
        _ ->
            Type=try cowboy_req:parse_header(<<"content-type">>,Req) catch _:_ -> invalid end,
            case Type of
                {<<"application">>,<<"json">>,_} ->
                    read_command({Req,State,Limit,Handle},<<>>,erlang:monotonic_time(millisecond)+5000);
                _ -> reply(415,#{error => <<"Use application/json.">>},Req)
            end
    end.

read_command({Req,_,_,_}=Read,Acc,Deadline) ->
    %% read_body's length is a read threshold, not a hard body-size limit.
    %% Count every chunk as well as checking Content-Length above.
    Remaining=Deadline-erlang:monotonic_time(millisecond),
    case Remaining > 0 of
        false -> reply(408,#{error => <<"Request body timed out.">>},Req);
        true -> read_chunk(Read,Acc,Deadline,Remaining)
    end.

read_chunk({Req,State,Limit,Handle},Acc,Deadline,Remaining) ->
    case cowboy_req:read_body(Req,#{length => Limit+1,period => Remaining}) of
        {_,Part,Next} when byte_size(Acc)+byte_size(Part) > Limit ->
            reply(413,#{error => <<"Invalid request size.">>},Next);
        {more,Part,Next} -> read_command({Next,State,Limit,Handle},<<Acc/binary,Part/binary>>,Deadline);
        {ok,Part,Next} ->
            Body = <<Acc/binary,Part/binary>>,
            try json:decode(Body) of
                Command when is_map(Command) -> Handle(Command,Next,State);
                _ -> reply(400,#{error => <<"Invalid request or Device response.">>},Next)
            catch error:_ -> reply(400,#{error => <<"Invalid request or Device response.">>},Next) end
    end.

command(Command,Req,State) ->
    case allowed(Command) of
        true -> dispatch(Command,Req,State);
        false -> reply(400,#{error => <<"Unsupported command.">>},Req)
    end.

allowed(#{<<"method">> := Method}=Command) ->
    not maps:is_key(<<"instance">>,Command) andalso lists:member(Method,device_api:methods(window));
allowed(_) -> false.

dispatch(_,Req,#{mode := preview}) ->
    reply(409,#{error => <<"Preview has no live Device.">>},Req);
dispatch(Command,Req,State) ->
    try device_request(Command,State) of
        Result when is_map(Result) ->
            %% Never expose the local socket credential or process metadata.
            Public=case maps:find(<<"managed">>,Result) of
                {ok,Managed} when is_map(Managed) ->
                    Result#{<<"managed">> := maps:with([<<"name">>],Managed)};
                _ -> Result
            end,
            Body=iolist_to_binary(json:encode(Public)),
            case byte_size(Body) =< ?MAX_REPLY of
                true -> respond(200,<<"application/json; charset=utf-8">>,Body,Req);
                false -> reply(503,#{error => <<"Device response too large.">>},Req)
            end
    catch _:_ -> reply(503,#{error => <<"Device unavailable. Check that the selected runtime is running.">>},Req) end.

device_request(Command,#{record := Path}) ->
    {ok,Bytes}=file:read_file(Path),
    Record=json:decode(Bytes),
    %% Reuse the CLI's instance-checked, bounded local socket protocol.
    {ok,Result}=swarm_cli_device:call(Record,Command),
    Result;
device_request(Command,#{device := _}) -> swarm_sessions:request(Command);
device_request(Command,_) ->
    %% The service is optional: it never creates a Device or enables audio.
    true=is_pid(whereis(swarm_device_sup)),
    swarm_sessions:request(Command).

%% What the window shows, pushed when it changes (ba_view_stream). A closed
%% connection ends this process (Cowboy stops the stream), so there is
%% nothing to clean up.
events(Req0,_State) ->
    %% The page only listens here, so the listener's idle timeout would cut it every
    %% 25 s, and the page would show its Device as not responding until it is back.
    cowboy_req:cast({set_options,#{idle_timeout => infinity}},Req0),
    Req=cowboy_req:stream_reply(200,#{<<"content-type">> => <<"text/event-stream">>,<<"cache-control">> => <<"no-store">>,
        <<"x-content-type-options">> => <<"nosniff">>},Req0),
    ba_view_stream:run(fun({event,Body}) -> cowboy_req:stream_body([<<"data: ">>,Body,<<"\n\n">>],nofin,Req);
                          %% A comment line now and then keeps idle connections open.
                          (heartbeat) -> cowboy_req:stream_body(<<": keep-alive\n\n">>,nofin,Req) end).

asset(Path,Req,#{assets := Root}) ->
    %% Only direct children; never serve credentials or arbitrary host files.
    Name=case Path of <<"/">> -> <<"index.html">>;<<"/",Rest/binary>> -> Rest end,
    case byte_size(Name)>0 andalso binary:match(Name,<<"/">>)=:=nomatch andalso
         binary:match(Name,<<"\\">>)=:=nomatch andalso
         Name=/=<<".">> andalso Name=/=<<"..">> andalso
         binary:at(Name,0)=/=$. andalso mime(filename:extension(Name))=/=undefined of
        true ->
            case file:read_file(filename:join(Root,binary_to_list(Name))) of
                {ok,Bytes} -> respond(200,mime(filename:extension(Name)),Bytes,Req);
                %% Rebuilt or moved while this Device ran.
                _ when Name=:= <<"index.html">> ->
                    reply(404,#{error => <<"The web UI files are gone. Restart this Device.">>},Req);
                _ -> reply(404,#{error => <<"Not found.">>},Req)
            end;
        false -> reply(404,#{error => <<"Not found.">>},Req)
    end;
asset(_,Req,_) -> reply(404,#{error => <<"No frontend configured.">>},Req).

mime(<<".md">>) -> <<"text/plain; charset=utf-8">>;
mime(<<".html">>) -> <<"text/html; charset=utf-8">>;
mime(<<".css">>) -> <<"text/css; charset=utf-8">>;
mime(<<".js">>) -> <<"application/javascript">>;
mime(<<".mjs">>) -> <<"application/javascript">>;
mime(<<".svg">>) -> <<"image/svg+xml">>;
mime(<<".png">>) -> <<"image/png">>;
mime(<<".ico">>) -> <<"image/x-icon">>;
mime(_) -> undefined.

reply(Status,Data,Req) ->
    respond(Status,<<"application/json; charset=utf-8">>,json:encode(Data),Req).
respond(Status,Type,Body,Req) ->
    cowboy_req:reply(Status,#{<<"content-type">> => Type,
        <<"cache-control">> => <<"no-store">>,
        <<"x-content-type-options">> => <<"nosniff">>,
        <<"referrer-policy">> => <<"no-referrer">>,
        <<"content-security-policy">> => <<"default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'self'; base-uri 'none'; form-action 'self'">>},Body,Req).
