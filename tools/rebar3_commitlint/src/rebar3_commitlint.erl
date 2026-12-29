-module(rebar3_commitlint).

-export([init/1, do/1, format_error/1]).

init(State) ->
    Provider = providers:create([
        {name, commitlint},
        {module, ?MODULE},
        {bare, true},
        {deps, []},
        {opts, []},
        {short_desc, "Check the latest commit message"},
        {desc, "Check the latest commit message with the project commitlint configuration."}
    ]),
    {ok, rebar_state:add_provider(State, Provider)}.

do(State) ->
    Command = "npx --yes --package @commitlint/cli@19.8.1 commitlint --last --verbose",
    case rebar_utils:sh(Command, [{return_on_error, true}]) of
        {ok, Output} ->
            rebar_api:console("~ts", [Output]),
            {ok, State};
        {error, {Code, Output}} ->
            {error, {?MODULE, {Code, Output}}}
    end.

format_error({Code, Output}) ->
    io_lib:format("commitlint failed (exit ~B):~n~ts", [Code, Output]).
